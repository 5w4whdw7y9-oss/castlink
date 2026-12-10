import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 后台把一条连接读到底，记下每一块；用例轮询它，读不到也不会挂住。
final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var ended = false

    init(_ transport: any Transport) {
        let stream = transport.incoming
        Task {
            for await chunk in stream { lock.withLock { chunks.append(chunk) } }
            lock.withLock { ended = true }
        }
    }

    var bytes: Data { lock.withLock { chunks.reduce(into: Data()) { $0.append($1) } } }
    var sizes: [Int] { lock.withLock { chunks.map(\.count) } }
    var count: Int { lock.withLock { chunks.reduce(0) { $0 + $1.count } } }
    var isEnded: Bool { lock.withLock { ended } }
}

/// 记一次 send 的结局（在后台任务里发，用例不被它挂住）。
final class SendOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, any Error>?

    init(_ transport: any Transport, _ data: Data) {
        Task {
            do {
                try await transport.send(data)
                lock.withLock { result = .success(()) }
            } catch {
                lock.withLock { result = .failure(error) }
            }
        }
    }

    var isDone: Bool { lock.withLock { result != nil } }
    var succeeded: Bool { lock.withLock { if case .success = result { return true } else { return false } } }
    var error: TransportError? {
        lock.withLock {
            if case .failure(let error) = result { return error as? TransportError } else { return nil }
        }
    }
}

/// 底层网络，连出去的连接上的 `send` 可以被用例按住：按住期间挂着，放开之后照常发出去。
/// 用来把装饰器里往底层转发的那个任务停在半路。
final class HeldSendFabric: TransportFabric, @unchecked Sendable {
    private let base: InMemoryFabric
    private let lock = NSLock()
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ base: InMemoryFabric) { self.base = base }

    /// 正挂在 `send` 上的调用数。
    var waitingSends: Int { lock.withLock { waiting.count } }

    func hold() { lock.withLock { held = true } }

    func release() {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            held = false
            defer { waiting = [] }
            return waiting
        }
        parked.forEach { $0.resume() }
    }

    fileprivate func pass() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let park = lock.withLock { () -> Bool in
                if held { waiting.append(continuation) }
                return held
            }
            if !park { continuation.resume() }
        }
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        HeldSendTransport(try await base.connect(to: endpoint), gate: self)
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        try base.listen(on: endpoint)
    }

    private final class HeldSendTransport: Transport, @unchecked Sendable {
        private let base: any Transport
        private let gate: HeldSendFabric

        init(_ base: any Transport, gate: HeldSendFabric) {
            self.base = base
            self.gate = gate
        }

        var incoming: AsyncStream<Data> { base.incoming }

        func send(_ data: Data) async throws {
            await gate.pass()
            try await base.send(data)
        }

        func close() async { await base.close() }
    }
}

/// 装饰器自身的行为：每一种故障做了它说的事，别的不动。
final class FaultInjectingFabricTests: XCTestCase {
    private struct Pair {
        let fabric: FaultInjectingFabric
        let clock: VirtualClock
        /// 被装饰的一端（「本端」）。
        let near: any Transport
        /// 没装饰的对端。
        let far: any Transport
        let listener: any TransportListener
        var link: FaultyLink { fabric.links()[0] }

        /// 同一个对端上再连一条。
        func connectAnother() async throws -> (near: any Transport, far: any Transport) {
            let near = try await fabric.connect(to: TransportEndpoint("peer:1"))
            let listener = self.listener
            let far = try await withTimeout("对端接到又一条连接", seconds: 10) { () -> any Transport in
                for await transport in listener.connections { return transport }
                throw TransportError.closed
            }
            return (near, far)
        }
    }

