import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

private let reconnecting = SourceActivity(isReconnectingWiFi: true, hasReconnectedWiFi: true)
private let reconnected = SourceActivity(isReconnectingWiFi: false, hasReconnectedWiFi: true)

/// 内容源要让手机重新连一次 Wi‑Fi（手机马上离开网络一两秒）：控制器让接收端这条会话趁网还在先正常收场，
/// 内容源说连回来了再去连。真亿连车机收不到告别要自己等满 10 秒才放手（真机上 14.7 秒才出画面）。
final class CastControllerSinkRestTests: XCTestCase {
    private struct Rig: Sendable {
        let world = World(picturesLater: true)
        let sink: HeldSink
        let controller: CastController

        /// - Parameter wantsGoodbye: 接收端是不是「收不到告别就不放手」的那一种（亿连车机是，车机浏览器不是）。
        init(wantsGoodbye: Bool = true) {
            sink = HeldSink(wantsGoodbyeBeforeLinkLoss: wantsGoodbye)
            controller = CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store))
        }

        /// 投起来：接收端连上了，内容源起来了，在等第一帧。
        func castUntilWaitingForTheFirstPicture() async throws -> TestScreenSource {
            await controller.startDiscovery()
            let controller = self.controller
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            let world = self.world
            try await waitUntil("连上了，内容源起来了，在等第一帧") {
                guard case .starting? = await controller.snapshot.session?.phase else { return false }
                return world.captures.latestSource?.isStarted == true
            }
            return try XCTUnwrap(world.captures.latestSource)
        }

        func phase() async -> SessionPhase? { await controller.snapshot.session?.phase }
    }

    /// 出着画面时内容源说「正在重新连 Wi‑Fi」：接收端那条会话当场收场、不去重连；说「连完了」才连。这一遍不
    /// 结束、内容源不重来，接上之后接收端先拿到一个关键帧。不是失败：记录里没有 `session.interrupted`。
    func testWhileTheSourceReconnectsWiFiTheReceiverIsRestedAndReconnectedAfterwards() async throws {
        let rig = Rig()
        let source = try await rig.castUntilWaitingForTheFirstPicture()
        try await rig.world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await rig.controller.snapshot) }

        source.report(reconnecting)
        try await waitUntil("接收端的会话收场了，在等") {
            guard case .waitingForLink? = await rig.phase() else { return false }
            return rig.sink.teardowns == 1
        }
        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.session?.sourceActivity, reconnecting)
        XCTAssertNil(snapshot.lastEnding, "这一遍没有结束")
        XCTAssertEqual(rig.sink.connectsBegun, 1, "内容源说连完之前不去连")

        source.report(reconnected)
        try await waitUntil("连完了：接收端重新连上，接着出画面") {
            let streaming = isStreaming(await rig.controller.snapshot)
            return streaming && rig.sink.connects == 2
        }
        try await waitUntil("新会话先拿到一个关键帧") { rig.sink.videoFrames(inSession: 2).first?.keyframe == true }
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.session?.reconnects, 1)
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(rig.world.captures.count, 1, "内容源还是原来那一个")
        let topics = rig.world.notes.topics
        XCTAssertTrue(topics.contains("sink.suspended") && topics.contains("sink.resumed"), "\(topics)")
        XCTAssertFalse(topics.contains("session.interrupted"), "不是失败")
        XCTAssertEqual(rig.world.notes.notes(about: "cast.end").count, 0)
        await rig.controller.stopCasting()
    }

    /// 还在等第一帧的时候（真机上就是这时候：手机没来连，内容源才去重新连 Wi‑Fi）：一样先收场、连完再连，
    /// 接上之后第一帧照常到接收端，这才算正在出画面。
    func testRestingTheReceiverBeforeTheFirstPictureStillEndsWithThePictureArriving() async throws {
        let rig = Rig()
        let source = try await rig.castUntilWaitingForTheFirstPicture()

        source.report(reconnecting)
        try await waitUntil("接收端的会话收场了，在等") {
            guard case .waitingForLink? = await rig.phase() else { return false }
            return rig.sink.teardowns == 1
        }
        source.report(reconnected)
        try await waitUntil("重新连上，还在等第一帧") {
            guard case .starting? = await rig.phase() else { return false }
            return rig.sink.connects == 2
        }
        try await rig.world.emitFrame(0)
        try await waitUntil("第一帧到手，正在出画面") { isStreaming(await rig.controller.snapshot) }
        try await waitUntil("第一帧到了接收端") { !rig.sink.videoFrames(inSession: 2).isEmpty }
        let snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.session?.reconnects, 0, "「又接上了几次」从出过画面之后才数")
        XCTAssertEqual(rig.world.notes.notes(about: "cast.start").count, 1)
        await rig.controller.stopCasting()
    }

    /// 车机已记着画面格式，内容源不等它连上就先起；
    /// 车机冷连握手要 5 秒；内容源 1.5 秒时说「正在重新连 Wi‑Fi」，手机离开网络 3 秒。原来首连不受「歇着」管：
    /// 网一断，握到一半的首连抛错，整次投屏直接失败。现在首连当场收掉、等内容源说连完了再连——出画面，
    /// 不报失败，也不算一次重连。
    func testAWiFiReconnectInTheMiddleOfASlowFirstConnectDoesNotFailTheCast() async throws {
        let rig = Rig()
        let (controller, sink, world, clock) = (rig.controller, rig.sink, rig.world, rig.world.clock)
        // 先投成一次、停掉：这台车机记着画面格式了。
        _ = try await rig.castUntilWaitingForTheFirstPicture()
        try await world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()

        // 第二次：握手很慢（连接卡着），内容源先起来了。
        sink.holdConnects()
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源先起来了，首连还在握手") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
                && sink.connectsBegun == 2
        }
        let source = try XCTUnwrap(world.captures.latestSource)

        // 1.5 秒：内容源要让手机重新连一次 Wi‑Fi。
        clock.advance(by: .milliseconds(1500))
        source.report(reconnecting)
        let notes = world.notes
        try await waitUntil("首连收掉了，在等") {
            guard case .waitingForLink? = await rig.phase() else { return false }
            return notes.notes(about: "session.first_connect.held").count == 1
        }
        var snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastEnding, "这一遍没有结束")
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(notes.notes(about: "session.first_connect.held").first?["why"], "suspended")

        // 3 秒后手机连回来了，内容源说连完了：再去连，这回握手走完。
        clock.advance(by: .seconds(3))
        sink.releaseConnects()
        source.report(reconnected)
        try await waitUntil("连上了") { sink.connects == 2 }
        try await world.emitFrame(0)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure, "不报失败")
        XCTAssertEqual(snapshot.session?.reconnects, 0, "也不算一次重连")
        XCTAssertEqual(sink.connectsBegun, 3, "第二次投屏连了两回：收掉的那一回和连成的那一回")
        XCTAssertEqual(world.captures.count, 2, "内容源没有重起")
        XCTAssertTrue(notes.notes(about: "session.interrupted").isEmpty)
        XCTAssertEqual(notes.notes(about: "cast.end").count, 1, "只有头一次用户停的那一笔")
        await controller.stopCasting()
    }

    /// 接收端歇着的时候用户点了停止：照常停下来，不去连。
    func testStoppingWhileTheReceiverIsRestedJustStops() async throws {
        let rig = Rig()
        let source = try await rig.castUntilWaitingForTheFirstPicture()
        source.report(reconnecting)
        try await waitUntil("接收端的会话收场了") { rig.sink.teardowns == 1 }

        await rig.controller.stopCasting()
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
        XCTAssertEqual(rig.sink.connectsBegun, 1)
    }

    /// 不是「收不到告别就不放手」的接收端（车机浏览器的接收页：它连的是我们开的口，断了自己会重连）不动：
    /// 那条连接多半挡得过那一秒，先收场反而把页面踢掉一次、还让它显示「这一次投屏没能开始」。
    func testAReceiverThatReconnectsByItselfIsLeftAloneWhileTheSourceReconnectsWiFi() async throws {
        let rig = Rig(wantsGoodbye: false)
        let source = try await rig.castUntilWaitingForTheFirstPicture()

        source.report(reconnecting)
        try await waitUntil("快照里看到了") {
            await rig.controller.snapshot.session?.sourceActivity == reconnecting
        }
        source.report(reconnected)
        try await waitUntil("快照里看到连完了") {
            await rig.controller.snapshot.session?.sourceActivity == reconnected
        }
        try await rig.world.emitFrame(0)
        // 控制器说「出画面了」的那一刻，这一帧可能还在去接收端的路上：等它到了头一条会话再往下数。
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("正在出画面，第一帧到了接收端的头一条会话") {
            let streaming = isStreaming(await controller.snapshot)
            return streaming && !sink.videoFrames(inSession: 1).isEmpty
        }
        XCTAssertEqual(rig.sink.teardowns, 0, "接收端的会话从头到尾是同一条")
        XCTAssertEqual(rig.sink.connects, 1)
        XCTAssertEqual(rig.world.notes.topics.filter { $0.hasPrefix("sink.") }, [], "没有歇过")
        await rig.controller.stopCasting()
    }

    /// 内容源报别的事（出过画面之后在请手机回来）不动接收端：那时手机的网络没断，接收端的会话留着。
    func testOtherSourceActivityLeavesTheReceiverAlone() async throws {
        let rig = Rig()
        let source = try await rig.castUntilWaitingForTheFirstPicture()
        try await rig.world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await rig.controller.snapshot) }

        let recalling = SourceActivity(isRecallingPhone: true)
        source.report(recalling)
        try await waitUntil("快照里看到了") { await rig.controller.snapshot.session?.sourceActivity == recalling }
        XCTAssertEqual(rig.sink.teardowns, 0)
        let snapshot = await rig.controller.snapshot
        XCTAssertTrue(isStreaming(snapshot))
        await rig.controller.stopCasting()
    }
}
