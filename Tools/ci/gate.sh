#!/usr/bin/env bash
# 推主干前的那一遍，最后打一行结果。报完成时贴这一行。两种跑法：
#
#   Tools/ci/gate.sh <核> --changed [--base <提交>]   平时进主干前：增量编 → lint → 只跑受影响的测试包
#   Tools/ci/gate.sh <核> [测试时限秒，默认 1500]      全量：从头编 → lint → 全部测试包（装机前，或者要把主干从头核一遍时用）
#
# 都在要推的那个工作树目录里跑（先把自己的提交接到最新主干后面）。例：
#   Tools/ci/gate.sh 0-2 --changed
#   Tools/ci/gate.sh 3-5 2400
#
# `--changed`：改到哪测到哪。和主干（或 `--base` 给的提交）比出改动的文件，按 Package.swift 里的依赖
# 算出受影响的测试包（Tools/ci/affected.py），只跑它们；只改了文档、脚本的一个包也不用跑。
#
# 最后一行长这样（成功时）：
#   gate｜a1b2c3d 从头编｜核 0-2｜2069 过 / 0 败 / 0 跳过（25 个测试包）｜lint 干净｜编译 180 秒、测试 262 秒｜负载 34.2 → 14.4｜01-15 08:00
#   gate｜8345845 增量编｜核 0-2｜受影响 11 / 27 个测试包｜1502 过 / 0 败 / 0 跳过（11 个测试包）｜lint 干净｜持锁 26 处｜编译 35 秒、测试 96 秒｜负载 3.1 → 3.4｜01-15 08:10
# 有失败、测试进程崩了、超时，都写在这一行里，下面再列出是哪几条；日志在 .build/gate/ 下。
# 退出码：全过、lint 干净、持锁的地方没有多出来为 0；有失败、测试结果数不出来、lint 不过或持锁的地方多了为 1；编译不过为 4；超时为 124；
# 跑测试时被中断 / 终止为 128 + 信号号（那一行写「被中断」，这一遍起的测试进程会先收掉）。
#
# 测试日志 `.build/gate/test.log` 每一遍是一个新文件，上一遍的在 `test.log.previous`；超时、被中断的那一遍另留一份
# `test.log.timeout-<月日-时分秒>` / `test.log.interrupted-…`（带各线程的栈），起跑时树下还有上一遍留下的测试进程
# 的话，它的日志留在 `test.log.left-…`（Tools/ci/test-with-timeout.sh 开头有说明）。
#
# 「持锁 N 处」：握着锁进并发运行时的地方（Tools/ci/audit-locks.py），和登记的那一份（Tools/ci/locks-baseline.txt）对。
# 多出来一处就不过，那一段写成「持锁 28 处，比登记的多 1 处」，上面列出是哪一处（文件、行号）；少了照过，提醒把登记
# 去掉。全量那一遍对得上时不写这一段（那一行的样子不变），多了照样不过。
# 别的几样登记在册、只降不升的写法（Tools/ci/registered.py）同样对一遍：多出来一处也不过，那一行多一段
# 「登记在册的写法多了：<哪一样> N 处」，上面列出是哪一处；对得上时那一行不变。
# 工作树本身也查两样（Tools/ci/tree_checks.py）：Sources / Tests 下有被 .gitignore 忽略的文件（照样编、照样测，
# 可是进不了提交）、检出的是主干分支本身。有就不过，那一行多一段「被 .gitignore 忽略的源文件 N 个」之类。
# 「台子兜底 N 条用例」：有用例等一个被取消的任务收尾时没人拨钟，假链路以 3 秒真实宽限期兜底收场。不算红，
# 上面列出是哪几条；没有时那一行不变。
# 「N 跳过」：跳过的不算红，上面逐条列出是哪几条（「跳过：<用例>」）——该跑的悄悄变成跳过，个数里看不出是谁。
# 会跳过的写法（XCTSkip…）本身是登记在册的一样（上面那一条，Tools/ci/skips-baseline.txt）：新写一处门禁不过。
# 要跑的测试包逐个对（Tools/ci/gate_summary.py）：每个都得起了、报了总数、至少跑了一条。对不上的列在上面
# （「测试包没跑 / 没报总数 / 一条用例都没有：<包>」），算不过——一个测试进程什么都没跑就正常退出，不能算过。
# 确实该是空的包（用例整个被条件编译掉）明着写在 Tools/ci/empty-bundles.txt 里；它在要跑的包里时，那一行多一段
# 「<包> 在这台机器上 0 条，要过 Mac」。名单上的包跑出了用例同样不过（「名单过期」）。全量那一遍 `swift test` 的
# 输出里没有包名：跑完之后把编好的测试程序逐个只列不跑，各包报的总数和列出来的条数得是同一组数。
# 「脚本用例跳过：<哪一组> N 条」：门禁自己的脚本用例（Tools/ci/tests、Tools/xcode/tests、Tools/ci/script-tests）里
# 有被跳过的（这台机器上缺它要的东西）。同样不算红；哪几条、为什么，带 -v 单跑那一组看。没有跳过时那一行不变。
#
# 全量为什么从头编：合进来的改动要是变了某个结构体 / 枚举的布局，增量构建有时不重编依赖它的测试目标，
# 链接照样通过，运行时拿旧布局去读——撞到过必崩的，更糟的是不崩、读到错位的字段而用例照过，那样一遍绿不算数。
# 因此全量构建会先删除中间产物和产物目录（依赖的检出与缓存留着），3 个核约 4 分钟。
# `--changed` 不删：它图的是快，上面那种情况由全量那一遍兜着。
#
# 几点规矩：
# - 编译和测试都限在给定的核上（几个人共用一台机器时各用各的核）。
# - 工作树里有没提交的改动（改了的、暂存的、新加还没跟踪的，仓库里哪儿的都算；被忽略的文件不算）时照跑，
#   但那一行里的提交号后面会标出来——它测的不是那个提交（`--changed` 算受影响的测试包时把没提交的改动也算上）。
# - 同一个工作树里不要同时跑两份。
set -u

