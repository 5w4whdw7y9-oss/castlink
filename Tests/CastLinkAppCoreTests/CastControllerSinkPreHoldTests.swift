import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

private let changingNetworks = SourceActivity(isReconnectingWiFi: true)
private let changedNetworks = SourceActivity(isReconnectingWiFi: false, hasReconnectedWiFi: true)

/// 内容源明知这一遍一起来就要让手机换一次网（`ProjectionSource.holdsSinkUntilWiFiReady`：换了车 / 换了
/// Wi‑Fi 之后的头一遍）：先起它之前就让接收端歇着，等它说换完了再去连。
/// 不这样的话两头同时起步，连车机连到一半网被掐断——首连收掉重来，实车头一条会话那 5 秒冷连白走一遍
/// （那一层见 `CastControllerSinkRestTests.testAWiFiReconnectInTheMiddleOfASlowFirstConnect…`）。
final class CastControllerSinkPreHoldTests: XCTestCase {
    private struct Rig: Sendable {
        let world = World(picturesLater: true)
        let sink: HeldSink
        let controller: CastController

        init(wantsGoodbye: Bool = true) {
            sink = HeldSink(wantsGoodbyeBeforeLinkLoss: wantsGoodbye)
            controller = CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store))
        }

        /// 先投成一次、停掉：这台接收端记着画面格式了，下一次内容源会先起。
        func castOnceAndStop() async throws {
            await controller.startDiscovery()
            let (controller, world) = (self.controller, self.world)
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(0)
            try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
            await controller.stopCasting()
            XCTAssertEqual(sink.connectsBegun, 1, "前提")
        }

        func castAgain() async throws {
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        }

        func phase() async -> SessionPhase? { await controller.snapshot.session?.phase }

        func isWaiting() async -> Bool {
            if case .waitingForLink? = await phase() { return true }
            return false
        }

        func preHolds() -> Int { world.notes.notes(about: "cast.sink.prehold").count }
    }

    /// 内容源还没起来（停在 `start` 的门口，什么都还没报）接收端就已经歇着了：不去连。内容源起来、说正在换网，
    /// 3 秒后说换完了：这才去连，连一回就成。不报失败、不算重连，首连没有被收掉过。
    func testTheReceiverWaitsFromBeforeTheSourceBeginsUntilItHasChangedNetworks() async throws {
        let rig = Rig()
        let (controller, sink, world, notes) = (rig.controller, rig.sink, rig.world, rig.world.notes)
        try await rig.castOnceAndStop()

        world.captures.planNextStart(
            .init(holdsSink: true, waitsAtTheDoor: true, saysAtStart: changingNetworks))
        try await rig.castAgain()
        try await waitUntil("内容源先起了，停在门口；接收端歇着") {
            guard world.captures.count == 2, world.captures.latestSource?.isWaitingAtTheDoor == true else {
                return false
            }
            return await rig.isWaiting()
        }
        XCTAssertEqual(rig.preHolds(), 1)
        XCTAssertEqual(sink.connectsBegun, 1, "内容源还一个字没报，接收端已经不去连了")
        let source = try XCTUnwrap(world.captures.latestSource)

        source.letStartProceed()
        try await waitUntil("内容源起来了，说正在换网") {
            guard source.isStarted else { return false }
            return await controller.snapshot.session?.sourceActivity == changingNetworks
        }
        world.clock.advance(by: .seconds(3))
        XCTAssertEqual(sink.connectsBegun, 1, "换网的 3 秒里不去连")

        source.report(changedNetworks)
        try await waitUntil("换完了：去连，连上了") { sink.connects == 2 }
        try await world.emitFrame(0)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure, "不报失败")
        XCTAssertEqual(snapshot.session?.reconnects, 0, "不算重连")
        XCTAssertEqual(sink.connectsBegun, 2, "这一次投屏只连了一回")
        XCTAssertEqual(world.captures.count, 2, "内容源没有重起")
        XCTAssertTrue(notes.notes(about: "session.first_connect.held").isEmpty, "首连没有被收掉过")
        XCTAssertTrue(notes.notes(about: "sink.resume.timeout").isEmpty)
        XCTAssertEqual(notes.notes(about: "sink.resumed").last?["afterMs"], "3000")
        await controller.stopCasting()
    }

    /// 内容源没起来（报错之前什么都没报过）：当场放行，不白等满 8 秒。之后照平常的次序新起一个。
    func testAnEarlySourceThatFailsToStartReleasesTheReceiverAtOnce() async throws {
        let rig = Rig()
        let (controller, sink, world, notes) = (rig.controller, rig.sink, rig.world, rig.world.notes)
        try await rig.castOnceAndStop()
        let began = world.clock.now()

        world.captures.planNextStart(.init(holdsSink: true, fails: true))
        try await rig.castAgain()
        try await waitUntil("接收端连上了，新起的内容源起来了") {
            sink.connects == 2 && world.captures.count == 3 && world.captures.latestSource?.isStarted == true
        }
        XCTAssertEqual(rig.preHolds(), 1, "前提——歇过")
        XCTAssertEqual(world.clock.now(), began, "一秒都没等")
        XCTAssertTrue(notes.notes(about: "sink.resume.timeout").isEmpty)
        try await world.emitFrame(0)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
    }

    /// 内容源起来的那一刻改了主意（不用换网了，没什么可报）：起来了、此刻没说在换网，当场放行。
    func testAnEarlySourceThatStartsWithoutChangingNetworksReleasesTheReceiverAtOnce() async throws {
        let rig = Rig()
        let (controller, sink, world, notes) = (rig.controller, rig.sink, rig.world, rig.world.notes)
        try await rig.castOnceAndStop()
        let began = world.clock.now()

        world.captures.planNextStart(.init(holdsSink: true))
        try await rig.castAgain()
        try await waitUntil("接收端连上了") { sink.connects == 2 }
        XCTAssertEqual(rig.preHolds(), 1, "前提——歇过")
        XCTAssertEqual(world.clock.now(), began, "一秒都没等")
        XCTAssertTrue(notes.notes(about: "sink.resume.timeout").isEmpty)
        try await world.emitFrame(0)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(world.captures.count, 2, "先起的那一个接上了")
        await controller.stopCasting()
    }

    /// 内容源说着「正在换网」就自己结束了（没再报一声）：它报过的跟着它作废，当场放行；之后新起一个。
    func testAnEarlySourceThatEndsWhileChangingNetworksReleasesTheReceiverAtOnce() async throws {
        let rig = Rig()
        let (controller, sink, world, notes) = (rig.controller, rig.sink, rig.world, rig.world.notes)
        try await rig.castOnceAndStop()
        let began = world.clock.now()

        world.captures.planNextStart(.init(holdsSink: true, saysAtStart: changingNetworks))
        try await rig.castAgain()
        try await waitUntil("内容源先起了，说正在换网；接收端歇着") {
            guard world.captures.count == 2, world.captures.latestSource?.isStarted == true else {
                return false
            }
            return await rig.isWaiting()
        }
        XCTAssertEqual(sink.connectsBegun, 1, "前提——没去连")

        world.captures.latestCapture?.finish()
        try await waitUntil("接收端连上了，新起的内容源起来了") {
            sink.connects == 2 && world.captures.count == 3 && world.captures.latestSource?.isStarted == true
        }
        XCTAssertEqual(world.clock.now(), began, "一秒都没等")
        XCTAssertTrue(notes.notes(about: "sink.resume.timeout").isEmpty)
        try await world.emitFrame(0)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
    }

    /// 不是「收不到告别就不放手」的接收端不歇（和中途换网那一条是同一个规矩）：内容源还停在门口，接收端已经
    /// 连上了。
    func testAReceiverThatReconnectsByItselfIsNotHeldBack() async throws {
        let rig = Rig(wantsGoodbye: false)
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        try await rig.castOnceAndStop()

        world.captures.planNextStart(.init(holdsSink: true, waitsAtTheDoor: true))
        try await rig.castAgain()
        try await waitUntil("内容源停在门口，接收端已经连上了") {
            world.captures.latestSource?.isWaitingAtTheDoor == true && sink.connects == 2
        }
        XCTAssertEqual(rig.preHolds(), 0)
        world.captures.latestSource?.letStartProceed()
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
    }

    /// 内容源不先起的那一次（这台接收端还没有记着的画面格式）不歇：照平常的次序内容源要等接收端连上才起，
    /// 歇着就没有人来放行，白等满 8 秒。
    func testWithoutAnEarlySourceTheReceiverIsNotHeldBack() async throws {
        let rig = Rig()
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        let began = world.clock.now()
        world.captures.planNextStart(.init(holdsSink: true, saysAtStart: changingNetworks))
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("接收端连上了，内容源才起") {
            sink.connects == 1 && world.captures.latestSource?.isStarted == true
        }
        XCTAssertEqual(rig.preHolds(), 0)
        XCTAssertEqual(world.clock.now(), began, "一秒都没等")
        await controller.stopCasting()
    }
}
