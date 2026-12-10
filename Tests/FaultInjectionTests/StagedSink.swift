import CastLinkCore
import CastLinkPorts
import Foundation
import VideoFraming

/// 一条可以摆布的会话：发帧可以卡住、可以被按住再放行，可以自己报告「我断了」。
final class StagedSession: SinkSession, @unchecked Sendable {
    static let defaultFormat = NegotiatedFormat(
        width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
    /// 这条会话要的格式；`changeFormat(to:)` 之后是新的那个。
    var negotiated: NegotiatedFormat { formats.current ?? StagedSession.defaultFormat }
    /// 每读一次是一条独立的订阅：先给当前的，中途每改一次给一个，拆掉时结束。
    var formatChanges: AsyncStream<NegotiatedFormat> { formats.subscribe() }
    private let formats: StateBroadcast<NegotiatedFormat>
    let inputEvents: AsyncStream<InputEvent>
    private let input: AsyncStream<InputEvent>.Continuation
    private let closedSignal = OneShotSignal()
    private let lock = NSLock()
    private var sendsHang = false
    private var sendGate: OneShotSignal?
    private var sent = 0
    private var inFlight = 0
    private var teardowns = 0
    private var watchers = 0
    private var inputStaysOpen = false
    private var pictures = ReceivedFrames()
    private var parameterSetUnits = 0
    private var flagsSeen: [Bool] = []
    private var keyframeDimensions: [String] = []
    private var audioPackets = 0
    private var audioSeen: [Data] = []
    private var audioLanesSeen: [AudioFrame.Lane] = []
    private var teardownGate: OneShotSignal?

    init(negotiated: NegotiatedFormat = StagedSession.defaultFormat) {
        formats = StateBroadcast(initial: negotiated)
        (inputEvents, input) = AsyncStream<InputEvent>.makeStream()
    }

    /// 接收端在会话中途改了它要的格式（车机换了一档布局、观众拉了窗口）。
    func changeFormat(to format: NegotiatedFormat) { formats.send(format) }

    /// 此刻有几处在看这条会话要的格式。
    var formatWatchers: Int { formats.subscriberCount }

    var sentCount: Int { lock.withLock { sent } }
    /// 正卡在（或被按在）`send` 里的调用数。
    var stuckSends: Int { lock.withLock { inFlight } }
    var isTornDown: Bool { lock.withLock { teardowns > 0 } }
    /// 此刻有几个人在等 `closed()`。
    var closedWatchers: Int { lock.withLock { watchers } }
    /// 收到的画面，连同「解不解得出来」的判断。只含参数集的单元不算画面，另计。
    var frames: ReceivedFrames { lock.withLock { pictures } }
    var parameterSetOnlyUnits: Int { lock.withLock { parameterSetUnits } }
    /// 送来的每个画面单元上标的「是不是关键帧」，按先后（只有参数集的单元也算一个）。
    var keyframeFlags: [Bool] { lock.withLock { flagsSeen } }
    /// 收到的每个关键帧的画面尺寸（从它自带的参数集里读出来），写成 `1280x720`，按先后。
    var keyframeSizes: [String] { lock.withLock { keyframeDimensions } }
    /// 收到的声音包数。
    var audioCount: Int { lock.withLock { audioPackets } }
    /// 收到的每一包声音的内容，按先后。
    var audioPayloads: [Data] { lock.withLock { audioSeen } }
    /// 收到的每一包声音标的是哪一路，按先后。
    var audioLanes: [AudioFrame.Lane] { lock.withLock { audioLanesSeen } }

    /// 接收端要一个关键帧（车机重连上了、解码器要从头来）。
    func requestKeyframe() { input.yield(.keyframeRequest) }

    func touchDown(slot: Int) {
        input.yield(
            .touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5), pointerID: slot)))
    }

    /// 之后的发帧都卡住，直到所在任务被取消。
    func hangSends() { lock.withLock { sendsHang = true } }

    /// 之后的发帧都按住，`releaseSends()` 之后照常完成（不抛错）。
    func holdSends() { lock.withLock { sendGate = OneShotSignal() } }

    func releaseSends() {
        let gate = lock.withLock { () -> OneShotSignal? in
            defer { sendGate = nil }
            return sendGate
        }
        gate?.fire()
    }

    /// 之后拆这条会话会卡住，直到 `releaseTeardown()`（拆得慢的宿：对端不收、要等传输放弃）。
    func holdTeardown() { lock.withLock { teardownGate = OneShotSignal() } }

    func releaseTeardown() {
        let gate = lock.withLock { teardownGate }
        gate?.fire()
    }

    /// 拆会话时不结束输入流（最不配合的宿）。
    func keepInputOpenAfterTeardown() { lock.withLock { inputStaysOpen = true } }

    /// 会话自己发现对端没了。
    func reportClosed() { closedSignal.fire() }

    func send(_ frame: MediaFrame) async throws {
        if closedSignal.isFired { throw TransportError.closed }
        if lock.withLock({ sendsHang }) {
            lock.withLock { inFlight += 1 }
            _ = await OneShotSignal().wait()
            lock.withLock { inFlight -= 1 }
            throw CancellationError()
        }
        if let gate = lock.withLock({ sendGate }) {
            lock.withLock { inFlight += 1 }
            _ = await gate.wait()
            lock.withLock { inFlight -= 1 }
        }
        lock.withLock {
            sent += 1
            if case .audio(let audio) = frame {
                audioPackets += 1
                audioSeen.append(audio.payload)
                audioLanesSeen.append(audio.lane)
            }
            guard case .video(let video) = frame else { return }
            flagsSeen.append(video.keyframe)
            let units = (try? AnnexB.units(in: video.annexB)) ?? []
            let types = units.map { ($0.first ?? 0) & 0x1F }
            if !types.isEmpty, types.allSatisfy({ $0 == 7 || $0 == 8 }) {
                parameterSetUnits += 1
            } else {
                pictures.accept(video.annexB)
                if types.contains(5), let sps = units.first(where: { ($0.first ?? 0) & 0x1F == 7 }),
                    let parsed = try? H264SPS.parse(sps)
                {
                    keyframeDimensions.append("\(parsed.width)x\(parsed.height)")
                }
            }
        }
    }

    func closed() async {
        lock.withLock { watchers += 1 }
        _ = await closedSignal.wait()
        lock.withLock { watchers -= 1 }
    }

    func teardown() async {
        // 拆是不能半途而废的：不响应取消，一直等到放行。
        if let gate = lock.withLock({ teardownGate }) {
            while !gate.isFired { try? await Task.sleep(nanoseconds: 1_000_000) }
        }
        let finishInput = lock.withLock { () -> Bool in
            teardowns += 1
            return !inputStaysOpen
        }
        if finishInput { input.finish() }
        formats.finish()
    }
}

