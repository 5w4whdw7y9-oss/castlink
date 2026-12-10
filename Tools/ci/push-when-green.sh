#!/usr/bin/env bash
# 门禁过了才推：跑门禁（Tools/ci/gate.sh），**退出码是 0** 才把手上的提交推上主干；不是 0 不推。
#
# 来历：规矩一直写着「核 0 败再推」，靠人看门禁最后那一行。有一笔只看了「N 过 / 0 败」没看退出码就推了——
# 那一遍门禁其实不过（登记在册的写法多了一处，不算在「N 败」里），主干红了 3 分钟；前一晚也有过一次。
# 「看退出码」这件事交给脚本。
#
# 用法（在要推的工作树里；提交都做好了、接在最新主干后面、工作树是干净的）：
#   Tools/ci/push-when-green.sh <核，如 0-2> [--full] [--mac <谁，如 alice> '<用例类的正则>']
#     默认跑 `gate.sh <核> --changed`；`--full` 跑全量。
#     `--mac`：门禁的同时在 Mac 上过一遍候选（Tools/ci/mac-candidate.sh <谁> <提交> '<正则>'），Mac 不过也不推。
#     只在 Mac 上才编得到的代码、动了带并发闭包的用例文件，推之前要过 Mac（见 mac-candidate.sh 开头）。
#
# 做的事。哪一步不对就停，不推：
#   1. 开跑之前核四样：工作树干净；手上的提交接在主干头后面（不是的话先换底）；比主干至少多一笔；没有哪棵
#      工作树检出着主干分支本身（有的话往主干推会被 git 拒掉——说出是哪棵树，请它的主人换成游离的头）。
#   2. 跑门禁，输出原样打出来（也留在 .build/gate/push-when-green.log）。
#   3. 门禁退出码不是 0：不推。
#   4. 门禁退出码是 0：再看一眼主干。
#      - 主干没动：推（`git push . HEAD:<主干>`，只会快进）。
#      - 主干动了：**不推，也不替你决定。** 列出主干多出来的提交和它们动的文件，两条路由你选——换底之后重跑
#        （再跑一遍本脚本）；或者看过多出来的那几笔和你这一次的不相干，换底之后不重跑直接推（那样推上去的
#        东西没有整个过过门禁，报告里要写明）。
#
# 最后一行是结果，以 `push-when-green｜` 开头：`推了：…` 或者 `没推：…`。
# 退出码：推了 0；门禁或 Mac 不过 1；开跑之前那四样不对（或者参数不对）2；门禁过了但主干动了 3；推的那一下没成 4
# （门禁跑的当中有人把主干分支检出到了哪棵树里，git 拒的那一下也是 4，那一行说出是哪棵树）。
#
# 主干的名字取环境变量 CASTLINK_TRUNK，默认 origin/main（和 gate.sh 的默认基准是同一个）。
#
# 名字写成「远端/分支」、那个远端在这个仓库里登记着（`git remote`）的，主干在另一个仓库里——克隆下来的那一份
# 不给变量就是这样（origin/main）；别的远端照样给，比如 CASTLINK_TRUNK=upstream/main。这时候上面说的「看主干」
# 每一次都先从那个远端取一遍（别人往那边推的，这边不取看不到），推是 `git push <远端> HEAD:<分支>`——那一头
# 只收快进，它自己的钩子不收的也算没推成（退出码 4，它的原话照打）。
# 主干是本仓库里的一条分支的（几棵工作树共用一个仓库），给分支名，比如 CASTLINK_TRUNK=trunk：推就是上面写的
# `git push . HEAD:<主干>`。名字里带斜杠、可第一段不是一个登记着的远端的，也当本地分支。
set -u

usage() {
    sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}
say() { echo "push-when-green｜$*"; }

