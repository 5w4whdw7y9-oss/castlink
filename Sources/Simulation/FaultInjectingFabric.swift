import CastLinkCore
import CastLinkPorts
import Foundation

// 可注入故障的传输：包在任意 `TransportFabric` 外面，让仿真里的连接也会慢、会卡、会断。
//
// 内存传输（`InMemoryTransport`）太「理想」：send 永不失败、对端关了也照样发得出去、没有背压。
// 真套接字不是这样——对端关了之后 send 抛错，对端不读时 send 会挂住、挂满时限连接作废，
// 链路掉了可能两头都收不到任何通知。产品代码处理这些情况的分支，只有包上这一层才跑得到。
//
// 行为对齐真实适配器（`PosixTransport`，见 `PortContracts/TransportContract`）：
// - 本端 close 之后 send 抛 `closed`，自己的入站流结束；close 之前发出的数据照样送达；
// - 读到对端结束之后 send 抛 `closed`；
// - send 停滞满时限：连接作废，send 抛 `closed`，入站流结束；
// - 并发的 send 互不交错；
// - 调用方的任务被取消：这次 send 从那一刻起还有一个宽限期（`LinkFaults.cancelGrace`，真适配器 0.1 秒），
//   写得动就照常写完；到时还卡着才放手——已经轮到它写的那一次，连接作废、抛 `closed`，不管这一包写出去了
//   多少（一个字节没写出去的也一样：两个真适配器在这里都把连接收掉）；还排在别的 send 后面、没轮到的那一次
//   抛 `CancellationError`、连接不受影响。
//   connect 被取消马上返回，抛 `CancellationError`；已经被取消的任务去 connect，当场抛。
//
// 与真适配器不一样的一处（没有建模）：本端 close 时如果另一个任务里有一次 send 正卡着，这里让它当场失败；
// 真适配器再给它 0.1 秒（这期间对端又收了的话数据照样送达），所以那个任务在真机上会多活 0.1–0.2 秒。
// `close()` 本身两边都是立刻返回。
//
// 断网有两种，分开建模：黑洞（`CutStyle.blackhole`）里的连接再也恢复不了；`beginOutage()` / `endOutage()`
// 是「断了几秒又通了、连接没断」——两个方向的数据先攒着，恢复后按序补上，真 TCP 在短断之后就是这样接上的。
// 「恢复后」是什么时候，两种：网络一通就接上（默认）；或者照真 TCP 的重传节奏——断网期间没送到的数据要等
// 发的那一头下一次重传才到，而重传的间隔是逐次加倍的，所以断了六七秒之后可能还要再等六七秒
// （`endOutage(recovery: .atNextRetransmission())`，见 `RetransmissionSchedule`）。
//
// 故障点全部按「这条连接自己的计数」定（第几次 send、累计多少字节），随机量（分块大小、抖动）
// 来自按连接派生的定种子随机数——同一个种子、同样的连接次序，重放出来一模一样，不依赖墙钟和调度。
//
// 只有一处看墙钟，而且只在「不看就永远等下去」的时候起作用：被取消的 send 的宽限期。它的闹钟挂在给台子的那只钟上，
// 用例里是虚拟钟——用例这时要是正等着那个被取消的任务收尾而不拨钟，闹钟永远不到点，整条用例挂死（只有取消那一刻
// 正好有一次 send 卡着才撞到，单次跑用例很难复现，但在高并发压测中可能触发）。所以宽限
// 闹钟挂着的时候另有一只真时间的表一拍一拍看这只钟：读数连着几拍没动（没有人在拨），台子自己当宽限期满，照平常
// 「到时还卡着」那条路放手；放手之前先记一次数（`graceBackstops`）、往标准错误打一行
// （`FaultInjectingFabric.frozenClockNotice` 开头）——看到那次 send 收场的人，看到的账已经是记过的。
// 钟的读数一动就从头数：用例只要还在拨钟，时间线和没有这只表时一模一样。它不替用例拨钟。
// 门限见 `GraceBackstop`。

// MARK: - 故障描述

/// 一条连接上注入的故障。默认值 = 什么都不注入。
public struct LinkFaults: Sendable, Equatable {
    /// 数据怎样切块。真 TCP 不保留 send 的边界：一次 send 可能分几块到。
    public enum Chunking: Sendable, Equatable {
        /// 保持原样。
        case asIs
        /// 每块最多这么多字节。
        case fixed(Int)
        /// 每块的大小在这个范围里按种子随机取。
        case random(ClosedRange<Int>)
    }

    /// 连接怎么断。
    public enum CutStyle: Sendable, Equatable {
        /// 复位：两个方向立刻作废，在途数据丢弃；两端都读到流结束，本端此后 send 抛错。
        case reset
        /// 对端正常关闭：已收到的数据交完之后本端读到流结束，此后 send 抛错。
        case peerClosed
        /// 黑洞（热点掉了、车机断电）：谁也收不到通知。本端再也读不到数据、流也不结束；
        /// 发出去的先被缓冲吃掉（`blackholeBufferBytes`），吃满之后 send 挂住，挂满时限连接作废。
        /// 底层连接一直留着，直到 `FaultyLink.releasePeer()`。
        case blackhole
        /// 本端的系统把连接废了，对端不知情（真机上量到的：网卡掉了，系统自己那套网络栈把正在往外写的连接
        /// 当场作废）：本端立刻读到流结束、此后 send 抛错；对端什么通知也收不到，在它看来连接还在。
        /// 底层连接一直留着，直到 `FaultyLink.releasePeer()`。
        case lostLocally
    }

    /// 在哪里断。
    public enum CutPoint: Sendable, Equatable {
        /// 连接一建好就断。
        case immediately
        /// 本端第 n 次 send 之前（从 0 数）。
        case beforeSend(Int)
        /// 对端发来的第 n 块数据交给本端之前（从 0 数；块 = 对端的一次 send）。
        case beforeReceive(Int)
        /// 本端累计发出这么多字节之后。落在一次 send 中间时，那次 send 只有前半截到得了对端。
        case afterBytesSent(Int)
        /// 本端累计收到这么多字节之后。
        case afterBytesReceived(Int)
    }

    public struct Cut: Sendable, Equatable {
        public var at: CutPoint
        public var style: CutStyle
        public init(_ style: CutStyle, _ at: CutPoint) {
            self.at = at
            self.style = style
        }
    }

    /// 单程时延：两个方向的每块数据都晚这么久到。
    public var latency = TimeSpan(nanos: 0)
    /// 只有对端发来的数据再晚这么久才到（加在 `latency` 之上）；本端发出去的不受它影响。
    ///
    /// 两个方向一样慢的时候，「等对面收到我发的」总是把「我收对面的」也等过去了；只慢这一头，才摆得出
    /// 「对端已经发了、这边还没读到」。这时本端关掉连接，还在路上的那些就不算了——和真套接字一样。
    public var inboundLatency = TimeSpan(nanos: 0)
    /// 抖动：在时延之上再加 `0...jitter` 的随机量（按种子）。次序不乱。
    public var jitter = TimeSpan(nanos: 0)
    /// 出站限速（字节每秒）：send 按这个速率放行，发得快了就等。
    public var bytesPerSecond: Int?
    /// 本端发出的数据，对端收到时怎样分块。
    public var outboundChunking = Chunking.asIs
    /// 对端发来的数据，本端收到时怎样分块。
    public var inboundChunking = Chunking.asIs
    /// 中途断开。
    public var cut: Cut?
    /// 半开·对端不再读：本端累计发出这么多字节之后 send 挂住。
    public var stallSendsAfterBytes: Int?
    /// 半开·对端不再写：本端累计收到这么多字节之后再没有数据，流也不结束。
    public var silenceAfterBytesReceived: Int?
    /// send 挂住多久连接作废（真适配器默认 5 秒）。
    public var sendStallLimit = TimeSpan.seconds(5)
    /// 调用方的任务被取消之后，还给卡着的（或排着队的）send 这么久：这期间写得动了照常写完，
    /// 到时还卡着才放手。真适配器是 0.1 秒——收尾时从已取消的任务里发的告别消息靠它送达。
    public var cancelGrace = TimeSpan.milliseconds(100)
    /// 进了黑洞之后还能「发成功」多少字节（相当于内核发送缓冲）。
    public var blackholeBufferBytes = 64 * 1024

    public init() {}

    public static let none = LinkFaults()

    public static func cut(_ style: CutStyle, _ at: CutPoint) -> LinkFaults {
        var faults = LinkFaults()
        faults.cut = Cut(style, at)
        return faults
    }
}

/// 一条连接的身份：连的是哪个端点、是连出去的还是接进来的、是该端点上的第几条。
/// 只由建连次序决定，所以两次运行之间可以对上号。
public struct LinkID: Sendable, Hashable, CustomStringConvertible {
    public enum Role: String, Sendable {
        /// 本端主动连出去的。
        case dialed
        /// 本端监听、对端连进来的。
        case accepted
    }

    public let endpoint: String
    public let role: Role
    /// 这个端点、这个方向上的第几条连接（从 0 数）。
    public let ordinal: Int

    public init(endpoint: String, role: Role, ordinal: Int) {
        self.endpoint = endpoint
        self.role = role
        self.ordinal = ordinal
    }

    public var description: String { "\(role == .dialed ? "→" : "←")\(endpoint)#\(ordinal)" }
}

/// 故障套给哪些连接。各项为 nil 表示不限。
public struct LinkSelector: Sendable, Equatable {
    public var endpoint: String?
    public var role: LinkID.Role?
    public var ordinal: Int?

    public init(endpoint: String? = nil, role: LinkID.Role? = nil, ordinal: Int? = nil) {
        self.endpoint = endpoint
        self.role = role
        self.ordinal = ordinal
    }

    public static let all = LinkSelector()

    public static func dialed(_ endpoint: String, ordinal: Int? = nil) -> LinkSelector {
        LinkSelector(endpoint: endpoint, role: .dialed, ordinal: ordinal)
    }

    public static func accepted(_ endpoint: String, ordinal: Int? = nil) -> LinkSelector {
        LinkSelector(endpoint: endpoint, role: .accepted, ordinal: ordinal)
    }

    public static func exactly(_ id: LinkID) -> LinkSelector {
        LinkSelector(endpoint: id.endpoint, role: id.role, ordinal: id.ordinal)
    }

    func matches(_ id: LinkID) -> Bool {
        (endpoint == nil || endpoint == id.endpoint) && (role == nil || role == id.role)
            && (ordinal == nil || ordinal == id.ordinal)
    }
}

/// 一条连接走到了哪一步（供用例枚举故障点、核对结局）。
public struct LinkSummary: Sendable, Equatable, CustomStringConvertible {
    public enum Fate: String, Sendable {
        case open
        /// 本端调了 close。
        case closedLocally
        /// 读到了对端的结束。
        case peerEnded
        /// 复位。
        case reset
        /// send 停滞满时限，连接作废。
        case stallTimeout
        /// 进了黑洞。
        case blackholed
        /// 本端的系统把连接废了，对端不知情。
        case lostLocally
    }

    public let id: LinkID
    /// 本端调了几次 send。
    public var sends = 0
    /// 对端发来几块数据（块 = 对端的一次 send）。
    public var receives = 0
    public var bytesSent = 0
    public var bytesReceived = 0
    public var fate = Fate.open
    /// 本端是否调过 close（不管连接此前是怎么没的）。
    public var closedByOwner = false

    public var description: String {
        "\(id) 发 \(sends) 次/\(bytesSent)B 收 \(receives) 块/\(bytesReceived)B \(fate.rawValue)"
            + (closedByOwner ? "" : "，未 close")
    }
}

