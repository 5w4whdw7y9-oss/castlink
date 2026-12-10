#!/usr/bin/env bash
# 带时限跑 swift test。到时限还没跑完：先把还活着的测试进程的栈打进日志，再结束整棵进程树，
# 不留下没人管的测试进程。
#
# 用法（在要跑的工作树目录里）：
#   Tools/ci/test-with-timeout.sh <秒> <日志文件> [swift test 的其余参数…]
# 例：
#   Tools/ci/test-with-timeout.sh 900 /tmp/full.log --skip-build
#   taskset -c 4-6 Tools/ci/test-with-timeout.sh 900 /tmp/full-3cores.log --skip-build
#   Tools/ci/test-with-timeout.sh 120 /tmp/one.log --skip-build --filter 'StuckSendTests|FrameFeedTests'
#   Tools/ci/test-with-timeout.sh 600 /tmp/some.log --bundles BinaryPlistTests,CastLinkCoreTests --skip-build
#
# `--bundles 甲,乙`：只跑这几个测试包，一个包整包跑。不经 `swift test`，直接依次起各包自己的测试进程——
# `swift test --filter` 在 Linux 上把匹配到的用例名拼成**一个**参数交给每个测试进程，匹配到几千条时超过
# 单个参数的长度上限（「Argument list too long」），一条也跑不了。跑的是已经编好的产物（先自己编）。
# 每个包起之前在日志里打一句「== 测试包 <名字>：开始」（gate_summary.py 拿它对：要跑的包是不是每个都报了总数）。
#
# 退出码：没超时就是 swift test 的退出码（`--bundles` 时：全过为 0，否则为 1）；超时是 124；被中断 / 终止
# （INT、TERM、HUP）是 128 + 信号号。
#
# 日志：每一遍写进一个新文件。上一遍的改名成 `<日志文件>.previous`（留一遍）；超时、被中断的那一遍另抄一份到
# `<日志文件>.timeout-<月日-时分秒>` / `.interrupted-…`（带着各线程的栈，下一遍不会清掉它；这几类一共留最近 10 份）。
# 起跑时这棵树下要是还有测试进程活着（上一遍留下的、多半是挂住的）：不动它，把它还在写的那份日志改名成
# `<日志文件>.left-<月日-时分秒>` 留着，在日志开头和标准错误上说一声——它是证据，要它的栈就给它发 SIGQUIT。
# 丢过一次现场：一个挂了半小时的测试进程和下一遍门禁往同一个日志里写，下一遍一起跑就把它之前的输出清了，
# 还把它的「信号 15」和 318 条「过」算到了自己头上。
#
# 被中断 / 终止时不留下测试进程：先让这一遍起的测试进程把栈打进日志（最多等 15 秒），再把这一遍起的进程全部
# 结束。认「这一遍起的」靠起跑时给它们带上的一个记号（环境变量 CASTLINK_TEST_RUN），不靠进程组——测试进程
# 不在本脚本的进程组里，这一遍也不去碰别的进程。
#
# 为什么不直接用 `timeout N swift test`：
# - `timeout` 只杀到 `swift test`。测试进程在它自己的进程组里，会留下来一直挂着（父进程没了，
#   之后谁也调试不了它：本机只允许父进程调试子进程）。
# - 挂住的进程一杀，「挂在哪」就再也查不到了。这里先取栈：起进程时带上 SWIFT_BACKTRACE，
#   超时后给测试进程发 SIGQUIT，Swift 运行时把**所有线程**的栈写进日志（带符号），然后才结束它。
#   两处要紧的（实测）：① 测试进程起来的时候 SIGQUIT 得是默认处置，运行时才接它；从脚本里放到后台起的
#   命令，shell 给它设的是「忽略」，一路传下去，运行时就不接——`--bundles` 这条路从有它那天起超时一行栈都没
#   打出来过，只白等 40 秒。所以起的时候经 `env --default-signal=QUIT` 恢复成默认；收场时还会看一眼进程到底
#   接没接（/proc/<进程号>/status 的 SigCgt），没接就在日志里说取不了，不白等。② 栈打完进程**不会自己退出**
#   （没挂住的接着往下跑）：打完的标志是日志里那句 `Backtrace took`，等的是它。
# - 输出经伪终端按行写进日志，挂住时日志的最后一行就是停住的那条用例。
#
# 只认本工作树 `.build` 下的测试进程（按可执行文件的路径），别的工作树里的不动；收场时只结束这一遍自己起的。
# 同一个工作树里仍然不要同时跑两份：两遍用的是同一份产物，后一遍重编会换掉前一遍正跑着的。
set -u

