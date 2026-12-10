#!/usr/bin/env python3
"""把用例里读流的循环垫慢再跑一遍，找「当场去读后台任务记的数」的断言。

用例里常见的写法：起一个任务 `for await 值 in 流 { 记下来 }`，然后在别处核对记下来的东西。会话报了几回，和这个
任务读到第几个，没有先后。当场核对（`XCTAssertEqual(log.seen, …)`）只在它读得快的时候对——平时它总是读得快，
机器挤的时候才偶尔读空，几百遍红一遍。等它红不如把它垫慢：每个循环处理一个元素之前先真等一会儿，再跑，
靠「读得快」的断言必红。

用法（在要查的工作树里。工作树要干净：垫的是用例文件，跑完用 git 还原）：
    Tools/ci/slow-readers.py <核> <测试目标> <用例> <要垫的用例文件…> [--ms 60] [--scratch .build] [--no-rebuild]
    <用例> 是交给测试程序的过滤串（'目标.类[/方法][,…]'），给 '' 就跑整个测试目标。
例：
    Tools/ci/slow-readers.py 3-5 CastLinkCoreTests 'CastLinkCoreTests.EasyConnAudioFocusTests' \\
        Tests/CastLinkCoreTests/EasyConnAudioFocusTests.swift
    Tools/ci/slow-readers.py 0-2 CastLinkCoreTests '' Tests/CastLinkCoreTests/StreamLog.swift \\
        Tests/CastLinkCoreTests/SessionCoordinator*.swift

做的事：改写给的文件 → 编 → 跑 → 打出红的用例和各自的头一句 → 文件还原 → 再编一遍（免得构建目录里留着垫过的）。
哪些循环不垫：读连接上的字节、等连接进来、列设备的（`.incoming`、`accept`、`listener`、`connections`、
`discover(`）。那是用例里的「对端」，垫慢它换的是场面，查不出断言的毛病。要换规矩用 --skip '<正则>'。
只认 `for [try] await … in … {` 写在一行里的（前面可以有别的，比如 `Task { for await … {`）。

退出码：有红的 1；没有 0；用法不对、工作树不干净、一个循环都没垫上、编不过、没跑完、
没有红的可测试程序不是正常退出的（收尾时崩了）2。
默认每项垫慢 60 毫秒；若在此模式下失败，可将立即断言改为等待后台读取循环消费完成（如 waitUntil）后再核对。
"""
import argparse
import re
import subprocess
import sys

HEAD = re.compile(r"\bfor (?:try )?await .+? in ([^{]+?)\{")
SKIP = r"discover\(|\.incoming|accept|listener|connections"
MARK = "// slow-readers"


def rewrite(text, millis, skip=SKIP):
    """返回（改写后的内容，垫了几个循环）。"""
    wait = f"try? await Task.sleep(nanoseconds: {millis}_000_000)"
    skipping = re.compile(skip) if skip else None
    out = []
    hits = 0
    for line in text.split("\n"):
        found = HEAD.search(line)
        if (
            not found
            or MARK in line
            or line.lstrip().startswith("//")
            or (skipping and skipping.search(found.group(1)))
        ):
            out.append(line)
            continue
        rest = line[found.end() :]
        if rest.strip():
            # 循环体就在这一行（或者从这一行开始）：等的那一句插在左花括号后面。
            out.append(f"{line[: found.end()]} {wait};{rest}  {MARK}")
        else:
            indent = line[: len(line) - len(line.lstrip())]
            out.append(line)
            out.append(f"{indent}    {wait}  {MARK}")
        hits += 1
    return "\n".join(out), hits


def failures(output):
    """测试程序的输出里红的用例：[(用例, 头一句)]，按出现的先后，一条用例只留头一句。"""
    seen = {}
    for line in output.splitlines():
        if ": error: " not in line:
            continue
        where, _, rest = line.partition(": error: ")
        case, _, message = rest.partition(" : ")
        if case not in seen:
            seen[case] = f"{where.rsplit('/', 1)[-1]}: {message}"
    return list(seen.items())


