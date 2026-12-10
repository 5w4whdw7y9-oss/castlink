import CarPlayCrypto
import CarPlayReceiverControl
import CastLinkPorts
import Foundation

/// 实验性同机 CarPlay 内容源的集中配置。
public struct CarPlaySameDeviceConfig: Sendable, Equatable {
    /// 默认本地管理单播 MAC（首字节 `0x02`：清组播位、置本地管理位）。
    public static let defaultDeviceID = "02:43:4C:53:44:01"
    /// 默认配对标识（RFC 4122 UUID 文本，纯可打印 ASCII，绝不含控制字节）。
    public static let defaultPairingID = "02434C53-4401-4C4C-8000-02434C534401"

    /// 屏幕物理宽/高（毫米）的有效性判断与格式化，对齐 `CarPlayReceiverInfo`（大于 1、不超过 500，支持小数）。
    public static var minPhysicalWidthMM: Int { CarPlayReceiverInfo.minPhysicalWidthMM }
    public static var maxPhysicalWidthMM: Int { CarPlayReceiverInfo.maxPhysicalWidthMM }
    public static func acceptsPhysicalWidthMM(_ mm: Double) -> Bool {
        CarPlayReceiverInfo.acceptsPhysicalWidthMM(mm)
    }
    public static func physicalMMText(_ mm: Double) -> String {
        CarPlayReceiverInfo.physicalMMText(mm)
    }

    /// 「投屏时传输声音」开关怎么落到配置上（开投那一下定、这一遍不再变）：
    /// - `leavesAudioToThePhone`：这一遍的声音不经投屏走——设置里「投屏时传输声音」关着开的投。
    /// 不向手机声明任何投屏音频（`declaresAudio = false`），并同时关闭语音转发与车麦上行：手机的声音照它自己的去向走，
    /// 连着车机蓝牙就走车机蓝牙 A2DP，方向盘切歌经 AVRCP 直达手机。
    @discardableResult
    public mutating func applyAudioSwitches(
        leavesAudioToThePhone: Bool = false
    ) -> Bool {
        guard leavesAudioToThePhone else { return false }
        var applied = false
        if declaresAudio {
            declaresAudio = false
            applied = true
        }
        if forwardsVoiceAudio {
            forwardsVoiceAudio = false
            applied = true
        }
        if forwardsSiriAudio {
            forwardsSiriAudio = false
            applied = true
        }
        if enablesMicrophoneUplink {
            enablesMicrophoneUplink = false
            applied = true
        }
        if enablesSiriMicrophoneUplink {
            enablesSiriMicrophoneUplink = false
            applied = true
        }
        return applied
    }

