import CastLinkPorts
import Foundation
import PortContracts
import PosixNetworking
import Simulation
import XCTest

/// 仿真：手机与车机两台主机接在同一个虚拟网段上。
private func simulated() -> DatagramContract.Setup {
    let network = InMemoryDatagramNetwork()
    return DatagramContract.Setup(
        near: network.host("192.168.43.1"), far: network.host("192.168.43.77"),
        nearAddress: "192.168.43.1", farAddress: "192.168.43.77", broadcastReachesFar: true)
}

/// 真套接字：同一台机器在回环口上自己发给自己，数据不出本机。
private func loopback() -> DatagramContract.Setup {
    let fabric = PosixDatagramFabric()
    #if os(Linux)
    // Linux 把 127.255.255.255 当作回环网段的广播地址：没开广播时拒发，开了就送到本机绑着该端口的套接字。
    return DatagramContract.Setup(
        near: fabric, far: fabric, nearAddress: "127.0.0.1", farAddress: "127.0.0.1",
        broadcastAddress: "127.255.255.255", broadcastReachesFar: true)
    #else
    // Apple 平台的回环口没有广播能力，广播只能发往全局广播地址——那一报会真的上局域网，测试不许往本机外发包。
    // 所以只验「没开广播时被拒」：那一报系统不放行，出不了本机；开了广播的那一报不发。
    return DatagramContract.Setup(
        near: fabric, far: fabric, nearAddress: "127.0.0.1", farAddress: "127.0.0.1",
        broadcastReachesFar: false, sendsPermittedBroadcast: false)
    #endif
}

/// 记下经它发成了的每一报：发的那个套接字开没开广播、发给谁。
private final class SendLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(allowBroadcast: Bool, to: DatagramEndpoint)] = []

    var sent: [(allowBroadcast: Bool, to: DatagramEndpoint)] { lock.withLock { entries } }

    func record(allowBroadcast: Bool, to destination: DatagramEndpoint) {
        lock.withLock { entries.append((allowBroadcast, destination)) }
    }
}

private struct RecordingFabric: DatagramFabric {
    let base: any DatagramFabric
    let log: SendLog

    func bind(port: UInt16, options: DatagramOptions) throws -> any DatagramSocket {
        let socket = try base.bind(port: port, options: options)
        return RecordingSocket(base: socket, allowBroadcast: options.allowBroadcast, log: log)
    }
}

private struct RecordingSocket: DatagramSocket {
    let base: any DatagramSocket
    let allowBroadcast: Bool
    let log: SendLog

    var localPort: UInt16 { base.localPort }
    var incoming: AsyncStream<DatagramPacket> { base.incoming }

    func send(_ data: Data, to destination: DatagramEndpoint) async throws {
        try await base.send(data, to: destination)
        log.record(allowBroadcast: allowBroadcast, to: destination)
    }

    func close() async { await base.close() }
}

/// 数据报端口的两个实现过同一套契约。
final class DatagramContractTests: XCTestCase {
    private func both(_ clause: (DatagramContract.Setup) async throws -> Void) async throws {
        try await clause(simulated())
        try await clause(loopback())
    }

    func testUnicastKeepsBoundariesAndSource() async throws {
        try await both(DatagramContract.unicastKeepsBoundariesAndSource)
    }

    func testReplyReachesTheSender() async throws {
        try await both(DatagramContract.replyReachesTheSender)
    }

    func testPortZeroGetsAnEphemeralPort() async throws {
        try await both(DatagramContract.portZeroGetsAnEphemeralPort)
    }

    func testBusyPortCannotBeBoundUntilClosed() async throws {
        try await both(DatagramContract.busyPortCannotBeBoundUntilClosed)
    }

    func testCloseIsFinalAndRepeatable() async throws {
        try await both(DatagramContract.closeIsFinalAndRepeatable)
    }

    func testSendingToNobodyIsHarmless() async throws {
        try await both(DatagramContract.sendingToNobodyIsHarmless)
    }

    func testRejectsInvalidDestination() async throws {
        try await both(DatagramContract.rejectsInvalidDestination)
    }

    func testBroadcastNeedsPermission() async throws {
        try await both(DatagramContract.broadcastNeedsPermission)
    }

    func testSocketsAreIndependent() async throws {
        try await both(DatagramContract.socketsAreIndependent)
    }

    func testClauseTableCoversEveryClause() async throws {
        XCTAssertEqual(DatagramContract.clauses.count, 9)
        for clause in DatagramContract.clauses {
            for (label, setup) in [("仿真", simulated()), ("回环口真套接字", loopback())] {
                do {
                    try await clause.run(setup)
                } catch {
                    XCTFail("\(label)：条款「\(clause.name)」：\(error)")
                }
            }
        }
    }

