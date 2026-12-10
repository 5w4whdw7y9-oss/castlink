import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 用例自己拨的墙上的钟。
private final class WallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date { lock.withLock { current } }
    func advance(minutes: Double) { lock.withLock { current += minutes * 60 } }
}

private let onTheCarsWiFi = LocalAddress(interfaceName: "en0", address: "192.168.43.12", prefixLength: 24)
private let cellular = LocalAddress(interfaceName: "pdp_ip0", address: "10.20.30.40", prefixLength: 32)

/// 一直留在前台的时候：人工断开（点了停止）之后**十分钟之内**不自动连，满了恢复——**只看时间**，这期间手机
/// 的网络动没动过不看。上一次自己结束、换过投屏协议（膛退着、没在投）也是满十分钟、重新开始找时恢复；没
/// 开始成的那一台歇十分钟。
///
/// 这十分钟只管一直留在前台的那一段：退到后台再回来、重新打开 App，照常自动连（「点开 App 就是要连」，见
/// `CastControllerAutoConnectHoldOffTests`）。
final class CastControllerAutoConnectAfterStopTests: XCTestCase {
    private struct Rig: Sendable {
        let world: World
        let sink = HeldSink()
        let other = SelfSizedSink()
        let wall = WallClock()
        let addresses = VirtualLocalAddresses([onTheCarsWiFi, cellular])
        let environment: CastEnvironment
        let controller: CastController

