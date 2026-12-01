#!/system/bin/sh
# Synthetic blocking traversal only; verify real Android timeout and process cleanup.
SRC=${1:-/data/adb/op15_backup}
T=$(mktemp -d /data/local/tmp/op15-deadline-test.XXXXXX) || exit 1
mkdir -p "$T/base" "$T/sd" "$T/disk" "$T/shim"
cp -r "$SRC/lib" "$SRC/bin" "$T/base/" || exit 1
cat > "$T/base/config.conf" <<CFG
SSD_MOUNT="$T/disk"
BACKUP_NAME="OP15Backup"
SDCARD_ROOT="$T/sd"
BACKUP_FILES=1
BACKUP_APP_DATA=0
BACKUP_APKS=0
BACKUP_DE=0
AUTO_BACKUP=0
NOTIFY=0
CFG
cat > "$T/shim/find" <<SHIM
#!/system/bin/sh
if [ "\$1" = "$T/sd" ]; then
    sleep 180 &
    echo \$! > "$T/sleeper"
    wait
    exit 1
fi
exec /system/bin/find "\$@"
SHIM
chmod 755 "$T/shim/find"
start=$(date +%s)
PATH="$T/shim:$PATH" OP15_BASE="$T/base" sh "$T/base/bin/op15backup" backup-plan > "$T/result" 2>&1
rc=$?; elapsed=$(($(date +%s)-start))
cat "$T/result"
fail=0
if [ "$rc" = 124 ] && [ "$elapsed" -le 58 ]; then echo "[PASS] blocked scan bounded: ${elapsed}s rc=$rc"; else echo "[FAIL] deadline ${elapsed}s rc=$rc"; fail=1; fi
if grep -q '^selected_kb=' "$T/result"; then echo '[FAIL] partial result published'; fail=1; else echo '[PASS] no fake success'; fi
if [ -f "$T/sleeper" ] && kill -0 "$(cat "$T/sleeper")" 2>/dev/null; then echo '[FAIL] descendant still running'; fail=1; else echo '[PASS] descendant terminated'; fi
set -- "$T/base/state"/.capacity.*
if [ -e "$1" ]; then echo '[FAIL] private scan state leaked'; fail=1; else echo '[PASS] private scan state cleaned'; fi
rm -rf "$T"
exit "$fail"
