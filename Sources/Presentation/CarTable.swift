import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation

/// 首页那张车机表里紧跟在名字后面的小图标：这一台是哪一路搜到的、此刻走的是哪一路。
public enum CarLink: Sendable, Hashable {
    case bluetooth
    case wifi
}

/// 首页那张车机表里的一组（一台车）。记着的车机和这一轮搜到的排成一张表（`CastSnapshot.cars`）：搜到的在上，
/// 图示右下角一个绿点，名字后面画怎么搜到的；没搜到的在下，图示是灰的。
///
/// 每一种时候写哪一句、给哪个按钮，还是原来那两样在说：网络上发现的、正在投的、刚没成的照 `CastHomeRow`；
/// 记着却没在网络上发现的、蓝牙里听到的照 `BluetoothCarCard`。这里只管哪一台用哪一样、标上绿点和图标、排先后。
public struct CarTableGroup: Sendable, Equatable, Identifiable {
    public enum Body: Sendable, Equatable {
        case row(CastHomeRow)
        case card(BluetoothCarCard)
    }

    /// 清单里那一项的标识（`CarEntry.id`）；蓝牙里听到、还算不到哪一台名下的那一组是 `unattributedID`。
    public let id: String
    public let body: Body
    /// 这一趟搜到了：图示右下角画绿点。没搜到的图示是灰的。
    public let found: Bool
    /// 名字后面画哪几个小图标：搜到它的那几路，加上此刻正在用的那一路。两路都有时蓝牙在前——经蓝牙要到热点、
    /// 再走 Wi‑Fi 投，图标照办事的先后排。
    public let links: [CarLink]
    /// 正在用的那一路（色块是强调色）：经蓝牙向车机要热点时是蓝牙，连它的热点、投着时是 Wi‑Fi。
    public let inUse: CarLink?
    /// `.card` 的「开始投屏」「重试」交给控制器的是哪一台（`CastController.cast(toCar:)`）。蓝牙里听到、算不到
    /// 哪一台名下的那一组为 nil：照旧由界面叫蓝牙连接器。
    public let carID: String?

    /// 蓝牙里听到、还算不到哪一台名下的那一组。
    public static let unattributedID = "bluetooth"

    public init(
        id: String, body: Body, found: Bool, links: [CarLink] = [], inUse: CarLink? = nil,
        carID: String? = nil
    ) {
        self.id = id
        self.body = body
        self.found = found
        self.links = links
        self.inUse = inUse
        self.carID = carID
    }
}

/// 那张表在屏幕上的先后，界面记着（`CastPresentation.carTableOrder`，收到快照、蓝牙那一头有变化时更新）。
/// 搜到的在上；行只在「搜到 ↔ 没搜到」变的时候挪——搜到了上去，掉下来要等这一边说得了「找过了、没找到」，
/// 正在办的、没成停着的那一台不往下挪。两段里各自照头一回出现时的先后。
public struct CarTableOrder: Sendable, Equatable {
    var ids: [String] = []
    var upper: Set<String> = []

    public init() {}
}

extension CastPresentation {
    /// 蓝牙里听到的车机，控制器认出是这一台用过的（它那一项的 `found` 里带着蓝牙）：亮的是它自己那一行。
    static func carIsRecognisedOverBluetooth(_ car: CarEntry) -> Bool {
        car.remembered && car.found.contains(.bluetooth)
    }

    /// 蓝牙里听到了一台车机、控制器却认不出是哪一台时（没经蓝牙连成过的车机没有记号可对），算在谁名下：上次用的
    /// 那一台，只要它没在网络上发现——原来替上次那一台说话的那一组就是这么当的。清单里已经有认出来的就不再
    /// 这样算：听到的多半就是那一台，再算到上次用的那一台名下是一台车亮两行。
    static func carHeardIsAttributed(to car: CarEntry, among cars: [CarEntry]) -> Bool {
        car.remembered && car.isLastUsed && !car.found.contains(.network)
            && !cars.contains(where: carIsRecognisedOverBluetooth)
    }

