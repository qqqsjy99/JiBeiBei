package dev.op15.control.ui

import kotlinx.coroutines.launch

import android.graphics.BitmapFactory
import android.widget.Toast
import android.widget.MediaController
import android.widget.VideoView
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.Dp
import androidx.core.graphics.drawable.toBitmap
import dev.op15.control.data.SnapDetail
import dev.op15.control.data.Module
import dev.op15.control.data.MediaSaver
import dev.op15.control.data.SubDetail
import dev.op15.control.data.SubDetailReader
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import ui.feice.mochi.basic.MochiBarIconButton
import ui.feice.mochi.basic.MochiButton
import ui.feice.mochi.basic.MochiButtonStyle
import ui.feice.mochi.basic.MochiProgressRing
import ui.feice.mochi.basic.MochiSheet
import ui.feice.mochi.basic.MochiSheetScaffold
import ui.feice.mochi.basic.MochiSheetState
import ui.feice.mochi.basic.Text
import ui.feice.mochi.basic.MochiTextField
import ui.feice.mochi.icons.MochiIonicon
import ui.feice.mochi.list.MochiListCard
import ui.feice.mochi.list.MochiListRow
import ui.feice.mochi.theme.LocalContentColor
import ui.feice.mochi.theme.MochiTheme

/** 按时间点只读浏览已保存内容与变化；未来的备份范围统一在备份页选择。 */
@Composable
fun SnapDetailSheet(
    state: MochiSheetState,
    detail: SnapDetail?,
    loading: Boolean,
    busy: Boolean = false,
    error: String? = null,
    hasMediaPerm: Boolean,
    onAskMediaPerm: () -> Unit,
    onDismiss: () -> Unit,
    onRestore: (String) -> Unit,
    onRestoreApp: (String, String) -> Unit,
    onExportMedia: (String) -> Unit,
    exportingMedia: Boolean,
    onDelete: (String) -> Unit,
    onMessage: (String) -> Unit = {},
    initialPath: List<String> = emptyList(),
    changesLoading: Boolean = false,
    changesError: String = "",
    onLoadChanges: () -> Unit = {},
) {
    var path by remember(detail?.id, initialPath) { mutableStateOf(initialPath) }
    LaunchedEffect(path.firstOrNull(), detail?.id) {
        if (path.firstOrNull() == "changes" && detail != null) onLoadChanges()
    }
    // 看图：点缩略图打开全屏，左右翻页
    var viewer by remember(detail?.id) { mutableStateOf<Pair<List<String>, Int>?>(null) }
    var mediaViewer by remember(detail?.id) { mutableStateOf<String?>(null) }
    val scroll = rememberScrollState()
    val pagingScope = androidx.compose.runtime.rememberCoroutineScope()

    // 换页回到顶部：二级/三级比上一级短，停在上一级滚过的位置会看到下半截
    LaunchedEffect(path) { scroll.scrollTo(0) }

    // 返回键会连发两次（按键一次 + 预测式返回回调一次），不去抖的话一下退两级
    var lastBack by remember { mutableStateOf(0L) }
    fun goBack() {
        val now = System.currentTimeMillis()
        if (now - lastBack < 400L) return
        lastBack = now
        path = path.dropLast(1)
    }

    MochiSheet(state = state, onDismiss = onDismiss) {
        // 系统返回键 / 手势：先逐级退，退到概览才让面板自己关。
        // 放在 MochiSheet 里面，面板收起时不参与组合，不会拦住页面上的返回。
        BackHandler(enabled = path.isNotEmpty()) { goBack() }

        MochiSheetScaffold(
            header = {
                Column(Modifier.animateContentSize()) {
                    SheetNavigationHeader(
                        path = path,
                        title = { headerPath -> titleOf(headerPath, detail) },
                        onBack = { goBack() },
                        label = "snapHeader",
                    )
                }
            },
            scrollState = scroll,
        ) {
            if (loading) {
                LoadingBlock()
            } else if (detail == null) {
                // 盘刚插上 info 还没刷新、或者读到一半拔了盘：原来这里会永远转圈，
                // 看起来像卡死，其实只是没有挂载点可读
                ErrorBlock(error ?: "读不到这个快照", onDismiss)
            } else {
                // 进入下一层：新页从右侧推入 + 淡入，旧页往左让一点；返回反过来。
                // 位移只给宽度的百分之十几 —— 整页 100% 推入在「面板里的下一层」太重。
                AnimatedContent(
                    targetState = path,
                    transitionSpec = {
                        sheetNavigationTransition(targetState.size >= initialState.size)
                    },
                    label = "snapPath",
                ) { p ->
                    Column(
                        Modifier.fillMaxWidth(),
                        verticalArrangement = Arrangement.spacedBy(16.dp),
                    ) {
                        when {
                            p.isEmpty() -> OverviewBody(
                                detail = detail,
                                busy = busy,
                                onRestore = onRestore,
                                onDelete = onDelete,
                                onDismiss = onDismiss,
                                onOpenCategory = { path = listOf(it) },
                                onExportMedia = onExportMedia,
                                exportingMedia = exportingMedia,
                            )

                            p[0] == "changes" -> if (changesLoading) LoadingBlock() else {
                                if (changesError.isNotBlank()) {
                                    EmptyHint(changesError)
                                    MochiButton(onClick = onLoadChanges) { Text("重新读取变化") }
                                } else SnapshotChangesBody(
                                    detail,
                                    p.drop(1),
                                    onOpen = { path = p + it },
                                    onPageChange = { pagingScope.launch { scroll.scrollTo(0) } },
                                )
                            }

                            p.size == 1 -> CategoryBody(
                                category = p[0],
                                detail = detail,
                                onOpenItem = { path = p + it },
                                onPageChange = { pagingScope.launch { scroll.scrollTo(0) } },
                            )

                            else -> SubBody(
                                category = p[0],
                                name = p[1],
                                detail = detail,
                                hasMediaPerm = hasMediaPerm,
                                onAskMediaPerm = onAskMediaPerm,
                                onOpenPhoto = { list, index -> viewer = list to index },
                                onOpenMedia = { mediaViewer = it },
                                onRestoreApp = { pkg -> onRestoreApp(detail.id, pkg) },
                                onPageChange = { pagingScope.launch { scroll.scrollTo(0) } },
                                busy = busy,
                            )
                        }
                    }
                }
            }
        }

        viewer?.let { (list, index) ->
            ArchivePhotoViewer(
                snapshotId = detail?.id.orEmpty(),
                images = list,
                start = index,
                onDismiss = { viewer = null },
            )
        }
        mediaViewer?.let { rel ->
            ArchiveMediaViewer(
                snapshotId = detail?.id.orEmpty(),
                relativePath = rel,
                onDismiss = { mediaViewer = null },
            )
        }
    }
}