        init(picturesLater: Bool = false) {
            world = World(picturesLater: picturesLater)
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink, other], sources: world.sources, store: world.store,
                localAddresses: addresses)
            let wall = self.wall
            environment.wallClock = { wall.now }
            self.environment = environment
            controller = CastController(environment)
        }

        /// App 被系统收掉再打开：同一份存储、同一只墙上的钟，控制器是新的。
        func relaunched() -> CastController { CastController(environment) }

        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }
        var rearmed: [String?] { world.notes.notes(about: "cast.auto.rearmed").map { $0["why"] } }
        /// 没自动连的每一笔：为什么、是哪一种人工断开之后。
        var skipped: [String] {
            world.notes.notes(about: "cast.auto.skipped").map { "\($0["why"] ?? "") \($0["after"] ?? "")" }
        }
        /// 到点放开的每一笔：凭什么、是什么之后、过了多少毫秒。
        var released: [String] {
            world.notes.notes(about: "cast.auto.released").map {
                "\($0["by"] ?? "") \($0["after"] ?? "") \($0["afterMs"] ?? "")"
            }
        }

        /// 用户自己投成一次（出了画面）：这一台是「上次用的」了。
        func castUntilStreaming() async throws {
            let (controller, world) = (self.controller, self.world)
            await controller.startDiscovery()
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(0)
            try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        }

        /// App 一直在前台：车机下线，过一阵又出现（人下车再上车、车机重启了投屏应用）。它重新列出的那份快照
        /// 里，要自动连的话已经在连了。
        func theCarGoesAndComesBack(afterMinutes minutes: Double, _ meanwhile: () -> Void = {}) async throws {
            let controller = self.controller
            sink.goOffline()
            try await waitUntil("车机下线了") { await controller.snapshot.receivers.rows.isEmpty }
            wall.advance(minutes: minutes)
            meanwhile()
            sink.comeOnline()
            try await waitUntil("车机又出现了") { await controller.snapshot.receivers.rows.count == 1 }
        }

        /// App 一直在前台，车机一直在清单里：过一阵用户在界面上重新找一遍，等它重新列出。
        func searchAgain(afterMinutes minutes: Double) async throws {
            let controller = self.controller
            wall.advance(minutes: minutes)
            await controller.startDiscovery()
            try await waitUntil("重新找：接收端重新列出") { await controller.snapshot.receivers.rows.count == 1 }
        }

        func waitUntilConnectedAgain(_ what: String, connects: Int) async throws {
            let (sink, world, controller) = (self.sink, self.world, self.controller)
            try await waitUntil(what) {
                sink.connects == connects && world.captures.latestSource?.isStarted == true
            }
            try await world.emitFrame(0)
            try await waitUntil("\(what)，出画面了") { isStreaming(await controller.snapshot) }
        }
    }

    /// 停 → 一直在前台，11 分钟后车机下线又出现：自动连。
    func testElevenMinutesAfterAStopTheLastReceiverIsConnectedAutomaticallyAgain() async throws {
        let rig = Rig()
        try await rig.castUntilStreaming()
        await rig.controller.stopCasting()

        try await rig.theCarGoesAndComesBack(afterMinutes: 11)
        try await rig.waitUntilConnectedAgain("自动连上了", connects: 2)
        XCTAssertEqual(rig.starts, ["user", "auto"])
        let note = try XCTUnwrap(rig.world.notes.notes(about: "cast.auto.rearmed").first)
        XCTAssertEqual([note["why"], note["afterMs"]], ["idle", "660000"])
        await rig.controller.stopCasting()
    }

    /// 停 → 一直在前台，2 分钟后车机下线又出现：不连（喊停还算数）。再过 9 分钟它又来一回：连。
    func testTwoMinutesAfterAStopTheStopStillHolds() async throws {
        let rig = Rig()
        try await rig.castUntilStreaming()
        await rig.controller.stopCasting()

        try await rig.theCarGoesAndComesBack(afterMinutes: 2)
        let back = await rig.controller.snapshot
        XCTAssertNil(back.session, "不到 10 分钟：不自动连")
        XCTAssertEqual(rig.sink.connectsBegun, 1)
        XCTAssertEqual(rig.rearmed, [])
        XCTAssertEqual(rig.skipped, ["stopped stop"], "记了为什么没连、是哪一种断开")

        try await rig.theCarGoesAndComesBack(afterMinutes: 9)
        try await rig.waitUntilConnectedAgain("从点停止算起满了 10 分钟：自动连上了", connects: 2)
        XCTAssertEqual(rig.starts, ["user", "auto"])
        XCTAssertEqual(rig.released, ["time stop 660000"])
        await rig.controller.stopCasting()
    }

    /// 只看时间：停 → 2 分钟里手机换过网（Wi‑Fi 的地址和点停止那一刻不一样了、没了又回来）——不连。原先
    /// 「网动过」就当人下过车、马上恢复，网闪一下点了停止的又自己投起来。满了 10 分钟它再出现：连。
    func testAChangeOfNetworkWithinTenMinutesOfAStopDoesNotBringAutoConnectBack() async throws {
        let rig = Rig()
        try await rig.castUntilStreaming()
        await rig.controller.stopCasting()

        try await rig.theCarGoesAndComesBack(afterMinutes: 1) {
            rig.addresses.set([
                LocalAddress(interfaceName: "en0", address: "192.168.43.57", prefixLength: 24), cellular,
            ])
        }
        var back = await rig.controller.snapshot
        XCTAssertNil(back.session, "换了一个地址：不算数")
        try await rig.theCarGoesAndComesBack(afterMinutes: 1) { rig.addresses.set([cellular]) }
        back = await rig.controller.snapshot
        XCTAssertNil(back.session, "Wi‑Fi 没了：不算数")
        try await rig.theCarGoesAndComesBack(afterMinutes: 1) {
            rig.addresses.set([onTheCarsWiFi, cellular])
        }
        back = await rig.controller.snapshot
        XCTAssertNil(back.session, "又回来了：也不算数")
        XCTAssertEqual(rig.sink.connectsBegun, 1)
        XCTAssertEqual(rig.rearmed, [])
        XCTAssertEqual(rig.released, [])

        try await rig.theCarGoesAndComesBack(afterMinutes: 7)
        try await rig.waitUntilConnectedAgain("满了 10 分钟：自动连上了", connects: 2)
        XCTAssertEqual(rig.starts, ["user", "auto"])
        XCTAssertEqual(rig.rearmed, ["idle"])
        await rig.controller.stopCasting()
    }

    /// 点过停止这件事不跨重开：停 → App 被系统收掉 → 马上再打开，车机在——自动连（点开 App 就是要连）。也不
    /// 往存储里留东西。
    func testAStopIsNotCarriedAcrossARelaunch() async throws {
        let rig = Rig()
        try await rig.castUntilStreaming()
        await rig.controller.stopCasting()
        await rig.controller.stopDiscovery()
        XCTAssertNil(rig.world.store.data(forKey: "castlink.manualDisconnect"), "人工断开的那一刻不存盘")

        let second = rig.relaunched()
        await second.startDiscovery()
        try await waitUntil("刚停就重开：自动连上了") { rig.starts == ["user", "auto"] }
        XCTAssertEqual(rig.skipped, [])
        await second.stopCasting()
    }

    /// 退到后台再回来也一样：停了才 2 分钟，切出去再回来，车机在——自动连，记一笔是回到前台放开的。没进过
    /// 后台、只是又报了一声「到前台」的不算。
    func testComingBackFromTheBackgroundRightAfterAStopConnectsByItself() async throws {
        let rig = Rig()
        let controller = rig.controller
        try await rig.castUntilStreaming()
        await controller.stopCasting()

        rig.wall.advance(minutes: 2)
        await controller.applicationWillEnterForeground()
        try await rig.theCarGoesAndComesBack(afterMinutes: 0)
        let front = await controller.snapshot
        XCTAssertNil(front.session, "一直在前台：喊停还算数")
        XCTAssertEqual(rig.sink.connectsBegun, 1)

        await controller.applicationDidEnterBackground()
        await controller.applicationWillEnterForeground()
        try await rig.waitUntilConnectedAgain("切出去再回来：自动连上了", connects: 2)
        XCTAssertEqual(rig.starts, ["user", "auto"])
        XCTAssertEqual(rig.released, ["foreground  "])
        await controller.stopCasting()
    }

    /// 这一台的「自动连接」从关拨到开，它就在清单里、没在投（上一次是内容自己结束的，不是人工断开）：当场连，
    /// 不等它下一次出现。
    func testSwitchingAutoConnectOnConnectsTheListedCarAtOnce() async throws {
        let rig = Rig()
        try await rig.castUntilStreaming()
        rig.world.captures.latestCapture?.finish()
        try await waitUntil("内容自己结束了") { await rig.controller.snapshot.session == nil }
        let key = ReceiverInterfaceSize.key(for: HeldSink.peer)
        await rig.controller.setCarAutoConnect(false, for: key)
        let off = await rig.controller.snapshot
        XCTAssertNil(off.session)

        await rig.controller.setCarAutoConnect(true, for: key)
        try await rig.waitUntilConnectedAgain("拨开的那一下就连上了", connects: 2)
        XCTAssertEqual(rig.starts, ["user", "auto"])
        await rig.controller.stopCasting()
    }

    /// 人工断开之后的 10 分钟里把开关关了又拨开：不连（记一笔为什么）。满了 10 分钟再拨开：当场连。
    func testSwitchingAutoConnectOnWithinTenMinutesOfAStopDoesNotConnect() async throws {
        let rig = Rig()
        try await rig.castUntilStreaming()
        await rig.controller.stopCasting()
        let key = ReceiverInterfaceSize.key(for: HeldSink.peer)

        await rig.controller.setCarAutoConnect(false, for: key)
        rig.wall.advance(minutes: 2)
        await rig.controller.setCarAutoConnect(true, for: key)
        let held = await rig.controller.snapshot
        XCTAssertNil(held.session, "点停止才 2 分钟：拨开也不连")
        XCTAssertEqual(rig.sink.connectsBegun, 1)
        XCTAssertEqual(rig.skipped.last, "stopped stop")

        await rig.controller.setCarAutoConnect(false, for: key)
        rig.wall.advance(minutes: 9)
        await rig.controller.setCarAutoConnect(true, for: key)
        try await rig.waitUntilConnectedAgain("满了 10 分钟拨开：连上了", connects: 2)
        XCTAssertEqual(rig.starts, ["user", "auto"])
        XCTAssertEqual(rig.released, ["time stop 660000"])
        await rig.controller.stopCasting()
    }

    /// 墙上的钟没动（用户拨过、或者说不准），程序的钟走满了 10 分钟：也算满。
    func testTenMinutesOnTheProgramClockCountToo() async throws {
        let rig = Rig()
        try await rig.castUntilStreaming()
        await rig.controller.stopCasting()

        try await rig.theCarGoesAndComesBack(afterMinutes: 0) {
            rig.world.clock.advance(by: CastController.idleLongEnoughToRearm)
        }
        try await rig.waitUntilConnectedAgain("自动连上了", connects: 2)
        XCTAssertEqual(rig.rearmed, ["idle"])
        await rig.controller.stopCasting()
    }

    /// 不是用户停的、自己结束的那一次（内容投完了），车机一直在清单里、App 一直在前台：从它结束的那一刻
    /// 算起，满 10 分钟之后重新找一遍就自动连；投着的那 30 分钟不算在里面——结束之后 2 分钟重新找不连。
    func testTheTenMinutesAreCountedFromWhenTheCastEndedNotFromWhenItBegan() async throws {
        let rig = Rig()
        try await rig.castUntilStreaming()
        rig.wall.advance(minutes: 30)
        rig.world.captures.latestCapture?.finish()
        try await waitUntil("内容自己结束了") { await rig.controller.snapshot.session == nil }

        try await rig.searchAgain(afterMinutes: 2)
        let back = await rig.controller.snapshot
        XCTAssertNil(back.session, "结束才 2 分钟：不自动连")
        XCTAssertEqual(rig.sink.connectsBegun, 1)

        try await rig.searchAgain(afterMinutes: 9)
        try await rig.waitUntilConnectedAgain("结束满 10 分钟：自动连上了", connects: 2)
        XCTAssertEqual(rig.starts, ["user", "auto"])
        XCTAssertEqual(rig.rearmed, ["idle"])
        await rig.controller.stopCasting()
    }

    /// 上一次是没开始成（内容源一帧画面没出就结束了，说不出原因——不是要用户先做点什么的那几种）：这一台歇
    /// 十分钟。一直在前台，2 分钟后它下线又出现不连；满了十分钟它再出现照旧自动连——不因为上一次没成一直
    /// 不连。
    func testAReceiverWhoseLastCastNeverStartedRestsTenMinutesAndIsThenConnectedAgain() async throws {
        let rig = Rig(picturesLater: true)
        let (controller, world, sink) = (rig.controller, rig.world, rig.sink)
        try await rig.castUntilStreaming()
        await controller.stopCasting()
        // 用户再投一次，这一次没开始成。这一台的画面格式记着，内容源是先起的：等编排器**接上了它**再让它
        // 结束。只等「连上了、内容源起来了」不够——连上之后编排器才来接，接之前它就结束的话，编排器会照平常
        // 的次序另起一个新的（`EarlySource.startOver`），新的那一个没人去结束，这一次投屏就一直停在等画面上
        // （快等、挤着跑 100 遍撞到 13 遍，等满 30 秒；平常等的那 5 毫秒正好把这一段盖过去了）。
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("连上了，内容源起来了、编排器接上了它，在等第一帧") {
            sink.connects == 2 && world.captures.latestSource?.isStarted == true
                && world.notes.notes(about: "cast.source.attach").count == 1
        }
        world.captures.latestCapture?.finish()
        try await waitUntil("没开始成") { await controller.snapshot.lastFailure != nil }
        let failed = await controller.snapshot
        XCTAssertEqual(failed.lastFailure?.reason.meansCastNeverStarted, true, "前提")
        XCTAssertEqual(
            failed.lastFailure?.reason.holdsAutoConnectUntilTheUserActs, false, "前提：不是要用户先做点什么的那几种")

        try await rig.theCarGoesAndComesBack(afterMinutes: 2)
        let early = await controller.snapshot
        XCTAssertNil(early.session, "没成才 2 分钟：这一台按着，不自动连")
        XCTAssertEqual(sink.connectsBegun, 2)
        XCTAssertEqual(rig.released, [])

        try await rig.theCarGoesAndComesBack(afterMinutes: 9)
        try await waitUntil("歇够十分钟：自动连上了") { rig.starts == ["user", "user", "auto"] }
        XCTAssertEqual(rig.released, ["time failed 660000"])
        await controller.stopCasting()
    }

    /// 在设置里换了投屏协议（那一下也退膛）再换回来，App 一直在前台：一样，满 10 分钟之后重新找一遍自动连；
    /// 没满不连。
    func testAfterSwitchingProtocolsTheSameTenMinutesApply() async throws {
        let rig = Rig()
        let controller = rig.controller
        try await rig.castUntilStreaming()
        rig.world.captures.latestCapture?.finish()
        try await waitUntil("内容自己结束了") { await controller.snapshot.session == nil }
        rig.wall.advance(minutes: 60)

        var settings = await controller.snapshot.settings
        settings.preferredReceiverProtocol = rig.other.id.raw
        await controller.updateSettings(settings)
        settings.preferredReceiverProtocol = rig.sink.id.raw
        await controller.updateSettings(settings)
        try await waitUntil("换回来：接收端重新列出") { await controller.snapshot.receivers.rows.count == 1 }
        let switched = await controller.snapshot
        XCTAssertNil(switched.session, "换协议的那一下不自动开投")

        try await rig.searchAgain(afterMinutes: 2)
        let back = await controller.snapshot
        XCTAssertNil(back.session, "换完才 2 分钟：不自动连")
        XCTAssertEqual(rig.sink.connectsBegun, 1)

        try await rig.searchAgain(afterMinutes: 9)
        try await rig.waitUntilConnectedAgain("换完满 10 分钟：自动连上了", connects: 2)
        await controller.stopCasting()
    }
}
