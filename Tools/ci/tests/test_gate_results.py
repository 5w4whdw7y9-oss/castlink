"""Tools/ci/gate.sh：测试跑完之后那一行怎么写、过不过——拿假的测试进程走真的门禁。

台子是 test_local_check.py 的那一个（临时 git 仓库加假的 swift，跑真的 gate.sh），这里另外换上真的
test-with-timeout.sh 和 gate_summary.py。测试包的测试进程是假的：一段 shell，照测试框架的样子打几行、按要的方式
收场；问它有几条用例（`--list-tests`）它也答。算受影响的测试包那一步是桩（环境变量 FAKE_AFFECTED 给包名，
全量那一遍要全部包名时看 FAKE_ALL）。全量那一遍的 `swift test` 也是假的：把产物目录里的测试进程挨个起一遍，
和真的一样不打包名。

    python3 -m unittest discover -s Tools/ci/tests
"""

import platform
import shutil
import unittest
from pathlib import Path

from test_local_check import DEFAULT_TRUNK, GateHarness

CI = Path(__file__).resolve().parents[1]

FAKE_SWIFT = """#!/usr/bin/env bash
# 假的 swift：问产物目录就答；`swift test` 把产物目录里的测试进程挨个起一遍（FAKE_SWIFT_TEST_SKIPS 里点了名的
# 包不起——装作它漏了一个包）；别的都算成了。
case " $* " in
    *" --show-bin-path "*) echo "{products}" ;;
esac
if [ "${{1:-}}" = "test" ]; then
    status=0
    for runner in "{products}"/*-test-runner; do
        [ -x "$runner" ] || continue
        name=$(basename "$runner" -test-runner)
        case " ${{FAKE_SWIFT_TEST_SKIPS:-}} " in *" $name "*) continue ;; esac
        "$runner" || status=1
    done
    exit $status
fi
exit 0
"""

AFFECTED_STUB = """import os
import sys

if os.environ.get("FAKE_AFFECTED_FAILS"):
    sys.exit("算不出来")
names = os.environ.get("FAKE_ALL" if "--all" in sys.argv else "FAKE_AFFECTED", "").split()
if "--format" in sys.argv:
    print("\\n".join(names))
    sys.exit(0)
print(f"改动的文件 1 个；受影响的测试包 {{len(names)}} / {{len(names)}} 个")
"""


def suite(tests):
    """一个测试包照测试框架的样子打出来的那几行。tests 是 [(用例名, passed / failed / skipped)]。"""
    lines = ["Test Suite 'All tests' started at 2026-01-15 08:00:00.000"]
    for name, result in tests:
        lines.append(f"Test Case '{name}' started at 2026-01-15 08:00:00.000")
        lines.append(f"Test Case '{name}' {result} (0.001 seconds)")
    failures = sum(1 for _, result in tests if result == "failed")
    lines.append(f"Test Suite 'All tests' {'failed' if failures else 'passed'} at 2026-01-15 08:00:00.100")
    lines.append(f"\t Executed {len(tests)} tests, with {failures} failures (0 unexpected) in 0.1 (0.1) seconds")
    return lines


def runner(lines, ending="exit 0", listed=None):
    """假的测试进程：把这几行打出来，然后照 ending 收场。

    带 `--list-tests` 起它，它只答有几条用例、不跑：不另给 listed 的话，就是这几行里开始了的用例数。
    """
    if listed is None:
        listed = sum(1 for line in lines if line.startswith("Test Case") and " started" in line)
    # 照测试框架的原话：只有一条时是单数。
    said = f"Listing {listed} {'test' if listed == 1 else 'tests'} in Debug-linux-x86_64.xctest:"
    listing = f'if [ "${{1:-}}" = "--list-tests" ]; then echo "{said}"; exit 0; fi'
    body = "\n".join(f"printf '%b\\n' {line!r}" for line in lines)
    return f"#!/usr/bin/env bash\n{listing}\n{body}\n{ending}\n"


