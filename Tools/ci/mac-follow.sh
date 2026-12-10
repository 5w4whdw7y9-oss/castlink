#!/bin/bash
# 主干每次有代码改动，就在 Mac 上跟一遍：SwiftPM 整包编译（含全部测试目标）+ 用 Xcode 工程把 App
# 对着 iOS 真机编（不签名）。只编译，不跑测试。Linux 上的门禁无法覆盖仅在苹果平台触发的编译错误
# （例如平台可用性注解、苹果适配层接口偏差及 Xcode Swift 工具链差异），因此需要这一遍持续跟跑。
#
# 在本机（Linux）常驻跑，放在 tmux 里：
#   tmux new-session -d -s mac-follow 'Tools/ci/mac-follow.sh'
# 看结果：
#   cat <输出目录>/latest.txt        # 最近一遍：提交、两段各自的结果、错误（去重）
#   ls  <输出目录>/                   # 每个提交一份完整输出
#   cat <输出目录>/heartbeat          # 它活没活着：最后一次动的时刻 + 在做什么
# 「最近一遍是过」不等于「它还在跟」：它停了（被挂起、被杀、卡在哪一步）之后 latest.txt 还是上一遍的「过」。
# 所以每一圈、每等一分钟、每起一遍都往 heartbeat 写一行。一遍最长是：等用户 15 分钟 + 排队一小时 + 编译，
# 所以**超过 90 分钟没动才算停**。主干的名字在这个仓库里对不上时它自己停（退出码 2），heartbeat 最后一行写「停了」。
#
# 规矩（Mac 的核少，可能还有人正坐在它前面用）：
# - 只在主干的 Sources / Tests / App / Package.swift / Package.resolved、打包用的脚本（Tools/xcode/）变了的时候
#   才跑；只改文档、别的工具的提交跳过。
# - Mac 上有别的重活（另一份 swift-build / xcodebuild / 测试）在跑时不在外面干等，直接经 mac-heavy.sh 排进
#   那把锁的队里：和手动起的重活（Tools/ci/mac-run.sh）一个一个排队，不会同时跑。（要是「有人在编就过一分钟
#   再看」，手动起的重活一件接一件的时候它一直轮不到，主干在 Mac 上红了也没人知道。）
# - 有人排着时让开（MAC_HEAVY_YIELD=1）：拿到锁的那一下还有手动起的重活在排，这一轮就不跑，过一会儿再来。
#   一直有人排的话它会一直轮不到——上面括号里那件事的另一头——所以让满 MAC_FOLLOW_YIELD_FOR 秒（默认 1800）
#   还没跑成就不再让，照常排队。跑成一次之后重新算。
# - 有人正在用 Mac（键鼠空闲不到 2 分钟）时先等，最多等 15 分钟；到点还在用就照跑，优先级降到最低、只开两路编译。
#   等完之后跟的是那时主干的尖，不是开始等的时候的那个提交。
# - 跑的那条 ssh 连接一直保持着（断开的话 Mac 的「本地网络」检查会拒掉测试类进程的局域网流量）。
# - 镜像上的主干由这个脚本推。别人先把镜像主干推到了更新的提交也不要紧：这一轮改推成 follow/<短号>，编完删掉。
set -u

# 本机才有的几样不写在仓库里，先看环境变量，没有就读仓库本地的 git 配置（`git config <键> <值>` 记一次，
# 同一个仓库的各棵工作树都读得到）：
#   Mac 的 ssh 地址   MAC_FOLLOW_HOST / CASTLINK_MAC_HOST   castlink.macHost
#   输出目录          MAC_FOLLOW_OUT                        castlink.macFollowOut
# 跟哪个仓库：MAC_FOLLOW_REPO，不给就是这个脚本所在的那一份。跟哪条分支：MAC_FOLLOW_BRANCH，不给就是主干
# （CASTLINK_TRUNK，和门禁用的是同一个名字）。
here=$(cd "$(dirname "$0")" && pwd -P)
local_setting() { git -C "$here" config --get "$1" 2> /dev/null; }
repo="${MAC_FOLLOW_REPO:-$(cd "$here/../.." && pwd -P)}"
branch="${MAC_FOLLOW_BRANCH:-${CASTLINK_TRUNK:-origin/main}}"
mac="${MAC_FOLLOW_HOST:-${CASTLINK_MAC_HOST:-$(local_setting castlink.macHost)}}"
out="${MAC_FOLLOW_OUT:-$(local_setting castlink.macFollowOut)}"
if [ -z "$mac" ]; then
    echo "mac-follow：不知道 Mac 的 ssh 地址。设环境变量 CASTLINK_MAC_HOST=<用户@主机>，或者记一次：git config castlink.macHost <用户@主机>" >&2
    exit 2
