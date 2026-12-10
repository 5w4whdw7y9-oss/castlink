#!/bin/sh
# 模拟器启动试验（在 Mac 上跑，有护栏）：启动一台模拟器、装上 App、截一张图、关掉，量启动用时、内存和负载。
# 给核少、内存小的旧 Mac 用的：这样的机器上模拟器头一次启动能把负载顶到 600 以上，所以：
# - 有人正在用（键鼠空闲不到 10 分钟）或者有别的构建在跑：不做，直接退出。
# - 不打开 Simulator 的窗口（后台启动）。
# - 先起看门：每 3 秒看一次，内存压力到「警告」（2）、交换区超过 1 GB、整个试验超过 5 分钟、
#   或者用户回来了（键鼠空闲掉到 1 分钟以内）→ 关掉所有模拟器。
#
# 用法：[APP_WAIT=秒] mac-sim-trial.sh <模拟器版 CastLink.app 的路径> [设备名，默认 iPhone 17e] [启动参数…]
#   APP_WAIT：启动 App 之后等多少秒再截图（默认 20）。
#   SHOT_AT="5 12 30"：启动 App 之后第几秒各截一张（从小到大写），存成 shot-<秒>.png；给了它就不看 APP_WAIT、
#     也不出 home.png。模拟器里点不了按钮、转不了屏（simctl 没有这两样，也不开窗口去点），要看某一页就让 App
#     带着调试启动参数一起来就停在那一页，要看前后变化就多截几张。秒数照墙上的钟算；截一张图自己要三四秒，
#     两张写得比这还近的话后一张当场截，实际是第几秒写在 trial.log 里。
#     写多少秒：这样的 Mac 上 App 从启动到画出第一屏，实测 16 秒以内到 44 秒不等（三遍，那时负载 250–380），
#     早于第 45 秒的那几张可能是白屏；而启动模拟器加装 App 要 200–220 秒，5 分钟的看门只给 App 留下 80–100 秒。
#     所以要看的样子让它**停住**（一遍看一种），秒数写 45–75 之间；自己一种一种往下换的演示走不完。
#   CONTENT_SIZE=<字号>：装 App 之前把系统字号换成它（`xcrun simctl ui <设备> content_size` 认的词，
#     如 extra-extra-extra-large、accessibility-extra-extra-extra-large），试完换回 large。
#   APPEARANCE=dark|light：深浅色，试完换回 light。
#     这两样是记在模拟器上的，只有模拟器开着才换得了。看门把模拟器关了的那一遍换不回去：脚本在输出目录里留一个
#     ui-left-<设备号>，这台模拟器下一次试验启动完头一件事是照它换回去（不然下一遍没要特大字号、截出来的却是
#     特大字号）。记号是各台模拟器各一个：两种机型换着截的时候，甲机留下的不会被乙机的一遍收掉。
#   要它自己投一遍（调试构建才有）：启动参数给 -castlink.onboarded YES -CastLinkAutoCast browser.receiver。
#   头一个不能省：模拟器里是头一次打开，停在引导页上，引导没过 App 不去找接收端，自动投等 30 秒就放弃了。
# 输出在 ~/castlink-setup/sim-trial/：trial.log（过程与结论）、samples.txt（每 3 秒的读数）、home.png 或
# shot-<秒>.png（截图）。
set -u

