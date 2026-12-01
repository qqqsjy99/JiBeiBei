#!/system/bin/sh
# Synthetic logs only: no backup, restore, real log clearing or user data writes.
SRC=${1:-/data/adb/op15_backup}
T=$(mktemp -d /data/local/tmp/op15-log-test.XXXXXX) || exit 1
cp -R "$SRC/lib" "$SRC/bin" "$T/" || exit 1
mkdir -p "$T/state" "$T/logs"
printf 'AUTO_BACKUP=0\nNOTIFY=0\n' > "$T/config.conf"
export OP15_BASE="$T"
PASS=0; FAIL=0
check() { if [ "$1" = 0 ]; then PASS=$((PASS+1)); echo "[PASS] $2"; else FAIL=$((FAIL+1)); echo "[FAIL] $2"; fi; }
run() { sh "$T/bin/op15backup" "$@"; }
i=1; while [ "$i" -le 245 ]; do echo "[11-20 14:00:00] line-$i"; i=$((i+1)); done > "$T/state/task.log"
run log-read task 0 '' all > "$T/p0"
grep -q 'log_count=245' "$T/p0"; check $? 'count includes all 245 synthetic lines'
grep -q 'line-146$' "$T/p0"; check $? 'newest page starts at correct line'
run log-read task 2 '' all > "$T/p2"
grep -q 'line-1$' "$T/p2"; check $? 'oldest page reaches beginning'
run log-read task 0 line-12 all > "$T/query"
grep -q 'log_count=11' "$T/query"; check $? 'literal search covers entire file'
run log-list > "$T/list"
grep -q '^task' "$T/list"; check $? 'Android stat list returns task metadata'
echo preserved > "$T/state/task.done"
mkdir "$T/state/backup.lock"; echo $$ > "$T/state/backup.lock/pid"
run log-clear all > "$T/blocked" 2>&1; code=$?
[ "$code" = 3 ]; check $? 'active task lock rejects clearing'
rm "$T/state/backup.lock/pid"; rmdir "$T/state/backup.lock"
echo secret > "$T/private"
ln -s "$T/private" "$T/logs/op15backup-20261120.log"
run log-clear op15backup-20261120.log > /dev/null 2>&1; code=$?
[ "$code" = 2 ] && [ "$(cat "$T/private")" = secret ]; check $? 'symlink is rejected without modifying target'
run log-clear ../config.conf > /dev/null 2>&1; code=$?
[ "$code" = 2 ]; check $? 'path traversal is rejected'
exec 8>> "$T/state/task.log"
run log-clear task > /dev/null
[ ! -s "$T/state/task.log" ]; check $? 'synthetic task log cleared'
echo future-output >&8
[ "$(cat "$T/state/task.log")" = future-output ]; check $? 'open descriptor continues into same visible file'
exec 8>&-
[ "$(cat "$T/state/task.done")" = preserved ]; check $? 'task completion metadata is preserved'
PID=$(pidof dev.op15.control); PID=${PID%% *}
if [ -n "$PID" ]; then
 OP15_BASE="$T" nsenter -t "$PID" -m -- sh "$T/bin/op15backup" log-read task 0 '' all > "$T/app-view"
 grep -q future-output "$T/app-view"; check $? 'actual App mount namespace can read through entry point'
fi
rm -rf "$T"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
