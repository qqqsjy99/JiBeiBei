package dev.op15.control.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import dev.op15.control.data.SnapDetail
import ui.feice.mochi.basic.MochiButton
import ui.feice.mochi.basic.Text
import ui.feice.mochi.icons.MochiIonicon
import ui.feice.mochi.list.MochiListCard
import ui.feice.mochi.list.MochiListRow
import ui.feice.mochi.theme.MochiTheme

internal fun changeActionTitle(action: String): String = when (action) {
    "added" -> "新增内容"
    "updated" -> "更新内容"
    "deleted" -> "不再收录"
    else -> "本次变化"
}

internal fun appSnapshotNote(detail: SnapDetail, pkg: String): String =
    detail.appStates.filter { it.pkg == pkg && it.retained }.joinToString("；") {
        val kind = when (it.kind) {
            "userde", "userde_u999" -> "开机后设备数据"
            "wechat_external", "wechat_external_u999" -> "微信共享存储数据"
            "appdata_u999" -> "双开微信应用数据"
            else -> "应用数据"
        }
        val source = it.source.takeIf { id -> id.isNotBlank() && id != "-" }
        val saved = if (it.count > 0) "保留旧版" + (source?.let { id -> "（${fmtSnapId(id)}）" } ?: "（日期未记录）")
            else "无已保存版本"
        val reason = when (it.status) {
            "pack_failed" -> "动态文件在打包时持续变化，本次未取得完整副本"
            "partial" -> "部分动态文件未稳定，稳定文件已保存"
            "unreadable" -> "本次无法读取应用数据目录"
            "retained_failed" -> "再次尝试仍失败，本次沿用旧版本"
            else -> "本次未选择更新"
        }
        "$kind：$reason；$saved"
    }

@Composable
internal fun SnapshotChangesBody(
    detail: SnapDetail,
    route: List<String>,
    onOpen: (String) -> Unit,
    onPageChange: () -> Unit = {},
) {
    if (!detail.changesAvailable) {
        ChangeNote("未能读取变化记录，请检查硬盘连接后重新打开。旧备份的变化会只读计算，不修改历史数据。")
        return
    }
    if (route.isEmpty()) {
        ChangeNote("与前一个时间点的已保存内容比较。首次备份记为新增；软件按文件变化统计，不推算聊天条数。")
        MochiListCard {
            listOf("added", "updated", "deleted").forEach { action ->
                val n = detail.changes.filter { it.action == action }.sumOf { it.count }
                MochiListRow(changeActionTitle(action),
                    subtitle = when (action) {
                        "added" -> "新保存的文件和安装包"
                        "updated" -> "已有记录的内容发生变化"
                        else -> "源端移除或排除导致的清单减少，不含打包失败项"
                    },
                    leading = { MochiIonicon(when (action) {
                        "added" -> "add-circle-outline"
                        "updated" -> "sync-outline"
                        else -> "remove-circle-outline"
                    }) },
                    trailing = { RowValue("${fmtNum(n)} 项") }, chevron = n > 0,
                    onClick = if (n > 0) ({ onOpen(action) }) else null)
            }
        }
        ChangeNote("“不再收录”只表示备份清单的变化，不会主动删除手机上的文件。未更新的软件请回概览单独查看。")
        return
    }
    val action = route[0]
    val groups = detail.changes.filter { it.action == action }
    if (route.size == 1) {
        var page by remember(detail.id, action) { mutableIntStateOf(0) }
        val shown = groups.drop(page * 50).take(50)
        MochiListCard {
            shown.forEach { group ->
                val title = if (group.kind == "sdcard") {
                    if (group.key == "@root") "根目录文件" else group.key
                } else appLabel(group.key)
                MochiListRow(title, subtitle = "${changeKindTitle(group.kind)} · ${fmtNum(group.count)} 项",
                    leading = {
                        if (group.kind == "sdcard") MochiIonicon("folder-outline") else AppIcon(group.key)
                    },
                    trailing = { RowValue(fmtBytes(group.bytes)) }, chevron = true,
                    onClick = { onOpen("${group.kind}:${group.key}") })
            }
        }
        if (page > 0) MochiButton(onClick = { page--; onPageChange() }) { Text("上一页") }
        if ((page + 1) * 50 < groups.size) MochiButton(onClick = { page++; onPageChange() }) { Text("下一页") }
        if (groups.size > 50) {
            ChangeNote("第 ${page + 1} 页，共 ${(groups.size + 49) / 50} 页。软件数据按登录后应用数据与开机后设备数据分别列出。")
        }
        return
    }
    val kind = route[1].substringBefore(':')
    val key = route[1].substringAfter(':')
    val group = groups.find { it.kind == kind && it.key == key }
    val entries = detail.changeEntries.filter { it.action == action && it.kind == kind && it.key == key }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        ChangeNote("${changeKindTitle(kind)} · ${changeActionTitle(action)}，共 ${fmtNum(group?.count ?: 0)} 项")
        MochiListCard {
            entries.forEach { entry ->
                MochiListRow(entry.path.substringAfterLast('/'),
                    subtitle = entry.path.substringBeforeLast('/', "").ifBlank { null },
                    leading = { MochiIonicon(if (kind == "apks") "cube-outline" else "document-outline") },
                    trailing = { RowValue(fmtBytes(entry.bytes)) })
            }
        }
        if ((group?.count ?: 0) > entries.size) ChangeNote("为保持浏览流畅，此组显示前 ${entries.size} 项；计数和容量包含此组全部变化。")
    }
}

private fun changeKindTitle(kind: String): String = when {
    kind == "sdcard" -> "相册与文件"
    kind == "appdata" -> "登录后应用数据"
    kind.startsWith("appdata_u") -> "双开微信登录后应用数据"
    kind == "userde" -> "开机后设备数据"
    kind.startsWith("userde_u") -> "双开微信开机后设备数据"
    kind == "wechat_external" -> "微信共享存储数据"
    kind.startsWith("wechat_external_u") -> "双开微信共享存储数据"
    kind == "apks" -> "安装包"
    else -> kind
}

@Composable
private fun ChangeNote(text: String) {
    Text(text, Modifier.padding(horizontal = 4.dp), style = MochiTheme.textStyles.footnote,
        color = MochiTheme.colorScheme.onSurfaceVariant)
}
