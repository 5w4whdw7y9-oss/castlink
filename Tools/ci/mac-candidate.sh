#!/bin/bash
# 在 Mac 上把一个候选提交编一遍，只编不签：SwiftPM 整包（含全部测试目标）→ 点名的测试类 → 整个 App 对 iOS 真机
# 不签名地编。只在 Mac 上才编得到的代码——App/、Sources/AppUI、苹果专属的模块、写在
# #if canImport(ObjectiveC / SwiftUI / Network / Security …) 里的——推主干之前先过这一遍：Linux 的 gate 对它们
# 是瞎的，绿了不算数：一行只在苹果平台上编的代码哪怕让编译器崩溃，Linux 的 gate 照样是绿的。
#
# 用法（在 Linux 上自己的工作树里；放 tmux 里跑，一遍 1–5 分钟，前面有人在编要排队）：
#   Tools/ci/mac-candidate.sh <谁，如 carol> <提交> ['<测试类名的正则，如 FooTests|BarTests>']
#   不给正则：只编，不跑用例。别拿 '.' 之类当正则——那是在 Mac 上跑全量。
#   环境变量 MAC_LOG：完整输出写到哪（默认 /tmp/mac-candidate-<谁>-<短号>.log）。
#   环境变量 MAC_TEST_LIMIT：点名的用例最多跑多少秒（默认 300），到点就结束，不占着队（结果那一行写「超时」）。
#
# `mac-candidate｜` 开头的那一行是结果，原样贴进报告（报告里写「Mac：编过（提交号）」的依据就是它）；它下面是
# 编译器崩在哪、用例败的原话（有的话）和完整输出在哪：
#   mac-candidate｜1a2b3c4｜SwiftPM：过（182 秒）｜用例：实际跑了 5 条（1 个类：FooTests），0 败，0 跳过｜App：编过（41 秒）
# 退出码：都过 0；有一段不过 1；这次没跑 75（排了一个小时没轮到，或者 Mac 的负载一直没降下来）；连不上 Mac 255。
#
# 它做的事和守的规矩：
# - 候选推到 Mac 上的镜像，名字是 <谁>/candidate-<短号>。不动镜像上的主干。
# - 只用 Mac 上的 ~/castlink-src（mac-swiftpm.sh 的工作副本）。签名装机另用的那份工作副本（它的构建目录里有
#   带私钥的包）和 ~/castlink-follow（mac-follow 用）不碰。不签名、不放配件身份、不碰手机、不用 sudo、不装东西。
# - 读真配件身份的用例不在这里跑：CASTLINK_MFI_DIR 指到一个不存在的目录，那两条用例自己会跳过
#   （证书目录只由打包脚本读）。
# - 经 Tools/ci/mac-run.sh 排队：Mac 上同一时刻只跑一份重活。
# - ~/castlink-src 是几个人共用的。里面留着别人没提交的改动、或者源码目录里多出了文件时不编（编出来的不是这一笔），
#   结果那一行写「没编：…工作副本不干净」，下面列出是哪几处；不替人清。
# - 编译器自己崩溃的时候没有 error: 行，这里把 Assertion failed 和崩在哪一句一起带出来。
# - 点名的用例有败的：结果那一行下面跟着断言的原话（哪个文件第几行、期望的和实际的），最多 20 行。
# - 点名的类一个都不能落空：正则里并列的每一个（`甲|乙`、`^(甲|乙)\.` 这两种写法拆得开）都要匹配到至少一条
#   实际跑了的用例，有一个没匹配到（多半是名字写错了）就不算过；结果那一行里写出跑了哪几个类（最多列 6 个）。
set -u

