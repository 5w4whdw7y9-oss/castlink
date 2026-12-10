#!/bin/bash
# 脚本重开手机上的 CastLink 只走这一个门：先看有没有人在用手机，没人用才重开；重开的命令到点没回来就撤掉。
#
# 用法：Tools/xcode/device-launch.sh <设备标识> <包标识> <first|mine> [启动参数…]
#   first  这一轮自动跑的头一次启动（现在的进程是别人留下的）：有一遍正在投、或者最后一条记录不到
#          CASTLINK_QUIET_SECONDS 秒（默认 60），不重开。
#   mine   这一轮里后面的启动（现在的进程是脚本上一遍自己起的）：进程里出现过人点的投屏，不重开；
#          进程不是脚本起的（用户划掉 App 自己重开过），按 first 判。
#   判断的细则在 Tools/xcode/phone_in_use.py。
#   环境变量 CASTLINK_LAUNCH_TIMEOUT：重开命令最多等多少秒（默认 25）；读记录也用这个时限。
#   环境变量 CASTLINK_LAUNCH_LOG：重开命令的输出写到哪（默认丢掉）。
#   环境变量 CASTLINK_LAUNCH_DRYRUN=1：只读记录、只判断，不重开（退出码照旧，可以重开时为 0）。
#   环境变量 CASTLINK_RECORD_AFTER_INSTALL：装机刚完成时取到的那份记录（app.jsonl）的 SHA-256。给了它、而且
#          手机上现在的记录和那一份一字不差，就知道写这份记录的进程是被装机结束的：里面没收场的、人点过的
#          投屏不再拦，「最后一条记录不到安静秒数」照旧拦。对不上就当没给。装机的脚本负责取那一份、算这个数。
#
# 为什么要有它：「重开 App」的命令发出时手机闲着，也可能被别的事（比如正在存盘的系统日志录制）卡上几分钟才
# 执行——这期间要是有人拿起手机自己在投，命令一执行就把那一遍打断了。所以：
# - 重开之前当场读一次手机上的记录，有人在用就不动；
# - 重开的命令超过时限没回来就杀掉它，不让它过后再执行；
# - 从读记录到命令执行之间仍有几秒的空当，这个脚本消不掉，只是把它从「几分钟」压到「几秒」。
#
# 退出码：0 重开了；4 有人在用手机，没动；5 重开的命令超时，已撤掉（手机多半没被动，但不保证）；
#         6 记录读不到（手机锁着 / 没连着 / 设备通道堵着），没动；1 重开失败；2 用法不对。

set -u
if [ $# -lt 3 ]; then
    sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
device=$1
bundle=$2
mode=$3
shift 3
case "$mode" in
first | mine) ;;
*)
    echo "device-launch｜第三个参数要是 first 或 mine"
    exit 2
    ;;
esac
here=$(cd "$(dirname "$0")" && pwd)
limit="${CASTLINK_LAUNCH_TIMEOUT:-25}"
quiet="${CASTLINK_QUIET_SECONDS:-60}"
log="${CASTLINK_LAUNCH_LOG:-/dev/null}"

. "$here/bounded.sh"

record=$(mktemp "${TMPDIR:-/tmp}/castlink-launch.XXXXXX") || exit 1
trap 'rm -f "$record"' EXIT
rm -f "$record"
bounded "$limit" xcrun devicectl device copy from --device "$device" \
    --source "Library/Application Support/Diagnostics/app.jsonl" --destination "$record" \
    --domain-type appDataContainer --domain-identifier "$bundle" > /dev/null 2>&1
copied=$?
# 拷的命令没成（到时限被撤掉、半路断了）却留下了半份文件：半份里可能正好缺了末尾那条「开始投屏」，照它判会把
# 正在投的当成没人用。命令没成就当读不到，不看那半份。
if [ "$copied" -ne 0 ] || [ ! -s "$record" ]; then
    echo "device-launch｜记录读不到（手机锁着、没连着、或者设备通道堵着），没有重开"
    exit 6
fi
# 判断的那个小工具和这个脚本放在一起（单独拷到别处用时两个一起拷）。
judge="$here/phone_in_use.py"
if [ -n "${CASTLINK_RECORD_AFTER_INSTALL:-}" ]; then
    why=$(/usr/bin/python3 "$judge" "$mode" "$record" "$quiet" \
        --unchanged-since-install "$CASTLINK_RECORD_AFTER_INSTALL")
else
    why=$(/usr/bin/python3 "$judge" "$mode" "$record" "$quiet")
fi
verdict=$?
if [ "$verdict" -ne 0 ]; then
    echo "device-launch｜有人在用手机，没有重开｜$why"
    [ "$verdict" -eq 4 ] && exit 4
    exit 6
fi

if [ "${CASTLINK_LAUNCH_DRYRUN:-}" = 1 ]; then
    echo "device-launch｜只判断，没有重开｜$why"
    exit 0
fi

bounded "$limit" xcrun devicectl device process launch --device "$device" --terminate-existing -- \
    "$bundle" "$@" > "$log" 2>&1
code=$?
if [ "$code" -eq 124 ]; then
    echo "device-launch｜重开的命令 $limit 秒没回来，已撤掉（设备通道堵着？）"
    exit 5
fi
if [ "$code" -ne 0 ]; then
    echo "device-launch｜重开失败（手机是不是锁着、数据线是不是连着）"
    exit 1
fi
echo "device-launch｜重开了｜$why"
