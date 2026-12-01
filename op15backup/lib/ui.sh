#!/system/bin/sh

# Request a cooperative stop of the current worker. The worker's TERM handler
# removes its own monitor/progress process and records the finished run. The
# caller only cleans the exact temporary snapshot path registered by that task;
# it never scans or deletes arbitrary .tmp-* directories.
cmd_cancel_task() {
    _ct_pid=$(cat "$LOCKD/pid" 2>/dev/null)
    case "$_ct_pid" in ''|*[!0-9]*) echo '当前没有正在运行的任务'; return 1 ;; esac
    _ct_alive() {
        kill -0 "$1" 2>/dev/null || return 1
        _ct_state=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')
        case "$_ct_state" in Z*|z*) return 1 ;; esac
        return 0
    }
    _ct_alive "$_ct_pid" || { echo '任务已结束，请刷新状态'; return 1; }
    [ "$_ct_pid" != "$$" ] || { echo '不能从任务进程内部请求取消'; return 2; }

    _ct_tmp=$(cat "$STATE/.prog.dir" 2>/dev/null)
    case "$_ct_tmp" in
        /*/snapshots/.tmp-*) ;;
        *) _ct_tmp="" ;;
    esac
    case "$_ct_tmp" in *'/../'*|*'/..') _ct_tmp="" ;; esac

    kill -TERM "$_ct_pid" 2>/dev/null || { echo '无法通知任务停止'; return 1; }
    _ct_wait=0
    while _ct_alive "$_ct_pid" && [ "$_ct_wait" -lt 100 ]; do
        sleep 0.1
        _ct_wait=$((_ct_wait + 1))
    done
    if _ct_alive "$_ct_pid"; then
        echo '任务尚未响应取消；为避免破坏归档，没有强制结束进程。请稍后重试或查看日志'
        return 1
    fi

    if [ -n "$_ct_tmp" ] && [ -d "$_ct_tmp" ] && [ ! -L "$_ct_tmp" ]; then
        rm -rf "$_ct_tmp" 2>/dev/null || :
    fi
    rm -f "$STATE/.prog.dir" "$STATE/.prog.bytes-plan" "$STATE/.prog.samples" \
        "$STATE/.prog.monitor" "$STATE/.prog.work" "$STATE/.prog.transfer" 2>/dev/null
    echo '任务已安全取消；未提交的临时快照和扫描进度已清理'
}

# Remove only transient task presentation and stale worker scratch files. This
# never touches snapshots, logs, selection/configuration, device data, or the
# persistent disk registry. The backup lock makes the operation race-free.
cmd_clear_progress() {
    acquire_lock || { echo '任务运行中，不能清除任务提示'; return 3; }
    rm -f "$STATE/progress" "$STATE/task.done" 2>/dev/null
    rm -f "$STATE"/.prog.* "$STATE"/.capacity.* 2>/dev/null
    rm -f "$STATE"/.config.clean.* "$STATE"/.mf.* "$STATE"/.pkgpaths.* \
        "$STATE"/.pkgs.* "$STATE"/.apkpaths.* "$STATE"/.restore.* \
        "$STATE"/.estimate-* "$STATE"/.scan-* "$STATE"/.stable.* \
        "$STATE"/.doctor-* "$STATE"/.pm-status.* "$STATE"/.plan-expected.* \
        "$STATE"/.visibility.* "$STATE"/.preflight-* "$STATE"/.selection-* 2>/dev/null
    rm -rf "$STATE"/.capacity.* 2>/dev/null
    [ -z "${WECHAT_STATE:-}" ] || wechat_clear_finished_or_stale || :
    release_lock
    echo '上次任务提示和中断扫描临时文件已清除；备份、日志和备份范围均保留'
}
# OP15 一键备份 - 列表 / 状态 / 自检

usage() {
    cat <<EOF
OP15 一键备份  v$MODVER

  op15backup backup  [--full] [--files-only|--apps-only]
        备份到移动硬盘。已有快照时自动增量，只备份新增和改动的内容。

  op15backup restore [快照ID|latest] [--yes] [--apps-only|--files-only] [--apply-deletes]
        从快照还原。--apply-deletes 会同时执行快照里记录的删除动作
        （把备份期间删掉的文件一并删掉）；--apply-removed 才会按排除清单清理设备文件。
        两者默认关闭，以免删除设备上后来新增的内容。
  op15backup restore-plan [快照ID|latest] [--app 包名]
                       只读预览还原目标、依赖链和应用遗漏状态
  op15backup health [快照ID|latest|all]
                       检查依赖链与归档结构是否可读取

  op15backup list      列出当前硬盘上的所有快照
  op15backup disks     列出用过的所有硬盘（卷标、快照数、最后一次备份）
  op15backup status    查看硬盘、上次备份、配置概况
  op15backup logs      查看最近日志
  op15backup prune     按 KEEP_FULL 清理旧快照
  op15backup delete <快照ID>
                       删除单个快照（被后续快照依赖时会拒绝）
  op15backup doctor    环境自检（root / 硬盘 / 工具链）
  op15backup preflight 只读检查当前进程的应用数据访问范围
  op15backup catalog  按当前硬盘列出软件、目录及已有备份
  op15backup select <data|apk|dir> <包名或一级目录|*> <0|1>
                       取消只限制后续范围，既有备份保留；* 作用于当前全部项目
  op15backup backup-review
                       只读检查微信数据不会因外部聊天备份被跳过
  op15backup external-policy <卷ID> <include|external>
                       兼容旧配置；两种值都会继续保存微信应用数据
  op15backup wechat-auto backup
                       直接读取微信 CE/DE 文件并建立时间点，不打开微信
  op15backup wechat-auto restore --yes
                       确认后直接把最近快照里的微信文件写回手机
  op15backup wechat-auto status
                       查看微信直读备份/恢复任务状态
  op15backup vault-plan
                       只读统计私密保险箱视频数量、容量与本盘导出结果
  op15backup vault-export
                       将保险箱视频直接解密为普通可播放文件（需当前硬盘）

配置：/data/adb/op15_backup/config.conf
EOF
}

# $1 = 1 时用轻量模式（不往硬盘写探测目录）：
# 只读命令（list / status / info）走这条，否则面板每 15 秒刷新一次
# 就会在 exFAT 上写一次目录，硬盘永远没法休眠。
# 会真的动数据的命令（backup / restore / prune）必须用默认的真实探测。
# 第二参数 = 1 时不写日志。info / list / status 这些只读命令由 APP 每隔几秒轮询一次，
# 没插盘是常态；不静音的话日志一天涨几 MB 全是「未检测到硬盘」，真正的问题反被埋掉。
_cfg_mount() {  # [$1 = 1 轻量（不写盘）] [$2 = 1 静音日志]
    MNT=$(find_ssd_mount "${1:-0}" "${2:-0}")
    [ -n "$MNT" ] || return 1
    VROOT="$MNT/$BACKUP_NAME"
    SNAPDIR="$VROOT/snapshots"
    return 0
}

cmd_delete() {
    acquire_lock || { echo "有任务正在运行，请稍后重试"; return 3; }
    trap 'op15_on_signal' INT TERM HUP
    _cmd_delete_locked "$@"
    _delete_rc=$?
    release_lock
    return "$_delete_rc"
}

_cmd_delete_locked() {  # <快照ID>
    _id="${1:-}"
    case "$_id" in
        ""|-*) echo "用法: op15backup delete <快照ID>"; return 2 ;;
    esac
    valid_snapshot_id "$_id" || { echo "无效的快照 ID"; return 2; }
    _cfg_mount || return 1
    [ -d "$SNAPDIR/$_id" ] || { log "!! 找不到快照 $_id"; return 1; }

    # 还原是按 base 一路往回叠的。删掉一个还被别人依赖的快照，
    # 后面那串就永远还原不了了 —— 所以先看有没有后继。
    _dep=""
    _n=0
    for _s in $(list_snapshots "$SNAPDIR"); do
        [ "$_s" = "$_id" ] && continue
        _b=$(meta_get "$SNAPDIR/$_s/meta.conf" base)
        if [ "$_b" = "$_id" ]; then
            _dep="$_dep $_s"
            _n=$((_n + 1))
        fi
    done
    if [ "$_n" -gt 0 ]; then
        log "!! $_id 是 $_n 个快照的基线：$_dep"
        log "   删掉它会让这些快照无法还原，请先删除它们"
        return 1
    fi

    _b=$(meta_get "$SNAPDIR/$_id/meta.conf" bytes)
    case "$_b" in ''|*[!0-9]*) _b=0 ;; esac
    rm -rf "$SNAPDIR/$_id" || { log "!! 删除失败（文件被占用或硬盘只读）"; return 1; }
    log "已删除快照 $_id（该快照写入 $(hsize "$_b")）"

    # 该盘剩余快照数变了，顺手更正记录，免得「硬盘」卡片显示旧数字
    _left=$(list_snapshots "$SNAPDIR" 2>/dev/null | grep -c .)
    _lb=$(cat "$STATE/.label-${MNT##*/}" 2>/dev/null)
    [ -n "$_lb" ] || _lb=$(disk_label "$MNT")
    _last=$(latest_snapshot "$SNAPDIR")
    registry_put "${MNT##*/}" "$_lb" "$_last" "$(date '+%Y-%m-%d %H:%M:%S')" "$_b" "$_left"
    return 0
}

