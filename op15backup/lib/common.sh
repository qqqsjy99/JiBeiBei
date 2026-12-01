#!/system/bin/sh
# OP15 一键备份 - 公共函数库

BASE=${OP15_BASE:-/data/adb/op15_backup}
CFG="$BASE/config.conf"
LOGDIR="$BASE/logs"
TASK_RUNS="$LOGDIR/task-runs"
STATE="$BASE/state"
LOCKD="$STATE/backup.lock"
TAB=$(printf '\t')
MODVER="1.5.76"

mkdir -p "$BASE" "$LOGDIR" "$TASK_RUNS" "$STATE" 2>/dev/null

# ============ 默认配置（config.conf 会覆盖） ============
BACKUP_NAME="OP15Backup"          # 硬盘上的目录名
SSD_MOUNT=""                      # 手动指定挂载点，留空自动探测
SSD_VID=""                        # 指定卷ID（防插错盘），留空自动
SSD_LABEL="Extreme SSD"           # 仅用于日志识别，不参与判断

# 三个数据源。正常情况就是下面这些标准路径，
# 提出来是为了能在一台普通 Linux/Mac 上跑完整流程测试，不用改代码。
SDCARD_ROOT="${OP15_SDCARD_ROOT:-/data/media/0}"   # 用户文件根
APPDATA_DIR="${OP15_APPDATA_DIR:-/data/data}"      # 应用数据
USERDE_DIR="${OP15_USERDE_DIR:-/data/user_de/0}"   # 应用设备加密数据
WECHAT_EXTERNAL_DIRS="${OP15_WECHAT_EXTERNAL_DIRS:-Android/data/com.tencent.mm Android/media/com.tencent.mm}"
DATA_USER_ROOT="${OP15_DATA_USER_ROOT:-/data/user}"
DATA_USER_DE_ROOT="${OP15_DATA_USER_DE_ROOT:-/data/user_de}"
MEDIA_ROOT="${OP15_MEDIA_ROOT:-/data/media}"

BACKUP_SCOPE="all"                # all=全部用户文件  list=只备份 INCLUDE_DIRS
INCLUDE_DIRS="DCIM Pictures Movies Download Documents Music"
EXCLUDE_DIRS="Android/data Android/obb Android/media/com.tencent.mm LOST.DIR .thumbnails DCIM/.thumbnails Pictures/.thumbnails Movies/.thumbnails .trash .recycle"

BACKUP_FILES=1                    # 用户文件总开关
BACKUP_APP_DATA=1                 # 备份应用数据
APP_MODE="all"                    # all | whitelist
APP_WHITELIST="com.tencent.mm com.tencent.mobileqq"
APP_BLACKLIST="com.oplus.aiunit com.oplus.wallpapers com.oplus.encryption"
# Recreated runtime telemetry, not message databases or user drafts. Keep paths
# package-specific; an empty config value opts back into scanning these paths.
APP_TRANSIENT_PATHS="com.ss.android.ugc.aweme/files/applog_event_segment com.tencent.mm/files/kvcomm-push com.tencent.mm/files/kvcomm com.silas.omaster/files/.envelope com.suqi8.oshin/files/.envelope"
BACKUP_DE=1                       # 备份应用设备加密数据 /data/user_de
BACKUP_APKS=1                     # 备份已安装 APK
BACKUP_VAULT_VIDEO_ORIGINALS=1    # 私密保险箱视频直接导出为可播放原件
VERIFY_SOURCE_STABLE=1            # 打包后复查清单中的 size/mtime，发现并发改动时告警/中止

FULL_EVERY=6                      # 每 N 次增量后自动打一个全量
KEEP_FULL=2                       # 保留最近 N 条快照链
SPLIT_SIZE="3000m"                # FAT32 单文件上限下自动分卷大小

AUTO_BACKUP=1                     # 插上硬盘自动备份
WATCH_INTERVAL=6                 # 监听间隔（秒）
BATTERY_MIN=15                    # 自动备份最低电量
BOOT_DELAY=60                     # 开机后多少秒内不自动备份

NOTIFY=1                          # 发系统通知
LOG_KEEP=20                       # 日志保留天数

# 读配置。必须容忍 Windows 换行（CRLF）：
# 这个文件很可能被用户在电脑上改过（硬盘本来就是插电脑上用的），
# 只要多出一个 \r，KEEP_FULL=1\r 会让算术直接报错，
# 更糟的是 BACKUP_NAME="OP15Backup\r" 会在硬盘上建出一个名字带 \r 的目录 ——
# 表面上能跑，实际每次都在不同的目录里备份，看起来像「备份丢了」。
# 做法：先去掉 \r 再 source，不依赖 grep 对 CR 的处理。
if [ -f "$CFG" ]; then
    if tr -d '\r' < "$CFG" > "$STATE/.config.clean.$$" 2>/dev/null && [ -s "$STATE/.config.clean.$$" ]; then
        . "$STATE/.config.clean.$$"
        rm -f "$STATE/.config.clean.$$"
    else
        . "$CFG"
    fi
fi

# 允许用环境变量覆盖三个数据源路径（离线测试 / 迁移用）。
# 必须放在读完 config.conf 之后：配置文件里写着 SDCARD_ROOT，会把外面的
# 覆盖值顶回去，测试就会跑到真实路径上去，把真机数据当测试数据折腾。
[ -n "${OP15_SDCARD_ROOT:-}" ] && SDCARD_ROOT="$OP15_SDCARD_ROOT"
[ -n "${OP15_APPDATA_DIR:-}" ] && APPDATA_DIR="$OP15_APPDATA_DIR"
[ -n "${OP15_USERDE_DIR:-}" ]  && USERDE_DIR="$OP15_USERDE_DIR"
[ -n "${OP15_WECHAT_EXTERNAL_DIRS:-}" ] && WECHAT_EXTERNAL_DIRS="$OP15_WECHAT_EXTERNAL_DIRS"

LOGF="$LOGDIR/op15backup-$(date +%Y%m%d).log"

# Android's primary user is the existing compatibility path. Additional users
# (Object storage users such as ColorOS MultiApp) keep WeChat in separate
# CE/DE/media trees, so they must use separate snapshot categories rather than
# being merged under the same package name.
app_extra_users() {
    local eu_seen=" " eu_u eu_root
    if [ "${OP15_EXTRA_USERS+x}" = x ]; then
        printf '%s\n' $OP15_EXTRA_USERS
        return 0
    fi
    case "$APPDATA_DIR" in
        /data/data|/data/user/0) ;;
        *) return 0 ;;
    esac
    # Discover user 999 even when only one of CE, DE or shared storage still
    # exists. ColorOS MultiApp can recreate or hide individual roots during
    # updates, and the remaining data must still stay in the backup chain.
    for eu_root in "$DATA_USER_ROOT"/[0-9]* "$DATA_USER_DE_ROOT"/[0-9]* \
        "$MEDIA_ROOT"/[0-9]*; do
        [ -d "$eu_root" ] || continue
        eu_u=${eu_root##*/}
        case "$eu_u" in ''|*[!0-9]*|0) continue ;; esac
        case "$eu_seen" in *" $eu_u "*) continue ;; esac
        if [ ! -d "$eu_root/com.tencent.mm" ] && \
            [ ! -d "$eu_root/Android/data/com.tencent.mm" ] && \
            [ ! -d "$eu_root/Android/media/com.tencent.mm" ]; then
            continue
        fi
        eu_seen="$eu_seen$eu_u "
        printf '%s\n' "$eu_u"
    done
}

app_data_categories() { # [snapshot dir]
    local ac_u ac_f ac_seen=" "
    printf '%s\n' appdata userde
    ac_seen=" appdata userde "
    for ac_u in $(app_extra_users); do
        if [ -d "$DATA_USER_ROOT/$ac_u/com.tencent.mm" ]; then
            printf '%s\n' "appdata_u$ac_u"
            ac_seen="$ac_seen appdata_u$ac_u "
        fi
        if [ -d "$DATA_USER_DE_ROOT/$ac_u/com.tencent.mm" ]; then
            printf '%s\n' "userde_u$ac_u"
            ac_seen="$ac_seen userde_u$ac_u "
        fi
    done
    [ -z "${1:-}" ] && return 0
    for ac_f in "$1"/manifest/appdata_u*.tsv "$1"/manifest/userde_u*.tsv; do
        [ -f "$ac_f" ] || continue
        ac_u=${ac_f##*/}; ac_u=${ac_u%.tsv}
        case "$ac_seen" in *" $ac_u "*) continue ;; esac
        ac_seen="$ac_seen$ac_u "
        printf '%s\n' "$ac_u"
    done
}

