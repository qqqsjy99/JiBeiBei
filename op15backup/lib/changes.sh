#!/system/bin/sh
# Logical snapshot changes, independent of how archive payloads are stored.
# Rows: kind<TAB>added|updated|deleted<TAB>relative path/package<TAB>bytes.
write_snapshot_changes() { # previous snapshot directory (or empty), current, output
    local sc_old="$1" sc_new="$2" sc_out="$3" sc_tmp sc_kind sc_side sc_dir sc_rc=0
    sc_tmp=$(mktemp -d "$STATE/.changes.XXXXXXXX") || return 1
    : > "$sc_tmp/result"
    for sc_kind in sdcard $(printf '%s\n' $(data_manifest_categories "$sc_old") \
        $(data_manifest_categories "$sc_new") | LC_ALL=C sort -u) apks; do
        for sc_side in old new; do
            if [ "$sc_side" = old ]; then sc_dir="$sc_old"; else sc_dir="$sc_new"; fi
            : > "$sc_tmp/$sc_side.raw"
            if [ -n "$sc_dir" ] && [ -f "$sc_dir/manifest/$sc_kind.tsv" ]; then
                if [ "$sc_kind" = apks ]; then
                    awk -F"$TAB" -v OFS="$TAB" '{
                        n=split($2,a,";"); b=0
                        for(i=1;i<=n;i++) {q=index(a[i],"|"); if(q) {v=substr(a[i],q+1); split(v,t,":"); b+=t[1]}}
                        printf "%.0f\t%s\t%s\n",b,$2,$1
                    }' "$sc_dir/manifest/$sc_kind.tsv" > "$sc_tmp/$sc_side.raw" || sc_rc=1
                else
                    cat "$sc_dir/manifest/$sc_kind.tsv" > "$sc_tmp/$sc_side.raw" || sc_rc=1
                fi
            fi
            LC_ALL=C sort -T "$STATE" -t "$TAB" -k3,3 "$sc_tmp/$sc_side.raw" > "$sc_tmp/$sc_side" || sc_rc=1
        done
        [ "$sc_rc" = 0 ] || break
        # Stream sorted manifests; do not hold two million-row indexes in RAM.
        LC_ALL=C awk -F"$TAB" -v OFS="$TAB" -v old="$sc_tmp/old" -v kind="$sc_kind" '
            function advance() {more=(getline line < old); split(line,a,"\t")}
            BEGIN {advance()}
            NF>=3 {
                while(more>0 && a[3]<$3) {print kind,"deleted",a[3],a[1]; advance()}
                if(more<=0 || a[3]!=$3) print kind,"added",$3,$1
                else {if($1!=a[1] || $2!=a[2]) print kind,"updated",$3,$1; advance()}
            }
            END {while(more>0) {print kind,"deleted",a[3],a[1]; advance()}}
        ' "$sc_tmp/new" >> "$sc_tmp/result" || sc_rc=1
    done
    if [ "$sc_rc" = 0 ]; then
        # An unsuccessful capture is unknown, not a source deletion. This also
        # makes change browsing of older snapshots honest without rewriting them.
        : > "$sc_tmp/reports"
        for sc_kind in $(data_manifest_categories "$sc_new"); do
            cat "$sc_new/scan-report-$sc_kind.tsv" 2>/dev/null >> "$sc_tmp/reports" || :
        done
        awk -F"$TAB" 'FILENAME==ARGV[1] {
            if($3=="pack_failed" || $3=="unreadable" || $3=="retained_failed") bad[$1 SUBSEP $2]=1; next
        } {
            split($3,p,"/");
            key=($1 ~ /^wechat_external(_u[0-9]+)?$/ || $1 ~ /^(appdata|userde)_u[0-9]+$/)?"com.tencent.mm":p[1];
            if(!(($1 SUBSEP key) in bad)) print
        }' \
            "$sc_tmp/reports" "$sc_tmp/result" > "$sc_out.tmp.$$" && mv -f "$sc_out.tmp.$$" "$sc_out" || sc_rc=1
    fi
    rm -rf "$sc_tmp"
    return "$sc_rc"
}

cmd_changes() { # read-only with respect to disk snapshots
    local cc_id="$1" cc_previous cc_tmp cc_rc
    valid_snapshot_id "$cc_id" || return 2
    _cfg_mount 1 1 || return 1
    [ -f "$SNAPDIR/$cc_id/meta.conf" ] || return 1
    if [ -f "$SNAPDIR/$cc_id/changes.tsv" ]; then
        cat "$SNAPDIR/$cc_id/changes.tsv"
        return $?
    fi
    cc_previous=$(meta_get "$SNAPDIR/$cc_id/meta.conf" base)
    if [ "$cc_previous" = - ] || [ -z "$cc_previous" ]; then
        cc_previous=$(list_snapshots "$SNAPDIR" | awk -v id="$cc_id" '$0<id {p=$0} END{print p}')
    fi
    if [ -n "$cc_previous" ]; then
        valid_snapshot_id "$cc_previous" && [ -f "$SNAPDIR/$cc_previous/meta.conf" ] || return 1
        cc_previous="$SNAPDIR/$cc_previous"
    fi
    cc_tmp="$STATE/.snapshot-changes.$$"
    write_snapshot_changes "$cc_previous" "$SNAPDIR/$cc_id" "$cc_tmp" || return 1
    cat "$cc_tmp"; cc_rc=$?
    rm -f "$cc_tmp"
    return "$cc_rc"
}
