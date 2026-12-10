import CarLifeProtocol
import CarLifeSink
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 一台由用例一步步驱动的 CarLife 车机：连哪几条通道、发什么消息、什么时候断，都由用例说了算；
/// 手机发来的每条消息按通道记下。
private final class MiniCar: @unchecked Sendable {
    struct Received: Equatable, Sendable {
        let id: Int
        let payload: Data
    }

    private let fabric: any TransportFabric
    private let lock = NSLock()
    private var listener: (any TransportListener)?
    private var links: [Int: any Transport] = [:]
    private var received: [Int: [Received]] = [:]
    private var ended: Set<Int> = []
    private var pokeCount = 0
    private var sendCount = 0

    init(fabric: any TransportFabric) {
        self.fabric = fabric
    }

    /// 在发现端口上等手机「敲门」。
    func listen() throws {
        let listener = try fabric.listen(on: TransportEndpoint("carlife-car:7999"))
        lock.withLock { self.listener = listener }
        Task {
            for await poke in listener.connections {
                for await _ in poke.incoming { break }
                await poke.close()
                self.lock.withLock { self.pokeCount += 1 }
            }
        }
    }

    var pokes: Int { lock.withLock { pokeCount } }
    /// 车机到目前为止在各通道上一共发了多少条消息。
    var sentCount: Int { lock.withLock { sendCount } }

    /// 反连手机的这几条通道，并开始记录手机在上面发来的消息。
    func connect(_ channels: [Int]) async throws {
        for channel in channels {
            let port = CarLifeSink.channelPorts[channel - 1]
            let transport = try await fabric.connect(to: TransportEndpoint("phone:\(port)"))
            lock.withLock { links[channel] = transport }
            Task {
                var buffer = Data()
                for await chunk in transport.incoming {
                    buffer.append(chunk)
                    while let message = try? CarLifeFraming.take(from: &buffer, channel: channel) {
                        self.lock.withLock {
                            self.received[channel, default: []].append(
                                Received(id: message.id, payload: message.payload))
                        }
                    }
                }
                self.lock.withLock { _ = self.ended.insert(channel) }
            }
        }
    }

    func send(_ channel: Int, _ id: Int, _ payload: Data = Data()) async throws {
        let link = try XCTUnwrap(lock.withLock { links[channel] }, "通道 \(channel) 没连")
        try await link.send(
            try CarLifeFraming.encode(CarLifeMessage(channel: channel, id: id, payload: payload)))
        lock.withLock { sendCount += 1 }
    }

    func close(_ channel: Int) async {
        await lock.withLock { links[channel] }?.close()
    }

    func messages(on channel: Int) -> [Received] { lock.withLock { received[channel] ?? [] } }
    func ids(on channel: Int) -> [Int] { messages(on: channel).map(\.id) }
    func count(_ id: Int, on channel: Int) -> Int { ids(on: channel).filter { $0 == id }.count }
    /// 视频通道上收到的画面帧（131073）的载荷，按到达顺序。
    var videoPayloads: [Data] { messages(on: 2).filter { $0.id == 131_073 }.map(\.payload) }
    /// 手机那头把这条通道关了（车机这边读到了结束）。
    func sawEnd(of channel: Int) -> Bool { lock.withLock { ended.contains(channel) } }

    func shutdown() async {
        let (listener, open) = lock.withLock { (self.listener, Array(links.values)) }
        await listener?.close()
        for link in open { await link.close() }
    }

    // MARK: 握手脚本

    /// 等手机在这条通道上回了这条消息。两条通道之间没有先后保证，换通道发下一步之前要先等到上一步的回包。
    func waitFor(_ id: Int, on channel: Int) async throws {
        try await waitUntil("车机等手机在通道 \(channel) 上回 \(id)") { self.ids(on: channel).contains(id) }
    }

    /// 3.x 车机：不认证，版本协商之后直接谈视频（`videoChannel` 上）。
    func negotiateLegacy(videoChannel: Int = 2, fps: Int64 = 30) async throws {
        try await send(1, 98_305, CarLifeProtoWriter().number(1, 1).data)
        try await waitFor(65_538, on: 1)
        try await send(
            videoChannel, 98_311, CarLifeProtoWriter().number(1, 800).number(2, 480).number(3, fps).data)
    }

    /// 4.x 车机：版本、设备、认证（不核对手机的应答）、完成，再谈视频。
    func negotiateCurrent() async throws {
        try await send(1, 98_305, CarLifeProtoWriter().number(1, 4).data)
        try await send(1, 98_307)
        try await send(1, 98_376, CarLifeProtoWriter().text(1, "2.0;mini-car").data)
        try await send(1, 98_378, CarLifeProtoWriter().number(1, 1).data)
        try await send(1, 98_380)
        try await waitFor(65_617, on: 1)
        try await send(2, 98_311, CarLifeProtoWriter().number(1, 800).number(2, 480).number(3, 30).data)
    }
}

