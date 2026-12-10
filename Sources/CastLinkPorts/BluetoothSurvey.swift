import Foundation

/// 调试用的一次低功耗蓝牙扫描里看到的一台设备：只有它广播里带的东西。
public struct BluetoothSighting: Sendable, Equatable {
    /// 广播里的名字，没带就是 nil。
    public var name: String?
    /// 广播里带的服务标识。
    public var services: [String]
    /// 广播里说的「能不能连」，没说就是 nil。
    public var connectable: Bool?
    public var rssi: Int
    /// 厂商数据有多少字节（只记长度，不记内容）。
    public var manufacturerBytes: Int
    /// 厂商数据的摘要：加了一份只在这台手机上的盐再取的（`BluetoothSurveyLog.isSaltedDigest` 的样子），没有
    /// 厂商数据、扫描的那一层没给的为 nil。只为看同一台车前后几趟广播的是不是同一串；原文不出扫描的那一层。
    public var manufacturerDigest: String?

    public init(
        name: String? = nil, services: [String] = [], connectable: Bool? = nil, rssi: Int = 0,
        manufacturerBytes: Int = 0, manufacturerDigest: String? = nil
    ) {
        self.name = name
        self.services = services
        self.connectable = connectable
        self.rssi = rssi
        self.manufacturerBytes = manufacturerBytes
        self.manufacturerDigest = manufacturerDigest
    }
}

/// 额外的一种认法：广播里带着这几个服务号里的一个（给了厂商数据长度的话，还要正好是那么多字节）的，也当成
/// 「可能是车机」。**只用来认，不用来开**——连上之后要找的还是点了名的那个服务（`BluetoothSurveyLog.defaultCarServices`），
/// 没有就断开，一个字节都不写。
///
/// 为什么要有：平常的两样认法（名字的前缀、广播里带着那个服务）是照通用版的车机来的。有的厂商版
/// 发的是另一种广播——名字是写死的厂商名、一个 16 位的服务号、6 字节厂商数据、**不带那个服务**——照平常的认法认不出，
/// 预约的探测到了车上一台都不会连（实车没对过）。车上是点图标启动的，带不了启动参数，所以
/// 这种认法跟预约一起存（`BluetoothProbeBooking`）。
///
/// 按包认：服务号和厂商数据要在同一包广播里。拿不准厂商数据长度的就只给服务号。
public struct BluetoothCarHint: Sendable, Equatable {
    /// 服务标识，大写；写法都过得了 `BluetoothSurveyLog.isServiceIdentifier`。
    public let services: [String]
    /// 厂商数据要正好这么多字节；nil 是不看。
    public let manufacturerBytes: Int?
    /// 最多几个服务号、厂商数据最长多少（一包广播放不下更多）。
    public static let maximumServices = 4
    public static let maximumManufacturerBytes = 255

    /// 一个都写不对、太多、长度不像话的，返回 nil。
    public init?(services: [String], manufacturerBytes: Int? = nil) {
        let named = services.map { $0.uppercased() }
        guard !named.isEmpty, named.count <= Self.maximumServices,
            named.allSatisfy(BluetoothSurveyLog.isServiceIdentifier)
        else { return nil }
        if let manufacturerBytes {
            guard (0...Self.maximumManufacturerBytes).contains(manufacturerBytes) else { return nil }
        }
        self.services = named
        self.manufacturerBytes = manufacturerBytes
    }

    /// 写成一个词（没有空格）：`6967`、`6967,ABCD`、`6967/6`。存预约、进记录、启动参数都是这个写法。
    public var word: String {
        services.joined(separator: ",") + (manufacturerBytes.map { "/\($0)" } ?? "")
    }

    /// 读回 `word` 的写法；读不懂返回 nil。
    public init?(word: String) {
        let parts = word.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(parts.count) else { return nil }
        var bytes: Int?
        if parts.count == 2 {
            guard let given = Int(parts[1]), parts[1].allSatisfy(\.isNumber) else { return nil }
            bytes = given
        }
        let services = parts[0].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        self.init(services: services, manufacturerBytes: bytes)
    }

    /// 这一包广播对不对得上。
    public func matches(_ sighting: BluetoothSighting) -> Bool {
        if let manufacturerBytes, sighting.manufacturerBytes != manufacturerBytes { return false }
        let wanted = Set(services.map(BluetoothSurveyLog.canonical))
        return sighting.services.contains { wanted.contains(BluetoothSurveyLog.canonical($0)) }
    }
}

