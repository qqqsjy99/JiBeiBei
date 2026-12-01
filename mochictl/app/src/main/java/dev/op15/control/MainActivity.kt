package dev.op15.control

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import dev.op15.control.ui.AppState
import dev.op15.control.ui.BootState
import dev.op15.control.ui.HomePage
import dev.op15.control.ui.LogPage
import dev.op15.control.ui.MediaHomePage
import dev.op15.control.ui.MediaRecordsPage
import dev.op15.control.ui.SettingsPage
import dev.op15.control.ui.SnapshotsPage
import dev.op15.control.ui.WorkMode
import kotlinx.collections.immutable.persistentListOf
import kotlinx.coroutines.delay
import ui.feice.mochi.basic.MochiButton
import ui.feice.mochi.basic.MochiProgressRing
import ui.feice.mochi.basic.MochiTabItem
import ui.feice.mochi.basic.MochiToastHost
import ui.feice.mochi.basic.Text
import ui.feice.mochi.basic.rememberMochiToastState
import ui.feice.mochi.effect.overscroll.ProvideMochiOverscroll
import ui.feice.mochi.icons.MochiIonicon
import ui.feice.mochi.navigation.MochiTabScaffold
import ui.feice.mochi.navigation.rememberMochiTabScaffoldState
import ui.feice.mochi.theme.ColorSchemeMode
import ui.feice.mochi.theme.LocalContentColor
import ui.feice.mochi.theme.LocalMochiMaterials
import ui.feice.mochi.theme.MochiDefaults
import ui.feice.mochi.theme.MochiTheme
import ui.feice.mochi.theme.ThemeController
import ui.feice.mochi.theme.mochiGlassMaterials
import ui.feice.mochi.utils.mochiEnableEdgeToEdge

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        mochiEnableEdgeToEdge()
        super.onCreate(savedInstanceState)
        setContent { App() }
    }
}

private val MEDIA_PERMS = arrayOf(
    Manifest.permission.READ_MEDIA_IMAGES,
    Manifest.permission.READ_MEDIA_VIDEO,
    Manifest.permission.READ_MEDIA_AUDIO,
    Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
)

