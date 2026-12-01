package dev.op15.control.ui

import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import ui.feice.mochi.basic.Text
import ui.feice.mochi.theme.MochiTheme

/**
 * 行尾的数据大小（「—」「0 B」「141.9 GB」）。
 *
 * 为什么不用 MochiListRow 的 value：
 * 一行有副标题时，库会把值缩成小一号、塞进标题那一行跟标题对基线。于是同一张卡片里
 * 「—」（符号，墨迹中心在基线上方一点）和「0 B」（数字，占满大写字高）被放到两个字号，
 * 看着就歪。改用 trailing：库按整行垂直居中摆，字号跟标题一致。
 *
 * 右边留 8dp：库的行尾位置从卡片边算 16dp，数字一多（「141.9 GB」）就几乎顶到卡片边缘，
 * 而左边标题从 59dp 才开始，视觉上整块重量全压在右边。8dp 之后数字离边 24dp，
 * 和左边的留白看着平衡，又不会让人觉得值跑到了内容中间。
 *
 * 宽度上限 168dp：和库给 value 的上限一致。日期这种长值要放得下，但不能无限宽把标题挤掉。
 */
@Composable
internal fun RowValue(text: String) {
    Text(
        text,
        modifier = Modifier
            .padding(end = 8.dp)
            .widthIn(max = 168.dp),
        style = MochiTheme.textStyles.body,
        color = MochiTheme.colorScheme.onSurfaceVariant,
        maxLines = 1,
        overflow = TextOverflow.Ellipsis,
    )
}
