import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkCore
@testable import Simulation

// MARK: 测试替身

/// 一条流的取用处（只有一个人取）。
private final class Taking<Element: Sendable>: @unchecked Sendable {
    private var iterator: AsyncStream<Element>.Iterator

    init(_ stream: AsyncStream<Element>) { iterator = stream.makeAsyncIterator() }

    func next() async -> Element? {
        var local = iterator
        defer { iterator = local }
        return await local.next()
    }
}

/// 会说「要 / 不要麦克风」的源：记下被订了几次、收到了哪些块。
private final class WishingSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("manual.microphone")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    private let lock = NSLock()
    private var continuation: AsyncStream<MediaFrame>.Continuation?
    private var received: [MicrophoneAudio] = []
    private var subscriptions = 0
    private let wish = StateBroadcast<MicrophoneRequest?>(initial: .some(nil))

    var isStarted: Bool { lock.withLock { continuation != nil } }
    var delivered: [MicrophoneAudio] { lock.withLock { received } }
    /// 收到的块首尾接起来。
    var deliveredBytes: Data { delivered.reduce(into: Data()) { $0.append($1.pcm) } }
    var subscriptionCount: Int { lock.withLock { subscriptions } }
    /// 此刻还有几处订着（会话没了之后不该有残留）。
    var liveSubscriptions: Int { wish.subscriberCount }

    func want(_ sampleRate: Int) { wish.send(MicrophoneRequest(sampleRate: sampleRate)) }
    func release() { wish.send(nil) }
    /// 源不再报变化（最后说的那一句一直作数）。
    func stopReporting() { wish.finish() }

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

    func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        lock.withLock { subscriptions += 1 }
        let requests = wish.subscribe()
        guard lingersAfterCancellation else { return requests }
        let taking = Taking(requests)
        return AsyncStream(unfolding: {
            if let request = await taking.next() { return request }
            // 订的人被取消了（或者不再报了）：先不放手，等用例放行。
            await self.untilRequestsAreReleased()
            return nil
        })
    }

    /// 订「要 / 不要」的人被取消之后，这条流不马上结束，要等 `releaseRequests()`：订的人这时候醒不过来
    /// ——机器忙、它排不上号时就是这个样子。
    private let lingersAfterCancellation: Bool
    private var requestsReleased = false
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []

    init(lingersAfterCancellation: Bool = false) {
        self.lingersAfterCancellation = lingersAfterCancellation
    }

    func releaseRequests() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            requestsReleased = true
            defer { requestWaiters = [] }
            return requestWaiters
        }
        waiting.forEach { $0.resume() }
    }

    private func untilRequestsAreReleased() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let released = lock.withLock { () -> Bool in
                if requestsReleased { return true }
                requestWaiters.append(waiter)
                return false
            }
            if released { waiter.resume() }
        }
    }

    func deliverMicrophoneAudio(_ audio: MicrophoneAudio) {
        gate.lock()
        if holdingDeliveries { heldDeliveries += 1 }
        while holdingDeliveries {
            // 隔一小会儿醒一次，看看调它的那个任务（转声音的任务）是不是被叫停了。
            _ = gate.wait(until: Date().addingTimeInterval(0.002))
            if Task.isCancelled { heldDeliveryCancelled = true }
        }
        gate.unlock()
        lock.withLock { received.append(audio) }
    }

    private let gate = NSCondition()
    private var holdingDeliveries = false
    /// 进到 `deliverMicrophoneAudio` 里被卡住过的块数。
    private var heldDeliveries = 0
    private var heldDeliveryCancelled = false

    /// 卡在 `deliverMicrophoneAudio` 里的那一块，调它的任务被叫停了没有（卡着的时候才看得到）。
    var heldDeliveryWasCancelled: Bool {
        gate.lock()
        defer { gate.unlock() }
        return heldDeliveryCancelled
    }

    /// 让收声音收得慢：之后的 `deliverMicrophoneAudio` 卡住（占着调它的那条线程），直到 `releaseDeliveries()`。
    func holdDeliveries() {
        gate.lock()
        holdingDeliveries = true
        gate.unlock()
    }

    func releaseDeliveries() {
        gate.lock()
        holdingDeliveries = false
        gate.broadcast()
        gate.unlock()
    }

    /// 此刻有没有一块正卡在 `deliverMicrophoneAudio` 里。
    var isHoldingADelivery: Bool {
        gate.lock()
        defer { gate.unlock() }
        return heldDeliveries > 0
    }
}

