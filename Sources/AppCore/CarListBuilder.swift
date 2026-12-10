import CastLinkCore
import CastLinkPorts
import Foundation

/// 把「用过的车机」和「这一轮搜到的」并成首页那张清单（`CastSnapshot.cars`）。纯函数：给什么算什么，不读存储、
/// 不看钟。
enum CarListBuilder {
    /// 这一次投屏。
    struct Casting: Equatable {
        /// 这一次是为清单里哪一台起的（起头时就知道的：带着它名下存着的热点去连的那一台）。不知道为 nil，
        /// 照 `peer` 认。
        var carID: String?
        /// 投的那一台此刻的样子（暂定的那一台、或者在网络上找到之后换成的真的那一台）。
        var peer: DiscoveredPeer
        var route: CarRoute
        /// 正等手机连上车机热点的那一段：已经等了几秒、最多几秒。
        var joinWait: (elapsedSeconds: Int, limitSeconds: Int)?
        /// 手机连上车机的热点了，正在那张网上找它（还没找到）。
        var locating = false

        static func == (a: Casting, b: Casting) -> Bool {
            a.carID == b.carID && a.peer == b.peer && a.route == b.route
                && a.joinWait?.elapsedSeconds == b.joinWait?.elapsedSeconds
                && a.joinWait?.limitSeconds == b.joinWait?.limitSeconds && a.locating == b.locating
        }
    }

    /// 上一次投屏怎么收的场。
    struct Ended: Equatable {
        var carID: String?
        var ending: SessionEnding
        var route: CarRoute
    }

    /// 上一次没成、App 自己接着办的那一段（`AutoRetry`），或者记着要投、等它重新出现的那一项（`AwaitedReceiver`）：
    /// 说的是哪一台。
    struct Pending: Equatable {
        enum What: Equatable {
            case retrying(AutoRetry.Step, retriesDone: Int, limit: Int)
            case awaited(AwaitedReceiver.State)
        }

        /// 起头时就知道是清单里哪一台的（带着它名下存着的热点去连的那一台）；不知道为 nil，照 `peer` 认。
        var carID: String?
        var peer: DiscoveredPeer
        var what: What
    }

    /// 蓝牙里听到过的一台（只听广播得来的，还没和网络上的哪一台对上号）。
    /// 控制器经蓝牙向车机要热点的那一回：替清单里哪一台要的、此刻什么样。
    struct BluetoothAsk: Equatable {
        enum State: Equatable {
            case working(BluetoothCarConnection.Step)
            case failed(BluetoothCarConnection.Failure)
        }
        var carID: String
        var state: State
    }

    struct HeardCar: Equatable {
        /// 这台外设的摘要（加盐的，原值不出扫描那一层）。
        var digest: String
        /// 广播里的名字，没带为 nil。
        var name: String?
        /// 此刻算不算发现着：最近听的那几段里收到过它。我们自己没在听的时候留在清单里、不算发现着。
        var found: Bool
    }

    /// 还没在网络上找到、也不知道是为哪一台起的那一次投屏（蓝牙里刚给了热点、正去连）占的那一行。
    static let provisionalID = CarEntry.bluetoothIDPrefix + "pending"

    /// 网络上的一台接收端在清单里的 `id`。带身份、名下存得了东西的：协议加身份；别的：协议加地址。
    static func id(for peer: DiscoveredPeer) -> String {
        if peer.origin == .bluetooth { return provisionalID }
        if peer.identity != nil, ReceiverInterfaceSize.isKept(peer) {
            return ReceiverInterfaceSize.key(for: peer)
        }
        return "\(peer.sinkID.raw)|@\(peer.id)"
    }

