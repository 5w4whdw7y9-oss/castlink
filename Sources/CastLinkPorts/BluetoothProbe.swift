import Foundation

/// 一次探测要问的几句话，和怎么读回答。协议的内核（亿连那一包）造好交给传输层；传输层不认命令号、不拼帧，
/// 只管连上、订通知、送块、收块、超时、断开。
public struct BluetoothProbeScript: Sendable {
    public struct Step: Sendable {
        /// 记录里的名字，比如 `0x30`。
        public var name: String
        /// 写这一步之前先等多久（订上通知之后先等片刻再发第一句）。
        public var waitsBefore: TimeSpan
        /// 这一步要写给车机的字节，按一次最多能写多少字节切好的块，依次写。
        public var chunks: @Sendable (_ maximumChunk: Int) -> [Data]
        /// 哪一条回答算是答了这一步。不给就是随便哪一条。
        public var answeredBy: (@Sendable (BluetoothProbeReply) -> Bool)?
        /// 这一步写完之后等回答等多久；不给照 `BluetoothProbeRun.Limits.replySeconds`。对方说「再问一遍」
        /// （`BluetoothProbeReply.asksAgain`）时每问一遍重新算。
        public var repliesWithin: TimeSpan?
        /// 对方说「再问一遍」之后隔多久再写。默认不隔；隔着的这一会儿到的字节只记不理。
        public var asksAgainAfter: TimeSpan
        /// 这一句连头一遍一共最多写几遍；写满了对方还说「再问一遍」，不再问，按「到点了」收场
        /// （`BluetoothProbeRun.Ending.timedOut`）。不给是不限（靠整件事的时限兜着）——**对着真车机的脚本要给**：
        /// 不隔、不限的话一来一回几十毫秒，30 秒就是几百遍同一句，车机那一头吃不吃得消没人验过。
        public var asksAtMost: Int?

        public init(
            name: String, waitsBefore: TimeSpan = .milliseconds(0),
            chunks: @escaping @Sendable (_ maximumChunk: Int) -> [Data],
            answeredBy: (@Sendable (BluetoothProbeReply) -> Bool)? = nil, repliesWithin: TimeSpan? = nil,
            asksAgainAfter: TimeSpan = .milliseconds(0), asksAtMost: Int? = nil
        ) {
            self.name = name
            self.waitsBefore = waitsBefore
            self.chunks = chunks
            self.answeredBy = answeredBy
            self.repliesWithin = repliesWithin
            self.asksAgainAfter = asksAgainAfter
            self.asksAtMost = asksAtMost
        }
    }

    public var steps: [Step]
    /// 每次探测新造一个：喂进车机推来的一块，吐出凑齐的回答。跨块重组在它里面。
    public var makeReader: @Sendable () -> any BluetoothProbeReader
    /// 那个服务下面发现了这些特征：写哪一个、订哪一个的通知。返回 nil 是「这种摆法我们不做」，通道当场收场，
    /// 一个字节都不写。不给的话通道自己挑（一个能订通知的、一个能写的）。
    public var channels: (@Sendable ([BluetoothServiceListing.Characteristic]) -> BluetoothLinkChannels?)?
    /// 整件事最多多久，**从蓝牙连上那一刻算**（通道报 `connected`；不报这一下的通道从 `opened` 算）。找服务、
    /// 订通知、等用户点配对都算在里面。不给照 `BluetoothProbeRun.Limits.totalSeconds`。
    public var wholeWithin: TimeSpan?
    /// 这一回只连哪一台（它的两样蓝牙记号）：给了的话通道只认对得上的那一台（`BluetoothCarMarks.matches`），别的
    /// 像车机的听到了也不连；到点没听到它，照「没听到车机」收场——只留一道退路：恰好听到一台像车机的、它又
    /// 不是另一台记着的车（`notThese`），照没点名时那样连它（`BluetoothNamedCar`）。不给是听到像车机的就连。
    /// 连接器在开通道前填（`BluetoothCarConnector.aim(at:notThese:)`），造脚本的那一头不用管。
    public var only: BluetoothCarMarks?
    /// 点了名的那一回才有用：别的记着的车机的记号——这几台不是它。点名的那一台没听到、要退到恰好听到的另一台
    /// 时（`BluetoothNamedCar.standIn`），这里面的不算数。
    public var notThese: [BluetoothCarMarks] = []
    /// 点了名的那一回才有用：点名的那一台没听到时许不许退（`BluetoothCarAim.mayStandIn`）。
    public var mayStandIn = true

    public init(
        steps: [Step], makeReader: @escaping @Sendable () -> any BluetoothProbeReader,
        channels: (@Sendable ([BluetoothServiceListing.Characteristic]) -> BluetoothLinkChannels?)? = nil,
        wholeWithin: TimeSpan? = nil
    ) {
        self.steps = steps
        self.makeReader = makeReader
        self.channels = channels
        self.wholeWithin = wholeWithin
    }
}

/// 一个服务下面用哪两个特征：往哪一个写、订哪一个的通知（可以是同一个）。写的是特征的标识。
public struct BluetoothLinkChannels: Sendable, Equatable {
    public var writes: String
    public var notifies: String

    public init(writes: String, notifies: String) {
        self.writes = writes
        self.notifies = notifies
    }
}

/// 读车机推来的块。只在一次探测自己的锁里用，不要求能跨线程。
public protocol BluetoothProbeReader: AnyObject {
    /// 喂进一块，返回这一块凑齐了的回答（0 条或多条）。
    func received(_ chunk: Data) -> [BluetoothProbeReply]
}

/// 车机的一条回答，只留查问题用得上的：哪条命令、什么状态、有哪些字段各多长、热点名称。**不带字段的值**——
/// 密码只有长度。
public struct BluetoothProbeReply: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public var name: String
        /// 值有多少字节。
        public var bytes: Int

        public init(_ name: String, bytes: Int) {
            self.name = name
            self.bytes = bytes
        }
    }

    /// 命令号，比如 `0x31`。
    public var command: String
    /// 回答里的状态（原样，或者认得的名字）；没有就是 nil。
    public var status: String?
    public var fields: [Field]
    /// 热点名称。
    public var networkName: String?
    /// 帧凑齐了但读不懂（校验不对、不是认得的结构）。
    public var malformed: Bool
    /// 读了这一条，后面的不用问了（比如车机说它不支持）：剩下的步骤不发，直接断开。
    public var stops: Bool
    /// 这一条不是最后的回答，对方还在办：**同一句马上再问一遍**（亿连的车机收到「请建网」先答一条「在办」，
    /// 要再问才给结果）。问几遍没有上限，靠整件事的时限兜着。
    public var asksAgain: Bool
    /// 这一条是「要到了」（车机给了要手机去连的热点，或者说网已经通了）：照它问完之后，**这条蓝牙连接留着，
    /// 不退订、不断开**（`BluetoothProbeRun` 收场时的「留着」）。每断一次，车机那头都要重新广播、重加一遍
    /// 服务；留着就少一回。别的回答、没问完就收场的，照旧断。
    public var keepsLink: Bool

    public init(
        command: String, status: String? = nil, fields: [Field] = [], networkName: String? = nil,
        malformed: Bool = false, stops: Bool = false, asksAgain: Bool = false, keepsLink: Bool = false
    ) {
        self.command = command
        self.status = status
        self.fields = fields
        self.networkName = networkName
        self.malformed = malformed
        self.stops = stops
        self.asksAgain = asksAgain
        self.keepsLink = keepsLink
    }
}

