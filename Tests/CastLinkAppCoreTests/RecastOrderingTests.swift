import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 带种子的随机源（SplitMix64）：同一个种子每次给出同一串数，用例败了能照原样重放。
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

/// 一个可以把「拆会话」卡住的接收端：`connect` 当场成功，`teardown` 等用例放行才返回。
/// 它数着同时活着的会话：上一条还没拆完就又连了一条，记一笔（真的接收端这时会撞端口）。
private final class GatedSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("gated")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, wantsAudio: false, sendsInput: false)

    private let lock = NSLock()
    private var peers: [String] = []
    private var live = 0
    private var overlapped = false
    private var begun = 0
    private var done = 0
    private var holding = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let listed: AsyncThrowingStream<PeerEvent, any Error>
    private let listing: AsyncThrowingStream<PeerEvent, any Error>.Continuation

    init() {
        (listed, listing) = AsyncThrowingStream<PeerEvent, any Error>.makeStream()
    }

    /// 设备列表里的变化由用例来报（只支持订阅一次）。
    func report(_ event: PeerEvent) { listing.yield(event) }

    /// 查找以这个错误结束（比如没有本地网络权限）。
    func failListing(_ error: any Error) { listing.finish(throwing: error) }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> { listed }

    /// 依次连过的接收端。
    var connects: [String] { lock.withLock { peers } }
    /// 有没有出现过「上一条会话还没拆完，新的一条已经连上」。
    var sawOverlap: Bool { lock.withLock { overlapped } }
    var teardownsBegun: Int { lock.withLock { begun } }
    var teardownsDone: Int { lock.withLock { done } }

    /// 之后的拆会话都卡住，直到 `releaseTeardowns()`。
    func holdTeardowns() { lock.withLock { holding = true } }

    func releaseTeardowns() {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding = false
            defer { waiters = [] }
            return waiters
        }
        parked.forEach { $0.resume() }
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        lock.withLock {
            if live > 0 { overlapped = true }
            live += 1
            peers.append(peer.id)
        }
        return Session(owner: self)
    }

    fileprivate func tearDown() async {
        lock.withLock { begun += 1 }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let proceed = lock.withLock { () -> Bool in
                if !holding { return true }
                waiters.append(continuation)
                return false
            }
            if proceed { continuation.resume() }
        }
        lock.withLock {
            live -= 1
            done += 1
        }
    }

    private struct Session: SinkSession {
        let owner: GatedSink
        let negotiated = NegotiatedFormat(
            width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
        let inputEvents = AsyncStream<InputEvent> { _ in }

        func send(_ frame: MediaFrame) async throws {}
        func teardown() async { await owner.tearDown() }
    }
}

/// 后台跑一段，记下它返回了没有、有没有抛错。
private final class Completion: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var failure: (any Error)?

    init(_ work: @escaping @Sendable () async throws -> Void) {
        Task {
            do {
                try await work()
            } catch {
                self.lock.withLock { self.failure = error }
            }
            self.lock.withLock { self.finished = true }
        }
    }

    var isDone: Bool { lock.withLock { finished } }
    var error: (any Error)? { lock.withLock { failure } }
}

/// 上一次投屏还在收尾时用户又点了别的：新的投屏等它拆完再开始；后点的让先点的作废。
final class RecastOrderingTests: XCTestCase {
    private struct Rig {
        let sink = GatedSink()
        let controller: CastController

        init() {
            let sources = [
                SourceOption(id: SourceID("recording")) { RecordingSource(frameCount: 1, keepOpen: true) }
            ]
            controller = CastController(
                CastEnvironment(
                    runtime: RuntimeEnv(
                        clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric()),
                    sinks: [sink], sources: sources, store: InMemoryKeyValueStore()))
        }

        func cast(_ host: String) async throws {
            try await controller.cast(toHost: host, port: 7000, via: sink.id)
        }

        /// 设备列表里此刻有没有这一台。
        func lists(_ id: String) async -> Bool {
            await controller.snapshot.receivers.rows.contains { $0.peer.id == id }
        }

        /// 等这一下「投 host」的点按被控制器记下：它排在上一次收尾后面时，快照里显示成正在连接它。
        func waitUntilQueued(_ host: String, file: StaticString = #filePath, line: UInt = #line) async throws
        {
            try await waitUntil("投 \(host) 的点按已经排上", file: file, line: line) {
                let session = await controller.snapshot.session
                return session?.peer.id == "\(host):7000" && session?.phase == .connecting
            }
        }

        func waitUntilStreaming(to host: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            try await waitUntil("投到 \(host) 出画面", file: file, line: line) {
                let session = await controller.snapshot.session
                guard case .streaming? = session?.phase else { return false }
                return session?.peer.id == "\(host):7000"
            }
        }

        /// 第一次投屏出画面之后点停止，拆会话卡住。返回还没返回的那次停止。
        func stopAndHoldTheTeardown() async throws -> Task<Void, Never> {
            try await cast("car-a")
            try await waitUntilStreaming(to: "car-a")
            sink.holdTeardowns()
            let controller = controller
            let stopping = Task { await controller.stopCasting() }
            try await waitUntil("拆会话已经开始") { sink.teardownsBegun == 1 }
            return stopping
        }
    }

