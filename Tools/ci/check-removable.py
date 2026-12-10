#!/usr/bin/env python3
"""检查一个实验性模块确实「能整块裁掉」：把它删掉之后，其余照常编译、lint 干净、测试全过。

用法（仓库的工作树目录里）：
    Tools/ci/check-removable.py <记号> <核> [测试时限秒，默认 1500]    例：Tools/ci/check-removable.py 数据线 6-8
    Tools/ci/check-removable.py <记号> --list                          只列出会删什么，不动手

一个模块占的东西分两种，都登记在明处：
  1. 它自己的目录：写在 Tools/ci/removable.txt 里，一行「记号 路径」。
  2. 别人也在用的文件（Package.swift、组合根……）里属于它的行，用注释里的记号标：
         整行：    .library(name: "X", targets: ["X"]),  // [裁:记号]
         一段：    // [裁:记号 开始]
                   ……
                   // [裁:记号 结束]
     带记号的那一行、成对记号和它们之间的行都删掉。

做法：把 HEAD 导出到一份临时副本（不带 .git，不碰共用的仓库），照上面两条删，然后在副本里跑 Tools/ci/gate.sh
（从头编 → lint → 限核全量）。最后一行长这样：
    check-removable｜数据线｜a1b2c3d｜删 2 个目录、1 个文件里 9 行｜gate｜…（gate.sh 的那一行）
退出码就是 gate.sh 的；登记有毛病（记号不成对、什么都没登记、删完还剩记号）为 3。

注意：
- 测的是 HEAD。工作树里没提交的改动不算，结果行里会标出来。
- 副本默认放在工作树旁边的 .tmp/ 下（要在磁盘上）；过了就删，没过留着看。
  SCRATCH=<目录> 可以改位置，KEEP=1 过了也留着。
- 只管 Swift 包这一半。App/ 下的组合根在包外面，这里编不到：那里带记号的行照样会被删、被数进去，
  但「删掉之后 App 照样编过」要在 Mac 上另外验。
"""
import os
import re
import shutil
import subprocess
import sys

REGISTRY = "Tools/ci/removable.txt"
# 记号只在这些地方算数；文档里是在讲这个记号，不是在用它。
MARKED_PATHS = ["Package.swift", "Sources", "Tests", "App", "Tools/xcode", ".github"]


def misregistered(message):
    print(message, file=sys.stderr)
    sys.exit(3)


def run(arguments, cwd, **options):
    return subprocess.run(arguments, cwd=cwd, text=True, capture_output=True, **options)


def registered_paths(root, token):
    paths = []
    with open(os.path.join(root, REGISTRY), encoding="utf-8") as registry:
        for number, line in enumerate(registry, 1):
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            fields = line.split()
            if len(fields) != 2:
                misregistered(f"{REGISTRY}:{number}：要写成「记号 路径」")
            if fields[0] == token:
                paths.append(fields[1].rstrip("/"))
    return paths


def strip_marked(text, token, name):
    """返回 (删完的文本, 删掉的带记号的行数)。记号不成对时退出。

    删掉的地方上下都是空行时并成一个空行（不然删完的文件过不了格式检查）；这个不计入行数。
    """
    begin, end, single = f"[裁:{token} 开始]", f"[裁:{token} 结束]", f"[裁:{token}]"
    kept, removed, opened_at, just_removed = [], 0, None, False
    for number, line in enumerate(text.splitlines(keepends=True), 1):
        if opened_at is not None:
            removed += 1
            if begin in line:
                misregistered(f"{name}:{number}：第 {opened_at} 行开始的那一段还没结束，又来一个「开始」")
            if end in line:
                opened_at, just_removed = None, True
        elif begin in line:
            opened_at = number
            removed += 1
        elif end in line:
            misregistered(f"{name}:{number}：有「结束」没有「开始」")
        elif single in line:
            removed += 1
            just_removed = True
        else:
            blank_after_blank = just_removed and not line.strip() and kept and not kept[-1].strip()
            if not blank_after_blank:
                kept.append(line)
            just_removed = False
    if opened_at is not None:
        misregistered(f"{name}:{opened_at}：有「开始」没有「结束」")
    return "".join(kept), removed


