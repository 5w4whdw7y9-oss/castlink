# 仿真框架

## 1. 概述

仿真框架为各端口提供仿真适配器，使完整的投屏链路可以在单个进程内以确定的方式运行，不依赖手机与车机，
支持 macOS 与 Linux。业务代码与设备上运行的代码相同，仅适配器不同（见 [ARCHITECTURE.md](ARCHITECTURE.md) 第 2 节）。
实现位于 `Sources/Simulation`。

| 组件 | 实现的端口或角色 |
|---|---|
| `VirtualClock` | 时间源（`TimeSource`） |
| `InMemoryFabric`、`InMemoryTransport` | 字节流传输 |
| `FaultInjectingFabric` | 传输层故障注入 |
| `InMemoryDatagramNetwork` | UDP 数据报 |
| `InMemoryServiceDirectory` | 服务发现与广播 |
| `SyntheticVideoEncoderFactory`、`SyntheticScreenCapture` | 视频编码、画面采集 |
| `VirtualEasyConnCar`、`VirtualCarLifeCar`、`VirtualCarPlayPhone` 等 | 协议对端 |

## 2. 虚拟时钟（`VirtualClock`）

`VirtualClock` 实现 `TimeSource`，时间由测试显式推进，超时、重连与心跳的时序因此是确定的。

- `advance(by:)` 推进时间，并按到期顺序触发定时器。
- `pendingCount`、`pendingDelays` 返回被测代码挂起的定时器数量及各自的剩余时间，用于在推进时钟前确认被测代码所处的步骤。
- 仿真组件自身的定时器（如虚拟车机的心跳）通过 `scheduleForFixture` 或 `FixtureClock` 挂起，不计入上述读数，
  数量另见 `fixturePendingCount`。
- `describeLiveClocks()` 返回进程内所有虚拟时钟的读数与挂起的定时器；等待辅助函数超时时附带输出该信息。

**应用挂起与唤醒。** 设备上的时间源为系统单调时钟，两种挂起情形的模拟方式不同：

| 情形 | 单调时钟 | 模拟方式 |
|---|---|---|
| 进程被挂起、设备保持唤醒（切换到其他应用等） | 继续走时 | `suspendAndWake(for:)`：一次性推进读数，再按到期顺序触发已过期的定时器 |
| 设备深度休眠 | 停止走时 | 不推进虚拟时钟，仅推进注入的墙钟（`CastEnvironment.wallClock`） |

`suspendAndWake(for:)` 与 `advance(by:)` 的差异：所有回调读到的时刻均为唤醒时刻；回调中续挂的定时器自唤醒时刻起算，
不在本次触发；各自独立的多个定时器连续触发，其间时间不流逝。与设备行为的差异：定时器按到期顺序触发，
而设备上的触发顺序无保证；仿真对端的定时器同样只在唤醒时触发一次。

## 3. 内存传输（`InMemoryFabric`、`InMemoryTransport`）

实现 `TransportFabric`、`Transport` 与 `TransportListener`，在同一进程内连接两个端点。

- 网络损伤（`NetworkImpairment`）按端点设置：时延，以及按固定间隔丢弃、重复或乱序数据块。
- 延迟送达（`InMemoryLateDelivery`）：通过 `InMemoryFabric(lateDelivery:)`、`InMemoryTransport.pair(late:)` 或环境变量
  `CASTLINK_LATE_MS`、`CASTLINK_LATE_SIDE`、`CASTLINK_LATE_ENDPOINT`，使指定一端延迟收到对端的数据与结束通知。
  延迟按真实时间计。

## 4. 故障注入（`FaultInjectingFabric`）

`FaultInjectingFabric` 包装任意 `TransportFabric`，使连接的行为与真实适配器一致（对应 `PortContracts` 中的传输契约），
并可注入故障。测试中包装产品一侧，虚拟对端直接使用内存网络。

与真实适配器一致的行为：

- 本端关闭或读到对端结束后，`send` 抛出 `closed`；`send` 停滞超过时限后连接作废；并发的 `send` 不交错；
  监听端口关闭时，未被取走的连接一并关闭。
- 调用方任务被取消时，当前 `send` 有一段宽限期（`LinkFaults.cancelGrace`，默认 0.1 秒）：可写则写完；到期仍受阻时，
  已写出部分数据的连接作废并抛出 `closed`，未写出任何数据的抛出 `CancellationError`，连接仍可使用。
  `connect` 被取消时立即返回。
