"""Mac 上那份工作副本不干净的时候不编，说清是哪几处（mac-swiftpm.sh、mac-candidate.sh、mac-follow*.sh）。

Mac 上的工作副本是几个人共用的。`git checkout` 换到要编的那一笔时，不动别人留在里面的东西：已跟踪的文件上没提交
的改动（和这一笔不冲突的）照样留着，源码目录里多出来的文件 SwiftPM 也会一起编。原来的脚本不看这个，带着它们
照编，结果那一行写的是这一笔的号、三段都「过」——号对着的不是纯的这一笔。

这里在假 Mac 上（见 fake_mac.py）摆出这两种，看：不编（假的 swift 一次都没被叫去 build）、结果那一行写「没编」、
列出是哪个文件、退出码不是 0；还原之后照常编。常驻的那只（mac-follow.sh）同样：不记成「过」、不记成跟过，
还原之后下一轮自己编。
没验的：真 Mac 上 `git status` 列出来的样子（这里用的是本机的 git）。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import unittest

from fake_mac import FakeMac


class WorkingCopyOnTheMacMustBeClean(unittest.TestCase):
    def setUp(self):
        self.mac = FakeMac()
        self.addCleanup(self.mac.close)

    def builds(self):
        return self.mac.builds()

    def first_candidate_leaves_a_working_copy(self):
        done = self.mac.candidate("FooTests")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("SwiftPM：过", done.stdout)
        self.assertEqual(self.builds(), 1)
        return self.mac.mac_path("castlink-src")

    def test_a_change_someone_left_in_a_tracked_file_stops_the_candidate(self):
        source = self.first_candidate_leaves_a_working_copy()
        with open(os.path.join(source, "Package.resolved"), "a", encoding="utf-8") as handle:
            handle.write("// 别人留下的改动\n")
        short = self.mac.commit("Sources/A/a.swift", "// a\n// b\n")

        done = self.mac.candidate("FooTests")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        first = done.stdout.splitlines()[0]
        self.assertTrue(first.startswith(f"mac-candidate｜{short}｜没编：Mac 上那份共用的工作副本不干净"), first)
        self.assertNotIn("过（", done.stdout)
        self.assertIn("M Package.resolved", done.stdout)
        self.assertEqual(self.builds(), 1, "不干净的时候不该去编")
        # 不替人清：那处改动还在。
        self.assertIn("M Package.resolved", self.mac.git("status", "--porcelain", cwd=source))

    def test_an_extra_source_file_stops_the_candidate(self):
        source = self.first_candidate_leaves_a_working_copy()
        with open(os.path.join(source, "Sources", "A", "leftover.swift"), "w", encoding="utf-8") as handle:
            handle.write("// 多出来的源文件\n")

        done = self.mac.candidate("FooTests")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("没编：Mac 上那份共用的工作副本不干净", done.stdout.splitlines()[0])
        self.assertIn("?? Sources/A/leftover.swift", done.stdout)
        self.assertEqual(self.builds(), 1)

    def test_once_put_back_the_candidate_builds_again(self):
        source = self.first_candidate_leaves_a_working_copy()
        leftover = os.path.join(source, "Sources", "A", "leftover.swift")
        with open(leftover, "w", encoding="utf-8") as handle:
            handle.write("// 多出来的源文件\n")
        self.assertEqual(self.mac.candidate("FooTests").returncode, 1)
        os.remove(leftover)

        done = self.mac.candidate("FooTests")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("SwiftPM：过", done.stdout)
        self.assertEqual(self.builds(), 2)

    def test_files_outside_the_source_directories_do_not_count(self):
        # 根目录下各人留的输出文件、别的目录里没跟踪的东西不进编译：不拦。
        source = self.first_candidate_leaves_a_working_copy()
        with open(os.path.join(source, ".someones-output.txt"), "w", encoding="utf-8") as handle:
            handle.write("x\n")
        os.makedirs(os.path.join(source, "Tools", "scratch"))
        with open(os.path.join(source, "Tools", "scratch", "note.txt"), "w", encoding="utf-8") as handle:
            handle.write("x\n")

        done = self.mac.candidate("FooTests")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(self.builds(), 2)

    def test_the_standing_loop_does_not_call_it_a_pass_and_comes_back_once_put_back(self):
        done = self.mac.follow_once()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("｜过｜", self.mac.follow_file("latest.txt").splitlines()[0])
        source = self.mac.mac_path("castlink-follow")
        leftover = os.path.join(source, "Sources", "A", "leftover.swift")
        with open(leftover, "w", encoding="utf-8") as handle:
            handle.write("// 多出来的源文件\n")
        short = self.mac.commit("Sources/A/a.swift", "// a\n// b\n")
        before = self.builds()

        self.mac.follow_once()
        latest = self.mac.follow_file("latest.txt")
        self.assertIn(f"mac-follow｜{short}｜", latest.splitlines()[0])
        self.assertIn("｜没编（Mac 上的工作副本不干净）｜", latest.splitlines()[0])
        self.assertIn("?? Sources/A/leftover.swift", latest)
        self.assertEqual(self.builds(), before, "不干净的时候不该去编")
        self.assertNotEqual(self.mac.follow_file("last-followed").strip(), self.mac.git("rev-parse", "HEAD"),
                            "没编的这一笔不该记成跟过")
        self.assertIn("工作副本不干净", self.mac.follow_file("heartbeat"))
        # 同一笔再来一圈：不再往记录里多写一行。
        lines = self.mac.follow_file("follow.log").count("没编——")
        self.mac.follow_once()
        self.assertEqual(self.mac.follow_file("follow.log").count("没编——"), lines)

        os.remove(leftover)
        self.mac.follow_once()
        self.assertIn(f"mac-follow｜{short}｜", self.mac.follow_file("latest.txt").splitlines()[0])
        self.assertIn("｜过｜", self.mac.follow_file("latest.txt").splitlines()[0])
        self.assertEqual(self.mac.follow_file("last-followed").strip(), self.mac.git("rev-parse", "HEAD"))


if __name__ == "__main__":
    unittest.main()
