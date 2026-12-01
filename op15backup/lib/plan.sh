#!/system/bin/sh
# Capacity is logical source bytes, never a sum of shared historical snapshots.
# Only selected live rows count; inherited unselected / external copies do not.
backup_plan_summary() { # prepared directory -> key=value
    local ps_dir="$1" ps_kind ps_old ps_man ps_baseline="${_BASEDIR:-$SNAPDIR/$LATEST}"
    : > "$ps_dir/.plan-rows"
    for ps_kind in $(data_manifest_categories "$ps_dir") sdcard apks; do
        ps_man="$ps_dir/manifest/$ps_kind.tsv.selected-scope"
        [ -f "$ps_man" ] || continue
        ps_old="$ps_baseline/manifest/$ps_kind.tsv"
        [ -f "$ps_old" ] || ps_old=/dev/null
        # Explicit removals apply equally to the selected scope and final manifest.
        apply_removed "$ps_man" "$ps_kind" || return 1
        if [ "${CAPACITY_DIRECT:-0}" = 1 ]; then
            # Store selected live rows only, then stream the baseline. Inherited
            # unselected WeChat alone can contain >580k rows; loading those into
            # a hash map wastes memory and triggers swapping on a busy phone.
            awk -F '\t' -v kind="$ps_kind" -v current="$ps_man" -v rebuild="${IS_FULL:-0}" '
                function bytes() {if(kind!="apks")return $1;
                    v=0;n=split($2,a,";");for(i=1;i<=n;i++){p=index(a[i],"|");if(p){split(substr(a[i],p+1),b,":");v+=b[1]}};return v}
                FILENAME==current {key=kind=="apks"?$1:$3; live[key]=kind=="apks"?$2:($1 FS $2);total+=bytes();count++;next}
                {key=kind=="apks"?$1:$3; fingerprint=kind=="apks"?$2:($1 FS $2);
                 if(key in live && live[key]==fingerprint){saved+=bytes();matches++;delete live[key]}}
                END{printf "%s %.0f %.0f %.0f %.0f %.0f %.0f\n",kind,total,saved,(rebuild==1?total:total-saved),count,matches,(rebuild==1?count:count-matches)}
            ' "$ps_man" "$ps_old" >> "$ps_dir/.plan-rows" || return 1
            continue
        fi
        awk -F '\t' -v kind="$ps_kind" -v old="$ps_old" -v chg="$ps_dir/.chg.$ps_kind" -v direct="${CAPACITY_DIRECT:-0}" -v rebuild="${IS_FULL:-0}" '
            FILENAME==old {key=kind=="apks"?$1:$3; sig[key]=kind=="apks"?$2:($1 FS $2);next}
            FILENAME==chg {changed[$0]=1;next}
            {key=kind=="apks"?$1:$3; fingerprint=kind=="apks"?$2:($1 FS $2);size=$1
             if(kind=="apks") {size=0;n=split($2,a,";");for(i=1;i<=n;i++){p=index(a[i],"|");if(p){v=substr(a[i],p+1);split(v,b,":");size+=b[1]}}}
             total+=size;count++
             same=(key in sig && sig[key]==fingerprint)
             if(same){saved+=size;matches++}
             if((direct==1 && (rebuild==1 || !same)) || (direct!=1 && key in changed)){pending+=size;updates++}}
            END{printf "%s %.0f %.0f %.0f %.0f %.0f %.0f\n",kind,total,saved,pending,count,matches,updates}
        ' "$ps_old" "$ps_dir/.chg.$ps_kind" "$ps_man" >> "$ps_dir/.plan-rows" || return 1
    done
    printf 'storage_rebuild=%s\n' "${IS_FULL:-0}"
    awk '{t+=$2;s+=$3;p+=$4;n+=$5;m+=$6;u+=$7}
        END{printf "selected_kb=%.0f\nmatched_kb=%.0f\npending_kb=%.0f\nselected_items=%.0f\nmatched_items=%.0f\npending_items=%.0f\n",t/1024,s/1024,p/1024,n,m,u}' "$ps_dir/.plan-rows"
}

