#!/system/bin/sh
# Synthetic data only. Never touches real snapshots, applications or configuration.
SRC=${1:-/data/adb/op15_backup}
T=$(mktemp -d /data/local/tmp/op15-capacity-test.XXXXXX) || exit 1
mkdir -p "$T/base" "$T/sd/other" "$T/disk" "$T/apps" "$T/de"
cp -r "$SRC/lib" "$SRC/bin" "$T/base/" || exit 1
cat > "$T/base/config.conf" <<CFG
SSD_MOUNT="$T/disk"
BACKUP_NAME="OP15Backup"
SDCARD_ROOT="$T/sd"
APPDATA_DIR="$T/apps"
USERDE_DIR="$T/de"
BACKUP_FILES=1
BACKUP_APP_DATA=0
BACKUP_APKS=0
BACKUP_DE=0
FULL_EVERY=6
KEEP_FULL=2
AUTO_BACKUP=0
NOTIFY=0
CFG
export OP15_BASE="$T/base"
bk() { sh "$T/base/bin/op15backup" "$@"; }
PASS=0; FAIL=0
check() { if [ "$1" = 0 ]; then PASS=$((PASS+1)); echo "[PASS] $2"; else FAIL=$((FAIL+1)); echo "[FAIL] $2"; fi; }
value() { sed -n "s/^$1=//p" "$T/plan"; }
dd if=/dev/zero of="$T/sd/note" bs=1024 count=4 2>/dev/null
dd if=/dev/zero of="$T/sd/other/keep" bs=1024 count=8 2>/dev/null
bk backup-plan > "$T/plan"; check $? 'Android只读容量扫描成功'
[ "$(value selected_kb)" = 12 ] && [ "$(value pending_kb)" = 12 ]; check $? '首次所选和待写入均12KiB'
[ ! -e "$T/disk/OP15Backup" ] && [ ! -e "$T/base/state/progress" ]; check $? '扫描不创建快照或任务进度'
bk backup > "$T/backup-log" 2>&1; check $? '合成数据备份提交'
cp "$T/base/state/progress" "$T/old-progress"
bk backup-plan > "$T/plan"
[ "$(value matched_kb)" = 12 ] && [ "$(value pending_kb)" = 0 ]; check $? '未变化内容复用12KiB，无待更新'
cmp -s "$T/old-progress" "$T/base/state/progress"; check $? '只读扫描不改写终态'
dd if=/dev/zero of="$T/sd/note" bs=1024 count=5 2>/dev/null
bk backup-plan > "$T/plan"
[ "$(value selected_kb)" = 13 ] && [ "$(value matched_kb)" = 8 ] && [ "$(value pending_kb)" = 5 ]; check $? '新增变化与已备份量分开'
bk select dir other 0 > /dev/null
bk backup-plan > "$T/plan"
[ "$(value selected_kb)" = 5 ] && [ "$(value matched_kb)" = 0 ]; check $? '未选的历史内容不算已完成'
rm "$T/sd/note"
bk backup-plan > "$T/plan"
[ "$(value selected_items)" = 0 ]; check $? '源文件删除不当作待写入数据'
# Direct progress API checks mksh arithmetic and ETA, isolated in this test base.
. "$T/base/lib/common.sh"
prog_init 0 test; prog_backup_plan 1 0 1 0
_prog_put "$STATE/.prog.bytes-plan" 200000000
prog_source_cur 100000000
prog_publish 100000000 10000 running
[ "$(sed -n 's/^eta=//p' "$PROG")" = 10000 ] && [ "$(sed -n 's/^pc=//p' "$PROG")" = 50 ]; check $? '190GiB量级总体进度和剩余时间无溢出'
prog_scan 1; prog_publish 100000000 10000 running
grep -q '^eta=0$' "$PROG"; check $? '复查中不使用写入速度估时'
prog_scan 0; prog_source_cur 0; prog_publish 0 10000 running
grep -q '^processed=0$' "$PROG" && grep -q '^pc=50$' "$PROG"; check $? '丢弃失败归档不计处理量，百分比不回退'
prog_source_commit 200000000; _prog_put "$STATE/.prog.committed" 1; prog_finish done
grep -q '^pc=100$' "$PROG" && grep -q '^processed=200000000$' "$PROG"; check $? '处理量保留并仅在提交后100%'
rm -rf "$T"
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" = 0 ]
