import Foundation

/// 源、宿、管道三方共识的媒体格式，由 Sink 连接时协商得出。
public struct NegotiatedFormat: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let fps: Int
    public let videoCodec: VideoCodec
    public let hasAudio: Bool
    public init(width: Int, height: Int, fps: Int, videoCodec: VideoCodec, hasAudio: Bool) {
        self.width = width
        self.height = height
        self.fps = fps
        self.videoCodec = videoCodec
        self.hasAudio = hasAudio
    }

    public static let hd1080p30 = NegotiatedFormat(
        width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: true
    )
}

/// 源能力：支持的编码、最大分辨率/帧率、是否带音频。
public struct SourceCapabilities: Sendable, Equatable {
    public let codecs: [VideoCodec]
    public let maxWidth: Int
    public let maxHeight: Int
    public let maxFPS: Int
    public let providesAudio: Bool
    /// 启动调用返回时画面还没有来：这个源先把自己准备好（开监听口、请对端来连），画面要等对端连上才有，
    /// 也可能等不来。上层据此在它交出第一帧之前不说「正在投屏」。
    public let firstPictureComesLater: Bool
    public init(
        codecs: [VideoCodec], maxWidth: Int, maxHeight: Int, maxFPS: Int, providesAudio: Bool,
        firstPictureComesLater: Bool = false
    ) {
        self.codecs = codecs
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.maxFPS = maxFPS
        self.providesAudio = providesAudio
        self.firstPictureComesLater = firstPictureComesLater
    }

    /// 同一份能力，另外声明「启动之后画面才来」。这种内容源构造时包一下：调用方给的能力里写没写都算数。
    public func whoseFirstPictureComesLater() -> SourceCapabilities {
        SourceCapabilities(
            codecs: codecs, maxWidth: maxWidth, maxHeight: maxHeight, maxFPS: maxFPS,
            providesAudio: providesAudio, firstPictureComesLater: true)
    }
}

/// 宿能力：接收端支持的编码、分辨率上限、是否要音频、是否回传输入。
public struct SinkCapabilities: Sendable, Equatable {
    public let codecs: [VideoCodec]
    public let maxWidth: Int
    public let maxHeight: Int
    public let maxFPS: Int
    public let wantsAudio: Bool
    public let sendsInput: Bool
    public init(
        codecs: [VideoCodec], maxWidth: Int, maxHeight: Int, maxFPS: Int, wantsAudio: Bool,
        sendsInput: Bool
    ) {
        self.codecs = codecs
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.maxFPS = maxFPS
        self.wantsAudio = wantsAudio
        self.sendsInput = sendsInput
    }
}

public enum FormatNegotiator {
    /// 取源与宿能力的交集；谈不拢抛 negotiationFailed。
    public static func negotiate(
        source: SourceCapabilities,
        sink: SinkCapabilities
    ) throws -> NegotiatedFormat {
        let codec = sink.codecs.first(where: { source.codecs.contains($0) })
        guard let videoCodec = codec else {
            throw ProtocolError.negotiationFailed("无共同视频编码")
        }
        let width = min(source.maxWidth, sink.maxWidth)
        let height = min(source.maxHeight, sink.maxHeight)
        let fps = min(source.maxFPS, sink.maxFPS)
        guard width > 0, height > 0, fps > 0 else {
            throw ProtocolError.negotiationFailed("分辨率/帧率交集为空")
        }
        return NegotiatedFormat(
            width: width, height: height, fps: fps,
            videoCodec: videoCodec,
            hasAudio: source.providesAudio && sink.wantsAudio
        )
    }
}
