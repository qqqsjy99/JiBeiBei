#!/bin/bash
# ================================================================
# OP15 备份模块 · 端到端测试
# ----------------------------------------------------------------
# 在本机（macOS/Linux）用假数据把「全量备份 → 增量备份 → 链式还原」
# 整条链路真跑一遍，验证：
#   1. 首次是全量，之后是增量
#   2. 增量包里只有变化的文件（不是整包重打）
#   3. 删除动作被记进 deleted/
#   4. 缓存目录、黑名单应用被排除
#   5. 还原按链顺序重放，结果与备份时逐字节一致
#
# 依赖 tests/shim/stat（macOS 没有 GNU stat -c）。
# 用法：bash tests/run_e2e.sh
# ================================================================
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$HERE/.." && pwd)/op15backup
WORK=/tmp/op15e2e
PASS=0
FAIL=0

green() { printf '\033[32m%s\033[0m' "$1"; }
red()   { printf '\033[31m%s\033[0m' "$1"; }

ok()  { PASS=$((PASS + 1)); printf '  %s %s\n' "$(green ✓)" "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  %s %s\n' "$(red ✗)" "$1"; }

assert_eq() {  # <说明> <实际> <期望>
    if [ "$2" = "$3" ]; then
        ok "$1"
    else
        bad "$1  （期望 [$3]，实际 [$2]）"
    fi
}

assert_file() {  # <说明> <路径>
    if [ -f "$2" ]; then ok "$1"; else bad "$1  （找不到 $2）"; fi
}

assert_no_file() {  # <说明> <路径>
    if [ -e "$2" ]; then bad "$1  （不该存在：$2）"; else ok "$1"; fi
}

md5of() {
    if command -v md5 >/dev/null 2>&1; then md5 -q "$1"; else md5sum "$1" | cut -d' ' -f1; fi
}

# ----------------------------------------------------------------
# 0. 准备
# ----------------------------------------------------------------
echo "→ 准备测试环境 $WORK"
rm -rf "$WORK"
mkdir -p "$WORK"/{shim,ssd,sd,data,userde}
mkdir -p "$WORK/base/bin"

# shim：让 Mac 上的 stat 认 GNU 的 -c
cp "$HERE/shim/stat" "$WORK/shim/stat"
chmod +x "$WORK/shim/stat"

# 那几个 Android 专有命令给个空实现，免得刷屏
for c in getprop pm am cmd dumpsys chcon restorecon; do
    printf '#!/bin/sh\nexit 0\n' > "$WORK/shim/$c"
    chmod +x "$WORK/shim/$c"
done

cp -R "$SRC/lib" "$WORK/base/lib"
cp "$SRC/bin/op15backup" "$WORK/base/bin/op15backup"
chmod +x "$WORK/base/bin/op15backup"

cat > "$WORK/base/config.conf" <<EOF
BACKUP_NAME="OP15Backup"
SSD_MOUNT="$WORK/ssd"
SSD_VID=""
SSD_LABEL="Extreme SSD"
BACKUP_SCOPE="all"
INCLUDE_DIRS="DCIM Pictures Movies Download Documents Music"
EXCLUDE_DIRS="Android/data Android/obb LOST.DIR .thumbnails DCIM/.thumbnails .trash .recycle"
BACKUP_APP_DATA=1
APP_MODE="all"
APP_WHITELIST=""
APP_BLACKLIST="com.skip.me"
BACKUP_DE=1
BACKUP_APKS=0
FULL_EVERY=6
KEEP_FULL=2
SPLIT_SIZE="3000m"
AUTO_BACKUP=0
WATCH_INTERVAL=12
BATTERY_MIN=15
BOOT_DELAY=0
NOTIFY=0
LOG_KEEP=20
RESTORE_VERIFY_OWNER=1
EOF

export PATH="$WORK/shim:$PATH"
export OP15_BASE="$WORK/base"
export OP15_SDCARD_ROOT="$WORK/sd"
export OP15_APPDATA_DIR="$WORK/data"
export OP15_USERDE_DIR="$WORK/userde"
export OP15_CE_UNLOCKED=1

run() { /bin/sh "$WORK/base/bin/op15backup" "$@"; }

SNAPD="$WORK/ssd/OP15Backup/snapshots"

# ----------------------------------------------------------------
# 1. 造数据
# ----------------------------------------------------------------
echo "→ 造测试数据"
mkdir -p "$WORK/sd/DCIM/Camera" "$WORK/sd/Documents" "$WORK/sd/Music"
mkdir -p "$WORK/data/com.test.app/files" "$WORK/data/com.test.app/cache"
mkdir -p "$WORK/data/com.skip.me/files"
mkdir -p "$WORK/userde/com.test.app"

head -c 200000 /dev/urandom > "$WORK/sd/DCIM/Camera/IMG_0001.jpg"
head -c 150000 /dev/urandom > "$WORK/sd/DCIM/Camera/中文 文件名.jpg"
head -c 8000   /dev/urandom > "$WORK/sd/Documents/note.txt"
head -c 20000  /dev/urandom > "$WORK/sd/Documents/报告 2026.docx"
head -c 60000  /dev/urandom > "$WORK/sd/Music/a.mp3"
head -c 40000  /dev/urandom > "$WORK/data/com.test.app/files/db.sqlite"
head -c 90000  /dev/urandom > "$WORK/data/com.test.app/cache/skip_me.bin"
head -c 70000  /dev/urandom > "$WORK/data/com.skip.me/files/big.bin"
head -c 3000   /dev/urandom > "$WORK/userde/com.test.app/secret.txt"

ORIG_IMG1=$(md5of "$WORK/sd/DCIM/Camera/IMG_0001.jpg")
ORIG_CN=$(md5of "$WORK/sd/DCIM/Camera/中文 文件名.jpg")
ORIG_DB=$(md5of "$WORK/data/com.test.app/files/db.sqlite")
ORIG_DE=$(md5of "$WORK/userde/com.test.app/secret.txt")

# ----------------------------------------------------------------
# 2. 首次备份：应该是全量
# ----------------------------------------------------------------
echo "→ 首次备份（期望全量）"
run backup >/dev/null 2>&1
assert_eq "首次备份退出码" "$?" "0"

S1=$(ls -1 "$SNAPD" 2>/dev/null | head -1)
case "${S1}" in
    *-full) ok "首次快照是全量（${S1}）" ;;
    *)      bad "首次快照应为全量，实际 [${S1}]" ;;
