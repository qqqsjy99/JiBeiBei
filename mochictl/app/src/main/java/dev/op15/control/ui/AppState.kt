package dev.op15.control.ui

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import dev.op15.control.data.BackupCapacity
import dev.op15.control.data.CapacityCache
import dev.op15.control.data.BackupCapacityReader
import dev.op15.control.data.BackupCatalog
import dev.op15.control.data.BackupCatalogReader
import dev.op15.control.data.Bundled
import dev.op15.control.data.MediaBackup
import dev.op15.control.data.MediaIndex
import dev.op15.control.data.MediaItem
import dev.op15.control.data.MediaKind
import dev.op15.control.data.MediaProgress
import dev.op15.control.data.MediaScanner
import dev.op15.control.data.DiskRec
import dev.op15.control.data.Module
import dev.op15.control.data.Progress
import dev.op15.control.data.RestoreSafetyPoint
import dev.op15.control.data.Snap
import dev.op15.control.data.SnapDetail
import dev.op15.control.data.SnapDetailReader
import dev.op15.control.data.VaultVideoPlan
import dev.op15.control.data.WechatRun
import dev.op15.control.root.Shell
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

enum class WorkMode { Root, Media }

enum class BootState { Checking, Ready, NoModule, Failed }

/**
 * 两条完全独立的通道：
 *
 * - [WorkMode.Root]：有 root。优先用已装模块，没装就把 APK 自带的脚本解到
 *   /data/adb/op15_backup（不刷模块也能用）。功能最全，能做应用数据和 APK。
 * - [WorkMode.Media]：没有 root，或者有 root 但自己不想给。只用 MediaStore
 *   读相册/视频/录音，再用 SAF 写到用户选的目录（移动硬盘也行）。
 *
 * 两者互斥，靠 [mediaForced] 这个开关切。
 */
class AppState(private val scope: CoroutineScope, private val app: Context) {

    private val prefs = app.getSharedPreferences("op15", Context.MODE_PRIVATE)
    private val index by lazy { MediaIndex(app, prefs.getString("dest_uri", null)) }

    var bootState by mutableStateOf(BootState.Checking)
        private set

    var mode by mutableStateOf(WorkMode.Root)
        private set

    var rootOk by mutableStateOf(false)
        private set

    var moduleInstalled by mutableStateOf(false)
        private set

    /** 免 root 开关：打开就只走媒体通道，不再申请 root */
    var mediaForced by mutableStateOf(prefs.getBoolean("media_forced", false))
        private set

    var bootError by mutableStateOf("")
        private set

    var flash by mutableStateOf<String?>(null)

    /* ------------------------------------------------ root 通道 */

    var info by mutableStateOf<Map<String, String>>(emptyMap())
        private set

    var cfg by mutableStateOf<Map<String, String>>(emptyMap())
        private set

    var snaps by mutableStateOf<List<Snap>>(emptyList())
        private set

    /** 用过的所有硬盘（含没插的）。快照按盘分开记，换盘不会互相覆盖 */
    var disks by mutableStateOf<List<DiskRec>>(emptyList())
        private set

    var progress by mutableStateOf<Progress?>(null)
        private set

    var log by mutableStateOf("")
        private set

    var busy by mutableStateOf(false)
        private set

    var snapDetail by mutableStateOf<SnapDetail?>(null)
        private set

    var snapDetailLoading by mutableStateOf(false)
        private set

    /** 详情读不出来时的原因。盘刚插上 info 还没刷新、或者中途拔盘，都会走到这里 */
    var snapDetailError by mutableStateOf<String?>(null)
        private set

    var exportingMediaOriginals by mutableStateOf(false)
        private set

    var restorePlanId by mutableStateOf("")
        private set

    var restorePlan by mutableStateOf<Map<String, String>>(emptyMap())
        private set
    var restorePlanError by mutableStateOf("")
        private set
    var restorePlanDisk by mutableStateOf("")
        private set
    private var restorePlanGeneration = 0
    var restoreSafetyPoints by mutableStateOf<List<RestoreSafetyPoint>>(emptyList())
        private set
    var restoreSafetyLoading by mutableStateOf(false)
        private set
    var restoreSafetyError by mutableStateOf("")
        private set
    var cancelingTask by mutableStateOf(false)
        private set

    var doctorResult by mutableStateOf("")
        private set

    var catalog by mutableStateOf(BackupCatalog())
        private set
    var catalogLoading by mutableStateOf(false)
        private set
    var catalogError by mutableStateOf("")
        private set
    var selectionSaving by mutableStateOf(false)
        private set
    var wechatRun by mutableStateOf(WechatRun())
        private set
    var wechatStarting by mutableStateOf(false)
        private set
    private var catalogJob: Job? = null
    private var catalogGeneration = 0

    var capacity by mutableStateOf<BackupCapacity?>(null)
        private set
    var capacityLoading by mutableStateOf(false)
        private set
    var capacityError by mutableStateOf("")
        private set
    var capacityCached by mutableStateOf(false)
        private set
    var vaultPlan by mutableStateOf(VaultVideoPlan())
        private set
    var vaultPlanLoading by mutableStateOf(false)
        private set
    /** Last successful comparison for the most recently used disk, kept for the offline home page. */
    var historicalCapacity by mutableStateOf<BackupCapacity?>(null)
        private set
    private val capacityCache = CapacityCache(java.io.File(app.filesDir, "capacity-history"))
    private fun capacityScope(): String = CapacityCache.scope(cfg,
        catalog.apps.map { "${it.pkg}:${it.dataSelected}:${it.apkSelected}:${it.canExportApk}" },
        catalog.dirs.map { "${it.key}:${it.selected}" },
        catalog.external.map { "${it.path}:${it.policy}" })
    private var capacityJob: Job? = null
    private var capacityRequestKey = ""
    private var capacityGeneration = 0
    private val capacityMutex = Mutex()
    private var taskCapacityCaptured = false
    private var vaultPlanJob: Job? = null
    private var vaultPlanGeneration = 0