/// 装饰器手里还攥着多少东西。一个场景收尾之后应该全是 0。
public struct FaultCensus: Sendable, Equatable, CustomStringConvertible {
    /// 开着的监听口。
    public var listeners = 0
    /// 交出去之后还没被 `close()` 的连接。真套接字上每一条都占着一个描述符和一个读线程。
    public var unclosedLinks = 0
    /// 还被人拿在手里的连接对象（没有释放）。close 过却迟迟不释放，说明还有任务攥着它。
    public var retainedLinks = 0
    /// 正挂着的 send。
    public var parkedSends = 0
    /// 正挂着的 connect。
    public var pendingConnects = 0
    /// 等时延到点的数据块。
    public var queuedChunks = 0
    /// 装饰器自己挂着的定时器。
    public var timers = 0
    /// 装饰器内部还在跑的转发任务。
    public var relays = 0

    public init() {}

    public var isQuiet: Bool { self == FaultCensus() }

    public var description: String {
        "监听口 \(listeners)，未关连接 \(unclosedLinks)，未释放连接 \(retainedLinks)，挂起的 send \(parkedSends)，"
            + "挂起的 connect \(pendingConnects)，排队数据块 \(queuedChunks)，定时器 \(timers)，转发任务 \(relays)"
    }
}

// MARK: - 断网之后怎么接上

/// 没送到的数据由发的那一头重传：第一次在发出之后 `first`，之后每次的间隔加倍（封顶 `maximumInterval`）。
///
/// 默认值是测试台上在真接收端那一侧抓包量到的：未确认的包在发出之后
/// 累计 0.21、0.63、1.47、3.15、6.52 秒各重传一次，再下一次要到 13.2 秒——比车机 10 秒的判死时限还晚。
/// 所以断网时长落在某条连接的 6.52 秒那一次之后一点点时，这条连接要到 13 秒多才接得上，而另一条连接的
/// 那一次重传要是恰好落在网络恢复之后，它当场就活了：同一次断网，各条连接接上的时刻可以差出好几秒。
public struct RetransmissionSchedule: Sendable, Equatable {
    public var first: TimeSpan
    public var maximumInterval: TimeSpan

    public init(first: TimeSpan = .milliseconds(210), maximumInterval: TimeSpan = .seconds(120)) {
        self.first = first
        self.maximumInterval = maximumInterval
    }

    /// 数据在 `sentAt` 发出、一直没送到：不早于 `instant` 的下一次重传在什么时刻。
    /// （正好落在 `instant` 上的那一次算数：网络通的那一刻发出去的包过得去。）
    public func nextRetransmission(of sentAt: Instant, notBefore instant: Instant) -> Instant {
        var interval = max(1, first.nanos)
        var time = sentAt.nanos &+ interval
        while time < instant.nanos {
            interval = min(interval &* 2, max(interval, maximumInterval.nanos))
            time = time &+ interval
        }
        return Instant(nanos: time)
    }

    /// 数据在 `sentAt` 发出之后头 `count` 次重传的时刻。
    public func retransmissions(of sentAt: Instant, count: Int) -> [Instant] {
        var times: [Instant] = []
        var next = Instant(nanos: sentAt.nanos)
        for _ in 0..<max(0, count) {
            next = nextRetransmission(of: sentAt, notBefore: Instant(nanos: next.nanos &+ 1))
            times.append(next)
        }
        return times
    }
}

/// 网络恢复之后，已有的连接上断网期间没送到的数据什么时候接上。
public enum OutageRecovery: Sendable, Equatable {
    /// 网络一通就接上。
    case immediate
    /// 照真 TCP：每条连接、每个方向各算各的。这个方向上有数据在断网期间没送到的，要等到发的那一头
    /// 下一次重传才接上（重传的时刻从最早那块没送到的数据发出时算起）；在那之前这个方向上新发的数据排在它后面。
    /// 这个方向上没有数据在途的，网络一通就是通的。新建的连接不受影响。
    case atNextRetransmission(RetransmissionSchedule = RetransmissionSchedule())
}

// MARK: - 宽限期没人拨钟时的兜底

/// 没人拨钟时，被取消的 send 的宽限期由台子自己收场：多久看一眼钟、连着几眼读数没动才算（都是真时间）。
/// 为什么要有、触发时会怎样，见文件开头。
public struct GraceBackstop: Sendable, Equatable {
    /// 多久看一眼钟。
    public var tick: TimeSpan
    /// 读数连着这么多眼没动，就当宽限期满。
    public var quietTicks: Int

    public init(tick: TimeSpan, quietTicks: Int) {
        self.tick = tick
        self.quietTicks = quietTicks
    }

    /// 平时用的：四分之一秒看一眼，连着 12 眼（3 秒）没动才算。比用例自己的真时间等待（多数 10–30 秒）短，
    /// 比「机器忙、用例两句之间隔了一会儿」长得多；进程被挤得跑不动时这只表也跟着慢。
    public static let standard = GraceBackstop(tick: .milliseconds(250), quietTicks: 12)

    /// 不起真时间的那只表（`tick` 为 0），由用例自己一眼一眼喂（`GraceTimer.look()`）：核这只表的规矩时不靠真时间。
    static func handFed(quietTicks: Int) -> GraceBackstop {
        GraceBackstop(tick: TimeSpan(nanos: 0), quietTicks: quietTicks)
    }
}

/// 一眼一眼看钟：读数连着 `quietTicks` 眼没动才算「没人拨钟」，动过一次就从头数。不带定时器，谁来喂都行。
struct FrozenClockWatch {
    private var last: Int64
    private var quiet = 0
    private let quietTicks: Int

    init(reading: Int64, quietTicks: Int) {
        last = reading
        self.quietTicks = max(1, quietTicks)
    }

    /// 又看了一眼，读数是 `reading`。返回 true：已经连着 `quietTicks` 眼没动。
    mutating func tick(reading: Int64) -> Bool {
        if reading != last {
            last = reading
            quiet = 0
            return false
        }
        quiet += 1
        return quiet >= quietTicks
    }
}

/// 被取消的 send 的宽限闹钟：挂在 `clock` 上；外加真时间的那只表（见 `FrozenClockWatch`）。钟走到点、或者表说
/// 「没人拨钟」，哪个先来就调 `expire`（参数说是不是表叫的）；`expire` 自己得经得起被叫两次。`cancel()` 两样都撤。
final class GraceTimer: CancelToken, @unchecked Sendable {
    private static let queue = DispatchQueue(label: "castlink.simulation.grace-backstop")

    private let clock: any TimeSource
    private let expire: @Sendable (_ byBackstop: Bool) -> Void
    private let lock = NSLock()
    private var onClock: (any CancelToken)?
    private var ticker: (any DispatchSourceTimer)?
    private var watch: FrozenClockWatch
    private var done = false

    /// 还挂着（没到点、没被撤）。
    var isPending: Bool { lock.withLock { !done } }

    init(
        on clock: any TimeSource, after grace: TimeSpan, backstop: GraceBackstop,
        expire: @escaping @Sendable (_ byBackstop: Bool) -> Void
    ) {
        self.clock = clock
        self.expire = expire
        watch = FrozenClockWatch(reading: clock.now().nanos, quietTicks: backstop.quietTicks)
        let token = clock.schedule(after: grace) { [weak self] in self?.finish(byBackstop: false) }
        // 真时间的那只表。`tick` 为 0 时不起（用例自己喂，见 `GraceBackstop.handFed`）。
        var source: (any DispatchSourceTimer)?
        if backstop.tick.nanos > 0 {
            let made = DispatchSource.makeTimerSource(queue: Self.queue)
            let interval = DispatchTimeInterval.nanoseconds(Int(backstop.tick.nanos))
            made.schedule(deadline: .now() + interval, repeating: interval)
            made.setEventHandler { [weak self] in self?.look() }
            source = made
        }
        let alreadyDone = lock.withLock { () -> Bool in
            if !done {
                onClock = token
                ticker = source
            }
            return done
        }
        // 没起跑过的表不能直接扔（起跑前撤掉会出事）：先起跑。挂上的那一下钟就已经到点了的，两样都不留。
        source?.resume()
        if alreadyDone {
            token.cancel()
            source?.cancel()
        }
    }

    deinit {
        // 没撤就被放掉的：钟上那只和真时间的那只表都不留（钟上那只留着的话到点是空响，可用例数闹钟时会数到它）。
        cancel()
    }

    func cancel() {
        let (token, source) = lock.withLock { () -> ((any CancelToken)?, (any DispatchSourceTimer)?) in
            done = true
            defer {
                onClock = nil
                ticker = nil
            }
            return (onClock, ticker)
        }
        token?.cancel()
        source?.cancel()
    }

    /// 看一眼钟。真时间的那只表每一拍调一次；用例自己喂的时候直接调它。
    func look() {
        let reading = clock.now().nanos
        let frozen = lock.withLock { !done && watch.tick(reading: reading) }
        if frozen { finish(byBackstop: true) }
    }

    private func finish(byBackstop: Bool) {
        let first = lock.withLock { () -> Bool in
            defer { done = true }
            return !done
        }
        cancel()
        if first { expire(byBackstop) }
    }
}

// MARK: - Fabric

public final class FaultInjectingFabric: TransportFabric, @unchecked Sendable {
    private let base: any TransportFabric
    private let clock: any TimeSource
    private let seed: UInt64
    private let lock = NSLock()

    private var rules: [(selector: LinkSelector, faults: LinkFaults)] = []
    private var connectRules: [ConnectRule] = []
    private var ordinals: [String: Int] = [:]
    private var links: [FaultyLink] = []
    private var listeners = 0
    private var listenerRelays = 0
    private var pendingConnects = 0
    /// 正石沉大海的连接请求。
    private var swallowed: [SwallowedConnect] = []
    /// 整张网正断着（`beginOutage()` 到 `endOutage()` 之间）。
    private var outage = false
    private var outageConnects = OutageConnects.swallowed
    private var failedConnects: [(endpoint: String, error: TransportError)] = []
    private var saysWhyNotConnected = false
    private let whyNotConnected = TransportConnectFailureLedger()
    private var connectTimeoutStorage = TimeSpan.seconds(10)
    private var graceBackstopStorage = GraceBackstop.standard
    private var graceBackstopCount = 0

    /// 说不说得出「上一次没连上是因为什么」（`lastConnectFailure`）。真的套接字说得出，内存网络说不出——默认照
    /// 内存网络的样子不说（nil），原有的用例不受影响。开了它，每一次 `connect` 的下落都记下来：
    /// - 放行了、里层连不上（那个端点没人听）：对面明确拒了（`refused`）；
    /// - 石沉大海等满了时限（整张网断着，或者 `swallowConnects`）：没回音（`timedOut`）；
    /// - 被 `failConnects` 拦下的：给的错误是 `timedOut` 记没回音，别的一律记到不了（`unreachable`）——要摆
    ///   「对面明确拒了」，就让那个端点真的没人听；
    /// - 连上了：把那个端点的划掉。
    ///
    /// 亿连宿拿「对面明确拒了」办事（留着晚关的连接那一下就关），所以这几种得分得开：断着网的时候连不上不是
    /// 「拒了」。
    public var reportsWhyNotConnected: Bool {
        get { lock.withLock { saysWhyNotConnected } }
        set { lock.withLock { saysWhyNotConnected = newValue } }
    }

    public func lastConnectFailure(to endpoint: TransportEndpoint) -> TransportConnectFailure? {
        reportsWhyNotConnected ? whyNotConnected.last(endpoint) : nil
    }