    // MARK: 在真机器上跑契约时不往本机外发包

    /// `sendsPermittedBroadcast: false`（Apple 平台真套接字用的配置）时，广播那一条一报都不真发：
    /// 没开广播的那一报被拒，开了广播的那一报不发。对照：默认配置下确实发了一报到广播地址。
    func testWithPermittedBroadcastOffTheBroadcastClauseSendsNothing() async throws {
        let network = InMemoryDatagramNetwork()
        func setup(log: SendLog, sends: Bool) -> DatagramContract.Setup {
            DatagramContract.Setup(
                near: RecordingFabric(base: network.host("192.168.43.1"), log: log),
                far: network.host("192.168.43.77"), nearAddress: "192.168.43.1", farAddress: "192.168.43.77",
                broadcastReachesFar: true, sendsPermittedBroadcast: sends)
        }

        let quiet = SendLog()
        try await DatagramContract.broadcastNeedsPermission(setup(log: quiet, sends: false))
        XCTAssertEqual(quiet.sent.map(\.to.host), [], "不许真发的时候，这一条不该有任何一报发出去")
        XCTAssertEqual(network.activeSocketCount, 0, "提前收场也要把套接字都关掉")

        let control = SendLog()
        try await DatagramContract.broadcastNeedsPermission(setup(log: control, sends: true))
        XCTAssertEqual(control.sent.map(\.to.host), ["255.255.255.255"])
        XCTAssertEqual(control.sent.map(\.allowBroadcast), [true])
    }

    /// 回环口真套接字这一套配置本身：Apple 平台上必须是「不真发」。
    func testTheRealSocketSetupNeverBroadcastsOntoTheNetwork() {
        let setup = loopback()
        #if os(Linux)
        XCTAssertEqual(setup.broadcastAddress, "127.255.255.255", "Linux 上广播留在回环网段里")
        #else
        XCTAssertFalse(setup.sendsPermittedBroadcast, "Apple 平台上发往 255.255.255.255 的广播会上局域网")
        #endif
    }

    // MARK: 仿真网络自己的行为

