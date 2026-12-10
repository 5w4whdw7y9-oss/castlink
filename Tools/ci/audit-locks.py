#!/usr/bin/env python3
"""粗筛「持锁时进了并发运行时」的地方。

用法：python3 Tools/ci/audit-locks.py Sources Tests App
      python3 Tools/ci/audit-locks.py Sources Tests App --baseline Tools/ci/locks-baseline.txt
      python3 Tools/ci/audit-locks.py Sources Tests App --write-baseline Tools/ci/locks-baseline.txt

列出 `withLock { … }` 闭包里、`x.lock()` 到 `x.unlock()` 之间、以及名字以 `Locked` 结尾的函数
（本仓库的写法：调用方持锁的辅助函数）体内出现的：resume / yield / finish / cancel / 起任务。

为什么要看：取消回调（withTaskCancellationHandler 的 onCancel、AsyncStream 的 onCancel / onTermination）
是握着被取消任务的状态锁跑的；叫醒续体、往流里送东西也要拿任务的状态锁。一把锁要是既会被取消回调拿、
又有人握着它做上面这些事，两个线程就可能因锁获取顺序相反发生互锁。

这只是粗筛：
- 只认字面上写在持锁区间里的调用。隔了一层函数的，名字以 `Locked` 结尾的认得，别的要人去看——
  所以「调用方须持锁」的辅助函数一律用这个后缀。
- 列出来的不都是问题：`cancel()` 可能只是撤定时器；那把锁可能没有任何取消回调会拿。逐条判断。

`--baseline <文件>`：和仓库里登记的那一份对（门禁用，Tools/ci/gate.sh）。那个文件一行一处，写的是
「路径: 那一行代码」（不带行号——行号一改别的就变）。
- 现在有、登记里没有的：逐处打出来（文件、行号、那一行），**退出码 1**——新加了一处握着锁进并发运行时的地方。
  改掉；真要留（逐条看过那把锁不会被取消回调拿到），在同一笔里把它加进那个文件，评审时看得到。
  登记过的那一行改了字也算（旧的那一处「少了」、新的「多出来」）：动过就再看一眼，登记跟着改。
- 登记里有、现在没有了的：打出来，提醒把那几行删掉，退出码 0。登记的处数只降不升。
`--write-baseline <文件>`：照现在的样子重写那个文件（开头的说明留着）。删行、加行用它，别手改。
最后一行总是「共 N 处…」。
"""
import collections
import os
import re
import sys

SUSPECT = re.compile(
    r"\.resume\(|\.yield\(|\.finish\(|\.cancel\(\)|\bTask\s*\{|\bTask\.detached|\.addTask\b|\.fire\(\)"
)


def closure_end(text, open_brace):
    depth = 0
    for index in range(open_brace, len(text)):
        if text[index] == "{":
            depth += 1
        elif text[index] == "}":
            depth -= 1
            if depth == 0:
                return index
    return len(text)


def locked_regions(text):
    regions = []
    # x.withLock { … }、x.withLock { () -> T in … }、x.withLock({ … })
    for match in re.finditer(r"\.withLock\s*\(?\s*\{", text):
        start = match.end() - 1
        regions.append((start, closure_end(text, start)))
    # func somethingLocked(…) … { … }：调用方持锁的辅助函数，整个函数体都算
    for match in re.finditer(r"\bfunc\s+\w+Locked\b[^{]*\{", text):
        start = match.end() - 1
        regions.append((start, closure_end(text, start)))
    # x.lock() … x.unlock()（同名、最近的一个）
    for match in re.finditer(r"(\w+)\.lock\(\)", text):
        end = text.find(match.group(1) + ".unlock()", match.end())
        if end > 0:
            regions.append((match.end(), end))
    return regions


def audit(path):
    with open(path, errors="replace") as file:
        text = file.read()
    lines = text.splitlines()
    found = {}
    for start, end in locked_regions(text):
        for match in SUSPECT.finditer(text, start, end):
            number = text.count("\n", 0, match.start()) + 1
            source = lines[number - 1].strip()
            if not source.startswith("//"):
                found[number] = source
    return sorted(found.items())


def collect(roots):
    """各处的（路径、行号、那一行）。"""
    sites = []
    for root in roots:
        for directory, _, files in sorted(os.walk(root)):
            for name in sorted(files):
                if not name.endswith(".swift"):
                    continue
                path = os.path.join(directory, name)
                for number, source in audit(path):
                    sites.append((path, number, source))
    return sites


def entry(path, source):
    """登记文件里的一行：不带行号。"""
    return f"{path}: {source}"


def read_baseline(path):
    """登记文件：`#` 开头的是说明，空行不算，其余一行一处。返回（说明那几行，各处）。"""
    header, entries = [], []
    with open(path, encoding="utf-8") as file:
        text = file.read()
    for line in text.splitlines():
        if line.lstrip().startswith("#") or not line.strip():
            if not entries:
                header.append(line)
            continue
        entries.append(line)
    return header, entries


def compare(sites, entries):
    """现在的各处和登记的对：返回（多出来的各处，少了的登记行）。同一行代码出现几次就要登记几次。"""
    left = collections.Counter(entries)
    extra = []
    for path, number, source in sites:
        line = entry(path, source)
        if left[line] > 0:
            left[line] -= 1
        else:
            extra.append((path, number, source))
    gone = sorted(left.elements())
    return extra, gone


def main(arguments):
    roots, baseline, write = [], None, None
    index = 0
    while index < len(arguments):
        argument = arguments[index]
        if argument in ("--baseline", "--write-baseline"):
            if index + 1 >= len(arguments):
                print(f"{argument} 后面要跟登记文件的路径", file=sys.stderr)
                return 2
            if argument == "--baseline":
                baseline = arguments[index + 1]
            else:
                write = arguments[index + 1]
            index += 2
            continue
        roots.append(argument)
        index += 1
    if not roots:
        print(__doc__)
        return 2
    sites = collect(roots)
    if write:
        header = read_baseline(write)[0] if os.path.exists(write) else []
        lines = header + sorted(entry(path, source) for path, _, source in sites)
        with open(write, "w", encoding="utf-8") as out:
            out.write("\n".join(lines) + "\n")
        print(f"照现在的 {len(sites)} 处重写了 {write}")
        return 0
    for path, number, source in sites:
        print(f"{path}:{number}: {source[:140]}")
    status = 0
    if baseline:
        try:
            entries = read_baseline(baseline)[1]
        except OSError as error:
            print(f"读不了登记文件 {baseline}：{error}", file=sys.stderr)
            return 2
        extra, gone = compare(sites, entries)
        for path, number, source in extra:
            print(f"多出来：{path}:{number}: {source[:140]}")
        for line in gone:
            print(f"少了：{line[:200]}")
        if extra:
            print(
                f"比登记的（{baseline}，{len(entries)} 处）多出 {len(extra)} 处：持锁期间不得恢复续体、向流写入、取消或"
                "启动非结构化任务，避免与取消回调互锁。请修改；确需保留时在同一提交中用 --write-baseline 登记。")
            status = 1
        elif gone:
            print(f"比登记的少了 {len(gone)} 处：用 --write-baseline 把 {baseline} 里那几行去掉（处数只降不升）。")
    print(f"共 {len(sites)} 处，逐条看那把锁会不会被取消回调拿到。")
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
