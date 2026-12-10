# 开源依赖与参考项目

CastLink 的架构、投屏内核、仿真与界面为本项目自行编写；少数源文件里含改写自其他开源项目的代码：CarLife 协议、
CarPlay 的画面与声音流解包和接收端能力档案、配件传输桥、配件认证的应答、亿连的触控解码、OPACK 编码（逐个文件见第二节）。
本页列出项目实际使用的开源构建依赖、部分代码改写自的开源项目，以及作协议原理或测试向量交叉核对参考的公开开源仓库。

完整构建依赖版本与许可全文另见 [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md) 与 [`Package.resolved`](../Package.resolved)。

## 一、直接代码依赖（由 SwiftPM 拉取）

| 项目 | 仓库 | 许可证 | 用途 |
| --- | --- | --- | --- |
| `swift-crypto` | <https://github.com/apple/swift-crypto> | Apache-2.0（Linux 侧含 BoringSSL） | 配对与加密原语（Apple 平台转发系统 CryptoKit） |
| `swift-asn1` | <https://github.com/apple/swift-asn1> | Apache-2.0 | `swift-crypto` 传递依赖；证书 ASN.1 解析 |

> 上述依赖的上游 NOTICE 声明（`wycheproof`、`swift-nio`、`swift-openapi-generator`）见 [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md)。

## 二、部分代码改写自这些项目

下面几个源文件里有成段改写自上游的代码。「上游文件头」一栏是上游那个文件开头自己写的版权行、许可标识和出处说明，照抄；
逐个文件的对应关系和许可原文见 [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md)「改写自其他开源项目的源文件」一节。

| 项目 | 仓库（对照的版本） | 本项目文件 ← 上游文件 | 上游文件头 |
| --- | --- | --- | --- |
| `CarWithin` | <https://github.com/xmz28/CarWithin>（提交 `cffbf58`） | `CarLifeSession.swift`、`CarLifeProto.swift`、`CarLifeFraming.swift` ← `App/CarLifeOutput.swift` | `SPDX-FileCopyrightText: 2026 OpenXPlay.org`；`SPDX-License-Identifier: AGPL-3.0-only`；「Swift port of OpenXPlay-Stream kotlin/carlife」 |
| `CarWithin` | 同上 | `CarPlayScreenStream/AudioStream.swift` ← `Sources/TDSCarKitCore/AudioStream.swift` | `SPDX-License-Identifier: GPL-3.0-or-later`；「AirPlay RTP audio layout adapted from PlayPort AudioStream.kt.」 |
| `CarWithin` | 同上 | `CarPlayScreenStream/ScreenStream.swift` ← `Sources/TDSCarKitCore/ScreenStream.swift` | `SPDX-License-Identifier: GPL-3.0-or-later`；「AirPlay screen framing adapted from PlayPort ScreenStream.kt.」 |
| `CarWithin` | 同上 | `CarPlayReceiverInfo.swift`（四张 HID 描述符、触控上报、音频格式表）← `App/CarPlayInfo.swift` | `SPDX-License-Identifier: GPL-3.0-or-later`；「Capability profile adapted from PlayPort AirPlayInfoPlist/AirPlayHid.」 |
| `CarWithin` | 同上 | `CoreAccessoriesBridge.m`（运行期查找传输类、建连接和收尾的骨架）← `App/DirectAccessoryTransport.m` | 没有文件头；仓库根目录的 `LICENSE` 是 GNU Affero General Public License 第 3 版 |
| `CarWithin` | 同上 | `CarPlayAuthSetupResponder.swift`（`auth-setup` 请求的校验、两把密钥和摘要的派生、应答的排法）← `Sources/TDSCarKitCore/MFiSAP.swift` | `SPDX-License-Identifier: GPL-3.0-or-later`；「Native Swift adaptation of the MFiSAP message construction described by PlayPort / DiPlay / xcertplay's MfiSapAuthSetup.kt.」 |
| `DashCast.Ford` | <https://github.com/ccb6d/DashCast.Ford>（提交 `4d4a4e2`） | `EasyConnTouch.swift`（`0x40010` 触控的解码和坐标反映射）← `App/EasyConnWire.swift` | 没有文件头；仓库的 `NOTICE`：「modified derivative of shaoqilan/DashCast.Haojue … derivative of thomasdye12/tds-car-kit」「distributed under GPL-3.0-or-later」 |
| `pyatv` | <https://github.com/postlund/pyatv>（版本 0.18.0） | `OPACK.swift` 的编码部分 ← `pyatv/support/opack.py` | 没有文件头；`LICENSE.md`：「The MIT License (MIT)」「Copyright (c) 2020 Pierre Ståhl」 |

