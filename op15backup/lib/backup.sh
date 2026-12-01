#!/system/bin/sh
# OP15 一键备份 - 备份流程

SPLIT_TAR=0
IS_FULL=0
TOTAL_KB=0

# 求「变更清单里这些文件一共多大」
# 注意参数顺序：先喂变更清单（小），再喂全量清单（大）。
# 反过来写（先建全量数组）在真机上就是 119 万条记录常驻内存，
# 一次要吃掉几百 MB，正好撞在系统回收内存的枪口上。
sum_kb_for_list() {  # <manifest> <changed-list>
    # 同样不能用 FNR == NR：变更清单为空时，清单的第一行会被当成变更项吃掉。
    awk -F"$TAB" -v cl="${2}" '
        FILENAME == cl { c[$0] = 1; next }
        { if ($3 in c) t += $1 }
        END { printf "%d", t / 1024 }
    ' "$2" "$1" 2>/dev/null
}

check_space() {  # <need_kb>
    _need=${1:-0}
    _free=$(free_kb "$VROOT")
    [ "$_free" -gt 0 ] || return 0
    _need=$((_need + _need / 10 + 10240))
    if [ "$_need" -gt "$_free" ]; then
        log "!! 空间不足：需要 $(hsize_kb $_need)，可用 $(hsize_kb $_free)"
        return 1
    fi
    return 0
}

# Estimate only selected package roots. Walking the entire /data/data to find
# caches for a one-app backup can take minutes and subtract unrelated caches.
estimate_app_kb() {  # <CE or DE root>
    local ea_src="$1" ea_dir ea_pkg ea_total=0 ea_cache=0
    local ea_roots="$STATE/.estimate-roots.$$" ea_caches="$STATE/.estimate-caches.$$"
    : > "$ea_roots"
    for ea_dir in "$ea_src"/*; do
        [ -d "$ea_dir" ] || continue
        ea_pkg=${ea_dir##*/}
        case " $APP_BLACKLIST " in *" $ea_pkg "*) continue ;; esac
        if [ "$APP_MODE" = whitelist ]; then
            case " $APP_WHITELIST " in *" $ea_pkg "*) ;; *) continue ;; esac
        fi
        selection_data_skipped "$ea_pkg" && continue
        printf '%s\000' "$ea_dir" >> "$ea_roots"
    done
    if [ -s "$ea_roots" ]; then
        ea_total=$(xargs -0 du -sk < "$ea_roots" 2>/dev/null | awk '{s+=$1} END{printf "%.0f",s}')
        OP15_EST_APP_ROOT="$ea_src" OP15_EST_TRANSIENT="$APP_TRANSIENT_PATHS" xargs -0 sh -c '
            set -- "$@" -type d \( \( -name cache -o -name code_cache -o -name Cache -o -name "Code Cache" -o -name no_backup
            for transient in $OP15_EST_TRANSIENT; do set -- "$@" -o -path "$OP15_EST_APP_ROOT/$transient"; done
            find "$@" \) ! -path "$OP15_EST_APP_ROOT/com.tencent.mm" ! -path "$OP15_EST_APP_ROOT/com.tencent.mm/*" \
                ! -path "$OP15_EST_APP_ROOT/com.oplus.encryption" ! -path "$OP15_EST_APP_ROOT/com.oplus.encryption/*" -prune -print0' _ < "$ea_roots" > "$ea_caches" 2>/dev/null
        if [ -s "$ea_caches" ]; then
            ea_cache=$(xargs -0 du -sk < "$ea_caches" 2>/dev/null | awk '{s+=$1} END{printf "%.0f",s}')
        fi
    fi
    awk -v total="${ea_total:-0}" -v caches="${ea_cache:-0}" 'BEGIN{n=total-caches; if(n<0)n=0; printf "%.0f",n}'
    rm -f "$ea_roots" "$ea_caches"
}

filter_app_blacklist() {
    [ -n "$APP_BLACKLIST" ] || return 0
    awk -F"$TAB" -v names="$APP_BLACKLIST" '
        BEGIN{n=split(names,a," "); for(i=1;i<=n;i++) bad[a[i]]=1}
        {split($3,p,"/"); if (!(p[1] in bad)) print}
    ' "$1" > "$1.blacklist" && mv -f "$1.blacklist" "$1"
}

# Persist one package-level row for every installed package and every data
# directory we can see.  This is intentionally a compact TSV rather than log
# prose so both the CLI and the app can explain what was (and was not) scanned.
# Format: kind<TAB>package<TAB>status<TAB>file-count<TAB>last-verified-snapshot
write_app_scan_report() {  # <source> <kind> <manifest> <failed-list> [partial-list]
    _as_src="$1"; _as_kind="$2"; _as_man="$3"; _as_failed="$4"; _as_partial="${5:-}"
    _as_pkgs="$STATE/.scan-pkgs.$$"
    _as_counts="$STATE/.scan-counts.$$"
    _as_removed="$STATE/.scan-removed.$$"
    _as_plan="$STATE/.scan-plan.$$"
    # Include installed packages and existing data directories. Some test / ROM
    # pm implementations omit packages which are currently not installed for
    # the foreground user; the filesystem side still needs to be reported.
    {
        pm list packages 2>/dev/null | sed 's/^package://'
        ls -1 "$_as_src" 2>/dev/null
    } | LC_ALL=C sort -u > "$_as_pkgs" || return 1
    _rf=$(removed_path)
    awk -F"$TAB" '($1=="app") {print $2} ($1=="cat" && $2=="apps") {print "*"}' \
        "$_rf" 2>/dev/null | LC_ALL=C sort -u > "$_as_removed"
    awk -F"$TAB" 'NF>=3 { split($3,parts,"/"); if (parts[1] != "") n[parts[1]]++ }
        END { for (pkg in n) print pkg "\t" n[pkg] }' "$_as_man" \
        | LC_ALL=C sort > "$_as_counts" || return 1
    awk -F"$TAB" 'FILENAME==ARGV[1] {counts[$1]=$2; next}
        {print $0 "\t" (counts[$0]+0)}' "$_as_counts" "$_as_pkgs" > "$_as_plan" || return 1

    _as_report="$_TMPD/scan-report-$_as_kind.tsv"
    : > "$_as_report" || return 1
    while IFS="$TAB" read -r _as_pkg _as_count; do
        # Package names are later used as file path components during restore.
        # Ignore malformed listings instead of persisting a path-like value.
        case "$_as_pkg" in ''|*[!A-Za-z0-9_.]*) continue ;; esac
        _as_status=""
        case " $APP_BLACKLIST " in *" $_as_pkg "*) _as_status="excluded_blacklist" ;; esac
        if [ -z "$_as_status" ] && [ "$APP_MODE" = "whitelist" ]; then
            case " $APP_WHITELIST " in *" $_as_pkg "*) ;; *) _as_status="excluded_whitelist" ;; esac
        fi
        if [ -z "$_as_status" ] && [ -s "$_as_removed" ] && { grep -qx '*' "$_as_removed" 2>/dev/null || grep -Fqx "$_as_pkg" "$_as_removed" 2>/dev/null; }; then
            _as_status="excluded_removed"
        fi
        if [ -z "$_as_status" ] && selection_data_skipped "$_as_pkg"; then
            _as_status="not_selected"
            if [ "${_as_count:-0}" -gt 0 ]; then _as_status="retained"; fi
            if [ "$IS_FULL" != 1 ] && [ -f "$_BASEDIR/scan-report-$_as_kind.tsv" ]; then
                _as_previous=$(awk -F"$TAB" -v p="$_as_pkg" '$2==p {print $3}' "$_BASEDIR/scan-report-$_as_kind.tsv")
                case "$_as_previous" in pack_failed|partial|unreadable|retained_failed) _as_status="retained_failed"; SCAN_WARN=1 ;; esac
            fi
        fi
        case "$_as_count" in ''|*[!0-9]*) _as_count=0 ;; esac
        if [ -z "$_as_status" ]; then
            if [ ! -d "$_as_src/$_as_pkg" ]; then
                _as_status="no_data_dir"
            elif [ ! -r "$_as_src/$_as_pkg" ] || [ ! -x "$_as_src/$_as_pkg" ]; then
                _as_status="unreadable"
                SCAN_WARN=1
            elif [ "$_as_partial" != "" ]; then
                case " $_as_partial " in *" $_as_pkg "*) _as_status="partial"; SCAN_WARN=1 ;; esac
            elif [ "$_as_failed" != "" ]; then
                case " $_as_failed " in *" $_as_pkg "*) _as_status="pack_failed"; SCAN_WARN=1 ;; esac
            fi
            if [ -z "$_as_status" ]; then
                if [ "$_as_count" -gt 0 ]; then _as_status="backed_up"; else _as_status="no_files"; fi
            fi
        fi
        _as_source="$SNAP_ID"
        case "$_as_status" in
            retained|retained_failed|pack_failed|unreadable)
                _as_source="-"
                if [ "$IS_FULL" != 1 ] && [ "$_as_count" -gt 0 ]; then
                    _as_source=$(awk -F"$TAB" -v p="$_as_pkg" '$2==p {print $5}' "$_BASEDIR/scan-report-$_as_kind.tsv" 2>/dev/null)
                    if [ -z "$_as_source" ] || [ "$_as_source" = - ]; then
                        _as_last_status=$(awk -F"$TAB" -v p="$_as_pkg" '$2==p {print $3}' "$_BASEDIR/scan-report-$_as_kind.tsv" 2>/dev/null)
                        if [ "$_as_last_status" = backed_up ]; then _as_source="$LATEST"; else _as_source="-"; fi
                    fi
                fi ;;
        esac
        printf '%s\t%s\t%s\t%s\t%s\n' "$_as_kind" "$_as_pkg" "$_as_status" "$_as_count" "$_as_source" >> "$_as_report" || return 1
    done < "$_as_plan"
    rm -f "$_as_pkgs" "$_as_counts" "$_as_removed" "$_as_plan"
    return 0
}

scan_report_count() {  # <appdata|userde> <status>
    [ -f "$_TMPD/scan-report-$1.tsv" ] || { echo 0; return 0; }
    awk -F"$TAB" -v k="$1" -v s="$2" '$1==k && $3==s {n++} END {print n+0}' \
        "$_TMPD/scan-report-$1.tsv" 2>/dev/null
}

write_volume_readme() {
    [ -f "$VROOT/README.txt" ] && return 0
    cat > "$VROOT/README.txt" <<'EOF'
OP15 一键备份 数据目录
=====================

snapshots/            每次备份生成一个快照
  xxxx-xx-xx-xx-xx-xx-full/   全量快照（基线）
  xxxx-xx-xx-xx-xx-xx-incr/   增量快照（只含相对上一快照的变化）
    meta.conf          快照信息
    manifest/          文件指纹清单（用于下次增量对比）
    sdcard/            用户文件增量包
    appdata/           应用数据包（每个应用一个 tar）
    userde/            应用设备加密数据
    wechat_external/   微信 Android/data 与 Android/media 数据
    apks/              已安装应用安装包
    deleted/           该快照对应的删除记录

还原请用手机上的命令，不要手工改动此目录：
  su -c op15backup list
  su -c op15backup restore latest
EOF
}

# ------------------------------------------------------------------
# 微信共享存储数据（Android/data 与 Android/media）
# ------------------------------------------------------------------
wechat_external_selected() {
    if [ -n "${ONLY_APP:-}" ]; then
        [ "$ONLY_APP" = "com.tencent.mm" ] || return 1
    else
        [ "${BACKUP_APP_DATA:-0}" = 1 ] || return 1
        selection_data_skipped com.tencent.mm && return 1
        case " ${APP_BLACKLIST:-} " in *" com.tencent.mm "*) return 1 ;; esac
        if [ "${APP_MODE:-all}" = whitelist ]; then
            case " ${APP_WHITELIST:-} " in *" com.tencent.mm "*) ;; *) return 1 ;; esac
        fi
    fi
    [ -n "${WECHAT_EXTERNAL_DIRS:-}" ]
}

wechat_external_any_root() { # [storage root]
    _wxar_root="${1:-$SDCARD_ROOT}"
    for _wxr in $WECHAT_EXTERNAL_DIRS; do
        [ -d "$_wxar_root/$_wxr" ] && return 0
    done
    return 1
}

write_wechat_external_report() { # <category> <manifest> <status>
    _wer_name="$1"
    _wer_man="$2"
    _wer_status="$3"
    _wer_count=$(wc -l < "$_wer_man" 2>/dev/null | tr -d ' ')
    case "$_wer_count" in ''|*[!0-9]*) _wer_count=0 ;; esac
    printf '%s\tcom.tencent.mm\t%s\t%s\t%s\n' \
        "$_wer_name" "$_wer_status" "$_wer_count" "$SNAP_ID" > "$_TMPD/scan-report-$_wer_name.tsv" || return 1
    if [ "$_wer_status" = partial ] || [ "$_wer_status" = pack_failed ]; then SCAN_WARN=1; fi
}

wechat_external_merge_manifest() { # <base or empty> <captured rows> <deleted paths> <out>
    _wem_base="$1"
    _wem_cap="$2"
    _wem_del="$3"
    _wem_out="$4"
    : > "$_wem_out" || return 1
    if [ -n "$_wem_base" ] && [ -f "$_wem_base" ]; then
        awk -F"$TAB" 'FILENAME==ARGV[1] {drop[$0]=1; next}
            FILENAME==ARGV[2] {repl[$0]=1; next}
            !($3 in drop) && !($3 in repl)' \
            "$_wem_del" "$_wem_cap" "$_wem_base" >> "$_wem_out" || return 1
    fi
    [ ! -s "$_wem_cap" ] || cat "$_wem_cap" >> "$_wem_out" || return 1
    LC_ALL=C sort -T "$STATE" -t "$TAB" -k3,3 "$_wem_out" -o "$_wem_out" || return 1
}