@Composable
private fun App() {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val state = remember { AppState(scope, ctx) }
    val toast = rememberMochiToastState()
    // Root and media modes have different tab counts. Keeping a tab state for each
    // mode prevents a transient out-of-range index from collapsing the bottom bar
    // to a single icon while switching modes.
    val rootTabs = rememberMochiTabScaffoldState(0)
    val mediaTabs = rememberMochiTabScaffoldState(0)

    val controller = remember { ThemeController(ColorSchemeMode.MonetSystem) }
    // 液态玻璃是这套组件的招牌，但它每帧都要重画背后那一层，费电。默认关着。
    val prefs = remember { ctx.getSharedPreferences("op15", Context.MODE_PRIVATE) }
    var glass by rememberSaveable { mutableStateOf(prefs.getBoolean("glass", false)) }
    // 深色浅色：system 跟随系统 / light 固定浅 / dark 固定深。
    // 保留 Monet 种子（壁纸取色），只切明暗 —— 换的是 MonetSystem/Light/Dark 三态。
    var themeMode by rememberSaveable {
        mutableStateOf(prefs.getString("theme_mode", "system") ?: "system")
    }
    LaunchedEffect(themeMode) {
        controller.colorSchemeMode = when (themeMode) {
            "light" -> ColorSchemeMode.MonetLight
            "dark" -> ColorSchemeMode.MonetDark
            else -> ColorSchemeMode.MonetSystem
        }
    }
    val baseMaterials = LocalMochiMaterials.current

    // 权限结果不参与重组，用计数器触发重新检查
    var permTick by remember { mutableIntStateOf(0) }
    val mediaAccess = remember(permTick) {
        fun granted(permission: String) =
            ContextCompat.checkSelfPermission(ctx, permission) == PackageManager.PERMISSION_GRANTED
        val imagesFull = granted(Manifest.permission.READ_MEDIA_IMAGES)
        val videoFull = granted(Manifest.permission.READ_MEDIA_VIDEO)
        val audioFull = granted(Manifest.permission.READ_MEDIA_AUDIO)
        val visualSelected = granted(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
        Triple(
            imagesFull || visualSelected,
            videoFull || visualSelected,
            audioFull,
        ) to (visualSelected && !(imagesFull && videoFull))
    }
    val imageAccess = mediaAccess.first.first
    val videoAccess = mediaAccess.first.second
    val audioAccess = mediaAccess.first.third
    val hasPerm = imageAccess || videoAccess || audioAccess
    val partialMediaAccess = mediaAccess.second

    val pickFolder = rememberLauncherForActivityResult(
        ActivityResultContracts.OpenDocumentTree(),
    ) { uri -> if (uri != null) state.setDest(uri) }

    val askPerm = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) { permTick++ }

    LaunchedEffect(Unit) { state.boot() }

    // 只在前台轮询：以前 LaunchedEffect 里的死循环在切后台后照样每 2 秒跑一次 su，
    // 一直耗电（还会让 CPU 醒着）。repeatOnLifecycle 到 STOPPED 就自动取消。
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(Unit) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            // The watcher can finish a background auto-backup while this Activity is
            // stopped. Refreshing on every STARTED transition prevents the home page
            // from showing an old snapshot count after the user returns.
            if (state.bootState == BootState.Ready && state.mode == WorkMode.Root) {
                state.refreshAll()
            }
            while (true) {
                state.poll()
                delay(if (state.busy) 900 else 2000)
            }
        }
    }

    // 免 root 模式下第一次进来就把相册扫一遍（有权限才扫）
    LaunchedEffect(state.mode, state.bootState, hasPerm) {
        if (state.mode == WorkMode.Media && state.bootState == BootState.Ready && hasPerm) {
            state.scanMedia()
        }
    }

    LaunchedEffect(state.flash) {
        val m = state.flash
        if (m != null) {
            toast.show(m)
            state.flash = null
        }
    }

    MochiTheme(
        controller = controller,
        materials = if (glass) mochiGlassMaterials() else baseMaterials,
    ) {
        val media = state.mode == WorkMode.Media
        val tabs = if (media) mediaTabs else rootTabs

        val items = remember(media) {
            if (media) {
                persistentListOf(
                    MochiTabItem(
                        label = "备份",
                        selectedIcon = { t -> MochiIonicon("cloud-upload", tint = t) },
                        icon = { t -> MochiIonicon("cloud-upload-outline", tint = t) },
                    ),
                    MochiTabItem(
                        label = "记录",
                        selectedIcon = { t -> MochiIonicon("time", tint = t) },
                        icon = { t -> MochiIonicon("time-outline", tint = t) },
                    ),
                    MochiTabItem(
                        label = "设置",
                        selectedIcon = { t -> MochiIonicon("settings", tint = t) },
                        icon = { t -> MochiIonicon("settings-outline", tint = t) },
                    ),
                )
            } else {
                persistentListOf(
                    MochiTabItem(
                        label = "备份",
                        selectedIcon = { t -> MochiIonicon("cloud-upload", tint = t) },
                        icon = { t -> MochiIonicon("cloud-upload-outline", tint = t) },
                    ),
                    MochiTabItem(
                        label = "已备份",
                        selectedIcon = { t -> MochiIonicon("albums", tint = t) },
                        icon = { t -> MochiIonicon("albums-outline", tint = t) },
                    ),
                    MochiTabItem(
                        label = "日志",
                        selectedIcon = { t -> MochiIonicon("document-text", tint = t) },
                        icon = { t -> MochiIonicon("document-text-outline", tint = t) },
                    ),
                    MochiTabItem(
                        label = "设置",
                        selectedIcon = { t -> MochiIonicon("settings", tint = t) },
                        icon = { t -> MochiIonicon("settings-outline", tint = t) },
                    ),
                )
            }
        }

        ProvideMochiOverscroll {
            key(media) {
                MochiTabScaffold(
                    items = items,
                    state = tabs,
                    collapseOnScroll = false,
                    onSelect = { if (!media && it == 1) state.refreshAll() },
                ) { page ->
                    if (media) {
                        when (page) {
                            0 -> MediaHomePage(
                                state = state,
                                imageAccess = imageAccess,
                                videoAccess = videoAccess,
                                audioAccess = audioAccess,
                                partialVisualAccess = partialMediaAccess,
                                onAskPerm = { askPerm.launch(MEDIA_PERMS) },
                                onPickFolder = { pickFolder.launch(null) },
                            )

                            1 -> MediaRecordsPage(state, onPickFolder = { pickFolder.launch(null) })

                            else -> SettingsPage(
                                state = state,
                                glass = glass,
                                media = true,
                                themeMode = themeMode,
                                onPickFolder = { pickFolder.launch(null) },
                                onGlassChange = {
                                    glass = it
                                    prefs.edit().putBoolean("glass", it).commit()
                                },
                                onThemeModeChange = {
                                    themeMode = it
                                    // commit 而不是 apply：force-stop 时 apply 的异步写入会丢
                                    prefs.edit().putString("theme_mode", it).commit()
                                },
                            )
                        }
                    } else {
                        when (page) {
                            0 -> HomePage(state = state, onOpenLog = { rootTabs.select(2) }, onOpenContents = { rootTabs.select(1) })
                            1 -> SnapshotsPage(
                                state = state,
                                hasMediaPerm = hasPerm,
                                onAskMediaPerm = { askPerm.launch(MEDIA_PERMS) },
                            )
                            2 -> LogPage(state)
                            else -> SettingsPage(
                                state = state,
                                glass = glass,
                                media = false,
                                themeMode = themeMode,
                                onPickFolder = { pickFolder.launch(null) },
                                onGlassChange = {
                                    glass = it
                                    prefs.edit().putBoolean("glass", it).commit()
                                },
                                onThemeModeChange = {
                                    themeMode = it
                                    prefs.edit().putString("theme_mode", it).commit()
                                },
                            )
                        }
                    }
                }
            }
        }

        MochiToastHost(toast)

        if (state.bootState != BootState.Ready) {
            GateScreen(state.bootState, state.bootError, onRetry = { state.boot() })
        }
    }
}

