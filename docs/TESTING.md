# 测试策略

## 1. 概述

测试按层组织，底层数量多、速度快、结果确定；越往上数量越少，越接近真实设备。除设备测试外，全部测试均可在
macOS 与 Linux 上运行，不需要手机与车机。

| 层级 | 类型 | 对象 | 运行方式 |
|---|---|---|---|
| L1 | 单元测试 | 协议模块的解析、封包与状态机 | `swift test` |
| L2 | 属性测试与模糊测试 | 解析器对任意输入的健壮性 | `swift test`；长时模糊测试手动运行 |
| L3 | 参照向量 | 封包结果与参照字节的一致性 | `swift test` |
| L4 | 契约测试 | 端口与插件接口的各个实现 | `swift test` |
| L5 | 仿真端到端测试 | 单进程内的完整链路 | `swift test` |
| L5.5 | 浏览器端到端测试 | 浏览器接收端与真实浏览器 | `Tools/browser-e2e/run.mjs` |
| L6 | 设备测试 | iPhone 与车机 | 手动 |

运行方式（`swift test`、门禁、限时运行、覆盖率）见 [DEVELOPMENT.md](DEVELOPMENT.md)。

## 2. L1 单元测试

对象为协议模块：各协议的分帧、Annex-B 与 `avcC` / `hvcC` 转换、OPACK、iAP2、配对握手等。

- 往返：`encode(decode(x)) == x`，`decode(encode(y)) == y`。
- 边界：长度前缀、缓冲上限、分片输入（输入不完整时不产出、不报错，等待后续数据）。
- 错误路径：对非法报文抛出相应的 `ProtocolError`。

该层测试不涉及异步、I/O 与时钟。

## 3. L2 属性测试与模糊测试

- 对任意随机或变异的字节流，解析器不得崩溃、死循环或越界，只能返回结果或抛出 `ProtocolError`。
- 随机输入由带种子的生成器产生，种子默认固定，失败可原样重放。不使用系统随机数（`SystemRandomNumberGenerator`）。
- 归档读取模块另有长时模糊测试 `Tools/fuzz/archive-reading/run.sh`（zlib 对照与 libFuzzer 两种），不在门禁内，手动运行。
- 模糊测试发现的问题固化为 L1 回归用例。

## 4. L3 参照向量

- 参照向量由 `Tools/reference-vectors/*.py` 生成，来源为独立实现、公开测试向量或工具输出，生成后写入用例。
- 解析器对参照报文产出预期结果；封包器的输出与参照逐字节一致。
- 协议兼容性问题先补充参照向量，再修改代码。

## 5. L4 契约测试

每个端口和插件接口各有一套契约，所有实现均须通过。

- 端口契约位于 `Sources/PortContracts/`：`ServiceDiscoveryContract`、`VideoEncoderContract`、`KeyValueStoreContract`、
  `TransportContract`（BSD 套接字与 `Network.framework` 两个适配器共用）、`DatagramContract`（仿真网络与 BSD UDP 套接字共用）。
- 每个函数验证一条条款，违反时抛出 `ContractViolation`；条款在当前机器上无法验证时抛出 `ContractNotApplicable`，
  对应用例记为跳过。
- 契约不依赖测试框架。`Tests/PortContractTests/` 中每个适配器对应一个测试类，逐条调用；为新适配器接入契约只需提供 `Setup`。
- `*ContractTeethTests` 验证契约自身：在仿真实现外包一层并注入各类违约行为，对应条款必须判定为违约。

## 6. L5 仿真端到端测试

使用仿真适配器将完整链路置于单个进程内：内容源 → 会话编排 → 接收端插件 → 内存传输 → 虚拟车机。

- 时间由 `VirtualClock` 驱动，延迟、抖动与重连时序的断言结果确定。
- 通过网络损伤与故障注入（`FaultInjectingFabric`）验证重连、限时收尾与资源释放。
- 场景用例主要位于 `Tests/FaultInjectionTests`，仿真组件见 [SIMULATION.md](SIMULATION.md)。
- 依赖重复次数的用例默认运行缩减的轮数，设置 `CASTLINK_FULL_ROUNDS=1` 运行完整轮数。

### 6.1 等待与超时

- 等待辅助函数 `waitUntil` / `withTimeout`（`Tests/CastLinkCoreTests/TestWaiting.swift`）超时时以 `XCTFail` 失败并抛错，
  不得使用 `XCTSkip`。
- 可能永不返回的操作（如读取至对端关闭连接、等待仿真组件完成某一步）须包在 `withTimeout` 内：

```swift
try await withTimeout("车机回到投屏页面", seconds: 60, scene: { await rig.scene() }) {
    await car.returnToForeground()
}
```

- 超时的失败信息附带各虚拟时钟的状态（`VirtualClock.describeLiveClocks()`），用于区分「定时器已挂起但时钟未推进」
  与「被测代码未执行到该步骤」。

### 6.2 停滞检测（`StallWatch`）

用例停在无时限的 `await` 上时，所有任务均处于挂起状态，线程栈无法指示停滞位置。`Sources/Simulation/StallWatch.swift`
提供停滞检测：

- 测试进程连续 120 秒既无新的记录、CPU 时间也几乎不增长时，判定为停滞。
- 判定后向标准错误输出现场并结束进程。现场包括：当前未结束的无时限等待、最近的记录、各虚拟时钟上的定时器、
  各仿真链路上受阻的操作，在日志中以 `【卡住现场】` 与 `【卡住现场完】` 标记起止。
- 仿真组件与测试设施中的无时限等待需登记：

```swift
let reply = await StallWatch.shared.waiting("车机等待手机对视频配置 0x10 的应答") {
    try? await reader.nextControl()
}
```

