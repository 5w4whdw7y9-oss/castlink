import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation

/// 设备与版本：导出文件开头那几行，也随每次启动记一条。由组合根填（这一层拿不到 UIKit）。
public struct DiagnosticsInfo: Codable, Equatable, Sendable {
    /// 这个安装包是哪一笔提交、什么时候编的，如「1a2b3c4 · 2027-01-15 08:00」（`AppBuildStamp.display`）；
    /// 构建时没给这两样的话是版本与构建号，如「0.1.0 (12)」。
    public var app: String
    /// 机型标识，如「iPhone15,2」。
    public var device: String
    /// 系统与版本，如「iOS 26.1」。
    public var system: String
    /// 界面用的语言，如「zh-Hans」。
    public var language: String
    /// 手机的时区，如「Asia/Shanghai」：记录里的时刻是 UTC，打印时换回用户在车上看到的钟点。
    public var timeZone: String

    public init(
        app: String, device: String, system: String, language: String,
        timeZone: String = TimeZone.current.identifier
    ) {
        self.app = app
        self.device = device
        self.system = system
        self.language = language
        self.timeZone = timeZone
    }
}

/// 诊断记录里的一条：什么时候、哪个进程、发生了什么。只有快照里有的东西，不记画面内容。
///
/// 字段名就是导出文件的格式，读记录的工具按它读；改了要一起改工具与 `version`。
public struct DiagnosticsRecord: Codable, Equatable, Sendable {
    /// 记录出自哪个进程。整条投屏都在 App 进程里，只有这一种；这一项是导出文件格式的一部分，所以留着。
    public enum Process: String, Codable, Sendable {
        case app
    }

    public enum Kind: String, Codable, Sendable {
        /// 这个进程这次启动，带设备与版本。
        case launched
        case foreground, background
        /// 启动时场景既不在前台也不在后台（系统弹窗盖着、熄屏时点开）：之后到了前台另有一条 `foreground`。
        case inactive
        /// 设备列表变了：此刻的全部条目。
        case receivers
        /// 查找出的问题变了：协议 → 问题。
        case issues
        /// 本机地址变了：「地址 网卡」。
        case addresses
        case settings
        /// 选中的内容源变了。
        case source
        case sessionStarted
        /// 投屏的阶段或重连次数变了。
        case phase
        /// 出画面之后的发送速率：落盘的是 10 秒一条的汇总（`ThroughputSummary`）。
        case throughput
        case sessionEnded
        /// 插件或编排器记的一笔（`DiagnosticNotes`）：快照里没有、查问题时用得上的参数与事件。
        case note
    }

    public struct Peer: Codable, Equatable, Sendable {
        public var sink: String
        public var id: String
        public var name: String
        /// 设备的编号。记录里不是原文，是短摘要（`sha256:` + 8 位十六进制，见 `IdentityDigest`）：
        /// 同一台设备每次是同一个值，能看出是不是同一台，看不出编号。
        public var identity: String?
        /// 列表里标着「上次使用」（只在 `receivers` 里有）。
        public var lastUsed: Bool?

        public init(sink: String, id: String, name: String, identity: String?, lastUsed: Bool?) {
            self.sink = sink
            self.id = id
            self.name = name
            self.identity = identity
            self.lastUsed = lastUsed
        }
    }

    public struct Failure: Codable, Equatable, Sendable {
        public var stage: String
        public var reason: String
        public var detail: String

        public init(stage: String, reason: String, detail: String) {
            self.stage = stage
            self.reason = reason
            self.detail = detail
        }
    }

    public struct Session: Codable, Equatable, Sendable {
        public var peer: Peer
        public var source: String
        public var launch: String

        public init(peer: Peer, source: String, launch: String) {
            self.peer = peer
            self.source = source
            self.launch = launch
        }
    }

    public struct Phase: Codable, Equatable, Sendable {
        /// `SessionPhase` 的名字：connecting / starting / streaming / reconnecting / waitingForLink。
        public var name: String
        /// 协商出的格式，如「1904x672@30 h264」（starting / streaming 才有）。
        public var format: String?
        /// 第几次重连（reconnecting 才有）。
        public var attempt: Int?
        /// 为什么在重连（reconnecting 才有）。
        public var cause: Failure?
        /// 出过画面之后又成功接上的次数。
        public var reconnects: Int
        /// 这一次投屏的声音：playing / idle / displaced，不带声音是「off:原因」。声音变了也记一条。
        /// `off:leftToPhone` 是这一遍开投时「投屏时传输声音」关着——声音没经投屏走，留给手机自己（读记录的人靠它知道
        /// 这一遍声音走的哪条路）。旧版记的 `off:turnedOff` 是另一回事：那时关着只是不向接收端发，手机的声音照样被
        /// 接管；现在的版本不再记这个词。`off:phoneSendsNone` 是这一遍本该带声音、手机却一路声音都没开（它的声音
        /// 没进投屏）——投着的时候手机后来开了声音流，会变回别的。
        public var audio: String?
        /// 接收端那头的画面：away（车机切到了别的界面）/ recovering（车机在自己恢复画面）；在显示时没有这一项。变了也记一条。
        public var presence: String?
        /// 内容源自己在忙、界面因此换了说法的那一段：reconnectingWiFi（在让手机重新连一次 Wi‑Fi）/ recallingPhone
        /// （出过画面之后在请手机连回来）；没在忙时没有这一项。变了也记一条：看不到手机屏幕时，从记录里知道界面那几秒说的是什么。
        public var activity: String?

        public init(
            name: String, format: String? = nil, attempt: Int? = nil, cause: Failure? = nil, reconnects: Int,
            audio: String? = nil, presence: String? = nil, activity: String? = nil
        ) {
            self.name = name
            self.format = format
            self.attempt = attempt
            self.cause = cause
            self.reconnects = reconnects
            self.audio = audio
            self.presence = presence
            self.activity = activity
        }
    }

    /// 一段时间的发送速率。`fps`、`bps` 是这段里各秒读数的平均，`minFps` 是最低的那一秒，`samples` 是读数个数；
    /// `frames`、`keyframes` 是到这段末尾为止的累计。早先每秒一条的记录没有 `minFps` 与 `samples`。
    public struct Throughput: Codable, Equatable, Sendable {
        public var fps: Double
        public var bps: Double
        public var frames: Int
        public var keyframes: Int
        public var minFps: Double?
        public var samples: Int?

        public init(
            fps: Double, bps: Double, frames: Int, keyframes: Int, minFps: Double? = nil, samples: Int? = nil
        ) {
            self.fps = fps
            self.bps = bps
            self.frames = frames
            self.keyframes = keyframes
            self.minFps = minFps
            self.samples = samples
        }
    }

    public struct Ending: Codable, Equatable, Sendable {
        public var peer: Peer
        public var source: String
        /// stoppedInApp / sourceFinished / failed；排着队还没开始就撤回的是 withdrawn。
        public var cause: String
        public var failure: Failure?

        public init(peer: Peer, source: String, cause: String, failure: Failure?) {
            self.peer = peer
            self.source = source
            self.cause = cause
            self.failure = failure
        }
    }

