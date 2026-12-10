import CastLinkCore
import CastLinkPorts
import Foundation
import VideoFraming

/// 把一路 H.264 或 H.265 帧流打包成「init 段 + 逐帧片段」序列的状态机（纯逻辑，无 I/O）。
///
/// 规则：
/// - 第一个带齐 SPS/PPS 的关键帧到来前，什么都不出（解码端无从起解）。
/// - 关键帧的参数集与当前 init 段不同（分辨率/档次切换）→ 先出新的 init 段，再出该关键帧。
/// - 纯参数集帧（没有切片）不出片段。
///
/// 浏览器会话（实时下发）与 `castlink-preview mux`（离线落盘）共用这一份逻辑，
/// 所以用 ffprobe / 真浏览器验证离线产物，验证的就是线上下发的字节。
public struct Fmp4StreamPackager: Sendable {
    public enum Output: Equatable, Sendable {
        /// 新的 init 段（`ftyp + moov`），连同它声明的 codecs 串与真实宽高。
        case initSegment(Data, codec: String, width: Int, height: Int)
        /// 一帧 `moof + mdat`。
        case fragment(Data, keyframe: Bool)
    }

    public let codec: VideoCodec
    public let timescale: UInt32
    /// 每帧在媒体时间线上占的默认时长（timescale 单位）；`push` 可逐帧另给。
    public let frameDuration: UInt32
    private let fallbackWidth: Int
    private let fallbackHeight: Int

    private var muxer: Fmp4Muxer?
    private var sequenceNumber: UInt32 = 1
    private var decodeTime: UInt64 = 0

    /// 已出过 init 段（即已具备起解条件）。
    public var isStarted: Bool { muxer != nil }

    public init(
        fallbackWidth: Int, fallbackHeight: Int, frameDuration: UInt32, timescale: UInt32 = 90000,
        codec: VideoCodec = .h264
    ) {
        self.codec = codec
        self.fallbackWidth = fallbackWidth
        self.fallbackHeight = fallbackHeight
        self.frameDuration = max(1, frameDuration)
        self.timescale = timescale
    }

    /// 喂入一帧（Annex-B 访问单元），返回要按序下发的输出。
    /// - Parameter duration: 本帧在媒体时间线上占的时长（timescale 单位）；不给则用 `frameDuration`。
    public mutating func push(annexB: Data, keyframe: Bool, duration: UInt32? = nil) -> [Output] {
        let duration = max(1, duration ?? frameDuration)
        guard let units = try? AnnexB.units(in: annexB) else { return [] }
        var outputs: [Output] = []
        if keyframe, muxer.map({ !$0.matches(parameterSets: units) }) ?? true {
            if let rebuilt = Fmp4Muxer(
                parameterSets: units, codec: codec, width: fallbackWidth, height: fallbackHeight,
                timescale: timescale)
            {
                muxer = rebuilt
                outputs.append(
                    .initSegment(
                        rebuilt.initSegment(), codec: rebuilt.codecString,
                        width: rebuilt.width, height: rebuilt.height))
            }
        }
        guard let muxer, let sample = Fmp4Muxer.sample(fromAnnexB: annexB, codec: codec) else {
            return outputs
        }
        outputs.append(
            .fragment(
                muxer.fragment(
                    avccSample: sample, sequenceNumber: sequenceNumber, baseDecodeTime: decodeTime,
                    duration: duration, keyframe: keyframe),
                keyframe: keyframe))
        sequenceNumber &+= 1
        decodeTime += UInt64(duration)
        return outputs
    }
}
