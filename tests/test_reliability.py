#!/usr/bin/env python3
"""Offline fault-injection regression; no Android device or real disk is accessed."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]


class Reliability(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='op15-reliability-')
        self.w = Path(self.temp.name)
        for name in ['base', 'sd', 'apps', 'de', 'disk', 'shim', 'apk']:
            (self.w/name).mkdir()
        shutil.copytree(ROOT/'op15backup/lib', self.w/'base/lib')
        shutil.copytree(ROOT/'op15backup/bin', self.w/'base/bin')
        shutil.copy(ROOT/'tests/shim/stat', self.w/'shim/stat')
        self.write_shim('getprop', 'exit 0')
        for name in ['am', 'cmd', 'dumpsys', 'chcon', 'restorecon']:
            self.write_shim(name, 'exit 0')
        self.write_shim('pm', '''
case "$*" in
 'list packages -3 -f') [ "$TEST_APKS" = 1 ] && echo "package:$TEST_WORK/apk/base.apk=com.test.app"; exit 0 ;;
 'list packages -3') [ "$TEST_APKS" = 1 ] && echo package:com.test.app; exit 0 ;;
 'list packages')
   if [ "$TEST_MANY" = 1 ]; then i=0; while [ "$i" -lt 100 ]; do echo package:com.test.$i; i=$((i+1)); done
   elif [ -f "$TEST_WORK/installed" ]; then echo package:com.test.app; fi
   [ ! -f "$TEST_WORK/installed-wechat" ] || echo package:com.tencent.mm
   exit 0 ;;
 'install-existing --user 0 com.test.app') exit 1 ;;
 install* ) echo "$*" >> "$TEST_WORK/install.log"; touch "$TEST_WORK/installed"; exit 0 ;;
 *)
   [ ! -f "$TEST_WORK/installed" ] || echo package:com.test.app
   [ ! -f "$TEST_WORK/installed-wechat" ] || echo package:com.tencent.mm
   exit 0 ;;
esac
''')
        self.env = dict(os.environ, PATH=str(self.w/'shim')+':'+os.environ['PATH'],
                        OP15_BASE=str(self.w/'base'), OP15_SDCARD_ROOT=str(self.w/'sd'),
                        OP15_APPDATA_DIR=str(self.w/'apps'), OP15_USERDE_DIR=str(self.w/'de'),
                        OP15_CE_UNLOCKED='1', OP15_SH='/bin/sh', TEST_WORK=str(self.w),
                        TEST_APKS='0', TEST_MANY='0', LC_ALL='C', OP15_APK_TMP=str(self.w/'restore-apks'))
        self.conf = dict(SSD_MOUNT=str(self.w/'disk'), BACKUP_NAME='OP15Backup',
                         BACKUP_APP_DATA='0', BACKUP_DE='0', BACKUP_APKS='0',
                         FULL_EVERY='6', KEEP_FULL='1', NOTIFY='0', AUTO_BACKUP='0',
                         RESTORE_VERIFY_OWNER='0', APP_BLACKLIST='com.skip.me')
        self.config()
        (self.w/'sd/note.txt').write_text('valuable user data')
        self.snaps = self.w/'disk/OP15Backup/snapshots'

    def tearDown(self):
        self.temp.cleanup()

    def write_shim(self, name, text):
        p = self.w/'shim'/name
        p.write_text('#!/bin/sh\n'+text+'\n')
        p.chmod(0o755)

    def config(self, **changes):
        self.conf.update(changes)
        (self.w/'base/config.conf').write_text(''.join(f'{k}="{v}"\n' for k,v in self.conf.items()))

    def run_cmd(self, *args, expect=0):
        r = subprocess.run(['/bin/sh', str(self.w/'base/bin/op15backup'), *args],
                           env=self.env, text=True, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=30)
        self.assertEqual(r.returncode, expect, r.stdout[-6000:])
        return r.stdout

    def run_bg(self, *args, expect=0):
        r = subprocess.run(['/bin/sh', str(self.w/'base/bin/op15bg'), '--child', *args],
                           env=self.env, text=True, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=60)
        self.assertEqual(r.returncode, expect, r.stdout[-6000:])
        return r.stdout

    def latest(self):
        return sorted(p for p in self.snaps.iterdir() if not p.name.startswith('.'))[-1]

    def lock(self):
        d = self.w/'base/state/backup.lock'
        d.mkdir(parents=True, exist_ok=True)
        (d/'pid').write_text(str(os.getpid()))

    def appdata(self):
        self.config(BACKUP_APP_DATA='1')
        d = self.w/'apps/com.test.app/files'
        d.mkdir(parents=True)
        (d/'db').write_text('important application state')
        return d/'db'

    def capacity(self):
        return dict(line.split('=', 1) for line in self.run_cmd('backup-plan').splitlines() if '=' in line)

    def enable_fast_capacity(self):
        # BSD find has no printf. Translate only that action for a realistic
        # traversal/filter test while preserving find failures and selection.
        p = self.w/'shim/find'
        p.write_text('''#!/usr/bin/env python3
import os,subprocess,sys
args=sys.argv[1:]
if '-printf' not in args:
    os.execv('/usr/bin/find',['find']+args)
i=args.index('-printf');fmt=args[i+1]
if fmt=='':
    os.execv('/usr/bin/find',['find']+args[:i]+['-print'])
r=subprocess.run(['/usr/bin/find']+args[:i]+['-print0']+args[i+2:],stdout=subprocess.PIPE)
for raw in r.stdout.split(b'\\0'):
    if not raw:continue
    try:
        path=os.fsdecode(raw);st=os.stat(path)
        sys.stdout.write(str(st.st_size)+'\\t'+str(st.st_mtime)+'\\t'+path+'\\n')
    except OSError:sys.exit(1)
sys.exit(r.returncode)
''')
        p.chmod(0o755)

    def private_vault_is_not_generic_archive(self, fast):
        self.config(BACKUP_APP_DATA='1', BACKUP_DE='1', BACKUP_FILES='0')
        for root in ['apps', 'de']:
            for directory in ['files', 'cache', 'code_cache', 'Code Cache', 'no_backup', 'files/cache']:
                f = self.w/root/'com.oplus.encryption'/directory/'payload'
                f.parent.mkdir(parents=True, exist_ok=True)
                f.write_bytes((root + directory).encode().ljust(1024, b'x'))
        self.appdata().write_bytes(b'a'*1024)
        cache = self.w/'apps/com.test.app/cache'; cache.mkdir()
        (cache/'noise').write_bytes(b'x'*8192)
        legacy = self.capacity()
        self.assertEqual((legacy['selected_kb'], legacy['selected_items']), ('1', '1'))
        if fast:
            self.enable_fast_capacity()
            current = self.capacity()
            for key in ['selected_kb', 'pending_kb', 'selected_items']:
                self.assertEqual(current[key], legacy[key], key)
        self.run_cmd('backup')
        for kind in ['appdata', 'userde']:
            manifest = (self.latest()/f'manifest/{kind}.tsv').read_text()
            self.assertNotIn('com.oplus.encryption/', manifest)
            self.assertNotIn('com.test.app/cache/noise', manifest)

    def test_private_vault_is_excluded_from_generic_archive(self):
        self.private_vault_is_not_generic_archive(False)

    def test_private_vault_is_excluded_from_fast_capacity(self):
        self.private_vault_is_not_generic_archive(True)

    def enable_test_vault(self, export_rc=0):
        vault = self.w/'vault-data'
        (vault/'databases').mkdir(parents=True)
        (vault/'shared_prefs').mkdir(parents=True)
        (vault/'databases/encryption.db').write_text('sqlite fixture')
        (vault/'shared_prefs/encrypted_key_sp.xml').write_text('<map/>')
        apk = self.w/'apk/vault-worker.apk'
        apk.write_text('fixture apk')
        pm = self.w/'shim/pm'
        pm.write_text(pm.read_text().replace(
            'case "$*" in\n',
            'case "$*" in\n'
            " 'path dev.op15.control') echo \"package:$TEST_APK_TMP/vault-worker.apk\"; exit 0 ;;\n",
            1,
        ))
        self.write_shim('app_process', f'''
calls="$TEST_WORK/vault-calls"
mode=""
target=""
progress=""
for arg in "$@"; do
  case "$arg" in
    scan|export) mode="$arg" ;;
    target=*) target=${{arg#target=}} ;;
    progress=*) progress=${{arg#progress=}} ;;
  esac
done
echo "$mode" >> "$calls"
if [ "$mode" = export ]; then
  mkdir -p "$target"
  printf 'playable-video' > "$target/fixture.mp4"
  [ -z "$progress" ] || printf 'st=done\\nph=视频原件已导出\\nitem=vault:done\\ndone=13\\ntotal=13\\nspeed=0\\npc=100\\neta=0\\nscan=0\\nscope=backup\\nprocessed=13\\nplanned=1\\nselected_kb=1\\nmatched_kb=1\\npending_kb=0\\nfree_kb=0\\n' > "$progress"
fi
exit {export_rc}
''')
        self.env['OP15_VAULT_DATA'] = str(vault)
        self.env['TEST_APK_TMP'] = str(self.w/'apk')
        self.config(BACKUP_VAULT_VIDEO_ORIGINALS='1')

    def vault_calls(self):
        p = self.w/'vault-calls'
        return p.read_text().splitlines() if p.exists() else []

    def test_backup_chain_exports_selected_private_vault_video(self):
        self.enable_test_vault()
        out = self.run_cmd('backup')
        self.assertIn('继续处理本次已勾选的私密保险箱视频原件', out)
        self.assertEqual(self.vault_calls(), ['export'])
        self.assertEqual(
            (self.w/'disk/OP15Backup/可播放媒体/私密保险箱视频/fixture.mp4').read_text(),
            'playable-video',
        )
        self.assertIn('scan_warn=0', (self.latest()/'meta.conf').read_text())

    def test_backup_chain_keeps_one_running_bar_until_vault_finishes(self):
        self.enable_test_vault()
        self.write_shim('app_process', '''
calls="$TEST_WORK/vault-calls"
mode=""
target=""
progress=""
chain=""
start_pc=""
end_pc=""
for arg in "$@"; do
  case "$arg" in
    scan|export) mode="$arg" ;;
    target=*) target=${arg#target=} ;;
    progress=*) progress=${arg#progress=} ;;
    chain=*) chain=${arg#chain=} ;;
    start_pc=*) start_pc=${arg#start_pc=} ;;
    end_pc=*) end_pc=${arg#end_pc=} ;;
  esac
done
echo "$mode" >> "$calls"
if [ "$mode" = export ]; then
  printf '%s %s %s\n' "$chain" "$start_pc" "$end_pc" > "$TEST_WORK/vault-progress-args"
  cp "$TEST_WORK/base/state/progress" "$TEST_WORK/ordinary-progress"
  mkdir -p "$target"
  printf 'playable-video' > "$target/fixture.mp4"
  printf 'st=running\\nph=正在导出可播放视频原件\\nitem=vault:videos\\ndone=5\\ntotal=10\\nspeed=1\\npc=95\\neta=1\\nscan=0\\nscope=backup\\nprocessed=5\\nplanned=1\\nselected_kb=10\\nmatched_kb=5\\npending_kb=5\\nfree_kb=0\\n' > "$progress"
fi
exit 0
''')
        self.run_cmd('backup')
        self.assertEqual(
            (self.w/'vault-progress-args').read_text().strip(),
            '1 90 99',
        )
        ordinary = dict(
            line.split('=', 1)
            for line in (self.w/'ordinary-progress').read_text().splitlines()
        )
        self.assertEqual(ordinary['st'], 'running')
        self.assertEqual(ordinary['pc'], '90')
        final = dict(
            line.split('=', 1)
            for line in (self.w/'base/state/progress').read_text().splitlines()
        )
        self.assertEqual(final['st'], 'done')
        self.assertEqual(final['pc'], '100')
        self.assertEqual(final['item'], 'vault:done')

    def test_backup_chain_skips_vault_when_not_selected(self):
        self.enable_test_vault()
        self.config(BACKUP_VAULT_VIDEO_ORIGINALS='0')
        out = self.run_cmd('backup')
        self.assertIn('私密保险箱视频原件未勾选', out)
        self.assertEqual(self.vault_calls(), [])
        self.assertIn('scan_warn=0', (self.latest()/'meta.conf').read_text())

    def test_failed_or_locked_snapshot_never_starts_vault_export(self):
        self.enable_test_vault()
        self.lock()
        out = self.run_cmd('backup', expect=3)
        self.assertIn('已有备份任务', out)
        self.assertEqual(self.vault_calls(), [])

    def test_vault_export_starts_before_the_chain_releases_the_task_lock(self):
        self.enable_test_vault()
        self.write_shim('app_process', '''
calls="$TEST_WORK/vault-calls"
mode=""
target=""
progress=""
for arg in "$@"; do
  case "$arg" in
    scan|export) mode="$arg" ;;
    target=*) target=${arg#target=} ;;
    progress=*) progress=${arg#progress=} ;;
  esac
done
echo "$mode" >> "$calls"
if [ "$mode" = export ]; then
  [ -s "$TEST_WORK/base/state/backup.lock/pid" ] || exit 41
  mkdir -p "$target"
  printf 'playable-video' > "$target/fixture.mp4"
  [ -z "$progress" ] || printf 'st=done\\nph=视频原件已导出\\nitem=vault:done\\ndone=13\\ntotal=13\\nspeed=0\\npc=100\\neta=0\\nscan=0\\nscope=backup\\nprocessed=13\\nplanned=1\\nselected_kb=1\\nmatched_kb=1\\npending_kb=0\\nfree_kb=0\\n' > "$progress"
fi
exit 0
''')
        out = self.run_cmd('backup')
        self.assertIn('继续处理本次已勾选的私密保险箱视频原件', out)
        self.assertEqual(self.vault_calls(), ['export'])
        self.assertFalse((self.w/'base/state/backup.lock').exists())

    def test_vault_component_failure_warns_after_snapshot_is_committed(self):
        self.enable_test_vault()
        (self.w/'vault-data/shared_prefs/encrypted_key_sp.xml').unlink()
        out = self.run_cmd('backup', expect=6)
        self.assertIn('视频读取密钥或导出组件不可用', out)
        self.assertEqual(self.vault_calls(), [])
        self.assertEqual(
            next(line for line in (self.w/'base/state/progress').read_text().splitlines() if line.startswith('item=')),
            'item=backup:warning',
        )
        self.assertTrue(list(self.snaps.iterdir()))

    def test_automatic_backup_uses_the_same_vault_chain(self):
        self.enable_test_vault()
        self.run_bg('backup', '--auto')
        self.assertEqual(self.vault_calls(), ['export'])
        self.assertTrue((self.w/'disk/OP15Backup/可播放媒体/私密保险箱视频/fixture.mp4').exists())

    def test_specialized_backup_commands_do_not_append_vault_export(self):
        self.appdata()
        self.enable_test_vault()
        self.config(BACKUP_VAULT_VIDEO_ORIGINALS='0')
        self.run_cmd('backup')
        self.config(BACKUP_VAULT_VIDEO_ORIGINALS='1')
        for args in [
            ('backup', '--files-only'),
            ('backup', '--apps-only'),
            ('backup', '--only-app=com.test.app'),
        ]:
            out = self.run_cmd(*args)
            self.assertIn('本次不追加私密保险箱视频原件', out)
        self.assertEqual(self.vault_calls(), [])

    def test_blacklist_configuration_is_locked_and_rejects_shell_syntax(self):
        self.config(APP_BLACKLIST='com.oplus.encryption com.oplus.aiunit')
        self.run_cmd('setconf', 'APP_BLACKLIST', 'com.oplus.aiunit')
        text = (self.w/'base/config.conf').read_text()
        self.assertIn('APP_BLACKLIST="com.oplus.aiunit"', text)
        for value in ['com.test;touch /tmp/unsafe', '$(id)', 'com.test"', 'com.test\nBAD=1']:
            self.run_cmd('setconf', 'APP_BLACKLIST', value, expect=2)
        self.assertEqual((self.w/'base/config.conf').read_text(), text)
        self.lock()
        self.run_cmd('setconf', 'APP_BLACKLIST', '', expect=3)
        self.assertEqual((self.w/'base/config.conf').read_text(), text)

    def test_fast_capacity_matches_normal_and_preserves_selection(self):
        self.appdata().write_bytes(b'a'*4096)
        (self.w/'sd/note.txt').write_bytes(b's'*8192)
        (self.w/'installed').touch()
        self.run_cmd('backup')
        (self.w/'apps/com.test.app/files/db').write_bytes(b'b'*5120)
        expected=self.capacity()
        self.enable_fast_capacity()
        actual=self.capacity()
        for key in ['selected_kb','matched_kb','pending_kb','selected_items','matched_items','pending_items']:
            self.assertEqual(actual[key],expected[key],key)
        self.run_cmd('select','data','com.test.app','0')
        self.assertEqual(self.capacity()['selected_kb'],'8')
        self.assertFalse(list((self.w/'base/state').glob('.capacity.*')))

    def test_fast_capacity_prunes_cache_and_keeps_business_database(self):
        f=self.appdata();f.write_bytes(b'a'*4096)
        for name in ['cache','code_cache','Code Cache','no_backup']:
            d=f.parent/name;d.mkdir();(d/'noise').write_bytes(b'x'*8192)
        self.config(BACKUP_FILES='0')
        self.enable_fast_capacity()
        p=self.capacity()
        self.assertEqual((p['selected_kb'],p['selected_items']),('4','1'))

    def test_fast_capacity_find_failure_cannot_publish_partial_result(self):
        self.enable_fast_capacity()
        p=self.w/'shim/find';s=p.read_text().replace("args=sys.argv[1:]", "args=sys.argv[1:]\nif os.environ['TEST_WORK']+'/sd' in args:sys.exit(1)")
        p.write_text(s)
        out=self.run_cmd('backup-plan',expect=1)
        self.assertNotIn('selected_kb=',out)
        self.assertFalse(list((self.w/'base/state').glob('.capacity.*')))

    def test_capacity_shards_keep_all_selected_roots_and_ignore_inherited_rows(self):
        self.appdata().write_bytes(b'a'*4096)
        for i in range(12):
            d=self.w/f'apps/com.test.shard{i}/files';d.mkdir(parents=True);(d/'db').write_bytes(b'b'*1024)
        self.run_cmd('backup')
        # Old unselected historical packages must not affect live selected totals.
        with (self.latest()/'manifest/appdata.tsv').open('a') as f:
            for i in range(10000):f.write(f'9999999\t100\tcom.historical.unselected/file{i}\n')
        expected=self.capacity()
        self.enable_fast_capacity()
        actual=self.capacity()
        for key in ['selected_kb','matched_kb','pending_kb','selected_items','matched_items','pending_items']:
            self.assertEqual(actual[key],expected[key],key)
        self.assertFalse(list((self.w/'base/state').glob('.capacity.*')))

    def test_capacity_one_ce_shard_error_cannot_publish_success(self):
        self.appdata()
        self.enable_fast_capacity()
        p=self.w/'shim/find'
        p.write_text(p.read_text().replace('sys.exit(r.returncode)',
            "sys.exit(1 if os.environ['TEST_WORK']+'/apps/com.test.app' in args else r.returncode)"))
        out=self.run_cmd('backup-plan',expect=1)
        self.assertNotIn('selected_kb=',out)
        self.assertFalse(list((self.w/'base/state').glob('.capacity.*')))

    def test_fast_prepare_backup_matches_legacy_manifest_and_restore(self):
        self.appdata().write_bytes(b'a'*4096)
        self.enable_fast_capacity()
        self.run_cmd('backup')
        snap=self.latest()
        manifest=(snap/'manifest/appdata.tsv').read_text()
        self.assertIn('com.test.app/files/db',manifest)
        (self.w/'apps/com.test.app/files/db').write_bytes(b'b'*8192)
        self.run_cmd('backup')
        self.run_cmd('restore','latest','--yes')
        self.assertEqual((self.w/'apps/com.test.app/files/db').read_bytes(),b'b'*8192)
        self.assertFalse(list((self.w/'base/state').glob('.mf.prepare.*')))

    def test_fast_prepare_find_failure_keeps_previous_snapshot_and_diagnostic(self):
        self.appdata()
        self.run_cmd('backup')
        before=list(self.snaps.iterdir())
        self.enable_fast_capacity()
        p=self.w/'shim/find'
        p.write_text(p.read_text().replace("sys.exit(r.returncode)",
            "sys.exit(1 if os.environ['TEST_WORK']+'/apps/com.test.app' in args else r.returncode)"))
        out=self.run_cmd('backup',expect=1)
        self.assertIn('应用文件及属性列举',out)
        self.assertEqual(sorted(self.snaps.iterdir()),sorted(before))
        self.assertTrue(list((self.w/'base/logs').glob('scan-*.log')))
        self.assertFalse(list((self.w/'base/state').glob('.mf.prepare.*')))

    def test_capacity_deadline_reports_timeout_without_success(self):
        self.write_shim('timeout', 'printf "%s\\n" "$*" > "$TEST_WORK/timeout-args"; exit 124')
        out=self.run_cmd('backup-plan',expect=124)
        self.assertIn('超过时限',out)
        self.assertNotIn('selected_kb=',out)
        self.assertIn('-s KILL 52', (self.w/'timeout-args').read_text())
        self.assertFalse(list((self.w/'base/state').glob('.capacity.*')))

    def test_clear_progress_removes_only_stale_task_scratch(self):
        state=self.w/'base/state'
        state.mkdir()
        (state/'progress').write_text('st=running\npc=75\n')
        (state/'task.done').write_text('130\n')
        (state/'.prog.stage').write_text('0 5 0\n')
        (state/'.config.clean.123').write_text('scratch')
        (state/'.capacity.ABCDEF').mkdir()
        (state/'.detail-keep.raw').write_text('content cache')
        snap=self.w/'disk/OP15Backup/snapshots/keep'
        snap.mkdir(parents=True)
        selection=self.w/'base/selection.tsv'
        selection.write_text('data\tcom.keep\n')
        log=self.w/'base/state/task.log'
        log.write_text('task history')
        wechat=self.w/'base/state/wechat-auto.conf'
        wechat.write_text('st=running\nmode=backup\npc=75\npid=99999999\n')
        out=self.run_cmd('clear-progress')
        self.assertIn('备份、日志和备份范围均保留',out)
        self.assertFalse((state/'progress').exists())
        self.assertFalse((state/'task.done').exists())
        self.assertFalse((state/'.prog.stage').exists())
        self.assertFalse((state/'.config.clean.123').exists())
        self.assertFalse((state/'.capacity.ABCDEF').exists())
        self.assertTrue((state/'.detail-keep.raw').exists())
        self.assertTrue(snap.exists())
        self.assertEqual(selection.read_text(),'data\tcom.keep\n')
        self.assertEqual(log.read_text(),'task history')
        self.assertFalse(wechat.exists())

    def test_clear_progress_refuses_active_task(self):
        state=self.w/'base/state'
        state.mkdir()
        (state/'progress').write_text('st=running\n')
        self.lock()
        out=self.run_cmd('clear-progress',expect=3)
        self.assertIn('任务运行中',out)
        self.assertEqual((state/'progress').read_text(),'st=running\n')

    def media_export_path(self, snapshot_id, relative_path):
        out=self.run_cmd('media-export',snapshot_id,relative_path)
        line=next((x for x in out.splitlines() if x.startswith('file=')),'')
        self.assertTrue(line,out)
        return Path(line.removeprefix('file='))

    def test_media_export_reads_archived_original_without_live_file(self):
        source=self.w/'sd/DCIM/Camera/original.jpg'
        source.parent.mkdir(parents=True)
        payload=b'\xff\xd8archive-photo\xff\xd9'*80
        source.write_bytes(payload)
        self.run_cmd('backup')
        snapshot=self.latest().name
        source.unlink()
        preview_root=self.w/'preview'
        self.env['OP15_PREVIEW_ROOT']=str(preview_root)
        exported=self.media_export_path(snapshot,'DCIM/Camera/original.jpg')
        self.assertEqual(exported.read_bytes(),payload)
        self.assertIn(exported,list(preview_root.iterdir()))
        self.media_export_path(snapshot,'DCIM/Camera/original.jpg')
        self.run_cmd('media-export',snapshot,'../outside.jpg',expect=2)
        self.run_cmd('media-export',snapshot,'DCIM/Camera/missing.jpg',expect=1)

    def test_media_export_split_archives_and_incremental_chain_select_target_version(self):
        source=self.w/'sd/Movies/clip.mp4'
        source.parent.mkdir(parents=True)
        old=b'old-video-data'*300
        new=b'new-video-data'*420
        source.write_bytes(old)
        self.config(SPLIT_TAR='1',SPLIT_SIZE='1k',FULL_EVERY='99',KEEP_FULL='9')
        self.run_cmd('backup')
        first=self.latest().name
        source.write_bytes(new)
        self.run_cmd('backup')
        second=self.latest().name
        self.assertNotEqual(first,second)
        self.env['OP15_PREVIEW_ROOT']=str(self.w/'preview')
        self.assertEqual(self.media_export_path(first,'Movies/clip.mp4').read_bytes(),old)
        self.assertEqual(self.media_export_path(second,'Movies/clip.mp4').read_bytes(),new)

    def test_media_export_all_builds_directly_browsable_mirror(self):
        media = {
            'Pictures/Camera/photo.jpg': b'photo-bytes' * 40,
            'Movies/OnePlus Share/clip.mp4': b'video-bytes' * 80,
            'Music/Recordings/voice.aac': b'audio-bytes' * 60,
        }
        for rel,payload in media.items():
            path=self.w/'sd'/rel
            path.parent.mkdir(parents=True,exist_ok=True)
            path.write_bytes(payload)
        (self.w/'sd/Documents').mkdir()
        (self.w/'sd/Documents/document.txt').write_text('not media')
        (self.w/'sd/Music/.thumbnails/preview.jpg').parent.mkdir(parents=True)
        (self.w/'sd/Music/.thumbnails/preview.jpg').write_bytes(b'thumbnail')
        (self.w/'sd/Movies/empty.mp4').write_bytes(b'')
        self.run_cmd('backup')
        snapshot=self.latest().name
        out=self.run_cmd('media-export-all',snapshot)
        mirror=self.w/f'disk/OP15Backup/可播放媒体/{snapshot}'
        self.assertIn(f'dir={mirror}',out)
        for rel,payload in media.items():
            self.assertEqual((mirror/rel).read_bytes(),payload)
        self.assertFalse((mirror/'Documents/document.txt').exists())
        self.assertFalse((mirror/'Music/.thumbnails/preview.jpg').exists())
        self.assertFalse((mirror/'Movies/empty.mp4').exists())
        self.assertTrue((mirror/'.complete').is_file())
        reused=self.run_cmd('media-export-all',snapshot)
        self.assertIn('reused=1',reused)

    def test_capacity_new_matching_changed_deleted_and_unselected(self):
        (self.w/'sd/note.txt').write_bytes(b'a'*4096)
        (self.w/'sd/other').mkdir()
        (self.w/'sd/other/old').write_bytes(b'b'*8192)
        p = self.capacity()
        self.assertEqual((p['selected_kb'], p['matched_kb'], p['pending_kb']), ('12','0','12'))
        self.run_cmd('backup')
        self.assertEqual(self.capacity()['pending_kb'], '0')
        (self.w/'sd/note.txt').write_bytes(b'c'*5120)
        p = self.capacity()
        self.assertEqual((p['selected_kb'],p['matched_kb'],p['pending_kb']), ('13','8','5'))
        self.run_cmd('select', 'dir', 'other', '0')
        self.assertEqual(self.capacity()['selected_kb'], '5')
        (self.w/'sd/note.txt').unlink()
        self.assertEqual(self.capacity()['selected_items'], '0')

    def test_capacity_is_readonly_and_does_not_overwrite_progress(self):
        self.run_cmd('backup')
        before = {str(p.relative_to(self.snaps)):p.read_bytes() for p in self.snaps.rglob('*') if p.is_file()}
        progress = self.w/'base/state/progress'
        progress_before = progress.read_bytes()
        selection = self.w/'base/selection.tsv'
        selection.unlink(missing_ok=True)
        self.capacity()
        self.assertFalse(selection.exists())
        self.assertEqual(progress.read_bytes(), progress_before)
        self.assertEqual(before, {str(p.relative_to(self.snaps)):p.read_bytes() for p in self.snaps.rglob('*') if p.is_file()})
        self.assertFalse(list((self.w/'base/state').glob('.capacity.*')))

    def test_capacity_respects_category_switch_and_explicit_removal(self):
        (self.w/'sd/note.txt').write_bytes(b'a'*4096)
        self.run_cmd('backup')
        self.run_cmd('rmitem','file','note.txt')
        self.assertEqual(self.capacity()['selected_kb'], '0')
        self.config(BACKUP_FILES='0')
        self.assertEqual(self.capacity()['selected_items'], '0')

    def test_capacity_rotation_keeps_matching_bytes_but_counts_required_rewrite(self):
        (self.w/'sd/note.txt').write_bytes(b'a'*4096)
        self.config(FULL_EVERY='0')
        self.run_cmd('backup')
        plan=self.capacity()
        self.assertEqual((plan['matched_kb'],plan['pending_kb']),('4','4'))
        self.run_cmd('backup')
        progress=dict(line.split('=',1) for line in (self.w/'base/state/progress').read_text().splitlines())
        self.assertEqual((progress['matched_kb'],progress['pending_kb']),('4','4'))
        self.assertEqual(progress['storage_rebuild'],'1')

    def test_capacity_refuses_active_task(self):
        self.lock()
        self.run_cmd('backup-plan', expect=3)
        self.assertFalse(list((self.w/'base/state').glob('.capacity.*')))

    def test_capacity_apk_and_selected_ce_de_totals(self):
        self.appdata().write_bytes(b'a'*4096)
        (self.w/'de/com.test.app').mkdir()
        (self.w/'de/com.test.app/db').write_bytes(b'd'*2048)
        (self.w/'apk/base.apk').write_bytes(b'p'*8192)
        (self.w/'installed').touch()
        self.env['TEST_APKS'] = '1'
        self.config(BACKUP_DE='1', BACKUP_APKS='1', BACKUP_FILES='0')
        p = self.capacity()
        self.assertEqual((p['selected_kb'], p['pending_kb']), ('14','14'))
        self.run_cmd('backup')
        self.assertEqual(self.capacity()['matched_kb'], '14')
        self.run_cmd('select','data','com.test.app','0')
        self.assertEqual(self.capacity()['selected_kb'], '8')

    def test_capacity_counts_native_wechat_even_when_chatbackup_exists(self):
        self.appdata().write_bytes(b'x'*4096)
        p=self.w/'apps/com.tencent.mm/files';p.mkdir(parents=True)
        (p/'messages').write_bytes(b'm'*8192)
        self.config(BACKUP_FILES='0')
        self.run_cmd('backup')
        self.make_wechat_external()
        self.run_cmd('external-policy','disk','external')
        plan=self.capacity()
        self.assertEqual((plan['selected_kb'],plan['matched_kb']),('12','12'))

    def test_all_category_scans_precede_any_payload_archive(self):
        self.appdata()
        self.write_shim('tar', 'echo invoked >> "$TEST_WORK/tar-invoked"; /usr/bin/tar "$@"')
        self.write_shim('find', 'case "$1" in "$TEST_WORK/sd") exit 1 ;; esac; /usr/bin/find "$@"')
        self.run_cmd('backup',expect=1)
        self.assertFalse((self.w/'tar-invoked').exists())
        self.assertFalse(list(self.snaps.glob('*-full')))

    def test_capacity_large_sizes_use_awk_without_byte_overflow(self):
        sparse = self.w/'sd/large'
        with sparse.open('wb') as f: f.truncate(8*1024**3)
        p = self.capacity()
        self.assertEqual(p['pending_kb'], str(8*1024**2))
        self.assertEqual(p['selected_items'], '2')

    def test_planned_eta_uses_all_categories_and_hides_during_verification(self):
        samples = self.progress_script("""
