#!/usr/bin/env python3
"""几样「登记在册、只降不升」的写法，门禁逐样和登记的对（Tools/ci/gate.sh）。

用法：
  python3 Tools/ci/registered.py                 每一样都对一遍（门禁这么跑）
  python3 Tools/ci/registered.py <名字>           只对一样
  python3 Tools/ci/registered.py --list <名字>    只列出现在的各处（带行号）
  python3 Tools/ci/registered.py --write <名字>   照现在的样子重写那一样的登记（开头的说明留着）

这些写法各有各的规矩，共同点是「改动本身看着对，漏的是整个仓库都要守的一条」——靠人审会漏（有过：握着锁
起任务漏过一次，见 Tools/ci/locks-baseline.txt）。所以现有的各处逐条登记在一个文件里（一行一处，「路径: 那一行
代码」，不带行号——行号一改别的就变），门禁拿现在数到的和登记的对：
- 现在有、登记里没有的：逐处打出来（文件、行号、那一行），**退出码 1**。先照那一样的规矩改掉；看过、真要留的，
  在同一笔里用 --write 登记进去——评审时看得到登记文件动了，照那一样的清单审。登记过的那一行改了字也算
  （旧的「少了」、新的「多出来」）：动过就再看一眼。
- 登记里有、现在没有了的：打出来，提醒用 --write 去掉，退出码 0。处数只降不升。

管的是哪几样见下面的 KINDS（clock-waits：用例里拿闹钟在不在当条件；poll-advances：用例在 waitUntil 的条件里
拨钟；tasks：另起的非结构化任务；continuations：裸续体；skips：会跳过的用例；dir-scans：用例里列目录的地方）。
握着锁进并发运行时的地方是 Tools/ci/audit-locks.py 自己管的，登记和比法是同一套（这里直接用它的）。
"""
import importlib.util
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
_SPEC = importlib.util.spec_from_file_location("audit_locks", os.path.join(HERE, "audit-locks.py"))
audit_locks = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(audit_locks)

# 用例里拿「钟上有没有一只还剩某个时长的闹钟」当条件：`pendingDelays.contains(…)`、`pendingDelays == …`。
CLOCK_WAIT = re.compile(r"\bpendingDelays\s*(\.contains\b|==)")

# 用例在 `waitUntil(…) { … }` 的条件里拨钟：`clock.advance(by: …)` 写在那个闭包里，看一眼拨一拍。
WAIT_UNTIL = re.compile(r"\bwaitUntil\s*\(")
POLL_ADVANCE = re.compile(r"\.advance\(by:")


def blank_out(text):
    """注释和字符串里的字换成空格（换行留着，位置不变）：数括号的时候它们里面的括号不算，里面写的代码也不算。"""
    out = []
    index = 0
    size = len(text)
    while index < size:
        if text.startswith("//", index):
            end = text.find("\n", index)
            end = size if end < 0 else end
            out.append(" " * (end - index))
            index = end
        elif text.startswith("/*", index):
            end = text.find("*/", index + 2)
            end = size if end < 0 else end + 2
            out.append(re.sub(r"[^\n]", " ", text[index:end]))
            index = end
        elif text[index] == '"':
            fence = '"""' if text.startswith('"""', index) else '"'
            end = index + len(fence)
            while end < size and not text.startswith(fence, end):
                if fence == '"' and text[end] == "\n":
                    break
                end += 2 if text[end] == "\\" else 1
            end = min(size, end + len(fence))
            out.append(re.sub(r"[^\n]", " ", text[index:end]))
            index = end
        else:
            out.append(text[index])
            index += 1
    return "".join(out)


def closing(text, opened):
    """`opened` 那个括号（圆的或花的）配对的那一个在哪；没配上是 -1。"""
    pairs = {"(": ")", "{": "}"}
    left, right = text[opened], pairs[text[opened]]
    depth = 0
    for index in range(opened, len(text)):
        if text[index] == left:
            depth += 1
        elif text[index] == right:
            depth -= 1
            if depth == 0:
                return index
    return -1


def poll_advances(text):
    """`waitUntil(…) { … }` 的条件里拨钟的那几行：（行号，那一行）。"""
    code = blank_out(text)
    lines = text.splitlines()
    found = {}
    for call in WAIT_UNTIL.finditer(code):
        end = closing(code, call.end() - 1)
        if end < 0:
            continue
        # 条件多半写成尾随闭包，也有直接写在括号里的（`waitUntil("…", condition: { … })`）：两处都看。
        last = end
        brace = end + 1
        while brace < len(code) and code[brace].isspace():
            brace += 1
        if brace < len(code) and code[brace] == "{":
            last = closing(code, brace)
            if last < 0:
                continue
        for advance in POLL_ADVANCE.finditer(code, call.end(), last):
            number = code.count("\n", 0, advance.start()) + 1
            found[number] = lines[number - 1].strip()
    return sorted(found.items())


