#!/system/bin/sh
# OP15 一键备份 - 清单(manifest) 与打包函数

manifest_scan_error() { # <stage> <root>; keep the actual tool failure for diagnosis
    local me_stage="$1" me_root="$2" me_file="$LOGDIR/scan-$(date +%Y%m%d)-$$.log" me_line
    log "!! ${me_stage}失败：$me_root；未生成有效清单，详情 $me_file"
    { printf '%s: %s\n' "$me_stage" "$me_root"; cat "$STATE/.mf.error.$$"; } >> "$me_file" 2>/dev/null
    head -8 "$STATE/.mf.error.$$" | while IFS= read -r me_line; do log "   $me_line"; done
    return 1
}

_find_app_files() { # <directory to walk> <application-data root>
    local af_dir="$1" af_root="$2" af_path
    # The user selected WeChat's complete application-data range. Rebuildable
    # caches and runtime telemetry are included here as well; when active files
    # remain unstable after bounded retries, the existing per-path partial
    # reporting handles them without pausing WeChat.
    case "${af_dir##*/}" in
        com.tencent.mm|com.oplus.encryption)
            find "$af_dir" -type f -print0
            return $?
            ;;
    esac
    set -- "$1" \( -name cache -o -name code_cache -o -name Cache -o -name 'Code Cache' -o -name no_backup
    for af_path in $APP_TRANSIENT_PATHS; do
        case "$af_path" in /*|../*|*/../*|*/..) log "!! 临时日志排除路径无效：$af_path"; return 1 ;; esac
        _safe_find_path "$af_path" || { log "!! 临时日志排除路径无效：$af_path"; return 1; }
        set -- "$@" -o -path "$af_root/$af_path"
    done
    find "$@" \) ! -path "$af_root/com.oplus.encryption" ! -path "$af_root/com.oplus.encryption/*" -prune -o -type f -print0
}

# 排除路径要拼进 find 的参数里。配置里写错一个引号就会把整条命令拆散，
# 所以先做白名单校验：只允许字母数字、中文、点、下划线、斜杠、短横线。
_safe_find_path() {
    case "$1" in
        ''|*[\'\"\`\$\;\|\&\<\>\(\)\*\?\[\]\\]*) return 1 ;;
    esac
    return 0
}

# ------------------------------------------------------------------
# 生成清单：每行  size<TAB>mtime<TAB>相对路径
# manifest_build <根目录> <输出文件> [需要排除的绝对路径模式...]
# ------------------------------------------------------------------
manifest_build() {
    _root="$1"
    _out="$2"
    shift 2
    : > "$STATE/.mf.raw.$$"

    if ! _safe_find_path "$_root"; then
        log "!! 根目录路径含特殊字符，无法安全扫描：$_root"
        : > "$_out"
        return 1
    fi

    if [ "$#" -gt 0 ]; then
        # Build argv directly. Literal directory names (spaces, quotes, brackets)
        # must never become shell code or find glob patterns.
        _exclude_count=$#
        for _p in "$@"; do
            _literal=$(printf '%s' "$_p" | sed 's/[][\\*?]/\\&/g') || return 1
            set -- "$@" -o -path "$_literal"
        done
        shift "$_exclude_count"
        shift # first -o
        # Picture and video thumbnail caches are recreated by the system and can
        # appear below any selected media directory. Prune them by basename so
        # older per-device configs also stop archiving rebuildable cache files.
        set -- -name .thumbnails -o "$@"
        find "$_root" \( "$@" \) -prune -o -type f -print0 >> "$STATE/.mf.raw.$$" 2> "$STATE/.mf.error.$$" || { manifest_scan_error '文件列举' "$_root"; return 1; }
    else
        find "$_root" \( -name .thumbnails \) -prune -o -type f -print0 >> "$STATE/.mf.raw.$$" 2> "$STATE/.mf.error.$$" || { manifest_scan_error '文件列举' "$_root"; return 1; }
    fi

    _manifest_from_raw "$_root" "$_out"
}

# 应用数据：按目录名剪掉缓存
# 不要用「每个应用写一条 -path」的写法：750 个应用会生成 3000 条判定，
# find 要对 119 万个文件逐个匹配一遍，实测十分钟都跑不完。
# 按名字剪枝不管有多少应用都是固定 4 条条件。
manifest_build_appex() {
    _root="$1"
    _out="$2"
    : > "$STATE/.mf.raw.$$"
    _find_app_files "$_root" "$_root" >> "$STATE/.mf.raw.$$" 2> "$STATE/.mf.error.$$" || { manifest_scan_error '应用文件列举' "$_root"; return 1; }
    _manifest_from_raw "$_root" "$_out"
}

# manifest_build_dirs <根目录> <输出文件> "子目录1 子目录2 ..."
# whitelist 模式也要排掉缓存，否则微信这类应用的 cache 会有好几个 G
manifest_build_dirs() {
    _root="$1"
    _out="$2"
    _dirs="$3"
    : > "$STATE/.mf.raw.$$"
    for _d in $_dirs; do
        [ -d "$_root/$_d" ] || continue
        if app_data_root "$_root"; then
            _find_app_files "$_root/$_d" "$_root" >> "$STATE/.mf.raw.$$" 2> "$STATE/.mf.error.$$" || { manifest_scan_error '应用文件列举' "$_root/$_d"; return 1; }
            continue
        fi
        find "$_root/$_d" \
            \( -name cache -o -name code_cache -o -name Cache -o -name no_backup -o -name .thumbnails \) -prune \
            -o -type f -print0 >> "$STATE/.mf.raw.$$" 2> "$STATE/.mf.error.$$" || { manifest_scan_error '目录文件列举' "$_root/$_d"; return 1; }
    done
    _manifest_from_raw "$_root" "$_out"
}

# Scan only explicitly selected relative roots. Unlike manifest_build_dirs this
# does not prune cache directories: direct WeChat capture is meant to preserve
# every ordinary file in both of WeChat's shared-storage data roots.
manifest_build_exact_dirs() { # <root> <out> "<relative dirs>"
    local me_root="$1" me_out="$2" me_dirs="$3" me_dir
    _safe_find_path "$me_root" || return 1
    : > "$STATE/.mf.raw.$$"
    for me_dir in $me_dirs; do
        case "$me_dir" in
            ''|/*|..|../*|*/../*|*/..) log "!! 精确目录范围无效：$me_dir"; return 1 ;;
        esac
        [ -d "$me_root/$me_dir" ] || continue
        find "$me_root/$me_dir" -type f -print0 >> "$STATE/.mf.raw.$$" \
            2>> "$STATE/.mf.error.$$" || {
            manifest_scan_error '精确目录文件列举' "$me_root/$me_dir"
            return 1
        }
    done
    _manifest_from_raw "$me_root" "$me_out"
}

