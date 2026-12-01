#!/usr/bin/env python3
"""Direct-file tests for WeChat backup/restore without operating the WeChat UI."""
from pathlib import Path
import os
import subprocess
import tempfile
import textwrap
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]


class WechatDirect(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="op15-wechat-direct-")
        self.w = Path(self.tmp.name)
        for name in ("base", "base/state", "base/lib", "base/bin", "D817-D5ED", "shim"):
            (self.w / name).mkdir(parents=True, exist_ok=True)
        for name in ("lib", "bin"):
            for source in (ROOT / "op15backup" / name).iterdir():
                (self.w / "base" / name / source.name).write_bytes(source.read_bytes())
        self.config(SSD_MOUNT=str(self.w / "D817-D5ED"))
        self.write_shim("pm", '''
case "$1" in
  path) echo "package:/data/app/fixture/base.apk";;
esac
exit 0
''')
        for command in ("am", "input", "uiautomator"):
            self.write_shim(command, f'''#!/bin/sh
echo "$0 $*" >> "{self.w}/ui-operation.log"
exit 99
''')
        entry = self.w / "base/bin/direct-entry"
        entry.write_text(textwrap.dedent(f'''\
#!/bin/sh
BASE="{self.w}/base"
. "$BASE/lib/common.sh"
. "$BASE/lib/wechat.sh"
find_ssd_mount() {{ printf '%s\\n' "$SSD_MOUNT"; }}
cmd_backup() {{
    printf '%s\\n' "$*" > "$TEST_CALL_LOG"
    if [ "${{TEST_BACKUP_SLOW:-0}}" = 1 ]; then
        mkdir -p "$STATE"
        printf 'st=running\\nph=核对源文件 466620/606860\\nitem=com.tencent.mm\\npc=77\\n' > "$PROG"
        sleep 4
        printf 'st=done\\nph=完成\\nitem=com.tencent.mm\\npc=100\\n' > "$PROG"
    fi
    return "${{TEST_BACKUP_RC:-0}}"
}}
cmd_restore() {{
    printf '%s\\n' "$*" > "$TEST_CALL_LOG"
    return "${{TEST_RESTORE_RC:-0}}"
}}
cmd_wechat_auto "$@"
'''))
        entry.chmod(0o755)
        self.entry = entry
        self.env = dict(
            os.environ,
            PATH=f"{self.w / 'shim'}:{os.environ['PATH']}",
            OP15_BASE=str(self.w / "base"),
            OP15_SH="/bin/sh",
            TEST_CALL_LOG=str(self.w / "call.log"),
            TEST_BACKUP_RC="0",
            TEST_RESTORE_RC="0",
        )

    def tearDown(self):
        self.tmp.cleanup()

    def write_shim(self, name, text):
        path = self.w / "shim" / name
        path.write_text(textwrap.dedent(text).lstrip())
        path.chmod(0o755)

    def config(self, **changes):
        values = {
            "SSD_MOUNT": "",
            "BACKUP_NAME": "OP15Backup",
            "BACKUP_APP_DATA": "0",
            "BACKUP_DE": "0",
            "BACKUP_APKS": "0",
            "NOTIFY": "0",
            "AUTO_BACKUP": "0",
            "APP_BLACKLIST": "com.skip.me",
        }
        values.update(changes)
        (self.w / "base/config.conf").write_text(
            "".join(f'{key}="{value}"\n' for key, value in values.items())
        )

    def run_cmd(self, *args, expect=0, env=None):
        process_env = dict(self.env)
        process_env.update(env or {})
        result = subprocess.run(
            ["/bin/sh", str(self.entry), *args],
            env=process_env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
        )
        self.assertEqual(result.returncode, expect, result.stdout[-5000:])
        return result.stdout

    def status(self):
        text = self.run_cmd("status")
        return dict(line.split("=", 1) for line in text.splitlines() if "=" in line)

    def assert_no_ui_operation(self):
        self.assertFalse((self.w / "ui-operation.log").exists())

    def test_backup_delegates_to_direct_package_capture(self):
        self.run_cmd("backup")
        self.assertEqual(
            (self.w / "call.log").read_text().strip(),
            "--only-app=com.tencent.mm --apps-only --expect-vid=D817-D5ED",
        )
        state = self.status()
        self.assertEqual(state["st"], "done")
        self.assertEqual(state["mode"], "backup")
        self.assertEqual(state["pc"], "100")
        self.assertIn("直接写入", state["detail"])
        self.assert_no_ui_operation()

    def test_restore_requires_explicit_confirmation(self):
        self.run_cmd("restore", expect=2)
        self.assertFalse((self.w / "call.log").exists())
        self.assert_no_ui_operation()

    def test_restore_delegates_to_package_filtered_latest_restore(self):
        self.run_cmd("restore", "--yes")
        self.assertEqual(
            (self.w / "call.log").read_text().strip(),
            "latest --app com.tencent.mm --yes",
        )
        state = self.status()
        self.assertEqual(state["st"], "done")
        self.assertEqual(state["mode"], "restore")
        self.assertIn("直接恢复", state["detail"])
        self.assert_no_ui_operation()

    def test_missing_disk_stops_before_package_or_file_operation(self):
        self.config(SSD_MOUNT=str(self.w / "not-mounted"))
        self.run_cmd("backup", expect=4)
        state = self.status()
        self.assertEqual(state["st"], "error")
        self.assertIn("当前硬盘未挂载", state["detail"])
        self.assertFalse((self.w / "call.log").exists())
        self.assert_no_ui_operation()

    def test_partial_backup_is_not_reported_as_complete(self):
        self.run_cmd("backup", expect=6, env={"TEST_BACKUP_RC": "6"})
        state = self.status()
        self.assertEqual(state["st"], "error")
        self.assertIn("存在遗漏", state["detail"])
        self.assert_no_ui_operation()

    def test_running_card_mirrors_authoritative_task_percentage_and_phase(self):
        env = dict(self.env, TEST_BACKUP_SLOW="1")
        process = subprocess.Popen(
            ["/bin/sh", str(self.entry), "backup"],
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        try:
            deadline = time.monotonic() + 4
            state = None
            while time.monotonic() < deadline:
                state = self.status()
                if state.get("pc") == "77":
                    break
                time.sleep(0.2)
            self.assertIsNotNone(state)
            self.assertEqual(state["st"], "running")
            self.assertEqual(state["pc"], "77")
            self.assertEqual(state["phase"], "核对源文件 466620/606860")
            self.assertIn("com.tencent.mm", state["detail"])
        finally:
            out, _ = process.communicate(timeout=10)
        self.assertEqual(process.returncode, 0, out[-5000:])
        final = self.status()
        self.assertEqual(final["st"], "done")
        self.assertEqual(final["pc"], "100")
        self.assert_no_ui_operation()

    def test_status_is_stable_when_never_run(self):
        state = self.status()
        self.assertEqual(state["st"], "idle")
        self.assertEqual(state["pc"], "0")
        self.assert_no_ui_operation()

    def test_dead_running_worker_is_reported_as_interrupted_without_fake_progress(self):
        (self.w / "base/state/wechat-auto.conf").write_text(
            "st=running\nmode=backup\nphase=直接读取 CE/DE 文件\npc=75\n"
            "detail=正在读取微信应用数据\npid=99999999\nupdated=1\nupdated_text=01-01 00:00:01\n"
        )
        state = self.status()
        self.assertEqual(state["st"], "error")
        self.assertEqual(state["phase"], "任务已中断")
        self.assertEqual(state["pc"], "0")
        self.assertEqual(state["alive"], "0")
        self.assertIn("中断", state["detail"])
        self.assert_no_ui_operation()


if __name__ == "__main__":
    unittest.main(verbosity=2)
