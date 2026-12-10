import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 配件证书此刻是什么情形（`AccessoryIdentityStatus`），控制器这一头：
/// 快照里有这一项；起来时、回到前台、每次开投之前、界面说「导入 / 移除了」的那一下
/// 各重读一遍；拿不出证书的时候上次用的接收端出现不自动连（连了也是当场失败一遍），拿得出来了就补看一眼。
///
/// **组合根没接这件事的时候，和没有这回事一样**——头一条用例钉的就是这一句。
///
/// 这里的「证书」只是用例手里的一个会变的值；真的那一套怎么存、怎么读不归这里。真手机上没验过。
final class CastControllerAccessoryIdentityTests: XCTestCase {
    /// 用例手里的那个会变的值，和控制器问了几回。
    private final class Identity: @unchecked Sendable {
        private let lock = NSLock()
        private var status: AccessoryIdentityStatus
        private var asked = 0

        init(_ status: AccessoryIdentityStatus) { self.status = status }

        func become(_ status: AccessoryIdentityStatus) { lock.withLock { self.status = status } }
        var timesAsked: Int { lock.withLock { asked } }

        func current() -> AccessoryIdentityStatus {
            lock.withLock {
                asked += 1
                return status
            }
        }
    }

    /// 一部手机：存储和接收端是同一份，App 可以「重开」（换一个新的控制器）。`identity` 不给就是组合根没接这件事。
    private struct Phone: Sendable {
        let world = World(picturesLater: true)
        let sink = HeldSink()
        let identity: Identity?
        let wall = TestWallClock()

        func launch() -> CastController {
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
            if let identity { environment.accessoryIdentity = { identity.current() } }
            let wall = self.wall
            environment.wallClock = { wall.now }
            return CastController(environment)
        }

        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }
        var skipped: [String?] { world.notes.notes(about: "cast.auto.skipped").map { $0["why"] } }
        var statuses: [String?] { world.notes.notes(about: "cast.identity").map { $0["status"] } }
        var released: [String?] { world.notes.notes(about: "cast.auto.released").map { $0["by"] } }
        /// 证书这一头放开的那几笔各是哪一句放的：`replaced`（界面说换过了）/ `readable`（只是再看一眼）。
        var releasedAfter: [String?] { world.notes.notes(about: "cast.auto.released").map { $0["after"] } }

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

        /// 用户点了投它，内容源一帧没出就结束、说是 `ending`：这一次没开始成。等编排器接上了先起的那个内容源
        /// 再让它结束——接之前就结束的话，编排器接的那一下会另起一个新的，没人去结束它。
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

        /// 接收端下线、再出现。再出现的那份快照里，要自动连的话已经在连了。
        func theReceiverGoesAwayAndComesBack(_ controller: CastController) async throws {
            sink.goOffline()
            try await waitUntil("下线了") { await controller.snapshot.receivers.rows.isEmpty }
            sink.comeOnline()
            try await waitUntil("又出现了") { await controller.snapshot.receivers.rows.count == 1 }
        }