usage() {
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}
cores=""
limit=""
changed=0
# 主干叫什么：环境变量 CASTLINK_TRUNK，没给就是 origin/main——克隆下来的那一份里远端的主干（Tools/ci 下四个
# 脚本是同一个取法）。主干是本仓库里的一条分支的（几棵工作树共用一个仓库），给分支名。
base="${CASTLINK_TRUNK:-origin/main}"
while [ $# -gt 0 ]; do
    case "$1" in
        --changed) changed=1 ;;
        --base)
            shift
            base=${1:-}
            [ -n "$base" ] || { echo "--base 后面要跟一个提交" >&2; exit 2; }
            ;;
        -*) echo "不认识的参数：$1" >&2; usage ;;
        *)
            if [ -z "$cores" ]; then
                cores=$1
            elif [ -z "$limit" ]; then
                limit=$1
            else
                echo "多出来的参数：$1" >&2
                usage
            fi
            ;;
    esac
    shift
done
[ -n "$cores" ] || usage
limit=${limit:-1500}
# 按实际限定的核数给 swift build 传 -j：不给时 SwiftPM 按整机核数开并行编译，
# 钉在少数核上会造成多倍超卖与内存峰值暴涨。
jobs=$(taskset -c "$cores" nproc 2> /dev/null)
if ! [[ "$jobs" =~ ^[1-9][0-9]*$ ]]; then
    echo "无效的核范围：$cores（taskset -c \"$cores\" nproc 失败）" >&2
    exit 2
fi
tree=$(pwd -P)
if [ ! -f "$tree/Package.swift" ] || [ ! -x "$tree/Tools/ci/test-with-timeout.sh" ]; then
    echo "要在仓库的工作树目录里跑（这里没有 Package.swift 或 Tools/ci/test-with-timeout.sh）" >&2
    exit 2
fi

unset LD_LIBRARY_PATH
commit=$(git rev-parse --short HEAD 2> /dev/null || echo "未知提交")
# 工作树里有没提交的东西（改了的、暂存的、新加还没跟踪的；被忽略的不算）就标出来：这一遍测的不只是那个提交。
# 仓库里哪儿的都算——lint、脚本用例、各样核对读的是整棵树，不只是 Sources 和 Tests。
if [ -n "$(git status --porcelain 2> /dev/null)" ]; then
    commit="$commit+有未提交的改动"