TWO_PASS = suite([("FooTests.testA", "passed"), ("FooTests.testB", "passed")])


class GateWithFakeRunners(GateHarness):
    """真的 gate.sh、test-with-timeout.sh、gate_summary.py，假的测试进程。自己不带用例。"""

    def setUp(self):
        super().setUp()
        self.products = Path(self.tmp.name) / "products"
        self.products.mkdir()
        (self.fake_bin / "swift").write_text(FAKE_SWIFT.format(products=self.products), encoding="utf-8")
        for name in ("test-with-timeout.sh", "gate_summary.py"):
            shutil.copy(CI / name, self.tree / "Tools/ci" / name)
        (self.tree / "Tools/ci/test-with-timeout.sh").chmod(0o755)
        (self.tree / "Tools/ci/affected.py").write_text(AFFECTED_STUB.format(), encoding="utf-8")
        # 许它一条用例都没有的测试包的名单：先放一份只有说明的。
        (self.tree / "Tools/ci/empty-bundles.txt").write_text("# 说明\n", encoding="utf-8")
        # 和仓库里的忽略表一样的两行：门禁的记录、跑脚本用例留下的字节码缓存。
        (self.tree / ".gitignore").write_text(".build/\n__pycache__/\n", encoding="utf-8")
        self.commit("真的跑测试的脚本和数结果的脚本")

    def commit(self, message):
        """台子里的改动算主干上原有的：和主干比不出改动（比出动了门禁的脚本的话，它还要去跑脚本用例）。"""
        self._git("add", "-A")
        self._git("commit", "-q", "-m", message)
        self._git("branch", "-f", DEFAULT_TRUNK, "HEAD")

    def gate(self, bundles, *arguments, full=False, **environment):
        """bundles 是 {包名: 假测试进程的内容；给 None 就是这个包没有产物}。full 是全量那一遍。

        回来的是（门禁那一行，退出码，全部输出）。
        """
        for old in self.products.iterdir():
            old.unlink()
        for name, text in bundles.items():
            if text is None:
                continue
            path = self.products / f"{name}-test-runner"
            path.write_text(text, encoding="utf-8")
            path.chmod(0o755)
        names = " ".join(bundles)
        done = self._run_gate(
            *arguments, changed=not full, extra_env={"FAKE_AFFECTED": names, "FAKE_ALL": names, **environment})
        line = done.stdout.strip().splitlines()[-1]
        self.assertTrue(line.startswith("gate｜"), done.stdout + done.stderr)
        return line, done.returncode, done.stdout


class ResultsThatCannotBeCounted(GateWithFakeRunners):
    """数结果的脚本自己失败了、或者打出来的不是那几个数：不过，那一行说出来。

    原来不收它的退出码：败 / 崩 / 没跑完 / 卡住这些明细都没了，测试进程退出码是 0 的话门禁照过，那一行里
    个数那一段是空的。
    """

    def break_the_counter(self, script):
        (self.tree / "Tools/ci/gate_summary.py").write_text(script, encoding="utf-8")
        self.commit("数结果的脚本坏了")

    def test_an_ordinary_run_is_counted_and_passes(self):
        line, code, _ = self.gate({"ATests": runner(TWO_PASS)})
        self.assertEqual(code, 0, line)
        self.assertIn("｜2 过 / 0 败 / 0 跳过（1 个测试包）｜", line)

    def test_a_counter_that_fails_fails_the_gate_and_the_line_says_so(self):
        self.break_the_counter("import sys\nsys.exit(1)\n")
        line, code, _ = self.gate({"ATests": runner(TWO_PASS)})
        self.assertEqual(code, 1, line)
        self.assertIn("测试结果没数成", line)

    def test_so_does_a_counter_that_prints_something_else_and_exits_zero(self):
        for script in ("", "print('好了')\n"):
            with self.subTest(script):
                self.break_the_counter(script)
                line, code, _ = self.gate({"ATests": runner(TWO_PASS)})
                self.assertEqual(code, 1, line)
                self.assertIn("测试结果没数成", line)

    def test_so_does_a_counter_that_prints_the_numbers_and_then_fails(self):
        self.break_the_counter("import sys\nprint('2 过 / 0 败 / 0 跳过（1 个测试包）')\nsys.exit(1)\n")
        line, code, _ = self.gate({"ATests": runner(TWO_PASS)})
        self.assertEqual(code, 1, line)
        self.assertIn("测试结果没数成", line)

    def test_a_timeout_is_still_reported_as_a_timeout(self):
        self.break_the_counter("import sys\nsys.exit(1)\n")
        line, code, _ = self.gate({"ATests": runner(TWO_PASS[:2], "sleep 600")}, "2")
        self.assertEqual(code, 124, line)
        self.assertIn("超时（2 秒）：测试结果没数成", line)