    private fun invalidateCapacity(keepHistory: Boolean = false) {
        capacityGeneration++
        capacityJob?.cancel()
        capacityRequestKey = ""
        if (!keepHistory) capacity = null
        capacityCached = capacity != null
        capacityLoading = false
        capacityError = ""
    }

    fun refreshCapacity(force: Boolean = false) {
        val vid = info["diskv"].orEmpty()
        if (info["disk"].isNullOrBlank() || catalog.vid != vid) {
            invalidateCapacity(); return
        }
        if (catalogLoading || catalogError.isNotBlank() || selectionSaving) return
        val scopeKey = capacityScope()
        val key = CapacityCache.key(vid, catalog.snapshot, scopeKey)
        // A catalog refresh or task completion must not restart the same walk.
        if (!force && capacityLoading && capacityRequestKey == key) return
        val exact = capacityCache.read(key, vid, catalog.snapshot)
        val history = exact ?: capacityCache.readHistory(vid, scopeKey)
        invalidateCapacity()
        capacity = history
        capacityCached = history != null
        if (busy) return
        // Recently completed comparisons are already useful; a deliberate refresh can bypass this.
        if (!force && exact != null && System.currentTimeMillis() / 1000 - exact.checkedAt in 0..60) {
            capacityCached = false
            return
        }
        val generation = capacityGeneration
        capacityRequestKey = key
        capacityLoading = true
        capacityJob = scope.launch {
            try {
                val value = kotlinx.coroutines.withTimeout(58_000) {
                    kotlinx.coroutines.delay(800)
                    capacityMutex.withLock {
                        kotlinx.coroutines.runInterruptible(Dispatchers.IO) { BackupCapacityReader.read() }
                    }
                }
                if (generation == capacityGeneration && !busy && value.vid == vid && value.snapshot == catalog.snapshot) {
                    capacity = value
                    capacityCached = false
                    historicalCapacity = value
                    capacityCache.write(key, value)
                    capacityCache.writeHistory(scopeKey, value)
                }
            } catch (e: kotlinx.coroutines.TimeoutCancellationException) {
                if (generation == capacityGeneration && !busy) capacityError = "容量核对超时，请重新核对；上次统计保留"
                android.util.Log.w("Op15Capacity", "comparison exceeded App deadline", e)
            } catch (e: kotlinx.coroutines.CancellationException) { throw e
            } catch (e: Exception) {
                if (generation == capacityGeneration && !busy) capacityError = e.message ?: "核对失败，请重试"
                android.util.Log.w("Op15Capacity", "comparison failed: ${e.message}", e)
            } finally { if (generation == capacityGeneration) capacityLoading = false }
        }
    }

    fun refreshCatalog() {
        // Keep visible history during catalog IO. Identity is checked before reusing it.
        if (capacity?.vid != info["diskv"]) invalidateCapacity()
        catalogJob?.cancel()
        val generation = ++catalogGeneration
        catalogJob = scope.launch {
            catalogLoading = true
            catalogError = ""
            try {
                val value = withContext(Dispatchers.IO) { BackupCatalogReader.read(app) }
                if (generation == catalogGeneration) catalog = value
            } catch (e: kotlinx.coroutines.CancellationException) { throw e
            } catch (e: Exception) {
                if (generation == catalogGeneration) {
                    catalogError = (e.message ?: "读取备份范围失败")
                        .replace('\n', ' ')
                        .replace('\r', ' ')
                        .replace('\t', ' ')
                        .take(180)
                }
            } finally { if (generation == catalogGeneration) catalogLoading = false }
            if (generation == catalogGeneration && catalogError.isBlank()) refreshCapacity()
        }
    }

    fun refreshVaultPlan() {
        vaultPlanJob?.cancel()
        val generation = ++vaultPlanGeneration
        if (mode != WorkMode.Root || bootState != BootState.Ready) {
            vaultPlanLoading = false
            return
        }
        vaultPlanJob = scope.launch {
            vaultPlanLoading = true
            try {
                val value = withContext(Dispatchers.IO) { Module.vaultPlan() }
                if (generation == vaultPlanGeneration) vaultPlan = value
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                if (generation == vaultPlanGeneration) {
                    vaultPlan = VaultVideoPlan(
                        status = "error",
                        error = e.message?.replace('\n', ' ')
                            ?.replace('\r', ' ')
                            ?.take(180)
                            ?: "读取私密保险箱视频失败",
                    )
                }
            } finally {
                // A cancelled request can finish after its replacement starts.
                // Only the newest request may clear the visible loading state.
                if (generation == vaultPlanGeneration) vaultPlanLoading = false
            }
        }
    }