fi
if [ -z "$out" ]; then
    echo "mac-follow：不知道结果写到哪。设环境变量 MAC_FOLLOW_OUT=<目录>，或者记一次：git config castlink.macFollowOut <目录>" >&2
    exit 2
fi
interval="${MAC_FOLLOW_INTERVAL:-90}"
yield_for="${MAC_FOLLOW_YIELD_FOR:-1800}"
# 头一回让开的时刻（秒）；空的 = 上一次跑成之后还没让过。
yielding_since=""
ssh_options=(-o ConnectTimeout=8 -o BatchMode=yes -o ServerAliveInterval=30)
mkdir -p "$out"
cd "$repo" || exit 1

log() { echo "$(date '+%m-%d %H:%M:%S') $*" | tee -a "$out/follow.log"; }
# 还活着：最后一次动的时刻、在做什么（先写到旁边再换上去，读的人不会读到半行）。
beat() {
    echo "$(date '+%m-%d %H:%M:%S') $*" > "$out/heartbeat.new" && mv "$out/heartbeat.new" "$out/heartbeat"
}

# 主干的名字是「远端/分支」、那个远端又登记着的时候，主干在另一个仓库里：别人往那边推了，这边不取是看不到的。
# 每次看主干之前先取一次；一时取不到就照本地记着的看，下一圈再取。
trunk_remote=""
case "$branch" in
    */*)
        if git remote | grep -qx "${branch%%/*}"; then trunk_remote=${branch%%/*}; fi
        ;;
esac
refresh_trunk() {
    [ -n "$trunk_remote" ] || return 0
    git fetch -q "$trunk_remote" "${branch#*/}" 2>> "$out/follow.log" || true
}
# 镜像上那条分支叫什么：主干名带着远端那一截时去掉它（origin/main 在镜像上叫 main）。Mac 上的工作副本是从镜像
# 克隆的，在那边它就是 origin/main——mac-swiftpm.sh 不给提交时默认取的正是这个名字。原样推过去的话镜像上的
# 分支叫 origin/main，Mac 上要写成 origin/origin/main 才取得到，默认的那个名字取不到东西。
mirror_branch=$branch
[ -n "$trunk_remote" ] && mirror_branch=${branch#*/}
# 主干此刻的尖。名字在这个仓库里对不上（没有这条分支、这个远端没取过）时什么都不打，退出码不是 0。
# 不用光秃秃的 `git rev-parse <名字>`：对不上时它照样把那个名字原样打出来，后面就会拿这个名字当提交去跟。
trunk_head() { git rev-parse -q --verify "$branch^{commit}" 2> /dev/null; }

# Mac 上现在有没有重活、用户键鼠空闲了多少秒。
mac_state() {
    ssh "${ssh_options[@]}" "$mac" '
        busy=$(ps axo command | grep -E "swift-build|swift-frontend|xcodebuild|xctest|swiftpm-testing-helper" | grep -v grep | wc -l | tr -d " ")
        idle=$(ioreg -c IOHIDSystem | awk "/HIDIdleTime/ {print int(\$NF/1000000000); exit}")
        echo "$busy ${idle:-0}"' 2>/dev/null
}

# 在 Mac 上编的时候用得到的东西变了才跟：源码和用例、App 工程、依赖的版本，加上打包用的脚本——App 工程的
# 脚本阶段调 Tools/xcode/embed-identity.sh，编 App 走的是 Tools/xcode/build-ios.sh 和 build-stamp.sh，Mac 那头
# 跑的是 Tools/ci/mac-follow-remote.sh。只改这几只脚本的提交也可能让 Mac 上编不过。
code_changed() {
    # $1 上一次跟过的提交（可能为空），$2 新提交
    [ -z "$1" ] && return 0
    ! git diff --quiet "$1" "$2" -- Sources Tests App Package.swift Package.resolved \
        Tools/xcode Tools/ci/mac-follow-remote.sh 2>/dev/null
}

follow() {
    local commit=$1 short nice_level=10 jobs="" waited=0 state busy idle temporary=""
    short=$(git rev-parse --short "$commit")
    while true; do
        beat "要跟 ${short}，先看 Mac 闲不闲"
        state=$(mac_state) || { log "连不上 Mac，稍后再试"; return 1; }
        busy=${state%% *}
        idle=${state##* }
        if [ "${idle:-0}" -lt 120 ] && [ $waited -lt 900 ]; then
            log "${short}：有人正在用 Mac（空闲 ${idle} 秒），等"
        else
            # 用户还在用：优先级降到最低，并且只开两路编译。
            if [ "${idle:-0}" -lt 120 ]; then
                nice_level=19
                jobs="-j 2"
            fi
            break
        fi
        sleep 60
        waited=$((waited + 60))
    done
    # 等的这段时间主干可能又动了：跟现在的尖。
    refresh_trunk
    commit=$(trunk_head) || { log "${short}：等的这段时间主干 ${branch} 看不到了，这一轮不跟"; return 1; }
    short=$(git rev-parse --short "$commit")

    if ! git push -q mac "$commit:refs/heads/$mirror_branch" 2>> "$out/follow.log"; then
        # 多半是镜像上的主干已经比这个提交新（别人先推了）。镜像里有这个提交就能编：改推成一个临时的名字。
        temporary="follow/$short"
        git push -q -f mac "$commit:refs/heads/$temporary" 2>> "$out/follow.log" || { log "${short}：推镜像失败"; return 1; }
        log "${short}：镜像上的主干推不动（已经更新），这一轮改推成 ${temporary}"
    fi
    if [ "${busy:-0}" -gt 0 ]; then
        log "${short}：Mac 上有别的构建或测试在跑，排队（优先级 nice ${nice_level}）"
    else
        log "${short}：开始（优先级 nice ${nice_level}）"
    fi
    beat "在 Mac 上跟 ${short}（排队最多一小时，再加编译）"
    local full="$out/$short.txt"
    # 那两段（整包编译 + App）在 Mac 上作为一整件重活跑，经 mac-heavy.sh 排队：同一时刻 Mac 上只跑一份重活，
    # 别人（Tools/ci/mac-run.sh）手动起的也走同一把锁。两个脚本每次带过去，Mac 上不会留着旧版；先写到带进程号的
    # 临时文件再改名，不往别人正要执行的那一份里写（和 mac-run.sh 同一个做法）。
    local script
    for script in mac-heavy.sh mac-follow-remote.sh; do
        ssh "${ssh_options[@]}" "$mac" \
            "mkdir -p ~/castlink-setup && incoming=~/castlink-setup/.$script.incoming.\$\$ && cat > \"\$incoming\" && chmod +x \"\$incoming\" && mv -f \"\$incoming\" ~/castlink-setup/$script" \
            < "$repo/Tools/ci/$script" 2>> "$out/follow.log" || { log "${short}：脚本带不到 Mac 上，稍后再试"; return 1; }
    done
    local yield=1
    if [ -n "$yielding_since" ] && [ $(($(date +%s) - yielding_since)) -ge "$yield_for" ]; then
        yield=0
        log "${short}：让了 $(($(date +%s) - yielding_since)) 秒还没跑成，这一轮不让了，照常排队"
    fi
    ssh "${ssh_options[@]}" "$mac" \
        "MAC_HEAVY_YIELD=$yield ~/castlink-setup/mac-heavy.sh mac-follow ~/castlink-setup/mac-follow-remote.sh $commit $nice_level '$jobs'" \
        > "$full" 2>&1 < /dev/null
    local ssh_code=$?
    [ -n "$temporary" ] && git push -q mac ":refs/heads/$temporary" 2>> "$out/follow.log"
    # 75 = 什么都没跑（mac-heavy.sh）：排了一个小时还没轮到、拿到锁时有人在排所以让开了（这只循环是会让的）、
    # 或者 Mac 的负载一直没降下来。不算这个提交的结果，下一轮再来。
    if [ $ssh_code -eq 75 ]; then
        [ -n "$yielding_since" ] || yielding_since=$(date +%s)
        log "${short}：这一轮没跑（$(grep -m1 '^mac-heavy：' "$full" | cut -c1-80)），稍后再试"
        return 1
    fi
    yielding_since=""
    # Mac 上那份工作副本里留着没提交的改动、或者多出了源文件（mac-follow-remote.sh 没编就停了）：带着它们编出来的
    # 不是这一笔。不算这个提交的结果，也不记成跟过——还原之后下一轮自己会编。同一笔只记一次（记在输出目录的
    # dirty-said 里），不每一圈刷一行。
    if grep -q '^工作副本不干净' "$full"; then
        if [ "$(cat "$out/dirty-said" 2> /dev/null)" != "$commit" ]; then
            echo "$commit" > "$out/dirty-said"
            {
                echo "mac-follow｜${short}｜$(git log -1 --format='%s' "$commit" | cut -c1-60)｜没编（Mac 上的工作副本不干净）｜$(date '+%m-%d %H:%M')"
                sed -n '/^工作副本不干净/,$p' "$full" | head -10 | sed 's/^/  /'
                echo "  完整输出：$full"
            } > "$out/latest.txt"
            log "${short}：没编——Mac 上跟主干用的那份工作副本里留着没提交的改动或多出来的源文件，还原之后会自己再来"
        fi
        beat "${short} 没编：Mac 上的工作副本不干净，等人还原"
        return 1
    fi

    # 那两段各带回一行结果（swiftpm rc=…、app rc=…）。有一行没带回来，这一遍就是没编完：Mac 上没取到 / 没检出
    # 这一笔（mac-follow-remote.sh 退出 9，一句都还没编），或者连接半路断了。那不是这一笔编不过：不算它的结果，
    # 也不记成跟过，下一圈再来。记成「编不过」的话它再也不会重试，后面来一笔只改文档的，latest.txt 就一直
    # 停在这次假的「编不过」上。
    local swiftpm app verdict="过"
    swiftpm=$(grep -m1 '^swiftpm rc=' "$full")
    app=$(grep -m1 '^app rc=' "$full")
    if [ -z "$swiftpm" ] || [ -z "$app" ]; then
        local why
        case $ssh_code in
            9) why="Mac 上没取到或者没检出这一笔" ;;
            255) why="到 Mac 的连接断了" ;;
            *) why="两段的结果没有都带回来，退出码 ${ssh_code}" ;;
        esac
        {
            echo "mac-follow｜${short}｜$(git log -1 --format='%s' "$commit" | cut -c1-60)｜没编完（${why}）｜$(date '+%m-%d %H:%M')"
            [ -n "$swiftpm" ] && echo "  $swiftpm"
            echo "  完整输出：$full"
        } > "$out/latest.txt"
        log "${short}：没编完——${why}；不算这一笔的结果，下一圈再试"
        beat "${short} 没编完：${why}，下一圈再试"
        return 1
    fi
    case "$swiftpm" in "swiftpm rc=0 "*) ;; *) verdict="编不过" ;; esac
    # App 那一段没编（提交里的 Tools/xcode/build-ios.sh 不在了、或者丢了可执行位）不算过：整包编过了也只说
    # 「App 没编」。早先这一档是给还没有那个脚本的老提交留的，记成过；现在每一笔都该有它。
    case "$app" in
        "app rc=0 "*) ;;
        "app rc=skip"*) [ "$verdict" = "过" ] && verdict="App 没编" ;;
        *) verdict="编不过" ;;
    esac
    [ $ssh_code -ne 0 ] && [ "$verdict" = "过" ] && verdict="没跑完（ssh 退出码 ${ssh_code}）"
    {
        echo "mac-follow｜${short}｜$(git log -1 --format='%s' "$commit" | cut -c1-60)｜${verdict}｜$(date '+%m-%d %H:%M')"
        echo "  $swiftpm"
        echo "  $app"
        grep -E ': error: ' "$full" | sort -u | head -40 | sed 's/^/  /'
        # 编译器自己崩溃的时候没有 error: 行（见过：Swift 6.3.3 在一处造转换层时断言失败），只有这两种。
        grep -E 'Assertion failed|^[0-9]+\.[[:space:]]+While .* at \[|Compiling\\? .*\(in target' "$full" | sort -u | head -8 | sed 's/^/  /'
        echo "  完整输出：$full"
    } > "$out/latest.txt"
    log "${short}：${verdict}（${swiftpm}；${app}）"
    echo "$commit" > "$out/last-followed"
}

