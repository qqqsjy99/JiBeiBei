#!/system/bin/sh
# OP15 一键备份 - 模块卡片的「执行」按钮
# 点一下做一次备份（有基线就走增量）；没有硬盘就打印原因，不做任何事。

BASE=/data/adb/op15_backup
BIN="$BASE/bin/op15backup"
BG="$BASE/bin/op15bg"
LOG="$BASE/state/task.log"
DONE="$BASE/state/task.done"

if [ ! -f "$BIN" ]; then
    echo "运行目录缺失：$BASE"
    echo "请重新刷入模块并重启"
    exit 1
fi

if [ ! -f "$BASE/config.conf" ]; then
    echo "配置文件缺失：$BASE/config.conf"
    exit 1
fi

# 正在跑就别叠加。只认手里有活进程的锁，
# 进程被 kill 后残留的目录不能让「执行」按钮一直被挡。
_lp=$(cat "$BASE/state/backup.lock/pid" 2>/dev/null)
case "$_lp" in ''|*[!0-9]*) _lp="" ;; esac
if [ -n "$_lp" ] && kill -0 "$_lp" 2>/dev/null; then
    echo "已有备份任务在跑（pid ${_lp}），请稍候"
    echo "（可在模块面板的「打开」里看进度）"
    exit 0
fi

MNT=$("$BIN" _detect 2>/dev/null)
_drc=$?
if [ -z "$MNT" ]; then
    case "$_drc" in
        3)
            echo "检测到多块可写硬盘，无法判断该用哪一块"
            echo "请在 $BASE/config.conf 里设置 SSD_VID=\"卷ID\""
            echo "（卷ID 用 su -c op15backup doctor 查看）"
            ;;
        2)
            echo "没找到 SSD_VID 指定的那块硬盘"
            echo "确认硬盘已插好，或把配置里的 SSD_VID 清空"
            ;;
        *)
            echo "未检测到移动硬盘"
            echo ""
            echo "请确认："
            echo "  1. 硬盘已插好（C 口）"
            echo "  2. 设置 → 其他设置 → OTG 连接 已打开"
            echo "  3. 硬盘格式为 exFAT"
            ;;
    esac
    exit 1
fi

echo "硬盘：$MNT"
echo "开始备份…"
echo ""

# 不在这里前台跑。
# 首次全量要写约 190GB、跑几个小时，这个控制台一关（切后台 / 管理器
# 回收界面），同一个进程组会被一起收走，几个小时的写入就白费了。
# op15bg 用 setsid 另开会话，和这里彻底脱钩；下面只等一小会儿把开头打出来。
if [ -f "$BG" ]; then
    /system/bin/sh "$BG" backup
else
    # 老版本没有这个脚本时的兜底
    ( "$BIN" backup > "$LOG" 2>&1; echo $? > "$DONE" ) >/dev/null 2>&1 < /dev/null &
fi

_i=0
while [ "$_i" -lt 20 ]; do
    sleep 1
    _i=$((_i + 1))
    [ -s "$DONE" ] && break
done

tail -n 40 "$LOG" 2>/dev/null
echo ""

if [ -s "$DONE" ]; then
    rc=$(cat "$DONE" 2>/dev/null)
    case "$rc" in ''|*[!0-9]*) rc=1 ;; esac
    case "$rc" in
        0) echo "备份完成" ;;
        3) echo "有别的任务正在运行（还原或备份），请稍后再试" ;;
        4) echo "手机还没解锁过，应用数据读不到；解锁屏幕后再点一次" ;;
        *) echo "备份失败，退出码 $rc"; echo "查看日志：su -c op15backup logs" ;;
    esac
    exit "$rc"
fi

echo "备份量较大，已转入后台继续运行（关掉这个界面也不会中断）。"
echo "进度请用模块卡片上的「打开」查看，或 su -c op15backup logs"
exit 0
