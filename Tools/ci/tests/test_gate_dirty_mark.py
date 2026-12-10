"""Tools/ci/gate.sh：工作树里有没提交的东西时，门禁那一行的提交号后面标着「+有未提交的改动」。

仓库里哪儿的都算。原来只看 Sources、Tests、Package.swift：脚本、文档、App/ 下有没提交的改动时那一行照样
只写提交号，读的人以为测的就是那个提交——可 lint、脚本用例、各样核对读的是整棵树。被忽略的文件不算
（门禁自己的记录就写在 .build 下面）。

台子是 test_local_check.py 的那一个（临时仓库加假的 swift，跑真的 gate.sh）。

    python3 -m unittest discover -s Tools/ci/tests
"""

import unittest

from test_local_check import DEFAULT_TRUNK, GateHarness

MARK = "+有未提交的改动"


class GateDirtyMarkTests(GateHarness):
    def setUp(self):
        super().setUp()
        # 和仓库里的忽略表一样的两行：门禁的记录、跑脚本用例留下的字节码缓存。
        (self.tree / ".gitignore").write_text(".build/\n__pycache__/\n", encoding="utf-8")
        (self.tree / "docs").mkdir()
        (self.tree / "docs/notes.md").write_text("说明\n", encoding="utf-8")
        (self.tree / "Sources/A.swift").write_text("let a = 1\n", encoding="utf-8")
        self._git("add", "-A")
        self._git("commit", "-q", "-m", "文档、一个源文件、忽略表")
        self._git("branch", "-f", DEFAULT_TRUNK, "HEAD")

    def gate_line(self):
        done = self._run_gate()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        line = done.stdout.strip().splitlines()[-1]
        self.assertTrue(line.startswith("gate｜"), line)
        return line

    def test_a_clean_tree_carries_no_mark_however_often_the_gate_runs(self):
        # 第二遍时上一遍留下的东西（.build 下的记录、字节码缓存）已经在了：都是被忽略的，不算。
        for _ in range(2):
            self.assertNotIn(MARK, self.gate_line())
        self.assertTrue((self.tree / ".build").is_dir(), "门禁的记录在 .build 下面")

    def test_an_uncommitted_change_anywhere_is_marked(self):
        changes = {
            "源文件改了": lambda: (self.tree / "Sources/A.swift").write_text("let a = 2\n", encoding="utf-8"),
            "文档改了": lambda: (self.tree / "docs/notes.md").write_text("改了\n", encoding="utf-8"),
            "根目录下新加一个没跟踪的文件": lambda: (self.tree / "notes.txt").write_text("x\n", encoding="utf-8"),
            "git add 了还没提交": lambda: (
                (self.tree / "docs/more.md").write_text("x\n", encoding="utf-8"),
                self._git("add", "docs/more.md"),
            ),
        }
        for what, change in changes.items():
            with self.subTest(what):
                self.assertNotIn(MARK, self.gate_line(), "改之前")
                change()
                self.assertIn(MARK, self.gate_line())
                self._git("reset", "-q", "--hard", "HEAD")
                self._git("clean", "-q", "-fd")


if __name__ == "__main__":
    unittest.main()
