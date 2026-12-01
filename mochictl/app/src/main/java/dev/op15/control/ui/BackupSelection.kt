package dev.op15.control.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import dev.op15.control.data.BackupAppChoice
import dev.op15.control.data.BackupDirChoice
import dev.op15.control.data.Removed
import dev.op15.control.data.RemovedItem
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.collections.immutable.persistentListOf
import ui.feice.mochi.basic.*
import ui.feice.mochi.basic.MochiDialog
import ui.feice.mochi.basic.MochiDialogAction
import ui.feice.mochi.basic.MochiDialogActionRole
import ui.feice.mochi.icons.MochiIonicon
import ui.feice.mochi.list.MochiListCard
import ui.feice.mochi.list.MochiListRow
import ui.feice.mochi.list.MochiListSection
import ui.feice.mochi.list.MochiListStatusChip
import ui.feice.mochi.theme.MochiTheme

private val commonDirs = setOf("DCIM", "Pictures", "Movies", "Download", "Documents", "Music", "Recordings", "@root")
private fun dirTitle(key: String): String = when (key) {
    "@root" -> "根目录文件"
    "DCIM" -> "相机照片与视频"
    "Pictures" -> "图片与截图"
    "Movies" -> "视频"
    "Music" -> "音乐"
    "Recordings" -> "录音"
    "Download" -> "下载"
    "Documents" -> "文档"
    "Android" -> "Android 共享目录"
    else -> key
}
private fun dirIcon(key: String): String = when (key) {
    "DCIM" -> "camera-outline"
    "Pictures" -> "images-outline"
    "Movies" -> "film-outline"
    "Music" -> "musical-notes-outline"
    "Recordings" -> "mic-outline"
    "Download" -> "download-outline"
    "Documents", "@root" -> "document-text-outline"
    else -> if (key.startsWith('.')) "eye-off-outline" else "folder-outline"
}
private fun savedStatus(status: String): String = when (status) {
    "backed_up" -> "已备份"
    "pack_failed", "unreadable", "retained_failed" -> "上次有遗漏"
    "partial" -> "部分文件待更新"
    "retained" -> "保留旧备份"
    "not_selected", "excluded_whitelist" -> "上次未选"
    "excluded_blacklist" -> "策略排除"
    "excluded_removed" -> "已在排除清单中"
    "no_files" -> "无可备份文件"
    "no_data_dir" -> "无数据目录"
    else -> "尚无备份记录"
}
private fun savedIcon(status: String): String = when (status) {
    "backed_up" -> "checkmark-circle-outline"
    "pack_failed", "unreadable", "retained_failed", "partial" -> "warning-outline"
    "no_files", "no_data_dir" -> "remove-circle-outline"
    else -> "ellipse-outline"
}
private fun appHasIssue(a: BackupAppChoice): Boolean =
    listOf(a.status, a.deStatus).any { it in setOf("pack_failed", "partial", "unreadable", "retained_failed") }
@Composable
private fun SelectionNote(text: String) {
    Text(text, Modifier.padding(horizontal = 16.dp), style = MochiTheme.textStyles.footnote, color = MochiTheme.colorScheme.onSurfaceVariant)
}
@Composable
private fun SelectionToggle(icon: String, title: String, subtitle: String, checked: Boolean, enabled: Boolean, onChange: (Boolean) -> Unit) {
    MochiListRow(title, subtitle = subtitle, leading = { MochiIonicon(icon) }, enabled = enabled,
        onClick = if (enabled) ({ onChange(!checked) }) else null,
        trailing = { MochiCheckbox(checked, if (enabled) onChange else null, enabled = enabled) })
}
@Composable
private fun SelectionEntry(icon: String, title: String, subtitle: String, value: String? = null, onClick: () -> Unit) {
    MochiListRow(title, subtitle = subtitle, leading = { MochiIonicon(icon) },
        trailing = value?.let { { RowValue(it) } }, chevron = true, onClick = onClick)
}
private fun dataAllowed(a: BackupAppChoice) = a.status != "excluded_blacklist"

