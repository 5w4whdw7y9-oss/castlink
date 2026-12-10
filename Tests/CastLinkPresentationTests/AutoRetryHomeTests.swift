import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

/// 上一次没连成、App 不等人点自己接着办的那一段（`CastSnapshot.autoRetry`）在首页和详情上的样子：那一台自己
/// 那一行说此刻在干什么、转圈、按钮是「停止投屏」，不是「失败 + 重试」；这一段里首页不另说别的事。停下之后
/// 才是原因 +「重试」，试过几次写在详情的说明里。
final class AutoRetryHomeTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)
    private static let easyConn = SinkID("easyconn.reverse")
    private static let onTheCarsNetwork = LocalAddress(
        interfaceName: "en0", address: "192.168.43.65", prefixLength: 24)
    /// 组合根接了蓝牙、这会儿什么都没听到（单写 `.none` 会被读成「没接」的 nil）。
    private let quiet: BluetoothCarConnection? = .some(.none)

    /// 控制器真给出来的那一份：连不上（过一会儿可能就好的那一种），App 等着自己再试。车机还在清单里。
    private func waitingToRetry() async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let stopped = await world.controller.snapshot
        XCTAssertNil(stopped.autoRetry, "前提：那一幕停在停下之后")
        let car = try XCTUnwrap(stopped.receivers.rows.first { $0.peer.sinkID == Self.easyConn })
        await world.controller.cast(to: car)
        try await world.waitUntil("又没成，App 等着自己再试") { $0.session == nil && $0.autoRetry != nil }
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        return snapshot
    }

    /// 同一份，换成那一段的另一步；`gone` 时那一台此刻不在清单里。
    private func retrying(_ step: AutoRetry.Step, gone: Bool = false) async throws -> CastSnapshot {
        var snapshot = try await waitingToRetry()
        snapshot.autoRetry?.step = step
        if gone { snapshot.receivers = ReceiverList() }
        return snapshot
    }

    /// 每台记着的热点不给（「不知道」）：这里说的不是要不要先填热点的那一步。
    private func home(_ snapshot: CastSnapshot, _ presentation: CastPresentation? = nil) -> CastHome {
        (presentation ?? chinese).castHome(snapshot, receiverProtocol: Self.easyConn)
    }

    private func cars(_ connection: BluetoothCarConnection?, _ snapshot: CastSnapshot) -> BluetoothCarHome {
        chinese.carsAtHome(connection, name: "TestCar-BT", home: home(snapshot), snapshot: snapshot)
    }

    private func onlyRow(_ home: CastHome, file: StaticString = #filePath, line: UInt = #line) throws
        -> CastHomeRow
    {
        XCTAssertEqual(home.rows.count + home.fallbacks.count, 1, "那一台只占一行", file: file, line: line)
        return try XCTUnwrap((home.rows + home.fallbacks).first, file: file, line: line)
    }

    // MARK: 等着再试

    /// 控制器给的那一份里，头一次没成之后是「5 秒后再试」、还没试过、一轮最多 3 次；这时没有投屏，上一次为什么
    /// 没成还留着。首页那一行：转圈、「未能连接，5 秒后自动重试」、按钮「停止投屏」——不是叹号 + 原因 +「重试」。
    /// 那一行还是清单里那一台的那一行（名字、位置都不动）。
    func testWhileWaitingTheRowCountsDownAndOffersOnlyToStop() async throws {
        let snapshot = try await waitingToRetry()
        let retry = try XCTUnwrap(snapshot.autoRetry)
        XCTAssertEqual(retry.step, .waiting(secondsLeft: 5))
        XCTAssertEqual(retry.retriesDone, 0)
        XCTAssertEqual(retry.limit, 3)
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverUnreachable)

        let row = try onlyRow(home(snapshot))
        XCTAssertEqual(row.title, "我的车")
        XCTAssertEqual(row.subtitle, "未能连接，5 秒后自动重试")
        XCTAssertEqual(row.state, .busy)
        XCTAssertEqual(row.action, .stop)
        XCTAssertTrue(row.canAct)
        XCTAssertEqual(row.id, snapshot.receivers.rows.first?.peer.id, "还是清单里那一行")
        XCTAssertNotNil(row.receiver)

        var stopped = snapshot
        stopped.autoRetry = nil
        let failed = try onlyRow(home(stopped))
        XCTAssertEqual(failed.state, .failed, "对照：停下之后才是原因 +「重试」")
        XCTAssertEqual(failed.subtitle, "无法访问车机")
        guard case .retry = failed.action else { return XCTFail("停下之后给「重试」：\(failed.action)") }
        XCTAssertEqual(failed.id, row.id, "同一行，只换字")
    }

    /// 秒数照快照里的写，每秒一份；英文单复数分开。
    func testTheSecondsFollowTheSnapshotInBothLanguages() async throws {
        for (seconds, zh, en) in [
            (30, "未能连接，30 秒后自动重试", "Couldn’t connect. Trying again in 30 seconds"),
            (2, "未能连接，2 秒后自动重试", "Couldn’t connect. Trying again in 2 seconds"),
            (1, "未能连接，1 秒后自动重试", "Couldn’t connect. Trying again in 1 second"),
        ] {
            let snapshot = try await retrying(.waiting(secondsLeft: seconds))
            XCTAssertEqual(try onlyRow(home(snapshot)).subtitle, zh)
            XCTAssertEqual(try onlyRow(home(snapshot, english)).subtitle, en)
        }
    }

    /// 第几次不上首页那一行：试过 0 次、2 次，那一行一个字不差。
    func testTheRowDoesNotSayWhichTryItIs() async throws {
        let first = try await retrying(.waiting(secondsLeft: 15))
        var third = first
        third.autoRetry?.retriesDone = 2
        XCTAssertEqual(try onlyRow(home(third)), try onlyRow(home(first)))
    }

    // MARK: 等那一台出现

    /// 到点了那一台不在清单里：补着的那一行转圈、「未能连接，正在搜索车机」、「停止投屏」。首页不另出「正在搜索
    /// 车机」那一行、「手动连接」和「扫描整个网段」——这一段只有那一台自己在说话。
    func testWhileTheCarIsAwayTheRowSaysItIsSearching() async throws {
        var snapshot = try await retrying(.searchingForCar, gone: true)
        snapshot.scansForReceivers = true
        snapshot.localAddresses = [Self.onTheCarsNetwork]
        let page = chinese.castHome(
            snapshot, receiverProtocol: Self.easyConn, manualProtocols: [Self.easyConn])
        let row = try onlyRow(page)
        XCTAssertNil(row.receiver, "它不在清单里：这一行是补的")
        XCTAssertEqual(row.title, "我的车")
        XCTAssertEqual(row.subtitle, "未能连接，正在搜索车机")
        XCTAssertEqual(row.state, .busy)
        XCTAssertEqual(row.action, .stop)
        XCTAssertTrue(row.canAct)
        XCTAssertEqual(
            try onlyRow(home(snapshot, english)).subtitle, "Couldn’t connect. Searching for the car")
        XCTAssertFalse(page.searching)
        XCTAssertFalse(page.offersManualConnection)
        for connection in [
            quiet, nil, .some(.heard(name: "TestCar-BT")), .some(.notHeard(stillListening: true)),
        ] {
            let shown = cars(connection, snapshot)
            XCTAssertNil(shown.scan, "\(String(describing: connection))")
            XCTAssertFalse(shown.searching)
            XCTAssertNil(chinese.bluetoothNotHeardAdvice(connection, home: page, snapshot: snapshot))
        }

        var stopped = snapshot
        stopped.autoRetry = nil
        XCTAssertNotNil(cars(quiet, stopped).scan, "对照：停下之后、清单空着，扫描那一组回来")
    }

    // MARK: 这一段里首页不另说别的

    /// 等着再试、等那一台出现：主标题右边不转圈（那一台自己那一行在转）；蓝牙里听到了车机也不另摆一组叫人
    /// 「开始投屏」。停下之后两样都回来。
    func testTheTitleDoesNotSpinAndTheBluetoothGroupStaysAway() async throws {
        let heard = BluetoothCarConnection.heard(name: "TestCar-BT")
        for step in [AutoRetry.Step.waiting(secondsLeft: 5), .searchingForCar] {
            for gone in [false, true] {
                let snapshot = try await retrying(step, gone: gone)
                let page = home(snapshot)
                XCTAssertFalse(page.lookingForCars, "\(step)")
                for connection in [quiet, nil, .some(heard), .some(.notHeard(stillListening: false))] {
                    XCTAssertFalse(chinese.showsSearchingInTitle(connection, home: page), "\(step)")
                    let shown = cars(connection, snapshot)
                    XCTAssertNil(shown.card, "\(step) \(String(describing: connection))")
                    XCTAssertEqual(shown.rows.map(\.state), [.busy])
                    XCTAssertEqual(shown.rows.map(\.action), [.stop])
                }
            }
        }

        var stopped = try await retrying(.waiting(secondsLeft: 5))
        stopped.autoRetry = nil
        XCTAssertTrue(chinese.showsSearchingInTitle(quiet, home: home(stopped)), "对照：停下之后照样在找")
        XCTAssertEqual(cars(heard, stopped).card?.subtitle, "蓝牙已发现", "对照：停下之后蓝牙那一组照常")
    }

    /// 等着再试时点进详情：刚才没成的是经蓝牙向车机要热点那一步的，说明说那一步为什么没要到，不拿更早那一次
    /// 投屏的原因；最近没成的是一次投屏的，照旧说它的原因。
    func testTheDetailSaysWhyTheCarWasNotAskedWhenThatIsWhatFailedLast() async throws {
        var snapshot = try await waitingToRetry()
        XCTAssertNil(snapshot.autoRetry?.bluetoothFailure, "前提：最近没成的是一次投屏")
        XCTAssertEqual(
            chinese.castDetail(snapshot, history: nil).explanation,
            chinese.copy.reasonMessage(.receiverUnreachable, overBluetooth: false, forBrowser: false))
        let said: [(BluetoothCarConnection.Failure, String)] = [
            (.timedOut, "未能通过蓝牙获取车机热点。"), (.carNotReached, "未能通过蓝牙获取车机热点。"),
            (.carNotHeard, "未通过蓝牙发现车机。"), (.pairingNotCompleted, "蓝牙配对未完成。"),
        ]
        for (failure, line) in said {
            snapshot.autoRetry?.bluetoothFailure = failure
            let detail = chinese.castDetail(snapshot, history: nil)
            XCTAssertEqual(detail.explanation, line, "\(failure)")
            XCTAssertEqual(detail.action, .stop, "\(failure)")
            XCTAssertEqual(detail.status, "未能连接，5 秒后自动重试", "\(failure)")
        }
    }

    /// 这一段里那一行不换成「设置车机热点」：名下没存热点的那一台，停下之后才叫人先填。
    func testTheRowIsNotTurnedIntoSetUpTheHotspotWhileRetrying() async throws {
        let snapshot = try await retrying(.waiting(secondsLeft: 5))
        let nothingSaved = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: [:])
        XCTAssertEqual(try onlyRow(nothingSaved).action, .stop)
        XCTAssertEqual(try onlyRow(nothingSaved).subtitle, "未能连接，5 秒后自动重试")
        var stopped = snapshot
        stopped.autoRetry = nil
        let after = chinese.castHome(stopped, receiverProtocol: Self.easyConn, savedWiFi: [:])
        XCTAssertEqual(try onlyRow(after).action, .setWiFi, "对照：停下之后、名下没存热点")
    }

    /// 没成的是蓝牙里暂定的那一台（带着热点去连的那一次）：它留下的那一行同样说在再试；上次用的那一台那一组、
    /// 蓝牙那一组这一段都不出来替它说「没成 + 重试」。停下之后照旧并成一组。
    func testTheStandInFromBluetoothAlsoSaysItIsRetrying() async throws {
        let standIn = DiscoveredPeer(id: "bluetooth", name: "试驾车", sinkID: Self.easyConn, origin: .bluetooth)
        var snapshot = try await retrying(.waiting(secondsLeft: 15), gone: true)
        snapshot.lastEnding?.peer = standIn
        snapshot.autoRetry?.peer = standIn
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-CAR", name: "试驾车 中控")
        snapshot.lastReceiverEndpoint = "192.168.43.1:10930"
        XCTAssertEqual(snapshot.failedPeer?.origin, .bluetooth, "前提：失败的是暂定的那一台")
        for connection in [quiet, .some(.heard(name: "TestCar-BT")), .some(.notHeard(stillListening: false))]
        {
            let shown = cars(connection, snapshot)
            XCTAssertNil(shown.card, "\(String(describing: connection))")
            XCTAssertEqual(shown.rows.map(\.id), ["bluetooth"])
            XCTAssertEqual(shown.rows.map(\.subtitle), ["未能连接，15 秒后自动重试"])
            XCTAssertEqual(shown.rows.map(\.state), [.busy])
            XCTAssertEqual(shown.rows.map(\.action), [.stop])
        }
        var stopped = snapshot
        stopped.autoRetry = nil
        let after = cars(quiet, stopped)
        XCTAssertEqual(after.rows.count, 0, "对照：停下之后并进上次那一台那一组")
        XCTAssertEqual(after.card?.state, .failed)
    }

    // MARK: 换到蓝牙去要

    /// App 自己换到蓝牙向车机要热点的那一段：蓝牙那一组照连接器报的一步一步说，名字用那一台的，那一台自己那一行
    /// 不再单独出现——一台车只有一组。它此刻在不在清单里都一样（没成之后车机常从清单里消失一两秒）。按钮是
    /// 「停止投屏」。
    func testAskingTheCarOverBluetoothIsOneGroupUnderTheCarsName() async throws {
        let said: [(BluetoothCarConnection.Step, String)] = [
            (.searching, "正在通过蓝牙查找车机"), (.reaching, "正在通过蓝牙连接车机"), (.asking, "正在获取车机热点"),
            (.waiting, "车机正在准备热点，最多等 30 秒"),
        ]
        for gone in [false, true] {
            let snapshot = try await retrying(.askingCarOverBluetooth, gone: gone)
            for (step, line) in said {
                let shown = cars(.working(step), snapshot)
                XCTAssertEqual(shown.rows.count + shown.fallbacks.count, 0, "那一行并进去了（gone=\(gone)）")
                let card = try XCTUnwrap(shown.card)
                XCTAssertEqual(card.title, "我的车")
                XCTAssertEqual(card.subtitle, line)
                XCTAssertEqual(card.state, .busy)
                XCTAssertEqual(card.action, .stop)
                XCTAssertFalse(shown.searching)
                XCTAssertNil(shown.scan)
                XCTAssertFalse(chinese.showsSearchingInTitle(.working(step), home: home(snapshot)))
            }
        }
    }

    /// 连接器还没报出「在办」的那一下（两头各有各的消息，谁先到不一定）、组合根没接蓝牙：不摆「蓝牙已发现 +
    /// 开始投屏」，那一台自己那一行先说着——转圈、「正在通过蓝牙查找车机」、「停止投屏」。从头到尾没有哪一下是
    /// 叹号 +「重试」。
    func testBeforeBluetoothSpeaksTheRowItselfSaysItIsBusy() async throws {
        for gone in [false, true] {
            let snapshot = try await retrying(.askingCarOverBluetooth, gone: gone)
            let before: [BluetoothCarConnection?] = [
                quiet, nil, .some(.heard(name: "TestCar-BT")), .some(.notHeard(stillListening: true)),
            ]
            for connection in before {
                let shown = cars(connection, snapshot)
                XCTAssertNil(shown.card, "\(String(describing: connection))")
                XCTAssertEqual(shown.rows.count, 1)
                let row = try XCTUnwrap(shown.rows.first)
                XCTAssertEqual(row.title, "我的车")
                XCTAssertEqual(row.subtitle, "正在通过蓝牙查找车机")
                XCTAssertEqual(row.state, .busy)
                XCTAssertEqual(row.action, .stop)
            }
        }
    }

    /// 蓝牙那一头先报了没要到、控制器那一份还没跟上：那一组照没要到说（名字还是那一台的），也只有一组。
    func testBluetoothFailingFirstIsStillOneGroup() async throws {
        let snapshot = try await retrying(.askingCarOverBluetooth)
        let shown = cars(.failed(.timedOut), snapshot)
        XCTAssertEqual(shown.rows.count + shown.fallbacks.count, 0)
        let card = try XCTUnwrap(shown.card)
        XCTAssertEqual(card.title, "我的车")
        XCTAssertEqual(card.subtitle, "未能通过蓝牙获取车机热点")
        XCTAssertEqual(card.state, .failed)
        XCTAssertEqual(card.action, .retry)
        XCTAssertNotNil(card.fillsHotspotFor)
    }

    // MARK: 详情

    /// 详情顶上和首页那一行同一句、同一个按钮；说明只说刚才为什么没成，不叫人做什么（下一步 App 自己在办）。
    func testTheDetailsSayTheSameLineAndWhyTheLastTryFailed() async throws {
        let lines: [(AutoRetry.Step, String)] = [
            (.waiting(secondsLeft: 5), "未能连接，5 秒后自动重试"), (.searchingForCar, "未能连接，正在搜索车机"),
            (.askingCarOverBluetooth, "正在通过蓝牙查找车机"),
        ]
        for (step, line) in lines {
            for gone in [false, true] {
                let snapshot = try await retrying(step, gone: gone)
                let detail = chinese.castDetail(snapshot, history: nil)
                XCTAssertEqual(detail.title, "我的车")
                XCTAssertEqual(detail.status, line)
                XCTAssertEqual(detail.state, .busy)
                XCTAssertEqual(detail.action, .stop)
                XCTAssertEqual(detail.explanation, "无法访问车机。")
                XCTAssertFalse(detail.offersWiFiSettings)
                if !gone { XCTAssertEqual(detail.status, try onlyRow(home(snapshot)).subtitle) }
            }
        }
        let snapshot = try await retrying(.waiting(secondsLeft: 5))
        let detail = english.castDetail(snapshot, history: nil)
        XCTAssertEqual(detail.status, "Couldn’t connect. Trying again in 5 seconds")
        XCTAssertEqual(detail.explanation, "The car can’t be reached.")
    }

    // MARK: 停下之后

    /// 自己再试过、最后还是没成：首页那一行照旧是原因 +「重试」，不带次数；详情的说明先说试过几次，再说下一步
    /// 可以做什么。没再试过的不说这一句。
    func testAfterGivingUpTheDetailsSayHowManyTimesItTried() async throws {
        var snapshot = try await waitingToRetry()
        snapshot.autoRetry = nil
        let plain = chinese.castDetail(snapshot, history: nil)
        XCTAssertEqual(plain.state, .failed)
        XCTAssertEqual(plain.explanation, "请确认车机上的投屏应用已打开，然后重试。", "没再试过：只有建议")

        snapshot.lastEnding?.automaticRetries = 3
        let row = try onlyRow(home(snapshot))
        XCTAssertEqual(row.subtitle, "无法访问车机")
        XCTAssertEqual(row.state, .failed)
        let detail = chinese.castDetail(snapshot, history: nil)
        XCTAssertEqual(detail.status, "无法访问车机")
        XCTAssertEqual(detail.explanation, "已自动重试 3 次。\n请确认车机上的投屏应用已打开，然后重试。")
        guard case .retry = detail.action else {
            return XCTFail("停下之后给「重试」：\(String(describing: detail.action))")
        }

        let times = english.castDetail(snapshot, history: nil).explanation
        XCTAssertEqual(times?.components(separatedBy: "\n").first, "Tried again automatically 3 times.")
        snapshot.lastEnding?.automaticRetries = 1
        let once = english.castDetail(snapshot, history: nil).explanation
        XCTAssertEqual(once?.components(separatedBy: "\n").first, "Tried again automatically once.")
        XCTAssertEqual(
            chinese.castDetail(snapshot, history: nil).explanation?.components(
                separatedBy: "\n"
            ).first,
            "已自动重试 1 次。")
    }
}