    func testBroadcastStaysInsideTheSendersSubnet() async throws {
        let network = InMemoryDatagramNetwork()
        let car = try network.host("192.168.43.77").bind(port: 7999, options: DatagramOptions())
        let stranger = try network.host("10.0.0.5").bind(port: 7999, options: DatagramOptions())
        let sender = try network.host("192.168.43.1").bind(
            port: 0, options: DatagramOptions(allowBroadcast: true))
        let atCar = StreamLog(car.incoming)
        let atStranger = StreamLog(stranger.incoming)

        try await sender.send(Data([1]), to: DatagramEndpoint(host: "255.255.255.255", port: 7999))
        try await sender.send(Data([2]), to: DatagramEndpoint(host: "192.168.43.255", port: 7999))
        let received = try await atCar.wait(count: 2, "全局广播与网段广播都到同网段的车机")
        XCTAssertEqual(received.map(\.data), [Data([1]), Data([2])])

        await stranger.close()
        try await waitUntil("别的网段那台的接收流结束") { atStranger.isFinished }
        XCTAssertEqual(atStranger.elements, [], "别的网段收不到")
        await car.close()
        await sender.close()
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    /// 网段大小决定哪个地址算广播：/28 网段里 .15 是广播地址，.255 只是别处的一台主机。
    func testDirectedBroadcastFollowsThePrefixLength() async throws {
        let network = InMemoryDatagramNetwork()
        let phone = network.host("192.168.43.1", prefixLength: 28)
        let near = try network.host("192.168.43.2", prefixLength: 28).bind(
            port: 7999, options: DatagramOptions())
        let far = try network.host("192.168.43.77", prefixLength: 28).bind(
            port: 7999, options: DatagramOptions())
        let sender = try phone.bind(port: 0, options: DatagramOptions(allowBroadcast: true))
        let atNear = StreamLog(near.incoming)
        let atFar = StreamLog(far.incoming)

        try await sender.send(Data([1]), to: DatagramEndpoint(host: "192.168.43.15", port: 7999))
        _ = try await atNear.wait(count: 1, "同一个 /28 里的主机收到网段广播")
        // .255 在这个网段里不是广播地址：按单播走，那台主机不存在，谁也收不到；不开广播也能发。
        let plain = try phone.bind(port: 0, options: DatagramOptions())
        try await plain.send(Data([2]), to: DatagramEndpoint(host: "192.168.43.255", port: 7999))

        await near.close()
        await far.close()
        try await waitUntil("两条接收流结束") { atNear.isFinished && atFar.isFinished }
        XCTAssertEqual(atNear.elements.map(\.data), [Data([1])])
        XCTAssertEqual(atFar.elements, [], "/28 之外的主机收不到这个网段的广播")
        await sender.close()
        await plain.close()
    }

    /// 和真实网络一样：自己也绑着广播的目的端口时，自己发的广播自己也收得到。
    func testBroadcasterBoundToTheSamePortHearsItself() async throws {
        let network = InMemoryDatagramNetwork()
        let socket = try network.host("192.168.43.1").bind(
            port: 8999, options: DatagramOptions(allowBroadcast: true))
        let heard = StreamLog(socket.incoming)
        try await socket.send(Data([5]), to: DatagramEndpoint(host: "255.255.255.255", port: 8999))
        let received = try await heard.wait(count: 1, "收到自己发的广播")
        XCTAssertEqual(received[0].from, DatagramEndpoint(host: "192.168.43.1", port: 8999))
        await socket.close()
    }

    /// 发给回环地址的报留在本机，对方看到的来源也是回环地址。
    func testLoopbackStaysOnTheHost() async throws {
        let network = InMemoryDatagramNetwork()
        let phone = network.host("192.168.43.1")
        let onPhone = try phone.bind(port: 9000, options: DatagramOptions())
        let onCar = try network.host("192.168.43.77").bind(port: 9000, options: DatagramOptions())
        let sender = try phone.bind(port: 0, options: DatagramOptions())
        let atPhone = StreamLog(onPhone.incoming)
        let atCar = StreamLog(onCar.incoming)

        try await sender.send(Data([1]), to: DatagramEndpoint(host: "127.0.0.1", port: 9000))
        let received = try await atPhone.wait(count: 1, "本机绑着该端口的套接字收到")
        XCTAssertEqual(received[0].from, DatagramEndpoint(host: "127.0.0.1", port: sender.localPort))
        await onCar.close()
        try await waitUntil("车机的接收流结束") { atCar.isFinished }
        XCTAssertEqual(atCar.elements, [], "别的主机收不到发给回环地址的报")
        await onPhone.close()
        await sender.close()
    }

    /// iOS 上没有组播权限时：广播发不出去，单播照常。
    func testDeniedBroadcastLeavesUnicastWorking() async throws {
        let network = InMemoryDatagramNetwork()
        let phone = network.host("192.168.43.1")
        network.denyBroadcast(from: "192.168.43.1")
        let car = try network.host("192.168.43.77").bind(port: 7999, options: DatagramOptions())
        let sender = try phone.bind(port: 0, options: DatagramOptions(allowBroadcast: true))
        let atCar = StreamLog(car.incoming)

        for destination in ["255.255.255.255", "192.168.43.255"] {
            do {
                try await sender.send(Data([1]), to: DatagramEndpoint(host: destination, port: 7999))
                XCTFail("发往 \(destination) 的广播应被拒")
            } catch let error as DatagramError {
                XCTAssertEqual(error, .permissionDenied)
            }
        }
        try await sender.send(Data([3]), to: DatagramEndpoint(host: "192.168.43.77", port: 7999))
        let received = try await atCar.wait(count: 1, "单播照常送达")
        XCTAssertEqual(received.map(\.data), [Data([3])], "被拒的广播一个也没到")
        XCTAssertEqual(received[0].from, DatagramEndpoint(host: "192.168.43.1", port: sender.localPort))
        await car.close()
        await sender.close()
    }

    func testHostsHaveSeparatePortSpacesAndReportTheirAddress() async throws {
        let network = InMemoryDatagramNetwork()
        let phone = network.host("192.168.43.1", prefixLength: 28, interfaceName: "bridge100")
        let car = network.host("192.168.43.2", prefixLength: 28)
        let onPhone = try phone.bind(port: 8999, options: DatagramOptions())
        let onCar = try car.bind(port: 8999, options: DatagramOptions())
        XCTAssertEqual(network.activeSocketCount, 2, "不同主机可以绑同一个端口号")
        XCTAssertEqual(
            phone.currentAddresses(),
            [LocalAddress(interfaceName: "bridge100", address: "192.168.43.1", prefixLength: 28)])
        XCTAssertEqual(
            car.currentAddresses(),
            [LocalAddress(interfaceName: "en0", address: "192.168.43.2", prefixLength: 28)])

        let atPhone = StreamLog(onPhone.incoming)
        let atCar = StreamLog(onCar.incoming)
        try await onPhone.send(Data([1]), to: DatagramEndpoint(host: "192.168.43.2", port: 8999))
        _ = try await atCar.wait(count: 1, "发给车机 8999 的报到车机")
        await onPhone.close()
        try await waitUntil("手机的接收流结束") { atPhone.isFinished }
        XCTAssertEqual(atPhone.elements, [], "同端口号的另一台主机收不到")
        await onCar.close()
        XCTAssertEqual(network.activeSocketCount, 0)
    }
}