cmd_disks() {
    if [ ! -s "$REGISTRY" ]; then
        echo "（还没有任何硬盘的备份记录）"
        return 0
    fi
    # vid|卷标|最后一快照|最后时间|本次字节|快照数
    # 当前插着哪块由调用方用 info 的 diskv 对比，这里不判断，
    # 免得两个命令对「当前盘」的判断不一致。
    awk -F"$TAB" 'NF >= 7 { printf "%s|%s|%s|%s|%s|%s\n", $1, $2, $3, $4, $5, $6 }' "$REGISTRY"
}

snapshot_recoverable() {  # <snapshots-dir> <snapshot-id>
    _sr_dir="$1"
    _sr_id="$2"
    _sr_guard=0
    while [ -n "$_sr_id" ] && [ "$_sr_id" != - ] && [ "$_sr_guard" -lt 999 ]; do
        _sr_guard=$((_sr_guard + 1))
        valid_snapshot_id "$_sr_id" || return 1
        [ -d "$_sr_dir/$_sr_id" ] && [ -f "$_sr_dir/$_sr_id/meta.conf" ] || return 1
        _sr_type=$(meta_get "$_sr_dir/$_sr_id/meta.conf" type)
        [ "$_sr_type" = full ] && return 0
        [ "$_sr_type" = incr ] || return 1
        _sr_id=$(meta_get "$_sr_dir/$_sr_id/meta.conf" base)
        [ -n "$_sr_id" ] || return 1
    done
    return 1
}

health_record() {  # <snapshot-dir> <status> <level> <message>
    _hr_dir="$1"
    _hr_status="$2"
    _hr_level="$3"
    shift 3
    _hr_msg="$*"
    [ -d "$_hr_dir" ] && [ ! -L "$_hr_dir" ] || return 1
    {
        printf 'status=%s\n' "$_hr_status"
        printf 'level=%s\n' "$_hr_level"
        printf 'checked=%s\n' "$(date +%s)"
        printf 'checked_text=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf 'message=%s\n' "$(printf '%s' "$_hr_msg" | tr '\n\r\t' '   ')"
    } > "$_hr_dir/health.conf.tmp.$$" 2>/dev/null && \
        mv -f "$_hr_dir/health.conf.tmp.$$" "$_hr_dir/health.conf" 2>/dev/null
}

auto_health_snapshot() {  # <snapshots-dir> <snapshot-id>
    _ah_s="$2"
    _ah_d="$1/$2"
    [ -f "$_ah_d/meta.conf" ] || { health_record "$_ah_d" error quick "缺少快照元数据"; return 1; }
    if ! snapshot_recoverable "$1" "$_ah_s"; then
        health_record "$_ah_d" error quick "依赖链不完整，无法确认可恢复"
        return 1
    fi
    _ah_warn=$(meta_get "$_ah_d/meta.conf" scan_warn)
    _ah_failed=$(meta_get "$_ah_d/meta.conf" appdata_scan_failed)
    case "$_ah_failed" in ''|*[!0-9]*) _ah_failed=0 ;; esac
    if [ "$_ah_warn" = 1 ] || [ "$_ah_failed" -gt 0 ]; then
        health_record "$_ah_d" warn quick "依赖链可恢复；应用扫描有遗漏，已保留可用旧版本"
    else
        health_record "$_ah_d" ok quick "发布检查通过：依赖链与快照结构完整"
    fi
}

