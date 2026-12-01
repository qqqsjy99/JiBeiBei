package dev.op15.control.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import dev.op15.control.data.MediaKind
import kotlinx.collections.immutable.persistentListOf
import kotlinx.coroutines.delay
import ui.feice.mochi.basic.MochiBarIconButton
import ui.feice.mochi.basic.MochiButton
import ui.feice.mochi.basic.MochiButtonStyle
import ui.feice.mochi.basic.MochiCheckbox
import ui.feice.mochi.basic.MochiDialog
import ui.feice.mochi.basic.MochiDialogAction
import ui.feice.mochi.basic.MochiDialogActionRole
import ui.feice.mochi.basic.MochiEmptyState
import ui.feice.mochi.basic.MochiProgressRing
import ui.feice.mochi.basic.Text
import ui.feice.mochi.effect.content.MochiBlurText
import ui.feice.mochi.icons.MochiIonicon
import ui.feice.mochi.list.MochiListCard
import ui.feice.mochi.list.MochiListRow
import ui.feice.mochi.list.MochiListStatusChip
import ui.feice.mochi.navigation.MochiLazyLargeTitleScaffold
import ui.feice.mochi.theme.LocalContentColor
import ui.feice.mochi.theme.MochiTheme

/**
 * 免 root 模式的首页。
 *
 * 这里能做的事被系统限死了：没有 root 就读不到 /data/data，也拿不到任意目录的写权限。
 * 能做的只有「通过 MediaStore 读媒体，再通过 SAF 写到用户选的目录」，
 * 也就是相册、视频、录音这些。界面上不装作能做更多。
 */
@Composable
fun MediaHomePage(
    state: AppState,
    imageAccess: Boolean,
    videoAccess: Boolean,
    audioAccess: Boolean,
    partialVisualAccess: Boolean,
    onAskPerm: () -> Unit,
    onPickFolder: () -> Unit,
) {
    val hasAnyAccess = imageAccess || videoAccess || audioAccess
    val missing = buildList {
        if (!imageAccess) add("照片")
        if (!videoAccess) add("视频")
        if (!audioAccess) add("录音与音频")
    }
    val permissionSummary = when {
        missing.isEmpty() -> ""
        partialVisualAccess -> "照片和视频仅可读取系统勾选的项目；未授权：${missing.joinToString("、")}"
        else -> "未授权：${missing.joinToString("、")}。已授权类别仍可单独备份。"
    }

    MochiLazyLargeTitleScaffold(
        title = "备份",
        actions = {
            MochiBarIconButton(
                onClick = { state.scanMedia() },
                navId = "media.scan",
                contentKey = "scan",
            ) { MochiIonicon("refresh-outline", contentDescription = "重新扫描") }
        },
        onRefresh = {
            state.scanMedia()
            delay(420)
        },
    ) {
        if (!hasAnyAccess || missing.isNotEmpty()) {
            item {
                MochiListCard {
                    MochiListRow(
                        title = if (!hasAnyAccess) "需要媒体权限" else "部分媒体权限可用",
                        subtitle = permissionSummary,
                        leading = { MochiIonicon("shield-checkmark-outline") },
                        trailing = {
                            MochiButton(onClick = onAskPerm, style = MochiButtonStyle.Tonal) {
                                Text(if (hasAnyAccess) "管理权限" else "去授权")
                            }
                        },
                    )
                }
            }
        }

        item { DestCard(state, onPickFolder) }

        if (state.mediaScanError.isNotBlank()) {
            item {
                MochiListCard {
                    MochiListRow(
                        title = "部分媒体未能读取",
                        subtitle = state.mediaScanError,
                        leading = { MochiIonicon("alert-circle-outline") },
                        trailing = { RowValue("重新扫描") },
                        chevron = true,
                        onClick = if (!state.mediaScanning) ({ state.scanMedia() }) else null,
                    )
                }
            }
        }

        // 进度放统计卡上面：备份跑起来时它是第一眼要看的东西，
        // 放到最下面会被底部标签栏挡住，等于没有。
        if (state.mediaProg != null) {
            item { MediaProgressCard(state) }
        }

        item { MediaActionCard(state, hasAnyAccess) }
        item {
            MediaStatsCard(
                state = state,
                imageAccess = imageAccess,
                videoAccess = videoAccess,
                audioAccess = audioAccess,
            )
        }

        item {
            Text(
                "免 root 模式仅支持相册、视频与录音。应用内部数据（聊天记录、登录状态）需 root 权限读取。",
                Modifier.padding(horizontal = 22.dp, vertical = 4.dp),
                style = MochiTheme.textStyles.footnote,
                color = LocalContentColor.current.copy(alpha = 0.55f),
            )
        }
        item {
            androidx.compose.foundation.layout.Spacer(
                Modifier.height(100.dp),
            )
        }
    }
}

