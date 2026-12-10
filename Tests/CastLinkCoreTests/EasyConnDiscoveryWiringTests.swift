import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

private let easyConnType = ServiceType("_EasyConn._tcp")
private let carID = ServiceInstanceID(name: "EasyConn", type: easyConnType)

/// 真车广播的样子：实例名恒为 "EasyConn"，SRV 端口是服务端口，邀请端口写在 TXT 的 port 里。
private func carInstance(address: String, txt: [String: String]? = nil, srvPort: UInt16 = 49850)
    -> ServiceInstance
{
    ServiceInstance(
        id: carID, addresses: [address], port: srvPort,
        txt: txt ?? ["ec_name": "宽屏车机", "huid": "HU-0001", "huname": "HU", "port": "10930"])
}

/// 亿连 Sink 的发现接到服务发现端口上。
final class EasyConnDiscoveryWiringTests: XCTestCase {
    private let sinkID = EasyConnReverseSink().id

    // MARK: 服务实例 → 接收端

    func testPeerUsesInvitePortFromTXTAndCarIdentity() throws {
        let peer = try XCTUnwrap(
            EasyConnReverseSink.peer(from: carInstance(address: "192.168.43.77"), sinkID: sinkID))
        XCTAssertEqual(peer.id, "192.168.43.77:10930", "邀请端口取 TXT 的 port，不是 SRV 端口 49850")
        XCTAssertEqual(peer.name, "宽屏车机")
        XCTAssertEqual(peer.identity, "HU-0001")
        XCTAssertEqual(peer.sinkID, sinkID)
    }

    func testPeerFallsBackToServicePortThenDefault() throws {
        let noTXTPort = carInstance(address: "192.168.43.77", txt: ["huid": "HU-0001"], srvPort: 10940)
        XCTAssertEqual(
            try XCTUnwrap(EasyConnReverseSink.peer(from: noTXTPort, sinkID: sinkID)).id, "192.168.43.77:10940"
        )
        let badTXTPort = carInstance(address: "192.168.43.77", txt: ["port": "70000"], srvPort: 10941)
        XCTAssertEqual(
            try XCTUnwrap(EasyConnReverseSink.peer(from: badTXTPort, sinkID: sinkID)).id,
            "192.168.43.77:10941")
        let nothing = carInstance(address: "192.168.43.77", txt: [:], srvPort: 0)
        XCTAssertEqual(
            try XCTUnwrap(EasyConnReverseSink.peer(from: nothing, sinkID: sinkID)).id, "192.168.43.77:10930",
            "都没有就用默认邀请端口")
    }

    func testPeerNameFallsBackButIdentityDoesNot() throws {
        let onlyHuname = carInstance(address: "10.0.0.5", txt: ["huname": "HU"])
        let named = try XCTUnwrap(EasyConnReverseSink.peer(from: onlyHuname, sinkID: sinkID))
        XCTAssertEqual(named.name, "HU")
        XCTAssertNil(named.identity, "没有 huid 就不给身份：实例名每台车都一样，不能拿来认车")

        let bare = try XCTUnwrap(
            EasyConnReverseSink.peer(from: carInstance(address: "10.0.0.5", txt: [:]), sinkID: sinkID))
        XCTAssertEqual(bare.name, "EasyConn")
        XCTAssertNil(bare.identity)
    }

    /// 车机的邀请监听只开在 IPv4 上：有 IPv4 就用它，没有 IPv4 的实例连不了，不算接收端。
    func testPeerUsesOnlyIPv4Addresses() throws {
        let dual = ServiceInstance(
            id: carID, addresses: ["fe80::1c2%en0", "192.168.43.77"], port: 10930, txt: ["port": "10930"])
        XCTAssertEqual(
            try XCTUnwrap(EasyConnReverseSink.peer(from: dual, sinkID: sinkID)).id, "192.168.43.77:10930")
        let v6Only = ServiceInstance(id: carID, addresses: ["fe80::1c2%en0", "::1"], port: 10930)
        XCTAssertNil(EasyConnReverseSink.peer(from: v6Only, sinkID: sinkID))
        XCTAssertNil(
            EasyConnReverseSink.peer(
                from: ServiceInstance(id: carID, addresses: [], port: 10930), sinkID: sinkID))
    }