    /// 这一边此刻说得了「找过了、没找到」：没在投、蓝牙那一头没在办，网络那一路找满过一个窗口；蓝牙这条路
    /// 用得上的话还要听满一段、一台都没听到。听到了一台、它有主了的（认出是哪一台，或者算在了上次用的那一台
    /// 名下），别的车机照样说得了。
    static func carTableCanSayNotFound(
        _ snapshot: CastSnapshot, connection: BluetoothCarConnection?, bluetooth: BluetoothAvailability?
    ) -> Bool {
        guard snapshot.session == nil, snapshot.carSearch.network.canSayNotFound else { return false }
        guard bluetooth == .usable, snapshot.selectedReceiverProtocol == bluetoothCarProtocol, let connection
        else { return true }
        let cars = snapshot.cars
        switch connection {
        case .notHeard: return true
        case .heard:
            return cars.contains {
                carIsRecognisedOverBluetooth($0) || carHeardIsAttributed(to: $0, among: cars)
            }
        case .working, .failed, .none: return false
        }
    }

    /// 这一项算不算搜到了（排先后、画绿点用）：哪一路搜到都算；有一次投屏在它名下走着的算；蓝牙里听到的那一台
    /// 算在它名下的也算。
    static func carCountsAsFound(
        _ car: CarEntry, among cars: [CarEntry], connection: BluetoothCarConnection?
    ) -> Bool {
        if !car.found.isEmpty { return true }
        switch car.activity {
        case .joiningHotspot, .locating, .session: return true
        case .none, .bluetooth, .retrying, .awaited, .ended: break
        }
        if case .heard? = connection { return carHeardIsAttributed(to: car, among: cars) }
        return false
    }

    /// 名字后面的小图标：搜到它的那几路，加上此刻正在用的那一路；蓝牙在前。
    static func carLinks(found: CarFound, inUse: CarLink?) -> [CarLink] {
        var links: [CarLink] = []
        if found.contains(.bluetooth) || inUse == .bluetooth { links.append(.bluetooth) }
        if found.contains(.network) || inUse == .wifi { links.append(.wifi) }
        return links
    }

    /// 那张表的先后跟着这一刻更新（见 `CarTableOrder`）。新冒出来的排在它那一段的最后；头一回摆出来时，上次用的
    /// 在前、记着的照最近用的在前、这次才搜到没用过的在后。
    public static func carTableOrder(
        _ order: CarTableOrder, for snapshot: CastSnapshot, connection: BluetoothCarConnection?,
        bluetooth: BluetoothAvailability?
    ) -> CarTableOrder {
        let cars = snapshot.cars
        let present = Set(cars.map(\.id))
        var next = CarTableOrder()
        next.ids = order.ids.filter { present.contains($0) }
        next.upper = order.upper.intersection(present)
        let known = Set(next.ids)
        let fresh = cars.filter { !known.contains($0.id) }.sorted { lhs, rhs in
            if lhs.isLastUsed != rhs.isLastUsed { return lhs.isLastUsed }
            if lhs.remembered != rhs.remembered { return lhs.remembered }
            if lhs.lastUsedAt != rhs.lastUsedAt {
                return (lhs.lastUsedAt ?? .distantPast) > (rhs.lastUsedAt ?? .distantPast)
            }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.id < rhs.id
        }
        next.ids += fresh.map(\.id)
        let canDemote = carTableCanSayNotFound(snapshot, connection: connection, bluetooth: bluetooth)
        for car in cars {
            if carCountsAsFound(car, among: cars, connection: connection) {
                next.upper.insert(car.id)
            } else if canDemote, car.activity == .none {
                next.upper.remove(car.id)
            }
        }
        return next
    }

