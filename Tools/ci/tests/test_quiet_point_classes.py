"""Tools/ci/quiet-point-classes.py：装了 QuietPoint 的用例类从源码里认；文档里那张名单和它认到的一样。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import contextlib
import importlib.util
import io
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "quiet-point-classes.py")
SPEC = importlib.util.spec_from_file_location("quiet_point_classes", SCRIPT)
finder = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(finder)

ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))

INSTALLING = """import XCTest

private final class Source: ProjectionSource, @unchecked Sendable {{}}

final class {name}: XCTestCase {{
    private final class Rig: @unchecked Sendable {{}}

    override func setUp() {{
        super.setUp()
        QuietPoint.shared.install()
    }}

    func testOneThing() async throws {{}}
    func testAnother() async throws {{}}
}}
"""

PLAIN = """import XCTest

final class {name}: XCTestCase {{
    func testOneThing() async throws {{}}
}}
"""


class QuietPointClassesTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = self.directory.name
        self.tests = os.path.join(self.root, "Tests", "FaultInjectionTests")
        os.makedirs(self.tests)

    def write(self, name, text):
        with open(os.path.join(self.tests, name), "w", encoding="utf-8") as out:
            out.write(text)

    def run_main(self, *arguments):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = finder.main(list(arguments), root=self.root)
        return status, out.getvalue(), err.getvalue()

    def test_finds_the_test_classes_that_install_it(self):
        self.write("ZebraTests.swift", INSTALLING.format(name="ZebraTests"))
        self.write("AntTests.swift", INSTALLING.format(name="AntTests"))
        self.write("PlainTests.swift", PLAIN.format(name="PlainTests"))
        self.write("Notes.md", "QuietPoint.shared.install()\n")
        self.assertEqual(finder.classes(self.root), (["AntTests", "ZebraTests"], []))
        self.assertEqual(
            self.run_main(), (0, "FaultInjectionTests.AntTests,FaultInjectionTests.ZebraTests\n", ""))
        self.assertEqual(self.run_main("--names"), (0, "AntTests\nZebraTests\n", ""))

    def test_the_class_is_the_test_class_not_a_helper_declared_nearer(self):
        # 文件开头的帮手类、用例类里先于 setUp 的帮手类，都不是「装它的类」。
        self.write("Scenario.swift", INSTALLING.format(name="ScenarioTests"))
        self.assertEqual(finder.classes(self.root), (["ScenarioTests"], []))

    def test_two_classes_in_one_file_are_told_apart(self):
        self.write("Pair.swift", PLAIN.format(name="FirstTests") + INSTALLING.format(name="SecondTests"))
        self.assertEqual(finder.classes(self.root), (["SecondTests"], []))

    def test_the_self_test_of_quiet_point_is_left_out(self):
        self.write("QuietPointTests.swift", INSTALLING.format(name="QuietPointTests"))
        self.write("RealTests.swift", INSTALLING.format(name="RealTests"))
        self.assertEqual(finder.classes(self.root), (["RealTests"], []))

    def test_a_commented_out_install_does_not_count(self):
        self.write(
            "OffTests.swift",
            INSTALLING.format(name="OffTests").replace("        QuietPoint", "        // QuietPoint"))
        self.write("OnTests.swift", INSTALLING.format(name="OnTests"))
        self.assertEqual(finder.classes(self.root), (["OnTests"], []))

    def test_nothing_found_is_an_error_not_an_empty_list(self):
        # 一个类名都不打的话，测试进程会把空参数当成「全都跑」或者「一条不跑」——哪种都不是要的那一遍。
        self.write("PlainTests.swift", PLAIN.format(name="PlainTests"))
        status, out, err = self.run_main()
        self.assertEqual((status, out), (1, ""))
        self.assertIn("一个装 QuietPoint 的用例类都没认到", err)

    def test_installing_in_a_base_class_is_reported_not_guessed(self):
        base = INSTALLING.format(name="ScenarioCase")
        base = base.replace("    func testOneThing() async throws {}\n", "").replace(
            "    func testAnother() async throws {}\n", "")
        self.write("ScenarioCase.swift", base)
        self.write("RealTests.swift", INSTALLING.format(name="RealTests"))
        status, out, err = self.run_main()
        self.assertEqual((status, out), (1, ""), "认不清的时候一个类名都不打")
        self.assertIn("ScenarioCase.swift:10：ScenarioCase 自己一条 func test… 都没有", err)

    def test_installing_outside_any_test_class_is_reported(self):
        self.write("Helper.swift", "func arm() {\n    QuietPoint.shared.install()\n}\n")
        self.write("RealTests.swift", INSTALLING.format(name="RealTests"))
        status, out, err = self.run_main("--names")
        self.assertEqual((status, out), (1, ""))
        self.assertIn("Helper.swift:2：这一行上面没有用例类", err)

    def test_anything_but_names_is_a_usage_error(self):
        status, out, err = self.run_main("--all")
        self.assertEqual((status, out), (2, ""))
        self.assertIn("用法", err)


class TheRealTreeTests(unittest.TestCase):
    def test_the_script_prints_one_runner_argument_for_this_tree(self):
        done = subprocess.run([sys.executable, SCRIPT], capture_output=True, text=True, cwd="/")
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        names, unclear = finder.classes(ROOT)
        self.assertEqual(unclear, [])
        self.assertGreater(len(names), 0)
        self.assertEqual(done.stdout, ",".join(f"FaultInjectionTests.{name}" for name in names) + "\n")

    def test_the_list_in_the_testing_doc_is_what_the_script_finds(self):
        # 文档里那一块是给人看的；点名靠脚本。两边不一样就是有人给新的类装上（或者卸了）而没更新文档。
        with open(os.path.join(ROOT, "docs", "TESTING.md"), encoding="utf-8") as doc:
            lines = doc.read().split("\n")
        marks = [index for index, line in enumerate(lines) if "quiet-point-classes.py --names" in line]
        self.assertEqual(len(marks), 1, "docs/TESTING.md 里该有一处（只一处）说名单是这个脚本打出来的")
        opening = next(index for index in range(marks[0], len(lines)) if lines[index].startswith("```"))
        closing = next(index for index in range(opening + 1, len(lines)) if lines[index].startswith("```"))
        self.assertLess(opening - marks[0], 6, "名单那一块要紧跟在说明后面")
        self.assertEqual(
            lines[opening + 1:closing], finder.classes(ROOT)[0],
            "docs/TESTING.md「数着等」一节里的名单和 Tools/ci/quiet-point-classes.py --names 打出来的不一样")


if __name__ == "__main__":
    unittest.main()
