#!/system/bin/sh
# 应用数据还原差异定位
T=/data/local/tmp/op15d
SRC=/data/adb/op15_backup
export OP15_CE_UNLOCKED=1
rm -rf "$T"; mkdir -p "$T/base" "$T/disk" "$T/sd" "$T/pd" "$T/de" "$T/fakebin" "$T/apk"
cp -r "$SRC/lib" "$SRC/bin" "$T/base/"

cat > "$T/fakebin/pm" <<EOF
#!/system/bin/sh
[ "\$1" = "list" ] && echo "package:$T/apk/com.test.alpha.apk=com.test.alpha"
exit 0
EOF
chmod 755 "$T/fakebin/pm"
printf 'APK' > "$T/apk/com.test.alpha.apk"
printf 'x' > "$T/sd/f.txt"

mkdir -p "$T/pd/com.test.alpha/files" "$T/pd/com.test.alpha/shared_prefs" \
         "$T/pd/com.test.alpha/lib/arm64" "$T/pd/com.test.alpha/cache" "$T/pd/com.test.alpha/no_backup"
printf 'db\n' > "$T/pd/com.test.alpha/files/msg.db"
printf 'xml\n' > "$T/pd/com.test.alpha/shared_prefs/p.xml"
printf 'so\n' > "$T/pd/com.test.alpha/lib/arm64/libfoo.so"
printf 'cache\n' > "$T/pd/com.test.alpha/cache/c.bin"
printf 'nb\n' > "$T/pd/com.test.alpha/no_backup/nb.bin"
mkdir -p "$T/de/com.test.alpha"; printf 'de\n' > "$T/de/com.test.alpha/device.xml"

cat > "$T/base/config.conf" <<EOF
BACKUP_NAME="OP15Backup"
SSD_MOUNT="$T/disk"
SSD_VID=""
SSD_LABEL="Extreme SSD"
SDCARD_ROOT="$T/sd"
BACKUP_SCOPE="all"
EXCLUDE_DIRS="Android/data Android/obb LOST.DIR .thumbnails"
BACKUP_APP_DATA=1
APP_MODE="whitelist"
APP_WHITELIST="com.test.alpha"
APP_BLACKLIST="com.oplus.encryption"
BACKUP_DE=1
BACKUP_APKS=1
FULL_EVERY=6
KEEP_FULL=2
AUTO_BACKUP=0
NOTIFY=0
EOF

runb() {
    PATH="$T/fakebin:/system/bin" OP15_BASE="$T/base" \
    OP15_SDCARD_ROOT="$T/sd" OP15_APPDATA_DIR="$T/pd" OP15_USERDE_DIR="$T/de" \
        /system/bin/sh "$T/base/bin/op15backup" "$@"
}

echo "### 备份"
runb backup 2>&1 | tail -12

echo ""
echo "### 快照里的应用清单"
S=$(ls -1 "$T/disk/OP15Backup/snapshots" | head -1)
echo "snapshot=$S"
cat "$T/disk/OP15Backup/snapshots/$S/manifest/appdata.tsv"
echo "--- 包文件 ---"
find "$T/disk/OP15Backup/snapshots/$S" -name '*.tar*' | sed "s|$T/||"
echo "--- apks 目录 ---"
find "$T/disk/OP15Backup/snapshots/$S/apks" 2>/dev/null | sed "s|$T/||"

echo ""
echo "### 记录原始 pd"
( cd "$T/pd" && find . -type f | sort | while read -r f; do printf '%s %s\n' "${f#./}" "$(md5sum "$f" | cut -d' ' -f1)"; done ) > "$T/want.txt"
cat "$T/want.txt"

echo ""
echo "### 清空并还原"
rm -rf "$T/pd"/* "$T/pd"/.[!.]* 2>/dev/null
runb restore latest --yes 2>&1 | tail -18

echo ""
echo "### 实际 pd"
( cd "$T/pd" && find . -type f | sort | while read -r f; do printf '%s %s\n' "${f#./}" "$(md5sum "$f" | cut -d' ' -f1)"; done ) > "$T/got.txt"
cat "$T/got.txt"

echo ""
echo "### 差异（- 缺 / + 多 / ! 内容不同）"
awk 'NR==FNR{a[$1]=$2;next}{b[$1]=$2}END{
  for (k in a) { if (!(k in b)) print "-", k; else if (a[k]!=b[k]) print "!", k }
  for (k in b) if (!(k in a)) print "+", k
}' "$T/want.txt" "$T/got.txt" | sort
