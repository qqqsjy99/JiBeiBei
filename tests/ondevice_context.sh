#!/system/bin/sh
# Regression of real Android app mount isolation. Run as root with the app
# open. Only this app's data is copied to a private temporary test disk. No real
# snapshot, restore, production config or other app's data is modified.
# Optional argument: candidate engine directory (defaults to installed engine).
SRC=${1:-/data/adb/op15_backup}
APP_PID=$(pidof dev.op15.control)
APP_PID=${APP_PID%% *}
[ -n "$APP_PID" ] || { echo '[FAIL] 请先打开机备备'; exit 1; }
[ -f "$SRC/lib/environment.sh" ] || { echo '[FAIL] 引擎缺少挂载环境修复'; exit 1; }
T=$(mktemp -d /data/local/tmp/op15-context.XXXXXX) || exit 1
PASS=0
FAIL=0
ok() { PASS=$((PASS+1)); echo "[PASS] $*"; }
no() { FAIL=$((FAIL+1)); echo "[FAIL] $*"; }
cp -R "$SRC/lib" "$SRC/bin" "$T/" || exit 1
printf 'BACKUP_APP_DATA=1\nBACKUP_DE=1\nAUTO_BACKUP=0\nNOTIFY=0\n' > "$T/config.conf"
mkdir -p "$T/logs"
LOG_TEST="$T/logs/op15backup-$(date +%Y%m%d).log"
OP15_BASE="$T" /system/bin/sh -c '. "$OP15_BASE/lib/common.sh"; log LOG_DEDUP_DIRECT' 2>> "$LOG_TEST"
[ "$(grep -c LOG_DEDUP_DIRECT "$LOG_TEST")" = 1 ] && ok '自动备份重定向到日志时只写一行' || no '自动备份日志仍然重复'
ln -s "$LOG_TEST" "$T/log-alias"
OP15_BASE="$T" /system/bin/sh -c '. "$OP15_BASE/lib/common.sh"; log LOG_DEDUP_ALIAS' 2>> "$T/log-alias"
[ "$(grep -c LOG_DEDUP_ALIAS "$LOG_TEST")" = 1 ] && ok '日志通过符号链接重定向时只写一行' || no '日志别名仍然重复'
echo "app_namespace=$(readlink /proc/$APP_PID/ns/mnt)"
echo "system_namespace=$(readlink /proc/1/ns/mnt)"
nsenter -t "$APP_PID" -m -- /system/bin/sh -c '
    echo "isolated_ce=$(ls -1 /data/data | wc -l)"
    echo "isolated_de=$(ls -1 /data/user_de/0 | wc -l)"
'

# Calls begin in the app's view and must normalize themselves, as actual UI
# commands do. For the worker the ACK, lock, log and done all stay in T.
OP15_BASE="$T" nsenter -t "$APP_PID" -m -- /system/bin/sh "$T/bin/op15backup" preflight > "$T/direct.log" 2>&1
[ "$?" = 0 ] && ok 'App 挂载环境下直接预检通过' || no '直接预检失败'
cat "$T/direct.log"
OP15_BASE="$SRC" nsenter -t "$APP_PID" -m -- /system/bin/sh "$SRC/bin/op15backup" preflight > "$T/deployed.log" 2>&1
[ "$?" = 0 ] && ok '实际引擎状态目录下的预检通过' || { no '实际引擎目录预检失败'; cat "$T/deployed.log"; }
OP15_BASE="$T" nsenter -t "$APP_PID" -m -- /system/bin/sh "$T/bin/op15bg" preflight > "$T/start.log" 2>&1
[ "$?" = 0 ] && ok 'App 挂载环境下后台任务确认启动' || no '后台任务未能启动'
i=0
while [ ! -s "$T/state/task.done" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done
[ "$(cat "$T/state/task.done" 2>/dev/null)" = 0 ] && ok '后台预检完成 rc=0' || no '后台预检未完成/失败'
grep -q '访问范围检查通过' "$T/state/task.log" && ok '后台进程访问范围检查通过' || no '后台仍受挂载隔离'
cat "$T/state/task.log"
[ ! -d "$T/state/backup.lock" ] && ok '后台完成后释放任务锁' || no '后台任务锁残留'
if [ ! -d "$T/state/backup.lock" ]; then
    mkdir -p "$T/disk" "$T/sd"
    cat >> "$T/config.conf" <<EOF
SSD_MOUNT="$T/disk"
SDCARD_ROOT="$T/sd"
APP_MODE="whitelist"
APP_WHITELIST="dev.op15.control"
BACKUP_APKS=0
EOF
    OP15_BASE="$T" nsenter -t "$APP_PID" -m -- /system/bin/sh "$T/bin/op15bg" backup > "$T/start-backup.log" 2>&1
    [ "$?" = 0 ] && ok 'App 挂载环境下启动真实应用目录扫描与打包' || no '应用数据测试任务未启动'
    i=0
    while [ ! -s "$T/state/task.done" ] && [ "$i" -lt 900 ]; do sleep 0.1; i=$((i+1)); done
    [ "$(cat "$T/state/task.done" 2>/dev/null)" = 0 ] && ok '真实应用数据受控备份完成 rc=0' || { no '真实应用数据受控备份失败'; tail -20 "$T/state/task.log"; }
    if grep -q 'dev.op15.control/' "$T/disk/OP15Backup/snapshots/"*/manifest/appdata.tsv 2>/dev/null; then
        ok '真实应用数据已进入临时测试快照清单'
    else
        no '临时测试快照未包含真实应用数据'
    fi
fi
if [ ! -d "$T/state/backup.lock" ]; then
    rm -rf "$T"
    [ ! -d "$T" ] && ok '测试配置与结果清理完成' || no '测试目录清理失败'
else
    echo "保留诊断目录：$T"
fi
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" = 0 ]
