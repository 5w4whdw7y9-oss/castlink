import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

private let changingNetworks = SourceActivity(isReconnectingWiFi: true)

/// 先起的内容源（接收端还没连上）以「再试也一样」的原因收了场——车机热点名称不是手机连着的那个、密码
/// 多半不对：这一次投屏当场结束，报的就是那个原因。不去连接收端（实车冷连要 5 秒，连上了也只是为了告别），
/// 也不新起一个内容源再试一遍（那只会再把手机踢下网一次）。原来是：放行 → 连车机 → 新起一个内容源重走一遍 →
/// 第二遍也败了才收场。
final class CastControllerEarlySourceEndedForGoodTests: XCTestCase {
    private struct Rig: Sendable {
        let world = World(picturesLater: true)
        let sink = HeldSink(wantsGoodbyeBeforeLinkLoss: true)
        let controller: CastController

        init() {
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

        func waitUntilItFailed(with reason: CastFailure.Reason, _ what: String) async throws {
            let controller = self.controller
            try await waitUntil(what) {
                let snapshot = await controller.snapshot
                return snapshot.session == nil && snapshot.lastFailure?.reason == reason
            }
        }

        var attaches: [String?] { world.notes.notes(about: "cast.source.attach").map { $0["outcome"] } }
    }

    /// 名称填错：内容源一起来就让手机换网（接收端先歇着），手机被带到别的网络上，内容源以「名称对不上」收场。
    /// 这一次投屏当场结束、报的就是「名称对不上」；接收端一次都没去连，内容源只起了这一个，虚拟钟一秒没走。
    func testAWrongWiFiNameEndsTheCastAtOnceWithoutEverInvitingTheReceiver() async throws {
        let rig = Rig()
        let (sink, world) = (rig.sink, rig.world)
        try await rig.castOnceAndStop()
        let began = world.clock.now()

        world.captures.planNextStart(
            .init(holdsSink: true, saysAtStart: changingNetworks, endsBecause: .wifiNameMismatch))
        try await rig.castAgain()
        try await waitUntil("内容源先起了，说正在换网；接收端歇着") {
            guard world.captures.count == 2, world.captures.latestSource?.isStarted == true else {
                return false
            }
            guard case .waitingForLink? = await rig.controller.snapshot.session?.phase else { return false }
            return true
        }

        world.captures.latestCapture?.finish()
        try await rig.waitUntilItFailed(with: .wifiNameMismatch, "当场结束，报的是名称对不上")
        XCTAssertEqual(sink.connectsBegun, 1, "这一次一回都没去连接收端")
        XCTAssertEqual(world.captures.count, 2, "没有新起一个内容源再试")
        XCTAssertEqual(world.clock.now(), began, "一秒都没等")
        XCTAssertEqual(rig.attaches, [], "没有接上过，也没有换过")
        let end = try XCTUnwrap(world.notes.notes(about: "cast.end").last)
        XCTAssertEqual(end["reason"], "wifiNameMismatch")
    }

    /// 密码多半不对，而且这一回接收端没有先歇着（内容源事先答不出要换网）、正连到一半：一样当场结束，
    /// 那次连接收掉，不新起内容源。
    func testAWrongPasswordEndsTheCastEvenWhileTheReceiverIsHalfwayConnected() async throws {
        let rig = Rig()
        let (sink, world) = (rig.sink, rig.world)
        try await rig.castOnceAndStop()

        world.captures.planNextStart(.init(endsBecause: .wifiCredentialsFailed))
        sink.holdConnects()
        try await rig.castAgain()
        try await waitUntil("内容源先起了；接收端连到一半") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
                && sink.connectsBegun == 2
        }

        world.captures.latestCapture?.finish()
        try await rig.waitUntilItFailed(with: .wifiCredentialsFailed, "当场结束，报的是密码多半不对")
        XCTAssertEqual(sink.connects, 1, "连到一半的那一次没连成")
        XCTAssertEqual(world.captures.count, 2, "没有新起一个内容源再试")
        sink.releaseConnects()
    }

    /// 内容源根本没起来，说的也是这一种原因：一样。
    func testAnEarlySourceThatFailsToStartForTheSameReasonEndsTheCastToo() async throws {
        let rig = Rig()
        let (sink, world) = (rig.sink, rig.world)
        try await rig.castOnceAndStop()

        world.captures.planNextStart(.init(holdsSink: true, fails: true, endsBecause: .wifiNameMismatch))
        try await rig.castAgain()
        try await rig.waitUntilItFailed(with: .wifiNameMismatch, "当场结束")
        XCTAssertEqual(sink.connectsBegun, 1)
        XCTAssertEqual(world.captures.count, 2)
    }

    /// 先起的内容源结束了，控制器正问它为什么（它迟迟不答），这时用户点了停止：「停止」返回的时候，问话的那个
    /// 任务已经被取消、收了场——不比这一次投屏活得长，不留着那只限时的闹钟。
    func testStoppingWhileTheSourceIsBeingAskedWhyItEndedLeavesNoQuestionBehind() async throws {
        let rig = Rig()
        let (world, controller) = (rig.world, rig.controller)
        try await rig.castOnceAndStop()

        world.captures.planNextStart(
            .init(holdsSink: true, saysAtStart: changingNetworks, endingAnswerWaitsUntilCancelled: true))
        try await rig.castAgain()
        try await waitUntil("内容源先起了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        let source = try XCTUnwrap(world.captures.latestSource)
        world.captures.latestCapture?.finish()
        try await waitUntil("正问着它为什么结束") { source.timesAsked.beforePicture == 1 }
        XCTAssertEqual(source.timesTheAskerLeft, 0, "前提——它还没答，问的人还等着")

        await controller.stopCasting()
        XCTAssertEqual(source.timesTheAskerLeft, 1, "停止返回的时候，问话的那个任务已经收场了")
        let stopped = await controller.snapshot
        XCTAssertNil(stopped.session)
        XCTAssertEqual(stopped.lastEnding?.cause, .stoppedInApp)
    }

    /// 别的原因（手机没来连——可能只是一时的）照旧：放行、连接收端、新起一个内容源再来。
    func testAnyOtherReasonStillStartsOverAsBefore() async throws {
        let rig = Rig()
        let (sink, world, controller) = (rig.sink, rig.world, rig.controller)
        try await rig.castOnceAndStop()

        world.captures.planNextStart(
            .init(holdsSink: true, saysAtStart: changingNetworks, endsBecause: .phoneDidNotConnect))
        try await rig.castAgain()
        try await waitUntil("内容源先起了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        world.captures.latestCapture?.finish()
        try await waitUntil("接收端连上了，新起的内容源起来了") {
            sink.connects == 2 && world.captures.count == 3 && world.captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(0)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.attaches, ["restarted"])
        await controller.stopCasting()
    }
}
