package dev.op15.control.data

import android.content.ContentUris
import android.content.Context
import android.net.Uri
import android.provider.MediaStore
import androidx.documentfile.provider.DocumentFile
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.withContext
import java.io.File

enum class MediaKind(val label: String) {
    Photo("照片"),
    Video("视频"),
    Audio("录音与音频"),
}

data class MediaItem(
    val id: Long,
    val uri: Uri,
    val name: String,
    val size: Long,
    val dateModified: Long,
    val relativePath: String,
    val kind: MediaKind,
)

data class MediaScanResult(
    val items: List<MediaItem>,
    val errors: List<String> = emptyList(),
)

/**
 * 免 root 模式的取数来源：MediaStore。
 * 不需要任何路径权限，拿到 READ_MEDIA_* 就能读到全机的照片、视频、音频，
 * 而且系统已经帮我们维护好了「这张图在哪个相册目录」。
 */
object MediaScanner {

    suspend fun scan(ctx: Context): MediaScanResult = withContext(Dispatchers.IO) {
        val out = ArrayList<MediaItem>(4096)
        val errors = ArrayList<String>(3)
        collect(ctx, MediaStore.Images.Media.EXTERNAL_CONTENT_URI, MediaKind.Photo, out)?.let(errors::add)
        collect(ctx, MediaStore.Video.Media.EXTERNAL_CONTENT_URI, MediaKind.Video, out)?.let(errors::add)
        collect(ctx, MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, MediaKind.Audio, out)?.let(errors::add)
        MediaScanResult(out, errors)
    }

    private fun collect(ctx: Context, base: Uri, kind: MediaKind, out: MutableList<MediaItem>): String? {
        val proj = arrayOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.DATE_MODIFIED,
            MediaStore.MediaColumns.RELATIVE_PATH,
        )
        try {
            val cursor = ctx.contentResolver.query(base, proj, null, null, null)
                ?: return "${kind.label}媒体库暂时不可用"
            cursor.use { c ->
                while (c.moveToNext()) {
                    val id = c.getLong(0)
                    val name = c.getString(1) ?: continue
                    val size = c.getLong(2)
                    if (size <= 0L) continue
                    val rel = c.getString(4).orEmpty()
                    // 备份目录里的是我们自己写出去的文件。目标文件夹如果选在被扫描的树里
                    // （比如直接选 DCIM），不排除掉下一次扫描就会把副本当新文件再备一遍，
                    // 越备越多。所以带 /OP15/ 的路径一律跳过。
                    if (rel.contains("OP15/")) continue
                    out += MediaItem(
                        id = id,
                        uri = ContentUris.withAppendedId(base, id),
                        name = name,
                        size = size,
                        dateModified = c.getLong(3),
                        relativePath = rel,
                        kind = kind,
                    )
                }
            }
            return null
        } catch (e: Throwable) {
            // 权限被撤或某个卷不可读时保留其他类别，并把失败告诉界面，
            // 不能把“读取失败”静默显示成“0 项”。
            val detail = e.message?.replace('\n', ' ')?.take(100).orEmpty()
            return "${kind.label}读取失败" + detail.takeIf { it.isNotBlank() }?.let { "：$it" }.orEmpty()
        }
    }
}

/** 已经备过哪些文件。放 filesDir，卸载 APP 就没了，但那只影响「是否重传一遍」 */
class MediaIndex(private val ctx: Context, destination: String? = null) {

    private var file = indexFile(destination)
    private val keys = HashSet<String>(8192)
    private var dirty = false

    init {
        if (file.exists()) {
            runCatching {
                file.forEachLine { if (it.isNotBlank()) keys.add(it) }
            }
        }
    }

    private fun indexFile(destination: String?): File {
        val hash = java.security.MessageDigest.getInstance("SHA-256")
            .digest(destination.orEmpty().toByteArray()).joinToString("") { "%02x".format(it) }
        return File(ctx.filesDir, "media-index-$hash.txt")
    }

    @Synchronized fun selectDestination(destination: String) {
        save()
        file = indexFile(destination)
        keys.clear()
        if (file.exists()) file.forEachLine { if (it.isNotBlank()) keys.add(it) }
        dirty = false
    }

    fun keyOf(i: MediaItem): String = "${i.uri}|${i.size}|${i.dateModified}"

    @Synchronized fun contains(i: MediaItem): Boolean = keys.contains(keyOf(i))

    @Synchronized fun add(i: MediaItem) {
        if (keys.add(keyOf(i))) dirty = true
    }

    @Synchronized fun save() {
        if (!dirty) return
        runCatching {
            val temp = File(file.parentFile, file.name + ".tmp")
            temp.bufferedWriter().use { w -> keys.forEach { w.write(it); w.newLine() } }
            if (temp.renameTo(file)) dirty = false
        }
    }

    @Synchronized fun clear() {
        keys.clear()
        dirty = true
        save()
    }

    val count: Int @Synchronized get() = keys.size
}

data class MediaProgress(
    val running: Boolean,
    val doneBytes: Long,
    val totalBytes: Long,
    val copied: Int,
    val failed: Int,
    val current: String,
    val speedBps: Long = 0L,
)

