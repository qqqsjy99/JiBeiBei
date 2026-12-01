package dev.op15.control.data

import dev.op15.control.root.Shell
import android.util.Base64

/** 三级页里的一条：清单里的相对路径（已去掉所在目录前缀）+ 体积 */
data class SubEntry(val name: String, val bytes: Long)

/**
 * 某个目录 / 某个应用在快照里的内容。
 *
 * 清单是上百万行的 tsv（`体积\tmtime\t相对路径`），三级页只需要「这个目录下的东西」，
 * 所以在 awk 里就按前缀筛掉，不要把手里的全量清单搬到应用进程再过滤 ——
 * 那份清单在 OTG 上读一遍就是十几秒。
 */
data class SubDetail(
    /** 文件名/子路径，已去掉前缀 */
    val entries: List<SubEntry>,
    /** 这个目录下一共有多少个文件 */
    val count: Long,
    /** 一共多少字节 */
    val total: Long,
    /** 这个目录下的图片（带完整相对路径，缩略图要用它去 MediaStore 找） */
    val images: List<String>,
    /** 清单里超过 [ENTRY_LIMIT] 时界面要说「只显示前 N 个」 */
    val truncated: Boolean,
) {
    companion object {
        const val ENTRY_LIMIT = 80
        const val IMG_LIMIT = 24
    }
}

object SubDetailReader {