/// 和像车机的那一台之间的一条低功耗蓝牙通道，手机这一头（中心端）。连上、订好通知之后只做两件事：送块、收块。
public protocol BluetoothCarLink: AnyObject, Sendable {
    /// 写一块（不超过 `opened` 时报的那个数）。交出去了（带应答的是对方应了）叫 `done(true)`；没写成叫 `done(false)`。
    /// 一次只写一块：上一块的 `done` 来了再写下一块。
    func write(_ chunk: Data, done: @escaping @Sendable (Bool) -> Void)
    /// 断开。之后不再有事件。
    func close()
    /// 这条连接从现在起留着（要到了热点之后）：通道那一层自己兜底的时限不再管它，直到有人叫 `close()`、或者
    /// 对方先断。之后收到的块照旧报上来。
    func keep()
}

extension BluetoothCarLink {
    public func keep() {}
}

/// 通道走到哪一步了。
/// 连上的那一台的两样记号，都是摘要：它广播里的厂商数据（加过盐的，`BluetoothSurveyLog.isSaltedDigest`）、系统
/// 给这台设备的标识（`BluetoothSurveyLog.isDeviceDigest`）。只为前后几趟比「一样不一样」；原文不出通道那一层。
public struct BluetoothCarMarks: Sendable, Equatable, Codable {
    public var advertisement: String?
    public var device: String?

    public init(advertisement: String? = nil, device: String? = nil) {
        self.advertisement = advertisement
        self.device = device
    }

    /// 两样里至少有一样：拿它点得了名。
    public var namesACar: Bool { device != nil || advertisement != nil }

    /// 蓝牙里的这一台是不是这份记号说的那一台：设备的摘要对得上，或者广播里那一串的摘要对得上。哪一样空着的
    /// 那一样不算对上。
    public func matches(device: String?, advertisement: String?) -> Bool {
        if let mine = self.device, mine == device { return true }
        if let mine = self.advertisement, mine == advertisement { return true }
        return false
    }
}

public enum BluetoothCarLinkEvent: Sendable, Equatable {
    /// 听到像车机的那一台了，开始连。从这一刻起才碰到车机。
    case connecting
    /// 连上的这一台的两样记号（见 `BluetoothCarMarks`）。可以不报；报就在 `connected` 前面。
    case identified(BluetoothCarMarks)
    /// 蓝牙连上了（还没找服务、没订通知）。探测整件事的时限从这一刻算。可以不报。
    case connected
    /// 连上了，服务和两个特征找到了，通知订上了。一次最多能写这么多字节。
    case opened(maximumChunk: Int)
    /// 车机推来一块。
    case received(Data)
    /// 蓝牙连上了、这一台确实是车机，可通道没建成（`BluetoothCarLinkEnding.leavesTheConnectionUp` 的那几种：这种
    /// 摆法不做、通知订不上、对面要求先配对）。**蓝牙连接还在**，由拿着通道的那一方来断（`close()`）——「连上之后
    /// 至少保持多久」是它管的（`BluetoothProbeRun.Limits.holdsAtLeast`），通道自己当场断的话那一条就漏了这几种。
    /// 之后至多再有一条 `closed`：连接留着的这一段里对方先断了（拿着通道的那一方就
    /// 不用再等、不用去断了）。
    case failed(BluetoothCarLinkEnding)
    /// 完了，蓝牙连接已经没有了，之后不再有事件。
    case closed(BluetoothCarLinkEnding)
}

/// 通道是怎么完的。
public enum BluetoothCarLinkEnding: String, Sendable, Equatable {
    /// 听了一段，没有像车机的。
    case noCar
    /// 蓝牙关着、没许可、这台设备没有。
    case unavailable
    case connectFailed
    case connectTimedOut
    /// 连上了，没有要的那个服务，或者它下面没有一个能订通知、一个能写的特征。
    case serviceMissing
    /// 连上了，服务也在，但它下面的特征凑不成脚本认得的任何一种摆法（脚本说的）。
    case unsupported
    case subscribeFailed
    /// 对面要求先配对（或者配对没成）：订通知、写、连接被拒，系统给的错误是「要认证 / 要加密」那几种
    /// （`BluetoothSurveyLog.asksForPairing`）。当场收场，不换下一台、不重试。
    case pairingRequired
    /// 连上了，找服务、找特征、订通知没在时限里做完。
    case setupTimedOut
    /// 对方先断的。
    case peerClosed
    /// 我们自己断的。
    case closed

    /// 蓝牙连上之后没成的这一种，连接是不是留给拿着通道的那一方来断（通道报 `failed`，不报 `closed`）。是的三种
    /// 都是「连上的确实是车机、通道没建成」；没有那个服务的（不是车机）、对方先断的、到点的照旧由通道自己断。
    public var leavesTheConnectionUp: Bool {
        switch self {
        case .unsupported, .subscribeFailed, .pairingRequired: return true
        case .noCar, .unavailable, .connectFailed, .connectTimedOut, .serviceMissing, .setupTimedOut,
            .peerClosed, .closed:
            return false
        }
    }
}

/// 照一份脚本对着车机问一遍，把回答记进诊断（`ble.probe`）。平台无关：通道的事件喂进来，要写的块交给通道。
///
/// 做法：通道开了之后，每一步（先等这一步要等的那一会儿）把块依次写完，等到一条算数的回答（或者到点）再走
/// 下一步；全部走完、哪一步等不到回答、哪一条回答说不用往下问了、对方断了、总时限到了、收的太多、被叫停
/// （要开投了），任何一样就断开收场。收场只有一次。还没开始写的时候到的字节（车机特征上残留的半帧、它自己
/// 推来的）只记不理；读不懂的回答不当场收场。
///
/// **「再问一遍」**（`BluetoothProbeReply.asksAgain`）：答这一步的那一条说对方还在办，同一句当场再写一遍、
/// 不等、不数次数（没有次数上限、没有间隔，只靠整件事的时限兜着）。
/// 一来一回自己就是节拍：上一遍写完、等到了「在办」才写下一遍；正写着的时候到的「在办」只记一下，写完再问。
/// 到整件事的时限还在问，照 `timedOut` 收场——只断开，不另发什么。
///
/// 记什么：每一步发了几块几字节；每条回答的命令、状态、各字段的名字和长度、热点名称；怎么收的场。
/// **字段的值不记**（密码只有长度）；名字、状态只留字母数字，热点名称去掉控制字符、最长 32 字节。
/// 再问的那几遍不逐遍记：头一遍的 `sent` 和头一条「在办」照常记，后面一模一样的不记，这一步了结时补一笔
/// `state=asked times=<一共问了几遍> pending=<答了几条在办>`（一遍一笔的话几十笔就把这个题目的额度占了）。
public final class BluetoothProbeRun: @unchecked Sendable {
    public static let topic = "ble.probe"