    public struct Settings: Codable, Equatable, Sendable {
        public var maxFrameRate: Int
        public var resolution: String
        public var preferredSource: String?
        /// 这时用的是哪种投屏协议：组合根注册的接收端里选定的那一个的标识（`easyconn.reverse`、`carlife`、
        /// `browser.receiver`），不是存档里的原文。换协议时这一条会再记一次。老记录里没有这一项。
        public var receiverProtocol: String?
        /// 「投屏时传输声音」拨成了开还是关。它对下一次投屏生效：这一条说的是用户拨成了什么、几时拨的（拨了这一条
        /// 会再记一次）；哪一遍照哪个值走，看那一遍 `phase` 记录里 `audio` 是不是 `off:leftToPhone`。老记录里没有这一项。
        public var sendsAudio: Bool?

        public init(
            maxFrameRate: Int, resolution: String,
            preferredSource: String?,
            receiverProtocol: String? = nil, sendsAudio: Bool? = nil
        ) {
            self.maxFrameRate = maxFrameRate
            self.resolution = resolution
            self.preferredSource = preferredSource
            self.receiverProtocol = receiverProtocol
            self.sendsAudio = sendsAudio
        }
    }

    /// 「记一笔」的一笔：主题，加按写的顺序排的几项「名字 = 文字」。
    public struct Note: Codable, Equatable, Sendable {
        public struct Field: Codable, Equatable, Sendable {
            public var name: String
            public var value: String

            public init(name: String, value: String) {
                self.name = name
                self.value = value
            }
        }

        public var topic: String
        public var fields: [Field]

        public init(topic: String, fields: [Field]) {
            self.topic = topic
            self.fields = fields
        }

        public init(_ note: DiagnosticNote) {
            self.init(topic: note.topic, fields: note.fields.map { Field(name: $0.name, value: $0.value) })
        }
    }

    public var time: Date
    public var process: Process
    public var kind: Kind
    public var info: DiagnosticsInfo?
    public var receivers: [Peer]?
    public var issues: [String: String]?
    public var addresses: [String]?
    public var settings: Settings?
    public var source: String?
    public var session: Session?
    public var phase: Phase?
    public var throughput: Throughput?
    public var ending: Ending?
    public var note: Note?

    public init(time: Date, process: Process, kind: Kind) {
        self.time = time
        self.process = process
        self.kind = kind
    }
}

/// 存诊断记录的地方。一个进程一份；同一份可以被别的线程读（导出时）。
public protocol DiagnosticsStore: AnyObject, Sendable {
    func append(_ record: DiagnosticsRecord)
    /// 存着的全部记录，先上一次运行的、后这一次的。读不懂的行跳过。
    func records() -> [DiagnosticsRecord]
    /// 上一次运行留下的记录（不含发送速率的汇总），按写的先后。分不出哪些是上一次的存储给空的。
    func previousRunRecords() -> [DiagnosticsRecord]
    /// 等排着的写完。App 退到后台时调：之后进程可能被系统直接收掉。
    func flush()
    /// 把存着的记录全部删掉（用户在设置里点了「清空诊断信息」）：这一次的、留着的前几份，各路都删。之后
    /// `records()` 是空的，再写的从头记。排在它前面的写先写完再删，排在它后面的照常写。
    func removeAll()
}

extension DiagnosticsStore {
    public func flush() {}
    public func previousRunRecords() -> [DiagnosticsRecord] { [] }
}

/// 只在内存里的存储（预览、演示与用例）。
public final class InMemoryDiagnosticsStore: DiagnosticsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [DiagnosticsRecord] = []

    public init() {}

    public func append(_ record: DiagnosticsRecord) {
        lock.withLock { stored.append(record) }
    }

    public func records() -> [DiagnosticsRecord] {
        lock.withLock { stored }
    }

    public func removeAll() {
        lock.withLock { stored = [] }
    }
}

/// 写在文件里的存储：一行一条 JSON（JSON Lines）。App 被杀或卡死，下次打开仍能导出。
///
/// 周期性的记录（发送速率的汇总）和其余记录分两路放：`<名字>.jsonl` 放启动、阶段、失败、结束与「记一笔」，
/// `<名字>.periodic.jsonl` 放汇总，各有各的上限，所以行程再长，周期性的记录也挤不掉开头的连接过程。
/// 打开时把上一次运行的挪成 `.previous`；这一次的写满上限也挪过去。两路都再往前留（`.previous.2`、`.previous.3`
/// ……数越大越早），留多少看 `Retention`：**按合起来的大小和时间，不按「几次启动」**。原来事件那一路只留四份、
/// 汇总那一路只留两份——短时间内连续多次重开，先前那一次较长的记录就会被顶掉。
///
/// 目录不参与备份；文件的保护级别是「首次解锁后可用」：锁屏时投屏还在跑、还在写。系统给的错误描述、
/// 「记一笔」的值这些自由文本，落盘前去敏、截到 `freeTextLimit` 个字符（`sanitizingFreeText`）。
///
/// 写在自己的串行队列上：`append` 立刻返回（插件「记一笔」时不能等磁盘），`records()` 等排着的写完再读，先后不乱。
public final class FileDiagnosticsStore: DiagnosticsStore, @unchecked Sendable {
    public static let freeTextLimit = 2000

    /// 「上一份」之外再往前留多少。从新到旧数：连「上一份」合起来超过 `bytes` 的那一份、最后一次写入早过 `age`
    /// 的那一份，从它起更早的都不留。「上一份」不在这里管，它总是留着（下次打开要读它判断上一次是怎么没的）。
    /// 一路最多占「这一次的上限 + `bytes`」。
    ///
    /// 管事的是大小和时间这两条线。`files` 只是文件名编号排到几为止，放得很大，平常撞不到：连着划掉重开几十次
    /// （每次只有几千到十几万字节）正是丢过记录的那种用法，不能让份数先撞线把前面那一次长的顶掉。
    public struct Retention: Sendable, Equatable {
        public var files: Int
        public var bytes: Int
        public var age: TimeInterval

        public init(files: Int, bytes: Int, age: TimeInterval) {
            self.files = files
            self.bytes = bytes
            self.age = age
        }

        /// 启动、阶段、失败那一路：往前 3 MB、一周——连这一次的 1 MB 最多占 4 MB，和原来四份各 1 MB 一样多
        /// （「这一次投屏」那一页每秒把留着的全读一遍，不往上加）。单次较长启动通常约 1.5–13.5 万字节，
        /// 够留二十次以上的启动；一打开就划掉的那种每次几千字节，几百次也在。
        public static let events = Retention(files: 400, bytes: 3_000_000, age: 7 * 24 * 3600)
        /// 发送速率汇总那一路：往前 1 MB、一周（10 秒一条，一小时约 6 万字节）。
        public static let periodic = Retention(files: 400, bytes: 1_000_000, age: 7 * 24 * 3600)
    }

    private struct Stream {
        let current: URL
        let previous: URL
        /// 比 `previous` 更早的几份，从新到旧。
        var older: [URL] = []
        let maxBytes: Int
        let retention: Retention
        var size = 0
    }

