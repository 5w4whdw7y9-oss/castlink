import CastLinkCore
import CastLinkPorts
import Foundation
import WebSocketCodec
import XCTest

@testable import BrowserReceiver
@testable import Simulation

/// 没了动静的观众，监听口自己发现并关掉（`BrowserViewerSilence`）。
///
/// 设备关了机、走出了网络的观众不会发 FIN。画面静着、没什么要发给它的时候谁也发现不了它没了：它一直算一位
/// 观众，给人看的「几位在看」跟着多算。监听口每 10 秒向每位观众发一个 ping，从它那儿 20 秒没收到任何东西就关。
///
/// 这里的「浏览器」是握完手之后自己收发原始帧的连接：回不回 pong、说不说话都由用例定。钟是虚拟的，一步只拨
/// 一个间隔，拨之前先等上一步的东西确实到了——真的钟十秒才走一步，对端有的是工夫回；虚拟钟一拨就是十秒，
/// 不等的话比的就是两个任务谁跑得快（这也是这个开关默认不开、由组合根给的原因）。
final class BrowserViewerSilenceTests: XCTestCase {
    private static let endpoint = TransportEndpoint("192.168.1.23:8080")
    private static let host = "192.168.1.23:8080"
    private static let mask: [UInt8] = [9, 8, 7, 6]

    private actor Viewers {
        private(set) var channels: [any BrowserChannel] = []
        func add(_ channel: any BrowserChannel) { channels.append(channel) }
        func count() -> Int { channels.count }
        func first() -> (any BrowserChannel)? { channels.first }
    }

    private struct Server: Sendable {
        let fabric: InMemoryFabric
        let listener: BrowserHTTPListener
        let viewers: Viewers

        /// 服务端为头一位观众造的通道。
        func channel(file: StaticString = #filePath, line: UInt = #line) async throws
            -> WebSocketServerChannel
        {
            try await waitUntil("观众通道", file: file, line: line) { await viewers.count() == 1 }
            let first = await viewers.first()
            return try XCTUnwrap(first as? WebSocketServerChannel, file: file, line: line)
        }
    }

    /// - Parameters:
    ///   - clock: 监听口用的钟。
    ///   - wrap: 给监听口的连接外面再包一层（要把服务端往外发的东西堵住时用）。
    private func makeServer(
        clock: any TimeSource, silence: BrowserViewerSilence? = .standard,
        wrap: (any TransportListener) -> any TransportListener = { $0 }
    ) throws -> Server {
        let fabric = InMemoryFabric()
        let listener = BrowserHTTPListener(
            listener: wrap(try fabric.listen(on: Self.endpoint)), clock: clock,
            configuration: BrowserHTTPListener.Configuration(viewerSilence: silence))
        let viewers = Viewers()
        Task { for await channel in listener.viewers { await viewers.add(channel) } }
        addTeardownBlock { await listener.close() }
        return Server(fabric: fabric, listener: listener, viewers: viewers)
    }

    /// 一位观众那一头：握完手，把服务端发来的帧都记下来；连接被关了也记着。
    private final class RawViewer: @unchecked Sendable {
        let transport: any Transport
        private let lock = NSLock()
        private var received: [WebSocketFrame] = []
        private var ended = false

        init(transport: any Transport, leftover: Data) {
            self.transport = transport
            Task { [weak self] in
                var decoder = WebSocketFrameDecoder(role: .client)
                decoder.append(leftover)
                self?.take(&decoder)
                for await chunk in transport.incoming {
                    decoder.append(chunk)
                    self?.take(&decoder)
                }
                self?.markEnded()
            }
        }

        private func take(_ decoder: inout WebSocketFrameDecoder) {
            while let frame = try? decoder.next() { lock.withLock { received.append(frame) } }
        }

        private func markEnded() { lock.withLock { ended = true } }

        var frames: [WebSocketFrame] { lock.withLock { received } }
        var pings: Int { frames.filter { $0.opcode == .ping }.count }
        /// 服务端把这条连接关了。
        var closed: Bool { lock.withLock { ended } }

        func pong() async throws {
            try await transport.send(
                WebSocketFrame(opcode: .pong).encoded(maskKey: BrowserViewerSilenceTests.mask))
        }

        /// 页面自己说一句（内容随便，监听口只看「有东西来」）。
        func say(_ text: String = #"{"type":"ping","t0":1}"#) async throws {
            try await transport.send(
                WebSocketFrame(opcode: .text, payload: Data(text.utf8))
                    .encoded(maskKey: BrowserViewerSilenceTests.mask))
        }
    }