/// 连上一台之后列出来的一个服务：它的标识和各个特征的标识、能做什么。不含任何特征的值。
public struct BluetoothServiceListing: Sendable, Equatable {
    public struct Characteristic: Sendable, Equatable {
        public var id: String
        public var readable: Bool
        public var writable: Bool
        public var notifies: Bool

        public init(id: String, readable: Bool = false, writable: Bool = false, notifies: Bool = false) {
            self.id = id
            self.readable = readable
            self.writable = writable
            self.notifies = notifies
        }
    }

    public var id: String
    public var characteristics: [Characteristic]

    public init(id: String, characteristics: [Characteristic] = []) {
        self.id = id
        self.characteristics = characteristics
    }
}

/// 扫不了的原因。
public enum BluetoothSurveyUnavailable: String, Sendable, Equatable {
    case poweredOff
    case unauthorized
    case unsupported
    case unknown
}

/// 连那一台、列它的服务，结果怎样。
public enum BluetoothSurveyConnection: String, Sendable, Equatable {
    case listed
    case failed
    case timedOut
}

/// 一轮里几段扫描共用的记性（`BluetoothSurveyPlanner`：一轮里一段接一段地听，没有段数上限）：**不像车机的**设备这一轮里
/// 已经列过的不再列，一轮合起来最多列 `BluetoothSurveyLog.maxListed` 台；没再列的进那一段收尾那一笔的 `known`。
/// 像车机的不过这一道：逐笔照记的段里每一段都记，别的段里新听到才记（见下）。
///
/// 为什么要有：现场记录每个题目在两次开投之间最多留 200 笔（`DiagnosticsNotebook.perTopicLimit`），多出来的整笔
/// 丢掉。停车场里旁人的设备一段就能列满 40 台，每段都重列一遍的话到第 6 段 `ble.seen` 的额度就用完了——之后才
/// 开始广播的车机那一笔记不上，而那正是一直听着要抓的。
///
/// 两次清空之间至少隔 `renews`：App 切出去又切回来（每次回前台是新的一轮），旁人的设备也不会一遍遍重列。
///
/// **哪几段逐笔照记**（`notesInFull`）：一轮没有段数上限，每段都记开头、收尾两笔 `ble.scan` 的话，App 在前台
/// 摆 25 分钟这个题目的额度就用完了，之后还在不在听从记录里看不出来。所以头 `notedInFull` 段照记（车机上电后
/// 头几分钟最要紧），之后每 `thenEvery` 段照记一段（15 秒一段的话约 5 分钟一次，开头那一笔带着段号，读的人
/// 知道还在听）；其余的段只在**新**听到一台像车机的时候才记（`BluetoothSurveyLog.began`）。这样两笔一段、
/// 5 分钟一段，额度够用七个多小时。
///
/// 「新听到」：上一段里没听到过它（`car`）。连着听到的同一台不算——旁边停着一台一直在广播的车机时，每一段
/// 都算「听到了像车机的」，照样每段都记的话额度一样 25 分钟用完。它几时听不到了不靠这里：整整一段没有
/// 像车机的，连接器那一头另有一笔（`ble.unheard state=began`）。
public final class BluetoothSurveyRound: @unchecked Sendable {
    public static let renews = TimeSpan.seconds(120)
    public static let notedInFull = 8
    public static let thenEvery = 20

    /// 一轮的第 `part` 段（从 1 起）是不是逐笔照记的。
    public static func notesInFull(part: Int) -> Bool {
        part <= notedInFull || part % thenEvery == 0
    }

    private let lock = NSLock()
    private var renewed: Instant?
    private var listed: Set<String> = []
    /// 像车机的：上一段里听到过的、这一段里听到了的。
    private var carsBefore: Set<String> = []
    private var carsNow: Set<String> = []

    public init() {}

    /// 一段要开始了。是这一轮的头一段（`part` 是 1）、离上一次清空也够久了，就把记性清掉。
    public func begins(part: Int, now: Instant) {
        lock.withLock {
            carsBefore = carsNow
            carsNow.removeAll()
            if let renewed {
                guard part == 1, now >= renewed.adding(Self.renews) else { return }
            }
            renewed = now
            listed.removeAll()
        }
    }

