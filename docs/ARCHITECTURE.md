# 架构设计

## 1. 概述

CastLink 将 iPhone 的 CarPlay 车载界面投射到车机。系统由三部分组成：

- **内容源**：在手机本机接收车载界面的画面与声音，输出统一的媒体帧。
- **会话编排**：将一个内容源与一个接收端相连，负责生命周期、重连与收尾。
- **接收端**：按车机或浏览器支持的协议发送媒体帧，并回传触控、按键等输入事件。

架构采用端口与适配器（六边形架构）：

- 内容源与接收端以插件形式接入，二者可任意组合。
- 各协议的解析、封包与状态机为不含 I/O 的纯 Swift 模块。
- 网络、编码、时钟、存储、蓝牙等平台能力抽象为端口，分别由真实适配器和仿真适配器实现。

## 2. 分层

```
┌───────────────────────────────────────────────────────────────┐
│ App 组合根 (App/CastLinkApp) · 界面 (Sources/AppUI)            │
├───────────────────────────────────────────────────────────────┤
│ 展示层 (Sources/Presentation)                                  │
│   界面文案 · 首页状态 · 投屏记录 · 诊断记录                    │
├───────────────────────────────────────────────────────────────┤
│ 应用核心 (Sources/AppCore)                                     │
│   CastController · 设备发现 · 设置 · 失败归因                  │
├───────────────────────────────────────────────────────────────┤
│ 会话编排 (Sources/CastLinkCore)                                │
│   SessionCoordinator · MediaFrame · InputEvent · RuntimeEnv   │
├────────────────────────────┬──────────────────────────────────┤
│ 内容源插件                 │ 接收端插件                        │
│   CarPlayLoopbackSource    │   EasyConnReverseSink             │
│   CarPlaySameDeviceSource  │   CarLifeSink                     │
│                            │   BrowserReceiverSink             │
├────────────────────────────┴──────────────────────────────────┤
│ 协议模块 (Sources/Protocols/*，无 I/O)                         │
│   IAP2 · RTSPMessage · CarPlayPairing · CarPlayCrypto ·       │
│   CarPlayScreenStream · EasyConnProtocol · CarLifeProtocol ·  │
│   BinaryPlist · TLV8 · OPACK · WebSocketCodec · VideoFraming  │
├───────────────────────────────────────────────────────────────┤
│ 端口 (Sources/CastLinkPorts)                                   │
│   TimeSource · RandomSource · Transport · TransportFabric ·   │
│   DatagramFabric · ServiceBrowser · ServiceAdvertiser ·       │
│   VideoEncoderFactory · AudioCapture · KeyValueStore ·        │
│   ConnectivityMonitor · BluetoothCarConnecting                │
├────────────────────────────┬──────────────────────────────────┤
│ 真实适配器                 │ 仿真适配器 (Sources/Simulation)   │
│   AppleNetworking          │   InMemoryFabric                  │
│   PosixNetworking          │   InMemoryDatagramNetwork         │
│   AppleMedia               │   InMemoryServiceDirectory        │
│   SystemRuntime            │   VirtualClock                    │
└────────────────────────────┴──────────────────────────────────┘
```

依赖规则：

- 依赖方向自上而下，端口层不依赖任何其他模块。
- 协议模块、内容源与接收端只依赖端口层与 `CastLinkCore`，不引用 `Network`、`VideoToolbox`、`CoreBluetooth` 等平台框架，
  因此可在 Linux 上编译并运行测试。
- 真实适配器与仿真适配器实现同一组端口，可互换。真实适配器仅在组合根（`App/CastLinkApp`）接入。
- `CarPlaySameDeviceSource` 及其配件通道桥接属实验性模块，可整体裁剪（登记于 `Tools/ci/removable.txt`）。
- 部分协议模块含改写自其他开源项目（CarWithin、DashCast.Ford、pyatv）的代码，出处与许可见 `THIRD_PARTY_NOTICES.md`。

模块与目录的对应关系见 [PACKAGE-LAYOUT.md](PACKAGE-LAYOUT.md)，图示见 [DIAGRAMS.md](DIAGRAMS.md)。

## 3. 核心数据类型

内容源与接收端之间只传递以下两种类型（定义于 `Sources/CastLinkCore`）：

