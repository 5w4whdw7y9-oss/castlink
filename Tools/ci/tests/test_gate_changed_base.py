"""Tools/ci/gate.sh --changed：基准（主干）不存在时门禁不过，不是「没有要跑的用例」。

`--changed` 先问 affected.py 哪些测试包受影响。基准是一条不存在的分支时 affected.py 失败——门禁原来把它的
输出接着管道拼成一行，看到的是管道后一段的退出码，于是当成「一个测试包也不受影响」：一条用例不跑，照样报过。
主干叫什么是环境变量 CASTLINK_TRUNK 给的，忘了给、默认的那个名字在这份克隆里又没有，就是这种情形。

台子是 test_local_check.py 的那一个（临时仓库加假的 swift，跑真的 gate.sh）；affected.py 换成一个桩，基准
不存在时和真的一样失败，存在时照环境变量 FAKE_AFFECTED 报受影响的测试包。

    python3 -m unittest discover -s Tools/ci/tests
"""

import unittest

from test_local_check import DEFAULT_TRUNK, GateHarness

AFFECTED = """import os
import subprocess
import sys

base = sys.argv[sys.argv.index("--base") + 1]
found = subprocess.run(["git", "rev-parse", "--verify", "-q", base + "^{commit}"], capture_output=True)
if found.returncode != 0:
    print(f"git diff 失败：fatal: ambiguous argument '{base}...HEAD'", file=sys.stderr)
    sys.exit(1)
names = os.environ.get("FAKE_AFFECTED", "").split()
if "--format" in sys.argv:
    print("\\n".join(names))
    sys.exit(0)
print(f"改动的文件 1 个；受影响的测试包 {len(names)} / 2 个")
"""

RUNNER = """#!/usr/bin/env bash
echo "$*" > "$(git rev-parse --show-toplevel)/runner-arguments"
exit 0
"""

SUMMARY = "print('2 过 / 0 败 / 0 跳过（2 个测试包）')\n"


class GateChangedBaseTests(GateHarness):
    def setUp(self):
        super().setUp()
        for name, text in (("affected.py", AFFECTED), ("gate_summary.py", SUMMARY), ("test-with-timeout.sh", RUNNER)):
            (self.tree / "Tools/ci" / name).write_text(text, encoding="utf-8")
        (self.tree / "Tools/ci/test-with-timeout.sh").chmod(0o755)
        # 桩也算主干上原有的：和主干比不出改动（比出动了跑测试的脚本的话，门禁还要去跑它的脚本用例）。
        self._git("add", "-A")
        self._git("commit", "-q", "-m", "桩")
        self._git("branch", "-f", DEFAULT_TRUNK, "HEAD")
        self.runner_arguments = self.tree / "runner-arguments"

    def last_line(self, done):
        return done.stdout.strip().splitlines()[-1]

    def test_a_trunk_that_does_not_exist_fails_the_gate_instead_of_running_nothing(self):
        done = self._run_gate(extra_env={"CASTLINK_TRUNK": "no-such-branch"})
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn("算不出受影响的测试包（Tools/ci/affected.py 失败，基准 no-such-branch）", self.last_line(done))
        self.assertNotIn("没有要跑的用例", done.stdout)
        self.assertIn("git diff 失败", done.stderr, "affected.py 说的原因要看得到")
        self.assertFalse(self.runner_arguments.exists(), "没起测试")

    def test_so_does_a_base_on_the_command_line_that_does_not_exist(self):
        done = self._run_gate("--base", "no-such-commit")
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn("基准 no-such-commit", self.last_line(done))
        self.assertNotIn("没有要跑的用例", done.stdout)

    def test_without_the_variable_a_repository_that_has_no_default_trunk_fails_too(self):
        # 不给变量时基准是脚本里默认的名字。这份仓库里没有它（主干是本地的一条分支、叫别的名字，又忘了给变量）：
        # 不过，说出找的是哪个名字。
        self._git("branch", "-m", DEFAULT_TRUNK, "trunk")
        done = self._run_gate()
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn(f"基准 {DEFAULT_TRUNK}）", self.last_line(done))
        self.assertNotIn("没有要跑的用例", done.stdout)

    def test_with_a_base_that_exists_and_nothing_affected_no_test_runs_and_the_gate_passes(self):
        done = self._run_gate()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("没有要跑的用例", self.last_line(done))
        self.assertFalse(self.runner_arguments.exists(), "没起测试")

    def test_the_affected_bundles_reach_the_test_runner_joined_by_commas(self):
        done = self._run_gate(extra_env={"FAKE_AFFECTED": "ATests BTests"})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("--bundles ATests,BTests --skip-build", self.runner_arguments.read_text(encoding="utf-8"))
        self.assertIn("2 过 / 0 败", self.last_line(done))


if __name__ == "__main__":
    unittest.main()
