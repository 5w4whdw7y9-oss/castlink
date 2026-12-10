#!/bin/bash
# 在 Linux 上跑：手机不在 Mac 旁边时，经「远程手机通道」把 Mac 上编好签好的 CastLink 装到手机上。只装，不启动。
#
# 通道是什么：手机插在设备所有者身边的另一台机器上，那台机器的 usbmuxd 口子经 ssh 转成跑这个脚本的机器上的一个套接字；
# 这边拿 pymobiledevice3 经它和手机说话（装包、取 App 的文件走的是老的那一套服务，不用 iOS 17 起的新隧道，
# 所以不用 root）。启动 App 做不到——那要新隧道。通道目录里要有什么见下面「环境变量」里 PHONE_REMOTE 那一条。
#
# 用法：
#   CASTLINK_USER_SAID='<设备所有者的同意说明>' Tools/xcode/remote-install.sh <current|fallback> <要装的提交短号> [--dry-run]
#     current   Mac 上此刻编好签好的那一份（~/castlink-device/.build/xcode-device/DerivedData/…/CastLink.app）
#     fallback  Mac 上留着的回退包（~/castlink-device/.build/xcode-device/fallback/CastLink.app）
#     提交短号  要装的是哪一笔。Mac 上那一份的版本戳（Info.plist 的 CastLinkGitCommit）对不上就不装——
#               免得把正好放在那里的另一版装上去。
#     --dry-run 只做检查（通道上有没有手机、Mac 上那一份是哪一版、手机闲不闲），不取包、不装。
#   Mac 上的摆法是这个脚本认定的：~/castlink-device 是给签名装机单放的一份工作副本，deploy-device.sh 在它里面
#   编并签出来的包就在 .build/xcode-device/ 下。
#
# 护栏（装包会结束正在跑的 App：设备正在使用时会打断当前投屏）：
# - **需有设备所有者的明确同意**：不给 CASTLINK_USER_SAID（设备所有者同意安装或检查的说明）不动手，该说明记进日志。
#   只检查（--dry-run）也要：检查那一步会读手机上的记录。
# - 装之前先只读地取一次 App 的记录，下面任何一条成立就**不装**、退出 3：有一遍投屏开了没结束、后面也没有
#   新的启动（正在投，或者分不出）；记录取不到、是空的、有读不懂的行（不知道）；最近 CASTLINK_QUIET_SECONDS 秒
#   （默认 600）里有新记录。细的写在下面「三」。手机上还没装过这个 App 的不用查。
#   CASTLINK_INSTALL_FORCE=1 跳过这一条——**只在设备所有者明确要求强制安装时才许带，平时不带**；
#   带着它跑，输出里有带「!!!」的记号。
# - **带证书的安装包里有私钥**（配件身份是编进包里的）。它离开 Mac 的范围只许是：到跑这个脚本的机器、经这条
#   通道装到那一部手机。所以：检查都过了才从 Mac 取；取来放在内存盘上一个只有本账号进得去的
#   临时目录里（默认 /dev/shm，不落硬盘）；装完、没装成、被打断，都当场删掉；不进仓库、不放别处、不留副本。
# - 取来的和 Mac 上的逐个文件对过摘要才装（少一个、多一个、差一个字节都不装）。
# - 一次只跑一个（通道目录里一把锁）。
#
# 环境变量：
#   PHONE_REMOTE           通道目录（不给就读 git 配置 castlink.phoneRemoteDir）：里面有 usbmuxd.sock、venv/bin/pymobiledevice3，
#                          这个脚本的锁和日志（install.log，只记时刻、哪一版、结果，不记设备标识）也放这里。
#   PHONE_REMOTE_TOOL      和手机说话的那条命令（可以带参数，按空白分开）。默认：通道目录里有 rphone.py 就是
#                          `venv/bin/python rphone.py`（包了一层的 pymobiledevice3：插手机的那台机器的 usbmuxd 连得上
#                          手机却不把它列出来时，照编号直接找它），没有就是 `venv/bin/pymobiledevice3`。
#   CASTLINK_MAC           Mac 的 ssh 地址（也认 CASTLINK_MAC_HOST；都不给就读 git 配置 castlink.macHost）。
#                          CASTLINK_MAC_SSH：连它用的命令（默认 ssh，带超时）。
#   这两样是本机才有的，不写在仓库里：`git config <键> <值>` 记一次，同一个仓库的各棵工作树都读得到。
#   CASTLINK_SCRATCH       临时目录建在哪（默认 /dev/shm）。
#   CASTLINK_INSTALL_FLAGS 给 `apps install` 的选项（默认 --developer：开发签名的包）。CASTLINK_INSTALL_TIMEOUT：
#                          装这一步最多等多少秒（默认 600）。别的每一句各有时限（30–120 秒），到点当成没成。
#
# 每一步打一行 `remote-install｜…`。退出码：0 装好了（或只检查、可以装）；2 前提不成立（未提供设备所有者同意说明、通道上
# 没有手机或不止一台、Mac 上不是要装的那一版）；3 手机在用或没法确认，没装；1 取包 / 核对 / 安装没成。

