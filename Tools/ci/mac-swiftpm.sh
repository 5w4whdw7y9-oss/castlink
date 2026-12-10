#!/bin/sh
# 在 Mac 上用 SwiftPM 把整个包编一遍、跑一遍测试，并把用时记下来。
# 该脚本运行于 Mac 构建机；代码从裸仓库镜像 ~/castlink.git 取，
# 工作副本在 ~/castlink-src，日志在 ~/castlink-setup/logs/。
#
# 用法：
#   mac-swiftpm.sh [提交或分支] [测试限时秒]
#     默认 origin/main，测试限时 2400 秒。
#   环境变量：
#     CLEAN=0        不删构建目录（默认删，量的是从头编）
#     ONLY=build     只编不跑；ONLY=test 只跑（沿用上一次编的）
#     FILTER=<正则>  传给 swift test --filter
#
# Mac 的核少，可能还有人正在用：编译和测试都降了优先级，同一时刻只跑一份。
# 测试超时的时候只结束本工作副本 .build 下的进程。
# 退出码：编译 / 测试那一步自己的；取不到、检出不了是 1；工作副本里留着别人的改动或多出来的源文件，不编，是 3。
set -u

rev="${1:-origin/main}"
limit="${2:-2400}"
src="$HOME/castlink-src"
logs="$HOME/castlink-setup/logs"
mkdir -p "$logs"

if [ ! -d "$src/.git" ]; then
    git clone -q "$HOME/castlink.git" "$src" || exit 1
fi
cd "$src" || exit 1
git fetch -q origin || exit 1
git checkout -q --detach "$rev" || exit 1
head=$(git rev-parse --short HEAD)
summary="$logs/swiftpm-$head.log"
build_log="$logs/swiftpm-$head-build.txt"
test_log="$logs/swiftpm-$head-test.txt"

say() { echo "$*" | tee -a "$summary"; }

# 工作副本得和这一笔一模一样才编。`git checkout` 不动别人留在这里的东西：已跟踪的文件有没提交的改动（和这一笔
# 不冲突的）照样留着，源码目录里多出来的文件 SwiftPM 也会一起编进去——那样编出来、跑出来的就不是这一笔，
# 结果却记在这一笔的号上。这份工作副本是几个人共用的，所以不替人清，停下来说清楚是哪几处。
# 看的是：已跟踪的文件的改动（哪里的都算），加上 Sources / Tests / App / Package.* 下没跟踪的文件。
dirty=$({
    git status --porcelain --untracked-files=no
    git status --porcelain --untracked-files=all -- Sources Tests App Package.swift Package.resolved | grep '^??'
} 2> /dev/null | sort -u)
if [ -n "$dirty" ]; then
    say "工作副本不干净：${src} 里有 $(echo "$dirty" | wc -l | tr -d ' ') 处和 ${head} 这一笔不一样，没有编。"
    echo "$dirty" | head -8 | sed 's/^/    /' | tee -a "$summary"
    say "    是别人留下的改动或者多出来的文件：先问清是谁的，还原 / 挪走之后再排。"
    exit 3
fi

say "=== $(date '+%F %T') START ${head}｜macOS $(sw_vers -productVersion)｜$(swift --version 2>&1 | head -1)｜$(xcode-select -p)"
say "    负载 $(sysctl -n vm.loadavg)"

if [ "${ONLY:-}" != "test" ]; then
    if [ "${CLEAN:-1}" = "1" ]; then rm -rf .build; fi
    started=$(date +%s)
    nice -n 10 swift build --build-tests --disable-automatic-resolution > "$build_log" 2>&1
    code=$?
    say "    编译：退出码 ${code}，$(( $(date +%s) - started )) 秒，error $(grep -c ' error: ' "$build_log")，warning $(grep -c ' warning: ' "$build_log")"
    if [ $code -ne 0 ]; then
        grep ' error: ' "$build_log" | sed "s|$src/||" | sort -u | head -40 | tee -a "$summary"
        say "=== $(date '+%F %T') DONE rc=$code"
        exit $code
    fi
fi

if [ "${ONLY:-}" != "build" ]; then
    started=$(date +%s)
    if [ -n "${FILTER:-}" ]; then
        nice -n 10 swift test --skip-build --disable-automatic-resolution --filter "$FILTER" > "$test_log" 2>&1 &
    else
        nice -n 10 swift test --skip-build --disable-automatic-resolution > "$test_log" 2>&1 &
    fi
    runner=$!
    (
        sleep "$limit"
        if kill -0 $runner 2>/dev/null; then
            echo "!!! 超过 ${limit} 秒，结束本工作副本的测试进程" >> "$test_log"
            pkill -f "$src/.build" 2>/dev/null
            kill $runner 2>/dev/null
        fi
    ) > /dev/null 2>&1 &
    watchdog=$!
    wait $runner
    code=$?
    # 看门狗里的 sleep 是它的子进程：只杀看门狗的话 sleep 会留到限时才走，还占着本脚本的输出。
    pkill -P $watchdog 2>/dev/null
    kill $watchdog 2>/dev/null
    wait $watchdog 2>/dev/null
    passed=$(grep -c "^Test Case .* passed" "$test_log")
    failed=$(grep -c "^Test Case .* failed" "$test_log")
    say "    测试：退出码 ${code}，$(( $(date +%s) - started )) 秒，通过 ${passed} 例，失败 ${failed} 例"
    grep "^Test Case .* failed" "$test_log" | sed 's/ (.*//' | sort -u | head -40 | tee -a "$summary"
    grep -E "Executed [0-9]+ tests?," "$test_log" | tail -1 | tee -a "$summary"
    grep -E "error: Exited with|unexpected signal|Fatal error" "$test_log" | head -5 | tee -a "$summary"
fi
say "    负载 $(sysctl -n vm.loadavg)"
say "=== $(date '+%F %T') DONE rc=${code:-0}"
exit "${code:-0}"