    public struct Limits: Sendable, Equatable {
        /// 一步写完之后等回答等多久。
        public var replySeconds: Int64
        /// 整件事最多多久（脚本没给 `wholeWithin` 时用）。从蓝牙连上算起；通道不报连上的，从它开了算起。
        public var totalSeconds: Int64
        /// 一共最多收多少字节。要装得下「再问一遍」那几十秒里一条条的「在办」：一来一回最快二十来毫秒、
        /// 一条二三十字节，30 秒是三四十 KB（估的，没量过）；原来的 16 KB 会让这种车机收场成「收的太多」。
        public var receivedBytes: Int
        /// 一步最多多少块。
        public var chunksPerStep: Int
        /// 蓝牙连上之后至少保持这么久才断开：收场时（办完了、没成、通道没建成、用户不要了、App 退到后台）连上还
        /// 不到这么久的，等够了再断——结果照样当场报，只是那条连接晚一点放。亿连的车机连上约 1.5 秒后自己要推
        /// 一条通知，没推完就断，它那一头没人验过会怎样（`BluetoothCarConnector.holdAfterConnecting`）。默认不等。
        /// 连接真的断开的那一下叫 `released`；保着的这一段里要它当场断，叫 `releaseNow()`。
        public var holdsAtLeast: TimeSpan
        /// 断开之前要静默这么久：没有写出去还没被应的块，而且离最后一次读写（写出去一块、对方应了一块、收到
        /// 一块）满这么久，才断。车机断连那一下撞上正在进行的读写会崩
        /// ——收场的那一下（用户点了停止、到点了）我们可能正写到一半、车机可能正回到一半。只在
        /// `closesWithin` 也给了的时候起作用。默认不等。
        public var quietBeforeClosing: TimeSpan
        /// 为了等静默，收场之后最多再等这么久就断（对方一直在推、那一块一直没被应的时候不会等个没完）。
        /// `holdsAtLeast` 不受它限制：连上不到那么久的，还是等满。默认 0：不为静默多等。
        public var closesWithin: TimeSpan

        public init(
            replySeconds: Int64 = 5, totalSeconds: Int64 = 20, receivedBytes: Int = 64 * 1024,
            chunksPerStep: Int = 64, holdsAtLeast: TimeSpan = .milliseconds(0),
            quietBeforeClosing: TimeSpan = .milliseconds(0), closesWithin: TimeSpan = .milliseconds(0)
        ) {
            self.replySeconds = replySeconds
            self.totalSeconds = totalSeconds
            self.receivedBytes = receivedBytes
            self.chunksPerStep = chunksPerStep
            self.holdsAtLeast = holdsAtLeast
            self.quietBeforeClosing = quietBeforeClosing
            self.closesWithin = closesWithin
        }
    }

    public enum Ending: String, Sendable, Equatable {
        /// 每一步都问了、都有回答。
        case done
        /// 有一步写完了，到点没等到算数的回答。后面的不问了。
        case noReply
        /// 有一条回答说后面的不用问了（`BluetoothProbeReply.stops`），而还有没问的。答的正好是最后一步的不算
        /// 这一种，算 `done`。
        case declined
        /// 有一步写完了，到点没等到算数的回答，这期间来过读不懂的（`malformed`：校验、帧尾、长度不对，或者内容
        /// 不是认得的样子）。读不懂的那一条到的时候不当场收场——后面可能就跟着读得懂的。
        case unreadable
        case timedOut
        case tooMuch
        /// 脚本给的块不对（没有块、空块、比一次能写的大、块太多）。一个字节都没写。
        case badScript
        case writeFailed
        /// 被叫停了（要开投了）。
        case stopped
        case noCar
        case unavailable
        case connectFailed
        case connectTimedOut
        case serviceMissing
        case unsupported
        case subscribeFailed
        case pairingRequired
        case setupTimedOut
        case peerClosed
        case closed
    }

    public struct Outcome: Sendable, Equatable {
        public var ending: Ending
        /// 开始连过车机。
        public var attempted: Bool
        /// 往车机写出过至少一块。
        public var wrote: Bool
        /// 问完并且有回答的有几步。
        public var steps: Int
        /// 一共读出几条回答。
        public var replies: Int

        public init(ending: Ending, attempted: Bool, wrote: Bool, steps: Int, replies: Int) {
            self.ending = ending
            self.attempted = attempted
            self.wrote = wrote
            self.steps = steps
            self.replies = replies
        }
    }

    private enum Phase {
        case waiting
        case pausing(step: Int)
        case writing(step: Int, chunks: [Data], next: Int)
        case awaiting(step: Int)
        case finished
    }

    private let script: BluetoothProbeScript
    private let notes: any DiagnosticNotes
    private let clock: any TimeSource
    private let limits: Limits
    private let began: (@Sendable () -> Void)?
    private let askedAgain: (@Sendable (Int) -> Void)?
    private let released: (@Sendable () -> Void)?
    private let finished: @Sendable (Outcome) -> Void