    private let queue = DispatchQueue(label: "castlink.diagnostics.file")
    /// 认出「已经在这条队列上」。在它上面再同步等它就永远等不到——比如写记录的那条线上出了未捕获的异常，
    /// 处理函数要等记录写完再让进程退出。每个存储一个，不然在别的存储的队列上也会被当成在自己的上面。
    private let queueMark = DispatchSpecificKey<Bool>()
    private var events: Stream
    private var periodic: Stream
    private let now: @Sendable () -> Date

    /// 已经挪成「上一份」和更早的那几份解出来的记录。它们写完就不再变，而界面上「这一次投屏」那一页每秒读
    /// 一遍全部记录——文件写满时那是每秒重新解几 MB 的 JSON，其中大半是这些不会变的。解过一次就留着；
    /// 留着的每一份记着读它时文件是哪一个、多大、什么时候改的，对不上（挪过一格、被别的进程换掉）就重读。
    /// 系统内存吃紧时由它自己放掉；这一次还在写的那一份不留，每次照读。
    private let settled = NSCache<NSURL, SettledFile>()
    /// 真的去读并解了几次文件（用例看的）。
    private(set) var filesDecoded = 0

    private final class SettledFile {
        let identity: FileIdentity
        let records: [DiagnosticsRecord]

        init(identity: FileIdentity, records: [DiagnosticsRecord]) {
            self.identity = identity
            self.records = records
        }
    }

    /// 认一份文件还是不是读的时候的那一份：文件系统里的编号（改名不变）、大小、改动时刻。
    private struct FileIdentity: Equatable {
        let number: UInt64?
        let size: UInt64
        let modified: Date?

        init?(of url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                let size = (attributes[.size] as? NSNumber)?.uint64Value
            else { return nil }
            self.size = size
            number = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            modified = attributes[.modificationDate] as? Date
        }
    }

    /// - Parameters:
    ///   - directory: 放记录的目录，没有就建。
    ///   - name: 文件名前缀（`app`）。
    ///   - maxBytes: 启动、阶段、失败等记录那一路的上限。
    ///   - maxPeriodicBytes: 发送速率汇总那一路的上限（10 秒一条，50 万字节约够 8 小时）。
    ///   - startsNewRun: 要往里写的打开时传 true（上一次的挪成 previous）；只读不写的传 false，不动它的文件。
    ///   - retention / periodicRetention: 两路各往前留多少。
    ///   - now: 现在几点（量各份多久没写过了）；用例给假的。
    public init(
        directory: URL, name: String, maxBytes: Int = 1_000_000, maxPeriodicBytes: Int = 500_000,
        startsNewRun: Bool = true, retention: Retention = .events, periodicRetention: Retention = .periodic,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.now = now
        events = Stream(
            current: directory.appendingPathComponent("\(name).jsonl"),
            previous: directory.appendingPathComponent("\(name).previous.jsonl"),
            older: (0..<max(0, retention.files)).map {
                directory.appendingPathComponent("\(name).previous.\($0 + 2).jsonl")
            },
            maxBytes: maxBytes, retention: retention)
        periodic = Stream(
            current: directory.appendingPathComponent("\(name).periodic.jsonl"),
            previous: directory.appendingPathComponent("\(name).periodic.previous.jsonl"),
            older: (0..<max(0, periodicRetention.files)).map {
                directory.appendingPathComponent("\(name).periodic.previous.\($0 + 2).jsonl")
            },
            maxBytes: maxPeriodicBytes, retention: periodicRetention)
        queue.setSpecific(key: queueMark, value: true)
        let files = FileManager.default
        try? files.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.excludeFromBackup(directory)
        guard startsNewRun else { return }
        if files.fileExists(atPath: events.current.path) { Self.rotate(&events, now: now()) }
        if files.fileExists(atPath: periodic.current.path) { Self.rotate(&periodic, now: now()) }
    }

    public func append(_ record: DiagnosticsRecord) {
        queue.async { [self] in write(record) }
    }

    public func records() -> [DiagnosticsRecord] {
        onQueue {
            let present = Self.names(in: events)
            return Self.merge(read(events, present: present), read(periodic, present: present))
        }
    }

    /// 在写记录的队列上调时不等（等不到），排在后面的记录这一次就不保证写完。
    public func flush() {
        onQueue {}
    }

    /// 上一次运行的：打开时挪成 `.previous` 的那一份。这一次写满上限又挪过一回的话，那一份已经是这一次的
    /// 前半段了——所以要在刚打开时读（`DiagnosticsRecorder.launched` 就是那时读的）。
    public func previousRunRecords() -> [DiagnosticsRecord] {
        onQueue { Self.read(events.previous) }
    }

    /// 两路的每一份文件都删掉。在写记录的队列上做：先排着的写完才轮到它，它之后的写进新的文件。
    public func removeAll() {
        onQueue {
            let files = FileManager.default
            for url in Self.files(of: events) + Self.files(of: periodic) { try? files.removeItem(at: url) }
            // 记着的大小归零、留着的解码结果放掉：不这样做外面也看不出差别（下一次写至多空挪一格，留着的那几份
            // 认得出文件没了），做了是让这几样和磁盘上的对得上。
            events.size = 0
            periodic.size = 0
            settled.removeAllObjects()
        }
    }

    private static func files(of stream: Stream) -> [URL] {
        [stream.current, stream.previous] + stream.older
    }

    /// 在写记录的队列上同步做一件事；已经在这条队列上就直接做。
    private func onQueue<T>(_ body: () -> T) -> T {
        DispatchQueue.getSpecific(key: queueMark) == true ? body() : queue.sync(execute: body)
    }

    /// 用例用：到写记录的队列上去做一件事。
    func performOnWritingQueue(_ body: @escaping @Sendable () -> Void) {
        queue.async(execute: body)
    }

    private func write(_ record: DiagnosticsRecord) {
        guard
            var line = try? DiagnosticsCoding.encodeLine(record.sanitizingFreeText(limit: Self.freeTextLimit))
        else {
            return
        }
        line.append(0x0A)
        let moved =
            record.kind == .throughput
            ? Self.write(line, to: &periodic, now: now) : Self.write(line, to: &events, now: now)
        // 各份往前挪了一格：留着的那些对的已经不是原来的文件了（它们自己也认得出来，这里只是早点放掉）。
        if moved { settled.removeAllObjects() }
    }

