import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkCore
@testable import Simulation

// MARK: 测试替身

/// 用例一帧一帧喂的内容源。
private final class FedSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("manual.stats")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    private let lock = NSLock()
    private var continuation: AsyncStream<MediaFrame>.Continuation?

    var isStarted: Bool { lock.withLock { continuation != nil } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { made in lock.withLock { continuation = made } }
    }

    func emit(_ index: Int) {
        let frame = VideoFrame(
            codec: .h264, annexB: SyntheticVideoSource.syntheticAnnexB(frameIndex: index),
            ptsNanos: Int64(index), keyframe: index == 0)
        _ = lock.withLock { continuation }?.yield(.video(frame))
    }

    func finish() { lock.withLock { continuation }?.finish() }
    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

/// 说得出（或说不出）实时状态的会话；说的数由用例定，收尾之后照样读得出最后的累计。
private final class CountingSession: SinkSession, @unchecked Sendable {
    let negotiated = NegotiatedFormat(width: 1280, height: 720, fps: 60, videoCodec: .h264, hasAudio: false)
    let inputEvents = AsyncStream<InputEvent> { _ in }
    private let lock = NSLock()
    private var stats: SinkLiveStats?
    private var last: SinkLiveStats?
    private var frames = 0
    private var tornDown = false
    private let closedSignal = OneShotSignal()

    init(_ stats: SinkLiveStats?) { self.stats = stats }

    var sentCount: Int { lock.withLock { frames } }
    var isTornDown: Bool { lock.withLock { tornDown } }
    var liveStats: SinkLiveStats? { lock.withLock { stats } }
    func say(_ next: SinkLiveStats?) { lock.withLock { stats = next } }
    /// 收尾的时候它的数变成这个（收尾的那一会儿又送了几幅、丢了一幅）。
    func sayAtTeardown(_ next: SinkLiveStats) { lock.withLock { last = next } }
    func reportClosed() { closedSignal.fire() }
    func closed() async { _ = await closedSignal.wait() }

    func send(_ frame: MediaFrame) async throws { lock.withLock { frames += 1 } }
    func teardown() async {
        lock.withLock {
            tornDown = true
            if let last { stats = last }
        }
    }
}

private final class CountingSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("scripted.stats")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 60, wantsAudio: false, sendsInput: false)
    static let peer = DiscoveredPeer(id: "car:10930", name: "车机", sinkID: SinkID("scripted.stats"))

    private let lock = NSLock()
    private var made: [CountingSession] = []
    /// 每条新会话一开始说的；nil 是说不出这些数的接收端。
    private let starting: SinkLiveStats?

    init(starting: SinkLiveStats? = SinkLiveStats()) { self.starting = starting }

    var sessions: [CountingSession] { lock.withLock { made } }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        AsyncStream { continuation in
            continuation.yield(Self.peer)
            continuation.finish()
        }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let session = CountingSession(starting)
        lock.withLock { made.append(session) }
        return session
    }
}

/// 一次在后台跑的 `run`：用例轮询它是否结束，结束不了是失败而不是挂住。
private final class Run: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var task: Task<Void, Never>?

    init(_ body: @escaping @Sendable () async throws -> Void) {
        task = Task { [weak self] in
            try? await body()
            self?.lock.withLock { self?.done = true }
        }
    }

    deinit { task?.cancel() }

    var isFinished: Bool { lock.withLock { done } }
}

/// 编排器报过几次「出画面」。等「第 n 条会话建好了」只数接收端那头的会话是不够的：会话一建出来就数得到，
/// 那时编排器还没轮到接着取帧——两条会话之间内容源交出来的帧是有意取出来就丢的，这当口只送一帧，它就没了
/// （快的等待下撞得到）。「出画面」报出来的时候已经在接着取了。
private final class Streams: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func note(_ event: SessionEvent) {
        guard case .streaming = event else { return }
        lock.withLock { count += 1 }
    }

    var reported: Int { lock.withLock { count } }
}

// MARK: 用例