/// 传输网络的替身：某一个端点的监听器在被关掉的那一刻才交出一条连接——模拟「车机的连接和手机的收尾
/// 撞在一起」。其余端点照常走底下的网络。
private final class LateConnectionFabric: TransportFabric, @unchecked Sendable {
    private let base: any TransportFabric
    private let lateEndpoint: TransportEndpoint
    private let phoneEnd: InMemoryTransport
    /// 那条迟到的连接在车机这一头。
    let carEnd: InMemoryTransport

    init(base: any TransportFabric, lateEndpoint: TransportEndpoint) {
        self.base = base
        self.lateEndpoint = lateEndpoint
        (phoneEnd, carEnd) = InMemoryTransport.pair()
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await base.connect(to: endpoint)
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        guard endpoint == lateEndpoint else { return try base.listen(on: endpoint) }
        return LateListener(transport: phoneEnd)
    }

    private final class LateListener: TransportListener, @unchecked Sendable {
        let connections: AsyncStream<any Transport>
        let port: UInt16 = 0
        private let continuation: AsyncStream<any Transport>.Continuation
        private let transport: any Transport

        init(transport: any Transport) {
            self.transport = transport
            (connections, continuation) = AsyncStream<any Transport>.makeStream()
        }

        func close() async {
            continuation.yield(transport)
            continuation.finish()
        }
    }
}

/// 输入流里到目前为止有几次「要关键帧」。
private func keyframeRequests(in log: StreamLog<InputEvent>) -> Int {
    log.elements.filter { $0 == .keyframeRequest }.count
}

/// CarLife 接收端在协议状态机之外的行为：握手期间出事当场失败、任何一条通道断了会话就断、心跳、定期刷新、
/// 参数集、只收 H.264、视频通道积压时跳帧。时间一律走虚拟时钟：不拨钟，就没有任何定时的事发生。
final class CarLifeSinkBehaviorTests: XCTestCase {
    private static let startCode = Data([0, 0, 0, 1])
    private static let sps = Data([0x67, 0x42, 0x00, 0x1F])
    private static let pps = Data([0x68, 0xCE, 0x3C])

    private struct World {
        let clock = VirtualClock()
        let wire = InMemoryFabric()
        let faults: FaultInjectingFabric
        let car: MiniCar
        let peer = DiscoveredPeer(id: "carlife-car:7999", name: "车机", sinkID: SinkID("carlife"))

        init() {
            faults = FaultInjectingFabric(wire, clock: clock)
            car = MiniCar(fabric: wire)
        }

        var env: RuntimeEnv { RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: faults) }

        func sink(
            timeout: TimeSpan = .seconds(15), refresh: TimeSpan? = .milliseconds(1_500)
        ) -> CarLifeSink {
            CarLifeSink(
                handshakeTimeoutNanos: UInt64(timeout.nanos), random: { Data(repeating: 7, count: $0) },
                keyframeRefreshInterval: refresh)
        }

        /// 手机开始连，车机被敲门后反连 `channels`。返回还在等协商的那个 `connect`。
        func beginConnect(
            channels: [Int] = [1, 2, 6], timeout: TimeSpan = .seconds(15),
            refresh: TimeSpan? = .milliseconds(1_500)
        ) async throws -> Task<any SinkSession, any Error> {
            try car.listen()
            let (phone, target, environment) = (sink(timeout: timeout, refresh: refresh), peer, env)
            let connecting = Task { try await phone.connect(to: target, env: environment) }
            try await waitUntil("车机被敲门") { car.pokes == 1 }
            try await car.connect(channels)
            return connecting
        }

        /// 连上一台 3.x 车机（不认证）。`streaming` 为真时车机随即开始投屏。
        func connectLegacy(
            streaming: Bool = true, refresh: TimeSpan? = .milliseconds(1_500)
        ) async throws -> CarLifeSinkSession {
            let connecting = try await beginConnect(refresh: refresh)
            try await car.negotiateLegacy()
            let connected = try await connecting.value
            let session = try XCTUnwrap(connected as? CarLifeSinkSession)
            // connect 一拿到协商结果就返回，那时视频协商的回包可能还没交给发送器。等手机把车机发的都处理完
            // 再往下走，之后用例拨钟时「最近一次发送」的时刻才是确定的。
            try await settle(session)
            if streaming { try await startStreaming(session) }
            return session
        }

        /// 连上一台 4.x 车机并开始投屏。
        func connectCurrent() async throws -> CarLifeSinkSession {
            let connecting = try await beginConnect()
            try await car.negotiateCurrent()
            let connected = try await connecting.value
            let session = try XCTUnwrap(connected as? CarLifeSinkSession)
            try await settle(session)
            try await startStreaming(session)
            return session
        }

