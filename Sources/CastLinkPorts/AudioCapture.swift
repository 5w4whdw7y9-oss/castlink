import Foundation

/// 一路线性 PCM 声音的排法。采集适配器把系统缓冲的格式原样填进来；逻辑不假定任何一种。
///
/// 不是线性 PCM 的声音（压缩格式）描述不成这个类型：适配器把那一块丢掉，并往「记一笔」端口里记一次
/// （主题 `audio.unsupported`，带上系统给的格式字段），不要猜。
public struct PCMFormat: Sendable, Equatable {
    public enum SampleKind: Sendable, Equatable {
        /// 有符号整数。
        case signedInteger
        /// IEEE 浮点，满幅是 ±1。
        case float
    }

    public enum ByteOrder: Sendable, Equatable {
        case little
        case big
    }

    public enum Layout: Sendable, Equatable {
        /// 各声道的样本逐帧交错，放在同一段内存里。
        case interleaved
        /// 每个声道各一段内存，各段等长。
        case planar
    }

    /// 每秒多少帧（一帧 = 每个声道各一个样本）。
    public var sampleRate: Int
    public var channels: Int
    public var kind: SampleKind
    /// 有效位数。整数：16、24、32；浮点：32、64。
    public var validBits: Int
    /// 一个样本在内存里占几字节。与有效位数分开写：24 位的样本可能装在 4 字节里。
    public var bytesPerSample: Int
    /// 整数样本的有效位数少于容器位数时，有效位靠容器的高位（true）还是低位（false）。
    /// 两者相等时、以及浮点样本，这一项不起作用。
    public var alignedHigh: Bool
    public var byteOrder: ByteOrder
    public var layout: Layout

    public init(
        sampleRate: Int, channels: Int, kind: SampleKind, validBits: Int, bytesPerSample: Int,
        alignedHigh: Bool = true, byteOrder: ByteOrder, layout: Layout
    ) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.kind = kind
        self.validBits = validBits
        self.bytesPerSample = bytesPerSample
        self.alignedHigh = alignedHigh
        self.byteOrder = byteOrder
        self.layout = layout
    }

    /// 16 位整数。
    public static func int16(
        sampleRate: Int, channels: Int, byteOrder: ByteOrder = .little, layout: Layout = .interleaved
    ) -> PCMFormat {
        PCMFormat(
            sampleRate: sampleRate, channels: channels, kind: .signedInteger, validBits: 16,
            bytesPerSample: 2,
            byteOrder: byteOrder, layout: layout)
    }

    /// 32 位浮点。
    public static func float32(
        sampleRate: Int, channels: Int, byteOrder: ByteOrder = .little, layout: Layout = .planar
    ) -> PCMFormat {
        PCMFormat(
            sampleRate: sampleRate, channels: channels, kind: .float, validBits: 32, bytesPerSample: 4,
            byteOrder: byteOrder, layout: layout)
    }

    /// 一帧在一段内存里占几字节：交错时是全部声道，每声道一段时是一个样本。
    public var bytesPerFrameInBuffer: Int {
        layout == .interleaved ? bytesPerSample * channels : bytesPerSample
    }

    /// 这种排法下应该有几段内存。
    public var bufferCount: Int { layout == .interleaved ? 1 : channels }
}

/// 采集到的一块声音：格式、时间戳、帧数、原样字节。
public struct CapturedAudio: Sendable, Equatable {
    public var format: PCMFormat
    /// 这一块第一帧的呈现时间戳（纳秒）。与同一次采集的画面时间戳是同一口钟；相邻两块之间不保证连续
    /// （没有声音时平台可能干脆不给）。
    public var ptsNanos: Int64
    /// 这一块有多少帧。显式带着，不从字节数倒推。
    public var frameCount: Int
    /// 交错：一个元素，长 `frameCount × channels × bytesPerSample`。
    /// 每声道一段：`channels` 个元素，每个长 `frameCount × bytesPerSample`。
    public var buffers: [Data]

    public init(format: PCMFormat, ptsNanos: Int64, frameCount: Int, buffers: [Data]) {
        self.format = format
        self.ptsNanos = ptsNanos
        self.frameCount = frameCount
        self.buffers = buffers
    }

    /// 这一块自相矛盾的地方（段数、字节数和格式、帧数对不上）；没有问题是 nil。
    /// 只查「对不对得上」，不管这种排法逻辑认不认。
    public var inconsistency: String? {
        guard format.sampleRate > 0, format.channels > 0, format.bytesPerSample > 0 else {
            return
                "采样率、声道数、每样本字节数须为正：\(format.sampleRate) Hz、\(format.channels) 声道、\(format.bytesPerSample) 字节"
        }
        guard frameCount > 0 else { return "帧数须为正：\(frameCount)" }
        guard buffers.count == format.bufferCount else {
            return "应有 \(format.bufferCount) 段内存，实际 \(buffers.count) 段"
        }
        let expected = frameCount * format.bytesPerFrameInBuffer
        for (index, buffer) in buffers.enumerated() where buffer.count != expected {
            return "第 \(index) 段应有 \(expected) 字节（\(frameCount) 帧），实际 \(buffer.count) 字节"
        }
        return nil
    }
}

/// 声音采集端口。真实 = `SampleBufferAudioCapture`（把系统交来的声音缓冲接成这条流）；
/// 仿真 = `SyntheticAudioCapture`。这个口子是给屏幕镜像那条路开的，那条路连同它的广播扩展已经移除；
/// 口子和适配器留着。真实的那个适配器现在 App 里没有人用；仿真的那个只有用例在用。
///
/// 和 `VideoCapture` 一样是一条被动的流：采集由平台驱动，采集结束时流结束。
///
/// 适配器只做一件事：把系统缓冲里的字节连同它的格式原样交出来（系统的缓冲回调一返回就被收回，
/// 所以要当场拷一份）。字节序、整数还是浮点、交错还是每声道一段，一律不在适配器里转——
/// 转换是纯逻辑（`PCMConverter`），放在适配器里就只能在 Mac 上测了。
///
/// **没有人读的时候不能无限攒。** 协商结果不带声音时源根本不读这条流；读得慢时也一样。适配器攒着的块要有
/// 上限（建议 1 秒上下，`AsyncStream` 的 `.bufferingNewest`），满了丢最旧的（当初是照广播扩展很低的内存上限定的）。
///
/// 契约（`AudioCaptureContract`，仿真与真适配器共用）：
/// - 每一块自洽：`inconsistency` 为 nil。
/// - 时间戳不倒退。
/// - 采集结束后流结束。
/// - 同一条流中途可以换格式（另一个 App 开始放声音、系统换了采样率）：换了就在那一块上如实写新格式。
public protocol AudioCapture: Sendable {
    var chunks: AsyncStream<CapturedAudio> { get }
}