    private let lock = NSLock()
    private var phase = Phase.waiting
    private var link: (any BluetoothCarLink)?
    private var reader: (any BluetoothProbeReader)?
    private var maximumChunk = 0
    private var attempted = false
    private var wrote = false
    private var answered = false
    /// 这一步写出去之后见过读不懂的回答。
    private var garbled = false
    /// 这一步一共问了几遍、答了几条「在办」；正写着的时候到了「在办」（写完要再问）。
    private var asks = 0
    private var pendings = 0
    private var againAfterWrite = false
    /// 蓝牙连上的时刻（通道报了才有）。
    private var connectedAt: Instant?
    /// 收场了、连接还保着没断的那一段（`Limits.holdsAtLeast`、`quietBeforeClosing`）：那条通道，和到点断它的闹钟；
    /// 最早几时能断（连上满 `holdsAtLeast`）、为等静默最晚等到几时（收场起 `closesWithin`）。
    private var holding: (any BluetoothCarLink)?
    private var holdTimer: (any CancelToken)?
    private var holdEarliest = Instant(nanos: 0)
    private var holdLatest = Instant(nanos: 0)
    /// 读到过「要到了」的那一条回答（`BluetoothProbeReply.keepsLink`）：问完收场时这条连接留着。
    private var keptByReply = false
    /// 收场了、连接**留着**的那一段（要到了热点之后）：`holding` 是那条通道，没有到点断它的闹钟——一直留到
    /// 有人来放（`letGo(why:)`、`releaseNow()`）或者对方先断。
    private var keeping = false
    /// 留过的连接放手时记进去的原因（`letGo(why:)` 给的）；这条连接留过没有；留着之后收到了多少字节（不读、
    /// 不记内容）。
    private var letGoWhy: String?
    private var everKept = false
    private var receivedWhileKept = 0
    /// 最后一次读写的时刻（写出去一块、对方应了一块、收到一块）；写出去、对方还没应的块数。
    private var lastActivity: Instant?
    private var writesInFlight = 0
    private var stepsDone = 0
    private var replies = 0
    private var receivedBytes = 0
    /// 每开始一步加一：迟到的「写完了」、迟到的闹钟对不上号就不理。
    private var turn = 0
    private var replyTimer: (any CancelToken)?
    private var pauseTimer: (any CancelToken)?
    private var totalTimer: (any CancelToken)?

    /// - began: 开始连车机的那一下叫一次（已经收场了才到的不叫）。**在这个对象的锁里叫**：只许做一件小事
    ///   （比如把预约清掉），不许回头叫这个对象。放在锁里是为了让「开始连」和「被叫停」有个定的先后——
    ///   先开始连的，这一下叫过了，叫停时 `attempted` 是真的；先被叫停的，这一下不叫
    ///   （原来在锁外面清预约，被叫停抢在前面时预约被清了、收场却说没试过，没人把它放回去）。
    /// - askedAgain: 对方答「在办」、同一句又问了一遍的那一下叫（带着这一步一共问到第几遍，从 2 起）。不拿着这个
    ///   对象的锁叫。界面拿它知道「对方还在办，在等」。
    /// - released: 蓝牙连接真的没有了的那一下叫一次，总在 `finished` 之后：收场时当场断的、对方先断的、从头就没
    ///   连上的，紧跟着 `finished`；连上不到 `Limits.holdsAtLeast` 的，等保满了（或者被 `releaseNow()` 叫着）断开
    ///   的那一下。不拿着这个对象的锁叫。
    /// - finished: 收场时叫一次。可能在通道的队列上、钟的线程上、叫停的那个线程上。
    public init(
        script: BluetoothProbeScript, notes: any DiagnosticNotes, clock: any TimeSource,
        limits: Limits = Limits(), began: (@Sendable () -> Void)? = nil,
        askedAgain: (@Sendable (Int) -> Void)? = nil,
        released: (@Sendable () -> Void)? = nil,
        finished: @escaping @Sendable (Outcome) -> Void
    ) {
        self.script = script
        self.notes = notes
        self.clock = clock
        self.limits = limits
        self.began = began
        self.askedAgain = askedAgain
        self.released = released
        self.finished = finished
    }

    /// 交给它要用的那条通道（收场时由它断开）。在通道开始之前叫。
    public func attach(_ link: any BluetoothCarLink) {
        lock.withLock { if case .finished = phase { return } else { self.link = link } }
    }

    /// 通道的事件。
    public func handle(_ event: BluetoothCarLinkEvent) {
        var after: [() -> Void] = []
        // 收场之后、连接还保着的那一段里又报了事件：出了锁要做的（撤旧闹钟、断、说「断开了」）。
        var held = HeldLinkNews()
        defer {
            held.stale?.cancel()
            if held.due { release(how: "held") }
            if held.keptLinkLost { noteReleased(how: "peer") }
            if held.gone { released?() }
        }
        lock.withLock {
            if case .finished = phase {
                held = heldLinkSawLocked(event)
                return
            }
            switch event {
            case .identified:
                // 只是记号：这里不看（拿着通道的那一方自己留着）。
                return
            case .connecting:
                attempt()
                // 通道可能换一台再连（上一台连上了才发现没有那个服务）：整件事的时限是「这一台」连上起算的，
                // 不接着上一台的——不然头一台耗掉的那十几二十秒会算到真车机头上，它刚开就到点，一个字节没写，
                // 预约还算用掉了。
                if case .waiting = phase { connectedAt = nil }
                after.append { [notes] in notes.note(Self.topic, ["state": "connecting"]) }
            case .connected:
                guard case .waiting = phase else { return }
                attempt()
                connectedAt = clock.now()
                after.append { [notes] in notes.note(Self.topic, ["state": "connected"]) }
            case .opened(let maximumChunk):
                guard case .waiting = phase else { return }
                attempt()
                self.maximumChunk = maximumChunk
                reader = script.makeReader()
                after.append { [notes] in
                    notes.note(Self.topic, ["state": "opened", "maximumChunk": "\(maximumChunk)"])
                }
                // 整件事的时限从连上算：找服务、订通知、等配对用掉的，从这里扣掉。已经用光了（配对框迟迟没人点）
                // 就当场收场，一个字节都不写——排一个 0 秒的闹钟的话，不用等的头一步会抢在它前面写出去。
                let whole = script.wholeWithin ?? .seconds(limits.totalSeconds)
                let used = connectedAt.map { max(0, clock.now().nanos - $0.nanos) } ?? 0
                guard used < whole.nanos else { return finish(.timedOut, closes: true, &after) }
                totalTimer = clock.schedule(after: TimeSpan(nanos: whole.nanos - used)) { [weak self] in
                    self?.end(.timedOut)
                }
                begin(step: 0, &after)
            case .received(let chunk):
                lastActivity = clock.now()
                take(chunk, &after)
            case .failed(let ending):
                // 连上了车机、通道没建成：连接还在，由这里断——连上不到 `holdsAtLeast` 的等够了再断。
                finish(Self.ending(ending), closes: true, &after)
            case .closed(let ending):
                finish(Self.ending(ending), closes: false, &after)
            }
        }
        after.forEach { $0() }
    }

    /// 开始碰车机了。只在锁里叫；头一次才算。
    private func attempt() {
        guard !attempted else { return }
        attempted = true
        began?()
    }

    /// 叫停（要开投了）：断开收场。已经收场了就什么都不做。
    public func stop() {
        end(.stopped)
    }

