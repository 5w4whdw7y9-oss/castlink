"""Tools/ci/gate.sh：门禁自己的脚本用例里有跳过的，那一行里写出是哪一组、几条。

门禁跑三组脚本用例（Tools/ci/tests 每遍都跑，Tools/xcode/tests、Tools/ci/script-tests 动了对应的路径才跑），原来
只收退出码：有用例被跳过（这台机器上没有它要的编译器、找不到编好的测试程序……）时退出码照样是 0，跳过只留在
lint 的记录里，那一行还是「lint 干净」。跳过的没有验任何东西：不算红，但要看得见。

台子是 test_local_check.py 的那一个（临时仓库加假的 swift，跑真的 gate.sh）。

    python3 -m unittest discover -s Tools/ci/tests
"""

import unittest

from test_local_check import DEFAULT_TRUNK, GateHarness

ALL_RUN = """import unittest


class Stub(unittest.TestCase):
    def test_one(self): pass
    def test_two(self): pass
"""

ONE_SKIPPED = """import unittest


class Stub(unittest.TestCase):
    def test_one(self): pass

    @unittest.skip("这台机器上做不了")
    def test_two(self): pass
"""

WHOLE_CLASS_SKIPPED = """import unittest


@unittest.skipUnless(False, "要一样这台机器上没有的东西")
class Needy(unittest.TestCase):
    def test_one(self): pass
    def test_two(self): pass
    def test_three(self): pass


class Plain(unittest.TestCase):
    def test_one(self): pass
"""

FAILING_WITH_A_SKIP = """import unittest


class Stub(unittest.TestCase):
    def test_one(self): self.fail("不过")

    @unittest.skip("这台机器上做不了")
    def test_two(self): pass
"""


class GateScriptSkipTests(GateHarness):
    def setUp(self):
        super().setUp()
        # 和仓库里的忽略表一样的两行：门禁的记录、跑脚本用例留下的字节码缓存。
        (self.tree / ".gitignore").write_text(".build/\n__pycache__/\n", encoding="utf-8")
        self.commit("忽略表")

    def commit(self, message):
        """台子里的改动算主干上原有的（和主干比不出改动）。"""
        self._git("add", "-A")
        self._git("commit", "-q", "-m", message)
        self._git("branch", "-f", DEFAULT_TRUNK, "HEAD")

    def put_tests(self, directory, text):
        (self.tree / directory / "test_stub.py").write_text(text, encoding="utf-8")
        self.commit(f"{directory} 的桩")

    def gate(self):
        done = self._run_gate()
        line = done.stdout.strip().splitlines()[-1]
        self.assertTrue(line.startswith("gate｜"), done.stdout + done.stderr)
        return line, done.returncode, done.stdout

    def test_with_nothing_skipped_the_line_is_as_it_was(self):
        self.put_tests("Tools/ci/tests", ALL_RUN)
        line, code, _ = self.gate()
        self.assertEqual(code, 0, line)
        self.assertIn("｜lint 干净｜持锁", line)
        self.assertNotIn("跳过", line)

    def test_a_skipped_script_test_is_on_the_line_with_its_group_and_does_not_fail_the_gate(self):
        self.put_tests("Tools/ci/tests", ONE_SKIPPED)
        line, code, output = self.gate()
        self.assertEqual(code, 0, line)
        self.assertIn("｜lint 干净｜脚本用例跳过：Tools/ci/tests 1 条｜持锁", line)
        self.assertIn("哪几条、为什么跳过：python3 -m unittest discover -v -s", output)

    def test_a_whole_class_skipped_counts_every_test_in_it(self):
        self.put_tests("Tools/ci/tests", WHOLE_CLASS_SKIPPED)
        line, code, _ = self.gate()
        self.assertEqual(code, 0, line)
        self.assertIn("脚本用例跳过：Tools/ci/tests 3 条", line)

    def test_each_group_that_ran_is_named_with_its_own_count(self):
        self.put_tests("Tools/ci/tests", ONE_SKIPPED)
        self.put_tests("Tools/xcode/tests", WHOLE_CLASS_SKIPPED)
        line, _, _ = self.gate()
        self.assertIn("脚本用例跳过：Tools/ci/tests 1 条｜", line, "另一组这一遍没动、没跑，不提它")
        # 动一下 Tools/xcode（新加一个还没跟踪的文件）：它那一组这一遍也跑。
        (self.tree / "Tools/xcode/new.sh").write_text("exit 0\n", encoding="utf-8")
        line, code, _ = self.gate()
        self.assertEqual(code, 0, line)
        self.assertIn("脚本用例跳过：Tools/ci/tests 1 条、Tools/xcode/tests 3 条｜", line)

    def test_the_third_group_is_counted_too(self):
        self.put_tests("Tools/ci/tests", ALL_RUN)
        # 新加一份还没跟踪的用例：这一组因此要跑，它里面跳过的也数。
        (self.tree / "Tools/ci/script-tests/test_stub.py").write_text(ONE_SKIPPED, encoding="utf-8")
        line, code, _ = self.gate()
        self.assertEqual(code, 0, line)
        self.assertIn("｜lint 干净｜脚本用例跳过：Tools/ci/script-tests 1 条｜", line)

    def test_a_group_that_fails_still_says_how_many_it_skipped(self):
        self.put_tests("Tools/ci/tests", FAILING_WITH_A_SKIP)
        line, code, _ = self.gate()
        self.assertEqual(code, 1, line)
        self.assertIn("Tools/ci/tests 的用例不过", line)
        self.assertIn("脚本用例跳过：Tools/ci/tests 1 条", line)


if __name__ == "__main__":
    unittest.main()