wechat_external_categories() { # [snapshot dir]
    local wc_u wc_f wc_seen=" wechat_external "
    printf '%s\n' wechat_external
    for wc_u in $(app_extra_users); do
        [ -d "$MEDIA_ROOT/$wc_u/Android/data/com.tencent.mm" ] || \
            [ -d "$MEDIA_ROOT/$wc_u/Android/media/com.tencent.mm" ] || continue
        printf '%s\n' "wechat_external_u$wc_u"
        wc_seen="$wc_seen wechat_external_u$wc_u "
    done
    [ -z "${1:-}" ] && return 0
    for wc_f in "$1"/manifest/wechat_external_u*.tsv; do
        [ -f "$wc_f" ] || continue
        wc_u=${wc_f##*/}; wc_u=${wc_u%.tsv}
        case "$wc_seen" in *" $wc_u "*) continue ;; esac
        wc_seen="$wc_seen$wc_u "
        printf '%s\n' "$wc_u"
    done
}

data_manifest_categories() { # [snapshot dir]
    app_data_categories "${1:-}"
    wechat_external_categories "${1:-}"
}

category_is_appdata() {
    case "$1" in appdata|appdata_u[0-9]*) return 0 ;; esac
    return 1
}

category_is_userde() {
    case "$1" in userde|userde_u[0-9]*) return 0 ;; esac
    return 1
}

category_is_wechat_external() {
    case "$1" in wechat_external|wechat_external_u[0-9]*) return 0 ;; esac
    return 1
}

app_data_root() {
    case "$1" in
        "$APPDATA_DIR"|"$USERDE_DIR"|"$DATA_USER_ROOT"/[0-9]*|"$DATA_USER_DE_ROOT"/[0-9]*) return 0 ;;
    esac
    return 1
}

category_user() {
    case "$1" in
        *_u[0-9]*) printf '%s\n' "${1##*_u}" ;;
        *) printf '0\n' ;;
    esac
}

category_source() {
    local cs_u
    cs_u=$(category_user "$1")
    case "$1" in
        appdata) printf '%s\n' "$APPDATA_DIR" ;;
        userde) printf '%s\n' "$USERDE_DIR" ;;
        appdata_u[0-9]*) printf '%s\n' "$DATA_USER_ROOT/$cs_u" ;;
        userde_u[0-9]*) printf '%s\n' "$DATA_USER_DE_ROOT/$cs_u" ;;
        wechat_external) printf '%s\n' "$SDCARD_ROOT" ;;
        wechat_external_u[0-9]*) printf '%s\n' "$MEDIA_ROOT/$cs_u" ;;
        *) return 1 ;;
    esac
}

snapshot_has_app_data() { # <snapshot dir> <package>
    local sha_dir="$1" sha_pkg="$2" sha_f
    for sha_f in "$sha_dir"/manifest/appdata.tsv "$sha_dir"/manifest/appdata_u*.tsv \
        "$sha_dir"/manifest/userde.tsv "$sha_dir"/manifest/userde_u*.tsv; do
        [ -f "$sha_f" ] || continue
        awk -F"$TAB" -v p="$sha_pkg" '$3 ~ ("^" p "/") {found=1} END{exit !found}' "$sha_f" && return 0
    done
    if [ "$sha_pkg" = com.tencent.mm ]; then
        for sha_f in "$sha_dir"/manifest/wechat_external.tsv "$sha_dir"/manifest/wechat_external_u*.tsv; do
            [ -s "$sha_f" ] && return 0
        done
    fi
    return 1
}

# The same checks are used by doctor, the read-only preflight command and the
# actual worker. Never exempt whitelist mode from a globally isolated view.
check_app_visibility() {  # <source root> <installed count>
    local av_src="$1" av_expected="${2:-0}" av_count av_try=0 av_list
    av_list="$STATE/.visibility.$$"
    while :; do
        if [ ! -d "$av_src" ] || [ ! -r "$av_src" ] || [ ! -x "$av_src" ] || ! ls -1 "$av_src" > "$av_list" 2>/dev/null; then
            log "[FAIL] 应用数据路径不可访问：$av_src"
            return 1
        fi
        av_count=$(wc -l < "$av_list" | tr -d ' ')
        if [ "$av_expected" -le 50 ] || [ "${av_count:-0}" -ge $((av_expected / 2)) ]; then
            rm -f "$av_list"
            return 0
        fi
        if [ "$av_try" = 1 ]; then
            log "[FAIL] 应用数据扫描异常：$av_src 只可见 ${av_count:-0} 个目录（已安装 $av_expected 个应用）"
            log "[FAIL] 当前挂载视图=$(readlink /proc/$$/ns/mnt 2>/dev/null)，系统挂载视图=$(readlink /proc/1/ns/mnt 2>/dev/null)；请检查 root 挂载隔离与目录权限"
            rm -f "$av_list"
            return 1
        fi
        log "!! 应用目录可见数 ${av_count:-0} 远小于已装应用数 $av_expected，3 秒后复查；尚未打包数据"
        av_try=1
        sleep 3
    done
}

# Binder shell commands may reject stdout backed by a private /data/adb file.
# Give pm a pipe, let our root process write the file, and retain both statuses.
pm_capture() {  # <output file> <pm arguments...>
    local pc_out="$1" pc_status="$STATE/.pm-status.$$" pc_writer pc_pm
    shift
    rm -f "$pc_status"
    ( pm "$@" 2>/dev/null; printf '%s\n' "$?" > "$pc_status" ) | cat > "$pc_out"
    pc_writer=$?
    pc_pm=$(cat "$pc_status" 2>/dev/null)
    rm -f "$pc_status"
    if [ "$pc_writer" = 0 ] && [ "$pc_pm" = 0 ]; then return 0; fi
    log "!! Package Manager 输出失败（pm=${pc_pm:-未知}，写入=$pc_writer）"
    rm -f "$pc_out"
    return 1
}

app_data_preflight() {
    local av_pkgs="$STATE/.preflight-pkgs.$$" av_n av_u av_data av_de
    if ! ce_unlocked; then
        log "[FAIL] 手机尚未首次解锁，请先解锁屏幕再备份"
        return 4
    fi
    if ! pm_capture "$av_pkgs" list packages; then
        log "[FAIL] Package Manager 查询失败，无法确认应用扫描范围"
        return 1
    fi
    av_n=$(awk '/^package:/{n++} END{print n+0}' "$av_pkgs")
    if [ "$av_n" = 0 ] && op15_is_android; then
        log "[FAIL] Package Manager 返回空列表，无法验证应用扫描范围"
        return 1
    fi
    check_app_visibility "$APPDATA_DIR" "$av_n" || return 1
    if [ "$BACKUP_DE" = 1 ]; then
        check_app_visibility "$USERDE_DIR" "$av_n" || return 1
    fi
    for av_u in $(app_extra_users); do
        pm_capture "$av_pkgs" list packages --user "$av_u" || {
            log "[FAIL] Package Manager 无法读取用户 $av_u 的安装范围"
            rm -f "$av_pkgs"
            return 1
        }
        av_n=$(awk '/^package:/{n++} END{print n+0}' "$av_pkgs")
        av_data="$DATA_USER_ROOT/$av_u"
        av_de="$DATA_USER_DE_ROOT/$av_u"
        [ ! -d "$av_data/com.tencent.mm" ] || check_app_visibility "$av_data" "$av_n" || { rm -f "$av_pkgs"; return 1; }
        if [ "$BACKUP_DE" = 1 ] && [ -d "$av_de/com.tencent.mm" ]; then
            check_app_visibility "$av_de" "$av_n" || { rm -f "$av_pkgs"; return 1; }
        fi
    done
    rm -f "$av_pkgs"
    return 0
}

# ============ 日志 ============
log() {
    _m="[$(date '+%m-%d %H:%M:%S')] $*"
    echo "$_m" >&2
    # 自动备份时 watch.sh 是这样起的：
    #     op15backup backup --auto >> "$LOGF" 2>&1
    # 于是上面那句 stderr 已经写进日志文件了，这里再追加一次，
    # 整段日志就一行两遍（13:24 那次自动备份的日志全是重复的）。
    # 判断一下 stderr 指向哪儿：已经就是 $LOGF 就不要再写。
    # Mac 上没有 /proc，stat 返回空，走原来的追加分支，行为不变。
    # 按 inode 判重：stderr 已经指向日志文件就不要再追加一遍。
    # （按路径比对遇到符号链接/写法差异会失效，日志一行两遍。）
    # fd/2 是符号链接，必须 -L 跟随目标；仅比较链接 inode 会始终判成不同文件。
    # /proc/self 指向 stat 本身，其 stderr 已被上面的 2>/dev/null 改掉。
    # 必须查看调用 shell 的 fd，而不是 stat 的 fd，否则自动备份仍会双写。
    _li=$(stat -L -c '%d:%i' /proc/$$/fd/2 2>/dev/null)
    _lf=$(stat -L -c '%d:%i' "$LOGF" 2>/dev/null)
    if [ -n "$_li" ] && [ "$_li" = "$_lf" ]; then
        return 0
    fi
    echo "$_m" >> "$LOGF" 2>/dev/null
}

die() { log "!! $*"; return 1; }

# ============ 通知 ============
notify() {
    [ "$NOTIFY" = "1" ] || return 0
    cmd notification post -S bigtext -t "$1" op15backup "$2" >/dev/null 2>&1
}

# ============ 工具 ============
hsize() {
    awk -v b="${1:-0}" 'BEGIN{
        if (b < 0) b = 0
        split("B KB MB GB TB PB", u, " "); i=1;
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        printf (i==1 ? "%d%s" : "%.1f%s"), b, u[i]
    }'
}

