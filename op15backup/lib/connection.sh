#!/system/bin/sh
# Called only after environment.sh joins init's mount namespace. Never traverse
# a volume's files or inspect block devices just to publish connection status.
cmd_volumes() {
    if [ -n "${OP15_MOUNTS:-}" ]; then
        awk '$2 ~ /^\/mnt\/media_rw\// || $2 ~ /^\/storage\// {if($2 !~ /^\/storage\/emulated/)print $1 "|" $2 "|" $3 "|" $4}' "$OP15_MOUNTS" | LC_ALL=C sort
    else
        awk '{fs="";for(i=7;i<=NF;i++)if($i=="-"){fs=$(i+1);break}
            if (($5 ~ /^\/mnt\/media_rw\// || $5 ~ /^\/storage\//) && $5 !~ /^\/storage\/(emulated|self)/ && fs ~ /^(exfat|exfatfs|texfat|sdfat|vfat|msdos|ntfs|ntfs3|tntfs|fuseblk|fuse)$/) {print $1 "|" $3 "|" $5 "|" fs}}' /proc/self/mountinfo
    fi
}
cmd_connection() {
    local cn_mount cn_label
    cn_mount=$(find_ssd_mount 1 1 2>/dev/null)
    cn_label=''
    if [ -n "$cn_mount" ]; then
        cn_label=$(cat "$STATE/.label-${cn_mount##*/}" 2>/dev/null)
        [ -n "$cn_label" ] || cn_label=$(awk -F "$TAB" -v v="${cn_mount##*/}" '$1==v {print $2;exit}' "$REGISTRY" 2>/dev/null)
        [ -n "$cn_label" ] || cn_label="${cn_mount##*/}"
    fi
    printf 'disk=%s\ndiskv=%s\ndisklabel=%s\ndisktype=%s\n' "$cn_mount" "${cn_mount##*/}" "$cn_label" "$(fs_type_of "$cn_mount")"
}
# Explicitly requested by the user in the WeChat panel, never part of detection.
cmd_external_size() {
    local es_mount es_path es_kb es_tmp
    es_mount=$(find_ssd_mount 1 1 2>/dev/null)
    [ -n "$es_mount" ] && [ "${es_mount##*/}" = "$1" ] || { echo '硬盘已变化，请重新识别'; return 2; }
    find_wechat_backup "$es_mount" | while IFS= read -r es_path; do
        es_tmp=$(mktemp "$STATE/.external-size.XXXXXX") || exit 1
        if ! du -sk "$es_path" > "$es_tmp" 2>/dev/null; then rm -f "$es_tmp"; exit 1; fi
        es_kb=$(awk '$1 ~ /^[0-9]+$/ {printf "%.0f",$1;exit}' "$es_tmp")
        rm -f "$es_tmp"
        [ -n "$es_kb" ] && [ -d "$es_mount" ] || exit 1
        printf 'external\twechat\t%s\t%s\t%s\n' "${es_path#"$es_mount"/}" "$(wechat_policy "$es_mount")" "$es_kb"
    done
}