/// 有（或没有）麦克风的会话：记下开录、停录、收尾的先后；录到的声音由用例一段一段喂。
private final class RecordingSession: SinkSession, @unchecked Sendable {
    let negotiated = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
    let inputEvents: AsyncStream<InputEvent>
    private let inputContinuation: AsyncStream<InputEvent>.Continuation
    private let lock = NSLock()
    private var frames = 0
    private var calls: [String] = []
    private var recording: AsyncStream<Data>.Continuation?
    private let closedSignal = OneShotSignal()
    private let hasMicrophone: Bool
    /// 这台接收端自己说的有没有麦克风（`SinkSession.receiverHasMicrophone`）；nil 是没说。
    let receiverHasMicrophone: Bool?
    /// 收尾时不去结束录音流：看的是编排器自己停不停手，而不是流完了它才停。
    private let leavesRecordingOpenAtTeardown: Bool
    /// 不是 nil：`stopMicrophone()` 卡在这里（不理会取消），等 `releaseStops()`。
    private var heldStops: [CheckedContinuation<Void, Never>]?
    /// 不是 nil：`startMicrophone()` 记了账、换上了录音流之后卡在这里（不理会取消），等 `releaseStarts()`。
    private var heldStarts: [CheckedContinuation<Void, Never>]?

    init(hasMicrophone: Bool, says: Bool? = nil, leavesRecordingOpenAtTeardown: Bool) {
        self.hasMicrophone = hasMicrophone
        receiverHasMicrophone = says
        self.leavesRecordingOpenAtTeardown = leavesRecordingOpenAtTeardown
        var made: AsyncStream<InputEvent>.Continuation!
        inputEvents = AsyncStream { made = $0 }
        inputContinuation = made
    }

    var sentCount: Int { lock.withLock { frames } }
    /// 依次被叫过的：`start 16000`、`stop`、`teardown`。
    var log: [String] { lock.withLock { calls } }

    /// 会话自己发现对端没了。
    func reportClosed() { closedSignal.fire() }
    func closed() async { _ = await closedSignal.wait() }

    /// 让停录停得慢：之后的 `stopMicrophone()` 卡住，直到 `releaseStops()`。
    func holdStops() { lock.withLock { heldStops = [] } }

    func releaseStops() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { heldStops = nil }
            return heldStops ?? []
        }
        waiting.forEach { $0.resume() }
    }

    /// 让开录开得慢：之后的 `startMicrophone()` 卡住，直到 `releaseStarts()`。
    func holdStarts() { lock.withLock { heldStarts = [] } }

    func releaseStarts() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { heldStarts = nil }
            return heldStarts ?? []
        }
        waiting.forEach { $0.resume() }
    }

    /// 车机送来一段录音。
    func record(_ bytes: Data) { _ = lock.withLock { recording }?.yield(bytes) }
    /// 车机那头自己不录了（没人叫停）。
    func endRecording() { lock.withLock { recording }?.finish() }

    func send(_ frame: MediaFrame) async throws { lock.withLock { frames += 1 } }

    func teardown() async {
        let open = lock.withLock { () -> AsyncStream<Data>.Continuation? in
            calls.append("teardown")
            return leavesRecordingOpenAtTeardown ? nil : recording
        }
        open?.finish()
        inputContinuation.finish()
    }

    func startMicrophone(sampleRate: Int) async -> AsyncStream<Data>? {
        var made: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data> { made = $0 }
        // 记这一笔和换上新的录音流是同一下：用例看到「开录」就能马上喂声音。
        let previous = lock.withLock { () -> AsyncStream<Data>.Continuation? in
            calls.append("start \(sampleRate)")
            guard hasMicrophone else { return nil }
            defer { recording = made }
            return recording
        }
        previous?.finish()
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let held = lock.withLock { () -> Bool in
                guard heldStarts != nil else { return false }
                heldStarts?.append(waiter)
                return true
            }
            if !held { waiter.resume() }
        }
        guard hasMicrophone else { return nil }
        // 交出去的是包了一层的流：读的人读到头（流完了，或者它自己被叫停了）记一下。
        let taking = Taking(stream)
        return AsyncStream(unfolding: { [weak self] in
            let next = await taking.next()
            if next == nil { self?.lock.withLock { self?.readersDone += 1 } }
            return next
        })
    }

    /// 读录音流的人里，已经读到头的有几个（流完了，或者读的人被叫停了）。
    var recordingReadersDone: Int { lock.withLock { readersDone } }
    private var readersDone = 0

    func stopMicrophone() async {
        let open = lock.withLock { () -> AsyncStream<Data>.Continuation? in
            calls.append("stop")
            defer { recording = nil }
            return recording
        }
        open?.finish()
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let held = lock.withLock { () -> Bool in
                guard heldStops != nil else { return false }
                heldStops?.append(waiter)
                return true
            }
            if !held { waiter.resume() }
        }
    }
}