cmd_list() {
    _cfg_mount 1 1 || { echo "未检测到移动硬盘"; return 1; }
    [ -d "$SNAPDIR" ] || { echo "硬盘上没有备份数据"; return 1; }

    _lb=$(cat "$STATE/.label-${MNT##*/}" 2>/dev/null)
    [ -n "$_lb" ] || _lb=$(disk_label "$MNT")
    if [ "${1:-}" != --machine ]; then
        echo "硬盘 ${_lb} (${MNT##*/})  ·  快照目录 ${SNAPDIR##*/}"
        echo ""
        printf "%-22s %-6s %-10s %-8s %-10s %s\n" "快照" "类型" "数据量" "耗时" "应用扫描" "时间"
        echo "------------------------------------------------------------"
    fi
    _sumb=0
    for _s in $(list_snapshots "$SNAPDIR"); do
        _m="$SNAPDIR/$_s/meta.conf"
        _t=$(meta_get "$_m" type)
        _b=$(meta_get "$_m" bytes)
        # meta.conf 被写坏时别让算术炸掉整个列表
        case "$_b" in ''|*[!0-9]*) _b=0 ;; esac
        _dur=$(meta_get "$_m" duration)
        _tm=$(meta_get "$_m" time)
        _warn=$(meta_get "$_m" scan_warn)
        _scope="$(meta_get "$_m" backup_scope)"
        _apps="$(meta_get "$_m" backup_apps)"
        _partial="$(meta_get "$_m" partial_backup)"
        _report="$(meta_get "$_m" appdata_scan_report)"
        _health=$(sed -n 's/^status=//p' "$SNAPDIR/$_s/health.conf" 2>/dev/null | tail -1)
        _health_level=$(sed -n 's/^level=//p' "$SNAPDIR/$_s/health.conf" 2>/dev/null | tail -1)
        _health_checked=$(sed -n 's/^checked_text=//p' "$SNAPDIR/$_s/health.conf" 2>/dev/null | tail -1)
        _health_message=$(sed -n 's/^message=//p' "$SNAPDIR/$_s/health.conf" 2>/dev/null | tail -1)
        [ -n "$_health" ] || _health=pending
        [ -n "$_health_level" ] || _health_level=-
        [ -n "$_health_checked" ] || _health_checked=-
        [ -n "$_health_message" ] || _health_message="尚未体检"
        if snapshot_recoverable "$SNAPDIR" "$_s"; then _recoverable=1; else _recoverable=0; fi
        case "$_warn:$_apps:$_report" in
            1:*) _scan="有遗漏" ;;
            *) case "$_partial:$_apps:$_report" in
                1:*) _scan="范围有限" ;;
                *:0:*|*:1:0|::) _scan="未验证" ;;
                *) _scan="未告警" ;;
            esac ;;
        esac
        # 用 awk 累加：单条快照就有 1e11 字节量级，mksh 的 32 位算术会溢出
        _sumb=$(awk -v a="$_sumb" -v b="$_b" 'BEGIN{ printf "%.0f", a + b }')
        if [ "${1:-}" = --machine ]; then
            awk -v id="$_s" -v status="$_scan" -v health="$_health" \
                -v level="$_health_level" -v checked="$_health_checked" \
                -v recoverable="$_recoverable" -v health_msg="$_health_message" 'BEGIN{OFS="\t"}
                {i=index($0,"="); if(i) v[substr($0,1,i-1)]=substr($0,i+1)}
                END {print id,v["type"],v["bytes"],v["duration"],v["time"],status,v["covered"],v["changes_added"],v["changes_updated"],v["changes_deleted"],v["changes_format"],health,level,checked,recoverable,health_msg}' "$_m"
        else
            printf "%-22s %-6s %-10s %-8s %-10s %s\n" \
                "$_s" "${_t:-?}" "$(hsize "$_b")" "${_dur:-?}s" "$_scan" "${_tm:-?}"
        fi
    done
    [ "${1:-}" != --machine ] || return 0
    echo ""
    echo "快照合计 $(hsize "$_sumb")，硬盘可用 $(hsize_kb "$(free_kb_disk "$MNT" "$VROOT")")"
}

cmd_status() {
    echo "== 环境 =="
    echo "设备      : $(getprop ro.product.model) / $(getprop ro.product.device)"
    echo "系统      : ColorOS $(getprop ro.build.version.oplusrom.display)  Android $(getprop ro.build.version.release)"
    echo "模块版本  : $MODVER"
    echo "电量      : $(batt_level)%"
    echo ""

    if _cfg_mount 1 1; then
        echo "== 移动硬盘 =="
        echo "挂载点    : $MNT"
        echo "卷ID      : ${MNT##*/}"
        echo "文件系统  : $(fs_type_of "$MNT")"
        echo "容量      : 可用 $(hsize_kb "$(free_kb_disk "$MNT" "$VROOT")")"
        _lat=$(latest_snapshot "$SNAPDIR")
        if [ -n "$_lat" ]; then
            echo "最近快照  : $_lat"
            echo "上次备份  : $(meta_get "$SNAPDIR/$_lat/meta.conf" time)"
            echo "快照总数  : $(list_snapshots "$SNAPDIR" | wc -l | tr -d ' ') 个"
        else
            echo "最近快照  : 无（下次为全量）"
        fi
    else
        echo "== 移动硬盘 =="
        echo "状态      : 未连接"
    fi

    echo ""
    echo "== 策略 =="
    echo "用户文件  : $([ "$BACKUP_SCOPE" = "list" ] && echo "仅 $INCLUDE_DIRS" || echo "全部（排除 ${EXCLUDE_DIRS}）")"
    echo "应用数据  : $([ "$BACKUP_APP_DATA" = "1" ] && echo "开启（${APP_MODE}）" || echo "关闭")"
    echo "自动备份  : $([ "$AUTO_BACKUP" = "1" ] && echo "插盘即备份（电量≥$BATTERY_MIN%）" || echo "关闭")"
    echo "全量周期  : 每 $FULL_EVERY 次增量"
    echo "保留策略  : 最近 $KEEP_FULL 条快照链"
    echo "配置文件  : $CFG"
}

