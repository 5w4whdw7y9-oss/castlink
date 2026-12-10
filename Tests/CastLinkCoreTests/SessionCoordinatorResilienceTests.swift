import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkCore
@testable import Simulation

// MARK: 测试替身

/// 逐帧可控的源：用例调 `emit` 送一帧、`finish` 结束，并记下被注入的输入与 `stop` 次数。
private final class ManualSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("manual")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    private let lock = NSLock()
    private var continuation: AsyncStream<MediaFrame>.Continuation?
    private var injectedEvents: [InputEvent] = []
    private var stops = 0
    private let startError: (any Error)?

    init(startError: (any Error)? = nil) { self.startError = startError }

    var injected: [InputEvent] { lock.withLock { injectedEvents } }
    var stopCount: Int { lock.withLock { stops } }
    var isStarted: Bool { lock.withLock { continuation != nil } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        if let startError { throw startError }
        return AsyncStream { made in lock.withLock { continuation = made } }
    }

    func emit(_ index: Int) {
        let frame = VideoFrame(
            codec: .h264, annexB: SyntheticVideoSource.syntheticAnnexB(frameIndex: index),
            ptsNanos: Int64(index), keyframe: index == 0)
        _ = lock.withLock { continuation }?.yield(.video(frame))
    }

    func finish() { lock.withLock { continuation }?.finish() }
    func inject(_ event: InputEvent) async { lock.withLock { injectedEvents.append(event) } }
    func stop() async { lock.withLock { stops += 1 } }
}

/// 一条可脚本化的会话：记下送来的帧，可让下一次 `send` 报错。
private final class ScriptedSession: SinkSession, @unchecked Sendable {
    let negotiated = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
    let inputEvents: AsyncStream<InputEvent>
    private let inputContinuation: AsyncStream<InputEvent>.Continuation
    private let lock = NSLock()
    private var frames: [MediaFrame] = []
    private var pendingFailure: (any Error)?
    private var teardowns = 0
    private var teardownContexts: [Bool] = []
    private var teardownStarts = 0
    /// 不是 nil：`teardown()` 卡在这里，等 `releaseTeardown()`。
    private var heldTeardowns: [CheckedContinuation<Void, Never>]?
    private var stuckError: (any Error)?
    private var inFlight = 0
    private let closedSignal = OneShotSignal()
    let receiverHasMicrophone: Bool?

    init(receiverHasMicrophone: Bool? = nil) {
        var made: AsyncStream<InputEvent>.Continuation!
        inputEvents = AsyncStream { made = $0 }
        inputContinuation = made
        self.receiverHasMicrophone = receiverHasMicrophone
    }

    /// 会话自己发现对端没了（没有任何一帧在发）。
    func reportClosed() { closedSignal.fire() }
    func closed() async { _ = await closedSignal.wait() }

    private var endedForGood: (any Error)?
    var terminalFailure: (any Error)? { lock.withLock { endedForGood } }
    /// 这条会话到此为止，而且接收端说了为什么不必再连（`SinkSession.terminalFailure`）。
    func endForGood(with reason: any Error) {
        lock.withLock { endedForGood = reason }
        closedSignal.fire()
    }

    var sentCount: Int { lock.withLock { frames.count } }
    var isTornDown: Bool { lock.withLock { teardowns > 0 } }
    /// 每次 `teardown()` 被调用时，所在的任务是不是已经被取消。
    var tornDownInCancelledTask: [Bool] { lock.withLock { teardownContexts } }
    /// `teardown()` 被调用过几次（不管拆没拆完）。
    var teardownsStarted: Int { lock.withLock { teardownStarts } }

    /// 让拆会话拆得慢：之后的 `teardown()` 卡住（不理会取消），直到 `releaseTeardown()`。
    func holdTeardown() { lock.withLock { heldTeardowns = [] } }

    func releaseTeardown() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { heldTeardowns = nil }
            return heldTeardowns ?? []
        }
        waiting.forEach { $0.resume() }
    }
    /// 正卡在 `send` 里的调用数。
    var sendsInFlight: Int { lock.withLock { inFlight } }

    /// 之后的 `send` 都卡住（连接写不动），直到所在任务被取消才返回，并抛这个错。
    /// 真连接上，一个字节都没写出去的抛取消，写了一半的抛 `closed`。
    func hangSends(thenThrow error: any Error = CancellationError()) {
        lock.withLock { stuckError = error }
    }

    func failNextSend(with error: any Error = TransportError.closed) {
        lock.withLock { pendingFailure = error }
    }

    func send(_ frame: MediaFrame) async throws {
        let stuck: (any Error)? = lock.withLock {
            if stuckError != nil { inFlight += 1 }
            return stuckError
        }
        if let stuck {
            // 只在所在任务被取消时返回。
            _ = await OneShotSignal().wait()
            lock.withLock { inFlight -= 1 }
            throw stuck
        }
        let failure: (any Error)? = lock.withLock {
            defer { pendingFailure = nil }
            if pendingFailure == nil { frames.append(frame) }
            return pendingFailure
        }
        if let failure { throw failure }
    }

    func teardown() async {
        let cancelled = Task.isCancelled
        lock.withLock {
            teardownStarts += 1
            teardownContexts.append(cancelled)
        }
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let held = lock.withLock { () -> Bool in
                guard heldTeardowns != nil else { return false }
                heldTeardowns?.append(waiter)
                return true
            }
            if !held { waiter.resume() }
        }
        lock.withLock { teardowns += 1 }
        inputContinuation.finish()
    }
}

/// 可脚本化的 Sink：记下每次连接的对端，可让接下来的若干次连接失败。
private final class ScriptedSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("scripted")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 30, wantsAudio: false, sendsInput: false)
    static let peer = DiscoveredPeer(
        id: "car:10930", name: "车机", sinkID: SinkID("scripted"), identity: "HU-1")

    private let lock = NSLock()
    private var connectFailures: [any Error] = []
    private var attempts: [DiscoveredPeer] = []
    private var made: [ScriptedSession] = []
    /// 不是 nil：`connect` 卡在这里（不理会取消），等 `releaseConnects()`。
    private var heldConnects: [CheckedContinuation<Void, Never>]?
    private var microphone: Bool?
    private var hanging = false
    private var heldFailure: (any Error)?
    private var onCastBegins: (@Sendable () -> Void)?
    private var cancelledWhileConnecting = 0
    private var begun = 0

    /// 「这一次投屏开始了」被说过几次。
    var castsBegun: Int { lock.withLock { begun } }
    func castBegins() {
        let work = lock.withLock { () -> (@Sendable () -> Void)? in
            begun += 1
            return onCastBegins
        }
        work?()
    }
    /// 用例指挥：被说「这一次投屏开始了」的那一下当场做这件事（紧接着编排器就要去首连）。
    func whenCastBegins(_ work: @escaping @Sendable () -> Void) { lock.withLock { onCastBegins = work } }

    /// 握手很慢的车机：之后的 `connect` 一直不返回，所在任务被取消才以取消收场（真连接就是这样）。
    func hangConnects(_ hang: Bool = true) { lock.withLock { hanging = hang } }

    /// 卡着的连接放行，但都以这个错误失败（连到一半网没了）。
    func releaseConnects(throwing error: any Error) {
        lock.withLock { heldFailure = error }
        releaseConnects()
    }

    /// 之后建好的会话上，接收端说自己有没有麦克风；nil 是不说。
    func sayMicrophone(_ has: Bool?) { lock.withLock { microphone = has } }

    /// 让连接连得慢、而且不理会取消：之后的 `connect` 卡住，直到 `releaseConnects()`，然后照常连成。
    func holdConnects() { lock.withLock { heldConnects = [] } }
    /// 正卡在 `connect` 里的调用数。
    var connectsHeld: Int { lock.withLock { heldConnects?.count ?? 0 } }
    /// `connect` 所在的任务被叫过几次取消（卡着的那种不理会，照旧等放行）。
    var connectsToldToCancel: Int { lock.withLock { cancelledWhileConnecting } }

    func releaseConnects() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { heldConnects = nil }
            return heldConnects ?? []
        }
        waiting.forEach { $0.resume() }
    }

    private var endingForNewSessions: (any Error)?
    /// 之后建好的会话一建出来就已经到此为止，接收端说的原因是这个（`SinkSession.terminalFailure`）。
    func endSessionsForGoodAsTheyAreMade(with reason: any Error) {
        lock.withLock { endingForNewSessions = reason }
    }

    /// 每次 `connect` 被调用时的对端（含失败的那些）。
    var connectAttempts: [DiscoveredPeer] { lock.withLock { attempts } }
    /// 成功建起的会话，按先后。
    var sessions: [ScriptedSession] { lock.withLock { made } }

    func failNextConnects(_ count: Int, with error: any Error = TransportError.refused) {
        lock.withLock { connectFailures.append(contentsOf: Array(repeating: error, count: count)) }
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        AsyncStream { continuation in
            continuation.yield(Self.peer)
            continuation.finish()
        }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let failure: (any Error)? = lock.withLock {
            attempts.append(peer)
            return connectFailures.isEmpty ? nil : connectFailures.removeFirst()
        }
        if let failure { throw failure }
        if lock.withLock({ hanging }) {
            _ = await OneShotSignal().wait()
            throw CancellationError()
        }
        var wasHeld = false
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let held = lock.withLock { () -> Bool in
                    guard heldConnects != nil else { return false }
                    heldConnects?.append(waiter)
                    return true
                }
                wasHeld = held
                if !held { waiter.resume() }
            }
        } onCancel: {
            // 不理会取消（照旧等放行），只记下被叫过取消。
            lock.withLock { cancelledWhileConnecting += 1 }
        }
        if wasHeld, let failure = lock.withLock({ heldFailure }) { throw failure }
        let session = ScriptedSession(receiverHasMicrophone: lock.withLock { microphone })
        let ending = lock.withLock { () -> (any Error)? in
            made.append(session)
            return endingForNewSessions
        }
        if let ending { session.endForGood(with: ending) }
        return session
    }
}

/// 一道闸：`pass()` 卡住（不理会取消），直到 `open()`。
private final class Turnstile: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    var waiting: Int { lock.withLock { waiters.count } }

    func pass() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let through = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiters.append(waiter)
                return false
            }
            if through { waiter.resume() }
        }
    }

    func open() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }
}

/// `stop()` 不结束帧流的内容源：流什么时候被消费方放开，只能从它的终止回调得知。
private final class LingeringSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("lingering")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 30, providesAudio: false)
    private let lock = NSLock()
    private var continuation: AsyncStream<MediaFrame>.Continuation?
    private var pullCount = 0
    private var terminationCount = 0

    var pulls: Int { lock.withLock { pullCount } }
    var terminations: Int { lock.withLock { terminationCount } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        var made: AsyncStream<MediaFrame>.Continuation!
        let inner = AsyncStream<MediaFrame> { made = $0 }
        made.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.terminationCount += 1 }
        }
        lock.withLock { continuation = made }
        var iterator = inner.makeAsyncIterator()
        return AsyncStream(
            unfolding: { [self] in
                lock.withLock { pullCount += 1 }
                return await iterator.next()
            },
            onCancel: { made.finish() })
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

/// 把编排器回报的事件记成文字，方便整串比较。
private final class EventTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var events: [String] { lock.withLock { lines } }

    func record(_ event: SessionEvent) {
        let line: String
        switch event {
        case .connecting(let peer, let attempt): line = "connecting \(peer.id) #\(attempt)"
        case .connected: line = "connected"
        case .streaming: line = "streaming"
        case .interrupted(let error): line = "interrupted \(error)"
        case .waitingForLink: line = "waitingForLink"
        }
        lock.withLock { lines.append(line) }
    }

    /// 事件之外的回报也排进同一串里（好比先后）。
    func note(_ line: String) { lock.withLock { lines.append(line) } }
}

