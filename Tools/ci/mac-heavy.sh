#!/bin/sh
# 在 Mac 上跑的：保证这台机器同一时刻只有一份重活（编译 / 测试 / 模拟器），而且一件接一件之间让它缓过来。
# 凡是重活都经它起。
#
# 用法（在 Mac 上）：~/castlink-setup/mac-heavy.sh <谁> <命令> [参数…]
#   环境变量 MAC_HEAVY_WAIT：最多等多少秒（默认 3600）。到点还轮不到就不跑，退出 75。
# 平时不用直接调它：从 Linux 这边用 Tools/ci/mac-run.sh，常驻的 Tools/ci/mac-follow.sh 也走它。
#
# 五道闸，按先后：
# 1. 一把锁（lockf，系统自带）。经它起的重活一个一个排队；拿着锁的进程没了，系统自己把锁放掉，不会留下死锁。
# 2. 会让的活（MAC_HEAVY_YIELD=1，常驻的循环带着）：拿到锁的那一下还有别人在排，就不跑，退出 75，把位置让出来。
#    lockf 不是先来先到，常驻循环又不停地来，不让的话有人在等的时候它也可能先拿到。后面几道闸等完、临开跑前
#    再问一次：等的那一阵里后来排上的人也让。
# 3. 拿到锁以后，再等机器上别的编译 / 测试进程跑完才开始——那是没经它起的（比如用户自己在 Xcode 里编），
#    这时排队的人都还没开始，看到的一定是别人的。
# 4. 有人正在用这台机器（键鼠空闲不到 MAC_HEAVY_IDLE 秒，默认 120）时先让着，最多让 MAC_HEAVY_POLITE 秒
#    （默认 900）；到点用户还在用就照跑，但整件事的优先级降到最低（nice 19）。
# 5. 机器缓过来再起：1 分钟平均负载不低于 MAC_HEAVY_LOAD（默认 8）时等着，最多等 MAC_HEAVY_COOL 秒（默认 900）；
#    到点还没降下来这次不跑，退出 75。负载读不出数时当成还没降下来（照样等、到点不跑），不当成 0。只有锁不够：核少的机器上模拟器开一次机负载就上 200，一件紧接一件、
#    再叠上没经锁的东西，整台机器从网上掉过。
#
# 现在是谁拿着锁，写在 ~/castlink-setup/heavy.owner 里（没人拿着时是空的）。
# 流水在 ~/castlink-setup/heavy.log：每件一行「起」、一行「完」（退出码、用时、起止时的负载），跑着的时候每 30 秒
# 一行「在跑」（负载、交换区）；让开的、没等到的也各记一行。机器出了事，回头看它就知道断之前谁在跑、压到多少。
set -u

