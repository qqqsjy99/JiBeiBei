#!/system/bin/sh
# OP15 一键备份 - 移动硬盘监听（插盘自动备份）

BASE=${OP15_BASE:-/data/adb/op15_backup}
. "$BASE/lib/environment.sh" || exit 8
op15_global_mounts "$BASE/lib/watch.sh" "$@" || exit $?
. "$BASE/lib/common.sh"

[ "$AUTO_BACKUP" = "1" ] || { log "自动备份已关闭，监听退出"; exit 0; }

# 开机服务与 App 可能同时启动监听，只允许一个监听进程存活。
_backup_lock="$LOCKD"
LOCKD="$STATE/watch.lock"
acquire_lock || exit 0
LOCKD="$_backup_lock"

# 开机保护期（此时往往还没首次解锁，CE 存储不可读）
if [ "${OP15_WATCH_NOW:-0}" != 1 ] && [ "${BOOT_DELAY:-60}" -gt 0 ]; then
    sleep "$BOOT_DELAY"
fi

# 只在备份/还原开始时清过期日志的话，一直不备份的机器日志会一直留着。
# 监听每次开机都会起来，顺手清一次。
clean_logs

log "监听启动：间隔 ${WATCH_INTERVAL}s，电量阈值 ${BATTERY_MIN}%"

_prev=""
[ "${OP15_WATCH_SKIP_PRESENT:-0}" != 1 ] || _prev=$(find_ssd_mount 0 1 2>/dev/null)
_fails=0

while true; do
    sleep "$WATCH_INTERVAL"

    # 每轮重读一次开关：配置是进程启动时 source 的，APP 里关掉自动备份后，
    # 这个已经在跑的循环如果不看文件，插盘照样会备份（开关形同虚设）。
    _auto=$(sed -n 's/^AUTO_BACKUP=["'\'']*\([01]\).*/\1/p' "$BASE/config.conf" 2>/dev/null | head -1)
    if [ "$_auto" = "0" ]; then
        log "自动备份已在设置里关闭，监听退出"
        exit 0
    fi

    # 已经认过这块盘，就先做最轻的存活检查。
    # find_ssd_mount 会对每个候选盘做一次真实写入测试（mkdir + rmdir），
    # 每 12 秒往硬盘上写一次纯属浪费，还会让盘一直没法进入休眠。
    # 盘被拔掉后目录会消失，那时才重新扫描。
    if [ -n "$_prev" ] && [ -d "$_prev" ]; then
        continue
    fi

    _cur=$(find_ssd_mount 0 1 2>/dev/null)

    if [ -z "$_cur" ]; then
        [ -n "$_prev" ] && log "移动硬盘已拔出"
        _prev=""
        _fails=0
        continue
    fi

    # 同一块盘只触发一次，拔出后才会重新触发
    [ "$_cur" = "$_prev" ] && continue

    _prev="$_cur"
    log "检测到移动硬盘 ${_cur}，开始自动备份"

    # 直接用运行目录里的入口，不要走 /system/bin 的 overlay：
    # 模块刚更新、overlay 还没重建时那边可能指向旧文件。
    # Use the same locked worker as the App, synchronously. It clears stale
    # completion state only after taking the main lock and publishes the actual
    # result before releasing it; an earlier manual task must not remain in UI.
    "${OP15_SH:-/system/bin/sh}" "$BASE/bin/op15bg" --child backup --auto
    _rc=$?

    if [ "$_rc" = "0" ]; then
        log "自动备份完成"
        _fails=0
        continue
    fi

    # 6 means a committed snapshot with explicit omissions, not a failed write.
    # Retrying it as a failure every two minutes creates multiple huge chains
    # on a live phone. Preserve the warning and wait for the next insertion or
    # a deliberate manual retry; never clear the omission indication here.
    if [ "$_rc" = 6 ]; then
        log "自动备份已完成但有应用遗漏；本次插盘不重复写盘，请查看扫描报告后重试"
        _fails=0
        continue
    fi

    if [ "$_rc" = 9 ]; then
        log "发现微信外部备份，等待备份页确认，本次插盘不自动重复写盘"
        continue
    fi

    # 3 = 有别的任务在跑（还原 / 手动备份）。这不是失败，
    # 不能计入失败次数：还原一次可能十几分钟，连着几次撞上就会让
    # 自动备份以为「连续失败 5 次」而永久停掉。
    if [ "$_rc" = "3" ]; then
        log "另一个任务正在运行（还原或手动备份），稍后重试"
        _prev=""
        continue
    fi

    # 未解锁/电量不足属于稍后可恢复的条件，不累计成连续故障。
    if [ "$_rc" = 4 ] || [ "$_rc" = 5 ]; then
        log "等待解锁或充电，稍后重试"
        sleep 120
        _prev=""
        continue
    fi

    _fails=$((_fails + 1))
    log "自动备份失败 rc=${_rc}（第 $_fails 次）"

    if [ "$_fails" -ge 5 ]; then
        log "连续失败 5 次，停止重试，请重新插拔硬盘"
        notify "自动备份已停止" "连续失败 5 次，请解锁手机或检查硬盘后重新插拔"
    else
        # 未解锁 / 临时错误：等一会儿再试
        sleep 120
        _prev=""
    fi
done
