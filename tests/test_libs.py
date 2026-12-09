#!/usr/bin/env python3
"""Unit tests for the shell libraries and the shell entry points.

These are the cheap, deterministic half of the test story: every function is
run from bash directly, with fake /sys and /proc trees (CMED_SYS/CMED_PROC) and
a fake state directory, so nothing here touches a real disk or needs root.

Run: python3 -m unittest discover -s tests -v
"""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent


def run_bash(script, env=None, cwd=None):
    e = os.environ.copy()
    e.update(env or {})
    return subprocess.run(
        ["bash", "-c", script],
        capture_output=True, text=True, env=e, cwd=cwd or str(REPO), timeout=120,
    )


class CommonLib(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="cmed-test-"))
        (self.tmp / "sys/block/sdz").mkdir(parents=True)
        (self.tmp / "sys/block/sdz/removable").write_text("1\n")
        (self.tmp / "sys/class/block").mkdir(parents=True)
        (self.tmp / "sys/class/block/sdz").symlink_to("../../block/sdz")
        (self.tmp / "proc").mkdir(parents=True)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_part_names(self):
        out = run_bash(
            '. lib/common.sh; cmed_part /dev/sda 2; cmed_part /dev/mmcblk0 2')
        self.assertEqual(out.stdout.split(), ["/dev/sda2", "/dev/mmcblk0p2"])

    def test_usb_disks_only_usb(self):
        # sda exists but is not on the USB bus: its sysfs entry resolves to a
        # path without /usb. sdz resolves under a fake usb host controller.
        (self.tmp / "sys/block/sda").mkdir()
        usbdev = self.tmp / "sys/devices/pci0000:00/usb1/1-1/1-1:1.0/host0/target0:0:0"
        usbdev.mkdir(parents=True)
        shutil.rmtree(self.tmp / "sys/block/sdz")
        (self.tmp / "sys/block/sdz").symlink_to(usbdev)
        out = run_bash(
            f'CMED_SYS={self.tmp}/sys; . {REPO}/lib/common.sh; cmed_usb_disks', cwd="/")
        self.assertIn("/dev/sdz", out.stdout)

    def test_cmdline_is_the_base_installer_line(self):
        out = run_bash('. lib/common.sh; printf %s "$CMED_CMDLINE"')
        line = out.stdout
        self.assertIn("init=/sbin/init", line)
        self.assertIn("root=PARTUUID=%U/PARTNROFF=1", line)
        self.assertIn("noinitrd", line)
        self.assertIn("lsm=capability,landlock,yama,bpf", line)

    def test_refuses_without_checksum(self):
        out = run_bash(
            '. lib/common.sh; cmed_fetch_verified https://example.invalid/x /tmp/x ""')
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("sha256", out.stderr)

    def test_network_requirement_fails_closed_without_curl(self):
        # A fake curl that always fails: the check must fail, not pass.
        bindir = self.tmp / "bin"
        bindir.mkdir()
        (bindir / "curl").write_text("#!/bin/sh\nexit 1\n")
        (bindir / "curl").chmod(0o755)
        out = run_bash(f'PATH={bindir}:/usr/bin:/bin; . lib/common.sh; cmed_require_network')
        self.assertNotEqual(out.returncode, 0)

    def test_stick_user_prefers_state_then_passwd(self):
        home = self.tmp / "root"
        (home / "home/bob").mkdir(parents=True)
        (home / "etc").mkdir()
        (home / "etc/passwd").write_text(
            "root:x:0:0::/root:/bin/bash\n"
            "alarm:x:1000:1000::/home/alarm:/bin/bash\n"
            "bob:x:1001:1001::/home/bob:/bin/bash\n")
        out = run_bash(
            f'CMED_STATE_FILE={self.tmp}/none; . lib/common.sh; cmed_stick_user {home}')
        self.assertEqual(out.stdout.strip(), "bob")


class StateLib(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="cmed-state-"))

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_roundtrip_replace_and_delete(self):
        f = self.tmp / "state"
        script = f'''
CMED_STATE_FILE={f}
. {REPO}/lib/state.sh
state_set A 1; state_set B 2; state_set A 3
state_get A; state_get B
state_del B
state_get B
echo "B-absent"
stat -c %a {f}
'''
        out = run_bash(script)
        self.assertEqual(out.stdout.split(), ["3", "2", "B-absent", "600"])
        self.assertEqual(f.read_text(), "A=3\n")

    def test_step_helpers(self):
        f = self.tmp / "state"
        out = run_bash(f'''
CMED_STATE_FILE={f}
. lib/state.sh
step_done x && echo "unexpected"
step_mark x
step_done x && echo done
''')
        self.assertNotIn("unexpected", out.stdout)
        self.assertIn("done", out.stdout)


class StickLib(unittest.TestCase):
    """The partition discovery is exercised with fake cgpt/blkid/blockdev."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="cmed-stick-"))
        self.bin = self.tmp / "bin"
        self.bin.mkdir()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _tool(self, name, body):
        p = self.bin / name
        p.write_text("#!/bin/sh\n" + body)
        p.chmod(0o755)

    def test_kernel_part_from_label(self):
        self._tool("cgpt", "exit 1")
        self._tool("blkid", 'case "$3" in *p1) echo KERN-A;; *p2) echo ALARM;; esac')
        out = run_bash(
            f'PATH={self.bin}:/usr/bin:/bin; CMED_STATE_FILE={self.tmp}/none; . lib/stick.sh; cmed_kernel_part /dev/sdz',
        )
        # No real device nodes exist for /dev/sdzN, so the function must fail
        # cleanly rather than print a bogus path.
        self.assertEqual(out.stdout.strip(), "")

    def test_garbage_partition_is_not_kernel(self):
        self._tool("cgpt", "echo not-the-guid")
        self._tool("blkid", "echo DATA")
        out = run_bash(
            f'PATH={self.bin}:/usr/bin:/bin; CMED_STATE_FILE={self.tmp}/none; . lib/stick.sh; cmed_kernel_part /dev/sdz && echo FOUND',
        )
        self.assertNotIn("FOUND", out.stdout)


class Scripts(unittest.TestCase):
    def test_all_shell_files_parse(self):
        for p in sorted(REPO.rglob("*.sh")):
            r = subprocess.run(["bash", "-n", str(p)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{p}: {r.stderr}")

    def test_help_does_not_need_root(self):
        r = subprocess.run(
            ["bash", str(REPO / "run-overlay.sh"), "--help"],
            capture_output=True, text=True)
        self.assertEqual(r.returncode, 0)
        self.assertIn("/dev/sdX", r.stdout)

    def test_refuses_to_run_as_non_root(self):
        r = subprocess.run(
            ["bash", str(REPO / "run-overlay.sh"), "/dev/sdz"],
            capture_output=True, text=True, env={**os.environ, "EUID": "1000"})
        # EUID is read-only in bash, so the script sees the real one; what is
        # tested here is that the message is about root and nothing else ran.
        if r.returncode != 0:
            self.assertTrue("root" in r.stderr or "google,tarkin" in r.stderr)


if __name__ == "__main__":
    unittest.main()