        /// 等手机把车机到目前为止发的每一条消息都处理完：该回的包交给了发送器，该报的事件报了出去，
        /// 定时器也按新的到期时刻排好了。
        func settle(_ session: CarLifeSinkSession) async throws {
            try await waitUntil("手机处理完车机发的消息") { session.stats.messagesHandled == car.sentCount }
        }

        /// 车机发「开始投屏」，等手机这头处理完。
        func startStreaming(_ session: CarLifeSinkSession) async throws {
            try await car.send(1, 98_313)
            try await settle(session)
        }

        /// 会话收掉之后：七个通道端口都能重新监听，时间源上没有留下定时器。
        func assertReleased(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            for port in CarLifeSink.channelPorts {
                let listener = try wire.listen(on: TransportEndpoint("phone:\(port)"))
                await listener.close()
            }
            XCTAssertEqual(clock.pendingCount, 0, "\(what)：时间源上还挂着定时器", file: file, line: line)
            await car.shutdown()
        }

        /// 拨钟，并等这一拨触发的那次定时检查跑完（跑完时下一次已经排好）。
        func advanceThroughTick(_ session: CarLifeSinkSession, by span: TimeSpan) async throws {
            let before = session.stats.keepAliveTicks
            clock.advance(by: span)
            try await waitUntil("定时检查跑完") { session.stats.keepAliveTicks == before + 1 }
        }
    }

    private static func frame(_ units: [Data], keyframe: Bool, codec: VideoCodec = .h264) -> MediaFrame {
        .video(
            VideoFrame(
                codec: codec, annexB: units.reduce(Data()) { $0 + startCode + $1 }, ptsNanos: 0,
                keyframe: keyframe))
    }

    private static func idr(_ tag: UInt8 = 1) -> Data { Data([0x65, 0x88, tag]) }
    private static func delta(_ tag: UInt8 = 1) -> Data { Data([0x41, 0x9A, tag]) }
    private static func annexB(_ units: [Data]) -> Data { units.reduce(Data()) { $0 + startCode + $1 } }
    /// 一个 300 KiB 的增量帧 NAL，最后一个字节是帧的标号。
    private static func big(_ tag: UInt8) -> Data {
        Data([0x41, tag]) + Data(repeating: tag, count: 300 * 1024)
    }

    private func assertThrows<E: Error & Equatable>(
        _ expected: E, _ what: String, file: StaticString = #filePath, line: UInt = #line,
        _ work: () async throws -> Void
    ) async {
        do {
            try await work()
            XCTFail("\(what)：应当抛错", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? E, expected, "\(what)：实际 \(error)", file: file, line: line)
        }
    }

    // MARK: 握手期间出事：当场失败，不等握手时限

    func testChannelClosingDuringNegotiationFailsConnectRightAway() async throws {
        for channel in [1, 2, 6] {
            let world = World()
            let connecting = try await world.beginConnect()
            try await world.car.send(1, 98_305, CarLifeProtoWriter().number(1, 4).data)
            try await waitUntil("手机回了版本") { world.car.ids(on: 1) == [65_538] }
            await world.car.close(channel)
            // 钟一下都没拨：15 秒的握手时限不可能到。connect 仍然返回，说明它是被「通道断了」叫醒的。
            await assertThrows(TransportError.closed, "通道 \(channel) 在握手期间断开") {
                _ = try await withTimeout("connect 返回", seconds: 10) { try await connecting.value }
            }
            XCTAssertEqual(world.clock.now().nanos, 0)
            try await world.assertReleased("通道 \(channel) 在握手期间断开")
        }
    }

    func testProtocolErrorsDuringNegotiationAreReportedWithTheirReason() async throws {
        typealias Script = @Sendable (MiniCar) async throws -> Void
        let cases: [(String, ProtocolError, Script)] = [
            (
                "版本不支持", .negotiationFailed("CarLife 协议版本不支持"),
                { try await $0.send(1, 98_305, CarLifeProtoWriter().number(1, 9).data) }
            ),
            (
                "认证被拒", .authenticationFailed("CarLife 认证被拒"),
                { car in
                    try await car.send(1, 98_305, CarLifeProtoWriter().number(1, 4).data)
                    try await car.send(1, 98_307)
                    try await car.send(1, 98_376, CarLifeProtoWriter().text(1, "2.0;mini-car").data)
                    try await car.send(1, 98_378, CarLifeProtoWriter().number(1, 0).data)
                }
            ),
            (
                "屏幕参数非法", .malformed("车机屏幕参数非法"),
                { car in
                    try await car.send(1, 98_305, CarLifeProtoWriter().number(1, 1).data)
                    try await car.waitFor(65_538, on: 1)
                    try await car.send(2, 98_311, CarLifeProtoWriter().number(1, 4).number(2, 480).data)
                }
            ),
            (
                "报文解不出来", .malformed("protobuf 截断"),
                { try await $0.send(1, 98_305, Data([0x08, 0x80])) }
            ),
        ]
        for (what, expected, script) in cases {
            let world = World()
            let connecting = try await world.beginConnect()
            try await script(world.car)
            await assertThrows(expected, what) {
                _ = try await withTimeout("connect 返回", seconds: 10) { try await connecting.value }
            }
            XCTAssertEqual(world.clock.now().nanos, 0, "\(what)：没有等握手时限")
            try await waitUntil("\(what)：手机把通道都关了") { [1, 2, 6].allSatisfy(world.car.sawEnd) }
            try await world.assertReleased(what)
        }
    }

    /// 车机连上了却一直不谈视频：等满握手时限才放弃。时限走的是注入的时间源。
    func testNegotiationTimeoutFollowsTheInjectedClock() async throws {
        let world = World()
        let connecting = try await world.beginConnect(timeout: .seconds(15))
        try await world.car.send(1, 98_305, CarLifeProtoWriter().number(1, 1).data)
        try await waitUntil("手机回了版本") { world.car.ids(on: 1) == [65_538] }

        let outcome = StreamLog(
            AsyncStream<String> { continuation in
                Task {
                    do {
                        _ = try await connecting.value
                        continuation.yield("connected")
                    } catch {
                        continuation.yield("\(error)")
                    }
                    continuation.finish()
                }
            })
        world.clock.advance(by: TimeSpan(nanos: 15_000_000_000 - 1))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(outcome.elements, [], "差 1 纳秒到时限：还在等")
        world.clock.advance(by: TimeSpan(nanos: 1))
        let result = try await outcome.wait(count: 1, "connect 返回")
        XCTAssertEqual(result, ["\(ProtocolError.timedOut("等待 CarLife 视频协商"))"])
        try await world.assertReleased("握手超时")
    }

    /// 连接中途喊停（所在任务被取消）：connect 当场返回，不等握手时限；占的东西全部放掉。
    func testCancellingConnectReturnsRightAwayAndReleasesEverything() async throws {
        let world = World()
        let connecting = try await world.beginConnect()
        try await world.car.send(1, 98_305, CarLifeProtoWriter().number(1, 1).data)
        try await waitUntil("手机回了版本") { world.car.ids(on: 1) == [65_538] }

        connecting.cancel()
        do {
            _ = try await withTimeout("取消后 connect 返回", seconds: 10) { try await connecting.value }
            XCTFail("应当以取消结束")
        } catch {
            XCTAssertTrue(error is CancellationError, "实际 \(error)")
        }
        XCTAssertEqual(world.clock.now().nanos, 0)
        try await waitUntil("手机把通道都关了") { [1, 2, 6].allSatisfy(world.car.sawEnd) }
        try await world.assertReleased("连接中途取消")
    }

    // MARK: 会话中：任何一条通道断了，整条会话就算断了

    func testAnyChannelEndingMidSessionEndsTheSession() async throws {
        for channel in [1, 2, 6] {
            let world = World()
            let session = try await world.connectLegacy()
            let events = StreamLog(session.inputEvents)
            XCTAssertEqual(world.clock.pendingCount, 1, "会话中只挂着一个定时器（心跳与定期刷新合用）")

            await world.car.close(channel)
            try await waitUntil("通道 \(channel) 断开后输入流结束") { events.isFinished }
            await assertThrows(TransportError.closed, "通道 \(channel) 断开后再发帧") {
                try await session.send(Self.frame([Self.sps, Self.pps, Self.idr()], keyframe: true))
            }
            XCTAssertEqual(world.clock.pendingCount, 0, "会话一断定时器就撤了，不等 teardown")
            await session.teardown()
            try await world.assertReleased("通道 \(channel) 断开")
        }
    }

    func testProtocolErrorMidSessionEndsTheSessionWithTheReason() async throws {
        let world = World()
        let session = try await world.connectLegacy()
        let events = StreamLog(session.inputEvents)
        // 会话中途又来一次版本协商：不合时序。
        try await world.car.send(1, 98_305, CarLifeProtoWriter().number(1, 1).data)
        try await waitUntil("输入流结束") { events.isFinished }
        await assertThrows(ProtocolError.malformed("重复版本协商"), "协议错误之后再发帧") {
            try await session.send(Self.frame([Self.sps, Self.pps, Self.idr()], keyframe: true))
        }
        await session.teardown()
        try await world.assertReleased("会话中途的协议错误")
    }

    /// 收尾的那一刻正好接进来一条连接：会话把它关掉，不留在半路。
    func testConnectionArrivingDuringTeardownIsClosed() async throws {
        let world = World()
        let late = LateConnectionFabric(base: world.wire, lateEndpoint: TransportEndpoint("phone:9340"))
        let env = RuntimeEnv(clock: world.clock, random: DeterministicRandom(), fabric: late)
        try world.car.listen()
        let (phone, target) = (world.sink(), world.peer)
        let connecting = Task { try await phone.connect(to: target, env: env) }
        try await waitUntil("车机被敲门") { world.car.pokes == 1 }
        try await world.car.connect([1, 2])
        try await world.car.negotiateLegacy()
        let session = try await connecting.value

        let carSide = StreamLog(late.carEnd.incoming)
        await session.teardown()
        try await waitUntil("收尾时才接进来的那条连接被手机关掉") { carSide.isFinished }
        try await world.assertReleased("收尾时又接进来一条连接")
    }

    /// 「处理完的消息数」要等该回的包写出去之后才加。用例拿它当同步点：数到了，回包就一定已经交出去。
    func testHandledCountWaitsForTheReplyToBeWritten() async throws {
        let world = World()
        let session = try await world.connectLegacy(streaming: false)
        let command = try XCTUnwrap(world.faults.links().first { $0.id.endpoint == "phone:7240" })
        let before = session.stats.messagesHandled

        // 命令通道写不动的时候车机来要设备信息：回包卡在写上，这条消息还不算处理完。
        command.stallSends()
        try await world.car.send(1, 98_307)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(session.stats.messagesHandled, before, "回包还没写出去")
        XCTAssertEqual(world.car.count(65_540, on: 1), 0)

        command.resumeSends()
        try await world.settle(session)
        XCTAssertEqual(session.stats.messagesHandled, before + 1)
        try await waitUntil("车机收到设备信息") { world.car.count(65_540, on: 1) == 1 }
        await session.teardown()
        try await world.assertReleased("回包卡过的会话")
    }

    // MARK: 心跳

    func testHeartbeatGoesOutAfterMoreThanASecondOfSilence() async throws {
        let world = World()
        let session = try await world.connectLegacy(streaming: false)
        XCTAssertEqual(session.stats.lastInboundNanos, 0)

        world.clock.advance(by: .seconds(1))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(session.stats.keepAliveTicks, 0, "正好 1 秒：还不到")
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 1))
        try await waitUntil("车机在视频通道上收到心跳") { world.car.count(131_074, on: 2) == 1 }
        XCTAssertEqual(world.car.messages(on: 2).last?.payload, Data(), "心跳没有载荷")
        XCTAssertEqual(world.car.count(131_074, on: 1), 0, "有视频通道时不走命令通道")

        // 之后每隔「1 秒多 1 纳秒」一条。
        for expected in 2...4 {
            world.clock.advance(by: .seconds(1))
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(session.stats.heartbeatsSent, expected - 1)
            try await world.advanceThroughTick(session, by: TimeSpan(nanos: 1))
            try await waitUntil("第 \(expected) 条心跳") { world.car.count(131_074, on: 2) == expected }
        }
        XCTAssertEqual(session.stats.heartbeatsSent, 4)
        XCTAssertEqual(session.stats.keyframeRefreshes, 0, "车机没开始投屏：不做定期刷新")

        await session.teardown()
        try await world.assertReleased("发过心跳的会话")
    }

    /// 车机没连视频通道（视频协商走在命令通道上）：心跳走命令通道。
    func testHeartbeatUsesTheCommandChannelWhenThereIsNoVideoChannel() async throws {
        let world = World()
        let connecting = try await world.beginConnect(channels: [1, 6])
        try await world.car.negotiateLegacy(videoChannel: 1)
        let connected = try await connecting.value
        let session = try XCTUnwrap(connected as? CarLifeSinkSession)
        try await waitUntil("视频协商的回包走的是命令通道") { world.car.ids(on: 1) == [65_538, 65_544] }

        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 1_000_000_001))
        try await waitUntil("车机在命令通道上收到心跳") { world.car.count(131_074, on: 1) == 1 }
        await session.teardown()
        try await world.assertReleased("只有命令通道的会话")
    }

    func testAnythingSentPostponesTheHeartbeat() async throws {
        let world = World()
        let session = try await world.connectLegacy()
        world.clock.advance(by: .milliseconds(900))
        try await session.send(Self.frame([Self.sps, Self.pps, Self.idr()], keyframe: true))
        try await waitUntil("车机收到画面") { world.car.count(131_073, on: 2) == 1 }

        // 1 秒零 1 纳秒处的那次检查：0.1 秒前刚发过一帧，不发心跳。
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 100_000_001))
        XCTAssertEqual(session.stats.heartbeatsSent, 0)
        // 1.5 秒处是定期刷新（车机开始投屏时要过一次关键帧，从那时算起）。
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 499_999_999))
        XCTAssertEqual(session.stats.keyframeRefreshes, 1)
        XCTAssertEqual(session.stats.heartbeatsSent, 0)
        // 那一帧之后满 1 秒零 1 纳秒（1.9 秒零 1 纳秒处）：心跳。
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 400_000_001))
        try await waitUntil("车机收到心跳") { world.car.count(131_074, on: 2) == 1 }
        XCTAssertEqual(session.stats.heartbeatsSent, 1)

        await session.teardown()
        try await world.assertReleased("发过帧的会话")
    }

    // MARK: 定期刷新

    func testKeyframeIsRequestedEveryOneAndAHalfSecondsWhileStreaming() async throws {
        let world = World()
        let session = try await world.connectLegacy(streaming: false)
        let events = StreamLog(session.inputEvents)

        // 会话建好 1 秒多之后车机才开始投屏：刷新的 1.5 秒从开始投屏那一刻（1.000000001 秒）算起。
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 1_000_000_001))
        XCTAssertEqual(session.stats.heartbeatsSent, 1)
        try await world.startStreaming(session)
        try await waitUntil("车机开始投屏时要的那个关键帧") { keyframeRequests(in: events) == 1 }

        // 2.000000002 秒：心跳。2.500000001 秒：刷新。
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 1_000_000_001))
        XCTAssertEqual(session.stats.heartbeatsSent, 2)
        XCTAssertEqual(session.stats.keyframeRefreshes, 0)
        world.clock.advance(by: TimeSpan(nanos: 499_999_998))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(session.stats.keepAliveTicks, 2, "差 1 纳秒到 1.5 秒：还没到")
        XCTAssertEqual(session.stats.keyframeRefreshes, 0)
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 1))
        XCTAssertEqual(session.stats.keyframeRefreshes, 1)
        try await waitUntil("向内容源要了关键帧") { keyframeRequests(in: events) == 2 }

        // 3.000000003 秒：心跳。这时车机自己又要了一次画面：刷新从这一刻重新计时，
        // 下一次在 4.500000003 秒，不在原先的 4.000000001 秒。
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 500_000_002))
        XCTAssertEqual(session.stats.heartbeatsSent, 3)
        try await world.startStreaming(session)
        try await waitUntil("车机又要了一次关键帧") { keyframeRequests(in: events) == 3 }
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 1_000_000_001))
        XCTAssertEqual(session.stats.heartbeatsSent, 4, "4.000000004 秒：只有心跳")
        XCTAssertEqual(session.stats.keyframeRefreshes, 1, "刚要过关键帧，刷新往后推了")
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 499_999_999))
        XCTAssertEqual(session.stats.keyframeRefreshes, 2, "4.500000003 秒")
        try await waitUntil("向内容源要了关键帧") { keyframeRequests(in: events) == 4 }

        // 车机暂停投屏之后不再刷新；心跳照旧（5.000000005、6.000000006、7.000000007 秒）。
        try await world.car.send(1, 98_314)
        try await world.settle(session)
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 500_000_002))
        for _ in 0..<2 { try await world.advanceThroughTick(session, by: TimeSpan(nanos: 1_000_000_001)) }
        XCTAssertEqual(session.stats.keyframeRefreshes, 2, "暂停期间不刷新")
        XCTAssertEqual(session.stats.heartbeatsSent, 7)
        XCTAssertEqual(keyframeRequests(in: events), 4)

        await session.teardown()
        try await world.assertReleased("投过屏的会话")
    }

    /// 刷新间隔可配。间隔比心跳的 1 秒还短时，开始投屏的那一刻要把已经排好的定时器换成更早的。
    func testRefreshIntervalIsConfigurable() async throws {
        let world = World()
        let session = try await world.connectLegacy(refresh: .milliseconds(400))
        XCTAssertEqual(world.clock.pendingCount, 1, "重排之后仍然只有一个定时器")
        try await world.advanceThroughTick(session, by: .milliseconds(400))
        XCTAssertEqual(session.stats.keyframeRefreshes, 1)
        try await world.advanceThroughTick(session, by: .milliseconds(400))
        XCTAssertEqual(session.stats.keyframeRefreshes, 2)
        XCTAssertEqual(session.stats.heartbeatsSent, 0)
        try await world.advanceThroughTick(session, by: TimeSpan(nanos: 200_000_001))
        XCTAssertEqual(session.stats.heartbeatsSent, 1, "1 秒零 1 纳秒处的心跳不受影响")
        XCTAssertEqual(session.stats.keyframeRefreshes, 2)
        XCTAssertEqual(world.clock.pendingCount, 1)
        await session.teardown()
        try await world.assertReleased("刷新间隔 0.4 秒的会话")
    }

    /// 刷新可以关掉：投屏再久也只有车机开始投屏时要的那一个关键帧。
    func testRefreshCanBeTurnedOff() async throws {
        let world = World()
        let session = try await world.connectLegacy(refresh: nil)
        let events = StreamLog(session.inputEvents)
        for _ in 0..<5 { try await world.advanceThroughTick(session, by: TimeSpan(nanos: 1_000_000_001)) }
        XCTAssertEqual(session.stats.keyframeRefreshes, 0)
        XCTAssertEqual(session.stats.heartbeatsSent, 5)
        await session.teardown()
        // 记事件的那一位是在另一个任务里读流的：等流到头了再数，数到的才是这条会话从头到尾的全部。原来不等、
        // 当场读——机器忙的时候它一个都还没读到，读出来是空的（快等、八路挤着跑整包时撞到过）。
        try await waitUntil("收尾之后输入流到头") { events.isFinished }
        XCTAssertEqual(events.elements, [.keyframeRequest], "从头到尾只有车机开始投屏时要的那一个")
        try await world.assertReleased("不做定期刷新的会话")
    }

    // MARK: 参数集、编码、关键帧

    /// 4.x 车机每个关键帧都要带参数集。内容源只在开头给过一次的话，后面的关键帧由接收端补上记下的那一套；
    /// 一套完整的都还没见过时不发画面（发了车机也解不了）。
    func testKeyframesCarryTheRememberedParameterSets() async throws {
        let world = World()
        let session = try await world.connectCurrent()

        try await session.send(Self.frame([Self.idr(1)], keyframe: true))
        try await session.send(Self.frame([Self.sps], keyframe: false))
        try await session.send(Self.frame([Self.idr(2)], keyframe: true))
        XCTAssertEqual(session.stats.droppedAwaitingParameterSets, 2, "只见过 SPS、没见过 PPS：还不完整")
        XCTAssertEqual(session.stats.framesSent, 0)

        // 参数集单独来（不带画面）：只记下，不发。
        try await session.send(Self.frame([Self.pps], keyframe: false))
        XCTAssertEqual(session.stats.framesSent, 0)
        XCTAssertEqual(session.stats.droppedAwaitingParameterSets, 2)

        try await session.send(Self.frame([Self.idr(3)], keyframe: true))
        try await session.send(Self.frame([Self.delta(4)], keyframe: false))
        // 画面已经在走了，中途再来一个只有参数集的帧：同样只记不发。
        try await session.send(Self.frame([Self.sps, Self.pps], keyframe: false))
        XCTAssertEqual(session.stats.framesSent, 2)
        try await session.send(Self.frame([Self.idr(5)], keyframe: true))
        try await waitUntil("车机收到 3 帧") { world.car.videoPayloads.count == 3 }
        XCTAssertEqual(
            world.car.videoPayloads,
            [
                Self.annexB([Self.sps, Self.pps, Self.idr(3)]),
                Self.annexB([Self.delta(4)]),
                Self.annexB([Self.sps, Self.pps, Self.idr(5)]),
            ])

        // 内容源换了一套参数集（比如分辨率变了）：之后的关键帧带新的。
        let newSPS = Data([0x67, 0x64, 0x00, 0x28])
        try await session.send(Self.frame([newSPS, Self.pps, Self.idr(6)], keyframe: true))
        try await session.send(Self.frame([Self.idr(7)], keyframe: true))
        try await waitUntil("车机收到 5 帧") { world.car.videoPayloads.count == 5 }
        XCTAssertEqual(world.car.videoPayloads[3], Self.annexB([newSPS, Self.pps, Self.idr(6)]))
        XCTAssertEqual(world.car.videoPayloads[4], Self.annexB([newSPS, Self.pps, Self.idr(7)]))

        await session.teardown()
        try await world.assertReleased("4.x 会话")
    }

    /// CarLife 只收 H.264；切不出 NAL 的帧丢掉。两种都不该让会话断掉。
    func testFramesTheCarCannotDecodeAreDroppedWithoutEndingTheSession() async throws {
        let world = World()
        let session = try await world.connectCurrent()
        try await session.send(Self.frame([Self.sps, Self.pps, Self.idr(1)], keyframe: true, codec: .h265))
        try await session.send(
            .video(VideoFrame(codec: .h264, annexB: Data([0x65, 0x88, 0x01]), ptsNanos: 0, keyframe: true)))
        try await session.send(.video(VideoFrame(codec: .h264, annexB: Data(), ptsNanos: 0, keyframe: false)))
        XCTAssertEqual(session.stats.droppedNotH264, 1)
        XCTAssertEqual(session.stats.droppedMalformed, 1, "没有起始码的那一帧")
        XCTAssertEqual(session.stats.framesSent, 0)

        try await session.send(Self.frame([Self.sps, Self.pps, Self.idr(2)], keyframe: true))
        try await waitUntil("之后的画面照常") { world.car.count(131_073, on: 2) == 1 }
        XCTAssertEqual(
            world.car.messages(on: 2).last?.payload, Self.annexB([Self.sps, Self.pps, Self.idr(2)]))
        await session.teardown()
        try await world.assertReleased("丢过帧的会话")
    }

    /// 是不是关键帧看码流里有没有 IDR，不看帧上的标记。
    func testKeyframeIsJudgedByTheBitstreamNotTheFlag() async throws {
        let world = World()
        let session = try await world.connectCurrent()

        // 标成关键帧，里面却没有 IDR：车机在等关键帧，这一帧不能发。
        try await session.send(Self.frame([Self.sps, Self.pps, Self.delta(1)], keyframe: true))
        XCTAssertEqual(session.stats.framesSent, 0)
        // 没标关键帧，里面有 IDR：这就是车机要的。
        try await session.send(Self.frame([Self.idr(2)], keyframe: false))
        try await waitUntil("车机收到画面") { world.car.videoPayloads.count == 1 }
        XCTAssertEqual(world.car.videoPayloads, [Self.annexB([Self.sps, Self.pps, Self.idr(2)])])
        await session.teardown()
        try await world.assertReleased("关键帧判断")
    }

    // MARK: 视频通道积压

    /// 视频通道写不动（车机不读）时，后面的帧在发送器里排队。排到 1 MiB 以上：不再往里塞增量帧，
    /// 跳到下一个关键帧，并向内容源要一个。积压没消下去之前，只有关键帧进得去。
    func testBacklogOnTheVideoChannelSkipsToTheNextKeyframe() async throws {
        let world = World()
        let session = try await world.connectLegacy()
        let events = StreamLog(session.inputEvents)
        try await session.send(Self.frame([Self.sps, Self.pps, Self.idr(0)], keyframe: true))
        try await waitUntil("第一帧到了") { world.car.count(131_073, on: 2) == 1 }

        let video = try XCTUnwrap(world.faults.links().first { $0.id.endpoint == "phone:8240" })
        video.stallSends()
        // 这一帧卡在写上；发它的任务一直挂着，后面的帧只能排在它后面。
        // 帧在任务外面先造好：Swift 6.3 的隔离检查遇到任务闭包里的 `Self` 会报「不认识的写法」而编不过。
        let stuckFrame = Self.frame([Self.delta(1)], keyframe: false)
        let stuck = Task { try await session.send(stuckFrame) }
        try await waitUntil("第一条卡住的帧已交给发送器") { session.stats.framesSent == 2 }

        // 每帧 300 KiB。排进去 4 帧之后积压是 1.2 MiB，第 5 帧开始跳。
        for tag in UInt8(2)...5 {
            try await withTimeout("第 \(tag) 帧入队即返回", seconds: 10) {
                try await session.send(Self.frame([Self.big(tag)], keyframe: false))
            }
        }
        XCTAssertEqual(session.stats.framesSent, 6)
        XCTAssertEqual(session.stats.backlogSkips, 0)

        try await session.send(Self.frame([Self.big(6)], keyframe: false))
        XCTAssertEqual(session.stats.backlogSkips, 1)
        XCTAssertEqual(session.stats.framesSent, 6, "这一帧没有入队")
        try await waitUntil("向内容源要了关键帧") {
            events.elements.filter { $0 == .keyframeRequest }.count == 2
        }
        try await session.send(Self.frame([Self.big(7)], keyframe: false))
        XCTAssertEqual(session.stats.framesSent, 6, "关键帧来之前的增量帧都不发")
        XCTAssertEqual(session.stats.backlogSkips, 1, "已经在等关键帧了，不重复要")

        // 关键帧来了：它是解码的恢复点，不管积压多少都发。
        try await session.send(Self.frame([Self.idr(8)], keyframe: true))
        XCTAssertEqual(session.stats.framesSent, 7)
        // 积压还没消下去：它后面的增量帧照样不发，再跳一次、再要一个关键帧。
        try await session.send(Self.frame([Self.delta(9)], keyframe: false))
        XCTAssertEqual(session.stats.framesSent, 7)
        XCTAssertEqual(session.stats.backlogSkips, 2)
        try await waitUntil("又向内容源要了一个关键帧") {
            events.elements.filter { $0 == .keyframeRequest }.count == 3
        }

        video.resumeSends()
        try await stuck.value
        try await waitUntil("车机收齐排队的帧") { world.car.videoPayloads.count == 7 }
        // 每帧最后一个字节是帧的标号。
        func tags() -> [UInt8] { world.car.videoPayloads.map { $0[$0.endIndex - 1] } }
        XCTAssertEqual(tags(), [0, 1, 2, 3, 4, 5, 8], "6、7、9 被跳过，其余按序")

        // 积压消了之后：等到下一个关键帧，画面接上，之后的增量帧照常。
        try await session.send(Self.frame([Self.delta(10)], keyframe: false))
        try await session.send(Self.frame([Self.idr(11)], keyframe: true))
        try await session.send(Self.frame([Self.delta(12)], keyframe: false))
        try await waitUntil("车机又收到两帧") { world.car.videoPayloads.count == 9 }
        XCTAssertEqual(tags(), [0, 1, 2, 3, 4, 5, 8, 11, 12])
        XCTAssertEqual(session.stats.backlogSkips, 2, "积压消了就不再跳")

        await session.teardown()
        try await world.assertReleased("积压过的会话")
    }
}
