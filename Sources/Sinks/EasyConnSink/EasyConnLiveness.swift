import CastLinkPorts
import Foundation

/// 亿连会话判活用的几个时长，集中在这一处。
///
/// 除 `silenceLimit` 外，各阈值按断网后的 TCP 重传节拍（累计 0.21 / 0.63 / 1.47 / 3.15 / 6.52 / 13.2 秒）
/// 设定；不同终端与网络栈的重传时刻存在差异，故作为注入参数而非写死常量。
public struct EasyConnLiveness: Sendable, Equatable {
    /// 绝对时限：所有通道加起来这么久没收到车机任何东西，或者某一条此刻本该有数据的通道这么久没动静，
    /// 就认定连接已死。活着的车机从不安静（视频口不停地拉帧、控制口每秒一个心跳、业务口每 3 秒一个心跳），
    /// 它自己对手机的判活约 10 秒。
    public var silenceLimit: TimeSpan
    /// 车机不在投屏页面时（它切到了别的界面，或者画面那两条口断了、在等它自己连回来）的绝对时限。
    ///
    /// 那时手机能收到的只剩业务口上的东西：每 3 秒一个心跳；测试台上这一版车机另有两种每 2 秒的轮询，
    /// 应用在后台时照发（最大间隔 2.0 秒），别的版本发不发不知道。只靠心跳的话，6 秒就是两个心跳间隔，
    /// 一点余量都没有：断网 2 秒，车机在断网里发的那个心跳只要错过 1.47 秒那次重传，下一次就在 3.15 秒，
    /// 3 + 3.15 > 6——手机误判掉线、重连，而邀请会把车机的投屏应用拉回前台，司机正看着的界面被顶掉
    /// （仿真里摆出来过：断 2 秒有 18% 的时刻会这样，断 3 秒 51%）。那时没有画面可耽误，晚几秒发现
    /// 真断线没有代价，所以放宽到车机自己的时限（它 10 秒等不到应答会自己拆会话、关连接，手机读到
    /// 结束就知道）再加 2 秒；并且不做下面「互相对照」的那一档（见 `ChannelWatch`）。
    /// 比 `silenceLimit` 短的话按 `silenceLimit` 算。
    public var awaySilenceLimit: TimeSpan
    /// 「网络此刻是通的」的证据：别的通道在这么久以内收到过数据。
    public var networkAliveWindow: TimeSpan
    /// 有了上面的证据之后，本该有数据的通道静默满这么久，就是卡在重传里了，不再等。
    ///
    /// 视频口取 5 秒。测试台上对着真接收端量过（判活关掉，3.8 Mbps，各 10 分钟）：丢包 3% 时 19 段静默里 11 段
    /// 在 5 秒内自行恢复，丢包 1% 时超过 3.3 秒的只有 1 段；按 3.3 秒判会把这些自己能好的也重建一遍、多黑一次。
    /// 画面口传输大帧（单帧跨多包），丢包重传比小包通道更慢。取 5 秒可避开多数自恢复窗，代价是视频口真死时晚 1.7 秒动手。
    /// 5 秒加一次复查（`stallConfirmation`）还在绝对时限（6 秒）和车机自己的判死（约 10 秒）前面。
    public var videoStallAfter: TimeSpan
    /// 控制口取 4.4 秒（以下各口时限均按测试台上一版真接收端量到的心跳间隔与重传时刻推算，实车其它版本的心跳节拍
    /// 与重传分布未逐一量过）。这条口上只有小包：车机每秒一个心跳（收到我们的应答之后歇 1 秒再发下一个）、触控。
    /// 断网时丢的头一个包总是「下一个心跳」，它是在我们这头静默 1 秒的时候才发的；它的重传从那时起算，换成
    /// 我们的静默是 1.21 / 1.63 / 2.47 / **4.15** / 7.52 秒。4.4 秒 = 等到 4.15 秒那一次也没过来（留 0.25 秒）：
    /// 下一次要到 7.52 秒、过了绝对时限，不再等。
    ///
    /// 原来取 3.3 秒落在 2.47 到 4.15 秒的重传空当里，短断网恢复时别的口先活过来会抢在 4.15 秒重传前误触发重建，
    /// 导致画面黑屏。调到 4.4 秒可完整跨过 4.15 秒重传窗（留 0.25 秒余量）；代价是控制口真死且其它通道仍活时
    /// 晚 1.1 秒动手（期间画面照出，只是触摸不通）。
    public var controlStallAfter: TimeSpan
    /// 业务口第一条（车机问、手机答）取 5.4 秒。车机每 3 秒发一次心跳，我们见过的一版车机另有每 2 秒轮询，
    /// 断网时丢的头一个包最晚在静默 2 秒时发出，其 3.15 秒重传最晚在约 5.15 秒到达，加 0.25 秒复查与余量取 5.4 秒。
    ///
    /// 若取 4.5 秒会落在 5.07–5.15 秒恢复窗口之前，在其它通道已恢复作见证时误触发整条重连。
    /// 调到 5.4 秒可大幅减少短断网误重连；代价是该通道真死且其它通道活着时晚 0.9 秒重连（期间画面、触摸、声音照常）。
    /// 错过 3.15 秒重传窗（7.5–8.5 秒才恢复）或仅靠 3 秒心跳无轮询的车机仍会交由单口绝对时限兜底，
    /// 后续可结合诊断字段 `c2pBeatMs` / `c2pLongestMs` 持续校准。
    public var c2pStallAfter: TimeSpan
    /// 业务口第二条（手机问、车机答）：心跳发出后等待应答的时限，取 4.7 秒。
    ///
    /// 这条连接由手机主动发心跳/声音，短断网后需等待手机端 TCP 重传拿到应答；测试台对着真接收端测得断网 2.6–3.2 秒
    /// 恢复后最晚约 4.44 秒收到应答，4.7 秒加 0.25 秒复查留出余量，避免在 3.3 秒左右误判卡死而拆建整条会话。
    /// 代价是该通道真死且其它通道活着时（声音发不出、画面照出）晚 1.4 秒重连；可结合诊断字段 `p2cLongestMs` 校准。
    public var p2cStallAfter: TimeSpan
    /// 「卡住」的嫌疑要站得住这么久、并且这期间别的通道又收到过新数据，才算数。
    /// 真网络上只多等这一小会儿；它防的是时钟一步跳过几秒的情形（仿真里拨钟、进程被冻住几秒再醒来）——
    /// 那一刻各条通道的包谁先到是赛跑，先到的那条不能当场把别的都判成卡住。它只罩着「卡住」这一档；
    /// 两条绝对时限在进程被冻过之后怎么办，见 `ChannelWatch` 的「睡过头」。
    public var stallConfirmation: TimeSpan
    /// 在业务口第二条上每隔这么久发一个心跳（`0x70000000`，车机回 `0x70000001`）。不传声音时这条连接上
    /// 什么都没有，它断没断只能靠这个知道。nil 表示不发。
    public var p2cHeartbeatInterval: TimeSpan?
    /// 被判的只是画面这一路的口（控制口、视频口），业务口两条没事：不拆会话，只把这两条口关掉，等车机
    /// 自己连回来，业务口和声音不动。车机得认 `mirrorRequestReconnect`（握手的 `0x10011` 里声明）：真接收端
    /// 实测，手机关掉视频口之后 0.66 秒它把两条口重新连上、重发视频配置，声音不断。不认这个键的车机
    /// 会在我们关口时自己拆整条会话，那就照常整条重连。
    ///
    /// 这个值是等它连回来的时限：到点没连回来，整条重连。取 3 秒——实测值的四倍多；连不上手机时车机每
    /// 0.3 秒重试一次。nil 表示不这样做，一律整条重连，握手里也不声明那个键。
    ///
    /// 代价要知道：整条重连在真接收端上约 0.35 秒出画面，只重建画面要 0.66 秒（重连前车机固定延迟
    /// 约 0.5 秒）。换来的是声音不断、不发邀请、车机不闪它自己的连接页。
    public var mirrorRebuildLimit: TimeSpan?
    /// 上一次这样重建之后这么久以内画面的口又被判：重建没治好，整条重连。
    public var mirrorRebuildSpacing: TimeSpan

