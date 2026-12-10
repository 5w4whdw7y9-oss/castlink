"""Mac 的 ssh 地址这类「本机才有的设置」从哪来：环境变量 → 仓库本地的 git 配置 → 都没有就说清怎么设、不动手。

仓库里不写任何一台机器的地址。这里把几只脚本拷进一个临时仓库（配置由用例自己记），前面顶一个假的 ssh：
它只记下这一次要连的是谁，然后失败——脚本往下怎么走不归这里管，只看它**连的是哪一台**、或者**根本没去连**。
跑法：python3 -B -m unittest discover -s Tools/ci/tests -p test_mac_host_setting.py
"""

import os
import shutil
import stat
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
CI = os.path.normpath(os.path.join(HERE, ".."))
XCODE = os.path.normpath(os.path.join(HERE, "..", "..", "xcode"))

# 一次调用记一行：选项（`-o 值`、别的 `-x`）后面头一个词就是要连的那一台。
FAKE_SSH = """#!/bin/sh
while [ $# -gt 0 ]; do
    case "$1" in
        -o) shift 2 ;;
        -*) shift ;;
        *)
            printf '%s\\n' "$1" >> "$FAKE_DIR/ssh-hosts"
            break
            ;;
    esac
done
exit 1
"""


def git(cwd, *arguments):
    subprocess.run(
        ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", *arguments], cwd=cwd, check=True,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


class WhereTheMacIs(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.root = self.scratch.name
        self.repo = os.path.join(self.root, "repo")
        self.ci = os.path.join(self.repo, "Tools", "ci")
        self.xcode = os.path.join(self.repo, "Tools", "xcode")
        os.makedirs(self.ci)
        os.makedirs(self.xcode)
        for name in ("mac-run.sh", "mac-ready.sh", "mac-candidate.sh", "mac-follow.sh", "mac-heavy.sh"):
            shutil.copy(os.path.join(CI, name), self.ci)
        shutil.copy(os.path.join(XCODE, "remote-install.sh"), self.xcode)
        git(self.repo, "init", "-q")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "脚本")
        self.bin = os.path.join(self.root, "bin")
        os.makedirs(self.bin)
        path = os.path.join(self.bin, "ssh")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(FAKE_SSH)
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        # 外面的环境里有什么都不带进来：这些名字正是要试的。全局的 git 配置也不看（HOME 指到空目录）。
        dropped = ("MAC_", "CASTLINK_MAC", "PHONE_REMOTE", "CASTLINK_TRUNK")
        self.environment = {key: value for key, value in os.environ.items() if not key.startswith(dropped)}
        self.environment.update(
            PATH=self.bin + os.pathsep + os.environ["PATH"], FAKE_DIR=self.root, HOME=self.root,
            GIT_CONFIG_NOSYSTEM="1")

    def tearDown(self):
        self.scratch.cleanup()

    def remember(self, key, value):
        git(self.repo, "config", key, value)

    def run_script(self, script, *arguments, **extra):
        return subprocess.run(
            ["/bin/bash", script, *arguments], env=dict(self.environment, **extra), cwd=self.root,
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)

    def hosts(self):
        """每一次 ssh 连的是谁，按先后。一次都没连是空的。"""
        try:
            with open(os.path.join(self.root, "ssh-hosts"), encoding="utf-8") as handle:
                return handle.read().splitlines()
        except FileNotFoundError:
            return []

    def test_with_nothing_set_each_script_says_how_to_set_it_and_contacts_nobody(self):
        cases = (
            ("mac-run.sh", ("erin", "echo 重活")),
            ("mac-ready.sh", ()),
            ("mac-candidate.sh", ("erin", "HEAD")),
            ("mac-follow.sh", ()),
        )
        for name, arguments in cases:
            with self.subTest(script=name):
                done = self.run_script(
                    os.path.join(self.ci, name), *arguments, MAC_FOLLOW_OUT=os.path.join(self.root, "out"),
                    MAC_FOLLOW_ONCE="1")
                self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
                self.assertIn("castlink.macHost", done.stderr)
                self.assertIn("CASTLINK_MAC_HOST", done.stderr)
                self.assertEqual(self.hosts(), [], "不知道地址就不该去连任何一台")

    def test_the_repository_setting_is_used_when_the_environment_says_nothing(self):
        self.remember("castlink.macHost", "builder@mac.example")
        done = self.run_script(os.path.join(self.ci, "mac-ready.sh"))
        self.assertEqual(done.returncode, 255, done.stdout + done.stderr)
        self.assertIn("builder@mac.example", done.stdout)
        self.run_script(os.path.join(self.ci, "mac-run.sh"), "erin", "echo 重活")
        self.assertEqual(set(self.hosts()), {"builder@mac.example"})

    def test_the_environment_wins_over_the_repository_setting(self):
        self.remember("castlink.macHost", "builder@mac.example")
        self.run_script(os.path.join(self.ci, "mac-ready.sh"), CASTLINK_MAC_HOST="other@mac.example")
        self.assertEqual(self.hosts(), ["other@mac.example"])
        # 老名字照认，而且排在新名字前面：已经带着它跑的命令不用改。
        self.run_script(
            os.path.join(self.ci, "mac-ready.sh"), CASTLINK_MAC_HOST="other@mac.example", MAC_HOST="old@mac.example")
        self.assertEqual(self.hosts()[-1], "old@mac.example")

    def test_the_following_loop_needs_to_be_told_where_to_write(self):
        self.remember("castlink.macHost", "builder@mac.example")
        done = self.run_script(os.path.join(self.ci, "mac-follow.sh"), MAC_FOLLOW_ONCE="1")
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn("castlink.macFollowOut", done.stderr)
        self.assertEqual(self.hosts(), [])
        self.assertEqual(
            [name for name in os.listdir(self.repo) if name not in (".git", "Tools")], [],
            "不知道写到哪就什么都不建")

    def test_the_following_loop_follows_the_repository_it_lives_in_and_the_trunk_by_its_shared_name(self):
        self.remember("castlink.macHost", "builder@mac.example")
        out = os.path.join(self.root, "out")
        self.remember("castlink.macFollowOut", out)
        git(self.repo, "branch", "main-line")
        tip = subprocess.run(
            ["git", "rev-parse", "--short", "main-line"], cwd=self.repo, capture_output=True, text=True,
            check=True).stdout.strip()
        # 只转一圈。这一圈走不远（假的 ssh 连不上），够看它要跟的是谁、去问的是哪一台就行。
        done = self.run_script(os.path.join(self.ci, "mac-follow.sh"), CASTLINK_TRUNK="main-line", MAC_FOLLOW_ONCE="1")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        with open(os.path.join(out, "follow.log"), encoding="utf-8") as handle:
            self.assertIn("开始跟主干 main-line", handle.read(), "结果写到记在仓库里的那个目录，跟的是共用名字指的那条分支")
        with open(os.path.join(out, "heartbeat"), encoding="utf-8") as handle:
            self.assertIn("要跟 " + tip, handle.read(), "跟的是脚本所在的这一份仓库里那条分支的尖")
        self.assertEqual(self.hosts(), ["builder@mac.example"])

    def test_the_following_loop_fetches_a_trunk_that_lives_in_another_repository(self):
        # 主干在另一个仓库里（这边登记成远端 `elsewhere`）：那边进了新的一笔，这边本地记着的还是旧的。
        upstream = os.path.join(self.root, "upstream")
        git(self.root, "clone", "-q", "--bare", self.repo, upstream)
        git(self.repo, "remote", "add", "elsewhere", upstream)
        git(self.repo, "fetch", "-q", "elsewhere")
        work = os.path.join(self.root, "work")
        git(self.root, "clone", "-q", upstream, work)
        with open(os.path.join(work, "later.txt"), "w", encoding="utf-8") as handle:
            handle.write("后来的一笔\n")
        git(work, "add", "-A")
        git(work, "commit", "-q", "-m", "后来的一笔")
        branch = subprocess.run(
            ["git", "rev-parse", "--abbrev-ref", "HEAD"], cwd=work, capture_output=True, text=True, check=True
        ).stdout.strip()
        git(work, "push", "-q", "origin", "HEAD")
        newest = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"], cwd=work, capture_output=True, text=True, check=True
        ).stdout.strip()
        self.remember("castlink.macHost", "builder@mac.example")
        out = os.path.join(self.root, "out")
        self.remember("castlink.macFollowOut", out)
        done = self.run_script(
            os.path.join(self.ci, "mac-follow.sh"), CASTLINK_TRUNK="elsewhere/" + branch, MAC_FOLLOW_ONCE="1")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        with open(os.path.join(out, "heartbeat"), encoding="utf-8") as handle:
            self.assertIn("要跟 " + newest, handle.read(), "看主干之前先从那个仓库取：要跟的是那边后来的一笔")

    def test_installing_from_afar_reads_the_same_settings(self):
        script = os.path.join(self.xcode, "remote-install.sh")
        done = self.run_script(script, "current", "abcdef1", "--dry-run", CASTLINK_USER_SAID="装")
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn("castlink.phoneRemoteDir", done.stdout)
        self.remember("castlink.phoneRemoteDir", os.path.join(self.root, "channel"))
        done = self.run_script(script, "current", "abcdef1", "--dry-run", CASTLINK_USER_SAID="装")
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn("castlink.macHost", done.stdout)
        self.assertEqual(self.hosts(), [], "两样没凑齐之前不连 Mac、不碰手机")
        self.assertFalse(os.path.exists(os.path.join(self.root, "channel")), "也不替人建通道目录")


if __name__ == "__main__":
    unittest.main()