set -u

usage() {
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

which=${1:-}
want=${2:-}
dry=0
case "${3:-}" in
"") ;;
--dry-run) dry=1 ;;
*) usage ;;
esac
case "$which" in
current) mac_dir='castlink-device/.build/xcode-device/DerivedData/Build/Products/Debug-iphoneos' ;;
fallback) mac_dir='castlink-device/.build/xcode-device/fallback' ;;
*) usage ;;
esac
case "$want" in
*[!0-9a-f]* | "") usage ;;
esac
[ ${#want} -ge 7 ] || usage

local_setting() { git -C "$(dirname "$0")" config --get "$1" 2> /dev/null; }
remote_dir=${PHONE_REMOTE:-$(local_setting castlink.phoneRemoteDir)}
if [ -z "$remote_dir" ]; then
    echo "remote-install｜不知道通道目录在哪。设环境变量 PHONE_REMOTE=<目录>，或者记一次：git config castlink.phoneRemoteDir <目录>"
    exit 2
fi
if [ -n "${PHONE_REMOTE_TOOL:-}" ]; then
    # shellcheck disable=SC2206
    tool=($PHONE_REMOTE_TOOL)
elif [ -f "$remote_dir/rphone.py" ]; then
    tool=("$remote_dir/venv/bin/python" "$remote_dir/rphone.py")
else
    tool=("$remote_dir/venv/bin/pymobiledevice3")
fi
mac=${CASTLINK_MAC:-${CASTLINK_MAC_HOST:-$(local_setting castlink.macHost)}}
if [ -z "$mac" ]; then
    echo "remote-install｜不知道 Mac 的 ssh 地址。设环境变量 CASTLINK_MAC_HOST=<用户@主机>，或者记一次：git config castlink.macHost <用户@主机>"
    exit 2
fi
mac_ssh=${CASTLINK_MAC_SSH:-ssh -o ConnectTimeout=8 -o BatchMode=yes}
scratch_root=${CASTLINK_SCRATCH:-/dev/shm}
quiet=${CASTLINK_QUIET_SECONDS:-600}
flags=${CASTLINK_INSTALL_FLAGS-"--developer"}
log="$remote_dir/install.log"
export PYMOBILEDEVICE3_USBMUX="${PYMOBILEDEVICE3_USBMUX:-$remote_dir/usbmuxd.sock}"

say() { echo "remote-install｜$*"; }
# 日志里不留设备标识：UDID（25 或 40 位十六进制）、CoreDevice 的那种带横线的一串。
masked() {
    sed -E 's/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4,16}(-[0-9A-Fa-f]{4}){0,3}(-[0-9A-Fa-f]{12})?/<id>/g; s/[0-9A-Fa-f]{40}/<id>/g'
}
record() {
    printf '%s｜%s｜要装 %s｜%s\n' "$(date '+%m-%d %H:%M:%S')" "$which" "$want" "$*" >> "$log" 2> /dev/null || :
}

said=${CASTLINK_USER_SAID:-}
if [ -z "$said" ]; then
    say "没有给 CASTLINK_USER_SAID（设备所有者同意安装或检查的说明）：安装或读取设备前须有设备所有者的明确同意。没有动手机。"
    exit 2
fi
[ -x "${tool[0]}" ] || {
    say "找不到和手机说话的工具：${tool[0]}（通道没搭好？）。没有动手机。"
    exit 2
}

mkdir -p "$remote_dir" || exit 2
exec 9> "$remote_dir/install.lock"
if ! flock -n 9; then
    say "另一遍正在装（$remote_dir/install.lock 被占着）。这一遍不做。"
    exit 2
fi

scratch=$(mktemp -d "$scratch_root/castlink-pkg.XXXXXX") || {
    say "建不了临时目录（${scratch_root}）"
    exit 1
}
chmod 0700 "$scratch"
# 取来的包、取回的记录都在这个目录里：不管怎么退出都删掉。被打断时正和手机说着的那一句先收掉——等它自己
# 说完（装包最长十分钟）的话，包就在这里多留那么久。
talking=""
cleanup() {
    [ -n "$talking" ] && kill "$talking" 2> /dev/null
    rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$dry" = "1" ]; then doing="只检查"; else doing="要装"; fi
record "开始（${doing}）｜同意说明：$(printf '%s' "$said" | tr '\n' ' ' | cut -c1-120)"

# 和手机说的每一句都有时限：手机锁着、等人点「信任」的时候工具会一直等。
# 放到后台再等：这样打断信号来了当场就能收场（前台的命令不返回，bash 不处理信号）。
phone() {
    local limit=$1 result
    shift
    if [ -s "$scratch/udid" ]; then
        timeout "$limit" "${tool[@]}" "$@" --udid "$(cat "$scratch/udid")" &
    else
        timeout "$limit" "${tool[@]}" "$@" &
    fi
    talking=$!
    wait "$talking"
    result=$?
    talking=""
    return "$result"
}

# 一、通道上是不是正好一台手机。
if ! phone 30 usbmux list > "$scratch/devices.json" 2> "$scratch/devices.err"; then
    say "通道不通（$(head -1 "$scratch/devices.err" | masked | cut -c1-120)）。手机没插、没解锁，或者转口子的那一头断了。"
    record "没装：通道不通"
    exit 2
fi
count=$(python3 - "$scratch/devices.json" "$scratch/udid" << 'PY'
import json, sys
try:
    devices = json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError):
    print(-1)
    sys.exit(0)
if not isinstance(devices, list):
    print(-1)
    sys.exit(0)
# 同一台手机可能既按数据线又按网络各列一行：按标识数台数。
names = set()
for device in devices:
    if isinstance(device, dict):
        name = device.get("Identifier") or device.get("UniqueDeviceID") or device.get("SerialNumber")
        if name:
            names.add(str(name))
# 正好一台：后面每一句都指名对它说（列了两行的那种，不指名工具会停下来问选哪一行）。标识只写进临时目录。
if len(names) == 1:
    open(sys.argv[2], "w", encoding="utf-8").write(names.pop())
    print(1)
else:
    print(len(names))
PY
)
if [ "$count" != "1" ]; then
    case "$count" in
    0) say "通道上没有手机。没有装。" ;;
    -1) say "读不懂 usbmux list 的输出。没有装。" ;;
    *) say "通道上有 $count 台设备，分不清装哪一台。没有装。" ;;
    esac
    record "没装：通道上的设备数 $count"
    exit 2
