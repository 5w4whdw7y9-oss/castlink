import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Simulation
import XCTest

/// 从「蓝牙听到车机」那一组开的投屏没成、失败时接收端还是暂定的那一台（还没在网络上找到车机）：有两种原因平常的
/// 说法不对——
///
/// - 等手机连上车机刚给的热点到点了（`phoneHasNoLocalNetwork`）：平常说「手机无可用的 Wi‑Fi 或热点网络」，可手机这时
///   多半好好地连着别的 Wi‑Fi。
/// - 连上了车机热点、在上面没找到车机（`receiverUnreachable`）：平常说「无法访问车机」「请确认手机已连接车机热点」，
///   可手机明明已经在车机热点上了，是车机上的投屏应用没起来。
///
/// 首页那一行、详情、失败页、并进蓝牙那一组之后的页脚、投屏记录，说的是同一句。
final class BluetoothCastFailureTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)
    private static let easyConn = SinkID("easyconn.reverse")
    private static let standIn = DiscoveredPeer(
        id: "bluetooth", name: "试驾车", sinkID: easyConn, origin: .bluetooth)

    /// 一次失败的投屏，失败的是网络上找到的那台车机；`gone` 时它已经不在列表里了。
    private func failedFromNetwork(_ reason: CastFailure.Reason, gone: Bool = false) async throws
        -> CastSnapshot
    {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        let stage = try XCTUnwrap(snapshot.lastFailure).stage
        snapshot.lastEnding?.cause = .failed(CastFailure(stage: stage, reason: reason, detail: ""))
        if gone { snapshot.receivers = ReceiverList() }
        return snapshot
    }

    /// 一次失败的投屏，是从蓝牙那一组开的：失败的是那台暂定的接收端（没有地址，不在列表里）。
    private func failedFromBluetooth(_ reason: CastFailure.Reason) async throws -> CastSnapshot {
        var snapshot = try await failedFromNetwork(reason, gone: true)
        snapshot.lastEnding?.peer = Self.standIn
        XCTAssertEqual(snapshot.failedPeer?.origin, .bluetooth, "前提：失败的是暂定的那一台")
        return snapshot
    }

    private func failedRow(_ presentation: CastPresentation, _ snapshot: CastSnapshot) throws -> CastHomeRow {
        let home = presentation.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: [:])
        let id = try XCTUnwrap(snapshot.failedPeer).id
        return try XCTUnwrap((home.rows + home.fallbacks).first { $0.id == id })
    }

    // MARK: 热点是车机刚给的：没成之后首页不叫人去填

    /// 蓝牙里拿到热点、在车机的网络上找到了车机（热点这一下记到它名下），可出画面之前没成：首页留下的是真的那一台，
    /// 照库里**现在**的样子它名下有热点——那一行给「重试」。照存之前读来的那一份（一台都没存）说的话，这一行是
    /// 「设置车机热点」：所以控制器存成的那一下界面要重读（`CastSnapshot.carWiFiSaves`；界面
    /// 那一头的用例在 `BluetoothCarInAppTests`，只在苹果平台上跑）。
    func testAfterAFailedBluetoothCastTheRealCarHasItsHotspotAndIsNotAskedForOne() async throws {
        let store = InMemoryCarWiFiStore()
        let world = DemoWorld(clock: VirtualClock(), bluetoothCastSavingInto: store)
        let before = await store.summaries()
        XCTAssertEqual(before, [:], "读来放着的那一份：一台都没存")
        let taken = await world.controller.castToCarHeardOverBluetooth(
            named: "试驾车", wifi: CarWiFiCredentials(networkName: "Car-AP-AB12", password: "12345678"),
            via: Self.easyConn)
        XCTAssertEqual(taken, .taken)
        // 车机在网络上露面了，可它的投屏应用没在听：找到了、连不上。
        world.announceCar()
        try await world.waitUntil("这一次没成，失败的是网络上找到的那一台；热点记下了") {
            $0.session == nil && $0.failedPeer?.origin == .announced && $0.carWiFiSaves == 1
        }
        // 连不上是过一会儿可能就好的那一种，App 会隔几秒自己再试；这里说的是停下之后那一行给什么按钮：在等的
        // 时候点了停止。
        await world.controller.stopCasting()
        try await world.waitUntil("不再自己接着办") { $0.autoRetry == nil && $0.failedPeer?.origin == .announced }
        let snapshot = await world.controller.snapshot
        XCTAssertTrue(CastPresentation.castsOverWiFi(snapshot), "前提：这一种内容源要带着热点去请手机")
        let now = await store.summaries()
        XCTAssertEqual(
            now, ["easyconn.reverse|HU-0001": CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true)])

        func row(_ savedWiFi: [String: CarWiFiSummary]) throws -> CastHomeRow {
            let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: savedWiFi)
            let id = try XCTUnwrap(snapshot.failedPeer).id
            return try XCTUnwrap((home.rows + home.fallbacks).first { $0.id == id })
        }
        let fresh = try row(now)
        guard case .retry = fresh.action else {
            return XCTFail("照库里现在的样子：给「重试」，实际 \(fresh.action)")
        }
        XCTAssertEqual(try row(before).action, .setWiFi, "照旧的那一份：会叫人「设置车机热点」")
    }

    // MARK: 首页那一行、失败页

    /// 手机没连上车机刚给的热点：那一行说「手机未能连接车机热点」。对照：同一个原因、失败的是网络上找到的车机，照旧说
    /// 「手机无可用的 Wi‑Fi 或热点网络」——只在暂定的那一台上换。
    func testNotJoiningTheCarsHotspotIsNotSaidAsThePhoneHavingNoNetwork() async throws {
        let bluetooth = try await failedFromBluetooth(.phoneHasNoLocalNetwork)
        XCTAssertEqual(try failedRow(chinese, bluetooth).subtitle, "手机未能连接车机热点")
        XCTAssertEqual(try failedRow(english, bluetooth).subtitle, "The phone didn’t join the car’s hotspot")

        let failure = try XCTUnwrap(bluetooth.lastFailure)
        let summary = chinese.failure(failure, receiver: bluetooth.failedPeer)
        XCTAssertEqual(summary.message, "手机未能连接车机热点。")
        XCTAssertEqual(summary.suggestion, "请靠近车机后重试，CastLink 将自动连接车机热点。", "建议照平常那一句")

        let network = try await failedFromNetwork(.phoneHasNoLocalNetwork)
        XCTAssertEqual(try failedRow(chinese, network).subtitle, "手机无可用的 Wi‑Fi 或热点网络")
        XCTAssertEqual(
            chinese.failure(failure, receiver: network.failedPeer).message, "手机无可用的 Wi‑Fi 或热点网络。")
    }

    /// 连上了车机热点、没找到车机：那一行说「未找到车机上的投屏应用」，建议头一句是「手机已连接车机热点」、叫人去车机上
    /// 打开投屏应用——不再叫人去确认连没连热点。对照：网络上找到的车机连不上，照旧。
    func testNotFindingTheCarOnItsHotspotPointsAtTheCarsApp() async throws {
        let bluetooth = try await failedFromBluetooth(.receiverUnreachable)
        XCTAssertEqual(try failedRow(chinese, bluetooth).subtitle, "未找到车机上的投屏应用")
        XCTAssertEqual(try failedRow(english, bluetooth).subtitle, "The car’s projection app wasn’t found")

        let failure = try XCTUnwrap(bluetooth.lastFailure)
        let summary = chinese.failure(failure, receiver: bluetooth.failedPeer)
        XCTAssertEqual(summary.message, "未找到车机上的投屏应用。")
        XCTAssertEqual(summary.suggestion, "手机已连接车机热点。请在车机上打开投屏应用，然后重试。")
        XCTAssertEqual(
            english.failure(failure, receiver: bluetooth.failedPeer).suggestion,
            "The phone is on the car’s hotspot. Open the projection app on the car, then try again.")

        // 这一次的热点是车机刚在蓝牙里给的（它的投屏应用开着，刚答过）：叫人「打开」是空话——换成退出重开。原因
        // 那一句不变；不说应用出了什么事。带着存着的热点去连的照旧是上面那一句。
        let answered = chinese.failure(failure, receiver: bluetooth.failedPeer, carJustAnswered: true)
        XCTAssertEqual(answered.message, "未找到车机上的投屏应用。")
        XCTAssertEqual(answered.suggestion, "手机已连接车机热点。请在车机上退出并重新打开投屏应用，然后重试。")
        XCTAssertEqual(
            english.failure(failure, receiver: bluetooth.failedPeer, carJustAnswered: true).suggestion,
            "The phone is on the car’s hotspot. Close and reopen the projection app on the car, then try again."
        )
        // 首页那一组的页脚、详情里的建议都照快照里那一次收场说的走。
        var afterTheAnswer = bluetooth
        afterTheAnswer.lastEnding?.hotspotCameOverBluetooth = true
        XCTAssertEqual(
            try merged(afterTheAnswer).footer, "手机已连接车机热点。请在车机上退出并重新打开投屏应用，然后重试。")
        XCTAssertEqual(
            try merged(bluetooth).footer, "手机已连接车机热点。请在车机上打开投屏应用，然后重试。", "没经过蓝牙的照旧")
        XCTAssertEqual(
            chinese.castDetail(afterTheAnswer, history: nil).explanation,
            "手机已连接车机热点。请在车机上退出并重新打开投屏应用，然后重试。", "详情里的建议也换了")
        XCTAssertEqual(
            chinese.castDetail(bluetooth, history: nil).explanation,
            "手机已连接车机热点。请在车机上打开投屏应用，然后重试。")
        // 别的原因不受这一项影响。
        let withoutNetwork = try await failedFromBluetooth(.phoneHasNoLocalNetwork)
        let notJoined = try XCTUnwrap(withoutNetwork.lastFailure)
        XCTAssertEqual(
            chinese.failure(notJoined, receiver: bluetooth.failedPeer, carJustAnswered: true).suggestion,
            chinese.failure(notJoined, receiver: bluetooth.failedPeer).suggestion)

        let network = try await failedFromNetwork(.receiverUnreachable)
        XCTAssertEqual(try failedRow(chinese, network).subtitle, "无法访问车机")
        let usual = chinese.failure(failure, receiver: network.failedPeer)
        XCTAssertEqual(usual.message, "无法访问车机。")
        XCTAssertEqual(usual.suggestion, "请确认车机上的投屏应用已打开，然后重试。")
    }

    /// 别的原因在暂定的那一台上照平常的说：只换那两种。
    func testOtherReasonsReadTheSameOnTheStandIn() async throws {
        let copy = chinese.copy
        for reason in CastFailure.Reason.allCases
        where reason != .phoneHasNoLocalNetwork && reason != .receiverUnreachable {
            XCTAssertEqual(
                copy.reasonMessage(reason, overBluetooth: true), copy.reasonMessage(reason), "\(reason)")
            XCTAssertEqual(
                copy.reasonSuggestion(reason, overBluetooth: true), copy.reasonSuggestion(reason), "\(reason)"
            )
        }
        for reason in CastFailure.Reason.allCases {
            XCTAssertEqual(
                copy.reasonMessage(reason, overBluetooth: false), copy.reasonMessage(reason), "\(reason)")
            XCTAssertEqual(
                copy.reasonSuggestion(reason, overBluetooth: false), copy.reasonSuggestion(reason),
                "\(reason)")
        }
    }

    // MARK: 详情

    /// 详情里：那一句同首页；说明只有这一次的建议——不补「车机已不在列表中…将重新出现」（暂定的那一台从来没在列表里）。
    /// 对照：网络上找到的车机没成之后离开了列表，那一句照旧补上。
    func testTheDetailDoesNotSayTheStandInLeftTheList() async throws {
        let gone = chinese.copy.failedCarGone
        for (reason, line, advice) in [
            (CastFailure.Reason.phoneHasNoLocalNetwork, "手机未能连接车机热点", "请靠近车机后重试，CastLink 将自动连接车机热点。"),
            (.receiverUnreachable, "未找到车机上的投屏应用", "手机已连接车机热点。请在车机上打开投屏应用，然后重试。"),
        ] {
            let detail = chinese.castDetail(try await failedFromBluetooth(reason), history: nil)
            XCTAssertEqual(detail.title, "试驾车")
            XCTAssertEqual(detail.status, line)
            XCTAssertEqual(detail.state, .failed)
            XCTAssertEqual(detail.explanation, advice, "\(reason)")
            XCTAssertNil(detail.action, "它没有地址，详情里重试不了；再来一次是首页蓝牙那一组的「重试」")
        }
        let network = chinese.castDetail(
            try await failedFromNetwork(.receiverUnreachable, gone: true), history: nil)
        XCTAssertEqual(network.explanation, "请确认车机上的投屏应用已打开，然后重试。\n" + gone)
    }

    // MARK: 并进蓝牙那一组之后

    private func merged(_ snapshot: CastSnapshot) throws -> BluetoothCarCard {
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: [:])
        let card = chinese.bluetoothCar(.heard(name: "试驾车"), name: "试驾车", home: home, snapshot: snapshot)
        return try XCTUnwrap(chinese.homeWithBluetoothCar(card, home: home, snapshot: snapshot).card)
    }

    /// 蓝牙又听到了车机、两组收成一组之后，页脚与详情建议保持同一口径（含 `phoneHasNoLocalNetwork`、
    /// `receiverUnreachable` 与其他原因）。
    func testTheMergedGroupsFooterFollowsWhatWentWrong() async throws {
        let copy = chinese.copy
        let notJoined = try merged(try await failedFromBluetooth(.phoneHasNoLocalNetwork))
        XCTAssertEqual(notJoined.subtitle, "手机未能连接车机热点")
        XCTAssertEqual(notJoined.footer, copy.reasonSuggestion(.phoneHasNoLocalNetwork))

        let notFound = try merged(try await failedFromBluetooth(.receiverUnreachable))
        XCTAssertEqual(notFound.subtitle, "未找到车机上的投屏应用")
        XCTAssertEqual(notFound.footer, "手机已连接车机热点。请在车机上打开投屏应用，然后重试。")

        let other = try merged(try await failedFromBluetooth(.receiverDidNotCallBack))
        XCTAssertEqual(other.footer, copy.reasonSuggestion(.receiverDidNotCallBack))
        XCTAssertNotEqual(other.footer, copy.bluetoothManualAdvice)

        // 手机没接受配件身份：安装包里带着证书时不叫人去确认证书（那种包里看不到、也换不了），
        // 和详情里是同一句；不是自带的包照旧
        var rejected = try await failedFromBluetooth(.identityRejected)
        XCTAssertEqual(try merged(rejected).footer, copy.reasonSuggestion(.identityRejected))
        rejected.accessoryIdentity = .imported(validFrom: nil, validUntil: nil)
        XCTAssertEqual(try merged(rejected).footer, copy.reasonSuggestion(.identityRejected))
        rejected.accessoryIdentity = .bundled
        XCTAssertEqual(try merged(rejected).footer, copy.notFixableOnPhone)
        XCTAssertEqual(try merged(rejected).subtitle, "手机未接受配件身份")
    }

    /// 并进来的那一次有详情（连接诊断、投屏记录）：点那一行进暂定那一台的详情。平常那一组还没有一次投屏，点不进去。
    func testTheMergedGroupOpensTheFailedCastsDetail() async throws {
        let snapshot = try await failedFromBluetooth(.receiverUnreachable)
        XCTAssertEqual(try merged(snapshot).detailRowID, "bluetooth")
        XCTAssertEqual(try failedRow(chinese, snapshot).id, "bluetooth", "和原来那一行进的是同一个详情")

        let network = try await failedFromNetwork(.receiverUnreachable)
        XCTAssertNil(try merged(network).detailRowID, "没并（失败的是网络上找到的车机）：点不进去")
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: [:])
        for connection in [BluetoothCarConnection.working(.asking), .failed(.pairingNotCompleted)] {
            let card = chinese.bluetoothCar(connection, name: "试驾车", home: home, snapshot: snapshot)
            XCTAssertNil(try XCTUnwrap(card).detailRowID, "正在办、这一回自己没成：说的不是那一次投屏")
        }
    }

    // MARK: 投屏记录

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!

    /// 一串记录：`主题 字段=值 …`，一行一笔，各隔一毫秒；`gaps` 是第几笔之前另隔多少秒。头一笔是这次启动。
    private func records(_ lines: [String], gaps: [Int: Double] = [:], peer: String = "bluetooth")
        -> [DiagnosticsRecord]
    {
        var out = [DiagnosticsRecord(time: start, process: .app, kind: .launched)]
        var second = 10.0
        for (index, line) in lines.enumerated() {
            second += gaps[index] ?? 0.001
            let parts = line.split(separator: " ").map(String.init)
            var record = DiagnosticsRecord(time: start + second, process: .app, kind: .note)
            record.note = .init(
                topic: parts[0],
                fields: parts.dropFirst().map { pair in
                    let halves = pair.split(separator: "=", maxSplits: 1).map(String.init)
                    return .init(name: halves[0], value: halves.count > 1 ? halves[1] : "")
                })
            out.append(record)
            if parts[0] == "cast.start" {
                var started = DiagnosticsRecord(
                    time: start + second + 0.0005, process: .app, kind: .sessionStarted)
                started.session = .init(
                    peer: .init(
                        sink: "easyconn.reverse", id: peer, name: "试驾车", identity: nil, lastUsed: nil),
                    source: "carplay.same-device", launch: "inApp")
                out.append(started)
            }
        }
        return out
    }

    /// 开头那几笔的先后照仿真记下来的抄。
    private static let opening = [
        "link.local state=present via=bridge100,en0",
        "ble.cast.stage stage=joining_wifi joinLimitMs=30000 locateLimitMs=20000",
        "link.scope via=new",
        "link.local state=down afterMs=0",
        "carplay.wifi_credentials status=bluetooth",
    ]
    private static func castStart(peer: String = "bluetooth") -> [String] {
        [
            "cast.start n=1 source=carplay.same-device sink=easyconn.reverse peer=\(peer) by=user",
            "cast.source.early n=1 width=1280 height=720 fps=60 codec=h264 basis=guess",
            "link.waiting",
        ]
    }

    private func ending(_ records: [DiagnosticsRecord]) throws -> (summary: String, ended: String?) {
        let entry = try XCTUnwrap(chinese.castHistory(records, now: start + 120, timeZone: utc).first)
        XCTAssertEqual(entry.title, "试驾车")
        XCTAssertTrue(entry.failed)
        let ended = entry.detail.rows.first { $0.title == "结束" }?.value
        return (entry.detail.summary, ended)
    }

    /// 手机一直没连上车机的热点（这一串的先后是仿真记下来的）：投屏记录里那一次说的和首页同一句。
    func testTheHistorySaysTheSameWhenThePhoneNeverJoined() throws {
        let never = records(
            Self.opening + Self.castStart() + [
                "link.wait.timeout afterMs=30000",
                "link.scope via=any",
                "link.local state=present via=bridge100,en0 afterMs=30000 by=scope",
                "cast.end n=1 cause=failed stage=link reason=phoneHasNoLocalNetwork frames=0 afterMs=30000",
            ], gaps: [8: 30.0])
        let read = try ending(never)
        XCTAssertEqual(read.summary, "手机未能连接车机热点 · 30 秒")
        XCTAssertEqual(read.ended, "手机未能连接车机热点")
    }

    /// 连上了、没在上面找到车机（`stage=fallback`）：同首页那一句。找到了（`stage=car_located`）之后连它连不上的是另一
    /// 回事——接收端那时已经换成真的那一台，首页说的是平常那一句，这里也是。
    func testTheHistoryTellsNotFoundFromFoundButUnreachable() throws {
        let joined = [
            "link.scope via=en0", "link.local state=present via=en0 afterMs=4000 by=path", "link.restored",
            "ble.cast.stage stage=wifi_joined afterMs=4000",
        ]
        let notFound = records(
            Self.opening + Self.castStart() + joined + [
                "ble.cast.stage stage=fallback reason=car_not_found afterMs=20000",
                "cast.end n=1 cause=failed stage=link reason=receiverUnreachable frames=0 afterMs=24000",
            ], gaps: [8: 4.0, 12: 20.0])
        XCTAssertEqual(try ending(notFound).summary, "未找到车机上的投屏应用 · 24 秒")
        XCTAssertEqual(try ending(notFound).ended, "未找到车机上的投屏应用")

        let foundButUnreachable = records(
            Self.opening + Self.castStart() + joined + [
                "ble.cast.stage stage=car_located afterMs=1000",
                "cast.end n=1 cause=failed stage=link reason=receiverUnreachable frames=0 afterMs=9000",
            ], gaps: [8: 4.0, 12: 1.0, 13: 4.0])
        XCTAssertEqual(try ending(foundButUnreachable).summary, "无法访问车机 · 9 秒")
    }

    /// 不是从蓝牙那一组开的：这两种原因照平常的说。
    func testTheHistoryOfAnOrdinaryCastIsUnchanged() throws {
        for (reason, line) in [
            ("phoneHasNoLocalNetwork", "手机无可用的 Wi‑Fi 或热点网络"), ("receiverUnreachable", "无法访问车机"),
        ] {
            let ordinary = records(
                Self.castStart(peer: "10.0.0.42:10930") + [
                    "cast.end n=1 cause=failed stage=link reason=\(reason) frames=0 afterMs=30000"
                ], gaps: [3: 30.0], peer: "10.0.0.42:10930")
            XCTAssertEqual(try ending(ordinary).summary, "\(line) · 30 秒", reason)
        }
    }

    /// 经蓝牙暂定连法失败（如热点密码错或热点名不一致）进入失败详情页：
    /// 1. 归属上次车机时，`castDetail` 从真车机键解析已保存热点名（状态含热点名）并允许修改车机热点；
    /// 2. 尚无归属车机（无 `lastReceiver`）时，不提供「填写 / 修改车机热点」以免写入无身份孤立键；
    /// 3. `CastDetailView.swift` 顶部按钮改用 `settingsCar` 的 `wifiPeer` 读写热点。
    func testProvisionalBluetoothFailureDetailResolvesLastCarHotspotAndBlocksUnattributedOrphanSave()
        async throws
    {
        let last = RememberedReceiver(sinkID: Self.easyConn.raw, identity: "HU-0001", name: "我的车")
        let carKey = ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity)
        let saved = [carKey: CarWiFiSummary(networkName: "Car-AP-99", hasPassword: true)]

        // 1. 归属上次车机且已存热点：详情页认得出它名下已存热点（`needsWiFi == false`），
        // 顶部提供改热点主按钮（`offersWiFiSettings == true`、`prefersWiFiSettings == true`、`action == nil`）。
        var mismatch = try await failedFromBluetooth(.wifiNameMismatch)
        mismatch.lastReceiver = last
        let mismatchDetail = chinese.castDetail(mismatch, history: nil, receiver: nil, savedWiFi: saved)
        XCTAssertTrue(mismatchDetail.offersWiFiSettings, "归属上次车机时允许修改车机热点")
        XCTAssertTrue(mismatchDetail.prefersWiFiSettings)
        XCTAssertNil(mismatchDetail.action, "已存热点时不应误判为 needsWiFi(.setWiFi)")

        // 2. 尚无归属车机（无 lastReceiver）：不给改热点按钮，也不给 `.setWiFi`，避免写入 `"easyconn.reverse|"` 孤立键。
        var unattributed = try await failedFromBluetooth(.wifiCredentialsFailed)
        unattributed.lastReceiver = nil
        let unattributedDetail = chinese.castDetail(
            unattributed, history: nil, receiver: nil, savedWiFi: saved)
        XCTAssertFalse(unattributedDetail.offersWiFiSettings, "无归属车机的暂定蓝牙 peer 不应提供改热点按钮")
        XCTAssertNil(unattributedDetail.action, "无归属车机不应误给 .setWiFi 写入孤立键")

        // 3. 视图接线：顶部「填写 / 修改车机热点」按钮必须把 `wifiPeer`（优先 `settingsCar?.peer`）传给表单。
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let detailSource = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/CastDetailView.swift"),
            encoding: .utf8)
        XCTAssertTrue(detailSource.contains("let settingsCar = model.presentation.settingsCar("))
        XCTAssertTrue(detailSource.contains("let wifiPeer = settingsCar?.peer ?? peer"))
        XCTAssertTrue(detailSource.contains("model.showWiFiEditor(for: wifiPeer, thenRetry: failed)"))
        XCTAssertFalse(
            detailSource.contains("model.showWiFiEditor(for: peer, thenRetry:"),
            "失败详情顶部不得直接传暂定 peer 给 showWiFiEditor")
    }
}
