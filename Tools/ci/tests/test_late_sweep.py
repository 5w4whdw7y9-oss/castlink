"""Tools/ci/late-sweep.py：让内存连接的一头晚点收到，逐个端点扫测试包。

真跑要编好的测试程序、一遍几分钟。这里把测试程序换成假的（照环境变量和点名的参数打一段 XCTest 样子的输出），
只核脚本这一头：先不晚地跑一遍列端点、排出哪几遍、跳过名单怎么变成点名的参数、红的归到哪一遍、退出码。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import importlib.util
import os
import stat
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "late-sweep.py"))

# 假的测试程序。照着做的事：
# - 列端点：phone:10922、car:10930、direct 各 3 回，rare:1 只 1 回（FAKE_NO_ENDPOINTS=1 时一条都不记）；
# - 每起一遍往 $FAKE_LOG 记一行「哪一头|哪个端点|几毫秒|点名的参数」；
# - $FAKE_RED 等于「哪一头|哪个端点」的那一遍：BetaTests.testThree 败、退出码 1；
# - $FAKE_EMPTY 等于它的那一遍：一条都没跑（Executed 0 tests）、退出码 0。
RUNNER = """#!/bin/sh
if [ -n "$CASTLINK_ENDPOINT_LIST" ] && [ -z "$FAKE_NO_ENDPOINTS" ]; then
    for name in phone:10922 car:10930 direct phone:10922 car:10930 direct phone:10922 car:10930 direct rare:1; do
        echo "$name" >> "$CASTLINK_ENDPOINT_LIST"
    done
fi
this="$CASTLINK_LATE_SIDE|$CASTLINK_LATE_ENDPOINT"
echo "$this|$CASTLINK_LATE_MS|$1" >> "$FAKE_LOG"
if [ "$this" = "$FAKE_EMPTY" ]; then
    echo "\t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds"
    exit 0
fi
echo "Test Case 'AlphaTests.testOne' passed (0.001 seconds)"
echo "Test Case 'AlphaTests.testTwo' passed (0.001 seconds)"
if [ "$this" = "$FAKE_RED" ]; then
    echo "Tests/FakeTests/BetaTests.swift:9: error: BetaTests.testThree : XCTAssertEqual failed"
    echo "Test Case 'BetaTests.testThree' failed (0.002 seconds)"
    echo "\t Executed 3 tests, with 1 failure (0 unexpected) in 0.004 (0.004) seconds"
    exit 1