# 字节 → KB。**绝不要写 $((字节 / 1024))**：mksh 的算术是 32 位，
# 3145730048 / 1024 会算成 -1122302（2GB 以上必错）。
# 真机上就是它把 3GB 的归档判成「太小」丢弃、进度一直归 0。
b2k() {
    awk -v b="${1:-0}" 'BEGIN{ if (b + 0 < 0) b = 0; printf "%d", int(b / 1024) }'
}

# 大数比较：a > b 返回 0。test 的 -gt 同样是 32 位，
# `[ 3145730048 -gt 1024 ]` 会是 false（3GB 被判成比 1KB 还小）。
num_gt() {
    awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN{ exit !(a + 0 > b + 0) }'
}

# 目录下所有缓存目录占用（KB）。打包时 cache/code_cache/no_backup 会被剪掉
# （manifest_build_appex），体积估算不过滤它们就虚高一大截 —— 进度条永远到不了
# 100%，用户会以为备份没跑完。
caches_kb() {
    find "$1" -type d \
        \( -name cache -o -name code_cache -o -name Cache -o -name 'Code Cache' -o -name no_backup \) \
        -print0 2>/dev/null > "$STATE/.mf.cache.$$"
    [ -s "$STATE/.mf.cache.$$" ] || { echo 0; return 0; }
    xargs -0 du -sk < "$STATE/.mf.cache.$$" 2>/dev/null \
        | awk '{s+=$1+0} END{if (s<0) s=0; print s+0}'
}

# 按 KB 显示。务必用这个，不要写 hsize $((kb*1024))：
# Android 的 mksh 算术是 32 位，KB*1024 超过 2GB 就溢出成负数。
hsize_kb() {
    awk -v k="${1:-0}" 'BEGIN{
        if (k < 0) k = 0
        split("KB MB GB TB PB", u, " "); i=1;
        while (k >= 1024 && i < 5) { k /= 1024; i++ }
        printf (i==1 ? "%d%s" : "%.1f%s"), k, u[i]
    }'
}

kb_to_bytes() {
    awk -v k="${1:-0}" 'BEGIN{ if (k < 0) k = 0; printf "%.0f", k * 1024 }'
}

# 剩余空间（KB）。
# 只认「第 4 列是纯数字」的行：df 出错时是把错误信息打在标准输出上的
# （"df: /x: Permission denied"），老写法 awk 'END{print $4+0}' 取最后一行，
# 正好吃进这行错误，结果返回 0 —— 和「真的没空间」完全没法区分。
free_kb() {
    df -k "$1" 2>/dev/null \
        | awk 'NF >= 4 && $4 ~ /^[0-9]+$/ { v = $4 } END { print v + 0 }'
}

# 第一次插盘时 <挂载点>/OP15Backup 还不存在，df 对不存在的路径直接失败，
# 会返回 0 —— 面板就显示「可用 0KB」，看着像硬盘满了。
# 这时退一步问挂载点本身。
free_kb_disk() {  # <挂载点> <备份目录>
    _fk=$(free_kb "$2")
    case "$_fk" in ''|*[!0-9]*) _fk=0 ;; esac
    [ "$_fk" -gt 0 ] || _fk=$(free_kb "$1")
    case "$_fk" in ''|*[!0-9]*) _fk=0 ;; esac
    echo "$_fk"
}

fs_type_of() {
    _t=$(awk -v m="$1" '$2==m {print $3; exit}' /proc/mounts 2>/dev/null)
    # 不是挂载点（比如 /data/media/0）时问内核要所在文件系统的类型
    [ -n "$_t" ] || _t=$(stat -f -c %T "$1" 2>/dev/null)
    echo "${_t:-unknown}"
}

batt_level() {
    _b=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null | head -1)
    case "$_b" in ''|*[!0-9]*) _b="" ;; esac
    [ -z "$_b" ] && _b=$(dumpsys battery 2>/dev/null | awk -F': ' '/level/{print $2; exit}')
    echo "${_b:-100}"
}

meta_get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -1; }

ts_id() { date +%Y%m%d-%H%M%S; }

valid_snapshot_id() {
    printf '%s\n' "$1" | LC_ALL=C grep -Eq '^[0-9]{8}-[0-9]{6}-(full|incr)$'
}

safe_relative_path() {
    case "$1" in ''|/*|.|..|../*|*/../*|*/..|./*|*/./*|*/.|*"$TAB"*|*'
'*) return 1 ;; esac
    return 0
}

# 删除清单只允许访问根目录内部，不能沿设备上已有的符号链接越界。
safe_device_path() {
    safe_relative_path "$2" || return 1
    _sp_root="$1"
    _sp_tail="$2"
    while :; do
        _sp_head=${_sp_tail%%/*}
        _sp_root="$_sp_root/$_sp_head"
        [ ! -L "$_sp_root" ] || return 1
        case "$_sp_tail" in */*) _sp_tail=${_sp_tail#*/} ;; *) break ;; esac
    done
}

# ============ 并发锁 ============
# mkdir 和写 pid 不是原子的。原实现里如果 A 刚 mkdir 完还没来得及 echo pid，
# B 读不到 pid 就认定是「残留锁」直接 rm -rf —— 于是两个备份同时跑，
# 它们会往同一个快照目录里写，轻则快照错乱，重则把对方正在写的包覆盖掉。
# 所以：pid 为空时先看锁目录的创建时间，刚建出来的就当对方在用，等下一轮。
acquire_lock() {
    # op15bg 子进程先抢锁再打开共享日志，随后 exec 到入口，PID 保持不变。
    if [ "${OP15_LOCK_HELD:-}" = "$$" ] && \
        [ "$(cat "$LOCKD/pid" 2>/dev/null)" = "$$" ]; then
        return 0
    fi
    if mkdir "$LOCKD" 2>/dev/null; then
        echo $$ > "$LOCKD/pid"
        return 0
    fi


    _op=$(cat "$LOCKD/pid" 2>/dev/null)
    case "$_op" in ''|*[!0-9]*) _op="" ;; esac

    if [ -n "$_op" ] && kill -0 "$_op" 2>/dev/null; then
        return 1
    fi

    if [ -z "$_op" ]; then
        _amt=$(stat -c %Y "$LOCKD" 2>/dev/null)
        _now=$(date +%s)
        case "$_amt" in ''|*[!0-9]*) _amt=0 ;; esac
        if [ "$_amt" -gt 0 ] && [ $((_now - _amt)) -lt 10 ]; then
            log "锁刚被创建，等对方写完 pid"
            return 1
        fi
    fi

    log "清理残留锁 (pid=${_op:-无})"
    rm -rf "$LOCKD"
    mkdir "$LOCKD" 2>/dev/null || return 1
    echo $$ > "$LOCKD/pid"
    return 0
}

# 只释放自己持有的锁。
# 原因：某些 shell 在命令替换 $(...) 的子壳里也会执行 EXIT trap。子壳的 $$
# 与父进程不同，如果它无条件 rm -rf 锁目录，正在备份的父进程就被「解除了保护」，
# 另一个备份可以立刻进来并发写同一个快照目录 —— 那是能把快照写坏的事故。
release_lock() {
    # A user-visible backup task may continue into private-vault export after
    # the ordinary snapshot. Keep ownership until the chain publishes its final
    # result so another task cannot enter between those two stages.
    if [ "${OP15_CHAIN_KEEP_LOCK:-0}" = "1" ]; then
        return 0
    fi
    # 后台入口在完成码落盘后统一放锁，防止下一任务先清空日志/完成码。
    if [ "${OP15_BG_ACTIVE:-0}" = 1 ] && [ "${OP15_BG_FINISH:-0}" != 1 ]; then
        return 0
    fi
    [ -d "$LOCKD" ] || return 0
    _rlp=$(cat "$LOCKD/pid" 2>/dev/null)
    case "$_rlp" in ''|*[!0-9]*) _rlp="" ;; esac
    if [ "$_rlp" != "$$" ]; then
        return 0
    fi
    rm -rf "$LOCKD" 2>/dev/null
}

# Each background task owns an immutable run log. state/task.log remains the
# live tail used by the App, while task-runs/<id>.log and .meta are published
# only after the worker exits. A later task may clear the live tail; it can no
# longer erase the previous task's evidence.
task_run_begin() {  # <command> [args...]
    [ -z "${OP15_RUN_ID:-}" ] || return 0
    _tr_cmd="$1"
    shift 2>/dev/null || :
    _tr_stamp=$(date +%Y%m%d-%H%M%S)
    OP15_RUN_ID="run-$_tr_stamp-$$"
    export OP15_RUN_ID
    mkdir -p "$TASK_RUNS" 2>/dev/null || return 1
    _tr_meta="$TASK_RUNS/$OP15_RUN_ID.meta"
    {
        printf 'id=%s\n' "$OP15_RUN_ID"
        printf 'start=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf 'pid=%s\n' "$$"
        printf 'command=%s\n' "$_tr_cmd"
        printf 'args='
        for _tr_arg in "$@"; do
            printf '%s ' "$_tr_arg" | tr '\n\r\t' '   '
        done
        printf '\nstatus=running\n'
    } > "$_tr_meta.tmp.$$" && mv -f "$_tr_meta.tmp.$$" "$_tr_meta"
    return $?
}