@Composable
private fun DestCard(state: AppState, onPickFolder: () -> Unit) {
    val picked = state.destUri != null
    MochiListCard {
        MochiListRow(
            title = "备份位置",
            subtitle = if (picked) buildString {
                append(state.destName.ifBlank { "已选择" })
                if (state.mediaLast.isNotBlank()) append(" · ${state.mediaLast}")
            } else "选择移动硬盘上的文件夹，仅需授权一次",
            leading = { MochiIonicon("folder-open-outline") },
            chevron = true,
            onClick = onPickFolder,
            status = {
                MochiListStatusChip(
                    text = if (picked) "已选择" else "未选择",
                    containerColor = if (picked) MochiTheme.colorScheme.primary
                    else MochiTheme.colorScheme.surfaceVariant,
                    contentColor = if (picked) MochiTheme.colorScheme.onPrimary
                    else MochiTheme.colorScheme.onSurfaceVariant,
                )
            },
        )
    }
}

@Composable
private fun MediaStatsCard(
    state: AppState,
    imageAccess: Boolean,
    videoAccess: Boolean,
    audioAccess: Boolean,
) {
    val items = state.mediaItems
    val rowsEnabled = state.mediaProg == null
    fun countOf(k: MediaKind) = items.count { it.kind == k }
    fun sizeOf(k: MediaKind) = items.filter { it.kind == k }.sumOf { it.size }
    fun accessOf(k: MediaKind) = when (k) {
        MediaKind.Photo -> imageAccess
        MediaKind.Video -> videoAccess
        MediaKind.Audio -> audioAccess
    }
    @Composable
    fun mediaRow(kind: MediaKind, icon: String) {
        val available = accessOf(kind)
        val checked = kind in state.mediaKinds
        MochiListRow(
            title = kind.label,
            subtitle = when {
                !available -> "未授权 · ${fmtNum(countOf(kind).toLong())} 项"
                checked -> "本次包含 · ${fmtNum(countOf(kind).toLong())} 项"
                else -> "本次跳过 · ${fmtNum(countOf(kind).toLong())} 项"
            },
            leading = { MochiIonicon(icon) },
            enabled = rowsEnabled,
            onClick = if (rowsEnabled) ({ state.setMediaKind(kind, !checked) }) else null,
            trailing = {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    RowValue(
                        if (!available) "—"
                        else fmtBytes(sizeOf(kind)),
                    )
                    MochiCheckbox(
                        checked = checked,
                        onCheckedChange = if (rowsEnabled) ({ state.setMediaKind(kind, it) }) else null,
                        enabled = rowsEnabled,
                    )
                }
            },
        )
    }

    MochiListCard {
        if (state.mediaScanning) {
            MochiListRow(
                "正在扫描系统媒体库",
                subtitle = "照片、视频和音频会分别读取",
                leading = { MochiProgressRing(progress = null, size = 24.dp) },
            )
        }
        mediaRow(MediaKind.Photo, "images-outline")
        mediaRow(MediaKind.Video, "videocam-outline")
        mediaRow(MediaKind.Audio, "mic-outline")
        MochiListRow(
            title = "本机已记录",
            leading = { MochiIonicon("checkmark-circle-outline") },
            trailing = { RowValue("${state.backedCount} 个") },
        )
    }
}