    fun selectBackup(kind: String, key: String, selected: Boolean) = scope.launch {
        if (busy || selectionSaving) return@launch
        selectionSaving = true
        invalidateCapacity()
        try {
            val r = withContext(Dispatchers.IO) {
                Shell.exec("sh ${Module.ENTRY} select ${shellQuote(kind)} ${shellQuote(key)} ${if (selected) 1 else 0}", 15_000)
            }
            if (r.ok) {
                // Immediate visible result. Refresh the disk evidence independently.
                catalog = catalog.copy(
                    apps = catalog.apps.map { a -> when {
                        kind == "data" && (key == "*" || key == a.pkg) -> a.copy(dataSelected = selected)
                        kind == "apk" && (key == "*" || key == a.pkg) -> a.copy(apkSelected = selected)
                        else -> a
                    } },
                    dirs = catalog.dirs.map { if (kind == "dir" && (key == "*" || key == it.key)) it.copy(selected = selected) else it },
                )
                flash = "已保存备份范围，硬盘已有备份保留"
            } else flash = r.out.trim().ifBlank { "保存失败（${r.code}）" }
        } finally { selectionSaving = false; refreshCapacity() }
    }

    private fun shellQuote(s: String) = "'" + s.replace("'", "'\\''") + "'"
    fun restoreLegacyExclusion(kind: String, key: String, expectedVid: String) = scope.launch {
        if (busy || selectionSaving || expectedVid.isBlank()) return@launch
        selectionSaving = true
        try {
            val r = withContext(Dispatchers.IO) {
                Shell.exec("sh ${Module.ENTRY} unrmitem ${shellQuote(kind)} ${shellQuote(key)} ${shellQuote("--expect-vid=$expectedVid")}", 20_000)
            }
            if (r.ok) capacityCache.clear()
            flash = if (r.ok) "已取消历史排除，后续按备份页的选择保存" else r.out.trim().ifBlank { "修改失败（${r.code}）" }
        } finally { selectionSaving = false }
        refreshCatalog()
    }
    fun startWechatBackup() = startWechatAutomation("backup")

    fun startWechatRestore() = startWechatAutomation("restore")

    private fun startWechatAutomation(mode: String) = scope.launch {
        if (busy || wechatStarting || wechatRun.running) return@launch
        if (info["disk"].isNullOrBlank()) {
            flash = "当前硬盘未挂载，未启动微信数据${if (mode == "restore") "恢复" else "备份"}"
            return@launch
        }
        wechatStarting = true
        try {
            val r = withContext(Dispatchers.IO) { Module.startWechatAuto(mode) }
            flash = if (r.ok) {
                if (mode == "restore") "微信数据恢复已开始，机备备将直接写回快照文件"
                else "微信数据备份已开始，机备备将直接读取全部微信文件数据"
            } else {
                r.out.lineSequence().lastOrNull { it.isNotBlank() }.orEmpty()
                    .ifBlank { "无法启动微信自动任务（${r.code}）" }
            }
            if (r.ok) {
                busy = true
                tickCount = 2
            }
        } finally { wechatStarting = false }
    }

    private var tickCount = 0

    /** 上一次看到的卷列表，用来发现插拔盘 */
    private var lastVols = ""
    private var connectionGeneration = 0
    private var refreshJob: Job? = null
    private var connectionInfoJob: Job? = null
    var externalSizeLoading by mutableStateOf(false)
        private set

    fun measureExternalSize() = scope.launch {
        if (externalSizeLoading || catalog.vid.isBlank()) return@launch
        externalSizeLoading = true
        val vid = catalog.vid
        try {
            val r = withContext(Dispatchers.IO) { Shell.exec("sh ${Module.ENTRY} external-size ${shellQuote(vid)}", 120_000) }
            if (!r.ok) { flash = "容量读取失败，请重试"; return@launch }
            if (catalog.vid == vid) {
                val sizes = r.out.lineSequence().map { it.split('\t') }.filter { it.size >= 5 && it[0] == "external" }
                    .associate { it[2] to (it[4].toLongOrNull() ?: -1L) }
                catalog = catalog.copy(external = catalog.external.map { it.copy(allocatedKb = sizes[it.path] ?: it.allocatedKb) })
            }
        } finally { externalSizeLoading = false }
    }

    private fun enrichConnection(generation: Int) {
        connectionInfoJob?.cancel()
        connectionInfoJob = scope.launch {
            val value = withContext(Dispatchers.IO) { Module.info() }
            if (generation == connectionGeneration && value["disk"] == info["disk"]) info = value
            val records = withContext(Dispatchers.IO) { Module.snapshots() }
            if (generation == connectionGeneration) snaps = records
        }
    }

    /* ------------------------------------------------ 媒体通道 */

    var mediaItems by mutableStateOf<List<MediaItem>>(emptyList())
        private set

    /**
     * Media mode used to copy every readable category without asking. Keep all
     * categories selected by default, but let the user turn individual media
     * types off before starting a backup.
     */
    var mediaKinds by mutableStateOf(
        prefs.getStringSet("media_kinds", MediaKind.values().map { it.name }.toSet())
            .orEmpty()
            .mapNotNull { runCatching { MediaKind.valueOf(it) }.getOrNull() }
            .toSet(),
    )
        private set

    var mediaScanning by mutableStateOf(false)
        private set

    var mediaScanError by mutableStateOf("")
        private set

    var destUri by mutableStateOf(prefs.getString("dest_uri", null))
        private set

    var mediaProg by mutableStateOf<MediaProgress?>(null)
        private set

    var mediaLast by mutableStateOf(prefs.getString("media_last", "").orEmpty())
        private set