# Initial backup planning only: collect metadata in the same traversal instead
# of walking every application separately and then stat-ing every file again.
# Per-package pre-pack refresh and post-pack stability checks retain the strict
# legacy implementation. Any find error rejects the entire preparation scan.
manifest_prepare_app_dirs() { # root out selected-package-list
    local mp_root="$1" mp_out="$2" mp_dirs="$3" mp_pkg mp_path
    _safe_find_path "$mp_root" || return 1
    set --
    for mp_pkg in $mp_dirs; do
        [ -d "$mp_root/$mp_pkg" ] && set -- "$@" "$mp_root/$mp_pkg"
    done
    : > "$mp_out"
    [ "$#" -gt 0 ] || return 0
    # Keep exact, complete WeChat and private-vault roots out of the generic
    # cache pruning. Other packages retain the existing cache policy.
    set -- "$@" \( \( -name cache -o -name code_cache -o -name Cache -o -name 'Code Cache' -o -name no_backup
    for mp_path in $APP_TRANSIENT_PATHS; do
        case "$mp_path" in /*|../*|*/../*|*/..) return 1 ;; esac
        _safe_find_path "$mp_path" || return 1
        set -- "$@" -o -path "$mp_root/$mp_path"
    done
    set -- "$@" \) ! -path "$mp_root/com.tencent.mm" ! -path "$mp_root/com.tencent.mm/*" \
        ! -path "$mp_root/com.oplus.encryption" ! -path "$mp_root/com.oplus.encryption/*"
    if ! find "$@" \) -prune -o -type f -printf '%s\t%T@\t%p\n' > "$STATE/.mf.prepare.$$" 2> "$STATE/.mf.error.$$"; then
        manifest_scan_error '应用文件及属性列举' "$mp_root"
        return 1
    fi
    awk -F "$TAB" -v root="$mp_root/" '
        index($3,root)==1 {p=substr($3,length(root)+1); if(p!="") printf "%.0f\t%.0f\t%s\n",$1,int($2),p}
    ' "$STATE/.mf.prepare.$$" > "$mp_out"
}