esac

assert_eq "meta type" "$(sed -n 's/^type=//p' "$SNAPD/${S1}/meta.conf" 2>/dev/null)" "full"
assert_file "用户文件包已生成" "$SNAPD/${S1}/sdcard/data.tar"
assert_file "应用数据包已生成" "$SNAPD/${S1}/appdata/com.test.app.tar"
assert_file "设备加密数据包已生成" "$SNAPD/${S1}/userde/com.test.app.tar"
assert_file "清单已生成" "$SNAPD/${S1}/manifest/sdcard.tsv"

# 缓存与黑名单必须被排除
mkdir -p "$WORK/x1" && (cd "$WORK/x1" && tar -xf "$SNAPD/${S1}/appdata/com.test.app.tar" 2>/dev/null)
assert_no_file "缓存目录未进包" "$WORK/x1/com.test.app/cache/skip_me.bin"
assert_no_file "黑名单应用未进包" "$SNAPD/${S1}/appdata/com.skip.me.tar"

# 中文名 + 空格文件必须能正确列出并打包
mkdir -p "$WORK/namecheck"
if (cd "$WORK/namecheck" && tar -xf "$SNAPD/${S1}/sdcard/data.tar" 2>/dev/null) && \
    [ "$(md5of "$WORK/namecheck/DCIM/Camera/中文 文件名.jpg")" = "$ORIG_CN" ]; then
    ok "中文带空格文件名正确入包"
else
    bad "中文带空格文件名没有正确入包"
fi

SDCARD_TAR_1=$(stat -c %s "$SNAPD/${S1}/sdcard/data.tar" 2>/dev/null || echo 0)
echo "    全量用户文件包 $((${SDCARD_TAR_1:-0} / 1024)) KB"

# ----------------------------------------------------------------
# 3. 改两个文件、加一个、删一个，再做增量
# ----------------------------------------------------------------
echo "→ 增量备份（期望只含变化）"
sleep 1
head -c 220000 /dev/urandom > "$WORK/sd/DCIM/Camera/IMG_0001.jpg"    # 改
head -c 30000  /dev/urandom > "$WORK/sd/DCIM/Camera/IMG_0002.jpg"    # 增
rm -f "$WORK/sd/Documents/note.txt"                                   # 删
head -c 45000  /dev/urandom > "$WORK/data/com.test.app/files/db.sqlite"  # 应用数据改
head -c 5000   /dev/urandom > "$WORK/data/com.test.app/files/new.log"    # 应用数据增

NEW_IMG1=$(md5of "$WORK/sd/DCIM/Camera/IMG_0001.jpg")
NEW_DB=$(md5of "$WORK/data/com.test.app/files/db.sqlite")

run backup >/dev/null 2>&1
assert_eq "增量备份退出码" "$?" "0"

S2=$(ls -1 "$SNAPD" 2>/dev/null | sort | tail -1)
case "${S2}" in
    *-incr) ok "第二次快照是增量（${S2}）" ;;
    *)      bad "第二次快照应为增量，实际 [${S2}]" ;;
esac

assert_eq "增量 meta base 指向上一个快照" "$(sed -n 's/^base=//p' "$SNAPD/${S2}/meta.conf" 2>/dev/null)" "${S1}"

SDCARD_TAR_2=$(stat -c %s "$SNAPD/${S2}/sdcard/data.tar" 2>/dev/null || echo 0)
echo "    增量用户文件包 $((${SDCARD_TAR_2:-0} / 1024)) KB（全量是 $((${SDCARD_TAR_1:-0} / 1024)) KB）"

# 增量包必须小于全量包（只打了 2 个文件，不是整包重打）
if [ "${SDCARD_TAR_2:-0}" -lt "${SDCARD_TAR_1:-0}" ]; then
    ok "增量包小于全量包（没有整包重打）"
else
    bad "增量包和全量包差不多大，说明还是整包重打"
fi

NFILES=$( (cd "$WORK" && tar -tf "$SNAPD/${S2}/sdcard/data.tar" 2>/dev/null) | grep -c 'DCIM/Camera')
assert_eq "增量包内相机目录文件数" "$NFILES" "2"

if [ -f "$SNAPD/${S2}/deleted/sdcard.txt" ] && grep -q 'Documents/note.txt' "$SNAPD/${S2}/deleted/sdcard.txt"; then
    ok "删除动作记进了 deleted/sdcard.txt"
else
    bad "删除动作没有记进 deleted/sdcard.txt"
fi

APPFILES=$( (cd "$WORK" && tar -tf "$SNAPD/${S2}/appdata/com.test.app.tar" 2>/dev/null) | grep -c 'files/')
assert_eq "增量应用包内只含 2 个变化文件" "$APPFILES" "2"

