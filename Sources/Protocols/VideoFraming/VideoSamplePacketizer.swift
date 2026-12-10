import CastLinkCore
import Foundation

/// 一帧可直接交给硬件显示层（如苹果 `AVSampleBufferDisplayLayer`）的画面载荷（纯 Swift，无平台依赖）。
public struct VideoSamplePacket: Equatable, Sendable {
    public let codec: VideoCodec
    /// 参数集首次就绪或相对上一帧发生变化时，按规范顺序（H.264：SPS/PPS；HEVC：VPS/SPS/PPS）给出的无起始码 NAL；
    /// 未变化时为 `nil`，显示层复用既有 `CMVideoFormatDescription`。
    public let parameterSets: [Data]?
    /// 4 字节大端长度前缀（AVCC/HVCC 风格）的 VCL/SEI 载荷，已剥离参数集与 AUD。
    public let lengthPrefixedData: Data
    public let keyframe: Bool
    public let ptsNanos: Int64

    public init(
        codec: VideoCodec,
        parameterSets: [Data]?,
        lengthPrefixedData: Data,
        keyframe: Bool,
        ptsNanos: Int64
    ) {
        self.codec = codec
        self.parameterSets = parameterSets
        self.lengthPrefixedData = lengthPrefixedData
        self.keyframe = keyframe
        self.ptsNanos = ptsNanos
    }
}

/// 把连续的 Annex-B `VideoFrame` 规整为可供 `AVSampleBufferDisplayLayer` 实时解码的 `VideoSamplePacket`（纯 Swift）。
///
/// 职责：
/// - 跟踪参数集缓存（`ParameterSetCache`）：纯参数集帧（CarPlay 起流常见）仅更新缓存不产出空样本；
/// - 初始态、`reset()` 或 `markDropped()`（积压丢帧/解码器重置）后一律等到下一帧带完整参数集的关键帧才继续产出，
///   避免向显示层喂残缺增量帧花屏；
/// - 将切片/SEI NAL 打包为 4 字节大端长度前缀并跳过 AUD（H.264 type 9 / HEVC type 35）。
public struct VideoSamplePacketizer: Sendable {
    private var parameterSets = ParameterSetCache()
    private var activeCodec: VideoCodec?
    private var activeParameterSets: [Data] = []
    public private(set) var awaitingKeyframe: Bool = true

    public init() {}

    /// 彻底重置（会话结束、切换或清屏）：清空参数集缓存与格式状态，下次从关键帧重新起解。
    public mutating func reset() {
        parameterSets = ParameterSetCache()
        activeCodec = nil
        activeParameterSets = []
        awaitingKeyframe = true
    }

    /// 标记发生了丢帧或显示层状态失败：保留已缓存的参数集，但丢弃后续所有非关键帧，直到下一帧关键帧再接上。
    public mutating func markDropped() {
        awaitingKeyframe = true
    }

    /// 喂入一帧 Annex-B 视频帧；若当前不可起解、无切片或字节流非法则返回 `nil`。
    public mutating func feed(_ frame: VideoFrame) -> VideoSamplePacket? {
        guard !frame.annexB.isEmpty else { return nil }
        guard let summary = try? NALInspector.summarize(frame.annexB, codec: frame.codec) else {
            return nil
        }

        let codecChanged = activeCodec != nil && activeCodec != frame.codec
        if codecChanged {
            parameterSets = ParameterSetCache()
            activeCodec = nil
            activeParameterSets = []
            awaitingKeyframe = true
        }
        if !summary.parameterSets.isEmpty {
            parameterSets.observe(summary.parameterSets, codec: frame.codec)
        }
        guard summary.hasVCL else { return nil }

        let isKeyframe = frame.keyframe || summary.isRandomAccess
        let setsReady = parameterSets.codec == frame.codec && parameterSets.isComplete
        if awaitingKeyframe {
            guard isKeyframe, setsReady else { return nil }
        }
        guard setsReady else { return nil }

        let units = summary.others.filter { !Self.isAccessUnitDelimiter($0, codec: frame.codec) }
        guard !units.isEmpty else { return nil }

        var payloadSize = 0
        for unit in units {
            guard unit.count <= Int(UInt32.max) else { return nil }
            payloadSize += 4 + unit.count
        }
        var lengthPrefixed = Data()
        lengthPrefixed.reserveCapacity(payloadSize)
        for unit in units {
            let length = UInt32(unit.count)
            lengthPrefixed.append(UInt8(truncatingIfNeeded: length >> 24))
            lengthPrefixed.append(UInt8(truncatingIfNeeded: length >> 16))
            lengthPrefixed.append(UInt8(truncatingIfNeeded: length >> 8))
            lengthPrefixed.append(UInt8(truncatingIfNeeded: length))
            lengthPrefixed.append(unit)
        }

        let currentSets = parameterSets.units
        let emittedSets: [Data]?
        if activeCodec != frame.codec || activeParameterSets != currentSets {
            activeCodec = frame.codec
            activeParameterSets = currentSets
            emittedSets = currentSets
        } else {
            emittedSets = nil
        }

        awaitingKeyframe = false
        return VideoSamplePacket(
            codec: frame.codec,
            parameterSets: emittedSets,
            lengthPrefixedData: lengthPrefixed,
            keyframe: isKeyframe,
            ptsNanos: frame.ptsNanos)
    }

    private static func isAccessUnitDelimiter(_ nal: Data, codec: VideoCodec) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .h264:
            return (first & 0x1F) == 9
        case .h265:
            return ((first >> 1) & 0x3F) == 35
        }
    }
}