/** 标题跟着层级走；三级页显示目录名或应用名，而不是「快照详情」 */
@Composable
private fun titleOf(path: List<String>, detail: SnapDetail?): String = when {
    path.isEmpty() -> detail?.let { fmtSnapId(it.id) } ?: "快照详情"
    path[0] == "changes" -> when {
        path.size == 1 -> "本次变化"
        path.size == 2 -> changeActionTitle(path[1])
        else -> if (path[2].substringBefore(':') in setOf("appdata", "userde", "apks")) appLabel(path[2].substringAfter(':'))
            else path[2].substringAfter(':').let { if (it == "@root") "根目录文件" else it }
    }
    path.size == 1 -> when (path[0]) {
        "files" -> "用户文件"
        "apps" -> "应用数据"
        "apks" -> "应用安装包"
        "issues" -> "未更新的软件"
        else -> path[0]
    }
    else -> if (path[0] in setOf("apps", "issues")) appLabel(path[1]) else if (path[1] == "@root") "根目录文件" else path[1]
}

@Composable
private fun ErrorBlock(text: String, onDismiss: () -> Unit) {
    Column(
        Modifier
            .fillMaxWidth()
            .padding(vertical = 36.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        MochiIonicon("alert-circle-outline", size = 34.dp)
        Text(
            text,
            style = MochiTheme.textStyles.bodyMedium,
            color = LocalContentColor.current.copy(alpha = 0.7f),
        )
        MochiButton(onClick = onDismiss, style = MochiButtonStyle.Text) { Text("关闭") }
    }
}

@Composable
private fun LoadingBlock() {
    Column(
        Modifier
            .fillMaxWidth()
            .padding(vertical = 48.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        MochiProgressRing(progress = null, size = 34.dp)
        Text(
            "正在读取清单",
            style = MochiTheme.textStyles.bodyMedium,
            color = LocalContentColor.current.copy(alpha = 0.6f),
        )
    }
}

/* ------------------------------------------------------------------ L1 概览 */

@Composable
private fun OverviewBody(
    detail: SnapDetail,
    busy: Boolean,
    onRestore: (String) -> Unit,
    onDelete: (String) -> Unit,
    onDismiss: () -> Unit,
    onOpenCategory: (String) -> Unit,
    onExportMedia: (String) -> Unit,
    exportingMedia: Boolean,
) {
    if (detail.scanWarn) MochiListCard {
        MochiListRow("部分软件本次未更新", subtitle = "已保存的旧版本仍可查看；没有旧版本的内容为缺失。请在“未更新的软件”中查看具体状态。",
            leading = { MochiIonicon("warning-outline") })
    }
    Text("此时间点已保存内容", style = MochiTheme.textStyles.footnote,
        color = LocalContentColor.current.copy(alpha = 0.55f))
    MochiListCard {
        MochiListRow("全部已保存内容", subtitle = "包含本次保存及沿用的历史数据；遗漏项不计入",
            leading = { MochiIonicon("albums-outline") }, trailing = { RowValue(fmtBytes(detail.restoreBytes)) })
        MochiListRow("相册与文件", subtitle = "${fmtNum(detail.sdFiles)} 个文件",
            leading = { MochiIonicon("folder-open-outline") }, chevron = true, onClick = { onOpenCategory("files") })
        MochiListRow(
            "生成并浏览可播放媒体",
            subtitle = when {
                busy -> "任务进行中，结束后可生成可播放原件"
                exportingMedia -> "正在从快照生成普通图片、视频和音频…"
                else -> "在硬盘生成普通媒体文件并打开系统文件管理器；会额外占用硬盘空间"
            },
            leading = { MochiIonicon("play-circle-outline") },
            enabled = !exportingMedia && !busy,
            chevron = !exportingMedia && !busy,
            onClick = if (!exportingMedia && !busy) ({ onExportMedia(detail.id) }) else null,
        )
        MochiListRow("软件与数据", subtitle = "${fmtNum(detail.apps)} 款软件 · ${fmtBytes(detail.appBytes)}",
            leading = { MochiIonicon("apps-outline") }, chevron = detail.apps > 0,
            onClick = if (detail.apps > 0) ({ onOpenCategory("apps") }) else null)
        MochiListRow("安装包", subtitle = "${fmtNum(detail.apks)} 款 · ${fmtBytes(detail.apkBytes)}",
            leading = { MochiIonicon("cube-outline") }, chevron = detail.apkPkgs.isNotEmpty(),
            onClick = if (detail.apkPkgs.isNotEmpty()) ({ onOpenCategory("apks") }) else null)
        MochiListRow(
            "本次实际写入",
            subtitle = "完成 ${fmtTime(detail.time)}" +
                if (detail.duration.isBlank()) "" else " · 耗时 ${detail.duration} 秒",
            leading = { MochiIonicon("cloud-upload-outline") },
            trailing = { RowValue(fmtBytes(detail.bytes)) },
        )
    }
    MochiListCard {
        MochiListRow("本次变化", subtitle = if (detail.changesAvailable) {
            val added = detail.changes.filter { it.action == "added" }.sumOf { it.count }
            val updated = detail.changes.filter { it.action == "updated" }.sumOf { it.count }
            "新增 ${fmtNum(added)} 项 · 更新 ${fmtNum(updated)} 项"
        } else "查看新增、更新和不再收录的内容",
            leading = { MochiIonicon("git-compare-outline") }, chevron = true,
            onClick = { onOpenCategory("changes") })
        val failedApps = detail.appStates.filter { it.failed }.map { it.pkg }.distinct()
        if (failedApps.isNotEmpty()) MochiListRow("未更新的软件",
            subtitle = "查看本次遗漏及保留的旧版本", leading = { MochiIonicon("warning-outline") },
            trailing = { RowValue("${failedApps.size} 款") }, chevron = true,
            onClick = { onOpenCategory("issues") })
    }
    Text("未变化的数据由已有备份复用。未更新的软件会保留可用旧版本并标注日期；首次捕获失败的内容仍然缺失。" +
        if (detail.partialBackup) "本次按所选范围保存，未选择的内容不代表已更新。" else "",
        Modifier.padding(horizontal = 4.dp), style = MochiTheme.textStyles.footnote,
        color = LocalContentColor.current.copy(alpha = 0.55f))

    MochiButton(
        onClick = { onRestore(detail.id) },
        enabled = !busy,
        modifier = Modifier.fillMaxWidth(),
        style = MochiButtonStyle.Tonal,
    ) {
        MochiIonicon("arrow-undo-outline")
        Text(if (busy) "任务进行中" else "还原到此快照", Modifier.padding(start = 8.dp))
    }

    // 删除放在还原下面：它是不可逆的，不该跟「还原」并列在第一眼位置
    MochiButton(
        onClick = { onDelete(detail.id) },
        enabled = !busy,
        modifier = Modifier.fillMaxWidth(),
        style = MochiButtonStyle.Text,
    ) {
        MochiIonicon("trash-outline", contentDescription = null)
        Text(
            "删除此快照",
            Modifier.padding(start = 8.dp),
            color = MochiTheme.colorScheme.error,
        )
    }

    MochiButton(
        onClick = onDismiss,
        modifier = Modifier
            .fillMaxWidth()
            .padding(bottom = 8.dp),
        style = MochiButtonStyle.Text,
    ) { Text("关闭") }
}

/* ------------------------------------------------------------------ L2 分类 */

@Composable
private fun CategoryBody(
    category: String,
    detail: SnapDetail,
    onOpenItem: (String) -> Unit,
    onPageChange: () -> Unit,
) {
    var page by remember(detail.id, category) { mutableIntStateOf(0) }
    var query by remember(detail.id, category) { mutableStateOf("") }
    val limit = 30
    val allItems = when (category) {
        "issues" -> detail.appStates.filter { it.failed }.map { it.pkg }.distinct().map { pkg ->
            detail.topApps.find { it.first == pkg } ?: Triple(pkg, 0L, 0L)
        }
        "apks" -> detail.apkPkgs.map { Triple(it, 1L, detail.apkSizes[it] ?: 0L) }
        "apps" -> detail.topApps
        else -> detail.topDirs
    }
    if (allItems.isEmpty()) {
        EmptyHint("该时间点没有此类已保存内容")
        return
    }
    MochiTextField(query, { query = it; page = 0 }, placeholder = "搜索名称或包名", modifier = Modifier.fillMaxWidth())
    val app = category in setOf("apps", "issues", "apks")
    val items = allItems.filter { it.first.contains(query, true) || (app && appLabel(it.first).contains(query, true)) }
        .sortedWith(compareByDescending<Triple<String, Long, Long>> { it.third }.thenBy { it.first })
    EmptyHint("共 ${fmtNum(allItems.size.toLong())} 项${if (query.isNotBlank()) "，匹配 ${items.size} 项" else " · 按容量排序"}")
    if (items.isEmpty()) { EmptyHint("没有匹配的已保存内容"); return }
    MochiListCard {
        items.drop(page * limit).take(limit).forEach { (key, count, bytes) ->
            val canOpen = category != "apks" && (category != "issues" || count > 0)
            MochiListRow(
                title = if (app) appLabel(key) else if (key == "@root") "根目录文件" else key,
                subtitle = if (app && category != "apks") appSnapshotNote(detail, key).ifBlank { "${fmtNum(count)} 个文件" }
                    else if (category == "apks") null else "${fmtNum(count)} 个文件",
                leading = { if (app) AppIcon(key) else MochiIonicon("folder-outline") },
                trailing = { RowValue(if (category == "issues" && count == 0L) "本次缺失" else fmtBytes(bytes)) },
                chevron = canOpen, onClick = if (canOpen) ({ onOpenItem(key) }) else null,
            )
        }
    }
    if (page > 0) MochiButton(onClick = { page--; onPageChange() }) { Text("上一页") }
    if ((page + 1) * limit < items.size) MochiButton(onClick = { page++; onPageChange() }) { Text("下一页") }
    if (items.size > limit) EmptyHint("第 ${page + 1} 页，共 ${(items.size + limit - 1) / limit} 页 · ${items.size} 项")
    EmptyHint("这里浏览此时间点保存的内容；下次要备份哪些项目，请到备份页选择。")
}

/* ------------------------------------------------------------------ L3 单项 */

@Composable
private fun SubBody(
    category: String,
    name: String,
    detail: SnapDetail,
    hasMediaPerm: Boolean,
    onAskMediaPerm: () -> Unit,
    onOpenPhoto: (List<String>, Int) -> Unit,
    onOpenMedia: (String) -> Unit,
    onRestoreApp: (String) -> Unit,
    onPageChange: () -> Unit,
    busy: Boolean,
) {
    val isApp = category == "apps" || category == "issues"
    val cacheKey = detail.dir
    var page by remember(detail.dir, name) { mutableIntStateOf(0) }
    var query by remember(detail.dir, name) { mutableStateOf("") }
    var search by remember(detail.dir, name) { mutableStateOf("") }
    LaunchedEffect(query) { kotlinx.coroutines.delay(350); search = query; page = 0 }
    MochiTextField(query, { query = it }, placeholder = "搜索此处全部文件", modifier = Modifier.fillMaxWidth())
    val readySub = SubDetailReader.peek(detail.dir, name, isApp, cacheKey, page, search)?.let { Result.success(it) }
    val sub by produceState<Result<SubDetail>?>(initialValue = readySub, detail.dir, name, isApp, page, search) {
        value = readySub
        value = runCatching {
            withContext(Dispatchers.IO) { SubDetailReader.read(detail.dir, name, isApp, cacheKey, page, search) }
        }.also { result ->
            result.exceptionOrNull()?.let { if (it is kotlinx.coroutines.CancellationException) throw it }
        }
    }

    if (sub?.isFailure == true) {
        EmptyHint(sub?.exceptionOrNull()?.message ?: "读取失败，请返回后重试")
        return
    }
    val data = sub?.getOrNull()
    if (data == null) {
        Column(
            Modifier
                .fillMaxWidth()
                .padding(vertical = 40.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            MochiProgressRing(progress = null, size = 30.dp)
            Text(
                "正在读取这一层的清单",
                style = MochiTheme.textStyles.bodyMedium,
                color = LocalContentColor.current.copy(alpha = 0.6f),
            )
        }
        return
    }

    val files = data.entries

    MochiListCard {
        MochiListRow(
            title = "文件",
            subtitle = if (search.isNotBlank()) "全部清单中匹配的文件" else if (isApp) "该应用在快照里的数据文件" else "该目录已保存的文件",
            leading = { MochiIonicon("documents-outline") },
            trailing = { RowValue("${fmtNum(data.count)} 个") },
        )
        MochiListRow("合计", leading = { MochiIonicon("server-outline") }, trailing = { RowValue(fmtBytes(data.total)) })
    }

    if (isApp) {
        val note = appSnapshotNote(detail, name)
        if (note.isNotBlank()) EmptyHint(note)
        MochiButton(
            onClick = { onRestoreApp(name) },
            enabled = !busy,
            modifier = Modifier.fillMaxWidth(),
            style = MochiButtonStyle.Tonal,
        ) {
            MochiIonicon("arrow-undo-outline")
            Text(if (busy) "任务进行中" else "仅还原此应用", Modifier.padding(start = 8.dp))
        }
    }

    if (data.images.isNotEmpty()) {
        MochiListCard {
            MochiListRow("从备份预览本页照片", subtitle = "直接从硬盘快照读取，不依赖手机里的原文件",
                leading = { MochiIonicon("images-outline") }, chevron = true,
                onClick = { onOpenPhoto(data.images, 0) })
        }
    }
    if (files.isNotEmpty()) {
        MochiListCard {
            files.forEach { e ->
                // 清单里是「相对这个目录」的路径，DCIM 下面还有一层 Camera/。
                // 标题只放文件名，子目录塞副标题 —— 不然一行就被截成「Screenshots/IMG_…」。
                val base = e.name.substringAfterLast('/')
                val parent = e.name.substringBeforeLast('/', "")
                val archivePath = if (category == "files") {
                    if (name == "@root") e.name else "$name/${e.name}"
                } else null
                val ext = base.substringAfterLast('.', "").lowercase()
                val image = ext in IMAGE_EXTS
                val video = ext in VIDEO_EXTS
                val audio = ext in AUDIO_EXTS
                    MochiListRow(
                        title = base,
                    subtitle = when {
                        parent.isNotBlank() && image -> "$parent · 点按预览并保存原件"
                        parent.isNotBlank() && video -> "$parent · 点按播放并保存原件"
                        parent.isNotBlank() && audio -> "$parent · 点按播放并保存原件"
                        parent.isNotBlank() -> parent
                        image -> "点按预览并保存原件"
                        video -> "点按播放并保存原件"
                        audio -> "点按播放并保存原件"
                        else -> null
                    },
                    leading = {
                        MochiIonicon(
                            when {
                                image -> "image-outline"
                                video -> "videocam-outline"
                                audio -> "musical-notes-outline"
                                else -> "document-outline"
                            },
                        )
                    },
                        trailing = { RowValue(fmtBytes(e.bytes)) },
                    chevron = archivePath != null && (image || video || audio),
                    onClick = if (archivePath != null && image) {
                        ({ onOpenPhoto(listOf(archivePath), 0) })
                    } else if (archivePath != null && (video || audio)) {
                        ({ onOpenMedia(archivePath) })
                    } else null,
                    )
            }
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
            MochiButton(onClick = { page--; onPageChange() }, enabled = page > 0) { Text("上一页") }
            RowValue("${page + 1}/${((data.count + SubDetail.ENTRY_LIMIT - 1) / SubDetail.ENTRY_LIMIT).coerceAtLeast(1)}")
            MochiButton(onClick = { page++; onPageChange() }, enabled = data.truncated) { Text("下一页") }
        }
        EmptyHint("每页 ${SubDetail.ENTRY_LIMIT} 项，可翻页查看全部匹配文件。")
    } else {
        EmptyHint(if (search.isNotBlank()) "没有匹配的文件，请清空搜索或更换关键词" else "这个目录下没有文件")
    }


}

@Composable
private fun EmptyHint(text: String) {
    Text(
        text,
        Modifier.padding(horizontal = 4.dp),
        style = MochiTheme.textStyles.footnote,
        color = LocalContentColor.current.copy(alpha = 0.55f),
    )
}

/**
 * 「2026-11-18 19:15:12」→「11-18 19:15:12」。
 * 当年的快照不写年份：值只有一行，带上年份就放到宽度上限外，被省略号截成「2026-11-18 19:15…」。
 * 跨年的老快照照原样显示，不然会看不出来是哪一年。
 */
private fun fmtTime(s: String): String {
    if (s.isBlank()) return "—"
    val year = java.util.Calendar.getInstance().get(java.util.Calendar.YEAR)
    return if (s.startsWith("$year-")) s.substring(5) else s
}

/* ------------------------------------------------------------------ 缩略图与图标 */

/** 缩略图目标边：1350×1800 的原图直接解码会 OOM */
private const val THUMB_TARGET = 240

/**
 * 按清单里的相对路径取一张缩略图。
 *
 * 清单里只有路径，没有图片内容 —— 缩略图只能读「当前设备上的同名文件」。
 * 优先走 MediaStore：Android 10+ 的 Scoped Storage 下，只有通过 content URI
 * 才是被保证可读的；直接按路径 File() 读媒体文件在部分 ROM 上会被拒。
 * 拿不到再退回路径读一次（有些 ROM 的 RELATIVE_PATH 和清单里的相对路径对不上）。
 */
private fun loadPhoto(
    ctx: android.content.Context,
    rel: String,
    target: Int = THUMB_TARGET,
): ImageBitmap? {
    val clean = rel.trimStart('/')
    val name = clean.substringAfterLast('/')
    val dir = clean.substringBeforeLast('/', "").let { if (it.isEmpty()) "" else "$it/" }
    if (name.isEmpty()) return null

    runCatching {
        val base = android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        ctx.contentResolver.query(
            base,
            arrayOf(android.provider.MediaStore.MediaColumns._ID),
            "${android.provider.MediaStore.MediaColumns.RELATIVE_PATH}=? AND " +
                "${android.provider.MediaStore.MediaColumns.DISPLAY_NAME}=?",
            arrayOf(dir, name),
            null,
        )?.use { c ->
            if (c.moveToFirst()) {
                val uri = android.content.ContentUris.withAppendedId(base, c.getLong(0))
                return decodeThumb(ctx, uri, target)
            }
        }
    }

    runCatching {
        val f = java.io.File("/storage/emulated/0/" + clean)
        if (f.canRead()) return decodeFile(f, target)
    }
    return null
}

private fun decodeThumb(
    ctx: android.content.Context,
    uri: android.net.Uri,
    target: Int = THUMB_TARGET,
): ImageBitmap? = runCatching {
    val src = android.graphics.ImageDecoder.createSource(ctx.contentResolver, uri)
    android.graphics.ImageDecoder.decodeBitmap(src) { d, info, _ ->
        d.allocator = android.graphics.ImageDecoder.ALLOCATOR_SOFTWARE
        val s = maxOf(1, maxOf(info.size.width, info.size.height) / target)
        d.setTargetSampleSize(s)
    }.asImageBitmap()
}.getOrNull()

private fun decodeFile(f: java.io.File, target: Int = THUMB_TARGET): ImageBitmap? = runCatching {
    val opt = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(f.absolutePath, opt)
    var sample = 1
    while (opt.outWidth / sample > target || opt.outHeight / sample > target) sample *= 2
    BitmapFactory.decodeFile(f.absolutePath, BitmapFactory.Options().apply { inSampleSize = sample })
        ?.asImageBitmap()
}.getOrNull()

@Composable
private fun PhotoThumb(rel: String, size: Dp = 84.dp, onClick: (() -> Unit)? = null) {
    val ctx = LocalContext.current
    val bmp by produceState<ImageBitmap?>(initialValue = null, rel) {
        value = withContext(Dispatchers.IO) { loadPhoto(ctx, rel) }
    }
    Box(
        Modifier
            .size(size)
            .clip(RoundedCornerShape(12.dp))
            .background(MochiTheme.colorScheme.surfaceVariant)
            .then(
                if (onClick != null) {
                    Modifier.pointerInput(Unit) { detectTapGestures { onClick() } }
                } else {
                    Modifier
                },
            ),
        contentAlignment = Alignment.Center,
    ) {
        val b = bmp
        if (b != null) {
            Image(
                b,
                contentDescription = rel.substringAfterLast('/'),
                modifier = Modifier.fillMaxSize(),
                contentScale = ContentScale.Crop,
            )
        } else {
            // 读不到不是「还在加载」：多半是这张图已经被删了，或者没被系统媒体库收录
            MochiIonicon("image-outline", size = size * 0.26f)
        }
    }
}

@Composable
internal fun AppIcon(pkg: String, size: Dp = 30.dp) {
    val ctx = LocalContext.current
    val bmp by produceState<ImageBitmap?>(initialValue = null, pkg) {
        value = withContext(Dispatchers.IO) {
            runCatching {
                ctx.packageManager.getApplicationIcon(pkg).toBitmap(96, 96).asImageBitmap()
            }.getOrNull()
        }
    }
    Box(
        Modifier
            .size(size)
            .clip(RoundedCornerShape(size / 4)),
        contentAlignment = Alignment.Center,
    ) {
        val b = bmp
        if (b != null) Image(b, contentDescription = null, modifier = Modifier.fillMaxSize())
        else MochiIonicon("apps-outline", size = size * 0.66f)
    }
}

/** 包名翻成应用名，翻不出来就显示包名 */
@Composable
internal fun appLabel(pkg: String): String {
    val ctx = LocalContext.current
    return remember(pkg) {
        runCatching {
            val pm = ctx.packageManager
            pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString()
        }.getOrDefault(pkg)
    }
}

/* ------------------------------------------------------------------ 看大图 */

/** 看大图时解码的目标边：再大就是白占内存，屏幕也就 1200 多像素宽 */
private const val FULL_TARGET = 1600

/**
 * 全屏看图。
 *
 * 之前三级页只有一堆 96dp 的缩略图，点不开、放不大 —— 想确认「这张是不是我要的那张」
 * 只能看个大概。这里用系统窗口级 Dialog（不是 MochiSheet）：叠在已有面板上再开一层
 * 面板会打架，而看图本来就该是黑底全屏，不需要面板的材质。
 */
@Composable
private fun ArchivePhotoViewer(
    snapshotId: String,
    images: List<String>,
    start: Int,
    onDismiss: () -> Unit,
) {
    if (images.isEmpty()) return
    val pager = rememberPagerState(
        initialPage = start.coerceIn(0, images.size - 1),
    ) { images.size }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        Box(Modifier.fillMaxSize().background(Color.Black)) {
            HorizontalPager(state = pager, modifier = Modifier.fillMaxSize()) { i ->
                FullPhoto(snapshotId, images[i])
            }
            Row(
                Modifier
                    .align(Alignment.TopCenter)
                    .fillMaxWidth()
                    .background(
                        Brush.verticalGradient(listOf(Color(0xB3000000), Color.Transparent)),
                    )
                    .statusBarsPadding()
                    .padding(start = 16.dp, end = 8.dp, top = 4.dp, bottom = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    "${pager.currentPage + 1} / ${images.size}",
                    style = MochiTheme.textStyles.bodyMedium,
                    color = Color.White,
                )
                Spacer(Modifier.weight(1f))
                // 不传 tint：这个按钮是浅色玻璃底，白图标压上去等于消失
                MochiBarIconButton(onClick = onDismiss) {
                    MochiIonicon("close-outline", contentDescription = "关闭")
                }
            }
        }
    }
}

@Composable
private fun FullPhoto(snapshotId: String, rel: String) {
    val ctx = LocalContext.current
    val loaded by produceState<ArchivePhotoState>(initialValue = ArchivePhotoState(), snapshotId, rel) {
        val state = withContext(Dispatchers.IO) {
            val exported = Module.exportMedia(snapshotId, rel)
            ArchivePhotoState(
                loading = false,
                path = exported.path,
                bitmap = exported.path?.let { decodeFile(java.io.File(it), FULL_TARGET) },
            )
        }
        value = state
    }
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        val b = loaded.bitmap
        if (b != null) {
            Image(
                b,
                contentDescription = rel.substringAfterLast('/'),
                modifier = Modifier.fillMaxWidth(),
                contentScale = ContentScale.Fit,
            )
        } else if (loaded.loading) {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                MochiProgressRing(progress = null, size = 32.dp)
                Text(
                    rel.substringAfterLast('/'),
                    style = MochiTheme.textStyles.footnote,
                    color = Color.White.copy(alpha = 0.7f),
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(horizontal = 24.dp),
                )
            }
        } else {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp),
                modifier = Modifier.padding(horizontal = 32.dp),
            ) {
                MochiIonicon("image-outline", size = 42.dp, tint = Color.White.copy(alpha = 0.75f))
                Text(
                    "无法从备份打开这张照片",
                    style = MochiTheme.textStyles.titleSmall,
                    color = Color.White,
                )
                Text(
                    "请确认硬盘仍连接，且 ${rel.substringAfterLast('/')} 在快照归档中完整保存。",
                    style = MochiTheme.textStyles.footnote,
                    color = Color.White.copy(alpha = 0.65f),
                )
            }
        }
        if (loaded.path != null) {
            SaveArchiveMediaButton(
                sourcePath = loaded.path!!,
                archivePath = rel,
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .navigationBarsPadding()
                    .padding(bottom = 24.dp),
            )
        }
    }
}

