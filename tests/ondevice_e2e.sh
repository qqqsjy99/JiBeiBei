#!/system/bin/sh
# OP15 一键备份 - 真机沙箱 E2E
# 用假硬盘 + 假应用目录跑完整流程，完全不碰真实数据
# 用法: su -c sh /data/local/tmp/ondevice_e2e.sh

T=/data/local/tmp/op15t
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
hdr "0. 环境"
setup && ok "沙箱建立" || { no "沙箱建立"; exit 1; }
echo "  手机: $(getprop ro.product.model) / Android $(getprop ro.build.version.release)"
echo "  沙箱: $T （假硬盘 + 假应用目录，不碰真实数据）"
[ -z "$EXTERNAL_DISK" ] || echo "  实盘受控目录: $EXTERNAL_DISK （仅写入合成测试归档）"

hdr "1. 首次全量备份"
run backup > "$T/b1.log" 2>&1
r1=$?
[ "$r1" = "0" ] && ok "备份 rc=0" || { no "备份 rc=$r1"; tail -20 "$T/b1.log"; }
[ "$(snaps)" = "1" ] && ok "快照数 = 1" || no "快照数 = $(snaps)"
grep -q "全量" "$T/b1.log" && ok "首次走全量" || no "首次没走全量"
grep -q "本次变更 4 个" "$T/b1.log" && ok "用户文件 4 个（Android/data、LOST.DIR、.thumbnails 已排除）" || {
    no "用户文件数量不对"; grep "总文件" "$T/b1.log"
}
_S1="$T/disk/OP15Backup/snapshots/$(snap1)"
grep -q "空格" "$_S1/manifest/sdcard.tsv" 2>/dev/null && ok "中文+空格文件名正确写入清单" || no "中文+空格文件名丢失"
[ -s "$_S1/manifest/appdata.tsv" ] && ok "应用数据已入清单（$(wc -l < "$_S1/manifest/appdata.tsv" | tr -d ' ') 个文件）" || no "应用数据清单为空"
grep -q "enc.bin" "$_S1/manifest/appdata.tsv" 2>/dev/null && no "黑名单应用 com.oplus.encryption 仍被备份" || ok "黑名单应用被排除"
grep -q "cache/c.bin" "$_S1/manifest/appdata.tsv" 2>/dev/null && no "应用 cache 目录没排除" || ok "应用 cache 目录被排除"
find "$_S1/apks" -name '*.apk' 2>/dev/null | grep -q . && ok "APK 已备份（$(find "$_S1/apks" -name '*.apk' | wc -l | tr -d ' ') 个）" || no "APK 未备份"
grep -q '^appdata[[:space:]]com.test.alpha[[:space:]]backed_up[[:space:]]' "$_S1/scan-report-appdata.tsv" \
    && ok "逐应用扫描报告记录 alpha 已备份" || no "缺少应用扫描报告/状态"
run restore-plan latest > "$T/plan.log" 2>&1
[ "$?" = 0 ] && grep -q "baseline_archives=present" "$T/plan.log" \
    && ok "全量还原计划确认基线归档齐全" || { no "全量还原计划失败"; tail -12 "$T/plan.log"; }
run restore-plan latest --app com.test.alpha > "$T/applan.log" 2>&1
[ "$?" = 0 ] && grep -q "scope=app:com.test.alpha" "$T/applan.log" \
    && ok "单应用还原计划只包含目标应用" || { no "单应用还原计划失败"; tail -12 "$T/applan.log"; }
run health latest > "$T/health.log" 2>&1
[ "$?" = 0 ] && grep -q '\[ OK \]' "$T/health.log" \
    && ok "归档健康检查读取全链负载成功" || { no "归档健康检查失败"; tail -12 "$T/health.log"; }