    /// 收场了、连接还保着没断（连上不到 `Limits.holdsAtLeast`）的那一段里叫：**当场断**，不等保满。App 退到后台、
    /// 向系统要不到后台时间的时候用——进程被挂起之后到点断开的那只闹钟不走，连接会一直占着车机
    /// （`BluetoothCarConnector.leftForeground()`）。没在保着（还没收场、已经断了）什么都不做。
    public func releaseNow() {
        release(how: "forced")
    }

    /// 这条连接是不是正留着（要到了热点之后，还没人来放、对方也没断）。
    public var isKeepingLink: Bool { lock.withLock { keeping && holding != nil } }

    /// 留着的那条连接不留了（`why` 记进 `state=released how=`）：从这一下起照平常收场的规矩断——连上满
    /// `Limits.holdsAtLeast`、离最后一次读写满 `quietBeforeClosing`（为这一条最多再等 `closesWithin`）。刚要到就
    /// 来放的（连上还不到那么久）等够了才断；留了一阵的当场就断。没在留着（没收场、已经断了、平常保着的那一段）
    /// 什么都不做。
    public func letGo(why: String) {
        let rearmed = lock.withLock { () -> (stale: (any CancelToken)?, due: Bool) in
            guard holding != nil, keeping else { return (nil, false) }
            keeping = false
            letGoWhy = why
            holdLatest = clock.now().adding(limits.closesWithin)
            return rearmHoldLocked()
        }
        rearmed.stale?.cancel()
        if rearmed.due { release(how: why) }
    }

    /// 记一笔连接留下了：`ble.probe state=kept heldMs=`（从连上到这一刻多久）。放的那一下另有 `state=released`。
    private func noteKept() {
        let connected = lock.withLock { connectedAt }
        var fields: [DiagnosticNote.Field] = [.init("state", "kept")]
        if let connected {
            fields.append(.init("heldMs", "\(max(0, clock.now().nanos &- connected.nanos) / 1_000_000)"))
        }
        notes.record(DiagnosticNote(topic: Self.topic, fields: fields))
    }

    /// 保着的那条连接现在断：保满了、静默够了（`held`），被叫着当场断（`forced`）。只断一次。
    private func release(how: String) {
        let taken = lock.withLock {
            () -> (link: any BluetoothCarLink, timer: (any CancelToken)?, why: String?)? in
            guard let link = holding else { return nil }
            holding = nil
            keeping = false
            let timer = holdTimer
            holdTimer = nil
            return (link, timer, letGoWhy)
        }
        guard let taken else { return }
        // 被叫着断的：到点的那只闹钟撤掉（它拿着这个对象）。闹钟自己响的不用撤。
        if how != "held" { taken.timer?.cancel() }
        taken.link.close()
        // 留过、有人来放了之后等够了才断的：记的是放它的原因，不是笼统的「保满了」。
        noteReleased(how: how == "held" ? taken.why ?? how : how)
        released?()
    }

    /// 记一笔蓝牙连接是怎么放的：`ble.probe state=released how= heldMs= [idleMs=] [rxKept=]`——从连上到放一共
    /// 多久、放的那一下离最后一次读写多久（一次读写都没有过的不带）。只有连上过才记（没连上的没有「保持了多久」
    /// 可说）。
    ///
    /// `how`：平常收场的 `now`（当场断）、`held`（保满 / 静默够了才断）、`forced`（被叫着当场断）；**留过的那一条**
    /// 是放它的原因（`letGo(why:)` 给的，比如 `background`、`cast_ended`、`replaced`），或者 `peer`——不是我们
    /// 放的，是对方先断了（车机断的、走远了、蓝牙关了）。留过的另带 `rxKept=`：留着之后一共收到多少字节（只数，
    /// 不读、不记内容）。没留过的连接对方先断的不记——那是它们那一头的事。
    ///
    /// 这一笔说的是 **App 这一头放手的那一刻**：系统把底层那条连接真的拆掉可能还要晚几十秒，车机那头看到断开
    /// 是那之后的事。
    private func noteReleased(how: String) {
        let times = lock.withLock {
            (connected: connectedAt, active: lastActivity, kept: everKept, received: receivedWhileKept)
        }
        guard let connectedAt = times.connected else { return }
        let now = clock.now()
        var fields: [DiagnosticNote.Field] = [
            .init("state", "released"), .init("how", how),
            .init("heldMs", "\(max(0, now.nanos &- connectedAt.nanos) / 1_000_000)"),
        ]
        if let active = times.active {
            fields.append(.init("idleMs", "\(max(0, now.nanos &- active.nanos) / 1_000_000)"))
        }
        if times.kept { fields.append(.init("rxKept", "\(times.received)")) }
        notes.record(DiagnosticNote(topic: Self.topic, fields: fields))
    }

    /// 须持锁。保着的连接照现在的情形几时断：连上满 `holdsAtLeast`；没有还没被应的块、离最后一次读写满
    /// `quietBeforeClosing`——为这一条最晚等到 `holdLatest`。
    private func holdEndsLocked(now: Instant) -> Instant {
        var quiet = now
        if limits.quietBeforeClosing.nanos > 0 {
            if writesInFlight > 0 {
                // 有一块写出去还没被应：应了再从那一下起算；一直不应的到上限为止。
                quiet = holdLatest
            } else if let lastActivity {
                quiet = lastActivity.adding(limits.quietBeforeClosing)
            }
        }
        let latest = max(holdLatest.nanos, holdEarliest.nanos)
        return Instant(nanos: min(max(holdEarliest.nanos, quiet.nanos), latest))
    }

    /// 须持锁。保着连接的那一段里，照现在的情形重排到点断开的那只闹钟。返回要撤的旧闹钟（出了锁再撤）、
    /// 是不是已经到时候了（叫的那一方出了锁去断）。
    private func rearmHoldLocked() -> (stale: (any CancelToken)?, due: Bool) {
        guard holding != nil, !keeping else { return (nil, false) }
        let stale = holdTimer
        holdTimer = nil
        let now = clock.now()
        let ends = holdEndsLocked(now: now)
        guard ends.nanos > now.nanos else { return (stale, true) }
        holdTimer = clock.schedule(after: TimeSpan(nanos: ends.nanos - now.nanos)) { self.holdIsUp() }
        return (stale, false)
    }

    /// 到点断开的那只闹钟响了：再看一眼（这中间可能又有读写、把时候往后推了），到时候了就断。
    private func holdIsUp() {
        let rearmed = lock.withLock { rearmHoldLocked() }
        // 平常响的就是手上这一只，撤它是空的一下；它响的同时又来了读写、已经换上新的一只的那种先后，手上的是
        // 新的那一只——这里又排了一遍（或者这就断），那一只不撤会白响一次。
        rearmed.stale?.cancel()
        if rearmed.due { release(how: "held") }
    }

