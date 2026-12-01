package dev.op15.control.ui

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedContentTransitionScope
import androidx.compose.animation.ContentTransform
import androidx.compose.animation.SizeTransform
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import ui.feice.mochi.anim.MochiMotionTokens
import ui.feice.mochi.basic.MochiBarIconButton
import ui.feice.mochi.basic.MochiSheetHeader
import ui.feice.mochi.icons.MochiIonicon

/** 面板内分层导航共用过渡，备份选择与快照详情保持一致。 */
internal fun <S> AnimatedContentTransitionScope<S>.sheetNavigationTransition(
    forward: Boolean,
): ContentTransform {
    val enterShift: (Int) -> Int =
        if (forward) ({ width -> width * 14 / 100 }) else ({ width -> -width * 8 / 100 })
    val exitShift: (Int) -> Int =
        if (forward) ({ width -> -width * 8 / 100 }) else ({ width -> width * 14 / 100 })
    return (slideInHorizontally(initialOffsetX = enterShift) + fadeIn(MochiMotionTokens.Fade))
        .togetherWith(
            slideOutHorizontally(targetOffsetX = exitShift) + fadeOut(MochiMotionTokens.FadeOut),
        )
        .using(SizeTransform(clip = true))
}

@Composable
internal fun SheetNavigationHeader(
    path: List<String>,
    title: @Composable (List<String>) -> String,
    onBack: () -> Unit,
    label: String,
) {
    AnimatedContent(
        targetState = path,
        transitionSpec = {
            fadeIn(MochiMotionTokens.Fade).togetherWith(fadeOut(MochiMotionTokens.FadeOut))
        },
        label = label,
    ) { headerPath ->
        // 标题和返回按钮都读取各自过渡帧的路径，离场标题不能提前变成新标题。
        MochiSheetHeader(
            title = title(headerPath),
            navigationIcon = {
                if (headerPath.isNotEmpty()) {
                    MochiBarIconButton(
                        onClick = onBack,
                        modifier = Modifier.semantics { contentDescription = "返回上一级" },
                    ) {
                        MochiIonicon("chevron-back-outline", contentDescription = "返回上一级")
                    }
                }
            },
        )
    }
}
