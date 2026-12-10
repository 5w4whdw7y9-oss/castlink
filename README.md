# CastLink

CastLink 是一款开源的 iPhone 应用（AGPL-3.0），用于将 iPhone 的 **CarPlay 车载界面**投射到车机屏幕：应用在手机本机取得车载界面，
并按车机原生支持的投屏协议转发给车机。

## 功能

- **EasyConn 车机**：支持画面、声音与触控；可在局域网内自动发现车机，或通过低功耗蓝牙引导接入车机热点
- **浏览器接收端**：手机提供接收页面，在浏览器中打开即可观看，支持触控与鼠标回传
- **百度 CarLife 车机**：实验性支持
- **仿真测试**：协议内核以纯 Swift 实现，可配合虚拟车机在电脑上运行完整链路，无需手机与车机

## 程序结构

仓库顶层目录：

| 目录 | 内容 |
| --- | --- |
| `App/` | iPhone 应用的 Xcode 工程：入口、组合根（真实适配器在此接入）、图标与配置 |
| `Sources/` | Swift 包的全部模块，见下表 |
| `Tests/` | 各模块的单元测试，以及端口契约测试与故障注入测试 |
| `Tools/` | 门禁与检查脚本、应用的编译与安装脚本、真实浏览器端到端测试、基准与模糊测试等 |
| `docs/` | 设计与开发文档 |
| `mockups/` | 界面原型 |

`Sources/` 按层划分，模块名与 `Package.swift` 一致：

| 层 | 模块 | 职责 |
| --- | --- | --- |
| 端口 | `CastLinkPorts` | 平台能力的抽象接口：传输、数据报、服务发现、时钟、随机源、键值存储、视频编码、蓝牙等；不依赖其他模块 |
| 内核 | `CastLinkCore` | 统一的媒体帧与输入事件类型、内容源与接收端的插件接口、会话编排（`SessionCoordinator`） |
| 协议 | `Protocols/` 下 16 个模块 | 各协议的封包、解析与状态机：`EasyConnProtocol`、`CarLifeProtocol`、`VideoFraming`、`WebSocketCodec`；车载界面一路使用的 `IAP2`、`RTSPMessage`、`TLV8`、`OPACK`、`BinaryPlist`、`CarPlayPairing`、`CarPlayCrypto`、`CarPlayControl`、`CarPlayReceiverControl`、`CarPlayScreenStream`；以及 `BigInteger`、`ArchiveReading` |
| 内容源 | `CarPlayLoopback`、`CarPlaySameDevice`、`CarPlaySameDeviceApple` | 在手机本机接收车载界面的画面、声音与事件；后两者连同配件通道的桥接模块属实验性部分，可整体裁剪 |
| 接收端 | `EasyConnSink`、`BrowserReceiver`、`CarLifeSink` | 按各自协议建立会话，向车机或浏览器发送画面与声音，并回传触控等输入 |
| 适配器 | `AppleNetworking`、`AppleMedia`、`PosixNetworking`、`SystemRuntime` | 端口的真实实现：系统网络框架、视频编码、BSD 套接字，以及系统时钟、存储与蓝牙 |
| 应用核心 | `CastLinkAppCore` | 控制器：设备列表、投屏的发起与停止、进度、失败归因、设置 |
| 展示层 | `CastLinkPresentation` | 将状态转换为界面文案与诊断记录，不依赖界面框架 |
| 界面 | `CastLinkAppUI` | SwiftUI 视图与视图模型 |
| 仿真 | `Simulation`、`CastLinkAppDemo` | 端口的仿真实现：虚拟时钟、内存网络、网络损伤与故障注入、虚拟车机与虚拟手机；后者为演示模式与界面预览提供仿真环境 |
| 契约 | `PortContracts` | 端口契约的逐条检查，仿真实现与真实适配器共用 |
| 工具 | `CastLinkPreview`、`CableHost` | 命令行程序 `castlink-preview`（在电脑上运行浏览器接收端与基准测试）与 `castlink-cable-host`（经数据线访问手机端口的实验性工具） |

## 架构说明

**数据流。** 画面与声音来自手机自身的车载界面输出：内容源在手机本机充当车载配件一侧的接收端，手机系统与之建立车载界面会话后，
内容源取得画面码流与声音，整理为统一的媒体帧。会话编排（`SessionCoordinator`）将一个内容源与一个接收端相连：媒体帧逐帧交给接收端，
接收端按所选协议发送给 EasyConn 车机、浏览器或 CarLife 车机；车机一侧的触控、按键与昼夜模式作为输入事件回传给内容源，再作用于车载界面。

```text
手机的车载界面 ──► 内容源 ──（媒体帧）──► 会话编排 ──► 接收端 ──► EasyConn 车机 / 浏览器 / CarLife 车机
                     ▲                                    │
                     └──────（输入事件：触控、按键、昼夜）──────┘
```