class EveryBundleReports(GateWithFakeRunners):
    """要跑的测试包逐个对：起了、报了总数、至少跑了一条。

    原来只看跑测试的脚本的退出码和列出来的明细，不拿「要跑的包」和「报了总数的包」对：一个测试进程什么都没跑
    就正常退出，门禁写「0 过 / 0 败」照过。
    """

    def allow_empty(self, *rows):
        (self.tree / "Tools/ci/empty-bundles.txt").write_text(
            "# 说明\n" + "".join("\t".join(row) + "\n" for row in rows), encoding="utf-8")
        self.commit("名单")

    def test_two_ordinary_bundles_pass_and_both_are_counted(self):
        line, code, _ = self.gate({"ATests": runner(TWO_PASS), "BTests": runner(TWO_PASS)})
        self.assertEqual(code, 0, line)
        self.assertIn("｜4 过 / 0 败 / 0 跳过（2 个测试包）｜", line)

    def test_a_bundle_that_prints_nothing_and_exits_zero_fails_the_gate(self):
        line, code, output = self.gate({"ATests": runner([])})
        self.assertEqual(code, 1, line)
        self.assertIn("测试包没报总数：ATests", output)

    def test_only_the_silent_one_of_two_is_named(self):
        line, code, output = self.gate({"ATests": runner(TWO_PASS), "BTests": runner([])})
        self.assertEqual(code, 1, line)
        self.assertIn("测试包没报总数：BTests", output)
        self.assertNotIn("：ATests", output)
        self.assertIn("｜2 过 / 0 败 / 0 跳过（1 个测试包）｜", line)

    def test_a_process_that_exits_zero_between_two_tests_fails_the_gate(self):
        # 第一条过了，后面的没起，末尾没有总数：没有哪条用例「开始了没结束」，原来拦不住。
        line, code, output = self.gate({"ATests": runner(TWO_PASS[:3])})
        self.assertEqual(code, 1, line)
        self.assertIn("测试包没报总数：ATests", output)

    def test_a_bundle_with_no_tests_at_all_fails_the_gate(self):
        line, code, output = self.gate({"ATests": runner(suite([]))})
        self.assertEqual(code, 1, line)
        self.assertIn("测试包一条用例都没有：ATests", output)

    def test_unless_the_list_says_it_is_empty_on_this_platform(self):
        self.allow_empty(("ATests", platform.system(), "用例整个被条件编译掉"))
        line, code, _ = self.gate({"ATests": runner(suite([])), "BTests": runner(TWO_PASS)})
        self.assertEqual(code, 0, line)
        self.assertIn("｜2 过 / 0 败 / 0 跳过（2 个测试包）｜", line)

    def test_a_row_for_another_platform_does_not_count(self):
        self.allow_empty(("ATests", "别的平台", "只在那边是空的"))
        line, code, output = self.gate({"ATests": runner(suite([]))})
        self.assertEqual(code, 1, line)
        self.assertIn("测试包一条用例都没有：ATests", output)

    def test_a_listed_bundle_that_did_run_tests_fails_the_gate_too(self):
        # 名单过期了：留着的话，哪天它真的空了也拦不住。
        self.allow_empty(("ATests", platform.system(), "用例整个被条件编译掉"))
        line, code, output = self.gate({"ATests": runner(TWO_PASS)})
        self.assertEqual(code, 1, line)
        self.assertIn("名单过期：ATests 跑了 2 条用例", output)

    def test_a_bundle_that_was_never_started_is_named(self):
        # 前一个包的测试进程被要栈的信号结束（有人在收这一遍；退出码 131），后面的包不再起。
        line, code, output = self.gate({"ATests": runner(TWO_PASS[:2], "exit 131"), "BTests": runner(TWO_PASS)})
        self.assertEqual(code, 1, line)
        self.assertIn("测试包没报总数：ATests", output)
        self.assertIn("测试包没跑：BTests", output)

    def test_a_line_printed_between_the_two_summary_lines_does_not_lose_the_total(self):
        lines = TWO_PASS[:-1] + ["[后台任务] 收尾时打的一行"] + TWO_PASS[-1:]
        line, code, _ = self.gate({"ATests": runner(lines)})
        self.assertEqual(code, 0, line)
        self.assertIn("｜2 过 / 0 败 / 0 跳过（1 个测试包）｜", line)

    def test_a_list_that_is_missing_or_cannot_be_read_fails_the_gate(self):
        for text in (None, "ATests 用空格隔开的 一行\n"):
            with self.subTest(text):
                path = self.tree / "Tools/ci/empty-bundles.txt"
                if text is None:
                    path.unlink()
                else:
                    path.write_text(text, encoding="utf-8")
                self.commit("名单坏了")
                line, code, _ = self.gate({"ATests": runner(TWO_PASS)})
                self.assertEqual(code, 1, line)
                self.assertIn("测试结果没数成", line)

    def test_after_a_timeout_the_bundles_that_never_ran_are_named(self):
        line, code, output = self.gate({"ATests": runner(TWO_PASS[:2], "sleep 600"), "BTests": runner(TWO_PASS)}, "2")
        self.assertEqual(code, 124, line)
        self.assertIn("测试包没跑：BTests", output)

    def test_an_empty_bundle_on_the_list_is_named_on_the_line(self):
        # 个数里算着它这一个包，可它在这台机器上一条用例都没有：读那一行的人别以为它也跑了。
        self.allow_empty(("ATests", platform.system(), "用例整个被条件编译掉"))
        line, code, _ = self.gate({"ATests": runner(suite([])), "BTests": runner(TWO_PASS)})
        self.assertEqual(code, 0, line)
        self.assertIn("（2 个测试包）｜ATests 在这台机器上 0 条，要过 Mac｜lint 干净", line)
        line, _, _ = self.gate({"BTests": runner(TWO_PASS)})
        self.assertNotIn("0 条", line, "它不在这一遍要跑的包里，就不提")