    /// 收场之后、连接还保着的那一段里通道又报了事件，出了锁要做什么：撤哪只旧闹钟、是不是到时候该断了、
    /// 连接是不是自己没了（要说一声「断开了」）。
    private struct HeldLinkNews {
        var stale: (any CancelToken)?
        var due = false
        var gone = false
        /// 留过的那条连接是对方先断的（车机断的、走远了、蓝牙关了）：不是我们放的，也记一笔。
        var keptLinkLost = false
    }

    /// 须持锁。收场之后通道又报了事件：连接还保着的那一段里，收到一块算一次读写（断开的时候往后推）；连接自己
    /// 没了（对方先断的）就不用断了。通道没建成的那一种（`failed`）连接还在，照旧到点断。
    private func heldLinkSawLocked(_ event: BluetoothCarLinkEvent) -> HeldLinkNews {
        guard holding != nil else { return HeldLinkNews() }
        switch event {
        case .received(let chunk):
            lastActivity = clock.now()
            // 留着之后车机再推什么都不读、不记内容，只数字节。
            if everKept { receivedWhileKept += chunk.count }
            let rearmed = rearmHoldLocked()
            return HeldLinkNews(stale: rearmed.stale, due: rearmed.due)
        case .closed:
            holding = nil
            keeping = false
            let timer = holdTimer
            holdTimer = nil
            return HeldLinkNews(stale: timer, gone: true, keptLinkLost: everKept)
        case .connecting, .identified, .connected, .opened, .failed:
            return HeldLinkNews()
        }
    }

    private func end(_ ending: Ending) {
        var after: [() -> Void] = []
        lock.withLock { finish(ending, closes: true, &after) }
        after.forEach { $0() }
    }

    private func begin(step: Int, _ after: inout [() -> Void]) {
        guard step < script.steps.count else { return finish(.done, closes: true, &after) }
        turn += 1
        answered = false
        garbled = false
        asks = 0
        pendings = 0
        againAfterWrite = false
        let wait = script.steps[step].waitsBefore
        guard wait.nanos > 0 else { return ask(step: step, &after) }
        phase = .pausing(step: step)
        let turn = turn
        pauseTimer = clock.schedule(after: wait) { [weak self] in self?.pauseOver(turn: turn) }
    }

    private func pauseOver(turn: Int) {
        var after: [() -> Void] = []
        lock.withLock {
            guard turn == self.turn, case .pausing(let step) = phase else { return }
            pauseTimer = nil
            ask(step: step, &after)
        }
        after.forEach { $0() }
    }

    private func ask(step: Int, _ after: inout [() -> Void]) {
        asks += 1
        if asks > 1, let askedAgain {
            let times = asks
            after.append { askedAgain(times) }
        }
        let chunks = script.steps[step].chunks(maximumChunk)
        let sizesFit = chunks.allSatisfy { !$0.isEmpty && $0.count <= maximumChunk }
        guard !chunks.isEmpty, chunks.count <= limits.chunksPerStep, sizesFit else {
            return finish(.badScript, closes: true, &after)
        }
        phase = .writing(step: step, chunks: chunks, next: 0)
        write(chunks[0], &after)
    }

    private func write(_ chunk: Data, _ after: inout [() -> Void]) {
        guard let link else { return finish(.closed, closes: false, &after) }
        wrote = true
        // 写出去、还没被应：这期间不断（`holdEndsLocked`）；被应的那一下才算一次读写（`writeAnswered`）。
        writesInFlight += 1
        let turn = turn
        after.append { [weak self] in
            link.write(chunk) { [weak self] ok in
                self?.writeAnswered()
                self?.written(turn: turn, ok: ok)
            }
        }
    }

    /// 写出去的一块被应了（成没成都算一次读写）。收场之后才应的也要记：连接还保着的话，断开的时候从这一下
    /// 起再等静默。
    private func writeAnswered() {
        let rearmed = lock.withLock { () -> (stale: (any CancelToken)?, due: Bool) in
            writesInFlight = max(0, writesInFlight - 1)
            lastActivity = clock.now()
            return rearmHoldLocked()
        }
        rearmed.stale?.cancel()
        if rearmed.due { release(how: "held") }
    }

    private func written(turn: Int, ok: Bool) {
        var after: [() -> Void] = []
        lock.withLock {
            guard turn == self.turn, case .writing(let step, let chunks, let next) = phase else { return }
            guard ok else { return finish(.writeFailed, closes: true, &after) }
            guard next + 1 >= chunks.count else {
                phase = .writing(step: step, chunks: chunks, next: next + 1)
                return write(chunks[next + 1], &after)
            }
            // 再问的那几遍不逐遍记（这一步了结时补一笔 `asked`）。
            if asks == 1 {
                let name = Self.word(script.steps[step].name)
                let bytes = chunks.reduce(0) { $0 + $1.count }
                after.append { [notes] in
                    notes.note(
                        Self.topic,
                        ["step": name, "state": "sent", "chunks": "\(chunks.count)", "bytes": "\(bytes)"])
                }
            }
            guard !answered else { return advance(from: step, &after) }
            // 正写着的时候「在办」就到了：写完了，再问。
            guard !againAfterWrite else { return askAgain(step: step, &after) }
            phase = .awaiting(step: step)
            let within = script.steps[step].repliesWithin ?? .seconds(limits.replySeconds)
            replyTimer = clock.schedule(after: within) { [weak self] in
                self?.replyOverdue(turn: turn)
            }
        }
        after.forEach { $0() }
    }

    /// 答这一步的那一条说「在办」：同一句再写一遍。迟到的「写完了」、上一遍的闹钟从此对不上号。
    private func askAgain(step: Int, _ after: inout [() -> Void]) {
        replyTimer?.cancel()
        replyTimer = nil
        turn += 1
        againAfterWrite = false
        // 这一句已经写满了遍数、对方还在说「在办」：不再问。
        if let most = script.steps[step].asksAtMost, asks >= most {
            return finish(.timedOut, closes: true, &after)
        }
        let gap = script.steps[step].asksAgainAfter
        guard gap.nanos > 0 else { return ask(step: step, &after) }
        phase = .pausing(step: step)
        let turn = turn
        pauseTimer = clock.schedule(after: gap) { [weak self] in self?.pauseOver(turn: turn) }
    }

    private func replyOverdue(turn: Int) {
        var after: [() -> Void] = []
        lock.withLock {
            guard turn == self.turn, case .awaiting = phase else { return }
            finish(garbled ? .unreadable : .noReply, closes: true, &after)
        }
        after.forEach { $0() }
    }