    /// 写一行。返回这一下有没有把各份往前挪一格（写满上限了）。
    private static func write(_ line: Data, to stream: inout Stream, now: () -> Date) -> Bool {
        var moved = false
        if stream.size > 0, stream.size + line.count > stream.maxBytes {
            rotate(&stream, now: now())
            moved = true
        }
        if let handle = try? FileHandle(forWritingTo: stream.current) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        } else {
            #if os(iOS)
            try? line.write(to: stream.current, options: .completeFileProtectionUntilFirstUserAuthentication)
            #else
            try? line.write(to: stream.current)
            #endif
        }
        stream.size += line.count
        return moved
    }

    /// 这一份挪成「上一份」，原来的各份依次往前挪一格（排到头的那一份丢掉），然后照 `Retention` 把太早的丢掉。
    private static func rotate(_ stream: inout Stream, now: Date) {
        let files = FileManager.default
        let kept = [stream.previous] + stream.older
        let present = names(in: stream)
        if let oldest = kept.last { try? files.removeItem(at: oldest) }
        // 编号留得很多、平常大半是空的：只挪在的那几份。中间缺了一份（上一回挪到一半进程没了）就让它缺着，
        // 各份的先后不变。
        for index in stride(from: kept.count - 1, to: 0, by: -1)
        where present.contains(kept[index - 1].lastPathComponent) {
            try? files.moveItem(at: kept[index - 1], to: kept[index])
        }
        try? files.moveItem(at: stream.current, to: stream.previous)
        stream.size = 0
        prune(stream, now: now)
    }

    /// 这一路所在的目录里现在有哪些文件名。读、挪、清理都先看它，不挨个编号去问文件系统。
    private static func names(in stream: Stream) -> Set<String> {
        let directory = stream.current.deletingLastPathComponent()
        return Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
    }

    /// 「上一份」之后从新到旧数：连前面的合起来超了 `bytes`、或者最后一次写入早过 `age` 的那一份，从它起都删。
    /// 「上一份」自己不删。
    private static func prune(_ stream: Stream, now: Date) {
        let files = FileManager.default
        func attributes(_ url: URL) -> (size: Int, modified: Date?)? {
            guard let found = try? files.attributesOfItem(atPath: url.path) else { return nil }
            return ((found[.size] as? NSNumber)?.intValue ?? 0, found[.modificationDate] as? Date)
        }
        var total = attributes(stream.previous)?.size ?? 0
        var dropping = false
        let present = names(in: stream)
        // 中间缺一份的（不在的编号）跳过去接着数：它后面更早的照样受大小和时间管。
        for url in stream.older where present.contains(url.lastPathComponent) {
            guard let file = attributes(url) else { continue }
            total += file.size
            let stale = file.modified.map { now.timeIntervalSince($0) > stream.retention.age } ?? false
            if total > stream.retention.bytes || stale { dropping = true }
            if dropping { try? files.removeItem(at: url) }
        }
    }

    /// 留着的每一份，从早到晚。写完不再变的那几份读留着的，这一次还在写的那一份照读。
    private func read(_ stream: Stream, present: Set<String>) -> [DiagnosticsRecord] {
        var records: [DiagnosticsRecord] = []
        for url in stream.older.reversed() where present.contains(url.lastPathComponent) {
            records += readSettled(url)
        }
        records += readSettled(stream.previous)
        filesDecoded += 1
        return records + Self.read(stream.current)
    }

    /// 一份写完不再变的文件：解过、而且还是那一份，就用留着的。
    private func readSettled(_ url: URL) -> [DiagnosticsRecord] {
        let key = url as NSURL
        guard let identity = FileIdentity(of: url) else {
            settled.removeObject(forKey: key)
            return []
        }
        if let kept = settled.object(forKey: key), kept.identity == identity { return kept.records }
        filesDecoded += 1
        let records = Self.read(url)
        settled.setObject(
            SettledFile(identity: identity, records: records), forKey: key,
            cost: Int(clamping: identity.size))
        return records
    }

    private static func read(_ url: URL) -> [DiagnosticsRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return data.split(separator: 0x0A).compactMap { try? DiagnosticsCoding.decodeLine(Data($0)) }
    }

    /// 两路各自按时间排好，合成一路。同一时刻汇总在前：它是阶段变化或结束之前的那一段。
    private static func merge(_ events: [DiagnosticsRecord], _ periodic: [DiagnosticsRecord])
        -> [DiagnosticsRecord]
    {
        var merged: [DiagnosticsRecord] = []
        merged.reserveCapacity(events.count + periodic.count)
        var next = (events: 0, periodic: 0)
        while next.events < events.count || next.periodic < periodic.count {
            if next.periodic < periodic.count,
                next.events == events.count || periodic[next.periodic].time <= events[next.events].time
            {
                merged.append(periodic[next.periodic])
                next.periodic += 1
            } else {
                merged.append(events[next.events])
                next.events += 1
            }
        }
        return merged
    }

    private static func excludeFromBackup(_ directory: URL) {
        #if os(iOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try? url.setResourceValues(values)
        #endif
    }
}

extension DiagnosticsRecord {
    /// 落盘前的自由文本：系统给的错误描述、「记一笔」的值、查找问题的说明、车机报来的名字。先去敏
    /// （`ErrorDigest.redacting`：PEM、`pin=` 一类的值、成串的不透明数据、控制字符，换行并成一行），再截到
    /// `limit` 个字符（截掉的换成末尾的「…」）。往诊断里写的地方大多已经在源头去过敏，这里是兜底：
    /// 源头漏了的，也进不了文件、进不了导出。
    func sanitizingFreeText(limit: Int) -> DiagnosticsRecord {
        func cutText(_ text: String) -> String {
            let redacted = ErrorDigest.redacting(text)
            return redacted.count > limit ? String(redacted.prefix(limit - 1)) + "…" : redacted
        }
        func cutFailure(_ failure: Failure?) -> Failure? {
            failure.map { Failure(stage: $0.stage, reason: $0.reason, detail: cutText($0.detail)) }
        }
        func cutPeer(_ peer: Peer) -> Peer {
            // 设备的编号不留原文，换成短摘要（记录器写的时候已经换过；这里管别处写的和旧文件里的）。
            // 标识是 `主机:端口`：手动连接时那就是用户填的地址，名字也是同一串——不在局域网里的不留原文。
            // 另起的名字里嵌着地址的（`车机（地址）`）照同一个规矩办。
            let name =
                peer.name == peer.id
                ? Self.notedPeerAddress(peer.name) : Self.hidingOutsideAddresses(in: peer.name)
            return Peer(
                sink: peer.sink, id: Self.notedPeerAddress(peer.id), name: cutText(name),
                identity: peer.identity.map(IdentityDigest.of), lastUsed: peer.lastUsed)
        }
        var record = self
        record.receivers = receivers?.map(cutPeer)
        record.addresses = addresses?.map { cutText(Self.notedLocalAddress($0)) }
        record.issues = issues?.mapValues(cutText)
        if let session { record.session?.peer = cutPeer(session.peer) }
        if let phase { record.phase?.cause = cutFailure(phase.cause) }
        if let ending {
            record.ending?.peer = cutPeer(ending.peer)
            record.ending?.failure = cutFailure(ending.failure)
        }
        if let note {
            // 名字和值分开存：值单独去敏时看不到名字，所以名字是口令一类的，值整个不要。
            // `peer` 这一项记的是接收端的标识，和上面 `cutPeer` 一样看它是不是局域网外的地址。
            record.note?.fields = note.fields.map { field in
                if ErrorDigest.isSecretKey(field.name) {
                    return Note.Field(name: field.name, value: ErrorDigest.redacted)
                }
                let value =
                    field.name == Self.peerFieldName ? Self.notedPeerAddress(field.value) : field.value
                return Note.Field(name: field.name, value: cutText(value))
            }
        }
        return record
    }

