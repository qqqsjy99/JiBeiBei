#!/bin/sh
# 把模块的脚本同步进 APK 的 assets，实现「不刷模块也能用」。
# 手抄一份的下场是两边越改越不一样，所以每次改完 op15backup/ 都跑一下这个。
set -e
cd "$(dirname "$0")" || exit 1
SRC=../op15backup
DST=app/src/main/assets/op15
rm -rf "$DST"
mkdir -p "$DST/lib" "$DST/bin" "$DST/config"
cp "$SRC"/lib/*.sh "$DST/lib/"
cp "$SRC"/bin/op15backup "$SRC"/bin/op15bg "$SRC"/bin/op15deploy "$DST/bin/"
cp "$SRC"/config/config.conf "$DST/config/"
cp "$SRC"/module.prop "$DST/module.prop"
chmod 644 "$DST"/lib/*.sh "$DST"/config/config.conf
chmod 644 "$DST"/module.prop
chmod 755 "$DST"/bin/*
VER=$(sed -n 's/^version=v//p' "$SRC/module.prop")
printf '%s\n' "$VER" > "$DST/VERSION"
echo "assets 已同步，模块版本 $VER，文件数 $(find "$DST" -type f | wc -l | tr -d ' ')"