fi
logs="$tree/.build/gate"
mkdir -p "$logs"
build_log="$logs/build.log"
lint_log="$logs/lint.log"
test_log="$logs/test.log"
load_before=$(cut -d' ' -f1 /proc/loadavg 2> /dev/null || echo "?")
stamp=$(date '+%m-%d %H:%M')
if [ "$changed" -eq 1 ]; then how="增量编"; else how="从头编"; fi

finish() {
    # $1 结果那一段；$2 退出码
    local load_after
    load_after=$(cut -d' ' -f1 /proc/loadavg 2> /dev/null || echo "?")
    echo "gate｜$commit $how｜核 $cores｜$1｜负载 $load_before → $load_after｜$stamp"
    exit "$2"
}

# 「改到哪测到哪」：先算出受影响的测试包（算不出来就不往下跑，免得白编一遍）。
scope=""
bundles=""
locks=""
if [ "$changed" -eq 1 ]; then
    # 先收下 affected.py 的退出码，再把名字拼成一行。接在管道后面拼的话看到的是后一段的退出码（总是 0）：
    # 基准是一条不存在的分支时 affected.py 失败了，这里却当成「一个测试包也不受影响」，一条用例不跑照样报过。
    if ! bundle_names=$(python3 Tools/ci/affected.py --base "$base" --format names); then
        finish "算不出受影响的测试包（Tools/ci/affected.py 失败，基准 $base）" 2
    fi
    bundles=$(printf '%s\n' "$bundle_names" | paste -sd, -)
    python3 Tools/ci/affected.py --base "$base" > "$logs/affected.txt" 2>&1
    grep -v '^swift test' "$logs/affected.txt"
    scope="受影响 $(sed -n '1s/.*受影响的测试包 \([0-9]* \/ [0-9]*\) 个.*/\1/p' "$logs/affected.txt") 个测试包｜"
fi

# 握着锁进并发运行时的地方，和登记的那一份对：多出来一处就不过。原来只把数打在那一行里、不拦，漏过一次
# （有一笔 26 → 27，握着锁起任务，作者和评审都没看见那个数变了）。
locks_log="$logs/locks.log"
python3 Tools/ci/audit-locks.py Sources Tests App --baseline Tools/ci/locks-baseline.txt > "$locks_log" 2>&1
locks_status=$?
locks_count=$(sed -n '$s/^共 \([0-9]*\) 处.*/\1/p' "$locks_log")
locks_failed=0
if [ "$locks_status" -eq 1 ] && [ -n "$locks_count" ]; then
    locks_failed=1
    grep '^多出来：' "$locks_log" | cut -c1-300
    echo "（握着锁进并发运行时的地方比登记的多了：改掉，或者照 Tools/ci/locks-baseline.txt 开头说的登记进去）"
    locks="｜持锁 $locks_count 处，比登记的多 $(grep -c '^多出来：' "$locks_log") 处"
elif [ "$locks_status" -ne 0 ] || [ -z "$locks_count" ]; then
    locks_failed=1
    locks="｜持锁的地方没数成（见 $locks_log）"
else
    [ "$changed" -eq 1 ] && locks="｜持锁 $locks_count 处"
    locks_gone=$(grep -c '^少了：' "$locks_log")
    if [ "$locks_gone" -gt 0 ]; then
        grep '^少了：' "$locks_log" | cut -c1-300
        echo "（上面 $locks_gone 处已经没有了，把登记去掉：python3 Tools/ci/audit-locks.py Sources Tests App --write-baseline Tools/ci/locks-baseline.txt）"
        [ "$changed" -eq 1 ] && locks="$locks（登记里多着 $locks_gone 处，请去掉）"
    fi
fi

# 别的几样登记在册、只降不升的写法（用例里拿闹钟在不在当条件……见 Tools/ci/registered.py）：同样多出来一处就不过。
registered_log="$logs/registered.log"
python3 Tools/ci/registered.py > "$registered_log" 2>&1
registered_status=$?
registered=""
if [ "$registered_status" -eq 1 ]; then
    locks_failed=1
    grep '^多出来（' "$registered_log" | cut -c1-300
    grep '多出 [0-9]* 处' "$registered_log" | cut -c1-600
    registered="｜登记在册的写法多了：$(sed -n 's/^多出来（\([^）]*\)）.*/\1/p' "$registered_log" | sort | uniq -c | awk '{printf "%s%s %s 处", sep, $2, $1; sep="、"}')"
