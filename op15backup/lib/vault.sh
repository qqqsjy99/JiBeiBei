#!/system/bin/sh
# Direct export of OPLUS Private Safe videos as ordinary playable files.

VAULT_PACKAGE="com.oplus.encryption"
VAULT_DATA="${OP15_VAULT_DATA:-/data/data/$VAULT_PACKAGE}"
VAULT_DB="$VAULT_DATA/databases/encryption.db"
VAULT_PREFS="$VAULT_DATA/shared_prefs/encrypted_key_sp.xml"
VAULT_WORKER="dev.op15.control.vault.VaultVideoExportWorker"

vault_enabled() {
    [ "${BACKUP_VAULT_VIDEO_ORIGINALS:-1}" = "1" ]
}

vault_worker_apk() {
    _vwa_path=$(pm path dev.op15.control 2>/dev/null | sed -n '1s/^package://p')
    case "$_vwa_path" in
        /*.apk) [ -r "$_vwa_path" ] && printf '%s\n' "$_vwa_path" ;;
    esac
}

vault_uid() {
    _vu_uid=$(stat -c %u "$VAULT_DATA" 2>/dev/null)
    case "$_vu_uid" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$_vu_uid"
}

# Return 0 when usable, 1 when the device has no Private Safe records, and 2/3
# when records exist but the key material or bundled worker is unavailable.
# Callers must treat only return 1 as an ordinary "nothing to export".
vault_source_available() {
    [ -d "$VAULT_DATA" ] && [ -r "$VAULT_DB" ] || return 1
    [ -r "$VAULT_PREFS" ] || return 2
    vault_worker_apk >/dev/null 2>&1 || return 3
    vault_uid >/dev/null 2>&1 || return 3
    return 0
}

vault_target() {
    _vt_mount=${1:-}
    if [ -z "$_vt_mount" ]; then
        _vt_mount=$(find_ssd_mount 1 1 2>/dev/null)
    fi
    [ -n "$_vt_mount" ] || return 1
    printf '%s\n' "$_vt_mount/$BACKUP_NAME/可播放媒体/私密保险箱视频"
}

vault_run_worker() {  # <scan|export> <target-or-dash> [progress-file]
    _vrw_mode="$1"
    _vrw_target="$2"
    _vrw_progress="${3:-}"
    _vrw_apk=$(vault_worker_apk) || return 20
    _vrw_uid=$(vault_uid) || return 21
    [ -f "$VAULT_DB" ] || return 22
    [ -f "$VAULT_PREFS" ] || return 23
    _vrw_args="db=$VAULT_DB prefs=$VAULT_PREFS target=$_vrw_target uid=$_vrw_uid"
    [ -z "$_vrw_progress" ] || _vrw_args="$_vrw_args progress=$_vrw_progress"
    if [ "${OP15_CHAIN_PROGRESS:-0}" = "1" ]; then
        _vrw_args="$_vrw_args chain=1 start_pc=90 end_pc=99"
    fi
    if [ "$_vrw_mode" = "export" ] && [ -n "${VAULT_TEST_LIMIT:-}" ]; then
        _vrw_args="$_vrw_args limit=$VAULT_TEST_LIMIT"
    fi
    # The key-unwrapping helper receives the AES file key over a process pipe.
    # Only the parent exporter remains uid 0 so it can write the removable disk.
    CLASSPATH="$_vrw_apk" app_process /system/bin \
        --nice-name=op15-vault-video "$VAULT_WORKER" \
        "$_vrw_mode" $_vrw_args
}

cmd_vault_plan() {
    if ! vault_enabled; then
        printf 'status=disabled\nitems=0\nbytes=0\nexported_items=-1\nexported_bytes=-1\npending_items=-1\npending_bytes=-1\nmissing_items=0\ntarget=\n'
        return 0
    fi
    _vp_target=$(vault_target 2>/dev/null)
    [ -n "$_vp_target" ] || _vp_target=-
    vault_run_worker scan "$_vp_target"
}

vault_progress_terminal() {
    _vpt_state="${1:-error}"
    shift 2>/dev/null || :
    _vpe_message="${1:-保险箱视频导出失败}"
    _vpt_done=0; _vpt_total=0; _vpt_pc=0; _vpt_processed=0
    _vpt_selected=0; _vpt_matched=0; _vpt_pending=0; _vpt_free=0
    if [ -f "$PROG" ]; then
        _vpt_done=$(sed -n 's/^done=//p' "$PROG" | tail -n 1)
        _vpt_total=$(sed -n 's/^total=//p' "$PROG" | tail -n 1)
        _vpt_pc=$(sed -n 's/^pc=//p' "$PROG" | tail -n 1)
        _vpt_processed=$(sed -n 's/^processed=//p' "$PROG" | tail -n 1)
        _vpt_selected=$(sed -n 's/^selected_kb=//p' "$PROG" | tail -n 1)
        _vpt_matched=$(sed -n 's/^matched_kb=//p' "$PROG" | tail -n 1)
        _vpt_pending=$(sed -n 's/^pending_kb=//p' "$PROG" | tail -n 1)
        _vpt_free=$(sed -n 's/^free_kb=//p' "$PROG" | tail -n 1)
    fi
    for _vpt_name in done total pc processed selected matched pending free; do
        eval "_vpt_v=\${_vpt_$_vpt_name}"
        case "$_vpt_v" in ''|*[!0-9]*) eval "_vpt_$_vpt_name=0" ;; esac
    done
    [ "$_vpt_pc" -le 99 ] || _vpt_pc=99
    _vpt_tmp=$(mktemp "$PROG.tmp.XXXXXX") || return 1
    {
        printf 'st=%s\n' "$_vpt_state"
        printf 'ph=%s\n' "$_vpe_message"
        printf 'item=vault:%s\n' "$_vpt_state"
        printf 'done=%s\ntotal=%s\nspeed=0\npc=%s\neta=0\nscan=0\n' \
            "$_vpt_done" "$_vpt_total" "$_vpt_pc"
        printf 'up=%s\nfree_kb=%s\nscope=backup\n' "$(date +%s)" "$_vpt_free"
        printf 'processed=%s\nplanned=1\nselected_kb=%s\nmatched_kb=%s\npending_kb=%s\n' \
            "$_vpt_processed" "$_vpt_selected" "$_vpt_matched" "$_vpt_pending"
    } > "$_vpt_tmp" 2>/dev/null && mv -f "$_vpt_tmp" "$PROG" 2>/dev/null
    _vpt_rc=$?
    rm -f "$_vpt_tmp"
    return "$_vpt_rc"
}

cmd_vault_export() {
    EXPECT_VID=""
    for _ve_arg in "$@"; do
        case "$_ve_arg" in
            --expect-vid=*) EXPECT_VID=${_ve_arg#*=} ;;
        esac
    done
    vault_enabled || { echo '私密保险箱视频原件未勾选'; return 2; }
    acquire_lock || { echo '已有任务正在运行'; return 3; }
    _ve_stop=0
    _ve_pid=""
    vault_stop() {
        _ve_stop=1
        case "$_ve_pid" in ''|*[!0-9]*) ;; *) kill -TERM "$_ve_pid" 2>/dev/null ;; esac
    }
    trap 'vault_stop' INT TERM HUP

    _ve_rc=1
    _ve_mount=$(find_ssd_mount)
    _ve_rc=$?
    if [ "$_ve_rc" != 0 ] || [ -z "$_ve_mount" ]; then
        echo '未检测到可写的移动硬盘'
        vault_progress_terminal error '未检测到可写的移动硬盘'
        release_lock
        return 1
    fi
    if [ -n "$EXPECT_VID" ] && [ "${_ve_mount##*/}" != "$EXPECT_VID" ]; then
        echo "硬盘已变化：预期 $EXPECT_VID，当前 ${_ve_mount##*/}"
        vault_progress_terminal error '硬盘已变化，请刷新后重试'
        release_lock
        return 2
    fi
    _ve_identity=$(mount_identity "$_ve_mount")
    if [ -z "$_ve_identity" ]; then
        echo '无法确认移动硬盘挂载身份，导出未开始'
        vault_progress_terminal error '无法确认移动硬盘挂载身份'
        release_lock
        return 1
    fi
    writable_dir "$_ve_mount" || {
        echo "移动硬盘不可写：${OP15_WERR:-未知原因}"
        vault_progress_terminal error '移动硬盘不可写'
        release_lock
        return 1
    }
    _ve_target=$(vault_target "$_ve_mount") || {
        echo '无法确定保险箱视频导出目录'
        vault_progress_terminal error '无法确定导出目录'
        release_lock
        return 1
    }
    mkdir -p "$_ve_target" || {
        echo '无法创建保险箱视频导出目录'
        vault_progress_terminal error '无法创建导出目录'
        release_lock
        return 1
    }
    echo "-> 私密保险箱视频原件 -> $_ve_target"
    vault_run_worker export "$_ve_target" "$PROG" &
    _ve_pid=$!
    wait "$_ve_pid"
    _ve_rc=$?
    _ve_pid=""
    if [ "$_ve_stop" = "1" ]; then
        _ve_rc=130
    fi
    trap - INT TERM HUP
    if [ "$_ve_rc" = 130 ]; then
        vault_progress_terminal cancel '保险箱视频导出已安全取消'
        log "私密保险箱视频导出已取消，已完成的普通视频原件保留"
        release_lock
        return 130
    fi
    if [ "$_ve_rc" = 0 ]; then
        if ! mount_identity_matches "$_ve_mount" "$_ve_identity"; then
            echo '导出期间移动硬盘挂载已变化，请在当前盘重新核对'
            vault_progress_terminal error '导出期间移动硬盘挂载已变化'
            _ve_rc=6
        fi
    fi
    if [ "$_ve_rc" = 0 ]; then
        log "私密保险箱视频原件已核对并导出到 $_ve_target"
    else
        # Keep the worker's warning frame when it completed with individual
        # failures. A fatal worker/bootstrap error must remain distinct from
        # a completed task with individual videos left for the next retry.
        _ve_state=$(sed -n 's/^st=//p' "$PROG" 2>/dev/null | tail -n 1)
        if [ "$_ve_rc" = "6" ] || [ "$_ve_state" = "warning" ]; then
            log "!! 私密保险箱视频导出完成，但部分视频待重试"
            _ve_rc=6
        else
            [ "$_ve_state" = "error" ] || \
                vault_progress_terminal error '保险箱视频导出未完成，请查看日志'
            log "!! 私密保险箱视频导出失败（退出码 $_ve_rc）"
            _ve_rc=1
        fi
        if [ ! -f "$PROG" ] 2>/dev/null; then
            vault_progress_terminal error '保险箱视频导出未完成，请查看日志'
        fi
    fi
    release_lock
    return "$_ve_rc"
}
