#!/usr/bin/env bash
# 把一条（一组）用例在限定的几个核上、带着人造负载反复跑，找偏发。记下失败的轮次和原话。
#
# 用法（先构建好；在要跑的工作树目录里）：
#   Tools/ci/repeat-under-load.sh <核> <轮数> <测试目标名> <用例> <输出目录> [空转进程数，默认 6]
# 例：
#   Tools/ci/repeat-under-load.sh 0-2 60 FaultInjectionTests FaultInjectionTests.StuckSendTests /tmp/stuck
#   Tools/ci/repeat-under-load.sh 0-1 200 CastLinkCoreTests CastLinkCoreTests.EventBoxTests/testCloseAndReattach /tmp/box 8
#   Tools/ci/repeat-under-load.sh 0-2 12 FaultInjectionTests ALL /tmp/whole-bundle
#
# <用例> 写 `目标名.类名` 或 `目标名.类名/用例名`；写 ALL 跑整个测试目标。只写目标名什么都选不中，会被当成失败。
# 结果：<输出目录>/summary.txt（失败的轮次和 error 行）、progress.txt（跑到第几轮）；失败那一轮的完整输出留在
# round-N.out，过了的不留。退出码：有失败为 1。
#
# 几点规矩：
# - 跑的是测试可执行文件的**副本**（连同它的 .so 拷到输出目录），所以跑的过程中可以接着改代码、重新构建。
# - 整个过程带 `nice -n 19`：该脚本为长时间高负载复现任务，降低优先级以避免抢占日常门禁与构建资源。
#   测试进程和空转进程同一个优先级，在这几个核上照样互相抢。
# - 空转进程（`yes`）由本脚本起、退出时收掉；被信号打断也收。
# - 每一轮限时 20 分钟，直接杀测试进程（它是本脚本的直接子进程，不会留下没人管的）。
set -u

if [ $# -lt 5 ]; then
    sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
cores=$1
rounds=$2
target=$3
filter=$4
out=$5
burners=${6:-6}

products="$(pwd -P)/.build/out/Products/Debug-linux-x86_64"
if [ ! -x "$products/$target-test-runner" ]; then
    echo "找不到 $products/$target-test-runner：先 swift build --build-tests" >&2
    exit 2
fi
mkdir -p "$out/bin"
cp "$products/$target-test-runner" "$products/$target.so" "$out/bin/" || exit 2
runner="$out/bin/$target-test-runner"
: > "$out/summary.txt"

# 动态库只从副本旁边找。
unset LD_LIBRARY_PATH

pids=()
for _ in $(seq 1 "$burners"); do
    nice -n 19 taskset -c "$cores" yes > /dev/null &
    pids+=("$!")
done
cleanup() { kill "${pids[@]}" 2> /dev/null; }
trap cleanup EXIT
trap 'exit 130' INT TERM

if [ "$filter" = "ALL" ]; then arguments=(); else arguments=("$filter"); fi
failed=0
for round in $(seq 1 "$rounds"); do
    log="$out/round-$round.out"
    nice -n 19 taskset -c "$cores" timeout 1200 "$runner" "${arguments[@]}" > "$log" 2>&1
    code=$?
    if [ $code -ne 0 ] || grep -q "Executed 0 tests" "$log"; then
        failed=$((failed + 1))
        {
            echo "第 $round 轮失败（退出码 $code，负载 $(cut -d' ' -f1 /proc/loadavg)）"
            grep -E "error:|Program crashed|Executed 0 tests" "$log" | cut -c1-600
        } >> "$out/summary.txt"
    else
        rm -f "$log"
    fi
    echo "跑完 $round / $rounds，失败 $failed" > "$out/progress.txt"
done
echo "共 $rounds 轮，失败 $failed 轮（核 $cores，空转进程 $burners 个）" | tee -a "$out/summary.txt"
[ "$failed" -eq 0 ]