@Composable
private fun MediaActionCard(state: AppState, hasAnyAccess: Boolean) {
    val running = state.mediaProg != null
    val pending = state.pendingMediaItems
    val ready = state.destUri != null && pending.isNotEmpty() && !running && !state.mediaScanning
    val hint = when {
        running -> "任务进行中；停止后已完成的文件会保留"
        state.destUri == null -> "先选择移动硬盘上的备份目录"
        state.mediaScanning -> "正在核对系统媒体库，请稍候"
        !hasAnyAccess -> "先授予照片、视频或录音中至少一种权限"
        state.mediaKinds.isEmpty() -> "至少勾选一类要备份的媒体"
        state.selectedMediaItems.isEmpty() -> "勾选的类别当前没有可读取内容"
        pending.isEmpty() -> "勾选内容已全部备份；发现新增或修改后可再次备份"
        else -> "本次待备份 ${pending.size} 个 · ${fmtBytes(state.pendingMediaBytes)}；已记录 ${state.backedCount} 个"
    }
    MochiListCard {
        Column(
            Modifier
                .fillMaxWidth()
                .padding(horizontal = 18.dp, vertical = 16.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            if (running) {
                MochiButton(
                    onClick = { state.stopMedia() },
                    modifier = Modifier.fillMaxWidth(),
                    style = MochiButtonStyle.Tonal,
                ) {
                    MochiIonicon("close-circle-outline")
                    Text("停止", Modifier.padding(start = 8.dp))
                }
            } else {
                Text(
                    hint,
                    style = MochiTheme.textStyles.footnote,
                    color = LocalContentColor.current.copy(alpha = 0.6f),
                )
                MochiButton(
                    onClick = { state.startMedia() },
                    enabled = ready,
                    modifier = Modifier.fillMaxWidth(),
                    style = MochiButtonStyle.Filled,
                ) {
                    MochiIonicon("cloud-upload-outline")
                    Text("备份新增内容", Modifier.padding(start = 8.dp))
                }
            }
        }
    }
}

@Composable
private fun MediaProgressCard(state: AppState) {
    val p = state.mediaProg ?: return
    val pc = if (p.totalBytes > 0) (p.doneBytes * 100 / p.totalBytes).toInt() else 0

    MochiListCard {
        Row(
            Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp, vertical = 16.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(18.dp),
        ) {
            MochiProgressRing(
                progress = if (p.totalBytes > 0) pc / 100f else null,
                size = 64.dp,
                strokeWidth = 6.dp,
            ) {
                if (p.totalBytes > 0) Text("$pc%", style = MochiTheme.textStyles.labelLarge)
            }
            Column(
                Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                MochiBlurText(
                    text = "正在备份 ${p.copied} 个文件",
                    style = MochiTheme.textStyles.titleSmall,
                )
                MochiBlurText(
                    text = "${fmtBytes(p.doneBytes)} / ${fmtBytes(p.totalBytes)}",
                    style = MochiTheme.textStyles.bodyMedium,
                    color = LocalContentColor.current.copy(alpha = 0.6f),
                )
            }
        }
        MochiListRow("速度", trailing = { RowValue(fmtSpeedBps(p.speedBps)) })
        if (p.current.isNotBlank()) {
            MochiListRow("当前", subtitle = p.current)
        }
        if (p.failed > 0) {
            MochiListRow("失败", trailing = { RowValue("${p.failed} 个") })
        }
    }
}

/** 媒体模式的「记录」页：只解释已经备了什么、怎么重来，不做假的快照 */
@Composable
fun MediaRecordsPage(state: AppState, onPickFolder: () -> Unit) {
    var confirmReset by remember { mutableStateOf(false) }
    MochiLazyLargeTitleScaffold(title = "记录") {
        item {
            MochiListCard {
                MochiListRow(
                    title = "本机已记录文件",
                    leading = { MochiIonicon("file-tray-full-outline") },
                    trailing = { RowValue("${state.backedCount} 个") },
                )
                MochiListRow(
                    title = "上次备份",
                    leading = { MochiIonicon("time-outline") },
                    trailing = { RowValue(state.mediaLast.ifBlank { "暂无" }) },
                )
                MochiListRow(
                    title = "备份位置",
                    subtitle = state.destName.ifBlank { "未选择" },
                    leading = { MochiIonicon("folder-open-outline") },
                    chevron = true,
                    onClick = onPickFolder,
                )
            }
        }
        item {
            MochiListCard {
                MochiListRow(
                    title = "清空备份记录",
                    subtitle = "清空后将重新复制全部文件",
                    leading = { MochiIonicon("trash-outline") },
                    destructive = true,
                    enabled = state.mediaProg == null,
                    onClick = { confirmReset = true },
                )
            }
        }
        item {
            Text(
                "免 root 模式以文件大小与修改时间判断是否变化，仅复制新增或已修改的文件。清空记录后，下次将重新复制全部文件。",
                Modifier.padding(horizontal = 22.dp, vertical = 4.dp),
                style = MochiTheme.textStyles.footnote,
                color = LocalContentColor.current.copy(alpha = 0.55f),
            )
        }
        item {
            androidx.compose.foundation.layout.Spacer(
                Modifier.height(100.dp),
            )
        }
    }
    MochiDialog(
        visible = confirmReset,
        onDismissRequest = { confirmReset = false },
        title = "清空备份记录？",
        message = "硬盘里已经复制的文件不会被删除，但机备备会忘记哪些文件已经备份。下次备份将重新扫描并复制全部媒体。",
        icon = { MochiIonicon("trash-outline") },
        actions = persistentListOf(
            MochiDialogAction(
                "取消",
                role = MochiDialogActionRole.Cancel,
                onClick = { confirmReset = false },
            ),
            MochiDialogAction(
                "清空记录",
                role = MochiDialogActionRole.Destructive,
                onClick = {
                    confirmReset = false
                    state.resetIndex()
                },
            ),
        ),
    )
}

@Composable
fun MediaEmptySnaps() {
    MochiEmptyState(
        title = "免 root 模式不提供快照",
        message = "快照与链式还原需 root 权限。该模式按文件增量复制，不支持回滚。",
        icon = { MochiIonicon("information-circle-outline", size = 34.dp) },
    )
}
