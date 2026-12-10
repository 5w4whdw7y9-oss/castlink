#!/bin/bash
# 在一台只有 Command Line Tools 的 Mac 上对界面层做类型检查：展示层 CastLinkPresentation、
# CastLinkAppUI（SwiftUI 视图与 ViewModel，跨模块用展示层，漏了 public 在这里报），
# 以及 App/CastLinkApp 的组合根（非 DEBUG 那一路：真实适配器 + 插件 + 界面）。
# Xcode 和 iOS SDK 到位之前用它：这些 SwiftUI / Apple 框架代码在 Linux 上不参与编译。
#
# 用法：Tools/appui-typecheck/run.sh [user@host]
#   Mac 的 ssh 地址不写在仓库里：不给参数就读环境变量 CASTLINK_MAC_HOST，再没有读仓库本地的 git 配置
#   castlink.macHost（`git config castlink.macHost <用户@主机>` 记一次）。都没有就报错退出。
#
# 做法：把要用到的源码拷到 Mac 的临时目录，按依赖顺序用 swiftc 编成模块（macOS 13 SDK），再对展示层、AppUI 与 App 做
# 类型检查（-strict-concurrency=complete）。CLT 的 Swift 是 5.7：AppCore 里唯一的 Swift 6 写法 `next(isolation:)`
# 只在那份临时拷贝里改掉，`[weak self]` 进 `Task` 的写法先拷进常量，Swift 5.9 才有的 `AsyncStream.makeStream`
# 配一个同名的旧写法；swift-crypto 用一个
# `@_exported import CryptoKit` 的同名模块顶替（我们只用到 Insecure.SHA1 与 Insecure.MD5，CryptoKit 里都有）。
# 仓库里的源码不动，跑完删掉临时目录。
# 查不到的：`#if os(iOS)` 里的 iOS 专属修饰符、Swift 6 语言模式下才有的报错、DEBUG 才编的预览与演示模式。
set -euo pipefail

host="${1:-${CASTLINK_MAC_HOST:-$(git -C "$(dirname "$0")" config --get castlink.macHost 2> /dev/null || true)}}"
if [ -z "$host" ]; then
    echo "appui-typecheck：不知道 Mac 的 ssh 地址。给参数 <用户@主机>，或者设环境变量 CASTLINK_MAC_HOST，或者记一次：git config castlink.macHost <用户@主机>" >&2
    exit 2
fi
repo="$(cd "$(dirname "$0")/../.." && pwd)"
remote="/tmp/castlink-appui-typecheck"

tar -C "$repo" -cf - \
    Sources/CastLinkPorts Sources/CastLinkCore Sources/AppCore Sources/Presentation Sources/AppUI \
    Sources/Protocols/VideoFraming Sources/Protocols/EasyConnProtocol Sources/Sinks/EasyConnSink \
    Sources/Adapters/SystemRuntime Sources/Adapters/PosixNetworking Sources/Adapters/AppleNetworking \
    Sources/Adapters/AppleMedia Sources/Protocols/WebSocketCodec Sources/Sinks/BrowserReceiver \
    Sources/Protocols/BigInteger Sources/Protocols/CarLifeProtocol Sources/Sinks/CarLifeSink \
    App/CastLinkApp |
    ssh -o BatchMode=yes "$host" "rm -rf $remote && mkdir -p $remote/out && tar -C $remote -xf -"

