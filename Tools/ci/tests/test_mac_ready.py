"""Tools/ci/mac-ready.sh：「现在往 Mac 上排一件重活，排得上吗」那一句的退出码和它打的那一行。

真跑要连 Mac。这里换一个假 `ssh`：照写好的现状答一行（负载|谁拿着锁|lockf 进程数|键鼠空闲），或者连不上。
没验的：真 Mac 上那几条读数命令的输出（和 mac-heavy.sh 里用的是同样的写法）。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import stat
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "mac-ready.sh"))

FAKE_SSH = """#!/bin/bash
echo "$*" >> "$FAKE_DIR/ssh.calls"
[ -f "$FAKE_DIR/state" ] || exit 255
cat "$FAKE_DIR/state"
"""


class MacReady(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.dir = self.scratch.name
        path = os.path.join(self.dir, "ssh")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(FAKE_SSH)
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)

    def tearDown(self):
        self.scratch.cleanup()

    def ask(self, state=None, **extra):
        if state is not None:
            with open(os.path.join(self.dir, "state"), "w", encoding="utf-8") as handle:
                handle.write(state + "\n")
        environment = {key: value for key, value in os.environ.items() if not key.startswith("MAC_HEAVY_")}
        environment.update(
            PATH=self.dir + os.pathsep + environment["PATH"], FAKE_DIR=self.dir, CASTLINK_MAC_HOST="nobody@nowhere")
        environment.update(extra)
        return subprocess.run(["/bin/bash", SCRIPT], env=environment, capture_output=True, text=True, timeout=30)

    def test_a_quiet_mac_with_nobody_queued_is_ready(self):
        done = self.ask("1.29||0|197324")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(done.stdout.strip(), "mac-ready｜负载 1.29（门槛 8）｜锁：空｜在排 0 件｜键鼠空闲 197324 秒")

    def test_who_holds_the_lock_and_how_many_wait_are_said(self):
        # 三个 lockf 进程：一个是拿着锁的那一件自己，另两件在排。
        done = self.ask("5.40|dave｜进程 36853｜01-15 08:00:02|3|640")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("｜锁：dave｜进程 36853｜01-15 08:00:02｜在排 2 件｜", done.stdout)

    def test_a_load_at_or_over_the_ceiling_is_not_ready(self):
        for load in ("8.00", "249.20"):
            with self.subTest(load=load):
                done = self.ask(load + "||0|5")
                self.assertEqual(done.returncode, 75, done.stdout)
                self.assertIn("负载 %s（门槛 8）" % load, done.stdout)
        done = self.ask("7.99||0|5")
        self.assertEqual(done.returncode, 0, done.stdout)

    def test_the_ceiling_is_the_one_the_queue_uses(self):
        done = self.ask("30.10||0|5", MAC_HEAVY_LOAD="40")
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn("（门槛 40）", done.stdout)
        os.remove(os.path.join(self.dir, "ssh.calls"))
        done = self.ask("30.10||0|5", MAC_HEAVY_LOAD="8; id")
        self.assertEqual(done.returncode, 2)
        self.assertFalse(os.path.exists(os.path.join(self.dir, "ssh.calls")), "门槛不是数字时不该去连 Mac")

    def test_a_mac_that_cannot_be_reached_says_so(self):
        done = self.ask()
        self.assertEqual(done.returncode, 255)
        self.assertIn("mac-ready｜连不上 Mac", done.stdout)

    def test_a_load_that_cannot_be_read_is_not_ready(self):
        done = self.ask("?||0|5")
        self.assertEqual(done.returncode, 75, done.stdout)


if __name__ == "__main__":
    unittest.main()