    /// 没人拨钟时宽限期由台子自己收场的门限。此后建立的连接用它（已建好的不变）。
    public var graceBackstop: GraceBackstop {
        get { lock.withLock { graceBackstopStorage } }
        set { lock.withLock { graceBackstopStorage = newValue } }
    }

    /// 台子自己把宽限期收了场的次数（没人拨钟，见文件开头）。用例在等被取消的任务收尾时接着拨钟，这个数就是 0。
    public var graceBackstops: Int { lock.withLock { graceBackstopCount } }

    /// 兜底触发时说的那一句的开头。门禁和长压按它数。
    public static let frozenClockNotice = "[假链路] 没人拨钟"

    /// 兜底触发时那一句话交给谁。默认往标准错误打一行；核兜底本身的用例换成自己收着，免得每一遍都在日志里
    /// 留下一句「没人拨钟」。
    public var graceBackstopNotice: @Sendable (String) -> Void {
        get { lock.withLock { graceBackstopNoticeStorage } }
        set { lock.withLock { graceBackstopNoticeStorage = newValue } }
    }
    private var graceBackstopNoticeStorage: @Sendable (String) -> Void = { line in
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    fileprivate func graceEndedByBackstop(
        _ link: LinkID, _ what: String, grace: TimeSpan, backstop: GraceBackstop
    ) {
        let notice = lock.withLock { () -> @Sendable (String) -> Void in
            graceBackstopCount += 1
            return graceBackstopNoticeStorage
        }
        let waited = Double(backstop.tick.nanos) * Double(backstop.quietTicks) / 1_000_000_000
        notice(
            "\(Self.frozenClockNotice)：连接 \(link) 上\(what)被取消了，在等宽限期（\(grace.nanos / 1_000_000) 毫秒，"
                + "挂在给台子的那只钟上），那只钟的读数 \(String(format: "%.2f", waited)) 秒真时间没动。台子当宽限期满了，"
                + "照到时还卡着处理——原来会一直等下去。等被取消的任务收尾的时候接着拨钟，就不会走到这里。")
    }

    private struct ConnectRule {
        enum Kind { case fail(TransportError), swallow, proxy(TimeSpan) }
        var endpoint: String?
        var remaining: Int?
        var kind: Kind
    }

    /// - Parameters:
    ///   - clock: 时延、限速、停滞时限都按它走。给虚拟时钟则由用例推进，给真实时钟则按真实时间。
    ///   - seed: 随机量的种子。同一个种子、同样的建连次序，分块与抖动完全一样。
    public init(_ base: any TransportFabric, clock: any TimeSource, seed: UInt64 = 1) {
        self.base = base
        self.clock = clock
        self.seed = seed
        serial = LiveFabrics.shared.add(self)
    }

    /// 这张假链路在本进程里是第几张（从 1 起），给 `describeLiveFabrics` 认它用。
    private var serial = 0

    /// 本进程里此刻还活着的每一张假链路上卡着什么：挂着的 send、挂着的 connect，以及没收尾干净的连接各剩什么。
    /// 给用例卡住时的现场用（`StallWatch`）。一张都没有回 nil。
    public static func describeLiveFabrics() -> String? {
        let fabrics = LiveFabrics.shared.alive()
        guard !fabrics.isEmpty else { return nil }
        return fabrics.map { fabric in
            let census = fabric.census
            var text =
                "假链路 #\(fabric.serial)：挂着的 send \(census.parkedSends)，挂着的 connect \(census.pendingConnects)"
            text += "，排着队的数据块 \(census.queuedChunks)，没关的连接 \(census.unclosedLinks)"
            let leftovers = fabric.leftovers()
            if census.parkedSends + census.pendingConnects > 0, !leftovers.isEmpty {
                text += "（" + leftovers.prefix(6).joined(separator: "；") + "）"
            }
            return text
        }.joined(separator: "\n")
    }

    // MARK: 规则

    /// 此后建立的连接里，选中的那些套用这份故障。后加的规则优先。
    public func inject(_ faults: LinkFaults, on selector: LinkSelector = .all) {
        lock.withLock { rules.append((selector, faults)) }
    }

    /// 撤掉全部规则（已建好的连接不受影响）。
    public func clearFaults() {
        lock.withLock {
            rules.removeAll()
            connectRules.removeAll()
        }
    }

    /// 连不上：此后连向该端点（nil = 任何端点）的前 `times` 次（nil = 每一次）直接抛错。
    public func failConnects(
        to endpoint: String? = nil, times: Int? = nil, with error: TransportError = .refused
    ) {
        lock.withLock {
            connectRules.append(ConnectRule(endpoint: endpoint, remaining: times, kind: .fail(error)))
        }
    }

    /// 对端不应答：连接请求石沉大海，挂满 `connectTimeout` 抛 `timedOut`。
    public func swallowConnects(to endpoint: String? = nil, times: Int? = nil) {
        lock.withLock {
            connectRules.append(ConnectRule(endpoint: endpoint, remaining: times, kind: .swallow))
        }
    }

    /// 网络回来了：不再让连接请求石沉大海；正挂着的那些（还没等满时限的）接着去连——
    /// 真套接字上，连接请求会重传，网络一通就连上了，不必等满时限再重来。
    public func stopSwallowingConnects() {
        let waiting = lock.withLock { () -> [SwallowedConnect] in
            connectRules.removeAll { rule in
                if case .swallow = rule.kind { return true }
                return false
            }
            defer { swallowed.removeAll() }
            for connect in swallowed { connect.letThrough = true }
            return swallowed
        }
        for connect in waiting { connect.signal.fire() }
    }

    /// 断网期间发起的连接请求，网络恢复时怎么办。
    public enum PendingConnects: Sendable {
        /// 接着连上（真套接字会重传连接请求，网络一通就连上了）。
        case goThrough
        /// 救不回来：各自等满自己的时限再失败（测试台上量到过这种）。
        case stayStuck
    }

    /// 断网期间本端关掉的连接，对端什么时候知道。
    public enum OutageCloses: Sendable {
        /// 网络恢复时对端看到它断开（系统套接字会重传结束通知）。
        case reachPeerOnRecovery
        /// 结束通知发不出去，也不再重发：对端永远收不到，在它看来连接还在，直到 `FaultyLink.releasePeer()`。
        /// 真机上量到的（系统自己那套网络栈，地址还没配回来时关连接）。
        case neverReachPeer
    }

    /// 断网期间发起的连接请求怎么办。
    public enum OutageConnects: Sendable {
        /// 石沉大海：连接请求丢在路上，`connect` 挂着（真 Wi-Fi 上是这样）。网络恢复时这些请求的下落见 `PendingConnects`。
        case swallowed
        /// 当场连上一个转发层：发给它的都被吃掉、什么也收不到，过了 `givesUpAfter` 它把连接关掉。
        /// 经模拟器的端口转发去连车机就是这样（测试台上量到的）：
        /// 转发层就在本机，连接当场就成；它往里连不通，几秒后放手。网络恢复救不了已经连到它身上的连接，
        /// 恢复之后新发起的才连到真的对端。
        case acceptedByProxy(givesUpAfter: TimeSpan)
    }

    /// 断网，但连接都还在（两头都没放弃）。已有的每条连接：发出去的先进缓冲（`blackholeBufferBytes`，满了之后
    /// send 挂住）、对端发来的到不了、对端关没关也看不见。断网期间发起的连接请求石沉大海（或者按 `connects`
    /// 连到一个转发层上），接进来的连接同样先断着。
    /// `endOutage()` 之后攒着的数据两个方向都按序补上，一个字节不丢——真 TCP 在几秒的断网之后就是这样接上的。
    /// 和黑洞（`cutAll(.blackhole)`）的区别：黑洞里的连接再也恢复不了。
    ///
    /// - Parameter closes: 断网期间本端关掉的连接，对端什么时候知道（见 `OutageCloses`）。只管此刻已有的连接。
    public func beginOutage(
        connects: OutageConnects = .swallowed, closes: OutageCloses = .reachPeerOnRecovery
    ) {
        let all = lock.withLock { () -> [FaultyLink] in
            outage = true
            outageConnects = connects
            return links
        }
        for link in all { link.beginOutage(closes: closes) }
    }

    /// 网络恢复：攒着的数据按序补上（本端在断网期间关掉的连接，对端这时才看到它断开）。
    ///
    /// - Parameter recovery: 攒着的数据什么时候补上：当场，还是等到各条连接各个方向的下一次重传
    ///   （见 `OutageRecovery`）。后一种下，返回时可能还有连接没接上；用例拨钟到它的重传时刻才接上，
    ///   那个时刻用 `FaultyLink.oldestUndelivered(_:)` 和 `RetransmissionSchedule` 算得出来。
    ///
    /// 先让已有的连接接上，再放行挂着的连接请求。原来反着：请求先放行、连接后一条一条接上——中间那一小段里
    /// 「网通了」和「这条连接还断着」同时成立，这是台子自己的先后，不对应真网络上的任何事。被测代码要是在这
    /// 一小段里关一条旧连接，会被当成断网期间关的（`neverReachPeer` 时对端永远收不到）：亿连宿在「邀请口被
    /// 车机明确拒了」的那一下关留着的连接，被拒是放行之后当场就有的结论，比旧连接接上还快，挤着跑 30 遍里
    /// 9 遍关闭没送到车机（`HotspotDropReplayTests`）。真网络上能被拒就说明包走得通，这时候关，
    /// 结束通知发得出去。
    public func endOutage(
        pendingConnects: PendingConnects = .goThrough, recovery: OutageRecovery = .immediate
    ) async {
        for link in lock.withLock({ links }) { await link.endOutage(recovery: recovery) }
        let (all, waiting) = lock.withLock { () -> ([FaultyLink], [SwallowedConnect]) in
            outage = false
            guard pendingConnects == .goThrough else { return (links, []) }
            defer { swallowed.removeAll() }
            for connect in swallowed { connect.letThrough = true }
            return (links, swallowed)
        }
        // 上面那一遍和「不再断着」之间新接进来的连接也接上（接上过的再来一遍什么都不做）。
        for link in all { await link.endOutage(recovery: recovery) }
        for connect in waiting { connect.signal.fire() }
    }

    /// 对端不应答时 connect 等多久（真适配器默认 10 秒）。
    public var connectTimeout: TimeSpan {
        get { lock.withLock { connectTimeoutStorage } }
        set { lock.withLock { connectTimeoutStorage = newValue } }
    }

    // MARK: 运行中操作

    /// 建立过的连接（按建立次序），可逐条操作：断开、卡住、恢复。
    public func links(_ selector: LinkSelector = .all) -> [FaultyLink] {
        lock.withLock { links }.filter { selector.matches($0.id) }
    }

    /// 整条链路掉线：此刻还活着的连接全部按同一种方式断掉。
    public func cutAll(_ style: LinkFaults.CutStyle) async {
        for link in links() { await link.cut(style) }
    }

    /// 忘掉已经收尾干净的连接（关了、放了、内部任务也停了），长跑时免得记录越积越多。
    public func forgetFinishedLinks() {
        lock.withLock { links.removeAll { $0.isFinished } }
    }

    // MARK: 观测

    public var census: FaultCensus {
        let (snapshot, listeners, relays, connects) = lock.withLock {
            (links, self.listeners, listenerRelays, pendingConnects)
        }
        var census = FaultCensus()
        census.listeners = listeners
        census.relays = relays
        census.pendingConnects = connects
        census.timers = connects
        for link in snapshot { link.addTo(&census) }
        return census
    }

    /// 每条连接的收发计数与结局，按建立次序。
    public func summary() -> [LinkSummary] {
        lock.withLock { links }.map(\.summary)
    }

    /// 还没收尾干净的连接各剩什么。清点不为 0 时用它定位。
    public func leftovers() -> [String] {
        lock.withLock { links }.compactMap(\.leftovers)
    }

    /// 被规则拦下的连接请求，按发生次序。
    public var rejectedConnects: [(endpoint: String, error: TransportError)] {
        lock.withLock { failedConnects }
    }

    /// 等到装饰器手里什么都不剩（或超时），返回最后一次看到的清点结果。
    /// 释放与任务收尾都是异步的，所以给一点时间；超时仍不为 0 的那一项就是漏掉的。
    public func settledCensus(timeoutNanos: UInt64 = 2_000_000_000) async -> FaultCensus {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanos
        var current = census
        while !current.isQuiet, DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
            current = census
        }
        return current
    }

