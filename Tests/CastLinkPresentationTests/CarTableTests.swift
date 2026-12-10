import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import Simulation
import XCTest

@testable import CastLinkPresentation

/// 首页那张车机表（`CastPresentation.carTable`，经 `carsAtHome` 出来）：记着的车机和这一轮搜到的排成一张表。
/// 清单是用例里现摆的（控制器怎么拼清单另有用例）；车名、身份、地址都是编的。
final class CarTableTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)
    private static let easyConn = SinkID("easyconn.reverse")
    private static let atHome = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)

    private static func key(_ identity: String) -> String {
        ReceiverInterfaceSize.key(sinkID: easyConn.raw, identity: identity)
    }

    /// 清单空着、没在投、没有刚才没成的；选的是亿连。
    private func nothingGoingOn() async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        snapshot.receivers = ReceiverList()
        snapshot.lastEnding = nil
        snapshot.lastReceiver = nil
        snapshot.lastReceiverEndpoint = nil
        snapshot.localAddresses = [Self.atHome]
        snapshot.cars = []
        snapshot.carSearch = CarSearch(network: CarSearch.Path(state: .searching))
        XCTAssertNil(snapshot.session, "前提：没在投")
        XCTAssertNil(snapshot.lastFailure, "前提：没有刚才没成的")
        return snapshot
    }

    /// 这一边找满了一个窗口。
    private func searchedLongEnough(_ snapshot: inout CastSnapshot) {
        snapshot.carSearch = CarSearch(network: CarSearch.Path(state: .searching, hasCompletedAWindow: true))
    }

    /// 记着、没在网络上发现的一台。
    private func away(
        _ name: String, _ identity: String, last: Bool = false, usedAt: TimeInterval,
        onItsNetwork: Bool? = false, activity: CarActivity = .none
    ) -> CarEntry {
        CarEntry(
            id: Self.key(identity), name: name, sinkID: Self.easyConn, remembered: true,
            lastUsedAt: Date(timeIntervalSince1970: usedAt), isLastUsed: last,
            settingsKey: Self.key(identity),
            phoneIsOnItsNetwork: onItsNetwork, activity: activity)
    }

    /// 在网络上报上来一台，返回它在清单里的那一项。
    private func listed(
        _ name: String, _ identity: String, at address: String, in snapshot: inout CastSnapshot,
        remembered: Bool, last: Bool = false, usedAt: TimeInterval? = nil
    ) throws -> CarEntry {
        let peer = DiscoveredPeer(id: address, name: name, sinkID: Self.easyConn, identity: identity)
        snapshot.receivers.apply(.appeared(peer), from: Self.easyConn)
        let row = try XCTUnwrap(snapshot.receivers.rows.first { $0.peer.id == address })
        return CarEntry(
            id: Self.key(identity), name: name, sinkID: Self.easyConn, remembered: remembered,
            lastUsedAt: usedAt.map(Date.init(timeIntervalSince1970:)), isLastUsed: last, found: .network,
            receiver: ReceiverRow(peer: row.peer, isLastUsed: last), settingsKey: Self.key(identity))
    }

    private func home(_ presentation: CastPresentation, _ snapshot: CastSnapshot) -> CastHome {
        presentation.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: nil)
    }

    private func cars(
        _ connection: BluetoothCarConnection?, _ snapshot: CastSnapshot,
        bluetooth: BluetoothAvailability? = .usable,
        order: CarTableOrder = CarTableOrder(), addsCars: Bool = false,
        in presentation: CastPresentation? = nil
    ) -> BluetoothCarHome {
        let presentation = presentation ?? chinese
        return presentation.carsAtHome(
            connection, name: "TestCar-BT", home: home(presentation, snapshot), snapshot: snapshot,
            bluetooth: bluetooth, addsCars: addsCars, order: order)
    }

    /// 一组在屏上的样子，摆成一行好比。
    private struct Shown: Equatable, CustomStringConvertible {
        var title: String
        var subtitle: String
        var found: Bool
        var links: [CarLink]
        var inUse: CarLink?
        var button: String
        var canAct: Bool
        var footer: String?
        var opens: String?

        var description: String {
            "\(title)｜\(subtitle)｜\(found ? "绿点" : "灰")｜\(links)｜亮\(String(describing: inUse))｜\(button)"
                + "\(canAct ? "" : "（灰）")｜\(footer ?? "")｜进\(opens ?? "不去")"
        }
    }

    private func shown(_ group: CarTableGroup) -> Shown {
        switch group.body {
        case .row(let row):
            let button: String
            switch row.action {
            case .start: button = "开始"
            case .stop: button = "停止"
            case .retry: button = "重试"
            case .setWiFi: button = "设置热点"
            case .stopWaiting: button = "取消"
            case .chooseCertificate: button = "证书"
            }
            return Shown(
                title: row.title, subtitle: row.subtitle, found: group.found, links: group.links,
                inUse: group.inUse, button: button, canAct: row.canAct, footer: nil, opens: "行 " + row.id)
        case .card(let card):
            let button: String
            switch card.action {
            case .start: button = "开始（蓝牙那一组）"
            case .stop: button = "停止"
            case .retry: button = "重试（蓝牙那一组）"
            case .joinAndCast: button = "开始"
            case .retryJoin: button = "重试"
            }
            return Shown(
                title: card.title, subtitle: card.subtitle, found: group.found, links: group.links,
                inUse: group.inUse, button: button, canAct: card.canAct, footer: card.footer,
                opens: card.detailRowID.map { "行 " + $0 } ?? card.detailCarKey.map { "车 " + $0 })
        }
    }

    private let hint = "请在车机上打开投屏应用，并让手机靠近车机。"
    private let quiet: BluetoothCarConnection? = .some(.none)
    private let notHeard: BluetoothCarConnection? = .some(.notHeard(stillListening: true))

    /// 记着三台、这次在网络上另搜到一台没用过的。
    private func fourCars() async throws -> CastSnapshot {
        var snapshot = try await nothingGoingOn()
        let last = RememberedReceiver(sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.lastReceiver = last
        snapshot.receivers.setLastUsed(last)
        let mine = try listed(
            "试驾车", "HU-MINE", at: "192.0.2.11:10930", in: &snapshot, remembered: true, last: true, usedAt: 300
        )
        let new = try listed("越野车", "HU-NEW", at: "192.0.2.14:10930", in: &snapshot, remembered: false)
        snapshot.cars = [
            new, mine, away("旅行车", "HU-WAGON", usedAt: 200), away("皮卡", "HU-PICKUP", usedAt: 100),
        ].sorted { $0.id < $1.id }
        return snapshot
    }

    /// 搜到的在上（绿点、Wi‑Fi 图标），没搜到的在下（灰的图示）；每一台都有「开始投屏」、都点得进去；找满一轮
    /// 之后没搜到的写「未发现」，怎么办的那一句只在最后一行下面说一遍。还没找满时只写它是谁，下面不说话。
    func testCarsFoundGoOnTopAndTheRestSayNotFoundOnlyAfterAFullLook() async throws {
        var snapshot = try await fourCars()
        let order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: .some(.none), bluetooth: .usable)

        let early = try XCTUnwrap(cars(quiet, snapshot, order: order).table).map(shown)
        XCTAssertEqual(early.map(\.title), ["试驾车", "越野车", "旅行车", "皮卡"])
        XCTAssertEqual(early.map(\.subtitle), ["上次连接", "未在投屏", "未在投屏", "未在投屏"])
        XCTAssertEqual(early.map(\.found), [true, true, false, false])
        XCTAssertEqual(early.map(\.links), [[.wifi], [.wifi], [], []])
        XCTAssertEqual(early.map(\.footer), [nil, nil, nil, nil], "还没找满一轮：下面不说话")
        XCTAssertTrue(early.allSatisfy { $0.button == "开始" && $0.canAct && $0.inUse == nil })

        searchedLongEnough(&snapshot)
        XCTAssertEqual(
            try XCTUnwrap(cars(quiet, snapshot, order: order).table).map(shown).map(\.subtitle),
            ["上次连接", "未在投屏", "未在投屏", "未在投屏"], "蓝牙这一路还没听满一段：不下结论")
        let late = try XCTUnwrap(cars(notHeard, snapshot, order: order).table).map(shown)
        XCTAssertEqual(late.map(\.title), ["试驾车", "越野车", "旅行车", "皮卡"], "行不挪")
        XCTAssertEqual(late.map(\.subtitle), ["上次连接", "未在投屏", "未发现", "未发现"])
        XCTAssertEqual(late.map(\.footer), [nil, nil, nil, hint], "只在最后一行下面说一遍")
        XCTAssertEqual(
            late.map(\.opens),
            [
                "行 192.0.2.11:10930", "行 192.0.2.14:10930", "车 " + Self.key("HU-WAGON"),
                "车 " + Self.key("HU-PICKUP"),
            ])
        XCTAssertFalse(cars(notHeard, snapshot, order: order).searching, "表里有行：不另画「正在搜索车机」")
        for line in late.map(\.subtitle) { XCTAssertLessThanOrEqual(line.count, 17, line) }

        let inEnglish = try XCTUnwrap(cars(notHeard, snapshot, order: order, in: english).table).map(shown)
        XCTAssertEqual(
            inEnglish.map(\.subtitle), ["Last connected", "Not casting", "Not found", "Not found"])
        XCTAssertEqual(
            inEnglish.last?.footer, "Open the projection app on the car and keep the phone near the car.")
    }

    /// 只有一台车的几种时候：没搜到、蓝牙里听到了、手机连着它的热点、蓝牙关着。
    func testOneCarThatIsNotOnTheNetwork() async throws {
        var snapshot = try await nothingGoingOn()
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.cars = [away("试驾车", "HU-MINE", last: true, usedAt: 300)]
        let mine = "车 " + Self.key("HU-MINE")

        XCTAssertEqual(
            try XCTUnwrap(cars(quiet, snapshot).table).map(shown),
            [
                Shown(
                    title: "试驾车", subtitle: "上次连接", found: false, links: [], button: "开始", canAct: true,
                    opens: mine)
            ], "还没找满一轮：只写它是谁")
        searchedLongEnough(&snapshot)
        XCTAssertEqual(
            try XCTUnwrap(cars(notHeard, snapshot).table).map(shown),
            [
                Shown(
                    title: "试驾车", subtitle: "上次连接 · 未发现", found: false, links: [], button: "开始",
                    canAct: true, footer: hint, opens: mine)
            ])
        // 蓝牙里听到了一台：算在上次用的这一台名下，它那一行自己说，不另摆一组。
        XCTAssertEqual(
            try XCTUnwrap(cars(.heard(name: "TestCar-BT"), snapshot).table).map(shown),
            [
                Shown(
                    title: "试驾车", subtitle: "蓝牙已发现", found: true, links: [.bluetooth], button: "开始",
                    canAct: true, opens: mine)
            ])
        // 蓝牙关着：这一行说蓝牙那一路为什么帮不上；下面不添怎么连的话，也没有带箭头的那一行（系统开关，跳不过去）。
        let off = cars(quiet, snapshot, bluetooth: .off)
        XCTAssertEqual(try XCTUnwrap(off.table).map(shown).map(\.subtitle), ["上次连接 · 蓝牙已关闭"])
        XCTAssertEqual(try XCTUnwrap(off.table).map(shown).map(\.footer), [nil])
        XCTAssertNil(off.bluetoothPermission)
        // 没允许这个 App 用蓝牙：这一行不带那半句，表下面单独一行带箭头的「未允许使用蓝牙」，点了去系统设置。
        let notAllowed = cars(quiet, snapshot, bluetooth: .notAllowed)
        XCTAssertEqual(try XCTUnwrap(notAllowed.table).map(shown).map(\.subtitle), ["上次连接 · 未发现"])
        XCTAssertEqual(try XCTUnwrap(notAllowed.table).map(shown).map(\.footer), [nil])
        XCTAssertEqual(notAllowed.bluetoothPermission, .below("未允许使用蓝牙"))
        XCTAssertNil(cars(notHeard, snapshot).bluetoothPermission, "能用的时候没有这一行")
        // 手机连着它的热点、车机没露面：照原来那一句，按钮照样点得了（点了由控制器去连它）。
        snapshot.cars = [away("试驾车", "HU-MINE", last: true, usedAt: 300, onItsNetwork: true)]
        XCTAssertEqual(
            try XCTUnwrap(cars(notHeard, snapshot).table).map(shown),
            [
                Shown(
                    title: "试驾车", subtitle: "已连接车机热点，未发现车机", found: false, links: [], button: "开始",
                    canAct: true, footer: "请在车机上打开投屏应用。", opens: mine)
            ])
        // 一次只办一台照样管着它：蓝牙那一头正替别的车机要热点时是灰的。
        snapshot.cars.append(away("旅行车", "HU-WAGON", usedAt: 200, activity: .bluetooth(.asking)))
        let waiting = try XCTUnwrap(cars(.working(.asking), snapshot).table).map(shown)
        XCTAssertEqual(waiting.first { $0.title == "试驾车" }?.canAct, false)
        snapshot.cars.removeLast()
        XCTAssertEqual(
            try XCTUnwrap(cars(.heard(name: nil), snapshot).table).map(shown).map(\.subtitle), ["蓝牙已发现"])
    }

    /// 蓝牙关着时别的记着的车机不带括号：只有上次用的那一台说蓝牙那一路为什么帮不上。
    func testWithBluetoothOffOnlyTheLastCarSaysSo() async throws {
        var snapshot = try await nothingGoingOn()
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.cars = [
            away("试驾车", "HU-MINE", last: true, usedAt: 300), away("旅行车", "HU-WAGON", usedAt: 200),
        ]
        searchedLongEnough(&snapshot)
        let order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: .some(.none), bluetooth: .off)
        let table = try XCTUnwrap(cars(quiet, snapshot, bluetooth: .off, order: order).table).map(shown)
        XCTAssertEqual(table.map(\.subtitle), ["上次连接 · 蓝牙已关闭", "未发现"])
        XCTAssertEqual(table.map(\.footer), [nil, nil])
    }

    /// 一次只办一台：蓝牙那一头正替一台要热点时，那一组算在控制器说的那一台名下（清单里那一台的 `activity` 写着
    /// 走到哪一步）、蓝牙图标点亮，别的车机的按钮是灰的。界面自己叫连接器的那一回控制器不知道替谁：照旧算在上次用的
    /// 那一台名下。
    func testWhileOneCarIsBeingAskedOverBluetoothTheOthersWait() async throws {
        var snapshot = try await nothingGoingOn()
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.cars = [
            away("试驾车", "HU-MINE", last: true, usedAt: 300), away("旅行车", "HU-WAGON", usedAt: 200),
        ]
        let order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: .some(.none), bluetooth: .usable)
        let asking = BluetoothCarConnection.working(.asking)

        let forTheLastCar = try XCTUnwrap(cars(asking, snapshot, order: order).table).map(shown)
        XCTAssertEqual(forTheLastCar.map(\.title), ["试驾车", "旅行车"])
        XCTAssertEqual(forTheLastCar.map(\.button), ["停止", "开始"])
        XCTAssertEqual(forTheLastCar.map(\.canAct), [true, false])
        XCTAssertEqual(forTheLastCar.map(\.links), [[.bluetooth], []])
        XCTAssertEqual(forTheLastCar.map(\.inUse), [.bluetooth, nil])
        XCTAssertEqual(forTheLastCar[1].subtitle, "未在投屏", "办着的时候别的行不下「未发现」的结论")

        // 控制器替另一台去要的（用户点了它、蓝牙里听到它自己去）：那一组用它的名字，不算到上次用的那一台名下。
        snapshot.cars = [
            away("试驾车", "HU-MINE", last: true, usedAt: 300),
            away("旅行车", "HU-WAGON", usedAt: 200, activity: .bluetooth(.asking)),
        ]
        let forTheOther = try XCTUnwrap(cars(asking, snapshot, order: order).table).map(shown)
        XCTAssertEqual(forTheOther.map(\.title), ["试驾车", "旅行车"], "行不挪")
        XCTAssertEqual(forTheOther.map(\.button), ["开始", "停止"])
        XCTAssertEqual(forTheOther.map(\.canAct), [false, true])
        XCTAssertEqual(forTheOther.map(\.inUse), [nil, .bluetooth])
        XCTAssertEqual(forTheOther.map(\.subtitle), ["上次连接", "正在获取车机热点"])
    }

    /// 点车机乙没成之后，乙那一组里的「填写热点名称和密码」是乙自己的：打开谁的表单、存进谁名下、存完投谁、
    /// 给不给这个按钮，都照乙算——不沿用替上次用的那一台（甲）算好的那一份。三种摆法：甲乙都没存；甲存着、
    /// 乙没存（乙的按钮不能被甲名下那一份拿掉），反过来乙存着就不给；甲在网络上、点的是没搜到的乙。没要到的是
    /// 哪一台，清单里那一台的 `activity` 写着（上一次怎么收的场：蓝牙那一段没成）。
    func testAfterAFailureTheHotspotFormBelongsToTheCarThatWasAsked() async throws {
        var snapshot = try await nothingGoingOn()
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.lastReceiverEndpoint = "192.168.43.1:10930"
        let (mine, wagon) = (Self.key("HU-MINE"), Self.key("HU-WAGON"))
        let wagonFailed = away(
            "旅行车", "HU-WAGON", usedAt: 200, activity: .ended(CarEnding(cause: .bluetooth(.timedOut))))
        snapshot.cars = [away("试驾车", "HU-MINE", last: true, usedAt: 300), wagonFailed]
        let failed = BluetoothCarConnection.failed(.timedOut)
        let saved = CarWiFiSummary(networkName: "Car-AP-TEST", hasPassword: true)
        let forWagon = {
            (snapshot: CastSnapshot, savedWiFi: [String: CarWiFiSummary]?) -> BluetoothCarCard? in
            let presentation = self.chinese
            let table = presentation.carsAtHome(
                failed, name: "TestCar-BT", home: self.home(presentation, snapshot), snapshot: snapshot,
                bluetooth: .usable, savedWiFi: savedWiFi
            ).table
            guard case .card(let card)? = table?.first(where: { $0.id == wagon })?.body else { return nil }
            return card
        }

        // 甲乙都没存：按钮在，填的是乙。
        let neither = try XCTUnwrap(forWagon(snapshot, [:]))
        XCTAssertEqual(neither.title, "旅行车")
        XCTAssertEqual(neither.action, .retryJoin)
        XCTAssertEqual(neither.fillsHotspotFor?.peer.identity, "HU-WAGON")
        XCTAssertEqual(neither.fillsHotspotFor.map { CastPresentation.wifiKey(for: $0.peer) }, wagon)
        XCTAssertEqual(neither.detailCarKey, wagon)
        // 甲存着、乙没存：乙的按钮照给，填的还是乙。
        let onlyMine = try XCTUnwrap(forWagon(snapshot, [mine: saved]))
        XCTAssertEqual(onlyMine.fillsHotspotFor?.peer.identity, "HU-WAGON")
        // 乙存着：不给（存着的那一份多半是对的）；甲没存不相干。
        XCTAssertNil(try XCTUnwrap(forWagon(snapshot, [wagon: saved])).fillsHotspotFor)
        // 不知道存没存（没有存取口、还没读到）：照给。
        XCTAssertEqual(try XCTUnwrap(forWagon(snapshot, nil)).fillsHotspotFor?.peer.identity, "HU-WAGON")

        // 甲在网络上、点的是没搜到的乙：乙那一组照样有它自己的按钮；甲那一行不动。
        var mineListed = try await nothingGoingOn()
        let last = RememberedReceiver(sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        mineListed.lastReceiver = last
        mineListed.receivers.setLastUsed(last)
        let listedMine = try listed(
            "试驾车", "HU-MINE", at: "192.0.2.11:10930", in: &mineListed, remembered: true, last: true,
            usedAt: 300)
        mineListed.cars = [listedMine, wagonFailed]
        let offline = try XCTUnwrap(forWagon(mineListed, [:]))
        XCTAssertEqual(offline.title, "旅行车")
        XCTAssertEqual(offline.fillsHotspotFor?.peer.identity, "HU-WAGON")
        let table = try XCTUnwrap(
            chinese.carsAtHome(
                failed, name: "TestCar-BT", home: home(chinese, mineListed), snapshot: mineListed,
                bluetooth: .usable, savedWiFi: [:]
            ).table)
        guard case .row(let row)? = table.first(where: { $0.id == mine })?.body else {
            return XCTFail("甲那一组照旧是它网络上的那一行")
        }
        XCTAssertEqual(row.title, "试驾车")
    }

    /// 正在投一台：它那一行照原来的画、Wi‑Fi 图标点亮；别的车机留在表里、按钮是灰的，没搜到的不下「未发现」的结论。
    func testWhileCastingTheOtherCarsStayAndWait() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        let session = try XCTUnwrap(snapshot.session)
        let casting = CarEntry(
            id: "casting", name: session.peer.name, sinkID: session.peer.sinkID, remembered: true,
            lastUsedAt: Date(timeIntervalSince1970: 300), isLastUsed: true, found: .network,
            receiver: snapshot.receivers.rows.first { $0.peer.id == session.peer.id }, settingsKey: "casting",
            activity: .session(.presentNetwork))
        snapshot.selectedReceiverProtocol = session.peer.sinkID
        XCTAssertEqual(session.peer.sinkID, Self.easyConn, "前提：演示里投的是亿连那一种")
        snapshot.cars = [casting, away("旅行车", "HU-WAGON", usedAt: 200)]
        searchedLongEnough(&snapshot)
        let order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: .some(.none), bluetooth: .usable)

        let table = try XCTUnwrap(cars(quiet, snapshot, order: order).table).map(shown)
        XCTAssertEqual(table.count, 2)
        XCTAssertEqual(table[0].button, "停止")
        XCTAssertEqual(table[0].links, [.wifi])
        XCTAssertEqual(table[0].inUse, .wifi)
        XCTAssertEqual(
            table[1],
            Shown(
                title: "旅行车", subtitle: "未在投屏", found: false, links: [], button: "开始", canAct: false,
                opens: "车 " + Self.key("HU-WAGON")))
    }

    /// 说了「未找到车机」之后蓝牙听到了它：那一句不再是真话，那一行翻回「蓝牙已发现」和「开始投屏」。没听到时
    /// 照旧是「未找到车机」和「重试」。
    func testAfterNotFoundTheRowFlipsBackOnceBluetoothHearsTheCar() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        let stage = try XCTUnwrap(snapshot.lastFailure).stage
        snapshot.receivers = ReceiverList()
        snapshot.localAddresses = [Self.atHome]
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.lastReceiverEndpoint = "192.168.43.1:10930"
        snapshot.lastEnding?.peer = DiscoveredPeer(
            id: "bluetooth", name: "试驾车", sinkID: Self.easyConn, origin: .bluetooth)
        snapshot.lastEnding?.cause = .failed(CastFailure(stage: stage, reason: .carNotFound, detail: ""))
        let ending = try XCTUnwrap(snapshot.lastEnding)
        snapshot.cars = [
            away(
                "试驾车", "HU-MINE", last: true, usedAt: 300,
                activity: .ended(CarEnding(cause: .cast(ending.cause), route: .savedHotspot)))
        ]

        let notFound = try XCTUnwrap(cars(quiet, snapshot).table).map(shown)
        XCTAssertEqual(notFound.map(\.subtitle), ["未找到车机"])
        XCTAssertEqual(notFound.map(\.button), ["重试"])
        XCTAssertEqual(notFound.map(\.found), [false])

        let heard = try XCTUnwrap(cars(.heard(name: "TestCar-BT"), snapshot).table).map(shown)
        XCTAssertEqual(
            heard,
            [
                Shown(
                    title: "试驾车", subtitle: "蓝牙已发现", found: true, links: [.bluetooth], button: "开始",
                    canAct: true, opens: "车 " + Self.key("HU-MINE"))
            ])
    }

    /// 清单是空的（一台都没记过、网络上也没发现）：不摆这张表，照原来那样画——蓝牙里听到的那一台在最前面一组。
    /// 清单里只有蓝牙里听到、还没对上号的那几行时也一样：这一步它们不进表，不然同一台车表里一组、最前面一组。
    func testWithNoCarsTheHomeIsDrawnAsBefore() async throws {
        var snapshot = try await nothingGoingOn()
        let before = cars(.heard(name: "TestCar-BT"), snapshot)
        XCTAssertNil(before.table)
        XCTAssertEqual(before.card?.subtitle, "蓝牙已发现")

        let heardOnly = CarEntry(
            id: CarEntry.bluetoothIDPrefix + "0a1b2c", name: "TestCar-BT", sinkID: Self.easyConn,
            found: .bluetooth)
        snapshot.cars = [heardOnly]
        XCTAssertNil(cars(.heard(name: "TestCar-BT"), snapshot).table)
        // 记着一台、蓝牙里另听到一行：表里只有记着的那一台，听到的算在它名下。
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.cars = [away("试驾车", "HU-MINE", last: true, usedAt: 300), heardOnly]
        let table = try XCTUnwrap(cars(.heard(name: "TestCar-BT"), snapshot).table).map(shown)
        XCTAssertEqual(table.map(\.title), ["试驾车"])
        XCTAssertEqual(table.map(\.subtitle), ["蓝牙已发现"])
    }

    /// 蓝牙里听到的车机，控制器认出是哪一台用过的（那一项的 `found` 里带着蓝牙）：亮的是它自己那一行——绿点、
    /// 蓝牙图标、「蓝牙已发现」，点了按车机开投；不再算到上次用的那一台名下，最前面也不另摆一组。听到的那一台
    /// 有主了，别的车机找满一轮照样说得了「未发现」。一台都认不出时照旧算在上次用的那一台名下。
    func testTheCarHeardOverBluetoothLightsTheRowTheControllerRecognised() async throws {
        var snapshot = try await nothingGoingOn()
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        let mine = away("试驾车", "HU-MINE", last: true, usedAt: 300)
        var wagon = away("旅行车", "HU-WAGON", usedAt: 200)
        wagon.found = .bluetooth
        snapshot.cars = [mine, wagon]
        let heard: BluetoothCarConnection? = .some(.heard(name: "TestCar-BT"))
        var order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: heard, bluetooth: .usable)

        let table = try XCTUnwrap(cars(heard, snapshot, order: order).table)
        XCTAssertEqual(
            table.map(shown),
            [
                Shown(
                    title: "旅行车", subtitle: "蓝牙已发现", found: true, links: [.bluetooth], button: "开始",
                    canAct: true, opens: "车 " + Self.key("HU-WAGON")),
                Shown(
                    title: "试驾车", subtitle: "上次连接", found: false, links: [], button: "开始", canAct: true,
                    opens: "车 " + Self.key("HU-MINE")),
            ])
        XCTAssertEqual(table.map(\.carID), [Self.key("HU-WAGON"), Self.key("HU-MINE")], "点了都按车机开投")
        // 界面这一头的连接器还没报「听到了」（两头各听各的，差一步）：照控制器说的画，一样。
        XCTAssertEqual(
            try XCTUnwrap(cars(quiet, snapshot, order: order).table).map(shown).map(\.subtitle),
            ["蓝牙已发现", "上次连接"])
        // 找满一轮：听到的那一台有主了，上次用的那一台说得了「未发现」。
        searchedLongEnough(&snapshot)
        order = CastPresentation.carTableOrder(order, for: snapshot, connection: heard, bluetooth: .usable)
        let late = try XCTUnwrap(cars(heard, snapshot, order: order).table).map(shown)
        XCTAssertEqual(late.map(\.subtitle), ["蓝牙已发现", "上次连接 · 未发现"])
        XCTAssertEqual(late.map(\.footer), [nil, hint])

        // 一台都认不出（清单里没有哪一台带着蓝牙）：照旧算在上次用的那一台名下。
        snapshot.cars = [mine, away("旅行车", "HU-WAGON", usedAt: 200)]
        order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: heard, bluetooth: .usable)
        let unknown = try XCTUnwrap(cars(heard, snapshot, order: order).table).map(shown)
        XCTAssertEqual(unknown.map(\.title), ["试驾车", "旅行车"])
        XCTAssertEqual(unknown.map(\.subtitle), ["蓝牙已发现", "未发现"])
        XCTAssertEqual(unknown.map(\.found), [true, false])
    }

    /// 一台车两路都搜到着（网络上发现着、蓝牙里也听到着）：两个图标都画，蓝牙在前；那一句照网络上发现的说，
    /// 旁白说的是能直接投的那一路。投着的时候正在用的是 Wi‑Fi 那一路，蓝牙那个图标是灰的。
    func testACarFoundBothWaysShowsBothIcons() async throws {
        var snapshot = try await fourCars()
        snapshot.cars = snapshot.cars.map { car in
            guard car.id == Self.key("HU-MINE") else { return car }
            var both = car
            both.found.insert(.bluetooth)
            return both
        }
        let heard: BluetoothCarConnection? = .some(.heard(name: "TestCar-BT"))
        let order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: heard, bluetooth: .usable)
        let table = try XCTUnwrap(cars(heard, snapshot, order: order).table)
        XCTAssertEqual(table.map { shown($0).title }, ["试驾车", "越野车", "旅行车", "皮卡"], "最前面不另摆一组")
        XCTAssertEqual(table.map(\.links), [[.bluetooth, .wifi], [.wifi], [], []])
        XCTAssertEqual(table.map(\.inUse), [nil, nil, nil, nil])
        XCTAssertEqual(shown(table[0]).subtitle, "上次连接")
        XCTAssertEqual(chinese.spokenHowFound(table[0]), "Wi‑Fi 已发现")

        // 投着：这一台和车机的蓝牙连接还留着的，两个图标都在，亮的是 Wi‑Fi。
        let world = try await DemoWorld.freeze(at: .casting)
        var casting = await world.controller.snapshot
        let session = try XCTUnwrap(casting.session)
        XCTAssertEqual(session.peer.sinkID, Self.easyConn, "前提：演示里投的是亿连那一种")
        casting.selectedReceiverProtocol = session.peer.sinkID
        casting.cars = [
            CarEntry(
                id: "casting", name: session.peer.name, sinkID: session.peer.sinkID, remembered: true,
                lastUsedAt: Date(timeIntervalSince1970: 300), isLastUsed: true,
                found: [.network, .bluetooth],
                receiver: casting.receivers.rows.first { $0.peer.id == session.peer.id },
                settingsKey: "casting",
                activity: .session(.hotspotFromBluetooth))
        ]
        let live = try XCTUnwrap(cars(quiet, casting).table)
        XCTAssertEqual(live.map(\.links), [[.bluetooth, .wifi]])
        XCTAssertEqual(live.map(\.inUse), [.wifi])
    }

    /// App 自己接着办、换到蓝牙去要热点的那一段（没成之后）：是哪一台快照里写着（`autoRetry`，清单里那一台是
    /// `.retrying` 的换到蓝牙去要那一步），那一组算在它名下。
    func testWhenTheAppAsksACarByItselfTheGroupIsTheCarTheSnapshotNames() async throws {
        var snapshot = try await nothingGoingOn()
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        let peer = DiscoveredPeer(
            id: "192.168.43.1:10930", name: "试驾车", sinkID: Self.easyConn, identity: "HU-MINE")
        snapshot.autoRetry = AutoRetry(peer: peer, step: .askingCarOverBluetooth, retriesDone: 0, limit: 3)
        var mine = away(
            "试驾车", "HU-MINE", last: true, usedAt: 300,
            activity: .retrying(.askingCarOverBluetooth, retriesDone: 0, limit: 3))
        mine.found = .bluetooth
        snapshot.cars = [mine, away("旅行车", "HU-WAGON", usedAt: 200)]
        let asking: BluetoothCarConnection? = .some(.working(.asking))
        let order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: asking, bluetooth: .usable)

        let table = try XCTUnwrap(cars(asking, snapshot, order: order).table).map(shown)
        XCTAssertEqual(table.map(\.title), ["试驾车", "旅行车"])
        XCTAssertEqual(table.map(\.subtitle), ["正在获取车机热点", "未在投屏"])
        XCTAssertEqual(table.map(\.button), ["停止", "开始"])
        XCTAssertEqual(table.map(\.canAct), [true, false])
        XCTAssertEqual(table.map(\.links), [[.bluetooth], []])
        XCTAssertEqual(table.map(\.inUse), [.bluetooth, nil])
    }

    /// 经蓝牙要到热点、去连的那一段，那一次投屏的接收端是暂定的那一台，名字是蓝牙里的（没带名字就是「车机」）。
    /// 表里这一行还是清单里那一台车的，名字照它的：不在连的那几秒换成另一个名字、找到之后又换回来。
    func testTheRowKeepsTheCarsNameWhileTheCastIsOnTheProvisionalReceiver() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        let session = try XCTUnwrap(snapshot.session)
        XCTAssertEqual(session.peer.sinkID, Self.easyConn, "前提：演示里投的是亿连那一种")
        snapshot.selectedReceiverProtocol = Self.easyConn
        snapshot.session?.peer = DiscoveredPeer(
            id: "bluetooth", name: "TestCar-BT", sinkID: Self.easyConn, origin: .bluetooth)
        snapshot.receivers = ReceiverList()
        snapshot.cars = [
            away("旅行车", "HU-WAGON", last: true, usedAt: 200, activity: .session(.hotspotFromBluetooth))
        ]
        let table = try XCTUnwrap(cars(quiet, snapshot).table).map(shown)
        XCTAssertEqual(table.map(\.title), ["旅行车"])
        XCTAssertEqual(table.map(\.button), ["停止"])
        XCTAssertEqual(table.map(\.inUse), [.wifi])
    }

    /// 头一趟（这台车机还没投成过）：蓝牙里听到车机、点了那一组、要到热点之后那一次投屏没成。清单里那一次算在
    /// 暂定的那一行名下——没记过，控制器不认它的标识。蓝牙这时听着车机，那一组的「重试」是再经蓝牙向车机要一遍；
    /// 蓝牙里暂时没听到车机时那一行也给「重试」：走按车机开投的入口（带暂定那一行的标识），控制器认得出它说的
    /// 是经蓝牙去连、没成的那一次，再经蓝牙向车机要一遍。
    func testRetryAfterTheFirstCastFromBluetoothFailedAsksTheCarAgain() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        let stage = try XCTUnwrap(snapshot.lastFailure).stage
        snapshot.receivers = ReceiverList()
        snapshot.localAddresses = [Self.atHome]
        snapshot.lastReceiver = nil
        snapshot.lastReceiverEndpoint = nil
        snapshot.lastEnding?.peer = DiscoveredPeer(
            id: "bluetooth", name: "TestCar-BT", sinkID: Self.easyConn, origin: .bluetooth)
        snapshot.lastEnding?.cause = .failed(
            CastFailure(stage: stage, reason: .phoneDidNotConnectOnHotspot, detail: ""))
        let ending = try XCTUnwrap(snapshot.lastEnding)
        snapshot.cars = [
            CarEntry(
                id: CarEntry.bluetoothIDPrefix + "pending", name: "TestCar-BT", sinkID: Self.easyConn,
                activity: .ended(CarEnding(cause: .cast(ending.cause), route: .hotspotFromBluetooth)))
        ]

        let heard = try XCTUnwrap(cars(.heard(name: "TestCar-BT"), snapshot).table).map(shown)
        XCTAssertEqual(heard.map(\.title), ["TestCar-BT"])
        XCTAssertEqual(heard.map(\.button), ["重试（蓝牙那一组）"], "再经蓝牙向车机要一遍")
        XCTAssertEqual(heard.map(\.canAct), [true])
        XCTAssertEqual(heard.map(\.opens), ["行 bluetooth"], "点那一行进这一次的详情")

        // 蓝牙里暂时没听到车机（比如车机在重启）：那一行照样给「重试」——走按车机开投的入口，控制器再经蓝牙向
        // 车机要一遍，没听到也去（通道自己先听一段）。原先这时只有灰着的「开始投屏」。
        let quietNow = try XCTUnwrap(cars(notHeard, snapshot).table).map(shown)
        XCTAssertEqual(quietNow.map(\.title), ["TestCar-BT"])
        XCTAssertEqual(quietNow.map(\.subtitle), heard.map(\.subtitle), "那一句还是那一次为什么没成")
        XCTAssertEqual(quietNow.map(\.button), ["重试"])
        XCTAssertEqual(quietNow.map(\.canAct), [true])
        XCTAssertEqual(quietNow.map(\.opens), ["行 bluetooth"], "点那一行照样进这一次的详情")
        let table = try XCTUnwrap(cars(notHeard, snapshot).table)
        XCTAssertEqual(table.map(\.carID), [CarEntry.bluetoothIDPrefix + "pending"], "带的是暂定那一行的标识")

        // 「添加车机」（手填热点去连的）留下的那一行不一样：它再来一遍从表单进，按钮照旧是灰的。
        var typed = snapshot
        typed.cars = [
            CarEntry(
                id: CarEntry.bluetoothIDPrefix + "pending", name: "TestCar-BT", sinkID: Self.easyConn,
                activity: .ended(CarEnding(cause: .cast(ending.cause), route: .savedHotspot)))
        ]
        let typedRow = try XCTUnwrap(cars(notHeard, typed).table).map(shown)
        XCTAssertEqual(typedRow.map(\.button), ["开始"])
        XCTAssertEqual(typedRow.map(\.canAct), [false], "没有地址，重试不了")
    }

    /// 「添加车机」那一行：选的是蓝牙帮得上的那一种车机协议、这条路接着时摆在车机那几组下面，清单空着也摆；
    /// 有车机在投、蓝牙那一头在办时点不了（一次只办一台）；没接这条路、选了别的协议不摆。
    func testAddingACarIsOfferedBelowTheCarsAndWaitsWhileOneIsBusy() async throws {
        var snapshot = try await nothingGoingOn()
        let empty = cars(quiet, snapshot, addsCars: true)
        XCTAssertNil(empty.table, "前提：清单空着")
        XCTAssertEqual(empty.addCar, AddCarRow(title: "添加车机", canAct: true))
        XCTAssertNil(cars(quiet, snapshot).addCar, "没接这条路：不摆")
        XCTAssertEqual(cars(quiet, snapshot, addsCars: true, in: english).addCar?.title, "Add a Car")

        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.cars = [away("试驾车", "HU-MINE", last: true, usedAt: 300)]
        XCTAssertEqual(cars(quiet, snapshot, addsCars: true).addCar?.canAct, true)
        XCTAssertEqual(cars(notHeard, snapshot, bluetooth: .off, addsCars: true).addCar?.canAct, true, "不看蓝牙")
        XCTAssertEqual(
            cars(.working(.asking), snapshot, addsCars: true).addCar?.canAct, false,
            "蓝牙那一头正替一台车机要热点：等它办完")

        let world = try await DemoWorld.freeze(at: .casting)
        var casting = await world.controller.snapshot
        XCTAssertEqual(casting.session?.peer.sinkID, Self.easyConn, "前提：演示里投的是亿连那一种")
        casting.selectedReceiverProtocol = Self.easyConn
        XCTAssertEqual(cars(quiet, casting, addsCars: true).addCar?.canAct, false, "正在投一台：等它停了")

        snapshot.selectedReceiverProtocol = SinkID("carlife")
        XCTAssertNil(cars(quiet, snapshot, addsCars: true).addCar, "选的协议没有这条路：不摆")
    }

    /// 「添加车机」点了之后：那一次投屏先在暂定的那一台上（还没在网络上找到车机），清单里是没记过的一行，叫
    /// 「车机」。表里照它画一行——给「停止投屏」、Wi‑Fi 那一路点亮；「添加车机」这时点不了。旁边记着的车机留在
    /// 表里、按钮是灰的。
    func testAnAddedCarHasItsOwnRowUntilTheCarIsFound() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        XCTAssertEqual(snapshot.session?.peer.sinkID, Self.easyConn, "前提：演示里投的是亿连那一种")
        snapshot.selectedReceiverProtocol = Self.easyConn
        snapshot.session?.peer = DiscoveredPeer(
            id: "bluetooth", name: "车机", sinkID: Self.easyConn, origin: .bluetooth)
        snapshot.receivers = ReceiverList()
        let added = CarEntry(
            id: CarEntry.bluetoothIDPrefix + "pending", name: "车机", sinkID: Self.easyConn,
            activity: .session(.savedHotspot))
        snapshot.cars = [added]

        let alone = cars(quiet, snapshot, addsCars: true)
        let table = try XCTUnwrap(alone.table).map(shown)
        XCTAssertEqual(table.map(\.title), ["车机"])
        XCTAssertEqual(table.map(\.button), ["停止"])
        XCTAssertEqual(table.map(\.found), [true], "有一次投屏在它名下走着")
        XCTAssertEqual(table.map(\.links), [[.wifi]])
        XCTAssertEqual(table.map(\.inUse), [.wifi])
        XCTAssertEqual(alone.addCar, AddCarRow(title: "添加车机", canAct: false))
        XCTAssertNil(alone.card, "不另摆蓝牙那一组")

        snapshot.cars = [added, away("旅行车", "HU-WAGON", last: true, usedAt: 200)]
        let beside = try XCTUnwrap(cars(quiet, snapshot, addsCars: true).table).map(shown)
        XCTAssertEqual(beside.map(\.title), ["车机", "旅行车"])
        XCTAssertEqual(beside.map(\.button), ["停止", "开始"])
        XCTAssertEqual(beside.map(\.canAct), [true, false])
    }

    /// 「添加车机」没找到车机：暂定的那一行留着说没成，按钮是灰的（它没有地址，再来一遍从「添加车机」进——那一行
    /// 又点得了）。旁边有上次用的那一台时不算到它名下：它自己那一行照没在办的画，「开始投屏」连的是它自己；
    /// 没成的那一行不给「重试」（原先并进替上次那一台说话的那一组，「重试」点了什么都不做）。
    func testAnAddedCarThatWasNotFoundKeepsItsOwnRowAndIsNotTheLastCars() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        let stage = try XCTUnwrap(snapshot.lastFailure).stage
        snapshot.receivers = ReceiverList()
        snapshot.localAddresses = [Self.atHome]
        snapshot.lastReceiver = nil
        snapshot.lastReceiverEndpoint = nil
        snapshot.lastEnding?.peer = DiscoveredPeer(
            id: "bluetooth", name: "车机", sinkID: Self.easyConn, origin: .bluetooth)
        snapshot.lastEnding?.cause = .failed(CastFailure(stage: stage, reason: .carNotFound, detail: ""))
        let ending = try XCTUnwrap(snapshot.lastEnding)
        let added = CarEntry(
            id: CarEntry.bluetoothIDPrefix + "pending", name: "车机", sinkID: Self.easyConn,
            activity: .ended(CarEnding(cause: .cast(ending.cause), route: .savedHotspot)))
        let notFound = Shown(
            title: "车机", subtitle: "未找到车机", found: false, links: [], button: "开始", canAct: false,
            opens: "行 bluetooth")
        snapshot.cars = [added]

        let alone = cars(notHeard, snapshot, addsCars: true)
        XCTAssertEqual(try XCTUnwrap(alone.table).map(shown), [notFound])
        XCTAssertEqual(alone.addCar, AddCarRow(title: "添加车机", canAct: true))

        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-WAGON", name: "旅行车")
        snapshot.cars = [added, away("旅行车", "HU-WAGON", last: true, usedAt: 200)]
        searchedLongEnough(&snapshot)
        let order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: notHeard, bluetooth: .usable)
        let beside = cars(notHeard, snapshot, order: order, addsCars: true)
        XCTAssertEqual(
            try XCTUnwrap(beside.table).map(shown),
            [
                Shown(
                    title: "旅行车", subtitle: "上次连接 · 未发现", found: false, links: [], button: "开始",
                    canAct: true, footer: hint, opens: "车 " + Self.key("HU-WAGON")),
                notFound,
            ])
        XCTAssertEqual(beside.addCar, AddCarRow(title: "添加车机", canAct: true))
    }

    /// 「添加车机」的表单：两样都填了才点得了（没有密码的热点这条路不办）；填的不对说哪里不对、点不了；名称首尾
    /// 带空白只提醒、照样点得了。
    func testTheAddCarFormNeedsBothTheNameAndThePassword() {
        let blank = chinese.addCarSection(WiFiForm())
        XCTAssertEqual(blank.title, "添加车机")
        XCTAssertEqual(blank.submitTitle, "开始投屏")
        XCTAssertEqual(blank.footer, "填写车机热点的名称和密码。CastLink 将连接该热点并查找车机。")
        XCTAssertEqual([blank.nameLabel, blank.passwordLabel], ["名称", "密码"])
        XCTAssertNil(blank.submit)
        XCTAssertNil(blank.problem, "还没填：不说哪里不对")
        XCTAssertNil(chinese.addCarSection(WiFiForm(networkName: "Car-AP-TEST")).submit, "只填了名称")
        XCTAssertNil(chinese.addCarSection(WiFiForm(password: "car-pass-test")).submit, "只填了密码")

        let filled = WiFiForm(networkName: "Car-AP-TEST", password: "car-pass-test")
        XCTAssertEqual(chinese.addCarSection(filled).submit, filled)
        XCTAssertNil(chinese.addCarSection(filled).problem)

        let short = chinese.addCarSection(WiFiForm(networkName: "Car-AP-TEST", password: "short"))
        XCTAssertNil(short.submit, "密码不到 8 个字节：点不了")
        XCTAssertNotNil(short.problem)

        let spaced = chinese.addCarSection(WiFiForm(networkName: "Car-AP-TEST ", password: "car-pass-test"))
        XCTAssertNotNil(spaced.submit, "名称末尾带空白：只提醒")
        XCTAssertNotNil(spaced.problem)

        XCTAssertEqual(
            english.addCarSection(WiFiForm()).footer,
            "Enter the name and password of the car’s hotspot. CastLink will join it and look for the car.")
        XCTAssertEqual(english.addCarSection(WiFiForm()).title, "Add a Car")
    }

    /// 交给控制器的那一组：热点照填的带；找到车机之前那一行叫「车机」，不叫填的热点名称——接收端的名字会进诊断
    /// 记录和投屏记录，Wi‑Fi 的名称不进那两处。
    func testTheCarBeingAddedIsNotNamedAfterItsHotspot() {
        let filled = WiFiForm(networkName: "Car-AP-TEST", password: "car-pass-test")
        let request = chinese.newCarRequest(filled)
        XCTAssertEqual(request.name, "车机")
        XCTAssertEqual(
            request.wifi, CarWiFiCredentials(networkName: "Car-AP-TEST", password: "car-pass-test"))
        XCTAssertEqual(english.newCarRequest(filled).name, "Car")
    }

    /// 没允许这个 App 用蓝牙时带箭头的那一句摆在哪：清单空着是「正在搜索车机（未允许使用蓝牙）」那一行自己；
    /// 表摆着是表下面单独一行，只在蓝牙帮得上时说——车机都在网络上搜到了、正投着就不说。
    func testWhereTheLineThatOpensSettingsGoesWhenBluetoothIsNotAllowed() async throws {
        var snapshot = try await nothingGoingOn()
        let empty = cars(quiet, snapshot, bluetooth: .notAllowed)
        XCTAssertNil(empty.table)
        XCTAssertEqual(empty.searchingLine, "正在搜索车机（未允许使用蓝牙）")
        XCTAssertEqual(empty.bluetoothPermission, .onTheSearchingLine)
        XCTAssertNil(cars(quiet, snapshot, bluetooth: .off).bluetoothPermission, "关着的那一种没有箭头")

        let found = try await fourCars()
        XCTAssertEqual(
            cars(quiet, found, bluetooth: .notAllowed).bluetoothPermission, .below("未允许使用蓝牙"),
            "表里有没搜到的记着的车：说")
        var allFound = found
        allFound.cars = found.cars.filter { $0.found.contains(.network) }
        XCTAssertNil(cars(quiet, allFound, bluetooth: .notAllowed).bluetoothPermission, "都搜到了：不说")
        snapshot.selectedReceiverProtocol = SinkID("carlife")
        XCTAssertNil(cars(quiet, snapshot, bluetooth: .notAllowed).bluetoothPermission, "选的协议用不着蓝牙：不说")
        XCTAssertEqual(
            cars(quiet, found, bluetooth: .notAllowed, in: english).bluetoothPermission,
            .below("Bluetooth not allowed"))
    }

    /// 先后：搜到了就上去；掉下来要等这一边说得了「找过了、没找到」；别的不动。
    func testARowOnlyMovesWhenItIsFoundOrSaidNotFound() async throws {
        var snapshot = try await fourCars()
        var order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: .some(.none), bluetooth: .usable)
        let titles = { (snapshot: CastSnapshot, order: CarTableOrder, connection: BluetoothCarConnection?) in
            try XCTUnwrap(self.cars(connection, snapshot, order: order).table).map { self.shown($0).title }
        }
        XCTAssertEqual(try titles(snapshot, order, quiet), ["试驾车", "越野车", "旅行车", "皮卡"])

        // 上次用的那一台从网络上撤了，这一边还没找满一轮：留在上面那一段，不挪。
        let mineAway = away("试驾车", "HU-MINE", last: true, usedAt: 300)
        snapshot.receivers.apply(.disappeared(id: "192.0.2.11:10930"), from: Self.easyConn)
        snapshot.cars = snapshot.cars.map { $0.id == mineAway.id ? mineAway : $0 }
        order = CastPresentation.carTableOrder(
            order, for: snapshot, connection: .some(.none), bluetooth: .usable)
        XCTAssertEqual(try titles(snapshot, order, quiet), ["试驾车", "越野车", "旅行车", "皮卡"])

        // 找满了、没找到：掉到下面那一段，排在它头一回出现时的位置上。
        searchedLongEnough(&snapshot)
        order = CastPresentation.carTableOrder(
            order, for: snapshot, connection: .some(.notHeard(stillListening: true)), bluetooth: .usable)
        XCTAssertEqual(try titles(snapshot, order, notHeard), ["越野车", "试驾车", "旅行车", "皮卡"])

        // 蓝牙里听到了一台（算在上次用的那一台名下）：它回到上面那一段。
        order = CastPresentation.carTableOrder(
            order, for: snapshot, connection: .some(.heard(name: nil)), bluetooth: .usable)
        XCTAssertEqual(try titles(snapshot, order, .heard(name: nil)), ["试驾车", "越野车", "旅行车", "皮卡"])
        XCTAssertEqual(
            try XCTUnwrap(cars(.heard(name: nil), snapshot, order: order).table).map(shown).map(\.found),
            [true, true, false, false])
    }

    /// 记着的每一台都进得了车机页，「自动连接」「删除此车机」每台都有——不只上次用的那一台。
    func testEveryRememberedCarHasItsOwnPage() async throws {
        var snapshot = try await nothingGoingOn()
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.cars = [
            away("试驾车", "HU-MINE", last: true, usedAt: 300), away("旅行车", "HU-WAGON", usedAt: 200),
        ]
        let other = try XCTUnwrap(chinese.carDetails(forKey: Self.key("HU-WAGON"), in: snapshot))
        XCTAssertFalse(other.isListed)
        XCTAssertEqual(other.row.peer.identity, "HU-WAGON")
        XCTAssertEqual(other.row.peer.name, "旅行车")
        XCTAssertFalse(other.row.isLastUsed)
        XCTAssertEqual(CastPresentation.wifiKey(for: other.row.peer), Self.key("HU-WAGON"))
        let management = try XCTUnwrap(chinese.carManagement(about: other.row, in: snapshot))
        XCTAssertEqual(management.receiverKey, Self.key("HU-WAGON"))
        XCTAssertTrue(management.canDelete)
        XCTAssertNil(chinese.carDetails(forKey: Self.key("HU-NOBODY"), in: snapshot), "没记过的那一把键对不上谁")
    }
}
