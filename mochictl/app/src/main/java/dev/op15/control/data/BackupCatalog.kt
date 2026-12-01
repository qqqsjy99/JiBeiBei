package dev.op15.control.data

import android.content.Context
import dev.op15.control.root.Shell

data class BackupAppChoice(
    val pkg: String, val label: String, val dataSelected: Boolean, val apkSelected: Boolean,
    val savedBytes: Long, val savedApk: Boolean, val status: String, val deStatus: String, val canExportApk: Boolean,
)
data class BackupDirChoice(val key: String, val selected: Boolean, val savedBytes: Long, val savedFiles: Int)
data class ExternalBackup(val path: String, val policy: String, val allocatedKb: Long = -1)
data class BackupCatalog(
    val vid: String = "", val snapshot: String = "", val apps: List<BackupAppChoice> = emptyList(),
    val dirs: List<BackupDirChoice> = emptyList(), val external: List<ExternalBackup> = emptyList(),
)

object BackupCatalogReader {
    private val labels = java.util.concurrent.ConcurrentHashMap<String, Pair<String, String>>()
    fun read(ctx: Context): BackupCatalog {
        val result = Shell.exec("sh ${Module.ENTRY} catalog", 60_000)
        val applications = runCatching { ctx.packageManager.getInstalledApplications(0).associateBy { it.packageName } }.getOrDefault(emptyMap())
        val locale = ctx.resources.configuration.locales.toLanguageTags()
        var vid = ""; var snap = ""; var sawDisk = false
        val apps = mutableListOf<BackupAppChoice>()
        val dirs = mutableListOf<BackupDirChoice>()
        val external = mutableListOf<ExternalBackup>()
        result.out.lineSequence().forEach { line ->
            val p = line.split('\t')
            when (p.firstOrNull()) {
                "disk" -> {
                    sawDisk = true
                    vid = p.getOrElse(1) { "" }
                    snap = p.getOrElse(2) { "" }
                }
                "app" -> if (p.size >= 8) {
                    val app = applications[p[1]]
                    val key = "$locale|${app?.sourceDir}|${app?.labelRes}|${app?.nonLocalizedLabel}"
                    val label = labels[p[1]]?.takeIf { it.first == key }?.second ?: runCatching {
                        app?.loadLabel(ctx.packageManager)?.toString() ?: p[1]
                    }.getOrDefault(p[1]).also { labels[p[1]] = key to it }
                    apps += BackupAppChoice(p[1], label, p[2] == "1", p[3] == "1", p[4].toLongOrNull() ?: 0, p[5] == "1", p[6], p[7], p.getOrNull(8) == "1")
                }
                "dir" -> if (p.size >= 5) dirs += BackupDirChoice(p[1], p[2] == "1", p[3].toLongOrNull() ?: 0, p[4].toIntOrNull() ?: 0)
                "external" -> if (p.size >= 4) external += ExternalBackup(p[2], p[3], p.getOrNull(4)?.toLongOrNull() ?: -1)
            }
        }
        // Accept valid machine rows even if a noisy root channel returns a
        // non-zero status after producing them. Never surface raw dir/app rows
        // as an exception: they otherwise fill the backup page as red text.
        check(sawDisk) {
            if (result.code == -9 || result.code == 124) {
                "读取备份范围超时，请保持硬盘连接后重试"
            } else {
                "读取备份范围失败（${result.code}），请确认硬盘已连接，现有备份不会被改动"
            }
        }
        val priority = listOf("DCIM", "Pictures", "Movies", "Download", "Documents", "Music", "Recordings", "@root")
        val orderedDirs = dirs.sortedWith(compareBy<BackupDirChoice>({ priority.indexOf(it.key).takeIf { n -> n >= 0 } ?: 100 }, { it.key }))
        return BackupCatalog(vid, snap, apps.sortedWith(compareBy({ it.label == it.pkg }, { it.label.lowercase() })), orderedDirs, external)
    }
}

object BackupCapacityReader {
    fun read(): BackupCapacity {
        val r = Shell.exec("sh ${Module.ENTRY} backup-plan", 57_000)
        check(r.ok) {
            if (r.code == -9 || r.code == 124) "容量核对超时，请重试或缩小范围"
            else "容量核对失败（${r.code}），请保持硬盘连接后重试"
        }
        val kv = r.out.lineSequence().mapNotNull { line ->
            val i = line.indexOf('='); if (i > 0) line.take(i) to line.substring(i + 1) else null
        }.toMap()
        fun number(key: String): Long = kv[key]?.toLongOrNull()?.takeIf { it >= 0 }
            ?: error("容量统计未完成，请重新核对")
        return BackupCapacity(kv["vid"].orEmpty(), kv["snapshot"].orEmpty(), number("checked_at"),
            number("selected_kb"), number("matched_kb"), number("pending_kb"),
            number("selected_items"), number("matched_items"), number("pending_items"), kv["storage_rebuild"] == "1")
    }
}
