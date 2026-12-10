"""在 Mac 上跑的脚本：变量名后面不许紧跟中文、全角符号——要写成 `${名字}`。

Mac 自带的 bash 是 3.2，它把变量名后面紧跟着的非 ASCII 字节也算进名字里：`"退出码 $code）"` 在 Linux 上（bash 5）
没事，在 Mac 上读的是一个叫 `code）` 的变量——带着 `set -u` 的脚本当场以「unbound variable」退出，不带的打出
一个空的。这种行多半在报错的那一句里，平时走不到，出了事才走到，而那正是最需要这句话的时候（撞过一次；
后来又在 Mac 上三个脚本里查出来：装回旧版失败时要打的那两句、给人双击的取日志脚本失败时那一句）。
`bash -n` 查不出来，Linux 上跑也查不出来，所以按源码钉住。

管的是：`Tools/xcode/*.sh`、`Tools/ci/mac-*.sh`（名字带 mac- 的有几个其实在 Linux 上跑，一并照这个写，
省得分）。注释行、引号括着结束词的 here-doc（`<< 'PY'`，里面是别的语言，bash 不展开）不算。
跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import glob
import os
import re
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
NAME_THEN_WIDE = re.compile(r"\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7F]")
QUOTED_HEREDOC = re.compile(r"<<-?\s*'([A-Za-z_]+)'")


def offences(text):
    """这段脚本里「变量名后面紧跟非 ASCII 字符」的行：[(行号, 那一行)]。"""
    found = []
    until = None
    for number, line in enumerate(text.split("\n"), 1):
        stripped = line.strip()
        if until is not None:
            if stripped == until:
                until = None
            continue
        # 注释行先跳过：注释里举的 `<< 'PY'` 不是真的 here-doc，不能因为它把后面的行都放过去。
        if stripped.startswith("#"):
            continue
        opened = QUOTED_HEREDOC.search(line)
        if opened:
            until = opened.group(1)
        if NAME_THEN_WIDE.search(line):
            found.append((number, stripped))
    return found


class MacScriptsTests(unittest.TestCase):
    def test_the_scan_tells_the_two_spellings_apart(self):
        self.assertEqual(offences('echo "没取成（退出码 $code）。"'), [(1, 'echo "没取成（退出码 $code）。"')])
        self.assertEqual(offences('echo "日志 $log）"\necho "第 $n 遍"'), [(1, 'echo "日志 $log）"')])
        for fine in (
            'echo "没取成（退出码 ${code}）。"',
            'echo "第 $n 遍，负载 $(uptime)，共 ${total}个"',
            '# 注释里写 $code）不算',
            "python3 - << 'PY'\nprint('$name，这是 Python')\nPY\necho \"$after 好\"",
            'echo "$a/$b.$c-$d $e"',
        ):
            self.assertEqual(offences(fine), [], fine)
        # 注释里举的 here-doc 不算数：它后面的行照常查。
        self.assertEqual(offences("# 用法见下：python3 - << 'PY'\necho \"$after，好\""), [(2, 'echo "$after，好"')])
        # here-doc 收了尾之后照常查。
        self.assertEqual(
            offences("python3 - << 'PY'\nprint('$name，')\nPY\necho \"$after，好\""), [(4, 'echo "$after，好"')])

    def test_scripts_that_run_on_the_mac_never_put_a_wide_character_right_after_a_name(self):
        scripts = sorted(
            glob.glob(os.path.join(ROOT, "Tools", "xcode", "*.sh"))
            + glob.glob(os.path.join(ROOT, "Tools", "ci", "mac-*.sh")))
        self.assertGreater(len(scripts), 10, "一个脚本都没找到的话，这一条什么都没查")
        problems = []
        for path in scripts:
            with open(path, encoding="utf-8") as handle:
                for number, line in offences(handle.read()):
                    problems.append("%s:%d: %s" % (os.path.relpath(path, ROOT), number, line[:120]))
        self.assertEqual(problems, [], "变量名后面紧跟着中文 / 全角符号，Mac 的 bash 会读错名字，写成 ${名字}：\n" + "\n".join(problems))


if __name__ == "__main__":
    unittest.main()