cmd_logs() {
    _f=$(ls -1t "$LOGDIR"/op15backup-*.log 2>/dev/null | head -1)
    [ -n "$_f" ] || { echo "暂无日志"; return 0; }
    tail -n 60 "$_f"
}

cmd_preflight() {
    echo "== 备份前检查（当前引擎进程）=="
    echo "引擎 $MODVER；挂载视图 $(readlink /proc/$$/ns/mnt 2>/dev/null)；系统 $(readlink /proc/1/ns/mnt 2>/dev/null)"
    if [ "$BACKUP_APP_DATA" = 1 ]; then
        app_data_preflight
        local pf_rc=$?
        [ "$pf_rc" = 0 ] || return "$pf_rc"
        echo "[ OK ] 应用数据访问范围检查通过（尚未打包或写入快照）"
    else
        echo "[INFO] 当前未启用应用数据备份"
    fi
}

cmd_doctor() {
    echo "== 自检 =="
    _bad=0

    if [ "$(id -u)" = "0" ]; then
        echo "[ OK ] root 权限"
    else
        echo "[FAIL] 需要 root：su -c op15backup doctor"
        _bad=1
    fi

    _engine=$(cat "$BASE/VERSION" 2>/dev/null | tr -d '\r\n')
    if [ -n "$_engine" ] && [ "$_engine" = "$MODVER" ]; then
        echo "[ OK ] 引擎版本 $MODVER 已部署"
    else
        echo "[FAIL] 引擎版本不匹配（脚本=$MODVER，部署=${_engine:-缺失}），请重开 App 更新脚本"
        _bad=1
    fi

    for t in tar stat find awk sed grep sort split cut du df; do
        if command -v "$t" >/dev/null 2>&1; then
            echo "[ OK ] 工具 $t"
        else
            echo "[FAIL] 缺少工具 $t"
            _bad=1
        fi
    done

    if ce_unlocked; then
        echo "[ OK ] 存储已解锁；应用可见范围另行检查"
    else
        echo "[WARN] 存储未解锁，应用数据不可读（备份会中止，先解锁屏幕）"
    fi

    if [ "$BACKUP_APP_DATA" = 1 ]; then
        app_data_preflight || _bad=1
        for _p in "$APPDATA_DIR" "$USERDE_DIR"; do
            if [ -d "$_p" ] && [ -r "$_p" ] && [ -x "$_p" ] && ls -A "$_p" >/dev/null 2>&1; then
                _cnt=$(ls -1 "$_p" 2>/dev/null | wc -l | tr -d ' ')
                echo "[INFO] 应用数据路径 $_p 一级目录 ${_cnt:-0} 个"
            elif [ "$_p" = "$USERDE_DIR" ] && [ "$BACKUP_DE" != 1 ]; then
                echo "[INFO] 未启用 user_de 备份"
            else
                echo "[FAIL] 应用数据路径不可访问：$_p"
                _bad=1
            fi
        done
        _pkn=$(pm list packages 2>/dev/null | awk '/^package:/{n++} END{print n+0}')
        case "$_pkn" in ''|*[!0-9]*) _pkn=0 ;; esac
        if [ "$_pkn" -gt 0 ]; then
            echo "[INFO] Package Manager 返回 ${_pkn:-0} 个应用"
        else
            echo "[WARN] Package Manager 暂未返回应用列表，已安装应用数量未验证"
        fi
    fi

    if [ "${SSD_VID}" != "" ]; then
        echo "[INFO] 已锁定卷ID ${SSD_VID}"
    fi

    echo "外接存储候选："
    print_usb_cands

    _m=$(find_ssd_mount 2>/dev/null)
    case "$?" in
        0) echo "[ OK ] 本次将使用 $_m" ;;
        3) echo "[WARN] 有多块可写硬盘，请在 config.conf 设置 SSD_VID" ;;
        1) echo "[WARN] 没有可写的硬盘（检查 OTG 开关 / 是否只读挂载）" ;;
        2) echo "[FAIL] SSD_VID 指定的硬盘没插上" ; _bad=1 ;;
    esac

    # 中文/空格文件名能不能正常进包。
    # 相册里大量文件是「IMG_20261118 123456.jpg」这种带空格的名字，
    # 一旦 tar 的清单处理有问题，这些文件会静默备份失败 —— 必须真跑一遍。
    if tar_selftest; then
        echo "[ OK ] tar 能正确处理中文与空格文件名"
    else
        echo "[FAIL] tar 处理中文/空格文件名异常，含这类名字的文件备份不了"
        _bad=1
    fi

    echo "[INFO] 内部存储文件系统 $(fs_type_of "$SDCARD_ROOT")"

    if [ "$_bad" = "1" ]; then
        echo ""
        echo "存在阻断问题，请先修复"
        return 1
    fi
    echo ""
    echo "自检通过"
}

# Select a mounted backup volume without requiring it to be writable. Health
# checks and restore previews are read-only and must still work on a read-only
# disk so a user can diagnose the reason backups cannot run.
_find_snapshot_mount() {
    if [ -n "$SSD_MOUNT" ] && [ -d "$SSD_MOUNT/$BACKUP_NAME/snapshots" ]; then
        MNT="$SSD_MOUNT"
        return 0
    fi
    scan_usb_cands 1
    _found=""
    while IFS='|' read -r _m _v _f _w _o _why; do
        [ -d "$_m/$BACKUP_NAME/snapshots" ] || continue
        [ -z "$SSD_VID" ] || case "$_v" in *"$SSD_VID"*) ;; *) continue ;; esac
        if [ -n "$_found" ]; then
            echo "发现多块有备份的硬盘，请设置 SSD_VID" >&2
            return 3
        fi
        _found="$_m"
    done < "$CAND_FILE"
    [ -n "$_found" ] || return 1
    MNT="$_found"
    return 0
}

