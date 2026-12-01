#!/system/bin/sh
# OP15 一键备份 - 还原流程

_inst_cache() {
    if [ "${APP_USER_ID:-0}" = 0 ]; then
        pm list packages 2>/dev/null | sed 's/^package://' | sort > "$STATE/.installed" 2>/dev/null
    else
        pm list packages --user "$APP_USER_ID" 2>/dev/null | sed 's/^package://' | sort > "$STATE/.installed" 2>/dev/null
    fi
    return 0
}

# 每次调 pm 要 200ms 上下。还原 750 个应用会查上千次，
# 直接查 pm 会让整个还原多花好几分钟，所以先落一份缓存到文件。
#
# 最后一层兜底很重要：pm 在系统刚起、system_server 还没就绪时会返回空，
# 那时如果只认 pm 的答案，整个还原会认为「一个应用都没装」然后全部跳过，
# 用户看到的就是「还原成功但数据全没了」。包目录还在就当作装过。
is_installed() {
    if [ -s "$STATE/.installed" ]; then
        grep -qx "$1" "$STATE/.installed" 2>/dev/null && return 0
    fi
    if [ "${APP_USER_ID:-0}" = 0 ]; then
        pm list packages "$1" 2>/dev/null | grep -qx "package:$1" && return 0
        [ -d "${APPDATA_DIR:-/data/data}/$1" ] && return 0
        [ -d "${USERDE_DIR:-/data/user_de/0}/$1" ] && return 0
    else
        pm list packages --user "$APP_USER_ID" "$1" 2>/dev/null | grep -qx "package:$1" && return 0
        [ -d "${DATA_USER_ROOT:-/data/user}/$APP_USER_ID/$1" ] && return 0
        [ -d "${DATA_USER_DE_ROOT:-/data/user_de}/$APP_USER_ID/$1" ] && return 0
    fi
    return 1
}

tmp_apkdir() { echo "${OP15_APK_TMP:-/data/local/tmp/op15restore}"; }

# 归档体积（KB）。分卷要全算上，否则一个 40GB 的包只会被记成一个分卷的大小。
arch_size_kb() {  # <归档文件>
    _ak=0
    case "$1" in
        *.part-*)
            _ap="${1%.part-*}"
            for _af in "$_ap".part-*; do
                [ -e "$_af" ] || continue
                _as=$(stat -c %s "$_af" 2>/dev/null)
                _ak=$((_ak + $(b2k "$_as")))
            done
            ;;
        *)
            _as=$(stat -c %s "$1" 2>/dev/null)
            _ak=$(b2k "$_as")
            ;;
    esac
    echo "$_ak"
}

# 推进进度并算出这一段的速度。
# 还原不需要磁盘采样：每解开一个包就是一次完整的工作量，
# 而且应用数据有几百个包，光按包推进就已经很细了。
restore_advance() {  # <这次完成的KB>
    _ra_kb=${1:-0}
    _ra_now=$(date +%s)
    _ra_dt=$((_ra_now - ${RA_T:-0}))
    [ "$_ra_dt" -lt 1 ] && _ra_dt=1
    RA_T=$_ra_now
    _ra_sp=$((_ra_kb / _ra_dt))
    prog_add_kb "$_ra_kb"
    prog_publish "$(_prog_num "$STATE/.prog.base")" "$_ra_sp" running
    return 0
}

# ------------------------------------------------------------------
# 还原应用数据
#
# 备份端是「文件级增量」：全量快照里放该应用的全部文件，增量快照只放变化的文件。
# 所以还原必须按链顺序重放，不能像以前那样只解最新那一包。
#
# 清空前先记下 uid 与 SELinux 标签：
#   - 目录是解包时以 root 现场建的，属主会变成 root，应用写不进去；
#   - root 在 app_data_file 目录里新建的文件会变成 system_data_file，应用直接读不到。
# 所以全部还原完再统一 chown/chcon 一次，不要每包重复扫。
# ------------------------------------------------------------------
_app_uid() {  # <pkg> <dir>
    _au=$(stat -c %u "$2" 2>/dev/null)
    case "$_au" in ''|*[!0-9]*|0) _au="" ;; esac
    if [ -z "$_au" ]; then
        if [ "${APP_USER_ID:-0}" = 0 ]; then
            _au=$(pm list packages -U "$1" 2>/dev/null | sed -n 's/.*uid:\([0-9][0-9]*\).*/\1/p' | head -1)
        else
            _au=$(pm list packages -U --user "$APP_USER_ID" "$1" 2>/dev/null | sed -n 's/.*uid:\([0-9][0-9]*\).*/\1/p' | head -1)
        fi
        case "$_au" in ''|*[!0-9]*|0) _au="" ;; esac
    fi
    echo "$_au"
}

