package dev.op15.control.root

import android.util.Log
import java.util.concurrent.TimeUnit

data class ShellResult(val code: Int, val out: String) {
    val ok: Boolean get() = code == 0
}

/**
 * 所有模块操作都要 root：模块的脚本、配置和日志都在 /data/adb 下，
 * 普通应用进程碰不到。这里统一走 `su -c`，由管理器（SukiSU / KernelSU）授权。
 *
 * 踩过的坑，都写在这里免得再踩：
 *
 * 1. **不要用 File.canExecute() 预判 su 能不能用。**
 *    /system/bin/su 是 0755 的 root:shell，但在应用进程里 canExecute() 返回 false，
 *    结果候选全被否掉，退到 PATH 里裸的 "su"，而应用的 PATH 没有 /system/bin，
 *    于是报 `"su": error=2, No such file or directory` ——
 *    界面显示成「没有拿到 root」，其实 su 就在那里。
 *    正确做法：挨个真跑一次，谁起得来就用谁。
 *
 * 2. 模块的日志是往 stderr 写的（log() 里 `echo >&2`），stdout/stderr 必须合并读，
 *    否则拿到空串，看着像「命令没输出」。
 *
 * 3. 必须边跑边读。等 waitFor 再读，输出超过管道缓冲区就会互相卡死。
 */
object Shell {

    private const val TAG = "Op15Shell"

    private val CANDIDATES = listOf(
        "/system/bin/su",
        "/system/xbin/su",
        "/data/adb/ksu/bin/su",
        "su",
    )

    /** 已经验证能用的那个 */
    @Volatile
    private var resolved: String = ""

    @Volatile
    var lastError: String = ""
        private set

    val suPath: String get() = resolved.ifEmpty { "未确定" }

    fun exec(cmd: String, timeoutMs: Long = 20_000): ShellResult {
        if (resolved.isNotEmpty()) {
            return run(cmd, resolved, timeoutMs) ?: run {
                // 上次能用这次起不来，环境变了，重新探测
                resolved = ""
                exec(cmd, timeoutMs)
            }
        }

        val tried = StringBuilder()
        for (cand in CANDIDATES) {
            val r = run(cmd, cand, timeoutMs)
            if (r != null) {
                resolved = cand
                Log.i(TAG, "su = $cand")
                return r
            }
            tried.append(cand).append(' ')
        }
        lastError = "所有 su 候选都起不来（$tried）"
        Log.e(TAG, lastError)
        return ShellResult(-1, lastError)
    }

    /** 起不来（程序不存在 / 没权限执行）时返回 null，让调用方换下一个候选 */
    private fun run(cmd: String, su: String, timeoutMs: Long): ShellResult? {
        var p: Process? = null
        return try {
            p = ProcessBuilder(su, "-c", cmd)
                .redirectErrorStream(true)
                .start()
            p.outputStream.close()

            val buf = StringBuilder()
            val reader = Thread {
                try {
                    p.inputStream.bufferedReader().use { r -> buf.append(r.readText()) }
                } catch (_: Throwable) {
                    // 进程被强制结束时这里会抛，忽略
                }
            }
            reader.isDaemon = true
            reader.start()

            val finished = p.waitFor(timeoutMs, TimeUnit.MILLISECONDS)
            if (!finished) {
                p.destroyForcibly()
                reader.join(600)
                ShellResult(-9, buf.toString())
            } else {
                reader.join(1500)
                ShellResult(p.exitValue(), buf.toString())
            }
        } catch (e: InterruptedException) {
            try { p?.destroyForcibly() } catch (_: Throwable) {}
            throw e // runInterruptible cancellation must not restart the command with another su.
        } catch (t: Throwable) {
            try { p?.destroyForcibly() } catch (_: Throwable) {}
            Log.w(TAG, "起不来：$su -> ${t.javaClass.simpleName}: ${t.message}")
            null
        }
    }

    /**
     * 有没有拿到 root。
     * 三种「不行」要分开看：su 起不来、su 起来了但被拒、su 起来了但不是 root。
     */
    fun checkRoot(): Boolean {
        val r = exec("id", 30_000)
        val ok = r.out.contains("uid=0")
        if (!ok) {
            lastError = "su=${suPath}  code=${r.code}  out=${r.out.take(200).trim()}"
            Log.w(TAG, "root check failed: $lastError")
        }
        return ok
    }
}
