"""Tools/ci/mac-follow.sh：主干的名字在这个仓库里对不上时，停下来说清楚。

起的时候忘了带 CASTLINK_TRUNK，默认的名字（origin/main）这个仓库里又没有：原来它把这个名字当成一个提交去跟，
每一圈记一行号是空的「推镜像失败」，心跳照写——看心跳的人当它还在跟，latest.txt 停在上一遍的结果上。

这里在假 Mac 上（见 fake_mac.py）用对不上的名字起它，看退出码、说的话、心跳和结果文件。
没验的：跑着的时候名字才没了的那一种（和起的时候是同一处判断，没有另摆）。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import unittest

from fake_mac import FakeMac


class ATrunkNameThatDoesNotResolve(unittest.TestCase):
    def setUp(self):
        self.mac = FakeMac()
        self.addCleanup(self.mac.close)

    def assert_stopped(self, done, name):
        said = done.stdout + done.stderr
        self.assertEqual(done.returncode, 2, said)
        self.assertIn(f"看不到主干 {name}", said)
        self.assertIn("CASTLINK_TRUNK", said, "说了该怎么起")
        self.assertIn(f"看不到主干 {name}", self.mac.follow_file("follow.log"))
        self.assertNotIn("推镜像失败", self.mac.follow_file("follow.log"))
        self.assertIn("停了", self.mac.follow_file("heartbeat"))
        self.assertNotIn("闲着", self.mac.follow_file("heartbeat"))

    def test_it_stops_and_says_so(self):
        done = self.mac.follow_once(branch="no-such-remote/main")
        self.assert_stopped(done, "no-such-remote/main")
        self.assertEqual(self.mac.builds(), 0)
        self.assertEqual(self.mac.follow_file("last-followed"), "")
        self.assertEqual(self.mac.follow_file("latest.txt"), "")

    def test_the_default_name_is_not_taken_on_trust(self):
        # 什么都没带：默认跟 origin/main，这个小仓库里没有叫 origin 的远端。
        done = self.mac.follow_once(branch=None)
        self.assert_stopped(done, "origin/main")
        self.assertEqual(self.mac.builds(), 0)

    def test_an_earlier_result_is_left_as_it_was(self):
        self.assertEqual(self.mac.follow_once().returncode, 0)
        latest = self.mac.follow_file("latest.txt")
        followed = self.mac.follow_file("last-followed")
        self.assertIn("｜过｜", latest)

        done = self.mac.follow_once(branch="no-such-branch")
        self.assert_stopped(done, "no-such-branch")
        self.assertEqual(self.mac.follow_file("latest.txt"), latest, "不添一笔假的结果")
        self.assertEqual(self.mac.follow_file("last-followed"), followed)
        self.assertEqual(self.mac.builds(), 1)

    def test_a_name_that_resolves_is_followed_as_before(self):
        self.mac.git("branch", "side")
        done = self.mac.follow_once(branch="side")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertNotIn("停了", self.mac.follow_file("heartbeat"))
        self.assertEqual(self.mac.follow_file("last-followed").strip(), self.mac.git("rev-parse", "side"))


if __name__ == "__main__":
    unittest.main()
