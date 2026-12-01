#!/system/bin/sh

# Export one user-file path from a snapshot chain into this App's private cache.
# It never extracts the whole archive or writes to the mounted storage.
cmd_media_export() {
    local me_id="$1" me_rel="$2" me_mount me_snapdir me_cache me_ext me_key
    local me_tmp me_out me_src me_base me_uid me_identity me_found=0
    local me_expected me_actual me_need_kb me_avail_kb me_owner
    valid_snapshot_id "$me_id" || { echo '无效的时间点'; return 2; }
    safe_relative_path "$me_rel" || { echo '无效的备份文件路径'; return 2; }
    case "$me_rel" in *"$TAB"*|*'
'*) echo '无效的备份文件路径'; return 2 ;; esac

    me_mount=$(find_ssd_mount 0 1 2>/dev/null) || return 1
    [ -n "$me_mount" ] || { echo '请先连接硬盘'; return 2; }
    SNAPDIR="$me_mount/$BACKUP_NAME/snapshots"
    TARGET="$me_id"
    [ -d "$SNAPDIR/$TARGET" ] || { echo '时间点不存在或硬盘已变化'; return 1; }
    resolve_restore_chain || { echo '备份链不完整，无法预览此文件'; return 1; }

    me_expected=$(awk -F "$TAB" -v p="$me_rel" '$3==p {print $1; found=1; exit} END{exit !found}' \
        "$SNAPDIR/$TARGET/manifest/sdcard.tsv") || {
        echo '这个时间点没有该用户文件'; return 1;
    }
    case "$me_expected" in ''|*[!0-9]*) echo '备份清单中的文件大小无效'; return 1 ;; esac
    num_gt "$me_expected" 0 || { echo '备份清单中的文件为空，无法预览'; return 1; }

    me_cache="${OP15_PREVIEW_ROOT:-/data/user/0/dev.op15.control/cache/op15-preview}"
    umask 077
    mkdir -p "$me_cache" || { echo '无法创建预览缓存'; return 1; }
    me_owner=$(stat -c '%u:%g' /data/user/0/dev.op15.control 2>/dev/null)
    [ -z "$me_owner" ] || chown "$me_owner" "$me_cache" 2>/dev/null || true
    chmod 0700 "$me_cache" 2>/dev/null || true
    me_ext=${me_rel##*.}
    me_ext=$(printf '%s' "$me_ext" | LC_ALL=C tr 'A-Z' 'a-z')
    case "$me_ext" in
        jpg|jpeg|png|heic|heif|webp|gif|bmp|avif|mp4|mkv|mov|webm|3gp|m4v|avi|flv|ts|m4a|aac|mp3|wav|ogg|opus|flac) ;;
        *) echo '此文件类型不支持预览'; return 2 ;;
    esac
    me_identity=$(mount_identity "$me_mount")
    me_key=$(printf '%s\n' "$me_identity|$me_id|$me_rel" | cksum | awk '{print $1"-"$2}')
    me_out="$me_cache/$me_key.$me_ext"
    if [ -s "$me_out" ]; then
        printf 'file=%s\n' "$me_out"
        return 0
    fi

    # Previewing a large video duplicates it into the App cache. Refuse before
    # writing if the selected volume itself does not fit, and evict only old
    # preview copies when they are the reason for a low-space result.
    # Leave room for App/temp writes after extraction starts.
    me_need_kb=$(( $(b2k "$me_expected") + 262144 ))
    me_avail_kb=$(df -Pk "$me_cache" 2>/dev/null | awk 'NR==2 {print $4; exit}')
    case "$me_avail_kb" in ''|*[!0-9]*) me_avail_kb=0 ;; esac
    if ! num_gt "$me_avail_kb" "$me_need_kb"; then
        find "$me_cache" -maxdepth 1 -type f -name '.*.part' -delete 2>/dev/null || true
        find "$me_cache" -maxdepth 1 -type f -name '*.*' -exec ls -t {} + 2>/dev/null |
            while IFS= read -r me_src; do
                [ -n "$me_src" ] || continue
                rm -f "$me_src"
                me_avail_kb=$(df -Pk "$me_cache" 2>/dev/null | awk 'NR==2 {print $4; exit}')
                case "$me_avail_kb" in ''|*[!0-9]*) me_avail_kb=0 ;; esac
                num_gt "$me_avail_kb" "$me_need_kb" && break
            done
        me_avail_kb=$(df -Pk "$me_cache" 2>/dev/null | awk 'NR==2 {print $4; exit}')
        case "$me_avail_kb" in ''|*[!0-9]*) me_avail_kb=0 ;; esac
    fi
    if ! num_gt "$me_avail_kb" "$me_need_kb"; then
        echo '手机内部空间不足，无法临时打开这个备份文件'
        return 1
    fi

    me_tmp="$me_cache/.$me_key.$$.part"
    rm -f "$me_tmp"
    # REV_CHAIN is newest-to-oldest. The first archive containing this exact
    # path is therefore the version visible at the requested time point.
    for me_src in $REV_CHAIN; do
        me_base="$SNAPDIR/$me_src/sdcard/data"
        if [ -s "$me_base.tar" ]; then
            tar -xOf "$me_base.tar" -- "$me_rel" > "$me_tmp" 2>/dev/null || true
        else
            set -- "$me_base".part-*
            [ -e "$1" ] || continue
            cat "$me_base".part-* 2>/dev/null | tar -xOf - -- "$me_rel" > "$me_tmp" 2>/dev/null || true
        fi
        me_actual=$(stat -c %s "$me_tmp" 2>/dev/null)
        if [ "$me_actual" = "$me_expected" ]; then me_found=1; break; fi
        rm -f "$me_tmp"
    done
    if [ "$me_found" != 1 ]; then
        rm -f "$me_tmp"
        echo '归档中的文件缺失或大小不一致，无法预览'
        return 1
    fi
    mount_identity_matches "$me_mount" "$me_identity" || {
        rm -f "$me_tmp"; echo '硬盘已断开，预览已取消'; return 1;
    }
    mv -f "$me_tmp" "$me_out" || { rm -f "$me_tmp"; echo '无法保存预览文件'; return 1; }
    chmod 0644 "$me_out" 2>/dev/null || true
    me_uid="$me_owner"
    [ -z "$me_uid" ] || chown "$me_uid" "$me_out" 2>/dev/null || true
    restorecon "$me_out" >/dev/null 2>&1 || true
    printf 'file=%s\n' "$me_out"
}

