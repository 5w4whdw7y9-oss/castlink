"""Tools/ci/gate_summary.py：门禁结果那一行里的数，从测试日志里数出来。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "gate_summary.py")
SPEC = importlib.util.spec_from_file_location("gate_summary", SCRIPT)
gate_summary = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate_summary)

ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))


def bundle(*cases, executed=None):
    """一个测试包的日志：cases 里每一项是（用例名，结局）或者一行原样的字。"""
    lines = []
    count = 0
    for case in cases:
        if isinstance(case, str):
            lines.append(case)
            continue
        name, outcome = case
        count += 1
        lines.append(f"Test Case '{name}' started at 2027-01-15 09:00:00.000")
        if outcome == "failed":
            lines.append(f"/tree/Tests/X.swift:1: error: {name} : XCTAssertEqual failed")
            lines.append(f"/tree/Tests/X.swift:2: error: {name} : XCTAssertTrue failed")
        if outcome:
            lines.append(f"Test Case '{name}' {outcome} (0.001 seconds)")
    lines.append("Test Suite 'All tests' passed at 2027-01-15 09:00:01.000")
    lines.append(f"\t Executed {executed if executed is not None else count} tests, with 0 failures in 0.1 seconds")
    return lines


class SummaryTests(unittest.TestCase):
    def test_counts_add_up_over_bundles(self):
        lines = bundle(("A.one", "passed"), ("A.two", "passed")) + bundle(("B.one", "passed"), ("B.two", "skipped"))
        self.assertEqual(gate_summary.summarise(lines), ["3 过 / 0 败 / 1 跳过（2 个测试包）", "跳过：B.two"])

    def test_the_skipped_cases_are_named_not_just_counted(self):
        # 该跑的悄悄变成跳过，个数里看不出是谁：逐条列出来（最多 20 条），而且不算没跑完。
        cases = [(f"A.case{index:02d}", "skipped") for index in range(23)]
        summary = gate_summary.summarise(bundle(("A.first", "passed"), *cases, ("A.last", "failed")))
        self.assertEqual(summary[0], "1 过 / 1 败 / 23 跳过（1 个测试包）", "跳过的不算在「过」里")
        self.assertEqual(summary[1], "败：A.last")
        self.assertEqual(summary[2:], [f"跳过：A.case{index:02d}" for index in range(20)])

    def test_a_failed_case_counts_once_however_many_assertions_failed(self):
        lines = bundle(("A.one", "passed"), ("A.two", "failed"), ("A.three", "passed"))
        self.assertEqual(gate_summary.summarise(lines), ["2 过 / 1 败 / 0 跳过（1 个测试包）", "败：A.two"])

    def test_a_crashed_bundle_and_the_case_it_stopped_in_are_named(self):
        lines = bundle(("A.one", "passed")) + [
            "Test Case 'B.one' started at 2027-01-15 09:00:02.000",
            "error: Process '/tree/.build/out/B-test-runner' exited with unexpected signal code 11",
        ]
        self.assertEqual(
            gate_summary.summarise(lines),
            ["1 过 / 0 败 / 0 跳过（1 个测试包）", "崩：B-test-runner（信号 11）", "没跑完：B.one"])

    def test_at_most_five_unfinished_cases_are_listed(self):
        lines = [f"Test Case 'A.case{index}' started at some time" for index in range(8)]
        listed = [line for line in gate_summary.summarise(lines) if line.startswith("没跑完：")]
        self.assertEqual(listed, [f"没跑完：A.case{index}" for index in range(5)])

    def test_the_fabric_stepping_in_is_listed_under_the_case_it_happened_in_and_is_not_a_failure(self):
        notice = gate_summary.NOTICE + "：连接 peer:1#0 上一次正卡着的 send 被取消了……"
        lines = bundle(
            notice,
            ("A.one", "passed"),
            ("A.two", None),
            notice,
            notice,
            "Test Case 'A.two' passed (6.1 seconds)",
            ("A.three", None),
            notice,
            "Test Case 'A.three' passed (3.1 seconds)",
            ("A.four", "passed"),
        )
        self.assertEqual(
            gate_summary.summarise(lines),
            [
                "4 过 / 0 败 / 0 跳过（1 个测试包）",
                "台子兜底：A.three（1 次）",
                "台子兜底：A.two（2 次）",
                "台子兜底：（不在哪条用例里）（1 次）",
            ])

    def test_a_stalled_case_is_named_with_what_it_was_waiting_for(self):
        # 测试进程认定自己卡住：打一段现场、自己结束（信号 6）。结果里说出是哪条用例、在等什么。
        lines = bundle(("A.one", "passed")) + [
            "Test Case 'B.stuck' started at 2027-01-15 11:00:44.247",
            "",
            gate_summary.SCENE + "测试进程连着 8.0 秒没有新的一笔，这段时间 CPU 只走了 3 毫秒：所有任务都停着……",
            "开着的等待（没有时限的，最早的在前）：",
            "  8.120 秒前起：车机等手机对 C2P 请求 0x10460 的回包（账上第 22 个）",
            "  0.300 秒前起：别的一处",
            "最近的 2 笔（最后一笔在最下面）：",
            "  8.130 秒前  等：第 12.95 秒：这一步的声音到了车机，心跳都被应答",
            gate_summary.SCENE_END + "这就结束进程（不等外面的时限）。",
            "error: Process '/tree/.build/out/B-test-runner' exited with unexpected signal code 6",
        ]
        self.assertEqual(
            gate_summary.summarise(lines),
            [
                "1 过 / 0 败 / 0 跳过（1 个测试包）",
                "崩：B-test-runner（信号 6）",
                "没跑完：B.stuck",
                "卡住：B.stuck——在等：车机等手机对 C2P 请求 0x10460 的回包（账上第 22 个）",
            ])

    def test_a_stall_with_nothing_registered_says_so(self):
        lines = [
            "Test Case 'B.stuck' started at 2027-01-15 11:00:44.247",
            gate_summary.SCENE + "测试进程连着 8.0 秒没有新的一笔……",
            "开着的等待：没有登记着的（卡在一处没登记的 await 上，看下面最近的几笔停在哪）",
            "最近的 1 笔（最后一笔在最下面）：",
            "  8.130 秒前  等：一件事",
            gate_summary.SCENE_END + "这就结束进程（不等外面的时限）。",
            "  9.000 秒前起：这一行在现场外面，不算",
        ]
        self.assertEqual(
            gate_summary.summarise(lines)[1:],
            ["没跑完：B.stuck", "卡住：B.stuck——在等：没有登记着的等待（看日志里那一段最近的几笔）"])

    def test_the_stall_markers_are_the_ones_the_stall_watch_prints(self):
        with open(os.path.join(ROOT, "Sources", "Simulation", "StallWatch.swift"), encoding="utf-8") as file:
            source = file.read()
        self.assertIn(f'"\\n{gate_summary.SCENE}', source, "StallWatch 打现场的开头变了：门禁按它认卡住，要一起改")
        self.assertIn(gate_summary.SCENE_END, source)
        self.assertIn('秒前起：', source)

    def test_the_log_is_read_with_its_carriage_returns(self):
        # 日志是经伪终端写的，每行以回车换行结尾。
        lines = bundle(("A.one", "passed"), ("A.two", "failed"))
        with tempfile.NamedTemporaryFile("w", suffix=".log", newline="", delete=False) as log:
            log.write("\r\n".join(lines) + "\r\n")
        self.addCleanup(os.unlink, log.name)
        done = subprocess.run([sys.executable, SCRIPT, log.name], capture_output=True, text=True)
        self.assertEqual(done.returncode, 0)
        self.assertEqual(done.stdout.splitlines(), ["1 过 / 1 败 / 0 跳过（1 个测试包）", "败：A.two"])

    def test_the_notice_is_the_one_the_fabric_prints(self):
        with open(os.path.join(ROOT, "Sources", "Simulation", "FaultInjectingFabric.swift"), encoding="utf-8") as file:
            source = file.read()
        found = re.search(r'static let frozenClockNotice = "([^"]+)"', source)
        self.assertIsNotNone(found, "FaultInjectingFabric.frozenClockNotice 不在了：门禁按它数台子兜底，改了要一起改")
        self.assertEqual(found.group(1), gate_summary.NOTICE)

    def test_the_gate_separates_the_lines_that_are_not_failures_by_these_prefixes(self):
        # 门禁把「台子兜底」「跳过」「空包」三种行和败、崩、没跑完分开：剩下的只要有一行，这一遍就不过。
        with open(os.path.join(HERE, "..", "gate.sh"), encoding="utf-8") as file:
            gate = file.read()
        self.assertIn(f"grep '^{gate_summary.BACKSTOP}'", gate)
        self.assertIn(f"grep '^{gate_summary.SKIPPED}'", gate)
        self.assertIn(f"grep '^{gate_summary.EMPTY}'", gate)
        self.assertIn(f"grep -v '^{gate_summary.BACKSTOP}\\|^{gate_summary.SKIPPED}\\|^{gate_summary.EMPTY}'", gate)

    def test_what_the_gate_takes_as_failures_leaves_out_skips_and_backstops(self):
        # 照门禁那几句 grep 原样分一遍：跳过、兜底、名单上的空包不落进「有一行就不过」的那一堆。
        def split(lines, *more):
            rest = "\n".join(gate_summary.summarise(lines, *more)[1:]) + "\n"

            def grep(*arguments):
                done = subprocess.run(["grep", *arguments], input=rest, capture_output=True, text=True)
                return done.stdout.splitlines()

            return (
                grep(f"^{gate_summary.SKIPPED}"), grep(f"^{gate_summary.BACKSTOP}"),
                grep("-v", f"^{gate_summary.BACKSTOP}\\|^{gate_summary.SKIPPED}\\|^{gate_summary.EMPTY}"))

        notice = gate_summary.NOTICE + "：……"
        quiet = bundle(("A.one", "skipped"), ("A.two", None), notice, "Test Case 'A.two' passed (3.1 seconds)")
        self.assertEqual(split(quiet), (["跳过：A.one"], ["台子兜底：A.two（1 次）"], []))
        red = bundle(("A.one", "skipped"), ("A.two", "failed"))
        self.assertEqual(split(red), (["跳过：A.one"], [], ["败：A.two"]))
        # 名单上的空包那一行不算红；不在名单上的空包那一行算。
        empty = ["== 测试包 ATests：开始"] + bundle()
        self.assertEqual(split(empty, ["ATests"], {"ATests"}), ([], [], []))
        self.assertEqual(len(split(empty, ["ATests"], set())[2]), 1)


def began(name):
    """跑测试的脚本在起一个测试包之前打的那一句。"""
    return [f"== 测试包 {name}：开始"]


class BundleByBundleTests(unittest.TestCase):
    """给了要跑的测试包（--bundles）：逐个对——起了、报了总数、至少跑了一条。"""

    ONE = bundle(("A.one", "passed"))

    def problems(self, lines, expected, allowed=()):
        return gate_summary.summarise(lines, expected, set(allowed))[1:]

    def test_bundles_that_all_reported_have_nothing_to_say(self):
        lines = began("ATests") + self.ONE + began("BTests") + bundle(("B.one", "passed"))
        self.assertEqual(gate_summary.summarise(lines, ["ATests", "BTests"]), ["2 过 / 0 败 / 0 跳过（2 个测试包）"])

    def test_without_the_list_of_bundles_nothing_is_compared(self):
        self.assertEqual(gate_summary.summarise(began("ATests")), ["0 过 / 0 败 / 0 跳过（0 个测试包）"])

    def test_a_bundle_that_never_began_and_one_that_began_without_a_total_are_told_apart(self):
        lines = began("ATests") + self.ONE + began("BTests") + ["Test Suite 'All tests' started at 2027-01-15 09:00:00.000"]
        self.assertEqual(
            self.problems(lines, ["ATests", "BTests", "CTests"]),
            ["测试包没报总数：BTests（起了，没打出总数就结束了）", "测试包没跑：CTests（没起到它）"])

    def test_a_total_of_zero_is_a_problem_unless_the_bundle_is_allowed_to_be_empty(self):
        lines = began("ATests") + bundle()
        self.assertEqual(
            self.problems(lines, ["ATests"]),
            [f"测试包一条用例都没有：ATests（真该是空的，写进 {gate_summary.EMPTY_LIST}）"])
        self.assertEqual(self.problems(lines, ["ATests"], allowed=["ATests"]), ["空包：ATests"], "名单上的：只记一句，不算问题")

    def test_an_allowed_bundle_that_ran_tests_means_the_list_is_out_of_date(self):
        problems = self.problems(began("ATests") + self.ONE, ["ATests"], allowed=["ATests"])
        self.assertEqual(len(problems), 1, problems)
        self.assertTrue(problems[0].startswith("名单过期：ATests 跑了 1 条用例"), problems[0])

    def test_a_total_belongs_to_the_bundle_that_began_last(self):
        # 第一个包没报总数，第二个报了：不能把第二个的总数算到第一个头上。
        lines = began("ATests") + began("BTests") + self.ONE
        self.assertEqual(self.problems(lines, ["ATests", "BTests"]), ["测试包没报总数：ATests（起了，没打出总数就结束了）"])

    def test_the_total_is_found_a_few_lines_below_but_not_in_the_next_bundle(self):
        ended = "Test Suite 'All tests' passed at 2027-01-15 09:00:01.000"
        apart = began("ATests") + [ended, "[后台任务] 一行", "[后台任务] 又一行", "\t Executed 3 tests, with 0 failures in 0.1 seconds"]
        self.assertEqual(gate_summary.summarise(apart, ["ATests"]), ["3 过 / 0 败 / 0 跳过（1 个测试包）"])
        # 「All tests」收了尾却没有总数，紧接着是下一个包：下一个包的总数不能算给它。
        stolen = began("ATests") + [ended] + began("BTests") + bundle(("B.one", "passed"))
        self.assertEqual(
            gate_summary.summarise(stolen, ["ATests", "BTests"]),
            ["1 过 / 0 败 / 0 跳过（1 个测试包）", "测试包没报总数：ATests（起了，没打出总数就结束了）"])


class AgainstTheListingsTests(unittest.TestCase):
    """全量那一遍日志里没有包名：拿逐个只列不跑问出来的「包名 → 该有几条」对（--listed）。"""

    TWO = bundle(("A.one", "passed"), ("A.two", "passed"))
    THREE = bundle(("B.one", "passed"), ("B.two", "passed"), ("B.three", "passed"))

    def problems(self, lines, listed, allowed=()):
        return gate_summary.summarise(lines, None, set(allowed), listed)[1:]

    def test_the_same_numbers_in_any_order_have_nothing_to_say(self):
        self.assertEqual(self.problems(self.THREE + self.TWO, {"ATests": 2, "BTests": 3}), [])

    def test_a_bundle_that_reported_nothing_is_named_by_what_it_should_have_run(self):
        self.assertEqual(
            self.problems(self.TWO, {"ATests": 2, "BTests": 3}),
            ["各包的总数对不上：该有一个 3 条的没报（BTests）。报了总数的 1 个包，逐个列出来的 2 个"])

    def test_two_bundles_listing_the_same_number_are_both_named_when_one_is_missing(self):
        problems = self.problems(self.TWO, {"ATests": 2, "CTests": 2})
        self.assertEqual(problems, ["各包的总数对不上：该有一个 2 条的没报（ATests、CTests）。报了总数的 1 个包，逐个列出来的 2 个"])

    def test_a_total_that_matches_no_listing_is_reported_with_the_listing_it_left_unmatched(self):
        self.assertEqual(
            self.problems(self.TWO + self.THREE, {"ATests": 2, "BTests": 5}),
            ["各包的总数对不上：该有一个 5 条的没报（BTests）；报出来一个 3 条的对不上号。报了总数的 2 个包，逐个列出来的 2 个"])

    def test_empty_bundles_are_compared_with_the_list_by_name(self):
        lines = bundle() + self.TWO
        listed = {"ATests": 0, "BTests": 2}
        self.assertEqual(
            self.problems(lines, listed), [f"测试包一条用例都没有：ATests（真该是空的，写进 {gate_summary.EMPTY_LIST}）"])
        self.assertEqual(self.problems(lines, listed, allowed=["ATests"]), ["空包：ATests"])
        stale = self.problems(self.TWO + self.THREE, {"ATests": 2, "BTests": 3}, allowed=["BTests"])
        self.assertEqual(len(stale), 1, stale)
        self.assertTrue(stale[0].startswith("名单过期：BTests 列出了 3 条用例"), stale[0])

    def test_a_bundle_that_could_not_be_listed_is_a_problem(self):
        problems = self.problems(self.TWO, {"ATests": 2, "BTests": None})
        self.assertEqual(problems, ["测试包列不出用例：BTests（没有它的测试程序，或者只列不跑那一下没成）"])

    def test_the_listing_file_is_a_name_a_tab_and_a_count_or_a_question_mark(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "listed.txt")
            with open(path, "w", encoding="utf-8") as file:
                file.write("ATests\t2\nBTests\t?\nCTests\t0\n")
            self.assertEqual(gate_summary.read_listed(path), {"ATests": 2, "BTests": None, "CTests": 0})


class ListOfEmptyBundles(unittest.TestCase):
    """仓库里那张名单（Tools/ci/empty-bundles.txt）：读得懂；写的测试包在；它的用例文件确实整份都在条件编译里。

    最后一条是防着名单变成后门：只有「用例整个被条件编译掉」的包才许写进来，不是随便哪个跑不出用例的包。
    """

    LIST = os.path.join(ROOT, gate_summary.EMPTY_LIST)
    PLATFORMS = ("Linux", "Darwin")

    def rows(self):
        found = []
        with open(self.LIST, encoding="utf-8") as file:
            for line in file.read().splitlines():
                if line.strip() and not line.lstrip().startswith("#"):
                    found.append([field.strip() for field in line.split("\t")])
        return found

    def test_every_row_has_a_bundle_a_known_platform_and_a_reason(self):
        for row in self.rows():
            self.assertEqual(len(row), 3, row)
            self.assertTrue(all(row), row)
            self.assertIn(row[1], self.PLATFORMS, row)
        for platform in self.PLATFORMS:
            gate_summary.read_allowed_empty(self.LIST, platform)

    def test_every_listed_bundle_exists_and_all_of_its_test_files_are_wholly_conditional(self):
        for name, _, _ in self.rows():
            directory = os.path.join(ROOT, "Tests", name)
            self.assertTrue(os.path.isdir(directory), f"{name}：Tests/ 下没有这个测试包")
            sources = [
                os.path.join(folder, file)
                for folder, _, files in os.walk(directory) for file in files if file.endswith(".swift")]
            self.assertTrue(sources, f"{name}：一个 Swift 文件都没有")
            for source in sources:
                with open(source, encoding="utf-8") as file:
                    code = [line.strip() for line in file.read().splitlines()]
                code = [line for line in code if line and not line.startswith("//")]
                self.assertTrue(
                    code[0].startswith("#if ") and code[-1].startswith("#endif"),
                    f"{os.path.relpath(source, ROOT)} 不是整份包在条件编译里：{name} 在名单上，它的用例就该整个不在这个平台上编")


if __name__ == "__main__":
    unittest.main()