fi
say "通道上有一台手机"

# 二、Mac 上那一份是哪一版、包名是什么。这一步只读 Info.plist，包还在 Mac 上。
info=$($mac_ssh "$mac" "/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' -c 'Print CastLinkGitCommit' ~/'$mac_dir'/CastLink.app/Info.plist" 2> /dev/null)
bundle=$(printf '%s\n' "$info" | sed -n 1p)
have=$(printf '%s\n' "$info" | sed -n 2p)
if [ -z "$bundle" ] || [ -z "$have" ]; then
    say "读不到 Mac 上那一份的包名和版本戳（${which}：~/$mac_dir/CastLink.app）。没有装。"
    record "没装：读不到 Mac 上的包"
    exit 2
fi
case "$have" in
"$want"*) ;;
*)
    case "$want" in
    "$have"*) ;;
    *)
        say "Mac 上那一份（${which}）是 ${have}，不是要装的 ${want}。没有装。"
        record "没装：Mac 上是 $have"
        exit 2
        ;;
    esac
    ;;
esac
say "Mac 上那一份（${which}）是 $have"

# 三、手机上是不是正在投。只读：取 App 的记录，照四条判——
#   1. 找最近一次开投。没有开投、或者它后面有结束 → 没在投，可以装。
#   2. 它后面没有结束、但有一次新的启动（新启动之后没再开投）→ 那一遍已经没了，可以装。
#   3. 没有结束、也没有新的启动 → 不装。再看速率汇总（app.periodic.jsonl，投着时每 10 秒多一行）最后一行的时刻：
#      两分钟以内 → 说「正在投」；很久没动、或者取不到 → 说「不知道」。
#   4. 记录取不到 / 是空的 / 有读不懂的行 → 不装，说「不知道」。
# 不按「最后一条记录离现在多久」来猜：平稳投着的时候事件记录本来就没有新的一条，一遍几个小时的投屏照那样猜
# 会被当成闲着。
directory='Library/Application Support/Diagnostics'
fresh=120
# 从 App 的记录目录里取一个文件。命令没成就当没取到：它留下的东西（空的、半份）不看——半份里可能正好缺了
# 末尾那条「开始投屏」。
pull() {
    rm -f "$2"
    if phone 120 apps pull "$bundle" "$directory/$1" "$2" > /dev/null 2>&1 && [ -f "$2" ]; then
        return 0
    fi
    rm -f "$2"
    return 1
}
# 读记录的那一段。两种用法：
#   judge events <安静秒数> <记录文件…（从旧到新）>   打一行：OK … / UNKNOWN … / BUSY … / NEED-PREVIOUS / OPEN <一句话：最近一次开投怎么样>
#   judge periodic <速率汇总文件>                     打最后一条完整的行离现在多少秒（整数），读不出打 none
# CASTLINK_CHECK_NOW=<ISO 时刻>：把「现在」定在这一刻（只给用例用）。
judge() {
    python3 - "$@" << 'PY'
import json, os, sys
from datetime import datetime, timezone


def when(text):
    try:
        moment = datetime.fromisoformat(str(text).replace("Z", "+00:00"))
    except Exception:
        return None
    return moment if moment.tzinfo else moment.replace(tzinfo=timezone.utc)


def now():
    fixed = os.environ.get("CASTLINK_CHECK_NOW")
    return when(fixed) if fixed else datetime.now(timezone.utc)


def load(path):
    """(记录, 毛病)。有一行读不懂就整份不要：取到的可能不全，看得到的部分不能当全部。"""
    try:
        lines = [line for line in open(path, encoding="utf-8", errors="replace") if line.strip()]
    except OSError:
        return None, "打不开"
    if not lines:
        return None, "是空的"
    rows, bad = [], 0
    for line in lines:
        try:
            row = json.loads(line)
        except ValueError:
            bad += 1
            continue
        if isinstance(row, dict):
            rows.append(row)
        else:
            bad += 1
    if bad:
        return None, "里有 %d 行读不懂（共 %d 行），可能没取全" % (bad, len(lines))
    return rows, None


def note_of(row):
    note = row.get("note")
    if row.get("kind") == "note" and isinstance(note, dict):
        return note
    return None


def number(note):
    fields = note.get("fields")
    if isinstance(fields, list):
        for field in fields:
            if isinstance(field, dict) and field.get("name") == "n":
                return field.get("value")
    return None


def is_start(row):
    note = note_of(row)
    return row.get("kind") == "sessionStarted" or (note is not None and note.get("topic") == "cast.start")


def ended_number(row):
    """这一条是带编号的结束（cast.end）就交回它的编号；不是、或者没带编号，交回 None。"""
    note = note_of(row)
    if note is not None and note.get("topic") == "cast.end":
        return number(note)
    return None


def is_any_end(row):
    note = note_of(row)
    return row.get("kind") == "sessionEnded" or (note is not None and note.get("topic") == "cast.end")


def events(quiet, paths):
    rows = []
    for path in paths:
        part, problem = load(path)
        if part is None:
            return "UNKNOWN 不知道：取回来的记录（%s）%s" % (os.path.basename(path), problem)
        rows.extend(part)
    # 最近一次开投在哪一条、是第几遍。编号只在带编号的那一笔（cast.start）里有；另一种开头（sessionStarted）
    # 不带编号，紧跟在同一遍带编号的那一笔后面时沿用它的。中间隔着一次启动、隔着这一遍自己的结束（编号
    # 对得上的 cast.end）、或者隔着一笔不带编号的结束（分不出是哪一遍的），就认不出是第几遍——不能把上一遍
    # 的编号安到这一遍头上。
    last, which, current = None, None, None
    for index, row in enumerate(rows):
        if row.get("kind") in ("launched", "sessionEnded"):
            current = None
        elif current is not None and ended_number(row) == current:
            current = None
        elif is_start(row):
            note = note_of(row)
            if note is not None:
                current = number(note)
            last, which = index, current
    label = "（第 %s 遍）" % which if which is not None else "（认不出是第几遍）"
    if last is None:
        # 这一份里没有开投。里面有一次启动：更早的投屏（有的话）后面就跟着这次启动，也都没了。
        if not any(row.get("kind") == "launched" for row in rows):
            return "NEED-PREVIOUS"
        verdict = "OK 没在投：这一次启动以来没有开过投"
    else:
        after = rows[last + 1:]
        # 拿不准的一律往「不装」那一头放：
        # - 知道是第几遍：只认编号对得上的 cast.end。不带编号的结束（sessionEnded）、别的编号的 cast.end 可能是
        #   上一遍迟到的（上一遍的结束还没写完、下一遍已经开了投，这种先后有过），不算这一遍的结束。
        # - 认不出是第几遍：后面的结束认不出是不是它的，不拿来放行。
        # 后面有一次新的启动的，不管认不认得出第几遍，那一遍都已经没了。
        if which is not None and any(ended_number(row) == which for row in after):
            verdict = "OK 没在投：最近一次开投%s后面有结束" % label
        elif any(row.get("kind") == "launched" for row in after):
            verdict = "OK 没在投：最近一次开投%s没有结束，但后面有一次新的启动、之后没再开投，那一遍已经没了" % label
        elif which is None and any(is_any_end(row) for row in after):
            return "OPEN 最近一次开投%s后面有结束、可认不出是不是它的，后面没有新的启动" % label
        else:
            return "OPEN 最近一次开投%s没有结束、后面没有新的启动" % label
    if quiet > 0:
        times = [moment for moment in (when(row.get("time")) for row in rows) if moment is not None]
        if not times:
            return "UNKNOWN 不知道：记录里没有可读的时刻"
        idle = (now() - max(times)).total_seconds()
        if idle < quiet:
            return "BUSY 最后一条记录在 %d 秒前（要求闲 %d 秒）" % (idle, quiet)
    return verdict


def periodic(path):
    try:
        lines = [line for line in open(path, encoding="utf-8", errors="replace") if line.strip()]
    except OSError:
        return "none"
    # 最后一行可能正写到一半：往前找最后一条读得出时刻的。
    for line in reversed(lines[-5:]):
        try:
            moment = when(json.loads(line).get("time"))
        except Exception:
            continue
        if moment is not None:
            return str(int((now() - moment).total_seconds()))
    return "none"


if sys.argv[1] == "events":
    print(events(int(sys.argv[2]), sys.argv[3:]))
else:
    print(periodic(sys.argv[2]))
PY
}
# 第 3 条：有一遍开了没结束、后面没有新的启动。看速率汇总最后一行离现在多久。
open_cast() {
    local phrase=${1:-} age=none
    if pull app.periodic.jsonl "$scratch/app.periodic.jsonl" && [ -s "$scratch/app.periodic.jsonl" ]; then
        age=$(judge periodic "$scratch/app.periodic.jsonl")
    fi
    case "$age" in
    none | "")
        verdict="UNKNOWN 不知道：${phrase}；速率汇总取不到或者一行都没有，分不出是正在投、还没出画面，还是 App 没了"
        ;;
    *)
        if [ "$age" -le "$fresh" ] && [ "$age" -ge -60 ]; then
            verdict="BUSY 正在投：${phrase}；速率汇总最后一行在 ${age} 秒前"
        else
            verdict="UNKNOWN 不知道：${phrase}；速率汇总最后一行在 ${age} 秒前，分不出是 App 被挂起了、没了，还是画面那一路停了"
        fi
        ;;
    esac
}

