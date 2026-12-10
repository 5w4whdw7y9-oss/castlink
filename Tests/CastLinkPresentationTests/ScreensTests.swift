import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 首页与「详情」：车机一行一个，进度和失败在那一行原地说；用真控制器在演示世界里跑。
final class ScreensTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")
    private static let browser = SinkID("browser.receiver")

    private func carRow(_ world: DemoWorld) async throws -> ReceiverRow {
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let rows = await world.controller.snapshot.receivers.rows
        return try XCTUnwrap(rows.first { $0.peer.sinkID.raw == "easyconn.reverse" })
    }

    private func streaming(_ world: DemoWorld) async throws {
        try await world.waitUntil("出画面") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }
    }

    private func home(_ snapshot: CastSnapshot, _ receiverProtocol: SinkID = easyConn) -> CastHome {
        chinese.castHome(snapshot, receiverProtocol: receiverProtocol, manualProtocols: [Self.easyConn])
    }

    // MARK: 车机一台一组：一行状态、一行按钮

    func testEachCarIsOneRowAndItsProgressStaysOnThatRow() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        let car = try await carRow(world)

        let before = home(await world.controller.snapshot)
        XCTAssertEqual(before.mode, .cars)
        XCTAssertEqual(before.rows.map(\.receiver), [car], "只列选定协议的车机：车机浏览器不在这里")
        XCTAssertEqual(before.rows.first?.state, .idle)
        XCTAssertEqual(before.rows.first?.subtitle, "未在投屏", "没在投时那一句也在：开始以后行高不变")
        XCTAssertEqual(before.rows.first?.action, .start)
        XCTAssertEqual(before.rows.first?.canAct, true)
        XCTAssertFalse(before.searching)

        await world.controller.cast(to: car)
        try await streaming(world)
        let live = home(await world.controller.snapshot)
        let row = try XCTUnwrap(live.rows.first)
        XCTAssertEqual(live.rows.count, 1, "进度不在别处再显示一遍")
        XCTAssertEqual(row.state, .live)
        XCTAssertEqual(row.action, .stop, "同一个位置的按钮换成「停止投屏」")
        XCTAssertTrue(row.subtitle.hasPrefix("正在投屏 · 1904 × 672 · "), row.subtitle)
        XCTAssertFalse(row.subtitle.contains("H.264"), "一行放得下：编码格式在详情里")
        XCTAssertFalse(live.showsBrowserAddresses)
        let liveSnapshot = await world.controller.snapshot
        XCTAssertFalse(chinese.castDetail(liveSnapshot, history: nil).showsBrowserAddresses)
    }

    /// 好几台车机时每组的按钮字都一样：旁白念的时候带上是哪一台。
    func testTheButtonTellsVoiceOverWhichCarItIsFor() {
        XCTAssertEqual(CastCopy.chineseSimplified.action("开始投屏", on: "我的车"), "开始投屏：我的车")
        XCTAssertEqual(CastCopy.english.action("Start Casting", on: "My Car"), "Start Casting: My Car")
    }

    /// 布局不跳：每个演示场景里，首页每一台都有名字下面那一句和下面那一行按钮。
    func testEveryRowAlwaysHasItsStatusLineAndItsButton() async throws {
        for scene in DemoScene.allCases {
            let world = try await DemoWorld.freeze(at: scene)
            let snapshot = await world.controller.snapshot
            let page = chinese.castHome(
                snapshot, receiverProtocol: snapshot.selectedReceiverProtocol,
                manualProtocols: [Self.easyConn])
            for row in page.rows {
                XCTAssertFalse(row.subtitle.isEmpty, "\(scene)：\(row.title)")
                XCTAssertFalse(row.subtitle.contains("\n"), "\(scene)：只占一行")
            }
        }
    }

    func testWithNoCarYetItSearchesAndOffersAManualConnection() async throws {
        let world = DemoWorld(clock: VirtualClock())
        await world.controller.startDiscovery()
        let snapshot = await world.controller.snapshot
        let searching = home(snapshot)
        XCTAssertTrue(searching.searching)
        XCTAssertTrue(searching.offersManualConnection)
        XCTAssertEqual(searching.rows, [])
        XCTAssertFalse(
            chinese.castHome(snapshot, receiverProtocol: SinkID("carlife")).offersManualConnection,
            "按地址连不了的协议不给「手动连接」")
    }

    func testWhenTheOnlyCarGoesAwayItSearchesAgain() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        _ = try await carRow(world)

        world.withdrawCar()
        try await world.waitUntil("车机不在列表里") { snapshot in
            !snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let gone = home(await world.controller.snapshot)
        XCTAssertTrue(gone.searching)
        XCTAssertEqual(gone.rows, [])
    }

    // MARK: 车机浏览器：不用找，一行状态、一行「开始投屏」

    func testTheCarBrowserIsOneStartAndThenListsItsAddresses() async throws {
        let world = DemoWorld(clock: VirtualClock())
        await world.controller.startDiscovery()
        await world.controller.selectReceiverProtocol(Self.browser)
        try await world.waitUntil("车机浏览器在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == Self.browser }
        }
        let idle = home(await world.controller.snapshot, Self.browser)
        XCTAssertEqual(idle.mode, .browser)
        XCTAssertEqual(idle.rows.count, 1)
        XCTAssertEqual(idle.rows.first?.state, .idle)
        XCTAssertEqual(idle.rows.first?.subtitle, "未在投屏", "浏览器的说明在页脚，这一句只说状态")
        XCTAssertEqual(idle.rows.first?.action, .start)
        XCTAssertFalse(idle.searching, "不用找车机")

        let casting = try await DemoWorld.freeze(at: .castingToBrowser)
        let live = home(await casting.controller.snapshot, Self.browser)
        XCTAssertEqual(live.rows.first?.state, .live)
        XCTAssertEqual(live.rows.first?.subtitle, "正在发送画面", "不知道有没有人在看：不说「正在投屏」")
        XCTAssertTrue(live.showsBrowserAddresses)
        let detail = chinese.castDetail(await casting.controller.snapshot, history: nil)
        XCTAssertTrue(detail.showsBrowserAddresses, "详情的说明写着「打开以下任一地址」：地址也列在详情里")
    }

    // MARK: 失败就在那一行说一句

    func testAFailureIsSaidOnItsRowAndCanBeRetried() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let snapshot = await world.controller.snapshot
        let row = try XCTUnwrap(home(snapshot).rows.first)
        XCTAssertEqual(row.state, .failed)
        XCTAssertEqual(row.title, "我的车")
        XCTAssertEqual(row.subtitle, "无法访问车机", "一句原因，不带句号")
        guard case .retry(.receiver(let retry)) = row.action else {
            return XCTFail("失败了给「重试」，照列表里那一行再投：\(String(describing: row.action))")
        }
        XCTAssertEqual(retry.peer.name, "我的车")

        let detail = chinese.castDetail(snapshot, history: nil)
        XCTAssertEqual(detail.state, .failed)
        XCTAssertEqual(detail.title, "我的车")
        XCTAssertEqual(detail.explanation, "请确认车机上的投屏应用已打开，然后重试。")
        XCTAssertEqual(detail.action, row.action)
    }

    /// 手机没有来连车载界面：详情的建议头一件是填 Wi‑Fi，给一个直接去设置的按钮；别的失败没有。
    func testThePhoneNotConnectingOffersTheWiFiSettings() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        let failed = try XCTUnwrap(snapshot.lastEnding)
        XCTAssertFalse(chinese.castDetail(snapshot, history: nil).offersWiFiSettings, "车机连不上：和 Wi‑Fi 名称无关")
        snapshot.lastEnding = SessionEnding(
            peer: failed.peer, source: failed.source,
            cause: .failed(CastFailure(stage: .media, reason: .phoneDidNotConnect, detail: "")))
        let detail = chinese.castDetail(snapshot, history: nil)
        XCTAssertTrue(detail.offersWiFiSettings)
        XCTAssertFalse(detail.prefersWiFiSettings, "这一种「重试」是主的，改车机热点是次要的那一个")
        XCTAssertEqual(detail.status, "手机未能连接车载界面")
        XCTAssertEqual(CastCopy.chineseSimplified.setWiFi, "设置车机热点")
    }

    /// 带着 Wi‑Fi 去请、系统没来连：说是哪一样不对；不改 Wi‑Fi 重试还是一样，所以首页那一行的「重试」换成改 Wi‑Fi，
    /// 详情在「重试」前面给改 Wi‑Fi。车机连手机热点的那一种照常重试，详情也给改 Wi‑Fi（建议是改用车机热点、填它的名称和密码）。
    func testAWiFiMismatchSaysWhichPartIsWrongAndOffersToFixIt() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        let failed = try XCTUnwrap(snapshot.lastEnding)
        let ending = { (reason: CastFailure.Reason) in
            SessionEnding(
                peer: failed.peer, source: failed.source,
                cause: .failed(CastFailure(stage: .media, reason: reason, detail: "")))
        }
        let failedRow = {
            try XCTUnwrap(
                self.chinese.castHome(snapshot, receiverProtocol: Self.easyConn).rows.first {
                    $0.state == .failed
                })
        }
        let said: [(CastFailure.Reason, String, String)] = [
            (.wifiNameMismatch, "保存的车机热点名称不匹配", "手机当前连接的并非此车机保存的网络，请改为投屏时手机所连车机热点的名称和密码。"),
            (.wifiCredentialsFailed, "手机未能连接保存的车机热点", "可能因系统未能及时重新连接，或密码有误、未填写。请核对此处密码无误后"),
        ]
        for (reason, status, suggestion) in said {
            snapshot.lastEnding = ending(reason)
            let detail = chinese.castDetail(snapshot, history: nil)
            XCTAssertEqual(detail.status, status)
            XCTAssertTrue(detail.explanation?.contains(suggestion) ?? false, "\(reason)")
            XCTAssertTrue(detail.offersWiFiSettings, "\(reason)")
            // 两个按钮分主次：不改热点重试也是白试，改热点是主的，「重试」退成「仍然重试」
            XCTAssertTrue(detail.prefersWiFiSettings, "\(reason)")
            guard case .retry? = detail.action else { return XCTFail("详情里「重试」还在：改完 Wi‑Fi 也能自己点") }
            XCTAssertEqual(try failedRow().action, .setWiFi, "\(reason)：首页那一行先给改 Wi‑Fi")
        }
        XCTAssertEqual(CastCopy.chineseSimplified.retryAnyway, "仍然重试")
        snapshot.lastEnding = ending(.phoneDidNotConnectOnHotspot)
        let hotspot = chinese.castDetail(snapshot, history: nil)
        XCTAssertEqual(hotspot.status, "使用个人热点时未能连接车载界面")
        XCTAssertTrue(hotspot.explanation?.contains("请关闭手机的个人热点") ?? false)
        XCTAssertTrue(hotspot.offersWiFiSettings)
        XCTAssertFalse(hotspot.prefersWiFiSettings, "这一种「重试」是主的")
        guard case .retry = try failedRow().action else { return XCTFail("车机连手机热点：首页照常给「重试」") }
        XCTAssertEqual(CastCopy.chineseSimplified.changeWiFi, "修改车机热点")

        // 手机已回到同一车机热点网段、满 55 s 仍未连回投屏——独立文案，不引导用户去系统设置重连热点；
        // 首页照旧给「重试」，详情里保留改密码备选按钮（不标成主按钮）。
        snapshot.lastEnding = ending(.wifiRejoinedWithoutConnection)
        let rejoined = chinese.castDetail(snapshot, history: nil)
        XCTAssertEqual(rejoined.status, "回到车机热点后未能连接车载界面")
        XCTAssertEqual(rejoined.explanation, "请重试；若反复出现，再核对此处保存的热点密码。")
        XCTAssertFalse(rejoined.explanation?.contains("无线局域网") ?? false, "已回热点，不得支用户去系统 Wi‑Fi 设置")
        XCTAssertTrue(rejoined.offersWiFiSettings)
        XCTAssertFalse(rejoined.prefersWiFiSettings, "这一种「重试」是主的")
        guard case .retry = try failedRow().action else { return XCTFail("已回热点未连回：首页照常给「重试」") }
    }

    /// 浏览器模式下使用「投屏 Wi‑Fi」文案，
    /// 手动换网中明说「正在连接“<网络名>”」（清理控制字符）、失败说「未能连接“<网络名>”」且不把名字写进失败对象或诊断，
    /// 自动连接不换网（wifiNameMismatch）首页保留开始/重试、车机模式一句不变。
    func testBrowserModeUsesCastingWiFiCopyAndShowsSwitchingNetworkName() throws {
        let browserPeer = DiscoveredPeer(
            id: "browser-receiver", name: "浏览器车机", sinkID: SinkID("browser.receiver"))
        var receivers = ReceiverList()
        receivers.apply(.appeared(browserPeer), from: browserPeer.sinkID)
        let browserRow = try XCTUnwrap(receivers.rows.first)
        let savedKey = CastPresentation.wifiKey(for: browserPeer)
        let savedWiFi = [savedKey: CarWiFiSummary(networkName: "Car\nWiFi\t1", hasPassword: true)]
        let en0 = LocalAddress(interfaceName: "en0", address: "10.0.0.10", prefixLength: 24)

        // 1. 浏览器模式未存 Wi‑Fi：首页与详情说「尚未设置投屏 Wi‑Fi」，不叫「车机热点」。
        let idleSnap = CastSnapshot(
            receivers: receivers, session: nil, lastEnding: nil,
            settings: CastSettings(), lastReceiver: nil,
            sources: [SourceID("carplay.same-device")], selectedSource: SourceID("carplay.same-device"),
            receiverProtocols: [SinkID("browser.receiver")],
            selectedReceiverProtocol: SinkID("browser.receiver"), localAddresses: [en0])
        let idleHome = chinese.castHome(
            idleSnap, receiverProtocol: SinkID("browser.receiver"), savedWiFi: [:])
        XCTAssertEqual(idleHome.rows.first?.subtitle, "尚未设置投屏 Wi‑Fi")
        let idleDetail = chinese.castDetail(idleSnap, history: nil, receiver: browserRow, savedWiFi: [:])
        XCTAssertEqual(idleDetail.status, "尚未设置投屏 Wi‑Fi")
        XCTAssertFalse(idleDetail.status?.contains("车机热点") ?? false)

        // 2. 浏览器模式换网中（isSwitchingWiFi）：首页和详情显示「正在连接“Car WiFi 1”」（控制字符已清理）。
        let switchingSession = SessionSnapshot(
            peer: browserPeer, source: SourceID("carplay.same-device"), phase: .connecting,
            reconnects: 0, throughput: .zero, audio: .idle,
            sourceActivity: SourceActivity(isSwitchingWiFi: true))
        let switchingSnap = CastSnapshot(
            receivers: receivers, session: switchingSession, lastEnding: nil,
            settings: CastSettings(), lastReceiver: nil,
            sources: [SourceID("carplay.same-device")], selectedSource: SourceID("carplay.same-device"),
            receiverProtocols: [SinkID("browser.receiver")],
            selectedReceiverProtocol: SinkID("browser.receiver"), localAddresses: [en0])
        let switchingHome = chinese.castHome(
            switchingSnap, receiverProtocol: SinkID("browser.receiver"), savedWiFi: savedWiFi)
        XCTAssertEqual(switchingHome.rows.first?.subtitle, "正在连接“Car WiFi 1”")
        XCTAssertEqual(switchingHome.rows.first?.state, .busy)
        let switchingDetail = chinese.castDetail(
            switchingSnap, history: nil, receiver: browserRow, savedWiFi: savedWiFi)
        XCTAssertEqual(switchingDetail.status, "正在连接“Car WiFi 1”")
        XCTAssertEqual(switchingDetail.explanation, "手机正在连接此 Wi‑Fi，最多等 30 秒；连接后将自动开始投屏。")

        // 3. 浏览器模式 30 s 换网失败（wifiCredentialsFailed）：带网络名说「未能连接“Car WiFi 1”」，无名时走兜底。
        var failedSnap = idleSnap
        failedSnap.lastEnding = SessionEnding(
            peer: browserPeer, source: SourceID("carplay.same-device"),
            cause: .failed(CastFailure(stage: .handshake, reason: .wifiCredentialsFailed, detail: "")))
        let failedHome = chinese.castHome(
            failedSnap, receiverProtocol: SinkID("browser.receiver"), savedWiFi: savedWiFi)
        XCTAssertEqual(failedHome.rows.first?.subtitle, "未能连接“Car WiFi 1”")
        let failedDetail = chinese.castDetail(
            failedSnap, history: nil, receiver: browserRow, savedWiFi: savedWiFi)
        XCTAssertEqual(failedDetail.status, "未能连接“Car WiFi 1”")
        XCTAssertEqual(failedDetail.explanation, "请核对此处保存的 Wi‑Fi 名称和密码，并确认该 Wi‑Fi 在附近，然后重试。")
        let failedFallback = chinese.failure(
            CastFailure(stage: .handshake, reason: .wifiCredentialsFailed, detail: ""),
            receiver: browserPeer)
        XCTAssertEqual(failedFallback.message, "手机未能连接保存的投屏 Wi‑Fi。", "记录/无名兜底不得带明文网络名")

        // 4. 浏览器模式自动连接不换网（wifiNameMismatch）：≤17 字不截断，且首页仍允许点「重试」手动换网。
        failedSnap.lastEnding = SessionEnding(
            peer: browserPeer, source: SourceID("carplay.same-device"),
            cause: .failed(CastFailure(stage: .handshake, reason: .wifiNameMismatch, detail: "")))
        let mismatchHome = chinese.castHome(
            failedSnap, receiverProtocol: SinkID("browser.receiver"), savedWiFi: savedWiFi)
        XCTAssertEqual(mismatchHome.rows.first?.subtitle, "投屏 Wi‑Fi 与当前网络不一致")
        guard case .retry? = mismatchHome.rows.first?.action else {
            return XCTFail("浏览器模式自动连接因网段不一致失败时，首页应允许直接重试手动换网")
        }
        let mismatchDetail = chinese.castDetail(
            failedSnap, history: nil, receiver: browserRow, savedWiFi: savedWiFi)
        XCTAssertFalse(mismatchDetail.prefersWiFiSettings, "浏览器模式 wifiNameMismatch 重试应为主按钮")
        XCTAssertEqual(mismatchDetail.explanation, "自动连接不会切换 Wi‑Fi。请手动开始投屏，或修改此处保存的投屏 Wi‑Fi。")

        // 5. 浏览器模式表单与其余会出现的失败建议均不说「车机热点」；车机模式一字不变。
        let browserSection = chinese.wifiSection(
            WiFiForm(networkName: "CarWiFi", password: ""), saved: savedWiFi[savedKey], forBrowser: true)
        XCTAssertEqual(browserSection.title, "投屏 Wi‑Fi")
        XCTAssertEqual(browserSection.clearTitle, "清除投屏 Wi‑Fi 信息")
        XCTAssertEqual(browserSection.clearMessage, "已保存的 Wi‑Fi 名称和密码将从本机删除。")
        XCTAssertFalse(browserSection.footer.contains("车机热点"))
        XCTAssertFalse(browserSection.problem?.contains("车机热点") ?? false)

        for reason in [
            CastFailure.Reason.phoneDidNotConnect, .phoneDidNotConnectOnHotspot, .phoneHasNoLocalNetwork,
        ] {
            let browserAdvice = CastCopy.chineseSimplified.reasonSuggestion(reason, forBrowser: true)
            XCTAssertFalse(browserAdvice.contains("车机热点"), "\(reason) 浏览器建议不应再提车机热点")
            let carAdvice = CastCopy.chineseSimplified.reasonSuggestion(reason, forBrowser: false)
            XCTAssertNotEqual(browserAdvice, carAdvice, "\(reason) 浏览器与车机模式建议应区分")
            if reason == .phoneDidNotConnectOnHotspot {
                XCTAssertTrue(carAdvice.contains("个人热点"), "\(reason) 车机模式建议应提示关闭个人热点")
            } else {
                XCTAssertTrue(carAdvice.contains("车机热点"), "\(reason) 车机模式建议应保持车机热点说法")
            }
        }
    }

    /// 填错 Wi‑Fi、手机被踢下网络、车机跟着离开列表：失败那一行原来是灰的「开始投屏」，现在照样给可点的
    /// 「修改车机热点」；详情说车机是手机连回原来的 Wi‑Fi 就回来，不说重开投屏应用。别的原因照旧。
    func testAWiFiFailureWhoseCarLeftTheListStillOffersToFixTheWiFi() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let before = await world.controller.snapshot
        let failed = try XCTUnwrap(before.lastEnding)
        world.withdrawCar()
        try await world.waitUntil("车机不在列表里") { snapshot in
            !snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let gone = await world.controller.snapshot
        let failing = { (reason: CastFailure.Reason) -> CastSnapshot in
            var snapshot = gone
            snapshot.lastEnding = SessionEnding(
                peer: failed.peer, source: failed.source,
                cause: .failed(CastFailure(stage: .media, reason: reason, detail: "")))
            return snapshot
        }
        let failedRow = { (snapshot: CastSnapshot) in
            self.chinese.castHome(snapshot, receiverProtocol: Self.easyConn).rows.first {
                $0.state == .failed
            }
        }
        for reason in [CastFailure.Reason.wifiNameMismatch, .wifiCredentialsFailed] {
            let row = try XCTUnwrap(failedRow(failing(reason)))
            XCTAssertNil(row.receiver, "车机不在列表里")
            XCTAssertEqual(row.action, .setWiFi, "\(reason)")
            XCTAssertTrue(row.canAct, "\(reason)：点得动，不是灰的「开始投屏」")
            let detail = chinese.castDetail(failing(reason), history: nil)
            XCTAssertTrue(detail.offersWiFiSettings, "\(reason)")
            // 名称不对：手机自己连得回去；密码不对：建议里说了去设置里重新连
            let back = reason == .wifiNameMismatch ? "手机重新连接车机热点后，车机将重新出现" : "中重新连接车机热点"
            XCTAssertTrue(detail.explanation?.contains(back) ?? false, "\(reason)")
            XCTAssertFalse(
                detail.explanation?.contains(CastCopy.chineseSimplified.failedCarGone) ?? true,
                "\(reason)：不是投屏应用退了")
        }
        let other = try XCTUnwrap(failedRow(failing(.receiverNotActivated)))
        XCTAssertEqual(other.action, .start, "别的原因照旧")
        XCTAssertFalse(other.canAct)
    }

    /// 存好 Wi‑Fi 时车机不在列表里，等它重新出现再开投（`castWhenListed`）：那一行转圈说在等、按钮「取消」，
    /// 详情说存好了、最多等一分钟；一分钟没等到那一句换掉、详情说怎么办。它回来之后，失败之后已经改过 Wi‑Fi 的那一次给「重试」。
    func testWhileWaitingForTheCarToReappearTheRowSaysSoAndCanBeCancelled() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let before = await world.controller.snapshot
        let failed = try XCTUnwrap(before.lastEnding)
        let ending = SessionEnding(
            peer: failed.peer, source: failed.source,
            cause: .failed(CastFailure(stage: .media, reason: .wifiNameMismatch, detail: "")))
        let failedRow = { (snapshot: CastSnapshot, savedAfter: SessionEnding?) in
            self.chinese.castHome(snapshot, receiverProtocol: Self.easyConn, wifiSavedAfter: savedAfter).rows
                .first {
                    $0.state == .failed || $0.state == .busy
                }
        }
        world.withdrawCar()
        try await world.waitUntil("车机不在列表里") { snapshot in
            !snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        var gone = await world.controller.snapshot
        gone.lastEnding = ending
        gone.awaitedReceiver = AwaitedReceiver(peer: failed.peer, state: .waiting)
        let waiting = try XCTUnwrap(failedRow(gone, ending))
        XCTAssertEqual(waiting.subtitle, "正在等待车机重新出现")
        XCTAssertEqual(waiting.state, .busy)
        XCTAssertEqual(waiting.action, .stopWaiting)
        XCTAssertTrue(waiting.canAct)
        let waitingDetail = chinese.castDetail(gone, history: nil)
        XCTAssertEqual(waitingDetail.status, "正在等待车机重新出现")
        XCTAssertEqual(waitingDetail.action, .stopWaiting)
        XCTAssertEqual(waitingDetail.explanation, "已保存。车机重新出现后将自动开始投屏，最多等待一分钟。")
        XCTAssertTrue(waitingDetail.offersWiFiSettings, "等的时候还能再改一次")

        gone.awaitedReceiver = AwaitedReceiver(peer: failed.peer, state: .timedOut)
        let timedOut = try XCTUnwrap(failedRow(gone, ending))
        XCTAssertEqual(timedOut.subtitle, "车机未重新出现")
        XCTAssertEqual(timedOut.action, .setWiFi, "它还不在列表里：照样给改 Wi‑Fi")
        let timedOutDetail = chinese.castDetail(gone, history: nil)
        XCTAssertEqual(timedOutDetail.status, "车机未重新出现")
        XCTAssertTrue(timedOutDetail.explanation?.hasSuffix("车机出现后轻点「重试」。") ?? false)

        world.announceCar()
        try await world.waitUntil("车机回到列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        var back = await world.controller.snapshot
        back.lastEnding = ending
        XCTAssertEqual(try XCTUnwrap(failedRow(back, nil)).action, .setWiFi, "没改过 Wi‑Fi：先给改")
        guard case .retry? = failedRow(back, ending)?.action else {
            return XCTFail("失败之后改过 Wi‑Fi、它又在列表里：给「重试」")
        }
        let earlier = SessionEnding(
            peer: failed.peer, source: failed.source,
            cause: .failed(CastFailure(stage: .media, reason: .wifiCredentialsFailed, detail: "")))
        XCTAssertEqual(try XCTUnwrap(failedRow(back, earlier)).action, .setWiFi, "改在更早那一次失败之后：这一次照样先给改")
    }

    /// 密码填错一次，手机里记的车机热点密码也成了错的，自己连不回去：失败那一句说清
    /// 次序——先改对这里的，再去设置里重新连上车机热点、连上回来；存好之后等车机重新出现的那一分钟也这么说。名称不对的那一种
    /// 手机会自己连回去，不说。
    func testAWrongPasswordSaysToRejoinTheHotspotInSettingsAfterFixingIt() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let before = await world.controller.snapshot
        let failed = try XCTUnwrap(before.lastEnding)
        world.withdrawCar()
        try await world.waitUntil("车机不在列表里") { snapshot in
            !snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        var gone = await world.controller.snapshot
        let failing = { (reason: CastFailure.Reason) in
            SessionEnding(
                peer: failed.peer, source: failed.source,
                cause: .failed(CastFailure(stage: .media, reason: reason, detail: "")))
        }
        let rejoin = "请在手机「设置 › 无线局域网」中重新连接车机热点（需再次输入密码），然后返回 CastLink。"
        gone.lastEnding = failing(.wifiCredentialsFailed)
        let detail = try XCTUnwrap(chinese.castDetail(gone, history: nil).explanation)
        XCTAssertTrue(detail.hasPrefix("可能因系统未能及时重新连接，或密码有误、未填写。请核对此处密码无误后"), detail)
        XCTAssertTrue(detail.contains("在手机「设置 › 无线局域网」中重新连接车机热点，然后返回 CastLink"), detail)
        XCTAssertFalse(detail.contains(CastCopy.chineseSimplified.failedCarGoneAfterWiFi), "建议里已经说了，不再补一句")
        for word in ["覆盖", "系统密码"] { XCTAssertFalse(detail.contains(word), word) }
        gone.awaitedReceiver = AwaitedReceiver(peer: failed.peer, state: .waiting)
        let waiting = try XCTUnwrap(chinese.castDetail(gone, history: nil).explanation)
        XCTAssertEqual(waiting, "已保存。车机重新出现后将自动开始投屏，最多等待一分钟。\n手机当前未连接车机热点。" + rejoin)
        gone.lastEnding = failing(.wifiNameMismatch)
        XCTAssertFalse(
            try XCTUnwrap(chinese.castDetail(gone, history: nil).explanation)
                .contains(CastCopy.chineseSimplified.rejoinCarHotspot),
            "名称不对：手机自己连得回去")
    }

    /// 没开始成的那一类失败之后车机下线又出现、不自动连：失败那一行留着原因，按钮一直可点
    /// （重试；Wi‑Fi 对不上的先给改 Wi‑Fi），不换回普通的「开始投屏」。
    func testAFailedCarThatComesBackKeepsItsReasonAndAButton() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let before = await world.controller.snapshot
        let failed = try XCTUnwrap(before.lastEnding)
        world.withdrawCar()
        try await world.waitUntil("车机不在列表里") { snapshot in
            !snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        world.announceCar()
        try await world.waitUntil("车机回到列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        var back = await world.controller.snapshot
        let cases: [(CastFailure.Reason, String)] = [
            (.phoneDidNotConnect, "手机未能连接车载界面"), (.carPlayNotOffered, "手机未提供车载界面"),
            (.wifiNameMismatch, "保存的车机热点名称不匹配"),
        ]
        for (reason, line) in cases {
            back.lastEnding = SessionEnding(
                peer: failed.peer, source: failed.source,
                cause: .failed(CastFailure(stage: .media, reason: reason, detail: "")))
            let row = try XCTUnwrap(
                chinese.castHome(back, receiverProtocol: Self.easyConn).rows.first { $0.state == .failed },
                "\(reason)：还是失败的那一行")
            XCTAssertNotNil(row.receiver, "\(reason)：它在列表里")
            XCTAssertEqual(row.subtitle, line, "\(reason)：原因还在")
            XCTAssertTrue(row.canAct, "\(reason)：按钮点得动")
            switch row.action {
            case .retry: XCTAssertNotEqual(reason, .wifiNameMismatch)
            case .setWiFi: XCTAssertEqual(reason, .wifiNameMismatch, "Wi‑Fi 对不上的先给改 Wi‑Fi")
            default: XCTFail("\(reason)：\(row.action) 不是「重试」也不是改 Wi‑Fi")
            }
        }
    }

    /// 车机弹「未激活」、点了确认之后投屏应用退出、车机离开列表：详情说是谁的授权、怎么激活，再说怎么让车机回来
    /// （重试不了，不留死胡同）；车机还在列表里时照常给「重试」，不说这一句。
    func testANotActivatedCarThatLeftTheListSaysHowToBringItBack() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        let failed = try XCTUnwrap(snapshot.lastEnding)
        let notActivated = SessionEnding(
            peer: failed.peer, source: failed.source,
            cause: .failed(CastFailure(stage: .handshake, reason: .receiverNotActivated, detail: "")))
        snapshot.lastEnding = notActivated
        let listed = chinese.castDetail(snapshot, history: nil)
        XCTAssertEqual(listed.explanation, CastCopy.chineseSimplified.carNotActivatedHow)
        guard case .retry = listed.action else { return XCTFail("还在列表里：照常重试") }

        world.withdrawCar()
        try await world.waitUntil("车机不在列表里") { snapshot in
            !snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        var gone = await world.controller.snapshot
        gone.lastEnding = notActivated
        let detail = chinese.castDetail(gone, history: nil)
        XCTAssertNil(detail.action)
        XCTAssertEqual(
            detail.explanation,
            CastCopy.chineseSimplified.carNotActivatedHow + "\n"
                + "车机已不在列表中。在车机上重新打开投屏应用后，车机将重新出现，可能需要一分钟。")

        let browser = DiscoveredPeer(id: "0.0.0.0:8080", name: "", sinkID: SinkID("browser.receiver"))
        gone.lastEnding = SessionEnding(peer: browser, source: failed.source, cause: failed.cause)
        let web = chinese.castDetail(gone, history: nil)
        // 拿文案表里那一句去比，不写死字面：那一句的字改过，这里原来写死的旧字就再也撞不上、恒真了
        XCTAssertFalse(
            web.explanation?.contains(CastCopy.chineseSimplified.failedCarGone) ?? false,
            "车机浏览器不是在网络上找到的车机，不说它不在列表里")
    }

    func testAFailedCarThatLeftTheListStillHasItsRow() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        world.withdrawCar()
        try await world.waitUntil("车机不在列表里") { snapshot in
            !snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let gone = home(await world.controller.snapshot)
        XCTAssertEqual(gone.rows.map(\.state), [.failed])
        XCTAssertNil(gone.rows.first?.receiver, "不在列表里了：那一行还在，点它进详情")
        XCTAssertTrue(gone.searching, "车机都不在：照样在找")
    }

    /// 实车上出了画面之后，车机可能不再出现在发现列表里：
    /// 投着的那一行、「停止投屏」、预览和三行实时数照样在它下面，不冒「正在搜索车机」；详情照样能停。
    func testTheCastingRowStaysWhenTheCarIsNoLongerListedWhileCasting() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        world.withdrawCar()
        try await world.waitUntil("车机不在列表里") { snapshot in
            !snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let snapshot = await world.controller.snapshot
        guard case .streaming? = snapshot.session?.phase else { return XCTFail("车机下线不该打断投屏") }
        let casting = home(snapshot)
        let row = try XCTUnwrap(casting.rows.first)
        XCTAssertEqual(casting.rows.map(\.state), [.live])
        XCTAssertNil(row.receiver, "不在列表里了")
        XCTAssertEqual(row.action, .stop, "「停止投屏」照样在")
        XCTAssertFalse(casting.searching, "投着：不冒「正在搜索车机」")
        XCTAssertFalse(casting.offersManualConnection)
        XCTAssertEqual(casting.preview?.rowID, row.id, "预览照样在它下面")
        XCTAssertEqual(casting.liveStatsRowID, row.id, "三行实时数照样在它下面")
        XCTAssertNotNil(casting.cardStatus, "合成一张卡时那一句照样有")
        XCTAssertEqual(chinese.castDetail(snapshot, history: nil).action, .stop, "详情照样能停")
        await world.controller.stopCasting()
    }

    // MARK: 状态那一句

    /// 车载界面在「已连接」这一步最长停 45 秒：那一行说在等它，详情里说可能要等几十秒。别的源、别的阶段照旧。
    func testTheRowSaysWhatTheInCarInterfaceIsWaitingFor() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        XCTAssertEqual(session.source, SourceID("carplay.same-device"))
        XCTAssertEqual(home(snapshot).rows.first?.subtitle, "正在连接")
        XCTAssertEqual(home(snapshot).rows.first?.state, .busy)

        session.phase = .starting(.hd1080p30)
        snapshot.session = session
        XCTAssertEqual(home(snapshot).rows.first?.subtitle, "已连接，正在等待车载界面")
        XCTAssertEqual(home(snapshot).rows.first?.state, .busy)
        XCTAssertEqual(
            chinese.castDetail(snapshot, history: nil).explanation, "手机的车载界面就绪后将显示画面，可能需要数十秒。")
        XCTAssertEqual(
            CastPresentation(copy: .english).status(of: session).title,
            "Connected. Waiting for the in-car interface.")

        session.source = SourceID("carplay.loopback")
        XCTAssertEqual(chinese.status(of: session).title, "已连接，正在等待车载界面")
        session.source = SourceID("demo.other")
        XCTAssertEqual(chinese.status(of: session).title, "已连接，正在启动画面")
    }

    /// 车载界面等了几秒还没画面（`waitedForInCar`，计时在 `CastViewModel`）：那一行和详情的说明换成关开一次 Wi‑Fi 的做法
    /// （等 15 秒、让开源自己踢 Wi‑Fi 的那几秒；真机上这样通过）。按钮照旧是「停止投屏」；出了画面、别的阶段都不提。
    func testWaitingTooLongForTheInCarInterfaceSuggestsTurningWiFiOffAndOn() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        func row(_ waited: Bool) -> CastHomeRow? {
            chinese.castHome(snapshot, receiverProtocol: Self.easyConn, waitedForInCar: waited).rows.first
        }
        XCTAssertEqual(row(true)?.subtitle, "正在连接", "还没连上：不提")

        session.phase = .starting(.hd1080p30)
        snapshot.session = session
        XCTAssertTrue(CastPresentation.isWaitingForInCar(snapshot))
        XCTAssertEqual(row(false)?.subtitle, "已连接，正在等待车载界面")
        XCTAssertEqual(row(true)?.subtitle, "仍在等待：可关闭 Wi‑Fi 后重新打开")
        XCTAssertEqual(row(true)?.action, .stop)
        XCTAssertEqual(
            chinese.castDetail(snapshot, history: nil, waitedForInCar: true).explanation,
            "数秒后仍无画面时：打开控制中心，关闭 Wi‑Fi，两秒后重新打开，期间请勿离开 CastLink。")

        session.phase = .streaming(.hd1080p30)
        snapshot.session = session
        XCTAssertFalse(CastPresentation.isWaitingForInCar(snapshot))
        XCTAssertTrue(row(true)?.subtitle.hasPrefix("正在投屏") ?? false, "出了画面就不提")
    }

    /// 关开 Wi‑Fi 的那一句只对「手机连着 Wi‑Fi」说。只开着个人热点的那一档手机根本没连 Wi‑Fi，等够了也照旧说在等车载界面：
    /// 走这一档时屏上等到的是「可关开一次 Wi‑Fi」。
    func testTheWiFiHintIsOnlyGivenWhileThePhoneIsOnWiFi() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        session.phase = .starting(.hd1080p30)
        snapshot.session = session
        func row(_ waited: Bool) -> CastHomeRow? {
            chinese.castHome(snapshot, receiverProtocol: Self.easyConn, waitedForInCar: waited).rows.first
        }
        XCTAssertEqual(row(true)?.subtitle, "仍在等待：可关闭 Wi‑Fi 后重新打开", "演示世界里手机连着 Wi‑Fi")

        snapshot.localAddresses = [
            LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
        ]
        XCTAssertTrue(CastPresentation.isWaitingForInCar(snapshot))
        XCTAssertEqual(row(true)?.subtitle, "已连接，正在等待车载界面", "只开着个人热点：不提关开 Wi‑Fi")
        XCTAssertEqual(row(true)?.action, .stop)
        XCTAssertEqual(
            chinese.castDetail(snapshot, history: nil, waitedForInCar: true).explanation,
            "手机的车载界面就绪后将显示画面，可能需要数十秒。")

        snapshot.localAddresses = [
            LocalAddress(interfaceName: "pdp_ip0", address: "10.20.30.40", prefixLength: 30)
        ]
        XCTAssertEqual(row(true)?.subtitle, "已连接，正在等待车载界面", "只有蜂窝：也不提")
    }

    /// 内容源正在让手机重新连一次 Wi‑Fi（`SourceActivity.isReconnectingWiFi`）：那一行和详情说这件事，等够 15 秒的关开提示这时不出；
    /// 连完了手机还是没来（`hasReconnectedWiFi`），提示照出。接收端因为那一两秒断网在重连时，说的也是它。
    func testWhileTheSourceReconnectsWiFiTheRowSaysSoAndHoldsTheHint() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        func row(_ waited: Bool) -> CastHomeRow? {
            chinese.castHome(snapshot, receiverProtocol: Self.easyConn, waitedForInCar: waited).rows.first
        }
        session.phase = .starting(.hd1080p30)
        session.sourceActivity = SourceActivity(isReconnectingWiFi: true)
        snapshot.session = session
        XCTAssertEqual(row(false)?.subtitle, "正在重新连接 Wi‑Fi，可能需半分钟")
        XCTAssertEqual(row(true)?.subtitle, "正在重新连接 Wi‑Fi，可能需半分钟", "正在连的那几秒不提示关开")
        XCTAssertEqual(row(true)?.state, .busy)
        XCTAssertEqual(row(true)?.action, .stop)
        let detail = chinese.castDetail(snapshot, history: nil, waitedForInCar: true)
        XCTAssertEqual(detail.status, "正在重新连接 Wi‑Fi，可能需半分钟")
        XCTAssertEqual(
            detail.explanation, "手机的 Wi‑Fi 会断开并自动重新连接，车机热点可能需要半分钟以上，请稍候无需操作。")
        XCTAssertEqual(
            CastPresentation(copy: .english).status(of: session).title,
            "Reconnecting Wi‑Fi (may take 30+ s)")

        session.phase = .reconnecting(
            attempt: 1, cause: CastFailure(stage: .media, reason: .connectionLost, detail: ""))
        snapshot.session = session
        XCTAssertEqual(row(false)?.subtitle, "正在重新连接 Wi‑Fi，可能需半分钟")
        XCTAssertEqual(row(false)?.state, .busy, "是有意断的一两秒，不用警示色")

        session.phase = .starting(.hd1080p30)
        session.sourceActivity = SourceActivity(isReconnectingWiFi: false, hasReconnectedWiFi: true)
        snapshot.session = session
        XCTAssertEqual(row(false)?.subtitle, "已连接，正在等待车载界面")
        XCTAssertEqual(row(true)?.subtitle, "仍在等待：可关闭 Wi‑Fi 后重新打开", "连过了手机还是没来：照出")
        XCTAssertEqual(
            chinese.castDetail(snapshot, history: nil, waitedForInCar: true).explanation,
            "数秒后仍无画面时：打开控制中心，关闭 Wi‑Fi，两秒后重新打开，期间请勿离开 CastLink。")
    }

    /// 一帧都还没送出去就在等网络（开始的时候手机就没连着）：写「等待网络连接」，不说「恢复」「继续」；
    /// 出过画面之后断了网照旧是「等待网络恢复」。
    func testWaitingForANetworkBeforeAnyPictureIsNotCalledRecovering() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        XCTAssertEqual(session.throughput.totalFrames, 0)
        session.phase = .waitingForLink
        snapshot.session = session
        XCTAssertEqual(home(snapshot).rows.first?.subtitle, "等待网络连接")
        XCTAssertEqual(
            chinese.castDetail(snapshot, history: nil).explanation, "手机连接 Wi‑Fi 或热点后，将自动开始投屏。")

        let casting = try await DemoWorld.freeze(at: .casting)
        let castingSnapshot = await casting.controller.snapshot
        var streamed = try XCTUnwrap(castingSnapshot.session)
        streamed.phase = .waitingForLink
        XCTAssertEqual(chinese.status(of: streamed).title, "等待网络恢复")
    }

    /// 开始和停止是同一个位置的同一个按钮：点下开始 1 秒以内点到的「停止」不当真（真机上两遍开始后 0.66、0.80 秒就停了），
    /// 过了 1 秒照常停；没点过开始的（App 重开后接着投的那一遍）照常停。
    func testAStopRightAfterStartIsIgnored() {
        XCTAssertTrue(CastPresentation.ignoresStop(startTappedAt: 100, now: 100.66))
        XCTAssertTrue(CastPresentation.ignoresStop(startTappedAt: 100, now: 100.8))
        XCTAssertFalse(CastPresentation.ignoresStop(startTappedAt: 100, now: 101))
        XCTAssertFalse(CastPresentation.ignoresStop(startTappedAt: 100, now: 105))
        XCTAssertFalse(CastPresentation.ignoresStop(startTappedAt: nil, now: 100.1))
    }

    /// 源让手机重新连过 Wi‑Fi、车机上还没出过画面时接收端在重连：多半是跟着那一秒断网断的（真机上等过 9 秒），
    /// 说「正在重新连接车机」、转圈，不说「连接中断」、不用橙色。没重新连过 Wi‑Fi 的、出过画面之后的重连照旧。
    func testAfterTheSourceReconnectedWiFiTheCarReconnectingIsNotCalledLost() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        XCTAssertEqual(session.throughput.totalFrames, 0)
        let lost = CastFailure(stage: .media, reason: .connectionLost, detail: "")
        session.phase = .reconnecting(attempt: 1, cause: lost)
        session.sourceActivity = SourceActivity(hasReconnectedWiFi: true)
        snapshot.session = session
        let row = try XCTUnwrap(home(snapshot).rows.first)
        XCTAssertEqual(row.subtitle, "正在重新连接车机")
        XCTAssertEqual(row.state, .busy)
        XCTAssertEqual(
            chinese.castDetail(snapshot, history: nil).explanation,
            "手机重新连接 Wi‑Fi 时，与车机的连接随之断开。")

        session.sourceActivity = .idle
        XCTAssertEqual(chinese.status(of: session).title, "连接中断，正在重新连接（第 1 次）", "没重新连过 Wi‑Fi：照旧")
        session.sourceActivity = SourceActivity(hasReconnectedWiFi: true)
        session.phase = .waitingForLink
        XCTAssertEqual(
            chinese.status(of: session).title, "等待网络连接", "Wi‑Fi 连回来了还在等网络：是真断了，不说在重新连接车机")

        let casting = try await DemoWorld.freeze(at: .casting)
        let castingSnapshot = await casting.controller.snapshot
        var streamed = try XCTUnwrap(castingSnapshot.session)
        XCTAssertGreaterThan(streamed.throughput.totalFrames, 0)
        streamed.phase = .reconnecting(attempt: 1, cause: lost)
        streamed.sourceActivity = SourceActivity(hasReconnectedWiFi: true)
        XCTAssertEqual(chinese.status(of: streamed).title, "连接中断，正在重新连接（第 1 次）", "出过画面之后的重连：照旧")
    }

    /// 出过画面之后手机断开了车载界面，源在请它连回来（`SourceActivity.isRecallingPhone`）：那一行橙色转圈说在重新连接、
    /// 不再写分辨率，按钮照旧是「停止投屏」，详情说车机上停在最后一帧；车机切到了别的界面也这样说。
    func testWhenThePhoneDropsAfterThePictureTheRowSaysItIsReconnecting() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        session.sourceActivity = SourceActivity(isRecallingPhone: true)
        snapshot.session = session
        let row = try XCTUnwrap(home(snapshot).rows.first)
        XCTAssertEqual(row.subtitle, "车载界面已断开，正在重新连接")
        XCTAssertEqual(row.state, .recovering)
        XCTAssertEqual(row.action, .stop)
        XCTAssertEqual(
            chinese.castDetail(snapshot, history: nil).explanation,
            "手机网络短暂中断时会出现此情况。重新连接后画面自动恢复，恢复前车机显示最后一帧。")
        XCTAssertEqual(chinese.status(of: session).tone, .attention)

        session.presence = .away
        XCTAssertEqual(chinese.status(of: session).title, "车载界面已断开，正在重新连接", "手机不回来，车机切回来也没有画面")
        XCTAssertEqual(
            CastPresentation(copy: .english).status(of: session).title,
            "In-car interface disconnected. Reconnecting.")
    }

    func testTheCarOnAnotherScreenIsNotAnErrorAndCanStillBeStopped() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        let presenting = chinese.status(of: session)
        session.presence = .away
        let away = chinese.status(of: session)
        XCTAssertEqual(away.title, "车机已切换到其他界面")
        XCTAssertEqual(away.detail, "在车机上再次打开投屏应用后，画面将自动恢复。")
        XCTAssertNotEqual(away.tone, .attention, "不是错误：不用警示色")
        snapshot.session = session
        let row = try XCTUnwrap(home(snapshot).rows.first)
        XCTAssertEqual(row.state, .away)
        XCTAssertEqual(row.subtitle, "车机已切换到其他界面")
        XCTAssertEqual(row.action, .stop, "照常能停")
        session.presence = .recovering
        XCTAssertEqual(chinese.status(of: session), presenting, "画面正在回来：界面照常")
    }

    // MARK: 详情

    func testTheDetailsWhileCastingShowTheNumbers() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let snapshot = await world.controller.snapshot
        let detail = chinese.castDetail(snapshot, history: nil)
        XCTAssertEqual(detail.title, "我的车")
        XCTAssertEqual(detail.state, .live)
        XCTAssertEqual(detail.action, .stop)
        XCTAssertTrue(detail.status?.hasPrefix("正在投屏 · 1904 × 672") ?? false)
        XCTAssertEqual(detail.numbers.map(\.title), ["分辨率", "帧率", "编码格式", "码率", "声音"])
        XCTAssertEqual(detail.numbers.first?.value, "1904 × 672")
        XCTAssertNil(detail.explanation, "格式已经在状态那一句里，不再说一遍")
        XCTAssertNil(detail.history, "记录还没读到")
    }

    // MARK: 先填 Wi‑Fi

    /// 被按住、再出现也不自动连的那一台（只管一直留在前台的那一段，`autoConnectHolds`）：那一行说为什么，
    /// 按钮给能解决的那一个——名称不对给改 Wi‑Fi（存好就投它），没激活给「开始投屏」；行数、位置照旧。
    /// 先后：正在投的那一行、这一次运行里的失败卡、没存 Wi‑Fi 的「需要先设置…」都排在它前面；别的车机被按住不相干。
    func testAHeldCarSaysWhyItDidNotConnectAutomatically() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        let car = try await carRow(world)
        var snapshot = await world.controller.snapshot
        snapshot.selectedSource = SourceID("carplay.same-device")
        snapshot.localAddresses = [
            LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
        ]
        let key = CastPresentation.wifiKey(for: car.peer)
        let saved = [key: CarWiFiSummary(networkName: "车机热点", hasPassword: true)]
        func row(_ saved: [String: CarWiFiSummary]) -> CastHomeRow? {
            chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: saved).rows.first
        }
        func detail() -> CastDetail {
            chinese.castDetail(snapshot, history: nil, receiver: car, savedWiFi: saved)
        }
        XCTAssertEqual(row(saved)?.subtitle, "未在投屏", "没按住：照常")

        snapshot.autoConnectHolds[key] = .wifiNameMismatch
        XCTAssertEqual(row(saved)?.subtitle, "上次热点名称不匹配，未自动连接")
        XCTAssertEqual(row(saved)?.action, .setWiFi, "按钮是「修改车机热点」，存好就投它")
        XCTAssertEqual(row(saved)?.canAct, true)
        XCTAssertEqual(row(saved)?.state, .idle, "不是这一次的失败：不画成红的")
        XCTAssertEqual(detail().status, "上次热点名称不匹配，未自动连接")
        XCTAssertEqual(detail().action, .setWiFi)
        XCTAssertEqual(detail().explanation, CastCopy.chineseSimplified.reasonSuggestion(.wifiNameMismatch))
        // 名称不对被按住之后，这一台存着的 Wi‑Fi 又没了（忽略过、钥匙串读不出）：首页和详情一样先说要填
        let bare = chinese.castDetail(snapshot, history: nil, receiver: car, savedWiFi: [:])
        XCTAssertEqual(bare.status, "尚未设置车机热点")
        XCTAssertEqual(row([:])?.subtitle, bare.status, "首页那一句和详情顶上是同一句")
        XCTAssertEqual(row([:])?.action, .setWiFi)
        XCTAssertEqual(row([:])?.canAct, true)

        snapshot.autoConnectHolds[key] = .receiverNotActivated
        XCTAssertEqual(row(saved)?.subtitle, "上次投屏应用未激活，未自动连接")
        XCTAssertEqual(row(saved)?.action, .start, "车机那头激活之后，点一次就放开")
        XCTAssertEqual(detail().action, .start)
        XCTAssertEqual(
            detail().explanation, CastCopy.chineseSimplified.reasonSuggestion(.receiverNotActivated))
        XCTAssertEqual(row([:])?.subtitle, "尚未设置车机热点", "没存 Wi‑Fi：先说这个")
        XCTAssertEqual(row([:])?.action, .setWiFi)

        snapshot.autoConnectHolds = ["easyconn.reverse|别的车机": .receiverNotActivated]
        XCTAssertEqual(row(saved)?.subtitle, "未在投屏", "别的车机被按住不相干")

        await world.controller.cast(to: car)
        try await streaming(world)
        var casting = await world.controller.snapshot
        casting.autoConnectHolds[key] = .receiverNotActivated
        XCTAssertEqual(home(casting).rows.first?.action, .stop, "正在投它：投着的那一行在前")
        await world.controller.stopCasting()

        let failedWorld = try await DemoWorld.freeze(at: .failedUnreachable)
        var failed = await failedWorld.controller.snapshot
        let failedPeer = try XCTUnwrap(failed.failedPeer)
        failed.autoConnectHolds[CastPresentation.wifiKey(for: failedPeer)] = .receiverNotActivated
        XCTAssertEqual(home(failed).rows.first?.state, .failed, "这一次运行里的失败卡更细：卡在前")
    }

    /// 上一次是车机那边自己停的（司机在车机上退出了投屏、车机换了别的连接）：首页那一行直说，
    /// 不写成「未在投屏」——它还在列表里、却没有自动连回去，要看得出为什么。不是失败：不画成红的，按钮照旧是
    /// 「开始投屏」；详情里说不会自己连回去。别的车机、已经开始了新的一次，都没有这一句；没存 Wi‑Fi 的先说要填。
    func testACarThatStoppedTheCastItselfSaysSo() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        let car = try await carRow(world)
        var snapshot = await world.controller.snapshot
        snapshot.selectedSource = SourceID("carplay.same-device")
        snapshot.localAddresses = [
            LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
        ]
        let key = CastPresentation.wifiKey(for: car.peer)
        let saved = [key: CarWiFiSummary(networkName: "车机热点", hasPassword: true)]
        func row(_ saved: [String: CarWiFiSummary]) -> CastHomeRow? {
            chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: saved).rows.first
        }
        func detail() -> CastDetail {
            chinese.castDetail(snapshot, history: nil, receiver: car, savedWiFi: saved)
        }
        XCTAssertEqual(row(saved)?.subtitle, "未在投屏", "对照：平常")

        snapshot.lastEnding = SessionEnding(
            peer: car.peer, source: SourceID("carplay.same-device"), cause: .receiverAskedToStop)
        // 那十分钟已经放开了（回到过前台、满了十分钟）：这两句收起来，照平常说。
        snapshot.autoConnectPausedByHand = false
        XCTAssertEqual(row(saved)?.subtitle, "未在投屏", "放开了：不再说「车机已停止投屏」")
        XCTAssertEqual(detail().status, "未在投屏")
        XCTAssertNil(detail().explanation, "放开了：不再说「十分钟内不会自动连接」")
        snapshot.autoConnectPausedByHand = true
        XCTAssertEqual(row(saved)?.subtitle, "车机已停止投屏")
        XCTAssertEqual(row(saved)?.state, .idle, "不是失败：不画成红的")
        XCTAssertEqual(row(saved)?.action, .start)
        XCTAssertEqual(row(saved)?.canAct, true)
        XCTAssertEqual(detail().status, "车机已停止投屏", "详情顶上是同一句")
        XCTAssertEqual(detail().action, .start)
        XCTAssertEqual(
            detail().explanation,
            "投屏已在车机上停止，十分钟内不会自动连接；再次打开 CastLink 后恢复。需要投屏时，轻点「开始投屏」。")
        XCTAssertNil(snapshot.lastFailure, "没有失败卡")
        let english = CastPresentation(copy: .english)
        XCTAssertEqual(
            english.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: saved).rows.first?
                .subtitle,
            "The car stopped casting")
        XCTAssertEqual(row([:])?.subtitle, "尚未设置车机热点", "没存 Wi‑Fi：先说这个")
        XCTAssertEqual(row([:])?.action, .setWiFi)

        // 用户在 App 里点的停止、别的车机自己停的：这一行没有这一句。
        snapshot.lastEnding?.cause = .stoppedInApp
        XCTAssertEqual(row(saved)?.subtitle, "未在投屏")
        snapshot.lastEnding = SessionEnding(
            peer: DiscoveredPeer(id: "别处:10930", name: "别的车机", sinkID: car.peer.sinkID, identity: "HU-9"),
            source: SourceID("carplay.same-device"), cause: .receiverAskedToStop)
        XCTAssertEqual(row(saved)?.subtitle, "未在投屏", "别的车机停的不相干")
    }

    /// 车载界面这一路、手机连着 Wi‑Fi、设置里没填：开始和重试都换成「设置车机热点」，没在投的那一句说为什么。
    /// 只开着个人热点（走热点那一路、不带 Wi‑Fi）、填过了、还不知道填没填、内容源不是车载界面的时候照旧。
    /// 「走不走 Wi‑Fi」和车载界面挑地址的规矩（`SameDeviceLocalAddress.choose`）一样：连着 Wi‑Fi（`en0`）就走 Wi‑Fi，
    /// 热点同时开着也一样；没连 Wi‑Fi 时才走热点。
    func testWithoutWiFiSavedStartingAsksForItFirst() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        let car = try await carRow(world)
        var snapshot = await world.controller.snapshot
        snapshot.selectedSource = SourceID("carplay.same-device")
        let wifi = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
        let hotspot = LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
        snapshot.localAddresses = [wifi]
        let summary = CarWiFiSummary(networkName: "车机热点", hasPassword: true)
        let saved = [CastPresentation.wifiKey(for: car.peer): summary]
        func first(_ saved: [String: CarWiFiSummary]?) -> CastHomeRow? {
            chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: saved).rows.first
        }
        func first(_ isSaved: Bool) -> CastHomeRow? { first(isSaved ? saved : [:]) }

        XCTAssertTrue(CastPresentation.castsOverWiFi(snapshot))
        XCTAssertEqual(first(false)?.action, .setWiFi)
        XCTAssertEqual(first(false)?.subtitle, "尚未设置车机热点")
        XCTAssertEqual(first(false)?.canAct, true)
        XCTAssertEqual(first(true)?.action, .start)
        XCTAssertEqual(first(nil)?.action, .start, "还不知道填没填：不拦")
        XCTAssertEqual(
            first(["easyconn.reverse|别的车机": summary])?.action, .setWiFi, "别的车机记着的不拿来试")
        let detail = chinese.castDetail(snapshot, history: nil, receiver: car, savedWiFi: [:])
        XCTAssertEqual(detail.action, .setWiFi)
        XCTAssertEqual(detail.status, "尚未设置车机热点")

        snapshot.localAddresses = [hotspot, wifi]
        XCTAssertTrue(
            CastPresentation.castsOverWiFi(snapshot), "热点和 Wi‑Fi 都开着：走 Wi‑Fi 那一路")
        XCTAssertEqual(first(false)?.action, .setWiFi)
        snapshot.localAddresses = [hotspot]
        XCTAssertFalse(CastPresentation.castsOverWiFi(snapshot), "只开着个人热点：走热点，不带 Wi‑Fi")
        XCTAssertEqual(first(false)?.action, .start)
        snapshot.localAddresses = [
            LocalAddress(interfaceName: "pdp_ip0", address: "10.20.30.40", prefixLength: 32)
        ]
        XCTAssertFalse(CastPresentation.castsOverWiFi(snapshot), "只有蜂窝：没有 Wi‑Fi 可带")
        snapshot.localAddresses = [wifi]
        snapshot.selectedSource = SourceID("test.pattern")
        XCTAssertEqual(first(false)?.action, .start, "内容源不是车载界面：不用 Wi‑Fi")
    }

    /// 冷启动时各台的 Wi‑Fi 还没读出来就点了「开始投屏」：先读完再判断，不当成有、也不当成没有；
    /// 读出来要先填就先弹表单，填过了、不走 Wi‑Fi、没有存 Wi‑Fi 的地方时直接开始。
    func testStartingBeforeTheWiFiIsReadWaitsForIt() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        let car = try await carRow(world)
        var snapshot = await world.controller.snapshot
        snapshot.selectedSource = SourceID("carplay.same-device")
        snapshot.localAddresses = [
            LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
        ]
        let saved = [
            CastPresentation.wifiKey(for: car.peer): CarWiFiSummary(networkName: "车机热点", hasPassword: true)
        ]
        func step(_ saved: [String: CarWiFiSummary]?, pending: Bool) -> CastPresentation.StartStep {
            CastPresentation.startStep(for: car.peer, savedWiFi: saved, wifiPending: pending, snapshot)
        }
        XCTAssertEqual(step(nil, pending: true), .readWiFiFirst, "还没读出来：先读")
        XCTAssertEqual(step([:], pending: false), .setWiFiFirst, "读出来这一台没填：先弹表单")
        XCTAssertEqual(step(saved, pending: false), .cast)
        XCTAssertEqual(step(nil, pending: false), .cast, "没有存 Wi‑Fi 的地方（预览、用例）：不拦")
        snapshot.localAddresses = [
            LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
        ]
        XCTAssertEqual(step(nil, pending: true), .cast, "不走 Wi‑Fi：不用等")
    }

    /// 失败了要重试、又没填 Wi‑Fi：重试也换成「设置车机热点」，那一句照旧说原因；详情里不再另给一个同样的按钮。
    func testARetryWithoutWiFiAsksForItFirst() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedSource = SourceID("carplay.same-device")
        snapshot.localAddresses = [
            LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
        ]
        let failed = try XCTUnwrap(
            chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: [:]).rows.first)
        let before = try XCTUnwrap(chinese.castHome(snapshot, receiverProtocol: Self.easyConn).rows.first)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.subtitle, before.subtitle, "原因照旧")
        XCTAssertEqual(failed.action, .setWiFi)
        let detail = chinese.castDetail(snapshot, history: nil, savedWiFi: [:])
        XCTAssertEqual(detail.action, .setWiFi)
        XCTAssertFalse(detail.offersWiFiSettings)
    }

    // MARK: 点哪一台，详情说哪一台

    /// 详情说的是在首页点的那一台：不是正在投的、刚失败的那一台时，不去说别的车机的那一次；没在投就给「开始投屏」，
    /// 投着别的那台时那个按钮摆着、灰着（先停那一台；和首页那一行一样）。点的就是正在投的那一台时照旧。
    func testTheDetailsAreAboutTheCarThatWasTapped() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        let casting = try XCTUnwrap(snapshot.session?.peer)
        let bravo = DiscoveredPeer(
            id: "192.168.43.20:10930", name: "Bravo", sinkID: Self.easyConn, identity: "HU-B")
        snapshot.receivers.apply(.appeared(bravo), from: Self.easyConn)
        let bravoRow = try XCTUnwrap(snapshot.receivers.rows.first { $0.peer.id == bravo.id })
        let castingRow = try XCTUnwrap(snapshot.receivers.rows.first { $0.peer.id == casting.id })

        let aboutBravo = chinese.castDetail(snapshot, history: nil, receiver: bravoRow)
        XCTAssertEqual(aboutBravo.title, "Bravo")
        XCTAssertEqual(aboutBravo.state, .idle)
        XCTAssertEqual(aboutBravo.status, "未在投屏")
        XCTAssertEqual(aboutBravo.action, .start, "投着别的那一台：按钮摆着")
        XCTAssertFalse(aboutBravo.canAct, "……灰着：先停那一台")
        let aboutTheCastingOne = chinese.castDetail(snapshot, history: nil, receiver: castingRow)
        XCTAssertEqual(aboutTheCastingOne.action, .stop)
        XCTAssertTrue(aboutTheCastingOne.canAct)

        snapshot.session = nil
        let idle = chinese.castDetail(snapshot, history: nil, receiver: bravoRow)
        XCTAssertEqual(idle.action, .start)
        XCTAssertTrue(idle.canAct)
    }

    /// 这一次投屏还在暂定的那一台上（带着热点去连、没在网络上认出车机）、是替清单里一台记着的车机起的：详情的
    /// 标题是那一台的名字，和首页那一行一样；不知道是替哪一台的，照旧是蓝牙里听到的名字。
    func testTheDetailOfACastStillOnTheProvisionalPeerIsNamedAfterItsCar() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        snapshot.session?.peer = DiscoveredPeer(
            id: "bluetooth", name: "蓝牙里的名字", sinkID: Self.easyConn, origin: .bluetooth)
        let key = ReceiverInterfaceSize.key(sinkID: Self.easyConn.raw, identity: "HU-A")
        snapshot.cars = [
            CarEntry(
                id: key, name: "我的车", sinkID: Self.easyConn, remembered: true, settingsKey: key,
                activity: .joiningHotspot(elapsedSeconds: 2, limitSeconds: 30, hotspot: .fromBluetooth))
        ]
        XCTAssertEqual(chinese.castDetail(snapshot, history: nil).title, "我的车")
        snapshot.cars = []
        XCTAssertEqual(chinese.castDetail(snapshot, history: nil).title, "蓝牙里的名字")
    }

    // MARK: CL 的「自动搜索车机」

    /// 选了 CL：「自动搜索车机」不是一台车，但也是 CL 的连法——车机自己不来查询时，除了手动连接还有它能点（广播，谁先回连谁）。
    /// 排在车机和「正在搜索车机」后面；点了以后进度就在它那一行说，不另补一行。
    func testCLOffersItsAutomaticSearchAfterTheCars() async throws {
        let carLife = SinkID("carlife")
        let auto = DiscoveredPeer(
            id: CastPresentation.carLifeAutoPeerID, name: "CarLife（自动查找车机）", sinkID: carLife)
        let carLifePeer = DiscoveredPeer(
            id: "192.168.43.80:7999", name: "CarLife 车机 192.168.43.80", sinkID: carLife)
        var snapshot = await DemoWorld(clock: VirtualClock()).controller.snapshot
        var list = ReceiverList()
        list.apply(.appeared(auto), from: carLife)
        snapshot.receivers = list
        let alone = home(snapshot, carLife)
        XCTAssertEqual(alone.rows, [], "它不是一台车")
        XCTAssertTrue(alone.searching, "还没有车机：照样「正在搜索车机」")
        XCTAssertEqual(alone.fallbacks.map(\.title), ["自动搜索车机（实验性）"])
        XCTAssertEqual(alone.fallbacks.map(\.subtitle), ["连接首个响应的车机"])
        XCTAssertEqual(alone.fallbacks.map(\.action), [.start])
        XCTAssertEqual(alone.fallbacks.map(\.canAct), [true])
        XCTAssertEqual(home(snapshot).fallbacks, [], "别的协议没有这一条")
        XCTAssertEqual(home(snapshot, Self.browser).fallbacks, [], "浏览器只有它自己那一组")

        list.apply(.appeared(carLifePeer), from: carLife)
        snapshot.receivers = list
        let found = home(snapshot, carLife)
        XCTAssertEqual(found.rows.map(\.title), ["车机 192.168.43.80"])
        XCTAssertFalse(found.searching)
        XCTAssertEqual(found.fallbacks.map(\.title), ["自动搜索车机（实验性）"], "找到车机以后它还在，排在车机后面")

        let world = try await DemoWorld.freeze(at: .casting)
        var casting = await world.controller.snapshot
        casting.session?.peer = auto
        casting.receivers = list
        let live = home(casting, carLife)
        XCTAssertEqual(live.rows.map(\.title), ["车机 192.168.43.80"], "进度就在它那一行，不另补一行")
        XCTAssertEqual(live.rows.map(\.canAct), [false], "投着的时候别的车机不能开始")
        XCTAssertEqual(live.fallbacks.map(\.state), [.live])
        XCTAssertEqual(live.fallbacks.map(\.action), [.stop])
    }

    // MARK: 设置里的「投屏协议」

    func testTheProtocolIsChosenInSettingsAndLockedWhileCasting() {
        let protocols = [Self.easyConn, SinkID("carlife"), Self.browser]
        let idle = chinese.protocolChoice(protocols, selected: Self.easyConn, casting: false)
        XCTAssertEqual(idle.options.map(\.title), ["EasyConn", "CL", "浏览器"], "第一种写协议名，另一种车机协议只写简写")
        XCTAssertEqual(idle.selected, Self.easyConn)
        XCTAssertTrue(idle.enabled)
        XCTAssertNil(idle.lockedNote)
        XCTAssertTrue(idle.explanation.hasPrefix("EasyConn：车机上的投屏应用（默认）。"), "三项各是什么")
        let casting = chinese.protocolChoice(protocols, selected: Self.easyConn, casting: true)
        XCTAssertFalse(casting.enabled, "投着的时候不能改")
        XCTAssertEqual(casting.lockedNote, "正在投屏，停止后可更改。")
        XCTAssertEqual(
            CastPresentation(copy: .english).protocolChoice(protocols, selected: nil, casting: false).options
                .map(
                    \.title), ["EasyConn", "CL", "Browser"])
    }

    // MARK: 首页不显示证书状态

    /// 快照里没有证书状态（`accessoryIdentity == nil`，如演示环境或未接入证书状态的组合根）时，首页不显示任何证书相关状态，即使一个内容源都没有也照常列出车机。
    func testTheHomeShowsNoCertificateState() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        _ = try await carRow(world)
        var snapshot = await world.controller.snapshot
        snapshot.sources = []
        XCTAssertEqual(home(snapshot).rows.map(\.state), [.idle])
    }

    // MARK: 前台投屏时不自动锁定

    func testInTheBackgroundTheNumbersAreReadOncePerDiagnosticsWindowNotEverySecond() {
        XCTAssertEqual(CastPresentation.refreshInterval(inForeground: true), 1)
        XCTAssertEqual(
            CastPresentation.refreshInterval(inForeground: false), 10,
            "锁屏连投：每 10 秒醒一次，诊断里每一段汇总还有一个读数")
    }

    /// 实车连上 2–3 秒车机就撤广播、离开列表：投着（出画、断了在重连）和等车机重新出现时，
    /// 首页不出「正在搜索车机」（连带 8 秒后那一句）和「手动连接」；收场之后、等到点了照常。
    func testACarThatLeavesTheListWhileCastingDoesNotBringBackSearching() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        let car = try await carRow(world)
        await world.controller.cast(to: car)
        try await streaming(world)
        var gone = await world.controller.snapshot
        gone.receivers = ReceiverList(lastUsed: nil)
        let home = { (snapshot: CastSnapshot) in
            self.chinese.castHome(snapshot, receiverProtocol: Self.easyConn, manualProtocols: [Self.easyConn])
        }
        let casting = home(gone)
        XCTAssertFalse(casting.searching, "出画中")
        XCTAssertFalse(casting.offersManualConnection)
        XCTAssertEqual(casting.rows.map(\.action), [.stop], "正投的那一行还在")
        var dropped = gone
        dropped.session?.phase = .reconnecting(
            attempt: 1, cause: CastFailure(stage: .media, reason: .connectionLost, detail: ""))
        XCTAssertFalse(home(dropped).searching, "断了在重连")
        XCTAssertFalse(home(dropped).offersManualConnection)
        var waiting = gone
        waiting.session = nil
        waiting.awaitedReceiver = AwaitedReceiver(peer: car.peer, state: .waiting)
        XCTAssertFalse(home(waiting).searching, "等车机重新出现")
        XCTAssertFalse(home(waiting).offersManualConnection)
        var ended = gone
        ended.session = nil
        XCTAssertTrue(home(ended).searching, "收场之后照常")
        XCTAssertTrue(home(ended).offersManualConnection)
        ended.awaitedReceiver = AwaitedReceiver(peer: car.peer, state: .timedOut)
        XCTAssertTrue(home(ended).searching, "等到点了：照常")
        await world.controller.stopCasting()
    }

    func testTheDetailRereadsTheRecordsEverySecondOnlyUntilThePictureArrives() async throws {
        XCTAssertEqual(CastPresentation.historyRefreshInterval(nil), 1, "不投了：收尾那一回")
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        let car = try await carRow(world)
        await world.controller.cast(to: car)
        try await streaming(world)
        let session = await world.controller.snapshot.session
        let live = try XCTUnwrap(session)
        XCTAssertEqual(CastPresentation.historyRefreshInterval(live), 10, "出了画面：十秒一读（记录文件可到 1.5 MB）")
        // 还在连的那几步自己摆：演示世界里出画可能快过 cast(to:) 之后读快照（撞到过一回）
        guard case .streaming(let format) = live.phase else { return XCTFail("没出画") }
        var nothingSent = ThroughputMeter()
        var connecting = live
        connecting.throughput = nothingSent.reading(at: Instant(nanos: 0))
        connecting.phase = .connecting
        XCTAssertEqual(CastPresentation.historyRefreshInterval(connecting), 1, "连接过程实时往下加")
        connecting.phase = .starting(format)
        XCTAssertEqual(CastPresentation.historyRefreshInterval(connecting), 1, "等第一幅画面：照样每秒")
        var dropped = live
        var meter = ThroughputMeter()
        meter.record(bytes: 40_000, keyframe: true, at: Instant(nanos: 0))
        dropped.throughput = meter.reading(at: Instant(nanos: 500_000_000))
        dropped.phase = .reconnecting(
            attempt: 1, cause: CastFailure(stage: .media, reason: .connectionLost, detail: ""))
        XCTAssertEqual(CastPresentation.historyRefreshInterval(dropped), 10, "出过画面后断了在等车机回来：最多两分钟，照样十秒一读")
        dropped.phase = .waitingForLink
        XCTAssertEqual(CastPresentation.historyRefreshInterval(dropped), 10)
        await world.controller.stopCasting()
    }

    func testThePhoneStaysAwakeOnlyWhileCastingInTheForeground() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        let car = try await carRow(world)
        let idle = await world.controller.snapshot
        XCTAssertFalse(CastPresentation.keepsScreenAwake(idle, inForeground: true), "没在投")

        await world.controller.cast(to: car)
        try await streaming(world)
        let live = await world.controller.snapshot
        XCTAssertTrue(CastPresentation.keepsScreenAwake(live, inForeground: true))
        XCTAssertFalse(CastPresentation.keepsScreenAwake(live, inForeground: false), "退到后台：不管")

        await world.controller.stopCasting()
        try await world.waitUntil("停了") { $0.session == nil }
        let stopped = await world.controller.snapshot
        XCTAssertFalse(CastPresentation.keepsScreenAwake(stopped, inForeground: true), "停止时复原")
    }
}