    /// 「记一笔」里记接收端标识的那一项叫什么（`cast.start`、亿连的邀请和发现那几笔都用这个名字）。
    static let peerFieldName = "peer"

    /// 接收端的标识写进诊断的样子。标识多半是 `主机:端口`；手动连接时那个主机是用户自己填的，可能是公网地址、
    /// 自己的域名——跟着导出的诊断流出去就是泄露。和被拒来源的口径一样（`PeerAdmissionGate.noted`）：
    /// - 局域网里才有的地址（私有、链路本地、回环）原样留着：排查要看得到；
    /// - 别的地址（公网、运营商内网、别的 IPv6）和带点的名字（域名、`名字.local`）写成 `<non-lan>`，后面的端口号留着
    ///   （冒号后面不是端口号的，连那一截一起不要）；
    /// - 不是地址、后面跟着端口号的名字（`某台电脑的名字:10930`）也写成 `<non-lan>:端口`：手动连接的标识就是
    ///   「填的主机:端口号」，电脑的名字里常带着人名；
    /// - 不带端口号的单个词不动：我们自己固定的标识（`bluetooth`、`browser-receiver`、`carlife:auto`）是这个样子，
    ///   都不带端口号。
    ///
    /// 已经写成 `<non-lan>:端口` 的再过一遍不变。
    static func notedPeerAddress(_ text: String) -> String {
        /// 主机那一段该写成什么；不用动的返回 nil。`hidingNames`：不是地址的名字，不带点的也不留。
        func noted(host: String, hidingNames: Bool) -> String? {
            let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            let parts = bare.split(separator: ".", omittingEmptySubsequences: false)
            let isIPv4 = parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }
            if isIPv4 || bare.contains(":") {
                return PeerAdmissionGate.noted(bare) == Self.nonLAN ? Self.nonLAN : nil
            }
            return bare.contains(".") || hidingNames ? Self.nonLAN : nil
        }
        func isPort(_ text: Substring) -> Bool {
            (1...5).contains(text.count) && text.allSatisfy(\.isASCIIDigit)
        }
        // 方括号里是主机（IPv6 的写法），后面要么没有、要么是 `:端口`；方括号后面直接跟着别的东西的认不出来。
        // 方括号里不是地址的名字，带不带端口都不留：我们自己固定的标识没有带方括号的。
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            let rest = text[text.index(after: close)...]
            guard rest.isEmpty || rest.hasPrefix(":") else { return Self.nonLAN }
            let port = rest.dropFirst()
            guard let hidden = noted(host: String(text[...close]), hidingNames: true) else { return text }
            return isPort(port) ? "\(hidden):\(port)" : hidden
        }
        let colons = text.reduce(0) { $1 == ":" ? $0 + 1 : $0 }
        // 没有端口：一个地址，或者一个名字。冒号不止一个的是没带端口的 IPv6（别的认不出来的一概不留）。
        if colons != 1 { return noted(host: text, hidingNames: false) ?? text }
        guard let colon = text.lastIndex(of: ":") else { return text }
        let port = text[text.index(after: colon)...]
        let host = String(text[..<colon])
        // 冒号后面是端口号才留着；是别的东西（路径、说不清的一截）就连它一起不要。
        guard !host.isEmpty, let hidden = noted(host: host, hidingNames: isPort(port)) else { return text }
        return isPort(port) ? "\(hidden):\(port)" : hidden
    }

    private static let nonLAN = "<non-lan>"

    /// 接收端另起的名字里嵌着的地址（`车机（203.0.113.7）`）照标识的规矩办：局域网里才有的地址留着，别的写成
    /// `<non-lan>`。只认点分十进制的 IPv4 地址——我们自己起的名字里嵌的只有这一种。正好四段、每段一到三位数字
    /// 的版本号（`1.2.3.4`）也会被当成地址换掉：宁可多遮。
    static func hidingOutsideAddresses(in name: String) -> String {
        var result = ""
        var run = ""
        func flush() {
            // 一串数字和点：掐掉两头的点（句子末尾的句点），中间正好四段、每段一到三位数字的才是地址。
            let core = run.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let groups = core.split(separator: ".", omittingEmptySubsequences: false)
            let isAddress = groups.count == 4 && groups.allSatisfy { (1...3).contains($0.count) }
            if isAddress, PeerAdmissionGate.noted(core) == nonLAN {
                result += run.replacingOccurrences(of: core, with: nonLAN)
            } else {
                result += run
            }
            run = ""
        }
        for character in name {
            if character.isASCIIDigit || character == "." {
                run.append(character)
            } else {
                flush()
                result.append(character)
            }
        }
        flush()
        return result
    }

    /// 本机地址的一行（`地址 网卡名`）写进诊断的样子。记录器写的时候已经把蜂窝、VPN、公网的地址换成类别了
    /// （`LocalAddress.diagnosticText`）；这里是兜底，管别处写的和旧文件里的：照同一个规矩再判一次——地址不该
    /// 写出来的（蜂窝或隧道网卡上的、不在私有地址段里的、认不出是 IPv4 地址的），换成 `<类别> 网卡名`。
    /// 该留的原样不动；已经是类别的（`<cellular> pdp_ip0`）再判一次还是它自己。
    static func notedLocalAddress(_ row: String) -> String {
        let parts = row.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        let name = parts.count > 1 ? String(parts[1]) : ""
        let address = LocalAddress(interfaceName: name, address: String(parts.first ?? ""), prefixLength: 0)
        if address.addressMayBeWritten { return row }
        return name.isEmpty ? "<\(address.kind.rawValue)>" : address.categoryText
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
}

/// 落盘的发送速率：每秒交一个读数，攒满 10 秒记一条汇总；界面照旧每秒刷新。每秒一条的话，
/// 几个小时的行程就会把开头的连接记录挤出文件上限。
struct ThroughputSummary {
    static let window: TimeInterval = 10

    private var started: Date?
    private var samples = 0
    private var fpsTotal = 0.0
    private var bpsTotal = 0.0
    private var minFps = Double.infinity
    private var last: ThroughputMeter.Reading?

    /// 加一个读数。它已经落在这一段之外时，先交出这一段的汇总，它算下一段的第一个。
    mutating func add(_ reading: ThroughputMeter.Reading, at time: Date) -> DiagnosticsRecord.Throughput? {
        var closed: DiagnosticsRecord.Throughput?
        if let started, time.timeIntervalSince(started) >= Self.window { closed = flush() }
        if started == nil { started = time }
        samples += 1
        fpsTotal += reading.framesPerSecond
        bpsTotal += reading.bitsPerSecond
        minFps = min(minFps, reading.framesPerSecond)
        last = reading
        return closed
    }

    /// 交出还没攒满的这一段（阶段变了、投屏结束、App 退到后台时）；没有读数时为 nil。
    mutating func flush() -> DiagnosticsRecord.Throughput? {
        defer { self = ThroughputSummary() }
        guard let last, samples > 0 else { return nil }
        let count = Double(samples)
        return DiagnosticsRecord.Throughput(
            fps: (fpsTotal / count * 10).rounded() / 10, bps: (bpsTotal / count).rounded(),
            frames: last.totalFrames,
            keyframes: last.totalKeyframes, minFps: minFps, samples: samples)
    }
}

