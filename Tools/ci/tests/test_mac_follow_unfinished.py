"""Tools/ci/mac-follow.sh：这一遍没编完，不是这一笔「编不过」。

常驻的那只循环每跟一笔，Mac 上那两段（整包编译、App）各带回一行结果。有一行没带回来，说明这一遍没编完：
Mac 上没取到 / 没检出这一笔，或者连接半路断了。原来这种情形一律记成「编不过」、并且把这一笔记成跟过——
不再重试，后面再来一笔只改文档的，latest.txt 就一直停在那次假的「编不过」上。

这里在假 Mac 上（见 fake_mac.py）摆出这两种，看 latest.txt、记录和「跟过哪一笔」；再看真编不过的那一种
没有被连带改掉。每个用例里循环一次只走一圈（MAC_FOLLOW_ONCE=1）。

没验的：真的连接断在半路时带回来的输出是什么样（这里是假的 ssh 截掉后一半、退出 255）；退出码既不是 9 也不是
255、结果行又不全的那一种没有摆。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import subprocess
import unittest

from fake_mac import FakeMac


class ARunThatDidNotFinishIsNotAFailedBuild(unittest.TestCase):
    def setUp(self):
        self.mac = FakeMac()
        self.addCleanup(self.mac.close)
        # 头一笔跟过了（Mac 上跟主干用的那份工作副本也就有了），再来一笔改代码的。
        self.mac.follow_once()
        self.first = self.mac.git("rev-parse", "HEAD")
        self.assertEqual(self.followed(), self.first)
        self.short = self.mac.commit("Sources/A/a.swift", "// b\n")

    def headline(self):
        return self.mac.follow_file("latest.txt").splitlines()[0]

    def followed(self):
        return self.mac.follow_file("last-followed").strip()

    def point_the_working_copy_at(self, mirror):
        subprocess.run(["git", "-C", self.mac.mac_path("castlink-follow"), "remote", "set-url", "origin", mirror],
                       check=True, capture_output=True)

    def assert_not_called_a_failed_build(self):
        self.assertIn(f"mac-follow｜{self.short}｜", self.headline())
        self.assertNotIn("编不过", self.mac.follow_file("latest.txt"))
        self.assertNotIn("编不过", self.mac.follow_file("follow.log"))
        self.assertNotIn("｜过｜", self.headline())
        self.assertEqual(self.followed(), self.first, "没编完的不记成跟过")

    def assert_followed_now(self, builds):
        self.assertIn(f"mac-follow｜{self.mac.short()}｜", self.headline())
        self.assertIn("｜过｜", self.headline())
        self.assertEqual(self.followed(), self.mac.git("rev-parse", "HEAD"))
        self.assertEqual(self.mac.builds(), builds)

    def test_a_commit_the_mac_could_not_fetch_is_tried_again(self):
        self.point_the_working_copy_at(self.mac.mac_path("没有这个镜像.git"))
        self.mac.follow_once()
        self.assert_not_called_a_failed_build()
        self.assertIn("｜没编完（Mac 上没取到或者没检出这一笔）｜", self.headline())
        self.assertEqual(self.mac.builds(), 1, "一句都没编")
        self.assertIn(f"{self.short}：没编完", self.mac.follow_file("follow.log"))

        # 镜像又取得到了：下一圈自己再来。
        self.point_the_working_copy_at(self.mac.mirror)
        self.mac.follow_once()
        self.assert_followed_now(builds=2)

    def test_a_connection_that_drops_midway_is_tried_again(self):
        self.mac.control("ssh.drop", "mac-heavy.sh mac-follow ")
        self.mac.follow_once()
        self.assert_not_called_a_failed_build()
        self.assertIn("｜没编完（到 Mac 的连接断了）｜", self.headline())
        # 断之前带回来的那一段照写，没带回来的那一段不编一个结果出来。
        self.assertIn("swiftpm rc=0", self.mac.follow_file("latest.txt"))
        self.assertNotIn("app rc=", self.mac.follow_file("latest.txt"))

        os.remove(os.path.join(self.mac.ctl, "ssh.drop"))
        self.mac.follow_once()
        self.assert_followed_now(builds=3)

    def test_a_later_commit_that_only_touches_documents_does_not_bury_it(self):
        self.mac.control("ssh.drop", "mac-heavy.sh mac-follow ")
        self.mac.follow_once()
        self.assert_not_called_a_failed_build()

        # 后面来一笔只改文档的：没编完的那一笔的改动还没跟过，这一圈照样要编，不是「跳过」。
        os.remove(os.path.join(self.mac.ctl, "ssh.drop"))
        self.mac.commit("README.md", "说明\n")
        self.mac.follow_once()
        self.assert_followed_now(builds=3)
        self.assertNotIn("跳过", self.mac.follow_file("follow.log"))

    def test_a_build_that_really_fails_is_recorded_and_not_tried_again(self):
        self.mac.control("build.rc", "1\n")
        self.mac.follow_once()
        self.assertIn(f"mac-follow｜{self.short}｜", self.headline())
        self.assertIn("｜编不过｜", self.headline())
        self.assertEqual(self.followed(), self.mac.git("rev-parse", "HEAD"))
        self.assertEqual(self.mac.builds(), 2)

        self.mac.follow_once()
        self.assertEqual(self.mac.builds(), 2, "真编不过的记下了，不一圈一圈重编")


if __name__ == "__main__":
    unittest.main()