    /** 备份位置显示名（SAF 只给 URI，名字要自己问出来存下） */
    var destName by mutableStateOf(prefs.getString("dest_name", "").orEmpty())
        private set

    /** 已备份文件数。必须做成 state：index.count 不是 Compose 状态，
     *  直接读它不会触发重组，界面上会一直显示 0。 */
    var backedCount by mutableIntStateOf(0)
        private set

    private var mediaJob: Job? = null

    val selectedMediaItems: List<MediaItem>
        get() = mediaItems.filter { it.kind in mediaKinds }

    val selectedMediaBytes: Long get() = selectedMediaItems.sumOf { it.size }

    val pendingMediaItems: List<MediaItem>
        get() = selectedMediaItems.filter { !index.contains(it) }

    val pendingMediaBytes: Long get() = pendingMediaItems.sumOf { it.size }

    fun setMediaKind(kind: MediaKind, selected: Boolean) {
        if (mediaJob?.isCompleted == false) {
            flash = "请先停止当前媒体备份"
            return
        }
        mediaKinds = if (selected) mediaKinds + kind else mediaKinds - kind
        prefs.edit().putStringSet("media_kinds", mediaKinds.map { it.name }.toSet()).commit()
    }

    /* ------------------------------------------------ 启动 */

    fun boot() = scope.launch {
        bootState = BootState.Checking
        bootError = ""

        if (mediaForced) {
            mode = WorkMode.Media
            refreshBackedCount()
            bootState = BootState.Ready
            return@launch
        }

        val ok = withContext(Dispatchers.IO) { Shell.checkRoot() }
        rootOk = ok
        if (!ok) {
            // 没 root 不是错误：自动落到媒体通道，功能少一点但能用
            mode = WorkMode.Media
            refreshBackedCount()
            bootState = BootState.Ready
            return@launch
        }

        moduleInstalled = withContext(Dispatchers.IO) { Bundled.moduleInstalled() }
        // 必须无条件走 ensure：它内部比对 assets 里的 VERSION，一致就秒返回。
        // 原来是 `Module.installed() || Bundled.ensure(...)`——入口脚本只要存在就短路，
        // 于是脚本永远停在第一次部署的那一版。表现就是：脚本修了 -8% 的溢出、
        // 加了 covered 字段，APP 却还在跑旧脚本，怎么装新 APK 都不生效。
        val ready = withContext(Dispatchers.IO) { Bundled.ensure(app) }
        if (!ready) {
            bootState = BootState.NoModule
            bootError = Bundled.lastError.ifBlank { Shell.lastError }.ifBlank { "脚本部署失败，请查看部署日志" }
            return@launch
        }
        mode = WorkMode.Root
        bootState = BootState.Ready
        withContext(Dispatchers.IO) { Module.ackDone() }
        refreshAll()
    }

    fun useMediaMode(v: Boolean) {
        if (busy || selectionSaving) {
            flash = if (busy) "任务运行中，暂不能切换工作模式" else "正在保存设置，请稍候"
            return
        }
        mediaForced = v
        // 用 commit 而不是 apply：apply 是异步落盘，紧接着被 force-stop 的话
        // 这次写入可能直接丢掉，重启后又回到旧模式，非常难查。
        prefs.edit().putBoolean("media_forced", v).commit()
        boot()
    }

    /* ------------------------------------------------ root 轮询 */