do_wechat_external() { # [category] [storage root]
    wechat_external_selected || return 0
    _wx_name="${1:-wechat_external}"
    _wx_root="${2:-$SDCARD_ROOT}"
    _wx_man="$_TMPD/manifest/$_wx_name.tsv"
    _wx_pack="$_TMPD/$_wx_name"
    _wx_chg="$_TMPD/.chg.$_wx_name"
    _wx_del="$_TMPD/.del.$_wx_name"
    _wx_user=$(category_user "$_wx_name")
    if [ "${BACKUP_PREPARED:-0}" != 1 ]; then
        log "-> 扫描微信共享存储数据（用户 $_wx_user，Android/data、Android/media）"
        prog_phase "扫描微信外部数据"
        prog_scan 1
        manifest_build_exact_dirs "$_wx_root" "$_wx_man" "$WECHAT_EXTERNAL_DIRS" || return 1
        cp -f "$_wx_man" "$_wx_man.selected-scope" || return 1
        apply_removed "$_wx_man" "$_wx_name" || return 1
        if [ "$IS_FULL" = 1 ]; then
            cut -f3 "$_wx_man" > "$_wx_chg" 2>/dev/null || return 1
            : > "$_wx_del"
        else
            manifest_diff "$_BASEDIR/manifest/$_wx_name.tsv" "$_wx_man" \
                "$_wx_chg" "$_wx_del" || return 1
        fi
        prog_scan 0
        log "   微信外部数据文件 $(wc -l < "$_wx_man" | tr -d ' ') 个，本次变化 $(wc -l < "$_wx_chg" | tr -d ' ') 个"
    fi
    [ "${BACKUP_PREPARE_ONLY:-0}" != 1 ] || return 0

    _wx_pending="$_TMPD/.wx.pending"
    _wx_packlist="$_TMPD/.wx.packlist"
    _wx_captured="$_TMPD/.wx.captured.rows"
    _wx_captured_paths="$_TMPD/.wx.captured.paths"
    _wx_deferred="$_TMPD/.wx.deferred.paths"
    _wx_hard=0
    cp -f "$_wx_chg" "$_wx_pending" || return 1
    : > "$_wx_captured"; : > "$_wx_captured_paths"; : > "$_wx_deferred"
    mkdir -p "$_wx_pack" || return 1

    _wx_work_kb=$(sum_kb_for_list "$_wx_man" "$_wx_pending")
    check_space "$_wx_work_kb" || return 1
    prog_stage_total "$_wx_work_kb"
    prog_phase "微信外部数据"

    for _wx_round in 1 2 3; do
        [ -s "$_wx_pending" ] || break
        _wx_fresh="$_TMPD/.wx.fresh.$_wx_round"
        prog_scan 1
        if ! manifest_build_exact_dirs "$_wx_root" "$_wx_fresh" "$WECHAT_EXTERNAL_DIRS"; then
            prog_scan 0
            return 1
        fi
        apply_removed "$_wx_fresh" "$_wx_name" || return 1
        prog_scan 0
        : > "$_wx_packlist"
        awk -F"$TAB" 'FILENAME==ARGV[1] {want[$0]=1; next}
            ($3 in want) {print $3}' "$_wx_pending" "$_wx_fresh" > "$_wx_packlist" || return 1
        : > "$_TMPD/.wx.round.missing"
        awk -F"$TAB" 'FILENAME==ARGV[1] {live[$0]=1; next}
            !($0 in live)' "$_wx_packlist" "$_wx_pending" >> "$_TMPD/.wx.round.missing" || return 1
        [ ! -s "$_TMPD/.wx.round.missing" ] || cat "$_TMPD/.wx.round.missing" >> "$_wx_deferred"
        if [ ! -s "$_wx_packlist" ]; then
            : > "$_wx_pending"
            break
        fi
        _wx_kb=$(sum_kb_for_list "$_wx_fresh" "$_wx_packlist")
        prog_source_cur "$_wx_kb"
        _wx_cap="$_wx_pack/data"
        [ "$_wx_round" = 1 ] || _wx_cap=$(printf '%s/data.capture-%02d' "$_wx_pack" "$_wx_round")
        prog_cur "$_wx_cap"
        pack_list "$_wx_root" "$_wx_packlist" "$_wx_cap"
        _wx_pack_rc=$?
        _wx_changed="$_TMPD/.wx.changed.$_wx_round"
        : > "$_wx_changed"
        _wx_accept=0
        _wx_stable_rc=0
        if [ "$_wx_pack_rc" = 0 ] || [ "$_wx_pack_rc" = 3 ]; then
            prog_scan 1
            verify_source_stable "$_wx_root" "$_wx_fresh" "$_wx_packlist" "$_wx_changed"
            _wx_stable_rc=$?
            prog_scan 0
            if [ "$_wx_pack_rc" = 3 ]; then
                if pack_failed_paths_covered "$_wx_packlist" "$_wx_cap.failed" "$_wx_changed"; then
                    _wx_accept=1
                else
                    _wx_stable_rc=1
                    : > "$_wx_changed"
                fi
            else
                _wx_accept=1
            fi
        fi

        _wx_fragment="$_TMPD/.wx.stable.$_wx_round"
        if [ "$_wx_accept" = 1 ] && { [ "$_wx_stable_rc" = 0 ] || [ -s "$_wx_changed" ]; }; then
            if record_stable_capture "$_wx_fresh" "$_wx_packlist" "$_wx_changed" \
                "$_wx_fragment" "$_wx_captured_paths"; then
                cat "$_wx_fragment" >> "$_wx_captured" || return 1
            else
                rm -f "$_wx_cap.tar" "$_wx_cap".part-* "$_wx_cap.failed" 2>/dev/null
            fi
        else
            rm -f "$_wx_cap.tar" "$_wx_cap".part-* "$_wx_cap.failed" 2>/dev/null
        fi
        rm -f "$_wx_cap.failed" 2>/dev/null
        prog_commit "$_wx_cap"
        if [ "$_wx_stable_rc" = 0 ]; then
            _wx_hard=0
            prog_source_commit "$_wx_kb"
            : > "$_wx_pending"
        elif [ -s "$_wx_changed" ]; then
            _wx_hard=0
            cp -f "$_wx_changed" "$_wx_pending" || return 1
            log "   ! 微信外部数据有 $(wc -l < "$_wx_changed" | tr -d ' ') 个文件在打包期间变化，仅重试这些文件（不暂停微信）"
        else
            _wx_hard=1
            cp -f "$_wx_packlist" "$_wx_pending" || return 1
            log "   ! 微信外部数据复查读取失败，本轮归档不发布"
        fi
        rm -f "$_wx_fragment"
    done

    [ ! -s "$_wx_pending" ] || cat "$_wx_pending" >> "$_wx_deferred"
    LC_ALL=C sort -u -T "$STATE" "$_wx_deferred" -o "$_wx_deferred" || return 1
    _wx_exclude="$_wx_pack/data.capture.exclude"
    if [ -s "$_wx_deferred" ]; then
        cp -f "$_wx_deferred" "$_wx_exclude" || return 1
    else
        rm -f "$_wx_exclude" 2>/dev/null
    fi

    _wx_base=""
    [ "$IS_FULL" = 1 ] || _wx_base="$_BASEDIR/manifest/$_wx_name.tsv"
    wechat_external_merge_manifest "$_wx_base" "$_wx_captured" \
        "$_wx_del" "$_wx_man" || return 1

    if [ -s "$_wx_deferred" ] || [ "$_wx_hard" = 1 ]; then
        write_wechat_external_report "$_wx_name" "$_wx_man" partial || return 1
        log "   ! 微信外部数据已保存稳定文件；未稳定路径保留旧版本并留待下次补齐"
    elif [ -s "$_wx_man" ]; then
        write_wechat_external_report "$_wx_name" "$_wx_man" backed_up || return 1
    else
        write_wechat_external_report "$_wx_name" "$_wx_man" no_files || return 1
    fi
    if [ -s "$_wx_del" ]; then
        cp -f "$_wx_del" "$_TMPD/deleted/$_wx_name.txt" || return 1
    fi
    rm -f "$_wx_pending" "$_wx_packlist" "$_wx_captured" "$_wx_captured_paths" \
        "$_wx_deferred" "$_TMPD"/.wx.fresh.* "$_TMPD"/.wx.changed.* \
        "$_TMPD/.wx.round.missing" 2>/dev/null
    return 0
}

# ------------------------------------------------------------------
# 用户文件（/data/media/0）
# ------------------------------------------------------------------
do_sdcard() {
    _man="$_TMPD/manifest/sdcard.tsv"

    if [ "${BACKUP_PREPARED:-0}" != 1 ]; then
    log "-> 扫描用户文件 $SDCARD_ROOT"
    prog_phase "扫描用户文件"   # 扫描 100 多万个文件要一两分钟，得让面板知道在动
    if [ "$BACKUP_SCOPE" = "list" ]; then
        manifest_build_dirs "$SDCARD_ROOT" "$_man" "$INCLUDE_DIRS" || return 1
    else
        set --
        for _d in $EXCLUDE_DIRS; do set -- "$@" "$SDCARD_ROOT/$_d"; done
        if wechat_external_selected; then
            for _d in $WECHAT_EXTERNAL_DIRS; do set -- "$@" "$SDCARD_ROOT/$_d"; done
        fi
        if [ -f "$BASE/selection.tsv" ]; then
            while IFS="$TAB" read -r _sk _sd; do
                [ "$_sk" = dir ] || continue
                case "$_sd" in '@root') ;; '*') set -- "$@" "$SDCARD_ROOT" ;; *) set -- "$@" "$SDCARD_ROOT/$_sd" ;; esac
            done < "$BASE/selection.tsv"
        fi
        manifest_build "$SDCARD_ROOT" "$_man" "$@" || return 1
    fi

    if [ -f "$BASE/selection.tsv" ]; then
        awk -F"$TAB" 'FILENAME==ARGV[1]{if($1=="dir")skip[$2]=1;next}
            {split($3,a,"/"); k=(index($3,"/")==0)?"@root":a[1]; if(!(k in skip) && !("*" in skip))print}'             "$BASE/selection.tsv" "$_man" > "$_man.selected" && mv -f "$_man.selected" "$_man" || return 1
    fi
    cp -f "$_man" "$_man.selected-scope" || return 1
    selection_inherit dir "$_man" || return 1

    # 用户主动删掉的内容不再进清单：后面的 diff 会把它算成「设备上已没有」，
    # 于是自动写进 deleted 记录，还原时也会被清掉 —— 这就是「真删」。
    apply_removed "$_man" sdcard || return 1

    if [ "$IS_FULL" = "1" ]; then
        cut -f3 "$_man" > "$_TMPD/.chg.sdcard" 2>/dev/null
        : > "$_TMPD/.del.sdcard"
    else
        manifest_diff "$_BASEDIR/manifest/sdcard.tsv" "$_man" "$_TMPD/.chg.sdcard" "$_TMPD/.del.sdcard" || return 1
    fi

    fi
    [ "${BACKUP_PREPARE_ONLY:-0}" != 1 ] || return 0
    _n=$(wc -l < "$_TMPD/.chg.sdcard" 2>/dev/null | tr -d ' ')
    _d=$(wc -l < "$_TMPD/.del.sdcard" 2>/dev/null | tr -d ' ')
    log "   总文件 $(wc -l < "$_man" | tr -d ' ') 个，本次变更 ${_n:-0} 个，删除 ${_d:-0} 个"

    if [ "${_n:-0}" -gt 0 ]; then
        mkdir -p "$_TMPD/sdcard"
        prog_phase "用户文件"
        # 全量时这里没必要再算一遍：上面已经用 du 估过总量了。
        # 而且全量时 _chg 是全部文件，sum_kb_for_list 要把 11 万条路径读进 awk 数组。
        if [ "$IS_FULL" != "1" ]; then
            _kb=$(sum_kb_for_list "$_man" "$_TMPD/.chg.sdcard")
            check_space "$_kb" || return 1
            prog_total_add "$_kb"
        fi
        if [ "$IS_FULL" = 1 ]; then
            prog_stage_total "$(awk -F"$TAB" '{s+=$1} END{printf "%.0f",s/1024}' "$_man")"
        else
            prog_stage_total "$_kb"
        fi
        # 用户文件是打成一整包的，包一旦不完整就没有任何补救办法：
        # 清单里写着「已备份」而包里没有，下次增删对比又会把这些文件当成
        # 没变化从而永远不再备份。所以这里必须中止，而不是继续生成快照。
        prog_item "sdcard"
        _sd_source_kb=$(sum_kb_for_list "$_man" "$_TMPD/.chg.sdcard")
        prog_source_cur "$_sd_source_kb"
        prog_cur "$_TMPD/sdcard/data"     # 让采样进程盯着这个 tar 长大
        pack_list "$SDCARD_ROOT" "$_TMPD/.chg.sdcard" "$_TMPD/sdcard/data"
        _prc=$?
        prog_commit "$_TMPD/sdcard/data"  # 失败时归档已被删，加 0
        if [ "$_prc" != "0" ]; then
            rm -f "$_TMPD/sdcard/data.tar" "$_TMPD/sdcard/data".part-* "$_TMPD/sdcard/data.failed" 2>/dev/null
            log "!! 用户文件打包失败（rc=${_prc}），本次备份中止，不生成残缺快照"
            return 1
        fi
        if ! verify_source_stable "$SDCARD_ROOT" "$_man" "$_TMPD/.chg.sdcard"; then
            log "!! 用户文件在扫描/打包期间发生变化，或复查时无法读取；不发布本次快照"
            return 1
        fi
        prog_source_commit "$_sd_source_kb"
        log "   已打包用户文件 $(hsize_kb $(arch_kb "$_TMPD/sdcard"))"
    fi

    if [ "${_d:-0}" -gt 0 ]; then
        mkdir -p "$_TMPD/deleted"
        cp -f "$_TMPD/.del.sdcard" "$_TMPD/deleted/sdcard.txt"
    fi
    return 0
}