# An Android database checkpoint can remove WAL/SHM after find but before stat.
# Repair only affected packages by fully enumerating them again. Never accept
# partial stat output, ignore a database file, or reuse stale metadata as valid.
repair_app_metadata() { # <application-data root>
    local rs_root="$1" rs_prefix="$STATE/.mf.repair" rs_count rs_pkg rs_attempt rs_ok
    LC_ALL=C tr '\000' '\n' < "$STATE/.mf.raw.$$" > "$rs_prefix.paths.$$" || return 1
    awk -F"$TAB" -v root="$rs_root/" '
        FILENAME==ARGV[1] {if(index($0,root)==1) {p=substr($0,length(root)+1); split(p,a,"/"); expected[a[1]]++}; next}
        {if(index($3,root)==1) {p=substr($3,length(root)+1); split(p,a,"/"); actual[a[1]]++}}
        END {for(p in expected) if(expected[p]!=actual[p]) print p}
    ' "$rs_prefix.paths.$$" "$STATE/.mf.stat.$$" > "$rs_prefix.bad.$$" || return 1
    rs_count=$(wc -l < "$rs_prefix.bad.$$" | tr -d ' ')
    # Nonzero stat with apparently complete output is still a tool failure.
    [ "${rs_count:-0}" -gt 0 ] || return 1
    log "   文件列表在扫描期间变化，重新读取 $rs_count 个应用的完整清单"
    : > "$rs_prefix.replacements.$$" || return 1
    while IFS= read -r rs_pkg; do
        case "$rs_pkg" in ''|*[!A-Za-z0-9_.]*) return 1 ;; esac
        rs_attempt=0; rs_ok=0
        prog_item "$rs_pkg"
        while [ "$rs_attempt" -lt 2 ]; do
            rs_attempt=$((rs_attempt + 1))
            log "   重读应用元数据：$rs_pkg（$rs_attempt/2）"
            if _find_app_files "$rs_root/$rs_pkg" "$rs_root" > "$rs_prefix.one-paths.$$" 2> "$STATE/.mf.error.$$"; then
                if [ ! -s "$rs_prefix.one-paths.$$" ]; then
                    : > "$rs_prefix.one-stats.$$" || return 1
                    rs_ok=1
                elif xargs -0 stat -c "%s${TAB}%Y${TAB}%n" < "$rs_prefix.one-paths.$$" > "$rs_prefix.one-stats.$$" 2> "$STATE/.mf.error.$$"; then
                    rs_ok=1
                fi
            fi
            [ "$rs_ok" = 1 ] && break
        done
        [ "$rs_ok" = 1 ] || return 1
        cat "$rs_prefix.one-stats.$$" >> "$rs_prefix.replacements.$$" || return 1
    done < "$rs_prefix.bad.$$"
    awk -F"$TAB" -v root="$rs_root/" '
        FILENAME==ARGV[1] {bad[$0]=1; next}
        {p=substr($3,length(root)+1); split(p,a,"/"); if(!(a[1] in bad)) print}
    ' "$rs_prefix.bad.$$" "$STATE/.mf.stat.$$" > "$rs_prefix.merged.$$" || return 1
    cat "$rs_prefix.replacements.$$" >> "$rs_prefix.merged.$$" || return 1
    mv -f "$rs_prefix.merged.$$" "$STATE/.mf.stat.$$" || return 1
    return 0
}

