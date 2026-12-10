#!/bin/bash
# 在插着的 iPhone 上自动投一遍、把现场取回来、说出走到了哪一步。不用人去手机上点。
#
# 用法：Tools/xcode/device-cast.sh <设备标识> [最多等多少秒，默认 90]
#   设备标识：`xcrun xctrace list devices` 里括号中的那一串（UDID）。
#   环境变量 CASTLINK_AUTOCAST_SINK：投到哪一种接收端，默认 browser.receiver（手机自己开的网页接收端）。
#   环境变量 CASTLINK_LAUNCH_ARGS：可选的附加调试启动参数（按空白拆分，传在 -CastLinkAutoCast 之后）。
#   环境变量 CASTLINK_DEVICE_LOGS：取回来的东西放哪，默认 ~/castlink-setup/logs/phone。
#   环境变量 CASTLINK_LAUNCH_MODE：重开 App 之前怎么判「有没有人在用手机」，first（默认）或 mine，
#     见 Tools/xcode/device-launch.sh。一轮里连着跑几遍时，头一遍用 first，后面的用 mine。
#
# 做的事：
# 1. 经数据线重新启动手机上的 CastLink，带启动参数 `-CastLinkAutoCast <接收端种类>`：App 启动后自己开始投屏
#    （只有调试构建认这个参数，见 App/CastLinkApp/CastLinkApp.swift）。重开走 device-launch.sh：
#    有人正在用手机就不动它，这个脚本当场退出。
# 2. 每 5 秒取一次诊断记录，直到出现 `cast.end`、App 进程没了（多半是崩了）、或者到时间。
# 3. 把这一次和上一次启动的诊断、这段时间手机上新出的崩溃报告取回来。
# 4. 用 Tools/xcode/device-report.py 打出时间线、走到哪一步、崩溃摘要（地址已抹掉，可以直接贴）。
#
# 不编译、不安装：那是 deploy-device.sh 的事（要在屏幕前的会话里签名）。这个脚本从 ssh 跑就行。
# 前提：手机配对过、解着锁、连着数据线；这个检出里用 deploy-device.sh 编过一遍（要从产物里读包标识）。
# 手机上会发生的：CastLink 被关掉重开、到前台、开始投屏。跑完不动它，App 留在跑完时的样子。
# 取回来的文件只放在本机那个目录里（只让自己这个账号进），不进仓库。
#
# 退出码：投屏自己结束了、或者到时间还在投（这两种都算拿到了结果）为 0；App 没了（崩了）为 3；
#         启动不了、没开始投屏为 1；用法不对为 2；有人在用手机、没有重开为 4。

set -u
cd "$(dirname "$0")/../.." || exit 1

if [ $# -lt 1 ]; then
    sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
device=$1
limit=${2:-90}
sink="${CASTLINK_AUTOCAST_SINK:-browser.receiver}"

app=.build/xcode-device/DerivedData/Build/Products/Debug-iphoneos/CastLink.app
bundle=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$app/Info.plist" 2> /dev/null)
if [ -z "$bundle" ]; then
    echo "读不到包标识：先在这个检出里用 Tools/xcode/deploy-device.sh 编一遍、装一遍。"
    exit 2
fi

root="${CASTLINK_DEVICE_LOGS:-$HOME/castlink-setup/logs/phone}"
out="$root/cast-$(date +%m%d-%H%M%S)"
mkdir -p "$out" && chmod 0700 "$root" "$out"
# 崩溃报告的文件名里带着时刻（CastLink-2027-01-15-080000.ips）：比这个时刻晚的就是这一遍出的。
since=$(date +%Y-%m-%d-%H%M%S)

pull() {
    # $1 手机上的名字（app / app.previous）
    rm -f "$out/$1.jsonl"
    xcrun devicectl device copy from --device "$device" \
        --source "Library/Application Support/Diagnostics/$1.jsonl" --destination "$out/$1.jsonl" \
        --domain-type appDataContainer --domain-identifier "$bundle" > /dev/null 2>&1
}

running() {
    xcrun devicectl device info processes --device "$device" 2> /dev/null | grep -q "/CastLink.app/CastLink"
}

extra_args=()
if [ -n "${CASTLINK_LAUNCH_ARGS:-}" ]; then
    # 故意按空白拆分给调试启动参数用（如 -CastLinkWiFiChannel 40 -CastLinkIAP2TransportType 8）。
    # shellcheck disable=SC2206
    extra_args=($CASTLINK_LAUNCH_ARGS)
fi

CASTLINK_LAUNCH_LOG="$out/launch.log" Tools/xcode/device-launch.sh "$device" "$bundle" \
    "${CASTLINK_LAUNCH_MODE:-first}" -CastLinkAutoCast "$sink" ${extra_args[@]+"${extra_args[@]}"}
launched=$?
if [ "$launched" -eq 4 ]; then
    echo "device-cast｜有人在用手机，这一遍没有跑"
    exit 4
fi
if [ "$launched" -ne 0 ]; then
    [ -f "$out/launch.log" ] && grep -v "^$" "$out/launch.log" | tail -6
    echo "device-cast｜启动不了（手机是不是锁着、数据线是不是连着）｜日志 $out/launch.log"
    exit 1
fi

started=$(date +%s)
outcome="到时间了还在投"
code=0
while [ $(($(date +%s) - started)) -lt "$limit" ]; do
    sleep 5
    pull app
    if [ -f "$out/app.jsonl" ] && grep -q '"cast.end"' "$out/app.jsonl"; then
        outcome="投屏结束了"
        break
    fi
    if ! running; then
        outcome="App 进程没了"
        code=3
        break
    fi
done
seconds=$(($(date +%s) - started))

# 收尾：两份诊断各取一次最新的；崩溃报告要等系统写完，App 没了的时候多等一会儿。
pull app
pull app.previous
crashes=0
tries=1
[ "$code" -eq 3 ] && tries=6
while [ "$tries" -gt 0 ]; do
    for name in $(xcrun devicectl device info files --device "$device" --domain-type systemCrashLogs 2> /dev/null |
        awk '{print $1}' | grep -E '^CastLink-[0-9-]+\.ips$'); do
        stamp=${name#CastLink-}
        stamp=${stamp%.ips}
        if [ "$stamp" \> "$since" ] || [ "$stamp" = "$since" ]; then
            [ -f "$out/$name" ] || xcrun devicectl device copy from --device "$device" \
                --source "$name" --destination "$out/$name" --domain-type systemCrashLogs > /dev/null 2>&1
        fi
    done
    crashes=$(find "$out" -name '*.ips' | wc -l | tr -d ' ')
    [ "$crashes" -gt 0 ] && break
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] && sleep 5
done

if [ ! -f "$out/app.jsonl" ] && [ ! -f "$out/app.previous.jsonl" ]; then
    echo "device-cast｜${outcome}（${seconds} 秒）｜诊断一份都没取到｜$out"
    exit 1
fi
/usr/bin/python3 Tools/xcode/device-report.py "$out"
if ! grep -q '"cast.start"' "$out"/app*.jsonl 2> /dev/null; then
    echo "device-cast｜没有开始投屏（看时间线里 debug.autocast 那几条）｜$out"
    exit 1
fi
echo "device-cast｜${outcome}（${seconds} 秒）｜崩溃报告 ${crashes} 份｜$out"
exit "$code"
