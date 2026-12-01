#!/system/bin/sh
# OP15 一键备份 - 真机沙箱 E2E
# 用假硬盘 + 假应用目录跑完整流程，完全不碰真实数据
# 用法: su -c sh /data/local/tmp/ondevice_e2e.sh

T=/data/local/tmp/op15-selection-test
SRC=${OP15_TEST_ENGINE:-/data/adb/op15_backup}
# Optional: put only synthetic backup archives on the attached disk. Sources,
# restored files, fake package manager and engine state remain in /data/local/tmp.
# Always allocate a fresh private child; never use the real OP15Backup directory.
EXTERNAL_DISK=""
EXC_SD="Android/data Android/obb LOST.DIR .thumbnails DCIM/.thumbnails .trash .recycle"
EXC_PD="com.oplus.encryption"
PASS=0
FAIL=0

ok() { PASS=$((PASS+1)); echo "  [PASS] $*"; }
no() { FAIL=$((FAIL+1)); echo "  [FAIL] $*"; }
hdr() { echo ""; echo "== $* =="; }

mkcfg() {  # <配置文件> <硬盘目录>
    cat > "$1" <<EOF
BACKUP_NAME="OP15Backup"
SSD_MOUNT="$2"
SSD_VID=""
SSD_LABEL="Extreme SSD"
SDCARD_ROOT="$T/sd"
BACKUP_SCOPE="all"
INCLUDE_DIRS="DCIM Pictures Movies Download Documents Music"
EXCLUDE_DIRS="$EXC_SD"
BACKUP_APP_DATA=1
APP_MODE="whitelist"
APP_WHITELIST="com.test.alpha com.test.beta"
APP_BLACKLIST="com.oplus.encryption com.oplus.aiunit com.oplus.wallpapers"
BACKUP_DE=1
BACKUP_APKS=1
FULL_EVERY=6
KEEP_FULL=2
SPLIT_SIZE="3000m"
AUTO_BACKUP=0
WATCH_INTERVAL=12
BATTERY_MIN=15
BOOT_DELAY=60
NOTIFY=0
LOG_KEEP=20
RESTORE_VERIFY_OWNER=1
EOF
}

