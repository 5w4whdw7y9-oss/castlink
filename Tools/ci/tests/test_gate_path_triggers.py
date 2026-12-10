"""Tools/ci/gate.sh --changed：按「这次动没动某些路径」决定跑不跑的那两组脚本用例。

Tools/xcode/tests 只在动了 Tools/xcode 时跑，Tools/ci/script-tests 只在动了跑测试的那几个脚本时跑。「动没动」
原来只问 `git diff`，它看不到新加还没跟踪的文件：新写一份用例、还没 `git add` 就先跑一遍增量门禁的话，它自己
那一组不会跑。现在没跟踪的也算动了；被忽略的文件不算。

台子是 test_local_check.py 的那一个（临时仓库加假的 swift，跑真的 gate.sh）。两组用例各放一条桩：跑到了就在
环境变量 GATE_MARKS 给的目录里留一个文件。

    python3 -m unittest discover -s Tools/ci/tests
"""

import unittest
from pathlib import Path

from test_local_check import DEFAULT_TRUNK, GateHarness

MARKING_TEST = """import os
import unittest
from pathlib import Path


class LeavesAMark(unittest.TestCase):
    def test_leave_a_mark(self):
        Path(os.environ["GATE_MARKS"], "{name}").write_text("跑到了\\n", encoding="utf-8")
"""


class GatePathTriggerTests(GateHarness):
    def setUp(self):
        super().setUp()
        self.marks = Path(self.tmp.name) / "marks"
        self.marks.mkdir()
        # 和仓库里的忽略表一样的两行：门禁的记录、跑脚本用例留下的字节码缓存。
        (self.tree / ".gitignore").write_text(".build/\n__pycache__/\n", encoding="utf-8")
        (self.tree / "Tools/xcode/tests/test_mark.py").write_text(MARKING_TEST.format(name="xcode"), encoding="utf-8")
        (self.tree / "Tools/ci/script-tests/test_mark.py").write_text(MARKING_TEST.format(name="scripts"), encoding="utf-8")
        (self.tree / "Tools/xcode/deploy.sh").write_text("exit 0\n", encoding="utf-8")
        self._git("add", "-A")
        self._git("commit", "-q", "-m", "两组用例各一条桩")
        self._git("branch", "-f", DEFAULT_TRUNK, "HEAD")

    def ran(self):
        """跑一遍增量门禁，回来的是这一遍跑到了哪几组。"""
        for mark in self.marks.iterdir():
            mark.unlink()
        done = self._run_gate(extra_env={"GATE_MARKS": str(self.marks)})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return sorted(mark.name for mark in self.marks.iterdir())

    def write(self, name, text="x\n"):
        path = self.tree / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def test_nothing_touched_runs_neither_group_however_often_the_gate_runs(self):
        # 第二遍时上一遍留下的记录和字节码缓存已经在了：被忽略的，不算动了。
        self.assertEqual(self.ran(), [])
        self.assertEqual(self.ran(), [])

    def test_a_tracked_file_changed_under_the_path_runs_its_group(self):
        self.write("Tools/xcode/deploy.sh", "exit 1\n")
        self.assertEqual(self.ran(), ["xcode"])

    def test_a_new_untracked_file_under_the_path_runs_its_group_too(self):
        self.write("Tools/xcode/tests/test_new.py", "import unittest\n")
        self.assertEqual(self.ran(), ["xcode"])

    def test_the_same_for_the_other_group(self):
        self.write("Tools/ci/script-tests/test_new.py", "import unittest\n")
        self.assertEqual(self.ran(), ["scripts"])

    def test_an_ignored_file_under_the_path_does_not_count(self):
        self.write("Tools/xcode/__pycache__/deploy.cpython-399.pyc")
        self.write("Tools/ci/script-tests/__pycache__/x.cpython-399.pyc")
        self.assertEqual(self.ran(), [])

    def test_a_new_file_elsewhere_runs_neither_group(self):
        self.write("docs/notes.md")
        self.assertEqual(self.ran(), [])


if __name__ == "__main__":
    unittest.main()
