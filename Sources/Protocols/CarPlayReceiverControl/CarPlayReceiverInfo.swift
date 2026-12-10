// 本文件的一部分——四张 HID 描述符、触控上报的字节、音频格式表——改写自开源项目 CarWithin
// （https://github.com/xmz28/CarWithin，对照的提交 cffbf58）的 `App/CarPlayInfo.swift`。
// 那个文件的文件头原文（许可标识、出处说明照抄）：
//
//     // SPDX-License-Identifier: GPL-3.0-or-later
//     // Capability profile adapted from PlayPort AirPlayInfoPlist/AirPlayHid.
//
// 改写自上游的文件一览见仓库根目录的 `THIRD_PARTY_NOTICES.md`。

import BinaryPlist
import CastLinkCore
import Foundation

/// CarPlay 接收端能力档案（对齐 CarWithin/PlayPort 的真机验证版本）：
/// - `GET /info` 的完整 plist（displays/hidDevices/modes/audioFormats/音频时延）。
/// - Bonjour `_airplay._tcp` 的 TXT 记录（features/flags/model/srcvers/pi/pk）。
/// - HID 描述符（触控数字化仪按分辨率参数化；旋钮/多媒体/电话键固定）。
public enum CarPlayReceiverInfo {
    public static let displayUUID = "b7e6c5a0-1111-4000-8000-000000000001"
    public static let sourceVersion = "509.11"
    /// HID 设备 uuid（hidSendReport 以此寻址）。
    public enum HIDDevice {
        public static let touch = "2a2a2a2a"
        public static let knob = "2a2a2a2b"
        public static let media = "2a2a2a2c"
        public static let telephony = "2a2a2a2d"
    }
    /// 触控描述符声明的槽位数（CarPlay 地图双指捏合/旋转需要 2）。
    public static let touchContacts = 2

    public struct Config: Sendable {
        public var name: String
        public var deviceID: String
        public var width: Int
        public var height: Int
        public var maxFPS: Int
        public var audioEnabled: Bool
        public var hevc: Bool
        public var rightHandDrive: Bool
        /// 屏幕物理上多宽（毫米）。写进 `/info` 的是它四舍五入后的整数（见 `writtenPhysicalSize`）；报不出去
        /// 的值（见 `acceptsPhysicalWidthMM`）按默认的 200 报。
        public var widthPhysicalMM: Double
        /// 屏幕物理上多高（毫米）。不给（默认）就按像素的宽高比从写进去的那个整数宽算。给了就把给的四舍五入
        /// 了报（报不出去的值当没给）。
        public var heightPhysicalMM: Double?
        /// 显示区域里带不带「安全区」那一项（默认带）。公开资料说 `cornerMasks` 这个功能和它不能并存
        /// （没验过）；试那个功能时要能拿掉。
        public var safeArea: Bool
        /// 这块屏的「角上遮罩」开关（`displays[0]` 顶层的 `cornerMasks`，默认不带）。公开资料说要三处
        /// 一起：这一项、第一段 SETUP 应答里答应 `cornerMasks`、显示区域里不能有安全区（没验过）。开了它，
        /// 安全区那一项就不写——两样并存手机会直接拒绝这一通。
        public var cornerMasks: Bool
        /// `GET /info` 的 `displays[0]` 是否写入 `widthPhysical` / `heightPhysical`（默认 true；
        /// 设 false 供调试探测「完全不报物理尺寸时 iOS 是否退回 2 倍图」）。
        public var physicalSizeEnabled: Bool

        public init(
            name: String, deviceID: String, width: Int, height: Int, maxFPS: Int = 60,
            audioEnabled: Bool = false, hevc: Bool = false, rightHandDrive: Bool = false,
            widthPhysicalMM: Double = CarPlayReceiverInfo.defaultPhysicalWidthMM, safeArea: Bool = true,
            heightPhysicalMM: Double? = nil, cornerMasks: Bool = false,
            physicalSizeEnabled: Bool = true
        ) {
            self.name = name
            self.deviceID = deviceID
            self.width = width
            self.height = height
            self.maxFPS = maxFPS
            self.audioEnabled = audioEnabled
            self.hevc = hevc
            self.rightHandDrive = rightHandDrive
            self.widthPhysicalMM = widthPhysicalMM
            self.safeArea = safeArea
            self.heightPhysicalMM = heightPhysicalMM
            self.cornerMasks = cornerMasks
            self.physicalSizeEnabled = physicalSizeEnabled
        }
    }