if [ "${CASTLINK_INSTALL_FORCE:-0}" = "1" ]; then
    say "!!! 带着 CASTLINK_INSTALL_FORCE=1：检查不过也会照装。这个开关只在设备所有者明确要求强制安装时才许带 !!!"
fi
verdict=""
if ! phone 60 apps query "$bundle" > "$scratch/installed.json" 2> /dev/null; then
    verdict="UNKNOWN 不知道：问不到手机上装没装这个 App"
elif ! python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])) else 1)' "$scratch/installed.json" 2> /dev/null; then
    verdict="OK 手机上还没有装这个 App"
elif ! pull app.jsonl "$scratch/app.jsonl"; then
    verdict="UNKNOWN 不知道：取不到 App 的记录"
elif [ ! -s "$scratch/app.jsonl" ]; then
    verdict="UNKNOWN 不知道：取回来的记录是空的"
else
    verdict=$(judge events "$quiet" "$scratch/app.jsonl")
    if [ "$verdict" = "NEED-PREVIOUS" ]; then
        # 这一份不是从一次启动的开头记起的（平常不会）：连上一份一起看。
        if pull app.previous.jsonl "$scratch/app.previous.jsonl" && [ -s "$scratch/app.previous.jsonl" ]; then
            verdict=$(judge events "$quiet" "$scratch/app.previous.jsonl" "$scratch/app.jsonl")
            [ "$verdict" != "NEED-PREVIOUS" ] || verdict="UNKNOWN 不知道：这一份和上一份记录里都没有一次启动，分不出前面有没有没结束的投屏"
        else
            verdict="UNKNOWN 不知道：这一份记录不是从一次启动的开头记起的，上一份又取不到"
        fi
    fi
    case "$verdict" in
    OPEN*) open_cast "${verdict#OPEN }" ;;
    esac
    # 那一段自己出错退出的时候没有输出：也是不知道。
    [ -n "$verdict" ] || verdict="UNKNOWN 不知道：判记录的那一段没有给出结论"
