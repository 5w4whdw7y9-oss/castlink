import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 正等着一台车机重新出现（没连成之后改好热点、点了保存接着重试，它这时不在清单里：`castWhenListed`）的时候
/// 把它删了：等着的那一项跟着收。不收的话它一出现照「等到了」开投——投的是一台刚删掉的车机；等到了点还留在
/// 首页上的那一项也一样，删了车机不该还摆着。
final class DeleteCarWhileItIsAwaitedTests: XCTestCase {
    private struct Rig: Sendable {
        let world = World()
        let sink = HeldSink()
        let wifi = InMemoryCarWiFiStore()
        let controller: CastController
        let key = ReceiverInterfaceSize.key(for: HeldSink.peer)

        /// - Parameter lastUsed: 这台是上次用的那一台。它的自动连接关着：这里看的是「等着的那一台出现就开投」
        ///   那一路，不是自动连。（都要赶在造控制器之前写进存储：控制器起来时读一遍。）
        init(lastUsed: Bool) {
            if lastUsed {
                ReceiverMemory(store: world.store).remember(HeldSink.peer)
                CarAutoConnectStore(store: world.store).set(false, for: key)
            }
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
            environment.carWiFi = wifi
            controller = CastController(environment)
        }

        /// 找到过这台车机，之后它下线了（填错热点的那一次把手机踢下了它的网络，它跟着从清单里没了）。
        func theCarWasListedAndWentOffline() async throws {
            let controller = self.controller
            await controller.startDiscovery()
            try await waitUntil("车机出现在清单里") { await controller.snapshot.receivers.rows.count == 1 }
            sink.goOffline()
            try await waitUntil("车机下线了") { await controller.snapshot.receivers.rows.isEmpty }
        }

        var awaits: [String?] { world.notes.notes(about: "cast.await").map { $0["status"] } }
        var starts: Int { world.notes.notes(about: "cast.start").count }
    }

    /// 上次用的那一台，正等着它出现时删了它：当场不等了；它随后出现，不开投。
    func testDeletingTheLastUsedCarWhileItIsAwaitedStopsWaitingForIt() async throws {
        let rig = Rig(lastUsed: true)
        await rig.wifi.save(networkName: "Car-AP", password: "password123", for: rig.key)
        try await rig.theCarWasListedAndWentOffline()

        await rig.controller.castWhenListed(HeldSink.peer)
        let waiting = await rig.controller.snapshot
        XCTAssertEqual(waiting.awaitedReceiver?.state, .waiting, "前提：正等着它出现")

        let deleted = await rig.controller.deleteCar(receiverKey: rig.key)
        XCTAssertTrue(deleted)
        let after = await rig.controller.snapshot
        XCTAssertNil(after.awaitedReceiver, "删掉的就是等着的那一台：不等了")
        XCTAssertEqual(rig.awaits, ["waiting", "cancelled"])

        // 它随后出现了。等着的那一台要不要开投，是在它进清单的那一步里当场定的：清单里有它了，就已经定过了。
        rig.sink.holdConnects()
        defer { rig.sink.releaseConnects() }
        rig.sink.comeOnline()
        let controller = rig.controller
        try await waitUntil("它又在清单里了") { await controller.snapshot.receivers.rows.count == 1 }
        XCTAssertEqual(rig.starts, 0, "删掉的车机再出现，不因为先前等着它就投起来")
        XCTAssertEqual(rig.sink.connectsBegun, 0)
        let listed = await rig.controller.snapshot
        XCTAssertNil(listed.session)
        XCTAssertEqual(listed.receivers.rows.first?.isLastUsed, false, "再出现算没用过的车机")
    }

    /// 不是上次用的那一台（名下只存着热点），等它等到了点、首页上留着「没等到」的那一项时删了它：那一项拿掉。
    func testDeletingACarAfterTheWaitForItTimedOutClearsWhatTheHomeStillShows() async throws {
        let rig = Rig(lastUsed: false)
        await rig.wifi.save(networkName: "Car-AP", password: "password123", for: rig.key)
        try await rig.theCarWasListedAndWentOffline()

        await rig.controller.castWhenListed(HeldSink.peer)
        rig.world.clock.advance(by: CastController.receiverReappearLimit)
        let controller = rig.controller
        try await waitUntil("等到了点") { await controller.snapshot.awaitedReceiver?.state == .timedOut }

        let deleted = await rig.controller.deleteCar(receiverKey: rig.key)
        XCTAssertTrue(deleted)
        let after = await rig.controller.snapshot
        XCTAssertNil(after.awaitedReceiver, "删掉的车机不该还留着「没等到它」那一项")
        XCTAssertEqual(rig.awaits, ["waiting", "timed_out"], "等到了点的那一项只是拿掉，不另记一笔")
    }
}