    /// - Parameter backstop: 没人拨钟时宽限期由台子收场的门限。给了的话，台子那一句话收进 `notices`，不往标准
    ///   错误打（核兜底本身的用例每一遍都会触发它，打出来的话门禁每一遍都要列一次）。
    private func makePair(
        _ faults: LinkFaults = .none, seed: UInt64 = 1, backstop: GraceBackstop? = nil, notices: Lines? = nil
    ) async throws -> Pair {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock, seed: seed)
        if let backstop { fabric.graceBackstop = backstop }
        if let notices { fabric.graceBackstopNotice = { notices.add($0) } }
        fabric.inject(faults)
        let listener = try base.listen(on: TransportEndpoint("peer:1"))
        let near = try await fabric.connect(to: TransportEndpoint("peer:1"))
        let far = try await withTimeout("对端接到连接", seconds: 10) { () -> any Transport in
            for await transport in listener.connections { return transport }
            throw TransportError.closed
        }
        return Pair(fabric: fabric, clock: clock, near: near, far: far, listener: listener)
    }

    /// 等到装饰器手里除了「用例自己还拿着的连接对象」之外什么都不剩。
    private func waitUntilNothingIsLeft(
        _ fabric: FaultInjectingFabric, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil("\(what)：\(fabric.census)；\(fabric.leftovers())", file: file, line: line) {
            var census = fabric.census
            census.retainedLinks = 0
            return census.isQuiet
        }
    }

    private func assertSendFails(
        _ transport: any Transport, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let outcome = SendOutcome(transport, Data([1]))
        try? await waitUntil("\(what)：send 应当返回", file: file, line: line) { outcome.isDone }
        XCTAssertEqual(outcome.error, .closed, what, file: file, line: line)
    }

    // MARK: 不注入故障时，行为与真适配器一致

    func testBytesFlowBothWaysInOrder() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        for index in 0..<50 { try await pair.near.send(Data([UInt8(index)])) }
        for index in 0..<50 { try await pair.far.send(Data([UInt8(100 + index)])) }
        try await waitUntil("两个方向都到齐") { nearInbox.count == 50 && farInbox.count == 50 }
        XCTAssertEqual(farInbox.bytes, Data((0..<50).map { UInt8($0) }))
        XCTAssertEqual(nearInbox.bytes, Data((0..<50).map { UInt8(100 + $0) }))
    }

    func testOwnCloseEndsBothStreamsAndLaterSendsThrow() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data("last words".utf8))
        await pair.near.close()
        try await waitUntil("两端的流都结束") { nearInbox.isEnded && farInbox.isEnded }
        XCTAssertEqual(farInbox.bytes, Data("last words".utf8), "close 之前发出的数据要送达")
        await assertSendFails(pair.near, "自己 close 之后")
        XCTAssertEqual(pair.link.summary.fate, .closedLocally)
    }

    func testSendThrowsOnceThePeerHasClosed() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        try await pair.far.send(Data("bye".utf8))
        await pair.far.close()
        try await waitUntil("本端读到流结束") { nearInbox.isEnded }
        XCTAssertEqual(nearInbox.bytes, Data("bye".utf8))
        await assertSendFails(pair.near, "对端关闭之后")
        XCTAssertEqual(pair.link.summary.fate, .peerEnded)
    }

    func testConcurrentSendsDoNotInterleaveEvenWhenChunked() async throws {
        var faults = LinkFaults()
        faults.outboundChunking = .random(1...97)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        let blockSize = 4096
        let senders = 8
        let near = pair.near
        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in 0..<senders {
                group.addTask { try await near.send(Data(repeating: UInt8(id + 1), count: blockSize)) }
            }
            try await group.waitForAll()
        }
        try await waitUntil("对端收齐") { farInbox.count == blockSize * senders }
        let stream = farInbox.bytes
        var seen = Set<UInt8>()
        for block in 0..<senders {
            let slice = stream[(block * blockSize)..<((block + 1) * blockSize)]
            XCTAssertTrue(slice.allSatisfy { $0 == slice.first }, "第 \(block) 块里混进了别的 send 的字节")
            seen.insert(slice.first ?? 0)
        }
        XCTAssertEqual(seen.count, senders)
        XCTAssertGreaterThan(farInbox.sizes.count, senders, "应当确实被切成了小块")
    }

    // MARK: 分块

    func testChunkingKeepsTheBytesAndFollowsTheSeed() async throws {
        let payload = Data((0..<2000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        func run(seed: UInt64) async throws -> (inbound: [Int], outbound: [Int]) {
            var faults = LinkFaults()
            faults.inboundChunking = .random(1...64)
            faults.outboundChunking = .random(1...64)
            let pair = try await makePair(faults, seed: seed)
            let nearInbox = Inbox(pair.near)
            let farInbox = Inbox(pair.far)
            try await pair.far.send(payload)
            try await pair.near.send(payload)
            try await waitUntil("两个方向都到齐") {
                nearInbox.count == payload.count && farInbox.count == payload.count
            }
            XCTAssertEqual(nearInbox.bytes, payload, "切块不能改内容")
            XCTAssertEqual(farInbox.bytes, payload)
            XCTAssertTrue(nearInbox.sizes.allSatisfy { (1...64).contains($0) })
            XCTAssertTrue(farInbox.sizes.allSatisfy { (1...64).contains($0) })
            return (nearInbox.sizes, farInbox.sizes)
        }
        let first = try await run(seed: 42)
        let again = try await run(seed: 42)
        let other = try await run(seed: 43)
        XCTAssertEqual(first.inbound, again.inbound, "同一个种子，入站的切法一样")
        XCTAssertEqual(first.outbound, again.outbound, "同一个种子，出站的切法一样")
        XCTAssertNotEqual(first.inbound, other.inbound, "换一个种子，切法不同")
        XCTAssertNotEqual(first.inbound, first.outbound, "两个方向各有各的随机序列")
    }

    func testFixedChunkingSplitsEveryWrite() async throws {
        var faults = LinkFaults()
        faults.inboundChunking = .fixed(3)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        try await pair.far.send(Data([1, 2, 3, 4, 5, 6, 7]))
        try await waitUntil("到齐") { nearInbox.count == 7 }
        XCTAssertEqual(nearInbox.sizes, [3, 3, 1])
        XCTAssertEqual(pair.link.summary.receives, 1, "对端只发了一次")
        XCTAssertEqual(pair.link.summary.bytesReceived, 7)
    }

    // MARK: 时延与抖动

    func testLatencyHoldsDataUntilItsTimeAndKeepsOrder() async throws {
        var faults = LinkFaults()
        faults.latency = .milliseconds(50)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        for index in 0..<5 { try await pair.near.send(Data([UInt8(index)])) }
        for index in 0..<5 { try await pair.far.send(Data([UInt8(50 + index)])) }
        try await waitUntil("十块数据都在时延里排着") { pair.fabric.census.queuedChunks == 10 }
        pair.clock.advance(by: .milliseconds(49))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(farInbox.count + nearInbox.count, 0, "没到点的数据不能先到")
        pair.clock.advance(by: .milliseconds(1))
        try await waitUntil("到点后全部送达") { farInbox.count == 5 && nearInbox.count == 5 }
        XCTAssertEqual(farInbox.bytes, Data([0, 1, 2, 3, 4]))
        XCTAssertEqual(nearInbox.bytes, Data([50, 51, 52, 53, 54]))
        XCTAssertEqual(pair.fabric.census.queuedChunks, 0)
    }

    /// 先后发出的两块各等各的时延：前一块到点时，后一块不能跟着提前放行。
    func testEachChunkWaitsForItsOwnDueTime() async throws {
        var faults = LinkFaults()
        faults.latency = .milliseconds(50)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data([1]))
        try await pair.far.send(Data([11]))
        try await waitUntil("第一批排上") { pair.fabric.census.queuedChunks == 2 }
        pair.clock.advance(by: .milliseconds(30))
        try await pair.near.send(Data([2]))
        try await pair.far.send(Data([12]))
        try await waitUntil("第二批排上") { pair.fabric.census.queuedChunks == 4 }

        pair.clock.advance(by: .milliseconds(20))  // 第 50 毫秒：只有第一批到点
        try await waitUntil("第一批送达") { farInbox.count == 1 && nearInbox.count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(farInbox.bytes, Data([1]), "第二块要到第 80 毫秒才到点")
        XCTAssertEqual(nearInbox.bytes, Data([11]))
        XCTAssertEqual(pair.fabric.census.queuedChunks, 2)

        pair.clock.advance(by: .milliseconds(30))  // 第 80 毫秒
        try await waitUntil("第二批送达") { farInbox.count == 2 && nearInbox.count == 2 }
        XCTAssertEqual(farInbox.bytes, Data([1, 2]))
        XCTAssertEqual(nearInbox.bytes, Data([11, 12]))
    }

    // MARK: 只有来的那一头慢

    /// 单向时延只压对端发来的：本端发出去的当场到，对端发来的到点才交上来，次序不乱。
    func testInboundLatencyHoldsBackOnlyWhatThePeerSends() async throws {
        var faults = LinkFaults()
        faults.inboundLatency = .milliseconds(50)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        for index in 0..<3 { try await pair.near.send(Data([UInt8(index)])) }
        try await waitUntil("本端发的不等，当场到") { farInbox.count == 3 }
        for index in 0..<3 { try await pair.far.send(Data([UInt8(50 + index)])) }
        try await waitUntil("对端发来的三块在时延里排着") { pair.fabric.census.queuedChunks == 3 }
        pair.clock.advance(by: .milliseconds(49))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(nearInbox.count, 0, "没到点的不能先交上来")
        pair.clock.advance(by: .milliseconds(1))
        try await waitUntil("到点后交上来") { nearInbox.count == 3 }
        XCTAssertEqual(nearInbox.bytes, Data([50, 51, 52]))
        XCTAssertEqual(farInbox.bytes, Data([0, 1, 2]))
        XCTAssertEqual(pair.fabric.census.queuedChunks, 0)
    }

    /// 单向时延加在双向时延之上：出去的只等双向那一份，来的两份都等。
    func testInboundLatencyAddsToTheTwoWayLatency() async throws {
        var faults = LinkFaults()
        faults.latency = .milliseconds(20)
        faults.inboundLatency = .milliseconds(30)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data([1]))
        try await pair.far.send(Data([11]))
        try await waitUntil("两块都排上") { pair.fabric.census.queuedChunks == 2 }
        pair.clock.advance(by: .milliseconds(20))
        try await waitUntil("出去的那块第 20 毫秒到") { farInbox.count == 1 }
        pair.clock.advance(by: .milliseconds(29))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(nearInbox.count, 0, "来的那块第 49 毫秒还没到点")
        pair.clock.advance(by: .milliseconds(1))
        try await waitUntil("来的那块第 50 毫秒到") { nearInbox.count == 1 }
        XCTAssertEqual(nearInbox.bytes, Data([11]))
        XCTAssertEqual(farInbox.bytes, Data([1]))
    }

    /// 对端发了、还在路上，本端就把连接关了：路上的那些不再交上来（真套接字上，关了之后才到的也没人读）。
    /// 查用例的开关 `CASTLINK_SLOW_DELIVERY_MS` 靠的就是这一条——把「对端发了」当成「这边读到了」的用例，
    /// 这时看到的和平时不一样。
    func testWhatThePeerSentIsNotHandedUpOnceThisSideClosesWhileItIsStillOnTheWay() async throws {
        var faults = LinkFaults()
        faults.inboundLatency = .milliseconds(50)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        try await pair.far.send(Data("on the way".utf8))
        try await waitUntil("对端发的在时延里排着") { pair.fabric.census.queuedChunks == 1 }
        await pair.near.close()
        XCTAssertEqual(pair.fabric.census.queuedChunks, 0, "路上的那一块随着关闭丢掉了")
        // 流到头了才说得出「再也不会交上来」；到点的那一刻也过一遍，定时器响了也没有东西可放。
        try await waitUntil("本端的流结束") { nearInbox.isEnded }
        pair.clock.advance(by: .milliseconds(50))
        try await waitUntil("内部任务都停了") { pair.fabric.census.relays == 0 }
        XCTAssertEqual(nearInbox.count, 0, "关的时候还在路上的，不再交上来")
        XCTAssertEqual(pair.fabric.census.queuedChunks, 0)
    }

    /// 对端发完就关：只有来的那一头慢的时候，结束通知也不抢在还在路上的数据前面。
    func testThePeersEndStaysBehindItsDataWhenOnlyTheInboundSideIsSlow() async throws {
        var faults = LinkFaults()
        faults.inboundLatency = .milliseconds(30)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        try await pair.far.send(Data("last words".utf8))
        await pair.far.close()
        try await waitUntil("数据和结束标记都在时延里排着") { pair.fabric.census.queuedChunks == 2 }
        XCTAssertFalse(nearInbox.isEnded, "数据还在路上，结束通知不能抢先")
        pair.clock.advance(by: .milliseconds(30))
        try await waitUntil("数据先到，然后流结束") { nearInbox.isEnded }
        XCTAssertEqual(nearInbox.bytes, Data("last words".utf8))
    }

    func testJitterNeverReordersAndFollowsTheSeed() async throws {
        func run(seed: UInt64) async throws -> [Int] {
            var faults = LinkFaults()
            faults.latency = .milliseconds(10)
            faults.jitter = .milliseconds(40)
            let pair = try await makePair(faults, seed: seed)
            let farInbox = Inbox(pair.far)
            for index in 0..<40 { try await pair.near.send(Data([UInt8(index)])) }
            try await waitUntil("都排上了") { pair.fabric.census.queuedChunks == 40 }
            // 一毫秒一毫秒地走，记下每一毫秒到了几块：这就是抖动的「指纹」。
            var arrivals: [Int] = []
            var seen = 0
            for _ in 0..<60 {
                pair.clock.advance(by: .milliseconds(1))
                let expected = 40 - pair.fabric.census.queuedChunks
                try await waitUntil("放行的数据到达对端") { farInbox.count == expected }
                arrivals.append(farInbox.count - seen)
                seen = farInbox.count
            }
            XCTAssertEqual(farInbox.bytes, Data((0..<40).map { UInt8($0) }), "抖动不能打乱次序")
            XCTAssertEqual(arrivals.prefix(9).reduce(0, +), 0, "最小时延 10ms 之前什么都不该到")
            return arrivals
        }
        let first = try await run(seed: 7)
        let again = try await run(seed: 7)
        let other = try await run(seed: 8)
        XCTAssertEqual(first, again, "同一个种子，每一块晚多久完全一样")
        XCTAssertNotEqual(first, other)
    }

    func testCloseAfterDelayedSendsStillDeliversThem() async throws {
        var faults = LinkFaults()
        faults.latency = .milliseconds(30)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data("in flight".utf8))
        await pair.near.close()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(farInbox.isEnded, "数据还在路上，结束通知不能抢先")
        pair.clock.advance(by: .milliseconds(30))
        try await waitUntil("数据先到，然后流结束") { farInbox.isEnded }
        XCTAssertEqual(farInbox.bytes, Data("in flight".utf8))
        let census = await pair.fabric.settledCensus()
        XCTAssertEqual(census.relays, 0, "收尾后内部任务都停了：\(census)")
    }

    /// 带时延的连接上，一次 send 与 close 抢跑：close 已经把出站的转发流结束了，那次 send 的后半截才排进来。
    /// 这半截不能再上线，更不能另起一条转发流——结束标记已经发过，新起的那条再也没人结束它
    /// （故障场景的清点里表现为「转发任务 1」，随机长跑约六十个种子遇到一次）。
    /// 这个时机靠并发撞不稳，所以直接把「后半截」塞进去。
    func testOutboundDataArrivingAfterCloseStartsNoNewRelay() async throws {
        var faults = LinkFaults()
        faults.latency = .milliseconds(5)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data("before".utf8))
        pair.clock.advance(by: .milliseconds(5))
        try await waitUntil("关之前发的先到") { farInbox.bytes == Data("before".utf8) }
        await pair.near.close()
        try await waitUntil("关闭送达对端") { farInbox.isEnded }

        pair.link.enqueue(.data(Data("late".utf8)), outbound: true)
        pair.clock.advance(by: .milliseconds(50))
        try await Task.sleep(nanoseconds: 20_000_000)
        let census = pair.fabric.census
        XCTAssertEqual(census.relays, 0, "关了之后不该再有转发任务：\(pair.fabric.leftovers())")
        XCTAssertEqual(census.queuedChunks, 0)
        XCTAssertEqual(farInbox.bytes, Data("before".utf8), "关了之后的数据不上线")
    }

    // MARK: 限速

    func testRateLimitMakesTheSenderWait() async throws {
        var faults = LinkFaults()
        faults.bytesPerSecond = 1000
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        let outcome = SendOutcome(pair.near, Data(repeating: 9, count: 500))
        try await waitUntil("数据已上线、发送方在等额度") { farInbox.count == 500 && pair.fabric.census.parkedSends == 1 }
        pair.clock.advance(by: .milliseconds(499))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(outcome.isDone, "500 字节按 1000 B/s 要占半秒")
        pair.clock.advance(by: .milliseconds(1))
        try await waitUntil("半秒后 send 返回") { outcome.isDone }
        XCTAssertTrue(outcome.succeeded)
    }

    /// 字节全部上线之后对端才关：这次 send 是成功的，不能因为连接随后没了就回头报错。
    /// （对端回完话立刻关连接是常事，比如亿连的邀请连接。）
    func testSendThatWasFullyDeliveredSucceedsEvenIfThePeerClosesRightAfter() async throws {
        var faults = LinkFaults()
        faults.bytesPerSecond = 1000
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        let outcome = SendOutcome(pair.near, Data(repeating: 5, count: 100))
        try await waitUntil("数据已到对端，发送方还在等额度") {
            farInbox.count == 100 && pair.fabric.census.parkedSends == 1
        }
        await pair.far.close()
        try await waitUntil("本端读到对端结束") { nearInbox.isEnded }
        pair.clock.advance(by: .milliseconds(100))
        try await waitUntil("send 返回") { outcome.isDone }
        XCTAssertTrue(outcome.succeeded, "字节都送到了，这次 send 应当算成功")
        await assertSendFails(pair.near, "之后再发")
    }

    // MARK: 发送停滞（对端不读）

    func testStalledSendContinuesWhenThePeerReadsAgain() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 10
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        let outcome = SendOutcome(pair.near, Data((0..<30).map { UInt8($0) }))
        // 「挂住了」和「那 10 个字节到了对端手里」是两件事：收的那一头是另一个任务，晚一拍才数到。挂住之后当场去数，
        // 机器一忙就数到 0（长压的快等那一路红过）。两样都等到再往下。
        try await waitUntil("发出 10 字节后挂住，那 10 个字节到了对端") {
            pair.fabric.census.parkedSends == 1 && farInbox.count == 10
        }
        XCTAssertFalse(outcome.isDone)
        pair.link.resumeSends()
        try await waitUntil("恢复后发完") { outcome.isDone }
        XCTAssertTrue(outcome.succeeded)
        try await waitUntil("对端收齐") { farInbox.count == 30 }
        XCTAssertEqual(farInbox.bytes, Data((0..<30).map { UInt8($0) }))
    }

    func testStalledSendKillsTheConnectionAfterTheLimit() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 0
        faults.sendStallLimit = .seconds(5)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        let outcome = SendOutcome(pair.near, Data([1, 2, 3]))
        try await waitUntil("send 挂住") { pair.fabric.census.parkedSends == 1 }
        pair.clock.advance(by: .milliseconds(4999))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(outcome.isDone, "没到时限，继续挂着")
        pair.clock.advance(by: .milliseconds(1))
        try await waitUntil("到时限后 send 失败") { outcome.isDone }
        XCTAssertEqual(outcome.error, .closed, "与真适配器一致：停滞超时抛 closed")
        try await waitUntil("连接作废：两端的流都结束") { nearInbox.isEnded && farInbox.isEnded }
        XCTAssertEqual(farInbox.count, 0)
        XCTAssertEqual(pair.link.summary.fate, .stallTimeout)
        await assertSendFails(pair.near, "作废之后")
    }

    func testOwnerCloseReleasesAParkedSend() async throws {
        let pair = try await makePair()
        pair.link.stallSends()
        let outcome = SendOutcome(pair.near, Data([1]))
        try await waitUntil("send 挂住") { pair.fabric.census.parkedSends == 1 }
        await pair.near.close()
        try await waitUntil("close 之后挂着的 send 立刻失败") { outcome.isDone }
        XCTAssertEqual(outcome.error, .closed)
        XCTAssertEqual(pair.fabric.census.timers, 0, "停滞时限的定时器已撤掉")
    }

    // MARK: 调用方的任务被取消（喊停）

    /// 一次在后台跑、可以取消的调用，记下它怎么结束的。
    private final class Attempt: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: Result<Void, any Error>?
        private var task: Task<Void, Never>?

        init(_ work: @escaping @Sendable () async throws -> Void) {
            task = Task { [weak self] in
                do {
                    try await work()
                    self?.settle(.success(()))
                } catch {
                    self?.settle(.failure(error))
                }
            }
        }

        private func settle(_ result: Result<Void, any Error>) { lock.withLock { outcome = result } }
        func cancel() { task?.cancel() }
        var isDone: Bool { lock.withLock { outcome != nil } }
        var succeeded: Bool {
            lock.withLock { if case .success = outcome { return true } else { return false } }
        }
        var error: (any Error)? {
            lock.withLock { if case .failure(let error) = outcome { return error } else { return nil } }
        }
    }

    /// 被取消之后的宽限期（真适配器 0.1 秒）。
    private static let grace = TimeSpan.milliseconds(100)

    /// 宽限期还没到：这次调用还挂着。
    private func assertStillWaiting(_ attempt: Attempt, _ what: String, line: UInt = #line) async throws {
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(attempt.isDone, "\(what)：宽限期没到，不该返回", line: line)
    }

    /// 取消一次挂着（或排着队）的调用，并等到它发现自己被取消了——宽限期从那一刻算起，闹钟这时才上好。
    /// 不等这一步就拨钟的话，宽限期是从拨完之后才开始算的（机器忙的时候「睡 30 毫秒」不保证它已经发现）。
    private func cancelAndWaitUntilNoticed(
        _ attempt: Attempt, on clock: VirtualClock, _ what: String, line: UInt = #line
    ) async throws {
        let timers = clock.pendingCount
        attempt.cancel()
        try await waitUntil("\(what)：发现自己被取消，宽限的闹钟上好", line: line) { clock.pendingCount == timers + 1 }
        XCTAssertFalse(attempt.isDone, "\(what)：宽限期没到，不该返回", line: line)
    }

    /// 写出去一部分之后卡住的 send 被取消：宽限期一到就返回并抛 `closed`；半截消息已经上线，这条连接随之作废。
    func testCancellingASendStuckHalfwayKillsTheConnection() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 4
        faults.sendStallLimit = .seconds(30)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        let near = pair.near
        let sending = Attempt { try await near.send(Data((0..<10).map { UInt8($0) })) }
        try await waitUntil("发出 4 字节后挂住") { pair.fabric.census.parkedSends == 1 }

        try await cancelAndWaitUntilNoticed(sending, on: pair.clock, "写了一半的 send 被取消")
        pair.clock.advance(by: .milliseconds(99))
        try await assertStillWaiting(sending, "写了一半的 send 被取消 99 毫秒")
        pair.clock.advance(by: .milliseconds(1))
        try await waitUntil("宽限期一到 send 就返回（停滞时限是 30 秒）", timeoutSeconds: 2) { sending.isDone }
        XCTAssertEqual(sending.error as? TransportError, .closed)
        XCTAssertEqual(pair.fabric.census.parkedSends, 0)
        XCTAssertEqual(pair.fabric.census.timers, 0, "停滞的闹钟也撤了")
        try await waitUntil("本端入站流结束、对端看到断开") { nearInbox.isEnded && farInbox.isEnded }
        XCTAssertEqual(farInbox.count, 4, "对端只收到卡住之前的那一截")
        await assertSendFails(pair.near, "连接作废之后再发")
    }

    /// 已经轮到、一个字节都还没写出去就卡住的 send 被取消：宽限期一到就返回并抛 `closed`，连接随之作废——和
    /// 写了一半的一样。两个真适配器在这里都把连接收掉（写到哪儿了它们说不准）；早先这里只抛 `CancellationError`、
    /// 连接照旧能用，比真的宽，收尾时接着在这条连接上发的每一句都各等一个宽限期，所以向真的对齐了。
    /// 连接不受影响的只剩「还排在别的 send 后面、没轮到」的那一种（下面隔一条）。
    func testCancellingAStuckSendThatWroteNothingAlsoKillsTheConnection() async throws {
        var faults = LinkFaults()
        faults.sendStallLimit = .seconds(30)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        pair.link.stallSends()
        let near = pair.near
        let sending = Attempt { try await near.send(Data("never sent".utf8)) }
        try await waitUntil("一开始就挂住") { pair.fabric.census.parkedSends == 1 }

        try await cancelAndWaitUntilNoticed(sending, on: pair.clock, "没写出去的 send 被取消")
        pair.clock.advance(by: .milliseconds(99))
        try await assertStillWaiting(sending, "没写出去的 send 被取消 99 毫秒")
        pair.clock.advance(by: .milliseconds(1))
        try await waitUntil("宽限期一到就返回（停滞时限是 30 秒）", timeoutSeconds: 2) { sending.isDone }
        XCTAssertEqual(sending.error as? TransportError, .closed, "实际是 \(String(describing: sending.error))")
        XCTAssertEqual(pair.clock.pendingCount, 0, "停滞的闹钟、宽限的闹钟都撤了")
        XCTAssertEqual(pair.fabric.census.parkedSends, 0, "放手之后清点里不再有挂着的 send")
        try await waitUntil("本端入站流结束、对端看到断开") { nearInbox.isEnded && farInbox.isEnded }
        XCTAssertEqual(farInbox.count, 0, "被取消的那一包一个字节都没上线")
        await assertSendFails(pair.near, "连接作废之后再发")
    }

    /// 卡住的 send 被取消之后，宽限期内对端又读了：照常写完，算成功。
    func testACancelledSendThatGetsUnstuckWithinTheGraceCompletes() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 4
        faults.sendStallLimit = .seconds(30)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        let near = pair.near
        let sending = Attempt { try await near.send(Data((0..<10).map { UInt8($0) })) }
        try await waitUntil("发出 4 字节后挂住") { pair.fabric.census.parkedSends == 1 }

        try await cancelAndWaitUntilNoticed(sending, on: pair.clock, "卡住的 send 被取消")
        pair.clock.advance(by: .milliseconds(60))
        try await assertStillWaiting(sending, "取消 60 毫秒")
        pair.link.resumeSends()
        try await waitUntil("对端又读了：写完") { sending.isDone }
        XCTAssertTrue(sending.succeeded, "实际是 \(String(describing: sending.error))")
        try await waitUntil("对端收齐") { farInbox.count == 10 }
        XCTAssertEqual(farInbox.bytes, Data((0..<10).map { UInt8($0) }))
        XCTAssertEqual(pair.clock.pendingCount, 0, "宽限的闹钟撤了")
        try await pair.near.send(Data([99]))
        try await waitUntil("连接照常能用") { farInbox.count == 11 }
    }

    /// 排在另一次 send 后面的 send 被取消、宽限期内没轮到：抛 `CancellationError`，前面那次不受影响，
    /// 对端收到的字节里没有它。
    func testCancellingASendQueuedBehindAnotherDoesNotDisturbTheOneInFront() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 3
        faults.sendStallLimit = .seconds(30)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        let near = pair.near
        let front = Attempt { try await near.send(Data("AAAAAA".utf8)) }
        try await waitUntil("前一次发出 3 字节后挂住") { pair.fabric.census.parkedSends == 1 }
        let queued = Attempt { try await near.send(Data("BBBBBB".utf8)) }
        try await waitUntil("第二次排上队") { pair.link.queuedSends == 1 }

        try await cancelAndWaitUntilNoticed(queued, on: pair.clock, "排队的 send 被取消")
        pair.clock.advance(by: Self.grace)
        try await waitUntil("宽限期一到，排队的那次返回", timeoutSeconds: 2) { queued.isDone }
        XCTAssertTrue(queued.error is CancellationError, "实际是 \(String(describing: queued.error))")
        XCTAssertFalse(front.isDone, "前一次还挂着")

        pair.link.resumeSends()
        try await waitUntil("前一次发完") { front.isDone }
        XCTAssertTrue(front.succeeded)
        try await pair.near.send(Data("CC".utf8))
        try await waitUntil("对端收齐") { farInbox.count == 8 }
        XCTAssertEqual(farInbox.bytes, Data("AAAAAACC".utf8), "被取消的那次一个字节都没上线")
    }

    /// 排在另一次 send 后面的 send 被取消，宽限期内轮到了：照常发出去。
    /// 收尾时从已取消的任务里发的告别消息，碰上同一条连接正有别的东西在写，就是这种情形。
    func testACancelledSendQueuedBehindAnotherStillGoesOutIfItsTurnComesWithinTheGrace() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 3
        faults.sendStallLimit = .seconds(30)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        let near = pair.near
        let front = Attempt { try await near.send(Data("AAAAAA".utf8)) }
        try await waitUntil("前一次发出 3 字节后挂住") { pair.fabric.census.parkedSends == 1 }
        // 一开始就已经被取消的任务。
        let farewell = Attempt {
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
            try await near.send(Data("BYE".utf8))
        }
        try await cancelAndWaitUntilNoticed(farewell, on: pair.clock, "已取消的任务排队等着发")
        XCTAssertEqual(pair.link.queuedSends, 1)

        pair.link.resumeSends()
        try await waitUntil("前一次发完，告别消息跟着发出去") { front.isDone && farewell.isDone }
        XCTAssertTrue(front.succeeded)
        XCTAssertTrue(farewell.succeeded, "实际是 \(String(describing: farewell.error))")
        try await waitUntil("对端收齐") { farInbox.count == 9 }
        XCTAssertEqual(farInbox.bytes, Data("AAAAAABYE".utf8))
        XCTAssertEqual(pair.clock.pendingCount, 0, "宽限的闹钟撤了")
    }

    /// 排队时被取消、宽限期内轮到了，可是进门之后又卡住：宽限期不重新给，从取消那一刻算满就放手。
    func testAQueuedCancelledSendDoesNotGetASecondGracePeriodOnceItsTurnComes() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 3
        faults.sendStallLimit = .seconds(30)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        let near = pair.near
        let front = Attempt { try await near.send(Data("AAAAAA".utf8)) }
        try await waitUntil("前一次发出 3 字节后挂住") { pair.fabric.census.parkedSends == 1 }
        let queued = Attempt { try await near.send(Data("BBBBBB".utf8)) }
        try await waitUntil("第二次排上队") { pair.link.queuedSends == 1 }
        try await cancelAndWaitUntilNoticed(queued, on: pair.clock, "排队的 send 被取消")

        // 取消 60 毫秒后前一次发完，轮到它；对端只再收 2 个字节又不读了。
        pair.clock.advance(by: .milliseconds(60))
        pair.link.resumeSends(thenStallAfterBytes: 5)
        // 「卡住了」不等于「闹钟上好了」：卡住之后它才去算还剩多久、上闹钟。闹钟还没上就拨钟的话，它是从拨过的
        // 时刻往后数剩下的那 40 毫秒，再也等不到。所以等两个闹钟都在：这次卡住的停滞时限，和宽限剩下的那一段。
        try await waitUntil("前一次发完，轮到排队的那次，写出 2 字节后卡住，宽限剩下的那一段的闹钟上好") {
            front.isDone && farInbox.count == 8 && pair.fabric.census.parkedSends == 1
                && pair.clock.pendingCount == 2
        }
        XCTAssertFalse(queued.isDone)
        pair.clock.advance(by: .milliseconds(39))
        try await assertStillWaiting(queued, "取消 99 毫秒")
        pair.clock.advance(by: .milliseconds(1))
        try await waitUntil("取消满 100 毫秒：放手，不是从轮到它那一刻再算 100 毫秒", timeoutSeconds: 2) {
            queued.isDone
        }
        XCTAssertEqual(queued.error as? TransportError, .closed, "写出去了一部分，连接作废")
        XCTAssertEqual(farInbox.bytes, Data("AAAAAABB".utf8))
    }

    /// 已经被取消的任务不去连：当场抛，对端看不到连接。
    func testAnAlreadyCancelledTaskDoesNotConnect() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let listener = try base.listen(on: TransportEndpoint("peer:1"))
        let connecting = Attempt {
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
            _ = try await fabric.connect(to: TransportEndpoint("peer:1"))
        }
        connecting.cancel()
        try await waitUntil("当场返回") { connecting.isDone }
        XCTAssertTrue(connecting.error is CancellationError, "实际是 \(String(describing: connecting.error))")
        XCTAssertTrue(fabric.summary().isEmpty, "没有建立过连接")
        XCTAssertTrue(fabric.census.isQuiet)
        await listener.close()
    }

    /// 已经被取消的任务照样发得出去——只要写得动。收尾时最后那几条消息（告诉对端「我要停了」）靠这个。
    func testAnAlreadyCancelledTaskCanStillSendWhenTheLinkIsWritable() async throws {
        let pair = try await makePair()
        let farInbox = Inbox(pair.far)
        let near = pair.near
        let sending = Attempt {
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
            try await near.send(Data("goodbye".utf8))
        }
        sending.cancel()
        try await waitUntil("发完") { sending.isDone }
        XCTAssertTrue(sending.succeeded, "实际是 \(String(describing: sending.error))")
        try await waitUntil("对端收到") { farInbox.bytes == Data("goodbye".utf8) }
    }

    /// 被限速、正等着额度的 send 被取消：宽限期只有一个，从取消算起；到时没写完，连接作废。
    /// （每块 5 字节、每 20 毫秒一块：不是每等一块重新给 100 毫秒，否则被取消的 send 永远发得完。）
    func testCancellingARateLimitedSendGetsOneGracePeriodInTotal() async throws {
        var faults = LinkFaults()
        faults.bytesPerSecond = 250
        faults.outboundChunking = .fixed(5)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        let near = pair.near
        let sending = Attempt { try await near.send(Data(repeating: 9, count: 500)) }
        try await waitUntil("发出第一块后在等额度") { farInbox.count == 5 && pair.fabric.census.parkedSends == 1 }

        // 宽限期从这次 send 发现自己被取消的那一刻算起：先让它发现，再走时钟。
        try await cancelAndWaitUntilNoticed(sending, on: pair.clock, "限速中的 send 被取消")
        // 宽限期内额度照常来、照常往下写：5 个 20 毫秒，再发 5 块。
        for step in 1...5 {
            pair.clock.advance(by: .milliseconds(20))
            if step < 5 {
                try await waitUntil("第 \(step) 个 20 毫秒：又发出一块，接着等额度") {
                    farInbox.count == 5 * (step + 1) && pair.fabric.census.parkedSends == 1
                }
            }
        }
        try await waitUntil("取消满 100 毫秒：放手", timeoutSeconds: 2) { sending.isDone }
        XCTAssertEqual(sending.error as? TransportError, .closed)
        try await waitUntil("对端看到断开") { farInbox.isEnded }
        XCTAssertLessThanOrEqual(farInbox.count, 30, "宽限期里最多再写 5 块")
        XCTAssertGreaterThanOrEqual(farInbox.count, 25)
        XCTAssertEqual(pair.clock.pendingCount, 0)
    }

    /// 宽限期可以配成 0：被取消就马上放手。
    func testWithNoGraceACancelledStuckSendReturnsAtOnce() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 4
        faults.sendStallLimit = .seconds(30)
        faults.cancelGrace = .milliseconds(0)
        let pair = try await makePair(faults)
        let near = pair.near
        let sending = Attempt { try await near.send(Data((0..<10).map { UInt8($0) })) }
        try await waitUntil("发出 4 字节后挂住") { pair.fabric.census.parkedSends == 1 }
        let queued = Attempt { try await near.send(Data([7])) }
        try await waitUntil("第二次排上队") { pair.link.queuedSends == 1 }

        queued.cancel()
        try await waitUntil("排队的：时钟没走就返回", timeoutSeconds: 2) { queued.isDone }
        XCTAssertTrue(queued.error is CancellationError)
        sending.cancel()
        try await waitUntil("卡住的：时钟没走就返回", timeoutSeconds: 2) { sending.isDone }
        XCTAssertEqual(sending.error as? TransportError, .closed)
    }

    /// 石沉大海的 connect 被取消：马上返回，不留挂着的连接请求和闹钟。
    func testCancellingASwallowedConnectReturnsAtOnce() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let listener = try base.listen(on: TransportEndpoint("peer:1"))
        fabric.swallowConnects(to: "peer:1")
        fabric.connectTimeout = .seconds(30)
        let connecting = Attempt { _ = try await fabric.connect(to: TransportEndpoint("peer:1")) }
        try await waitUntil("connect 挂着") { fabric.census.pendingConnects == 1 }

        connecting.cancel()
        try await waitUntil("取消之后马上返回（时钟没走，连接时限 30 秒）", timeoutSeconds: 2) { connecting.isDone }
        XCTAssertTrue(connecting.error is CancellationError, "实际是 \(String(describing: connecting.error))")
        XCTAssertEqual(fabric.census.pendingConnects, 0)
        XCTAssertEqual(clock.pendingCount, 0, "连接时限的闹钟也撤了")
        XCTAssertTrue(fabric.rejectedConnects.isEmpty, "被取消的不算连接失败")
        await listener.close()
    }

    // MARK: 被取消的 send 在等宽限期，而没有人拨钟

    /// 台子兜底时说的话。
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    /// 核兜底用的门限：10 毫秒看一眼钟，连着 3 眼没动就算——用例不必真等 3 秒。只用在「就是不拨钟」的用例里：
    /// 拨钟的用例用它的话，取消和拨钟之间隔了 30 毫秒真时间就会被它抢先。
    private static let quickBackstop = GraceBackstop(tick: .milliseconds(10), quietTicks: 3)

    /// 卡住的 send 被取消之后，用例只等它返回、不拨钟。原来宽限的闹钟永远不到点，这一等就是永远——被取消的任务
    /// 等这次 send 收场，用例等那个任务收场。现在台子看到钟连着几眼没动，自己当宽限期满：和拨满 100 毫秒是同一个
    /// 下场（连接作废、抛 closed），只是钟没动。
    func testACancelledStuckSendLetsGoByItselfWhenNobodyAdvancesTheClock() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 4
        faults.sendStallLimit = .seconds(30)
        let notices = Lines()
        let pair = try await makePair(faults, backstop: Self.quickBackstop, notices: notices)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        let near = pair.near
        let sending = Attempt { try await near.send(Data((0..<10).map { UInt8($0) })) }
        try await waitUntil("发出 4 字节后挂住，那 4 个字节到了对端") {
            pair.fabric.census.parkedSends == 1 && farInbox.count == 4
        }
        try await cancelAndWaitUntilNoticed(sending, on: pair.clock, "卡住的 send 被取消")

        // 不拨钟，只等。
        try await waitUntil("没人拨钟：台子自己放手", timeoutSeconds: 20) { sending.isDone }
        XCTAssertEqual(sending.error as? TransportError, .closed, "实际是 \(String(describing: sending.error))")
        XCTAssertEqual(pair.fabric.graceBackstops, 1)
        XCTAssertEqual(pair.clock.now().nanos, 0, "台子不替用例拨钟")
        XCTAssertEqual(pair.clock.pendingCount, 0, "停滞的闹钟、宽限的闹钟都撤了")
        XCTAssertEqual(pair.fabric.census.parkedSends, 0)
        try await waitUntil("连接作废：两端的流都结束") { nearInbox.isEnded && farInbox.isEnded }
        XCTAssertEqual(farInbox.count, 4, "对端只收到卡住之前的那一截")

        let said = notices.all
        XCTAssertEqual(said.count, 1)
        XCTAssertTrue(said.first?.hasPrefix(FaultInjectingFabric.frozenClockNotice) == true, "\(said)")
        XCTAssertTrue(said.first?.contains("\(pair.link.id)") == true, "说得出是哪条连接：\(said)")
        XCTAssertTrue(said.first?.contains("一次正卡着的 send") == true, "\(said)")
        XCTAssertTrue(said.first?.contains("100 毫秒") == true, "说得出宽限期多长：\(said)")
        XCTAssertTrue(said.first?.contains("0.03 秒真时间没动") == true, "用的是给这只台子定的门限：\(said)")
    }

    /// 排在另一次 send 后面的 send 被取消，用例不拨钟：同样由台子收场——抛 `CancellationError`，前面那次不受影响，
    /// 连接照常能用。
    func testACancelledQueuedSendLetsGoByItselfWhenNobodyAdvancesTheClock() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 3
        faults.sendStallLimit = .seconds(30)
        let notices = Lines()
        let pair = try await makePair(faults, backstop: Self.quickBackstop, notices: notices)
        let farInbox = Inbox(pair.far)
        let near = pair.near
        let front = Attempt { try await near.send(Data("AAAAAA".utf8)) }
        try await waitUntil("前一次发出 3 字节后挂住") { pair.fabric.census.parkedSends == 1 && farInbox.count == 3 }
        let queued = Attempt { try await near.send(Data("BBBBBB".utf8)) }
        try await waitUntil("第二次排上队") { pair.link.queuedSends == 1 }
        try await cancelAndWaitUntilNoticed(queued, on: pair.clock, "排队的 send 被取消")

        try await waitUntil("没人拨钟：台子自己把排队的那次放掉", timeoutSeconds: 20) { queued.isDone }
        XCTAssertTrue(queued.error is CancellationError, "实际是 \(String(describing: queued.error))")
        XCTAssertEqual(pair.fabric.graceBackstops, 1)
        XCTAssertEqual(pair.clock.now().nanos, 0, "台子不替用例拨钟")
        XCTAssertEqual(pair.link.queuedSends, 0)
        XCTAssertFalse(front.isDone, "前面那次不受影响，还卡着")
        XCTAssertTrue(notices.all.first?.contains("一次还排着队的 send") == true, "\(notices.all)")

        pair.link.resumeSends()
        try await waitUntil("前一次发完") { front.isDone }
        XCTAssertTrue(front.succeeded)
        try await waitUntil("对端收齐") { farInbox.count == 6 }
        XCTAssertEqual(farInbox.bytes, Data("AAAAAA".utf8), "被取消的那次一个字节都没上线")
        XCTAssertEqual(pair.fabric.graceBackstops, 1, "之后没有再触发")
    }

    /// 台子兜底时**先记数、先说那一句，再放走那次 send**：看到 send 收场的人，看到的账已经是记过的、那句话已经
    /// 说了。原来是先放走、再记数、再说——三件事在台子自己那只真时间的表的线程上做，被放走的任务在别的线程上
    /// 跑得快的话，用例看到的是「send 收场了，数记了、话还没说」（四路挤着跑 60 轮里红过一遍，
    /// `testACancelledQueuedSendLetsGoByItself…` 的 L886：数是 1、话是空的），或者连数都还没记。
    ///
    /// 这里把「说那一句」故意拖 50 毫秒，说完那一刻去看那次 send：它还没收场。排着队的、正卡着的两条路各一遍。
    func testTheBackstopCountsAndSaysItsLineBeforeItLetsTheSendGo() async throws {
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var records: [(done: Bool, backstops: Int)] = []
            func note(done: Bool, backstops: Int) { lock.withLock { records.append((done, backstops)) } }
            var all: [(done: Bool, backstops: Int)] { lock.withLock { records } }
        }
        final class Slot: @unchecked Sendable {
            private let lock = NSLock()
            private var attempt: Attempt?
            func set(_ attempt: Attempt) { lock.withLock { self.attempt = attempt } }
            var isDone: Bool { lock.withLock { attempt?.isDone ?? false } }
        }

        for stuck in [false, true] {
            let what = stuck ? "正卡着的 send" : "排着队的 send"
            var faults = LinkFaults()
            faults.stallSendsAfterBytes = 3
            faults.sendStallLimit = .seconds(30)
            let pair = try await makePair(faults, backstop: Self.quickBackstop)
            let (fabric, near) = (pair.fabric, pair.near)
            let (seen, cancelled) = (Seen(), Slot())
            fabric.graceBackstopNotice = { _ in
                // 说这一句要花一会儿（真的那一句是往标准错误写一行）。说完的那一刻：数已经记了，那次 send 还没收场。
                Thread.sleep(forTimeInterval: 0.05)
                seen.note(done: cancelled.isDone, backstops: fabric.graceBackstops)
            }
            let front = Attempt { try await near.send(Data("AAAAAA".utf8)) }
            try await waitUntil("\(what)：前一次发出 3 字节后挂住") { fabric.census.parkedSends == 1 }
            let target: Attempt
            if stuck {
                target = front
            } else {
                target = Attempt { try await near.send(Data("BBBBBB".utf8)) }
                try await waitUntil("\(what)：第二次排上队") { pair.link.queuedSends == 1 }
            }
            cancelled.set(target)
            try await cancelAndWaitUntilNoticed(target, on: pair.clock, "\(what)被取消")

            try await waitUntil("\(what)：没人拨钟，台子自己放手", timeoutSeconds: 20) { target.isDone }
            // 它收场了：这一刻账已经记完、话已经说完（不用再等）。
            XCTAssertEqual(fabric.graceBackstops, 1, "\(what)：收场的那一刻数已经记了")
            XCTAssertEqual(seen.all.count, 1, "\(what)：收场的那一刻那句话已经说完了")
            XCTAssertEqual(seen.all.first?.backstops, 1, "\(what)：说那一句的时候数已经记了")
            XCTAssertEqual(seen.all.first?.done, false, "\(what)：说完那一句的时候它还没被放走")
            if !stuck {
                pair.link.resumeSends()
                try await waitUntil("\(what)：前一次发完") { front.isDone }
            }
        }
    }

    /// 拨钟的用例不走兜底：宽限期由钟走到点，那不算台子收的场，也不说那句话。（这里不起真时间的那只表，
    /// 结果不靠真时间。）
    func testAGraceThatRunsOutOnTheClockIsNotTheBackstop() async throws {
        var faults = LinkFaults()
        faults.stallSendsAfterBytes = 4
        faults.sendStallLimit = .seconds(30)
        let notices = Lines()
        let pair = try await makePair(faults, backstop: .handFed(quietTicks: 3), notices: notices)
        let near = pair.near
        let sending = Attempt { try await near.send(Data((0..<10).map { UInt8($0) })) }
        try await waitUntil("发出 4 字节后挂住") { pair.fabric.census.parkedSends == 1 }
        try await cancelAndWaitUntilNoticed(sending, on: pair.clock, "卡住的 send 被取消")

        pair.clock.advance(by: Self.grace)
        try await waitUntil("宽限期到点", timeoutSeconds: 2) { sending.isDone }
        XCTAssertEqual(sending.error as? TransportError, .closed)
        XCTAssertEqual(pair.fabric.graceBackstops, 0)
        XCTAssertEqual(notices.all, [])
    }

    /// 那只表的规矩，一眼一眼喂：读数连着几眼没动才算没人拨钟，动过一次就从头数。
    func testTheWatchCountsOnlyLooksInARowWithTheClockUnmoved() {
        var watch = FrozenClockWatch(reading: 5, quietTicks: 3)
        XCTAssertFalse(watch.tick(reading: 5))
        XCTAssertFalse(watch.tick(reading: 5))
        XCTAssertFalse(watch.tick(reading: 6), "钟动了：从头数")
        XCTAssertFalse(watch.tick(reading: 6))
        XCTAssertFalse(watch.tick(reading: 6))
        XCTAssertTrue(watch.tick(reading: 6), "连着 3 眼没动")

        var slow = FrozenClockWatch(reading: 0, quietTicks: 2)
        for reading in Int64(1)...50 { XCTAssertFalse(slow.tick(reading: reading), "钟每一眼都在走，哪怕只走一点") }
        XCTAssertFalse(slow.tick(reading: 50))
        XCTAssertTrue(slow.tick(reading: 50))
    }

    /// 宽限的闹钟：钟走到点、或者那只表说没人拨钟，哪个先来算哪个，只叫一次；撤了以后两样都不再叫。
    func testTheGraceTimerFiresOnceByWhicheverComesFirstAndNotAfterBeingCancelled() {
        final class Calls: @unchecked Sendable {
            private let lock = NSLock()
            private var seen: [Bool] = []
            func add(_ byBackstop: Bool) { lock.withLock { seen.append(byBackstop) } }
            var all: [Bool] { lock.withLock { seen } }
        }
        let clock = VirtualClock()

        // 没人拨钟：第 3 眼由表叫；之后钟再走到点也不叫第二次。
        let frozen = Calls()
        let byWatch = GraceTimer(on: clock, after: Self.grace, backstop: .handFed(quietTicks: 3)) {
            frozen.add($0)
        }
        XCTAssertEqual(clock.pendingCount, 1, "闹钟挂在给它的那只钟上")
        byWatch.look()
        byWatch.look()
        XCTAssertEqual(frozen.all, [])
        byWatch.look()
        XCTAssertEqual(frozen.all, [true])
        XCTAssertEqual(clock.pendingCount, 0, "钟上的那只也撤了")
        XCTAssertFalse(byWatch.isPending)
        clock.advance(by: Self.grace)
        byWatch.look()
        XCTAssertEqual(frozen.all, [true])

        // 有人拨钟：看了两眼之后钟动了一点，从头数；钟走到点是钟叫的，之后表再看多少眼也不叫。
        let moving = Calls()
        let byClock = GraceTimer(on: clock, after: Self.grace, backstop: .handFed(quietTicks: 3)) {
            moving.add($0)
        }
        byClock.look()
        byClock.look()
        clock.advance(by: .milliseconds(1))
        byClock.look()
        byClock.look()
        byClock.look()
        XCTAssertEqual(moving.all, [], "钟动过：这三眼里头一眼只是看到它动了")
        clock.advance(by: .milliseconds(99))
        XCTAssertEqual(moving.all, [false])
        for _ in 0..<5 { byClock.look() }
        XCTAssertEqual(moving.all, [false])

        // 撤了：钟走到点、表看多少眼都不叫。
        let cancelled = Calls()
        let dropped = GraceTimer(on: clock, after: Self.grace, backstop: .handFed(quietTicks: 1)) {
            cancelled.add($0)
        }
        dropped.cancel()
        XCTAssertEqual(clock.pendingCount, 0)
        dropped.look()
        clock.advance(by: Self.grace)
        XCTAssertEqual(cancelled.all, [])

        // 没撤就放掉了（调用方忘了撤）：钟上那只也不留，到点不叫。
        let forgotten = Calls()
        do {
            _ = GraceTimer(on: clock, after: Self.grace, backstop: .handFed(quietTicks: 1)) {
                forgotten.add($0)
            }
        }
        XCTAssertEqual(clock.pendingCount, 0, "放掉的那一只把钟上的闹钟带走了")
        clock.advance(by: Self.grace)
        XCTAssertEqual(forgotten.all, [])
    }

    /// 平时的门限：3 秒。比用例自己的真时间等待短，比两句之间的磕绊长（改它之前先看 `GraceBackstop.standard` 的说明）。
    func testTheStandardBackstopIsThreeSecondsOfAnUnmovedClock() {
        let standard = GraceBackstop.standard
        XCTAssertEqual(standard.tick.nanos * Int64(standard.quietTicks), 3_000_000_000)
        let clock = VirtualClock()
        let fabric = FaultInjectingFabric(InMemoryFabric(clock: clock), clock: clock)
        XCTAssertEqual(fabric.graceBackstop, .standard)
    }

    // MARK: 中途断开

    func testResetInTheMiddleOfASendDeliversOnlyThePrefix() async throws {
        let pair = try await makePair(.cut(.reset, .afterBytesSent(10)))
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data([1, 2, 3, 4]))
        let outcome = SendOutcome(pair.near, Data((0..<20).map { UInt8($0) }))
        try await waitUntil("跨过断点的那次 send 失败") { outcome.isDone }
        XCTAssertEqual(outcome.error, .closed)
        try await waitUntil("两端的流都结束") { nearInbox.isEnded && farInbox.isEnded }
        XCTAssertEqual(farInbox.bytes, Data([1, 2, 3, 4, 0, 1, 2, 3, 4, 5]), "对端只收到断点之前的 10 字节")
        XCTAssertEqual(pair.link.summary.fate, .reset)
        await assertSendFails(pair.near, "复位之后")
    }

    func testCutBeforeTheNthSend() async throws {
        let pair = try await makePair(.cut(.reset, .beforeSend(2)))
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data([0]))
        try await pair.near.send(Data([1]))
        let outcome = SendOutcome(pair.near, Data([2]))
        try await waitUntil("第 2 次 send 失败") { outcome.isDone }
        XCTAssertEqual(outcome.error, .closed)
        try await waitUntil("对端读到结束") { farInbox.isEnded }
        XCTAssertEqual(farInbox.bytes, Data([0, 1]))
    }

    func testCutBeforeTheNthReceive() async throws {
        let pair = try await makePair(.cut(.reset, .beforeReceive(1)))
        let nearInbox = Inbox(pair.near)
        try await pair.far.send(Data("first".utf8))
        try await pair.far.send(Data("second".utf8))
        try await waitUntil("本端读到结束") { nearInbox.isEnded }
        XCTAssertEqual(nearInbox.bytes, Data("first".utf8), "第 1 块交上来之前就断了")
        await assertSendFails(pair.near, "复位之后")
    }

    func testCutImmediatelyHandsOutADeadConnection() async throws {
        let pair = try await makePair(.cut(.reset, .immediately))
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        try await waitUntil("一建好就是断的") { nearInbox.isEnded && farInbox.isEnded }
        await assertSendFails(pair.near, "建好即断")
    }

    func testPeerClosedCutEndsTheStreamAfterWhatWasReceived() async throws {
        let pair = try await makePair(.cut(.peerClosed, .afterBytesReceived(5)))
        let nearInbox = Inbox(pair.near)
        try await pair.far.send(Data("12345678".utf8))
        try await waitUntil("本端读到结束") { nearInbox.isEnded }
        XCTAssertEqual(nearInbox.bytes, Data("12345".utf8))
        XCTAssertEqual(pair.link.summary.fate, .peerEnded)
        await assertSendFails(pair.near, "对端关闭之后")
    }

    func testCutAllDropsEveryLiveConnection() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let listener = try base.listen(on: TransportEndpoint("peer:1"))
        var inboxes: [Inbox] = []
        var transports: [any Transport] = []
        for _ in 0..<3 {
            let transport = try await fabric.connect(to: TransportEndpoint("peer:1"))
            transports.append(transport)
            inboxes.append(Inbox(transport))
        }
        _ = listener
        await fabric.cutAll(.reset)
        let all = inboxes
        try await waitUntil("三条全断") { all.allSatisfy(\.isEnded) }
        XCTAssertEqual(fabric.summary().map(\.fate), [.reset, .reset, .reset])
        XCTAssertEqual(fabric.summary().map(\.id.ordinal), [0, 1, 2])
    }

    // MARK: 黑洞与半开

    func testBlackholeTellsNobodyAndEventuallyKillsTheSender() async throws {
        var faults = LinkFaults.cut(.blackhole, .beforeSend(1))
        faults.blackholeBufferBytes = 100
        faults.sendStallLimit = .seconds(5)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data("delivered".utf8))
        // 先等它到了对端手里再往下：下面那一句核的是「只有它」，光靠睡 30 毫秒等它到，机器一忙就核成「它也没到」。
        try await waitUntil("进黑洞之前发的那一包到了对端") { farInbox.count == 9 }
        try await pair.near.send(Data(repeating: 7, count: 60))  // 进黑洞：发「成功」，但到不了
        try await pair.far.send(Data("lost".utf8))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(farInbox.bytes, Data("delivered".utf8), "黑洞之后的数据到不了对端")
        XCTAssertEqual(nearInbox.count, 0, "对端发来的也到不了本端")
        XCTAssertFalse(nearInbox.isEnded || farInbox.isEnded, "谁也收不到结束通知")

        // 缓冲（100 字节）吃满之后 send 挂住，挂满时限连接作废。
        let outcome = SendOutcome(pair.near, Data(repeating: 8, count: 60))
        try await waitUntil("缓冲吃满后挂住") { pair.fabric.census.parkedSends == 1 }
        pair.clock.advance(by: .seconds(5))
        try await waitUntil("挂满时限后失败") { outcome.isDone }
        XCTAssertEqual(outcome.error, .closed)
        try await waitUntil("本端的流结束") { nearInbox.isEnded }
        XCTAssertFalse(farInbox.isEnded, "对端仍然什么都不知道")

        await pair.near.close()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(farInbox.isEnded, "黑洞里本端的关闭也传不过去")
        await pair.link.releasePeer()
        try await waitUntil("对端自己判活超时后收尾") { farInbox.isEnded }
    }

    /// 黑洞里本端主动关闭（连接还没被停滞判死）：结束通知同样传不到对端。
    func testCloseInsideABlackholeNeverReachesThePeer() async throws {
        let pair = try await makePair(.cut(.blackhole, .immediately))
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        await pair.near.close()
        try await waitUntil("本端自己的流结束") { nearInbox.isEnded }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(farInbox.isEnded, "黑洞里本端的关闭传不过去")
        XCTAssertEqual(pair.link.summary.fate, .blackholed)
        XCTAssertTrue(pair.link.summary.closedByOwner)
        await pair.link.releasePeer()
        try await waitUntil("对端自己判活超时后收尾") { farInbox.isEnded }
    }

    func testPeerThatStopsWritingLeavesTheStreamOpen() async throws {
        var faults = LinkFaults()
        faults.silenceAfterBytesReceived = 4
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        try await pair.far.send(Data("abcdefgh".utf8))
        try await pair.far.send(Data("more".utf8))
        try await waitUntil("前 4 字节到达") { nearInbox.count == 4 }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(nearInbox.bytes, Data("abcd".utf8), "之后再没有数据")
        XCTAssertFalse(nearInbox.isEnded, "流也不结束")
        try await pair.near.send(Data("still works".utf8))
        try await waitUntil("本端发的照样到") { farInbox.count == 11 }
    }

    // MARK: 断网几秒又通了（连接没断）

    /// 断网期间：发出去的算发成功（进了缓冲），对端什么都收不到；对端发来的本端也收不到。
    /// 网络恢复：两个方向攒着的都按序补上，一个字节不丢，之后照常收发。
    func testAnOutageHoldsBothDirectionsAndDeliversEverythingInOrderAfterwards() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data("a".utf8))
        try await waitUntil("断网之前照常送达") { farInbox.count == 1 }

        pair.fabric.beginOutage()
        try await pair.near.send(Data("bc".utf8))
        try await pair.near.send(Data("d".utf8))
        try await pair.far.send(Data("XY".utf8))
        try await pair.far.send(Data("Z".utf8))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(farInbox.bytes, Data("a".utf8), "断网期间对端收不到")
        XCTAssertEqual(nearInbox.count, 0, "断网期间本端也收不到")
        XCTAssertFalse(nearInbox.isEnded || farInbox.isEnded, "连接没断")
        XCTAssertFalse(pair.fabric.census.isQuiet, "攒着的数据算在清点里")

        await pair.fabric.endOutage()
        try await waitUntil("恢复后两个方向都补上") { farInbox.count == 4 && nearInbox.count == 3 }
        XCTAssertEqual(farInbox.bytes, Data("abcd".utf8))
        XCTAssertEqual(nearInbox.bytes, Data("XYZ".utf8))

        try await pair.near.send(Data("e".utf8))
        try await pair.far.send(Data("W".utf8))
        try await waitUntil("之后照常收发，次序接在后面") {
            farInbox.bytes == Data("abcde".utf8) && nearInbox.bytes == Data("XYZW".utf8)
        }

        await pair.near.close()
        await pair.far.close()
        try await waitUntil("两头都读到结束") { nearInbox.isEnded && farInbox.isEnded }
    }

    /// 断网时缓冲是有限的：攒满之后 send 挂住，网络恢复就接着写完；对端收到的一个字节不少、次序不乱。
    func testASendThatFillsTheBufferDuringAnOutageFinishesWhenTheNetworkIsBack() async throws {
        var faults = LinkFaults()
        faults.blackholeBufferBytes = 10
        faults.sendStallLimit = .seconds(30)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        let payload = Data((0..<25).map { UInt8($0) })
        let outcome = SendOutcome(pair.near, payload)
        try await waitUntil("缓冲满了，send 挂住") { pair.fabric.census.parkedSends == 1 }
        XCTAssertFalse(outcome.isDone)
        XCTAssertEqual(farInbox.count, 0)

        await pair.fabric.endOutage()
        try await waitUntil("恢复后写完") { outcome.isDone }
        XCTAssertTrue(outcome.succeeded)
        try await waitUntil("对端收齐") { farInbox.count == 25 }
        XCTAssertEqual(farInbox.bytes, payload)
        XCTAssertEqual(pair.fabric.census.parkedSends, 0)
    }

    /// 缓冲满了、网络又迟迟不回来：挂满停滞时限，连接作废；对端要到网络恢复才看到它断开。
    func testAnOutageLongerThanTheStallLimitKillsAConnectionWithAFullBuffer() async throws {
        var faults = LinkFaults()
        faults.blackholeBufferBytes = 4
        faults.sendStallLimit = .seconds(5)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        let outcome = SendOutcome(pair.near, Data(repeating: 7, count: 10))
        try await waitUntil("缓冲满了，send 挂住") { pair.fabric.census.parkedSends == 1 }
        pair.clock.advance(by: .seconds(5))
        try await waitUntil("挂满时限，send 失败") { outcome.isDone }
        XCTAssertEqual(outcome.error, .closed)
        XCTAssertEqual(pair.link.summary.fate, .stallTimeout)
        try await waitUntil("本端入站流结束") { nearInbox.isEnded }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(farInbox.isEnded, "网络还断着，对端看不到")

        await pair.fabric.endOutage()
        try await waitUntil("网络恢复，对端看到断开") { farInbox.isEnded }
        XCTAssertEqual(farInbox.count, 0, "作废的连接上攒着的数据不再送")
    }

    /// 断网期间本端把连接关了：对端要到网络恢复才知道，而且先收到关之前发的数据，再读到结束。
    func testClosingDuringAnOutageReachesThePeerOnlyAfterTheNetworkIsBack() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        try await pair.near.send(Data("last words".utf8))
        await pair.near.close()
        try await waitUntil("本端自己的入站流结束") { nearInbox.isEnded }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(farInbox.isEnded, "断网期间对端不知道")
        XCTAssertEqual(farInbox.count, 0)

        await pair.fabric.endOutage()
        try await waitUntil("恢复后对端先收到数据，再读到结束") { farInbox.isEnded }
        XCTAssertEqual(farInbox.bytes, Data("last words".utf8))
    }

    /// 同上，但断网期间一个字节都没发就关了：对端同样要到网络恢复才知道。
    func testClosingAnIdleConnectionDuringAnOutageAlsoWaitsForTheNetwork() async throws {
        let pair = try await makePair()
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data("before".utf8))
        try await waitUntil("断网之前发的到了") { farInbox.count == 6 }
        pair.fabric.beginOutage()
        await pair.near.close()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(farInbox.isEnded, "断网期间对端不知道")

        await pair.fabric.endOutage()
        try await waitUntil("恢复后对端读到结束") { farInbox.isEnded }
        XCTAssertEqual(farInbox.bytes, Data("before".utf8))
    }

    /// 断网期间关的连接，结束通知注定到不了对端的那一种（真机上量到过）：网络恢复了对端也不知道，关之前
    /// 攒着的数据也不再送；别的还开着的连接照常接上。
    func testAConnectionClosedDuringAnOutageCanBeLostOnThePeerForGood() async throws {
        let pair = try await makePair()
        let other = try await pair.connectAnother()
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        let otherFarInbox = Inbox(other.far)
        pair.fabric.beginOutage(closes: .neverReachPeer)
        try await pair.near.send(Data("last words".utf8))
        try await other.near.send(Data("kept".utf8))
        await pair.near.close()
        try await waitUntil("本端自己的入站流结束") { nearInbox.isEnded }

        await pair.fabric.endOutage()
        try await waitUntil("没关的那条照常接上") { otherFarInbox.bytes == Data("kept".utf8) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(farInbox.isEnded, "网络恢复了，对端仍然不知道那条关了")
        XCTAssertEqual(farInbox.count, 0, "关之前攒着的数据也没有送")
        XCTAssertTrue(pair.link.summary.closedByOwner)

        // 网络恢复之后才关的，对端当场知道。
        await other.near.close()
        try await waitUntil("恢复之后关的那条，对端读到结束") { otherFarInbox.isEnded }
        await pair.link.releasePeer()
        try await waitUntil("对端自己判活超时后收尾") { farInbox.isEnded }
    }

    /// 本端的系统把连接废了、对端不知情：本端当场读到结束、再发就报错；对端什么都收不到，本端随后的关闭
    /// 也传不过去。
    func testAConnectionLostLocallyFailsAtOnceHereAndTellsThePeerNothing() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data("before".utf8))
        try await waitUntil("之前发的到了") { farInbox.count == 6 }

        await pair.link.cut(.lostLocally)
        try await waitUntil("本端当场读到结束") { nearInbox.isEnded }
        let outcome = SendOutcome(pair.near, Data("after".utf8))
        try await waitUntil("再发就报错") { outcome.isDone }
        XCTAssertEqual(outcome.error, .closed)
        XCTAssertEqual(pair.link.summary.fate, .lostLocally)
        try await pair.far.send(Data("hello?".utf8))
        await pair.near.close()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(farInbox.isEnded, "对端不知道：没有结束、没有复位，本端的关闭也传不过去")
        XCTAssertEqual(farInbox.bytes, Data("before".utf8))
        XCTAssertEqual(nearInbox.count, 0, "对端之后发来的也到不了本端")

        await pair.link.releasePeer()
        try await waitUntil("对端自己判活超时后收尾") { farInbox.isEnded }
    }

    /// 断网中被系统废掉的连接，网络恢复了对端照样不知道。
    func testAConnectionLostLocallyDuringAnOutageStaysUnknownToThePeerAfterTheNetworkIsBack() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        try await pair.near.send(Data("buffered".utf8))
        await pair.link.cut(.lostLocally)
        try await waitUntil("本端当场读到结束") { nearInbox.isEnded }
        await pair.near.close()

        await pair.fabric.endOutage()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(farInbox.isEnded, "网络恢复了，对端仍然不知道")
        XCTAssertEqual(farInbox.count, 0, "废掉之前攒着的数据不再送")
        await pair.link.releasePeer()
        try await waitUntil("对端自己判活超时后收尾") { farInbox.isEnded }
    }

    /// 断网里缓冲满了、写了一半的 send 被取消：连接作废，但复位要到网络恢复才到得了对端。
    func testASendCancelledHalfwayDuringAnOutageKillsTheConnectionButThePeerLearnsOnlyAfterwards()
        async throws
    {
        var faults = LinkFaults()
        faults.blackholeBufferBytes = 4
        faults.sendStallLimit = .seconds(30)
        let pair = try await makePair(faults)
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        let near = pair.near
        let sending = Attempt { try await near.send(Data(repeating: 7, count: 10)) }
        try await waitUntil("缓冲满了，send 挂住") { pair.fabric.census.parkedSends == 1 }

        try await cancelAndWaitUntilNoticed(sending, on: pair.clock, "断网里写了一半的 send 被取消")
        pair.clock.advance(by: Self.grace)
        try await waitUntil("宽限期一到 send 就返回", timeoutSeconds: 2) { sending.isDone }
        XCTAssertEqual(sending.error as? TransportError, .closed)
        try await waitUntil("本端入站流结束") { nearInbox.isEnded }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(farInbox.isEnded, "网络还断着，对端看不到")

        await pair.fabric.endOutage()
        try await waitUntil("网络恢复，对端看到断开") { farInbox.isEnded }
    }

    // MARK: 断网之后等重传才接上

    /// 重传的节奏：发出之后 0.21 秒第一次，之后间隔逐次加倍——累计 0.21、0.63、1.47、3.15、6.51、13.23 秒
    /// （测试台抓包量到的是 0.21、0.63、1.47、3.15、6.52、13.2）。
    func testTheRetransmissionScheduleDoublesItsInterval() {
        let schedule = RetransmissionSchedule()
        let sentAt = Instant(nanos: 340_000_000)
        func milliseconds(_ instants: [Instant]) -> [Int64] {
            instants.map { ($0.nanos - sentAt.nanos) / 1_000_000 }
        }
        XCTAssertEqual(
            milliseconds(schedule.retransmissions(of: sentAt, count: 7)),
            [210, 630, 1470, 3150, 6510, 13230, 26670])

        func next(afterMilliseconds offset: Int64) -> Int64 {
            let instant = Instant(nanos: sentAt.nanos + offset * 1_000_000)
            return (schedule.nextRetransmission(of: sentAt, notBefore: instant).nanos - sentAt.nanos)
                / 1_000_000
        }
        XCTAssertEqual(next(afterMilliseconds: 0), 210)
        XCTAssertEqual(next(afterMilliseconds: 210), 210, "正好落在恢复那一刻的那一次算数")
        XCTAssertEqual(next(afterMilliseconds: 211), 630)
        XCTAssertEqual(next(afterMilliseconds: 6510), 6510)
        XCTAssertEqual(next(afterMilliseconds: 6511), 13230, "差一毫秒错过 6.51 秒那一次，就要等到 13.23 秒")

        // 间隔封顶之后不再加倍。
        let capped = RetransmissionSchedule(first: .seconds(1), maximumInterval: .seconds(4))
        XCTAssertEqual(
            capped.retransmissions(of: Instant(nanos: 0), count: 6).map { $0.nanos / 1_000_000_000 },
            [1, 3, 7, 11, 15, 19])
    }

    /// 网络回来了，但断网期间发出去的数据要等本端下一次重传才到对端；在那之前新发的排在它后面。
    /// 对端这个方向上没有数据在途，它发来的当场就到。
    func testAfterTheNetworkIsBackHeldDataWaitsForTheNextRetransmission() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        pair.clock.advance(by: .milliseconds(340))
        try await pair.near.send(Data("lost".utf8))  // 断网 0.34 秒时发的：之后在 0.55、0.97、1.81、3.49、6.85、13.57 秒重传
        XCTAssertEqual(pair.link.oldestUndelivered(.outbound), Instant(nanos: 340_000_000))
        XCTAssertNil(pair.link.oldestUndelivered(.inbound), "对端什么都没发")
        pair.clock.advance(by: .milliseconds(6660))  // 断网 7.0 秒：6.85 秒那一次重传刚过

        await pair.fabric.endOutage(recovery: .atNextRetransmission())
        XCTAssertTrue(pair.link.isHeld(.outbound), "出站还在等下一次重传（13.57 秒）")
        XCTAssertFalse(pair.link.isHeld(.inbound), "入站没有数据在途：网络一通就是通的")
        XCTAssertEqual(pair.clock.pendingCount, 0, "等重传的闹钟是替网络走的，不算被测代码的定时器")
        XCTAssertEqual(pair.clock.fixturePendingCount, 1)
        XCTAssertEqual(pair.fabric.census.timers, 1, "清点里算")

        try await pair.far.send(Data("from peer".utf8))
        try await waitUntil("对端发来的当场就到") { nearInbox.count == 9 }
        try await pair.near.send(Data(" and new".utf8))
        pair.clock.advance(by: .milliseconds(6569))  // 13.569 秒：还差一毫秒
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(farInbox.count, 0, "重传之前对端什么都收不到，新发的也排在后面")

        pair.clock.advance(by: .milliseconds(1))
        try await waitUntil("重传到了：攒着的和新发的按序到") { farInbox.count == 12 }
        XCTAssertEqual(farInbox.bytes, Data("lost and new".utf8))
        XCTAssertFalse(pair.link.isHeld(.outbound))
        XCTAssertNil(pair.link.oldestUndelivered(.outbound))
        XCTAssertEqual(pair.clock.fixturePendingCount, 0)

        try await pair.near.send(Data("!".utf8))
        try await waitUntil("之后照常") { farInbox.bytes == Data("lost and new!".utf8) }
        await pair.near.close()
        await pair.far.close()
        try await waitUntilNothingIsLeft(pair.fabric, "关了之后什么都不剩")
    }

    /// 两个方向各算各的：对端发来的数据要等对端的重传，本端发的等本端的，谁的重传先到谁先接上。
    func testEachDirectionRecoversAtItsOwnRetransmission() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        pair.clock.advance(by: .milliseconds(100))
        try await pair.near.send(Data("out".utf8))  // 重传：0.31、0.73、1.57、3.25、6.61、13.33
        pair.clock.advance(by: .milliseconds(500))
        try await pair.far.send(Data("in".utf8))  // 0.6 秒到：重传 0.81、1.23、2.07、3.75、7.11
        try await waitUntil("对端发来的到了装饰器手里") { pair.link.oldestUndelivered(.inbound) != nil }
        XCTAssertEqual(pair.link.oldestUndelivered(.inbound), Instant(nanos: 600_000_000))
        pair.clock.advance(by: .milliseconds(6400))  // 7.0 秒

        await pair.fabric.endOutage(recovery: .atNextRetransmission())
        XCTAssertTrue(pair.link.isHeld(.outbound) && pair.link.isHeld(.inbound))
        pair.clock.advance(by: .milliseconds(110))  // 7.11 秒：对端的重传到了
        try await waitUntil("入站先接上") { nearInbox.count == 2 }
        XCTAssertFalse(pair.link.isHeld(.inbound))
        XCTAssertNil(pair.link.oldestUndelivered(.inbound), "入站接上了：这个方向没有数据在途了")
        XCTAssertEqual(farInbox.count, 0, "出站还要等到 13.33 秒")
        XCTAssertTrue(pair.link.isHeld(.outbound))
        XCTAssertEqual(pair.link.oldestUndelivered(.outbound), Instant(nanos: 100_000_000))

        pair.clock.advance(by: .milliseconds(6220))  // 13.33 秒
        try await waitUntil("出站也接上") { farInbox.count == 3 }
        XCTAssertEqual(pair.fabric.census.timers, 0)
        XCTAssertNil(pair.link.oldestUndelivered(.outbound))

        // 再断一次：重传从这一次没送到的数据算起，和上一次的无关。
        pair.fabric.beginOutage()
        pair.clock.advance(by: .milliseconds(670))  // 14.0 秒
        try await pair.far.send(Data("again".utf8))  // 重传 14.21、14.63、15.47
        try await waitUntil("对端发来的到了装饰器手里") { pair.link.oldestUndelivered(.inbound) != nil }
        XCTAssertEqual(pair.link.oldestUndelivered(.inbound), Instant(nanos: 14_000_000_000))
        pair.clock.advance(by: .seconds(1))  // 15.0 秒
        await pair.fabric.endOutage(recovery: .atNextRetransmission())
        pair.clock.advance(by: .milliseconds(469))  // 15.469 秒
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(nearInbox.count, 2, "还差一毫秒")
        pair.clock.advance(by: .milliseconds(1))
        try await waitUntil("第二次断网的数据按它自己的节奏到") { nearInbox.count == 7 }
    }

    /// 入站还在等对端重传的时候本端把连接关了：没人收了，不用再等——那只闹钟当场撤掉。
    func testClosingWhileTheInboundSideWaitsForARetransmissionStopsWaiting() async throws {
        let pair = try await makePair()
        pair.fabric.beginOutage()
        try await pair.far.send(Data("late".utf8))  // 0 秒：重传 0.21 … 6.51、13.23
        try await waitUntil("对端发来的到了装饰器手里") { pair.link.oldestUndelivered(.inbound) != nil }
        pair.clock.advance(by: .seconds(7))
        await pair.fabric.endOutage(recovery: .atNextRetransmission())
        XCTAssertEqual(pair.clock.fixturePendingCount, 1, "入站在等 13.23 秒那一次")
        XCTAssertFalse(pair.link.isHeld(.outbound))

        await pair.near.close()
        XCTAssertEqual(pair.clock.fixturePendingCount, 0, "没人收了：闹钟当场撤掉")
        XCTAssertNil(pair.link.oldestUndelivered(.inbound))
        await pair.far.close()
        try await waitUntilNothingIsLeft(pair.fabric, "关了之后什么都不剩")
    }

    /// 等重传的这段时间里新发的数据还是先进（内核）缓冲：缓冲满了照样挂住，到重传那一刻才接着写。
    func testSendsWhileWaitingForARetransmissionStillFillTheBuffer() async throws {
        var faults = LinkFaults()
        faults.blackholeBufferBytes = 10
        faults.sendStallLimit = .seconds(60)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        try await pair.near.send(Data([1, 2, 3, 4, 5]))  // 0 秒发，缓冲里占 5 个字节
        pair.clock.advance(by: .seconds(7))
        await pair.fabric.endOutage(recovery: .atNextRetransmission())  // 下一次重传在 13.23 秒

        let more = Data((6...15).map { UInt8($0) })
        let outcome = SendOutcome(pair.near, more)
        try await waitUntil("缓冲剩下的 5 个字节写满，send 挂住") { pair.fabric.census.parkedSends == 1 }
        XCTAssertFalse(outcome.isDone)
        XCTAssertEqual(farInbox.count, 0, "重传之前对端什么都收不到")

        pair.clock.advance(by: .milliseconds(6230))
        try await waitUntil("重传到了，接着写完") { outcome.isDone }
        XCTAssertTrue(outcome.succeeded)
        try await waitUntil("对端按序收齐") { farInbox.count == 15 }
        XCTAssertEqual(farInbox.bytes, Data((1...15).map { UInt8($0) }))
    }

    /// 没有数据在途的连接，以及恢复之后才建的连接：网络一通就是通的。
    func testConnectionsWithNothingInFlightAndNewConnectionsRecoverAtOnce() async throws {
        let pair = try await makePair()
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        pair.clock.advance(by: .seconds(7))
        await pair.fabric.endOutage(recovery: .atNextRetransmission())
        XCTAssertFalse(pair.link.isHeld(.outbound) || pair.link.isHeld(.inbound))
        XCTAssertEqual(pair.clock.fixturePendingCount, 0)
        try await pair.near.send(Data("hello".utf8))
        try await waitUntil("断网期间什么都没发的连接当场就通") { farInbox.count == 5 }
    }

    /// 断网期间对端关了它那一头：结束通知和数据一样，要等对端的重传才到。
    func testThePeersCloseDuringAnOutageArrivesWithItsRetransmission() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        pair.fabric.beginOutage()
        pair.clock.advance(by: .seconds(1))
        await pair.far.close()
        try await waitUntil("装饰器看到对端关了") { pair.link.oldestUndelivered(.inbound) != nil }
        pair.clock.advance(by: .seconds(6))  // 7 秒；对端的重传在 1.21、1.63、2.47、4.15、7.51

        await pair.fabric.endOutage(recovery: .atNextRetransmission())
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(nearInbox.isEnded, "网络回来了，但对端的结束通知还没重传到")
        pair.clock.advance(by: .milliseconds(510))
        try await waitUntil("重传到了：本端读到结束") { nearInbox.isEnded }
    }

    /// 网络回来了、对端的数据还在等它重传的时候，对端关了它那一头：结束通知排在那块数据后面，一起等那一次重传。
    /// 这之前本端不知道对端关了——照常能发。
    func testThePeerClosingWhileItsDataWaitsForARetransmissionIsNotSeenBeforeTheData() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        pair.fabric.beginOutage()
        try await pair.far.send(Data("last".utf8))  // 0 秒：重传 0.21 … 6.51、13.23
        try await waitUntil("对端发来的到了装饰器手里") { pair.link.oldestUndelivered(.inbound) != nil }
        pair.clock.advance(by: .seconds(7))
        await pair.fabric.endOutage(recovery: .atNextRetransmission())

        await pair.far.close()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(nearInbox.isEnded, "对端的结束通知排在没送到的数据后面")
        XCTAssertEqual(nearInbox.count, 0)
        XCTAssertEqual(pair.link.summary.fate, .open, "本端还不知道对端关了")
        try await pair.near.send(Data("still fine".utf8))

        pair.clock.advance(by: .milliseconds(6230))
        try await waitUntil("重传到了：先收到数据，再读到结束") { nearInbox.isEnded }
        XCTAssertEqual(nearInbox.bytes, Data("last".utf8))
        XCTAssertEqual(pair.link.summary.fate, .peerEnded)
    }

    /// 还在等重传的时候网络又断了：那一次重传也过不去，节奏接着原来的走，不从头算。
    func testASecondOutageWhileWaitingKeepsTheOriginalRetransmissionRhythm() async throws {
        let pair = try await makePair()
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        try await pair.near.send(Data("x".utf8))  // 0 秒发：重传 0.21、0.63、1.47、3.15、6.51、13.23
        pair.clock.advance(by: .seconds(2))
        await pair.fabric.endOutage(recovery: .atNextRetransmission())  // 下一次重传在 3.15 秒
        XCTAssertEqual(pair.clock.fixturePendingCount, 1)

        pair.clock.advance(by: .seconds(1))  // 3 秒：又断了
        pair.fabric.beginOutage()
        XCTAssertEqual(pair.clock.fixturePendingCount, 0, "上一轮等的那次重传撤掉")
        pair.clock.advance(by: .seconds(1))  // 4 秒：3.15 秒那一次已经丢在第二次断网里
        XCTAssertEqual(farInbox.count, 0)
        XCTAssertEqual(pair.link.oldestUndelivered(.outbound), Instant(nanos: 0), "最早那块数据还是 0 秒发的")

        await pair.fabric.endOutage(recovery: .atNextRetransmission())
        pair.clock.advance(by: .milliseconds(2509))  // 6.509 秒
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(farInbox.count, 0)
        pair.clock.advance(by: .milliseconds(1))  // 6.51 秒
        try await waitUntil("按原来的节奏，6.51 秒那一次到了") { farInbox.count == 1 }
    }

    /// 等重传的时候本端把连接关了：关之前发的数据和结束通知照旧等那一次重传；对端先放手的话，这些都不用送了。
    func testClosingWhileWaitingForARetransmissionStillDeliversAtThatTime() async throws {
        let pair = try await makePair()
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        try await pair.near.send(Data("bye".utf8))
        pair.clock.advance(by: .seconds(7))
        await pair.fabric.endOutage(recovery: .atNextRetransmission())  // 下一次重传在 13.23 秒
        await pair.near.close()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(farInbox.isEnded, "结束通知排在没送到的数据后面")
        XCTAssertFalse(pair.fabric.census.isQuiet, "数据和闹钟都还攥着")

        pair.clock.advance(by: .milliseconds(6230))
        try await waitUntil("重传到了：对端先收到数据，再读到结束") { farInbox.isEnded }
        XCTAssertEqual(farInbox.bytes, Data("bye".utf8))
        try await waitUntilNothingIsLeft(pair.fabric, "送完之后数据和闹钟都放掉")
    }

    func testReleasingThePeerDropsWhatAClosedConnectionWasStillWaitingToRetransmit() async throws {
        let pair = try await makePair()
        pair.fabric.beginOutage()
        try await pair.near.send(Data("bye".utf8))
        pair.clock.advance(by: .seconds(7))
        await pair.fabric.endOutage(recovery: .atNextRetransmission())
        await pair.near.close()
        XCTAssertEqual(pair.clock.fixturePendingCount, 1)

        // 对端等不及、自己放手了（车机 10 秒判死）：本端那一次重传换来的只会是复位。
        await pair.link.releasePeer()
        try await waitUntilNothingIsLeft(pair.fabric, "对端放手之后不再攥着要重传的数据")
        XCTAssertEqual(pair.clock.fixturePendingCount, 0)
    }

    /// 等重传期间连接被复位：攒着的丢掉，闹钟撤掉。
    func testAResetWhileWaitingForARetransmissionDropsEverything() async throws {
        let pair = try await makePair()
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        try await pair.near.send(Data("gone".utf8))
        pair.clock.advance(by: .seconds(7))
        await pair.fabric.endOutage(recovery: .atNextRetransmission())
        await pair.link.cut(.reset)
        XCTAssertEqual(pair.clock.fixturePendingCount, 0)
        try await waitUntil("网络是通的：复位当场到对端") { farInbox.isEnded }
        XCTAssertEqual(farInbox.count, 0)
        await pair.near.close()
        try await waitUntilNothingIsLeft(pair.fabric, "复位之后什么都不剩")
    }

    /// 缓冲满了挂住的 send：网络回来还不行，要到重传那一刻才接着写完。
    func testAParkedSendResumesOnlyAtTheRetransmission() async throws {
        var faults = LinkFaults()
        faults.blackholeBufferBytes = 10
        faults.sendStallLimit = .seconds(60)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        let payload = Data((0..<25).map { UInt8($0) })
        let outcome = SendOutcome(pair.near, payload)  // 0 秒发
        try await waitUntil("缓冲满了，send 挂住") { pair.fabric.census.parkedSends == 1 }
        pair.clock.advance(by: .seconds(7))
        await pair.fabric.endOutage(recovery: .atNextRetransmission())
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(outcome.isDone, "网络回来了，但缓冲里的还没重传出去")

        pair.clock.advance(by: .milliseconds(6230))  // 13.23 秒
        try await waitUntil("重传到了，接着写完") { outcome.isDone }
        XCTAssertTrue(outcome.succeeded)
        try await waitUntil("对端收齐") { farInbox.count == 25 }
        XCTAssertEqual(farInbox.bytes, payload)
    }

    /// 网络恢复后马上发的数据排在攒着的后面：攒着的那些还在由转发任务一块块往下送，新的不能抢到它们前头。
    func testDataSentRightAfterAnOutageStaysBehindTheHeldData() async throws {
        let pair = try await makePair()
        let farInbox = Inbox(pair.far)
        pair.fabric.beginOutage()
        var expected = Data()
        for index in 0..<400 {
            let byte = UInt8(truncatingIfNeeded: index % 200)
            try await pair.near.send(Data([byte]))
            expected.append(byte)
        }
        await pair.fabric.endOutage()
        try await pair.near.send(Data([0xEE]))
        expected.append(0xEE)
        let total = expected.count
        try await waitUntil("全部到齐") { farInbox.count == total }
        XCTAssertEqual(farInbox.bytes, expected, "恢复后发的那一个应当排在最后")
    }

    /// 带时延的数据已经到点、转发任务正一块块往下送的时候关闭：先送完，再让对端读到结束。
    /// 底层的发送由用例按住，把转发任务确定地停在「手上还有没送完的」这一步（不按住的话它一瞬间就送完了，撞不上）。
    func testClosingWhileDelayedDataIsStillBeingForwardedDeliversItAllFirst() async throws {
        let clock = VirtualClock()
        let slow = HeldSendFabric(InMemoryFabric(clock: clock))
        let fabric = FaultInjectingFabric(slow, clock: clock)
        var faults = LinkFaults()
        faults.latency = .milliseconds(10)
        fabric.inject(faults)
        let listener = try slow.listen(on: TransportEndpoint("peer:1"))
        let near = try await fabric.connect(to: TransportEndpoint("peer:1"))
        let far = try await withTimeout("对端接到连接", seconds: 10) { () -> any Transport in
            for await transport in listener.connections { return transport }
            throw TransportError.closed
        }
        let farInbox = Inbox(far)

        slow.hold()
        let expected = Data((0..<20).map { UInt8($0) })
        for byte in expected { try await near.send(Data([byte])) }
        clock.advance(by: .milliseconds(10))
        try await waitUntil("转发任务拿到第一块，卡在底层的发送上") { slow.waitingSends == 1 }
        await near.close()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(farInbox.isEnded, "还没送完，对端不该先读到结束")
        XCTAssertEqual(farInbox.count, 0)

        slow.release()
        try await waitUntil("对端读到结束") { farInbox.isEnded }
        XCTAssertEqual(farInbox.bytes, expected, "关闭之前发的一个字节都不能少")
        await far.close()
        await listener.close()
    }

    /// 断网期间对端关了它那一头：本端要到网络恢复才读到结束（先读到它关之前发的数据），这期间本端照样「发得出去」。
    func testThePeerClosingDuringAnOutageIsSeenOnlyAfterTheNetworkIsBack() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        pair.fabric.beginOutage()
        try await pair.far.send(Data("bye".utf8))
        await pair.far.close()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(nearInbox.isEnded, "断网期间看不到对端关了")
        try await pair.near.send(Data("anyone there?".utf8))

        await pair.fabric.endOutage()
        try await waitUntil("恢复后先读到数据，再读到结束") { nearInbox.isEnded }
        XCTAssertEqual(nearInbox.bytes, Data("bye".utf8))
        await assertSendFails(pair.near, "读到对端结束之后再发")
    }

    /// 黑洞里的连接不会被「断网又恢复」带活：这期间往它上面发的照样石沉大海，恢复之后对端什么也收不到。
    func testAnOutageDoesNotReviveABlackholedConnection() async throws {
        let pair = try await makePair()
        let farInbox = Inbox(pair.far)
        await pair.fabric.cutAll(.blackhole)
        pair.fabric.beginOutage()
        try await pair.near.send(Data("into the void".utf8))
        await pair.fabric.endOutage()
        try await pair.near.send(Data("still nothing".utf8))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(farInbox.count, 0, "黑洞里的连接再也恢复不了")
        XCTAssertFalse(farInbox.isEnded, "对端也看不到它断开")
        XCTAssertEqual(pair.link.summary.fate, .blackholed)
    }

    /// 断网期间发起的连接请求：网络恢复时接着连上，或者（另一种实测到的情形）救不回来、等满自己的时限。
    func testConnectsStartedDuringAnOutage() async throws {
        for fate in [FaultInjectingFabric.PendingConnects.goThrough, .stayStuck] {
            let clock = VirtualClock()
            let base = InMemoryFabric(clock: clock)
            let fabric = FaultInjectingFabric(base, clock: clock)
            let listener = try base.listen(on: TransportEndpoint("peer:1"))
            fabric.connectTimeout = .seconds(10)
            fabric.beginOutage()
            let connected = Locked<(any Transport)?>(nil)
            let connecting = Attempt {
                connected.set(try await fabric.connect(to: TransportEndpoint("peer:1")))
            }
            try await waitUntil("\(fate)：断网里发起的连接挂着") { fabric.census.pendingConnects == 1 }
            clock.advance(by: .seconds(3))

            await fabric.endOutage(pendingConnects: fate)
            switch fate {
            case .goThrough:
                try await waitUntil("网络恢复，接着连上") { connecting.isDone }
                XCTAssertTrue(connecting.succeeded)
            case .stayStuck:
                try await Task.sleep(nanoseconds: 30_000_000)
                XCTAssertFalse(connecting.isDone, "救不回来：还挂着")
                clock.advance(by: .seconds(7))
                try await waitUntil("等满自己的 10 秒才失败") { connecting.isDone }
                XCTAssertEqual(connecting.error as? TransportError, .timedOut)
            }
            // 网络恢复之后新发起的连接照常。
            let fresh = try await fabric.connect(to: TransportEndpoint("peer:1"))
            await fresh.close()
            await connected.value?.close()
            connected.set(nil)
            await listener.close()
        }
    }

    /// 排闹钟排得慢的钟：`schedule` 先磨蹭 50 毫秒才真去排。用来把「记了数、闹钟还没排上」的那一小段撑大。
    private struct SlowToSchedule: TimeSource {
        let inner: VirtualClock

        func now() -> Instant { inner.now() }

        func schedule(after delay: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
            Thread.sleep(forTimeInterval: 0.05)
            return inner.schedule(after: delay, work)
        }
    }

    /// 石沉大海的 connect 被数上的那一刻，它自己的时限已经在走了。用例拿「挂着的 connect 有 1 个」当记号去拨钟：
    /// 时限的闹钟要是这时还没排上，就会从拨过之后的时刻起算，到点不响（整包八路挤三核撞到一遍：
    /// `testConnectsStartedDuringAnOutage` 等满 30 秒，钟在 10 秒、闹钟排在 13 秒）。这里拿一只排闹钟要磨蹭
    /// 50 毫秒的钟把那一小段撑大：先记数后排闹钟的话，数上的那一刻钟上还是空的。
    func testASwallowedConnectIsCountedOnlyOnceItsTimeLimitIsRunning() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: SlowToSchedule(inner: clock))
        let listener = try base.listen(on: TransportEndpoint("peer:1"))
        fabric.swallowConnects(to: "peer:1")
        fabric.connectTimeout = .seconds(10)
        let connecting = Attempt { _ = try await fabric.connect(to: TransportEndpoint("peer:1")) }
        try await waitUntil("connect 挂着") { fabric.census.pendingConnects == 1 }
        XCTAssertEqual(clock.pendingCount, 1, "数上的那一刻，时限的闹钟已经排上了")

        clock.advance(by: .seconds(10))
        try await waitUntil("拨满 10 秒，连接失败", timeoutSeconds: 5) { connecting.isDone }
        XCTAssertEqual(connecting.error as? TransportError, .timedOut)
        XCTAssertEqual(fabric.census.pendingConnects, 0)
        await listener.close()
    }

    /// 断网时经「转发层」连出去（测试台上经模拟器的端口转发就是这样）：连接当场就成，发的被吃掉、什么也收不到；
    /// 网络恢复救不了它，到点被对方关掉。恢复之后新发起的连接才连到真的对端。
    func testConnectsDuringAnOutageCanLandOnAProxyThatGivesUp() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let listener = try base.listen(on: TransportEndpoint("peer:1"))
        let reached = Locked<[any Transport]>([])
        Task { for await transport in listener.connections { reached.update { $0.append(transport) } } }

        fabric.beginOutage(connects: .acceptedByProxy(givesUpAfter: .milliseconds(5500)))
        // 用完置空：收尾的清点里「还被拿着的连接对象」也要是 0。
        var stuck: (any Transport)? = try await withTimeout("转发层当场接下连接", seconds: 5) {
            try await fabric.connect(to: TransportEndpoint("peer:1"))
        }
        let inbox = Inbox(try XCTUnwrap(stuck))
        try await stuck?.send(Data("anyone there?".utf8))
        clock.advance(by: .seconds(3))
        await fabric.endOutage()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(inbox.isEnded, "网络恢复救不了已经连到转发层上的连接")
        XCTAssertTrue(reached.value.isEmpty, "真的对端没见过这条连接")

        clock.advance(by: .milliseconds(2499))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(inbox.isEnded, "转发层还没到放手的时候")
        clock.advance(by: .milliseconds(1))
        try await waitUntil("到点被对方关掉") { inbox.isEnded }
        XCTAssertEqual(inbox.count, 0)
        await stuck?.close()
        stuck = nil

        var fresh: (any Transport)? = try await fabric.connect(to: TransportEndpoint("peer:1"))
        try await waitUntil("恢复之后新发起的连到真的对端") { reached.value.count == 1 }
        await fresh?.close()
        fresh = nil
        for transport in reached.value { await transport.close() }
        await listener.close()
        let census = await fabric.settledCensus()
        XCTAssertTrue(census.isQuiet, "\(census)；\(fabric.leftovers().joined(separator: "；"))")
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 连到转发层上的连接被本端先关掉：转发层等着放手的那个闹钟随之撤掉。
    func testClosingAConnectionToTheProxyCancelsItsTimer() async throws {
        let clock = VirtualClock()
        let fabric = FaultInjectingFabric(InMemoryFabric(clock: clock), clock: clock)
        fabric.beginOutage(connects: .acceptedByProxy(givesUpAfter: .seconds(5)))
        var stuck: (any Transport)? = try await fabric.connect(to: TransportEndpoint("nobody:1"))
        XCTAssertEqual(clock.pendingCount, 1)
        await stuck?.close()
        XCTAssertEqual(clock.pendingCount, 0, "连接关了，闹钟不该留着")
        await assertSendFails(try XCTUnwrap(stuck), "关了之后再发")
        stuck = nil
        let census = await fabric.settledCensus()
        XCTAssertTrue(census.isQuiet, "\(census)；\(fabric.leftovers().joined(separator: "；"))")
    }

    /// 断网期间对端连进来的连接同样先断着：两头互相收不到，网络恢复后补上。
    func testConnectionsAcceptedDuringAnOutageAreHeldToo() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let listener = try fabric.listen(on: TransportEndpoint("me:9"))
        fabric.beginOutage()
        let far = try await base.connect(to: TransportEndpoint("me:9"))
        let near = try await withTimeout("接到连接", seconds: 10) { () -> any Transport in
            for await transport in listener.connections { return transport }
            throw TransportError.closed
        }
        let nearInbox = Inbox(near)
        let farInbox = Inbox(far)
        try await far.send(Data("hello".utf8))
        try await near.send(Data("hi".utf8))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(nearInbox.count + farInbox.count, 0, "断网期间两头都收不到")

        await fabric.endOutage()
        try await waitUntil("恢复后补上") {
            nearInbox.bytes == Data("hello".utf8) && farInbox.bytes == Data("hi".utf8)
        }
        await near.close()
        await far.close()
        await listener.close()
    }

    /// 带时延的连接断网再恢复：次序照旧不乱，恢复之后发的排在攒着的后面。
    func testAnOutageOnALinkWithLatencyKeepsTheOrder() async throws {
        var faults = LinkFaults()
        faults.latency = .milliseconds(20)
        let pair = try await makePair(faults)
        let farInbox = Inbox(pair.far)
        try await pair.near.send(Data([1]))
        pair.fabric.beginOutage()
        try await pair.near.send(Data([2]))
        try await pair.near.send(Data([3]))
        pair.clock.advance(by: .milliseconds(20))
        try await waitUntil("断网前发的那一个按时延到了") { farInbox.count == 1 }
        await pair.fabric.endOutage()
        try await pair.near.send(Data([4]))
        pair.clock.advance(by: .milliseconds(20))
        try await waitUntil("全部到齐") { farInbox.count == 4 }
        XCTAssertEqual(farInbox.bytes, Data([1, 2, 3, 4]))
    }

    // MARK: 连不上

    func testConnectIsRefusedTheGivenNumberOfTimes() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let listener = try base.listen(on: TransportEndpoint("peer:1"))
        _ = listener
        fabric.failConnects(to: "peer:1", times: 2)
        for attempt in 0..<2 {
            do {
                _ = try await fabric.connect(to: TransportEndpoint("peer:1"))
                XCTFail("第 \(attempt) 次应当被拒")
            } catch {
                XCTAssertEqual(error as? TransportError, .refused)
            }
        }
        let transport = try await fabric.connect(to: TransportEndpoint("peer:1"))
        await transport.close()
        XCTAssertEqual(fabric.rejectedConnects.map(\.endpoint), ["peer:1", "peer:1"])
        XCTAssertEqual(fabric.summary().count, 1, "被拒的不算建立过的连接")
    }

    func testSwallowedConnectTimesOut() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let listener = try base.listen(on: TransportEndpoint("peer:1"))
        _ = listener
        fabric.swallowConnects(to: "peer:1")
        fabric.connectTimeout = .seconds(3)
        let result = Locked<Result<Void, any Error>?>(nil)
        Task {
            do {
                _ = try await fabric.connect(to: TransportEndpoint("peer:1"))
                result.set(.success(()))
            } catch {
                result.set(.failure(error))
            }
        }
        try await waitUntil("connect 挂着") { fabric.census.pendingConnects == 1 }
        clock.advance(by: .milliseconds(2999))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(result.value, "没到时限，继续等")
        clock.advance(by: .milliseconds(1))
        try await waitUntil("到时限后失败") { result.value != nil }
        guard case .failure(let error)? = result.value else { return XCTFail("应当失败") }
        XCTAssertEqual(error as? TransportError, .timedOut)
        XCTAssertTrue(fabric.census.isQuiet, "\(fabric.census)")
    }

    /// 说得出「没连上是因为什么」的那一档（默认不说，和内存网络一样）：那个端点没人听是「对面明确拒了」；规则
    /// 拦下的是「到不了」（给的错误是没回音的算没回音）；连上了划掉。亿连宿拿「对面明确拒了」办事，所以断着
    /// 网的那几种不能也报成拒了。
    func testWhenToldToTheFabricSaysWhyAConnectFailed() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let peer = TransportEndpoint("peer:1")
        func expectNoConnection(_ what: String, line: UInt = #line) async {
            do {
                let transport = try await fabric.connect(to: peer)
                await transport.close()
                XCTFail("\(what)：前提——连不上", line: line)
            } catch {}
        }

        await expectNoConnection("没人听")
        XCTAssertNil(fabric.lastConnectFailure(to: peer), "默认不说")

        fabric.reportsWhyNotConnected = true
        await expectNoConnection("没人听")
        XCTAssertEqual(fabric.lastConnectFailure(to: peer)?.reason, .refused)

        let listener = try base.listen(on: peer)
        fabric.failConnects(to: "peer:1", times: 1)
        await expectNoConnection("被规则拦下")
        XCTAssertEqual(fabric.lastConnectFailure(to: peer)?.reason, .unreachable, "有人听也连不上：到不了，不是拒了")
        fabric.failConnects(to: "peer:1", times: 1, with: .timedOut)
        await expectNoConnection("被规则拦下，没回音")
        XCTAssertEqual(fabric.lastConnectFailure(to: peer)?.reason, .timedOut)

        let transport = try await fabric.connect(to: peer)
        XCTAssertNil(fabric.lastConnectFailure(to: peer), "连上了就划掉")
        XCTAssertNil(fabric.lastConnectFailure(to: TransportEndpoint("peer:2")), "别的端点各记各的")
        await transport.close()
        await listener.close()
    }

    /// 网络回来了：正石沉大海的连接请求接着连上（不必等满时限再重来），之后的也不再拦。
    func testSwallowedConnectsGoThroughOnceTheNetworkIsBack() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let listener = try base.listen(on: TransportEndpoint("peer:1"))
        let accepted = Locked<[any Transport]>([])
        let accepting = Task {
            for await transport in listener.connections { accepted.update { $0.append(transport) } }
        }
        fabric.swallowConnects(to: "peer:1")
        fabric.connectTimeout = .seconds(10)
        let pending = Locked<(any Transport)?>(nil)
        let connecting = Attempt { pending.set(try await fabric.connect(to: TransportEndpoint("peer:1"))) }
        try await waitUntil("connect 挂着") { fabric.census.pendingConnects == 1 }
        clock.advance(by: .seconds(4))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(connecting.isDone, "网络没回来、也没到时限：继续挂着")

        fabric.stopSwallowingConnects()
        try await waitUntil("挂着的那次连上了") { connecting.isDone }
        XCTAssertTrue(connecting.succeeded, "实际是 \(String(describing: connecting.error))")
        XCTAssertEqual(fabric.census.pendingConnects, 0)
        XCTAssertEqual(clock.pendingCount, 0, "连接时限的闹钟撤了")
        XCTAssertTrue(fabric.rejectedConnects.isEmpty, "没有算成一次连接失败")

        let later = try await fabric.connect(to: TransportEndpoint("peer:1"))
        try await waitUntil("对端接到两条连接") { accepted.value.count == 2 }
        await later.close()
        await pending.value?.close()
        pending.set(nil)
        for transport in accepted.value { await transport.close() }
        accepted.set([])
        await listener.close()
        accepting.cancel()
    }

    // MARK: 接进来的连接

    func testAcceptedConnectionsAreNumberedAndFaultedIndividually() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        fabric.inject(.cut(.reset, .immediately), on: .accepted("me:9", ordinal: 1))
        let listener = try fabric.listen(on: TransportEndpoint("me:9"))
        var accepted: [any Transport] = []
        var inboxes: [Inbox] = []
        var dialers: [any Transport] = []
        for _ in 0..<3 {
            dialers.append(try await base.connect(to: TransportEndpoint("me:9")))
            let transport = try await withTimeout("接到连接", seconds: 10) { () -> any Transport in
                for await transport in listener.connections { return transport }
                throw TransportError.closed
            }
            accepted.append(transport)
            inboxes.append(Inbox(transport))
        }
        let all = inboxes
        try await waitUntil("只有第 1 条被断") { all[1].isEnded }
        XCTAssertFalse(all[0].isEnded || all[2].isEnded)
        XCTAssertEqual(
            fabric.summary().map(\.id),
            (0..<3).map { LinkID(endpoint: "me:9", role: .accepted, ordinal: $0) })
        XCTAssertEqual(fabric.summary().map(\.fate), [.open, .reset, .open])
    }

    func testListenerCloseFreesTheEndpointAndEndsTheStream() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let listener = try fabric.listen(on: TransportEndpoint("me:9"))
        XCTAssertEqual(listener.port, 9)
        XCTAssertThrowsError(try fabric.listen(on: TransportEndpoint("me:9")), "端点已被占用")
        XCTAssertEqual(fabric.census.listeners, 1)
        await listener.close()
        try await withTimeout("连接流结束", seconds: 10) { for await _ in listener.connections {} }
        let again = try fabric.listen(on: TransportEndpoint("me:9"))
        await again.close()
        let census = await fabric.settledCensus()
        XCTAssertTrue(census.isQuiet, "\(census)")
    }

    /// 监听口关闭时，接进来却没被取走的连接要一并关掉（真套接字上内核会复位它们），
    /// 不能留着对端干等。
    func testListenerCloseDropsConnectionsNobodyTook() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let listener = try fabric.listen(on: TransportEndpoint("me:9"))
        let taken = try await base.connect(to: TransportEndpoint("me:9"))
        let orphan = try await base.connect(to: TransportEndpoint("me:9"))
        let takenInbox = Inbox(taken)
        let orphanInbox = Inbox(orphan)
        let accepted = try await withTimeout("取走第一条", seconds: 10) { () -> any Transport in
            for await transport in listener.connections { return transport }
            throw TransportError.closed
        }
        try await waitUntil("第二条已接入、排在队里") { fabric.summary().count == 2 }
        await listener.close()
        try await waitUntil("没人取的那条被关掉，对端读到结束") { orphanInbox.isEnded }
        XCTAssertFalse(takenInbox.isEnded, "已经取走的那条不受影响")
        XCTAssertEqual(fabric.summary().map(\.closedByOwner), [false, true])
        await accepted.close()
    }

    /// 等连接的任务被取消时要能醒过来（与普通 AsyncStream 一样），否则限时等待之类的写法会挂死。
    func testWaitingForAConnectionRespondsToCancellation() async throws {
        let clock = VirtualClock()
        let fabric = FaultInjectingFabric(InMemoryFabric(clock: clock), clock: clock)
        let listener = try fabric.listen(on: TransportEndpoint("me:9"))
        let finished = Locked(false)
        let waiter = Task {
            for await _ in listener.connections {}
            finished.set(true)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(finished.value)
        waiter.cancel()
        try await waitUntil("取消后等待结束") { finished.value }
        await listener.close()
        let census = await fabric.settledCensus()
        XCTAssertTrue(census.isQuiet, "\(census)")
    }

    // MARK: 清点

    func testCensusNamesWhatWasLeftBehind() async throws {
        let clock = VirtualClock()
        let base = InMemoryFabric(clock: clock)
        let fabric = FaultInjectingFabric(base, clock: clock)
        let peer = try base.listen(on: TransportEndpoint("peer:1"))
        _ = peer
        XCTAssertTrue(fabric.census.isQuiet)

        // 监听口没关。
        let listener = try fabric.listen(on: TransportEndpoint("me:9"))
        var leaked = await fabric.settledCensus(timeoutNanos: 50_000_000)
        XCTAssertEqual(leaked.listeners, 1)
        await listener.close()

        // 连接没 close 就丢了：对象放了，但连接还开着。
        do {
            _ = try await fabric.connect(to: TransportEndpoint("peer:1"))
        }
        leaked = await fabric.settledCensus(timeoutNanos: 50_000_000)
        XCTAssertEqual(leaked.unclosedLinks, 1, "\(leaked)")
        XCTAssertEqual(leaked.retainedLinks, 0, "\(leaked)")
        XCTAssertEqual(fabric.summary().filter { !$0.closedByOwner }.map(\.id.description), ["→peer:1#0"])

        // 连接 close 了，但对象还被攥着。
        let held = try await fabric.connect(to: TransportEndpoint("peer:1"))
        await held.close()
        leaked = await fabric.settledCensus(timeoutNanos: 50_000_000)
        XCTAssertEqual(leaked.unclosedLinks, 1)
        XCTAssertEqual(leaked.retainedLinks, 1, "\(leaked)")
        _ = held
    }

    func testCensusIsQuietAfterACleanShutdown() async throws {
        var faults = LinkFaults()
        faults.latency = .milliseconds(5)
        faults.bytesPerSecond = 1_000_000
        var pair: Pair? = try await makePair(faults)
        let fabric = try XCTUnwrap(pair?.fabric)
        let clock = try XCTUnwrap(pair?.clock)
        let outcome = SendOutcome(try XCTUnwrap(pair?.near), Data(repeating: 1, count: 1000))
        try await waitUntil("发送方在等额度") { fabric.census.parkedSends == 1 }
        XCTAssertFalse(fabric.census.isQuiet)
        clock.advance(by: .milliseconds(10))
        try await waitUntil("发完") { outcome.isDone }
        await pair?.near.close()
        await pair?.far.close()
        pair = nil
        let census = await fabric.settledCensus()
        XCTAssertTrue(census.isQuiet, "收尾之后应当什么都不剩：\(census)")
        fabric.forgetFinishedLinks()
        XCTAssertEqual(fabric.summary().count, 0)
    }

    func testSummaryCountsSendsAndReceives() async throws {
        let pair = try await makePair()
        let nearInbox = Inbox(pair.near)
        try await pair.near.send(Data(count: 10))
        try await pair.near.send(Data(count: 5))
        try await pair.far.send(Data(count: 7))
        try await waitUntil("收到") { nearInbox.count == 7 }
        let summary = pair.link.summary
        XCTAssertEqual(summary.id, LinkID(endpoint: "peer:1", role: .dialed, ordinal: 0))
        XCTAssertEqual(
            [summary.sends, summary.bytesSent, summary.receives, summary.bytesReceived], [2, 15, 1, 7])
        XCTAssertEqual(summary.fate, .open)
        XCTAssertFalse(summary.closedByOwner)
    }

    // MARK: 定时器清点

    func testTimerCensusClockCountsWhatIsStillPending() {
        let virtual = VirtualClock()
        let clock = TimerCensusClock(virtual)
        let fired = Locked(0)
        let first = clock.schedule(after: .milliseconds(10)) { fired.update { $0 += 1 } }
        _ = clock.schedule(after: .milliseconds(20)) { fired.update { $0 += 1 } }
        XCTAssertEqual(clock.pendingTimers, 2)
        first.cancel()
        first.cancel()
        XCTAssertEqual(clock.pendingTimers, 1, "撤销只算一次")
        virtual.advance(by: .milliseconds(30))
        XCTAssertEqual(clock.pendingTimers, 0)
        XCTAssertEqual(fired.value, 1, "撤掉的那个不再触发")
    }

    /// 还挂着的那几只说得出各自定了多久、挂了多久：收尾后「还挂着定时器」时靠它认是谁的。
    func testTimerCensusClockSaysHowLongEachPendingTimerWasSetFor() {
        let virtual = VirtualClock()
        let clock = TimerCensusClock(virtual)
        XCTAssertEqual(clock.pendingDescription, "没有")
        let stall = clock.schedule(after: .seconds(5)) {}
        virtual.advance(by: .milliseconds(1500))
        _ = clock.schedule(after: .milliseconds(400)) {}
        virtual.advance(by: .milliseconds(250))
        XCTAssertEqual(
            clock.pendingDescription, "定了 5.000 秒的（已经挂了 1.750 秒）、定了 0.400 秒的（已经挂了 0.250 秒）")
        stall.cancel()
        XCTAssertEqual(clock.pendingDescription, "定了 0.400 秒的（已经挂了 0.250 秒）")
        virtual.advance(by: .milliseconds(150))
        XCTAssertEqual(clock.pendingDescription, "没有", "到点的、撤掉的都不再列")
    }

    /// 盯上此刻挂着的那几只之后，分得清它们是被撤掉的、还挂着的，还是留到点才没的。
    func testTimerCensusClockTellsCancelledTimersFromThoseLeftToExpire() {
        let virtual = VirtualClock()
        let clock = TimerCensusClock(virtual)
        let cancelledLater = clock.schedule(after: .seconds(1)) {}
        _ = clock.schedule(after: .milliseconds(300)) {}
        let watched = clock.watchPending()
        XCTAssertEqual(watched.count, 2)
        let unrelated = clock.schedule(after: .seconds(5)) {}
        XCTAssertEqual(clock.stillPending(among: watched), [.seconds(1), .milliseconds(300)], "盯上之后才挂的不算")
        XCTAssertEqual(clock.expired(among: watched), [])

        cancelledLater.cancel()
        XCTAssertEqual(clock.stillPending(among: watched), [.milliseconds(300)])
        XCTAssertEqual(clock.expired(among: watched), [], "被撤掉的不算「留到点」")

        virtual.advance(by: .milliseconds(300))
        XCTAssertEqual(clock.stillPending(among: watched), [])
        XCTAssertEqual(clock.expired(among: watched), [.milliseconds(300)], "这一只是到点才没的")
        XCTAssertEqual(clock.pendingTimers, 1)
        unrelated.cancel()
        XCTAssertEqual(clock.expired(among: clock.watchPending()), [])
    }
}

