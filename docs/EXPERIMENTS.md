# 实验功能

设置中的「实验功能」页提供尚在验证阶段的可选开关。实验项的代码清单位于 `Sources/AppCore/Experiments.swift`（`Experiments.all`），
本文档为其台账；用例 `ExperimentsTests.testTheLedgerInTheDocumentMatchesTheLiveTable` 核对两者一致。

## 规则

1. 面向使用者的试验项不得仅通过启动参数提供。需在设备上验证的可选方案放入「实验功能」页：每项一个开关或多档选择，
   默认关闭（默认开启的在表中注明），附简短说明；取值持久化，非默认取值写入诊断记录，并注明生效时机。
   正式签名的安装包同样提供该页。
2. 生命周期：**测试中** → 验证有效则**转正**（改为默认生效并移除开关）；无效则**已删**（开关与对应代码一并移除）。
3. 调试启动参数（`-CastLink…`，仅调试构建生效）用于自动化与测试台，可覆盖同名实验开关，覆盖结果同样写入诊断记录。
4. 实验项的标识一经发布不得更改。

## 维护步骤

| 操作 | 步骤 |
|---|---|
| 新增 | 在 `Experiments.all` 增加一项；在 `CastCopy` 补充中英文标题与说明；在「当前实验项」表中增加一行，状态为「测试中」 |
| 转正 | 将行为改为默认生效；从 `Experiments.all` 与文案中移除开关；将该行移至「已结项」，状态为「转正」 |
| 移除 | 删除开关与对应代码；将该行移至「已结项」，状态为「已删」 |

## 当前实验项

表中顺序与 `Experiments.all` 一致。实验项的取值记入诊断事件 `experiments.on`（`on=` 列出非默认项，全部为默认值时记 `-`；
`at=launch|cast|changed`）。由调试启动参数覆盖时另记 `debug.display` / `debug.network`。

| 标识 | 状态 | 模块 | 生效时机 | 行为 | 对应的启动参数 | 诊断记录 | 验证情况 |
|---|---|---|---|---|---|---|---|
| `videoBackpressure` | 测试中 | 同机源 | 下次投屏 | 发往车机的视频帧积压时暂停从手机读取视频（单次最长 1 秒，随后间隔 1 秒），促使手机端自行降码率 | `-CastLinkVideoBackpressure` | `carplay.receiver.video_backpressure` | 待在弱网（约 2 Mbps）条件下对比验证 |
| `quietWhenSilent` | 测试中 | 亿连音频 | 下次投屏 | 某路音频连续 2 秒全零时停止向车机发送静音包并告知播放结束，恢复有声时重新声明并在前面补一小段数据，以降低待机时的带宽占用与发热 | `-CastLinkQuietWhenSilent` | `easyconn.audio.quiet`、`easyconn.audio.totals`（`quiets=` / `unsent=`） | 已通过仿真用例；待在设备上验证静音判定及恢复后首段音频的完整性 |
| `cornerMasks` | 测试中 | 同机源 | 下次投屏 | 「圆角」：向手机请求原生 `cornerMasks`（不重编码），开启时不再声明安全区 | `-CastLinkCornerMasks` | `cast.interface.size … cornerMasks=1` | 待在设备上验证显示效果 |
| `audioFeedbackV2` | 测试中 | 同机源 | 下次投屏 | 音频反馈包改用浮点采样率并附带收包时刻，验证是否消除系统音频时间戳告警 | `-CastLinkAudioFeedbackV2` | 系统日志中音频时间戳相关日志 | 待在设备上验证 |
| `ignoreActivation` | 测试中 | 亿连协议 | 下次投屏 | **默认开**：接收端发来授权校验（`0x103B0`）时改为返回空应答（`0x103B1`），不返回「不支持」；用户可手动关闭（关闭后记 `ignoreActivation=off`）。只修改本端应答，不联网、不替车机激活、不读取或记录车机校验载荷 | `-CastLinkIgnoreActivation`（与开关取或，可强制开） | `easyconn.license.ignored`、`experiments.on` | 已通过仿真用例；待在未激活的车机上验证 |
| `siriCarMic` | 测试中 | 同机源 / 亿连 | 下次投屏 | 「Siri 使用车机麦克风」（默认关）：仅针对 Siri 语音识别流（`speechRecognition`，电话流保持原样）开启车机麦克风上行与 Siri 回复下行转车机，即便车机握手声明不支持麦克风仍尝试请求录音（`0x200F0`）；发出请求后 2.5 秒内未收到车机音频包时发送 `0x20100` 停止录音，且本次 Siri 不再重新请求。「投屏时传输声音」关闭时不生效并在设置页置灰 | `-CastLinkCarMicUplink`、`-CastLinkForwardVoiceAudio`（与开关取或；调试参数同时覆盖通话流） | `carplay.same_device.started … siriCarMic=1`、`carplay.receiver.microphone`、`carplay.udp_audio.started`、`easyconn.mic`、`easyconn.mic.reply`、`session.microphone` | 已通过仿真用例与单元测试；待在车机上验证强制请求录音、回声及无音频时的自动停止 |

## 仅作为调试启动参数的项

以下参数仅用于自动化测试、行为对照与问题排查，不提供实验功能开关：

- 会话编排与亿连链路：`-CastLinkNoGoodbyeBeforeLinkLoss`、`-CastLinkNoLateClose`、`-CastLinkNoMirrorNudge`、`-CastLinkNoEarlySource`。
- 内容源与界面尺寸：`-CastLinkHotspotWithWiFi`、`-CastLinkNoAutoReassociate`、`-CastLinkNoSafeArea`、`-CastLinkNoPhysicalSize`、`-CastLinkCarPlayFeatures`。
- 平台适配器与蓝牙探测：`-CastLinkPosixSockets` 及蓝牙探测相关参数。

完整列表见 [DEVELOPMENT.md](DEVELOPMENT.md) 第 10 节。

## 默认生效的相关机制

以下机制不设开关、默认生效，此处列出对应的诊断记录。机制说明见 [ARCHITECTURE.md](ARCHITECTURE.md) 5.3 节。

### 音频被车机占用后的恢复

「投屏时传输声音」开启时生效。

| 诊断记录 | 含义 |
|---|---|
| `carplay.receiver.modes` | 发出 `event=take` 后，手机是否响应 `audio=accessory` 并暂停播放 |
| `session.audio.returned` | `by=restart\|source quietMs=`：静音后重新起播，或内容源取回主音频；`by=receiver`：接收端归还 |

### 「投屏时传输声音」

| 取值 | 行为 |
|---|---|
| 开（默认） | 音频随投屏发送至接收端 |
| 关 | 内容源不向手机声明投屏音频（`/info` 不含 `audioFormats`），音频保持手机的默认输出路由；亿连会话在建立及整体重建时发送 `0x20210`（`{"sendPlayEvent":false}`），请求车机切换至蓝牙音乐 |

该设置在开始投屏时读取，并在该次投屏内保持不变；投屏期间修改，下次投屏生效。

### 手机未建立音频流

接收端已声明投屏音频、但手机在建立画面流时未建立任何音频流（`SETUP` 未请求 100 / 101 / 102）时，首页与详情页的「声音」
一行显示「未传输（手机未向投屏提供声音）」（`SessionAudio.off(.phoneSendsNone)`）；手机随后建立音频流时恢复为正常状态。

## 已结项

状态为「转正」或「已删」。已结项不再出现在 `Experiments.all` 中。

| 标识 | 状态 | 模块 | 说明 |
|---|---|---|---|
