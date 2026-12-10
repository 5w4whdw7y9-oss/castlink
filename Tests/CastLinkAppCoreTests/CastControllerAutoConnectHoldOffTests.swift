import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 「先不自动连」只管一直留在前台的那一段；App 从后台回到前台、重新打开，一律放开，照常自动连。
///
/// 留在前台的时候：上一次是以「确定再试也一样」的原因失败的——Wi‑Fi 名称对不上、车机的投屏软件没激活——这一台
/// 不自动连，快照里有原因（界面拿它说明为什么没有自动连），记录里有一笔 `cast.auto.skipped why=held`；按到
/// 用户动手：他点了投这一台、给这一台存了新的 Wi‑Fi（只放开「名称对不上」那一种）。别的「没开始成」也按着，
/// 要用户先做点什么的按到他动手，别的歇十分钟。
///
/// 点开 App（从后台回来、重新启动）：这些都不带到这一回——人工断开的十分钟也一样。只是界面一闪（没进过后台
/// 又报了一声「到前台」）的不算。
final class CastControllerAutoConnectHoldOffTests: XCTestCase {
    /// 控制器发出去的快照里最新的那一份。
    private final class LatestSnapshot: @unchecked Sendable {
        private let lock = NSLock()
        private var last: CastSnapshot?
        private var task: Task<Void, Never>?

        init(_ snapshots: AsyncStream<CastSnapshot>) {
            task = Task { [weak self] in
                for await snapshot in snapshots { self?.lock.withLock { self?.last = snapshot } }
            }
        }

        var latest: CastSnapshot? { lock.withLock { last } }
        func cancel() { task?.cancel() }
    }

    /// 一部手机：存储和接收端是同一份，App 可以「重开」（换一个新的控制器）。
    private struct Phone: Sendable {
        let world = World(picturesLater: true)
        let sink = HeldSink()
        let wall = TestWallClock()

        func launch() -> CastController {
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
            let wall = self.wall
            environment.wallClock = { wall.now }
            return CastController(environment)
        }

        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }
        var held: [String?] { world.notes.notes(about: "cast.auto.held").map { $0["why"] } }
        var released: [String?] { world.notes.notes(about: "cast.auto.released").map { $0["by"] } }
        /// 「本来该自动连、可是没连」的那几笔，写成 `held wifiNameMismatch` 这样（没带是哪一种的写 `-`）。
        var skipped: [String] {
            world.notes.notes(about: "cast.auto.skipped").map { "\($0["why"] ?? "?") \($0["held"] ?? "-")" }
        }
        var key: String { ReceiverInterfaceSize.key(for: HeldSink.peer) }

        /// 这一台此刻因为什么按着（快照里说的）。
        func holding(_ controller: CastController) async -> AutoConnectHoldOffs.Why? {
            await controller.snapshot.autoConnectHolds[key]
        }

        /// 用户投成一次（出了画面）再停：这一台是「上次用的」了。
        func castOnceAndStop(_ controller: CastController) async throws {
            await controller.startDiscovery()
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            try await castUntilThePictureIsOut(controller)
            await controller.stopCasting()
        }

        /// 用户点了投它，等到出画面。
        func castUntilThePictureIsOut(_ controller: CastController) async throws {
            let before = world.captures.count
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            let world = self.world
            try await waitUntil("内容源起来了") {
                world.captures.count == before + 1 && world.captures.latestSource?.isStarted == true
            }
            try await world.emitFrame(0)
            try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        }