/**
 * 免 root 备份本体：把 MediaStore 里的文件复制到用户选的 SAF 目录。
 *
 * 为什么必须走 SAF：Android 10 之后应用拿不到任意目录的写权限，
 * 移动硬盘也一样。用户用系统选择器授权一次（可以持久保存），
 * 之后 openOutputStream 就能直接往盘上写，不需要 root。
 */
object MediaBackup {

    /**
     * @param destRoot 已经选好的树 URI
     * @param onTick 每完成一个文件回调一次
     */
    suspend fun run(
        ctx: Context,
        destRoot: Uri,
        items: List<MediaItem>,
        index: MediaIndex,
        onTick: (doneBytes: Long, copied: Int, failed: Int, current: String) -> Unit,
    ): Pair<Int, Int> = withContext(Dispatchers.IO) {
        val root = DocumentFile.fromTreeUri(ctx, destRoot)
            ?: throw java.io.IOException("备份位置不可用，请重新选择硬盘目录")
        var done = 0L
        var copied = 0
        var failed = 0

        // 目录缓存：<树>/OP15/照片/DCIM/Camera 这种层级按需建，别每个文件都 findFile 一遍
        val dirCache = HashMap<String, DocumentFile>()
        fun dirFor(kind: MediaKind, rel: String): DocumentFile? {
            // SAF 的目录名不能带 /，自己换成 _，别指望 provider 帮你清洗
            // （否则不同实现出来的名字不一样，同一张卡上看着像两个相册）
            val segments = rel.trim('/').split('/').filter { it.isNotBlank() }
            if (segments.any { it == "." || it == ".." }) return null
            val key = "${kind.name}/$rel"
            dirCache[key]?.let { return it }
            var cur = root.findFile("OP15") ?: root.createDirectory("OP15") ?: return null
            for (seg in listOf(kind.label) + segments.ifEmpty { listOf("其他") }) {
                cur = cur.findFile(seg) ?: cur.createDirectory(seg) ?: return null
            }
            dirCache[key] = cur
            return cur
        }

        try { coroutineScope {
            for (item in items) {
                ensureActive()
                val dir = dirFor(item.kind, item.relativePath)
                if (dir == null) {
                    failed++
                    onTick(done, copied, failed, item.name)
                    continue
                }
                val ok = copyOne(ctx, item, dir)
                if (ok) {
                    index.add(item)
                    done += item.size
                    copied++
                } else {
                    failed++
                }
                if (copied % 20 == 0) index.save()
                onTick(done, copied, failed, item.name)
            }
        } } finally { index.save() }
        copied to failed
    }

    private suspend fun copyOne(ctx: Context, item: MediaItem, dir: DocumentFile): Boolean {
        var name = item.name
        // 同名文件换成带 id 的名字，避免反复 createFile 生成 IMG_1.jpg、IMG_2.jpg 这种垃圾
        if (dir.findFile(name) != null) {
            val dot = name.lastIndexOf('.')
            name = if (dot > 0) {
                name.substring(0, dot) + "_${item.id}_${item.dateModified}" + name.substring(dot)
            } else {
                "${name}_${item.id}_${item.dateModified}"
            }
        }
        val mime = guessMime(item.name)
        var dst: DocumentFile? = null
        var complete = false
        return try {
            // 先写临时文件，完成并核对大小后改名，避免失败副本覆盖之前的备份。
            val temp = dir.createFile(mime, ".op15-${item.id}-${System.nanoTime()}.partial") ?: return false
            dst = temp
            val bytes = ctx.contentResolver.openInputStream(item.uri)?.use { ins ->
                ctx.contentResolver.openOutputStream(temp.uri, "wt")?.use { outs ->
                    val buffer = ByteArray(128 * 1024)
                    var total = 0L
                    while (true) {
                        currentCoroutineContext().ensureActive()
                        val n = ins.read(buffer)
                        if (n < 0) break
                        outs.write(buffer, 0, n)
                        total += n
                    }
                    total
                } ?: return false
            } ?: return false
            if (bytes != item.size || temp.length() != bytes) return false
            complete = temp.renameTo(name)
            complete
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            false
        } finally {
            if (!complete) runCatching { dst?.delete() }
        }
    }

    private fun guessMime(name: String): String = when (name.substringAfterLast('.', "").lowercase()) {
        "jpg", "jpeg" -> "image/jpeg"
        "png" -> "image/png"
        "heic", "heif" -> "image/heic"
        "webp" -> "image/webp"
        "gif" -> "image/gif"
        "mp4" -> "video/mp4"
        "mov" -> "video/quicktime"
        "mkv" -> "video/x-matroska"
        "3gp" -> "video/3gpp"
        "m4a" -> "audio/mp4"
        "mp3" -> "audio/mpeg"
        "wav" -> "audio/wav"
        "amr" -> "audio/amr"
        "ogg", "opus" -> "audio/ogg"
        "aac" -> "audio/aac"
        else -> "application/octet-stream"
    }
}