prog_init 0 test; prog_backup_plan 1 0 1 0
_prog_put "$STATE/.prog.bytes-plan" 10000
prog_source_cur 4000
prog_publish 2000 100 running
echo '@@sample@@'; cat "$PROG"
prog_scan 1; prog_publish 2000 100 running
echo '@@sample@@'; cat "$PROG"
prog_scan 0; prog_source_cur 0
prog_publish 0 100 running
echo '@@sample@@'; cat "$PROG"
""")
        self.assertEqual(samples[0]['eta'], '80')
        self.assertEqual(samples[0]['processed'], '2000')
        self.assertEqual(samples[1]['eta'], '0')
        self.assertEqual(samples[2]['processed'], '0') # failed archive discarded
        self.assertGreaterEqual(int(samples[2]['pc']), int(samples[0]['pc']))

    def test_planned_capture_counts_source_once_not_tar_overhead(self):
        self.appdata().write_bytes(b'x'*4096)
        self.config(BACKUP_FILES='0')
        self.run_cmd('backup')
        progress = dict(line.split('=',1) for line in (self.w/'base/state/progress').read_text().splitlines())
        self.assertEqual(progress['planned'], '1')
        self.assertEqual(progress['total'], '4')
        self.assertEqual(progress['processed'], '4')
        self.assertGreater(int(progress['done']), 4)
        self.assertEqual(progress['pc'], '100')

    def test_log_pages_cover_entire_file_in_chronological_order(self):
        (self.w/'base/state').mkdir(parents=True, exist_ok=True)
        task = self.w/'base/state/task.log'
        task.write_text(''.join(f'[11-20 14:00:00] line-{i:03d}\n' for i in range(1, 251)))
        pages = [self.run_cmd('log-read', 'task', str(i), '', 'all') for i in range(3)]
        bodies = [p.split('@@logbody@@\n', 1)[1].splitlines() for p in pages]
        self.assertIn('log_count=250', pages[0])
        self.assertEqual([len(b) for b in bodies], [100, 100, 50])
        self.assertTrue(bodies[0][0].endswith('line-151'))
        self.assertTrue(bodies[2][-1].endswith('line-050'))
        self.assertEqual(bodies[2]+bodies[1]+bodies[0], task.read_text().splitlines())

    def test_log_search_and_warning_filter_scan_beyond_latest_tail(self):
        (self.w/'base/state').mkdir(parents=True, exist_ok=True)
        task = self.w/'base/state/task.log'
        task.write_text('[11-20 10:00:00] !! capture [literal].* failed\n'+''.join(f'normal {i}\n' for i in range(350)))
        result = self.run_cmd('log-read', 'task', '0', '[literal].*', 'all')
        self.assertIn('log_count=1', result)
        self.assertIn('!! capture [literal].* failed', result)
        warning = self.run_cmd('log-read', 'task', '0', '', 'warning')
        self.assertIn('log_count=1', warning)
        self.assertNotIn('normal 0', warning)
        self.assertIn('log_count=0', self.run_cmd('log-read', 'task', '0', 'absent', 'all'))

    def test_log_clear_all_preserves_snapshots_policy_and_task_state(self):
        self.run_cmd('backup')
        saved = {p: p.read_bytes() for p in self.snaps.rglob('*') if p.is_file()}
        base = self.w/'base'
        state = base/'state'
        protected = [base/'config.conf', base/'selection.tsv', base/'external-policy.tsv', state/'task.done', state/'progress', state/'disk-registry.tsv']
        for p in protected:
            if not p.exists(): p.write_text('preserved test state')
        originals = {p:p.read_bytes() for p in protected}
        logs = base/'logs'
        for name in ['op15backup-20261120.log', 'scan-20261120-111.log', 'source-changes-20261120-222.log']:
            (logs/name).write_text('diagnostic content')
        (logs/'unrelated.txt').write_text('unrelated content')
        (state/'task.log').write_text('task detail')
        self.run_cmd('log-clear', 'all')
        for p, data in {**saved, **originals}.items(): self.assertEqual(p.read_bytes(), data, str(p))
        self.assertEqual((logs/'unrelated.txt').read_text(), 'unrelated content')
        self.assertEqual((state/'task.log').read_text(), '')
        for p in logs.glob('*.log'): self.assertEqual(p.read_text(), '')

    def test_log_clear_refuses_active_task_without_truncating(self):
        (self.w/'base/state').mkdir(parents=True, exist_ok=True)
        task = self.w/'base/state/task.log'; task.write_text('active backup output')
        self.lock()
        self.run_cmd('log-clear', 'all', expect=3)
        self.assertEqual(task.read_text(), 'active backup output')
        self.assertEqual((self.w/'base/state/backup.lock/pid').read_text(), str(os.getpid()))

    def test_log_commands_reject_paths_symlinks_and_invalid_pages(self):
        secret = self.w/'private'; secret.write_text('must not clear')
        (self.w/'base/logs').mkdir(parents=True, exist_ok=True)
        link = self.w/'base/logs/op15backup-20261120.log'; link.symlink_to(secret)
        self.run_cmd('log-clear', '../config.conf', expect=2)
        self.run_cmd('log-read', '../config.conf', '0', '', 'all', expect=2)
        self.run_cmd('log-read', 'task', '-1', '', 'all', expect=2)
        self.run_cmd('log-read', 'task', '999999999999999', '', 'all', expect=2)
        self.run_cmd('log-read', link.name, '0', '', 'all', expect=1)
        self.run_cmd('log-clear', link.name, expect=2)
        self.run_cmd('log-clear', 'all')
        self.assertEqual(secret.read_text(), 'must not clear')
        self.assertNotIn(link.name, self.run_cmd('log-list'))

    def test_log_clear_keeps_open_descriptor_and_future_output_visible(self):
        (self.w/'base/state').mkdir(parents=True, exist_ok=True)
        task = self.w/'base/state/task.log'; task.write_text('old output\n')
        inode = task.stat().st_ino
        with task.open('a') as watcher:
            self.run_cmd('log-clear', 'task')
            watcher.write('future output\n'); watcher.flush()
        self.assertEqual(task.stat().st_ino, inode)
        self.assertEqual(task.read_text(), 'future output\n')
        listing = self.run_cmd('log-list').splitlines()[0].split('\t')
        self.assertEqual(listing[:2], ['task', 'task'])
        self.assertEqual(int(listing[2]), len('future output\n'))

    def test_selection_app_preserves_old_manifest_and_reselects_changes(self):
        db = self.appdata()
        self.run_cmd('backup')
        base = self.latest()
        before = (base/'manifest/appdata.tsv').read_text()
        self.run_cmd('select','data','com.test.app','0')
        db.write_text('changed while not selected')
        self.run_cmd('backup')
        snap = self.latest()
        self.assertEqual((snap/'manifest/appdata.tsv').read_text(), before)
        self.assertFalse((snap/'appdata/com.test.app.tar').exists())
        self.assertFalse((snap/'deleted/appdata.txt').exists())
        self.assertIn('retained', (snap/'scan-report-appdata.tsv').read_text())
        self.run_cmd('select','data','com.test.app','1')
        self.run_cmd('backup')
        self.assertNotEqual((self.latest()/'manifest/appdata.tsv').read_text(), before)
        self.assertTrue((self.latest()/'appdata/com.test.app.tar').exists())

    def test_selection_directory_with_spaces_is_retained_without_deletion(self):
        folder = self.w/'sd/Family Photos'
        folder.mkdir(); (folder/'image.jpg').write_text('old image')
        self.run_cmd('backup')
        before = (self.latest()/'manifest/sdcard.tsv').read_text()
        self.run_cmd('select','dir','Family Photos','0')
        (folder/'image.jpg').unlink()
        self.run_cmd('backup')
        self.assertEqual((self.latest()/'manifest/sdcard.tsv').read_text(), before)
        self.assertFalse((self.latest()/'deleted/sdcard.txt').exists())
        self.run_cmd('select','dir','Family Photos','1')
        self.run_cmd('backup')
        self.assertIn('Family Photos/image.jpg', (self.latest()/'deleted/sdcard.txt').read_text())

    def test_selection_root_files_does_not_exclude_photos(self):
        (self.w/'sd/DCIM').mkdir(); (self.w/'sd/DCIM/p.jpg').write_text('photo')
        self.run_cmd('select','dir','@root','0')
        self.run_cmd('backup')
        manifest = (self.latest()/'manifest/sdcard.tsv').read_text()
        self.assertNotIn('note.txt',manifest)
        self.assertIn('DCIM/p.jpg',manifest)
        self.assertIn('partial_backup=1',(self.latest()/'meta.conf').read_text())

    def test_selection_restricted_full_preserves_the_old_chain(self):
        self.appdata(); self.run_cmd('backup')
        base = self.latest()
        self.run_cmd('select','data','com.test.app','0')
        self.config(FULL_EVERY='1')
        self.run_cmd('backup','--full')
        self.assertIn('type=incr',(self.latest()/'meta.conf').read_text())
        self.assertTrue(base.exists())
        self.assertEqual((base/'manifest/appdata.tsv').read_text(),(self.latest()/'manifest/appdata.tsv').read_text())

    def test_selection_apk_can_be_independent_and_retained(self):
        self.env['TEST_APKS']='1'
        (self.w/'apk/base.apk').write_text('old APK')
        self.config(BACKUP_APKS='1')
        self.run_cmd('backup')
        before=(self.latest()/'manifest/apks.tsv').read_text()
        self.run_cmd('select','apk','com.test.app','0')
        (self.w/'apk/base.apk').write_text('new longer APK')
        self.run_cmd('backup')
        self.assertEqual(before,(self.latest()/'manifest/apks.tsv').read_text())
        self.assertFalse((self.latest()/'apks').exists())
        self.run_cmd('select','apk','com.test.app','1')
        self.run_cmd('backup')
        self.assertNotEqual(before,(self.latest()/'manifest/apks.tsv').read_text())

    def test_selection_bulk_off_then_one_on_is_effective(self):
        self.appdata(); (self.w/'installed').touch()
        self.run_cmd('select','data','*','0')
        self.run_cmd('select','data','com.test.app','1')
        self.run_cmd('backup')
        self.assertIn('com.test.app/files/db',(self.latest()/'manifest/appdata.tsv').read_text())
        self.assertNotIn('*',(self.w/'base/selection.tsv').read_text())

    def test_selection_lock_and_invalid_input_do_not_mutate_policy(self):
        self.run_cmd('select','dir','DCIM','0')
        before=(self.w/'base/selection.tsv').read_text()
        self.run_cmd('select','data','com.test.app\nmalicious','0',expect=2)
        self.run_cmd('select','dir','../secret','0',expect=2)
        self.lock()
        self.run_cmd('select','dir','DCIM','1',expect=3)
        self.assertEqual(before,(self.w/'base/selection.tsv').read_text())

    def make_wechat_external(self):
        p=self.w/'disk/微信聊天记录备份/ChatBackup/account'
        p.mkdir(parents=True)
        (p/'backup.attr').write_text('external header')
        return p

    def make_multiuser_wechat(self):
        roots = {
            'users': self.w/'users',
            'userde': self.w/'users-de',
            'media': self.w/'media-users',
        }
        for root in roots.values():
            root.mkdir(exist_ok=True)
        self.env.update({
            'OP15_DATA_USER_ROOT': str(roots['users']),
            'OP15_DATA_USER_DE_ROOT': str(roots['userde']),
            'OP15_MEDIA_ROOT': str(roots['media']),
            'OP15_EXTRA_USERS': '999',
        })
        (self.w/'installed-wechat').touch()
        payloads = {
            'main_ce': self.w/'apps/com.tencent.mm/files/main.chat',
            'main_de': self.w/'de/com.tencent.mm/files/main.secret',
            'main_data': self.w/'sd/Android/data/com.tencent.mm/files/main.media',
            'main_media': self.w/'sd/Android/media/com.tencent.mm/MicroMsg/main.mp4',
            'multi_ce': roots['users']/'999/com.tencent.mm/files/multi.chat',
            'multi_cache': roots['users']/'999/com.tencent.mm/cache/multi.cache',
            'multi_de': roots['userde']/'999/com.tencent.mm/files/multi.secret',
            'multi_data': roots['media']/'999/Android/data/com.tencent.mm/files/multi.media',
            'multi_media': roots['media']/'999/Android/media/com.tencent.mm/MicroMsg/multi.mp4',
        }
        for name, path in payloads.items():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        return roots, payloads

    def test_external_wechat_is_additive_and_never_blocks_backup(self):
        self.appdata(); ext=self.make_wechat_external()
        p=self.w/'apps/com.tencent.mm/files';p.mkdir(parents=True)
        (p/'messages').write_text('native wechat file')
        self.run_cmd('backup-review')
        self.run_cmd('backup')
        snap=self.latest()
        self.assertTrue((snap/'appdata/com.test.app.tar').exists())
        self.assertTrue((snap/'appdata/com.tencent.mm.tar').exists())
        self.assertEqual((ext/'backup.attr').read_text(),'external header')
        self.assertFalse((self.w/'base/state/backup.lock').exists())
        self.assertIn('wechat_external=0',(snap/'meta.conf').read_text())

    def test_external_policy_is_bound_to_current_volume(self):
        self.make_wechat_external()
        self.run_cmd('external-policy','another-volume','external',expect=2)
        self.assertFalse((self.w/'base/external-policy.tsv').exists())
        self.run_cmd('external-policy','disk','external')
        self.run_cmd('backup-review')

    def test_external_chatbackup_does_not_skip_native_wechat_changes(self):
        self.appdata()
        p=self.w/'apps/com.tencent.mm/files';p.mkdir(parents=True);(p/'messages').write_text('old chat')
        self.run_cmd('backup')
        old=(self.latest()/'manifest/appdata.tsv').read_text()
        self.make_wechat_external()
        self.run_cmd('external-policy','disk','external')
        (p/'messages').write_text('new chat must still be captured')
        self.run_cmd('backup')
        snap=self.latest()
        self.assertNotEqual(sorted(old.splitlines()),sorted((snap/'manifest/appdata.tsv').read_text().splitlines()))
        self.assertTrue((snap/'appdata/com.tencent.mm.tar').exists())
        self.assertFalse((snap/'deleted/appdata.txt').exists())
        self.assertIn('wechat_external=0',(snap/'meta.conf').read_text())

    def test_wechat_ui_navigation_command_is_removed(self):
        self.write_shim('am','''
printf '%s\\n' "$*" >> "$TEST_WORK/am.log"
exit 0
''')
        out=self.run_cmd('wechat-chatbackup',expect=2)
        self.assertIn('未知命令',out)
        self.assertFalse((self.w/'am.log').exists())

    def test_direct_only_app_backup_and_restore_roundtrip(self):
        self.config(BACKUP_FILES='0', BACKUP_APP_DATA='0', BACKUP_DE='0', BACKUP_APKS='0')
        self.write_shim('am','''
printf '%s\\n' "$*" >> "$TEST_WORK/am.log"
exit 99
''')
        (self.w/'installed').touch()
        target=self.w/'apps/com.tencent.mm/files/messages.db'
        target.parent.mkdir(parents=True)
        target.write_text('all direct message data')
        de=self.w/'de/com.tencent.mm/files/device-secret'
        de.parent.mkdir(parents=True)
        de.write_text('all direct device encrypted data')
        ext_data=self.w/'sd/Android/data/com.tencent.mm/files/cache/media.bin'
        ext_data.parent.mkdir(parents=True)
        ext_data.write_text('all direct Android/data content')
        ext_media=self.w/'sd/Android/media/com.tencent.mm/MicroMsg/video.mp4'
        ext_media.parent.mkdir(parents=True)
        ext_media.write_text('all direct Android/media content')
        other_ext=self.w/'sd/Android/data/com.other.app/files/untouched'
        other_ext.parent.mkdir(parents=True)
        other_ext.write_text('other external data')
        other=self.appdata()
        self.run_cmd('backup','--only-app=com.tencent.mm','--apps-only')
        snap=self.latest()
        manifest=(snap/'manifest/appdata.tsv').read_text()
        self.assertIn('com.tencent.mm/files/messages.db',manifest)
        self.assertNotIn('com.test.app/',manifest)
        self.assertTrue((snap/'appdata/com.tencent.mm.tar').exists())
        self.assertTrue((snap/'userde/com.tencent.mm.tar').exists())
        ext_manifest=(snap/'manifest/wechat_external.tsv').read_text()
        self.assertIn('Android/data/com.tencent.mm/files/cache/media.bin',ext_manifest)
        self.assertIn('Android/media/com.tencent.mm/MicroMsg/video.mp4',ext_manifest)
        self.assertNotIn('com.other.app',ext_manifest)
        self.assertTrue((snap/'wechat_external/data.tar').exists())
        self.assertFalse((snap/'sdcard/data.tar').exists())
        target.write_text('changed')
        de.write_text('changed')
        ext_data.write_text('changed')
        ext_media.write_text('changed')
        other_ext.write_text('other external changed')
        other.write_text('other changed')
        self.run_cmd('restore','latest','--app','com.tencent.mm','--yes')
        self.assertEqual(target.read_text(),'all direct message data')
        self.assertEqual(de.read_text(),'all direct device encrypted data')
        self.assertEqual(ext_data.read_text(),'all direct Android/data content')
        self.assertEqual(ext_media.read_text(),'all direct Android/media content')
        self.assertEqual(other_ext.read_text(),'other external changed')
        self.assertEqual(other.read_text(),'other changed')
        self.assertFalse((self.w/'am.log').exists())

    def test_corrupt_wechat_external_archive_preserves_live_data(self):
        self.config(BACKUP_FILES='0', BACKUP_APP_DATA='0', BACKUP_DE='0', BACKUP_APKS='0')
        (self.w/'installed').touch()
        target=self.w/'apps/com.tencent.mm/files/messages.db'
        target.parent.mkdir(parents=True)
        target.write_text('wechat ce')
        live=self.w/'sd/Android/data/com.tencent.mm/files/live.bin'
        live.parent.mkdir(parents=True)
        live.write_text('saved external data')
        self.run_cmd('backup','--only-app=com.tencent.mm','--apps-only')
        snap=self.latest()
        (snap/'wechat_external/data.tar').write_bytes(b'broken external archive')
        live.write_text('live data must survive corrupt archive')
        self.run_cmd('restore','latest','--app','com.tencent.mm','--yes',expect=1)
        self.assertEqual(live.read_text(),'live data must survive corrupt archive')

    def test_direct_wechat_backup_without_external_roots_still_completes(self):
        self.config(BACKUP_FILES='0', BACKUP_APP_DATA='0', BACKUP_DE='0', BACKUP_APKS='0')
        (self.w/'installed').touch()
        target=self.w/'apps/com.tencent.mm/files/messages.db'
        target.parent.mkdir(parents=True)
        target.write_text('wechat without external roots')
        self.run_cmd('backup','--only-app=com.tencent.mm','--apps-only')
        snap=self.latest()
        self.assertTrue((snap/'appdata/com.tencent.mm.tar').exists())
        self.assertFalse((snap/'wechat_external/data.tar').exists())
        self.assertIn('wechat_external\tcom.tencent.mm\tno_files\t0',
                      (snap/'scan-report-wechat_external.tsv').read_text())
        target.write_text('changed')
        self.run_cmd('restore','latest','--app','com.tencent.mm','--yes')
        self.assertEqual(target.read_text(),'wechat without external roots')

    def test_persistently_changing_wechat_external_file_is_reported_partial(self):
        self.config(BACKUP_FILES='0', BACKUP_APP_DATA='0', BACKUP_DE='0', BACKUP_APKS='0')
        (self.w/'installed').touch()
        target=self.w/'apps/com.tencent.mm/files/messages.db'
        target.parent.mkdir(parents=True)
        target.write_text('wechat ce')
        stable=self.w/'sd/Android/data/com.tencent.mm/files/stable.bin'
        stable.parent.mkdir(parents=True)
        stable.write_text('old stable')
        volatile=self.w/'sd/Android/data/com.tencent.mm/files/volatile.bin'
        volatile.write_text('old volatile')
        self.run_cmd('backup','--only-app=com.tencent.mm','--apps-only')
        stable.write_text('new stable')
        volatile.write_text('new volatile')
        self.write_shim('tar','''
/usr/bin/tar "$@" || exit $?
case "$*" in *wechat_external/data*)
 printf x >> "$TEST_WORK/sd/Android/data/com.tencent.mm/files/volatile.bin" ;;
esac
''')
        out=self.run_cmd('backup','--only-app=com.tencent.mm','--apps-only',expect=6)
        snap=self.latest()
        self.assertIn('仅重试这些文件',out)
        manifest=(snap/'manifest/wechat_external.tsv').read_text()
        self.assertIn('Android/data/com.tencent.mm/files/stable.bin',manifest)
        self.assertIn('Android/data/com.tencent.mm/files/volatile.bin',manifest)
        self.assertIn('Android/data/com.tencent.mm/files/volatile.bin',
                      (snap/'wechat_external/data.capture.exclude').read_text())
        self.assertIn('wechat_external\tcom.tencent.mm\tpartial',
                      (snap/'scan-report-wechat_external.tsv').read_text())
        (self.w/'shim/tar').unlink()
        stable.write_text('live stable damaged')
        volatile.write_text('live volatile damaged')
        self.run_cmd('restore','latest','--app','com.tencent.mm','--yes')
        self.assertEqual(stable.read_text(),'new stable')
        self.assertEqual(volatile.read_text(),'old volatile')

    def test_connection_does_not_traverse_files_or_probe_writes(self):
        self.write_shim('du','echo unexpected-du >> "$TEST_WORK/unexpected"; exit 1')
        self.write_shim('touch','echo unexpected-touch >> "$TEST_WORK/unexpected"; exit 1')
        self.write_shim('blkid','echo unexpected-blkid >> "$TEST_WORK/unexpected"; exit 1')
        out=self.run_cmd('connection')
        self.assertIn('disk='+str(self.w/'disk'),out)
        self.assertFalse((self.w/'unexpected').exists())
        self.assertFalse((self.w/'disk/OP15Backup').exists())

    def test_catalog_never_recurses_external_backup_size_on_load(self):
        self.make_wechat_external()
        self.write_shim('du','echo unexpected-du >> "$TEST_WORK/unexpected"; exit 1')
        out=self.run_cmd('catalog')
        self.assertIn('external\twechat\t微信聊天记录备份/ChatBackup\task\t-1',out)
        self.assertFalse((self.w/'unexpected').exists())

    def test_catalog_cached_summary_matches_and_selection_still_refreshes(self):
        self.appdata();(self.w/'installed').touch()
        self.run_cmd('backup')
        first=self.run_cmd('catalog')
        self.assertEqual(self.run_cmd('catalog'),first)
        cache=list((self.w/'base/state/catalog-index').glob('*/identity'))
        self.assertEqual(len(cache),1)
        self.run_cmd('select','data','com.test.app','0')
        changed=self.run_cmd('catalog')
        self.assertIn('app\tcom.test.app\t0\t1',changed)
        self.assertIn('backed_up',changed)
        self.assertEqual(len(list((self.w/'base/state/catalog-index').glob('*/identity'))),1)

    def test_catalog_rebuilds_incomplete_cache_instead_of_reporting_failure(self):
        self.appdata()
        (self.w/'installed').touch()
        self.run_cmd('backup')
        expected = self.run_cmd('catalog')
        identity = next((self.w/'base/state/catalog-index').glob('*/identity'))
        (identity.parent/'ex-report').unlink()
        actual = self.run_cmd('catalog')
        self.assertEqual(actual, expected)
        self.assertTrue((identity.parent/'ex-report').is_file())

    def test_catalog_summary_cache_changes_with_snapshot_and_report(self):
        (self.w/'installed').touch()
        live=self.appdata()
        self.run_cmd('backup')
        self.run_cmd('catalog')
        live.write_text('new and much larger source content '*100)
        self.run_cmd('backup')
        self.run_cmd('catalog')
        self.assertEqual(len(list((self.w/'base/state/catalog-index').glob('*/identity'))),2)
        report=self.latest()/'scan-report-appdata.tsv'
        report.write_text(report.read_text()+'appdata\tcom.test.app\tfailed\t0\t0\tfailed-test\n')
        self.assertIn('failed',self.run_cmd('catalog'))

    def test_external_backup_size_is_explicit_and_expected_volume_only(self):
        self.make_wechat_external()
        self.run_cmd('external-size','another-disk',expect=2)
        out=self.run_cmd('external-size','disk')
        self.assertIn('external\twechat\t微信聊天记录备份/ChatBackup\task\t',out)
        self.assertGreater(int(out.strip().split('\t')[-1]),0)

    def test_catalog_uses_current_disk_and_records_external_structure(self):
        self.appdata();(self.w/'installed').touch()
        self.run_cmd('backup')
        out=self.run_cmd('catalog')
        self.assertIn('app\tcom.test.app\t1\t1',out)
        self.assertIn('backed_up',out)
        self.make_wechat_external()
        self.assertIn('external\twechat\t微信聊天记录备份/ChatBackup\task',self.run_cmd('catalog'))
        other=self.w/'other-disk';other.mkdir()
        self.config(SSD_MOUNT=str(other))
        out=self.run_cmd('catalog')
        self.assertIn('disk\tother-disk\t\t',out)
        self.assertIn('app\tcom.test.app\t1\t1\t0\t0',out)
        self.assertNotIn('external\t',out)

    def test_global_file_switch_inherits_files_but_does_not_capture_changes(self):
        self.appdata();self.run_cmd('backup')
        before=(self.latest()/'manifest/sdcard.tsv').read_text()
        (self.w/'sd/note.txt').write_text('do not capture')
        self.config(BACKUP_FILES='0')
        self.run_cmd('backup')
        self.assertEqual(before,(self.latest()/'manifest/sdcard.tsv').read_text())
        self.assertFalse((self.latest()/'sdcard').exists())
        self.assertIn('backup_files=0',(self.latest()/'meta.conf').read_text())

    def test_selection_literal_directory_does_not_expand_find_or_shell_patterns(self):
        for name in ["Family [1] (new)", "quote's folder", "literal*star", 'literalXstar']:
            p=self.w/'sd'/name;p.mkdir();(p/'photo.jpg').write_text('photo')
        for name in ["Family [1] (new)", "quote's folder", "literal*star"]:
            self.run_cmd('select','dir',name,'0')
        self.run_cmd('backup')
        manifest=(self.latest()/'manifest/sdcard.tsv').read_text()
        self.assertNotIn('Family [1]',manifest)
        self.assertNotIn("quote's folder",manifest)
        self.assertNotIn('literal*star',manifest)
        self.assertIn('literalXstar/photo.jpg',manifest)

    def test_backup_refuses_disk_change_before_snapshot_creation(self):
        self.run_cmd('backup','--expect-vid=another-volume',expect=2)
        self.assertFalse(self.snaps.exists())

    def test_disabling_data_cannot_prune_history_after_an_omission(self):
        self.appdata();self.run_cmd('backup')
        base=self.latest()
        # A committed warning can omit the latest manifest while an earlier
        # baseline still holds the last recoverable version of that package.
        (base/'manifest/appdata.tsv').write_text('')
        m=base/'meta.conf';m.write_text(m.read_text().replace('scan_warn=0','scan_warn=1'))
        self.config(BACKUP_APP_DATA='0',BACKUP_DE='0')
        self.run_cmd('backup','--full',expect=6)
        self.assertIn('type=incr',(self.latest()/'meta.conf').read_text())
        self.assertTrue(base.exists())

    def test_tar_nonzero_cannot_publish_user_snapshot(self):
        self.write_shim('tar', '/usr/bin/tar "$@"; exit 1')
        self.run_cmd('backup', expect=1)
        self.assertFalse(list(self.snaps.glob('*-full')))

    def test_stat_failure_cannot_publish_empty_manifest(self):
        self.write_shim('stat', 'exit 1')
        self.run_cmd('backup', expect=1)
        self.assertFalse(list(self.snaps.glob('*-full')))

    def test_find_failure_cannot_publish_snapshot(self):
        self.write_shim('find', 'exit 1')
        self.run_cmd('backup', expect=1)
        self.assertFalse(list(self.snaps.glob('*-full')))

    def test_app_stat_failure_precedes_user_archive_and_retains_diagnostic(self):
        self.appdata()
        shutil.copy(self.w/'shim/stat', self.w/'shim/stat-real')
        self.write_shim('stat', '''
case "$*" in *apps/com.test.app*) echo 'stat: injected unreadable application file' >&2; exit 1 ;; esac
exec "$TEST_WORK/shim/stat-real" "$@"
''')
        self.write_shim('tar', 'touch "$TEST_WORK/tar-started"; /usr/bin/tar "$@"')
        out=self.run_cmd('backup',expect=1)
        self.assertFalse((self.w/'tar-started').exists())
        self.assertIn('文件属性读取',out)
        self.assertIn('injected unreadable application file',out)
        saved=list((self.w/'base/logs').glob('scan-*.log'))
        self.assertEqual(len(saved),1)
        self.assertIn('injected unreadable application file',saved[0].read_text())
        self.assertFalse(list(self.snaps.glob('*-full')))

    def test_telemetry_is_pruned_for_other_apps_but_wechat_is_complete(self):
        self.appdata()
        for rel in ['com.ss.android.ugc.aweme/files/applog_event_segment/rotating.segment',
                    'com.ss.android.ugc.aweme/files/user-draft/value',
                    'com.tencent.mm/files/kvcomm-push/rotating.statistic',
                    'com.tencent.mm/files/kvcomm/rotating.statistic',
                    'com.tencent.mm/files/MicroMsg/message.db',
                    'com.test.app/files/kvcomm-push/preserved',
                    'com.test.app/files/kvcomm/preserved',
                    'com.test.app/files/applog_event_segment/preserved']:
            p=self.w/'apps'/rel
            p.parent.mkdir(parents=True,exist_ok=True)
            p.write_text('fixture')
        for mode in ['all','whitelist']:
            self.config(APP_MODE=mode,APP_WHITELIST='com.test.app com.ss.android.ugc.aweme com.tencent.mm')
            self.run_cmd('backup','--full')
            mf=(self.latest()/'manifest/appdata.tsv').read_text()
            self.assertNotIn('rotating.segment',mf)
            self.assertIn('rotating.statistic',mf)
            self.assertIn('user-draft/value',mf)
            self.assertIn('MicroMsg/message.db',mf)
            self.assertIn('com.test.app/files/kvcomm-push/preserved',mf)
            self.assertIn('com.test.app/files/kvcomm/preserved',mf)
            self.assertIn('com.test.app/files/applog_event_segment/preserved',mf)
            self.assertIn('app_transient_paths=com.ss.android.ugc.aweme',
                          (self.latest()/'meta.conf').read_text())
        self.config(APP_TRANSIENT_PATHS='')
        self.run_cmd('backup','--full')
        mf=(self.latest()/'manifest/appdata.tsv').read_text()
        self.assertIn('rotating.segment',mf)
        self.assertIn('rotating.statistic',mf)

    def test_multiuser_wechat_four_roots_roundtrip_and_isolation(self):
        self.config(BACKUP_FILES='0', BACKUP_APP_DATA='1', BACKUP_DE='1',
                    BACKUP_APKS='0', APP_BLACKLIST='com.skip.me')
        roots, payloads = self.make_multiuser_wechat()
        other = self.w/'apps/com.other.app/files/value'
        other.parent.mkdir(parents=True)
        other.write_text('other app remains untouched')
        self.run_cmd('backup','--only-app=com.tencent.mm','--apps-only')
        snap = self.latest()

        self.assertIn('main.chat', (snap/'manifest/appdata.tsv').read_text())
        self.assertIn('main.secret', (snap/'manifest/userde.tsv').read_text())
        self.assertIn('main.media', (snap/'manifest/wechat_external.tsv').read_text())
        main_data_manifest = '\n'.join([
            (snap/'manifest/appdata.tsv').read_text(),
            (snap/'manifest/userde.tsv').read_text(),
            (snap/'manifest/wechat_external.tsv').read_text(),
        ])
        self.assertNotIn('multi.chat', main_data_manifest)

        self.assertIn('multi.chat', (snap/'manifest/appdata_u999.tsv').read_text())
        self.assertIn('multi.cache', (snap/'manifest/appdata_u999.tsv').read_text())
        self.assertIn('multi.secret', (snap/'manifest/userde_u999.tsv').read_text())
        self.assertIn('multi.media', (snap/'manifest/wechat_external_u999.tsv').read_text())
        self.assertTrue((snap/'appdata_u999/com.tencent.mm.tar').exists())
        self.assertTrue((snap/'userde_u999/com.tencent.mm.tar').exists())
        self.assertTrue((snap/'wechat_external_u999/data.tar').exists())

        for path in payloads.values():
            path.write_text('damaged')
        other.write_text('damaged too')
        self.run_cmd('restore','latest','--app','com.tencent.mm','--yes')
        for name, path in payloads.items():
            self.assertEqual(path.read_text(), name, str(path))
        self.assertEqual(other.read_text(), 'damaged too')

    def test_multiuser_manifest_inherits_after_user_storage_disappears(self):
        self.config(BACKUP_FILES='0', BACKUP_APP_DATA='1', BACKUP_DE='1',
                    BACKUP_APKS='0', APP_BLACKLIST='com.skip.me')
        roots, payloads = self.make_multiuser_wechat()
        self.run_cmd('backup','--only-app=com.tencent.mm','--apps-only')
        first = self.latest()
        saved = {
            name: (first/'manifest'/name).read_text()
            for name in ['appdata_u999.tsv', 'userde_u999.tsv', 'wechat_external_u999.tsv']
        }

        for path in [
            roots['users']/'999/com.tencent.mm',
            roots['userde']/'999/com.tencent.mm',
            roots['media']/'999/Android/data/com.tencent.mm',
            roots['media']/'999/Android/media/com.tencent.mm',
        ]:
            shutil.rmtree(path)
        self.env['OP15_EXTRA_USERS'] = ''
        self.config(FULL_EVERY='0')
        self.run_cmd('backup')
        second = self.latest()
        self.assertIn('type=incr', (second/'meta.conf').read_text())
        for name, expected in saved.items():
            self.assertEqual((second/'manifest'/name).read_text(), expected, name)
        report = (second/'scan-report-appdata_u999.tsv').read_text()
        self.assertIn('\tretained\t', report)

        for path in payloads.values():
            if path.parent.exists():
                path.unlink(missing_ok=True)
        self.run_cmd('restore','latest','--app','com.tencent.mm','--yes')
        for name, path in payloads.items():
            self.assertEqual(path.read_text(), name, str(path))

    def test_multiuser_capacity_catalog_and_fast_scan_match(self):
        self.config(BACKUP_FILES='0', BACKUP_APP_DATA='1', BACKUP_DE='1',
                    BACKUP_APKS='0', APP_BLACKLIST='com.skip.me')
        self.make_multiuser_wechat()
        legacy = self.capacity()
        self.assertEqual(legacy['selected_items'], '9')
        self.run_cmd('backup','--only-app=com.tencent.mm','--apps-only')
        legacy_after = self.capacity()
        self.enable_fast_capacity()
        fast = self.capacity()
        for key in ['selected_kb', 'matched_kb', 'pending_kb', 'selected_items',
                    'matched_items', 'pending_items']:
            self.assertEqual(fast[key], legacy_after[key], key)
        catalog = self.run_cmd('catalog')
        wx = next(line for line in catalog.splitlines()
                  if line.startswith('app\tcom.tencent.mm\t'))
        fields = wx.split('\t')
        expected_bytes = 0
        for name in ['appdata.tsv', 'userde.tsv', 'wechat_external.tsv',
                     'appdata_u999.tsv', 'userde_u999.tsv', 'wechat_external_u999.tsv']:
            expected_bytes += sum(int(line.split('\t', 1)[0])
                                  for line in (self.latest()/'manifest'/name).read_text().splitlines())
        self.assertEqual(fields[4], str(expected_bytes))

    def test_umeng_envelope_paths_are_exact_and_do_not_drop_application_data(self):
        self.appdata()
        packages = ['com.silas.omaster', 'com.suqi8.oshin']
        for pkg in packages:
            for rel in ['files/.envelope/statistics==\n.log',
                        'databases/valuable.db', 'files/.envelope-backup/user.txt']:
                p = self.w/'apps'/pkg/rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text('fixture')
        other = self.w/'apps/com.test.app/files/.envelope/preserved'
        other.parent.mkdir(parents=True, exist_ok=True)
        other.write_text('not excluded')
        for mode in ['all', 'whitelist']:
            self.config(APP_MODE=mode, APP_WHITELIST='com.test.app '+' '.join(packages))
            self.run_cmd('backup', '--full')
            snap = self.latest()
            mf = (snap/'manifest/appdata.tsv').read_text()
            self.assertNotIn('statistics==', mf)
            self.assertIn('com.test.app/files/.envelope/preserved', mf)
            for pkg in packages:
                self.assertIn(pkg+'/databases/valuable.db', mf)
                self.assertIn(pkg+'/files/.envelope-backup/user.txt', mf)
                payload = subprocess.check_output(['tar', '-xOf',
                    str(snap/'appdata'/f'{pkg}.tar'), pkg+'/databases/valuable.db'])
                self.assertEqual(payload, b'fixture')
                self.assertIn(pkg+'/files/.envelope', (snap/'meta.conf').read_text())

    def test_archive_metadata_verification_does_not_publish_write_eta(self):
        self.appdata()
        shutil.copy(self.w/'shim/stat', self.w/'shim/stat-real')
        self.write_shim('tar', '''
/usr/bin/tar "$@"
rc=$?
case "$*" in *appdata/com.test.app*) touch "$TEST_WORK/archive-finished" ;; esac
exit "$rc"
''')
        self.write_shim('stat', '''
case "$*" in *apps/com.test.app*)
 if [ -f "$TEST_WORK/archive-finished" ]; then
  cat "$OP15_BASE/state/.prog.scan" > "$TEST_WORK/verification-scan-state"
 fi ;;
esac
exec "$TEST_WORK/shim/stat-real" "$@"
''')
        self.run_cmd('backup')
        self.assertEqual((self.w/'verification-scan-state').read_text().strip(), '1')
        self.assertIn('st=done', (self.w/'base/state/progress').read_text())

    def test_checkpoint_between_find_and_stat_rescans_without_excluding_wal(self):
        live=self.appdata()
        for name in ['db-wal','db-shm']: (live.parent/name).write_text('pending state')
        shutil.copy(self.w/'shim/stat',self.w/'shim/stat-real')
        self.write_shim('stat', '''
case "$*" in *apps/com.test.app/files/db-wal*)
 if [ ! -f "$TEST_WORK/checkpointed" ]; then
  touch "$TEST_WORK/checkpointed"
  rm -f "$TEST_WORK/apps/com.test.app/files/db-wal" "$TEST_WORK/apps/com.test.app/files/db-shm"
 fi ;;
esac
exec "$TEST_WORK/shim/stat-real" "$@"
''')
        out=self.run_cmd('backup')
        self.assertIn('重新读取 1 个应用',out)
        self.assertIn('com.test.app/files/db',(self.latest()/'manifest/appdata.tsv').read_text())
        self.assertNotIn('db-wal',(self.latest()/'manifest/appdata.tsv').read_text())
        (self.w/'shim/stat').unlink()
        shutil.copy(self.w/'shim/stat-real',self.w/'shim/stat')
        (live.parent/'db-wal').write_text('valid pending transaction')
        self.run_cmd('backup','--full')
        self.assertIn('com.test.app/files/db-wal',(self.latest()/'manifest/appdata.tsv').read_text())
        content=subprocess.check_output(['tar','-xOf',str(self.latest()/'appdata/com.test.app.tar'),'com.test.app/files/db-wal'])
        self.assertEqual(content,b'valid pending transaction')

    def test_nonzero_stat_with_complete_output_remains_failure(self):
        self.appdata()
        shutil.copy(self.w/'shim/stat',self.w/'shim/stat-real')
        self.write_shim('stat', '''
"$TEST_WORK/shim/stat-real" "$@" || exit $?
case "$*" in *apps/com.test.app*) echo 'injected complete-output failure' >&2; exit 1 ;; esac
''')
        self.run_cmd('backup',expect=1)
        self.assertFalse(list(self.snaps.glob('*-full')))

    def test_metadata_repair_replaces_only_affected_packages(self):
        live=self.appdata()
        for pkg in ['com.test.app','com.other.app','com.untouched.app']:
            d=self.w/'apps'/pkg/'files'
            d.mkdir(parents=True,exist_ok=True)
            if pkg!='com.test.app': (d/'db').write_text('other state')
            if pkg!='com.untouched.app': (d/'db-wal').write_text('checkpointed')
        shutil.copy(self.w/'shim/stat',self.w/'shim/stat-real')
        self.write_shim('stat', '''
case "$*" in *db-wal*)
 if [ ! -f "$TEST_WORK/checkpointed" ]; then
  touch "$TEST_WORK/checkpointed"
  rm -f "$TEST_WORK/apps/com.test.app/files/db-wal" "$TEST_WORK/apps/com.other.app/files/db-wal"
 fi ;;
esac
exec "$TEST_WORK/shim/stat-real" "$@"
''')
        out=self.run_cmd('backup')
        self.assertIn('重新读取 2 个应用',out)
        rows=(self.latest()/'manifest/appdata.tsv').read_text().splitlines()
        self.assertEqual(len(rows),3)
        self.assertEqual(len({r.split('\t')[2] for r in rows}),3)
        self.assertIn('appdata_scan_backed=3',(self.latest()/'meta.conf').read_text())

    def test_de_checkpoint_rescans_device_encrypted_data(self):
        self.appdata()
        self.config(BACKUP_DE='1')
        d=self.w/'de/com.test.app/files'
        d.mkdir(parents=True)
        (d/'db').write_text('device encrypted state')
        (d/'db-wal').write_text('pending')
        shutil.copy(self.w/'shim/stat',self.w/'shim/stat-real')
        self.write_shim('stat', '''
case "$*" in *de/com.test.app/files/db-wal*)
 if [ ! -f "$TEST_WORK/checkpointed" ]; then touch "$TEST_WORK/checkpointed"; rm -f "$TEST_WORK/de/com.test.app/files/db-wal"; fi ;;
esac
exec "$TEST_WORK/shim/stat-real" "$@"
''')
        self.run_cmd('backup')
        self.assertIn('com.test.app/files/db',(self.latest()/'manifest/userde.tsv').read_text())
        self.assertIn('scan_warn=0',(self.latest()/'meta.conf').read_text())

    def progress_script(self, script):
        r = subprocess.run(['/bin/sh', '-c', '. "$OP15_BASE/lib/common.sh"\n' + script],
                           env=self.env, capture_output=True, text=True, timeout=20)
        self.assertEqual(r.returncode, 0, r.stderr)
        return [dict(line.split('=', 1) for line in block.splitlines() if '=' in line)
                for block in r.stdout.split('@@sample@@') if block.strip()]

    def test_backup_overall_progress_never_restarts_on_scans_retry_or_total_growth(self):
        samples = self.progress_script("""
