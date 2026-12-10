"""Tools/ci/audit-locks.py 和登记文件对的那一段（门禁靠它拦「握着锁进并发运行时的地方多了一处」）。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import contextlib
import importlib.util
import io
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location("audit_locks", os.path.join(HERE, "..", "audit-locks.py"))
audit_locks = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(audit_locks)

ONE = """final class Box {
    func wake() {
        lock.withLock {
            waiter.resume()
        }
    }
}
"""
TWO = """final class Box {
    func wake() {
        lock.withLock {
            waiter.resume()
        }
    }
    func start() {
        lock.withLock {
            tasks.append(Task { await work() })
        }
    }
}
"""


class BaselineTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.previous = os.getcwd()
        os.chdir(self.directory.name)
        self.addCleanup(os.chdir, self.previous)
        os.mkdir("Sources")

    def write(self, name, text):
        with open(os.path.join("Sources", name), "w", encoding="utf-8") as out:
            out.write(text)

    def run_audit(self, *arguments):
        output = io.StringIO()
        with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            status = audit_locks.main(["Sources", *arguments])
        return status, output.getvalue().splitlines()

    def register(self):
        status, _ = self.run_audit("--write-baseline", "baseline.txt")
        self.assertEqual(status, 0)

    def test_the_same_places_pass(self):
        self.write("Box.swift", ONE)
        self.register()
        status, lines = self.run_audit("--baseline", "baseline.txt")
        self.assertEqual(status, 0)
        self.assertEqual(lines[-1], "共 1 处，逐条看那把锁会不会被取消回调拿到。")
        self.assertFalse([line for line in lines if line.startswith(("多出来", "少了"))])

    def test_a_new_place_fails_and_is_named_with_its_line(self):
        self.write("Box.swift", ONE)
        self.register()
        self.write("Box.swift", TWO)
        status, lines = self.run_audit("--baseline", "baseline.txt")
        self.assertEqual(status, 1)
        self.assertIn("多出来：Sources/Box.swift:9: tasks.append(Task { await work() })", lines)
        self.assertTrue(any("多出 1 处" in line for line in lines), lines)
        self.assertEqual(lines[-1], "共 2 处，逐条看那把锁会不会被取消回调拿到。")

    def test_lines_moving_around_do_not_count_as_new(self):
        self.write("Box.swift", ONE)
        self.register()
        self.write("Box.swift", "// 上面多了几行\n\n\n" + ONE)
        status, _ = self.run_audit("--baseline", "baseline.txt")
        self.assertEqual(status, 0)

    def test_a_place_that_is_gone_passes_with_a_reminder(self):
        self.write("Box.swift", TWO)
        self.register()
        self.write("Box.swift", ONE)
        status, lines = self.run_audit("--baseline", "baseline.txt")
        self.assertEqual(status, 0)
        self.assertIn("少了：Sources/Box.swift: tasks.append(Task { await work() })", lines)
        self.assertTrue(any("少了 1 处" in line for line in lines), lines)

    def test_one_gone_and_one_new_still_fails(self):
        # 处数没变、换了一处：只对数的话看不出来。
        self.write("Box.swift", ONE)
        self.register()
        self.write("Box.swift", ONE.replace("waiter.resume()", "stream.yield(1)"))
        status, lines = self.run_audit("--baseline", "baseline.txt")
        self.assertEqual(status, 1)
        self.assertIn("多出来：Sources/Box.swift:4: stream.yield(1)", lines)
        self.assertIn("少了：Sources/Box.swift: waiter.resume()", lines)

    def test_the_same_line_twice_has_to_be_registered_twice(self):
        self.write("Box.swift", ONE)
        self.register()
        self.write("Box.swift", ONE + ONE.replace("Box", "Crate"))
        status, lines = self.run_audit("--baseline", "baseline.txt")
        self.assertEqual(status, 1)
        self.assertIn("多出来：Sources/Box.swift:11: waiter.resume()", lines)

    def test_rewriting_keeps_the_notes_at_the_top(self):
        self.write("Box.swift", TWO)
        with open("baseline.txt", "w", encoding="utf-8") as out:
            out.write("# 说明一\n# 说明二\nSources/Old.swift: gone.cancel()\n")
        self.register()
        with open("baseline.txt", encoding="utf-8") as text:
            self.assertEqual(
                text.read().splitlines(),
                [
                    "# 说明一", "# 说明二",
                    "Sources/Box.swift: tasks.append(Task { await work() })",
                    "Sources/Box.swift: waiter.resume()",
                ])

    def test_a_missing_register_is_an_error_not_a_pass(self):
        self.write("Box.swift", ONE)
        status, _ = self.run_audit("--baseline", "nowhere.txt")
        self.assertEqual(status, 2)

    def test_without_a_register_it_only_lists(self):
        self.write("Box.swift", TWO)
        status, lines = self.run_audit()
        self.assertEqual(status, 0)
        self.assertEqual(lines[-1], "共 2 处，逐条看那把锁会不会被取消回调拿到。")


if __name__ == "__main__":
    unittest.main()
