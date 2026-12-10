import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 发邀请的连接走哪块网卡（`pinsInviteToPeerSubnet`）。
///
/// 手机同时有蜂窝和没有外网的车机热点时，不指定网卡的连接可能被系统派到蜂窝上去，所以先钉在「和车机同一
/// 网段」的那块网卡上；钉不上、或钉上了没连通，下一次改成不钉的，两种轮着来——开着它不能比不开差。
/// 时限都走虚拟时钟：等宿停在某一步（看时钟上挂着的定时器），再把时间推过去。
final class EasyConnInviteRouteTests: XCTestCase {
    private static let carAddress = "192.168.43.1"
    private static let pinned = RouteHint.matchingSubnet(carAddress)

    private struct Rig {
        let wire = InMemoryFabric()
        let fabric: RouteRecordingFabric
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let addresses = VirtualLocalAddresses()
        let env: RuntimeEnv
        let peer: DiscoveredPeer

        /// - Parameter host: 车机的地址；默认是一个 IPv4 地址，也可以给主机名。
        init(host: String = EasyConnInviteRouteTests.carAddress) {
            fabric = RouteRecordingFabric(wire)
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, localAddresses: addresses,
                notes: notes)
            peer = DiscoveredPeer(id: "\(host):10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))
        }

        var carEndpoint: TransportEndpoint { TransportEndpoint(peer.id) }

        func startCar() -> VirtualEasyConnCar {
            let car = VirtualEasyConnCar(
                inviteEndpoint: carEndpoint, pullCount: 1,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire))
            return car
        }

        /// 手机在车机那个网段上有一个地址（连着车机热点）。
        func joinTheCarsNetwork(as address: String = "192.168.43.10") {
            wire.setInterface(.wifi, address: address, for: carEndpoint)
            addresses.set([LocalAddress(interfaceName: "en0", address: address, prefixLength: 24)])
        }

        /// 手机只有别的网段的地址（比如只有蜂窝）。
        func stayOffTheCarsNetwork() {
            wire.setInterface(.cellular, address: "10.20.30.40", for: carEndpoint)
            addresses.set([LocalAddress(interfaceName: "pdp_ip0", address: "10.20.30.40", prefixLength: 8)])
        }

        func sink(pinned: Bool = true, handshakeMillis: UInt64 = 30_000) -> EasyConnReverseSink {
            EasyConnReverseSink(
                handshakeTimeoutNanos: handshakeMillis * 1_000_000, livenessTimeout: nil,
                pinsInviteToPeerSubnet: pinned)
        }

        func startConnecting(_ sink: EasyConnReverseSink) -> Task<any SinkSession, any Error> {
            let (peer, env) = (self.peer, self.env)
            return Task { try await sink.connect(to: peer, env: env) }
        }

        func finish(_ connecting: Task<any SinkSession, any Error>, _ what: String) async throws
            -> any SinkSession
        {
            try await withTimeout(what, seconds: 10) { try await connecting.value }
        }

        /// 时钟上挂着的定时器各还有多久到点，正好是这些（毫秒，次序不论）：手机这头的和车机自己的（它发现断开
        /// 之后收尾的那 100 毫秒，走的是不计数的那一种）合着核。
        func timers(_ millis: [Int64], _ what: String) async throws {
            let clock = self.clock
            let expected = millis.sorted().map { TimeSpan.milliseconds($0) }
            try await waitUntil(what, timeoutSeconds: 10) {
                (clock.pendingDelays + clock.fixturePendingDelays).sorted() == expected
            }
        }

