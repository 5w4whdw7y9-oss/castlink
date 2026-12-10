#!/bin/bash
# 在 Mac 上不签名地编 App（iOS 真机，Debug）。谁编都用它，输出口径一致。
#
# 用法：Tools/xcode/build-ios.sh [限时秒数，默认 1800]
#
# 这里不往安装包里放配件身份（CASTLINK_EMBED_IDENTITY=NO）：构建目录里不会多出一份私钥。  [裁:CarPlay同机]
# 编出来的是「不带证书、不签名」的那一种包：验证编不编得过用它；要发给别人的也是这一种（发之前过一遍  [裁:CarPlay同机]
# Tools/xcode/check-release-package.sh）。给自己手机装用 deploy-device.sh。  [裁:CarPlay同机]
#
# 降优先级跑（nice），到点就停。完整日志与产物在 .build/xcode/ 下；先列出编译错误（去重，最多 30 条），
# 最后打一行结果，例如：
#   build-ios｜1234567｜App，iOS 真机，不签名｜编不过（3 个错误）｜用时 412 秒｜日志 .build/xcode/build.log
# 退出码：编过 0；编不过 1；超时 124。
#
# Xcode 把工程的依赖版本记在工程自己的 Package.resolved 里；每次先把仓库根目录那份拷过去，两边用同一组版本。

set -u
cd "$(dirname "$0")/../.." || exit 1

limit="${1:-1800}"
out=.build/xcode
log="$out/build.log"
marker="$out/.timed-out"
mkdir -p "$out"
rm -f "$marker"

pins=App/CastLink.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
mkdir -p "$pins"
cp Package.resolved "$pins/Package.resolved"

commit=$(git rev-parse --short HEAD 2>/dev/null || echo "?")
started=$(date +%s)

# 提交号和编译时间进 Info.plist（设置页「版本」显示它们）。两项的值里没有空格，直接展开。
# shellcheck disable=SC2046
nice -n 10 xcodebuild \
    -project App/CastLink.xcodeproj -scheme CastLink -configuration Debug \
    -destination 'generic/platform=iOS' -derivedDataPath "$out/DerivedData" \
    CODE_SIGNING_ALLOWED=NO CASTLINK_EMBED_IDENTITY=NO $(Tools/xcode/build-stamp.sh) build > "$log" 2>&1 &
build=$!
# 看门狗不接着本脚本的输出：否则本脚本被接在管道后面时，编完了那个 sleep 还占着管道，对方要等到限时才收尾。
(sleep "$limit" && kill -TERM "$build" 2>/dev/null && touch "$marker") > /dev/null 2>&1 &
watchdog=$!
wait "$build"
status=$?
pkill -P "$watchdog" 2>/dev/null
kill "$watchdog" 2>/dev/null
wait "$watchdog" 2>/dev/null

seconds=$(($(date +%s) - started))
# 编译器的报错是「文件:行: error:」，脚本阶段的报错是行首的「error:」，两种都算。
errors=$(grep -c -E "(: |^)error:" "$log")
grep -E "(: |^)error:" "$log" | sort -u | head -30

if [ -f "$marker" ]; then
    result="超时（${limit} 秒）"
    code=124
elif [ "$status" -eq 0 ]; then
    result="编过"
    code=0
else
    result="编不过（${errors} 个错误）"
    code=1
fi
# 编过了：把安装包里实际写进去的提交号和编译时间读出来打一行（设置页「版本」显示的就是它们）。
# 结果那一行仍然是最后一行。
if [ "$code" -eq 0 ]; then
    plist=$(find "$out/DerivedData/Build/Products" -maxdepth 3 -path '*CastLink.app/Info.plist' 2> /dev/null | head -1)
    if [ -n "$plist" ]; then
        stamp_commit=$(plutil -extract CastLinkGitCommit raw -o - "$plist" 2> /dev/null)
        stamp_time=$(plutil -extract CastLinkBuildTime raw -o - "$plist" 2> /dev/null)
        # 不以「build-ios｜」开头：读结果的脚本（mac-candidate.sh）认的是第一条那样开头的行。
        echo "安装包里的版本：${stamp_commit:-（空）} · ${stamp_time:-（空）}"
    fi
fi
echo "build-ios｜${commit}｜App，iOS 真机，不签名｜${result}｜用时 ${seconds} 秒｜日志 ${log}"
exit "$code"
