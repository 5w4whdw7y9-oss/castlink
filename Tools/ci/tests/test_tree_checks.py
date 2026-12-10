"""Tools/ci/tree_checks.py：被忽略的源文件、检出了主干分支本身，这两样门禁要说出来、不放过。

拿一个临时的 git 仓库走。

    python3 -m unittest discover -s Tools/ci/tests
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[1]
SCRIPT = CI / "tree_checks.py"
# 脚本里默认的主干名。台子里没有叫 origin 的远端，这个名字在这里就是一条本地分支（几棵树共用的那条主干）。
TRUNK = "origin/main"

# 和仓库里那一份 .gitignore 有关的几条。
IGNORE = ".build/\n.DS_Store\n*.cer\nsecrets/\nIdentityImport/\nlogs/\nApp/Signing.local.xcconfig\n"


class TreeChecksTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.tree = Path(self.directory.name) / "tree"
        self.tree.mkdir()
        self.git("init", "-q", "-b", TRUNK)
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "test")
        self.write(".gitignore", IGNORE)
        self.write("Sources/Core/Thing.swift", "struct Thing {}\n")
        self.write("Tests/CoreTests/ThingTests.swift", "import XCTest\n")
        self.git("add", "-A", ".")
        self.git("commit", "-q", "-m", "主干上原有的")
        # 各人的工作树是游离的头。
        self.git("checkout", "-q", "--detach")
        # 我们自己的摆法：几棵工作树共用一个仓库。这是另一个人的那一棵。
        self.other = Path(self.directory.name) / "someone-elses"
        self.git("worktree", "add", "-q", "--detach", str(self.other))

    def git(self, *arguments):
        done = subprocess.run(["git", *arguments], cwd=self.tree, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def write(self, name, text="x\n"):
        path = self.tree / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def check(self, *arguments, **environment):
        env = {key: value for key, value in os.environ.items() if key != "CASTLINK_TRUNK"}
        env.update(environment)
        done = subprocess.run(
            [sys.executable, str(SCRIPT), *arguments], cwd=self.tree, env=env, capture_output=True, text=True)
        self.assertEqual(done.stderr, "")
        return done.returncode, done.stdout.strip().splitlines()

    def test_a_tree_with_nothing_wrong_says_nothing(self):
        self.assertEqual(self.check(), (0, []))

    def test_a_source_file_inside_an_ignored_folder_is_named_with_the_rule_that_hides_it(self):
        # 有过的那一次：新目录的名字正好撞上防证书进仓库的那一条。
        self.write("Sources/Apple/IdentityImport/Draft.swift", "struct Draft {}\n")
        self.assertEqual(self.git("status", "--porcelain"), "", "前提：git status 不提它")
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertEqual(
            lines[0], "被忽略的文件：Sources/Apple/IdentityImport/Draft.swift（.gitignore:5:IdentityImport/）")
        self.assertEqual(lines[-1], "被 .gitignore 忽略的源文件 1 个")

    def test_an_ignored_test_resource_counts_too(self):
        # 用例的资源文件被忽略：本机读得到、照过，别处没有这个文件。
        self.write("Tests/CoreTests/Resources/fixture.cer")
        self.write("Tests/CoreTests/logs/recorded.txt")
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertIn("被忽略的文件：Tests/CoreTests/Resources/fixture.cer（.gitignore:3:*.cer）", lines)
        self.assertIn("被忽略的文件：Tests/CoreTests/logs/recorded.txt（.gitignore:6:logs/）", lines)
        self.assertEqual(lines[-1], "被 .gitignore 忽略的源文件 2 个")

    def test_what_is_left_alone(self):
        self.write("Sources/Core/.DS_Store")  # 系统自己放的
        self.write(".build/debug/Generated.swift")  # 不在源码目录里
        self.write("logs/today.txt")
        self.write("App/Signing.local.xcconfig")  # App 下只看 .swift：这个本来就该被忽略
        self.write("Sources/Core/NotAddedYet.swift")  # 没被忽略、只是还没加：git status 会提，不归这里管
        self.assertEqual(self.check(), (0, []))

    def test_an_ignored_swift_file_under_app_counts(self):
        self.write("App/CastLink/secrets/Keys.swift")
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertEqual(lines[0], "被忽略的文件：App/CastLink/secrets/Keys.swift（.gitignore:4:secrets/）")

    def test_a_tree_that_has_the_trunk_itself_checked_out(self):
        self.git("checkout", "-q", TRUNK)
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertIn(f"这棵树检出的是主干分支本身（{TRUNK}）", lines[0])
        self.assertIn("git checkout --detach", lines[0])
        self.assertEqual(lines[-1], "这棵树检出的是主干分支本身")

    def test_a_lone_clone_may_have_the_trunk_checked_out(self):
        # 单独克隆下来的那一份：只有这一棵树，检出的本来就是主干分支。照拦的话刚克隆下来头一遍门禁就不过
        # （照文档从头走一遍时撞到的）。被忽略的源文件在这样的树里照查。
        self.git("worktree", "remove", "--force", str(self.other))
        self.git("checkout", "-q", TRUNK)
        self.assertEqual(self.check(), (0, []))
        self.write("Sources/Apple/IdentityImport/Draft.swift")
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertEqual(lines[-1], "被 .gitignore 忽略的源文件 1 个")

    def test_a_branch_of_ones_own_is_fine(self):
        self.git("checkout", "-q", "-b", "my-work")
        self.assertEqual(self.check(), (0, []))

    def test_the_trunk_can_be_named(self):
        self.git("checkout", "-q", "-b", "my-work")
        self.assertEqual(self.check("--trunk", "my-work")[0], 1)
        self.assertEqual(self.check(CASTLINK_TRUNK="my-work")[0], 1)
        self.assertEqual(self.check(CASTLINK_TRUNK="something-else")[0], 0)
        # 给了个空的当没给：默认的主干不是这条分支，过；换到默认的主干上就不过。
        self.assertEqual(self.check(CASTLINK_TRUNK="")[0], 0)
        self.git("checkout", "-q", TRUNK)
        self.assertEqual(self.check(CASTLINK_TRUNK="")[0], 1)

    def test_both_at_once_are_both_in_the_last_line(self):
        self.write("Sources/Apple/IdentityImport/Draft.swift")
        self.git("checkout", "-q", TRUNK)
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertEqual(lines[-1], "被 .gitignore 忽略的源文件 1 个、这棵树检出的是主干分支本身")

    def test_the_gate_runs_it_and_does_not_pass_when_it_fails(self):
        gate = (CI / "gate.sh").read_text(encoding="utf-8")
        self.assertIn("python3 Tools/ci/tree_checks.py", gate)
        after = gate.split("python3 Tools/ci/tree_checks.py", 1)[1].split("# 一、编译", 1)[0]
        self.assertIn("locks_failed=1", after, "它不过，门禁那一遍就不过")


if __name__ == "__main__":
    unittest.main()
