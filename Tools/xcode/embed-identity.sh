#!/bin/bash
# [裁:CarPlay同机 开始]
# 打包时把配件身份的三个文件从仓库之外的目录放进安装包。App 工程里「Embed Accessory Identity」那个脚本阶段
# 调的就是它。
#
# 带不带，由构建设置 CASTLINK_EMBED_IDENTITY 明说，只有两档：
# - YES（不给就是它）：必须带。**没带齐、或者带的不是一套，打包直接失败。** 给自己手机打包用这一档；包里带着
#   用得了的证书时，App 的设置和「关于」里不出现「MFi 证书」那一项。
# - NO：不带。装上之后要在 App 的「设置 → MFi 证书」里导入自己的那一套才投得了车载界面。要发给别人的包、
#   还没有证书的人、只验证编不编得过的构建（Tools/xcode/build-ios.sh）用这一档。
# 没有「目录里有就带、没有就不带」这一档：证书目录出了岔子的时候，不该悄悄打出另一种包。写成别的值
# （小写的 no、0、false、空着）一律停下——想打不带的包而写错了字，不能照「带」的办。
#
# 三个文件：certificate.p7b、leaf.cer、private.x963。它们永远不进仓库——自己打包要带自己的。
# 从哪取：构建设置 CASTLINK_IDENTITY_DIR（默认 ~/.mfi-cert，写在 App/CastLink.xcconfig；要改就写在
#         App/Signing.local.xcconfig 里，或者 xcodebuild 命令行上给）。
# 放到哪：<App>.app/AccessoryIdentity/，App 启动时从那里读。
#
# 放之前核对：
# - 目录不在这个仓库的工作树里（按真实路径算，符号链接绕不过去）：证书放进仓库迟早会被提交上去；
# - 三个文件都在、读得出来、是文件本身而不是符号链接，每个不空、不超过 64 KB（App 读的时候也是这个上限）；
# - private.x963 是 97 个字节、以 0x04 开头（P-256 私钥的这种写法就是这么长）；
# - 证书里的公钥和私钥文件里带的公钥是同一个（要用 openssl；Mac 自带。没有 openssl 就停下，不放没核过的）。
# 哪一项不过就报 error 停下，只说是哪个文件、什么问题。
#
# 模拟器构建（PLATFORM_NAME=iphonesimulator）不管哪一档都不放、也不算错：车载界面这条路在模拟器里本来就
# 走不了，放进去只是多一份私钥。只做界面的人不带证书也能在模拟器里跑。
# 每次都先清掉安装包里上一次放的：目录换了、文件撤了、这一次改成不带了，旧的都不会留在包里。
#
# 带着这三个文件的安装包里有私钥：只能留在自己的电脑和手机上，不能发给别人，不能当发布包。
# 这个脚本只打印文件名、字节数和问题的种类，不打印任何内容。
#
# 手动试：
#   TARGET_BUILD_DIR=/tmp/out UNLOCALIZED_RESOURCES_FOLDER_PATH=Demo.app \
#       CASTLINK_IDENTITY_DIR=~/.mfi-cert Tools/xcode/embed-identity.sh
# 退出码：放好了（或明说了不带）是 0；没带齐 / 不对 / CASTLINK_EMBED_IDENTITY 写的不是 YES 或 NO 是 1；
# 没给安装包位置是 2。

set -u

names="certificate.p7b leaf.cer private.x963"
limit=65536

fail() {
    echo "error: 配件身份：$1"
    exit 1
}

if [ -z "${TARGET_BUILD_DIR:-}" ] || [ -z "${UNLOCALIZED_RESOURCES_FOLDER_PATH:-}" ]; then
    echo "error: 配件身份：不知道安装包在哪（TARGET_BUILD_DIR、UNLOCALIZED_RESOURCES_FOLDER_PATH 要由 Xcode 给）"
    exit 2
fi
destination="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/AccessoryIdentity"
rm -rf "$destination"

# 没给是 YES；给了就只认这两个词（给了个空的也算写错，不当成没给）。先看这一项、再看是不是模拟器：
# 写错了字在哪种构建里都当场知道。
case "${CASTLINK_EMBED_IDENTITY-YES}" in
YES) ;;
NO)
    echo "配件身份：这个安装包不带配件证书（CASTLINK_EMBED_IDENTITY=NO）。装上之后要在 App 的「设置 → MFi 证书」里导入自己的那一套，才投得了车载界面。"
    exit 0
    ;;
*)
    given="${CASTLINK_EMBED_IDENTITY:0:20}"
    echo "error: 配件身份：CASTLINK_EMBED_IDENTITY 只认 YES（带，不给就是它）和 NO（不带），现在写的是「${given:-空的}」。带不带要明说，没有第三档。"
    exit 1
    ;;
