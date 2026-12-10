#!/bin/sh
# 在 Mac 上把包里的库产品逐个对着 iOS 编一遍（和 CI 的 build-ios 作业是同一组 scheme，列表从
# .github/workflows/ci.yml 里取，不另抄一份），记下每个 scheme 的结果与用时。不签名、不需要模拟器运行时。
#
# 用法（在 Mac 的工作副本 ~/castlink-src 里）：
#   Tools/ci/mac-ios-schemes.sh [目的地] [scheme…]
#     目的地默认 'generic/platform=iOS'（真机）；模拟器用 'generic/platform=iOS Simulator'。
#     不给 scheme 就编 CI 里列的全部。
# 日志在 ~/castlink-setup/logs/ios-<提交>-<目的地>/<scheme>.txt，摘要追加到同目录的 summary.txt。
# 退出码：没编过的 scheme 的个数（都编过是 0）；一个 scheme 都没有（名单没取到）是 99，什么都没编。
set -u

destination="${1:-generic/platform=iOS}"
[ $# -gt 0 ] && shift
root=$(pwd -P)
head=$(git rev-parse --short HEAD)
tag=$(echo "$destination" | sed 's/.*=//; s/ /-/g')
out="$HOME/castlink-setup/logs/ios-$head-$tag"
mkdir -p "$out"

if [ $# -gt 0 ]; then
    schemes="$*"
else
    schemes=$(sed -n '/for scheme in/,/; do/p' .github/workflows/ci.yml | tr -d '\\' | tr '\n' ' ' \
        | sed 's/.*for scheme in//; s/; do.*//')
fi

say() { echo "$*" | tee -a "$out/summary.txt"; }
# 名单是从 CI 的配置里按「for scheme in … ; do」那一段取的：那个文件不在、那一段换了写法，取出来就是空的。
# 空着往下走的话一个都不编，最后照样是「失败 0 个」、退出码 0。
if [ -z "$(echo "$schemes" | tr -d ' \t\n')" ]; then
    say "=== $(date '+%F %T') 一个 scheme 都没有：.github/workflows/ci.yml 里「for scheme in … ; do」那一段没取到。什么都没编。"
    exit 99
fi
say "=== $(date '+%F %T') START ${head}｜$(xcodebuild -version | tr '\n' ' ')｜目的地 ${destination}"
failed=0
for scheme in $schemes; do
    started=$(date +%s)
    nice -n 10 xcodebuild build -quiet -scheme "$scheme" -disableAutomaticPackageResolution \
        -destination "$destination" -derivedDataPath .build/xcode \
        CODE_SIGNING_ALLOWED=NO > "$out/$scheme.txt" 2>&1
    code=$?
    errors=$(grep -c ' error: ' "$out/$scheme.txt")
    say "    ${scheme}：退出码 ${code}，$(( $(date +%s) - started )) 秒，error ${errors}"
    if [ $code -ne 0 ]; then
        failed=$((failed + 1))
        grep ' error: ' "$out/$scheme.txt" | sed "s|$root/||" | sort -u | head -12 | tee -a "$out/summary.txt"
    fi
done
say "=== $(date '+%F %T') DONE 失败 ${failed} 个"
exit $failed