# Run scans in private state: no progress/config/log/backup payload mutation.
# Does not take the backup lock; reject results if a task/config/disk changed.
cmd_backup_plan_worker() (
    _capacity_trace() {
        [ "${OP15_CAPACITY_TRACE:-0}" = 1 ] || return 0
        echo "trace=$1 $(date +%s%3N 2>/dev/null || date +%s)"
    }
    _capacity_trace worker_start
    lock_is_live && { echo '任务运行中，使用任务内统计'; return 3; }
    local pp_state="$STATE" pp_dir pp_sig pp_after pp_mount pp_rc=0
    pp_mount=$(find_ssd_mount 0 1 2>/dev/null)
    [ -n "$pp_mount" ] || { echo '请先连接硬盘'; return 2; }
    pp_sig=$(cat "$BASE/config.conf" "$BASE/selection.tsv" "$BASE/external-policy.tsv" "$pp_mount/$BACKUP_NAME/.removed.tsv" 2>/dev/null | cksum)
    if [ -n "${OP15_CAPACITY_PREDIR:-}" ]; then
        case "$OP15_CAPACITY_PREDIR" in
            "$STATE"/.capacity.*) pp_dir="$OP15_CAPACITY_PREDIR" ;;
            *) return 1 ;;
        esac
        [ -d "$pp_dir" ] || return 1
    else
        pp_dir=$(mktemp -d "$STATE/.capacity.XXXXXX") || return 1
    fi
    trap '[ "${OP15_CAPACITY_KEEP:-0}" = 1 ] || rm -rf "$pp_dir"' EXIT
    trap 'exit 124' TERM INT
    # Android toybox supports printf; keep the portable fallback for other hosts.
    if find "$pp_dir" -maxdepth 0 -printf '' >/dev/null 2>&1; then
        . "$BASE/lib/capacity-fast.sh" || return 1
    fi
    STATE="$pp_dir/state"; mkdir -p "$STATE" "$pp_dir/manifest"
    # Overrides are confined to this subshell and never affect backup workers.
    log() { :; }
    prog_phase() { :; }
    prog_scan() { :; }
    _TMPD="$pp_dir"
    VROOT="$pp_mount/$BACKUP_NAME"
    SNAPDIR="$VROOT/snapshots"
    LATEST=$(latest_snapshot "$SNAPDIR")
    _BASEDIR="$SNAPDIR/$LATEST"
    IS_FULL=0; [ -n "$LATEST" ] && [ -f "$_BASEDIR/meta.conf" ] || IS_FULL=1
    _capacity_trace worker_prepared
    WECHAT_EXTERNAL=0
    if [ "$IS_FULL" = 0 ]; then
        pp_count=$(meta_get "$_BASEDIR/meta.conf" incr_since_full)
        case "$pp_count" in ''|*[!0-9]*) pp_count=0 ;; esac
        pp_every="${FULL_EVERY:-6}"; case "$pp_every" in ''|*[!0-9]*) pp_every=6 ;; esac
        if [ "$pp_count" -ge "$pp_every" ] && ! selection_requires_chain "$_BASEDIR"; then IS_FULL=1; fi
    fi
    BACKUP_PREPARE_ONLY=1; BACKUP_PREPARED=0
    if [ "${CAPACITY_DIRECT:-0}" = 1 ]; then
        # Categories have independent private scratch files and manifests.
        # Scan them concurrently; serially walking CE/DE/files/APKs exceeds
        # the UI budget even though each walk itself is inexpensive.
        if [ "$BACKUP_APP_DATA" = 1 ]; then app_data_preflight || pp_rc=$?; fi
        _capacity_trace preflight_done
        if [ "$pp_rc" = 0 ]; then
            pp_pids=''
            for pp_kind in $(data_manifest_categories) sdcard apks; do
                if category_is_appdata "$pp_kind"; then
                    [ "$BACKUP_APP_DATA" = 1 ] || continue
                elif category_is_userde "$pp_kind"; then
                    [ "$BACKUP_APP_DATA" = 1 ] && [ "$BACKUP_DE" = 1 ] || continue
                elif category_is_wechat_external "$pp_kind"; then
                    wechat_external_selected || continue
                elif [ "$pp_kind" = sdcard ]; then
                    [ "$BACKUP_FILES" = 1 ] || continue
                elif [ "$pp_kind" = apks ]; then
                    [ "$BACKUP_APKS" = 1 ] || continue
                fi
                (
                    STATE="$pp_dir/state/$pp_kind"; mkdir -p "$STATE" || exit 1
                    if category_is_appdata "$pp_kind" || category_is_userde "$pp_kind"; then
                        APP_USER_ID=$(category_user "$pp_kind")
                        do_appdata "$(category_source "$pp_kind")" "$pp_kind"
                    elif category_is_wechat_external "$pp_kind"; then
                        do_wechat_external "$pp_kind" "$(category_source "$pp_kind")"
                    elif [ "$pp_kind" = sdcard ]; then
                        do_sdcard
                    else
                        do_apks
                    fi
                ) &
                pp_pids="$pp_pids $!"
            done
            pp_group=0
            for pp_pid in $pp_pids; do
                wait "$pp_pid" || { echo "容量扫描分组 $pp_group 失败" >&2; pp_rc=1; }
                pp_group=$((pp_group + 1))
            done
            _capacity_trace scans_done
        fi
    else
    if [ "$BACKUP_APP_DATA" = 1 ]; then
        app_data_preflight || pp_rc=$?
        if [ "$pp_rc" = 0 ]; then
            for pp_kind in $(app_data_categories); do
                if category_is_userde "$pp_kind" && [ "$BACKUP_DE" != 1 ]; then continue; fi
                APP_USER_ID=$(category_user "$pp_kind")
                do_appdata "$(category_source "$pp_kind")" "$pp_kind" || { pp_rc=$?; break; }
            done
        fi
    fi
    if [ "$pp_rc" = 0 ] && wechat_external_selected; then
        for pp_kind in $(wechat_external_categories); do
            do_wechat_external "$pp_kind" "$(category_source "$pp_kind")" || { pp_rc=$?; break; }
        done
    fi
    if [ "$pp_rc" = 0 ] && [ "$BACKUP_FILES" = 1 ]; then do_sdcard || pp_rc=$?; fi
    if [ "$pp_rc" = 0 ] && [ "$BACKUP_APKS" = 1 ]; then do_apks || pp_rc=$?; fi
    fi
    pp_after=$(cat "$BASE/config.conf" "$BASE/selection.tsv" "$BASE/external-policy.tsv" "$pp_mount/$BACKUP_NAME/.removed.tsv" 2>/dev/null | cksum)
    if [ "$pp_rc" = 0 ]; then
        if lock_is_live || [ "$pp_sig" != "$pp_after" ] || [ "$(find_ssd_mount 0 1 2>/dev/null)" != "$pp_mount" ] || [ "$(latest_snapshot "$SNAPDIR")" != "$LATEST" ]; then
            echo '范围、任务或硬盘已变化，请重新核对'; pp_rc=3
        else
            printf 'vid=%s\nsnapshot=%s\nchecked_at=%s\n' "${pp_mount##*/}" "$LATEST" "$(date +%s)"
            _capacity_trace summary_start
            backup_plan_summary "$pp_dir" || pp_rc=$?
            _capacity_trace summary_done
        fi
    fi
    if [ "$pp_rc" != 0 ]; then
        find "$pp_dir" -name '.mf.error.*' -type f -exec head -5 {} \; >&2
    fi
    [ "${OP15_CAPACITY_KEEP:-0}" = 1 ] || rm -rf "$pp_dir"
    [ "$pp_rc" = 0 ] || echo '无法完成容量核对，请重试或查看扫描错误'
    return "$pp_rc"
)