    public var deviceName: String
    public var controlEndpoint: TransportEndpoint
    public var mediaEndpoint: TransportEndpoint
    public var eventEndpoint: TransportEndpoint
    public var audioEndpoint: TransportEndpoint
    /// 个人热点模式下跳过 Wi-Fi 凭证。
    public var usesPersonalHotspot: Bool
    /// 调试开关：为 true 时即便在个人热点模式下也在 `0x4301` 里携带 Wi‑Fi 凭证（默认 false，`-CastLinkHotspotWithWiFi`）。
    public var sendsWiFiInHotspot: Bool
    /// 是否通过 `RuntimeEnv.serviceAdvertiser` 广播 `_airplay._tcp`。
    public var advertisesAirPlayService: Bool
    /// 等待系统确认 Bonjour 广播注册的上限（超时后释放注册、记诊断，不挡后续 iAP2 启动）。
    public var advertiseTimeout: TimeSpan
    /// 等待本机控制回连的超时（默认 45 秒）。
    public var controlConnectTimeout: TimeSpan
    /// 报给手机 `GET /info` 的屏幕物理宽度显式覆写（毫米，支持小数；`nil` 时采用控制器经 `useDisplay(_:)`
    /// 传入的产品值，未传时退回默认 200）。
    public var widthPhysicalMM: Double?
    /// 报给手机 `GET /info` 的屏幕物理高度显式覆写（毫米，支持小数；`nil` 时按像素宽高比折算）。
    public var heightPhysicalMM: Double?
    /// `GET /info` 的 `viewAreas` 是否带 `safeArea`（默认 true；试 `cornerMasks` 时可关）。
    public var declaresSafeArea: Bool
    /// `GET /info` 屏幕项顶层是否带 `cornerMasks` 开关（默认 false；开启时接收端自动不写 `safeArea`）。
    public var cornerMasks: Bool
    /// `GET /info` 与 Bonjour TXT 是否声明支持音频（默认 true；false 是「投屏时传输声音」关着开的投：声音留给手机
    /// 自己走，见 `applyAudioSwitches`）。
    public var declaresAudio: Bool
    /// `GET /info` 的 `displays[0]` 是否带 `widthPhysical`/`heightPhysical`（默认 true；false 供调试开关 `-CastLinkNoPhysicalSize`）。
    public var declaresPhysicalSize: Bool
    /// 是否把下行 Siri / 通话音频（`speechrecognition` / `telephony`）解码转发给接收端（默认 false；
    /// 供调试开关 `-CastLinkForwardVoiceAudio`）。
    public var forwardsVoiceAudio: Bool
    /// 仅把下行 Siri 音频（`speechrecognition`）解码转发给接收端，通话流保持原样（默认 false；
    /// 供实验开关 `Experiments.siriCarMic`）。
    public var forwardsSiriAudio: Bool
    /// 是否启用车机麦克风上行回传（流 100 向手机发送 PCM/Opus RTP，默认 false；
    /// 供调试开关 `-CastLinkCarMicUplink`）。
    public var enablesMicrophoneUplink: Bool
    /// 仅在 Siri 语音识别流（`speechrecognition`）上启用车机麦克风上行回传，通话流保持原样（默认 false；
    /// 供实验开关 `Experiments.siriCarMic`）。
    public var enablesSiriMicrophoneUplink: Bool
    /// 是否在音频 `/feedback` 里改用 `"sr"`（浮点采样率）并附 `"timestampRawNs"`（默认 false；
    /// 供调试开关 `-CastLinkAudioFeedbackV2`，待真机回归验证 `airplayd` 不再报无效时间戳且声音无退化）。
    public var usesStandardAudioFeedback: Bool
    /// 是否启用试验性回环视频停读背压（默认 false；供调试开关 `-CastLinkVideoBackpressure`）。
    public var enablesVideoBackpressure: Bool
    /// 接收端把声音让给它自己别的音源时（车机切到收音机、自带的音乐），在车载协议这一头把主声音从手机拿走，
    /// 手机随之暂停；用户在车载界面上按播放、手机把主声音要回去时再向接收端把声音要回来。默认 true
    /// （默认生效，不设开关）；**真手机上没验过**，手机不认那条命令的话和关着
    /// 一样。不向手机报声音的那种（`declaresAudio == false`）用不上。
    public var yieldsMainAudio: Bool
    /// 开投这一刻已知的昼夜状态（深色 / 夜间为 true）：在事件通道开监听前即写入 `EventBox`，
    /// 避免已配对手机抢在 `start()` 返回前连入时首包先发白天再切夜间。
    public var initialNightMode: Bool
    /// Phase 1 `SETUP` 答应的功能列表覆盖（`nil` 沿用默认 `["viewAreas"]`，H.265 时带 `"hevc"`）。
    public var enabledCarPlayFeatures: [String]?
    /// 设备 MAC 标识（6 字节本地管理单播 MAC，格式 `XX:XX:XX:XX:XX:XX`）。
    /// 用于 iAP2 识别/`0x4301`、Bonjour `deviceid` 与 RTSP `GET /info` 的 `deviceID`/`bluetoothIDs`。
    public var deviceID: String
    /// AirPlay 配对标识（可打印 UUID 文本，真机侧与 `accessoryLTSK`/`accessoryLTPK` 一并持久化）。
    /// 用于 Bonjour TXT `pi` 与 `pair-setup` M6 / `pair-verify` M2 的配件标识符（UTF-8）。
    public var pairingID: String
    public var accessoryLTSK: Data
    public var accessoryLTPK: Data
    public var knownControllers: [Data: Data]
    public var setupPIN: String