    public init(
        silenceLimit: TimeSpan = .seconds(6),
        awaySilenceLimit: TimeSpan = .seconds(12),
        networkAliveWindow: TimeSpan = .milliseconds(1500),
        videoStallAfter: TimeSpan = .seconds(5),
        controlStallAfter: TimeSpan = .milliseconds(4400),
        c2pStallAfter: TimeSpan = .milliseconds(5400),
        p2cStallAfter: TimeSpan = .milliseconds(4700),
        stallConfirmation: TimeSpan = .milliseconds(250),
        p2cHeartbeatInterval: TimeSpan? = .seconds(2),
        mirrorRebuildLimit: TimeSpan? = .seconds(3),
        mirrorRebuildSpacing: TimeSpan = .seconds(10)
    ) {
        self.silenceLimit = silenceLimit
        self.awaySilenceLimit = awaySilenceLimit
        self.networkAliveWindow = networkAliveWindow
        self.videoStallAfter = videoStallAfter
        self.controlStallAfter = controlStallAfter
        self.c2pStallAfter = c2pStallAfter
        self.p2cStallAfter = p2cStallAfter
        self.stallConfirmation = stallConfirmation
        self.p2cHeartbeatInterval = p2cHeartbeatInterval
        self.mirrorRebuildLimit = mirrorRebuildLimit
        self.mirrorRebuildSpacing = mirrorRebuildSpacing
    }