THREE_PASS = suite([("BarTests.testA", "passed"), ("BarTests.testB", "passed"), ("BarTests.testC", "passed")])


class TheFullRunIsCheckedAgainstTheListings(GateWithFakeRunners):
    """全量那一遍（`swift test` 自己起各个包，输出里没有包名）：跑完之后逐个只列不跑问出「包名 → 该有几条」来对。

    各包报的总数和列出来的条数得是同一组数；列出来一条都没有的包得正好是名单上的那几个。
    """

    def setUp(self):
        super().setUp()
        # 全量那一遍三组脚本用例都跑：另两组各放一条，免得「一条都没发现」算不过。
        for directory in ("Tools/xcode/tests", "Tools/ci/script-tests"):
            (self.tree / directory / "test_stub.py").write_text(
                "import unittest\nclass Stub(unittest.TestCase):\n    def test_ok(self): pass\n", encoding="utf-8")
        self.commit("另两组脚本用例的桩")

    def allow_empty(self, *rows):
        (self.tree / "Tools/ci/empty-bundles.txt").write_text(
            "# 说明\n" + "".join("\t".join(row) + "\n" for row in rows), encoding="utf-8")
        self.commit("名单")

    def test_when_every_bundle_reports_what_it_lists_the_gate_passes(self):
        line, code, _ = self.gate({"ATests": runner(TWO_PASS), "BTests": runner(THREE_PASS)}, full=True)
        self.assertEqual(code, 0, line)
        self.assertIn("从头编", line)
        self.assertIn("｜5 过 / 0 败 / 0 跳过（2 个测试包）｜", line)

    def test_a_bundle_with_exactly_one_test_is_listed_too(self):
        # 只有一条用例时测试框架答的是「Listing 1 test in …」（单数）：认不出这一句的话，这个包会被当成列不出用例。
        one = suite([("BazTests.testOnly", "passed")])
        line, code, output = self.gate({"ATests": runner(one), "BTests": runner(THREE_PASS)}, full=True)
        self.assertEqual(code, 0, output)
        self.assertIn("｜4 过 / 0 败 / 0 跳过（2 个测试包）｜", line)

    def test_a_bundle_the_run_left_out_fails_the_gate_and_is_named(self):
        line, code, output = self.gate(
            {"ATests": runner(TWO_PASS), "BTests": runner(THREE_PASS)}, full=True, FAKE_SWIFT_TEST_SKIPS="BTests")
        self.assertEqual(code, 1, line)
        self.assertIn("各包的总数对不上：该有一个 3 条的没报（BTests）", output)
        self.assertIn("报了总数的 1 个包，逐个列出来的 2 个", output)

    def test_a_bundle_that_ran_fewer_tests_than_it_lists_fails_the_gate(self):
        line, code, output = self.gate({"ATests": runner(TWO_PASS, listed=5), "BTests": runner(THREE_PASS)}, full=True)
        self.assertEqual(code, 1, line)
        self.assertIn("该有一个 5 条的没报（ATests）；报出来一个 2 条的对不上号", output)

    def test_a_bundle_with_no_tests_fails_the_gate_by_name_unless_it_is_on_the_list(self):
        bundles = {"ATests": runner(suite([])), "BTests": runner(THREE_PASS)}
        line, code, output = self.gate(bundles, full=True)
        self.assertEqual(code, 1, line)
        self.assertIn("测试包一条用例都没有：ATests", output)
        self.allow_empty(("ATests", platform.system(), "用例整个被条件编译掉"))
        line, code, _ = self.gate(bundles, full=True)
        self.assertEqual(code, 0, line)
        self.assertIn("｜3 过 / 0 败 / 0 跳过（2 个测试包）｜ATests 在这台机器上 0 条，要过 Mac｜", line)

    def test_a_listed_bundle_that_has_tests_fails_the_gate_too(self):
        self.allow_empty(("ATests", platform.system(), "用例整个被条件编译掉"))
        line, code, output = self.gate({"ATests": runner(TWO_PASS), "BTests": runner(THREE_PASS)}, full=True)
        self.assertEqual(code, 1, line)
        self.assertIn("名单过期：ATests 列出了 2 条用例", output)

    def test_a_bundle_whose_tests_cannot_be_listed_fails_the_gate(self):
        line, code, output = self.gate({"ATests": runner(TWO_PASS), "CTests": None}, full=True)
        self.assertEqual(code, 1, line)
        self.assertIn("测试包列不出用例：CTests", output)

    def test_when_the_bundle_names_cannot_be_had_the_results_are_not_counted(self):
        line, code, _ = self.gate({"ATests": runner(TWO_PASS)}, full=True, FAKE_AFFECTED_FAILS="1")
        self.assertEqual(code, 1, line)
        self.assertIn("测试结果没数成", line)


if __name__ == "__main__":
    unittest.main()
