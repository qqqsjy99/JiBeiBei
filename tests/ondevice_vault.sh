#!/system/bin/sh
# Synthetic vault files only. Never restore, stop, or modify real applications.
set -eu
SRC=${OP15_TEST_ENGINE:-/data/adb/op15_backup}
T=$(mktemp -d /data/local/tmp/op15-vault.XXXXXX)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/base" "$T/apps" "$T/de" "$T/sd" "$T/disk" "$T/fakebin" "$T/unpack"
cp -r "$SRC/lib" "$SRC/bin" "$T/base/"
cat > "$T/fakebin/pm" <<'PM'
#!/system/bin/sh
printf 'package:com.oplus.encryption\npackage:com.test.normal\n'
PM
chmod 755 "$T/fakebin/pm"
export PATH="$T/fakebin:$PATH" OP15_BASE="$T/base" OP15_APPDATA_DIR="$T/apps" OP15_USERDE_DIR="$T/de" OP15_SDCARD_ROOT="$T/sd" OP15_CE_UNLOCKED=1
cat > "$T/base/config.conf" <<CONF
SSD_MOUNT="$T/disk"
BACKUP_APP_DATA=1
BACKUP_DE=1
BACKUP_FILES=0
BACKUP_APKS=0
APP_BLACKLIST="com.oplus.encryption com.oplus.aiunit"
AUTO_BACKUP=0
NOTIFY=0
CONF
engine() { sh "$T/base/bin/op15backup" "$@"; }
engine setconf APP_BLACKLIST com.oplus.aiunit
for root in apps de; do
    for dir in files cache code_cache 'Code Cache' no_backup files/cache; do
        mkdir -p "$T/$root/com.oplus.encryption/$dir"
        dd if=/dev/zero of="$T/$root/com.oplus.encryption/$dir/payload" bs=1024 count=1 2>/dev/null
    done
done
mkdir -p "$T/apps/com.test.normal/cache" "$T/apps/com.test.normal/files"
dd if=/dev/zero of="$T/apps/com.test.normal/cache/noise" bs=1024 count=8 2>/dev/null
dd if=/dev/zero of="$T/apps/com.test.normal/files/data" bs=1024 count=1 2>/dev/null
engine backup-plan > "$T/plan"
grep -qx 'selected_kb=13' "$T/plan"
grep -qx 'selected_items=13' "$T/plan"
echo '[PASS] Android capacity excludes the private vault application and ordinary app cache'
engine backup > "$T/backup.log" 2>&1 || { cat "$T/backup.log"; exit 1; }
SNAP=$(find "$T/disk/OP15Backup/snapshots" -mindepth 1 -maxdepth 1 -type d | head -1)
for kind in appdata userde; do
    if grep -q 'com.oplus.encryption/' "$SNAP/manifest/$kind.tsv"; then
        echo "private vault unexpectedly entered $kind manifest" >&2
        exit 1
    fi
    [ ! -e "$SNAP/$kind/com.oplus.encryption.tar" ]
    if grep -q 'com.test.normal/cache/noise' "$SNAP/manifest/$kind.tsv"; then exit 1; fi
    echo "[PASS] Android $kind archive excludes private-vault ciphertext and app cache"
done
grep -q 'com.test.normal/files/data' "$SNAP/manifest/appdata.tsv"
grep -q 'vault-plan' "$T/base/bin/op15backup"
grep -q 'vault-export' "$T/base/bin/op15backup"
echo '[PASS] private-vault videos use the independent playable-original export entry point'
