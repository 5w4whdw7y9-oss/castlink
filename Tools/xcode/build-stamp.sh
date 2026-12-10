#!/bin/bash
# 这一次构建的「提交号 + 编译时间」，打成两项构建设置给 xcodebuild：App 的设置页「版本」和诊断记录开头
# 显示的就是它们（不要 0.1.0 这种版本号）。
#
# 用法（在仓库里的任何目录）：
#   xcodebuild … $(Tools/xcode/build-stamp.sh) build
# 打出两行，值里没有空格（所以可以不加引号直接展开）：
#   CASTLINK_GIT_COMMIT=1234567          工作区里有没提交的改动（只看已跟踪的文件）时是 1234567+
#   CASTLINK_BUILD_TIME=2027-01-15T08:00  编译这台机器的当地时间，到分钟
# 不在 git 仓库里、或者 git 用不了：提交号那一项留空，App 退回显示版本号。
set -u
cd "$(dirname "$0")/../.." || exit 1

# 短号固定 7 位：手机上读到的要和报出来的一字不差，设置页那一行也不多出一个字。
# 7 位在仓库里不唯一时 git 会自己加长，那是它的规矩，不拦。
commit=$(git rev-parse --short=7 HEAD 2> /dev/null || true)
if [ -n "$commit" ] && ! git diff --quiet HEAD -- 2> /dev/null; then
    commit="${commit}+"
fi
echo "CASTLINK_GIT_COMMIT=${commit}"
echo "CASTLINK_BUILD_TIME=$(date '+%Y-%m-%dT%H:%M')"
