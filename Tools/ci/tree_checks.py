#!/usr/bin/env python3
"""这棵工作树本身对不对：两样「门禁照过、推上去却是错的」的情形。

1. `Sources/`、`Tests/` 下有被 `.gitignore` 忽略的文件（`App/` 下只看 `.swift`）。被忽略的源码照样编、照样测，门禁
   全过，只是 git 里没有：照此提交、推上去的是「只有用例没有源码」的一笔，`git status` 也不提它。撞到过：
   新目录叫 `IdentityImport/`，正好撞上防证书进仓库的那条忽略规则。用例的资源文件同理。
2. 这棵树检出的就是主干分支本身，而这个仓库不止这一棵工作树。几棵树共用一个仓库时，在检出主干的那棵树里提交，
   就是不过门禁直接进主干；别人往主干推还会被 git 拒掉（`branch is currently checked out`）。各人的工作树用游离的头
   （`git checkout --detach`）或者自己的分支。**只有一棵树的仓库不查这一条**：单独克隆下来的那一份检出的本来就是
   主干分支，没有「别人的树」，照查的话刚克隆下来头一遍门禁就不过。

用法（在工作树目录里；门禁 Tools/ci/gate.sh 每一遍都调）：
    python3 Tools/ci/tree_checks.py [--trunk <主干的名字>]
有问题时一行一处，最后一行是给门禁那一行用的一小段；退出码 1。没问题不打东西，退出码 0。
主干的名字默认取环境变量 CASTLINK_TRUNK，再默认 origin/main。第 2 条看的是本地分支：几棵树共用一个仓库、主干是
其中一条本地分支时，把那条分支的名字给它（主干在远端的，没有哪棵树能把它检出来，这一条自然查不到什么）。
"""

import argparse
import os
import subprocess
import sys

# 系统自己往目录里放的，和代码无关。
HARMLESS = {".DS_Store"}


def git(*arguments):
    done = subprocess.run(["git", *arguments], capture_output=True, text=True, check=False)
    if done.returncode not in (0, 1):
        sys.exit(f"git {' '.join(arguments)} 没成：{done.stderr.strip()}")
    return done.stdout


def ignored_files():
    """被忽略的文件，连同是哪一条规则忽略的。"""
    listed = git("ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--", "Sources", "Tests", "App")
    found = []
    for path in filter(None, listed.split("\0")):
        if os.path.basename(path) in HARMLESS:
            continue
        if path.startswith("App/") and not path.endswith(".swift"):
            continue
        # 输出是「规则所在的文件:行号:规则<TAB>路径」。
        rule = git("check-ignore", "-v", "--", path).split("\t")[0].strip()
        found.append((path, rule))
    return found


def main():
    parser = argparse.ArgumentParser()
    # 空的 CASTLINK_TRUNK 当没给（和 gate.sh 的 `${CASTLINK_TRUNK:-…}` 一样）。
    parser.add_argument("--trunk", default=os.environ.get("CASTLINK_TRUNK") or "origin/main")
    trunk = parser.parse_args().trunk

    notes = []
    ignored = ignored_files()
    for path, rule in ignored:
        print(f"被忽略的文件：{path}（{rule or '哪一条规则没查出来'}）")
    if ignored:
        print("（上面这些照样编、照样测，可是进不了提交：改名避开那条规则，或者确认它本来就不该在这里）")
        notes.append(f"被 .gitignore 忽略的源文件 {len(ignored)} 个")

    # 几棵工作树共用一个仓库才有「别人往主干推」这回事；单独一份克隆只有它自己这一棵。
    shared = sum(1 for line in git("worktree", "list", "--porcelain").splitlines() if line.startswith("worktree ")) > 1
    if shared and git("symbolic-ref", "-q", "--short", "HEAD").strip() == trunk:
        print(f"这棵树检出的是主干分支本身（{trunk}）：在这里提交就是不过门禁直接进主干。换成游离的头：git checkout --detach")
        notes.append("这棵树检出的是主干分支本身")

    if notes:
        print("、".join(notes))
        sys.exit(1)


if __name__ == "__main__":
    main()
