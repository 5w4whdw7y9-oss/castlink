import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 连接阶段的资源审计：`connect()` 成功、超时、被取消，以及持续发现里的探测，各走一遍之后，宿自己开的
/// 监听口和它向外连的连接（邀请口、探测）要全部关掉，一个不留。
///
/// 用一层会数数的网络 `CountingFabric` 把宿这一侧开的监听和连出的连接记在账上（开 +1、关 −1）：车机那一侧
/// 走的是里面那张原始网络，不记账，所以账上只剩「宿该自己收的」那些。收尾之后账应当归零；不归零就是漏了。
final class EasyConnConnectResourceTests: XCTestCase {
    private struct Rig {
        let wire = InMemoryFabric()
        let fabric: CountingFabric
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let addresses = VirtualLocalAddresses()
        let directory = InMemoryServiceDirectory()
        let env: RuntimeEnv
        let peer = DiscoveredPeer(id: "192.168.43.1:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        init() {
            fabric = CountingFabric(wire)
            addresses.set([LocalAddress(interfaceName: "en0", address: "192.168.43.10", prefixLength: 24)])
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, serviceBrowser: directory,
                localAddresses: addresses, notes: notes)
        }

        /// 起一台正常的车机（从它自己的地址连回来）。
        func startCar() -> VirtualEasyConnCar {
            let car = VirtualEasyConnCar(
                inviteEndpoint: TransportEndpoint(peer.id), width: 2016, height: 756, pullCount: 1,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire.host("car")))
            return car
        }

        /// 一台只应答邀请、从不连回来的车机。
        func startCarThatOnlyAnswers() {
            let wire = self.wire
            wire.serve(TransportEndpoint(peer.id)) { invite in
                Task {
                    guard (try? await ChannelReader(invite).nextBusiness()) != nil else { return }
                    try? await invite.send(
                        EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
                }
            }
        }

        func sink(handshakeMillis: UInt64 = 30_000) -> EasyConnReverseSink {
            EasyConnReverseSink(handshakeTimeoutNanos: handshakeMillis * 1_000_000, livenessTimeout: nil)
        }

        /// 账上没有留下任何没关的监听口或连出的连接。
        func assertNothingLeaked(_ what: String, file: StaticString = #filePath, line: UInt = #line) async {
            // 异步关闭可能还在路上：给一点时间让 close 落下。
            try? await waitUntil("\(what)：资源归零", timeoutSeconds: 10) {
                fabric.openListeners == 0 && fabric.openOutbound == 0
            }
            XCTAssertEqual(fabric.openListeners, 0, "\(what)：还留着监听口", file: file, line: line)
            XCTAssertEqual(fabric.openOutbound, 0, "\(what)：还留着连出的连接", file: file, line: line)
        }

        /// 时钟上挂着的定时器各还有多久到点，正好是这些（秒，次序不论）。
        func timers(_ seconds: [Int64], _ what: String) async throws {
            let clock = self.clock
            let expected = seconds.sorted().map { TimeSpan.seconds($0) }
            try await waitUntil(what, timeoutSeconds: 10) { clock.pendingDelays == expected }
        }
    }

    // MARK: - connect() 各路
    /// 车机把四条反连都建起来、把视频配置发出去，走完握手。连接都留在 `held` 里，用例结束前不关。
    fileprivate static func bringUpCar(_ wire: InMemoryFabric, config: Data, held: HeldConnections) async
        -> Bool
    {
        let car = wire.host("car")
        guard let c2p = try? await car.connect(to: TransportEndpoint("phone:10922")) else { return false }
        held.add(c2p)
        let c2pReader = ChannelReader(c2p)
        try? await c2p.send(EasyConnFraming.business(0x10000))
        _ = try? await c2pReader.nextBusiness()
        try? await c2p.send(EasyConnFraming.business(0x10010, Data("{}".utf8)))
        _ = try? await c2pReader.nextBusiness()
        guard let p2c = try? await car.connect(to: TransportEndpoint("phone:10922")) else { return false }
        held.add(p2c)
        try? await p2c.send(EasyConnFraming.business(0x20000))
        _ = try? await ChannelReader(p2c).nextBusiness()
        guard let ctrl = try? await car.connect(to: TransportEndpoint("phone:10711")),
            let media = try? await car.connect(to: TransportEndpoint("phone:10710"))
        else { return false }
        held.add(ctrl)
        held.add(media)
        try? await ctrl.send(EasyConnFraming.control(0x10, config))
        _ = try? await ChannelReader(ctrl).nextControl()
        return true
    }

    /// 连上了、会话收尾：三个监听口和那条邀请连接全部关掉。
    func testASuccessfulConnectThenTeardownLeavesNothingOpen() async throws {
        let rig = Rig()
        _ = rig.startCar()
        let session = try await withTimeout("连上", seconds: 10) {
            try await rig.sink().connect(to: rig.peer, env: rig.env)
        }
        // 会话还在：三个监听口里业务口已经关了，控制口、视频口会话留着；邀请连接已经关了。
        XCTAssertEqual(rig.fabric.openOutbound, 0, "邀请连接连上之后就关了")
        await session.teardown()
        await rig.assertNothingLeaked("连上后收尾")
    }

    /// 邀请被应答、车机一条都不连回来，到握手时限放弃：监听口和邀请连接都关掉。
    func testAHandshakeTimeoutLeavesNothingOpen() async throws {
        let rig = Rig()
        rig.startCarThatOnlyAnswers()
        let sink = rig.sink(handshakeMillis: 400)
        let (peer, env) = (rig.peer, rig.env)
        let connecting = Task { try await sink.connect(to: peer, env: env) }
        let clock = rig.clock
        // 等的是「邀请被应答了、宿在等车机反连」：这时钟上正好是握手时限（400 毫秒）和下一次重发邀请
        // （500 毫秒）两个定时器。只看「有一个 400 毫秒的」不够——等邀请应答的那一步时限也是 400 毫秒，
        // 在那一步上就拨钟的话，握手时限要从应答之后才开始走，拨过去的 400 毫秒不算数，connect 一直不返回。
        try await waitUntil("邀请被应答了，宿在等反连", timeoutSeconds: 10) {
            clock.pendingDelays == [.milliseconds(400), .milliseconds(500)]
        }
        rig.clock.advance(by: .milliseconds(400))
        // 等它返回要有时限：返回不了的话是一条失败（带着虚拟时钟上还挂着什么），不是整个测试进程停住。
        _ = try await withTimeout("握手到了时限，connect 返回", seconds: 10) { await connecting.result }
        await rig.assertNothingLeaked("握手到时限放弃之后")
    }

    /// 车机连回来了一部分（业务两条），之后被用户喊停：监听口、邀请连接、已接的反连全部收掉。
    func testCancellingMidHandshakeLeavesNothingOpen() async throws {
        let rig = Rig()
        let held = HeldConnections()
        let wire = rig.wire
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        wire.serve(TransportEndpoint(rig.peer.id)) { invite in
            Task {
                _ = held
                _ = try? await ChannelReader(invite).nextBusiness()
                try? await invite.send(EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
                await invite.close()
                guard let c2p = try? await wire.host("car").connect(to: TransportEndpoint("phone:10922"))
                else { return }
                held.add(c2p)
                let c2pReader = ChannelReader(c2p)
                try? await c2p.send(EasyConnFraming.business(0x10000))
                _ = try? await c2pReader.nextBusiness()
                try? await c2p.send(EasyConnFraming.business(0x10010, Data("{}".utf8)))
                _ = try? await c2pReader.nextBusiness()
                guard let p2c = try? await wire.host("car").connect(to: TransportEndpoint("phone:10922"))
                else { return }
                held.add(p2c)
                try? await p2c.send(EasyConnFraming.business(0x20000))
                _ = try? await ChannelReader(p2c).nextBusiness()
                _ = config  // 到这里就停下，不连控制口
            }
        }
        let sink = rig.sink(handshakeMillis: 30_000)
        let (peer, env) = (rig.peer, rig.env)
        let connecting = Task { try await sink.connect(to: peer, env: env) }
        try await waitUntil("业务两条都连上了", timeoutSeconds: 10) { await held.count == 2 }
        connecting.cancel()
        _ = try await withTimeout("取消后结束", seconds: 10) { await connecting.result }
        await rig.assertNothingLeaked("握手中途喊停之后")
    }

    /// 重发邀请的任务正开着一条连接等应答时，握手走完了：这个任务被撤，它那条连接也要关掉，不能漏。
    /// （重发邀请和握手是并行的；握手一成，`connect` 返回前会撤掉重发任务。）
    func testAReinviteInFlightIsClosedWhenTheHandshakeCompletes() async throws {
        let rig = Rig()
        let held = HeldConnections()
        let wire = rig.wire
        let reinviteArrived = OneShotSignal()
        let carMayConnectBack = OneShotSignal()
        let invites = InviteCount()
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        wire.serve(TransportEndpoint(rig.peer.id)) { invite in
            Task {
                _ = (held, config)
                guard (try? await ChannelReader(invite).nextBusiness()) != nil else { return }
                let which = invites.next()
                if which == 1 {
                    // 头一个邀请：应答，然后等放行信号再反连，好让重发邀请先发出去。
                    try? await invite.send(
                        EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
                    await invite.close()
                    _ = await carMayConnectBack.wait()
                    guard await Self.bringUpCar(wire, config: config, held: held) else { return }
                } else {
                    // 重发的邀请：收下、不应答，一直挂着（它那条连接因此留在手机这边等应答）。
                    reinviteArrived.fire()
                    held.add(invite)
                }
            }
        }
        // 重发间隔短，握手时限大。
        let sink = EasyConnReverseSink(
            handshakeTimeoutNanos: 30_000 * 1_000_000, livenessTimeout: nil,
            inviteRetryInterval: .milliseconds(200))
        let (peer, env, clock) = (rig.peer, rig.env, rig.clock)
        // 等的是这次连接新挂上的闹钟：发起之前记下挂过几只，涨了才算（不只看有没有这个时长的）。
        let timers = clock.scheduledCount
        let connecting = Task { try await sink.connect(to: peer, env: env) }
        // 让重发邀请到点、发出去、挂在等应答上。
        try await waitUntil("头一个邀请发出、重发在排队", timeoutSeconds: 10) {
            clock.scheduledCount > timers && clock.pendingDelays.contains(.milliseconds(200))
        }
        clock.advance(by: .milliseconds(200))
        _ = try await withTimeout("重发的邀请发到了车机", seconds: 10) { await reinviteArrived.wait() }
        XCTAssertEqual(rig.fabric.openOutbound, 1, "重发的那条连接正开着等应答")
        // 现在放车机反连、走完握手。
        carMayConnectBack.fire()
        let session = try await withTimeout("连上", seconds: 10) { try await connecting.value }
        await session.teardown()
        await rig.assertNothingLeaked("握手走完、重发被撤之后")
    }

    // MARK: - 探测

    /// 用户点「扫描整个网段」找了一遍，连上了一台车机、报了出来，然后订阅停了：探测连接早就关了，没有留下连出的
    /// 连接，探测不开监听口。
    func testProbingLeavesNoConnectionOpen() async throws {
        let rig = Rig()
        let car = try BareListener(on: rig.wire, at: rig.peer.id)
        let sink = rig.sink()
        let watch = Watch(sink.peerEvents(env: rig.env))
        let outcome = try await withTimeout("找完一遍", seconds: 10) { await sink.scanForReceivers() }
        XCTAssertEqual(outcome.found, 1)
        try await watch.expect(1, "探测到车机")
        try await rig.timers([], "找完了：时钟上不留定时器")
        // 探测只建连接、不开监听口；连上的那一条当场关了。
        XCTAssertEqual(rig.fabric.openListeners, 0, "探测不开监听口")
        XCTAssertEqual(rig.fabric.openOutbound, 0, "探测的连接连上就关")
        watch.stop()
        await car.close()
        await rig.assertNothingLeaked("探测订阅停了之后")
    }

    /// 探测的一轮正卡在连接上（既不成功也不失败）时订阅停了：卡着的那次连接被取消，不留下连出的连接。
    func testAStalledProbeIsCleanedUpWhenProbingStops() async throws {
        let rig = Rig()
        rig.fabric.stall("192.168.43.1:10930")
        let clock = rig.clock
        let timers = clock.scheduledCount
        let sink = rig.sink()
        let watch = Watch(sink.peerEvents(env: rig.env))
        let asking = Task { await sink.scanForReceivers() }
        try await waitUntil("探测发起了卡着的连接", timeoutSeconds: 10) {
            clock.scheduledCount > timers && clock.pendingDelays.contains(.seconds(1))
        }
        XCTAssertEqual(rig.fabric.openOutbound, 0, "卡着的连接还没连上，账上没有它")
        watch.stop()
        let outcome = try await withTimeout("那一遍答了", seconds: 10) { await asking.value }
        XCTAssertEqual(outcome, ReceiverScanOutcome(notScanned: .cancelled))
        // 订阅停了会把这一轮探测取消，卡着的连接随之被取消返回（异步传开，等它落下）。
        let fabric = rig.fabric
        try await waitUntil("卡着的那次连接被取消", timeoutSeconds: 10) { fabric.stalledNow == 0 }
        await rig.assertNothingLeaked("卡着时订阅停了之后")
    }

    // MARK: - 门禁本身

    /// 套了门的监听口关掉时，把里面那个监听口也关掉（门不另留一份）。
    func testClosingAGatedListenerClosesTheBase() async throws {
        let rig = Rig()
        let base = try rig.fabric.listen(on: TransportEndpoint("phone:10922"))
        XCTAssertEqual(rig.fabric.openListeners, 1)
        let gate = CallbackGate(invited: "car:10930", admission: { _, _ in true }, note: { _, _ in })
        let gated = GatedListener(base, port: 10922, gate: gate)
        await gated.close()
        XCTAssertEqual(rig.fabric.openListeners, 0, "关门把里面的监听口也关了")
    }
}

// MARK: - 会数数的网络

/// 包在内存网络外面：记下宿这一侧开了几个监听口、连出几条连接（开 +1、关 −1）。可以让某个端点上的连接
/// 卡住（既不成功也不失败），直到发起它的任务被取消。车机那一侧用里面那张原始网络，不记在这本账上。
private final class CountingFabric: TransportFabric, @unchecked Sendable {
    private let inner: InMemoryFabric
    private let lock = NSLock()
    private var listeners = 0
    private var outbound = 0
    private var stalledEndpoints: Set<String> = []
    private var stalling = 0

    init(_ inner: InMemoryFabric) { self.inner = inner }

    var openListeners: Int { lock.withLock { listeners } }
    var openOutbound: Int { lock.withLock { outbound } }
    var stalledNow: Int { lock.withLock { stalling } }

    func stall(_ endpoint: String) { lock.withLock { _ = stalledEndpoints.insert(endpoint) } }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        let base = try inner.listen(on: endpoint)
        lock.withLock { listeners += 1 }
        return CountingListener(base) { [weak self] in self?.lock.withLock { self?.listeners -= 1 } }
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await connect(to: endpoint, route: .any)
    }

    func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
        let stalls = lock.withLock { stalledEndpoints.contains(endpoint.id) }
        if stalls {
            lock.withLock { stalling += 1 }
            defer { lock.withLock { stalling -= 1 } }
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 2_000_000) }
            throw CancellationError()
        }
        let base = try await inner.connect(to: endpoint, route: route)
        lock.withLock { outbound += 1 }
        return CountingTransport(base) { [weak self] in self?.lock.withLock { self?.outbound -= 1 } }
    }
}

