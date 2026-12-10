"""Tools/ci/gate.sh 的本地额外检查挂点（CASTLINK_LOCAL_CHECK）。

拿一个最小临时 git 仓库与假 swift 运行真的 gate.sh：
- 未设或为空时直接跳过，不改输出也不报错；
- 指向可执行文件时传入 `--base <基准>`；退出码 0 时不阻断门禁（有输出会打印出来）；
- 退出码非 0 或路径不可执行时，门禁返回 1 并在摘要行注明。

跑法：
    python3 -m unittest discover -s Tools/ci/tests
"""

import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[1]
GATE = CI / "gate.sh"
# 脚本里默认的主干名。台子里没有叫 origin 的远端，这个名字在这里就是一条本地分支。
DEFAULT_TRUNK = "origin/main"


class GateHarness(unittest.TestCase):
    """最小的临时 git 仓库加假的 swift，跑真的 gate.sh。自己不带用例；别的用例文件也拿它当台子。"""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.tree = root / "repo"
        self.fake_bin = root / "bin"
        self.fake_bin.mkdir()
        self.tree.mkdir()

        # 假 swift：覆盖 swift build 与 swift format lint。
        fake_swift = self.fake_bin / "swift"
        fake_swift.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        fake_swift.chmod(0o755)

        # 搭建最小工作树，放入真实的 gate.sh 与其余轻量桩脚本。
        for sub in (
            "Tools/ci/tests",
            "Tools/ci/script-tests",
            "Tools/xcode/tests",
            "Sources",
            "Tests",
        ):
            (self.tree / sub).mkdir(parents=True, exist_ok=True)

        shutil.copy(GATE, self.tree / "Tools/ci/gate.sh")
        (self.tree / "Tools/ci/gate.sh").chmod(0o755)
        (self.tree / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")
        (self.tree / ".swift-format").write_text("{}\n", encoding="utf-8")

        stubs = {
            "Tools/ci/test-with-timeout.sh": "#!/usr/bin/env bash\nexit 0\n",
            "Tools/ci/affected.py": (
                "import sys\n"
                "if '--format' in sys.argv:\n"
                "    sys.exit(0)\n"
                "print('受影响的测试包 0 / 1 个')\n"
            ),
            "Tools/ci/audit-locks.py": "print('共 0 处')\n",
            "Tools/ci/registered.py": "import sys\nsys.exit(0)\n",
            "Tools/ci/tree_checks.py": "import sys\nsys.exit(0)\n",
            "Tools/ci/ui-names.py": "import sys\nsys.exit(0)\n",
            "Tools/ci/check-third-party-notices.py": "import sys\nsys.exit(0)\n",
            "Tools/ci/check-debug-arguments.py": "import sys\nsys.exit(0)\n",
            "Tools/ci/tests/test_stub.py": (
                "import unittest\nclass Stub(unittest.TestCase):\n    def test_ok(self): pass\n"
            ),
        }
        for rel, body in stubs.items():
            p = self.tree / rel
            p.write_text(body, encoding="utf-8")
            if rel.endswith(".sh"):
                p.chmod(0o755)

        self._git("init", "-q", "-b", DEFAULT_TRUNK)
        self._git("config", "user.email", "test@example.invalid")
        self._git("config", "user.name", "test")
        self._git("add", "-A")
        self._git("commit", "-q", "-m", "init")
        self._git("checkout", "-q", "--detach")

    def _git(self, *args: str) -> str:
        done = subprocess.run(
            ["git", *args], cwd=self.tree, capture_output=True, text=True, check=False
        )
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def _make_hook(self, name: str, body: str, *, executable: bool = True) -> Path:
        p = Path(self.tmp.name) / name
        p.write_text(body, encoding="utf-8")
        if executable:
            p.chmod(p.stat().st_mode | stat.S_IXUSR)
        else:
            p.chmod(0o644)
        return p

    def _run_gate(self, *args: str, hook: str | None = None, extra_env: dict | None = None, changed: bool = True):
        env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("CASTLINK_LOCAL_CHECK", "CASTLINK_TRUNK")
        }
        env["PATH"] = str(self.fake_bin) + os.pathsep + env.get("PATH", "")
        if hook is not None:
            env["CASTLINK_LOCAL_CHECK"] = hook
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [str(self.tree / "Tools/ci/gate.sh"), "0", *(["--changed"] if changed else []), *args],
            cwd=self.tree,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )


class GateLocalCheckHookTests(GateHarness):
    def test_unset_or_empty_skips_local_check(self):
        for hook in (None, ""):
            with self.subTest(hook=hook):
                res = self._run_gate(hook=hook)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertFalse((self.tree / ".build/gate/local-check.log").exists())
                self.assertNotIn("本地检查", res.stdout)

    def test_silent_passing_hook_receives_base_and_keeps_summary_clean(self):
        record = Path(self.tmp.name) / "args.txt"
        hook = self._make_hook(
            "ok.sh",
            f"#!/usr/bin/env bash\necho \"$*\" > \"{record}\"\nexit 0\n",
        )
        res = self._run_gate(hook=str(hook))
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(record.read_text(encoding="utf-8").strip(), f"--base {DEFAULT_TRUNK}")
        self.assertNotIn("本地检查", res.stdout)

    def test_custom_base_and_trunk_env_are_forwarded(self):
        record = Path(self.tmp.name) / "args_custom.txt"
        hook = self._make_hook(
            "record.sh",
            f"#!/usr/bin/env bash\necho \"$*\" > \"{record}\"\nexit 0\n",
        )
        res1 = self._run_gate("--base", "HEAD", hook=str(hook))
        self.assertEqual(res1.returncode, 0, res1.stdout + res1.stderr)
        self.assertEqual(record.read_text(encoding="utf-8").strip(), "--base HEAD")

        res2 = self._run_gate(hook=str(hook), extra_env={"CASTLINK_TRUNK": "custom-main"})
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        self.assertEqual(record.read_text(encoding="utf-8").strip(), "--base custom-main")

    def test_warning_output_with_zero_exit_is_printed_without_failing_gate(self):
        hook = self._make_hook(
            "warn.sh",
            "#!/usr/bin/env bash\necho 'notice: sample warning line'\nexit 0\n",
        )
        res = self._run_gate(hook=str(hook))
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("notice: sample warning line", res.stdout)
        self.assertNotIn("本地检查未通过", res.stdout)

    def test_nonzero_exit_prints_output_and_fails_gate(self):
        hook = self._make_hook(
            "fail.sh",
            "#!/usr/bin/env bash\necho 'violation: sample line'\nexit 1\n",
        )
        res = self._run_gate(hook=str(hook))
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("violation: sample line", res.stdout)
        self.assertIn("本地检查未通过", res.stdout)

    def test_missing_or_non_executable_hook_fails_gate(self):
        non_exec = self._make_hook("nonexec.sh", "#!/usr/bin/env bash\nexit 0\n", executable=False)
        for bad_path in (str(non_exec), str(Path(self.tmp.name) / "does-not-exist.sh")):
            with self.subTest(bad_path=bad_path):
                res = self._run_gate(hook=bad_path)
                self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
                self.assertIn("本地检查不可执行", res.stdout)
                self.assertIn("本地检查未执行", res.stdout)


if __name__ == "__main__":
    unittest.main()
