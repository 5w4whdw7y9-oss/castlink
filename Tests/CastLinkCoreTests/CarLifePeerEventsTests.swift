import CarLifeProtocol
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CarLifeSink
@testable import Simulation

/// 设备列表里的 CarLife 条目（`CarLifeSink.peerEvents`）：固定的「自动查找」，加上按地址列出的、
/// 正在向手机发查询的车机。手机、车机是虚拟局域网上的主机，钟是可拨的。
final class CarLifePeerEventsTests: XCTestCase {
    private static let phone = "192.168.43.1"
    private static let car = "192.168.43.77"
    private static let otherCar = "192.168.43.80"
    private static let phoneQueryPort = DatagramEndpoint(host: phone, port: CarLifeDiscovery.queryPort)

    private struct World {
        let clock = VirtualClock()
        let tcp = InMemoryFabric()
        let lan = InMemoryDatagramNetwork()

        var phoneEnv: RuntimeEnv { env(at: CarLifePeerEventsTests.phone) }

        func env(at address: String) -> RuntimeEnv {
            let host = lan.host(address)
            return RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: tcp, datagrams: host,
                localAddresses: host)
        }

        func sink(car: String? = nil) -> CarLifeSink {
            if let car {
                return CarLifeSink(
                    carDiscovery: TransportEndpoint("\(car):7999"), phoneHost: CarLifePeerEventsTests.phone)
            }
            return CarLifeSink(phoneHost: CarLifePeerEventsTests.phone)
        }

