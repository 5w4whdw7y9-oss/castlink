"""Tools/ci/check-debug-arguments.py：调试启动参数只在调试构建里读、都写进文档。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import contextlib
import importlib.util
import io
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location(
    "check_debug_arguments", os.path.join(HERE, "..", "check-debug-arguments.py"))
checker = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(checker)


def swift(names, wrap="#if DEBUG\n{body}\n#endif\n"):
    body = "\n".join(f'    let a{index} = arguments.contains("{name}")' for index, name in enumerate(names))
    return wrap.format(body=body)


class DebugArgumentTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = self.directory.name
        os.makedirs(os.path.join(self.root, "App", "CastLinkApp"))
        os.makedirs(os.path.join(self.root, "docs"))
        self.names = [f"-CastLinkOption{index}" for index in range(31)]
        self.document(self.names)

    def source(self, name, text):
        with open(os.path.join(self.root, "App", "CastLinkApp", name), "w", encoding="utf-8") as out:
            out.write(text)

    def document(self, names):
        with open(os.path.join(self.root, "docs", "DEVELOPMENT.md"), "w", encoding="utf-8") as out:
            out.write("\n".join(f"| `{name}` | 干什么的 |" for name in names) + "\n")

    def check(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
            status = checker.main([self.root])
        return status, output.getvalue().splitlines()

    def test_read_inside_debug_and_documented_passes(self):
        self.source("Root.swift", swift(self.names))
        self.assertEqual(self.check(), (0, []))

    def test_an_argument_read_outside_debug_is_named_with_its_line(self):
        self.source("Root.swift", swift(self.names) + 'let leaked = arguments.contains("-CastLinkOption3")\n')
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertEqual(lines, ["App/CastLinkApp/Root.swift:34: error: 在 #if DEBUG 外面读了 -CastLinkOption3"])

    def test_the_else_branch_and_an_or_condition_do_not_count_as_debug_only(self):
        self.source("Root.swift", swift(self.names))
        self.source(
            "Other.swift",
            '#if DEBUG\n#else\nlet a = "-CastLinkOption1"\n#endif\n'
            '#if DEBUG || targetEnvironment(simulator)\nlet b = "-CastLinkOption2"\n#endif\n')
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertEqual(
            lines,
            [
                "App/CastLinkApp/Other.swift:3: error: 在 #if DEBUG 外面读了 -CastLinkOption1",
                "App/CastLinkApp/Other.swift:6: error: 在 #if DEBUG 外面读了 -CastLinkOption2",
            ])

    def test_nested_and_combined_conditions_count(self):
        self.source("Root.swift", swift(self.names))
        self.source(
            "Other.swift",
            '#if os(iOS)\n#if DEBUG && canImport(UIKit)\nlet a = "-CastLinkOption1"\n#endif\n#endif\n'
            '#if canImport(X)\nlet x = 1\n#elseif DEBUG\nlet b = "-CastLinkOption2"\n#endif\n')
        self.assertEqual(self.check(), (0, []))

    def test_a_comment_after_the_condition_is_not_part_of_it(self):
        self.source("Root.swift", swift(self.names))
        self.source(
            "Other.swift",
            '#if DEBUG  // 不是「DEBUG || 模拟器」\nlet a = "-CastLinkOption1"\n#endif\n'
            '#if os(iOS) // DEBUG\nlet b = "-CastLinkOption2"\n#endif\n')
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertEqual(lines, ["App/CastLinkApp/Other.swift:5: error: 在 #if DEBUG 外面读了 -CastLinkOption2"])

    def test_comment_lines_are_not_read(self):
        self.source("Root.swift", swift(self.names) + '// 以前这里读过 "-CastLinkGone"\n')
        self.assertEqual(self.check(), (0, []))

    def test_an_undocumented_argument_fails(self):
        self.source("Root.swift", swift(self.names + ["-CastLinkBrandNew"]))
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertEqual(lines, ["docs/DEVELOPMENT.md:1: error: -CastLinkBrandNew 没写进 docs/DEVELOPMENT.md 的启动参数表"])

    def test_documented_with_a_value_after_it_counts(self):
        self.source("Root.swift", swift(self.names + ["-CastLinkSize"]))
        with open(os.path.join(self.root, "docs", "DEVELOPMENT.md"), "a", encoding="utf-8") as out:
            out.write("| `-CastLinkSize 1280x720` | 尺寸 |\n")
        self.assertEqual(self.check(), (0, []))

    def test_finding_too_few_arguments_is_a_failure_not_a_pass(self):
        self.source("Root.swift", swift(self.names[:30]))
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertTrue(lines[0].startswith("App/CastLinkApp:1: error: 只认出 30 个调试启动参数"), lines)

    def test_unbalanced_conditionals_are_reported(self):
        self.source("Root.swift", swift(self.names) + "#if DEBUG\nlet open = 1\n")
        status, lines = self.check()
        self.assertEqual(status, 1)
        self.assertTrue(any("#if 没有收尾" in line for line in lines), lines)

if __name__ == "__main__":
    unittest.main()
