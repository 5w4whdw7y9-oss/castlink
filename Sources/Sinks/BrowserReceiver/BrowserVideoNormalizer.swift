import CastLinkCore
import Foundation
import VideoFraming

/// 把源头的视频帧规范化成「任何时刻新加入的浏览器都能起解」的形态（纯逻辑，无 I/O）。
///
/// 浏览器观众是**晚加入**的（先开投屏、后开浏览器是常态），而有的源（如 CarPlay）开流时先单独发一份
/// SPS/PPS，头一个关键帧不自带参数集（89/89 读到；之后每多一个关键帧多两份单独参数集，按个数推：后来的关键帧自己也不带，不是直接读到的）——
/// 若晚来的解码器拿到不带参数集的 IDR 就起不了解。
/// 所以由发送侧全程记住参数集，并保证：
/// - **关键帧一定自带参数集**（自己没带就把缓存的补到前面）；
/// - **纯参数集帧不下发**（它不是画面，只更新缓存）；
/// - `keyframe` 标志以码流为准（含 IDR/IRAP 切片才算），不轻信源头的标记。
public struct BrowserVideoNormalizer: Sendable {
    private var cache = ParameterSetCache()

    public init() {}

    /// 返回规范化后的帧；纯参数集帧、非法码流、以及「还没见过参数集的关键帧」返回 nil（不下发）。
    public mutating func normalize(_ video: VideoFrame) -> VideoFrame? {
        guard let summary = try? NALInspector.summarize(video.annexB, codec: video.codec) else { return nil }
        cache.observe(summary.parameterSets, codec: video.codec)
        guard summary.hasVCL else { return nil }

        guard summary.isRandomAccess else {
            return video.keyframe ? Self.frame(video, annexB: video.annexB, keyframe: false) : video
        }
        if ParameterSetCache.isComplete(summary.parameterSets, codec: video.codec) {
            return video.keyframe ? video : Self.frame(video, annexB: video.annexB, keyframe: true)
        }
        guard cache.isComplete else { return nil }
        return Self.frame(video, annexB: NALInspector.annexB(cache.units + summary.others), keyframe: true)
    }

    private static func frame(_ video: VideoFrame, annexB: Data, keyframe: Bool) -> VideoFrame {
        VideoFrame(codec: video.codec, annexB: annexB, ptsNanos: video.ptsNanos, keyframe: keyframe)
    }
}