if [ $# -lt 2 ] || [ $# -gt 3 ]; then
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
who=$1
commit=$2
filter=${3:-}
here=$(cd "$(dirname "$0")" && pwd -P)
# Mac 的 ssh 地址不写在仓库里：环境变量 MAC_HOST 或 CASTLINK_MAC_HOST；都没有就读仓库本地的 git 配置
# castlink.macHost（`git config castlink.macHost <用户@主机>` 记一次，同一个仓库的各棵工作树都读得到）。
mac="${MAC_HOST:-${CASTLINK_MAC_HOST:-$(git -C "$(dirname "$0")" config --get castlink.macHost 2> /dev/null)}}"
if [ -z "$mac" ]; then
    echo "mac-candidate：不知道 Mac 的 ssh 地址。设环境变量 CASTLINK_MAC_HOST=<用户@主机>，或者记一次：git config castlink.macHost <用户@主机>" >&2
    exit 2
fi
options=(-o ConnectTimeout=8 -o BatchMode=yes)

short=$(git rev-parse --short "$commit" 2> /dev/null) || {
    echo "不认识这个提交：$commit"
    exit 2
}
ref="$who/candidate-$short"
log="${MAC_LOG:-/tmp/mac-candidate-$who-$short.log}"
# 点名的那几个测试类最多跑多久。卡住的用例到点就被结束，不会占着 Mac 的队（mac-swiftpm.sh 自己的默认是 2400 秒：
# 一条在 Mac 上不返回的用例能占着队这么久，后面排着的都得等，或者靠人手去结束）。
limit="${MAC_TEST_LIMIT:-300}"

git push -q -f mac "$commit:refs/heads/$ref" || {
    echo "推不到 Mac 的镜像（remote 叫 mac）"
    exit 255
}
# Mac 上用的 mac-swiftpm.sh 每次带过去；先写临时文件（名字带进程号，两个人同时带也不撞）再改名，正在跑着旧文件的
# 人不受影响。
ssh "${options[@]}" "$mac" \
    'mkdir -p ~/castlink-setup && incoming=~/castlink-setup/.mac-swiftpm.incoming.$$ && cat > "$incoming" && chmod +x "$incoming" && mv -f "$incoming" ~/castlink-setup/mac-swiftpm.sh' \
    < "$here/mac-swiftpm.sh" || {
    echo "mac-candidate｜${short}｜没跑（连不上 Mac：往那边送脚本的那一步没成）"
    exit 255
}

if [ -n "$filter" ]; then
    how="CLEAN=0 FILTER='$filter'"
else
    how="CLEAN=0 ONLY=build"
fi
echo "START $(date '+%m-%d %H:%M:%S') ${ref}（${who}）${filter:+，用例 $filter}" > "$log"
"$here/mac-run.sh" "$who" "
mkdir -p ~/castlink-setup/logs
out=~/castlink-setup/logs/$who-$short
$how CASTLINK_MFI_DIR=/var/empty/castlink-no-identity ~/castlink-setup/mac-swiftpm.sh origin/$ref $limit > \$out.out 2>&1
echo \"swiftpm-rc=\$?\"
grep -E '编译：|测试：' \$out.out
if grep -q '^工作副本不干净' \$out.out; then
    # mac-swiftpm.sh 没编就停了（那份共用的工作副本里留着别人的东西）：后面的都不做，原话带回去。
    sed -n '/^工作副本不干净/,\$p' \$out.out | head -12
    exit 0
fi
if ! grep -q '编译：' \$out.out; then
    # mac-swiftpm.sh 连编译那一步都没走到（取不到、检出不了这一笔）：工作副本还停在上一个人的提交上，
    # 照着它去读日志、去编 App，带回来的是别人那一笔的结果。到这里为止，原话带回去。
    echo 'not-checked-out=1'
    tail -5 \$out.out
    exit 0
fi
head=\$(cd ~/castlink-src && git rev-parse --short HEAD)
build=~/castlink-setup/logs/swiftpm-\$head-build.txt
tests=~/castlink-setup/logs/swiftpm-\$head-test.txt
echo '--- 编译错误（去重）'
grep -E ' error: ' \$build | sed 's|.*/castlink-src/||' | sort -u | head -40
grep -E 'Assertion failed|^[0-9]+\\.[[:space:]]+While .* at \\[' \$build | sed 's|/Users/[^/]*/castlink-src/||g' | sort -u | head -6
if [ -n '$filter' ] && [ -f \$tests ] && grep -q '测试：' \$out.out; then
    echo '--- 测试类'
    grep -E \"^Test Suite '[A-Za-z0-9]+' (passed|failed)\" \$tests | sed -E 's/ at .*//' | sort -u
    grep -E 'Executed [0-9]+ tests?,' \$tests | tail -1
    echo '--- 跳过的'
    grep -E '^Test Case .* skipped' \$tests | sed -E 's/ \\(.*//'
    echo '--- 失败的'
    grep -E '^Test Case .* failed' \$tests | sed -E 's/ \\(.*//' | sort -u | head -30
    echo '--- 失败的原话'
    grep -E ': error: ' \$tests | sed 's|.*/castlink-src/||' | cut -c1-300 | head -20
    echo '--- 原话完'
    grep -m1 '^!!! 超过' \$tests
    echo '--- 跑了的用例'
    grep -E \"^Test Case '-\\[[^ ]+ [^]]+\\]' started\" \$tests | sed -E \"s|^Test Case '-\\[([^ ]+) ([^]]+)\\]' started.*|\\1/\\2|\"
    echo '--- 用例完'
    if grep -qE 'Fatal error:|exited with unexpected signal' \$tests; then
        echo 'test-crashed=1'
        grep -E 'Fatal error:' \$tests | sed 's|.*/castlink-src/||' | cut -c1-200 | sort -u | head -3
        grep -E '^Test Case .* started' \$tests | tail -1 | sed -E 's/ started.*/ 跑到一半/'
    fi
fi
cd ~/castlink-src && git checkout -q --detach origin/$ref
Tools/xcode/build-ios.sh > \$out-app.out 2>&1
echo \"app-rc=\$?\"
tail -30 \$out-app.out
grep -E 'Assertion failed|^[0-9]+\\.[[:space:]]+While .* at \\[' .build/xcode/build.log | sed 's|/Users/[^/]*/castlink-src/||g' | sort -u | head -6
grep -A4 'The following build commands failed' .build/xcode/build.log | sed 's|/Users/[^/]*/castlink-src/||g' | head -6
" >> "$log" 2>&1
code=$?
echo "MACRUN-DONE rc=$code $(date '+%m-%d %H:%M:%S')" >> "$log"
if [ $code -eq 75 ] || [ $code -eq 255 ]; then
    echo "mac-candidate｜${short}｜没跑（mac-run 退出码 ${code}：75 是排了一个小时没轮到、或者 Mac 的负载一直没降下来，过一会儿再排；255 是连不上）｜完整输出 ${log}"
    exit "$code"
fi
if grep -q '^工作副本不干净' "$log"; then
    echo "mac-candidate｜${short}｜没编：Mac 上那份共用的工作副本不干净（留着别人没提交的改动，或者源码目录里多出了文件）。照编的话编出来的不是这一笔。还原之后再排｜完整输出 ${log}"
    sed -n '/^工作副本不干净/,/还原 \/ 挪走之后再排/p' "$log" | head -12
    exit 1
fi

swiftpm_rc=$(sed -n 's/^swiftpm-rc=//p' "$log" | head -1)
if grep -q '^not-checked-out=1' "$log"; then
    echo "mac-candidate｜${short}｜没编：Mac 上取不到或者检出不了这一笔（mac-swiftpm.sh 退出码 ${swiftpm_rc:-?}，没走到编译）｜完整输出 ${log}"
    exit 1
fi
app_rc=$(sed -n 's/^app-rc=//p' "$log" | head -1)
seconds=$(grep -m1 '编译：' "$log" | sed -E 's/.*退出码 [0-9]+，([0-9]+) 秒.*/\1/')
if [ "${swiftpm_rc:-1}" = "0" ]; then
    swiftpm="过（${seconds:-?} 秒）"
else
    swiftpm="不过（退出码 ${swiftpm_rc:-?}）"
fi
if [ -n "$filter" ]; then
    executed=$(grep -E 'Executed [0-9]+ tests?,' "$log" | tail -1)
    ran=$(echo "$executed" | sed -E 's/.*Executed ([0-9]+) tests?,.*/\1/')
    skipped=$(echo "$executed" | sed -n -E 's/.*with ([0-9]+) tests? skipped.*/\1/p')
    failed=$(echo "$executed" | sed -E 's/.* ([0-9]+) failures? .*/\1/')
    if grep -q '^!!! 超过' "$log"; then
        # 到时限被结束的（mac-swiftpm.sh 往测试日志里写了这一句）：最后一条「Executed」是此前跑完的那个测试类的，
        # 不是总数，照它写会读成「跑了 5 条，0 败」。过了几条取「测试：」那一行里数的。
        passed_cases=$(grep -m1 '测试：' "$log" | sed -n -E 's/.*通过 ([0-9]+) 例.*/\1/p')
        tests="超时：到 ${limit} 秒被结束，没跑完（被结束前过了 ${passed_cases:-?} 条）"
        executed=""
    elif grep -q '^test-crashed=1' "$log"; then
        # 测试进程崩了就没有总数那一行，最后一行「Executed」是崩之前跑完的那个测试类的，不是全部。
        tests="测试进程中途崩了，后面的没跑到（崩之前最后跑完的一个类：${ran:-0} 条，${failed:-0} 败）"
        executed=""
    elif [ -z "$executed" ] || [ "${ran:-0}" = "0" ]; then
        # 0 条不是「过了」：正则没匹配上任何用例，或者编译没过、根本没开始跑。
        tests="一条都没跑（看一下正则，或者编译没过）"
        executed=""
    else
        # 「Executed」那一行的 failures 数的是没过的断言，一条用例里可以有好几处；这里报的是没过的用例条数。
        failed_cases=$(grep -m1 '测试：' "$log" | sed -n -E 's/.*失败 ([0-9]+) 例.*/\1/p')
        # 条数对不上人的预期时光看条数看不出来：点了两个类、其中一个名字写错，照样「跑了 N 条，0 败」。所以把
        # 正则拆成并列的几个（最外层的「|」，或者「前缀(甲|乙)后缀」里的），逐个去对 Mac 上实际开始跑的用例
        # （模块.类/用例，和 swift test --filter 对的是同一种写法）：有一个一条都没对上就不算过。那一行里写出
        # 跑了哪几个类。头一行：类的个数和名字；第二行：没对上的那几个（没有就是空的）。
        named=$(python3 - "$log" "$filter" << 'PY'
import re
import sys


def alternatives(pattern):
    """[(给人看的名字, 单独拿去对的正则)]。拆不了就原样一个。"""
    depth, in_class, index = 0, False, 0
    top, groups, stack = [], [], []
    while index < len(pattern):
        char = pattern[index]
        if char == "\\":
            index += 2
            continue
        if in_class:
            in_class = char != "]"
        elif char == "[":
            in_class = True
        elif char == "(":
            stack.append((index, []))
            depth += 1
        elif char == ")" and stack:
            start, bars = stack.pop()
            depth -= 1
            if depth == 0:
                groups.append((start, index, bars))
        elif char == "|":
            if depth == 0:
                top.append(index)
            elif depth == 1:
                stack[-1][1].append(index)
        index += 1
    if top:
        cuts = [-1] + top + [len(pattern)]
        return [(pattern[a + 1:b], pattern[a + 1:b]) for a, b in zip(cuts, cuts[1:])]
    barred = [group for group in groups if group[2]]
    if len(barred) == 1:
        start, end, bars = barred[0]
        opener = "(?:" if pattern.startswith("(?:", start) else "("
        if opener == "(" and pattern.startswith("(?", start):
            return [(pattern, pattern)]
        cuts = [start + len(opener) - 1] + bars + [end]
        return [(pattern[a + 1:b], pattern[:start] + "(?:" + pattern[a + 1:b] + ")" + pattern[end + 1:])
                for a, b in zip(cuts, cuts[1:])]
    return [(pattern, pattern)]


ran, on = [], False
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    line = line.rstrip("\n")
    if line == "--- 跑了的用例":
        on = True
    elif line == "--- 用例完":
        on = False
    elif on and line:
        ran.append(line)
classes = sorted({name.split("/")[0].split(".", 1)[-1] for name in ran})
shown = "、".join(classes[:6]) + (" 等" if len(classes) > 6 else "")
print("%d 个类：%s" % (len(classes), shown) if classes else "")
missing = []
for label, pattern in alternatives(sys.argv[2]):
    try:
        expression = re.compile(pattern)
    except re.error:
        # 这边读不了的写法（swift 那头认、这里不认的）：这一个核不了，不能当成对上了。
        missing.append(label + "（这种写法这边核不了，换成普通的名字并列）")
        continue
    if not any(expression.search(name) for name in ran):
        missing.append(label)
print("、".join(missing))
PY
        )
        classes=$(echo "$named" | sed -n 1p)
        missing=$(echo "$named" | sed -n 2p)
        if [ -z "$classes" ]; then
            # Mac 那头没带回跑了哪些用例：点名的类核不了，不当成过。
            tests="实际跑了 ${ran} 条，可没带回跑的是哪些用例，点名的类核不了"
            executed=""
        elif [ -n "$missing" ]; then
            tests="点名的「${missing}」没对上实际跑了的用例（名字写错了？）；实际跑了 ${ran} 条（${classes}），${failed_cases:-$failed} 败，${skipped:-0} 跳过"
            executed=""
        else
            tests="实际跑了 ${ran} 条（${classes}），${failed_cases:-$failed} 败，${skipped:-0} 跳过"
        fi
    fi
else
    tests="没跑（只编）"
fi
app=$(grep -m1 '^build-ios｜' "$log" | awk -F'｜' '{print $4 "（" $5 "）"}' | sed 's/用时 //')
[ -n "$app" ] || app="没有结果（退出码 ${app_rc:-?}）"
echo "mac-candidate｜${short}｜SwiftPM：${swiftpm}｜用例：${tests}｜App：${app}"
grep -E 'Assertion failed|^[0-9]+\.[[:space:]]+While .* at \[' "$log" | sort -u | head -6
# 有用例败的时候把断言的原话一起带出来（Mac 上测试日志里的 error: 行，最多 20 行）：不用再去读那边的日志。
awk '/^--- 失败的原话/ { on = 1; next } /^--- 原话完/ { on = 0 } on' "$log" | head -20
echo "完整输出：${log}"
if [ "${swiftpm_rc:-1}" = "0" ] && [ "${app_rc:-1}" = "0" ] && { [ -z "$filter" ] || { [ -n "${executed:-}" ] && [ "${failed:-1}" = "0" ]; }; }; then
    exit 0
fi
exit 1
