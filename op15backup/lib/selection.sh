#!/system/bin/sh
# Selection is inclusion policy, never a deletion request. Missing rows = selected.
# TSV: data|apk|dir <TAB> literal top-level key. Kept outside state so upgrades retain it.
SELECTION_DATA_OFF=" $(awk -F "$TAB" '$1=="data"{printf "%s ",$2}' "$BASE/selection.tsv" 2>/dev/null)"
SELECTION_APK_OFF=" $(awk -F "$TAB" '$1=="apk"{printf "%s ",$2}' "$BASE/selection.tsv" 2>/dev/null)"
selection_excluded() {
    case "$1" in
        data) case "$SELECTION_DATA_OFF" in *" $2 "*) return 0 ;; *) return 1 ;; esac ;;
        apk) case "$SELECTION_APK_OFF" in *" $2 "*) return 0 ;; *) return 1 ;; esac ;;
    esac
    awk -F "$TAB" -v k="$1" -v p="$2" '$1==k && $2==p {found=1} END{exit !found}' "$BASE/selection.tsv" 2>/dev/null
}

cmd_select() { # kind key 0|1; key=* applies to that scope
    local cs_kind="$1" cs_key="$2" cs_on="$3" cs_tmp="$BASE/.selection.$$"
    case "$cs_kind" in data|apk|dir) ;; *) return 2 ;; esac
    case "$cs_on" in 0|1) ;; *) return 2 ;; esac
    case "$cs_key" in ''|.|..|*/*|*"$TAB"*|*'
'*|*'
'*) echo '选择项无效'; return 2 ;; esac
    if [ "$cs_kind" != dir ] && [ "$cs_key" != '*' ]; then
        case "$cs_key" in *[!A-Za-z0-9_.]*) return 2 ;; esac
    fi
    acquire_lock || { echo '任务运行中，不能改变备份范围'; return 3; }
    touch "$BASE/selection.tsv" || { release_lock; return 1; }
    awk -F "$TAB" -v k="$cs_kind" -v p="$cs_key" '!($1==k && ($2==p || p=="*"))' "$BASE/selection.tsv" > "$cs_tmp" || { release_lock; return 1; }
    if [ "$cs_on" = 0 ]; then
        if [ "$cs_key" = '*' ]; then
            if [ "$cs_kind" = dir ]; then
                printf 'dir\t@root\n' >> "$cs_tmp"
                for cs_dir in "$SDCARD_ROOT"/* "$SDCARD_ROOT"/.[!.]*; do
                    [ -d "$cs_dir" ] || continue
                    cs_name=${cs_dir##*/}
                    case "$cs_name" in *"$TAB"*|*'
'*) continue ;; esac
                    printf 'dir\t%s\n' "$cs_name" >> "$cs_tmp"
                done
            else
                if ! pm_capture "$STATE/.selection-pkgs.$$" list packages; then rm -f "$cs_tmp"; release_lock; return 1; fi
                sed 's/^package://' "$STATE/.selection-pkgs.$$" | awk -v k="$cs_kind" '/^[A-Za-z0-9_.]+$/{print k "\t" $0}' >> "$cs_tmp"
                rm -f "$STATE/.selection-pkgs.$$"
            fi
        else printf '%s\t%s\n' "$cs_kind" "$cs_key" >> "$cs_tmp"; fi
    fi
    mv -f "$cs_tmp" "$BASE/selection.tsv"
    local cs_rc=$?; release_lock; return "$cs_rc"
}