/// 一个可以摆布的接收端：每次连接按预先排好的办法来。
final class StagedSink: ProjectionSink, @unchecked Sendable {
    enum Plan {
        /// 连上。
        case succeed
        /// 卡住，直到被取消，然后抛错。
        case hang
        /// 卡住，直到被取消，然后照样交出一条会话（连上的那一刻正好被喊停）。
        case succeedOnceCancelled
        case fail(TransportError)
    }

    let id = SinkID("staged")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 30, wantsAudio: false, sendsInput: true)
    private let lock = NSLock()
    private var plans: [Plan]
    private var made: [StagedSession] = []
    private var pending = 0
    private var attempts = 0
    private let scriptedDiscovery: Bool
    private let formats: [NegotiatedFormat]
    private var watchers: [AsyncThrowingStream<PeerEvent, any Error>.Continuation] = []

    /// - Parameters:
    ///   - plans: 第 n 次连接怎么办；排完之后的都算连上。
    ///   - formats: 第 n 条会话协商出的格式（接收端重连后要的可以和上一次不一样）；不给就都是默认的那一份。
    ///   - scriptedDiscovery: 持续发现由用例经 `announce(_:)` 来驱动；不开则一上来就报出 `peer`。
    init(_ plans: [Plan] = [], formats: [NegotiatedFormat] = [], scriptedDiscovery: Bool = false) {
        self.plans = plans
        self.formats = formats
        self.scriptedDiscovery = scriptedDiscovery
    }

    var sessions: [StagedSession] { lock.withLock { made } }
    var pendingConnects: Int { lock.withLock { pending } }
    var connectAttempts: Int { lock.withLock { attempts } }
    var peer: DiscoveredPeer {
        DiscoveredPeer(id: "staged", name: "staged", sinkID: id, identity: "staged-car")
    }

    /// 发现里出一件事（上线、变化、下线），正在持续发现的各方都收到。
    func announce(_ event: PeerEvent) {
        let listening = lock.withLock { watchers }
        for watcher in listening { watcher.yield(event) }
    }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        guard scriptedDiscovery else { return PeerEvents.fixed(discover(env: env)) }
        let (stream, continuation) = AsyncThrowingStream<PeerEvent, any Error>.makeStream()
        lock.withLock { watchers.append(continuation) }
        return stream
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let peer = self.peer
        return AsyncStream { continuation in
            continuation.yield(peer)
            continuation.finish()
        }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let plan = lock.withLock { () -> Plan in
            attempts += 1
            return plans.isEmpty ? .succeed : plans.removeFirst()
        }
        switch plan {
        case .succeed:
            return makeSession()
        case .hang:
            await waitUntilCancelled()
            throw CancellationError()
        case .succeedOnceCancelled:
            await waitUntilCancelled()
            return makeSession()
        case .fail(let error):
            throw error
        }
    }

    private func makeSession() -> StagedSession {
        lock.withLock {
            // 第几条会话就用第几份格式；排的不够就沿用最后一份，一份都没排用默认的。
            let format =
                formats.isEmpty ? StagedSession.defaultFormat : formats[min(made.count, formats.count - 1)]
            let session = StagedSession(negotiated: format)
            made.append(session)
            return session
        }
    }

    private func waitUntilCancelled() async {
        lock.withLock { pending += 1 }
        _ = await OneShotSignal().wait()
        lock.withLock { pending -= 1 }
    }
}
