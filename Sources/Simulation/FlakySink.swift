import CastLinkCore
import CastLinkPorts
import Foundation

/// 不稳定 Sink：第一条会话发 `failAfter` 帧后抛错断开，重连后的会话稳定。
/// 用于验证 `SessionCoordinator` 的断线重连与媒体续传。
public final class FlakySink: ProjectionSink, @unchecked Sendable {
    public let id = SinkID("flaky")
    public let capabilities: SinkCapabilities
    public let recorder: FrameRecorder
    private let failAfter: Int
    private let connectCount = AtomicCounter()
    private let lock = NSLock()
    private var calls: [String] = []

    /// 编排器对这个接收端做过的事，按先后：`castBegins`（一次投屏开始了）、`connect`（连一条会话）。
    public var history: [String] { lock.withLock { calls } }

    public func castBegins() { lock.withLock { calls.append("castBegins") } }

    public init(
        failAfter: Int = 3,
        recorder: FrameRecorder = FrameRecorder(),
        capabilities: SinkCapabilities = SinkCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30,
            wantsAudio: false, sendsInput: false)
    ) {
        self.failAfter = failAfter
        self.recorder = recorder
        self.capabilities = capabilities
    }

    public func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let sinkID = id
        return AsyncStream { continuation in
            continuation.yield(DiscoveredPeer(id: "flaky-1", name: "不稳定车机", sinkID: sinkID))
            continuation.finish()
        }
    }

    public func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        lock.withLock { calls.append("connect") }
        let attempt = connectCount.next()
        let limit = attempt == 1 ? failAfter : Int.max  // 仅第一条会话不稳定
        let format = NegotiatedFormat(
            width: capabilities.maxWidth, height: capabilities.maxHeight, fps: capabilities.maxFPS,
            videoCodec: capabilities.codecs.first ?? .h264, hasAudio: false)
        return Session(recorder: recorder, negotiated: format, failAfter: limit)
    }

    private final class Session: SinkSession, @unchecked Sendable {
        let negotiated: NegotiatedFormat
        let inputEvents: AsyncStream<InputEvent>
        private let inputContinuation: AsyncStream<InputEvent>.Continuation
        private let recorder: FrameRecorder
        private let failAfter: Int
        private let sent = AtomicCounter()

        init(recorder: FrameRecorder, negotiated: NegotiatedFormat, failAfter: Int) {
            self.recorder = recorder
            self.negotiated = negotiated
            self.failAfter = failAfter
            var cont: AsyncStream<InputEvent>.Continuation!
            self.inputEvents = AsyncStream { cont = $0 }
            self.inputContinuation = cont
        }

        func send(_ frame: MediaFrame) async throws {
            let n = sent.next()
            if n > failAfter { throw TransportError.closed }
            if case .video = frame { await recorder.record(frame) }
        }

        func teardown() async { inputContinuation.finish() }
    }
}
