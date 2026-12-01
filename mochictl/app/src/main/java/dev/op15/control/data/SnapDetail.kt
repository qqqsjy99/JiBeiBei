package dev.op15.control.data

import android.util.Base64
import dev.op15.control.root.Shell

/** 快照里某一类内容的统计 */
data class PartStat(val label: String, val count: Long, val bytes: Long, val unit: String)

data class SnapshotAppState(val kind: String, val pkg: String, val status: String, val count: Long, val source: String) {
    val failed: Boolean get() = status in setOf("pack_failed", "partial", "unreadable", "retained_failed")
    val retained: Boolean get() = failed || status == "retained"
}
data class SnapshotChange(val kind: String, val action: String, val key: String, val count: Long, val bytes: Long)
data class SnapshotChangeEntry(val kind: String, val action: String, val path: String, val bytes: Long) {
    val key: String get() = if (kind == "sdcard" && !path.contains('/')) "@root" else path.substringBefore('/')
}

/** 快照详情：这次写入多少，还原后是什么样 */
data class SnapDetail(
    val id: String,
    /** 这个快照在盘上的目录（三级页要按它去读某个目录的清单） */
    val dir: String,
    val type: String,
    val base: String,
    val time: String,
    val duration: String,
    /** 应用数据扫描异常标记（模块自检置 1）：这个快照的应用数据可能不完整 */
    val scanWarn: Boolean,
    val scanFailed: Int,
    /** 本次真正写入硬盘的量（增量只含变化） */
    val bytes: Long,
    /** 用户文件（sdcard）文件数 */
    val sdFiles: Long,
    /** 用户文件字节数 */
    val sdBytes: Long,
    /** 应用数据（appdata + userde）字节数 */
    val appBytes: Long,
    /** 三类加起来的总文件数 */
    val files: Long,
    val apps: Long,
    val apks: Long,
    val apkBytes: Long,
    val deleted: Long,
    /** 用户文件按一级目录：名字 / 文件数 / 字节 */
    val topDirs: List<Triple<String, Long, Long>>,
    /** 应用数据按包名 */
    val topApps: List<Triple<String, Long, Long>>,
    /** 清单里的图片文件（相对 /storage/emulated/0 的路径），用于生成缩略图 */
    val images: List<String>,
    /** 清单里有安装包的应用包名，用于取应用图标 */
    val apkPkgs: List<String>,
    /** 每个应用的安装包体积（apks.tsv 按包汇总；老清单可能没记，取不到就不显示） */
    val apkSizes: Map<String, Long>,
    val appStates: List<SnapshotAppState> = emptyList(),
    val changes: List<SnapshotChange> = emptyList(),
    val changeEntries: List<SnapshotChangeEntry> = emptyList(),
    val changesAvailable: Boolean = false,
    val partialBackup: Boolean = false,
) {
    val isFull: Boolean get() = type == "full"

    /**
     * 还原到这个快照之后，设备上被备份的数据有多大。
     *
     * 和 [bytes] 完全是两件事：增量快照只写变化的部分（可能几百兆），
     * 但还原后的数据量跟完整快照一个量级。列表里只写「本次写入」，
     * 用户自然会以为「增量加起来比完整还大」是算错了 —— 其实两个数没法相加。
     */
    val restoreBytes: Long get() = sdBytes + appBytes + apkBytes
}

/**
 * 快照内容的统计。
 *
 * 注意口径，这决定了界面上怎么写：
 * manifest 目录下的清单记的是**该时刻设备的完整状态**，而增量快照的 tar 里只装了
 * 相对基线的变化文件。所以这里统计出来的数字回答的是
 * 「还原到这个快照之后，设备上会是什么样」，而不是「这次写了多少」。
 * 后者只有 meta.conf 里的 bytes 能给。两者必须分开写，否则用户会以为增量快照也有几十 G。
 */
object SnapDetailReader {