fi
# 取回的记录只为判这一句，判完就删（收场时还会连目录一起删）。
rm -f "$scratch/app.jsonl" "$scratch/app.previous.jsonl" "$scratch/app.periodic.jsonl"
say "手机上是不是正在投：${verdict}"
case "$verdict" in
OK*) ;;
*)
    if [ "${CASTLINK_INSTALL_FORCE:-0}" != "1" ]; then
        say "不装。正在投或者没法确认，请先与设备所有者确认后再决定是否安装。安装包没有离开 Mac。"
        record "没装：${verdict}"
        exit 3
    fi
    say "!!! CASTLINK_INSTALL_FORCE=1：检查没过，照装 !!!"
    ;;
esac

if [ "$dry" = "1" ]; then
    say "只检查（--dry-run）：可以装。安装包没有离开 Mac。"
    record "只检查：${verdict}"
    exit 0
fi

# 四、取包。检查都过了才取；放在内存盘上的临时目录里。Mac 那一头不带「._」开头的附属文件（带了它们包里就
# 多出没签过名的文件，装不上），取来之后逐个文件对摘要。
manifest='find CastLink.app -type f -print0 | LC_ALL=C sort -z | xargs -0'
$mac_ssh "$mac" "cd ~/'$mac_dir' && COPYFILE_DISABLE=1 tar -cf - CastLink.app" 2> "$scratch/fetch.err" | tar -C "$scratch" -xf - 2>> "$scratch/fetch.err"
fetched=("${PIPESTATUS[@]}")
if [ "${fetched[0]}" -ne 0 ] || [ "${fetched[1]}" -ne 0 ] || [ ! -f "$scratch/CastLink.app/Info.plist" ]; then
    say "没取成（$(head -1 "$scratch/fetch.err" | cut -c1-120)）。没有装；取到一半的已删。"
    record "没装：取包没成"
    exit 1