private data class ArchivePhotoState(
    val loading: Boolean = true,
    val path: String? = null,
    val bitmap: ImageBitmap? = null,
)

private data class ArchiveMediaState(
    val loading: Boolean = true,
    val path: String? = null,
    val error: String? = null,
)

@Composable
private fun ArchiveMediaViewer(
    snapshotId: String,
    relativePath: String,
    onDismiss: () -> Unit,
) {
    val state by produceState(
        initialValue = ArchiveMediaState(),
        snapshotId,
        relativePath,
    ) {
        val exported = withContext(Dispatchers.IO) { Module.exportMedia(snapshotId, relativePath) }
        value = ArchiveMediaState(
            loading = false,
            path = exported.path,
            error = exported.error,
        )
    }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        Box(Modifier.fillMaxSize().background(Color.Black)) {
            when {
                state.loading -> Column(
                    Modifier.align(Alignment.Center),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(14.dp),
                ) {
                    MochiProgressRing(progress = null, size = 34.dp)
                    Text("正在从备份读取媒体文件", color = Color.White)
                    Text(
                        relativePath.substringAfterLast('/'),
                        style = MochiTheme.textStyles.footnote,
                        color = Color.White.copy(alpha = 0.65f),
                    )
                }
                state.path != null -> ArchiveVideo(
                    path = state.path!!,
                    modifier = Modifier.fillMaxSize(),
                )
                else -> Column(
                    Modifier
                        .align(Alignment.Center)
                        .padding(horizontal = 32.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    MochiIonicon("videocam-outline", size = 42.dp, tint = Color.White.copy(alpha = 0.75f))
                    Text("无法播放这个备份文件", style = MochiTheme.textStyles.titleSmall, color = Color.White)
                    Text(
                        state.error.orEmpty(),
                        style = MochiTheme.textStyles.footnote,
                        color = Color.White.copy(alpha = 0.65f),
                    )
                }
            }
            Row(
                Modifier
                    .align(Alignment.TopCenter)
                    .fillMaxWidth()
                    .background(Brush.verticalGradient(listOf(Color(0xB3000000), Color.Transparent)))
                    .statusBarsPadding()
                    .padding(start = 16.dp, end = 8.dp, top = 4.dp, bottom = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    relativePath.substringAfterLast('/'),
                    modifier = Modifier.weight(1f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    color = Color.White,
                )
                if (state.path != null) {
                    SaveArchiveMediaButton(
                        sourcePath = state.path!!,
                        archivePath = relativePath,
                    )
                }
                MochiBarIconButton(onClick = onDismiss) {
                    MochiIonicon("close-outline", contentDescription = "关闭")
                }
            }
        }
    }
}

@Composable
private fun SaveArchiveMediaButton(
    sourcePath: String,
    archivePath: String,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var saving by remember(sourcePath) { mutableStateOf(false) }
    MochiButton(
        onClick = {
            if (!saving) {
                saving = true
                scope.launch {
                    val result = withContext(Dispatchers.IO) {
                        MediaSaver.save(context, sourcePath, archivePath)
                    }
                    saving = false
                    Toast.makeText(
                        context,
                        if (result.ok) "已保存到 ${result.location}" else "保存失败：${result.error}",
                        Toast.LENGTH_LONG,
                    ).show()
                }
            }
        },
        enabled = !saving,
        modifier = modifier,
        style = MochiButtonStyle.Tonal,
    ) {
        MochiIonicon("download-outline")
        Text(if (saving) "正在保存…" else "保存到手机", Modifier.padding(start = 8.dp))
    }
}

@Composable
private fun ArchiveVideo(path: String, modifier: Modifier = Modifier) {
    AndroidView(
        modifier = modifier,
        factory = { ctx ->
            VideoView(ctx).apply {
                val controller = MediaController(ctx)
                controller.setAnchorView(this)
                setMediaController(controller)
                setVideoPath(path)
                tag = path
                setOnPreparedListener { player ->
                    player.setVolume(1f, 1f)
                    start()
                }
                setOnErrorListener { _, _, _ -> true }
                setOnCompletionListener { player ->
                    runCatching { player.seekTo(0) }
                    controller.show()
                }
            }
        },
        update = { view ->
            if (view.tag != path) {
                view.tag = path
                view.setVideoPath(path)
                view.start()
            }
        },
    )
}

private val IMAGE_EXTS = setOf("jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "avif")
private val VIDEO_EXTS = setOf("mp4", "mkv", "mov", "webm", "3gp", "m4v", "avi", "flv", "ts")
private val AUDIO_EXTS = setOf("m4a", "aac", "mp3", "wav", "ogg", "opus", "flac", "amr")