# `Sources/`、`App/` 里另起的非结构化任务：`Task { … }`、`Task(priority: …) { … }`、`Task.detached…`、`Task<…> { … }`。
# 任务组里的（`group.addTask`）不算：那是跟着取消走、出组之前等完的。
UNSTRUCTURED_TASK = re.compile(r"\bTask\s*[\{\(]|\bTask\.detached\b|\bTask<[^>]+>\s*[\{\(]")
# 函数的返回类型（`-> Task<Void, Never> {`）不是起任务。
TASK_RETURN_TYPE = re.compile(r"->\s*Task<[^>]+>")

# 裸续体：`withCheckedContinuation`、`withUnsafeContinuation` 和它们会抛错的那两种。
CONTINUATION = re.compile(r"\bwith(Checked|Unsafe)(Throwing)?Continuation\b")

# 用例里的跳过：`throw XCTSkip(…)`、`try XCTSkipIf(…)`、`try XCTSkipUnless(…)`。
SKIP = re.compile(r"\bXCTSkip(If|Unless)?\s*\(")

# 用例里列目录的调用：把一个目录下的文件都读一遍的用例是从这里起头的。
DIRECTORY_LISTING = re.compile(r"\b(enumerator|contentsOfDirectory|subpathsOfDirectory|subpaths)\s*\(")

KINDS = {
    "clock-waits": {
        "title": "拿「钟上有没有那只闹钟」当条件的用例",
        "roots": ["Tests"],
        "register": "Tools/ci/clock-waits-baseline.txt",
        "pattern": CLOCK_WAIT,
        "rule": (
            "新用例不拿 pendingDelays.contains / == 当拨钟的条件：钟上碰巧有一只别人挂的、还剩这么久的闹钟也会让它成立"
            "（夜里五次偶发红都是这一类）。等「我这一步之后新挂的那一只」：VirtualClock.newTimer(since:lasting:) / "
            "advance(by:thenAwaitTimer:)，记号用 scheduledCount。"),
    },
    "poll-advances": {
        "title": "在 waitUntil 的条件里拨钟的用例",
        "roots": ["Tests"],
        "register": "Tools/ci/poll-advances-baseline.txt",
        "finder": poll_advances,
        "rule": (
            "新用例不在 waitUntil 的条件里直接 advance：看一眼拨一拍，钟走多远就看机器忙不忙——平常 5 毫秒看一眼，"
            "每眼拨 250 毫秒是比真时间快 50 倍，条件晚成立 120 毫秒钟就过了 6 秒；快的等待头 16 眼不睡，起手就是 16 拍。"
            "被测的东西里别的定时器（判活、重连……）跟着到点，用例看到的就不是它要看的那件事了（"
            "CarPlayDayNightThroughControllerTests 的偶发红）。知道要走多久的：先拨够、再等；要边等边拨的：用封了顶的 "
            "clock.steps(of:upTo:)，条件里写 steps.next()。"),
    },
    "tasks": {
        "title": "另起的非结构化任务",
        "roots": ["Sources", "App"],
        "register": "Tools/ci/tasks-baseline.txt",
        "pattern": UNSTRUCTURED_TASK,
        "rule": (
            "另起的任务不跟着起它的那个任务取消，起它的那一位返回时它也不一定办完（有过一笔：点了停止之后还去"
            "连车机）。能用任务组就用任务组；真要另起，照三条看：进去时是不是已经被取消了、句柄有没有人取消并等它完、"
            "重新进入时有没有意图 / 代次守着。"),
    },
    "continuations": {
        "title": "裸续体（等一件要别人来叫醒的事）",
        "roots": ["Sources", "Tests", "App"],
        "register": "Tools/ci/continuations-baseline.txt",
        "pattern": CONTINUATION,
        "rule": (
            "续体没人来恢复，等它的任务就永远停在那儿——没有线程卡住，没有任务在跑，线程栈看不出来（有过：虚拟车机"
            "丢了一个回包，等回包的续体没人恢复，门禁里的测试进程不动了半小时）。新写一处先答两句：① 每一条路都"
            "有人恢复它吗——对端关了、所在任务被取消了、这一头收尾了；② 恢复不了的时候它有没有时限，没有的话卡住"
            "时现场里说不说得出在等什么（仿真件和台子里用 StallWatch.beginWaiting / endWaiting 包裹，"
            "超时卡住时测试进程可打印当前等待点与现场）。"),
    },
    "skips": {
        "title": "会跳过的用例",
        "roots": ["Tests"],
        "register": "Tools/ci/skips-baseline.txt",
        "pattern": SKIP,
        "rule": (
            "跳过的用例门禁照样算 0 败。该有的东西没有（参考数据读不到、口子起不来、设施装不上）要失败——抛一个自己的错"
            "或者 XCTFail，不是 XCTSkip（这样写错的查出过好几处）。只有「这台机器上本来就"
            "做不了」才跳过（没有配件身份、没有非回环地址、只在别的平台上有）；在门禁的机器上本该做得了的，另写一条在那里"
            "一定跑的用例看着（QuietPointTests.testItInstallsWhereverItShould 是这样的一条）。"),
    },
    "dir-scans": {
        "title": "用例里列目录的地方",
        "roots": ["Tests"],
        "register": "Tools/ci/dir-scans-baseline.txt",
        "pattern": DIRECTORY_LISTING,
        "rule": (
            "列的要是仓库里的源码目录（把那个目录下的源文件都读一遍来核对的用例），那里的文件改了这条用例就该跑——"
            "可是门禁按依赖关系算受影响的测试包，它所在的测试包未必依赖那些目标，算不到它。同一笔里在 "
            "Tools/ci/source-readers.txt 加一行（测试包、目录），Tools/ci/affected.py 就会在那个目录下有改动时把这个"
            "测试包算进去。列的是临时目录、系统目录这类不在仓库里的，不用加那张表。"),
    },
}