# ------------------------------------------------------------------
# 应用数据（/data/data 与 /data/user_de/0）
# ------------------------------------------------------------------
refresh_app_list() { # <root> <package> <kind> <fresh manifest> <changed list> <baseline slice>
    local ra_root="$1" ra_pkg="$2" ra_kind="$3" ra_man="$4" ra_list="$5" ra_base="$6"
    manifest_build_dirs "$ra_root" "$ra_man" "$ra_pkg" || return 1
    apply_removed "$ra_man" "$ra_kind" || return 1
    if [ "$IS_FULL" = 1 ]; then
        cut -f3 "$ra_man" > "$ra_list" || return 1
    else
        manifest_diff "$ra_base" "$ra_man" "$ra_list" "$ra_list.deleted" || return 1
    fi
}

# Retry only paths that were still changing in the previous capture. New files
# created after the task began belong to the next task; this gives each backup
# a finite boundary instead of chasing a live application forever.
refresh_app_sublist() { # <root> <pkg> <kind> <fresh> <next> <pending> <base> <deferred>
    local rs_root="$1" rs_man="$4" rs_next="$5"
    local rs_pending="$6" rs_deferred="$8"
    manifest_refresh_paths "$rs_root" "$rs_pending" "$rs_man" "$rs_next" "$rs_deferred"
}

log_sdcard_change_summary() { # <change-list> <manifest>
    local ls_changes="$1" ls_manifest="$2" ls_photos ls_videos ls_audio ls_other ls_bytes
    [ -s "$ls_changes" ] || return 0
    set -- $(awk -F"$TAB" '
        FILENAME==ARGV[1] {changed[$0]=1; next}
        {
            if (!($3 in changed)) next
            p=tolower($3)
            if (p ~ /\.(jpg|jpeg|png|heic|heif|webp|gif|bmp|dng)$/) photos++
            else if (p ~ /\.(mp4|mov|mkv|avi|webm|3gp|m4v|ts)$/) videos++
            else if (p ~ /\.(mp3|aac|wav|m4a|flac|ogg|opus|amr)$/) audio++
            else other++
            bytes += $1
        }
        END { printf "%d %d %d %d %.0f\n", photos+0, videos+0, audio+0, other+0, bytes+0 }
    ' "$ls_changes" "$ls_manifest")
    ls_photos="${1:-0}"; ls_videos="${2:-0}"; ls_audio="${3:-0}"
    ls_other="${4:-0}"; ls_bytes="${5:-0}"
    case "$ls_photos:$ls_videos:$ls_audio" in
        0:0:0) return 0 ;;
    esac
    log "   已发现照片 ${ls_photos} 个、视频 ${ls_videos} 个、音频 ${ls_audio} 个（约 $(hsize_kb "$(awk -v b="$ls_bytes" 'BEGIN{printf "%.0f",b/1024}')")）；用户文件排在应用数据之后写入"
}

record_stable_capture() { # <fresh> <candidate> <changed> <fragment> <captured-paths>
    local rc_fresh="$1" rc_candidate="$2" rc_changed="$3" rc_fragment="$4" rc_paths="$5"
    : > "$STATE/.rc.stable.$$"
    LC_ALL=C sort -u -T "$STATE" "$rc_candidate" > "$STATE/.rc.candidate.$$" || return 1
    if [ -s "$rc_changed" ]; then
        LC_ALL=C sort -u -T "$STATE" "$rc_changed" > "$STATE/.rc.changed.$$" || return 1
        LC_ALL=C comm -23 "$STATE/.rc.candidate.$$" "$STATE/.rc.changed.$$" > "$STATE/.rc.stable.$$" || return 1
    else
        cp -f "$STATE/.rc.candidate.$$" "$STATE/.rc.stable.$$" || return 1
    fi
    : > "$rc_fragment"
    if [ -s "$STATE/.rc.stable.$$" ]; then
        awk -F"$TAB" 'FILENAME==ARGV[1] {keep[$0]=1; next} ($3 in keep)' \
            "$STATE/.rc.stable.$$" "$rc_fresh" > "$rc_fragment" || return 1
        cat "$STATE/.rc.stable.$$" >> "$rc_paths" || return 1
        LC_ALL=C sort -u -T "$STATE" "$rc_paths" -o "$rc_paths" || return 1
    fi
    rm -f "$STATE/.rc.candidate.$$" "$STATE/.rc.changed.$$" "$STATE/.rc.stable.$$"
    [ -s "$rc_fragment" ]
}

assemble_app_manifest() { # <fresh> <base> <captured-manifest> <captured-paths> <deferred-paths> <out>
    local am_fresh="$1" am_base="$2" am_captured="$3" am_keep="$4"
    local am_defer="$5" am_out="$6"
    if [ ! -f "$am_base" ]; then
        cat "$am_captured" > "$am_out" || return 1
        return 0
    fi
    awk -F"$TAB" 'FILENAME==ARGV[1] {keep[$0]=1; next}
                   FILENAME==ARGV[2] {defer[$0]=1; next}
                   {if(!($3 in keep) && !($3 in defer)) print}' \
        "$am_keep" "$am_defer" "$am_fresh" > "$STATE/.am.fresh.$$" || return 1
    awk -F"$TAB" 'FILENAME==ARGV[1] {defer[$0]=1; next}
                   ($3 in defer)' "$am_defer" "$am_base" > "$STATE/.am.base.$$" || return 1
    cat "$STATE/.am.fresh.$$" "$STATE/.am.base.$$" "$am_captured" > "$am_out" || return 1
    LC_ALL=C sort -T "$STATE" -t "$TAB" -k3,3 "$am_out" -o "$am_out" || return 1
    rm -f "$STATE/.am.fresh.$$" "$STATE/.am.base.$$"
}