# Refresh only the paths that remained changing after one capture attempt.
# A full package walk here used to rescan 607k WeChat files just to re-stat a
# handful of volatile databases. Existing paths get fresh metadata and are
# retried; vanished/unreadable paths are deferred and retain their old chain
# value. The function never treats an incomplete stat as proof of success.
manifest_refresh_paths() { # <root> <relative-paths> <fresh-manifest> <next-paths> <deferred-paths>
    local mr_root="$1" mr_pending="$2" mr_fresh="$3" mr_next="$4" mr_deferred="$5"
    local mr_paths="$STATE/.mr.paths.$$" mr_raw="$STATE/.mr.raw.$$"
    local mr_actual="$STATE/.mr.actual.$$" mr_pending_sorted="$STATE/.mr.pending.$$"
    local mr_actual_paths="$STATE/.mr.actual.paths.$$" mr_missing="$STATE/.mr.missing.$$"
    local mr_kept="$STATE/.mr.kept.$$" mr_errors="$STATE/.mr.errors.$$"
    local mr_rc mr_exists

    _safe_find_path "$mr_root" || return 1
    : > "$mr_paths" || return 1
    if [ -s "$mr_pending" ]; then
        awk -v root="$mr_root/" '
            BEGIN { bad=0 }
            {
                if ($0 == "" || $0 ~ /^\// || $0 ~ /(^|\/)\.\.($|\/)/) { bad=1; next }
                printf "%s%c", root $0, 0
            }
            END { exit bad }
        ' "$mr_pending" > "$mr_paths" || return 1
    fi
    LC_ALL=C sort -u -T "$STATE" "$mr_pending" > "$mr_pending_sorted" || return 1
    if [ ! -s "$mr_paths" ]; then
        : > "$mr_next"
        rm -f "$mr_paths" "$mr_pending_sorted" "$mr_raw" "$mr_errors"
        return 0
    fi

    xargs -0 stat -c "%s${TAB}%Y${TAB}%n" < "$mr_paths" > "$mr_raw" 2> "$mr_errors"
    mr_rc=$?
    awk -F"$TAB" -v OFS="$TAB" -v root="$mr_root/" '
        index($3,root)==1 {
            p=substr($3,length(root)+1)
            if(p!="") print $1,$2,p
        }
    ' "$mr_raw" > "$mr_actual.unsorted" || return 1
    LC_ALL=C sort -T "$STATE" -t "$TAB" -k3,3 "$mr_actual.unsorted" > "$mr_actual" || return 1
    cut -f3 "$mr_actual" > "$mr_actual_paths" || return 1
    LC_ALL=C sort -u -T "$STATE" "$mr_actual_paths" -o "$mr_actual_paths" || return 1
    LC_ALL=C comm -23 "$mr_pending_sorted" "$mr_actual_paths" > "$mr_missing" || return 1
    [ ! -s "$mr_missing" ] || cat "$mr_missing" >> "$mr_deferred" || return 1

    if [ "$mr_rc" != 0 ] && [ ! -s "$mr_actual" ]; then
        # xargs exits non-zero when every pending file vanished, which is normal
        # for ephemeral WeChat paths. Distinguish that from a broken stat tool by
        # checking whether any pending source still exists.
        mr_exists=0
        while IFS= read -r mr_pending_path; do
            if [ -e "$mr_root/$mr_pending_path" ] || [ -L "$mr_root/$mr_pending_path" ]; then
                mr_exists=1
                break
            fi
        done < "$mr_pending_sorted"
        if [ "$mr_exists" = 1 ]; then
            log "   ! 增量路径复查工具失败，拒绝把仍存在的路径当作已处理；详见 $mr_errors"
            return 1
        fi
    fi

    # Replace fresh metadata only for paths that were successfully re-stat'ed.
    awk -F"$TAB" 'FILENAME==ARGV[1] {pending[$0]=1; next} !($3 in pending)' \
        "$mr_pending_sorted" "$mr_fresh" > "$mr_kept" || return 1
    cat "$mr_actual" >> "$mr_kept" || return 1
    LC_ALL=C sort -T "$STATE" -t "$TAB" -k3,3 "$mr_kept" -o "$mr_fresh" || return 1
    cp -f "$mr_actual_paths" "$mr_next" || return 1

    rm -f "$mr_paths" "$mr_raw" "$mr_actual" "$mr_actual.unsorted" \
        "$mr_pending_sorted" "$mr_actual_paths" "$mr_missing" "$mr_kept" "$mr_errors"
    return 0
}

_manifest_from_raw() {
    _root="$1"
    _out="$2"
    : > "$_out"
    [ -s "$STATE/.mf.raw.$$" ] || return 0
    # 用 index/substr 做前缀裁剪，不用 sub("^" r, ...)：
    # 那个写法把根路径当成正则，路径里一旦出现 + ( ) . 之类的字符就会乱删。
    # 不用管道掩盖 stat 失败：不完整清单不能成为下一次增量的基准。
    if ! xargs -0 stat -c "%s${TAB}%Y${TAB}%n" < "$STATE/.mf.raw.$$" \
        > "$STATE/.mf.stat.$$" 2> "$STATE/.mf.error.$$"; then
        if app_data_root "$_root" && repair_app_metadata "$_root"; then
            : # Complete fresh package metadata replaced the partial rows.
        else
            manifest_scan_error '文件属性读取' "$_root"; return 1
        fi
    fi
    awk -F"$TAB" -v OFS="$TAB" -v r="$_root/" '{
              i = index($3, r)
              if (i == 1) {
                  p = substr($3, length(r) + 1)
                  if (p != "") print $1, $2, p
              }
          }' "$STATE/.mf.stat.$$" >> "$_out"
}

# ------------------------------------------------------------------
# 清单对比：输出变更(C) / 删除(D)
# manifest_diff <旧清单> <新清单> <变更输出> <删除输出>
# ------------------------------------------------------------------
manifest_diff() {
    _old="$1"
    _new="$2"
    _chg="$3"
    _del="$4"
    # 旧清单缺失（旧快照结构不同 / 清单被误删）时退化为「全部当变更」。
    # 注意必须只取路径列：$_new 是 size<TAB>mtime<TAB>路径，
    # 原样拷过去会被 tar -T 当成一个带制表符的怪文件名，整包直接打不出来。
    if [ ! -f "$_old" ]; then
        cut -f3 "$_new" > "$_chg" 2>/dev/null
        : > "$_del"
        return 0
    fi

    # 三个数组压成两个：真机上 appdata 清单有 119 万行，
    # 每多一个数组就是几十上百 MB。size 和 mtime 合并存成一条字符串。
    #
    # 用 FILENAME 比较而不是老掉牙的 FNR == NR：
    # 当第一个文件是空的时候（比如基线快照里这个应用没有任何文件），
    # 第二个文件的第一条记录也满足 NR == FNR == 1，会被当成「基线里的行」
    # 直接 next 掉 —— 结果就是每次增量的第一个变更文件被静默跳过，
    # 而且因为它已经算作「备份过」，之后不会再被备份，属于永久漏备。
    awk -F"$TAB" -v OFS="$TAB" -v old="${_old}" '
        FILENAME == old { s[$3] = $1 "\t" $2; next }
        {
            k = $3
            v = $1 "\t" $2
            if (!(k in s) || s[k] != v) print "C", k
            seen[k] = 1
        }
        END { for (k in s) if (!(k in seen)) print "D", k }
    ' "$_old" "$_new" > "$STATE/.mf.diff.$$" 2>/dev/null || return 1

    : > "$_chg"
    : > "$_del"
    if [ -s "$STATE/.mf.diff.$$" ]; then
        grep '^C' "$STATE/.mf.diff.$$" 2>/dev/null | cut -f2- >> "$_chg"
        grep '^D' "$STATE/.mf.diff.$$" 2>/dev/null | cut -f2- >> "$_del"
    fi
    return 0
}

