#!/system/bin/sh
# WeChat is archived as application files. This module never launches, taps,
# pauses, freezes, force-stops or otherwise operates the WeChat UI.

WECHAT_PACKAGE="com.tencent.mm"
WECHAT_STATE="$STATE/wechat-auto.conf"

wechat_state_get() {
    sed -n "s/^$1=//p" "$WECHAT_STATE" 2>/dev/null | tail -1
}

wechat_state_worker_alive() {
    local ws_pid
    ws_pid=$(wechat_state_get pid)
    case "$ws_pid" in
        ''|*[!0-9]*) return 1 ;;
        *) kill -0 "$ws_pid" 2>/dev/null ;;
    esac
}

# A dead worker must not leave a permanent "running" card after the phone
# reboots, the App is updated, or the previous process is interrupted.
wechat_clear_finished_or_stale() {
    local wc_st
    [ -s "$WECHAT_STATE" ] || return 0
    wc_st=$(wechat_state_get st)
    if [ "$wc_st" = running ] && wechat_state_worker_alive; then
        return 1
    fi
    rm -f "$WECHAT_STATE"
}

wechat_state_write() { # st mode phase pc detail title disk
    local ww_tmp
    ww_tmp=$(mktemp "$STATE/.wechat-state.XXXXXX") || return 1
    {
        printf 'st=%s\n' "${1:-idle}"
        printf 'mode=%s\n' "${2:-}"
        printf 'phase=%s\n' "${3:-}"
        printf 'pc=%s\n' "${4:-0}"
        printf 'detail=%s\n' "${5:-}"
        printf 'title=%s\n' "${6:-}"
        printf 'disk=%s\n' "${7:-}"
        printf 'pid=%s\n' "$$"
        printf 'updated=%s\n' "$(date +%s)"
        printf 'updated_text=%s\n' "$(date '+%m-%d %H:%M:%S')"
    } > "$ww_tmp" || { rm -f "$ww_tmp"; return 1; }
    mv -f "$ww_tmp" "$WECHAT_STATE"
}

wechat_progress_write() { # mode phase pc detail disk
    local wp_pc="$3"
    case "$wp_pc" in ''|*[!0-9]*) wp_pc=0 ;; esac
    [ "$wp_pc" -gt 100 ] && wp_pc=100
    wechat_state_write running "$1" "$2" "$wp_pc" "$4" \
        "$([ "$1" = restore ] && echo '正在恢复微信数据' || echo '正在备份微信数据')" "${5:-}"
    log "[wechat-direct] $4 (${wp_pc}%)"
}

# cmd_backup/cmd_restore publish the authoritative whole-task progress in
# $PROG. Mirror that 0-100 progress into the WeChat card while the blocking
# command runs. Previously that card stayed at 10% until completion even when
# the main task was at 75%.
wechat_progress_monitor_start() { # mode disk
    WECHAT_MONITOR_RUN="$STATE/.wechat-monitor.$$"
    WECHAT_MONITOR_PID=""
    : > "$WECHAT_MONITOR_RUN" || return 1
    (
        _wpm_mode="$1"
        _wpm_disk="$2"
        while [ -f "$WECHAT_MONITOR_RUN" ] && kill -0 $$ 2>/dev/null; do
            if [ -s "$PROG" ]; then
                _wpm_st=$(awk -F= '$1=="st"{print substr($0,index($0,"=")+1);exit}' "$PROG" 2>/dev/null)
                _wpm_pc=$(awk -F= '$1=="pc"{print substr($0,index($0,"=")+1);exit}' "$PROG" 2>/dev/null)
                _wpm_phase=$(awk -F= '$1=="ph"{print substr($0,index($0,"=")+1);exit}' "$PROG" 2>/dev/null)
                _wpm_item=$(awk -F= '$1=="item"{print substr($0,index($0,"=")+1);exit}' "$PROG" 2>/dev/null)
                case "$_wpm_pc" in ''|*[!0-9]*) _wpm_pc=0 ;; esac
                [ "$_wpm_pc" -le 100 ] || _wpm_pc=100
                if [ "$_wpm_st" = running ]; then
                    _wpm_detail="正在处理 ${_wpm_phase:-微信数据}"
                    [ -z "$_wpm_item" ] || _wpm_detail="$_wpm_detail · $_wpm_item"
                    wechat_state_write running "$_wpm_mode" "${_wpm_phase:-直接读取微信文件}" \
                        "$_wpm_pc" "$_wpm_detail" \
                        "$([ "$_wpm_mode" = restore ] && echo '正在恢复微信数据' || echo '正在备份微信数据')" \
                        "$_wpm_disk"
                fi
            fi
            sleep 2
        done
    ) >/dev/null 2>&1 &
    WECHAT_MONITOR_PID=$!
}

wechat_progress_monitor_stop() {
    [ -z "${WECHAT_MONITOR_RUN:-}" ] || rm -f "$WECHAT_MONITOR_RUN"
    case "${WECHAT_MONITOR_PID:-}" in
        ''|*[!0-9]*) ;;
        *) wait "$WECHAT_MONITOR_PID" 2>/dev/null ;;
    esac
    WECHAT_MONITOR_RUN=""
    WECHAT_MONITOR_PID=""
}

wechat_finish() { # st mode pc detail title disk
    wechat_state_write "$1" "$2" finished "$3" "$4" "$5" "$6"
    log "[wechat-direct] ${4:-微信数据处理结束}"
}