/// 插件与编排器「记一笔」（`DiagnosticNotes`）的落脚处：每一笔存成一条 `note` 记录，和快照的记录在同一份存储里，
/// 导出时按时间排在一起。组合根把它交给 `RuntimeEnv(notes:)`。在哪个线程上调都行，立刻返回。
///
/// 同一主题**一次投屏里**最多记 `perTopicLimit` 笔，再来时补一笔 `diagnostics.topicLimit` 说明后面的不再记：车机周期性
/// 报文触发的「记一笔」应当一条会话只记一次或只计数，万一没做到，也不能把连接记录挤出文件上限。
///
/// 每开始一次投屏（控制器记 `cast.start` 的那一刻）各主题从头数。原来是整次运行合起来数：一次运行里投好几遍时，
/// 每一遍都要记十来笔的主题（车载界面每条配件消息一笔、控制口每个请求一笔）投到第五六遍额度就用完了，后面几遍
/// 的这些记录整个缺掉——正是真机上「多点几遍」时要看的东西。还没开始过投屏时记的（启动时的那些）自成一段。
/// 一次投屏里断线重连很多回的情形没有另算：那一段里各主题还是合起来最多 `perTopicLimit` 笔。
///
/// 这个数是兜底，要比各处自己定的额度宽：车载界面的控制口每条连接自己最多记 96 笔请求（头 48 条逐条记，
/// 之后没正常答的再 48 条，`ControlJournal`），原来这里是 50，源头留给「没正常答的」那 48 笔几乎一笔都落不下来，
/// 同一遍里手机断了又连回来时第二条连接的握手也记不全。200 够两条连接各记满。一个主题记满是 200 笔、
/// 几十 KB，离文件的上限还远。
public final class DiagnosticsNotebook: DiagnosticNotes, @unchecked Sendable {
    public static let perTopicLimit = 200
    /// 控制器在每一次投屏开始时记的那一笔的主题（`CastController.run`）。
    static let castStartTopic = "cast.start"

    private let store: any DiagnosticsStore
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    public init(store: any DiagnosticsStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    public func record(_ note: DiagnosticNote) {
        let count = lock.withLock { () -> Int in
            if note.topic == Self.castStartTopic { counts.removeAll() }
            counts[note.topic, default: 0] += 1
            return counts[note.topic, default: 0]
        }
        if count <= Self.perTopicLimit {
            var record = DiagnosticsRecord(time: now(), process: .app, kind: .note)
            record.note = DiagnosticsRecord.Note(note)
            store.append(record)
            return
        }
        guard count == Self.perTopicLimit + 1 else { return }
        var limit = DiagnosticsRecord(time: now(), process: .app, kind: .note)
        limit.note = DiagnosticsRecord.Note(
            topic: "diagnostics.topicLimit",
            fields: [
                .init(name: "topic", value: note.topic), .init(name: "limit", value: "\(Self.perTopicLimit)"),
            ])
        store.append(limit)
    }
}

/// 把快照流变成诊断记录：和上一份快照比，变了什么记什么；出画面之后的发送速率 10 秒记一条汇总。
///
/// 快照只留最新一份，快速结束的投屏可能一份会话快照都没见过：那样只记它的结束（`lastEnding` 里有接收端）。
public final class DiagnosticsRecorder {
    private let store: any DiagnosticsStore
    private let now: () -> Date
    private var receivers: [DiagnosticsRecord.Peer] = []
    private var issues: [String: String] = [:]
    private var addresses: [String]?
    private var settings: DiagnosticsRecord.Settings?
    private var source: String??
    private var session: DiagnosticsRecord.Session?
    private var phase: DiagnosticsRecord.Phase?
    private var ending: SessionEnding?
    private var summary = ThroughputSummary()

    public init(store: any DiagnosticsStore, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.now = now
    }

    /// 这次启动。上一次运行要是在投屏进行中没了下文（闪退、被系统收掉、被划掉），紧跟着记一笔
    /// `app.previous_exit`（见 `UnfinishedCast`）。启动时就调：这一次的记录写满上限之后，存储里就没有上一次的了。
    public func launched(_ info: DiagnosticsInfo) {
        let unfinished = UnfinishedCast.find(in: store.previousRunRecords())
        append(.launched) { $0.info = info }
        if let unfinished { append(.note) { $0.note = unfinished.note } }
    }

    /// 用户清空了记录（存储已经删空）。补一条启动记录（版本、机型——之后导出的文件还认得出是哪一版写的）
    /// 和一笔 `diagnostics.cleared`：读记录的人看得出前面是用户清的，不是丢了。记着的「上一份快照」全部忘掉，
    /// 下一份快照来时车机清单、本机地址、设置、内容源都重新各记一条。启动时各记一次的那几笔（配件证书、
    /// 解码器、调试参数）这里补不出来，要到下一次启动才再有。
    ///
    /// 正投着的时候不该叫它（界面那一头不让清）：这一遍开头的记录没了，剩下半截谁也读不了。
    public func cleared(_ info: DiagnosticsInfo) {
        receivers = []
        issues = [:]
        addresses = nil
        settings = nil
        source = nil
        session = nil
        phase = nil
        // 上一次投屏是怎么结束的（`ending`）不忘：快照里一直带着它，忘了的话下一份快照来时会把清掉的那一遍的
        // 「会话结束」又记一条（Mac 上视图模型那一层的用例查出来的）。
        summary = ThroughputSummary()
        append(.launched) { $0.info = info }
        append(.note) { $0.note = DiagnosticsRecord.Note(topic: Self.clearedTopic, fields: []) }
    }

    /// 用户清空记录之后记的那一笔。
    public static let clearedTopic = "diagnostics.cleared"

    public func lifecycle(foreground: Bool) {
        if !foreground { flushThroughput() }
        append(foreground ? .foreground : .background) { _ in }
    }

    /// 启动时场景不活动：记一条，免得这一段在记录里什么都没有。
    public func launchedInactive() {
        append(.inactive) { _ in }
    }

    public func record(_ snapshot: CastSnapshot) {
        let rows = snapshot.receivers.rows.map { Self.peer($0.peer, lastUsed: $0.isLastUsed) }
        if rows != receivers {
            receivers = rows
            append(.receivers) { $0.receivers = rows }
        }
        let found = Dictionary(
            uniqueKeysWithValues: snapshot.receivers.issues.map { ($0.key.raw, Self.issue($0.value)) })
        if found != issues {
            issues = found
            append(.issues) { $0.issues = found }
        }
        let local = snapshot.localAddresses.map(\.diagnosticText)
        if local != addresses {
            addresses = local
            append(.addresses) { $0.addresses = local }
        }
        let current = Self.settings(snapshot.settings, receiverProtocol: snapshot.selectedReceiverProtocol)
        if current != settings {
            settings = current
            append(.settings) { $0.settings = current }
        }
        let selected = snapshot.selectedSource?.raw
        if source != .some(selected) {
            source = .some(selected)
            append(.source) { $0.source = selected }
        }
        recordSession(snapshot)
    }