hdr "2. 增量备份"
sleep 1
printf 'v2-modified\n' > "$T/sd/Documents/报告 2026.txt"
printf 'new-file\n' > "$T/sd/Download/new.bin"
rm -f "$T/sd/Movies/clip.mp4"
printf 'alpha-db-v2\n' > "$T/pd/com.test.alpha/files/msg.db"
run backup > "$T/b2.log" 2>&1
r2=$?
[ "$r2" = "0" ] && ok "增量 rc=0" || { no "增量 rc=$r2"; tail -20 "$T/b2.log"; }
[ "$(snaps)" = "2" ] && ok "快照数 = 2" || no "快照数 = $(snaps)"
grep -q "类型: 增量" "$T/b2.log" && ok "识别为增量" || no "未识别为增量"
grep -q "本次变更 2 个，删除 1 个" "$T/b2.log" && ok "用户文件增量 = 变更2 + 删除1" || {
    no "用户文件增量数不对"; grep "总文件" "$T/b2.log"
}
echo "  快照占用: $(du -sk "$T/disk/OP15Backup" | cut -f1)KB"

# 单应用恢复必须保留其他应用及用户文件的当前状态。
printf 'alpha-live-v3\n' > "$T/pd/com.test.alpha/files/msg.db"
printf 'beta-live-not-in-snapshot\n' > "$T/pd/com.test.beta/files/b.db"
run restore latest --app com.test.alpha --yes > "$T/ra.log" 2>&1
[ "$?" = 0 ] && [ "$(cat "$T/pd/com.test.alpha/files/msg.db")" = 'alpha-db-v2' ] \
    && [ "$(cat "$T/pd/com.test.beta/files/b.db")" = 'beta-live-not-in-snapshot' ] \
    && ok "单应用还原只改目标应用" || { no "单应用还原扩大了范围"; tail -15 "$T/ra.log"; }
[ -f "$T/sd/Documents/报告 2026.txt" ] && ok "单应用还原没有改用户文件" || no "单应用还原触碰用户文件"

hdr "3. 空基线保护"
mkdir -p "$T/base2" "$T/disk2"; cp -r "$SRC/lib" "$SRC/bin" "$T/base2/"
if [ -n "$EXTERNAL_DISK" ]; then
    rmdir "$T/disk2" && ln -s "$EXTERNAL_DISK/disk2" "$T/disk2" || exit 1
fi
mkcfg "$T/base2/config.conf" "$T/disk2"
PATH="$T/fakebin:/system/bin" OP15_BASE="$T/base2" OP15_CE_UNLOCKED=1 \
    OP15_SDCARD_ROOT="$T/sd" OP15_APPDATA_DIR="$T/pd" OP15_USERDE_DIR="$T/de" \
    /system/bin/sh "$T/base2/bin/op15backup" backup --apps-only > "$T/b3.log" 2>&1
r3=$?
[ "$r3" = "2" ] && ok "--apps-only 首次被拒 (rc=2)" || no "--apps-only 首次 rc=$r3（应为 2）"

hdr "4. 并发锁"
# 手工占住锁（pid 用当前 shell，保证活着），模拟另一端正在备份
mkdir -p "$T/base/state/backup.lock"; echo $$ > "$T/base/state/backup.lock/pid"
run backup > "$T/b5.log" 2>&1
r5=$?
[ "$r5" = "3" ] && ok "有任务在跑时被挡 (rc=3)" || no "持锁时 rc=$r5（应为 3）"
grep -q "已有备份任务在运行" "$T/b5.log" && ok "提示语正确" || no "没有提示「已有任务」"

# 残留锁（进程早没了）必须能自动接管，否则一次杀进程就永久不能备份
echo 999999 > "$T/base/state/backup.lock/pid"
run backup > "$T/b6.log" 2>&1
r5b=$?
[ "$r5b" = "0" ] && ok "残留锁被自动清理并继续 (rc=0)" || no "残留锁 rc=$r5b（应为 0）"
grep -q "清理残留锁" "$T/b6.log" && ok "日志记录了残留锁清理" || no "没记录残留锁清理"
rm -rf "$T/base/state/backup.lock"

hdr "5. 破坏性还原（清空后重放）"
run list > "$T/l1.log" 2>&1
[ $? = "0" ] && ok "list 正常" || no "list 失败"
sed -n '2,4p' "$T/l1.log"