cmd_wechat_auto_status() {
    if [ ! -s "$WECHAT_STATE" ]; then
        printf 'st=idle\nmode=\nphase=\npc=0\ndetail=尚未在机备备内直接备份或恢复微信数据\npid=\nupdated=\nalive=0\n'
        return 0
    fi
    local ws_st ws_mode ws_phase ws_pc ws_detail ws_title ws_disk ws_pid ws_updated ws_updated_text ws_alive=0
    ws_st=$(wechat_state_get st)
    ws_mode=$(wechat_state_get mode)
    ws_phase=$(wechat_state_get phase)
    ws_pc=$(wechat_state_get pc)
    ws_detail=$(wechat_state_get detail)
    ws_title=$(wechat_state_get title)
    ws_disk=$(wechat_state_get disk)
    ws_pid=$(wechat_state_get pid)
    ws_updated=$(wechat_state_get updated)
    ws_updated_text=$(wechat_state_get updated_text)
    if [ "$ws_st" = running ] && wechat_state_worker_alive; then
        ws_alive=1
    elif [ "$ws_st" = running ]; then
        # Present the effective state, not the dead process's last percentage.
        ws_st=error
        ws_phase=任务已中断
        ws_pc=0
        ws_detail="上次微信任务在处理中中断，手机未继续写入；请查看任务日志后重试"
        ws_title="微信数据处理中断"
    fi
    printf 'st=%s\nmode=%s\nphase=%s\npc=%s\ndetail=%s\ntitle=%s\ndisk=%s\npid=%s\nupdated=%s\nupdated_text=%s\nalive=%s\n' \
        "$ws_st" "$ws_mode" "$ws_phase" "${ws_pc:-0}" "$ws_detail" "$ws_title" "$ws_disk" \
        "$ws_pid" "$ws_updated" "$ws_updated_text" "$ws_alive"
}

wechat_pm_installed() {
    local wp_pm="$STATE/.wechat-pm.$$"
    if ! pm_capture "$wp_pm" path "$WECHAT_PACKAGE"; then
        echo "无法查询微信安装状态，请检查 Package Manager"
        return 1
    fi
    if ! grep -q '^package:' "$wp_pm" 2>/dev/null; then
        rm -f "$wp_pm"
        echo "未安装微信"
        return 1
    fi
    rm -f "$wp_pm"
    return 0
}

cmd_wechat_auto() { # backup|restore|status [--yes]
    local wa_mode="${1:-status}" wa_yes=0 wa_mount wa_vid wa_rc=0 wa_old_pid
    case "$wa_mode" in
        status) cmd_wechat_auto_status; return $? ;;
        backup|restore) ;;
        *) echo "用法: op15backup wechat-auto <backup|restore|status> [--yes]"; return 2 ;;
    esac
    shift
    [ "${1:-}" = "--yes" ] && wa_yes=1
    if [ "$wa_mode" = restore ] && [ "$wa_yes" != 1 ]; then
        echo "恢复会覆盖微信文件数据；必须由机备备确认后传入 --yes"
        return 2
    fi

    if [ "$(wechat_state_get st)" = running ]; then
        wa_old_pid=$(wechat_state_get pid)
        case "$wa_old_pid" in
            ''|*[!0-9]*) ;;
            *) if kill -0 "$wa_old_pid" 2>/dev/null; then echo "微信直读任务正在运行"; return 3; fi ;;
        esac
    fi

    wa_mount=$(find_ssd_mount 1 1 2>/dev/null)
    if [ -z "$wa_mount" ] || [ ! -d "$wa_mount" ]; then
        wechat_finish error "$wa_mode" 0 "当前硬盘未挂载；未读取或改写微信数据" \
            "微信数据处理未启动" ""
        echo "当前硬盘未挂载；请保持盘连接后再执行"
        return 4
    fi
    wa_vid=${wa_mount##*/}
    if ! wechat_pm_installed; then
        wechat_finish error "$wa_mode" 0 "未安装微信" "微信数据处理未启动" "$wa_vid"
        return 1
    fi

    if [ "$wa_mode" = backup ]; then
        wechat_progress_write backup "直接读取 CE/DE 文件" 10 \
            "正在读取微信应用数据并写入时间点" "$wa_vid"
        wechat_progress_monitor_start "$wa_mode" "$wa_vid"
        cmd_backup "--only-app=$WECHAT_PACKAGE" --apps-only "--expect-vid=$wa_vid"
        wa_rc=$?
        wechat_progress_monitor_stop
    else
        wechat_progress_write restore "直接写回 CE/DE 文件" 10 \
            "正在把最近微信快照写回手机" "$wa_vid"
        wechat_progress_monitor_start "$wa_mode" "$wa_vid"
        cmd_restore latest --app "$WECHAT_PACKAGE" --yes
        wa_rc=$?
        wechat_progress_monitor_stop
    fi

    case "$wa_rc" in
        0)
            wechat_finish done "$wa_mode" 100 \
                "$([ "$wa_mode" = restore ] && echo '微信数据已从最近快照直接恢复' || echo '微信数据已直接写入新时间点')" \
                "$([ "$wa_mode" = restore ] && echo '微信数据恢复完成' || echo '微信数据备份完成')" \
                "$wa_vid"
            ;;
        3)
            wechat_finish error "$wa_mode" 10 "已有其他备份或恢复任务正在运行" "微信任务未启动" "$wa_vid"
            ;;
        4)
            wechat_finish error "$wa_mode" 10 "手机尚未首次解锁，无法读取应用数据" "微信任务未启动" "$wa_vid"
            ;;
        6)
            wechat_finish error "$wa_mode" 100 "快照已提交，但微信文件存在遗漏；请重试补齐" "微信数据备份不完整" "$wa_vid"
            ;;
        *)
            wechat_finish error "$wa_mode" 10 \
                "$([ "$wa_mode" = restore ] && echo '微信数据恢复失败，请查看任务日志' || echo '微信数据备份失败，请查看任务日志')" \
                "微信数据处理失败" "$wa_vid"
            ;;
    esac
    return "$wa_rc"
}