# ----------------------------------------------------------------
# 4. 清空手机侧，按最新快照还原
# ----------------------------------------------------------------
echo "→ 清空后链式还原"
# 模拟「应用还装着，只是数据被清空」（相当于 pm clear / 还原后的状态）。
# 不能把 data/ 整个删掉：那样包目录也没了，等于应用被卸载，
# 还原逻辑会（正确地）跳过它，测不到应用数据还原。
rm -rf "$WORK/sd"/*
for d in "$WORK/data"/*/ "$WORK/userde"/*/; do
    [ -d "$d" ] || continue
    find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null
done

# --apply-deletes：把备份期间删掉的文件也删掉，还原完的状态与快照严格一致
run restore latest --yes --apply-deletes >/dev/null 2>&1
assert_eq "还原退出码" "$?" "0"

assert_eq "改过的照片内容与备份时一致" "$(md5of "$WORK/sd/DCIM/Camera/IMG_0001.jpg" 2>/dev/null)" "$NEW_IMG1"
assert_file "新增的照片被还原" "$WORK/sd/DCIM/Camera/IMG_0002.jpg"
assert_eq "中文带空格文件被还原" "$(md5of "$WORK/sd/DCIM/Camera/中文 文件名.jpg" 2>/dev/null)" "$ORIG_CN"
assert_file "文档被还原" "$WORK/sd/Documents/报告 2026.docx"
assert_file "音乐被还原" "$WORK/sd/Music/a.mp3"

# 应用数据：全量里的旧文件 + 增量里的新文件都要在
assert_eq "应用数据库与备份时一致" "$(md5of "$WORK/data/com.test.app/files/db.sqlite" 2>/dev/null)" "$NEW_DB"
assert_file "增量新增的应用文件被重放" "$WORK/data/com.test.app/files/new.log"
assert_no_file "缓存目录没有被还原" "$WORK/data/com.test.app/cache/skip_me.bin"

assert_eq "设备加密数据与备份时一致" "$(md5of "$WORK/userde/com.test.app/secret.txt" 2>/dev/null)" "$ORIG_DE"

# ----------------------------------------------------------------
# 5. 再跑一次增量：无变化时不应该产生数据包
# ----------------------------------------------------------------
echo "→ 空增量（期望不产生数据包）"
run backup >/dev/null 2>&1
S3=$(ls -1 "$SNAPD" 2>/dev/null | sort | tail -1)
if [ -f "$SNAPD/${S3}/sdcard/data.tar" ]; then
    bad "没有变化却仍然打了用户文件包"
else
    ok "没有变化时不产生用户文件包"
fi

# ----------------------------------------------------------------
# 6. 边界：未解锁、并发锁、链断裂、保留策略
# ----------------------------------------------------------------
echo "→ 边界情况"

# 6.1 未首次解锁时不能备份应用数据（否则会生成「应用数据全空」的破坏性快照）
OP15_CE_UNLOCKED=0 run backup >/dev/null 2>&1
assert_eq "未解锁时备份中止（退出码 4）" "$?" "4"

# 6.2 有活进程持锁时必须拒绝并发
sleep 30 &
HOLDER=$!
mkdir -p "$OP15_BASE/state/backup.lock"
echo "$HOLDER" > "$OP15_BASE/state/backup.lock/pid"
run backup --files-only >/dev/null 2>&1
assert_eq "有任务在跑时拒绝并发备份（退出码 3，不算失败）" "$?" "3"
kill "$HOLDER" 2>/dev/null
rm -rf "$OP15_BASE/state/backup.lock"

# 6.3 残留锁（持锁进程已死）应被自动清理后继续
mkdir -p "$OP15_BASE/state/backup.lock"
echo "999999" > "$OP15_BASE/state/backup.lock/pid"
run backup --files-only >/dev/null 2>&1
assert_eq "残留锁被清理后继续执行" "$?" "0"

# 6.4 对方刚 mkdir 还没写 pid：不能当成残留锁抢过来（否则两个备份会同时写）
mkdir -p "$OP15_BASE/state/backup.lock"
rm -f "$OP15_BASE/state/backup.lock/pid"
run backup --files-only >/dev/null 2>&1
assert_eq "刚创建的锁不被抢占（退出码 3）" "$?" "3"
rm -rf "$OP15_BASE/state/backup.lock"

# 6.5 快照链断裂时必须拒绝还原，而不是还原出一份残缺数据
LATEST_NOW=$(ls -1 "$SNAPD" | sort | tail -1)
FIRST_FULL=$(ls -1 "$SNAPD" | sort | grep -- '-full$' | head -1)
mv "$SNAPD/$FIRST_FULL" "$WORK/.moved_full"
run restore latest --yes >/dev/null 2>&1
assert_eq "链断裂时拒绝还原" "$?" "1"
mv "$WORK/.moved_full" "$SNAPD/$FIRST_FULL"

# 6.6 归档被截断（硬盘写满）时必须能识别出来，不能当成成功
echo "→ 归档完整性"
tar -cf "$WORK/.good.tar" -C "$WORK/sd" Documents 2>/dev/null
head -c 3000 "$WORK/.good.tar" > "$WORK/.bad.tar"
TC=$( (
    . "$SRC/lib/common.sh" >/dev/null 2>&1
    . "$SRC/lib/manifest.sh" >/dev/null 2>&1
    tar_complete "$WORK/.good.tar" && echo "good=1" || echo "good=0"
    tar_complete "$WORK/.bad.tar"  && echo "bad=1"  || echo "bad=0"
) 2>/dev/null )
case "$TC" in
    *"good=1"*) ok "完整归档被判定为完整" ;;
    *)          bad "完整归档被误判为截断" ;;
esac
case "$TC" in
    *"bad=0"*)  ok "截断归档被识别出来" ;;
    *)          bad "截断归档没有被识别（会静默生成残缺快照）" ;;
esac

# 6.7 全量 + 只备一半：自相矛盾，必须拒绝
run backup --full --files-only >/dev/null 2>&1
assert_eq "全量配 --files-only 被拒绝（退出码 2）" "$?" "2"

# 6.8 只备应用数据之后，下一次增量不应该把用户文件整个重打
run backup --apps-only >/dev/null 2>&1
SAP=$(ls -1 "$SNAPD" 2>/dev/null | sort | tail -1)
assert_file "--apps-only 快照沿用了用户文件清单" "$SNAPD/${SAP}/manifest/sdcard.tsv"

run backup >/dev/null 2>&1
SNX=$(ls -1 "$SNAPD" 2>/dev/null | sort | tail -1)
if [ -f "$SNAPD/${SNX}/sdcard/data.tar" ]; then
    bad "什么都没改却重新打了用户文件包（清单没沿用）"
else
    ok "部分备份之后增量仍然只打变化（清单已沿用）"
fi

# 6.9 prepare_app 不能删掉我们主动排除在备份之外的 no_backup
mkdir -p "$WORK/data/com.test.app/no_backup"
head -c 1200 /dev/urandom > "$WORK/data/com.test.app/no_backup/keep.bin"
( . "$SRC/lib/common.sh" >/dev/null 2>&1; . "$SRC/lib/restore.sh" >/dev/null 2>&1; \
  prepare_app com.test.app "$OP15_APPDATA_DIR" ) >/dev/null 2>&1
assert_file "prepare_app 保留了 no_backup 目录" "$WORK/data/com.test.app/no_backup/keep.bin"

# 6.10 KEEP_FULL=2：打完第 3 个全量后，最早的那条链应被整条删除
run backup --full >/dev/null 2>&1
run backup --full >/dev/null 2>&1
NFULL=$(ls -1 "$SNAPD" 2>/dev/null | grep -c -- '-full$')
assert_eq "KEEP_FULL=2 生效（只留 2 条全量链）" "$NFULL" "2"

# 6.11 模拟硬盘写满：tar 产出被截断的包
#      最坏的情况不是「备份失败」，而是「备份显示成功但包是半截的」——
#      等到真要还原才发现，数据已经没了。这里用 shim 制造截断。
echo "→ 模拟硬盘写满（归档截断）"

mk_tar_shim() {
    cat > "$WORK/shim/tar" <<'EOS'
#!/bin/bash
# 测试专用：把命中 $OP15_SHIM_PAT 的归档截掉尾部，模拟写满盘
out=""
for a in "$@"; do
    case "$a" in *"$OP15_SHIM_PAT"*.tmp) out="$a" ;; esac
done
/usr/bin/tar "$@"; rc=$?
if [ -n "$out" ] && [ -f "$out" ]; then
    sz=$(/usr/bin/stat -f %z "$out" 2>/dev/null)
    if [ "${sz:-0}" -gt 3000 ]; then
        head -c $((sz - 700)) "$out" > "$out.cut" && mv "$out.cut" "$out"
    fi
fi
exit $rc
EOS
    chmod +x "$WORK/shim/tar"
}
rm_tar_shim() { rm -f "$WORK/shim/tar"; }

# 6.11.1 用户文件归档被截断 → 整体中止，不留残缺快照
head -c 6000 /dev/urandom > "$WORK/sd/Documents/trunc_probe.txt"
N_BEFORE=$(ls -1 "$SNAPD" 2>/dev/null | grep -c .)
mk_tar_shim
OP15_SHIM_PAT=/sdcard/data run backup >/dev/null 2>&1
assert_eq "用户文件归档被截断时备份中止（退出码 1）" "$?" "1"
N_AFTER=$(ls -1 "$SNAPD" 2>/dev/null | grep -c .)
assert_eq "截断后没有留下新增快照" "${N_AFTER}" "${N_BEFORE}"
assert_eq "备份中止时进度标记为 error" \
    "$(sed -n 's/^st=//p' "$WORK/base/state/progress" 2>/dev/null)" "error"
rm_tar_shim

# 6.11.2 单个应用归档被截断 → 只丢这个应用本次的数据包，
#        但必须把它的清单摘掉，否则下次不会再备它（永久漏备）
#      注意：上一步 prepare_app 把 com.test.app 清空了，这里要先把目录建回来
mkdir -p "$WORK/data/com.test.app/files"
head -c 4000 /dev/urandom > "$WORK/data/com.test.app/files/b2.log"
mk_tar_shim
OP15_SHIM_PAT=/appdata/com.test.app run backup >/dev/null 2>&1
assert_eq "单个应用归档截断时返回遗漏告警（退出码 6）" "$?" "6"

STR=$(ls -1 "$SNAPD" 2>/dev/null | sort | tail -1)
assert_no_file "截断的应用包已丢弃" "$SNAPD/${STR}/appdata/com.test.app.tar"
LEFT=$(grep -c '^[^	]*	[^	]*	com\.test\.app/' "$SNAPD/${STR}/manifest/appdata.tsv" 2>/dev/null)
assert_eq "截断应用的记录已从清单剔除" "${LEFT:-1}" "0"
rm_tar_shim

# 下一次备份应该把这些文件当「新增」重打一遍（自愈）
run backup >/dev/null 2>&1
SNH=$(ls -1 "$SNAPD" 2>/dev/null | sort | tail -1)
assert_file "下一次备份重新生成了该应用的包" "$SNAPD/${SNH}/appdata/com.test.app.tar"
if tar -tf "$SNAPD/${SNH}/appdata/com.test.app.tar" 2>/dev/null | grep -q 'files/b2.log'; then
    ok "之前漏备的文件被重新打包（没有永久丢失）"
else
    bad "之前漏备的文件没有被重打，属于永久漏备"
fi

# 6.12 空基线不能漏掉第一个变更文件
#      awk 里 FNR==NR 在第一个文件为空时会误伤第二个文件的第一行，
#      导致每次增量的第一个变更文件被静默跳过 —— 那是永久漏备。
echo "→ 空基线对比"
: > "$WORK/.old.tsv"
printf '3000\t1794000000\tcom.x/a.txt\n' > "$WORK/.new.tsv"
DIFFN=$( (
    . "$SRC/lib/common.sh" >/dev/null 2>&1
    . "$SRC/lib/manifest.sh" >/dev/null 2>&1
    manifest_diff "$WORK/.old.tsv" "$WORK/.new.tsv" "$WORK/.chg.tsv" "$WORK/.del.tsv"
    wc -l < "$WORK/.chg.tsv" | tr -d ' '
) 2>/dev/null )
assert_eq "空基线时第一个变更文件也被识别" "${DIFFN:-0}" "1"

# 6.13 分卷归档（FAT32 场景）：打包要分卷，还原要能拼回来
#      分卷最容易出的两个错：还原只认 *.tar 把分卷整个漏掉；
#      以及同一归档的每个分卷都被当成一份完整归档，重复解开 N 遍。
echo "→ 分卷归档"
echo 'SPLIT_SIZE="16k"' >> "$OP15_BASE/config.conf"
OP15_FORCE_SPLIT=1 run backup --full >/dev/null 2>&1
assert_eq "分卷全量备份退出码" "$?" "0"

SSP=$(ls -1 "$SNAPD" 2>/dev/null | sort | tail -1)
NPART=$(ls -1 "$SNAPD/${SSP}/sdcard" 2>/dev/null | grep -c 'part-')
if [ "${NPART:-0}" -gt 1 ]; then
    ok "用户文件被分成 ${NPART} 卷"
else
    bad "没有产生分卷（实际 ${NPART:-0} 个 part 文件）"
fi

rm -rf "$WORK/sd"/*
run restore latest --yes >/dev/null 2>&1
assert_eq "分卷还原退出码" "$?" "0"
assert_eq "分卷还原后照片内容一致" \
    "$(md5of "$WORK/sd/DCIM/Camera/IMG_0001.jpg" 2>/dev/null)" "$NEW_IMG1"
assert_eq "分卷还原后中文文件名一致" \
    "$(md5of "$WORK/sd/DCIM/Camera/中文 文件名.jpg" 2>/dev/null)" "$ORIG_CN"

# ----------------------------------------------------------------
# 8. 安装脚本自检
#    这里走的是「管理器没有提供 ui_print/set_perm」的兜底分支，
#    正好覆盖 set_perm 参数顺序那类问题（错了就是所有脚本丢执行位）。
# ----------------------------------------------------------------
echo "→ 安装脚本"
INST="$WORK/inst"
rm -rf "$INST"
mkdir -p "$INST/mod"
cp -R "$SRC"/. "$INST/mod"/
OP15_BASE="$INST/base" MODPATH="$INST/mod" /bin/sh "$INST/mod/customize.sh" >/dev/null 2>&1
assert_eq "安装脚本退出码" "$?" "0"
assert_file "运行目录已部署" "$INST/base/lib/common.sh"
assert_file "配置文件已生成" "$INST/base/config.conf"
assert_file "面板 app.js 已就位" "$INST/mod/webroot/app.js"
if [ -x "$INST/base/bin/op15backup" ]; then
    ok "入口带执行位"
else
    bad "入口没有执行位（set_perm 兜底参数顺序错了？）"
fi
OP15_BASE="$INST/base" /bin/sh "$INST/base/bin/op15backup" help >/dev/null 2>&1
assert_eq "部署后的入口能运行" "$?" "0"

# 6.13 部分备份不能变成「全量基线」
#     --files-only / --apps-only 只备一半数据。如果这次恰好命中全量轮转，
#     就会留下一条缺一半数据的基线，之后所有增量都拿它对比、还原也缺那半份。
echo "→ 部分备份与全量轮转"
SB="$WORK/side"
rm -rf "$SB"
mkdir -p "$SB/base/bin" "$SB/ssd" "$SB/sd/DCIM" "$SB/data/com.x/files" "$SB/userde"
cp -R "$SRC/lib" "$SB/base/lib"
cp "$SRC/bin/op15backup" "$SB/base/bin/op15backup"
chmod +x "$SB/base/bin/op15backup"
cat > "$SB/base/config.conf" <<EOF
SSD_MOUNT="$SB/ssd"
BACKUP_APKS=0
FULL_EVERY=1
KEEP_FULL=2
NOTIFY=0
AUTO_BACKUP=0
BOOT_DELAY=0
EOF
runside() {
    OP15_BASE="$SB/base" OP15_SDCARD_ROOT="$SB/sd" OP15_APPDATA_DIR="$SB/data" \
    OP15_USERDE_DIR="$SB/userde" OP15_CE_UNLOCKED=1 \
    /bin/sh "$SB/base/bin/op15backup" "$@"
}
SSNAPD="$SB/ssd/OP15Backup/snapshots"

head -c 5000 /dev/urandom > "$SB/sd/DCIM/a.jpg"
head -c 4000 /dev/urandom > "$SB/data/com.x/files/d.bin"

# 一个快照都没有时，只备一半必须直接拒绝
runside backup --apps-only >/dev/null 2>&1
assert_eq "首次备份用 --apps-only 被拒绝（退出码 2）" "$?" "2"
if [ -d "$SSNAPD" ] && [ -n "$(ls -1 "$SSNAPD" 2>/dev/null | grep -v '^\.')" ]; then
    bad "被拒绝的部分备份仍在硬盘上留下了快照"
else
    ok "被拒绝的部分备份没有留下快照"
fi

# 有了基线之后：FULL_EVERY=1，第二次增量本来该转全量，
# 但这次是 --apps-only，必须留在增量，不能生成缺半份数据的基线
runside backup >/dev/null 2>&1
SBS1=$(ls -1 "$SSNAPD" 2>/dev/null | sort | tail -1)
runside backup >/dev/null 2>&1
runside backup --apps-only >/dev/null 2>&1
assert_eq "部分备份的退出码" "$?" "0"
SBS3=$(ls -1 "$SSNAPD" 2>/dev/null | sort | tail -1)
case "$SBS3" in
    *-full)
        bad "部分备份变成了全量基线（这条链天生缺一半数据）" ;;
    *)
        ok "全量轮转遇到部分备份时降级为增量（${SBS1} -> ${SBS3}）" ;;
esac
assert_file "降级后的增量仍然带着用户文件清单" "$SSNAPD/${SBS3}/manifest/sdcard.tsv"

# 6.14 轻量探测：面板每 15 秒刷一次状态，不能每次都往硬盘写探测目录
echo "→ 轻量探测不写盘"
PD="$WORK/probe"
rm -rf "$PD"; mkdir -p "$PD"
_probe() {
    OP15_BASE="$WORK/base" /bin/sh -c '
        . "$1/lib/common.sh"
        if writable_dir "$2" "$3"; then echo 0; else echo 1; fi
    ' op15 "$SRC" "$PD" "$1"
}
if [ "$(id -u)" = "0" ]; then
    ok "（以 root 运行，跳过只读目录探测用例）"
else
    chmod 555 "$PD"
    assert_eq "真实探测在不可写目录上返回失败" "$(_probe 0)" "1"
    assert_eq "轻量探测只查挂载选项、不真的写盘" "$(_probe 1)" "0"
    chmod 755 "$PD"
fi
assert_eq "探测没在目录里留下垃圾" "$(ls -1 "$PD" | wc -l | tr -d ' ')" "0"

# 6.15 配置被电脑改过（CRLF）时不能读错：
#      BACKUP_NAME="OP15Backup\r" 会让每次备份落在不同目录，看起来像备份丢了
echo "→ CRLF 配置"
S2="$WORK/side2"
rm -rf "$S2"
mkdir -p "$S2/base/bin" "$S2/ssd" "$S2/sd/DCIM" "$S2/data" "$S2/userde"
cp -R "$SRC/lib" "$S2/base/lib"
cp "$SRC/bin/op15backup" "$S2/base/bin/op15backup"
chmod +x "$S2/base/bin/op15backup"
printf 'SSD_MOUNT="%s"\r\nBACKUP_APKS=0\r\nKEEP_FULL=2\r\nFULL_EVERY=3\r\nNOTIFY=0\r\nAUTO_BACKUP=0\r\nBOOT_DELAY=0\r\n' "$S2/ssd" > "$S2/base/config.conf"
head -c 3000 /dev/urandom > "$S2/sd/DCIM/c.jpg"
S2RC=$(OP15_BASE="$S2/base" OP15_SDCARD_ROOT="$S2/sd" OP15_APPDATA_DIR="$S2/data" \
    OP15_USERDE_DIR="$S2/userde" OP15_CE_UNLOCKED=1 \
    /bin/sh "$S2/base/bin/op15backup" backup 2>&1; echo "rc=$?")
assert_eq "CRLF 配置下备份成功" "$(printf '%s' "$S2RC" | tail -1)" "rc=0"
assert_file "备份目录名没有混进回车符" "$S2/ssd/OP15Backup/README.txt"
assert_eq "硬盘上只有一个备份根目录" "$(ls -1 "$S2/ssd" | wc -l | tr -d ' ')" "1"

# 6.16 后台启动器：「执行」按钮和面板都靠它，
#      必须立刻返回、把活干完、把退出码写出来（首次全量要跑几小时，
#      进程挂在会话里会被控制台一起收走）
echo "→ 后台启动器"
BG="$WORK/bg"
rm -rf "$BG"
mkdir -p "$BG/base/bin" "$BG/ssd" "$BG/sd/DCIM" "$BG/data" "$BG/userde"
cp -R "$SRC/lib" "$BG/base/lib"
cp "$SRC/bin/op15backup" "$SRC/bin/op15bg" "$BG/base/bin/"
printf 'SSD_MOUNT="%s"\nBACKUP_APKS=0\nNOTIFY=0\nAUTO_BACKUP=0\nBOOT_DELAY=0\n' "$BG/ssd" > "$BG/base/config.conf"
head -c 200000 /dev/urandom > "$BG/sd/DCIM/bg.jpg"
OP15_BASE="$BG/base" OP15_SDCARD_ROOT="$BG/sd" OP15_APPDATA_DIR="$BG/data" \
    OP15_USERDE_DIR="$BG/userde" OP15_CE_UNLOCKED=1 OP15_SH=/bin/sh \
    /bin/sh "$BG/base/bin/op15bg" backup >/dev/null 2>&1
assert_eq "后台启动器立刻返回 0" "$?" "0"
_n=0
while [ ! -s "$BG/base/state/task.done" ] && [ "$_n" -lt 40 ]; do sleep 1; _n=$((_n + 1)); done
assert_eq "后台任务写出了退出码" "$(cat "$BG/base/state/task.done" 2>/dev/null)" "0"
assert_eq "后台任务产出了一个快照" "$(ls -1 "$BG/ssd/OP15Backup/snapshots" 2>/dev/null | grep -vc '^\.' | tr -d ' ')" "1"
assert_eq "后台任务没留下临时目录" "$(ls -1d "$BG"/ssd/OP15Backup/snapshots/.tmp-* 2>/dev/null | wc -l | tr -d ' ')" "0"

# 6.17 上次被强杀留下的 .tmp-* 必须被下次备份清掉，否则几十 GB 悄悄占着
BGS="$BG/ssd/OP15Backup/snapshots"
mkdir -p "$BGS/.tmp-20200101-000000-full/sdcard"
head -c 4096 /dev/urandom > "$BGS/.tmp-20200101-000000-full/sdcard/junk.bin"
OP15_BASE="$BG/base" OP15_SDCARD_ROOT="$BG/sd" OP15_APPDATA_DIR="$BG/data" \
    OP15_USERDE_DIR="$BG/userde" OP15_CE_UNLOCKED=1 OP15_SH=/bin/sh \
    /bin/sh "$BG/base/bin/op15bg" backup >/dev/null 2>&1
_n=0
while [ ! -s "$BG/base/state/task.done" ] && [ "$_n" -lt 40 ]; do sleep 1; _n=$((_n + 1)); done
assert_no_file "残留的临时快照目录被清掉" "$BGS/.tmp-20200101-000000-full"

# ----------------------------------------------------------------
# 8. 进度（面板的进度条 / 速度）
#
# 这一块出问题的表现很典型：进度条一直 0%，或者速度一直是 0，
# 用户以为卡死了就去拔盘。所以既要验「跑完后的终态」，
# 也要验「跑的过程中确实在动」。
# ----------------------------------------------------------------
echo "→ 进度（进度条与速度）"

run backup --full >/dev/null 2>&1
PGF="$WORK/base/state/progress"
assert_file "进度文件已生成" "$PGF"
pgv() { sed -n "s/^$1=//p" "$PGF" 2>/dev/null; }

assert_eq "备份结束后进度状态是 done" "$(pgv st)" "done"
assert_eq "完成后百分比是 100" "$(pgv pc)" "100"
[ "$(pgv done)" -gt 0 ] 2>/dev/null && ok "已完成字节数大于 0" || bad "已完成字节数是 0"
[ "$(pgv total)" -gt 0 ] 2>/dev/null && ok "总量大于 0（能算出百分比）" || bad "总量是 0"
assert_eq "阶段名不是空的" "$([ -n "$(pgv ph)" ] && echo y)" "y"

# 8.1 运行中：让归档慢慢长大，确认采样进程真的在算速度
#     直接用 8 秒的慢速写入模拟「一个 60GB 的 tar 正在打」
echo "→ 进度采样（运行中）"
PGD="$WORK/pg"
rm -rf "$PGD"; mkdir -p "$PGD"
/bin/sh -c '
    . "$1/lib/common.sh" >/dev/null 2>&1
    prog_init 4000 "写入测试"
    prog_phase "写入测试"
    : > "$2/a.tar"
    prog_cur "$2/a.tar"
    prog_start
    i=0
    while [ $i -lt 9 ]; do
        head -c 102400 /dev/zero >> "$2/a.tar"
        sleep 1
        i=$((i+1))
        [ $i = 5 ] && cp "$STATE/progress" "$2/mid.txt"
    done
    prog_commit "$2/a.tar"
    prog_finish done
' _ "$WORK/base" "$PGD"

assert_file "运行中采样出了中间进度" "$PGD/mid.txt"
midv() { sed -n "s/^$1=//p" "$PGD/mid.txt" 2>/dev/null; }
assert_eq "运行中状态是 running" "$(midv st)" "running"
[ "$(midv speed)" -gt 0 ] 2>/dev/null && ok "运行中速度大于 0" || bad "运行中速度是 0（采样没生效）"
[ "$(midv done)" -gt 0 ] 2>/dev/null && ok "运行中已完成字节在增长" || bad "运行中已完成字节还是 0"
[ "$(midv eta)" -gt 0 ] 2>/dev/null && ok "给出了剩余时间" || bad "没有剩余时间"
[ "$(midv pc)" -gt 0 ] 2>/dev/null && ok "运行中百分比大于 0" || bad "运行中百分比是 0"
assert_eq "运行中不会提前显示 100%" "$([ "$(midv pc)" -lt 100 ] && echo y)" "y"

# 8.2 采样进程必须自己退出，不能每次备份都留下一个常驻进程。
#     不能按进程名找：采样器是 `( prog_sampler ) &` 起的子 shell，没有 exec，
#     ps 里看到的是父进程的命令行，按名字搜永远搜不到（真出问题也发现不了）。
#     改成行为判定：它还活着就会每 2 秒把 progress 重写成 st=running。
sleep 4
assert_eq "采样进程已退出（进度没被改回 running）" \
    "$(sed -n 's/^st=//p' "$WORK/base/state/progress" 2>/dev/null)" "done"
assert_eq "运行标记 .prog.run 已清理" \
    "$([ -f "$WORK/base/state/.prog.run" ] && echo 残留 || echo 无)" "无"
rm -f "$WORK/base/state/.prog.run"

# ----------------------------------------------------------------
# 8.6 同一个卷出现两条挂载记录时，必须留下真正能写的那一条
#
# 真机上这个 bug 的表现极具迷惑性：面板上「移动硬盘 EXFAT / 430GB 可用」
# 显示得好好的，一点「立即备份」就说「未检测到可写的外接存储」。
#
# 原因是同一块盘同时出现在 /mnt/media_rw/<ID> 和 /storage/<ID>：
# 前者写入测试失败（权限/SELinux/只读），后者能写。老代码按卷ID去重时
# 「保留先出现的那条」，把唯一能用的挤掉了，于是明明插着盘却说没盘。
# ----------------------------------------------------------------
echo "→ 同一卷两条记录（去重要挑能写的）"

DD="$WORK/dedup"
rm -rf "$DD"
mkdir -p "$DD/m1/ABCD-1234/OP15Backup" "$DD/m2/ABCD-1234/OP15Backup"
# 两条记录看到的是同一块盘的内容（都有 OP15Backup），
# 但 m1 这条写不进去：根目录和备份目录都锁死
chmod 555 "$DD/m1/ABCD-1234" "$DD/m1/ABCD-1234/OP15Backup"
printf '/dev/block/sda1 %s/m1/ABCD-1234 sdfat rw,nosuid,nodev 0 0\n/dev/block/sda1 %s/m2/ABCD-1234 sdfat rw,nosuid,nodev 0 0\n' \
    "$DD" "$DD" > "$DD/mounts"

pick() {  # <mounts 文件> → 输出 find_ssd_mount 结果（stderr 另算）
    OP15_BASE="$WORK/base" OP15_MOUNTS="$1" OP15_MOUNT_ROOTS="$DD/" \
        /bin/sh -c '. "$1/lib/common.sh" >/dev/null 2>&1; SSD_MOUNT=""; SSD_VID=""; find_ssd_mount' \
        _ "$WORK/base" 2>/dev/null
}

_dd=$(pick "$DD/mounts")
assert_eq "选中的是能写的那条（/m2），不是先出现的 /m1" "$_dd" "$DD/m2/ABCD-1234"

# 两条都能写时，要选「已经有 OP15Backup」的那条。
# 这一项专门盯候选表的列数：加了「不可写原因」一列之后，
# 读的地方如果还只读 5 个变量，最后一列会整个塞进 $o，
# 于是 [ "$_o" = 1 ] 永远不成立，"优先选自己的盘" 就悄悄失效了。
mkdir -p "$DD/n1/WXYZ-9999" "$DD/n2/WXYZ-9999/OP15Backup"
printf '/dev/block/sdb1 %s/n1/WXYZ-9999 sdfat rw 0 0
/dev/block/sdb1 %s/n2/WXYZ-9999 sdfat rw 0 0
' \
    "$DD" "$DD" > "$DD/n.mounts"
_n2=$(pick "$DD/n.mounts")
assert_eq "两条都可写时优先选已有备份目录的那条" "$_n2" "$DD/n2/WXYZ-9999"

# 全都不写的时候，日志必须说清楚「为什么」，不能只说一句「未检测到可写」
mkdir -p "$DD/m3/EFGH-5678"
chmod 555 "$DD/m3/EFGH-5678"
printf '/dev/block/sda2 %s/m3/EFGH-5678 sdfat rw 0 0\n' "$DD" > "$DD/m3.mounts"
_m3out=$(OP15_BASE="$WORK/base" OP15_MOUNTS="$DD/m3.mounts" OP15_MOUNT_ROOTS="$DD/" \
        /bin/sh -c '. "$1/lib/common.sh" >/dev/null 2>&1; SSD_MOUNT=""; SSD_VID=""; find_ssd_mount; echo "rc=$?"' \
        _ "$WORK/base" 2>&1)
case "$_m3out" in
    *"rc=1"*) ok "全部不可写时返回 1" ;;
    *)        bad "全部不可写时应返回 1（实际：$_m3out）" ;;
esac
case "$_m3out" in
    *"不可写："*) ok "日志写出了具体原因（不再只说「未检测到」）" ;;
    *)            bad "日志没写原因：$_m3out" ;;
esac

# 8.7 完整跑一次备份：SSD_MOUNT 留空，只能靠扫描找盘，
#     而扫描结果里先出现的那条写不进去 —— 这就是用户遇到的那个组合。
echo "→ 靠扫描找盘，完整备份一次"
SB2="$DD/scan"
mkdir -p "$SB2/base/bin" "$SB2/m1/VOL1/OP15Backup" "$SB2/m2/VOL1/OP15Backup" \
         "$SB2/sd/DCIM" "$SB2/data" "$SB2/userde"
cp -R "$SRC/lib" "$SB2/base/lib"
cp "$SRC/bin/op15backup" "$SB2/base/bin/op15backup"
chmod +x "$SB2/base/bin/op15backup"
printf 'SSD_MOUNT=""\nBACKUP_APKS=0\nBACKUP_APP_DATA=0\nBACKUP_DE=0\nNOTIFY=0\nAUTO_BACKUP=0\nBOOT_DELAY=0\nFULL_EVERY=6\nKEEP_FULL=2\n' \
    > "$SB2/base/config.conf"
printf '/dev/sda1 %s/m1/VOL1 sdfat rw,nosuid,nodev 0 0\n/dev/sda1 %s/m2/VOL1 sdfat rw,nosuid,nodev 0 0\n' \
    "$SB2" "$SB2" > "$SB2/mounts"
chmod 555 "$SB2/m1/VOL1" "$SB2/m1/VOL1/OP15Backup"
head -c 3000 /dev/urandom > "$SB2/sd/DCIM/x.jpg"

OP15_BASE="$SB2/base" OP15_MOUNTS="$SB2/mounts" OP15_MOUNT_ROOTS="$SB2/" \
OP15_SDCARD_ROOT="$SB2/sd" OP15_APPDATA_DIR="$SB2/data" OP15_USERDE_DIR="$SB2/userde" \
OP15_CE_UNLOCKED=1 \
    /bin/sh "$SB2/base/bin/op15backup" backup > "$SB2/b.log" 2>&1
assert_eq "扫描找到能写的盘，备份成功（rc=0）" "$?" "0"
assert_eq "快照落在能写的那条挂载上" \
    "$(ls -1 "$SB2/m2/VOL1/OP15Backup/snapshots" 2>/dev/null | wc -l | tr -d ' ')" "1"
assert_eq "写不进去的那条上一个文件都没写" \
    "$(ls -1 "$SB2/m1/VOL1/OP15Backup" 2>/dev/null | wc -l | tr -d ' ')" "0"
chmod 755 "$SB2/m1/VOL1" "$SB2/m1/VOL1/OP15Backup"

chmod 755 "$DD/m1/ABCD-1234" "$DD/m1/ABCD-1234/OP15Backup" "$DD/m3/EFGH-5678"
rm -rf "$DD"

# ----------------------------------------------------------------
# 8.8 df 读不到数字时，不能当成「0 可用」直接中止
#
# 真机上出现过：盘里 430GB 可用，日志却写「预计需要 231.4GB，硬盘可用 0KB」，
# 备份一步都没走就被判「空间不足」。原因是 df 失败时把错误信息打在标准输出，
# 老写法 awk 'END{print $4+0}' 正好吃进那行错误 → 0。
# 「0」和「读不到」必须区分开：真的没空间会是几百 KB 级的确切数字。
# ----------------------------------------------------------------
echo "→ df 读不到数字时也要能备份"
NFS="$WORK/nofree"
rm -rf "$NFS"
mkdir -p "$NFS/shim" "$NFS/ssd" "$NFS/sd/DCIM" "$NFS/data" "$NFS/userde"
mkdir -p "$NFS/base/bin"
cp -R "$SRC/lib" "$NFS/base/lib"
cp "$SRC/bin/op15backup" "$NFS/base/bin/op15backup"
chmod +x "$NFS/base/bin/op15backup"
printf 'SSD_MOUNT="%s"\nBACKUP_APKS=0\nBACKUP_APP_DATA=0\nBACKUP_DE=0\nNOTIFY=0\nAUTO_BACKUP=0\nFULL_EVERY=6\nKEEP_FULL=2\n' \
    "$NFS/ssd" > "$NFS/base/config.conf"
head -c 4096 /dev/urandom > "$NFS/sd/DCIM/a.jpg"

# 一个什么都不输出的 df：等价于真机上 df 失败
printf '#!/bin/sh\nexit 0\n' > "$NFS/shim/df"
chmod +x "$NFS/shim/df"

PATH="$NFS/shim:$PATH" \
OP15_BASE="$NFS/base" OP15_SDCARD_ROOT="$NFS/sd" OP15_APPDATA_DIR="$NFS/data" \
OP15_USERDE_DIR="$NFS/userde" OP15_CE_UNLOCKED=1 \
    /bin/sh "$NFS/base/bin/op15backup" backup > "$NFS/b.log" 2>&1
assert_eq "df 不返回数字时备份仍然成功（rc=0）" "$?" "0"
assert_eq "生成了快照" "$(ls -1 "$NFS/ssd/OP15Backup/snapshots" 2>/dev/null | wc -l | tr -d ' ')" "1"
grep -q '跳过空间预检' "$NFS/b.log" && ok "日志说明了「跳过空间预检」" || bad "日志没说清楚为什么跳过"
grep -q '空间不足' "$NFS/b.log" && bad "不该出现「空间不足」" || ok "没有误报「空间不足」"

# 反过来：df 明确说只剩 1KB 时，必须拦住（别把「真没空间」也放过去）
mkdir -p "$NFS/tiny" "$NFS/ssd2"
printf '#!/bin/sh\necho "Filesystem 1K-blocks Used Available Use%% Mounted on"\necho "/dev/sda1 1000000 999999 1 100%% %s"\n' "$NFS/ssd2" > "$NFS/shim/df"
chmod +x "$NFS/shim/df"
sed -i '' 's#^SSD_MOUNT=.*#SSD_MOUNT="'"$NFS"'/ssd2"#' "$NFS/base/config.conf" 2>/dev/null || \
    sed -i 's#^SSD_MOUNT=.*#SSD_MOUNT="'"$NFS"'/ssd2"#' "$NFS/base/config.conf"
PATH="$NFS/shim:$PATH" \
OP15_BASE="$NFS/base" OP15_SDCARD_ROOT="$NFS/sd" OP15_APPDATA_DIR="$NFS/data" \
OP15_USERDE_DIR="$NFS/userde" OP15_CE_UNLOCKED=1 \
    /bin/sh "$NFS/base/bin/op15backup" backup --full > "$NFS/c.log" 2>&1
assert_eq "df 明确只剩 1KB 时被拦住（rc=1）" "$?" "1"
grep -q '仍然不足' "$NFS/c.log" && ok "日志写出了「仍然不足」" || bad "没有说明空间不足"

# ----------------------------------------------------------------
# 9. 清理与汇总
# ----------------------------------------------------------------
echo
if [ "$FAIL" = "0" ]; then
    printf '%s  %d 项全部通过\n' "$(green '通过:')" "$PASS"
    exit 0
else
    printf '%s  %d 项通过, %s %d 项失败\n' "$(green '通过:')" "$PASS" "$(red '失败:')" "$FAIL"
    exit 1
fi