_o_sd=$(tree_md5 "$T/sd" "$EXC_SD")
_o_pd=$(tree_md5 "$T/pd" "$EXC_PD")
rm -rf "$T/sd"/* "$T/pd"/*
[ "$(tree_md5 "$T/sd" "$EXC_SD")" != "$_o_sd" ] && ok "已清空用户文件" || no "清空失败"

run restore latest --yes --apply-deletes > "$T/r1.log" 2>&1
rr=$?
[ "$rr" = "0" ] && ok "还原 rc=0" || { no "还原 rc=$rr"; tail -25 "$T/r1.log"; }
_n=$(tree_md5 "$T/sd" "$EXC_SD")
[ "$_n" = "$_o_sd" ] && ok "用户文件 md5 全部一致" || { no "用户文件 md5 不一致"; echo "    期望=$_o_sd 实际=$_n"; }
_np=$(tree_md5 "$T/pd" "$EXC_PD")
[ "$_np" = "$_o_pd" ] && ok "应用数据 md5 全部一致" || {
    no "应用数据 md5 不一致"; echo "    期望=$_o_pd 实际=$_np"
    echo "    --- 还原后 pd ---"; find "$T/pd" -type f | sed "s|$T/pd/||" | LC_ALL=C sort
}
grep -q "v2-modified" "$T/sd/Documents/报告 2026.txt" 2>/dev/null && ok "最新内容已重放" || no "内容不对"
[ -f "$T/sd/DCIM/Camera/中文 空格 截图.jpg" ] && ok "中文+空格文件还原成功" || no "中文+空格文件没还原"
[ -f "$T/sd/Movies/clip.mp4" ] && no "apply-deletes 没删掉已删文件" || ok "已删文件未被还原（apply-deletes 生效）"
[ -d "$T/sd/Android/data" ] && no "Android/data 被还原" || ok "Android/data 未被还原"
[ -d "$T/pd/com.oplus.encryption" ] && no "黑名单应用被还原" || ok "黑名单应用未被还原"
[ -f "$T/pd/com.test.alpha/lib/arm64/libfoo.so" ] && ok "应用 lib 目录已还原" || no "应用 lib 目录丢失"

hdr "6. 指定历史快照还原"
_first=$(snap1)
run restore "$_first" --yes > "$T/r2.log" 2>&1
r6=$?
[ "$r6" = "0" ] && ok "按快照ID还原 rc=0" || { no "指定快照还原 rc=$r6"; tail -20 "$T/r2.log"; }
[ -f "$T/sd/Movies/clip.mp4" ] && ok "第一版已删文件被找回" || no "快照1 的 clip.mp4 未找回"
grep -q "v2-modified" "$T/sd/Documents/报告 2026.txt" 2>/dev/null && no "回到旧快照却还是新内容" || ok "文件内容回到第一版"

hdr "7. CRLF 配置"
sed 's/$/\r/' "$T/base/config.conf" > "$T/base/config.conf.crlf"
mv "$T/base/config.conf.crlf" "$T/base/config.conf"
run backup > "$T/b6.log" 2>&1
r7=$?
[ "$r7" = "0" ] && ok "CRLF 配置仍能跑" || { no "CRLF 配置 rc=$r7"; tail -15 "$T/b6.log"; }
_bad=$(ls -1 "$T/disk" | tr -d 'A-Za-z0-9._-' | grep -c .)
[ "$_bad" = "0" ] && ok "硬盘上没有带控制字符的目录" || no "出现异常目录名"

hdr "8. 诊断 / 状态 / 保留策略"
run doctor > "$T/d1.log" 2>&1
[ $? = "0" ] && ok "doctor rc=0" || { no "doctor 失败"; tail -20 "$T/d1.log"; }
run status > "$T/s1.log" 2>&1
[ $? = "0" ] && ok "status rc=0" || no "status 失败"
grep -q "移动硬盘" "$T/s1.log" && ok "status 认出沙箱硬盘" || no "status 没认出沙箱硬盘"
run prune > "$T/p1.log" 2>&1
echo "  prune 后快照数: $(snaps)（KEEP_FULL=2）"

hdr "8.5 进度（进度条 / 速度）"
PGF="$T/base/state/progress"
[ -f "$PGF" ] && ok "进度文件已生成" || no "没有进度文件"
_pst=$(sed -n 's/^st=//p' "$PGF" 2>/dev/null)
[ "$_pst" = "done" ] && ok "备份终态是 done" || no "终态是 [$_pst]"
_ppc=$(sed -n 's/^pc=//p' "$PGF" 2>/dev/null)
[ "$_ppc" = "100" ] && ok "完成后百分比 100" || no "完成后百分比是 [$_ppc]"
_pdn=$(sed -n 's/^done=//p' "$PGF" 2>/dev/null)
[ "${_pdn:-0}" -gt 0 ] 2>/dev/null && ok "已完成字节 > 0" || no "已完成字节是 0"

# 运行中采样：mksh 下 stat 取大小、算术、后台子壳都要正常，
# 桌面 bash 跑通不代表这里跑通（`${e%|*}` 就是这么栽的）
mkdir -p "$T/pg"
OP15_BASE="$T/base" /system/bin/sh -c '
    . "$1/lib/common.sh" >/dev/null 2>&1
    prog_init 4000 "写入测试"
    prog_phase "写入测试"
    : > "$2/a.tar"
    prog_cur "$2/a.tar"
    prog_start
    i=0
    while [ $i -lt 7 ]; do
        dd if=/dev/zero bs=1024 count=100 >> "$2/a.tar" 2>/dev/null
        sleep 1
        i=$((i+1))
        [ $i = 4 ] && cp "$STATE/progress" "$2/mid.txt"
    done
    prog_commit "$2/a.tar"
    prog_finish done
' _ "$T/base" "$T/pg" >/dev/null 2>&1

MID="$T/pg/mid.txt"
[ -f "$MID" ] && ok "运行中采样出了中间进度" || no "没有中间进度快照"
_mst=$(sed -n 's/^st=//p' "$MID" 2>/dev/null)
[ "$_mst" = "running" ] && ok "运行中状态是 running" || no "运行中状态是 [$_mst]"
_msp=$(sed -n 's/^speed=//p' "$MID" 2>/dev/null)
[ "${_msp:-0}" -gt 0 ] 2>/dev/null && ok "运行中速度 > 0（${_msp}KB/s）" || no "运行中速度是 0"
_mdn=$(sed -n 's/^done=//p' "$MID" 2>/dev/null)
[ "${_mdn:-0}" -gt 0 ] 2>/dev/null && ok "运行中已完成字节在涨" || no "运行中已完成字节是 0"
_mpc=$(sed -n 's/^pc=//p' "$MID" 2>/dev/null)
[ "${_mpc:-0}" -lt 100 ] && ok "运行中不会提前 100%" || no "运行中已经 100%（pc=$_mpc）"

# 采样进程必须自己退出，不能在手机后台留一个死循环。
# 不能按进程名找：采样器是 `( prog_sampler ) &` 起的一个子 shell，没有 exec，
# /proc/<pid>/cmdline 里还是父进程的命令行，按名字永远搜不到它。
# （之前那句 `grep -c 'prog_sampler'` 其实匹配到了 grep 自己的命令行，是假阳性。）
# 改成行为判定：采样器活着就会每 2 秒把 progress 重写一次 st=running，
# 所以 4 秒后 st 仍然是 done，才说明它真的收工了。
sleep 4
_st2=$(sed -n 's/^st=//p' "$PGF" 2>/dev/null)
[ "$_st2" = "done" ] && ok "采样进程已退出（进度没被改回 running）" \
    || no "进度被改回 [$_st2]，采样进程还活着"
[ -f "$T/base/state/.prog.run" ] && no "运行标记 .prog.run 有残留" \
    || ok "运行标记 .prog.run 已清理"

hdr "8.7 日志不该一行两遍"
# watch.sh 起自动备份时是 `op15backup backup --auto >> "$LOGF" 2>&1`，
# 而 log() 里本来就会往 $LOGF 追加一次 —— 于是整段日志一行两遍。
# 真机 13:24 那次自动备份的日志整段都是重复的，出问题时极难看。
# 修法是 log() 先看 stderr 指向哪儿，已经就是 $LOGF 就不再写第二次。
# Must redirect to the engine's actual LOGF. A different file cannot reproduce
# the bug: the duplicate gets appended to LOGF, outside that test's observation.
DUP="$T/base/logs/op15backup-$(date +%Y%m%d).log"
: > "$DUP"
PATH="$T/fakebin:/system/bin" OP15_BASE="$T/base" OP15_CE_UNLOCKED=1 \
OP15_SDCARD_ROOT="$T/sd" OP15_APPDATA_DIR="$T/pd" OP15_USERDE_DIR="$T/de" \
    /system/bin/sh "$T/base/bin/op15backup" backup --files-only >> "$DUP" 2>&1
_nb=$(grep -c '备份开始' "$DUP" 2>/dev/null)
[ "${_nb:-0}" = "1" ] && ok "stderr 已指向日志文件时不再重复记一遍" \
    || no "「备份开始」出现了 ${_nb} 次（应为 1）"
_nt=$(grep -c '文件' "$DUP" 2>/dev/null)
_ntu=$(sort "$DUP" | uniq -d | grep -c .)
if [ "${_ntu:-0}" = "0" ]; then
    ok "日志里没有完全重复的行"
else
    no "还有 $_ntu 行是重复的"
    sort "$DUP" | uniq -d | head -20
fi

hdr "8.6 同一卷两条挂载（去重必须挑对的那条）"
# 真机上同一块 OTG 盘会同时出现在 /mnt/media_rw/<卷ID> 和 /storage/<卷ID>。
# 去重如果按「保留先出现的」，唯一能写的那条就会被挤掉 ——
# 表现就是「插着盘、面板也认得出文件系统，但一备份就说没有可写的盘」。
# root 会绕过普通权限位，所以这里用「有没有 OP15Backup」这一维验打分，
# 顺带盯住候选表的列数：加了一列却没在读取处多读一个变量时，
# 最后一列会整个塞进 $5，[ "$5" = 1 ] 永远不成立。
DD="$T/dd"
mkdir -p "$DD/m1/VOL1" "$DD/m2/VOL1/OP15Backup"
printf '/dev/sda1 %s/m1/VOL1 sdfat rw,nosuid 0 0\n/dev/sda1 %s/m2/VOL1 sdfat rw,nosuid 0 0\n' \
    "$DD" "$DD" > "$DD/mounts"
_pick=$(OP15_BASE="$T/base" OP15_MOUNTS="$DD/mounts" OP15_MOUNT_ROOTS="$DD/" \
    /system/bin/sh -c '. "$1/lib/common.sh" >/dev/null 2>&1; SSD_MOUNT=""; SSD_VID=""; find_ssd_mount' \
    _ "$T/base" 2>/dev/null)
[ "$_pick" = "$DD/m2/VOL1" ] && ok "同卷两条时选中已有备份目录的那条" || no "选错挂载点：[$_pick]"

# 候选表本身必须是一条一行、六列（原因里带空格也不能裂开）
wc -l < "$T/base/state/.cands" >/dev/null 2>&1
_cw=$(awk -F'|' 'NF { print NF; exit }' "$T/base/state/.cands" 2>/dev/null)
[ "$_cw" = "6" ] && ok "候选表是 6 列" || no "候选表列数是 [$_cw]（应为 6）"

hdr "9. 收尾清理"
rm -rf "$T"
if [ -n "$EXTERNAL_DISK" ]; then
    case "$EXTERNAL_DISK" in "$OP15_TEST_DISK_PARENT"/.op15-e2e.*) rm -rf "$EXTERNAL_DISK" ;; esac
fi
[ ! -d "$T" ] && ok "沙箱已清理" || no "沙箱残留"

hdr "结果"
echo "  通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" = "0" ] && echo "  ✅ 真机全流程通过" || echo "  ❌ 有失败项"
exit $FAIL