/// 撤销之后仍把回调留着不放的时钟（系统时钟就是这样：撤销只是打个标记，回调要到原定时刻才被释放）。
private final class HoardingClock: TimeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [@Sendable () -> Void] = []

    func now() -> Instant { Instant(nanos: 0) }

    func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
        lock.withLock { kept.append(work) }
        return Ignored()
    }

    private struct Ignored: CancelToken {
        func cancel() {}
    }
}

extension FaultInjectingFabricTests {
    /// 被撤销的定时器当场放掉它的回调（连同回调攥着的对象），不管底层时钟留不留着。
    func testCancelledTimerLetsGoOfWhatItsCallbackHolds() {
        final class Payload: Sendable {}
        let clock = TimerCensusClock(HoardingClock())
        weak var watched: Payload?
        var token: CancelToken?
        do {
            let payload = Payload()
            watched = payload
            token = clock.schedule(after: .seconds(60)) { _ = payload }
        }
        XCTAssertNotNil(watched, "还没撤销：回调攥着它")
        token?.cancel()
        XCTAssertNil(watched, "撤销之后就该放手")
        XCTAssertEqual(clock.pendingTimers, 0)
    }
}

/// 加锁的小盒子。
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
    @discardableResult
    func update<Result>(_ change: (inout Value) -> Result) -> Result { lock.withLock { change(&stored) } }
}
