package dev.op15.control.data

import dev.op15.control.root.Shell

data class LogFile(
    val id: String,
    val kind: String,
    val bytes: Long,
    val modified: Long,
    val runStatus: String = "",
    val started: String = "",
    val command: String = "",
) {
    val title: String get() = when {
        id == "task" -> "最近任务"
        kind == "run" -> if (runStatus == "legacy" || command.isBlank()) {
            "旧版任务记录"
        } else {
            "任务 · $command"
        }
        kind == "day" -> id.removePrefix("op15backup-").removeSuffix(".log").let {
            if (it.length == 8) "${it.take(4)}-${it.substring(4, 6)}-${it.takeLast(2)}" else it
        }
        id.startsWith("source-changes-") -> "源文件变化 · ${id.removePrefix("source-changes-").removeSuffix(".log") }"
        else -> "扫描诊断 · ${id.removePrefix("scan-").removeSuffix(".log") }"
    }
}

data class LogLine(val time: String, val message: String, val warning: Boolean)
data class LogPageData(
    val count: Long = 0,
    val page: Int = 0,
    val lines: List<LogLine> = emptyList(),
    val raw: String = "",
    val pageSize: Int = 100,
) {
    val hasOlder: Boolean get() = (page + 1L) * pageSize < count
}

object Logs {
    @Volatile private var cachedFiles: List<LogFile>? = null
    @Volatile private var cachedAtMs: Long = 0L

    private fun quote(s: String) = "'" + s.replace("'", "'\\''") + "'"

    @Synchronized
    fun list(force: Boolean = false): List<LogFile> {
        val now = System.currentTimeMillis()
        if (!force) {
            cachedFiles?.let { cached ->
                if (now - cachedAtMs in 0..2_000L) return cached
            }
        }
        val r = Shell.exec("sh ${Module.ENTRY} log-list", 15_000)
        check(r.ok) { r.out.trim().ifBlank { "读取日志文件失败" } }
        return r.out.lineSequence().mapNotNull { line ->
            val p = line.split('\t')
            if (p.size < 4 || p[1] !in setOf("task", "run", "day", "diagnostic")) null
            else LogFile(
                p[0], p[1], p[2].toLongOrNull() ?: 0, p[3].toLongOrNull() ?: 0,
                runStatus = p.getOrElse(4) { "" },
                started = p.getOrElse(5) { "" },
                command = p.getOrElse(6) { "" },
            )
        }.sortedWith(compareBy<LogFile> { it.id != "task" }.thenByDescending { it.modified }).toList()
            .also {
                cachedFiles = it
                cachedAtMs = now
            }
    }
    fun read(id: String, page: Int, query: String, level: String): LogPageData {
        val r = Shell.exec("sh ${Module.ENTRY} log-read ${quote(id)} $page ${quote(query)} ${quote(level)} 1000", 20_000)
        check(r.ok && "@@logbody@@\n" in r.out) { r.out.trim().ifBlank { "读取日志失败" } }
        val header = r.out.substringBefore("@@logbody@@\n")
        val count = header.lineSequence().firstOrNull { it.startsWith("log_count=") }?.substringAfter('=')?.toLongOrNull() ?: 0
        val pageSize = header.lineSequence().firstOrNull { it.startsWith("log_limit=") }?.substringAfter('=')?.toIntOrNull() ?: 1000
        val body = r.out.substringAfter("@@logbody@@\n").trimEnd('\n')
        val timestamp = Regex("^\\[([^]]+)]\\s*(.*)$")
        val lines = if (body.isEmpty()) emptyList() else body.lineSequence().map { text ->
            val m = timestamp.find(text)
            val message = m?.groupValues?.get(2) ?: text
            LogLine(m?.groupValues?.get(1).orEmpty(), message,
                listOf("!!", "[FAIL]", "[WARN]", "失败", "遗漏", "中止", "拒绝", "无法", "未能", "警告").any { it in message })
        }.toList()
        return LogPageData(count, page, lines, body, pageSize)
    }
    fun clear(id: String) = Shell.exec("sh ${Module.ENTRY} log-clear ${quote(id)}", 20_000)
}