    func testANewCastWaitsForThePreviousStopToFinishTearingDown() async throws {
        let rig = Rig()
        let stopping = try await rig.stopAndHoldTheTeardown()
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.session, "点了停止，界面当场回到没在投")

        let recast = Completion { try await rig.cast("car-b") }
        try await rig.waitUntilQueued("car-b")
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(rig.sink.connects, ["car-a:7000"], "上一条会话还没拆完：新的一次还没去连")
        XCTAssertFalse(recast.isDone, "新的一次还在等")
        let waiting = await rig.controller.snapshot.session
        XCTAssertEqual(waiting?.source, SourceID("recording"))

        rig.sink.releaseTeardowns()
        await stopping.value
        try await waitUntil("新的一次投屏开始了") { recast.isDone }
        XCTAssertNil(recast.error)
        try await rig.waitUntilStreaming(to: "car-b")
        XCTAssertEqual(rig.sink.connects, ["car-a:7000", "car-b:7000"])
        XCTAssertFalse(rig.sink.sawOverlap, "两条会话没有同时活着过")
        let failure = await rig.controller.snapshot.lastFailure
        XCTAssertNil(failure)
        await rig.controller.stopCasting()
        XCTAssertEqual(rig.sink.teardownsDone, 2)
    }

    /// 排着队等上一次收尾的投屏，被随后的「停止」作废：拆完之后什么都不该再连。
    func testStoppingWithdrawsACastThatIsStillWaiting() async throws {
        let rig = Rig()
        let stopping = try await rig.stopAndHoldTheTeardown()
        let recast = Completion { try await rig.cast("car-b") }
        try await rig.waitUntilQueued("car-b")
        let controller = rig.controller
        let secondStop = Completion { await controller.stopCasting() }
        try await waitUntil("停止被记下：排队的那一台从快照里收掉") { await controller.snapshot.session == nil }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(secondStop.isDone, "第二次停止也要等到会话拆完才返回")

        rig.sink.releaseTeardowns()
        await stopping.value
        try await waitUntil("排队的那次投屏返回了") { recast.isDone }
        try await waitUntil("第二次停止返回了") { secondStop.isDone }
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(rig.sink.connects, ["car-a:7000"], "被停止作废的那次没有去连")
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(rig.sink.teardownsDone, 1)
    }

    /// 排着队的时候用户改投另一台：只连后点的那一台。
    func testALaterCastReplacesAnEarlierOneThatIsStillWaiting() async throws {
        let rig = Rig()
        let stopping = try await rig.stopAndHoldTheTeardown()
        let first = Completion { try await rig.cast("car-b") }
        try await rig.waitUntilQueued("car-b")
        let second = Completion { try await rig.cast("car-c") }
        try await rig.waitUntilQueued("car-c")
        XCTAssertEqual(rig.sink.connects, ["car-a:7000"])

        rig.sink.releaseTeardowns()
        await stopping.value
        try await waitUntil("先点的那次返回了") { first.isDone }
        try await waitUntil("后点的那次返回了") { second.isDone }
        try await rig.waitUntilStreaming(to: "car-c")
        XCTAssertEqual(rig.sink.connects, ["car-a:7000", "car-c:7000"], "先点的那台没有连过")
        XCTAssertFalse(rig.sink.sawOverlap)
        await rig.controller.stopCasting()
        XCTAssertEqual(rig.sink.teardownsDone, 2)
    }

    /// 在投的时候直接改投另一台（没有先点停止）：同样是先拆完旧的再连新的。
    func testCastingToAnotherReceiverWhileStreamingTearsTheOldOneDownFirst() async throws {
        let rig = Rig()
        try await rig.cast("car-a")
        try await rig.waitUntilStreaming(to: "car-a")
        rig.sink.holdTeardowns()
        let recast = Completion { try await rig.cast("car-b") }
        try await waitUntil("旧会话开始拆") { rig.sink.teardownsBegun == 1 }
        try await rig.waitUntilQueued("car-b")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.sink.connects, ["car-a:7000"], "旧的没拆完，新的不连")
        let ending = await rig.controller.snapshot.lastEnding
        XCTAssertEqual(ending?.cause, .stoppedInApp, "旧的那一次记成在 App 里停的")