- 差异：本端 `close()` 时，其他任务中受阻的 `send` 立即失败，而真实适配器会再等待 0.1 秒。

可注入的故障（`LinkFaults`，按端点、连接方向与连接序号选择）：

| 故障 | 说明 |
|---|---|
| 时延、抖动 | 双向数据延迟到达；抖动按种子生成，不改变顺序 |
| 入站延迟 | `inboundLatency`：仅对端发来的数据延迟到达；对应环境变量 `CASTLINK_SLOW_DELIVERY_MS` |
| 限速 | 出站按字节速率放行 |
| 分块 | 一次 `send` 拆为多块到达，块大小固定或按种子随机 |
| 发送停滞 | 发出若干字节后 `send` 挂起，可恢复；超过时限后连接作废 |
| 中途断开 | 复位、对端关闭、黑洞三种方式；断开位置按发送次数、入站块数或累计字节数指定 |
| 半开 | 对端不再读取，或不再写入且不结束 |
| 黑洞 | 双方均收不到任何数据与通知；发出的数据被缓冲，缓冲满后停滞；不可恢复 |
| 短时断网 | `beginOutage()` / `endOutage()`：连接保持但不通，恢复后双向按序补发，不丢数据 |
| 按重传节奏恢复 | `endOutage(recovery: .atNextRetransmission())`：各连接、各方向在各自的下一次重传时刻恢复，重传间隔逐次加倍（数据发出后 0.21、0.63、1.47、3.15、6.51、13.23 秒） |
| 连接失败 | 被拒绝若干次，或无响应直至连接超时；断网恢复时挂起的连接请求可继续完成，也可保持至超时（`endOutage(pendingConnects: .stayStuck)`） |
| 代理接受 | `beginOutage(connects: .acceptedByProxy(givesUpAfter:))`：断网期间发起的连接由转发层接受，数据被丢弃，到期后被关闭 |

其他特性：

- **可重放。** 断开位置按连接自身的计数确定，随机量来自按连接派生的定种子随机数；相同的种子与建连顺序产生相同的结果。
- **连接失败原因。** `reportsWhyNotConnected` 启用后，`TransportConnector.lastConnectFailure` 返回连接失败的原因
  （被拒绝、不可达、无响应）；默认关闭，与内存网络的行为一致。
- **运行时操作。** `fabric.links()` 可对单条连接执行断开、停滞、恢复与静默。
- **资源清点。** `fabric.census` 报告尚未释放的监听端口、连接、挂起的 `send` / `connect`、排队的数据块、定时器与内部任务；
  场景结束后各项应为 0。`fabric.leftovers()` 逐条列出未释放的资源。`TimerCensusClock` 清点时间源上未撤销的定时器。
- **断网恢复顺序。** `endOutage` 先恢复已有连接，再放行挂起的连接请求。
- **宽限期保护。** 宽限期的定时器挂在虚拟时钟上。若测试在等待被取消的任务结束时不推进时钟，该定时器将不会到期。
  为此框架以真实时间监视虚拟时钟：宽限定时器挂起且时钟读数连续 3 秒未变化时，按宽限期已满处理，向标准错误输出
  一行以 `[假链路] 没人拨钟` 开头的提示，并将 `fabric.graceBackstops` 加一。门禁在结果摘要中列出触发该保护的用例，
  不计为失败。

握手阶段的逐步故障测试：先完成一次正常连接，由 `fabric.summary()` 取得握手期间各连接的收发次数，再逐个位置重新运行
并在该位置断开（`EasyConnFaultScenarioTests`），或在该位置转为黑洞后停止投屏（`FaultScenarios.stopAtEveryHandshakeStep`）。

相关用例与测试设施位于 `Tests/FaultInjectionTests`：

| 文件或用例类 | 内容 |
|---|---|
| `FaultInjectingFabricTests` | 故障注入层自身 |
| `EasyConnFaultScenarioTests`、`EasyConnLivenessTests`、`CarLifeFaultScenarioTests`、`BrowserFaultScenarioTests` | 各协议路径的故障场景 |
| `IdleSourceDisconnectTests`、`StopNeverHangsTests`、`StuckSendTests` | 画面静止时对端断开、各阶段停止、发送受阻时的停止与断线 |
| `RapidStartStopTests`、`OneCastAtATimeTests`、`RecastWhileStoppingTests` | 连续操作与并发发起 |
| `ResourceSoakTests` | 多轮运行后的资源清点 |
| `RandomScenarioTests`、`CarPlayRandomScenarioTests` | 带种子的随机场景 |
| `StaleCarSessionTests`、`HalfRevivedSessionTests`、`CarOnAnotherScreenScenarioTests` | 断网恢复、车机保留旧会话、车机切换界面 |
| `ScenarioSupport.swift`、`FaultScenarios.swift`、`StagedSink.swift` | 测试帧、受控内容源、带清点的仿真环境（`FaultWorld`）、通用场景步骤、可控接收端 |
| `ScriptedEasyConnCar.swift`、`ScriptedCarLifeCar.swift`、`ScriptedBrowserViewers.swift` | 脚本化对端 |

