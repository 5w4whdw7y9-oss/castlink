#!/usr/bin/env bash
# 把「随机输入」的用例换不同的种子各跑一遍：平时全量里种子是固定的（败了能原样重放），想多试些输入就跑这个。
#
# 用法（先构建好；在工作树目录里）：
#   Tools/ci/fuzz-seeds.sh <核> <几个种子> [起始种子，默认取当前时刻]
# 例：
#   Tools/ci/fuzz-seeds.sh 0-2 50            # 换 50 个种子
#   Tools/ci/fuzz-seeds.sh 0-2 1 1733367000  # 重放某一个种子
#
# 跑的是名字里带 Fuzz / Random / NeverCrash / Mutat / Garbage / Truncat 的用例（解析器的「随便什么字节都不崩」、
# 带随机输入的性质测试）。种子经环境变量 CASTLINK_FUZZ_SEED 传给用例里的 `SeededGenerator()`。
# 哪个种子有用例败了（或测试进程崩了），打出种子和 error 行；重放就是把那个种子再给一遍。
# 整个过程带 `nice -n 19`。退出码：有种子败了为 1。
set -u

if [ $# -lt 2 ]; then
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
cores=$1
count=$2
first=${3:-$(date +%s)}
tree=$(pwd -P)
logs="$tree/.build/fuzz-seeds"
mkdir -p "$logs"
filter='Fuzz|Random|NeverCrash|Mutat|Garbage|Truncat'

failed=0
for offset in $(seq 0 $((count - 1))); do
    seed=$((first + offset))
    log="$logs/seed-$seed.log"
    CASTLINK_FUZZ_SEED=$seed nice -n 19 taskset -c "$cores" \
        "$tree/Tools/ci/test-with-timeout.sh" 900 "$log" --skip-build --filter "$filter" > /dev/null 2>&1
    code=$?
    if [ $code -ne 0 ]; then
        failed=$((failed + 1))
        echo "种子 $seed 败了（退出码 $code）；重放：CASTLINK_FUZZ_SEED=$seed swift test --skip-build --filter '<用例名>'"
        grep -E "error:|Program crashed|unexpected signal" "$log" | cut -c1-400 | sort -u | head -10
    else
        rm -f "$log"
    fi
done
echo "种子 $first 起共 $count 个，败了 $failed 个（日志在 $logs）"
[ "$failed" -eq 0 ]