sample() { echo '@@sample@@'; cat "$PROG"; }
prog_init 0 test; prog_backup_plan 1 1 1 1; sample
prog_backup_stage appdata; prog_stage_total 1000
prog_publish 800 10 running; sample
prog_scan 1; prog_publish 100 0 running; sample
prog_total_add 100000; prog_stage_total 2000; prog_publish 200 10 running; sample
prog_add_kb 900; prog_backup_stage userde; prog_stage_total 100
prog_scan 0; prog_publish 950 10 running; sample
prog_backup_stage sdcard; prog_stage_total 1000; prog_publish 1000 10 running; sample
prog_backup_stage apks; prog_stage_total 100; prog_publish 1100 10 running; sample
prog_backup_stage final; prog_publish 1100 0 running; sample
_prog_put "$STATE/.prog.committed" 1; prog_finish done; sample
""")
        values = [int(p['pc']) for p in samples]
        self.assertEqual(values, sorted(values))
        self.assertEqual(values[0], 0)
        self.assertEqual(values[-1], 100)
        self.assertTrue(all(v < 100 for v in values[:-1]))
        self.assertTrue(all(p['scope'] == 'backup' for p in samples))
        self.assertEqual(samples[2]['scan'], '1')
        self.assertTrue(all(p['eta'] == '0' for p in samples))

    def test_composed_backup_progress_is_monotonic_through_checkpoint_and_final(self):
        samples = self.progress_script("""
