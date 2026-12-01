package dev.op15.control.data

import dev.op15.control.root.Shell
import dev.op15.control.root.ShellResult

data class Snap(
    val id: String,
    val type: String,
    val size: String,
    val duration: String,
    val time: String,
    val scanStatus: String = "未记录",
    val coveredBytes: Long? = null,
    val changesAdded: Long? = null,
    val changesUpdated: Long? = null,
    val changesDeleted: Long? = null,
    val healthStatus: String = "pending",
    val healthLevel: String = "",
    val healthChecked: String = "",
    val recoverable: Boolean = true,
    val healthMessage: String = "",
) {
    val isFull: Boolean get() = type == "full"
}

/**
 * 一块用过的移动硬盘。
 *
 * 快照本身写在各自盘上，换一块盘就是另一套；这份记录在本地（state/disk-registry.tsv），
 * 所以盘拔下来之后仍然知道「那块盘上有几个快照、最后一次是什么时候」。
 */
data class DiskRec(
    val vid: String,
    val label: String,
    val lastSnap: String,
    val lastTime: String,
    val lastKb: Long,
    val snaps: Int,
)

data class Progress(
    val running: Boolean,
    val phase: String,
    val item: String,
    val doneKb: Long,
    val totalKb: Long,
    val speedKb: Long,
    val pc: Int,
    val etaSec: Long,
    /** 正在扫描（枚举上百万文件）：此时 done 不动、total 还没算全，不能当百分比看 */
    val scanning: Boolean = false,
    /** Task-wide estimated workflow progress, independent of per-category byte totals. */
    val overall: Boolean = false,
    val status: String = "",
    val planned: Boolean = false,
    val storageRebuild: Boolean = false,
    val selectedKb: Long = 0,
    val matchedKb: Long = 0,
    val pendingKb: Long = 0,
    val processedKb: Long = 0,
    val diskFreeKb: Long = 0,
)

data class WechatRun(
    val state: String = "idle",
    val mode: String = "",
    val phase: String = "",
    val pc: Int = 0,
    val detail: String = "尚未在机备备内直接备份或恢复微信数据",
    val title: String = "",
    val disk: String = "",
    val record: String = "",
    val alive: Boolean = false,
    val updatedText: String = "",
) {
    val running: Boolean get() = state == "running" && alive
}

data class MediaExport(
    val path: String? = null,
    val error: String? = null,
) {
    val ok: Boolean get() = path != null
}

data class MediaMirrorExport(
    val directory: String = "",
    val files: Long = 0,
    val bytes: Long = 0,
    val reused: Boolean = false,
    val error: String = "",
) {
    val ok: Boolean get() = directory.isNotBlank()
}

data class VaultVideoPlan(
    val status: String = "unavailable",
    val items: Long = 0,
    val bytes: Long = 0,
    /** -1 means the current disk is offline, so exported bytes are unknown. */
    val exportedItems: Long = -1,
    val exportedBytes: Long = -1,
    val pendingItems: Long = -1,
    val pendingBytes: Long = -1,
    val missingItems: Long = 0,
    val target: String = "",
    val error: String = "",
) {
    val known: Boolean get() = status == "ok" || status == "source_only"
    val diskKnown: Boolean get() = exportedBytes >= 0
    val allExported: Boolean get() = diskKnown && pendingItems == 0L
    val available: Boolean get() = status != "unavailable" && status != "error" && status != "disabled"
}

data class RestoreSafetyPoint(
    val id: String,
    val time: String,
    val target: String,
    val scope: String,
    val bytes: Long,
    val status: String,
)

data class Tick(
    val log: String,
    val progress: Progress?,
    val done: String,
    val locked: Boolean,
    val wechat: WechatRun,
    /** /mnt/media_rw 下的卷 ID。插拔盘时它变了，界面要立刻重读 info，而不是等 5 个 tick */
    val vols: String = "",
)

/**
 * 模块的命令行接口。APP 不自己实现备份逻辑，只调度模块那套脚本，
 * 保证命令行、Web 面板、这个 APP 三边行为完全一致。
 */
object Module {

    const val BASE = "/data/adb/op15_backup"
    const val ENTRY = "$BASE/bin/op15backup"
    const val BG = "$BASE/bin/op15bg"
    const val CONF = "$BASE/config.conf"

