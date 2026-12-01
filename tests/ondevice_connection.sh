#!/system/bin/sh
# Read-only production mount observation plus independent synthetic catalog.
SRC=${1:-/data/adb/op15_backup}
T=$(mktemp -d /data/local/tmp/op15-connect-test.XXXXXX) || exit 1
mkdir -p "$T/base" "$T/sd" "$T/apps" "$T/de" "$T/disk/微信聊天记录备份/ChatBackup/device" "$T/shim"
cp -r "$SRC/lib" "$SRC/bin" "$T/base/" || exit 1
cat > "$T/base/config.conf" <<CFG
SSD_MOUNT="$T/disk"
BACKUP_NAME="OP15Backup"
SDCARD_ROOT="$T/sd"
APPDATA_DIR="$T/apps"
USERDE_DIR="$T/de"
BACKUP_APP_DATA=0
BACKUP_DE=0
BACKUP_APKS=0
AUTO_BACKUP=0
NOTIFY=0
CFG
printf 'external marker\n' > "$T/disk/微信聊天记录备份/ChatBackup/device/backup.attr"
printf 'synthetic source\n' > "$T/sd/note"
cat > "$T/shim/du" <<SHIM
#!/system/bin/sh
echo unexpected >> "$T/du-called"
exit 1
SHIM
chmod 755 "$T/shim/du"
export OP15_BASE="$T/base"
PASS=0; FAIL=0
check() { if [ "$1" = 0 ]; then PASS=$((PASS+1)); echo "[PASS] $2"; else FAIL=$((FAIL+1)); echo "[FAIL] $2"; fi; }
sh "$T/base/bin/op15backup" connection > "$T/connection"
grep -q "^disk=$T/disk$" "$T/connection"; check $? '轻量连接检测读取挂载，不扫描负载'
PATH="$T/shim:$PATH" sh "$T/base/bin/op15backup" catalog > "$T/catalog"
grep -q 'external' "$T/catalog" && [ ! -f "$T/du-called" ]; check $? '外部微信识别不触发递归大小统计'
sh "$T/base/bin/op15backup" backup > "$T/log" 2>&1; check $? '合成快照提交'
sh "$T/base/bin/op15backup" catalog > "$T/first"
sh "$T/base/bin/op15backup" catalog > "$T/second"
cmp -s "$T/first" "$T/second"; check $? '缓存前后完整目录一致'
[ -n "$(ls "$T/base/state/catalog-index"/*/identity 2>/dev/null)" ]; check $? '已提交清单产生汇总缓存'
sh "$T/base/bin/op15backup" select dir '@root' 0 > /dev/null
sh "$T/base/bin/op15backup" catalog > "$T/third"
grep -q "$(printf 'dir\t@root\t0')" "$T/third"; check $? '使用缓存仍实时更新选择'
sh "$T/base/bin/op15backup" external-size another > /dev/null 2>&1
[ "$?" = 2 ]; check $? '显式大小统计拒绝错误卷'
# Expected VID is simply disk, not private parent path.
sh "$T/base/bin/op15backup" external-size disk > "$T/size"
grep -q 'external' "$T/size"; check $? '按需读取外部备份大小'
PATH="$T/shim:$PATH" sh "$T/base/bin/op15backup" external-size disk > /dev/null
[ "$?" != 0 ]; check $? '读取失败不发布虚假大小'
APP_PID=$(pidof dev.op15.control); APP_PID=${APP_PID%% *}
if [ -n "$APP_PID" ]; then
    nsenter -t "$APP_PID" -m -- env OP15_BASE="$T/base" sh "$T/base/bin/op15backup" volumes > "$T/app-vols"
    env OP15_BASE="$T/base" sh "$T/base/bin/op15backup" volumes > "$T/root-vols"
    cmp -s "$T/app-vols" "$T/root-vols"; check $? '真实App隔离视图与系统卷签名一致'
    if [ -d /mnt/media_rw/D817-D5ED ]; then
        grep -q '/mnt/media_rw/D817-D5ED' "$T/app-vols"; check $? 'App视图经入口正确识别已挂载E61'
    fi
fi
rm -rf "$T"
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" = 0 ]
