package dev.op15.control.data

import android.content.Context
import dev.op15.control.root.Shell
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import android.util.Log
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.CancellationException

/**
 * 不刷模块也能用。
 *
 * 模块那套脚本本身不依赖任何内核补丁，只需要 root 和 toybox。所以把它们打进 APK 的
 * assets，第一次用时解到 /data/adb/op15_backup，行为与刷模块完全一致。
 * 这样「刷了模块」只是提早部署好同一份东西，不刷也能跑。
 *
 * 路径故意和模块的运行目录一样：以后真刷了模块，也会续用同一份配置和快照，
 * 不会出现「刷了模块之后 APP 看不到之前的备份」。
 */
object Bundled {
    private val deployMutex = Mutex()
    @Volatile var lastError: String = ""
        private set

    /**
     * 版本号从 assets 里的 VERSION 读，不要在这里写死。
     *
     * 写死过一次，结果 sync-assets.sh 把脚本升到 1.5.x 之后，
     * APP 还以为是 1.4.8 —— 每次冷启动都判定「版本不一致」，
     * 把运行目录重新覆盖一遍：慢，而且每次都走一遍配置保留逻辑。
     */
    private fun assetVer(ctx: Context): String = runCatching {
        ctx.assets.open("op15/VERSION").bufferedReader().use { it.readText() }.trim()
    }.getOrDefault("")

    fun moduleInstalled(): Boolean {
        // 不能用 File.exists()：应用进程没有 /data/adb 的读权限，
        // 那样永远返回 false，界面上会一直显示「APK 自带」。
        val r = Shell.exec("test -f /data/adb/modules/op15backup/module.prop && echo 1 || echo 0", 8_000)
        return r.out.trim() == "1"
    }

    suspend fun ensure(ctx: Context): Boolean = deployMutex.withLock {
        withContext(Dispatchers.IO) { ensureLocked(ctx.applicationContext) }
    }

    private fun ensureLocked(ctx: Context): Boolean {
        lastError = ""
        var tmp: File? = null
        try {
            val want = assetVer(ctx)
            check(want.isNotEmpty()) { "安装包缺少引擎版本，请重新安装" }
            val have = Shell.exec("cat ${Module.BASE}/VERSION 2>/dev/null", 8_000).out.trim()
            val usable = Shell.exec("test -f ${Module.ENTRY} && test -f ${Module.BASE}/lib/backup.sh && test -f ${Module.BASE}/lib/environment.sh && test -f ${Module.CONF}").ok
            fun versionCode(v: String): Long = v.split('.').fold(0L) { n, part -> n * 1000 + (part.toLongOrNull() ?: 0L) }
            if (usable && (have == want || versionCode(have) > versionCode(want))) return true

            // Every deployment owns its extraction directory. Multiple Activities/retries
            // cannot delete each other's files; a failed extraction is never deployed.
            tmp = File.createTempFile("op15-deploy-", "", ctx.cacheDir)
            check(tmp.delete() && tmp.mkdir()) { "无法创建脚本临时目录，可用空间 ${ctx.cacheDir.usableSpace} 字节" }
            copyAssets(ctx, "op15", tmp)
            check(File(tmp, "bin/op15deploy").isFile && File(tmp, "lib/common.sh").isFile) { "内置脚本资源不完整" }
            val p = tmp.absolutePath.replace("'", "'\\''")
            val result = Shell.exec("sh '$p/bin/op15deploy' '$p'", 40_000)
            if (result.code == 3 && usable) return true
            check(result.ok) { "部署返回 ${result.code}：${result.out.trim().takeLast(700).ifBlank { "root 命令未返回错误详情" }}" }
            val installed = Shell.exec("cat ${Module.BASE}/VERSION", 8_000)
            check(installed.ok && installed.out.trim() == want) { "部署后的引擎版本核对失败" }
            Module.restartWatcher(skipPresent = true)
            return true
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            lastError = "${e.javaClass.simpleName}: ${e.message.orEmpty()}"
            Log.e("Op15Deploy", lastError, e)
            // Keep a local diagnostic for a later report, without swallowing the cause.
            runCatching { File(ctx.filesDir, "deployment-error.log").writeText("${System.currentTimeMillis()} $lastError\n") }
            return false
        } finally {
            runCatching { tmp?.deleteRecursively() }
        }
    }

    private fun copyAssets(ctx: Context, path: String, dest: File) {
        val list = ctx.assets.list(path).orEmpty()
        if (list.isEmpty()) {
            // 是文件
            check(dest.parentFile?.isDirectory == true || dest.parentFile?.mkdirs() == true) { "无法创建资源父目录：${dest.name}" }
            ctx.assets.open(path).use { ins -> dest.outputStream().use { ins.copyTo(it) } }
            return
        }
        check(dest.isDirectory || dest.mkdirs()) { "无法创建资源目录：${dest.name}" }
        for (name in list) copyAssets(ctx, "$path/$name", File(dest, name))
    }
}