    /// 产品用的默认值。
    public static let standard = EasyConnLiveness()

    /// 几个门槛（连同绝对时限）里最短的那个。
    var shortestStallAfter: TimeSpan {
        let all = [videoStallAfter, controlStallAfter, c2pStallAfter, p2cStallAfter, silenceLimit]
        return TimeSpan(nanos: max(all.map(\.nanos).min() ?? silenceLimit.nanos, 1_000_000))
    }
}

/// 四条通道各自的死活，和据此下的判断。纯逻辑：时刻由调用方给，不碰时钟、连接和会话。
///
/// 三条规则：
/// 1. 四条加起来静默满 `silenceLimit`：判（整条链路没了）。
/// 2. 某一条「此刻本该有数据」的通道静默满 `silenceLimit`：判。
/// 3. 这样的一条通道静默满它的 `stallAfter`，而别的通道最近 `networkAliveWindow` 之内收到过数据
///    （网络是通的）：先记嫌疑；过了 `stallConfirmation`，它还是没动静、别的通道又收到过新数据：判卡住。
///
/// **宽限**（`setRelaxed`）：车机不在投屏页面时，前两条的时限换成 `awaySilenceLimit`，第 3 条不用——
/// 断网几秒之后各条连接各等各的重传，先接上的那条会把还在等重传的那条「对照」成卡住，而那时误判的
/// 代价（重连的邀请把车机的投屏应用拉回前台）比晚几秒发现大得多。回到正常时，宽限期间攒下的静默
/// 不拿短的时限去量：各条都从回来的那一刻重新算。
///
/// **睡过头**（`timerArmed` / `takeSpared`）：App 被系统挂起而设备醒着的时候钟照走，醒来那一刻判活的闹钟
/// 晚了好几秒才响，读到的是「各条口这么久没动静」——可车机这段时间发来的包都压在系统里还没读（它自己
/// 10 秒才放手）。闹钟先跑到，第 1 条当场判；某一条口压着的包先读到，别的口还没读，第 2 条当场判。两种先后
/// 都会把一条还活着的会话拆掉（挂起满 6 秒、不到车机放手的那一段）。所以会话每次排闹钟都告诉这里排在了哪一刻；
/// 评的时候、收到包的时候，发现那只闹钟晚了 `Overslept.slack` 以上还没轮到（或者刚轮到）就是睡过头了：
/// 从这一刻起 `Overslept.slack` 之内三条规则都不判，让读循环先把压着的读完；时刻一个不改，满了照常评——
/// 这段时间里读到过包的口自然是新的，一个包都没有的照样是「这么久没动静」，当场判。代价：车机其实已经不在、
/// 又没收到它关连接的那一下时，晚这一秒才发现。整机深睡时钟是停的，闹钟不晚，这里什么都不做。
///
/// 后两条只对**在这条会话里表现出过周期性**的通道下：控制口上见过几个心跳、业务口第一条上见过几个
/// 心跳、视频口上见过几次拉帧、业务口第二条上我们的心跳被应答过。不发心跳的车机版本（或者不发心跳的
/// 测试车机）在那条通道上本来就安静，不能因此每隔几秒把会话拆一次——这时只有第 1 条管着。
struct ChannelWatch: Sendable {
    enum Channel: Int, CaseIterable, Sendable {
        /// 业务口第一条：车机问、手机答。
        case c2p
        /// 业务口第二条：手机问、车机答。
        case p2c
        case control
        case video

