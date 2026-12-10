import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 司机在车机上切到别的界面、又切回来；车机自己把画面重建一遍：控制器这一层看到的（快照里的 `presence`）。
/// 整条链路是真的：内容源（合成采集）→ 编排器 → 亿连宿 → 虚拟车机。
/// 宿和编排器这一层的行为（不重连、不发邀请、声音照送、时限）由它们自己的用例管，这里只看报上来的东西。
final class CastControllerPresenceTests: XCTestCase {
    private func startCasting(_ world: World) async throws -> CastController {
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        return controller
    }

    /// 车机的画面两口关了之后，等手机这头把关掉的每一条都处理完了（宿各记一笔），再拨钟。
    /// 只等到第一笔的话，另一条的断开可能还没读到，后面的先后就不是用例以为的那样了
    /// （见 `RecordingNotes.easyConnMirrorEndsNoted`）。`action` 返回车机关了几条。
    private func mirrorClosed(_ world: World, after action: () async -> Int) async throws {
        let before = world.notes.easyConnMirrorEndsNoted
        let closed = await action()
        try await waitUntil("手机注意到车机关了画面的两条连接") {
            world.notes.easyConnMirrorEndsNoted >= before + closed
        }
    }

    /// 司机切到别的界面：等到车机报了「已到后台」（实测关口之后半秒）。
    private func carLeaves(_ world: World, _ car: VirtualEasyConnCar) async throws {
        try await mirrorClosed(world) { await car.goToBackground() }
        world.clock.advance(by: VirtualEasyConnCar.measuredBackgroundAnnounceDelay)
    }

    /// 切走：快照里是「车机在其他界面」，投屏照常算在出画面，不算重连、不算失败；切回来：回到「在显示」。
    func testTheSnapshotSaysWhenTheCarIsOnAnotherScreenAndWhenItIsBack() async throws {
        let world = World()
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.presence, .presenting)

        try await carLeaves(world, car)
        try await waitUntil("快照里：车机在其他界面") { await controller.snapshot.session?.presence == .away }
        snapshot = await controller.snapshot
        XCTAssertTrue(isStreaming(snapshot), "连接还在、声音照送：阶段照旧是出着画面")
        XCTAssertEqual(snapshot.session?.reconnects, 0)
        XCTAssertNil(snapshot.lastFailure)

        await car.returnToForeground()
        try await waitUntil("快照里：车机回到投屏页面") {
            await controller.snapshot.session?.presence == .presenting
        }
        snapshot = await controller.snapshot
        XCTAssertTrue(isStreaming(snapshot))
        XCTAssertEqual(snapshot.session?.reconnects, 0, "全程没有断线重连")
        XCTAssertEqual(world.notes.notes(about: "session.interrupted"), [])
        await controller.stopCasting()
    }

    /// 车机不声不响地关了画面的两条连接（来电时把投屏挪到另一块屏）：过 1.5 秒快照里是「正在恢复画面」，
    /// 它连回来之后回到「在显示」。全程不算重连。
    func testTheSnapshotSaysWhenTheCarIsRebuildingItsPicture() async throws {
        let world = World()
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }

        try await mirrorClosed(world) { await car.goToBackground(announceAfter: nil) }
        world.clock.advance(by: .seconds(2))
        try await waitUntil("快照里：正在恢复画面") { await controller.snapshot.session?.presence == .recovering }
        var snapshot = await controller.snapshot
        XCTAssertTrue(isStreaming(snapshot))
        XCTAssertEqual(snapshot.session?.reconnects, 0)

        await car.reopenMirror()
        try await waitUntil("快照里：回到在显示") { await controller.snapshot.session?.presence == .presenting }
        snapshot = await controller.snapshot
        XCTAssertTrue(isStreaming(snapshot))
        XCTAssertEqual(snapshot.session?.reconnects, 0)
        XCTAssertEqual(world.notes.notes(about: "session.interrupted"), [])
        await controller.stopCasting()
    }

    /// 车机在别的界面时连接真断了（车机应用被杀）：这才是掉线。快照转去重连，同时不再说「车机在其他界面」。
    func testADropWhileTheCarIsAwayIsShownAsReconnectingNotAsAway() async throws {
        let world = World()
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        try await carLeaves(world, car)
        try await waitUntil("快照里：车机在其他界面") { await controller.snapshot.session?.presence == .away }

        await car.dropSession()
        try await waitUntil("快照里：正在重连") {
            if case .reconnecting? = await controller.snapshot.session?.phase { return true }
            return false
        }
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.presence, .presenting, "那条会话没了：不再是「车机在其他界面」")
        await controller.stopCasting()
    }
}
