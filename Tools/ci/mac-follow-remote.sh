#!/bin/sh
# 在 Mac 上跑的：Tools/ci/mac-follow.sh 每跟一个提交要做的那两段——SwiftPM 整包编译（含全部测试目标），
# 再用 Xcode 工程把 App 对着 iOS 真机编（不签名）。两段作为一整件重活，经 mac-heavy.sh 拿着锁跑。
#
# 用法：mac-follow-remote.sh <提交> <nice 值> [给 swift build 的并行参数，例如 "-j 2"]
#
# 独立的工作副本 ~/castlink-follow：不和别的试验共用构建目录。
# 输出先写进文件、最后再 cat：Xcode 的构建服务进程会留在后台，它要是继承了 ssh 的输出，那条 ssh 就一直不返回。
set -u
commit=$1
nice_level=$2
jobs=${3:-}

work=$HOME/castlink-follow
[ -d "$work/.git" ] || git clone -q "$HOME/castlink.git" "$work" || exit 9
cd "$work" && git fetch -q origin && git checkout -q --detach "$commit" || exit 9
# 工作副本得和这一笔一模一样才编（和 mac-swiftpm.sh 同一条规矩，看的东西也一样）：`git checkout` 不动留在这里的
# 没提交的改动和多出来的源文件，带着它们编出来的不是这一笔。不替人清，停下来说是哪几处。
dirty=$({
    git status --porcelain --untracked-files=no
    git status --porcelain --untracked-files=all -- Sources Tests App Package.swift Package.resolved | grep '^??'
} 2> /dev/null | sort -u)
if [ -n "$dirty" ]; then
    echo "工作副本不干净：${work} 里有 $(echo "$dirty" | wc -l | tr -d ' ') 处和这一笔不一样，没有编。"
    echo "$dirty" | head -8 | sed 's/^/    /'
    exit 8
fi
(
    echo "### swiftpm"
    started=$(date +%s)
    # shellcheck disable=SC2086  # $jobs 是空的或者 "-j 2"，要拆成两个词
    nice -n "$nice_level" swift build $jobs --build-tests --disable-automatic-resolution \
        > .build-follow-swiftpm.txt 2>&1 < /dev/null
    code=$?
    echo "swiftpm rc=$code seconds=$(($(date +%s) - started))"
    grep -E '^/.*: error: ' .build-follow-swiftpm.txt | sed "s|$work/||" | sort -u | head -40
    # 编译器自己崩溃的时候没有 error: 行：把断言和崩在哪一句带出来。
    grep -E 'Assertion failed|^[0-9]+\.[[:space:]]+While .* at \[' .build-follow-swiftpm.txt | sed "s|$work/||" | sort -u | head -6
    echo "### app"
    started=$(date +%s)
    if [ -x Tools/xcode/build-ios.sh ]; then
        nice -n "$nice_level" Tools/xcode/build-ios.sh 1800 < /dev/null
        echo "app rc=$? seconds=$(($(date +%s) - started))"
    else
        echo "app rc=skip（这个提交里没有 Tools/xcode/build-ios.sh，或者它丢了可执行位）"
    fi
) > .follow-out.txt 2>&1 < /dev/null
cat .follow-out.txt
