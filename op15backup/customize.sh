#!/system/bin/sh
# OP15 一键备份 - 安装脚本
# 兼容 Magisk / KernelSU / APatch：三个框架提供的函数不完全一致，缺什么补什么

SKIPUNZIP=0
# 允许覆盖只为了能在电脑上模拟一次安装（验证部署结果和兜底函数），
# 刷入时环境里没有这个变量，用的就是标准路径。
BASE=${OP15_BASE:-/data/adb/op15_backup}
[ -n "$MODPATH" ] || MODPATH="${0%/*}"

if ! command -v ui_print >/dev/null 2>&1; then
    ui_print() { echo "$1"; }
fi
# 兜底实现必须严格对齐 Magisk 官方的参数顺序，否则下面所有调用都是错的：
#   set_perm <文件> <uid> <gid> <模式>
#   set_perm_recursive <目录> <uid> <gid> <目录模式> <文件模式>
# 之前写成了 (uid, gid, mode, file)，一旦走到兜底分支，chmod 打的是 "0" 这个
# 不存在的路径，所有脚本都没了执行位 —— 表现出来就是「模块装上了但命令不存在」。
if ! command -v set_perm >/dev/null 2>&1; then
    set_perm() { chown "$2:$3" "$1" 2>/dev/null; chmod "$4" "$1" 2>/dev/null; }
fi
if ! command -v set_perm_recursive >/dev/null 2>&1; then
    set_perm_recursive() {
        chown -R "$2:$3" "$1" 2>/dev/null
        find "$1" -type d -exec chmod "$4" {} + 2>/dev/null
        find "$1" -type f -exec chmod "$5" {} + 2>/dev/null
    }
fi

ui_print "*******************************"
_bundle_ver=$(sed -n 's/^version=v//p' "$MODPATH/module.prop")
ui_print "  OP15 一键备份 v$_bundle_ver"
ui_print "  移动硬盘增量备份 / 还原"
ui_print "*******************************"

# 权限标准化
set_perm_recursive "$MODPATH" 0 0 0755 0644
for f in "$MODPATH"/service.sh "$MODPATH"/customize.sh "$MODPATH"/uninstall.sh \
         "$MODPATH"/action.sh "$MODPATH"/bin/* \
         "$MODPATH"/system/bin/op15backup "$MODPATH"/lib/*.sh; do
  [ -e "$f" ] && set_perm "$f" 0 0 0755
done

ui_print "- 部署运行目录 $BASE"
mkdir -p "$BASE" "$BASE/lib" "$BASE/bin" "$BASE/logs" "$BASE/state"

# 与 APK 共用受锁保护的部署流程，避免备份中途被覆盖脚本。
if [ -f "$BASE/config.conf" ]; then
  ui_print "- 检测到已有配置，保留不变"
else
  ui_print "- 将写入默认配置 $BASE/config.conf"
fi
printf '%s\n' "$_bundle_ver" > "$MODPATH/VERSION"
if ! OP15_BASE="$BASE" sh "$MODPATH/bin/op15deploy" "$MODPATH"; then
  ui_print "! 脚本部署失败或正在运行任务，请结束任务后重新安装"
  exit 1
fi

chmod 755 "$BASE/bin/op15backup" "$BASE/bin/op15bg" 2>/dev/null
chmod 755 "$BASE"/lib/*.sh 2>/dev/null
chmod 600 "$BASE/config.conf" 2>/dev/null

# 清理旧模块残留
rm -rf /data/adb/modules/op15backup/disable 2>/dev/null

ui_print "- 检测 root 环境"
if [ -d /data/adb/magisk ]; then
  ui_print "  Magisk 已就绪"
elif [ -d /data/adb/ksu ] || [ -d /data/adb/ap ]; then
  ui_print "  KernelSU/APatch 已就绪"
else
  ui_print "  ! 未识别到 root 框架，命令可能不可用"
fi

ui_print "- 安装完成，重启手机后生效"
ui_print "- 模块卡片上的「打开」= 控制面板（一键备份/还原）"
ui_print "- 模块卡片上的「执行」= 立刻增量备份"
ui_print "- 命令行: su -c op15backup backup"
ui_print "- 帮助: su -c op15backup help"

# 命令入口权限：模块 system/bin 里的文件必须是可执行的，
# 否则 overlay 到 /system/bin 后 su -c op15backup 会报 permission denied
chmod 755 "$MODPATH"/system/bin/op15backup 2>/dev/null
chmod 755 "$MODPATH"/bin/op15backup "$MODPATH"/bin/op15bg 2>/dev/null
chmod 755 "$MODPATH"/lib/*.sh 2>/dev/null
chmod 755 "$MODPATH"/service.sh "$MODPATH"/uninstall.sh "$MODPATH"/action.sh 2>/dev/null

# 模块面板（KernelSU / SukiSU / APatch 会在模块卡片上显示「打开」按钮）
# 面板拆成 index.html + style.css + app.js 三个文件：
# 早期版本把样式和脚本内联在 index.html 里，而部分管理器的 WebView 带 CSP
# 限制（script-src 'self'），内联脚本会被直接拦掉，表现就是「页面出来了但
# 点什么都没反应」。拆成独立文件后不受 CSP 影响。
chmod -R 755 "$MODPATH"/webroot 2>/dev/null
chmod 644 "$MODPATH"/webroot/index.html "$MODPATH"/webroot/style.css "$MODPATH"/webroot/app.js 2>/dev/null

# ---- 部署校验 ----
# 拷不全的话模块会「装上了但用不了」，还不如当场报出来。
# 不校验的后果是用户重启完才发现 su -c op15backup 报 not found，
# 然后开始怀疑 root、怀疑模块没启用，其实只是文件没拷进去。
_deploy_bad=""
for _f in "$BASE/lib/common.sh" "$BASE/lib/backup.sh" "$BASE/lib/restore.sh" \
          "$BASE/lib/manifest.sh" "$BASE/lib/ui.sh" "$BASE/lib/watch.sh" \
          "$BASE/bin/op15backup" "$BASE/bin/op15bg" "$BASE/config.conf"; do
    [ -s "$_f" ] || _deploy_bad="$_deploy_bad ${_f##*/}"
done
[ -x "$BASE/bin/op15backup" ] || _deploy_bad="$_deploy_bad 入口不可执行"
[ -x "$BASE/bin/op15bg" ] || _deploy_bad="$_deploy_bad 后台启动器不可执行"

# 面板少一个文件就是空白页 / 按钮不动，也必须查
for _f in index.html style.css app.js; do
    [ -s "$MODPATH/webroot/$_f" ] || _deploy_bad="$_deploy_bad webroot/$_f"
done

if [ -n "$_deploy_bad" ]; then
    ui_print "! 部署不完整，缺少：$_deploy_bad"
    ui_print "! 常见原因：/data 空间不足，或压缩包在传输中被截断"
    ui_print "! 清出空间后重新刷入即可，已备份的数据不受影响"
    if command -v abort >/dev/null 2>&1; then
        abort "部署失败"
    fi
    exit 1
fi
ui_print "- 部署校验通过"