app="${1:?用法：mac-sim-trial.sh <模拟器版 CastLink.app 的路径> [设备名] [启动参数…]}"
device_name="${2:-iPhone 17e}"
[ $# -ge 2 ] && shift 2 || shift 1
out="$HOME/castlink-setup/sim-trial"
mkdir -p "$out"
log="$out/trial.log"
: > "$log"
rm -f "$out/tripped" "$out/samples.txt" "$out/home.png" "$out"/shot-*.png

say() { echo "$(date '+%H:%M:%S') $*" | tee -a "$log"; }
pressure() { sysctl -n kern.memorystatus_vm_pressure_level; }
swap_used() { sysctl -n vm.swapusage | sed -E 's/.*used = ([0-9]+)\.[0-9]*M.*/\1/'; }
free_megabytes() {
    vm_stat | awk '/Pages free|Pages inactive|Pages speculative/ {gsub("\\.", "", $NF); n += $NF}
        END {print int(n * 4096 / 1048576)}'
}
load_now() { sysctl -n vm.loadavg | awk '{print $2}'; }
idle_seconds() { ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}'; }
state() { echo "压力 $(pressure)，交换区 $(swap_used) MB，可用约 $(free_megabytes) MB，负载 $(load_now)"; }

idle=$(idle_seconds)
if [ "${idle:-0}" -lt 600 ]; then
    say "有人正在用 Mac（键鼠空闲 ${idle} 秒，不到 10 分钟）：不做"
    exit 3
fi
busy=$(ps axo command | grep -E "swift-build|swift-frontend|xcodebuild" | grep -v grep | wc -l | tr -d ' ')
if [ "$busy" -ne 0 ]; then
    say "有别的构建在跑：不做"
    exit 3
fi

udid=$(xcrun simctl list devices available | grep -F "    $device_name (" | head -1 \
    | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
if [ -z "$udid" ]; then
    say "找不到设备「${device_name}」"
    exit 2
fi
# PLIST_BUDDY：读 Info.plist 用的那个程序；只有用例把它换成假的（它在 Mac 上是个写死的路径）。
bundle=$("${PLIST_BUDDY:-/usr/libexec/PlistBuddy}" -c "Print :CFBundleIdentifier" "$app/Info.plist") || exit 2

say "开始：${device_name}（${udid}）；$(state)"
# 「在跑」的记号里写着这一次试验的进程号：看门只认自己这一次的，上一次试验的看门晚收几秒也不会管到这一次头上。
echo $$ > "$out/running"
(
    started=$(date +%s)
    while [ "$(cat "$out/running" 2> /dev/null)" = "$$" ]; do
        level=$(pressure)
        swap=$(swap_used)
        idle_now=$(idle_seconds)
        elapsed=$(( $(date +%s) - started ))
        echo "$elapsed 压力=$level 交换区=${swap}MB 可用=$(free_megabytes)MB 负载=$(load_now) 键鼠空闲=${idle_now}s" \
            >> "$out/samples.txt"
        if [ "$level" -ge 2 ] || [ "$swap" -gt 1024 ] || [ "$elapsed" -gt 300 ] || [ "${idle_now:-0}" -lt 60 ]; then
            echo "$(date '+%H:%M:%S') 看门触发：压力 ${level}，交换区 ${swap} MB，已 ${elapsed} 秒，键鼠空闲 ${idle_now} 秒 → 关掉模拟器" \
                >> "$log"
            touch "$out/tripped"
            # 先撤「在跑」的记号再关：关模拟器自己要一会儿（实测十几秒到一分多钟），记号留到关完的话，
            # 等着截图的那一头看不出已经触发了，会对着正在关的模拟器再截（实测一张白等了 63 秒，退出码 60）。
            rm -f "$out/running"
            xcrun simctl shutdown all > /dev/null 2>&1
            break
        fi
        sleep 3
    done
) &

tripped() { [ -f "$out/tripped" ] && echo 是 || echo 否; }
left="$out/ui-left-$udid"
finish() {
    rm -f "$out/running"
    # 字号、深浅色是记在这台模拟器上的：换过就换回去，不留给下一次试验。模拟器已经关了的话换不了
    # （simctl 说 Unable to lookup in current state: Shutdown，退出码 149）：留个记号，下一次试验来换。
    if [ -n "${CONTENT_SIZE:-}" ]; then
        xcrun simctl ui "$udid" content_size large > /dev/null 2>&1 || echo content_size >> "$left"
    fi
    if [ -n "${APPEARANCE:-}" ]; then
        xcrun simctl ui "$udid" appearance light > /dev/null 2>&1 || echo appearance >> "$left"
    fi
    [ -f "$left" ] && say "字号 / 深浅色没换回去（模拟器已经关了）：记在 ${left}，下一次试验启动完先换回去"
    xcrun simctl shutdown "$udid" > /dev/null 2>&1
    say "已关掉模拟器；整个试验 $(( $(date +%s) - begin )) 秒；看门触发：$(tripped)"
}

begin=$(date +%s)
xcrun simctl bootstatus "$udid" -b > "$out/boot.txt" 2>&1
boot_code=$?
if [ -f "$out/tripped" ] || [ $boot_code -ne 0 ]; then
    say "启动没完成（退出码 ${boot_code}），用了 $(( $(date +%s) - begin )) 秒"
    finish
    exit 1
fi
say "启动完成：$(( $(date +%s) - begin )) 秒；$(state)"

if [ -f "$left" ]; then
    xcrun simctl ui "$udid" content_size large >> "$out/boot.txt" 2>&1
    size_code=$?
    xcrun simctl ui "$udid" appearance light >> "$out/boot.txt" 2>&1
    look_code=$?
    say "上一次试验没换回去的字号 / 深浅色：现在换回 large / light，退出码 ${size_code} / ${look_code}"
    [ $size_code -eq 0 ] && [ $look_code -eq 0 ] && rm -f "$left"
fi
if [ -n "${CONTENT_SIZE:-}" ]; then
    xcrun simctl ui "$udid" content_size "$CONTENT_SIZE" >> "$out/boot.txt" 2>&1
    say "字号换成 ${CONTENT_SIZE}：退出码 $?"
fi
if [ -n "${APPEARANCE:-}" ]; then
    xcrun simctl ui "$udid" appearance "$APPEARANCE" >> "$out/boot.txt" 2>&1
    say "深浅色换成 ${APPEARANCE}：退出码 $?"
fi
xcrun simctl install "$udid" "$app" >> "$out/boot.txt" 2>&1
say "安装：退出码 $?，累计 $(( $(date +%s) - begin )) 秒"
xcrun simctl launch "$udid" "$bundle" "$@" >> "$out/boot.txt" 2>&1
say "启动 App（$bundle $*）：退出码 $?"
launched=$(date +%s)

# 等 App 起来再截图；看门触发了就不等了。
waited=0
if [ -n "${SHOT_AT:-}" ]; then
    # 「第几秒」照墙上的钟算（从启动 App 那一刻起），不是数睡了几回：截一张图自己要几秒，数睡的回数的话，
    # 后面每一张都比写的晚，日志里却还写着要的那个秒数。已经过了点的那一张当场截，日志里写实际是第几秒。
    for at in $SHOT_AT; do
        while [ $(( $(date +%s) - launched )) -lt "$at" ] && [ -f "$out/running" ]; do
            sleep 1
        done
        [ -f "$out/running" ] || break
        taken=$(( $(date +%s) - launched ))
        xcrun simctl io "$udid" screenshot "$out/shot-$at.png" >> "$out/boot.txt" 2>&1
        say "截图：退出码 $?（$out/shot-$at.png），要的是启动 App 后第 ${at} 秒，实际是第 ${taken} 秒"
    done
    [ -f "$out/running" ] && say "截完了；$(state)"
else
    while [ "$waited" -lt "${APP_WAIT:-20}" ] && [ -f "$out/running" ]; do
        sleep 2
        waited=$((waited + 2))
    done
    if [ -f "$out/running" ]; then
        xcrun simctl io "$udid" screenshot "$out/home.png" >> "$out/boot.txt" 2>&1
        say "截图：退出码 $?（$out/home.png），启动 App 后 ${waited} 秒；$(state)"
    fi
fi
finish
[ -f "$out/tripped" ] && exit 1
exit 0
