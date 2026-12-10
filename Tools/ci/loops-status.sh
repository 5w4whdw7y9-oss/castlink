#!/usr/bin/env bash
# 常驻的循环还在不在转：把登记在册的每一只最后一圈的时刻列出来，超期的标出。只读，什么都不改。
#
# 为什么要有：「没有告警」和「根本没在跑」从外面看一个样。有过一只在 Mac 上整跑苹果那两个测试包的循环被
# 挂起了 15 个半小时没人发现，期间主干进了三百多笔；清临时目录的那一只停了一天也没人发现。
# 规矩：每只常驻循环每一圈往一个固定的文件写一下（心跳）；主人登记这只循环、那个文件、多久没动算停；
# 报「没有红」之前先看这里。
#
# 用法：
#   Tools/ci/loops-status.sh [登记目录]
#     登记目录：不给就用环境变量 CASTLINK_LOOPS；再没有，读这个仓库本地的 git 配置 castlink.loopsDir
#     （`git config castlink.loopsDir <目录>`：不进仓库，设一次这台机器上的各棵工作树都认）。
#     三样都没有就报错，不猜一个位置。
#
# 登记：目录里一只循环一个文件 `<名字>.loop`（各人只动自己的文件）。一行一项 `键=值`，等号两边不留空格；
# 整行以 `#` 开头的是注释（值里面可以有 `#`，行尾不能跟注释）：
#   owner=alice
#   what=盯主干：每笔提交跑全量门禁
#   heartbeat=/path/to/heartbeat.txt
#   stale_after=2100
#   where=tmux gate-watch
#   off=借它的窗格跑候选，跑完放回
# 各项的意思：
#   owner        谁的。
#   what         它做什么，一句话。
#   heartbeat    心跳文件：每一圈写一下。内容随意，这里只看它最后改动的时刻。
#   stale_after  这么多秒没动算停（给得比它最慢的一圈长一截）。
#   where        可选：在哪儿跑，给人找它用。
#   off          可选：此刻有意停着，写上为什么。写了就不按超期算，可是每次都列出来、带上停了多久（从这个登记文件
#                最后改动的时刻算起）——循环回来了把这一行删掉。不再要的循环：把登记文件删掉。
#
# 输出：一只一行；最后一行是汇总，固定以 `loops｜` 开头。
# 退出码：登记着的都在期限内（有意停着的不算）为 0；有超期的、心跳文件不在的、登记写坏的为 1；
#         没给登记目录、登记目录不在、或者一只都没登记为 2。
set -u

dir=${1:-${CASTLINK_LOOPS:-}}
if [ -z "$dir" ]; then
    dir=$(git -C "$(dirname "$0")" config --get castlink.loopsDir 2> /dev/null)
fi
if [ -z "$dir" ]; then
    echo "loops｜没给登记目录：传一个参数、设环境变量 CASTLINK_LOOPS，或者 git config castlink.loopsDir <目录>" >&2
    exit 2
fi
if [ ! -d "$dir" ]; then
    echo "loops｜登记目录不在：$dir" >&2
    exit 2
fi

modified() { stat -c %Y "$1" 2> /dev/null || stat -f %m "$1" 2> /dev/null; }

# 多少秒写成给人看的样子。
span() {
    local seconds=$1
    if [ "$seconds" -lt 120 ]; then
        echo "$seconds 秒"
    elif [ "$seconds" -lt 7200 ]; then
        echo "$((seconds / 60)) 分钟"
    else
        echo "$((seconds / 3600)) 小时 $((seconds % 3600 / 60)) 分钟"
    fi
}

clock() { date -d "@$1" '+%m-%d %H:%M:%S' 2> /dev/null || date -r "$1" '+%m-%d %H:%M:%S'; }

now=$(date +%s)
total=0
turning=0
stale=0
missing=0
broken=0
off_count=0

for entry in "$dir"/*.loop; do
    [ -e "$entry" ] || continue
    total=$((total + 1))
    name=$(basename "$entry" .loop)
    owner=""
    what=""
    heartbeat=""
    stale_after=""
    where=""
    off=""
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            '' | '#'*) continue ;;
        esac
        key=${line%%=*}
        value=${line#*=}
        # 值两头的空白不算。
        value=$(printf '%s' "$value" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        case "$key" in
            owner) owner=$value ;;
            what) what=$value ;;
            heartbeat) heartbeat=$value ;;
            stale_after) stale_after=$value ;;
            where) where=$value ;;
            off) off=$value ;;
        esac
    done < "$entry"

    head="${name}｜${owner:-（没写是谁的）}"
    tail_text="${what:-（没写做什么）}${where:+｜$where}"
    case "$stale_after" in
        '' | *[!0-9]*) stale_after="" ;;
    esac
    if [ -z "$owner" ] || [ -z "$heartbeat" ] || [ -z "$stale_after" ]; then
        broken=$((broken + 1))
        echo "${head}｜登记写坏了（owner、heartbeat、stale_after 三项都要有，stale_after 是秒数）：$entry"
        continue
    fi
    if [ -n "$off" ]; then
        off_count=$((off_count + 1))
        since=$(modified "$entry")
        echo "${head}｜有意停着 $(span $((now - since)))：${off}｜$tail_text"
        continue
    fi
    beat=$(modified "$heartbeat")
    if [ -z "$beat" ]; then
        missing=$((missing + 1))
        echo "${head}｜没有心跳文件：${heartbeat}｜期限 $(span "$stale_after")｜$tail_text"
        continue
    fi
    age=$((now - beat))
    [ "$age" -ge 0 ] || age=0
    if [ "$age" -gt "$stale_after" ]; then
        stale=$((stale + 1))
        echo "${head}｜超期：心跳停在 $(clock "$beat")（$(span "$age")前），期限 $(span "$stale_after")｜$tail_text"
    else
        turning=$((turning + 1))
        echo "${head}｜在转：心跳 $(clock "$beat")（$(span "$age")前），期限 $(span "$stale_after")｜$tail_text"
    fi
done

if [ "$total" -eq 0 ]; then
    echo "loops｜一只都没登记：$dir" >&2
    exit 2
fi
echo "loops｜登记 $total 只｜在转 ${turning}｜超期 ${stale}｜没有心跳文件 ${missing}｜登记写坏 ${broken}｜有意停着 ${off_count}｜$(date '+%m-%d %H:%M:%S')"
[ $((stale + missing + broken)) -eq 0 ]