fi
echo "Test Case 'BetaTests.testThree' passed (0.002 seconds)"
echo "\t Executed 3 tests, with 0 failures (0 unexpected) in 0.004 (0.004) seconds"
"""


def load_script():
    spec = importlib.util.spec_from_file_location("late_sweep", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class LateSweepTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.products = os.path.join(self.scratch.name, "products")
        os.makedirs(self.products)
        runner = os.path.join(self.products, "FakeTests-test-runner")
        with open(runner, "w", encoding="utf-8") as sink:
            sink.write(RUNNER)
        os.chmod(runner, os.stat(runner).st_mode | stat.S_IXUSR)
        self.log = os.path.join(self.scratch.name, "invocations.log")
        self.skips = os.path.join(self.scratch.name, "skip.txt")
        with open(self.skips, "w", encoding="utf-8") as sink:
            sink.write("# 空的\n")

    def tearDown(self):
        self.scratch.cleanup()

    def sweep(self, *arguments, bundles=("FakeTests",), **environment):
        env = dict(os.environ)
        for name in list(env):
            if name.startswith("CASTLINK_LATE_") or name.startswith("FAKE_") or name == "CASTLINK_ENDPOINT_LIST":
                del env[name]
        env["FAKE_LOG"] = self.log
        env.update(environment)
        done = subprocess.run(
            [sys.executable, SCRIPT, "--products", self.products, "--out", os.path.join(self.scratch.name, "out"),
             "--skip-file", self.skips, "--min-connections", "3", *arguments, *bundles],
            capture_output=True, text=True, env=env, timeout=60)
        return done.returncode, done.stdout + done.stderr

    def invocations(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log, encoding="utf-8") as source:
            return [line.rstrip("\n") for line in source]

    def test_a_clean_bundle_is_swept_both_ways_whole_and_endpoint_by_endpoint(self):
        code, said = self.sweep()
        self.assertEqual(code, 0, said)
        runs = self.invocations()
        self.assertEqual(runs[0], "|||", "头一遍不晚、不点名：列端点")
        self.assertEqual(
            sorted(runs[1:]),
            sorted(
                f"{side}|{endpoint}|30|"
                for side in ("accepted", "dialed") for endpoint in ("", "car:10930", "direct", "phone:10922")),
            "两个方向各：全部端点一遍 + 连过 3 回以上的端点各一遍（只连过 1 回的 rare:1 不单扫）")
        self.assertIn("== FakeTests：8 遍，8 遍全过", said)
        self.assertIn("4 个端点，逐个扫其中 3 个", said)

    def test_a_red_is_reported_with_the_run_it_happened_in_and_fails_the_sweep(self):
        code, said = self.sweep(FAKE_RED="dialed|phone:10922")
        self.assertEqual(code, 1, said)
        self.assertIn("== FakeTests：8 遍，7 遍全过", said)
        self.assertIn("红 1 遍：BetaTests.testThree ← dialed/phone:10922", said)

    def test_a_red_in_the_whole_run_is_named_as_all_endpoints(self):
        code, said = self.sweep(FAKE_RED="accepted|")
        self.assertEqual(code, 1, said)
        self.assertIn("红 1 遍：BetaTests.testThree ← accepted/全部端点", said)

    def test_a_dirty_baseline_stops_the_sweep(self):
        code, said = self.sweep(FAKE_RED="|")
        self.assertEqual(code, 2, said)
        self.assertIn("不晚的那一遍就不干净", said)
        self.assertEqual(self.invocations(), ["|||"], "底子有红：后面一遍都不跑")

    def test_a_bundle_without_in_memory_connections_is_said_to_be_out_of_reach(self):
        code, said = self.sweep(FAKE_NO_ENDPOINTS="1")
        self.assertEqual(code, 0, said)
        self.assertIn("一条内存连接都没建", said)
        self.assertEqual(self.invocations(), ["|||"])

    def test_the_skip_list_turns_into_the_names_passed_to_every_late_run(self):
        with open(self.skips, "w", encoding="utf-8") as sink:
            sink.write("FakeTests.BetaTests  # 安静点上拨虚拟钟\n")
            sink.write("FakeTests.AlphaTests/testTwo  # 关了自己这头再读\n")
            sink.write("OtherTests.GammaTests  # 别的测试包的，不相干\n")
        code, said = self.sweep()
        self.assertEqual(code, 0, said)
        runs = self.invocations()
        self.assertEqual(runs[0], "|||", "不晚的那一遍整包跑：要列全用例")
        self.assertEqual({line.split("|")[3] for line in runs[1:]}, {"FakeTests.AlphaTests/testOne"})

    def test_a_skip_entry_without_a_reason_is_refused(self):
        with open(self.skips, "w", encoding="utf-8") as sink:
            sink.write("FakeTests.BetaTests\n")
        code, said = self.sweep()
        self.assertEqual(code, 2, said)
        self.assertIn("# 原因", said)
        self.assertEqual(self.invocations(), [])

    def test_a_run_that_executed_nothing_counts_as_not_finished(self):
        code, said = self.sweep(FAKE_EMPTY="accepted|car:10930")
        self.assertEqual(code, 1, said)
        self.assertIn("没跑完：accepted/car:10930（退出码 0，跑了 0 条）", said)

    def test_only_whole_runs_just_the_two_all_endpoint_runs(self):
        code, said = self.sweep("--only-whole", "--ms", "45")
        self.assertEqual(code, 0, said)
        self.assertEqual(sorted(self.invocations()[1:]), ["accepted||45|", "dialed||45|"])

    def test_endpoints_keeps_only_the_matching_endpoints_and_still_runs_the_two_whole_runs(self):
        code, said = self.sweep("--endpoints", r":(10922|10930)$")
        self.assertEqual(code, 0, said)
        self.assertEqual(
            sorted(self.invocations()[1:]),
            sorted(
                f"{side}|{endpoint}|30|"
                for side in ("accepted", "dialed") for endpoint in ("", "car:10930", "phone:10922")),
            "direct 对不上正则，不单扫；「全部端点」那两遍照跑")
        self.assertIn("4 个端点，逐个扫其中 2 个", said)
        self.assertIn("== FakeTests：6 遍，6 遍全过", said)

        # 一个都对不上：只剩「全部端点」那两遍。只连过 1 回的 rare:1 对上了也不单扫（先过回数那一关）。
        os.remove(self.log)
        code, said = self.sweep("--endpoints", "^rare")
        self.assertEqual(code, 0, said)
        self.assertEqual(sorted(self.invocations()[1:]), ["accepted||30|", "dialed||30|"])
        self.assertIn("逐个扫其中 0 个", said)

        # 读不懂的正则：不跑，退出码 2。
        os.remove(self.log)
        code, said = self.sweep("--endpoints", "(")
        self.assertEqual(code, 2, said)
        self.assertIn("--endpoints", said)
        self.assertEqual(self.invocations(), [])

    def test_a_missing_runner_is_named(self):
        code, said = self.sweep(bundles=("FakeTests", "NotBuiltTests"))
        self.assertEqual(code, 2, said)
        self.assertIn("NotBuiltTests", said)
        self.assertEqual(self.invocations(), [])

    def test_the_callers_own_switches_do_not_leak_into_the_baseline(self):
        code, said = self.sweep(CASTLINK_LATE_MS="99", CASTLINK_LATE_SIDE="dialed", CASTLINK_LATE_ENDPOINT="x:1")
        self.assertEqual(code, 0, said)
        self.assertEqual(self.invocations()[0], "|||")

    def test_reading_test_cases_from_linux_and_mac_output(self):
        module = load_script()
        ran, failed, executed = module.parse_output(
            "Test Case 'AlphaTests.testOne' passed (0.001 seconds)\n"
            "Test Case '-[FakeTests.BetaTests testThree]' failed (0.002 seconds)\n"
            "\t Executed 2 tests, with 1 failure (0 unexpected) in 0.004 (0.004) seconds\n")
        self.assertEqual(ran, [("AlphaTests", "testOne"), ("BetaTests", "testThree")])
        self.assertEqual(failed, [("BetaTests", "testThree")])
        self.assertEqual(executed, 2)

    def test_the_real_skip_list_reads_cleanly(self):
        module = load_script()
        skips, problems = module.read_skips(module.SKIP_FILE)
        self.assertEqual(problems, [])
        self.assertIn("FaultInjectionTests", skips)


if __name__ == "__main__":
    unittest.main()