private final class RecordingSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("scripted.microphone")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 30, wantsAudio: false, sendsInput: false)
    static let peer = DiscoveredPeer(id: "car:10930", name: "车机", sinkID: SinkID("scripted.microphone"))

    private let lock = NSLock()
    private var made: [RecordingSession] = []
    private let hasMicrophone: Bool
    private let says: Bool?
    private let leavesRecordingOpenAtTeardown: Bool

    /// - Parameter says: 建好的会话上，接收端自己说的有没有麦克风；nil 是不说。
    init(hasMicrophone: Bool = true, says: Bool? = nil, leavesRecordingOpenAtTeardown: Bool = false) {
        self.hasMicrophone = hasMicrophone
        self.says = says
        self.leavesRecordingOpenAtTeardown = leavesRecordingOpenAtTeardown
    }

    var sessions: [RecordingSession] { lock.withLock { made } }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        AsyncStream { continuation in
            continuation.yield(Self.peer)
            continuation.finish()
        }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let session = RecordingSession(
            hasMicrophone: hasMicrophone, says: says,
            leavesRecordingOpenAtTeardown: leavesRecordingOpenAtTeardown)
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
    func cancel() { task?.cancel() }
}

// MARK: 用例

/// 麦克风那条反着走的路，在编排器这一层：内容源说要，就在当前这条会话上开录，录到的切成整 20 毫秒的块交给
/// 内容源；说不要了停录一次；会话换了，新的那条自己接着录，旧的那条不另发停录；开关不开时连问都不问。
/// 记的只有开停、采样率、块数。
final class SessionCoordinatorMicrophoneTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let source: WishingSource
        let sink: RecordingSink
        let notes = RecordingNotes()
        let env: RuntimeEnv
        /// 这一趟的编排器（留着它：问得到「麦克风此刻有没有在送」）。
        let coordinator = SessionCoordinator()

        init(sink: RecordingSink = RecordingSink(), source: WishingSource = WishingSource()) {
            self.sink = sink
            self.source = source
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                notes: notes)
        }

        /// - Parameter relaysMicrophone: `nil` 是不传这个参数（看默认值）。
        func run(relaysMicrophone: Bool? = true) -> Run {
            let (source, sink, env, coordinator) = (self.source, self.sink, self.env, self.coordinator)
            return Run {
                if let relaysMicrophone {
                    try await coordinator.run(
                        source: source, sink: sink, peer: RecordingSink.peer, env: env,
                        backoff: .milliseconds(200), relaysMicrophone: relaysMicrophone)
                } else {
                    try await coordinator.run(
                        source: source, sink: sink, peer: RecordingSink.peer, env: env,
                        backoff: .milliseconds(200))
                }
            }
        }

        /// 等第 `count` 条会话建好、第 `frame` 帧送到它上面。
        func streamOneFrame(_ frame: Int, onSession count: Int = 1) async throws {
            try await waitUntil("源已启动") { source.isStarted }
            try await waitUntil("第 \(count) 条会话建好") { sink.sessions.count == count }
            let before = sink.sessions[count - 1].sentCount
            source.emit(frame)
            try await waitUntil("帧送达") { sink.sessions[count - 1].sentCount == before + 1 }
        }

        /// 记下的麦克风那几笔，写成 `started rate=16000` 这样。
        var microphoneNotes: [String] {
            notes.notes(about: "session.microphone").map { note in
                note.fields.map { $0.name == "state" ? $0.value : "\($0.name)=\($0.value)" }
                    .joined(separator: " ")
            }
        }
    }

    /// 一段认得出来的「声音」：第 `offset` 个字节起，每个字节是它的序号对 251 取余。只看字节对不对得上。
    private static func pcm(_ count: Int, from offset: Int = 0) -> Data {
        Data((offset..<(offset + count)).map { UInt8($0 % 251) })
    }

    /// 「麦克风此刻有没有在往内容源送」（给人看的实时状态用，`SessionCoordinator.microphoneUplink`）：不转麦克风
    /// 的一趟说不上（nil）；转的一趟一开始是没在送，内容源要了、接收端开录了是在送（带采样率），内容源不要了、
    /// 会话没了都回到没在送；这一趟结束之后又说不上。
    func testTheUplinkStateFollowsTheRecording() async throws {
        let silent = Rig()
        silent.source.want(16000)
        let silentRun = silent.run(relaysMicrophone: false)
        try await silent.streamOneFrame(0)
        var uplink = await silent.coordinator.microphoneUplink
        XCTAssertNil(uplink, "这一趟不转麦克风")
        silent.source.finish()
        try await waitUntil("收工") { silentRun.isFinished }

        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        uplink = await rig.coordinator.microphoneUplink
        XCTAssertEqual(uplink, .off, "内容源还没说要")

        rig.source.want(24000)
        let coordinator = rig.coordinator
        try await waitUntil("开录了：在送") { await coordinator.microphoneUplink == .on(sampleRate: 24000) }
        rig.source.release()
        try await waitUntil("内容源不要了：没在送") { await coordinator.microphoneUplink == .off }

        // 又要了，录着的时候这条会话没了：没在送。
        rig.source.want(16000)
        try await waitUntil("又开录了") { await coordinator.microphoneUplink == .on(sampleRate: 16000) }
        rig.sink.sessions[0].reportClosed()
        try await waitUntil("会话没了：没在送") { await coordinator.microphoneUplink == .off }

        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        uplink = await rig.coordinator.microphoneUplink
        XCTAssertNil(uplink, "这一趟结束了")
    }

    func testWithoutTheSwitchTheSourceIsNeverAskedAndNothingIsRecorded() async throws {
        for relays in [Bool?.none, .some(false)] {
            let rig = Rig()
            rig.source.want(16000)
            let run = rig.run(relaysMicrophone: relays)
            try await rig.streamOneFrame(0)
            try await rig.streamOneFrame(1)
            rig.source.finish()
            try await waitUntil("收工") { run.isFinished }

            XCTAssertEqual(rig.source.subscriptionCount, 0, "开关不开时不去问内容源")
            XCTAssertEqual(rig.sink.sessions.map(\.log), [["teardown"]])
            XCTAssertEqual(rig.source.delivered, [])
            XCTAssertEqual(rig.microphoneNotes, [])
        }
    }

    func testThirtyMillisecondPacketsFromTheCarReachTheSourceAsWholeTwentyMillisecondChunks() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        XCTAssertEqual(rig.sink.sessions[0].log, [], "内容源还没说要")

        rig.source.want(16000)
        try await waitUntil("开录") { rig.sink.sessions[0].log == ["start 16000"] }
        // 16 kHz 单声道 16 位：30 毫秒 960 字节，20 毫秒 640 字节。
        let session = rig.sink.sessions[0]
        for packet in 0..<3 { session.record(Self.pcm(960, from: packet * 960)) }
        try await waitUntil("三包 90 毫秒：四块整的，半块留着") { rig.source.delivered.count == 4 }
        XCTAssertEqual(rig.source.delivered.map(\.pcm.count), [640, 640, 640, 640])
        XCTAssertEqual(rig.source.delivered.map(\.sampleRate), [16000, 16000, 16000, 16000])
        XCTAssertEqual(rig.source.deliveredBytes, Self.pcm(2560))

        session.record(Self.pcm(960, from: 2880))
        try await waitUntil("第四包接上留着的半块：又是两块整的") { rig.source.delivered.count == 6 }
        XCTAssertEqual(rig.source.deliveredBytes, Self.pcm(3840), "一个字节不多、不少、不乱")
        XCTAssertEqual(rig.source.delivered.map(\.pcm.count), Array(repeating: 640, count: 6))

        // 画面那一路照常。
        try await rig.streamOneFrame(1)
        XCTAssertEqual(rig.microphoneNotes, ["started rate=16000"])
        run.cancel()
        try await waitUntil("收工") { run.isFinished }
    }

    func testSayingTheSameRateAgainNeitherRestartsTheRecordingNorLosesTheHalfChunkInHand() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        rig.source.want(16000)
        let session = rig.sink.sessions[0]
        try await waitUntil("开录") { session.log == ["start 16000"] }
        session.record(Self.pcm(960))
        try await waitUntil("一块整的，半块留着") { rig.source.delivered.count == 1 }

        // 内容源把同一句又说了两遍（同一通里再来一次同样的请求）。
        rig.source.want(16000)
        rig.source.want(16000)
        session.record(Self.pcm(960, from: 960))
        try await waitUntil("留着的半块接上了") { rig.source.delivered.count == 3 }
        XCTAssertEqual(rig.source.deliveredBytes, Self.pcm(1920))

        // 说不要了：到这一句为止，开录、停录各只有一次（中间那两遍没让它重开）。
        rig.source.release()
        try await waitUntil("停录") { session.log.last == "stop" }
        XCTAssertEqual(session.log, ["start 16000", "stop"])
        try await waitUntil("记了一笔") { rig.microphoneNotes.count == 2 }
        XCTAssertEqual(
            rig.microphoneNotes, ["started rate=16000", "stopped rate=16000 chunks=3 why=released"])
        run.cancel()
        try await waitUntil("收工") { run.isFinished }
    }

    /// 会话收尾会把录音流结束掉。看守任务这时要是还没醒过来（机器忙），转声音的任务不能把这当成「接收端
    /// 自己不录了」记一笔 `finished`——它是会话没了。
    func testTheRecordingEndedByTheSessionGoingAwayIsNotNotedAsTheReceiverStoppingByItself() async throws {
        let rig = Rig(source: WishingSource(lingersAfterCancellation: true))
        let run = rig.run()
        try await rig.streamOneFrame(0)
        rig.source.want(16000)
        let session = rig.sink.sessions[0]
        try await waitUntil("开录") { session.log == ["start 16000"] }
        session.record(Self.pcm(640))
        try await waitUntil("一块") { rig.source.delivered.count == 1 }

        // 喊停：会话收尾把录音流结束掉，而看守任务还醒不过来（它等着的那条流不放手）。等转声音的任务读到头
        // （它要记什么就在这之后的一两句里记），再放看守任务醒过来。
        run.cancel()
        try await waitUntil("会话拆了") { session.log == ["start 16000", "teardown"] }
        try await waitUntil("转声音的任务读到头了") { session.recordingReadersDone == 1 }
        rig.source.releaseRequests()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertEqual(
            rig.microphoneNotes, ["started rate=16000", "stopped rate=16000 chunks=1 why=ended"],
            "录音流是收尾结束的，不是车机自己停的：没有 finished 那一笔")
        XCTAssertEqual(rig.source.delivered.count, 1)
    }

    func testASessionThatGoesAwayWhileTheReceiverIsStillStartingTheRecordingIsNotNotedAsStarted() async throws
    {
        let rig = Rig(sink: RecordingSink(leavesRecordingOpenAtTeardown: true))
        let run = rig.run()
        try await rig.streamOneFrame(0)
        let session = rig.sink.sessions[0]

        // 开录开得慢（请求还没回来），这时候喊停。
        session.holdStarts()
        rig.source.want(16000)
        try await waitUntil("正在开录") { session.log == ["start 16000"] }
        run.cancel()
        try await waitUntil("会话拆了") { session.log == ["start 16000", "teardown"] }
        session.releaseStarts()
        try await waitUntil("开录回来了才收工") { run.isFinished }

        XCTAssertEqual(rig.microphoneNotes, [], "这条会话已经没了：不算开过录")
        XCTAssertEqual(session.log, ["start 16000", "teardown"])
        // 录音流还开着（这个接收端收尾时不去结束它）：没有人接着转。
        session.record(Self.pcm(1280))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(rig.source.delivered, [])
    }

    func testASessionThatGoesAwayWhileTheRelayIsBeingWoundDownIsNotSentAStop() async throws {
        // 两种：内容源说不要了；内容源换了采样率（先停旧的、再开新的）。
        for newRate in [Int?.none, .some(8000)] {
            let rig = Rig()
            let run = rig.run()
            try await rig.streamOneFrame(0)
            rig.source.want(16000)
            let session = rig.sink.sessions[0]
            try await waitUntil("开录") { session.log == ["start 16000"] }

            // 内容源收一块收得慢；这时它改了主意——编排器先等转声音的任务收手——紧接着喊停。
            rig.source.holdDeliveries()
            session.record(Self.pcm(640))
            try await waitUntil("一块正卡在内容源手里") { rig.source.isHoldingADelivery }
            if let newRate { rig.source.want(newRate) } else { rig.source.release() }
            // 等看守任务接到这一句、叫停了转声音的任务（卡着的那一块看得到自己所在的任务被叫停）——这之后
            // 它就在等那个任务收手——再喊停。
            try await waitUntil("看守任务已经叫停了转声音的任务") { rig.source.heldDeliveryWasCancelled }
            run.cancel()
            try await waitUntil("会话拆了") { session.log == ["start 16000", "teardown"] }
            rig.source.releaseDeliveries()
            try await waitUntil("收工") { run.isFinished }

            XCTAssertEqual(
                session.log, ["start 16000", "teardown"], "会话已经在收尾：不再另叫停录，也不按新的采样率再开")
            XCTAssertEqual(
                rig.microphoneNotes, ["started rate=16000", "stopped rate=16000 chunks=1 why=ended"])
        }
    }

    func testTheCastDoesNotMoveOnWhileTheSessionIsStillBeingAskedToStopRecording() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        rig.source.want(16000)
        let session = rig.sink.sessions[0]
        try await waitUntil("开录") { session.log == ["start 16000"] }

        // 停录停得慢（往车机发停录的那一下还没回来），这时候喊停。
        session.holdStops()
        rig.source.release()
        try await waitUntil("正在停录") { session.log == ["start 16000", "stop"] }
        run.cancel()
        try await waitUntil("会话拆了") { session.log == ["start 16000", "stop", "teardown"] }
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(run.isFinished, "对这条会话的那一下调用还没回来：编排器等着，不往下走")

        session.releaseStops()
        try await waitUntil("停录回来了才收工") { run.isFinished }
        XCTAssertEqual(session.log, ["start 16000", "stop", "teardown"])
        XCTAssertEqual(rig.source.liveSubscriptions, 0)
    }

    func testReleasingStopsTheRecordingOnceAndNothingMoreIsDelivered() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        rig.source.want(16000)
        try await waitUntil("开录") { rig.sink.sessions[0].log == ["start 16000"] }
        let session = rig.sink.sessions[0]
        session.record(Self.pcm(700))
        try await waitUntil("一块") { rig.source.delivered.count == 1 }

        rig.source.release()
        try await waitUntil("停录") { session.log == ["start 16000", "stop"] }
        try await waitUntil("记了一笔") { rig.microphoneNotes.count == 2 }
        XCTAssertEqual(
            rig.microphoneNotes, ["started rate=16000", "stopped rate=16000 chunks=1 why=released"])

        // 再说一遍不要：不再发第二次停录。之后再说要：重新开。
        rig.source.release()
        rig.source.want(16000)
        try await waitUntil("重新开录") { session.log == ["start 16000", "stop", "start 16000"] }
        session.record(Self.pcm(640, from: 5000))
        try await waitUntil("新的一块") { rig.source.delivered.count == 2 }
        XCTAssertEqual(
            rig.source.delivered[1].pcm, Self.pcm(640, from: 5000), "上一回留着的 60 个字节不接到这一回前面")
        run.cancel()
        try await waitUntil("收工") { run.isFinished }
    }

    func testAskingForAnotherRateRestartsTheRecordingAndTheChunkSizeFollowsTheRate() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        let session = rig.sink.sessions[0]
        var expectedLog: [String] = []
        // 每一种采样率喂一整块零两个字节：交出去的恰好是一整块，零头不带到下一种采样率里。
        for (index, rate) in [16000, 8000, 44100, 48000, 24000].enumerated() {
            let chunk = MicrophoneAudio.chunkBytes(sampleRate: rate)
            if index > 0 { expectedLog.append("stop") }
            expectedLog.append("start \(rate)")
            rig.source.want(rate)
            let wanted = expectedLog
            try await waitUntil("按 \(rate) 开录") { session.log == wanted }
            session.record(Self.pcm(chunk + 2, from: index * 10_000))
            try await waitUntil("\(rate) 的一块") { rig.source.delivered.count == index + 1 }
            XCTAssertEqual(
                rig.source.delivered[index],
                MicrophoneAudio(
                    sampleRate: rate, pcm: Self.pcm(chunk, from: index * 10_000)))
        }
        XCTAssertEqual(
            rig.source.delivered.map(\.pcm.count), [640, 320, 1764, 1920, 960], "20 毫秒在各采样率下的字节数")
        run.cancel()
        try await waitUntil("收工") { run.isFinished }
    }

    func testANewSessionPicksTheRecordingUpByItselfAndTheOldOneIsNotSentAStop() async throws {
        let rig = Rig()
        // 投屏开始之前内容源就说了要：会话一建好就该开录（订阅先给当前值）。
        rig.source.want(16000)
        let run = rig.run()
        try await rig.streamOneFrame(0)
        let first = rig.sink.sessions[0]
        try await waitUntil("第一条会话上开录") { first.log == ["start 16000"] }
        first.record(Self.pcm(650))
        try await waitUntil("一块") { rig.source.delivered.count == 1 }

        let timersBefore = rig.clock.pendingCount
        first.reportClosed()
        try await waitUntil("第一条会话拆掉，进入退避") {
            first.log.last == "teardown" && rig.clock.pendingCount == timersBefore + 1
        }
        XCTAssertEqual(first.log, ["start 16000", "teardown"], "会话没了不另发停录：收尾自己知道该不该发")
        XCTAssertEqual(rig.source.liveSubscriptions, 0, "旧会话的那一处订阅退掉了")

        rig.clock.advance(by: .milliseconds(200))
        try await waitUntil("重连成功") { rig.sink.sessions.count == 2 }
        let second = rig.sink.sessions[1]
        try await waitUntil("新会话上自己重新开录") { second.log == ["start 16000"] }
        second.record(Self.pcm(640, from: 3000))
        try await waitUntil("新会话的一块") { rig.source.delivered.count == 2 }
        XCTAssertEqual(
            rig.source.delivered[1].pcm, Self.pcm(640, from: 3000), "旧会话留着的 10 个字节不接到新会话前面")
        XCTAssertEqual(
            rig.microphoneNotes,
            ["started rate=16000", "stopped rate=16000 chunks=1 why=ended", "started rate=16000"])
        XCTAssertEqual(rig.source.subscriptionCount, 2)

        run.cancel()
        try await waitUntil("收工") { run.isFinished }
    }

    /// 接收端自己明说它没有麦克风（亿连车机握手里报的 `supportMic` 是假）：给人看的那个状态从这条会话一开始
    /// 就是「它说没有」，不是「没在送」——那像是随时能开。内容源来要、接收端不给录之后也还是这一句；会话没了
    /// 回到「没在送」。没说的接收端照旧是「没在送」（上面 `testTheUplinkStateFollowsTheRecording`）。
    func testAReceiverThatSaysItHasNoMicrophoneShowsSoInsteadOfOff() async throws {
        let rig = Rig(sink: RecordingSink(hasMicrophone: false, says: false))
        let run = rig.run()
        try await rig.streamOneFrame(0)
        let coordinator = rig.coordinator
        try await waitUntil("一开始就写着它说没有") { await coordinator.microphoneUplink == .receiverHasNone }
        rig.source.want(16000)
        try await waitUntil("问过、没给录，记了一笔") { rig.microphoneNotes == ["unavailable rate=16000"] }
        let afterAsking = await coordinator.microphoneUplink
        XCTAssertEqual(afterAsking, .receiverHasNone)
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        let afterwards = await coordinator.microphoneUplink
        XCTAssertNil(afterwards, "这一次投屏完了：不再说")
    }

    func testAReceiverWithoutAMicrophoneIsNotedAndTheCastGoesOn() async throws {
        let rig = Rig(sink: RecordingSink(hasMicrophone: false))
        let run = rig.run()
        try await rig.streamOneFrame(0)
        rig.source.want(16000)
        try await waitUntil("问过接收端") { rig.sink.sessions[0].log == ["start 16000"] }
        try await waitUntil("记了一笔") { rig.microphoneNotes == ["unavailable rate=16000"] }
        try await rig.streamOneFrame(1)

        // 没录上的不用停。
        rig.source.release()
        rig.source.want(8000)
        try await waitUntil("换个采样率再问一次") { rig.sink.sessions[0].log == ["start 16000", "start 8000"] }
        try await waitUntil("又记一笔") {
            rig.microphoneNotes == ["unavailable rate=16000", "unavailable rate=8000"]
        }
        XCTAssertEqual(rig.source.delivered, [])
        rig.source.finish()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertEqual(rig.sink.sessions[0].log, ["start 16000", "start 8000", "teardown"])
    }

    func testStoppingTheCastStopsTheRelayEvenIfTheReceiverKeepsTheRecordingOpen() async throws {
        let rig = Rig(sink: RecordingSink(leavesRecordingOpenAtTeardown: true))
        let run = rig.run()
        try await rig.streamOneFrame(0)
        rig.source.want(16000)
        let session = rig.sink.sessions[0]
        try await waitUntil("开录") { session.log == ["start 16000"] }
        session.record(Self.pcm(640))
        try await waitUntil("一块") { rig.source.delivered.count == 1 }

        run.cancel()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertEqual(session.log, ["start 16000", "teardown"])
        XCTAssertEqual(rig.source.liveSubscriptions, 0)
        XCTAssertEqual(rig.microphoneNotes, ["started rate=16000", "stopped rate=16000 chunks=1 why=ended"])

        // `run` 返回时转声音的任务已经收了：这之后车机再送来的没有人接。
        session.record(Self.pcm(640, from: 640))
        session.record(Self.pcm(640, from: 1280))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(rig.source.delivered.count, 1)
    }

    func testASourceThatStopsReportingKeepsWhatItLastSaidUntilTheSessionEnds() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        rig.source.want(16000)
        let session = rig.sink.sessions[0]
        try await waitUntil("开录") { session.log == ["start 16000"] }
        rig.source.stopReporting()
        session.record(Self.pcm(1280))
        try await waitUntil("照旧录着") { rig.source.delivered.count == 2 }
        XCTAssertEqual(session.log, ["start 16000"])

        run.cancel()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertEqual(session.log, ["start 16000", "teardown"])
        XCTAssertEqual(rig.microphoneNotes, ["started rate=16000", "stopped rate=16000 chunks=2 why=ended"])
    }

    func testTheCarEndingTheRecordingByItselfIsNotedAndTheLaterReleaseStillStopsOnce() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        rig.source.want(16000)
        let session = rig.sink.sessions[0]
        try await waitUntil("开录") { session.log == ["start 16000"] }
        session.record(Self.pcm(1930))
        try await waitUntil("三块") { rig.source.delivered.count == 3 }

        session.endRecording()
        try await waitUntil("记下车机自己不录了") {
            rig.microphoneNotes == ["started rate=16000", "finished rate=16000 chunks=3"]
        }
        rig.source.release()
        try await waitUntil("停录") { session.log == ["start 16000", "stop"] }
        try await waitUntil("记了一笔") { rig.microphoneNotes.count == 3 }
        XCTAssertEqual(rig.microphoneNotes.last, "stopped rate=16000 chunks=3 why=released")

        // 被叫停过一次之后重新开的那一次，车机又自己不录了：照样认得出来（上一次的「叫停过」不带到这一次）。
        rig.source.want(16000)
        try await waitUntil("重新开录") { session.log == ["start 16000", "stop", "start 16000"] }
        session.record(Self.pcm(640))
        try await waitUntil("又一块") { rig.source.delivered.count == 4 }
        session.endRecording()
        try await waitUntil("又记下车机自己不录了") {
            rig.microphoneNotes.suffix(2) == ["started rate=16000", "finished rate=16000 chunks=1"]
        }
        try await rig.streamOneFrame(1)
        run.cancel()
        try await waitUntil("收工") { run.isFinished }
        XCTAssertEqual(
            rig.microphoneNotes,
            [
                "started rate=16000", "finished rate=16000 chunks=3",
                "stopped rate=16000 chunks=3 why=released",
                "started rate=16000", "finished rate=16000 chunks=1", "stopped rate=16000 chunks=1 why=ended",
            ])
    }

    func testARateTooLowToMakeAChunkIsTreatedAsUnavailableWithoutAskingTheReceiver() async throws {
        let rig = Rig()
        let run = rig.run()
        try await rig.streamOneFrame(0)
        XCTAssertEqual(MicrophoneAudio.chunkBytes(sampleRate: 49), 0)
        rig.source.want(49)
        try await waitUntil("记了一笔") { rig.microphoneNotes == ["unavailable rate=49"] }
        XCTAssertEqual(rig.sink.sessions[0].log, [])
        rig.source.want(0)
        try await waitUntil("又记一笔") { rig.microphoneNotes == ["unavailable rate=49", "unavailable rate=0"] }
        XCTAssertEqual(rig.sink.sessions[0].log, [])
        run.cancel()
        try await waitUntil("收工") { run.isFinished }
    }
}