log "开始跟主干 ${branch}（每 $interval 秒看一次）"
while true; do
    refresh_trunk
    # 主干的名字对不上（多半是起的时候忘了带 CASTLINK_TRUNK，默认的那个名字这个仓库里没有）：没有东西可跟。
    # 停下来说清楚，不留在那里一圈一圈写心跳——心跳还在写，看的人会当它还在跟。
    if ! head=$(trunk_head); then
        log "看不到主干 ${branch}：这个名字在这个仓库里对不上，没有东西可跟，停了。带上 CASTLINK_TRUNK=<远端/分支>（或者 MAC_FOLLOW_BRANCH=<分支>）再起" >&2
        beat "停了：看不到主干 ${branch}（这个名字在这个仓库里对不上）"
        exit 2
    fi
    beat "闲着，每 $interval 秒看一次主干"
    last=$(cat "$out/last-followed" 2>/dev/null || true)
    if [ "$head" != "$last" ]; then
        if code_changed "$last" "$head"; then
            follow "$head"
        else
            echo "$head" > "$out/last-followed"
            log "$(git rev-parse --short "$head")：没动到在 Mac 上编的时候用得到的东西，跳过"
        fi
    fi
    [ "${MAC_FOLLOW_ONCE:-}" = "1" ] && break
    sleep "$interval"
done
