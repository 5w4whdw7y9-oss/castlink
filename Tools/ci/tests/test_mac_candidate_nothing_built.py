"""Tools/ci/mac-candidate.sh：这一遍没编成的时候，结果那一行里不出现别的遍的结果，也不一声不吭。

原来有四种情形那一行会说错、或者不说话：
- Mac 上取不到、检出不了这一笔（mac-swiftpm.sh 早早退出）：后面几句照着工作副本此刻的提交——上一个人的那一笔——
  去读测试日志、去编 App，于是「用例」那一段是别人那一笔的结果，「App：编过」编的也是别人的提交；
- 这一遍编译没过，而同一个号以前跑过用例：「用例」那一段读的是以前留下的日志；
- 往 Mac 送脚本的那一步连不上：直接以 255 退出，一行都不打；
- 一台没用过的 Mac 上日志目录还没建：输出重定向先失败，编译那一步根本没起，写成「SwiftPM：不过」。
整件的退出码原来就不是 0，这里管的是那一行别说错。

在假 Mac 上跑（见 fake_mac.py）。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import subprocess
import unittest

from fake_mac import FakeMac


class NothingBuiltIsSaidPlainly(unittest.TestCase):
    def setUp(self):
        self.mac = FakeMac()
        self.addCleanup(self.mac.close)

    def test_when_the_commit_cannot_be_fetched_nothing_of_the_previous_one_is_reported(self):
        # 上一个人的那一笔编过、跑过用例；轮到这一笔时 Mac 上的工作副本取不到东西了。
        self.assertEqual(self.mac.candidate("FooTests").returncode, 0)
        short = self.mac.commit("Sources/A/a.swift", "// a\n// b\n")
        subprocess.run(["git", "-C", self.mac.mac_path("castlink-src"), "remote", "set-url", "origin",
                        self.mac.mac_path("no-such.git")], check=True)
        builds = self.mac.builds()

        done = self.mac.candidate("FooTests")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        line = done.stdout.splitlines()[0]
        self.assertTrue(line.startswith(f"mac-candidate｜{short}｜没编：Mac 上取不到或者检出不了这一笔"), line)
        self.assertNotIn("实际跑了", done.stdout)
        self.assertNotIn("编过", done.stdout)
        self.assertEqual(self.mac.builds(), builds)

    def test_a_build_that_fails_does_not_borrow_an_earlier_runs_cases(self):
        self.assertEqual(self.mac.candidate("FooTests").returncode, 0)
        self.mac.control("build.rc", "1\n")
        done = self.mac.candidate("FooTests")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        line = done.stdout.splitlines()[0]
        self.assertIn("｜用例：一条都没跑（看一下正则，或者编译没过）｜", line)
        self.assertNotIn("实际跑了", line)

    def test_not_reaching_the_mac_at_all_still_prints_the_line(self):
        self.mac.control("ssh.fail", "")
        done = self.mac.candidate("FooTests")
        self.assertEqual(done.returncode, 255, done.stdout + done.stderr)
        self.assertIn(f"mac-candidate｜{self.mac.short()}｜没跑（连不上 Mac", done.stdout)

    def test_a_mac_that_has_never_been_used_gets_its_log_directory(self):
        fresh = FakeMac(logs_exist=False)
        self.addCleanup(fresh.close)
        done = fresh.candidate("FooTests")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("｜SwiftPM：过（", done.stdout.splitlines()[0])


if __name__ == "__main__":
    unittest.main()
