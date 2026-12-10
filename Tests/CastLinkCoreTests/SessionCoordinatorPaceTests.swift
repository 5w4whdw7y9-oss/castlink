import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkCore
@testable import Simulation

// MARK: 测试替身

/// 用例一帧一帧喂的内容源。
private final class FedSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("manual.pace")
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

/// 说得出（或说不出）「跟不跟得上」的会话。
private final class PacedSession: SinkSession, @unchecked Sendable {
    let negotiated = NegotiatedFormat(width: 1280, height: 720, fps: 60, videoCodec: .h264, hasAudio: false)
    let inputEvents = AsyncStream<InputEvent> { _ in }
    /// nil：说不清这回事的宿（用协议的默认实现一样的样子：一个值都不出、直接结束）。
    private let pace: StateBroadcast<SinkPace>?
    private let lock = NSLock()
    private var frames = 0
    private var tornDown = false
    private let closedSignal = OneShotSignal()

    /// 收尾时不去结束这条流：看的是编排器自己退不退订，而不是流完了它才走。
    private let leavesPaceOpenAtTeardown: Bool

    init(starting pace: SinkPace?, leavesPaceOpenAtTeardown: Bool) {
        self.pace = pace.map { StateBroadcast(initial: $0) }
        self.leavesPaceOpenAtTeardown = leavesPaceOpenAtTeardown
    }

    var sentCount: Int { lock.withLock { frames } }
    var isTornDown: Bool { lock.withLock { tornDown } }
    /// 此刻还有几处订着它的 `paceChanges`。
    var paceSubscribers: Int { pace?.subscriberCount ?? 0 }

    func say(_ next: SinkPace) { pace?.send(next) }
    /// 会话自己发现对端没了。
    func reportClosed() { closedSignal.fire() }
    func closed() async { _ = await closedSignal.wait() }

    var paceChanges: AsyncStream<SinkPace> { pace?.subscribe() ?? AsyncStream { $0.finish() } }

    func send(_ frame: MediaFrame) async throws { lock.withLock { frames += 1 } }

    func teardown() async {
        lock.withLock { tornDown = true }
        if !leavesPaceOpenAtTeardown { pace?.finish() }
    }
}

private final class PacedSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("scripted.pace")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 60, wantsAudio: false, sendsInput: false)
    static let peer = DiscoveredPeer(id: "car:10930", name: "车机", sinkID: SinkID("scripted.pace"))

    private let lock = NSLock()
    private var made: [PacedSession] = []
    /// 每条新会话一开始说的；nil 是说不清这回事的宿。
    private let starting: SinkPace?
    private let leavesPaceOpenAtTeardown: Bool

    init(starting: SinkPace? = .keepingUp, leavesPaceOpenAtTeardown: Bool = false) {
        self.starting = starting
        self.leavesPaceOpenAtTeardown = leavesPaceOpenAtTeardown
    }

    var sessions: [PacedSession] { lock.withLock { made } }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        AsyncStream { continuation in
            continuation.yield(Self.peer)
            continuation.finish()
        }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let session = PacedSession(starting: starting, leavesPaceOpenAtTeardown: leavesPaceOpenAtTeardown)
        lock.withLock { made.append(session) }
        return session
    }
}

/// 记下回调带来的值，和它们跟进度回报之间的先后。
private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [SinkPace] = []
    private var sequence: [String] = []

    func add(_ value: SinkPace) {
        lock.withLock {
            values.append(value)
            sequence.append("pace")
        }
    }

    /// 进度回报记成它的名字：`connecting`、`connected`、`streaming`、`interrupted`……
    func add(_ event: SessionEvent) {
        let name = "\(event)".prefix { $0 != "(" }
        lock.withLock { sequence.append(String(name)) }
    }

    var list: [SinkPace] { lock.withLock { values } }
    /// 「跟不上」的回报和进度回报，按到的先后。
    var order: [String] { lock.withLock { sequence } }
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

