#!/bin/bash
# 打一个能装的 .ipa（在 mac 上跑）。包名、主屏幕上的名字都能在这一条命令里换掉。
#
# 用法：Tools/xcode/package-ipa.sh [unsigned|signed] [选项]
#
#   unsigned（默认）  不签名、不带配件证书的包。装的时候要自己重签（Sideloadly / AltStore / TrollStore），
#                     装上之后在 App 的设置里导入自己的那套配件身份。这种包可以发给别人，发之前它自己会过一遍
#                     Tools/xcode/check-release-package.sh。
#   signed            用你自己的团队签名导出的包（描述文件里列着 UDID 才能装）。要 App/Signing.local.xcconfig
#                     里填了 DEVELOPMENT_TEAM，或者命令行给 --team。
#
# 选项：
#   --bundle-prefix <前缀>  包名前缀，最终是「前缀.CastLink」。不给就取 App/CastLink.xcconfig 里的
#                           CASTLINK_BUNDLE_PREFIX。**和作者那份同时装在一台手机上时必须不一样**：同一个包名
#                           装第二份，系统当成升级，或者因为签名不同直接拒绝。
#   --display-name <名字>   主屏幕上显示的名字，不给就取 CASTLINK_DISPLAY_NAME（默认「CastLink 媒体键」）。
#   --team <团队标识>       signed 用。10 位，Xcode 的「设置 › Accounts」里能看到。
#   --method <方式>         signed 用：development（默认，给列在描述文件里的手机）或 ad-hoc。
#   --out <目录>            产物放哪，默认 build/ipa。
#   --with-identity         unsigned 用：把 ~/.mfi-cert 那套配件身份放进包里。**带私钥，只能自己用**，
#                           带上之后不会再过发布前检查（那个检查正是拦这个的）。
#
# 只打印一条结果，最后一行长这样：
#   package-ipa｜1234567｜不签名：过（com.castlink.media.CastLink｜CastLink 媒体键，412 秒｜build/ipa/CastLink-1234567.ipa）
# 完整日志在 <out>/archive.log、<out>/export.log 下。
# 退出码：成了 0；编不过、导出不过、查出来不该发的东西 1；用法不对、不是 mac、没有 Xcode、没有团队标识 2。

set -u
cd "$(dirname "$0")/../.." || exit 1

usage() {
    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

mode=unsigned
prefix=
display=
team=
method=development
out=build/ipa
with_identity=no

while [ $# -gt 0 ]; do
    case "$1" in
    unsigned | signed) mode=$1 ;;
    --bundle-prefix) prefix=${2:-} ; shift ;;
    --display-name) display=${2:-} ; shift ;;
    --team) team=${2:-} ; shift ;;
    --method) method=${2:-} ; shift ;;
    --out) out=${2:-} ; shift ;;
    --with-identity) with_identity=yes ;;
    -h | --help) usage ;;
    *) echo "不认识的参数：$1（Tools/xcode/package-ipa.sh --help）" >&2 ; exit 2 ;;
    esac
    shift
done

# 从 xcconfig 里取一项的值（最后一行、去掉行尾空白）。文件里这一项前面有 // 注释，值本身不带空格。
setting() {
    sed -n "s/^$1[[:space:]]*=[[:space:]]*//p" App/CastLink.xcconfig | tail -1 | sed 's/[[:space:]]*$//'
}

[ -z "$prefix" ] && prefix=$(setting CASTLINK_BUNDLE_PREFIX)
[ -z "$display" ] && display=$(setting CASTLINK_DISPLAY_NAME)

if [ "$(uname -s)" != Darwin ]; then
    echo "error: 打 .ipa 只能在 mac 上：这里没有 Xcode、iOS SDK 和 codesign（现在是 $(uname -s)）。" >&2
    echo "       在别的机器上要出包，用 .github/workflows/ipa.yml 那一份（GitHub 的 macos runner）。" >&2
    exit 2
fi
if ! command -v xcodebuild > /dev/null 2>&1; then
    echo "error: 没有 xcodebuild：装 Xcode，或者 xcode-select --switch 到它。" >&2
    exit 2
fi
if [ -z "$prefix" ]; then
    echo "error: 没有包名前缀：App/CastLink.xcconfig 里 CASTLINK_BUNDLE_PREFIX 是空的，也没给 --bundle-prefix。" >&2
    exit 2
fi
if [ "$mode" = signed ] && [ -z "$team" ] && [ -f App/Signing.local.xcconfig ]; then
    team=$(sed -n 's/^DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*//p' App/Signing.local.xcconfig | tail -1 | sed 's/[[:space:]]*$//')
fi
if [ "$mode" = signed ] && [ -z "$team" ]; then
    echo "error: 签名导出要团队标识：--team ABCDE12345，或者在 App/Signing.local.xcconfig 里写 DEVELOPMENT_TEAM。" >&2
    echo "       只想要一个能装的包、自己重签名：不带 signed（Tools/xcode/package-ipa.sh）。" >&2
    exit 2
fi