task_run_finalize() {  # <exit-code> [done|warning|cancel|error]
    [ -n "${OP15_RUN_ID:-}" ] || return 0
    [ "${OP15_RUN_FINALIZED:-0}" != 1 ] || return 0
    case "$OP15_RUN_ID" in run-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-[0-9]*) ;;
        *) return 2 ;;
    esac
    _trf_rc="${1:-1}"
    _trf_status="${2:-error}"
    case "$_trf_rc:$_trf_status" in
        0:done) ;;
        6:warning) ;;
        130:cancel|143:cancel) ;;
        *:done) _trf_status=error ;;
    esac
    _trf_log="$TASK_RUNS/$OP15_RUN_ID.log"
    _trf_meta="$TASK_RUNS/$OP15_RUN_ID.meta"
    if [ -f "$STATE/task.log" ]; then
        cp -f "$STATE/task.log" "$_trf_log.tmp.$$" 2>/dev/null && \
            mv -f "$_trf_log.tmp.$$" "$_trf_log" 2>/dev/null || :
    fi
    if [ -f "$_trf_meta" ]; then
        {
            sed '/^end=/d;/^exit_code=/d;/^status=/d;/^log_bytes=/d' "$_trf_meta"
            printf 'end=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
            printf 'exit_code=%s\n' "$_trf_rc"
            printf 'status=%s\n' "$_trf_status"
            printf 'log_bytes=%s\n' "$(stat -c %s "$_trf_log" 2>/dev/null || echo 0)"
        } > "$_trf_meta.tmp.$$" 2>/dev/null && mv -f "$_trf_meta.tmp.$$" "$_trf_meta" 2>/dev/null || :
    fi
    OP15_RUN_FINALIZED=1
    export OP15_RUN_FINALIZED
    return 0
}

task_run_migrate_current() {
    [ ! -f "$STATE/.task-run-migrated-v1" ] || return 0
    if [ ! -s "$STATE/task.log" ]; then
        : > "$STATE/.task-run-migrated-v1"
        return 0
    fi
    # The pre-v1.86 engine had only one mutable task.log. Preserve whatever is
    # there once, before the first new run truncates it.
    _trm_stamp=$(date +%Y%m%d-%H%M%S)
    _trm_id="run-$_trm_stamp-legacy"
    [ ! -e "$TASK_RUNS/$_trm_id.log" ] || return 0
    cp -f "$STATE/task.log" "$TASK_RUNS/$_trm_id.log.tmp.$$" 2>/dev/null && \
        mv -f "$TASK_RUNS/$_trm_id.log.tmp.$$" "$TASK_RUNS/$_trm_id.log" 2>/dev/null || return 1
    {
        printf 'id=%s\n' "$_trm_id"
        printf 'start=unknown\n'
        printf 'end=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf 'pid=-\n'
        printf 'command=legacy-task\n'
        printf 'args=migrated from state/task.log\n'
        printf 'status=legacy\n'
        printf 'exit_code=unknown\n'
        printf 'log_bytes=%s\n' "$(stat -c %s "$TASK_RUNS/$_trm_id.log" 2>/dev/null || echo 0)"
    } > "$TASK_RUNS/$_trm_id.meta.tmp.$$" && \
        mv -f "$TASK_RUNS/$_trm_id.meta.tmp.$$" "$TASK_RUNS/$_trm_id.meta" 2>/dev/null
    : > "$STATE/.task-run-migrated-v1"
}

# 收到中断信号时的统一处理。
#
# 注意：绝对不要写成 trap 'release_lock' EXIT INT TERM HUP。
# EXIT trap 在「命令替换 $(...) 子壳」里的行为是各家 shell 自己决定的：
# bash / dash 不触发，而 Android 上的 mksh（也就是 /system/bin/sh）会触发。
# 更糟的是子壳里的 $$ 仍然是父进程 PID，release_lock 里的 pid 校验因此形同
# 虚设 —— 备份跑到一半，任何一个 $(find_ssd_mount) 子壳退出就会把锁删掉，
# 另一个备份立刻能进来并发写同一个快照目录，那是能把快照写坏的事故。
# 所以这里只挂信号，不挂 EXIT；正常退出的每一条路径都显式调 release_lock。
op15_on_signal() {
    log "收到中断信号，清理后退出"
    notify "任务被中断" "已清理临时数据，未完成的快照不会保留" 2>/dev/null
    rm -f "$STATE/.wechat-monitor.$$" "$STATE/.stable.monitor.$$" 2>/dev/null
    if [ -f "$PROG_RUN" ]; then
        if [ "${OP15_CHAIN_PROGRESS:-0}" = "1" ]; then
            prog_chain_finish cancel "任务已安全取消，已提交内容保留" "backup:cancel"
        else
            prog_finish cancel
        fi
    fi
    task_run_finalize 130 cancel
    if [ "${OP15_BG_ACTIVE:-0}" = 1 ]; then
        printf '130\n' > "${OP15_BG_DONE:-$STATE/task.done}"
        OP15_BG_FINISH=1
    fi
    release_lock
    exit 130
}

# 锁是否被一个活进程持有（给面板/action.sh 判断用，残留锁不算）
lock_is_live() {
    [ -d "$LOCKD" ] || return 1
    _lp=$(cat "$LOCKD/pid" 2>/dev/null)
    case "$_lp" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$_lp" 2>/dev/null
}

# ============ 移动硬盘探测 ============
# 判定「这个目录现在真的能写」。
#
# 光看挂载选项不够：exFAT 卷被异常拔出过之后，内核可能照样报 rw，
# 但一创建就报 Read-only file system；SELinux 也可能只放行写文件、
# 不放行建目录。更麻烦的是「返回 1」这件事本身没有信息量 ——
# 用户只能看到「未检测到可写的外接存储」，完全无从下手。
#
# 所以：先写一个文件（备份时 tar 干的就是这件事），
# 不行再试建目录，全都失败就把内核的原话记进 OP15_WERR 交给调用方打印。
# 探测用的临时名带 pid，成功失败都会清掉，绝不在用户盘上留垃圾。
#
# 第二个参数 fast=1：只看挂载选项的 ro 标志，不真的写盘。
# 为什么需要它：面板每 15 秒刷一次状态，每次都建目录就是每 15 秒改一次
# exFAT 的目录项，盘永远进不了休眠。查状态只需要知道「有没有被只读挂载」，
# 真正的可写性由备份/还原/自检在动手前自己验（默认走真实探测）。
writable_dir() {
    OP15_WERR=""
    [ -d "$1" ] || { OP15_WERR="目录不存在"; return 1; }

    _opts=$(awk -v m="$1" '$2 == m { print $4; exit }' "${OP15_MOUNTS:-/proc/mounts}" 2>/dev/null)
    case ",$_opts," in
        *,ro,*) OP15_WERR="挂载为只读（${_opts}）"; return 1 ;;
    esac

    [ "${2:-0}" = "1" ] && return 0

    # 1) 写文件：这才是备份真正要干的事
    _wf="$1/.op15w.$$"
    _e=$(touch "$_wf" 2>&1)
    if [ -f "$_wf" ]; then
        rm -f "$_wf" 2>/dev/null
        return 0
    fi
    rm -f "$_wf" 2>/dev/null

    # 2) 建目录：少数卷（某些 ROM 的 sdfat）文件能写、建目录却受限
    _wd="$1/.op15d.$$"
    _e2=$(mkdir "$_wd" 2>&1)
    _rc2=$?
    if [ "$_rc2" = "0" ]; then
        rmdir "$_wd" 2>/dev/null
        rm -rf "$_wd" 2>/dev/null
        return 0
    fi

    _e=$(printf '%s' "$_e" | tr '\n' ' ')
    _e2=$(printf '%s' "$_e2" | tr '\n' ' ')
    OP15_WERR="${_e:-写入失败}${_e2:+ / $_e2}"
    return 1
}

