package dev.op15.control.data

import java.io.File
import java.security.MessageDigest

/** A historical metadata comparison; never evidence of current source state. */
data class BackupCapacity(
    val vid: String, val snapshot: String, val checkedAt: Long,
    val selectedKb: Long, val matchedKb: Long, val pendingKb: Long,
    val selectedItems: Long, val matchedItems: Long, val pendingItems: Long,
    val storageRebuild: Boolean = false,
)

/** Small, private, per disk/snapshot/selection cache for immediate historical display. */
class CapacityCache(private val directory: File) {
    companion object {
        const val MAX_AGE_SECONDS = 24 * 60 * 60L
        // Only settings that affect the scope, comparison or maintenance decision.
        fun scope(config: Map<String, String>, apps: List<String>, dirs: List<String>, external: List<String>): String =
            buildString {
                val keys = setOf("BACKUP_NAME", "BACKUP_SCOPE", "INCLUDE_DIRS", "EXCLUDE_DIRS", "BACKUP_FILES",
                    "BACKUP_APP_DATA", "BACKUP_DE", "BACKUP_APKS", "APP_MODE", "APP_WHITELIST", "APP_BLACKLIST",
                    "APP_TRANSIENT_PATHS", "FULL_EVERY")
                config.toSortedMap().filterKeys { it in keys }.forEach { (k, v) -> append("$k=$v\n") }
                apps.sorted().forEach { append("app:$it\n") }
                dirs.sorted().forEach { append("dir:$it\n") }
                external.sorted().forEach { append("external:$it\n") }
            }
        fun key(vid: String, snapshot: String, scope: String): String =
            MessageDigest.getInstance("SHA-256").digest("capacity-v1\n$vid\n$snapshot\n$scope".toByteArray())
                .joinToString("") { "%02x".format(it) }
    }
    private fun decode(file: File): BackupCapacity? = runCatching {
        require(file.isFile && file.name.matches(Regex("[a-f0-9]{64}")))
        val p = file.readText().trimEnd().split('\t')
        require(p.size == 11 && p[0] == "1")
        fun n(i: Int) = p[i].toLong().also { require(it >= 0) }
        require(p[10] == "0" || p[10] == "1")
        BackupCapacity(p[1], p[2], n(3), n(4), n(5), n(6), n(7), n(8), n(9), p[10] == "1")
    }.getOrNull()
    fun read(key: String, vid: String, snapshot: String, now: Long = System.currentTimeMillis() / 1000): BackupCapacity? = runCatching {
        require(key.matches(Regex("[a-f0-9]{64}")))
        val value = decode(File(directory, key)) ?: error("invalid cache entry")
        require(value.vid == vid && value.snapshot == snapshot)
        require(now - value.checkedAt in 0..MAX_AGE_SECONDS)
        value
    }.getOrNull()
    /** Cross-snapshot history remains historical; never used to skip a current comparison. */
    fun readHistory(vid: String, scope: String, now: Long = System.currentTimeMillis() / 1000): BackupCapacity? {
        val key = key(vid, "history", scope)
        val snapshot = runCatching { File(directory, key).readText().split('\t')[2] }.getOrNull() ?: return null
        return read(key, vid, snapshot, now)
    }
    fun writeHistory(scope: String, value: BackupCapacity) = write(key(value.vid, "history", scope), value)
    /**
     * Offline home summary for one disk. This deliberately has no 24-hour
     * freshness window: the screen labels it as a historical check and never
     * uses it to skip a live comparison after the disk is reconnected.
     */
    fun readLatest(vid: String): BackupCapacity? = runCatching {
        require(vid.isNotBlank())
        directory.listFiles()?.asSequence()
            ?.mapNotNull(::decode)
            ?.filter { it.vid == vid }
            ?.maxByOrNull { it.checkedAt }
    }.getOrNull()
    fun write(key: String, value: BackupCapacity) {
        runCatching {
            require(key.matches(Regex("[a-f0-9]{64}")))
            directory.mkdirs()
            val target = File(directory, key)
            val temp = File.createTempFile(".capacity-", ".tmp", directory)
            try {
                temp.writeText(listOf("1", value.vid, value.snapshot, value.checkedAt,
                    value.selectedKb, value.matchedKb, value.pendingKb, value.selectedItems,
                    value.matchedItems, value.pendingItems, if (value.storageRebuild) 1 else 0).joinToString("\t"))
                check(temp.renameTo(target))
            } finally { temp.delete() }
            directory.listFiles()?.filter { it.name.matches(Regex("[a-f0-9]{64}")) }
                ?.sortedByDescending { it.lastModified() }?.drop(12)?.forEach { it.delete() }
        }
    }
    fun clear() { directory.listFiles()?.forEach { it.delete() } }
}