_resolve_read_target() {  # $1 snapshot ID or latest
    TARGET="${1:-latest}"
    [ "$TARGET" = latest ] && TARGET=$(latest_snapshot "$SNAPDIR")
    valid_snapshot_id "$TARGET" && [ -d "$SNAPDIR/$TARGET" ] || return 1
    resolve_restore_chain
}

# Preview checks archive presence only. Full tar parsing/payload reads belong to
# `health`; doing them twice here would stall the confirmation dialog on large
# multi-hundred-GB disks before the user can even confirm a restore.
_plan_has_archive() {  # <dir> <base>
    [ -s "$1/$2.tar" ] && return 0
    for _pa in "$1/$2".part-*; do [ -s "$_pa" ] && return 0; done
    for _pa in "$1/$2".capture-*.tar "$1/$2".capture-*.part-*; do [ -s "$_pa" ] && return 0; done
    return 1
}

restore_plan_presence() {
    _missing=0
    for _vf_s in $CHAIN; do
        [ "$(meta_get "$SNAPDIR/$_vf_s/meta.conf" type)" = full ] || continue
        for _vf_kind in sdcard $(data_manifest_categories "$SNAPDIR/$_vf_s"); do
            [ "$MODE" = app ] && [ "$_vf_kind" = sdcard ] && continue
            [ "$MODE" = apps ] && [ "$_vf_kind" = sdcard ] && continue
            [ "$MODE" = files ] && [ "$_vf_kind" != sdcard ] && continue
            if category_is_wechat_external "$_vf_kind" && [ -n "${ONLY_APP:-}" ] && [ "$ONLY_APP" != com.tencent.mm ]; then
                continue
            fi
            _vf_mf="$SNAPDIR/$_vf_s/manifest/$_vf_kind.tsv"
            [ -s "$_vf_mf" ] || continue
            if [ "$_vf_kind" = sdcard ]; then
                _plan_has_archive "$SNAPDIR/$_vf_s/$_vf_kind" data || _missing=$((_missing + 1))
                continue
            fi
            if category_is_wechat_external "$_vf_kind"; then
                _plan_has_archive "$SNAPDIR/$_vf_s/$_vf_kind" data || _missing=$((_missing + 1))
                continue
            fi
            _expected="$STATE/.plan-expected.$$"
            cut -f3 "$_vf_mf" | cut -d/ -f1 | {
                if [ -n "$ONLY_APP" ]; then grep -x "$ONLY_APP"; else cat; fi
            } | LC_ALL=C sort -u > "$_expected"
            while IFS= read -r _pkg; do
                [ -n "$_pkg" ] || continue
                _plan_has_archive "$SNAPDIR/$_vf_s/$_vf_kind" "$_pkg" || _missing=$((_missing + 1))
            done < "$_expected"
            rm -f "$_expected"
        done
    done
    echo "$_missing"
}