elif [ "$registered_status" -ne 0 ]; then
    locks_failed=1
    cut -c1-300 "$registered_log"
    registered="｜登记在册的写法没对成（见 $registered_log）"
elif grep -q '^少了（' "$registered_log"; then
    grep '^少了（' "$registered_log" | cut -c1-300
    grep '少了 [0-9]* 处' "$registered_log" | cut -c1-300
fi
locks="$locks$registered"

# 这棵树本身对不对（Tools/ci/tree_checks.py）：Sources / Tests 下有被 .gitignore 忽略的文件——照样编、照样测，
# 可是进不了提交，推上去的是缺文件的一笔；或者检出的就是主干分支本身。哪一样都不过。
tree_log="$logs/tree.log"
python3 Tools/ci/tree_checks.py > "$tree_log" 2>&1
tree_status=$?
if [ "$tree_status" -eq 1 ]; then
    locks_failed=1
    sed '$d' "$tree_log" | cut -c1-300 | head -n 30
    locks="$locks｜$(tail -n 1 "$tree_log")"
elif [ "$tree_status" -ne 0 ]; then
    locks_failed=1
    cut -c1-300 "$tree_log"
    locks="$locks｜工作树没查成（见 $tree_log）"
fi

# 可选的本地额外检查：设置了 CASTLINK_LOCAL_CHECK 时调用，把基准提交传给它；没设就跳过。
if [ -n "${CASTLINK_LOCAL_CHECK:-}" ]; then
    local_check_log="$logs/local-check.log"
    if [ ! -x "$CASTLINK_LOCAL_CHECK" ]; then
        echo "本地检查不可执行：$CASTLINK_LOCAL_CHECK"
        locks_failed=1
        locks="$locks｜本地检查未执行"
    else
        "$CASTLINK_LOCAL_CHECK" --base "$base" > "$local_check_log" 2>&1
        local_check_status=$?
        if [ -s "$local_check_log" ]; then
            head -n 40 "$local_check_log" | cut -c1-300
            local_check_lines=$(wc -l < "$local_check_log")
            if [ "$local_check_lines" -gt 40 ]; then
                echo "（本地检查共 $local_check_lines 行，完整输出见 $local_check_log）"
            fi
        fi
        if [ "$local_check_status" -ne 0 ]; then
            locks_failed=1
            locks="$locks｜本地检查未通过（见 $local_check_log）"
        fi
    fi
fi

# 一、编译。全量先删掉中间产物从头编；`--changed` 增量编。
if [ "$changed" -eq 0 ]; then
    rm -rf "$tree/.build/out/Intermediates.noindex" "$tree/.build/out/Products"
fi
build_started=$(date +%s)
if ! taskset -c "$cores" swift build -j "$jobs" --build-tests --disable-automatic-resolution > "$build_log" 2>&1; then
    grep -E "error:" "$build_log" | cut -c1-300 | sort -u | head -10
    echo "（编译日志：$build_log）"
    finish "${scope}编译不过（$(($(date +%s) - build_started)) 秒）" 4
fi
build_seconds=$(($(date +%s) - build_started))