# Re-stat only the paths that this archive is about to publish. This catches a
# file being replaced, removed, or resized after the manifest scan while tar is
# reading it. The check compares size + second-resolution mtime, matching the
# manifest fingerprint already used for incrementals; it does not hash content.
verify_source_stable() {  # <root> <manifest> <paths-to-check> [changed-paths-output]
    [ "${VERIFY_SOURCE_STABLE:-1}" = 1 ] || return 0
    [ -s "$3" ] || return 0
    _vs_paths="$STATE/.stable.paths.$$"
    _vs_raw="$STATE/.stable.raw.$$"
    _vs_actual="$STATE/.stable.actual.$$"
    _vs_expected="$STATE/.stable.expected.$$"
    _vs_errors="$STATE/.stable.errors.$$"
    _vs_changed="${4:-$STATE/.stable.changed.$$}"
    _vs_total=$(wc -l < "$3" 2>/dev/null | tr -d ' ')
    case "$_vs_total" in ''|*[!0-9]*) _vs_total=0 ;; esac
    awk -v root="$1/" '{printf "%s%c", root $0, 0}' "$3" > "$_vs_paths" || return 1

    # Re-stat through batched stat calls. The old implementation launched one
    # stat process per file; on the real 606k-file WeChat capture that took
    # hours and made a healthy task look stuck. xargs keeps one stat process per
    # safe argument batch. Existing paths are still emitted when another path
    # vanished or became unreadable, so the ordinary diff below can classify
    # those paths without restarting the entire scan.
    # Starting a monitor for a handful of paths makes every small package pay
    # for at least one two-second sampling interval. Only publish live progress
    # for packages large enough to plausibly take multiple seconds.
    _vs_monitor_run=""
    _vs_monitor_pid=""
    if [ "$_vs_total" -ge "${VERIFY_SOURCE_PROGRESS_MIN:-1000}" ]; then
        _vs_monitor_run="$STATE/.stable.monitor.$$"
        : > "$_vs_monitor_run" || return 1
        (
            while [ -f "$_vs_monitor_run" ]; do
                _vm_done=$(wc -l < "$_vs_raw" 2>/dev/null | tr -d ' ')
                case "$_vm_done" in ''|*[!0-9]*) _vm_done=0 ;; esac
                [ "$_vm_done" -le "$_vs_total" ] || _vm_done=$_vs_total
                prog_phase "核对源文件 $_vm_done/$_vs_total"
                sleep 2
            done
        ) >/dev/null 2>&1 &
        _vs_monitor_pid=$!
    fi

    # A file disappearing after tar has read it is a capture change, not a tool
    # failure. xargs may return non-zero for those paths, but it still writes
    # every readable record. The diff treats a missing record as changed, and
    # bounded retry will capture it later without pausing the application.
    xargs -0 stat -c "%s${TAB}%Y${TAB}%n" < "$_vs_paths" \
        > "$_vs_raw" 2>"$_vs_errors"
    _vs_stat_rc=$?
    [ -z "$_vs_monitor_run" ] || rm -f "$_vs_monitor_run"
    [ -z "$_vs_monitor_pid" ] || wait "$_vs_monitor_pid" 2>/dev/null
    _vs_seen=$(wc -l < "$_vs_raw" 2>/dev/null | tr -d ' ')
    case "$_vs_seen" in ''|*[!0-9]*) _vs_seen=0 ;; esac
    [ "$_vs_seen" -le "$_vs_total" ] || _vs_seen=$_vs_total
    prog_phase "核对源文件 $_vs_seen/$_vs_total"
    if [ "$_vs_stat_rc" != 0 ] || [ -s "$_vs_errors" ]; then
        _vs_diag="$LOGDIR/source-changes-$(date +%Y%m%d)-$$.log"
        {
            printf 'root=%s\nverification_stat_rc=%s\n' "$1" "$_vs_stat_rc"
            head -40 "$_vs_errors"
        } >> "$_vs_diag"
        if [ ! -s "$_vs_raw" ]; then
            log "   ! 源文件复查完全没有可读结果（rc=$_vs_stat_rc），未确认本包备份成功；详情见 $_vs_diag"
            head -3 "$_vs_errors" | while IFS= read -r _vs_error; do log "     $_vs_error"; done
            rm -f "$_vs_paths" "$_vs_raw" "$_vs_actual" "$_vs_expected" "$_vs_errors"
            return 1
        fi
        log "   ! 源文件复查有路径消失或读取失败（rc=$_vs_stat_rc）；仅将未确认路径留待重试，详情见 $_vs_diag"
    fi
    rm -f "$_vs_errors"
    awk -F"$TAB" -v root="$1/" -v OFS="$TAB" '
        index($3,root)==1 { print $1,$2,substr($3,length(root)+1) }
    ' "$_vs_raw" > "$_vs_actual.unsorted" || return 1
    LC_ALL=C sort -T "$STATE" -t "$TAB" -k3,3 "$_vs_actual.unsorted" > "$_vs_actual" || return 1
    awk -F"$TAB" -v OFS="$TAB" -v list="$3" '
        FILENAME == list { want[$0]=1; next }
        $3 in want { print $1,$2,$3 }
    ' "$3" "$2" > "$_vs_expected.unsorted" || return 1
    LC_ALL=C sort -T "$STATE" -t "$TAB" -k3,3 "$_vs_expected.unsorted" > "$_vs_expected" || return 1
    cmp -s "$_vs_actual" "$_vs_expected"
    _vs_rc=$?
    : > "$_vs_changed" || return 1
    if [ "$_vs_rc" != 0 ]; then
        # Both files are sorted by relative path. Stream a bounded difference
        # instead of loading a million-row diff into memory. Only fingerprints
        # and paths are logged; no application file content is read here.
        _vs_diag="$LOGDIR/source-changes-$(date +%Y%m%d)-$$.log"
        printf 'root=%s\n' "$1" >> "$_vs_diag"
        LC_ALL=C awk -F"$TAB" -v actual="$_vs_actual" -v changed="$_vs_changed" '
            function nextactual() {more=(getline line < actual); split(line,a,"\t")}
            function emit(sign,path,text) {
                if(n<40) {print sign "\t" text; n++}
                print path > changed
            }
            BEGIN {nextactual()}
            {while(more>0 && a[3]<$3) {emit("+",a[3],line); nextactual()}
             if(more<=0 || a[3]!=$3) emit("-",$3,$0)
             else {if(line!=$0) {emit("-",$3,$0); emit("+",$3,line)}; nextactual()}
            }
            END {while(more>0) {emit("+",a[3],line); nextactual()}}
        ' "$_vs_expected" >> "$_vs_diag" 2>/dev/null
        LC_ALL=C sort -u -T "$STATE" "$_vs_changed" -o "$_vs_changed" || return 1
        log "   ! 源文件指纹复查不一致：$1；前 40 行差异见 $_vs_diag"
    fi
    rm -f "$_vs_monitor_run"
    rm -f "$_vs_paths" "$_vs_raw" "$_vs_actual" "$_vs_expected" "$_vs_actual.unsorted" "$_vs_expected.unsorted"
    return "$_vs_rc"
}

