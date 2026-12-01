#!/system/bin/sh
# 开机后启动移动硬盘监听（自动备份）

MODDIR=${0%/*}
BASE=/data/adb/op15_backup

# 等系统起完（ColorOS 开机较慢）
sleep 30

[ -f "$BASE/lib/watch.sh" ] || exit 0
[ -f "$BASE/config.conf" ] || exit 0

# 直接在当前进程跑循环（Magisk 的 service 阶段不阻塞开机）
exec /system/bin/sh "$BASE/lib/watch.sh"