    // MARK: TransportFabric

    public func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await connect(to: endpoint) { try await self.base.connect(to: endpoint) }
    }

    public func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
        try await connect(to: endpoint) { try await self.base.connect(to: endpoint, route: route) }
    }

    private func connect(
        to endpoint: TransportEndpoint, through dial: () async throws -> any Transport
    ) async throws -> any Transport {
        // 已经被取消的任务不去连（真适配器当场抛，连套接字都不建）。
        try Task.checkCancellation()
        let proxy: OutageProxy?
        do {
            proxy = try await gateConnect(endpoint)
        } catch let error as TransportError {
            // 被拦下的：等满时限的是没回音；`failConnects` 给的别的错误一律算到不了。
            whyNotConnected.failed(
                endpoint, TransportConnectFailure(reason: error == .timedOut ? .timedOut : .unreachable))
            throw error
        }
        if let proxy {
            whyNotConnected.connected(endpoint)
            return await wrap(proxy, endpoint: endpoint.id, role: .dialed, heldDuringOutage: false)
        }
        let dialed: any Transport
        do {
            dialed = try await dial()
        } catch let error as TransportError {
            // 放行了、里层连不上：内存网络上只有一种——那个端点没人听。
            let reason: TransportConnectFailure.Reason
            switch error {
            case .refused: reason = .refused
            case .timedOut: reason = .timedOut
            case .addressInUse: reason = .addressInUse
            case .closed: reason = .other
            }
            whyNotConnected.failed(endpoint, TransportConnectFailure(reason: reason))
            throw error
        }
        whyNotConnected.connected(endpoint)
        return await wrap(dialed, endpoint: endpoint.id, role: .dialed)
    }

    public func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        let inner = try base.listen(on: endpoint)
        lock.withLock {
            listeners += 1
            listenerRelays += 1
        }
        // 端口交给系统分配的（写的是 0）：之后按实际的端口认这个口上接进来的连接。
        var name = endpoint.id
        if let colon = name.lastIndex(of: ":"), name[name.index(after: colon)...] == "0" {
            name = "\(name[..<colon]):\(inner.port)"
        }
        return FaultyListener(inner, endpoint: name, fabric: self)
    }

    // MARK: 内部

    /// 放行（返回 nil）、拦下（抛错），或者交给断网时的转发层（返回它，调用方就拿它当连上的连接）。
    private func gateConnect(_ endpoint: TransportEndpoint) async throws -> OutageProxy? {
        let (verdict, timeout) = lock.withLock { () -> (ConnectRule.Kind?, TimeSpan) in
            // 整张网断着：连接请求石沉大海，或者连到转发层上。
            if outage {
                switch outageConnects {
                case .swallowed: return (.swallow, connectTimeoutStorage)
                case .acceptedByProxy(let patience): return (.proxy(patience), connectTimeoutStorage)
                }
            }
            for index in connectRules.indices.reversed() {
                let rule = connectRules[index]
                guard rule.endpoint == nil || rule.endpoint == endpoint.id else { continue }
                if let remaining = rule.remaining {
                    guard remaining > 0 else { continue }
                    connectRules[index].remaining = remaining - 1
                }
                return (rule.kind, connectTimeoutStorage)
            }
            return (nil, connectTimeoutStorage)
        }
        switch verdict {
        case nil:
            return nil
        case .proxy(let patience):
            return OutageProxy(clock: clock, givesUpAfter: patience)
        case .fail(let error):
            lock.withLock { failedConnects.append((endpoint.id, error)) }
            throw error
        case .swallow:
            let connect = SwallowedConnect()
            // 三种结局：等满时限、网络回来了被放行、调用方的任务被取消。
            // **先排时限的闹钟、再记数。**用例拿「挂着的 connect 有 1 个」（`census.pendingConnects`）当记号去拨钟：
            // 记了数、闹钟还没排上的那一小段里钟被拨走的话，时限就从拨过之后的时刻起算，到点不响（整包八路
            // 挤三核撞到一遍：用例拨了 3 秒再拨 7 秒，钟在 10 秒，闹钟排在 13 秒）。给用例当记号的数，要在它代表
            // 的那件事做完之后才加。
            let timer = clock.schedule(after: timeout) { connect.signal.fire() }
            lock.withLock {
                pendingConnects += 1
                swallowed.append(connect)
            }
            let settled = await connect.signal.wait()
            timer.cancel()
            let letThrough = lock.withLock { () -> Bool in
                pendingConnects -= 1
                swallowed.removeAll { $0 === connect }
                return connect.letThrough
            }
            // 调用方的任务被取消：不再等，对齐真适配器。
            guard settled else { throw CancellationError() }
            if letThrough { return nil }
            lock.withLock { failedConnects.append((endpoint.id, .timedOut)) }
            throw TransportError.timedOut
        }
    }

    fileprivate func wrap(
        _ transport: any Transport, endpoint: String, role: LinkID.Role, heldDuringOutage: Bool = true
    ) async -> any Transport {
        let (id, faults) = lock.withLock { () -> (LinkID, LinkFaults) in
            let key = "\(role.rawValue) \(endpoint)"
            let ordinal = ordinals[key, default: 0]
            ordinals[key] = ordinal + 1
            let id = LinkID(endpoint: endpoint, role: role, ordinal: ordinal)
            let faults = rules.last(where: { $0.selector.matches(id) })?.faults ?? .none
            return (id, faults)
        }
        var continuation: AsyncStream<Data>.Continuation!
        let incoming = AsyncStream<Data> { continuation = $0 }
        let backstop = graceBackstop
        let link = FaultyLink(
            id: id, base: transport, faults: faults, clock: clock, seed: Self.mix(seed, id),
            inbound: continuation, graceBackstop: backstop,
            graceEndedByBackstop: { [weak self] what, grace in
                self?.graceEndedByBackstop(id, what, grace: grace, backstop: backstop)
            })
        let inOutage = lock.withLock { () -> Bool in
            links.append(link)
            return outage
        }
        // 断网期间建起来的连接（对端连进来的）同样先断着。连到转发层上的不算：那是一条通着的连接，只是对面没人。
        if inOutage, heldDuringOutage { link.beginOutage() }
        await link.start()
        return FaultyTransport(incoming: incoming, link: link)
    }

    fileprivate func listenerClosed() {
        lock.withLock { listeners -= 1 }
    }

    fileprivate func listenerRelayEnded() {
        lock.withLock { listenerRelays -= 1 }
    }

    /// 每条连接自己的种子：总种子与连接身份混在一起（FNV-1a）。
    private static func mix(_ seed: UInt64, _ id: LinkID) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325 ^ seed
        for byte in "\(id.role.rawValue) \(id.endpoint) \(id.ordinal)".utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return hash
    }
}

// MARK: - 监听器

/// 被装饰的监听器。接进来的连接先排在这里，使用方来取才交出去（相当于内核的等待队列）；
/// 监听器关闭时还没被取走的连接一并关掉——真套接字上，没被 accept 的连接在监听口关闭时会被复位。
final class FaultyListener: TransportListener, @unchecked Sendable {
    let connections: AsyncStream<any Transport>
    private let base: any TransportListener
    private let fabric: FaultInjectingFabric
    private let backlog: AcceptBacklog
    private let relay: Task<Void, Never>

    var port: UInt16 { base.port }

    init(_ base: any TransportListener, endpoint: String, fabric: FaultInjectingFabric) {
        self.base = base
        self.fabric = fabric
        let backlog = AcceptBacklog()
        self.backlog = backlog
        connections = AsyncStream(unfolding: { await backlog.next() })
        let accepted = base.connections
        relay = Task { [fabric] in
            for await transport in accepted {
                let wrapped = await fabric.wrap(transport, endpoint: endpoint, role: .accepted)
                if !backlog.offer(wrapped) { await wrapped.close() }
            }
            fabric.listenerRelayEnded()
        }
    }

    func close() async {
        guard let waiting = backlog.close() else { return }
        await base.close()
        relay.cancel()
        // 转发任务手上可能正拿着一条刚接进来、还没来得及排进队里的连接：等它把这一条处理完（队已经关了，排不进去，
        // 它自己会关掉）。不等的话，`close()` 返回的那一刻这条连接还悬在半路——既不在队里、也没交给使用方、
        // 也还没关——「监听口关了，什么都不剩」对调用方就不成立（机器忙的时候撞得到）。
        await relay.value
        for transport in waiting { await transport.close() }
        fabric.listenerClosed()
    }
}

// MARK: - 连接

/// 交给使用方的连接对象。它被释放的那一刻，清点里的「未释放连接」减一。
final class FaultyTransport: Transport, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    private let link: FaultyLink

    init(incoming: AsyncStream<Data>, link: FaultyLink) {
        self.incoming = incoming
        self.link = link
    }

    func send(_ data: Data) async throws { try await link.send(data) }
    func close() async { await link.closeByOwner() }
    var peerAddress: String? { link.peerAddress }
    var establishedOrder: UInt64? { link.establishedOrder }

    deinit { link.ownerReleased() }
}

/// 一条被装饰的连接：既是故障的执行者，也是用例在运行中操作它的把手。
public final class FaultyLink: @unchecked Sendable {
    public let id: LinkID
    /// 里层连接报的对端地址，原样转出去。
    var peerAddress: String? { base.peerAddress }
    /// 里层连接是第几条建起来的，原样转出去。
    var establishedOrder: UInt64? { base.establishedOrder }
    private let base: any Transport
    private let clock: any TimeSource
    private let inbound: AsyncStream<Data>.Continuation
    private let gate = SendGate()
    private let graceBackstop: GraceBackstop
    private let graceEndedByBackstop: @Sendable (_ what: String, _ grace: TimeSpan) -> Void
    /// 这把锁没有任何取消回调会拿（入站流、转发流都不设 `onTermination`；send 等待被取消是等待返回之后
    /// 在任务里处理的），所以持着它往流里送东西、结束流不会和取消互相等死。给它加取消回调之前先改这些地方
    /// （`python3 Tools/ci/audit-locks.py` 列得出来）。
    private let lock = NSLock()

    private var faults: LinkFaults
    private var outboundRandom: SplitMix64
    private var inboundRandom: SplitMix64
    private var counts: LinkSummary
    private var cutDone = false

