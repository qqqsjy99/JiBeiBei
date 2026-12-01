package dev.op15.control.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.BasicText
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.produceState
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.collections.immutable.persistentListOf
import kotlinx.coroutines.delay
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import dev.op15.control.data.BackupCapacity
import dev.op15.control.data.DiskRec
import dev.op15.control.data.SnapDetail
import dev.op15.control.data.SnapDetailReader
import dev.op15.control.data.RestoreSafetyPoint
import ui.feice.mochi.basic.MochiBarIconButton
import ui.feice.mochi.basic.MochiButton
import ui.feice.mochi.basic.MochiButtonStyle
import ui.feice.mochi.basic.MochiDialog
import ui.feice.mochi.basic.MochiDialogAction
import ui.feice.mochi.basic.MochiDialogActionRole
import ui.feice.mochi.basic.MochiEmptyState
import ui.feice.mochi.basic.MochiProgressRing
import ui.feice.mochi.basic.MochiStepper
import ui.feice.mochi.basic.MochiSheet
import ui.feice.mochi.basic.MochiSheetDetent
import ui.feice.mochi.basic.MochiSheetHeader
import ui.feice.mochi.basic.MochiSheetScaffold
import ui.feice.mochi.basic.rememberMochiSheetState
import ui.feice.mochi.basic.MochiSwitch
import ui.feice.mochi.basic.Text
import ui.feice.mochi.basic.MochiSegmentedControl
import ui.feice.mochi.list.MochiListSection
import ui.feice.mochi.effect.content.MochiBlurText
import ui.feice.mochi.icons.MochiIonicon
import ui.feice.mochi.list.MochiListCard
import ui.feice.mochi.list.MochiListRow
import ui.feice.mochi.list.MochiListStatusChip
import ui.feice.mochi.navigation.MochiLazyLargeTitleScaffold
import ui.feice.mochi.theme.LocalContentColor
import ui.feice.mochi.theme.MochiTheme

/* ------------------------------------------------------------------ 首页 */

@Composable
fun HomePage(state: AppState, onOpenLog: () -> Unit, onOpenContents: () -> Unit) {
    val connected = !state.info["disk"].isNullOrBlank()
    val busy = state.busy
    val offlineDisk = state.disks.firstOrNull().takeIf { !connected }
    val lastSnapshot = if (connected) {
        state.info["lastsnap"].orEmpty().takeIf { it.isNotBlank() }
    } else {
        offlineDisk?.lastSnap?.takeIf { it.isNotBlank() }
    }
    val snapshotCount = if (connected) {
        state.info["snapcount"]?.toIntOrNull()
    } else {
        offlineDisk?.snaps
    }
    val lastCovered = if (connected) {
        state.info["lastcovered"]?.toLongOrNull()?.takeIf { it > 0 }
    } else null

    MochiLazyLargeTitleScaffold(
        title = "备份",
        actions = {
            MochiBarIconButton(
                onClick = { state.refreshAll() },
                navId = "home.refresh",
                contentKey = "refresh",
            ) { MochiIonicon("refresh-outline", contentDescription = "刷新") }
            MochiBarIconButton(
                onClick = onOpenLog,
                navId = "home.log",
                contentKey = "log",
            ) { MochiIonicon("document-text-outline", contentDescription = "日志") }
        },
        onRefresh = {
            state.refreshAll()
            delay(420)
        },
    ) {
        if (busy || state.progress?.running == true || state.progress?.overall == true) {
            item {
                ProgressCard(
                    state.progress,
                    state.catalog.apps.associate { it.pkg to it.label },
                    onClear = { state.clearTaskState() },
                    onCancel = { state.cancelTask() },
                    canceling = state.cancelingTask,
                )
            }
        }

        item { ActionCard(state, connected, busy) }
        item { BackupSelectionCard(state) }
        item {
            MochiListCard {
                MochiListRow(
                    if (offlineDisk != null) "上次备份内容" else "查看已备份内容",
                    subtitle = when {
                        lastSnapshot != null -> buildString {
                            append("最近保存 ${fmtSnapId(lastSnapshot)}")
                            if (connected) {
                                snapshotCount?.takeIf { it > 0 }?.let { append(" · $it 个时间点") }
                            }
                        }
                        else -> "连接硬盘后浏览相册、文件和软件"
                    },
                    leading = { MochiIonicon("albums-outline") },
                    trailing = {
                        RowValue(when {
                            connected && lastCovered != null -> fmtBytes(lastCovered)
                            offlineDisk != null -> snapshotCount?.takeIf { it > 0 }?.let { "$it 个时间点" } ?: "离线"
                            else -> "暂无"
                        })
                    },
                    chevron = connected || offlineDisk != null,
                    onClick = if (connected || offlineDisk != null) onOpenContents else null,
                )
                if (state.info["lastscanwarn"] == "1") MochiListRow("有内容未更新", subtitle = "进入已备份查看具体软件与可用旧版本", leading = { MochiIonicon("warning-outline") }, chevron = true, onClick = onOpenContents)
            }
        }
        item { Spacer(Modifier.height(100.dp)) }
    }
}

