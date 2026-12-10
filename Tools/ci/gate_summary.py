#!/usr/bin/env python3
"""门禁结果那一行里的数：从测试日志里数出来（Tools/ci/gate.sh 用）。

用法：gate_summary.py <测试日志> [--bundles 甲,乙,… | --listed <文件>] [--empty <名单> --platform <平台>]

头一行是「N 过 / N 败 / N 跳过（N 个测试包）」，后面每行一件要说的事：
  败：<用例>                 有断言不过的用例（最多列 20 条）
  崩：<测试进程>（信号 N）     测试进程被信号结束
  没跑完：<用例>              开始了没有结束（最多列 5 条）
  测试包没跑：<包>            给了 --bundles 才有的四样：要跑的包逐个对。这一个没起到
  测试包没报总数：<包>         起了，没打出总数就结束了（什么都没跑就退出、跑到半路退出了）
  测试包一条用例都没有：<包>    报的总数是 0。确实该是空的（用例整个被条件编译掉）写在 --empty 给的名单里，
                            一行「测试包<TAB>平台<TAB>为什么」，只认 --platform 给的那个平台的行
  名单过期：<包>…             名单上写着它在这个平台上一条都没有，这一遍却跑出了用例
  测试包列不出用例：<包>       给了 --listed 才有的两样（全量那一遍：日志里没有包名，拿逐个只列不跑问出来的
  各包的总数对不上：…          「包名 → 该有几条」对）。一条都没有的包、名单过期照样按名字报
  空包：<包>                 名单上的包，这一遍确实一条都没有。不算红——门禁把它写进那一行（这个包要在别的平台上过）
  卡住：<用例>——在等：<什么>   用例停在一处没有时限的等待上、所有任务都不动，测试进程自动打印现场并结束。
                            「在等」取现场里登记着的头一处等待（StallWatch）；
                            一处都没登记的写「没有登记着的等待」，要看日志里那一段最近的几笔
  跳过：<用例>               这一遍跳过了的（最多列 20 条）。不算红——头一行只有个数，哪几条在这里：该跑的
                            悄悄变成跳过，个数里看不出是谁（会跳过的写法另有登记，Tools/ci/skips-baseline.txt）
  台子兜底：<用例>（N 次）     这条用例等一个被取消的任务收尾时未推进虚拟时钟，假链路以 3 秒真实宽限期兜底结束，
                            不计失败
"""

import argparse
import collections
import re
import sys

# 假链路兜底时往标准错误打的那一行的开头，和 Sources/Simulation/FaultInjectingFabric.swift 里的
# `frozenClockNotice` 是同一句（Tools/ci/tests/test_gate_summary.py 盯着两边一样）。
NOTICE = "[假链路] 没人拨钟"
BACKSTOP = "台子兜底："
# 测试进程认定自己卡住时往标准错误打的那一段的开头，和 Sources/Simulation/StallWatch.swift 里的是同一句
# （同样有用例盯着两边一样）。
SCENE = "【卡住现场】"
SCENE_END = "【卡住现场完】"
WAITING = re.compile(r"秒前起：(.+)")
SKIPPED = "跳过："
EMPTY = "空包："

STARTED = re.compile(r"Test Case '(.+)' started")
ENDED = re.compile(r"Test Case '(.+)' (passed|failed|skipped)")
CRASHED = re.compile(r"Process '.*/([^/']+)' exited with unexpected signal code (\d+)")
# 一个测试包起之前，跑测试的脚本打的那一句（Tools/ci/test-with-timeout.sh --bundles；有用例盯着两边一样）。
BUNDLE_BEGAN = re.compile(r"^== 测试包 (\S+)：开始")
ALL_TESTS_ENDED = re.compile(r"Test Suite 'All tests' (passed|failed)")
EXECUTED = re.compile(r"Executed (\d+) tests?")
# 总数那一行平常紧跟在「All tests」收尾那一行后面。被测的代码正好在这当口往外打了一行的话会隔开：往下多看几行。
LOOKAHEAD = 5
EMPTY_LIST = "Tools/ci/empty-bundles.txt"


