import CastLinkCore
import CastLinkPorts
import XCTest

@testable import CastLinkAppCore

/// 首页那张车机清单是怎么从「用过的车机」和「网络上发现的」拼出来的（`CarListBuilder`，纯函数）。
final class CarListBuilderTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let browser = SinkID("browser.receiver")
    private static let source = SourceID("test.screen")

    private static func remembered(
        _ identity: String, name: String = "试驾车", at endpoint: String? = "192.168.43.1:10930",
        used seconds: TimeInterval? = 10, sink: SinkID = easyConn
    ) -> RememberedCar {
        RememberedCar(
            sinkID: sink.raw, identity: identity, name: name,
            lastUsedAt: seconds.map { Date(timeIntervalSince1970: 1_800_000_000 + $0) }, endpoint: endpoint)
    }

    private static func row(
        _ identity: String?, name: String = "试驾车", at endpoint: String = "192.168.43.1:10930",
        origin: DiscoveredPeer.Origin = .announced
    ) -> ReceiverRow {
        ReceiverRow(
            peer: DiscoveredPeer(
                id: endpoint, name: name, sinkID: easyConn, identity: identity, origin: origin),
            isLastUsed: false)
    }

    private func cars(
        selected: SinkID? = easyConn, remembered: [RememberedCar] = [], rows: [ReceiverRow] = [],
        lastUsed: RememberedReceiver? = nil, casting: CarListBuilder.Casting? = nil,
        ended: CarListBuilder.Ended? = nil, pending: [CarListBuilder.Pending] = [],
        deleting: Set<String> = [], bluetooth: [CarListBuilder.HeardCar] = [],
        bluetoothLinkKeptWith: String? = nil, bluetoothAsk: CarListBuilder.BluetoothAsk? = nil,
        onNetworks: Set<String> = []
    ) -> [CarEntry] {
        CarListBuilder.cars(
            selected: selected, listed: [Self.easyConn], remembered: remembered, rows: rows,
            lastUsed: lastUsed,
            casting: casting, ended: ended, pending: pending, deleting: deleting, bluetooth: bluetooth,
            bluetoothLinkKeptWith: bluetoothLinkKeptWith, bluetoothAsk: bluetoothAsk,
            phoneIsOn: { onNetworks.contains($0) })
    }

    /// 控制器经蓝牙向一台车机要热点的那一回挂在它那一行：在办的说到哪一步，没成的说原因（盖过它上一次投屏的
    /// 收场——那在这一回之前）。同一行上「自己接着办的那一段」和在走的投屏排在它前面。清单里没有这一台时不为它
    /// 另起一行；别的行不动。
    func testABluetoothAskIsHungOnTheCarItIsFor() {
        let (one, two) = (Self.remembered("HU-1", name: "一号"), Self.remembered("HU-2", name: "二号"))
        let (first, second) = ("easyconn.reverse|HU-1", "easyconn.reverse|HU-2")
        func activities(
            _ ask: CarListBuilder.BluetoothAsk?, ended: CarListBuilder.Ended? = nil,
            pending: [CarListBuilder.Pending] = [], casting: CarListBuilder.Casting? = nil
        ) -> [CarActivity] {
            cars(
                remembered: [one, two], casting: casting, ended: ended, pending: pending, bluetoothAsk: ask
            ).map(\.activity)
        }
        let working = CarListBuilder.BluetoothAsk(carID: second, state: .working(.asking))
        let failed = CarListBuilder.BluetoothAsk(carID: second, state: .failed(.carNotReached))
        let gaveUp = CarActivity.ended(CarEnding(cause: .bluetooth(.carNotReached)))
        XCTAssertEqual(activities(working), [.none, .bluetooth(.asking)])
        XCTAssertEqual(activities(failed), [.none, gaveUp])

        let peer = DiscoveredPeer(
            id: "192.168.43.1:10930", name: "二号", sinkID: Self.easyConn, identity: "HU-2")
        let before = CarListBuilder.Ended(
            carID: nil, ending: SessionEnding(peer: peer, source: Self.source, cause: .stoppedInApp),
            route: .presentNetwork)
        XCTAssertEqual(activities(working, ended: before), [.none, .bluetooth(.asking)])
        XCTAssertEqual(activities(failed, ended: before), [.none, gaveUp], "没成的盖过上一次投屏的收场")

        let retrying = CarListBuilder.Pending(
            carID: nil, peer: peer, what: .retrying(.askingCarOverBluetooth, retriesDone: 1, limit: 3))
        XCTAssertEqual(
            activities(working, pending: [retrying]),
            [.none, .retrying(.askingCarOverBluetooth, retriesDone: 1, limit: 3)], "自己接着办的那一段在前")
        let casting = CarListBuilder.Casting(carID: nil, peer: peer, route: .presentNetwork, joinWait: nil)
        XCTAssertEqual(activities(failed, casting: casting), [.none, .session(.presentNetwork)])

        let stranger = CarListBuilder.BluetoothAsk(carID: "easyconn.reverse|HU-9", state: .working(.asking))
        XCTAssertEqual(activities(stranger), [.none, .none], "清单里没有的那一台不另起一行")
        XCTAssertEqual(cars(remembered: [one, two], bluetoothAsk: stranger).map(\.id), [first, second])
    }

    /// 经蓝牙向一台车机要着热点、已经碰到它了（在连、在配对、在问、在等、在交给投屏）：它算「蓝牙里发现着」——
    /// 办的时候我们自己不听广播，听到过的都不算发现着，不这样的话正和它说着话，它那一行的蓝牙图标却是灰的。
    /// 还在找、还没碰到它（`searching`）和歇着等间隔的（`resting`）不算；没要到的不算。自己接着办的那一段盖在
    /// 这一行上时一样算。
    func testACarBeingAskedOverBluetoothCountsAsFoundOverBluetoothOnceItWasMet() {
        let (one, two) = (Self.remembered("HU-1", name: "一号"), Self.remembered("HU-2", name: "二号"))
        let second = "easyconn.reverse|HU-2"
        func found(_ state: CarListBuilder.BluetoothAsk.State, pending: [CarListBuilder.Pending] = [])
            -> [CarFound]
        {
            cars(
                remembered: [one, two], pending: pending,
                bluetoothAsk: CarListBuilder.BluetoothAsk(carID: second, state: state)
            ).map(\.found)
        }
        for step in [BluetoothCarConnection.Step.reaching, .pairing, .asking, .waiting, .handing] {
            XCTAssertEqual(found(.working(step)), [[], .bluetooth], "\(step)")
        }
        for step in [BluetoothCarConnection.Step.searching, .resting] {
            XCTAssertEqual(found(.working(step)), [[], []], "\(step)：还没碰到它")
        }
        XCTAssertEqual(found(.failed(.carNotReached)), [[], []], "没要到的不算")
        let peer = DiscoveredPeer(
            id: "192.168.43.1:10930", name: "二号", sinkID: Self.easyConn, identity: "HU-2")
        let retrying = CarListBuilder.Pending(
            carID: nil, peer: peer, what: .retrying(.askingCarOverBluetooth, retriesDone: 0, limit: 3))
        XCTAssertEqual(found(.working(.asking), pending: [retrying]), [[], .bluetooth])
    }

    /// 同一个身份在网络上有两行（车机换了地址而旧的那一条还没撤、两个地址上各报了一条）：清单里还是一台。
    /// 用过的那一台照旧是用过的、带着上次用的时刻，不被后一行盖成「没用过的」；没用过的也只占一行。接的是
    /// 头一行。
    func testTwoRowsOfOneIdentityAreOneCar() {
        let first = Self.row("HU-1", name: "一号", at: "192.168.43.1:10930")
        let second = Self.row("HU-1", name: "一号", at: "192.168.50.1:10930")
        let known = cars(remembered: [Self.remembered("HU-1", name: "一号")], rows: [first, second])
        XCTAssertEqual(known.map(\.id), ["easyconn.reverse|HU-1"])
        XCTAssertEqual(known.first?.remembered, true)
        XCTAssertNotNil(known.first?.lastUsedAt)
        XCTAssertEqual(known.first?.found, .network)
        XCTAssertEqual(known.first?.receiver, first)

        let fresh = cars(rows: [first, second])
        XCTAssertEqual(fresh.map(\.id), ["easyconn.reverse|HU-1"])
        XCTAssertEqual(fresh.first?.receiver, first, "接的是头一行")
        XCTAssertEqual(fresh.first?.remembered, false)
    }

    /// 蓝牙里听到的每一台各占一行：`id` 是 `ble|` 加设备摘要；此刻发现着的带「蓝牙」，不听了之后留着的不带；
    /// 没带名字的名字是空的；不是用过的车机，名下存不了东西，没有网络上的那一台。和网络上的、用过的各是各的行
    /// （还没对上号）。选的是别的协议时不列。
    func testCarsHeardOverBluetoothTakeTheirOwnRows() {
        let heard = [
            CarListBuilder.HeardCar(digest: "sha256:0a1b2c3d", name: "试驾车", found: true),
            CarListBuilder.HeardCar(digest: "sha256:99887766", name: nil, found: false),
        ]
        let list = cars(remembered: [Self.remembered("HU-1")], rows: [Self.row("HU-1")], bluetooth: heard)
        XCTAssertEqual(
            list.map(\.id), ["ble|sha256:0a1b2c3d", "ble|sha256:99887766", "easyconn.reverse|HU-1"])
        XCTAssertEqual(list.map(\.found), [.bluetooth, [], .network])
        XCTAssertEqual(list.map(\.name), ["试驾车", "", "试驾车"])
        for row in list.prefix(2) {
            XCTAssertFalse(row.remembered)
            XCTAssertNil(row.settingsKey)
            XCTAssertNil(row.receiver)
            XCTAssertEqual(row.sinkID, Self.easyConn)
            XCTAssertTrue(row.id.hasPrefix(CarEntry.bluetoothIDPrefix))
        }
        XCTAssertEqual(cars(selected: Self.browser, bluetooth: heard), [])
    }

    /// 和车机的蓝牙连接留着的时候：那一台（给的是它在清单里的 `id`）多算一样「蓝牙里发现着」，在不在投都算；
    /// 别的车机不沾。网络上没搜到的用过的那一台也算（手里连着它）。清单里没有这一台时不为它另起一行；不给就
    /// 没有哪一台沾得上。
    func testAKeptBluetoothLinkMarksThatCarWhetherOrNotItIsBeingCast() {
        let one = Self.row("HU-1", name: "一号")
        let two = Self.row("HU-2", name: "二号", at: "192.168.50.1:10930")
        let casting = CarListBuilder.Casting(
            carID: nil, peer: one.peer, route: .hotspotFromBluetooth, joinWait: nil)
        let id = CarListBuilder.id(for: casting)
        XCTAssertEqual(id, "easyconn.reverse|HU-1")
        let kept = cars(rows: [one, two], casting: casting, bluetoothLinkKeptWith: id)
        XCTAssertEqual(kept.map(\.found), [[.network, .bluetooth], .network])
        let dropped = cars(rows: [one, two], casting: casting)
        XCTAssertEqual(dropped.map(\.found), [.network, .network])
        let idle = cars(rows: [one, two], bluetoothLinkKeptWith: id)
        XCTAssertEqual(idle.map(\.found), [[.network, .bluetooth], .network], "没在投也算")
        let away = cars(remembered: [Self.remembered("HU-1", name: "一号")], bluetoothLinkKeptWith: id)
        XCTAssertEqual(away.map(\.found), [.bluetooth], "网络上没搜到的那一台：手里连着它")
        let unlisted = cars(rows: [two], bluetoothLinkKeptWith: id)
        XCTAssertEqual(unlisted.map(\.id), ["easyconn.reverse|HU-2"], "清单里没有的不另起一行")
        XCTAssertEqual(unlisted.map(\.found), [.network])

        // 暂定的那一台（还没在网络上找到）照起头时知道的那一台认。
        let pending = CarListBuilder.Casting(
            carID: "easyconn.reverse|HU-2",
            peer: Self.row(nil, name: "二号", origin: .bluetooth).peer, route: .hotspotFromBluetooth,
            joinWait: nil)
        XCTAssertEqual(CarListBuilder.id(for: pending), "easyconn.reverse|HU-2")
    }

    /// 选的不是车机那几种投屏协议（浏览器、一种都没选）：清单是空的，哪怕记着车机、网络上有那种协议的接收端、
    /// 正往它投着、上一次收场说的是它。
    func testThereIsNoListForAProtocolThatHasNoCars() {
        let known = [Self.remembered("HU-1")]
        XCTAssertEqual(cars(selected: Self.browser, remembered: known), [])
        XCTAssertEqual(cars(selected: nil, remembered: known), [])
        XCTAssertEqual(cars(remembered: known).count, 1, "前提：选的是车机那一种时有")

        let page = DiscoveredPeer(id: "browser", name: "车机浏览器", sinkID: Self.browser)
        XCTAssertEqual(
            cars(
                selected: Self.browser, rows: [ReceiverRow(peer: page, isLastUsed: false)],
                casting: CarListBuilder.Casting(
                    carID: nil, peer: page, route: .presentNetwork, joinWait: nil),
                ended: CarListBuilder.Ended(
                    carID: nil, ending: SessionEnding(peer: page, source: Self.source, cause: .stoppedInApp),
                    route: .presentNetwork)), [])
    }

    /// 选的是车机那一种，可这一次投屏、上一次的收场说的是别的协议的接收端（投着的时候换了选定的协议）：不往
    /// 这张清单里挂。
    func testACastOrAnEndingOnAnotherProtocolIsNotHungOnTheList() {
        let page = DiscoveredPeer(id: "browser", name: "车机浏览器", sinkID: Self.browser)
        XCTAssertEqual(
            cars(
                casting: CarListBuilder.Casting(carID: nil, peer: page, route: .presentNetwork, joinWait: nil)
            ),
            [])
        XCTAssertEqual(
            cars(
                ended: CarListBuilder.Ended(
                    carID: nil, ending: SessionEnding(peer: page, source: Self.source, cause: .stoppedInApp),
                    route: .presentNetwork)), [])
    }

    /// 用过的车机没搜到也列着：名字是记着的，没搜到，带着名下存东西的键；手机在不在它上次的网段上照记着的
    /// 端点算，没记过端点的说不出。别的协议的不列。
    func testARememberedCarThatIsNotFoundIsStillListed() {
        let list = cars(
            remembered: [
                Self.remembered("HU-1", name: "一号", at: "192.168.43.1:10930"),
                Self.remembered("HU-2", name: "二号", at: "192.168.50.1:10930"),
                Self.remembered("HU-3", name: "", at: nil, used: nil),
                Self.remembered("HU-X", sink: SinkID("carlife")),
            ], lastUsed: RememberedReceiver(sinkID: "easyconn.reverse", identity: "HU-2", name: "二号"),
            onNetworks: ["192.168.43.1:10930"])
        XCTAssertEqual(
            list.map(\.id), ["easyconn.reverse|HU-1", "easyconn.reverse|HU-2", "easyconn.reverse|HU-3"])
        let (one, two, three) = (list[0], list[1], list[2])
        XCTAssertEqual(one.name, "一号")
        XCTAssertTrue(one.remembered)
        XCTAssertEqual(one.found, [])
        XCTAssertNil(one.receiver)
        XCTAssertEqual(one.settingsKey, "easyconn.reverse|HU-1")
        XCTAssertEqual(one.lastUsedAt, Date(timeIntervalSince1970: 1_800_000_010))
        XCTAssertEqual(one.phoneIsOnItsNetwork, true)
        XCTAssertFalse(one.isLastUsed)
        XCTAssertEqual(two.phoneIsOnItsNetwork, false)
        XCTAssertTrue(two.isLastUsed, "自动连接认的那一台")
        XCTAssertNil(three.phoneIsOnItsNetwork, "没记过端点：说不出")
        XCTAssertNil(three.lastUsedAt)
        XCTAssertEqual(three.activity, .none)
    }

    /// 用过的车机在网络上发现了：还是那一项、那个 `id`，标上「网络上发现」，带着网络上的那一行；名字用网络上
    /// 报的；这时不说手机在不在它上次的网段上。地址换了也还是它（按身份认）。
    func testARememberedCarFoundOnTheNetworkKeepsItsEntry() {
        let moved = Self.row("HU-1", name: "一号（新名字）", at: "192.168.43.9:10930")
        let list = cars(remembered: [Self.remembered("HU-1", name: "一号")], rows: [moved])
        XCTAssertEqual(list.count, 1, "一台车一项")
        XCTAssertEqual(list[0].id, "easyconn.reverse|HU-1")
        XCTAssertEqual(list[0].found, .network)
        XCTAssertEqual(list[0].receiver, moved)
        XCTAssertEqual(list[0].name, "一号（新名字）")
        XCTAssertTrue(list[0].remembered)
        XCTAssertNil(list[0].phoneIsOnItsNetwork)
    }

    /// 没用过、这次在网络上发现的也在清单里：带身份的按身份给 `id`，名下存得了东西；广播里不带标识的按地址
    /// 给 `id`，名下那一份是同一种协议共用的；扫描出来的名下什么都不存。
    func testCarsFoundOnTheNetworkThatWereNeverUsedAreListedToo() {
        let list = cars(rows: [
            Self.row("HU-9", name: "新车"),
            Self.row(nil, name: "无标识", at: "192.168.43.2:10930"),
            Self.row(nil, name: "车机（192.168.43.3）", at: "192.168.43.3:10930", origin: .probed),
        ])
        let byName = Dictionary(uniqueKeysWithValues: list.map { ($0.name, $0) })
        XCTAssertEqual(list.count, 3)
        XCTAssertEqual(byName["新车"]?.id, "easyconn.reverse|HU-9")
        XCTAssertEqual(byName["新车"]?.settingsKey, "easyconn.reverse|HU-9")
        XCTAssertEqual(byName["新车"]?.remembered, false)
        XCTAssertEqual(byName["新车"]?.found, .network)
        XCTAssertEqual(byName["无标识"]?.id, "easyconn.reverse|@192.168.43.2:10930")
        XCTAssertEqual(byName["无标识"]?.settingsKey, "easyconn.reverse|", "没有身份的同一种协议共用一份")
        XCTAssertEqual(byName["车机（192.168.43.3）"]?.id, "easyconn.reverse|@192.168.43.3:10930")
        XCTAssertNil(byName["车机（192.168.43.3）"]?.settingsKey, "扫描出来的名下什么都不存")
        XCTAssertEqual(list.map(\.id), list.map(\.id).sorted(), "清单按 id 排，稳定")
    }

    /// 正投着：那一次挂在它投的那一台上，说得出走的哪条路；别的车机都是「没在办」。
    func testACastHangsOnTheCarItIsCastingTo() {
        let target = Self.row("HU-1", name: "一号")
        let list = cars(
            remembered: [Self.remembered("HU-1", name: "一号"), Self.remembered("HU-2", name: "二号")],
            rows: [target],
            casting: CarListBuilder.Casting(
                carID: nil, peer: target.peer, route: .presentNetwork, joinWait: nil))
        XCTAssertEqual(list.map(\.activity), [.session(.presentNetwork), .none])
    }

    /// 带着名下存着的热点去连的那一次：接收端还是暂定的那一台（没有身份），可控制器起头时就知道是为哪一台起
    /// 的——挂在那一台上，写的是「正在连车机热点」、几秒 / 最多几秒、热点是存着的。连上之后是一次平常的投屏，
    /// 路还是「存着的热点」。
    func testACastJoiningASavedHotspotHangsOnTheCarItWasStartedFor() {
        let provisional = DiscoveredPeer(
            id: "bluetooth", name: "一号", sinkID: Self.easyConn, origin: .bluetooth)
        let known = [Self.remembered("HU-1", name: "一号")]
        let joining = cars(
            remembered: known,
            casting: CarListBuilder.Casting(
                carID: "easyconn.reverse|HU-1", peer: provisional, route: .savedHotspot,
                joinWait: (elapsedSeconds: 12, limitSeconds: 30)))
        XCTAssertEqual(joining.count, 1, "不另起一行")
        XCTAssertEqual(
            joining[0].activity, .joiningHotspot(elapsedSeconds: 12, limitSeconds: 30, hotspot: .saved))

        let joined = cars(
            remembered: known,
            casting: CarListBuilder.Casting(
                carID: "easyconn.reverse|HU-1", peer: provisional, route: .savedHotspot, joinWait: nil))
        XCTAssertEqual(joined[0].activity, .session(.savedHotspot))
    }

    /// 蓝牙里刚给了热点、正去连，还不知道是清单里哪一台：自己占一行（没搜到、名下存不了东西），热点是蓝牙给的。
    func testACastJoiningAHotspotFromBluetoothWithoutAKnownCarTakesItsOwnRow() {
        let provisional = DiscoveredPeer(
            id: "bluetooth", name: "蓝牙里的名字", sinkID: Self.easyConn, origin: .bluetooth)
        let list = cars(
            remembered: [Self.remembered("HU-1", name: "一号")],
            casting: CarListBuilder.Casting(
                carID: nil, peer: provisional, route: .hotspotFromBluetooth,
                joinWait: (elapsedSeconds: 3, limitSeconds: 30)))
        XCTAssertEqual(list.count, 2)
        let pending = list.first { $0.id == CarListBuilder.provisionalID }
        XCTAssertEqual(pending?.name, "蓝牙里的名字")
        XCTAssertEqual(pending?.found, [])
        XCTAssertNil(pending?.settingsKey)
        XCTAssertEqual(pending?.remembered, false)
        XCTAssertEqual(
            pending?.activity, .joiningHotspot(elapsedSeconds: 3, limitSeconds: 30, hotspot: .fromBluetooth))
        XCTAssertTrue(pending?.id.hasPrefix(CarEntry.bluetoothIDPrefix) ?? false)
        XCTAssertEqual(list.first { $0.id == "easyconn.reverse|HU-1" }?.activity, CarActivity.none)
    }

    /// 上一次怎么收的场挂在那一台上，连同走的哪条路；那一台已经不在网络上、也没用过（手填地址的那一次没成）
    /// 的，给它留一行，不然没处说。正投着另一台时两样各在各的行上。
    func testTheLastEndingHangsOnItsCarEvenWhenThatCarIsNoLongerListed() {
        let failure = CastFailure(stage: .link, reason: .receiverUnreachable, detail: "")
        let typed = DiscoveredPeer(id: "10.0.0.8:10930", name: "10.0.0.8:10930", sinkID: Self.easyConn)
        let ended = CarListBuilder.Ended(
            carID: nil, ending: SessionEnding(peer: typed, source: Self.source, cause: .failed(failure)),
            route: .presentNetwork)
        let one = Self.row("HU-1", name: "一号")
        let list = cars(
            remembered: [Self.remembered("HU-1", name: "一号")], rows: [one],
            casting: CarListBuilder.Casting(
                carID: nil, peer: one.peer, route: .presentNetwork, joinWait: nil),
            ended: ended)
        XCTAssertEqual(list.count, 2)
        let left = list.first { $0.id == "easyconn.reverse|@10.0.0.8:10930" }
        XCTAssertEqual(
            left?.activity, .ended(CarEnding(cause: .cast(.failed(failure)), route: .presentNetwork)))
        XCTAssertEqual(left?.found, [])
        XCTAssertEqual(list.first { $0.id == "easyconn.reverse|HU-1" }?.activity, .session(.presentNetwork))

        // 收场的就是用过的那一台、带着存着的热点去连没连上：挂在它自己那一项上。
        let provisional = DiscoveredPeer(
            id: "bluetooth", name: "一号", sinkID: Self.easyConn, origin: .bluetooth)
        let stopped = cars(
            remembered: [Self.remembered("HU-1", name: "一号")],
            ended: CarListBuilder.Ended(
                carID: "easyconn.reverse|HU-1",
                ending: SessionEnding(peer: provisional, source: Self.source, cause: .stoppedInApp),
                route: .savedHotspot))
        XCTAssertEqual(stopped.count, 1)
        XCTAssertEqual(
            stopped[0].activity, .ended(CarEnding(cause: .cast(.stoppedInApp), route: .savedHotspot)))
    }

    /// 手机连上车机的热点之后、还在那张网上找它的那一段：挂在那一台上，和「还在请系统去连」「已经在投」分得开。
    func testLookingForTheCarOnItsOwnNetworkIsAnActivityOfThatCar() {
        let provisional = DiscoveredPeer(
            id: "bluetooth", name: "一号", sinkID: Self.easyConn, origin: .bluetooth)
        let list = cars(
            remembered: [Self.remembered("HU-1", name: "一号")],
            casting: CarListBuilder.Casting(
                carID: "easyconn.reverse|HU-1", peer: provisional, route: .hotspotFromBluetooth,
                joinWait: nil, locating: true))
        XCTAssertEqual(list.map(\.activity), [.locating(hotspot: .fromBluetooth)])
    }

    /// 连上车机的网之后试连到的那一台没有身份，可这一次是替清单里那一台找的：那一行算在那一台名下（它算搜到了、
    /// 点了投的是这一行），不另起一行「地址」。收场之后也一样，收场带着之前自己再试过几次。
    func testACarLocatedByProbingForAKnownCarIsNotListedOnItsOwn() {
        let probed = Self.row(nil, name: "车机（192.168.43.1）", origin: .probed)
        let known = [Self.remembered("HU-1", name: "一号", at: "192.168.9.1:10930")]
        let casting = cars(
            remembered: known, rows: [probed],
            casting: CarListBuilder.Casting(
                carID: "easyconn.reverse|HU-1", peer: probed.peer, route: .savedHotspot, joinWait: nil))
        XCTAssertEqual(casting.map(\.id), ["easyconn.reverse|HU-1"])
        XCTAssertEqual(casting[0].found, .network)
        XCTAssertEqual(casting[0].receiver, probed)
        XCTAssertNil(casting[0].phoneIsOnItsNetwork, "搜到了就不说这一句")
        XCTAssertEqual(casting[0].activity, .session(.savedHotspot))

        let failure = CastFailure(stage: .link, reason: .receiverUnreachable, detail: "")
        let ended = cars(
            remembered: known, rows: [probed],
            ended: CarListBuilder.Ended(
                carID: "easyconn.reverse|HU-1",
                ending: SessionEnding(
                    peer: probed.peer, source: Self.source, cause: .failed(failure), automaticRetries: 2),
                route: .savedHotspot))
        XCTAssertEqual(ended.map(\.id), ["easyconn.reverse|HU-1"])
        XCTAssertEqual(
            ended[0].activity,
            .ended(CarEnding(cause: .cast(.failed(failure)), route: .savedHotspot, automaticRetries: 2)))

        // 它在握手里报了自己是谁（这一次投屏的接收端已经带着身份，起头时并不知道是替谁找的）：网络上它那一行
        // 照旧没有身份，同一个端点——算在那一台名下。
        let identified = DiscoveredPeer(
            id: probed.peer.id, name: "一号", sinkID: Self.easyConn, identity: "HU-1")
        let adopted = cars(
            remembered: known, rows: [probed],
            casting: CarListBuilder.Casting(
                carID: nil, peer: identified, route: .hotspotFromBluetooth, joinWait: nil))
        XCTAssertEqual(adopted.map(\.id), ["easyconn.reverse|HU-1"])
        XCTAssertEqual(adopted[0].found, .network)
        XCTAssertEqual(adopted[0].activity, .session(.hotspotFromBluetooth))

        // 没有哪一次投屏认它：照旧自己占一行。
        XCTAssertEqual(cars(remembered: known, rows: [probed]).count, 2)
    }

    /// 没成之后 App 自己接着办的那一段、记着要投等它重新出现的那一项：挂在说的那一台上，盖过上一次的收场；
    /// 那一台不在清单里的给它留一行。
    func testRetryingAndAwaitingHangOnTheirCarOverTheLastEnding() {
        let failure = CastFailure(stage: .link, reason: .receiverUnreachable, detail: "")
        let one = Self.row("HU-1", name: "一号")
        let known = [Self.remembered("HU-1", name: "一号")]
        let ended = CarListBuilder.Ended(
            carID: nil, ending: SessionEnding(peer: one.peer, source: Self.source, cause: .failed(failure)),
            route: .presentNetwork)
        let retrying = cars(
            remembered: known, rows: [one], ended: ended,
            pending: [
                CarListBuilder.Pending(
                    carID: nil, peer: one.peer,
                    what: .retrying(.waiting(secondsLeft: 5), retriesDone: 1, limit: 3))
            ])
        XCTAssertEqual(
            retrying.map(\.activity), [.retrying(.waiting(secondsLeft: 5), retriesDone: 1, limit: 3)])

        let awaited = cars(
            remembered: known, ended: ended,
            pending: [CarListBuilder.Pending(carID: nil, peer: one.peer, what: .awaited(.waiting))])
        XCTAssertEqual(awaited.map(\.activity), [.awaited(.waiting)])

        let typed = DiscoveredPeer(id: "10.0.0.8:10930", name: "10.0.0.8:10930", sinkID: Self.easyConn)
        let unlisted = cars(
            remembered: known,
            pending: [CarListBuilder.Pending(carID: nil, peer: typed, what: .awaited(.timedOut))])
        XCTAssertEqual(unlisted.count, 2)
        XCTAssertEqual(
            unlisted.first { $0.id == "easyconn.reverse|@10.0.0.8:10930" }?.activity, .awaited(.timedOut))

        // 另一种协议的不挂到这张清单上。
        let other = DiscoveredPeer(id: "10.0.0.9:80", name: "浏览器", sinkID: Self.browser)
        XCTAssertEqual(
            cars(
                remembered: known,
                pending: [CarListBuilder.Pending(carID: nil, peer: other, what: .awaited(.waiting))]
            ).count, 1)
    }

    /// 正在删的那一台带着记号；别的不带；清单里没有的键不凭空多出一行。
    func testACarBeingDeletedIsMarked() {
        let list = cars(
            remembered: [Self.remembered("HU-1", name: "一号"), Self.remembered("HU-2", name: "二号")],
            deleting: ["easyconn.reverse|HU-2", "easyconn.reverse|HU-9"])
        XCTAssertEqual(list.map(\.isBeingDeleted), [false, true])
    }

    /// 网络上的一台在清单里的 `id`：带身份的是协议加身份，别的是协议加地址；还没在网络上找到的暂定那一台是
    /// 单独的一个。
    func testTheIdOfACarOnTheNetwork() {
        XCTAssertEqual(CarListBuilder.id(for: Self.row("HU-1").peer), "easyconn.reverse|HU-1")
        XCTAssertEqual(
            CarListBuilder.id(for: Self.row(nil, at: "10.0.0.8:10930").peer),
            "easyconn.reverse|@10.0.0.8:10930")
        XCTAssertEqual(
            CarListBuilder.id(for: Self.row(nil, at: "10.0.0.9:10930", origin: .probed).peer),
            "easyconn.reverse|@10.0.0.9:10930")
        let provisional = DiscoveredPeer(
            id: "bluetooth", name: "车机", sinkID: Self.easyConn, origin: .bluetooth)
        XCTAssertEqual(CarListBuilder.id(for: provisional), "ble|pending")
    }
}
