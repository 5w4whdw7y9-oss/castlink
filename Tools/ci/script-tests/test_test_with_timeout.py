"""Tools/ci/test-with-timeout.sh 收场的几样：取得到栈、被终止时不留下测试进程、日志一遍一个文件、上一遍留下的
进程不动。

拿一棵假的工作树走：`.build` 下放几行 C 编出来的假测试进程，`swift` 换成只会答产物目录的假货。假测试进程一起来先
说一句自己接手时 SIGQUIT 是什么处置（`quit at start: default|ignored`），然后看名字办事：

- Pass…：打一段「全过」就退出；
- Hang…：一直挂着；收到 SIGQUIT 打一行「fake stack」和一句 `Backtrace took`，**接着挂着**（真的 Swift 运行时
  就是这样：打完栈不退出）；收到 SIGUSR1 再写一行；
- Dies…：一直挂着；收到 SIGQUIT 打一行「fake stack」就照那个信号退出；
- Deaf…：一直挂着，不理 SIGQUIT。

要等脚本自己的几个半秒一拍的轮询，一共几秒——全量门禁跑，`--changed` 只在动了这两个脚本时跑（gate.sh）。

    python3 -m unittest discover -s Tools/ci/script-tests
"""

import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "test-with-timeout.sh"

RUNNER = r"""
#include <signal.h>
#include <string.h>
#include <unistd.h>

static const char *name;
static int dies;
static void say(const char *text) { if (write(1, text, strlen(text)) < 0) { } }
static void stack(int sig) {
    say("fake stack of "); say(name); say("\n");
    if (dies) {
        signal(sig, SIG_DFL);
        raise(sig);
        return;
    }
    say("Backtrace took 0.00s\n");
}
static void hello(int sig) { (void)sig; say("hello from "); say(name); say("\n"); }

int main(int argc, char **argv) {
    (void)argc;
    name = strrchr(argv[0], '/');
    name = name ? name + 1 : argv[0];
    int deaf = strncmp(name, "Deaf", 4) == 0;
    dies = strncmp(name, "Dies", 4) == 0;
    void (*before)(int) = signal(SIGQUIT, deaf ? SIG_IGN : stack);
    say(before == SIG_IGN ? "quit at start: ignored\n" : "quit at start: default\n");
    if (strncmp(name, "Pass", 4) == 0) {
        say("Test Suite 'All tests' passed at some time.\n");
        say("\t Executed 3 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n");
        return 0;
    }
    signal(SIGUSR1, hello);
    say("Test Case 'Hang.testStuck' started at some time\n");
    for (;;) pause();
}
"""


def compiler():
    return shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")


def ignore_quit():
    signal.signal(signal.SIGQUIT, signal.SIG_IGN)


