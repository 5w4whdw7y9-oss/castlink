"""用例卡住时的现场（Sources/Simulation/StallWatch.swift）整条路：卡住 → 测试进程自己认出来 → 打现场 → 结束。

拿真编出来的测试程序走（门禁是先编、后跑这里）：`CastLinkCoreTests` 里有一条用例，给了环境变量
`CASTLINK_STALL_SELFTEST=1` 就故意停在一处永远不来的等待上。产物不在（没编过就单独跑这个目录）时跳过。

    python3 -m unittest discover -s Tools/ci/script-tests
"""

import importlib.util
import os
import signal
import subprocess
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
RUNNER = ROOT / ".build" / "out" / "Products" / "Debug-linux-x86_64" / "CastLinkCoreTests-test-runner"
CASE = "StallWatchTests.testItHangsOnPurposeWhenTheSelfTestAsks"

SPEC = importlib.util.spec_from_file_location("gate_summary", ROOT / "Tools" / "ci" / "gate_summary.py")
gate_summary = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate_summary)


class StallWatchEndToEnd(unittest.TestCase):
    def setUp(self):
        if not RUNNER.exists():
            self.skipTest(f"没有编出来的测试程序：{RUNNER}")

    def start(self, **environment):
        env = dict(os.environ)
        env.pop("CASTLINK_STALL_SELFTEST", None)
        env.pop("CASTLINK_STALL_SECONDS", None)
        # 结束进程用的是 abort：不要运行时再花一两秒打一遍各线程的栈（这里看的不是它）。
        env["SWIFT_BACKTRACE"] = "enable=no"
        env.update(environment)
        return subprocess.Popen(
            [str(RUNNER), f"CastLinkCoreTests.{CASE.replace('.', '/')}"], env=env, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True)

    def test_a_stuck_test_says_where_it_is_stuck_and_ends_the_process(self):
        started = time.monotonic()
        process = self.start(CASTLINK_STALL_SELFTEST="1", CASTLINK_STALL_SECONDS="2")
        try:
            out, err = process.communicate(timeout=60)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate()
            self.fail("卡住的用例 60 秒没有自己结束：看门的没上岗，或者没认出来")
        self.assertEqual(process.returncode, -signal.SIGABRT, err[-1500:])
        self.assertLess(time.monotonic() - started, 30, "时限给的是 2 秒")
        self.assertIn("【卡住现场】", err)
        self.assertIn("秒前起：自检：等一件永远不来的事", err, "现场里有登记着的那一处等待")
        self.assertIn("自检：这就停住", err, "也有最近的那一笔")
        self.assertIn("【卡住现场完】", err)
        # 门禁的结果里说得出是哪一条、在等什么（日志里先是用例开始的那一行，后是现场）。
        summary = gate_summary.summarise((out + err).splitlines())
        self.assertIn(f"没跑完：{CASE}", summary)
        self.assertIn(f"卡住：{CASE}——在等：自检：等一件永远不来的事", summary)

    def test_the_same_case_passes_when_not_asked_to_hang(self):
        process = self.start(CASTLINK_STALL_SECONDS="2")
        out, err = process.communicate(timeout=60)
        self.assertEqual(process.returncode, 0, (out + err)[-1500:])
        self.assertNotIn("【卡住现场】", err)

    def test_with_the_watch_switched_off_the_stuck_test_just_stays_stuck(self):
        # CASTLINK_STALL_SECONDS=0：不看。卡住的用例就一直卡着（归外面的时限管），不打现场。
        process = self.start(CASTLINK_STALL_SELFTEST="1", CASTLINK_STALL_SECONDS="0")
        try:
            process.communicate(timeout=4)
            self.fail(f"关了看门的，卡住的用例却自己结束了（退出码 {process.returncode}）")
        except subprocess.TimeoutExpired:
            pass
        finally:
            process.kill()
            _, err = process.communicate()
        self.assertNotIn("【卡住现场】", err)


if __name__ == "__main__":
    unittest.main()