    private const val LOG = "$BASE/state/task.log"
    private const val DONE = "$BASE/state/task.done"
    private const val PROG = "$BASE/state/progress"
    private const val LOCK = "$BASE/state/backup.lock"

    /** 日志里不会出现的分隔符，用来把一次 exec 的几段输出拆开 */
    private const val SEP = "@@op15@@"

    fun installed(): Boolean =
        Shell.exec("test -f $ENTRY && echo 1 || echo 0", 10_000).out.trim() == "1"

    fun connection(): Map<String, String> = parseKv(Shell.exec("sh $ENTRY connection", 8_000).out)

    fun info(): Map<String, String> = parseKv(Shell.exec("sh $ENTRY info", 20_000).out)

    /**
     * 删一个快照。被后续快照当基线时后端会拒绝 —— 那不是错误，
     * 是「删了这串就还原不回去」的保护，要把原因原样带回界面。
     */
    fun deleteSnap(id: String): Pair<Boolean, String> {
        val r = Shell.exec("sh $ENTRY delete ${quote(id)}", 60_000)
        val msg = r.out.lineSequence().filter { it.isNotBlank() }.lastOrNull().orEmpty()
        return r.ok to msg
    }

    /** 用过的所有硬盘（含当前没插的），按最后备份时间倒序 */
    fun disks(): List<DiskRec> {
        val out = Shell.exec("sh $ENTRY disks", 20_000).out
        return out.lineSequence().mapNotNull { line ->
            val t = line.trim()
            if (t.isEmpty() || t.startsWith("（")) return@mapNotNull null
            val p = t.split('|')
            if (p.size < 6) return@mapNotNull null
            DiskRec(
                vid = p[0],
                // 卷标读不到时后端会退回卷 ID，这里再兜一次
                label = p[1].ifBlank { p[0] },
                lastSnap = p[2],
                lastTime = p[3],
                lastKb = p[4].toLongOrNull() ?: 0L,
                snaps = p[5].toIntOrNull() ?: 0,
            )
        }.sortedByDescending { it.lastTime }.toList()
    }

    fun snapshots(): List<Snap> {
        val out = Shell.exec("sh $ENTRY list --machine", 30_000).out
        val re = Regex("""^(\d{8}-\d{6}-(?:full|incr))\s+(\S+)\s+(\S+)\s+(\S+)\s+(未告警|有遗漏|未验证|范围有限|未记录)\s+(.+)$""")
        val oldRe = Regex("""^(\d{8}-\d{6}-(?:full|incr))\s+(\S+)\s+(\S+)\s+(\S+)\s+(.+)$""")
        return out.lineSequence().mapNotNull { line ->
            val fields = line.split('\t')
            if (fields.size >= 11 && Regex("\\d{8}-\\d{6}-(full|incr)").matches(fields[0])) {
                return@mapNotNull Snap(
                    id = fields[0], type = fields[1], size = fields[2], duration = fields[3],
                    time = fields[4], scanStatus = fields[5], coveredBytes = fields[6].toLongOrNull(),
                    changesAdded = fields[7].toLongOrNull(), changesUpdated = fields[8].toLongOrNull(),
                    changesDeleted = fields[9].toLongOrNull(),
                    healthStatus = fields.getOrElse(11) { "pending" },
                    healthLevel = fields.getOrElse(12) { "" },
                    healthChecked = fields.getOrElse(13) { "" },
                    recoverable = fields.getOrElse(14) { "1" } == "1",
                    healthMessage = fields.getOrElse(15) { "" },
                )
            }
            val text = line.trim()
            val m = re.find(text)
            if (m != null) {
                Snap(
                    id = m.groupValues[1], type = m.groupValues[2], size = m.groupValues[3],
                    duration = m.groupValues[4], time = m.groupValues[6].trim(),
                    scanStatus = m.groupValues[5],
                )
            } else {
                val old = oldRe.find(text) ?: return@mapNotNull null
                Snap(old.groupValues[1], old.groupValues[2], old.groupValues[3], old.groupValues[4], old.groupValues[5].trim(), "未记录")
            }
        }.toList().asReversed() // 新的排前面
    }

