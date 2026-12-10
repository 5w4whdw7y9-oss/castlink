import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import Simulation
import XCTest

@testable import CastLinkPresentation

/// 首页上同一台车不摆两组：从蓝牙那一组开的投屏没成之后留下的那一行，
/// 和又听到车机之后的蓝牙那一组，收成一组（`CastPresentation.homeWithBluetoothCar`）。
final class BluetoothCarHomeTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")

    /// 一次失败的投屏，失败的是网络上找到的那台车机。
    ///
    /// 这个文件里的快照都是在它上面手改出来的（清掉列表、换掉上次用的那一台……），控制器拼好的那张车机清单跟不上
    /// 这些手改，所以清掉：这里钉的是最前面那一组和那几行各说什么——清单空着时首页照它画，清单不空时车机表
    /// 也拿它当底（表自己的排法在 `CarTableTests`）。
    private func failedFromNetwork() async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        snapshot.cars = []
        return snapshot
    }

    /// 一次失败的投屏，是从蓝牙那一组开的：失败的是那台暂定的接收端（没有地址，不在列表里）。
    private func failedFromBluetooth(
        _ reason: CastFailure.Reason = .receiverUnreachable
    ) async throws -> CastSnapshot {
        var snapshot = try await failedFromNetwork()
        let stage = try XCTUnwrap(snapshot.lastFailure).stage
        snapshot.receivers = ReceiverList()
        snapshot.lastEnding?.peer = DiscoveredPeer(
            id: "bluetooth", name: "试驾车", sinkID: Self.easyConn, origin: .bluetooth)
        snapshot.lastEnding?.cause = .failed(CastFailure(stage: stage, reason: reason, detail: ""))
        XCTAssertEqual(snapshot.failedPeer?.origin, .bluetooth, "前提：失败的是暂定的那一台")
        return snapshot
    }

    private func home(_ snapshot: CastSnapshot) -> CastHome {
        chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: [:])
    }

    private func merged(_ connection: BluetoothCarConnection?, _ snapshot: CastSnapshot) -> BluetoothCarHome {
        let home = home(snapshot)
        let card = chinese.bluetoothCar(connection, name: "试驾车", home: home, snapshot: snapshot)
        return chinese.homeWithBluetoothCar(card, home: home, snapshot: snapshot)
    }

    private func leftover(in rows: [CastHomeRow]) -> CastHomeRow? {
        rows.first { $0.id == "bluetooth" }
    }

    /// 蓝牙那一次没成、蓝牙又听到了车机：只剩一组——蓝牙那一组写着刚才没成的那一句，左边叹号，按钮「重试」；
    /// 暂定那一台留下的那一行不再单独出现。页脚说什么按原因分，见 `BluetoothCastFailureTests`。
    /// 不合的话首页上同一台车两组：一组说没成（按钮是灰的），一组叫人「开始投屏」。
    func testAFailedBluetoothCastAndTheCarHeardAgainMakeOneGroup() async throws {
        for reason in [CastFailure.Reason.receiverUnreachable, .wifiCredentialsFailed] {
            let snapshot = try await failedFromBluetooth(reason)
            let before = home(snapshot)
            let row = try XCTUnwrap(leftover(in: before.rows + before.fallbacks), "前提：那一行原来在（\(reason)）")
            XCTAssertEqual(row.state, .failed)

            let after = merged(.heard(name: "试驾车"), snapshot)
            XCTAssertNil(leftover(in: after.rows + after.fallbacks), "那一行不再单独出现（\(reason)）")
            let card = try XCTUnwrap(after.card)
            XCTAssertEqual(card.title, "试驾车")
            XCTAssertEqual(card.subtitle, row.subtitle, "写的是刚才那一次没成的那一句（\(reason)）")
            XCTAssertEqual(card.state, .failed)
            XCTAssertEqual(card.action, .retry, "再走一遍蓝牙")
            XCTAssertNotNil(card.footer)
            XCTAssertEqual(
                after.rows.count + after.fallbacks.count, before.rows.count + before.fallbacks.count - 1,
                "只少了那一行，别的不动")
        }
    }

    /// 用户又点了（正在办），或者这一回在蓝牙那一段就没成：那一组说它自己的话，上一次留下的那一行照样不出现。
    func testWhileANewAttemptIsUnderWayOrFailedTheCardSpeaksForItself() async throws {
        let snapshot = try await failedFromBluetooth()
        let working = merged(.working(.asking), snapshot)
        XCTAssertNil(leftover(in: working.rows + working.fallbacks))
        XCTAssertEqual(working.card?.subtitle, chinese.copy.bluetoothAsking)
        XCTAssertEqual(working.card?.action, .stop)

        let failedAgain = merged(.failed(.pairingNotCompleted), snapshot)
        XCTAssertNil(leftover(in: failedAgain.rows + failedAgain.fallbacks))
        XCTAssertEqual(failedAgain.card?.subtitle, chinese.copy.bluetoothPairingFailed, "这一回自己的原因，不是上一次的")
        XCTAssertEqual(failedAgain.card?.footer, chinese.copy.bluetoothPairAgainAdvice)
    }

    // MARK: 网络上找到的那台车机，正经蓝牙向它要热点

    /// 新的连接流程：车机在清单里、名下没存着热点，用户点了它，试投没等来手机
    /// （那一次以「手机没有来连」收场），控制器接着经蓝牙向车机要。蓝牙那一组在办着的时候说的就是这一台：
    /// 它自己那一行（写着刚才没成）不再单独出现，那一组用它的名字。蓝牙也没要到：那一组红着说蓝牙哪一步没成，
    /// 按钮「重试」，另给「填写热点名称和密码」——填的是这一台。
    func testAListedCarBeingAskedOverBluetoothIsShownAsOneGroup() async throws {
        let snapshot = try await failedFromNetwork()
        let before = home(snapshot)
        let failed = try XCTUnwrap(snapshot.failedPeer)
        let own = try XCTUnwrap((before.rows + before.fallbacks).first { $0.id == failed.id })
        XCTAssertNotNil(own.receiver, "前提：没成的那一台还在清单里")

        let working = merged(.working(.asking), snapshot)
        XCTAssertNil((working.rows + working.fallbacks).first { $0.id == own.id }, "它自己那一行不再单独出现")
        let asking = try XCTUnwrap(working.card)
        XCTAssertEqual(asking.title, own.title, "那一组用的是这台车机的名字，不是蓝牙里听到的")
        XCTAssertEqual(asking.subtitle, chinese.copy.bluetoothAsking)
        XCTAssertEqual([asking.state, asking.action == .stop ? .busy : .idle], [.busy, .busy])
        XCTAssertNil(asking.fillsHotspotFor, "办着的时候不给填")
        XCTAssertEqual(
            working.rows.count + working.fallbacks.count, before.rows.count + before.fallbacks.count - 1)

        let gaveUp = merged(.failed(.timedOut), snapshot)
        XCTAssertNil((gaveUp.rows + gaveUp.fallbacks).first { $0.id == own.id })
        let card = try XCTUnwrap(gaveUp.card)
        XCTAssertEqual(card.title, own.title)
        XCTAssertEqual(card.subtitle, chinese.copy.bluetoothFailed)
        XCTAssertEqual(card.state, .failed)
        XCTAssertEqual(card.action, .retry)
        XCTAssertEqual(card.fillsHotspotFor, own.receiver, "填的是这一台")
    }

    /// 没试投、直接经蓝牙要的那一种（手机不在车机的网段上）：车机那一行是没在投的样子，照样并进去。蓝牙那一组
    /// 只是「听到了」、或者不在的时候不并——车机那一行照旧自己说话。
    func testAnIdleListedCarIsFoldedInOnlyWhileBluetoothIsWorkingOrHasFailed() async throws {
        var snapshot = try await failedFromNetwork()
        snapshot.lastEnding = nil
        let before = home(snapshot)
        let rows = before.rows + before.fallbacks
        XCTAssertEqual(rows.count, 1, "前提：清单里就这一台")
        XCTAssertEqual(rows[0].state, .idle)

        let working = merged(.working(.reaching), snapshot)
        XCTAssertTrue((working.rows + working.fallbacks).isEmpty)
        XCTAssertEqual(working.card?.title, rows[0].title)

        for connection in [BluetoothCarConnection?.some(.heard(name: "试驾车")), .some(.none), .none] {
            let after = merged(connection, snapshot)
            XCTAssertEqual(after.rows, before.rows)
            XCTAssertEqual(after.fallbacks, before.fallbacks)
            XCTAssertNil(after.card?.fillsHotspotFor)
        }
    }

    /// 一次只办一台：最前面那一组正经蓝牙向车机要热点的那一段（还没有哪一次投屏），清单里别的车机的「开始投屏」
    /// 灰着——先停那一组，再开始这一台。不灰的话点了别的一台，两头同时在办。那一组只是听到了、没要到停下了的
    /// 时候，别的车机照常点得了。
    func testWhileTheGroupInFrontIsAskingOverBluetoothTheOtherCarsCannotBeStarted() async throws {
        var snapshot = try await failedFromNetwork()
        snapshot.lastEnding = nil
        snapshot.receivers.apply(
            .appeared(
                DiscoveredPeer(
                    id: "192.0.2.21:10930", name: "另一台", sinkID: Self.easyConn, identity: "HU-OTHER")),
            from: Self.easyConn)
        // 名下存没存着热点都不先拦着叫人填的那一种首页：两台的按钮都是「开始投屏」。
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: nil)
        let cars = { (connection: BluetoothCarConnection?) in
            self.chinese.carsAtHome(connection, name: "TestCar-BT", home: home, snapshot: snapshot)
        }
        let idle = cars(nil)
        XCTAssertEqual(idle.rows.count, 2, "前提：清单里两台，认不出蓝牙那一组说的是哪一台，不并")
        XCTAssertEqual(idle.rows.map(\.action), [.start, .start])
        XCTAssertEqual(idle.rows.map(\.canAct), [true, true], "前提：没在办的时候都点得了")

        for step in BluetoothCarConnection.Step.allCases {
            let asking = cars(.working(step))
            XCTAssertEqual(asking.card?.action, .stop, "\(step)")
            XCTAssertEqual(asking.rows.map(\.canAct), [false, false], "\(step)：别的车机的按钮灰着")
            XCTAssertEqual(asking.rows.map(\.action), idle.rows.map(\.action), "\(step)：按钮上的字不换")
            XCTAssertEqual(asking.rows.map(\.subtitle), idle.rows.map(\.subtitle), "\(step)：那一句不换")
        }
        for stopped in [BluetoothCarConnection.failed(.timedOut), .heard(name: "TestCar-BT"), .none] {
            XCTAssertEqual(cars(stopped).rows.map(\.canAct), [true, true], "\(stopped)")
        }
    }

    /// 一次只办一台，「重试」和详情页也算：最前面那一组正经蓝牙向车机要热点时，另一行的「重试」（手填地址那一次
    /// 没成留下的那一行）灰着；点进别的车机的详情，「开始投屏」摆着、灰着；上一次没成的那一次的详情不给「重试」。
    /// 那一组没在办时照常给。
    func testWhileTheGroupInFrontIsAskingRetryAndTheDetailPagesWaitToo() async throws {
        // 手填地址的那一次没成：它不在清单里，那一行的按钮是「重试」（原样再连那个地址）。
        var manual = try await failedFromNetwork()
        manual.receivers = ReceiverList()
        manual.lastEnding?.peer = DiscoveredPeer(
            id: "192.0.2.30:10930", name: "192.0.2.30", sinkID: Self.easyConn)
        let home = chinese.castHome(manual, receiverProtocol: Self.easyConn, savedWiFi: nil)
        let cars = { (connection: BluetoothCarConnection?) in
            self.chinese.carsAtHome(connection, name: "TestCar-BT", home: home, snapshot: manual)
        }
        let retries = { (cars: BluetoothCarHome) in
            (cars.rows + cars.fallbacks).filter {
                if case .retry = $0.action { return true } else { return false }
            }
        }
        XCTAssertEqual(retries(cars(.heard(name: "TestCar-BT"))).map(\.canAct), [true], "前提：那一行是「重试」、点得了")
        XCTAssertEqual(retries(cars(.working(.asking))).map(\.canAct), [false])
        XCTAssertEqual(retries(cars(.failed(.timedOut))).map(\.canAct), [true], "没要到停下了：不拦")

        let failedPage = { (asking: Bool) in
            self.chinese.castDetail(manual, history: nil, bluetoothIsAsking: asking).action
        }
        if case .retry? = failedPage(false) {} else { XCTFail("前提：那一次的详情给「重试」") }
        XCTAssertNil(failedPage(true))

        // 清单里一台没在投的车机的详情。
        var listed = try await failedFromNetwork()
        listed.lastEnding = nil
        let row = try XCTUnwrap(listed.receivers.rows.first)
        let idlePage = { (asking: Bool) in
            self.chinese.castDetail(
                listed, history: nil, receiver: row, savedWiFi: nil, bluetoothIsAsking: asking
            )
        }
        XCTAssertEqual(idlePage(false).action, .start)
        XCTAssertTrue(idlePage(false).canAct)
        XCTAssertEqual(idlePage(true).action, .start, "蓝牙正替别的车机要热点：按钮摆着")
        XCTAssertFalse(idlePage(true).canAct, "……灰着")
        XCTAssertTrue(CastPresentation.isAskingCarOverBluetooth(.working(.reaching)))
        for quietOne in [
            BluetoothCarConnection?.none, .some(.none), .some(.heard(name: nil)), .some(.failed(.timedOut)),
        ] {
            XCTAssertFalse(CastPresentation.isAskingCarOverBluetooth(quietOne))
        }
    }

    /// 蓝牙那一组不在（没再听到车机、组合根没接）：那一行照旧——只有它说得出刚才为什么没成。
    func testWithoutTheBluetoothCardTheLeftoverRowStays() async throws {
        let snapshot = try await failedFromBluetooth()
        for connection in [BluetoothCarConnection?.none, .some(.none)] {
            let after = merged(connection, snapshot)
            XCTAssertNil(after.card)
            XCTAssertNotNil(leftover(in: after.rows + after.fallbacks))
            XCTAssertEqual(after.rows, home(snapshot).rows)
            XCTAssertEqual(after.fallbacks, home(snapshot).fallbacks)
        }
    }

    /// 没成的是网络上找到的车机：和蓝牙那一组不相干——蓝牙那一组照旧是「听到了」，那一台的失败那一行一行不少。
    func testAFailureOfACarFoundOnTheNetworkIsLeftAlone() async throws {
        let snapshot = try await failedFromNetwork()
        let before = home(snapshot)
        let after = merged(.heard(name: "试驾车"), snapshot)
        XCTAssertEqual(after.rows, before.rows)
        XCTAssertEqual(after.fallbacks, before.fallbacks)
        XCTAssertEqual(after.card?.subtitle, chinese.copy.bluetoothHeard)
        XCTAssertEqual(after.card?.action, .start)
        XCTAssertEqual(after.card?.state, .idle)
    }

    /// 没成的是网络上找到的车机，而且它已经不在列表里了（跟着手机掉下了 Wi‑Fi）：它留下的那一行同样没有地址，可它不是
    /// 蓝牙开的那一次——不并。蓝牙里听到的和它对不上是不是同一台。
    /// 只看「那一行没有地址」不看是不是蓝牙开的，这一行就被并进蓝牙那一组了，红。
    func testAFailedCarThatLeftTheNetworkIsNotMergedIntoTheBluetoothCard() async throws {
        var snapshot = try await failedFromNetwork()
        let failed = try XCTUnwrap(snapshot.failedPeer)
        XCTAssertNotEqual(failed.origin, .bluetooth)
        snapshot.receivers = ReceiverList()
        let before = home(snapshot)
        let row = try XCTUnwrap((before.rows + before.fallbacks).first { $0.id == failed.id }, "前提：它留下的那一行还在")
        XCTAssertNil(row.receiver, "前提：它已经不在列表里")
        XCTAssertEqual(row.state, .failed)

        let after = merged(.heard(name: "试驾车"), snapshot)
        XCTAssertEqual(after.rows, before.rows)
        XCTAssertEqual(after.fallbacks, before.fallbacks)
        XCTAssertEqual(after.card?.subtitle, chinese.copy.bluetoothHeard)
        XCTAssertEqual(after.card?.action, .start)
    }

    /// 没有失败过：什么都不改。
    func testNothingChangesWhenNoCastHasFailed() async throws {
        let world = try await DemoWorld.freeze(at: .firstLaunch)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        let before = home(snapshot)
        let after = merged(.heard(name: "试驾车"), snapshot)
        XCTAssertEqual(after.rows, before.rows)
        XCTAssertEqual(after.fallbacks, before.fallbacks)
        XCTAssertEqual(
            after.card,
            chinese.bluetoothCar(.heard(name: "试驾车"), name: "试驾车", home: before, snapshot: snapshot)
        )
    }

    // MARK: 上次用的那一台没找到，也留着它那一组（`carsAtHome`）

    private static let onTheCarsNetwork = LocalAddress(
        interfaceName: "en0", address: "192.168.43.65", prefixLength: 24)
    private static let atHome = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
    private static let hotspot = LocalAddress(
        interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
    private static let lastCar = RememberedReceiver(
        sinkID: easyConn.raw, identity: "HU-CAR", name: "试驾车 中控")
    /// 上次那一台名下那几样设置的键。
    private static let lastCarKey = ReceiverInterfaceSize.key(sinkID: easyConn.raw, identity: "HU-CAR")

    /// 清单空着、没在投、没有刚才没成的；上次用的是一台亿连车机，记着它上次出画面时的端点。
    private func lastCarNotFound(phone: [LocalAddress]) async throws -> CastSnapshot {
        var snapshot = try await failedFromNetwork()
        snapshot.receivers = ReceiverList()
        snapshot.lastEnding = nil
        snapshot.lastReceiver = Self.lastCar
        snapshot.lastReceiverEndpoint = "192.168.43.1:10930"
        snapshot.localAddresses = phone
        XCTAssertTrue(home(snapshot).searching, "前提：首页此刻是「正在搜索车机」")
        return snapshot
    }

    private func cars(_ connection: BluetoothCarConnection?, _ snapshot: CastSnapshot) -> BluetoothCarHome {
        chinese.carsAtHome(connection, name: "TestCar-BT", home: home(snapshot), snapshot: snapshot)
    }

    /// 组合根接了蓝牙、这会儿什么都没听到（`BluetoothCarConnection.none`；单写 `.none` 会被读成「没接」的 nil）。
    private let quiet: BluetoothCarConnection? = .some(.none)

    /// 手机不在它的网络上：只有名字、「上次连接」和一个「开始投屏」，没有页脚——不写怎么连、不叫人自己去连热点；
    /// 不另画「正在搜索车机」。蓝牙听没听到车机都是这一组（同一个按钮，存着热点的不用先绕蓝牙）。没记过端点的算不在。
    /// 名字那一行点进这一台的详情（不用先开始投屏）。
    func testTheLastCarNotFoundAndThePhoneAwayFromItOffersToJoinItsHotspotAndCast() async throws {
        let copy = chinese.copy
        XCTAssertEqual(copy.lastUsed, "上次连接")
        var unknown = try await lastCarNotFound(phone: [Self.onTheCarsNetwork])
        unknown.lastReceiverEndpoint = nil
        let away = try await lastCarNotFound(phone: [Self.atHome])
        let cellular = try await lastCarNotFound(phone: [])
        let connections: [BluetoothCarConnection] = [
            .none, .notHeard(stillListening: true), .notHeard(stillListening: false),
            .heard(name: "TestCar-BT"),
        ]
        for snapshot in [away, cellular, unknown] {
            for connection in connections {
                let home = cars(connection, snapshot)
                let card = try XCTUnwrap(home.card, "\(connection)")
                XCTAssertEqual(card.title, "试驾车 中控", "上次那一台的名字，不是蓝牙里听到的")
                XCTAssertEqual(card.subtitle, copy.lastUsed, "那一句不提热点")
                XCTAssertEqual(card.state, .idle)
                XCTAssertEqual(card.action, .joinAndCast)
                XCTAssertTrue(card.canAct)
                XCTAssertNil(card.footer, "只留一个按钮，下面不再说另一条路")
                XCTAssertNil(card.fillsHotspotFor)
                XCTAssertNil(card.detailRowID)
                XCTAssertEqual(card.detailCarKey, Self.lastCarKey, "名字那一行进这一台的详情")
                XCTAssertFalse(home.searching, "这一组在的时候不另画「正在搜索车机」")
                XCTAssertTrue((home.rows + home.fallbacks).isEmpty)
            }
        }
    }

    private func cars(
        _ connection: BluetoothCarConnection?, _ snapshot: CastSnapshot, saved: [String: CarWiFiSummary]?
    ) -> BluetoothCarHome {
        chinese.carsAtHome(
            connection, name: "TestCar-BT", home: home(snapshot), snapshot: snapshot, savedWiFi: saved)
    }

    /// 「填写热点名称和密码」只在那台车机名下没存着热点时给：存着的那一份多半是对的，没连成多半是车机那一头的
    /// 事，这时推这个按钮等于说「热点填错了」。三处都一样——清单里的车机经蓝牙没要到、上次用的那一台经蓝牙没
    /// 要到、带着热点去连没连成。名下没存的、存的是别的车机的、还不知道存没存的照给；那一句、「重试」、页脚、
    /// 点进哪里都不变。
    func testFillingInTheHotspotIsOnlyOfferedForACarWithNoneOnRecord() async throws {
        let listed = try await failedFromNetwork()
        let asked = try await lastCarNotFound(phone: [Self.atHome])
        var joined = try await failedFromBluetooth(.wifiCredentialsFailed)
        joined.lastReceiver = Self.lastCar
        joined.lastReceiverEndpoint = "192.168.43.1:10930"
        joined.localAddresses = [Self.atHome]
        let onRecord = CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true)
        let places: [(String, BluetoothCarConnection, CastSnapshot)] = [
            ("清单里的车机经蓝牙没要到", .failed(.timedOut), listed),
            ("上次用的那一台经蓝牙没要到", .failed(.timedOut), asked),
            ("带着热点去连没连成", BluetoothCarConnection.none, joined),
        ]
        var keys: Set<String> = []
        for (what, connection, snapshot) in places {
            let unknown = cars(connection, snapshot)
            let before = try XCTUnwrap(unknown.card, what)
            let offered = try XCTUnwrap(before.fillsHotspotFor, "前提：\(what)，原来给这个按钮")
            let key = CastPresentation.wifiKey(for: offered.peer)
            keys.insert(key)
            XCTAssertEqual(cars(connection, snapshot, saved: [:]), unknown, "\(what)：名下没存，照给")
            XCTAssertEqual(
                cars(connection, snapshot, saved: ["easyconn.reverse|HU-OTHER": onRecord]), unknown,
                "\(what)：存的是别的车机的，照给")
            // 只存了名称、没存密码的不算存着（控制器照「没存」办，每次点了都去蓝牙要）：手填是出路，照给。
            XCTAssertEqual(
                cars(
                    connection, snapshot,
                    saved: [key: CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: false)]),
                unknown, "\(what)：只存了名称，照给")

            let kept = cars(connection, snapshot, saved: [key: onRecord])
            let after = try XCTUnwrap(kept.card, what)
            XCTAssertNil(after.fillsHotspotFor, "\(what)：名下存着，不给")
            XCTAssertEqual(after.title, before.title)
            XCTAssertEqual(after.subtitle, before.subtitle)
            XCTAssertEqual(after.state, before.state)
            XCTAssertEqual(after.action, before.action, "\(what)：「重试」照旧")
            XCTAssertEqual(after.footer, before.footer)
            XCTAssertEqual(after.detailRowID, before.detailRowID)
            XCTAssertEqual(after.detailCarKey, before.detailCarKey)
            XCTAssertEqual(after.canAct, before.canAct)
            XCTAssertEqual(kept.rows, unknown.rows)
            XCTAssertEqual(kept.fallbacks, unknown.fallbacks)
            XCTAssertEqual(kept.searching, unknown.searching)
            XCTAssertEqual(kept.notice, unknown.notice)
            XCTAssertEqual(kept.scan, unknown.scan)
        }
        XCTAssertTrue(keys.contains(Self.lastCarKey), "前提：有一处问的是上次用的那一台")
        XCTAssertGreaterThan(keys.count, 1, "前提：也有一处问的是清单里的另一台")
    }

    /// 没连成之后总有地方看、改这台车机的热点，三种起法都走得到那一行「车机热点」：
    /// - 清单里的车机经蓝牙没要到：那一组的名字那一行点进这台车机的详情（办着的时候不给进）；
    /// - 上次用的那一台经蓝牙没要到：点进车机那一页；
    /// - 带着热点去连没连成（没成的是蓝牙那一组暂定的那一台，它名下什么都不记）：点进去是那一次的详情，那一页
    ///   「车载界面」那一组说的是它背后的那一台——上次用的那一台；「未找到车机」的那一次也一样。
    /// 每一处那一行都是那台车机自己的键、点得进去，存着的显示存着的名称；用过的车机没存着的写「未保存（手机自行连接）」。
    func testAfterAFailureThereIsAlwaysAWayToTheCarsHotspot() async throws {
        let onRecord = CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true)
        func hotspotRow(of row: ReceiverRow, in snapshot: CastSnapshot, saved: [String: CarWiFiSummary])
            throws -> WiFiRow
        {
            var inCar = snapshot
            if inCar.selectedSource?.isInCarInterface != true {
                inCar.selectedSource = inCar.sources.first { $0.isInCarInterface }
            }
            return try XCTUnwrap(chinese.receiverWiFi(of: row.peer, in: inCar, savedWiFi: saved))
        }

        // 清单里的车机经蓝牙没要到。
        let listed = try await failedFromNetwork()
        let failed = try XCTUnwrap(listed.failedPeer)
        let own = try XCTUnwrap(listed.receivers.rows.first { $0.peer.id == failed.id }, "前提：它在清单里")
        XCTAssertEqual(cars(.failed(.timedOut), listed).card?.detailRowID, own.peer.id, "点进这台车机的详情")
        XCTAssertNil(cars(.working(.asking), listed).card?.detailRowID, "办着的时候不给进")
        XCTAssertEqual(chinese.settingsCar(about: own, in: listed), own, "那一页说的就是点进来的那一台")
        let ownKey = CastPresentation.wifiKey(for: own.peer)
        let ownRow = try hotspotRow(of: own, in: listed, saved: [ownKey: onRecord])
        XCTAssertEqual(ownRow.receiverKey, ownKey)
        XCTAssertEqual(ownRow.value, "Car-AP-AB12")
        XCTAssertTrue(ownRow.isEditable)

        // 上次用的那一台经蓝牙没要到。
        let away = try await lastCarNotFound(phone: [Self.atHome])
        XCTAssertEqual(cars(.failed(.timedOut), away).card?.detailCarKey, Self.lastCarKey, "点进车机那一页")
        let lastCar = try XCTUnwrap(chinese.carDetails(forKey: Self.lastCarKey, in: away)).row
        let unset = try hotspotRow(of: lastCar, in: away, saved: [:])
        XCTAssertEqual(unset.receiverKey, Self.lastCarKey)
        XCTAssertEqual(
            unset.value, chinese.copy.wifiNotSavedPhoneJoins, "用过的车机没存着的：照实说没存、手机自己会连")
        XCTAssertTrue(unset.isEditable)

        // 带着热点去连没连成、说了「未找到车机」：没成的是暂定的那一台，那一页「车载界面」那一组说的是上次用的那一台。
        for reason in [CastFailure.Reason.wifiCredentialsFailed, .carNotFound] {
            var joined = try await failedFromBluetooth(reason)
            joined.lastReceiver = Self.lastCar
            joined.lastReceiverEndpoint = "192.168.43.1:10930"
            joined.localAddresses = [Self.atHome]
            let leftover = try XCTUnwrap(joined.failedPeer)
            XCTAssertNil(leftover.identity, "前提：没成的是暂定的那一台")
            XCTAssertEqual(cars(quiet, joined).card?.detailRowID, leftover.id, "点进去是那一次的详情（\(reason)）")
            XCTAssertNil(joined.receivers.rows.first { $0.peer.id == leftover.id }, "前提：它不在清单里")
            let behind = try XCTUnwrap(chinese.settingsCar(about: nil, in: joined), "\(reason)")
            XCTAssertEqual(CastPresentation.wifiKey(for: behind.peer), Self.lastCarKey)
            XCTAssertEqual(behind.peer.name, Self.lastCar.name)
            let row = try hotspotRow(of: behind, in: joined, saved: [Self.lastCarKey: onRecord])
            XCTAssertEqual(row.receiverKey, Self.lastCarKey, "改的是上次用的那一台名下的（\(reason)）")
            XCTAssertEqual(row.value, "Car-AP-AB12")
            XCTAssertTrue(row.isEditable, "点得进去改")

            // 认不出背后是哪一台的：没有上次用的、上次用的是另一种协议——那一页照旧说那一次自己的。
            var nobody = joined
            nobody.lastReceiver = nil
            XCTAssertNil(chinese.settingsCar(about: nil, in: nobody))
            var another = joined
            another.lastReceiver = RememberedReceiver(sinkID: "carlife", identity: "CL-1", name: "另一台")
            XCTAssertNil(chinese.settingsCar(about: nil, in: another))
        }
        // 没成的是另一台认得出的车机（不是上次用的那一台）、是没有身份的另一种来历（扫描找到的）：不算到上次
        // 用的那一台名下，那一页照旧说那一次自己的。
        var other = listed
        other.lastReceiver = Self.lastCar
        XCTAssertNotEqual(CastPresentation.wifiKey(for: failed), Self.lastCarKey, "前提：没成的不是上次用的那一台")
        XCTAssertNil(chinese.settingsCar(about: nil, in: other))
        var byAddress = try await failedFromBluetooth(.wifiCredentialsFailed)
        byAddress.lastReceiver = Self.lastCar
        byAddress.lastEnding?.peer = DiscoveredPeer(
            id: "192.168.43.9:10930", name: "扫描找到的", sinkID: Self.easyConn, origin: .probed)
        XCTAssertNil(byAddress.failedPeer?.identity)
        XCTAssertNil(chinese.settingsCar(about: nil, in: byAddress))
        // 没成的就是上次用的那一台（在网络上认出来过）：说的还是它。
        var itself = listed
        itself.lastReceiver = RememberedReceiver(
            sinkID: failed.sinkID.raw, identity: try XCTUnwrap(failed.identity), name: failed.name)
        let same = try XCTUnwrap(chinese.settingsCar(about: nil, in: itself))
        XCTAssertEqual(CastPresentation.wifiKey(for: same.peer), CastPresentation.wifiKey(for: failed))
        // 正投着（暂定的那一台还没认出来）的时候不换：那一页说的是这一次投屏。
        var casting = try await failedFromBluetooth(.wifiCredentialsFailed)
        casting.lastReceiver = Self.lastCar
        casting.session = await (try await DemoWorld.freeze(at: .casting)).controller.snapshot.session
        XCTAssertNotNil(casting.session)
        XCTAssertNil(chinese.settingsCar(about: nil, in: casting))
    }

    /// 一台车机都没记过（刚全清过）、头一趟经蓝牙开的投屏在认出车机之前没成：这一次归不到哪一台记着的车机名下。
    /// 哪里都不让人往没有身份的那一把键里填热点——填了这台车也用不上（它下次还是经蓝牙向车机要）：
    /// - 首页那一组（蓝牙那一组在不在、它是听到着 / 没要到都一样）不给「填写热点名称和密码」，留下的那一行也不是
    ///   「设置车机热点」；
    /// - 点进那一次的详情：页顶不给改热点的按钮，「车载界面」那一组没有「车机热点」一行（屏幕 DPI 那一行照旧）。
    func testAFailureThatBelongsToNoKnownCarNeverOffersToFillInAHotspot() async throws {
        for reason in [CastFailure.Reason.wifiCredentialsFailed, .phoneDidNotConnect, .receiverUnreachable] {
            var snapshot = try await failedFromBluetooth(reason)
            snapshot.lastReceiver = nil
            snapshot.lastReceiverEndpoint = nil
            snapshot.localAddresses = [Self.atHome]
            let failed = try XCTUnwrap(snapshot.failedPeer)
            XCTAssertEqual(failed.origin, .bluetooth)
            XCTAssertNil(failed.identity, "前提：没成的是暂定的那一台")

            // 首页。
            let connections: [BluetoothCarConnection] = [
                .none, .notHeard(stillListening: true), .heard(name: "试驾车"), .failed(.timedOut),
                .failed(.bluetoothUnavailable),
            ]
            for connection in connections {
                for saved in [[String: CarWiFiSummary]?.none, .some([:])] {
                    let home = cars(connection, snapshot, saved: saved)
                    XCTAssertNil(home.card?.fillsHotspotFor, "\(reason)（\(connection)）")
                    for row in home.rows + home.fallbacks {
                        XCTAssertNotEqual(row.action, .setWiFi, "\(reason)（\(connection)）")
                    }
                }
            }

            // 那一次的详情。
            XCTAssertNil(chinese.settingsCar(about: nil, in: snapshot), "归不到哪一台名下（\(reason)）")
            for saved in [[String: CarWiFiSummary]?.none, .some([:])] {
                let detail = chinese.castDetail(snapshot, history: nil, savedWiFi: saved)
                XCTAssertEqual(detail.state, .failed)
                XCTAssertFalse(detail.offersWiFiSettings, "页顶不给改热点（\(reason)）")
                XCTAssertNotEqual(detail.action, .setWiFi, "\(reason)")
            }
            var inCar = snapshot
            if inCar.selectedSource?.isInCarInterface != true {
                inCar.selectedSource = inCar.sources.first { $0.isInCarInterface }
            }
            XCTAssertNil(
                chinese.receiverWiFi(of: failed, in: inCar, savedWiFi: [:]), "没有「车机热点」一行（\(reason)）")
            XCTAssertNotNil(
                chinese.screenDPI(about: nil, in: inCar), "屏幕 DPI 那一行照旧（\(reason)）")
        }
    }

    private func cars(
        _ connection: BluetoothCarConnection?, _ snapshot: CastSnapshot, bluetooth: BluetoothAvailability?
    ) -> BluetoothCarHome {
        chinese.carsAtHome(
            connection, name: "TestCar-BT", home: home(snapshot), snapshot: snapshot, bluetooth: bluetooth)
    }

    /// 手机的蓝牙关着 / 没允许这个 App 用：蓝牙这条找车机的路断着，首页三处各说一句——上次用的那一台没找到的
    /// 那一组（「上次连接 · 蓝牙已关闭」）、清单空着又没有上次那一台时「正在搜索车机」那一行、没找到车机没连成
    /// 之后那一句（括号里带原因）。都在 17 个字以内。首页只说这一句、不摆按钮（没允许时去系统设置的入口在车机
    /// 那一页和「设置」页）；蓝牙能用、还不知道（没问过许可）的时候和原来一字不差。
    func testWithBluetoothOffOrNotAllowedTheHomeSaysSoInThreePlaces() async throws {
        let words: [(BluetoothAvailability, String)] = [(.off, "蓝牙已关闭"), (.notAllowed, "未允许使用蓝牙")]
        // ① 上次用的那一台没找到、手机不在它的网络上。
        let away = try await lastCarNotFound(phone: [Self.atHome])
        // ② 清单空着、没有上次用的那一台。
        var nothing = try await lastCarNotFound(phone: [Self.atHome])
        nothing.lastReceiver = nil
        nothing.lastReceiverEndpoint = nil
        XCTAssertNil(cars(quiet, nothing).card, "前提：没有哪一组在替谁说话")
        XCTAssertTrue(cars(quiet, nothing).searching, "前提：画着「正在搜索车机」")
        // ③ 没找到车机没连成之后。
        var missing = try await failedFromBluetooth(.carNotFound)
        missing.lastReceiver = Self.lastCar
        missing.lastReceiverEndpoint = "192.168.43.1:10930"
        missing.localAddresses = [Self.atHome]

        /// 那一组只换了名字下面那一句：按钮、页脚、点进哪一台的详情、给不给填热点都照旧。
        func onlyTheLineDiffers(_ said: BluetoothCarCard?, from plain: BluetoothCarCard?) throws {
            let (said, plain) = (try XCTUnwrap(said), try XCTUnwrap(plain))
            XCTAssertNotEqual(said.subtitle, plain.subtitle)
            XCTAssertEqual(said.title, plain.title)
            XCTAssertEqual(said.state, plain.state)
            XCTAssertEqual(said.action, plain.action)
            XCTAssertEqual(said.footer, plain.footer)
            XCTAssertEqual(said.detailRowID, plain.detailRowID)
            XCTAssertEqual(said.fillsHotspotFor, plain.fillsHotspotFor)
            XCTAssertEqual(said.canAct, plain.canAct)
            XCTAssertEqual(said.detailCarKey, plain.detailCarKey)
        }
        XCTAssertNotNil(cars(quiet, away).card?.detailCarKey, "前提：这一组点得进那一台的详情")
        XCTAssertNotNil(cars(quiet, missing).card?.footer, "前提：这一组有页脚")
        XCTAssertNotNil(cars(quiet, missing).card?.detailRowID, "前提：这一组点得进那一次的详情")

        for (bluetooth, word) in words {
            let first = cars(quiet, away, bluetooth: bluetooth)
            XCTAssertEqual(first.card?.subtitle, "上次连接 · \(word)")
            XCTAssertEqual(first.card?.action, .joinAndCast, "按钮照旧")
            try onlyTheLineDiffers(first.card, from: cars(quiet, away).card)
            XCTAssertNil(first.searchingLine)
            // 连接器手里还留着先前听到的那一台（蓝牙是之后才关的）：摆的还是上次用的那一台这一组，照样说。
            let stale = cars(.heard(name: "试驾车"), away, bluetooth: bluetooth)
            XCTAssertEqual(stale.card?.subtitle, "上次连接 · \(word)")

            let second = cars(quiet, nothing, bluetooth: bluetooth)
            XCTAssertNil(second.card)
            XCTAssertTrue(second.searching)
            XCTAssertEqual(second.searchingLine, "正在搜索车机（\(word)）")

            let third = cars(quiet, missing, bluetooth: bluetooth)
            XCTAssertEqual(third.card?.subtitle, "未找到车机（\(word)）")
            XCTAssertEqual(third.card?.action, .retryJoin)
            XCTAssertNil(third.card?.fillsHotspotFor)
            try onlyTheLineDiffers(third.card, from: cars(quiet, missing).card)

            for line in [first.card?.subtitle, second.searchingLine, third.card?.subtitle] {
                XCTAssertLessThanOrEqual(line?.count ?? 99, 17, line ?? "")
            }
        }
        XCTAssertEqual(
            english.carsAtHome(
                quiet, home: english.castHome(away, receiverProtocol: Self.easyConn, savedWiFi: [:]),
                snapshot: away, bluetooth: .off
            ).card?.subtitle,
            "Last connected · Bluetooth is off")
        XCTAssertEqual(
            english.carsAtHome(
                quiet, home: english.castHome(nothing, receiverProtocol: Self.easyConn, savedWiFi: [:]),
                snapshot: nothing, bluetooth: .notAllowed
            ).searchingLine,
            "Searching for cars (Bluetooth not allowed)")

        // 蓝牙能用、还不知道：和原来一字不差。
        for snapshot in [away, nothing, missing] {
            for bluetooth in [BluetoothAvailability?.some(.usable), nil] {
                XCTAssertEqual(cars(quiet, snapshot, bluetooth: bluetooth), cars(quiet, snapshot))
            }
        }
    }

    /// 真的连接器此刻说的两样（连到哪一步、蓝牙用不用得了），订着的人最新拿到的。
    private final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var connection: BluetoothCarConnection?
        private var availability: BluetoothAvailability?
        private var tasks: [Task<Void, Never>] = []

        init(_ connector: BluetoothCarConnector) {
            tasks = [
                Task { [weak self] in
                    for await now in connector.connections() {
                        self?.lock.withLock { self?.connection = now }
                    }
                },
                Task { [weak self] in
                    for await now in connector.availabilities() {
                        self?.lock.withLock { self?.availability = now }
                    }
                },
            ]
        }

        deinit { tasks.forEach { $0.cancel() } }

        var now: (connection: BluetoothCarConnection?, bluetooth: BluetoothAvailability?) {
            lock.withLock { (connection, availability) }
        }
    }

    /// 蓝牙里听到过车机之后蓝牙被关掉 / 不许用了，拿真的连接器走一遍：「蓝牙听到车机」那一组收掉，首页回到带
    /// 「蓝牙已关闭」/「未允许使用蓝牙」的那一句（有上次用的那一台是它那一组，没有是「正在搜索车机」那一行），
    /// 不留着一台点了也连不上的车机。蓝牙开回来、又听到了，那一组再出来、那一句撤掉。
    func testAfterBluetoothGoesOffTheHeardCarIsGoneAndTheHomeSaysWhy() async throws {
        let away = try await lastCarNotFound(phone: [Self.atHome])
        var nothing = away
        nothing.lastReceiver = nil
        nothing.lastReceiverEndpoint = nil
        let words: [(BluetoothAvailability, String)] = [(.off, "蓝牙已关闭"), (.notAllowed, "未允许使用蓝牙")]
        for (unusable, word) in words {
            let connector = BluetoothCarConnector(
                makeScript: { _ in nil }, openLink: { _, _ in nil }, cast: { _, _ in .notTaken },
                stopCast: {}, notes: RecordingNotes(), clock: VirtualClock())
            let said = Said(connector)
            func home(_ snapshot: CastSnapshot) -> BluetoothCarHome {
                let now = said.now
                return chinese.carsAtHome(
                    now.connection, name: "TestCar-BT", home: self.home(snapshot), snapshot: snapshot,
                    bluetooth: now.bluetooth)
            }
            connector.bluetoothIs(.usable)
            connector.heard(name: "TestCar-BT")
            try await waitUntil("听到了") {
                said.now.connection == .heard(name: "TestCar-BT") && said.now.bluetooth == .usable
            }
            XCTAssertEqual(home(nothing).card?.action, .start, "前提：摆着「蓝牙听到车机」那一组")
            XCTAssertNil(home(nothing).searchingLine)

            connector.bluetoothIs(unusable)
            try await waitUntil("蓝牙用不了了（\(unusable)）") {
                said.now.connection == BluetoothCarConnection.none && said.now.bluetooth == unusable
            }
            XCTAssertNil(home(nothing).card, "那一组收掉了")
            XCTAssertEqual(home(nothing).searchingLine, "正在搜索车机（\(word)）")
            XCTAssertEqual(home(away).card?.subtitle, "上次连接 · \(word)")
            XCTAssertEqual(home(away).card?.action, .joinAndCast)

            connector.bluetoothIs(.usable)
            connector.heard(name: "TestCar-BT")
            try await waitUntil("开回来，又听到了") {
                said.now.connection == .heard(name: "TestCar-BT") && said.now.bluetooth == .usable
            }
            XCTAssertEqual(home(nothing).card?.action, .start, "那一组再出来")
            XCTAssertNil(home(nothing).searchingLine, "那一句撤掉")
        }
    }

    /// 第四处，点了之后：经蓝牙向车机要热点、因为手机的蓝牙用不了而没要到。那一组的那一句接着说原因
    /// （「未获取车机热点（蓝牙已关闭）」，17 个字以内），页脚先说把蓝牙弄好再试；「重试」「填写热点名称和密码」
    /// 照旧。上次用的那一台、清单里的车机、一台都没用过的，三种起法都一样。
    /// 不是因为蓝牙用不了才没要到的（到点了之类）、不知道蓝牙用不用得了的：照原来那一句。
    func testAnAskThatFailedBecauseBluetoothIsUnusableKeepsSayingSo() async throws {
        let copy = chinese.copy
        let away = try await lastCarNotFound(phone: [Self.atHome])
        var nothing = away
        nothing.lastReceiver = nil
        nothing.lastReceiverEndpoint = nil
        let listed = try await failedFromNetwork()
        let unusable = BluetoothCarConnection.failed(.bluetoothUnavailable)
        let words: [(BluetoothAvailability, String, String)] = [
            (.off, "未获取车机热点（蓝牙已关闭）", copy.bluetoothOffAdvice),
            (.notAllowed, "未获取车机热点（未允许使用蓝牙）", copy.bluetoothNotAllowedAdvice),
        ]
        for (what, snapshot) in [("上次用的那一台", away), ("清单里的车机", listed), ("一台都没用过", nothing)] {
            let plain = try XCTUnwrap(cars(unusable, snapshot).card, what)
            XCTAssertEqual(plain.subtitle, "未能通过蓝牙获取车机热点", "前提（\(what)）")
            for (bluetooth, line, footer) in words {
                let said = cars(unusable, snapshot, bluetooth: bluetooth)
                let card = try XCTUnwrap(said.card, what)
                XCTAssertEqual(card.subtitle, line, what)
                XCTAssertLessThanOrEqual(line.count, 17)
                XCTAssertEqual(card.footer, footer, what)
                XCTAssertNotEqual(card.footer, plain.footer)
                XCTAssertNil(said.searchingLine, "一屏只说一处（\(what)）")
                // 按钮、名字、点进哪里照旧。
                XCTAssertEqual(card.title, plain.title)
                XCTAssertEqual(card.state, plain.state)
                XCTAssertEqual(card.action, plain.action)
                XCTAssertEqual(card.fillsHotspotFor, plain.fillsHotspotFor)
                XCTAssertEqual(card.detailRowID, plain.detailRowID)
                XCTAssertEqual(card.detailCarKey, plain.detailCarKey)
                XCTAssertEqual(card.canAct, plain.canAct)
            }
            // 不知道蓝牙用不用得了、蓝牙能用：照原来那一句。
            for bluetooth in [BluetoothAvailability?.some(.usable), nil] {
                XCTAssertEqual(cars(unusable, snapshot, bluetooth: bluetooth), cars(unusable, snapshot), what)
            }
            // 没要到不是因为蓝牙用不了：蓝牙这时关着也照原来那一句。
            for other in [BluetoothCarConnection.failed(.timedOut), .failed(.carNotHeard)] {
                XCTAssertEqual(
                    cars(other, snapshot, bluetooth: .off).card, cars(other, snapshot).card,
                    "\(what)（\(other)）")
            }
        }
        XCTAssertNotNil(cars(unusable, away, bluetooth: .off).card?.fillsHotspotFor, "前提：「填写热点」留着")
        // 一台都没用过、那一回没成不是因为蓝牙：那一组和「正在搜索车机」同时在屏上，说的是下面那一行。
        let both = cars(.failed(.timedOut), nothing, bluetooth: .notAllowed)
        XCTAssertEqual(both.card, cars(.failed(.timedOut), nothing).card, "那一组不动")
        XCTAssertEqual(both.searchingLine, "正在搜索车机（未允许使用蓝牙）")
        XCTAssertEqual(
            english.carsAtHome(
                unusable, home: english.castHome(away, receiverProtocol: Self.easyConn, savedWiFi: [:]),
                snapshot: away, bluetooth: .notAllowed
            ).card?.subtitle,
            "Couldn’t get its hotspot (Bluetooth not allowed)")
        for footer in [copy.bluetoothOffAdvice, copy.bluetoothNotAllowedAdvice] {
            XCTAssertTrue(footer.contains("蓝牙"), footer)
            XCTAssertTrue(footer.hasSuffix("也可在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。"), footer)
        }
        XCTAssertNotEqual(copy.bluetoothOffAdvice, copy.bluetoothNotAllowedAdvice)
        XCTAssertEqual(copy.bluetoothOffAdvice.components(separatedBy: "。").first, "请打开手机蓝牙后重试")
        XCTAssertEqual(
            copy.bluetoothNotAllowedAdvice.components(separatedBy: "。").first, "请允许 CastLink 使用蓝牙后重试")
        XCTAssertEqual(
            english.copy.bluetoothOffAdvice,
            "Turn on the phone’s Bluetooth, then try again. "
                + "Or join the car’s hotspot in the phone’s Settings › Wi‑Fi; the car then shows up here.")
        XCTAssertEqual(
            english.copy.bluetoothNotAllowedAdvice,
            "Allow CastLink to use Bluetooth, then try again. "
                + "Or join the car’s hotspot in the phone’s Settings › Wi‑Fi; the car then shows up here.")
    }

    /// 没允许这个 App 用蓝牙时去系统设置的入口不在首页（首页只说那一句）：车机那一页的页顶、「设置」页最上面
    /// 各摆一行「蓝牙  未允许使用」。选的是蓝牙帮得上的那一种协议才给；蓝牙关着的不给（系统开关，App 跳不过
    /// 去）；能用、还不知道的不给。
    func testTheWayToSettingsWhenBluetoothIsNotAllowedIsARowOffTheHome() async throws {
        let snapshot = try await lastCarNotFound(phone: [Self.atHome])
        XCTAssertEqual(
            chinese.bluetoothPermissionRow(.notAllowed, in: snapshot),
            BluetoothPermissionRow(title: "蓝牙", value: "未允许使用"))
        XCTAssertEqual(
            english.bluetoothPermissionRow(.notAllowed, in: snapshot),
            BluetoothPermissionRow(title: "Bluetooth", value: "Not Allowed"))
        for bluetooth in [BluetoothAvailability?.some(.off), .some(.usable), nil] {
            XCTAssertNil(
                chinese.bluetoothPermissionRow(bluetooth, in: snapshot), "\(String(describing: bluetooth))")
        }
        for other in [SinkID("carlife"), SinkID("browser.receiver")] {
            var elsewhere = snapshot
            elsewhere.selectedReceiverProtocol = other
            XCTAssertNil(chinese.bluetoothPermissionRow(.notAllowed, in: elsewhere), "\(other)")
        }
        var unselected = snapshot
        unselected.selectedReceiverProtocol = nil
        XCTAssertNil(chinese.bluetoothPermissionRow(.notAllowed, in: unselected))
    }

    /// 选的是蓝牙帮不上的那一种车机协议（它自己广播着找，另有一组「自动搜索车机」）：蓝牙关着碍不着找车机，
    /// 「正在搜索车机」那一行照平常说——哪怕先前选着蓝牙帮得上的那一种时知道了蓝牙关着。
    func testBluetoothBeingOffIsNotMentionedUnderAProtocolBluetoothDoesNotHelp() async throws {
        let other = SinkID("carlife")
        var snapshot = try await lastCarNotFound(phone: [Self.atHome])
        snapshot.lastReceiver = nil
        snapshot.lastReceiverEndpoint = nil
        snapshot.selectedReceiverProtocol = other
        var list = ReceiverList()
        list.apply(
            .appeared(
                DiscoveredPeer(
                    id: CastPresentation.carLifeAutoPeerID, name: "CarLife（自动查找车机）", sinkID: other)),
            from: other)
        snapshot.receivers = list
        let home = chinese.castHome(snapshot, receiverProtocol: other, savedWiFi: [:])
        XCTAssertEqual(home.mode, .cars, "前提：还是找车机的那一类协议")
        XCTAssertEqual(home.fallbacks.count, 1, "前提：下面摆着「自动搜索车机」那一行")
        XCTAssertEqual(home.rows, [], "前提：清单空着")
        let plain = chinese.carsAtHome(quiet, home: home, snapshot: snapshot)
        XCTAssertTrue(plain.searching, "前提：画着「正在搜索车机」")
        for bluetooth in [BluetoothAvailability.off, .notAllowed] {
            let said = chinese.carsAtHome(quiet, home: home, snapshot: snapshot, bluetooth: bluetooth)
            XCTAssertEqual(said, plain, "\(bluetooth)")
            XCTAssertNil(said.searchingLine)
        }
    }

    /// 蓝牙关着 / 没允许也不说的时候：手机已经在车机的网络上（这时找车机靠网络）、正在连或正在投、清单里已经有
    /// 车机、选的是车机浏览器那一种协议、没连成的原因不是没找到车机（那一句说的是别的事）。这几种时候和不知道
    /// 蓝牙用不用得了时一字不差。
    func testWhenBluetoothBeingOffIsNotMentioned() async throws {
        var otherwise = try await failedFromBluetooth(.receiverUnreachable)
        otherwise.lastReceiver = Self.lastCar
        otherwise.lastReceiverEndpoint = "192.168.43.1:10930"
        otherwise.localAddresses = [Self.atHome]
        XCTAssertEqual(cars(quiet, otherwise).card?.action, .retryJoin, "前提：摆的是没连成的那一组")
        let onItsNetwork = try await lastCarNotFound(phone: [Self.onTheCarsNetwork])
        var casting = await (try await DemoWorld.freeze(at: .casting)).controller.snapshot
        casting.selectedReceiverProtocol = Self.easyConn
        XCTAssertNotNil(casting.session, "前提：正在投")
        let listed = try await failedFromNetwork()
        XCTAssertFalse(listed.receivers.rows.isEmpty, "前提：清单里有车机")
        for bluetooth in [BluetoothAvailability.off, .notAllowed] {
            for (what, snapshot) in [
                ("手机在车机的网络上", onItsNetwork), ("正在投", casting), ("清单里有车机", listed),
                ("没连成的原因不是没找到车机", otherwise),
            ] {
                let said = cars(quiet, snapshot, bluetooth: bluetooth)
                XCTAssertEqual(said, cars(quiet, snapshot), "\(what)：不说（\(bluetooth)）")
                XCTAssertNil(said.searchingLine, what)
            }
            // 选的是车机浏览器那一种：不找车机。
            let away = try await lastCarNotFound(phone: [Self.atHome])
            let web = chinese.castHome(away, receiverProtocol: SinkID("browser.receiver"), savedWiFi: [:])
            let browser = chinese.carsAtHome(quiet, home: web, snapshot: away, bluetooth: bluetooth)
            XCTAssertEqual(browser, chinese.carsAtHome(quiet, home: web, snapshot: away))
        }
    }

    /// 手机在它的网络上、蓝牙没听到车机（车机上的投屏应用没开）：「已连接车机热点，未发现车机」+「开始投屏」
    /// （点得了：不看手机此刻连着哪个网，点了由控制器去连它），页脚「请在车机上打开投屏应用。」蓝牙听到了车机的
    /// 照旧是蓝牙那一组，「正在搜索车机」也照旧。
    func testTheLastCarNotFoundWhileThePhoneIsOnItsNetworkSaysToOpenTheCarsApp() async throws {
        let copy = chinese.copy
        let snapshot = try await lastCarNotFound(phone: [Self.onTheCarsNetwork])
        for connection in [BluetoothCarConnection.none, .notHeard(stillListening: false)] {
            let home = cars(connection, snapshot)
            let card = try XCTUnwrap(home.card)
            XCTAssertEqual(card.title, "试驾车 中控")
            XCTAssertEqual(card.subtitle, "已连接车机热点，未发现车机")
            XCTAssertEqual(card.state, .idle)
            XCTAssertEqual(card.action, .joinAndCast, "点了由控制器去连它")
            XCTAssertTrue(card.canAct, "「开始投屏」不看手机此刻连着哪个网")
            XCTAssertEqual(card.footer, "请在车机上打开投屏应用。")
            XCTAssertEqual(card.detailCarKey, Self.lastCarKey, "详情照样进得去")
            XCTAssertFalse(home.searching)
        }

        let heard = cars(.heard(name: "TestCar-BT"), snapshot)
        let usual = chinese.bluetoothCar(
            .heard(name: "TestCar-BT"), name: "TestCar-BT", home: home(snapshot), snapshot: snapshot)
        XCTAssertEqual(heard.card, usual)
        XCTAssertEqual(heard.card?.subtitle, copy.bluetoothHeard)
        XCTAssertEqual(heard.card?.canAct, true)
        XCTAssertNil(heard.card?.detailCarKey, "这一组说的是蓝牙里听到的那一台，认不出是哪一台：不给进")
        XCTAssertTrue(heard.searching)

        // 掩码管着：同一段 /28 之外的不算在它的网络上。
        let narrow = try await lastCarNotFound(phone: [
            LocalAddress(interfaceName: "en0", address: "192.168.43.65", prefixLength: 28)
        ])
        XCTAssertEqual(cars(quiet, narrow).card?.action, .joinAndCast)
    }

    /// 蓝牙正办着、没要到：还是蓝牙那一组说它自己的话，名字换成上次那一台的；没要到时多一个「填写热点名称和密码」，
    /// 填的是上次那一台（它的键和清单里那一行算出来的一样）。没要到之后的「重试」走「连接车机热点并投屏」那条路
    /// ——和「开始投屏」同一条规矩（听得到先经蓝牙取、取不到用存着的），不直接叫蓝牙连接器。
    func testWhileBluetoothWorksOrHasFailedTheGroupCarriesTheLastCarsName() async throws {
        let copy = chinese.copy
        let snapshot = try await lastCarNotFound(phone: [Self.atHome])
        let working = cars(.working(.asking), snapshot)
        XCTAssertEqual(working.card?.title, "试驾车 中控")
        XCTAssertEqual(working.card?.subtitle, copy.bluetoothAsking)
        XCTAssertEqual(working.card?.action, .stop)
        XCTAssertNil(working.card?.fillsHotspotFor, "办着的时候不给填")
        XCTAssertNil(working.card?.detailCarKey, "办着的时候不给进")
        XCTAssertFalse(working.searching)

        // 手机在家、车不在跟前，点了那一组的「开始投屏」、名下没存着热点：蓝牙里还没听到车机的那一段，
        // 那一行说的是「查找」，不是「连接」。
        let looking = cars(.working(.searching), snapshot)
        XCTAssertEqual(looking.card?.title, "试驾车 中控")
        XCTAssertEqual(looking.card?.subtitle, "正在通过蓝牙查找车机")
        XCTAssertEqual(looking.card?.action, .stop)

        let failed = cars(.failed(.timedOut), snapshot)
        let card = try XCTUnwrap(failed.card)
        XCTAssertEqual(card.title, "试驾车 中控")
        XCTAssertEqual(card.subtitle, copy.bluetoothFailed)
        XCTAssertEqual(card.state, .failed)
        XCTAssertEqual(card.action, .retryJoin, "说的是上次用的那一台：重试和「开始投屏」走同一个入口")
        XCTAssertEqual(card.footer, copy.bluetoothManualAdvice)
        XCTAssertEqual(card.detailCarKey, Self.lastCarKey, "没要到热点：进得了它的详情")
        let fills = try XCTUnwrap(card.fillsHotspotFor)
        XCTAssertTrue(Self.lastCar.matches(fills.peer), "填的是上次那一台")
        XCTAssertEqual(fills.peer.id, "192.168.43.1:10930")
        XCTAssertEqual(
            CastPresentation.wifiKey(for: fills.peer),
            ReceiverInterfaceSize.key(sinkID: Self.easyConn.raw, identity: "HU-CAR"))
        XCTAssertFalse(failed.searching)
    }

    /// 车机这一回哪里都没露面（没在网络上找到、蓝牙里也没听到）而没连成：那一组说「未找到车机」，只有「重试」，
    /// 不给「填写热点名称和密码」——存着的那一份多半是对的，人不在车旁边而已；页脚不叫人去系统设置里连热点。
    func testWhenTheCarWasNowhereTheLastCarsGroupOnlyOffersToRetry() async throws {
        var snapshot = try await failedFromBluetooth(.carNotFound)
        snapshot.lastReceiver = Self.lastCar
        snapshot.lastReceiverEndpoint = "192.168.43.1:10930"
        snapshot.localAddresses = [Self.atHome]
        for connection in [BluetoothCarConnection.none, .notHeard(stillListening: false)] {
            let quiet = cars(connection, snapshot)
            XCTAssertNil(leftover(in: quiet.rows + quiet.fallbacks), "那一行不再单独出现")
            let card = try XCTUnwrap(quiet.card)
            XCTAssertEqual(card.title, "试驾车 中控")
            XCTAssertEqual(card.subtitle, "未找到车机")
            XCTAssertEqual(card.state, .failed)
            XCTAssertEqual(card.action, .retryJoin, "只有「重试」")
            XCTAssertNil(card.fillsHotspotFor, "不叫人填热点")
            XCTAssertEqual(card.footer, "请确认车机已开机并在附近。")
            XCTAssertFalse(card.footer?.contains("热点") ?? true)
        }
        // 之后蓝牙听到了车机（车机开好了、投屏应用打开了）：那一句、按钮、点进哪里照旧，页脚说已经发现了、请重试。
        // 照那一次自己的建议说的话，人坐在车里、蓝牙刚听到它，下面还写着「车机可能不在附近或尚未开机」。
        let onRecord = CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true)
        let heard = cars(.heard(name: "TestCar-BT"), snapshot, saved: [Self.lastCarKey: onRecord])
        XCTAssertNil(leftover(in: heard.rows + heard.fallbacks), "那一行不再单独出现")
        let found = try XCTUnwrap(heard.card)
        XCTAssertEqual(found.title, "试驾车 中控")
        XCTAssertEqual(found.subtitle, "未找到车机")
        XCTAssertEqual(found.state, .failed)
        XCTAssertEqual(found.action, .retryJoin)
        XCTAssertNil(found.fillsHotspotFor)
        XCTAssertEqual(found.footer, "已通过蓝牙发现车机，请重试。")
        XCTAssertEqual(found.detailRowID, snapshot.failedPeer?.id, "点进去还是那一次的详情")
        XCTAssertEqual(
            CastPresentation(copy: .english).copy.carHeardAfterNotFound,
            "The car has been found over Bluetooth. Try again.")
        // 原因说的不是「没找到车机」的（这里是手机没连上热点、车机在跟前的那一种）：照旧。
        var other = try await failedFromBluetooth(.wifiCredentialsFailed)
        other.lastReceiver = Self.lastCar
        other.lastReceiverEndpoint = "192.168.43.1:10930"
        other.localAddresses = [Self.atHome]
        XCTAssertNotNil(cars(BluetoothCarConnection.none, other).card?.fillsHotspotFor)
        XCTAssertEqual(
            cars(.heard(name: "TestCar-BT"), other).card?.footer,
            chinese.copy.reasonSuggestion(.wifiCredentialsFailed), "蓝牙听到了车机也照那一次自己的建议说")
    }

    /// 刚才那一次（带着存着的热点去连、蓝牙拿到热点之后）没成，留下暂定那一台的那一行：并进上次那一台的这一组——
    /// 写着没成的那一句、点进去是那一次的详情、多一个「填写热点名称和密码」。「重试」走「连接车机热点并投屏」
    /// 那条路，蓝牙听没听到车机都一样。
    func testAFailedCastByTheHotspotIsFoldedIntoTheLastCarsGroup() async throws {
        var snapshot = try await failedFromBluetooth(.wifiCredentialsFailed)
        snapshot.lastReceiver = Self.lastCar
        snapshot.lastReceiverEndpoint = "192.168.43.1:10930"
        snapshot.localAddresses = [Self.atHome]
        let before = home(snapshot)
        let row = try XCTUnwrap(leftover(in: before.rows + before.fallbacks))

        for connection in [BluetoothCarConnection.none, .notHeard(stillListening: false)] {
            let quiet = cars(connection, snapshot)
            XCTAssertNil(leftover(in: quiet.rows + quiet.fallbacks), "那一行不再单独出现")
            let card = try XCTUnwrap(quiet.card)
            XCTAssertEqual(card.title, "试驾车 中控")
            XCTAssertEqual(card.subtitle, row.subtitle)
            XCTAssertEqual(card.state, .failed)
            XCTAssertEqual(card.action, .retryJoin)
            XCTAssertEqual(card.detailRowID, row.id)
            XCTAssertNil(card.detailCarKey, "进的是那一次的详情")
            let advice = chinese.failure(try XCTUnwrap(snapshot.lastFailure), receiver: snapshot.failedPeer)
            XCTAssertEqual(card.footer, advice.suggestion)
            XCTAssertTrue(Self.lastCar.matches(try XCTUnwrap(card.fillsHotspotFor).peer))
            XCTAssertFalse(quiet.searching)
        }

        let heard = cars(.heard(name: "TestCar-BT"), snapshot)
        XCTAssertNil(leftover(in: heard.rows + heard.fallbacks))
        let card = try XCTUnwrap(heard.card)
        XCTAssertEqual(card.title, "试驾车 中控")
        XCTAssertEqual(card.subtitle, row.subtitle)
        XCTAssertEqual(card.action, .retryJoin, "蓝牙听到着也一样：不直接叫蓝牙连接器")
        XCTAssertEqual(card.detailRowID, row.id)
        XCTAssertTrue(Self.lastCar.matches(try XCTUnwrap(card.fillsHotspotFor).peer))
        XCTAssertFalse(heard.searching)
    }

    /// 这一组说的不是上次用的那一台（没有上次用的、上次用的是另一种协议）：没成之后的「重试」照旧再经蓝牙走一遍。
    func testTheRetryStaysWithBluetoothWhenTheGroupIsNotTheLastCars() async throws {
        var snapshot = try await lastCarNotFound(phone: [Self.atHome])
        snapshot.lastReceiver = nil
        XCTAssertEqual(cars(.failed(.timedOut), snapshot).card?.action, .retry)
        snapshot.lastReceiver = RememberedReceiver(sinkID: "carlife", identity: "CL-1", name: "另一台")
        XCTAssertEqual(cars(.failed(.timedOut), snapshot).card?.action, .retry)

        var leftBehind = try await failedFromBluetooth(.receiverUnreachable)
        leftBehind.lastReceiver = nil
        XCTAssertEqual(cars(.heard(name: "TestCar-BT"), leftBehind).card?.action, .retry)
    }

    // MARK: 上次用的那一台不在清单里，也进得了它的详情

    /// 那一组名字那一行带的那把键找得到那一台：它不在清单里时是照记着的协议、身份、名字拼的；详情只说没在投、
    /// 不给按钮（没有可投的，开始投屏在首页那一组）；它名下存着的屏幕 DPI、帧率上限、车机热点照这把键读得到。
    func testTheLastCarsDetailsOpenWhileItIsNotListed() async throws {
        var snapshot = try await lastCarNotFound(phone: [Self.atHome])
        let key = try XCTUnwrap(cars(quiet, snapshot).card?.detailCarKey)
        let car = try XCTUnwrap(chinese.carDetails(forKey: key, in: snapshot))
        XCTAssertFalse(car.isListed)
        XCTAssertTrue(Self.lastCar.matches(car.row.peer))
        XCTAssertEqual(car.row.peer.name, "试驾车 中控")
        XCTAssertEqual(CastPresentation.wifiKey(for: car.row.peer), key)
        XCTAssertTrue(CastPresentation.keepsSettings(of: car.row.peer), "名下存得了东西")

        let detail = chinese.castDetail(
            snapshot, history: nil, receiver: car.row, receiverIsListed: car.isListed)
        XCTAssertEqual(detail.title, "试驾车 中控")
        XCTAssertEqual(detail.status, "未在投屏")
        XCTAssertEqual(detail.state, .idle)
        XCTAssertNil(detail.action, "不在清单里：没有可投的")
        XCTAssertNil(detail.explanation)
        XCTAssertFalse(detail.offersWiFiSettings)
        XCTAssertNil(detail.history)

        snapshot.interfaceSizes[key] = ReceiverInterfaceSize(
            choice: .dotsPerInch(160), pixelWidth: 1920, pixelHeight: 720)
        let density = try XCTUnwrap(chinese.screenDPI(about: car.row, in: snapshot))
        XCTAssertEqual(density.choices.filter(\.isSelected).map(\.dotsPerInch), [160])
        XCTAssertTrue(density.isEditable)
        XCTAssertEqual(CastPresentation.wifiKey(for: density.receiver), key, "改了也存到这把键下")
        let wifi = try XCTUnwrap(
            chinese.receiverWiFi(
                of: car.row.peer, in: snapshot,
                savedWiFi: [key: CarWiFiSummary(networkName: "Car-AP", hasPassword: true)]))
        XCTAssertEqual(wifi.value, "Car-AP")
        XCTAssertTrue(wifi.isEditable)
    }

    /// 那一组换名字的时候，状态那一行进哪一台车机的详情照旧带着；已经能进某一次详情的不换成进车机的详情。
    func testRenamingTheGroupKeepsWhichCarsDetailsItOpens() {
        let card = BluetoothCarCard(
            title: "试驾车", subtitle: "上次连接", state: .idle, action: .joinAndCast, footer: nil
        ).openingCar(Self.lastCarKey)
        XCTAssertEqual(card.detailCarKey, Self.lastCarKey)
        let renamed = card.named("试驾车 中控")
        XCTAssertEqual(renamed.title, "试驾车 中控")
        XCTAssertEqual(renamed.detailCarKey, Self.lastCarKey)

        let failed = BluetoothCarCard(
            title: "试驾车", subtitle: "无法访问车机", state: .failed, action: .retry, footer: nil,
            detailRowID: "bluetooth")
        XCTAssertNil(failed.openingCar(Self.lastCarKey).detailCarKey)
        XCTAssertEqual(failed.openingCar(Self.lastCarKey).detailRowID, "bluetooth")
    }

    /// 那把键对不上上次用的那一台（它已经不是上次用的了）、没有上次用的：找不到，不拼一台出来。
    func testNoCarDetailsForAKeyThatIsNotTheLastCars() async throws {
        var snapshot = try await lastCarNotFound(phone: [Self.atHome])
        let other = ReceiverInterfaceSize.key(sinkID: Self.easyConn.raw, identity: "HU-OTHER")
        XCTAssertNil(chinese.carDetails(forKey: other, in: snapshot))
        snapshot.lastReceiver = nil
        XCTAssertNil(chinese.carDetails(forKey: Self.lastCarKey, in: snapshot))
    }

    /// 那一台此刻在清单里：同一把键找到的就是清单里的那一行，详情是平常那一种（能开始就给「开始投屏」）。刚才没成的
    /// 就是它：在清单里、不在清单里，详情都照旧说那一次，不说成「未在投屏」。
    func testTheSameKeyFindsTheListedCarAndAFailedCastStillSpeaksForItself() async throws {
        var snapshot = try await failedFromNetwork()
        let failed = try XCTUnwrap(snapshot.failedPeer)
        let listed = try XCTUnwrap(
            snapshot.receivers.rows.first { CastPresentation.isSameReceiver($0.peer, failed) },
            "前提：没成的那一台还在清单里")
        let identity = try XCTUnwrap(failed.identity)
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: failed.sinkID.raw, identity: identity, name: failed.name)
        let key = CastPresentation.wifiKey(for: failed)

        var car = try XCTUnwrap(chinese.carDetails(forKey: key, in: snapshot))
        XCTAssertTrue(car.isListed)
        XCTAssertEqual(car.row, listed)
        var detail = chinese.castDetail(
            snapshot, history: nil, receiver: car.row, receiverIsListed: car.isListed)
        XCTAssertEqual(detail.state, .failed, "刚才没成的就是它：说那一次")

        // 它从清单里消失了：还是说那一次。
        var gone = snapshot
        gone.receivers = ReceiverList()
        car = try XCTUnwrap(chinese.carDetails(forKey: key, in: gone))
        XCTAssertFalse(car.isListed)
        detail = chinese.castDetail(gone, history: nil, receiver: car.row, receiverIsListed: car.isListed)
        XCTAssertEqual(detail.state, .failed)
        XCTAssertNotEqual(detail.status, "未在投屏")

        // 没有刚才没成的那一次、它在清单里：平常那一种。
        snapshot.lastEnding = nil
        car = try XCTUnwrap(chinese.carDetails(forKey: key, in: snapshot))
        detail = chinese.castDetail(
            snapshot, history: nil, receiver: car.row, receiverIsListed: car.isListed)
        XCTAssertEqual(detail.state, .idle)
        XCTAssertEqual(detail.action, .start)
    }

    /// 不该有这一组的时候和 `homeWithBluetoothCar` 一样：组合根没接蓝牙、没有上次用的、上次用的是别的协议、车机在
    /// 清单里、网络上找到的那台车机刚才没成留下的那一行还在（它在说同一台车）。
    func testNoGroupForTheLastCarWhenItDoesNotApply() async throws {
        let searching = try await lastCarNotFound(phone: [Self.atHome])
        var none = searching
        none.lastReceiver = nil
        var otherProtocol = searching
        otherProtocol.lastReceiver = RememberedReceiver(sinkID: "carlife", identity: "CL-1", name: "别的协议的")
        var listed = try await failedFromNetwork()
        listed.lastEnding = nil
        listed.lastReceiver = Self.lastCar
        listed.lastReceiverEndpoint = "192.168.43.1:10930"
        var leftTheNetwork = try await failedFromNetwork()
        leftTheNetwork.receivers = ReceiverList()
        leftTheNetwork.lastReceiver = Self.lastCar
        leftTheNetwork.lastReceiverEndpoint = "192.168.43.1:10930"
        leftTheNetwork.localAddresses = [Self.atHome]

        var noCertificate = searching
        noCertificate.accessoryIdentity = .missing
        XCTAssertFalse(home(noCertificate).searching, "前提：没有证书时首页一台车机都不列，也不说在搜索")

        let cases: [(String, BluetoothCarConnection?, CastSnapshot)] = [
            ("组合根没接蓝牙", nil, searching), ("没有上次用的", .some(.none), none),
            ("没有证书", .some(.none), noCertificate),
            ("上次用的是别的协议", .some(.none), otherProtocol), ("车机在清单里", .some(.none), listed),
            ("蓝牙听到了、车机在清单里", .heard(name: "TestCar-BT"), listed),
            ("刚才没成的那一行还在", .some(.none), leftTheNetwork),
            ("刚才没成的那一行还在、蓝牙听到了", .heard(name: "TestCar-BT"), leftTheNetwork),
        ]
        for (what, connection, snapshot) in cases {
            let home = home(snapshot)
            let card = chinese.bluetoothCar(connection, name: "TestCar-BT", home: home, snapshot: snapshot)
            let usual = chinese.homeWithBluetoothCar(card, home: home, snapshot: snapshot)
            let after = cars(connection, snapshot)
            XCTAssertEqual(after.card, usual.card, what)
            XCTAssertEqual(after.rows, usual.rows, what)
            XCTAssertEqual(after.fallbacks, usual.fallbacks, what)
            XCTAssertEqual(after.searching, home.searching, what)
            XCTAssertNotEqual(after.card?.title, "试驾车 中控", what)
        }

        // 此刻选的投屏协议不是亿连（上次用的是亿连车机）：首页照那一种协议画，不替亿连车机留一组。
        var carLife = searching
        carLife.selectedReceiverProtocol = SinkID("carlife")
        let otherHome = chinese.castHome(carLife, receiverProtocol: SinkID("carlife"), savedWiFi: [:])
        XCTAssertTrue(otherHome.searching, "前提：那一种协议下也是「正在搜索车机」")
        let other = chinese.carsAtHome(quiet, name: "TestCar-BT", home: otherHome, snapshot: carLife)
        XCTAssertNil(other.card)
        XCTAssertTrue(other.searching)
    }

    /// 手机的个人热点开着：车机那几组下面说一句。只开着个人热点、手机没连 Wi‑Fi 而车机在清单里的不说（那是车机
    /// 连着手机热点的那一档）；首页上没有车机那一组的也不说。
    func testThePersonalHotspotBeingOnIsSaidBelowTheCars() async throws {
        let notice = "手机的个人热点已开启，车机可能改连手机热点而中断投屏。投屏时请关闭个人热点。"
        XCTAssertEqual(chinese.copy.personalHotspotNotice, notice)
        let away = try await lastCarNotFound(phone: [Self.atHome, Self.hotspot])
        XCTAssertEqual(cars(quiet, away).notice, notice)
        let onlyHotspot = try await lastCarNotFound(phone: [Self.hotspot])
        XCTAssertEqual(cars(quiet, onlyHotspot).notice, notice, "要去连车机热点的：也说")
        let off = try await lastCarNotFound(phone: [Self.atHome])
        XCTAssertNil(cars(quiet, off).notice)
        XCTAssertNil(cars(nil, away).notice, "首页上没有车机那一组：不说")

        var listed = try await failedFromNetwork()
        listed.lastEnding = nil
        listed.localAddresses = [Self.onTheCarsNetwork, Self.hotspot]
        XCTAssertEqual(cars(quiet, listed).notice, notice)
        XCTAssertEqual(cars(nil, listed).notice, notice, "没接蓝牙的也说：说的是清单里那台车机")
        listed.localAddresses = [Self.hotspot]
        XCTAssertNil(cars(quiet, listed).notice, "车机连着手机热点的那一档：不说")
        listed.localAddresses = [Self.onTheCarsNetwork]
        XCTAssertNil(cars(quiet, listed).notice)
    }

    // MARK: 「扫描整个网段」

    private let english = CastPresentation(copy: .english)

    private func scan(_ connection: BluetoothCarConnection?, _ snapshot: CastSnapshot) -> ReceiverScanGroup? {
        cars(connection, snapshot).scan
    }

    /// 同一份快照中英文各摆一遍的那一组。
    private func scanInBoth(_ snapshot: CastSnapshot) -> [ReceiverScanGroup?] {
        [chinese, english].map {
            let home = $0.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: [:])
            return $0.carsAtHome(quiet, name: "Car-BT", home: home, snapshot: snapshot).scan
        }
    }

    /// 一台车机都没发现、选定的协议找得了、手机连着 Wi‑Fi：给那一组——只有一个按钮「扫描整个网段」（首页不放
    /// 解释的话），没有先找一小圈的那一步。上次用的那一台没找到、最前面那一组在替它说话的时候照样给（手机在它的
    /// 网络上却没发现它，正用得上）；没接蓝牙的也给。
    func testTheScanGroupIsOfferedWhileNoCarIsFound() async throws {
        let offer = ReceiverScanGroup(offer: .offer, button: "扫描整个网段", tap: .scan)
        var searching = try await lastCarNotFound(phone: [Self.onTheCarsNetwork])
        searching.scansForReceivers = false
        XCTAssertNil(scan(quiet, searching), "选定的协议找不了的时候不给")
        searching.scansForReceivers = true
        for connection in [quiet, nil, .some(.heard(name: "车机")), .some(.failed(.timedOut))] {
            XCTAssertEqual(scan(connection, searching), offer, "\(String(describing: connection))")
        }
        var away = searching
        away.localAddresses = [Self.atHome]
        XCTAssertEqual(scan(quiet, away), offer, "手机不在它的网络上的那一组下面也给")
        XCTAssertEqual(
            scanInBoth(searching).last,
            ReceiverScanGroup(offer: .offer, button: "Scan Entire Network", tap: .scan))

        searching.receiverScan = .finished(.wholeNetwork, tried: 253, found: 2)
        XCTAssertEqual(scan(quiet, searching), offer, "找到过、那几台又不在清单里了：回到按钮")
    }

    /// 那一组的三种样子，字照快照里的数写（中英文各一遍）：没点过——一个按钮；正找着——一行带进度、按钮「停止
    /// 扫描」；找完没找到——页脚「未扫描到车机。」，按钮照旧是「扫描整个网段」。
    func testTheScanGroupSaysWhereTheScanIsInBothLanguages() async throws {
        var searching = try await lastCarNotFound(phone: [Self.onTheCarsNetwork])
        searching.scansForReceivers = true
        func both(_ scan: ReceiverScan) -> [ReceiverScanGroup?] {
            searching.receiverScan = scan
            return scanInBoth(searching)
        }
        let scanning = [
            ReceiverScanGroup(
                offer: .scanningWholeNetwork(tried: 128, total: 254), progress: "正在扫描整个网段（128 / 254）",
                button: "停止扫描", tap: .stop),
            ReceiverScanGroup(
                offer: .scanningWholeNetwork(tried: 128, total: 254),
                progress: "Scanning the network (128 of 254)", button: "Stop Scanning", tap: .stop),
        ]
        XCTAssertEqual(both(.scanning(.wholeNetwork, tried: 128, total: 254)), scanning)
        let nothing = [
            ReceiverScanGroup(offer: .nothingFound, button: "扫描整个网段", tap: .scan, footer: "未扫描到车机。"),
            ReceiverScanGroup(
                offer: .nothingFound, button: "Scan Entire Network", tap: .scan,
                footer: "No car found by scanning."),
        ]
        XCTAssertEqual(both(.finished(.wholeNetwork, tried: 253, found: 0)), nothing)
        XCTAssertEqual(chinese.copy.probedSubtitle, "扫描发现")
        XCTAssertEqual(english.copy.probedSubtitle, "Found by scanning")
    }

    /// 正找着的那一遍一直摆着：找到了一台、清单里有了行，进度和「停止扫描」也还在（要停得下来）；蓝牙那一头正在办、
    /// 手机这时离开了 Wi‑Fi 也还在。找完了、清单里有车机：不摆。
    func testAScanInProgressStaysOnScreenEvenAfterACarIsListed() async throws {
        var listed = try await failedFromNetwork()
        listed.lastEnding = nil
        listed.scansForReceivers = true
        XCTAssertFalse(listed.receivers.rows.isEmpty, "前提：清单里有车机")
        listed.receiverScan = .scanning(.wholeNetwork, tried: 48, total: 253)
        XCTAssertEqual(
            scan(quiet, listed),
            ReceiverScanGroup(
                offer: .scanningWholeNetwork(tried: 48, total: 253), progress: "正在扫描整个网段（48 / 253）",
                button: "停止扫描", tap: .stop))
        listed.receiverScan = .finished(.wholeNetwork, tried: 253, found: 1)
        XCTAssertNil(scan(quiet, listed))

        var searching = try await lastCarNotFound(phone: [Self.onTheCarsNetwork])
        searching.scansForReceivers = true
        searching.receiverScan = .scanning(.wholeNetwork, tried: 16, total: 253)
        XCTAssertEqual(scan(.some(.working(.reaching)), searching)?.tap, .stop, "蓝牙正在办：正找着的照样摆着")
        searching.localAddresses = [Self.hotspot]
        XCTAssertEqual(scan(quiet, searching)?.tap, .stop, "手机离开了 Wi‑Fi：正找着的照样摆着，停得下来")
    }

    /// 不给的几种：清单里有车机了、正投着（或排着队）、蓝牙那一头正在办（连着车机问热点时不添乱）、选的不是车机
    /// 那几种协议、**手机没连着 Wi‑Fi**——只开着个人热点、只有蜂窝、没有地址都不出按钮。
    func testTheScanGroupIsNotOfferedWhenItWouldNotHelp() async throws {
        var listed = try await failedFromNetwork()
        listed.lastEnding = nil
        listed.scansForReceivers = true
        XCTAssertFalse(listed.receivers.rows.isEmpty, "前提：清单里有车机")
        XCTAssertNil(scan(quiet, listed))

        var searching = try await lastCarNotFound(phone: [Self.onTheCarsNetwork])
        searching.scansForReceivers = true
        XCTAssertNotNil(scan(quiet, searching), "前提：平常是给的")
        XCTAssertNil(scan(.some(.working(.reaching)), searching), "蓝牙正在办")
        let found = ReceiverScan.finished(.wholeNetwork, tried: 0, found: 0)
        for nothing in [ReceiverScan?.none, found] {
            var offline = searching
            offline.receiverScan = nothing
            offline.localAddresses = [Self.hotspot]
            XCTAssertNil(scan(quiet, offline), "只开着个人热点：不出按钮")
            offline.localAddresses = [
                LocalAddress(interfaceName: "pdp_ip0", address: "10.20.30.40", prefixLength: 32)
            ]
            XCTAssertNil(scan(quiet, offline), "只有蜂窝：不出按钮")
            offline.localAddresses = []
            XCTAssertNil(scan(quiet, offline), "没有地址：不出按钮")
            offline.localAddresses = [Self.hotspot, Self.atHome]
            XCTAssertNotNil(scan(quiet, offline), "连着 Wi‑Fi、个人热点也开着：给")
        }

        let world = try await DemoWorld.freeze(at: .casting)
        var casting = await world.controller.snapshot
        casting.selectedReceiverProtocol = Self.easyConn
        casting.scansForReceivers = true
        casting.receivers = ReceiverList()
        XCTAssertNotNil(casting.session, "前提：正投着")
        XCTAssertNil(scan(quiet, casting))
        casting.receiverScan = .scanning(.wholeNetwork, tried: 16, total: 253)
        XCTAssertNil(scan(quiet, casting), "投着的时候不摆（开投的那一下已经停了）")
    }
}