    /// 握手，之后直接收发原始帧。
    private func connect(_ fabric: InMemoryFabric) async throws -> RawViewer {
        try await withTimeout("WebSocket 握手（原始）") {
            let transport = try await fabric.connect(to: Self.endpoint)
            let key = "AQIDBAUGBwgJCgsMDQ4PEA=="
            try await transport.send(
                WebSocketHandshake.upgradeRequest(
                    host: Self.host, path: "/stream", key: key, origin: "http://\(Self.host)"))
            var buffer = Data()
            for await chunk in transport.incoming {
                buffer.append(chunk)
                if let consumed = try WebSocketHandshake.validateResponse(buffer, key: key) {
                    return RawViewer(transport: transport, leftover: Data(buffer.dropFirst(consumed)))
                }
            }
            throw TransportError.closed
        }
    }

    /// 拨过一个间隔（10 秒）。拨之前确认那只闹钟已经挂上。
    private func tick(_ clock: VirtualClock, file: StaticString = #filePath, line: UInt = #line) async throws
    {
        try await waitUntil("看动静的闹钟挂上了", file: file, line: line) {
            clock.pendingDelays == [.seconds(10)]
        }
        clock.advance(by: .seconds(10))
    }

    /// 等服务端确实读到了观众刚发的东西（读到的那一刻就是此刻：钟没再拨过）。
    private func heard(
        _ channel: WebSocketServerChannel, at clock: VirtualClock, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await waitUntil("服务端读到了它发的东西", file: file, line: line) {
            channel.lastHeardAt == clock.now()
        }
    }

    /// 等上一个 ping 在服务端这头写完。写完之前到点的那一眼不发下一个（防着对端不收时一个一个攒下去）；观众
    /// 那头已经看到这个 ping，不等于这头的发送已经返回、记上「写完了」——机器忙的时候两者隔得开。用例看到
    /// ping 就紧跟着拨钟的话，下一眼会落在「还没写完」上、不发 ping，然后干等到超时（机器负载
    /// 20 多的时候撞到过）。所以：下一步还指望它再发一个 ping 的，拨钟之前先过这里。
    private func pingWritten(
        _ channel: WebSocketServerChannel, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil("上一个 ping 在服务端写完了", file: file, line: line) { !channel.pingIsInFlight }
    }

    // MARK: - 关不关

    /// 握完手就再没动静：第 10 秒收到一个 ping，第 20 秒被关掉——不发关闭帧（对端多半已经不在）。
    func testAViewerThatGoesSilentIsPingedAtTenSecondsAndClosedAtTwenty() async throws {
        let clock = VirtualClock()
        let server = try makeServer(clock: clock)
        let viewer = try await connect(server.fabric)
        let channel = try await server.channel()

        try await tick(clock)
        try await waitUntil("第 10 秒：一个 ping") { viewer.pings == 1 }
        XCTAssertFalse(viewer.closed, "才 10 秒，不关")
        XCTAssertFalse(channel.wentSilent)

        try await tick(clock)
        try await waitUntil("第 20 秒：关掉") { viewer.closed }
        XCTAssertTrue(channel.wentSilent, "是因为没动静关的")
        XCTAssertEqual(viewer.frames.map(\.opcode), [.ping], "关的那一下不再发 ping，也不发关闭帧")
        try await waitUntil("钟上不留闹钟") { clock.pendingCount == 0 }
    }

    /// 每个 ping 都回了 pong 的观众（页面自己一句话不说也行：回 pong 的是浏览器的网络栈）一直留着。
    func testAViewerThatAnswersEveryPingStays() async throws {
        let clock = VirtualClock()
        let server = try makeServer(clock: clock)
        let viewer = try await connect(server.fabric)
        let channel = try await server.channel()

        for round in 1...6 {
            try await tick(clock)
            try await waitUntil("第 \(round) 个 ping") { viewer.pings == round }
            try await pingWritten(channel)
            try await viewer.pong()
            try await heard(channel, at: clock)
        }
        XCTAssertFalse(viewer.closed, "一分钟里每个 ping 都回了")
        XCTAssertFalse(channel.wentSilent)
    }

    /// 不回 pong、但自己一直在说话的观众也留着：收到什么都算动静。
    func testAnythingTheViewerSaysCountsAsASignOfLife() async throws {
        let clock = VirtualClock()
        let server = try makeServer(clock: clock)
        let viewer = try await connect(server.fabric)
        let channel = try await server.channel()

        for round in 1...6 {
            try await tick(clock)
            try await waitUntil("第 \(round) 个 ping") { viewer.pings == round }
            try await pingWritten(channel)
            try await viewer.say()
            try await heard(channel, at: clock)
        }
        XCTAssertFalse(viewer.closed, "它一直在说话")
    }

    /// 20 秒是从它最后一次有动静算起的，不是从连上算起的。
    func testTheTwentySecondsRunFromTheLastThingHeard() async throws {
        let clock = VirtualClock()
        let server = try makeServer(clock: clock)
        let viewer = try await connect(server.fabric)
        let channel = try await server.channel()

        try await tick(clock)
        try await waitUntil("第 10 秒的 ping") { viewer.pings == 1 }
        try await viewer.pong()
        try await heard(channel, at: clock)  // 最后一次动静：第 10 秒
        try await pingWritten(channel)

        try await tick(clock)
        try await waitUntil("第 20 秒的 ping") { viewer.pings == 2 }
        XCTAssertFalse(viewer.closed, "离最后一次动静才 10 秒")

        try await tick(clock)
        try await waitUntil("第 30 秒：离最后一次动静满 20 秒，关") { viewer.closed }
        XCTAssertEqual(viewer.pings, 2)
        XCTAssertTrue(channel.wentSilent)
    }

    /// 没给这个开关的监听口（默认）：不挂闹钟、不发 ping、多久没动静都不关。
    func testWithoutTheSettingNothingIsScheduledAndNobodyIsClosed() async throws {
        let clock = VirtualClock()
        let server = try makeServer(clock: clock, silence: nil)
        let viewer = try await connect(server.fabric)
        let channel = try await server.channel()
        try await waitUntil("握手那一段的时限撤了") { clock.pendingCount == 0 }

        clock.advance(by: .seconds(600))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(viewer.frames, [])
        XCTAssertFalse(viewer.closed)
        XCTAssertFalse(channel.wentSilent)
        XCTAssertEqual(BrowserHTTPListener.Configuration().viewerSilence, nil, "默认不开，组合根自己给")
    }

    /// 观众自己走了：挂着的闹钟撤掉，不算「没动静」。
    func testAViewerThatLeavesByItselfTakesItsTimerWithIt() async throws {
        let clock = VirtualClock()
        let server = try makeServer(clock: clock)
        let viewer = try await connect(server.fabric)
        let channel = try await server.channel()
        try await waitUntil("闹钟挂上了") { clock.pendingDelays == [.seconds(10)] }

        await viewer.transport.close()
        try await waitUntil("钟上不留闹钟") { clock.pendingCount == 0 }
        XCTAssertFalse(channel.wentSilent)
    }

    /// 标准的那一档：每 10 秒探一次，20 秒没动静就关。
    func testTheStandardSettingIsTenAndTwentySeconds() {
        XCTAssertEqual(
            BrowserViewerSilence.standard,
            BrowserViewerSilence(pingEvery: .seconds(10), closeAfter: .seconds(20)))
    }

    // MARK: - 发出去的 ping 卡住时

    /// 可以把服务端往外发的东西堵住的一层：模拟对端不收数据（它自己照样能说话）。
    private final class SendGate: @unchecked Sendable {
        private let lock = NSLock()
        private var blocked = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        /// 正卡着的发送个数。
        var parked: Int { lock.withLock { waiters.count } }
        func block() { lock.withLock { blocked = true } }

        func unblock() {
            let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                blocked = false
                defer { waiters = [] }
                return waiters
            }
            parked.forEach { $0.resume() }
        }

        func pass() async {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let goes = lock.withLock { () -> Bool in
                    if !blocked { return true }
                    waiters.append(waiter)
                    return false
                }
                if goes { waiter.resume() }
            }
        }
    }