# 扫描所有外接存储候选
# 每行：挂载点|卷ID|文件系统|可写|已有备份目录|不可写原因
#
# 面板每 15 秒、监听每 12 秒都会各自调一次，两个进程同时写同一个结果文件时
# 读方可能读到写了一半的内容，表现为「明明插着盘却说没检测到」。
# 所以各写各的临时文件（带 pid），最后原子 mv 到固定名字：
# 读方看到的永远是完整的一份。
scan_usb_cands() {  # [$1 = 1 时不做真实写入测试，只查挂载选项]
    _fast="${1:-0}"
    _cf="$STATE/.cands.$$"
    : > "$_cf"
    _mt="${OP15_MOUNTS:-/proc/mounts}"
    while read -r _dev _mnt _fstype _rest; do
        case "$_fstype" in
            # sdfat 是部分 ROM 挂载 exFAT 时用的名字，漏了它就会「插着盘说没盘」
            exfat|exfatfs|texfat|sdfat|vfat|msdos|ntfs|ntfs3|tntfs|fuseblk|fuse) ;;
            *) continue ;;
        esac
        case "$_mnt" in
            /storage/emulated*|/mnt/runtime*|/mnt/user/*|/mnt/installer/*|/mnt/androidwritable/*) continue ;;
        esac
        # 只看真正的外接存储挂载点。OP15_MOUNT_ROOTS 只是给离线测试用的，
        # 真机上永远是默认的两个前缀。
        _ok=0
        for _r in ${OP15_MOUNT_ROOTS:-/mnt/media_rw/ /storage/}; do
            case "$_mnt" in
                "$_r"*) _ok=1; break ;;
            esac
        done
        [ "$_ok" = "1" ] || continue
        [ -d "$_mnt" ] || continue

        _o=0
        [ -d "$_mnt/$BACKUP_NAME" ] && _o=1

        _w=0
        _why=""
        if writable_dir "$_mnt" "$_fast"; then
            _w=1
        elif [ "$_o" = "1" ] && writable_dir "$_mnt/$BACKUP_NAME" "$_fast"; then
            # 卷根目录写不进去、但我们的备份目录能写，也算可用：
            # 备份/还原只在这个子目录里动手，根目录的权限无关紧要。
            _w=1
        else
            _why="${OP15_WERR:-不可写}"
        fi

        printf '%s|%s|%s|%s|%s|%s\n' \
            "$_mnt" "${_mnt##*/}" "$_fstype" "$_w" "$_o" "$_why" >> "$_cf"
    done < "$_mt"

    # 同一卷会同时出现在 /mnt/media_rw 和 /storage（或两个不同挂载点），
    # 按卷ID只留一条。
    #
    # 老写法是「保留先出现的那条」，这在真机上会致命：
    # /mnt/media_rw/<ID> 那条写入测试失败、/storage/<ID> 那条成功时，
    # 先出现的失败条目会把唯一能用的条目挤掉 —— 表现为「盘明明插着、
    # 面板也认得出文件系统，但一备份就说没有可写的盘」。
    # 现在按 (可写, 已有备份) 打分取最高，同分才保留先出现的。
    #
    # 结果文件一定是「先写临时文件、再原子 mv」。不能像老版本那样在没找到盘时
    # 直接 : > "$STATE/.cands" 把共享文件清空 —— 面板和监听进程同时扫描时，
    # 读的那一方正好读到被清空的那一刻，就会报「未检测到移动硬盘」，
    # 紧接着又自己恢复，表现成硬盘在莫名其妙地闪断。
    awk -F'|' '
        { s = $4 * 2 + $5
          if (!($2 in sc)) { order[++n] = $2; sc[$2] = s; row[$2] = $0 }
          else if (s > sc[$2]) { sc[$2] = s; row[$2] = $0 } }
        END { for (i = 1; i <= n; i++) if (order[i] in row) print row[order[i]] }
    ' "$_cf" > "$_cf.2" 2>/dev/null || : > "$_cf.2"
    mv -f "$_cf.2" "$STATE/.cands" 2>/dev/null || : > "$STATE/.cands"
    rm -f "$_cf"
    CAND_FILE="$STATE/.cands"
    return 0
}

# 输出可用的硬盘挂载点
# 0=找到  1=没有可写磁盘  2=指定的卷没找到  3=多块盘无法判断
find_ssd_mount() {  # [$1 = 1 时只做轻量判断，不写盘] [$2 = 1 时不写日志（监听进程用）]
    _fast="${1:-0}"
    _quiet="${2:-0}"

    # 1. 配置里写死的挂载点
    if [ -n "$SSD_MOUNT" ]; then
        if writable_dir "$SSD_MOUNT" "$_fast"; then
            echo "$SSD_MOUNT"
            return 0
        fi
    fi

    scan_usb_cands "$_fast"

    # 2. 配置里指定的卷ID
    if [ -n "$SSD_VID" ]; then
        while IFS='|' read -r _m _v _f _w _o _why; do
            [ "$_w" = "1" ] || continue
            case "$_v" in
                *"$SSD_VID"*) echo "$_m"; return 0 ;;
            esac
        done < "$CAND_FILE"
        log "!! 未找到卷ID为 ${SSD_VID} 的可写硬盘"
        return 2
    fi

    # 3. 优先选已经有备份目录的盘（一定是我们自己的盘）
    _n=0
    _single=""
    _first=""
    while IFS='|' read -r _m _v _f _w _o _why; do
        [ "$_w" = "1" ] || continue
        _n=$((_n + 1))
        [ -z "$_first" ] && _first="$_m"
        if [ "$_o" = "1" ]; then
            echo "$_m"
            return 0
        fi
    done < "$CAND_FILE"

    # 4. 只有一块可写盘就用它
    if [ "$_n" = "1" ]; then
        echo "$_first"
        return 0
    fi

    if [ "$_n" = "0" ]; then
        # 监听进程每 12 秒问一次「盘在不在」，没插盘是常态。
        # 每次都记一行的话，日志一天涨 700KB 全是同一句废话，
        # 真正的问题反而被埋掉，所以这条给监听进程静音。
        if [ "$_quiet" != "1" ]; then
            log "!! 未检测到可写的外接存储（可能是 NTFS 只读挂载，或 OTG 未开启）"
            # 只说「不可写」等于没说。把每个候选的真实原因原样打出来，
            # 下一张截图就能分清是只读挂载、权限问题还是 SELinux。
            if [ -s "$CAND_FILE" ]; then
                while IFS='|' read -r _m _v _f _w _o _why; do
                    log "   $_m ($_f, 卷ID $_v) 不可写：${_why:-未知原因}"
                done < "$CAND_FILE"
            else
                log "   ${OP15_MOUNTS:-/proc/mounts} 里没有任何 exFAT/NTFS 外接卷"
                log "   → OTG 没识别到设备，或这块盘没被系统挂载"
            fi
        fi
        return 1
    fi

    log "!! 检测到 $_n 个可写外接存储，无法判断用哪一块："
    while IFS='|' read -r _m _v _f _w _o _why; do
        [ "$_w" = "1" ] && log "   $_m  (卷ID $_v, $_f)"
    done < "$CAND_FILE"
    log "   请在 config.conf 里设置 SSD_VID=\"卷ID\""
    return 3
}

# A path can keep the same name while vold replaces the underlying volume.
# Record mount ID, device number and mount root together and compare the whole
# tuple around long scans/writes. This catches unplug/replug and public-device
# handoffs without touching block devices or the user's files.
mount_identity() {  # <mountpoint>
    _mi_file="${OP15_MOUNTINFO:-/proc/self/mountinfo}"
    _mi_id=$(awk -v m="$1" '$5 == m { print $1 "|" $3 "|" $4; exit }' "$_mi_file" 2>/dev/null)
    if [ -n "$_mi_id" ]; then
        printf '%s\n' "$_mi_id"
        return 0
    fi
    # Offline fixture roots are ordinary directories and do not appear in
    # mountinfo. They still get a stable identity for regression tests.
    _mi_stat=$(stat -c '%d:%i' "$1" 2>/dev/null)
    [ -n "$_mi_stat" ] && printf 'path|%s|/\n' "$_mi_stat"
}

mount_identity_matches() {  # <mountpoint> <expected-token>
    _mim_now=$(mount_identity "$1")
    [ -n "${2:-}" ] && [ "$_mim_now" = "$2" ]
}

# 列出候选给 doctor 看
print_usb_cands() {
    scan_usb_cands
    if [ ! -s "$CAND_FILE" ]; then
        echo "   （没有任何外接存储）"
        return 1
    fi
    while IFS='|' read -r _m _v _f _w _o _why; do
        printf "   %-28s 卷ID %-10s %-8s %s%s\n" "$_m" "$_v" "$_f" \
            "$([ "$_w" = "1" ] && echo 可写 || echo 不可写)" \
            "$([ "$_o" = "1" ] && echo "  [已有备份]")"
        # 出问题时这两行就是全部线索：是挂载成了只读，还是内核拒绝写入
        _op=$(awk -v m="$_m" '$2 == m { print $4; exit }' "${OP15_MOUNTS:-/proc/mounts}" 2>/dev/null)
        printf "      挂载选项: %s\n" "${_op:-（不是独立挂载点）}"
        [ "$_w" = "1" ] || printf "      不可写原因: %s\n" "${_why:-未知}"
    done < "$CAND_FILE"
    return 0
}

# ============ 存储解锁状态 ============
# 应用数据在 /data/data（CE 加密），首次解锁前不可读。
# 未解锁时备份应用数据会得到空结果，绝对不能生成快照。
# OP15_CE_UNLOCKED=1 是给离线测试用的开关，真机上不要设。
ce_unlocked() {
    [ "${OP15_CE_UNLOCKED:-0}" = "1" ] && return 0
    [ "$(getprop sys.user.0.ce_available 2>/dev/null)" = "true" ] && return 0
    dumpsys user 2>/dev/null | grep -q 'RUNNING_UNLOCKED' && return 0
    [ -d "$APPDATA_DIR/com.android.providers.settings" ] && return 0
    return 1
}

