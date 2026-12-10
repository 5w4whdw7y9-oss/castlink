import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Simulation
import XCTest

/// MFi 证书在界面上的三处：设置里那一组、首页顶上那一组、「关于」里那一行。
final class CertificatePresentationTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)
    private static let easyConn = SinkID("easyconn.reverse")
    private let utc = TimeZone(secondsFromGMT: 0)!
    /// 用例里固定的「此刻」
    private let now = Date(timeIntervalSince1970: 1_796_644_800)
    private var day: TimeInterval { 86_400 }

    /// 演示世界里列着一台车机的快照。
    private func snapshotWithACar() async throws -> (CastSnapshot, DemoWorld, ReceiverRow) {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == Self.easyConn }
        }
        let snapshot = await world.controller.snapshot
        let car = try XCTUnwrap(snapshot.receivers.rows.first { $0.peer.sinkID == Self.easyConn })
        return (snapshot, world, car)
    }

    private func home(_ snapshot: CastSnapshot, canImport: Bool = true) -> CastHome {
        chinese.castHome(
            snapshot, receiverProtocol: Self.easyConn, manualProtocols: [Self.easyConn],
            canImportCertificate: canImport)
    }

    private func section(
        _ snapshot: CastSnapshot, importing: AccessoryIdentityImportOutcome? = nil, canImport: Bool = true
    ) -> CertificateSection? {
        chinese.certificateSection(
            snapshot, importing: importing, canImport: canImport, now: now, timeZone: utc)
    }

    // MARK: 组合根没接这件事：一处都不多出来

    /// 快照里那一项是空的（组合根没接）：设置里没有那一组，首页没有那一组、车机照列，「关于」里没有那一行。
    /// 内置证书的构建即如此——这一条钉着「没接的时候 App 和原来一个样」。
    func testNothingIsAddedWhenTheSnapshotCarriesNoCertificateStatus() async throws {
        let (snapshot, _, car) = try await snapshotWithACar()
        XCTAssertNil(snapshot.accessoryIdentity, "演示世界没接这件事")
        XCTAssertNil(section(snapshot))
        XCTAssertNil(
            section(snapshot, importing: AccessoryIdentityImportOutcome(chosen: [.certificateChain])),
            "选没选过文件都一样")
        XCTAssertNil(chinese.certificateIssue(snapshot, canImport: true))
        XCTAssertNil(chinese.certificateAbout(snapshot, canImport: true, now: now))
        let page = home(snapshot)
        XCTAssertNil(page.certificateIssue)
        XCTAssertEqual(page.rows.map(\.receiver), [car], "车机照列")
        XCTAssertEqual(
            page,
            chinese.castHome(snapshot, receiverProtocol: Self.easyConn, manualProtocols: [Self.easyConn]),
            "给不给导入的口子，首页都是原来那一页")
    }

    /// 安装包里带着证书、用得了：三处都不出现，和没接这件事的包一个样（内置证书不在界面展示）。
    /// 给不给导入的口子、选没选过文件、投没投着都一样。
    func testABundledCertificateShowsNothingAnywhere() async throws {
        var (snapshot, world, car) = try await snapshotWithACar()
        snapshot.accessoryIdentity = .bundled
        for canImport in [true, false] {
            XCTAssertNil(section(snapshot, canImport: canImport))
            XCTAssertNil(
                section(
                    snapshot, importing: AccessoryIdentityImportOutcome(chosen: [.certificateChain]),
                    canImport: canImport))
            XCTAssertNil(chinese.certificateIssue(snapshot, canImport: canImport))
            XCTAssertNil(chinese.certificateAbout(snapshot, canImport: canImport, now: now))
            XCTAssertNil(english.certificateAbout(snapshot, canImport: canImport, now: now))
            let page = home(snapshot, canImport: canImport)
            XCTAssertNil(page.certificateIssue)
            XCTAssertEqual(page.rows.map(\.receiver), [car], "车机照列")
        }
        var plain = snapshot
        plain.accessoryIdentity = nil
        XCTAssertEqual(home(snapshot), home(plain), "首页和没接这件事的包是同一页")

        await world.controller.cast(to: car)
        try await world.waitUntil("出画面") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }
        var casting = await world.controller.snapshot
        casting.accessoryIdentity = .bundled
        XCTAssertNil(section(casting))
        XCTAssertNil(chinese.certificateAbout(casting, canImport: false, now: now), "投着的时候也不出")
    }

    // MARK: 没有证书

    /// 没带、也没导入：首页只说这一件事（不列车机、不转圈找），按钮直接去选文件；设置里那一组给「导入 MFi 证书」，
    /// 页脚说要选什么。
    func testWithoutACertificateTheHomeOnlySaysSoAndOffersToImport() async throws {
        var (snapshot, _, _) = try await snapshotWithACar()
        snapshot.accessoryIdentity = .missing
        let page = home(snapshot)
        XCTAssertEqual(
            page.certificateIssue,
            CertificateIssue(
                title: "尚未导入 MFi 证书", message: "导入后才能投屏。", action: .chooseFiles, actionTitle: "导入 MFi 证书",
                hidesReceivers: true, footer: "请选择 MFi 证书的证书链和私钥两个文件，或包含两者的 zip、tar 压缩包。"))
        XCTAssertTrue(page.rows.isEmpty, "一屏只说一件事：车机不列")
        XCTAssertTrue(page.fallbacks.isEmpty)
        XCTAssertFalse(page.searching)
        XCTAssertFalse(page.offersManualConnection)
        XCTAssertFalse(page.localNetworkDenied)

        let group = try XCTUnwrap(section(snapshot))
        XCTAssertEqual(group.title, "MFi 证书")
        XCTAssertEqual(group.value, "未导入")
        XCTAssertFalse(group.warns)
        XCTAssertNil(group.detail)
        XCTAssertEqual(group.buttons, [.init(action: .chooseFiles, title: "导入 MFi 证书", isDestructive: false)])
        XCTAssertEqual(
            group.footer, "此版本未包含 MFi 证书，导入后才能投屏。请选择 MFi 证书的证书链和私钥两个文件，或包含两者的 zip、tar 压缩包。证书仅保存在本机。")
        XCTAssertNil(group.progress)
        XCTAssertNil(group.problem)
        XCTAssertEqual(chinese.certificateAbout(snapshot, canImport: true, now: now)?.value, "未导入")

        // 首页的按钮直接打开文件选择：要选什么，在那一组下面说，和设置里页脚是同一句
        let whatToChoose = try XCTUnwrap(page.certificateIssue?.footer)
        XCTAssertEqual(whatToChoose, CastCopy.chineseSimplified.certificateWhatToChoose)
        XCTAssertTrue(group.footer.contains(whatToChoose), "设置里的页脚带着同一句")

    }

    /// 安装包里带着的那一份用不了（包坏了；打包时把过关，按说到不了这里）：状态是「没有」，可这种包不看导入的那一套，
    /// 组合根不给导入的口子。这时不能叫用户去导入——导了也不用：首页说缺少可用的证书、请确认装的版本（就是失败时
    /// 那两句），车机照样不列；设置里没有可做的事，不出那一组；「关于」写「不可用」。
    func testAPackageWhoseOwnCertificateIsBrokenDoesNotOfferToImport() async throws {
        var (snapshot, _, _) = try await snapshotWithACar()
        snapshot.accessoryIdentity = .missing
        let page = home(snapshot, canImport: false)
        XCTAssertEqual(
            page.certificateIssue,
            CertificateIssue(
                title: "缺少可用的 MFi 证书", message: "请确认安装的版本包含 MFi 证书。", action: nil, actionTitle: nil,
                hidesReceivers: true))
        XCTAssertTrue(page.rows.isEmpty, "投不了：车机照样不列")
        XCTAssertFalse(page.searching)
        XCTAssertNil(section(snapshot, canImport: false), "没有可做的事：设置里不出那一组")
        XCTAssertEqual(
            chinese.certificateAbout(snapshot, canImport: false, now: now),
            CertificateAboutRow(title: "MFi 证书", value: "不可用"))
        let importing = CastCopy.chineseSimplified.terms.importing
        let said = [page.certificateIssue?.title, page.certificateIssue?.message].compactMap { $0 }
        XCTAssertFalse(said.contains { $0.contains(importing) }, "不提导入：这种包导了也不用")
        XCTAssertEqual(
            page.certificateIssue?.message, CastCopy.chineseSimplified.reasonSuggestion(.identityMissing),
            "和投屏因为没有证书失败时的建议是同一句")
        let spoken = english.castHome(snapshot, receiverProtocol: Self.easyConn).certificateIssue
        XCTAssertEqual(spoken?.title, "No MFi Certificate Available")
        XCTAssertEqual(
            english.certificateAbout(snapshot, canImport: false, now: now)?.value, "Unavailable")

        // 别的情形不看给没给口子：带着证书、用得了的包哪里都不出现
        snapshot.accessoryIdentity = .bundled
        XCTAssertNil(chinese.certificateAbout(snapshot, canImport: false, now: now))
        XCTAssertNil(home(snapshot, canImport: false).certificateIssue)
    }

    /// 正投着的时候证书被移除了：这一次用的是开头拿到的那一套，照常投着——首页不拿「尚未导入」盖住正在投的那一行。
    func testWhileCastingTheHomeKeepsShowingTheCast() async throws {
        let (_, world, car) = try await snapshotWithACar()
        await world.controller.cast(to: car)
        try await world.waitUntil("出画面") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }
        var casting = await world.controller.snapshot
        casting.accessoryIdentity = .missing
        let page = home(casting)
        XCTAssertNil(page.certificateIssue)
        XCTAssertEqual(page.rows.first?.action, .stop)
        await world.controller.stopCasting()
    }

    // MARK: 已导入

    /// 状态、有效期、更换和移除。过期的照样算已导入、照样能用，状态上直说「已过期」和日期。
    func testAnImportedCertificateShowsItsStateAndValidity() async throws {
        var (snapshot, _, car) = try await snapshotWithACar()
        let until = now + 145 * day  // 2027-05-01
        snapshot.accessoryIdentity = .imported(validFrom: now - 30 * day, validUntil: until)
        XCTAssertNil(home(snapshot).certificateIssue, "拿得出来：首页照常")
        XCTAssertEqual(home(snapshot).rows.map(\.receiver), [car])
        let valid = try XCTUnwrap(section(snapshot))
        XCTAssertEqual(valid.value, "已导入")
        XCTAssertFalse(valid.warns)
        XCTAssertEqual(valid.detail, "有效期至 2027年5月1日")
        XCTAssertEqual(
            valid.buttons,
            [
                .init(action: .chooseFiles, title: "更换 MFi 证书", isDestructive: false),
                .init(action: .remove, title: "移除 MFi 证书", isDestructive: true),
            ])
        XCTAssertEqual(valid.footer, "证书仅保存在本机。更换手机或重新安装后，可能需重新导入。")
        XCTAssertEqual(valid.removeMessage, "移除后无法投屏，需重新导入。")
        XCTAssertEqual(chinese.certificateAbout(snapshot, canImport: true, now: now)?.value, "已导入")

        snapshot.accessoryIdentity = .imported(validFrom: now - 400 * day, validUntil: now - 340 * day)
        let expired = try XCTUnwrap(section(snapshot))
        XCTAssertEqual(expired.value, "已过期", "状态那一行明说已过期")
        XCTAssertTrue(expired.warns)
        XCTAssertEqual(expired.detail, "有效期至 2026年1月1日", "和日期")
        XCTAssertEqual(expired.buttons.map(\.action), [.chooseFiles, .remove], "过期的照样能更换、移除")
        XCTAssertNil(home(snapshot).certificateIssue, "过期不拦：手机认不认过期的不知道")
        XCTAssertEqual(chinese.certificateAbout(snapshot, canImport: true, now: now)?.value, "已过期")

        snapshot.accessoryIdentity = .imported(validFrom: now + 25 * day, validUntil: now + 400 * day)
        let early = try XCTUnwrap(section(snapshot))
        XCTAssertEqual(early.value, "尚未生效")
        XCTAssertTrue(early.warns)
        XCTAssertEqual(early.detail, "2027年1月1日起生效")
        XCTAssertEqual(chinese.certificateAbout(snapshot, canImport: true, now: now)?.value, "尚未生效")

        // 证书上的日期读不懂：只写「已导入」，不出日期，不另写一句
        snapshot.accessoryIdentity = .imported(validFrom: nil, validUntil: nil)
        let undated = try XCTUnwrap(section(snapshot))
        XCTAssertEqual(undated.value, "已导入")
        XCTAssertFalse(undated.warns)
        XCTAssertNil(undated.detail)
    }

    /// 投着的时候更换、移除，正在投的这一次不受影响：页脚说几时生效。
    func testWhileCastingTheFooterSaysWhenAChangeTakesEffect() async throws {
        let (_, world, car) = try await snapshotWithACar()
        await world.controller.cast(to: car)
        try await world.waitUntil("开始投了") { $0.session != nil }
        var casting = await world.controller.snapshot
        casting.accessoryIdentity = .imported(validFrom: nil, validUntil: nil)
        XCTAssertEqual(
            section(casting)?.footer, "证书仅保存在本机。更换手机或重新安装后，可能需重新导入。更换或移除后，下次投屏时生效。")
        // 英文的句子之间要空一格（头一版是直接接上的：「…imported again.Replacing…」）
        XCTAssertEqual(
            english.certificateSection(casting, canImport: true, now: now, timeZone: utc)?.footer,
            "The certificate stays on this phone. After changing phones or reinstalling, it may have to be "
                + "imported again. Replacing or removing it takes effect at the next cast.")
        await world.controller.stopCasting()
    }

    // MARK: 这一刻读不出

    /// 「暂时读不到」和「没有」是两句不同的话：证书在，只是这一刻读不出，不叫用户重新导入。
    /// 车机照列——人看得到界面时手机多半已经解锁，点开始就行。
    func testACertificateThatCannotBeReadRightNowIsNotCalledMissing() async throws {
        var (snapshot, _, car) = try await snapshotWithACar()
        snapshot.accessoryIdentity = .unreadable
        let page = home(snapshot)
        XCTAssertEqual(
            page.certificateIssue,
            CertificateIssue(
                title: "暂时无法读取 MFi 证书", message: "请解锁手机后重试。", action: .readAgain, actionTitle: "重试",
                hidesReceivers: false))
        XCTAssertEqual(page.rows.map(\.receiver), [car])
        let group = try XCTUnwrap(section(snapshot))
        XCTAssertEqual(group.value, "暂时无法读取")
        XCTAssertTrue(group.warns)
        XCTAssertNil(group.detail)
        XCTAssertEqual(group.buttons, [.init(action: .readAgain, title: "重试", isDestructive: false)])
        XCTAssertEqual(group.footer, "请解锁手机后重试。")
        XCTAssertEqual(chinese.certificateAbout(snapshot, canImport: true, now: now)?.value, "暂时无法读取")

        var missing = snapshot
        missing.accessoryIdentity = .missing
        let said = [page.certificateIssue?.title, page.certificateIssue?.message, group.footer].compactMap {
            $0
        }
        let importing = CastCopy.chineseSimplified.terms.importing
        XCTAssertFalse(said.contains { $0.contains(importing) }, "读不出的那几句里不提导入")
        XCTAssertNotEqual(page.certificateIssue?.title, home(missing).certificateIssue?.title)
        XCTAssertFalse(
            group.buttons.contains { $0.action == .chooseFiles }, "不给导入的按钮：免得把好好的一套又导一遍")
    }

    /// 开投时存着的证书取不出来（`CastFailure.Reason.identityUnreadable`）：和「没有证书」是两句不同的话——
    /// 说暂时读不到、请解锁后重试，不叫用户去确认装的版本，也不提导入；建议和设置里那一组、首页那一组是同一句。
    /// 按钮照旧是「重试」（别的失败怎么给就怎么给）。
    func testAFailureFromAnUnreadableCertificateIsNotCalledMissing() {
        for copy in [CastCopy.chineseSimplified, .english] {
            XCTAssertNotEqual(copy.reasonMessage(.identityUnreadable), copy.reasonMessage(.identityMissing))
            XCTAssertNotEqual(
                copy.reasonSuggestion(.identityUnreadable), copy.reasonSuggestion(.identityMissing))
            XCTAssertEqual(copy.reasonSuggestion(.identityUnreadable), copy.certificateUnreadableBody)
        }
        let copy = CastCopy.chineseSimplified
        XCTAssertEqual(copy.reasonMessage(.identityUnreadable), "暂时无法读取 MFi 证书。")
        XCTAssertEqual(copy.reasonSuggestion(.identityUnreadable), "请解锁手机后重试。")
        XCTAssertEqual(
            CastCopy.english.reasonMessage(.identityUnreadable),
            "The MFi certificate can’t be read right now.")
        XCTAssertEqual(
            CastCopy.english.reasonSuggestion(.identityUnreadable), "Unlock the phone, then try again.")
        XCTAssertFalse(copy.reasonSuggestion(.identityUnreadable).contains(copy.terms.importing))
        let failure = chinese.failure(
            CastFailure(stage: .media, reason: .identityUnreadable, detail: ""), receiver: nil)
        XCTAssertEqual(failure.title, "投屏未能开始", "内容源起头时说的：没开始成")
        XCTAssertEqual(failure.message, "暂时无法读取 MFi 证书。")
        XCTAssertEqual(failure.suggestion, "请解锁手机后重试。")
    }

    // MARK: 一个个选、出错

    /// 一个个选的时候说已经选了哪样、还差哪样；两样齐了（当场校验、存）或者存好了就不说了。
    func testChoosingFilesOneAtATimeSaysWhatIsStillNeeded() async throws {
        var (snapshot, _, _) = try await snapshotWithACar()
        snapshot.accessoryIdentity = .missing
        let chain = AccessoryIdentityImportOutcome(chosen: [.certificateChain])
        XCTAssertEqual(chain.lacking, [.privateKey])
        XCTAssertEqual(section(snapshot, importing: chain)?.progress, "已选择：证书链；尚缺：私钥")
        let key = AccessoryIdentityImportOutcome(chosen: [.privateKey])
        XCTAssertEqual(section(snapshot, importing: key)?.progress, "已选择：私钥；尚缺：证书链")
        XCTAssertNil(section(snapshot, importing: AccessoryIdentityImportOutcome())?.progress, "一样都没收下")
        let both = AccessoryIdentityImportOutcome(
            chosen: [.certificateChain, .privateKey], problem: .mismatch)
        XCTAssertNil(section(snapshot, importing: both)?.progress, "两样都选了：不再说还差什么")
        XCTAssertEqual(section(snapshot, importing: both)?.problem, "证书链与私钥不匹配，请确认两者属于同一套。")
        XCTAssertNil(section(snapshot, importing: AccessoryIdentityImportOutcome(stored: true))?.progress)

        // 选了一样、这一次选进来的私钥是别种写法：两句都在
        let wrongKey = AccessoryIdentityImportOutcome(
            chosen: [.certificateChain], problem: .unsupportedPrivateKey)
        let group = try XCTUnwrap(section(snapshot, importing: wrongKey))
        XCTAssertEqual(group.progress, "已选择：证书链；尚缺：私钥")
        XCTAssertEqual(group.problem, "不支持此格式的私钥，请转换为 X9.63 格式（97 字节）后重新选择。")

        // 首页那一组上的按钮也是去选文件：选了一样、没成，在那里说同一句
        let onHome = chinese.castHome(
            snapshot, receiverProtocol: Self.easyConn, canImportCertificate: true,
            importingCertificate: wrongKey
        ).certificateIssue
        XCTAssertEqual(onHome?.progress, group.progress)
        XCTAssertEqual(onHome?.problem, group.problem)
        XCTAssertNil(home(snapshot).certificateIssue?.progress)
        XCTAssertNil(home(snapshot).certificateIssue?.problem)

        // 更换的时候也一样
        snapshot.accessoryIdentity = .imported(validFrom: nil, validUntil: nil)
        XCTAssertEqual(section(snapshot, importing: chain)?.progress, "已选择：证书链；尚缺：私钥")
        XCTAssertEqual(
            english.certificateSection(snapshot, importing: chain, canImport: true, now: now)?.progress,
            "Selected: certificate chain. Still needed: private key.")
    }

    /// 读文件的那一段（云盘上没下载的可能现去下载，多久没准）：那一组里说一句「正在读取所选文件」，按钮这段工夫
    /// 点不了；上一次没成的那一句撤掉（那是上一次的），已经选好的照样写着。
    func testWhileTheSelectedFilesAreBeingReadItSaysSoAndTheButtonsWait() async throws {
        var (snapshot, _, _) = try await snapshotWithACar()
        snapshot.accessoryIdentity = .missing
        let wrongKey = AccessoryIdentityImportOutcome(
            chosen: [.certificateChain], problem: .unsupportedPrivateKey)
        let reading = try XCTUnwrap(
            chinese.certificateSection(
                snapshot, importing: wrongKey, reading: true, canImport: true, now: now, timeZone: utc))
        XCTAssertEqual(reading.reading, "正在读取所选文件")
        XCTAssertFalse(reading.canAct, "读着的时候不能再点导入")
        XCTAssertNil(reading.problem, "上一次没成的那一句是上一次的")
        XCTAssertEqual(reading.progress, "已选择：证书链；尚缺：私钥", "已经选好的照样写着")
        XCTAssertEqual(reading.buttons.map(\.action), [.chooseFiles], "按钮还在原处，只是点不了：布局不跳")
        let onHome = chinese.castHome(
            snapshot, receiverProtocol: Self.easyConn, canImportCertificate: true,
            importingCertificate: wrongKey, readingCertificate: true
        ).certificateIssue
        XCTAssertEqual(onHome?.reading, reading.reading)
        XCTAssertEqual(onHome?.canAct, false)
        XCTAssertNil(onHome?.problem)
        XCTAssertEqual(onHome?.progress, reading.progress)

        // 没在读：照旧
        let idle = try XCTUnwrap(section(snapshot, importing: wrongKey))
        XCTAssertNil(idle.reading)
        XCTAssertTrue(idle.canAct)
        XCTAssertNotNil(idle.problem)
        XCTAssertNil(home(snapshot).certificateIssue?.reading)
        XCTAssertEqual(home(snapshot).certificateIssue?.canAct, true)

        // 更换的时候也一样：读着时「更换」「移除」都点不了
        snapshot.accessoryIdentity = .imported(validFrom: nil, validUntil: nil)
        XCTAssertEqual(
            chinese.certificateSection(snapshot, reading: true, canImport: true, now: now)?.canAct, false)
        XCTAssertEqual(
            english.certificateSection(snapshot, reading: true, canImport: true, now: now)?.reading,
            "Reading the selected files")
    }

    /// 页脚是几句拼的（「要选什么」那一句首页也用）：拼出来还是原来那一段，英文的句子之间空一格。
    func testTheFootersAreWholeSentencesInBothLanguages() {
        let chinese = CastCopy.chineseSimplified
        XCTAssertEqual(
            chinese.certificateMissingFooter,
            "此版本未包含 MFi 证书，导入后才能投屏。请选择 MFi 证书的证书链和私钥两个文件，或包含两者的 zip、tar 压缩包。证书仅保存在本机。")
        XCTAssertEqual(chinese.certificateImportedFooter, "证书仅保存在本机。更换手机或重新安装后，可能需重新导入。")
        let english = CastCopy.english
        XCTAssertEqual(
            english.certificateMissingFooter,
            "This version doesn’t include an MFi certificate. Casting needs one. Choose the MFi "
                + "certificate’s chain and private key, or a zip or tar archive that contains both. The "
                + "certificate stays on this phone.")
        XCTAssertEqual(
            english.certificateImportedFooter,
            "The certificate stays on this phone. After changing phones or reinstalling, it may have to be "
                + "imported again.")
        for text in [english.certificateMissingFooter, english.certificateImportedFooter] {
            XCTAssertNil(text.range(of: #"[.!?][A-Za-z]"#, options: .regularExpression), text)
        }
    }

    /// 每一种不对各有一句：说清哪里不对、能怎么办；不出现内部用词和类别的名字。
    func testEveryImportProblemHasItsOwnSentenceThatSaysWhatToDo() {
        var seen: [String: AccessoryIdentityImportProblem] = [:]
        for problem in AccessoryIdentityImportProblem.allCases {
            let text = CastCopy.chineseSimplified.certificateProblem(problem)
            XCTAssertTrue(text.hasSuffix("。"), "\(problem)：\(text)")
            XCTAssertTrue(text.contains("，请"), "\(problem)：要说能怎么办——\(text)")
            XCTAssertNil(seen[text], "\(problem) 和 \(String(describing: seen[text])) 说的是同一句")
            seen[text] = problem
            let spoken = CastCopy.english.certificateProblem(problem)
            XCTAssertTrue(spoken.hasSuffix("."), "\(problem)：\(spoken)")
            for word in ["钥匙串", "PEM", "PKCS", "DER", "叶证书", "keychain", "Keychain", problem.rawValue] {
                XCTAssertFalse(text.contains(word), "\(problem)：界面上不出现「\(word)」")
                XCTAssertFalse(spoken.contains(word), "\(problem)：界面上不出现「\(word)」")
            }
        }
        XCTAssertEqual(seen.count, AccessoryIdentityImportProblem.allCases.count)
    }

    /// 界面上只说有没有、哪天到哪天：这一组、首页那一组、「关于」那一行拿得到的只有状态和两个日期，没有别的可显示。
    /// 日期写到天，不带时刻。
    func testOnlyTheStateAndTheDatesAreShown() async throws {
        var (snapshot, _, _) = try await snapshotWithACar()
        snapshot.accessoryIdentity = .imported(
            validFrom: Date(timeIntervalSince1970: 1_700_000_000),
            validUntil: Date(timeIntervalSince1970: 1_900_000_000))
        let group = try XCTUnwrap(section(snapshot))
        XCTAssertEqual([group.value, group.detail], ["已导入", "有效期至 2030年3月17日"])
        let spoken = try XCTUnwrap(
            english.certificateSection(snapshot, canImport: true, now: now, timeZone: utc))
        XCTAssertEqual([spoken.value, spoken.detail], ["Imported", "Valid until Mar 17, 2030"])
    }
}