    private struct GatedTransport: Transport {
        let inner: any Transport
        let gate: SendGate

        var incoming: AsyncStream<Data> { inner.incoming }
        var peerAddress: String? { inner.peerAddress }

        func send(_ data: Data) async throws {
            await gate.pass()
            try await inner.send(data)
        }

        func close() async { await inner.close() }
    }

    private final class GatedListener: TransportListener, @unchecked Sendable {
        let connections: AsyncStream<any Transport>
        let port: UInt16
        private let inner: any TransportListener

        init(_ inner: any TransportListener, gate: SendGate) {
            self.inner = inner
            port = inner.port
            var continuation: AsyncStream<any Transport>.Continuation!
            connections = AsyncStream { continuation = $0 }
            Self.forward(inner, to: continuation, gate: gate)
        }

        private static func forward(
            _ inner: any TransportListener, to continuation: AsyncStream<any Transport>.Continuation,
            gate: SendGate
        ) {
            Task {
                for await transport in inner.connections {
                    continuation.yield(GatedTransport(inner: transport, gate: gate))
                }
                continuation.finish()
            }
        }

        func close() async { await inner.close() }
    }

    /// 对端不收数据、发出去的 ping 写不完的时候，不再发第二个、第三个（它自己还在说话，所以不会被当成
    /// 没动静关掉——卡着的发送要是每十秒多一个，就一直攒下去）；写完了，下一次照常发。
    func testAPingThatCannotGetOutIsNotFollowedByAnother() async throws {
        let clock = VirtualClock()
        let gate = SendGate()
        let server = try makeServer(clock: clock) { GatedListener($0, gate: gate) }
        let viewer = try await connect(server.fabric)
        let channel = try await server.channel()
        addTeardownBlock { gate.unblock() }

        gate.block()
        try await tick(clock)
        try await waitUntil("头一个 ping 卡在发送上") { gate.parked == 1 }
        for _ in 0..<3 {
            try await viewer.say()
            try await heard(channel, at: clock)
            try await tick(clock)
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(gate.parked, 1, "卡着的还是那一个")
        }
        XCTAssertFalse(viewer.closed)

        gate.unblock()
        try await waitUntil("卡着的那一个发出去了") { viewer.pings == 1 }
        try await pingWritten(channel)
        try await viewer.say()
        try await heard(channel, at: clock)
        try await tick(clock)
        try await waitUntil("写完之后，下一次照常发") { viewer.pings == 2 }
    }