# 二、lint：格式，界面文字里不出现第三方名称，第三方依赖声明对齐 Package.resolved，调试用的启动
# 参数只在调试构建里读、都写进了文档（Tools/ci/check-debug-arguments.py，Mac 上的用例调的是同一份）。
# Tools/xcode 下会动手机的那几个脚本（重开 App 的门、装机的时限）也有用例，在 Tools/xcode/tests：拿假的 xcrun
# 走，有几条要等命令超时，十来秒——全量时跑，`--changed` 时只在这次动了这些脚本的时候跑。
taskset -c "$cores" swift format lint --strict --configuration .swift-format -r Sources Tests Package.swift > "$lint_log" 2>&1
format_status=$?
python3 Tools/ci/ui-names.py >> "$lint_log" 2>&1
names_status=$?
python3 Tools/ci/check-third-party-notices.py >> "$lint_log" 2>&1
notices_status=$?
python3 Tools/ci/check-debug-arguments.py >> "$lint_log" 2>&1
arguments_status=$?
# 跑一组脚本用例，输出接进 lint 的记录。这一组里跳过了几条记下来，写进那一行：跳过的没有验任何东西，而
# 原来只看退出码——跳过只留在记录里（末行「OK (skipped=3)」），那一行照样是「lint 干净」。
script_skips=""
script_tests() {
    local directory=$1 output status skipped
    output=$(python3 -m unittest discover -s "$directory" 2>&1)
    status=$?
    printf '%s\n' "$output" >> "$lint_log"
    # 末尾那一行是 OK / FAILED / NO TESTS RAN，后面括号里带 skipped=N 的就是跳过了 N 条。
    skipped=$(printf '%s\n' "$output" | grep -E '^(OK|FAILED|NO TESTS RAN)' | tail -n 1 |
        sed -n 's/.*skipped=\([0-9][0-9]*\).*/\1/p')
    if [ -n "$skipped" ]; then
        script_skips="$script_skips${script_skips:+、}$directory $skipped 条"
    fi
    return "$status"
}
# 门禁自己的小工具的用例（登记在册的写法和登记的对、调试启动参数那条检查），几毫秒。
script_tests Tools/ci/tests
ci_status=$?
# 这次动没动给的这些路径：和基准比有差别（提交了的、改了没提交的、暂存的），或者下面有新加还没跟踪的文件
# （`git diff` 看不到没跟踪的——新写的一份用例还没 `git add` 就先跑一遍的话，它自己那一组不会跑）。
touched() {
    git diff --name-only "$base" -- "$@" | grep -q . ||
        git ls-files --others --exclude-standard -- "$@" | grep -q .
}
device_status=0
if [ "$changed" -eq 0 ] || touched Tools/xcode; then
    script_tests Tools/xcode/tests
    device_status=$?
fi
# 跑测试的那个脚本怎么收场（被终止时不留下测试进程、日志一遍一个文件、上一遍留下的进程不动），用例在
# Tools/ci/script-tests：拿假的工作树走，要等脚本自己半秒一拍的轮询，几秒——同样全量时跑，`--changed` 时只在
# 这次动了这两个脚本的时候跑。同一个目录里还有「门禁过了才推」那只脚本的用例（动了 push-when-green.sh 时跑），
# 和「用例卡住时测试进程自己打现场、结束」的整条路（test_stall_watch.py，拿刚编出来的测试程序走，几秒）：
# 动了它那几个文件时也跑。
scripts_status=0
if [ "$changed" -eq 0 ] ||
    touched Tools/ci/test-with-timeout.sh Tools/ci/gate.sh Tools/ci/script-tests \
        Tools/ci/push-when-green.sh \
        Tools/ci/gate_summary.py Sources/Simulation/StallWatch.swift Tests/CastLinkCoreTests/StallWatchTests.swift \
        'Tests/*/TestWaiting.swift'; then
    script_tests Tools/ci/script-tests
    scripts_status=$?
fi
if [ "$format_status" -eq 0 ] && [ "$names_status" -eq 0 ] && [ "$notices_status" -eq 0 ] &&
    [ "$arguments_status" -eq 0 ] && [ "$ci_status" -eq 0 ] &&
    [ "$device_status" -eq 0 ] && [ "$scripts_status" -eq 0 ]; then
    lint="lint 干净"
    lint_failed=0
else
    lint="lint 不过（$(grep -c ": warning:\|: error:" "$lint_log") 处，见 $lint_log）"
    [ "$arguments_status" -eq 0 ] || lint="$lint｜调试启动参数不对"
    [ "$ci_status" -eq 0 ] || lint="$lint｜Tools/ci/tests 的用例不过"
    [ "$device_status" -eq 0 ] || lint="$lint｜Tools/xcode/tests 的用例不过"
    [ "$scripts_status" -eq 0 ] || lint="$lint｜Tools/ci/script-tests 的用例不过"
    lint_failed=1
fi
# 脚本用例里有跳过的：不算红，那一行里写出是哪一组、几条。
if [ -n "$script_skips" ]; then
    echo "（脚本用例有跳过的：${script_skips}。哪几条、为什么跳过：python3 -m unittest discover -v -s <那一组的目录>）"
    lint="$lint｜脚本用例跳过：$script_skips"