if [ $# -lt 2 ]; then
    sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
seconds=$1
log=$2
shift 2
tree=$(pwd -P)
bundles=""
if [ "${1:-}" = "--bundles" ]; then
    bundles=${2:-}
    [ -n "$bundles" ] || { echo "--bundles 后面要跟测试包的名字（逗号隔开）" >&2; exit 2; }
    shift 2
fi

# 动态库只从本工作树的构建目录里找：继承来的 LD_LIBRARY_PATH 指着别的工作树时，
# 测试进程会装上别处编的库，报出莫名其妙的「找不到符号」。
unset LD_LIBRARY_PATH

# 依赖版本锁定在 Package.resolved 中，禁止构建与测试时自动重新解析依赖。
arguments=("$@")
case " $* " in
    *" --disable-automatic-resolution "*) ;;
    *) arguments=(--disable-automatic-resolution "${arguments[@]}") ;;
esac
# 若调用方经 taskset 限了核，nproc 反映的就是可用核数；未显式给 -j/--jobs 或 --num-workers 时
# 按可用核数限并行，避免不带 --skip-build 或带 --parallel 时按整机核数超卖。
if [ -z "$bundles" ]; then
    avail_jobs=$(nproc 2> /dev/null || echo "")
    if [[ "$avail_jobs" =~ ^[1-9][0-9]*$ ]]; then
        case " $* " in
            *" -j "* | *" -j"[0-9]* | *" --jobs "* | *" --jobs="*) ;;
            *) arguments=(-j "$avail_jobs" "${arguments[@]}") ;;
        esac
        case " $* " in
            *" --parallel "*)
                case " $* " in
                    *" --num-workers "* | *" --num-workers="*) ;;
                    *) arguments+=(--num-workers "$avail_jobs") ;;
                esac
                ;;
        esac
    fi
fi

# 超时取栈靠 Swift 运行时自带的回溯。回溯程序在工具链里，替测试进程指明它在哪。
backtrace_settings="enable=yes,threads=all,color=no,interactive=no"
resources=$(swift -print-target-info 2>/dev/null | sed -n 's/.*"runtimeResourcePath"[^"]*"\([^"]*\)".*/\1/p' | head -1)
backtracer="${resources%/lib/swift}/libexec/swift/linux/swift-backtrace"
if [ -n "$resources" ] && [ -x "$backtracer" ]; then
    backtrace_settings="$backtrace_settings,swift-backtrace=$backtracer"
fi
export SWIFT_BACKTRACE="$backtrace_settings"

# 起测试用的命令前面加的那一截：把 SIGQUIT 恢复成默认处置（为什么见开头）。env 不认这个选项就让 python3 代劳；
# 两样都没有就不加，收场时会在日志里说取不了栈。
quit_default=()
if env --default-signal=QUIT true 2>/dev/null; then
    quit_default=(env --default-signal=QUIT)
elif command -v python3 >/dev/null 2>&1; then
    quit_default=(
        python3 -c
        'import os, signal, sys; signal.signal(signal.SIGQUIT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])'
    )
fi

# 本工作树 .build 下还活着的测试进程。一条 ls 问完所有进程（一个进程问一次 readlink 的话，机器上几千个进程时
# 一趟要好几秒）；每行是「…… /proc/<进程号>/exe -> <可执行文件>」，读不了的（别人的进程）没有箭头那一段。
test_processes() {
    local line pid
    ls -l /proc/[0-9]*/exe 2>/dev/null | while IFS= read -r line; do
        case "${line##* -> }" in
            "$tree"/.build/*-test-runner* | "$tree"/.build/*.xctest*)
                pid=${line%%/exe -> *}
                echo "${pid##*/proc/}"
                ;;
        esac
    done
}