    /**
     * 一次 exec 同时取日志、进度、退出码、锁状态。
     * 轮询每秒一次，拆成四次 su 调用的话光进程开销就够吃掉一轮间隔。
     */
    fun tick(): Tick {
        val cmd = buildString {
            append("tail -c 6000 ").append(LOG).append(" 2>/dev/null; echo ").append(SEP)
            append("; cat ").append(PROG).append(" 2>/dev/null; echo ").append(SEP)
            append("; cat ").append(DONE).append(" 2>/dev/null; echo ").append(SEP)
            append("; p=\$(cat $LOCK/pid 2>/dev/null); case \"\$p\" in ''|*[!0-9]*) echo 0 ;; *) kill -0 \"\$p\" 2>/dev/null && echo 1 || echo 0 ;; esac; echo ").append(SEP)
            append("; cat $BASE/state/wechat-auto.conf 2>/dev/null; echo ").append(SEP)
            // 只是一个 readdir，比再跑一次 info 便宜得多；卷列表一变就说明插拔了盘
            append("; sh ").append(ENTRY).append(" volumes 2>/dev/null || echo __unknown__")
        }
        val out = Shell.exec(cmd, 15_000).out
        val parts = out.split(SEP)
        val log = parts.getOrNull(0)?.trimStart('\n') ?: ""
        val prog = parseProgress(parts.getOrNull(1) ?: "")
        val done = parts.getOrNull(2)?.trim() ?: ""
        val locked = (parts.getOrNull(3) ?: "").trim().endsWith("1")
        val parsedWechat = parseWechat(parts.getOrNull(4) ?: "")
        val wechat = parsedWechat.copy(alive = parsedWechat.state == "running" && locked)
        val vols = (parts.getOrNull(5) ?: "").trim()
        return Tick(log, prog?.copy(running = prog.running && locked), done, locked, wechat, vols)
    }

    fun ackDone() {
        Shell.exec("sh $ENTRY ack", 8_000)
    }

    fun clearProgress(): ShellResult =
        Shell.exec("sh $ENTRY clear-progress", 15_000)

    fun cancelTask(): ShellResult =
        Shell.exec("sh $ENTRY cancel-task", 20_000)

    /**
     * Extract one file directly from its snapshot chain into the App cache.
     * The source copy on the phone may already be deleted; preview must still
     * work from the archive that was actually backed up.
     */
    fun exportMedia(snapshotId: String, relativePath: String): MediaExport {
        val result = Shell.exec(
            "timeout -k 5 840 sh $ENTRY media-export ${quote(snapshotId)} ${quote(relativePath)}",
            900_000,
        )
        val path = result.out.lineSequence()
            .lastOrNull { it.startsWith("file=") }
            ?.removePrefix("file=")
            ?.trim()
            ?.takeIf { it.isNotBlank() }
        if (result.ok && path != null) return MediaExport(path = path)
        val message = result.out.lineSequence().map { it.trim() }.lastOrNull { it.isNotBlank() }
            .orEmpty()
            .ifBlank {
                when (result.code) {
                    124, 137, 143 -> "从备份读取超时，请稍后重试"
                    else -> "无法从备份读取这个文件"
                }
            }
        return MediaExport(error = message)
    }

    /**
     * Build ordinary picture/video/audio files on the backup disk. These are
     * companion copies for the system file manager and media players; the tar
     * chain remains untouched and authoritative for restore.
     */
    fun exportAllMedia(snapshotId: String): MediaMirrorExport {
        val result = Shell.exec(
            "timeout -k 5 1800 sh $ENTRY media-export-all ${quote(snapshotId)}",
            1_810_000,
        )
        val lines = result.out.lineSequence().map { it.trim() }.filter { it.isNotEmpty() }.toList()
        val values = lines.mapNotNull { line ->
            if ('=' !in line) null else line.substringBefore('=') to line.substringAfter('=')
        }.toMap()
        val directory = values["dir"].orEmpty()
        if (result.ok && directory.isNotBlank()) {
            return MediaMirrorExport(
                directory = directory,
                files = values["files"]?.toLongOrNull() ?: 0L,
                bytes = values["bytes"]?.toLongOrNull() ?: 0L,
                reused = values["reused"] == "1",
            )
        }
        return MediaMirrorExport(
            error = lines.lastOrNull() ?: when (result.code) {
                124, 137, 143 -> "生成可播放媒体副本超时"
                else -> "无法生成可播放媒体副本"
            },
        )
    }