fi
there=$($mac_ssh "$mac" "cd ~/'$mac_dir' && $manifest shasum -a 256 | shasum -a 256 | cut -d' ' -f1" 2> /dev/null)
here=$(cd "$scratch" && eval "$manifest sha256sum" | sha256sum | cut -d' ' -f1)
if [ -z "$there" ] || [ "$there" != "$here" ]; then
    say "取来的和 Mac 上的对不上（逐个文件的摘要不一样）。没有装；取来的已删。"
    record "没装：摘要对不上"
    exit 1
fi
stamp=$(python3 - "$scratch/CastLink.app/Info.plist" << 'PY'
import plistlib, sys
try:
    info = plistlib.load(open(sys.argv[1], "rb"))
except Exception:
    info = {}
print("%s %s" % (info.get("CFBundleIdentifier", ""), info.get("CastLinkGitCommit", "")))
PY
)
if [ "$stamp" != "$bundle $have" ]; then
    say "取来的这一份的包名 / 版本戳和刚才读到的不一样（Mac 上那一份在这当中被换过？）。没有装；取来的已删。"
    record "没装：取来的不是刚才那一份"
    exit 1
fi
files=$(find "$scratch/CastLink.app" -type f | wc -l | tr -d ' ')
say "取来了：${have}，$files 个文件，摘要对得上"

# 五、装。只装，不启动。
say "装 ${have}（${which}）……"
# shellcheck disable=SC2086
phone "${CASTLINK_INSTALL_TIMEOUT:-600}" apps install $flags "$scratch/CastLink.app" > "$scratch/install.out" 2>&1
installed=$?
masked < "$scratch/install.out" | tail -3 | cut -c1-200 | sed 's/^/remote-install｜  /'
if [ "$installed" -ne 0 ]; then
    say "没装成（apps install 退出码 ${installed}）。取来的包已删。"
    record "没装成：apps install 退出码 ${installed}"
    exit 1
fi
if phone 60 apps query "$bundle" > "$scratch/after.json" 2> /dev/null &&
    python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])) else 1)' "$scratch/after.json" 2> /dev/null; then
    say "装好了：${have}。手机上查得到这个 App；没有启动。取来的包已删。"
    record "装好了：$have"
else
    say "apps install 说装好了，可手机上查不到这个 App——当没装成，请在手机上直接确认。取来的包已删。"
    record "没装成：装完查不到"
    exit 1
fi
exit 0