# 记录 meta 并清空目录
prepare_app() {  # <pkg> <src>
    _pp_pkg="$1"
    _pp_src="$2"
    _pp_dir="$_pp_src/$_pp_pkg"
    _pp_meta="$STATE/.appmeta"

    is_installed "$_pp_pkg" || return 1

    if ! grep -q "^$_pp_pkg${TAB}" "$_pp_meta" 2>/dev/null; then
        _pp_uid=$(_app_uid "$_pp_pkg" "$_pp_dir")
        _pp_ctx=$(ls -Zd "$_pp_dir" 2>/dev/null | awk '{print $1}')
        case "$_pp_ctx" in *:s0*) ;; *) _pp_ctx="" ;; esac
        printf '%s\t%s\t%s\n' "$_pp_pkg" "${_pp_uid:--}" "${_pp_ctx:--}" >> "$_pp_meta"
    fi

    if [ -d "$_pp_dir" ]; then
        # 保留 lib 符号链接（它指向 /data/app 里的原生库目录）。
        # no_backup 也必须保留：这个目录被我们主动排除在备份之外，
        # 清掉之后就再也找不回来了（应用里标了 no_backup 的东西往往不小）。
        find "$_pp_dir" -mindepth 1 -maxdepth 1 \
            ! -name lib ! -name no_backup -exec rm -rf {} + 2>/dev/null
    else
        mkdir -p "$_pp_dir" 2>/dev/null
    fi
    return 0
}

# 全部还原完，按记录统一修属主与标签
finalize_apps() {  # <src>
    _fa_src="$1"
    _fa_meta="$STATE/.appmeta"
    [ -s "$_fa_meta" ] || return 0
    while IFS="$TAB" read -r _fa_p _fa_u _fa_c; do
        [ -n "$_fa_p" ] || continue
        _fa_dir="$_fa_src/$_fa_p"
        [ -d "$_fa_dir" ] || continue

        [ "$_fa_u" != "-" ] && [ -n "$_fa_u" ] && chown -R "$_fa_u:$_fa_u" "$_fa_dir" 2>/dev/null

        if [ "$_fa_c" != "-" ] && [ -n "$_fa_c" ]; then
            # 清空前记下的标签最准，原样打回去
            chcon -R "$_fa_c" "$_fa_dir" 2>/dev/null || _fa_c="-"
        fi

        if [ "$_fa_c" = "-" ] || [ -z "$_fa_c" ]; then
            # 没有记录（应用数据目录原本不存在，是 tar 现场建的）。
            # 这时里面的文件是 root 建的 system_data_file，应用直接读不到。
            # restorecon 会把包目录本身修成 app_data_file:s0:cXXX,cYYY，
            # 但没有分类的子目录会被打成 s0，所以先修顶层、拿到标签再整树打。
            restorecon "$_fa_dir" >/dev/null 2>&1
            _fa_c2=$(ls -Zd "$_fa_dir" 2>/dev/null | awk '{print $1}')
            case "$_fa_c2" in
                ''|*system_data_file*) : ;;   # 没修对就放弃，宁可不动也别乱打标签
                *) chcon -R "$_fa_c2" "$_fa_dir" 2>/dev/null ;;
            esac
        fi
    done < "$_fa_meta"
    return 0
}