/// 只在关闭时记一笔减一；入站连接原样透传（它们是车机那一侧连进来的，不记在宿的账上）。
private final class CountingListener: TransportListener, @unchecked Sendable {
    let connections: AsyncStream<any Transport>
    let port: UInt16
    private let base: any TransportListener
    private let onClose: @Sendable () -> Void
    private let closedOnce = OneShotSignal()

    init(_ base: any TransportListener, onClose: @escaping @Sendable () -> Void) {
        self.base = base
        self.port = base.port
        self.connections = base.connections
        self.onClose = onClose
    }

    func close() async {
        await base.close()
        if !closedOnce.isFired {
            closedOnce.fire()
            onClose()
        }
    }
}

/// 只在关闭时记一笔减一；别的都透传。
private final class CountingTransport: Transport, @unchecked Sendable {
    private let base: any Transport
    private let onClose: @Sendable () -> Void
    private let closedOnce = OneShotSignal()

    init(_ base: any Transport, onClose: @escaping @Sendable () -> Void) {
        self.base = base
        self.onClose = onClose
    }

    var incoming: AsyncStream<Data> { base.incoming }
    var peerAddress: String? { base.peerAddress }
    func send(_ data: Data) async throws { try await base.send(data) }

    func close() async {
        await base.close()
        if !closedOnce.isFired {
            closedOnce.fire()
            onClose()
        }
    }
}

