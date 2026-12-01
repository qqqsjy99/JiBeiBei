#!/system/bin/sh
# Read-only real CE/DE metadata scan. Run in PID 1's mount namespace as root.
# Scratch files and progress stay private; no tar, restore or production writes.
SRC=${1:-/data/adb/op15_backup}
T=$(mktemp -d /data/local/tmp/op15-metadata.XXXXXX) || exit 1
trap 'rm -rf "$T"' EXIT
cp -R "$SRC/lib" "$T/" || exit 1
cp "$SRC/config.conf" "$T/config.conf" || exit 1
printf '\nAUTO_BACKUP=0\nNOTIFY=0\n' >> "$T/config.conf"
export OP15_BASE="$T"
. "$T/lib/common.sh"
. "$T/lib/manifest.sh"
PASS=0; FAIL=0
for KIND in appdata userde; do
    case "$KIND" in appdata) ROOT="$APPDATA_DIR" ;; userde) ROOT="$USERDE_DIR" ;; esac
    echo "$(date): readonly metadata $KIND, engine=$MODVER"
    if manifest_build_appex "$ROOT" "$T/$KIND.tsv" &&
        awk -F "$TAB" -v kind="$KIND" '{split($3,parts,"/"); apps[parts[1]]=1; bytes+=$1}
            END {for(pkg in apps)n++; printf "%s: files=%d packages=%d bytes=%.0f\n",kind,NR,n,bytes}' "$T/$KIND.tsv"; then
        PASS=$((PASS+1))
        echo "[PASS] $KIND 真实应用目录属性完整扫描"
    else
        FAIL=$((FAIL+1))
        echo "[FAIL] $KIND 真实应用目录属性扫描失败"
    fi
    rm -f "$T/$KIND.tsv"
done
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" = 0 ]