    /// 首页那张车机表。不摆（照原来那样画）为 nil：选的不是蓝牙帮得上的那一种车机协议、没有证书、清单是空的。
    ///
    /// - Parameters:
    ///   - card: 原来最前面那一组（`carsAtHome` 算好的：蓝牙里听到的 / 正办着 / 没要到，或者替上次用的那一台
    ///     说话的那一组）。
    ///   - rows: 原来车机一台一组的那几行（已经拿掉了并进 `card` 的那一行）。
    ///   - standsForLastCar: `card` 是不是在替上次用的那一台说话。
    ///   - savedWiFi: 每台车机名下存没存着热点（同 `carsAtHome`）：没成之后给不给「填写热点名称和密码」照
    ///     那一组说的那一台自己的算。
    func carTable(
        card: BluetoothCarCard?, rows: [CastHomeRow], standsForLastCar: Bool, home: CastHome,
        snapshot: CastSnapshot, connection: BluetoothCarConnection?, bluetooth: BluetoothAvailability?,
        savedWiFi: [String: CarWiFiSummary]? = nil, order: CarTableOrder
    ) -> [CarTableGroup]? {
        guard home.mode == .cars, home.certificateIssue?.hidesReceivers != true,
            snapshot.selectedReceiverProtocol == Self.bluetoothCarProtocol
        else { return nil }
        // 只在蓝牙里听到、没和哪一台用过的车机对上号的那几行（`ble|…`）这里不摆：认不出是哪一台的，照旧由最前面
        // 那一组说（算在上次用的那一台名下，或者单独摆在最前面）——摆了就是同一台车两组。认出来的不占这样的行，
        // 并在它自己那一行里。暂定的那一台带着一次投屏时（它在办）照摆。
        let cars = snapshot.cars.filter {
            !($0.id.hasPrefix(CarEntry.bluetoothIDPrefix) && $0.activity == .none)
        }
        guard !cars.isEmpty else { return nil }

        let asking: Bool = { if case .working? = connection { return true } else { return false } }()
        let heard: Bool = { if case .heard? = connection { return true } else { return false } }()
        let busy = snapshot.session != nil || asking
        let searched = Self.carTableCanSayNotFound(snapshot, connection: connection, bluetooth: bluetooth)
        // 蓝牙关着：上次用的那一台那一行说出来。没允许的那一种不在这一行说——表下面另有带箭头的一行
        // （`BluetoothCarHome.bluetoothPermission`），一屏不说两遍。
        let why: String? = bluetooth == .off ? copy.bluetoothIsOff : nil

        // 原来那一套里并进最前面那一组的那一行（网络上发现的车机正经蓝牙要热点、没要到）：那一组说的就是它。
        let kept = Set(rows.map(\.id))
        let absorbed = home.rows.map(\.id).filter { !kept.contains($0) }
        // 一台车在原来那一套里自己那一行是哪一行。
        let rowID = { (car: CarEntry) -> String? in
            switch car.activity {
            case .joiningHotspot, .locating, .session: return snapshot.session?.peer.id
            case .retrying: return snapshot.autoRetry?.peer.id
            case .awaited: return snapshot.awaitedReceiver?.peer.id
            case .ended(let ending):
                if case .cast = ending.cause, snapshot.lastFailure != nil { return snapshot.failedPeer?.id }
                return car.receiver?.peer.id
            case .none, .bluetooth: return car.receiver?.peer.id
            }
        }
        // 没有哪一台记着的车机是它的主的那一次（手填热点去连的，没找到车机）留下的暂定那一行：原来那一套把它并进
        // 替上次用的那一台说话的那一组——以为要的就是上次那一台，「重试」连的也是它。清单说了不是：那一行还回去
        // 自己摆着（按钮是灰的：暂定的那一台没有地址，再来一遍从「添加车机」进），上次用的那一台照没在办的画。
        let leftoverIsNobodys =
            standsForLastCar
            && cars.contains { car in
                !car.remembered && car.receiver == nil && (rowID(car).map(absorbed.contains) ?? false)
            }
        let card = leftoverIsNobodys ? nil : card
        let standsForLastCar = standsForLastCar && !leftoverIsNobodys

        // 最前面那一组算在哪一台名下。
        let fromConnector = card.map {
            $0.action == .stop || ($0.state == .failed && connectionFailed(connection))
        }
        // 蓝牙那一头正办着、没要到的那一组说的是哪一台：控制器替哪一台去要的，清单里那一台写着——在办的是
        // `.bluetooth`（走到哪一步），没要到的是「上一次怎么收的场」里蓝牙那一种。说的是一台没在网络上发现的车机时
        // 排在别的认法前面：原来那一套不认得它，会把那一组算到上次用的那一台名下、把清单里唯一的那一行并进去。
        // 界面自己叫连接器的那一回（认不出是哪一台的那一组）控制器不知道替谁，清单里没有哪一台挂着：照下面的老认法。
        let askedCar: CarEntry? =
            fromConnector == true
            ? cars.first { car in
                guard car.remembered, car.receiver == nil else { return false }
                switch car.activity {
                case .bluetooth:
                    return card?.action == .stop
                case .ended(let ending):
                    if case .bluetooth = ending.cause { return card?.state == .failed }
                    return false
                case .none, .joiningHotspot, .locating, .session, .retrying, .awaited:
                    return false
                }
            } : nil
        let owner: CarEntry? = {
            guard let card else { return nil }
            if let askedCar { return askedCar }
            if let car = cars.first(where: { rowID($0).map(absorbed.contains) ?? false }) { return car }
            if standsForLastCar { return cars.first { $0.remembered && $0.isLastUsed } }
            if card.action == .start, card.state == .idle {
                return cars.first { Self.carHeardIsAttributed(to: $0, among: cars) }
            }
            return nil
        }()

        // 原来那一套会把清单里唯一的那一台并进那一组（以为要热点的是它）。说的是用户点的另一台时，把那一行还回去；
        // 那一组正办着的话它的「开始投屏」「重试」照一次只办一台灰着。
        var rows = rows
        if leftoverIsNobodys { rows += home.rows.filter { absorbed.contains($0.id) } }
        if askedCar != nil {
            for row in home.rows where absorbed.contains(row.id) {
                let waits: Bool = {
                    guard card?.action == .stop else { return false }
                    switch row.action {
                    case .start, .retry: return true
                    case .stop, .setWiFi, .stopWaiting, .chooseCertificate: return false
                    }
                }()
                rows.append(
                    waits
                        ? CastHomeRow(
                            id: row.id, receiver: row.receiver, title: row.title, subtitle: row.subtitle,
                            state: row.state, action: row.action, canAct: false)
                        : row)
            }
        }

        var groups: [(group: CarTableGroup, saysNotFound: Bool)] = []
        var used: Set<String> = []
        for car in cars {
            let name = carName(car)
            if let owner, owner.id == car.id, let card {
                // 没在办的那几种照这张表自己的说法（蓝牙已发现 / 未发现 / 已连接车机热点…）；办着、没成的照那一组的。
                // 说了「未找到车机」之后蓝牙听到了它：那一句不再是真话，翻回「蓝牙已发现」和「开始投屏」。
                let heardIt =
                    Self.carIsRecognisedOverBluetooth(car)
                    || (heard && Self.carHeardIsAttributed(to: car, among: cars))
                let flipsBack =
                    card.state == .failed && snapshot.lastFailure?.reason == .carNotFound && heardIt
                if card.state == .idle || flipsBack {
                    let idle = idleCard(
                        car, name: name, heard: heardIt, searched: searched, why: why, busy: busy)
                    groups.append((group(car, idle.card), idle.saysNotFound))
                } else {
                    // 没在网络上发现的那一台：用它的名字，没成之后的「重试」走按车机开投那条路；没成停着的时候
                    // 名字那一行点进它的车机页（办着的时候不给进）。
                    // 那一组进来之前可能并过清单里的另一行（名字、点进哪一次的详情都是那一行的）：只留那一句、
                    // 状态、按钮和页脚。
                    // 按车机开投只对记着的车机：没记过的那一项（那一次投屏起头时还不知道是哪一台车机，占着暂定的
                    // 那一行）控制器不认它的标识，那条路上点了没有反应——它的「重试」照那一组原来的办，再经蓝牙向
                    // 车机要一遍。
                    let renamed = BluetoothCarCard(
                        title: name, subtitle: card.subtitle, state: card.state, action: card.action,
                        footer: card.footer,
                        detailRowID: askedCar == nil ? card.detailRowID : nil, canAct: card.canAct)
                    var named =
                        car.receiver != nil ? card : car.remembered ? renamed.retryingByJoining() : renamed
                    if car.receiver == nil, named.state == .failed {
                        // 「填写热点名称和密码」是这一台自己的：打开谁的表单、存进谁名下、存完投谁、给不给这个按钮，
                        // 都照它算。那一组进来之前是替上次用的那一台拼的（填的是那一台、给不给照那一台名下存没存），
                        // 说的是另一台时不能沿用——不然点车机乙下面的按钮，填的、投的是车机甲。
                        // 给的时候：没成的原因不是「未找到车机」（那一种存着的多半是对的，人不在车旁边而已），
                        // 这一台名下存得了东西、又没存着热点。
                        let carNotFound =
                            !connectionFailed(connection) && snapshot.lastFailure?.reason == .carNotFound
                        let onRecord = car.settingsKey.flatMap { savedWiFi?[$0] }?.countsAsOnRecord == true
                        named = named.fillingHotspot(
                            for: carNotFound || onRecord ? nil : receiverRow(for: car))
                        if let key = car.settingsKey { named = named.openingCar(key) }
                    }
                    groups.append((group(car, named), false))
                }
                if let id = rowID(car) { used.insert(id) }
                continue
            }
            if let id = rowID(car), let row = rows.first(where: { $0.id == id }) {
                used.insert(id)
                // 没记过的那一项、说的是经蓝牙要到热点去连而没成的那一次（占着暂定的那一行：没有地址，照那一行
                // 自己的画法只有灰着的「开始投屏」）：给「重试」，走按车机开投的入口、带这一项的标识——控制器认得
                // 出它说的是哪一次，再经蓝牙向车机要一遍，蓝牙里此刻没听到车机也去（`CastController.cast(toCar:)`）。
                // 「添加车机」留下的那一行不在这里：它再来一遍从表单进。
                if !car.remembered, car.receiver == nil, case .ended(let ending) = car.activity,
                    case .cast = ending.cause, ending.route == .hotspotFromBluetooth
                {
                    let retry = BluetoothCarCard(
                        title: row.title, subtitle: row.subtitle, state: .failed, action: .retryJoin,
                        footer: nil, detailRowID: row.id, canAct: !busy)
                    groups.append(
                        (
                            CarTableGroup(
                                id: car.id, body: .card(retry), found: false,
                                links: Self.carLinks(found: car.found, inUse: nil), inUse: nil, carID: car.id),
                            false
                        ))
                    continue
                }
                let direct =
                    car.activity == .session(.presentNetwork) && row.subtitle == copy.statusConnecting
                // 这一行说的是蓝牙里暂定的那一台时（经蓝牙要到热点、去连的那一段，还没在网络上认出车机），名字照
                // 清单里这一台的：暂定那一台的名字是蓝牙里的（没带名字就是「车机」），照它的话同一行在连的那几秒
                // 换一个名字、找到之后又换回来。
                let title = car.remembered && rowIsTheProvisionalReceiver(row, snapshot) ? name : row.title
                let shown =
                    direct || title != row.title
                    ? CastHomeRow(
                        id: row.id, receiver: row.receiver, title: title,
                        subtitle: direct ? copy.connectingOverWiFi : row.subtitle,
                        state: row.state, action: row.action, canAct: row.canAct)
                    : row
                let onTheAir = Self.carCountsAsFound(car, among: cars, connection: nil)
                let casting: Bool = {
                    switch car.activity {
                    case .joiningHotspot, .locating, .session: return true
                    case .none, .bluetooth, .retrying, .awaited, .ended: return false
                    }
                }()
                let inUse: CarLink? = casting ? .wifi : nil
                groups.append(
                    (
                        CarTableGroup(
                            id: car.id, body: .row(shown), found: onTheAir,
                            links: Self.carLinks(found: car.found, inUse: inUse), inUse: inUse, carID: car.id),
                        false
                    ))
                continue
            }
            // 记着、没在网络上发现、此刻也没有哪一次投屏算在它名下：补一组。
            guard car.remembered, car.receiver == nil else { continue }
            let heardIt =
                Self.carIsRecognisedOverBluetooth(car)
                || (heard && owner == nil && Self.carHeardIsAttributed(to: car, among: cars))
            let idle = idleCard(car, name: name, heard: heardIt, searched: searched, why: why, busy: busy)
            groups.append((group(car, idle.card), idle.saysNotFound))
        }
        // 原来那一套里还有、清单里却对不上哪一台的行（不该有；有的话照旧画，不丢）。
        for row in rows where !used.contains(row.id) {
            groups.append((CarTableGroup(id: row.id, body: .row(row), found: false), false))
        }

        // 先后：搜到的那一段在上，各段里照记着的先后；没记过的排在后面。
        let position = Dictionary(
            order.ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var arranged = groups.enumerated().sorted { lhs, rhs in
            let (a, b) = (lhs.element.group, rhs.element.group)
            let (upperA, upperB) = (
                order.upper.contains(a.id) || a.found, order.upper.contains(b.id) || b.found
            )
            if upperA != upperB { return upperA }
            let (pa, pb) = (position[a.id] ?? Int.max, position[b.id] ?? Int.max)
            return pa != pb ? pa < pb : lhs.offset < rhs.offset
        }.map(\.element)

        // 没搜到的那一段只说一遍怎么办，写在最后一行「未发现」下面。只在蓝牙这条路用得上时说：车机露面了点一下
        // 就由 App 去连。蓝牙关着、没允许时不添话——名下存着热点的点「开始投屏」就由 App 去连，不叫人自己去连。
        if bluetooth == .usable, let last = arranged.lastIndex(where: { $0.saysNotFound }),
            case .card(let card) = arranged[last].group.body
        {
            let group = arranged[last].group
            arranged[last].group = CarTableGroup(
                id: group.id, body: .card(card.saying(card.subtitle, footer: copy.searchHintOverBluetooth)),
                found: group.found, links: group.links, inUse: group.inUse, carID: group.carID)
        }
        var table = arranged.map(\.group)
        // 蓝牙里听到、算不到哪一台名下的那一组：摆在最前面。只是「听到了」、而网络上已经发现了车机时不摆——
        // 多半就是那一台，另摆一组是同一台车两组。
        if let card, owner == nil,
            !(card.action == .start && card.state == .idle && table.contains(where: \.found))
        {
            let lit = card.action == .stop
            let isHeard = card.action == .start && card.state == .idle
            table.insert(
                CarTableGroup(
                    id: CarTableGroup.unattributedID, body: .card(card), found: isHeard,
                    links: lit || isHeard ? [.bluetooth] : [], inUse: lit ? .bluetooth : nil), at: 0)
        }
        return table
    }

    private func connectionFailed(_ connection: BluetoothCarConnection?) -> Bool {
        if case .failed? = connection { return true }
        return false
    }

    /// 原来那一套里的这一行说的是不是蓝牙里暂定的那一台：那一次投屏（在走的、自己接着办的、等它出现的、刚没成
    /// 的）起头时还没在网络上认出车机，接收端是按蓝牙里的名字拼的。
    private func rowIsTheProvisionalReceiver(_ row: CastHomeRow, _ snapshot: CastSnapshot) -> Bool {
        guard row.receiver == nil else { return false }
        let peers = [
            snapshot.session?.peer, snapshot.autoRetry?.peer, snapshot.awaitedReceiver?.peer,
            snapshot.failedPeer,
        ]
        return peers.contains { $0?.id == row.id && $0?.origin == .bluetooth }
    }

    /// 旁白念那张表里的一行时，「怎么搜到的」那半句（屏上是紧跟在名字后面的小图标和图示上的绿点，不单念）：没在办时才说；
    /// 那一句自己就是「蓝牙已发现」的不说两遍。没有可说的为 nil。
    public func spokenHowFound(_ group: CarTableGroup) -> String? {
        let (state, subtitle): (CastHomeRow.State, String) =
            switch group.body {
            case .row(let row): (row.state, row.subtitle)
            case .card(let card): (card.state, card.subtitle)
            }
        guard state == .idle else { return nil }
        // 两路都搜到着的只说 Wi‑Fi：点了直接投的是那一路。
        if group.links.contains(.wifi) { return copy.foundOnWiFi }
        guard group.links.contains(.bluetooth) else { return nil }
        return subtitle == copy.bluetoothHeard ? nil : copy.bluetoothHeard
    }

    /// 清单里一台记着的车机，拼成只带协议、身份、名字的一行：给热点表单、车机页用——读写它名下的东西按键走，
    /// 不靠它此刻在网络上。键就是「协议|身份」（`CarEntry.settingsKey`）；名下存不了东西的为 nil。
    func receiverRow(for car: CarEntry) -> ReceiverRow? {
        guard let key = car.settingsKey, key.hasPrefix(car.sinkID.raw + "|") else { return nil }
        let identity = String(key.dropFirst(car.sinkID.raw.count + 1))
        let peer = DiscoveredPeer(id: identity, name: car.name, sinkID: car.sinkID, identity: identity)
        guard Self.wifiKey(for: peer) == key else { return nil }
        return ReceiverRow(peer: peer, isLastUsed: car.isLastUsed)
    }

    /// 清单里一台车在界面上的名字：名字是车机报来的、记着的，换行和控制字符不进界面；什么都不剩时叫「车机」。
    func carName(_ car: CarEntry) -> String {
        if let peer = car.receiver?.peer { return displayName(of: peer) }
        let name = Self.cleanName(car.name)
        return name.isEmpty ? copy.bluetoothCarUnnamed : name
    }

    /// 最前面那一组的样子、算在清单里某一台名下时的那一组。
    private func group(_ car: CarEntry, _ card: BluetoothCarCard) -> CarTableGroup {
        let asking = card.action == .stop
        let heard = card.state == .idle && card.subtitle == copy.bluetoothHeard
        let inUse: CarLink? = asking ? .bluetooth : nil
        var found = car.found
        if heard { found.insert(.bluetooth) }
        return CarTableGroup(
            id: car.id, body: .card(card), found: heard, links: Self.carLinks(found: found, inUse: inUse),
            inUse: inUse, carID: car.id)
    }

    /// 记着、没在网络上发现、没在办的那一台写什么：
    /// - 蓝牙里听到的就是它（`heard`：控制器认出来的，或者认不出、算在它名下的）：「蓝牙已发现」，点了由 App 去取
    ///   热点、连上（手机连着它的热点、投屏应用没开的也是）。
    /// - 手机连着它的热点、车机没露面：「已连接车机热点，未发现车机」，下面请在车机上打开投屏应用。按钮照样
    ///   点得了——「开始投屏」不看手机此刻连着哪个网，点了由控制器去连它，连不上才说「未找到车机」。
    /// - 别的：这一边说得了「找过了、没找到」才写「未发现」（上次用的那一台是「上次连接 · 未发现」），之前只写
    ///   它是谁——不然每次打开头几秒都会先说一遍「未发现」。蓝牙关着时上次用的那一台说的是「上次连接 · 蓝牙已
    ///   关闭」，别的行不带；没允许的那一种在表下面另说（带箭头的那一行）。
    /// 一次只办一台：有车机在投、在办时按钮是灰的。正在删的那一台也是。
    private func idleCard(
        _ car: CarEntry, name: String, heard: Bool, searched: Bool, why: String?, busy: Bool
    ) -> (card: BluetoothCarCard, saysNotFound: Bool) {
        let canAct = !busy && !car.isBeingDeleted
        if heard {
            let card = BluetoothCarCard(
                title: name, subtitle: copy.bluetoothHeard, state: .idle, action: .joinAndCast, footer: nil,
                canAct: canAct, detailCarKey: car.settingsKey)
            return (card, false)
        }
        if car.phoneIsOnItsNetwork == true {
            let card = BluetoothCarCard(
                title: name, subtitle: copy.onCarHotspotButNoCar, state: .idle, action: .joinAndCast,
                footer: copy.openCarAppOnCar, canAct: canAct, detailCarKey: car.settingsKey)
            return (card, false)
        }
        let subtitle: String
        if car.isLastUsed {
            subtitle =
                why.map { copy.alongside(copy.lastUsed, $0) }
                ?? (searched ? copy.alongside(copy.lastUsed, copy.carNotDiscovered) : copy.lastUsed)
        } else {
            subtitle = searched ? copy.carNotDiscovered : copy.notCasting
        }
        let card = BluetoothCarCard(
            title: name, subtitle: subtitle, state: .idle, action: .joinAndCast, footer: nil, canAct: canAct,
            detailCarKey: car.settingsKey)
        return (card, searched)
    }
}