# 这一遍起的进程：起跑时给它们带上了记号（见下）。别的遍、别的工作树的不在里面。
run_id="$$-$(date +%s%N)"
run_processes() {
    local environ
    grep -lzx "CASTLINK_TEST_RUN=$run_id" /proc/[0-9]*/environ 2>/dev/null | while IFS= read -r environ; do
        environ=${environ#/proc/}
        echo "${environ%/environ}"
    done
}

# 这一遍起的进程里的测试进程（要栈的时候发 SIGQUIT 的对象）。
# 一个带记号的进程都没有：读得了进程的环境的话，就是这一遍起的进程已经都没了（比如收场正好撞上它们刚退出）——
# 那就一个都不算，树下别的遍留下的不归这一遍动。连自己的环境都读不了（没有 /proc 那一套）
# 才退回老办法：这棵树下的测试进程都算。
run_test_processes() {
    local mine pid
    mine=$(run_processes | tr '\n' ' ')
    if [ -z "$mine" ]; then
        [ -r "/proc/$$/environ" ] || test_processes
        return
    fi
    for pid in $(test_processes); do
        case " $mine" in *" $pid "*) echo "$pid" ;; esac
    done
}

# 带了 --skip-build：跑的是上一次构建留下的产物。产物比源文件旧（改了没编、合并了没编，或者编进了另一个
# 构建目录——不同的 --build-system / --scratch-path 各有各的产物），这一遍测的就不是现在这份代码。
# 只提醒、不拦：连跑同一份产物时本来就是旧的。产物目录按传给 swift test 的同一组定位参数去问。
stale_warning=""
case " $* " in
    *" --skip-build "*)
        locating=(--disable-automatic-resolution)
        scratch=""
        previous=""
        for argument in "$@"; do
            case "$previous" in
                --scratch-path | --build-path)
                    locating+=("$previous" "$argument")
                    scratch=$argument
                    ;;
                --build-system | -c | --configuration) locating+=("$previous" "$argument") ;;
            esac
            case "$argument" in
                --scratch-path=* | --build-path=*)
                    locating+=("$argument")
                    scratch=${argument#*=}
                    ;;
                --build-system=* | --configuration=*) locating+=("$argument") ;;
            esac
            previous=$argument
        done
        # 指了一个还不存在的构建目录就不去问了：问一句会让包管理器在那里建目录、检出依赖。
        products=""
        if [ -z "$scratch" ] || [ -d "$scratch" ]; then
            products=$(swift build --show-bin-path "${locating[@]}" 2>/dev/null | tail -1)
        fi
        newest=""
        if [ -n "$products" ] && [ -d "$products" ]; then
            newest=$(find "$products" -maxdepth 1 \( -name '*-test-runner' -o -name '*Tests.so' -o -name '*.xctest' \) \
                -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)
        fi
        if [ -z "$newest" ]; then
            stale_warning="带了 --skip-build，但在 ${products:-${scratch:-（问不到产物目录）}} 里没有找到测试产物。"
        else
            changed=$(find "$tree/Sources" "$tree/Tests" "$tree/Package.swift" -type f -newer "$newest" 2>/dev/null)
            if [ -n "$changed" ]; then
                count=$(printf '%s\n' "$changed" | wc -l)
                examples=$(printf '%s\n' "$changed" | head -3 | sed "s|^$tree/||" | paste -sd '、')
                built=$(date -r "$newest" '+%m-%d %H:%M:%S')
                stale_warning="带了 --skip-build，而测试产物比源文件旧：最新的产物编于 ${built}（${newest#"$tree"/}），之后改过 ${count} 个源文件（如 ${examples}）。这一遍跑的不是现在这份代码。"
            fi
        fi
        ;;
esac

# 每一遍一个新文件（不是把旧文件清空）：上一遍留下的进程要是还活着，它手里那份还开着，清空的话它接着往这一遍
# 的日志里写。旧的改个名留着——平时留一遍；树下还有测试进程活着的时候，它正写着的那一份单独留下。
left_behind=$(test_processes | tr '\n' ' ')
left_note=""
if [ -e "$log" ]; then
    if [ -n "$left_behind" ]; then
        kept="$log.left-$(date '+%m%d-%H%M%S')"
        mv -f "$log" "$kept"
        left_note="这棵树下还有测试进程活着（进程号 ${left_behind% }）：上一遍留下的，多半是挂住了。没有动它；原来的日志（它多半还在往里写）改名留在 $kept。要它各线程的栈：kill -QUIT <进程号>，栈写进它自己的日志。"
    else
        mv -f "$log" "$log.previous"
    fi
