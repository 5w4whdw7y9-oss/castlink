"""Tools/ci/slow-readers.py：哪些循环垫、垫在哪儿、哪些不垫；测试程序的输出里红的用例怎么认。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import contextlib
import importlib.util
import io
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "slow-readers.py")
SPEC = importlib.util.spec_from_file_location("slow_readers", SCRIPT)
slow = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(slow)

WAIT = "try? await Task.sleep(nanoseconds: 60_000_000)"


class RewriteTests(unittest.TestCase):
    def rewritten(self, text, **options):
        return slow.rewrite(text, 60, **options)

    def test_a_loop_whose_body_starts_on_the_next_line_waits_first_thing(self):
        text = "        Task {\n            for await value in changes {\n                self.note(value)\n            }\n        }"
        changed, hits = self.rewritten(text)
        self.assertEqual(hits, 1)
        self.assertEqual(
            changed.split("\n")[1:3],
            ["            for await value in changes {", f"                {WAIT}  // slow-readers"],
        )
        self.assertEqual(changed.split("\n")[3], "                self.note(value)")

    def test_a_loop_written_on_one_line_waits_inside_its_braces(self):
        text = "    for await value in changes { self.lock.withLock { self.values.append(value) } }"
        changed, hits = self.rewritten(text)
        self.assertEqual(hits, 1)
        self.assertEqual(
            changed,
            f"    for await value in changes {{ {WAIT}; self.lock.withLock {{ self.values.append(value) }} }}"
            "  // slow-readers",
        )

    def test_a_loop_behind_other_code_on_the_same_line_is_found(self):
        text = "    let task = Task { for await event in session.inputEvents { await collector.add(event) } }"
        changed, hits = self.rewritten(text)
        self.assertEqual(hits, 1)
        self.assertIn(f"for await event in session.inputEvents {{ {WAIT}; await collector.add(event) }} }}", changed)

    def test_throwing_loops_and_where_clauses_are_handled(self):
        text = "\n".join(
            [
                "    for try await element in stream {",
                "    }",
                "    for await event in events where event == .keyframeRequest {",
                "    }",
            ]
        )
        changed, hits = self.rewritten(text)
        self.assertEqual(hits, 2)
        lines = changed.split("\n")
        self.assertEqual(lines[1], f"        {WAIT}  // slow-readers")
        self.assertEqual(lines[4], f"        {WAIT}  // slow-readers")

    def test_the_other_end_of_the_wire_is_left_alone(self):
        text = "\n".join(
            [
                "    for await chunk in transport.incoming { received.append(chunk) }",
                "    for await peer in sink.discover(env: env) { peers.append(peer) }",
                "    for await connection in listener.connections {",
                "    }",
            ]
        )
        changed, hits = self.rewritten(text)
        self.assertEqual((changed, hits), (text, 0))

    def test_the_skip_rule_can_be_replaced(self):
        text = "    for await chunk in transport.incoming { received.append(chunk) }"
        _, hits = self.rewritten(text, skip="")
        self.assertEqual(hits, 1)
        _, hits = self.rewritten("    for await value in changes { note(value) }", skip="changes")
        self.assertEqual(hits, 0)

    def test_ordinary_loops_comments_and_lines_already_padded_are_left_alone(self):
        text = "\n".join(
            [
                "    for value in values { note(value) }",
                "    /// 起一个任务 `for await value in changes { 记下来 }`",
                f"    for await value in changes {{ {WAIT}; note(value) }}  // slow-readers",
            ]
        )
        changed, hits = self.rewritten(text)
        self.assertEqual((changed, hits), (text, 0))

    def test_the_wait_is_as_long_as_asked(self):
        changed, _ = slow.rewrite("for await value in changes { note(value) }", 150)
        self.assertIn("Task.sleep(nanoseconds: 150_000_000)", changed)


class FailuresTests(unittest.TestCase):
    def test_each_red_case_is_listed_once_with_its_first_line(self):
        output = "\n".join(
            [
                "Test Case 'ATests.testOne' started at 2027-01-15 19:27:40.092",
                "/w/Tests/CoreTests/ATests.swift:12: error: ATests.testOne : XCTAssertEqual failed: (\"[]\") is not equal to (\"[1]\") - 读空了",
                "/w/Tests/CoreTests/ATests.swift:15: error: ATests.testOne : XCTAssertTrue failed",
                "<EXPR>:0: error: BTests.testTwo : threw error \"等待超时\"",
                "\t Executed 3 tests, with 3 failures (1 unexpected) in 0.4 (0.4) seconds",
            ]
        )
        self.assertEqual(
            slow.failures(output),
            [
                ("ATests.testOne", "ATests.swift:12: XCTAssertEqual failed: (\"[]\") is not equal to (\"[1]\") - 读空了"),
                ("BTests.testTwo", "<EXPR>:0: threw error \"等待超时\""),
            ],
        )

    def test_a_green_run_lists_nothing(self):
        self.assertEqual(slow.failures("\t Executed 3 tests, with 0 failures (0 unexpected) in 0.4 (0.4) seconds"), [])


class VerdictTests(unittest.TestCase):
    def test_red_cases_mean_one_whatever_the_exit_code(self):
        self.assertEqual(slow.verdict([("ATests.testOne", "读空了")], 1), 1)
        self.assertEqual(slow.verdict([("ATests.testOne", "读空了")], 0), 1)

    def test_no_red_cases_and_a_clean_exit_mean_zero(self):
        self.assertEqual(slow.verdict([], 0), 0)

    def test_no_red_cases_but_a_crash_after_the_totals_is_not_green(self):
        self.assertEqual(slow.verdict([], 139), 2)
        self.assertEqual(slow.verdict([], -11), 2)


class UsageTests(unittest.TestCase):
    def test_too_few_arguments_prints_the_usage_and_exits_two(self):
        said = io.StringIO()
        with contextlib.redirect_stdout(said):
            status = slow.main(["0-2", "CastLinkCoreTests"])
        self.assertEqual(status, 2)
        self.assertIn("Tools/ci/slow-readers.py <核> <测试目标> <用例>", said.getvalue())


if __name__ == "__main__":
    unittest.main()
