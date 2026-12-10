"""Tools/ci/mac-follow.sh：哪些情形记成「过」、哪些提交要跟。

常驻的那只循环每跟一笔，在 Mac 上整包编一遍、再编 App，结果记在 latest.txt 头一行。这里在假 Mac 上
（见 fake_mac.py）摆出几种它原来会记错的情形，看 latest.txt、记录和「跟过哪一笔」：

- App 那一段没编（提交里的 build-ios.sh 丢了可执行位）不算过；
- 只动了打包脚本的提交也要跟（App 工程的脚本阶段和 build-ios.sh 用到它们）。

每个用例只让循环走一圈（MAC_FOLLOW_ONCE=1）。
没验的：真 Mac 上这两段各自打出来的样子（这里的 swift / xcodebuild 是假的）。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import stat
import unittest

from fake_mac import FakeMac


class WhatTheStandingLoopCallsAPass(unittest.TestCase):
    def setUp(self):
        self.mac = FakeMac()
        self.addCleanup(self.mac.close)

    def headline(self):
        return self.mac.follow_file("latest.txt").splitlines()[0]

    def test_a_commit_that_builds_is_a_pass(self):
        done = self.mac.follow_once()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"mac-follow｜{self.mac.short()}｜", self.headline())
        self.assertIn("｜过｜", self.headline())
        self.assertEqual(self.mac.follow_file("last-followed").strip(), self.mac.git("rev-parse", "HEAD"))

    def test_the_app_not_being_built_is_not_a_pass(self):
        script = os.path.join(self.mac.repo, "Tools", "xcode", "build-ios.sh")
        os.chmod(script, os.stat(script).st_mode & ~(stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH))
        self.mac.git("add", "-A")
        self.mac.git("commit", "-q", "-m", "丢了可执行位")

        self.mac.follow_once()
        self.assertIn(f"mac-follow｜{self.mac.short()}｜", self.headline())
        self.assertIn("｜App 没编｜", self.headline())
        self.assertNotIn("｜过｜", self.headline())
        self.assertIn("app rc=skip", self.mac.follow_file("latest.txt"))
        self.assertIn("：App 没编（", self.mac.follow_file("follow.log"))

    def test_when_the_package_does_not_build_it_still_says_so(self):
        # 整包没编过、App 那一段又没编：说的是「编不过」。
        script = os.path.join(self.mac.repo, "Tools", "xcode", "build-ios.sh")
        os.chmod(script, os.stat(script).st_mode & ~(stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH))
        self.mac.git("add", "-A")
        self.mac.git("commit", "-q", "-m", "丢了可执行位")
        self.mac.control("build.rc", "1\n")

        self.mac.follow_once()
        self.assertIn("｜编不过｜", self.headline())


class WhichCommitsTheStandingLoopFollows(unittest.TestCase):
    def setUp(self):
        self.mac = FakeMac()
        self.addCleanup(self.mac.close)
        self.mac.follow_once()
        self.assertEqual(self.mac.builds(), 1)

    def followed(self):
        return self.mac.follow_file("last-followed").strip() == self.mac.git("rev-parse", "HEAD")

    def test_a_commit_that_only_touches_documents_is_skipped(self):
        short = self.mac.commit("README.md", "说明\n")
        self.mac.follow_once()
        self.assertEqual(self.mac.builds(), 1)
        self.assertIn(f"{short}：没动到在 Mac 上编的时候用得到的东西，跳过", self.mac.follow_file("follow.log"))
        self.assertTrue(self.followed())

    def test_a_commit_that_only_touches_another_tool_is_skipped(self):
        self.mac.commit("Tools/ci/gate.sh", "# 别的工具\n")
        self.mac.follow_once()
        self.assertEqual(self.mac.builds(), 1)

    def test_a_commit_that_only_touches_a_packaging_script_is_followed(self):
        # App 工程的脚本阶段调 embed-identity.sh；编 App 走 build-ios.sh、build-stamp.sh。
        for name in ("Tools/xcode/embed-identity.sh", "Tools/xcode/build-stamp.sh"):
            before = self.mac.builds()
            path = os.path.join(self.mac.repo, name)
            body = open(path, encoding="utf-8").read() if os.path.exists(path) else "#!/bin/bash\n"
            short = self.mac.commit(name, body + "# 改了一行\n")
            self.mac.follow_once()
            self.assertEqual(self.mac.builds(), before + 1, name)
            self.assertIn(f"mac-follow｜{short}｜", self.mac.follow_file("latest.txt").splitlines()[0], name)
            self.assertTrue(self.followed(), name)

    def test_a_commit_that_only_touches_the_script_run_on_the_mac_is_followed(self):
        path = os.path.join(self.mac.repo, "Tools", "ci", "mac-follow-remote.sh")
        body = open(path, encoding="utf-8").read()
        self.mac.commit("Tools/ci/mac-follow-remote.sh", body + "# 改了一行\n")
        self.mac.follow_once()
        self.assertEqual(self.mac.builds(), 2)


if __name__ == "__main__":
    unittest.main()