        var name: String {
            switch self {
            case .c2p: return "c2p"
            case .p2c: return "p2c"
            case .control: return "control"
            case .video: return "video"
            }
        }
    }

    enum Reason: Equatable, Sendable {
        /// 所有通道加起来这么久没动静。
        case silent(nanos: Int64)
        /// 这条本该有数据的通道这么久没动静。
        case channelSilent(Channel, nanos: Int64)
        /// 这条通道卡住了（这么久没动静），而 `witness` 那条刚收到过数据。
        case channelStalled(Channel, nanos: Int64, witness: Channel)
    }

    enum Verdict: Equatable, Sendable {
        /// 还活着。`nextCheck` 是没有新包到的话最早什么时刻（纳秒）该再评一次；
        /// 收到包时另由 `worthEvaluating` 决定要不要当场评。
        case alive(nextCheck: Int64)
        case dead(Reason)
    }

    private struct Entry: Sendable {
        var lastInbound: Int64?
        /// 从什么时刻起这条通道该有数据；nil 是此刻不该有（画面那一路没在显示、该我们动、没有心跳在等）。
        var expectedSince: Int64?
        /// 这条连接上见过几个周期性的包。
        var periodicSeen = 0
        /// 从什么时刻起怀疑它卡住了。
        var suspectedAt: Int64?
        /// 这条连接上最近一个周期性的包是哪一刻到的。
        var lastPeriodicAt: Int64?
    }

    /// 一条口到此刻为止的总账，换了连接接着数。收场时记一笔（`easyconn.heard`）：对面的节拍、最长一次静默
    /// 都是测试台给不出、只有真手机对实车才量得到的数——几个门槛照它们定。
    struct Heard: Sendable, Equatable {
        /// 收到过几个包。
        var packets = 0
        /// 该有数据的时候最长一次安静了多久、之后自己又来了包（业务口第二条是心跳的应答最久等了多久）。
        /// 进程被冻着的那一段不算。
        var longestQuiet: Int64 = 0
        /// 相邻两个周期性的包（心跳、拉帧请求、心跳的应答）隔了多久，按 50 毫秒一档数着（最后一档是 6.35 秒
        /// 以上）；每一档另记总和，好算那一档的平均。
        private var gapCounts = [Int32](repeating: 0, count: 128)
        private var gapSums = [Int64](repeating: 0, count: 128)

        mutating func addGap(_ gap: Int64) {
            let slot = Int(min(max(gap, 0) / 50_000_000, 127))
            gapCounts[slot] &+= 1
            gapSums[slot] &+= max(gap, 0)
        }

        /// 说得上「最常见」，至少要有这么多对落在同一处。
        static let beatSamples = 3

        /// 对面的节拍：相邻两个周期性的包**最常见**的间隔——相邻三档（150 毫秒宽）合着数，最多的那一处的平均。
        /// 不取最短的：断一下网之后晚到的那一个和它后面准点的那一个隔得短，会把节拍说小。
        ///
        /// 三档合着数，是因为节拍正好落在两档交界上时会被劈成两半、哪一半都赢不了别处：我们自己每 2 秒问一次，
        /// 应答前后隔 2000 毫秒上下几毫秒，一半进 1950–2000 那一档、一半进 2000–2050 那一档（测试台上一条断过
        /// 四次网的会话，22 个应答量出来的「节拍」是 0——压着一起到的那几对反倒成了最多的一档）。
        /// 那一处不到 `beatSamples` 对的不算数（nil）：一两对说不上最常见。
        var beat: Int64? {
            let (best, most) = mostCommon()
            guard most >= Self.beatSamples else { return nil }
            return gapSums[Self.around(best)].reduce(0, +) / Int64(most)
        }