        /// 一台只会发查询的「车机」：`ask()` 发一次，`replies` 是它收到的回信。
        func asker(at address: String) throws -> (
            socket: any DatagramSocket, replies: StreamLog<DatagramPacket>
        ) {
            let socket = try lan.host(address).bind(port: 0, options: DatagramOptions(allowBroadcast: true))
            return (socket, StreamLog(socket.incoming))
        }
    }

    private let query = VirtualCarLifeCar.queryPayload
    private let auto = DiscoveredPeer(
        id: CarLifeSink.autoDiscoveryPeerID, name: "CarLife（自动查找车机）", sinkID: SinkID("carlife"))

    private func listed(_ host: String) -> DiscoveredPeer {
        DiscoveredPeer(id: "\(host):7999", name: "CarLife 车机 \(host)", sinkID: SinkID("carlife"))
    }

    /// 等手机开始听 8999（浏览已经就位），之后发的查询才不会落空。
    private func waitUntilListening(_ world: World, sockets: Int = 1) async throws {
        try await waitUntil("手机开始听 8999") { world.lan.activeSocketCount >= sockets }
    }

    /// 等列表把到期的闹钟重新定好。车机「列出来」在前、重定闹钟在后；钟在这两步之间被拨走的话，
    /// 那只闹钟就照拨之前读的时刻算出时长、从拨之后的时刻挂起，到期晚了一截（只有虚拟钟有这回事）。
    /// `mark` 是发那一次查询之前读的 `clock.scheduledCount`；名单里最早到期的那台还剩 `lasting`。
    private func expiryRearmed(
        _ world: World, since mark: Int, lasting: TimeSpan = .seconds(10), _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let armed = await world.clock.newTimer(since: mark, lasting: lasting)
        XCTAssertTrue(
            armed,
            "\(what)：到期的闹钟没重定；挂过 \(world.clock.scheduledCount - mark) 只，钟上 \(world.clock.pendingDelays)",
            file: file, line: line)
    }

    // MARK: 固定条目

    func testAutomaticSearchEntryIsAlwaysListedFirst() async throws {
        let world = World()
        let events = StreamLog(world.sink().peerEvents(env: world.phoneEnv))
        let first = try await events.wait(count: 1, "固定条目")
        XCTAssertEqual(first, [.appeared(auto)])
        XCTAssertFalse(events.isFinished, "之后继续听有没有车机在找手机")
        events.cancel()
        try await waitUntil("停止浏览后放掉 8999") { world.lan.activeSocketCount == 0 }
    }

    func testCarGivenAtConstructionIsListedToo() async throws {
        let world = World()
        let events = StreamLog(world.sink(car: Self.car).peerEvents(env: world.phoneEnv))
        let fixed = try await events.wait(count: 2, "两条固定条目")
        XCTAssertEqual(fixed, [.appeared(auto), .appeared(listed(Self.car))])
        events.cancel()
    }

    func testWithoutADatagramPortOnlyTheConfiguredPeerIsListed() async throws {
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
        let events = StreamLog(CarLifeSink().peerEvents(env: env))
        try await waitUntil("一次性的发现结束") { events.isFinished }
        XCTAssertEqual(
            events.elements,
            [.appeared(DiscoveredPeer(id: "carlife-car:7999", name: "CarLife 车机", sinkID: SinkID("carlife")))]
        )
        XCTAssertNil(events.error)
    }

    // MARK: 按地址列出的车机

    func testCarThatAsksIsListedByItsAddressAndOnlyOnce() async throws {
        let world = World()
        let events = StreamLog(world.sink().peerEvents(env: world.phoneEnv))
        try await waitUntilListening(world)
        let car = try world.asker(at: Self.car)

        for _ in 0..<5 { try await car.socket.send(query, to: Self.phoneQueryPort) }
        let other = try world.asker(at: Self.otherCar)
        try await other.socket.send(query, to: Self.phoneQueryPort)
        // 第二台车机的出现排在第一台的 5 次查询之后：它到了，前面 5 次就都处理完了。
        let seen = try await events.wait(count: 3, "两台车机都列出来")
        XCTAssertEqual(
            seen, [.appeared(auto), .appeared(listed(Self.car)), .appeared(listed(Self.otherCar))])
        XCTAssertEqual(events.elements.count, 3, "同一台问 5 次只列一次")

        events.cancel()
        await car.socket.close()
        await other.socket.close()
    }

    func testBroadcastQueryIsListedToo() async throws {
        let world = World()
        let events = StreamLog(world.sink().peerEvents(env: world.phoneEnv))
        try await waitUntilListening(world)
        let car = try world.asker(at: Self.car)
        try await car.socket.send(query, to: DatagramEndpoint(host: "255.255.255.255", port: 8999))
        let seen = try await events.wait(count: 2, "广播来的查询也算")
        XCTAssertEqual(seen[1], .appeared(listed(Self.car)))
        events.cancel()
        await car.socket.close()
    }

    func testCarIsDroppedTenSecondsAfterItsLastQueryAndListedAgainWhenItReturns() async throws {
        let world = World()
        let events = StreamLog(world.sink().peerEvents(env: world.phoneEnv))
        try await waitUntilListening(world)
        let car = try world.asker(at: Self.car)
        let other = try world.asker(at: Self.otherCar)

        var mark = world.clock.scheduledCount
        try await car.socket.send(query, to: Self.phoneQueryPort)
        _ = try await events.wait(count: 2, "车机列出来")
        await expiryRearmed(world, since: mark, "第一次问")

        // 6 秒时又问了一次：到期顺延到 16 秒。这一次没有事件可等，等的是它重定的那只闹钟。
        world.clock.advance(by: .seconds(6))
        mark = world.clock.scheduledCount
        try await car.socket.send(query, to: Self.phoneQueryPort)
        await expiryRearmed(world, since: mark, "6 秒时又问")
        // 同一刻另一台车机第一次问：两台都是 16 秒到期。
        mark = world.clock.scheduledCount
        try await other.socket.send(query, to: Self.phoneQueryPort)
        let both = try await events.wait(count: 3, "另一台也列出来")
        XCTAssertEqual(both[2], .appeared(listed(Self.otherCar)))
        await expiryRearmed(world, since: mark, "另一台第一次问")

        world.clock.advance(by: .milliseconds(9_999))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(events.elements.count, 3, "最后一次查询之后不到 10 秒：两台都还在列表里")
        world.clock.advance(by: .milliseconds(1))
        let afterExpiry = try await events.wait(count: 5, "满 10 秒没再问：从列表里拿掉")
        XCTAssertEqual(
            Array(afterExpiry[3...]),
            [.disappeared(id: "\(Self.car):7999"), .disappeared(id: "\(Self.otherCar):7999")])
        try await waitUntil("名单空了就不留闹钟") { world.clock.pendingCount == 0 }

        try await car.socket.send(query, to: Self.phoneQueryPort)
        let back = try await events.wait(count: 6, "车机回来了：重新列出")
        XCTAssertEqual(back[5], .appeared(listed(Self.car)))
        events.cancel()
        await car.socket.close()
        await other.socket.close()
    }

    func testOnlyTheSilentCarIsDropped() async throws {
        let world = World()
        let events = StreamLog(world.sink().peerEvents(env: world.phoneEnv))
        try await waitUntilListening(world)
        let quiet = try world.asker(at: Self.car)
        let chatty = try world.asker(at: Self.otherCar)

        try await quiet.socket.send(query, to: Self.phoneQueryPort)
        try await chatty.socket.send(query, to: Self.phoneQueryPort)
        _ = try await events.wait(count: 3, "两台都列出来")
        // 每 4 秒：一直在问的那台再问一次；紧跟着一台新来的问一次，它一列出来就说明前一个报处理过了。
        for step in 1...3 {
            world.clock.advance(by: .seconds(4))
            try await chatty.socket.send(query, to: Self.phoneQueryPort)
            let marker = try world.asker(at: "192.168.43.\(200 + step)")
            let markerListed = PeerEvent.appeared(listed("192.168.43.\(200 + step)"))
            try await marker.socket.send(query, to: Self.phoneQueryPort)
            try await waitUntil("第 \(step) 步的报都处理完") { events.elements.contains(markerListed) }
            await marker.socket.close()
        }
        // 过了 12 秒：没再问的那台 10 秒时到期；一直在问的那台还在。
        try await waitUntil("没再问的那台被拿掉") {
            events.elements.contains(.disappeared(id: "\(Self.car):7999"))
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(
            events.elements.contains(.disappeared(id: "\(Self.otherCar):7999")), "一直在问的那台没有被拿掉")
        events.cancel()
        await quiet.socket.close()
        await chatty.socket.close()
    }

    func testPacketsThatAreNotLocalQueriesListNothing() async throws {
        let world = World()
        let events = StreamLog(world.sink().peerEvents(env: world.phoneEnv))
        try await waitUntilListening(world)
        let stranger = try world.lan.host("10.0.0.5").bind(port: 0, options: DatagramOptions())
        let neighbour = try world.asker(at: Self.otherCar)
        let car = try world.asker(at: Self.car)

        try await stranger.send(query, to: Self.phoneQueryPort)  // 别的网段
        try await neighbour.socket.send(Data([1]), to: Self.phoneQueryPort)  // 不是查询
        try await neighbour.socket.send(CarLifeDiscovery.readyPayload, to: Self.phoneQueryPort)  // 另一台手机的回信
        try await car.socket.send(query, to: Self.phoneQueryPort)  // 真的查询，排在最后
        let seen = try await events.wait(count: 2, "真的查询列出来")
        XCTAssertEqual(seen[1], .appeared(listed(Self.car)), "排在它前面的三个都没有列出任何东西")
        XCTAssertEqual(events.elements.count, 2)
        events.cancel()
        await stranger.close()
        await neighbour.socket.close()
        await car.socket.close()
    }

    /// 构造时指定的那台车机已经有固定条目：它发查询时不重复列，也不会因为不再问而被拿掉。
    func testConfiguredCarIsNeitherDuplicatedNorDropped() async throws {
        let world = World()
        let events = StreamLog(world.sink(car: Self.car).peerEvents(env: world.phoneEnv))
        try await waitUntilListening(world)
        let configured = try world.asker(at: Self.car)
        let other = try world.asker(at: Self.otherCar)

        try await configured.socket.send(query, to: Self.phoneQueryPort)
        try await other.socket.send(query, to: Self.phoneQueryPort)
        let seen = try await events.wait(count: 3, "另一台列出来")
        XCTAssertEqual(
            seen, [.appeared(auto), .appeared(listed(Self.car)), .appeared(listed(Self.otherCar))])

        try await waitUntil("到期的闹钟已定") { world.clock.pendingCount == 1 }
        world.clock.advance(by: .seconds(10))
        let after = try await events.wait(count: 4, "另一台到期")
        XCTAssertEqual(after[3], .disappeared(id: "\(Self.otherCar):7999"))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(events.elements.count, 4, "指定的那台没有被拿掉")
        events.cancel()
        await configured.socket.close()
        await other.socket.close()
    }

    // MARK: 只听不回；与连接合用 8999

    /// 只是在列设备时不回「准备好了」：七条通道还没在听，回了车机只会连个空。
    func testBrowsingAloneNeverAnswersAQuery() async throws {
        let world = World()
        let events = StreamLog(world.sink().peerEvents(env: world.phoneEnv))
        try await waitUntilListening(world)
        let car = try world.asker(at: Self.car)
        try await car.socket.send(query, to: Self.phoneQueryPort)
        _ = try await events.wait(count: 2, "车机列出来（查询已经处理过）")

        events.cancel()
        try await waitUntil("停止浏览后放掉 8999") { world.lan.activeSocketCount == 1 }
        await car.socket.close()
        try await waitUntil("车机的接收流结束") { car.replies.isFinished }
        XCTAssertEqual(car.replies.elements, [], "浏览期间一个回信都没有")
    }

    /// 从列表里点一台正在问的车机：连接开始后它的查询得到回答，车机反连，画面走通。设备列表一直开着。
    func testPickingAListedCarConnectsToItWhileTheListStaysOpen() async throws {
        let world = World()
        let sink = world.sink()
        let events = StreamLog(sink.peerEvents(env: world.phoneEnv))
        try await waitUntilListening(world)

        let car = VirtualCarLifeCar(frameTarget: 1)
        let search = car.start(env: world.env(at: Self.car), discovery: .sendsQuery(to: Self.phone))
        let seen = try await events.wait(count: 2, "车机列出来")
        guard case .appeared(let peer) = seen[1] else { return XCTFail("应是车机出现") }
        XCTAssertEqual(peer, listed(Self.car))
        XCTAssertTrue(search.isSearching, "只是列出来，没有回它：车机还在找")

        let connecting = Task { try await sink.connect(to: peer, env: world.phoneEnv) }
        // 连接的发现就位之后，车机下一次查询得到回答。五个定时器都排上才算就位：
        // 车机的下一次查询、列表的到期闹钟、连接的下一轮信标（它排上时，答查询的那一半早已接好），
        // 再加会话自己的两个：握手时限、定时检查（心跳与定期刷新合用）。
        try await waitUntil("连接的发现就位") { world.clock.pendingCount == 5 }
        XCTAssertEqual(world.lan.activeSocketCount, 3, "手机的 8999（合用）与信标口，加车机的一个")
        world.clock.advance(by: .seconds(1))
        let session = try await connecting.value
        XCTAssertFalse(search.isSearching)

        let inputs = StreamLog(session.inputEvents)
        try await waitUntil("车机开始投屏") { inputs.elements.contains(.keyframeRequest) }
        let startCode = Data([0, 0, 0, 1])
        let keyframe =
            startCode + Data([0x67, 0x42, 0x00, 0x1F]) + startCode + Data([0x68, 0xCE, 0x3C]) + startCode
            + Data([0x65, 0x88, 0x01])
        try await session.send(
            .video(VideoFrame(codec: .h264, annexB: keyframe, ptsNanos: 0, keyframe: true)))
        try await waitUntil("车机收到画面") { await car.recorder.videoCount() >= 1 }

        XCTAssertEqual(world.lan.activeSocketCount, 1, "8999 一个端口，列表与会话合用")
        await session.teardown()
        XCTAssertEqual(world.lan.activeSocketCount, 1, "会话结束，列表还开着：8999 不放")
        XCTAssertFalse(events.isFinished)
        events.cancel()
        try await waitUntil("列表也关了：8999 放掉") { world.lan.activeSocketCount == 0 }
    }

    /// 会话先开、列表后开、会话先结束：列表照常工作，最后都关了端口才放。
    func testListOpenedDuringASessionKeepsWorkingAfterTheSessionEnds() async throws {
        let world = World()
        let sink = world.sink()
        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(env: world.env(at: Self.car), discovery: .listensForBeacon)
        let session = try await sink.connect(
            to: DiscoveredPeer(id: CarLifeSink.autoDiscoveryPeerID, name: "", sinkID: SinkID("carlife")),
            env: world.phoneEnv)
        XCTAssertEqual(world.lan.activeSocketCount, 1)

        let events = StreamLog(sink.peerEvents(env: world.phoneEnv))
        _ = try await events.wait(count: 1, "固定条目")
        // 固定条目是开列表那一下就给的，列表接上 8999 在它之后。会话已经占着这个端口，
        // 套接字数分不出列表接没接上，看使用者数。
        try await waitUntil("列表也接上了 8999") { sink.queryPort.memberCount == 2 }
        await session.teardown()
        XCTAssertEqual(world.lan.activeSocketCount, 1, "列表还在用 8999")

        let other = try world.asker(at: Self.otherCar)
        try await other.socket.send(query, to: Self.phoneQueryPort)
        let seen = try await events.wait(count: 2, "会话结束后来的查询照常列出")
        XCTAssertEqual(seen[1], .appeared(listed(Self.otherCar)))
        await other.socket.close()
        events.cancel()
        try await waitUntil("都关了：8999 放掉") { world.lan.activeSocketCount == 0 }
        XCTAssertEqual(world.clock.pendingCount, 0, "不留闹钟")
    }

    /// 按分辨率上限缩小的那个副本（控制器拿它去连）与原来的（控制器拿它列设备）合用同一个 8999。
    func testResolutionLimitedCopySharesTheQueryPortWithTheOriginal() async throws {
        let world = World()
        let sink = world.sink()
        let events = StreamLog(sink.peerEvents(env: world.phoneEnv))
        try await waitUntilListening(world)

        let car = VirtualCarLifeCar(frameTarget: 1)
        car.start(env: world.env(at: Self.car), discovery: .listensForBeacon)
        let limited = sink.limitingResolution(maxWidth: 1280, maxHeight: 720)
        let session = try await limited.connect(to: auto, env: world.phoneEnv)
        XCTAssertEqual(session.negotiated.width, 1280)
        XCTAssertEqual(world.lan.activeSocketCount, 1, "列表与会话仍然只占一个 8999")

        // 会话那一半确实接在这个端口上：这时来的查询得到回答（只开着列表时是不回的）。
        let asker = try world.asker(at: Self.otherCar)
        try await asker.socket.send(query, to: Self.phoneQueryPort)
        let replies = try await asker.replies.wait(count: 1, "会话期间的查询得到回答")
        XCTAssertEqual(replies[0].data, CarLifeDiscovery.readyPayload)
        await asker.socket.close()

        await session.teardown()
        events.cancel()
        try await waitUntil("都关了：8999 放掉") { world.lan.activeSocketCount == 0 }
    }

    // MARK: 收尾

    func testStoppingTheListReleasesThePortAndTheTimer() async throws {
        let world = World()
        let sink = world.sink()
        for round in 0..<20 {
            let events = StreamLog(sink.peerEvents(env: world.phoneEnv))
            try await waitUntilListening(world)
            let car = try world.asker(at: Self.car)
            try await car.socket.send(query, to: Self.phoneQueryPort)
            _ = try await events.wait(count: 2, "第 \(round) 轮：车机列出来")
            try await waitUntil("到期的闹钟已定") { world.clock.pendingCount == 1 }
            await car.socket.close()
            events.cancel()
            try await waitUntil("第 \(round) 轮：端口与闹钟都放掉") {
                world.lan.activeSocketCount == 0 && world.clock.pendingCount == 0
            }
        }
    }

    /// 8999 被别的 App 占着：固定条目照常给，然后结束（列不出主动查询的车机）。
    func testQueryPortTakenByAnotherAppLeavesTheFixedEntries() async throws {
        let world = World()
        let otherApp = try world.lan.host(Self.phone).bind(port: 8999, options: DatagramOptions())
        let events = StreamLog(world.sink(car: Self.car).peerEvents(env: world.phoneEnv))
        try await waitUntil("浏览结束") { events.isFinished }
        XCTAssertEqual(events.elements, [.appeared(auto), .appeared(listed(Self.car))])
        XCTAssertNil(events.error)
        XCTAssertEqual(world.lan.activeSocketCount, 1, "只有别的 App 那一个")
        await otherApp.close()
    }
}