# ============ 进度 ============
# 面板每秒读一次 $STATE/progress（key=value），用来画进度条和速度。
#
# 为什么要单独有一个后台采样进程：
#   首次全量会把用户文件打成一个 60GB 以上的 tar，一次 tar 调用要跑一两个小时，
#   中间没有任何「完成了一个包」的时刻可以更新进度。只在包与包之间更新的话，
#   进度条会从 0% 一动不动地停两个小时，看起来和卡死没有区别。
#   所以主进程只负责更新几个很小的时间戳/计数文件，由采样进程每 2 秒读一次
#   「当前正在写的归档现在多大」，算出瞬时速度再发布。
#
# 单位一律用 KB：mksh 的算术是 32 位的，190GB 用字节会直接溢出成负数。
PROG="$STATE/progress"
PROG_RUN="$STATE/.prog.run"

_prog_put() {  # <文件> <值>   先写临时文件再 mv，面板不会读到半行
    printf '%s\n' "$2" > "$1.tmp.$$" 2>/dev/null && mv -f "$1.tmp.$$" "$1" 2>/dev/null
    return 0
}

_prog_get() {  # <文件> → 第一行原文
    printf '%s' "$(sed -n '1p' "$1" 2>/dev/null)"
}

_prog_num() {  # <文件> → 保证是数字
    _gn=$(_prog_get "$1")
    case "$_gn" in ''|*[!0-9]*) _gn=0 ;; esac
    printf '%s' "$_gn"
    return 0
}

prog_init() {  # <预计总量KB> [阶段名]
    rm -f "$STATE/.prog.warned" "$STATE/.prog.overall" "$STATE/.prog.stage" "$STATE/.prog.committed" "$STATE/.prog.bytes-plan" "$STATE/.prog.summary" 2>/dev/null
    _prog_put "$STATE/.prog.source" 0
    _prog_put "$STATE/.prog.sourcecur" 0
    _prog_put "$STATE/.prog.high" 0
    _prog_put "$STATE/.prog.total" "${1:-0}"
    _prog_put "$STATE/.prog.base" 0
    _prog_put "$STATE/.prog.cur" ""
    _prog_put "$STATE/.prog.phase" "${2:-准备}"
    _prog_put "$STATE/.prog.item" ""
    _prog_put "$STATE/.prog.free" 0
    prog_scan 0
    _prog_put "$STATE/.prog.t0" "$(date +%s)"
    prog_publish 0 0 running
}

# A backup has one task-wide scale. Fixed work weights reserve room for all
# enabled categories before their changed-byte counts are known. This is an
# estimated workflow percentage, not a byte ratio or elapsed-time forecast.
prog_backup_plan() { # enabled: CE DE files APK
    _prog_put "$STATE/.prog.overall" 1
    _pb_end=${OP15_BACKUP_PROGRESS_END:-99}
    case "$_pb_end" in
        8[0-9]|9[0-8]) ;;
        *) _pb_end=99 ;;
    esac
    _prog_put "$STATE/.prog.max" "$_pb_end"
    awk -v a="$1" -v d="$2" -v f="$3" -v p="$4" -v zmax="$_pb_end" 'BEGIN {
        w[1]=50*a; w[2]=5*d; w[3]=35*f; w[4]=10*p;
        name[1]="appdata"; name[2]="userde"; name[3]="sdcard"; name[4]="apks";
        sum=w[1]+w[2]+w[3]+w[4]; pos=5; budget=zmax-9;
        for(i=1;i<=4;i++) if(w[i]>0) {end=pos+budget*w[i]/sum; printf "%s %.6f %.6f\n",name[i],pos,end;pos=end}
    }' > "$STATE/.prog.plan"
    _prog_put "$STATE/.prog.stage.total" 0
    _prog_put "$STATE/.prog.stage" '0 5 0'
    prog_publish 0 0 running
}

prog_backup_stage() { # category, or final
    _bs_base=$(_prog_num "$STATE/.prog.base")
    _prog_put "$STATE/.prog.stage.total" 0
    if [ "$1" = final ]; then
        _bs_max=$(_prog_num "$STATE/.prog.max")
        [ "$_bs_max" -ge 80 ] 2>/dev/null || _bs_max=99
        _prog_put "$STATE/.prog.stage" "$((_bs_max - 4)) $_bs_max $_bs_base"
    else
        _bs_range=$(awk -v k="$1" '$1==k {print $2, $3}' "$STATE/.prog.plan")
        [ -n "$_bs_range" ] || return 1
        _prog_put "$STATE/.prog.stage" "$_bs_range $_bs_base"
    fi
}
prog_stage_total() { _prog_put "$STATE/.prog.stage.total" "${1:-0}"; }
prog_source_cur() { _prog_put "$STATE/.prog.sourcecur" "${1:-0}"; }
prog_source_commit() {
    _prog_put "$STATE/.prog.source" "$(awk -v a="$(_prog_num "$STATE/.prog.source")" -v b="${1:-0}" 'BEGIN{printf "%.0f",a+b}')"
    prog_source_cur 0
}

prog_total_add() {  # 增量备份时总量是边算边加的（总量=各阶段变更文件之和）
    _pa=$(_prog_num "$STATE/.prog.total")
    _prog_put "$STATE/.prog.total" $((_pa + ${1:-0}))
}

prog_phase() { _prog_put "$STATE/.prog.phase" "$1"; _prog_put "$STATE/.prog.item" ""; }
prog_item()  { _prog_put "$STATE/.prog.item" "$1"; }
prog_cur()   { _prog_put "$STATE/.prog.cur" "$1"; }   # 正在写的归档前缀，空=不在写

# 扫描阶段（枚举上百万文件）没有可上报的进度：这时候 done 不动、total 还没算全，
# 界面上会停在一个假的 99%。标记一下，让界面切「扫动 + 扫描中」，别假装有百分比。
prog_scan()  { _prog_put "$STATE/.prog.scan" "${1:-0}"; }

prog_free_refresh() {
    case "${VROOT:-}" in
        '') _prog_put "$STATE/.prog.free" 0 ;;
        *) _prog_put "$STATE/.prog.free" "$(free_kb_disk "${MNT:-}" "$VROOT")" ;;
    esac
}

# 一个归档写完了，把它实际的体积计入「已完成」
prog_commit() {  # <归档前缀>
    _pc_kb=0
    for _pf in "$1" "$1.tar" "$1".tar.tmp "$1".part-*; do
        [ -e "$_pf" ] || continue
        _ps=$(stat -c %s "$_pf" 2>/dev/null)
        _pc_kb=$((_pc_kb + $(b2k "$_ps")))
    done
    _pb=$(_prog_num "$STATE/.prog.base")
    _prog_put "$STATE/.prog.base" $((_pb + _pc_kb))
    _prog_put "$STATE/.prog.cur" ""
}

prog_add_kb() {  # 没有「正在增长的文件」可采样的阶段（例如复制 APK）直接加
    _pb=$(_prog_num "$STATE/.prog.base")
    _prog_put "$STATE/.prog.base" $((_pb + ${1:-0}))
}

