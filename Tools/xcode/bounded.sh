# 给会动手机的脚本用的两种「有时限地跑一条命令」，用 `. Tools/xcode/bounded.sh` 引进来
# （device-launch.sh、deploy-device.sh）。
#
# 为什么：经数据线发给手机的命令（devicectl）在设备通道被占着的时候不报错、只是干等，等到通道空出来才执行。
# 一条「重开 App」的命令这样等上几分钟才执行的话，那时手机上的人可能已经在自己投屏，会被它打断。所以这类命令都要有时限，
# 到点就连子进程一起杀掉，不让它过后再执行。
#
# 到点先好好说（TERM），一秒还在就硬杀（KILL）：卡在设备通道上的命令不一定理会 TERM，不硬杀的话最后的 wait 会一直等。

# 内部用：杀掉进程 $1 和它的子进程，等它没了。
bounded_kill() {
    local pid=$1 grace=0
    pkill -P "$pid" 2> /dev/null
    kill "$pid" 2> /dev/null
    while kill -0 "$pid" 2> /dev/null && [ "$grace" -lt 5 ]; do
        sleep 0.2
        grace=$((grace + 1))
    done
    if kill -0 "$pid" 2> /dev/null; then
        pkill -9 -P "$pid" 2> /dev/null
        kill -9 "$pid" 2> /dev/null
    fi
    wait "$pid" 2> /dev/null
}

# bounded <秒> 命令…
# 整条命令最多等这么多秒；到点杀掉，返回 124。没到点就返回命令自己的退出码。
bounded() {
    local limit=$1 ticks=0 pid
    shift
    "$@" &
    pid=$!
    while kill -0 "$pid" 2> /dev/null; do
        if [ "$ticks" -ge $((limit * 5)) ]; then
            bounded_kill "$pid"
            return 124
        fi
        sleep 0.2
        ticks=$((ticks + 1))
    done
    wait "$pid"
}

# bounded_start <秒> <日志文件> <一句话> 命令…
# 给「开始之后就不该打断」的命令用（安装）：命令的输出写进日志文件；这么多秒之内日志里没出现那句话、命令也没结束，
# 说明它还没动手、手机还没被动过——杀掉，返回 124。那句话出现了就一直等它做完，返回它自己的退出码。
# 那句话要挑命令动手之前打的最后一句（devicectl 是「Acquired usage assertion」），不是头一句。
bounded_start() {
    local limit=$1 log=$2 marker=$3 ticks=0 pid
    shift 3
    # 先在这里把日志清空，再起命令：重定向是在后台那个进程里才打开文件的，不先清的话下面头一次看日志
    # 可能抢在它前面，看到的是上一次留下的那句话，时限就白设了（装机每次都写同一个 install.log）。
    : > "$log"
    "$@" >> "$log" 2>&1 &
    pid=$!
    while kill -0 "$pid" 2> /dev/null; do
        if grep -q -F "$marker" "$log" 2> /dev/null; then
            break
        fi
        if [ "$ticks" -ge $((limit * 5)) ]; then
            bounded_kill "$pid"
            return 124
        fi
        sleep 0.2
        ticks=$((ticks + 1))
    done
    wait "$pid"
}