    suspend fun poll() {
        if (mode != WorkMode.Root || bootState != BootState.Ready) return
        val t = withContext(Dispatchers.IO) { Module.tick() }
        log = t.log
        progress = t.progress
        wechatRun = t.wechat
        val wasBusy = busy
        busy = t.locked || t.progress?.running == true
        if (busy && !wasBusy) {
            invalidateCapacity(keepHistory = capacity?.vid == info["diskv"])
            taskCapacityCaptured = false
        }
        // Save the task's starting estimate as history as soon as it becomes available.
        // It is never published as a current comparison against a newly committed snapshot.
        val taskPlan = t.progress?.takeIf { busy && it.overall && it.planned }
        if (!taskCapacityCaptured && taskPlan != null && catalog.vid.isNotBlank() && catalog.vid == info["diskv"] && !catalogLoading) {
            val value = BackupCapacity(catalog.vid, catalog.snapshot, System.currentTimeMillis() / 1000,
                taskPlan.selectedKb, taskPlan.matchedKb, taskPlan.pendingKb, 0, 0, 0, taskPlan.storageRebuild)
            capacityCache.writeHistory(capacityScope(), value)
            historicalCapacity = value
            taskCapacityCaptured = true
        }
        // Completion refreshes the catalog first, then compares against the new snapshot.
        if (wasBusy && !busy && t.done.isEmpty()) refreshCatalog()

        if (t.done.isNotEmpty()) {
            // 看见退出码就报，并立刻消费掉。
            // 之前有个 seenDone 判断，动作一触发就置 false，导致每次任务结束的第一帧
            // 都走 else 分支被吞掉，用户永远看不到「完成」。
            flash = when {
                t.progress?.item == "backup:warning" && t.done == "6" ->
                    t.progress.phase.ifBlank { "备份已提交，但部分后续内容未完成" }
                t.progress?.item?.startsWith("vault:") == true && t.done == "0" ->
                    "所选内容已全部备份，保险箱视频已导出为可播放原件"
                t.progress?.item?.startsWith("vault:") == true && t.done == "6" ->
                    "普通备份已提交，保险箱视频仍有部分文件待重试"
                t.progress?.item?.startsWith("vault:") == true && t.done == "130" ->
                    "保险箱视频导出已取消，已完成文件保留"
                t.wechat.mode == "backup" && t.wechat.state == "done" -> "微信数据备份已完成"
                t.wechat.mode == "restore" && t.wechat.state == "done" -> "微信数据恢复已完成"
                t.wechat.state == "error" -> t.wechat.detail
                t.done == "0" -> "任务完成"
                t.done == "3" -> "另一任务正在运行"
                t.done == "4" -> "请先解锁手机后重试"
                t.done == "5" -> "电量不足，本次备份已跳过"
                t.done == "6" -> "快照记录有应用数据遗漏，请查看详情和日志"
                t.done == "7" -> "归档可读，但应用数据完整性未验证，详情见日志"
                t.done == "8" -> "无法取得系统挂载视图，请检查 root 管理器的挂载权限"
                t.done == "9" -> "发现微信自带备份，请在备份页确认微信备份方式"
                t.done == "130" -> "备份已取消，已提交的快照保留"
                else -> "任务结束（退出码 ${t.done}）"
            }
            withContext(Dispatchers.IO) { Module.ackDone() }
            refreshAll()
            if (!info["disk"].isNullOrBlank()) loadRestoreSafetyPoints()
        }

        // This signature is read by the engine in init's mount namespace.
        // It includes mount IDs, so a quick unplug/replug of the same VID counts.
        if (t.vols != "__unknown__" && t.vols != lastVols) {
            lastVols = t.vols
            val generation = ++connectionGeneration
            refreshJob?.cancel()
            restoreSafetyPoints = emptyList()
            restoreSafetyError = ""
            val value = withContext(Dispatchers.IO) { Module.connection() }
            if (generation != connectionGeneration) return
            if ("disk" !in value) { lastVols = "__retry__"; return }
            if ("disk" in value) info = info.filterKeys { it !in setOf("diskfree", "lastsnap", "lastcovered", "lastscanwarn", "snapcount", "snapsize") } + value
            snaps = emptyList()
            clearSnapDetail()
            catalog = BackupCatalog()
            refreshCatalog()
            refreshVaultPlan()
            enrichConnection(generation)
            return
        }

        tickCount++
        // A failed or delayed signature is retried by the next tick. Heavy
        // snapshot/selection work never blocks subsequent connection polls.
        if (!busy && tickCount % 5 == 0) enrichConnection(connectionGeneration)
    }

    fun refreshAll() {
        refreshJob?.cancel()
        val generation = ++connectionGeneration
        refreshJob = scope.launch {
            if (mode != WorkMode.Root) return@launch
            val connection = withContext(Dispatchers.IO) { Module.connection() }
            if (generation != connectionGeneration) return@launch
            if ("disk" in connection) info = info.filterKeys { it !in setOf("diskfree", "lastsnap", "lastcovered", "lastscanwarn", "snapcount", "snapsize") } + connection
            // Show connection now; configuration, records and catalog follow.
            val c = withContext(Dispatchers.IO) { Module.config() }
            if (generation != connectionGeneration) return@launch
            cfg = c
            val wechat = withContext(Dispatchers.IO) { Module.wechatStatus() }
            if (generation != connectionGeneration) return@launch
            wechatRun = wechat
            val d = withContext(Dispatchers.IO) { Module.disks() }
            if (generation != connectionGeneration) return@launch
            disks = d
            historicalCapacity = d.firstOrNull()?.vid?.let { capacityCache.readLatest(it) }
            refreshCatalog()
            refreshVaultPlan()
            enrichConnection(generation)
        }
    }

    fun clearTaskState() = scope.launch {
        if (busy) return@launch
        val r = withContext(Dispatchers.IO) { Module.clearProgress() }
        if (r.ok) {
            progress = null
            log = ""
            wechatRun = WechatRun()
            flash = r.out.lineSequence().lastOrNull { it.isNotBlank() }
                ?: "上次任务提示已清除"
        } else {
            flash = r.out.lineSequence().lastOrNull { it.isNotBlank() }
                ?: "清除任务提示失败（${r.code}）"
        }
    }

    fun cancelTask() = scope.launch {
        if (!busy || cancelingTask) return@launch
        cancelingTask = true
        try {
            val r = withContext(Dispatchers.IO) { Module.cancelTask() }
            flash = r.out.lineSequence().lastOrNull { it.isNotBlank() }
                ?: if (r.ok) "任务已取消" else "取消任务失败（${r.code}）"
        } finally {
            cancelingTask = false
        }
    }

    fun backup(full: Boolean) = scope.launch {
        if (busy || selectionSaving || info["disk"].isNullOrBlank()) {
            flash = if (busy || selectionSaving) "当前有任务正在运行" else "当前硬盘未连接"
            return@launch
        }
        flash = null
        busy = true
        val r = withContext(Dispatchers.IO) { Module.startBackup(full, catalog.vid) }
        if (!r.ok) {
            busy = false
            flash = r.out.trim().ifBlank { "启动备份失败（${r.code}）" }
            return@launch
        }
        tickCount = 2
        busy = true
    }

    private var detailJob: Job? = null
    private var changesJob: Job? = null
    private var detailGeneration = 0
    private var changesGeneration = 0
    var changesLoading by mutableStateOf(false)
        private set
    var changesError by mutableStateOf("")
        private set