```swift
enum MediaFrame {
    case video(VideoFrame)   // 已编码的 H.264 / H.265 访问单元（Annex-B）、时间戳、关键帧标记
    case audio(AudioFrame)   // PCM 或已编码音频、时间戳、声道数、采样率、音频通道
    case meta(StreamMeta)    // 分辨率、帧率、方向变化等
}

enum InputEvent {
    case touch(TouchEvent)   // 触控；坐标为画面内的归一化比例（0…1）
    case rotary(RotaryEvent) // 旋钮
    case key(KeyEvent)       // 按键
    case siri(SiriEvent)     // 唤起 Siri
    case nightMode(Bool)     // 车机昼夜模式
    case keyframeRequest     // 接收端请求关键帧
}
```

## 4. 接口

以下为节选，完整定义见 `Sources/CastLinkPorts` 与 `Sources/CastLinkCore/Plugins.swift`。

### 4.1 端口

| 端口 | 职责 | 真实适配器 | 仿真适配器 |
| --- | --- | --- | --- |
| `TimeSource` | 当前时刻与定时器 | 系统单调时钟 | `VirtualClock` |
| `RandomSource` | 随机字节 | 系统随机源 | `DeterministicRandom` |
| `Transport` / `TransportListener` / `TransportFabric` | 字节流连接的建立、监听与收发 | `Network.framework`、BSD 套接字 | `InMemoryFabric` |
| `DatagramFabric` / `DatagramSocket` | UDP 数据报 | `PosixDatagramFabric` | `InMemoryDatagramNetwork` |
| `ServiceBrowser` / `ServiceAdvertiser` | 局域网服务发现与广播 | Bonjour | `InMemoryServiceDirectory` |
| `VideoEncoderFactory` / `VideoEncoder` | 视频编码 | `VideoToolbox` | `SyntheticVideoEncoderFactory` |
| `KeyValueStore` | 键值存储 | `UserDefaults` | `InMemoryKeyValueStore` |

```swift
protocol TimeSource {
    func now() -> Instant
    func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken
}

protocol Transport {
    func send(_ data: Data) async throws
    var incoming: AsyncStream<Data> { get }
    func close() async
}

protocol TransportFabric: TransportConnector {
    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener
}
```

`RuntimeEnv` 汇集一次运行所需的全部端口（`clock`、`random`、`fabric`、`datagrams`、`serviceBrowser`、`serviceAdvertiser`、
`videoEncoders`、`connectivity`、`localAddresses`、`notes`），由调用方注入。

### 4.2 内容源

```swift
protocol ProjectionSource {
    var id: SourceID { get }
    var capabilities: SourceCapabilities { get }
    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame>
    func inject(_ event: InputEvent) async
    func reformat(to format: NegotiatedFormat) async -> Bool
    func stop() async
}
```

| 实现 | 说明 |
| --- | --- |
| `CarPlayLoopbackSource` | 在手机本机充当车载界面的接收端，包含控制面、画面流与事件通道；跨平台 |
| `CarPlaySameDeviceSource` | 在 `CarPlayLoopbackSource` 之上增加配件通道、`/auth-setup` 以及 UDP 音频与对时；实验性 |

### 4.3 接收端

```swift
protocol ProjectionSink {
    var id: SinkID { get }
    var capabilities: SinkCapabilities { get }
    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer>
    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error>
    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession
}

protocol SinkSession {
    var negotiated: NegotiatedFormat { get }
    func send(_ frame: MediaFrame) async throws
    var inputEvents: AsyncStream<InputEvent> { get }
    func closed() async
    var formatChanges: AsyncStream<NegotiatedFormat> { get }
    var presenceChanges: AsyncStream<SinkPresence> { get }
    var audioOutputChanges: AsyncStream<SinkAudioOutput> { get }
    func pauseAudio() async
    func resumeAudio() async
    func teardown() async
}
```

| 实现 | 说明 |
| --- | --- |
| `EasyConnReverseSink` | 亿连（EasyConn），Wi‑Fi 反向连接 |
| `CarLifeSink` | 百度 CarLife，七通道 |
| `BrowserReceiverSink` | 浏览器接收端：HTTP、WebSocket、WebCodecs / MSE、WebAudio |

接收端实现须遵守以下约定：

- `closed()` 在会话判定对端已断开时返回（默认实现一直等待至被取消）。画面静止时编排层不调用 `send`，需依靠该接口感知断开。
- `send` 所在任务被取消时应尽快返回，是否抛错均可。
- `teardown` 始终在已取消的任务中调用：告别消息可发则发，不得等待；连接、监听端口、定时器与任务必须照常释放。
- 包装会话的装饰层须原样转发 `closed()`、`presenceChanges`、`formatChanges`、音频状态与音频控制接口。