# shellcheck disable=SC2087  # 远端脚本里的变量要在远端展开
ssh -o BatchMode=yes "$host" bash -s <<EOF
set -u
cd $remote
sed -i '' 's/local.next(isolation: self)/local.next()/' Sources/AppCore/SessionDecorators.swift
# Swift 5.7 不让并发闭包引用 [weak self] 捕获的那个变量（5.8 起可以）：先拷进一个常量再交给 Task，意思不变。
perl -pi -e 's/Task \{ await self\?\.(\w+)\(([^()]*)\) \}/let target = self; Task { await target?.\1(\2) }/' \
    Sources/AppCore/*.swift
# AsyncStream.makeStream 是 Swift 5.9 才有的：给用到它的模块配一个同名的旧写法，只在这份临时拷贝里一起编。
mkdir -p Shim/Compat && cat > Shim/Compat/MakeStream.swift <<'SWIFT'
#if compiler(<5.9)
extension AsyncStream {
    static func makeStream(
        of elementType: Element.Type = Element.self,
        bufferingPolicy limit: Continuation.BufferingPolicy = .unbounded
    ) -> (stream: AsyncStream<Element>, continuation: AsyncStream<Element>.Continuation) {
        var continuation: AsyncStream<Element>.Continuation!
        let stream = AsyncStream<Element>(bufferingPolicy: limit) { continuation = \$0 }
        return (stream, continuation)
    }
}
#endif
SWIFT
mkdir -p Shim/Crypto && echo '@_exported import CryptoKit' > Shim/Crypto/Crypto.swift
sdk=\$(xcrun --show-sdk-path)
flags=(-target "\$(uname -m)-apple-macos13.0" -sdk "\$sdk" -I out)
echo "Swift：\$(swiftc --version 2>&1 | head -1)；SDK：macOS \$(xcrun --show-sdk-version)"

failed=""
module() {
    local name=\$1
    shift
    local files=()
    for dir in "\$@"; do files+=("\${dir}"/*.swift); done
    if ! swiftc "\${flags[@]}" -parse-as-library -wmo -emit-module -emit-module-path "out/\${name}.swiftmodule" \
        -module-name "\${name}" "\${files[@]}" >"out/\${name}.log" 2>&1; then
        echo "模块 \${name} 编不过："
        grep -E "error" "out/\${name}.log" | head -20
        failed="\${failed} \${name}"
    fi
}
typecheck() {
    local name=\$1
    shift
    local start
    start=\$(date +%s)
    swiftc "\${flags[@]}" -parse-as-library -typecheck -module-name "\${name}" \
        -Xfrontend -strict-concurrency=complete "\$@" >"out/\${name}.check.log" 2>&1
    local status=\$?
    grep -E "error|warning" "out/\${name}.check.log" | head -60
    echo "\${name} 类型检查：退出码 \${status}，\$(grep -c "error:" "out/\${name}.check.log") 个错误、\$(grep -c "warning:" "out/\${name}.check.log") 个告警，用时 \$(( \$(date +%s) - start )) 秒"
    [ "\${status}" -eq 0 ] || failed="\${failed} \${name}"
}

module CastLinkPorts Sources/CastLinkPorts
module CastLinkCore Sources/CastLinkCore
module CastLinkAppCore Sources/AppCore Shim/Compat
typecheck CastLinkPresentation Sources/Presentation/*.swift
module CastLinkPresentation Sources/Presentation
typecheck CastLinkAppUI Sources/AppUI/*.swift Sources/AppUI/Views/*.swift
module CastLinkAppUI Sources/AppUI Sources/AppUI/Views
module VideoFraming Sources/Protocols/VideoFraming
module EasyConnProtocol Sources/Protocols/EasyConnProtocol
module EasyConnSink Sources/Sinks/EasyConnSink Shim/Compat
for entry in SystemRuntime:Sources/Adapters/SystemRuntime \
    PosixNetworking:Sources/Adapters/PosixNetworking AppleNetworking:Sources/Adapters/AppleNetworking \
    AppleMedia:Sources/Adapters/AppleMedia Crypto:Shim/Crypto WebSocketCodec:Sources/Protocols/WebSocketCodec \
    BrowserReceiver:Sources/Sinks/BrowserReceiver BigInteger:Sources/Protocols/BigInteger \
    CarLifeProtocol:Sources/Protocols/CarLifeProtocol; do
    module "\${entry%%:*}" "\${entry##*:}"
done
module CarLifeSink Sources/Sinks/CarLifeSink Shim/Compat
if [ -z "\${failed}" ]; then
    typecheck CastLinkApp App/CastLinkApp/*.swift
else
    echo "App 组合根没查：依赖没编过（\${failed}）"
fi
cd / && rm -rf $remote
if [ -n "\${failed}" ]; then
    echo "没过：\${failed}"
    exit 1
fi
echo "全部通过"
EOF