def marked_files(root, token, skip):
    found = run(["git", "grep", "-l", "-F", f"[裁:{token}", "HEAD", "--", *MARKED_PATHS], root)
    files = [line.split(":", 1)[1] for line in found.stdout.splitlines()]
    return [name for name in files if not any(name == path or name.startswith(path + "/") for path in skip)]


def main():
    if len(sys.argv) < 3 or sys.argv[1].startswith("-"):
        sys.exit(__doc__)
    token, cores = sys.argv[1], sys.argv[2]
    limit = sys.argv[3] if len(sys.argv) > 3 else "1500"
    root = run(["git", "rev-parse", "--show-toplevel"], os.getcwd()).stdout.strip()
    if not root or not os.path.exists(os.path.join(root, REGISTRY)):
        sys.exit(f"要在仓库的工作树目录里跑（这里找不到 {REGISTRY}）")
    commit = run(["git", "rev-parse", "--short", "HEAD"], root).stdout.strip()
    if run(["git", "status", "--porcelain", "--", *MARKED_PATHS, REGISTRY], root).stdout.strip():
        commit += "+工作树里没提交的改动不算"

    paths = registered_paths(root, token)
    for path in paths:
        if run(["git", "cat-file", "-e", f"HEAD:{path}"], root).returncode != 0:
            misregistered(f"{REGISTRY} 里登记的 {path} 在 HEAD 里不存在：登记过时了")
    files = marked_files(root, token, paths)
    if not paths and not files:
        misregistered(f"记号「{token}」什么都没登记（{REGISTRY} 里没有它的目录，文件里也没有 [裁:{token}]）：是不是写错了")

    plan = {}
    for name in files:
        text = run(["git", "show", f"HEAD:{name}"], root).stdout
        plan[name] = strip_marked(text, token, name)
    lines = sum(removed for _, removed in plan.values())
    summary = f"删 {len(paths)} 个目录、{len(plan)} 个文件里 {lines} 行"

    if cores == "--list":
        for path in paths:
            print(f"目录  {path}")
        for name, (_, removed) in plan.items():
            print(f"行    {name}（{removed} 行）")
        print(f"check-removable｜{token}｜{commit}｜{summary}｜只列出，没有编")
        return 0

    scratch = os.environ.get("SCRATCH") or os.path.join(
        os.path.dirname(root), ".tmp", f"removable-{os.path.basename(root)}-{token}")
    shutil.rmtree(scratch, ignore_errors=True)
    os.makedirs(scratch)
    archive = subprocess.Popen(["git", "archive", "HEAD"], cwd=root, stdout=subprocess.PIPE)
    unpacked = subprocess.run(["tar", "-x", "-C", scratch], stdin=archive.stdout)
    if archive.wait() != 0 or unpacked.returncode != 0:
        sys.exit(f"导出 HEAD 到 {scratch} 失败")

    for path in paths:
        shutil.rmtree(os.path.join(scratch, path))
    for name, (stripped, _) in plan.items():
        with open(os.path.join(scratch, name), "w", encoding="utf-8") as out:
            out.write(stripped)
    remaining = [path for path in MARKED_PATHS if os.path.exists(os.path.join(scratch, path))]
    leftovers = run(["grep", "-rn", "-F", f"[裁:{token}", *remaining], scratch).stdout.strip()
    if leftovers:
        misregistered(f"删完之后还剩记号（登记的目录和带记号的行对不上）：\n{leftovers}")

    print(f"{summary}；在 {scratch} 里跑 gate.sh {cores} {limit} ……", flush=True)
    gate = subprocess.run(["Tools/ci/gate.sh", cores, limit], cwd=scratch, text=True, stdout=subprocess.PIPE)
    verdict = [line for line in gate.stdout.splitlines() if line.startswith("gate｜")]
    tail = gate.stdout[gate.stdout.rfind("gate｜"):] if verdict else gate.stdout[-2000:]
    print(f"check-removable｜{token}｜{commit}｜{summary}｜{tail.strip()}")
    if gate.returncode == 0 and not os.environ.get("KEEP"):
        shutil.rmtree(scratch, ignore_errors=True)
    else:
        print(f"副本留在 {scratch}（日志在它的 .build/gate/ 下）")
    return gate.returncode


if __name__ == "__main__":
    sys.exit(main())