上表里 CarWithin 那几个文件自己写明改写自 PlayPort、移植自 OpenXPlay-Stream；CarWithin 的 `THIRD_PARTY_NOTICES.txt` 另写着
PlayPort 的相关部分源自 DiPlay / xcertplay。本项目未直接对照这些更上游的项目，此处引用 CarWithin 自身的说明。

## 三、协议原理与实现思路参考

| 项目 | 仓库 / 出处 | 许可证 | 参考内容 |
| --- | --- | --- | --- |
| `CarWithin` | <https://github.com/xmz28/CarWithin> | AGPL-3.0 | 同机 CarPlay / iAP2 会话流程、配件身份三文件形态与 RFC 4754 ECDSA 签名格式（`AccessoryIdentity.swift`）、CarLife 协议结构与事件通道线序原理 |
| `DashCast.Ford` | <https://github.com/ccb6d/DashCast.Ford> | GPL-3.0-or-later | 无线 EasyConn 连接、分辨率与快捷指令分层思路（公开血统溯自 `thomasdye12/tds-car-kit` → `shaoqilan/DashCast.Haojue`） |
| `OpenXPlay` / `OpenXPlay-Stream` | <https://github.com/OpenXPlay/OpenXPlay-Stream> | AGPL-3.0 | CarLife 七通道分帧与音频会话行为参考 |
| `IOHIDFamily` | <https://github.com/apple-oss-distributions/IOHIDFamily> | APSL-2.0 | 公开 `IOHIDUserDeviceTest.c` / `IOUserHIDEventDriver.cpp` 多点触控 HID 描述符规范 |
| `LIVI` | <https://github.com/f-io/LIVI> | GPL-3.0 | 车机端多点触控 HID 描述符行为交叉印证 |
| `carplayd` | <https://github.com/lvalen91/carplayd> | Unlicense | CarPlay 接收端能力声明与控制面行为参考 |
| `usbmuxd` / `libusbmuxd` | <https://github.com/libimobiledevice/usbmuxd> / <https://github.com/libimobiledevice/libusbmuxd> | GPL-2.0 / LGPL-2.1 | `Sources/Tools/CableHost/UsbmuxProtocol.swift` 的 16 字节头 + XML 属性列表线上格式参照其公开协议说明独立编写，未复制代码 |

## 四、测试向量交叉核对工具

`Tools/reference-vectors/` 下的独立 Python 脚本按下列公开开源实现与标准库的协议布局和算法独立生成测试期望值（不调用被测 Swift 代码），用于对本仓库实现做交叉验证：

| 项目 | 仓库 / 出处 | 许可证 | 用途 |
| --- | --- | --- | --- |
| `CarWithin` | <https://github.com/xmz28/CarWithin> | AGPL-3.0 | 独立生成 CarPlay 音频/对时、`/auth-setup`、事件通道、iAP2、`/info`、配对加密、画面流与 SRP-6a 参考向量 |
| `swift-corelibs-foundation` | <https://github.com/swiftlang/swift-corelibs-foundation> | Apache-2.0 | 参考其 `CFBinaryPList.c` 尾部校验条件编写 `plist_writer_bytes.py` 中的二进制 plist 预检规则 |
| `pyatv` | <https://github.com/postlund/pyatv> | MIT | OPACK 编解码黄金向量交叉核对（编码器本身的出处见第二节） |
| `srptools` | <https://github.com/idlesign/srptools> | BSD-3-Clause | SRP-6a 握手向量交叉核对 |
| Python `plistlib` | Python 标准库 | PSF-2.0 | BinaryPlist（`bplist00`）编解码向量交叉核对 |

## 五、开发期可选外部工具（不进 App 依赖）

| 项目 | 仓库 | 许可证 | 用途 |
| --- | --- | --- | --- |
| `pymobiledevice3` | <https://github.com/doronz88/pymobiledevice3> | GPL-3.0 | 本机开发调试时可选的设备安装/只读日志辅助工具 |
