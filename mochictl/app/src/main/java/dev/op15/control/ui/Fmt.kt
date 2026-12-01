package dev.op15.control.ui

import java.util.Locale

/** 模块里的数值一律是 KB，这里统一转成人看的单位 */
fun fmtKb(kb: Long): String {
    if (kb <= 0L) return "0 KB"
    var v = kb.toDouble()
    var u = 0
    val names = arrayOf("KB", "MB", "GB", "TB")
    while (v >= 1024.0 && u < names.size - 1) {
        v /= 1024.0
        u++
    }
    return if (u == 0) String.format(Locale.US, "%.0f KB", v)
    else String.format(Locale.US, "%.1f %s", v, names[u])
}

fun fmtSpeed(kbPerSec: Long): String {
    if (kbPerSec <= 0L) return "—"
    return if (kbPerSec >= 1024) {
        String.format(Locale.US, "%.1f MB/s", kbPerSec / 1024.0)
    } else {
        "$kbPerSec KB/s"
    }
}

fun fmtEta(sec: Long): String {
    if (sec <= 0L) return "—"
    if (sec < 60) return "不到 1 分钟"
    val m = sec / 60
    if (m < 60) return "约 $m 分钟"
    val h = m / 60
    val rm = m % 60
    return if (rm == 0L) "约 $h 小时" else "约 $h 小时 $rm 分"
}

/** 时间点名称不暴露内部归档类型，秒用于区分同一分钟的多次备份。 */
fun fmtSnapId(id: String): String {
    val m = Regex("""^(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})-(full|incr)$""").find(id)
        ?: return id
    val (year, mo, d, hh, mm, ss) = m.destructured
    val currentYear = java.util.Calendar.getInstance().get(java.util.Calendar.YEAR).toString()
    return "${if (year == currentYear) "" else "$year-"}$mo-$d $hh:$mm:$ss"
}

/** 媒体模式拿到的是字节，不是 KB */
fun fmtBytes(b: Long): String {
    if (b <= 0L) return "0 B"
    var v = b.toDouble()
    var u = 0
    val names = arrayOf("B", "KB", "MB", "GB", "TB")
    while (v >= 1024.0 && u < names.size - 1) {
        v /= 1024.0
        u++
    }
    return if (u == 0) "${b} B" else String.format(Locale.US, "%.1f %s", v, names[u])
}

fun fmtSpeedBps(bps: Long): String {
    if (bps <= 0L) return "—"
    return fmtBytes(bps) + "/s"
}

/**
 * 模块给的 size 是「0B」「5.2GB」这种不带空格的写法，跟这里算出来的「12.4 GB」并排就是两种排法。
 * 只在显示时补空格，不改数据。
 */
fun prettySize(s: String): String {
    val t = s.trim()
    if (t.isEmpty()) return "—"
    val m = Regex("""^([\d.]+)\s*([KMGTP]?B)$""").find(t) ?: return t
    return "${m.groupValues[1]} ${m.groupValues[2]}"
}

/** 千分位，1,234 这种 */
fun fmtNum(n: Long): String {
    val s = n.toString()
    val neg = s.startsWith("-")
    val digits = if (neg) s.substring(1) else s
    val sb = StringBuilder()
    digits.forEachIndexed { i, c ->
        if (i > 0 && (digits.length - i) % 3 == 0) sb.append(',')
        sb.append(c)
    }
    return if (neg) "-$sb" else sb.toString()
}
