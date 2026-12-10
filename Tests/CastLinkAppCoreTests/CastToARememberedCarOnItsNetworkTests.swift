import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 点一台用过的车机（首页那张清单里的一行、「连接车机热点并投屏」），它此刻没在网络上报到：
///
/// - 名下没存着热点、**手机就在它上次出画面的那个网段上**（多半正连着它的热点）：照记着的端点直接连它，和点
///   清单里它那一行是同一条路——不带凭据试着请手机来连一次，3 秒里手机没来再经蓝牙向车机要。原先只会经蓝牙
///   要，蓝牙里听不到就没有路，而手机明明在它的网上。
/// - 名下没存着、手机不在它的网段上：照旧经蓝牙向车机要。
/// - 名下存着：照旧带着存着的去连（那条路自己就是先在手机此刻的网上找它）。
///
/// 接收端是卡得住的那一个：它从发现里下线之后口照样连得上——正是「宣告没到、口开着」的样子。
final class CastToARememberedCarOnItsNetworkTests: XCTestCase {
    private static let car = DiscoveredPeer(
        id: "192.168.43.1:10930", name: "车机", sinkID: HeldSink.sinkID, identity: "HU-CAR")
    private static let onTheCarsNetwork = LocalAddress(
        interfaceName: "en0", address: "192.168.43.65", prefixLength: 24)
    private static let atHome = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
    private static let hotspot = CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12")

    /// 用例说了算的那几样：这条路归不归热点那一套管、名下存没存着；控制器造过哪几个内容源、叫没叫「经蓝牙向
    /// 车机要」记着。
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var applying = false
        private var saved: CarWiFiCredentials?
        private var made: [SourceRequest] = []
        private var asked = 0

