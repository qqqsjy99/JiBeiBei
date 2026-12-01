package dev.op15.control.data

import dev.op15.control.root.Shell

/**
 * 已删除清单里的一项。
 *
 * [kind] 决定它管多大范围：
 *  - cat：整个分类（`files` / `apps` / `apks`），一级界面上滑掉的那个
 *  - dir / file：用户文件里的目录 / 单个文件，[key] 是相对 /data/media/0 的路径
 *  - app / apk：某个应用的数据 / 安装包，[key] 是包名
 */
data class RemovedItem(
    val kind: String,
    val key: String,
    val size: Long,
    val time: String,
) {
    /** 给界面看的名字：路径只留最后一段 */
    val label: String
        get() = when (kind) {
            "cat" -> when (key) {
                "files" -> "用户文件"
                "apps" -> "应用数据"
                "apks" -> "应用安装包"
                else -> key
            }
            "file", "dir" -> key.substringAfterLast('/')
            else -> key
        }
}

/**
 * 删除 / 恢复都走模块的命令行，不自己拼 su 命令去改盘上的清单：
 * 模块那边是一次 awk 重写 + 原子 mv，两个进程同时写不会写出半截文件。
 */
object Removed {

    /** 当前这块盘上的已删除清单（没插盘就是空的） */
    fun list(): List<RemovedItem> {
        val result = Shell.exec("sh ${Module.ENTRY} lsrm", 20_000)
        check(result.ok) { result.out.trim().ifBlank { "读取排除项失败，请检查硬盘连接" } }
        val out = result.out
        return out.lineSequence().mapNotNull { line ->
            val f = line.split('\t')
            if (f.size < 2 || f[0].isBlank() || f[1].isBlank()) return@mapNotNull null
            RemovedItem(
                kind = f[0].trim(),
                key = f[1].trim(),
                size = f.getOrNull(2)?.trim()?.toLongOrNull() ?: 0L,
                time = f.getOrNull(3)?.trim().orEmpty(),
            )
        }.toList()
    }

    fun add(kind: String, key: String, size: Long = 0L): Boolean =
        Shell.exec("sh ${Module.ENTRY} rmitem $kind ${quote(key)} $size", 20_000).ok

    fun remove(kind: String, key: String): Boolean =
        Shell.exec("sh ${Module.ENTRY} unrmitem $kind ${quote(key)}", 20_000).ok

    /** 文件名里可能有空格和单引号，包一层再把 ' 转成 '\'' 才是安全的 */
    private fun quote(s: String): String = "'" + s.replace("'", "'\\''") + "'"
}