sample() { echo '@@sample@@'; cat "$PROG"; }
export OP15_BACKUP_PROGRESS_END=90
prog_init 0 test; prog_backup_plan 1 1 1 1
prog_backup_stage appdata; prog_stage_total 1000
prog_publish 1000 10 running
prog_checkpoint; sample
prog_chain_finish done 所选内容已全部完成 vault:done; sample
""")
        self.assertEqual(samples[0]['st'], 'running')
        self.assertEqual(samples[0]['pc'], '90')
        self.assertEqual(samples[1]['st'], 'done')
        self.assertEqual(samples[1]['pc'], '100')
        self.assertLessEqual(
            int(samples[0]['pc']),
            int(samples[1]['pc']),
        )

    def test_mount_identity_detects_same_path_replaced_by_vold(self):
        mountinfo = self.w/'mountinfo'
        mountinfo.write_text(
            '100 20 8:97 / /mnt/media_rw/D817-D5ED rw - exfat /dev/block/vold/public:8:97 rw\n'
        )
        env = dict(self.env, OP15_MOUNTINFO=str(mountinfo))
        script = '''
. "$OP15_BASE/lib/common.sh"
first=$(mount_identity /mnt/media_rw/D817-D5ED)
[ "$first" = "100|8:97|/" ] || exit 11
mount_identity_matches /mnt/media_rw/D817-D5ED "$first" || exit 12
'''
        ok = subprocess.run(['/bin/sh', '-c', script], env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=10)
        self.assertEqual(ok.returncode, 0, ok.stdout)
        mountinfo.write_text(
            '205 20 8:129 / /mnt/media_rw/D817-D5ED rw - exfat /dev/block/vold/public:8:129 rw\n'
        )
        changed = subprocess.run(
            ['/bin/sh', '-c', '. "$OP15_BASE/lib/common.sh"; mount_identity_matches /mnt/media_rw/D817-D5ED "100|8:97|/"'],
            env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=10,
        )
        self.assertNotEqual(changed.returncode, 0)

    def test_backup_overall_failure_and_cancellation_do_not_claim_completion(self):
        for terminal in ['error', 'cancel', 'warning']:
            samples = self.progress_script(f"""
