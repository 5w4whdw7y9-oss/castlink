import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

private let reconnecting = SourceActivity(isReconnectingWiFi: true, hasReconnectedWiFi: true)
private let reconnected = SourceActivity(isReconnectingWiFi: false, hasReconnectedWiFi: true)

/// 内容源在出画面之前自己在忙的事（车载界面的源正在让手机重新连一次 Wi‑Fi）要到界面手里：界面在那几秒里
/// 写「正在为车载界面重新连接 Wi‑Fi」，而不是提示用户自己去关开 Wi‑Fi。
final class CastControllerSourceActivityTests: XCTestCase {
    private func startWaitingForTheFirstPicture(_ world: World) async throws -> CastController {
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("连上了，内容源起来了，在等第一帧") {
            guard case .starting? = await controller.snapshot.session?.phase else { return false }
            return world.captures.latestSource?.isStarted == true
        }
        return controller
    }

    /// 内容源报「正在重新连 Wi‑Fi」、随后报「连完了」：快照里跟着变。（这一样报的时候接收端会先歇着、连完再连，
    /// 见 `CastControllerSinkRestTests`；这里只看快照里的这一项。）
    func testWhatTheSourceIsBusyWithShowsInTheSnapshot() async throws {
        let world = World(picturesLater: true)
        world.startCar()
        let controller = try await startWaitingForTheFirstPicture(world)
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.sourceActivity, .idle, "内容源没报过：没在忙什么")

        let source = try XCTUnwrap(world.captures.latestSource)
        source.report(reconnecting)
        try await waitUntil("快照里是「正在重新连 Wi‑Fi」，车机那条会话歇下了") {
            let snapshot = await controller.snapshot
            guard case .waitingForLink? = snapshot.session?.phase else { return false }
            return snapshot.session?.sourceActivity == reconnecting
        }

        // 接收端歇下的时候那条会话是正常收的场：放行之后再去连同一台车机，要等满冷却。
        let resumed = world.clock.scheduledCount
        source.report(reconnected)
        await world.passTheInviteCooldown(since: resumed)
        let notes = world.notes
        try await waitUntil("快照里是「连过了，现在没在连」，车机重新连上了") {
            let snapshot = await controller.snapshot
            guard case .starting? = snapshot.session?.phase else { return false }
            return snapshot.session?.sourceActivity == reconnected && notes.topics.contains("sink.resumed")
        }

        try await world.emitFrame(0)
        try await waitUntil("第一帧到手，正在出画面") { isStreaming(await controller.snapshot) }
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.sourceActivity, reconnected, "出了画面之后还说得出这一次连过")
        XCTAssertNil(snapshot.lastEnding)
        await controller.stopCasting()
    }

    /// 内容源报的别的事（出过画面之后在请手机回来）：快照里跟着变，投屏的阶段不因此变。
    func testAnActivityThatDoesNotTouchTheReceiverLeavesThePhaseAlone() async throws {
        let world = World(picturesLater: true)
        world.startCar()
        let controller = try await startWaitingForTheFirstPicture(world)
        let recalling = SourceActivity(isRecallingPhone: true)
        try XCTUnwrap(world.captures.latestSource).report(recalling)
        try await waitUntil("快照里看到了") { await controller.snapshot.session?.sourceActivity == recalling }
        let snapshot = await controller.snapshot
        guard case .starting? = snapshot.session?.phase else {
            return XCTFail("还在等第一帧，阶段没变：\(String(describing: snapshot.session?.phase))")
        }
        await controller.stopCasting()
    }

    /// 下一次投屏从「没在忙」开始：上一次内容源报过的不带过来。
    func testTheNextCastStartsIdle() async throws {
        let world = World(picturesLater: true)
        world.startCar()
        let controller = try await startWaitingForTheFirstPicture(world)
        try XCTUnwrap(world.captures.latestSource).report(reconnecting)
        try await waitUntil("快照里是「正在重新连 Wi‑Fi」") {
            await controller.snapshot.session?.sourceActivity == reconnecting
        }
        await controller.stopCasting()

        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let again = world.clock.scheduledCount
        await controller.cast(to: row)
        await world.passTheInviteCooldown(since: again)
        try await waitUntil("又连上了，新的内容源起来了") {
            guard case .starting? = await controller.snapshot.session?.phase else { return false }
            return world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.sourceActivity, .idle)
        await controller.stopCasting()
    }

    /// 内容源在编排器还没开始的时候就报（它先于接收端起来的那种次序）：照样进快照，而且不让控制器误以为
    /// 编排器已经开始——那之前改的「传声音」要等编排器真开始了才办，办早了会被它开始时的重置盖掉。
    func testAReportBeforeTheReceiverIsConnectedStillShows() async throws {
        let world = World(picturesLater: true)
        let sink = HeldSink()
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
        )
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        sink.holdConnects()
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("正在连，卡在接收端那一头") { sink.connectsBegun == 1 }

        try XCTUnwrap(world.captures.latestSource).report(reconnecting)
        try await waitUntil("快照里是「正在重新连 Wi‑Fi」") {
            await controller.snapshot.session?.sourceActivity == reconnecting
        }
        guard case .connecting? = await controller.snapshot.session?.phase else {
            return XCTFail("接收端还没连上，阶段还是「正在连接」")
        }

        // 内容源说连完了（不说的话接收端一直歇着，连上也会当场收场）；接收端那头放行。
        try XCTUnwrap(world.captures.latestSource).report(reconnected)
        sink.releaseConnects()
        try await waitUntil("连上了，内容源起来了，在等第一帧") {
            guard case .starting? = await controller.snapshot.session?.phase else { return false }
            return world.captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(0)
        try await waitUntil("第一帧到手，正在出画面") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
    }
}