trunk=${CASTLINK_TRUNK:-origin/main}
cores=""
full=0
mac_who=""
mac_filter=""
while [ $# -gt 0 ]; do
    case "$1" in
        --full) full=1 ;;
        --mac)
            mac_who=${2:-}
            mac_filter=${3:-}
            [ -n "$mac_who" ] && [ -n "$mac_filter" ] || { echo "--mac 后面要跟：谁、用例类的正则" >&2; exit 2; }
            shift 2
            ;;
        -*) echo "不认识的参数：$1" >&2; usage ;;
        *)
            [ -z "$cores" ] || { echo "多出来的参数：$1" >&2; usage; }
            cores=$1
            ;;
    esac
    shift
done
[ -n "$cores" ] || usage

here=$(cd "$(dirname "$0")" && pwd -P)
tree=$(git rev-parse --show-toplevel 2> /dev/null) || { say "没推：这里不是一个 git 工作树"; exit 2; }
cd "$tree" || exit 2
short() { git rev-parse --short=8 "$1"; }

# 主干在另一个仓库里：名字的第一段是一个登记着的远端。
trunk_remote=""
trunk_branch=$trunk
case "$trunk" in
    */*)
        if git remote | grep -qxF "${trunk%%/*}"; then
            trunk_remote=${trunk%%/*}
            trunk_branch=${trunk#*/}
        fi
        ;;
esac
# 看主干之前先取一遍（主干在本仓库里时什么都不做）。取不到就是不知道主干现在在哪。
refresh_trunk() {
    [ -n "$trunk_remote" ] || return 0
    git fetch -q "$trunk_remote" "$trunk_branch" 2>&1
}
if [ -n "$trunk_remote" ]; then
    push_command="git push $trunk_remote HEAD:$trunk_branch"
else
    push_command="git push . HEAD:$trunk"
fi

# 1. 开跑之前
if [ -n "$(git status --porcelain)" ]; then
    git status --short | head -10
    say "没推：工作树不干净（上面这些先提交，或者拿开）"
    exit 2
fi
refresh_trunk || { say "没推：从远端 $trunk_remote 取不到 ${trunk_branch}（上面是 git 说的）"; exit 2; }
trunk_before=$(git rev-parse --verify -q "$trunk") || { say "没推：没有 $trunk 这个分支"; exit 2; }
head=$(git rev-parse HEAD)
if [ "$(git merge-base HEAD "$trunk")" != "$trunk_before" ]; then
    behind=$(git rev-list --count "HEAD..$trunk")
    say "没推：手上的提交不是接在主干头后面的（主干比你多 $behind 笔）。先换底：git rebase $trunk"
    exit 2
fi
ahead=$(git rev-list --count "$trunk..HEAD")
[ "$ahead" -gt 0 ] || { say "没推：手上没有比主干多的提交"; exit 2; }
# 主干分支本身被哪棵工作树检出着：那样的话谁往主干推都会被 git 拒掉（branch is currently checked out）。
# 门禁跑完才发现就白跑了一遍，所以开跑之前先看；推的那一下被拒时再看一遍（见最后）。
trunk_holders() {
    git worktree list --porcelain | awk -v want="branch refs/heads/$trunk" '
        /^worktree / { path = substr($0, 10) }
        $0 == want { out = out (out == "" ? "" : "、") path }
        END { print out }'
}
holders=$(trunk_holders)
if [ -n "$holders" ]; then
    say "没推：主干分支本身被检出在 ${holders}——往主干推会被 git 拒掉。请那棵树的主人换成游离的头（git checkout --detach）"
    exit 2
fi

# 2. 门禁（和 Mac 候选并排）
mkdir -p .build/gate
log=.build/gate/push-when-green.log
mac_log=.build/gate/push-when-green.mac.log
mac_pid=""
if [ -n "$mac_filter" ]; then
    "$here/mac-candidate.sh" "$mac_who" "$head" "$mac_filter" > "$mac_log" 2>&1 &
    mac_pid=$!
fi
if [ "$full" -eq 1 ]; then
    "$here/gate.sh" "$cores" 2>&1 | tee "$log"
else
    "$here/gate.sh" "$cores" --changed 2>&1 | tee "$log"
