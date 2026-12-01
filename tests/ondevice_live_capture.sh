#!/system/bin/sh
# Synthetic live-file mutations on Android/mksh, optionally writing archives to
# a private E61 child. No real application data or production config is changed.
SRC=${1:-/data/adb/op15_backup}
T=$(mktemp -d /data/local/tmp/op15-live.XXXXXX) || exit 1
DISK="$T/disk"
if [ -n "${OP15_TEST_DISK_PARENT:-}" ]; then
    case "$OP15_TEST_DISK_PARENT" in /mnt/media_rw/*) ;; *) exit 1 ;; esac
    DISK=$(mktemp -d "$OP15_TEST_DISK_PARENT/.op15-live.XXXXXX") || exit 1
fi
mkdir -p "$T/base" "$T/sd" "$T/pd/com.aaa.trigger/files" "$T/pd/com.test.app/files" "$T/de" "$T/shim" "$DISK"
cp -R "$SRC/lib" "$SRC/bin" "$T/base/" || exit 1
cat > "$T/base/config.conf" <<EOF
SSD_MOUNT="$DISK"
SDCARD_ROOT="$T/sd"
BACKUP_APP_DATA=1
BACKUP_DE=0
BACKUP_APKS=0
APP_BLACKLIST=""
AUTO_BACKUP=0
NOTIFY=0
KEEP_FULL=1
EOF
cat > "$T/shim/pm" <<'EOF'
#!/system/bin/sh
echo package:com.aaa.trigger
echo package:com.test.app
EOF
cat > "$T/shim/stat" <<'EOF'
#!/system/bin/sh
case "$MUTATION:$*" in checkpoint:*com.test.app/files/db-wal*)
 if [ ! -f "$LIVE_WORK/checkpointed" ]; then
  touch "$LIVE_WORK/checkpointed"
  rm -f "$LIVE_WORK/pd/com.test.app/files/db-wal" "$LIVE_WORK/pd/com.test.app/files/db-shm"
 fi ;;
esac
exec /system/bin/stat "$@"
EOF
cat > "$T/shim/tar" <<'EOF'
#!/system/bin/sh
case "$*" in *appdata/com.aaa.trigger*)
 if [ "$MUTATION" = before ]; then
  printf 'fresh captured value' > "$LIVE_WORK/pd/com.test.app/files/db"
  printf 'new after global scan' > "$LIVE_WORK/pd/com.test.app/files/new"
  rm -f "$LIVE_WORK/pd/com.test.app/files/obsolete"
 fi ;;
esac
/system/bin/tar "$@" || exit $?
case "$*" in *appdata/com.test.app*)
 echo attempt >> "$LIVE_WORK/attempts"
 case "$MUTATION" in
  once) if [ ! -f "$LIVE_WORK/mutated" ]; then
         touch "$LIVE_WORK/mutated"
         printf 'changed once and captured on retry' > "$LIVE_WORK/pd/com.test.app/files/db"
        fi ;;
  always) printf x >> "$LIVE_WORK/pd/com.test.app/files/db" ;;
 esac ;;
esac
EOF
chmod 755 "$T/shim/pm" "$T/shim/tar" "$T/shim/stat"
export PATH="$T/shim:/system/bin:/system/xbin" LIVE_WORK="$T"
export OP15_BASE="$T/base" OP15_APPDATA_DIR="$T/pd" OP15_USERDE_DIR="$T/de" OP15_CE_UNLOCKED=1
PASS=0; FAIL=0
check() { if [ "$1" = 0 ]; then PASS=$((PASS+1)); echo "[PASS] $2"; else FAIL=$((FAIL+1)); echo "[FAIL] $2"; fi; }
run() { /system/bin/sh "$T/base/bin/op15backup" "$@" > "$T/task.log" 2>&1; }
latest() { ls -1 "$DISK/OP15Backup/snapshots" | sort | tail -1; }
printf initial > "$T/pd/com.aaa.trigger/files/value"
printf 'original application state' > "$T/pd/com.test.app/files/db"
printf obsolete > "$T/pd/com.test.app/files/obsolete"
printf pending > "$T/pd/com.test.app/files/db-wal"
printf shared > "$T/pd/com.test.app/files/db-shm"
MUTATION=checkpoint; export MUTATION
run backup; check "$?" '数据库检查点轮转后建立合成数据基线'
[ -f "$T/checkpointed" ]; check "$?" 'find 与 stat 之间实际触发 WAL/SHM 消失'
grep -q '重新读取 1 个应用' "$T/task.log"; check "$?" '仅重读受影响应用'
S="$DISK/OP15Backup/snapshots/$(latest)"
grep -q 'com.test.app/files/db' "$S/manifest/appdata.tsv"; check "$?" '数据库本体保留在完整清单中'
MUTATION=none
printf 'valid pending transaction' > "$T/pd/com.test.app/files/db-wal"
run backup; check "$?" '稳定 WAL 正常进入增量'
S="$DISK/OP15Backup/snapshots/$(latest)"
grep -q 'com.test.app/files/db-wal' "$S/manifest/appdata.tsv"; check "$?" '未使用 WAL 排除规则'
[ "$(/system/bin/tar -xOf "$S/appdata/com.test.app.tar" com.test.app/files/db-wal)" = 'valid pending transaction' ]; check "$?" 'WAL 事务内容实际进入归档'
printf changed > "$T/pd/com.aaa.trigger/files/value"
printf 'initial scan version' > "$T/pd/com.test.app/files/db"
MUTATION=before
run backup; check "$?" '打包前变化以新清单正确创建增量'
S="$DISK/OP15Backup/snapshots/$(latest)"
grep -q 'com.test.app/files/new' "$S/manifest/appdata.tsv"; check "$?" '新文件进入最终清单'
grep -q 'com.test.app/files/obsolete' "$S/deleted/appdata.txt"; check "$?" '删除记录按刷新后的清单更新'
[ "$(/system/bin/tar -xOf "$S/appdata/com.test.app.tar" com.test.app/files/db)" = 'fresh captured value' ]; check "$?" '归档负载匹配刷新后的数据'
rm -f "$T/attempts"
MUTATION=once
run backup --full; check "$?" '打包中一次变化在有界重试后成功'
[ "$(wc -l < "$T/attempts" | tr -d ' ')" = 2 ]; check "$?" '一次变化仅执行两次捕获'
S="$DISK/OP15Backup/snapshots/$(latest)"
RETRIED=$(
    for archive in "$S/appdata/com.test.app.tar" "$S/appdata/com.test.app".capture-*.tar; do
        [ -e "$archive" ] || continue
        value=$(/system/bin/tar -xOf "$archive" com.test.app/files/db 2>/dev/null)
        [ -n "$value" ] && printf '%s\n' "$value"
    done | tail -1
)
[ "$RETRIED" = 'changed once and captured on retry' ]; check "$?" '重试归档包含新值'
printf 'device value before restore' > "$T/pd/com.test.app/files/db"
run restore latest --app com.test.app --yes; check "$?" '重试时间点按链恢复成功'
[ "$(cat "$T/pd/com.test.app/files/db")" = 'changed once and captured on retry' ]
check "$?" '恢复叠加 capture 归档后得到重试新值'
PREVIOUS="$S"
cp "$S/manifest/appdata.tsv" "$T/previous.tsv"
rm -f "$T/attempts"
MUTATION=always
printf 'new active value before incremental capture' > "$T/pd/com.test.app/files/db"
run backup; RC=$?
[ "$RC" = 6 ]; check "$?" '增量持续变化明确返回遗漏告警'
S="$DISK/OP15Backup/snapshots/$(latest)"
cmp -s "$T/previous.tsv" "$S/manifest/appdata.tsv"; check "$?" '失败增量完整保留上次已保存清单'
[ ! -f "$S/appdata/com.test.app.tar" ]; check "$?" '失败的新归档不进入快照'
if grep -q 'com.test.app/' "$S/deleted/appdata.txt"; then check 1 '失败不产生应用删除记录'; else check 0 '失败不产生应用删除记录'; fi
if grep -q 'com.test.app/' "$S/changes.tsv"; then check 1 '失败不伪造新增更新或删除'; else check 0 '失败不伪造新增更新或删除'; fi
awk -F '\t' -v source="${PREVIOUS##*/}" '$2=="com.test.app" && $3=="pack_failed" && $4>0 && $5==source {ok=1} END{exit !ok}' "$S/scan-report-appdata.tsv"
check "$?" '失败报告记录旧版本来源及保留文件数'
[ "$(wc -l < "$T/attempts" | tr -d ' ')" = 3 ]; check "$?" '失败增量严格限制三次捕获'
MUTATION=none
run backup; check "$?" '恢复稳定后下次增量补齐成功'
S="$DISK/OP15Backup/snapshots/$(latest)"
[ "$(/system/bin/tar -xOf "$S/appdata/com.test.app.tar" com.test.app/files/db)" = "$(cat "$T/pd/com.test.app/files/db")" ]; check "$?" '补齐归档实际保存最新合成内容'
OLD="$S"
rm -f "$T/attempts"
MUTATION=always
run backup --full; RC=$?
[ "$RC" = 6 ]; check "$?" '持续变化返回遗漏告警 6'
[ "$(wc -l < "$T/attempts" | tr -d ' ')" = 3 ]; check "$?" '持续变化也只尝试三次'
[ -d "$OLD" ]; check "$?" '有遗漏时保留旧链'
S="$DISK/OP15Backup/snapshots/$(latest)"
grep -Eq 'pack_failed|partial' "$S/scan-report-appdata.tsv"; check "$?" '失败包进入逐应用报告'
grep -q 'com.test.app/files/db' "$T/base/logs/"source-changes-*.log; check "$?" '指纹差异保存具体变化路径'
if grep -q 'changed once and captured on retry' "$T/base/logs/"source-changes-*.log; then check 1 '诊断不包含应用文件内容'; else check 0 '诊断不包含应用文件内容'; fi
if [ "$FAIL" != 0 ]; then cat "$T/task.log"; fi
case "$DISK" in "$OP15_TEST_DISK_PARENT"/.op15-live.*) rm -rf "$DISK" ;; esac
rm -rf "$T"
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" = 0 ]
