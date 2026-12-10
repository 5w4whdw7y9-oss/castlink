# 工程与包布局

代码组织为一个多目标的 Swift Package，`App/` 下的 Xcode 工程引用该包并提供应用入口。协议模块、内容源、接收端与仿真
不依赖 Xcode 与设备，可通过 `swift test` 运行。少数源文件改写自其他开源项目，见根目录的 `THIRD_PARTY_NOTICES.md`。

## 目录结构

```
CastLink/
├── Package.swift
├── Package.resolved
├── LICENSE                      # AGPL-3.0
├── README.md
├── THIRD_PARTY_NOTICES.md
├── docs/                        # 架构、开发、测试与仿真文档
├── mockups/                     # 界面原型（index.html）及其自检脚本（check.mjs）
│
├── Sources/
│   ├── CastLinkPorts/           # 端口：时钟、传输、服务发现、编码、采集、键值存储等抽象接口
│   ├── CastLinkCore/            # 核心类型与会话编排：MediaFrame、InputEvent、格式协商、SessionCoordinator
│   │
│   ├── Protocols/               # 协议模块（无 I/O）
│   │   ├── EasyConnProtocol/    #   亿连：封包、协商、触控、音频
│   │   ├── CarLifeProtocol/     #   CarLife：七通道分帧、proto2 子集、认证与密钥交换、会话状态机
│   │   ├── VideoFraming/        #   Annex-B 与 avcC / hvcC 转换、SPS 解析、访问单元切分、参数集缓存
│   │   ├── WebSocketCodec/      #   RFC 6455 帧、消息与握手，HTTP/1.1 请求头解析
│   │   ├── TLV8/  IAP2/  RTSPMessage/  BinaryPlist/  OPACK/  BigInteger/
│   │   ├── CarPlayPairing/  CarPlayCrypto/  CarPlayControl/
│   │   ├── CarPlayReceiverControl/  CarPlayScreenStream/      # 车载界面使用的编码、配对、控制面与画面流
│   │   └── ArchiveReading/      #   zip / tar 只读解析（用于导入证书）
│   │
│   ├── MediaSources/
│   │   └── CarPlayLoopback/     # 本机接收端内容源：控制面、画面流、事件通道
│   ├── Experimental/            # 可整体裁剪的同机车载界面内容源（登记于 Tools/ci/removable.txt）
│   │   ├── CarPlaySameDevice/       # 平台无关部分
│   │   ├── CarPlaySameDeviceApple/  # 苹果平台部分
│   │   └── CoreAccessoriesBridge/   # 系统配件服务的桥接
│   │
│   ├── Sinks/
│   │   ├── EasyConnSink/        # 亿连：反向连接、三通道、拉帧
│   │   ├── BrowserReceiver/     # 浏览器接收端：HTTP、WebSocket、WebCodecs / MSE
│   │   └── CarLifeSink/         # CarLife：七通道监听、发现、状态机驱动
│   │
│   ├── Adapters/
│   │   ├── AppleNetworking/     # 基于 Network.framework 的传输（iOS / macOS）
│   │   ├── AppleMedia/          # 苹果平台的视频编码、采集与显示
│   │   ├── PosixNetworking/     # 基于 BSD 套接字的传输与数据报（Linux / macOS）
│   │   └── SystemRuntime/       # 系统时钟、随机源、UserDefaults 键值存储、跨进程信号
│   │
│   ├── AppCore/                 # 应用核心（目标 CastLinkAppCore）：控制器、设备列表、进度、失败归因、设置
│   ├── Presentation/            # 展示层（目标 CastLinkPresentation）：界面文案、状态与诊断记录
│   ├── AppUI/                   # 界面层（目标 CastLinkAppUI）：SwiftUI 视图与视图模型
│   ├── AppDemo/                 # 演示模式与界面预览使用的仿真环境
│   ├── PortContracts/           # 端口契约，仿真实现与真实适配器共用
│   ├── Simulation/              # 仿真：虚拟时钟、内存传输、网络损伤、虚拟车机、虚拟内容源
│   └── Tools/
│       ├── CastLinkPreview/     # 命令行工具 castlink-preview：在开发机上运行浏览器接收端与基准测试
│       └── CableHost/           # 命令行工具 castlink-cable-host：数据线通道（实验性，可整体裁剪）
│
├── Tests/                       # 每个模块对应一个测试目录（<模块名>Tests），另有 FaultInjectionTests、PortContractTests
│
├── Tools/
│   ├── ci/                      # 门禁及各项检查
│   ├── xcode/                   # 应用的构建、签名与安装脚本
│   ├── browser-e2e/             # 浏览器端到端测试
│   ├── bench/                   # 基准测试
│   ├── fuzz/                    # 模糊测试
│   ├── net/                     # 弱网限速转发
│   ├── reference-vectors/       # 参照向量生成脚本
│   └── appui-typecheck/         # 界面层类型检查脚本
│
└── App/
    ├── CastLink.xcodeproj       # Xcode 工程（引用本地包）
    ├── CastLink.xcconfig        # 工程级设置；本地签名设置参照 Signing.local.xcconfig.template 创建
    ├── Design/                  # 图标与启动画面的原稿及渲染脚本
    └── CastLinkApp/             # 入口、组合根（LiveEnvironment.swift）、Info.plist、资源
```

## 依赖规则

- `CastLinkPorts` 不依赖任何其他目标。
- `Protocols/*`、`CastLinkCore`、`MediaSources/*`、`Sinks/*` 只依赖 `CastLinkPorts` 与 `CastLinkCore`，不得引用苹果平台适配器
  （`Adapters/Apple*`）、`Simulation` 以及 `Network`、`VideoToolbox`、`CoreBluetooth` 等框架。
- 苹果平台适配器与 `Simulation` 均只实现 `CastLinkPorts` 的接口，二者可互换。
- 应用依赖 `CastLinkCore`、各插件与苹果平台适配器；界面预览与演示模式另依赖 `Simulation`。
- 测试依赖 `Simulation` 而非苹果平台适配器，因此可在 Linux 上运行。

上述规则由目标划分在编译期保证。各目标的实际依赖以 `Package.swift` 为准。

## 平台

| 部分 | 平台 |
|---|---|
| 协议模块、内容源、接收端、仿真、测试 | macOS、Linux |
| 苹果平台适配器、`Experimental/CarPlaySameDeviceApple`、`AppUI` 的视图、`App/` | 仅苹果平台 |

平台相关代码通过条件编译（`#if canImport(Network)` 等）限制在适配器层。