fi
gate_code=${PIPESTATUS[0]}
mac_code=0
if [ -n "$mac_pid" ]; then
    wait "$mac_pid"
    mac_code=$?
    # 结果那一行和它下面跟着的（编译器崩在哪、用例败的原话、完整输出在哪）；连结果那一行都没有就给最后几行。
    if grep -q '^mac-candidate｜' "$mac_log"; then
        sed -n '/^mac-candidate｜/,$p' "$mac_log"
    else
        tail -n 3 "$mac_log"
    fi
fi

# 3. 不过就不推
if [ "$gate_code" -ne 0 ]; then
    say "没推：门禁退出码 ${gate_code}（不是 0 就是不过，哪怕那一行写着「0 败」——看它前面列出来的）"
    exit 1
fi
if [ "$mac_code" -ne 0 ]; then
    say "没推：门禁过了，Mac 候选没过（退出码 ${mac_code}，见 ${mac_log}）"
    exit 1
fi

# 4. 门禁过了：这一会儿手上的东西、主干，各看一眼
if [ "$(git rev-parse HEAD)" != "$head" ] || [ -n "$(git status --porcelain)" ]; then
    say "没推：门禁跑的这一会儿，工作树里的提交或者文件变了——过门禁的不是现在这一份"
    exit 2
fi
if ! refresh_trunk; then
    say "没推：门禁过了，可是从远端 $trunk_remote 取不到 ${trunk_branch}，不知道主干这一会儿动没动（上面是 git 说的）。再跑一遍本脚本"
    exit 4
fi
trunk_now=$(git rev-parse "$trunk")
if [ "$trunk_now" != "$trunk_before" ]; then
    moved=$(git rev-list --count "$trunk_before..$trunk_now")
    echo "主干多出来的 $moved 笔："
    git log --format='  %h %s' "$trunk_before..$trunk_now" | cut -c1-140
    echo "它们动的文件："
    git diff --stat "$trunk_before..$trunk_now" | tail -n 25
    echo "两条路，你定："
    echo "  甲、换底之后重跑：git rebase $trunk && $0 $cores$([ "$full" -eq 1 ] && echo ' --full')"
    echo "  乙、看过上面那几笔和你这一次的不相干，换底之后不重跑直接推："
    echo "      git rebase $trunk && $push_command"
    echo "      （这样推上去的东西没有整个过过门禁，报告里写明「换底之后没重跑」）"
    say "没推：门禁过了（退出码 0），可是跑的这一会儿主干多了 $moved 笔。上面两条路由你定"
    exit 3
fi
# 推的那几行说明原样跟在前面打出来（合到标准输出，最后一行留给结果）。
if [ -n "$trunk_remote" ]; then
    push_said=$(git push "$trunk_remote" "HEAD:refs/heads/$trunk_branch" 2>&1)
else
    push_said=$(git push . "HEAD:$trunk" 2>&1)
fi
push_code=$?
[ -z "$push_said" ] || printf '%s\n' "$push_said"
if [ "$push_code" -ne 0 ]; then
    if [ -n "$trunk_remote" ]; then
        say "没推：门禁过了，往远端 $trunk_remote 推的那一下它没收（上面是它说的：主干刚好又动了，或者它自己的规矩不收这一笔）"
    elif printf '%s\n' "$push_said" | grep -q 'branch is currently checked out'; then
        holders=$(trunk_holders)
        say "没推：门禁过了，推的那一下被 git 拒了——主干分支本身被检出在 ${holders:-（没查出是哪棵树：git worktree list）}。请那棵树的主人换成游离的头（git checkout --detach），再跑一遍本脚本"
    else
        say "没推：门禁过了，推的那一下没成（多半是主干刚好又动了）。再跑一遍本脚本"
    fi
    exit 4
fi
say "推了：$(short "$trunk_before") → $(short "$head")（$ahead 笔）；门禁退出码 0$([ -n "$mac_filter" ] && echo '，Mac 候选过了')"