        /// 用户再投一次，这一次内容源一帧画面没出就以这个原因结束了。
        ///
        /// 这一台的画面格式记着，所以这一次内容源是先起的。**等编排器接上了它再让它结束**：接上之前就结束的
        /// 话，编排器来接时看到它已经完了，会照平常的次序另起一个新的（`EarlySource.startOver`；只有「再试也
        /// 一样」的那两种原因不另起）——新的那一个没人去结束，这一次投屏就一直停在等画面上（挤着跑 400 遍
        /// 撞到 1 遍，等满 30 秒）。
        func castAndFail(_ controller: CastController, because ending: ContentSourceEnding) async throws {
            world.captures.planNextStart(.init(endsBecause: ending))
            let before = world.captures.count
            let attachedBefore = world.notes.notes(about: "cast.source.attach").count
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            let world = self.world
            try await waitUntil("内容源先起来了，编排器接上了它") {
                world.captures.count == before + 1 && world.captures.latestSource?.isStarted == true
                    && world.notes.notes(about: "cast.source.attach").count == attachedBefore + 1
            }
            world.captures.latestCapture?.finish()
            try await waitUntil("这一次没开始成") {
                let snapshot = await controller.snapshot
                return snapshot.session == nil && snapshot.lastFailure != nil
            }
        }

        /// 它下线、又出现（一直留在前台）。
        func theReceiverGoesAndComesBack(_ controller: CastController) async throws {
            sink.goOffline()
            try await waitUntil("下线了") { await controller.snapshot.receivers.rows.isEmpty }
            sink.comeOnline()
            try await waitUntil("又出现了") { await controller.snapshot.receivers.rows.count == 1 }
        }