        /// 重开 App：原来的那个控制器不再听接收端的动静；新的开始找接收端，等它列出来。它列出来的那份快照里，
        /// 要自动连的话已经在连了（自动连是在接收端报上来的同一步里当场开始的）。重开是十分钟之后的事：之前
        /// 点过的停止不再按着。
        func relaunch(closing old: CastController) async throws -> CastController {
            await old.stopDiscovery()
            wall.passTheTenMinutesAfterAManualDisconnect()
            let controller = launch()
            await controller.startDiscovery()
            try await waitUntil("重开之后：接收端出现在列表里") {
                await controller.snapshot.receivers.rows.count == 1
            }
            return controller
        }
    }

    private static let imported = AccessoryIdentityStatus.imported(
        validFrom: Date(timeIntervalSince1970: 1_700_000_000),
        validUntil: Date(timeIntervalSince1970: 1_900_000_000))

    /// 组合根没接这件事：快照里那一项是空的，什么都不记，上次用的接收端照常自动连；界面叫那一句也什么都不发生。
    func testWithoutTheHookItIsAsIfThereWereNoSuchThing() async throws {
        let phone = Phone(identity: nil)
        let first = phone.launch()
        let atLaunch = await first.snapshot
        XCTAssertNil(atLaunch.accessoryIdentity)
        try await phone.castOnceAndStop(first)
        let connectsSoFar = phone.sink.connectsBegun

        let second = try await phone.relaunch(closing: first)
        try await waitUntil("重开：照常自动连") {
            phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
        }
        await second.accessoryIdentityChanged()
        await second.applicationWillEnterForeground()
        let after = await second.snapshot
        XCTAssertNil(after.accessoryIdentity)
        XCTAssertEqual(phone.statuses, [], "没有这回事：一笔都不记")
        XCTAssertEqual(phone.skipped, [])
        await second.stopCasting()
    }

    /// 接了、证书拿得出来（安装包带着的）：快照里起来时就有，记一笔，自动连照常；问到的没变就不再记。
    func testAUsableIdentityIsShownFromTheStartAndHoldsNothingBack() async throws {
        let phone = Phone(identity: Identity(.bundled))
        let first = phone.launch()
        let atLaunch = await first.snapshot
        XCTAssertEqual(atLaunch.accessoryIdentity, .bundled)
        XCTAssertEqual(phone.statuses, ["bundled"])
        try await phone.castOnceAndStop(first)
        let connectsSoFar = phone.sink.connectsBegun

        let second = try await phone.relaunch(closing: first)
        try await waitUntil("重开：照常自动连") {
            phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
        }
        await second.accessoryIdentityChanged()
        XCTAssertEqual(phone.statuses, ["bundled", "bundled"], "两次起来各记一笔；问到的没变不再记")
        XCTAssertEqual(phone.skipped, [])
        await second.stopCasting()
    }

    /// 没有证书：上次用的接收端在列表里也不自动连，记一笔 `no_identity`（同一个原因只记一次）。界面说「导入了」
    /// 的那一下：快照跟着变、当场推一份，那台接收端就在列表里——这就连它，不用等它下线再出现。
    func testWithNoIdentityTheLastUsedReceiverIsNotAutoConnectedUntilOneIsImported() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let first = phone.launch()
        try await phone.castOnceAndStop(first)
        let connectsSoFar = phone.sink.connectsBegun

        identity.become(.missing)
        let second = try await phone.relaunch(closing: first)
        let relaunched = await second.snapshot
        XCTAssertNil(relaunched.session, "没有证书：不自动连")
        XCTAssertEqual(relaunched.accessoryIdentity, .missing)
        XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar)
        XCTAssertEqual(phone.skipped, ["no_identity"])
        XCTAssertEqual(phone.statuses, ["imported", "missing"])
        // 它在列表里的时候又被报了一遍：同一个原因不再记一笔。
        phone.sink.comeOnline()
        phone.sink.goOffline()
        try await waitUntil("下线了") { await second.snapshot.receivers.rows.isEmpty }
        XCTAssertEqual(phone.skipped, ["no_identity"])
        phone.sink.comeOnline()
        try await waitUntil("又出现了") { await second.snapshot.receivers.rows.count == 1 }
        XCTAssertEqual(phone.skipped, ["no_identity", "no_identity"], "下线再出现是另一回：照样不连，再记一笔")
        XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar)

        let published = PublishedSnapshots(second.snapshots)
        try await waitUntil("界面订着的那条快照流上是「没有」") { published.latest?.accessoryIdentity == .missing }
        identity.become(Self.imported)
        await second.accessoryIdentityChanged()
        try await waitUntil("导入了：补看一眼，这就自动连上") {
            phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
        }
        try await waitUntil("导入的那一下当场推给界面一份") {
            published.latest?.accessoryIdentity == Self.imported
        }
        XCTAssertEqual(phone.statuses, ["imported", "missing", "imported"])
        published.cancel()
        await second.stopCasting()
    }

    /// 没人说「导入了」，证书自己拿得出来了（别处写进去的、手机解锁了）：那台接收端下一次报上来时当场就连
    /// ——自动连之前问的是此刻的，不是上一回记着的。
    func testTheNextTimeTheReceiverIsReportedTheIdentityIsAskedAfresh() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let first = phone.launch()
        try await phone.castOnceAndStop(first)
        let connectsSoFar = phone.sink.connectsBegun

        identity.become(.missing)
        let second = try await phone.relaunch(closing: first)
        XCTAssertEqual(phone.skipped, ["no_identity"])
        identity.become(Self.imported)
        phone.sink.goOffline()
        try await waitUntil("下线了") { await second.snapshot.receivers.rows.isEmpty }
        phone.sink.comeOnline()
        try await waitUntil("再出现：自动连上") {
            phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
        }
        let casting = await second.snapshot
        XCTAssertEqual(casting.accessoryIdentity, Self.imported, "快照里是刚问到的")
        await second.stopCasting()
    }

    /// 这一刻读不出来（重启之后还没解锁过之类）：也不自动连，记的是另一个词。App 回到前台重读一遍——读得出了，
    /// 快照跟着变，补看一眼，那台接收端就在列表里，这就连它。
    func testAnIdentityThatCannotBeReadIsHeldBackUnderItsOwnWordUntilTheAppIsBackInFront() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let first = phone.launch()
        try await phone.castOnceAndStop(first)
        let connectsSoFar = phone.sink.connectsBegun

        identity.become(.unreadable)
        let second = try await phone.relaunch(closing: first)
        let relaunched = await second.snapshot
        XCTAssertNil(relaunched.session)
        XCTAssertEqual(relaunched.accessoryIdentity, .unreadable)
        XCTAssertEqual(phone.skipped, ["identity_unreadable"])
        XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar)

        // 回到前台，还是读不出来：什么都不变。
        await second.applicationWillEnterForeground()
        let still = await second.snapshot
        XCTAssertNil(still.session)
        XCTAssertEqual(phone.statuses, ["imported", "unreadable"])

        // 回到前台，问到的变了、可还是拿不出来（这回是「没有」）：不连，但变了的那一份要推给界面。
        let published = PublishedSnapshots(second.snapshots)
        identity.become(.missing)
        await second.applicationWillEnterForeground()
        try await waitUntil("界面拿到的那一份里是「没有」") { published.latest?.accessoryIdentity == .missing }
        XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar)
        XCTAssertEqual(phone.skipped, ["identity_unreadable", "no_identity"], "为什么没连换了一种说法：再记一笔")

        identity.become(Self.imported)
        await second.applicationWillEnterForeground()
        try await waitUntil("回到前台、读得出了：自动连上") {
            phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
        }
        try await waitUntil("界面拿到的那一份里是「已导入」") {
            published.latest?.accessoryIdentity == Self.imported
        }
        XCTAssertEqual(phone.statuses, ["imported", "unreadable", "missing", "imported"])
        published.cancel()
        await second.stopCasting()
    }

    /// 用户自己点了投：先重读一遍（界面跟着看到最新的），然后照常往下投——拿不出证书由内容源当场说，控制器
    /// 不替它判。
    func testACastTheUserStartsLooksAgainFirstAndGoesAheadEitherWay() async throws {
        let identity = Identity(.bundled)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)
        let connectsSoFar = phone.sink.connectsBegun
        let askedSoFar = identity.timesAsked

        identity.become(.missing)
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        let casting = await controller.snapshot
        XCTAssertEqual(casting.accessoryIdentity, .missing, "点的那一下重读了")
        XCTAssertGreaterThan(identity.timesAsked, askedSoFar)
        XCTAssertNotNil(casting.session, "控制器不拦：这一次照常开始")
        try await waitUntil("照常去连了接收端") { phone.sink.connectsBegun == connectsSoFar + 1 }
        XCTAssertEqual(phone.statuses, ["bundled", "missing"])
        XCTAssertEqual(phone.skipped, [], "用户点的不是「该自动连没连」")
        await controller.stopCasting()
    }

    /// 正投着的时候界面说「移除了」「又导入了」：快照跟着变，正投着的那一次不受影响，也不另起一次。
    func testImportingOrRemovingDuringACastLeavesThatCastAlone() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        try await phone.castUntilThePictureIsOut(controller)
        let connectsSoFar = phone.sink.connectsBegun

        let published = PublishedSnapshots(controller.snapshots)
        identity.become(.missing)
        await controller.accessoryIdentityChanged()
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.accessoryIdentity, .missing)
        XCTAssertTrue(isStreaming(snapshot), "正投着的那一次接着投")
        try await waitUntil("移除的那一下当场推给界面一份") { published.latest?.accessoryIdentity == .missing }
        published.cancel()

        identity.become(Self.imported)
        await controller.accessoryIdentityChanged()
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.accessoryIdentity, Self.imported)
        XCTAssertTrue(isStreaming(snapshot))
        XCTAssertEqual(phone.sink.connectsBegun, connectsSoFar, "没有另起一次")
        XCTAssertEqual(phone.starts, ["user"])
        XCTAssertEqual(phone.statuses, ["imported", "missing", "imported"])
        await controller.stopCasting()
    }

    // MARK: 因为拿不出证书没开始成的那一台

    /// 用户点了投、内容源说「没有证书」：这一次没开始成，这一台照「没开始成的不自动连」按着（下线再出现也
    /// 不连）。界面说「导入了」的那一下放开，记一笔——按住它的原因没有了；它就在列表里、膛也上着，这就连它。
    func testAReceiverHeldBackForWantOfAnIdentityIsLetGoWhenOneIsImported() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)

        identity.become(.missing)
        try await phone.castAndFail(controller, because: .identityMissing)
        let failed = await controller.snapshot
        XCTAssertEqual(failed.lastFailure?.reason, .identityMissing)
        XCTAssertEqual(failed.accessoryIdentity, .missing)
        try await phone.theReceiverGoesAwayAndComesBack(controller)
        let back = await controller.snapshot
        XCTAssertNil(back.session, "没开始成的那一台再出现不自动连")
        XCTAssertEqual(phone.starts, ["user", "user"])
        XCTAssertEqual(phone.skipped, [], "按在内存里的那一种不另记「为什么没连」")

        identity.become(Self.imported)
        await controller.accessoryIdentityChanged()
        let imported = await controller.snapshot
        XCTAssertNotNil(imported.session, "导入了：放开，它就在列表里，这就连它")
        XCTAssertEqual(phone.starts, ["user", "user", "auto"])
        XCTAssertEqual(phone.released, ["identity"])
        XCTAssertEqual(phone.releasedAfter, ["replaced"], "是界面说「导入了」那一句放的，状态正好也在这一下变了")
        XCTAssertEqual(phone.statuses, ["imported", "missing", "imported"])
        await controller.stopCasting()
    }

    /// 同一件事，导入得早（那台还没下线过，那一次投屏退下的膛还没上）：放开归放开，不在这一下去连；它下线
    /// 再出现时照常自动连。「读不出来」没开始成的也一样，回到前台读得出了的那一下放开。
    func testLettingGoDoesNotConnectThenAndThereIfTheReceiverHasNotBeenAway() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)

        identity.become(.unreadable)
        try await phone.castAndFail(controller, because: .identityUnreadable)
        let failed = await controller.snapshot
        XCTAssertEqual(failed.lastFailure?.reason, .identityUnreadable)
        XCTAssertTrue(try XCTUnwrap(failed.lastFailure).reason.meansCastNeverStarted)

        // 回到前台，问到的变了、可还是拿不出来：不放开。
        identity.become(.missing)
        await controller.applicationWillEnterForeground()
        XCTAssertEqual(phone.released, [])

        identity.become(Self.imported)
        await controller.applicationWillEnterForeground()
        let unlocked = await controller.snapshot
        XCTAssertEqual(phone.released, ["identity"])
        XCTAssertEqual(phone.releasedAfter, ["readable"], "只是回到前台再看了一眼")
        XCTAssertNil(unlocked.session, "那一次投屏退下的膛还没上：不在这一下去连")
        XCTAssertEqual(phone.starts, ["user", "user"])

        try await phone.theReceiverGoesAwayAndComesBack(controller)
        let back = await controller.snapshot
        XCTAssertNotNil(back.session, "放开了：下线再出现照常自动连")
        XCTAssertEqual(phone.starts, ["user", "user", "auto"])
        XCTAssertEqual(phone.released, ["identity"], "只放开一回")
        await controller.stopCasting()
    }

    /// 别的原因没开始成的（手机没来连）：证书的情形怎么变都不放开——那一种和证书没有关系。
    func testAReceiverHeldBackForAnotherReasonStaysHeldWhateverTheIdentityDoes() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)

        try await phone.castAndFail(controller, because: .phoneDidNotConnect)
        identity.become(.missing)
        await controller.accessoryIdentityChanged()
        identity.become(Self.imported)
        await controller.accessoryIdentityChanged()
        XCTAssertEqual(phone.statuses, ["imported", "missing", "imported"])
        XCTAssertEqual(phone.released, [])
        let after = await controller.snapshot
        XCTAssertEqual(after.lastFailure?.reason, .phoneDidNotConnect, "那一次失败也还在：它和证书没有关系")

        try await phone.theReceiverGoesAwayAndComesBack(controller)
        let back = await controller.snapshot
        XCTAssertNil(back.session, "照旧按着，直到用户自己再点一次")
        XCTAssertEqual(phone.starts, ["user", "user"])
    }

    /// 状态一直是「已导入」、内容源却说这一刻读不出来（查得到那一项、取内容时读错）：状态没有「变成拿得出来」
    /// 的那一下，所以只是再看一眼（回到前台、点「重试」）不放开，那一次失败也还在。界面说「换过了」才放开、
    /// 才清——见下面那一组。
    func testAReceiverHeldBackWhileTheStatusNeverChangedStaysHeldHoweverOftenWeLookAgain() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)

        try await phone.castAndFail(controller, because: .identityUnreadable)
        await controller.applicationWillEnterForeground()
        await controller.accessoryIdentityMayBeReadableNow()
        let looked = await controller.snapshot
        XCTAssertEqual(looked.lastFailure?.reason, .identityUnreadable, "只是再看一眼：失败还在")
        try await phone.theReceiverGoesAwayAndComesBack(controller)
        let back = await controller.snapshot
        XCTAssertNil(back.session)
        XCTAssertEqual(phone.starts, ["user", "user"])
        XCTAssertEqual(phone.released, [])
        XCTAssertEqual(phone.statuses, ["imported"])
    }

    // MARK: 证书换好之后，因为证书没投成的那一次不再提

    /// 界面说「导入 / 更换成了」、此刻拿得出来：因为证书没投成的那一次失败清掉，它留下的「这一台不自动连」
    /// 放开，当场推一份快照。三种原因都算；状态前后都是「已导入」（换了一套、把同一套重新导了一遍）也算——
    /// 按「界面叫了这一句」算，不按「状态变了」算。清掉之后不替用户重试。
    func testOnceTheCertificateIsReplacedTheFailureItCausedIsNoLongerShown() async throws {
        typealias Cause = (
            ending: ContentSourceEnding, reason: CastFailure.Reason, before: AccessoryIdentityStatus
        )
        let causes: [Cause] = [
            (.identityMissing, .identityMissing, .missing),
            (.identityUnreadable, .identityUnreadable, Self.imported),
            (.identityRejected, .identityRejected, Self.imported),
        ]
        for cause in causes {
            let identity = Identity(Self.imported)
            let phone = Phone(identity: identity)
            let controller = phone.launch()
            try await phone.castOnceAndStop(controller)

            identity.become(cause.before)
            try await phone.castAndFail(controller, because: cause.ending)
            let failed = await controller.snapshot
            XCTAssertEqual(failed.lastFailure?.reason, cause.reason, "\(cause.reason)")
            let published = PublishedSnapshots(controller.snapshots)
            try await waitUntil("界面订着的那条快照流上是那一次失败（\(cause.reason)）") {
                published.latest?.lastFailure?.reason == cause.reason
            }

            identity.become(Self.imported)
            await controller.accessoryIdentityChanged()
            let replaced = await controller.snapshot
            XCTAssertNil(replaced.lastFailure, "换好了：那一次失败不再提（\(cause.reason)）")
            XCTAssertNil(replaced.session, "清掉之后不替用户重试（那一次投屏退下的膛也还没上）")
            XCTAssertEqual(phone.starts, ["user", "user"], "\(cause.reason)")
            XCTAssertEqual(phone.released, ["identity"], "它留下的按住放开了（\(cause.reason)）")
            XCTAssertEqual(phone.releasedAfter, ["replaced"], "\(cause.reason)")
            try await waitUntil("当场推给界面一份，里面没有那一次失败了（\(cause.reason)）") {
                published.latest?.lastFailure == nil
            }
            published.cancel()

            try await phone.theReceiverGoesAwayAndComesBack(controller)
            let back = await controller.snapshot
            XCTAssertNotNil(back.session, "放开了：下线再出现照常自动连（\(cause.reason)）")
            XCTAssertEqual(phone.starts, ["user", "user", "auto"], "\(cause.reason)")
            XCTAssertEqual(phone.released, ["identity"], "只放开一回（\(cause.reason)）")
            await controller.stopCasting()
        }
    }

    /// 用户是从失败那里点进去换证书的，界面存好之后紧接着自己开投那一台：这时候说「换过了」的那一句不补看
    /// 自动连——那一台正好上着膛（它下线又出现过）的话，不先自动连起半下、再被界面那一下停掉重来。
    func testWhenTheUIIsAboutToCastItselfTheReplacementDoesNotAutoConnectFirst() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)

        identity.become(.missing)
        try await phone.castAndFail(controller, because: .identityMissing)
        // 它下线又出现：膛上了，可因为拿不出证书按着，没连。
        try await phone.theReceiverGoesAwayAndComesBack(controller)
        XCTAssertEqual(phone.starts, ["user", "user"])

        identity.become(Self.imported)
        await controller.accessoryIdentityChanged(thenCasting: true)
        let replaced = await controller.snapshot
        XCTAssertNil(replaced.session, "界面说它自己接着投：这里不自动连")
        XCTAssertNil(replaced.lastFailure, "失败照样清")
        XCTAssertEqual(phone.released, ["identity"], "按住照样放")
        XCTAssertEqual(phone.starts, ["user", "user"])

        try await phone.castUntilThePictureIsOut(controller)
        XCTAssertEqual(phone.starts, ["user", "user", "user"], "只起了界面的这一次，没有先自动连一回")
        await controller.stopCasting()
    }

    /// 「手机不认这份证书」没投成的那一次：证书没有换过的话，再看多少眼都不清、不放开——哪怕状态中间变过
    /// （读不出来了一阵又读得出来）。再投还是那个结果。
    func testAFailureFromARejectedCertificateStaysUntilTheCertificateIsReplaced() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)

        try await phone.castAndFail(controller, because: .identityRejected)
        await controller.accessoryIdentityMayBeReadableNow()
        identity.become(.unreadable)
        await controller.accessoryIdentityMayBeReadableNow()
        identity.become(Self.imported)
        await controller.accessoryIdentityMayBeReadableNow()
        await controller.applicationWillEnterForeground()
        let looked = await controller.snapshot
        XCTAssertEqual(looked.lastFailure?.reason, .identityRejected, "证书没换过：失败还在")
        XCTAssertEqual(phone.released, [], "按住也还在")
        XCTAssertEqual(phone.statuses, ["imported", "unreadable", "imported"])
        try await phone.theReceiverGoesAwayAndComesBack(controller)
        let back = await controller.snapshot
        XCTAssertNil(back.session, "照旧按着")
        XCTAssertEqual(phone.starts, ["user", "user"])
    }

    /// 只是再看一眼、状态变成拿得出来了（手机解锁了）：照老规矩放开「读不出来」留下的按住，可那一次失败不清
    /// ——界面上那张失败卡和它的「重试」留着，用户点了才重试。
    func testLookingAgainLetsGoOfTheHoldButLeavesTheFailureToTheUser() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)

        identity.become(.unreadable)
        try await phone.castAndFail(controller, because: .identityUnreadable)
        let published = PublishedSnapshots(controller.snapshots)
        try await waitUntil("界面订着的那条快照流上是「暂时读不到」") {
            published.latest?.accessoryIdentity == .unreadable
        }
        identity.become(Self.imported)
        await controller.accessoryIdentityMayBeReadableNow()
        let unlocked = await controller.snapshot
        XCTAssertEqual(phone.released, ["identity"])
        XCTAssertEqual(phone.releasedAfter, ["readable"])
        XCTAssertEqual(unlocked.lastFailure?.reason, .identityUnreadable, "失败不清")
        XCTAssertEqual(unlocked.accessoryIdentity, Self.imported)
        XCTAssertNil(unlocked.session)
        // 这一回没有谁去自动连（那台还没下线过）：推给界面的那一份只能是这一句自己发的。
        try await waitUntil("状态变了：当场推给界面一份") { published.latest?.accessoryIdentity == Self.imported }
        XCTAssertEqual(published.latest?.lastFailure?.reason, .identityUnreadable)
        published.cancel()
    }

    /// 只是再看一眼、这一回读得出来了，而上次用的那台就在列表里、本来该自动连：这就连它，当场推一份快照——
    /// 和界面说「导入了」那一句在这一点上一样。
    func testLookingAgainConnectsTheLastUsedReceiverThatWasOnlyWaitingForTheCertificate() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let first = phone.launch()
        try await phone.castOnceAndStop(first)
        let connectsSoFar = phone.sink.connectsBegun

        identity.become(.unreadable)
        let second = try await phone.relaunch(closing: first)
        let relaunched = await second.snapshot
        XCTAssertNil(relaunched.session, "读不出来：不自动连")
        XCTAssertEqual(phone.skipped, ["identity_unreadable"])
        let published = PublishedSnapshots(second.snapshots)
        try await waitUntil("界面订着的那条快照流上是「暂时读不到」") {
            published.latest?.accessoryIdentity == .unreadable
        }

        identity.become(Self.imported)
        await second.accessoryIdentityMayBeReadableNow()
        try await waitUntil("读得出来了：补看一眼，这就自动连上") {
            phone.sink.connectsBegun == connectsSoFar + 1 && phone.starts.last == "auto"
        }
        try await waitUntil("当场推给界面一份") { published.latest?.accessoryIdentity == Self.imported }
        published.cancel()
        await second.stopCasting()
    }

    /// 移除了证书（此刻拿不出来）：什么都不清，只是状态变了、推一份快照。
    func testRemovingTheCertificateClearsNothing() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)

        try await phone.castAndFail(controller, because: .identityRejected)
        let published = PublishedSnapshots(controller.snapshots)
        identity.become(.missing)
        await controller.accessoryIdentityChanged()
        let removed = await controller.snapshot
        XCTAssertEqual(removed.lastFailure?.reason, .identityRejected, "移除不清失败")
        XCTAssertEqual(removed.accessoryIdentity, .missing)
        XCTAssertEqual(phone.released, [], "也不放开按住")
        try await waitUntil("状态变了：推给界面一份") { published.latest?.accessoryIdentity == .missing }
        XCTAssertEqual(published.latest?.lastFailure?.reason, .identityRejected)
        published.cancel()
    }

    /// 组合根没接这件事：因为「没有证书」没开始成的那一台和别的没开始成的一样按着，叫那两句、回前台都不放开，
    /// 那一次失败也不清。
    func testWithoutTheHookNothingLetsGoOfAReceiverHeldBackForWantOfAnIdentity() async throws {
        let phone = Phone(identity: nil)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)

        try await phone.castAndFail(controller, because: .identityMissing)
        await controller.accessoryIdentityChanged()
        await controller.accessoryIdentityMayBeReadableNow()
        await controller.applicationWillEnterForeground()
        let after = await controller.snapshot
        XCTAssertEqual(after.lastFailure?.reason, .identityMissing, "没接这件事：那一次失败谁也不清")
        try await phone.theReceiverGoesAwayAndComesBack(controller)
        let back = await controller.snapshot
        XCTAssertNil(back.session)
        XCTAssertEqual(phone.starts, ["user", "user"])
        XCTAssertEqual(phone.released, [])
        XCTAssertEqual(phone.statuses, [])
    }

    /// 带着原因按着的那一台（车机说没激活）、又没有证书：先说按着（那是用户要动手的那一件），不重复记两笔。
    func testAReceiverThatIsHeldIsSkippedForThatReasonFirst() async throws {
        let identity = Identity(Self.imported)
        let phone = Phone(identity: identity)
        let controller = phone.launch()
        try await phone.castOnceAndStop(controller)
        phone.sink.failNextConnect(SinkConnectError.receiverNotActivated)
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("没激活") { await controller.snapshot.lastFailure?.reason == .receiverNotActivated }

        identity.become(.missing)
        try await phone.theReceiverGoesAwayAndComesBack(controller)
        let back = await controller.snapshot
        XCTAssertNil(back.session)
        XCTAssertEqual(phone.skipped, ["held"])
    }

    /// 四种情形各自拿不拿得出来、记录里是哪个词。
    func testWhichStatusesCanBeCastWithAndTheirWords() {
        let all: [AccessoryIdentityStatus] = [.bundled, Self.imported, .missing, .unreadable]
        XCTAssertEqual(all.map(\.isUsable), [true, true, false, false])
        XCTAssertEqual(all.map(\.word), ["bundled", "imported", "missing", "unreadable"])
        XCTAssertNotEqual(
            Self.imported, .imported(validFrom: nil, validUntil: nil), "日期不一样就是变了：界面要重画那一行")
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
