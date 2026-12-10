import CarLifeProtocol
import CarLifeSink
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// CarLife 的 UDP 发现接进 `CarLifeSink.connect` 之后的整条链路：
/// 手机发信标 / 答查询 → 车机反连 → 认证与协商 → 出画面。手机、车机、旁观者各是虚拟局域网上的一台主机。
final class CarLifeDiscoveryEndToEndTests: XCTestCase {
    private static let phone = "192.168.43.1"
    private static let carAddress = "192.168.43.77"
    private static let bystander = "192.168.43.78"

    /// 一张虚拟局域网 + 一张虚拟 TCP 网 + 一只可拨的钟。
    private struct World {
        let clock = VirtualClock()
        let tcp = InMemoryFabric()
        let lan = InMemoryDatagramNetwork()
        /// 手机这一头往诊断里记的每一笔。
        let notes = RecordingNotes()

        var phoneEnv: RuntimeEnv {
            let host = lan.host(CarLifeDiscoveryEndToEndTests.phone)
            return RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: tcp, datagrams: host,
                localAddresses: host, notes: notes)
        }

        func env(at address: String) -> RuntimeEnv {
            let host = lan.host(address)
            return RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: tcp, datagrams: host,
                localAddresses: host)
        }

        func sink(timeoutMilliseconds: UInt64 = 15_000) -> CarLifeSink {
            CarLifeSink(
                phoneHost: CarLifeDiscoveryEndToEndTests.phone,
                handshakeTimeoutNanos: timeoutMilliseconds * 1_000_000)
        }

        /// 旁观者：在 `address` 的 7999 上听，记下收到的每个信标。
        func beaconProbe(at address: String) throws -> (
            socket: any DatagramSocket, log: StreamLog<DatagramPacket>
        ) {
            let socket = try lan.host(address).bind(
                port: CarLifeDiscovery.beaconPort, options: DatagramOptions())
            return (socket, StreamLog(socket.incoming))
        }
    }

    private let auto = DiscoveredPeer(
        id: CarLifeSink.autoDiscoveryPeerID, name: "CarLife 车机", sinkID: SinkID("carlife"))

    private func explicit(_ host: String) -> DiscoveredPeer {
        DiscoveredPeer(id: "\(host):7999", name: "CarLife 车机", sinkID: SinkID("carlife"))
    }

    private let keyframe: Data = {
        let startCode = Data([0, 0, 0, 1])
        return startCode + Data([0x67, 0x42, 0x00, 0x1F]) + startCode + Data([0x68, 0xCE, 0x3C]) + startCode
            + Data([0x65, 0x88, 0x01])
    }()

    /// 等车机开始投屏（它开始收画面时会要一个关键帧），再送一帧关键帧，确认车机原样收到。
    private func assertPictureReaches(
        _ car: VirtualCarLifeCar, through session: any SinkSession, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let events = StreamLog(session.inputEvents)
        try await waitUntil("车机开始投屏（请求关键帧）", file: file, line: line) {
            events.elements.contains(.keyframeRequest)
        }
        try await session.send(
            .video(VideoFrame(codec: .h264, annexB: keyframe, ptsNanos: 0, keyframe: true)))
        try await waitUntil("车机收到画面", file: file, line: line) { await car.recorder.videoCount() >= 1 }
        let first = await car.recorder.frames.first
        guard case .video(let video) = first else { return XCTFail("车机收到的不是视频帧", file: file, line: line) }
        XCTAssertEqual(video.annexB, keyframe, "车机收到的画面与手机发的逐字节一致", file: file, line: line)
    }

    // MARK: 信标

    func testBeaconBringsTheCarBackAndThePictureFlows() async throws {
        let world = World()
        let car = VirtualCarLifeCar(frameTarget: 1)
        let search = car.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)
        XCTAssertTrue(search.isSearching)

        let session = try await world.sink().connect(to: auto, env: world.phoneEnv)
        XCTAssertEqual(session.negotiated.width, 1920)
        XCTAssertFalse(search.isSearching, "车机找到手机后不再听信标")
        try await assertPictureReaches(car, through: session)

        XCTAssertEqual(world.lan.activeSocketCount, 1, "连上之后手机只留着答查询的 8999")
        await session.teardown()
        XCTAssertEqual(world.lan.activeSocketCount, 0, "会话结束后一个 UDP 端口都不占")
    }

    /// 走 UDP 发现的那一遍，诊断里看得出发现是怎么过的：用的是哪一种、答查询的 8999 绑上没有，收场时信标
    /// 发了几个、几个没发出去、查询来了几次答了几次。真手机上没有广播权限时信标发不出去，就靠这几个数看出来。
    /// 记下的东西里没有任何地址。
    func testTheDiagnosticsSayHowDiscoveryWent() async throws {
        let world = World()
        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)
        let session = try await world.sink().connect(to: auto, env: world.phoneEnv)
        try await assertPictureReaches(car, through: session)
        await session.teardown()

        let field = DiagnosticNote.Field.init
        XCTAssertEqual(
            world.notes.notes(about: "carlife.discovery").map(\.fields),
            [[field("mode", "udp"), field("answersQueries", "1")]])
        let summaries = world.notes.notes(about: "carlife.summary")
        XCTAssertEqual(summaries.count, 1)
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertGreaterThanOrEqual(summary["beaconRounds"].flatMap(Int.init) ?? -1, 1)
        XCTAssertGreaterThanOrEqual(summary["beaconsSent"].flatMap(Int.init) ?? -1, 1)
        XCTAssertEqual(summary["beaconsFailed"], "0")
        XCTAssertNotNil(summary["queries"].flatMap(Int.init))
        XCTAssertNotNil(summary["answered"].flatMap(Int.init))
        for note in world.notes.notes where note.topic.hasPrefix("carlife.") {
            for item in note.fields {
                XCTAssertFalse(item.value.contains("192.168"), "\(note.topic) \(item.name)=\(item.value)")
            }
        }
    }

    /// 车机比手机晚到：第一轮信标没人理，2 秒后的下一轮把它带回来。
    func testCarThatShowsUpLaterIsFoundByTheNextRound() async throws {
        let world = World()
        let probe = try world.beaconProbe(at: Self.bystander)
        let connecting = Task { [auto] in
            try await world.sink(timeoutMilliseconds: 20_000).connect(to: auto, env: world.phoneEnv)
        }
        _ = try await probe.log.wait(count: 3, "第一轮信标（全局广播、网段广播、单播各一个）")
        // 钟上这时挂着三个：下一轮信标、握手时限、会话的定时检查（心跳与定期刷新合用）。
        try await waitUntil("下一轮信标已排期") { world.clock.pendingCount == 3 }

        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)
        world.clock.advance(by: .milliseconds(1_999))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(probe.log.elements.count, 3, "不到 2 秒不发第二轮")
        world.clock.advance(by: .milliseconds(1))

        let session = try await connecting.value
        _ = try await probe.log.wait(count: 4, "第二轮发出去了")
        try await assertPictureReaches(car, through: session)
        await probe.socket.close()
        await session.teardown()
    }

    func testBeaconsStopOnceTheCarIsConnected() async throws {
        let world = World()
        let probe = try world.beaconProbe(at: Self.bystander)
        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)
        let session = try await world.sink().connect(to: auto, env: world.phoneEnv)

        // connect 返回时信标已经停了（正发着的那一轮也收了尾）：之后拨多久的钟都不会再有。
        // 先等一小会儿再看：要是没停，正发着的那一轮这时早已发完并排好了下一轮。
        try await Task.sleep(nanoseconds: 30_000_000)
        // 等到只剩一只，不是看一眼：会话重排自己的定时检查时先挂新的、再撤旧的，中间有一瞬钟上是两只；车机的
        // 「开始投屏」晚 30 毫秒到的话，重排正好撞上这里（把包垫慢了反复跑时 90 遍里能撞到 1 遍）。信标要是没停，它的下一轮
        // 一直挂在钟上，这里等不到，照样红。
        let clock = world.clock
        try await waitUntil("连上之后没有待发的信标：钟上只剩会话自己的定时检查") { clock.pendingCount == 1 }
        XCTAssertEqual(world.lan.activeSocketCount, 2, "发信标的端口已放掉：只剩手机的 8999 和旁观者")
        world.clock.advance(by: .seconds(60))
        try await Task.sleep(nanoseconds: 30_000_000)
        // 这一分钟里没有画面可发：会话靠心跳告诉车机手机还在。
        //
        // 等的时候接着一点一点拨钟，不指望上面那一下。会话的定时检查是「定时器到点 → 另起任务去查」两步；
        // 车机的「开始投屏」要是正好落在这两步之间（车机的包晚 30 毫秒到手机就撞得上，把包垫慢了反复跑时 15 遍能红
        // 4 遍），它重排的那只定时器把到点的这一次顶掉了，而新排的那一只在「现在」之后 1 纳秒——钟不再拨
        // 它就永远不响，心跳也就永远不发（`CarLifeSinkSession.armKeepAlive` / `keepAliveTick`）。真钟自己
        // 会走，产品没有这回事。
        // 边等边拨用封了顶的拨法：机器再忙、看得再多眼，钟也只再走 10 秒（上面那一下已经走了 60 秒）。
        let steps = clock.steps(of: .milliseconds(100), upTo: .seconds(10))
        try await waitUntil("车机收到心跳") {
            steps.next()
            return car.heartbeatsReceived >= 1
        }
        await probe.socket.close()
        try await waitUntil("旁观者的接收流结束") { probe.log.isFinished }
        let seen = probe.log.elements.count
        XCTAssertGreaterThanOrEqual(seen, 1)
        XCTAssertLessThanOrEqual(seen, 3, "车机第一轮就连上了：旁观者前后至多收到一轮的三个")

        await session.teardown()
    }

    /// iOS 开发版可能没有组播权限：广播发不出去，逐个地址的单播照样把车机找出来。
    func testWithoutBroadcastPermissionTheUnicastSweepStillFindsTheCar() async throws {
        let world = World()
        world.lan.denyBroadcast(from: Self.phone)
        let probe = try world.beaconProbe(at: Self.bystander)
        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)

        let session = try await world.sink().connect(to: auto, env: world.phoneEnv)
        try await assertPictureReaches(car, through: session)

        await probe.socket.close()
        try await waitUntil("旁观者的接收流结束") { probe.log.isFinished }
        XCTAssertLessThanOrEqual(probe.log.elements.count, 1, "旁观者至多收到发给它的那个单播，两个广播都没发出去")
        await session.teardown()
    }

    /// 大网段上没有广播权限、车机又晚到：第二轮只有广播（发不出去），第三轮（第 4 秒）的逐个地址把它找到。
    func testLateCarWithoutBroadcastIsFoundByTheNextSweep() async throws {
        let world = World()
        world.lan.denyBroadcast(from: Self.phone)
        let probe = try world.beaconProbe(at: Self.bystander)
        let connecting = Task { [auto] in
            try await world.sink(timeoutMilliseconds: 20_000).connect(to: auto, env: world.phoneEnv)
        }
        _ = try await probe.log.wait(count: 1, "第一轮：逐个地址发到了旁观者")
        // 钟上这时挂着三个：下一轮信标、握手时限、会话的定时检查。
        try await waitUntil("第二轮已排期") { world.clock.pendingCount == 3 }

        let car = VirtualCarLifeCar(frameTarget: 1)
        let search = car.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)
        world.clock.advance(by: .seconds(2))
        // 定时器一触发就从钟里拿掉了（这 2 秒里信标和会话的定时检查各触发一次）；重新变回 3 个，
        // 说明第二轮已经发完并排好了第三轮，会话的定时检查也排好了下一次。
        try await waitUntil("第二轮发完、第三轮已排期") { world.clock.pendingCount == 3 }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(search.isSearching, "第二轮只有广播，发不出去：车机还没被找到")

        world.clock.advance(by: .seconds(2))
        let session = try await connecting.value
        try await assertPictureReaches(car, through: session)
        await probe.socket.close()
        try await waitUntil("旁观者的接收流结束") { probe.log.isFinished }
        XCTAssertLessThanOrEqual(probe.log.elements.count, 2, "旁观者只在第一、第三轮各收到至多一个单播")
        await session.teardown()
    }

    /// 个人热点的网段是 /28：只扫 13 个地址，车机在里面。
    func testHotspotSizedNetworkIsSweptToo() async throws {
        let clock = VirtualClock()
        let tcp = InMemoryFabric()
        let lan = InMemoryDatagramNetwork()
        lan.denyBroadcast(from: "172.20.10.1")
        let phone = lan.host("172.20.10.1", prefixLength: 28, interfaceName: "bridge100")
        let carHost = lan.host("172.20.10.5", prefixLength: 28)
        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(
            env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: tcp, datagrams: carHost),
            discovery: .listensForBeacon)

        let session = try await CarLifeSink(phoneHost: "172.20.10.1").connect(
            to: auto,
            env: RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: tcp, datagrams: phone,
                localAddresses: phone))
        try await assertPictureReaches(car, through: session)
        await session.teardown()
        XCTAssertEqual(lan.activeSocketCount, 0)
    }

    func testExplicitAddressGetsTheOnlyBeacons() async throws {
        let world = World()
        let probe = try world.beaconProbe(at: Self.bystander)
        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)

        let session = try await world.sink().connect(to: explicit(Self.carAddress), env: world.phoneEnv)
        try await assertPictureReaches(car, through: session)

        await probe.socket.close()
        try await waitUntil("旁观者的接收流结束") { probe.log.isFinished }
        XCTAssertEqual(probe.log.elements, [], "指定了车机地址：不广播、不扫别的地址")
        await session.teardown()
    }

    // MARK: 查询

    /// 有的车机不听信标，改为向手机的 8999 发查询；手机回「准备好了」，车机才反连。
    func testCarThatAsksIsToldThePhoneIsReady() async throws {
        let world = World()
        let car = VirtualCarLifeCar(frameTarget: 1)
        let search = car.start(env: world.env(at: Self.carAddress), discovery: .sendsQuery(to: Self.phone))
        // 假车机是「先记数、再发」，数到 1 不等于这一问已经落了空。多等一样：它把下一问排上了钟——那是发完之后
        // 才做的事。不等的话，头一问偶尔会赶上手机刚听起来，车机当场连上来，下面的「钟上四个」就永远凑不齐了。
        try await waitUntil("车机发出第一次查询（这时手机还没开始听，没人回），下一次已排上钟") {
            search.queriesSent == 1 && world.clock.pendingCount == 1
        }

        let connecting = Task { [auto] in
            try await world.sink(timeoutMilliseconds: 20_000).connect(to: auto, env: world.phoneEnv)
        }
        try await waitUntil("手机开始听 8999、车机的下一次查询已排期") {
            // 钟上四个：车机的下一次查询、手机的下一轮信标、握手时限、会话的定时检查。
            world.lan.activeSocketCount == 3 && world.clock.pendingCount == 4
        }
        world.clock.advance(by: .seconds(1))
        let session = try await connecting.value
        XCTAssertEqual(search.queriesSent, 2, "第二次查询得到了回答")
        try await assertPictureReaches(car, through: session)
        await session.teardown()
        XCTAssertEqual(world.lan.activeSocketCount, 0)
    }

    func testCarThatAsksByBroadcastIsAnsweredToo() async throws {
        let world = World()
        let connecting = Task { [auto] in
            try await world.sink(timeoutMilliseconds: 20_000).connect(to: auto, env: world.phoneEnv)
        }
        try await waitUntil("手机开始听 8999") { world.lan.activeSocketCount == 2 }

        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(env: world.env(at: Self.carAddress), discovery: .sendsQuery(to: "255.255.255.255"))
        let session = try await connecting.value
        try await assertPictureReaches(car, through: session)
        await session.teardown()
    }

    // MARK: 收尾与重来

    func testNoCarMeansATimeoutAndEverythingIsReleased() async throws {
        let world = World()
        let connecting = Task { [auto] in
            try await world.sink(timeoutMilliseconds: 80).connect(to: auto, env: world.phoneEnv)
        }
        // 握手时限按运行环境的时间源计：钟上三个都排上了（下一轮信标、握手时限、会话的定时检查），再拨过时限。
        try await waitUntil("手机在等车机") { world.clock.pendingCount == 3 }
        world.clock.advance(by: .milliseconds(79))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(world.lan.activeSocketCount, 2, "差 1 毫秒到时限：还在等")
        world.clock.advance(by: .milliseconds(1))
        do {
            _ = try await connecting.value
            XCTFail("没有车机，应当超时")
        } catch let error as ProtocolError {
            guard case .timedOut = error else { return XCTFail("应是超时，实际 \(error)") }
        }
        XCTAssertEqual(world.lan.activeSocketCount, 0, "两个 UDP 端口都放掉了")
        XCTAssertEqual(world.clock.pendingCount, 0, "没有还在排期的信标")
        for port in CarLifeSink.channelPorts {
            let listener = try world.tcp.listen(on: TransportEndpoint("\(Self.phone):\(port)"))
            await listener.close()
        }
        world.clock.advance(by: .seconds(10))
        XCTAssertEqual(world.lan.activeSocketCount, 0, "之后也不会再冒出来")
    }

    func testAfterTeardownTheNextConnectFindsTheCarAgain() async throws {
        let world = World()
        let sink = world.sink()
        for attempt in 1...3 {
            let car = VirtualCarLifeCar(frameTarget: 1)
            car.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)
            let session = try await sink.connect(to: auto, env: world.phoneEnv)
            try await assertPictureReaches(car, through: session)
            await session.teardown()
            XCTAssertEqual(world.lan.activeSocketCount, 0, "第 \(attempt) 次：会话结束后端口都放掉了")
        }
    }

    /// 8999 被别的 App 占着：回答不了查询，信标照常把车机带回来。
    func testQueryPortTakenByAnotherAppLeavesTheBeaconWorking() async throws {
        let world = World()
        let otherApp = try world.lan.host(Self.phone).bind(
            port: CarLifeDiscovery.queryPort, options: DatagramOptions())
        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)

        let session = try await world.sink().connect(to: auto, env: world.phoneEnv)
        try await assertPictureReaches(car, through: session)
        await session.teardown()
        XCTAssertEqual(world.lan.activeSocketCount, 1, "只剩别的 App 那一个")
        await otherApp.close()
    }

    /// 车机掉线之后再连：新一轮信标把（重新开始听的）车机再找回来，画面接着走。
    func testAfterTheCarDropsTheNextConnectFindsItAgain() async throws {
        let world = World()
        // 第一台「车机」协商完就断开；断开后同一地址上换一台正常的继续听信标。
        let dropping = VirtualCarLifeCar(frameTarget: 1, disconnectAfterNegotiation: true)
        dropping.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)

        let sink = world.sink()
        let first = try await sink.connect(to: auto, env: world.phoneEnv)
        let frame = MediaFrame.video(VideoFrame(codec: .h264, annexB: keyframe, ptsNanos: 0, keyframe: true))
        try await waitUntil("车机掉线后 send 抛错") {
            do {
                try await first.send(frame)
                return false
            } catch {
                return true
            }
        }
        await first.teardown()
        XCTAssertEqual(world.lan.activeSocketCount, 0)

        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(env: world.env(at: Self.carAddress), discovery: .listensForBeacon)
        let second = try await sink.connect(to: auto, env: world.phoneEnv)
        try await assertPictureReaches(car, through: second)
        await second.teardown()
    }
}
