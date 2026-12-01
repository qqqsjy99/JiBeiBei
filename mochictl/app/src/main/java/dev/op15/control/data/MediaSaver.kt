package dev.op15.control.data

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.provider.MediaStore
import java.io.File

data class SaveMediaResult(
    val location: String = "",
    val error: String = "",
) {
    val ok: Boolean get() = location.isNotBlank()
}

/**
 * Copies a preview cache file into the public MediaStore so the original
 * picture, video or audio can be opened by the system gallery, file manager
 * and media players. The tar snapshot remains the authoritative backup.
 */
object MediaSaver {
    fun save(context: Context, sourcePath: String, archivePath: String): SaveMediaResult {
        val source = File(sourcePath)
        if (!source.isFile || source.length() <= 0L) {
            return SaveMediaResult(error = "预览文件不存在或为空")
        }

        val extension = archivePath.substringAfterLast('.', "").lowercase()
        val media = mediaType(extension) ?: return SaveMediaResult(error = "此文件类型不支持保存到媒体库")
        val name = archivePath.substringAfterLast('/').ifBlank { "op15-${System.currentTimeMillis()}.${media.extension}" }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, media.mime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, "${media.directory}/机备备")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }

        val collection = when (media.kind) {
            MediaKind.IMAGE -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            MediaKind.VIDEO -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            MediaKind.AUDIO -> MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
        }
        var uri: Uri? = null
        return try {
            uri = context.contentResolver.insert(collection, values)
                ?: return SaveMediaResult(error = "系统媒体库拒绝创建文件")
            context.contentResolver.openOutputStream(uri, "w").use { output ->
                requireNotNull(output) { "无法打开媒体库输出文件" }
                source.inputStream().use { input -> input.copyTo(output) }
            }
            val done = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
            context.contentResolver.update(uri, done, null, null)
            SaveMediaResult(location = "${media.directory}/机备备/$name")
        } catch (e: Exception) {
            uri?.let { runCatching { context.contentResolver.delete(it, null, null) } }
            SaveMediaResult(error = e.message ?: e.javaClass.simpleName)
        }
    }

    private enum class MediaKind { IMAGE, VIDEO, AUDIO }

    private data class MediaInfo(
        val kind: MediaKind,
        val directory: String,
        val mime: String,
        val extension: String,
    )

    private fun mediaType(extension: String): MediaInfo? = when (extension) {
        "jpg", "jpeg" -> MediaInfo(MediaKind.IMAGE, "Pictures", "image/jpeg", "jpg")
        "png" -> MediaInfo(MediaKind.IMAGE, "Pictures", "image/png", "png")
        "heic", "heif" -> MediaInfo(MediaKind.IMAGE, "Pictures", "image/heic", "heic")
        "webp" -> MediaInfo(MediaKind.IMAGE, "Pictures", "image/webp", "webp")
        "gif" -> MediaInfo(MediaKind.IMAGE, "Pictures", "image/gif", "gif")
        "bmp" -> MediaInfo(MediaKind.IMAGE, "Pictures", "image/bmp", "bmp")
        "avif" -> MediaInfo(MediaKind.IMAGE, "Pictures", "image/avif", "avif")
        "mp4" -> MediaInfo(MediaKind.VIDEO, "Movies", "video/mp4", "mp4")
        "m4v" -> MediaInfo(MediaKind.VIDEO, "Movies", "video/x-m4v", "m4v")
        "mkv" -> MediaInfo(MediaKind.VIDEO, "Movies", "video/x-matroska", "mkv")
        "mov" -> MediaInfo(MediaKind.VIDEO, "Movies", "video/quicktime", "mov")
        "webm" -> MediaInfo(MediaKind.VIDEO, "Movies", "video/webm", "webm")
        "3gp" -> MediaInfo(MediaKind.VIDEO, "Movies", "video/3gpp", "3gp")
        "avi" -> MediaInfo(MediaKind.VIDEO, "Movies", "video/x-msvideo", "avi")
        "flv" -> MediaInfo(MediaKind.VIDEO, "Movies", "video/x-flv", "flv")
        "ts" -> MediaInfo(MediaKind.VIDEO, "Movies", "video/mp2t", "ts")
        "m4a" -> MediaInfo(MediaKind.AUDIO, "Music", "audio/mp4", "m4a")
        "aac" -> MediaInfo(MediaKind.AUDIO, "Music", "audio/aac", "aac")
        "mp3" -> MediaInfo(MediaKind.AUDIO, "Music", "audio/mpeg", "mp3")
        "wav" -> MediaInfo(MediaKind.AUDIO, "Music", "audio/wav", "wav")
        "ogg" -> MediaInfo(MediaKind.AUDIO, "Music", "audio/ogg", "ogg")
        "opus" -> MediaInfo(MediaKind.AUDIO, "Music", "audio/opus", "opus")
        "flac" -> MediaInfo(MediaKind.AUDIO, "Music", "audio/flac", "flac")
        "amr" -> MediaInfo(MediaKind.AUDIO, "Music", "audio/amr", "amr")
        else -> null
    }
}