    enum Verdict { case list, known, full }

    /// 不像车机的这一台要不要列：这一轮头一次见、也还列得下，记住它并且列；列过的、列满了的不列。
    func other(_ key: String) -> Verdict {
        lock.withLock {
            if listed.contains(key) { return .known }
            guard listed.count < BluetoothSurveyLog.maxListed else { return .full }
            listed.insert(key)
            return .list
        }
    }

    /// 不像车机的这一台这一轮里列过没有。只问，不记住它。
    func knows(_ key: String) -> Bool {
        lock.withLock { listed.contains(key) }
    }

    /// 这一段里听到了像车机的这一台：记住，并且答上一段里是不是也听到过它（连着听到的）。一段里一台问一次。
    func car(_ key: String) -> Bool {
        lock.withLock {
            carsNow.insert(key)
            return carsBefore.contains(key)
        }
    }
}

/// 把一次蓝牙扫描记进诊断（`ble.scan`、`ble.seen`、`ble.gatt`）。为的是在实车上看清：车机的投屏应用在
/// 低功耗蓝牙上广播了什么、有哪些服务和特征——它就是用这条路把热点名称和密码交给安卓手机的。
///
/// 记什么、不记什么（扫到的大多是旁人的手机、手表、耳机）：
/// - 每台设备头一次看到记一笔 `ble.seen`：第几台、像不像车机、广播的服务标识、能不能连、信号、厂商数据的
///   长度。**名字只在像车机时才记**；别的设备只记有没有名字。设备的地址、系统给的设备标识一律不记。
///   名字和服务标识可能在后来的包里才有：先前看着不像车机、后来像了的，补记一笔（`late=1`）；已经记成车机的，
///   名字后到、点了名的服务后到，也各补记一笔（真手机上同一台假车机一遍 `name=-`、一遍有名字）。
/// - 128 位的标识怎么写（`written`）：像车机的写全，各段之间用 `.`——照常用 `-` 连着的 36 个字符会被落盘前
///   那道兜底的去敏当成不透明数据遮成 `…(36)`（冒烟里 `services=…(36)`，看不出是不是车机那个服务）；
///   不像车机的只写头一段加 `*`（旁人的设备有的拿整串标识当自己的编号）。4 位、8 位的短写照原样。
/// - 「像车机」：名字以认得的前缀开头（不分大小写），或者广播了点名的服务标识。
/// - 像车机的连上之后，每个服务记一笔 `ble.gatt`：服务标识、各特征的标识和 r / w / n（可读 / 可写 / 可通知）。
///   特征的值不读、不记。
/// - 不像车机的最多列 `maxListed` 台，多出来的只进收尾那一笔的总数。给了 `round`（一轮里的一段）时这个数是
///   一轮合起来算的，这一轮里列过的不再列（`BluetoothSurveyRound`），收尾那一笔多一项 `known`。
/// - 一轮里不逐笔照记的那些段（`BluetoothSurveyRound.notesInFull`）：没有新听到像车机的，一笔都不记；新听到
///   一台（上一段里没有它），从那一下起照记——先补上开头那一笔（时刻是听到的那一下，不是这一段起听的那一下），
///   再记那一台，收尾照记。连着听到的同一台在这样的段里不记。旁人的设备在这样的段里不列，也不算进这一轮
///   「列过的」：下一个照记的段里还在就列。
///   **记不记只是记录的事**：`saw` 照旧告诉叫的人「这一台像车机」，首页那一组每一段都得到「听到了」。
public final class BluetoothSurveyLog: @unchecked Sendable {
    public static let scanTopic = "ble.scan"
    public static let seenTopic = "ble.seen"
    public static let gattTopic = "ble.gatt"
    public static let defaultCarNamePrefixes = ["Carbit", "EC_", "EasyConn"]
    /// 车机的投屏应用开的那个低功耗蓝牙服务——**连上之后**要找的（没在实车上
    /// 见过）。它下面的特征有三种摆法（`EasyConnBluetooth.wiring`）。广播里并不带它。
    public static let defaultCarServices = ["0000B360-D6D8-C7EC-BDF0-EAB1BFC6BCBC"]
    /// **广播里**带着这些服务号的算像车机。`6967` 是车机真正广播的那一个：通用版和厂商版广播的
    /// 都是它（实车没对过）。早先只认「广播里带那个服务」（上面那个 `B360`）是照一处读错的记法写的——那个服务
    /// 只在连上之后看得到——留着无害。认出来只是「去连它」的理由：连上没有 `defaultCarServices` 里的服务就断开，
    /// 一个字节都不写。
    public static let defaultCarAdvertisedServices = ["6967"] + defaultCarServices
    public static let maxListed = 40
    /// 一笔里最多写几个标识（广播的服务、一个服务的特征）；多出来的写成 `+N`。
    public static let maxIdentifiersPerNote = 12