    /// 出画面之后每秒交一次读数；落盘的是 10 秒一条的汇总（`ThroughputSummary`）。
    public func recordThroughput(_ reading: ThroughputMeter.Reading) {
        if let closed = summary.add(reading, at: now()) { append(.throughput) { $0.throughput = closed } }
    }

    private func flushThroughput() {
        if let rest = summary.flush() { append(.throughput) { $0.throughput = rest } }
    }

    private func recordSession(_ snapshot: CastSnapshot) {
        let started = snapshot.session.map {
            DiagnosticsRecord.Session(
                peer: Self.peer($0.peer), source: $0.source.raw, launch: Self.launchInApp)
        }
        if let previous = session, started != previous {
            flushThroughput()
            // 这一次结束了（或换成了另一次）：结束记录要么在 lastEnding 里，要么是撤回（排着队还没开始就停的）。
            if let ending = snapshot.lastEnding, ending != self.ending {
                recordEnding(ending)
            } else if started == nil {
                let withdrawn = DiagnosticsRecord.Ending(
                    peer: previous.peer, source: previous.source, cause: "withdrawn", failure: nil)
                append(.sessionEnded) { $0.ending = withdrawn }
            }
            session = nil
            phase = nil
        }
        if session == nil, let ending = snapshot.lastEnding, ending != self.ending {
            recordEnding(ending)
        }
        ending = snapshot.lastEnding
        guard let started, let live = snapshot.session else { return }
        if session == nil {
            session = started
            append(.sessionStarted) { $0.session = started }
        }
        var now = Self.phase(live.phase, reconnects: live.reconnects)
        now.audio = Self.audio(live.audio)
        now.presence = Self.presence(live.presence)
        now.activity = Self.activity(live.sourceActivity)
        if now != phase {
            flushThroughput()
            phase = now
            append(.phase) { $0.phase = now }
        }
    }

    private func recordEnding(_ ending: SessionEnding) {
        flushThroughput()
        let entry = DiagnosticsRecord.Ending(
            peer: Self.peer(ending.peer), source: ending.source.raw, cause: Self.cause(ending.cause),
            failure: ending.failure.map(Self.failure))
        append(.sessionEnded) { $0.ending = entry }
        self.ending = ending
    }

    private func append(_ kind: DiagnosticsRecord.Kind, _ fill: (inout DiagnosticsRecord) -> Void) {
        var record = DiagnosticsRecord(time: now(), process: .app, kind: kind)
        fill(&record)
        store.append(record)
    }

    // MARK: 快照 → 记录里的写法

    static func peer(_ peer: DiscoveredPeer, lastUsed: Bool? = nil) -> DiagnosticsRecord.Peer {
        DiagnosticsRecord.Peer(
            sink: peer.sinkID.raw, id: peer.id, name: peer.name,
            identity: peer.identity.map(IdentityDigest.of), lastUsed: lastUsed)
    }

    static func failure(_ failure: CastFailure) -> DiagnosticsRecord.Failure {
        DiagnosticsRecord.Failure(
            stage: "\(failure.stage)", reason: "\(failure.reason)", detail: failure.detail)
    }

    static func phase(_ phase: SessionPhase, reconnects: Int) -> DiagnosticsRecord.Phase {
        var entry = DiagnosticsRecord.Phase(name: "", reconnects: reconnects)
        switch phase {
        case .connecting: entry.name = "connecting"
        case .starting(let format):
            entry.name = "starting"
            entry.format = Self.format(format)
        case .streaming(let format):
            entry.name = "streaming"
            entry.format = Self.format(format)
        case .reconnecting(let attempt, let cause):
            entry.name = "reconnecting"
            entry.attempt = attempt
            entry.cause = Self.failure(cause)
        case .waitingForLink: entry.name = "waitingForLink"
        }
        return entry
    }

    static func audio(_ audio: SessionAudio) -> String {
        switch audio {
        case .playing: return "playing"
        case .idle: return "idle"
        case .displaced: return "displaced"
        case .off(.sourceHasNone): return "off:sourceHasNone"
        case .off(.receiverTakesNone): return "off:receiverTakesNone"
        case .off(.leftToPhone): return "off:leftToPhone"
        case .off(.phoneSendsNone): return "off:phoneSendsNone"
        }
    }

    static func presence(_ presence: SinkPresence) -> String? {
        switch presence {
        case .presenting: return nil
        case .away: return "away"
        case .recovering: return "recovering"
        }
    }

    /// 和界面的先后一样：请手机连回来的说法压过重新连 Wi‑Fi / 切换 Wi‑Fi 的（`CastPresentation.status(of:)`）。
    static func activity(_ activity: SourceActivity) -> String? {
        if activity.isRecallingPhone { return "recallingPhone" }
        if activity.isSwitchingWiFi { return "switchingWiFi" }
        if activity.isReconnectingWiFi { return "reconnectingWiFi" }
        return nil
    }

    static func format(_ format: NegotiatedFormat) -> String {
        "\(format.width)x\(format.height)@\(format.fps) \(format.videoCodec)\(format.hasAudio ? " +audio" : "")"
    }

    /// 记录里「怎么开始的」那一项。现在只有一种：点了就在 App 里开始。字段留着是因为它是导出文件格式的一部分。
    static let launchInApp = "inApp"

    static func cause(_ cause: SessionEnding.Cause) -> String {
        switch cause {
        case .stoppedInApp: return "stoppedInApp"
        case .sourceFinished: return "sourceFinished"
        case .receiverDidNotReturn: return "receiverDidNotReturn"
        case .receiverAskedToStop: return "receiverAskedToStop"
        case .failed: return "failed"
        }
    }

    static func issue(_ issue: DiscoveryIssue) -> String {
        switch issue {
        case .localNetworkPermissionDenied: return "localNetworkPermissionDenied"
        case .unavailable(let text): return "unavailable: \(text)"
        }
    }

    static func settings(_ settings: CastSettings, receiverProtocol: SinkID?) -> DiagnosticsRecord.Settings {
        DiagnosticsRecord.Settings(
            maxFrameRate: settings.maxFrameRate, resolution: settings.resolution.rawValue,
            preferredSource: settings.preferredSource, receiverProtocol: receiverProtocol?.raw,
            sendsAudio: settings.sendsAudio)
    }
}

/// 一个 App 里的诊断记录：记录器写这个进程的记录；导出时把这些存储合在一起。
public struct DiagnosticsSetup {
    public let recorder: DiagnosticsRecorder
    public let stores: [any DiagnosticsStore]
    public let info: DiagnosticsInfo

    public init(recorder: DiagnosticsRecorder, stores: [any DiagnosticsStore], info: DiagnosticsInfo) {
        self.recorder = recorder
        self.stores = stores
        self.info = info
    }
}

/// 导出的整个文件：设备与版本，加上各进程存着的记录（按时间排好）。
public struct DiagnosticsBundle: Codable, Equatable, Sendable {
    public var format = "castlink-diagnostics"
    public var version = 1
    public var exportedAt: Date
    public var info: DiagnosticsInfo
    public var records: [DiagnosticsRecord]