def find(kind):
    """这一样现在的各处：（路径、行号、那一行）。注释行不算。"""
    spec = KINDS[kind]
    sites = []
    for root in spec["roots"]:
        for directory, _, files in sorted(os.walk(root)):
            for name in sorted(files):
                if not name.endswith(".swift"):
                    continue
                path = os.path.join(directory, name)
                with open(path, errors="replace") as file:
                    text = file.read()
                if "finder" in spec:
                    sites.extend((path, number, source) for number, source in spec["finder"](text))
                    continue
                for number, line in enumerate(text.splitlines(), 1):
                    source = line.strip()
                    if source.startswith("//"):
                        continue
                    if spec["pattern"].search(source) and not excluded(kind, source):
                        sites.append((path, number, source))
    return sites


def excluded(kind, source):
    """认出来之后还要筛掉的（各样自己的例外）。"""
    if kind == "tasks":
        return UNSTRUCTURED_TASK.search(TASK_RETURN_TYPE.sub("", source)) is None
    return False


def check(kind, out):
    """和登记的对。返回（退出码，多出来几处，少了几处）。"""
    spec = KINDS[kind]
    sites = find(kind)
    try:
        entries = audit_locks.read_baseline(spec["register"])[1]
    except OSError as error:
        print(f"{kind}：读不了登记文件 {spec['register']}：{error}", file=out)
        return 2, 0, 0
    extra, gone = audit_locks.compare(sites, entries)
    for path, number, source in extra:
        print(f"多出来（{kind}）：{path}:{number}: {source[:140]}", file=out)
    for line in gone:
        print(f"少了（{kind}）：{line[:200]}", file=out)
    if extra:
        print(
            f"{kind}：{spec['title']}比登记的（{spec['register']}，{len(entries)} 处）多出 {len(extra)} 处。{spec['rule']}"
            f"看过、真要留的，在同一笔里登记：python3 Tools/ci/registered.py --write {kind}",
            file=out)
    elif gone:
        print(
            f"{kind}：比登记的少了 {len(gone)} 处，把登记去掉（处数只降不升）：python3 Tools/ci/registered.py --write {kind}",
            file=out)
    print(f"{kind}：共 {len(sites)} 处。", file=out)
    return (1 if extra else 0), len(extra), len(gone)


def write(kind, out):
    spec = KINDS[kind]
    sites = find(kind)
    header = audit_locks.read_baseline(spec["register"])[0] if os.path.exists(spec["register"]) else []
    lines = header + sorted(audit_locks.entry(path, source) for path, _, source in sites)
    with open(spec["register"], "w", encoding="utf-8") as register:
        register.write("\n".join(lines) + "\n")
    print(f"{kind}：照现在的 {len(sites)} 处重写了 {spec['register']}", file=out)
    return 0


def main(arguments, out=sys.stdout):
    mode = "check"
    if arguments and arguments[0] in ("--list", "--write"):
        mode = arguments[0][2:]
        arguments = arguments[1:]
        if len(arguments) != 1:
            print(f"--{mode} 后面跟一样的名字：{'、'.join(KINDS)}", file=sys.stderr)
            return 2
    for kind in arguments:
        if kind not in KINDS:
            print(f"不认识 {kind}；管的是：{'、'.join(KINDS)}", file=sys.stderr)
            return 2
    kinds = arguments or list(KINDS)
    if mode == "list":
        for path, number, source in find(kinds[0]):
            print(f"{path}:{number}: {source[:140]}", file=out)
        return 0
    if mode == "write":
        return write(kinds[0], out)
    worst = 0
    for kind in kinds:
        status, _, _ = check(kind, out)
        worst = max(worst, status)
    return worst


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
