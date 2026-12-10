import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

/// 上一次是因为 MFi 证书没投成的：重试是白试，首页那一行和详情的按钮换成去换证书，建议说证书此刻的情形
/// （`CastPresentation.certificateFix`）。
///
/// 快照是真的控制器给的：演示世界里投一次，内容源照吩咐起不来（`DemoWorld.refuseCasts(because:)`），证书的情形
/// 照 `accessoryIdentity` 答。
final class CertificateFailureFixTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)
    private static let easyConn = SinkID("easyconn.reverse")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    private struct Failed {
        let world: DemoWorld
        let car: ReceiverRow
        let snapshot: CastSnapshot
    }

    /// 控制器来问证书的情形时答什么；用例中途可以换（换证书、过一会儿读得出来了）。
    private final class Identity: @unchecked Sendable {
        private let lock = NSLock()
        private var status: AccessoryIdentityStatus

        init(_ status: AccessoryIdentityStatus) {
            self.status = status
        }

        var current: AccessoryIdentityStatus {
            lock.lock()
            defer { lock.unlock() }
            return status
        }

        func become(_ next: AccessoryIdentityStatus) {
            lock.lock()
            status = next
            lock.unlock()
        }
    }

    /// 投了一次、内容源说是 `ending` 这一种原因起不来；控制器来问证书时答 `identity`。
    private func failed(_ ending: ContentSourceEnding, identity: AccessoryIdentityStatus) async throws
        -> Failed
    {
        try await failed(ending, answering: { identity })
    }

    private func failed(
        _ ending: ContentSourceEnding, answering identity: @escaping @Sendable () -> AccessoryIdentityStatus
    ) async throws -> Failed {
        let world = DemoWorld(clock: VirtualClock(), accessoryIdentity: identity)
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == Self.easyConn }
        }
        let listed = await world.controller.snapshot
        let car = try XCTUnwrap(listed.receivers.rows.first { $0.peer.sinkID == Self.easyConn })
        world.refuseCasts(because: ending)
        await world.controller.cast(to: car)
        try await world.waitUntil("这一次没成") { $0.session == nil && $0.lastFailure != nil }
        // 过一会儿可能就好的那几种，App 会隔几秒自己再试（那一段的样子在 `AutoRetryHomeTests`）。这里说的都是
        // 停下之后那一行、那一页：在等的时候点了停止。
        if await world.controller.snapshot.autoRetry != nil {
            await world.controller.stopCasting()
            try await world.waitUntil("不再自己接着办") { $0.autoRetry == nil }
        }
        let snapshot = await world.controller.snapshot
        XCTAssertEqual(snapshot.accessoryIdentity, identity(), "前提：快照里是这一种证书情形")
        return Failed(world: world, car: car, snapshot: snapshot)
    }

    private func row(
        _ presentation: CastPresentation, _ snapshot: CastSnapshot, canImport: Bool = true,
        savedWiFi: [String: CarWiFiSummary]? = nil, at now: Date? = nil
    ) throws -> CastHomeRow {
        let home = presentation.castHome(
            snapshot, receiverProtocol: Self.easyConn, savedWiFi: savedWiFi, canImportCertificate: canImport,
            now: now ?? self.now)
        return try XCTUnwrap((home.rows + home.fallbacks).first { $0.state == .failed }, "失败的那一行在")
    }

    private func detail(
        _ presentation: CastPresentation, _ snapshot: CastSnapshot, canImport: Bool = true,
        at now: Date? = nil
    ) -> CastDetail {
        presentation.castDetail(snapshot, history: nil, canImportCertificate: canImport, now: now ?? self.now)
    }

    // MARK: 换成去换证书的三种

    /// 状态写着「已导入」，投的时候却拿不出来（存着的那一套用不了）：那一行还是说「缺少可用的 MFi 证书」，按钮换成
    /// 「更换 MFi 证书」，详情的建议是「请重新导入 MFi 证书。」——不给「重试」：再点几次也拿不出来。
    func testAnImportedCertificateThatCannotBeUsedOffersReplacingIt() async throws {
        let snapshot = try await failed(
            .identityMissing, identity: .imported(validFrom: nil, validUntil: nil)
        )
        .snapshot
        XCTAssertEqual(snapshot.lastFailure?.reason, .identityMissing)

        let home = try row(chinese, snapshot)
        XCTAssertEqual(home.subtitle, "缺少可用的 MFi 证书")
        XCTAssertEqual(home.action, .chooseCertificate(replacing: true))
        XCTAssertTrue(home.canAct)

        let page = detail(chinese, snapshot)
        XCTAssertEqual(page.action, .chooseCertificate(replacing: true))
        XCTAssertEqual(page.explanation, "请重新导入 MFi 证书。")
        XCTAssertFalse(page.offersWiFiSettings)
        XCTAssertEqual(detail(english, snapshot).explanation, "Import the MFi certificate again.")
    }

    /// 手机没接受，而且证书上的日期已经过了：「MFi 证书已过期，请更换。」+「更换 MFi 证书」。
    /// 没过期、读不出日期的不换——不知道换一套有没有用，照平常给「重试」。
    func testACertificateThePhoneRejectedIsReplacedOnlyWhenItHasExpired() async throws {
        let expired = try await failed(
            .identityRejected, identity: .imported(validFrom: nil, validUntil: now.addingTimeInterval(-day))
        ).snapshot
        XCTAssertEqual(expired.lastFailure?.reason, .identityRejected)
        XCTAssertEqual(try row(chinese, expired).action, .chooseCertificate(replacing: true))
        let page = detail(chinese, expired)
        XCTAssertEqual(page.action, .chooseCertificate(replacing: true))
        XCTAssertEqual(page.explanation, "MFi 证书已过期，请更换。")
        XCTAssertEqual(detail(english, expired).explanation, "The MFi certificate has expired. Replace it.")

        // 同一个快照，换一个「此刻」：还没到期
        let before = now.addingTimeInterval(-2 * day)
        guard case .retry = try row(chinese, expired, at: before).action else {
            return XCTFail("没过期：照平常给「重试」")
        }
        XCTAssertEqual(
            detail(chinese, expired, at: before).explanation, chinese.copy.reasonSuggestion(.identityRejected)
        )

        let undated = try await failed(
            .identityRejected, identity: .imported(validFrom: nil, validUntil: nil)
        )
        .snapshot
        guard case .retry = try row(chinese, undated).action else { return XCTFail("读不出日期：不换") }
    }

    /// 没有证书：详情里是「请导入 MFi 证书。」+「导入 MFi 证书」。这时首页只有导入那一组，车机不列。
    func testNoCertificateOffersImportingOne() async throws {
        let snapshot = try await failed(.identityMissing, identity: .missing).snapshot
        let page = detail(chinese, snapshot)
        XCTAssertEqual(page.action, .chooseCertificate(replacing: false))
        XCTAssertEqual(page.explanation, "请导入 MFi 证书。")
        XCTAssertEqual(detail(english, snapshot).explanation, "Import an MFi certificate.")

        let home = chinese.castHome(
            snapshot, receiverProtocol: Self.easyConn, canImportCertificate: true, now: now)
        XCTAssertEqual(home.certificateIssue?.hidesReceivers, true)
        XCTAssertTrue(home.rows.isEmpty, "首页只有导入那一组")
    }

    // MARK: 换好之后

    /// 界面换好证书之后叫控制器的那一句（`CastViewModel.importCertificate`）：那一次失败清掉，那一行回到平常的
    /// 「开始投屏」；控制器不自己投——接着投不投是界面的事（从失败那里点进去换的，界面自己接着投那一台；从设置里
    /// 导入的不投）。在 Mac 上跑的 `CertificateFixInAppTests` 靠的就是「控制器这时不自己投」。
    func testAfterTheCertificateIsReplacedTheFailureIsGoneAndNothingIsCastByItself() async throws {
        let identity = Identity(.imported(validFrom: nil, validUntil: now.addingTimeInterval(-day)))
        let failed = try await failed(.identityRejected, answering: { identity.current })
        XCTAssertEqual(try row(chinese, failed.snapshot).action, .chooseCertificate(replacing: true))

        let fresh = AccessoryIdentityStatus.imported(
            validFrom: nil, validUntil: now.addingTimeInterval(365 * day))
        identity.become(fresh)
        failed.world.refuseCasts(because: nil)
        await failed.world.controller.accessoryIdentityChanged()
        // 要是它自己投了，这一会儿工夫里会话就起来了
        try await Task.sleep(nanoseconds: 200_000_000)
        let after = await failed.world.controller.snapshot
        XCTAssertNil(after.lastFailure, "证书换过了：那一次失败不再提")
        XCTAssertNil(after.session, "控制器不自己投")
        XCTAssertEqual(after.accessoryIdentity, fresh)
        let home = chinese.castHome(
            after, receiverProtocol: Self.easyConn, canImportCertificate: true, now: now)
        XCTAssertEqual(home.rows.first?.action, .start, "那一行回到「开始投屏」")
    }

    /// 这一刻读不出、所以没投成；过一会儿读得出来了，界面的「重试」只叫「再读一遍」那一句
    /// （`CastViewModel.rereadCertificate`）：状态变成已导入，那一次失败还在——证书没有换过，那一行照旧「重试」。
    func testReadingTheCertificateAgainKeepsTheFailure() async throws {
        let identity = Identity(.unreadable)
        let failed = try await failed(.identityUnreadable, answering: { identity.current })

        let readable = AccessoryIdentityStatus.imported(
            validFrom: nil, validUntil: now.addingTimeInterval(365 * day))
        identity.become(readable)
        await failed.world.controller.accessoryIdentityMayBeReadableNow()
        let after = await failed.world.controller.snapshot
        XCTAssertEqual(after.accessoryIdentity, readable)
        XCTAssertEqual(after.lastFailure?.reason, .identityUnreadable, "只是再读了一遍：上一次为什么没成还在")
        guard case .retry = try row(chinese, after).action else { return XCTFail("照旧「重试」") }
    }

    // MARK: 不换的

    /// 这一刻只是读不出：过一会儿就好，照旧「请解锁手机后重试。」+「重试」——不叫用户把好好的一套又导一遍。
    func testACertificateThatCannotBeReadRightNowKeepsRetry() async throws {
        for identity in [AccessoryIdentityStatus.unreadable, .imported(validFrom: nil, validUntil: nil)] {
            let snapshot = try await failed(.identityUnreadable, identity: identity).snapshot
            XCTAssertEqual(snapshot.lastFailure?.reason, .identityUnreadable)
            guard case .retry = try row(chinese, snapshot).action else {
                return XCTFail("\(identity)：照旧「重试」")
            }
            let page = detail(chinese, snapshot)
            guard case .retry? = page.action else { return XCTFail("\(identity)：详情照旧「重试」") }
            XCTAssertEqual(page.explanation, "请解锁手机后重试。")
        }
    }

    /// 安装包里带着证书、手机没接受配件身份：那一行照旧说原因、给「重试」，建议不叫人去「确认 MFi 证书可用」——
    /// 这种包里内置证书不在界面展示、也无法更换。说手机上解决不了、请导出诊断，整句
    /// 不提证书。给不给导入的口子都一样（这种包本来就不给）。
    func testARejectedBuiltInCertificateIsNotSomethingToCheck() async throws {
        let snapshot = try await failed(.identityRejected, identity: .bundled).snapshot
        XCTAssertEqual(snapshot.lastFailure?.reason, .identityRejected)
        for canImport in [false, true] {
            let home = try row(chinese, snapshot, canImport: canImport)
            guard case .retry = home.action else { return XCTFail("照平常给「重试」") }
            XCTAssertEqual(home.subtitle, "手机未接受配件身份")
            let page = detail(chinese, snapshot, canImport: canImport)
            guard case .retry? = page.action else { return XCTFail("详情也是「重试」") }
            XCTAssertEqual(page.explanation, "此问题无法在手机上自行解决。请在「设置 › 诊断信息」中导出诊断信息，便于查找原因。")
            XCTAssertEqual(page.explanation, chinese.copy.notFixableOnPhone)
            XCTAssertFalse(page.explanation?.contains("证书") ?? true)
            let spoken = detail(english, snapshot, canImport: canImport).explanation
            XCTAssertEqual(
                spoken,
                "This can’t be fixed on the phone. Export the diagnostics in Settings › Diagnostics so the cause can be found."
            )
        }
        // 只换这一种：同一个包里别的原因照平常的建议
        XCTAssertEqual(
            chinese.failure(
                CastFailure(stage: .media, reason: .accessoryLinkNotOpened, detail: ""), receiver: nil,
                identity: .bundled
            ).suggestion, chinese.copy.reasonSuggestion(.accessoryLinkNotOpened))
        // 不是自带的包、没接这件事的包：照旧说证书那一句
        let rejected = CastFailure(stage: .media, reason: .identityRejected, detail: "")
        for identity in [nil, AccessoryIdentityStatus.imported(validFrom: nil, validUntil: nil), .unreadable]
        {
            XCTAssertEqual(
                chinese.failure(rejected, receiver: nil, identity: identity).suggestion,
                chinese.copy.reasonSuggestion(.identityRejected), "\(String(describing: identity))")
        }
        XCTAssertEqual(
            chinese.failure(rejected, receiver: nil).suggestion,
            chinese.copy.reasonSuggestion(.identityRejected))
    }

    /// 没有导入的口子（证书是装在包里的那一种）：换不了，照平常的。
    func testWithoutAWayToImportNothingChanges() async throws {
        let snapshot = try await failed(
            .identityMissing, identity: .imported(validFrom: nil, validUntil: nil)
        )
        .snapshot
        guard case .retry = try row(chinese, snapshot, canImport: false).action else {
            return XCTFail("没有导入的口子：照平常给「重试」")
        }
        let page = detail(chinese, snapshot, canImport: false)
        guard case .retry? = page.action else { return XCTFail("详情也是") }
        XCTAssertEqual(page.explanation, chinese.copy.reasonSuggestion(.identityMissing))
    }

    /// 和证书无关的失败：证书好好的，按钮照平常的。
    func testFailuresThatAreNotAboutTheCertificateAreLeftAlone() async throws {
        let snapshot = try await failed(
            .phoneDidNotConnect, identity: .imported(validFrom: nil, validUntil: nil)
        )
        .snapshot
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect)
        guard case .retry = try row(chinese, snapshot).action else { return XCTFail("照平常给「重试」") }
        XCTAssertEqual(
            detail(chinese, snapshot).explanation, chinese.copy.reasonSuggestion(.phoneDidNotConnect))
    }

    // MARK: 和别的规矩碰在一起

    /// 这一台还没记过 Wi‑Fi：平常那一行会换成「设置车机热点」。证书拿不出来时 Wi‑Fi 填得再对也投不了，
    /// 先换证书。
    func testTheCertificateComesBeforeWiFi() async throws {
        let snapshot = try await failed(
            .identityMissing, identity: .imported(validFrom: nil, validUntil: nil)
        )
        .snapshot
        XCTAssertTrue(CastPresentation.castsOverWiFi(snapshot), "前提：这一路要带 Wi‑Fi")
        XCTAssertEqual(
            try row(chinese, snapshot, canImport: false, savedWiFi: [:]).action, .setWiFi,
            "对照：没有这条规矩时先要填 Wi‑Fi")
        XCTAssertEqual(try row(chinese, snapshot, savedWiFi: [:]).action, .chooseCertificate(replacing: true))
        XCTAssertEqual(
            chinese.castDetail(
                snapshot, history: nil, savedWiFi: [:], canImportCertificate: true, now: now
            ).action, .chooseCertificate(replacing: true))
    }

    /// 那台车机不在列表里了：按钮照样是换证书（存好之后它不在就不替用户投），说明里照旧补一句怎么让它回来。
    func testTheCarHavingLeftStillOffersTheFix() async throws {
        let failure = try await failed(.identityMissing, identity: .imported(validFrom: nil, validUntil: nil))
        failure.world.withdrawCar()
        try await failure.world.waitUntil("车机离开了列表") { $0.receivers.rows.isEmpty }
        let snapshot = await failure.world.controller.snapshot
        XCTAssertEqual(try row(chinese, snapshot).action, .chooseCertificate(replacing: true))
        let page = detail(chinese, snapshot)
        XCTAssertEqual(page.action, .chooseCertificate(replacing: true))
        XCTAssertEqual(page.explanation, "请重新导入 MFi 证书。\n" + chinese.copy.failedCarGone)
    }

    /// 证书换好了（界面叫控制器那一句）：因为证书没投成的那一次不再提，那一行回到「未在投屏」+「开始投屏」。
    func testOnceTheCertificateIsReplacedTheRowGoesBackToStart() async throws {
        let failure = try await failed(.identityMissing, identity: .imported(validFrom: nil, validUntil: nil))
        await failure.world.controller.accessoryIdentityChanged()
        let snapshot = await failure.world.controller.snapshot
        XCTAssertNil(snapshot.lastFailure, "前提：控制器把那一次清掉了")
        let home = chinese.castHome(
            snapshot, receiverProtocol: Self.easyConn, canImportCertificate: true, now: now)
        let row = try XCTUnwrap(home.rows.first)
        XCTAssertEqual(row.state, .idle)
        XCTAssertEqual(row.action, .start)
    }
}