    /// - Parameters:
    ///   - selected: 选定的投屏协议；它不在 `listed` 里（浏览器……）清单就是空的。
    ///   - remembered: 用过的车机，各种协议的都在里面；只取选定协议的。
    ///   - rows: 网络上发现的（控制器保证只有选定协议的）。
    ///   - pending: 自己接着办的那一段 / 等它重新出现的那一项，各说的是哪一台。同一台上盖过上一次的收场。
    ///   - deleting: 正在删的那几台的键（`CastController.deleteCar` 等钥匙串回话的那一下）。
    ///   - bluetooth: 蓝牙里听到过的那几台（只听广播得来的，还没和网络上的哪一台对上号）：各占一行，
    ///     `id` 是 `ble|` 加设备摘要，名下存不了东西。
    ///   - recognised: 蓝牙里听到、认出是哪一台用过的车机的那几台（那台车机的 `id` → 听到的那一台）：不另起一行，
    ///     并进那台车机自己那一行——此刻听到着的算「蓝牙里发现着」，`absorbed` 记下它本来会占的那一行的 `id`。
    ///   - bluetoothLinkKeptWith: 和车机的蓝牙连接此刻还留着（向它要到热点之后不断的那一条）的那一台在清单里
    ///     的 `id`：它算「蓝牙里发现着」，在不在投都算——手里有一条活的连接，而车机连着的时候不广播，听不到它
    ///     不等于它不在。清单里没有这一台时不为它另起一行；连接一断就不算（给 nil）。没有实车依据说连接在
    ///     车机就一定还在跟前。
    ///   - bluetoothAsk: 控制器经蓝牙向车机要热点的那一回，替的是清单里哪一台、走到哪一步 / 为什么没成。挂在那
    ///     一台名下：在办的盖过上一次的收场，让给「自己接着办的那一段」和在走的投屏；没成的盖过上一次投屏的
    ///     收场（它在那之后）。清单里没有这一台时不为它另起一行。
    ///     在办、已经碰到它的那几步（在连、在配对、在问、在等、在交给投屏），它算「蓝牙里发现着」。
    ///   - phoneIsOn: 手机此刻在不在这个端点所在的网段上。
    static func cars(
        selected: SinkID?, listed: Set<SinkID>, remembered: [RememberedCar], rows: [ReceiverRow],
        lastUsed: RememberedReceiver?, casting: Casting?, ended: Ended?, pending: [Pending] = [],
        deleting: Set<String> = [], bluetooth: [HeardCar] = [], recognised: [String: HeardCar] = [:],
        bluetoothLinkKeptWith: String? = nil, bluetoothAsk: BluetoothAsk? = nil,
        phoneIsOn: (_ endpoint: String) -> Bool
    ) -> [CarEntry] {
        guard let selected, listed.contains(selected) else { return [] }
        var entries: [String: CarEntry] = [:]
        var taken: Set<String> = []
        // 连上车机的网之后试连到的那一台没有身份，可控制器知道它是清单里哪一台——起头时就知道是在替谁找，
        // 或者它在握手里报了自己的身份：网络上它那一行（没有身份、同一个端点）算在那一台名下，不另起一行
        // 「车机（地址）」。
        var foundFor: [String: String] = [:]
        if let casting, casting.carID != nil || casting.peer.identity != nil {
            foundFor[casting.peer.id] = Self.id(for: casting)
        }
        if let ended, ended.carID != nil || ended.ending.peer.identity != nil {
            foundFor[ended.ending.peer.id] = ended.carID ?? Self.id(for: ended.ending.peer)
        }
        for car in remembered where car.sinkID == selected.raw {
            let row = rows.first { car.matches($0.peer) }
            if let row { taken.insert(row.id) }
            entries[car.key] = CarEntry(
                id: car.key, name: row?.peer.name ?? car.name, sinkID: selected, remembered: true,
                lastUsedAt: car.lastUsedAt,
                isLastUsed: lastUsed.map { $0.sinkID == car.sinkID && $0.identity == car.identity } ?? false,
                found: row == nil ? [] : .network, receiver: row, settingsKey: car.key,
                phoneIsOnItsNetwork: row == nil ? car.endpoint.map(phoneIsOn) : nil)
        }
        for row in rows where !taken.contains(row.id) {
            if row.peer.identity == nil, let car = foundFor[row.peer.id], var entry = entries[car] {
                if entry.receiver == nil {
                    entry.found.insert(.network)
                    entry.receiver = row
                    entry.phoneIsOnItsNetwork = nil
                    entries[car] = entry
                }
                continue
            }
            let id = Self.id(for: row.peer)
            // 同一个身份在网络上可以有不止一行（车机换了地址而旧的那一条还没撤、两个地址上各报了一条）：清单里
            // 还是一台，接的是头一行——后几行不另起一行，更不能把用过的那一项盖成「没用过的」。
            guard entries[id] == nil else { continue }
            entries[id] = CarEntry(
                id: id, name: row.peer.name, sinkID: selected,
                isLastUsed: lastUsed?.matches(row.peer) ?? false, found: .network, receiver: row,
                settingsKey: ReceiverInterfaceSize.isKept(row.peer)
                    ? ReceiverInterfaceSize.key(for: row.peer) : nil)
        }
        for car in bluetooth {
            let id = CarEntry.bluetoothIDPrefix + car.digest
            entries[id] = CarEntry(
                id: id, name: car.name ?? "", sinkID: selected, found: car.found ? .bluetooth : [])
        }
        if let ended, ended.ending.peer.sinkID == selected {
            let id = ended.carID ?? Self.id(for: ended.ending.peer)
            var entry = entries[id] ?? unlisted(id: id, ended.ending.peer)
            entry.activity = .ended(
                CarEnding(
                    cause: .cast(ended.ending.cause), route: ended.route,
                    automaticRetries: ended.ending.automaticRetries))
            entries[id] = entry
        }
        if let ask = bluetoothAsk, var entry = entries[ask.carID] {
            switch ask.state {
            case .working(let step):
                entry.activity = .bluetooth(step)
                // 已经碰到它了（在连、在问……）：算蓝牙里发现着。办的时候我们自己不听广播，照听到的算它是没发现的。
                switch step {
                case .reaching, .pairing, .asking, .waiting, .handing: entry.found.insert(.bluetooth)
                case .resting, .searching: break
                }
            case .failed(let why):
                entry.activity = .ended(CarEnding(cause: .bluetooth(why), route: nil, automaticRetries: 0))
            }
            entries[ask.carID] = entry
        }
        for item in pending where item.peer.sinkID == selected {
            let id = item.carID ?? Self.id(for: item.peer)
            var entry = entries[id] ?? unlisted(id: id, item.peer)
            switch item.what {
            case .retrying(let step, let done, let limit):
                entry.activity = .retrying(step, retriesDone: done, limit: limit)
            case .awaited(let state):
                entry.activity = .awaited(state)
            }
            entries[id] = entry
        }
        if let casting, casting.peer.sinkID == selected {
            let id = Self.id(for: casting)
            var entry = entries[id] ?? unlisted(id: id, casting.peer)
            let hotspot: CarHotspotSource = casting.route == .hotspotFromBluetooth ? .fromBluetooth : .saved
            if let wait = casting.joinWait {
                entry.activity = .joiningHotspot(
                    elapsedSeconds: wait.elapsedSeconds, limitSeconds: wait.limitSeconds, hotspot: hotspot)
            } else if casting.locating {
                entry.activity = .locating(hotspot: hotspot)
            } else {
                entry.activity = .session(casting.route)
            }
            entries[id] = entry
        }
        for key in deleting {
            entries[key]?.isBeingDeleted = true
        }
        if let id = bluetoothLinkKeptWith, var entry = entries[id] {
            entry.found.insert(.bluetooth)
            entries[id] = entry
        }
        for (id, car) in recognised {
            guard var entry = entries[id] else { continue }
            if car.found { entry.found.insert(.bluetooth) }
            entry.absorbed = CarEntry.bluetoothIDPrefix + car.digest
            entries[id] = entry
        }
        return entries.values.sorted { $0.id < $1.id }
    }

    /// 这一次投屏在清单里算在哪一行名下。
    static func id(for casting: Casting) -> String {
        casting.carID ?? id(for: casting.peer)
    }

    /// 清单里本来没有、可这一次投屏（或者上一次的收场）说的就是它的那一台：手填地址的、刚从网络上撤了的、
    /// 还没在网络上找到的暂定那一台。没搜到；暂定的那一台名下存不了东西。
    private static func unlisted(id: String, _ peer: DiscoveredPeer) -> CarEntry {
        let keeps = peer.origin != .bluetooth && ReceiverInterfaceSize.isKept(peer)
        return CarEntry(
            id: id, name: peer.name, sinkID: peer.sinkID,
            settingsKey: keeps ? ReceiverInterfaceSize.key(for: peer) : nil)
    }
}