@unittest.skipUnless(os.path.isdir("/proc/self") and compiler(), "要 /proc 和一个 C 编译器")
class TestWithTimeoutTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shared = Path(tempfile.mkdtemp(prefix="castlink-runner-"))
        (cls.shared / "runner.c").write_text(RUNNER)
        subprocess.run(
            [compiler(), "-o", str(cls.shared / "runner"), str(cls.shared / "runner.c")],
            check=True,
            capture_output=True,
        )

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.shared, ignore_errors=True)

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="castlink-twt-")).resolve()
        self.addCleanup(self.clean_up)
        self.tree = self.root / "tree"
        self.products = self.tree / ".build" / "out" / "Products"
        self.products.mkdir(parents=True)
        for name in ("Hang", "Pass", "Dies", "Deaf"):
            shutil.copy(self.shared / "runner", self.products / f"{name}-test-runner")
        tools = self.root / "bin"
        tools.mkdir()
        (tools / "swift").write_text(
            f"#!/bin/sh\ncase \"$*\" in *--show-bin-path*) echo '{self.products}' ;; esac\n"
        )
        (tools / "swift").chmod(0o755)
        self.environment = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}")
        self.log = self.root / "logs" / "test.log"
        self.log.parent.mkdir()

    def clean_up(self):
        for pid in self.runners_alive():
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        shutil.rmtree(self.root, ignore_errors=True)

    def runners_alive(self):
        """假工作树 `.build` 下还活着的进程。"""
        alive = []
        for entry in os.listdir("/proc"):
            if not entry.isdigit():
                continue
            try:
                target = os.readlink(f"/proc/{entry}/exe")
            except OSError:
                continue
            if target.startswith(str(self.tree / ".build") + "/"):
                alive.append(int(entry))
        return sorted(alive)

    def start(self, seconds, bundles, **more):
        return subprocess.Popen(
            ["bash", str(SCRIPT), str(seconds), str(self.log), "--bundles", bundles],
            cwd=self.tree,
            env=self.environment,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            **more,
        )

    def left_behind(self, output):
        """一个不归哪一遍管的假测试进程（上一遍留下的）。"""
        left = subprocess.Popen(
            [str(self.products / "Hang-test-runner")],
            stdin=subprocess.DEVNULL,
            stdout=output,
            stderr=subprocess.STDOUT,
        )
        self.addCleanup(left.wait)
        self.addCleanup(left.kill)
        return left

    def read(self, path):
        try:
            return Path(path).read_text(errors="replace")
        except FileNotFoundError:
            return ""

    def wait_until(self, condition, what):
        deadline = time.monotonic() + 120
        while not condition():
            if time.monotonic() > deadline:
                self.fail(f"等了两分钟也没等到：{what}")
            time.sleep(0.02)

    def kept(self, kind):
        return sorted(self.log.parent.glob(f"test.log.{kind}-*"))

    def terminate_once_stuck(self, bundles):
        run = self.start(600, bundles)
        self.wait_until(lambda: "Hang.testStuck" in self.read(self.log), "假测试进程起来")
        self.assertEqual(len(self.runners_alive()), 1)
        run.send_signal(signal.SIGTERM)
        run.communicate(timeout=120)
        return run

    # 取栈

    def test_the_test_process_starts_with_sigquit_at_its_default_even_under_a_caller_that_ignores_it(self):
        # 门禁是把这个脚本放到后台跑的，脚本自己接手时 SIGQUIT 就已经是「忽略」；脚本再往下起测试进程时得把它恢复。
        run = self.start(600, "Pass", preexec_fn=ignore_quit)
        run.communicate(timeout=120)

        self.assertEqual(run.returncode, 0)
        self.assertIn("quit at start: default", self.read(self.log))
        self.assertNotIn("quit at start: ignored", self.read(self.log))

    def test_with_an_env_that_cannot_reset_signals_python_does_it(self):
        # 老一点的 env 不认 --default-signal：换 python3 把 SIGQUIT 恢复成默认再起。
        tools = self.root / "bin"
        (tools / "env").write_text(
            '#!/bin/sh\ncase "$1" in --default-signal*) echo "env: unrecognized option" >&2; exit 125 ;; esac\n'
            'exec /usr/bin/env "$@"\n'
        )
        (tools / "env").chmod(0o755)
        run = self.start(600, "Pass", preexec_fn=ignore_quit)
        run.communicate(timeout=120)

        self.assertEqual(run.returncode, 0)
        self.assertIn("quit at start: default", self.read(self.log))
        self.assertIn("Executed 3 tests", self.read(self.log))

    def test_being_terminated_ends_what_it_started_after_taking_the_stacks(self):
        run = self.terminate_once_stuck("Hang,Pass")

        self.assertEqual(run.returncode, 143)
        self.assertEqual(self.runners_alive(), [], "被终止以后不该留下测试进程")
        text = self.read(self.log)
        self.assertIn("quit at start: default", text)
        self.assertIn("收到 SIGTERM", text)
        self.assertIn("fake stack of Hang-test-runner", text)
        self.assertIn("栈打完了（1 个进程）", text, "打完栈进程不会自己退出：等的是 Backtrace took 那一句")
        self.assertNotIn("Executed 3 tests", text, "收场的时候不该接着起下一个包")
        copies = self.kept("interrupted")
        self.assertEqual(len(copies), 1)
        self.assertIn("fake stack of Hang-test-runner", self.read(copies[0]))

    def test_a_test_process_that_exits_on_the_stack_signal_is_not_followed_by_the_next_bundle(self):
        run = self.terminate_once_stuck("Dies,Pass")

        self.assertEqual(run.returncode, 143)
        self.assertEqual(self.runners_alive(), [])
        text = self.read(self.log)
        self.assertIn("fake stack of Dies-test-runner", text)
        self.assertIn("要了栈的进程都退出了", text)
        self.assertNotIn("Executed 3 tests", text, "收场的时候不该接着起下一个包")

    def test_a_test_process_that_does_not_take_the_stack_signal_is_named_and_not_waited_for(self):
        run = self.terminate_once_stuck("Deaf")

        self.assertEqual(run.returncode, 143)
        self.assertEqual(self.runners_alive(), [])
        text = self.read(self.log)
        self.assertIn("取不了栈：进程", text)
        self.assertIn("没有接 SIGQUIT", text)
        self.assertNotIn("等满了", text, "明知取不了栈就不白等")

    # 日志和别的遍留下的进程

    def test_a_process_left_by_an_earlier_run_is_left_alone_and_keeps_its_own_log(self):
        self.log.write_text("the earlier run wrote this\n")
        with open(self.log, "a") as earlier:
            left = self.left_behind(earlier)
        self.wait_until(lambda: "Hang.testStuck" in self.read(self.log), "留下来的进程起来")

        run = self.start(600, "Pass")
        _, errors = run.communicate(timeout=120)

        self.assertEqual(run.returncode, 0)
        self.assertIsNone(left.poll(), "上一遍留下的进程是证据，不该动它")
        text = self.read(self.log)
        self.assertIn(f"这棵树下还有测试进程活着（进程号 {left.pid}）", text)
        self.assertIn(f"这棵树下还有测试进程活着（进程号 {left.pid}）", errors)
        self.assertIn("Executed 3 tests", text)
        self.assertNotIn("the earlier run wrote this", text)
        self.assertNotIn("Hang.testStuck", text)
        copies = self.kept("left")
        self.assertEqual(len(copies), 1)
        self.assertIn("the earlier run wrote this", self.read(copies[0]))

        # 它之后再写什么，都落在它自己那一份里，不进这一遍的日志（原来两边写同一个文件，数就是这么多出来的）。
        left.send_signal(signal.SIGUSR1)
        self.wait_until(lambda: "hello from Hang-test-runner" in self.read(copies[0]), "留下来的进程再写一行")
        self.assertNotIn("hello from", self.read(self.log))

    def test_a_timed_out_run_keeps_a_copy_with_the_stacks_that_the_next_run_does_not_clear(self):
        run = self.start(1, "Hang,Pass")
        run.communicate(timeout=120)

        self.assertEqual(run.returncode, 124)
        self.assertEqual(self.runners_alive(), [])
        copies = self.kept("timeout")
        self.assertEqual(len(copies), 1)
        self.assertIn("超过 1 秒", self.read(copies[0]))
        self.assertIn("fake stack of Hang-test-runner", self.read(copies[0]))
        self.assertIn("栈打完了（1 个进程）", self.read(copies[0]))

        again = self.start(600, "Pass")
        again.communicate(timeout=120)

        self.assertEqual(again.returncode, 0)
        self.assertNotIn("fake stack", self.read(self.log))
        self.assertIn("fake stack of Hang-test-runner", self.read(copies[0]))
        self.assertIn("fake stack of Hang-test-runner", self.read(self.log.with_name("test.log.previous")))

    def test_a_timed_out_run_ends_only_what_it_started(self):
        left = self.left_behind(subprocess.DEVNULL)
        self.wait_until(lambda: self.runners_alive() == [left.pid], "留下来的进程起来")

        run = self.start(1, "Hang")
        run.communicate(timeout=120)

        self.assertEqual(run.returncode, 124)
        self.assertIsNone(left.poll(), "别的遍留下的进程不归这一遍收")
        self.assertEqual(self.runners_alive(), [left.pid])
        self.assertIn("fake stack of Hang-test-runner", self.read(self.log))


if __name__ == "__main__":
    unittest.main()
