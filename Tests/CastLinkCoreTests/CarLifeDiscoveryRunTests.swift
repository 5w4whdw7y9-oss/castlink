import CarLifeProtocol
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarLifeSink

/// 发信标的端口换成给定的那一个（`CarLifeDiscoveryRun` 绑 0 号端口的那一次），别的端口照常绑。
private struct BeaconSocketSwap: DatagramFabric {
    let beaconSocket: any DatagramSocket
    let rest: any DatagramFabric

    func bind(port: UInt16, options: DatagramOptions) throws -> any DatagramSocket {
        port == 0 ? beaconSocket : try rest.bind(port: port, options: options)
    }
}

/// 发的每一下都停在半路，不成也不败：端口被关掉时在途的那一下以「已关闭」失败（真套接字上收尾时就是这样），
/// 或者由用例叫它失败。
private final class ParkingBeaconSocket: DatagramSocket, @unchecked Sendable {
    let localPort: UInt16 = 40_000
    let incoming: AsyncStream<DatagramPacket>
    private let incomingEnd: AsyncStream<DatagramPacket>.Continuation
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Error>?
    private var closed = false
    private var sendCount = 0

    init() {
        (incoming, incomingEnd) = AsyncStream.makeStream(of: DatagramPacket.self)
    }

    var parked: Bool { lock.withLock { waiter != nil } }
    var sends: Int { lock.withLock { sendCount } }

    func send(_ data: Data, to destination: DatagramEndpoint) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let closedAlready = lock.withLock { () -> Bool in
                sendCount += 1
                if closed { return true }
                waiter = continuation
                return false
            }
            if closedAlready { continuation.resume(throwing: DatagramError.closed) }
        }
    }

    func failParkedSend() {
        takeWaiter()?.resume(throwing: DatagramError.sendFailed("用例叫它失败"))
    }

    func close() async {
        lock.withLock { closed = true }
        takeWaiter()?.resume(throwing: DatagramError.closed)
        incomingEnd.finish()
    }

    private func takeWaiter() -> CheckedContinuation<Void, Error>? {
        lock.withLock {
            defer { waiter = nil }
            return waiter
        }
    }
}

/// 一次 CarLife 连接期间的 UDP 发现（`CarLifeDiscoveryRun`）：信标发给谁、多久一轮、什么时候停；
/// 哪些查询回、回多少；停下之后端口放没放。手机与旁观者是虚拟局域网上的主机，钟是可拨的。
final class CarLifeDiscoveryRunTests: XCTestCase {
    private static let phone = "192.168.43.1"
    private static let car = "192.168.43.77"
    private static let neighbour = "192.168.43.78"
    private static let phoneQueryPort = DatagramEndpoint(host: phone, port: CarLifeDiscovery.queryPort)

    private struct World {
        let clock = VirtualClock()
        let lan = InMemoryDatagramNetwork()
        let queryPort = SharedDatagramPort(port: CarLifeDiscovery.queryPort)

