"""Tools/ci/mac-candidate.sh：点名的用例到时限被结束时，结果那一行写「超时」和被结束前过了几条。

到时限时 Mac 那头（mac-swiftpm.sh）结束测试进程，往测试日志里写一句「!!! 超过 N 秒」。原来这边不认这一句：
测试日志里最后一条「Executed」是此前跑完的那个测试类的，于是那一行写成「实际跑了 5 条，0 败，0 跳过」——在一台
真的 Mac 上试过：过了 185 条、正跑着被结束，写出来的就是这一句；一条都还没开始就到时限的，写的是「一条都没跑
（看一下正则，或者编译没过）」。两种都没有「超时」两个字，整件的退出码是 1，可贴进报告的那一行容易读错。

这里在假 Mac 上（见 fake_mac.py）让假的 `swift test` 跑完一个类之后不返回，时限给 2 秒。
没验的：真的测试程序被结束时还会打什么（真 Mac 上那一遍它没来得及打别的）。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import unittest

from fake_mac import FakeMac, suite


class TimedOutCasesSaySo(unittest.TestCase):
    def setUp(self):
        self.mac = FakeMac()
        self.addCleanup(self.mac.close)

    def test_cut_off_part_way_the_line_says_timed_out_and_how_many_had_passed(self):
        self.mac.control("printed.txt", suite("FooTests", 5) + "\n")
        self.mac.test_script('cat "$FAKE_CTL/printed.txt"\nsleep 30')
        done = self.mac.candidate("FooTests|SlowTests", MAC_TEST_LIMIT="2")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        line = done.stdout.splitlines()[0]
        self.assertIn("｜用例：超时：到 2 秒被结束，没跑完（被结束前过了 5 条）｜", line)
        self.assertNotIn("实际跑了", line)
        self.assertNotIn("0 败", line)

    def test_cut_off_before_anything_started_it_still_says_timed_out(self):
        self.mac.test_script("sleep 30")
        done = self.mac.candidate("FooTests", MAC_TEST_LIMIT="2")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        line = done.stdout.splitlines()[0]
        self.assertIn("｜用例：超时：到 2 秒被结束，没跑完（被结束前过了 0 条）｜", line)
        self.assertNotIn("看一下正则", line)

    def test_within_the_limit_nothing_about_a_timeout(self):
        done = self.mac.candidate("FooTests", MAC_TEST_LIMIT="20")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertNotIn("超时", done.stdout)


if __name__ == "__main__":
    unittest.main()
