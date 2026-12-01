#!/system/bin/sh
# 卸载：保留 /data/adb/op15_backup（配置与日志），只清理运行锁
rm -rf /data/adb/op15_backup/state/backup.lock 2>/dev/null
exit 0