/// 编排器报某一声的那一刻，记录里已经有哪些主题（用例在回报的回调里存一次）。
private final class TopicsNotedWhenTold: @unchecked Sendable {
    private let lock = NSLock()
    private var noted: [String]?

    var topics: [String]? { lock.withLock { noted } }
    func set(_ topics: [String]) { lock.withLock { if noted == nil { noted = topics } } }
}

/// 一次在后台跑的 `run`：用例轮询它是否结束，结束不了是失败而不是挂住。
private final class Run: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var failure: (any Error)?
    private var task: Task<Void, Never>?

    init(_ body: @escaping @Sendable () async throws -> Void) {
        task = Task { [weak self] in
            do {
                try await body()
                self?.finish(nil)
            } catch {
                self?.finish(error)
            }
        }
    }

    deinit { task?.cancel() }

    var isFinished: Bool { lock.withLock { done } }
    var error: (any Error)? { lock.withLock { failure } }
    func cancel() { task?.cancel() }

    private func finish(_ error: (any Error)?) {
        lock.withLock {
            done = true
            failure = error
        }
    }
}

/// 拿着一次 `run` 的把手：用例先把钩子挂上、再起 `run`，钩子里要取消的就是它。
private final class RunHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var run: Run?

    func set(_ run: Run) { lock.withLock { self.run = run } }
    func cancel() { lock.withLock { run }?.cancel() }

    /// 钩子可能跑在把手交到之前（`run` 一起来就走到钩子那一步的）：等把手交到了再取消。
    func cancelOnceSet() {
        let deadline = Date().addingTimeInterval(5)
        while lock.withLock({ run }) == nil, Date() < deadline { usleep(200) }
        cancel()
    }
}

/// 编排器来订连通性事件的那一下要插的一脚：用例挂上，下一次有人来订时做一回（订阅还没交出去）。
final class WhenTheLinkIsSubscribedTo: @unchecked Sendable {
    private let lock = NSLock()
    private var hook: (@Sendable () -> Void)?
    private var hooksRun = 0
    private var count = 0

    /// 到现在一共被订过几回（会话里看链路的那个监听一回，每次等网络一回）。
    var subscriptions: Int { lock.withLock { count } }
    /// 钩子跑过几回（用例拿它确认那一脚真的插进去了）。
    var timesTheHookRan: Int { lock.withLock { hooksRun } }

    func next(_ hook: @escaping @Sendable () -> Void) { lock.withLock { self.hook = hook } }

    fileprivate func subscribed() {
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { self.hook = nil }
            count += 1
            if self.hook != nil { hooksRun += 1 }
            return self.hook
        }
        hook?()
    }
}

/// 「此刻本地网络在不在」，用例拨（nil 是说不出来）。
final class PresentNow: @unchecked Sendable {
    private let lock = NSLock()
    private var present: Bool?

    init(_ present: Bool?) { self.present = present }
    var value: Bool? { lock.withLock { present } }
    func set(_ present: Bool?) { lock.withLock { self.present = present } }
}

/// 包着仿真的连通性监听：稳过的读数照里面那个，另外答得出「此刻在不在」，也可以说「不在了最慢多久报断」。
private struct MonitorThatSeesTheLinkNow: ConnectivityMonitor {
    let inner: VirtualConnectivityMonitor
    let presentNow: PresentNow
    var reportsDownWithin: TimeSpan?

    var events: AsyncStream<LinkConnectivity> { inner.events }
    func current() -> LinkConnectivity { inner.current() }
    func isPresentNow() -> Bool? { presentNow.value }
}

/// 包着仿真的连通性监听：有人来订事件的那一下先做用例交代的事，再把订阅给他。
private struct MonitorWithAHookOnSubscribing: ConnectivityMonitor {
    let inner: VirtualConnectivityMonitor
    let subscribing: WhenTheLinkIsSubscribedTo

    var events: AsyncStream<LinkConnectivity> {
        subscribing.subscribed()
        return inner.events
    }
    func current() -> LinkConnectivity { inner.current() }
}

// MARK: 用例