    // MARK: - 我们自己停过（进程被系统挂起）

    /// 手拨的钟：时刻由用例直接定；挂上的闹钟不自己到点，用例叫它到点。
    private final class HandClock: TimeSource, @unchecked Sendable {
        private final class Token: CancelToken, @unchecked Sendable {
            private let lock = NSLock()
            private var cancelled = false
            func cancel() { lock.withLock { cancelled = true } }
            var isCancelled: Bool { lock.withLock { cancelled } }
        }

        private let lock = NSLock()
        private var current: Int64 = 0
        private var armed: [(after: TimeSpan, token: Token, work: @Sendable () -> Void)] = []

        func now() -> Instant { lock.withLock { Instant(nanos: current) } }

        func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
            let token = Token()
            lock.withLock { armed.append((after, token, work)) }
            return token
        }

        /// 还挂着（没撤、没到点）的闹钟各自的时长。
        var pending: [TimeSpan] { lock.withLock { armed.filter { !$0.token.isCancelled }.map(\.after) } }

        /// 把时刻定到第 `seconds` 秒，然后让挂着的那只闹钟到点。
        func fire(atSecond seconds: Int64) {
            let work = lock.withLock { () -> (@Sendable () -> Void)? in
                current = seconds * 1_000_000_000
                armed.removeAll { $0.token.isCancelled }
                return armed.isEmpty ? nil : armed.removeFirst().work
            }
            work?()
        }
    }

    /// 闹钟比该到的时候晚了很多才到（App 被系统挂起了五分钟）：不能当成「对端五分钟没动静」当场关掉——它那段
    /// 时间发来的东西可能还没轮到读。从这一刻重新算，给它完整的 20 秒。
    func testATimerThatComesLateGivesTheViewerAFreshTwentySeconds() async throws {
        let clock = HandClock()
        let server = try makeServer(clock: clock)
        let viewer = try await connect(server.fabric)
        let channel = try await server.channel()
        try await waitUntil("闹钟挂上了") { clock.pending == [.seconds(10)] }

        clock.fire(atSecond: 300)
        try await waitUntil("晚到的这一次只发 ping") { viewer.pings == 1 }
        XCTAssertFalse(viewer.closed)
        XCTAssertFalse(channel.wentSilent)
        try await pingWritten(channel)

        try await waitUntil("下一只闹钟挂上了") { clock.pending == [.seconds(10)] }
        clock.fire(atSecond: 310)
        try await waitUntil("之后 10 秒：再一个 ping") { viewer.pings == 2 }
        XCTAssertFalse(viewer.closed)

        try await waitUntil("下一只闹钟挂上了") { clock.pending == [.seconds(10)] }
        clock.fire(atSecond: 320)
        try await waitUntil("之后 20 秒还是没动静：关") { viewer.closed }
        XCTAssertTrue(channel.wentSilent)
    }

    /// 晚了、但离上一眼还没满 20 秒（第 19 秒才到）：照常算，不重来。
    func testATimerThatIsOnlyALittleLateIsNotAFreshStart() async throws {
        let clock = HandClock()
        let server = try makeServer(clock: clock)
        let viewer = try await connect(server.fabric)
        _ = try await server.channel()
        try await waitUntil("闹钟挂上了") { clock.pending == [.seconds(10)] }

        clock.fire(atSecond: 19)
        try await waitUntil("第 19 秒：一个 ping") { viewer.pings == 1 }
        try await waitUntil("下一只闹钟挂上了") { clock.pending == [.seconds(10)] }
        clock.fire(atSecond: 29)
        try await waitUntil("第 29 秒：连上之后一直没动静，关") { viewer.closed }
    }

    /// 头一眼正好第 20 秒才到（离上一眼满了 `closeAfter`）：算我们自己晚了，不关——它连一个 ping 都还没收到过，
    /// 「20 秒没动静」说明不了什么。从这一刻重新算：发 ping，之后 20 秒还是没动静才关。
    func testAFirstLookThatComesAFullTwentySecondsLateDoesNotCloseAViewerNeverPinged() async throws {
        let clock = HandClock()
        let server = try makeServer(clock: clock)
        let viewer = try await connect(server.fabric)
        let channel = try await server.channel()
        try await waitUntil("闹钟挂上了") { clock.pending == [.seconds(10)] }

        clock.fire(atSecond: 20)
        try await waitUntil("第 20 秒：只发 ping") { viewer.pings == 1 }
        XCTAssertFalse(viewer.closed)
        XCTAssertFalse(channel.wentSilent)
        try await pingWritten(channel)

        try await waitUntil("下一只闹钟挂上了") { clock.pending == [.seconds(10)] }
        clock.fire(atSecond: 30)
        try await waitUntil("第 30 秒：再一个 ping") { viewer.pings == 2 }
        try await waitUntil("下一只闹钟挂上了") { clock.pending == [.seconds(10)] }
        clock.fire(atSecond: 40)
        try await waitUntil("第 40 秒：从重新算起满 20 秒，关") { viewer.closed }
        XCTAssertTrue(channel.wentSilent)
    }

    // MARK: - 整条：观众数

    /// 走到会话那一层：没了动静的观众被关掉之后不再算「在看」，走的那一笔记成 `silent`。
    func testAViewerThatVanishesStopsCountingAsWatching() async throws {
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let sink = BrowserReceiverSink.http(
            port: 8080, bind: "192.168.1.23",
            configuration: BrowserHTTPListener.Configuration(viewerSilence: .standard))
        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        let connected = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        let session = try XCTUnwrap(connected as? BrowserMultiViewerSession)
        addTeardownBlock { await session.teardown() }

        let viewer = try await connect(fabric)
        try await viewer.say(#"{"type":"ready","decoder":"webcodecs","viewer":"v","h265":true}"#)
        try await waitUntil("它算一位观众") { session.liveStats?.viewers == 1 }
        // 等会话回了它的「准备好了」再拨钟（一连上先有一条 hello，回「准备好了」的是第二条 format）：它这一句是在
        // 第 0 秒读到的，之后再没动静。
        try await waitUntil("会话回了它的「准备好了」") {
            viewer.frames.filter { $0.opcode == .text }.count == 2
        }

        try await tick(clock)
        try await waitUntil("第 10 秒的 ping") { viewer.pings == 1 }
        XCTAssertEqual(session.liveStats?.viewers, 1)
        try await tick(clock)
        try await waitUntil("第 20 秒：它不再算在看") { session.liveStats?.viewers == 0 }

        try await waitUntil("走的那一笔记下了") { notes.notes(about: "browser.viewer.left").count == 1 }
        let left = try XCTUnwrap(notes.notes(about: "browser.viewer.left").first)
        XCTAssertEqual(left.fields.first { $0.name == "why" }?.value, "silent")
    }

    // MARK: - 组合根

    /// 这个开关默认不开，所以 App 和预览工具两处组合根各自给的那一句得一直在：没了它，手机上「几位在看」
    /// 又会把已经不在的观众数进去。
    func testBothCompositionRootsTurnItOn() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in [
            "App/CastLinkApp/LiveEnvironment.swift", "Sources/Tools/CastLinkPreview/ServeCommand.swift",
        ] {
            let text = try String(contentsOf: repository.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(text.contains("viewerSilence: .standard"), "\(file) 里没有给 viewerSilence")
        }
    }
}