@Composable
private fun WechatChatActions(state: AppState, onRestore: () -> Unit) {
    val canRun = !state.busy && !state.wechatStarting && !state.wechatRun.running && state.catalog.vid.isNotBlank()
    val run = state.wechatRun
    MochiListSection(
        header = "微信数据直读",
        footer = "机备备直接读取或写回主微信与双开微信的登录后应用数据、开机后设备数据、应用共享文件和媒体文件；不打开、点击、暂停或强制停止微信。",
    ) {
        MochiListRow(
            "立即备份微信数据",
            subtitle = if (state.catalog.vid.isBlank()) "连接当前硬盘后可一键启动" else "直接读取微信文件并备份到 ${state.catalog.vid}",
            leading = { MochiIonicon("cloud-upload-outline") },
            trailing = { RowValue(if (state.wechatStarting) "启动中" else "一键备份") },
            enabled = canRun,
            onClick = if (canRun) ({ state.startWechatBackup() }) else null,
        )
        MochiListRow(
            "恢复最近的微信数据",
            subtitle = if (state.catalog.vid.isBlank()) "连接当前硬盘后可执行" else "从 ${state.catalog.vid} 最近快照直接写回文件",
            leading = { MochiIonicon("arrow-undo-outline") },
            trailing = { RowValue("需确认") },
            enabled = canRun,
            onClick = if (canRun) onRestore else null,
        )
        if (run.state != "idle") {
            MochiListRow(
                run.title.ifBlank { if (run.mode == "restore") "微信数据恢复" else "微信数据备份" },
                subtitle = buildString {
                    append(run.phase.ifBlank { if (run.running) "正在执行" else "已结束" })
                    append(" · ")
                    append(run.detail)
                    if (run.updatedText.isNotBlank()) append(" · ${run.updatedText}")
                },
                leading = {
                    MochiIonicon(
                        when (run.state) {
                            "done" -> "checkmark-circle-outline"
                            "error" -> "alert-circle-outline"
                            else -> "chatbubbles-outline"
                        },
                    )
                },
                trailing = { RowValue(if (run.running) "${run.pc}%" else if (run.state == "done") "完成" else "失败") },
                enabled = false,
                onClick = null,
            )
            if (!run.running) MochiListRow(
                "清除微信任务提示",
                subtitle = "只清除这张结果卡，保留日志、微信文件、备份范围和硬盘时间点",
                leading = { MochiIonicon("close-circle-outline") },
                chevron = true,
                onClick = { state.clearTaskState() },
            )
        }
    }
}