    private var ownerClosed = false
    private var ownerHolds = true
    /// 两个方向都作废（复位、停滞超时）。
    private var dead = false
    /// 已读到对端结束。
    private var peerEnded = false
    private var blackholed = false
    private var blackholeBudget = 0
    /// 断网中、但连接没断：两个方向的数据都先攒着，恢复后按序补上（见 `beginOutage()`）。
    private var inOutage = false
    /// 这个方向的数据此刻过不去、先攒着：断网中两个方向都是；网络回来之后，还在等发的那一头下一次重传的
    /// 那个方向仍然是（见 `endOutage(recovery:)`）。
    private var outboundHeld = false
    private var inboundHeld = false
    /// 这个方向上最早那块还没送到的数据是什么时候发的（时间源的纳秒）；没有数据在途时为 nil。
    private var outboundHeldSince: Int64?
    private var inboundHeldSince: Int64?
    /// 网络回来之后等重传的闹钟（各方向至多一个）。
    private var outboundRecoveryTimer: (any CancelToken)?
    private var inboundRecoveryTimer: (any CancelToken)?
    /// 断网期间还能「发成功」多少字节（内核发送缓冲）。
    private var outageBudget = 0
    /// 现在的出站停滞是断网期间缓冲满了造成的：网络恢复时自己解开。
    private var stalledByOutage = false
    /// 断网期间对端关了它那一头：这件事要到网络恢复才看得见。
    private var peerEndedDuringOutage = false
    /// 断网期间本端关它，结束通知到不了对端、也不再重发（见 `OutageCloses.neverReachPeer`）。
    private var closesLostInOutage = false
    /// 已经交给出站转发任务、它还没落到底层的块数。
    private var wirePending = 0
    /// 入站静默：对端发来的不再上交，流也不结束。
    private var silenced = false
    /// 出站停滞：对端不读。
    private var stalled = false
    private var baseClosed = false

    private var parkedSend: Parking?
    private var parkTimer: (any CancelToken)?
    /// 正在进行的这次 send 发现调用方被取消之后，宽限到什么时候（时间源的纳秒）。每次 send 开始时清掉。
    private var cancelDeadline: Int64?

    enum WireItem {
        case data(Data)
        case end
    }
    private var outboundQueue: [(due: Int64, item: WireItem)] = []
    private var inboundQueue: [(due: Int64, item: WireItem)] = []
    private var lastOutboundDue = Int64.min
    private var lastInboundDue = Int64.min
    private var queueTimers: [Int: any CancelToken] = [:]
    private var nextTimerID = 0
    private var wire: AsyncStream<WireItem>.Continuation?
    private var runningRelays = 0
    private var relay: Task<Void, Never>?

    init(
        id: LinkID, base: any Transport, faults: LinkFaults, clock: any TimeSource, seed: UInt64,
        inbound: AsyncStream<Data>.Continuation, graceBackstop: GraceBackstop = .standard,
        graceEndedByBackstop: @escaping @Sendable (_ what: String, _ grace: TimeSpan) -> Void = { _, _ in }
    ) {
        self.id = id
        self.base = base
        self.faults = faults
        self.clock = clock
        self.inbound = inbound
        self.graceBackstop = graceBackstop
        self.graceEndedByBackstop = graceEndedByBackstop
        outboundRandom = SplitMix64(seed: seed ^ 0x6F75_7462_6F75_6E64)
        inboundRandom = SplitMix64(seed: seed ^ 0x696E_626F_756E_6421)
        counts = LinkSummary(id: id)
    }

    // MARK: 把手（用例在运行中调用）

    /// 收发计数与结局。
    public var summary: LinkSummary { lock.withLock { counts } }

    /// 立刻断开。
    public func cut(_ style: LinkFaults.CutStyle) async {
        await apply(style)
    }

    /// 对端不再读：此后的 send 挂住，直到 `resumeSends()`，或挂满时限连接作废。
    public func stallSends() {
        lock.withLock { stalled = true }
    }

    /// 对端再收这么多字节就不读了：一次发送写到这里便卡在半路。
    public func stallSends(afterBytes extra: Int) {
        lock.withLock { faults.stallSendsAfterBytes = counts.bytesSent + max(0, extra) }
    }

    /// 对端恢复读取：挂着的 send 继续。
    public func resumeSends() {
        let waiter = lock.withLock { () -> Parking? in
            stalled = false
            faults.stallSendsAfterBytes = nil
            return takeParkedLocked()
        }
        waiter?.signal.fire()
    }

    /// 正排在前一次 send 后面、还没轮到的 send 调用数（用例据此等「已经排上队」，不靠睡一会儿去猜）。
    public var queuedSends: Int { gate.waitingCount }

    /// 对端又读了 `extra` 个字节，然后又不读了：挂着的 send 继续，再写这么多之后重新卡住。
    /// （先 `resumeSends()` 再 `stallSends(afterBytes:)` 是两步，被叫醒的 send 可能抢在第二步之前就写了。）
    public func resumeSends(thenStallAfterBytes extra: Int) {
        let waiter = lock.withLock { () -> Parking? in
            stalled = false
            faults.stallSendsAfterBytes = counts.bytesSent + max(0, extra)
            return takeParkedLocked()
        }
        waiter?.signal.fire()
    }

    /// 对端不再写：此后本端收不到数据，流也不结束。
    public func silenceInbound() {
        lock.withLock { silenced = true }
    }

    /// 这条连接断网了，但没有断开：两个方向的数据先攒着（出站最多攒 `blackholeBufferBytes`，满了之后 send 挂住），
    /// `endOutage()` 之后按序补上。已经作废、已经关掉、已经在黑洞里的连接不受影响。
    ///
    /// - Parameter closes: 断网期间本端关它，对端什么时候知道（见 `FaultInjectingFabric.OutageCloses`）。
    public func beginOutage(closes: FaultInjectingFabric.OutageCloses = .reachPeerOnRecovery) {
        let waiting = lock.withLock { () -> [any CancelToken] in
            guard !inOutage, !dead, !ownerClosed, !blackholed else { return [] }
            inOutage = true
            closesLostInOutage = closes == .neverReachPeer
            outboundHeld = true
            inboundHeld = true
            outageBudget = faults.blackholeBufferBytes
            // 上一次断网之后还在等重传的方向：网络又断了，那一次重传也过不去。最早那块数据是什么时候发的照旧记着，
            // 重传的节奏接着原来的走。
            defer {
                outboundRecoveryTimer = nil
                inboundRecoveryTimer = nil
            }
            return [outboundRecoveryTimer, inboundRecoveryTimer].compactMap { $0 }
        }
        waiting.forEach { $0.cancel() }
    }

    /// 传输的方向：出站是本端发给对端的，入站是对端发来的。
    public enum Direction: Sendable {
        case outbound
        case inbound
    }

    /// 这个方向上最早那块还没送到对面的数据是什么时候发的；没有数据在途时为 nil。
    /// 断网中、以及网络回来之后还在等重传的时候有值（见 `OutageRecovery.atNextRetransmission`）。
    public func oldestUndelivered(_ direction: Direction) -> Instant? {
        lock.withLock {
            (direction == .outbound ? outboundHeldSince : inboundHeldSince).map { Instant(nanos: $0) }
        }
    }

    /// 这个方向的数据此刻是不是过不去：断网中，或者网络回来了、还在等发的那一头下一次重传。
    public func isHeld(_ direction: Direction) -> Bool {
        lock.withLock { direction == .outbound ? outboundHeld : inboundHeld }
    }

    /// 网络恢复：攒着的数据两个方向都按序补上；断网期间对端关了的，这时才读到结束；
    /// 断网期间本端关了、作废了的，对端这时才看到断开。
    ///
    /// - Parameter recovery: 给 `.atNextRetransmission` 时，有数据在途的方向要等到下一次重传的时刻
    ///   （按 `clock` 计）才补上，没有数据在途的方向当场就通。
    public func endOutage(recovery: OutageRecovery = .immediate) async {
        let now = clock.now().nanos
        typealias After = (waiter: Parking?, peerEnded: Bool)
        let (wasOut, outbound, inbound, closeNow) = lock.withLock { () -> (Bool, After, After, Bool) in
            guard inOutage else { return (false, (nil, false), (nil, false), false) }
            inOutage = false
            // 和「不再断着」是同一步：这之后才到的入站数据直接上交，不会抢到攒着的前头。
            let outbound = resumeLocked(outbound: true, now: now, recovery: recovery)
            let inbound = resumeLocked(outbound: false, now: now, recovery: recovery)
            return (true, outbound, inbound, dead && !blackholed)
        }
        guard wasOut else { return }
        outbound.waiter?.signal.fire()
        if inbound.peerEnded { markPeerEnded() }
        // 断网期间作废的连接（停滞超时、发到一半被取消）：复位这时才到得了对端。
        if closeNow { await closeBase() }
    }

    /// 网络回来了，这个方向什么时候接上：当场，或者等到下一次重传。调用方持锁。返回放开锁之后要做的事。
    private func resumeLocked(
        outbound: Bool, now: Int64, recovery: OutageRecovery
    ) -> (waiter: Parking?, peerEnded: Bool) {
        guard case .atNextRetransmission(let schedule) = recovery,
            let since = outbound ? outboundHeldSince : inboundHeldSince
        else { return recoverLocked(outbound: outbound, now: now) }
        let due = schedule.nextRetransmission(of: Instant(nanos: since), notBefore: Instant(nanos: now)).nanos
        guard due > now else { return recoverLocked(outbound: outbound, now: now) }
        // 这只闹钟是替网络走的，不是被测代码的：虚拟时钟上不计入 `pendingCount`。
        let timer = FixtureClock(clock).schedule(after: TimeSpan(nanos: due - now)) { [weak self] in
            self?.retransmitted(outbound: outbound)
        }
        if outbound {
            outboundRecoveryTimer = timer
        } else {
            inboundRecoveryTimer = timer
        }
        return (nil, false)
    }

    /// 发的那一头的重传到了：这个方向接上。
    private func retransmitted(outbound: Bool) {
        let now = clock.now().nanos
        let after = lock.withLock { () -> (waiter: Parking?, peerEnded: Bool) in
            // 闹钟到点的同时网络又断了、连接没了：不算。
            guard !inOutage, !dead, (outbound ? outboundRecoveryTimer : inboundRecoveryTimer) != nil else {
                return (nil, false)
            }
            return recoverLocked(outbound: outbound, now: now)
        }
        after.waiter?.signal.fire()
        if after.peerEnded { markPeerEnded() }
    }

    /// 这个方向接上了：攒着的按序放行，之后的照常走。调用方持锁。返回放开锁之后要做的事。
    private func recoverLocked(outbound: Bool, now: Int64) -> (waiter: Parking?, peerEnded: Bool) {
        if outbound {
            guard outboundHeld else { return (nil, false) }
            outboundHeld = false
            outboundHeldSince = nil
            outboundRecoveryTimer = nil
            for index in outboundQueue.indices where outboundQueue[index].due == .max {
                outboundQueue[index].due = now
            }
            releaseLocked(upTo: now, outbound: true)
            guard stalledByOutage else { return (nil, false) }
            stalledByOutage = false
            stalled = false
            return (takeParkedLocked(), false)
        }
        guard inboundHeld else { return (nil, false) }
        inboundHeld = false
        inboundHeldSince = nil
        inboundRecoveryTimer = nil
        for index in inboundQueue.indices where inboundQueue[index].due == .max {
            inboundQueue[index].due = now
        }
        releaseLocked(upTo: now, outbound: false)
        defer { peerEndedDuringOutage = false }
        return (nil, peerEndedDuringOutage)
    }

    /// 黑洞里的连接，对端自己判活超时之后也会把它那一头关掉。用例据此替对端收尾。
    ///
    /// 使用方已经关了、只是还有数据在等重传的连接（见 `OutageRecovery.atNextRetransmission`）：对端放手之后
    /// 这些数据不用再送，一并丢掉——真套接字上是下一次重传换来一个复位。
    public func releasePeer() async {
        lock.withLock {
            if ownerClosed { dropQueuesLocked() }
        }
        await closeBase()
    }

    // MARK: 出站