    private let notes: any DiagnosticNotes
    private let carNamePrefixes: [String]
    private let carServices: Set<String>
    private let hints: [BluetoothCarHint]
    private let round: BluetoothSurveyRound?
    private let lock = NSLock()
    private var numbers: [String: Int] = [:]
    private var carLike: Set<Int> = []
    /// 像车机的那几台，记下的那几笔里已经有了什么：名字、点了名的服务、厂商数据的摘要。
    private var written: [Int: (name: Bool, service: Bool, mark: Bool)] = [:]
    private var listedDevices: Set<Int> = []
    /// 这一段里看到、这一轮早先列过所以没再列的有几台。
    private var known = 0
    private var finishedAlready = false
    /// 这一段不逐笔照记（`BluetoothSurveyRound.notesInFull`）。
    private var sparing = false
    /// 不逐笔照记的那一段压着没记的开头那一笔：新听到像车机的那一下补记，一直没有就连收尾一起不记。
    private var heldStart: [DiagnosticNote.Field]?
    /// 像车机的那几台，这一段里它的那几笔记不记（头一笔时定下来，名字后到补记的那几笔跟着它）。
    private var carNoted: [Int: Bool] = [:]

    /// - carNamePrefixes: 名字以这些开头的算像车机。
    /// - carServices: **广播了**这些服务标识里任何一个的算像车机。
    /// - hints: 额外的认法（`BluetoothCarHint`）：对得上的也算像车机，记的那一笔带 `hint=1`。
    /// - round: 这一段属于哪一轮（隔一阵听一次的那种才有）；不给就是单独的一段。
    public init(
        notes: any DiagnosticNotes, carNamePrefixes: [String] = BluetoothSurveyLog.defaultCarNamePrefixes,
        carServices: [String] = BluetoothSurveyLog.defaultCarAdvertisedServices,
        hints: [BluetoothCarHint] = [], round: BluetoothSurveyRound? = nil
    ) {
        self.notes = notes
        self.round = round
        self.carNamePrefixes = carNamePrefixes.map { $0.lowercased() }.filter { !$0.isEmpty }
        self.carServices = Set(carServices.map(Self.canonical))
        self.hints = hints
    }

    /// 一个服务标识拿来比的样子：大写；蓝牙基准段里的 16 位 / 32 位标识写成全长（`00006967-0000-1000-8000-00805F9B34FB`）
    /// 和写成短的（`6967`）是同一个，都归成短的。
    public static func canonical(_ identifier: String) -> String {
        let upper = identifier.uppercased()
        let base = "-0000-1000-8000-00805F9B34FB"
        guard upper.count == 36, upper.hasSuffix(base) else { return upper }
        let head = String(upper.prefix(8))
        return head.hasPrefix("0000") ? String(head.suffix(4)) : head
    }

    /// - part: 这一轮的第几段（从 1 起）；单独的一段不给。一轮里不逐笔照记的那些段，这一笔先压着。
    public func began(seconds: Int, part: Int? = nil) {
        var fields: [DiagnosticNote.Field] = [.init("state", "started"), .init("seconds", "\(seconds)")]
        if let part { fields.append(.init("part", "\(part)")) }
        if let part, round != nil, !BluetoothSurveyRound.notesInFull(part: part) {
            lock.withLock {
                sparing = true
                heldStart = fields
            }
            return
        }
        notes.record(DiagnosticNote(topic: Self.scanTopic, fields: fields))
    }

    public func unavailable(_ why: BluetoothSurveyUnavailable) {
        notes.note(Self.scanTopic, ["state": "unavailable", "why": why.rawValue])
    }

