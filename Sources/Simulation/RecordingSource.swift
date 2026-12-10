import CastLinkCore
import CastLinkPorts
import Foundation

/// 记录被注入的输入事件，供测试断言「车机→Sink→编排器→Source」整条输入链路。
public actor InputRecorder {
    public private(set) var events: [InputEvent] = []
    public init() {}
    public func record(_ event: InputEvent) { events.append(event) }
    public func count() -> Int { events.count }
}

/// 可控合成源：产出若干合成视频帧；`keepOpen` 时流不结束，便于保持会话存活以测试输入回注。
public final class RecordingSource: ProjectionSource, @unchecked Sendable {
    public let id = SourceID("recording")
    public let capabilities: SourceCapabilities
    public let inputRecorder = InputRecorder()
    private let frameCount: Int
    private let keepOpen: Bool

    public init(
        frameCount: Int = 3,
        keepOpen: Bool = true,
        capabilities: SourceCapabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    ) {
        self.frameCount = frameCount
        self.keepOpen = keepOpen
        self.capabilities = capabilities
    }

    public func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let count = frameCount
        let keep = keepOpen
        let fps = Int64(max(1, prefer.fps))
        let codec = prefer.videoCodec
        return AsyncStream { continuation in
            for i in 0..<count {
                continuation.yield(
                    .video(
                        VideoFrame(
                            codec: codec,
                            annexB: SyntheticVideoSource.syntheticAnnexB(frameIndex: i),
                            ptsNanos: Int64(i) * (1_000_000_000 / fps),
                            keyframe: i == 0)))
            }
            if !keep { continuation.finish() }
        }
    }

    public func inject(_ event: InputEvent) async {
        await inputRecorder.record(event)
    }

    public func stop() async {}
}