# Only inspect recognised directory structure. Never read chats or rewrite external files.
find_wechat_backup() { # mounted disk -> ChatBackup roots
    local wb_dir wb_parent wb_marker
    for wb_parent in "$1" "$1"/*; do
        [ -d "$wb_parent" ] && [ ! -L "$wb_parent" ] || continue
        wb_dir="$wb_parent/ChatBackup"
        [ -d "$wb_dir" ] && [ ! -L "$wb_dir" ] || continue
        for wb_marker in "$wb_dir"/*/backup.attr; do
            [ -f "$wb_marker" ] || continue
            printf '%s\n' "$wb_dir"; break
        done
    done
}
wechat_policy() { # disk mount
    local wp_vid="${1##*/}"
    [ -f "$BASE/external-policy.tsv" ] || { echo ask; return 0; }
    awk -F "$TAB" -v v="$wp_vid" '$1==v {p=$2} END{print (p=="include" || p=="external")?p:"ask"}' "$BASE/external-policy.tsv" 2>/dev/null
}
cmd_external_policy() { # expected VID include|external
    local ep_vid="$1" ep_value="$2" ep_mount ep_rc
    case "$ep_value" in include|external) ;; *) return 2 ;; esac
    acquire_lock || return 3
    ep_mount=$(find_ssd_mount 0 1 2>/dev/null)
    if [ -z "$ep_mount" ] || [ "${ep_mount##*/}" != "$ep_vid" ]; then echo '硬盘已变化，请重新识别'; release_lock; return 2; fi
    touch "$BASE/external-policy.tsv" || { release_lock; return 1; }
    awk -F "$TAB" -v v="$ep_vid" '$1!=v' "$BASE/external-policy.tsv" > "$BASE/.external.$$" && \
        printf '%s\t%s\n' "$ep_vid" "$ep_value" >> "$BASE/.external.$$" && \
        mv -f "$BASE/.external.$$" "$BASE/external-policy.tsv"
    ep_rc=$?; release_lock; return "$ep_rc"
}
cmd_backup_review() {
    # External ChatBackup is additive. It never suppresses WeChat application
    # data, so there is no pre-backup choice that can block an automatic backup.
    return 0
}

# Build only selected application roots, avoiding enumeration of unselected apps.
selection_app_manifest() { # root out
    local sm_root="$1" sm_out="$2" sm_dir sm_pkg sm_list=''
    for sm_dir in "$sm_root"/*; do
        [ -d "$sm_dir" ] || continue
        sm_pkg=${sm_dir##*/}
        case " $APP_BLACKLIST " in *" $sm_pkg "*) continue ;; esac
        if [ "$APP_MODE" = whitelist ]; then case " $APP_WHITELIST " in *" $sm_pkg "*) ;; *) continue ;; esac; fi
        selection_data_skipped "$sm_pkg" && continue
        sm_list="$sm_list $sm_pkg"
    done
    if [ "${BACKUP_PREPARE_ONLY:-0}" = 1 ] && [ "${CAPACITY_DIRECT:-0}" != 1 ] &&
        find "$STATE" -maxdepth 0 -printf '' >/dev/null 2>&1; then
        manifest_prepare_app_dirs "$sm_root" "$sm_out" "$sm_list"
    else
        manifest_build_dirs "$sm_root" "$sm_out" "$sm_list"
    fi
}
selection_data_skipped() {
    if [ -n "${ONLY_APP:-}" ]; then
        [ "$1" = "$ONLY_APP" ] && return 1
        return 0
    fi
    # The private vault is exported as playable source videos by vault-export.
    # Its encrypted application directory must never enter the generic tar.
    [ "$1" = "com.oplus.encryption" ] && return 0
    selection_excluded data "$1" && return 0
    selection_excluded data '*' && return 0
    return 1
}
# Inherit only explicitly unselected items. Selected deletions still use normal diff.
selection_inherit() { # kind manifest; baseline is immutable
    local si_kind="$1" si_man="$2" si_old si_sel="$BASE/selection.tsv"
    si_old="$_BASEDIR/manifest/${si_man##*/}"
    [ "$IS_FULL" != 1 ] && [ -f "$si_old" ] || return 0
    [ -f "$si_sel" ] || si_sel=/dev/null
    awk -F "$TAB" -v k="$si_kind" -v mode="$APP_MODE" -v whitelist="$APP_WHITELIST" \
        -v scope="$BACKUP_SCOPE" -v dirs="$INCLUDE_DIRS" -v onlyapp="${ONLY_APP:-}" '
        FILENAME==ARGV[1] {if($1==k) skip[$2]=1; next}
        {p=(k=="apk")?$1:$3; split(p,a,"/"); key=(k=="dir" && index(p,"/")==0)?"@root":a[1]
         if((key in skip) || ("*" in skip) ||
            (k=="data" && mode=="whitelist" && index(" " whitelist " "," " key " ")==0) ||
            (k=="dir" && scope=="list" && index(" " dirs " "," " key " ")==0) ||
            (k=="data" && onlyapp!="" && key!=onlyapp)) print}
    ' "$si_sel" "$si_old" >> "$si_man" || return 1
}
selection_is_partial() {
    [ "$BACKUP_FILES" != 1 ] || [ "$BACKUP_SCOPE" != all ] || [ "$APP_MODE" != all ] || \
    [ -s "$BASE/selection.tsv" ] || [ -n "${ONLY_APP:-}" ]
}