    /// 看到一台设备（同一台会来很多次：广播包和它的应答包是分开到的，名字和服务标识可能在后来的包里）。
    /// `key` 是扫描的人用来认「同一台」的标识，只拿来去重，不进记录。
    ///
    /// 要记一笔的时候返回它是第几台、这一台像不像车机：头一次看到；先前看着不像车机、这一包里有了车机的名字或
    /// 服务标识（补记一笔，带 `late=1`）；已经记成车机的那一台，这一包头一次带来名字、或者头一次带来点了名的
    /// 服务、头一次带来厂商数据的摘要（各补记一笔，也带 `late=1`——这一包自己像不像车机不论：名字不在认得的
    /// 前缀里的车机，名字就是这样到的；厂商数据常在应答包里，比头一包晚到）。
    /// 别的时候返回 nil。不像车机的最多列 `maxListed` 台，像车机的不受这个限；没列的那些返回 nil。
    /// 一轮里不逐笔照记的段里连着听到的同一台车机：不记，可照样返回（听到了这件事要告诉叫的人）。
    @discardableResult
    public func saw(key: String, _ sighting: BluetoothSighting) -> (number: Int, looksLikeCar: Bool)? {
        let services = sighting.services.map(Self.canonical)
        let usual = Self.looksLikeCar(
            name: sighting.name, services: services, prefixes: carNamePrefixes, carServices: carServices)
        // 平常的两样都对不上、只靠额外的认法认出来的：记的那一笔标出来，读的人知道这一台是「候选」。
        let hinted = !usual && hints.contains { $0.matches(sighting) }
        let packetLooksLikeCar = usual || hinted
        let named = sighting.name != nil
        let advertises = services.contains { carServices.contains($0) }
        let marked = sighting.manufacturerDigest != nil
        let noted: (number: Int, car: Bool, late: Bool)? = lock.withLock {
            guard let number = numbers[key] else {
                let number = numbers.count + 1
                numbers[key] = number
                if packetLooksLikeCar {
                    carLike.insert(number)
                    written[number] = (named, advertises, marked)
                }
                return (number, packetLooksLikeCar, false)
            }
            guard carLike.contains(number) else {
                guard packetLooksLikeCar else { return nil }
                carLike.insert(number)
                written[number] = (named, advertises, marked)
                return (number, true, true)
            }
            let had = written[number] ?? (false, false, false)
            guard (named && !had.name) || (advertises && !had.service) || (marked && !had.mark) else {
                return nil
            }
            written[number] = (had.name || named, had.service || advertises, had.mark || marked)
            return (number, true, true)
        }
        guard let noted else { return nil }
        if !noted.car {
            if let round {
                let spared: Bool = lock.withLock {
                    guard sparing else { return false }
                    if round.knows(key) { known += 1 }
                    return true
                }
                if spared { return nil }
                switch round.other(key) {
                case .list: break
                case .known:
                    lock.withLock { known += 1 }
                    return nil
                case .full: return nil
                }
            } else if noted.number > Self.maxListed {
                return nil
            }
        }
        let looksLikeCar = noted.car
        if looksLikeCar, let round {
            let goesOnRecord: Bool = lock.withLock {
                if let decided = carNoted[noted.number] { return decided }
                let heardLastPart = round.car(key)
                let decided = !(sparing && heardLastPart)
                carNoted[noted.number] = decided
                return decided
            }
            if !goesOnRecord { return (noted.number, true) }
        }
        var fields: [DiagnosticNote.Field] = [
            .init("n", "\(noted.number)"), .init("carLike", looksLikeCar ? "1" : "0"),
        ]
        if looksLikeCar {
            fields.append(.init("name", sighting.name ?? "-"))
        } else {
            fields.append(.init("named", sighting.name == nil ? "0" : "1"))
        }
        // 写进记录的照听到的样子写（只转成大写）；归成一种写法只是拿来比的。
        let heard = sighting.services.map { $0.uppercased() }
        fields.append(.init("services", Self.joined(heard.map { Self.written($0, whole: looksLikeCar) })))
        fields.append(.init("connectable", sighting.connectable.map { $0 ? "1" : "0" } ?? "-"))
        fields.append(.init("rssi", "\(sighting.rssi)"))
        fields.append(.init("mfgBytes", "\(sighting.manufacturerBytes)"))
        // 像车机的那一台多记厂商数据的摘要（加过盐的）：前后几趟一样不一样，就是它广播的那一串变没变。只收
        // 摘要的样子，给来的不是这个样子的记成 `?`——原文不进记录。
        if looksLikeCar, let digest = sighting.manufacturerDigest {
            fields.append(.init("mfg", Self.isSaltedDigest(digest) ? digest : "?"))
        }
        if hinted { fields.append(.init("hint", "1")) }
        if noted.late { fields.append(.init("late", "1")) }
        let held: [DiagnosticNote.Field]? = lock.withLock {
            defer { heldStart = nil }
            return heldStart
        }
        if let held { notes.record(DiagnosticNote(topic: Self.scanTopic, fields: held)) }
        notes.record(DiagnosticNote(topic: Self.seenTopic, fields: fields))
        return (noted.number, looksLikeCar)
    }

