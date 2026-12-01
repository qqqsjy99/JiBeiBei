#!/usr/bin/env python3
"""Compile and verify the production private capacity cache, without Android."""
from pathlib import Path
import os, subprocess, tempfile
ROOT=Path(__file__).resolve().parents[1]
CACHE=Path.home()/'.gradle/caches/modules-2/files-2.1'
def jar(group,name,version):return next((CACHE/group/name/version).rglob('*.jar'))
stdlib=jar('org.jetbrains.kotlin','kotlin-stdlib','2.3.0')
libs=[jar('org.jetbrains.kotlin','kotlin-compiler-embeddable','2.3.0'),stdlib,
      jar('org.jetbrains.kotlin','kotlin-script-runtime','2.3.0'),
      jar('org.jetbrains.kotlin','kotlin-reflect','1.6.10'),
      jar('org.jetbrains.kotlinx','kotlinx-coroutines-core-jvm','1.9.0'),
      jar('org.jetbrains','annotations','13.0')]
java=ROOT/'tools/jdk/jdk-17.0.21+9/Contents/Home/bin/java'
with tempfile.TemporaryDirectory(prefix='op15-capacity-cache-') as tmp:
    w=Path(tmp)
    (w/'Checks.kt').write_text(r'''import dev.op15.control.data.*
import java.io.File
fun main(args: Array<String>) {
    var n=0
    fun ok(s:String) { println("OK ${++n}: $s") }
    val d=File(args[0],"cache"); val c=CapacityCache(d)
    val k=CapacityCache.key("盘 'x'","snap1","scope1")
    val v=BackupCapacity("盘 'x'","snap1",100000,137000000,130000000,7000000,500000,490000,10000)
    check(c.read(k,v.vid,v.snapshot,100001)==null);ok("cold cache is unknown")
    c.write(k,v);check(c.read(k,v.vid,v.snapshot,100001)==v);ok("large values survive persistent round trip")
    check(CapacityCache(d).read(k,v.vid,v.snapshot,100001)==v);ok("new process instance reuses historical result")
    check(c.readLatest(v.vid)?.snapshot=="snap1");ok("offline summary finds latest cache for one disk")
    c.write(CapacityCache.key(v.vid,"snap2","scope2"),v.copy(snapshot="snap2",checkedAt=100100,matchedKb=90000000))
    check(c.readLatest(v.vid)?.snapshot=="snap2");ok("offline summary chooses latest checked cache")
    check(c.readLatest("another disk")==null);ok("offline summary cannot cross disk")
    check(c.read(k,"different","snap1",100001)==null);ok("different disk rejected")
    check(c.read(k,v.vid,"snap2",100001)==null);ok("different snapshot rejected")
    check(c.read(CapacityCache.key(v.vid,"snap1","scope2"),v.vid,"snap1",100001)==null);ok("selection or policy change cannot reuse")
    check(c.read(k,v.vid,"snap1",186401)==null);ok("expired history rejected")
    check(c.read(k,v.vid,"snap1",99999)==null);ok("future timestamp rejected")
    check(c.read("../escape",v.vid,"snap1",100001)==null);ok("invalid key cannot escape directory")
    File(d,k).writeText("partial");check(c.read(k,v.vid,"snap1",100001)==null);ok("truncated file rejected")
    c.write(k,v.copy(storageRebuild=true));check(c.read(k,v.vid,"snap1",100001)?.storageRebuild==true);ok("maintenance semantics preserved")
    c.write(k,v.copy(selectedKb=-1));check(c.read(k,v.vid,"snap1",100001)==null);ok("negative capacity rejected")
    c.write(k,v);check(d.listFiles()!!.none { it.name.endsWith(".tmp") });ok("publication leaves no partial temporary file")
    c.clear();check(c.read(k,v.vid,"snap1",100001)==null);ok("explicit exclusion invalidation clears history")
    val config=mapOf("BACKUP_APP_DATA" to "1", "AUTO_BACKUP" to "1", "WATCH_INTERVAL" to "6")
    val scope=CapacityCache.scope(config,listOf("b:1:1", "a:1:1"),listOf("DCIM:1"),listOf("ChatBackup:external"))
    check(scope==CapacityCache.scope(config + ("WATCH_INTERVAL" to "8") + ("AUTO_BACKUP" to "0"),listOf("a:1:1", "b:1:1"),listOf("DCIM:1"),listOf("ChatBackup:external")));ok("unrelated settings and enumeration order preserve scope")
    check(scope!=CapacityCache.scope(config + ("BACKUP_APP_DATA" to "0"),listOf("a:1:1", "b:1:1"),listOf("DCIM:1"),listOf("ChatBackup:external")));ok("category switch changes scope")
    c.writeHistory(scope,v)
    check(c.readHistory(v.vid,scope,100001)==v);ok("new snapshot can show explicitly historical comparison")
    check(c.read(CapacityCache.key(v.vid,"snap2",scope),v.vid,"snap2",100001)==null);ok("history cannot satisfy exact snapshot comparison")
    check(c.readHistory("another disk",scope,100001)==null);ok("history cannot cross disk")
    check(c.readHistory(v.vid,scope+"changed",100001)==null);ok("history cannot cross selection")
    check(c.readHistory(v.vid,scope,186401)==null);ok("historical alias expires")
    c.clear();check(c.readHistory(v.vid,scope,100001)==null);ok("explicit exclusion clears cross-snapshot history too")
    check(n==25)
}
''')
    cp=os.pathsep.join(map(str,libs))
    subprocess.run([str(java),'-cp',cp,'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler','-no-stdlib','-no-reflect','-classpath',str(stdlib),'-d',str(w/'checks.jar'),str(ROOT/'mochictl/app/src/main/java/dev/op15/control/data/CapacityCache.kt'),str(w/'Checks.kt')],check=True)
    subprocess.run([str(java),'-cp',str(w/'checks.jar')+os.pathsep+str(stdlib),'ChecksKt',str(w)],check=True)