prog_init 0 test; prog_backup_plan 1 0 0 0
prog_backup_stage appdata; prog_stage_total 100
prog_publish 50 10 running
prog_finish {terminal}
echo '@@sample@@'; cat "$PROG"
""")
            self.assertEqual(samples[0]['st'], terminal)
            self.assertLess(int(samples[0]['pc']), 100)
            self.assertGreaterEqual(int(samples[0]['pc']), 50)

    def test_backup_overall_committed_warning_finishes_even_with_zero_bytes(self):
        samples = self.progress_script("""
prog_init 0 test; prog_backup_plan 0 0 0 0
prog_backup_stage final; prog_publish 0 0 running
echo '@@sample@@'; cat "$PROG"
_prog_put "$STATE/.prog.committed" 1; prog_finish warning
echo '@@sample@@'; cat "$PROG"
""")
        self.assertEqual(samples[0]['pc'], '95')
        self.assertEqual(samples[1]['pc'], '100')
        self.assertEqual(samples[1]['st'], 'warning')

    def test_backup_overall_selected_category_uses_whole_remaining_budget(self):
        samples = self.progress_script("""
prog_init 0 test; prog_backup_plan 0 0 1 0
prog_backup_stage sdcard; prog_stage_total 200000000
prog_publish 100000000 100 running
echo '@@sample@@'; cat "$PROG"
prog_publish 400000000 100 running
echo '@@sample@@'; cat "$PROG"
""")
        self.assertEqual(samples[0]['pc'], '50')
        self.assertEqual(samples[1]['pc'], '95')

    def test_backup_overall_new_task_resets_and_restore_does_not_inherit_scope(self):
        samples = self.progress_script("""