# Rebuild a directly playable mirror for one snapshot. The tar chain remains
# the authoritative restore source; this companion directory exists so Android
# file managers, galleries and video players can open ordinary media files.
cmd_media_export_all() {
    local me_id="${1:-}" me_mount me_snapdir me_src me_out me_root me_work me_list me_media_list me_marker
    local me_expected_files me_expected_bytes me_chain_order me_count me_bytes
    local me_need_kb me_avail_kb me_identity me_paths me_actual_stats

    valid_snapshot_id "$me_id" || { echo '无效的时间点'; return 2; }
    me_mount=$(find_ssd_mount 0 1 2>/dev/null) || return 1
    [ -n "$me_mount" ] || { echo '请先连接硬盘'; return 2; }
    me_snapdir="$me_mount/$BACKUP_NAME/snapshots"
    SNAPDIR="$me_snapdir"
    TARGET="$me_id"
    [ -d "$me_snapdir/$TARGET" ] || { echo '时间点不存在或硬盘已变化'; return 1; }
    resolve_restore_chain || { echo '备份链不完整，无法导出媒体原件'; return 1; }

    me_out="$me_mount/$BACKUP_NAME/可播放媒体/$TARGET"
    me_root="$me_mount/$BACKUP_NAME/可播放媒体"
    me_marker="$me_out/.complete"
    me_work="$me_root/.$TARGET.staging.$$"
    me_list="$me_work/.media-paths.$$"
    me_media_list="$me_work/.media.$$"
    me_paths="$me_work/.media-check.$$"
    me_actual_stats="$me_work/.media-stats.$$"
    mkdir -p "$me_root" || { echo '无法创建可播放媒体目录'; return 1; }

    me_expected_files=$(awk -F "$TAB" '
        $1 > 0 &&
        tolower($3) ~ /\.(jpg|jpeg|png|heic|heif|webp|gif|bmp|avif|mp4|m4v|mkv|mov|webm|3gp|avi|flv|ts|m4a|aac|mp3|wav|ogg|opus|flac|amr)$/ &&
        $3 !~ /(^|\/)\.thumbnails\// {n++} END{print n+0}
    ' "$me_snapdir/$TARGET/manifest/sdcard.tsv") || { echo '无法读取媒体清单'; return 1; }
    [ "$me_expected_files" -gt 0 ] || { echo '这个时间点没有可播放媒体文件'; return 1; }
    me_expected_bytes=$(awk -F "$TAB" '
        $1 > 0 &&
        tolower($3) ~ /\.(jpg|jpeg|png|heic|heif|webp|gif|bmp|avif|mp4|m4v|mkv|mov|webm|3gp|avi|flv|ts|m4a|aac|mp3|wav|ogg|opus|flac|amr)$/ &&
        $3 !~ /(^|\/)\.thumbnails\// {s += $1} END{printf "%.0f", s}
    ' "$me_snapdir/$TARGET/manifest/sdcard.tsv") || { echo '无法统计媒体容量'; return 1; }

    if [ -f "$me_marker" ] &&
       [ "$(sed -n 's/^files=//p' "$me_marker" | head -n 1)" = "$me_expected_files" ] &&
       [ "$(sed -n 's/^bytes=//p' "$me_marker" | head -n 1)" = "$me_expected_bytes" ]; then
        printf 'dir=%s\nfiles=%s\nbytes=%s\nreused=1\n' "$me_out" "$me_expected_files" "$me_expected_bytes"
        return 0
    fi

    me_need_kb=$(( $(b2k "$me_expected_bytes") + 262144 ))
    me_avail_kb=$(free_kb_disk "$me_mount" "$me_root")
    if ! num_gt "$me_avail_kb" "$me_need_kb"; then
        echo '硬盘剩余空间不足，无法生成可播放媒体副本'
        return 1
    fi
    me_identity=$(mount_identity "$me_mount")

    rm -rf "$me_work"
    mkdir -p "$me_work" || { echo '无法创建媒体副本临时目录'; return 1; }
    awk -F "$TAB" -v OFS="$TAB" '
        $1 > 0 &&
        tolower($3) ~ /\.(jpg|jpeg|png|heic|heif|webp|gif|bmp|avif|mp4|m4v|mkv|mov|webm|3gp|avi|flv|ts|m4a|aac|mp3|wav|ogg|opus|flac|amr)$/ &&
        $3 !~ /(^|\/)\.thumbnails\// {print $1, $3}
    ' "$me_snapdir/$TARGET/manifest/sdcard.tsv" > "$me_media_list" || {
        rm -rf "$me_work"; echo '无法生成媒体路径清单'; return 1;
    }
    cut -f2- "$me_media_list" > "$me_list" || {
        rm -rf "$me_work"; echo '无法生成媒体路径清单'; return 1;
    }

    me_chain_order=$(printf '%s\n' $REV_CHAIN | awk '{a[NR]=$0} END{for(i=NR;i>=1;i--) print a[i]}')
    for me_src in $me_chain_order; do
        local me_base="$me_snapdir/$me_src/sdcard/data"
        if [ -s "$me_base.tar" ]; then
            tar -xf "$me_base.tar" -C "$me_work" -T "$me_list" 2>/dev/null || true
        else
            set -- "$me_base".part-*
            [ -e "$1" ] || continue
            cat "$me_base".part-* 2>/dev/null | tar -xf - -C "$me_work" -T "$me_list" 2>/dev/null || true
        fi
    done

    mount_identity_matches "$me_mount" "$me_identity" || {
        rm -rf "$me_work"; echo '硬盘已断开，媒体导出已取消'; return 1;
    }
    cut -f2- "$me_media_list" > "$me_paths" || {
        rm -rf "$me_work"; echo '无法生成媒体校验清单'; return 1;
    }
    (cd "$me_work" && tr '\n' '\0' < "$me_paths" |
        xargs -0 stat -c "%s${TAB}%n") > "$me_actual_stats" || {
        rm -rf "$me_work"; echo '无法读取媒体副本校验信息'; return 1;
    }
    cmp -s "$me_media_list" "$me_actual_stats" || {
        rm -rf "$me_work"; echo '媒体原件校验失败'; return 1;
    }
    me_count="$me_expected_files"
    me_bytes="$me_expected_bytes"
    rm -f "$me_list"
    rm -f "$me_media_list"
    rm -f "$me_paths"
    rm -f "$me_actual_stats"
    printf 'files=%s\nbytes=%s\ndir=%s\n' "$me_count" "$me_bytes" "$me_out" > "$me_work/.complete" ||
        { rm -rf "$me_work"; echo '无法提交媒体副本'; return 1; }
    rm -rf "$me_out" || { rm -rf "$me_work"; echo '无法替换旧媒体副本'; return 1; }
    mv "$me_work" "$me_out" || { rm -rf "$me_work"; echo '无法发布媒体副本'; return 1; }
    printf 'dir=%s\nfiles=%s\nbytes=%s\nreused=0\n' "$me_out" "$me_count" "$me_bytes"
}