# Compact current-disk index, one pass per manifest; no application data read.
cmd_catalog() {
    local cc_mnt cc_snap cc_base cc_tmp="$STATE/.catalog.$$" cc_dir cc_key cc_path cc_policy cc_kb cc_index cc_sig cc_cached cc_cachetmp cc_publish cc_stale cc_publish_ok
    cc_mnt=$(find_ssd_mount 0 1 2>/dev/null)
    cc_snap=''; cc_base=''
    if [ -n "$cc_mnt" ]; then
        cc_snap=$(latest_snapshot "$cc_mnt/$BACKUP_NAME/snapshots")
        [ -z "$cc_snap" ] || cc_base="$cc_mnt/$BACKUP_NAME/snapshots/$cc_snap"
    fi
    printf 'disk\t%s\t%s\t%s\n' "${cc_mnt##*/}" "$cc_snap" "$cc_mnt"
    mkdir -p "$cc_tmp" || return 1
    pm_capture "$cc_tmp/packages" list packages || { rm -rf "$cc_tmp"; return 1; }
    pm_capture "$cc_tmp/third-party" list packages -3 || { rm -rf "$cc_tmp"; return 1; }
    sed 's/^package://' "$cc_tmp/third-party" > "$cc_tmp/apk-capable"
    sed 's/^package://' "$cc_tmp/packages" | LC_ALL=C sort -u > "$cc_tmp/keys"
    [ -f "$BASE/selection.tsv" ] && cat "$BASE/selection.tsv" > "$cc_tmp/selection" || : > "$cc_tmp/selection"
    cc_sig=$(printf 'catalog-v2\n%s\n' "$cc_base"; for cc_key in $(data_manifest_categories "$cc_base") sdcard apks; do
        stat -c '%s:%Y' "$cc_base/manifest/$cc_key.tsv" 2>/dev/null
    done; for cc_key in $(data_manifest_categories "$cc_base"); do stat -c '%s:%Y' "$cc_base/scan-report-$cc_key.tsv" 2>/dev/null; done)
    cc_cached=0
    cc_index="$STATE/catalog-index/$(printf '%s' "$cc_sig" | sha256sum | awk '{print $1}')"
    if [ -n "$cc_base" ] && [ -f "$cc_index/identity" ] && [ "$(cat "$cc_index/identity")" = "$cc_sig" ]; then
        cc_cached=1
        # A cache written by an interrupted or older build may be missing one
        # of the files added later (ex-report caused real-device failures).
        # Never treat identity alone as proof that the complete set exists.
        for cc_key in appdata userde sdcard apks report de-report ex-report; do
            [ -f "$cc_index/$cc_key" ] || { cc_cached=0; break; }
        done
    fi
    if [ "$cc_cached" = 1 ]; then
        for cc_key in appdata userde sdcard apks report de-report ex-report; do
            cp -f "$cc_index/$cc_key" "$cc_tmp/$cc_key" || cc_cached=0
        done
    fi
    if [ "$cc_cached" != 1 ]; then
    : > "$cc_tmp/appdata"; : > "$cc_tmp/userde"
    for cc_key in $(data_manifest_categories "$cc_base"); do
        [ -f "$cc_base/manifest/$cc_key.tsv" ] || continue
        if category_is_userde "$cc_key"; then
            _cc_out="$cc_tmp/userde"
        else
            _cc_out="$cc_tmp/appdata"
        fi
        if category_is_wechat_external "$cc_key"; then
            awk -F "$TAB" '{b+=$1;n++}
                END{printf "com.tencent.mm\t%.0f\t%d\n",b,n}' \
                "$cc_base/manifest/$cc_key.tsv" >> "$_cc_out"
        else
            awk -F "$TAB" '{split($3,a,"/"); p=a[1]; if(p=="") next; b[p]+=$1;n[p]++}
                END{for(p in b) printf "%s\t%.0f\t%d\n",p,b[p],n[p]}' \
                "$cc_base/manifest/$cc_key.tsv" >> "$_cc_out"
        fi
    done
    [ -f "$cc_base/manifest/apks.tsv" ] && cut -f1 "$cc_base/manifest/apks.tsv" > "$cc_tmp/apks" || : > "$cc_tmp/apks"
    # Report statuses override raw presence (e.g. an inherited older copy).
    : > "$cc_tmp/report"; : > "$cc_tmp/de-report"; : > "$cc_tmp/ex-report"
    for cc_key in $(data_manifest_categories "$cc_base"); do
        if category_is_userde "$cc_key"; then
            cat "$cc_base/scan-report-$cc_key.tsv" 2>/dev/null >> "$cc_tmp/de-report" || :
        elif category_is_wechat_external "$cc_key"; then
            cat "$cc_base/scan-report-$cc_key.tsv" 2>/dev/null >> "$cc_tmp/ex-report" || :
        else
            cat "$cc_base/scan-report-$cc_key.tsv" 2>/dev/null >> "$cc_tmp/report" || :
        fi
    done
    if [ -f "$cc_base/manifest/sdcard.tsv" ]; then
        awk -F "$TAB" '{split($3,a,"/");p=(index($3,"/")==0)?"@root":a[1]; b[p]+=$1;n[p]++} END{for(p in b) printf "%s\t%.0f\t%d\n",p,b[p],n[p]}' "$cc_base/manifest/sdcard.tsv" > "$cc_tmp/sdcard"
    else : > "$cc_tmp/sdcard"; fi
        if [ -n "$cc_base" ]; then
            mkdir -p "$STATE/catalog-index"
            cc_cachetmp=$(mktemp -d "$STATE/catalog-index/.build.XXXXXX")
            if [ -n "$cc_cachetmp" ]; then
                for cc_key in appdata userde sdcard apks report de-report ex-report; do cp -f "$cc_tmp/$cc_key" "$cc_cachetmp/$cc_key"; done
                printf '%s\n' "$cc_sig" > "$cc_cachetmp/identity"
                # A complete sibling is published at once. Duplicate builders
                # discard their private result; no reader sees partial files.
                cc_publish="$cc_index.publish"
                if mkdir "$cc_publish" 2>/dev/null; then
                    # An incomplete legacy cache may already exist under the
                    # same key. Move it aside while holding the publish lock so
                    # the complete sibling can replace it atomically.
                    cc_publish_ok=1
                    cc_stale=''
                    if [ -d "$cc_index" ]; then
                        cc_stale="$cc_index.stale.$$"
                        mv "$cc_index" "$cc_stale" || { cc_stale=''; cc_publish_ok=0; }
                    fi
                    if [ "$cc_publish_ok" = 1 ]; then
                        mv "$cc_cachetmp" "$cc_index" 2>/dev/null || :
                    fi
                    [ -z "$cc_stale" ] || rm -rf "$cc_stale"
                    rmdir "$cc_publish" 2>/dev/null
                fi
                [ ! -d "$cc_cachetmp" ] || rm -rf "$cc_cachetmp"
            fi
        fi
    fi
    awk -F "$TAB" -v blacklist="$APP_BLACKLIST" '
        FILENAME==ARGV[1]{off[$1 SUBSEP $2]=1;next}
        FILENAME==ARGV[2]{bytes[$1]+=$2;next}
        FILENAME==ARGV[3]{bytes[$1]+=$2;next}
        FILENAME==ARGV[4]{apk[$1]=1;next}
        FILENAME==ARGV[5]{status[$2]=$3;next}
        FILENAME==ARGV[6]{de[$2]=$3;next}
        FILENAME==ARGV[7]{capable[$1]=1;next}
        {if(index(" " blacklist " "," " $1 " ")>0 || $1=="com.oplus.encryption")status[$1]="excluded_blacklist"
         printf "app\t%s\t%d\t%d\t%.0f\t%d\t%s\t%s\t%d\n",$1,!(off["data" SUBSEP $1] || off["data" SUBSEP "*"]),!(off["apk" SUBSEP $1] || off["apk" SUBSEP "*"]),bytes[$1]+0,apk[$1]+0,status[$1],de[$1],capable[$1]+0}
    ' "$cc_tmp/selection" "$cc_tmp/appdata" "$cc_tmp/userde" "$cc_tmp/apks" "$cc_tmp/report" "$cc_tmp/de-report" "$cc_tmp/apk-capable" "$cc_tmp/keys"
    { printf '@root\n'; for cc_dir in "$SDCARD_ROOT"/* "$SDCARD_ROOT"/.[!.]*; do
        [ -d "$cc_dir" ] || continue; printf '%s\n' "${cc_dir##*/}"; done; } | LC_ALL=C sort -u > "$cc_tmp/dirs"
    awk -F "$TAB" '
        FILENAME==ARGV[1]{if($1=="dir")off[$2]=1;next}
        FILENAME==ARGV[2]{bytes[$1]=$2;n[$1]=$3;next}
        {printf "dir\t%s\t%d\t%.0f\t%d\n",$1,!(off[$1] || off["*"]),bytes[$1]+0,n[$1]+0}
    ' "$cc_tmp/selection" "$cc_tmp/sdcard" "$cc_tmp/dirs"
    if [ -n "$cc_mnt" ]; then
        cc_policy=$(wechat_policy "$cc_mnt")
        find_wechat_backup "$cc_mnt" | while IFS= read -r cc_path; do
            cc_kb=-1 # Recursive size measurement is on demand, never on insertion.
            printf 'external\twechat\t%s\t%s\t%s\n' "${cc_path#"$cc_mnt"/}" "${cc_policy:-ask}" "${cc_kb:-0}"
        done
    fi
    rm -rf "$cc_tmp"
}