    private val memory = object : LinkedHashMap<String, SnapDetail>(16, .75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, SnapDetail>?) = size > 16
    }
    private fun identity(snapDir: String, id: String, cacheKey: String, changes: Boolean) = "$snapDir/$id|$cacheKey|$changes"
    fun peek(snapDir: String, id: String, cacheKey: String, includeChanges: Boolean = false): SnapDetail? =
        synchronized(memory) { memory[identity(snapDir, id, cacheKey, includeChanges)] }

    private const val SEP = "@@sec@@"
    private const val STATE = "/data/adb/op15_backup/state"

    private fun quote(s: String) = "'" + s.replace("'", "'\\''") + "'"
    private fun cacheHash(s: String) = java.security.MessageDigest.getInstance("SHA-256")
        .digest(s.toByteArray()).joinToString("") { "%02x".format(it) }

    /**
     * @param cacheKey 一块盘 + 一个快照唯一对应一份缓存（如 "D817-D5ED-20261118-002000-full"）。
     *   大快照的清单有 110 万行，在 OTG 上读一遍要几十秒；同一个快照第二次打开不该再等。
     */
    @Synchronized
    fun read(snapDir: String, id: String, cacheKey: String = "", includeChanges: Boolean = true): SnapDetail {
        val key = identity(snapDir, id, cacheKey, includeChanges)
        synchronized(memory) { memory[key] }?.let { return it }
        val d = "$snapDir/$id"
        val cmd = buildString {
            append("cat ").append(quote(d)).append("/meta.conf 2>/dev/null; echo ").append(SEP).append("; ")
            // 用户文件：按一级目录汇总
            // 同一趟就把图片路径捎出来（只需前 18 张）：再单独读一遍百万行的清单，
            // 在 OTG 上就是白等十几秒。
            append("awk -F'\\t' 'NF>=3 { n++; b+=$1; split($3,a,\"/\"); t=index($3,\"/\")?a[1]:\"@root\"; c[t]++; s[t]+=$1; ")
            append("p=tolower($3); if (p ~ /\\.(jpg|jpeg|png|heic|heif|webp|gif)$/ && ++ic <= 60) printf \"img=%s\\n\", $3 } ")
            append("END { printf \"sd_n=%d\\nsd_b=%.0f\\n\", n, b; ")
            append("for (k in s) printf \"dir=%s\\t%d\\t%.0f\\n\", k, c[k], s[k] }' ")
            append(quote(d)).append("/manifest/sdcard.tsv 2>/dev/null; echo ").append(SEP).append("; ")
            // CE 与 DE 合并按包统计，设备加密数据独有的软件也必须可浏览。
            append("awk -F'\\t' 'NF>=3 { n++; b+=$1; split(FILENAME,f,\"/\"); name=f[length(f)]; p=(name ~ /^wechat_external(_u[0-9]+)?\\.tsv$/)?\"com.tencent.mm\":$3; split(p,a,\"/\"); p=a[1]; c[p]++; s[p]+=$1 } ")
            append("END { printf \"ad_n=%d\\nad_b=%.0f\\nad_pk=%d\\n\", n, b, length(s); ")
            append("for (k in s) printf \"app=%s\\t%d\\t%.0f\\n\", k, c[k], s[k] }' ")
            append(quote(d)).append("/manifest/appdata*.tsv ")
            append(quote(d)).append("/manifest/userde*.tsv ")
            append(quote(d)).append("/manifest/wechat_external*.tsv 2>/dev/null; echo ").append(SEP).append("; ")
            // 安装包：sig 形如 "path|size:mtime;path|size:mtime"
            append("awk -F'\\t' '{ pk++; k=split($2,ps,\";\"); one=0; ")
            append("for (i=1;i<=k;i++) { if (ps[i]==\"\") continue; ")
            append("p=index(ps[i],\"|\"); if (!p) continue; r=substr(ps[i],p+1); ")
            // 新清单是 "size:mtime"，v1.3 那批老快照只有 "size"。两种都要认，
            // 否则老快照的安装包体积会显示成 0 B。
            append("c=index(r,\":\"); v=(c>1)?substr(r,1,c-1):r; if (v+0>0) one+=v+0 } ")
            append("b+=one; printf \"apk=%s\\t%.0f\\n\", $1, one } ")
            append("END { printf \"apk_n=%d\\napk_b=%.0f\\n\", pk, b }' ")
            append(quote(d)).append("/manifest/apks.tsv 2>/dev/null; echo ").append(SEP).append("; ")
            append("cat ").append(quote(d)).append("/deleted/* 2>/dev/null | wc -l; echo ").append(SEP).append("; ")
            // 图片已经在上面的 sdcard 那趟里顺手取到了，这里只占一个空段，
            // 保持后续 parts 的索引不变。
            append("true; echo ").append(SEP).append("; ")
            // 安装包：apks/<包名>/<序号>-<文件名>.apk
            append("ls -1 ").append(quote(d)).append("/apks/*/*.apk 2>/dev/null; echo ").append(SEP).append("; ")
            append("cat ").append(quote(d)).append("/scan-report-appdata*.tsv ")
            append(quote(d)).append("/scan-report-userde*.tsv ")
            append(quote(d)).append("/scan-report-wechat_external*.tsv 2>/dev/null; echo ").append(SEP).append("; ")
            if (includeChanges) {
            // Old snapshots are compared read-only by the engine; never rewrite their manifests.
            append("if [ -f ").append(quote("$d/changes.tsv")).append(" ]; then cat ")
            append(quote("$d/changes.tsv")).append(" && echo changes_available=1")
            append("; else if sh /data/adb/op15_backup/bin/op15backup changes ").append(quote(id))
            append("; then echo changes_available=1; fi; fi | awk -F'\\t' '/^changes_available=1$/ {print; next} NF>=4 && $2 ~ /^(added|updated|deleted)$/ { ")
            append("split($3,p,\"/\"); key=($1==\"sdcard\" && index($3,\"/\")==0)?\"@root\":p[1]; ")
            append("g=$1 SUBSEP $2 SUBSEP key; n[g]++; b[g]+=$4; ")
            append("if(n[g]<=25) printf \"ci=%s\\t%s\\t%s\\t%.0f\\n\",$1,$2,$3,$4 } ")
            append("END {for(g in n) {split(g,p,SUBSEP); printf \"cg=%s\\t%s\\t%s\\t%d\\t%.0f\\n\",p[1],p[2],p[3],n[g],b[g]}}'; ")
            }
            append("echo ").append(SEP).append("; echo detail_end=1")
        }

        val cache = if (cacheKey.isNotBlank()) "$STATE/.detail-v6-${cacheHash("$cacheKey|$d|$includeChanges")}.raw" else ""
        val cached = if (cache.isEmpty()) "" else Shell.exec("cat $cache 2>/dev/null", 10_000).out
        val out = if (cached.contains("detail_end=1") && (!includeChanges || cached.contains("changes_available=1"))) {
            cached
        } else {
            val result = Shell.exec(cmd, 120_000)
            val fresh = result.out
            check(result.code == 0 && fresh.contains("detail_end=1")) { "快照读取未完成，请检查硬盘连接后重试" }
            check(kv(fresh.substringBefore(SEP))["type"] in setOf("full", "incr")) { "快照信息缺失，请检查硬盘连接" }
            if (cache.isNotEmpty() && (!includeChanges || fresh.contains("changes_available=1"))) {
                // base64 走一遍：内容里有路径、包名、制表符，直接塞进 printf 会被转义规则坑到
                val b64 = Base64.encodeToString(fresh.toByteArray(), Base64.NO_WRAP)
                Shell.exec("printf '%s' '$b64' | base64 -d > $cache 2>/dev/null", 15_000)
            }
            fresh
        }
        val parts = out.split(SEP)
        val meta = kv(parts.getOrNull(0).orEmpty())
        check(meta["type"] in setOf("full", "incr")) { "快照信息缺失，请检查硬盘连接" }
        val sd = kv(parts.getOrNull(1).orEmpty())
        val ad = kv(parts.getOrNull(2).orEmpty())
        val apk = kv(parts.getOrNull(3).orEmpty())
        val del = (parts.getOrNull(4) ?: "0").trim().toLongOrNull() ?: 0L

        val images = parts.getOrNull(1).orEmpty().lineSequence()
            .filter { it.startsWith("img=") }
            .map { it.removePrefix("img=").trim() }
            .filter { it.isNotEmpty() }
            .take(60)
            .toList()

        val apkSizes = LinkedHashMap<String, Long>()
        parts.getOrNull(3).orEmpty().lineSequence().forEach { line ->
            if (line.startsWith("apk=")) {
                val body = line.removePrefix("apk=")
                val tab = body.lastIndexOf('\t')
                if (tab > 0) {
                    apkSizes[body.substring(0, tab)] = body.substring(tab + 1).trim().toLongOrNull() ?: 0L
                }
            }
        }

        val apkPkgsFromArchives = (parts.getOrNull(6) ?: "").lineSequence()
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            // …/apks/<pkg>/1-base.apk → 包名是倒数第二段。
            // 之前写成 dropLast(2)，拿到的是 'apks'，界面上所有包名都会解析成同一个词。
            .mapNotNull { it.split('/').dropLast(1).lastOrNull() }
            .distinct()
            .toList()

        // Physical APKs in this write are only a subset of the logical snapshot.
        val apkPkgs = (apkSizes.keys + apkPkgsFromArchives).distinct().sorted()
        val appStates = parts.getOrNull(7).orEmpty().lineSequence().mapNotNull { line ->
            val f = line.split('\t')
            if (f.size < 4) null else SnapshotAppState(f[0], f[1], f[2], f[3].toLongOrNull() ?: 0L, f.getOrElse(4) { "" })
        }.toList()
        val changes = mutableListOf<SnapshotChange>()
        val entries = mutableListOf<SnapshotChangeEntry>()
        parts.getOrNull(8).orEmpty().lineSequence().forEach { line ->
            val f = line.substringAfter('=').split('\t')
            if (line.startsWith("cg=") && f.size >= 5) changes += SnapshotChange(f[0], f[1], f[2], f[3].toLongOrNull() ?: 0, f[4].toLongOrNull() ?: 0)
            if (line.startsWith("ci=") && f.size >= 4) entries += SnapshotChangeEntry(f[0], f[1], f[2], f[3].toLongOrNull() ?: 0)
        }

        val topDirs = parts.getOrNull(1).orEmpty().lineSequence()
            .filter { it.startsWith("dir=") }
            .mapNotNull { line ->
                val f = line.removePrefix("dir=").split('\t')
                if (f.size < 3) null
                else Triple(f[0], f[1].toLongOrNull() ?: 0L, f[2].toLongOrNull() ?: 0L)
            }
            .sortedByDescending { it.third }
            .toList()

        val topApps = parts.getOrNull(2).orEmpty().lineSequence()
            .filter { it.startsWith("app=") }
            .mapNotNull { line ->
                val f = line.removePrefix("app=").split('\t')
                if (f.size < 3) null
                else Triple(f[0], f[1].toLongOrNull() ?: 0L, f[2].toLongOrNull() ?: 0L)
            }
            .sortedByDescending { it.third }
            .toList()

        val adFiles = (ad["ad_n"] ?: "0").toLongOrNull() ?: 0L
        val adBytes = (ad["ad_b"] ?: "0").toLongOrNull() ?: 0L
        val deFiles = (ad["de_n"] ?: "0").toLongOrNull() ?: 0L
        val deBytes = (ad["de_b"] ?: "0").toLongOrNull() ?: 0L
        val pk = ((ad["ad_pk"] ?: "0").toLongOrNull() ?: 0L) + ((ad["de_pk"] ?: "0").toLongOrNull() ?: 0L)

        return SnapDetail(
            id = id,
            dir = d,
            type = meta["type"] ?: "?",
            base = meta["base"].orEmpty(),
            time = meta["time"].orEmpty(),
            duration = meta["duration"].orEmpty(),
            scanWarn = meta["scan_warn"] == "1",
            scanFailed = appStates.count { it.failed },
            bytes = (meta["bytes"] ?: "0").toLongOrNull() ?: 0L,
            sdFiles = (sd["sd_n"] ?: "0").toLongOrNull() ?: 0L,
            sdBytes = (sd["sd_b"] ?: "0").toLongOrNull() ?: 0L,
            appBytes = adBytes + deBytes,
            files = ((sd["sd_n"] ?: "0").toLongOrNull() ?: 0L) + adFiles + deFiles,
            apps = pk,
            apks = (apk["apk_n"] ?: "0").toLongOrNull() ?: 0L,
            apkBytes = (apk["apk_b"] ?: "0").toLongOrNull() ?: 0L,
            deleted = del,
            topDirs = topDirs,
            topApps = topApps,
            images = images,
            apkPkgs = apkPkgs,
            apkSizes = apkSizes,
            appStates = appStates,
            changes = changes.sortedWith(compareBy({ it.action }, { it.kind }, { it.key })),
            changeEntries = entries,
            changesAvailable = kv(parts.getOrNull(8).orEmpty())["changes_available"] == "1",
            partialBackup = meta["partial_backup"] == "1",
        ).also { synchronized(memory) { memory[key] = it } }
    }

    private fun kv(text: String): Map<String, String> {
        val m = HashMap<String, String>()
        text.lineSequence().forEach { line ->
            val i = line.indexOf('=')
            if (i > 0) m[line.substring(0, i).trim()] = line.substring(i + 1).trim()
        }
        return m
    }
}