def bundle_totals(lines):
    """各测试包报的总数 [(包名, 条数)]，和日志里起过的包名。

    包名是它前面最近的那句「== 测试包 X：开始」；全量那一遍（`swift test` 自己起各个包）没有这一句，包名是 None。
    """
    totals, began, current = [], [], None
    for index, line in enumerate(lines):
        marker = BUNDLE_BEGAN.match(line)
        if marker:
            current = marker.group(1)
            began.append(current)
        elif ALL_TESTS_ENDED.search(line):
            for later in lines[index + 1:index + 1 + LOOKAHEAD]:
                found = EXECUTED.search(later)
                if found:
                    totals.append((current, int(found.group(1))))
                    break
                if later.startswith("Test Suite") or BUNDLE_BEGAN.match(later):
                    break
    return totals, began


def bundle_problems(totals, began, expected, allowed_empty):
    """要跑的测试包逐个对：起了没有、报了总数没有、是不是一条用例都没有。每件要说的事一行。

    原来只数「报了总数的包」，不拿它和「要跑的包」对：一个测试进程什么都没跑就正常退出、或者跑到两条用例之间
    退出了，门禁照过。一条用例都没有的包同理；确实该是空的（用例整个被条件编译掉）明着写在名单里，名单上的
    包跑出了用例也要说——名单过期了。
    """
    executed = {}
    for name, count in totals:
        executed[name] = executed.get(name, 0) + count
    out = []
    for name in expected:
        if name not in began:
            out.append(f"测试包没跑：{name}（没起到它）")
        elif name not in executed:
            out.append(f"测试包没报总数：{name}（起了，没打出总数就结束了）")
        elif executed[name] == 0 and name not in allowed_empty:
            out.append(f"测试包一条用例都没有：{name}（真该是空的，写进 {EMPTY_LIST}）")
        elif executed[name] > 0 and name in allowed_empty:
            out.append(f"名单过期：{name} 跑了 {executed[name]} 条用例，{EMPTY_LIST} 里却写着它在这个平台上一条都没有——把那一行去掉")
        elif executed[name] == 0:
            out.append(f"{EMPTY}{name}")
    return out


def read_listed(path):
    """逐个只列不跑问出来的「测试包<TAB>条数」（Tools/ci/gate.sh 全量那一遍做的）；没列出来的那一格是 `?`。"""
    listed = {}
    with open(path, encoding="utf-8") as file:
        for line in file.read().splitlines():
            name, _, count = line.partition("\t")
            if name.strip():
                listed[name.strip()] = int(count) if count.strip().isdigit() else None
    return listed


def listed_problems(totals, listed, allowed_empty):
    """全量那一遍：`swift test` 的输出里没有包名，按名字对不了。拿逐个列出来的「包名 → 该有几条」对两样：

    - 列出来一条都没有的包，必须正好是名单上这个平台的那几个（按名字）；
    - 各包报的总数和列出来的条数是同一组数（排好序一模一样）：少报一个包、哪个包少跑了几条，都对不上。
      两个包正好互换了条数的看不出来。
    """
    out = []
    for name, count in sorted(listed.items()):
        if count is None:
            out.append(f"测试包列不出用例：{name}（没有它的测试程序，或者只列不跑那一下没成）")
        elif count == 0 and name not in allowed_empty:
            out.append(f"测试包一条用例都没有：{name}（真该是空的，写进 {EMPTY_LIST}）")
        elif count > 0 and name in allowed_empty:
            out.append(f"名单过期：{name} 列出了 {count} 条用例，{EMPTY_LIST} 里却写着它在这个平台上一条都没有——把那一行去掉")
        elif count == 0:
            out.append(f"{EMPTY}{name}")
    reported = collections.Counter(count for _, count in totals)
    expected = collections.Counter(count for count in listed.values() if count is not None)
    if reported != expected:
        parts = []
        for count in sorted((expected - reported)):
            names = "、".join(sorted(name for name, listed_count in listed.items() if listed_count == count))
            parts.append(f"该有一个 {count} 条的没报（{names}）")
        for count in sorted((reported - expected)):
            parts.append(f"报出来一个 {count} 条的对不上号")
        out.append(
            f"各包的总数对不上：{'；'.join(parts)}。报了总数的 {sum(reported.values())} 个包，"
            f"逐个列出来的 {sum(expected.values())} 个")
    return out


