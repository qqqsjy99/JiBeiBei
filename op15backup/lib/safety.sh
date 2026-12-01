#!/system/bin/sh
# Restore safety points and rollback.

_protection_accept_pack() {  # <rc> <archive-base> <source-root>
    _pap_rc="$1"
    _pap_base="$2"
    _pap_root="$3"
    case "$_pap_rc" in 0) return 0 ;; 3) ;; *) return 1 ;; esac
    # tar may report paths from an older manifest that no longer exist. Those
    # paths do not need preserving. A currently existing failed path does, so
    # refuse to declare the safety point complete unless every failed path is
    # now absent.
    if [ -s "$_pap_base.failed" ]; then
        while IFS= read -r _pap_path; do
            [ -n "$_pap_path" ] || continue
            if [ -e "$_pap_root/$_pap_path" ] || [ -L "$_pap_root/$_pap_path" ]; then
                log "!! 恢复保护点无法读取当前文件：$_pap_root/$_pap_path"
                return 1
            fi
        done < "$_pap_base.failed"
    fi
    return 0
}

create_restore_protection() {  # globals: CHAIN TARGET MODE ONLY_APP SNAPDIR VROOT
    _rp_id="$(date +%Y%m%d-%H%M%S)-pre-restore"
    _rp_root="$VROOT/restore-safety"
    _rp_dir="$_rp_root/$_rp_id"
    _rp_tmp="$_rp_root/.tmp-$_rp_id-$$"
    mkdir -p "$_rp_root" 2>/dev/null || return 1
    rm -rf "$_rp_tmp"
    mkdir -p "$_rp_tmp/manifest" "$_rp_tmp/sdcard" "$_rp_tmp/appdata" \
        "$_rp_tmp/userde" "$_rp_tmp/wechat_external" 2>/dev/null || return 1
    : > "$_rp_tmp/manifest/absent-device.paths"
    SPLIT_TAR=0
    case "$(fs_type_of "$MNT")" in vfat|msdos) SPLIT_TAR=1 ;; esac
    [ "${OP15_FORCE_SPLIT:-0}" != 1 ] || SPLIT_TAR=1

    prog_phase "建立恢复保护点"
    prog_scan 1
    log "-> 建立恢复前保护点 $_rp_id"

    # Ordinary files: save the top-level roots that this restore can overwrite.
    if [ "$MODE" != apps ] && [ "$MODE" != app ]; then
        for _rps in $CHAIN; do
            [ -f "$SNAPDIR/$_rps/manifest/sdcard.tsv" ] || continue
            cut -f3 "$SNAPDIR/$_rps/manifest/sdcard.tsv"
        done | awk -F/ 'NF>=1 && $1!="" {print $1}' | LC_ALL=C sort -u > "$_rp_tmp/manifest/sdcard.paths"
        if [ -s "$_rp_tmp/manifest/sdcard.paths" ]; then
            pack_list "$SDCARD_ROOT" "$_rp_tmp/manifest/sdcard.paths" "$_rp_tmp/sdcard/data"
            _rps_rc=$?
            if ! _protection_accept_pack "$_rps_rc" "$_rp_tmp/sdcard/data" "$SDCARD_ROOT"; then
                rm -rf "$_rp_tmp"
                log "!! 无法建立用户文件保护点，设备数据尚未改动"
                return 1
            fi
            rm -f "$_rp_tmp/sdcard/data.failed"
        fi
        # Remember paths the restore can create but that did not exist before.
        for _rps in $CHAIN; do
            [ -f "$SNAPDIR/$_rps/manifest/sdcard.tsv" ] && \
                cut -f3 "$SNAPDIR/$_rps/manifest/sdcard.tsv"
        done | LC_ALL=C sort -u > "$_rp_tmp/manifest/target-sdcard.paths"
        : > "$_rp_tmp/manifest/saved-sdcard.paths"
        if [ -f "$_rp_tmp/sdcard/data.tar" ]; then
            tar -tf "$_rp_tmp/sdcard/data.tar" 2>/dev/null > "$_rp_tmp/manifest/saved-sdcard.paths" || :
        elif [ -e "$_rp_tmp/sdcard/data.part-aa" ]; then
            cat "$_rp_tmp/sdcard/data".part-* | tar -tf - 2>/dev/null > "$_rp_tmp/manifest/saved-sdcard.paths" || :
        fi
        LC_ALL=C comm -23 "$_rp_tmp/manifest/target-sdcard.paths" \
            "$_rp_tmp/manifest/saved-sdcard.paths" > "$_rp_tmp/manifest/absent-sdcard.paths"
    fi

    if [ "$MODE" != files ]; then
        for _rpc in $(data_manifest_categories "$SNAPDIR/$TARGET"); do
            _rpc_src=$(category_source "$_rpc") || continue
            _rpc_out="$_rp_tmp/$_rpc"
            mkdir -p "$_rpc_out" 2>/dev/null || { rm -rf "$_rp_tmp"; return 1; }
            if category_is_wechat_external "$_rpc"; then
                if [ -n "${ONLY_APP:-}" ] && [ "$ONLY_APP" != com.tencent.mm ]; then
                    _rpc_pkgs=""
                else
                    _rpc_pkgs="Android/data/com.tencent.mm Android/media/com.tencent.mm"
                fi
            else
                _rpc_pkgs=$(cut -f3 "$SNAPDIR/$TARGET/manifest/$_rpc.tsv" 2>/dev/null | \
                    cut -d/ -f1 | { if [ -n "${ONLY_APP:-}" ]; then grep -x "$ONLY_APP"; else cat; fi; } | LC_ALL=C sort -u)
            fi
            for _rpc_pkg in $_rpc_pkgs; do
                [ -n "$_rpc_pkg" ] || continue
                case "$_rpc_pkg" in *[!A-Za-z0-9_./]*) continue ;; esac
                if [ ! -e "$_rpc_src/$_rpc_pkg" ] && [ ! -L "$_rpc_src/$_rpc_pkg" ]; then
                    printf '%s\t%s\n' "$_rpc" "$_rpc_pkg" \
                        >> "$_rp_tmp/manifest/absent-device.paths" || {
                        rm -rf "$_rp_tmp"
                        return 1
                    }
                    continue
                fi
                _rpc_list="$_rp_tmp/.pkg-list.$$"
                printf '%s\n' "$_rpc_pkg" > "$_rpc_list"
                _rpc_base="$_rpc_out/$_rpc_pkg"
                mkdir -p "$(dirname "$_rpc_base")" 2>/dev/null || {
                    rm -f "$_rpc_list"
                    rm -rf "$_rp_tmp"
                    return 1
                }
                pack_list "$_rpc_src" "$_rpc_list" "$_rpc_base"
                _rpc_rc=$?
                if ! _protection_accept_pack "$_rpc_rc" "$_rpc_base" "$_rpc_src"; then
                    rm -f "$_rpc_list"
                    rm -rf "$_rp_tmp"
                    log "!! 无法保护 $_rpc/$_rpc_pkg，设备数据尚未改动"
                    return 1
                fi
                rm -f "$_rpc_base.failed" "$_rpc_list"
                printf '%s\t%s\t%s\t%s\n' "$_rpc" "$_rpc_src" \
                    "$(category_user "$_rpc")" "$_rpc_pkg" >> "$_rp_tmp/manifest/packages.tsv"
                if ! category_is_wechat_external "$_rpc"; then
                    APP_USER_ID=$(category_user "$_rpc")
                    _rpa_uid=$(_app_uid "$_rpc_pkg" "$_rpc_src")
                    _rpa_ctx=$(ls -Zd "$_rpc_src/$_rpc_pkg" 2>/dev/null | awk '{print $1}')
                    case "$_rpa_ctx" in *:s0*) ;; *) _rpa_ctx="-" ;; esac
                    printf '%s\t%s\t%s\n' "$_rpc_pkg" "${_rpa_uid:--}" "${_rpa_ctx:--}" \
                        >> "$_rp_tmp/manifest/appmeta-${_rpc}.tsv"
                fi
            done
        done
    fi

    _rp_kb=$(du -sk "$_rp_tmp" 2>/dev/null | awk '{print $1+0}')
    _rp_bytes=$(awk -v k="${_rp_kb:-0}" 'BEGIN{printf "%.0f",k*1024}')
    {
        printf 'id=%s\n' "$_rp_id"
        printf 'time=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf 'target=%s\n' "$TARGET"
        printf 'scope=%s\n' "$MODE"
        printf 'only_app=%s\n' "${ONLY_APP:--}"
        printf 'status=complete\n'
        printf 'bytes=%s\n' "$_rp_bytes"
        printf 'device=%s\n' "$(getprop ro.product.device)"
        printf 'not_restored=已安装应用不会被降级或卸载；保护点覆盖文件与已安装应用的数据\n'
    } > "$_rp_tmp/meta.conf"
    sync
    mv "$_rp_tmp" "$_rp_dir" 2>/dev/null || {
        rm -rf "$_rp_tmp"
        log "!! 恢复保护点发布失败，设备数据尚未改动"
        return 1
    }
    prog_scan 0
    log "   恢复保护点已建立：$_rp_id，保护数据 $(hsize "$_rp_bytes")"
    printf '%s\n' "$_rp_id"
    return 0
}