if [ $# -lt 2 ]; then
    sed -n '5,7p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
who=$1
shift
dir="$HOME/castlink-setup"
mkdir -p "$dir"
limit="${MAC_HEAVY_WAIT:-3600}"

# MAC_HEAVY_LOCKF、MAC_HEAVY_SH 只给用例用（Linux 上没有 lockf；Mac 的 /bin/sh 是 bash，Linux 的是 dash，两种都要跑）。
exec "${MAC_HEAVY_LOCKF:-/usr/bin/lockf}" -k -s -t "$limit" "$dir/heavy.lock" "${MAC_HEAVY_SH:-/bin/sh}" -c '
    who=$1
    owner=$2
    limit=$3
    journal=$4
    shift 4
    queued_at=$(date +%s)
    echo "${who}｜进程 $$｜$(date "+%m-%d %H:%M:%S")" > "$owner"
    sampler=""
    # 收采样那只时接着 wait 一下并把话丢掉：有的 bash 在收回被杀的后台进程时往标准错误写一行「Terminated」，
    # 那会混进每件活的输出里（Linux 上的 bash 5 没见它写；Mac 上的 3.2 没验过，所以防着）。
    trap "[ -n \"\$sampler\" ] && kill \"\$sampler\" 2> /dev/null && wait \"\$sampler\" 2> /dev/null; : > \"$owner\"" EXIT
    # 读不出数（sysctl 失败、没有输出、不是「{ 三个数 }」的样子、头一栏不是一个数）交出「?」：等负载的那一道闸把它
    # 当成还没缓过来。不能当成 0——那样读不出数的时候反而直接放行。
    load_now() {
        measured=$(sysctl -n vm.loadavg 2> /dev/null | awk "NF == 5 && \$1 == \"{\" && \$5 == \"}\" { print \$2 }")
        case "$measured" in
        "" | *[!0-9.]* | .* | *.*.*) echo "?" ;;
        *) echo "${measured%%.*}" ;;
        esac
    }
    note() { echo "$(date "+%m-%d %H:%M:%S")｜${who}｜进程 $$｜$*" >> "$journal"; }
    if [ -f "$journal" ] && [ "$(wc -l < "$journal" | tr -d " ")" -gt 4000 ]; then
        tail -n 2000 "$journal" > "$journal.new" && mv "$journal.new" "$journal"
    fi

    # 会让的活：还有别人在排就不跑。拿到锁的那一下问一次；后面几道闸等完、临开跑前再问一次——等的那一阵
    # （用户在用、负载没降下来，最长十几分钟）里后来排上的人，不该被它抢在前面。
    step_aside_if_queued() {
        [ "${MAC_HEAVY_YIELD:-0}" = 1 ] || return 0
        queued=$(ps axo command | grep -c "^[^ ]*lockf -k -s -t ")
        if [ "${queued:-1}" -gt 1 ]; then
            echo "mac-heavy：还有 $((queued - 1)) 件在排，这一件是会让的，这次不跑" >&2
            note "让｜还有 $((queued - 1)) 件在排"
            exit 75
        fi
    }
    step_aside_if_queued

    idle_floor="${MAC_HEAVY_IDLE:-120}"
    polite_limit="${MAC_HEAVY_POLITE:-900}"
    waited=0
    polite=0
    lowest=0
    said=0
    while :; do
        busy=$(ps axo command | grep -E "swift-build|swift-frontend|xcodebuild|xctest|swiftpm-testing-helper" | grep -v grep | wc -l | tr -d " ")
        idle=$(ioreg -c IOHIDSystem | awk "/HIDIdleTime/ {print int(\$NF/1000000000); exit}")
        idle="${idle:-999999}"
        if [ "$busy" != "0" ]; then
            if [ "$waited" -ge "$limit" ]; then
                echo "mac-heavy：等了 ${waited} 秒，机器上别的编译或测试还没完，这次不跑" >&2
                note "没跑｜等了 ${waited} 秒，别的编译或测试还没完"
                exit 75
            fi
        elif [ "$idle" -lt "$idle_floor" ] && [ "$polite" -lt "$polite_limit" ]; then
            if [ "$said" = 0 ]; then
                echo "mac-heavy：有人正在用这台机器（键鼠空闲 ${idle} 秒），先让着，最多让 ${polite_limit} 秒" >&2
                said=1
            fi
            polite=$((polite + 5))
        else
            [ "$idle" -lt "$idle_floor" ] && lowest=1
            break
        fi
        sleep 5
        waited=$((waited + 5))
    done

    ceiling="${MAC_HEAVY_LOAD:-8}"
    cool_limit="${MAC_HEAVY_COOL:-900}"
    cooled=0
    while :; do
        load=$(load_now)
        [ "$load" != "?" ] && [ "$load" -lt "$ceiling" ] && break
        if [ "$cooled" -ge "$cool_limit" ]; then
            if [ "$load" = "?" ]; then
                echo "mac-heavy：等了 ${cooled} 秒，一直读不出机器的负载，这次不跑" >&2
                note "没跑｜等了 ${cooled} 秒读不出负载"
            else
                echo "mac-heavy：等了 ${cooled} 秒，机器的负载还是 ${load}（要降到 ${ceiling} 以下），这次不跑" >&2
                note "没跑｜等了 ${cooled} 秒负载还是 ${load}"
            fi
            exit 75
        fi
        if [ "$cooled" = 0 ]; then
            if [ "$load" = "?" ]; then
                echo "mac-heavy：读不出机器的负载，当它还没缓过来，等着，最多等 ${cool_limit} 秒" >&2
            else
                echo "mac-heavy：机器还没缓过来（1 分钟负载 ${load}，要降到 ${ceiling} 以下），等着，最多等 ${cool_limit} 秒" >&2
            fi
        fi
        sleep 5
        cooled=$((cooled + 5))
    done
    step_aside_if_queued

    started=$(date +%s)
    note "起｜负载 $(load_now)｜排队和等一共 $((started - queued_at)) 秒，其中等负载降下来 ${cooled} 秒"
    (
        samples=0
        while [ "$samples" -lt 1440 ]; do
            sleep 30
            samples=$((samples + 1))
            kill -0 $$ 2> /dev/null || exit 0
            note "在跑｜$(sysctl -n vm.loadavg vm.swapusage 2> /dev/null | tr "\n" " ")"
        done
    ) > /dev/null 2>&1 < /dev/null &
    sampler=$!
    if [ "$lowest" = 1 ]; then
        echo "mac-heavy：让了 ${polite} 秒用户还在用，照跑，优先级降到最低" >&2
        nice -n 19 "$@"
    else
        "$@"
    fi
    code=$?
    kill "$sampler" 2> /dev/null && wait "$sampler" 2> /dev/null
    sampler=""
    note "完｜退出码 ${code}｜用时 $(($(date +%s) - started)) 秒｜负载 $(load_now)"
    exit "$code"
' mac-heavy "$who" "$dir/heavy.owner" "$limit" "$dir/heavy.log" "$@"