# tar 返回 1 时列出它明确失败的成员。只有这些成员恰好都在打包后的
# size/mtime 复查中发生变化，才能证明归档里的其余稳定成员没有静默缺失。
# 工具报错格式不完整、路径不在原清单，或文件仍稳定时一律拒绝。
pack_failed_paths_covered() { # <candidate-paths> <failed-paths> <changed-paths>
    _pfc_candidate="$1"
    _pfc_failed="$2"
    _pfc_changed="$3"
    [ -s "$_pfc_failed" ] || return 1
    _pfc_cand_sorted="$STATE/.pack-failed.candidate.$$"
    _pfc_changed_sorted="$STATE/.pack-failed.changed.$$"
    _pfc_unknown="$STATE/.pack-failed.unknown.$$"
    _pfc_stable="$STATE/.pack-failed.stable.$$"
    LC_ALL=C sort -u -T "$STATE" "$_pfc_candidate" > "$_pfc_cand_sorted" || return 1
    if [ -s "$_pfc_changed" ]; then
        LC_ALL=C sort -u -T "$STATE" "$_pfc_changed" > "$_pfc_changed_sorted" || return 1
    else
        : > "$_pfc_changed_sorted" || return 1
    fi
    LC_ALL=C comm -23 "$_pfc_failed" "$_pfc_cand_sorted" > "$_pfc_unknown" || return 1
    LC_ALL=C comm -23 "$_pfc_failed" "$_pfc_changed_sorted" > "$_pfc_stable" || return 1
    _pfc_ok=1
    if [ -s "$_pfc_unknown" ]; then
        log "   ! tar 失败路径未出现在本次清单中：$(head -3 "$_pfc_unknown" | tr '\n' ' ')"
        _pfc_ok=0
    elif [ -s "$_pfc_stable" ]; then
        log "   ! tar 失败路径在复查时仍稳定，不能排除静默缺项：$(head -3 "$_pfc_stable" | tr '\n' ' ')"
        _pfc_ok=0
    fi
    rm -f "$_pfc_cand_sorted" "$_pfc_changed_sorted" "$_pfc_unknown" "$_pfc_stable"
    [ "$_pfc_ok" = 1 ]
}