    /// 这一包广播：像不像车机、是不是直接带着点了名的服务。只判，不记。
    public func judge(_ sighting: BluetoothSighting) -> (looksLikeCar: Bool, advertisesCarService: Bool) {
        let services = sighting.services.map(Self.canonical)
        let advertises = services.contains { carServices.contains($0) }
        let looks =
            Self.looksLikeCar(
                name: sighting.name, services: services, prefixes: carNamePrefixes, carServices: carServices)
            || hints.contains { $0.matches(sighting) }
        return (looks, advertises)
    }

    /// 这一台记成了第几台；没见过是 nil。
    public func number(of key: String) -> Int? {
        lock.withLock { numbers[key] }
    }

    /// 连上第 `number` 台的那一下，记一笔系统给这台设备的标识的**摘要**：`ble.gatt n= state=connected device=`。
    /// 那个标识是系统替每部手机各编一个的，同一台设备在同一部手机上通常前后不变——几趟记录里的摘要一样不一样，
    /// 就是它变没变。
    ///
    /// 只收摘要的样子（`isDeviceDigest`：`sha256:` 加 8 位小写十六进制）。给来的不是这个样子——比如把标识的
    /// 原文递了进来——不照写，记成 `device=?`：原文不进记录。
    public func connected(number: Int, deviceDigest: String) {
        let device = Self.isDeviceDigest(deviceDigest) ? deviceDigest : "?"
        notes.note(Self.gattTopic, ["n": "\(number)", "state": "connected", "device": device])
    }