prog_publish() {  # <已完成KB> <速度KB/s> [状态]
    local _qtmp
    _qd=${1:-0}
    _qs=${2:-0}
    _qst=${3:-running}
    _qt=$(_prog_num "$STATE/.prog.total")

    _qpc=0
    _qeta=0
    # 百分比必须交给 awk 算：_qd 是 KB，190GB 就是 2 亿，
    # 乘 100 直接超出 mksh 的 32 位整数，真机上会算成 -8% 这种负数。
    # 这里一次把百分比和剩余时间都算出来，省一次进程。
    if [ "$_qt" -gt 0 ]; then
        _qpair=$(awk -v d="$_qd" -v t="$_qt" -v sp="$_qs" 'BEGIN{
            pc = d * 100 / t
            if (pc > 100) pc = 100
            if (pc < 0) pc = 0
            eta = (sp > 0 && t > d) ? (t - d) / sp : 0
            printf "%d %d", pc, eta
        }')
        _qpc=${_qpair%% *}
        _qeta=${_qpair##* }
        # awk 没给出数字时（被外部杀掉等）退回 0，别把 "abc" 写进文件
        case "$_qpc" in ''|*[!0-9]*) _qpc=0 ;; esac
        case "$_qeta" in ''|*[!0-9]*) _qeta=0 ;; esac
    fi
    # 还在跑就别显示 100%：最后那点元数据/清单写入要几十秒，
    # 显示成 100% 会让人以为卡住了
    [ "$_qst" = "running" ] && [ "$_qpc" -ge 100 ] && _qpc=99

    if [ -f "$STATE/.prog.overall" ]; then
        _qmax=$(_prog_num "$STATE/.prog.max")
        [ "$_qmax" -ge 80 ] 2>/dev/null || _qmax=99
        _qo_start=0; _qo_end=5; _qo_base=0
        read -r _qo_start _qo_end _qo_base < "$STATE/.prog.stage"
        _qo_total=$(_prog_num "$STATE/.prog.stage.total")
        _qo_high=$(_prog_num "$STATE/.prog.high")
        _qpc=$(awk -v d="$_qd" -v b="$_qo_base" -v t="$_qo_total" \
            -v a="$_qo_start" -v z="$_qo_end" -v h="$_qo_high" -v m="$_qmax" 'BEGIN {
            r=t>0?(d-b)/t:0; if(r<0)r=0; if(r>1)r=1;
            pc=int(a+(z-a)*r); if(pc<h)pc=h; if(pc>m)pc=m; print pc
        }')
        if [ "$_qst" = done ] || { [ "$_qst" = warning ] && [ -f "$STATE/.prog.committed" ]; }; then _qpc=100; fi
        _prog_put "$STATE/.prog.high" "$_qpc"
        # A write-speed ETA only covers the current category. Do not present it
        # as the remaining time for scans, retries and the whole backup.
        if [ -f "$STATE/.prog.bytes-plan" ]; then
            _qt=$(_prog_num "$STATE/.prog.bytes-plan")
            _qlogical=$(awk -v d="$_qd" -v b="$(_prog_num "$STATE/.prog.base")" -v c="$(_prog_num "$STATE/.prog.sourcecur")" -v s="$(_prog_num "$STATE/.prog.source")" 'BEGIN{x=d-b;if(x<0)x=0;if(x>c)x=c;printf "%.0f",s+x}')
            _qpc=$(awk -v d="$_qlogical" -v t="$_qt" -v h="$_qo_high" -v m="$_qmax" 'BEGIN{
                p=t>0?5+(m-9)*d/t:(m-4);
                if(p<h)p=h; if(p>m)p=m; printf "%.0f",p
            }')
            if [ "$_qst" = done ] || { [ "$_qst" = warning ] && [ -f "$STATE/.prog.committed" ]; }; then _qpc=100; fi
            _prog_put "$STATE/.prog.high" "$_qpc"
            if [ "$(_prog_num "$STATE/.prog.scan")" = 0 ] && [ "$_qs" -gt 0 ]; then
                _qeta=$(awk -v d="$_qlogical" -v t="$_qt" -v s="$_qs" 'BEGIN{printf "%.0f",(t>d?(t-d)/s:0)}')
            fi
        else _qeta=0; fi
    elif [ "$_qst" = done ]; then
        _qpc=100
    fi

    case "$_qeta" in ''|*[!0-9]*) _qeta=0 ;; esac
    # mksh background subshells share $$ with their parent. A $$-only temp
    # name lets the sampler and final publisher write the same inode even after
    # rename, producing torn rows/trailing digits in the supposedly atomic file.
    _qtmp=$(mktemp "$PROG.tmp.XXXXXX") || return 1
    {
        printf 'st=%s\n'  "$_qst"
        printf 'ph=%s\n'  "$(_prog_get "$STATE/.prog.phase")"
        printf 'item=%s\n' "$(_prog_get "$STATE/.prog.item")"
        printf 'done=%s\n' "$_qd"
        printf 'total=%s\n' "$_qt"
        printf 'speed=%s\n' "$_qs"
        printf 'pc=%s\n'  "$_qpc"
        printf 'eta=%s\n' "$_qeta"
        printf 'scan=%s\n' "$(_prog_num "$STATE/.prog.scan")"
        printf 'up=%s\n'  "$(date +%s)"
        printf 'free_kb=%s\n' "$(_prog_num "$STATE/.prog.free")"
        [ ! -f "$STATE/.prog.overall" ] || printf 'scope=backup\n'
        if [ -f "$STATE/.prog.bytes-plan" ]; then
            printf 'planned=1\nprocessed=%s\n' "$_qlogical"
            [ ! -f "$STATE/.prog.summary" ] || cat "$STATE/.prog.summary"
        fi
    } > "$_qtmp" 2>/dev/null && mv -f "$_qtmp" "$PROG" 2>/dev/null
    _qrc=$?
    rm -f "$_qtmp"
    [ "$_qrc" = 0 ] || return 1
    return 0
}

# 后台采样：每 2 秒看一眼正在写的归档长了多少，算瞬时速度
prog_sampler() {  # <主进程 pid>
    _sm_pp="$1"
    _sm_last=0
    _sm_sp=0
    _sm_t=$(date +%s)
    _sm_free_t=0

    while :; do
        # 主进程没了或主动收工就退出；这样任何一条 return 路径都不用记得杀它
        [ -f "$PROG_RUN" ] || break
        kill -0 "$_sm_pp" 2>/dev/null || break

        _sm_base=$(_prog_num "$STATE/.prog.base")
        _sm_cur=$(_prog_get "$STATE/.prog.cur")
        _sm_ckb=0
        if [ -n "$_sm_cur" ]; then
            for _sm_f in "$_sm_cur" "$_sm_cur.tar" "$_sm_cur.tar.tmp" "$_sm_cur".part-*; do
                [ -e "$_sm_f" ] || continue
                _sm_s=$(stat -c %s "$_sm_f" 2>/dev/null)
                _sm_ckb=$((_sm_ckb + $(b2k "$_sm_s")))
            done
        fi
        _sm_done=$((_sm_base + _sm_ckb))

        # 兜底：直接看整个临时快照目录有多大。
        # 「盯着当前 tar」这条路一旦路径没对上（分卷命名、改名、stat 失败），
        # done 就会一直停在 base 上，界面永远 0% —— 真机上就是这么卡住的。
        # 目录里的 tar 都在这个目录下，du 出来的数不会比实际写入量小。
        _sm_dir=$(_prog_get "$STATE/.prog.dir")
        if [ -n "$_sm_dir" ] && [ -d "$_sm_dir" ]; then
            _sm_du=$(du -sk "$_sm_dir" 2>/dev/null | awk 'END{print $1+0}')
            [ "${_sm_du:-0}" -gt "$_sm_done" ] && _sm_done=$_sm_du
        fi

        # 真机上出现过「进度一路 0」但打包其实在写的情况。这里在第一次发现
        # done 还是 0 时把现场记一次（cur 路径、目录、实际文件），下次看日志就知道
        # 是路径没对上、stat 读不到，还是根本没开始写。
        if [ "$_sm_done" -eq 0 ] && [ ! -f "$STATE/.prog.warned" ]; then
            _prog_put "$STATE/.prog.warned" "1"
            log "   进度诊断: cur=[$_sm_cur] dir=[$_sm_dir] base=$_sm_base ckb=$_sm_ckb"
            if [ -n "$_sm_cur" ]; then
                ls -l "$_sm_cur"* 2>/dev/null | head -3 | while read -r _ln; do log "     $_ln"; done
            fi
        fi

        _sm_now=$(date +%s)
        _sm_dt=$((_sm_now - _sm_t))
        [ "$_sm_dt" -lt 1 ] && _sm_dt=1
        _sm_inst=$(( (_sm_done - _sm_last) / _sm_dt ))
        [ "$_sm_inst" -lt 0 ] && _sm_inst=0
        # 平滑一下：exFAT 上写入速度本来就一跳一跳的，直接显示瞬时值会像心电图
        if [ "$_sm_sp" -le 0 ]; then
            _sm_sp=$_sm_inst
        else
            _sm_sp=$(( (_sm_sp * 3 + _sm_inst) / 4 ))
        fi
        _sm_last=$_sm_done
        _sm_t=$_sm_now
        if [ "$_sm_now" -ge "$_sm_free_t" ]; then
            prog_free_refresh
            _sm_free_t=$((_sm_now + 10))
        fi

        [ -f "$PROG_RUN" ] || break
        prog_publish "$_sm_done" "$_sm_sp" running
        sleep 2
    done
    return 0
}

prog_start() {
    printf '%s\n' "$$" > "$PROG_RUN" 2>/dev/null
    ( prog_sampler "$$" ) >/dev/null 2>&1 &
    PROG_SAMPLER_PID=$!
    return 0
}

prog_finish() {  # done | error | cancel
    _pf_st=${1:-done}
    rm -f "$PROG_RUN" 2>/dev/null
    # Wait for our own child, without killing a potentially reused PID. Its last
    # running publication must finish before we publish the terminal state.
    if [ -n "${PROG_SAMPLER_PID:-}" ]; then
        wait "$PROG_SAMPLER_PID" 2>/dev/null
        PROG_SAMPLER_PID=""
    fi
    prog_scan 0
    _pf_b=$(_prog_num "$STATE/.prog.base")
    if [ "$_pf_st" = "done" ]; then
        # 直接顶到 100%：清单、meta.conf 这些零头没必要卡在 99%
        _pf_t=$(_prog_num "$STATE/.prog.total")
        [ "$_pf_t" -gt "$_pf_b" ] && _pf_b=$_pf_t
    fi
    prog_publish "$_pf_b" 0 "$_pf_st"
    return 0
}

