import CastLinkCore
import Foundation
import VideoFraming

/// 浏览器接收端线级类型 ↔ CastLinkCore 统一类型的纯映射（无 I/O、无状态）。
/// 这是 `BrowserReceiverSink` 的纯逻辑部分：帧转封包、触点转输入。
extension BrowserWire {

    /// 视频负载的字节格式。
    /// - `annexB`：原样透传 Annex-B（浏览器用 "annexb" 描述或无描述时）。
    /// - `avcc(lengthSize)`：转成长度前缀（WebCodecs 配 avcC `description` 时需要）。
    public enum VideoByteFormat: Sendable, Equatable {
        case annexB
        case avcc(lengthSize: Int)
    }

    /// 一帧声音是哪一路，在线上那一个字节里怎么写：主声音 0、另一路 1、高质量的那一路 2。网页按这个数给每一路
    /// 各排一条时间线。
    public static func streamID(for lane: AudioFrame.Lane) -> Int {
        switch lane {
        case .main: return 0
        case .alternate: return 1
        case .mainHigh: return 2
        }
    }

    /// 把统一 `MediaFrame` 转成要发给浏览器的线级媒体封包。
    /// 视频按 `videoFormat` 决定字节格式（转码失败则丢该帧返回 nil）；音频仅支持 PCM，带着它是哪一路。
    public static func media(from frame: MediaFrame, videoFormat: VideoByteFormat = .annexB) -> Media? {
        switch frame {
        case .video(let video):
            let data: Data
            switch videoFormat {
            case .annexB:
                data = video.annexB
            case .avcc(let lengthSize):
                guard let avcc = try? AnnexB.annexBToAvcc(video.annexB, lengthSize: lengthSize)
                else { return nil }
                data = avcc
            }
            return .video(
                VideoPacket(
                    keyframe: video.keyframe,
                    timestampMicros: micros(video.ptsNanos),
                    data: data))
        case .audio(let audio):
            guard audio.encoding == .pcm else { return nil }
            return .audio(
                AudioPacket(
                    timestampMicros: micros(audio.ptsNanos),
                    sampleRate: audio.sampleRate,
                    channels: audio.channels,
                    streamID: streamID(for: audio.lane),
                    pcm16: audio.payload))
        case .meta:
            return nil
        }
    }

    /// 把浏览器触点 + 推导出的相位转成统一 `InputEvent`。
    /// 相位（began/moved/ended）由 Sink 对比上一帧触点集合推导，这里只做单点转换。
    public static func inputEvent(from touch: Touch, phase: TouchEvent.Phase) -> InputEvent {
        .touch(
            TouchEvent(
                phase: phase,
                point: NormalizedPoint(x: touch.x, y: touch.y),
                pointerID: touch.id))
    }

    private static func micros(_ nanos: Int64) -> UInt64 {
        nanos <= 0 ? 0 : UInt64(nanos / 1000)
    }
}