    /// 照实抓的宣告的样子，值都换成了占位：系统解析出地址时用解析出的地址，
    /// 显示名取 `ec_name`，身份取 `huid`。
    func testPeerFromAnAnnouncementShapedLikeARealHeadUnit() throws {
        let sample: [String: String] = [
            "flavor": "1", "huname": "HeadUnit-0001", "port": "10930", "ip": "192.168.232.2",
            "channel": "10001",
            "packagename": "com.example.receiver", "huid": "0123456789abcdef0123456789abcdef",
            "ec_name": "宽屏车机",
        ]
        let resolved = ServiceInstance(id: carID, addresses: ["192.168.232.2"], port: 10930, txt: sample)
        let peer = try XCTUnwrap(EasyConnReverseSink.peer(from: resolved, sinkID: sinkID))
        XCTAssertEqual(peer.id, "192.168.232.2:10930")
        XCTAssertEqual(peer.name, "宽屏车机")
        XCTAssertEqual(peer.identity, "0123456789abcdef0123456789abcdef")

        // 解析出来的地址和车机自己报的不一样（车机有两块网卡）：以解析出来的为准，它是这条链路上够得着的那个。
        let otherLink = ServiceInstance(id: carID, addresses: ["192.168.200.2"], port: 10930, txt: sample)
        XCTAssertEqual(
            try XCTUnwrap(EasyConnReverseSink.peer(from: otherLink, sinkID: sinkID)).id, "192.168.200.2:10930"
        )
    }

    /// 解析出来的地址里没有 IPv4：用车机写在 TXT 里的 `ip` 兜底；`ip` 也没有或者不像地址，才算连不了。
    func testPeerFallsBackToTheAddressInTXT() throws {
        let txt = ["ip": "192.168.232.2", "port": "10930", "huid": "HU-1"]
        let unresolved = ServiceInstance(id: carID, addresses: [], port: 10930, txt: txt)
        XCTAssertEqual(
            try XCTUnwrap(EasyConnReverseSink.peer(from: unresolved, sinkID: sinkID)).id,
            "192.168.232.2:10930")
        let v6Only = ServiceInstance(id: carID, addresses: ["fe80::1c2%en0"], port: 10930, txt: txt)
        XCTAssertEqual(
            try XCTUnwrap(EasyConnReverseSink.peer(from: v6Only, sinkID: sinkID)).id, "192.168.232.2:10930")
        let nonsense = ServiceInstance(
            id: carID, addresses: [], port: 10930, txt: ["ip": "/192-168-232-2.local", "port": "10930"])
        XCTAssertNil(EasyConnReverseSink.peer(from: nonsense, sinkID: sinkID))
    }

    /// 两台没有 huid 的车机实例名相同、地址不同：是两个接收端，谁也不冒充谁。
    func testTwoCarsWithoutHuidStayDistinct() throws {
        var translator = PeerEventTranslator {
            EasyConnReverseSink.peer(from: $0, sinkID: SinkID("easyconn.reverse"))
        }
        let first = ServiceInstance(
            id: ServiceInstanceID(name: "EasyConn", type: easyConnType), addresses: ["192.168.43.77"],
            port: 10930)
        let second = ServiceInstance(
            id: ServiceInstanceID(name: "EasyConn (2)", type: easyConnType), addresses: ["192.168.43.78"],
            port: 10930)
        guard case .appeared(let one)? = translator.handle(.appeared(first)).first,
            case .appeared(let two)? = translator.handle(.appeared(second)).first
        else { return XCTFail("两台车都应出现") }
        XCTAssertNotEqual(one.id, two.id)
        XCTAssertNil(one.identity)
        XCTAssertNil(two.identity)
    }