# Stop the ordinary-snapshot sampler without claiming that a composed backup is
# finished. The caller continues into private-vault exports and only publishes
# 100% after that stage succeeds or records its own warning.
prog_checkpoint() { # [0=ordinary complete | 1=ordinary has omission]
    _pc_ok=1
    [ "${1:-0}" = "0" ] || _pc_ok=0
    _prog_put "$STATE/.prog.chain.ordinary" "$_pc_ok"
    rm -f "$PROG_RUN" 2>/dev/null
    if [ -n "${PROG_SAMPLER_PID:-}" ]; then
        wait "$PROG_SAMPLER_PID" 2>/dev/null
        PROG_SAMPLER_PID=""
    fi
    prog_scan 0
    _pc_b=$(_prog_num "$STATE/.prog.base")
    _pc_max=$(_prog_num "$STATE/.prog.max")
    [ "$_pc_max" -ge 80 ] 2>/dev/null || _pc_max=90
    # The ordinary phase's metadata has been committed. Force it to the agreed
    # boundary even though the final-stage denominator was intentionally reset.
    _prog_put "$STATE/.prog.stage" "$_pc_max $_pc_max $_pc_b"
    _prog_put "$STATE/.prog.high" "$_pc_max"
    prog_publish "$_pc_b" 0 running
}

# Publish the final frame of a composed backup. The ordinary snapshot and vault
# exporter deliberately leave the progress file in a running state, so this is
# the only place that can turn the whole task into done/warning/cancel/error.
prog_chain_finish() { # done|warning|error|cancel <message> <item>
    _pcf_st=${1:-done}
    _pcf_message=${2:-任务结束}
    _pcf_item=${3:-backup:finished}
    rm -f "$PROG_RUN" 2>/dev/null
    if [ -n "${PROG_SAMPLER_PID:-}" ]; then
        wait "$PROG_SAMPLER_PID" 2>/dev/null
        PROG_SAMPLER_PID=""
    fi
    prog_scan 0

    _pcf_done=$(_prog_num "$STATE/.prog.base")
    _pcf_total=$(_prog_num "$STATE/.prog.total")
    _pcf_pc=0
    _pcf_processed=0
    _pcf_selected=0
    _pcf_matched=0
    _pcf_pending=0
    _pcf_free=0
    if [ -f "$PROG" ]; then
        _pcf_done=$(sed -n 's/^done=//p' "$PROG" | tail -n 1)
        _pcf_total=$(sed -n 's/^total=//p' "$PROG" | tail -n 1)
        _pcf_pc=$(sed -n 's/^pc=//p' "$PROG" | tail -n 1)
        _pcf_processed=$(sed -n 's/^processed=//p' "$PROG" | tail -n 1)
        _pcf_selected=$(sed -n 's/^selected_kb=//p' "$PROG" | tail -n 1)
        _pcf_matched=$(sed -n 's/^matched_kb=//p' "$PROG" | tail -n 1)
        _pcf_pending=$(sed -n 's/^pending_kb=//p' "$PROG" | tail -n 1)
        _pcf_free=$(sed -n 's/^free_kb=//p' "$PROG" | tail -n 1)
    fi
    for _pcf_name in done total pc processed selected matched pending free; do
        eval "_pcf_v=\${_pcf_$_pcf_name}"
        case "$_pcf_v" in ''|*[!0-9]*) eval "_pcf_$_pcf_name=0" ;; esac
    done
    if [ "$_pcf_st" = done ] || [ "$_pcf_st" = warning ]; then
        _pcf_pc=100
        [ "$_pcf_total" -le 0 ] || _pcf_processed=$_pcf_total
    elif [ "$_pcf_pc" -gt 99 ]; then
        _pcf_pc=99
    fi
    _pcf_tmp=$(mktemp "$PROG.tmp.XXXXXX") || return 1
    {
        printf 'st=%s\n' "$_pcf_st"
        printf 'ph=%s\n' "$_pcf_message"
        printf 'item=%s\n' "$_pcf_item"
        printf 'done=%s\ntotal=%s\nspeed=0\npc=%s\neta=0\nscan=0\n' \
            "$_pcf_done" "$_pcf_total" "$_pcf_pc"
        printf 'up=%s\nfree_kb=%s\nscope=backup\n' "$(date +%s)" "$_pcf_free"
        printf 'processed=%s\nplanned=1\nselected_kb=%s\nmatched_kb=%s\npending_kb=%s\n' \
            "$_pcf_processed" "$_pcf_selected" "$_pcf_matched" "$_pcf_pending"
        [ ! -f "$STATE/.prog.summary" ] || awk -F= '
            $1=="storage_rebuild" || $1=="selected_items" ||
            $1=="matched_items" || $1=="pending_items" {print}
        ' "$STATE/.prog.summary"
    } > "$_pcf_tmp" 2>/dev/null && mv -f "$_pcf_tmp" "$PROG" 2>/dev/null
    _pcf_rc=$?
    rm -f "$_pcf_tmp"
    return "$_pcf_rc"
}

# ============ 硬盘身份与备份记录 ============
# 快照本身写在各自盘上（<盘>/OP15Backup/snapshots），换一块盘自然就是另一套。
# 但「换下来那块盘上还有几个快照、最后一次是什么时候」只有本地能记住 ——
# 所以这里维护一份跨盘记录，按卷 ID 去重，每块盘永远只留最新的一条。
REGISTRY="$STATE/disk-registry.tsv"

# 卷标 = 用户在电脑上看到的那块盘的名字（如 "Extreme SSD"）。
# blkid 读不到（只读挂载、或该卷没写卷标）就退回卷 ID，绝不留空。
disk_label() {
    _m="${1:-$MNT}"
    [ -n "$_m" ] || return 0
    _dev=$(awk -v m="$_m" '$2 == m { print $1; exit }' "${OP15_MOUNTS:-/proc/mounts}" 2>/dev/null)
    _lb=""
    if [ -n "$_dev" ]; then
        _lb=$(blkid -s LABEL -o value "$_dev" 2>/dev/null | head -1)
    fi
    [ -n "$_lb" ] || _lb="${_m##*/}"
    printf '%s' "$_lb"
}

# 记录一次成功的备份。$1 卷ID $2 卷标 $3 快照ID $4 时间 $5 本次字节 $6 该盘快照数
#
# 先写临时文件再原子 mv：面板和 APP 可能正好在读这张表，
# 让它们读到写了一半的内容比读不到更糟。
registry_put() {
    _rv="$1"; _rl="$2"; _rs="$3"; _rt="$4"; _rb="$5"; _rn="$6"
    _seen=$(date '+%Y-%m-%d %H:%M')
    mkdir -p "$STATE" 2>/dev/null
    {
        awk -F"$TAB" -v v="$_rv" 'NF && $1 != v' "$REGISTRY" 2>/dev/null
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$_rv" "$_rl" "$_rs" "$_rt" "$_rb" "$_rn" "$_seen"
    } > "$REGISTRY.new" 2>/dev/null && mv -f "$REGISTRY.new" "$REGISTRY" 2>/dev/null
}

# 某块盘在本地记录里的快照数（拿不到就当 0）
registry_snapcount() {
    [ -f "$REGISTRY" ] || { echo 0; return 0; }
    awk -F"$TAB" -v v="$1" '$1 == v { print $6; exit }' "$REGISTRY" 2>/dev/null | grep . || echo 0
}

# ============ 快照管理 ============
latest_snapshot() {  # $1 = snapshots dir
    list_snapshots "$1" | tail -1
}

list_snapshots() {  # $1 = snapshots dir
    for _snap_path in "$1"/*; do
        [ -d "$_snap_path" ] && [ -f "$_snap_path/meta.conf" ] || continue
        valid_snapshot_id "${_snap_path##*/}" && printf '%s\n' "${_snap_path##*/}"
    done | LC_ALL=C sort
}

prune_snapshots() {  # $1 = snapshots dir
    _sd="$1"
    [ -d "$_sd" ] || return 0

    # 配置被改坏（留空 / 写成非数字 / 写 0）时不能让算术炸掉，
    # 也不能把最后一条链删光——最少保留 1 条。
    _kf="$KEEP_FULL"
    case "$_kf" in ''|*[!0-9]*) _kf=1 ;; esac
    [ "$_kf" -ge 1 ] 2>/dev/null || _kf=1

    _n=$(list_snapshots "$_sd" | grep -c -- '-full$')
    [ "${_n:-0}" -gt "$_kf" ] || return 0

    _del=$((_n - _kf))
    list_snapshots "$_sd" > "$STATE/.snap.all.$$"
    _i=0
    _deleting=1
    while read -r _s; do
        [ -n "$_s" ] || continue
        case "$_s" in
            *-full)
                _i=$((_i + 1))
                [ "$_i" -gt "$_del" ] && _deleting=0
                ;;
        esac
        if [ "$_deleting" = "1" ]; then
            log "  清理旧快照 $_s"
            rm -rf "$_sd/$_s"
        fi
    done < "$STATE/.snap.all.$$"
    rm -f "$STATE/.snap.all.$$"
    return 0
}

# 清理过期日志
clean_logs() {
    _lk="${LOG_KEEP:-20}"
    case "$_lk" in ''|*[!0-9]*) _lk=20 ;; esac
    find "$LOGDIR" \( -name 'op15backup-*.log' -o -name 'scan-*.log' -o -name 'source-changes-*.log' \) -mtime "+$_lk" -exec rm -f {} + 2>/dev/null
    return 0
}