// MARK: - 用例的构件

/// 假车机这一头建起来的连接：留着引用，握手期间不让它们被收走。
private final class HeldConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [any Transport] = []
    func add(_ transport: any Transport) { lock.withLock { held.append(transport) } }
    var count: Int { lock.withLock { held.count } }
}

/// 数到现在收到第几个邀请。
private final class InviteCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int {
        lock.withLock {
            n += 1; return n
        }
    }
}

/// 一个只在某端点上听着的监听口：来一条连接就读到对方关掉为止。
private final class BareListener: @unchecked Sendable {
    private let listener: any TransportListener

    init(on fabric: InMemoryFabric, at endpoint: String) throws {
        listener = try fabric.listen(on: TransportEndpoint(endpoint))
        let connections = listener.connections
        Task {
            for await transport in connections {
                for await _ in transport.incoming {}
            }
        }
    }

    func close() async { await listener.close() }
}

/// 持续发现的一条订阅：数到现在为止报过几条接收端上线。
private final class Watch: @unchecked Sendable {
    private let lock = NSLock()
    private var appeared = 0
    private var task: Task<Void, Never>?

    init(_ stream: AsyncThrowingStream<PeerEvent, any Error>) {
        task = Task { [weak self] in
            guard let self else { return }
            do {
                for try await event in stream {
                    if case .appeared = event { self.lock.withLock { self.appeared += 1 } }
                }
            } catch {}
        }
    }

    func expect(_ count: Int, _ what: String) async throws {
        try await waitUntil(what, timeoutSeconds: 10) { self.lock.withLock { self.appeared } >= count }
    }

    func stop() { task?.cancel() }
}
