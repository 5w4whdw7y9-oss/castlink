import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 点「停止」的那一下里，控制器要去叫蓝牙那一头也停（`HotspotFlow.stopAsking`），这一句要等。等的工夫里别的事
/// 进得来：正投着的那一次要是这时自己收了场（连接没成、等车机等到了点），照的就是「不是用户停的」那一路——
/// 排上自动再试、给自动连接上膛——用户点了停止，过几秒它自己又投起来。
/// 所以正投着的那一次要在等那一句之前就当场收掉：这两条在那个口子里摆「这一下里它自己收了场」。
final class StopBeforeTheBluetoothSideIsToldTests: XCTestCase {
    /// 「叫蓝牙那一头停」的那个口子。用例往里放「这一下里发生了什么」；只管下一回。
    private actor ToldToStop {
        private var meanwhile: (@Sendable () async -> Void)?

        func whenTold(_ work: @escaping @Sendable () async -> Void) { meanwhile = work }

        func told() async {
            let work = meanwhile
            meanwhile = nil
            await work?()
        }
    }

    private struct Rig: Sendable {
        let world = World()
        let sink = HeldSink()
        let bluetoothSide = ToldToStop()
        let controller: CastController

        init() {
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
            let bluetoothSide = self.bluetoothSide
            // 新的连接流程不管这台接收端（`applies` 答否），只接「叫蓝牙那一头停」这一个口子。
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in false }, hasSavedHotspot: { _ in true }, askCar: nil,
                savedHotspot: { _ in nil }, stopAsking: { await bluetoothSide.told() })
            controller = CastController(environment)
        }

        func row() async throws -> ReceiverRow {
            let controller = self.controller
            await controller.startDiscovery()
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            return try unwrap(await controller.snapshot.receivers.rows.first)
        }

        /// 等到这一次投屏不在了（它自己收了场，或者停止已经把它收了）。在那个口子里叫：超时不报错，由后面的断言说话。
        func untilTheCastIsGone() async {
            for _ in 0..<5_000 {
                if await controller.snapshot.session == nil { return }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }

        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }
    }

    /// 正连着点了停止；叫蓝牙那一头停的那一下里，这一次连接没成。停止算数：不出「没连成」、不排自动再试，
    /// 之后也不自己再投。
    func testACastFailingWhileTheBluetoothSideIsToldToStopIsStillStoppedByTheUser() async throws {
        let rig = Rig()
        let row = try await rig.row()
        rig.sink.holdConnects()
        await rig.controller.cast(to: row)
        let sink = rig.sink
        try await waitUntil("正在连") { sink.connectsBegun == 1 }

        await rig.bluetoothSide.whenTold {
            sink.failEveryConnect(TransportError.refused)
            sink.releaseConnects()
            await rig.untilTheCastIsGone()
        }
        await rig.controller.stopCasting()

        let stopped = await rig.controller.snapshot
        XCTAssertNil(stopped.session)
        XCTAssertEqual(stopped.lastEnding?.cause, .stoppedInApp, "是用户停的，不是没连成")
        XCTAssertNil(stopped.autoRetry, "点了停止：不排自动再试")
        XCTAssertEqual(rig.world.notes.notes(about: "cast.retry").count, 0)

        // 头一次自动再试本该在 5 秒后：钟拨过去，什么都不该起。
        rig.world.clock.advance(by: CastController.autoRetryDelays[0])
        for _ in 0..<50 { await Task.yield() }
        let later = await rig.controller.snapshot
        XCTAssertNil(later.session)
        XCTAssertEqual(rig.starts, ["user"], "点了停止之后不自己再投")
        XCTAssertEqual(sink.connectsBegun, 1)
    }

    /// 投着、车机没了正等它回来时点了停止；叫蓝牙那一头停的那一下里，等车机的期限到了。停止算数：膛不上，
    /// 车机再出现不自动连（记 `cast.auto.skipped why=stopped`）。
    func testTheReceiverReturnLimitFallingDueWhileTheBluetoothSideIsToldToStopDoesNotArmAutoConnect()
        async throws
    {
        let rig = Rig()
        let row = try await rig.row()
        let (sink, world, controller) = (rig.sink, rig.world, rig.controller)
        await controller.cast(to: row)
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        // 车机没了：连接断了、再连也连不上，清单里也没有它了。
        sink.failEveryConnect(TransportError.refused)
        sink.dropSession()
        try await waitUntil("开始等它回来") { !world.notes.notes(about: "cast.drop").isEmpty }
        sink.goOffline()
        try await waitUntil("清单里没有它了") { await controller.snapshot.receivers.rows.isEmpty }

        await rig.bluetoothSide.whenTold {
            world.clock.advance(by: CastController.receiverReturnLimit)
            await rig.untilTheCastIsGone()
        }
        await controller.stopCasting()

        let stopped = await controller.snapshot
        XCTAssertNil(stopped.session)
        XCTAssertEqual(stopped.lastEnding?.cause, .stoppedInApp, "是用户停的，不是等车机等到了点")

        // 车机又出现了：上次用的就是它，可用户点过停止。
        sink.failEveryConnect(nil)
        sink.holdConnects()
        defer { sink.releaseConnects() }
        sink.comeOnline()
        try await waitUntil("它又出现了：要么记了为什么不连，要么又投起来了") {
            world.notes.notes(about: "cast.auto.skipped").contains { $0["why"] == "stopped" }
                || world.notes.notes(about: "cast.start").count > 1
        }
        XCTAssertEqual(rig.starts, ["user"], "点了停止之后车机再出现，不自动连")
        let later = await controller.snapshot
        XCTAssertNil(later.session)
        await controller.stopCasting()
    }

    /// 新的一次投屏排着队等上一次收尾（首页上一行「正在连接」）时点了停止；叫蓝牙那一头停的那一下里，上一次的
    /// 收尾正好做完。停止返回之后快照里没有会话。原先那一行留着：排着队的那一头醒来、看到自己作废就走了，停止
    /// 这一头再往下已经没有收尾可等，谁也没去拿它——什么都没在连，首页却一直写着「正在连接」，再点停止也拿不掉。
    ///
    /// 排着队的那一次不是用户点出来的（点按是排着队一件一件办的，「点这台车」办完才轮到「停止」）：是等着的
    /// 那一台出现时正有一次投屏在投，另起任务去办的那一种。
    func testStoppingWhileACastQueuesBehindATeardownThatEndsMeanwhileLeavesNoSession() async throws {
        let rig = Rig()
        let row = try await rig.row()
        let (sink, world, controller) = (rig.sink, rig.world, rig.controller)
        await controller.cast(to: row)
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        // 它从清单里下线了（会话还连着）；用户改好热点、点了保存接着重试：等它出现。
        sink.goOffline()
        try await waitUntil("清单里没有它了") { await controller.snapshot.receivers.rows.isEmpty }
        await controller.castWhenListed(HeldSink.peer)
        // 它出现了：正投着的那一次被收掉（收尾停住），新的一次排着队等它。
        sink.holdTeardowns()
        sink.comeOnline()
        try await waitUntil("新的一次排着队等上一次收尾") {
            let snapshot = await controller.snapshot
            return snapshot.awaitedReceiver == nil && snapshot.session?.phase == .connecting
        }

        await rig.bluetoothSide.whenTold {
            sink.releaseTeardowns()
            for _ in 0..<5_000 where sink.teardowns == 0 {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            // 排着队的那一头醒来看过了：它要回控制器一趟，这里也去几趟、再让出去一会儿。
            for _ in 0..<20 { _ = await controller.intentsSoFar }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        await controller.stopCasting()

        let stopped = await controller.snapshot
        XCTAssertNil(stopped.session, "停止返回了，首页上不该还摆着排队的那一行")
        XCTAssertEqual(sink.teardowns, 1, "上一次的收尾是在停止的那一下里做完的")
        XCTAssertEqual(sink.connectsBegun, 1, "作废的那一次没有去连")
        XCTAssertEqual(rig.starts, ["user"])
        await controller.stopDiscovery()
    }
}