prog_init 0 test; prog_backup_plan 1 0 0 0; prog_finish done
prog_init 0 new; prog_backup_plan 1 0 0 0
echo '@@sample@@'; cat "$PROG"
prog_init 100 restore; prog_publish 50 10 running
echo '@@sample@@'; cat "$PROG"
""")
        self.assertEqual(samples[0]['pc'], '0')
        self.assertEqual(samples[1]['pc'], '50')
        self.assertNotIn('scope', samples[1])

    def test_backup_overall_full_and_incremental_publish_completion(self):
        for _ in range(2):
            self.run_cmd('backup')
            progress = dict(line.split('=', 1) for line in (self.w/'base/state/progress').read_text().splitlines())
            self.assertEqual(progress['scope'], 'backup')
            self.assertEqual(progress['pc'], '100')
            self.assertEqual(progress['st'], 'done')

    def test_parallel_progress_publishers_never_tear_rows(self):
        script='''
. "$OP15_BASE/lib/common.sh"
prog_init 1000000 test
(i=0; while [ "$i" -lt 12 ]; do prog_publish 123456789 4444 running; i=$((i+1)); done) &
(i=0; while [ "$i" -lt 12 ]; do prog_publish 1 0 running; i=$((i+1)); done) &
wait
'''
        p=subprocess.Popen(['/bin/sh','-c',script],env=self.env,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        path=self.w/'base/state/progress'
        seen=0; invalid=[]
        while p.poll() is None:
            if path.exists():
                rows=path.read_text().splitlines()
                keys=[r.split('=',1)[0] for r in rows]
                if len(rows)!=11 or keys!=['st','ph','item','done','total','speed','pc','eta','scan','up','free_kb']:
                    invalid.append(rows)
                seen+=1
            time.sleep(.002)
        out,err=p.communicate(timeout=5)
        self.assertEqual(p.returncode,0,err)
        self.assertGreater(seen,0)
        self.assertEqual(invalid,[])

    def test_finish_waits_for_late_sampler_before_terminal_publication(self):
        script='''
. "$OP15_BASE/lib/common.sh"
prog_sampler() { while [ -f "$PROG_RUN" ]; do /bin/sleep .05; prog_publish 11 0 running; done; }
prog_init 100 test
prog_start
/bin/sleep .01
prog_finish done
/bin/sleep .1
cat "$PROG"
'''
        r=subprocess.run(['/bin/sh','-c',script],env=self.env,capture_output=True,text=True,timeout=5)
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertIn('st=done',r.stdout)
        self.assertNotIn('st=running',r.stdout)

    def test_split_captures_tar_failure(self):
        self.env['OP15_FORCE_SPLIT']='1'
        self.write_shim('tar', '/usr/bin/tar "$@"; exit 1')
        self.run_cmd('backup', expect=1)

    def test_empty_app_scan_aborts_instead_of_pruning_baseline(self):
        self.run_cmd('backup')
        baseline=self.latest()
        self.config(BACKUP_APP_DATA='1')
        self.env['TEST_MANY']='1'
        self.run_cmd('backup', '--full', expect=1)
        self.assertTrue(baseline.exists())
        self.assertEqual(len(list(self.snaps.glob('*-full'))),1)

    def test_isolated_app_view_aborts_before_any_archive_or_disk_write(self):
        self.appdata()
        self.env['TEST_MANY']='1'
        self.write_shim('tar', 'touch "$TEST_WORK/tar-started"; /usr/bin/tar "$@"')
        out=self.run_cmd('backup',expect=1)
        self.assertIn('应用数据扫描异常',out)
        self.assertFalse((self.w/'tar-started').exists())
        self.assertFalse(self.snaps.exists())
        self.assertIn('st=error',(self.w/'base/state/progress').read_text())

    def test_whitelist_does_not_bypass_global_visibility_check(self):
        self.appdata()
        self.config(APP_MODE='whitelist',APP_WHITELIST='com.test.app')
        self.env['TEST_MANY']='1'
        self.run_cmd('preflight',expect=1)
        self.assertFalse(self.snaps.exists())

    def test_de_visibility_checked_before_user_files_are_written(self):
        self.appdata()
        for i in range(100): (self.w/f'apps/com.test.{i}').mkdir()
        self.env['TEST_MANY']='1'
        self.config(BACKUP_DE='1')
        out=self.run_cmd('backup',expect=1)
        self.assertIn(str(self.w/'de'),out)
        self.assertFalse(self.snaps.exists())

    def test_package_manager_failure_aborts_before_disk_write(self):
        self.appdata()
        self.write_shim('pm','exit 1')
        self.run_cmd('backup',expect=1)
        self.assertFalse(self.snaps.exists())

    def test_package_manager_requires_pipe_instead_of_private_file_stdout(self):
        self.appdata()
        self.prepare_apks()
        self.write_shim('pm', '''exec python3 -c '
import os, stat, sys
if not stat.S_ISFIFO(os.fstat(1).st_mode): sys.exit(2)
if "-f" in sys.argv:
    print("package:"+os.environ["TEST_WORK"]+"/apk/base.apk=com.test.app")
else:
    print("package:com.test.app")
' "$@"''')
        with (self.w/'direct-output').open('w') as f:
            r=subprocess.run([str(self.w/'shim/pm'),'list','packages'],env=self.env,stdout=f)
        self.assertEqual(r.returncode,2)
        self.run_cmd('backup')
        self.assertIn('com.test.app',(self.latest()/'manifest/apks.tsv').read_text())

    def test_package_manager_partial_output_with_nonzero_status_is_rejected(self):
        self.appdata()
        self.write_shim('pm','echo package:com.test.app; exit 2')
        self.run_cmd('backup',expect=1)
        self.assertFalse(self.snaps.exists())

    def test_doctor_rejects_readable_but_isolated_app_view(self):
        self.appdata()
        self.env['TEST_MANY']='1'
        version=next(line.removeprefix('version=v') for line in (ROOT/'op15backup/module.prop').read_text().splitlines() if line.startswith('version=v'))
        (self.w/'base/VERSION').write_text(version+'\n')
        out=self.run_cmd('doctor',expect=1)
        self.assertIn('应用数据扫描异常',out)
        self.assertNotIn('自检通过',out)

    def test_read_only_preflight_does_not_create_disk_snapshots(self):
        self.appdata()
        out=self.run_cmd('preflight')
        self.assertIn('访问范围检查通过',out)
        self.assertFalse(self.snaps.exists())

    def test_low_space_does_not_prune_any_old_chain(self):
        self.config(KEEP_FULL='5')
        self.run_cmd('backup')
        self.run_cmd('backup','--full')
        old={p.name:(p/'meta.conf').read_bytes() for p in self.snaps.glob('*-full')}
        self.assertEqual(len(old),2)
        self.write_shim('df','echo "Filesystem 1K-blocks Used Available Use% Mounted on"\necho "/dev/disk 1000000 999999 1 100% $TEST_WORK/disk"')
        out=self.run_cmd('backup','--full',expect=1)
        self.assertIn('保留全部旧链',out)
        self.assertEqual(old,{p.name:(p/'meta.conf').read_bytes() for p in self.snaps.glob('*-full')})

    def test_manual_prune_preserves_older_versions_after_warning_snapshot(self):
        live = self.appdata()
        self.config(KEEP_FULL='5')
        self.run_cmd('backup')
        live.write_text('currently changing data')
        self.write_shim('tar', '/usr/bin/tar "$@"; case "$*" in *appdata/com.test.app*) exit 1 ;; esac')
        self.run_cmd('backup', '--full', expect=6)
        before = {p.name for p in self.snaps.iterdir() if not p.name.startswith('.')}
        self.config(KEEP_FULL='1')
        self.run_cmd('prune', expect=6)
        self.assertEqual(before, {p.name for p in self.snaps.iterdir() if not p.name.startswith('.')})
        self.assertFalse((self.w/'base/state/backup.lock').exists())

    def test_legacy_exclusion_can_be_cleared_only_on_expected_disk(self):
        self.run_cmd('backup')
        snapshot_before = (self.latest()/'manifest/sdcard.tsv').read_bytes()
        self.run_cmd('rmitem', 'file', 'note.txt')
        before = self.run_cmd('lsrm')
        self.run_cmd('unrmitem', 'file', 'note.txt', '--expect-vid=another-disk', expect=2)
        self.assertEqual(self.run_cmd('lsrm'), before)
        self.run_cmd('unrmitem', 'file', 'note.txt', '--expect-vid=disk')
        self.assertEqual(self.run_cmd('lsrm').strip(), '')
        self.assertEqual((self.latest()/'manifest/sdcard.tsv').read_bytes(), snapshot_before)

    def test_app_group_sort_failure_cannot_publish_unbacked_manifest(self):
        self.appdata()
        self.write_shim('sort','case "$*" in *".chg.appdata"*) exit 1 ;; esac\n/usr/bin/sort "$@"')
        self.run_cmd('backup',expect=1)
        self.assertFalse(list(self.snaps.glob('*-full')))

    def test_app_estimate_never_walks_unselected_or_blacklisted_packages(self):
        self.appdata()
        for p in ['com.test.app/cache/Cache','com.skip.me/cache','com.other.app/cache']:
            d=self.w/'apps'/p
            d.mkdir(parents=True)
            (d/'blob').write_bytes(b'x'*8192)
        self.write_shim('du','printf "%s\\n" "$*" >> "$TEST_WORK/estimate-du.log"\n/usr/bin/du "$@"')
        self.write_shim('find','printf "%s\\n" "$*" >> "$TEST_WORK/estimate-find.log"\n/usr/bin/find "$@"')
        script='. "$OP15_BASE/lib/common.sh"; . "$OP15_BASE/lib/selection.sh"; . "$OP15_BASE/lib/backup.sh"; estimate_app_kb "$OP15_APPDATA_DIR"'
        for mode in ['whitelist','all']:
            self.config(APP_MODE=mode,APP_WHITELIST='com.test.app')
            r=subprocess.run(['/bin/sh','-c',script],env=self.env,text=True,capture_output=True,timeout=10)
            self.assertEqual(r.returncode,0,r.stderr)
            self.assertGreaterEqual(int(r.stdout),0)
            log=(self.w/'estimate-du.log').read_text()+(self.w/'estimate-find.log').read_text()
            self.assertNotIn(str(self.w/'apps/com.skip.me'),log)
            if mode=='whitelist': self.assertNotIn(str(self.w/'apps/com.other.app'),log)
            (self.w/'estimate-du.log').unlink()
            (self.w/'estimate-find.log').unlink()

    def mount_context(self, same=False, denied=False, attempted=False):
        self.write_shim('nsenter', '''
case "$*" in
 *" -c "*) [ "$TEST_NS_DENIED" = 1 ] && exit 1; echo 'mnt:[system]'; exit 0 ;;
 *) printf '%s\\n' "$@" > "$TEST_WORK/ns-args"; exit 0 ;;
esac''')
        script='''
. "$OP15_BASE/lib/environment.sh"
op15_is_android() { return 0; }
readlink() {
 case "$1" in
   /proc/1/ns/mnt) echo 'mnt:[system]' ;;
   *) if [ "$TEST_NS_SAME" = 1 ]; then echo 'mnt:[system]'; else echo 'mnt:[app]'; fi ;;
 esac
}
op15_global_mounts /engine/bin/op15backup restore 'id with spaces' --app com.test.app
rc=$?
echo "returned=$rc"
exit "$rc"
'''
        return subprocess.run(['/bin/sh','-c',script],env=dict(self.env,
            TEST_NS_SAME=str(int(same)),TEST_NS_DENIED=str(int(denied)),
            OP15_NS_ATTEMPTED=str(int(attempted))),text=True,capture_output=True)

    def test_isolated_namespace_reexecs_once_preserving_arguments(self):
        r=self.mount_context()
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertNotIn('returned=',r.stdout)
        self.assertEqual((self.w/'ns-args').read_text().splitlines(),
            ['-t','1','-m','--','/system/bin/sh','/engine/bin/op15backup','restore','id with spaces','--app','com.test.app'])

    def test_global_namespace_runs_without_relaunch(self):
        r=self.mount_context(same=True)
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertIn('returned=0',r.stdout)
        self.assertFalse((self.w/'ns-args').exists())

    def test_namespace_denial_stops_before_command(self):
        r=self.mount_context(denied=True)
        self.assertEqual(r.returncode,8,r.stderr)
        self.assertIn('无法进入系统挂载视图',r.stderr)
        self.assertFalse((self.w/'ns-args').exists())

    def test_namespace_reentry_failure_cannot_loop(self):
        r=self.mount_context(attempted=True)
        self.assertEqual(r.returncode,8,r.stderr)
        self.assertFalse((self.w/'ns-args').exists())

    def test_unreadable_apk_cannot_be_recorded_as_backed_up(self):
        self.config(BACKUP_APKS='1')
        self.env['TEST_APKS']='1'
        self.run_cmd('backup', expect=1)
        self.assertFalse(list(self.snaps.glob('*-full')))

    def prepare_apks(self):
        self.config(BACKUP_APKS='1')
        self.env['TEST_APKS']='1'
        for name in ['base.apk','split_config.arm64_v8a.apk']:
            (self.w/'apk'/name).write_bytes(b'apk test fixture'*80)

    def test_split_apks_are_both_backed_up(self):
        self.prepare_apks()
        self.run_cmd('backup')
        self.assertEqual(len(list((self.latest()/'apks/com.test.app').glob('*.apk'))),2)
        self.assertIn('split_config.arm64_v8a.apk',(self.latest()/'manifest/apks.tsv').read_text())

    def test_copy_failure_cannot_publish_apk_fingerprint(self):
        self.prepare_apks()
        self.write_shim('cp', 'case "$*" in *apk/base.apk*) exit 1 ;; esac\n/bin/cp "$@"')
        self.run_cmd('backup',expect=1)
        self.assertFalse(list(self.snaps.glob('*-full')))

    def test_restore_installs_missing_split_apk(self):
        self.prepare_apks()
        self.run_cmd('backup')
        self.run_cmd('restore','latest','--yes','--apps-only')
        text=(self.w/'install.log').read_text()
        self.assertIn('install-multiple',text)
        self.assertTrue((self.w/'installed').exists())

    def test_corrupt_archive_keeps_live_app_data(self):
        live=self.appdata()
        self.run_cmd('backup')
        (self.latest()/'appdata/com.test.app.tar').write_bytes(b'broken archive')
        live.write_text('new live data must survive')
        self.run_cmd('restore','latest','--yes',expect=1)
        self.assertEqual(live.read_text(),'new live data must survive')
        self.assertIn('st=error',(self.w/'base/state/progress').read_text())

    def test_missing_baseline_archive_keeps_live_app_data(self):
        live=self.appdata()
        self.run_cmd('backup')
        (self.latest()/'appdata/com.test.app.tar').unlink()
        self.run_cmd('restore','latest','--yes',expect=1)
        self.assertEqual(live.read_text(),'important application state')

    def test_delete_record_cannot_escape_the_data_root(self):
        self.run_cmd('backup')
        outside=self.w/'outside'
        outside.write_text('must survive')
        (self.latest()/'deleted/sdcard.txt').write_text('../outside\n')
        self.run_cmd('restore','latest','--yes','--apply-deletes',expect=1)
        self.assertEqual(outside.read_text(),'must survive')

    def test_removed_directory_does_not_follow_device_symlink(self):
        self.run_cmd('backup')
        outside=self.w/'outside-dir'
        outside.mkdir()
        (outside/'valuable').write_text('must survive')
        (self.w/'sd/link').symlink_to(outside, target_is_directory=True)
        self.run_cmd('rmitem','dir','link')
        self.run_cmd('restore','latest','--yes')
        self.assertTrue((outside/'valuable').exists())

    def test_extract_error_is_failure_in_progress_and_exit_code(self):
        self.run_cmd('backup')
        self.write_shim('tar','case "$1" in -xf) exit 1 ;; esac\n/usr/bin/tar "$@"')
        self.run_cmd('restore','latest','--yes',expect=1)
        self.assertIn('st=error',(self.w/'base/state/progress').read_text())

    def test_cycle_rejected_before_live_data_is_touched(self):
        self.run_cmd('backup')
        m=self.latest()/'meta.conf'
        m.write_text(m.read_text().replace('type=full','type=incr').replace('base=-','base='+m.parent.name))
        self.run_cmd('restore','latest','--yes',expect=1)
        self.assertEqual((self.w/'sd/note.txt').read_text(),'valuable user data')

    def test_delete_and_removed_mutations_respect_backup_lock(self):
        self.run_cmd('backup')
        target=self.latest()
        self.lock()
        self.run_cmd('delete',target.name,expect=3)
        self.run_cmd('rmitem','file','note.txt',expect=3)
        self.run_cmd('unrmitem','file','note.txt',expect=3)
        self.assertTrue(target.exists())

    def test_invalid_snapshot_paths_are_rejected(self):
        self.run_cmd('delete','../outside',expect=2)
        self.run_cmd('restore','../outside','--yes',expect=2)

    def test_deleted_app_does_not_lose_live_files_on_restore(self):
        live=self.appdata()
        self.run_cmd('backup')
        (self.latest()/'deleted/appdata.txt').write_text('com.test.app/files/db\n')
        self.run_cmd('rmitem','app','com.test.app')
        self.run_cmd('restore','latest','--yes','--apps-only')
        self.assertEqual(live.read_text(),'important application state')

    def test_app_blacklist_is_not_in_coverage_manifest(self):
        self.appdata()
        skip=self.w/'apps/com.skip.me/files'
        skip.mkdir(parents=True)
        (skip/'secret').write_text('excluded')
        self.run_cmd('backup')
        self.assertNotIn('com.skip.me',(self.latest()/'manifest/appdata.tsv').read_text())

    def test_tar_selftest_works_in_C_locale(self):
        script='. "$OP15_BASE/lib/common.sh"; . "$OP15_BASE/lib/manifest.sh"; tar_selftest'
        r=subprocess.run(['/bin/sh','-c',script],env=self.env)
        self.assertEqual(r.returncode,0)

    def test_app_scan_report_records_package_status_and_counts(self):
        self.appdata()
        self.run_cmd('backup')
        snap=self.latest()
        report=(snap/'scan-report-appdata.tsv').read_text()
        self.assertIn('appdata\tcom.test.app\tbacked_up\t1',report)
        meta=(snap/'meta.conf').read_text()
        self.assertIn('appdata_scan_backed=1',meta)
        self.assertIn('appdata_scan_failed=0',meta)

    def test_single_app_restore_leaves_other_app_untouched(self):
        live=self.appdata()
        other=self.w/'apps/com.other.app/files/value'
        other.parent.mkdir(parents=True)
        other.write_text('other before')
        self.run_cmd('backup')
        live.write_text('target changed')
        other.write_text('other changed')
        self.run_cmd('restore','latest','--app','com.test.app','--yes')
        self.assertEqual(live.read_text(),'important application state')
        self.assertEqual(other.read_text(),'other changed')

    def test_restore_plan_is_read_only_and_shows_chain(self):
        self.run_cmd('backup')
        snap=self.latest()
        before=(snap/'meta.conf').read_bytes()
        out=self.run_cmd('restore-plan','latest')
        self.assertIn('target='+snap.name,out)
        self.assertIn('chain='+snap.name,out)
        self.assertEqual((snap/'meta.conf').read_bytes(),before)

    def test_restore_plan_refuses_missing_baseline_archive(self):
        self.run_cmd('backup')
        snap=self.latest()
        (snap/'sdcard/data.tar').unlink()
        out=self.run_cmd('restore-plan','latest',expect=1)
        self.assertIn('缺失',out)

    def test_single_app_restore_does_not_apply_other_package_deletions(self):
        live=self.appdata()
        other=self.w/'apps/com.other.app/files/value'
        other.parent.mkdir(parents=True)
        other.write_text('other before')
        self.run_cmd('backup')
        live.write_text('target changed')
        other.write_text('other must survive')
        (self.latest()/'deleted/appdata.txt').write_text('com.other.app/files/value\n')
        self.run_cmd('restore','latest','--app','com.test.app','--yes')
        self.assertEqual(live.read_text(),'important application state')
        self.assertEqual(other.read_text(),'other must survive')

    def test_health_detects_corrupt_archive_without_touching_live_data(self):
        live=self.appdata()
        self.run_cmd('backup')
        snap=self.latest()
        (snap/'appdata/com.test.app.tar').write_bytes(b'broken')
        original=live.read_text()
        self.run_cmd('health','latest',expect=1)
        self.assertEqual(live.read_text(),original)

    def test_health_reads_all_archive_payloads_on_clean_snapshot(self):
        self.appdata()
        self.run_cmd('backup')
        out=self.run_cmd('health','latest')
        self.assertIn('tar 归档可读取',out)

    def test_health_all_keeps_failure_from_earlier_snapshot(self):
        self.appdata()
        self.config(KEEP_FULL='5')
        self.run_cmd('backup')
        first=self.latest()
        self.run_cmd('backup','--full')
        (first/'appdata/com.test.app.tar').write_bytes(b'corrupt old archive')
        out=self.run_cmd('health','all',expect=1)
        self.assertIn('failed=1',out)
        self.assertIn('st=error',(self.w/'base/state/progress').read_text())

    def test_health_unverified_is_distinct_from_known_omission(self):
        self.run_cmd('backup')
        self.run_cmd('health','latest',expect=7)
        self.assertIn('st=warning',(self.w/'base/state/progress').read_text())

    def test_background_health_publishes_completion_and_releases_lock(self):
        self.appdata()
        self.run_cmd('backup')
        r=subprocess.run(['/bin/sh',str(self.w/'base/bin/op15bg'),'--child','health','latest'],
            env=self.env,text=True,capture_output=True,timeout=30)
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertEqual((self.w/'base/state/task.done').read_text().strip(),'0')
        self.assertIn('tar 归档可读取',(self.w/'base/state/task.log').read_text())
        self.assertFalse((self.w/'base/state/backup.lock').exists())

    def test_removed_backup_exclusion_does_not_delete_device_file_on_restore(self):
        self.run_cmd('backup')
        self.run_cmd('rmitem','file','note.txt')
        self.run_cmd('restore','latest','--yes')
        self.assertEqual((self.w/'sd/note.txt').read_text(),'valuable user data')

    def test_mutating_user_file_during_pack_aborts_snapshot(self):
        self.write_shim('tar', '/usr/bin/tar "$@"; printf x >> "$TEST_WORK/sd/note.txt"')
        self.run_cmd('backup',expect=1)
        self.assertFalse(list(self.snaps.glob('*-full')))

    def test_failed_app_archive_warns_and_preserves_old_chain(self):
        live=self.appdata()
        self.run_cmd('backup')
        old=self.latest()
        live.write_text('modified')
        self.write_shim('tar','/usr/bin/tar "$@"; case "$*" in *appdata/com.test.app*) exit 1 ;; esac')
        self.run_cmd('backup','--full',expect=6)
        self.assertTrue(old.exists())
        self.assertIn('scan_warn=1',(self.latest()/'meta.conf').read_text())
        self.assertIn('st=warning',(self.w/'base/state/progress').read_text())

    def test_failed_incremental_app_retains_version_and_does_not_publish_deletions(self):
        live = self.appdata()
        obsolete = live.parent/'obsolete'
        obsolete.write_text('still recoverable in old backup')
        self.run_cmd('backup')
        base = self.latest()
        before = (base/'manifest/appdata.tsv').read_text()
        live.write_text('new but uncaptured')
        obsolete.unlink()
        self.write_shim('tar', '/usr/bin/tar "$@"; case "$*" in *appdata/com.test.app*) exit 1 ;; esac')
        self.run_cmd('backup', expect=6)
        snap = self.latest()
        self.assertEqual((snap/'manifest/appdata.tsv').read_text(), before)
        self.assertFalse((snap/'deleted/appdata.txt').exists())
        self.assertNotIn('appdata\tdeleted\tcom.test.app', (snap/'changes.tsv').read_text())
        self.assertFalse((snap/'appdata/com.test.app.tar').exists())
        report = (snap/'scan-report-appdata.tsv').read_text()
        self.assertIn('pack_failed', report)
        self.assertIn(base.name, report)

    def test_failed_retained_app_rechecks_matching_version_without_recopying_it(self):
        live = self.appdata()
        other = self.w/'apps/com.other.app/files/db'
        other.parent.mkdir(parents=True); other.write_text('other app data')
        self.run_cmd('backup')
        original = self.latest()
        shutil.copy2(live, self.w/'original-db')
        before = (original/'manifest/appdata.tsv').read_text()
        live.write_text('change that cannot be captured')
        self.write_shim('tar', '/usr/bin/tar "$@"; case "$*" in *appdata/com.test.app*) exit 1 ;; esac')
        self.run_cmd('backup', expect=6)
        shutil.copy2(self.w/'original-db', live)
        (self.w/'shim/tar').unlink()
        self.run_cmd('backup')
        snap = self.latest()
        self.assertFalse((snap/'appdata/com.test.app.tar').exists())
        self.assertEqual(sorted((snap/'manifest/appdata.tsv').read_text().splitlines()), sorted(before.splitlines()))
        self.assertNotIn('pack_failed', (snap/'scan-report-appdata.tsv').read_text())
        self.assertIn('scan_warn=0', (snap/'meta.conf').read_text())

    def test_app_retry_is_deferred_until_other_packages_are_captured(self):
        self.appdata()
        other = self.w/'apps/com.zzz.other/files/db'
        other.parent.mkdir(parents=True); other.write_text('other data')
        self.write_shim('tar', '''
/usr/bin/tar "$@" || exit $?
case "$*" in
 *appdata/com.test.app*)
   echo app >> "$TEST_WORK/order"
   if [ ! -f "$TEST_WORK/changed-once" ]; then
     touch "$TEST_WORK/changed-once"
     printf x >> "$TEST_WORK/apps/com.test.app/files/db"
   fi ;;
 *appdata/com.zzz.other*) echo other >> "$TEST_WORK/order" ;;
esac
''')
        self.run_cmd('backup')
        self.assertEqual((self.w/'order').read_text().splitlines(), ['app', 'other', 'app'])

    def test_failed_app_retry_reuses_unchanged_files_and_restores_complete_view(self):
        live = self.appdata()
        stable = live.parent/'stable'
        stable.write_text('unchanged data stays in earlier archive')
        self.run_cmd('backup')
        live.write_text('new captured application state')
        self.write_shim('tar', '/usr/bin/tar "$@"; case "$*" in *appdata/com.test.app*) exit 1 ;; esac')
        self.run_cmd('backup', expect=6)
        (self.w/'shim/tar').unlink()
        self.run_cmd('backup')
        snap = self.latest()
        members = subprocess.check_output(['tar', '-tf', str(snap/'appdata/com.test.app.tar')], text=True)
        self.assertIn('com.test.app/files/db', members)
        self.assertNotIn('com.test.app/files/stable', members)
        self.assertIn('com.test.app/files/stable', (snap/'manifest/appdata.tsv').read_text())
        live.write_text('damaged live value'); stable.unlink()
        self.run_cmd('restore', 'latest', '--apps-only', '--yes')
        self.assertEqual(live.read_text(), 'new captured application state')
        self.assertEqual(stable.read_text(), 'unchanged data stays in earlier archive')

    def test_logical_changes_distinguish_added_updated_deleted_and_full_rotation(self):
        self.run_cmd('backup')
        first = self.latest()
        self.assertIn('sdcard\tadded\tnote.txt', (first/'changes.tsv').read_text())
        folder = self.w/'sd/Family Photos'; folder.mkdir()
        (folder/'new.jpg').write_text('new image')
        (self.w/'sd/note.txt').write_text('updated document')
        self.run_cmd('backup', '--full')
        second = self.latest()
        changes = (second/'changes.tsv').read_text()
        self.assertIn('sdcard\tupdated\tnote.txt', changes)
        self.assertIn('sdcard\tadded\tFamily Photos/new.jpg', changes)
        self.assertNotIn('sdcard\tadded\tnote.txt', changes)
        (folder/'new.jpg').unlink()
        self.run_cmd('backup')
        self.assertIn('sdcard\tdeleted\tFamily Photos/new.jpg', (self.latest()/'changes.tsv').read_text())

    def test_legacy_changes_are_calculated_without_rewriting_snapshot(self):
        self.run_cmd('backup')
        (self.w/'sd/note.txt').write_text('updated document')
        self.run_cmd('backup')
        snap = self.latest()
        expected = (snap/'changes.tsv').read_text()
        (snap/'changes.tsv').unlink()
        before = {str(p.relative_to(snap)): p.read_bytes() for p in snap.rglob('*') if p.is_file()}
        actual = self.run_cmd('changes', snap.name)
        self.assertEqual(sorted(actual.splitlines()), sorted(expected.splitlines()))
        self.assertEqual(before, {str(p.relative_to(snap)): p.read_bytes() for p in snap.rglob('*') if p.is_file()})
        machine = self.run_cmd('list', '--machine')
        rows = [line.split('\t') for line in machine.splitlines()]
        self.assertTrue(all(len(row) == 16 for row in rows), machine)
        self.assertTrue(all(int(row[6]) > 0 for row in rows))

    def test_background_tasks_publish_immutable_run_logs_without_overwriting_history(self):
        self.run_bg('backup')
        (self.w/'sd/note.txt').write_text('second task value')
        self.run_bg('backup')
        logs = list((self.w/'base/logs/task-runs').glob('run-*.log'))
        metas = list((self.w/'base/logs/task-runs').glob('run-*.meta'))
        self.assertEqual(len(logs), 2, [p.name for p in logs])
        self.assertEqual(len(metas), 2, [p.name for p in metas])
        self.assertTrue(all(p.stat().st_size > 0 for p in logs))
        self.assertTrue(all('status=done' in p.read_text() for p in metas))
        listed = self.run_cmd('log-list').splitlines()
        run_rows = [line.split('\t') for line in listed if line.startswith('run-')]
        self.assertEqual(len(run_rows), 2, listed)
        self.assertTrue(all(len(row) >= 7 and row[4] == 'done' for row in run_rows), run_rows)

    def test_cancel_task_removes_only_registered_temporary_snapshot(self):
        proc = subprocess.Popen(
            ['/bin/sh', '-c', 'trap "exit 130" TERM; while :; do sleep 0.1; done'],
            env=self.env,
        )
        self.addCleanup(lambda: proc.poll() is None and proc.kill())
        lock = self.w/'base/state/backup.lock'
        lock.mkdir(parents=True)
        (lock/'pid').write_text(str(proc.pid))
        self.snaps.mkdir(parents=True)
        registered = self.snaps/'.tmp-active'
        decoy = self.snaps/'.tmp-unregistered'
        registered.mkdir()
        decoy.mkdir()
        (self.w/'base/state/.prog.dir').write_text(str(registered))
        out = self.run_cmd('cancel-task')
        proc.wait(timeout=5)
        self.assertEqual(proc.returncode, 130, out)
        self.assertFalse(registered.exists())
        self.assertTrue(decoy.exists())

    def test_restore_creates_safety_point_and_rolls_back_pre_restore_files(self):
        self.run_cmd('backup')
        note = self.w/'sd/note.txt'
        note.write_text('live before restore')
        self.run_cmd('restore', 'latest', '--protect', '--yes')
        self.assertEqual(note.read_text(), 'valuable user data')
        safety = self.run_cmd('restore-safety-list').strip().split('|')
        self.assertEqual(len(safety), 6, safety)
        safety_id = safety[0]
        self.assertRegex(safety_id, r'^\d{8}-\d{6}-pre-restore$')
        self.assertEqual(safety[-1], 'complete')
        note.write_text('changed after restore')
        self.run_cmd('restore-rollback', safety_id, '--yes')
        self.assertEqual(note.read_text(), 'live before restore')

    def test_restore_rollback_removes_application_data_created_by_restore(self):
        self.appdata()
        (self.w/'installed').touch()
        self.run_cmd('backup')
        app_root = self.w/'apps/com.test.app'
        shutil.rmtree(app_root)
        self.run_cmd('restore', 'latest', '--protect', '--yes')
        self.assertEqual((app_root/'files/db').read_text(),
                         'important application state')
        safety_id = self.run_cmd('restore-safety-list').strip().split('|')[0]
        self.run_cmd('restore-rollback', safety_id, '--yes')
        self.assertFalse(app_root.exists())

    def test_single_app_rollback_removes_only_target_created_by_restore(self):
        self.appdata()
        (self.w/'installed').touch()
        other = self.w/'apps/com.other.app/files/value'
        other.parent.mkdir(parents=True)
        other.write_text('snapshot other value')
        self.run_cmd('backup')
        target_root = self.w/'apps/com.test.app'
        shutil.rmtree(target_root)
        other.write_text('live other value')
        self.run_cmd('restore', 'latest', '--app', 'com.test.app',
                     '--protect', '--yes')
        self.assertEqual((target_root/'files/db').read_text(),
                         'important application state')
        safety_id = self.run_cmd('restore-safety-list').strip().split('|')[0]
        self.run_cmd('restore-rollback', safety_id, '--yes')
        self.assertFalse(target_root.exists())
        self.assertEqual(other.read_text(), 'live other value')

    def test_wechat_external_rollback_restores_existing_and_removes_created_root(self):
        self.config(BACKUP_FILES='0', BACKUP_APP_DATA='0', BACKUP_DE='0',
                    BACKUP_APKS='0')
        (self.w/'installed-wechat').touch()
        data_root = self.w/'sd/Android/data/com.tencent.mm'
        media_root = self.w/'sd/Android/media/com.tencent.mm'
        data_file = data_root/'files/snapshot.bin'
        media_file = media_root/'MicroMsg/snapshot.mp4'
        data_file.parent.mkdir(parents=True)
        media_file.parent.mkdir(parents=True)
        data_file.write_text('snapshot data')
        media_file.write_text('snapshot media')
        other = self.w/'sd/Android/data/com.other.app/files/value'
        other.parent.mkdir(parents=True)
        other.write_text('other unchanged')
        self.run_cmd('backup', '--only-app=com.tencent.mm', '--apps-only')

        data_file.write_text('live before restore')
        shutil.rmtree(media_root)
        self.run_cmd('restore', 'latest', '--app', 'com.tencent.mm',
                     '--protect', '--yes')
        self.assertEqual(data_file.read_text(), 'snapshot data')
        self.assertEqual(media_file.read_text(), 'snapshot media')
        safety_id = self.run_cmd('restore-safety-list').strip().split('|')[0]
        self.run_cmd('restore-rollback', safety_id, '--yes')
        self.assertEqual(data_file.read_text(), 'live before restore')
        self.assertFalse(media_root.exists())
        self.assertEqual(other.read_text(), 'other unchanged')

    def test_restore_protection_failure_leaves_device_data_untouched(self):
        self.run_cmd('backup')
        note = self.w/'sd/note.txt'
        note.write_text('live data must survive')
        self.write_shim('tar', '''
case "$*" in *restore-safety*) exit 1 ;; esac
exec /usr/bin/tar "$@"
''')
        out = self.run_cmd('restore', 'latest', '--protect', '--yes', expect=1)
        self.assertIn('无法建立用户文件保护点', out)
        self.assertEqual(note.read_text(), 'live data must survive')
        safety_root = self.w/'disk/OP15Backup/restore-safety'
        self.assertFalse(list(safety_root.glob('*-pre-restore')))
        self.assertFalse(list(safety_root.glob('.tmp-*')))

    def test_app_change_before_its_archive_refreshes_incremental_metadata(self):
        live=self.appdata()
        trigger=self.w/'apps/com.aaa.trigger/files/value'
        trigger.parent.mkdir(parents=True)
        trigger.write_text('baseline')
        obsolete=live.parent/'obsolete'
        obsolete.write_text('old')
        self.run_cmd('backup')
        trigger.write_text('modified trigger')
        live.write_text('initial scan version')
        self.write_shim('tar', '''
case "$*" in *appdata/com.aaa.trigger*)
 printf 'fresh captured value' > "$TEST_WORK/apps/com.test.app/files/db"
 printf 'new after global scan' > "$TEST_WORK/apps/com.test.app/files/new"
 rm -f "$TEST_WORK/apps/com.test.app/files/obsolete" ;;
esac
exec /usr/bin/tar "$@"
''')
        self.run_cmd('backup')
        snap=self.latest()
        mf=(snap/'manifest/appdata.tsv').read_text()
        self.assertIn('com.test.app/files/new',mf)
        self.assertNotIn('com.test.app/files/obsolete',mf)
        self.assertIn('com.test.app/files/obsolete',(snap/'deleted/appdata.txt').read_text())
        content=subprocess.check_output(['tar','-xOf',str(snap/'appdata/com.test.app.tar'),'com.test.app/files/db'])
        self.assertEqual(content,b'fresh captured value')
        self.assertIn('scan_warn=0',(snap/'meta.conf').read_text())

    def test_app_change_during_pack_retries_once_with_fresh_manifest(self):
        self.appdata()
        self.write_shim('tar', '''
/usr/bin/tar "$@" || exit $?
case "$*" in *appdata/com.test.app*|*com.test.app.lst*)
 echo attempt >> "$TEST_WORK/attempts"
 if [ ! -f "$TEST_WORK/mutated" ]; then
   touch "$TEST_WORK/mutated"
   printf 'changed once and captured on retry' > "$TEST_WORK/apps/com.test.app/files/db"
 fi ;;
esac
''')
        out=self.run_cmd('backup')
        self.assertEqual((self.w/'attempts').read_text().count('attempt'),2)
        self.assertIn('重试一次',out)
        content=subprocess.check_output(['tar','-xOf',str(self.latest()/'appdata/com.test.app.tar'),'com.test.app/files/db'])
        self.assertEqual(content,b'changed once and captured on retry')
        self.assertIn('scan_warn=0',(self.latest()/'meta.conf').read_text())

    def test_app_retry_restats_changed_paths_without_full_package_find(self):
        self.appdata()
        self.write_shim('tar', '''
/usr/bin/tar "$@" || exit $?
case "$*" in *appdata/com.test.app*)
  if [ ! -f "$TEST_WORK/mutated" ]; then
    touch "$TEST_WORK/mutated"
    printf 'captured by path-only retry' > "$TEST_WORK/apps/com.test.app/files/db"
  fi ;;
esac
''')
        self.write_shim('find', '''
if [ -f "$TEST_WORK/mutated" ]; then
  for arg in "$@"; do
    case "$arg" in "$TEST_WORK/apps/com.test.app"|"$TEST_WORK/apps/com.test.app/"*)
      echo unexpected-full-app-find >> "$TEST_WORK/retry-find"
      exit 77 ;;
    esac
  done
fi
exec /usr/bin/find "$@"
''')
        out = self.run_cmd('backup')
        self.assertFalse((self.w/'retry-find').exists())
        self.assertIn('后续只重试仍变化的文件', out)
        self.assertNotIn('重新读取 1 个应用的完整清单', out)
        content = subprocess.check_output(
            ['tar','-xOf',str(self.latest()/'appdata/com.test.app.tar'),
             'com.test.app/files/db'], text=True)
        self.assertEqual(content, 'captured by path-only retry')

    def test_recursive_thumbnail_caches_are_not_archived_or_counted(self):
        pictures = self.w/'sd/Pictures'
        thumbnails = pictures/'.thumbnails'
        thumbnails.mkdir(parents=True)
        (thumbnails/'0001.jpg').write_text('rebuildable thumbnail')
        movie_thumbs = self.w/'sd/Movies/.thumbnails'
        movie_thumbs.mkdir(parents=True)
        (movie_thumbs/'0001.jpg').write_text('rebuildable video thumbnail')
        camera = pictures/'Camera'
        camera.mkdir()
        (camera/'real-photo.jpg').write_text('real photo')
        out = self.run_cmd('backup')
        manifest = (self.latest()/'manifest/sdcard.tsv').read_text()
        members = subprocess.check_output(
            ['tar','-tf',str(self.latest()/'sdcard/data.tar')], text=True)
        self.assertNotIn('.thumbnails', manifest)
        self.assertNotIn('.thumbnails', members)
        self.assertIn('Pictures/Camera/real-photo.jpg', manifest)
        self.assertIn('已发现照片 1 个、视频 0 个、音频 0 个', out)

    def test_refreshed_app_reverting_to_baseline_needs_no_new_archive(self):
        live=self.appdata()
        shutil.copy2(live,self.w/'baseline-value')
        trigger=self.w/'apps/com.aaa.trigger/files/value'
        trigger.parent.mkdir(parents=True)
        trigger.write_text('baseline')
        self.run_cmd('backup')
        live.write_text('temporary changed value')
        trigger.write_text('modified trigger')
        self.write_shim('tar', '''
case "$*" in *appdata/com.aaa.trigger*)
 cp -p "$TEST_WORK/baseline-value" "$TEST_WORK/apps/com.test.app/files/db" ;;
esac
exec /usr/bin/tar "$@"
''')
        self.run_cmd('backup')
        self.assertFalse((self.latest()/'appdata/com.test.app.tar').exists())
        self.assertIn('com.test.app/files/db',(self.latest()/'manifest/appdata.tsv').read_text())
        self.assertIn('scan_warn=0',(self.latest()/'meta.conf').read_text())

    def test_persistently_changing_app_warns_after_two_attempts(self):
        self.appdata()
        self.run_cmd('backup')
        old=self.latest()
        self.write_shim('tar', '''
/usr/bin/tar "$@" || exit $?
case "$*" in *appdata/com.test.app*|*com.test.app.lst*)
 echo attempt >> "$TEST_WORK/attempts"
 printf x >> "$TEST_WORK/apps/com.test.app/files/db" ;;
esac
''')
        self.run_cmd('backup','--full',expect=6)
        self.assertEqual((self.w/'attempts').read_text().count('attempt'),3)
        self.assertTrue(old.exists())
        self.assertNotIn('com.test.app/',(self.latest()/'manifest/appdata.tsv').read_text())
        self.assertIn('pack_failed',(self.latest()/'scan-report-appdata.tsv').read_text())
        differences=list((self.w/'base/logs').glob('source-changes-*.log'))
        self.assertTrue(differences)
        self.assertIn('com.test.app/files/db',differences[0].read_text())
        self.assertNotIn('important application state',differences[0].read_text())

    def test_partial_capture_keeps_stable_files_and_retries_only_volatile_file(self):
        live = self.appdata()
        stable = live.parent/'stable'
        stable.write_text('old stable value')
        self.run_cmd('backup')
        self.env['OP15_FORCE_SPLIT'] = '1'
        stable.write_text('new stable value')
        live.write_text('first volatile value')
        self.write_shim('tar', '''
/usr/bin/tar "$@" || exit $?
case "$*" in *appdata/com.test.app*|*com.test.app.lst*)
 echo attempt >> "$TEST_WORK/attempts"
 printf x >> "$TEST_WORK/apps/com.test.app/files/db" ;;
esac
''')
        out = self.run_cmd('backup', expect=6)
        snap = self.latest()
        self.assertEqual((self.w/'attempts').read_text().count('attempt'), 3)
        self.assertIn('已保存稳定文件', out)
        manifest = (snap/'manifest/appdata.tsv').read_text()
        self.assertIn('com.test.app/files/stable', manifest)
        self.assertIn('com.test.app/files/db', manifest)
        self.assertIn('com.test.app/files/db', (snap/'appdata/com.test.app.capture.exclude').read_text())
        self.assertIn('有 1 个文件在打包期间变化', out)
        self.assertEqual(list((snap/'appdata').glob('com.test.app.capture-0*.tar')), [])
        changes = self.run_cmd('changes', snap.name)
        self.assertIn('appdata\tupdated\tcom.test.app/files/stable', changes)
        self.assertNotIn('appdata\tupdated\tcom.test.app/files/db', changes)
        (self.w/'shim/tar').unlink()
        self.run_cmd('restore','latest','--yes','--apps-only')
        self.assertEqual(stable.read_text(), 'new stable value')
        self.assertEqual(live.read_text(), 'important application state')
        self.assertIn('partial', (snap/'scan-report-appdata.tsv').read_text())
        self.assertIn('scan_warn=1', (snap/'meta.conf').read_text())

    def test_overlay_retry_converges_and_restores_latest_database_version(self):
        live = self.appdata()
        stable = live.parent/'stable'
        stable.write_text('old stable value')
        self.run_cmd('backup')
        self.env['OP15_FORCE_SPLIT'] = '1'
        stable.write_text('new stable value')
        live.write_text('first database value')
        self.write_shim('tar', '''
/usr/bin/tar "$@" || exit $?
case "$*" in *appdata/com.test.app*|*com.test.app.lst*)
 if [ ! -f "$TEST_WORK/mutated-once" ]; then
   touch "$TEST_WORK/mutated-once"
   printf 'settled database value' > "$TEST_WORK/apps/com.test.app/files/db"
 fi ;;
esac
''')
        out = self.run_cmd('backup')
        snap = self.latest()
        self.assertIn('第一次捕获未稳定', out)
        self.assertFalse((snap/'appdata/com.test.app.capture.exclude').exists())
        if (snap/'appdata/com.test.app.capture-02.tar').exists():
            retry_members = subprocess.check_output(
                ['tar','-tf',str(snap/'appdata/com.test.app.capture-02.tar')], text=True)
        else:
            chunks = sorted(str(p) for p in (snap/'appdata').glob('com.test.app.capture-02.part-*'))
            self.assertTrue(chunks)
            retry_members = subprocess.check_output(
                'cat '+ ' '.join(f"'{p}'" for p in chunks) +' | tar -tf -',
                shell=True, text=True)
        self.assertIn('com.test.app/files/db', retry_members)
        self.assertNotIn('com.test.app/files/stable', retry_members)
        (self.w/'shim/tar').unlink()
        self.run_cmd('restore','latest','--yes','--apps-only')
        self.assertEqual(stable.read_text(), 'new stable value')
        self.assertEqual(live.read_text(), 'settled database value')
        self.assertIn('scan_warn=0', (snap/'meta.conf').read_text())

    def test_verification_read_failure_retains_path_and_never_publishes_app_success(self):
        self.appdata()
        shutil.copy(self.w/'shim/stat', self.w/'shim/stat-real')
        self.write_shim('tar', '''
/usr/bin/tar "$@" || exit $?
case "$*" in *appdata/com.test.app*) touch "$TEST_WORK/verify-fault" ;; esac
''')
        self.write_shim('stat', '''
if [ -f "$TEST_WORK/verify-fault" ]; then
 case "$*" in *apps/com.test.app*)
  echo 'stat: com.test.app/files/db: injected verification read failure' >&2
  exit 1 ;;
 esac
fi
exec "$TEST_WORK/shim/stat-real" "$@"
''')
        out=self.run_cmd('backup',expect=6)
        self.assertIn('源文件复查读取失败',out)
        self.assertIn('injected verification read failure',out)
        saved=list((self.w/'base/logs').glob('source-changes-*.log'))
        self.assertTrue(saved)
        self.assertIn('verification_stat_rc=',saved[0].read_text())
        self.assertIn('com.test.app/files/db',saved[0].read_text())
        self.assertIn('scan_warn=1',(self.latest()/'meta.conf').read_text())
        self.assertNotIn('com.test.app/',(self.latest()/'manifest/appdata.tsv').read_text())
        self.assertFalse((self.latest()/'appdata/com.test.app.tar').exists())

    def test_tar_missing_member_keeps_stable_capture_and_defers_failed_path(self):
        live = self.appdata()
        stable = live.parent/'stable'
        stable.write_text('old stable value')
        self.run_cmd('backup')
        stable.write_text('new stable value')
        volatile = live.parent/'volatile'
        volatile.write_text('disappeared while tar was running')
        self.write_shim('tar', '''
/usr/bin/tar "$@" || exit $?
case "$*" in *appdata/com.test.app*|*com.test.app.lst*)
 rm -f "$TEST_WORK/apps/com.test.app/files/volatile"
 echo "tar: com.test.app/files/volatile: No such file or directory" >&2
 exit 1 ;;
esac
''')
        out = self.run_cmd('backup')
        snap = self.latest()
        self.assertIn('tar 失败路径均在打包期间发生变化', out)
        self.assertIn('com.test.app/files/volatile',
                      (snap/'appdata/com.test.app.capture.exclude').read_text())
        manifest = (snap/'manifest/appdata.tsv').read_text()
        self.assertIn('com.test.app/files/stable', manifest)
        self.assertNotIn('com.test.app/files/volatile', manifest)
        self.assertIn('scan_warn=0', (snap/'meta.conf').read_text())
        self.assertTrue(list((self.w/'base/logs').glob('tar-errors-*.log')))
        (self.w/'shim/tar').unlink()
        self.run_cmd('restore','latest','--yes','--apps-only')
        self.assertEqual(live.read_text(), 'important application state')
        self.assertEqual(stable.read_text(), 'new stable value')
        self.assertFalse(volatile.exists())

    def test_files_only_backup_keeps_prior_warning_and_safe_chain(self):
        live=self.appdata()
        self.run_cmd('backup')
        old=self.latest()
        live.write_text('modified')
        self.write_shim('tar','/usr/bin/tar "$@"; case "$*" in *appdata/com.test.app*) exit 1 ;; esac')
        self.run_cmd('backup','--full',expect=6)
        (self.w/'shim/tar').unlink()
        self.run_cmd('backup','--files-only',expect=6)
        self.assertTrue(old.exists())
        self.assertIn('scan_warn=1',(self.latest()/'meta.conf').read_text())

    def test_disabling_app_data_also_skips_new_de_data(self):
        self.config(BACKUP_DE='1',BACKUP_APP_DATA='0')
        d=self.w/'de/com.test.app/files'
        d.mkdir(parents=True)
        (d/'private').write_text('not requested')
        self.run_cmd('backup')
        self.assertFalse((self.latest()/'userde').exists())

    def test_restore_includes_saved_de_after_backup_setting_changed(self):
        self.appdata()
        self.config(BACKUP_DE='1')
        d=self.w/'de/com.test.app/files'
        d.mkdir(parents=True)
        f=d/'private'
        f.write_text('saved device encrypted data')
        self.run_cmd('backup')
        self.config(BACKUP_DE='0')
        f.unlink()
        self.run_cmd('restore','latest','--apps-only','--yes')
        self.assertEqual(f.read_text(),'saved device encrypted data')

    def test_deploy_preserves_config_and_commits_version_last(self):
        original=(self.w/'base/config.conf').read_text()
        src=self.w/'bundle'
        shutil.copytree(ROOT/'op15backup',src)
        (src/'VERSION').write_text('1.5.12\n')
        r=subprocess.run(['/bin/sh',str(src/'bin/op15deploy'),str(src)],env=self.env,capture_output=True)
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertEqual((self.w/'base/config.conf').read_text(),original)
        self.assertEqual((self.w/'base/VERSION').read_text(),'1.5.12\n')

    def test_deploy_syncs_module_manager_version_metadata(self):
        src=self.w/'bundle'
        shutil.copytree(ROOT/'op15backup',src)
        (src/'VERSION').write_text('1.5.12\n')
        module=src/'installed-module'
        update=src/'pending-update'
        module.mkdir()
        update.mkdir()
        for d in (module,update):
            (d/'module.prop').write_text('id=op15backup\nversion=v1.5.0\nversionCode=15000\n')
        env=dict(self.env,OP15_MODULE_DIR=str(module),OP15_MODULE_UPDATE_DIR=str(update))
        r=subprocess.run(['/bin/sh',str(src/'bin/op15deploy'),str(src)],env=env,capture_output=True)
        self.assertEqual(r.returncode,0,r.stderr)
        expected=(src/'module.prop').read_text()
        self.assertEqual((module/'module.prop').read_text(),expected)
        self.assertEqual((update/'module.prop').read_text(),expected)

    def test_deploy_refuses_to_overwrite_running_backup(self):
        self.lock()
        src=self.w/'bundle'
        shutil.copytree(ROOT/'op15backup',src)
        (src/'VERSION').write_text('1.5.12\n')
        r=subprocess.run(['/bin/sh',str(src/'bin/op15deploy'),str(src)],env=self.env,capture_output=True)
        self.assertEqual(r.returncode,3)
        self.assertFalse((self.w/'base/VERSION').exists())

    def test_module_installer_commits_version_and_preserves_config(self):
        src=self.w/'module'
        shutil.copytree(ROOT/'op15backup',src)
        original=(self.w/'base/config.conf').read_text()
        env=dict(self.env,MODPATH=str(src))
        r=subprocess.run(['/bin/sh',str(src/'customize.sh')],env=env,capture_output=True)
        self.assertEqual(r.returncode,0,r.stdout.decode(errors='replace')+r.stderr.decode(errors='replace'))
        version=next(line.removeprefix('version=v') for line in (ROOT/'op15backup/module.prop').read_text().splitlines() if line.startswith('version=v'))
        self.assertEqual((self.w/'base/VERSION').read_text().strip(),version)
        self.assertEqual((self.w/'base/config.conf').read_text(),original)

    def test_module_installer_refuses_active_backup(self):
        self.lock()
        src=self.w/'module'
        shutil.copytree(ROOT/'op15backup',src)
        old=(self.w/'base/lib/common.sh').read_bytes()
        r=subprocess.run(['/bin/sh',str(src/'customize.sh')],env=dict(self.env,MODPATH=str(src)),capture_output=True)
        self.assertEqual(r.returncode,1)
        self.assertEqual((self.w/'base/lib/common.sh').read_bytes(),old)

    def test_repeated_background_request_preserves_active_log(self):
        self.lock()
        log=self.w/'base/state/task.log'
        log.write_text('existing running task')
        r=subprocess.run(['/bin/sh',str(self.w/'base/bin/op15bg'),'backup'],env=self.env,capture_output=True)
        self.assertEqual(r.returncode,3)
        self.assertEqual(log.read_text(),'existing running task')

    def test_simultaneous_background_children_publish_only_one_task(self):
        self.write_shim('tar','sleep 1\n/usr/bin/tar "$@"')
        procs=[subprocess.Popen(['/bin/sh',str(self.w/'base/bin/op15bg'),'--child','backup'],
                               env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) for _ in range(8)]
        statuses=[]
        for p in procs:
            p.communicate(timeout=30)
            statuses.append(p.returncode)
        self.assertEqual(statuses.count(0),1,statuses)
        self.assertEqual(statuses.count(3),7,statuses)
        self.assertEqual(len(list(self.snaps.glob('*-full'))),1)
        self.assertEqual((self.w/'base/state/task.done').read_text().strip(),'0')
        self.assertEqual((self.w/'base/state/task.log').read_text().count('备份开始'),1)

    def restart_watcher_through_cli(self, reinsert):
        self.config(AUTO_BACKUP='1', WATCH_INTERVAL='1', BOOT_DELAY='0')
        self.write_shim('setsid', 'exec "$@"')
        # Keep the real CLI and watcher, but replace its task boundary so this
        # regression can never scan or back up a real application.
        (self.w/'base/bin/op15bg').write_text(
            'cat "$TEST_WORK/watch-ticks" >> "$TEST_WORK/watch-attempts"\nexit 0\n')
        self.env['TEST_REINSERT'] = '1' if reinsert else '0'
        self.write_shim('sleep', '''
n=$(cat "$TEST_WORK/watch-ticks" 2>/dev/null); n=$((${n:-0}+1))
echo "$n" > "$TEST_WORK/watch-ticks"
if [ "$TEST_REINSERT" = 1 ]; then
 [ "$n" != 2 ] || mv "$TEST_WORK/disk" "$TEST_WORK/disk-away"
 [ "$n" != 4 ] || mv "$TEST_WORK/disk-away" "$TEST_WORK/disk"
fi
if [ "$n" -ge 6 ]; then
 sed 's/^AUTO_BACKUP=.*/AUTO_BACKUP="0"/' "$OP15_BASE/config.conf" > "$OP15_BASE/config.next"
 mv "$OP15_BASE/config.next" "$OP15_BASE/config.conf"
fi
/bin/sleep .04
''')
        try:
            self.run_cmd('restart-watch', '--skip-present')
            ticks = self.w/'watch-ticks'
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                if ticks.exists() and ticks.read_text().strip() == '6':
                    break
                time.sleep(.02)
            else:
                self.fail('CLI-started watcher did not finish six polls')
            time.sleep(.1)
            attempts = self.w/'watch-attempts'
            return attempts.read_text().splitlines() if attempts.exists() else []
        finally:
            self.config(AUTO_BACKUP='0')
            pidfile = self.w/'base/state/watch.lock/pid'
            if pidfile.exists():
                try:
                    os.kill(int(pidfile.read_text()), 15)
                except ProcessLookupError:
                    pass

    def test_cli_restart_watcher_skips_already_present_disk(self):
        self.assertEqual(self.restart_watcher_through_cli(False), [])

    def test_cli_restart_watcher_still_handles_later_reinsertion(self):
        self.assertEqual(self.restart_watcher_through_cli(True), ['4'])

    def test_watcher_singleton_rejects_second_process(self):
        self.config(AUTO_BACKUP='1',WATCH_INTERVAL='10',BOOT_DELAY='0')
        first=subprocess.Popen(['/bin/sh',str(self.w/'base/lib/watch.sh')],env=self.env,
                               stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        try:
            deadline=time.monotonic()+5
            pidfile=self.w/'base/state/watch.lock/pid'
            while not pidfile.exists() and time.monotonic()<deadline:
                time.sleep(.02)
            self.assertTrue(pidfile.exists())
            second=subprocess.run(['/bin/sh',str(self.w/'base/lib/watch.sh')],env=self.env,
                                  capture_output=True,timeout=5)
            self.assertEqual(second.returncode,0)
            self.assertIsNone(first.poll())
            self.assertEqual(pidfile.read_text().strip(),str(first.pid))
        finally:
            first.terminate()
            first.wait(timeout=5)

    def test_watcher_does_not_repeat_committed_warning_snapshot(self):
        self.config(AUTO_BACKUP='1',WATCH_INTERVAL='1',BOOT_DELAY='0')
        (self.w/'base/bin/op15backup').write_text('echo attempt >> "$TEST_WORK/watch-attempts"\nexit 6\n')
        self.write_shim('sleep', '''
n=$(cat "$TEST_WORK/watch-ticks" 2>/dev/null); n=$((${n:-0}+1))
echo "$n" > "$TEST_WORK/watch-ticks"
if [ "$n" -ge 5 ]; then
 sed 's/^AUTO_BACKUP=.*/AUTO_BACKUP="0"/' "$OP15_BASE/config.conf" > "$OP15_BASE/config.next"
 mv "$OP15_BASE/config.next" "$OP15_BASE/config.conf"
fi
/bin/sleep .01
''')
        r=subprocess.run(['/bin/sh',str(self.w/'base/lib/watch.sh')],env=self.env,
                         capture_output=True,text=True,timeout=5)
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertEqual((self.w/'watch-attempts').read_text().count('attempt'),1)
        self.assertIn('本次插盘不重复写盘',r.stderr)

    def test_watcher_publishes_its_result_over_stale_manual_completion(self):
        self.config(AUTO_BACKUP='1',WATCH_INTERVAL='1',BOOT_DELAY='0')
        state=self.w/'base/state'
        state.mkdir(exist_ok=True)
        (state/'task.done').write_text('6\n')
        (state/'task.log').write_text('stale manual warning')
        self.write_shim('sleep', '''
if [ "$1" = 1 ]; then
 n=$(cat "$TEST_WORK/watch-ticks" 2>/dev/null); n=$((${n:-0}+1))
 echo "$n" > "$TEST_WORK/watch-ticks"
 if [ "$n" -ge 3 ]; then
  sed 's/^AUTO_BACKUP=.*/AUTO_BACKUP="0"/' "$OP15_BASE/config.conf" > "$OP15_BASE/config.next"
  mv "$OP15_BASE/config.next" "$OP15_BASE/config.conf"
 fi
fi
/bin/sleep .01
''')
        r=subprocess.run(['/bin/sh',str(self.w/'base/lib/watch.sh')],env=self.env,
                         capture_output=True,text=True,timeout=10)
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertEqual((state/'task.done').read_text().strip(),'0')
        self.assertNotIn('stale manual warning',(state/'task.log').read_text())
        self.assertIn('备份结束',(state/'task.log').read_text())
        self.assertFalse((state/'backup.lock').exists())

    def test_config_change_reports_busy_and_validates_values(self):
        self.run_cmd('setconf','KEEP_FULL','0',expect=2)
        self.run_cmd('setconf','KEEP_FULL','2')
        self.assertIn('KEEP_FULL="2"',(self.w/'base/config.conf').read_text())
        self.lock()
        self.run_cmd('setconf','KEEP_FULL','1',expect=3)

    def test_real_watcher_state_not_configuration_flag(self):
        self.config(AUTO_BACKUP='1')
        self.assertIn('watch=0', self.run_cmd('info'))
        d=self.w/'base/state/watch.lock'
        d.mkdir(parents=True)
        (d/'pid').write_text(str(os.getpid()))
        self.assertIn('watch=1', self.run_cmd('info'))

    def test_two_rapid_backups_have_distinct_flat_snapshot_directories(self):
        self.run_cmd('backup')
        self.run_cmd('backup')
        snaps=list(self.snaps.glob('*-*'))
        self.assertEqual(len(snaps),2)
        for p in snaps:
            self.assertTrue((p/'meta.conf').exists())
            self.assertFalse(list(p.glob('*-full')))


if __name__=='__main__':
    unittest.main(verbosity=2)