/// 接收端说它跟不上内容源出画面的速度了（`SinkSession.paceChanges`），编排器这一层：只往上报「跟不上」，
/// 「跟得上」不报；报了之后这条会话照常送；每条会话各报各的（一次投屏只认一回是上层的事）。
final class SessionCoordinatorPaceTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let source = FedSource()
        let sink: PacedSink
        let heard = Heard()
        let streams = Streams()
        let env: RuntimeEnv

        init(sink: PacedSink = PacedSink()) {
            self.sink = sink
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock))
        }

        /// - Parameter listens: false 是不给 `onPace`（看默认：不听）。
        func run(listens: Bool = true) -> Run {
            let (source, sink, env, heard) = (self.source, self.sink, self.env, self.heard)
            let streams = self.streams
            return Run {
                if listens {
                    try await SessionCoordinator().run(
                        source: source, sink: sink, peer: PacedSink.peer, env: env,
                        backoff: .milliseconds(200),
                        onEvent: {
                            heard.add($0)
                            streams.note($0)
                        }, onPace: { heard.add($0) })
                } else {
                    try await SessionCoordinator().run(
                        source: source, sink: sink, peer: PacedSink.peer, env: env,
                        backoff: .milliseconds(200), onEvent: { streams.note($0) })
                }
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

    private let slowReceiver = SinkPace.fallingBehind(why: .receiver, takenPerSecond: 43)
    private let narrowLink = SinkPace.fallingBehind(why: .link, takenPerSecond: 5)

    /// 一开始「跟得上」不报；说了「跟不上」原样往上报一次；这条会话不因此中断，帧照常送。
    func testFallingBehindIsPassedUpAndTheSessionGoesOn() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        let session = rig.sink.sessions[0]
        try await waitUntil("编排器订上了") { session.paceSubscribers == 1 }
        XCTAssertEqual(rig.heard.list, [], "「跟得上」不报")

        session.say(slowReceiver)
        try await waitUntil("报上来了") { rig.heard.list.count == 1 }
        XCTAssertEqual(rig.heard.list, [slowReceiver])

        try await rig.streamOneFrame(1)
        try await rig.streamOneFrame(2)
        XCTAssertEqual(rig.sink.sessions.count, 1, "没有重连")
        XCTAssertFalse(session.isTornDown)

        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        try await waitUntil("会话没了，订阅退掉") { session.paceSubscribers == 0 }
        XCTAssertEqual(rig.heard.list, [slowReceiver])
    }

    /// 会话建好的那一刻就已经「跟不上」（订阅时先到的当前值）：照样报。
    func testASessionThatIsAlreadyBehindWhenWatchedIsReported() async throws {
        let rig = Rig(sink: PacedSink(starting: narrowLink))
        let run = rig.run()
        try await rig.streamOneFrame(0)
        try await waitUntil("报上来了") { rig.heard.list.count == 1 }
        XCTAssertEqual(rig.heard.list, [narrowLink])
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
    }

    /// 重连出来的新会话各报各的：编排器不去重（一次投屏只认一回是上层的事）；旧会话拆掉之后它那一处订阅
    /// 退掉了——是编排器自己退的，这里的会话收尾时故意不结束那条流；旧会话之后再说什么也没人听。
    func testEachSessionOfACastReportsForItself() async throws {
        let rig = Rig(sink: PacedSink(leavesPaceOpenAtTeardown: true))
        let run = rig.run()
        try await rig.streamOneFrame(0)
        let first = rig.sink.sessions[0]
        try await waitUntil("编排器订上了") { first.paceSubscribers == 1 }
        first.say(slowReceiver)
        try await waitUntil("第一条会话的报上来了") { rig.heard.list.count == 1 }

        let timersBefore = rig.clock.pendingCount
        first.reportClosed()
        try await waitUntil("第一条会话拆掉，进入退避") {
            first.isTornDown && rig.clock.pendingCount == timersBefore + 1
        }
        XCTAssertEqual(first.paceSubscribers, 0, "收尾做完的时候旧会话的那一处订阅已经退掉了（收尾等着它）")
        first.say(narrowLink)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.streamOneFrame(1, onSession: 2)
        let second = rig.sink.sessions[1]
        try await waitUntil("编排器订上了新会话") { second.paceSubscribers == 1 }
        XCTAssertEqual(rig.heard.list, [slowReceiver], "新会话从「跟得上」算起，没说就不报")
        second.say(narrowLink)
        try await waitUntil("第二条会话的也报上来了") { rig.heard.list.count == 2 }
        XCTAssertEqual(rig.heard.list, [slowReceiver, narrowLink])

        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
    }

    /// 一条会话报的「跟不上」，要么排在它自己断线、重连的进度之前，要么（报得太晚，会话已经在收尾）不报——
    /// 不会落到重连之后去：收尾等着看它的那个任务退出。上层记帧率时看到的还是这条会话出着画面的样子。
    func testASessionsReportNeverLandsAfterItsOwnReconnect() async throws {
        for round in 0..<20 {
            let rig = Rig()
            let run = rig.run()
            try await rig.streamOneFrame(0)
            let first = rig.sink.sessions[0]
            try await waitUntil("编排器订上了") { first.paceSubscribers == 1 }
            let timersBefore = rig.clock.pendingCount
            // 说完马上断：两件事几乎同时。
            first.say(slowReceiver)
            first.reportClosed()
            try await waitUntil("第一条会话拆掉，进入退避") {
                first.isTornDown && rig.clock.pendingCount == timersBefore + 1
            }
            let atTeardown = rig.heard.list.count
            rig.clock.advance(by: .milliseconds(200))
            try await rig.streamOneFrame(1, onSession: 2)
            rig.source.finish()
            try await waitUntil("收工") { run.isFinished }

            XCTAssertEqual(rig.heard.list.count, atTeardown, "第 \(round) 轮：收尾做完之后没有再报")
            let order = rig.heard.order
            if let pace = order.firstIndex(of: "pace") {
                let interrupted = try XCTUnwrap(order.firstIndex(of: "interrupted"))
                XCTAssertLessThan(pace, interrupted, "第 \(round) 轮：\(order)")
            }
        }
    }

    /// 说不清这回事的宿（流一个值都不出、直接结束）：从不回调，投屏照常、收工照常。
    func testASinkThatSaysNothingAboutPaceNeverCallsBack() async throws {
        let rig = Rig(sink: PacedSink(starting: nil))
        let run = rig.run()
        try await rig.streamOneFrame(0)
        try await rig.streamOneFrame(1)
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertEqual(rig.heard.list, [])
    }

    /// 上层不听（不给 `onPace`）：编排器连订都不订，会话说什么都没人管。
    func testWithoutAListenerThePaceIsNotEvenWatched() async throws {
        let rig = Rig()
        let run = rig.run(listens: false)
        try await rig.streamOneFrame(0)
        let session = rig.sink.sessions[0]
        session.say(slowReceiver)
        try await rig.streamOneFrame(1)
        XCTAssertEqual(session.paceSubscribers, 0)
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertEqual(rig.heard.list, [])
    }
}