    func send(_ data: Data) async throws {
        // 排在别的 send 后面等的时候被取消、宽限期内也没轮到：一个字节都没写，连接不受影响。
        let grace = lock.withLock { faults.cancelGrace }
        let entry = await gate.enter(clock: clock, grace: grace, backstop: graceBackstop) {
            [graceEndedByBackstop] in
            graceEndedByBackstop("一次还排着队的 send ", grace)
        }
        guard entry.entered else { throw CancellationError() }
        defer { gate.leave() }

        let index = lock.withLock { () -> Int in
            // 排队时就被取消了的，宽限期从那时算起，进了门不重新给。
            cancelDeadline = entry.cancelDeadline
            counts.sends += 1
            return counts.sends - 1
        }
        if let cut = pendingCut(), case .beforeSend(let target) = cut.at, target == index {
            await apply(cut.style)
        }

        var offset = data.startIndex
        while true {
            // 停滞超时作废的连接，本端随即把底层关掉（黑洞里的除外：结束通知发不出去；断网中的等网络恢复）。
            if lock.withLock({ dead && !blackholed && !inOutage }) { await closeBase() }
            guard lock.withLock({ !ownerClosed && !dead && !peerEnded }) else { throw TransportError.closed }
            guard offset < data.endIndex else { return }

            switch lock.withLock({ nextOutboundStepLocked(remaining: data.endIndex - offset) }) {
            case .cut(let style):
                await apply(style)
            case .park:
                if await waitWhileStalled() { continue }
                try await abandonSend()
            case .deliver(let count, let swallowed):
                let piece = Data(data[offset..<(offset + count)])
                offset += count
                if !swallowed { try await emit(piece) }
                let released = await pace(count)
                // 全部字节都已上线：这次 send 成功。此后连接再出什么事（对端回完话就关了），
                // 都不该回头算到这次 send 头上——真套接字上写进内核缓冲即返回成功。
                if offset == data.endIndex { return }
                if !released { try await abandonSend() }
            }
        }
    }

    /// 这次 send 已经轮到、正卡着（对端不收），调用它的任务被取消了（喊停），宽限期也过了。对齐真适配器：
    /// 连接作废、抛 `closed`——这一包一个字节都还没写出去的也一样。两个真适配器在这里都把连接收掉
    /// （`PosixTransportFabric` 的写循环看到这次发送被放弃就关掉写的那一头，`NWTransportFabric` 把整条连接
    /// 收掉）：写到哪儿了它们说不准，半截消息可能已经上线。早先这里对「一个字节都没写」的那种只抛
    /// `CancellationError`、连接照旧能用，比真的宽——收尾时接着在这条连接上发的每一句都要各等一个宽限期，
    /// 仿真里「点停止要等多久」因此偏大，所以向真的对齐了。
    /// 连接不受影响、抛 `CancellationError` 的只剩还排在别的 send 后面、没轮到的那一种（见 `send` 开头）。
    private func abandonSend() async throws -> Never {
        // 黑洞里的连接连结束通知也发不出去，所以不关底层；断网中的要等网络恢复（见 `endOutage()`）。
        if markDead(.reset), lock.withLock({ !blackholed && !inOutage }) { await closeBase() }
        throw TransportError.closed
    }

    private enum OutboundStep {
        case deliver(Int, swallowed: Bool)
        case cut(LinkFaults.CutStyle)
        case park
    }

    private func nextOutboundStepLocked(remaining: Int) -> OutboundStep {
        if stalled { return .park }
        if outboundHeld {
            // 断网（或者还在等重传）：写进（内核）缓冲就算发出去了；缓冲满了就挂住，等这个方向接上。
            if outageBudget <= 0 {
                stalled = true
                stalledByOutage = true
                return .park
            }
            let limit = min(remaining, outageBudget)
            outageBudget -= limit
            counts.bytesSent += limit
            return .deliver(limit, swallowed: false)
        }
        var limit = remaining
        if !cutDone, let cut = faults.cut, case .afterBytesSent(let target) = cut.at {
            let room = target - counts.bytesSent
            if room <= 0 { return .cut(cut.style) }
            limit = min(limit, room)
        }
        if let target = faults.stallSendsAfterBytes {
            let room = target - counts.bytesSent
            if room <= 0 {
                stalled = true
                return .park
            }
            limit = min(limit, room)
        }
        if blackholed {
            if blackholeBudget <= 0 {
                stalled = true
                return .park
            }
            limit = min(limit, blackholeBudget)
            blackholeBudget -= limit
            counts.bytesSent += limit
            return .deliver(limit, swallowed: true)
        }
        limit = min(limit, Self.chunkLimit(faults.outboundChunking, &outboundRandom))
        counts.bytesSent += limit
        return .deliver(limit, swallowed: false)
    }

    private static func chunkLimit(_ chunking: LinkFaults.Chunking, _ random: inout SplitMix64) -> Int {
        switch chunking {
        case .asIs: return Int.max
        case .fixed(let size): return max(1, size)
        case .random(let range): return max(1, random.next(in: range))
        }
    }

    /// 把一块数据送上线：没有时延就当场交给底层，有时延就排队等到点。
    /// 断网中的先攒着；出站已经在走转发任务的（有时延，或者断网恢复后还有攒着的没发完），接着排在它后面，次序不乱。
    private func emit(_ piece: Data) async throws {
        if lock.withLock({
            faults.latency.nanos > 0 || faults.jitter.nanos > 0 || outboundHeld || wire != nil
        }) {
            enqueue(.data(piece), outbound: true)
            return
        }
        do {
            try await base.send(piece)
        } catch {
            _ = markDead(.reset)
            throw TransportError.closed
        }
    }

    /// 对端发来的数据要不要先在时延里排着（出站那一头另看，见 `emit`）。
    private var hasInboundLatency: Bool {
        lock.withLock {
            faults.latency.nanos > 0 || faults.jitter.nanos > 0 || faults.inboundLatency.nanos > 0
        }
    }

    /// 限速：这几个字节按速率该占多久，就等多久（连接没了就不等了）。
    /// 返回 false 表示等的时候调用方的任务被取消了。
    private func pace(_ count: Int) async -> Bool {
        let nanos = lock.withLock { () -> Int64 in
            guard let rate = faults.bytesPerSecond, rate > 0 else { return 0 }
            return Int64(count) &* 1_000_000_000 / Int64(rate)
        }
        guard nanos > 0 else { return true }
        let parking = Parking()
        let parked = lock.withLock { () -> Bool in
            guard !dead, !ownerClosed else { return false }
            parkedSend = parking
            parkTimer = clock.schedule(after: TimeSpan(nanos: nanos)) { [weak self] in self?.wakeParked() }
            return true
        }
        guard parked else { return true }
        return await waitParked(parking)
    }

    /// 停滞：挂到恢复、关闭或作废为止；挂满时限连接作废。返回 false 表示挂着的时候调用方的任务被取消了。
    private func waitWhileStalled() async -> Bool {
        let parking = Parking()
        let parked = lock.withLock { () -> Bool in
            guard stalled, !dead, !ownerClosed else { return false }
            parkedSend = parking
            parkTimer = clock.schedule(after: faults.sendStallLimit) { [weak self] in self?.stallExpired() }
            return true
        }
        guard parked else { return true }
        return await waitParked(parking)
    }

    /// 等被放行。调用方的任务被取消之后再等一个宽限期：这期间被放行了照常返回 true；
    /// 到时还挂着才返回 false，并把自己从「挂着的 send」上摘下来、撤掉闹钟。
    ///
    /// 宽限期从这次 send 第一次发现被取消算起，一次 send 只有一个：限速时一块一块地等，不会每块重新算。
    private func waitParked(_ parking: Parking) async -> Bool {
        if await parking.signal.wait() { return true }
        let now = clock.now().nanos
        let remaining = lock.withLock { () -> Int64 in
            let deadline = cancelDeadline ?? now + faults.cancelGrace.nanos
            cancelDeadline = deadline
            return deadline - now
        }
        guard remaining > 0 else {
            abandonParked(parking)
            return !lock.withLock { parking.abandoned }
        }
        // 闹钟挂在给台子的那只钟上；没人拨钟的话另有真时间的那只表兜着（见文件开头）。
        let grace = lock.withLock { faults.cancelGrace }
        let timer = GraceTimer(on: clock, after: TimeSpan(nanos: remaining), backstop: graceBackstop) {
            [weak self] byBackstop in
            guard let self else { return }
            var account: (@Sendable () -> Void)?
            if byBackstop {
                let ended = self.graceEndedByBackstop
                account = { ended("一次正卡着的 send ", grace) }
            }
            self.abandonParked(parking, before: account)
        }
        await parking.signal.waitIgnoringCancellation()
        timer.cancel()
        return !lock.withLock { parking.abandoned }
    }

    /// 宽限期到了还挂着：放弃这次等待。已经被放行的不算。返回这一下是不是真把它放弃了。
    @discardableResult
    private func abandonParked(_ parking: Parking, before beforeLettingGo: (@Sendable () -> Void)? = nil)
        -> Bool
    {
        let abandoned = lock.withLock { () -> Bool in
            guard parkedSend === parking else { return false }
            parkedSend = nil
            parkTimer?.cancel()
            parkTimer = nil
            parking.abandoned = true
            return true
        }
        if abandoned {
            // 先记账、后放手（理由见 `SendGate.abandon`）。在锁外面叫。
            beforeLettingGo?()
            parking.signal.fire()
        }
        return abandoned
    }

    private func stallExpired() {
        let (waiter, task) = lock.withLock { () -> (Parking?, Task<Void, Never>?) in
            guard parkedSend != nil, stalled, !dead else { return (nil, nil) }
            dead = true
            if counts.fate == .open || counts.fate == .blackholed { counts.fate = .stallTimeout }
            dropQueuesLocked()
            return (takeParkedLocked(timerFired: true), relay)
        }
        guard let waiter else { return }
        inbound.finish()
        task?.cancel()
        waiter.signal.fire()
    }

    private func wakeParked() {
        lock.withLock { takeParkedLocked(timerFired: true) }?.signal.fire()
    }

    /// 取出挂着的 send 并撤掉它的定时器。调用方持锁。
    private func takeParkedLocked(timerFired: Bool = false) -> Parking? {
        guard let waiter = parkedSend else { return nil }
        parkedSend = nil
        if !timerFired { parkTimer?.cancel() }
        parkTimer = nil
        return waiter
    }

    // MARK: 入站

    func start() async {
        let incoming = base.incoming
        lock.withLock { runningRelays += 1 }
        let task = Task { [self] in
            for await chunk in incoming {
                await receive(chunk)
                if lock.withLock({ ownerClosed || dead || peerEnded }) { break }
            }
            baseEnded()
            lock.withLock { runningRelays -= 1 }
        }
        lock.withLock { relay = task }
        if let cut = pendingCut(), cut.at == .immediately { await apply(cut.style) }
    }

    private func receive(_ chunk: Data) async {
        let index = lock.withLock { () -> Int in
            counts.receives += 1
            return counts.receives - 1
        }
        if let cut = pendingCut(), case .beforeReceive(let target) = cut.at, target == index {
            await apply(cut.style)
        }
        var offset = chunk.startIndex
        while offset < chunk.endIndex {
            switch lock.withLock({ nextInboundStepLocked(remaining: chunk.endIndex - offset) }) {
            case .stop:
                return
            case .cut(let style):
                await apply(style)
            case .deliver(let count):
                let piece = Data(chunk[offset..<(offset + count)])
                offset += count
                if hasInboundLatency || lock.withLock({ inboundHeld }) {
                    enqueue(.data(piece), outbound: false)
                } else {
                    inbound.yield(piece)
                }
            }
        }
    }

