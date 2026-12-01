#!/system/bin/sh
# Synthetic filenames matching confirmed Umeng telemetry on this phone.
# Only private fake application data and a private optional E61 child are used.
SRC=${1:-/data/adb/op15_backup}
T=$(mktemp -d /data/local/tmp/op15-telemetry.XXXXXX) || exit 1
DISK="$T/disk"
if [ -n "${OP15_TEST_DISK_PARENT:-}" ]; then
    case "$OP15_TEST_DISK_PARENT" in /mnt/media_rw/*) ;; *) exit 1 ;; esac
    DISK=$(mktemp -d "$OP15_TEST_DISK_PARENT/.op15-telemetry.XXXXXX") || exit 1
fi
mkdir -p "$T/base" "$T/sd" "$T/pd" "$T/de" "$T/shim" "$DISK"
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
echo package:com.test.app
echo package:com.silas.omaster
echo package:com.suqi8.oshin
EOF
chmod 755 "$T/shim/pm"
export PATH="$T/shim:/system/bin:/system/xbin" OP15_BASE="$T/base"
export OP15_APPDATA_DIR="$T/pd" OP15_USERDE_DIR="$T/de" OP15_CE_UNLOCKED=1
for PKG in com.silas.omaster com.suqi8.oshin; do
    mkdir -p "$T/pd/$PKG/files/.envelope" "$T/pd/$PKG/files/.envelope-backup" "$T/pd/$PKG/databases"
    printf fixture > "$T/pd/$PKG/files/.envelope/statistics==
.log"
    printf database > "$T/pd/$PKG/databases/valuable.db"
    printf personal > "$T/pd/$PKG/files/.envelope-backup/user.txt"
done
mkdir -p "$T/pd/com.test.app/files/.envelope"
printf preserved > "$T/pd/com.test.app/files/.envelope/preserved"
PASS=0; FAIL=0
check() { if [ "$1" = 0 ]; then PASS=$((PASS+1)); echo "[PASS] $2"; else FAIL=$((FAIL+1)); echo "[FAIL] $2"; fi; }
for MODE in all whitelist; do
    printf '\nAPP_MODE="%s"\nAPP_WHITELIST="com.test.app com.silas.omaster com.suqi8.oshin"\n' "$MODE" >> "$T/base/config.conf"
    sh "$T/base/bin/op15backup" backup --full > "$T/task.log" 2>&1
    RC=$?; check "$RC" "$MODE: 含换行统计缓存不阻断应用备份"
    [ "$RC" = 0 ] || { cat "$T/task.log"; continue; }
    S="$DISK/OP15Backup/snapshots/$(ls -1 "$DISK/OP15Backup/snapshots" | sort | tail -1)"
    ! grep -q statistics "$S/manifest/appdata.tsv"; check "$?" "$MODE: 精确统计缓存未进入清单"
    grep -q com.test.app/files/.envelope/preserved "$S/manifest/appdata.tsv"; check "$?" "$MODE: 其他包的同名目录保留"
    for PKG in com.silas.omaster com.suqi8.oshin; do
        [ "$(tar -xOf "$S/appdata/$PKG.tar" "$PKG/databases/valuable.db")" = database ]; check "$?" "$MODE: $PKG 数据库实际进入归档"
        [ "$(tar -xOf "$S/appdata/$PKG.tar" "$PKG/files/.envelope-backup/user.txt")" = personal ]; check "$?" "$MODE: $PKG 相邻用户目录保留"
        grep -q "$PKG/files/.envelope" "$S/meta.conf"; check "$?" "$MODE: $PKG 排除策略留档"
    done
done
case "$DISK" in "$OP15_TEST_DISK_PARENT"/.op15-telemetry.*) rm -rf "$DISK" ;; esac
rm -rf "$T"
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" = 0 ]