@Composable
private fun ProgressCard(
    p: dev.op15.control.data.Progress?,
    appLabels: Map<String, String>,
    onClear: () -> Unit,
    onCancel: () -> Unit,
    canceling: Boolean,
) {
    val total = p?.totalKb ?: 0L
    val done = p?.doneKb ?: 0L
    // 扫描阶段 total 还没算全（应用数据要扫两遍，第二遍扫完才知道总量），
    // 这时候按字节算出来的百分比是假的：实测会停在 99% 不动，看着像卡死。
    val checking = p?.phase == "检查备份归档"
    val scanning = p?.scanning == true
    val overall = p?.overall == true
    val terminal = overall && p?.running == false
    val known = overall || (total > 0L && !scanning)
    var confirmCancel by remember { mutableStateOf(false) }

    MochiListCard {
        Row(
            Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp, vertical = 16.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(18.dp),
        ) {
            // 总量算不出来时传 null：环会自己转，而不是假装 0%
            MochiProgressRing(
                progress = if (known) (p?.pc ?: 0) / 100f else null,
                size = 64.dp,
                strokeWidth = 6.dp,
            ) {
                if (known) {
                    // 首次全量 190GB，按 30MB/s 也要一分半才到 1%。百分比取整的话
                    // 这几分钟一直显示「0%」，看着就像卡死了 —— 没到 1% 就写「<1%」。
                    val pc = p?.pc ?: 0
                    Text(
                        if (pc == 0 && done > 0) "<1%" else "$pc%",
                        style = MochiTheme.textStyles.labelLarge,
                    )
                }
            }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                MochiBlurText(
                    text = when {
                        terminal -> when (p?.status) {
                            "done" -> "备份已完成"
                            "warning" -> if (p.pc == 100) "备份完成，有遗漏" else "备份等待确认"
                            "cancel" -> "备份已取消"
                            else -> "备份已中止"
                        }
                        p?.item?.startsWith("vault:") == true -> "保险箱视频原件"
                        overall -> "整体备份进度"
                        else -> p?.phase?.takeIf { it.isNotBlank() } ?: "正在处理"
                    },
                    style = MochiTheme.textStyles.titleSmall,
                )
                MochiBlurText(
                    text = when {
                        terminal -> when (p?.status) {
                            "done" -> "所选内容已处理完毕"
                            "warning" -> if (p.pc == 100) "部分内容未更新，请查看日志" else "请先确认备份方式后重试"
                            else -> "保留结束时进度，请查看日志"
                        }
                        p?.item?.startsWith("vault:") == true ->
                            p.phase.orEmpty().ifBlank { "正在导出可播放视频原件" }
                        overall -> p?.phase.orEmpty().ifBlank { "准备备份" }
                        checking -> "正在只读检查归档…"
                        scanning -> if (done > 0) "已处理 ${fmtKb(done)}，正在扫描…" else "正在扫描…"
                        // done 超过 total 是估算偏小，照实显示会让「已完成」比「总量」大
                        known && done > total -> "${fmtKb(done)} / 约 ${fmtKb(total)}"
                        known -> "${fmtKb(done)} / ${fmtKb(total)}"
                        else -> "已写入 ${fmtKb(done)}"
                    },
                    style = MochiTheme.textStyles.bodyMedium,
                    color = LocalContentColor.current.copy(alpha = 0.6f),
                )
                if (overall) Text(
                    if (terminal) "已写入 ${fmtKb(done)}" else if (p?.planned == true)
                        "已处理 ${fmtKb(p.processedKb)} / 约 ${fmtKb(total)}"
                    else "正在统计全部所选内容",
                    style = MochiTheme.textStyles.footnote,
                    color = LocalContentColor.current.copy(alpha = 0.6f),
                )
            }
        }

        if (!terminal) {
        MochiListRow(
            "传输速度",
            leading = { MochiIonicon("speedometer-outline") },
            trailing = { RowValue(if (checking) "只读检查" else if (scanning) "扫描中" else fmtSpeed(p?.speedKb ?: 0L)) },
        )
        MochiListRow(
            "剩余时间",
            leading = { MochiIonicon("time-outline") },
            trailing = {
                RowValue(
                    when {
                        overall && p?.planned != true -> "准备中"
                        overall && scanning -> "核对中"
                        overall && ((p?.processedKb ?: 0) >= total || p?.phase == "整理备份记录") -> "即将完成"
                        overall && (p?.etaSec ?: 0) > 0 -> fmtEta(p?.etaSec ?: 0)
                        overall -> "估算中"
                        checking || scanning -> "—"
                        known -> fmtEta(p?.etaSec ?: 0L)
                        else -> "统计中"
                    },
                )
            },
        )
        }
        val item = p?.item.orEmpty()
        if (!terminal && item.isNotBlank()) {
            val label = appLabels[item] ?: when {
                item.startsWith("vault:") -> "私密保险箱视频原件"
                item == "sdcard" -> "相册与文件"
                else -> item.substringAfterLast('/').ifBlank { item }
            }
            Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(horizontal = 20.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                MochiIonicon("document-outline", size = 16.dp, tint = MochiTheme.colorScheme.onSurfaceVariant)
                Text("正在处理 · $label", style = MochiTheme.textStyles.footnote,
                    color = MochiTheme.colorScheme.onSurfaceVariant, maxLines = 1,
                    overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis)
            }
        }
        if (terminal) {
            MochiListRow(
                "清除上次任务提示",
                subtitle = "只清除此卡片与中断扫描临时状态，保留日志、备份和筛选",
                leading = { MochiIonicon("close-circle-outline") },
                chevron = true,
                onClick = onClear,
            )
        } else {
            MochiListRow(
                if (canceling) "正在安全取消…" else "取消本次任务",
                subtitle = "已提交的快照和已有备份会保留",
                leading = { MochiIonicon("stop-circle-outline") },
                trailing = if (canceling) {
                    { MochiProgressRing(progress = null, size = 20.dp) }
                } else null,
                destructive = !canceling,
                chevron = !canceling,
                enabled = !canceling,
                onClick = if (canceling) null else ({ confirmCancel = true }),
            )
        }
    }
    MochiDialog(
        visible = confirmCancel,
        onDismissRequest = { confirmCancel = false },
        title = "取消当前任务？",
        message = "已提交的旧快照不会删除。任务会先停止当前读写，再清理这次尚未提交的临时快照与扫描进度。",
        actions = persistentListOf(
            MochiDialogAction("继续任务", role = MochiDialogActionRole.Cancel, onClick = { confirmCancel = false }),
            MochiDialogAction("安全取消", role = MochiDialogActionRole.Destructive, onClick = {
                confirmCancel = false
                onCancel()
            }),
        ),
    )
}