@Composable
private fun GateScreen(state: BootState, detail: String, onRetry: () -> Unit) {
    Column(
        Modifier
            .fillMaxSize()
            .background(MochiDefaults.groupedBackground())
            .padding(32.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        when (state) {
            BootState.Checking -> {
                MochiProgressRing(progress = null, size = 40.dp)
                Text("正在检查 root 权限", style = MochiTheme.textStyles.bodyLarge)
                Text(
                    "未授予 root 时将使用免 root 模式",
                    style = MochiTheme.textStyles.footnote,
                    color = LocalContentColor.current.copy(alpha = 0.55f),
                )
            }

            BootState.NoModule, BootState.Failed -> {
                MochiIonicon("alert-circle-outline", size = 40.dp)
                Text("脚本部署失败", style = MochiTheme.textStyles.titleSmall)
                Text(
                    "内置脚本解包失败，请重试。",
                    style = MochiTheme.textStyles.bodyMedium,
                    color = LocalContentColor.current.copy(alpha = 0.6f),
                )
                if (detail.isNotBlank()) {
                    Text(
                        detail,
                        style = androidx.compose.ui.text.TextStyle(
                            fontFamily = androidx.compose.ui.text.font.FontFamily.Monospace,
                            fontSize = 10.sp,
                        ),
                        color = LocalContentColor.current.copy(alpha = 0.5f),
                    )
                }
                MochiButton(onClick = onRetry, modifier = Modifier.fillMaxWidth()) { Text("重试") }
            }

            BootState.Ready -> Unit
        }
    }
}
