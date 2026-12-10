import CastLinkCore
import CastLinkPorts
import Foundation

/// 用户可调的投屏设置。只收「现在就有地方生效」的项。
public struct CastSettings: Sendable, Equatable, Codable {
    /// 画面分辨率上限。
    ///
    /// 只对自己决定画面尺寸的接收端有效（CarLife、浏览器接收页——实现了 `ResolutionLimitable` 的那些）。
    /// 亿连的画面尺寸由车机在协商时指定，这一项管不到它。这一次投屏实际用的尺寸看 `SessionPhase` 里带的格式。
    ///
    /// 只是上限：接收端的画面超出这一档的框才按比例缩进去，没超出的不放大——选了最大的一档，画面也不会
    /// 因此变大。各档照声明的先后列在设置里，最大的排最后。
    public enum Resolution: String, Sendable, Codable, CaseIterable {
        /// 不设上限，按接收端的能力来。
        case automatic
        case hd720
        case hd1080
        case uhd2160

        /// 这一档允许的最大宽高；`automatic` 没有上限。
        public var box: (width: Int, height: Int)? {
            switch self {
            case .automatic: return nil
            case .hd720: return (1280, 720)
            case .hd1080: return (1920, 1080)
            case .uhd2160: return (3840, 2160)
            }
        }
    }

    /// 帧率上限的最低档与常用选项（帧每秒）。发给手机的上限在协议层最低钳在 30，
    /// 低于 30 的档位不会生效，因此不再提供 15 / 24 两档；旧存档里低于 30 的值按最低档读出。
    public static let minimumFrameRate = 30
    public static let frameRateOptions = [30, 60]

    public var resolution: Resolution
    /// 帧率上限（帧每秒）。对所有接收端有效。默认 60：接收端要的、接得住的更低时以它为准。
    public var maxFrameRate: Int {
        didSet { maxFrameRate = Self.clampedFrameRate(maxFrameRate) }
    }
    /// 用户选的内容源（`SourceID` 的原始值）。nil 或已不可用时用第一个可用的源。
    public var preferredSource: String?
    /// 用户选的投屏协议（接收端的种类，`SinkID` 的原始值）。nil 或这次没有注册时用第一个注册的。
    /// 只找这一种的接收端，列表里也只有这一种的。投屏进行中改不了（控制器不认），先停止投屏再改。
    public var preferredReceiverProtocol: String?
    /// 「投屏时传输声音」。默认开：声音随投屏送到接收端。
    ///
    /// 关 = 投屏不碰声音：内容源不向手机要声音，手机的声音照它自己的
    /// 去向走（连着车机蓝牙就从车机蓝牙出，没连就手机自己响），Siri 和电话也走手机自己的；亿连开投连成时请车机
    /// 切到蓝牙音乐，方向盘的切歌键靠它。要不要接管声音是开投那一下定的，所以**对下一次投屏生效**：投着的时候拨，
    /// 这一遍不变（`SessionAudio.Absence.leftToPhone` 说的是这一遍开投时的值）。
    ///
    /// 「关」原先只是不再向接收端发声音、手机的声音照样被接管（哪儿都不响），另有实验功能「声音经车机蓝牙播放」
    /// 做现在「关」做的事；两样并成了这一个开关，那一项撤下了——存档里它开着的，读存档时把这一项当成关。
    public var sendsAudio: Bool
    /// 「首页显示投屏画面」：投屏时首页正在投的那一台下面显示同一画面。默认开。
    /// 只管首页放不放预览，控制器不读它；预览只在看得见的时候取帧。
    public var showsPreview: Bool
    /// 设置里「实验功能」那一组，用户拨成了什么（`Experiments`）。
    public var experiments: ExperimentChoices
    /// 「圆角」：向车载界面源请求手机原生 `cornerMasks`（不重编码）。默认关。
    /// 对下一次投屏生效。
    ///
    /// 现在是实验功能里的一项（`Experiments.cornerMasks`），读写的都是那一项：这一项从表里拿掉之后这里恒为关。
    public var cornerMasks: Bool {
        get { experiments.isOn(Experiments.cornerMasks) }
        set { experiments.set(Experiments.cornerMasks, on: newValue) }
    }
    /// 声音固定延后多少毫秒再发（0 到 1000）。画面比声音晚到接收端时用它把声音往后挪。
    /// 对下一次投屏生效（它是造内容源时的配置）。
    public var audioDelayMilliseconds: Int {
        didSet { audioDelayMilliseconds = Self.clampedAudioDelay(audioDelayMilliseconds) }
    }

    public init(
        resolution: Resolution = .automatic, maxFrameRate: Int = 60,
        preferredSource: String? = nil, sendsAudio: Bool = true, showsPreview: Bool = true,
        cornerMasks: Bool = false,
        audioDelayMilliseconds: Int = 0, preferredReceiverProtocol: String? = nil,
        experiments: ExperimentChoices = ExperimentChoices()
    ) {
        self.resolution = resolution
        self.maxFrameRate = Self.clampedFrameRate(maxFrameRate)
        self.preferredSource = preferredSource
        self.preferredReceiverProtocol = preferredReceiverProtocol
        self.sendsAudio = sendsAudio
        self.showsPreview = showsPreview
        self.experiments = experiments
        self.audioDelayMilliseconds = Self.clampedAudioDelay(audioDelayMilliseconds)
        if cornerMasks { self.experiments.set(Experiments.cornerMasks, on: true) }
    }

