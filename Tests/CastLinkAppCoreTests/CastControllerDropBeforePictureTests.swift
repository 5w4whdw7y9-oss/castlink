import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 画面还没出来的时候，手机和车机之间的连接断了又回来。
///
/// 车载界面那样的内容源（启动之后画面才来）在请手机来连的那几秒里，手机的 Wi‑Fi 可能掉一下再回来——
/// 第一次用一个网络时，系统要重新连一次这个网才肯来连（真机上验出来的）。这时车机那一头
/// 已经连上了、一帧画面都还没发过。要守的是：这一次投屏不因此结束，接上之后画面照常到车机，用户不用再点。
/// 整条链路是真的：内容源（合成采集）→ 编排器 → 亿连宿 → 虚拟车机。
final class CastControllerDropBeforePictureTests: XCTestCase {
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

    /// 控制器已经知道连接断了（界面上是「正在重新连接」或「等待网络」），还没接回来。
    private func waitUntilTheDropIsNoticed(
        _ controller: CastController, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil("控制器知道断了", file: file, line: line) {
            switch await controller.snapshot.session?.phase {
            case .reconnecting?, .waitingForLink?: return true
            default: return false
            }
        }
    }

    /// 等第一帧的时候车机那头整个断了（四条连接全没了），随后又能连：这一次投屏不结束、内容源不重来，
    /// 接上之后第一帧照常到车机，这才算「正在出画面」。
    func testADropWhileWaitingForTheFirstPictureIsReconnectedAndThePictureStillArrives() async throws {
        let world = World(picturesLater: true)
        let car = world.startCar()
        let controller = try await startWaitingForTheFirstPicture(world)

        let dropped = world.clock.scheduledCount
        await car.dropSession()
        try await waitUntilTheDropIsNoticed(controller)
        await world.passTheBackoff(since: dropped)
        try await waitUntil("重新接上了，还在等第一帧") {
            guard case .starting? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        var snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastEnding, "这一次投屏没有结束")
        XCTAssertEqual(world.captures.count, 1, "内容源还是原来那一个，没有重来")
        XCTAssertNil(snapshot.lastReceiver, "还没出过画面，不算用过")
        XCTAssertEqual(snapshot.session?.reconnects, 0, "「又接上了几次」从出过画面之后才数")

        try await world.emitFrame(0)
        try await waitUntil("第一帧到手，正在出画面") { isStreaming(await controller.snapshot) }
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() >= 1 }
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "重新接上之后车机收到的第一帧是关键帧，首帧校验没有拒")
        snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(world.notes.notes(about: "cast.start").count, 1)
        XCTAssertEqual(world.notes.notes(about: "cast.end").count, 0)
        await controller.stopCasting()
    }

    /// 断着的那几秒里第一帧就来了（手机来连得比车机接回来得快）：接上之后这一帧不丢，车机拿到的还是
    /// 一个能起解的关键帧。
    func testAPictureThatComesWhileTheLinkIsDownReachesTheCarOnceItIsBack() async throws {
        let world = World(picturesLater: true)
        let car = world.startCar()
        let controller = try await startWaitingForTheFirstPicture(world)

        let dropped = world.clock.scheduledCount
        await car.dropSession()
        try await waitUntilTheDropIsNoticed(controller)
        try await world.emitFrame(0)

        await world.passTheBackoff(since: dropped)
        try await waitUntil("接上了，画面到了车机") { await car.recorder.videoCount() >= 1 }
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(world.captures.count, 1, "内容源没有重来")
        XCTAssertEqual(world.notes.notes(about: "cast.end").count, 0, "这一次投屏没有结束")
        await controller.stopCasting()
    }
}