    fun vaultPlan(): VaultVideoPlan {
        val result = Shell.exec("sh $ENTRY vault-plan", 20_000)
        val values = result.out.lineSequence().mapNotNull { line ->
            val i = line.indexOf('=')
            if (i <= 0) null else line.substring(0, i).trim() to line.substring(i + 1).trim()
        }.toMap()
        if (values.isEmpty()) {
            return VaultVideoPlan(
                status = if (result.code == -9 || result.code == 124) "error" else "unavailable",
                error = if (result.code == -9 || result.code == 124) {
                    "保险箱视频信息核对超时"
                } else {
                    result.out.lineSequence().lastOrNull { it.isNotBlank() }?.trim()
                        ?: "当前设备暂不支持直接读取私密保险箱视频"
                },
            )
        }
        return VaultVideoPlan(
            status = values["status"].orEmpty().ifBlank { "error" },
            items = values["items"]?.toLongOrNull() ?: 0L,
            bytes = values["bytes"]?.toLongOrNull() ?: 0L,
            exportedItems = values["exported_items"]?.toLongOrNull() ?: -1L,
            exportedBytes = values["exported_bytes"]?.toLongOrNull() ?: -1L,
            pendingItems = values["pending_items"]?.toLongOrNull() ?: -1L,
            pendingBytes = values["pending_bytes"]?.toLongOrNull() ?: -1L,
            missingItems = values["missing_items"]?.toLongOrNull() ?: 0L,
            target = values["target"].orEmpty(),
            error = if (result.ok) "" else {
                result.out.lineSequence().lastOrNull { it.isNotBlank() }?.trim().orEmpty()
            },
        )
    }

    fun startVaultExport(expectedVid: String): ShellResult {
        val disk = if (expectedVid.isBlank()) "" else " ${quote("--expect-vid=$expectedVid")}"
        return Shell.exec("sh $BG vault-export$disk", 30_000)
    }

    fun startBackup(full: Boolean, expectedVid: String = ""): ShellResult {
        val check = Shell.exec("sh $ENTRY preflight", 30_000)
        if (!check.ok) return check
        val arg = if (full) " backup --full" else " backup"
        val disk = if (expectedVid.isBlank()) "" else " ${quote("--expect-vid=$expectedVid")}"
        return Shell.exec("sh $BG$arg$disk", 30_000)
    }

    fun startRestore(id: String): ShellResult {
        return Shell.exec("sh $BG restore ${quote(id)} --protect --yes", 30_000)
    }

    fun restorePlan(id: String, appPackage: String? = null): ShellResult {
        val app = appPackage?.let { " --app ${quote(it)}" }.orEmpty()
        return Shell.exec("sh $ENTRY restore-plan ${quote(id)}$app", 30_000)
    }

    fun startRestoreApp(id: String, appPackage: String): ShellResult {
        return Shell.exec("sh $BG restore ${quote(id)} --app ${quote(appPackage)} --protect --yes", 30_000)
    }

    fun restoreSafetyPoints(): List<RestoreSafetyPoint> {
        val out = Shell.exec("sh $ENTRY restore-safety-list", 20_000).out
        return out.lineSequence().mapNotNull { line ->
            val p = line.split('|')
            if (p.size < 6 || p[0].isBlank()) null else RestoreSafetyPoint(
                id = p[0],
                time = p[1],
                target = p[2],
                scope = p[3],
                bytes = p[4].toLongOrNull() ?: 0L,
                status = p[5],
            )
        }.toList()
    }

    fun rollbackSafety(id: String): ShellResult =
        Shell.exec("sh $BG restore-rollback ${quote(id)} --yes", 30_000)

    /**
     * Read or write WeChat application files directly. The worker never opens,
     * taps, pauses or force-stops WeChat.
     */
    fun startWechatAuto(mode: String): ShellResult {
        require(mode == "backup" || mode == "restore")
        val yes = if (mode == "restore") " --yes" else ""
        return Shell.exec("sh $BG wechat-auto ${quote(mode)}$yes", 30_000)
    }

    fun wechatStatus(): WechatRun {
        return parseWechat(Shell.exec("sh $ENTRY wechat-auto status", 10_000).out)
    }

