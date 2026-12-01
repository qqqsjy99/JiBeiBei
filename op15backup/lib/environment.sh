#!/system/bin/sh
# Android app-spawned su can retain the app's isolated /data/data mounts.
# UID 0 and setsid do not change the mount namespace. Normalize all engine,
# background-worker and watcher entry points before reading configuration/data.
op15_is_android() { [ -x /system/bin/sh ] && [ -d /proc/1/ns ]; }

op15_global_mounts() {  # <absolute entry script> [arguments...]
    op15_is_android || return 0
    local current target probe
    current=$(readlink /proc/$$/ns/mnt 2>/dev/null)
    target=$(readlink /proc/1/ns/mnt 2>/dev/null)
    if [ -n "$current" ] && [ "$current" = "$target" ]; then
        return 0
    fi
    # An attempted exec must never re-run a mutating command in a loop. Do not
    # fall back to the isolated view if joining init's namespace is denied.
    if [ "${OP15_NS_ATTEMPTED:-0}" = 1 ] || [ -z "$target" ] || ! command -v nsenter >/dev/null 2>&1; then
        echo "[FAIL] 无法取得系统挂载视图；已停止操作，避免只备份当前应用可见的数据。请检查 root 管理器的挂载命名空间与权限。" >&2
        return 8
    fi
    probe=$(nsenter -t 1 -m -- /system/bin/sh -c 'readlink /proc/$$/ns/mnt' 2>/dev/null)
    if [ "$probe" != "$target" ]; then
        echo "[FAIL] root 无法进入系统挂载视图（当前=${current:-未知}，系统=$target）；尚未开始读写备份。" >&2
        return 8
    fi
    export OP15_NS_ATTEMPTED=1
    exec nsenter -t 1 -m -- /system/bin/sh "$@"
}