    /// AirPlay features 位（真机验证的组合）；关音频时去掉音频相关位。
    public static func features(audio: Bool) -> UInt64 {
        audio ? 0x61_5653_AEE2 : 0x61_5653_AEE2 & ~UInt64(0x100_0454_0A00)
    }

    /// iPhone 期望 maxFPS 在 30–60、步长 5（四舍五入到上）。
    public static func sanitizedFPS(_ fps: Int) -> Int {
        let clamped = min(60, max(30, fps))
        return ((clamped - 30) + 2) / 5 * 5 + 30
    }

    public static let minDisplaySide = 320
    public static let maxDisplaySide = 3840
    public static let maxDisplayArea = 3840 * 2160
    /// 没另外给时报的物理宽度（毫米）。参考实现的默认值也是它。
    public static let defaultPhysicalWidthMM: Double = 200
    /// 只收整数毫米的调用方用的上下界：`acceptsPhysicalWidthMM` 认的范围里最小、最大的整数。
    public static let minPhysicalWidthMM = 2
    public static let maxPhysicalWidthMM = 500

    /// 按参考实现范围规整报给手机的画面尺寸：
    /// - 宽、高均在 320–3840 之间、均为偶数，且 `width * height <= 3840 * 2160`；
    /// - 已在范围内的常见车机/标准尺寸原样保留（如 1904×672、1920×1080、1280×720、1024×484、800×400）；
    /// - 小于下限的按比例放大至每边 ≥ 320（而非拒绝），超面积上限的按比例等比缩进 3840×2160；
    /// - 非正尺寸回退默认 1280×720，彻底消除物理高度计算除零风险。
    public static func sanitizedDisplaySize(width: Int, height: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (1280, 720) }
        if (minDisplaySide...maxDisplaySide).contains(width),
            (minDisplaySide...maxDisplaySide).contains(height),
            width % 2 == 0, height % 2 == 0,
            width * height <= maxDisplayArea
        {
            return (width, height)
        }
        let minSide = Double(minDisplaySide)
        let maxSide = Double(maxDisplaySide)
        let minAspect = minSide / maxSide
        let maxAspect = maxSide / minSide
        let aspect = min(maxAspect, max(minAspect, Double(width) / Double(height)))
        let requestedArea = Double(width) * Double(height)
        let targetArea = min(Double(maxDisplayArea), max(requestedArea, minSide * minSide))
        let rawH = max(
            minSide, minSide / aspect,
            min(maxSide, maxSide / aspect, sqrt(targetArea / aspect)))
        var w = min(maxDisplaySide, max(minDisplaySide, Int(floor(rawH * aspect)) / 2 * 2))
        var h = min(maxDisplaySide, max(minDisplaySide, Int(floor(rawH)) / 2 * 2))
        while w * h > maxDisplayArea {
            if w >= h, w > minDisplaySide {
                w -= 2
            } else if h > minDisplaySide {
                h -= 2
            } else {
                break
            }
        }
        return (w, h)
    }

    /// 这个物理宽度（毫米）报不报得出去：大于 1、不超过 500 的数。
    ///
    /// 手机按它定界面画多大、用几倍图（真机系统日志里读到的），所以不再像早先那样悄悄夹进 100–400：
    /// 夹掉了，报的人以为照办了。上限 500 出自公开资料（iOS 26.0：宽或高超过 500 毫米手机就当没报物理
    /// 尺寸、按默认密度自己算），我们没验过。
    public static func acceptsPhysicalWidthMM(_ mm: Double) -> Bool {
        mm.isFinite && mm > 1 && mm <= 500
    }

    /// 真正写进 `/info` 的物理宽度：报得出去的原样用，报不出去的退回默认值——调用的人要自己记一笔，别当成
    /// 照办了（接收端记在 `carplay.receiver.display` 的 `refusedMM` 里）。
    public static func effectivePhysicalWidthMM(_ mm: Double) -> Double {
        acceptsPhysicalWidthMM(mm) ? mm : defaultPhysicalWidthMM
    }

    /// 毫米数写成字：整数不带小数点（`200`），带小数的原样（`241.2`）。记「给的是多少」用的；写进 `/info`
    /// 的总是整数（`writtenPhysicalSize`）。
    public static func physicalMMText(_ mm: Double) -> String {
        mm.rounded() == mm && abs(mm) < 1e9 ? "\(Int(mm))" : "\(mm)"
    }

    /// 真正写进 `/info` 的物理尺寸：**整数毫米**。
    ///
    /// 手机只认整数，带小数的它把小数直接丢掉（真机系统日志，两遍：报
    /// 361.6×203.4 它记成 361×203；报 241.2×135.675 记成 241×135）。所以取整由我们自己做，记下来的和手机用
    /// 的才是同一个数：宽四舍五入；高另外给了就把给的四舍五入，没给就按写进去的那个整数宽和像素的宽高比
    /// 算、四舍五入——带小数的宽写出来和它四舍五入后的整数逐字节一样。报不出去的宽按默认值算，报不出去的
    /// 高当没给。
    public static func writtenPhysicalSize(config: Config) -> (widthMM: Int, heightMM: Int) {
        let (width, height) = sanitizedDisplaySize(width: config.width, height: config.height)
        let widthMM = wholePhysicalMM(effectivePhysicalWidthMM(config.widthPhysicalMM))
        if let given = config.heightPhysicalMM, acceptsPhysicalWidthMM(given) {
            return (widthMM, wholePhysicalMM(given))
        }
        let proportional = Double(widthMM) * Double(height) / Double(width)
        return (widthMM, max(1, Int(proportional.rounded())))
    }

    /// 一个报得出去的毫米数（大于 1、不超过 500）取成整数：四舍五入，不低于报得出去的最小整数 2。
    private static func wholePhysicalMM(_ mm: Double) -> Int {
        max(minPhysicalWidthMM, Int(mm.rounded()))
    }

    /// Bonjour `_airplay._tcp` TXT 记录。`pairingID` 是 pi，`publicKey` 是 Ed25519 LTPK。
    public static func bonjourTXT(config: Config, pairingID: String, publicKey: Data)
        -> [String: String]
    {
        let bits = features(audio: config.audioEnabled)
        return [
            "deviceid": config.deviceID,
            "features": String(
                format: "0x%x,0x%x", UInt32(truncatingIfNeeded: bits),
                UInt32(truncatingIfNeeded: bits >> 32)),
            "flags": "0x4",
            "model": "CastLink1,1",
            "srcvers": sourceVersion,
            "protovers": "1.1",
            "pi": pairingID,
            "pk": publicKey.map { String(format: "%02x", $0) }.joined(),
        ]
    }

    /// `GET /info` 的完整 plist。
    public static func infoPlist(config: Config) -> BinaryPlist.Value {
        let (width, height) = sanitizedDisplaySize(width: config.width, height: config.height)
        let area: [String: BinaryPlist.Value] = [
            "widthPixels": .integer(Int64(width)),
            "heightPixels": .integer(Int64(height)),
            "originXPixels": .integer(0), "originYPixels": .integer(0),
        ]
        var safe = area
        safe["drawUIOutsideSafeArea"] = .bool(true)
        var view = area
        if config.safeArea, !config.cornerMasks { view["safeArea"] = .dict(safe) }
        var screen: [String: BinaryPlist.Value] = [
            "uuid": .string(displayUUID), "type": .integer(110),
            "maxFPS": .integer(Int64(sanitizedFPS(config.maxFPS))),
            "widthPixels": .integer(Int64(width)),
            "heightPixels": .integer(Int64(height)),
            // 0x02 旋钮 + 0x08 高保真触控。
            "features": .integer(0x0A),
            "primaryInputDevice": .integer(1),
            "uiAppearanceMode": .integer(0), "uiAppearanceSetting": .integer(0),
            "mapAppearanceMode": .integer(0), "mapAppearanceSetting": .integer(0),
            "viewAreas": .array([.dict(view)]), "initialViewArea": .integer(0),
        ]
        if config.physicalSizeEnabled {
            let physical = writtenPhysicalSize(config: config)
            screen["widthPhysical"] = .integer(Int64(physical.widthMM))
            screen["heightPhysical"] = .integer(Int64(physical.heightMM))
        }
        // 角上遮罩的开关在屏幕这一项的顶层（和 widthPixels 同级），不在显示区域里面。
        if config.cornerMasks { screen["cornerMasks"] = .bool(true) }
        let display: BinaryPlist.Value = .dict(screen)
        var resources: [BinaryPlist.Value] = [resource(id: 1)]
        if config.audioEnabled { resources.append(resource(id: 2)) }
        let modes: BinaryPlist.Value = .dict([
            "resources": .array(resources),
            "appStates": .array([
                .dict(["appStateID": .integer(2), "state": .bool(false)]),
                .dict(["appStateID": .integer(1), "speechMode": .integer(-1)]),
                .dict(["appStateID": .integer(3), "state": .bool(false)]),
            ]),
        ])
        let hidDevices: [BinaryPlist.Value] = [
            hidDevice(
                HIDDevice.touch, name: "CastLink 触控屏",
                descriptor: touchDescriptor(width: width, height: height)),
            hidDevice(HIDDevice.knob, name: "CastLink 旋钮", descriptor: knobDescriptor),
            hidDevice(HIDDevice.media, name: "CastLink 多媒体键", descriptor: mediaDescriptor),
            hidDevice(HIDDevice.telephony, name: "CastLink 电话键", descriptor: telephonyDescriptor),
        ]
        var info: [String: BinaryPlist.Value] = [
            "sourceVersion": .string(sourceVersion),
            "features": .integer(Int64(bitPattern: features(audio: config.audioEnabled))),
            "statusFlags": .integer(4),
            "model": .string("CastLink1,1"), "manufacturer": .string("CastLink"),
            "deviceID": .string(config.deviceID),
            "bluetoothIDs": .array([.string(config.deviceID)]),
            "name": .string(config.name),
            "rightHandDrive": .bool(config.rightHandDrive),
            "keepAliveLowPower": .bool(false), "keepAliveSendStatsAsBody": .bool(false),
            "modes": modes,
            "extendedFeatures": .array([
                .string("vocoderInfo"), .string("enhancedRequestCarUI"),
            ]),
            "displays": .array([display]),
            "hidDevices": .array(hidDevices),
        ]
        if config.hevc { info["hevcInfo"] = .dict([:]) }
        if config.audioEnabled {
            info["audioFormats"] = audioFormats
            info["audioLatencies"] = audioLatencies
        }
        return .dict(info)
    }

    // MARK: - HID 描述符

    /// 触控数字化仪：每指 [第几个触点（0 / 1）, 按没按, 7 位填充, 绝对 X/Y（逻辑分辨率为上限）]。
    ///
    /// 「第几个触点」那一项后面紧跟着自己的取值范围（`15 00 25 01`，0…1）。描述符里的取值范围是一路带下去的，
    /// 出了一个集合也不清：不写这四个字节的话，头一指的这一项没有范围，第二指的这一项接着用头一指纵坐标的
    /// 上限（画面的高，比如 672）——一个 8 位的项声明了装不下的范围。实车上车机发来了两指、我们也照两个槽
    /// 报给了手机，地图不缩放，于是补上了这四个字节（改写自的那份上游描述符里没有它们）。
    /// 补上之后真车上两指在百度地图里还是不缩放——手机的系统日志里两指每一回都认成了两个触点，
    /// 是那个地图应用没接。
    ///
    /// 试过另外两种写法（每指多一位「松开」、再多一位「是手指」，做成过实验开关）。实车上试下来：
    /// 这一种和合并着报的都能用，之前多半是地图不支持。照「能用就转正、去掉开关」，那两种连开关
    /// 一起删了，只留这一种。
    public static func touchDescriptor(width: Int, height: Int) -> Data {
        let finger: [UInt8] = [
            0x05, 0x0D, 0x09, 0x22, 0xA1, 0x02, 0x09, 0x38, 0x15, 0x00, 0x25, 0x01, 0x75, 0x08,
            0x95, 0x01, 0x81, 0x02,
            0x15, 0x00, 0x25, 0x01, 0x09, 0x33,
            0x75, 0x01, 0x95, 0x01, 0x81, 0x02, 0x95, 0x07, 0x81, 0x03,
            0x05, 0x01, 0x26, UInt8(truncatingIfNeeded: width),
            UInt8(truncatingIfNeeded: width >> 8),
            0x09, 0x30, 0x75, 0x10, 0x95, 0x01, 0x81, 0x02, 0x26,
            UInt8(truncatingIfNeeded: height), UInt8(truncatingIfNeeded: height >> 8),
            0x09, 0x31, 0x81, 0x02, 0xC0,
        ]
        return Data(
            [0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01]
                + Array(repeating: finger, count: touchContacts).flatMap { $0 } + [0xC0])
    }

    /// 触控报告里的一根手指：占哪个槽、在哪（描述符说的坐标，0…画面的宽 / 高）、按没按着。
    public struct TouchContact: Sendable, Equatable {
        public let slot: Int
        public let x: UInt16
        public let y: UInt16
        public let down: Bool
        public init(slot: Int, x: UInt16, y: UInt16, down: Bool) {
            self.slot = slot
            self.x = x
            self.y = y
            self.down = down
        }
    }

    /// 一份触控报告：`touchDescriptor` 说的那个样子，每槽 6 字节 `[第几个触点, 按没按, xL, xH, yL, yH]`，
    /// 没给的槽报抬起。
    public static func touchReport(_ contacts: [TouchContact]) -> Data {
        var report = Data(count: 6 * touchContacts)
        for slot in 0..<touchContacts {
            let offset = slot * 6
            report[offset] = UInt8(slot)
            let contact = contacts.first(where: { $0.slot == slot })
            report[offset + 1] = (contact?.down ?? false) ? 1 : 0
            guard let contact else { continue }
            report[offset + 2] = UInt8(truncatingIfNeeded: contact.x)
            report[offset + 3] = UInt8(truncatingIfNeeded: contact.x >> 8)
            report[offset + 4] = UInt8(truncatingIfNeeded: contact.y)
            report[offset + 5] = UInt8(truncatingIfNeeded: contact.y >> 8)
        }
        return report
    }

    /// 多轴控制器：按钮 1 选择、Consumer AC Home/Back、绝对 X/Y + 相对滚轮（焦点移动）。
    public static let knobDescriptor = Data([
        0x05, 0x01, 0x09, 0x08, 0xA1, 0x01,
        0x05, 0x09, 0x09, 0x01, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02,
        0x05, 0x0C, 0x0A, 0x23, 0x02, 0x0A, 0x24, 0x02, 0x95, 0x02, 0x81, 0x02,
        0x95, 0x05, 0x81, 0x01,
        0x05, 0x01, 0x09, 0x01, 0xA1, 0x00,
        0x09, 0x30, 0x09, 0x31, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x02, 0x81, 0x02, 0xC0,
        0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06, 0xC0,
    ])

    /// Consumer control 单字节数组：无、播放、暂停、播放/暂停、下一曲、上一曲、AC 搜索。
    public static let mediaDescriptor = Data([
        0x05, 0x0C, 0x09, 0x01, 0xA1, 0x01, 0x15, 0x00, 0x25, 0x06, 0x05, 0x0C,
        0x0A, 0x00, 0x00, 0x0A, 0xB0, 0x00, 0x0A, 0xB1, 0x00, 0x0A, 0xCD, 0x00,
        0x0A, 0xB5, 0x00, 0x0A, 0xB6, 0x00, 0x0A, 0x9E, 0x02,
        0x75, 0x08, 0x95, 0x01, 0x81, 0x00, 0xC0,
    ])

    /// 电话键单字节数组：无、接挂、闪断、挂断、静音、0–9 * #、删除。
    public static let telephonyDescriptor = Data([
        0x05, 0x0B, 0x09, 0x07, 0xA1, 0x01, 0x15, 0x00, 0x25, 0x11, 0x05, 0x0B,
        0x09, 0x00, 0x09, 0x20, 0x09, 0x21, 0x09, 0x26, 0x09, 0x2F,
        0x09, 0xB0, 0x09, 0xB1, 0x09, 0xB2, 0x09, 0xB3, 0x09, 0xB4, 0x09, 0xB5,
        0x09, 0xB6, 0x09, 0xB7, 0x09, 0xB8, 0x09, 0xB9, 0x09, 0xBA, 0x09, 0xBB,
        0x05, 0x07, 0x09, 0x2A,
        0x75, 0x08, 0x95, 0x01, 0x81, 0x00, 0xC0,
    ])

    // MARK: - 私有

    private static func resource(id: Int64) -> BinaryPlist.Value {
        .dict([
            "resourceID": .integer(id), "transferType": .integer(1),
            "transferPriority": .integer(100), "takeConstraint": .integer(100),
            "borrowConstraint": .integer(100), "unborrowConstraint": .integer(100),
        ])
    }

    private static func hidDevice(_ uuid: String, name: String, descriptor: Data)
        -> BinaryPlist.Value
    {
        .dict([
            "hidProductID": .integer(1), "hidVendorID": .integer(2),
            "hidCountryCode": .integer(0),
            "uuid": .string(uuid), "name": .string(name),
            "displayUUID": .string(displayUUID),
            "hidDescriptor": .data(descriptor),
        ])
    }

    /// 无线 CarPlay 要求每个语音/交互类目都带完整的输入与输出编解码（真机系统日志已证实：
    /// 去掉 `telephony` 或 `speechRecognition` 任一项的 `audioInputFormats` 都会让 `APCarPlayAudioFormatsCreate`
    /// 报 `kParamErr` 导致整张音频格式表失效、一路声音都不开，因此四项输入格式始终全数声明）。
    private static let audioFormats: BinaryPlist.Value = .array(
        [
            (100, "compatibility", 0x8854, 0x54),
            (101, "compatibility", 0x8800, 0),
            (100, "default", 0x3000_0050, 0x3000_0050),
            (100, "media", 0x8800, 0),
            (100, "alert", 0x4000_8800, 0),
            (100, "telephony", 0x7000_0150, 0x7000_0150),
            (100, "speechRecognition", 0x2000_0040, 0x2000_0040),
            (101, "default", 0x4000_8800, 0),
            (102, "media", 0xC0_0000, 0),
        ].map { type, audioType, output, input in
            var entry: [String: BinaryPlist.Value] = [
                "type": .integer(Int64(type)), "audioType": .string(audioType),
                "audioOutputFormats": .integer(Int64(output)),
            ]
            if input != 0 {
                entry["audioInputFormats"] = .integer(Int64(input))
            }
            return .dict(entry)
        })

    /// 输出时延对齐真实预缓冲（AAC 200ms、PCM/Opus 50ms）；type-only 条目兜底无 audioType 的请求。
    private static let audioLatencies: BinaryPlist.Value = .array(
        ([
            (100, "compatibility"), (101, "compatibility"), (100, "default"), (100, "media"),
            (100, "alert"), (100, "telephony"), (100, "speechRecognition"), (101, "default"),
            (102, "media"), (102, "default"),
        ].map { type, audioType -> BinaryPlist.Value in
            .dict([
                "type": .integer(Int64(type)), "audioType": .string(audioType),
                "inputLatencyMicros": .integer(0),
                "outputLatencyMicros": .integer(type == 102 ? 200000 : 50000),
            ])
        })
            + [100, 101, 102].map { type -> BinaryPlist.Value in
                .dict([
                    "type": .integer(Int64(type)), "inputLatencyMicros": .integer(0),
                    "outputLatencyMicros": .integer(type == 102 ? 200000 : 50000),
                ])
            })
}