    fun loadSnapChanges() {
        val detail = snapDetail ?: return
        if (detail.changesAvailable || changesLoading) return
        val generation = ++changesGeneration
        changesJob = scope.launch {
            changesLoading = true
            changesError = ""
            try {
                val full = withContext(Dispatchers.IO) {
                    SnapDetailReader.read(detail.dir.substringBeforeLast('/'), detail.id,
                        "${info["diskv"].orEmpty()}-${detail.id}", includeChanges = true)
                }
                if (generation == changesGeneration && snapDetail?.dir == detail.dir) {
                    snapDetail = full
                }
            } catch (e: kotlinx.coroutines.CancellationException) { throw e
            } catch (e: Exception) {
                if (generation == changesGeneration) changesError = e.message ?: "读取变化失败"
            } finally {
                if (generation == changesGeneration) changesLoading = false
            }
        }
    }

    fun exportMediaOriginals(id: String) = scope.launch {
        if (exportingMediaOriginals || busy) {
            if (busy) flash = "当前有任务正在运行，结束后再生成可播放媒体"
            return@launch
        }
        exportingMediaOriginals = true
        flash = "正在生成可播放媒体文件…"
        try {
            val result = withContext(Dispatchers.IO) { Module.exportAllMedia(id) }
            flash = if (result.ok) {
                val opened = openExternalDirectory(result.directory)
                if (opened) {
                    "已生成 ${result.files} 个可播放文件，已打开系统文件管理器"
                } else {
                    "已生成 ${result.files} 个可播放文件：${result.directory}"
                }
            } else {
                result.error
            }
        } finally {
            exportingMediaOriginals = false
        }
    }

    fun backupVaultVideos() = scope.launch {
        if (busy || vaultPlanLoading) {
            flash = if (busy) "当前有任务正在运行" else "正在核对保险箱视频，请稍候"
            return@launch
        }
        if (cfg["BACKUP_VAULT_VIDEO_ORIGINALS"] == "0") {
            flash = "请先勾选“私密保险箱视频原件”"
            return@launch
        }
        if (info["disk"].isNullOrBlank() || catalog.vid.isBlank()) {
            flash = "当前硬盘未连接，未开始导出保险箱视频"
            return@launch
        }
        flash = null
        busy = true
        val result = withContext(Dispatchers.IO) { Module.startVaultExport(catalog.vid) }
        if (!result.ok) {
            busy = false
            flash = result.out.lineSequence().lastOrNull { it.isNotBlank() }?.trim()
                ?: "无法启动保险箱视频导出（${result.code}）"
            return@launch
        }
        tickCount = 2
    }

    fun openVaultVideos() {
        if (vaultPlan.target.isBlank()) {
            flash = "尚未在硬盘上生成保险箱视频原件"
            return
        }
        val opened = openExternalDirectory(vaultPlan.target)
        flash = if (opened) null else "无法打开系统文件管理器；目录：${vaultPlan.target}"
    }

    private fun openExternalDirectory(directory: String): Boolean {
        val match = Regex("""^/mnt/media_rw/([^/]+)/(.+)$""").matchEntire(directory) ?: return false
        val volume = match.groupValues[1]
        val relative = match.groupValues[2]
        val uri = DocumentsContract.buildDocumentUri(
            "com.android.externalstorage.documents",
            "$volume:$relative",
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, DocumentsContract.Document.MIME_TYPE_DIR)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return runCatching {
            app.startActivity(intent)
            true
        }.getOrDefault(false)
    }

    /**
     * 读一个快照的清单统计。manifest 可能上百万行，awk 要一两秒，界面上要有 loading。
     *
     * 必须能取消上一个请求：连着点两个快照时，两个 awk 并行跑，先点的那个如果后跑完，
     * 会把后点的内容覆盖掉 —— 面板标题和内容对不上，而且很难复现。
     */
    fun loadSnapDetail(id: String) {
        detailJob?.cancel()
        changesJob?.cancel()
        val generation = ++detailGeneration
        ++changesGeneration
        changesLoading = false
        changesError = ""
        val disk = info["disk"].orEmpty()
        val name = (info["snapname"] ?: "").ifBlank { "OP15Backup" }
        snapDetail = SnapDetailReader.peek("$disk/$name/snapshots", id, "${info["diskv"].orEmpty()}-$id")
        snapDetailError = null
        snapDetailLoading = snapDetail == null
        detailJob = scope.launch {
            val read = runCatching { if (disk.isBlank()) null else withContext(Dispatchers.IO) {
                // 缓存按「盘 + 快照」区分：换盘后快照 ID 可能重名，不能只按 ID 存
                SnapDetailReader.read(
                    "$disk/$name/snapshots", id,
                    "${info["diskv"].orEmpty()}-$id",
                    includeChanges = false,
                )
            } }
            read.exceptionOrNull()?.let { if (it is kotlinx.coroutines.CancellationException) throw it }
            if (generation != detailGeneration) return@launch
            snapDetail = read.getOrNull()
            snapDetailError = if (snapDetail == null) read.exceptionOrNull()?.message ?: "读不到这个快照：硬盘可能已断开，或还在识别中" else null
            snapDetailLoading = false
        }
    }

    fun clearSnapDetail() {
        changesJob?.cancel()
        ++changesGeneration
        changesLoading = false
        detailJob?.cancel()
        ++detailGeneration
        detailJob = null
        snapDetail = null
        snapDetailError = null
        snapDetailLoading = false
    }