        /// - Parameter beaconSocket: 给了的话，发信标的那个端口（绑 0 号端口的那一次）用它，别的照常。
        func start(
            peerID: String = CarLifeSink.autoDiscoveryPeerID,
            localAddresses: (any LocalAddressProvider)?? = nil,
            beaconSocket: (any DatagramSocket)? = nil
        ) async throws -> CarLifeDiscoveryRun {
            let host = lan.host(CarLifeDiscoveryRunTests.phone)
            let addresses: (any LocalAddressProvider)? = localAddresses ?? host
            let datagrams: any DatagramFabric =
                beaconSocket.map { BeaconSocketSwap(beaconSocket: $0, rest: host) } ?? host
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), datagrams: datagrams,
                localAddresses: addresses)
            return try await CarLifeDiscoveryRun.start(
                peerID: peerID, datagrams: datagrams, queryPort: queryPort, env: env)
        }

        /// 在 `address` 的 7999 上听信标。
        func probe(at address: String) throws -> (socket: any DatagramSocket, log: StreamLog<DatagramPacket>)
        {
            let socket = try lan.host(address).bind(
                port: CarLifeDiscovery.beaconPort, options: DatagramOptions())
            return (socket, StreamLog(socket.incoming))
        }

        /// 在 `address` 上开一个发查询、收回信的套接字。
        func asker(at address: String) throws -> (socket: any DatagramSocket, log: StreamLog<DatagramPacket>)
        {
            let socket = try lan.host(address).bind(port: 0, options: DatagramOptions(allowBroadcast: true))
            return (socket, StreamLog(socket.incoming))
        }
    }

    private let query = Data(#"{"carlifehost":"query"}"#.utf8)

    private func waitForRounds(
        _ count: Int, _ run: CarLifeDiscoveryRun, file: StaticString = #filePath, line: UInt = #line
    )
        async throws
    {
        try await waitUntil("发完第 \(count) 轮信标", file: file, line: line) { run.stats.beaconRounds >= count }
    }

    // MARK: 信标

    func testFirstRoundGoesOutAtOnceToTheBroadcastsAndEveryHost() async throws {
        let world = World()
        let probe = try world.probe(at: Self.neighbour)
        let run = try await world.start()
        try await waitForRounds(1, run)

        XCTAssertEqual(
            run.stats,
            .init(
                beaconRounds: 1, beaconsSent: 255, beaconsFailed: 0, queriesReceived: 0, queriesAnswered: 0),
            "全局广播 + 网段广播 + 253 台别的主机")
        // 旁观者收到三个：全局广播、网段广播、发给它自己的单播。
        let received = try await probe.log.wait(count: 3, "旁观者收到这一轮")
        XCTAssertEqual(received.map(\.data), Array(repeating: Data([1]), count: 3), "信标是一个字节 0x01")
        XCTAssertEqual(Set(received.map(\.from.host)), [Self.phone])
        XCTAssertEqual(Set(received.map(\.from.port)).count, 1, "同一个套接字发的")
        XCTAssertNotEqual(received[0].from.port, CarLifeDiscovery.queryPort, "信标从临时端口发，8999 留给查询")
        XCTAssertTrue(run.answersQueries)
        XCTAssertEqual(world.lan.activeSocketCount, 3, "手机两个（信标、查询）+ 旁观者一个")

        await run.stop()
        await probe.socket.close()
    }

    func testRoundsRepeatEveryTwoSeconds() async throws {
        let world = World()
        let run = try await world.start()
        try await waitForRounds(1, run)
        try await waitUntil("下一轮已排期") { world.clock.pendingCount == 1 }

        world.clock.advance(by: .milliseconds(1_999))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(run.stats.beaconRounds, 1, "不到 2 秒不发第二轮")
        world.clock.advance(by: .milliseconds(1))
        try await waitForRounds(2, run)

        for round in 3...5 {
            try await waitUntil("下一轮已排期") { world.clock.pendingCount == 1 }
            world.clock.advance(by: .seconds(2))
            try await waitForRounds(round, run)
        }
        // /24 是大网段：逐个地址隔一轮发一次（第 1、3、5 轮），广播每轮都发。
        XCTAssertEqual(run.stats.beaconsSent, 3 * 255 + 2 * 2)
        await run.stop()
    }

    /// 把钟一轮一轮拨过去，直到发完第 `rounds` 轮。
    private func advance(_ world: World, _ run: CarLifeDiscoveryRun, through rounds: Int) async throws {
        for round in 1..<rounds {
            try await waitForRounds(round, run)
            try await waitUntil("下一轮已排期") { world.clock.pendingCount == 1 }
            world.clock.advance(by: .seconds(2))
        }
        try await waitForRounds(rounds, run)
    }

    /// 没人叫停时，信标发满 15 轮（30 秒）自己停：不留定时器，之后拨多久的钟都不再发。
    func testBeaconsStopByThemselvesAfterFifteenRounds() async throws {
        let world = World()
        let run = try await world.start()
        try await advance(world, run, through: CarLifeDiscovery.maxBeaconRounds)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(world.clock.pendingCount, 0, "发满上限后不再排下一轮")
        world.clock.advance(by: .seconds(600))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(run.stats.beaconRounds, 15)
        XCTAssertEqual(run.stats.beaconsSent, 8 * 255 + 7 * 2, "/24 上一次发现最多 2054 个一字节的报")

        // 信标停了，查询照常回答，直到整个停下。
        let asker = try world.asker(at: Self.car)
        try await asker.socket.send(query, to: Self.phoneQueryPort)
        _ = try await asker.log.wait(count: 1, "查询照常得到回答")
        await asker.socket.close()
        await run.stop()
        XCTAssertEqual(world.lan.activeSocketCount, 0)
    }

    /// 一次连接默认 15 秒握手超时，信标在第 0、2、…、14 秒共 8 轮。钉住这 8 轮总共发出多少个报。
    func testOneConnectAttemptSendsABoundedNumberOfBeacons() async throws {
        // 家里或办公室的 /24：4 遍逐个地址 + 8 轮广播。
        let world = World()
        let run = try await world.start()
        try await advance(world, run, through: 8)
        XCTAssertEqual(world.clock.now().nanos, 14_000_000_000, "第 8 轮在第 14 秒")
        XCTAssertEqual(run.stats.beaconsSent, 4 * 253 + 8 * 2, "/24：1028 个")
        await run.stop()

        // iPhone 个人热点的 /28：每轮 15 个。
        let hotspot = World()
        let addresses = VirtualLocalAddresses([
            LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
        ])
        let onHotspot = try await hotspot.start(localAddresses: .some(addresses))
        try await advance(hotspot, onHotspot, through: 8)
        XCTAssertEqual(onHotspot.stats.beaconsSent, 8 * 15, "热点：120 个")
        await onHotspot.stop()

        // 指定了车机地址：每轮 1 个。
        let direct = World()
        let toOneCar = try await direct.start(peerID: Self.car)
        try await advance(direct, toOneCar, through: 8)
        XCTAssertEqual(toOneCar.stats.beaconsSent, 8, "指定地址：8 个")
        await toOneCar.stop()
    }

    /// iOS 开发版可能没有组播权限：两个广播发不出去，逐个地址的单播照发。
    func testDeniedBroadcastCountsAsFailuresAndTheSweepGoesOn() async throws {
        let world = World()
        world.lan.denyBroadcast(from: Self.phone)
        let probe = try world.probe(at: Self.neighbour)
        let run = try await world.start()
        try await waitForRounds(1, run)

        XCTAssertEqual(run.stats.beaconsFailed, 2, "全局广播与网段广播")
        XCTAssertEqual(run.stats.beaconsSent, 253)
        let received = try await probe.log.wait(count: 1, "旁观者收到发给它的单播")
        XCTAssertEqual(received.count, 1)
        await run.stop()
        await probe.socket.close()
        try await waitUntil("旁观者的接收流结束") { probe.log.isFinished }
        XCTAssertEqual(probe.log.elements.count, 1, "广播一个也没到")
    }

    /// 信标发到一半会话收尾了（车机连上并协商完、或者用户停了）：端口被关掉，在途的那一下以「已关闭」失败。
    /// 这不是「发不出去」，不计进 `beaconsFailed`——那个数是拿来看出没有广播权限的。以前算进去：网络好好的，
    /// 收场那一笔里也会冒出 `beaconsFailed=1`（`CarLifeDiscoveryEndToEndTests.testTheDiagnosticsSayHowDiscoveryWent`
    /// 因此偶发红，实测单独连跑 150 遍红 3 遍）。
    func testABeaconCutShortByStoppingIsNotCountedAsAFailure() async throws {
        let world = World()
        let socket = ParkingBeaconSocket()
        let run = try await world.start(peerID: Self.car, beaconSocket: socket)
        try await waitUntil("头一个信标发到一半停住了") { socket.parked }

        await run.stopBeacons()
        XCTAssertEqual(socket.sends, 1)
        XCTAssertEqual(
            run.stats,
            CarLifeDiscoveryRun.Stats(
                beaconRounds: 1, beaconsSent: 0, beaconsFailed: 0, queriesReceived: 0, queriesAnswered: 0),
            "叫停时在途的那一个：没发成，也不算发不出去")
        await run.stop()
    }

    /// 上一条的另一半：还没叫停的时候端口自己坏了（发的那一下失败），照旧算发不出去。
    func testABeaconThatFailsWhileStillBeaconingIsCounted() async throws {
        let world = World()
        let socket = ParkingBeaconSocket()
        let run = try await world.start(peerID: Self.car, beaconSocket: socket)
        try await waitUntil("头一个信标发到一半停住了") { socket.parked }

        socket.failParkedSend()
        try await waitForRounds(1, run)
        XCTAssertEqual(run.stats.beaconsFailed, 1)
        XCTAssertEqual(run.stats.beaconsSent, 0)
        await run.stop()
    }

    func testExplicitHostGetsTheOnlyBeacon() async throws {
        let world = World()
        let atCar = try world.probe(at: Self.car)
        let atNeighbour = try world.probe(at: Self.neighbour)
        let run = try await world.start(peerID: "\(Self.car):7999")
        try await waitForRounds(1, run)

        XCTAssertEqual(run.stats.beaconsSent, 1)
        _ = try await atCar.log.wait(count: 1, "指定的车机收到信标")
        await run.stop()
        await atCar.socket.close()
        await atNeighbour.socket.close()
        try await waitUntil("两条接收流结束") { atCar.log.isFinished && atNeighbour.log.isFinished }
        XCTAssertEqual(atCar.log.elements.count, 1)
        XCTAssertEqual(atNeighbour.log.elements, [], "不广播、不扫别的地址")
    }

    func testWithoutLocalAddressesOnlyTheGlobalBroadcastGoesOut() async throws {
        let world = World()
        let probe = try world.probe(at: Self.neighbour)
        let run = try await world.start(localAddresses: .some(nil))
        try await waitForRounds(1, run)
        XCTAssertEqual(run.stats.beaconsSent, 1)
        _ = try await probe.log.wait(count: 1, "全局广播到了")
        await run.stop()
        await probe.socket.close()
    }

    /// 手机中途换了网（比如打开了个人热点）：下一轮信标按新的网段发。
    func testNextRoundFollowsTheCurrentLocalAddresses() async throws {
        let world = World()
        let addresses = VirtualLocalAddresses([
            LocalAddress(interfaceName: "en0", address: Self.phone, prefixLength: 24)
        ])
        let onHotspot = try world.probe(at: "172.20.10.5")
        let run = try await world.start(localAddresses: .some(addresses))
        try await waitForRounds(1, run)
        XCTAssertEqual(run.stats.beaconsSent, 255)

        addresses.set([LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)])
        try await waitUntil("下一轮已排期") { world.clock.pendingCount == 1 }
        world.clock.advance(by: .seconds(2))
        try await waitForRounds(2, run)
        XCTAssertEqual(run.stats.beaconsSent, 255 + 15, "第二轮：全局广播 + 热点网段广播 + 13 台主机")
        let received = try await onHotspot.log.wait(count: 1, "热点网段里的主机收到第二轮")
        XCTAssertEqual(received[0].data, CarLifeDiscovery.beaconPayload)
        await run.stop()
        await onHotspot.socket.close()
    }

    // MARK: 停

    func testStopBeaconsEndsTheRoundsButQueriesAreStillAnswered() async throws {
        let world = World()
        let run = try await world.start()
        try await waitForRounds(1, run)
        await run.stopBeacons()

        XCTAssertEqual(world.clock.pendingCount, 0, "没有待发的信标")
        XCTAssertEqual(world.lan.activeSocketCount, 1, "发信标的端口放掉了，只剩 8999")
        world.clock.advance(by: .seconds(60))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(run.stats.beaconRounds, 1)

        let asker = try world.asker(at: Self.car)
        try await asker.socket.send(query, to: Self.phoneQueryPort)
        let replies = try await asker.log.wait(count: 1, "查询照常得到回答")
        XCTAssertEqual(replies[0].data, CarLifeDiscovery.readyPayload)
        await asker.socket.close()
        await run.stop()
        XCTAssertEqual(world.lan.activeSocketCount, 0)
    }

    func testStopReleasesBothPortsAndTheNextRunStartsCleanly() async throws {
        let world = World()
        for _ in 0..<3 {
            let run = try await world.start()
            XCTAssertTrue(run.answersQueries, "上一次放掉了 8999，这一次绑得上")
            try await waitForRounds(1, run)
            await run.stop()
            await run.stop()
            XCTAssertEqual(world.lan.activeSocketCount, 0)
            XCTAssertEqual(world.clock.pendingCount, 0)
        }
    }

    /// 刚开始就停（第一轮可能正发到一半）：不留定时器、不留端口。
    func testStoppingRightAfterStartLeavesNothingBehind() async throws {
        let world = World()
        for _ in 0..<200 {
            let run = try await world.start()
            await run.stop()
            XCTAssertEqual(world.lan.activeSocketCount, 0)
            XCTAssertEqual(world.clock.pendingCount, 0)
            XCTAssertLessThanOrEqual(run.stats.beaconRounds, 1)
        }
    }

    /// 8999 被别的 App 占着：回答不了查询，信标照发；别人的端口不受影响。
    func testQueryPortTakenByAnotherAppLeavesTheBeaconsGoing() async throws {
        let world = World()
        let otherApp = try world.lan.host(Self.phone).bind(
            port: CarLifeDiscovery.queryPort, options: DatagramOptions())
        let run = try await world.start()
        XCTAssertFalse(run.answersQueries)
        try await waitForRounds(1, run)
        XCTAssertEqual(run.stats.beaconsSent, 255)
        await run.stop()
        XCTAssertEqual(world.lan.activeSocketCount, 1, "只剩别的 App 那一个")
        await otherApp.close()
    }

    // MARK: 查询

    /// 只有本网段主机发来的、真的是查询的报文才回；回信从 8999 发、送回提问的那个端口。
    func testOnlyRealQueriesFromTheLocalNetworkAreAnswered() async throws {
        let world = World()
        let run = try await world.start()
        let stranger = try world.asker(at: "10.0.0.5")
        let neighbour = try world.asker(at: Self.neighbour)

        try await stranger.socket.send(query, to: Self.phoneQueryPort)  // 别的网段
        try await neighbour.socket.send(Data([1]), to: Self.phoneQueryPort)  // 不是查询
        try await neighbour.socket.send(CarLifeDiscovery.readyPayload, to: Self.phoneQueryPort)  // 另一台手机的回信
        try await neighbour.socket.send(query, to: Self.phoneQueryPort)  // 真的查询
        let replies = try await neighbour.log.wait(count: 1, "本网段的查询得到回答")
        XCTAssertEqual(replies[0].data, CarLifeDiscovery.readyPayload)
        XCTAssertEqual(replies[0].from, Self.phoneQueryPort, "回信从 8999 发出")

        // 手机按到达顺序处理：真查询的回信到了，说明排在它前面的三个都已经处理过、都没回。
        await stranger.socket.close()
        await neighbour.socket.close()
        try await waitUntil("两条接收流结束") { stranger.log.isFinished && neighbour.log.isFinished }
        XCTAssertEqual(stranger.log.elements, [], "别的网段的查询不回")
        XCTAssertEqual(neighbour.log.elements.count, 1, "信标和别人的回信都不回")
        try await waitUntil("四个报都处理完") { run.stats.queriesReceived == 4 }
        XCTAssertEqual(run.stats.queriesAnswered, 1)
        await run.stop()
    }

    func testBroadcastQueryIsAnsweredToTheAsker() async throws {
        let world = World()
        let run = try await world.start()
        let asker = try world.asker(at: Self.car)
        try await asker.socket.send(
            query, to: DatagramEndpoint(host: "255.255.255.255", port: CarLifeDiscovery.queryPort))
        let replies = try await asker.log.wait(count: 1, "广播来的查询得到回答")
        XCTAssertEqual(replies[0].from, Self.phoneQueryPort)
        await asker.socket.close()
        await run.stop()
    }

    func testWithAnExplicitHostOnlyThatHostIsAnswered() async throws {
        let world = World()
        let run = try await world.start(peerID: Self.car)
        let other = try world.asker(at: Self.neighbour)
        let car = try world.asker(at: Self.car)

        try await other.socket.send(query, to: Self.phoneQueryPort)
        try await car.socket.send(query, to: Self.phoneQueryPort)
        _ = try await car.log.wait(count: 1, "指定的车机得到回答")
        await other.socket.close()
        try await waitUntil("另一台的接收流结束") { other.log.isFinished }
        XCTAssertEqual(other.log.elements, [], "排在前面的那台不是指定的车机，不回")
        await car.socket.close()
        await run.stop()
    }

    /// 别的设备往 8999 灌查询：一秒内最多回 32 次，过了这一秒照常回。
    func testQueryFloodIsAnsweredAtMostThirtyTwoTimesASecond() async throws {
        let world = World()
        let run = try await world.start()
        let flooder = try world.asker(at: Self.neighbour)

        for _ in 0..<100 { try await flooder.socket.send(query, to: Self.phoneQueryPort) }
        try await waitUntil("这一秒里的 100 个查询都处理完") { run.stats.queriesReceived == 100 }
        XCTAssertEqual(run.stats.queriesAnswered, 32, "同一秒里只回 32 个")

        world.clock.advance(by: .milliseconds(999))
        try await flooder.socket.send(query, to: Self.phoneQueryPort)
        try await waitUntil("还在同一秒里的查询处理完") { run.stats.queriesReceived == 101 }
        XCTAssertEqual(run.stats.queriesAnswered, 32, "差 1 毫秒满一秒：仍然不回")

        world.clock.advance(by: .milliseconds(1))
        try await flooder.socket.send(query, to: Self.phoneQueryPort)
        try await waitUntil("新的一秒里的查询处理完") { run.stats.queriesReceived == 102 }
        XCTAssertEqual(run.stats.queriesAnswered, 33, "满一秒后照常回")

        await run.stop()
        await flooder.socket.close()
        try await waitUntil("提问方的接收流结束") { flooder.log.isFinished }
        XCTAssertEqual(flooder.log.elements.count, 33, "提问方收到的回信数与手机回出去的一致")
        XCTAssertTrue(flooder.log.elements.allSatisfy { $0.data == CarLifeDiscovery.readyPayload })
    }

    /// 灌进来的报文不是查询时不占回应额度：真查询照样得到回答。
    func testJunkDoesNotUseUpTheReplyBudget() async throws {
        let world = World()
        let run = try await world.start()
        let neighbour = try world.asker(at: Self.neighbour)
        let stranger = try world.asker(at: "10.0.0.5")
        for _ in 0..<200 {
            try await neighbour.socket.send(Data([1]), to: Self.phoneQueryPort)
            try await stranger.socket.send(query, to: Self.phoneQueryPort)
        }
        try await neighbour.socket.send(query, to: Self.phoneQueryPort)
        _ = try await neighbour.log.wait(count: 1, "真查询得到回答")
        try await waitUntil("401 个报都处理完") { run.stats.queriesReceived == 401 }
        XCTAssertEqual(run.stats.queriesAnswered, 1, "400 个不该回的一个都没回")
        await neighbour.socket.close()
        await stranger.socket.close()
        await run.stop()
    }
}