        /// 重开 App：原来的那个控制器不再听接收端的动静（那个进程没了）；新的控制器开始找接收端，等它列
        /// 出来。它列出来的那份快照里，要自动连的话已经在连了（自动连是在接收端报上来的同一步里当场开始的）。
        /// 紧接着就重开，不隔时间。
        func relaunch(closing old: CastController) async throws -> CastController {
            await old.stopDiscovery()
            let controller = launch()
            await controller.startDiscovery()
            try await waitUntil("重开之后：接收端出现在列表里") {
                await controller.snapshot.receivers.rows.count == 1
            }
            return controller
        }
    }

    /// Wi‑Fi 名称对不上之后一直留在前台：这一台在列表里，不自动连，快照里写着为什么；它下线再出现、过了十分钟
    /// 也不连。用户自己点了投它：放开。
    func testAfterAWrongWiFiNameTheReceiverIsNotAutoConnectedWhileTheAppStaysInFrontUntilTheUserCastsToIt()
        async throws
    {
        let phone = Phone()
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)
        try await phone.castAndFail(controller, because: .wifiNameMismatch)
        XCTAssertEqual(phone.held, ["wifiNameMismatch"])
        let failed = await controller.snapshot
        XCTAssertEqual(failed.autoConnectHolds, [phone.key: .wifiNameMismatch])
        let connectsSoFar = phone.sink.connectsBegun
        let skippedSoFar = phone.skipped.count

        try await phone.theReceiverGoesAndComesBack(controller)
        let back = await controller.snapshot
        XCTAssertNil(back.session, "这一台按着，不自动连")
        XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar)
        XCTAssertEqual(
            Array(phone.skipped.dropFirst(skippedSoFar)), ["held wifiNameMismatch"],
            "记录里有一笔：它在列表里、没连，是因为按着")
        // 它在列表里的时候又被报了一遍：同一个原因不再记一笔。
        phone.sink.comeOnline()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(Array(phone.skipped.dropFirst(skippedSoFar)), ["held wifiNameMismatch"])
        // 过了十分钟：这一种要用户先改东西，照旧按着。没进过后台又报了一声「到前台」的也不放。
        phone.wall.passTheTenMinutesAfterAManualDisconnect()
        await controller.applicationWillEnterForeground()
        try await phone.theReceiverGoesAndComesBack(controller)
        XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar, "下线再出现也不连")
        XCTAssertEqual(phone.released, [])
        let later = await phone.holding(controller)
        XCTAssertEqual(later, .wifiNameMismatch)

        // 用户自己点了投它：点的那一下就放开，不等出画面。
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        let casting = await phone.holding(controller)
        XCTAssertNil(casting, "用户动了手：放开")
        XCTAssertEqual(phone.released, ["user"])
        try await waitUntil("内容源起来了") { phone.world.captures.latestSource?.isStarted == true }
        try await phone.world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
        XCTAssertEqual(phone.released, ["user"], "出画面那一下没有东西可放了，不再记一笔")
    }

    /// Wi‑Fi 名称对不上之后，用户给这一台存了新的 Wi‑Fi（界面存成之后叫 `carWiFiSaved(for:)`）：放开，快照里
    /// 那一项没了；不在这一下去连它。它下线再出现：自动连。给别的接收端存 Wi‑Fi 不放开这一台。
    func testSavingNewWiFiForTheReceiverReleasesItWithoutCastingRightAway() async throws {
        let phone = Phone()
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)
        try await phone.castAndFail(controller, because: .wifiNameMismatch)
        let connectsSoFar = phone.sink.connectsBegun

        await controller.carWiFiSaved(for: "easyconn.reverse|ANOTHER-CAR")
        let untouched = await phone.holding(controller)
        XCTAssertEqual(untouched, .wifiNameMismatch, "存的是另一台的：这一台照旧按着")
        XCTAssertEqual(phone.released, [])

        let published = PublishedSnapshots(controller.snapshots)
        try await waitUntil("界面订着的那条快照流上，按着的那一项在") {
            published.latest?.autoConnectHolds == [phone.key: .wifiNameMismatch]
        }
        await controller.carWiFiSaved(for: phone.key)
        XCTAssertEqual(phone.released, ["wifi"])
        let saved = await controller.snapshot
        XCTAssertEqual(saved.autoConnectHolds, [:], "快照跟着改了")
        try await waitUntil("放开的那一下当场推给界面一份（首页那一句跟着没了，不等别的事顺带带出来）") {
            published.latest?.autoConnectHolds == [:]
        }
        published.cancel()
        XCTAssertNil(saved.session, "只放开，不在存的这一下去连")
        XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar)

        // 它下线再出现：照常自动连——这两种只认记着原因的那一项，放开了就是放开了，不另按着。
        phone.sink.goOffline()
        try await waitUntil("下线了") { await controller.snapshot.receivers.rows.isEmpty }
        phone.sink.comeOnline()
        try await waitUntil("再出现：自动连上") {
            phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
        }
        await controller.stopCasting()
    }

    /// 车机的投屏软件没激活：一样按着、带着原因，它下线再出现不连（车机不再弹一遍）。这一种用户是在车那头
    /// 解决的，App 看不到——靠他自己点一次投它放开；给它存新的 Wi‑Fi 不放开这一种。
    func testAReceiverThatIsNotActivatedIsNotAutoConnectedWhileTheAppStaysInFrontUntilTheUserCastsToIt()
        async throws
    {
        let phone = Phone()
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)
        phone.sink.failNextConnect(SinkConnectError.receiverNotActivated)
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("没激活") { await controller.snapshot.lastFailure?.reason == .receiverNotActivated }
        XCTAssertEqual(phone.held, ["receiverNotActivated"])
        let connectsSoFar = phone.sink.connectsBegun

        try await phone.theReceiverGoesAndComesBack(controller)
        let back = await controller.snapshot
        XCTAssertNil(back.session)
        XCTAssertEqual(back.autoConnectHolds, [phone.key: .receiverNotActivated])
        XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar, "不自动连，车机不再弹一遍")

        // 给它存新的 Wi‑Fi 不放开这一种：改 Wi‑Fi 和激活没有关系，放开了只是让车机再弹一遍。
        await controller.carWiFiSaved(for: phone.key)
        let stillHeld = await phone.holding(controller)
        XCTAssertEqual(stillHeld, .receiverNotActivated)
        XCTAssertEqual(phone.released, [])

        // 用户在车那头激活好了，回来自己点一次：放开，这一次连得上。
        try await phone.castUntilThePictureIsOut(controller)
        let casting = await phone.holding(controller)
        XCTAssertNil(casting)
        XCTAssertEqual(phone.released, ["user"])
        await controller.stopCasting()
    }

    /// 别的「没开始成」不带原因（快照里没有那一项），一样按着：它下线再出现也不自动连。重新打开 App 照常
    /// 自动连。「密码多半不对」也是这样——名称密码都对、系统这一次就是没来连的也落在那一种里。
    func testAnyOtherCastThatNeverStartedIsHeldWithoutAReasonInTheSnapshot() async throws {
        for ending in [ContentSourceEnding.wifiCredentialsFailed, .phoneDidNotConnect] {
            let phone = Phone()
            let first = phone.launch()
            try await phone.castOnceAndStop(first)
            try await phone.castAndFail(first, because: ending)
            XCTAssertEqual(phone.held, [], "\(ending)")
            let failedRun = await first.snapshot
            XCTAssertEqual(failedRun.autoConnectHolds, [:], "\(ending)")
            let connectsSoFar = phone.sink.connectsBegun

            try await phone.theReceiverGoesAndComesBack(first)
            let sameRun = await first.snapshot
            XCTAssertNil(sameRun.session, "\(ending)")
            XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar, "\(ending)")

            let second = try await phone.relaunch(closing: first)
            try await waitUntil("\(ending)：重开之后自动连") {
                phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
            }
            await second.stopCasting()
        }
    }

    /// 一直留在前台、按到什么时候看原因。「密码多半不对」要用户先核对：过了十分钟它再出现也不自动连（每试
    /// 一次手机被从原来的网络上拉下来一回）。「手机系统不提供车载界面」这类不用他先做什么的：歇十分钟，之后
    /// 它再出现照旧自动连。
    func testOnlyAFailureTheUserMustFixKeepsTheReceiverHeldPastTenMinutes() async throws {
        XCTAssertTrue(CastFailure.Reason.wifiCredentialsFailed.holdsAutoConnectUntilTheUserActs)
        XCTAssertFalse(CastFailure.Reason.carPlayNotOffered.holdsAutoConnectUntilTheUserActs)
        for ending in [ContentSourceEnding.wifiCredentialsFailed, .carPlayNotOffered] {
            let phone = Phone()
            let first = phone.launch()
            try await phone.castOnceAndStop(first)
            try await phone.castAndFail(first, because: ending)
            let connectsSoFar = phone.sink.connectsBegun

            phone.wall.passTheTenMinutesAfterAManualDisconnect()
            phone.sink.goOffline()
            try await waitUntil("下线了") { await first.snapshot.receivers.rows.isEmpty }
            phone.sink.comeOnline()
            if ending == .wifiCredentialsFailed {
                try await waitUntil("又出现了") { await first.snapshot.receivers.rows.count == 1 }
                let later = await first.snapshot
                XCTAssertNil(later.session, "\(ending)：过了十分钟也不自动连")
                XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar, "\(ending)")
                XCTAssertEqual(phone.released, [], "\(ending)")
            } else {
                try await waitUntil("\(ending)：歇够十分钟，再出现就自动连") {
                    phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
                }
                XCTAssertEqual(phone.released, ["time"], "\(ending)")
                await first.stopCasting()
            }
        }
    }

    /// App 退到后台再回到前台：之前「先不自动连」的都放开，它在跟前就自己连上——带着原因按着的两种、要用户
    /// 先做点什么才按着的、人工断开的十分钟，一样。记一笔 `cast.auto.released by=foreground`，快照里那一项
    /// 没了。
    func testComingBackFromTheBackgroundLetsGoOfEveryHoldOffAndConnects() async throws {
        for why in ["wifiNameMismatch", "wifiCredentialsFailed", "stopped"] {
            let phone = Phone()
            let controller = phone.launch()
            try await phone.castOnceAndStop(controller)
            switch why {
            case "wifiNameMismatch": try await phone.castAndFail(controller, because: .wifiNameMismatch)
            case "wifiCredentialsFailed":
                try await phone.castAndFail(controller, because: .wifiCredentialsFailed)
            default: break
            }
            let connectsSoFar = phone.sink.connectsBegun
            try await phone.theReceiverGoesAndComesBack(controller)
            let held = await controller.snapshot
            XCTAssertNil(held.session, "前提：留在前台的时候它按着（\(why)）")
            XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar, why)

            await controller.applicationDidEnterBackground()
            XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar, "在后台不连（\(why)）")
            await controller.applicationWillEnterForeground()
            try await waitUntil("回到前台：自己连上（\(why)）") {
                phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
            }
            XCTAssertEqual(phone.released.last, "foreground", why)
            let back = await controller.snapshot
            XCTAssertEqual(back.autoConnectHolds, [:], why)
            await controller.stopCasting()
        }
    }

    /// 人工断开之后的那十分钟此刻还按不按着，快照里说（`autoConnectPausedByHand`）：点了停止之后按着；它不在
    /// 跟前、App 从后台回到前台，放开了——发出去的那一份快照里就不按着了（界面上「车机已停止投屏…十分钟内不会
    /// 自动连接」那两句跟着它收）。有一次投屏开始了也不按着。
    func testTheSnapshotSaysWhetherTheManualDisconnectStillHolds() async throws {
        let phone = Phone()
        let controller = phone.launch()
        let fresh = await controller.snapshot
        XCTAssertFalse(fresh.autoConnectPausedByHand, "没断开过：不按着")
        try await phone.castOnceAndStop(controller)
        let stopped = await controller.snapshot
        XCTAssertTrue(stopped.autoConnectPausedByHand, "点了停止：按着")

        phone.sink.goOffline()
        try await waitUntil("它不在跟前了") { await controller.snapshot.receivers.rows.isEmpty }
        let published = LatestSnapshot(controller.snapshots)
        defer { published.cancel() }
        await controller.applicationDidEnterBackground()
        await controller.applicationWillEnterForeground()
        try await waitUntil("回到前台：发出去的快照里不按着了") {
            published.latest?.autoConnectPausedByHand == false
        }
        XCTAssertEqual(phone.released.last, "foreground")

        phone.sink.comeOnline()
        try await waitUntil("它回来了，自己连上") { phone.starts.last == "auto" }
        await controller.stopCasting()
        let again = await controller.snapshot
        XCTAssertTrue(again.autoConnectPausedByHand, "又点了停止：又按着")
        try await phone.castUntilThePictureIsOut(controller)
        let casting = await controller.snapshot
        XCTAssertFalse(casting.autoConnectPausedByHand, "他自己又点了投：不按着")
        await controller.stopCasting()
    }

    /// 重新打开 App：上一次运行里按着的、人工断开的那十分钟都不带过来——刚点了停止就重开，它在跟前照样自己
    /// 连上；带着原因按着的那一台重开之后快照里没有那一项，也自己连。
    func testReopeningTheAppConnectsByItselfWhateverWasHeldBefore() async throws {
        for why in ["stopped", "wifiNameMismatch"] {
            let phone = Phone()
            let first = phone.launch()
            try await phone.castOnceAndStop(first)
            if why == "wifiNameMismatch" { try await phone.castAndFail(first, because: .wifiNameMismatch) }
            let connectsSoFar = phone.sink.connectsBegun

            let second = try await phone.relaunch(closing: first)
            try await waitUntil("重开：自己连上（\(why)）") {
                phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
            }
            let relaunched = await second.snapshot
            XCTAssertEqual(relaunched.autoConnectHolds, [:], why)
            await second.stopCasting()
        }
    }

    /// 这几样都不往存储里写：带着原因按着、人工断开之后，存储里没有多出它们的键。
    func testNothingAboutHoldingOffIsWrittenToStorage() async throws {
        let phone = Phone()
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)
        try await phone.castAndFail(controller, because: .wifiNameMismatch)
        let held = await phone.holding(controller)
        XCTAssertEqual(held, .wifiNameMismatch, "前提：按着")
        for key in ["castlink.manualDisconnect", "castlink.autoConnectHeldOff"] {
            XCTAssertNil(phone.world.store.data(forKey: key), key)
        }
    }
}

/// 界面订着的那条快照流上最近到的一份。
private final class PublishedSnapshots: @unchecked Sendable {
    private let lock = NSLock()
    private var last: CastSnapshot?
    private var task: Task<Void, Never>?

    init(_ snapshots: AsyncStream<CastSnapshot>) {
        task = Task { [weak self] in
            for await snapshot in snapshots { self?.lock.withLock { self?.last = snapshot } }
        }
    }

    var latest: CastSnapshot? { lock.withLock { last } }
    func cancel() { task?.cancel() }
}
