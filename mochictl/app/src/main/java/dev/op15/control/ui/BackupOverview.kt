package dev.op15.control.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import dev.op15.control.data.SnapDetail
import ui.feice.mochi.basic.*
import ui.feice.mochi.icons.MochiIonicon
import ui.feice.mochi.list.MochiListCard
import ui.feice.mochi.list.MochiListRow
import ui.feice.mochi.list.MochiListSection
import ui.feice.mochi.theme.MochiTheme

private data class ContentMatch(val category: String, val key: String, val title: String, val bytes: Long, val note: String)

/** Full manifests describe saved content; never build this overview from the
 * current selection, local payload directory, or only the most recent changes. */
@Composable
internal fun SavedContentOverview(
    state: AppState,
    result: Result<SnapDetail>?,
    onRetry: () -> Unit,
    onOpen: (List<String>) -> Unit,
    onHistory: () -> Unit,
) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
        when {
            state.info["disk"].isNullOrBlank() -> {
                val disk = state.disks.firstOrNull()
                if (disk == null) {
                    MochiEmptyState(
                        "尚无备份记录",
                        message = "完成第一次备份后，即使硬盘暂时离线，这里也会保留最近摘要。",
                        icon = { MochiIonicon("hardware-chip-outline") },
                    )
                } else {
                    val capacity = state.historicalCapacity?.takeIf { it.vid == disk.vid }
                    MochiListCard {
                        MochiListRow(
                            "上次使用的硬盘",
                            subtitle = "${disk.label.ifBlank { disk.vid }} · 当前离线",
                            leading = { MochiIonicon("disc-outline") },
                            trailing = { RowValue("${disk.snaps} 个时间点") },
                        )
                        MochiListRow(
                            "最近可用时间点",
                            subtitle = disk.lastTime.ifBlank { "时间未知" },
                            leading = { MochiIonicon("time-outline") },
                            trailing = { RowValue(fmtSnapId(disk.lastSnap)) },
                        )
                        if (capacity != null) {
                            MochiListRow(
                                "上次核对内容",
                                subtitle = "选中 ${fmtKb(capacity.selectedKb)} · 已备份 ${fmtKb(capacity.matchedKb)} · 待备份 ${fmtKb(capacity.pendingKb)}",
                                leading = { MochiIonicon("analytics-outline") },
                                trailing = { RowValue("历史") },
                            )
                        } else {
                            MochiListRow(
                                "上次写入",
                                subtitle = "历史文件清单仍保存在对应硬盘",
                                leading = { MochiIonicon("cloud-done-outline") },
                                trailing = { RowValue(fmtKb(disk.lastKb)) },
                            )
                        }
                        Column(Modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 14.dp)) {
                            MochiButton(
                                onClick = onHistory,
                                modifier = Modifier.fillMaxWidth(),
                                style = MochiButtonStyle.Tonal,
                            ) {
                                MochiIonicon("time-outline")
                                Text("查看历史时间点", Modifier.padding(start = 8.dp))
                            }
                        }
                    }
                    OverviewNote(
                        "文件内容只保存在对应硬盘；接入后可以浏览、还原或生成可播放媒体。" +
                            "离线时只展示已验证过的历史摘要，不会把旧数字冒充当前核对结果。",
                    )
                }
                return@Column
            }
            state.snaps.isEmpty() -> {
                MochiEmptyState("这块盘还没有备份", message = "先到备份页选择内容并开始备份。", icon = { MochiIonicon("albums-outline") })
                return@Column
            }
            result == null -> {
                MochiListCard {
                    MochiListRow("正在读取已保存内容", subtitle = "只读取目录清单，变化记录按需加载。", leading = { MochiProgressRing(progress = null, size = 24.dp) })
                }
                return@Column
            }
            result.isFailure -> {
                Text(result.exceptionOrNull()?.message ?: "读取失败", color = MochiTheme.colorScheme.error)
                MochiButton(onClick = onRetry) { Text("重新读取内容") }
                return@Column
            }
        }
        val d = result?.getOrNull() ?: return@Column
        // Reuse the background catalog labels; hundreds of PackageManager
        // lookups here would block the whole overview and its restore button.
        val labels = remember(d.dir, state.catalog.apps) {
            state.catalog.apps.associate { it.pkg to it.label }
        }
        var query by remember(d.dir) { mutableStateOf("") }
        var page by remember(d.dir, query) { mutableIntStateOf(0) }
        MochiTextField(query, { query = it }, placeholder = "搜索已备份的软件、目录或包名", modifier = Modifier.fillMaxWidth())
        if (query.isNotBlank()) {
            val matches = remember(d, query) {
                buildList {
                    d.topDirs.forEach { (key, count, bytes) -> add(ContentMatch("files", key, if (key == "@root") "根目录文件" else key, bytes, "文件目录 · ${fmtNum(count)} 个文件")) }
                    d.topApps.forEach { (key, count, bytes) -> add(ContentMatch("apps", key, labels[key] ?: key, bytes, "软件数据 · ${fmtNum(count)} 个文件")) }
                    d.apkPkgs.forEach { key -> add(ContentMatch("apks", key, labels[key] ?: key, d.apkSizes[key] ?: 0L, "安装包 · $key")) }
                }.filter { it.title.contains(query, true) || it.key.contains(query, true) }.sortedByDescending { it.bytes }
            }
            OverviewNote("匹配 ${matches.size} 项，搜索涵盖此时间点全部软件、安装包及一级目录。")
            if (matches.isNotEmpty()) MochiListCard {
                matches.drop(page * 20).take(20).forEach { item ->
                    val canOpen = item.category != "apks"
                    MochiListRow(item.title, subtitle = item.note,
                        leading = { if (item.category == "files") MochiIonicon("folder-outline") else AppIcon(item.key) },
                        trailing = { RowValue(fmtBytes(item.bytes)) }, chevron = canOpen,
                        onClick = if (canOpen) ({ onOpen(listOf(item.category, item.key)) }) else null)
                }
            }
            if (matches.size > 20) Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                MochiButton(onClick = { page-- }, enabled = page > 0) { Text("上一页") }
                RowValue("${page + 1}/${(matches.size + 19) / 20}")
                MochiButton(onClick = { page++ }, enabled = (page + 1) * 20 < matches.size) { Text("下一页") }
            }
        } else {
            MochiListSection(header = "浏览全部内容") {
                MochiListRow("相册与文件", subtitle = "${d.topDirs.size} 个目录 · ${fmtNum(d.sdFiles)} 个文件", leading = { MochiIonicon("images-outline") },
                    trailing = { RowValue(fmtBytes(d.sdBytes)) }, chevron = true, onClick = { onOpen(listOf("files")) })
                MochiListRow("软件数据", subtitle = "${fmtNum(d.apps)} 款 · 含已保存的开机后设备数据", leading = { MochiIonicon("apps-outline") },
                    trailing = { RowValue(fmtBytes(d.appBytes)) }, chevron = true, onClick = { onOpen(listOf("apps")) })
                MochiListRow("安装包", subtitle = "${fmtNum(d.apks)} 款 · 包含沿用的历史安装包", leading = { MochiIonicon("cube-outline") },
                    trailing = { RowValue(fmtBytes(d.apkBytes)) }, chevron = true, onClick = { onOpen(listOf("apks")) })
            }
            val failures = d.appStates.filter { it.failed }.map { it.pkg }.distinct()
            if (failures.isNotEmpty() || d.scanWarn) MochiListSection(header = "需要留意") {
                MochiListRow("未更新的软件", subtitle = "查看缺失内容、沿用旧版及来源时间", leading = { MochiIonicon("warning-outline") },
                    trailing = { RowValue(if (failures.isEmpty()) "待核对" else "${failures.size} 款") }, chevron = true,
                    onClick = { onOpen(if (failures.isEmpty()) emptyList() else listOf("issues")) })
            }
            if (state.catalog.vid == state.info["diskv"] && state.catalog.external.isNotEmpty()) MochiListSection(header = "硬盘上的其他备份") {
                state.catalog.external.forEach { ext ->
                    MochiListRow("硬盘上的历史微信目录", subtitle = "只读识别；机备备直读备份与恢复不依赖微信页面\n${ext.path}",
                        leading = { MochiIonicon("chatbubbles-outline") }, trailing = { RowValue(if (state.externalSizeLoading) "统计中" else if (ext.allocatedKb >= 0) fmtKb(ext.allocatedKb) else "点按统计") },
                        onClick = if (!state.externalSizeLoading) ({ state.measureExternalSize() }) else null)
                }
            }
            MochiListCard {
                MochiListRow("查看本次变化", subtitle = "新增、更新与不再收录", leading = { MochiIonicon("git-compare-outline") }, chevron = true, onClick = { onOpen(listOf("changes")) })
                MochiListRow("找回较早内容", subtitle = "${state.snaps.size} 个时间点 · 查看旧版本或已删除的文件", leading = { MochiIonicon("time-outline") }, chevron = true, onClick = onHistory)
            }
            OverviewNote("总览来自最近时间点的完整清单，包含沿用的数据。较早版本和仅在历史中保存的文件可在“时间记录”查看；机备备直读的微信外部文件已计入软件数据。")
            OverviewNote("硬盘累计占用 ${prettySize(state.info["snapsize"].orEmpty())}，可用 ${prettySize(state.info["diskfree"].orEmpty())}。多个时间点共享数据，内容容量不可相加。")
        }
    }
}

@Composable
private fun OverviewNote(text: String) {
    Text(text, Modifier.padding(horizontal = 16.dp), style = MochiTheme.textStyles.footnote, color = MochiTheme.colorScheme.onSurfaceVariant)
}
