#!/system/bin/sh
# Only engine-owned text logs are exposed. Snapshot metadata and task state are
# deliberately outside this namespace, including when the user clears all logs.
log_file_path() {
    case "$1" in
        task) printf '%s\n' "$STATE/task.log" ;;
        run-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-*)
            printf '%s\n' "$1" | LC_ALL=C grep -Eq '^run-[0-9]{8}-[0-9]{6}-[A-Za-z0-9._-]+\.log$' || return 2
            printf '%s\n' "$TASK_RUNS/$1"
            ;;
        *)
            printf '%s\n' "$1" | LC_ALL=C grep -Eq '^(op15backup-[0-9]{8}|scan-[0-9]{8}-[0-9]+|source-changes-[0-9]{8}-[0-9]+)\.log$' || return 2
            printf '%s\n' "$LOGDIR/$1"
            ;;
    esac
}

cmd_log_list() {
    local ll_file ll_id ll_kind ll_meta ll_status ll_start ll_command ll_stat
    for ll_file in "$STATE/task.log" $(ls -1t "$TASK_RUNS"/run-*.log 2>/dev/null) \
        "$LOGDIR"/op15backup-*.log "$LOGDIR"/scan-*.log "$LOGDIR"/source-changes-*.log; do
        [ -f "$ll_file" ] && [ ! -L "$ll_file" ] || continue
        ll_id=${ll_file##*/}
        if [ "$ll_file" = "$STATE/task.log" ]; then ll_id=task; ll_kind=task
        else
            log_file_path "$ll_id" >/dev/null || continue
            case "$ll_id" in
                run-*) ll_kind=run ;;
                op15backup-*) ll_kind=day ;;
                *) ll_kind=diagnostic ;;
            esac
        fi
        printf '%s\t%s\t' "$ll_id" "$ll_kind"
        ll_stat=$(stat -c "%s${TAB}%Y" "$ll_file") || return 1
        printf '%s' "$ll_stat"
        if [ "$ll_kind" = run ]; then
            ll_meta="$TASK_RUNS/${ll_id%.log}.meta"
            ll_status=$(sed -n 's/^status=//p' "$ll_meta" 2>/dev/null | tail -1)
            ll_start=$(sed -n 's/^start=//p' "$ll_meta" 2>/dev/null | tail -1)
            ll_command=$(sed -n 's/^command=//p' "$ll_meta" 2>/dev/null | tail -1)
            printf '\t%s\t%s\t%s\n' "${ll_status:-unknown}" "${ll_start:-未知}" "${ll_command:-task}"
        else
            printf '%s\n' "-"
        fi
    done
    return 0
}

cmd_log_read() { # id, zero-based page, literal search, level: all|important|warning [page-size]
    local lr_path lr_page="${2:-0}" lr_query="${3:-}" lr_level="${4:-all}" lr_limit="${5:-100}"
    lr_path=$(log_file_path "$1") || return 2
    case "$lr_page" in ''|*[!0-9]*) return 2 ;; esac
    [ "${#lr_page}" -le 6 ] || return 2
    case "$lr_level" in all|important|warning) ;; *) return 2 ;; esac
    case "$lr_limit" in ''|*[!0-9]*) return 2 ;; esac
    [ "$lr_limit" -ge 1 ] && [ "$lr_limit" -le 2000 ] || return 2
    [ -f "$lr_path" ] && [ ! -L "$lr_path" ] || { echo '日志文件不存在，请刷新'; return 1; }
    # Two streaming passes keep memory bounded even for very old pages. Pages
    # are counted from the newest match; each page remains chronological.
    OP15_LOG_QUERY="$lr_query" awk -v page="$lr_page" -v level="$lr_level" -v limit="$lr_limit" '
        BEGIN {q=tolower(ENVIRON["OP15_LOG_QUERY"]); skip=page*limit}
        function accepts() {
            warning=($0 ~ /!!|\[FAIL\]|\[WARN\]|失败|遗漏|中止|拒绝|无法|未能|警告/)
            important=(warning || $0 ~ /->|完成:|备份结束|开始备份|引擎版本|检查结果|warn=|failed=|返回码/)
            if(q!="" && index(tolower($0),q)==0) return 0
            if(level=="warning" && !warning) return 0
            if(level=="important" && !important) return 0
            return 1
        }
        function header() {
            printf "log_count=%d\nlog_page=%d\nlog_limit=%d\n@@logbody@@\n", n,page,limit
            end=n-skip; start=end-limit; if(start<0) start=0
            printed=1
        }
        phase==1 {if(accepts()) n++; next}
        phase==2 {if(!printed) header(); if(accepts()) {i++; if(i>start && i<=end) print}}
        END {if(!printed) header()}
    ' phase=1 "$lr_path" phase=2 "$lr_path"
}

cmd_log_clear() { # task, a validated file name, or all
    local lc_id="$1" lc_file lc_rc=0
    [ "$lc_id" = all ] || log_file_path "$lc_id" >/dev/null || return 2
    acquire_lock || { echo '任务运行中，请结束后清除日志'; return 3; }
    if [ "$lc_id" = all ]; then
        for lc_file in "$STATE/task.log" "$TASK_RUNS"/run-*.log "$LOGDIR"/op15backup-*.log "$LOGDIR"/scan-*.log "$LOGDIR"/source-changes-*.log; do
            [ -f "$lc_file" ] && [ ! -L "$lc_file" ] || continue
            if [ "$lc_file" != "$STATE/task.log" ]; then log_file_path "${lc_file##*/}" >/dev/null || continue; fi
            # Truncate, do not unlink: an idle watcher may still hold the daily
            # log descriptor. Future entries must remain visible in that file.
            : > "$lc_file" || lc_rc=1
        done
    else
        lc_file=$(log_file_path "$lc_id")
        if [ -L "$lc_file" ]; then lc_rc=2
        elif [ -f "$lc_file" ]; then : > "$lc_file" || lc_rc=1; fi
    fi
    release_lock
    [ "$lc_rc" = 0 ] && echo '日志已清除，备份内容和任务状态保留'
    return "$lc_rc"
}
