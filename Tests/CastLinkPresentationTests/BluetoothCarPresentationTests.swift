import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

/// 首页「蓝牙听到车机」那一组摆什么。
final class BluetoothCarPresentationTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)
    private static let easyConn = SinkID("easyconn.reverse")

    private func snapshot(at scene: DemoScene = .firstLaunch) async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: scene)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        return snapshot
    }

    private func card(
        _ connection: BluetoothCarConnection?, name: String? = nil, _ snapshot: CastSnapshot,
        in presentation: CastPresentation? = nil
    ) -> BluetoothCarCard? {
        let presentation = presentation ?? chinese
        let home = presentation.castHome(snapshot, receiverProtocol: snapshot.selectedReceiverProtocol)
        return presentation.bluetoothCar(connection, name: name, home: home, snapshot: snapshot)
    }

    // MARK: 不摆的时候

    /// 组合根没接这件事、没听到：一处都不多出来。
    func testNothingIsShownWithoutTheFeatureOrWithoutACarHeard() async throws {
        let snapshot = try await snapshot()
        XCTAssertNil(card(nil, snapshot))
        XCTAssertNil(card(BluetoothCarConnection.none, snapshot))
        XCTAssertNotNil(card(.heard(name: "试驾车"), snapshot), "对照：听到了就有")
    }

    /// 用户选的投屏协议不是亿连：点了也开不了投，不摆。车机浏览器那一种也一样。
    func testItIsOnlyShownForTheProtocolTheCarSpeaksOverBluetooth() async throws {
        var snapshot = try await snapshot()
        XCTAssertEqual(CastPresentation.bluetoothCarProtocol, Self.easyConn)
        for other in ["carlife", "browser.http"] {
            snapshot.selectedReceiverProtocol = SinkID(other)
            for connection: BluetoothCarConnection in [
                .heard(name: "试驾车"), .working(.asking), .failed(.timedOut),
            ] {
                XCTAssertNil(card(connection, snapshot), "\(other) \(connection)")
            }
        }
    }

    /// 正在投、正在连：那一次投屏自己的那一组在说话，这一组收起来（交给投屏的那一下也是这样接过去的）。
    func testItStepsAsideWhileACastIsUnderWay() async throws {
        for scene in [DemoScene.connecting, .casting] {
            let snapshot = try await snapshot(at: scene)
            XCTAssertNotNil(snapshot.session)
            for connection: BluetoothCarConnection in [
                .heard(name: "试驾车"), .working(.handing), .failed(.timedOut),
            ] {
                XCTAssertNil(card(connection, snapshot), "\(scene) \(connection)")
            }
        }
    }

    /// 没有 MFi 证书时首页一台车机都不列（一屏只说一件事）：这一组也不摆。
    func testItIsHiddenWhileTheCertificateIsMissing() async throws {
        var snapshot = try await snapshot()
        snapshot.accessoryIdentity = .missing
        let home = chinese.castHome(
            snapshot, receiverProtocol: Self.easyConn, canImportCertificate: true)
        XCTAssertEqual(home.certificateIssue?.hidesReceivers, true, "前提：这时车机不列")
        XCTAssertNil(chinese.bluetoothCar(.heard(name: "试驾车"), home: home, snapshot: snapshot))
        snapshot.accessoryIdentity = .bundled
        XCTAssertNotNil(card(.heard(name: "试驾车"), snapshot))
    }

    // MARK: 摆什么

    func testHeardOffersToStartAndSaysWhatWillHappen() async throws {
        let snapshot = try await snapshot()
        XCTAssertEqual(
            card(.heard(name: "试驾车"), snapshot),
            BluetoothCarCard(
                title: "试驾车", subtitle: "蓝牙已发现", state: .idle, action: .start,
                footer: "开始投屏后，将通过蓝牙获取车机热点并连接。"))
        XCTAssertEqual(
            card(.heard(name: "TestCar"), snapshot, in: english),
            BluetoothCarCard(
                title: "TestCar", subtitle: "Found by Bluetooth", state: .idle, action: .start,
                footer:
                    "Casting starts by getting the car’s hotspot over Bluetooth and joining it."
            ))
        // 这一句不提配对：多数时候连上就通，没有等人点「配对」的那一段；车机真要求时那一行当场会说。
        for copy in [CastCopy.chineseSimplified, .english] {
            let footer = copy.bluetoothFooter
            XCTAssertFalse(footer.contains("配对") || footer.lowercased().contains("pair"), footer)
        }
    }

    /// 广播里没带名字的叫「车机」；名字里的换行、控制字符不进界面；点了之后名字不换（办着、没成的情形里不带
    /// 名字，用界面记着的那一个）。
    func testTheNameIsTheBroadcastOneCleanedAndStaysAfterTheTap() async throws {
        let snapshot = try await snapshot()
        XCTAssertEqual(card(.heard(name: nil), snapshot)?.title, "车机")
        XCTAssertEqual(card(.heard(name: ""), snapshot)?.title, "车机")
        XCTAssertEqual(card(.heard(name: nil), snapshot, in: english)?.title, "Car")
        XCTAssertEqual(
            card(.heard(name: "试\n驾\u{7}"), snapshot)?.title,
            chinese.displayName(
                of: DiscoveredPeer(id: "x", name: "试\n驾\u{7}", sinkID: Self.easyConn)))
        XCTAssertEqual(card(.working(.reaching), name: "试驾车", snapshot)?.title, "试驾车")
        XCTAssertEqual(card(.failed(.timedOut), name: "试驾车", snapshot)?.title, "试驾车")
        XCTAssertEqual(card(.working(.reaching), snapshot)?.title, "车机", "没记着名字")
        XCTAssertEqual(card(.heard(name: "试驾车"), name: "旧名字", snapshot)?.title, "试驾车", "听到的那一个为准")
    }

    /// 办着的每一步各有一句，转圈，按钮是「停止投屏」，下面没有说明。
    func testEachStepHasItsOwnLineAndCanBeStopped() async throws {
        let snapshot = try await snapshot()
        let lines: [BluetoothCarConnection.Step: (String, String)] = [
            .resting: ("稍候连接车机蓝牙，最多等 7 秒", "Connecting over Bluetooth in up to 7 seconds"),
            // 还没听到车机的那一步说「查找」，不说「连接」：车机不在跟前时停在这一步。
            .searching: ("正在通过蓝牙查找车机", "Looking for the car over Bluetooth"),
            .reaching: ("正在通过蓝牙连接车机", "Connecting to the car over Bluetooth"),
            .pairing: ("请在车机和手机上确认配对", "Confirm pairing on the car and the phone"),
            .asking: ("正在获取车机热点", "Getting the car’s hotspot details"),
            .waiting: (
                "车机正在准备热点，最多等 30 秒", "The car is preparing its hotspot (up to 30 seconds)"
            ),
            .handing: ("正在连接车机热点", "Joining the car’s hotspot"),
        ]
        XCTAssertEqual(Set(lines.keys), Set(BluetoothCarConnection.Step.allCases), "每一步都有")
        for (step, line) in lines {
            XCTAssertEqual(
                card(.working(step), name: "试驾车", snapshot),
                BluetoothCarCard(title: "试驾车", subtitle: line.0, state: .busy, action: .stop, footer: nil),
                "\(step)")
            XCTAssertEqual(card(.working(step), snapshot, in: english)?.subtitle, line.1, "\(step)")
        }
    }

    /// 没成的三种说法：配对没完成是一句；蓝牙里从头到尾没听到车机是一句（车机不在跟前的人点了，不能说成
    /// 「没要到热点」）；别的都是「未能通过蓝牙获取车机热点」。按钮是「重试」，下面说怎么办：退回手动怎么连，
    /// 前两种前面各多一句。
    func testEveryFailureEndsInOneOfThreeLinesWithAWayForward() async throws {
        let snapshot = try await snapshot()
        let manual = "请在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。"
        for failure in BluetoothCarConnection.Failure.allCases {
            let shown = try XCTUnwrap(card(.failed(failure), name: "试驾车", snapshot), "\(failure)")
            XCTAssertEqual(shown.state, .failed, "\(failure)")
            XCTAssertEqual(shown.action, .retry, "\(failure)")
            if failure == .pairingNotCompleted {
                XCTAssertEqual(shown.subtitle, "蓝牙配对未完成")
                XCTAssertEqual(
                    shown.footer, "请重试，并在车机和手机上选择「配对」。也可在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。",
                    "第二句是另一条路（「也可…」），不是第二步")
            } else if failure == .carNotHeard {
                XCTAssertEqual(shown.subtitle, "未通过蓝牙发现车机")
                XCTAssertEqual(
                    shown.footer,
                    "请靠近车机，在车机上打开投屏应用并停留在其界面，然后重试。也可在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。")
            } else {
                XCTAssertEqual(shown.subtitle, "未能通过蓝牙获取车机热点", "\(failure)")
                XCTAssertEqual(shown.footer, manual, "\(failure)")
            }
        }
        XCTAssertEqual(
            card(.failed(.carNotHeard), snapshot, in: english),
            BluetoothCarCard(
                title: "Car", subtitle: "The car wasn’t found over Bluetooth", state: .failed, action: .retry,
                footer:
                    "Stay near the car, open the projection app on the car and keep it on screen, then try again. "
                    + "Or join the car’s hotspot in the phone’s Settings › Wi‑Fi; the car then shows up here."
            ))
        XCTAssertEqual(
            card(.failed(.pairingNotCompleted), snapshot, in: english)?.footer,
            "Try again and choose Pair on the car and the phone. "
                + "Or join the car’s hotspot in the phone’s Settings › Wi‑Fi; the car then shows up here.")
        XCTAssertEqual(
            card(.failed(.carRefused), snapshot, in: english)?.subtitle,
            "Couldn’t get its hotspot over Bluetooth")
    }

    /// 上一次连车机蓝牙刚收场、这一次要等够间隔才连：那一行说还要等、最多等几秒（和连接器里那个间隔是同一个数），
    /// 转圈，能点停止。
    func testWaitingOutTheGapSaysHowLongAtMost() async throws {
        let snapshot = try await snapshot()
        let shown = try XCTUnwrap(card(.working(.resting), name: "试驾车", snapshot))
        XCTAssertEqual(shown.subtitle, "稍候连接车机蓝牙，最多等 7 秒")
        XCTAssertEqual(
            BluetoothCarConnector.restsAtMost, .seconds(7),
            "那一句里的数：上一条连接还保着的那一段（2 秒）+ 断开之后的间隔（5 秒）")
        XCTAssertEqual([shown.state, shown.action == .stop ? .busy : .idle], [.busy, .busy])
        XCTAssertNil(shown.footer)
        XCTAssertEqual(
            card(.working(.resting), snapshot, in: english)?.subtitle,
            "Connecting over Bluetooth in up to 7 seconds")
    }

    /// 那一行只有一行：句子不带句号；说明是整句，带句号。车机热点的名称、密码哪一句里都没有地方放。
    func testTheLineHasNoFullStopAndTheFooterDoes() async throws {
        let snapshot = try await snapshot()
        var all: [BluetoothCarConnection] = [.heard(name: "试驾车")]
        all += BluetoothCarConnection.Step.allCases.map { .working($0) }
        all += BluetoothCarConnection.Failure.allCases.map { .failed($0) }
        for connection in all {
            let shown = try XCTUnwrap(card(connection, snapshot), "\(connection)")
            XCTAssertFalse(shown.subtitle.hasSuffix("。"), shown.subtitle)
            if let footer = shown.footer { XCTAssertTrue(footer.hasSuffix("。"), footer) }
        }
    }

    // MARK: 交给投屏之后

    /// 蓝牙那一次投屏头一回等网络：手机正在连车机刚给的热点——说这一句、转圈，不说「等待网络连接」、不用
    /// 断线的颜色。平常的投屏（接收端是网络上找到的）照旧。
    func testTheCastStartedFromBluetoothSaysItIsJoiningTheCarsHotspot() async throws {
        var snapshot = try await snapshot(at: .connecting)
        var session = try XCTUnwrap(snapshot.session)
        session.phase = .waitingForLink
        snapshot.session = session
        let usual = chinese.status(of: session)
        XCTAssertEqual(usual.title, "等待网络连接")
        XCTAssertEqual(usual.tone, .attention)

        session.peer = DiscoveredPeer(id: "bluetooth", name: "试驾车", sinkID: Self.easyConn, origin: .bluetooth)
        snapshot.session = session
        let joining = chinese.status(of: session)
        XCTAssertEqual(joining.title, "正在连接车机热点")
        XCTAssertEqual(joining.tone, .busy)
        XCTAssertEqual(joining.detail, "手机正在连接车机热点，连接后将自动开始投屏。")
        XCTAssertEqual(english.status(of: session).title, "Joining the car’s hotspot")

        // 首页上是那一次投屏自己的一组：名字是蓝牙里听到的，转圈，能停。
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn)
        let row = try XCTUnwrap(home.rows.first)
        XCTAssertEqual(row.title, "试驾车")
        XCTAssertEqual(row.subtitle, "正在连接车机热点")
        XCTAssertEqual(row.state, .busy)
        XCTAssertEqual(row.action, .stop)
        XCTAssertFalse(home.searching, "这时不出「正在搜索车机」")
    }

    /// 等手机连上车机热点的那一段带着数：首页那一行写已经等了几秒 / 最多等几秒（控制器每秒往快照里放一次，
    /// `SessionSnapshot.joinWait`），详情和那一组下面的那一句说最多等多久、连上了自己开投、不用动——这一段是系统
    /// 在连，可能要十几秒，数不动的话像卡住了。上限
    /// 跟着快照里的数走。等着的时候那一组下面只说这一句，个人热点那一句不说；等到了（没有这个数）照旧。
    func testWhileJoiningTheCarsHotspotTheRowCountsTheSecondsAndSaysHowLongItMayTake() async throws {
        var snapshot = try await snapshot(at: .connecting)
        var session = try XCTUnwrap(snapshot.session)
        session.phase = .waitingForLink
        session.peer = DiscoveredPeer(id: "bluetooth", name: "车机", sinkID: Self.easyConn, origin: .bluetooth)
        session.joinWait = JoinWait(elapsedSeconds: 12, limitSeconds: 30)
        snapshot.session = session
        snapshot.selectedReceiverProtocol = Self.easyConn

        let waiting = chinese.status(of: session)
        XCTAssertEqual(waiting.title, "正在连接车机热点（12 / 30 秒）")
        XCTAssertEqual(waiting.tone, .busy)
        XCTAssertEqual(waiting.detail, "手机正在连接车机热点，最长需 30 秒；连接后将自动开始投屏，请稍候无需操作。")
        let inEnglish = english.status(of: session)
        XCTAssertEqual(inEnglish.title, "Joining the car’s hotspot (12 of 30 s)")
        // 英文和中文说的是同一句：末尾「请稍候无需操作」那半句也在（漏过）。
        XCTAssertEqual(
            inEnglish.detail,
            "The phone is joining the car’s hotspot, which can take up to 30 seconds. "
                + "Casting starts automatically once it’s connected. Please wait; no action is needed.")
        // 上限是快照里的数，不是写死的 30。
        session.joinWait = JoinWait(elapsedSeconds: 3, limitSeconds: 45)
        XCTAssertEqual(chinese.status(of: session).title, "正在连接车机热点（3 / 45 秒）")
        XCTAssertTrue(chinese.status(of: session).detail.contains("最长需 45 秒"))
        session.joinWait = JoinWait(elapsedSeconds: 12, limitSeconds: 30)

        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn)
        XCTAssertEqual(home.rows.first?.subtitle, "正在连接车机热点（12 / 30 秒）")
        // 车机那几组下面：只说这一句（手机的个人热点开着也先不说那一句）。
        snapshot.localAddresses = [
            LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24),
            LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28),
        ]
        let cars = chinese.carsAtHome(.some(.none), home: home, snapshot: snapshot)
        XCTAssertEqual(cars.notice, "手机正在连接车机热点，最长需 30 秒；连接后将自动开始投屏，请稍候无需操作。")

        // 等到了（在车机的网上找它的那几秒）：没有这个数，照旧只说那一句；下面那一句回到个人热点的。
        session.joinWait = nil
        snapshot.session = session
        XCTAssertEqual(chinese.status(of: session).title, "正在连接车机热点")
        let after = chinese.carsAtHome(
            .some(.none), home: chinese.castHome(snapshot, receiverProtocol: Self.easyConn),
            snapshot: snapshot)
        XCTAssertEqual(after.notice, chinese.copy.personalHotspotNotice)
    }

    /// 蓝牙那一次投屏没成（手机没连上车机热点、连上了没找到车机）之后留下的那一行：照旧说没成的原因。它是
    /// 暂定的那一台——没有地址、名下什么都不记，Wi‑Fi 是车机在蓝牙里给的——不换成「设置车机热点」。
    /// 对照：同一个快照里失败的是网络上找到的车机，没记过 Wi‑Fi 就换成先填 Wi‑Fi。
    func testAFailedCastFromBluetoothKeepsItsReasonAndIsNotAskedForWiFi() async throws {
        var snapshot = try await snapshot(at: .failedUnreachable)
        snapshot.selectedSource = SourceID("carplay.same-device")
        snapshot.localAddresses = [
            LocalAddress(interfaceName: "en0", address: "192.168.43.20", prefixLength: 24)
        ]
        XCTAssertTrue(CastPresentation.castsOverWiFi(snapshot), "前提：这一路要带 Wi‑Fi")
        let fromNetwork = try XCTUnwrap(snapshot.failedPeer)
        let stage = try XCTUnwrap(snapshot.lastFailure).stage
        let usual = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: [:])
        XCTAssertEqual(
            (usual.rows + usual.fallbacks).first { $0.id == fromNetwork.id }?.action, .setWiFi,
            "对照：网络上找到的那一台没记过 Wi‑Fi，先填")

        let provisional = DiscoveredPeer(
            id: "bluetooth", name: "试驾车", sinkID: Self.easyConn, origin: .bluetooth)
        for reason in [CastFailure.Reason.receiverUnreachable, .wifiCredentialsFailed, .wifiNameMismatch] {
            var failed = snapshot
            failed.receivers = ReceiverList()
            failed.lastEnding?.peer = provisional
            failed.lastEnding?.cause = .failed(CastFailure(stage: stage, reason: reason, detail: ""))
            XCTAssertEqual(failed.failedPeer, provisional)
            let home = chinese.castHome(failed, receiverProtocol: Self.easyConn, savedWiFi: [:])
            let row = try XCTUnwrap(home.rows.first { $0.id == "bluetooth" }, "\(reason)")
            XCTAssertEqual(row.title, "试驾车")
            XCTAssertEqual(row.state, .failed, "\(reason)")
            XCTAssertNotEqual(row.action, .setWiFi, "\(reason)")
            XCTAssertNotEqual(row.subtitle, chinese.copy.wifiNeeded, "\(reason)")
            XCTAssertFalse(row.canAct, "它没有地址，重试不了；再来一次是点「蓝牙听到车机」那一组")
        }
    }
}
