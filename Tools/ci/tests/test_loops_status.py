"""Tools/ci/loops-status.sh：登记在册的常驻循环，各自最后一圈的时刻，超期的标出。

拿一个临时的登记目录走：几只「循环」的心跳文件用 os.utime 摆成刚写过的、早就停了的、根本没有的。

    python3 -m unittest discover -s Tools/ci/tests
"""

import os
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "loops-status.sh"


class LoopsStatusTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.registry = self.root / "loops.d"
        self.registry.mkdir()

    def heartbeat(self, name, seconds_ago):
        path = self.root / f"{name}.heartbeat"
        path.write_text("一圈\n", encoding="utf-8")
        then = time.time() - seconds_ago
        os.utime(path, (then, then))
        return path

    def register(self, name, **items):
        text = "# 用例里的一只\n" + "".join(f"{key}={value}\n" for key, value in items.items())
        (self.registry / f"{name}.loop").write_text(text, encoding="utf-8")

    def run_script(self, *arguments, environment=None, script=SCRIPT):
        env = dict(os.environ)
        env.pop("CASTLINK_LOOPS", None)
        # 机器上别处的 git 配置不算数：只认脚本所在的那个仓库自己的（临时目录外面要是套着一个仓库，也不往上找）。
        env.update({
            "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CEILING_DIRECTORIES": str(self.root.resolve()),
        })
        env.update(environment or {})
        done = subprocess.run(
            ["bash", str(script), *arguments], capture_output=True, text=True, env=env, check=False)
        return done.returncode, done.stdout.splitlines(), done.stderr

    def line_of(self, lines, name):
        found = [line for line in lines if line.startswith(name + "｜")]
        self.assertEqual(len(found), 1, lines)
        return found[0]

    def test_loops_within_their_limit_are_listed_as_turning(self):
        self.register(
            "gate-watch", owner="alice", what="盯主干（每笔都跑 #全量）", stale_after=2100,
            heartbeat=self.heartbeat("gate-watch", 40), where="tmux gate-watch")
        self.register(
            "soak", owner="alice", what="长压", stale_after=2100, heartbeat=self.heartbeat("soak", 1500))
        code, lines, _ = self.run_script(str(self.registry))
        self.assertEqual(code, 0, lines)
        watch = self.line_of(lines, "gate-watch")
        self.assertIn("｜alice｜在转：心跳 ", watch)
        self.assertIn("秒前），期限 35 分钟｜盯主干（每笔都跑 #全量）｜tmux gate-watch", watch, "值里的 # 不当注释")
        self.assertIn("（25 分钟前），期限 35 分钟｜长压", self.line_of(lines, "soak"))
        self.assertTrue(lines[-1].startswith("loops｜登记 2 只｜在转 2｜超期 0｜没有心跳文件 0｜登记写坏 0｜有意停着 0｜"), lines[-1])

    def test_a_loop_past_its_limit_is_flagged_and_the_exit_code_says_so(self):
        self.register(
            "apple-tests", owner="bob", what="Mac 上整跑苹果那两个包", stale_after=5400,
            heartbeat=self.heartbeat("apple-tests", 15 * 3600 + 1800))
        self.register("fresh", owner="alice", what="盯主干", stale_after=2100, heartbeat=self.heartbeat("fresh", 5))
        code, lines, _ = self.run_script(str(self.registry))
        self.assertEqual(code, 1, lines)
        stale = self.line_of(lines, "apple-tests")
        self.assertIn("｜bob｜超期：心跳停在 ", stale)
        self.assertIn("（15 小时 30 分钟前），期限 90 分钟｜Mac 上整跑苹果那两个包", stale)
        self.assertIn("｜在转：", self.line_of(lines, "fresh"))
        self.assertIn("｜在转 1｜超期 1｜", lines[-1])

    def test_a_missing_heartbeat_file_and_a_broken_entry_both_count(self):
        self.register(
            "never-ran", owner="ops", what="清临时目录", stale_after=90000,
            heartbeat=self.root / "no-such-file")
        self.register("no-limit", owner="carol", what="忘了写期限", heartbeat=self.heartbeat("no-limit", 1))
        self.register(
            "bad-limit", owner="carol", what="期限不是数", stale_after="35 分钟",
            heartbeat=self.heartbeat("bad-limit", 1))
        code, lines, _ = self.run_script(str(self.registry))
        self.assertEqual(code, 1, lines)
        self.assertIn("｜ops｜没有心跳文件：", self.line_of(lines, "never-ran"))
        self.assertIn("登记写坏了", self.line_of(lines, "no-limit"))
        self.assertIn("登记写坏了", self.line_of(lines, "bad-limit"))
        self.assertIn("｜在转 0｜超期 0｜没有心跳文件 1｜登记写坏 2｜有意停着 0｜", lines[-1])

    def test_a_loop_declared_off_is_listed_with_how_long_but_does_not_fail(self):
        self.register(
            "apple-tests", owner="bob", what="Mac 上整跑苹果那两个包", stale_after=5400,
            heartbeat=self.heartbeat("apple-tests", 9 * 3600), off="借它的窗格跑候选，跑完放回")
        entry = self.registry / "apple-tests.loop"
        then = time.time() - 3 * 3600 - 600
        os.utime(entry, (then, then))
        code, lines, _ = self.run_script(str(self.registry))
        self.assertEqual(code, 0, lines)
        self.assertIn("｜bob｜有意停着 3 小时 10 分钟：借它的窗格跑候选，跑完放回｜", self.line_of(lines, "apple-tests"))
        self.assertIn("｜在转 0｜超期 0｜没有心跳文件 0｜登记写坏 0｜有意停着 1｜", lines[-1])

    def test_no_registry_or_nothing_registered_is_its_own_exit_code(self):
        code, lines, errors = self.run_script(str(self.root / "nowhere"))
        self.assertEqual((code, lines), (2, []))
        self.assertIn("登记目录不在", errors)
        code, lines, errors = self.run_script(str(self.registry))
        self.assertEqual((code, lines), (2, []))
        self.assertIn("一只都没登记", errors)

    def test_the_registry_comes_from_the_environment_when_not_given(self):
        self.register("fresh", owner="alice", what="盯主干", stale_after=60, heartbeat=self.heartbeat("fresh", 5))
        code, lines, _ = self.run_script(environment={"CASTLINK_LOOPS": str(self.registry)})
        self.assertEqual(code, 0, lines)
        self.assertIn("｜在转：", self.line_of(lines, "fresh"))

    def copy_of_the_script(self, name, *, in_a_repository):
        """脚本的一份副本，放在一个临时目录里：那里是不是一个仓库、仓库里配没配登记目录，由用例定。"""
        home = self.root / name
        home.mkdir()
        if in_a_repository:
            subprocess.run(["git", "init", "-q", str(home)], check=True)
        copy = home / "loops-status.sh"
        shutil.copy(SCRIPT, copy)
        return home, copy

    def test_with_neither_given_the_registry_comes_from_the_repository_s_own_git_configuration(self):
        self.register("fresh", owner="alice", what="盯主干", stale_after=60, heartbeat=self.heartbeat("fresh", 5))
        home, copy = self.copy_of_the_script("configured", in_a_repository=True)
        subprocess.run(["git", "-C", str(home), "config", "castlink.loopsDir", str(self.registry)], check=True)
        code, lines, _ = self.run_script(script=copy)
        self.assertEqual(code, 0, lines)
        self.assertIn("｜在转：", self.line_of(lines, "fresh"))
        # 环境变量给了就用环境变量的，不看配置。
        code, lines, errors = self.run_script(script=copy, environment={"CASTLINK_LOOPS": str(self.root / "nowhere")})
        self.assertEqual((code, lines), (2, []))
        self.assertIn("登记目录不在", errors)

    def test_with_nothing_given_anywhere_it_says_how_to_give_one_and_does_not_guess(self):
        for name, in_a_repository in (("bare", False), ("unconfigured", True)):
            _, copy = self.copy_of_the_script(name, in_a_repository=in_a_repository)
            code, lines, errors = self.run_script(script=copy)
            self.assertEqual((code, lines), (2, []), name)
            self.assertIn("没给登记目录", errors, name)
            self.assertIn("CASTLINK_LOOPS", errors, name)
            self.assertIn("castlink.loopsDir", errors, name)

    def test_it_only_reads(self):
        beat = self.heartbeat("fresh", 500)
        self.register("fresh", owner="alice", what="盯主干", stale_after=60, heartbeat=beat)

        def snapshot():
            return sorted(
                (str(path.relative_to(self.root)), path.stat().st_mtime_ns, path.read_bytes() if path.is_file() else b"")
                for path in self.root.rglob("*"))

        before = snapshot()
        self.run_script(str(self.registry))
        self.assertEqual(snapshot(), before)


if __name__ == "__main__":
    unittest.main()