cmd_restore_plan() {
    _id="latest"
    ONLY_APP=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --app)
                shift
                [ "$#" -gt 0 ] || { echo "--app 缺少包名"; return 2; }
                ONLY_APP="$1"
                printf '%s\n' "$ONLY_APP" | LC_ALL=C grep -Eq '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$' || return 2
                ;;
            -*) echo "未知选项: $1"; return 2 ;;
            *) _id="$1" ;;
        esac
        shift
    done
    acquire_lock || { echo "有任务正在运行，请稍后重试"; return 3; }
    _find_snapshot_mount || { release_lock; echo "没有找到包含快照的移动硬盘"; return 1; }
    VROOT="$MNT/$BACKUP_NAME"; SNAPDIR="$VROOT/snapshots"
    _resolve_read_target "$_id" || { release_lock; echo "目标快照或依赖链无效"; return 1; }
    if [ -n "$ONLY_APP" ]; then
        snapshot_has_app_data "$SNAPDIR/$TARGET" "$ONLY_APP" || {
            release_lock; echo "目标快照没有该应用的数据"; return 1;
        }
        _scope="app:$ONLY_APP"
        _files=0
        _apps=1
        _bytes=$(for _cat in $(app_data_categories "$SNAPDIR/$TARGET"); do
            awk -F"$TAB" -v p="$ONLY_APP" '($3 ~ ("^" p "/")) {s+=$1} END{print s+0}' \
                "$SNAPDIR/$TARGET/manifest/$_cat.tsv" 2>/dev/null
        done | awk '{s+=$1} END{printf "%.0f",s}')
        if [ "$ONLY_APP" = com.tencent.mm ]; then
            _exbytes=$(for _cat in $(wechat_external_categories "$SNAPDIR/$TARGET"); do
                awk -F"$TAB" '{s+=$1} END{print s+0}' \
                    "$SNAPDIR/$TARGET/manifest/$_cat.tsv" 2>/dev/null
            done | awk '{s+=$1} END{printf "%.0f",s}')
            _bytes=$(awk -v a="$_bytes" -v b="$_exbytes" 'BEGIN{printf "%.0f",a+b}')
        fi
        MODE=app
    else
        _scope="all"
        _files=$(awk -F"$TAB" 'NF>=3 {n++} END{print n+0}' "$SNAPDIR/$TARGET/manifest/sdcard.tsv" 2>/dev/null)
        _apps=$(for _cat in $(app_data_categories "$SNAPDIR/$TARGET"); do
            awk -F"$TAB" 'NF>=3 {split($3,parts,"/"); if(parts[1]!="") a[parts[1]]=1} END{for(pkg in a)n++;print n+0}' \
                "$SNAPDIR/$TARGET/manifest/$_cat.tsv" 2>/dev/null
        done | awk '{s+=$1} END{print s+0}')
        _bytes=$(meta_get "$SNAPDIR/$TARGET/meta.conf" covered)
        MODE=all
    fi
    _missing=$(restore_plan_presence)
    if [ "${_missing:-0}" -gt 0 ]; then
        release_lock
        echo "还原计划发现 ${_missing} 个缺失的基线归档"
        return 1
    fi
    case "$_bytes" in ''|*[!0-9]*) _bytes=0 ;; esac
    _warn=$(meta_get "$SNAPDIR/$TARGET/meta.conf" scan_warn)
    _backup_apps=$(meta_get "$SNAPDIR/$TARGET/meta.conf" backup_apps)
    _scan_report=$(meta_get "$SNAPDIR/$TARGET/meta.conf" appdata_scan_report)
    _deleted=0
    if [ -z "$ONLY_APP" ]; then
        for _s in $CHAIN; do
            _n=$(cat "$SNAPDIR/$_s/deleted/sdcard.txt" 2>/dev/null | wc -l | tr -d ' ')
            _deleted=$((_deleted + ${_n:-0}))
        done
    fi
    _removed=0
    [ -s "$VROOT/.removed.tsv" ] && _removed=$(wc -l < "$VROOT/.removed.tsv" | tr -d ' ')
    _sd_bytes=$(awk -F"$TAB" 'NF>=3{s+=$1} END{printf "%.0f",s+0}' \
        "$SNAPDIR/$TARGET/manifest/sdcard.tsv" 2>/dev/null)
    _app_bytes=$(for _cat in $(app_data_categories "$SNAPDIR/$TARGET"); do
        awk -F"$TAB" 'NF>=3{s+=$1} END{printf "%.0f\n",s+0}' \
            "$SNAPDIR/$TARGET/manifest/$_cat.tsv" 2>/dev/null
    done | awk '{s+=$1} END{printf "%.0f",s+0}')
    _wex_bytes=$(for _cat in $(wechat_external_categories "$SNAPDIR/$TARGET"); do
        awk -F"$TAB" 'NF>=3{s+=$1} END{printf "%.0f\n",s+0}' \
            "$SNAPDIR/$TARGET/manifest/$_cat.tsv" 2>/dev/null
    done | awk '{s+=$1} END{printf "%.0f",s+0}')
    _failed_apps=$(cat "$SNAPDIR/$TARGET"/scan-report-appdata*.tsv \
        "$SNAPDIR/$TARGET"/scan-report-userde*.tsv \
        "$SNAPDIR/$TARGET"/scan-report-wechat_external*.tsv 2>/dev/null | \
        awk -F"$TAB" '$3=="pack_failed" || $3=="partial" || $3=="unreadable" || $3=="retained_failed" {
            if($2!="") print $2 ":" $3 ":" $5
        }' | LC_ALL=C sort -u | paste -sd, - 2>/dev/null)
    [ -n "$_failed_apps" ] || _failed_apps=-
    _risk="恢复前将先在硬盘建立保护点；默认不按删除记录清理后来新增的文件。"
    [ "$_warn" != 1 ] || _risk="$_risk 该快照有应用遗漏，缺失内容不能靠旧版本自动补造。"
    printf 'target=%s\nchain=%s\ntime=%s\nscope=%s\ncovered_bytes=%s\nfiles=%s\napps=%s\nscan_warn=%s\nchain_deletions=%s\nremoved_exclusions=%s\nbaseline_archives=present\nsdcard_bytes=%s\nappdata_bytes=%s\nwechat_external_bytes=%s\nfailed_apps=%s\nprotection_required=1\nprotection_available=1\nwechat_transaction_consistent=0\nvault_original_export=0\nrisk=%s\n' \
        "$TARGET" "$CHAIN" "$(meta_get "$SNAPDIR/$TARGET/meta.conf" time)" "$_scope" \
        "$_bytes" "${_files:-0}" "${_apps:-0}" "${_warn:-0}" "${_deleted:-0}" "${_removed:-0}" \
        "${_sd_bytes:-0}" "${_app_bytes:-0}" "${_wex_bytes:-0}" "$_failed_apps" "$_risk"
    _plan_rc=$?
    release_lock
    return "$_plan_rc"
}

_health_one() {  # target already resolved; return 0 healthy, 6 warning, 1 failed
    local _warn _backup_apps _scan_report _failed _wex_failed _ho_msg _ho_rc
    TARGET="$1"
    if ! resolve_restore_chain; then
        health_record "$SNAPDIR/$TARGET" error full "依赖链不完整，无法恢复"
        echo "[FAIL] $TARGET 依赖链不完整"
        return 1
    fi
    if [ ! -f "$SNAPDIR/$TARGET/meta.conf" ]; then
        echo "[FAIL] $TARGET 缺少 meta.conf"
        return 1
    fi
    _warn=$(meta_get "$SNAPDIR/$TARGET/meta.conf" scan_warn)
    _backup_apps=$(meta_get "$SNAPDIR/$TARGET/meta.conf" backup_apps)
    _scan_report=$(meta_get "$SNAPDIR/$TARGET/meta.conf" appdata_scan_report)
    MODE=all
    ONLY_APP=""
    HEALTH_FULL_READ=1
    RESTORE_PREFLIGHT_SILENT=1
    if ! restore_preflight; then
        RESTORE_PREFLIGHT_SILENT=0
        health_record "$SNAPDIR/$TARGET" error full "深度检查失败：归档或路径不可完整读取"
        echo "[FAIL] $TARGET 归档或路径检查失败"
        return 1
    fi
    RESTORE_PREFLIGHT_SILENT=0
    HEALTH_FULL_READ=0
    _failed=$(meta_get "$SNAPDIR/$TARGET/meta.conf" appdata_scan_failed)
    _wex_failed=$(meta_get "$SNAPDIR/$TARGET/meta.conf" wechat_external_scan_failed)
    case "$_warn:$_failed:$_wex_failed:$_backup_apps:$_scan_report" in
        1:*|*:[1-9]*:*:*|*:*:[1-9]*:*:*)
            _ho_msg="深度检查可读；记录有应用或微信外部数据遗漏，失败应用 ${_failed:-?}，微信外部 ${_wex_failed:-0}"
            health_record "$SNAPDIR/$TARGET" warn full "$_ho_msg"
            echo "[WARN] $TARGET $_ho_msg"
            return 6 ;;
        *:*:*:0:*|*:*:*:1:0|*:*:*::)
            _ho_msg="归档可读，但缺少逐包应用扫描结果，不能证明应用数据完整"
            health_record "$SNAPDIR/$TARGET" unverified full "$_ho_msg"
            echo "[UNVERIFIED] $TARGET $_ho_msg"
            return 7 ;;
        *)
            _ho_msg="深度检查通过：依赖链、路径与 tar 归档可读取；未做逐字节校验和"
            health_record "$SNAPDIR/$TARGET" ok full "$_ho_msg"
            echo "[ OK ] $TARGET $_ho_msg"
            return 0 ;;
    esac
}

