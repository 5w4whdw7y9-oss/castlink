"""Tools/ci/push-when-green.sh：门禁退出码是 0 才推；主干在门禁跑的时候动了就不推、交给人定。

拿一个临时的 git 仓库走：`Tools/ci/` 里放真的 push-when-green.sh，旁边的 gate.sh / mac-candidate.sh 是假的——
假门禁打一行结果、照环境变量给的退出码退出，还可以在「跑」的当中让主干多一笔。
主干在另一个仓库里的那几条（名字写成「远端/分支」）另起一个只放提交的仓库当「那边」。

    python3 -m unittest discover -s Tools/ci/script-tests
"""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "push-when-green.sh"
# 脚本里默认的主干名。台子里没有叫 origin 的远端，这个名字在这里就是一条本地分支（几棵树共用的那条主干）；
# 克隆下来的那一份里它才是远端的主干，那种情形最后单有一条用例。
TRUNK = "origin/main"

FAKE_GATE = r"""#!/usr/bin/env bash
# 假门禁：记下自己被怎么叫的；FAKE_GATE_MOVES_TRUNK=1 时让主干多一笔；照 FAKE_GATE_EXIT 退出。
echo "$*" > "$(git rev-parse --show-toplevel)/.build/gate-arguments"
if [ "${FAKE_GATE_MOVES_TRUNK:-0}" = 1 ]; then
    other=$(mktemp -d)
    git worktree add -q --detach "$other" origin/main
    (cd "$other" && echo more >> elsewhere.txt && git add elsewhere.txt && git commit -q -m "别人推上主干的一笔" &&
        git push -q . HEAD:origin/main)
    git worktree remove --force "$other"
fi
# FAKE_GATE_CHECKS_OUT_TRUNK=<目录>：门禁「跑」的当中，有人在那个目录里把主干分支本身检出来了。
if [ -n "${FAKE_GATE_CHECKS_OUT_TRUNK:-}" ]; then
    git worktree add -q "$FAKE_GATE_CHECKS_OUT_TRUNK" origin/main
fi
# FAKE_GATE_MOVES_REMOTE=<仓库>：门禁「跑」的当中，别人往那个仓库的 main 推了一笔。
if [ -n "${FAKE_GATE_MOVES_REMOTE:-}" ]; then
    other=$(mktemp -d)
    git clone -q "$FAKE_GATE_MOVES_REMOTE" "$other/clone"
    (cd "$other/clone" && echo more >> elsewhere.txt && git add elsewhere.txt &&
        git -c user.name=other -c user.email=other@example.invalid commit -q -m "别人推到那边主干的一笔" &&
        git push -q origin HEAD:main)
    rm -rf "$other"
fi
echo "${FAKE_GATE_LINE:-gate｜abc 增量编｜核 0-2｜10 过 / 0 败 / 0 跳过（1 个测试包）｜lint 干净}"
exit "${FAKE_GATE_EXIT:-0}"
"""

FAKE_MAC = r"""#!/usr/bin/env bash
echo "$*" > "$(git rev-parse --show-toplevel)/.build/mac-arguments"
echo "mac-candidate｜假的"
exit "${FAKE_MAC_EXIT:-0}"
"""


class PushWhenGreenTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.tree = Path(self.directory.name) / "tree"
        (self.tree / "Tools" / "ci").mkdir(parents=True)
        (self.tree / ".build").mkdir()
        shutil.copy(SCRIPT, self.tree / "Tools" / "ci" / "push-when-green.sh")
        for name, text in (("gate.sh", FAKE_GATE), ("mac-candidate.sh", FAKE_MAC)):
            path = self.tree / "Tools" / "ci" / name
            path.write_text(text)
            path.chmod(0o755)
        (self.tree / ".gitignore").write_text(".build/\n")
        (self.tree / "elsewhere.txt").write_text("base\n")
        self.git("init", "-q", "-b", TRUNK)
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "test")
        self.git("add", "-A", ".")
        self.git("commit", "-q", "-m", "主干上原有的")
        # 自己的工作在一个游离的头上（各人的工作树就是这样），比主干多一笔。
        self.git("checkout", "-q", "--detach")
        self.commit("mine.txt", "我的一笔")

    def git(self, *arguments):
        done = subprocess.run(["git", *arguments], cwd=self.tree, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def commit(self, name, message):
        (self.tree / name).write_text(message + "\n")
        self.git("add", name)
        self.git("commit", "-q", "-m", message)

    def push(self, *arguments, tree=None, **environment):
        # 跑用例的人自己环境里给的主干名不算数：这里的主干叫什么由每条用例定。
        tree = tree or self.tree
        env = {key: value for key, value in os.environ.items() if key != "CASTLINK_TRUNK"}
        env.update(environment)
        done = subprocess.run(
            [str(tree / "Tools" / "ci" / "push-when-green.sh"), *arguments], cwd=tree, env=env,
            capture_output=True, text=True)
        # 结果是标准输出的最后一行；参数不对之类的话在标准错误上，接在前面一起看。
        lines = done.stderr.strip().splitlines() + done.stdout.strip().splitlines()
        return done.returncode, lines

    def trunk(self):
        return self.git("rev-parse", TRUNK)

    def head(self):
        return self.git("rev-parse", "HEAD")

    def gate_arguments(self):
        path = self.tree / ".build" / "gate-arguments"
        return path.read_text().strip() if path.exists() else None

    def test_a_green_gate_pushes(self):
        before = self.trunk()
        status, lines = self.push("0-2")
        self.assertEqual(status, 0, lines)
        self.assertEqual(self.trunk(), self.head(), "主干到了我的头上")
        self.assertNotEqual(self.trunk(), before)
        self.assertTrue(lines[-1].startswith("push-when-green｜推了："), lines[-1])
        self.assertIn("（1 笔）", lines[-1])
        self.assertEqual(self.gate_arguments(), "0-2 --changed", "默认跑改到哪测到哪的那一遍")

    def test_a_gate_that_exits_nonzero_does_not_push_even_when_its_line_says_zero_failed(self):
        # 那一次的样子：那一行写着「0 败」，退出码不是 0（登记在册的写法多了一处）。
        before = self.trunk()
        status, lines = self.push(
            "0-2", FAKE_GATE_EXIT="1",
            FAKE_GATE_LINE="gate｜abc 增量编｜核 0-2｜1518 过 / 0 败 / 0 跳过（3 个测试包）｜lint 干净｜登记在册的写法多了：tasks 1 处")
        self.assertEqual(status, 1, lines)
        self.assertEqual(self.trunk(), before, "主干没动")
        self.assertTrue(lines[-1].startswith("push-when-green｜没推：门禁退出码 1"), lines[-1])

    def test_an_interrupted_gate_does_not_push(self):
        before = self.trunk()
        status, lines = self.push("0-2", FAKE_GATE_EXIT="130")
        self.assertEqual(status, 1, lines)
        self.assertEqual(self.trunk(), before)
        self.assertIn("门禁退出码 130", lines[-1])

    def test_when_the_trunk_moved_while_the_gate_ran_it_does_not_push_and_leaves_the_choice_to_you(self):
        before = self.trunk()
        status, lines = self.push("0-2", FAKE_GATE_MOVES_TRUNK="1")
        self.assertEqual(status, 3, lines)
        after = self.trunk()
        self.assertNotEqual(after, before, "前提：假门禁跑的当中主干多了一笔")
        self.assertNotEqual(after, self.head(), "我的没有推上去")
        text = "\n".join(lines)
        self.assertIn("别人推上主干的一笔", text, "说出主干多出来的是哪一笔")
        self.assertIn("elsewhere.txt", text, "和它动了哪些文件")
        self.assertIn("换底之后重跑", text)
        self.assertIn("换底之后不重跑直接推", text)
        self.assertTrue(lines[-1].startswith("push-when-green｜没推：门禁过了（退出码 0），可是跑的这一会儿主干多了 1 笔"))

    def test_full_runs_the_whole_gate(self):
        status, lines = self.push("3-5", "--full")
        self.assertEqual(status, 0, lines)
        self.assertEqual(self.gate_arguments(), "3-5")

    def test_work_that_is_not_on_top_of_the_trunk_is_sent_back_before_the_gate_runs(self):
        other = Path(self.directory.name) / "other"
        self.git("worktree", "add", "-q", "--detach", str(other), TRUNK)
        subprocess.run(
            "echo x > new.txt && git add new.txt && git commit -q -m 主干又多一笔 && "
            f"git push -q . HEAD:{TRUNK}", cwd=other, shell=True, check=True)
        before = self.trunk()
        status, lines = self.push("0-2")
        self.assertEqual(status, 2, lines)
        self.assertEqual(self.trunk(), before)
        self.assertIsNone(self.gate_arguments(), "门禁没有跑")
        self.assertIn("先换底", lines[-1])

    def test_a_dirty_tree_is_sent_back_before_the_gate_runs(self):
        (self.tree / "mine.txt").write_text("还没提交的改动\n")
        status, lines = self.push("0-2")
        self.assertEqual(status, 2, lines)
        self.assertIsNone(self.gate_arguments())
        self.assertIn("工作树不干净", lines[-1])

    def test_nothing_to_push_is_said_so(self):
        self.git("checkout", "-q", "--detach", TRUNK)
        status, lines = self.push("0-2")
        self.assertEqual(status, 2, lines)
        self.assertIn("没有比主干多的提交", lines[-1])

    def test_a_tree_holding_the_trunk_itself_is_named_before_the_gate_runs(self):
        # 主干分支本身被哪棵树检出着，往主干推就会被 git 拒掉：门禁不用白跑一遍，先说是哪棵树。
        holder = Path(self.directory.name) / "someone-elses-tree"
        self.git("worktree", "add", "-q", str(holder), TRUNK)
        before = self.trunk()
        status, lines = self.push("0-2")
        self.assertEqual(status, 2, lines)
        self.assertEqual(self.trunk(), before)
        self.assertIsNone(self.gate_arguments(), "门禁没有跑")
        self.assertTrue(lines[-1].startswith("push-when-green｜没推：主干分支本身被检出在 "), lines[-1])
        self.assertIn(str(holder.resolve()), lines[-1], "说出是哪棵树")
        self.assertIn("git checkout --detach", lines[-1])

        # 那棵树换成游离的头之后就推得上去。
        subprocess.run(["git", "checkout", "-q", "--detach"], cwd=holder, check=True)
        status, lines = self.push("0-2")
        self.assertEqual(status, 0, lines)
        self.assertEqual(self.trunk(), self.head())

    def test_a_push_git_refuses_because_the_trunk_got_checked_out_meanwhile_names_the_tree(self):
        holder = Path(self.directory.name) / "checked-out-while-the-gate-ran"
        before = self.trunk()
        status, lines = self.push("0-2", FAKE_GATE_CHECKS_OUT_TRUNK=str(holder))
        self.assertEqual(status, 4, lines)
        self.assertEqual(self.trunk(), before, "没推上去")
        text = "\n".join(lines)
        self.assertIn("branch is currently checked out", text, "前提：git 是因为这个拒的；它的原话照样打出来")
        self.assertTrue(lines[-1].startswith("push-when-green｜没推：门禁过了，推的那一下被 git 拒了"), lines[-1])
        self.assertIn(str(holder.resolve()), lines[-1], "说出是哪棵树")

    def test_two_trees_holding_other_branches_are_nobodys_business(self):
        other = Path(self.directory.name) / "other"
        self.git("worktree", "add", "-q", "-b", "someones-work", str(other), TRUNK)
        status, lines = self.push("0-2")
        self.assertEqual(status, 0, lines)

    def test_with_mac_asked_a_failed_candidate_stops_the_push(self):
        before = self.trunk()
        status, lines = self.push("0-2", "--mac", "alice", "FooTests|BarTests", FAKE_MAC_EXIT="1")
        self.assertEqual(status, 1, lines)
        self.assertEqual(self.trunk(), before)
        self.assertIn("Mac 候选没过", lines[-1])
        arguments = (self.tree / ".build" / "mac-arguments").read_text().split()
        self.assertEqual(arguments[0], "alice")
        self.assertEqual(arguments[1], self.head(), "过 Mac 的就是要推的那一个提交")
        self.assertEqual(arguments[2], "FooTests|BarTests")

    def test_with_mac_asked_and_both_green_it_pushes(self):
        status, lines = self.push("0-2", "--mac", "alice", "FooTests")
        self.assertEqual(status, 0, lines)
        self.assertEqual(self.trunk(), self.head())
        self.assertIn("Mac 候选过了", lines[-1])

    # 主干在另一个仓库里：名字写成「远端/分支」。

    def upstream(self):
        """另起一个只放提交的仓库当「那边」，它的 main 就是这里主干上原有的那一笔；登记成远端 upstream。"""
        there = Path(self.directory.name) / "upstream.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(there)], check=True)
        self.git("remote", "add", "upstream", str(there))
        self.git("push", "-q", "upstream", f"{TRUNK}:refs/heads/main")
        self.git("fetch", "-q", "upstream")
        return there

    def there(self, repository, *arguments):
        done = subprocess.run(["git", "-C", str(repository), *arguments], capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def someone_else_pushes_there(self, repository):
        clone = Path(self.directory.name) / "someone-elses-clone"
        subprocess.run(["git", "clone", "-q", str(repository), str(clone)], check=True)
        subprocess.run(
            "echo x > theirs.txt && git add theirs.txt && "
            "git -c user.name=other -c user.email=other@example.invalid commit -q -m 那边主干又多一笔 && "
            "git push -q origin HEAD:main", cwd=clone, shell=True, check=True)

    def test_with_the_trunk_in_another_repository_a_green_gate_pushes_there(self):
        there = self.upstream()
        local_before = self.trunk()
        status, lines = self.push("0-2", CASTLINK_TRUNK="upstream/main")
        self.assertEqual(status, 0, lines)
        self.assertEqual(self.there(there, "rev-parse", "main"), self.head(), "那边的主干到了我的头上")
        self.assertEqual(self.git("rev-parse", "upstream/main"), self.head(), "这边记着的那边的主干也跟上了")
        self.assertEqual(self.trunk(), local_before, "这边同名的本地分支没人动")
        self.assertTrue(lines[-1].startswith("push-when-green｜推了："), lines[-1])

    def test_with_the_trunk_in_another_repository_what_others_pushed_there_is_seen_before_the_gate_runs(self):
        # 别人往那边推了一笔，这边还没取：不先取一遍的话，会拿着旧的主干头跑完门禁才被那边拒。
        there = self.upstream()
        self.someone_else_pushes_there(there)
        before = self.there(there, "rev-parse", "main")
        status, lines = self.push("0-2", CASTLINK_TRUNK="upstream/main")
        self.assertEqual(status, 2, lines)
        self.assertIsNone(self.gate_arguments(), "门禁没有跑")
        self.assertIn("先换底：git rebase upstream/main", lines[-1])
        self.assertEqual(self.there(there, "rev-parse", "main"), before)

    def test_with_the_trunk_in_another_repository_one_that_moved_while_the_gate_ran_is_not_pushed_to(self):
        there = self.upstream()
        status, lines = self.push("0-2", CASTLINK_TRUNK="upstream/main", FAKE_GATE_MOVES_REMOTE=str(there))
        self.assertEqual(status, 3, lines)
        self.assertNotEqual(self.there(there, "rev-parse", "main"), self.head(), "我的没有推上去")
        text = "\n".join(lines)
        self.assertIn("别人推到那边主干的一笔", text, "说出那边多出来的是哪一笔")
        self.assertIn("git rebase upstream/main && git push upstream HEAD:main", text, "不重跑直接推的话往哪儿推")
        self.assertTrue(lines[-1].startswith("push-when-green｜没推：门禁过了（退出码 0），可是跑的这一会儿主干多了 1 笔"))

    def test_with_the_trunk_in_another_repository_a_push_it_refuses_is_reported_in_its_own_words(self):
        there = self.upstream()
        hook = there / "hooks" / "pre-receive"
        hook.write_text("#!/bin/sh\necho '这一笔不收：说明没过检查' >&2\nexit 1\n")
        hook.chmod(0o755)
        before = self.there(there, "rev-parse", "main")
        status, lines = self.push("0-2", CASTLINK_TRUNK="upstream/main")
        self.assertEqual(status, 4, lines)
        self.assertEqual(self.there(there, "rev-parse", "main"), before, "没推上去")
        self.assertIn("这一笔不收：说明没过检查", "\n".join(lines), "那边的原话照样打出来")
        self.assertTrue(lines[-1].startswith("push-when-green｜没推：门禁过了，往远端 upstream 推的那一下它没收"), lines[-1])

    def test_with_the_trunk_in_another_repository_that_cannot_be_reached_nothing_runs(self):
        there = self.upstream()
        shutil.rmtree(there)
        status, lines = self.push("0-2", CASTLINK_TRUNK="upstream/main")
        self.assertEqual(status, 2, lines)
        self.assertIsNone(self.gate_arguments(), "门禁没有跑")
        self.assertTrue(lines[-1].startswith("push-when-green｜没推：从远端 upstream 取不到 main"), lines[-1])

    def test_a_slash_in_the_name_of_a_local_trunk_does_not_make_it_a_remote_one(self):
        # 名字的第一段不是登记着的远端：照旧是本地分支，哪怕另外登记着别的远端。
        there = self.upstream()
        status, lines = self.push("0-2")
        self.assertEqual(status, 0, lines)
        self.assertEqual(self.trunk(), self.head(), "推的是本地的主干")
        self.assertNotEqual(self.there(there, "rev-parse", "main"), self.head(), "那边没人动")

    def test_in_a_plain_clone_with_no_variable_the_trunk_is_the_main_branch_of_origin(self):
        # 克隆下来的那一份、什么变量都不给：主干是 origin 的 main——先从那边取，过了门禁往那边推。
        origin = Path(self.directory.name) / "origin.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(origin)], check=True)
        self.git("push", "-q", str(origin), f"{TRUNK}:refs/heads/main")
        clone = Path(self.directory.name) / "clone"
        subprocess.run(["git", "clone", "-q", str(origin), str(clone)], check=True)
        (clone / ".build").mkdir()
        subprocess.run(
            "echo x > in-the-clone.txt && git add in-the-clone.txt && "
            "git -c user.name=test -c user.email=test@example.invalid commit -q -m 克隆里的一笔",
            cwd=clone, shell=True, check=True)
        head = self.there(clone, "rev-parse", "HEAD")
        self.assertNotEqual(self.there(origin, "rev-parse", "main"), head, "前提：那边还没有这一笔")
        status, lines = self.push("0-2", tree=clone)
        self.assertEqual(status, 0, lines)
        self.assertEqual(self.there(origin, "rev-parse", "main"), head, "origin 的主干到了克隆里的头上")
        self.assertEqual((clone / ".build" / "gate-arguments").read_text().strip(), "0-2 --changed", "门禁跑过")
        self.assertTrue(lines[-1].startswith("push-when-green｜推了："), lines[-1])

    def test_without_cores_it_shows_how_to_use_it(self):
        status, lines = self.push()
        self.assertEqual(status, 2)
        self.assertTrue(any("push-when-green.sh <核" in line for line in lines), lines)


if __name__ == "__main__":
    unittest.main()
