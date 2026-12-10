#!/usr/bin/env python3
"""界面文字里不出现第三方名称，名单在同目录的 ui-names.txt。

扫 Sources/AppUI 与 App/ 下 Swift 源码里的字符串字面量（单行的、三个引号的多行的都看；跳过注释行），以及 App/ 下
Info.plist 与 .strings 的值。那两处里哪一处一个 Swift 文件都扫不到，算不过——目录挪了的话这一条等于什么都没查。
展示层的文案由 CastCopyTests 扫，原型页由 mockups/check.mjs 扫，三处读同一份名单。
代码标识符形状的字面量（全小写、点分，如 easyconn.reverse）和系统查找车机用的服务类型（如 _EasyConn._tcp，
技术上必须原样填）不算界面文字。

另有名字要查的：照 ui-names.txt 的写法另写一份，路径给环境变量 CASTLINK_UI_NAMES_EXTRA，两份一起查
（那一份不必在仓库里）。给了路径却读不了，退出码 2——不当成没给。

每发现一处打一行「文件:行: error: …」（gate.sh 按这个格式数问题），有发现时退出码为 1。
"""

import os
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
EXTRA = "CASTLINK_UI_NAMES_EXTRA"


def read_names(path):
    return [
        line.strip()
        for line in path.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


NAMES = read_names(ROOT / "Tools/ci/ui-names.txt")
EXTRA_NAMES = []
if os.environ.get(EXTRA):
    try:
        EXTRA_NAMES = [name for name in read_names(pathlib.Path(os.environ[EXTRA])) if name not in NAMES]
    except (OSError, UnicodeDecodeError) as problem:
        print(f"{EXTRA}: error: 额外的名单读不了（{problem}）", file=sys.stderr)
        sys.exit(2)
    NAMES = NAMES + EXTRA_NAMES
IDENTIFIER = re.compile(r"^[a-z0-9._:\-]+$")
SERVICE_TYPE = re.compile(r"^_[A-Za-z0-9\-]+\._(tcp|udp)$")
SWIFT_LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
TRIPLE = '"""'
# 界面的 Swift 源码在这两处。哪一处一个文件都扫不到，这一条在那里就什么都没查（目录挪了、改了名）：不算过。
SWIFT_ROOTS = ["Sources/AppUI", "App"]
PLIST_STRING = re.compile(r"<string>(.*?)</string>")
STRINGS_VALUE = re.compile(r'^\s*"(?:[^"\\]|\\.)*"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;')


def pattern(name):
    if re.search(r"[A-Za-z]", name):
        return re.compile(r"(?<![A-Za-z])" + re.escape(name) + r"(?![A-Za-z])", re.IGNORECASE)
    return re.compile(re.escape(name))


PATTERNS = [(name, pattern(name)) for name in NAMES]


def swift_texts(lines):
    """Swift 源码里的字符串：单行的，一对引号之间的字；三个引号的多行字符串，里面一行算一段字。注释行不看。"""
    inside = False  # 这一行是不是在一段多行字符串里
    for number, line in enumerate(lines, 1):
        rest = line
        if inside:
            end = rest.find(TRIPLE)
            if end < 0:
                yield number, rest.strip()
                continue
            inside = False
            rest = rest[end + len(TRIPLE):]
        elif rest.lstrip().startswith("//"):
            continue
        # 这一行里（或者多行字符串收尾之后剩下的那一截里）单行的字符串；碰到三个引号，就是又开了一段多行的。
        while True:
            start = rest.find(TRIPLE)
            for match in SWIFT_LITERAL.finditer(rest if start < 0 else rest[:start]):
                yield number, match.group(1)
            if start < 0:
                break
            end = rest.find(TRIPLE, start + len(TRIPLE))
            if end < 0:
                inside = True
                break
            # 同一行里开了又收：中间那一截也当字看。
            yield number, rest[start + len(TRIPLE):end]
            rest = rest[end + len(TRIPLE):]


def plist_texts(lines):
    for number, line in enumerate(lines, 1):
        for match in PLIST_STRING.finditer(line):
            yield number, match.group(1)


def strings_texts(lines):
    for number, line in enumerate(lines, 1):
        match = STRINGS_VALUE.match(line)
        if match:
            yield number, match.group(1)


def swift_files(root):
    return sorted(ROOT.glob(f"{root}/**/*.swift"))


def files():
    for root in SWIFT_ROOTS:
        for path in swift_files(root):
            yield path, swift_texts
    for path in sorted(ROOT.glob("App/**/Info.plist")):
        yield path, plist_texts
    for path in sorted(ROOT.glob("App/**/*.strings")):
        yield path, strings_texts


def main():
    checked = hits = 0
    for root in SWIFT_ROOTS:
        if not swift_files(root):
            hits += 1
            print(
                f"{root}:1: error: {root} 下一个 Swift 文件都没扫到：界面文字这一条在这里什么都没查"
                "（目录挪了的话，改 Tools/ci/ui-names.py 里扫的地方）")
    for path, texts in files():
        checked += 1
        lines = path.read_text(encoding="utf-8").splitlines()
        for number, text in texts(lines):
            if IDENTIFIER.match(text) or SERVICE_TYPE.match(text):
                continue
            for name, regex in PATTERNS:
                if regex.search(text):
                    hits += 1
                    print(f"{path.relative_to(ROOT)}:{number}: error: 界面文字里出现第三方名称「{name}」：{text}")
    extra = f"（另带额外名单里的 {len(EXTRA_NAMES)} 个名字）" if os.environ.get(EXTRA) else ""
    print(f"界面第三方名称：查了 {checked} 个文件，{hits} 处{extra}", file=sys.stderr)
    return 1 if hits else 0


if __name__ == "__main__":
    sys.exit(main())