        /// 节拍是拿几对算出来的：最常见的那一处落了几对。不到 `beatSamples` 对时节拍不报，这个数照报；读记录
        /// 的人拿它掂量节拍靠不靠得住（包数说明不了：业务口第一条一开头车机就连发十来条命令，都不是心跳）。
        var beatPairs: Int { Int(mostCommon().count) }

        private func mostCommon() -> (slot: Int, count: Int32) {
            var (best, most) = (0, Int32(0))
            for slot in gapCounts.indices {
                let count = gapCounts[Self.around(slot)].reduce(0, +)
                if count > most { (best, most) = (slot, count) }
            }
            return (best, most)
        }

        private static func around(_ slot: Int) -> ClosedRange<Int> {
            max(slot - 1, 0)...min(slot + 1, 127)
        }
    }

    /// 一条会话里「安静了好一阵、自己又来了包」记头这么多次（见 `takeRevival`）。
    static let notedRevivals = 20

    /// 该有数据的口安静了这么久之后自己又来了包，值得记一笔：比它平常的节拍多出 1 秒。控制口每秒一个心跳、
    /// 视频口不停地来要、业务口第二条的应答平常几毫秒就回，都取 2 秒；业务口第一条平常 3 秒才一个心跳，取 4 秒。
    static func revivalWorthNoting(_ channel: Channel) -> Int64 {
        channel == .c2p ? 4_000_000_000 : 2_000_000_000
    }

    /// 相邻两个周期性的包隔得比这还短的，不拿去量节拍。心跳这一类的口上（控制口每秒一个，业务口两条每
    /// 2–3 秒一个）隔不到四分之一秒的两个不是节拍，是断了一下网、压着的几个等网络一通一起到的。视频口上
    /// 来要画面的请求本来就只隔十几、几十毫秒，不设这个下限。
    static func shortestBeat(_ channel: Channel) -> Int64 {
        channel == .video ? 0 : 250_000_000
    }

    private let tuning: EasyConnLiveness
    private var entries = [Entry](repeating: Entry(), count: Channel.allCases.count)
    /// 最近一次从任何通道收到东西的时刻（刚开始判活时是开始的那一刻）。
    private var lastAny: Int64
    private(set) var relaxed = false
    /// 各条通道的静默最早从这一刻算起（上一次从宽限回到正常的时刻）。
    private var measuredFrom: Int64
    /// 会话排着的那只判活闹钟该在哪一刻响（没排过是 nil）。
    private var timerDue: Int64?
    /// 认出睡过头之后，这一刻之前不判。
    private var heldUntil: Int64?
    /// 因为睡过头放过去的那一次判断：闹钟晚了多久、当时本来要判的理由。等会话取走去记一笔。
    private var spared: (lateNanos: Int64, reason: Reason)?
    private var heard = [Heard](repeating: Heard(), count: Channel.allCases.count)
    /// 刚刚「安静了好一阵、自己又来了包」的那一次，等会话取走去记一笔。
    private var revival: (channel: Channel, quietNanos: Int64)?
    private var revivalsOffered = 0

    init(tuning: EasyConnLiveness, armedAt now: Int64) {
        self.tuning = tuning
        self.lastAny = now
        self.measuredFrom = now
    }

    /// 此刻用的绝对时限。
    private var limit: Int64 {
        relaxed ? max(tuning.awaySilenceLimit.nanos, tuning.silenceLimit.nanos) : tuning.silenceLimit.nanos
    }

    /// 见过几个周期性的包才算「这条通道会定期有数据」。控制口握手里本来就有一个心跳，所以多要一个。
    static func periodicNeeded(_ channel: Channel) -> Int {
        switch channel {
        case .control: return 3
        case .c2p, .video: return 2
        case .p2c: return 1
        }
    }