        func setApplies(_ value: Bool) { lock.withLock { applying = value } }
        func setSaved(_ value: CarWiFiCredentials?) { lock.withLock { saved = value } }
        var applies: Bool { lock.withLock { applying } }
        var savedHotspot: CarWiFiCredentials? { lock.withLock { saved } }
        var requests: [SourceRequest] { lock.withLock { made } }
        var asks: Int { lock.withLock { asked } }
        func add(_ request: SourceRequest) { lock.withLock { made.append(request) } }
        func askCar() { lock.withLock { asked += 1 } }
    }

    private struct Rig {
        let world = World(picturesLater: true)
        let sink = HeldSink(announcing: CastToARememberedCarOnItsNetworkTests.car)
        let script = Script()
        let addresses = VirtualLocalAddresses([CastToARememberedCarOnItsNetworkTests.onTheCarsNetwork])
        let controller: CastController
        let key = ReceiverInterfaceSize.key(for: CastToARememberedCarOnItsNetworkTests.car)

        init() {
            let (captures, script) = (world.captures, script)
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink],
                sources: [
                    SourceOption(
                        id: TestScreenSource.sourceID,
                        makeFor: { request in
                            script.add(request)
                            return captures.makeSource()
                        })
                ],
                store: world.store, localAddresses: addresses)
            environment.allowsBluetoothCast = true
            environment.carListProtocols = [HeldSink.sinkID]
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in script.applies }, hasSavedHotspot: { _ in script.savedHotspot != nil },
                askCar: { script.askCar() }, savedHotspot: { _ in script.savedHotspot })
            controller = CastController(environment)
        }

        var joins: [String] {
            world.notes.notes(about: "cast.join").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        var probes: [String] {
            world.notes.notes(about: "cast.probe").map { note in
                note.fields.filter { $0.name != "n" }.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }
        var ends: [String?] { world.notes.notes(about: "cast.end").map { $0["reason"] } }

        func entry() async -> CarEntry? { await controller.snapshot.cars.first { $0.id == key } }

        /// 这台车以前投成过（记进了用过的车机，端点记着），用户停的；之后它不在网络上报到了，口照样开着。
        /// 手机一直连着它的热点。从这里起这条路归热点那一套管，名下没存着热点。
        func usedTheCarOnceAndItNoLongerAnnounces() async throws {
            let (controller, world) = (self.controller, self.world)
            await controller.startDiscovery()
            try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(0)
            try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
            await controller.stopCasting()
            sink.goOffline()
            try await waitUntil("车机不在列表里了") { await controller.snapshot.receivers.rows.isEmpty }
            script.setApplies(true)
        }

        /// 第 `cast` 次投屏的内容源（这一台的画面格式记着：不等接收端连上它就先起）。
        func source(ofCast cast: Int) async throws -> TestScreenSource {
            let world = self.world
            try await waitUntil("第 \(cast) 次投屏的内容源起来了") {
                world.captures.count == cast && world.captures.latestSource?.isStarted == true
            }
            return try XCTUnwrap(world.captures.latestSource)
        }
    }

    /// 两个入口（清单里按车机开投、「连接车机热点并投屏」）都一样：照记着的端点直接连，不带凭据试投；手机连
    /// 进来了照平常出画面，这一次挂在清单里它那一行上；没去找蓝牙。
    func testWithNothingSavedAndThePhoneOnItsNetworkTheCarIsDialledAtItsRememberedEndpoint() async throws {
        for entrance in ["cast(toCar:)", "castToLastReceiverJoiningItsHotspot"] {
            let rig = Rig()
            try await rig.usedTheCarOnceAndItNoLongerAnnounces()
            let before = await rig.entry()
            XCTAssertEqual(before?.found, [], "\(entrance)：前提——没在网络上报到")
            XCTAssertEqual(before?.phoneIsOnItsNetwork, true, "\(entrance)：前提——手机在它的网段上")
            let connectsBefore = rig.sink.connectsBegun

            if entrance == "cast(toCar:)" {
                await rig.controller.cast(toCar: rig.key)
            } else {
                await rig.controller.castToLastReceiverJoiningItsHotspot()
            }
            XCTAssertEqual(rig.joins, ["state=direct"], entrance)
            let source = try await rig.source(ofCast: 2)
            XCTAssertEqual(rig.script.requests.last?.probesWithoutCredentials, true, "\(entrance)：不带凭据的试投")
            XCTAssertEqual(rig.script.requests.last?.receiverKey, rig.key, "\(entrance)：照这台车机名下配的造内容源")
            XCTAssertEqual(rig.starts, ["user", "user"], entrance)
            let casting = await rig.controller.snapshot
            XCTAssertEqual(casting.session?.peer.id, Self.car.id, "\(entrance)：连的是记着的那个端点")
            XCTAssertEqual(casting.session?.peer.identity, "HU-CAR", entrance)

            source.report(SourceActivity(hasAskedPhone: true))
            try await waitUntil("\(entrance)：请手机来连的那一句发出去了") {
                rig.probes == ["state=asked limitMs=3000"]
            }
            source.report(SourceActivity(phoneHasConnected: true, hasAskedPhone: true))
            try await rig.world.emitFrame(1)
            try await waitUntil("\(entrance)：出画面了") { isStreaming(await rig.controller.snapshot) }
            XCTAssertEqual(rig.sink.connectsBegun, connectsBefore + 1, entrance)
            XCTAssertEqual(rig.script.asks, 0, "\(entrance)：没去找蓝牙")
            let entry = await rig.entry()
            XCTAssertEqual(entry?.activity, .session(.presentNetwork), "\(entrance)：挂在清单里它那一行上")
            await rig.controller.stopCasting()
        }
    }

    /// 直接连的那一遍，3 秒里手机没来连：和点清单里一行的试投一样，这一次收场、接着经蓝牙向车机要。
    func testWhenThePhoneDoesNotAnswerTheDirectAttemptTheCarIsAskedOverBluetooth() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndItNoLongerAnnounces()
        rig.sink.holdConnects()
        await rig.controller.cast(toCar: rig.key)
        let source = try await rig.source(ofCast: 2)
        let mark = rig.world.clock.scheduledCount
        source.report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("开始掐 3 秒") { rig.probes == ["state=asked limitMs=3000"] }
        let armed = await rig.world.clock.newTimer(since: mark, lasting: CastController.probeLimit)
        XCTAssertTrue(armed)
        XCTAssertEqual(rig.script.asks, 0)
        rig.world.clock.advance(by: CastController.probeLimit)
        try await waitUntil("到点：经蓝牙向车机要") { rig.script.asks == 1 }
        XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=ask_car")
        let ended = await rig.controller.snapshot
        XCTAssertNil(ended.session)
        XCTAssertEqual(ended.lastFailure?.reason, .phoneDidNotConnect)
        rig.sink.releaseConnects()
    }

    /// 记着的端点上的口连不上（车机在、投屏应用没开）：照平常以「无法访问车机」收场——手机就在它的网段上，
    /// 不说「未找到车机」。
    func testWhenTheRememberedEndpointRefusesTheCastEndsAsUnreachable() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndItNoLongerAnnounces()
        rig.sink.failEveryConnect(TransportError.refused)
        await rig.controller.cast(toCar: rig.key)
        try await waitUntil("这一次没成") { rig.ends.count == 2 }
        XCTAssertEqual(rig.joins, ["state=direct"])
        XCTAssertEqual(rig.ends.last, "receiverUnreachable")
        let ended = await rig.controller.snapshot
        XCTAssertEqual(ended.lastFailure?.reason, .receiverUnreachable)
        XCTAssertEqual(ended.failedPeer?.identity, "HU-CAR")
        await rig.controller.stopCasting()
    }

    /// 手机不在它的网段上（在家）：照旧经蓝牙向车机要，不去连记着的端点。
    func testWithThePhoneOnAnotherNetworkTheCarIsStillAskedOverBluetooth() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndItNoLongerAnnounces()
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        let before = await rig.entry()
        XCTAssertEqual(before?.phoneIsOnItsNetwork, false, "前提")
        let connectsBefore = rig.sink.connectsBegun

        await rig.controller.cast(toCar: rig.key)
        XCTAssertEqual(rig.joins, ["state=ask_car"])
        XCTAssertEqual(rig.script.asks, 1)
        XCTAssertEqual(rig.sink.connectsBegun, connectsBefore, "没去连")
        XCTAssertEqual(rig.script.requests.count, 1, "没另造内容源")
    }

    /// 点的那一下才连上它的热点（界面上那一句还是照上一份地址说的）：照此刻的地址算，直接连。
    func testTheAddressesAreReadAfreshAtTheTap() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndItNoLongerAnnounces()
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.addresses.set([Self.onTheCarsNetwork])

        await rig.controller.cast(toCar: rig.key)
        XCTAssertEqual(rig.joins, ["state=direct"])
        XCTAssertEqual(rig.script.asks, 0)
        await rig.controller.stopCasting()
    }

    /// 名下存着热点的不走这一手：照旧带着存着的去连（那条路自己就是先在手机此刻的网上找它）。
    func testWithAHotspotSavedTheTapStillJoinsWithIt() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndItNoLongerAnnounces()
        rig.script.setSaved(Self.hotspot)

        await rig.controller.cast(toCar: rig.key)
        XCTAssertEqual(rig.joins, ["state=saved"])
        XCTAssertEqual(rig.script.requests.last?.wifiForThisCast, Self.hotspot, "带着存着的那一组")
        await rig.controller.stopCasting()
    }
}