    private enum InboundStep {
        case deliver(Int)
        case cut(LinkFaults.CutStyle)
        case stop
    }

    private func nextInboundStepLocked(remaining: Int) -> InboundStep {
        if ownerClosed || dead || peerEnded || silenced { return .stop }
        var limit = remaining
        if !cutDone, let cut = faults.cut, case .afterBytesReceived(let target) = cut.at {
            let room = target - counts.bytesReceived
            if room <= 0 { return .cut(cut.style) }
            limit = min(limit, room)
        }
        if let target = faults.silenceAfterBytesReceived {
            let room = target - counts.bytesReceived
            if room <= 0 {
                silenced = true
                return .stop
            }
            limit = min(limit, room)
        }
        limit = min(limit, Self.chunkLimit(faults.inboundChunking, &inboundRandom))
        counts.bytesReceived += limit
        return .deliver(limit)
    }

    /// 底层的入站流结束了：对端关了它那一头（静默或黑洞中的连接看不到这件事）。
    private func baseEnded() {
        let visible = lock.withLock { () -> Bool in
            guard !ownerClosed, !dead, !silenced, !peerEnded else { return false }
            // 断网中看不见对端关没关：记下，这个方向接上时再算。对端的结束通知和数据一样要重传才到。
            if inboundHeld {
                peerEndedDuringOutage = true
                if inboundHeldSince == nil { inboundHeldSince = clock.now().nanos }
                return false
            }
            return true
        }
        if visible { markPeerEnded() }
    }

    private func markPeerEnded() {
        let (changed, delayed, waiter) = lock.withLock {
            () -> (Bool, Bool, Parking?) in
            guard !peerEnded, !dead, !ownerClosed else { return (false, false, nil) }
            peerEnded = true
            if counts.fate == .open { counts.fate = .peerEnded }
            return (true, !inboundQueue.isEmpty, takeParkedLocked())
        }
        guard changed else { return }
        if delayed {
            // 还有数据在时延里：结束标记排在它们后面。
            enqueue(.end, outbound: false)
        } else {
            inbound.finish()
        }
        waiter?.signal.fire()
    }

    // MARK: 时延队列

    /// （不是 private：用例要直接模拟「与 close 抢跑的那次 send 的后半截」，那个时机靠并发撞不稳。）
    func enqueue(_ item: WireItem, outbound: Bool) {
        lock.withLock {
            if dead { return }
            if !outbound, ownerClosed { return }
            // 使用方已经关了，这时才走到这里的出站数据（一次与 close 抢跑的 send 的后半截）不再上线。
            // 放它进来会另起一条转发流，而结束标记已经发过，这条流就再也没人去结束它。
            if outbound, ownerClosed, case .data = item { return }
            if outbound ? outboundHeld : inboundHeld {
                // 这个方向过不去：先攒着，不排定时器；接上时一起放行。头一块攒下的记下时刻——重传从它算起。
                if outbound {
                    outboundQueue.append((Int64.max, item))
                    if outboundHeldSince == nil { outboundHeldSince = clock.now().nanos }
                    if wire == nil { startDrainLocked() }
                } else {
                    inboundQueue.append((Int64.max, item))
                    if inboundHeldSince == nil { inboundHeldSince = clock.now().nanos }
                }
                return
            }
            let now = clock.now().nanos
            var delay = faults.latency.nanos
            if !outbound { delay += faults.inboundLatency.nanos }
            if faults.jitter.nanos > 0 {
                let extra =
                    outbound
                    ? outboundRandom.next(in: 0...Int(faults.jitter.nanos))
                    : inboundRandom.next(in: 0...Int(faults.jitter.nanos))
                delay += Int64(extra)
            }
            var due = now &+ delay
            if outbound {
                due = max(due, lastOutboundDue)
                lastOutboundDue = due
                outboundQueue.append((due, item))
                if wire == nil { startDrainLocked() }
            } else {
                due = max(due, lastInboundDue)
                lastInboundDue = due
                inboundQueue.append((due, item))
            }
            // 已经到点的（没有时延，只是要排在前面那些后面）：当场放行，不经定时器。
            if due <= now {
                releaseLocked(upTo: now, outbound: outbound)
                return
            }
            let timerID = nextTimerID
            nextTimerID += 1
            let deadline = due
            queueTimers[timerID] = clock.schedule(after: TimeSpan(nanos: max(0, deadline - now))) {
                [weak self] in
                self?.release(upTo: deadline, outbound: outbound, timerID: timerID)
            }
        }
    }

    /// 到点：把排在前面、到期时间不晚于 `due` 的都放行。按队列次序放，不依赖定时器回调的先后。
    private func release(upTo due: Int64, outbound: Bool, timerID: Int) {
        lock.withLock {
            queueTimers[timerID] = nil
            releaseLocked(upTo: due, outbound: outbound)
        }
    }

    /// 调用方持锁。
    private func releaseLocked(upTo due: Int64, outbound: Bool) {
        if outbound {
            while let head = outboundQueue.first, head.due <= due {
                outboundQueue.removeFirst()
                if wire != nil { wirePending += 1 }
                wire?.yield(head.item)
                if case .end = head.item { finishWireLocked() }
            }
        } else {
            while let head = inboundQueue.first, head.due <= due {
                inboundQueue.removeFirst()
                switch head.item {
                case .data(let data): inbound.yield(data)
                case .end: inbound.finish()
                }
            }
        }
    }

    /// 出站的延迟数据由一个任务按序落到底层（逐块 await，次序不乱）。调用方持锁。
    private func startDrainLocked() {
        var continuation: AsyncStream<WireItem>.Continuation!
        let stream = AsyncStream<WireItem> { continuation = $0 }
        wire = continuation
        runningRelays += 1
        let base = self.base
        Task { [self] in
            for await item in stream {
                switch item {
                case .data(let data): try? await base.send(data)
                case .end: await closeBase()
                }
                lock.withLock { wirePending -= 1 }
            }
            lock.withLock { runningRelays -= 1 }
        }
    }

    private func finishWireLocked() {
        wire?.finish()
        wire = nil
    }

    /// 丢掉还在时延里的数据，撤掉它们的定时器。调用方持锁。
    private func dropQueuesLocked() {
        outboundQueue.removeAll()
        inboundQueue.removeAll()
        // 等重传的闹钟也一起撤：数据都丢了，没有什么要接上的。
        let timers =
            Array(queueTimers.values) + [outboundRecoveryTimer, inboundRecoveryTimer].compactMap { $0 }
        timers.forEach { $0.cancel() }
        queueTimers.removeAll()
        outboundRecoveryTimer = nil
        inboundRecoveryTimer = nil
        outboundHeldSince = nil
        inboundHeldSince = nil
        finishWireLocked()
    }

    // MARK: 断开与关闭

    private func pendingCut() -> LinkFaults.Cut? {
        lock.withLock { cutDone ? nil : faults.cut }
    }

    private func apply(_ style: LinkFaults.CutStyle) async {
        lock.withLock { cutDone = true }
        switch style {
        case .reset:
            if markDead(.reset) { await closeBase() }
        case .peerClosed:
            markPeerEnded()
            await closeBase()
        case .blackhole:
            enterBlackhole()
        case .lostLocally:
            loseLocally()
        }
    }

    /// 本端当场作废，对端不知情：和黑洞一样，结束通知发不出去，所以底层连接留着。
    private func loseLocally() {
        lock.withLock {
            guard !dead, !ownerClosed else { return }
            blackholed = true
            silenced = true
        }
        _ = markDead(.lostLocally)
    }

    /// 两个方向立刻作废。返回是否由这一次调用造成。
    private func markDead(_ fate: LinkSummary.Fate) -> Bool {
        let (changed, waiter, task) = lock.withLock {
            () -> (Bool, Parking?, Task<Void, Never>?) in
            guard !dead, !ownerClosed else { return (false, nil, nil) }
            dead = true
            if counts.fate == .open || counts.fate == .blackholed { counts.fate = fate }
            dropQueuesLocked()
            return (true, takeParkedLocked(), relay)
        }
        guard changed else { return false }
        inbound.finish()
        waiter?.signal.fire()
        task?.cancel()
        return true
    }

    private func enterBlackhole() {
        lock.withLock {
            guard !dead, !ownerClosed, !blackholed else { return }
            blackholed = true
            silenced = true
            blackholeBudget = faults.blackholeBufferBytes
            if counts.fate == .open { counts.fate = .blackholed }
            // 在途的数据也到不了了。
            dropQueuesLocked()
        }
    }

    func closeByOwner() async {
        let (first, graceful, waiter, task, inboundTimer) = lock.withLock {
            () -> (Bool, Bool, Parking?, Task<Void, Never>?, (any CancelToken)?) in
            guard !ownerClosed else { return (false, false, nil, nil, nil) }
            ownerClosed = true
            counts.closedByOwner = true
            if counts.fate == .open { counts.fate = .closedLocally }
            inboundQueue.removeAll()
            // 入站那头还在等对端重传的：没人收了，不用等。（出站的照旧等——关之前发的数据和结束标记要送达。）
            let inboundTimer = inboundRecoveryTimer
            inboundRecoveryTimer = nil
            inboundHeldSince = nil
            // 断网中关的、结束通知注定到不了对端的：从此按黑洞算，网络恢复也不补。
            if inOutage, closesLostInOutage, !dead { blackholed = true }
            // 黑洞里发不出结束通知；已经作废的不用再关。
            let graceful = !dead && !blackholed
            if !graceful { dropQueuesLocked() }
            return (true, graceful, takeParkedLocked(), relay, inboundTimer)
        }
        guard first else { return }
        inboundTimer?.cancel()
        inbound.finish()
        waiter?.signal.fire()
        task?.cancel()
        guard graceful else { return }
        // close 之前发出的数据要先送达，结束标记排在它们后面：
        // - 还有数据在时延里、或断网中攒着：结束标记也进队列，跟着它们到点；
        // - 队列空了，但转发任务手上还有没落到底层的：结束标记直接交给它，排在那些后面；
        // - 都没有：当场关。
        enum Closing { case queued, afterDrain, now }
        let how = lock.withLock { () -> Closing in
            if !outboundQueue.isEmpty || outboundHeld { return .queued }
            if wirePending > 0 {
                wirePending += 1
                wire?.yield(.end)
                finishWireLocked()
                return .afterDrain
            }
            finishWireLocked()
            return .now
        }
        switch how {
        case .queued: enqueue(.end, outbound: true)
        case .afterDrain: break
        case .now: await closeBase()
        }
    }

    private func closeBase() async {
        let first = lock.withLock { () -> Bool in
            guard !baseClosed else { return false }
            baseClosed = true
            return true
        }
        if first { await base.close() }
    }

    func ownerReleased() {
        lock.withLock { ownerHolds = false }
    }

    /// 关了、放了、内部任务也都停了。
    var isFinished: Bool { leftovers == nil }

    /// 还没收尾干净的话，说出还剩什么（供清点不为 0 时定位是哪条连接）。
    var leftovers: String? {
        lock.withLock {
            var parts: [String] = []
            if !ownerClosed { parts.append("使用方没关") }
            if ownerHolds { parts.append("使用方还拿着") }
            if runningRelays != 0 { parts.append("转发任务 \(runningRelays)") }
            if parkedSend != nil { parts.append("挂着一个 send") }
            if !queueTimers.isEmpty { parts.append("定时器 \(queueTimers.count)") }
            if outboundRecoveryTimer != nil { parts.append("出站在等重传") }
            if inboundRecoveryTimer != nil { parts.append("入站在等重传") }
            if !outboundQueue.isEmpty { parts.append("出站时延队列 \(outboundQueue.count)") }
            guard !parts.isEmpty else { return nil }
            return "\(id)（\(counts.fate)\(wire == nil ? "" : "，出站转发流还开着")）：" + parts.joined(separator: "、")
        }
    }

