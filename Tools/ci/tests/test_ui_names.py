"""Tools/ci/ui-names.py：界面文字里不出现名单上的名字；环境变量给了另一份名单的路径，就两份一起查。

拿一棵临时的小树走：脚本抄进去，名单是用例自己编的，`Sources/AppUI` 下放一个带字符串的 Swift 文件。

    python3 -m unittest discover -s Tools/ci/tests
"""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[1]
EXTRA = "CASTLINK_UI_NAMES_EXTRA"


class UINamesTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name) / "tree"
        (self.root / "Tools/ci").mkdir(parents=True)
        (self.root / "Sources/AppUI").mkdir(parents=True)
        # 界面的源码在两处；另一处放一个没有名字的文件（哪一处扫不到文件都算不过，见最后几条）。
        (self.root / "App/CastLinkApp").mkdir(parents=True)
        (self.root / "App/CastLinkApp/Main.swift").write_text('let name = "主入口"\n', encoding="utf-8")
        shutil.copy(CI / "ui-names.py", self.root / "Tools/ci/ui-names.py")
        (self.root / "Tools/ci/ui-names.txt").write_text("# 仓库里的那一份\nAlphaCast\n甲牌\n", encoding="utf-8")
        # 另一份：不在树里。里面和仓库那一份重的名字不重复算。
        self.other = Path(self.directory.name) / "other-names.txt"
        self.other.write_text("# 自己另查的\nBetaCar\n  乙型  \n\nAlphaCast\n", encoding="utf-8")

    def screen(self, *lines):
        (self.root / "Sources/AppUI/Screen.swift").write_text(
            "struct Screen {\n" + "".join(line + "\n" for line in lines) + "}\n", encoding="utf-8")

    def check(self, other=None):
        env = {key: value for key, value in os.environ.items() if key != EXTRA}
        if other is not None:
            env[EXTRA] = str(other)
        done = subprocess.run(
            [sys.executable, str(self.root / "Tools/ci/ui-names.py")], capture_output=True, text=True, env=env,
            check=False)
        return done.returncode, done.stdout.splitlines(), done.stderr

    def test_a_name_on_the_list_is_reported_with_its_file_and_line(self):
        self.screen('    let title = "车机"', '    let hint = "连接 AlphaCast 车机"')
        code, found, summary = self.check()
        self.assertEqual(code, 1, found)
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("Sources/AppUI/Screen.swift:3: error: "), found[0])
        self.assertIn("「AlphaCast」", found[0])
        self.assertIn("查了 2 个文件，1 处", summary)

    def test_latin_names_match_as_whole_words_in_any_case_and_chinese_ones_anywhere(self):
        self.screen('    let a = "alphacast 2"', '    let b = "AlphaCasting"', '    let c = "选甲牌的车"')
        code, found, _ = self.check()
        self.assertEqual(code, 1, found)
        self.assertEqual([line.split(":")[1] for line in found], ["2", "4"], found)

    def test_identifiers_and_comment_lines_are_not_interface_text(self):
        self.screen('    let id = "alphacast.reverse"', '    // 说明里写 "AlphaCast" 不算', '    let service = "_AlphaCast._tcp"')
        code, found, _ = self.check()
        self.assertEqual((code, found), (0, []))

    def test_names_only_on_the_other_list_pass_when_it_is_not_given(self):
        self.screen('    let a = "BetaCar 的屏"', '    let b = "乙型"')
        self.assertEqual(self.check()[:2], (0, []))
        self.assertEqual(self.check(other="")[:2], (0, []), "给的是空的也当没给")

    def test_the_other_list_is_checked_too_when_its_path_is_given(self):
        self.screen('    let a = "BetaCar 的屏"', '    let b = "乙型"', '    let c = "AlphaCast"')
        code, found, summary = self.check(other=self.other)
        self.assertEqual(code, 1, found)
        self.assertEqual(len(found), 3, found)
        self.assertIn("「BetaCar」", found[0])
        self.assertIn("「乙型」", found[1], "名字前后的空白不算在名字里")
        self.assertIn("「AlphaCast」", found[2])
        self.assertIn("另带额外名单里的 2 个名字", summary, "两份里都有的那一个不重复算")

    def test_a_path_that_cannot_be_read_is_an_error_and_not_a_pass(self):
        self.screen('    let title = "车机"')
        code, found, said = self.check(other=Path(self.directory.name) / "no-such-list.txt")
        self.assertEqual((code, found), (2, []))
        self.assertIn(EXTRA + ": error: ", said, "门禁按「: error:」数问题，这一句要数得到")

    def test_text_inside_a_multi_line_string_is_checked_line_by_line(self):
        # 原来按一行里的一对引号认字符串：三个引号的多行字符串里面那几行没有引号，整段都不查。
        self.screen('    let help = """', "        第一行没有名字", "        连接 AlphaCast 车机", '        """', '    let after = "车机"')
        code, found, _ = self.check()
        self.assertEqual(code, 1, found)
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("Sources/AppUI/Screen.swift:4: error: "), found[0])
        self.assertIn("「AlphaCast」", found[0])

    def test_inside_a_multi_line_string_a_line_that_looks_like_a_comment_is_still_text(self):
        self.screen('    let help = """', "        // 选甲牌的车", '        """')
        code, found, _ = self.check()
        self.assertEqual(code, 1, found)
        self.assertTrue(found[0].startswith("Sources/AppUI/Screen.swift:3: error: "), found[0])

    def test_code_around_a_multi_line_string_is_read_as_usual(self):
        self.screen(
            '    let a = text("AlphaCast", """', "        没有名字", '        """) + "BetaCar 不在这份名单上" + "甲牌"',
            '    // 说明里写 "AlphaCast" 不算', '    let b = "alphacast 2"')
        code, found, _ = self.check()
        self.assertEqual(code, 1, found)
        self.assertEqual([line.split(":")[1] for line in found], ["2", "4", "6"], found)

    def test_a_multi_line_string_without_names_passes(self):
        self.screen('    let help = """', "        先连车机的热点，", "        再回到这里。", '        """')
        self.assertEqual(self.check()[:2], (0, []))

    def test_it_does_not_pass_when_no_swift_file_is_found_where_the_interface_lives(self):
        # 目录挪了、改了名：一个文件都扫不到，原来报「查了 0 个文件，0 处」、退出码 0。
        self.screen('    let title = "车机"')
        self.assertEqual(self.check()[:2], (0, []))
        (self.root / "Sources/AppUI/Screen.swift").rename(self.root / "Sources/Screen.swift")
        code, found, _ = self.check()
        self.assertEqual(code, 1, found)
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("Sources/AppUI:1: error: "), found[0])

    def test_nor_when_it_is_the_other_place_that_has_none(self):
        self.screen('    let title = "车机"')
        (self.root / "App/CastLinkApp/Main.swift").unlink()
        code, found, _ = self.check()
        self.assertEqual(code, 1, found)
        self.assertTrue(found[0].startswith("App:1: error: "), found[0])

    def test_the_list_in_this_repository_is_readable_and_the_tree_passes_it(self):
        env = {key: value for key, value in os.environ.items() if key != EXTRA}
        done = subprocess.run(
            [sys.executable, str(CI / "ui-names.py")], capture_output=True, text=True, env=env, check=False)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_the_protocol_name_shown_in_settings_is_not_listed_and_the_other_names_still_are(self):
        # 设置的「投屏协议」一栏用 EasyConn 作第一种协议的名字；另一种车机协议只写简写，全名照旧拦。
        shutil.copy(CI / "ui-names.txt", self.root / "Tools/ci/ui-names.txt")
        self.screen('    let a = "EasyConn"', '    let b = "CarLife 车机"', '    let c = "亿连车机"', '    let d = "carplay 界面"')
        code, found, _ = self.check()
        self.assertEqual(code, 1, found)
        self.assertEqual([line.split(":")[1] for line in found], ["3", "4", "5"], found)


if __name__ == "__main__":
    unittest.main()
