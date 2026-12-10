#!/bin/bash
# 在 Mac 上签名编译 App，装到插着的 iPhone 上并启动。
#
# 用法：Tools/xcode/deploy-device.sh <设备标识> [步骤…]
#   设备标识：`xcrun xctrace list devices` 里括号中的那一串（UDID）。
#   步骤：build（编译并签名）、install（安装）、launch（启动），默认三步都做，按写的次序做。
#   另有 build-any：编译并签名，但**不指着哪一台手机**（对「任意 iOS 设备」编，和不签名的 build-ios.sh 同一个
#   目标）。build 是指着 <设备标识> 那一台编的——手机不在 Mac 够得着的地方就编不了，在的话 Xcode 会去问它
#   （找目标、必要时挂开发用的磁盘映像），所以 build 也算「动了手机」。build-any 不用手机在场、不碰手机；
#   签出来的包放在同一个地方，之后的 install 照常装。
#
#   环境变量 CASTLINK_DEPLOY_TREE：要编哪一份检出（默认是本脚本所在的那一份）。给了它，就是拿放在别处的这一份
#   脚本去编另一份检出——比如脚本是新的、要签的是一笔老提交。编的全是那一份检出里的东西：源码、
#   Signing.local.xcconfig、Package.resolved、版本戳（Tools/xcode/build-stamp.sh 是那一份检出自己的，写进包里的
#   提交号是那一份检出的 HEAD，不是这份脚本所在仓库的）。本脚本只带自己旁边的 bounded.sh。
#   环境变量 CASTLINK_INSTALL_STAMP：install 这一步要装的是哪一版（安装包里的提交号）。不给：包得是这份检出此刻
#   这一笔编出来的，不是就不装。给了：包里的提交号得是它，不是就不装。
#
# 前提：
# - App/Signing.local.xcconfig 填好了（团队标识、自己独有的包名前缀；模板是旁边的 .template）。
# - 配件身份的三个文件（certificate.p7b、leaf.cer、private.x963）在仓库之外的目录里，默认 ~/.mfi-cert，  [裁:CarPlay同机]
#   想换目录在 Signing.local.xcconfig 里写 CASTLINK_IDENTITY_DIR。编译时它们被放进安装包；没带齐、带的不是  [裁:CarPlay同机]
#   一套，编译这一步就失败（Tools/xcode/embed-identity.sh）。带着它们的安装包里有私钥，只能自己用。  [裁:CarPlay同机]
#   想装一个不带证书的包、装上之后在设置里导入：在 Signing.local.xcconfig 里写 CASTLINK_EMBED_IDENTITY = NO。  [裁:CarPlay同机]
#   是哪一种看结果那一行：「带配件身份 3 个文件」是带的，「0 个文件」是不带的。  [裁:CarPlay同机]
# - Xcode 里登录了 Apple 账号并且有开发证书；手机已配对、开了开发者模式、解着锁（build-any 这一步不用手机）。
# - **要在屏幕前的会话里跑**（Mac 上的终端窗口里），不要从 ssh 直接跑：第一次签名时系统会弹
#   「codesign 想访问钥匙串」，那个框只出现在屏幕前的会话里，从 ssh 跑的话签名那一步直接失败。
#   人不在 Mac 前、要从 ssh 起的时候：把这条命令写进一个 .command 文件再 `open` 它（屏幕上会开一个终端窗口）。
#
# 每一步打一行结果，最后一行长这样：
#   deploy-device｜1234567｜编译并签名：过（41 秒，带配件身份 3 个文件，版本 1234567 · 2027-01-15T08:00）｜安装：过（装的是 1234567）｜启动：过
# 「版本」「装的是」都是从签好的安装包里读回来的（Tools/xcode/build-stamp.sh 给的提交号和编译时间），设置页显示的
# 就是它。开头那个号是这份检出此刻的提交：只做 install 的时候，装上去的是包里的那一版——两个不是同一笔就不装
# （比如下一版没编成、构建目录里的包还是上一版的），免得读成「这一版装上了」。
# 完整日志在 .build/xcode-device/ 下（build.log、install.log、launch.log）。
# 退出码：做了的步骤都过为 0；哪一步不过就停在那一步，返回 1。
#
# 安装和启动都有时限（Tools/xcode/bounded.sh 说了为什么）：
# - 安装：CASTLINK_INSTALL_START_TIMEOUT 秒（默认 25）之内 install.log 里没出现「Acquired usage assertion」
#   就撤掉——这是 devicectl 动手之前打的最后一句，没出现说明手机还没被动过；出现了就等它装完，不打断。
#   认的不是头一句「Acquired tunnel connection」：头一句打出来之后，命令还可能卡在
#   「Enabling developer disk image services」上（见过卡 92 秒的），打到这一句的下一秒才动手。
# - 启动：CASTLINK_LAUNCH_TIMEOUT 秒（默认 25）没回来就撤掉。
# 这个脚本自己不判断「手机上有没有人在用」：装之前先问一次是调用它的人的事。