def verdict(red, returncode):
    """这一遍的退出码：有红的 1；没有红的、测试程序也是正常退出的 0；没有红的可它不是正常退出的 2。"""
    if red:
        return 1
    return 0 if returncode == 0 else 2


def sh(command, timeout=None):
    return subprocess.run(command, shell=True, capture_output=True, text=True, timeout=timeout)


def build(cores, scratch):
    jobs = sh(f"taskset -c {cores} nproc").stdout.strip() or "1"
    said = sh(
        f"taskset -c {cores} swift build --build-tests --disable-automatic-resolution "
        f"--scratch-path {scratch} -j {jobs} 2>&1 | grep -E 'error|Build complete' | tail -5"
    ).stdout.strip()
    return "Build complete" in said, said


def main(argv):
    if len(argv) < 4 or "-h" in argv or "--help" in argv:
        print(__doc__.strip())
        return 2
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("cores")
    parser.add_argument("target")
    parser.add_argument("filter")
    parser.add_argument("files", nargs="+")
    parser.add_argument("--ms", type=int, default=60)
    parser.add_argument("--scratch", default=".build")
    parser.add_argument("--skip", default=SKIP)
    parser.add_argument("--timeout", type=int, default=1800)
    parser.add_argument("--no-rebuild", action="store_true")
    args = parser.parse_args(argv)

    if sh("git status --porcelain").stdout.strip():
        print("slow-readers｜工作树不干净，不做（垫的文件跑完要用 git 还原）")
        return 2
    total = 0
    touched = []
    status = 2
    try:
        # 改写也放在 try 里：写到一半出了岔子（哪个文件读不了），前面已经改的照样还原。
        for path in args.files:
            with open(path, encoding="utf-8") as handle:
                text = handle.read()
            changed, hits = rewrite(text, args.ms, args.skip)
            if hits:
                touched.append(path)
                with open(path, "w", encoding="utf-8") as handle:
                    handle.write(changed)
                total += hits
                print(f"slow-readers｜{path}：垫了 {hits} 个循环", flush=True)
        if not total:
            print("slow-readers｜给的文件里一个读流的循环都没垫上")
            return 2
        ok, said = build(args.cores, args.scratch)
        if not ok:
            print(f"slow-readers｜垫了之后编不过：{said}")
            return 2
        runner = f"{args.scratch}/out/Products/Debug-linux-x86_64/{args.target}-test-runner"
        chosen = f" '{args.filter}'" if args.filter else ""
        try:
            ran = sh(f"taskset -c {args.cores} {runner}{chosen} 2>&1", timeout=args.timeout)
        except subprocess.TimeoutExpired:
            print(
                f"slow-readers｜{args.timeout} 秒没跑完（元素多的循环垫了会很慢：换小一点的 --ms，"
                "或者别把那个文件给进来）"
            )
            return 2
        counted = [line.strip() for line in ran.stdout.splitlines() if "Executed " in line]
        red = failures(ran.stdout)
        for case, said in red:
            print(f"slow-readers｜红｜{case}｜{said[:300]}")
        print(
            f"slow-readers｜垫了 {total} 个循环、每个元素 {args.ms} 毫秒｜"
            f"{counted[-1] if counted else '没跑出总数'}｜红 {len(red)} 条"
        )
        if not counted:
            print(ran.stdout[-2000:])
            return 2
        status = verdict(red, ran.returncode)
        if status == 2:
            # 总数打出来了、一条都不红，测试程序却不是正常退出的（收尾时崩了、被信号杀了）：不能当绿。
            print(f"slow-readers｜没有红的用例，可测试程序的退出码是 {ran.returncode}：不算绿，看它最后说了什么")
            print(ran.stdout[-2000:])
    finally:
        if touched:
            subprocess.run(["git", "checkout", "--", *touched], capture_output=True, text=True)
        left = sh("git status --porcelain").stdout.strip()
        print("slow-readers｜文件已还原" if not left else f"slow-readers｜没还原干净：{left}")
        if touched and not args.no_rebuild:
            ok, said = build(args.cores, args.scratch)
            print(f"slow-readers｜还原后重编：{'好了' if ok else said}")
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