        /// 宿停在「到此为止连过这些路由、时钟上挂着这些定时器」这个状态。
        /// 一次邀请连接是「发起连接（记下路由）」和「排一个等应答/等连通的定时器」两件事并发做的，
        /// 光等定时器出现可能赶在路由记下之前（机器忙时见过），所以两样都要等到。
        func settled(routes: [RouteHint], timers millis: [Int64], _ what: String) async throws {
            let (fabric, clock) = (self.fabric, self.clock)
            let expected = millis.sorted().map { TimeSpan.milliseconds($0) }
            try await waitUntil(what, timeoutSeconds: 10) {
                fabric.routes == routes && clock.pendingDelays == expected
            }
        }
    }

    /// 本机在车机的网段上有地址：邀请钉在那块网卡上，一次连通；记下用的是哪种路由和本机地址。
    func testWithAnAddressOnTheCarsSubnetTheInviteIsPinnedToIt() async throws {
        let rig = Rig()
        _ = rig.startCar()
        rig.joinTheCarsNetwork()

        let session = try await rig.finish(rig.startConnecting(rig.sink()), "钉住，连上")
        XCTAssertEqual(rig.fabric.routes, [Self.pinned], "只连了一次邀请口，走的是钉住的路由")
        let connected = rig.notes.notes(about: "easyconn.connected")
        XCTAssertEqual(connected.first?["route"], "peerSubnet")
        XCTAssertEqual(connected.first?["local"], "192.168.43.10")
        XCTAssertEqual(rig.notes.topics, ["easyconn.car", "easyconn.connected"], "没有换过路由，不另记")
        await session.teardown()
    }

    /// 和车机同网段的那个地址在蜂窝网卡上（运营商也会分私有地址段）：现场记录只写类别和网卡名，不写地址。
    func testACarrierAddressOnTheCarsSubnetIsNotWrittenOut() async throws {
        let rig = Rig()
        _ = rig.startCar()
        rig.wire.setInterface(.wifi, address: "192.168.43.10", for: rig.carEndpoint)
        rig.addresses.set([LocalAddress(interfaceName: "pdp_ip0", address: "192.168.43.10", prefixLength: 24)]
        )

        let session = try await rig.finish(rig.startConnecting(rig.sink()), "钉住，连上")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.connected").first?["local"], "<cellular> pdp_ip0")
        await session.teardown()
    }

    /// 本机没有车机那个网段的地址（钉不上，底层当场拒绝）：马上改成不钉的再连，照样连上，不耗时间；
    /// 记一笔换了路由和原因。
    func testWithoutAnAddressOnTheCarsSubnetItFallsBackAtOnce() async throws {
        let rig = Rig()
        _ = rig.startCar()
        rig.stayOffTheCarsNetwork()

        let session = try await rig.finish(rig.startConnecting(rig.sink()), "钉不上，退到不钉的，连上")
        XCTAssertEqual(rig.fabric.routes, [Self.pinned, .any])
        let rerouted = rig.notes.notes(about: "easyconn.invite.rerouted")
        XCTAssertEqual(rerouted.count, 1)
        XCTAssertEqual(rerouted.first?["from"], "peerSubnet")
        XCTAssertEqual(rerouted.first?["to"], "any")
        XCTAssertEqual(rerouted.first?["reason"], "refused")
        XCTAssertEqual(rerouted.first?["local"], "none")
        let connected = rig.notes.notes(about: "easyconn.connected")
        XCTAssertEqual(connected.first?["route"], "any")
        XCTAssertEqual(connected.first?["connectTimeouts"], "0", "钉不上不算「到点没连通」")
        XCTAssertEqual(rig.notes.topics, ["easyconn.invite.rerouted", "easyconn.car", "easyconn.connected"])
        await session.teardown()
    }

    /// 钉上了但连不通（那块网卡上的连接卡住）：等满一秒放弃，下一次用不钉的，连上。
    func testAPinnedConnectThatDoesNotGetThroughIsFollowedByAnUnpinnedOne() async throws {
        let rig = Rig()
        _ = rig.startCar()
        rig.joinTheCarsNetwork()
        rig.fabric.stall(Self.pinned)
        let connecting = rig.startConnecting(rig.sink())

        try await rig.settled(routes: [Self.pinned], timers: [1000], "钉住的那次连接卡着（已发起、在等一秒）")
        rig.clock.advance(by: .seconds(1))

        let session = try await rig.finish(connecting, "换成不钉的，连上")
        XCTAssertEqual(rig.fabric.routes, [Self.pinned, .any])
        let rerouted = rig.notes.notes(about: "easyconn.invite.rerouted")
        XCTAssertEqual(rerouted.first?["reason"], "noConnect")
        XCTAssertEqual(rerouted.first?["local"], "192.168.43.10")
        let connected = rig.notes.notes(about: "easyconn.connected")
        XCTAssertEqual(connected.first?["route"], "any")
        XCTAssertEqual(connected.first?["connectTimeouts"], "1")
        await session.teardown()
    }

    /// 两种都连不通：一秒一换，轮着来，直到握手时限；换路由只在头一回记一笔。
    func testTheTwoRoutesTakeTurnsWhileNeitherGetsThrough() async throws {
        let rig = Rig()
        rig.joinTheCarsNetwork()
        rig.fabric.stall(Self.pinned)
        rig.fabric.stall(.any)
        let connecting = rig.startConnecting(rig.sink(handshakeMillis: 3500))

        var sofar: [RouteHint] = []
        for (round, millis) in ([1000, 1000, 1000, 500] as [Int64]).enumerated() {
            sofar.append(round % 2 == 0 ? Self.pinned : .any)
            try await rig.settled(routes: sofar, timers: [millis], "这一次连接卡着，还剩 \(millis) 毫秒")
            rig.clock.advance(by: .milliseconds(millis))
        }
        do {
            _ = try await rig.finish(connecting, "到握手时限")
            XCTFail("两种路由都不通，不该连上")
        } catch let error as TransportError {
            XCTAssertEqual(error, .timedOut)
        }
        XCTAssertEqual(rig.fabric.routes, [Self.pinned, .any, Self.pinned, .any])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.invite.rerouted").count, 1, "只在头一回换的时候记")
        let failed = rig.notes.notes(about: "easyconn.invite.failed")
        XCTAssertEqual(failed.first?["connectTimeouts"], "4")
        XCTAssertEqual(rig.clock.pendingCount, 0)
    }

    /// 车机不在（邀请口没人听），本机也不在它的网段上：钉的那次被拒，换成不钉的也被拒——报的是「连不上」，
    /// 和不开这个开关时一样，记下最后试的是哪种路由。
    func testWhenBothRoutesAreRefusedItIsStillReportedAsUnreachable() async throws {
        let rig = Rig()
        rig.stayOffTheCarsNetwork()
        do {
            _ = try await rig.finish(rig.startConnecting(rig.sink()), "车机不在")
            XCTFail("没有车机，不该连上")
        } catch let error as TransportError {
            XCTAssertEqual(error, .refused)
        }
        XCTAssertEqual(rig.fabric.routes, [Self.pinned, .any])
        let failed = rig.notes.notes(about: "easyconn.invite.failed")
        XCTAssertEqual(failed.first?["reason"], "unreachable")
        XCTAssertEqual(failed.first?["route"], "any")
        XCTAssertEqual(failed.first?["local"], "none")
    }

    /// 连通了就不换：车机没执行第一个邀请（它认为上一次会话还连着），重发的邀请走的还是连通过的那种路由。
    func testAResentInviteKeepsTheRouteThatGotThrough() async throws {
        let rig = Rig()
        let car = rig.startCar()
        rig.joinTheCarsNetwork()
        let stale = try await StalePhone.occupy(rig.wire, car: rig.carEndpoint)
        let connecting = rig.startConnecting(rig.sink())

        try await waitUntil("第一个邀请被丢掉", timeoutSeconds: 10) { await car.mirror.invitesIgnored == 1 }
        try await rig.timers([500, 30_000], "手机在数重发间隔")
        await stale.hangUp()
        try await rig.timers([100, 500, 30_000], "车机发现断开，在数它的 100ms")
        rig.clock.advance(by: .milliseconds(500))

        let session = try await rig.finish(connecting, "重发的邀请连上")
        XCTAssertEqual(rig.fabric.routes, [Self.pinned, Self.pinned])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.invite.rerouted").count, 0)
        await session.teardown()
    }

    /// 钉住的那次连接卡着的时候用户喊停：以取消收场，不再换一种路由去连，什么都不记。
    func testCancellingAStalledPinnedConnectDoesNotTryTheOtherRoute() async throws {
        let rig = Rig()
        _ = rig.startCar()
        rig.joinTheCarsNetwork()
        rig.fabric.stall(Self.pinned)
        let connecting = rig.startConnecting(rig.sink())
        try await rig.settled(routes: [Self.pinned], timers: [1000], "钉住的那次连接卡着（已发起、在等一秒）")

        connecting.cancel()
        let result = try await withTimeout("取消后立刻结束", seconds: 10) { await connecting.result }
        guard case .failure(let error) = result else { return XCTFail("已取消的连接不该成功") }
        XCTAssertTrue(error is CancellationError, "应以取消收场，实际：\(error)")
        XCTAssertEqual(rig.fabric.routes, [Self.pinned], "喊停之后没有再连")
        XCTAssertEqual(rig.notes.topics, [], "被取消的连接什么都不记")
        XCTAssertEqual(rig.clock.pendingCount, 0)
    }

    /// 车机的地址是主机名时没有网段可言：不钉，用配置的路由。
    func testAHostNameIsNotPinned() async throws {
        let rig = Rig(host: "car")
        _ = rig.startCar()
        let session = try await rig.finish(rig.startConnecting(rig.sink()), "主机名，连上")
        XCTAssertEqual(rig.fabric.routes, [.any])
        let connected = rig.notes.notes(about: "easyconn.connected")
        XCTAssertEqual(connected.first?["route"], "any")
        XCTAssertEqual(connected.first?["local"], "unknown", "不是 IPv4 地址，说不出本机在不在它的网段上")
        await session.teardown()
    }

    /// 默认不开：只用配置的路由，和以前一样。
    func testPinningIsOffUnlessAskedFor() async throws {
        let rig = Rig()
        _ = rig.startCar()
        rig.joinTheCarsNetwork()
        let session = try await rig.finish(
            rig.startConnecting(EasyConnReverseSink(livenessTimeout: nil)), "不开开关，连上")
        XCTAssertEqual(rig.fabric.routes, [.any])
        await session.teardown()
    }
}

/// 包在内存网络外面的一层，给宿用：记下每次连邀请口用的是哪种路由；可以让某一种路由上的连接卡住
/// （既不成功也不失败），直到发起它的任务被取消。监听原样交给里面那张网。
private final class RouteRecordingFabric: TransportFabric, @unchecked Sendable {
    private let inner: InMemoryFabric
    private let lock = NSLock()
    private var seen: [RouteHint] = []
    private var stalled: [RouteHint] = []
    private let never = OneShotSignal()

    init(_ inner: InMemoryFabric) { self.inner = inner }

    /// 依次用过的路由。
    var routes: [RouteHint] { lock.withLock { seen } }

    /// 之后这种路由上的连接都卡住。
    func stall(_ route: RouteHint) { lock.withLock { stalled.append(route) } }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        try inner.listen(on: endpoint)
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await connect(to: endpoint, route: .any)
    }

    func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
        let stalls = lock.withLock { () -> Bool in
            seen.append(route)
            return stalled.contains(route)
        }
        if stalls {
            _ = await never.wait()
            throw CancellationError()
        }
        return try await inner.connect(to: endpoint, route: route)
    }
}