elif [ -n "$left_behind" ]; then
    left_note="这棵树下还有测试进程活着（进程号 ${left_behind% }）：上一遍留下的，多半是挂住了。没有动它。要它各线程的栈：kill -QUIT <进程号>。"
fi
# 日志一律按追加方式打开：超时的时候本脚本也往里写，各写各的偏移量会互相盖掉。
: > "$log"
if [ -n "$left_note" ]; then
    {
        echo "== test-with-timeout：警告 ============================================================"
        echo "== $left_note"
        echo "== ================================================================================="
    } | tee -a "$log" >&2
fi

# 留下来的那几类日志（超时的、被中断的、上一遍留下的进程还在写的）一共只留最近 10 份。
prune_kept() {
    ls -1t "$log".timeout-* "$log".interrupted-* "$log".left-* 2>/dev/null | tail -n +11 |
        while read -r old; do rm -f "$old"; done
}

# 把这一遍的日志另抄一份留着（超时、被中断时用）。
keep_copy() {
    local copy="$log.$1-$(date '+%m%d-%H%M%S')"
    cp -f "$log" "$copy" 2>/dev/null || return
    echo "== test-with-timeout：这一遍的日志另留了一份：$copy" | tee -a "$log" >&2
    prune_kept
}
if [ -n "$stale_warning" ]; then
    {
        echo "== test-with-timeout：警告 ============================================================"
        echo "== $stale_warning"
        echo "== ================================================================================="
    } | tee -a "$log" >&2
fi
command_line=$(printf '%q ' swift test "${arguments[@]}")
runner_script=""
if [ -n "$bundles" ]; then
    # 依次起各包的测试进程；进程是被信号结束的，照 swift test 的说法记一行（gate.sh 靠它认「崩了」）。
    products=$(swift build --show-bin-path --disable-automatic-resolution 2>/dev/null | tail -1)
    runner_script=$(mktemp "${TMPDIR:-/tmp}/castlink-bundles.XXXXXX")
    {
        echo "status=0"
        echo "for bundle in ${bundles//,/ }; do"
        # 每个包起之前说一声是哪个包：测试框架自己的输出里没有包名，数结果的脚本靠这一句认哪一段是谁的。
        echo '    echo "== 测试包 $bundle：开始"'
        echo "    runner=$(printf '%q' "$products")/\$bundle-test-runner"
        echo '    if [ ! -x "$runner" ]; then echo "error: 没有这个测试包的产物：$runner"; status=1; continue; fi'
        echo '    "$runner"; code=$?'
        echo '    if [ "$code" -gt 128 ]; then'
        echo "        echo \"error: Process '\$runner' exited with unexpected signal code \$((code - 128))\""
        echo '    fi'
        echo '    [ "$code" -eq 0 ] || status=1'
        # 被要栈的那个信号（SIGQUIT）结束的：有人在收这一遍，后面的包不接着起了。
        echo '    [ "$code" -ne 131 ] || break'
        echo "done"
        echo 'exit $status'
    } > "$runner_script"
    trap 'rm -f "$runner_script"' EXIT
    command_line=$(printf '%q ' bash "$runner_script")
fi
# 这一遍起的进程都带着这个记号（子进程一路继承）：收场时凭它认，不碰别的。只给起的那条命令带上，不放进本脚本
# 自己的环境——不然本脚本随手起的 grep、sleep 也带着它，收场时会把它们也数进去。
if script --version 2>/dev/null | grep -q util-linux; then
    # 伪终端：输出按行到日志。单开一个会话，收场时能整组结束。
    CASTLINK_TEST_RUN="$run_id" ${quit_default[@]+"${quit_default[@]}"} \
        setsid script -qfec "$command_line" /dev/null < /dev/null >> "$log" 2>&1 &
elif [ -n "$runner_script" ]; then
    CASTLINK_TEST_RUN="$run_id" ${quit_default[@]+"${quit_default[@]}"} \
        bash "$runner_script" < /dev/null >> "$log" 2>&1 &
else
    CASTLINK_TEST_RUN="$run_id" ${quit_default[@]+"${quit_default[@]}"} \
        swift test "${arguments[@]}" < /dev/null >> "$log" 2>&1 &
fi
leader=$!

