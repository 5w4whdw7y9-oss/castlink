import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 包着仿真的连通性监听：控制器说「这一次投完了」的那一下（`castUses(nil)`，收场时当场说的头几句之一）
/// 做用例交代的事——在控制器收场的那一步里插一脚。
private final class LinkWithAHookAtTheEndOfACast: ConnectivityMonitor, @unchecked Sendable {
    let inner = VirtualConnectivityMonitor(initial: .up)
    private let lock = NSLock()
    private var whenTheCastEnds: (@Sendable () -> Void)?
    private var hooksRun = 0

    /// 钩子跑过几回（用例拿它确认那一脚真的插进去了）。
    var timesTheHookRan: Int { lock.withLock { hooksRun } }

    var events: AsyncStream<LinkConnectivity> { inner.events }
    func current() -> LinkConnectivity { inner.current() }

    func castUses(_ endpoint: TransportEndpoint?) {
        guard endpoint == nil else { return }
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { whenTheCastEnds = nil }
            if whenTheCastEnds != nil { hooksRun += 1 }
            return whenTheCastEnds
        }
        hook?()
    }

    func whenTheCastEnds(_ hook: @escaping @Sendable () -> Void) { lock.withLock { whenTheCastEnds = hook } }
}

/// 定下「这一次投屏到此为止」（用户点了停止、等接收端等到了点）的那一刻，这一次投屏的任务当场取消——不是
/// 等收尾那个另起的任务起来之后才取消。差的那一点工夫里它还活着：正等着的网络偏偏这时回来，它会再去连一下
/// 接收端才被叫停（「结束」都记了，车机却又被邀请了一回）。
///
/// 摆法：这一次投屏正等着网络回来；在控制器收场的那一步里（它说「投完了」的那一下）把网络拨回来，并且在那
/// 一步里多待 0.3 秒——还没被取消的话，这工夫够它醒来、去连接收端。
///
/// 看两样：接收端有没有被多连一次；这一次投屏有没有「醒过来」（记录里有没有 `link.restored`——被取消了的
/// 等到的是取消，不是「网络回来了」）。头一条（还没连上过、等网络好去首连）两样都是摆死的：编排器从「网络
/// 回来了」到去连，中间不用回控制器，没被取消的话必在那 0.3 秒里连上。后两条（出过画面之后断了、等网络好去
/// 重连）摆死的只有「醒没醒过来」：重连之前编排器要先回控制器问一句接收端现在的地址，那一问排在控制器收场
/// 这一步后面，去不去得成那一次连接，要和随后才起来的收尾任务赛跑（挤着跑 1200 遍里撞到过 3 遍）。
final class CastControllerEndingCancelsAtOnceTests: XCTestCase {
    private struct Rig: Sendable {
        let link = LinkWithAHookAtTheEndOfACast()
        let world: World
        let sink = HeldSink()
        let controller: CastController

        init() {
            world = World(connectivity: link)
            controller = CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store))
        }

        /// 投起来、出一帧画面，然后网络断了：这一次投屏在等网络回来。
        func castThenLoseTheLink() async throws {
            await controller.startDiscovery()
            let (controller, world) = (self.controller, self.world)
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(0)
            try await waitUntil("第一帧画面到了接收端那一头") {
                world.notes.notes(about: "cast.picture.first").count == 1
            }
            link.inner.set(.down)
            try await waitUntil("在等网络回来") {
                guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
                return true
            }
        }

        /// 控制器收场的那一步里：网络回来，并且在那一步里多待一会儿，看这一次投屏趁这工夫去不去连接收端。
        func bringTheLinkBackTheMomentTheCastEnds() {
            let (link, sink) = (self.link, self.sink)
            let connectsBefore = sink.connectsBegun
            link.whenTheCastEnds {
                link.inner.set(.up)
                let deadline = Date().addingTimeInterval(0.3)
                while sink.connectsBegun == connectsBefore, Date() < deadline { usleep(1000) }
            }
        }
    }

    /// 一开始就没有网络、这一次投屏在等网络好去首连；用户点了停止的那一刻网络正好回来：一下都不去连接收端。
    func testAStopBeforeTheFirstConnectIsNotFollowedByAConnectEvenIfTheLinkReturnsThatInstant() async throws {
        let rig = Rig()
        rig.link.inner.set(.down)
        await rig.controller.startDiscovery()
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("在等网络好去首连") {
            guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        XCTAssertEqual(sink.connectsBegun, 0)
        rig.bringTheLinkBackTheMomentTheCastEnds()

        await controller.stopCasting()
        XCTAssertEqual(rig.link.timesTheHookRan, 1, "前提——网络是在控制器收场的那一步里回来的")
        XCTAssertEqual(sink.connectsBegun, 0, "点了停止：这一次投屏当场取消，一下都不去连")
        XCTAssertEqual(rig.world.notes.notes(about: "link.restored").count, 0, "它没等到「网络回来了」就收手了")
    }

    /// 出过画面之后断了网、在等网络好去重连；用户点了停止的那一刻网络正好回来：一下都不再去连接收端。
    func testAStopIsNotFollowedByOneMoreConnectEvenIfTheLinkReturnsThatInstant() async throws {
        let rig = Rig()
        try await rig.castThenLoseTheLink()
        XCTAssertEqual(rig.sink.connectsBegun, 1)
        rig.bringTheLinkBackTheMomentTheCastEnds()

        await rig.controller.stopCasting()
        XCTAssertEqual(rig.link.timesTheHookRan, 1, "前提——网络是在控制器收场的那一步里回来的")
        XCTAssertEqual(rig.sink.connectsBegun, 1, "点了停止：这一次投屏当场取消，不再去连")
        XCTAssertEqual(rig.world.notes.notes(about: "link.restored").count, 0, "它没等到「网络回来了」就收手了")
    }

    /// 等接收端等到了点的那一刻网络正好回来：收这一次，不再拿它去连一下。
    func testTheLimitEndingIsNotFollowedByOneMoreConnectEvenIfTheLinkReturnsThatInstant() async throws {
        let rig = Rig()
        try await rig.castThenLoseTheLink()
        rig.bringTheLinkBackTheMomentTheCastEnds()

        rig.world.clock.advance(by: CastController.receiverReturnLimit)
        let controller = rig.controller
        try await waitUntil("这一次投屏结束了") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding?.cause == .receiverDidNotReturn
        }
        await controller.stopCasting()
        XCTAssertEqual(rig.link.timesTheHookRan, 1, "前提——网络是在控制器收场的那一步里回来的")
        XCTAssertEqual(rig.sink.connectsBegun, 1, "到点收了：不再拿这一次去连")
        XCTAssertEqual(rig.world.notes.notes(about: "link.restored").count, 0, "它没等到「网络回来了」就收手了")
    }
}
