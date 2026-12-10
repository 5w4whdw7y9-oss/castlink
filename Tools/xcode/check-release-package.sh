#!/bin/bash
# [裁:CarPlay同机 开始]
# 发布之前查一遍：这个安装包里有没有不该发出去的东西。
#
# 带着配件证书的安装包里有私钥，只能留在自己的电脑和手机上（打包时放进去的是 Tools/xcode/embed-identity.sh）。
# 要发给别人的包必须是 CASTLINK_EMBED_IDENTITY=NO 打的、而且是不签名的构建——别人装上之后在设置里导入自己的证书。
# 这个脚本只查、不改、不发布；查出来就拒绝（退出码 1），由人去重新打包。
#
# 用法：Tools/xcode/check-release-package.sh <路径>
#   路径可以是目录（CastLink.app、.xcarchive、解开的 Payload）或者 zip（.ipa）。.ipa 只列里面的名字，不解开。
#
# 查三样：
#   1. 配件证书：名叫 AccessoryIdentity 的目录（不管在第几层、空不空）；名叫 certificate.p7b、leaf.cer、private.x963
#      的文件；以 .p7b、.x963 结尾的文件（换了名字的）。给的是目录时另看内容：正好 97 字节、以 0x04 开头的文件
#      （配件私钥就是这个样子，改了名字也认得出）。
#   2. 签名的描述文件 embedded.mobileprovision：里面有打包人的账号、团队号和设备标识，公开发的包不该带。
#      「不带证书、别人拿去自己签」的包本来就没有它；带着它，说明拿成了给自己手机签的那一份。
#   3. 没查成、没查全：给的路径读不了、既不是目录也不是 zip；里面一个文件都没有（多半是路径指错了地方）；
#      里面有读不进去的目录、读不了的 97 字节文件。说清楚是哪一处，不当成「没查出东西」。
# 只打印名字（相对路径）和问题的种类，不打印任何文件的内容。
#
# 退出码：查全了、没查出东西 0；查出来了 1；路径不对、读不了、没有东西可查、没查全、缺 unzip 是 2。

set -u

if [ $# -ne 1 ] || [ -z "$1" ]; then
    echo "用法：Tools/xcode/check-release-package.sh <CastLink.app | CastLink.ipa | 目录>"
    exit 2
fi
package="${1%/}"
found=0
unread=0
files=0

report() {
    echo "error: 发布前检查：$1"
    found=1
}
# 有一处没看到：这一遍不能说「没查出东西」。
skipped() {
    echo "error: 发布前检查：$1"
    unread=1
}

# 一个名字（包里的相对路径）犯不犯忌。比的时候不分大小写（`.P7B`、`accessoryidentity/` 这种绕不过去）；
# 打出来的还是原来的名字。
check_name() {
    local path="${1%/}" lower base
    lower=$(printf '%s' "$path" | tr '[:upper:]' '[:lower:]')
    base="${lower##*/}"
    case "/$lower/" in
    */accessoryidentity/*) report "包里有配件证书的目录：${path}" && return ;;
    esac
    case "$base" in
    certificate.p7b | leaf.cer | private.x963 | *.p7b | *.x963) report "包里有配件证书的文件：${path}" ;;
    embedded.mobileprovision) report "包里有签名的描述文件（里面有打包人的账号、团队号和设备标识）：${path}" ;;
    esac
}

if [ -d "$package" ]; then
    # 读不进去的目录（没有权限之类）：里面有什么没看到。find 的报错下面都丢掉了，所以先一个个目录看过去——
    # 读不进去的那个目录，它的上一层是列得出来的。
    while IFS= read -r -d '' directory; do
        if [ ! -r "$directory" ] || [ ! -x "$directory" ]; then
            if [ "$directory" = "$package" ]; then
                skipped "这个目录读不进去，里面有什么没法查。"
            else
                skipped "包里有一个目录读不进去，里面有什么没有查：${directory#"$package"/}"
            fi
        fi
    done < <(find "$package" -type d -print0 2> /dev/null)
    # 别的缘故让 find 没走完的，上面那一圈说不出是哪里，也算没查全。
    if [ "$unread" -eq 0 ] && ! find "$package" -mindepth 1 > /dev/null 2>&1; then
        skipped "${package} 里有地方没走到，说不出查全了。"
    fi
    while IFS= read -r -d '' path; do
        check_name "${path#"$package"/}"
        [ -f "$path" ] && files=$((files + 1))
    done < <(find "$package" -mindepth 1 -print0 2> /dev/null)
    # 换了名字的私钥：正好 97 字节、头一个字节是 0x04。只看这一个字节。
    while IFS= read -r -d '' path; do
        relative="${path#"$package"/}"
        case "/$(printf '%s' "$relative" | tr '[:upper:]' '[:lower:]')" in
        */accessoryidentity/* | *.x963 | *.p7b) continue ;;
        esac
        if [ ! -r "$path" ]; then
            skipped "包里有一个 97 字节的文件读不了，看不出是不是配件私钥：${relative}"
            continue
        fi
        if [ "$(head -c 1 "$path" 2> /dev/null | od -An -tx1 | tr -d ' \n')" = "04" ]; then
            report "包里有一个样子像配件私钥的文件（97 字节、以 0x04 开头）：${relative}"
        fi
    done < <(find "$package" -type f -size 97c -print0 2> /dev/null)
elif [ -f "$package" ]; then
    command -v unzip > /dev/null 2>&1 || {
        echo "error: 发布前检查：这台机器上没有 unzip，没法看 ${package} 里面有什么。"
        exit 2
    }
    if ! names=$(unzip -Z1 "$package" 2> /dev/null); then
        echo "error: 发布前检查：${package} 不是目录，也不是读得出的 zip（.ipa）。"
        exit 2
    fi
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        check_name "$name"
        case "$name" in */) ;; *) files=$((files + 1)) ;; esac
    done <<< "$names"
else
    echo "error: 发布前检查：找不到 ${package}。"
    exit 2
fi

# 一个文件都没有：多半是路径指错了地方（空目录、只有空目录的一层壳）。什么都没查，不说「没查出东西」。
if [ "$found" -eq 0 ] && [ "$unread" -eq 0 ] && [ "$files" -eq 0 ]; then
    echo "error: 发布前检查：${package} 里一个文件都没有，没有东西可查（路径是不是指错了地方？）。"
    exit 2
fi
if [ "$found" -ne 0 ]; then
    echo "error: 发布前检查：这个包不能发布。公开发的是不签名、不带配件证书的那一份（CASTLINK_EMBED_IDENTITY=NO、不签名打出来的），不是给自己手机装的那一份。"
    exit 1
fi
if [ "$unread" -ne 0 ]; then
    echo "error: 发布前检查：${package} 没有查全，不能当成「没查出东西」。把读不进去的地方放开（或者换一份读得全的包）再查。"
    exit 2
fi
echo "发布前检查：${package} 里没有配件证书，也没有签名的描述文件。"
# [裁:CarPlay同机 结束]