# ------------------------------------------------------------------
# 归档完整性校验
#
# 硬盘写满时 tar 不会报错退出，它会安安静静产出被截断的包，而备份仍然
# 被标记为「成功」。等到真去还原才发现半个应用是空的——这是最坏的一种
# 失败，因为它把问题推迟到最需要数据的时候才暴露。
#
# tar 规范要求归档以两个 512 字节全零块结尾，所以只要看最后 512 字节
# 里还有没有非零字节，就能判断它有没有被写完。
# 极少数情况下截断点正好落在全零数据里会漏判，但那种概率可以忽略。
# 万一某个 ROM 的 tar 行为特殊，把 STRICT_TAR_CHECK 设成 0 就退回旧行为。
# ------------------------------------------------------------------
tar_complete() {  # <归档文件>
    [ -s "$1" ] || return 1
    case "${STRICT_TAR_CHECK:-1}" in 0) return 0 ;; esac
    _tz=$(LC_ALL=C tail -c 512 "$1" 2>/dev/null | LC_ALL=C tr -d '\000' 2>/dev/null | wc -c 2>/dev/null | tr -d ' \n')
    case "$_tz" in
        ''|*[!0-9]*) return 0 ;;   # 工具不可用就别拦，宁可走旧逻辑
        0) return 0 ;;
    esac
    return 1
}

# ------------------------------------------------------------------
# 打包 / 解包
# pack_list <工作目录> <相对路径清单> <输出基名>
#   结果：<基名>.tar  或  <基名>.part-aa, .part-ab ...
#   返回：0=成功  1=完全没有产出  2=产出但归档被截断（已删除）
#         3=归档有效但有明确失败路径，需调用方核对归档后可发布稳定部分
# ------------------------------------------------------------------
pack_list() {
    _pd="$1"
    _pl="$2"
    _po="$3"
    shift 3

    if [ "$SPLIT_TAR" = "1" ]; then
        rm -f "$_po".part-* 2>/dev/null
        # POSIX sh 没有可移植的 pipefail，分别保留 tar 与 split 的状态。
        ( cd "$_pd" && tar -cf - -T "$_pl" "$@" 2>>"$LOGF"; echo $? > "$_po.rc" ) \
            | split -b "$SPLIT_SIZE" - "$_po.part-" 2>>"$LOGF"
        _split_rc=$?
        _rc=$(cat "$_po.rc" 2>/dev/null)
        rm -f "$_po.rc"
        if [ "$_split_rc" != "0" ] || [ "$_rc" != "0" ]; then
            log "   ! 分卷打包失败（tar=${_rc:-未知}, split=$_split_rc），已丢弃"
            rm -f "$_po".part-*
            return 1
        fi
        _last=""
        for _f in "$_po".part-*; do [ -e "$_f" ] && _last="$_f"; done
        [ -n "$_last" ] || return 1
        if ! tar_complete "$_last"; then
            rm -f "$_po".part-* 2>/dev/null
            return 2
        fi
        _sz=$(arch_kb "$_last")
        num_gt "${_sz:-0}" 0 || return 1
        return 0
    fi

    rm -f "$_po.tar.tmp" "$_po.tar.errors" "$_po.failed" 2>/dev/null
    ( cd "$_pd" && tar -cf "$_po.tar.tmp" -T "$_pl" "$@" 2>"$_po.tar.errors" )
    _rc=$?
    # 真机上出现过「tar 明明在写（临时目录在涨），最后却报失败」：返回 1 的三个出口
    # （文件不存在 / 文件太小 / 改名后校验失败）分不清就无法定位，这里各记一句。
    if [ ! -s "$_po.tar.tmp" ]; then
        log "   ! tar 没有产出归档（rc=${_rc}，目录 $(dirname "$_po") 存在=$([ -d "$(dirname "$_po")" ] && echo 1 || echo 0)）"
        cat "$_po.tar.errors" >>"$LOGF" 2>/dev/null
        rm -f "$_po.tar.tmp" "$_po.tar.errors" "$_po.failed" 2>/dev/null
        return 1
    fi
    # toybox tar 遇到已消失或读不了的文件会返回 1，但归档里其余内容完全有效。
    # 保留归档并记录失败路径；调用方只有在逐条确认这些路径都在复查中变化后
    # 才能发布稳定部分，不能因为一个动态文件就把几十 GB 整个重打一遍。
    if [ -s "$_po.tar.tmp" ]; then
        _sz=$(stat -c %s "$_po.tar.tmp" 2>/dev/null)
        # num_gt 而不是 [ -gt ]：字节数是 32 位 test 装不下的，3GB 会判成 false
        if num_gt "$_sz" 1024; then
            mv -f "$_po.tar.tmp" "$_po.tar"
            if ! tar_complete "$_po.tar"; then
                log "   ! $(basename "$_po") 归档不完整（写入被中断或硬盘已满），已丢弃"
                cat "$_po.tar.errors" >>"$LOGF" 2>/dev/null
                rm -f "$_po.tar" "$_po.tar.errors" "$_po.failed" 2>/dev/null
                return 2
            fi
            if [ "$_rc" = "0" ]; then
                cat "$_po.tar.errors" >>"$LOGF" 2>/dev/null
                rm -f "$_po.tar.errors" "$_po.failed" 2>/dev/null
                return 0
            fi
            # 去掉 tar 的 "tar: " 前缀和末尾给出的原因，只留下失败路径。
            # 下一层会与“打包后复查发生变化”的路径求交集；任一路径不在
            # 变化清单里都视为无法证明完整，整包拒绝发布。
            awk '
                /^tar: / {
                    s=substr($0,6)
                    if(s=="had errors") next
                    for(i=length(s)-1;i>=1;i--)
                        if(substr(s,i,2)==": ") {s=substr(s,1,i-1); break}
                    print s
                }
            ' "$_po.tar.errors" | LC_ALL=C sort -u > "$_po.failed" 2>/dev/null
            _fail_paths=$(wc -l < "$_po.failed" 2>/dev/null | tr -d ' ')
            if [ "${_fail_paths:-0}" -gt 0 ]; then
                _pe_diag="$LOGDIR/tar-errors-$(date +%Y%m%d)-$$.log"
                {
                    printf 'archive=%s\n' "$_po.tar"
                    printf 'tar_rc=%s\n' "$_rc"
                    cat "$_po.tar.errors"
                } >> "$_pe_diag"
                log "   ! $(basename "$_po") 有 ${_fail_paths} 个 tar 失败路径；将核对是否均为打包期间变化"
                cat "$_po.tar.errors" >>"$LOGF" 2>/dev/null
                rm -f "$_po.tar.errors" 2>/dev/null
                return 3
            fi
            log "   ! $(basename "$_po") tar 返回 ${_rc}，但没有可核对的失败路径，整包作废"
            cat "$_po.tar.errors" >>"$LOGF" 2>/dev/null
            rm -f "$_po.tar" "$_po.tar.errors" "$_po.failed" 2>/dev/null
            return 1
        fi
        log "   ! $(basename "$_po") 只有 ${_sz:-0} 字节，丢弃"
    fi
    cat "$_po.tar.errors" >>"$LOGF" 2>/dev/null
    rm -f "$_po.tar.tmp" "$_po.tar.errors" "$_po.failed" 2>/dev/null
    return 1
}