    /// 读旧版本或损坏的存档时宽容处理：缺的项、认不出的值都用默认值，不让一项读不出来毁掉全部设置。
    /// 存档里有现在已经没有的项（以前全局的那一条「车载界面大小」`interfaceSize`——现在每台接收端各存各的
    /// 「屏幕 DPI」）也照读，那一项不理会。
    public init(from decoder: any Decoder) throws {
        let defaults = CastSettings()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let resolutionName = try? container.decodeIfPresent(String.self, forKey: .resolution)
        resolution = resolutionName.flatMap(Resolution.init(rawValue:)) ?? defaults.resolution
        let frameRate = try? container.decodeIfPresent(Int.self, forKey: .maxFrameRate)
        maxFrameRate = Self.clampedFrameRate(frameRate ?? defaults.maxFrameRate)
        preferredSource = (try? container.decodeIfPresent(String.self, forKey: .preferredSource)) ?? nil
        preferredReceiverProtocol =
            (try? container.decodeIfPresent(String.self, forKey: .preferredReceiverProtocol)) ?? nil
        let audio = try? container.decodeIfPresent(Bool.self, forKey: .sendsAudio)
        sendsAudio = audio ?? defaults.sendsAudio
        let preview = try? container.decodeIfPresent(Bool.self, forKey: .showsPreview)
        showsPreview = preview ?? defaults.showsPreview
        let delay = try? container.decodeIfPresent(Int.self, forKey: .audioDelayMilliseconds)
        audioDelayMilliseconds = Self.clampedAudioDelay(delay ?? defaults.audioDelayMilliseconds)
        // 实验功能：读不懂的当没拨过（`ExperimentChoices` 自己不抛）；表里已经没有的项、没有的档当场丢掉。
        if container.contains(.experiments) {
            let chosen =
                (try? container.decode(ExperimentChoices.self, forKey: .experiments)) ?? defaults.experiments
            experiments = chosen.pruned()
        } else {
            experiments = defaults.experiments
        }
    }

    private static func clampedFrameRate(_ value: Int) -> Int {
        min(120, max(minimumFrameRate, value))
    }
    private static func clampedAudioDelay(_ value: Int) -> Int { min(1000, max(0, value)) }

    /// 声音延后量，换成造内容源时用的时间跨度。
    public var audioDelay: TimeSpan { .milliseconds(Int64(audioDelayMilliseconds)) }

    /// 按设置收紧接收端的能力上限：分辨率等比缩进档位的框里，帧率取小。
    public func limiting(_ capabilities: SinkCapabilities) -> SinkCapabilities {
        let size = Self.fit(
            width: capabilities.maxWidth, height: capabilities.maxHeight, into: resolution.box)
        return SinkCapabilities(
            codecs: capabilities.codecs, maxWidth: size.width, maxHeight: size.height,
            maxFPS: min(capabilities.maxFPS, maxFrameRate), wantsAudio: capabilities.wantsAudio,
            sendsInput: capabilities.sendsInput)
    }

    /// 按设置收紧一个期望格式（给直接指定格式的接收端用，如浏览器接收页）。
    public func limiting(_ format: NegotiatedFormat) -> NegotiatedFormat {
        let size = Self.fit(width: format.width, height: format.height, into: resolution.box)
        return NegotiatedFormat(
            width: size.width, height: size.height, fps: min(format.fps, maxFrameRate),
            videoCodec: format.videoCodec, hasAudio: format.hasAudio)
    }

    /// 只收紧帧率，尺寸不动（给尺寸由对端决定的接收端用）。
    public func limitingFrameRate(of format: NegotiatedFormat) -> NegotiatedFormat {
        NegotiatedFormat(
            width: format.width, height: format.height, fps: min(format.fps, maxFrameRate),
            videoCodec: format.videoCodec, hasAudio: format.hasAudio)
    }

    /// 把 `width × height` 等比缩进 `box`（已经在框内就不动）。结果取偶数——编码器要求宽高为偶数。
    static func fit(width: Int, height: Int, into box: (width: Int, height: Int)?) -> (
        width: Int, height: Int
    ) {
        guard let box else { return (width, height) }
        return VideoGeometry.fit(width: width, height: height, maxWidth: box.width, maxHeight: box.height)
    }
}

/// 设置的存取：JSON 存进键值存储。读不出来（没存过、存档损坏）就给默认值。
public struct SettingsStore: Sendable {
    private let store: any KeyValueStore
    private let key: String

    public init(store: any KeyValueStore, key: String = "castlink.settings") {
        self.store = store
        self.key = key
    }

    public func load() -> CastSettings {
        guard let data = store.data(forKey: key),
            let settings = try? JSONDecoder().decode(CastSettings.self, from: data)
        else { return CastSettings() }
        return settings
    }

    public func save(_ settings: CastSettings) {
        store.set(try? JSONEncoder().encode(settings), forKey: key)
    }
}
