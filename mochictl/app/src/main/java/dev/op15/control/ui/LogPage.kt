package dev.op15.control.ui

import android.content.Intent
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.op15.control.data.LogFile
import dev.op15.control.data.LogLine
import dev.op15.control.data.LogPageData
import dev.op15.control.data.Logs
import kotlinx.collections.immutable.persistentListOf
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import ui.feice.mochi.basic.*
import ui.feice.mochi.icons.MochiIonicon
import ui.feice.mochi.list.MochiListCard
import ui.feice.mochi.list.MochiListRow
import ui.feice.mochi.list.MochiListSection
import ui.feice.mochi.list.MochiListStatusChip
import ui.feice.mochi.navigation.MochiLazyLargeTitleScaffold
import ui.feice.mochi.theme.MochiTheme

@Composable
fun LogPage(state: AppState) {
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboardManager.current
    val context = LocalContext.current
    var view by remember { mutableIntStateOf(0) }
    var files by remember { mutableStateOf<List<LogFile>>(emptyList()) }
    var selected by remember { mutableStateOf("task") }
    var page by remember { mutableIntStateOf(0) }
    var query by remember { mutableStateOf("") }
    var fileQuery by remember { mutableStateOf("") }
    var fileStatus by remember { mutableStateOf("all") }
    var warningsOnly by remember { mutableStateOf(false) }
    var revision by remember { mutableIntStateOf(0) }
    var loading by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf("") }
    var body by remember { mutableStateOf(LogPageData()) }
    var clearing by remember { mutableStateOf(false) }
    var clearTarget by remember { mutableStateOf<String?>(null) }
    var fileKind by remember { mutableStateOf("all") }
    val manage = rememberMochiSheetState(initial = MochiSheetDetent.Medium)
    val current = files.find { it.id == selected }

    // The live task body already refreshes from state.log. Re-reading the file
    // directory on every log poll made the whole page appear to load constantly.
    LaunchedEffect(revision, state.busy) {
        try {
            error = ""
            files = withContext(Dispatchers.IO) { Logs.list(force = true) }
        }
        catch (e: kotlinx.coroutines.CancellationException) { throw e }
        catch (e: Exception) { error = e.message ?: "读取日志列表失败" }
    }
    LaunchedEffect(selected, view, page, query, warningsOnly, revision, if (selected == "task" && page == 0) state.log else "") {
        if (view == 2) return@LaunchedEffect
        loading = true; error = ""
        try {
            if (query.isNotBlank()) delay(300)
            body = withContext(Dispatchers.IO) { Logs.read(selected, page, query, if (warningsOnly) "warning" else if (view == 0) "important" else "all") }
        } catch (e: kotlinx.coroutines.CancellationException) { throw e
        } catch (e: Exception) { body = LogPageData(); error = e.message ?: "读取日志失败"
        } finally { loading = false }
    }
    fun open(file: LogFile) {
        selected = file.id
        page = 0
        query = ""
        fileQuery = ""
        fileStatus = "all"
        warningsOnly = false
        view = if (file.kind == "diagnostic") 1 else 0
    }
    val statusApplies = fileKind == "all" || fileKind == "run"
    fun filtered(kind: String, file: LogFile): Boolean {
        val matchesKind = fileKind == "all" || fileKind == kind
        val matchesQuery = fileQuery.isBlank() ||
            file.title.contains(fileQuery, true) ||
            file.command.contains(fileQuery, true) ||
            file.started.contains(fileQuery, true)
        val matchesStatus = fileStatus == "all" ||
            (file.kind == "run" && file.runStatus == fileStatus)
        return file.kind == kind && matchesKind && matchesQuery && matchesStatus
    }
    val visibleCount = files.count { filtered(it.kind, it) }

    MochiLazyLargeTitleScaffold(title = "日志", actions = {
        MochiBarIconButton(onClick = { revision++ }, navId = "log.refresh", contentKey = "refresh") { MochiIonicon("refresh-outline", contentDescription = "刷新日志") }
        MochiBarIconButton(onClick = { manage.show() }, navId = "log.manage", contentKey = "manage") { MochiIonicon("ellipsis-horizontal", contentDescription = "管理日志") }
    }, onRefresh = { revision++; delay(250) }) {
        item {
            MochiSegmentedControl(view, { view = it; page = 0 }, persistentListOf("摘要", "详细", "日志文件"), Modifier.fillMaxWidth())
        }
        if (view == 2) {
            item {
                MochiListCard {
                    Column(
                        Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        MochiTextField(
                            fileQuery,
                            { fileQuery = it },
                            placeholder = "搜索任务、日期或命令",
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            listOf("all" to "全部", "task" to "当前", "run" to "任务记录").forEach { (key, label) ->
                                MochiChip(label, selected = fileKind == key, onClick = { fileKind = key })
                            }
                        }
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            listOf("day" to "每日", "diagnostic" to "诊断").forEach { (key, label) ->
                                MochiChip(label, selected = fileKind == key, onClick = {
                                    fileKind = key
                                    fileStatus = "all"
                                })
                            }
                            Box(Modifier.weight(1f))
                        }
                        if (statusApplies) {
                            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                listOf(
                                    "all" to "全部状态",
                                    "done" to "完成",
                                    "warning" to "有遗漏",
                                    "error" to "失败",
                                ).forEach { (key, label) ->
                                    MochiChip(
                                        label,
                                        selected = fileStatus == key,
                                        onClick = { fileStatus = key },
                                    )
                                }
                            }
                            Text(
                                "状态筛选只作用于每次任务的独立记录",
                                style = MochiTheme.textStyles.footnote,
                                color = MochiTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                }
            }
            listOf("task" to "当前任务", "run" to "每次任务独立记录", "day" to "按日期查找", "diagnostic" to "诊断附件").forEach { (kind, title) ->
                val group = files.filter { filtered(kind, it) }
                if (group.isNotEmpty()) item {
                    MochiListSection(header = title) {
                        group.forEach { file ->
                            MochiListRow(
                                file.title,
                                subtitle = when {
                                    file.bytes == 0L -> "已清空"
                                    kind == "run" -> listOf(file.started, runStatusLabel(file.runStatus), file.command)
                                        .filter { it.isNotBlank() && it != "-" }.joinToString(" · ")
                                    kind == "diagnostic" -> "${file.id} · 原始工具信息"
                                    else -> "点击浏览与搜索"
                                },
                                leading = { MochiIonicon(if (kind == "diagnostic") "bug-outline" else "document-text-outline") },
                                trailing = { RowValue(fmtBytes(file.bytes)) }, chevron = true, onClick = { open(file) },
                            )
                        }
                    }
                }
            }
            if (files.isEmpty()) item { LogNote("暂无日志文件。执行任务后会自动生成。") }
            else if (visibleCount == 0) item {
                LogNote("没有符合当前分类、状态或搜索词的日志。调整筛选后可继续查看。")
            }
        } else {
            stickyHeader {
                MochiListCard {
                    MochiListRow(
                        current?.title ?: "最近任务",
                        subtitle = when {
                            selected == "task" && state.busy -> "任务运行中，最新页自动更新"
                            selected == "task" && view == 1 -> "完整工具输出与逐条记录"
                            else -> null
                        },
                        leading = { MochiIonicon("document-text-outline") },
                        trailing = {
                            RowValue(
                                when {
                                    body.count <= 0 && state.busy && selected == "task" -> "运行中"
                                    body.count <= 0 -> "查看中"
                                    query.isNotBlank() -> "${fmtNum(body.count)} 条匹配"
                                    warningsOnly -> "${fmtNum(body.count)} 条警告"
                                    else -> "${fmtNum(body.count)} 行"
                                },
                            )
                        },
                    )
                    Column(
                        Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        MochiTextField(
                            query,
                            { query = it; page = 0 },
                            placeholder = "搜索当前日志",
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Row(
                            Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            MochiChip(
                                label = if (warningsOnly) "仅警告" else "全部级别",
                                selected = warningsOnly,
                                leadingIcon = {
                                    MochiIonicon(
                                        if (warningsOnly) "warning-outline" else "options-outline",
                                        contentDescription = null,
                                        modifier = Modifier.size(17.dp),
                                    )
                                },
                                onClick = { warningsOnly = !warningsOnly; page = 0 },
                            )
                            Box(Modifier.weight(1f))
                            MochiButton(
                                onClick = {
                                    clipboard.setText(AnnotatedString(body.raw))
                                    state.flash = "已复制本页 ${body.lines.size} 行日志"
                                },
                                enabled = !loading && body.raw.isNotBlank(),
                                style = MochiButtonStyle.Text,
                                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                            ) {
                                MochiIonicon("copy-outline", contentDescription = null, modifier = Modifier.size(18.dp))
                                Text("复制")
                            }
                            MochiButton(
                                onClick = {
                                    val intent = Intent(Intent.ACTION_SEND).apply {
                                        type = "text/plain"
                                        putExtra(Intent.EXTRA_SUBJECT, current?.title ?: "机备备日志")
                                        putExtra(Intent.EXTRA_TEXT, body.raw)
                                    }
                                    runCatching {
                                        context.startActivity(Intent.createChooser(intent, "分享日志"))
                                    }.onFailure { state.flash = it.message ?: "无法分享日志" }
                                },
                                enabled = !loading && body.raw.isNotBlank(),
                                style = MochiButtonStyle.Text,
                                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                            ) {
                                MochiIonicon("share-outline", contentDescription = null, modifier = Modifier.size(18.dp))
                                Text("分享")
                            }
                        }
                    }
                }
            }
            if (loading) item { MochiListCard { MochiListRow("正在读取日志…", leading = { MochiProgressRing(progress = null, size = 24.dp) }) } }
            if (error.isNotBlank()) item { Text(error, color = MochiTheme.colorScheme.error); MochiButton(onClick = { revision++ }) { Text("重试") } }
            if (!loading && error.isBlank()) {
                if (body.lines.isEmpty()) item { LogNote(if (query.isNotBlank() || warningsOnly) "没有匹配记录，可清空搜索或更换级别。" else "暂无此类记录，可切换详细或查看其他日志文件。") }
                else {
                    if (body.count > body.pageSize || page > 0) item {
                        LogNote("最近 ${fmtNum(body.lines.size.toLong())} / ${fmtNum(body.count)} 条 · 自动加载 · 按时间先后排列")
                    }
                    if (view == 0) {
                        item {
                            LogDigestCard(
                                body = body,
                                file = current,
                                busy = state.busy,
                                snap = currentSnapshot(body, state.snaps),
                            )
                        }
                        val warnings = body.lines.filter { it.warning }
                        val process = body.lines.filterNot { it.warning }
                        if (warnings.isNotEmpty()) item {
                            LogGroupCard(
                                title = "需要关注",
                                subtitle = "${warnings.size} 条告警或遗漏",
                                lines = warnings,
                                warning = true,
                                initiallyExpanded = true,
                            )
                        }
                        if (process.isNotEmpty()) item {
                            LogGroupCard(
                                title = "处理过程",
                                subtitle = "${process.size} 个处理阶段；默认收起",
                                lines = process,
                                warning = false,
                                initiallyExpanded = false,
                            )
                        }
                    } else item {
                        MochiListCard {
                            SelectionContainer { Text(body.raw, Modifier.fillMaxWidth().padding(18.dp),
                                style = MochiTheme.textStyles.footnote.copy(fontFamily = FontFamily.Monospace), color = MochiTheme.colorScheme.onSurface) }
                        }
                    }
                    if (page > 0 || body.hasOlder) item {
                        Row(
                            Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            MochiButton(
                                onClick = { page++ },
                                enabled = body.hasOlder,
                                style = MochiButtonStyle.Tonal,
                                modifier = Modifier.weight(1f),
                            ) {
                                MochiIonicon("chevron-back-outline", contentDescription = null, modifier = Modifier.size(18.dp))
                                Text("更早")
                            }
                            MochiButton(
                                onClick = { page-- },
                                enabled = page > 0,
                                style = MochiButtonStyle.Tonal,
                                modifier = Modifier.weight(1f),
                            ) {
                                Text("回到最新")
                                MochiIonicon("chevron-forward-outline", contentDescription = null, modifier = Modifier.size(18.dp))
                            }
                        }
                    }
                }
            }
        }
        item { Spacer(Modifier.height(100.dp)) }
    }

    MochiSheet(state = manage, onDismiss = { manage.hide() }) {
        MochiSheetScaffold(header = { MochiSheetHeader(title = "日志管理") }) {
            if (state.busy) LogNote("任务正在运行，日志暂不能清除。")
            MochiListSection(header = "清除内容", footer = "只清除手机上的运行文字与诊断日志，不影响硬盘备份、范围选择、任务结果或历史时间点。") {
                MochiListRow("清除此份日志", subtitle = current?.title ?: "最近任务", leading = { MochiIonicon("document-outline") }, destructive = true,
                    enabled = !state.busy && !clearing, onClick = { manage.hide(); clearTarget = selected })
                MochiListRow("清空所有日志", subtitle = "任务、每日记录与诊断附件", leading = { MochiIonicon("trash-outline") }, destructive = true,
                    enabled = !state.busy && !clearing, onClick = { manage.hide(); clearTarget = "all" })
            }
            LogNote("日常日志按 ${state.cfg["LOG_KEEP"] ?: "20"} 天保留。清除后，后续任务仍正常记录。")
        }
    }
    val target = clearTarget
    MochiDialog(visible = target != null, onDismissRequest = { clearTarget = null },
        title = if (target == "all") "清空所有日志？" else "清除此份日志？",
        message = "运行记录清除后无法恢复。硬盘中的备份文件和快照记录会保留。",
        actions = persistentListOf(
            MochiDialogAction("取消", role = MochiDialogActionRole.Cancel, onClick = { clearTarget = null }),
            MochiDialogAction("清除", role = MochiDialogActionRole.Destructive, onClick = {
                clearTarget = null
                if (target != null && !state.busy && !clearing) scope.launch {
                    clearing = true
                    try {
                        val r = withContext(Dispatchers.IO) { Logs.clear(target) }
                        state.flash = r.out.trim().ifBlank { if (r.ok) "日志已清除" else "清除失败" }
                        if (r.ok) { page = 0; revision++ }
                    } catch (e: kotlinx.coroutines.CancellationException) { throw e
                    } catch (e: Exception) { state.flash = e.message ?: "清除日志失败，请重试"
                    } finally { clearing = false }
                }
            })
        ))
}

@Composable
private fun LogNote(text: String) {
    Text(text, Modifier.padding(horizontal = 16.dp), style = MochiTheme.textStyles.footnote, color = MochiTheme.colorScheme.onSurfaceVariant)
}

private fun currentSnapshot(
    data: LogPageData,
    snaps: List<dev.op15.control.data.Snap>,
): dev.op15.control.data.Snap? {
    val ids = Regex("""\d{8}-\d{6}-(?:full|incr)""")
        .findAll(data.lines.joinToString("\n") { it.message })
        .map { it.value }
        .distinct()
        .toList()
        .asReversed()
    return ids.firstNotNullOfOrNull { id -> snaps.find { it.id == id } }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun LogDigestCard(
    body: LogPageData,
    file: LogFile?,
    busy: Boolean,
    snap: dev.op15.control.data.Snap?,
) {
    val warnings = body.lines.count { it.warning }
    val completed = file?.runStatus == "done" ||
        body.lines.any { "完成:" in it.message || "备份结束" in it.message || "恢复完成" in it.message }
    val failed = file?.runStatus == "error" ||
        body.lines.any { "[FAIL]" in it.message || "中止" in it.message }
    val canceled = file?.runStatus == "cancel" ||
        body.lines.any { "收到中断信号" in it.message || "任务已取消" in it.message || "取消任务" in it.message }
    val running = busy && (file == null || file.id == "task")
    val status = when {
        running -> "running"
        canceled -> "cancel"
        failed -> "error"
        warnings > 0 || file?.runStatus == "warning" -> "warning"
        completed -> "done"
        else -> file?.runStatus.orEmpty()
    }
    val title = when (status) {
        "running" -> "任务正在进行"
        "done" -> "上次任务已完成"
        "warning" -> "任务完成，需要复查"
        "error" -> "上次任务未正常完成"
        "cancel" -> "上次任务已取消"
        else -> "最近任务结论"
    }
    val times = body.lines.map { it.time }.filter { it.isNotBlank() }
    val range = compactLogTimeRange(times)
    val statusColor = when (status) {
        "done" -> MochiTheme.colorScheme.primary
        "error" -> MochiTheme.colorScheme.error
        "warning" -> MochiTheme.colorScheme.error
        else -> MochiTheme.colorScheme.surfaceVariant
    }
    val statusText = when (status) {
        "running" -> "运行中"
        "done" -> "完成"
        "warning" -> "需复查 ${warnings}"
        "error" -> "失败"
        "cancel" -> "已取消"
        else -> "待判断"
    }
    val metrics = buildList {
        snap?.changesAdded?.takeIf { it > 0 }?.let { add("新增" to it) }
        snap?.changesUpdated?.takeIf { it > 0 }?.let { add("更新" to it) }
        snap?.changesDeleted?.takeIf { it > 0 }?.let { add("移除" to it) }
    }

    MochiListCard {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 16.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.Top,
        ) {
            Box(Modifier.padding(top = 2.dp)) {
                MochiIonicon(
                    when (status) {
                        "running" -> "sync-outline"
                        "done" -> "checkmark-circle-outline"
                        "error", "warning" -> "alert-circle-outline"
                        else -> "document-text-outline"
                    },
                    size = 22.dp,
                )
            }
            Column(
                Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Row(
                    Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        title,
                        Modifier.weight(1f),
                        style = MochiTheme.textStyles.titleSmall,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    MochiListStatusChip(
                        text = statusText,
                        containerColor = statusColor,
                        contentColor = if (status == "done") MochiTheme.colorScheme.onPrimary
                        else if (status in setOf("error", "warning")) MochiTheme.colorScheme.onError
                        else MochiTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Text(
                    range,
                    style = MochiTheme.textStyles.footnote,
                    color = MochiTheme.colorScheme.onSurfaceVariant,
                )
                if (metrics.isNotEmpty()) {
                    FlowRow(
                        Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        metrics.forEach { (label, value) ->
                            MochiListStatusChip(
                                text = "$label ${fmtNum(value)}",
                                containerColor = if (label == "新增") {
                                    MochiTheme.colorScheme.primaryContainer
                                } else {
                                    MochiTheme.colorScheme.surfaceVariant
                                },
                                contentColor = if (label == "新增") {
                                    MochiTheme.colorScheme.onPrimaryContainer
                                } else {
                                    MochiTheme.colorScheme.onSurfaceVariant
                                },
                            )
                        }
                    }
                } else if (snap != null) {
                    Text(
                        "本次没有文件变化",
                        style = MochiTheme.textStyles.footnote,
                        color = MochiTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
    }
}

private fun compactLogTimeRange(times: List<String>): String {
    if (times.isEmpty()) return "尚无时间记录"
    val pattern = Regex("""(\d{2}-\d{2})\s+(\d{2}:\d{2}):\d{2}""")
    val first = pattern.matchEntire(times.first())
    val last = pattern.matchEntire(times.last())
    if (first != null && last != null) {
        val firstDate = first.groupValues[1]
        val lastDate = last.groupValues[1]
        val firstTime = first.groupValues[2]
        val lastTime = last.groupValues[2]
        return when {
            firstDate == lastDate && firstTime == lastTime -> "$firstDate $firstTime"
            firstDate == lastDate -> "$firstDate $firstTime–$lastTime"
            else -> "$firstDate $firstTime–$lastDate $lastTime"
        }
    }
    return if (times.first() == times.last()) times.first() else "${times.first()}–${times.last()}"
}

private fun compactLogMessage(message: String): String {
    val cleaned = message.trim()
        .trimStart('!')
        .trimStart()
        .removePrefix("->")
        .trimStart()
        .replace(Regex("""={4,}"""), "")
        .trim()
    return if (cleaned.length > 160) cleaned.take(159) + "…" else cleaned
}

@Composable
private fun LogGroupCard(
    title: String,
    subtitle: String,
    lines: List<LogLine>,
    warning: Boolean,
    initiallyExpanded: Boolean,
) {
    var expanded by remember(lines.size, initiallyExpanded) { mutableStateOf(initiallyExpanded) }
    MochiListCard {
        MochiListRow(
            title,
            subtitle = subtitle,
            leading = { MochiIonicon(if (warning) "warning-outline" else "list-outline") },
            trailing = { RowValue(if (expanded) "收起" else "展开") },
            chevron = true,
            onClick = { expanded = !expanded },
        )
        if (expanded) {
            lines.take(12).forEach { line ->
                MochiListRow(
                    compactLogMessage(line.message),
                    subtitle = line.time.ifBlank { "工具输出" },
                    leading = {
                        MochiIonicon(
                            if (warning) "alert-circle-outline" else "ellipse-outline",
                            size = 18.dp,
                        )
                    },
                )
            }
            if (lines.size > 12) {
                Text(
                    "为保持流畅，这里显示前 12 条；完整内容可在“详细”中查看。",
                    Modifier.padding(horizontal = 18.dp, vertical = 12.dp),
                    style = MochiTheme.textStyles.footnote,
                    color = MochiTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

@Composable
private fun LogEntryCard(line: LogLine) {
    var expanded by remember(line.message) { mutableStateOf(false) }
    var overflowed by remember(line.message) { mutableStateOf(false) }
    val message = remember(line.message) {
        line.message.trimStart()
            .trimStart('!')
            .trimStart()
            .removePrefix("->")
            .trimStart()
    }

    MochiListCard {
        MochiListRow(
            if (line.warning) "备份告警" else "任务阶段",
            subtitle = line.time.ifBlank { "工具输出" },
            leading = { MochiIonicon(if (line.warning) "warning-outline" else "information-circle-outline") },
            trailing = if (line.warning) {
                {
                    Text(
                        "需复查",
                        style = MochiTheme.textStyles.footnote,
                        color = MochiTheme.colorScheme.error,
                    )
                }
            } else null,
        )
        SelectionContainer {
            Column(
                Modifier
                    .fillMaxWidth()
                    .animateContentSize()
                    .padding(start = 18.dp, end = 18.dp, top = 12.dp, bottom = 12.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                BasicText(
                    text = message,
                    maxLines = if (expanded) Int.MAX_VALUE else if (line.warning) 3 else Int.MAX_VALUE,
                    overflow = TextOverflow.Ellipsis,
                    onTextLayout = {
                        if (line.warning && !expanded) overflowed = it.hasVisualOverflow
                    },
                    style = MochiTheme.textStyles.footnote.copy(color = MochiTheme.colorScheme.onSurface),
                )
                if (line.warning && (expanded || overflowed)) {
                    MochiButton(
                        onClick = { expanded = !expanded },
                        style = MochiButtonStyle.Text,
                        contentPadding = PaddingValues(horizontal = 0.dp, vertical = 4.dp),
                    ) {
                        MochiIonicon(
                            if (expanded) "chevron-up-outline" else "chevron-down-outline",
                            contentDescription = null,
                            modifier = Modifier.size(16.dp),
                        )
                        Text(if (expanded) "收起技术信息" else "展开技术信息")
                    }
                }
            }
        }
    }
}

private fun runStatusLabel(status: String): String = when (status) {
    "done" -> "完成"
    "warning" -> "完成但有遗漏"
    "cancel" -> "已取消"
    "error" -> "失败"
    "running" -> "运行中"
    "legacy" -> "旧版记录"
    else -> "状态未知"
}
