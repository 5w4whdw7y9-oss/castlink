#!/usr/bin/env bash
# 把亿连会话里那些有名字的空当（Sources/Sinks/EasyConnSink/EasyConnInterleaving.swift）按种子随机撑开，
# 拿现成的用例一个种子跑一遍，找「先后顺序被撑开就不成立」的地方。记下失败的种子和原话。
#
# 用法（先构建好调试版；在要跑的工作树目录里）：
#   Tools/ci/stretch-gaps.sh <核> <种子起> <种子止> <最多停几微秒> <测试目标名> <输出目录> [用例]
# 例：
#   Tools/ci/stretch-gaps.sh 0-2 1 40 300 CastLinkCoreTests /tmp/gaps
#   Tools/ci/stretch-gaps.sh 0-2 1 16 5000 FaultInjectionTests /tmp/gaps-fault
#   Tools/ci/stretch-gaps.sh 0-2 7 7 300 CastLinkCoreTests /tmp/one CastLinkCoreTests.EasyConnMirrorRebuildTests
#
# [用例] 不写就是这个测试目标里所有用到亿连宿或虚拟亿连车机的用例类（别的用例走不到这些空当）。
# 结果：<输出目录>/summary.txt（失败的种子和 error 行）、progress.txt；失败那个种子的完整输出留在 seed-N.out。
# 退出码：有失败为 1。
#
# 命中的失败种子可以拿同一个种子再跑（CASTLINK_INTERLEAVE=<种子>:<微秒>，不保证每次都撞到）；
# 要确定的先后，在对应空当处装回调做成用例。几点规矩和
# repeat-under-load.sh 一样：跑的是可执行文件的副本、整个过程 nice 19、每个种子限时 20 分钟。
# 构建目录不在 .build 的话用 SCRATCH=... 指过去。
set -u

if [ $# -lt 6 ]; then
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
cores=$1
from=$2
to=$3
most=$4
target=$5
out=$6
filter=${7:-}

products="$(pwd -P)/${SCRATCH:-.build}/out/Products/Debug-linux-x86_64"
if [ ! -x "$products/$target-test-runner" ]; then
    echo "找不到 $products/$target-test-runner：先 swift build --build-tests" >&2
    exit 2
fi
if [ -z "$filter" ]; then
    filter=$(grep -lE "EasyConnReverseSink|VirtualEasyConnCar" "Tests/$target"/*.swift 2> /dev/null \
        | xargs -r grep -ohE "^(final )?class [A-Za-z0-9_]+: XCTestCase" \
        | sed -E "s/^(final )?class ([A-Za-z0-9_]+):.*/$target.\2/" | sort -u | paste -sd, -)
    if [ -z "$filter" ]; then
        echo "Tests/$target 里没有找到用亿连宿的用例类" >&2
        exit 2
    fi
fi
mkdir -p "$out/bin"
cp "$products/$target-test-runner" "$products/$target.so" "$out/bin/" || exit 2
runner="$out/bin/$target-test-runner"
: > "$out/summary.txt"
unset LD_LIBRARY_PATH

failed=0
for seed in $(seq "$from" "$to"); do
    log="$out/seed-$seed.out"
    CASTLINK_INTERLEAVE="$seed:$most" nice -n 19 taskset -c "$cores" timeout 1200 "$runner" "$filter" > "$log" 2>&1
    code=$?
    if [ $code -ne 0 ] || grep -q "Executed 0 tests" "$log"; then
        failed=$((failed + 1))
        {
            echo "种子 $seed 失败（退出码 $code，最多停 $most 微秒，负载 $(cut -d' ' -f1 /proc/loadavg)）"
            grep -E "error:|Program crashed|Executed 0 tests" "$log" | cut -c1-600
        } >> "$out/summary.txt"
    else
        rm -f "$log"
    fi
    echo "跑完种子 $seed（$from–$to），失败 $failed" > "$out/progress.txt"
done
echo "种子 $from–$to，最多停 $most 微秒，失败 $failed 个（核 $cores）" | tee -a "$out/summary.txt"
[ "$failed" -eq 0 ]