def read_allowed_empty(path, platform):
    """名单里这个平台上许它一条用例都没有的测试包。一行「测试包<TAB>平台<TAB>为什么」，`#` 开头的是说明。"""
    names = set()
    with open(path, encoding="utf-8") as file:
        for line in file.read().splitlines():
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            fields = [field.strip() for field in line.split("\t")]
            if len(fields) < 3 or not all(fields[:3]):
                sys.exit(f"{path} 里这一行读不懂（要「测试包<TAB>平台<TAB>为什么」）：{line[:120]}")
            if fields[1] == platform:
                names.add(fields[0])
    return names


def summarise(lines, expected=None, allowed_empty=(), listed=None):
    totals, began = bundle_totals(lines)
    total = sum(count for _, count in totals)
    bundles = len(totals)
    skipped = [m.group(1) for m in (ENDED.match(line) for line in lines) if m and m.group(2) == "skipped"]
    started = [m.group(1) for m in (STARTED.match(line) for line in lines) if m]
    ended = {m.group(1) for m in (ENDED.match(line) for line in lines) if m}
    failed = sorted({m.group(1) for m in (ENDED.match(line) for line in lines) if m and m.group(2) == "failed"})
    unfinished = [name for name in started if name not in ended]
    crashes = [(m.group(1), m.group(2)) for m in (CRASHED.search(line) for line in lines) if m]

    # 兜底的那一行、卡住的那一段落在哪条用例里：它前面最近一条「开始了」的用例。
    running = None
    backstops = {}
    stalls = []
    for index, line in enumerate(lines):
        begun = STARTED.match(line)
        if begun:
            running = begun.group(1)
        elif NOTICE in line:
            name = running or "（不在哪条用例里）"
            backstops[name] = backstops.get(name, 0) + 1
        elif SCENE in line:
            # 现场里登记着的头一处等待（最早开始的那一处）。
            waiting = None
            for later in lines[index + 1:index + 60]:
                if SCENE_END in later:
                    break
                found = WAITING.search(later)
                if found:
                    waiting = found.group(1).strip()
                    break
            stalls.append((running or "（不在哪条用例里）", waiting or "没有登记着的等待（看日志里那一段最近的几笔）"))

    # 「败」数的是用例条数（一条用例里几处断言不过，测试框架会记成几次失败）。「过」里不含跳过的：测试框架的
    # 「Executed N tests」把跳过的也数在内，跳过的没有验任何东西。
    passed = total - len(failed) - len(skipped)
    out = [f"{passed} 过 / {len(failed)} 败 / {len(skipped)} 跳过（{bundles} 个测试包）"]
    out += [f"败：{name}" for name in failed[:20]]
    out += [f"崩：{name}（信号 {signal}）" for name, signal in crashes]
    out += [f"没跑完：{name}" for name in unfinished[:5]]
    if expected is not None:
        out += bundle_problems(totals, began, expected, allowed_empty)
    if listed is not None:
        out += listed_problems(totals, listed, set(allowed_empty))
    out += [f"卡住：{name}——在等：{waiting}" for name, waiting in stalls]
    out += [f"{SKIPPED}{name}" for name in skipped[:20]]
    out += [f"{BACKSTOP}{name}（{count} 次）" for name, count in sorted(backstops.items())]
    return out


def main(arguments):
    parser = argparse.ArgumentParser(description="从测试日志里数出门禁结果那一行里的数")
    parser.add_argument("log", help="测试日志")
    parser.add_argument("--bundles", help="这一遍要跑的测试包（逗号隔开）：给了就按名字逐个对")
    parser.add_argument("--listed", help="逐个只列不跑问出来的「测试包<TAB>条数」（全量那一遍）：给了就照它对")
    parser.add_argument("--empty", help=f"许它一条用例都没有的测试包的名单（{EMPTY_LIST}）")
    parser.add_argument("--platform", help="名单里看哪个平台的行（`uname -s` 的说法）")
    options = parser.parse_args(arguments)
    expected = [name for name in options.bundles.split(",") if name] if options.bundles is not None else None
    listed = read_listed(options.listed) if options.listed else None
    allowed_empty = read_allowed_empty(options.empty, options.platform) if options.empty else set()
    with open(options.log, errors="replace") as log:
        lines = log.read().splitlines()
    print("\n".join(summarise(lines, expected, allowed_empty, listed)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