# 这个进程接不接 SIGQUIT：/proc/<进程号>/status 里 SigCgt 的第 3 位。Swift 运行时接着它，才取得了栈。
catches_quit() {
    local mask
    mask=$(sed -n 's/^SigCgt:[[:space:]]*//p' "/proc/$1/status" 2>/dev/null)
    [ -n "$mask" ] && [ $((0x$mask & 4)) -ne 0 ]
}

# 让这一遍还活着的测试进程把各线程的栈打进日志，最多等 $1 秒；然后把这一遍起的进程全部结束。
# 一个进程打完栈，日志里多一句 `Backtrace took`；等的是这句话到齐（或者进程自己没了）。
dump_and_end() {
    local wait_seconds=$1 stuck=$2 pid before taken alive asked=0 deaf="" waited=""
    before=$(grep -c '^Backtrace took' "$log" 2>/dev/null)
    for pid in $stuck; do
        if catches_quit "$pid"; then
            kill -QUIT "$pid" 2>/dev/null && asked=$((asked + 1))
        else
            deaf="$deaf $pid"
        fi
    done
    if [ -n "$deaf" ]; then
        echo "== test-with-timeout：取不了栈：进程$deaf 没有接 SIGQUIT（它起来的时候 SIGQUIT 是「忽略」）。" >> "$log"
    fi
    if [ "$asked" -gt 0 ]; then
        waited="等满了 $wait_seconds 秒，栈还没打完"
        for _ in $(seq 1 $((wait_seconds * 2))); do
            taken=$(($(grep -c '^Backtrace took' "$log" 2>/dev/null) - before))
            if [ "$taken" -ge "$asked" ]; then
                waited="栈打完了（$asked 个进程）"
                break
            fi
            alive=0
            for pid in $stuck; do kill -0 "$pid" 2>/dev/null && alive=1; done
            if [ "$alive" = 0 ]; then
                waited="要了栈的进程都退出了"
                break
            fi
            sleep 0.5
        done
    fi
    end_run "$stuck"
    [ -z "$waited" ] || echo "== test-with-timeout：$waited。" >> "$log"
}

# 把这一遍起的进程全部结束。分几轮收：正要起下一个进程的那一位被结束之前，可能又起了一个。
end_run() {
    local pids pid
    kill -KILL -- "-$leader" 2>/dev/null
    kill -KILL "$leader" 2>/dev/null
    for pid in $1; do kill -KILL "$pid" 2>/dev/null; done
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pids=$(run_processes | tr '\n' ' ')
        [ -n "$pids" ] || break
        for pid in $pids; do kill -KILL "$pid" 2>/dev/null; done
        sleep 0.1
    done
    wait "$leader" 2>/dev/null
}

# 被中断 / 终止：不留下测试进程。先取栈（被人打断的多半正是挂住的那一遍），日志另留一份。
interrupted() {
    local signal=$1 code=$2 stuck
    trap '' INT TERM HUP
    stuck=$(run_test_processes | tr '\n' ' ')
    {
        echo
        echo "== test-with-timeout：收到 SIG${signal}，这一遍到此为止。还活着的测试进程：${stuck:-（没有）}"
        echo "== 下面是它们各线程的栈；打完之后把这一遍起的进程全部结束。"
    } >> "$log"
    dump_and_end 15 "$stuck"
    echo "== test-with-timeout：已结束。" >> "$log"
    keep_copy interrupted
    exit "$code"
}
trap 'interrupted INT 130' INT
trap 'interrupted TERM 143' TERM
trap 'interrupted HUP 129' HUP

deadline=$((SECONDS + seconds))
while kill -0 "$leader" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
        trap '' INT TERM HUP
        stuck=$(run_test_processes | tr '\n' ' ')
        {
            echo
            echo "== test-with-timeout：超过 ${seconds} 秒。还活着的测试进程：${stuck:-（没有）}"
            echo "== 下面是它们各线程的栈；打完之后把这一遍起的进程全部结束。"
        } >> "$log"
        # 等栈写完，最多等 40 秒（一个进程的栈平时三秒上下，机器忙的时候十几秒）。
        dump_and_end 40 "$stuck"
        echo "== test-with-timeout：已结束。" >> "$log"
        keep_copy timeout
        exit 124
    fi
    sleep 0.2
done
wait "$leader"