esac
if [ "${PLATFORM_NAME:-}" = "iphonesimulator" ]; then
    echo "配件身份：模拟器构建不放。车载界面在模拟器里走不了，这样编出来的 App 只能看界面。"
    exit 0
fi

source_dir="${CASTLINK_IDENTITY_DIR-$HOME/.mfi-cert}"
how="把自己的 certificate.p7b、leaf.cer、private.x963 放进一个仓库之外的目录再打包（目录由构建设置 CASTLINK_IDENTITY_DIR 定，默认 ~/.mfi-cert）；要打不带证书、装上之后在设置里导入的包，给 CASTLINK_EMBED_IDENTITY=NO"
[ -n "$source_dir" ] || fail "没有指定放配件证书的目录。${how}。"

absent=""
for name in $names; do
    [ -f "$source_dir/$name" ] || absent="${absent} ${name}"
done
if [ -n "$absent" ]; then
    fail "${source_dir} 里缺：${absent# }。这一档（CASTLINK_EMBED_IDENTITY=YES）必须带齐。${how}。"
fi

# 目录按真实路径算不能在仓库的工作树里。比的时候两边都带上末尾的斜杠，免得「/repo-cert」被当成在「/repo」里。
repository=$(cd -P "$(dirname "$0")/../.." 2> /dev/null && pwd -P)
real_dir=$(cd -P "$source_dir" 2> /dev/null && pwd -P)
[ -n "$repository" ] && [ -n "$real_dir" ] || fail "认不出 ${source_dir} 的真实路径。"
case "${real_dir}/" in
"${repository}/"*) fail "${source_dir} 在仓库的工作树里。配件证书不能放进仓库：换一个仓库之外的目录。" ;;
esac
for name in $names; do
    # 文件本身是符号链接的话，它指到哪里上面那一道看不出来（可以指回仓库里）。要文件本身。
    [ ! -L "$source_dir/$name" ] || fail "${name} 是符号链接。请把文件本身放进 ${source_dir}。"
    [ -r "$source_dir/$name" ] || fail "${name} 读不出来（看一下它的权限）。"
done

size_of() {
    wc -c < "$1" | tr -d ' '
}
for name in $names; do
    bytes=$(size_of "$source_dir/$name")
    [ "$bytes" -gt 0 ] || fail "${name} 是空的。"
    [ "$bytes" -le "$limit" ] || fail "${name} 太大（${bytes} 字节，上限 ${limit}）。"
done

key="$source_dir/private.x963"
key_bytes=$(size_of "$key")
[ "$key_bytes" -eq 97 ] || fail "private.x963 应当是 97 个字节，现在是 ${key_bytes} 个：不是这种写法的 P-256 私钥。"
# 第一个字节是 0x04（后面跟着公钥的两个坐标，最后才是私钥）。只看这一个字节。
[ "$(head -c 1 "$key" | od -An -tx1 | tr -d ' \n')" = "04" ] || fail "private.x963 不是以 0x04 开头：不是这种写法的 P-256 私钥。"

# 证书和私钥是不是一套：私钥文件的前 65 个字节就是公钥，和证书里的公钥比。两边都是公开的东西；
# 私钥那 32 个字节不进 openssl、不过管道、不落临时文件。
command -v openssl > /dev/null 2>&1 ||
    fail "这台机器上没有 openssl，没法核对证书和私钥是不是一套。Mac 自带 /usr/bin/openssl；别的系统请装上再打包。"
certificate_public() {
    openssl x509 -inform DER -in "$source_dir/leaf.cer" -noout -pubkey 2> /dev/null |
        openssl pkey -pubin -outform DER 2> /dev/null | tail -c 65
}
[ "$(certificate_public | wc -c | tr -d ' ')" -eq 65 ] ||
    fail "leaf.cer 读不出 P-256 公钥：不是 DER 格式的证书，或者不是这种密钥。"
cmp -s <(head -c 65 "$key") <(certificate_public) ||
    fail "leaf.cer 和 private.x963 不是一套：证书里的公钥和私钥对不上。"

mkdir -p "$destination" || fail "建不了安装包里的 AccessoryIdentity 目录。"
for name in $names; do
    # 来源多半是只有自己能读的权限；装到手机上之后 App 是以另一个用户的身份读安装包的，得让它读得到。
    # 哪一步没成都不留半套：清掉已经放进去的再停。
    if ! cp "$source_dir/$name" "$destination/$name" || ! chmod 0644 "$destination/$name"; then
        rm -rf "$destination"
        fail "${name} 没放进安装包（复制或改权限失败）。"
    fi
    echo "配件身份：放入 ${name}（$(size_of "$destination/$name") 字节）"
done
echo "配件身份：这个安装包里有私钥，只能自己用，不要发给别人。"
# [裁:CarPlay同机 结束]