## 5. 合成编码、服务发现与数据报

- `SyntheticVideoEncoderFactory` / `SyntheticVideoEncoder`：视频编码端口的仿真实现。H.264 关键帧携带有效的 SPS，
  声明尺寸与配置尺寸一致；每帧载荷中写入帧序号与时间戳，可由 `SyntheticVideoEncoder.tag(of:)` 读回。
  支持脚本化丢帧、失败与会话失效。H.265 仅保证 NAL 类型结构。
- `SyntheticScreenCapture`：画面采集端口的仿真实现，由测试调用 `emit` 送入画面。
- `InMemoryServiceDirectory`：服务发现端口的仿真实现。`publish` / `withdraw` 模拟服务上线、TXT 变更、地址变更与下线，
  `denyPermission` 模拟无本地网络权限。
- `InMemoryDatagramNetwork`：数据报端口的仿真实现，表示一个虚拟局域网。`host(_:)` 接入一台主机，各主机拥有独立的
  端口空间与本机地址；单播、回环与广播遵循真实网络的规则。`denyBroadcast(from:)` 模拟无组播权限，
  `activeSocketCount` 用于确认套接字已全部关闭。

## 6. 虚拟对端

| 组件 | 说明 |
|---|---|
| `VirtualEasyConnCar` | 亿连车机：握手、拉取并接收画面与音频、回传触控与按键 |
| `VirtualEasyConnHeadUnit` | 精简的亿连车机：接收视频业务包并记录，可回传触控 |
| `VirtualEasyConnBluetoothCar` | 亿连车机的蓝牙部分，仅处理字节收发 |
| `VirtualCarLifeCar` | CarLife 车机：支持三种发现方式（TCP、UDP 7999 信标、向 UDP 8999 查询），完成反向连接、认证、协商、收帧并回传输入 |
| `VirtualCarPlayPhone`、`StreamingCarPlayPhone` | 虚拟 iPhone，作为 `CarPlayLoopbackSource` 的对端：配对校验、加密控制通道、`SETUP` / `RECORD`、媒体连接与加密画面记录；后者的画面由调用方逐帧提供 |
| `VirtualCarBrowser` | 虚拟浏览器，作为浏览器接收端的对端；不解码视频 |

虚拟对端中无时限的等待（等待对端应答、等待连接建立等）须通过 `StallWatch.shared.waiting(_:)` 登记，
以便在测试停滞时输出等待位置（见 [TESTING.md](TESTING.md) 6.2 节）。持续运行的读循环无需登记。

虚拟亿连车机也可以运行在真实 TCP 上：`swift run castlink-preview easyconn-car`（默认监听 `127.0.0.1:10930`）。
它不解码视频，仅校验分帧与首帧声明的尺寸。

## 7. 参照向量与回放

- 参照向量由 `Tools/reference-vectors/*.py` 生成，生成后写入用例。
- 浏览器接收端支持码流回放：`Tools/browser-e2e/watch.mjs --record` 记录页面收到的消息，`stream-facts.mjs` 还原码流与
  逐帧到达时刻，`pace.mjs` 按原时刻送入 `castlink-preview serve --h264 -`。录制内容包含手机屏幕画面，不应提交到仓库。

## 8. 真实度分层

| 层 | 时钟 | 传输 | 编解码 | 对端 | 用途 |
|---|---|---|---|---|---|
| 协议模块 | 无 | 无 | 无 | 无 | L1–L3 |
| 内存仿真 | 虚拟 | 内存传输与故障注入 | 合成 | 虚拟对端 | L5 |
| 本机联调 | 真实 | 本机 TCP | 真实 | `castlink-preview`（`easyconn-car`、`serve`） | 联调 |
| 设备 | 真实 | Wi‑Fi、蓝牙 | 真实 | 车机 | L6 |