mkdir -p "$out" || exit 2
# 之后的路径都当绝对路径用：打包那一步会 cd 进临时目录去 zip，相对路径到那里就不是同一个地方了。
out=$(cd "$out" && pwd) || exit 2
commit=$(git rev-parse --short HEAD 2>/dev/null || echo "?")
bundle="$prefix.CastLink"
summary="package-ipa｜${commit}"
archive="$out/CastLink.xcarchive"
app="$archive/Products/Applications/CastLink.app"
started=$(date +%s)

finish() {
    echo "$summary"
    exit "$1"
}

# Xcode 把依赖版本记在工程自己的 Package.resolved 里：先拷一份，和仓库根目录那份一致。
pins=App/CastLink.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
mkdir -p "$pins"
cp Package.resolved "$pins/Package.resolved"
rm -rf "$archive"

settings=(
    -project App/CastLink.xcodeproj -scheme CastLink -configuration Release
    -destination 'generic/platform=iOS' -derivedDataPath "$out/DerivedData"
    -archivePath "$archive"
    CASTLINK_BUNDLE_PREFIX="$prefix" CASTLINK_DISPLAY_NAME="$display"
)
# shellcheck disable=SC2207
settings+=($(Tools/xcode/build-stamp.sh))

if [ "$mode" = unsigned ]; then
    # 不签名的包：谁编都编得出来，不需要账号，也不需要这台 Mac 上有什么证书。
    settings+=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO)
    if [ "$with_identity" = no ]; then
        settings+=(CASTLINK_EMBED_IDENTITY=NO)
    else
        summary="${summary}｜带配件身份（只能自己用）"
    fi
else
    settings+=(-allowProvisioningUpdates -allowProvisioningDeviceRegistration)
fi

# shellcheck disable=SC2086
nice -n 5 xcodebuild "${settings[@]}" archive > "$out/archive.log" 2>&1
status=$?
if [ "$status" -ne 0 ] || [ ! -d "$app" ]; then
    grep -E "error:|errSec|requires a development team|No profiles|No Account|Provisioning profile" \
        "$out/archive.log" | sort -u | head -30
    summary="${summary}｜编译：不过（日志 $out/archive.log）"
    finish 1
fi

# 编出来的包里读回来的包名和名字：命令行给的值有没有真的进包，只有读回来才知道。
built=$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist" 2> /dev/null)
shown=$(plutil -extract CFBundleDisplayName raw -o - "$app/Info.plist" 2> /dev/null)
if [ "$built" != "$bundle" ]; then
    summary="${summary}｜编译：不过（包里是 ${built:-空}，要的是 ${bundle}）"
    finish 1
fi
stamp=$(plutil -extract CastLinkGitCommit raw -o - "$app/Info.plist" 2> /dev/null)

ipa="$out/CastLink-${commit}.ipa"
[ "$mode" = unsigned ] && ipa="$out/CastLink-${commit}-unsigned.ipa"
rm -f "$ipa"

if [ "$mode" = signed ]; then
    options="$out/ExportOptions.plist"
    cat > "$options" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>${method}</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>${team}</string>
	<key>compileBitcode</key>
	<false/>
	<key>stripSwiftSymbols</key>
	<true/>
</dict>
</plist>
PLIST
    rm -rf "$out/export"
    xcodebuild -exportArchive -archivePath "$archive" -exportPath "$out/export" \
        -exportOptionsPlist "$options" -allowProvisioningUpdates > "$out/export.log" 2>&1
    status=$?
    exported=$(find "$out/export" -maxdepth 1 -name '*.ipa' | head -1)
    if [ "$status" -ne 0 ] || [ -z "$exported" ]; then
        grep -E "error:|No profiles|doesn't include|Provisioning profile" "$out/export.log" | sort -u | head -20
        summary="${summary}｜导出：不过（日志 $out/export.log）"
        finish 1
    fi
    mv "$exported" "$ipa"
    detail="签名导出（${method}，团队 ${team}）"
else
    # 不签名的 .app 装成 .ipa：Payload/ 下面放 .app，整包 zip。这是所有重签名工具认的形状。
    work="$out/Payload-work"
    rm -rf "$work" && mkdir -p "$work/Payload" || exit 2
    cp -R "$app" "$work/Payload/" || exit 2
    (cd "$work" && zip -qry "$ipa" Payload) || exit 2
    rm -rf "$work"
    if [ "$with_identity" = no ]; then
        # 发出去之前查一遍：配件私钥、embedded.mobileprovision 都不该在里面。
        if ! Tools/xcode/check-release-package.sh "$ipa"; then
            summary="${summary}｜不签名：包查出了不该发的东西（见上面几行）"
            finish 1
        fi
        detail="不签名（装的时候要重签名）"
    else
        detail="不签名，带配件身份（只能自己用，不要发给别人）"
    fi
fi

seconds=$(($(date +%s) - started))
summary="${summary}｜${detail}：过（${built}｜${shown:-无名字}，版本 ${stamp:-（空）}，${seconds} 秒｜${ipa}）"
finish 0
