#!/system/bin/sh
# Copy only the two affected real apps to a private E61 test directory.
# No restore, application writes, or production-state/config changes.
SRC=${1:-/data/adb/op15_backup}
[ -n "${OP15_TEST_DISK_PARENT:-}" ] || exit 1
case "$OP15_TEST_DISK_PARENT" in /mnt/media_rw/*) ;; *) exit 1 ;; esac
T=$(mktemp -d /data/local/tmp/op15-selected.XXXXXX) || exit 1
D=$(mktemp -d "$OP15_TEST_DISK_PARENT/.op15-selected.XXXXXX") || { rm -rf "$T"; exit 1; }
trap 'rm -rf "$T" "$D"' EXIT
cp -R "$SRC/bin" "$SRC/lib" "$T/" || exit 1
mkdir -p "$T/sd"
cat > "$T/config.conf" <<EOF
SSD_MOUNT="$D"
SDCARD_ROOT="$T/sd"
APP_MODE="whitelist"
APP_WHITELIST="com.silas.omaster com.suqi8.oshin"
BACKUP_APP_DATA=1
BACKUP_DE=0
BACKUP_APKS=0
AUTO_BACKUP=0
NOTIFY=0
EOF
export OP15_BASE="$T"
PASS=0; FAIL=0
check() { if [ "$1" = 0 ]; then PASS=$((PASS+1)); echo "[PASS] $2"; else FAIL=$((FAIL+1)); echo "[FAIL] $2"; fi; }
sh "$T/bin/op15backup" backup > "$T/task.log" 2>&1
RC=$?; check "$RC" '两款真实应用受控备份完成'
if [ "$RC" = 0 ]; then
    S="$D/OP15Backup/snapshots/$(ls -1 "$D/OP15Backup/snapshots" | sort | tail -1)"
    for PKG in com.silas.omaster com.suqi8.oshin; do
        awk -F '\t' -v p="$PKG" '$2==p && $3=="backed_up" {ok=1} END {exit !ok}' "$S/scan-report-appdata.tsv"
        check "$?" "$PKG 实际应用报告为已备份"
        tar -tf "$S/appdata/$PKG.tar" > "$T/archive-list"
        check "$?" "$PKG 实际归档可读"
    done
    grep -q '^scan_warn=0$' "$S/meta.conf"; check "$?" '受控快照无应用遗漏告警'
else
    cat "$T/task.log"
fi
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" = 0 ]