# A full baseline is safe only if it would not discard an unselected historical
# item. A pre-existing limited configuration alone does not prevent rotation.
selection_requires_chain() { # previous snapshot directory
    local sc_old="$1" sc_kind sc_on sc_key sc_file sc_sel="$BASE/selection.tsv"
    for sc_kind in sdcard $(data_manifest_categories "$sc_old") apks; do
        sc_file="$sc_old/manifest/$sc_kind.tsv"
        [ -s "$sc_file" ] || continue
        # A temporarily unavailable MultiApp root must not trigger a new full
        # baseline that can later be rotated away while only the historical
        # chain contains that user's data.
        case "$sc_kind" in
            appdata_u[0-9]*|userde_u[0-9]*)
                [ -d "$(category_source "$sc_kind")/com.tencent.mm" ] || return 0
                ;;
            wechat_external_u[0-9]*)
                wechat_external_any_root "$(category_source "$sc_kind")" || return 0
                ;;
        esac
        sc_on=1
        case "$sc_kind" in
            sdcard) sc_key=dir; [ "$BACKUP_FILES" = 1 ] || sc_on=0 ;;
            appdata*) sc_key=data; [ "$BACKUP_APP_DATA" = 1 ] || sc_on=0 ;;
            userde*) sc_key=data; [ "$BACKUP_APP_DATA" = 1 ] && [ "$BACKUP_DE" = 1 ] || sc_on=0 ;;
            wechat_external*) sc_key=data; wechat_external_selected || sc_on=0 ;;
            apks) sc_key=apk; [ "$BACKUP_APKS" = 1 ] || sc_on=0 ;;
        esac
        [ "$sc_on" = 1 ] || return 0
        [ -f "$sc_sel" ] || sc_sel=/dev/null
        if awk -F "$TAB" -v k="$sc_key" -v mode="$APP_MODE" -v whitelist="$APP_WHITELIST" \
            -v scope="$BACKUP_SCOPE" -v dirs="$INCLUDE_DIRS" '
            FILENAME==ARGV[1]{if($1==k)skip[$2]=1;next}
            {p=(k=="apk")?$1:$3; split(p,a,"/"); key=(k=="dir" && index(p,"/")==0)?"@root":(k=="data" && FILENAME ~ /wechat_external\.tsv$/ ? "com.tencent.mm" : a[1])
             if((key in skip) || ("*" in skip))found=1
             if(k=="data" && mode=="whitelist" && index(" " whitelist " "," " key " ")==0)found=1
             if(k=="dir" && scope=="list" && index(" " dirs " "," " key " ")==0)found=1}
             END{exit !found}
        ' "$sc_sel" "$sc_file"; then return 0; fi
    done
    if [ "$(meta_get "$sc_old/meta.conf" scan_warn)" = 1 ]; then
        if selection_is_partial || [ "$BACKUP_APP_DATA" != 1 ] || [ "$BACKUP_DE" != 1 ] || [ "$BACKUP_APKS" != 1 ]; then return 0; fi
    fi
    return 1
}
