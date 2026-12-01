#!/system/bin/sh
# OP15 一键备份 - 已删除清单
#
# 用户在快照详情里删掉的内容记在硬盘上（跟着盘走，换机也还在）：
#   <盘>/OP15Backup/.removed.tsv
# 每行：kind<TAB>key<TAB>size<TAB>time
#
#   cat   key = files | apps | apks      整个分类都不要了（一级界面上滑掉的）
#   dir   key = Pictures/Screenshots     这个目录及其下全部
#   file  key = Pictures/a.jpg           单个文件
#   app   key = com.tencent.mm           这个应用的数据
#   apk   key = com.tencent.mm           这个应用的安装包
#
# 语义是「真正的删除」：下次备份不再把这些内容打进包里（manifest 里也不再有），
# 增量对比自然会把它们记成 deleted，还原时也会清掉设备上的同名文件。
# 但没有动盘上已经备份的旧数据 —— 所以还能反向滑回来恢复。
# 恢复 = 从清单里删掉这一行，下次备份重新纳入（基线里还有旧文件，不会重复打包）。

removed_path() {
    printf '%s/.removed.tsv' "$VROOT"
}

# $1 kind  $2 key  [$3 size]
removed_add() {
    _rk="$1"; _rkey="$2"; _rsz="${3:-0}"
    [ -n "$_rk" ] && [ -n "$_rkey" ] || return 2
    _rf=$(removed_path)
    mkdir -p "$VROOT" 2>/dev/null
    {
        awk -F"$TAB" -v k="$_rk" -v key="$_rkey" '!(NF >= 2 && $1 == k && $2 == key)' "$_rf" 2>/dev/null
        printf '%s\t%s\t%s\t%s\n' "$_rk" "$_rkey" "$_rsz" "$(date '+%Y-%m-%d %H:%M')"
    } > "$_rf.new" 2>/dev/null && mv -f "$_rf.new" "$_rf" 2>/dev/null
}

# $1 kind  $2 key
removed_remove() {
    _rk="$1"; _rkey="$2"
    _rf=$(removed_path)
    [ -f "$_rf" ] || return 0
    awk -F"$TAB" -v k="$_rk" -v key="$_rkey" '!(NF >= 2 && $1 == k && $2 == key)' "$_rf" \
        > "$_rf.new" 2>/dev/null && mv -f "$_rf.new" "$_rf" 2>/dev/null
}

removed_list() {
    _rf=$(removed_path)
    [ -s "$_rf" ] && cat "$_rf"
}

# 把删除项从一份 manifest 里滤掉。$1 = manifest 路径，$2 = sdcard | appdata | userde | apks
#
# 必须在 diff / 打包**之前**调用：这样「本次变更」里从一开始就没有它，
# 后面的「删除记录」和增量逻辑都按「设备上已经没有这个文件」来算，不用额外照顾。
apply_removed() {
    _rm_man="$1"; _rm_kind="$2"
    case "$_rm_kind" in
        appdata_u[0-9]*) _rm_scope=appdata ;;
        userde_u[0-9]*) _rm_scope=userde ;;
        wechat_external_u[0-9]*) _rm_scope=wechat_external ;;
        *) _rm_scope="$_rm_kind" ;;
    esac
    _rf=$(removed_path)
    [ -s "$_rf" ] || return 0
    [ -f "$_rm_man" ] || return 0
    awk -F"$TAB" -v kind="$_rm_scope" '
        # 第一份文件是删除清单
        FNR == NR {
            if ($1 == "cat") {
                if ($2 == "files" && kind == "sdcard") all = 1
                if ($2 == "apps" && (kind == "appdata" || kind == "userde")) all = 1
                if ($2 == "apks" && kind == "apks") all = 1
            } else if (kind == "sdcard") {
                if ($1 == "file") f[$2] = 1
                else if ($1 == "dir") d[$2] = 1
            } else if (kind == "appdata" || kind == "userde") {
                if ($1 == "app") a[$2] = 1
                else if ($1 == "file") af[$2] = 1
            } else if (kind == "apks") {
                if ($1 == "apk") p[$2] = 1
            }
            next
        }
        {
            if (all) next
            if (kind == "sdcard") {
                path = $3
                if (path in f) next
                for (dd in d) if (index(path, dd "/") == 1) next
                print
                next
            }
            if (kind == "apks") {
                if ($1 in p) next
                print
                next
            }
            # appdata / userde：路径第一段是包名；单个文件按完整路径比
            if ($3 in af) next
            split($3, seg, "/")
            if (seg[1] in a) next
            print
        }
    ' "$_rf" "$_rm_man" > "$_rm_man.rmd" 2>/dev/null && mv -f "$_rm_man.rmd" "$_rm_man" 2>/dev/null
}

# 还原结束时把「已删除」的内容从设备上清掉：还原链会把旧快照里的文件解出来，
# 不解这一下，删掉的东西会跟着链一起回来。
#
# 只处理用户文件和目录：应用数据 / 安装包被删掉时不主动删设备上的东西
# （那往往意味着用户不想再备份这个应用，而不是要把正在用的应用卸掉）。
purge_removed_on_device() {
    _rf=$(removed_path)
    [ -s "$_rf" ] || return 0
    _root="${SDCARD_ROOT:-/data/media/0}"
    _n=0
    while IFS="$TAB" read -r _k _key _sz _t; do
        case "$_k" in
            file|dir) ;;
            *) continue ;;
        esac
        safe_device_path "$_root" "$_key" || continue
        if [ "$_k" = "file" ]; then
            [ -f "$_root/$_key" ] || continue
            rm -f "$_root/$_key" 2>/dev/null && _n=$((_n + 1))
        else
            [ -d "$_root/$_key" ] || continue
            rm -rf "$_root/$_key" 2>/dev/null && _n=$((_n + 1))
        fi
    done < "$_rf"
    [ "$_n" -gt 0 ] && log "   已按删除清单清理 $_n 项"
    return 0
}

# $1 kind  $2 key；命中（含整类删除）返回 0，否则 1。
# 还原时用它跳过被删掉的应用 / 安装包 —— 不清空、不解包、不重装。
removed_has() {
    _rh_k="$1"; _rh_key="$2"
    _rh_f=$(removed_path)
    [ -s "$_rh_f" ] || return 1
    awk -F"$TAB" -v k="$_rh_k" -v key="$_rh_key" '
        ($1 == k && $2 == key) { hit = 1 }
        ($1 == "cat") {
            if (k == "app" && $2 == "apps") hit = 1
            if (k == "apk" && $2 == "apks") hit = 1
            if (k == "file" && $2 == "files") hit = 1
            if (k == "dir" && $2 == "files") hit = 1
        }
        END { exit(hit ? 0 : 1) }
    ' "$_rh_f"
}