        rig.sink.releaseTeardowns()
        try await waitUntil("改投返回了") { recast.isDone }
        try await rig.waitUntilStreaming(to: "car-b")
        XCTAssertFalse(rig.sink.sawOverlap)
        await rig.controller.stopCasting()
    }

    /// 乱点一气：上一次还在收尾时连着点几下（投这台、投那台、停止，随机），放行之后——
    /// 任何时候都没有两条会话同时活着；排队的那些里只有最后点的那一下算数。
    func testRapidTapsNeverOverlapSessionsAndOnlyTheLastOneCounts() async throws {
        for round in 0..<40 {
            // 每一轮怎么点由轮次号定死：败了看是第几轮，就能照原样重放。
            var generator = SeededGenerator(seed: UInt64(round))
            let rig = Rig()
            let controller = rig.controller
            let stopping = try await rig.stopAndHoldTheTeardown()
            var taps: [Completion] = []
            // 最后一下算数的点按：投哪一台；nil 表示是停止。
            var last: String?
            for index in 0..<Int.random(in: 2...6, using: &generator) {
                // 每点一下都等控制器记下它再点下一下，点按的先后才是确定的。停止只有在有投屏排着队时才看得出
                // 被记下了（排队的那一台从快照里收掉），所以没有投屏排着时这一下一定是投屏。
                if last == nil || Bool.random(using: &generator) {
                    let host = "car-\(index)"
                    taps.append(Completion { try await rig.cast(host) })
                    try await rig.waitUntilQueued(host)
                    last = host
                } else {
                    taps.append(Completion { await controller.stopCasting() })
                    try await waitUntil("第 \(round) 轮：停止被记下") { await controller.snapshot.session == nil }
                    last = nil
                }
            }
            XCTAssertEqual(rig.sink.connects, ["car-a:7000"], "第 \(round) 轮：放行之前谁都没去连")

            rig.sink.releaseTeardowns()
            await stopping.value
            let issued = taps
            try await waitUntil("第 \(round) 轮：每一下点按都返回了") { issued.allSatisfy(\.isDone) }
            if let last {
                try await rig.waitUntilStreaming(to: last)
                XCTAssertEqual(rig.sink.connects, ["car-a:7000", "\(last):7000"], "第 \(round) 轮：只连了最后点的那一台")
            } else {
                try await Task.sleep(nanoseconds: 20_000_000)
                let session = await controller.snapshot.session
                XCTAssertNil(session, "第 \(round) 轮：最后点的是停止")
                XCTAssertEqual(rig.sink.connects, ["car-a:7000"], "第 \(round) 轮：排过队的都没去连")
            }
            XCTAssertFalse(rig.sink.sawOverlap, "第 \(round) 轮：两条会话同时活着过")
            XCTAssertNil(issued.compactMap(\.error).first, "第 \(round) 轮：点按不该抛错")
            await controller.stopCasting()
            XCTAssertEqual(rig.sink.teardownsDone, rig.sink.connects.count, "第 \(round) 轮：连过几条就拆了几条")
        }
    }

    /// 上次用的接收端在收尾期间重新出现：自动连接让着收尾，不在这时候插进来（插进来就是两条会话抢同一批端口）。
    func testAutoConnectDoesNotCutInWhileTheOldSessionIsStillTearingDown() async throws {
        let rig = Rig()
        let controller = rig.controller
        let remembered = DiscoveredPeer(
            id: "car-a:7000", name: "记住的车机", sinkID: rig.sink.id, identity: "huid-a")
        await controller.startDiscovery()
        rig.sink.report(.appeared(remembered))
        try await waitUntil("车机列出来") { await rig.lists(remembered.id) }
        let rows = await controller.snapshot.receivers.rows
        let row = try XCTUnwrap(rows.first)
        await controller.cast(to: row)
        try await rig.waitUntilStreaming(to: "car-a")
        try await waitUntil("出了画面就记成上次用的") { await controller.snapshot.lastReceiver != nil }

        // 车机从列表里消失再出现：自动连接重新上膛。
        rig.sink.report(.disappeared(id: remembered.id))
        try await waitUntil("车机从列表里消失") { !(await rig.lists(remembered.id)) }

        // 用户改投另一台；旧会话拆得慢，新的一次排着队。
        rig.sink.holdTeardowns()
        let recast = Completion { try await rig.cast("car-b") }
        try await rig.waitUntilQueued("car-b")

        // 这时候上次用的那台又出现了。
        rig.sink.report(.appeared(remembered))
        try await waitUntil("车机又列出来") { await rig.lists(remembered.id) }
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(rig.sink.connects, ["car-a:7000"], "收尾期间没有自动连回去")
        let waiting = await controller.snapshot.session
        XCTAssertEqual(waiting?.peer.id, "car-b:7000", "快照里仍是用户点的那一台")

        rig.sink.releaseTeardowns()
        try await waitUntil("改投返回了") { recast.isDone }
        try await rig.waitUntilStreaming(to: "car-b")
        XCTAssertEqual(rig.sink.connects, ["car-a:7000", "car-b:7000"])
        XCTAssertFalse(rig.sink.sawOverlap)
        await controller.stopCasting()
    }

    /// 连着点两次停止：两次都等到会话拆完才返回。
    func testTwoStopsBothReturnOnlyAfterTheSessionIsTornDown() async throws {
        let rig = Rig()
        let stopping = try await rig.stopAndHoldTheTeardown()
        let controller = rig.controller
        let again = Completion { await controller.stopCasting() }
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(again.isDone)
        XCTAssertEqual(rig.sink.teardownsDone, 0)

        rig.sink.releaseTeardowns()
        await stopping.value
        try await waitUntil("第二次停止返回了") { again.isDone }
        XCTAssertEqual(rig.sink.teardownsDone, 1)
        XCTAssertEqual(rig.sink.teardownsBegun, 1, "同一条会话只拆一次")
    }
}
