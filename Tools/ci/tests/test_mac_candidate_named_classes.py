"""Tools/ci/mac-candidate.sh：点名的测试类一个都不能落空，结果那一行写出跑了哪几个类。

点名用的是一个正则，原样交给 `swift test --filter`。点两个类、其中一个名字写错，Mac 上只跑了另一个，原来的
结果行是「实际跑了 5 条，0 败」、退出码 0——跑了哪几个类只在日志里，贴进报告的那一行看不出少跑了。

这里在假 Mac 上（见 fake_mac.py）摆好「Mac 上实际跑了哪几个类」，看：正则里并列的每一个都要匹配到至少一条
实际跑了的用例，有一个没匹配到就不算过、那一行说是哪一个；都匹配到时那一行列出类名。假的 `swift test` 不看
正则（跑了什么是用例摆的），所以这里验的是「拿点的名字去对实际跑了的」这一步，不是 swift 自己怎么筛。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import unittest

from fake_mac import FakeMac


class NamedClassesMustAllRun(unittest.TestCase):
    def setUp(self):
        self.mac = FakeMac()
        self.addCleanup(self.mac.close)

    def line(self, done):
        return done.stdout.splitlines()[0]

    def test_every_named_class_ran_and_the_line_names_them(self):
        self.mac.tests_pass(("FooTests", 5), ("BarTests", 7))
        done = self.mac.candidate("FooTests|BarTests")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("｜用例：实际跑了 12 条（2 个类：BarTests、FooTests），0 败，0 跳过｜", self.line(done))

    def test_a_misspelt_class_is_not_a_pass(self):
        # 点了两个，Mac 上只有 FooTests 跑了：另一个名字写错了，什么都没匹配到。
        self.mac.tests_pass(("FooTests", 5))
        done = self.mac.candidate("FooTests|BarTestz")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("｜用例：点名的「BarTestz」没对上实际跑了的用例（名字写错了？）；实际跑了 5 条（1 个类：FooTests），0 败，0 跳过｜",
                      self.line(done))
        # 别的两段照实：编过的还是写编过。
        self.assertIn("｜SwiftPM：过（", self.line(done))
        self.assertIn("｜App：编过（", self.line(done))

    def test_alternatives_inside_one_group_are_checked_one_by_one(self):
        # `^(甲|乙)\\.` 这种写法：点的是模块名。
        self.mac.tests_pass(("FooTests", 5))
        done = self.mac.candidate(r"^(Module|Nodule)\.")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("点名的「Nodule」没对上实际跑了的用例", self.line(done))

        done = self.mac.candidate(r"^(?:Module)\.(FooTests|BazTests)/")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("点名的「BazTests」没对上实际跑了的用例", self.line(done))

    def test_a_name_down_to_one_case_counts_when_that_case_ran(self):
        self.mac.tests_pass(("FooTests", 5), ("BarTests", 2))
        done = self.mac.candidate("FooTests/test3|BarTests")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        done = self.mac.candidate("FooTests/test9|BarTests")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("点名的「FooTests/test9」没对上实际跑了的用例", self.line(done))

    def test_a_name_written_in_a_way_that_cannot_be_checked_here_is_not_a_pass(self):
        # 并列的两个里，后一个是这边读不了的写法：它核不了，前一个没对上的也不能因此被抹掉。
        self.mac.tests_pass(("FooTests", 5))
        done = self.mac.candidate(r"BarTestz|\p{Lu}ooTests")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        line = self.line(done)
        self.assertIn("点名的「BarTestz、", line)
        self.assertIn("这种写法这边核不了", line)
        self.assertIn("没对上实际跑了的用例", line)

        done = self.mac.candidate(r"FooTests|\p{Lu}arTests")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("这种写法这边核不了", self.line(done))

    def test_one_plain_name_is_left_as_it_was(self):
        self.mac.tests_pass(("FooTests", 5))
        done = self.mac.candidate("FooTests")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("｜用例：实际跑了 5 条（1 个类：FooTests），0 败，0 跳过｜", self.line(done))

    def test_a_long_list_of_classes_is_cut_at_six(self):
        self.mac.tests_pass(*[("Suite%dTests" % index, 1) for index in range(8)])
        done = self.mac.candidate("Suite")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(
            "实际跑了 8 条（8 个类：Suite0Tests、Suite1Tests、Suite2Tests、Suite3Tests、Suite4Tests、Suite5Tests 等），0 败",
            self.line(done))

    def test_without_the_list_of_cases_that_ran_it_is_not_a_pass(self):
        # 总数那一行在，可一条「开始跑」的记录都没带回来：点名的类核不了，不当成过。
        self.mac.test_script('printf "\\t Executed 5 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\\n"')
        done = self.mac.candidate("FooTests")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("｜用例：实际跑了 5 条，可没带回跑的是哪些用例，点名的类核不了｜", self.line(done))


if __name__ == "__main__":
    unittest.main()
