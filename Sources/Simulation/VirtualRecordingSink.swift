import CastLinkCore
import CastLinkPorts
import Foundation

/// 收集收到的帧，供测试断言。相当于最小的「虚拟车机」的记录面。
public actor FrameRecorder {
    public private(set) var frames: [MediaFrame] = []
    public init() {}
    public func record(_ f: MediaFrame) { frames.append(f) }
    public func videoCount() -> Int {
        frames.reduce(0) {
            if case .video = $1 { return $0 + 1 }
            return $0
        }
    }
    public func audioCount() -> Int {
        frames.reduce(0) {
            if case .audio = $1 { return $0 + 1 }
            return $0
        }
    }
}

/// 最小虚拟车机（Sink 侧）：发现一个对端、连接后把收到的帧记进 recorder。
public final class VirtualRecordingSink: ProjectionSink, @unchecked Sendable {
    public let id = SinkID("virtual.recording")
    public let capabilities: SinkCapabilities
    public let recorder: FrameRecorder

    public init(
        recorder: FrameRecorder = FrameRecorder(),
        capabilities: SinkCapabilities = SinkCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30,
            wantsAudio: false, sendsInput: true)
    ) {
        self.recorder = recorder
        self.capabilities = capabilities
    }

    public func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let sinkID = id
        return AsyncStream { continuation in
            continuation.yield(DiscoveredPeer(id: "virtual-headunit-1", name: "虚拟车机", sinkID: sinkID))
            continuation.finish()
        }
    }

    public func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let caps = capabilities
        guard let codec = caps.codecs.first else {
            throw ProtocolError.negotiationFailed("Sink 无可用编码")
        }
        let format = NegotiatedFormat(
            width: caps.maxWidth, height: caps.maxHeight, fps: caps.maxFPS,
            videoCodec: codec, hasAudio: caps.wantsAudio
        )
        return Session(negotiated: format, recorder: recorder)
    }

    private final class Session: SinkSession, @unchecked Sendable {
        let negotiated: NegotiatedFormat
        let recorder: FrameRecorder
        let inputEvents: AsyncStream<InputEvent>
        private let inputContinuation: AsyncStream<InputEvent>.Continuation

        init(negotiated: NegotiatedFormat, recorder: FrameRecorder) {
            self.negotiated = negotiated
            self.recorder = recorder
            var cont: AsyncStream<InputEvent>.Continuation!
            self.inputEvents = AsyncStream { cont = $0 }
            self.inputContinuation = cont
        }

        func send(_ frame: MediaFrame) async throws {
            await recorder.record(frame)
        }

        func teardown() async {
            inputContinuation.finish()
        }
    }
}
