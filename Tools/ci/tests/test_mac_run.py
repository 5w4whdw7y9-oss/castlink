"""Tools/ci/mac-run.sh：排队用的那几个数怎么带到 Mac 上。

真跑要连 Mac。这里换一个假 `ssh`，把每次要在 Mac 上执行的那一句记下来；排队跑的那一句以 7 退出，看退出码带不带得回来。
那几个数是拼进远端命令行里的，所以只收数字——给了别的（哪怕是无意的空格、分号）当场退出，一次都不连 Mac。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import stat
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "mac-run.sh"))

FAKE_SSH = """#!/bin/bash
said="${@: -1}"
echo "$said" >> "$FAKE_DIR/ssh.calls"
case "$said" in
    *"mac-heavy.sh '"*) exit 7 ;;
    *) cat > /dev/null; exit 0 ;;
esac
"""


class MacRun(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.dir = self.scratch.name
        path = os.path.join(self.dir, "ssh")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(FAKE_SSH)
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)

    def tearDown(self):
        self.scratch.cleanup()

    def run_it(self, **extra):
        environment = {key: value for key, value in os.environ.items() if not key.startswith("MAC_HEAVY_")}
        environment.update(
            PATH=self.dir + os.pathsep + environment["PATH"], FAKE_DIR=self.dir, CASTLINK_MAC_HOST="nobody@nowhere")
        environment.update(extra)
        return subprocess.run(["/bin/bash", SCRIPT, "alice", "echo 重活"], env=environment,
                              capture_output=True, text=True, timeout=30)

    def calls(self):
        try:
            with open(os.path.join(self.dir, "ssh.calls"), encoding="utf-8") as handle:
                return handle.read().splitlines()
        except FileNotFoundError:
            return []

    def heavy_call(self):
        found = [call for call in self.calls() if "mac-heavy.sh '" in call]
        self.assertEqual(len(found), 1, self.calls())
        return found[0]

    def test_by_default_only_the_wait_limit_goes_along(self):
        done = self.run_it()
        self.assertEqual(done.returncode, 7, done.stderr)
        self.assertTrue(self.heavy_call().startswith("MAC_HEAVY_WAIT=3600 ~/castlink-setup/mac-heavy.sh 'alice' "),
                        self.heavy_call())

    def test_the_settings_that_are_given_go_along(self):
        done = self.run_it(MAC_HEAVY_WAIT="600", MAC_HEAVY_YIELD="1", MAC_HEAVY_LOAD="6", MAC_HEAVY_COOL="300")
        self.assertEqual(done.returncode, 7, done.stderr)
        self.assertTrue(
            self.heavy_call().startswith(
                "MAC_HEAVY_WAIT=600 MAC_HEAVY_YIELD=1 MAC_HEAVY_LOAD=6 MAC_HEAVY_COOL=300 "
                "~/castlink-setup/mac-heavy.sh 'alice' "),
            self.heavy_call())

    def test_anything_but_digits_is_refused_before_the_mac_is_contacted(self):
        for name in ("MAC_HEAVY_WAIT", "MAC_HEAVY_YIELD", "MAC_HEAVY_LOAD", "MAC_HEAVY_COOL"):
            for value in ("8; touch ~/x", "8 9", "-1", "1.5", "$(id)"):
                with self.subTest(name=name, value=value):
                    done = self.run_it(**{name: value})
                    self.assertEqual(done.returncode, 2, done.stderr)
                    self.assertIn(f"{name} 要是个不带符号的整数", done.stderr)
                    self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