/// 给人看的实时状态里接收端这一头的数（`SinkSession.liveStats`），编排器这一层：被问到时去读当前这条会话
/// 的；中途重连过的，把前面几条会话最后的累计加上，积压和观众数只认当前这一条的。
final class SessionCoordinatorLiveStatsTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let source = FedSource()
        let sink: CountingSink
        let coordinator = SessionCoordinator()
        let streams = Streams()
        let env: RuntimeEnv

        init(sink: CountingSink = CountingSink()) {
            self.sink = sink
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock))
        }

        func run() -> Run {
            let (source, sink, env, coordinator) = (self.source, self.sink, self.env, self.coordinator)
            let streams = self.streams
            return Run {
                try await coordinator.run(
                    source: source, sink: sink, peer: CountingSink.peer, env: env,
                    backoff: .milliseconds(200), onEvent: { streams.note($0) })
            }
        }

        /// 等第 `count` 条会话建好、编排器在它上面报了「出画面」，再把第 `frame` 帧送到它上面。
        func streamOneFrame(_ frame: Int, onSession count: Int = 1) async throws {
            try await waitUntil("源已启动") { source.isStarted }
            try await waitUntil("第 \(count) 条会话出画面") {
                sink.sessions.count == count && streams.reported == count
            }
            let before = sink.sessions[count - 1].sentCount
            source.emit(frame)
            try await waitUntil("帧送达") { sink.sessions[count - 1].sentCount == before + 1 }
        }
    }

    /// 说不出这些数的接收端（协议的默认实现）：编排器答 nil，不拿 0 充。
    func testASinkThatSaysNothingGivesNothing() async throws {
        let rig = Rig(sink: CountingSink(starting: nil))
        let run = rig.run()
        try await rig.streamOneFrame(0)
        var stats = await rig.coordinator.sinkLiveStats
        XCTAssertNil(stats)
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        stats = await rig.coordinator.sinkLiveStats
        XCTAssertNil(stats)
    }

    /// 当前这条会话说的数原样读得到；它改了，下一次问到的就是新的。
    func testTheCurrentSessionsCountsAreReadEachTimeTheyAreAsked() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        var stats = await rig.coordinator.sinkLiveStats
        XCTAssertEqual(stats, SinkLiveStats())

        let busy = SinkLiveStats(
            videoFramesSent: 10, videoFramesDropped: 2, queueClears: 1, backlog: .milliseconds(40), viewers: 3
        )
        rig.sink.sessions[0].say(busy)
        stats = await rig.coordinator.sinkLiveStats
        XCTAssertEqual(stats, busy)
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
    }

    /// 中途重连：前一条会话最后的累计留着（它收尾之后读的），新会话的接着往上加；积压和观众数只认当前这一条
    /// 的——两条会话之间没有当前的，这两样说不上。
    func testCountsCarryOverAReconnectAndTheBacklogIsTheCurrentSessions() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        let first = rig.sink.sessions[0]
        first.say(
            SinkLiveStats(
                videoFramesSent: 90, videoFramesDropped: 4, queueClears: 1, backlog: .milliseconds(80),
                viewers: 1))

        // 收尾的那一会儿它又送了几幅、丢了一幅：并进来的是收尾之后读到的最后的数。
        first.sayAtTeardown(
            SinkLiveStats(
                videoFramesSent: 100, videoFramesDropped: 5, queueClears: 2, backlog: .milliseconds(80),
                viewers: 1))
        let timersBefore = rig.clock.pendingCount
        first.reportClosed()
        try await waitUntil("第一条会话拆掉，进入退避") {
            first.isTornDown && rig.clock.pendingCount == timersBefore + 1
        }
        var stats = await rig.coordinator.sinkLiveStats
        XCTAssertEqual(
            stats, SinkLiveStats(videoFramesSent: 100, videoFramesDropped: 5, queueClears: 2),
            "两条会话之间：只有前面的累计，积压和观众数说不上")

        rig.clock.advance(by: .milliseconds(200))
        try await rig.streamOneFrame(1, onSession: 2)
        stats = await rig.coordinator.sinkLiveStats
        XCTAssertEqual(stats, SinkLiveStats(videoFramesSent: 100, videoFramesDropped: 5, queueClears: 2))
        rig.sink.sessions[1].say(
            SinkLiveStats(
                videoFramesSent: 7, videoFramesDropped: 1, queueClears: 0, backlog: .bytes(900), viewers: 2))
        stats = await rig.coordinator.sinkLiveStats
        XCTAssertEqual(
            stats,
            SinkLiveStats(
                videoFramesSent: 107, videoFramesDropped: 6, queueClears: 2, backlog: .bytes(900), viewers: 2)
        )

        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        stats = await rig.coordinator.sinkLiveStats
        XCTAssertEqual(
            stats, SinkLiveStats(videoFramesSent: 107, videoFramesDropped: 6, queueClears: 2),
            "这一趟结束了：两条会话的累计都在")
    }

    /// 同一个编排器再跑一趟：从头数，上一趟的不带过来。
    func testANewRunStartsCountingFromNothing() async throws {
        let rig = Rig()
        let first = rig.run()
        try await rig.streamOneFrame(0)
        rig.sink.sessions[0].say(SinkLiveStats(videoFramesSent: 50, videoFramesDropped: 3, queueClears: 1))
        rig.source.finish()
        try await waitUntil("头一趟收工") { first.isFinished }
        var stats = await rig.coordinator.sinkLiveStats
        XCTAssertEqual(stats?.videoFramesSent, 50)

        let again = Rig(sink: rig.sink)
        let (source, sink, env, coordinator) = (again.source, rig.sink, again.env, rig.coordinator)
        let second = Run {
            try await coordinator.run(
                source: source, sink: sink, peer: CountingSink.peer, env: env, backoff: .milliseconds(200))
        }
        try await waitUntil("第二趟的会话建好") { sink.sessions.count == 2 }
        try await waitUntil("源已启动") { source.isStarted }
        stats = await rig.coordinator.sinkLiveStats
        XCTAssertEqual(stats, SinkLiveStats(), "新的一趟：从头数")
        source.finish()
        try await waitUntil("第二趟收工") { second.isFinished }
    }
}
