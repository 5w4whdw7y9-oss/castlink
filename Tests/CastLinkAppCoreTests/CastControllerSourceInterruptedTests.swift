import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 出过画面之后内容源自己结束了。它要是说得出「是断掉的」（车载界面：手机挂了、再请也没连回来），这一遍
/// 以失败结束、界面说得出原因；说不出就和以前一样是「投完了」。整条链路是真的：内容源 → 编排器 → 亿连宿 →
/// 虚拟车机。
final class CastControllerSourceInterruptedTests: XCTestCase {
    /// 投起来、出一帧画面。返回控制器和那个内容源。
    private func castAndShowAPicture(_ world: World) async throws -> (CastController, TestScreenSource) {
        let car = world.startCar()
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        return (controller, try XCTUnwrap(world.captures.latestSource))
    }

    private func waitUntilEnded(_ controller: CastController, _ world: World) async throws {
        try await waitUntil("这一遍结束了") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
    }

    /// 内容源说「手机断开了、没再连回来」：这一遍是失败，不是投完了；原因、阶段、记录里的名字都是那一项。
    func testASourceThatSaysThePhoneDidNotReturnEndsTheCastAsAFailure() async throws {
        let world = World(picturesLater: true)
        let (controller, source) = try await castAndShowAPicture(world)
        source.answerAboutInterruption(.says(.phoneDidNotReturn))
        world.captures.latestCapture?.finish()
        try await waitUntilEnded(controller, world)

        let snapshot = await controller.snapshot
        let failure = try XCTUnwrap(snapshot.lastFailure, "不是「投完了」")
        XCTAssertEqual(failure.stage, .media)
        XCTAssertEqual(failure.reason, .phoneDidNotReturn)
        XCTAssertFalse(failure.reason.meansCastNeverStarted, "出过画面：界面说「已中断」")
        XCTAssertEqual(snapshot.failedPeer?.identity, "HU-0001")
        let asked = source.timesAsked
        XCTAssertEqual(asked.afterPicture, 1, "问一次")
        XCTAssertEqual(asked.beforePicture, 0, "出过画面的不问「为什么没出画面」")
        let ended = try XCTUnwrap(world.notes.notes(about: "cast.end").first)
        XCTAssertEqual(
            [ended["cause"], ended["stage"], ended["reason"], ended["detail"]],
            ["failed", "media", "phoneDidNotReturn", "ContentSourceInterruption.phoneDidNotReturn"])
        XCTAssertNotEqual(ended["frames"], "0")
    }