cmd_health() {
    local _id="${1:-latest}" _health_failed=0 _health_warned=0 _health_unverified=0 _health_checked=0 _r _s
    acquire_lock || { echo "有任务正在运行，请稍后重试"; return 3; }
    trap 'op15_on_signal' INT TERM HUP
    prog_init 0 "检查备份归档"
    prog_scan 1
    _find_snapshot_mount || { prog_finish error; release_lock; echo "没有找到包含快照的移动硬盘"; return 1; }
    VROOT="$MNT/$BACKUP_NAME"; SNAPDIR="$VROOT/snapshots"
    if [ "$_id" = all ]; then
        for _s in $(list_snapshots "$SNAPDIR"); do
            prog_item "$_s"
            _health_one "$_s"; _r=$?
            _health_checked=$((_health_checked + 1))
            case "$_r" in
                0) ;; 6) _health_warned=$((_health_warned + 1)) ;;
                7) _health_unverified=$((_health_unverified + 1)) ;;
                *) _health_failed=$((_health_failed + 1)) ;;
            esac
        done
    else
        _resolve_read_target "$_id" || { prog_finish error; release_lock; echo "目标快照或依赖链无效"; return 1; }
        prog_item "$TARGET"
        _health_one "$TARGET"; _r=$?
        _health_checked=1
        case "$_r" in 0) ;; 6) _health_warned=1 ;; 7) _health_unverified=1 ;; *) _health_failed=1 ;; esac
    fi
    echo "checked=$_health_checked warn=$_health_warned unverified=$_health_unverified failed=$_health_failed"
    if [ "$_health_failed" != 0 ] || [ "$_health_checked" = 0 ]; then
        prog_finish error; release_lock; return 1
    fi
    if [ "$_health_warned" != 0 ] || [ "$_health_unverified" != 0 ]; then
        prog_finish warning
    else
        prog_finish done
    fi
    release_lock
    [ "$_health_warned" = 0 ] || return 6
    [ "$_health_unverified" = 0 ] || return 7
    return 0
}

cmd_prune() {
    _cfg_mount || { echo "未检测到移动硬盘"; return 1; }
    [ -d "$SNAPDIR" ] || { echo "无快照"; return 0; }
    # 清理一条 190GB 的链要删上百万个文件，几分钟很正常。
    # 不加锁的话这期间用户点「立即备份」，备份会拿一条正在被删的快照当基线，
    # 轻则这次增量白打，重则基线的清单刚读完就没了，直接算成全量。
    if ! acquire_lock; then
        echo "有备份/还原任务正在运行，等它结束再清理"
        return 3
    fi
    trap 'op15_on_signal' INT TERM HUP
    _prune_latest=$(latest_snapshot "$SNAPDIR")
    if [ -n "$_prune_latest" ] && [ "$(meta_get "$SNAPDIR/$_prune_latest/meta.conf" scan_warn)" = 1 ]; then
        log "!! 最近备份仍有未更新的软件，旧历史可能保存其可用版本；暂不按批次清理"
        release_lock
        return 6
    fi
    prune_snapshots "$SNAPDIR"
    release_lock
    echo "清理完成，当前快照："
    list_snapshots "$SNAPDIR"
    return 0
}