## 5. 会话编排

`SessionCoordinator.run(source:sink:peer:env:…)` 执行一次投屏：连接接收端，按协商格式启动内容源，逐帧转发媒体帧，
将输入事件回注内容源，并负责重连与收尾。编排层不依赖具体协议与具体内容源。

### 5.1 生命周期与取消

- **及时感知断开。** 无帧可发时，发帧循环同时等待三类事件：内容源产出新帧、当前会话报告断开（`closed()`）、链路掉线。
  发送受阻时，发帧任务可被单独取消，在途的 `send` 随之取消，不依赖连接自身的停滞检测。帧按需向内容源拉取；
  拉取期间会话断开时，该帧留给下一条会话。
- **收尾与停止不被阻塞。** 回注事件（触控、按键、会话结束时为仍按下的触点补发的取消事件、重连后的关键帧请求）
  进入同一队列，由单一任务按序送入内容源；编排层不等待 `source.inject` 返回。会话收尾在已取消的任务中进行。
- **停止立即生效。** 停止即取消 `run` 所在任务；所有等待点（等待热点、重连退避、等待下一帧）均响应取消。

对应用例：`Tests/FaultInjectionTests` 中的 `IdleSourceDisconnectTests`、`StopNeverHangsTests`、`StuckSendTests`。

### 5.2 触控仲裁

触控有两个来源：接收端屏幕（会话的 `inputEvents`）与手机端预览（`SessionCoordinator.previewTouch(_:)`）。
二者进入同一回注队列，入队前由 `TouchArbiter` 仲裁：

- 先按下的一方取得操作权，直至其全部触点抬起；期间另一方的触控不转发，被拒绝的那次触控整段作废。
  旋钮、按键、昼夜模式等非触控事件不参与仲裁。
- 仲裁与入队在同一把锁内完成（`InputRouter`），两方事件在队列中的顺序与调用顺序一致。
- 预览入口为非阻塞调用，可在任意线程调用，并即时返回结果（`PreviewTouchOutcome`）。自 `run` 报告 `.streaming`
  起至 `run` 退出止接受预览触控，重连期间同样接受。
- 一方中途消失（接收端会话断开、预览关闭、投屏结束）时，编排层为其仍按下的触点补发取消事件。
- 触控位置以画面内的比例表示，原样传递；预览的显示方式与旋转由界面层处理。

对应用例：`SessionPreviewTouchTests`、`SessionTouchReleaseTests`。

### 5.3 音频

**音频开关。** 设置项「投屏时传输声音」的值在开始投屏时读取，并在该次投屏内保持不变（含重连与因布局变更的重建）；
投屏期间修改，下次投屏生效。关闭时：

- 控制器在内容源请求中标明不携带音频（`SourceRequest.carriesAudio`），车载界面内容源不向手机声明投屏音频，
  手机音频保持其原有输出路由。
- 接收端以 `AudioLeftToPhoneAware.leavingAudioToThePhone()` 的形式连接；亿连会话在建立及整体重建时请求车机
  切换至蓝牙音乐（`0x20210`）。
- 控制器快照中的音频状态为 `SessionAudio.off(.leftToPhone)`。

**手机未提供音频。** 声明投屏音频后，是否建立音频流由手机在会话建立阶段决定。车载界面内容源在画面流建立时检查
音频流是否已建立，未建立时通过 `SourceActivity.phoneWithholdsAudio` 报告，快照中的音频状态为
`SessionAudio.off(.phoneSendsNone)`；手机随后建立音频流时恢复。

**音频占用与恢复。** 亿连车机将音频输出让给其他音源（如收音机）后，任一会话重新声明音频都会打断该音源。
编排层因此在一次投屏内记录音频输出状态：

- 当前会话报告被占用（`SinkAudioOutput.displaced`）或上层调用 `pauseAudio()` 后，该次投屏内自动重连建立的新会话
  在发送首帧前即被置为不出声。
- 恢复出声的途径：接收端在被占用的会话内报告归还；内容源的音乐停止一段时间后重新开始；内容源报告手机取回主音频。
  后两者经 `resumeAudio()` 重新声明。
- 重新起播的识别由 `AudioRestartWatch` 完成：音乐通道静音 1 秒以上（全零、低底噪或无数据包）后重新出现有效音频，
  即视为重新起播；持续发声与播报通道不计入。诊断记录为 `session.audio.returned by=restart quietMs=`。
