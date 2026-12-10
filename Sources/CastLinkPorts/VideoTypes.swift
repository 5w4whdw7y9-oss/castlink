import Foundation

/// 视频编码。
public enum VideoCodec: Sendable, Equatable {
    case h264
    case h265
}

/// 一帧已编码视频（Annex-B 访问单元）。
///
/// 定义在 Ports 层，因为它是编码器端口的产出；`CastLinkCore` 以同名别名转出，上层照旧使用。
public struct VideoFrame: Sendable, Equatable {
    public let codec: VideoCodec
    /// Annex-B 字节（含起始码 00 00 00 01）。
    public let annexB: Data
    /// 呈现时间戳（纳秒）。
    public let ptsNanos: Int64
    /// 是否关键帧（IDR）。
    public let keyframe: Bool
    public init(codec: VideoCodec, annexB: Data, ptsNanos: Int64, keyframe: Bool) {
        self.codec = codec
        self.annexB = annexB
        self.ptsNanos = ptsNanos
        self.keyframe = keyframe
    }
}