**分层与依赖方向。** 依赖自上而下，只指向更底层：端口层不依赖任何其他模块，内核依赖端口，协议模块依赖内核与端口，
接收端与内容源的平台无关部分再依赖协议模块；它们都不依赖适配器，也不引用任何平台框架。网络、编码、蓝牙、存储等平台能力由适配器
实现端口，在应用的组合根处接入。因此内核、协议、接收端与仿真均可在 Linux 上编译并运行测试；苹果平台专属的适配器与界面以条件编译
隔开，连同应用本身只在 Mac 上编译。

**发现与接入。** EasyConn 车机通过局域网服务发现找到；未发现时可手动填写地址，或在手机所在网段内扫描。手机尚未接入车机网络时，
应用可经低功耗蓝牙向车机取得其热点的名称与密码，由系统接入该热点后，再在网络上找到车机并开始投屏。CarLife 车机经 UDP 发现。
浏览器接收端由手机提供接收页面，观看方在同一局域网内以浏览器打开手机给出的地址。

**测试。** 仿真模块为主要端口提供仿真实现：虚拟时钟、内存网络与可注入的网络损伤、虚拟的 EasyConn 车机与 CarLife 车机、虚拟手机，
整条链路因此可在单个进程内以虚拟时间确定地运行，无需手机与车机。在此之上，故障注入测试在握手、推流与触控回传的各个阶段制造断连、
停滞与延迟，检查限时收尾、资源释放与重连；端口契约测试以同一组条款检验仿真实现与真实适配器；浏览器接收端另以真实浏览器进行端到端测试。

## 编译方法

需要 Swift 6 工具链，支持 macOS 与 Linux。

```sh
swift build                                # 编译
swift test                                 # 运行全部测试
swift run castlink-preview serve --demo    # 浏览器接收端预览（需安装带 libx264 的 ffmpeg）
```

## 证书与打包

投射车载界面需要 MFi 配件证书及其私钥，本仓库不提供。证书有两种提供方式：

1. **构建时嵌入**：编译者将自己的证书文件（`certificate.p7b`、`leaf.cer`、`private.x963`）放入 `~/.mfi-cert`，
   构建出的安装包直接带有证书。
2. **安装后导入**：构建不含证书的安装包（在 `App/Signing.local.xcconfig` 中设置 `CASTLINK_EMBED_IDENTITY = NO`），
   安装后在应用的「设置 → MFi 证书」中导入。

构建并安装到 iPhone 需要一台装有 Xcode 的 Mac：将 `App/Signing.local.xcconfig.template` 复制为
`App/Signing.local.xcconfig`，填写开发团队标识与包名前缀，然后在 Mac 的终端中运行
`Tools/xcode/deploy-device.sh <手机的 UDID>`。

只编译应用、不签名也不带证书时，运行 `Tools/xcode/build-ios.sh`，产物为
`.build/xcode/DerivedData/Build/Products/Debug-iphoneos/CastLink.app`。提供给他人的安装包只能以这种方式构建，
提供前运行 `Tools/xcode/check-release-package.sh <CastLink.app 的路径>` 检查。

**嵌入证书的安装包内含私钥，请勿分发。** 详细步骤见 [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) 第 9 节。

打一个能装的 `.ipa`（可以换包名、换桌面上的名字，和作者那份并排装）：`Tools/xcode/package-ipa.sh`，
没有 Mac 就在 GitHub Actions 上跑 `.github/workflows/ipa.yml`，见 [docs/PACKAGING.md](docs/PACKAGING.md)。

## 许可证

本项目采用 GNU Affero General Public License v3.0，详见 `LICENSE`。少数源文件改写自其他开源项目（CarWithin 及其上游 PlayPort、
OpenXPlay‑Stream，DashCast.Ford，pyatv），出处与许可声明见 `THIRD_PARTY_NOTICES.md`。

## In English

CastLink is an open-source (AGPL-3.0) iPhone app that projects the phone's own CarPlay interface onto a car head unit
(EasyConn, a browser receiver, or Baidu CarLife). Build and test with `swift build` / `swift test`. The phone app needs a
Mac with Xcode and your own MFi accessory certificate, either embedded at build time or imported after installation
under Settings → MFi Certificate; a bundle built with an embedded certificate contains your private key — never share it.
To only compile the app (no certificate or signing needed), run `Tools/xcode/build-ios.sh`; that unsigned build is the only
kind to give to others, after checking it with `Tools/xcode/check-release-package.sh <path to CastLink.app>`.

**Structure.** `App/` holds the Xcode project and the composition root; `Sources/` holds the Swift package: abstract ports
(`CastLinkPorts`), the core with session orchestration (`CastLinkCore`), protocol modules, content sources, receiver plugins,
platform adapters, the app core, presentation and UI layers, and a simulation module; `Tests/` and `Tools/` hold the tests and scripts.

**Architecture.** A content source on the phone receives the CarPlay picture and sound; the session coordinator connects it to
one receiver plugin, which sends media frames to the car over the chosen protocol and returns touch and key input. The core,
protocol modules and receivers use no platform framework and reach the platform only through ports, so they build and test
on Linux; platform capabilities are adapters wired in at the composition root. A simulation module (virtual clock, in-memory
network, virtual cars and phone) runs the whole chain without a phone or a car.