    private func take(_ chunk: Data, _ after: inout [() -> Void]) {
        receivedBytes += chunk.count
        guard receivedBytes <= limits.receivedBytes else { return finish(.tooMuch, closes: true, &after) }
        guard let reader else { return }
        let new = reader.received(chunk)
        guard !new.isEmpty else { return }
        replies += new.count
        // 这一步的块开始写了之后到的，才可能是答它的。之前到的（通道刚开、还在等这一步要等的那一会儿）记在 `-`
        // 名下：车机特征上残留的旧半帧、它自己推来的——只记，不算数，**也不叫停**（这时候一个字节都还没写）。
        let step: Int?
        switch phase {
        case .writing(let current, _, _), .awaiting(let current): step = current
        case .waiting, .pausing, .finished: step = nil
        }
        let name = step.map { Self.word(script.steps[$0].name) } ?? "-"
        for reply in new {
            // 「在办」的头一条照常记，后面的只数。
            if step != nil, reply.asksAgain, !reply.malformed {
                pendings += 1
                guard pendings == 1 else { continue }
            }
            let fields = Self.replyFields(reply, step: name)
            after.append { [notes] in notes.record(DiagnosticNote(topic: Self.topic, fields: fields)) }
        }
        guard let step else { return }
        // 读不懂的不算回答，也不当场叫停：同一批里、或者稍后，可能就有读得懂的那一条（前面夹着半帧杂字节的
        // 时候就是这样）。只记住这一步见过读不懂的——到点还没等到算数的回答，收场说的是「读不懂」。
        if new.contains(where: \.malformed) { garbled = true }
        let counts = script.steps[step].answeredBy
        // 同一批里既有「在办」又有结果的，认结果。
        let counting = new.filter { !$0.malformed && (counts?($0) ?? true) }
        guard let answer = counting.first(where: { !$0.asksAgain }) ?? counting.first else {
            // 读得懂、不是答这一步的，却说不用往下问了：就此打住。
            if new.contains(where: { $0.stops && !$0.malformed }) { finish(.declined, closes: true, &after) }
            return
        }
        if answer.asksAgain {
            // 这一批里算数的只有「在办」。等着回答的：当场再问；还在写的：写完再问。
            if case .awaiting = phase { return askAgain(step: step, &after) }
            againAfterWrite = true
            return
        }
        if answer.keepsLink { keptByReply = true }
        noteAsked(step: step, &after)
        if answer.stops {
            // 叫停的那一条答的正好是最后一步：问完了。不是最后一步：还有没问的。
            guard step == script.steps.count - 1 else { return finish(.declined, closes: true, &after) }
            stepsDone = script.steps.count
            return finish(.done, closes: true, &after)
        }
        if case .awaiting = phase {
            advance(from: step, &after)
        } else {
            answered = true
        }
    }

    /// 这一步问过不止一遍的，了结时补一笔：一共问了几遍、答了几条「在办」。一步只补一次。
    private func noteAsked(step: Int, _ after: inout [() -> Void]) {
        guard asks > 1 || pendings > 0 else { return }
        let fields: KeyValuePairs = [
            "step": Self.word(script.steps[step].name), "state": "asked", "times": "\(asks)",
            "pending": "\(pendings)",
        ]
        asks = 0
        pendings = 0
        after.append { [notes] in notes.note(Self.topic, fields) }
    }

    private func advance(from step: Int, _ after: inout [() -> Void]) {
        replyTimer?.cancel()
        replyTimer = nil
        stepsDone = step + 1
        begin(step: step + 1, &after)
    }

    private func finish(_ ending: Ending, closes: Bool, _ after: inout [() -> Void]) {
        if case .finished = phase { return }
        // 还在「再问」的那一步上就收场了（到点、对方断了、被叫停）：问了几遍也补上。
        switch phase {
        case .writing(let step, _, _), .awaiting(let step), .pausing(let step): noteAsked(step: step, &after)
        case .waiting, .finished: break
        }
        phase = .finished
        turn += 1
        replyTimer?.cancel()
        pauseTimer?.cancel()
        totalTimer?.cancel()
        replyTimer = nil
        pauseTimer = nil
        totalTimer = nil
        reader = nil
        let link = self.link
        self.link = nil
        let outcome = Outcome(
            ending: ending, attempted: attempted, wrote: wrote, steps: stepsDone, replies: replies)
        let received = receivedBytes
        // 还不到断的时候（连上不到 `holdsAtLeast`；刚刚还在读写、不够 `quietBeforeClosing`）：先保着，到点再断
        // （`holdIsUp`）。闹钟拿着这个对象——没有别人拿着它了，到点也一定断；保着的这一段里可以叫它当场断
        // （`releaseNow()`）。没报过「连上了」的不为 `holdsAtLeast` 等。
        var closesNow = closes
        // 每一步都问完了、车机答的是「要到了」：这条连接留着——不退订、不断开、不再写，也不挂到点断它的闹钟。
        // 之后拿着它的那一方来放（`letGo(why:)`），或者对方先断。
        let keeps = closes && link != nil && ending == .done && keptByReply
        if closes, let link {
            let now = clock.now()
            holdEarliest = connectedAt.map { $0.adding(limits.holdsAtLeast) } ?? now
            holdLatest = now.adding(limits.closesWithin)
            if keeps {
                closesNow = false
                holding = link
                keeping = true
                everKept = true
            } else if holdEndsLocked(now: now).nanos > now.nanos {
                closesNow = false
                holding = link
                _ = rearmHoldLocked()
            }
        }
        let isReleased = holding == nil
        after.append { [notes, finished, released] in
            if closesNow { link?.close() }
            if keeps { link?.keep() }
            notes.note(
                Self.topic,
                [
                    "state": "finished", "why": ending.rawValue, "steps": "\(outcome.steps)",
                    "replies": "\(outcome.replies)", "receivedBytes": "\(received)",
                    "wrote": outcome.wrote ? "1" : "0",
                ])
            if closesNow, link != nil { self.noteReleased(how: "now") }
            if keeps { self.noteKept() }
            finished(outcome)
            if isReleased { released?() }
        }
    }

    private static func ending(_ ending: BluetoothCarLinkEnding) -> Ending {
        switch ending {
        case .noCar: return .noCar
        case .unavailable: return .unavailable
        case .connectFailed: return .connectFailed
        case .connectTimedOut: return .connectTimedOut
        case .serviceMissing: return .serviceMissing
        case .unsupported: return .unsupported
        case .subscribeFailed: return .subscribeFailed
        case .pairingRequired: return .pairingRequired
        case .setupTimedOut: return .setupTimedOut
        case .peerClosed: return .peerClosed
        case .closed: return .closed
        }
    }

    /// 一笔里最多写几个字段；多出来的写成 `+N`。
    public static let maxFieldsPerNote = 24