fi
# lint 不过、持锁的地方多了，哪一样都算不过。
[ "$locks_failed" -eq 0 ] || lint_failed=1

# 三、限核跑测试：全量，或者只跑受影响的那几个包。
if [ "$changed" -eq 1 ] && [ -z "$bundles" ]; then
    finish "${scope}没有要跑的用例｜$lint$locks｜编译 $build_seconds 秒" "$lint_failed"
fi
test_started=$(date +%s)
# 测试放到后台等：这一遍门禁被中断 / 终止（Ctrl-C、kill、终端没了）时，把那一声转给跑测试的脚本，它把自己起的
# 测试进程收掉（先取栈、日志另留一份）再退出。原来是前台跑的：门禁被 kill 之后跑测试的脚本和测试进程都留下来
# 接着跑，下一遍门禁和它往同一个日志里写（有一次的现场就是这么没的）。
if [ "$changed" -eq 1 ]; then
    # 一个包整包跑，直接起各包的测试进程（`swift test --filter` 匹配到几千条时一条也跑不了，见那个脚本的说明）。
    taskset -c "$cores" "$tree/Tools/ci/test-with-timeout.sh" "$limit" "$test_log" --bundles "$bundles" --skip-build \
        > /dev/null 2>&1 &
else
    taskset -c "$cores" "$tree/Tools/ci/test-with-timeout.sh" "$limit" "$test_log" --skip-build > /dev/null 2>&1 &
fi
tests_pid=$!
# 转过去的一律是 TERM：后台起的命令天生不理 INT（没有作业控制的 shell 给它设成了忽略，它自己也改不回来）。
interrupted_by=""
trap 'interrupted_by=${interrupted_by:-INT:130}; kill -TERM "$tests_pid" 2> /dev/null' INT
trap 'interrupted_by=${interrupted_by:-TERM:143}; kill -TERM "$tests_pid" 2> /dev/null' TERM
trap 'interrupted_by=${interrupted_by:-HUP:129}; kill -TERM "$tests_pid" 2> /dev/null' HUP
while :; do
    wait "$tests_pid"
    code=$?
    # 被信号打断的 wait 也返回 128 以上，而跑测试的脚本还在收场：接着等它。
    if [ "$code" -gt 128 ] && kill -0 "$tests_pid" 2> /dev/null; then continue; fi
    break
done
trap - INT TERM HUP
test_seconds=$(($(date +%s) - test_started))
# 起跑时这棵树下还有上一遍留下的测试进程：跑测试的脚本没动它，日志也分开了；这里把那句话打出来。
grep -m1 '^== 这棵树下还有测试进程活着' "$test_log" 2> /dev/null | sed 's/^== /（注意：/; s/$/）/'
if [ -n "$interrupted_by" ]; then
    kept=$(ls -1t "$test_log".interrupted-* 2> /dev/null | head -1)
    echo "（测试日志：${kept:-$test_log}；被打断时还活着的测试进程各线程的栈在日志末尾）"
    finish "${scope}被中断（SIG${interrupted_by%%:*}）：这一遍起的测试进程已经收掉，跑了 $test_seconds 秒" "${interrupted_by##*:}"
fi

# 结果数不出来就不过。数结果的脚本自己失败了（日志读不了、脚本坏了）、或者头一行不是那几个数：败 / 崩 /
# 没跑完 / 卡住这些明细就都没了，只剩测试进程的退出码把关——原来这样也照过，那一行里个数那一段是空的。
uncounted=0
uncounted_why="Tools/ci/gate_summary.py 失败，或者打出来的不是那几个数"
summary=""
if [ "$changed" -eq 1 ]; then
    # 要跑的包逐个对：起了、报了总数、至少跑了一条（该是空的在名单里）。对不上的列在明细里，算不过。
    summary=$(python3 "$tree/Tools/ci/gate_summary.py" "$test_log" --bundles "$bundles" \
        --empty "$tree/Tools/ci/empty-bundles.txt" --platform "$(uname -s)") || uncounted=1