cmd_restore_safety_list() {
    _cfg_mount 1 1 || return 1
    [ -d "$VROOT/restore-safety" ] || return 0
    for _rsl in "$VROOT"/restore-safety/[0-9]*-pre-restore; do
        [ -d "$_rsl" ] && [ ! -L "$_rsl" ] || continue
        [ -f "$_rsl/meta.conf" ] || continue
        _rsl_id=${_rsl##*/}
        printf '%s|%s|%s|%s|%s|%s\n' "$_rsl_id" \
            "$(meta_get "$_rsl/meta.conf" time)" \
            "$(meta_get "$_rsl/meta.conf" target)" \
            "$(meta_get "$_rsl/meta.conf" scope)" \
            "$(meta_get "$_rsl/meta.conf" bytes)" \
            "$(meta_get "$_rsl/meta.conf" status)"
    done
}

cmd_restore_rollback() {  # <safety-id> [--yes]
    _rrb_id="$1"
    _rrb_yes="${2:-}"
    case "$_rrb_id" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-pre-restore) ;;
        *) echo "无效的恢复保护点"; return 2 ;;
    esac
    acquire_lock || { echo "有任务正在运行，请稍后重试"; return 3; }
    trap 'op15_on_signal' INT TERM HUP
    _find_snapshot_mount || { release_lock; echo "没有找到包含保护点的移动硬盘"; return 1; }
    VROOT="$MNT/$BACKUP_NAME"
    _rrb_dir="$VROOT/restore-safety/$_rrb_id"
    [ -d "$_rrb_dir" ] && [ -f "$_rrb_dir/meta.conf" ] || {
        release_lock; echo "恢复保护点不存在"; return 1;
    }
    [ "$(meta_get "$_rrb_dir/meta.conf" status)" = complete ] || {
        release_lock; echo "恢复保护点不完整，拒绝回滚"; return 1;
    }
    [ "$_rrb_yes" = --yes ] || {
        printf "确认回滚到 %s 请输入 YES: " "$_rrb_id"
        read -r _rrb_ans
        [ "$_rrb_ans" = YES ] || { release_lock; echo "已取消"; return 1; }
    }
    if [ "$(meta_get "$_rrb_dir/meta.conf" scope)" != files ] && ! ce_unlocked; then
        release_lock; echo "手机尚未首次解锁，无法回滚应用数据"; return 4
    fi

    notify "正在回滚" "恢复 $_rrb_id 之前的设备数据"
    _rrb_err=0
    prog_init 0 "回滚恢复前保护点"
    prog_start

    _rrb_done=""
    for _rrb_arc in "$_rrb_dir/sdcard"/*.tar "$_rrb_dir/sdcard"/*.part-*; do
        [ -e "$_rrb_arc" ] || continue
        _rrb_base=${_rrb_arc%.part-*}
        case " $_rrb_done " in *" $_rrb_base "*) continue ;; esac
        _rrb_done="$_rrb_done $_rrb_base"
        prog_phase "回滚用户文件"
        extract_tar "$SDCARD_ROOT" "$_rrb_arc" || _rrb_err=1
    done
    if [ -f "$_rrb_dir/manifest/absent-sdcard.paths" ]; then
        while IFS= read -r _rrb_path; do
            [ -n "$_rrb_path" ] || continue
            safe_device_path "$SDCARD_ROOT" "$_rrb_path" || { _rrb_err=1; continue; }
            rm -f "$SDCARD_ROOT/$_rrb_path" 2>/dev/null || _rrb_err=1
        done < "$_rrb_dir/manifest/absent-sdcard.paths"
    fi
    if [ -f "$_rrb_dir/manifest/target-sdcard.paths" ]; then
        cut -d/ -f1 "$_rrb_dir/manifest/target-sdcard.paths" | LC_ALL=C sort -u > "$STATE/.tops"
        fix_sd_owner
        fix_sd_context
    fi

    : > "$STATE/.appmeta"
    for _rrb_cat in $(app_data_categories); do
        _rrb_src=$(category_source "$_rrb_cat") || continue
        APP_USER_ID=$(category_user "$_rrb_cat")
        _rrb_meta="$_rrb_dir/manifest/appmeta-${_rrb_cat}.tsv"
        [ -f "$_rrb_meta" ] && cat "$_rrb_meta" >> "$STATE/.appmeta" || :
        _rrb_done=""
        for _rrb_arc in "$_rrb_dir/$_rrb_cat"/*.tar "$_rrb_dir/$_rrb_cat"/*.part-*; do
            [ -e "$_rrb_arc" ] || continue
            _rrb_base=${_rrb_arc%.part-*}
            case " $_rrb_done " in *" $_rrb_base "*) continue ;; esac
            _rrb_done="$_rrb_done $_rrb_base"
            _rrb_pkg=$(basename "$_rrb_base")
            _rrb_pkg="${_rrb_pkg%.tar}"
            _rrb_pkg="${_rrb_pkg%%.capture-*}"
            case "$_rrb_pkg" in ''|.|..|*[!A-Za-z0-9_.]*) continue ;; esac
            prog_item "$_rrb_pkg"
            if category_is_wechat_external "$_rrb_cat"; then
                rm -rf "$_rrb_src/$_rrb_pkg" 2>/dev/null || _rrb_err=1
            else
                is_installed "$_rrb_pkg" || continue
                prepare_app "$_rrb_pkg" "$_rrb_src" || continue
            fi
            extract_tar "$_rrb_src" "$_rrb_arc" || _rrb_err=1
        done
        if ! category_is_wechat_external "$_rrb_cat"; then finalize_apps "$_rrb_src"; fi
    done
    for _rrb_cat in $(wechat_external_categories); do
        _rrb_src=$(category_source "$_rrb_cat") || continue
        for _rrb_top in Android/data/com.tencent.mm Android/media/com.tencent.mm; do
            _rrb_has=0
            for _rrb_arc in "$_rrb_dir/$_rrb_cat/$_rrb_top".tar "$_rrb_dir/$_rrb_cat/$_rrb_top".part-*; do
                [ -e "$_rrb_arc" ] && _rrb_has=1
            done
            [ "$_rrb_has" = 1 ] || continue
            rm -rf "$_rrb_src/$_rrb_top" 2>/dev/null || _rrb_err=1
            for _rrb_arc in "$_rrb_dir/$_rrb_cat/$_rrb_top".tar "$_rrb_dir/$_rrb_cat/$_rrb_top".part-*; do
                [ -e "$_rrb_arc" ] || continue
                extract_tar "$_rrb_src" "$_rrb_arc" || _rrb_err=1
            done
            restorecon -R "$_rrb_src/$_rrb_top" >/dev/null 2>&1
        done
    done
    if [ -s "$_rrb_dir/manifest/absent-device.paths" ]; then
        while IFS="$TAB" read -r _rrb_cat _rrb_rel; do
            [ -n "$_rrb_cat" ] && [ -n "$_rrb_rel" ] || continue
            _rrb_src=$(category_source "$_rrb_cat") || { _rrb_err=1; continue; }
            case "$_rrb_cat" in
                appdata|userde|appdata_u[0-9]*|userde_u[0-9]*)
                    case "$_rrb_rel" in
                        ''|.|..|*/*|*[!A-Za-z0-9_.]*) _rrb_err=1; continue ;;
                    esac
                    ;;
                wechat_external|wechat_external_u[0-9]*)
                    case "$_rrb_rel" in
                        Android/data/com.tencent.mm|Android/media/com.tencent.mm) ;;
                        *) _rrb_err=1; continue ;;
                    esac
                    ;;
                *) _rrb_err=1; continue ;;
            esac
            safe_device_path "$_rrb_src" "$_rrb_rel" || { _rrb_err=1; continue; }
            rm -rf "$_rrb_src/$_rrb_rel" 2>/dev/null || _rrb_err=1
        done < "$_rrb_dir/manifest/absent-device.paths"
    fi
    sync
    if [ "$_rrb_err" = 0 ]; then
        prog_finish done
        log "回滚完成：$_rrb_id"
    else
        prog_finish error
        log "回滚完成但有告警：$_rrb_id"
    fi
    release_lock
    [ "$_rrb_err" = 0 ]
}