    // MARK: 持续发现

    private func environment(_ directory: InMemoryServiceDirectory?) -> (RuntimeEnv, InMemoryFabric) {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, serviceBrowser: directory)
        return (env, fabric)
    }

    /// 没有服务浏览时照旧：报构造时给定的邀请端点，然后结束。
    func testWithoutBrowserFallsBackToTheConfiguredEndpoint() async throws {
        let (env, _) = environment(nil)
        let sink = EasyConnReverseSink(carInvite: TransportEndpoint("10.0.2.2:10930"))
        let log = StreamLog(sink.peerEvents(env: env))
        try await waitUntil("报完写死的端点后流结束") { log.isFinished }
        XCTAssertNil(log.error)
        let events = log.elements
        XCTAssertEqual(
            events, [.appeared(DiscoveredPeer(id: "10.0.2.2:10930", name: "亿连车机", sinkID: sink.id))])
    }

    func testCarComingOnlineMovingAndGoingOffline() async throws {
        let directory = InMemoryServiceDirectory()
        let (env, _) = environment(directory)
        let sink = EasyConnReverseSink()
        let log = StreamLog(sink.peerEvents(env: env))

        directory.publish(carInstance(address: "192.168.43.77"))
        let online = try await log.wait(count: 1, "车机上线")
        XCTAssertEqual(
            online,
            [
                .appeared(
                    DiscoveredPeer(
                        id: "192.168.43.77:10930", name: "宽屏车机", sinkID: sink.id, identity: "HU-0001"))
            ])

        // 热点重启后车机拿到新地址：旧端点消失、新端点出现，身份没变。
        directory.publish(carInstance(address: "192.168.43.91"))
        let moved = try await log.wait(count: 3, "车机换地址")
        XCTAssertEqual(
            Array(moved.dropFirst()),
            [
                .disappeared(id: "192.168.43.77:10930"),
                .appeared(
                    DiscoveredPeer(
                        id: "192.168.43.91:10930", name: "宽屏车机", sinkID: sink.id, identity: "HU-0001")),
            ])

        directory.withdraw(carID)
        let offline = try await log.wait(count: 4, "车机下线")
        XCTAssertEqual(offline.last, .disappeared(id: "192.168.43.91:10930"))

        log.cancel()
        try await waitUntil("停止发现后浏览随之停止") { directory.activeBrowseCount == 0 }
    }

    /// 找车机记两笔：开始找，和每台车机找到的那一刻（从开始找算起过了多久）。同一台只是换了名字不再记；
    /// 下线之后又上线，再记一笔。
    func testLookingForCarsAndFindingThemAreNoted() async throws {
        let (directory, clock, notes) = (InMemoryServiceDirectory(), VirtualClock(), RecordingNotes())
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), serviceBrowser: directory,
            notes: notes)
        let log = StreamLog(EasyConnReverseSink().peerEvents(env: env))
        try await waitUntil("开始找了") { notes.notes(about: "easyconn.discovery.started").count == 1 }
        XCTAssertEqual(notes.notes(about: "easyconn.discovery.started").first?["probing"], "off")
        func heard() -> [String] {
            notes.notes(about: "easyconn.discovery.heard").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        clock.advance(by: .seconds(52))
        directory.publish(carInstance(address: "172.20.10.10"))
        _ = try await log.wait(count: 1, "车机上线")
        XCTAssertEqual(heard(), ["peer=172.20.10.10:10930 origin=announced afterMs=52000 before=-"])

        // 同一台换了显示名：是「更新」，不再记。
        directory.publish(
            carInstance(address: "172.20.10.10", txt: ["ec_name": "新名", "huid": "HU-0001", "port": "10930"]))
        let renamed = try await log.wait(count: 2, "车机换了名字")
        guard case .updated = renamed[1] else { return XCTFail("应是 updated，实际 \(renamed)") }
        XCTAssertEqual(heard().count, 1)

        // 下线 8 秒后又上线：再记一笔。
        directory.withdraw(carID)
        _ = try await log.wait(count: 3, "车机下线")
        clock.advance(by: .seconds(8))
        directory.publish(carInstance(address: "172.20.10.10"))
        _ = try await log.wait(count: 4, "车机又上线")
        XCTAssertEqual(
            heard(),
            [
                "peer=172.20.10.10:10930 origin=announced afterMs=52000 before=-",
                "peer=172.20.10.10:10930 origin=announced afterMs=60000 before=-",
            ])
        log.cancel()
        try await waitUntil("停止发现后浏览随之停止") { directory.activeBrowseCount == 0 }
    }

    func testOnlyEasyConnServicesAreReported() async throws {
        let directory = InMemoryServiceDirectory()
        let (env, _) = environment(directory)
        directory.publish(
            ServiceInstance(
                id: ServiceInstanceID(name: "客厅大屏", type: ServiceType("_airplay._tcp")),
                addresses: ["192.168.43.50"], port: 7000))
        let log = StreamLog(EasyConnReverseSink().peerEvents(env: env))
        directory.publish(carInstance(address: "192.168.43.77"))
        let events = try await log.wait(count: 1, "车机上线")
        guard case .appeared(let peer) = events[0] else { return XCTFail("应是 appeared，实际 \(events)") }
        XCTAssertEqual(peer.id, "192.168.43.77:10930", "别的服务类型不是亿连车机")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(log.elements.count, 1)
    }

    func testPermissionDenialSurfacesAsAnError() async throws {
        let directory = InMemoryServiceDirectory()
        directory.denyPermission()
        let (env, _) = environment(directory)
        let log = StreamLog(EasyConnReverseSink().peerEvents(env: env))
        try await waitUntil("没有本地网络权限时流结束") { log.isFinished }
        XCTAssertEqual(log.error as? ServiceDiscoveryError, .permissionDenied)
        XCTAssertEqual(log.elements, [], "不应有事件")
    }

    /// 端到端：车机在网络上广播自己 → 发现 → 用发现到的端点连上 → 出画面 → 车机下线有事件。
    /// 车机的邀请口开在一个只有靠发现才知道的地址上，Sink 构造时写死的默认端点连不到它。
    func testDiscoveredCarCanBeConnectedAndStreamedTo() async throws {
        let directory = InMemoryServiceDirectory()
        let (env, _) = environment(directory)
        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint("192.168.43.77:10930"), width: 1908, height: 672, pullCount: 2,
            enforceFirstFrameCheck: true)
        car.start(env: env)
        directory.publish(carInstance(address: "192.168.43.77"))

        let sink = EasyConnReverseSink()
        let log = StreamLog(sink.peerEvents(env: env))
        let online = try await log.wait(count: 1, "车机上线")
        guard case .appeared(let peer) = online[0] else { return XCTFail("应是 appeared，实际 \(online)") }

        let session = try await sink.connect(to: peer, env: env)
        let format = session.negotiated
        XCTAssertEqual(format.width, 1904)
        try await session.send(
            .video(
                VideoFrame(
                    codec: .h264,
                    annexB: SyntheticH264.keyframe(displayWidth: format.width, displayHeight: format.height),
                    ptsNanos: 0, keyframe: true)))
        try await session.send(
            .video(
                VideoFrame(
                    codec: .h264, annexB: Data([0, 0, 0, 1, 0x41, 0x9A, 0x01]), ptsNanos: 1, keyframe: false))
        )
        try await waitUntil("车机上屏 2 帧") { await car.recorder.videoCount() == 2 }
        await session.teardown()

        directory.withdraw(carID)
        let offline = try await log.wait(count: 2, "车机下线")
        XCTAssertEqual(offline.last, .disappeared(id: peer.id))
    }
}