# ------------------------------------------------------------------
# 补装缺失应用的 APK
# ------------------------------------------------------------------
restore_apks() {
    _seen=""
    for _s in $REV_CHAIN; do
        _d="$SNAPDIR/$_s"
        [ -d "$_d/apks" ] || continue
        for _pd in "$_d"/apks/*/; do
            [ -d "$_pd" ] || continue
            _pkg=$(basename "$_pd")
            [ -z "${ONLY_APP:-}" ] || [ "$_pkg" = "$ONLY_APP" ] || continue
            case " $_seen " in *" $_pkg "*) continue ;; esac
            _seen="$_seen $_pkg"
            # 只补装目标时间点仍在清单中的应用，不复活早已卸载的历史应用。
            if [ -f "$SNAPDIR/$TARGET/manifest/apks.tsv" ]; then
                awk -F"$TAB" -v p="$_pkg" '$1==p {found=1} END{exit !found}' \
                    "$SNAPDIR/$TARGET/manifest/apks.tsv" || continue
            fi

            if is_installed "$_pkg"; then
                continue
            fi

            if removed_has apk "$_pkg"; then
                log "  - 按还原删除策略跳过已排除的安装包 $_pkg"
                continue
            fi

            # 系统应用被卸载的情况，先尝试恢复原有安装
            if pm install-existing --user 0 "$_pkg" >/dev/null 2>&1; then
                log "  ~ 恢复系统应用 $_pkg"
                _inst_cache
                continue
            fi

            _files=$(ls "$_pd"*.apk 2>/dev/null)
            [ -n "$_files" ] || continue

            _tmp=$(tmp_apkdir)
            rm -rf "$_tmp"
            mkdir -p "$_tmp"
            _n=0
            for _f in $_files; do
                cp -f "$_f" "$_tmp/" 2>/dev/null && _n=$((_n + 1))
            done
            [ "$_n" -gt 0 ] || { rm -rf "$_tmp"; continue; }

            if [ "$_n" -gt 1 ]; then
                pm install-multiple -r -d "$_tmp"/*.apk >/dev/null 2>&1
            else
                pm install -r -d "$_tmp"/*.apk >/dev/null 2>&1
            fi

            _inst_cache
            if is_installed "$_pkg"; then
                log "  ~ 安装 $_pkg"
            else
                log "  ! 安装失败 $_pkg"
                _e=1
            fi
            rm -rf "$_tmp"
        done
    done
    return 0
}

# 清空任何应用目录前先读完整条链。损坏的旧归档不能在清空后才被发现。
restore_preflight() {
    for _vf_s in $CHAIN; do
        for _vf_kind in sdcard $(data_manifest_categories "$SNAPDIR/$_vf_s"); do
            { [ "$MODE" = apps ] || [ "$MODE" = app ]; } && [ "$_vf_kind" = sdcard ] && continue
            [ "$MODE" = files ] && [ "$_vf_kind" != sdcard ] && continue
            if category_is_wechat_external "$_vf_kind"; then
                [ "$MODE" = all ] || [ "$MODE" = apps ] || \
                    { [ "$MODE" = app ] && [ "${ONLY_APP:-}" = com.tencent.mm ]; } || continue
            fi
            # 完整基线里的清单有内容时，归档必须实际存在。
            if [ "$(meta_get "$SNAPDIR/$_vf_s/meta.conf" type)" = full ] && \
                [ -s "$SNAPDIR/$_vf_s/manifest/$_vf_kind.tsv" ]; then
                if [ "$_vf_kind" = sdcard ]; then
                    printf '%s\n' data > "$STATE/.restore.expected.$$"
                elif category_is_wechat_external "$_vf_kind"; then
                    printf '%s\n' data > "$STATE/.restore.expected.$$"
                else
                    cut -f3 "$SNAPDIR/$_vf_s/manifest/$_vf_kind.tsv" | cut -d/ -f1 \
                        | { if [ -n "${ONLY_APP:-}" ]; then grep -x "$ONLY_APP"; else cat; fi; } \
                        | LC_ALL=C sort -u > "$STATE/.restore.expected.$$"
                fi
                while IFS= read -r _vf_expected; do
                    [ -n "$_vf_expected" ] || continue
                    case " $APP_BLACKLIST " in *" $_vf_expected "*) continue ;; esac
                    _vf_found=0
                    for _vf_archive in "$SNAPDIR/$_vf_s/$_vf_kind/$_vf_expected.tar" \
                        "$SNAPDIR/$_vf_s/$_vf_kind/$_vf_expected".part-* \
                        "$SNAPDIR/$_vf_s/$_vf_kind/$_vf_expected".capture-*.tar \
                        "$SNAPDIR/$_vf_s/$_vf_kind/$_vf_expected".capture-*.part-*; do
                        [ -s "$_vf_archive" ] && _vf_found=1
                    done
                    [ "$_vf_found" = 1 ] || { log "!! 基线归档缺失：$_vf_kind/$_vf_expected"; return 1; }
                done < "$STATE/.restore.expected.$$"
            fi
            _vf_done=""
            for _vf_t in "$SNAPDIR/$_vf_s/$_vf_kind"/*.tar "$SNAPDIR/$_vf_s/$_vf_kind"/*.part-*; do
                [ -e "$_vf_t" ] || continue
                _vf_prefix=${_vf_t%.part-*}
                case " $_vf_done " in *" $_vf_prefix "*) continue ;; esac
                _vf_done="$_vf_done $_vf_prefix"
                [ "${RESTORE_PREFLIGHT_SILENT:-0}" = 1 ] || prog_item "${_vf_t##*/}"
                if { [ "$MODE" = apps ] || [ "$MODE" = app ]; } && \
                    [ -n "${ONLY_APP:-}" ] && ! category_is_wechat_external "$_vf_kind"; then
                    case "${_vf_t##*/}" in
                        "$ONLY_APP.tar"|"$ONLY_APP".part-*|"$ONLY_APP".capture-*) ;;
                        *) continue ;;
                    esac
                fi
                case "$_vf_t" in
                    *.part-*)
                        cat "$_vf_prefix".part-* | tar -tf - > "$STATE/.restore.list.$$" 2>>"$LOGF" ;;
                    *) tar -tf "$_vf_t" > "$STATE/.restore.list.$$" 2>>"$LOGF" ;;
                esac
                if [ "$?" != 0 ]; then
                    log "!! 归档损坏，保留设备现有数据：$_vf_t"
                    return 1
                fi
                if [ "${HEALTH_FULL_READ:-0}" = 1 ]; then
                    case "$_vf_t" in
                        *.part-*)
                            cat "$_vf_prefix".part-* | tar -xOf - >/dev/null 2>>"$LOGF"
                            _vf_read_rc=$?
                            ;;
                        *)
                            tar -xOf "$_vf_t" >/dev/null 2>>"$LOGF"
                            _vf_read_rc=$?
                            ;;
                    esac
                    if [ "$_vf_read_rc" != 0 ]; then
                        log "!! 归档内容无法完整读取，保留设备现有数据：$_vf_t"
                        return 1
                    fi
                fi
                while IFS= read -r _vf_path; do
                    safe_relative_path "$_vf_path" || { log "!! 归档含异常路径，中止还原"; return 1; }
                    if category_is_wechat_external "$_vf_kind"; then
                        case "$_vf_path" in
                            Android/data/com.tencent.mm/*|Android/media/com.tencent.mm/*) ;;
                            *) log "!! 微信外部归档含范围外路径，中止还原：$_vf_path"; return 1 ;;
                        esac
                    fi
                done < "$STATE/.restore.list.$$"
            done
        done
    done
    rm -f "$STATE/.restore.list.$$" "$STATE/.restore.expected.$$"
}

wechat_external_restore_selected() { # <category>
    _wxsel_kind="${1:-wechat_external}"
    case "$MODE" in
        files) return 1 ;;
        app)
            [ "${ONLY_APP:-}" = com.tencent.mm ] || return 1
            [ -s "$SNAPDIR/$TARGET/manifest/$_wxsel_kind.tsv" ]
            ;;
        appdata|userde) return 1 ;;
        *) [ -s "$SNAPDIR/$TARGET/manifest/$_wxsel_kind.tsv" ] ;;
    esac
}

wechat_external_prepare_live() { # <category> <storage root>
    _wxm_kind="$1"
    _wxm_root="$2"
    _wxm_meta="$STATE/.wechat-external-meta"
    : > "$_wxm_meta"
    APP_USER_ID=$(category_user "$_wxm_kind")
    _wxm_fallback_uid=$(_app_uid com.tencent.mm "$_wxm_root/Android/data/com.tencent.mm")
    _wxm_data_gid=$(stat -c %g "$_wxm_root/Android/data" 2>/dev/null)
    case "$_wxm_data_gid" in ''|*[!0-9]*) _wxm_data_gid=1078 ;; esac
    _wxm_media_gid=$(stat -c %g "$_wxm_root/Android/media" 2>/dev/null)
    case "$_wxm_media_gid" in ''|*[!0-9]*) _wxm_media_gid=1023 ;; esac
    _wxm_media_uid=$(stat -c %u "$_wxm_root/Android/media" 2>/dev/null)
    case "$_wxm_media_uid" in ''|*[!0-9]*) _wxm_media_uid=1023 ;; esac
    _wxm_data_ctx=$(ls -Zd "$_wxm_root/Android/data" 2>/dev/null | awk '{print $1}')
    case "$_wxm_data_ctx" in u:object_r:*:s0*) ;; *) _wxm_data_ctx="u:object_r:media_rw_data_file:s0" ;; esac
    _wxm_media_ctx=$(ls -Zd "$_wxm_root/Android/media" 2>/dev/null | awk '{print $1}')
    case "$_wxm_media_ctx" in u:object_r:*:s0*) ;; *) _wxm_media_ctx="u:object_r:media_rw_data_file:s0" ;; esac
    for _wxm_rel in $WECHAT_EXTERNAL_DIRS; do
        _wxm_dir="$_wxm_root/$_wxm_rel"
        _wxm_uid="-"; _wxm_gid="-"; _wxm_ctx="-"
        if [ -d "$_wxm_dir" ]; then
            _wxm_ids=$(stat -c '%u:%g' "$_wxm_dir" 2>/dev/null)
            case "$_wxm_ids" in
                *:*) _wxm_uid=${_wxm_ids%%:*}; _wxm_gid=${_wxm_ids#*:} ;;
            esac
            _wxm_ctx=$(ls -Zd "$_wxm_dir" 2>/dev/null | awk '{print $1}')
            case "$_wxm_ctx" in *:s0*) ;; *) _wxm_ctx="-" ;; esac
        fi
        if [ "$_wxm_uid" = "-" ]; then
            case "$_wxm_rel" in
                Android/data/*) _wxm_uid="${_wxm_fallback_uid:--}"; _wxm_gid="$_wxm_data_gid" ;;
                Android/media/*) _wxm_uid="$_wxm_media_uid"; _wxm_gid="$_wxm_media_gid" ;;
            esac
        fi
        if [ "$_wxm_ctx" = "-" ]; then
            case "$_wxm_rel" in Android/data/*) _wxm_ctx="$_wxm_data_ctx" ;; Android/media/*) _wxm_ctx="$_wxm_media_ctx" ;; esac
        fi
        printf '%s\t%s\t%s\t%s\n' "$_wxm_rel" "$_wxm_uid" "$_wxm_gid" "$_wxm_ctx" >> "$_wxm_meta" || return 1
        rm -rf "$_wxm_dir" 2>/dev/null || return 1
    done
    return 0
}

wechat_external_finalize_live() { # <storage root>
    _wxf_root="$1"
    [ -s "$STATE/.wechat-external-meta" ] || return 0
    while IFS="$TAB" read -r _wxf_rel _wxf_uid _wxf_gid _wxf_ctx; do
        _wxf_dir="$_wxf_root/$_wxf_rel"
        [ -d "$_wxf_dir" ] || continue
        if [ "${RESTORE_VERIFY_OWNER:-1}" = 1 ] && [ "$_wxf_uid" != "-" ] && [ "$_wxf_gid" != "-" ]; then
            chown -R "$_wxf_uid:$_wxf_gid" "$_wxf_dir" 2>/dev/null
        fi
        if [ "$_wxf_ctx" != "-" ]; then
            chcon -R "$_wxf_ctx" "$_wxf_dir" 2>/dev/null || \
                restorecon -R "$_wxf_dir" >/dev/null 2>&1
        else
            restorecon -R "$_wxf_dir" >/dev/null 2>&1
        fi
    done < "$STATE/.wechat-external-meta"
    rm -f "$STATE/.wechat-external-meta"
    return 0
}

restore_wechat_external() { # <category> <storage root>
    _wxr_kind="$1"
    _wxr_root="$2"
    wechat_external_restore_selected "$_wxr_kind" || return 0
    log "-> 还原微信共享存储数据（用户 $(category_user "$_wxr_kind")）"
    prog_phase "还原微信外部数据"
    wechat_external_prepare_live "$_wxr_kind" "$_wxr_root" || return 1
    _wxr_done=""
    for _wxr_s in $CHAIN; do
        for _wxr_t in "$SNAPDIR/$_wxr_s/$_wxr_kind"/*.tar \
            "$SNAPDIR/$_wxr_s/$_wxr_kind"/*.part-*; do
            [ -e "$_wxr_t" ] || continue
            case "$_wxr_t" in
                *.tar) _wxr_base="$_wxr_t" ;;
                *.part-*) _wxr_base="${_wxr_t%.part-*}" ;;
                *) continue ;;
            esac
            case " $_wxr_done " in *" $_wxr_base "*) continue ;; esac
            _wxr_done="$_wxr_done $_wxr_base"
            prog_item "微信共享存储 ${_wxr_s##*/}"
            extract_tar "$_wxr_root" "$_wxr_t" || _e=1
            restore_advance "$(arch_size_kb "$_wxr_t")"
        done
        _wxr_del="$SNAPDIR/$_wxr_s/deleted/$_wxr_kind.txt"
        if [ -f "$_wxr_del" ]; then
            while IFS= read -r _wxr_rp; do
                [ -n "$_wxr_rp" ] || continue
                safe_device_path "$_wxr_root" "$_wxr_rp" || { _e=1; continue; }
                case "$_wxr_rp" in
                    Android/data/com.tencent.mm/*|Android/media/com.tencent.mm/*)
                        rm -rf "$_wxr_root/$_wxr_rp" 2>/dev/null || _e=1 ;;
                    *) log "  ! 跳过微信范围外的删除记录：$_wxr_rp"; _e=1 ;;
                esac
            done < "$_wxr_del"
        fi
    done
    wechat_external_finalize_live "$_wxr_root" || _e=1
    return 0
}

# Shared by restore and the read-only planning / verification commands.
resolve_restore_chain() {  # globals SNAPDIR TARGET; sets CHAIN and REV_CHAIN
    CHAIN=""
    _cur="$TARGET"
    _guard=0
    while [ -n "$_cur" ] && [ "$_guard" -lt 999 ]; do
        _guard=$((_guard + 1))
        case " $CHAIN " in *" $_cur "*) log "!! 快照链存在循环"; return 1 ;; esac
        valid_snapshot_id "$_cur" || { log "!! 快照链含无效 ID"; return 1; }
        [ -d "$SNAPDIR/$_cur" ] || { log "!! 快照链断裂，缺少 $_cur"; return 1; }
        CHAIN="$_cur $CHAIN"
        _type=$(meta_get "$SNAPDIR/$_cur/meta.conf" type)
        [ "$_type" = full ] && break
        [ "$_type" = incr ] || { log "!! 快照类型无效"; return 1; }
        _nb=$(meta_get "$SNAPDIR/$_cur/meta.conf" base)
        if [ -z "$_nb" ] || [ ! -d "$SNAPDIR/$_nb" ]; then
            log "!! 快照链断裂，缺少基点 $_nb"
            return 1
        fi
        _cur="$_nb"
    done
    [ "$_type" = full ] || { log "!! 快照链未找到完整基线"; return 1; }
    REV_CHAIN=""
    for _s in $CHAIN; do REV_CHAIN="$_s $REV_CHAIN"; done
    return 0
}

# 只修正"本次真正还原过"的路径。
# 绝不能对整个 /data/media/0 递归 chown：Android/data 下的文件本来就属于各应用 uid，
# 统一改成 media_rw 会把应用写坏，而且几十万文件要跑很久。
#
# 为什么必须修：归档里只有文件条目，没有目录条目（tar -T 只喂了文件清单），
# 解包时父目录是 tar 以 root 现场建的，属主就成了 root。目录属主不对，
# 相册/文件管理会看不到里面内容，应用也写不进去。
#
# 顶层路径按行读（$STATE/.tops），不要 for 循环展开变量：
# 用户建的顶层目录可能叫「我的 视频」，按空格拆开后会去 chown 一个叫「我的」
# 的目录 —— 碰巧存在的话，就把不该动的目录改成 media_rw 了。
fix_sd_owner() {
    [ "${RESTORE_VERIFY_OWNER:-1}" = "1" ] || return 0
    [ -s "$STATE/.tops" ] || return 0
    while IFS= read -r _p; do
        [ -n "$_p" ] || continue
        case "$_p" in
            Android)
                # Android/data 和 Android/obb 下面是各应用自己的 uid，
                # 统一 chown 会把应用写坏，所以整块跳过。
                # 但 Android/media 是应用共享的媒体目录，我们备份了它，
                # 还原后如果属主是 root，相册、播放器全都读不到 —— 必须修。
                [ -e "$SDCARD_ROOT/Android/media" ] && \
                    chown -R 1023:1023 "$SDCARD_ROOT/Android/media" 2>/dev/null
                ;;
            *)
                [ -e "$SDCARD_ROOT/$_p" ] || continue
                chown -R 1023:1023 "$SDCARD_ROOT/$_p" 2>/dev/null
                ;;
        esac
    done < "$STATE/.tops"
    log "   已修正属主：$(tr '\n' ' ' < "$STATE/.tops" 2>/dev/null)"
    return 0
}

# 只对还原过的路径重打 SELinux 标签
fix_sd_context() {
    [ -s "$STATE/.tops" ] || return 0
    while IFS= read -r _p; do
        [ -n "$_p" ] || continue
        case "$_p" in
            Android)
                # 同样只碰 media：对 Android/data 做 restorecon 会把
                # 各应用数据的分类标签重置，应用直接起不来。
                [ -e "$SDCARD_ROOT/Android/media" ] && \
                    restorecon -R "$SDCARD_ROOT/Android/media" >/dev/null 2>&1
                ;;
            *)
                [ -e "$SDCARD_ROOT/$_p" ] && restorecon -R "$SDCARD_ROOT/$_p" >/dev/null 2>&1
                ;;
        esac
    done < "$STATE/.tops"
    return 0
}

# ------------------------------------------------------------------
cmd_restore() {
    TARGET="latest"
    YES=0
    MODE="all"
    EXACT=0
    APPLY_REMOVED=0
    FORCE=0
    PROTECT=0
    ONLY_APP=""

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --yes|-y)     YES=1 ;;
            --files-only) MODE="files" ;;
            --apps-only)  MODE="apps" ;;
            --exact|--apply-deletes) EXACT=1 ;;
            --apply-removed) APPLY_REMOVED=1 ;;
            --protect)    PROTECT=1 ;;
            --app)
                shift
                [ "$#" -gt 0 ] || { echo "--app 缺少包名"; return 2; }
                ONLY_APP="$1"
                printf '%s\n' "$ONLY_APP" | LC_ALL=C grep -Eq '^[A-Za-z0-9_.]+$' || {
                    echo "无效的应用包名"; return 2;
                }
                MODE="app"
                ;;
            --force)      FORCE=1 ;;
            -h|--help)
                echo "用法: op15backup restore [快照ID|latest] [--yes] [--apps-only|--files-only] [--app 包名] [--protect] [--apply-deletes] [--apply-removed] [--force]"
                return 0 ;;
            -*) echo "未知选项: $1"; return 2 ;;
            *)  TARGET="$1" ;;
        esac
        shift
    done
    if [ "$TARGET" != latest ]; then
        valid_snapshot_id "$TARGET" || { log "!! 无效的快照 ID"; return 2; }
    fi

    clean_logs
    log "==================== 还原开始 ===================="

    if ! acquire_lock; then
        log "有备份/还原任务正在运行，退出"
        return 3
    fi
    # 同 backup.sh：不挂 EXIT，只挂信号。
    trap 'op15_on_signal' INT TERM HUP

    MNT=$(find_ssd_mount)
    _rc=$?
    if [ "$_rc" != "0" ] || [ -z "$MNT" ]; then
        log "!! 未检测到可写的移动硬盘"
        notify "还原失败" "未检测到移动硬盘"
        release_lock
        return 1
    fi
    log "移动硬盘: $MNT (卷ID ${MNT##*/})"

    VROOT="$MNT/$BACKUP_NAME"
    SNAPDIR="$VROOT/snapshots"
    [ -d "$SNAPDIR" ] || {
        log "!! 硬盘上没有找到备份数据"
        notify "还原失败" "硬盘上没有备份数据"
        release_lock
        return 1
    }

    if [ "$TARGET" = "latest" ]; then
        TARGET=$(latest_snapshot "$SNAPDIR")
    fi
    valid_snapshot_id "$TARGET" || { log "!! 无效的快照 ID"; release_lock; return 2; }
    [ -n "$TARGET" ] && [ -d "$SNAPDIR/$TARGET" ] || {
        log "!! 快照不存在: $TARGET"
        release_lock
        return 1
    }

    # ---- 构建快照链 ----
    resolve_restore_chain || { release_lock; return 1; }

    if [ -n "$ONLY_APP" ]; then
        snapshot_has_app_data "$SNAPDIR/$TARGET" "$ONLY_APP" || {
            log "!! 目标快照没有应用数据：$ONLY_APP"
            release_lock
            return 1
        }
        log "单应用还原范围：$ONLY_APP"
    fi

    # ---- 设备校验 ----
    _dev_now=$(getprop ro.product.device)
    _dev_snap=$(meta_get "$SNAPDIR/$TARGET/meta.conf" device)
    if [ -n "$_dev_snap" ] && [ "$_dev_snap" != "$_dev_now" ] && [ "$FORCE" != "1" ]; then
        log "!! 快照来自设备 ${_dev_snap}，当前设备 ${_dev_now}，已中止（加 --force 强制）"
        release_lock
        return 1
    fi

    # ---- 计划 ----
    # 用 awk 累加而不是 shell 算术：meta.conf 里的 bytes 可能到 1e11 量级，
    # 而 mksh 的算术是 32 位的，直接相加会溢出成负数（显示成 -186GB 之类）。
    _total=$(for _s in $CHAIN; do meta_get "$SNAPDIR/$_s/meta.conf" bytes; done 2>/dev/null \
        | awk '{ s += $1 } END { printf "%.0f", s / 1024 }')
    case "$_total" in ''|*[!0-9]*) _total=0 ;; esac

    echo ""
    echo "目标快照 : $TARGET"
    echo "还原链   : $CHAIN"
    echo "快照时间 : $(meta_get "$SNAPDIR/$TARGET/meta.conf" time)"
    echo "数据量   : $(hsize_kb "$_total")"
    case "$MODE" in
        files) echo "范围     : 仅用户文件" ;;
        apps)  echo "范围     : 仅应用数据 + APK" ;;
        app)
            if [ "$ONLY_APP" = com.tencent.mm ]; then
                echo "范围     : 微信 CE、DE、Android/data 与 Android/media 文件数据"
            else
                echo "范围     : 仅应用 $ONLY_APP 的数据 + APK"
            fi
            ;;
        *)     echo "范围     : 用户文件 + 应用数据 + APK" ;;
    esac
    echo ""

    if [ "$YES" != "1" ]; then
        printf "确认还原请输入 YES: "
        read -r _ans
        [ "$_ans" = "YES" ] || { echo "已取消"; release_lock; return 1; }
    fi

    notify "还原中" "正在从 $TARGET 还原，请勿拔出硬盘"
    prog_init "$_total" "准备"
    RA_T=$(date +%s)
    _e=0

    if [ "$MODE" != "files" ] && ! ce_unlocked; then
        log "!! 手机尚未首次解锁，无法写入应用数据，请解锁后重试"
        notify "还原已中止" "请先解锁手机再还原应用数据"
        prog_finish error
        release_lock
        return 4
    fi

    prog_phase "校验备份归档"
    prog_scan 1
    if ! restore_preflight; then
        prog_finish error
        notify "还原已中止" "备份归档校验失败，设备现有数据未清空"
        release_lock
        return 1
    fi
    prog_scan 0

    if [ "$PROTECT" = 1 ]; then
        _safety_id=$(create_restore_protection)
        _safety_rc=$?
        if [ "$_safety_rc" != 0 ] || [ -z "$_safety_id" ]; then
            prog_finish error
            notify "还原未开始" "恢复前保护点建立失败，设备现有数据未改动"
            release_lock
            return 1
        fi
        log "-> 已启用恢复保护点：$_safety_id"
    fi

    # ---- 1. 补装 APK ----
    if [ "$MODE" != "files" ]; then
        log "-> 检查应用安装情况"
        prog_phase "检查应用安装"
        _inst_cache
        restore_apks
    fi

    # ---- 2. 用户文件 ----
    if [ "$MODE" != "apps" ] && [ "$MODE" != "app" ]; then
        log "-> 还原用户文件"
        prog_phase "还原用户文件"
        for _s in $CHAIN; do
            _d="$SNAPDIR/$_s"
            if [ -d "$_d/sdcard" ]; then
                # 去重：分卷会命中 .part-aa/.part-ab/... 多个文件，
                # 而 extract_tar 内部已经 cat 了全部分卷。不去重的话，
                # 一个 40GB 的用户文件归档会被原样解开 3 遍。
                _done=""
                for _t in "$_d"/sdcard/*; do
                    [ -e "$_t" ] || continue
                    case "$_t" in
                        *.tar)    _base="$_t" ;;
                        *.part-*) _base="${_t%.part-*}" ;;
                        *) continue ;;
                    esac
                    case " $_done " in *" $_base "*) continue ;; esac
                    _done="$_done $_base"
                    log "   快照 ${_s##*/}"
                    extract_tar "$SDCARD_ROOT" "$_t" || _e=1
                    restore_advance "$(arch_size_kb "$_t")"
                done
            fi
            if [ "$EXACT" = "1" ] && [ -f "$_d/deleted/sdcard.txt" ]; then
                while IFS= read -r _rp; do
                    [ -n "$_rp" ] || continue
                    safe_device_path "$SDCARD_ROOT" "$_rp" || { _e=1; continue; }
                    rm -rf "$SDCARD_ROOT/$_rp" 2>/dev/null || _e=1
                done < "$_d/deleted/sdcard.txt"
            fi
        done

        # 本次涉及到的顶层路径，收尾只处理这些。
        # 这里不能把 Android 整个排掉：Android/media 也在备份范围里，
        # 排掉之后它的属主和标签就没人修了（见 fix_sd_owner 里的分支）。
        for _s in $CHAIN; do
            _mf="$SNAPDIR/$_s/manifest/sdcard.tsv"
            [ -f "$_mf" ] && cut -f3 "$_mf" 2>/dev/null | cut -d/ -f1
        done | grep -v '^$' | sort -u > "$STATE/.tops" 2>/dev/null
    fi

    # ---- 3. 应用数据：按链顺序重放（增量包只含变化文件） ----
    if [ "$MODE" != "files" ]; then
        log "-> 还原应用数据"
        for _name in $(app_data_categories "$SNAPDIR/$TARGET"); do
            _src=$(category_source "$_name") || { _e=1; continue; }
            APP_USER_ID=$(category_user "$_name")
            _inst_cache

            if category_is_userde "$_name"; then
                prog_phase "还原设备加密数据"
            else
                prog_phase "还原应用数据"
            fi

            : > "$STATE/.appmeta"

            # 3.1 链上出现的应用，先统一清空一次
            # 归档可能是单个 .tar，也可能是 FAT32 上的 .part-aa/.part-ab 分卷。
            # 原实现只认 *.tar，分卷备份的应用在还原时会被整个漏掉。
            _plist=""
            for _s in $CHAIN; do
                for _t in "$SNAPDIR/$_s/$_name"/*.tar "$SNAPDIR/$_s/$_name"/*.part-*; do
                    [ -e "$_t" ] || continue
                    _b=$(basename "$_t")
                    _b="${_b%.tar}"
                    _b="${_b%%.part-*}"
                    _b="${_b%%.capture-*}"
                    case "$_b" in ''|.|..) continue ;; esac
                    [ -z "${ONLY_APP:-}" ] || [ "$_b" = "$ONLY_APP" ] || continue
                    _plist="$_plist $_b"
                done
            done
            _plist=$(printf '%s\n' $_plist | grep -v '^$' | sort -u | while read -r _p; do
                removed_has app "$_p" || printf '%s\n' "$_p"
            done | grep -v '^$' | sort -u)

            _prep=0
            for _pkg in $_plist; do
                # 清空前先确认这条链上确实还有东西能恢复。
                # 归档损坏或被人手工删掉时如果照样清空，这个应用的数据就永久没了。
                _has=0
                for _s in $CHAIN; do
                    if [ -s "$SNAPDIR/$_s/$_name/$_pkg.tar" ]; then
                        _has=1
                        break
                    fi
                    for _t in "$SNAPDIR/$_s/$_name/$_pkg".part-* \
                        "$SNAPDIR/$_s/$_name/$_pkg".capture-*.tar \
                        "$SNAPDIR/$_s/$_name/$_pkg".capture-*.part-*; do
                        [ -s "$_t" ] && { _has=1; break; }
                    done
                    [ "$_has" = "1" ] && break
                done
                if [ "$_has" != "1" ]; then
                    log "  - 跳过 ${_pkg}（链上没有有效归档，保留现有数据不动）"
                    continue
                fi

                if prepare_app "$_pkg" "$_src"; then
                    _prep=$((_prep + 1))
                else
                    log "  - 跳过 ${_pkg}（未安装）"
                fi
            done
            log "   待还原应用 ${_prep} 个"

            # 3.2 按快照链顺序解包，再应用该快照的删除记录
            # 每个包在每一层只解一次：分卷会命中多个 .part-* 文件，
            # 取其中一个交给 extract_tar，它内部会 cat 全部分卷。
            _okn=0
            for _s in $CHAIN; do
                for _pkg in $_plist; do
                    _rep_done=""
                    for _rep in "$SNAPDIR/$_s/$_name/$_pkg.tar" \
                        "$SNAPDIR/$_s/$_name/$_pkg".part-* \
                        "$SNAPDIR/$_s/$_name/$_pkg".capture-*.tar \
                        "$SNAPDIR/$_s/$_name/$_pkg".capture-*.part-*; do
                        [ -e "$_rep" ] || continue
                        _rep_base=$(basename "$_rep")
                        _rep_base="${_rep_base%.tar}"
                        _rep_base="${_rep_base%%.part-*}"
                        case " $_rep_done " in *" $_rep_base "*) continue ;; esac
                        _rep_done="$_rep_done $_rep_base"
                        is_installed "$_pkg" || continue
                        prog_item "$_pkg"
                        if extract_tar "$_src" "$_rep"; then
                            _okn=$((_okn + 1))
                        else
                            log "  ! $_pkg 解包失败（${_s##*/}/$_rep_base）"
                            _e=1
                        fi
                        restore_advance "$(arch_size_kb "$_rep")"
                    done
                done
                _dl="$SNAPDIR/$_s/deleted/$_name.txt"
            if [ -f "$_dl" ] && [ -z "${ONLY_APP:-}" ]; then
                    while IFS= read -r _rp; do
                        [ -n "$_rp" ] || continue
                        # 旧快照只记了包名（没有斜杠），误删整个应用风险太大，跳过
                        case "$_rp" in */*) ;; *) continue ;; esac
                        safe_device_path "$_src" "$_rp" || { _e=1; continue; }
                        _del_pkg=${_rp%%/*}
                        [ -z "${ONLY_APP:-}" ] || [ "$_del_pkg" = "$ONLY_APP" ] || continue
                        removed_has app "$_del_pkg" && continue
                        is_installed "$_del_pkg" || continue
                        rm -rf "$_src/$_rp" 2>/dev/null || _e=1
                    done < "$_dl"
                fi
            done
            log "   已解包 $_okn 个数据包"

            # 3.3 统一修属主与 SELinux 标签
            finalize_apps "$_src"
        done
        for _name in $(wechat_external_categories "$SNAPDIR/$TARGET"); do
            restore_wechat_external "$_name" "$(category_source "$_name")" || _e=1
        done
    fi

    # ---- 4. 收尾 ----
    if [ "$MODE" != "apps" ] && [ "$MODE" != "app" ]; then
        # 还原链会把旧快照里的文件解出来；用户主动删掉的那些不能跟着回来
        [ "$APPLY_REMOVED" = 1 ] && purge_removed_on_device
        log "-> 修正存储属性"
        fix_sd_owner
        fix_sd_context
    fi

    sync
    if [ "$_e" = 1 ]; then prog_finish error; else prog_finish done; fi
    log "还原完成，建议立即重启手机以完成后台权限与数据库重载"
    if [ "$_e" = "1" ]; then
        notify "还原完成(有告警)" "部分内容还原失败，详见 ${LOGF}，请重启手机"
    else
        notify "还原完成" "快照 $TARGET 已还原，请重启手机"
    fi

    release_lock
    log "==================== 还原结束 ===================="
    [ "$_e" = 0 ]
}
