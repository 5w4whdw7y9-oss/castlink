#!/bin/bash
# 从 Linux 这边在 Mac 上跑一件重活（编译 / 测试）。Mac 上同一时刻只许跑一份重活，所以都从这里起：
# 它在 Mac 上经 mac-heavy.sh 排队——前面有人（常驻的 mac-follow、别人手动起的）就等，轮到了才开始。
#
# 用法（在本机仓库的任何工作树里）：
#   Tools/ci/mac-run.sh <谁> '<在 Mac 上执行的命令>'
# 例：
#   Tools/ci/mac-run.sh alice 'cd ~/castlink-src && Tools/xcode/build-ios.sh'
#   MAC_HEAVY_WAIT=600 Tools/ci/mac-run.sh bob 'cd ~/castlink-src && swift build --build-tests'
#
# 退出码是那条命令的；75 是命令没有执行：等了 MAC_HEAVY_WAIT 秒（默认 3600）还轮不到、Mac 的负载等了
# MAC_HEAVY_COOL 秒（默认 900）还没降到 MAC_HEAVY_LOAD（默认 8）以下、或者这是件会让的活（MAC_HEAVY_YIELD=1，
# 常驻循环带着）而拿到锁时还有别人在排。这四个环境变量原样带到 Mac 上，说明在 mac-heavy.sh 开头。
# 这条 ssh 连接在命令跑完之前一直保持着（断开会导致 Mac 本地网络权限校验拒绝测试进程的局域网流量）。
# 命令里有会留在后台的进程（Xcode 的构建服务）时，把它的输出重定向到文件，
# 否则这条 ssh 不返回。
set -u

if [ $# -ne 2 ]; then
    sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
who=$1
# Mac 的 ssh 地址不写在仓库里：环境变量 MAC_HOST 或 CASTLINK_MAC_HOST；都没有就读仓库本地的 git 配置
# castlink.macHost（`git config castlink.macHost <用户@主机>` 记一次，同一个仓库的各棵工作树都读得到）。
mac="${MAC_HOST:-${CASTLINK_MAC_HOST:-$(git -C "$(dirname "$0")" config --get castlink.macHost 2> /dev/null)}}"
if [ -z "$mac" ]; then
    echo "mac-run：不知道 Mac 的 ssh 地址。设环境变量 CASTLINK_MAC_HOST=<用户@主机>，或者记一次：git config castlink.macHost <用户@主机>" >&2
    exit 2
fi
options=(-o ConnectTimeout=8 -o BatchMode=yes -o ServerAliveInterval=30)
here=$(cd "$(dirname "$0")" && pwd -P)

# 这几个数要拼进在 Mac 上执行的那一行里：只收数字。
settings="MAC_HEAVY_WAIT=${MAC_HEAVY_WAIT:-3600}"
for name in MAC_HEAVY_WAIT MAC_HEAVY_YIELD MAC_HEAVY_LOAD MAC_HEAVY_COOL; do
    value=${!name:-}
    case "$value" in
        "") continue ;;
        *[!0-9]*)
            echo "mac-run：${name} 要是个不带符号的整数，给的是「${value}」" >&2
            exit 2
            ;;
    esac
    [ "$name" = MAC_HEAVY_WAIT ] || settings="$settings $name=$value"
done

# Mac 上用的是 ~/castlink-setup/ 里的那一份；每次带过去，Mac 上不会留着旧版。先写到一个带进程号的临时文件再
# 改名：两个人同时排（或者和常驻循环撞上）时，直接往原文件里写会把别人正要执行的那一份截空。
ssh "${options[@]}" "$mac" \
    'mkdir -p ~/castlink-setup && incoming=~/castlink-setup/.mac-heavy.incoming.$$ && cat > "$incoming" && chmod +x "$incoming" && mv -f "$incoming" ~/castlink-setup/mac-heavy.sh' \
    < "$here/mac-heavy.sh" || exit 255

# 命令经一个临时文件带过去，免得多一层引号；跑完删掉。
script="castlink-setup/run.$(date +%s).$$.sh"
printf '%s\n' "$2" | ssh "${options[@]}" "$mac" "cat > ~/$script" || exit 255
ssh "${options[@]}" "$mac" \
    "$settings ~/castlink-setup/mac-heavy.sh '$who' /bin/bash ~/$script < /dev/null; code=\$?; rm -f ~/$script; exit \$code"