    private val memory = object : LinkedHashMap<String, SubDetail>(96, .75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, SubDetail>?) = size > 96
    }
    private fun identity(dir: String, prefix: String, isApp: Boolean, cacheKey: String, page: Int, query: String) =
        "$dir|$prefix|$isApp|$cacheKey|$page|$query"
    fun peek(dir: String, prefix: String, isApp: Boolean, cacheKey: String, page: Int = 0, query: String = ""): SubDetail? =
        synchronized(memory) { memory[identity(dir, prefix, isApp, cacheKey, page, query)] }

    private const val STATE = "/data/adb/op15_backup/state"

    private fun quote(s: String) = "'" + s.replace("'", "'\\''") + "'"
    private fun cacheHash(s: String) = java.security.MessageDigest.getInstance("SHA-256")
        .digest(s.toByteArray()).joinToString("") { "%02x".format(it) }

    /**
     * @param prefix 目录名（`Pictures`）或包名（`com.tencent.mm`），不带尾斜杠
     * @param isApp 走应用数据的清单（appdata.tsv）还是用户文件（sdcard.tsv）
     */
    @Synchronized
    fun read(dir: String, prefix: String, isApp: Boolean, cacheKey: String = "", page: Int = 0, query: String = ""): SubDetail {
        require(page >= 0)
        val key = identity(dir, prefix, isApp, cacheKey, page, query)
        synchronized(memory) { memory[key] }?.let { return it }
        val offset = page.toLong() * SubDetail.ENTRY_LIMIT
        val manifest = if (isApp) "appdata*.tsv" else "sdcard.tsv"
        val pre = prefix.trim('/').trimEnd('/') + "/"


        val cache = if (cacheKey.isBlank()) "" else
            "$STATE/.sub-v8-${cacheHash("$dir|$cacheKey|$manifest|$pre|$page|$query")}.raw"
        val cached = if (cache.isEmpty()) "" else Shell.exec("cat $cache 2>/dev/null", 10_000).out
        val out = if (cached.isNotBlank()) cached else {
            // Keep at most three immutable snapshot manifest mirrors on internal storage.
            // Publishing the directory last prevents partial copies being used after interruption.
            val local = "$STATE/.browse-v1-${cacheHash("$dir|$cacheKey") }"
            val source = quote("$dir/manifest")
            val mirror = quote(local)
            val prepare = "if [ ! -d $mirror ]; then t=\$(mktemp -d $STATE/.browse-build.XXXXXX) || exit 1; " +
                "if cp $source/sdcard.tsv $source/appdata.tsv $source/userde.tsv \"\$t/\" && " +
                "for p in $source/appdata_u*.tsv $source/userde_u*.tsv $source/wechat_external*.tsv; do " +
                "[ ! -f \"\$p\" ] || cp \"\$p\" \"\$t/\" || exit 1; done; then " +
                "mv \"\$t\" $mirror || { rm -rf \"\$t\"; exit 1; }; else rm -rf \"\$t\"; exit 1; fi; fi"
            // Mirrors are an optimization: old snapshots may legitimately omit a category.
            // Fall back to the original source when a complete mirror cannot be made.
            val prepared = Shell.exec(prepare, 60_000).code == 0
            val readDir = if (prepared) local else "$dir/manifest"
            if (prepared) Shell.exec("ls -td $STATE/.browse-v1-* 2>/dev/null | tail -n +4 | while IFS= read -r p; do [ \"\$p\" = $mirror ] || rm -rf \"\$p\"; done", 10_000)
            val cmd = buildString {
                if (isApp) {
                    append("awk -F'\\t' 'NF>=3 {")
                    append("if(FILENAME ~ /wechat_external(_u[0-9]+)?\\.tsv$/) $3=\"com.tencent.mm/\" ((FILENAME ~ /_u[0-9]+\\.tsv$/) ? \"双开共享存储数据/\" : \"共享存储数据/\") $3; ")
                    append("else {prefix=(FILENAME ~ /userde(_u[0-9]+)?\\.tsv$/) ? ((FILENAME ~ /_u[0-9]+\\.tsv$/) ? \"双开设备加密数据/\" : \"设备加密数据/\") : ((FILENAME ~ /_u[0-9]+\\.tsv$/) ? \"双开应用数据/\" : \"应用数据/\"); ")
                    append("$3=substr($3,1,index($3,\"/\")) prefix substr($3,index($3,\"/\")+1)} ")
                    append("print $1 \"\\t\" $2 \"\\t\" $3}' ")
                    append(quote(readDir)).append("/appdata*.tsv ").append(quote(readDir)).append("/userde*.tsv ")
                    append(quote(readDir)).append("/wechat_external*.tsv 2>/dev/null | ")
                }
                append("OP15_PREFIX=").append(quote(pre)).append(" OP15_QUERY=").append(quote(query)).append(" awk -F'\\t' 'BEGIN { pre=ENVIRON[\"OP15_PREFIX\"]; query=tolower(ENVIRON[\"OP15_QUERY\"]) } ")
                append("(pre==\"@root/\" ? index(\$3,\"/\")==0 : index(\$3, pre)==1) { full=(pre==\"@root/\")?\$3:substr(\$3, length(pre)+1); ")
                // Caches and metadata remain searchable, but no longer occupy
                // the first page in place of the user's actual media.
                append("if(query==\"\" && full ~ /(^|\\/)\\.[^\\/]/) next; ")
                append("if(query!=\"\" && index(tolower(full),query)==0) next; ")
                append("n++; b+=\$1; ")
                append("if (++k>").append(offset).append(" && k<=").append(offset + SubDetail.ENTRY_LIMIT).append(") printf \"e=%s\\t%.0f\\n\", full, \$1; ")
                // 图片在同一趟里捎出来：再单独扫一遍清单，在 OTG 上就是白等十几秒
                append("q=tolower(\$3); ")
                append("if (q ~ /\\.(jpg|jpeg|png|heic|heif|webp|gif)$/ && k>").append(offset).append(" && k<=").append(offset + SubDetail.IMG_LIMIT)
                append(") printf \"img=%s\\n\", \$3 } ")
                append("END { printf \"n=%d\\nb=%.0f\\n\", n, b }' ")
                if (!isApp) append(quote(readDir)).append("/").append(manifest).append(" 2>/dev/null")
            }
            val result = Shell.exec(cmd, 60_000)
            val fresh = result.out
            check(result.code == 0 && fresh.lineSequence().any { it.startsWith("n=") }) { "内容读取未完成，请检查硬盘后重试" }
            if (cache.isNotEmpty() && fresh.isNotBlank()) {
                Shell.exec("printf '%s' '${Base64.encodeToString(fresh.toByteArray(), Base64.NO_WRAP)}' | base64 -d > $cache 2>/dev/null", 10_000)
            }
            fresh
        }

        val entries = ArrayList<SubEntry>()
        val images = ArrayList<String>()
        var count = 0L
        var total = 0L
        out.lineSequence().forEach { line ->
            when {
                line.startsWith("e=") -> {
                    val body = line.removePrefix("e=")
                    val tab = body.lastIndexOf('\t')
                    if (tab > 0) {
                        entries += SubEntry(
                            body.substring(0, tab),
                            body.substring(tab + 1).trim().toLongOrNull() ?: 0L,
                        )
                    }
                }
                line.startsWith("img=") -> images += line.removePrefix("img=").trim()
                line.startsWith("n=") -> count = line.removePrefix("n=").trim().toLongOrNull() ?: 0L
                line.startsWith("b=") -> total = line.removePrefix("b=").trim().toLongOrNull() ?: 0L
            }
        }
        return SubDetail(
            entries = entries,
            count = count,
            total = total,
            images = images,
            truncated = count > offset + entries.size,
        ).also { synchronized(memory) { memory[key] = it } }
    }
}