    /// 投着的时候手机离开了 Wi‑Fi（熄火下车）：连通性监听报断，这一遍在等网络回来；手机断开了车载界面，
    /// 内容源请不回来、它自己的时限到了、结束了。这一遍当场结束——不是一直停在「等待网络恢复」，等到网络
    /// 回来、连上接收端的那一刻才发现内容源早就没了（读真机记录时推出来的）。**怎么算**：这一刻接收端
    /// 本来就没连着，和等车机等到了两分钟是同一种收场，不是失败、不出失败卡（熄火下车时
    /// 内容源的 30 秒时限可能先于控制器 2 分钟到点，原来会误报红字失败）；原由留在记录里。
    func testASourceThatEndsWhileTheCastWaitsForTheNetworkEndsTheCastAtOnce() async throws {
        let link = VirtualConnectivityMonitor(initial: .up)
        let world = World(picturesLater: true, connectivity: link)
        let (controller, source) = try await castAndShowAPicture(world)

        link.set(.down)
        try await waitUntil("在等网络回来") {
            guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        source.answerAboutInterruption(.says(.phoneDidNotReturn))
        world.captures.latestCapture?.finish()
        try await waitUntilEnded(controller, world)

        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure, "接收端本来就没连着：不是失败")
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn, "不是「投完了」，也不是还在等")
        XCTAssertEqual(snapshot.lastEnding?.peer.identity, "HU-0001")
        XCTAssertEqual(link.current(), .down, "网络始终没有回来")
        XCTAssertEqual(world.notes.notes(about: "link.restored").count, 0)
        XCTAssertEqual(world.notes.notes(about: "session.source_ended").first?["during"], "reconnect")
        let ended = try XCTUnwrap(world.notes.notes(about: "cast.end").first)
        XCTAssertEqual(
            [ended["cause"], ended["why"], ended["reason"], ended["detail"]],
            [
                "receiverDidNotReturn", "source", "phoneDidNotReturn",
                "ContentSourceInterruption.phoneDidNotReturn",
            ],
            "原由留在记录里")
        XCTAssertNotNil(ended["waitedMs"])
        XCTAssertNil(ended["stage"], "不是失败：没有失败的那一项")
        XCTAssertEqual(source.timesAsked.afterPicture, 1)
    }

    /// 内容源说是正常结束（答 nil）：和以前一样，这一遍是「投完了」，没有失败。
    func testASourceThatEndsNormallyAfterAPictureIsStillFinished() async throws {
        let world = World()
        let (controller, source) = try await castAndShowAPicture(world)
        world.captures.latestCapture?.finish()
        try await waitUntilEnded(controller, world)

        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(snapshot.lastEnding?.cause, .sourceFinished)
        XCTAssertEqual(source.timesAsked.afterPicture, 1)
        XCTAssertEqual(world.notes.notes(about: "cast.end").first?["cause"], "sourceFinished")
    }

    /// 内容源迟迟不答：只等到时限（按运行环境的时钟），到点当它是正常结束——结束不能被它卡住。
    func testASourceThatNeverAnswersIsOnlyWaitedForUntilTheLimit() async throws {
        let world = World()
        let (controller, source) = try await castAndShowAPicture(world)
        source.answerAboutInterruption(.waitsUntilCancelled)
        let finished = world.clock.scheduledCount
        world.captures.latestCapture?.finish()
        try await waitUntil("问到它了，它不答") { source.timesAsked.afterPicture == 1 }
        let waiting = await controller.snapshot
        XCTAssertNotNil(waiting.session, "还在等它答：这一遍还没算结束")

        await world.clock.pass(
            ControllerLimits.sourceEndingAnswer, armedSince: finished, "问内容源是不是断掉的，只等到时限")
        try await waitUntilEnded(controller, world)
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(snapshot.lastEnding?.cause, .sourceFinished)
    }

    /// 用户点的停止不问：停止不等内容源。
    func testStoppingInTheAppDoesNotAsk() async throws {
        let world = World()
        let (controller, source) = try await castAndShowAPicture(world)
        source.answerAboutInterruption(.says(.phoneDidNotReturn))
        await controller.stopCasting()
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
        XCTAssertEqual(source.timesAsked.afterPicture, 0)
    }

    /// 没出过画面就结束的那一种不问这一句（问的还是「为什么没出画面」），原因也不会变成「没再连回来」。
    func testASourceThatEndedBeforeAnyPictureIsNotAskedAboutInterruption() async throws {
        let world = World(picturesLater: true)
        world.startCar()
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        let source = try XCTUnwrap(world.captures.latestSource)
        source.answerAboutInterruption(.says(.phoneDidNotReturn))
        world.captures.latestCapture?.finish()
        try await waitUntilEnded(controller, world)

        let failure = try unwrap(await controller.snapshot.lastFailure)
        XCTAssertEqual(failure.reason, .contentDidNotStart)
        let asked = source.timesAsked
        XCTAssertEqual(asked.afterPicture, 0)
        XCTAssertEqual(asked.beforePicture, 1)
    }

    /// 出过画面之后内容源报「正在请手机回来」：快照里跟着变，阶段还是「出着画面」。
    func testRecallingThePhoneShowsInTheSnapshotWhileStillStreaming() async throws {
        let world = World()
        let (controller, source) = try await castAndShowAPicture(world)
        let recalling = SourceActivity(isRecallingPhone: true)
        source.report(recalling)
        try await waitUntil("快照里是「正在请手机回来」") {
            await controller.snapshot.session?.sourceActivity == recalling
        }
        let snapshot = await controller.snapshot
        XCTAssertTrue(isStreaming(snapshot), "阶段不因它变")
        XCTAssertEqual(snapshot.session?.sourceActivity.isRecallingPhone, true)
        source.report(.idle)
        try await waitUntil("手机回来了") { await controller.snapshot.session?.sourceActivity == .idle }
        await controller.stopCasting()
    }
}