# tar 清单自检：清单里同时有中文和空格时，能否正确入包。
# 这条如果挂了，用户相册里那些中文名的文件会静默备份失败，
# 所以值得在自检里真跑一遍而不是「看看 tar 支持什么参数」。
tar_selftest() {
    _tt="$STATE/.tarselftest.$$"
    rm -rf "$_tt"
    mkdir -p "$_tt/src" 2>/dev/null || return 1
    printf 'x' > "$_tt/src/中文 名.txt" 2>/dev/null
    printf '中文 名.txt\n' > "$_tt/list" 2>/dev/null
    _ok=1
    ( cd "$_tt/src" && tar -cf "$_tt/t.tar" -T "$_tt/list" ) >/dev/null 2>&1 || _ok=0
    if [ "$_ok" = "1" ]; then
        mkdir -p "$_tt/dst"
        ( cd "$_tt/dst" && tar -xf "$_tt/t.tar" ) >/dev/null 2>&1 || _ok=0
        [ "$(cat "$_tt/dst/中文 名.txt" 2>/dev/null)" = x ] || _ok=0
    fi
    rm -rf "$_tt" 2>/dev/null
    [ "$_ok" = "1" ]
}

extract_tar() {  # <目标目录> <归档路径>
    _dst="$1"
    _f="$2"
    [ -e "$_f" ] || return 1
    _xb=$(basename "$_f")
    _xb="${_xb%.tar}"
    _xb="${_xb%%.part-*}"
    _xb="${_xb%%.capture-*}"
    _xs="$(dirname "$_f")/$_xb.capture.exclude"
    [ -s "$_xs" ] || _xs=""
    case "$_f" in
        *.part-*)
            _pb="${_f%.part-*}"
            if [ -n "$_xs" ]; then
                ( cd "$_dst" && cat "$_pb".part-* | tar -xf - -X "$_xs" 2>>"$LOGF" )
            else
                ( cd "$_dst" && cat "$_pb".part-* | tar -xf - 2>>"$LOGF" )
            fi
            ;;
        *)
            if [ -n "$_xs" ]; then
                ( cd "$_dst" && tar -xf "$_f" -X "$_xs" 2>>"$LOGF" )
            else
                ( cd "$_dst" && tar -xf "$_f" 2>>"$LOGF" )
            fi
            ;;
    esac
}

arch_kb() {
    _k=$(du -ck "$1" 2>/dev/null | awk 'END{print $1+0}')
    echo "${_k:-0}"
}