    fun deleteSnap(id: String) = scope.launch {
        if (busy || info["disk"].isNullOrBlank()) {
            flash = if (busy) "当前有任务正在运行，暂不能删除快照" else "硬盘未连接，未删除快照"
            return@launch
        }
        val (ok, msg) = withContext(Dispatchers.IO) { Module.deleteSnap(id) }
        flash = if (ok) "已删除 $id" else msg.ifBlank { "删除失败" }
        clearSnapDetail()
        refreshAll()
    }

    fun loadRestorePlan(id: String, appPackage: String? = null) = scope.launch {
        val generation = ++restorePlanGeneration
        val vid = info["diskv"].orEmpty()
        restorePlanId = id + (appPackage?.let { ":$it" } ?: "")
        restorePlanDisk = vid
        restorePlanError = ""
        restorePlan = emptyMap()
        val result = withContext(Dispatchers.IO) { Module.restorePlan(id, appPackage) }
        if (generation != restorePlanGeneration) return@launch
        if (info["diskv"] != vid || info["disk"].isNullOrBlank()) {
            restorePlanError = "硬盘已变化，请重新选择还原内容"
            return@launch
        }
        if (!result.ok) {
            restorePlanError = result.out.trim().ifBlank { "读取还原计划失败（${result.code}）" }
            return@launch
        }
        restorePlan = result.out.lineSequence().mapNotNull { line ->
            val i = line.indexOf('=')
            if (i <= 0) null else line.substring(0, i) to line.substring(i + 1)
        }.toMap()
    }

    fun loadRestoreSafetyPoints() = scope.launch {
        if (restoreSafetyLoading) return@launch
        val vid = info["diskv"].orEmpty()
        if (info["disk"].isNullOrBlank() || vid.isBlank()) {
            restoreSafetyPoints = emptyList()
            restoreSafetyError = ""
            return@launch
        }
        restoreSafetyLoading = true
        restoreSafetyError = ""
        try {
            val points = withContext(Dispatchers.IO) { Module.restoreSafetyPoints() }
            if (info["diskv"] == vid && !info["disk"].isNullOrBlank()) {
                restoreSafetyPoints = points
            } else {
                restoreSafetyPoints = emptyList()
            }
        } catch (e: Exception) {
            if (info["diskv"] == vid) {
                restoreSafetyPoints = emptyList()
                restoreSafetyError = e.message ?: "读取恢复前保护点失败"
            }
        } finally {
            restoreSafetyLoading = false
        }
    }

    fun rollbackSafety(id: String) = scope.launch {
        if (busy || info["disk"].isNullOrBlank()) {
            flash = if (busy) "任务运行中，暂不能回滚" else "硬盘未连接，未开始回滚"
            return@launch
        }
        flash = null
        busy = true
        val r = withContext(Dispatchers.IO) { Module.rollbackSafety(id) }
        if (!r.ok) {
            busy = false
            flash = r.out.lineSequence().lastOrNull { it.isNotBlank() }
                ?: "回滚启动失败（${r.code}）"
            return@launch
        }
        tickCount = 2
        busy = true
        loadRestoreSafetyPoints()
    }

    fun restore(id: String, strict: Boolean = false) = scope.launch {
        if (busy || info["disk"].isNullOrBlank()) {
            flash = if (busy) "任务运行中，暂不能还原" else "硬盘未连接，未开始还原"
            return@launch
        }
        flash = null
        busy = true
        val r = withContext(Dispatchers.IO) {
            if (strict) Shell.exec("sh ${Module.BG} restore '${id.replace("'", "'\\''")}' --apply-deletes --apply-removed --yes", 30_000)
            else Module.startRestore(id)
        }
        if (!r.ok) {
            busy = false
            flash = r.out.trim().ifBlank { "启动还原失败（${r.code}）" }
            return@launch
        }
        tickCount = 2
        busy = true
    }

    fun restoreApp(id: String, appPackage: String) = scope.launch {
        if (busy || info["disk"].isNullOrBlank()) {
            flash = if (busy) "任务运行中，暂不能还原" else "硬盘未连接，未开始还原"
            return@launch
        }
        flash = null
        busy = true
        val r = withContext(Dispatchers.IO) { Module.startRestoreApp(id, appPackage) }
        if (!r.ok) {
            busy = false
            flash = r.out.trim().ifBlank { "启动应用还原失败（${r.code}）" }
            return@launch
        }
        tickCount = 2
        busy = true
    }

    fun runDoctor() = scope.launch {
        doctorResult = withContext(Dispatchers.IO) { Module.doctor() }
    }

    fun verifySnapshots() = scope.launch {
        if (busy || info["disk"].isNullOrBlank()) {
            flash = if (busy) "任务运行中，暂不能检查快照" else "硬盘未连接，未开始检查"
            return@launch
        }
        flash = null
        busy = true
        val r = withContext(Dispatchers.IO) { Module.health("latest") }
        if (!r.ok) {
            busy = false
            flash = r.out.trim().ifBlank { "快照检查启动失败（${r.code}）" }
            return@launch
        }
        flash = "归档检查已在后台开始，大备份可能需要较长时间"
        tickCount = 2
    }

    fun prune() = scope.launch {
        if (busy || info["disk"].isNullOrBlank()) {
            flash = if (busy) "任务运行中，暂不能清理旧快照" else "硬盘未连接，未执行清理"
            return@launch
        }
        flash = null
        busy = true
        val r = withContext(Dispatchers.IO) { Module.prune() }
        if (!r.ok) {
            busy = false
            flash = r.out.trim().ifBlank { "清理失败（${r.code}）" }
            return@launch
        }
        tickCount = 2
        busy = true
    }