- 被占用状态同时通知内容源（`ProjectionSource.setReceiverHoldsAudio`）。车载界面内容源据此在协议层取走主音频，
  手机暂停播放（可通过 `CarPlaySameDeviceConfig.yieldsMainAudio` 关闭）。用户在车载界面上重新播放时，手机取回主音频，
  内容源经 `audioReclaims()` 报告，编排层执行 `resumeAudio()`。
- `run` 的 `audioDisplaced` 参数表示该次投屏开始时即处于被占用状态。
- 上报的音频状态（`onAudioOutput`）为合成结果，被占用的记录优先于新会话自身的状态。
- 上述记录随 `run` 结束而清除，不持久化；接收端不跨会话保存音频状态。

已知限制：有声书、播客的句间停顿超过 1 秒时，`AudioRestartWatch` 可能误判为重新起播；以被占用状态自动连接时，
静音时长自开始投屏起计，手机自行续播也可能触发。电话与语音助手音频属于独立通道，不计入音乐。

对应用例：`SessionCoordinatorAudioTests`、`CastControllerAudioTests`、`SessionAudioTests`、
`AudioCapabilitySwitchesFullChainTests`。

### 5.4 接收端显示状态

亿连车机的投屏应用退至后台时，车机关闭画面连接、保留业务连接，返回时自行重连。会话通过
`SinkSession.presenceChanges` 报告接收端的显示状态：

| 状态 | 含义 |
| --- | --- |
| `.presenting` | 接收端正在显示投屏画面 |
| `.away` | 接收端切换到了其他界面 |
| `.recovering` | 画面通道已断开，接收端正在自行恢复；超时未恢复则判定失败并进入重连 |

- `.away`、`.recovering` 期间会话保持存活：编排层照常调用 `send`，画面帧由接收端丢弃，音频照常发送，`closed()` 不返回。
- 编排层在此期间不重连、不计为失败，也不执行会使接收端返回投屏界面的操作，仅通过 `onPresence` 上报状态变化。
- 接收端返回时由接收端插件自行恢复并请求关键帧；所需格式变化时按 5.5 处理。
- 连接确实断开（`closed()` 返回或 `send` 抛错）时才进入重连。

对应用例：`SessionCoordinatorPresenceTests`。

### 5.5 画面格式变更

内容源按首条会话协商出的格式启动。此后格式可能因两种情况变化：重连后协商结果不同；接收端在会话中途变更
（`SinkSession.formatChanges`，如亿连车机重新发送视频配置、浏览器窗口尺寸变化）。两种情况的处理相同：

- 新格式与内容源当前输出不同时，调用 `source.reformat(to:)`。返回 `true` 表示此后输出的帧均为新格式、首帧为关键帧，
  尚未交出的旧格式帧已丢弃。
- 返回 `false`（默认实现）时：仅帧率或音频有无变化，则继续投屏；宽、高或编码变化，则该次投屏以
  `ProtocolError.negotiationFailed` 结束，不再重连。
- 会话中途变更且投屏继续时，调用 `run` 的 `onFormatChange`；重连后的变更由 `.connected` 事件携带。
- 格式变更后，旧格式的画面帧不得发送给接收端；在途的旧帧由接收端插件拦截。
- 格式切换在可取消的任务中执行，内容源应尽快返回；编排层等待其返回后再继续，两次切换不会交叠。

浏览器接收端的编码尺寸策略（`BrowserReceiverSink(sizing:)`）：

| 策略 | 行为 |
| --- | --- |
| `.fixed`（默认） | 始终按配置尺寸编码 |
| `.followsLargestWindow()` | 按在线观众中最大的窗口确定编码尺寸，等比缩放且不超过配置尺寸；宽或高变化超过 20% 并稳定 1 秒后变更 |
| `.followsLeadViewer()` | 仅依据最先连接的观众，按其窗口的屏幕像素上报，不保持比例；用于变更尺寸需整体重建的内容源 |

采用 `.followsLeadViewer()` 时，接收端只负责上报，是否采纳及如何重建由上层决定（`PictureSizeAdoptable`）。

对应用例：`SessionCoordinatorFormatTests`。

## 6. 相关文档

- [工程与包布局](PACKAGE-LAYOUT.md)
- [结构图](DIAGRAMS.md)
- [开发指南](DEVELOPMENT.md)
- [测试策略](TESTING.md)
- [仿真框架](SIMULATION.md)
- [实验功能](EXPERIMENTS.md)
- [参考的开源项目](OPEN-SOURCE-REFERENCES.md)