setup() {
    rm -rf "$T"
    mkdir -p "$T/base" "$T/disk" "$T/sd" "$T/pd" "$T/de" "$T/apk" "$T/fakebin"
    if [ -n "${OP15_TEST_DISK_PARENT:-}" ]; then
        case "$OP15_TEST_DISK_PARENT" in /mnt/media_rw/*) ;; *) echo '测试盘必须位于 /mnt/media_rw'; return 1 ;; esac
        [ -d "$OP15_TEST_DISK_PARENT" ] || return 1
        EXTERNAL_DISK=$(mktemp -d "$OP15_TEST_DISK_PARENT/.op15-e2e.XXXXXX") || return 1
        mkdir -p "$EXTERNAL_DISK/disk" "$EXTERNAL_DISK/disk2" || return 1
        rmdir "$T/disk" && ln -s "$EXTERNAL_DISK/disk" "$T/disk" || return 1
    fi
    cp -r "$SRC/lib" "$SRC/bin" "$T/base/" || return 1
    # The real APK/module deployer commits VERSION last. The sandbox copies the
    # engine directly, so create the same marker for doctor/deployment checks.
    sed -n 's/^MODVER="\([^"]*\)"/\1/p' "$SRC/lib/common.sh" | head -1 > "$T/base/VERSION"

    # 假 pm：输出格式必须和真机一致，否则 is_installed 之类的判定会失真
    #   pm list packages        -> package:<pkg>
    #   pm list packages -f     -> package:<路径>=<pkg>
    #   pm list packages -U     -> package:<pkg> uid:<n>
    #   pm path <pkg>           -> package:<路径>
    cat > "$T/fakebin/pm" <<EOF
#!/system/bin/sh
APKD=$T/apk
PKGS="com.test.alpha com.test.beta"
if [ "\$1" = "path" ]; then
    echo "package:\$APKD/\$2.apk"
    exit 0
fi
[ "\$1" = "list" ] && [ "\$2" = "packages" ] || exit 0
shift 2
hasf=0; hasu=0; filter=""
for a in "\$@"; do
    case "\$a" in
        -f) hasf=1 ;;
        -U) hasu=1 ;;
        -*) ;;
        *) filter="\$a" ;;
    esac
done
for p in \$PKGS; do
    if [ -n "\$filter" ]; then
        case "\$p" in *"\$filter"*) ;; *) continue ;; esac
    fi
    if [ "\$hasu" = "1" ]; then
        echo "package:\$p uid:10123"
    elif [ "\$hasf" = "1" ]; then
        echo "package:\$APKD/\$p.apk=\$p"
    else
        echo "package:\$p"
    fi
done
exit 0
EOF
    chmod 755 "$T/fakebin/pm"
    printf 'PKG-ALPHA-APK' > "$T/apk/com.test.alpha.apk"
    printf 'PKG-BETA-APK-0123' > "$T/apk/com.test.beta.apk"

    mkdir -p "$T/sd/DCIM/Camera" "$T/sd/Movies" "$T/sd/Download" "$T/sd/Documents"
    mkdir -p "$T/sd/Android/data/com.foo.cache" "$T/sd/LOST.DIR" "$T/sd/DCIM/.thumbnails"
    dd if=/dev/zero of="$T/sd/DCIM/Camera/IMG_0001.jpg" bs=1024 count=64 2>/dev/null
    printf 'hello-cn\n' > "$T/sd/DCIM/Camera/中文 空格 截图.jpg"
    dd if=/dev/urandom of="$T/sd/Movies/clip.mp4" bs=1024 count=96 2>/dev/null
    printf 'report-body\n' > "$T/sd/Documents/报告 2026.txt"
    printf 'cache\n' > "$T/sd/Android/data/com.foo.cache/c.bin"
    printf 'lost\n'  > "$T/sd/LOST.DIR/junk"
    printf 'thumb\n' > "$T/sd/DCIM/.thumbnails/t.jpg"

    mkdir -p "$T/pd/com.test.alpha/files" "$T/pd/com.test.alpha/shared_prefs" "$T/pd/com.test.alpha/lib/arm64"
    mkdir -p "$T/pd/com.test.alpha/cache" "$T/pd/com.test.beta/files"
    mkdir -p "$T/pd/com.oplus.encryption/box"
    printf 'alpha-db\n' > "$T/pd/com.test.alpha/files/msg.db"
    printf '<map/>\n'   > "$T/pd/com.test.alpha/shared_prefs/p.xml"
    printf 'so\n'       > "$T/pd/com.test.alpha/lib/arm64/libfoo.so"
    printf 'cache\n'    > "$T/pd/com.test.alpha/cache/c.bin"
    printf 'beta-db\n'  > "$T/pd/com.test.beta/files/b.db"
    dd if=/dev/zero of="$T/pd/com.oplus.encryption/box/enc.bin" bs=1024 count=512 2>/dev/null

    mkdir -p "$T/de/com.test.alpha"
    printf 'de-xml\n' > "$T/de/com.test.alpha/device.xml"

    mkcfg "$T/base/config.conf" "$T/disk"
    return 0
}

run() {  # 沙箱环境执行
    PATH="$T/fakebin:/system/bin:/system/xbin" \
    OP15_BASE="$T/base" OP15_CE_UNLOCKED=1 \
    OP15_SDCARD_ROOT="$T/sd" OP15_APPDATA_DIR="$T/pd" OP15_USERDE_DIR="$T/de" \
        /system/bin/sh "$T/base/bin/op15backup" "$@"
}

tree_md5() {  # <目录> <要排除的相对前缀列表>
    _dir="$1"; _exc="$2"
    [ -d "$_dir" ] || { echo MISSING; return; }
    ( cd "$_dir" && find . -type f 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do
        _rel="${f#./}"
        _skip=0
        for _e in $_exc; do case "$_rel" in "$_e"/*) _skip=1 ;; esac; done
        case "/$_rel/" in */cache/*|*/code_cache/*|*/no_backup/*) _skip=1 ;; esac
        [ "$_skip" = "1" ] && continue
        printf '%s ' "$f"
        md5sum "$f" 2>/dev/null | cut -d' ' -f1
      done ) | md5sum | cut -d' ' -f1
}

snaps() { ls -1 "$T/disk/OP15Backup/snapshots" 2>/dev/null | grep -c . ; }
snap1() { ls -1 "$T/disk/OP15Backup/snapshots" 2>/dev/null | sort | head -1; }

# ---------------------------------------------------------------- 开跑
setup || exit 1
SD="$T/disk/OP15Backup/snapshots"
latest() { ls -1 "$SD" | grep -v '^\.' | sort | tail -1; }
assert() { if "$@"; then ok "$*"; else no "$*"; fi; }
run backup > "$T/task.log" 2>&1
assert test "$?" = 0
S1=$(latest)
cp "$SD/$S1/manifest/appdata.tsv" "$T/before-apps"
cp "$SD/$S1/manifest/userde.tsv" "$T/before-de"
run select data com.test.alpha 0
printf 'changed and intentionally unselected' > "$T/pd/com.test.alpha/files/msg.db"
printf 'changed DE but not selected' > "$T/de/com.test.alpha/device.xml"
run select dir DCIM 0
cp "$SD/$S1/manifest/sdcard.tsv" "$T/before-files"
rm "$T/sd/DCIM/Camera/IMG_0001.jpg"
run backup > "$T/task.log" 2>&1
assert test "$?" = 0
S2=$(latest)
sort "$T/before-apps" > "$T/old-sorted"; sort "$SD/$S2/manifest/appdata.tsv" > "$T/new-sorted"
assert cmp -s "$T/old-sorted" "$T/new-sorted"
assert cmp -s "$T/before-de" "$SD/$S2/manifest/userde.tsv"
sort "$T/before-files" > "$T/old-sorted"; sort "$SD/$S2/manifest/sdcard.tsv" > "$T/new-sorted"
assert cmp -s "$T/old-sorted" "$T/new-sorted"
assert test ! -f "$SD/$S2/deleted/sdcard.txt"
assert test ! -f "$SD/$S2/deleted/appdata.txt"
assert test ! -f "$SD/$S2/appdata/com.test.alpha.tar"
run select data com.test.alpha 1
run select dir DCIM 1
run backup > "$T/task.log" 2>&1
assert test "$?" = 0
S3=$(latest)
assert test -f "$SD/$S3/appdata/com.test.alpha.tar"
assert grep -q 'DCIM/Camera/IMG_0001.jpg' "$SD/$S3/deleted/sdcard.txt"
# Literal directory matching must handle punctuation and shell metacharacters.
mkdir -p "$T/sd/Family [1] (new)"
printf photo > "$T/sd/Family [1] (new)/p.jpg"
run select dir 'Family [1] (new)' 0
run backup > "$T/task.log" 2>&1
assert test "$?" = 0
S4=$(latest)
if grep -Fq 'Family [1] (new)' "$SD/$S4/manifest/sdcard.tsv"; then no 'literal directory excluded'; else ok 'literal directory excluded'; fi
# External backup recognition is additive and must not block native WeChat data.
mkdir -p "$T/disk/微信聊天记录备份/ChatBackup/account"
printf header > "$T/disk/微信聊天记录备份/ChatBackup/account/backup.attr"
run backup-review > "$T/review" 2>&1
assert test "$?" = 0
run external-policy disk external
assert test "$?" = 0
run backup-review
assert test "$?" = 0
run catalog > "$T/catalog"
assert test "$?" = 0
assert grep -q '^external' "$T/catalog"
assert grep -q '^dir' "$T/catalog"
assert test "$(cat "$T/disk/微信聊天记录备份/ChatBackup/account/backup.attr")" = header
# A selected synthetic-app restore still works through inherited snapshots.
printf 'damaged fixture' > "$T/pd/com.test.alpha/files/msg.db"
run restore "$S3" --app com.test.alpha --yes > "$T/restore.log" 2>&1
assert test "$?" = 0
assert test "$(cat "$T/pd/com.test.alpha/files/msg.db")" = 'changed and intentionally unselected'
cat "$T/task.log" | tail -5
rm -rf "$T"
if [ -n "$EXTERNAL_DISK" ]; then
    case "$EXTERNAL_DISK" in "$OP15_TEST_DISK_PARENT"/.op15-e2e.*) rm -rf "$EXTERNAL_DISK" ;; esac
fi
echo "通过 $PASS 项，失败 $FAIL 项"
exit "$FAIL"