@Composable
private fun ActionCard(state: AppState, connected: Boolean, busy: Boolean) {
    val offlineDisk = state.disks.firstOrNull().takeIf { !connected }
    val offlineCapacity = state.historicalCapacity?.takeIf { it.vid == offlineDisk?.vid }
    val enabled = connected && !busy && !state.selectionSaving && !state.catalogLoading && state.catalogError.isBlank()
    val vaultSelected = state.cfg["BACKUP_VAULT_VIDEO_ORIGINALS"] != "0"
    val ordinaryLatest = state.capacity?.pendingItems == 0L && !state.capacityCached && !state.capacityLoading
    val vaultLatest = !vaultSelected || state.vaultPlan.allExported
    val latestChecked = ordinaryLatest && vaultLatest
    val hint = when {
        busy -> "任务进度显示在上方，完成后可查看已备份内容"
        !connected -> "连接移动硬盘后，即可备份所选内容"
        state.selectionSaving -> "正在保存备份范围，请稍候"
        state.catalogLoading -> "正在读取备份范围，请稍候"
        state.catalogError.isNotBlank() -> "备份范围读取失败，请在下方重试后核对选择"
        latestChecked -> "已是最新，所选内容与硬盘记录一致"
        vaultSelected -> "普通快照与已勾选保险箱视频会连续完成，无需再点第二次"
        else -> "只保存变化，已有内容自动复用"
    }
    val buttonLabel = when {
        busy -> "任务进行中"
        !connected -> "等待连接硬盘"
        state.selectionSaving -> "正在保存选择…"
        state.catalogLoading -> "正在读取范围…"
        state.catalogError.isNotBlank() -> "请先核对备份范围"
        latestChecked -> "已是最新 · 检查变化"
        else -> "开始备份所选内容"
    }
    val liveFree = state.progress?.diskFreeKb?.takeIf { busy && it > 0 }
    MochiListCard {
        MochiListRow(
            title = if (offlineDisk != null) "上次使用的硬盘" else "目标硬盘",
            subtitle = when {
                connected -> state.info["disklabel"].orEmpty().ifBlank {
                    state.info["diskv"].orEmpty().ifBlank { "移动硬盘" }
                }
                offlineDisk != null -> "${offlineDisk.label.ifBlank { offlineDisk.vid }} · 未连接"
                else -> "尚未连接"
            },
            leading = { MochiIonicon("server-outline") },
            trailing = {
                RowValue(
                    if (!connected) if (offlineDisk != null) "离线" else "未连接"
                    else liveFree?.let { "可用 ${fmtKb(it)}" }
                        ?: "可用 ${hsizeOf(state.info["diskfree"].orEmpty())}"
                )
            },
        )
        if (connected) BackupCapacityOverview(state, busy)
        else if (offlineDisk != null) OfflineDiskOverview(
            disk = offlineDisk,
            capacity = offlineCapacity,
            autoBackup = state.cfg["AUTO_BACKUP"] != "0",
        )
        else NoDiskOverview()
        if (busy) Spacer(Modifier.height(18.dp))
        else Column(
            Modifier.fillMaxWidth().padding(start = 18.dp, top = 12.dp, end = 18.dp, bottom = 18.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            if ((!connected && offlineDisk == null) || state.selectionSaving || state.catalogLoading || state.catalogError.isNotBlank()) {
                Text(hint, style = MochiTheme.textStyles.footnote, color = MochiTheme.colorScheme.onSurfaceVariant)
            }
            MochiButton(onClick = { state.backup(false) }, enabled = enabled,
                modifier = Modifier.fillMaxWidth(), style = MochiButtonStyle.Filled) {
                if (state.catalogLoading || state.selectionSaving) MochiProgressRing(progress = null, size = 20.dp)
                else MochiIonicon(
                    if (busy) "time-outline" else if (connected) "cloud-upload-outline" else "cloud-offline-outline"
                )
                Text(buttonLabel, Modifier.padding(start = 8.dp))
            }
        }
    }
}

@Composable
private fun OfflineDiskOverview(disk: DiskRec, capacity: BackupCapacity?, autoBackup: Boolean) {
    val savedColor = androidx.compose.ui.graphics.Color(if (MochiTheme.colorScheme.isDark) 0xFF60A5FA else 0xFF2563EB)
    val pendingColor = androidx.compose.ui.graphics.Color(if (MochiTheme.colorScheme.isDark) 0xFFFBBF24 else 0xFFF59E0B)
    val selected = capacity?.selectedKb
    val matched = capacity?.matchedKb
    val pending = capacity?.pendingKb
    val writeFraction = if (selected != null && selected > 0 && pending != null) {
        (pending.toDouble() / selected.toDouble()).coerceIn(0.0, 1.0).toFloat()
    } else null
    val checked = capacity?.let {
        val date = java.util.Date(it.checkedAt * 1000)
        val today = java.text.SimpleDateFormat("yyyyMMdd", java.util.Locale.CHINA)
        java.text.SimpleDateFormat(
            if (today.format(date) == today.format(java.util.Date())) "HH:mm" else "MM-dd HH:mm",
            java.util.Locale.CHINA,
        ).format(date)
    }

    Column(Modifier.fillMaxWidth().padding(horizontal = 18.dp).padding(top = 14.dp)) {
        if (capacity != null) {
            Row(
                Modifier.fillMaxWidth().padding(bottom = 14.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                CapacityMetric("上次选中", selected, null, Modifier.weight(1f))
                CapacityMetric("上次已备份", matched, savedColor, Modifier.weight(1f))
                CapacityMetric("上次待写", pending, pendingColor, Modifier.weight(1f))
            }
            Box(
                Modifier.fillMaxWidth().height(10.dp).clip(RoundedCornerShape(5.dp))
                    .background(MochiTheme.colorScheme.surfaceVariant),
            ) {
                Row(Modifier.fillMaxWidth()) {
                    if (writeFraction != null) {
                        if (writeFraction < 1f) {
                            Box(Modifier.weight(1f - writeFraction).height(10.dp).background(savedColor))
                        }
                        if (writeFraction > 0f) {
                            Box(Modifier.weight(writeFraction).height(10.dp).background(pendingColor))
                        }
                    }
                }
            }
        } else {
            Row(
                Modifier.fillMaxWidth().padding(bottom = 14.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                MochiIonicon("time-outline", tint = MochiTheme.colorScheme.onSurfaceVariant)
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(disk.lastTime.ifBlank { fmtSnapId(disk.lastSnap) }, style = MochiTheme.textStyles.bodyMedium)
                    Text(
                        "上次写入 ${fmtKb(disk.lastKb)} · ${disk.snaps} 个时间点",
                        style = MochiTheme.textStyles.footnote,
                        color = MochiTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
        Row(
            Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            MochiIonicon(
                if (autoBackup) "refresh-outline" else "hand-left-outline",
                size = 18.dp,
                tint = MochiTheme.colorScheme.primary,
            )
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Text(
                    if (autoBackup) "重新接入后自动核对" else "重新接入后需手动开始",
                    style = MochiTheme.textStyles.footnote,
                )
                Text(
                    capacity?.let { "${checked ?: fmtSnapId(disk.lastSnap)} 历史摘要 · 手机状态可能已变化" }
                        ?: "保留上次备份摘要；连接硬盘后重新读取变化",
                    style = MochiTheme.textStyles.footnote,
                    color = MochiTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

@Composable
private fun NoDiskOverview() {
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 16.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        MochiIonicon("cloud-offline-outline", tint = MochiTheme.colorScheme.onSurfaceVariant)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text("连接硬盘即可开始", style = MochiTheme.textStyles.bodyMedium)
            Text(
                "接入后先只读核对当前选择，确认可用空间，再只写入变化内容。",
                style = MochiTheme.textStyles.footnote,
                color = MochiTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

/** The track partitions selected source bytes, never disk usage or task progress. */
@Composable
private fun BackupCapacityOverview(state: AppState, busy: Boolean) {
    var details by remember { mutableStateOf(false) }
    val plan = state.capacity
    val active = state.progress?.takeIf { busy && it.overall && it.planned }
    val selected = active?.selectedKb ?: plan?.selectedKb
    val matched = active?.matchedKb ?: plan?.matchedKb
    val pending = active?.pendingKb ?: plan?.pendingKb
    val rebuild = active?.storageRebuild ?: (plan?.storageRebuild == true)
    // During storage maintenance old matching bytes also need writing: do not add them twice.
    val writeFraction = if (selected != null && selected > 0 && pending != null)
        (pending.toDouble() / selected.toDouble()).coerceIn(0.0, 1.0).toFloat() else null
    val savedColor = androidx.compose.ui.graphics.Color(if (MochiTheme.colorScheme.isDark) 0xFF60A5FA else 0xFF2563EB)
    val pendingColor = androidx.compose.ui.graphics.Color(if (MochiTheme.colorScheme.isDark) 0xFFFBBF24 else 0xFFF59E0B)
    val checkedTime = plan?.let {
        val day = java.text.SimpleDateFormat("yyyyMMdd", java.util.Locale.CHINA)
        val date = java.util.Date(it.checkedAt * 1000)
        java.text.SimpleDateFormat(if (day.format(date) == day.format(java.util.Date())) "HH:mm" else "MM-dd HH:mm", java.util.Locale.CHINA).format(date)
    }
    val muted = MochiTheme.colorScheme.onSurfaceVariant
    val status = when {
        busy && active == null -> if (plan != null) "上次 $checkedTime · 备份准备中" else "备份准备中 · 正在扫描所选内容"
        active != null -> if (rebuild) "本次范围 · 需重新写入" else "本次备份范围"
        state.capacityCached && state.capacityLoading -> "上次 $checkedTime · 正在更新"
        state.capacityCached && state.capacityError.isNotBlank() -> "上次 $checkedTime · " +
            if (state.capacityError.contains("超时") || state.capacityError.contains("时限")) "核对超时" else "核对失败"
        state.capacityCached -> "上次 $checkedTime · 历史统计"
        state.capacityLoading -> "首次核对 · 最长1分钟"
        state.capacityError.isNotBlank() -> if (state.capacityError.contains("超时")) "核对超时，请重试" else "容量核对失败，请重试"
        plan != null -> java.text.SimpleDateFormat("HH:mm", java.util.Locale.CHINA)
            .format(java.util.Date(plan.checkedAt * 1000)) + if (rebuild) " 核对 · 需重新写入" else " 已核对 · 只备份变化"
        else -> "尚未核对容量"
    }
    val savedLabel = if (rebuild) "可复用" else "已备份"
    val reusable = if (rebuild && selected != null && pending != null)
        (selected - pending.coerceIn(0, selected)).coerceAtLeast(0) else matched
    Column(Modifier.fillMaxWidth().clickable(onClickLabel = "查看容量说明") { details = true }
        .padding(horizontal = 18.dp).padding(top = 14.dp)) {
        Row(Modifier.fillMaxWidth().padding(bottom = 14.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            CapacityMetric("已勾选", selected, null, Modifier.weight(1f))
            CapacityMetric(savedLabel, reusable, savedColor, Modifier.weight(1f))
            CapacityMetric("待备份", pending, pendingColor, Modifier.weight(1f))
        }
        Box(Modifier.fillMaxWidth().height(10.dp).clip(RoundedCornerShape(5.dp))
            .background(MochiTheme.colorScheme.surfaceVariant)
            .semantics {
                contentDescription = if (writeFraction == null) "所选容量尚未核对或为空" else
                    "${if (state.capacityCached) "上次核对：" else ""}可复用约${String.format(java.util.Locale.CHINA, "%.1f", (1 - writeFraction) * 100)}%，待备份约${String.format(java.util.Locale.CHINA, "%.1f", writeFraction * 100)}%"
            }) {
            Row(Modifier.fillMaxWidth()) {
                if (writeFraction != null) {
                    if (writeFraction < 1f) Box(Modifier.weight(1f - writeFraction).height(10.dp).background(savedColor))
                    if (writeFraction > 0f) Box(Modifier.weight(writeFraction).height(10.dp).background(pendingColor))
                }
            }
            // Keep very small pending portions visible; exact amounts stay in the labels.
            if (writeFraction != null && writeFraction > 0f && writeFraction < .01f) {
                Box(Modifier.align(Alignment.CenterEnd).width(3.dp).height(10.dp).background(pendingColor))
            }
        }
        // Keep the status centered between the capacity track and the card divider.
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(status, Modifier.weight(1f), style = MochiTheme.textStyles.footnote, color = muted)
            Text("容量说明", style = MochiTheme.textStyles.footnote, color = muted)
            MochiIonicon("chevron-forward-outline", size = 14.dp, tint = muted)
        }
    }
    MochiDialog(
        visible = details, onDismissRequest = { details = false }, title = "容量统计说明",
        message = (if (state.capacityCached) "上次 $checkedTime 的历史统计（当时的备份记录），${if (state.capacityLoading) "正在后台更新" else "新结果尚未取得"}。\n\n" else "") +
            "整条代表已勾选总量：蓝色已备份，橙色待备份。极小待备份量用端点标记，准确容量看数字。\n\n" +
            (if (rebuild) "存储维护需重新写入；匹配旧记录 ${matched?.let { fmtKb(it) } ?: "—"}，可复用量已扣除重写部分。\n\n" else "") +
            "已备份按文件大小和修改时间匹配，不等于归档完整性校验。以已选范围为准，微信统计包含主微信和双开微信；外部微信记录与未选历史内容请到“已备份”查看。\n\n" +
            (state.capacityError.takeIf { it.isNotBlank() } ?: if (active != null) "这里显示本次备份开始前核对的范围与容量，备份过程中保持不变；上方显示实时整体进度。" else "下拉页面可更新统计；首次或范围变化后需完整核对，最长等待1分钟。"),
        actions = persistentListOf(
            MochiDialogAction("关闭", role = MochiDialogActionRole.Cancel, onClick = { details = false }),
            MochiDialogAction(if (state.capacityLoading) "更新中…" else "重新核对", enabled = !busy && !state.capacityLoading,
                onClick = { details = false; state.refreshCapacity(force = true) }),
        ),
    )
}

@Composable
private fun CapacityMetric(label: String, kb: Long?, color: androidx.compose.ui.graphics.Color?, modifier: Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            if (color != null) Box(Modifier.size(6.dp).clip(RoundedCornerShape(3.dp)).background(color))
            Text(label, style = MochiTheme.textStyles.footnote, color = MochiTheme.colorScheme.onSurfaceVariant)
        }
        Text(kb?.let { fmtKb(it) } ?: "—", style = MochiTheme.textStyles.titleMedium)
    }
}

/* ------------------------------------------------------------------ 快照 */

@Composable
fun SnapshotsPage(state: AppState, hasMediaPerm: Boolean, onAskMediaPerm: () -> Unit) {
    var view by remember { mutableIntStateOf(0) }
    var initialPath by remember { mutableStateOf(emptyList<String>()) }
    var retry by remember { mutableIntStateOf(0) }
    val disk = state.info["disk"].orEmpty()
    val latestId = state.snaps.firstOrNull()?.id.orEmpty()
    val snapRoot = "$disk/${state.info["snapname"].orEmpty().ifBlank { "OP15Backup" }}/snapshots"
    val overviewKey = "${state.info["diskv"].orEmpty()}-$latestId"
    val readyOverview = SnapDetailReader.peek(snapRoot, latestId, overviewKey)?.let { Result.success(it) }
    val overview by produceState<Result<SnapDetail>?>(readyOverview, snapRoot, overviewKey, retry) {
        value = readyOverview
        if (disk.isNotBlank() && latestId.isNotBlank()) value = runCatching {
            withContext(Dispatchers.IO) {
                SnapDetailReader.read(snapRoot, latestId, overviewKey, includeChanges = false)
            }
        }.also { it.exceptionOrNull()?.let { error -> if (error is kotlinx.coroutines.CancellationException) throw error } }
    }
    var pendingRestore by remember { mutableStateOf<String?>(null) }
    var pendingRestoreApp by remember { mutableStateOf<String?>(null) }
    var pendingDelete by remember { mutableStateOf<String?>(null) }
    var pendingRollback by remember { mutableStateOf<RestoreSafetyPoint?>(null) }
    // 默认全高：内容比 Medium 高，开一半会把「还原」按钮切在外面点不到
    val sheet = rememberMochiSheetState(initial = MochiSheetDetent.Large)
    LaunchedEffect(state.info["diskv"]) {
        if (!state.info["disk"].isNullOrBlank()) state.loadRestoreSafetyPoints()
    }

    MochiLazyLargeTitleScaffold(
        title = "已备份",
        actions = {
            MochiBarIconButton(
                onClick = { state.refreshAll() },
                navId = "snap.refresh",
                contentKey = "refresh",
            ) { MochiIonicon("refresh-outline", contentDescription = "刷新") }
        },
        onRefresh = {
            state.refreshAll()
            delay(420)
        },
    ) {
        item { MochiSegmentedControl(view, { view = it }, persistentListOf("内容总览", "时间记录"), Modifier.fillMaxWidth()) }
        if (view == 0) {
            if (latestId.isNotBlank() && disk.isNotBlank()) item {
                MochiListCard {
                    MochiListRow("已保存内容", subtitle = "${state.info["disklabel"].orEmpty().ifBlank { "移动硬盘" }} · ${fmtSnapId(latestId)}",
                        leading = { MochiIonicon("arrow-undo-outline") },
                        trailing = { RowValue(state.snaps.firstOrNull()?.coveredBytes?.let { fmtBytes(it) } ?: "") })
                    Column(Modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 14.dp)) {
                        MochiButton(onClick = {
                            pendingRestore = latestId
                            pendingRestoreApp = null
                            state.loadRestorePlan(latestId)
                        }, enabled = !state.busy, modifier = Modifier.fillMaxWidth(), style = MochiButtonStyle.Filled) {
                            MochiIonicon("arrow-undo-outline")
                            Text(if (state.busy) "任务进行中" else "一键还原", Modifier.padding(start = 8.dp))
                        }
                    }
                }
            }
            if (state.restoreSafetyPoints.isNotEmpty() || state.restoreSafetyError.isNotBlank()) item {
                MochiListCard {
                    val safety = state.restoreSafetyPoints.maxByOrNull { it.time }
                    MochiListRow(
                        "回滚到还原前状态",
                        subtitle = when {
                            state.restoreSafetyError.isNotBlank() -> state.restoreSafetyError
                            safety != null -> "${safety.time} · 保护 ${fmtBytes(safety.bytes)} · 回滚会覆盖当前同名数据"
                            else -> "尚未建立恢复前保护点"
                        },
                        leading = { MochiIonicon("shield-checkmark-outline") },
                        trailing = { RowValue(if (safety == null) "暂无" else "回滚") },
                        chevron = safety != null && !state.busy,
                        enabled = safety != null && !state.busy,
                        onClick = if (safety != null && !state.busy) ({ pendingRollback = safety }) else null,
                    )
                    if (state.restoreSafetyPoints.size > 1) MochiListRow(
                        "历史保护点",
                        subtitle = "${state.restoreSafetyPoints.size} 个 · 默认使用最近一个",
                        leading = { MochiIonicon("time-outline") },
                    )
                }
            }
            item {
                SavedContentOverview(state, overview, onRetry = { retry++ }, onOpen = { route ->
                    initialPath = route
                    state.loadSnapDetail(latestId)
                    sheet.show()
                }, onHistory = { view = 1 })
            }
        } else {
        item {
            Text("选择时间点查看当时的全部内容、变化或执行还原。", style = MochiTheme.textStyles.footnote,
                color = MochiTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(horizontal = 16.dp))
        }
        if (state.snaps.isEmpty()) {
            if (disk.isBlank() && state.disks.isNotEmpty()) item {
                MochiListCard {
                    state.disks.forEach { d ->
                        MochiListRow(
                            d.label.ifBlank { d.vid },
                            subtitle = "最近 ${d.lastTime.ifBlank { fmtSnapId(d.lastSnap) }} · 内容保存在对应硬盘",
                            leading = { MochiIonicon("disc-outline") },
                            trailing = { RowValue("${d.snaps} 个") },
                        )
                    }
                }
            } else item {
                MochiEmptyState(
                    title = if (disk.isBlank()) "当前未连接硬盘" else "这块硬盘暂无快照",
                    message = if (disk.isBlank()) {
                        "完成备份后，即使硬盘离线，这里也会保留最近时间点摘要。"
                    } else {
                        "在备份页选择内容并开始备份后，这里会显示时间点。"
                    },
                    icon = { MochiIonicon("albums-outline", size = 34.dp) },
                )
            }
        } else {
            item {
                MochiListCard {
                    state.snaps.forEach { s ->
                        MochiListRow(
                            title = fmtSnapId(s.id),
                            // 展示逻辑内容容量；实际写入是另一种口径，留在详情里。
                            subtitle = buildString {
                                append(s.coveredBytes?.let { "已保存内容 ${fmtBytes(it)}" } ?: "点开查看已保存内容")
                                if (s.changesAdded != null) {
                                    append(" · 新增 ${fmtNum(s.changesAdded)}，更新 ${fmtNum(s.changesUpdated ?: 0)}")
                                    append("，移除 ${fmtNum(s.changesDeleted ?: 0)}")
                                }
                                if (s.healthMessage.isNotBlank()) append(" · ${s.healthMessage}")
                            },
                            leading = { MochiIonicon("time-outline") },
                            chevron = true,
                            status = {
                                val warning = !s.recoverable || s.healthStatus in setOf("warn", "error") || s.scanStatus == "有遗漏"
                                MochiListStatusChip(
                                    text = when {
                                        !s.recoverable -> "不可恢复"
                                        s.healthStatus == "error" -> "检查失败"
                                        s.healthStatus == "warn" -> "可恢复 · 有遗漏"
                                        s.healthStatus == "unverified" -> "待深度检查"
                                        s.healthStatus == "ok" -> "可恢复"
                                        s.scanStatus == "范围有限" -> "可恢复 · 所选范围"
                                        else -> "待检查"
                                    },
                                    containerColor = if (warning) MochiTheme.colorScheme.errorContainer
                                    else MochiTheme.colorScheme.primary,
                                    contentColor = if (warning) MochiTheme.colorScheme.onErrorContainer
                                    else MochiTheme.colorScheme.onPrimary,
                                )
                            },
                            onClick = {
                                initialPath = emptyList()
                                state.loadSnapDetail(s.id)
                                sheet.show()
                            },
                        )
                    }
                }
            }
            item {
                val kept = prettySize(state.info["snapsize"].orEmpty())
                Text(
                    "每条记录展示该时间点已保存的内容，打开后可查看全部内容和本次变化。" +
                        "硬盘实际占用 $kept；不同时间点会复用相同数据，各条内容容量不能相加。",
                    Modifier.padding(horizontal = 22.dp, vertical = 4.dp),
                    style = MochiTheme.textStyles.footnote,
                    color = LocalContentColor.current.copy(alpha = 0.55f),
                )
            }
        }
        }
        if (view == 1 && state.snaps.isNotEmpty() && state.disks.any { it.vid != state.info["diskv"] }) item {
            MochiListSection(header = "其他硬盘的记录", footer = "内容保存在对应硬盘，连接后可浏览。") {
                state.disks.filter { it.vid != state.info["diskv"] }.forEach { d ->
                    MochiListRow(d.label, subtitle = "${d.snaps} 个时间点 · ${d.lastTime}", leading = { MochiIonicon("disc-outline") }, trailing = { RowValue("未连接") })
                }
            }
        }
        item { Spacer(Modifier.height(100.dp)) }
    }

    SnapDetailSheet(
        state = sheet,
        detail = state.snapDetail,
        initialPath = initialPath,
        busy = state.busy,
        changesLoading = state.changesLoading,
        changesError = state.changesError,
        onLoadChanges = { state.loadSnapChanges() },
        loading = state.snapDetailLoading,
        error = state.snapDetailError,
        hasMediaPerm = hasMediaPerm,
        onAskMediaPerm = onAskMediaPerm,
        onDismiss = {
            sheet.hide()
            state.clearSnapDetail()
        },
        onRestore = { id ->
            sheet.hide()
            state.clearSnapDetail()
            pendingRestore = id
            pendingRestoreApp = null
            state.loadRestorePlan(id)
        },
        onRestoreApp = { id, pkg ->
            sheet.hide()
            state.clearSnapDetail()
            pendingRestore = id
            pendingRestoreApp = pkg
            state.loadRestorePlan(id, pkg)
        },
        onMessage = { state.flash = it },
        onExportMedia = { state.exportMediaOriginals(it) },
        exportingMedia = state.exportingMediaOriginals,
        onDelete = { id ->
            sheet.hide()
            state.clearSnapDetail()
            pendingDelete = id
        },
    )

    val victim = pendingDelete
    MochiDialog(
        visible = victim != null,
        onDismissRequest = { pendingDelete = null },
        title = "删除这个快照？",
        message = victim?.let {
            "${fmtSnapId(it)} 会从硬盘上删除，释放的空间无法再还原。" +
                "若其他时间点仍需使用其中的数据，系统会阻止删除，保护后续恢复。"
        },
        icon = { MochiIonicon("trash-outline") },
        actions = persistentListOf(
            MochiDialogAction("取消", role = MochiDialogActionRole.Cancel, onClick = { pendingDelete = null }),
            MochiDialogAction(
                label = "删除",
                role = MochiDialogActionRole.Destructive,
                enabled = !state.busy && !state.info["disk"].isNullOrBlank(),
                onClick = {
                    if (!state.busy && !state.info["disk"].isNullOrBlank()) {
                        victim?.let { state.deleteSnap(it) }
                    }
                    pendingDelete = null
                },
            ),
        ),
    )

    val target = pendingRestore
    MochiDialog(
        visible = target != null,
        onDismissRequest = { pendingRestore = null },
        title = "确认还原备份？",
        message = target?.let {
            val plan = state.restorePlan
            val expectedKey = it + (pendingRestoreApp?.let { pkg -> ":$pkg" } ?: "")
            if (state.restorePlanDisk != state.info["diskv"] || state.info["disk"].isNullOrBlank()) {
                "硬盘已断开或变化，请关闭后重新选择。"
            } else if (state.restorePlanError.isNotBlank()) {
                state.restorePlanError
            } else if (state.restorePlanId != expectedKey || plan.isEmpty()) {
                "正在读取只读还原计划…"
            } else {
                val scope = pendingRestoreApp?.let { pkg -> "仅应用 $pkg" } ?: "此时间点已保存的文件、软件数据和安装包（含沿用的历史内容）"
                val scanWarning = if (plan["scan_warn"] == "1") "\n\n警告：该快照记录了应用数据遗漏。" else ""
                val failed = plan["failed_apps"].orEmpty().takeUnless { it.isBlank() || it == "-" }
                    ?.let { "\n有遗漏的软件：$it。可用旧版本会按链沿用，首次缺失不会自动补造。" }.orEmpty()
                "$scope 将还原至 ${fmtSnapId(it)}，所需历史数据将自动读取。" +
                    "\n覆盖范围约 ${fmtBytes(plan["covered_bytes"]?.toLongOrNull() ?: 0L)}，" +
                    "用户文件 ${plan["files"] ?: "0"} 项，应用 ${plan["apps"] ?: "0"} 个。" +
                    "\n相册与文件 ${fmtBytes(plan["sdcard_bytes"]?.toLongOrNull() ?: 0L)}，应用数据 ${fmtBytes(plan["appdata_bytes"]?.toLongOrNull() ?: 0L)}，微信共享存储 ${fmtBytes(plan["wechat_external_bytes"]?.toLongOrNull() ?: 0L)}。" +
                    "\n确认后先在硬盘建立恢复前保护点；保护点失败时不会改动手机。默认不按删除记录清理其他现存文件。机备备会将主微信和双开微信各自的四个文件范围直接写回。" +
                    scanWarning + failed
            }
        },
        icon = { MochiIonicon("arrow-undo-outline") },
        actions = persistentListOf(
            MochiDialogAction("取消", role = MochiDialogActionRole.Cancel, onClick = { pendingRestore = null }),
            MochiDialogAction(
                label = "确认还原",
                role = MochiDialogActionRole.Destructive,
                enabled = !state.busy && state.restorePlanDisk == state.info["diskv"] &&
                    !state.info["disk"].isNullOrBlank() && state.restorePlanError.isBlank() &&
                    state.restorePlanId == target?.let { it + (pendingRestoreApp?.let { pkg -> ":$pkg" } ?: "") } &&
                    state.restorePlan["target"] == target && state.restorePlan["baseline_archives"] == "present",
                onClick = {
                    target?.let {
                        val expectedKey = it + (pendingRestoreApp?.let { pkg -> ":$pkg" } ?: "")
                        if (state.restorePlanId != expectedKey || state.restorePlan.isEmpty()) {
                            state.flash = "还原计划尚未读取完成"
                        } else if (pendingRestoreApp != null) {
                            state.restoreApp(it, pendingRestoreApp!!)
                        } else {
                            state.restore(it)
                        }
                    }
                    pendingRestore = null
                    pendingRestoreApp = null
                },
            ),
        ),
    )

    val rollback = pendingRollback
    MochiDialog(
        visible = rollback != null,
        onDismissRequest = { pendingRollback = null },
        title = "回滚到还原前状态？",
        message = rollback?.let {
            "将使用 ${it.time} 建立的保护点覆盖当前同名文件和已安装应用数据。" +
                "保护容量约 ${fmtBytes(it.bytes)}。已安装应用不会被降级或卸载；还原后新产生而保护前不存在的普通文件会被移除。"
        },
        icon = { MochiIonicon("shield-checkmark-outline") },
        actions = persistentListOf(
            MochiDialogAction("取消", role = MochiDialogActionRole.Cancel, onClick = { pendingRollback = null }),
            MochiDialogAction(
                "开始回滚",
                role = MochiDialogActionRole.Destructive,
                enabled = !state.busy && !state.info["disk"].isNullOrBlank(),
                onClick = {
                    if (!state.busy && !state.info["disk"].isNullOrBlank()) {
                        rollback?.let { state.rollbackSafety(it.id) }
                    }
                    pendingRollback = null
                },
            ),
        ),
    )
}

/* ------------------------------------------------------------------ 日志 */

/* ------------------------------------------------------------------ 设置 */

@Composable
fun SettingsPage(
    state: AppState,
    glass: Boolean,
    media: Boolean,
    themeMode: String,
    onPickFolder: () -> Unit,
    onGlassChange: (Boolean) -> Unit,
    onThemeModeChange: (String) -> Unit,
) {
    var confirmPrune by remember { mutableStateOf(false) }
    var confirmFull by remember { mutableStateOf(false) }
    var pendingRollback by remember { mutableStateOf<RestoreSafetyPoint?>(null) }
    // 深色浅色三选一的弹层
    val themeSheet = rememberMochiSheetState(initial = MochiSheetDetent.Medium)
    val rollbackSheet = rememberMochiSheetState(initial = MochiSheetDetent.Large)
    val cfg = state.cfg
    val info = state.info
    val connected = !info["disk"].isNullOrBlank()
    val maintenanceSheet = rememberMochiSheetState(initial = MochiSheetDetent.Medium)
    val diagnosticSheet = rememberMochiSheetState(initial = MochiSheetDetent.Large)
    LaunchedEffect(state.info["diskv"]) {
        if (!media && !state.info["disk"].isNullOrBlank()) state.loadRestoreSafetyPoints()
    }

    MochiLazyLargeTitleScaffold(title = "设置") {

        item { Text("工作模式", Modifier.padding(start = 8.dp)) }
        item {
            MochiListCard {
                MochiListRow(
                    title = "免 root 模式",
                    subtitle = if (state.mediaForced) {
                        "当前只备份媒体，不读取应用内部数据"
                    } else {
                        "当前为完整模式，可读取已选择的软件数据"
                    },
                    leading = { MochiIonicon("shield-checkmark-outline") },
                    trailing = {
                        MochiSwitch(
                            checked = state.mediaForced,
                            enabled = !state.busy && !state.selectionSaving,
                            onCheckedChange = { state.useMediaMode(it) },
                        )
                    },
                )
            }
        }

        if (!media) {
            item { Text("备份策略", Modifier.padding(start = 8.dp)) }
            item {
                MochiListCard {
                    MochiListRow(
                        title = "自动备份",
                        subtitle = "接入硬盘后自动执行",
                        leading = { MochiIonicon("flash-outline") },
                        trailing = {
                            MochiSwitch(
                                checked = cfg["AUTO_BACKUP"] == "1",
                                enabled = !state.busy && !state.selectionSaving,
                                onCheckedChange = { state.setConf("AUTO_BACKUP", if (it) "1" else "0") },
                            )
                        },
                    )
                    MochiListRow(
                        title = "变化识别",
                        subtitle = "按文件大小和修改时间比较；已保存内容自动复用",
                        leading = { MochiIonicon("git-compare-outline") },
                        trailing = { RowValue("自动") },
                    )
                }
            }

            item { Text("存储与清理", Modifier.padding(start = 8.dp)) }
            item {
                MochiListCard {
                    MochiListRow(
                        title = "历史保留批次",
                        leading = { MochiIonicon("time-outline") },
                        subtitle = "按安全批次保留；每批可含多个时间点",
                        trailing = {
                            MochiStepper(
                                value = cfg["KEEP_FULL"]?.toIntOrNull() ?: 2,
                                onValueChange = { state.setConf("KEEP_FULL", it.toString()) },
                                enabled = !state.busy && !state.selectionSaving,
                                range = 1..10,
                            )
                        },
                    )
                    MochiListRow(
                        title = "清理旧快照",
                        subtitle = when {
                            !connected -> "连接对应硬盘后可清理；当前不会执行任何删除"
                            state.busy -> "任务进行中，结束后才可清理"
                            else -> "按安全依赖批次清理，不删除仍被后续时间点使用的数据"
                        },
                        leading = { MochiIonicon("trash-outline") },
                        destructive = true,
                        enabled = connected && !state.busy,
                        chevron = connected && !state.busy,
                        onClick = { confirmPrune = true },
                    )
                }
            }

            item { Text("恢复安全", Modifier.padding(start = 8.dp)) }
            item {
                MochiListCard {
                    MochiListRow(
                        title = "还原前保护点",
                        subtitle = "应用内还原会先保护当前文件与已安装应用数据；保护失败则不开始还原",
                        leading = { MochiIonicon("shield-checkmark-outline") },
                        trailing = { RowValue("强制开启") },
                    )
                    MochiListRow(
                        title = "回滚入口",
                        subtitle = when {
                            !connected -> "连接对应硬盘后可查看还原前保护点"
                            state.busy -> "任务进行中，结束后可查看保护点"
                            state.restoreSafetyPoints.isEmpty() -> "完成一次应用内还原后可在这里回滚"
                            else -> "最近保护点 ${state.restoreSafetyPoints.maxByOrNull { it.time }?.time.orEmpty()}"
                        },
                        leading = { MochiIonicon("arrow-undo-outline") },
                        trailing = { RowValue("${state.restoreSafetyPoints.size} 个") },
                        chevron = connected && !state.busy,
                        enabled = connected && !state.busy,
                        onClick = { rollbackSheet.show() },
                    )
                }
            }

            item { Text("诊断与维护", Modifier.padding(start = 8.dp)) }
            item {
                MochiListCard {
                    MochiListRow(
                        title = "检查最近快照",
                        subtitle = if (info["disk"].isNullOrBlank()) "连接硬盘后可只读扫描依赖链和 tar 归档"
                            else "只读扫描依赖链和 tar 归档",
                        leading = { MochiIonicon("shield-checkmark-outline") },
                        enabled = !state.busy && !info["disk"].isNullOrBlank(),
                        onClick = { state.verifySnapshots() },
                    )
                    MochiListRow(
                        title = "运行环境诊断",
                        subtitle = if (state.doctorResult.isBlank()) "检查 root、引擎版本、目录权限与硬盘状态" else "已生成诊断结果",
                        leading = { MochiIonicon("medical-outline") },
                        onClick = { if (state.doctorResult.isBlank()) state.runDoctor(); diagnosticSheet.show() },
                    )
                    MochiListRow(
                        title = "高级维护", subtitle = "监听进程与存储基础重建",
                        leading = { MochiIonicon("construct-outline") }, chevron = true,
                        onClick = { maintenanceSheet.show() },
                    )
                }
            }
        } else {
            item { Text("备份位置", Modifier.padding(start = 8.dp)) }
            item {
                MochiListCard {
                    MochiListRow(
                        title = "当前文件夹",
                        subtitle = state.destName.ifBlank { "尚未选择；仅需授权一次" },
                        leading = { MochiIonicon("folder-open-outline") },
                        chevron = true,
                        onClick = onPickFolder,
                    )
                }
            }
        }

        item { Text("外观", Modifier.padding(start = 8.dp)) }
        // 外观两种模式都有
        item {
            MochiListCard {
                MochiListRow(
                    title = "液态玻璃",
                    subtitle = "接近系统原生材质，功耗略高",
                    leading = { MochiIonicon("layers-outline") },
                    trailing = {
                        MochiSwitch(checked = glass, onCheckedChange = onGlassChange)
                    },
                )
                MochiListRow(
                    title = "深色浅色",
                    leading = { MochiIonicon("contrast-outline") },
                    trailing = { RowValue(themeModeLabel(themeMode)) },
                    chevron = true,
                    onClick = { themeSheet.show() },
                )
            }
        }

        item { Text("关于与运行信息", Modifier.padding(start = 8.dp)) }
        item {
            MochiListCard {
                if (!media) {
                    MochiListRow("引擎版本", trailing = { RowValue(info["ver"].orEmpty().ifBlank { "—" }) })
                    MochiListRow("机型", trailing = { RowValue(info["model"].orEmpty().ifBlank { "—" }) })
                    MochiListRow("Android", trailing = { RowValue(info["android"].orEmpty().ifBlank { "—" }) })
                    MochiListRow("快照目录", trailing = { RowValue(info["snapname"].orEmpty().ifBlank { "OP15Backup" }) })
                } else {
                    MochiListRow("机型", trailing = { RowValue(android.os.Build.MODEL) })
                    MochiListRow("Android", trailing = { RowValue(android.os.Build.VERSION.RELEASE) })
                    MochiListRow("备份引擎", trailing = { RowValue("MediaStore + SAF") })
                }
            }
        }
        item { Spacer(Modifier.height(100.dp)) }
    }

    MochiSheet(state = maintenanceSheet, onDismiss = { maintenanceSheet.hide() }) {
        MochiSheetScaffold(header = { MochiSheetHeader(title = "高级维护") }) {
            MochiListCard {
                    MochiListRow(
                        title = "重启监听进程",
                        subtitle = "维护后台插盘检测，不触发当前盘备份",
                        leading = { MochiIonicon("sync-outline") },
                        onClick = { state.restartWatcher() },
                    )
                    MochiListRow(
                        title = "重新建立存储基础",
                        subtitle = "高级维护：重新复制所选内容，日常备份无需执行",
                        leading = { MochiIonicon("construct-outline") },
                        enabled = !state.busy && !state.selectionSaving && !state.catalogLoading && !state.info["disk"].isNullOrBlank(),
                        onClick = { confirmFull = true },
                    )
            }
        }
    }
    MochiSheet(state = diagnosticSheet, onDismiss = { diagnosticSheet.hide() }) {
        MochiSheetScaffold(header = { MochiSheetHeader(title = "环境诊断") }) {
            MochiButton(onClick = { state.runDoctor() }, enabled = !state.busy) { Text("重新诊断") }
            androidx.compose.foundation.text.selection.SelectionContainer {
                BasicText(state.doctorResult.ifBlank { "正在检查，请稍候…" }, Modifier.fillMaxWidth().padding(18.dp),
                    style = TextStyle(fontFamily = FontFamily.Monospace, fontSize = 12.sp, lineHeight = 18.sp,
                        color = LocalContentColor.current))
            }
        }
    }

    MochiSheet(state = themeSheet, onDismiss = { themeSheet.hide() }) {
        MochiSheetScaffold(
            header = { MochiSheetHeader(title = "深色浅色") },
        ) {
            MochiListCard {
                listOf(
                    "system" to Triple("跟随系统", "phone-portrait-outline", "跟随系统的深色模式"),
                    "light" to Triple("浅色", "sunny-outline", "始终浅色"),
                    "dark" to Triple("深色", "moon-outline", "始终深色"),
                ).forEach { (key, triple) ->
                    val (label, icon, sub) = triple
                    MochiListRow(
                        title = label,
                        subtitle = sub,
                        leading = { MochiIonicon(icon) },
                        trailing = {
                            if (themeMode == key) {
                                MochiIonicon(
                                    "checkmark-circle-outline",
                                    tint = MochiTheme.colorScheme.primary,
                                )
                            }
                        },
                        onClick = {
                            onThemeModeChange(key)
                            themeSheet.hide()
                        },
                    )
                }
            }
        }
    }

    MochiSheet(state = rollbackSheet, onDismiss = { rollbackSheet.hide() }) {
        MochiSheetScaffold(header = { MochiSheetHeader(title = "还原前保护点") }) {
            if (state.restoreSafetyError.isNotBlank()) {
                MochiListCard {
                    MochiListRow(
                        "保护点读取失败",
                        subtitle = state.restoreSafetyError,
                        leading = { MochiIonicon("alert-circle-outline") },
                    )
                }
            } else if (state.restoreSafetyPoints.isEmpty()) {
                MochiEmptyState(
                    title = "暂无保护点",
                    message = "完成一次机备备应用内还原后，会先保存当时的文件和应用数据；之后可从这里回滚。",
                    icon = { MochiIonicon("shield-checkmark-outline", size = 34.dp) },
                )
            } else {
                MochiListCard {
                    state.restoreSafetyPoints.sortedByDescending { it.time }.forEach { point ->
                        MochiListRow(
                            title = point.time,
                            subtitle = "${point.target.ifBlank { "设备内容" }} · ${point.scope.ifBlank { "保护范围未记录" }}",
                            leading = { MochiIonicon("shield-checkmark-outline") },
                            trailing = { RowValue(fmtBytes(point.bytes)) },
                            status = {
                                MochiListStatusChip(
                                    text = point.status.ifBlank { "可回滚" },
                                    containerColor = MochiTheme.colorScheme.primary,
                                    contentColor = MochiTheme.colorScheme.onPrimary,
                                )
                            },
                            chevron = !state.busy,
                            enabled = !state.busy,
                            onClick = if (state.busy) null else ({
                                pendingRollback = point
                                rollbackSheet.hide()
                            }),
                        )
                    }
                }
                Text(
                    "回滚会覆盖当前同名文件和应用数据；保护前不存在、还原后新建的普通文件会移除。已安装应用不会被降级或卸载。",
                    Modifier.padding(horizontal = 22.dp, vertical = 8.dp),
                    style = MochiTheme.textStyles.footnote,
                    color = MochiTheme.colorScheme.onSurfaceVariant,
                )
            }
            Spacer(Modifier.height(32.dp))
        }
    }

    val rollbackPoint = pendingRollback
    MochiDialog(
        visible = rollbackPoint != null,
        onDismissRequest = { pendingRollback = null },
        title = "回滚到还原前状态？",
        message = rollbackPoint?.let {
            "将使用 ${it.time} 建立的保护点覆盖当前同名文件和已安装应用数据。" +
                "保护容量约 ${fmtBytes(it.bytes)}。已安装应用不会被降级或卸载；还原后新产生而保护前不存在的普通文件会被移除。"
        },
        icon = { MochiIonicon("shield-checkmark-outline") },
        actions = persistentListOf(
            MochiDialogAction("取消", role = MochiDialogActionRole.Cancel, onClick = { pendingRollback = null }),
            MochiDialogAction(
                "开始回滚",
                role = MochiDialogActionRole.Destructive,
                enabled = connected && !state.busy,
                onClick = {
                    if (connected && !state.busy) rollbackPoint?.let { state.rollbackSafety(it.id) }
                    pendingRollback = null
                },
            ),
        ),
    )

    MochiDialog(visible = confirmFull, onDismissRequest = { confirmFull = false },
        title = "重新建立存储基础？", message = "这会重新复制所选内容，可能占用大量时间和空间。日常使用备份页的“开始备份”即可。存在未选旧数据时会继续沿用原有存储基础，避免丢失历史。",
        actions = persistentListOf(
            MochiDialogAction("取消", role = MochiDialogActionRole.Cancel, onClick = { confirmFull = false }),
            MochiDialogAction(
                "确认重建",
                enabled = !state.busy && !state.selectionSaving && !state.catalogLoading &&
                    !state.info["disk"].isNullOrBlank(),
                onClick = {
                    if (!state.busy && !state.selectionSaving && !state.catalogLoading &&
                        !state.info["disk"].isNullOrBlank()
                    ) state.backup(true)
                    confirmFull = false
                },
            ),
        ))
    MochiDialog(
        visible = confirmPrune,
        onDismissRequest = { confirmPrune = false },
        title = "清理旧快照？",
        message = "将保留最近 ${cfg["KEEP_FULL"] ?: "2"} 个安全依赖批次，每批可能包含多个时间点。更早的整批备份将删除，其中的时间点无法再恢复。",
        icon = { MochiIonicon("trash-outline") },
        actions = persistentListOf(
            MochiDialogAction("取消", role = MochiDialogActionRole.Cancel, onClick = { confirmPrune = false }),
            MochiDialogAction(
                label = "清理",
                role = MochiDialogActionRole.Destructive,
                enabled = connected && !state.busy,
                onClick = {
                    if (connected && !state.busy) state.prune()
                    confirmPrune = false
                },
            ),
        ),
    )
}

/**
 * info 里的 diskfree 是模块用 df 算出来的成品，单位跟数字之间没有空格（「1020.7MB」），
 * 跟这边算的「141.9 GB」并排就是两种写法；prettySize 只在显示层补空格。
 */
private fun hsizeOf(s: String): String = if (s.isBlank()) "—" else prettySize(s)

/** 深色浅色模式的显示名 */
private fun themeModeLabel(mode: String): String = when (mode) {
    "light" -> "浅色"
    "dark" -> "深色"
    else -> "跟随系统"
}