    private func stallAfter(_ channel: Channel) -> Int64 {
        switch channel {
        case .c2p: return tuning.c2pStallAfter.nanos
        case .p2c: return tuning.p2cStallAfter.nanos
        case .control: return tuning.controlStallAfter.nanos
        case .video: return tuning.videoStallAfter.nanos
        }
    }

    /// 最近一次从任何通道收到车机的东西是哪一刻（刚开始判活时是开始的那一刻）。
    var lastHeardAt: Int64 { lastAny }

    /// 这条通道最后一次收到车机的东西是哪一刻；这条连接上还没收到过是 nil。
    func lastInbound(_ channel: Channel) -> Int64? { entries[channel.rawValue].lastInbound }

    /// 「别的口还活着」认多久以内收到过东西的：时限的五分之三（默认 6 秒时是 3.6 秒）。见 `hasWitness`。
    static let witnessShare: (parts: Int64, of: Int64) = (3, 5)

    /// 除了 `channel` 之外，还有没有哪条通道在最近「时限的五分之三」之内收到过车机的东西。一条画面的口静默
    /// 满时限、要判「只重建画面还是整条重连」时用它：有 = 网络是通的、别的口还活着，坏的只是画面那两条口，
    /// 只重建画面；没有 = 四条口是一起没的、真黑洞，整条重连（不然先只重建画面、白等它的 3 秒）。
    ///
    /// 窗口为什么是时限的五分之三（按默认的 6 秒说，括号里是占时限的几成）：
    /// - **不能再短**：两条画面的口都卡住、别的口都活着时，周期性收得到东西的只剩业务口两条——第一条车机
    ///   3 秒（五成）一个心跳，第二条是我们 2 秒问一次、它答一次（开着这个心跳的话；没开就只有第一条）。
    ///   按慢的那条算：最近那一个离现在随时可能接近 3 秒，窗口要比这长才认得出它活着；3.6 秒给晚到的
    ///   心跳留了 0.6 秒。第 3 条规则那个 1.5 秒的 `networkAliveWindow`（两成半）在这里不合用：只有第一条
    ///   时一半的时候那个心跳在 1.5 秒之外，「只是画面的口坏了」会被判成整条重连。
    /// - **不能再长**：真黑洞里各条口是一起没的，别的口最后一个包只比这条口的晚一点——这条是控制口的话最多
    ///   晚一个心跳间隔（1 秒），到它静满 6 秒时别的口已经静了至少 5 秒（八成多）。窗口得比这短。拿各口自己
    ///   的 `stallAfter`（4.4–5.4 秒，七成到九成）当窗口就太长了：别的口只要比这条晚 0.6–1.6 秒收到过东西
    ///   就算见证，黑洞照样被当成画面口坏了。
    /// - 窗口跟着**此刻用的时限**走，不是一个定死的秒数：用例把时限压到 1 秒、300 毫秒时它一起缩，
    ///   先后的比例不变。
    ///
    /// 取上下界折中值（60%，默认 6 秒对应 3.6 秒），高于正常会话下各通道最大静默（约 1.1–2.4 秒）
    /// 又明显短于整网黑洞时其它通道的静默时长。
    func hasWitness(besides channel: Channel, at now: Int64) -> Bool {
        let window = limit / Self.witnessShare.of * Self.witnessShare.parts
        return Channel.allCases.contains { other in
            guard other != channel, let last = entries[other.rawValue].lastInbound else { return false }
            return now - last < window
        }
    }

    func isLearned(_ channel: Channel) -> Bool {
        entries[channel.rawValue].periodicSeen >= Self.periodicNeeded(channel)
    }