    /// 把几个存储的记录合在一起，按时间排（同一时刻保持各自原来的先后）。
    public init(exportedAt: Date, info: DiagnosticsInfo, stores: [any DiagnosticsStore]) {
        self.exportedAt = exportedAt
        self.info = info
        // 出口再去敏一遍：写文件的存储落盘时已经做过（做两遍结果不变），只在内存里的存储没有那一步。
        records = stores.flatMap { $0.records() }.enumerated()
            .sorted {
                $0.element.time != $1.element.time ? $0.element.time < $1.element.time : $0.offset < $1.offset
            }
            .map { $0.element.sanitizingFreeText(limit: FileDiagnosticsStore.freeTextLimit) }
    }

    /// 只带给定的这些记录（「导出本次记录」：一遍投屏连同它前后那一段）。记录已经按时间排好。
    public init(exportedAt: Date, info: DiagnosticsInfo, records: [DiagnosticsRecord]) {
        self.exportedAt = exportedAt
        self.info = info
        self.records = records.map { $0.sanitizingFreeText(limit: FileDiagnosticsStore.freeTextLimit) }
    }

    public func encoded() throws -> Data {
        try DiagnosticsCoding.encodeBundle(self)
    }

    /// 读回导出的文件。
    public static func decoded(from data: Data) throws -> DiagnosticsBundle {
        try DiagnosticsCoding.decodeBundle(data)
    }

    /// 导出文件的名字，按导出时刻（本地时间），如 castlink-diagnostics-20270115-061200.json。
    public static func fileName(at date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        func two(_ value: Int?) -> String { (value ?? 0) < 10 ? "0\(value ?? 0)" : "\(value ?? 0)" }
        let day = "\(c.year ?? 0)\(two(c.month))\(two(c.day))"
        return "castlink-diagnostics-\(day)-\(two(c.hour))\(two(c.minute))\(two(c.second)).json"
    }

    /// 只带一遍投屏的那一种文件的名字：导出时刻后面跟着那一遍开始的钟点（本地时间，到秒——一分钟里连点几遍的
    /// 不重名），如 castlink-diagnostics-20270115-085924-cast-080439.json。
    public static func fileName(at date: Date, castStartedAt started: Date, timeZone: TimeZone = .current)
        -> String
    {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.hour, .minute, .second], from: started)
        func two(_ value: Int?) -> String { (value ?? 0) < 10 ? "0\(value ?? 0)" : "\(value ?? 0)" }
        let whole = fileName(at: date, timeZone: timeZone)
        return String(whole.dropLast(".json".count))
            + "-cast-\(two(c.hour))\(two(c.minute))\(two(c.second)).json"
    }
}

/// 导出的诊断文件在盘上放哪、留到什么时候。
///
/// 导出是「合成一个文件、交给系统分享」：分享的那一会儿文件得留在盘上，分享完系统不告诉我们，所以没法用完就删。
/// 原来直接写在临时目录里、从此不管——系统迟早会清，别的 App 看不到，也不进备份；可用户点「清空诊断信息」时以为
/// 手机上的诊断都没了，导出过的那几份（里面有车机名称这些）却还在。现在：
/// - 都写进临时目录下自己的一个子目录；
/// - 「清空诊断信息」时把这个子目录整个删掉，连同以前的版本直接写在临时目录里的那几份（`removeAll`）；
/// - 每次导出时把以前导出的删掉（`location`），只留写下还不到 `keptFor`（一分钟）的：文件交给系统之后它几时读完
///   （或者拷走）原件我们不知道，同一次分享里它会不会叫我们合成两回、各读各的，真手机上也没看过——删早了这一次
///   分享就没东西，比多留一分钟糟。
public enum DiagnosticsExports {
    public static let directoryName = "DiagnosticsExports"
    /// 导出的文件至少留多久：写下过了这么久的，下一次导出时删掉。
    public static let keptFor: TimeInterval = 60

    public static func directory(in temporary: URL) -> URL {
        temporary.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// 这一次导出的文件写到哪。目录没有就建；以前导出的先删掉（写下还不到 `keptFor` 的留着）。
    public static func location(for name: String, in temporary: URL, now: Date = Date()) throws -> URL {
        let files = FileManager.default
        for url in exported(in: temporary) {
            guard let modified = (try? files.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                now.timeIntervalSince(modified) > keptFor
            else { continue }
            try? files.removeItem(at: url)
        }
        let directory = directory(in: temporary)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(name)
    }

    /// 导出过的都删掉（用户点了「清空诊断信息」）。返回删掉了几份。
    @discardableResult
    public static func removeAll(in temporary: URL) -> Int {
        let files = FileManager.default
        var removed = 0
        for url in exported(in: temporary) where (try? files.removeItem(at: url)) != nil { removed += 1 }
        try? files.removeItem(at: directory(in: temporary))
        return removed
    }

    /// 盘上现在有的导出文件：子目录里的，和以前的版本直接写在临时目录里的（只认我们自己起的那种名字的文件——
    /// `castlink-diagnostics-….json`，见 `DiagnosticsBundle.fileName`；目录和别的名字不碰）。
    static func exported(in temporary: URL) -> [URL] {
        let files = FileManager.default
        func ours(_ url: URL) -> Bool {
            var isDirectory: ObjCBool = false
            let name = url.lastPathComponent
            return name.hasPrefix("castlink-diagnostics-") && name.hasSuffix(".json")
                && files.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        let inside =
            (try? files.contentsOfDirectory(at: directory(in: temporary), includingPropertiesForKeys: nil))
            ?? []
        let beside = (try? files.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)) ?? []
        return (inside + beside).filter(ours).sorted { $0.path < $1.path }
    }
}

/// 记录与导出文件的编码：时刻写成带毫秒的 ISO 8601（UTC），字段按名字排好。
enum DiagnosticsCoding {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private let formatter: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()

        func string(from date: Date) -> String { lock.withLock { formatter.string(from: date) } }
        func date(from string: String) -> Date? { lock.withLock { formatter.date(from: string) } }
    }

    private static let clock = Clock()

    /// 记录里时刻的写法（和每条记录的 `time` 一样）。
    static func timeText(_ date: Date) -> String { clock.string(from: date) }

    private static func encoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting =
            pretty
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(clock.string(from: date))
        }
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = clock.date(from: text) else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: text))
            }
            return date
        }
        return decoder
    }

    static func encodeLine(_ record: DiagnosticsRecord) throws -> Data {
        try encoder(pretty: false).encode(record)
    }

    static func decodeLine(_ data: Data) throws -> DiagnosticsRecord {
        try decoder().decode(DiagnosticsRecord.self, from: data)
    }

    static func encodeBundle(_ bundle: DiagnosticsBundle) throws -> Data {
        try encoder(pretty: true).encode(bundle)
    }

    static func decodeBundle(_ data: Data) throws -> DiagnosticsBundle {
        try decoder().decode(DiagnosticsBundle.self, from: data)
    }
}