- 环境变量 `CASTLINK_STALL_SECONDS` 调整判定时限，设为 0 时关闭检测。

裸续体（`withCheckedContinuation` 等）须登记在 `Tools/ci/continuations-baseline.txt`，见 DEVELOPMENT.md 2.2 节。

### 6.3 偶发失败的定位工具

| 工具 | 说明 |
|---|---|
| `Tools/ci/repeat-under-load.sh` | 在限核、有后台负载的条件下重复运行 |
| `CASTLINK_INTERLEAVE=种子[:最大微秒数]` | 在 `Interleaving.at(.名称)` 标注的并发间隙处按种子插入随机延迟；`Tools/ci/stretch-gaps.sh` 按种子批量运行，失败的种子记入 `summary.txt` |
| `CASTLINK_FAST_WAIT=1` | 缩短 `waitUntil` 的轮询间隔，用于发现依赖等待时长的用例 |
| `CASTLINK_SLOW_DELIVERY_MS` | 故障注入层仅延迟入站数据 |
| `CASTLINK_LATE_MS`、`CASTLINK_LATE_SIDE`、`CASTLINK_LATE_ENDPOINT` | 内存连接的指定一端延迟收到数据 |

### 6.4 静止点检测（`QuietPoint`）

使用虚拟时钟的场景用例按步执行：推进时钟或产出一帧后，等待各方处理完毕再执行下一步。
`Tests/FaultInjectionTests/QuietPoint.swift` 通过并发运行时的入队钩子统计尚未执行完的任务片段，计数归零即表示
在不推进时钟的情况下不会再有事件发生；`reached()` 等待该时刻。

```swift
override func setUp() { super.setUp(); QuietPoint.shared.install() }
override func tearDown() { QuietPoint.shared.remove(); super.tearDown() }

func settle() async {
    if await QuietPoint.shared.reached() { return }
    // 无法安装时（非 Linux 平台）回退到轮询
}
```

使用静止点检测的用例类如下，由 `Tools/ci/quiet-point-classes.py --names` 从用例源码中得出，`Tools/ci/tests` 核对二者一致：

```text
CarOnAnotherScreenScenarioTests
CarPlayToEasyConnScenarioTests
CarTakesTheSoundScenarioTests
ColdCarWhileThePhoneChangesNetworksScenarioTests
EasyConnLateCloseTests
HalfRevivedSessionTests
RandomUserActionsScenarioTests
StaleCarSessionTests
```

限制：

| 无法统计的情形 | 影响 | 处理 |
|---|---|---|
| 依赖真实时间唤醒的任务（`Task.sleep`、按墙钟计算的时限）、真实套接字与定时器 | 任务尚在休眠即判定为静止 | 仅用于时间完全由虚拟时钟驱动的用例 |
| `Task.yield()` 让出的片段 | 可能误判为静止 | 改用 `await Task {}.value`，或登记到 `QuietPointTests` 的豁免表 |
| 主线程（`@MainActor`）、自建线程与派发队列上的工作 | 同上 | 仿真、核心、接收端与协议模块均不使用 |
| 持续重新入队的任务 | 计数无法归零 | 等待 10 秒（真实时间）后记录失败并卸载，此后回退到轮询 |

该机制依赖运行时入口 `swift_task_enqueueGlobal_hook`，仅在 Linux 上安装；其他平台 `install()` 返回 `false`。
设置 `CASTLINK_QUIET_POINT=0` 可禁用。升级工具链时应先运行 `QuietPointTests`。

## 7. L5.5 浏览器端到端测试

`Tools/browser-e2e/run.mjs` 启动 `castlink-preview` 服务（TCP / HTTP / WebSocket），并通过 DevTools 协议驱动无头 Chrome；
仅使用 Node.js 内置模块。Swift 侧的虚拟浏览器不解码视频，该层用于验证真实浏览器中的解码、显示与触控。

- 测试图样将帧序号编码进画面，脚本逐动画帧从页面像素读回序号，据此断言当前显示的帧，不依赖播放器的统计数据。
- 覆盖范围：fMP4 经 ffprobe / ffmpeg 离线校验；WebCodecs 与 MSE 两条路径的逐帧按序显示及端到端延迟；
  以局域网 IP 访问时回退到 MSE；触控（点击、拖动、双指）与由滚轮、触控板合成的触控；长时间运行不累积延迟；
  切换后台、页面冻结与服务重启后的重连；多观众；拒绝跨源 WebSocket。
- 弱网条件由 `Tools/net/tcp_shaper.py` 提供（限速转发，无需 root 权限）。

## 8. L6 设备测试

使用 iPhone 与 EasyConn 车机手动验证关键流程：发现、连接、显示画面、触控回传、断线重连、后台保活。
该层仅覆盖仿真无法覆盖的部分：编解码器行为、Wi‑Fi 与蓝牙、iOS 后台策略以及不同车机的差异。

## 9. 持续集成

见 [DEVELOPMENT.md](DEVELOPMENT.md) 第 5 节。长时模糊测试与设备测试不在 CI 内；CI 未设置覆盖率门槛。

## 10. 工具

| 工具 | 用途 |
|---|---|
| `XCTest` | 单元测试、契约测试与端到端测试 |
| `Sources/Simulation` | 虚拟车机、虚拟手机、网络损伤与故障注入 |
| `castlink-preview` | 命令行工具：`serve` 运行浏览器接收端，`easyconn-car` 运行虚拟车机 |
| `Tools/browser-e2e` | 浏览器端到端测试 |
| `Tools/reference-vectors` | 参照向量生成脚本 |
| `Tools/fuzz/archive-reading` | 归档读取的模糊测试 |