    /// 从 `channel` 收到了车机的一个包。`periodic`：它是这条通道上周期性的那一种（心跳、拉帧请求、
    /// 心跳的应答）。
    mutating func received(_ channel: Channel, at now: Int64, periodic: Bool = false) {
        // 这个包之前这条口安静了多久（该有数据、也见过它的节拍，才量得出）。
        let quiet = quietSince(channel).map { now - $0 }
        entries[channel.rawValue].lastInbound = now
        entries[channel.rawValue].suspectedAt = nil
        if periodic {
            entries[channel.rawValue].periodicSeen += 1
            if let last = entries[channel.rawValue].lastPeriodicAt, now - last >= Self.shortestBeat(channel) {
                heard[channel.rawValue].addGap(now - last)
            }
            entries[channel.rawValue].lastPeriodicAt = now
        }
        heard[channel.rawValue].packets += 1
        lastAny = max(lastAny, now)
        // 闹钟早该响了还没轮到，包先到了：睡过头，别的口压着的还没读（见类型开头）。
        holdOffIfOverslept(at: now)
        // 业务口第二条「安静了多久」只认会话报来的那一个数（`answered`）：应答到的时候要是后面还有一个心跳
        // 没被应答，这里按它量出来的是另一个、更短的数，会把刚报的那一次盖掉。
        if let quiet, channel != .p2c { noteQuiet(channel, quiet, endingAt: now) }
    }

    /// 业务口第二条上我们的心跳等到了应答，从还没被应答的最早那个发出算起等了 `quiet`。这条口的「安静了多久」
    /// 由会话来报：应答一到，它就不再记着「该有应答」，`received` 自己量不出。
    ///
    /// 断了一下网之后压着的几个应答是一起到的：这条口的安静在头一个到的时候就结束了，后面几个不再各算一次
    /// （从这条口上一次收到东西算起，和别的口一个量法）。
    mutating func answered(_ channel: Channel, after quiet: Int64, at now: Int64) {
        holdOffIfOverslept(at: now)
        let asked = now - quiet
        let since = max(asked, entries[channel.rawValue].lastInbound ?? asked)
        noteQuiet(channel, now - since, endingAt: now)
    }

    /// 一条口到此刻为止的总账。
    func heard(_ channel: Channel) -> Heard { heard[channel.rawValue] }

    /// 刚刚「安静了好一阵、自己又来了包」的那一次（取走即清）：哪条口、安静了多久。一条会话只给头
    /// `notedRevivals` 次；之后的看收场那一笔总账里的最长静默。
    mutating func takeRevival() -> (channel: Channel, quietNanos: Int64)? {
        defer { revival = nil }
        return revival
    }

    private mutating func noteQuiet(_ channel: Channel, _ quiet: Int64, endingAt now: Int64) {
        // 进程刚被冻过：这一段安静是我们自己没在读，不是链路上的。
        if let heldUntil, now < heldUntil { return }
        heard[channel.rawValue].longestQuiet = max(heard[channel.rawValue].longestQuiet, quiet)
        guard quiet >= Self.revivalWorthNoting(channel), revivalsOffered < Self.notedRevivals else { return }
        revivalsOffered += 1
        revival = (channel, quiet)
    }

    /// 会话把判活的闹钟排在了 `due` 这一刻。
    mutating func timerArmed(dueAt due: Int64) { timerDue = due }

    /// 因为睡过头放过去的那一次判断（取走即清）：闹钟晚了多久、当时本来要判的理由。没有是 nil——没睡过头，
    /// 或者睡过头的那一刻本来也不到判的时候。
    mutating func takeSpared() -> (lateNanos: Int64, reason: Reason)? {
        defer { spared = nil }
        return spared
    }

    /// 排着的那只闹钟此刻晚了 `Overslept.slack` 以上：从这一刻起那么久之内不判。同一只闹钟只认一次。
    private mutating func holdOffIfOverslept(at now: Int64) {
        guard let due = timerDue,
            let late = Overslept.lateness(due: Instant(nanos: due), now: Instant(nanos: now))
        else { return }
        timerDue = nil
        // 这一下本来判不判，照常算一遍（只为记下来；算的时候起的嫌疑不留）。
        var asUsual = self
        if case .dead(let reason) = asUsual.judge(at: now) { spared = (late.nanos, reason) }
        heldUntil = now + Overslept.slack.nanos
    }

    /// 这条通道此刻是不是记着「该有数据」。
    func isExpecting(_ channel: Channel) -> Bool { entries[channel.rawValue].expectedSince != nil }

