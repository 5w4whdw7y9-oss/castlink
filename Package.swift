// swift-tools-version: 6.0
import PackageDescription

// CastLink — 无线投屏内核（少数源文件改写自开源项目，见 THIRD_PARTY_NOTICES.md）。
// 分层约束：纯内核与协议/插件层只依赖 CastLinkPorts，
// 真实(AppleAdapters) 与仿真(Simulation) 两套 Adapter 可互换。
// 纯 target 与 Simulation 跨平台（macOS + Linux CI 均可 `swift test`）。
let package = Package(
    name: "CastLink",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "CastLinkCore", targets: ["CastLinkCore"]),
        .library(name: "CastLinkPorts", targets: ["CastLinkPorts"]),
        .library(name: "Simulation", targets: ["Simulation"]),
        .library(name: "EasyConnProtocol", targets: ["EasyConnProtocol"]),
        .library(name: "EasyConnSink", targets: ["EasyConnSink"]),
        .library(name: "VideoFraming", targets: ["VideoFraming"]),
        .library(name: "BrowserReceiver", targets: ["BrowserReceiver"]),
        .library(name: "CastLinkAppCore", targets: ["CastLinkAppCore"]),
        .library(name: "CastLinkPresentation", targets: ["CastLinkPresentation"]),
        .library(name: "CastLinkAppUI", targets: ["CastLinkAppUI"]),
        .library(name: "CastLinkAppDemo", targets: ["CastLinkAppDemo"]),
        .library(name: "TLV8", targets: ["TLV8"]),
        .library(name: "IAP2", targets: ["IAP2"]),
        .library(name: "RTSPMessage", targets: ["RTSPMessage"]),
        .library(name: "BinaryPlist", targets: ["BinaryPlist"]),
        .library(name: "CarPlayPairing", targets: ["CarPlayPairing"]),
        .library(name: "CarPlayControl", targets: ["CarPlayControl"]),
        .library(name: "CarPlayCrypto", targets: ["CarPlayCrypto"]),
        .library(name: "OPACK", targets: ["OPACK"]),
        .library(name: "BigInteger", targets: ["BigInteger"]),
        .library(name: "ArchiveReading", targets: ["ArchiveReading"]),
        // App 的组合根要链接的插件与真实适配器。做成产品还有一个用处：xcodebuild 只给产品生成 scheme，
        // CI 靠这些 scheme 把它们单独编到 iOS（见 .github/workflows/ci.yml 的 build-ios）。
        .library(name: "AppleNetworking", targets: ["AppleNetworking"]),
        .library(name: "AppleMedia", targets: ["AppleMedia"]),
        .library(name: "SystemRuntime", targets: ["SystemRuntime"]),
        // iPhone 上的 UDP（CarLife 发现）直接使用此处的 BSD 套接字实现（提供 DatagramFabric 端口，按报文收发并附来源地址）。
        .library(name: "PosixNetworking", targets: ["PosixNetworking"]),
        .library(name: "CarLifeSink", targets: ["CarLifeSink"]),
        .library(name: "CarPlayLoopback", targets: ["CarPlayLoopback"]),
        // [裁:CarPlay同机 开始] 实验性的「本机 CarPlay」这条路（可整块裁掉）。
        // 带这个记号的行和段落可以整块删掉，其余照常编译、测试全过：Tools/ci/check-removable.py CarPlay同机 <核>
        .library(name: "CarPlaySameDevice", targets: ["CarPlaySameDevice"]),
        // 苹果平台实现做成产品，是为了 Xcode 工程能把它链给 App 目标（实验构建 CASTLINK_EXPERIMENTAL_CARPLAY 要）。
        .library(name: "CarPlaySameDeviceApple", targets: ["CarPlaySameDeviceApple"]),
        // [裁:CarPlay同机 结束]
        .executable(name: "castlink-preview", targets: ["CastLinkPreview"]),
        // [裁:数据线 开始] 实验性的「数据线」这条路（可整块裁掉）。
        // 带这个记号的行和段落可以整块删掉，其余照常编译、测试全过：Tools/ci/check-removable.py 数据线 <核>
        .executable(name: "castlink-cable-host", targets: ["CableHost"]),
        // [裁:数据线 结束]
    ],
    dependencies: [
        // 配对、会话加密与摘要计算（Curve25519/HKDF/ChaChaPoly/Ed25519/SHA）。
        // 供 CarPlayCrypto、CarLifeProtocol、WebSocketCodec 与 CastLinkPresentation 依赖，CastLinkCore 与 CastLinkPorts 不依赖它。
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0")
    ],
    targets: [
        // 抽象接口层（最底，无依赖）
        .target(name: "CastLinkPorts"),

        // 核心类型 + 媒体管道 + 会话编排（纯，无 I/O）
        .target(
            name: "CastLinkCore",
            dependencies: ["CastLinkPorts"]
        ),

        // 亿连协议纯内核（封包/解包、视频协商、Fubs264 容器、触控）+ 基于 Transport 的通道读取器
        // swift-crypto：车机在会话里报的编号要先算一遍摘要才好和它宣告的那个对（`EasyConnClientInfo.identityCheck`）。
        // 包里别处本来就在用，不是新的依赖。
        .target(
            name: "EasyConnProtocol",
            dependencies: [
                "CastLinkCore", "CastLinkPorts", "VideoFraming",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/Protocols/EasyConnProtocol"
        ),

        // 亿连 Sink 插件
        .target(
            name: "EasyConnSink",
            dependencies: ["CastLinkCore", "CastLinkPorts", "EasyConnProtocol"],
            path: "Sources/Sinks/EasyConnSink"
        ),

        // Apple 平台真实网络适配器（Network.framework；Linux 上仅语法检查）
        .target(
            name: "AppleNetworking",
            dependencies: ["CastLinkPorts"],
            path: "Sources/Adapters/AppleNetworking"
        ),

        // Apple 平台真实媒体适配器（VideoToolbox 编码器；Linux 上是空模块）
        .target(
            name: "AppleMedia",
            dependencies: ["CastLinkPorts", "VideoFraming"],
            path: "Sources/Adapters/AppleMedia"
        ),

        // BSD socket 真实网络适配器（Linux / macOS 开发机与部署）：TransportFabric over TCP
        .target(
            name: "PosixNetworking",
            dependencies: ["CastLinkPorts"],
            path: "Sources/Adapters/PosixNetworking"
        ),

        // 真实运行时适配器（跨平台）：系统单调时钟 + 系统随机源
        .target(
            name: "SystemRuntime",
            dependencies: ["CastLinkPorts"],
            path: "Sources/Adapters/SystemRuntime"
        ),

        // 百度 CarLife Sink 插件
        .target(
            name: "CarLifeSink",
            dependencies: ["CastLinkCore", "CastLinkPorts", "CarLifeProtocol", "VideoFraming"],
            path: "Sources/Sinks/CarLifeSink"
        ),

        // 视频分帧纯内核（H.264/HEVC Annex-B ↔ avcC）
        .target(
            name: "VideoFraming",
            dependencies: ["CastLinkCore"],
            path: "Sources/Protocols/VideoFraming"
        ),

        // CarPlay/AirPlay 投屏数据流解帧+解密纯内核（128 字节头记录 + ChaChaPoly）
        .target(
            name: "CarPlayScreenStream",
            dependencies: ["CastLinkCore", "CarPlayCrypto", "VideoFraming"],
            path: "Sources/Protocols/CarPlayScreenStream"
        ),

        // CarPlay 接收端控制面状态机（RTSP 分发 + 配对端点 + 加密通道切换）
        .target(
            name: "CarPlayReceiverControl",
            dependencies: [
                "CastLinkCore", "RTSPMessage", "BinaryPlist", "TLV8",
                "CarPlayPairing", "CarPlayCrypto",
            ],
            path: "Sources/Protocols/CarPlayReceiverControl"
        ),

        // 百度 CarLife 协议纯内核（分帧/proto2 子集/认证），参考 CarWithin/OpenXPlay
        .target(
            name: "CarLifeProtocol",
            dependencies: [
                "CastLinkCore", "CastLinkPorts", "BigInteger",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/Protocols/CarLifeProtocol"
        ),

        // CarPlay 回环内容源：本机 AirPlay 接收端（控制面 + 投屏数据流 → MediaFrame）
        .target(
            name: "CarPlayLoopback",
            dependencies: [
                "CastLinkCore", "CastLinkPorts", "BinaryPlist", "RTSPMessage",
                "CarPlayPairing", "CarPlayCrypto", "CarPlayReceiverControl",
                "CarPlayScreenStream", "VideoFraming",
            ],
            path: "Sources/MediaSources/CarPlayLoopback"
        ),

        // [裁:CarPlay同机 开始]
        // 实验性本机 CarPlay 内容源（可整块裁掉）。
        // 纯 Swift 平台无关层：不引入 UIKit/AVFoundation/Security 或任何私有框架，
        // 配件身份存储与真机触发点均由端口顶住，默认未挂载、不抢默认源。
        .target(
            name: "CarPlaySameDevice",
            dependencies: [
                "CastLinkCore", "CastLinkPorts", "CarPlayLoopback", "CarPlayCrypto",
                "CarPlayReceiverControl", "CarPlayScreenStream", "BinaryPlist",
            ],
            path: "Sources/Experimental/CarPlaySameDevice"
        ),
        // CoreAccessories 的 ObjC 桥：本机 iAP2 原始字节通道。CoreAccessories 没有公开头，全用运行期查找；
        // 整份 .m 在 `#if __APPLE__` 里，Linux 上编成空（不链接 libobjc）。
        .target(
            name: "CoreAccessoriesBridge",
            path: "Sources/Experimental/CoreAccessoriesBridge"
        ),
        // 上面是纯跨平台层；这一个是苹果平台的实现（CarPlayAuthSigner 用 Security，IAP2ByteTransport 用上面的
        // ObjC 桥，声音解码用 AVFAudio）。用到系统框架的都在 `#if canImport(…)` 里，Linux 上不编；
        // 不靠系统框架的一小件（AAC 解码器配置）Linux 上照样编、照样测。
        .target(
            name: "CarPlaySameDeviceApple",
            dependencies: [
                "CarPlaySameDevice", "CarPlayScreenStream", "CastLinkPorts", "CoreAccessoriesBridge",
                // 导入配件证书时打开用户选的压缩包。
                "ArchiveReading",
            ],
            path: "Sources/Experimental/CarPlaySameDeviceApple"
        ),
        // [裁:CarPlay同机 结束]

        // App 的核心逻辑（不依赖界面框架）：设备列表、投屏的发起与进度、失败归因、设置、记住上次的接收端。
        // SwiftUI 那层只订阅它推出来的状态快照
        .target(
            name: "CastLinkAppCore",
            dependencies: [
                "CastLinkCore", "CastLinkPorts", "VideoFraming",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/AppCore"
        ),

        // 展示层：将状态快照映射为文案、界面状态、排查结论与诊断记录。纯 Swift，Linux 上可测；
        // 不 import SwiftUI，屏幕广播扩展也能链接（结束广播时给用户的那句话、扩展这一侧的诊断记录）
        // swift-crypto：设备编号进诊断前换成摘要要用 SHA‑256（`IdentityDigest`）。包里别处本来就在用，不是新的依赖。
        .target(
            name: "CastLinkPresentation",
            dependencies: [
                "CastLinkAppCore", "CastLinkCore", "CastLinkPorts",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/Presentation"
        ),

        // App 的界面层：SwiftUI 视图与 ViewModel（canImport(SwiftUI) 门控），读 CastLinkPresentation。不碰任何适配器
        .target(
            name: "CastLinkAppUI",
            dependencies: [
                "CastLinkPresentation", "CastLinkAppCore", "CastLinkCore", "CastLinkPorts", "AppleMedia",
            ],
            path: "Sources/AppUI"
        ),

        // 仿真出来的「一部手机 + 一台车」，跑真的 CastController：SwiftUI 预览、App 的演示模式（只进 DEBUG 构建）与测试用
        .target(
            name: "CastLinkAppDemo",
            dependencies: [
                "CastLinkAppCore", "CastLinkCore", "CastLinkPorts", "Simulation", "EasyConnSink",
                "CarLifeSink", "BrowserReceiver",
            ],
            path: "Sources/AppDemo"
        ),

        // 端口契约：服务发现、视频编码、键值存储、传输（真实 TCP）四个端口的条款检查。不依赖测试框架，
        // 仿真与真实适配器共用同一套
        .target(
            name: "PortContracts",
            dependencies: ["CastLinkPorts", "VideoFraming"]
        ),

        // WebSocket（RFC 6455）帧编解码 + 握手 + HTTP 请求头解析纯内核（浏览器接收端的真实服务端用）
        .target(
            name: "WebSocketCodec",
            dependencies: [.product(name: "Crypto", package: "swift-crypto")],
            path: "Sources/Protocols/WebSocketCodec"
        ),

        // 自建浏览器接收端：线级编解码、fMP4 复用、会话编排、HTTP+WebSocket 监听（架在 Transport 端口上）
        .target(
            name: "BrowserReceiver",
            dependencies: ["CastLinkCore", "CastLinkPorts", "VideoFraming", "WebSocketCodec"],
            path: "Sources/Sinks/BrowserReceiver"
        ),

        // TLV8 编码纯内核（Apple 配件/AirPlay pair-setup/pair-verify 用）
        .target(
            name: "TLV8",
            dependencies: ["CastLinkCore"],
            path: "Sources/Protocols/TLV8"
        ),

        // iAP2 链路分帧纯内核（CarPlay 控制通道载体）
        .target(
            name: "IAP2",
            dependencies: ["CastLinkCore"],
            path: "Sources/Protocols/IAP2"
        ),

        // RTSP/1.0 报文编解码纯内核（CarPlay/AirPlay 媒体控制）
        .target(
            name: "RTSPMessage",
            dependencies: ["CastLinkCore"],
            path: "Sources/Protocols/RTSPMessage"
        ),

        // 二进制 plist（bplist00）解析纯内核（CarPlay RTSP /command 载荷）
        .target(
            name: "BinaryPlist",
            dependencies: ["CastLinkCore"],
            path: "Sources/Protocols/BinaryPlist"
        ),

        // CarPlay pair-setup 状态机（M1–M6 时序，over 一个 crypto 端口）
        .target(
            name: "CarPlayPairing",
            dependencies: ["CastLinkCore", "TLV8"],
            path: "Sources/Protocols/CarPlayPairing"
        ),

        // CarPlay 控制命令层（RTSP POST /command + bplist 载荷，组合已验证内核）
        .target(
            name: "CarPlayControl",
            dependencies: ["CastLinkCore", "RTSPMessage", "BinaryPlist"],
            path: "Sources/Protocols/CarPlayControl"
        ),

        // CarPlay 配对加密实现（swift-crypto），满足 CarPlayPairing 的 crypto 端口
        .target(
            name: "CarPlayCrypto",
            dependencies: [
                "CastLinkCore", "CarPlayPairing", "TLV8", "BigInteger",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/Protocols/CarPlayCrypto"
        ),

        // OPACK 序列化纯内核（Apple 二进制序列化，CarPlay/AirPlay 控制消息）
        .target(
            name: "OPACK",
            dependencies: ["CastLinkCore"],
            path: "Sources/Protocols/OPACK"
        ),

        // 无符号大整数（SRP-6a 的 3072-bit 模幂用），纯 Swift；Debug 也开 -O 避免苹果平台配对性能退化
        .target(
            name: "BigInteger",
            dependencies: [],
            path: "Sources/Protocols/BigInteger",
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]
        ),

        // 只读地打开 zip / tar / tar.gz（导入配件证书用）：纯 Swift、只在内存里，解压是自己写的
        // 只解不压的一份。Debug 也开 -O：乱输入测试要把它跑几万遍，不开的话那一组用例要两分钟。
        .target(
            name: "ArchiveReading",
            dependencies: [],
            path: "Sources/Protocols/ArchiveReading",
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]
        ),

        // 仿真 Adapter（跨平台）：虚拟时钟 / 内存传输 / 合成编解码 / 虚拟车机
        .target(
            name: "Simulation",
            dependencies: [
                "CastLinkPorts", "CastLinkCore", "EasyConnProtocol", "CarLifeProtocol",
                "BinaryPlist", "RTSPMessage", "TLV8", "BrowserReceiver", "WebSocketCodec",
                "CarPlayPairing", "CarPlayCrypto", "CarPlayReceiverControl",
                // CarPlayRelaySource：虚拟手机把别的源的画面按 CarPlay 码流的样子送进产品的接收端
                "CarPlayLoopback",
            ]
        ),

        // 开发/联调工具：在本机起浏览器接收端，用浏览器直接看画面（macOS / Linux）
        .executableTarget(
            name: "CastLinkPreview",
            dependencies: [
                "CastLinkCore", "CastLinkPorts", "BrowserReceiver", "VideoFraming",
                "PosixNetworking", "SystemRuntime",
                "EasyConnSink", "Simulation",
                // `bench-carplay`（车载界面这条路上画面每帧的开销）
                "CarPlayLoopback", "CarPlayScreenStream", "CarPlayCrypto",
            ],
            path: "Sources/Tools/CastLinkPreview"
        ),

        // [裁:数据线 开始]
        // 开发机一侧经数据线连 iPhone 上的端口（列设备、探端口、端口转发）。只用 Foundation，不依赖包里别的目标。
        .executableTarget(name: "CableHost", path: "Sources/Tools/CableHost"),
        .testTarget(name: "CableHostTests", dependencies: ["CableHost"]),
        // [裁:数据线 结束]

        // 测试：纯内核单测 + 内存仿真端到端（Linux CI 可跑）
        .testTarget(
            name: "CastLinkCoreTests",
            dependencies: [
                "CastLinkCore", "Simulation", "EasyConnSink", "EasyConnProtocol", "VideoFraming",
                "CarPlayLoopback", "CarPlayCrypto", "CarLifeSink", "CarLifeProtocol",
                "BrowserReceiver", "WebSocketCodec", "BinaryPlist",
            ]
        ),

        // 亿连协议单测：封包往返、协商、触控解析
        .testTarget(
            name: "EasyConnProtocolTests",
            dependencies: ["EasyConnProtocol", "CastLinkCore"]
        ),

        // 视频分帧单测：往返、avcC 配置、模糊；SPS 解析/访问单元切分用 x264 真实码流夹具
        .testTarget(
            name: "VideoFramingTests",
            dependencies: ["VideoFraming", "CastLinkCore"],
            resources: [.copy("Resources/fx_nob.h264"), .copy("Resources/fx_b.h264")]
        ),

        // 浏览器接收端线级单测：媒体/控制往返、校验、模糊
        .testTarget(
            name: "BrowserReceiverTests",
            dependencies: ["BrowserReceiver", "CastLinkCore", "VideoFraming"]
        ),

        // WebSocket/HTTP 内核单测：RFC 6455 §5.7 帧向量、§1.3 握手向量、分片、违例、模糊
        .testTarget(
            name: "WebSocketCodecTests",
            dependencies: ["WebSocketCodec"]
        ),

        // 真实 socket 适配器集成测试：回环 TCP 上的收发/关闭，以及浏览器接收端整链（真 TCP + 真 HTTP/WS）
        .testTarget(
            name: "PosixNetworkingTests",
            dependencies: [
                "PosixNetworking", "SystemRuntime", "CastLinkPorts", "CastLinkCore", "BrowserReceiver",
                "Simulation", "WebSocketCodec", "PortContracts",
            ]
        ),

        // Apple 平台适配器测试：四张端口契约（传输、服务发现、视频编码，加路由约束与连通性）对着
        // Network.framework / dnssd / VideoToolbox 的真实适配器跑。源文件都用 canImport 门控，Linux 上是空的
        .testTarget(
            name: "AppleAdapterTests",
            dependencies: [
                "AppleNetworking", "AppleMedia", "SystemRuntime", "PortContracts", "CastLinkPorts",
            ]
        ),

        // 系统运行时适配器测试：UserDefaults 键值存储对着真的 UserDefaults 过键值存储契约
        .testTarget(
            name: "SystemRuntimeTests",
            dependencies: ["SystemRuntime", "PortContracts", "CastLinkPorts"]
        ),

        // TLV8 单测：往返、分片、多项、模糊
        .testTarget(
            name: "TLV8Tests",
            dependencies: ["TLV8", "CastLinkCore"]
        ),

        // iAP2 单测：往返、校验和、同步/截断、模糊
        .testTarget(
            name: "IAP2Tests",
            dependencies: ["IAP2", "CastLinkCore"]
        ),

        // RTSP 单测：请求/响应往返、头、Content-Length、分帧、模糊
        .testTarget(
            name: "RTSPMessageTests",
            dependencies: ["RTSPMessage", "CastLinkCore"]
        ),

        // 二进制 plist 单测：对照 Python plistlib 黄金向量、恶意输入、模糊
        .testTarget(
            name: "BinaryPlistTests",
            dependencies: ["BinaryPlist", "CastLinkCore"]
        ),

        // CarPlay 配对状态机单测：M1–M6 时序、乱序拒绝、错误 TLV、crypto 失败
        .testTarget(
            name: "CarPlayPairingTests",
            dependencies: ["CarPlayPairing", "TLV8", "CastLinkCore"]
        ),

        // CarPlay 控制命令层单测：RTSP+bplist 组合解析、方法/内容类型判定
        .testTarget(
            name: "CarPlayControlTests",
            dependencies: ["CarPlayControl", "RTSPMessage", "BinaryPlist", "CastLinkCore"]
        ),

        // CarPlay 画面与音频流解包单测：加密记录分帧、解密、参考向量与模糊测试
        .testTarget(
            name: "CarPlayScreenStreamTests",
            dependencies: ["CarPlayScreenStream", "CarPlayCrypto", "VideoFraming", "CastLinkCore"]
        ),
        .testTarget(
            name: "CarLifeProtocolTests",
            dependencies: ["CarLifeProtocol", "CastLinkCore", "CastLinkPorts"]
        ),
        .testTarget(
            name: "CarPlayReceiverControlTests",
            dependencies: [
                "CarPlayReceiverControl", "CarPlayCrypto", "CarPlayPairing", "RTSPMessage",
                "BinaryPlist", "TLV8", "CastLinkCore",
            ]
        ),
        // CarPlay 配对加密单测：RFC 向量（HKDF/Curve25519/ChaChaPoly）+ 自洽握手
        .testTarget(
            name: "CarPlayCryptoTests",
            dependencies: ["CarPlayCrypto", "CarPlayPairing", "TLV8", "CastLinkCore", "BigInteger"]
        ),

        // OPACK 单测：对照 pyatv 黄金向量（含 dedup 回引）、往返、模糊
        .testTarget(
            name: "OPACKTests",
            dependencies: ["OPACK", "CastLinkCore"]
        ),

        // 大整数单测：对照 Python 的 +/-/*/divmod/modexp 随机向量
        .testTarget(
            name: "BigIntegerTests",
            dependencies: ["BigInteger"],
            resources: [.copy("Resources/vectors.txt")]
        ),

        // 解包单测：对照 zlib 压出来的码流和真工具打出来的包（Tools/reference-vectors/archive_fixtures.py），加乱输入
        .testTarget(
            name: "ArchiveReadingTests",
            dependencies: ["ArchiveReading"],
            resources: [.copy("Resources/archives.txt"), .copy("Resources/deflate.txt")]
        ),

        // 端口契约测试：仿真适配器（内存服务目录、合成编码器）过服务发现 / 视频编码两套契约
        .testTarget(
            name: "PortContractTests",
            dependencies: [
                "PortContracts", "Simulation", "CastLinkPorts", "CastLinkCore", "VideoFraming",
                "EasyConnProtocol", "PosixNetworking",
            ]
        ),

        // App 核心逻辑：各个纯状态机，以及控制器在仿真里的整套流程（发现 → 投屏 → 重连 → 自动连上次的车）
        .testTarget(
            name: "CastLinkAppCoreTests",
            dependencies: [
                "CastLinkAppCore", "CastLinkCore", "CastLinkPorts", "Simulation",
                "EasyConnSink", "EasyConnProtocol",
            ]
        ),

        // 展示层：文案齐全、快照到界面的映射、排查、诊断记录，以及用真控制器在仿真里跑出来的快照
        .testTarget(
            name: "CastLinkPresentationTests",
            dependencies: [
                "CastLinkPresentation", "CastLinkAppDemo", "CastLinkAppCore", "CastLinkCore", "CastLinkPorts",
                "Simulation",
                "EasyConnSink", "CarLifeSink",
            ],
            resources: [.copy("Resources/diagnostics-sample.json")]
        ),

        // 界面层（视图模型）的用例：拿仿真里的真控制器建一个真的 CastViewModel。它只在有 SwiftUI 的平台上编得到，
        // 源文件用 canImport 门控，Linux 上是空的——在 Mac 上跑（Tools/ci/mac-candidate.sh 点名）
        .testTarget(
            name: "CastLinkAppUITests",
            dependencies: [
                "CastLinkAppUI", "CastLinkPresentation", "CastLinkAppDemo", "CastLinkAppCore", "CastLinkCore",
                "CastLinkPorts", "Simulation",
            ]
        ),

        // 故障注入与生命周期：可注入故障的传输装饰器本身，以及各条投屏路径在慢、卡、断、重连、
        // 反复开停之下的表现与资源清点（全在仿真里跑）
        .testTarget(
            name: "FaultInjectionTests",
            dependencies: [
                "Simulation", "CastLinkCore", "CastLinkPorts", "CastLinkAppCore", "SystemRuntime",
                "EasyConnSink", "EasyConnProtocol", "CarLifeSink", "CarLifeProtocol",
                "BrowserReceiver", "WebSocketCodec", "CarPlayLoopback", "CarPlayCrypto", "BinaryPlist",
                "VideoFraming", "CastLinkAppDemo", "CarPlayPairing", "CarPlayReceiverControl", "RTSPMessage",
                "TLV8",
            ]
        ),

        // [裁:CarPlay同机 开始]
        // 实验性本机 CarPlay 内容源的仿真契约与故障注入测试（不依赖 Mac / 真机 / 证书内容）
        .testTarget(
            name: "CarPlaySameDeviceTests",
            dependencies: [
                "CarPlaySameDevice", "CarPlayLoopback", "CarPlayCrypto", "CarPlayScreenStream",
                "CarPlayReceiverControl", "CarPlayPairing", "RTSPMessage", "TLV8",
                "CastLinkCore", "CastLinkPorts", "CastLinkAppCore", "CastLinkPresentation",
                "EasyConnSink", "Simulation", "BinaryPlist", "PosixNetworking", "SystemRuntime",
            ]
        ),
        // 苹果平台实现的测试（只在苹果平台跑）：签名器拿现造的密钥验；另有两条对着本机的真配件身份跑，
        // 机器上没放证书就跳过；
        // 声音解码用系统编码器现造的包来验（只在苹果平台），AAC 解码器配置那一小件 Linux 上也跑。
        .testTarget(
            name: "CarPlaySameDeviceAppleTests",
            dependencies: [
                "CarPlaySameDeviceApple", "CarPlaySameDevice", "CarPlayScreenStream", "CastLinkCore",
                "CastLinkPorts", "CoreAccessoriesBridge",
            ]
        ),
        // [裁:CarPlay同机 结束]
    ]
)