do_appdata() {
    _src="$1"      # /data/data 或 /data/user_de/0
    _name="$2"     # appdata / userde
    _app_user="${APP_USER_ID:-$(category_user "$_name")}"
    _man="$_TMPD/manifest/$_name.tsv"
    _pack="$_TMPD/$_name"
    if [ "${BACKUP_PREPARED:-0}" != 1 ]; then
    if [ "$_app_user" = 0 ]; then
        _pk=$(pm list packages 2>/dev/null | awk '/^package:/{n++} END{print n+0}')
    else
        _pk=$(pm list packages --user "$_app_user" 2>/dev/null | awk '/^package:/{n++} END{print n+0}')
    fi
    check_app_visibility "$_src" "$_pk" || return 1
    log "-> 扫描应用数据 ${_src}（文件多时要几分钟，别当卡死）"
    [ -z "$APP_TRANSIENT_PATHS" ] || log "   排除可重建的运行统计日志：$APP_TRANSIENT_PATHS"
    # 应用数据要扫两遍（/data/data 和 /data/user_de/0），第二遍以前也叫「扫描应用数据」，
    # 用户看到名字没变、百分比不动，只能理解成卡死。这里标出第几遍，并交代清楚在扫什么。
    _tot=$(ls -1 "$_src" 2>/dev/null | wc -l | tr -d ' ')
    if [ "$_name" = "userde" ]; then
        prog_phase "扫描设备加密数据（2/2）"
    else
        prog_phase "扫描应用数据（1/2）"
    fi
    # 扫描期间没有可靠进度：done 不动、total 还差这一半没算，
    # 不标记的话界面上会停在一个假的 99%。
    prog_scan 1

    selection_app_manifest "$_src" "$_man" || return 1
    cp -f "$_man" "$_man.selected-scope" || return 1
    selection_inherit data "$_man" || return 1

    filter_app_blacklist "$_man" || return 1
    apply_removed "$_man" "$_name" || return 1

    check_app_visibility "$_src" "$_pk" || return 1

    if [ "$IS_FULL" = "1" ]; then
        cut -f3 "$_man" > "$_TMPD/.chg.$_name" 2>/dev/null
        : > "$_TMPD/.del.$_name"
    else
        manifest_diff "$_BASEDIR/manifest/$_name.tsv" "$_man" "$_TMPD/.chg.$_name" "$_TMPD/.del.$_name" || return 1
    fi

    fi
    [ "${BACKUP_PREPARE_ONLY:-0}" != 1 ] || return 0
    # 应用总数在扫描前已经数过了（只列一级目录，不读清单）
    prog_scan 0
    _n=$(wc -l < "$_TMPD/.chg.$_name" 2>/dev/null | tr -d ' ')
    log "   应用总数 ${_tot:-0} 个，本次变更文件 ${_n:-0} 个"

    # 空间预检只算一次总量。
    # 不能放在循环里按包算：那要对 125MB 的清单重读 750 遍，比备份本身还慢。
    # 全量时同样跳过——cmd_backup 已经用 du 估过，_chg 是全部文件，
    # 让 awk 吞 119 万条记录会把内存打满。
    _stage_kb=0
    if [ "${_n:-0}" -gt 0 ] && [ "$IS_FULL" != "1" ]; then
        _kb=$(sum_kb_for_list "$_man" "$_TMPD/.chg.$_name")
        check_space "$_kb" || return 1
        prog_total_add "$_kb"
        _stage_kb=$_kb
    fi
    if [ "$IS_FULL" = 1 ]; then
        _stage_kb=$(awk -F"$TAB" '{s+=$1} END{printf "%.0f",s/1024}' "$_man")
    fi
    prog_stage_total "$_stage_kb"

    if [ "$_name" = "userde" ]; then
        prog_phase "设备加密数据"
    else
        prog_phase "应用数据"
    fi

    # 变更清单按包分组，一次 awk 完成。
    # 不能对每个包再读一遍变更清单：全量时是 106 万行 × 750 个包，纯属自找。
    rm -rf "$_TMPD/pl"
    mkdir -p "$_TMPD/pl" || return 1
    if [ "${_n:-0}" -gt 0 ]; then
        # -T 显式指定临时目录：全量时这是 100 多万行，sort 一定要落盘。
        # 不指定的话默认往 $TMPDIR 或当前目录写，在只读根分区上会直接失败。
        LC_ALL=C sort -T "$STATE" -u "$_TMPD/.chg.$_name" > "$_TMPD/.sorted-apps" 2>/dev/null || return 1
        awk -v d="$_TMPD/pl" '
            {
                i = index($0, "/")
                p = (i > 1) ? substr($0, 1, i - 1) : $0
                if (p != cur) { if (cur != "") close(f); cur = p; f = d "/" p ".lst" }
                print > f
            }' "$_TMPD/.sorted-apps" || return 1
        rm -f "$_TMPD/.sorted-apps"
        # Rechecking every package against the full million-row manifest would
        # reread that manifest hundreds of times. Group once, then compare only
        # the target package's rows after each archive is written.
        LC_ALL=C sort -T "$STATE" -t "$TAB" -k3,3 "$_man" > "$_TMPD/.sorted-app-manifest" 2>/dev/null || return 1
        awk -F"$TAB" -v d="$_TMPD/pl" '
            { i=index($3,"/"); if(i<=1) next; p=substr($3,1,i-1)
              if(p!=cur) {if(cur!="") close(f); cur=p; f=d "/" p ".manifest"}
              print > f }
        ' "$_TMPD/.sorted-app-manifest" || return 1
        rm -f "$_TMPD/.sorted-app-manifest"
        # Incremental refreshes compare with the original baseline, never with
        # the earlier live scan. Group it once instead of rereading it per app.
        if [ "$IS_FULL" != 1 ] && [ -s "$_BASEDIR/manifest/$_name.tsv" ]; then
            LC_ALL=C sort -T "$STATE" -t "$TAB" -k3,3 "$_BASEDIR/manifest/$_name.tsv" > "$_TMPD/.sorted-app-base" || return 1
            awk -F"$TAB" -v d="$_TMPD/pl" '
                {i=index($3,"/"); if(i<=1) next; p=substr($3,1,i-1)
                 if(p!=cur) {if(cur!="") close(f); cur=p; f=d "/" p ".base"}
                 print > f}
            ' "$_TMPD/.sorted-app-base" || return 1
            rm -f "$_TMPD/.sorted-app-base"
        fi
    fi

    # Revisit failed packages even when the regular delta is empty. Refresh
    # against the real retained baseline, so unchanged files are not recopied.
    if [ "$IS_FULL" != 1 ] && [ -f "$_BASEDIR/scan-report-$_name.tsv" ]; then
        awk -F"$TAB" '$3=="pack_failed" || $3=="partial" || $3=="unreadable" || $3=="retained_failed" {print $2}' \
            "$_BASEDIR/scan-report-$_name.tsv" > "$_TMPD/pl/retry-packages"
        if [ "${_n:-0}" = 0 ] && [ -s "$_TMPD/pl/retry-packages" ]; then
            LC_ALL=C sort -T "$STATE" -t "$TAB" -k3,3 "$_man" > "$_TMPD/.sorted-app-manifest" || return 1
            awk -F"$TAB" -v d="$_TMPD/pl" '
                {split($3,p,"/"); if(p[1]!=cur) {if(cur!="") close(f); cur=p[1]; f=d "/" cur ".manifest"}; print > f}
            ' "$_TMPD/.sorted-app-manifest" || return 1
            rm -f "$_TMPD/.sorted-app-manifest"
        fi
        while IFS= read -r _retry_pkg; do
            case "$_retry_pkg" in ''|.|..|*[!A-Za-z0-9_.]*) continue ;; esac
            selection_data_skipped "$_retry_pkg" && continue
            [ -d "$_src/$_retry_pkg" ] || continue
            case " $APP_BLACKLIST " in *" $_retry_pkg "*) continue ;; esac
            if [ "$APP_MODE" = whitelist ]; then case " $APP_WHITELIST " in *" $_retry_pkg "*) ;; *) continue ;; esac; fi
            [ -f "$_TMPD/pl/$_retry_pkg.manifest" ] || \
                awk -F"$TAB" -v p="$_retry_pkg/" 'index($3,p)==1' "$_man" > "$_TMPD/pl/$_retry_pkg.manifest" || return 1
            cut -f3 "$_TMPD/pl/$_retry_pkg.manifest" > "$_TMPD/pl/$_retry_pkg.lst" || return 1
            if [ ! -f "$_TMPD/pl/$_retry_pkg.base" ] && [ -f "$_BASEDIR/manifest/$_name.tsv" ]; then
                awk -F"$TAB" -v p="$_retry_pkg/" 'index($3,p)==1' "$_BASEDIR/manifest/$_name.tsv" > "$_TMPD/pl/$_retry_pkg.base" || return 1
            fi
            # A missing/empty list still enters the loop for a fresh rescan.
            _n=1
        done < "$_TMPD/pl/retry-packages"
    fi

    _pkgn=0
    _failn=0
    _failed=""
    _partial=""
    [ "${_n:-0}" -gt 0 ] && mkdir -p "$_pack"
    # Capture stable files immediately. Later rounds contain only paths that
    # changed during the previous capture, so each task has a finite boundary.
    for _round in 1 2 3; do
    for _lst in "$_TMPD/pl"/*.lst; do
        [ -e "$_lst" ] || continue
        _pkg=$(basename "$_lst" .lst)
        [ "$_round" = 1 ] || [ -f "$_TMPD/pl/$_pkg.retry" ] || continue
        case " $APP_BLACKLIST " in *" $_pkg "*) continue ;; esac
        [ -d "$_src/$_pkg" ] || { log "!! 应用目录在扫描后消失：$_pkg"; return 1; }
        prog_item "$_pkg"
        : > "$_TMPD/pl/$_pkg.seen"
        _fresh="$_TMPD/pl/$_pkg.fresh"
        _next="$_TMPD/pl/$_pkg.next"
        _captured="$_TMPD/pl/$_pkg.captured.rows"
        _captured_paths="$_TMPD/pl/$_pkg.captured.paths"
        _deferred="$_TMPD/pl/$_pkg.deferred.paths"
        _remaining="$_TMPD/pl/$_pkg.remaining"
        touch "$_captured" "$_captured_paths" "$_deferred"
        prog_scan 1
        if [ "$_round" = 1 ]; then
            refresh_app_list "$_src" "$_pkg" "$_name" "$_fresh" "$_next" \
                "$_TMPD/pl/$_pkg.base"
        else
            cp -f "$_lst" "$_TMPD/pl/$_pkg.pending" || return 1
            refresh_app_sublist "$_src" "$_pkg" "$_name" "$_fresh" "$_next" \
                "$_TMPD/pl/$_pkg.pending" "$_TMPD/pl/$_pkg.base" "$_deferred"
        fi
        _prc=$?
        prog_scan 0
        rm -f "$_TMPD/pl/$_pkg.pending"
        if [ "$_prc" = 0 ]; then
            cp -f "$_next" "$_lst" || return 1
            _c=$(wc -l < "$_lst" | tr -d ' ')
        else
            _c=0
        fi
        if [ "$_prc" = 0 ] && [ "${_c:-0}" -gt 0 ]; then
            _kb=$(sum_kb_for_list "$_fresh" "$_lst")
            check_space "$_kb" || return 1
            prog_source_cur "$_kb"
            _cap="$_pack/$_pkg"
            _base_taken=0
            [ -e "$_cap.tar" ] && _base_taken=1
            for _existing in "$_cap".part-*; do
                [ -e "$_existing" ] && _base_taken=1
            done
            if [ "$_base_taken" = 1 ]; then
                _cap=$(printf '%s/%s.capture-%02d' "$_pack" "$_pkg" "$_round")
            fi
            prog_cur "$_cap"
            pack_list "$_src" "$_lst" "$_cap"
            _prc=$?
            _pack_rc=$_prc
            _changed="$_TMPD/pl/$_pkg.changed"
            : > "$_changed"
            _accept_archive=0
            if [ "$_pack_rc" = 0 ] || [ "$_pack_rc" = 3 ]; then
                prog_scan 1
                if ! verify_source_stable "$_src" "$_fresh" "$_lst" "$_changed"; then
                    if [ -s "$_changed" ]; then
                        if [ "$_round" = 1 ]; then
                            log "   ! $_pkg 第一次捕获未稳定，将刷新文件清单后重试一次；后续只重试仍变化的文件（不暂停应用）"
                        else
                            log "   ! $_pkg 有 $(wc -l < "$_changed" | tr -d ' ') 个文件在打包期间变化，将只重试这些文件"
                        fi
                    else
                        log "   ! $_pkg 源文件复查读取失败，本组归档不能作为成功内容"
                    fi
                    _prc=1
                else
                    _prc=0
                fi
                prog_scan 0
                if [ "$_pack_rc" = 3 ]; then
                    if pack_failed_paths_covered "$_lst" "$_cap.failed" "$_changed"; then
                        _accept_archive=1
                        log "   + $_pkg tar 失败路径均在打包期间发生变化，保留其余稳定文件，变化路径下轮补备"
                    else
                        _prc=1
                        : > "$_changed"
                        log "   ! $_pkg tar 失败路径无法全部证明为动态变化，本组归档作废"
                    fi
                elif [ "$_pack_rc" = 0 ]; then
                    _accept_archive=1
                fi
            fi
            _fragment="$_TMPD/pl/$_pkg.stable.$_round"
            if [ "$_accept_archive" = 1 ] && { [ "$_prc" = 0 ] || [ -s "$_changed" ]; }; then
                if record_stable_capture "$_fresh" "$_lst" "$_changed" "$_fragment" "$_captured_paths"; then
                    cat "$_fragment" >> "$_captured" || return 1
                else
                    rm -f "$_cap.tar" "$_cap".part-* "$_cap.failed" 2>/dev/null
                fi
            else
                rm -f "$_cap.tar" "$_cap".part-* "$_cap.failed" 2>/dev/null
            fi
            rm -f "$_cap.failed" 2>/dev/null
            prog_commit "$_cap"
            rm -f "$_fragment"
            if [ "$_prc" = 0 ]; then
                rm -f "$_remaining" "$_TMPD/pl/$_pkg.hard"
                prog_source_commit "$_kb"
            elif [ -s "$_changed" ]; then
                cp -f "$_changed" "$_remaining" || return 1
                rm -f "$_TMPD/pl/$_pkg.hard"
                prog_source_cur 0
            else
                cp -f "$_lst" "$_remaining" || return 1
                : > "$_TMPD/pl/$_pkg.hard"
                prog_source_cur 0
            fi
        elif [ "$_prc" = 0 ]; then
            rm -f "$_remaining" "$_TMPD/pl/$_pkg.hard"
        else
            : > "$_TMPD/pl/$_pkg.hard"
        fi
        if [ -s "$_remaining" ]; then
            cp -f "$_remaining" "$_lst" || return 1
            : > "$_TMPD/pl/$_pkg.retry"
        else
            rm -f "$_lst" "$_TMPD/pl/$_pkg.retry"
        fi
    done
    done

    # Publish only verified rows. Paths still changing at the final boundary are
    # excluded from every tentative archive and keep their previous chain value.
    for _seen in "$_TMPD/pl"/*.seen; do
        [ -e "$_seen" ] || continue
        _pkg=$(basename "$_seen" .seen)
        _fresh="$_TMPD/pl/$_pkg.fresh"
        _captured="$_TMPD/pl/$_pkg.captured.rows"
        _captured_paths="$_TMPD/pl/$_pkg.captured.paths"
        _deferred="$_TMPD/pl/$_pkg.deferred.paths"
        _remaining="$_TMPD/pl/$_pkg.remaining"
        _exclude="$_pack/$_pkg.capture.exclude"
        _have=0
        [ -s "$_captured_paths" ] && _have=1
        [ -s "$_remaining" ] && cat "$_remaining" >> "$_deferred"
        LC_ALL=C sort -u -T "$STATE" "$_deferred" -o "$_deferred" || return 1
        if [ -s "$_deferred" ]; then
            cp -f "$_deferred" "$_exclude" || return 1
        else
            rm -f "$_exclude" 2>/dev/null
        fi
        if [ "$_have" = 1 ]; then
            assemble_app_manifest "$_fresh" "$_TMPD/pl/$_pkg.base" "$_captured" \
                "$_captured_paths" "$_deferred" "$_TMPD/pl/$_pkg.manifest" || return 1
            _pkgn=$((_pkgn + 1))
            _failn=0
            if [ -s "$_remaining" ] || [ -f "$_TMPD/pl/$_pkg.hard" ]; then
                _partial="$_partial $_pkg"
                SCAN_WARN=1
                log "   ! $_pkg 已保存稳定文件，未稳定路径留待下次继续补备"
            else
                log "   + $_pkg 捕获完成"
            fi
        elif [ -f "$_TMPD/pl/$_pkg.hard" ] || [ -s "$_remaining" ]; then
            _failn=$((_failn + 1))
            _failed="$_failed $_pkg"
            log "   ! $_pkg 没有可验证的稳定文件，本次保留旧版本"
        else
            assemble_app_manifest "$_fresh" "$_TMPD/pl/$_pkg.base" "$_captured" \
                "$_captured_paths" "$_deferred" "$_TMPD/pl/$_pkg.manifest" || return 1
        fi
        if [ "$_failn" -ge 6 ]; then
            log "!! 连续 $_failn 个应用完全捕获失败，硬盘可能已拔出或已写满，中止备份"
            return 1
        fi
        if ! writable_dir "$VROOT"; then
            log "!! 硬盘已不可写（可能被拔出），中止备份"
            return 1
        fi
    done

    if [ "${_n:-0}" -gt 0 ]; then
        # Successful refreshed slices replace their old metadata. Untouched or
        # failed slices retain the initial scan until failure filtering below.
        cat "$_TMPD/pl/"*.manifest > "$_man" || return 1
        if [ "$IS_FULL" != 1 ]; then
            manifest_diff "$_BASEDIR/manifest/$_name.tsv" "$_man" "$_TMPD/.chg.$_name" "$_TMPD/.del.$_name" || return 1
        fi
    fi

    # Keep the previous recoverable version for a failed incremental package.
    # Never turn an unsuccessful capture into source deletion records. Full
    # baselines cannot inherit another independent chain and report missing data.
    if [ -n "$_failed" ]; then
        SCAN_WARN=1
        awk -F"$TAB" -v list="$_failed" '
            BEGIN {k=split(list,a," "); for(i=1;i<=k;i++) bad[a[i]]=1}
            {split($3,p,"/"); if(!(p[1] in bad)) print}
        ' "$_man" > "$_man.new" || return 1
        if [ "$IS_FULL" != 1 ] && [ -f "$_BASEDIR/manifest/$_name.tsv" ]; then
            awk -F"$TAB" -v list="$_failed" '
                BEGIN {k=split(list,a," "); for(i=1;i<=k;i++) bad[a[i]]=1}
                {split($3,p,"/"); if(p[1] in bad) print}
            ' "$_BASEDIR/manifest/$_name.tsv" >> "$_man.new" || return 1
        fi
        mv -f "$_man.new" "$_man" || return 1
        log "   ! 本次未更新的应用：$_failed；已有旧版本按原链保留，无旧版本的明确记为遗漏"
    fi
    if [ "$IS_FULL" != 1 ]; then
        manifest_diff "$_BASEDIR/manifest/$_name.tsv" "$_man" "$_TMPD/.chg.$_name" "$_TMPD/.del.$_name" || return 1
    fi

    # The manifest is the restore source of truth; this report explains the
    # per-package result next to it. Fail the backup if the report itself could
    # not be written, rather than publishing an uninspectable snapshot.
    write_app_scan_report "$_src" "$_name" "$_man" "$_failed" "$_partial" || {
        log "!! 无法写入应用扫描报告，本次备份中止"
        return 1
    }

    # 删除记录保留完整相对路径，还原时要按路径删（旧版只记包名，无法使用）
    if [ -s "$_TMPD/.del.$_name" ]; then
        mkdir -p "$_TMPD/deleted"
        cp -f "$_TMPD/.del.$_name" "$_TMPD/deleted/$_name.txt"
        _dn=$(wc -l < "$_TMPD/.del.$_name" | tr -d ' ')
        log "   已删除文件 ${_dn} 个（记入删除清单）"
    fi
    [ "$_pkgn" -gt 0 ] && log "   实际打包 $_pkgn 个应用"
    rm -rf "$_TMPD/pl" "$_TMPD/.one" "$_TMPD/.pkg.$_name" "$_TMPD/.dpkg.$_name" 2>/dev/null
    return 0
}

# ------------------------------------------------------------------
# APK
# ------------------------------------------------------------------
build_apk_sig() {  # <输出文件>
    _o="$1"
    : > "$_o"

    # 一次 pm 调用拿到全部「包名 + base.apk 路径」。
    # 原方案对每个包单独跑 `pm path`，750 个应用就是 750 次 binder 往返，
    # 光这一步就要两三分钟，而日常增量总共才三分钟。
    pm_capture "$STATE/.pkgpaths.raw.$$" list packages -3 -f || return 1
    sed 's/^package://' "$STATE/.pkgpaths.raw.$$" > "$STATE/.pkgpaths.$$" || return 1

    if grep -q '/' "$STATE/.pkgpaths.$$" 2>/dev/null; then
        _n=0
        while IFS= read -r _line; do
            [ -n "$_line" ] || continue
            # 格式: /data/app/~~xxx==/com.foo-yyy==/base.apk=com.foo
            # 路径里带 ==，所以只能按最后一个 = 切开
            _pkg="${_line##*=}"
            _path="${_line%=*}"
            [ -n "$_pkg" ] && [ -n "$_path" ] || continue
            case " $APP_BLACKLIST " in *" $_pkg "*) continue ;; esac
            selection_excluded apk "$_pkg" && continue
            selection_excluded apk '*' && continue
            # 同一安装目录下的 split APK 也必须备份，只有 base.apk 无法补装拆分应用。
            _sig=""
            for _apk_path in "${_path%/*}"/*.apk; do
                [ -f "$_apk_path" ] || continue
                _s=$(stat -c '%s:%Y' "$_apk_path" 2>/dev/null) || return 1
                _sig="$_sig$_apk_path|$_s;"
            done
            [ -n "$_sig" ] || { log "!! 安装包不可读：$_pkg"; return 1; }
            printf '%s\t%s\n' "$_pkg" "$_sig" >> "$_o" || return 1
            _n=$((_n + 1))
        done < "$STATE/.pkgpaths.$$"
        log "   已记录 $_n 个应用的安装包指纹"
        return 0
    fi

    # 兜底：这个 ROM 的 pm 不支持 -f，退回逐包查询
    pm_capture "$STATE/.pkgs.raw.$$" list packages -3 || return 1
    sed 's/^package://' "$STATE/.pkgs.raw.$$" | sort > "$STATE/.pkgs.$$"
    while read -r _pkg; do
        [ -n "$_pkg" ] || continue
        case " $APP_BLACKLIST " in *" $_pkg "*) continue ;; esac
        selection_excluded apk "$_pkg" && continue
        selection_excluded apk '*' && continue
        _paths=$(pm path "$_pkg" 2>/dev/null | sed 's/^package://')
        [ -n "$_paths" ] || return 1
        _sig=""
        for _p in $_paths; do
            _s=$(stat -c '%s:%Y' "$_p" 2>/dev/null) || return 1
            _sig="$_sig$_p|$_s;"
        done
        printf '%s\t%s\n' "$_pkg" "$_sig" >> "$_o"
    done < "$STATE/.pkgs.$$"
    return 0
}

do_apks() {
    log "-> 扫描已安装应用"
    prog_phase "扫描安装包"
    _man="$_TMPD/manifest/apks.tsv"
    if [ "${BACKUP_PREPARED:-0}" != 1 ]; then
    build_apk_sig "$_man" || { log "!! 安装包扫描失败，中止备份"; return 1; }
    cp -f "$_man" "$_man.selected-scope" || return 1
    selection_inherit apk "$_man" || return 1
    # 删掉安装包的应用不再复制 apk，也不再进清单
    apply_removed "$_man" apks || return 1

    # 原来这里还会再存一份 packages.txt，但全项目没有任何地方读它，
    # 白白多一次 pm 调用（冷启动要一秒多），删掉。

    if [ "$IS_FULL" = "1" ] || [ ! -f "$_BASEDIR/manifest/apks.tsv" ]; then
        cut -f1 "$_man" > "$_TMPD/.chg.apks"
    else
        # 基线 apks.tsv 为空时，FNR == NR 会把新清单的第一行也当成基线行吞掉，
        # 那个应用的 APK 就永远不会被备份
        awk -F"$TAB" -v old="$_BASEDIR/manifest/apks.tsv" '
            FILENAME == old { a[$1] = $2; next }
            { if (!($1 in a) || a[$1] != $2) print $1 }
        ' "$_BASEDIR/manifest/apks.tsv" "$_man" > "$_TMPD/.chg.apks"
    fi

    fi
    [ "${BACKUP_PREPARE_ONLY:-0}" != 1 ] || return 0
    _n=$(wc -l < "$_TMPD/.chg.apks" | tr -d ' ')
    log "   需更新安装包 ${_n:-0} 个"
    [ "${_n:-0}" -gt 0 ] || return 0

    # 空间预检。APK 这块很容易被忽略：一个满配手机 /data/app 有 40G 以上，
    # 而它只在「第一次备份」或「刚打开 BACKUP_APKS」时整批复制，
    # 不预检的话就是一路 cp 到写满，最后得到一堆半截的 apk 文件。
    # 体积直接从 apks.tsv 里每个 apk 的 size 字段累加，不用再扫一遍 /data/app。
    _need_kb=$(awk -F"$TAB" -v chg="$_TMPD/.chg.apks" '
        FILENAME == chg { want[$1] = 1; next }
        ($1 in want) {
            n = split($2, parts, ";")
            for (i = 1; i <= n; i++) {
                if (parts[i] == "") continue
                p = index(parts[i], "|")
                if (p == 0) continue
                rest = substr(parts[i], p + 1)
                c = index(rest, ":")
                if (c > 1) t += substr(rest, 1, c - 1)
            }
        }
        END { printf "%d", t / 1024 }
    ' "$_TMPD/.chg.apks" "$_man" 2>/dev/null)
    check_space "${_need_kb:-0}" || return 1
    # 全量时上面 du /data/app 已经算进总量了，这里再加一次就会虚高一倍
    [ "$IS_FULL" = "1" ] || prog_total_add "${_need_kb:-0}"
    prog_stage_total "${_need_kb:-0}"
    prog_phase "复制安装包"

    mkdir -p "$_TMPD/apks"
    _apkn=0
    _apkfail=0
    while read -r _pkg; do
        [ -n "$_pkg" ] || continue
        case " $APP_BLACKLIST " in *" $_pkg "*) continue ;; esac

        # 路径直接从上面刚建好的清单里取（格式 path|size;path|size;）。
        # 原来每个包都跑一次 `pm path`：750 个应用就是 750 次 binder 往返，
        # 冷启动时一分钟以上；而且只要那一次调用抽风返回空，这个包的 APK
        # 就被静默跳过（目录被 rmdir），备份里看起来「有指纹没文件」。
        _sig=$(awk -F"$TAB" -v p="$_pkg" '$1 == p { print $2; exit }' "$_man" 2>/dev/null)
        printf '%s' "$_sig" | tr ';' '\n' > "$STATE/.apkpaths.$$"

        # 清单里没有（旧快照 / 解析异常）才退回逐包查询
        if [ ! -s "$STATE/.apkpaths.$$" ]; then
            pm path "$_pkg" 2>/dev/null < /dev/null \
                | sed 's/^package://' | awk '{ print $0 "|0" }' > "$STATE/.apkpaths.$$"
        fi

        mkdir -p "$_TMPD/apks/$_pkg"
        _i=0
        while IFS= read -r _e; do
            [ -n "$_e" ] || continue
            _p=$(printf '%s' "$_e" | cut -d'|' -f1)   # 去掉 "|size:mtime"
            [ -f "$_p" ] || { log "!! 安装包已消失：$_pkg"; return 1; }
            _i=$((_i + 1))
            _apk_dst="$_TMPD/apks/$_pkg/$_i-$(basename "$_p")"
            if ! cp -f "$_p" "$_apk_dst" 2>/dev/null || \
                ! cmp -s "$_p" "$_apk_dst"; then
                log "!! 安装包复制或校验失败：$_pkg，中止备份，不记录成功指纹"
                return 1
            fi
        done < "$STATE/.apkpaths.$$"
        [ "$_i" -gt 0 ] || { log "!! 安装包缺失：$_pkg"; return 1; }
        _apkn=$((_apkn + 1))
        prog_item "$_pkg"
        prog_add_kb "$(arch_kb "$_TMPD/apks/$_pkg" 2>/dev/null)"
        _apk_source_kb=$(printf '%s' "$_sig" | awk 'BEGIN{RS=";"}{p=index($0,"|");if(p){v=substr($0,p+1);split(v,a,":");s+=a[1]}}END{printf "%.0f",s/1024}')
        prog_source_commit "$_apk_source_kb"

        if [ $((_apkn % 20)) = "0" ]; then
            _fk=$(free_kb "$VROOT")
            if [ "${_fk:-0}" -lt 102400 ]; then
                log "!! 复制安装包时硬盘写满（剩余 $(hsize_kb "$_fk")），中止备份"
                return 1
            fi
        fi
    done < "$_TMPD/.chg.apks"

    [ "$_apkfail" -gt 0 ] && log "   ! 有 $_apkfail 个安装包文件没复制成功（不影响已有备份）"
    return 0
}

# ------------------------------------------------------------------
# 主流程
# ------------------------------------------------------------------
cmd_backup() {
    FULL_REQ=0
    EXPECT_VID=""
    AUTO=0
    SKIP_APPS=0
    SKIP_FILES=0
    ONLY_APP=""
    PROG_TOTAL_EST=0   # 全量时的预计总量（KB），只用来画进度条
    IS_FULL=0
    SPLIT_TAR=0
    SCAN_WARN=0

    for _a in "$@"; do
        case "$_a" in
            --expect-vid=*) EXPECT_VID=${_a#*=} ;;
            --only-app=*) ONLY_APP=${_a#*=} ;;
            --full)       FULL_REQ=1 ;;
            --auto)       AUTO=1 ;;
            --files-only) SKIP_APPS=1 ;;
            --apps-only)  SKIP_FILES=1 ;;
        esac
    done

    if [ -n "$ONLY_APP" ]; then
        printf '%s\n' "$ONLY_APP" | LC_ALL=C grep -Eq '^[A-Za-z0-9_.]+$' || {
            log "!! 无效的 --only-app 包名"
            return 2
        }
        case " $APP_BLACKLIST " in
            *" $ONLY_APP "*) log "!! $ONLY_APP 已被安全策略排除"; return 2 ;;
        esac
        APP_MODE=all
        BACKUP_APP_DATA=1
        BACKUP_DE=1
        BACKUP_APKS=0
        SKIP_FILES=1
        log "直接读取应用数据：$ONLY_APP（不启动或操作目标应用）"
    fi

    # 全量 + 只备一半是自相矛盾的：这个「基线」天生缺半份数据，
    # 而后面所有增量都拿它当基底对比，等于那半份数据永久不会进备份。
    if [ "$FULL_REQ" = "1" ]; then
        if [ "$SKIP_APPS" = "1" ] || [ "$SKIP_FILES" = "1" ]; then
            log "!! --full 不能与 --files-only / --apps-only 同时使用"
            echo "全量必须是完整的，否则这条链从一开始就缺一半数据" >&2
            return 2
        fi
    fi

    clean_logs
    log "==================== 备份开始 ===================="

    if [ "$AUTO" = "1" ]; then
        _lvl=$(batt_level)
        if [ "${_lvl:-100}" -lt "$BATTERY_MIN" ]; then
            log "电量 ${_lvl}% 低于阈值，跳过自动备份"
            notify "备份已跳过" "电量 ${_lvl}%，低于 ${BATTERY_MIN}% 阈值"
            return 5
        fi
    fi

    if ! acquire_lock; then
        # 3 是「有别的任务在跑」，不是失败。监听进程靠这个码区分：
        # 还原过程可能持续十几分钟，如果把它当成失败来计数，
        # 连续 5 次之后自动备份就会自己停掉，用户还原完发现再也不自动备份了。
        log "已有备份任务在运行，退出"
        return 3
    fi
    # 只挂信号，不挂 EXIT：EXIT trap 会在 $(...) 子壳里被 mksh 触发，
    # 而子壳里的 $$ 是父进程 PID，等于把正在运行的备份锁删掉（详见 common.sh）。
    trap 'op15_on_signal' INT TERM HUP

    # Check the worker's own view before probing/writing the disk or estimating
    # and packing tens of GB. An adb-shell doctor is a different caller context.
    prog_init 0 "检查备份环境"
    prog_backup_plan 0 0 0 0
    if [ "$SKIP_APPS" != 1 ] && [ "$BACKUP_APP_DATA" = 1 ]; then
        log "-> 检查当前备份进程的应用数据访问范围"
        app_data_preflight
        _rc=$?
        if [ "$_rc" != 0 ]; then
            prog_finish error
            notify "备份未开始" "应用数据访问检查未通过，详情见日志"
            release_lock
            return "$_rc"
        fi
        log "   应用数据访问检查通过，开始检查硬盘"
    fi

    MNT=$(find_ssd_mount)
    _rc=$?
    if [ "$_rc" != "0" ] || [ -z "$MNT" ]; then
        case "$_rc" in
            3) _msg="插了多块硬盘，请在配置里指定 SSD_VID" ;;
            2) _msg="没找到 SSD_VID 指定的硬盘" ;;
            *) _msg="未检测到可写的移动硬盘，检查 OTG 开关与硬盘格式" ;;
        esac
        log "!! $_msg"
        notify "备份失败" "$_msg"
        prog_finish error
        release_lock
        return 1
    fi
    if [ -n "$EXPECT_VID" ] && [ "${MNT##*/}" != "$EXPECT_VID" ]; then
        log "!! 硬盘已变化：预期 $EXPECT_VID，当前 ${MNT##*/}，请刷新后重新确认"
        prog_finish error; release_lock; return 2
    fi
    MOUNT_IDENTITY=$(mount_identity "$MNT")
    if [ -z "$MOUNT_IDENTITY" ]; then
        log "!! 无法确认移动硬盘的挂载身份；为避免卷切换时写入不完整，本次备份中止"
        notify "备份未开始" "硬盘挂载仍在变化，请等系统识别稳定后重试"
        prog_finish error
        release_lock
        return 1
    fi
    log "移动硬盘挂载点: $MNT ($(fs_type_of "$MNT"), 卷ID ${MNT##*/})"

    # 可写性探测会在盘根留下 .op15w.* / .op15d.*，进程被 kill 时会残留。
    # 都是空文件/空目录，但用户的盘根不该长东西，开跑前顺手清掉。
    rm -f "$MNT"/.op15w.* "$MNT"/.op15d.* 2>/dev/null
    rm -rf "$MNT"/.op15d.* 2>/dev/null

    # 应用数据在首次解锁前不可读，此时备份会得到空结果，必须中止
    if [ "$SKIP_APPS" != "1" ] && [ "$BACKUP_APP_DATA" = "1" ]; then
        if ! ce_unlocked; then
            log "!! 手机尚未首次解锁，应用数据不可读，本次备份中止"
            notify "备份已中止" "请先解锁一次屏幕再备份（应用数据需要解锁后才能读取）"
            release_lock
            return 4
        fi
    fi

    WECHAT_EXTERNAL=0
    _wechat_found=""
    _wechat_policy=""
    if [ -z "$ONLY_APP" ]; then
        _wechat_found=$(find_wechat_backup "$MNT")
        _wechat_policy=$(wechat_policy "$MNT")
    fi
    if [ -n "$_wechat_found" ] && [ "$BACKUP_APP_DATA" = 1 ] && ! selection_data_skipped com.tencent.mm; then
        # ChatBackup is Tencent's transaction-consistent chat copy. It does not
        # replace OP15's ordinary file capture, and an old include/external
        # preference must not suppress WeChat CE/DE data.
        log "已识别微信官方 ChatBackup；仍会继续归档微信应用数据、媒体与设置（官方备份策略=${_wechat_policy:-ask}）"
    fi

    VROOT="$MNT/$BACKUP_NAME"
    SNAPDIR="$VROOT/snapshots"
    mkdir -p "$SNAPDIR" 2>/dev/null || {
        log "!! 无法在硬盘上创建目录"
        notify "备份失败" "硬盘不可写"
        release_lock
        return 1
    }
    write_volume_readme

    # 上一次被强杀（重启 / 断电 / 系统回收进程）时留下的临时快照目录。
    # 它以 . 开头，不会被当快照列出，但里面是已经写进去的真实数据，
    # 会一直悄悄占着硬盘 —— 一次大半截的全量就是几十上百 GB。
    # 此刻已经持有锁，不可能有别的备份在写，清掉是安全的。
    _stale=0
    for _sd in "$SNAPDIR"/.tmp-*; do
        [ -e "$_sd" ] || continue
        _stale=$((_stale + 1))
    done
    if [ "$_stale" -gt 0 ]; then
        log "   清理上次中断残留的临时目录 ${_stale} 个"
        rm -rf "$SNAPDIR"/.tmp-* 2>/dev/null
    fi

    _fst=$(fs_type_of "$MNT")
    case "$_fst" in
        vfat|msdos) SPLIT_TAR=1; log "注意: FAT32 分区，启用分卷打包" ;;
    esac
    # 只给离线测试用：强制走分卷分支，验证分卷打包/还原没问题
    if [ "${OP15_FORCE_SPLIT:-0}" = "1" ]; then
        SPLIT_TAR=1
        log "注意: 强制分卷打包（测试开关）"
    fi

    # ---- 决定全量 / 增量 ----
    LATEST=$(latest_snapshot "$SNAPDIR")
    _incr_cnt=0
    if [ -z "$LATEST" ]; then
        IS_FULL=1
    elif [ ! -f "$SNAPDIR/$LATEST/meta.conf" ]; then
        log "上一条快照不完整，转为全量"
        IS_FULL=1
    elif [ "$FULL_REQ" = "1" ]; then
        IS_FULL=1
    else
        _incr_cnt=$(meta_get "$SNAPDIR/$LATEST/meta.conf" incr_since_full)
        case "$_incr_cnt" in ''|*[!0-9]*) _incr_cnt=0 ;; esac
        _fe="${FULL_EVERY:-6}"
        case "$_fe" in ''|*[!0-9]*) _fe=6 ;; esac
        if [ "$_incr_cnt" -ge "$_fe" ]; then
            log "已连续 $_incr_cnt 次增量，本次打全量基线"
            IS_FULL=1
        fi
    fi

    # ---- 部分备份绝不能成为「全量基线」----
    # --files-only / --apps-only 只备一半数据。如果这次恰好命中全量轮转
    # （FULL_EVERY 到期 / 上一条快照残缺），就会留下一条「缺一半数据」的基线：
    #   1. 后面所有增量都拿它对比，缺的那半因为「基线里没有」反而会被当成新增，
    #      但还原时这条链根本没有那一半的归档 —— 数据直接还原不回来；
    #   2. 更隐蔽的是清单缺失，下次对比会把 68GB 用户文件整体当成新增重打一遍。
    # 处理办法：没有可用基线就直接拒绝；只是轮转到期的，本次继续增量。
    if [ "$IS_FULL" = "1" ] && { [ "$SKIP_FILES" = "1" ] || [ "$SKIP_APPS" = "1" ]; }; then
        if [ -z "$LATEST" ] || [ ! -f "$SNAPDIR/$LATEST/meta.conf" ]; then
            if [ -n "$ONLY_APP" ]; then
                log "   建立只包含 $ONLY_APP 数据的首个直读快照"
            else
                log "!! 还没有可用的基线快照，首次备份必须是完整的"
                echo "首次备份不能用 --files-only / --apps-only，请先跑一次完整备份" >&2
                notify "备份未开始" "首次备份必须完整，不能只备一半"
                release_lock
                return 2
            fi
        else
            log "   本次是部分备份，跳过全量轮转，继续增量（基线 ${LATEST}）"
            IS_FULL=0
            _incr_cnt=$(meta_get "$SNAPDIR/$LATEST/meta.conf" incr_since_full)
            case "$_incr_cnt" in ''|*[!0-9]*) _incr_cnt=0 ;; esac
        fi
    fi

    # A restricted selection must retain the old chain, even on explicit full.
    if [ "$IS_FULL" = 1 ] && [ -n "$LATEST" ] && [ -f "$SNAPDIR/$LATEST/meta.conf" ]; then
        if selection_requires_chain "$SNAPDIR/$LATEST"; then
            IS_FULL=0
            _incr_cnt=$(meta_get "$SNAPDIR/$LATEST/meta.conf" incr_since_full)
            case "$_incr_cnt" in ''|*[!0-9]*) _incr_cnt=0 ;; esac
            log "本次范围有限，保留原链并继续增量，不以部分范围替换旧基线"
        fi
    fi

    # ---- 全量前的空间预检：这块盘往往还装着别的数据 ----
    if [ "$IS_FULL" = "1" ]; then
        log "-> 估算全量体积（只统计本次要备份的范围）"
        _d1=0
        if [ "$BACKUP_SCOPE" = "list" ]; then
            for _d in $INCLUDE_DIRS; do
                _x=$(du -sk "$SDCARD_ROOT/$_d" 2>/dev/null | awk 'END{print $1+0}')
                _d1=$((_d1 + ${_x:-0}))
            done
        else
            _d1=$(du -sk "$SDCARD_ROOT" 2>/dev/null | awk 'END{print $1+0}')
            # 打包时 EXCLUDE_DIRS 会被剪掉（Android/data、.thumbnails、LOST.DIR……），
            # 估算不过滤就是虚高几十 G，进度条到不了 100%、空间预检也偏保守过头。
            for _d in $EXCLUDE_DIRS; do
                _x=$(du -sk "$SDCARD_ROOT/$_d" 2>/dev/null | awk 'END{print $1+0}')
                _d1=$((_d1 - ${_x:-0}))
            done
            if wechat_external_selected; then
                # Older deployed configs do not yet list the WeChat media root.
                # Android/data is already covered by its parent exclusion.
                for _d in $WECHAT_EXTERNAL_DIRS; do
                    case "$_d" in Android/data/*) continue ;; esac
                    case " $EXCLUDE_DIRS " in *" $_d "*) continue ;; esac
                    _x=$(du -sk "$SDCARD_ROOT/$_d" 2>/dev/null | awk 'END{print $1+0}')
                    _d1=$((_d1 - ${_x:-0}))
                done
            fi
            [ "$_d1" -gt 0 ] || _d1=0
        fi
        [ "$BACKUP_FILES" = 1 ] && [ "$SKIP_FILES" != 1 ] || _d1=0
        _d2=0
        _d3=0
        if [ "$BACKUP_APP_DATA" = "1" ] && [ "$SKIP_APPS" != "1" ]; then
            _d2=$(estimate_app_kb "$APPDATA_DIR")
            if [ "$BACKUP_DE" = "1" ]; then
                _d3=$(estimate_app_kb "$USERDE_DIR")
            fi
        fi
        # 已安装应用的 APK 也要复制一份（换机后能自动补装），
        # 这块在原估算里被漏掉了：真机上 /data/app 有 42GB，
        # 预检说「够」、实际在 APK 阶段写满，是最坑的一种情况。
        _d4=0
        if [ "$BACKUP_APKS" = "1" ] && [ "$SKIP_APPS" != "1" ]; then
            # du /data/app 的大头是 odex/vdex 编译产物和 lib，真正复制的只有 .apk 本体
            # （build_apk_sig 按 pm 给的 base.apk 路径复制）。整目录 du 会虚高一倍不止。
            find /data/app -type f -name '*.apk' -print0 2>/dev/null > "$STATE/.mf.apks.$$"
            if [ -s "$STATE/.mf.apks.$$" ]; then
                _d4=$(xargs -0 stat -c %s < "$STATE/.mf.apks.$$" 2>/dev/null \
                    | awk '{s+=$1+0} END{printf "%d", int(s/1024)}')
            fi
        fi
        _d5=0
        if wechat_external_selected; then
            for _wx_est in $WECHAT_EXTERNAL_DIRS; do
                [ -d "$SDCARD_ROOT/$_wx_est" ] || continue
                _x=$(du -sk "$SDCARD_ROOT/$_wx_est" 2>/dev/null | awk 'END{print $1+0}')
                _d5=$((_d5 + ${_x:-0}))
            done
            prog_total_add "$_d5"
        fi
        # 备份自身的清单/中间文件也占盘。原来固定加 500MB：6MB 的小备份被算成
        # 「需要 507.7MB」，300MB 的测试盘/小 U 盘上永远报空间不足。
        # 改成浮动余量：下限 50MB（够放清单），按数据量 15% 递增，500MB 封顶。
        _pad=$(awk -v d="$(( _d1 + _d2 + _d3 + _d4 + _d5 ))" \
            'BEGIN{ p = int(d * 0.15); if (p < 51200) p = 51200; if (p > 512000) p = 512000; print p }')
        _need=$(( (_d1 + _d2 + _d3 + _d4 + _d5) / 10 * 11 + _pad ))
        PROG_TOTAL_EST=$(( _d1 + _d2 + _d3 + _d4 + _d5 ))
        # 第一次插盘时 <挂载点>/OP15Backup 还不存在，df 对这个路径直接失败，
        # 返回 0 —— 于是「盘里明明有 400G，却说空间不足」。所以先问备份目录，
        # 读不到再退一步问挂载点。
        _free=$(free_kb_disk "$MNT" "$VROOT")
        log "   预计需要 $(hsize_kb $_need)，硬盘可用 $(hsize_kb $_free)"

        if [ "${_free:-0}" -le 0 ]; then
            # df 一个数字都没给（盘刚挂上还在 fsck、SELinux 拦了 statfs、
            # 卷是只读挂载……）。这种情况**绝不能当成「0 可用」直接中止**：
            # 用户在真机上遇到的就是这个 —— 盘里有 430G，日志写「可用 0KB」，
            # 备份一步都没走就被拒了，而且报的原因还是「空间不足」，完全误导。
            # 真正的空间不足有确切的数字（几百 KB 级），不会是 0。
            log "   ! 读不到硬盘剩余空间（df 没有返回数字），跳过空间预检直接开始写"
            log "     真的写满时会在写盘阶段报错并中止，不会留下残缺快照"
            # 把 df 的原话留下：下次再出这种事，截图就能直接看出是只读挂载、
            # 权限问题，还是那个挂载点其实是个空壳目录（盘已拔、目录还在）。
            _dfraw=$(df -k "$MNT" 2>&1 | tail -1)
            log "     df ${MNT} → ${_dfraw}"
        elif [ "$_need" -gt "$_free" ]; then
            log "!! 空间仍然不足：需要 $(hsize_kb $_need)，可用 $(hsize_kb $_free)"
            log "   新快照尚未成功，保留全部旧链；请调整备份范围或腾出空间后重试"
            notify "备份中止" "硬盘空间不足，旧备份链已保留"
            prog_finish error
            release_lock
            return 1
        fi
    fi

    # ---- 工作目录 ----
    SNAP_ID="$(ts_id)-$([ "$IS_FULL" = "1" ] && echo full || echo incr)"
    while [ -e "$SNAPDIR/$SNAP_ID" ]; do
        sleep 1
        SNAP_ID="$(ts_id)-$([ "$IS_FULL" = "1" ] && echo full || echo incr)"
    done
    # 带 PID：万一锁失效出现并行备份（真发生过），两个进程各有临时目录，
    # 后完成的那个 mv 会失败报错，而不是互相写坏对方的半成品。
    _TMPD="$SNAPDIR/.tmp-$SNAP_ID-$$"
    rm -rf "$_TMPD"
    mkdir -p "$_TMPD/manifest" "$_TMPD/deleted"

    if [ "$IS_FULL" = "1" ]; then
        _BASEDIR=""
        _new_incr=0
        log "类型: 全量"
    else
        _BASEDIR="$SNAPDIR/$LATEST"
        _new_incr=$((_incr_cnt + 1))
        log "类型: 增量  基线 ${LATEST}"

        # 只备一半（--files-only / --apps-only）时，要把另一半的清单从基线继承下来。
        # 否则这个快照会缺一份清单，下一次增量找不到基准，只好把 68GB 用户文件
        # 整个当成「新增」重打一遍 —— 明明什么都没改，却要写一晚上。
        if { [ "$SKIP_FILES" = "1" ] || [ "$BACKUP_FILES" != 1 ]; } && [ -f "$_BASEDIR/manifest/sdcard.tsv" ]; then
            cp -f "$_BASEDIR/manifest/sdcard.tsv" "$_TMPD/manifest/sdcard.tsv" 2>/dev/null
            log "   本次不备用户文件，清单沿用基线"
        fi
        for _mn in $(data_manifest_categories "$_BASEDIR") apks; do
            _inherit=0
            [ "$SKIP_APPS" = 1 ] && _inherit=1
            category_is_appdata "$_mn" && [ "$BACKUP_APP_DATA" != 1 ] && _inherit=1
            if category_is_userde "$_mn" && { [ "$BACKUP_DE" != 1 ] || [ "$BACKUP_APP_DATA" != 1 ]; }; then _inherit=1; fi
            category_is_wechat_external "$_mn" && ! wechat_external_selected && _inherit=1
            case "$_mn" in
                appdata_u[0-9]*|userde_u[0-9]*)
                    [ -d "$(category_source "$_mn")/com.tencent.mm" ] || _inherit=1
                    ;;
                wechat_external_u[0-9]*)
                    wechat_external_any_root "$(category_source "$_mn")" || _inherit=1
                    ;;
            esac
            [ "$_mn" = apks ] && [ "$BACKUP_APKS" != 1 ] && _inherit=1
            if [ "$_inherit" = 1 ] && [ -f "$_BASEDIR/manifest/$_mn.tsv" ]; then
                cp -f "$_BASEDIR/manifest/$_mn.tsv" "$_TMPD/manifest/$_mn.tsv" || {
                    rm -rf "$_TMPD"; release_lock; return 1;
                }
            fi
        done
        # Only skipped scopes carry their old warnings. A successful CE retry
        # must clear its warning even when DE is disabled by configuration.
        if [ "$(meta_get "$_BASEDIR/meta.conf" scan_warn)" = 1 ] && \
            { [ "$SKIP_APPS" = 1 ] || [ "$BACKUP_APP_DATA" != 1 ]; }; then
            # Preserve even an unattributed legacy/corrupt-report warning when
            # no application data is rescanned at all.
            SCAN_WARN=1
        fi
        for _scan in $(data_manifest_categories "$_BASEDIR"); do
            _scope_skipped=0
            { [ "$SKIP_APPS" = 1 ] || [ "$BACKUP_APP_DATA" != 1 ]; } && _scope_skipped=1
            category_is_userde "$_scan" && [ "$BACKUP_DE" != 1 ] && _scope_skipped=1
            category_is_wechat_external "$_scan" && ! wechat_external_selected && _scope_skipped=1
            case "$_scan" in
                appdata_u[0-9]*|userde_u[0-9]*)
                    [ -d "$(category_source "$_scan")/com.tencent.mm" ] || _scope_skipped=1
                    ;;
                wechat_external_u[0-9]*)
                    wechat_external_any_root "$(category_source "$_scan")" || _scope_skipped=1
                    ;;
            esac
            if [ -f "$_BASEDIR/scan-report-$_scan.tsv" ]; then
                if [ "$_scope_skipped" = 1 ]; then
                    awk -F"$TAB" -v OFS="$TAB" -v previous="$LATEST" '
                        {if($5=="") $5=previous;
                         if($3=="backed_up") $3="retained";
                         else if($3=="pack_failed" || $3=="partial" || $3=="unreadable" || $3=="retained_failed") $3="retained_failed";
                         print}
                    ' "$_BASEDIR/scan-report-$_scan.tsv" > "$_TMPD/scan-report-$_scan.tsv" || { rm -rf "$_TMPD"; release_lock; return 1; }
                    if awk -F"$TAB" '$3=="retained_failed" {bad=1} END{exit !bad}' "$_TMPD/scan-report-$_scan.tsv"; then SCAN_WARN=1; fi
                else
                    # A live category will overwrite this placeholder with a fresh
                    # report. Keeping it meanwhile makes source disappearance fail
                    # closed instead of silently dropping the historical status.
                    cp -f "$_BASEDIR/scan-report-$_scan.tsv" "$_TMPD/scan-report-$_scan.tsv" || {
                        rm -rf "$_TMPD"; release_lock; return 1;
                    }
                fi
            elif { ! category_is_userde "$_scan" || [ "$(meta_get "$_BASEDIR/meta.conf" backup_de)" != 0 ]; } && \
                [ "$(meta_get "$_BASEDIR/meta.conf" scan_warn)" = 1 ] && \
                [ "$(meta_get "$_BASEDIR/meta.conf" "${_scan}_scan_failed")" != 0 ]; then
                SCAN_WARN=1
            fi
        done
    fi
    notify "备份中" "正在备份到移动硬盘，请勿拔出"

    # 进度：全量用上面 du 出来的预估总量，增量由各阶段边算边加。
    # 采样进程盯着当前正在写的 tar 长大，所以哪怕一个 60GB 的包要打两小时，
    # 面板上的进度条和速度也是每秒在动的。
    # 临时快照目录也交给采样器：万一「正在写的那个 tar」的路径没对上
    # （分卷、改名、权限），靠这个目录的总增长也能算出进度，不至于一直停在 0。
    _prog_put "$STATE/.prog.dir" "$_TMPD"
    prog_init "$PROG_TOTAL_EST" "准备"
    _bp_a=0; _bp_d=0; _bp_f=0; _bp_p=0; _bp_x=0
    if [ "$SKIP_APPS" != 1 ]; then
        if [ "$BACKUP_APP_DATA" = 1 ]; then
            _bp_a=1; [ "$BACKUP_DE" != 1 ] || _bp_d=1
        fi
        [ "$BACKUP_APKS" != 1 ] || _bp_p=1
    fi
    if [ "$SKIP_FILES" != 1 ] && [ "$BACKUP_FILES" = 1 ]; then _bp_f=1; fi
    wechat_external_selected && _bp_x=1
    prog_backup_plan "$_bp_a" "$_bp_d" "$_bp_f" "$_bp_p"
    prog_start

    _t0=$(date +%s)
    _ok=1
    # Enumerate every selected category before writing any payload. Reuse these
    # manifests below; per-package freshness checks remain in do_appdata.
    BACKUP_PREPARE_ONLY=1
    BACKUP_PREPARED=0
    if [ "$_bp_a" = 1 ]; then do_appdata "$APPDATA_DIR" appdata || _ok=0; fi
    if [ "$_ok" = 1 ] && [ "$_bp_d" = 1 ]; then do_appdata "$USERDE_DIR" userde || _ok=0; fi
    if [ "$_ok" = 1 ] && [ "$_bp_a" = 1 ]; then
        for _cat in $(app_data_categories); do
            case "$_cat" in appdata|userde) continue ;; esac
            if category_is_userde "$_cat" && [ "$_bp_d" != 1 ]; then continue; fi
            APP_USER_ID=$(category_user "$_cat")
            do_appdata "$(category_source "$_cat")" "$_cat" || { _ok=0; break; }
        done
    fi
    if [ "$_ok" = 1 ] && [ "$_bp_x" = 1 ]; then
        for _cat in $(wechat_external_categories); do
            do_wechat_external "$_cat" "$(category_source "$_cat")" || { _ok=0; break; }
        done
    fi
    if [ "$_ok" = 1 ] && [ "$_bp_f" = 1 ]; then do_sdcard || _ok=0; fi
    if [ "$_ok" = 1 ] && [ "$_bp_f" = 1 ]; then
        log_sdcard_change_summary "$_TMPD/.chg.sdcard" "$_TMPD/manifest/sdcard.tsv"
    fi
    if [ "$_ok" = 1 ] && [ "$_bp_p" = 1 ]; then do_apks || _ok=0; fi
    if [ "$_ok" = 1 ]; then
        backup_plan_summary "$_TMPD" > "$_TMPD/.plan-summary" || _ok=0
        _plan_kb=$(awk -F= '$1=="pending_kb"{print $2}' "$_TMPD/.plan-summary")
        check_space "${_plan_kb:-0}" || _ok=0
        if ! mount_identity_matches "$MNT" "$MOUNT_IDENTITY"; then
            log "!! 扫描期间移动硬盘挂载身份发生变化；未开始写入，请等系统识别稳定后重试"
            notify "备份已中止" "硬盘在扫描期间被系统重新挂载，本次没有写入残缺快照"
            _ok=0
        fi
        rm -f "$_TMPD"/manifest/*.selected-scope "$_TMPD/.plan-rows"
        cp -f "$_TMPD/.plan-summary" "$STATE/.prog.summary" || _ok=0
        _prog_put "$STATE/.prog.bytes-plan" "${_plan_kb:-0}"
        _prog_put "$STATE/.prog.total" "${_plan_kb:-0}"
    fi
    BACKUP_PREPARE_ONLY=0
    BACKUP_PREPARED=1

    # Application enumeration is the most fragile/expensive scan on a live
    # phone. Finish it before writing tens of GB of user files, so a scan error
    # cannot repeatedly waste the entire user-file archive on automatic retry.
    if [ "$_ok" = "1" ] && [ "$BACKUP_APP_DATA" = "1" ] && [ "$SKIP_APPS" != "1" ]; then
        prog_backup_stage appdata
        do_appdata "$APPDATA_DIR" "appdata" || _ok=0
    fi
    if [ "$_ok" = "1" ] && [ "$BACKUP_APP_DATA" = "1" ] && [ "$BACKUP_DE" = "1" ] && [ "$SKIP_APPS" != "1" ]; then
        prog_backup_stage userde
        do_appdata "$USERDE_DIR" "userde" || _ok=0
    fi
    if [ "$_ok" = "1" ] && [ "$BACKUP_APP_DATA" = "1" ] && [ "$SKIP_APPS" != "1" ]; then
        for _cat in $(app_data_categories); do
            case "$_cat" in appdata|userde) continue ;; esac
            if category_is_userde "$_cat" && [ "$BACKUP_DE" != 1 ]; then continue; fi
            prog_backup_stage "$_cat"
            APP_USER_ID=$(category_user "$_cat")
            do_appdata "$(category_source "$_cat")" "$_cat" || { _ok=0; break; }
        done
    fi
    if [ "$_ok" = "1" ] && [ "$_bp_x" = "1" ]; then
        for _cat in $(wechat_external_categories); do
            prog_backup_stage "$_cat"
            do_wechat_external "$_cat" "$(category_source "$_cat")" || { _ok=0; break; }
        done
    fi
    if [ "$_ok" = "1" ] && [ "$SKIP_FILES" != "1" ] && [ "$BACKUP_FILES" = 1 ]; then
        prog_backup_stage sdcard
        do_sdcard || _ok=0
    fi
    if [ "$_ok" = "1" ] && [ "$BACKUP_APKS" = "1" ] && [ "$SKIP_APPS" != "1" ]; then
        prog_backup_stage apks
        do_apks || _ok=0
    fi

    if [ "$_ok" = "1" ] && ! mount_identity_matches "$MNT" "$MOUNT_IDENTITY"; then
        log "!! 写入期间移动硬盘挂载身份发生变化；拒绝发布混合卷快照"
        notify "备份已中止" "硬盘在写入期间被系统重新挂载，请重新连接并重试"
        _ok=0
    fi

    if [ "$_ok" != "1" ]; then
        log "!! 备份中止，清理临时快照"
        prog_finish error
        rm -rf "$_TMPD"
        notify "备份失败" "详情见 $LOGF"
        release_lock
        return 1
    fi

    prog_backup_stage final
    prog_scan 0
    prog_phase "整理备份记录"

    # Compare logical contents even when storage maintenance creates a new base.
    _change_base=""
    [ -z "$LATEST" ] || _change_base="$SNAPDIR/$LATEST"
    if ! write_snapshot_changes "$_change_base" "$_TMPD" "$_TMPD/changes.tsv"; then
        log "!! 无法记录本次变化，不发布本次快照"
        prog_finish error
        rm -rf "$_TMPD"
        release_lock
        return 1
    fi
    _t1=$(date +%s)
    TOTAL_KB=$(du -sk "$_TMPD" 2>/dev/null | awk '{print $1+0}')
    TOTAL_KB=${TOTAL_KB:-0}
    {
        echo "id=$SNAP_ID"
        echo "type=$([ "$IS_FULL" = "1" ] && echo full || echo incr)"
        echo "base=$([ "$IS_FULL" = "1" ] && echo '-' || echo "$LATEST")"
        echo "time=$(date '+%Y-%m-%d %H:%M:%S')"
        echo "duration=$((_t1 - _t0))"
        echo "incr_since_full=$_new_incr"
        echo "device=$(getprop ro.product.device)"
        echo "model=$(getprop ro.product.model)"
        echo "fingerprint=$(getprop ro.build.fingerprint)"
        echo "android=$(getprop ro.build.version.release)"
        echo "rom=$(getprop ro.build.display.id)"
        echo "module=$MODVER"
        echo "mount=$MNT"
        echo "vid=${MNT##*/}"
        echo "backup_scope=$BACKUP_SCOPE"
        echo "backup_app_data=$BACKUP_APP_DATA"
        echo "backup_de=$BACKUP_DE"
        echo "backup_apks=$BACKUP_APKS"
        echo "app_transient_paths=$APP_TRANSIENT_PATHS"
        echo "only_app=$ONLY_APP"
        echo "backup_files=$(if [ "$SKIP_FILES" = 1 ] || [ "$BACKUP_FILES" != 1 ]; then echo 0; else echo 1; fi)"
        echo "wechat_external=$WECHAT_EXTERNAL"
        echo "external_wechat_path=$_wechat_found"
        echo "backup_apps=$(if [ "$SKIP_APPS" = 1 ] || [ "$BACKUP_APP_DATA" != 1 ]; then echo 0; else echo 1; fi)"
        echo "partial_backup=$(if selection_is_partial || [ "$SKIP_FILES" = 1 ] || [ "$SKIP_APPS" = 1 ] || [ "$BACKUP_APP_DATA" != 1 ] || [ "$BACKUP_DE" != 1 ] || [ "$BACKUP_APKS" != 1 ]; then echo 1; else echo 0; fi)"
        for _mcat in $(data_manifest_categories "$_TMPD"); do
            echo "${_mcat}_scan_report=$([ -s "$_TMPD/scan-report-$_mcat.tsv" ] && echo 1 || echo 0)"
        done
        echo "bytes=$(kb_to_bytes "$TOTAL_KB")"
        # 覆盖范围 = 清单里文件体积之和，和详情页「还原后数据量」同口径。
        # 以前存的是备份前的 du 估算 —— 那个把 Android/data、应用缓存、odex 编译
        # 产物都算了进去，而打包时这些统统排除。结果「需要备份 118.5GB / 已备份
        # 77.4GB」看着像丢了 41GB，其实丢的是估算里的水分，数据一个没少。
        _cvk=$({
            # data_manifest_categories() only covers application/external-media
            # manifests. User files live in sdcard.tsv and must be included here
            # as well, otherwise a files-only snapshot is published with
            # covered=0 even though its archive contains valid data.
            for _mcat in sdcard $(data_manifest_categories "$_TMPD"); do
                cat "$_TMPD/manifest/$_mcat.tsv" 2>/dev/null
            done
            # apks.tsv 是 包名<TAB>路径|size:mtime;…，体积藏在竖线后面
            awk -F"$TAB" '{ n = split($2, p, ";"); for (i = 1; i <= n; i++) {
                q = index(p[i], "|"); if (!q) continue
                r = substr(p[i], q + 1); c = index(r, ":")
                v = (c > 1) ? substr(r, 1, c - 1) : r; s += v + 0 } }
                END { if (s < 0) s = 0; printf "%.0f\n", s }' \
                "$_TMPD/manifest/apks.tsv" 2>/dev/null
        } | awk '{ s += $1 + 0 } END { if (s < 0) s = 0; printf "%.0f", s }')
        echo "covered=${_cvk:-0}"
        # 应用数据扫描异常标记（上面的自检置 1）——详情页据此显示醒目告警
        echo "scan_warn=${SCAN_WARN:-0}"
        echo "changes_format=1"
        awk -F"$TAB" '{n[$2]++} END {
            printf "changes_added=%d\nchanges_updated=%d\nchanges_deleted=%d\n",n["added"],n["updated"],n["deleted"]
        }' "$_TMPD/changes.tsv"
        for _scan in $(app_data_categories); do
            echo "${_scan}_scan_backed=$(scan_report_count "$_scan" backed_up)"
            echo "${_scan}_scan_empty=$(scan_report_count "$_scan" no_files)"
            echo "${_scan}_scan_missing=$(scan_report_count "$_scan" no_data_dir)"
            _failed_count=0
            if [ -f "$_TMPD/scan-report-$_scan.tsv" ]; then
                _failed_count=$(awk -F"$TAB" -v k="$_scan" '$1==k && ($3=="pack_failed" || $3=="partial" || $3=="unreadable" || $3=="retained_failed") {n++} END {print n+0}' "$_TMPD/scan-report-$_scan.tsv")
            fi
            echo "${_scan}_scan_failed=$_failed_count"
        done
        _wex_failed=0
        for _ecat in $(wechat_external_categories); do
            [ -f "$_TMPD/scan-report-$_ecat.tsv" ] || continue
            _one=$(awk -F"$TAB" '$3=="partial" || $3=="pack_failed" || $3=="unreadable" || $3=="retained_failed" {n++} END {print n+0}' \
                "$_TMPD/scan-report-$_ecat.tsv")
            _wex_failed=$((_wex_failed + ${_one:-0}))
        done
        echo "wechat_external_scan_failed=$_wex_failed"
    } > "$_TMPD/meta.conf"

    # 清掉本次运行的临时清单
    rm -f "$_TMPD"/.chg.* "$_TMPD"/.del.* "$_TMPD"/.pkg.* "$_TMPD"/.dpkg.* "$_TMPD"/.one 2>/dev/null

    [ ! -f "$BASE/selection.tsv" ] || cp "$BASE/selection.tsv" "$_TMPD/backup-selection.tsv" || { rm -rf "$_TMPD"; release_lock; return 1; }
    sync
    mv "$_TMPD" "$SNAPDIR/$SNAP_ID" || {
        log "!! 快照落盘失败"
        notify "备份失败" "写入快照失败"
        prog_finish error
        # 不能把半成品留在 snapshots 里：虽然它以点开头不会被列出来，
        # 但它会一直占着硬盘空间，而且下一个人看到会以为是残留的垃圾。
        rm -rf "$_TMPD" 2>/dev/null
        release_lock
        return 1
    }
    auto_health_snapshot "$SNAPDIR" "$SNAP_ID" || log "   ! 快照已发布，但自动发布检查未通过；请在已备份页执行深度检查"

    # 记下这块盘的最新状态：换盘之后，界面上仍然能看到「哪块盘上有几个快照」。
    # 卷标同时缓存起来，info 就不用每次去碰块设备。
    _lb=$(disk_label "$MNT")
    printf '%s' "$_lb" > "$STATE/.label-${MNT##*/}" 2>/dev/null
    _vc=$(list_snapshots "$SNAPDIR" 2>/dev/null | grep -c .)
    registry_put "${MNT##*/}" "$_lb" "$SNAP_ID" "$(date '+%Y-%m-%d %H:%M:%S')" "$TOTAL_KB" "$_vc"

    log "完成: $SNAP_ID  用时 $(( _t1 - _t0 ))s  新增数据 $(hsize_kb $TOTAL_KB)"
    log "硬盘: ${_lb} (${MNT##*/})  该盘共 $_vc 个快照"

    if [ "$SCAN_WARN" = "0" ]; then
        prune_snapshots "$SNAPDIR"
    else
        log "!! 本次有应用未能打包，保留旧快照链，请重新备份"
        notify "备份完成（有遗漏）" "部分应用数据未能打包，旧快照链已保留，请重新备份"
    fi
    _prog_put "$STATE/.prog.committed" 1
    if [ "${OP15_CHAIN_PROGRESS:-0}" = "1" ]; then
        # A user-visible backup may continue into private-vault exports. Do not
        # publish 100% between those stages; reserve the tail for the video task.
        prog_phase "普通备份已提交，继续处理已选内容"
        prog_checkpoint "$SCAN_WARN"
    elif [ "$SCAN_WARN" = 0 ]; then
        prog_finish done
        notify "备份完成" "$SNAP_ID
