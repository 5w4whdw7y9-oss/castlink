import CarLifeSink
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

private let easyConn = SinkID("easyconn.reverse")
private let carLife = SinkID("carlife")
private let browser = SinkID("browser.receiver")
private let carPeer = DiscoveredPeer(
    id: "192.168.43.77:10930", name: "我的车", sinkID: easyConn, identity: "HU-0001")
/// CarLife 条目的形状照内核（`CarLifeSink.peerEvents`）：没有身份，名字是写死的中文。
private let carLifePeer = DiscoveredPeer(
    id: "192.168.43.80:7999", name: "CarLife 车机 192.168.43.80", sinkID: carLife)
private let carLifeAuto = DiscoveredPeer(id: "carlife:auto", name: "CarLife（自动查找车机）", sinkID: carLife)
private let carBrowser = DiscoveredPeer(id: "browser-receiver", name: "浏览器车机", sinkID: browser)
private let carFormat = NegotiatedFormat(
    width: 1904, height: 672, fps: 30, videoCodec: .h264, hasAudio: false)

/// 快照 → 界面：每个状态、每个失败阶段、首页分组、地址、数字的写法。
final class CastPresentationTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)

    // MARK: 状态行

    func testStatusForEveryPhase() {
        let connecting = chinese.status(of: .connecting, receiver: carPeer)
        XCTAssertEqual(connecting.tone, .busy)
        XCTAssertEqual(connecting.title, "正在连接")
        XCTAssertEqual(connecting.short, "正在连接")

        let starting = chinese.status(of: .starting(carFormat), receiver: carPeer)
        XCTAssertEqual(starting.tone, .busy)
        XCTAssertEqual(starting.detail, "1904 × 672 · 30 帧/秒 · H.264")

        let streaming = chinese.status(of: .streaming(carFormat), receiver: carPeer)
        XCTAssertEqual(streaming.tone, .live)
        XCTAssertEqual(streaming.title, "正在投屏")

        let cause = CastFailure(stage: .media, reason: .receiverUnreachable, detail: "refused")
        let reconnecting = chinese.status(of: .reconnecting(attempt: 2, cause: cause), receiver: carPeer)
        XCTAssertEqual(reconnecting.tone, .attention)
        XCTAssertEqual(reconnecting.title, "连接中断，正在重新连接（第 2 次）")
        XCTAssertEqual(reconnecting.detail, "原因：无法访问车机。")

        let waiting = chinese.status(of: .waitingForLink, receiver: carPeer)
        XCTAssertEqual(waiting.tone, .attention)
        XCTAssertEqual(waiting.title, "等待网络恢复")
    }

    /// 浏览器接收端没有观众也照样「出画面」：不知道观众数时不能说「正在投屏」。
    func testCarBrowserNeverClaimsSomeoneIsWatchingWithoutAViewerCount() {
        let format = NegotiatedFormat.hd1080p30
        let unknown = chinese.status(of: .streaming(format), receiver: carBrowser)
        XCTAssertEqual(unknown.title, "正在发送画面")
        XCTAssertEqual(unknown.detail, "在车机浏览器中打开以下任一地址即可观看。")
        XCTAssertFalse(unknown.title.contains("投屏"))

        let nobody = chinese.status(of: .streaming(format), receiver: carBrowser, viewers: 0)
        XCTAssertEqual(nobody.tone, .busy)
        XCTAssertEqual(nobody.title, "等待浏览器打开")

        let two = chinese.status(of: .streaming(format), receiver: carBrowser, viewers: 2)
        XCTAssertEqual(two.tone, .live)
        XCTAssertEqual(two.title, "2 个浏览器正在观看")

        XCTAssertEqual(
            chinese.status(of: .streaming(carFormat), receiver: carPeer, viewers: 3).title, "正在投屏",
            "观众数只对车机浏览器有意义")
    }

    func testFormatIsKnownOnlyOnceNegotiated() {
        let cause = CastFailure(stage: .media, reason: .connectionLost, detail: "")
        XCTAssertEqual(CastPresentation.format(of: .starting(carFormat)), carFormat)
        XCTAssertEqual(CastPresentation.format(of: .streaming(carFormat)), carFormat)
        XCTAssertNil(CastPresentation.format(of: .connecting))
        XCTAssertNil(CastPresentation.format(of: .reconnecting(attempt: 1, cause: cause)))
        XCTAssertNil(CastPresentation.format(of: .waitingForLink))
    }

    // MARK: 失败

    /// 连接与握手失败时分开说。
    func testLinkAndHandshakeShareAStepButAreToldApart() {
        let link = chinese.failure(
            CastFailure(stage: .link, reason: .receiverUnreachable, detail: "refused"), receiver: nil)
        let handshake = chinese.failure(
            CastFailure(stage: .handshake, reason: .rejectedByReceiver, detail: ""), receiver: nil)
        XCTAssertEqual(link.message, "无法访问车机。")
        XCTAssertEqual(handshake.message, "车机拒绝了连接请求。")
        XCTAssertEqual(link.title, "无法连接车机")
        XCTAssertEqual(handshake.title, "连接未完成")
    }

    func testFailureNamesTheReceiverOnlyWhenKnown() {
        let failure = CastFailure(stage: .link, reason: .receiverUnreachable, detail: "refused")
        XCTAssertEqual(chinese.failure(failure, receiver: carPeer).title, "无法连接“我的车”")
        XCTAssertEqual(chinese.failure(failure, receiver: carBrowser).title, "无法连接“车机浏览器”", "车机浏览器用文案里的名字")
        XCTAssertEqual(english.failure(failure, receiver: nil).title, "Unable to Connect")
        let summary = chinese.failure(failure, receiver: nil)
        XCTAssertEqual(summary.message, "无法访问车机。")
        XCTAssertTrue(summary.suggestion.contains("投屏应用已打开"), summary.suggestion)
        XCTAssertFalse(summary.suggestion.contains("个人热点"), summary.suggestion)
    }

    /// 内容源没能开始：归在「出画面」这一步，但车机上一直没有画面，标题说「未能开始」，不说「已中断」。
    func testContentThatNeverStartedIsNotCalledInterrupted() {
        let failure = CastFailure(stage: .media, reason: .contentDidNotStart, detail: "identityMissing")
        let summary = chinese.failure(failure, receiver: carBrowser)
        XCTAssertEqual(summary.title, "投屏到“车机浏览器”未能开始")
        XCTAssertEqual(summary.message, "投屏内容未能开始。")
        XCTAssertEqual(chinese.failure(failure, receiver: nil).title, "投屏未能开始")
        XCTAssertEqual(english.failure(failure, receiver: nil).title, "Casting Couldn’t Start")
    }

    /// 内容源说得出为什么没开始的那几种，标题同样是「未能开始」；原因和建议各是各的。
    func testEveryReasonForNeverStartingIsTitledSo() {
        let never = CastFailure.Reason.allCases.filter(\.meansCastNeverStarted)
        XCTAssertEqual(never.count, 15)
        for reason in never {
            let failure = CastFailure(stage: .media, reason: reason, detail: "")
            XCTAssertEqual(chinese.failure(failure, receiver: nil).title, "投屏未能开始", "\(reason)")
            let englishTitle = english.failure(failure, receiver: carBrowser).title
            XCTAssertFalse(englishTitle.contains("Interrupted"), "\(reason)：\(englishTitle)")
        }
        let phone = chinese.failure(
            CastFailure(stage: .media, reason: .phoneDidNotConnect, detail: ""), receiver: carBrowser)
        XCTAssertEqual(phone.title, "投屏到“车机浏览器”未能开始")
        XCTAssertEqual(phone.message, "手机未能连接车载界面。")
        XCTAssertTrue(phone.suggestion.hasPrefix("可尝试："), phone.suggestion)
        XCTAssertTrue(phone.suggestion.contains("Wi‑Fi"), phone.suggestion)
        // 别的失败照旧按阶段起标题。
        let lost = CastFailure(stage: .media, reason: .connectionLost, detail: "")
        XCTAssertEqual(
            chinese.failure(lost, receiver: nil).title, chinese.copy.failureTitle(.media, receiver: nil))
    }

    /// 出过画面之后手机断开了车载界面、到点没回来（`phoneDidNotReturn`）：车机上有过画面，标题说「已中断」。
    func testAPhoneThatDidNotReturnIsCalledInterrupted() {
        let failure = CastFailure(stage: .media, reason: .phoneDidNotReturn, detail: "")
        XCTAssertFalse(failure.reason.meansCastNeverStarted)
        let summary = chinese.failure(failure, receiver: carBrowser)
        XCTAssertEqual(summary.title, "投屏到“车机浏览器”已中断")
        XCTAssertEqual(summary.message, "车载界面断开后未能重新连接。")
        XCTAssertEqual(summary.suggestion, "可尝试：确认手机已连接 Wi‑Fi，然后重试；仍无法连接时，关闭手机 Wi‑Fi 后重新打开。")
    }

    func testACarFoundByProbingIsCalledByItsAddressAndItsFailureSaysItMayNotBeACar() {
        let probed = DiscoveredPeer(
            id: "192.168.43.1:10930", name: "192.168.43.1", sinkID: SinkID("easyconn.reverse"),
            origin: .probed)
        XCTAssertEqual(chinese.displayName(of: probed), "车机（192.168.43.1）", "没有名字：按地址称呼")
        XCTAssertEqual(english.displayName(of: probed), "Car (192.168.43.1)")
        var list = ReceiverList()
        list.apply(.appeared(probed), from: SinkID("easyconn.reverse"))
        XCTAssertEqual(list.rows.map { chinese.subtitle(of: $0) }, ["扫描发现"])

        let failure = chinese.failure(
            CastFailure(stage: .link, reason: .receiverUnreachable, detail: "refused"), receiver: probed)
        XCTAssertEqual(failure.title, "无法连接“车机（192.168.43.1）”")
        XCTAssertEqual(failure.message, "无法访问车机。该地址上的设备可能不支持投屏。")
        XCTAssertEqual(failure.suggestion, "请确认手机连接的是车机热点，或使用「手动连接」。")
    }

    /// 探测到的那一台没连成，「那个地址上可能不是车机」只在说得通的时候说：没成在建连接、握手那两步，原因是连它
    /// 连不上的那几种，这张网也不是车机刚在蓝牙里给的。别的照那一种原因自己的话说——连上车机的网之后试连到的
    /// 那一台也是探测到的，它没投成时不管什么原因都换成「请确认手机连接的是车机热点，或使用「手动连接」。」，
    /// 手机锁着读不出证书、车机答应了邀请却没连回来、投着断了的，都被指到了热点上。
    func testAProbedCarsFailureSaysItMayNotBeACarOnlyWhenThatFits() {
        let sink = SinkID("easyconn.reverse")
        let probed = DiscoveredPeer(
            id: "192.168.43.1:10930", name: "192.168.43.1", sinkID: sink, origin: .probed)
        let announced = DiscoveredPeer(id: "192.168.43.1:10930", name: "试驾车", sinkID: sink, identity: "HU-1")
        let notACar = chinese.copy.notCastable
        let how = chinese.copy.notCastableHow
        func said(_ reason: CastFailure.Reason, _ stage: CastStage, carJustAnswered: Bool = false)
            -> FailureSummary
        {
            chinese.failure(
                CastFailure(stage: stage, reason: reason, detail: ""), receiver: probed,
                carJustAnswered: carJustAnswered)
        }
        func usual(_ reason: CastFailure.Reason, _ stage: CastStage) -> FailureSummary {
            chinese.failure(CastFailure(stage: stage, reason: reason, detail: ""), receiver: announced)
        }

        // 连它连不上的那几种、还在建连接和握手那两步：照旧是那两句。
        for (reason, stage) in [
            (CastFailure.Reason.receiverUnreachable, CastStage.link), (.receiverNotResponding, .link),
            (.connectionLost, .handshake), (.protocolViolation, .handshake),
        ] {
            let failure = said(reason, stage)
            XCTAssertTrue(failure.message.hasSuffix(notACar), "\(reason)")
            XCTAssertEqual(failure.suggestion, how, "\(reason)")
        }

        // 别的照那一种原因自己的话说，和报到的车机一个说法。
        let own: [(CastFailure.Reason, CastStage, String)] = [
            // 车机答应了邀请却没连回来：它听得懂这套协议，就是车机。
            (.receiverDidNotCallBack, .link, "请在车机上退出并重新打开投屏应用，然后重试。"),
            // 手机这一头的事。
            (.identityUnreadable, .media, "请解锁手机后重试。"),
            (.localPortInUse, .link, "请关闭手机上的其他投屏应用，然后重试。"),
            (
                .phoneDidNotConnect, .media,
                "可尝试：填写此车机热点的名称和密码；仍无法连接时，关闭手机 Wi‑Fi 后重新打开，并确认 Siri 已开启。"
            ),
            // 出过画面之后断的：它刚才还在投。
            (.connectionLost, .media, "网络不稳定时可能出现此情况，请重试。"),
            // 能拒绝，那一头听得懂这套协议。
            (.rejectedByReceiver, .handshake, "请查看车机屏幕上是否有待确认的提示，确认后重试。"),
            // 过了握手才出的事。
            (.protocolViolation, .negotiation, usual(.protocolViolation, .negotiation).suggestion),
        ]
        for (reason, stage, suggestion) in own {
            let failure = said(reason, stage)
            XCTAssertEqual(failure.suggestion, suggestion, "\(reason)")
            XCTAssertEqual(failure.suggestion, usual(reason, stage).suggestion, "\(reason)")
            XCTAssertFalse(failure.message.contains(notACar), "\(reason)")
            XCTAssertEqual(failure.message, usual(reason, stage).message, "\(reason)")
        }

        // 这张网是车机刚在蓝牙里给的：试连到的就是它，连不上也不说「可能不是车机」。
        let onItsOwnNetwork = said(.receiverNotResponding, .link, carJustAnswered: true)
        XCTAssertEqual(onItsOwnNetwork.suggestion, "请在车机上退出并重新打开投屏应用，然后重试。")
        XCTAssertFalse(onItsOwnNetwork.message.contains(notACar))
    }

    // MARK: 首页

    func testHomeSplitsNearbyCarsFromTheCarBrowser() {
        var list = ReceiverList()
        list.apply(.appeared(carBrowser), from: browser)
        list.apply(.appeared(carPeer), from: easyConn)
        list.apply(.appeared(carLifePeer), from: carLife)
        let layout = chinese.home(receivers: list, sources: [SourceID("carplay.same-device")])
        XCTAssertEqual(
            layout.nearby.map(\.peer.id), list.rows.filter { $0.peer.sinkID != browser }.map(\.peer.id),
            "顺序照列表")
        XCTAssertEqual(
            Set(layout.nearby.map { chinese.displayName(of: $0.peer) }), ["我的车", "车机 192.168.43.80"])
        XCTAssertEqual(layout.otherWays.map(\.peer.id), ["browser-receiver"])
        XCTAssertFalse(layout.showsSourcePicker, "只有一个源不画分段控件")
        XCTAssertFalse(layout.showsSearchHelp)
        XCTAssertFalse(layout.localNetworkDenied)
    }

    func testSearchHelpWhileNoCarIsFound() {
        var list = ReceiverList()
        list.apply(.appeared(carBrowser), from: browser)
        let layout = chinese.home(
            receivers: list, sources: [SourceID("carplay.same-device"), SourceID("carplay.loopback")])
        XCTAssertTrue(layout.showsSearchHelp)
        XCTAssertTrue(layout.showsSourcePicker)
        XCTAssertEqual(layout.otherWays.count, 1)
    }

    /// CarLife 的「自动发现」一开始找就在列表里，但它不是一台车：归「其他方式」，「没找到车机？」的引导照样出现。
    func testCarLifeAutoIsAnotherWayNotAFoundCar() throws {
        XCTAssertEqual(CastPresentation.carLifeAutoPeerID, CarLifeSink.autoDiscoveryPeerID, "界面按这个标识认条目")
        var list = ReceiverList()
        list.apply(.appeared(carLifeAuto), from: carLife)
        list.apply(.appeared(carBrowser), from: browser)
        let layout = chinese.home(receivers: list, sources: [])
        XCTAssertTrue(layout.nearby.isEmpty)
        XCTAssertTrue(layout.showsSearchHelp)
        XCTAssertEqual(Set(layout.otherWays.map(\.peer.id)), ["carlife:auto", "browser-receiver"])
        let auto = try XCTUnwrap(list.rows.first { $0.peer.id == "carlife:auto" })
        XCTAssertEqual(chinese.displayName(of: auto.peer), "自动搜索车机（实验性）")
        XCTAssertEqual(english.displayName(of: auto.peer), "Search for Cars (Experimental)")
        XCTAssertEqual(chinese.subtitle(of: auto), "连接首个响应的车机")
        XCTAssertEqual(english.displayName(of: carLifePeer), "Car 192.168.43.80", "内核写死的中文名按地址换成英文")

        let failure = CastFailure(stage: .link, reason: .receiverNotResponding, detail: "timedOut")
        XCTAssertEqual(chinese.failure(failure, receiver: carLifeAuto).title, "无法连接车机", "「自动发现」不是某一台车，不点名")
        XCTAssertEqual(chinese.failure(failure, receiver: carLifePeer).title, "无法连接“车机 192.168.43.80”")
    }

    func testPermissionDenialIsOneCardInsteadOfTheSearchHelp() {
        var list = ReceiverList()
        list.discoveryEnded(for: easyConn, error: ServiceDiscoveryError.permissionDenied)
        list.discoveryEnded(for: carLife, error: ServiceDiscoveryError.permissionDenied)
        let layout = chinese.home(receivers: list, sources: [])
        XCTAssertTrue(layout.localNetworkDenied)
        XCTAssertFalse(layout.showsSearchHelp)
        XCTAssertTrue(layout.unavailableProtocols.isEmpty)
    }

    func testOtherDiscoveryProblemsAreListedPerProtocol() {
        struct Broken: Error {}
        var list = ReceiverList()
        list.discoveryEnded(for: easyConn, error: Broken())
        list.discoveryEnded(for: carLife, error: Broken())
        let layout = chinese.home(receivers: list, sources: [])
        XCTAssertEqual(layout.unavailableProtocols, [carLife, easyConn], "按标识排序，顺序稳定")
        XCTAssertTrue(layout.showsSearchHelp)
        XCTAssertFalse(layout.localNetworkDenied)
    }

    func testRowNamesAndSubtitles() throws {
        var list = ReceiverList(
            lastUsed: RememberedReceiver(sinkID: "easyconn.reverse", identity: "HU-0001", name: "我的车"))
        list.apply(.appeared(carPeer), from: easyConn)
        list.apply(.appeared(carLifePeer), from: carLife)
        list.apply(.appeared(carBrowser), from: browser)
        func row(_ peer: DiscoveredPeer) throws -> ReceiverRow {
            try XCTUnwrap(list.rows.first { $0.peer == peer })
        }
        XCTAssertEqual(chinese.subtitle(of: try row(carPeer)), "上次连接", "默认的车机连接方式不写协议名")
        XCTAssertEqual(english.subtitle(of: try row(carPeer)), "Last connected")
        XCTAssertNil(chinese.subtitle(of: try row(carLifePeer)), "首页一次只列一种协议：不写协议名")
        XCTAssertEqual(chinese.subtitle(of: try row(carBrowser)), "无需在车机上安装应用，用车机浏览器打开网址即可观看")
        XCTAssertEqual(chinese.displayName(of: carBrowser), "车机浏览器", "内核里写死的中文名不直接显示")
        XCTAssertEqual(english.displayName(of: carBrowser), "Car Browser")
        XCTAssertEqual(chinese.displayName(of: carPeer), "我的车")
    }

    func testReceiverStyles() {
        let car = ReceiverStyle.of(easyConn)
        XCTAssertEqual(car.group, .nearby)
        XCTAssertEqual(car.symbol, "car.fill")
        XCTAssertEqual(car.tint, .blue)
        XCTAssertEqual(ReceiverStyle.of(carLife).tint, .indigo)
        let web = ReceiverStyle.of(browser)
        XCTAssertEqual(web.group, .web)
        XCTAssertEqual(web.symbol, "globe")
        let unknown = ReceiverStyle.of(SinkID("future.sink"))
        XCTAssertEqual(unknown.group, .nearby)
        XCTAssertEqual(unknown.symbol, "display")
    }

    func testSameReceiverFollowsIdentityAcrossAddresses() {
        let moved = DiscoveredPeer(
            id: "192.168.43.91:10930", name: "我的车", sinkID: easyConn, identity: "HU-0001")
        XCTAssertTrue(CastPresentation.isSameReceiver(carPeer, moved), "车机换了地址还是同一台")
        XCTAssertFalse(
            CastPresentation.isSameReceiver(
                carPeer, DiscoveredPeer(id: carPeer.id, name: "我的车", sinkID: easyConn, identity: "HU-9999")),
            "同一个地址上换了一台车")
        XCTAssertFalse(
            CastPresentation.isSameReceiver(
                carPeer, DiscoveredPeer(id: carPeer.id, name: "我的车", sinkID: carLife, identity: "HU-0001")))
        let manual = DiscoveredPeer(id: "10.0.0.8:10930", name: "10.0.0.8:10930", sinkID: easyConn)
        XCTAssertTrue(CastPresentation.isSameReceiver(manual, manual))
        XCTAssertFalse(CastPresentation.isSameReceiver(manual, carPeer))
    }

    // MARK: 车机浏览器的地址

    func testBrowserAddressesListEveryLocalAddress() {
        let addresses = [
            LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28),
            LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24),
        ]
        let shown = chinese.browserAddresses(addresses, port: 8080)
        XCTAssertEqual(shown.map(\.url), ["http://172.20.10.1:8080/", "http://192.168.1.23:8080/"])
        XCTAssertEqual(shown.map(\.interfaceName), ["bridge100", "en0"])
        XCTAssertTrue(chinese.browserAddresses([], port: 8080).isEmpty, "没有地址就不画，也不编一个")
    }

    /// 蜂窝、VPN 的地址车机连不到，也不该对外展示：只列局域网的。
    func testBrowserAddressesLeaveOutCellularAndVPN() {
        let addresses = [
            LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24),
            LocalAddress(interfaceName: "pdp_ip0", address: "10.20.30.40", prefixLength: 32),
            LocalAddress(interfaceName: "utun3", address: "10.8.0.2", prefixLength: 24),
        ]
        XCTAssertEqual(
            chinese.browserAddresses(addresses, port: 8080).map(\.url), ["http://192.168.1.23:8080/"])
    }

    // MARK: 数字的写法

    func testNumbers() {
        XCTAssertEqual(chinese.framesPerSecondText(0), "0 帧/秒")
        XCTAssertEqual(chinese.framesPerSecondText(2.5), "2.5 帧/秒")
        XCTAssertEqual(chinese.framesPerSecondText(29.6), "30 帧/秒")
        XCTAssertEqual(english.framesPerSecondText(12.4), "12 fps")
        XCTAssertEqual(CastPresentation.bitrateText(3_400_000), "3.4 Mbps")
        XCTAssertEqual(CastPresentation.bitrateText(850_000), "850 kbps")
        XCTAssertEqual(CastPresentation.bitrateText(12), "12 bps")
        XCTAssertEqual(CastPresentation.grouped(0), "0")
        XCTAssertEqual(CastPresentation.grouped(999), "999")
        XCTAssertEqual(CastPresentation.grouped(1_000), "1,000")
        XCTAssertEqual(CastPresentation.grouped(1_234_567), "1,234,567")
        XCTAssertEqual(CastPresentation.grouped(-4_200), "-4,200")
        XCTAssertEqual(
            chinese.formatText(
                NegotiatedFormat(width: 1280, height: 720, fps: 60, videoCodec: .h265, hasAudio: true)),
            "1280 × 720 · 60 帧/秒 · H.265")
        XCTAssertEqual(english.formatText(carFormat), "1904 × 672 · 30 fps · H.264")
    }

    func testStaticScreenHintOnlyWhileStreamingSlowly() {
        XCTAssertTrue(chinese.showsStaticScreenHint(phase: .streaming(carFormat), framesPerSecond: 1))
        XCTAssertFalse(chinese.showsStaticScreenHint(phase: .streaming(carFormat), framesPerSecond: 0))
        XCTAssertFalse(chinese.showsStaticScreenHint(phase: .streaming(carFormat), framesPerSecond: 29))
        XCTAssertFalse(chinese.showsStaticScreenHint(phase: .connecting, framesPerSecond: 1))
    }

    // MARK: 设置与手动连接

    func testPortTextParsing() {
        XCTAssertEqual(CastPresentation.port(from: "10930"), 10930)
        XCTAssertEqual(CastPresentation.port(from: " 80 "), 80)
        XCTAssertEqual(CastPresentation.port(from: "70000"), 70000, "范围由控制器检查")
        for bad in ["", "  ", "abc", "+5", "-1", "1 0", "１２３", "99999999999999999999"] {
            XCTAssertNil(CastPresentation.port(from: bad), bad)
        }
    }

    func testFrameRateOptionsKeepTheCurrentValue() {
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 30), [30, 60])
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 60), [30, 60])
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 15), [30, 60])
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 24), [30, 60])
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 25), [30, 60])
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 50), [30, 50, 60])
        XCTAssertEqual(CastPresentation.frameRateOptions(current: 120), [30, 60, 120])
    }

    /// 设置页不再包含「连接」分组（全局自动连接开关、上次连接的车机、忽略此车机）与「诊断信息 › 投屏记录」入口；
    /// 投屏记录仅保留在车机详情页里。
    func testSettingsViewOmitsAutomaticConnectionAndGlobalRecentCastsEntry() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let settingsCode = Self.strippingSwiftComments(
            try String(
                contentsOf: root.appendingPathComponent("Sources/AppUI/Views/SettingsView.swift"),
                encoding: .utf8))
        for forbidden in [
            "automaticConnectionSection", "connectsToLastCar", "confirmsForget", "forgetLastReceiver",
            "RecentCastsView", "copy.recentCasts",
        ] {
            XCTAssertFalse(settingsCode.contains(forbidden), "SettingsView.swift 不应再含 \(forbidden)")
        }
        let detailCode = Self.strippingSwiftComments(
            try String(
                contentsOf: root.appendingPathComponent("Sources/AppUI/Views/CastDetailView.swift"),
                encoding: .utf8))
        XCTAssertTrue(detailCode.contains("RecentCastsView(model: model)"), "车机详情页应保留投屏记录入口")
    }

    /// 剥除 Swift 源码中的 `//` 与 `/* ... */` 注释（保留字符串字面量），避免注释掉的代码骗过结构断言。
    private static func strippingSwiftComments(_ source: String) -> String {
        var out = ""
        out.reserveCapacity(source.count)
        let chars = Array(source)
        var i = 0
        var inString = false
        var inLineComment = false
        var blockCommentDepth = 0
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if inLineComment {
                if c == "\n" {
                    inLineComment = false
                    out.append(c)
                }
                i += 1
                continue
            }
            if blockCommentDepth > 0 {
                if c == "/" && next == "*" {
                    blockCommentDepth += 1
                    i += 2
                } else if c == "*" && next == "/" {
                    blockCommentDepth -= 1
                    i += 2
                } else {
                    if c == "\n" { out.append(c) }
                    i += 1
                }
                continue
            }
            if inString {
                out.append(c)
                if c == "\\" && next != nil {
                    out.append(next!)
                    i += 2
                } else {
                    if c == "\"" { inString = false }
                    i += 1
                }
                continue
            }
            if c == "\"" {
                inString = true
                out.append(c)
                i += 1
            } else if c == "/" && next == "/" {
                inLineComment = true
                i += 2
            } else if c == "/" && next == "*" {
                blockCommentDepth = 1
                i += 2
            } else {
                out.append(c)
                i += 1
            }
        }
        return out
    }

    /// 从无注释源码中按花括号配对切出以 `header` 开头的代码块（含首尾花括号）。
    private static func braceBlock(startingWith header: String, in code: String) -> String? {
        guard let start = code.range(of: header)?.lowerBound,
            let open = code[start...].firstIndex(of: "{")
        else { return nil }
        var depth = 0
        var index = open
        var inString = false
        while index < code.endIndex {
            let c = code[index]
            if inString {
                if c == "\\" {
                    index = code.index(after: index)
                    if index < code.endIndex { index = code.index(after: index) }
                    continue
                }
                if c == "\"" { inString = false }
            } else {
                if c == "\"" {
                    inString = true
                } else if c == "{" {
                    depth += 1
                } else if c == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(code[start...index])
                    }
                }
            }
            index = code.index(after: index)
        }
        return nil
    }

    func testRepositoryLinkCarriesTheSingleConstantAddressAndSettingsViewWiresIt() throws {
        XCTAssertEqual(RepositoryLink.urlString, "https://github.com/nononc/castlink")
        XCTAssertEqual(RepositoryLink.url.absoluteString, "https://github.com/nononc/castlink")
        XCTAssertEqual(RepositoryLink.displayAddress, "github.com/nononc/castlink")

        let zh = chinese.repositoryLink
        XCTAssertEqual(zh.title, "源代码")
        XCTAssertEqual(zh.display, "github.com/nononc/castlink")
        XCTAssertEqual(zh.url.absoluteString, "https://github.com/nononc/castlink")
        XCTAssertEqual(zh.accessibilityHint, "在浏览器中打开")

        let en = english.repositoryLink
        XCTAssertEqual(en.title, "Source Code")
        XCTAssertEqual(en.display, "github.com/nononc/castlink")
        XCTAssertEqual(en.url.absoluteString, "https://github.com/nononc/castlink")
        XCTAssertEqual(en.accessibilityHint, "Opens in browser")

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let rawSource = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/SettingsView.swift"), encoding: .utf8
        )
        let code = Self.strippingSwiftComments(rawSource)

        let settingsViewBlock = try XCTUnwrap(
            Self.braceBlock(startingWith: "struct SettingsView: View {", in: code))
        let bodyBlock = try XCTUnwrap(
            Self.braceBlock(startingWith: "var body: some View {", in: settingsViewBlock))
        let trailingBlock = try XCTUnwrap(
            Self.braceBlock(startingWith: "private func trailingSections(", in: settingsViewBlock))
        let aboutBlock = try XCTUnwrap(
            Self.braceBlock(startingWith: "private var aboutSection: some View {", in: settingsViewBlock))
        let rowBlock = try XCTUnwrap(
            Self.braceBlock(startingWith: "struct RepositoryLinkRow: View {", in: code))

        XCTAssertTrue(
            aboutBlock.contains("RepositoryLinkRow(link: model.presentation.repositoryLink) { openURL($0) }"),
            "「关于」分组非注释代码须接入展示层的仓库行并交由系统浏览器打开")
        XCTAssertTrue(bodyBlock.contains("aboutSection"))
        XCTAssertTrue(trailingBlock.contains("aboutSection"))

        XCTAssertTrue(rowBlock.contains(".accessibilityRemoveTraits(.isButton)"))
        XCTAssertTrue(rowBlock.contains(".accessibilityAddTraits(.isLink)"))
        XCTAssertTrue(rowBlock.contains(".accessibilityHint(link.accessibilityHint)"))

        for (name, block) in [
            ("SettingsView.body", bodyBlock),
            ("SettingsView.trailingSections", trailingBlock),
            ("SettingsView.aboutSection", aboutBlock),
            ("RepositoryLinkRow", rowBlock),
        ] {
            XCTAssertFalse(block.contains(".disabled("), "\(name) 不得置灰「关于」里的仓库行")
        }
    }
}