    /// 是不是加过盐的摘要的样子：`salted:` 加 8 位小写十六进制。
    public static func isSaltedDigest(_ text: String) -> Bool {
        let marker = "salted:"
        guard text.hasPrefix(marker) else { return false }
        let rest = text.dropFirst(marker.count)
        return rest.count == 8 && rest.allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }
    }

    /// 是不是设备标识摘要的样子：`sha256:` 加 8 位小写十六进制。
    public static func isDeviceDigest(_ text: String) -> Bool {
        let marker = "sha256:"
        guard text.hasPrefix(marker) else { return false }
        let digits = text.dropFirst(marker.count)
        return digits.count == 8
            && digits.allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }
    }

    /// 和第 `number` 台的那条通道在哪一步断的（`BluetoothCarLinkEnding` 的名字），系统给了错误就带上
    /// （`err=<哪一类>:<编号>`，见 `errorWord`）。弹了配对框被用户取消、对面要求先配对，靠这个编号才分得出。
    public func linkEnded(number: Int, ending: String, error: String? = nil) {
        var fields: [DiagnosticNote.Field] = [.init("n", "\(number)"), .init("state", ending)]
        if let error { fields.append(.init("err", error)) }
        notes.record(DiagnosticNote(topic: Self.gattTopic, fields: fields))
    }

    /// 系统给的这个蓝牙错误是不是「对面要求先配对 / 配对没成」。只看哪一类、哪个编号：
    /// 特征那一层（`CBATTErrorDomain`）5 要先认证、8 要先授权、12 密钥不够长、15 要先加密；连接那一层
    /// （`CBErrorDomain`）14 对面把配对信息删了、15 加密超时。碰到这种：记一笔、当场停、不重试——每连一次车机屏
    /// 上都可能弹一次配对码。
    public static func asksForPairing(domain: String, code: Int) -> Bool {
        switch domain {
        case "CBATTErrorDomain": return [5, 8, 12, 15].contains(code)
        case "CBErrorDomain": return [14, 15].contains(code)
        default: return false
        }
    }

    /// 系统的蓝牙错误写成 `<哪一类>:<编号>`：`cb` 是连接那一层的（`CBErrorDomain`），`att` 是特征那一层的
    /// （`CBATTErrorDomain`，5 = 要先认证、15 = 要先加密，就是「要配对」），别的类写 `other`。只有编号，
    /// 不带系统的描述文字（里面可能有设备的名字）。
    public static func errorWord(domain: String, code: Int) -> String {
        let kind: String
        switch domain {
        case "CBErrorDomain": kind = "cb"
        case "CBATTErrorDomain": kind = "att"
        default: kind = "other"
        }
        return "\(kind):\(code)"
    }

    /// 连上第 `number` 台之后列出来的一个服务。
    public func listed(number: Int, _ service: BluetoothServiceListing) {
        lock.withLock { _ = listedDevices.insert(number) }
        let characteristics = service.characteristics.map { characteristic -> String in
            var can = ""
            if characteristic.readable { can += "r" }
            if characteristic.writable { can += "w" }
            if characteristic.notifies { can += "n" }
            return "\(Self.written(characteristic.id.uppercased(), whole: true)):\(can.isEmpty ? "-" : can)"
        }
        notes.record(
            DiagnosticNote(
                topic: Self.gattTopic,
                fields: [
                    .init("n", "\(number)"),
                    .init("service", Self.written(service.id.uppercased(), whole: true)),
                    .init("characteristics", Self.joined(characteristics)),
                ]))
    }

    /// 连第 `number` 台、列它的服务这件事收场了。
    public func connection(number: Int, _ outcome: BluetoothSurveyConnection, services: Int = 0) {
        notes.note(
            Self.gattTopic, ["n": "\(number)", "state": outcome.rawValue, "services": "\(services)"])
    }

    /// 扫完了。叫第二次什么都不记。不逐笔照记的那一段、开头那一笔还压着（没听到像车机的）：也不记。
    public func finished() {
        let totals: (devices: Int, cars: Int, listed: Int, known: Int)? = lock.withLock {
            guard !finishedAlready else { return nil }
            finishedAlready = true
            guard heldStart == nil else { return nil }
            return (numbers.count, carLike.count, listedDevices.count, known)
        }
        guard let totals else { return }
        var fields: [DiagnosticNote.Field] = [
            .init("state", "finished"), .init("devices", "\(totals.devices)"),
            .init("carLike", "\(totals.cars)"),
            .init("listed", "\(totals.listed)"),
        ]
        if round != nil { fields.append(.init("known", "\(totals.known)")) }
        notes.record(DiagnosticNote(topic: Self.scanTopic, fields: fields))
    }

    /// 是不是一个写得对的蓝牙服务标识：4 位或 8 位十六进制的短写，或者 8-4-4-4-12 的全写。启动参数给的
    /// 标识先过这一道——写错的交给系统去造标识会让 App 当场退出。
    public static func isServiceIdentifier(_ text: String) -> Bool {
        let groups = text.split(separator: "-", omittingEmptySubsequences: false)
        let lengths = groups.map(\.count)
        guard lengths == [4] || lengths == [8] || lengths == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { $0.allSatisfy { $0.isASCII && $0.isHexDigit } }
    }

    /// 一个蓝牙标识往记录里怎么写。8-4-4-4-12 的全写：`whole` 时各段用 `.` 连（`0000B360.D6D8.C7EC.BDF0.EAB1BFC6BCBC`），
    /// 不然只留头一段加 `*`（`0000B360*`）。别的（4 位、8 位的短写，写得不对的）照原样。
    public static func written(_ identifier: String, whole: Bool) -> String {
        let groups = identifier.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return identifier }
        return whole ? groups.joined(separator: ".") : "\(groups[0])*"
    }

    static func looksLikeCar(
        name: String?, services: [String], prefixes: [String], carServices: Set<String>
    ) -> Bool {
        if let name = name?.lowercased(), prefixes.contains(where: { name.hasPrefix($0) }) { return true }
        return services.contains { carServices.contains($0) }
    }

    private static func joined(_ identifiers: [String]) -> String {
        guard !identifiers.isEmpty else { return "-" }
        let shown = identifiers.prefix(maxIdentifiersPerNote).joined(separator: ",")
        let more = identifiers.count - maxIdentifiersPerNote
        return more > 0 ? "\(shown),+\(more)" : shown
    }
}