新增 $(hsize_kb $TOTAL_KB)，用时 $(( _t1 - _t0 )) 秒"
    else
        prog_finish warning
    fi

    release_lock
    log "==================== 备份结束 ===================="
    [ "$SCAN_WARN" = 0 ] || return 6
    return 0
}

# A visible "backup" action covers every source shown in the selected range.
# Run the ordinary snapshot first, then export the selected private-vault videos
# under the same background task. The caller keeps the main lock for the whole
# chain, so the App sees one task and automatic backup follows the same policy.
backup_chain_publish_warning() {
    _bcw_message="${1:-普通备份已完成，但部分后续内容未完成}"
    prog_chain_finish warning "$_bcw_message" "backup:warning"
}

cmd_backup_all() {
    _ba_vid=""
    _ba_scope_only=0
    for _ba_arg in "$@"; do
        case "$_ba_arg" in
            --expect-vid=*) _ba_vid=${_ba_arg#*=} ;;
            --only-app=*|--files-only|--apps-only) _ba_scope_only=1 ;;
        esac
    done

    OP15_CHAIN_KEEP_LOCK=1
    if [ "$_ba_scope_only" = 1 ]; then
        OP15_CHAIN_PROGRESS=0
        OP15_BACKUP_PROGRESS_END=99
    else
        OP15_CHAIN_PROGRESS=1
        # Fixed stage boundaries keep the single bar monotonic even when the
        # vault contains far more bytes than the ordinary snapshot.
        OP15_BACKUP_PROGRESS_END=90
    fi
    cmd_backup "$@"
    _ba_backup_rc=$?
    case "$_ba_backup_rc" in
        0|6) ;;
        *)
            OP15_CHAIN_KEEP_LOCK=0
            OP15_CHAIN_PROGRESS=0
            release_lock
            return "$_ba_backup_rc"
            ;;
    esac

    if [ "$_ba_scope_only" = 1 ]; then
        log "专用范围命令已完成，本次不追加私密保险箱视频原件"
        OP15_CHAIN_KEEP_LOCK=0
        release_lock
        return "$_ba_backup_rc"
    fi

    if ! vault_enabled; then
        log "私密保险箱视频原件未勾选，本次只保存普通备份范围"
        if [ "$_ba_backup_rc" = 6 ]; then
            prog_chain_finish warning "普通备份已提交，部分应用数据有遗漏" "backup:warning"
            notify "备份完成（有遗漏）" "普通快照已提交，部分应用数据未能打包，请查看日志"
        else
            prog_chain_finish done "所选普通备份内容已全部完成" "vault:done"
            notify "备份完成" "所选普通备份内容已全部处理"
        fi
        OP15_CHAIN_KEEP_LOCK=0
        release_lock
        return "$_ba_backup_rc"
    fi
    vault_source_available
    _ba_source_rc=$?
    case "$_ba_source_rc" in
        0) ;;
        1)
            log "当前设备没有可读取的私密保险箱视频记录，跳过独立视频导出"
            if [ "$_ba_backup_rc" = 6 ]; then
                prog_chain_finish warning "普通备份已提交，部分应用数据有遗漏" "backup:warning"
                notify "备份完成（有遗漏）" "普通快照已提交，部分应用数据未能打包，请查看日志"
            else
                prog_chain_finish done "所选内容已全部完成，未发现保险箱视频" "vault:done"
                notify "备份完成" "所选内容已全部处理，当前设备没有可导出的保险箱视频"
            fi
            OP15_CHAIN_KEEP_LOCK=0
            release_lock
            return "$_ba_backup_rc"
            ;;
        *)
            log "!! 存在保险箱视频记录，但视频读取密钥或导出组件不可用"
            if [ "$_ba_backup_rc" = 6 ]; then
                backup_chain_publish_warning "普通备份有遗漏，保险箱视频读取组件也不可用"
            else
                backup_chain_publish_warning "普通备份已提交，保险箱视频读取组件不可用"
            fi
            OP15_CHAIN_KEEP_LOCK=0
            release_lock
            return 6
            ;;
    esac

    log "-> 继续处理本次已勾选的私密保险箱视频原件"
    OP15_CHAIN_KEEP_LOCK=0
    OP15_LOCK_HELD=$$
    if [ -n "$_ba_vid" ]; then
        cmd_vault_export "--expect-vid=$_ba_vid"
    else
        cmd_vault_export
    fi
    _ba_vault_rc=$?

    case "$_ba_vault_rc" in
        0)
            if [ "$_ba_backup_rc" = 6 ]; then
                # The vault export replaced the ordinary warning frame. Publish
                # one combined terminal frame so the App does not attribute the
                # application-data omission to the successfully exported videos.
                backup_chain_publish_warning "普通备份有遗漏；保险箱视频已导出"
                notify "备份完成（有遗漏）" "保险箱视频已导出，部分应用数据未能打包，请查看日志"
                return 6
            fi
            prog_chain_finish done "所选内容与保险箱视频原件已全部完成" "vault:done"
            notify "备份完成" "普通快照与保险箱视频原件已全部处理"
            return 0
            ;;
        6)
            log "!! 快照已提交，但保险箱视频原件仍有部分内容待重试"
            backup_chain_publish_warning "普通快照已提交，部分保险箱视频需要重试"
            notify "备份完成（有遗漏）" "普通快照已提交，部分保险箱视频仍待重试"
            return 6
            ;;
        130|143)
            log "!! 保险箱视频导出已取消；此前提交的普通快照继续保留"
            prog_chain_finish cancel "保险箱视频导出已取消，普通快照已保留" "vault:cancel"
            return 130
            ;;
        *)
            log "!! 快照已提交，但保险箱视频原件导出未完成（退出码 $_ba_vault_rc）"
            backup_chain_publish_warning "普通快照已提交，保险箱视频导出未完成"
            return 6
            ;;
    esac
}