    /// 从 `since` 起这条通道该有数据；给 nil 是此刻不该有。
    mutating func expect(_ channel: Channel, since: Int64?) {
        entries[channel.rawValue].expectedSince = since
        if since == nil { entries[channel.rawValue].suspectedAt = nil }
    }

    /// 这条通道换了一条新连接（或者没有连接了）：之前在它上面见过什么都不作数。
    mutating func reset(_ channel: Channel) {
        entries[channel.rawValue] = Entry()
    }

    /// 进入或离开宽限（车机不在投屏页面）。
    mutating func setRelaxed(_ relaxed: Bool, at now: Int64) {
        guard relaxed != self.relaxed else { return }
        self.relaxed = relaxed
        for index in entries.indices { entries[index].suspectedAt = nil }
        guard !relaxed else { return }
        lastAny = max(lastAny, now)
        measuredFrom = max(measuredFrom, now)
    }

    /// 这条通道从哪一刻算起没动静：最后一次收到，或者开始该有数据的那一刻，取晚的。
    /// 不该有数据、或者还没表现出周期性的通道返回 nil（不对它单独下判断）。
    private func quietSince(_ channel: Channel) -> Int64? {
        let entry = entries[channel.rawValue]
        guard let since = entry.expectedSince, isLearned(channel) else { return nil }
        return max(entry.lastInbound ?? since, since, measuredFrom)
    }

    /// 收到一个包之后值不值得当场评一次：有通道已经静默过了「卡住」的门槛。
    /// （别的时候等定时器就行：只有「别的通道刚收到数据」能让第 3 条规则提前成立。）
    func worthEvaluating(at now: Int64) -> Bool {
        if let heldUntil, now < heldUntil { return false }
        guard !relaxed else { return false }
        return Channel.allCases.contains { channel in
            guard let base = quietSince(channel) else { return false }
            return now - base >= stallAfter(channel)
        }
    }

    mutating func evaluate(at now: Int64) -> Verdict {
        holdOffIfOverslept(at: now)
        if let until = heldUntil {
            if now < until { return .alive(nextCheck: until) }
            heldUntil = nil
        }
        return judge(at: now)
    }

    /// 三条规则，照此刻的时刻下判断。
    private mutating func judge(at now: Int64) -> Verdict {
        let limit = self.limit
        if now - lastAny >= limit { return .dead(.silent(nanos: now - lastAny)) }
        var next = lastAny + limit
        for channel in Channel.allCases {
            guard let base = quietSince(channel) else { continue }
            let quiet = now - base
            if quiet >= limit { return .dead(.channelSilent(channel, nanos: quiet)) }
            next = min(next, base + limit)
            guard !relaxed else { continue }
            let threshold = stallAfter(channel)
            guard quiet >= threshold else {
                entries[channel.rawValue].suspectedAt = nil
                next = min(next, base + threshold)
                continue
            }
            // 网络通不通：别的通道里最近收到过数据的那一条（取最新的）。
            let witness = Channel.allCases
                .filter { $0 != channel }
                .compactMap { other in entries[other.rawValue].lastInbound.map { (other, $0) } }
                .filter { now - $0.1 <= tuning.networkAliveWindow.nanos }
                .max { $0.1 < $1.1 }
            guard let witness else {
                // 没有证据说网络是通的：也许整条链路都断着，由前两条规则管。
                entries[channel.rawValue].suspectedAt = nil
                continue
            }
            guard let suspected = entries[channel.rawValue].suspectedAt else {
                entries[channel.rawValue].suspectedAt = now
                next = min(next, now + tuning.stallConfirmation.nanos)
                continue
            }
            let confirmAt = suspected + tuning.stallConfirmation.nanos
            if now >= confirmAt, witness.1 > suspected {
                return .dead(.channelStalled(channel, nanos: quiet, witness: witness.0))
            }
            if now < confirmAt { next = min(next, confirmAt) }
            // 过了确认的时刻、别的通道还没有新数据：等它的下一个包（那时 `worthEvaluating` 为真）。
        }
        return .alive(nextCheck: max(next, now + 1))
    }
}