# ------------------------------------------------------------------
# 给 WebUI / 脚本用的机器可读状态（每行 key=value）
#
# 这个函数被面板每 15 秒调一次，必须「快」。
# 绝对不能在这里对快照目录做 du：190GB 的目录 du 一次要几十秒，
# 面板会一直卡在「检测中」，任务按钮也点不动。
# 快照体积改用各快照 meta.conf 里的 bytes 累加，毫秒级。
# ------------------------------------------------------------------
cmd_info() {
    echo "ver=$MODVER"
    echo "model=$(getprop ro.product.model) / $(getprop ro.product.device)"
    echo "android=$(getprop ro.build.version.release)"
    echo "battery=$(batt_level)"
    echo "scope=$BACKUP_SCOPE"
    echo "appmode=$APP_MODE"
    echo "autobk=$AUTO_BACKUP"
    echo "snapname=$BACKUP_NAME"
    _watch_pid=$(cat "$STATE/watch.lock/pid" 2>/dev/null)
    case "$_watch_pid" in ''|*[!0-9]*) _watch_pid=0 ;; esac
    if [ "$_watch_pid" -gt 1 ] && kill -0 "$_watch_pid" 2>/dev/null; then
        echo "watch=1"
    else
        echo "watch=0"
    fi

    if _cfg_mount 1 1 2>/dev/null; then
        echo "disk=$MNT"
        echo "diskv=${MNT##*/}"
        # 卷标就是用户在电脑上看到的那块盘的名字。它只在备份时读一次真实值
        # （blkid 要碰块设备），平时读缓存，省掉每两秒一次的无谓 IO。
        _lb=$(cat "$STATE/.label-${MNT##*/}" 2>/dev/null)
        [ -n "$_lb" ] || _lb=$(disk_label "$MNT")
        echo "disklabel=$_lb"
        echo "disktype=$(fs_type_of "$MNT")"
        echo "diskfree=$(hsize_kb "$(free_kb_disk "$MNT" "$VROOT")")"
        if [ -d "$SNAPDIR" ]; then
            echo "snapcount=$(list_snapshots "$SNAPDIR" | grep -c .)"
            _ls=$(latest_snapshot "$SNAPDIR")
            echo "lastsnap=$_ls"
            # 上一次备份：写了多少 / 统计了多少（增量时前者远小于后者）
            echo "lastbytes=$(meta_get "$SNAPDIR/$_ls/meta.conf" bytes)"
            echo "lastcovered=$(meta_get "$SNAPDIR/$_ls/meta.conf" covered)"
            echo "lastscanwarn=$(meta_get "$SNAPDIR/$_ls/meta.conf" scan_warn)"
            _sz=$(awk -F= '/^bytes=/{ s += $2 } END { printf "%.0f", s }' \
                  "$SNAPDIR"/*/meta.conf 2>/dev/null)
            case "$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
            echo "snapsize=$(hsize "$_sz")"
        else
            echo "snapcount=0"
            echo "lastsnap="
            echo "lastbytes=0"
            echo "lastcovered=0"
            echo "lastscanwarn="
            echo "snapsize=0B"
        fi
    else
        echo "disk="
        echo "diskv="
        echo "disklabel="
        echo "disktype="
        echo "diskfree="
        echo "snapcount=0"
        echo "lastsnap="
        echo "lastscanwarn="
        echo "snapsize=0B"
    fi

    # 锁目录残留（进程被 kill）时不能一直显示「运行中」
    _busy=0
    lock_is_live && _busy=1
    echo "busy=$_busy"
    echo "bin=$([ -x "$BASE/bin/op15backup" ] && echo 1 || echo 0)"
    return 0
}

# ---- 已删除清单（App 的快照详情里左滑删除 / 右滑恢复走这两个命令） ----
# 删除是「真删」：记进盘上的 .removed.tsv，下次备份就不再包含它，
# 还原时也会把设备上的同名文件清掉。盘上已经备份的旧数据不动，所以还能滑回来。

cmd_rmitem() {
    acquire_lock || { echo "有任务正在运行，请稍后重试"; return 3; }
    _cmd_rmitem_locked "$@"
    _removed_rc=$?
    release_lock
    return "$_removed_rc"
}

_cmd_rmitem_locked() {  # <cat|dir|file|app|apk> <key> [size]
    _k="${1:-}"; _key="${2:-}"; _sz="${3:-0}"
    case "$_k" in
        cat|dir|file|app|apk) ;;
        *) echo "用法: op15backup rmitem <cat|dir|file|app|apk> <key> [size]"; return 2 ;;
    esac
    [ -n "$_key" ] || { echo "缺少 key"; return 2; }
    safe_relative_path "$_key" || { echo "无效的 key"; return 2; }
    _cfg_mount || return 1
    removed_add "$_k" "$_key" "$_sz" || return 1
    echo "ok"
}

cmd_unrmitem() {
    acquire_lock || { echo "有任务正在运行，请稍后重试"; return 3; }
    _cmd_unrmitem_locked "$@"
    _removed_rc=$?
    release_lock
    return "$_removed_rc"
}

_cmd_unrmitem_locked() {  # <cat|dir|file|app|apk> <key> [--expect-vid=...]
    _k="${1:-}"; _key="${2:-}"
    case "$_k" in
        cat|dir|file|app|apk) ;;
        *) echo "用法: op15backup unrmitem <kind> <key>"; return 2 ;;
    esac
    safe_relative_path "$_key" || { echo "无效的 key"; return 2; }
    _cfg_mount || return 1
    if [ -n "${3:-}" ]; then
        case "$3" in
            --expect-vid=*) [ "${3#--expect-vid=}" = "${MNT##*/}" ] || { echo "硬盘已变化，请重新读取排除项"; return 2; } ;;
            *) return 2 ;;
        esac
    fi
    removed_remove "$_k" "$_key" || return 1
    echo "ok"
}

cmd_lsrm() {
    _cfg_mount 1 1 2>/dev/null || return 1
    removed_list
    return 0
}

# App 通过模块命令修改配置/确认结果/重启监听，不再自己写运行状态文件。
cmd_setconf() {
    _set_key="${1:-}"; _set_value="${2:-}"
    case "$_set_key" in
        AUTO_BACKUP|BACKUP_FILES|BACKUP_APKS|BACKUP_APP_DATA|BACKUP_DE|BACKUP_VAULT_VIDEO_ORIGINALS)
            case "$_set_value" in 0|1) ;; *) echo "开关值必须是 0 或 1"; return 2 ;; esac ;;
        APP_BLACKLIST)
            # Accept package names only; values are persisted as quoted shell data.
            case "$_set_value" in *[!A-Za-z0-9_.\ ]*) return 2 ;; esac ;;
        KEEP_FULL)
            case "$_set_value" in ''|*[!0-9]*) return 2 ;; esac
            [ "$_set_value" -ge 1 ] && [ "$_set_value" -le 99 ] || return 2 ;;
        *) echo "不支持的配置项"; return 2 ;;
    esac
    acquire_lock || { echo "任务进行中，请结束后修改设置"; return 3; }
    awk -v k="$_set_key" -v v="$_set_value" '
        index($0, k "=")==1 {print k "=\"" v "\""; found=1; next}
        {print} END{if (!found) print k "=\"" v "\""}
    ' "$CFG" > "$CFG.new.$$" && mv -f "$CFG.new.$$" "$CFG"
    _set_rc=$?
    release_lock
    return "$_set_rc"
}

cmd_restart_watch() {
    # 兼容升级前没有 watch.lock 的监听；完整匹配脚本 argv，避免误杀包装 shell。
    for _legacy_pid in $(pgrep -f "^[^ ]*sh $BASE/lib/watch.sh$" 2>/dev/null); do
        [ "$_legacy_pid" = "$$" ] || kill "$_legacy_pid" 2>/dev/null
    done
    _watch_pid=$(cat "$STATE/watch.lock/pid" 2>/dev/null)
    case "$_watch_pid" in ''|*[!0-9]*) _watch_pid=0 ;; esac
    if [ "$_watch_pid" -gt 1 ] && [ "$_watch_pid" != "$$" ] && kill -0 "$_watch_pid" 2>/dev/null; then
        kill "$_watch_pid" 2>/dev/null
        sleep 1
        kill -0 "$_watch_pid" 2>/dev/null && kill -9 "$_watch_pid" 2>/dev/null
    fi
    [ "$AUTO_BACKUP" = 1 ] || return 0
    OP15_WATCH_SKIP_PRESENT=0
    [ "${1:-}" != --skip-present ] || OP15_WATCH_SKIP_PRESENT=1
    export OP15_WATCH_SKIP_PRESENT
    OP15_WATCH_NOW=1 setsid "${OP15_SH:-/system/bin/sh}" "$BASE/lib/watch.sh" >/dev/null 2>&1 < /dev/null &
    return 0
}
