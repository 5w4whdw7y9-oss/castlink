#!/bin/bash
# 装机把正在跑的 CastLink 结束掉之后，给「重开 App 的那道门」（device-launch.sh）开一张只管这一次的票。
#
# 为什么要有：装机会结束正在跑的 App，可它来不及记收场，记录里留着「开始了没结束」的一遍。门光看记录分不出
# 「正在投」和「进程没了」，装完之后就再也不肯重开它（换版之后要起新版试投、新版试投到一半挂住再装回旧版
# 之后要起旧版试投，都是这一种）。票就是「装机刚完成时那份记录的 SHA-256」：门看到手机上现在的记录和它一字
# 不差，就知道写这份记录的进程是被装机结束的（见 Tools/xcode/phone_in_use.py）。
#
# 票只在一种情形下给：**装机前后，记录的头一行一样**。App 每次启动都先把上一份记录挪走、另起一份新的，头一行
# 带着那一次启动的时刻，所以头一行一样 = 还是装机前那个进程写的那一份。装完到取这一份之间用户要是自己点开了
# App，头一行就换了（或者新的一份还是空的）——不给票，门照平常的规矩判。两头比的都是手机上的记录，不比两台
# 机器的钟。
#
# 用法：
#   install-ticket.sh before <装机前取到的 app.jsonl> <头一行存到哪>
#       不连手机：记录由调用方取（装机脚本本来就要取一次，看手机闲不闲）。记录不在、是空的，就存一个空文件——
#       之后不会给票。
#   install-ticket.sh after <设备标识> <包标识> <before 存的那个文件>
#       装机完成之后：取一次手机上的记录。头一行和装机前的一样，就把这份记录的 SHA-256 打到标准输出，退出码 0；
#       不一样、取不到、装机前就没有记录，什么都不打，理由打到标准错误，退出码 1。
#   环境变量 CASTLINK_LAUNCH_TIMEOUT：取记录最多等多少秒（默认 25，和门一样）。
#
# 调用方拿到票：`CASTLINK_RECORD_AFTER_INSTALL=<票> device-launch.sh <设备> <包> first …`。票不用作废——App 一启动
# 就另起一份新记录，再也对不上。
set -u
usage() {
    sed -n '14,21p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}
[ $# -ge 1 ] || usage
here=$(cd "$(dirname "$0")" && pwd)

first_line() {
    head -n 1 "$1" 2> /dev/null
}

case "$1" in
before)
    [ $# -eq 3 ] || usage
    # 记录不在也照样存一个（空的）文件、照样算成功：装机不该因为这一步停下，只是之后不给票。
    first_line "$2" > "$3" || :
    ;;
after)
    [ $# -eq 4 ] || usage
    device=$2
    bundle=$3
    kept=$4
    limit="${CASTLINK_LAUNCH_TIMEOUT:-25}"
    . "$here/bounded.sh"
    if [ -z "$(cat "$kept" 2> /dev/null)" ]; then
        echo "install-ticket｜装机前没有记录（或者没取到），不给票" >&2
        exit 1
    fi
    record=$(mktemp "${TMPDIR:-/tmp}/castlink-ticket.XXXXXX") || exit 1
    trap 'rm -f "$record"' EXIT
    rm -f "$record"
    bounded "$limit" xcrun devicectl device copy from --device "$device" \
        --source "Library/Application Support/Diagnostics/app.jsonl" --destination "$record" \
        --domain-type appDataContainer --domain-identifier "$bundle" > /dev/null 2>&1
    copied=$?
    # 命令没成却留下半份文件的，也当读不到（半份算出来的票反正对不上，这里说清楚）。
    if [ "$copied" -ne 0 ] || [ ! -s "$record" ]; then
        echo "install-ticket｜装机之后记录读不到（或者是空的：有人刚点开了 App），不给票" >&2
        exit 1
    fi
    if [ "$(first_line "$record")" != "$(cat "$kept")" ]; then
        echo "install-ticket｜装机之后的记录不是装机前那一份了（头一行不一样：有人点开过 App），不给票" >&2
        exit 1
    fi
    /usr/bin/python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' \
        "$record"
    ;;
*)
    usage
    ;;
esac
