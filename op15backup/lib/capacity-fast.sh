#!/system/bin/sh
# Only sourced inside the read-only capacity subshell after probing find -printf.
# One filesystem walk supplies both metadata and paths, avoiding a second stat pass.
capacity_finish_manifest() {
    local cf_root="$1" cf_out="$2"
    awk -F "$TAB" -v OFS="$TAB" -v r="$cf_root/" '
        index($3,r)==1 {p=substr($3,length(r)+1); if(p!="") printf "%.0f\t%.0f\t%s\n",$1,int($2),p}
    ' "$STATE/.capacity-raw" > "$cf_out"
}
manifest_build() {
    local cf_root="$1" cf_out="$2" cf_p cf_literal cf_count
    shift 2
    _safe_find_path "$cf_root" || return 1
    if [ "$#" -gt 0 ]; then
        cf_count=$#
        for cf_p in "$@"; do
            cf_literal=$(printf '%s' "$cf_p" | sed 's/[][\\*?]/\\&/g') || return 1
            set -- "$@" -o -path "$cf_literal"
        done
        shift "$cf_count"; shift
        set -- -name .thumbnails -o "$@"
        find "$cf_root" \( "$@" \) -prune -o -type f -printf '%s\t%T@\t%p\n' > "$STATE/.capacity-raw" 2> "$STATE/.mf.error.$$" || return 1
    else
        find "$cf_root" \( -name .thumbnails \) -prune -o -type f -printf '%s\t%T@\t%p\n' > "$STATE/.capacity-raw" 2> "$STATE/.mf.error.$$" || return 1
    fi
    capacity_finish_manifest "$cf_root" "$cf_out"
}
manifest_build_dirs() {
    local cf_root="$1" cf_out="$2" cf_dirs="$3" cf_d cf_path
    set --
    if [ "${cf_dirs#/}" != "$cf_dirs" ] && [ -f "$cf_dirs" ]; then
        while IFS= read -r cf_d; do
            [ -n "$cf_d" ] && [ -d "$cf_root/$cf_d" ] && set -- "$@" "$cf_root/$cf_d"
        done < "$cf_dirs"
    else
        for cf_d in $cf_dirs; do
            [ -d "$cf_root/$cf_d" ] && set -- "$@" "$cf_root/$cf_d"
        done
    fi
    : > "$cf_out"
    [ "$#" -gt 0 ] || return 0
    set -- "$@" \( -name cache -o -name code_cache -o -name Cache -o -name no_backup -o -name .thumbnails
    if app_data_root "$cf_root"; then
        set -- "$@" -o -name 'Code Cache'
        for cf_path in $APP_TRANSIENT_PATHS; do
            case "$cf_path" in /*|../*|*/../*|*/..) return 1 ;; esac
            _safe_find_path "$cf_path" || return 1
            set -- "$@" -o -path "$cf_root/$cf_path"
        done
    fi
    set -- "$@" \)
    if app_data_root "$cf_root"; then
        # Complete WeChat/private-vault roots bypass name-based pruning. The
        # exact per-path exclusions above are also excluded for WeChat because
        # the package-local find cannot distinguish package names inside a
        # single combined walk.
        set -- "$@" ! -path "$cf_root/com.tencent.mm" ! -path "$cf_root/com.tencent.mm/*" \
            ! -path "$cf_root/com.oplus.encryption" ! -path "$cf_root/com.oplus.encryption/*"
    fi
    find "$@" -prune -o -type f -printf '%s\t%T@\t%p\n' > "$STATE/.capacity-raw" 2> "$STATE/.mf.error.$$" || return 1
    capacity_finish_manifest "$cf_root" "$cf_out"
}
# Capacity compares only the selected live scope, not inherited historical rows.
selection_inherit() { :; }
# No deletion lists are needed for a capacity estimate. Compare metadata once
# in backup_plan_summary rather than diffing and rereading the same baseline.
CAPACITY_DIRECT=1
manifest_diff() { : > "$3"; : > "$4"; }
# Capacity needs no archive manifest copy, inherited rows, visibility recount,
# or deletion list. The initial preflight still checks the actual app view.
do_appdata() {
    local cf_source="$1" cf_kind="$2"
    capacity_add_root() { # relative root
        local car_root="$1"
        cf_group=$((cf_index % cf_groups)); cf_index=$((cf_index + 1))
        printf '%s\n' "$car_root" >> "$cf_parent/$cf_group/roots" || return 1
    }
    capacity_add_fixed() { # relative root, fixed group
        printf '%s\n' "$1" >> "$cf_parent/$2/roots" || return 1
    }
    capacity_is_heavy_account_dir() {
        case "$1" in
            image2) return 0 ;;
            video) return 0 ;;
            message) return 0 ;;
            emoji) return 0 ;;
            record) return 0 ;;
            attachment) return 0 ;;
            voice2) return 0 ;;
            c2c_temp) return 0 ;;
        esac
        return 1
    }
    capacity_split_children() { # relative container, require-child
        local csc_container="$1" csc_child csc_has=0
        case "$csc_container" in
            com.tencent.mm/MicroMsg|com.tencent.mm/MicroMsg/*)
                # The eight chat/media directories dominate one account tree.
                # Pin one to each worker before distributing all remaining small
                # roots, otherwise directory order can still pile them together.
                [ ! -d "$cf_source/$csc_container/image2" ] || capacity_add_fixed "$csc_container/image2" 0 || return 1
                [ ! -d "$cf_source/$csc_container/video" ] || capacity_add_fixed "$csc_container/video" 1 || return 1
                [ ! -d "$cf_source/$csc_container/message" ] || capacity_add_fixed "$csc_container/message" 2 || return 1
                [ ! -d "$cf_source/$csc_container/emoji" ] || capacity_add_fixed "$csc_container/emoji" 3 || return 1
                [ ! -d "$cf_source/$csc_container/record" ] || capacity_add_fixed "$csc_container/record" 4 || return 1
                [ ! -d "$cf_source/$csc_container/attachment" ] || capacity_add_fixed "$csc_container/attachment" 5 || return 1
                [ ! -d "$cf_source/$csc_container/voice2" ] || capacity_add_fixed "$csc_container/voice2" 6 || return 1
                [ ! -d "$cf_source/$csc_container/c2c_temp" ] || capacity_add_fixed "$csc_container/c2c_temp" 7 || return 1
                ;;
        esac
        for csc_child in "$cf_source/$csc_container"/* "$cf_source/$csc_container"/.[!.]* \
            "$cf_source/$csc_container"/..?*; do
            [ -d "$csc_child" ] || [ -L "$csc_child" ] || continue
            case "$csc_container/${csc_child##*/}" in
                com.tencent.mm/MicroMsg/*)
                    capacity_is_heavy_account_dir "${csc_child##*/}" && continue
                    ;;
            esac
            if [ -z "$csc_has" ] || [ "$csc_has" = 0 ]; then
                # Split this container: scan its directly contained files first,
                # then walk every child directory in parallel.
                cf_group=$((cf_index % cf_groups)); cf_index=$((cf_index + 1))
                printf '%s\n' "$csc_container" >> "$cf_parent/$cf_group/direct" || return 1
                csc_has=1
            fi
            if [ "$csc_container" = com.tencent.mm/MicroMsg ]; then
                # Current WeChat account storage is one 32-hex directory that
                # contained 553k files in a single shard. Split its immediate
                # children as well so its media/chat trees share the workers.
                capacity_split_children "$csc_container/${csc_child##*/}" || return 1
            else
                capacity_add_root "$csc_container/${csc_child##*/}" || return 1
            fi
        done
        [ "$csc_has" = 1 ] && return 0
        [ "${2:-0}" = 1 ] && return 0
        capacity_add_root "$csc_container"
    }
    if [ "$cf_kind" != appdata ]; then
        selection_app_manifest "$cf_source" "$_TMPD/manifest/$cf_kind.tsv.selected-scope" || return 1
    else
        # CE dominates the scan. Partition selected application roots and, for
        # WeChat, its large top-level data trees as well. Keeping a 606k-file
        # package in one worker made the remaining workers finish early while
        # the whole capacity request approached the App deadline.
        local cf_parent="$STATE" cf_dir cf_child cf_pkg cf_group=0 cf_index=0
        local cf_pids='' cf_pid cf_rc=0 cf_groups=8
        while [ "$cf_group" -lt "$cf_groups" ]; do
            mkdir -p "$cf_parent/$cf_group" || return 1
            : > "$cf_parent/$cf_group/roots" || return 1
            : > "$cf_parent/$cf_group/direct" || return 1
            cf_group=$((cf_group + 1))
        done
        cf_group=0
        for cf_dir in "$cf_source"/*; do
            [ -d "$cf_dir" ] || continue
            cf_pkg=${cf_dir##*/}
            case " $APP_BLACKLIST " in *" $cf_pkg "*) continue ;; esac
            if [ "$APP_MODE" = whitelist ]; then case " $APP_WHITELIST " in *" $cf_pkg "*) ;; *) continue ;; esac; fi
            selection_data_skipped "$cf_pkg" && continue
            if [ "$cf_pkg" = com.tencent.mm ]; then
                # Split two directory levels inside WeChat. One top-level tree
                # (`files`) still contained the dominant 600k-file walk, so
                # immediate children alone did not balance the work.
                cf_group=$((cf_index % cf_groups)); cf_index=$((cf_index + 1))
                printf '%s\n' "$cf_pkg" >> "$cf_parent/$cf_group/direct" || return 1
                for cf_child in "$cf_dir"/* "$cf_dir"/.[!.]* "$cf_dir"/..?*; do
                    [ -d "$cf_child" ] || [ -L "$cf_child" ] || continue
                    capacity_split_children "$cf_pkg/${cf_child##*/}" || return 1
                done
            else
                capacity_add_root "$cf_pkg" || return 1
            fi
        done
        cf_group=0
        while [ "$cf_group" -lt "$cf_groups" ]; do
            (
                STATE="$cf_parent/$cf_group"
                [ "${OP15_CAPACITY_DEBUG:-0}" != 1 ] || set -x
                : > "$STATE/.capacity-raw" || exit 1
                [ "${OP15_CAPACITY_TRACE:-0}" = 1 ] && \
                    echo "trace=group_${cf_group}_start $(date +%s%3N 2>/dev/null || date +%s)"
                [ "${OP15_CAPACITY_TRACE:-0}" != 1 ] || \
                    echo "trace=group_${cf_group}_roots $(cat "$STATE/roots")"
                manifest_build_dirs "$cf_source" "$STATE/manifest" "$STATE/roots" || exit 1
                while IFS= read -r cf_dir; do
                    [ -n "$cf_dir" ] || continue
                    find "$cf_source/$cf_dir" -mindepth 1 -maxdepth 1 -type f \
                        -printf '%s\t%T@\t%p\n' >> "$STATE/.capacity-raw" 2>> "$STATE/.mf.error.$$" || exit 1
                done < "$STATE/direct"
                capacity_finish_manifest "$cf_source" "$STATE/manifest" || exit 1
                if [ "${OP15_CAPACITY_TRACE:-0}" = 1 ]; then
                    echo "trace=group_${cf_group}_done $(date +%s%3N 2>/dev/null || date +%s)"
                fi
            ) &
            cf_pids="$cf_pids $!"
            cf_group=$((cf_group + 1))
        done
        for cf_pid in $cf_pids; do wait "$cf_pid" || cf_rc=1; done
        [ "$cf_rc" = 0 ] || return 1
        cf_group=0
        : > "$_TMPD/manifest/$cf_kind.tsv.selected-scope" || return 1
        while [ "$cf_group" -lt "$cf_groups" ]; do
            cat "$cf_parent/$cf_group/manifest" >> "$_TMPD/manifest/$cf_kind.tsv.selected-scope" || return 1
            cf_group=$((cf_group + 1))
        done
    fi
    : > "$_TMPD/.chg.$cf_kind"
}