else
    # 全量那一遍是 `swift test` 自己起各个包，输出里没有包名，按名字对不了。跑完之后把编好的测试程序逐个
    # 只列不跑，拿到「包名、该有几条」交给数结果的脚本：各包报的总数和列出来的是不是同一组数（少报一个包就
    # 对不上），列出来一条都没有的是不是正好是名单上的那几个。包名取包描述里的全部测试包。
    listed="$logs/listed.txt"
    : > "$listed"
    if all_bundles=$(python3 Tools/ci/affected.py --all --format names); then
        products=$(swift build --show-bin-path --disable-automatic-resolution 2> /dev/null | tail -n 1)
        for bundle in $all_bundles; do
            # 头一句是「Listing N tests in …」；只有一条用例时测试框架写的是单数（「Listing 1 test in …」）。
            count=$("$products/$bundle-test-runner" --list-tests 2> /dev/null |
                sed -n 's/^Listing \([0-9][0-9]*\) tests\{0,1\} in .*/\1/p' | head -n 1)
            printf '%s\t%s\n' "$bundle" "${count:-?}" >> "$listed"
        done
        summary=$(python3 "$tree/Tools/ci/gate_summary.py" "$test_log" --listed "$listed" \
            --empty "$tree/Tools/ci/empty-bundles.txt" --platform "$(uname -s)") || uncounted=1
    else
        uncounted=1
        uncounted_why="问不到全部测试包的名字：Tools/ci/affected.py --all 失败"
    fi
fi
counts=$(printf '%s\n' "$summary" | head -1)
case "$counts" in
    *" 过 / "*" 败 / "*" 跳过（"*" 个测试包）") ;;
    *) uncounted=1 ;;
esac
if [ "$uncounted" -eq 1 ]; then
    summary=""
    counts="测试结果没数成（$uncounted_why）"
fi
# 「台子兜底」「跳过」「空包」不算红，和败、崩、没跑完分开列（见 gate_summary.py 开头）。
backstops=$(printf '%s\n' "$summary" | tail -n +2 | grep '^台子兜底：')
skips=$(printf '%s\n' "$summary" | tail -n +2 | grep '^跳过：')
empties=$(printf '%s\n' "$summary" | tail -n +2 | grep '^空包：')
details=$(printf '%s\n' "$summary" | tail -n +2 | grep -v '^台子兜底：\|^跳过：\|^空包：')
timing="编译 $build_seconds 秒、测试 $test_seconds 秒"
# 名单上的空包（Tools/ci/empty-bundles.txt）这一遍在要跑的包里：那一行里说出来——个数里算着它这一个包，
# 可它在这台机器上一条用例都没有，读的人别以为它也跑了。
if [ -n "$empties" ]; then
    counts="$counts｜$(printf '%s\n' "$empties" | sed 's/^空包：//' | awk '{printf "%s%s", sep, $0; sep="、"}') 在这台机器上 0 条，要过 Mac"
fi

[ -n "$details" ] && printf '%s\n' "$details"
[ -n "$skips" ] && printf '%s\n' "$skips"
backstop_note=""
if [ -n "$backstops" ]; then
    printf '%s\n' "$backstops"
    echo "（以上用例等待已取消任务收尾时未推进虚拟时钟，假链路以 3 秒真实宽限期兜底结束，不计失败；如属你负责的用例，请在取消前或等待收尾期间推进虚拟时钟覆盖宽限期，或改用真实时钟）"
    backstop_note="｜台子兜底 $(printf '%s\n' "$backstops" | wc -l) 条用例"
fi
if [ "$code" -eq 124 ]; then
    kept=$(ls -1t "$test_log".timeout-* 2> /dev/null | head -1)
    echo "（测试日志：$test_log；超时前各线程的栈在日志末尾${kept:+；另留了一份不会被下一遍清掉的：$kept}）"
    finish "${scope}超时（$limit 秒）：$counts｜$lint$locks$backstop_note｜$timing" 124
fi
if [ "$code" -ne 0 ] || [ -n "$details" ] || [ "$uncounted" -eq 1 ]; then
    echo "（测试日志：$test_log）"
    finish "$scope$counts｜$lint$locks$backstop_note｜$timing" 1
fi
finish "$scope$counts｜$lint$locks$backstop_note｜$timing" "$lint_failed"
