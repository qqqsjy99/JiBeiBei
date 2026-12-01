#!/usr/bin/env python3
"""Compile the real Kotlin detail readers with a local shell adapter; no device required."""
from pathlib import Path
import os,subprocess,tempfile
ROOT=Path(__file__).resolve().parents[1]
CACHE=Path.home()/'.gradle/caches/modules-2/files-2.1'
RUNTIME=Path(os.environ.get('JAVA_HOME','/Users/Zhuanz/WorkBuddy/2026-11-17-20-12-57/tools/jdk/jdk-17.0.21+9/Contents/Home'))/'bin/java'
def jar(group,name,version):
    return next((CACHE/group/name/version).rglob('*.jar'))
compiler=jar('org.jetbrains.kotlin','kotlin-compiler-embeddable','2.3.0')
stdlib=jar('org.jetbrains.kotlin','kotlin-stdlib','2.3.0')
libs=[compiler,stdlib,jar('org.jetbrains.kotlin','kotlin-script-runtime','2.3.0'),
      jar('org.jetbrains.kotlin','kotlin-reflect','1.6.10'),
      jar('org.jetbrains.kotlinx','kotlinx-coroutines-core-jvm','1.9.0'),
      jar('org.jetbrains','annotations','13.0')]
with tempfile.TemporaryDirectory(prefix='op15-kotlin-details-') as tmp:
    w=Path(tmp)
    (w/'Shell.kt').write_text(r'''package dev.op15.control.root
object Shell {
    data class Result(val code: Int, val out: String)
    val commands = java.util.Collections.synchronizedList(mutableListOf<String>())
    fun exec(cmd: String, timeoutMs: Long = 20000): Result {
        commands.add(cmd)
        val adjusted = cmd.replace("/data/adb/op15_backup/state", System.getenv("TEST_STATE"))
        val p=ProcessBuilder("/bin/sh", "-c", adjusted).redirectErrorStream(true).start()
        val out=p.inputStream.bufferedReader().readText()
        return Result(p.waitFor(),out)
    }
}
''')
    (w/'Base64.kt').write_text('''package android.util
object Base64 {
    const val NO_WRAP=2
    fun encodeToString(bytes: ByteArray, flags: Int): String = java.util.Base64.getEncoder().encodeToString(bytes)
}
''')
    (w/'Checks.kt').write_text(r'''import dev.op15.control.data.*
import java.io.File
fun main(args: Array<String>) {
    val root=File(args[0], "盘 'x' [a].+")
    val d=File(root,"20261119-000000-full")
    val prefix="John's [A].+"
    var n=0
    fun passed(message: String) { n++; println("OK $n: $message") }
    val detail=SnapDetailReader.read(root.path,d.name,"test-detail")
    check(detail.sdBytes==3221226503L) { "sdBytes=${detail.sdBytes}" }; passed("large user byte total")
    check(detail.appBytes==35433499648L) { "appBytes=${detail.appBytes}" }; passed("primary and MultiApp CE, DE and external byte total")
    check(detail.apkBytes==4294967296L); passed("large APK byte total")
    check(detail.topDirs.any { it.first==prefix && it.third==3221226497L }); passed("quoted directory aggregation")
    val cached=SnapDetailReader.read(root.path,d.name,"test-detail")
    check(cached.sdBytes==detail.sdBytes && cached.topDirs==detail.topDirs); passed("detail cache round trip")
    val sub=SubDetailReader.read(d.path,prefix,false,"same-snapshot")
    check(sub.count==2L && sub.total==3221226496L && sub.entries.first().name=="one 'x'.jpg") { sub }; passed("literal prefix and apostrophe filename")
    val cachedSub=SubDetailReader.read(d.path,prefix,false,"same-snapshot")
    check(cachedSub==sub); passed("subdetail cache retains apostrophes")
    val hidden=SubDetailReader.read(d.path,prefix,false,"same-snapshot",0,".thumbnails")
    check(hidden.count==1L && hidden.entries.single().name==".thumbnails/cache.jpg")
    passed("technical dot paths stay hidden until explicitly searched")
    val a=SubDetailReader.read(d.path,"folder a",false,"same-snapshot")
    val b=SubDetailReader.read(d.path,"folder_a",false,"same-snapshot")
    check(a.total==1L && b.total==2L && a.entries!=b.entries); passed("distinct prefixes have distinct cache keys")
    check(detail.apps==1L && detail.topApps.size==1 && detail.topApps[0].third==35433499648L) {
        "apps=${detail.apps} topApps=${detail.topApps}"
    }; passed("primary and MultiApp data aggregate by package")
    check(detail.apkPkgs==listOf("com.tencent.mm")); passed("inherited APK shown without local payload")
    check(detail.changesAvailable && detail.changes.sumOf { it.count }==2L); passed("logical changes parsed")
    check(detail.appStates.size==2 && detail.appStates.any { it.failed && it.source=="20261118-220000-full" } &&
        detail.appStates.any { it.kind=="appdata_u999" && !it.failed }); passed("retained and MultiApp scan provenance")
    val appSub=SubDetailReader.read(d.path,"com.tencent.mm",true,"same-snapshot")
    check(appSub.count==7L && appSub.total==35433499648L &&
        appSub.entries.any { it.name.startsWith("设备加密数据/") } &&
        appSub.entries.any { it.name.startsWith("共享存储数据/") } &&
        appSub.entries.any { it.name.startsWith("双开应用数据/") } &&
        appSub.entries.any { it.name.startsWith("双开共享存储数据/") }) { appSub.toString() }; passed("primary and MultiApp files remain distinct while browsable")
    val rootSub=SubDetailReader.read(d.path,"@root",false,"same-snapshot")
    check(rootSub.count==1L && rootSub.entries.single().name=="root.txt"); passed("root files browsable")
    val overview=SnapDetailReader.read(root.path,d.name,"test-detail",includeChanges=false)
    check(!overview.changesAvailable && overview.sdBytes==detail.sdBytes); passed("content overview skips change calculation with independent cache")
    val paged=File(root,"paging/manifest"); paged.mkdirs()
    File(paged,"sdcard.tsv").writeText((1..245).joinToString("\n", postfix="\n") {
        "1\t1\tallfiles/" + if(it==241) "[?].* '中文.txt" else "file-$it.txt"
    })
    val pages=(0..3).map { SubDetailReader.read(paged.parent,"allfiles",false,"paging",it) }
    check(pages.map { it.entries.size }==listOf(80,80,80,5)); passed("all 245 files available across pages")
    check(pages.flatMap { it.entries }.map { it.name }.distinct().size==245); passed("pages have no duplicates or omitted files")
    val literal=SubDetailReader.read(paged.parent,"allfiles",false,"paging",0,"[?].* '中文")
    check(literal.count==1L && literal.entries.single().name=="[?].* '中文.txt"); passed("literal search reaches beyond former 200-file limit")
    check(SubDetailReader.read(paged.parent,"allfiles",false,"paging",0,"absent").count==0L); passed("empty search match result")
    check(SubDetailReader.read(paged.parent,"allfiles",false,"paging",1).entries==pages[1].entries); passed("page cache is isolated by page and query")
    check(pages.first().truncated && !pages.last().truncated); passed("pagination ends at final page")
    check(SubDetailReader.read(paged.parent,"allfiles",false,"paging",50).entries.isEmpty()); passed("out-of-range page is empty")
    val beforeMemory = dev.op15.control.root.Shell.commands.size
    check(SnapDetailReader.peek(root.path,d.name,"test-detail",true) === detail)
    check(SnapDetailReader.read(root.path,d.name,"test-detail") === detail)
    check(SubDetailReader.peek(d.path,prefix,false,"same-snapshot") === sub)
    check(SubDetailReader.read(d.path,prefix,false,"same-snapshot") === sub)
    check(dev.op15.control.root.Shell.commands.size == beforeMemory)
    passed("repeated detail and directory access performs zero root commands")
    val concurrentStart = dev.op15.control.root.Shell.commands.size
    val results = java.util.Collections.synchronizedList(mutableListOf<SubDetail>())
    val workers = (1..4).map { Thread { results.add(SubDetailReader.read(d.path,prefix,false,"same-snapshot",0,"two")) }.also { it.start() } }
    workers.forEach { it.join() }
    check(results.size==4 && results.all { it === results[0] } && results[0].count==1L)
    check(dev.op15.control.root.Shell.commands.drop(concurrentStart).count { it.contains("printf \"n=%d") } == 1)
    passed("concurrent requests share one directory scan")
    val manifests=File(d,"manifest")
    check(manifests.renameTo(File(d,"manifest-away")))
    val localOnly=SubDetailReader.read(d.path,prefix,false,"same-snapshot",0,"one")
    check(localOnly.count==1L && localOnly.entries.single().name=="one 'x'.jpg")
    check(File(d,"manifest-away").renameTo(manifests))
    passed("new query reuses local manifest without rereading external source")
    val second=File(root,"second/manifest");second.mkdirs()
    File(second,"sdcard.tsv").writeText("7\t1\t$prefix/other.txt\n")
    check(SubDetailReader.read(second.parent,prefix,false,"same-snapshot").total==7L)
    passed("same logical cache key on another snapshot directory cannot collide")
    val lookupStart=System.nanoTime()
    check(SnapDetailReader.peek(root.path,"missing","missing")==null)
    check((System.nanoTime()-lookupStart)<100_000_000L)
    passed("empty memory lookup returns immediately")
    check(n==28)
}
''')
    fixture=w/"盘 'x' [a].+"/'20261119-000000-full'
    (fixture/'manifest').mkdir(parents=True)
    (fixture/'meta.conf').write_text('id=20261119-000000-full\ntype=full\nscan_warn=0\n')
    (fixture/'changes.tsv').write_text("sdcard\tadded\tnew.jpg\t4\nappdata\tupdated\tcom.tencent.mm/files/db\t34359738368\n")
    (fixture/'scan-report-appdata.tsv').write_text("appdata\tcom.tencent.mm\tpack_failed\t1\t20261118-220000-full\n")
    (fixture/'scan-report-appdata_u999.tsv').write_text("appdata_u999\tcom.tencent.mm\tbacked_up\t1\t20261119-000000-full\n")
    prefix="John's [A].+"
    (fixture/'manifest/sdcard.tsv').write_text(
        f"3221225472\t1\t{prefix}/one 'x'.jpg\n1024\t1\t{prefix}/two.txt\n"
        +"1\t1\tfolder a/a\n2\t1\tfolder_a/b\n3\t1\troot.txt\n"
        +f"1\t1\t{prefix}/.thumbnails/cache.jpg\n")
    (fixture/'manifest/appdata.tsv').write_text('34359738368\t1\tcom.tencent.mm/files/db\n')
    (fixture/'manifest/userde.tsv').write_text('4096\t1\tcom.tencent.mm/files/de\n')
    (fixture/'manifest/wechat_external.tsv').write_text(
        '8192\t1\tAndroid/data/com.tencent.mm/files/media.bin\n'
        '1024\t1\tAndroid/media/com.tencent.mm/MicroMsg/video.mp4\n')
    (fixture/'manifest/appdata_u999.tsv').write_text('1073741824\t1\tcom.tencent.mm/files/multiuser.chat\n')
    (fixture/'manifest/userde_u999.tsv').write_text('2048\t1\tcom.tencent.mm/files/multiuser.de\n')
    (fixture/'manifest/wechat_external_u999.tsv').write_text(
        '4096\t1\tAndroid/data/com.tencent.mm/files/multiuser.media\n')
    (fixture/'manifest/apks.tsv').write_text('com.tencent.mm\t/path/base.apk|4294967296:1;\n')
    harness=w/'Checks.kt'
    sources=[w/'Shell.kt',w/'Base64.kt',harness,
             ROOT/'mochictl/app/src/main/java/dev/op15/control/data/SnapDetail.kt',
             ROOT/'mochictl/app/src/main/java/dev/op15/control/data/SubDetail.kt']
    output=w/'classes'
    subprocess.run([str(RUNTIME),'-cp',os.pathsep.join(map(str,libs)),
                    'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler','-no-stdlib','-no-reflect',
                    '-classpath',str(stdlib),'-d',str(output),*map(str,sources)],check=True)
    state=w/'state';state.mkdir()
    env=dict(os.environ,TEST_STATE=str(state),LC_ALL='en_US.UTF-8')
    subprocess.run([str(RUNTIME),'-cp',os.pathsep.join(map(str,[output,stdlib])),
                    'ChecksKt',str(w)],env=env,check=True)