/// 编排器的进度回报与重连韧性：重连时连不上要接着试、额度只算连续失败、重连前换回对端的当前地址、
/// 退避可封顶翻倍、喊停立刻生效。
final class SessionCoordinatorResilienceTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let monitor: VirtualConnectivityMonitor?
        let source: ManualSource
        let sink = ScriptedSink()
        let trace = EventTrace()
        let notes = RecordingNotes()
        let env: RuntimeEnv

        /// - Parameters:
        ///   - sharing: 与另一次投屏共用同一个连通性监听（App 里它只有一个）。
        ///   - presentNow: 给了它，连通性监听就答得出「此刻在不在」（`isPresentNow`），答的是它此刻的值。
        ///   - reportsDownWithin: 那个监听说的「不在了最慢多久报断」；nil 是说不出。只在给了 `presentNow` 时用。
        ///   - subscribing: 给了它，有人来订连通性事件的那一下用例可以插一脚。
        init(
            link: LinkConnectivity? = nil, source: ManualSource = ManualSource(),
            sharing shared: VirtualConnectivityMonitor? = nil, presentNow: PresentNow? = nil,
            reportsDownWithin: TimeSpan? = nil, subscribing: WhenTheLinkIsSubscribedTo? = nil
        ) {
            monitor = shared ?? link.map { VirtualConnectivityMonitor(initial: $0) }
            self.source = source
            var connectivity: (any ConnectivityMonitor)? = monitor
            if let monitor, let presentNow {
                connectivity = MonitorThatSeesTheLinkNow(
                    inner: monitor, presentNow: presentNow, reportsDownWithin: reportsDownWithin)
            }
            if let monitor, let subscribing {
                connectivity = MonitorWithAHookOnSubscribing(inner: monitor, subscribing: subscribing)
            }
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                connectivity: connectivity, notes: notes)
        }

        func run(
            maxReconnects: Int = 3, backoff: TimeSpan = .milliseconds(200), maxBackoff: TimeSpan? = nil,
            stableAfter: TimeSpan = .seconds(10),
            resolvePeer: (@Sendable (DiscoveredPeer) async -> DiscoveredPeer)? = nil,
            locatePeer: (@Sendable (DiscoveredPeer) async -> DiscoveredPeer?)? = nil,
            keepReconnecting: (@Sendable (any Error) -> Bool)? = nil,
            coordinator: SessionCoordinator = SessionCoordinator()
        ) -> Run {
            let (source, sink, env, trace) = (self.source, self.sink, self.env, self.trace)
            return Run {
                try await coordinator.run(
                    source: source, sink: sink, peer: ScriptedSink.peer, env: env,
                    maxReconnects: maxReconnects, backoff: backoff, maxBackoff: maxBackoff,
                    stableAfter: stableAfter, resolvePeer: resolvePeer, locatePeer: locatePeer,
                    keepReconnecting: keepReconnecting,
                    onEvent: { trace.record($0) },
                    onReceiverMicrophone: { trace.note("microphone \($0)") })
            }
        }

        /// 等首连完成、源已启动，并送出第一帧。
        func streamFirstFrame() async throws {
            try await waitUntil("源已启动") { source.isStarted }
            source.emit(0)
            try await waitUntil("第一帧送达") { sink.sessions.first?.sentCount == 1 }
        }

        /// 等第 `count` 条会话建好，**而且编排器已经在它上面报了「出画面」**。
        ///
        /// 只等会话数是不够的：会话在宿那头一建出来就数得到，那时 `connect` 还没返回给编排器——
        /// 「已连上」「出画面」两笔、这条会话的起始时刻，都是之后才记的。接下来要比事件序列、
        /// 要拨钟让这条会话「站稳」的，等的是这个。**接下来要往它上面送帧的也是**：编排器接着取帧
        /// 之前，内容源交出来的帧是有意取出来就丢的（两条会话之间不攒）——只送一帧的话它就没了，
        /// 用例干等到超时（快的等待下撞得到）。
        func waitUntilStreaming(
            onSession count: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            try await waitUntil(what, file: file, line: line) {
                sink.sessions.count == count && trace.events.filter { $0 == "streaming" }.count == count
            }
        }

        /// 让当前会话在下一帧上断掉，并等编排器进入退避。
        func breakSession(_ index: Int, frame: Int) async throws {
            let timersBefore = clock.pendingCount
            sink.sessions[index].failNextSend()
            source.emit(frame)
            try await waitUntil("会话 \(index) 断开后进入退避") {
                sink.sessions[index].isTornDown && clock.pendingCount == timersBefore + 1
            }
        }
    }

    func testReportsProgressOnTheHappyPath() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        rig.source.emit(1)
        rig.source.finish()
        try await waitUntil("源结束后编排器收工") { run.isFinished }

        XCTAssertNil(run.error)
        XCTAssertEqual(rig.trace.events, ["connecting car:10930 #0", "connected", "streaming"])
        XCTAssertEqual(rig.sink.sessions.count, 1)
        XCTAssertEqual(rig.sink.sessions[0].sentCount, 2)
        XCTAssertTrue(rig.sink.sessions[0].isTornDown)
        XCTAssertEqual(rig.source.stopCount, 1)
    }

    func testInterruptedSessionIsReportedAndReconnected() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "退避期间不重连")

        rig.clock.advance(by: .milliseconds(200))
        try await rig.waitUntilStreaming(onSession: 2, "重连成功")
        try await waitUntil("重连后向源要关键帧") { rig.source.injected == [.keyframeRequest] }
        rig.source.emit(2)
        try await waitUntil("新会话收到后续帧") { rig.sink.sessions[1].sentCount == 1 }

        XCTAssertEqual(
            rig.trace.events,
            [
                "connecting car:10930 #0", "connected", "streaming",
                "interrupted closed",
                "connecting car:10930 #1", "connected", "streaming",
            ])
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertNil(run.error)
    }

    // MARK: 一帧正卡在发送里

    /// 一帧卡在发送里（连接写不动），这时会话自己判定对端没了：在途的发送被打断，马上报中断、重连，
    /// 不等那条连接自己判停滞。源的流留给下一条会话。
    func testASessionReportedClosedInterruptsTheSendInFlight() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        let first = rig.sink.sessions[0]
        first.hangSends()
        rig.source.emit(1)
        try await waitUntil("第二帧卡在发送里") { first.sendsInFlight == 1 }
        let timersBefore = rig.clock.pendingCount

        first.reportClosed()
        try await waitUntil("在途的发送被打断，会话拆掉，进入退避") {
            first.isTornDown && rig.clock.pendingCount == timersBefore + 1
        }
        XCTAssertEqual(first.sendsInFlight, 0)
        XCTAssertEqual(rig.trace.events.last, "interrupted closed", "报的是会话断了，不是「发送被取消」")

        rig.clock.advance(by: .milliseconds(200))
        try await rig.waitUntilStreaming(onSession: 2, "重连成功")
        rig.source.emit(2)
        try await waitUntil("源的流还在：下一帧进新会话") { rig.sink.sessions[1].sentCount == 1 }
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertNil(run.error)
    }

    /// 一帧卡在发送里，这时热点掉线：在途的发送被打断，马上转去等热点。掉线不算失败——
    /// 哪怕那次发送被打断时抛的是「连接已断」。
    func testLinkLossInterruptsTheSendInFlightWithoutCountingAsAFailure() async throws {
        for stuckError: any Error in [CancellationError(), TransportError.closed] {
            let rig = Rig(link: .up)
            // 额度是 0：算成一次失败的话，投屏当场结束。
            let run = rig.run(maxReconnects: 0)
            try await rig.streamFirstFrame()
            let first = rig.sink.sessions[0]
            first.hangSends(thenThrow: stuckError)
            rig.source.emit(1)
            try await waitUntil("第二帧卡在发送里") { first.sendsInFlight == 1 }

            rig.monitor?.set(.down)
            try await waitUntil("转去等热点（发送被打断时抛 \(stuckError)）") {
                rig.trace.events.last == "waitingForLink" || run.isFinished
            }
            XCTAssertFalse(run.isFinished, "掉线不算失败（发送被打断时抛 \(stuckError)）")
            XCTAssertTrue(first.isTornDown)
            XCTAssertEqual(first.sendsInFlight, 0)

            rig.monitor?.set(.up)
            try await rig.waitUntilStreaming(onSession: 2, "热点恢复后重连")
            XCTAssertEqual(
                rig.trace.events,
                [
                    "connecting car:10930 #0", "connected", "streaming",
                    "waitingForLink",
                    "connecting car:10930 #0", "connected", "streaming",
                ])
            rig.source.emit(2)
            try await waitUntil("源的流还在：下一帧进新会话") { rig.sink.sessions[1].sentCount == 1 }
            rig.source.finish()
            try await waitUntil("收工") { run.isFinished }
            XCTAssertNil(run.error)
        }
    }

    /// 一帧卡在发送里，这时喊停：发送被打断，投屏结束，不留会话。
    func testStopInterruptsTheSendInFlight() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        let first = rig.sink.sessions[0]
        first.hangSends()
        rig.source.emit(1)
        try await waitUntil("第二帧卡在发送里") { first.sendsInFlight == 1 }

        run.cancel()
        try await waitUntil("喊停后收工") { run.isFinished }
        XCTAssertTrue(run.error is CancellationError)
        XCTAssertTrue(first.isTornDown)
        XCTAssertEqual(first.sendsInFlight, 0)
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "喊停之后不重连")
        XCTAssertEqual(rig.source.stopCount, 1)
    }

    /// 拆会话一律在已取消的任务里做：告别消息写得动就发，写不动不等（传输端口保证被取消的任务里
    /// 卡住的写很快放手）。会话自己断、源结束、源起不来，三种退出都是。
    func testEverySessionIsTornDownInACancelledTask() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.waitUntilStreaming(onSession: 2, "重连成功")
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertEqual(rig.sink.sessions.map(\.tornDownInCancelledTask), [[true], [true]])

        struct Boom: Error {}
        let failing = Rig(source: ManualSource(startError: Boom()))
        let failed = failing.run()
        try await waitUntil("源起不来，收工") { failed.isFinished }
        XCTAssertEqual(failing.sink.sessions.map(\.tornDownInCancelledTask), [[true]])
    }

    /// 上一条会话没拆完，不重连，`run` 也不返回：端口、连接还占着的时候去连下一条，会撞上自己。
    func testNeitherReconnectNorReturnHappensBeforeTheOldSessionIsTornDown() async throws {
        // 会话自己断了、要重连的时候。
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        let first = rig.sink.sessions[0]
        first.holdTeardown()
        first.failNextSend()
        rig.source.emit(1)
        try await waitUntil("开始拆第一条会话") { first.teardownsStarted == 1 }
        rig.clock.advance(by: .seconds(5))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "第一条还没拆完，不该去连下一条")
        XCTAssertEqual(rig.trace.events.last, "streaming", "还没拆完，也还没报中断")
        first.releaseTeardown()
        try await waitUntil("拆完了才报中断、进入退避") {
            rig.trace.events.last == "interrupted closed" && rig.clock.pendingCount == 1
        }
        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("然后才重连") { rig.sink.sessions.count == 2 }

        // 喊停的时候。
        let second = rig.sink.sessions[1]
        second.holdTeardown()
        run.cancel()
        try await waitUntil("开始拆第二条会话") { second.teardownsStarted == 1 }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(run.isFinished, "第二条还没拆完，run 不该返回")
        second.releaseTeardown()
        try await waitUntil("拆完了才返回") { run.isFinished }
        XCTAssertTrue(second.isTornDown)
    }

    /// 重连过之后喊停，等下一帧的那一下照样马上结束——哪怕内容源的 `stop()` 不结束帧流。
    /// （上一条会话留下的「它中断过」的记录，不能被当成这一条会话的。）
    func testStopAfterAReconnectStillEndsTheWaitForTheNextFrame() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.waitUntilStreaming(onSession: 2, "重连成功")
        rig.source.emit(2)
        try await waitUntil("新会话在送帧，然后等下一帧") { rig.sink.sessions[1].sentCount == 1 }

        run.cancel()
        try await waitUntil("喊停后收工") { run.isFinished }
        XCTAssertTrue(rig.sink.sessions[1].isTornDown)
        XCTAssertEqual(rig.sink.connectAttempts.count, 2, "喊停之后不重连")
    }

    /// 热点掉过一次、重连上之后，新会话里的发送失败照样算失败（要退避、要计数）。
    /// （上一条会话「因为掉线而中断」的记录，不能让这一条会话的失败也被当成掉线。）
    func testAFailureInTheSessionAfterALinkDropStillCountsAsAFailure() async throws {
        let rig = Rig(link: .up)
        let run = rig.run(maxReconnects: 0)
        try await rig.streamFirstFrame()
        rig.monitor?.set(.down)
        try await waitUntil("掉线：转去等热点") { rig.trace.events.last == "waitingForLink" }
        rig.monitor?.set(.up)
        try await rig.waitUntilStreaming(onSession: 2, "热点恢复后重连")
        XCTAssertFalse(run.isFinished, "掉线不算失败")

        rig.sink.sessions[1].failNextSend()
        rig.source.emit(1)
        // 额度是 0：这次失败要是被算上，投屏就此结束并带出原因；被当成掉线的话会不声不响地又连一次。
        try await waitUntil("新会话里的失败被算上") { run.isFinished || rig.sink.sessions.count == 3 }
        XCTAssertTrue(run.isFinished, "发送失败被当成了掉线，又连了一次")
        XCTAssertEqual(run.error as? TransportError, .closed)
        XCTAssertEqual(rig.sink.connectAttempts.count, 2)
    }

    /// 上一条的加压版。拆会话用的任务是先起、后取消的；它要是一起来就动手，就可能抢在被取消之前——
    /// 单跑一遍几乎撞不上（限核满载连跑时出过一次）。这里几路同时反复走「源起不来、当场拆会话」这条
    /// 最短的路；编排器不先等到任务确实被取消的话，2400 次里实测有几十到两百次抢在了前头。
    func testTeardownNeverStartsBeforeItsTaskIsCancelled() async throws {
        struct Boom: Error {}
        var early = 0
        await withTaskGroup(of: Int.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    var early = 0
                    for _ in 0..<400 {
                        let rig = Rig(source: ManualSource(startError: Boom()))
                        try? await SessionCoordinator().run(
                            source: rig.source, sink: rig.sink, peer: ScriptedSink.peer, env: rig.env)
                        if rig.sink.sessions.first?.tornDownInCancelledTask != [true] { early += 1 }
                    }
                    return early
                }
            }
            for await count in group { early += count }
        }
        XCTAssertEqual(early, 0, "2400 次里有 \(early) 次，拆会话的任务还没被取消就动手了")
    }

    /// 车机重启热点时，头几次重连会被拒：要接着试，而不是整个会话就此结束。
    func testReconnectThatFailsIsRetried() async throws {
        let rig = Rig()
        let run = rig.run(maxReconnects: 3)
        try await rig.streamFirstFrame()
        rig.sink.failNextConnects(2)
        try await rig.breakSession(0, frame: 1)

        for attempt in 2...4 {
            rig.clock.advance(by: .milliseconds(200))
            try await waitUntil("第 \(attempt) 次连接已尝试") { rig.sink.connectAttempts.count == attempt }
            if attempt < 4 {
                try await waitUntil("被拒后再次进入退避") { rig.clock.pendingCount == 1 }
            }
        }
        try await rig.waitUntilStreaming(onSession: 2, "第三次重连成功")
        XCTAssertFalse(run.isFinished)
        XCTAssertEqual(
            Array(rig.trace.events.dropFirst(3)),
            [
                "interrupted closed", "connecting car:10930 #1",
                "interrupted refused", "connecting car:10930 #2",
                "interrupted refused", "connecting car:10930 #3",
                "connected", "streaming",
            ])
        run.cancel()
    }

    /// 接收端自己要求停下（亿连车机发「请手机停止服务」）：会话到此为止，编排器不重连——再去邀请等于把它刚
    /// 退出的投屏又拉回来——把 `ReceiverAskedToStop` 原样抛出去，内容源停掉。重连的额度还剩着也不用。
    func testASessionTheReceiverAskedToStopIsNotReconnected() async throws {
        let rig = Rig()
        let run = rig.run(maxReconnects: 3)
        try await rig.streamFirstFrame()
        rig.sink.sessions[0].endForGood(with: ReceiverAskedToStop())
        try await waitUntil("这一次投屏到此为止") { run.isFinished }

        XCTAssertTrue(run.error is ReceiverAskedToStop, "抛出来的是：\(String(describing: run.error))")
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "没有再去连")
        XCTAssertEqual(rig.clock.pendingCount, 0, "也没有挂重连前的退避")
        XCTAssertTrue(rig.sink.sessions[0].isTornDown)
        XCTAssertEqual(rig.source.stopCount, 1)
        XCTAssertEqual(rig.notes.notes(about: "session.stopped").map { $0["by"] }, ["receiver"])
        XCTAssertEqual(rig.notes.notes(about: "session.rejected").count, 0, "不记成「被拒」")
        XCTAssertEqual(rig.notes.notes(about: "session.interrupted").count, 0)
    }

    /// 掉线之后重连，握手途中接收端要求停下（`connect` 抛出 `ReceiverAskedToStop`）：不算一次失败接着试，
    /// 当场到此为止。
    func testAStopRequestWhileReconnectingEndsTheCastInsteadOfBeingRetried() async throws {
        let rig = Rig()
        let run = rig.run(maxReconnects: 3)
        try await rig.streamFirstFrame()
        rig.sink.failNextConnects(1, with: ReceiverAskedToStop())
        try await rig.breakSession(0, frame: 1)
        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("这一次投屏到此为止") { run.isFinished }

        XCTAssertTrue(run.error is ReceiverAskedToStop, "抛出来的是：\(String(describing: run.error))")
        XCTAssertEqual(rig.sink.connectAttempts.count, 2, "首连 1 次 + 重连 1 次，之后不再试")
        XCTAssertEqual(rig.clock.pendingCount, 0, "没有再挂退避")
        XCTAssertEqual(rig.source.stopCount, 1)
        XCTAssertEqual(
            rig.notes.notes(about: "session.stopped").map { "\($0["by"] ?? "") \($0["during"] ?? "")" },
            ["receiver reconnect"])
    }

    /// 头一次连接的握手途中接收端要求停下（`connect` 抛出 `ReceiverAskedToStop`），而那一刻正赶上「不算数的
    /// 重来」的三种时候之一——网刚没了还没报出来、网断着、接收端正被叫歇着：照样当场到此为止，不等一等再去连
    /// （车机换别的连接时发这一句，和网正在变本来就容易凑在一起）。
    func testAStopRequestDuringTheFirstConnectIsNotTakenForAnUncountedRetry() async throws {
        // 一、此刻不在、还没报断。
        do {
            let rig = Rig(link: .up, presentNow: PresentNow(false))
            rig.sink.failNextConnects(1, with: ReceiverAskedToStop())
            let run = rig.run()
            try await waitUntil("网刚没了：收工") { run.isFinished }
            XCTAssertTrue(run.error is ReceiverAskedToStop, "抛出来的是：\(String(describing: run.error))")
            XCTAssertEqual(rig.sink.connectAttempts.count, 1)
            XCTAssertEqual(rig.notes.notes(about: "session.first_connect.held").count, 0, "没当成重来")
            XCTAssertEqual(
                rig.notes.notes(about: "session.stopped").map { "\($0["by"] ?? "") \($0["during"] ?? "")" },
                ["receiver connect"])
        }
        // 二、连不成的那一刻网已经报断了。
        do {
            let rig = Rig(link: .up)
            let monitor = try XCTUnwrap(rig.monitor)
            rig.sink.whenCastBegins { monitor.set(.down) }
            rig.sink.failNextConnects(1, with: ReceiverAskedToStop())
            let run = rig.run()
            try await waitUntil("网断着：收工") { run.isFinished }
            XCTAssertTrue(run.error is ReceiverAskedToStop, "抛出来的是：\(String(describing: run.error))")
            XCTAssertEqual(rig.sink.connectAttempts.count, 1)
            XCTAssertEqual(rig.notes.notes(about: "session.first_connect.held").count, 0)
        }
        // 三、连不成的那一刻接收端正被叫歇着。先等这次连接真的连到半路，再叫歇着，然后让它以「接收端要求停下」
        // 收场——叫歇着要是赶在连接发起之前（比如在「投屏开始了」那一下就叫），编排器照设计根本不去连、等放行，
        // 那是另一回事，这里要看的那一句就走不到了。
        do {
            let rig = Rig()
            let coordinator = SessionCoordinator()
            rig.sink.holdConnects()
            let run = rig.run(coordinator: coordinator)
            try await waitUntil("首连卡在半路") { rig.sink.connectsHeld == 1 }
            coordinator.suspendSink()
            rig.sink.releaseConnects(throwing: ReceiverAskedToStop())
            try await waitUntil("正被叫歇着：收工") { run.isFinished }
            XCTAssertTrue(run.error is ReceiverAskedToStop, "抛出来的是：\(String(describing: run.error))")
            XCTAssertEqual(rig.sink.connectAttempts.count, 1)
            XCTAssertEqual(rig.notes.notes(about: "session.first_connect.held").count, 0)
        }
    }

    /// 头一次连接连成的那一下正好被叫歇着，这条会话当场收掉——收掉的时候它已经记了「接收端要求停的」：不是
    /// 「歇一会儿再连」，这一次投屏到此为止。
    func testASessionTornDownForAHoldThatWasAlreadyAskedToStopEndsTheCast() async throws {
        let rig = Rig()
        let coordinator = SessionCoordinator()
        rig.sink.holdConnects()
        let run = rig.run(coordinator: coordinator)
        try await waitUntil("头一次连在半路") { rig.sink.connectsHeld == 1 }
        coordinator.suspendSink()
        rig.sink.endSessionsForGoodAsTheyAreMade(with: ReceiverAskedToStop())
        rig.sink.releaseConnects()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertTrue(run.error is ReceiverAskedToStop, "抛出来的是：\(String(describing: run.error))")
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "没有等放行再连")
        XCTAssertEqual(rig.sink.sessions.map(\.isTornDown), [true])
        XCTAssertEqual(rig.notes.notes(about: "session.first_connect.held").count, 0)
    }

    func testGivesUpWhenReconnectKeepsFailing() async throws {
        let rig = Rig()
        let run = rig.run(maxReconnects: 2)
        try await rig.streamFirstFrame()
        rig.sink.failNextConnects(10, with: TransportError.timedOut)
        try await rig.breakSession(0, frame: 1)

        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("第一次重连被拒、再次退避") {
            rig.sink.connectAttempts.count == 2 && rig.clock.pendingCount == 1
        }
        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("额度用尽后放弃") { run.isFinished }

        XCTAssertEqual(run.error as? TransportError, .timedOut, "抛出的是最后一次失败的原因")
        XCTAssertEqual(rig.sink.connectAttempts.count, 3, "首连 1 次 + 重连 2 次")
        XCTAssertEqual(rig.source.stopCount, 1)
        XCTAssertEqual(rig.clock.pendingCount, 0)
    }

    /// 车机换了地址：重连前问一下对端现在在哪。
    /// 重连额度用尽、编排器自己退出时，内容源的帧流得知消费方走了——即使这个源的 `stop()` 并不结束它的流。
    func testGivingUpReleasesTheSourceStreamEvenIfStopDoesNotFinishIt() async throws {
        let source = LingeringSource()
        let rig = Rig()
        let (sink, env) = (rig.sink, rig.env)
        let run = Run {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: ScriptedSink.peer, env: env, maxReconnects: 0)
        }
        try await waitUntil("开始推流、已经去要帧") { sink.sessions.count == 1 && source.pulls == 1 }
        // 画面静止时会话断了：这时有一次取帧还在途。
        sink.sessions[0].reportClosed()
        try await waitUntil("额度用尽后收工") { run.isFinished }
        XCTAssertNotNil(run.error)
        try await waitUntil("源的流得知消费方走了") { source.terminations == 1 }
    }

    func testReconnectUsesTheResolvedPeer() async throws {
        let rig = Rig()
        let moved = DiscoveredPeer(
            id: "192.168.43.91:10930", name: "车机", sinkID: rig.sink.id, identity: "HU-1")
        let run = rig.run(resolvePeer: { original in
            original.identity == "HU-1" ? moved : original
        })
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)
        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("重连成功") { rig.sink.sessions.count == 2 }

        XCTAssertEqual(rig.sink.connectAttempts.map(\.id), ["car:10930", "192.168.43.91:10930"])
        XCTAssertTrue(rig.trace.events.contains("connecting 192.168.43.91:10930 #1"))
        run.cancel()
    }

    /// 重连的那一次连接不理会取消、喊停之后照样连成了：这条会话用不上——当场拆掉，不报「连上了」「出画面」
    /// （界面会闪回「正在投屏」），也不为它向内容源要关键帧（手机要为此重建一次编码器）。首连那一段一直是
    /// 这样，重连这一段漏了。
    func testAReconnectThatCompletesAfterTheStopIsTornDownWithoutBeingReported() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)
        rig.sink.holdConnects()
        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("重连的那一次连接卡在半路") { rig.sink.connectsHeld == 1 }
        let before = rig.trace.events

        run.cancel()
        rig.sink.releaseConnects()
        try await waitUntil("喊停之后收工") { run.isFinished }

        XCTAssertTrue(run.error is CancellationError)
        XCTAssertEqual(rig.sink.sessions.count, 2, "那一次连接照样连成了")
        XCTAssertTrue(rig.sink.sessions[1].isTornDown, "用不上的会话当场拆掉")
        XCTAssertEqual(rig.sink.sessions[1].sentCount, 0)
        XCTAssertEqual(rig.trace.events, before, "喊停之后不再报「连上了」「出画面」")
        XCTAssertFalse(rig.source.injected.contains(.keyframeRequest), "不为用不上的会话要关键帧")
        XCTAssertEqual(rig.source.stopCount, 1)
    }

    /// 重连之前问接收端现在的地址，问的工夫里被喊停：不报「正在连接」，不去连这一次。
    func testAStopWhileThePeerIsBeingResolvedDoesNotConnectAgain() async throws {
        let rig = Rig()
        let turnstile = Turnstile()
        let run = rig.run(resolvePeer: { original in
            await turnstile.pass()
            return original
        })
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)
        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("重连之前在问地址") { turnstile.waiting == 1 }
        let before = rig.trace.events

        run.cancel()
        turnstile.open()
        try await waitUntil("喊停之后收工") { run.isFinished }

        XCTAssertTrue(run.error is CancellationError)
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "喊停之后没有再去连接收端")
        XCTAssertEqual(rig.trace.events, before, "也没有再报「正在连接」")
        XCTAssertEqual(rig.source.stopCount, 1)
    }

    /// 接收端有没有麦克风是它自己在会话上说的：每建好一条会话、它说得出的时候回报一次，排在那条会话的
    /// 「连上了」前面；说不出的那一条不回报。
    func testWhatTheReceiverSaysAboutItsMicrophoneIsReportedForEachSessionThatSays() async throws {
        let rig = Rig()
        rig.sink.sayMicrophone(false)
        let run = rig.run()
        try await rig.streamFirstFrame()
        XCTAssertEqual(
            rig.trace.events, ["connecting car:10930 #0", "microphone false", "connected", "streaming"])

        // 重连出来的会话没说：不回报。
        rig.sink.sayMicrophone(nil)
        try await rig.breakSession(0, frame: 1)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.waitUntilStreaming(onSession: 2, "第一次重连成功")
        XCTAssertEqual(rig.trace.events.filter { $0.hasPrefix("microphone") }, ["microphone false"])

        // 再重连，这回说有：回报，还是排在「连上了」前面。
        rig.sink.sayMicrophone(true)
        try await rig.breakSession(1, frame: 2)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.waitUntilStreaming(onSession: 3, "第二次重连成功")
        XCTAssertEqual(
            Array(rig.trace.events.suffix(4)),
            ["connecting car:10930 #2", "microphone true", "connected", "streaming"])
        run.cancel()
    }

    /// 重连的那一次连接还在握手（慢、连不上要等到超时），内容源自己结束了（手机挂断了车载界面）：这次连接当场
    /// 收掉、这一次投屏当场收场，不白等连接超时（实车上白等过 5–10 秒）。
    func testASourceThatEndsWhileAReconnectIsInFlightEndsTheRunWithoutWaitingForTheConnect() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)
        rig.sink.hangConnects()
        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("重连的那一次连接在半路") { rig.sink.connectAttempts.count == 2 }

        rig.source.finish()
        try await waitUntil("内容源结束了：当场收工") { run.isFinished }
        XCTAssertNil(run.error, "内容源自己结束的：不是失败")
        XCTAssertEqual(rig.sink.connectAttempts.count, 2, "没有再去连")
        XCTAssertEqual(rig.sink.sessions.count, 1, "握到一半的那一次没连成")
        XCTAssertEqual(rig.notes.notes(about: "session.source_ended").first?["during"], "reconnect")
        XCTAssertEqual(rig.source.stopCount, 1)
    }

    /// 同上，可那一次连接不理会取消、照样连成了：那条会话用不上，收掉，不报「连上了」。
    func testAReconnectThatCompletesAfterTheSourceEndedIsTornDown() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)
        rig.sink.holdConnects()
        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("重连的那一次连接卡在半路") { rig.sink.connectsHeld == 1 }
        let before = rig.trace.events

        rig.source.finish()
        // 等编排器看到内容源结束了（它当场去叫那一次连接取消）再放行：放行在前的话，那一次连接是在内容源
        // 结束之前连成的，照常报「连上了」——那是另一种先后。
        try await waitUntil("内容源结束了：那一次连接被叫了取消") { rig.sink.connectsToldToCancel == 1 }
        rig.sink.releaseConnects()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertNil(run.error)
        XCTAssertEqual(rig.sink.sessions.count, 2)
        XCTAssertTrue(rig.sink.sessions[1].isTornDown)
        XCTAssertEqual(rig.trace.events, before, "没报「连上了」")
    }

    // MARK: 首连也受「歇着」和断网管

    private func held(_ rig: Rig) -> [String] {
        rig.notes.notes(about: "session.first_connect.held").map { "\($0["why"] ?? "?") n=\($0["n"] ?? "?")" }
    }

    /// 实车冷连握手要 5 秒，内容源在这半路叫手机重新连一次 Wi‑Fi：首连当场收掉，等放行再连——不算失败、
    /// 不计重连额度，「这一次投屏开始了」只说一次。原来首连不看门闩，网一断连接抛错，整次投屏就失败了。
    func testSuspendingDuringTheFirstConnectCancelsItAndConnectsAgainAfterResume() async throws {
        let rig = Rig()
        let coordinator = SessionCoordinator()
        rig.sink.hangConnects()
        let run = rig.run(coordinator: coordinator)
        try await waitUntil("首连在半路") { rig.sink.connectAttempts.count == 1 }

        coordinator.suspendSink()
        try await waitUntil("首连收掉了，在等放行") { rig.trace.events.last == "waitingForLink" }
        XCTAssertFalse(run.isFinished, "不是失败：这一次投屏还在")
        XCTAssertEqual(held(rig), ["suspended n=1"])
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "放行之前不去连")

        rig.sink.hangConnects(false)
        coordinator.resumeSink()
        try await rig.streamFirstFrame()
        XCTAssertEqual(
            rig.trace.events,
            [
                "connecting car:10930 #0", "waitingForLink", "connecting car:10930 #0", "connected",
                "streaming",
            ],
            "重来的这一次还是「首连」，不算重连")
        XCTAssertTrue(rig.notes.notes(about: "session.interrupted").isEmpty, "不计重连额度")
        XCTAssertEqual(rig.sink.castsBegun, 1, "「这一次投屏开始了」只说一次")
        run.cancel()
    }

    /// 被叫歇着的那一下首连正好连成了（接收端的连接不理会取消）：这条会话用不上——趁网还在正常告别，不报
    /// 「连上了」；放行之后重新连。
    func testAFirstConnectThatCompletesWhileBeingSuspendedIsTornDownAndRedone() async throws {
        let rig = Rig()
        let coordinator = SessionCoordinator()
        rig.sink.holdConnects()
        let run = rig.run(coordinator: coordinator)
        try await waitUntil("首连卡在半路") { rig.sink.connectsHeld == 1 }
        coordinator.suspendSink()
        rig.sink.releaseConnects()
        try await waitUntil("连成的那一条被收掉了，在等放行") {
            rig.sink.sessions.first?.isTornDown == true && rig.trace.events.last == "waitingForLink"
        }
        XCTAssertEqual(rig.trace.events, ["connecting car:10930 #0", "waitingForLink"], "没报「连上了」")

        coordinator.resumeSink()
        try await waitUntil("重新连上，源起来了") { rig.sink.sessions.count == 2 && rig.source.isStarted }
        rig.source.emit(0)
        try await waitUntil("第一帧送达新的那一条") { rig.sink.sessions[1].sentCount == 1 }
        XCTAssertEqual(rig.sink.sessions[0].sentCount, 0)
        XCTAssertEqual(held(rig), ["suspended n=1"])
        run.cancel()
    }

    /// 「在等网络」是先记、后报的：收到这一声的那一刻，`link.waiting` 那一笔已经在了。倒过来的话，看到状态就去
    /// 找那一笔的人会读早——控制器那一层有一条用例这样数过，挤着跑偶尔数到 0。
    func testItIsNotedThatTheCastWaitsForTheLinkBeforeAnyoneIsToldSo() async throws {
        let rig = Rig(link: .down)
        let told = TopicsNotedWhenTold()
        let (source, sink, env, notes) = (rig.source, rig.sink, rig.env, rig.notes)
        let run = Run {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: ScriptedSink.peer, env: env,
                onEvent: { event in
                    if case .waitingForLink = event { told.set(notes.topics) }
                })
        }
        try await waitUntil("报了在等网络") { told.topics != nil }
        XCTAssertEqual(told.topics, ["link.waiting"], "报的那一刻这一笔已经记下了")
        run.cancel()
        try await waitUntil("收工") { run.isFinished }
    }

    /// 正要去首连的那一刻被喊停：这一次一下都不去连（接收端不该收到一次邀请）。连接放在跟着取消走的任务组
    /// 里；另起一个任务去连的话它不跟着，会先去连一下才被叫停。
    func testACancelThatLandsJustBeforeTheFirstConnectMeansTheReceiverIsNeverContacted() async throws {
        let rig = Rig(link: .down)
        let handle = RunHandle()
        rig.sink.whenCastBegins { handle.cancel() }
        let run = rig.run()
        handle.set(run)
        try await waitUntil("首连前在等链路") { rig.notes.topics == ["link.waiting"] }

        rig.monitor?.set(.up)
        try await waitUntil("收工") { run.isFinished }
        XCTAssertTrue(run.error is CancellationError, "\(String(describing: run.error))")
        XCTAssertEqual(rig.sink.castsBegun, 1, "前提——走到了要去首连的那一步")
        XCTAssertEqual(rig.sink.connectAttempts.count, 0, "一下都没去连")
        XCTAssertFalse(rig.source.isStarted)
    }

    /// 等网络好去首连，刚要等上的那一下被喊停，网络紧跟着回来：不记「网络回来了」，也不去连。
    ///
    /// 摆法：编排器来订连通性事件的那一下（等网络的头一步），钩子里先取消、再把网络拨通——它订到手的头一个
    /// 读数就是「通」，而它这时已经被取消了。记 `link.restored` 的只该是没被取消的：读记录的人和工具把
    /// 「收场之后的 `link.restored`」当成「取消晚了」的记号（控制器那一层的三条用例也看这一笔）。
    func testAWaitBeforeTheFirstConnectCancelledJustAsTheLinkReturnsDoesNotSayTheLinkCameBack() async throws {
        let subscribing = WhenTheLinkIsSubscribedTo()
        let rig = Rig(link: .down, subscribing: subscribing)
        let monitor = try XCTUnwrap(rig.monitor)
        let handle = RunHandle()
        subscribing.next {
            handle.cancelOnceSet()
            monitor.set(.up)
        }
        let run = rig.run()
        handle.set(run)

        try await waitUntil("收工") { run.isFinished }
        XCTAssertTrue(run.error is CancellationError, "\(String(describing: run.error))")
        XCTAssertEqual(subscribing.timesTheHookRan, 1, "前提——取消和「网络回来」都落在它来订事件的那一下")
        XCTAssertEqual(rig.notes.topics, ["link.waiting"], "被取消了的不记「网络回来了」")
        XCTAssertEqual(rig.sink.connectAttempts.count, 0, "一下都没去连")
    }

    /// 出过画面之后断了网、转去等网络好重连，刚要等上的那一下被喊停，网络紧跟着回来：同样不记、不再去连。
    /// （重连前的这一处等不设时限，和首连前那一处是两句代码。）
    func testAWaitBeforeAReconnectCancelledJustAsTheLinkReturnsDoesNotSayTheLinkCameBack() async throws {
        let subscribing = WhenTheLinkIsSubscribedTo()
        let rig = Rig(link: .up, subscribing: subscribing)
        let monitor = try XCTUnwrap(rig.monitor)
        let run = rig.run()
        try await rig.streamFirstFrame()
        try await waitUntil("会话里看链路的那个监听订上了") { subscribing.subscriptions == 1 }
        subscribing.next {
            run.cancel()
            monitor.set(.up)
        }

        monitor.set(.down)
        try await waitUntil("收工") { run.isFinished }
        XCTAssertEqual(subscribing.timesTheHookRan, 1, "前提——取消和「网络回来」都落在它来订事件的那一下")
        XCTAssertEqual(subscribing.subscriptions, 2, "前提——那一下是转去等网络时订的")
        XCTAssertEqual(rig.notes.topics, ["link.lost", "link.waiting"], "被取消了的不记「网络回来了」")
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "没有再去连")
    }

    /// 首连连不成的那一刻网正断着（没人来得及叫歇着）：同样不算失败，等网回来再连。
    func testAFirstConnectThatFailsWhileTheLinkIsDownWaitsForTheLinkAndConnectsAgain() async throws {
        let rig = Rig(link: .up)
        let monitor = try XCTUnwrap(rig.monitor)
        rig.sink.holdConnects()
        let run = rig.run()
        try await waitUntil("首连卡在半路") { rig.sink.connectsHeld == 1 }
        monitor.set(.down)
        rig.sink.releaseConnects(throwing: TransportError.closed)
        try await waitUntil("在等网络回来") { rig.trace.events.last == "waitingForLink" }
        XCTAssertFalse(run.isFinished)
        XCTAssertEqual(held(rig), ["link n=1"])

        monitor.set(.up)
        try await rig.streamFirstFrame()
        XCTAssertEqual(rig.sink.connectAttempts.count, 2)
        XCTAssertTrue(rig.notes.notes(about: "session.interrupted").isEmpty)
        run.cancel()
    }

    /// 首连连不成的那一刻本地网络其实已经没了，只是还没报断（要持续 2.5 秒才报）：当场问一句「此刻在不在」，
    /// 不在就不算失败——等它报断，再等网回来，再连（原来这 2.5 秒里连不成的照普通失败收场，
    /// 还会让这台车机之后不自动连）。
    func testAFirstConnectThatFailsJustAfterTheLinkWentAwayWaitsForItToBeReportedAndComeBack() async throws {
        let present = PresentNow(true)
        let rig = Rig(link: .up, presentNow: present)
        let monitor = try XCTUnwrap(rig.monitor)
        rig.sink.holdConnects()
        let run = rig.run()
        try await waitUntil("首连卡在半路") { rig.sink.connectsHeld == 1 }

        // 网没了；稳过的读数还是通。
        present.set(false)
        let (notes, clock) = (rig.notes, rig.clock)
        let timersBefore = clock.scheduledCount
        rig.sink.releaseConnects(throwing: TransportError.closed)
        try await waitUntil("记成因为网断着") { notes.notes(about: "session.first_connect.held").count == 1 }
        XCTAssertEqual(held(rig), ["link n=1"])
        // 还没报断的这一阵不去连：一眼一眼地等（每一眼挂一个闹钟；等它挂上了再拨）。
        for look in 1...4 {
            try await waitUntil("第 \(look) 眼挂上了") { clock.scheduledCount >= timersBefore + look }
            clock.advance(by: .milliseconds(250))
        }
        try await waitUntil("第 5 眼挂上了") { clock.scheduledCount >= timersBefore + 5 }
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "读数还是通，可网不在：不去连")
        XCTAssertFalse(run.isFinished)

        // 报断了：照「等网络」走。网回来再连，这回连成。
        monitor.set(.down)
        clock.advance(by: .milliseconds(250))
        try await waitUntil("在等网络回来") { rig.trace.events.last == "waitingForLink" }
        present.set(true)
        monitor.set(.up)
        try await rig.streamFirstFrame()
        XCTAssertEqual(rig.sink.connectAttempts.count, 2)
        XCTAssertTrue(rig.notes.notes(about: "session.interrupted").isEmpty)
        XCTAssertNil(run.error)
        run.cancel()
    }

    /// 同上，可网只是闪了一下（没到报断的那一阵就回来了）：回来的那一眼就再连。
    func testAFirstConnectThatFailsDuringABlipConnectsAgainOnceTheLinkIsBack() async throws {
        let present = PresentNow(true)
        let rig = Rig(link: .up, presentNow: present)
        rig.sink.holdConnects()
        let run = rig.run()
        try await waitUntil("首连卡在半路") { rig.sink.connectsHeld == 1 }
        present.set(false)
        let (notes, clock) = (rig.notes, rig.clock)
        let timersBefore = clock.scheduledCount
        rig.sink.releaseConnects(throwing: TransportError.closed)
        try await waitUntil("记成因为网断着") { notes.notes(about: "session.first_connect.held").count == 1 }
        try await waitUntil("头一眼挂上了") { clock.scheduledCount >= timersBefore + 1 }
        XCTAssertEqual(rig.sink.connectAttempts.count, 1)

        present.set(true)
        clock.advance(by: .milliseconds(250))
        try await rig.streamFirstFrame()
        XCTAssertEqual(rig.sink.connectAttempts.count, 2)
        XCTAssertFalse(rig.trace.events.contains("waitingForLink"), "从头到尾没报过断")
        run.cancel()
    }

    /// 一直答「不在」、读数却一直不报断（不该有，万一）：不陪着等下去，过了上限照样往下走、再连。上限是监听
    /// 说的「最慢多久报断」加余量——这里监听说 2 秒，上限 2.5 秒：2.25 秒还在等，满 2.5 秒不等了。
    func testWaitingForTheLinkToBeReportedDownIsCappedAtWhatTheMonitorSaysPlusAMargin() async throws {
        let present = PresentNow(true)
        let rig = Rig(link: .up, presentNow: present, reportsDownWithin: .seconds(2))
        rig.sink.holdConnects()
        let run = rig.run()
        try await waitUntil("首连卡在半路") { rig.sink.connectsHeld == 1 }
        present.set(false)
        let (notes, clock) = (rig.notes, rig.clock)
        let timersBefore = clock.scheduledCount
        rig.sink.releaseConnects(throwing: TransportError.closed)
        try await waitUntil("记成因为网断着") { notes.notes(about: "session.first_connect.held").count == 1 }
        for look in 1...9 {
            try await waitUntil("第 \(look) 眼挂上了") { clock.scheduledCount >= timersBefore + look }
            clock.advance(by: .milliseconds(250))
        }
        try await waitUntil("第 10 眼挂上了") { clock.scheduledCount >= timersBefore + 10 }
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "2.25 秒：还在等")

        clock.advance(by: .milliseconds(250))
        try await rig.streamFirstFrame()
        XCTAssertEqual(rig.sink.connectAttempts.count, 2, "满 2.5 秒：不等了，再连")
        XCTAssertEqual(held(rig), ["link n=1"])
        run.cancel()
    }

    /// 等「报断」的那一圈里进程被系统冻住了几秒（钟的读数一口气跳过了上限），醒来的那一刻监听还没来得及
    /// 报断：这一圈只算过了一眼，接着看——不当成「等不到报断」出去再连一次。下一眼监听报了断，照「等网络」走，
    /// 网回来再连。按钟的读数相减算的话，醒来那一下就出去了，接收端白被连一回、白用一次不算数的重来。
    func testAClockThatJumpsPastTheCapWhileWaitingForTheReportCountsAsOneLookOnly() async throws {
        let present = PresentNow(true)
        let rig = Rig(link: .up, presentNow: present, reportsDownWithin: .seconds(2))
        let monitor = try XCTUnwrap(rig.monitor)
        rig.sink.holdConnects()
        let run = rig.run()
        try await waitUntil("首连卡在半路") { rig.sink.connectsHeld == 1 }
        present.set(false)
        let (notes, clock) = (rig.notes, rig.clock)
        let timersBefore = clock.scheduledCount
        rig.sink.releaseConnects(throwing: TransportError.closed)
        try await waitUntil("头一眼挂上了") { clock.scheduledCount >= timersBefore + 1 }

        // 冻了十秒才醒（钟的读数一步跳到醒来的时刻，过了期的闹钟这时才响）：读数早过了 2.5 秒的上限，监听
        // 这一刻还没报断。
        clock.suspendAndWake(for: .seconds(10))
        try await waitUntil("接着看：第二眼挂上了") { clock.scheduledCount >= timersBefore + 2 }
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "只算过了一眼：不出去再连")
        XCTAssertEqual(notes.notes(about: "link.waiting").count, 0)

        // 下一眼之前监听报了断：照「等网络」走；网回来，再连。
        monitor.set(.down)
        clock.advance(by: .milliseconds(250))
        try await waitUntil("在等网络回来") { rig.trace.events.last == "waitingForLink" }
        XCTAssertEqual(rig.sink.connectAttempts.count, 1)
        present.set(true)
        monitor.set(.up)
        try await rig.streamFirstFrame()
        XCTAssertEqual(rig.sink.connectAttempts.count, 2)
        XCTAssertEqual(held(rig), ["link n=1"])
        run.cancel()
    }

    /// 上限怎么来的：监听答得出「最慢多久报断」就在它上面加余量，答不出用写明来历的那个数。余量不小于
    /// 「多久看一眼读数」——报断的那一刻到这里看见，最多晚这么多。
    func testTheCapFollowsTheMonitorAndFallsBackWhenItCannotSay() {
        let margin = SessionCoordinator.absenceSettleMargin
        XCTAssertEqual(margin, .milliseconds(500))
        XCTAssertGreaterThanOrEqual(margin, SessionCoordinator.absenceLookEvery)
        func monitor(saying within: TimeSpan?) -> any ConnectivityMonitor {
            MonitorThatSeesTheLinkNow(
                inner: VirtualConnectivityMonitor(initial: .up), presentNow: PresentNow(false),
                reportsDownWithin: within)
        }
        func cap(_ within: TimeSpan?) -> TimeSpan {
            SessionCoordinator.absenceSettleLimit(for: monitor(saying: within))
        }
        XCTAssertEqual(cap(.seconds(2)), .milliseconds(2500))
        XCTAssertEqual(cap(.seconds(9)), .milliseconds(9500))
        XCTAssertEqual(SessionCoordinator.absenceReportFallback, .milliseconds(3500))
        XCTAssertEqual(cap(nil), .seconds(4))
    }

    /// 和真的监听对一下（App 里用的就是它，默认的策略）：上限盖得住它最慢的那一种报断，还多出「看一眼」的
    /// 间隔。谁以后把监听调慢了（多久自己看一次、没了持续多久才报），上限跟着走；这条钉的是「跟着走」没断，
    /// 以及答不出时退回的那个数没有比真的监听短。
    func testTheCapCoversTheSlowestReportOfTheRealLinkMonitor() throws {
        let monitor = LocalLinkMonitor(addresses: VirtualLocalAddresses(), clock: VirtualClock())
        defer { monitor.stop() }
        let slowest = try XCTUnwrap(monitor.reportsDownWithin, "默认的策略说得出最慢多久报断")
        let cap = SessionCoordinator.absenceSettleLimit(for: monitor)
        XCTAssertGreaterThanOrEqual(cap.nanos, slowest.nanos + SessionCoordinator.absenceLookEvery.nanos)
        XCTAssertGreaterThanOrEqual(SessionCoordinator.absenceReportFallback, slowest, "答不出时退回的数不比它短")
    }

    /// 问得出来、答的是「在」：网没问题，就是连不上——照旧当场以它的错误收场。
    func testAFirstConnectThatFailsWhileTheLinkIsPresentIsStillThrown() async throws {
        let rig = Rig(link: .up, presentNow: PresentNow(true))
        rig.sink.failNextConnects(1, with: TransportError.closed)
        let run = rig.run()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertEqual(run.error as? TransportError, .closed)
        XCTAssertEqual(held(rig), [])
    }

    /// 网好好的、也没人叫歇着，就是连不上：照旧当场以它的错误收场（`testFirstConnectFailureIsThrownAsIs`
    /// 钉着）。这里钉上限：不算数的重来最多两次，第三次又被叫歇着就不陪着等了。
    func testOnlyTwoUncountedRetriesOfTheFirstConnect() async throws {
        XCTAssertEqual(SessionCoordinator.heldFirstConnectRetries, 2)
        let rig = Rig()
        let coordinator = SessionCoordinator()
        rig.sink.hangConnects()
        let run = rig.run(coordinator: coordinator)
        for attempt in 1...2 {
            try await waitUntil("第 \(attempt) 次连在半路") { rig.sink.connectAttempts.count == attempt }
            coordinator.suspendSink()
            let notes = rig.notes
            try await waitUntil("第 \(attempt) 次收掉了") {
                notes.notes(about: "session.first_connect.held").count == attempt
            }
            coordinator.resumeSink()
        }
        try await waitUntil("第 3 次连在半路") { rig.sink.connectAttempts.count == 3 }
        coordinator.suspendSink()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertTrue(run.error is SessionCoordinator.HeldTooOften)
        XCTAssertEqual(held(rig), ["suspended n=1", "suspended n=2"])
        XCTAssertFalse(rig.source.isStarted)
    }

    // MARK: 开投时给的是暂定的接收端（`locatePeer`）

    private static let located = DiscoveredPeer(
        id: "192.168.43.1:10930", name: "车机", sinkID: SinkID("scripted"), identity: "HU-1")

    /// 首连之前问上层「真正要连的是哪一台」：连的、报的都是它答出来的那一台；之后重连找的也是它，不是开投时
    /// 暂定的那一台。
    func testAProvisionalPeerIsReplacedByTheLocatedOneBeforeTheFirstConnect() async throws {
        let rig = Rig()
        let asked = EventTrace()
        let run = rig.run(
            resolvePeer: { current in
                asked.note("resolve \(current.id)")
                return current
            },
            locatePeer: { provisional in
                asked.note("locate \(provisional.id)")
                return Self.located
            })
        try await rig.streamFirstFrame()
        XCTAssertEqual(rig.sink.connectAttempts.map(\.id), ["192.168.43.1:10930"])
        XCTAssertEqual(rig.trace.events, ["connecting 192.168.43.1:10930 #0", "connected", "streaming"])
        XCTAssertEqual(asked.events, ["locate car:10930"], "首连之前问一次，给的是开投时那一台")

        try await rig.breakSession(0, frame: 1)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.waitUntilStreaming(onSession: 2, "重连成功")
        XCTAssertEqual(asked.events, ["locate car:10930", "resolve 192.168.43.1:10930"], "重连找的是找到的那一台")
        XCTAssertEqual(rig.sink.connectAttempts.map(\.id), ["192.168.43.1:10930", "192.168.43.1:10930"])
        run.cancel()
    }

    /// 没找到：这一次到此为止，说得出原因；一次都没去连，内容源也没被启动。
    func testAPeerThatCannotBeLocatedEndsTheRunWithoutConnecting() async throws {
        let rig = Rig()
        let run = rig.run(locatePeer: { _ in nil })
        try await waitUntil("收工") { run.isFinished }
        XCTAssertTrue(run.error is SessionCoordinator.PeerNotLocated)
        XCTAssertEqual(rig.sink.connectAttempts.count, 0)
        XCTAssertEqual(rig.trace.events, [], "没报过「正在连接」")
        XCTAssertFalse(rig.source.isStarted)
    }

    /// 先等网络、再找：网络没来的时候不问（那时候问，找到的只能是旧网络里的东西）。
    func testThePeerIsOnlyLocatedOnceTheLinkIsUp() async throws {
        let rig = Rig(link: .down)
        let asked = EventTrace()
        let run = rig.run(locatePeer: { _ in
            asked.note("locate")
            return Self.located
        })
        let monitor = try XCTUnwrap(rig.monitor)
        try await waitUntil("在等网络") { rig.trace.events == ["waitingForLink"] && monitor.subscriberCount == 1 }
        XCTAssertEqual(asked.events, [])

        monitor.set(.up)
        try await rig.streamFirstFrame()
        XCTAssertEqual(asked.events, ["locate"])
        XCTAssertEqual(rig.sink.connectAttempts.map(\.id), ["192.168.43.1:10930"])
        run.cancel()
    }

    /// 找的工夫里被喊停：不去连，哪怕随后找到了。
    func testAStopWhileThePeerIsBeingLocatedDoesNotConnect() async throws {
        let rig = Rig()
        let turnstile = Turnstile()
        let run = rig.run(locatePeer: { _ in
            await turnstile.pass()
            return Self.located
        })
        try await waitUntil("在找接收端") { turnstile.waiting == 1 }
        run.cancel()
        turnstile.open()
        try await waitUntil("喊停之后收工") { run.isFinished }
        XCTAssertTrue(run.error is CancellationError)
        XCTAssertEqual(rig.sink.connectAttempts.count, 0)
        XCTAssertEqual(rig.trace.events, [])
    }

    /// 额度只算连续失败：一条会话活过 `stableAfter`，之前的失败就不再累计。
    func testFailuresBeforeAStableSessionDoNotCount() async throws {
        let rig = Rig()
        let run = rig.run(maxReconnects: 1, stableAfter: .seconds(10))
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)
        rig.clock.advance(by: .milliseconds(200))
        // 会话的起始时刻要在拨钟之前记下：拨早了，这 11 秒就不算在它头上。
        try await rig.waitUntilStreaming(onSession: 2, "第一次重连成功")

        rig.clock.advance(by: .seconds(11))
        try await rig.breakSession(1, frame: 2)
        XCTAssertFalse(run.isFinished, "上一条会话站稳过，这次失败重新从 1 数起")
        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("第二次重连成功") { rig.sink.sessions.count == 3 }
        XCTAssertEqual(rig.trace.events.filter { $0 == "connecting car:10930 #1" }.count, 2)
        run.cancel()
    }

    /// 对照：会话没站稳就又断，失败累计，超过额度即放弃。「站稳」从每条会话自己建起的时刻算起。
    func testFailuresInQuickSuccessionAddUp() async throws {
        let rig = Rig()
        let run = rig.run(maxReconnects: 1, stableAfter: .seconds(10))
        try await rig.streamFirstFrame()
        rig.clock.advance(by: .seconds(9))
        try await rig.breakSession(0, frame: 1)
        rig.clock.advance(by: .milliseconds(200))
        // 等到编排器在第二条会话上报了「出画面」：会话数一到就拨钟、送帧的话，这条会话的起始时刻可能还没记，
        // 那一帧也可能落在「两条会话之间」被丢掉（快的等待下撞得到）。
        try await rig.waitUntilStreaming(onSession: 2, "第一次重连成功")

        // 第二条会话只活了 2 秒（离首连已过 11 秒，但那不算数）。
        rig.clock.advance(by: .seconds(2))
        rig.sink.sessions[1].failNextSend()
        rig.source.emit(2)
        try await waitUntil("第二次失败超过额度，放弃") { run.isFinished }
        XCTAssertEqual(run.error as? TransportError, .closed)
        XCTAssertEqual(rig.sink.sessions.count, 2)
    }

    func testBackoffDoublesUpToTheCap() {
        let base = TimeSpan.milliseconds(250)
        let cap = TimeSpan.seconds(5)
        let delays = (1...8).map { SessionCoordinator.delay(base, cap: cap, failures: $0).nanos / 1_000_000 }
        XCTAssertEqual(delays, [250, 500, 1000, 2000, 4000, 5000, 5000, 5000])
        XCTAssertEqual(SessionCoordinator.delay(base, cap: nil, failures: 7), base, "不设上限时每次等一样久")
        XCTAssertEqual(SessionCoordinator.delay(base, cap: cap, failures: 0), base)
        XCTAssertEqual(SessionCoordinator.delay(base, cap: cap, failures: 500), cap, "次数再多也不溢出")
        XCTAssertEqual(
            SessionCoordinator.delay(.seconds(4_000_000_000), cap: .seconds(8_000_000_000), failures: 3)
                .nanos,
            8_000_000_000 * 1_000_000_000, "乘出界时取上限")
    }

    func testBackoffGrowthIsAppliedBetweenAttempts() async throws {
        let rig = Rig()
        let run = rig.run(maxReconnects: 5, backoff: .milliseconds(100), maxBackoff: .milliseconds(250))
        try await rig.streamFirstFrame()
        rig.sink.failNextConnects(2)
        try await rig.breakSession(0, frame: 1)

        // 三次等待依次是 100、200、250 毫秒：差 1 毫秒时不该去连。
        for (attempt, wait) in [(2, 100), (3, 200), (4, 250)] {
            rig.clock.advance(by: .milliseconds(Int64(wait - 1)))
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(rig.sink.connectAttempts.count, attempt - 1, "第 \(attempt) 次连接来早了")
            rig.clock.advance(by: .milliseconds(1))
            try await waitUntil("第 \(attempt) 次连接") { rig.sink.connectAttempts.count == attempt }
            if attempt < 4 {
                try await waitUntil("再次退避") { rig.clock.pendingCount == 1 }
            }
        }
        try await waitUntil("最终连上") { rig.sink.sessions.count == 2 }
        run.cancel()
    }

    /// `keepReconnecting` 返回 `true` 的错误（如车机重启期间持续被拒）超过 `maxReconnects` 后仍按现有退避继续重试，
    /// 直到连上或被上层取消；返回 `false` 的错误（如鉴权被拒）仍按 `maxReconnects` 及时放弃。
    func testKeepReconnectingContinuesPastMaxReconnectsForMatchingErrorsOnly() async throws {
        let rig = Rig()
        let run = rig.run(
            maxReconnects: 2, backoff: .milliseconds(100), maxBackoff: .milliseconds(250),
            keepReconnecting: { $0 is TransportError })
        try await rig.streamFirstFrame()
        // 连续 5 次连不上（远超 maxReconnects = 2），第 6 次连上。
        rig.sink.failNextConnects(5, with: TransportError.refused)
        try await rig.breakSession(0, frame: 1)

        // 退避依次为 100、200、250、250、250、250 ms（按 maxBackoff 封顶，不翻倍溢出也不打爆）。
        for (attempt, wait) in [(2, 100), (3, 200), (4, 250), (5, 250), (6, 250), (7, 250)] {
            rig.clock.advance(by: .milliseconds(Int64(wait)))
            try await waitUntil("第 \(attempt) 次连接") { rig.sink.connectAttempts.count == attempt }
            if attempt < 7 {
                try await waitUntil("再次进入退避") { rig.clock.pendingCount == 1 }
            }
        }
        try await rig.waitUntilStreaming(onSession: 2, "跨过 maxReconnects 后车机重启完成并恢复投屏")
        XCTAssertFalse(run.isFinished)

        // 再断一次，若遇到非继续错误（如鉴权拒绝），因 failures 已超 maxReconnects 立即以该错误收场。
        rig.sink.failNextConnects(1, with: ProtocolError.authenticationFailed("不认这台手机"))
        try await rig.breakSession(1, frame: 2)
        rig.clock.advance(by: .milliseconds(250))
        try await waitUntil("非继续错误触发结束") { run.isFinished }
        XCTAssertEqual(run.error as? ProtocolError, .authenticationFailed("不认这台手机"))
    }

    /// 源起不来（比如编码器开不了）：刚建好的会话要拆掉。
    func testSourceFailingToStartTearsDownTheSession() async throws {
        let rig = Rig(source: ManualSource(startError: ProtocolError.negotiationFailed("编码器开不了")))
        let run = rig.run()
        try await waitUntil("启动失败后收工") { run.isFinished }

        XCTAssertEqual(run.error as? ProtocolError, .negotiationFailed("编码器开不了"))
        XCTAssertEqual(rig.sink.sessions.count, 1)
        XCTAssertTrue(rig.sink.sessions[0].isTornDown, "会话不能留着占端口")
        XCTAssertEqual(rig.trace.events, ["connecting car:10930 #0", "connected"])
    }

    func testFirstConnectFailureIsThrownAsIs() async throws {
        let rig = Rig()
        rig.sink.failNextConnects(1, with: ProtocolError.authenticationFailed("车机拒绝邀请"))
        let run = rig.run()
        try await waitUntil("首连失败后收工") { run.isFinished }
        XCTAssertEqual(run.error as? ProtocolError, .authenticationFailed("车机拒绝邀请"))
        XCTAssertEqual(rig.trace.events, ["connecting car:10930 #0"])
        XCTAssertFalse(rig.source.isStarted)
    }

    func testWaitingForLinkIsReportedBeforeTheFirstConnect() async throws {
        let rig = Rig(link: .down)
        let run = rig.run()
        try await waitUntil("报告在等链路") { rig.trace.events == ["waitingForLink"] }
        XCTAssertTrue(rig.sink.connectAttempts.isEmpty, "链路断着不去连")

        rig.monitor?.set(.up)
        try await waitUntil("链路恢复后连接") { rig.sink.sessions.count == 1 }
        XCTAssertEqual(Array(rig.trace.events.prefix(2)), ["waitingForLink", "connecting car:10930 #0"])
        run.cancel()
    }

    /// 等链路的时候被喊停，之后（链路还断着）再投一次：新的一次照样要等链路，不能直接去连。
    ///
    /// 出过的事：连通性监听交出去的是同一条事件流，消费它的任务一被取消，这条流就永久结束；
    /// 后来的人「等」不到任何东西，立刻往下走，对着断网去连。
    func testWaitingForLinkStillWorksAfterAnEarlierRunWasCancelledWhileWaiting() async throws {
        let monitor = VirtualConnectivityMonitor(initial: .down)
        let earlier = Rig(sharing: monitor)
        let first = earlier.run()
        try await waitUntil("第一次：在等链路") { earlier.trace.events == ["waitingForLink"] }
        first.cancel()
        try await waitUntil("第一次：喊停后收工") { first.isFinished }

        let later = Rig(sharing: monitor)
        let second = later.run()
        try await waitUntil("第二次：也在等链路") { later.trace.events == ["waitingForLink"] }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(later.trace.events, ["waitingForLink"], "链路还断着，不该往下走")
        XCTAssertTrue(later.sink.connectAttempts.isEmpty, "链路还断着，不该去连")

        monitor.set(.up)
        try await waitUntil("链路恢复后才去连") { later.sink.sessions.count == 1 }
        second.cancel()
        try await waitUntil("第二次：喊停后收工") { second.isFinished }
        try await waitUntil("都收工之后不留连通性订阅") { monitor.subscriberCount == 0 }
    }

    /// 链路掉线不算失败、不退避；但恢复后连不上，就按失败处理、退避重试，而不是直接结束。
    func testConnectFailingAfterLinkRestoreIsRetried() async throws {
        let rig = Rig(link: .up)
        let run = rig.run(maxReconnects: 2)
        try await rig.streamFirstFrame()

        rig.monitor?.set(.down)
        rig.source.emit(1)
        try await waitUntil("掉线后拆链、等恢复") {
            rig.sink.sessions[0].isTornDown && rig.trace.events.last == "waitingForLink"
        }
        XCTAssertEqual(rig.clock.pendingCount, 0, "掉线不退避")

        rig.sink.failNextConnects(1)
        rig.monitor?.set(.up)
        try await waitUntil("恢复后第一次连接被拒，进入退避") {
            rig.sink.connectAttempts.count == 2 && rig.clock.pendingCount == 1
        }
        XCTAssertFalse(run.isFinished)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.waitUntilStreaming(onSession: 2, "退避后连上")
        XCTAssertEqual(
            Array(rig.trace.events.dropFirst(3)),
            [
                "waitingForLink", "connecting car:10930 #0",
                "interrupted refused", "connecting car:10930 #1",
                "connected", "streaming",
            ])
        run.cancel()
    }

    /// 重连退避中途喊停：不用等退避到期，立刻收工，定时器也撤掉。
    // MARK: 现场记录（「记一笔」）

    /// 会话中断：记下是哪一类错误（`ErrorDigest`：类型、case、代码里写下的原因）和这是连续第几次失败。
    /// 快照里只有归了类的原因，细的在这里。
    func testInterruptionsAreNotedWithWhatKindOfErrorItWas() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamFirstFrame()
        XCTAssertEqual(rig.notes.topics, [], "一切正常时不记")

        rig.sink.sessions[0].failNextSend(with: ProtocolError.timedOut("等车机应答"))
        rig.source.emit(1)
        try await waitUntil("中断被记下") { rig.notes.topics == ["session.interrupted"] }
        let note = rig.notes.notes[0]
        XCTAssertEqual(note["error"], "ProtocolError.timedOut(等车机应答)")
        XCTAssertEqual(note["failures"], "1")

        rig.sink.failNextConnects(1, with: TransportError.refused)
        try await waitUntil("进入退避") { rig.clock.pendingCount == 1 }
        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("重连失败也记下") { rig.notes.topics.count == 2 }
        XCTAssertEqual(rig.notes.notes[1]["error"], "TransportError.refused")
        XCTAssertEqual(rig.notes.notes[1]["failures"], "2")
        run.cancel()
    }

    /// 链路（热点）的通断：等它、它回来、会话中途掉了，各记一笔。
    func testLinkLossAndRecoveryAreNoted() async throws {
        let rig = Rig(link: .down)
        let run = rig.run()
        try await waitUntil("首连前在等链路") { rig.notes.topics == ["link.waiting"] }
        rig.monitor?.set(.up)
        try await waitUntil("链路回来") { rig.notes.topics == ["link.waiting", "link.restored"] }
        try await rig.streamFirstFrame()

        rig.monitor?.set(.down)
        try await waitUntil("会话中途掉线，转去等链路") {
            rig.notes.topics == ["link.waiting", "link.restored", "link.lost", "link.waiting"]
        }
        rig.monitor?.set(.up)
        try await waitUntil("恢复后重连") { rig.sink.sessions.count == 2 }
        XCTAssertEqual(
            rig.notes.topics,
            ["link.waiting", "link.restored", "link.lost", "link.waiting", "link.restored"],
            "掉线不算失败：没有 session.interrupted")
        run.cancel()
    }

    // MARK: 让接收端先歇着

    /// 上层让接收端先歇着：正在送的那条会话当场正常收场，不去重连；放行之后才连。不算失败——
    /// 额度是 0 也不结束。源的流照旧留着，新会话先要一个关键帧。
    func testSuspendingTheSinkEndsTheSessionAndWaitsForResumeWithoutCountingAFailure() async throws {
        let rig = Rig()
        let coordinator = SessionCoordinator()
        let run = rig.run(maxReconnects: 0, coordinator: coordinator)
        try await rig.streamFirstFrame()
        let first = rig.sink.sessions[0]

        coordinator.suspendSink()
        try await waitUntil("那条会话收场了，在等放行") {
            first.isTornDown && rig.trace.events.last == "waitingForLink"
        }
        XCTAssertFalse(run.isFinished, "不算失败")
        XCTAssertEqual(first.tornDownInCancelledTask, [true], "和别的收场一样：告别写得动就发，写不动不等")
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "歇着的时候不去连")
        XCTAssertEqual(rig.notes.topics, ["sink.suspended"])
        coordinator.suspendSink()

        coordinator.resumeSink()
        try await rig.waitUntilStreaming(onSession: 2, "放行之后连上")
        XCTAssertEqual(
            rig.trace.events,
            [
                "connecting car:10930 #0", "connected", "streaming",
                "waitingForLink",
                "connecting car:10930 #0", "connected", "streaming",
            ])
        XCTAssertEqual(rig.notes.topics, ["sink.suspended", "sink.resumed"], "没有 session.interrupted")
        try await waitUntil("新会话先要一个关键帧") { rig.source.injected == [.keyframeRequest] }
        rig.source.emit(1)
        try await waitUntil("源的流还在：下一帧进新会话") { rig.sink.sessions[1].sentCount == 1 }
        XCTAssertEqual(rig.clock.pendingCount, 0, "等放行的时限撤掉了")
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertNil(run.error)
    }

    /// 一帧正卡在发送里的时候让接收端歇着：在途的发送被打断，会话照样收场，不算失败。
    func testSuspendingInterruptsTheSendInFlight() async throws {
        let rig = Rig()
        let coordinator = SessionCoordinator()
        let run = rig.run(maxReconnects: 0, coordinator: coordinator)
        try await rig.streamFirstFrame()
        let first = rig.sink.sessions[0]
        first.hangSends(thenThrow: TransportError.closed)
        rig.source.emit(1)
        try await waitUntil("第二帧卡在发送里") { first.sendsInFlight == 1 }

        coordinator.suspendSink()
        try await waitUntil("会话收场了") { first.isTornDown && rig.trace.events.last == "waitingForLink" }
        XCTAssertEqual(first.sendsInFlight, 0)
        XCTAssertFalse(run.isFinished, "发送被打断时抛的是「连接已断」，也不算失败")
        coordinator.resumeSink()
        try await rig.waitUntilStreaming(onSession: 2, "放行之后连上")
        run.cancel()
    }

    /// 上层迟迟不放行：只等到时限，到点照常去连，而且新会话不会一建好又被歇下。
    func testASuspendedSinkIsOnlyHeldUntilTheLimit() async throws {
        let rig = Rig()
        let coordinator = SessionCoordinator()
        let run = rig.run(coordinator: coordinator)
        try await rig.streamFirstFrame()
        coordinator.suspendSink()
        try await waitUntil("在等放行，时限挂上了") {
            rig.trace.events.last == "waitingForLink" && rig.clock.pendingCount == 1
        }

        rig.clock.advance(by: TimeSpan(nanos: SessionCoordinator.suspendLimit.nanos - 1_000_000))
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "时限没到，不连")
        rig.clock.advance(by: .milliseconds(1))
        try await rig.waitUntilStreaming(onSession: 2, "到点照常去连")
        XCTAssertEqual(rig.notes.topics, ["sink.suspended", "sink.resume.timeout"])
        XCTAssertEqual(rig.notes.notes(about: "sink.resume.timeout").first?["afterMs"], "8000")
        rig.source.emit(1)
        try await waitUntil("新会话照常送帧，没有又被歇下") { rig.sink.sessions[1].sentCount == 1 }
        XCTAssertFalse(rig.sink.sessions[1].isTornDown)
        run.cancel()
    }

    /// 还没连上就让接收端歇着：连之前先等放行。
    func testSuspendingBeforeTheFirstConnectHoldsTheConnect() async throws {
        let rig = Rig()
        let coordinator = SessionCoordinator()
        coordinator.suspendSink()
        let run = rig.run(coordinator: coordinator)
        try await waitUntil("在等放行") { rig.trace.events == ["waitingForLink"] }
        XCTAssertEqual(rig.sink.connectAttempts.count, 0)

        coordinator.resumeSink()
        try await rig.streamFirstFrame()
        XCTAssertEqual(
            rig.trace.events, ["waitingForLink", "connecting car:10930 #0", "connected", "streaming"])
        run.cancel()
    }

    /// 歇着的时候喊停：立刻收工，不去连，时限也撤掉。
    func testStoppingWhileTheSinkIsSuspendedEndsRightAway() async throws {
        let rig = Rig()
        let coordinator = SessionCoordinator()
        let run = rig.run(coordinator: coordinator)
        try await rig.streamFirstFrame()
        coordinator.suspendSink()
        try await waitUntil("在等放行，时限挂上了") {
            rig.trace.events.last == "waitingForLink" && rig.clock.pendingCount == 1
        }

        run.cancel()
        try await waitUntil("喊停后立刻收工") { run.isFinished }
        XCTAssertTrue(run.error is CancellationError)
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "喊停之后不去连")
        XCTAssertEqual(rig.source.stopCount, 1)
        XCTAssertEqual(rig.clock.pendingCount, 0, "时限撤掉了")
    }

    /// 歇着的工夫里热点也掉了：放行之后还要等热点回来才连。
    func testAfterResumeTheConnectStillWaitsForTheLink() async throws {
        let rig = Rig(link: .up)
        let coordinator = SessionCoordinator()
        let run = rig.run(coordinator: coordinator)
        try await rig.streamFirstFrame()
        coordinator.suspendSink()
        try await waitUntil("在等放行") { rig.trace.events.last == "waitingForLink" }
        rig.monitor?.set(.down)

        coordinator.resumeSink()
        try await waitUntil("放行了，转去等热点") { rig.notes.topics.last == "link.waiting" }
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "热点还断着，不连")
        rig.monitor?.set(.up)
        try await rig.waitUntilStreaming(onSession: 2, "热点回来后连上")
        run.cancel()
    }

    /// 正在退避（上一条会话是出错断的）的工夫里让接收端歇着：退避到点也不连，等放行。
    func testSuspendingDuringBackoffHoldsTheReconnect() async throws {
        let rig = Rig()
        let coordinator = SessionCoordinator()
        let run = rig.run(backoff: .seconds(1), coordinator: coordinator)
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)
        coordinator.suspendSink()

        rig.clock.advance(by: .seconds(1))
        try await waitUntil("退避到点了，转去等放行") {
            rig.trace.events.last == "waitingForLink" && rig.clock.pendingCount == 1
        }
        XCTAssertEqual(rig.sink.connectAttempts.count, 1)
        coordinator.resumeSink()
        try await rig.waitUntilStreaming(onSession: 2, "放行之后连上")
        run.cancel()
    }

    func testCancellingDuringBackoffStopsRightAway() async throws {
        let rig = Rig()
        let run = rig.run(backoff: .seconds(5))
        try await rig.streamFirstFrame()
        try await rig.breakSession(0, frame: 1)

        run.cancel()
        try await waitUntil("喊停后立刻收工") { run.isFinished }
        XCTAssertTrue(run.error is CancellationError)
        XCTAssertEqual(rig.source.stopCount, 1)
        XCTAssertEqual(rig.clock.pendingCount, 0, "退避定时器已撤掉")
        XCTAssertEqual(rig.sink.connectAttempts.count, 1, "喊停之后不再重连")
    }

    /// 接收端被挂起期间取消了这一趟：同一编排器再跑下一趟时门闩应已复位，不得卡在 8 秒等待里。
    func testReusingCoordinatorAfterCancellingWhileSinkIsSuspendedDoesNotStaySuspended() async throws {
        let coordinator = SessionCoordinator()

        let firstRig = Rig()
        let firstRun = firstRig.run(coordinator: coordinator)
        try await firstRig.streamFirstFrame()
        coordinator.suspendSink()
        try await waitUntil("第一趟在等放行") {
            firstRig.trace.events.last == "waitingForLink" && firstRig.clock.pendingCount == 1
        }
        firstRun.cancel()
        try await waitUntil("第一趟已取消收场") { firstRun.isFinished }
        XCTAssertTrue(firstRun.error is CancellationError)

        let secondRig = Rig()
        let secondRun = secondRig.run(coordinator: coordinator)
        try await secondRig.streamFirstFrame()
        XCTAssertEqual(
            secondRig.trace.events, ["connecting car:10930 #0", "connected", "streaming"],
            "下一趟开始前门闩应已打开，不应卡在 waitingForLink")
        XCTAssertEqual(secondRig.clock.pendingCount, 0)
        secondRun.cancel()
        try await waitUntil("第二趟收场") { secondRun.isFinished }
    }
}