    func addTo(_ census: inout FaultCensus) {
        lock.withLock {
            if !ownerClosed { census.unclosedLinks += 1 }
            if ownerHolds { census.retainedLinks += 1 }
            if parkedSend != nil { census.parkedSends += 1 }
            census.queuedChunks += outboundQueue.count + inboundQueue.count
            census.timers += queueTimers.count + (parkTimer == nil ? 0 : 1)
            census.timers += (outboundRecoveryTimer == nil ? 0 : 1) + (inboundRecoveryTimer == nil ? 0 : 1)
            census.relays += runningRelays
        }
    }
}

// MARK: - 小件

/// 让同一条连接上的 send 一个一个来（先到先得）：真适配器保证并发的 send 互不交错。
final class SendGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiters: [Parking] = []

    /// 正排着队的调用数。
    var waitingCount: Int { lock.withLock { waiters.count } }

    /// 轮到自己时 `entered` 为 true。排队的时候调用方的任务被取消、宽限期内也没轮到，为 false——
    /// 没有进门，不必 `leave()`。
    ///
    /// `cancelDeadline`：排队时就被取消了、又在宽限期内轮到的，带出宽限期到什么时候（时间源的纳秒）；
    /// 进门之后要是卡住，等到那时为止，不重新给一个宽限期。
    ///
    /// 宽限的闹钟挂在 `clock` 上；没人拨钟时由真时间的那只表兜着（`backstop`，见文件开头），那样收的场调一次
    /// `endedByBackstop`。
    func enter(
        clock: any TimeSource, grace: TimeSpan, backstop: GraceBackstop = .standard,
        endedByBackstop: @escaping @Sendable () -> Void = {}
    ) async -> (entered: Bool, cancelDeadline: Int64?) {
        let turn = Parking()
        let free = lock.withLock { () -> Bool in
            if busy {
                waiters.append(turn)
                return false
            }
            busy = true
            return true
        }
        if free { return (true, nil) }
        if await turn.signal.wait() { return (true, nil) }
        // 被取消了。宽限期内轮到了照常进门；到时还在队里才退出来。
        let deadline = clock.now().nanos + grace.nanos
        if grace.nanos > 0 {
            let timer = GraceTimer(on: clock, after: grace, backstop: backstop) { [self] byBackstop in
                abandon(turn, before: byBackstop ? endedByBackstop : nil)
            }
            await turn.signal.waitIgnoringCancellation()
            timer.cancel()
        } else {
            abandon(turn)
        }
        let entered = !lock.withLock { turn.abandoned }
        return (entered, entered ? deadline : nil)
    }

    /// 还在队里就退出来。已经不在队里，说明门已经交到它手上，不算放弃。返回这一下是不是真退出来了。
    ///
    /// - Parameter beforeLettingGo: 真退出来了的话，**放它走之前**先做的事（台子兜底的记数和那一句话）。次序
    ///   要紧：等它的那一头一醒就会往下走，用例看到它收场了就去核账——账要在放它走之前记完，不然看到的是
    ///   「收场了、数没记 / 话没说」（挤着跑时红过一遍）。在锁外面叫。
    @discardableResult
    private func abandon(_ turn: Parking, before beforeLettingGo: (@Sendable () -> Void)? = nil) -> Bool {
        let dropped = lock.withLock { () -> Bool in
            guard let index = waiters.firstIndex(where: { $0 === turn }) else { return false }
            waiters.remove(at: index)
            turn.abandoned = true
            return true
        }
        if dropped {
            beforeLettingGo?()
            turn.signal.fire()
        }
        return dropped
    }

    func leave() {
        let next = lock.withLock { () -> Parking? in
            if waiters.isEmpty {
                busy = false
                return nil
            }
            return waiters.removeFirst()
        }
        next?.signal.fire()
    }
}

/// 断网时冒充对端的转发层（见 `FaultInjectingFabric.OutageConnects.acceptedByProxy`）：
/// 发给它的都被吃掉，它什么也不回，到点把连接关掉。
final class OutageProxy: Transport, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var patience: CancelToken?
    private var closed = false

    init(clock: any TimeSource, givesUpAfter: TimeSpan) {
        var continuation: AsyncStream<Data>.Continuation!
        incoming = AsyncStream<Data> { continuation = $0 }
        self.continuation = continuation
        let token = clock.schedule(after: givesUpAfter) { [weak self] in self?.hangUp() }
        let alreadyClosed = lock.withLock { () -> Bool in
            if !closed { patience = token }
            return closed
        }
        if alreadyClosed { token.cancel() }
    }

    func send(_ data: Data) async throws {
        if lock.withLock({ closed }) { throw TransportError.closed }
    }

    func close() async { hangUp() }

    private func hangUp() {
        let token = lock.withLock { () -> CancelToken? in
            guard !closed else { return nil }
            closed = true
            defer { patience = nil }
            return patience
        }
        token?.cancel()
        continuation.finish()
    }
}

/// 一次石沉大海的连接请求。`letThrough` 由装饰器的锁保护。
final class SwallowedConnect: @unchecked Sendable {
    let signal = OneShotSignal()
    var letThrough = false
}

/// 一次等待：可以被放行，也可以在调用方被取消、宽限期满之后被放弃。
/// `abandoned` 由持有它的那一方的锁保护。
final class Parking: @unchecked Sendable {
    let signal = OneShotSignal()
    var abandoned = false
}

extension OneShotSignal {
    /// 一直等到信号发出，不理会调用方的任务有没有被取消。
    func waitIgnoringCancellation() async {
        if isFired { return }
        await Task { _ = await self.wait() }.value
    }
}

/// 定种子伪随机数（SplitMix64）。
struct SplitMix64: Sendable {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }

    mutating func next(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound) &+ 1
        return range.lowerBound + Int(next() % max(1, span))
    }
}

/// 给时间源加清点：挂着多少还没到点、也没撤掉的定时器。一个场景收尾之后应为 0——
/// 不为 0 说明有心跳、超时之类的定时器没撤干净。
public final class TimerCensusClock: TimeSource, @unchecked Sendable {
    private let base: any TimeSource
    private let lock = NSLock()
    private var pending = 0
    /// 还挂着的每一只：定的时长、什么时候挂上的（编号按挂上的先后）。
    private var open: [Int: (after: TimeSpan, since: Instant)] = [:]
    private var lastID = 0
    /// 有人盯着的那几只（见 `watchPending()`），以及其中后来是到点触发的。
    private var watched: [Int: TimeSpan] = [:]
    private var expired: [Int: TimeSpan] = [:]

    public init(_ base: any TimeSource) { self.base = base }

    public func now() -> Instant { base.now() }

    /// 还挂着的定时器数。
    public var pendingTimers: Int { lock.withLock { pending } }

    /// 还挂着的每一只：定了多久、已经挂了多久（按挂上的先后）。「收尾后还挂着定时器」的时候光有个数认不出
    /// 是谁的；时长多半认得出（停滞时限、判活、握手总时限……各有各的数）。一只都没有时是「没有」。
    public var pendingDescription: String {
        let now = base.now()
        let listed = lock.withLock { open.sorted { $0.key < $1.key }.map(\.value) }
        guard !listed.isEmpty else { return "没有" }
        func seconds(_ nanos: Int64) -> String { String(format: "%.3f", Double(nanos) / 1_000_000_000) }
        return listed.map {
            "定了 \(seconds($0.after.nanos)) 秒的（已经挂了 \(seconds(now.nanos - $0.since.nanos)) 秒）"
        }.joined(separator: "、")
    }

    /// 把此刻还挂着的那几只盯上，返回它们的编号。之后拿 `stillPending(among:)`、`expired(among:)` 问它们的下落：
    /// 被撤掉的不算事；还挂着、或者是到点才没的（没有人撤它），才是「没撤干净」。
    ///
    /// 为什么不直接看「此刻挂着几只」：收场返回的那一刻，可能正有一只是刚挂上、马上就被挂它的人自己撤掉的
    /// （挂闹钟的那几步不在锁里，挂完回头一看会话已经收了，当场撤——CarLife 宿的保活就是这么写的）。那一只
    /// 只存在几微秒，不攥着什么；要拦的是留到点才消失的那种。
    public func watchPending() -> Set<Int> {
        lock.withLock {
            for (id, timer) in open { watched[id] = timer.after }
            return Set(open.keys)
        }
    }

    /// 盯上的那几只里现在还挂着的，各自定了多久。
    public func stillPending(among ids: Set<Int>) -> [TimeSpan] {
        lock.withLock { ids.sorted().compactMap { open[$0]?.after } }
    }

    /// 盯上的那几只里是到点触发的（不是被撤掉的），各自定了多久。
    public func expired(among ids: Set<Int>) -> [TimeSpan] {
        lock.withLock { ids.sorted().compactMap { expired[$0] } }
    }

    public func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
        let now = base.now()
        let id = lock.withLock { () -> Int in
            pending += 1
            lastID += 1
            open[lastID] = (after, now)
            return lastID
        }
        let token = Token(owner: self, id: id, work: work)
        token.attach(base.schedule(after: after) { token.fire() })
        return token
    }

    fileprivate func settled(_ id: Int, byFiring: Bool) {
        lock.withLock {
            pending -= 1
            open[id] = nil
            if let after = watched.removeValue(forKey: id), byFiring { expired[id] = after }
        }
    }

    /// 回调放在这里而不是直接交给底层时钟：撤销时当场放掉它（连同它攥着的东西）。
    /// 有的时钟撤销之后仍把回调留到原定时刻才释放，那样被撤销的定时器会白白拖住一批对象。
    private final class Token: CancelToken, @unchecked Sendable {
        private let owner: TimerCensusClock
        private let id: Int
        private let lock = NSLock()
        private var work: (@Sendable () -> Void)?
        private var inner: (any CancelToken)?
        private var done = false

        init(owner: TimerCensusClock, id: Int, work: @escaping @Sendable () -> Void) {
            self.owner = owner
            self.id = id
            self.work = work
        }

        func attach(_ inner: any CancelToken) {
            let alreadyDone = lock.withLock { () -> Bool in
                self.inner = inner
                return done
            }
            if alreadyDone { inner.cancel() }
        }

        /// 「到点」与「撤销」只算先到的那个。
        private func settle(byFiring: Bool) -> (@Sendable () -> Void)? {
            let taken = lock.withLock { () -> (first: Bool, work: (@Sendable () -> Void)?) in
                guard !done else { return (false, nil) }
                done = true
                defer { work = nil }
                return (true, work)
            }
            if taken.first { owner.settled(id, byFiring: byFiring) }
            return taken.work
        }

        func fire() { settle(byFiring: true)?() }

        func cancel() {
            guard settle(byFiring: false) != nil else { return }
            lock.withLock { inner }?.cancel()
        }
    }
}

/// 本进程里建过的假链路（弱引用），给 `FaultInjectingFabric.describeLiveFabrics` 用。
private final class LiveFabrics: @unchecked Sendable {
    static let shared = LiveFabrics()

    private struct Entry {
        weak var fabric: FaultInjectingFabric?
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var created = 0

    /// 登记一张，回它是第几张。
    func add(_ fabric: FaultInjectingFabric) -> Int {
        lock.withLock {
            entries.removeAll { $0.fabric == nil }
            entries.append(Entry(fabric: fabric))
            created += 1
            return created
        }
    }

    func alive() -> [FaultInjectingFabric] {
        lock.withLock { entries.compactMap(\.fabric) }
    }
}