    public init(
        deviceName: String = "CastLink",
        controlEndpoint: TransportEndpoint = TransportEndpoint("carplay-receiver:7000"),
        mediaEndpoint: TransportEndpoint = TransportEndpoint("carplay-receiver:7100"),
        eventEndpoint: TransportEndpoint = TransportEndpoint("carplay-receiver:7200"),
        audioEndpoint: TransportEndpoint = TransportEndpoint("carplay-receiver:7300"),
        usesPersonalHotspot: Bool = false,
        sendsWiFiInHotspot: Bool = false,
        advertisesAirPlayService: Bool = true,
        advertiseTimeout: TimeSpan = .seconds(3),
        controlConnectTimeout: TimeSpan = .seconds(45),
        widthPhysicalMM: Double? = nil,
        heightPhysicalMM: Double? = nil,
        declaresSafeArea: Bool = true,
        cornerMasks: Bool = false,
        declaresAudio: Bool = true,
        declaresPhysicalSize: Bool = true,
        forwardsVoiceAudio: Bool = false,
        forwardsSiriAudio: Bool = false,
        enablesMicrophoneUplink: Bool = false,
        enablesSiriMicrophoneUplink: Bool = false,
        usesStandardAudioFeedback: Bool = false,
        enablesVideoBackpressure: Bool = false,
        yieldsMainAudio: Bool = true,
        initialNightMode: Bool = false,
        enabledCarPlayFeatures: [String]? = nil,
        deviceID: String = CarPlaySameDeviceConfig.defaultDeviceID,
        pairingID: String = CarPlaySameDeviceConfig.defaultPairingID,
        accessoryLTSK: Data? = nil,
        accessoryLTPK: Data? = nil,
        knownControllers: [Data: Data] = [:],
        setupPIN: String = "3939"
    ) {
        self.deviceName = deviceName
        self.controlEndpoint = controlEndpoint
        self.mediaEndpoint = mediaEndpoint
        self.eventEndpoint = eventEndpoint
        self.audioEndpoint = audioEndpoint
        self.usesPersonalHotspot = usesPersonalHotspot
        self.sendsWiFiInHotspot = sendsWiFiInHotspot
        self.advertisesAirPlayService = advertisesAirPlayService
        self.advertiseTimeout = advertiseTimeout
        self.controlConnectTimeout = controlConnectTimeout
        self.widthPhysicalMM = widthPhysicalMM
        self.heightPhysicalMM = heightPhysicalMM
        self.declaresSafeArea = declaresSafeArea
        self.cornerMasks = cornerMasks
        self.declaresAudio = declaresAudio
        self.declaresPhysicalSize = declaresPhysicalSize
        self.forwardsVoiceAudio = forwardsVoiceAudio
        self.forwardsSiriAudio = forwardsSiriAudio
        self.enablesMicrophoneUplink = enablesMicrophoneUplink
        self.enablesSiriMicrophoneUplink = enablesSiriMicrophoneUplink
        self.usesStandardAudioFeedback = usesStandardAudioFeedback
        self.enablesVideoBackpressure = enablesVideoBackpressure
        self.yieldsMainAudio = yieldsMainAudio
        self.initialNightMode = initialNightMode
        self.enabledCarPlayFeatures = enabledCarPlayFeatures
        self.deviceID = deviceID
        self.pairingID = pairingID
        if let accessoryLTSK, let accessoryLTPK {
            self.accessoryLTSK = accessoryLTSK
            self.accessoryLTPK = accessoryLTPK
        } else {
            let pair = CarPlayCrypto.generateEd25519()
            self.accessoryLTSK = pair.privateKey
            self.accessoryLTPK = pair.publicKey
        }
        self.knownControllers = knownControllers
        self.setupPIN = setupPIN
    }

    /// 配对协议层（pair-setup M6 / pair-verify M2）使用的配件标识符字节，恒等于 `pairingID` 的 UTF-8。
    public var accessoryID: Data { Data(pairingID.utf8) }

    /// 生成一个随机 6 字节本地管理单播 MAC（首字节满足 `(b0 & 0xFC) | 0x02`），供真机组合根首次生成并持久化。
    public static func generateUnicastMAC() -> String {
        var rng = SystemRandomNumberGenerator()
        return generateUnicastMAC(using: &rng)
    }

    /// 使用指定随机源生成 6 字节本地管理单播 MAC（便于测试确定性验证）。
    public static func generateUnicastMAC<G: RandomNumberGenerator>(using rng: inout G) -> String {
        var bytes = (0..<6).map { _ in UInt8.random(in: 0...255, using: &rng) }
        bytes[0] = (bytes[0] & 0xFC) | 0x02
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// 解析控制监听端口（解析失败回退 7000）。
    public var controlPort: UInt16 {
        controlEndpoint.id.components(separatedBy: ":").last.flatMap(UInt16.init) ?? 7000
    }
}