    fun setConf(key: String, value: String) = scope.launch {
        if (busy || selectionSaving) {
            flash = if (busy) "任务运行中，暂不能修改备份设置" else "正在保存，请稍候"
            return@launch
        }
        selectionSaving = true
        invalidateCapacity()
        try {
            val r = withContext(Dispatchers.IO) { Module.setConf(key, value) }
            if (!r.ok) {
                flash = r.out.trim().ifBlank { "设置保存失败（${r.code}）" }
                return@launch
            }
            if (key == "AUTO_BACKUP") {
                withContext(Dispatchers.IO) { Module.restartWatcher() }
            }
            flash = if (key == "AUTO_BACKUP") {
                if (value == "1") "已开启自动备份" else "已关闭自动备份"
            } else "已保存"
            cfg = withContext(Dispatchers.IO) { Module.config() }
            info = withContext(Dispatchers.IO) { Module.info() }
            if (key == "BACKUP_VAULT_VIDEO_ORIGINALS") refreshVaultPlan()
        } finally { selectionSaving = false; refreshCapacity() }
    }

    fun restartWatcher() = scope.launch {
        val r = withContext(Dispatchers.IO) { Module.restartWatcher(skipPresent = true) }
        flash = if (r.ok) "监听进程已重启" else r.out.trim().ifBlank { "监听重启失败" }
    }

    /* ------------------------------------------------ 媒体通道 */

    fun scanMedia() = scope.launch {
        if (mediaScanning) return@launch
        mediaScanning = true
        mediaScanError = ""
        try {
            val result = withContext(Dispatchers.IO) { MediaScanner.scan(app) }
            mediaItems = result.items
            mediaScanError = result.errors.joinToString("\n")
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            mediaScanError = e.message?.replace('\n', ' ')
                ?.takeIf { it.isNotBlank() }
                ?: "读取系统媒体库失败，请重试"
        } finally {
            mediaScanning = false
        }
    }

    fun setDest(uri: Uri) {
        if (mediaJob?.isCompleted == false) {
            flash = "请先停止备份再更换位置"
            return
        }
        runCatching {
            app.contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        }
        destUri = uri.toString()
        index.selectDestination(uri.toString())
        refreshBackedCount()
        destName = runCatching {
            androidx.documentfile.provider.DocumentFile.fromTreeUri(app, uri)?.name
        }.getOrNull().orEmpty()
        prefs.edit().putString("dest_uri", uri.toString())
            .putString("dest_name", destName).commit()
        flash = "备份位置已设置"
    }

    fun startMedia() {
        val dest = destUri
        if (dest == null) {
            flash = "请先选择备份位置"
            return
        }
        val selected = selectedMediaItems
        if (selected.isEmpty()) {
            flash = if (mediaKinds.isEmpty()) "请至少勾选一类媒体" else "暂无可备份内容"
            return
        }
        if (mediaJob?.isCompleted == false) return

        mediaJob = scope.launch {
            try {
            val todo = withContext(Dispatchers.Default) { selected.filter { !index.contains(it) } }
            if (todo.isEmpty()) {
                flash = "无新增内容"
                return@launch
            }
            val total = todo.sumOf { it.size }
            var prevDone = 0L
            var prevAt = System.currentTimeMillis()
            var speed = 0L
            mediaProg = MediaProgress(true, 0L, total, 0, 0, "")

            val res = withContext(Dispatchers.IO) {
                MediaBackup.run(app, Uri.parse(dest), todo, index) { done, ok, bad, cur ->
                    val now = System.currentTimeMillis()
                    val dt = now - prevAt
                    if (dt > 600) {
                        val inst = (done - prevDone) * 1000 / dt
                        // 平滑一下：exFAT 上的写入速度本来就在跳，直接显示瞬时值像心电图
                        speed = if (speed == 0L) inst else (speed * 3 + inst) / 4
                        prevDone = done
                        prevAt = now
                    }
                    mediaProg = MediaProgress(true, done, total, ok, bad, cur, speed)
                    backedCount = index.count
                }
            }

            mediaProg = null
            val ts = SimpleDateFormat("MM-dd HH:mm", Locale.CHINA).format(Date())
            mediaLast = "$ts 新增 ${res.first} 个" +
                if (res.second > 0) "，失败 ${res.second} 个" else ""
            prefs.edit().putString("media_last", mediaLast).commit()
            flash = if (res.second > 0) "已完成，${res.second} 个文件失败" else "备份完成，新增 ${res.first} 个文件"
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                flash = e.message ?: "媒体备份失败，请检查硬盘和目录权限"
            } finally {
                // 取消时 launch 会抛 CancellationException，下面的语句都不会执行，
                // 所以「清进度」必须放在 finally 里，否则按了停止按钮进度条还挂在屏幕上
                mediaProg = null
                backedCount = index.count
            }
        }
    }

    fun stopMedia() {
        mediaJob?.cancel()
        mediaProg = null
        flash = "已停止"
    }

    /** 启动时把已备份数量读进来，不然第一次打开显示 0 */
    fun refreshBackedCount() {
        backedCount = index.count
    }

    fun resetIndex() {
        if (mediaJob?.isCompleted == false) {
            flash = "请先停止备份再清空记录"
            return
        }
        index.clear()
        refreshBackedCount()
        flash = "记录已清空，下次将重新复制全部文件"
    }
}
