#!/system/bin/sh
# Real Android/toybox regression for bounded source rechecks. Uses only a
# private /data/local/tmp directory and never touches production snapshots.
SRC=${1:-/data/adb/op15_backup}
T=$(mktemp -d /data/local/tmp/op15-recheck.XXXXXX) || exit 1
trap 'rm -rf "$T"' EXIT HUP INT TERM
mkdir -p "$T/root" "$T/logs" "$T/state" || exit 1
cp -R "$SRC/lib" "$T/lib" || exit 1
cp "$SRC/config.conf" "$T/config.conf" || exit 1

cat > "$T/root/stable" <<EOF
stable value
EOF
cat > "$T/root/changed" <<EOF
old value
EOF
cat > "$T/root/gone" <<EOF
disappears during capture
EOF

OP15_BASE="$T" /system/bin/sh -c '
    . "$OP15_BASE/lib/common.sh"
    . "$OP15_BASE/lib/manifest.sh"
    root="$OP15_BASE/root"
    man="$OP15_BASE/manifest"
    list="$OP15_BASE/list"
    manifest_build "$root" "$man" || exit 2
    cut -f3 "$man" > "$list"
    verify_source_stable "$root" "$man" "$list" "$OP15_BASE/changed-paths" || exit 3
    [ ! -s "$OP15_BASE/changed-paths" ] || exit 4

    printf "new value" > "$root/changed"
    rm -f "$root/gone"
    if verify_source_stable "$root" "$man" "$list" "$OP15_BASE/changed-paths"; then
        exit 5
    fi
    grep -qx "changed" "$OP15_BASE/changed-paths" || exit 6
    grep -qx "gone" "$OP15_BASE/changed-paths" || exit 7
    ! grep -qx "stable" "$OP15_BASE/changed-paths" || exit 8
' || exit $?

echo "[PASS] Android 文件复查：稳定文件通过，变化与消失文件精确列出"
echo "通过 1 项，失败 0 项"