@Composable
fun BackupSelectionCard(state: AppState) {
    val c = state.catalog
    val normalApps = c.apps.filterNot { it.pkg == "com.oplus.encryption" }
    val keyboard = LocalSoftwareKeyboardController.current
    val enabled = !state.busy && !state.selectionSaving && !state.catalogLoading
    val files = state.cfg["BACKUP_FILES"] != "0"
    val data = state.cfg["BACKUP_APP_DATA"] != "0"
    val apks = state.cfg["BACKUP_APKS"] != "0"
    val vaultSelected = state.cfg["BACKUP_VAULT_VIDEO_ORIGINALS"] != "0"
    val vault = state.vaultPlan
    val dataCount = normalApps.count { it.dataSelected && dataAllowed(it) }
    val apkCount = normalApps.count { it.apkSelected && it.canExportApk && it.status != "excluded_blacklist" }
    val sheet = rememberMochiSheetState(initial = MochiSheetDetent.Large)
    var tab by remember { mutableIntStateOf(0) }
    var path by remember { mutableStateOf(emptyList<String>()) }
    var query by remember { mutableStateOf("") }
    var page by remember { mutableIntStateOf(0) }
    var appFilter by remember { mutableStateOf("all") }
    var legacyItems by remember(c.vid) { mutableStateOf<List<RemovedItem>>(emptyList()) }
    var legacyLoading by remember { mutableStateOf(false) }
    var legacyError by remember { mutableStateOf("") }
    var confirmWechatRestore by remember { mutableStateOf(false) }
    LaunchedEffect(c.vid, path, state.selectionSaving) {
        if (path.lastOrNull() == "legacy" && !state.selectionSaving && c.vid.isNotBlank()) {
            legacyLoading = true
            try { legacyItems = withContext(Dispatchers.IO) { Removed.list() }; legacyError = "" }
            catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (e: Exception) { legacyError = e.message.orEmpty() }
            finally { legacyLoading = false }
        }
    }
    val scroll = rememberScrollState()
    var lastBack by remember { mutableStateOf(0L) }
    fun back() {
        val now = System.currentTimeMillis()
        if (now - lastBack < 400L) return
        lastBack = now; keyboard?.hide(); path = path.dropLast(1)
    }
    fun open(index: Int) { tab = index; path = emptyList(); query = ""; page = 0; appFilter = "all"; sheet.show() }
    LaunchedEffect(tab, path, query, page, appFilter) { scroll.scrollTo(0) }
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        MochiListCard {
            SelectionEntry("options-outline", "备份范围", when {
                state.catalogLoading -> "正在识别可备份内容…"
                else -> buildString {
                    append("目录 ${if (files) c.dirs.count { it.selected } else 0} 个 · 软件 ${if (data) dataCount else 0} 款 · 安装包 ${if (apks) apkCount else 0} 款")
                    if (state.cfg["BACKUP_VAULT_VIDEO_ORIGINALS"] != "0" && state.vaultPlan.available) {
                        append(" · 保险箱视频 ${state.vaultPlan.items} 个")
                    }
                }
            }) { open(0) }
        }
        if (state.catalogError.isNotBlank()) Text(state.catalogError, Modifier.padding(horizontal = 22.dp), color = MochiTheme.colorScheme.error)
    }
    MochiSheet(state = sheet, onDismiss = { keyboard?.hide(); sheet.hide() }) {
        BackHandler(enabled = path.isNotEmpty()) { back() }
        MochiSheetScaffold(scrollState = scroll, header = {
            Column(Modifier.animateContentSize()) {
                SheetNavigationHeader(path = path, onBack = { back() }, label = "selectionHeader", title = { headerPath ->
                    when {
                        headerPath.lastOrNull()?.startsWith("app:") == true -> c.apps.find { it.pkg == headerPath.last().removePrefix("app:") }?.label ?: "软件详情"
                        headerPath.lastOrNull() == "common" -> "常用相册与文件"
                        headerPath.lastOrNull() == "other" -> "其他文件夹"
                        headerPath.lastOrNull() == "hidden" -> "隐藏文件夹"
                        headerPath.lastOrNull() == "third" -> "第三方软件"
                        headerPath.lastOrNull() == "system" -> "系统软件与服务"
                        headerPath.lastOrNull() == "excluded" -> "策略排除的软件"
                        headerPath.lastOrNull() == "batch" -> if (tab == 0) "批量选择目录" else "批量选择软件"
                        headerPath.lastOrNull() == "wechat" -> "微信备份方式"
                        headerPath.lastOrNull() == "legacy" -> "历史排除项"
                        headerPath.lastOrNull() == "advanced" -> "备份方式与保留规则"
                        headerPath.isEmpty() -> when (tab) {
                            0 -> "相册与文件"
                            else -> "软件与数据"
                        }
                        else -> "选择备份内容"
                    }
                })
                if (path.isEmpty()) MochiSegmentedControl(
                    tab,
                    { tab = it; query = ""; page = 0; appFilter = "all" },
                    persistentListOf("相册与文件", "软件与数据"),
                    Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp),
                )
            }
        }) {
            AnimatedContent(targetState = tab to path, transitionSpec = {
                val forward = if (targetState.first != initialState.first) targetState.first > initialState.first
                    else targetState.second.size >= initialState.second.size
                sheetNavigationTransition(forward)
            }, label = "selectionRoute") { route ->
                val currentTab = route.first
                val currentPath = route.second
                Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            if (state.busy) SelectionNote("备份任务正在运行，可查看范围，完成后可修改。")
            else if (state.selectionSaving) SelectionNote("正在保存选择…")
            else if (state.catalogLoading) SelectionNote("正在识别手机内容和当前硬盘…")
            if (state.catalogError.isNotBlank()) {
                Text(state.catalogError, color = MochiTheme.colorScheme.error)
                MochiButton(onClick = { state.refreshCatalog() }, enabled = !state.catalogLoading) { Text("重新读取") }
            }
            if (currentPath.isEmpty()) {
                MochiListCard {
                    MochiListRow(
                        "本次备份范围",
                        subtitle = buildString {
                            append("${if (files) c.dirs.count { it.selected } else 0} 个目录")
                            append(" · ${if (data) dataCount else 0} 款软件")
                            if (apks && apkCount > 0) append(" · $apkCount 款安装包")
                            if (vaultSelected) {
                                append(" · ")
                                append(if (vault.available) "${fmtNum(vault.items)} 个私密视频" else "已启用私密视频")
                            }
                        },
                        leading = { MochiIonicon("options-outline") },
                    )
                }
            }
            when {
                currentPath.lastOrNull() == "advanced" -> {
                    MochiListSection(header = "备份策略") {
                        MochiListRow("自动保存变化", leading = { MochiIonicon("layers-outline") }, subtitle = "每次生成一个时间点记录，复用本盘已有数据，打开快照查看全部内容。")
                        SelectionEntry("chatbubbles-outline", "微信数据直读", "直接备份或恢复微信全部文件数据，不操作微信", "进入操作") { path = currentPath + "wechat" }
                        SelectionEntry("eye-off-outline", "历史排除项", "管理此前从快照中排除的软件与文件") { path = currentPath + "legacy" }
                    }
                    MochiListSection(header = "范围与保留规则") {
                        MochiListRow("取消选择后保留历史", leading = { MochiIonicon("time-outline") }, subtitle = "只调整后续范围，不删除手机文件或硬盘旧归档。重新勾选后补备变化。")
                        MochiListRow("应用保持正常使用", leading = { MochiIonicon("phone-portrait-outline") }, subtitle = "备份不会暂停、冻结或强停软件；持续变化的数据会明确报告遗漏。")
                        MochiListRow("当前可恢复范围", leading = { MochiIonicon("help-circle-outline") }, subtitle = "主空间软件；微信包含 ColorOS 多开用户。不含保险箱密钥及系统固件。保险箱视频通过普通视频原件单独保存。")
                    }
                    if (state.cfg["BACKUP_SCOPE"] == "list" || state.cfg["APP_MODE"] == "whitelist") {
                        Text("仍有旧配置范围限制，请核对 INCLUDE_DIRS / APP_WHITELIST。", color = MochiTheme.colorScheme.error)
                    }
                }
                currentPath.lastOrNull() == "legacy" -> {
                    SelectionNote("旧版从快照中滑动排除的项目在这里管理。取消排除只影响后续备份，仍需对应的范围选择开启；不改变已有快照。")
                    when {
                        c.vid.isBlank() -> SelectionNote("连接硬盘后查看该盘的历史排除项。")
                        legacyLoading -> SelectionNote("正在读取排除项…")
                        legacyError.isNotBlank() -> SelectionNote(legacyError)
                        legacyItems.isEmpty() -> SelectionNote("当前盘没有历史排除项。")
                        else -> MochiListCard {
                            legacyItems.forEach { item ->
                                MochiListRow(item.label, subtitle = item.key,
                                    leading = { MochiIonicon("eye-off-outline") },
                                    trailing = { MochiButton(onClick = { state.restoreLegacyExclusion(item.kind, item.key, c.vid) }, enabled = enabled) { Text("取消排除") } })
                            }
                        }
                    }
                }
                currentPath.lastOrNull()?.startsWith("app:") == true -> {
                    val a = c.apps.find { it.pkg == currentPath.last().removePrefix("app:") }
                    if (a == null) SelectionNote("软件已不在当前列表，请返回重新选择。") else {
                        val allowed = dataAllowed(a)
                        MochiListCard { MochiListRow(a.label, subtitle = a.pkg, leading = { AppIcon(a.pkg) }) }
                        MochiListSection(header = "下次备份内容") {
                            SelectionToggle("server-outline", "应用数据", when {
                                a.status == "excluded_blacklist" -> "既有安全策略排除，当前不支持备份"
                                !data -> "软件数据总开关已关闭，开启后生效"
                                a.pkg == "com.oplus.encryption" -> "保险箱应用目录不会进入普通归档；请在相册与文件页单独选择可播放视频原件"
                                a.pkg == "com.tencent.mm" -> "直接归档主微信与双开微信的数据、文件、媒体和设置；不打开或操作微信"
                                else -> "聊天记录、设置与存档；含已开启的开机后设备数据"
                            }, a.dataSelected && allowed, enabled && allowed) { state.selectBackup("data", a.pkg, it) }
                            SelectionToggle("cube-outline", "安装包", when {
                                !a.canExportApk -> "系统软件当前仅支持数据备份"
                                !apks -> "安装包总开关已关闭，开启后生效"
                                else -> "包含第三方软件的拆分安装包"
                            }, a.apkSelected && a.canExportApk && a.status != "excluded_blacklist", enabled && a.canExportApk && a.status != "excluded_blacklist") { state.selectBackup("apk", a.pkg, it) }
                        }
                        MochiListSection(header = "当前盘已有记录", footer = "历史快照清单的容量与状态，不代表手机当前内容已完整备份。") {
                            MochiListRow(
                                "应用数据",
                                leading = { MochiIonicon("server-outline") },
                                subtitle = "登录后应用数据：${savedStatus(a.status)}\n开机后设备数据：${savedStatus(a.deStatus)}",
                            )
                            MochiListRow("安装包", leading = { MochiIonicon("cube-outline") }, trailing = { RowValue(if (c.vid.isBlank()) "未连接" else if (a.savedApk) "已备份" else "暂无") })
                        }
                        if (a.pkg == "com.tencent.mm") {
                            SelectionEntry(
                                "chatbubbles-outline",
                                "备份或恢复微信数据",
                                "进入微信操作中心；直接读取主微信与双开微信文件，不操作微信",
                                "进入",
                            ) {
                                keyboard?.hide()
                                query = ""
                                page = 0
                                path = currentPath + "wechat"
                            }
                        }
                    }
                }
                currentPath.lastOrNull() in listOf("common", "other", "hidden") -> {
                    val dirs = c.dirs.filter { d -> when (currentPath.last()) {
                        "common" -> d.key in commonDirs
                        "hidden" -> d.key.startsWith('.')
                        else -> d.key !in commonDirs && !d.key.startsWith('.')
                    } }
                    SelectionNote(if (files) "按内部存储一级目录选择；勾选后即时保存。" else "用户文件总开关已关闭；此处保留的选择会在开启后生效。")
                    DirectoryChoices(state, dirs, enabled)
                }
                currentPath.lastOrNull() in listOf("third", "system", "excluded") -> {
                    MochiTextField(
                        query,
                        { query = it; page = 0 },
                        placeholder = "搜索软件名或包名",
                        modifier = Modifier.fillMaxWidth(),
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                        keyboardActions = KeyboardActions(onSearch = { keyboard?.hide() }),
                    )
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        listOf("all" to "全部", "selected" to "已选", "issues" to "有遗漏").forEach { (key, label) ->
                            MochiChip(label, selected = appFilter == key, onClick = { appFilter = key; page = 0 })
                        }
                    }
                    val matches = normalApps.filter { a ->
                        val group = when (currentPath.last()) {
                            "excluded" -> a.status == "excluded_blacklist"
                            "third" -> a.canExportApk && a.status != "excluded_blacklist"
                            else -> !a.canExportApk && a.status != "excluded_blacklist"
                        }
                        val selectedKinds = (if (data && a.dataSelected && dataAllowed(a)) 1 else 0) +
                            (if (apks && a.apkSelected && a.canExportApk && a.status != "excluded_blacklist") 1 else 0)
                        val filterOk = when (appFilter) {
                            "selected" -> selectedKinds > 0
                            "issues" -> appHasIssue(a)
                            else -> true
                        }
                        group && filterOk && (a.pkg.contains(query, true) || a.label.contains(query, true))
                    }
                    val pages = ((matches.size + 19) / 20).coerceAtLeast(1)
                    val currentPage = page.coerceIn(0, pages - 1)
                    SelectionNote("共 ${matches.size} 款 · 点软件进入数据与安装包选择。")
                    if (matches.isEmpty()) SelectionNote("没有匹配的软件，可更换关键词。") else MochiListCard {
                        matches.drop(currentPage * 20).take(20).forEach { a ->
                            val selectedKinds = buildList {
                                if (data && a.dataSelected && dataAllowed(a)) add("数据")
                                if (apks && a.apkSelected && a.canExportApk && a.status != "excluded_blacklist") add("安装包")
                            }
                            MochiListRow(
                                a.label,
                                leading = { AppIcon(a.pkg) },
                                subtitle = when {
                                    a.status == "excluded_blacklist" -> "策略排除 · 点开查看"
                                    selectedKinds.isEmpty() -> "未选择" +
                                        if (c.vid.isBlank()) " · 接盘后显示历史" else ""
                                    else -> "已选 ${selectedKinds.joinToString("、")}" +
                                        if (a.savedBytes > 0 && c.vid.isNotBlank()) " · 本盘 ${fmtBytes(a.savedBytes)}" else ""
                                },
                                status = {
                                    when {
                                        appHasIssue(a) -> MochiListStatusChip(
                                            text = "有遗漏",
                                            containerColor = MochiTheme.colorScheme.errorContainer,
                                            contentColor = MochiTheme.colorScheme.onErrorContainer,
                                        )
                                        selectedKinds.isNotEmpty() && a.savedBytes > 0 -> MochiListStatusChip(
                                            text = "已备份",
                                            containerColor = MochiTheme.colorScheme.primary,
                                            contentColor = MochiTheme.colorScheme.onPrimary,
                                        )
                                        selectedKinds.isNotEmpty() -> MochiListStatusChip(
                                            text = "已选",
                                            containerColor = MochiTheme.colorScheme.primary,
                                            contentColor = MochiTheme.colorScheme.onPrimary,
                                        )
                                        a.savedBytes > 0 && c.vid.isNotBlank() -> MochiListStatusChip(
                                            text = "保留历史",
                                            containerColor = MochiTheme.colorScheme.surfaceVariant,
                                            contentColor = MochiTheme.colorScheme.onSurfaceVariant,
                                        )
                                    }
                                },
                                chevron = true,
                                onClick = { keyboard?.hide(); path = currentPath + "app:${a.pkg}" },
                            )
                        }
                    }
                    if (matches.isNotEmpty() && pages > 1) {
                        Row(
                            Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            MochiButton(
                                onClick = { page = currentPage - 1; keyboard?.hide() },
                                enabled = currentPage > 0,
                                modifier = Modifier.weight(1f),
                            ) { Text("上一页") }
                            RowValue("${currentPage + 1}/$pages 页")
                            MochiButton(
                                onClick = { page = currentPage + 1; keyboard?.hide() },
                                enabled = currentPage + 1 < pages,
                                modifier = Modifier.weight(1f),
                            ) { Text("下一页") }
                        }
                    }
                }
                currentPath.lastOrNull() == "batch" -> {
                    if (currentTab == 0) {
                        SelectionNote("以下操作作用于当前识别的全部文件目录；手机上的文件和硬盘历史备份不会立即变化。")
                        MochiListSection(header = "文件目录") {
                            BatchRow("checkmark-circle-outline", "全选所有目录", enabled) { state.selectBackup("dir", "*", true) }
                            BatchRow("close-circle-outline", "取消所有目录", enabled) { state.selectBackup("dir", "*", false) }
                        }
                    } else {
                        SelectionNote("以下操作作用于全部软件。新安装的软件仍默认勾选；历史备份保留。")
                        MochiListSection(header = "软件数据") {
                            BatchRow("checkmark-circle-outline", "全选软件数据", enabled) { state.selectBackup("data", "*", true) }
                            BatchRow("close-circle-outline", "取消所有软件数据", enabled) { state.selectBackup("data", "*", false) }
                        }
                        MochiListSection(header = "第三方安装包") {
                            BatchRow("checkmark-circle-outline", "全选安装包", enabled) { state.selectBackup("apk", "*", true) }
                            BatchRow("close-circle-outline", "取消所有安装包", enabled) { state.selectBackup("apk", "*", false) }
                        }
                    }
                }
                currentPath.lastOrNull() == "wechat" -> {
                    SelectionNote("微信数据由机备备直接按文件读取和恢复。备份与恢复过程不打开微信，也不暂停、冻结或强制停止微信。")
                    WechatChatActions(state) { confirmWechatRestore = true }
                    MochiListSection(header = "直读范围", footer = "包含主微信和 ColorOS 多开微信的登录后应用数据、开机后设备数据、应用共享文件与媒体文件；持续变化且三轮仍未稳定的文件会明确告警。") {
                        val wx = c.apps.find { it.pkg == "com.tencent.mm" }
                        MochiListRow(
                            "微信应用数据",
                            subtitle = when {
                                wx == null -> "当前目录未返回微信记录"
                                !data -> "软件数据总开关已关闭"
                                !wx.dataSelected -> "当前未选择，打开微信详情可重新勾选"
                                else -> "已选择；读取主微信和双开微信的数据库、文件、媒体、共享存储与开机后设备数据"
                            },
                            leading = { MochiIonicon("server-outline") },
                            trailing = { RowValue(if (wx == null) "未知" else if (data && wx.dataSelected) "已选择" else "未选") },
                        )
                    }
                    SelectionNote(if (c.vid.isBlank()) "当前未连接硬盘；连接后可一键备份或恢复微信文件数据。" else "执行时直接读取当前微信应用目录，生成或更新机备备时间点。")
                }
                currentTab == 0 -> {
                    MochiListSection(
                        header = "相册、视频与文件",
                        footer = "普通相册与私密保险箱视频会一起备份；保险箱只导出可播放视频，不复制保险箱应用数据。",
                    ) {
                        SelectionToggle(
                            "images-outline",
                            "普通相册与文件",
                            "相机、截图、视频、录音、下载和文档的目录总开关",
                            files,
                            enabled,
                        ) { state.setConf("BACKUP_FILES", if (it) "1" else "0") }
                        SelectionToggle(
                            "lock-closed-outline",
                            "私密保险箱视频",
                            when {
                                state.vaultPlanLoading -> "正在读取视频数量、容量和本盘导出结果…"
                                !vaultSelected -> "未选择；不会导出保险箱内的视频"
                                !vault.available -> vault.error.ifBlank { "当前未读取到保险箱视频信息，可重试" }
                                !c.vid.isBlank() && vault.diskKnown -> buildString {
                                    append("${fmtNum(vault.items)} 个 · ${fmtBytes(vault.bytes)} · ")
                                    append(
                                        if (vault.allExported) "本盘已全部导出"
                                        else "待导出 ${fmtNum(vault.pendingItems.coerceAtLeast(0))} 个 · ${fmtBytes(vault.pendingBytes)}",
                                    )
                                    if (vault.missingItems > 0) append("；${fmtNum(vault.missingItems)} 个源文件需复查")
                                }
                                c.vid.isBlank() -> "${fmtNum(vault.items)} 个 · ${fmtBytes(vault.bytes)}；接盘后核对导出结果"
                                else -> "${fmtNum(vault.items)} 个 · ${fmtBytes(vault.bytes)}"
                            },
                            vaultSelected,
                            enabled,
                        ) { state.setConf("BACKUP_VAULT_VIDEO_ORIGINALS", if (it) "1" else "0") }
                        if (vaultSelected && !state.vaultPlanLoading && !vault.available) {
                            MochiListRow(
                                "重新读取视频信息",
                                subtitle = "普通相册和软件备份不会被这条信息阻塞",
                                leading = { MochiIonicon("refresh-outline") },
                                chevron = true,
                                onClick = { state.refreshVaultPlan() },
                            )
                        }
                        if (vaultSelected && vault.available) {
                            val canOpen = !state.busy && !c.vid.isBlank() && vault.allExported && vault.target.isNotBlank()
                            MochiListRow(
                                if (canOpen) "打开导出的私密视频"
                                else if (vault.diskKnown) "本盘已导出 ${fmtNum(vault.exportedItems.coerceAtLeast(0))} 个"
                                else "接盘后核对私密视频导出结果",
                                subtitle = when {
                                    canOpen -> "已保存在“可播放媒体/私密保险箱视频”，可直接浏览和播放"
                                    vault.allExported -> "全部导出完成后可从这里直接打开"
                                    vault.diskKnown -> "下次开始备份时会自动续传缺失视频，无需再点第二次"
                                    else -> "接入当前硬盘后自动比较已有文件和待导出内容"
                                },
                                leading = {
                                    MochiIonicon(
                                        when {
                                            canOpen -> "folder-open-outline"
                                            vault.allExported -> "checkmark-circle-outline"
                                            else -> "videocam-outline"
                                        },
                                    )
                                },
                                chevron = canOpen,
                                onClick = if (canOpen) ({ state.openVaultVideos() }) else null,
                            )
                        }
                    }
                    MochiListSection(header = "按分类选择", footer = "容量与文件数来自当前硬盘的历史快照。") {
                        DirGroup("images-outline", "常用相册与文件", "相机、图片、视频、下载、文档等", c.dirs.filter { it.key in commonDirs }) { path = listOf("common") }
                        DirGroup("folder-outline", "其他文件夹", "各软件的共享目录及其他文件", c.dirs.filter { it.key !in commonDirs && !it.key.startsWith('.') }) { path = listOf("other") }
                        DirGroup("eye-off-outline", "隐藏文件夹", "以点号开头的目录，展开后选择", c.dirs.filter { it.key.startsWith('.') }) { path = listOf("hidden") }
                    }
                    SelectionEntry("options-outline", "批量调整目录", "全选或取消全部文件目录", "批量") { path = listOf("batch") }
                }
                currentTab == 1 -> {
                    MochiListSection(header = "备份类型") {
                        SelectionToggle("server-outline", "软件数据", "聊天、存档与设置；微信同时包含双开数据", data, enabled) { state.setConf("BACKUP_APP_DATA", if (it) "1" else "0") }
                        SelectionToggle("cube-outline", "软件安装包", "第三方软件与拆分安装包", apks, enabled) { state.setConf("BACKUP_APKS", if (it) "1" else "0") }
                        SelectionToggle(
                            "hardware-chip-outline",
                            "开机后设备数据",
                            "随所选软件备份；保存解锁后仍可读取的设置与文件",
                            state.cfg["BACKUP_DE"] != "0",
                            enabled && data,
                        ) { state.setConf("BACKUP_DE", if (it) "1" else "0") }
                    }
                    MochiListSection(header = "选择具体软件") {
                        SelectionEntry("apps-outline", "第三方软件", "逐款选择数据和安装包", "${normalApps.count { it.canExportApk && it.status != "excluded_blacklist" }} 款") { query = ""; page = 0; path = listOf("third") }
                        SelectionEntry("hardware-chip-outline", "系统软件与服务", "逐款选择数据，当前不导出系统安装包", "${normalApps.count { !it.canExportApk && it.status != "excluded_blacklist" }} 款") { query = ""; page = 0; path = listOf("system") }
                        SelectionEntry("shield-checkmark-outline", "策略排除的软件", "查看当前不支持备份的项目", "${normalApps.count { it.status == "excluded_blacklist" }} 款") { query = ""; page = 0; path = listOf("excluded") }
                        SelectionEntry("list-outline", "批量选择", "统一全选或取消数据、安装包") { path = listOf("batch") }
                    }
                    MochiListSection(header = "高级选项") {
                        SelectionEntry(
                            "options-outline",
                            "备份方式、微信与排除项",
                            "自动保存变化、微信直读、历史排除项和范围规则",
                            "查看",
                        ) { path = listOf("advanced") }
                    }
                }
            }
                }
            }
        }
    }
    MochiDialog(
        visible = confirmWechatRestore,
        onDismissRequest = { confirmWechatRestore = false },
        title = "恢复最近的微信数据？",
        message = if (c.vid.isBlank()) {
            "当前硬盘未连接，不能恢复。"
        } else {
            "将从 ${c.vid} 最近的机备备快照直接恢复主微信与双开微信的登录后应用数据、开机后设备数据、应用共享文件与媒体文件。此过程不打开微信，也不暂停或强制停止微信；确认后开始写回。"
        },
        icon = { MochiIonicon("arrow-undo-outline") },
        actions = persistentListOf(
            MochiDialogAction("取消", role = MochiDialogActionRole.Cancel, onClick = { confirmWechatRestore = false }),
            MochiDialogAction(
                label = "确认恢复",
                role = MochiDialogActionRole.Destructive,
                enabled = c.vid.isNotBlank() && !state.busy && !state.wechatRun.running,
                onClick = {
                    confirmWechatRestore = false
                    state.startWechatRestore()
                },
            ),
        ),
    )
}
@Composable
private fun BatchRow(icon: String, title: String, enabled: Boolean, onClick: () -> Unit) {
    MochiListRow(title, leading = { MochiIonicon(icon) }, enabled = enabled, onClick = if (enabled) onClick else null)
}
@Composable
private fun DirGroup(icon: String, title: String, subtitle: String, dirs: List<BackupDirChoice>, onClick: () -> Unit) {
    SelectionEntry(icon, title, subtitle, "${dirs.count { it.selected }}/${dirs.size} 项", onClick)
}
@Composable
private fun DirectoryChoices(state: AppState, dirs: List<BackupDirChoice>, enabled: Boolean) {
    if (dirs.isEmpty()) SelectionNote("此分类下暂无目录。") else MochiListCard {
        dirs.forEach { d ->
            MochiListRow(dirTitle(d.key), leading = { MochiIonicon(dirIcon(d.key)) }, subtitle = buildString {
                append(if (d.key == "@root") "直接存放在内部存储根目录的文件" else d.key)
                if (state.catalog.vid.isNotBlank() && d.savedFiles > 0) {
                    append(" · 本盘 ${d.savedFiles} 个文件 · ${fmtBytes(d.savedBytes)}")
                }
                if (d.key == "Android") append("；data/obb 按既有策略排除")
            }, onClick = if (enabled) ({ state.selectBackup("dir", d.key, !d.selected) }) else null, enabled = enabled,
                status = {
                    when {
                        d.savedFiles > 0 && state.catalog.vid.isNotBlank() -> MochiListStatusChip(
                            text = "已备份",
                            containerColor = MochiTheme.colorScheme.primary,
                            contentColor = MochiTheme.colorScheme.onPrimary,
                        )
                        d.selected -> MochiListStatusChip(
                            text = "已选",
                            containerColor = MochiTheme.colorScheme.surfaceVariant,
                            contentColor = MochiTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                },
                trailing = {
                    MochiCheckbox(d.selected, if (enabled) ({ state.selectBackup("dir", d.key, it) }) else null, enabled = enabled)
                })
        }
    }
}