set -u
here=$(cd "$(dirname "$0")" && pwd -P) || exit 1

if [ $# -lt 1 ]; then
    sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
device=$1
shift
steps=${*:-build install launch}
. "$here/bounded.sh"
cd "${CASTLINK_DEPLOY_TREE:-$here/../..}" || {
    echo "进不去要编的那份检出：${CASTLINK_DEPLOY_TREE:-$here/../..}"
    exit 2
}

out=.build/xcode-device
products="$out/DerivedData/Build/Products/Debug-iphoneos"
app="$products/CastLink.app"
mkdir -p "$out"
# 这里编出来的安装包里带着配件身份的私钥（包里的文件要让 App 读得到，权限放得开）：  [裁:CarPlay同机]
# 整个构建目录只让自己这个账号进。  [裁:CarPlay同机]
chmod 0700 "$out"  # [裁:CarPlay同机]
commit=$(git rev-parse --short HEAD 2>/dev/null || echo "?")
summary="deploy-device｜${commit}"

finish() {
    echo "${summary}"
    exit "$1"
}

if [ ! -f App/Signing.local.xcconfig ]; then
    echo "没有 App/Signing.local.xcconfig：照 App/Signing.local.xcconfig.template 填一份（团队标识、包名前缀）"
    exit 2
fi

# 编译并签名。$1：给 xcodebuild 的 -destination；$2：结果那一行里这一步叫什么。两种编法只差这一个参数。
build_signed() {
    local destination=$1 label=$2
    pins=App/CastLink.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
    mkdir -p "$pins"
    cp Package.resolved "$pins/Package.resolved"
    started=$(date +%s)
    # shellcheck disable=SC2046
    nice -n 5 xcodebuild \
        -project App/CastLink.xcodeproj -scheme CastLink -configuration Debug \
        -destination "$destination" -derivedDataPath "$out/DerivedData" \
        -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
        $(Tools/xcode/build-stamp.sh) build > "$out/build.log" 2>&1
    status=$?
    seconds=$(($(date +%s) - started))
    if [ "$status" -ne 0 ]; then
        grep -E "error:|errSec|requires a development team|No profiles|No Account|Provisioning profile" \
            "$out/build.log" | sort -u | head -30
        summary="${summary}｜${label}：不过（${seconds} 秒，日志 $out/build.log）"
        # 指着手机编、手机不在：说清楚是这回事，不是代码编不过。不指着手机的那种编法也可能找不到目标
        # （比如没装 iOS 的 SDK），那不关手机的事，不说这一句。
        if [ "${destination#id=}" != "$destination" ] &&
            grep -q "Unable to find a destination matching" "$out/build.log"; then
            summary="${summary}｜Xcode 找不到 ${device} 这台手机（不在 Mac 够得着的地方、没解锁？）；不用手机在场的编法是步骤 build-any"
        fi
        finish 1
    fi
    detail="${seconds} 秒"
    # [裁:CarPlay同机 开始]
    # 安装包里带了几个配件身份的文件：只数个数，不看内容。编译过了就应当是 3 个。
    detail="${detail}，带配件身份 $(find "$app/AccessoryIdentity" -type f 2>/dev/null | wc -l | tr -d ' ') 个文件"
    # [裁:CarPlay同机 结束]
    # 设置页「版本」显示的那两项：从签好的安装包里读回来，读不到就是没写进去（会退回显示 0.1.0）。
    stamp_commit=$(plutil -extract CastLinkGitCommit raw -o - "$app/Info.plist" 2> /dev/null)
    stamp_time=$(plutil -extract CastLinkBuildTime raw -o - "$app/Info.plist" 2> /dev/null)
    detail="${detail}，版本 ${stamp_commit:-（空）} · ${stamp_time:-（空）}"
    summary="${summary}｜${label}：过（${detail}）"
}

for step in $steps; do
    case "$step" in
    build)
        build_signed "id=${device}" "编译并签名"
        ;;
    build-any)
        build_signed "generic/platform=iOS" "编译并签名（不指着手机）"
        ;;
    install)
        # 装的是哪一版从包里读，不看这份检出在哪一笔：两边对不上就不装。
        if [ ! -f "$app/Info.plist" ]; then
            summary="${summary}｜安装：没装——没有签好的安装包（${app}），先做 build 或 build-any"
            finish 1
        fi
        package=$(plutil -extract CastLinkGitCommit raw -o - "$app/Info.plist" 2> /dev/null)
        bare=${package%+}
        # 包里的提交号得像个提交号（至少 7 位十六进制，build-stamp.sh 给的就是 7 位起）：读出来是空的、太短的，
        # 拿去比「谁是谁的开头」会和什么都对得上，当成读不出。
        case "$bare" in
        *[!0-9a-f]* | "" | ? | ?? | ??? | ???? | ????? | ??????) bare="" ;;
        esac
        wanted="${CASTLINK_INSTALL_STAMP:-}"
        if [ -n "$wanted" ]; then
            # 明说了要装哪一版：包里的提交号和它一个是另一个的开头才算（末尾的 + 不比）。明说的那个也得像个
            # 提交号——只给一个「+」、给两三个字，去掉 + 之后是空的或者太短，和哪个包都「对得上」。
            case "${wanted%+}" in
            *[!0-9a-f]* | "" | ? | ?? | ??? | ???? | ????? | ??????)
                summary="${summary}｜安装：没装——CASTLINK_INSTALL_STAMP 要给包里的提交号（至少 7 位十六进制），给的是「${wanted}」"
                finish 1
                ;;
            esac
            same=0
            if [ -n "$bare" ]; then
                case "$bare" in "${wanted%+}"*) same=1 ;; esac
                case "${wanted%+}" in "$bare"*) same=1 ;; esac
            fi
            if [ "$same" = 0 ]; then
                summary="${summary}｜安装：没装——签好的包是 ${package:-读不出版本的}，不是要装的 ${wanted}"
                finish 1
            fi
        elif full=$(git rev-parse HEAD 2> /dev/null); then
            # 没明说：包得是这份检出此刻这一笔编出来的。（不在 git 仓库里的检出没有号可比，不拦。）
            same=0
            if [ -n "$bare" ]; then
                case "$full" in "$bare"*) same=1 ;; esac
            fi
            if [ "$same" = 0 ]; then
                summary="${summary}｜安装：没装——签好的包是 ${package:-读不出版本的}，这份检出在 ${commit}，不是同一笔（这一笔还没编成、包是之前的？）。先编这一笔；要装的就是那一版的话明说：CASTLINK_INSTALL_STAMP=${package:-<包里的提交号>}"
                finish 1
            fi
        fi
        wait_start="${CASTLINK_INSTALL_START_TIMEOUT:-25}"
        bounded_start "$wait_start" "$out/install.log" "Acquired usage assertion" \
            xcrun devicectl device install app --device "$device" "$app"
        status=$?
        if [ "$status" -eq 0 ]; then
            summary="${summary}｜安装：过${package:+（装的是 ${package}）}"
        elif [ "$status" -eq 124 ]; then
            summary="${summary}｜安装：${wait_start} 秒还没轮到动手，已撤掉（手机没有被动过；日志 $out/install.log）"
            finish 1
        else
            tail -12 "$out/install.log"
            summary="${summary}｜安装：不过（日志 $out/install.log）"
            finish 1
        fi
        ;;
    launch)
        wait_launch="${CASTLINK_LAUNCH_TIMEOUT:-25}"
        bundle=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$app/Info.plist" 2>/dev/null)
        bounded "$wait_launch" xcrun devicectl device process launch --device "$device" "$bundle" > "$out/launch.log" 2>&1
        status=$?
        if [ "$status" -eq 0 ]; then
            summary="${summary}｜启动：过"
        elif [ "$status" -eq 124 ]; then
            summary="${summary}｜启动：${wait_launch} 秒没回来，已撤掉（日志 $out/launch.log）"
            finish 1
        else
            tail -12 "$out/launch.log"
            summary="${summary}｜启动：不过（日志 $out/launch.log）"
            finish 1
        fi
        ;;
    *)
        echo "不认识的步骤：${step}（见本脚本开头的用法）"
        exit 2
        ;;
    esac
done
finish 0