# Bound the complete worker process group, including find/pm/awk descendants.
# Android startup plus timeout bookkeeping adds several seconds around this
# limit. Keep a bounded internal budget so the full App request can return
# inside its one-minute deadline without publishing an incomplete result.
cmd_backup_plan() {
    if command -v timeout >/dev/null 2>&1; then
        cp_dir=$(mktemp -d "$STATE/.capacity.XXXXXX") || return 1
        # Android toybox timeout waits for the terminal signal to finish. A
        # cooperative TERM could leave a blocking find/sleep descendant alive
        # and pushed the user-visible response from 56s to about 80s. KILL the
        # isolated worker group so the caller gets a bounded, truthful timeout.
        OP15_CAPACITY_PREDIR="$cp_dir" \
            timeout -s KILL 52 "${OP15_SH:-/system/bin/sh}" "$BASE/bin/op15backup" _capacity-worker
        cp_rc=$?
        # timeout -k may SIGKILL the worker before its EXIT trap can remove the
        # private scratch tree. The parent owns this exact directory and cleans
        # it without touching another concurrent read-only capacity request.
        rm -rf "$cp_dir"
        case "$cp_rc" in 124|137|143) echo '容量核对超过时限，请缩小范围后重试；实际备份仍会完整核对'; return 124 ;; esac
        return "$cp_rc"
    fi
    cmd_backup_plan_worker
}
