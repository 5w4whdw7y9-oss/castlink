#!/bin/bash
# 问一句：现在往 Mac 上排一件重活，排得上吗。只读——一条 ssh，读负载、谁拿着锁、几件在排、键鼠空闲多久。
#
# 给谁用：一件活在排队之前还要先做别的贵的事（比如先从手机取下几百兆系统日志再传到 Mac 上筛）时，先问这一句，
# 不行就先别做前面那一步。平常排队不用问：Tools/ci/mac-run.sh 自己会等，等不到就以 75 退出。
#
# 用法：Tools/ci/mac-ready.sh
# 打一行：mac-ready｜负载 1.29（门槛 8）｜锁：空｜在排 0 件｜键鼠空闲 197324 秒
# 退出码：0 连得上、负载在门槛下（排上去多半马上就跑，除非前面有人）；
#        75 连得上，但负载不低于门槛（排了也要先等它降下来，降不下来这次就不跑）；
#        255 连不上。
# 门槛和 mac-heavy.sh 用同一个：MAC_HEAVY_LOAD（默认 8）。
set -u

# Mac 的 ssh 地址不写在仓库里：环境变量 MAC_HOST 或 CASTLINK_MAC_HOST；都没有就读仓库本地的 git 配置
# castlink.macHost（`git config castlink.macHost <用户@主机>` 记一次，同一个仓库的各棵工作树都读得到）。
mac="${MAC_HOST:-${CASTLINK_MAC_HOST:-$(git -C "$(dirname "$0")" config --get castlink.macHost 2> /dev/null)}}"
if [ -z "$mac" ]; then
    echo "mac-ready：不知道 Mac 的 ssh 地址。设环境变量 CASTLINK_MAC_HOST=<用户@主机>，或者记一次：git config castlink.macHost <用户@主机>" >&2
    exit 2
fi
ceiling="${MAC_HEAVY_LOAD:-8}"
case "$ceiling" in
    "" | *[!0-9]*)
        echo "mac-ready：MAC_HEAVY_LOAD 要是个不带符号的整数，给的是「${ceiling}」" >&2
        exit 2
        ;;
esac

state=$(ssh -o ConnectTimeout=8 -o BatchMode=yes "$mac" '
    load=$(sysctl -n vm.loadavg | awk "{ print \$2 }")
    owner=$(cat ~/castlink-setup/heavy.owner 2> /dev/null)
    lockfs=$(ps axo command | grep -c "^[^ ]*lockf -k -s -t ")
    idle=$(ioreg -c IOHIDSystem | awk "/HIDIdleTime/ { print int(\$NF/1000000000); exit }")
    echo "${load:-?}|${owner}|${lockfs:-0}|${idle:-0}"' < /dev/null 2> /dev/null)
if [ $? -ne 0 ] || [ -z "$state" ]; then
    echo "mac-ready｜连不上 Mac（${mac}）"
    exit 255
fi

IFS='|' read -r load owner lockfs idle <<< "$state"
# 拿着锁的那一件自己也是一个 lockf 进程：有人拿着锁时，在排的是总数减一。
waiting=$lockfs
[ -n "$owner" ] && [ "$waiting" -gt 0 ] && waiting=$((waiting - 1))
echo "mac-ready｜负载 ${load}（门槛 ${ceiling}）｜锁：${owner:-空}｜在排 ${waiting} 件｜键鼠空闲 ${idle} 秒"
whole=${load%%.*}
case "$whole" in "" | *[!0-9]*) exit 75 ;; esac
[ "$whole" -lt "$ceiling" ] || exit 75
exit 0