    /// 一条回答在记录里写成什么（`step` 是当时问到的那一步的名字）。
    public static func replyFields(_ reply: BluetoothProbeReply, step: String) -> [DiagnosticNote.Field] {
        var fields: [DiagnosticNote.Field] = [
            .init("step", step), .init("state", "reply"), .init("command", word(reply.command)),
            .init("status", reply.status.map(word) ?? "-"),
        ]
        // 各项写成「名字(字节数)」，不写「名字:字节数」：落盘前的去敏（`ErrorDigest`）把口令样子的名字后面跟着
        // `:` / `=` 的值盖掉、一直盖到下一个空白——这一串里没有空白，`pwd:8` 之后排着的各项（照字母序，`ssid`
        // 正在后面）就整段看不见了。括号不是它认的写法：每一项多长都看得见，内容照旧一个字不记。
        let listed = reply.fields.prefix(maxFieldsPerNote).map { "\(word($0.name))(\(max(0, $0.bytes)))" }
        let more = reply.fields.count - maxFieldsPerNote
        let joined = listed.joined(separator: ",") + (more > 0 ? ",+\(more)" : "")
        fields.append(.init("fields", joined.isEmpty ? "-" : joined))
        if let name = reply.networkName { fields.append(.init("ssid", networkName(name))) }
        if reply.malformed { fields.append(.init("malformed", "1")) }
        if reply.stops { fields.append(.init("stops", "1")) }
        if reply.asksAgain { fields.append(.init("again", "1")) }
        return fields
    }

    /// 名字、状态、命令号：只留字母、数字和 `_ - . = [ ]`（内核把嵌套的字段写成 `a.b`、`a[0].b`，把能力写成
    /// `supportFunction=3`），最长 40 个；别的字符写成 `?`，空的写成 `-`。
    static func word(_ text: String) -> String {
        let extra: Set<Unicode.Scalar> = ["_", "-", ".", "=", "[", "]"]
        let kept = text.unicodeScalars.prefix(40).map { scalar -> Character in
            let plain =
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || extra.contains(scalar))
            return plain ? Character(scalar) : "?"
        }
        return kept.isEmpty ? "-" : String(kept)
    }

    /// 热点名称：控制字符和换行写成 `?`，最长 32 字节（Wi‑Fi 名称的上限）。
    static func networkName(_ text: String) -> String {
        var kept = ""
        for scalar in text.unicodeScalars {
            let next = CharacterSet.controlCharacters.contains(scalar) ? "?" : String(scalar)
            guard kept.utf8.count + next.utf8.count <= 32 else { break }
            kept += next
        }
        return kept.isEmpty ? "-" : kept
    }
}

/// 「探测预约了没有」，存在本机。预约是一次性的：用掉、取消、过期，三样里任何一样之后就没有了。
public struct BluetoothProbeBooking: Sendable {
    public static let key = "castlink.debug.ble.probe.booked"
    /// 约的时候没点名手机种类就报这个。车机把不是 0 的当成苹果手机（实车没验）：它开着
    /// 自己的热点，在「请建网」的回答里给名称和密码。0 是安卓手机填的，车机会等手机开热点——那是另一条路，
    /// 这里不用。
    public static let defaultPhoneType = 1
    /// 预约了多久没用上就作废。
    public static let lifetime: TimeInterval = 48 * 3600

    private let store: any KeyValueStore

    public init(store: any KeyValueStore) {
        self.store = store
    }

    /// 预约一次（已经约着的话，从现在重新算时限）。
    ///
    /// - phoneType: 这一次报给车机的手机种类（见 `Booked.phoneType`）。
    /// - buildsNetwork: 这一次除了问车机的能力，还要不要请它建网（那一句不是只读的，见 `Booked`）。
    /// - hint: 这一次额外认哪种广播（见 `Booked.hint`）。
    public func book(at now: Date, phoneType: Int, buildsNetwork: Bool = false, hint: BluetoothCarHint? = nil)
    {
        var text = "\(Int(now.timeIntervalSince1970)) \(phoneType)" + (buildsNetwork ? " buildNet" : "")
        if let hint { text += " also=\(hint.word)" }
        store.set(Data(text.utf8), forKey: Self.key)
    }

    /// 把约着的那一次原样放回去（收场时没算用掉的）。
    public func book(_ booked: Booked) {
        book(
            at: booked.at, phoneType: booked.phoneType, buildsNetwork: booked.buildsNetwork, hint: booked.hint
        )
    }

    /// 取消，或者用掉了。
    public func clear() {
        store.set(nil, forKey: Self.key)
    }

    /// 约着的那一次。
    public struct Booked: Sendable, Equatable {
        /// 什么时候约的。
        public var at: Date
        /// 报给车机的手机种类。安卓手机填 0；苹果手机该填几要看车机认什么，约的时候给。
        public var phoneType: Int
        /// 除了问能力，还请车机建网。**请车机建网不是只读的**：车机收到之后可能自己开热点、换直连，会不会动它
        /// 现有的热点没读清；默认不带。
        public var buildsNetwork: Bool
        /// 这一次额外认哪种广播（`BluetoothCarHint`）。跟预约一起存：车上是点图标启动的，带不了启动参数。
        public var hint: BluetoothCarHint?

        public init(at: Date, phoneType: Int, buildsNetwork: Bool = false, hint: BluetoothCarHint? = nil) {
            self.at = at
            self.phoneType = phoneType
            self.buildsNetwork = buildsNetwork
            self.hint = hint
        }
    }

    /// 现在约着没有。过期的、读不懂的、时刻在将来的（钟被拨过）一律当没有，并且清掉。
    public func isBooked(at now: Date) -> Bool {
        booked(at: now) != nil
    }

    /// 现在约着的那一次；没约着（见 `isBooked`）就是 nil。
    public func booked(at now: Date) -> Booked? {
        guard let data = store.data(forKey: Self.key) else { return nil }
        // 「几时约的 手机种类 [buildNet] [also=<额外的认法>]」。后两样各最多一次；别的词、读不懂的认法都当读不懂。
        let words = String(decoding: data, as: UTF8.self).split(separator: " ").map(String.init)
        guard (2...4).contains(words.count), let seconds = Double(words[0]), let phoneType = Int(words[1])
        else {
            clear()
            return nil
        }
        var buildsNetwork = false
        var hint: BluetoothCarHint?
        for word in words.dropFirst(2) {
            if word == "buildNet", !buildsNetwork {
                buildsNetwork = true
            } else if word.hasPrefix("also="), hint == nil,
                let read = BluetoothCarHint(word: String(word.dropFirst("also=".count)))
            {
                hint = read
            } else {
                clear()
                return nil
            }
        }
        let age = now.timeIntervalSince1970 - seconds
        guard age >= 0, age < Self.lifetime else {
            clear()
            return nil
        }
        return Booked(
            at: Date(timeIntervalSince1970: seconds), phoneType: phoneType, buildsNetwork: buildsNetwork,
            hint: hint)
    }
}
