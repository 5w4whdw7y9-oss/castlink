#!/usr/bin/env python3
"""装了 `QuietPoint`（数着等「都停下来了」）的用例类有哪些：从用例源码里认，不靠谁记着一张名单。

用法（在工作树的根目录里）：
  Tools/ci/quiet-point-classes.py            打一行，逗号隔开，直接当测试进程的参数：
                                             FaultInjectionTests.甲,FaultInjectionTests.乙,…
  Tools/ci/quiet-point-classes.py --names    一行一个类名

关闭 QuietPoint、退回轮询等待的验证轮次拿它点名——这几个类平时都装着，原来的轮询等待路径只有这一遍走：
  CASTLINK_QUIET_POINT=0 .build/out/Products/Debug-linux-x86_64/FaultInjectionTests-test-runner \\
      "$(Tools/ci/quiet-point-classes.py)"

认法：Tests/FaultInjectionTests 下每个源文件里，写着 `QuietPoint.shared.install()` 的那一行往上最近的一个
`class 名字: XCTestCase`。`QuietPointTests` 不算：它验的是 QuietPoint 自己，关了开关它没有可验的。

认不清就退出码 1、把认不清的地方打到标准错误，一个类名都不打（宁可那一遍起不来，也不要它少跑几个类还显示过了）：
那一行上面没有用例类；认到的类自己一条 `func test…` 都没有（装在共用的基类里的话就是这样——那时这个认法
不够用了，要改这里）；一个类都没认到。
"""

import os
import re
import sys

BUNDLE = "FaultInjectionTests"
INSTALL = "QuietPoint.shared.install()"
ITSELF = "QuietPointTests"
TEST_CLASS = re.compile(r"^\s*(?:final\s+)?class\s+([A-Za-z0-9_]+)\s*:[^{]*\bXCTestCase\b")
TEST = re.compile(r"^\s*func\s+test[A-Za-z0-9_]*\s*\(")


def classes(root):
    """（装着它的用例类名，排好序；认不清的地方，一处一句）。"""
    directory = os.path.join(root, "Tests", BUNDLE)
    found = set()
    unclear = []
    for name in sorted(os.listdir(directory)):
        if not name.endswith(".swift"):
            continue
        with open(os.path.join(directory, name), encoding="utf-8") as source:
            lines = source.read().split("\n")
        current = None
        tests = {}
        installing = {}
        for index, line in enumerate(lines):
            code = line.split("//")[0]
            declared = TEST_CLASS.match(code)
            if declared:
                current = declared.group(1)
                tests.setdefault(current, 0)
            elif current and TEST.match(code):
                tests[current] += 1
            if INSTALL in code:
                if current is None:
                    unclear.append(f"{name}:{index + 1}：这一行上面没有用例类（class 名字: XCTestCase）")
                else:
                    installing.setdefault(current, index + 1)
        for owner, line_number in installing.items():
            if owner == ITSELF:
                continue
            if tests[owner] == 0:
                unclear.append(f"{name}:{line_number}：{owner} 自己一条 func test… 都没有（是别的类的基类？）")
            else:
                found.add(owner)
    if not found and not unclear:
        unclear.append(f"Tests/{BUNDLE} 下一个装 QuietPoint 的用例类都没认到")
    return sorted(found), unclear


def main(arguments, root=None):
    names_only = arguments == ["--names"]
    if arguments and not names_only:
        sys.stderr.write(__doc__)
        return 2
    if root is None:
        root = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
    found, unclear = classes(root)
    if unclear:
        for line in unclear:
            sys.stderr.write(f"quiet-point-classes：{line}\n")
        return 1
    if names_only:
        print("\n".join(found))
    else:
        print(",".join(f"{BUNDLE}.{name}" for name in found))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
