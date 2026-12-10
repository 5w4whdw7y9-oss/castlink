#!/usr/bin/env python3
"""调试用的启动参数（`-CastLink…`）只在调试构建里认，而且每一个都写在文档里。

组合根（App/CastLinkApp）只在 Mac 上编，所以按源码查：
1. 扫 App/CastLinkApp/*.swift 非注释行里的 `"-CastLink…"`；
2. 读它的那一行外面套着的条件编译里，至少有一层是「条件里有 DEBUG、没有 `||`」（`#else` 那一段不算）——
   发布构建里没有这些代码；
3. 认出来的要超过 30 个（一个都没认出来的话，这一条什么都没查）；
4. 每一个都在 docs/DEVELOPMENT.md 的启动参数表里：以 `` `-参数` `` 或者 `` `-参数 `` 开头出现。

谁把一个参数挪到 `#if DEBUG` 外面、或者加了参数没写文档，这里就不过。Linux 的门禁（Tools/ci/gate.sh）和 Mac 上
的 `AppPackagingTests.testEveryDebugLaunchArgumentIsReadOnlyInDebugBuildsAndIsDocumented` 用的是这同一份。

用法：python3 Tools/ci/check-debug-arguments.py [仓库根目录]
每发现一处打一行「文件:行: error: …」（gate.sh 按这个格式数问题），有发现时退出码为 1。
"""
import os
import re
import sys

ARGUMENT = re.compile(r'"(-CastLink[A-Za-z0-9]+)"')
MINIMUM = 30


def scan(text, name):
    """一个文件里读到的参数和不对的地方：返回（参数集合，[(行号, 说法)]）。"""
    found, problems = set(), []
    # 条件编译一层一层记着：这一层是不是「只在 DEBUG 里」。
    debug_only = []
    for number, line in enumerate(text.split("\n"), 1):
        trimmed = line.strip()
        if trimmed.startswith("#if ") or trimmed.startswith("#elseif "):
            # 条件只看行尾注释之前的：注释里写了「||」不算条件里有「或」。
            condition = trimmed[trimmed.index(" "):].split("//", 1)[0]
            terms = [term.strip() for term in condition.split("&&")]
            if trimmed.startswith("#elseif ") and debug_only:
                debug_only.pop()
            debug_only.append("DEBUG" in terms and "||" not in condition)
        elif trimmed.startswith("#else"):
            if debug_only:
                debug_only[-1] = False
            else:
                problems.append((number, "#else 没有对上的 #if"))
        elif trimmed.startswith("#endif"):
            if debug_only:
                debug_only.pop()
            else:
                problems.append((number, "#endif 没有对上的 #if"))
        if trimmed.startswith("//"):
            continue
        for argument in ARGUMENT.findall(line):
            found.add(argument)
            if not any(debug_only):
                problems.append((number, f"在 #if DEBUG 外面读了 {argument}"))
    if debug_only:
        problems.append((len(text.split("\n")), "#if 没有收尾"))
    return found, problems


def main(arguments):
    root = arguments[0] if arguments else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
    directory = os.path.join(root, "App", "CastLinkApp")
    try:
        names = sorted(name for name in os.listdir(directory) if name.endswith(".swift"))
        with open(os.path.join(root, "docs", "DEVELOPMENT.md"), encoding="utf-8") as file:
            documented = file.read()
    except OSError as error:
        print(f"调试启动参数：读不了（{error}）", file=sys.stderr)
        return 2
    found, hits = set(), 0
    for name in names:
        with open(os.path.join(directory, name), encoding="utf-8") as file:
            arguments_here, problems = scan(file.read(), name)
        found |= arguments_here
        for number, what in problems:
            hits += 1
            print(f"App/CastLinkApp/{name}:{number}: error: {what}")
    if len(found) <= MINIMUM:
        hits += 1
        print(f"App/CastLinkApp:1: error: 只认出 {len(found)} 个调试启动参数（应当超过 {MINIMUM} 个）：这一条多半什么都没查到")
    for argument in sorted(found):
        if f"`{argument}`" not in documented and f"`{argument} " not in documented:
            hits += 1
            print(f"docs/DEVELOPMENT.md:1: error: {argument} 没写进 docs/DEVELOPMENT.md 的启动参数表")
    print(f"调试启动参数：认出 {len(found)} 个，{hits} 处不对", file=sys.stderr)
    return 1 if hits else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