    fun health(id: String = "latest"): ShellResult = Shell.exec("sh $BG health ${quote(id)}", 30_000)

    fun prune(): ShellResult {
        return Shell.exec("sh $BG prune", 30_000)
    }

    fun setConf(key: String, value: String): ShellResult {
        return Shell.exec("sh $ENTRY setconf ${quote(key)} ${quote(value)}", 10_000)
    }

    /** 直接读 config.conf。info 只带常用几项，设置页要看到全部原值。 */
    fun config(): Map<String, String> {
        val raw = Shell.exec("cat $CONF 2>/dev/null", 10_000).out
        val map = HashMap<String, String>()
        raw.lineSequence().forEach { line ->
            val t = line.trim()
            if (t.isEmpty() || t.startsWith("#")) return@forEach
            val i = t.indexOf('=')
            if (i <= 0) return@forEach
            val k = t.substring(0, i).trim()
            var v = t.substring(i + 1).trim()
            if (v.length >= 2 && v.startsWith("\"") && v.endsWith("\"")) {
                v = v.substring(1, v.length - 1)
            }
            map[k] = v
        }
        return map
    }

    /**
     * 监听进程是在开机时读一次配置的，改完开关不会影响已经在跑的那个。
     * 所以给一个显式的「重启监听」。
     */
    fun restartWatcher(skipPresent: Boolean = false): ShellResult {
        return Shell.exec("sh $ENTRY restart-watch${if (skipPresent) " --skip-present" else ""}", 15_000)
    }

    private fun quote(s: String): String = "'" + s.replace("'", "'\\''") + "'"

    fun doctor(): String = Shell.exec("sh $ENTRY doctor", 60_000).out

    private fun parseKv(text: String): Map<String, String> {
        val map = HashMap<String, String>()
        text.lineSequence().forEach { line ->
            val i = line.indexOf('=')
            if (i > 0) {
                val k = line.substring(0, i).trim()
                if (k.isNotEmpty() && k.all { it.isLetterOrDigit() || it == '_' }) {
                    map[k] = line.substring(i + 1).trim()
                }
            }
        }
        return map
    }

    private fun parseProgress(text: String): Progress? {
        if (text.isBlank()) return null
        val kv = parseKv(text)
        if (kv.isEmpty()) return null
        val st = kv["st"] ?: return null
        return Progress(
            running = st == "running",
            phase = kv["ph"].orEmpty(),
            item = kv["item"].orEmpty(),
            doneKb = kv["done"]?.toLongOrNull() ?: 0L,
            totalKb = kv["total"]?.toLongOrNull() ?: 0L,
            speedKb = kv["speed"]?.toLongOrNull() ?: 0L,
            pc = kv["pc"]?.toIntOrNull() ?: 0,
            etaSec = kv["eta"]?.toLongOrNull() ?: 0L,
            scanning = kv["scan"] == "1",
            overall = kv["scope"] == "backup",
            status = st,
            processedKb = kv["processed"]?.toLongOrNull() ?: 0,
            planned = kv["planned"] == "1",
            storageRebuild = kv["storage_rebuild"] == "1",
            selectedKb = kv["selected_kb"]?.toLongOrNull() ?: 0,
            matchedKb = kv["matched_kb"]?.toLongOrNull() ?: 0,
            pendingKb = kv["pending_kb"]?.toLongOrNull() ?: 0,
            diskFreeKb = kv["free_kb"]?.toLongOrNull() ?: 0,
        )
    }

    private fun parseWechat(text: String): WechatRun {
        val kv = parseKv(text)
        return WechatRun(
            state = kv["st"].orEmpty().ifBlank { "idle" },
            mode = kv["mode"].orEmpty(),
            phase = kv["phase"].orEmpty(),
            pc = kv["pc"]?.toIntOrNull()?.coerceIn(0, 100) ?: 0,
            detail = kv["detail"].orEmpty().ifBlank { "尚未在机备备内直接备份或恢复微信数据" },
            title = kv["title"].orEmpty(),
            disk = kv["disk"].orEmpty(),
            record = kv["record"].orEmpty(),
            alive = kv["alive"] == "1",
            updatedText = kv["updated_text"].orEmpty(),
        )
    }
}
