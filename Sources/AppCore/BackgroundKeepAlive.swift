import CastLinkPorts
import Foundation

/// 循环播一段静音的那一头。苹果平台上的实现去配声音会话、建播放器；这里只说它要会什么。
///
/// 实现要守的三条：
/// - 声音会话要带「和别人混着放」：不带的话我们一激活，手机上正在放的音乐（要投到车上的那一路）会被打断。
///   会话的类别已经是别人选好的「播放」或「边播边录」时不改类别，只补上这一项。
/// - 用播放器循环播，不要另起一个声音引擎：引擎在声音配置变化时会重启，能把声音流的建立卡住好几秒。
/// - 播的是音量为 0 的静音。
///
/// 另外三条约定：
/// - 这几个方法都要很快返回、不等别的事：`play` 是在「投屏要开始了」的那一刻被等着的，它卡住，这一次投屏就卡在
///   「正在连接」。
/// - 只播不录：不把会话的类别设成「边播边录」，不碰麦克风权限。
/// - 不把声音去向的描述（耳机、车机、手机的名字）交给诊断：这里的接口本来就不带这些，实现里也不要另记。
public protocol SilentPlayback: Sendable {
    /// 配好声音会话并开始循环播；已经在播也算成。`rebuild` 为真时先丢掉旧的播放器
    /// （系统的媒体服务重置之后，旧的播放器作废了）。起来了返回 true。
    func play(rebuild: Bool) -> Bool
    /// 现在是不是真的在播。
    func isPlaying() -> Bool
    func stop()
    /// 现在是不是该让着别人——多半正在通话或录音：会话的类别是「录音」；或者是「边播边录」而模式不是默认的；
    /// 或者声音正从蓝牙通话（HFP）、听筒出去。只看种类，不读任何设备的名字。
    /// 答「是」的时候规则不会来叫 `play`：这时候去激活声音会话，抢的是通话的声音。
    func shouldYield() -> Bool
}

/// 投屏期间不让系统把 App 挂起：规则这一半。
///
/// 手机一锁屏或一离开 App，系统约 10 秒后把 App 挂起，监听口没人接，投屏就断。声明了音频后台模式的 App
/// 只要一直在放声音就不会被挂起，所以投屏期间循环播一段静音。这里管的是什么时候开、什么时候关、被停了怎么办、
/// 什么时候要让着通话；真去播的是 `SilentPlayback`。
///
/// - **在前台、发起投屏之前开**，投完再关。等到退到后台才开可能拿不到声音会话。
/// - **被停了就重新播**：声音被打断结束时（系统说不说「可以恢复」都恢复——不出声就等于被挂起）；系统的媒体
///   服务重置时（旧播放器作废，要新建）；声音的去向变了而且发现没在播时；另外每隔一小会儿看一眼，没在播就
///   重新播，兜住别的停法。
/// - **通话的时候让着**：
///   「被打断」开始到结束之间不去重新播；声音的去向进出蓝牙通话时停 5 秒不去重新播，回到蓝牙放音乐的那一种
///   就立刻恢复；每次要播之前先问一句 `shouldYield()`，该让就不播。不让的话，兜底那一眼会每隔一小会儿
///   把声音会话重新激活一次，抢通话的声音。让着的代价是这一段没有静音在播，App 在后台可能被挂起。
/// - **「被打断」开始之后不保证等得到「结束」**（App 在后台、焦点来回切的时候系统常常不补发）。干等的话
///   这一次保活从此一直让着：兜底那一眼、进后台那一下全被挡住，锁屏约 10 秒 App 被挂起，投屏就断了，一直到
///   下一次投屏才从头来（开车时导航提示、来电、语音助手都会触发）。所以：
///   - 打断开始满 `interruptionPatience`（15 秒）还没等到「结束」，就不再只凭这一条让着——之后每一眼照常先问
///     `shouldYield()`：还在通话（声音从听筒 / 蓝牙通话出去、会话在录音）接着让；不是了就重新播，播起来这次
///     打断就算过去了。没播起来（系统还不让）隔 `overdueRetryEvery`（10 秒）再试，不是每 2 秒去激活一次。
///   - 声音的去向回到蓝牙放音乐的那一种（A2DP）= 通话结束了：当场算打断过去了，不等那 15 秒。
///   这样恢复的那一笔带 `interruptedMs=`（从打断开始到这时多久）。15 秒怎么来的：系统给后台任务的时间约
///   30 秒，苹果那一层在后台被打断时会补申请一段，要在那一段用完之前恢复；比 15 秒再短，平常
///   一句语音助手还没说完就去试了。
/// - **投屏开始的那一刻没播起来也算开着**：正接着电话、刚被别的
///   App 占了声音、系统一时不让播——原来这样就算「没开起来」：每隔一小会儿的那一眼没挂上，「打断结束」「回到
///   蓝牙放音乐」这些通知全被当成不相干的丢掉，电话挂了保活也不再起来，只剩进后台时的几次补开；通话比那几秒
///   长，就再也不起来，App 在后台被挂起。现在投屏一开始（用户让保活的话）就算开着、那一眼就挂上：让着的记
///   `held reason=call`，系统不让的记 `failed`，之后和中途被停掉一样对待——该让时让着，能播了就播起来（那一笔
///   是 `revived`，没有 `started`）。这样开着、还一次都没播起来的时候用户把开关关了，就不再去播。
/// - **正投着回到前台叫一声**（同一处）：切去相机扫码、被语音打断之后回到 App，系统常常不补发「打断结束」。
///   人已经回到前台了，记着的那次打断就算过去了：没在播就当场播起来（还在通话的照旧让着）。不这样的话紧接着
///   再锁屏，进后台那一下还被「正被打断着」挡住，要等满 15 秒——App 多半已经被挂起了。
/// - 恢复的记录只留前 3 次，之后每 10 次留一条，免得会话来回抖的时候把诊断刷满。
///
/// 记的是 `app.keepalive`：`status=started`、`status=failed`（开的时候没播起来）、
/// `status=revived reason=… n=…`、`status=revive_failed reason=… n=…`、`status=held reason=…`（让着，
/// 每换一种原因记一条）、`status=stopped revives=…`。恢复的 `reason` 是 `interruption`、`media_reset`、
/// `route`、`watchdog`、`background`、`foreground` 之一；让着的 `reason` 是 `interruption`、`hfp`、`call` 之一。
/// 恢复那两种带着 `interruptedMs=` 的，是打断的「结束」没等到、自己恢复的。
/// 打断通知里另带的两样只管记下来（`InterruptionDetail`）：`held reason=interruption` 多一项 `why=`（系统说的
/// 被打断的原因），打断结束之后恢复的那一笔多一项 `resume=1|0`（系统说没说可以恢复）。系统没给就没有这一项。
public final class BackgroundKeepAlive: @unchecked Sendable {
    /// 声音的去向怎么变的。只分三种，不带任何设备的名字。
    public enum RouteChange: Sendable, Equatable {
        /// 回到了蓝牙放音乐的那一种（A2DP）：通话结束了。
        case backToMediaBluetooth
        /// 变之前或变之后有一头是蓝牙通话（HFP）：正在进出通话。
        case involvesHandsFree
        /// 别的（插拔耳机、接上车……）。
        case other
    }

    /// 系统那边出的事。
    public enum Disturbance: Sendable, Equatable {
        /// 声音被打断了（来电、闹钟……）。
        case interruptionBegan
        /// 打断结束了。
        case interruptionEnded
        /// 系统的媒体服务重置了：所有播放器都作废。
        case mediaServicesReset
        /// 声音的去向变了。
        case routeChanged(RouteChange)
    }

    /// 一条打断通知里另带的两样。**只为记录**，规则不拿它们做判断：不管因为什么被打断都先让着，系统说不说
    /// 「可以恢复」都恢复。仅记下开始与结束时无法区分打断原因与恢复标记，因此把这两项一并写入诊断。
    public struct InterruptionDetail: Sendable, Equatable {
        /// 「开始」是因为什么：系统给的原因，苹果那一半翻成一个词（`default` 别的声音把它打断了、`route` 声音的
        /// 去向断了、`mic` 内置麦克风被静音、`suspended` App 被挂起过——系统 16 起不该再有；不认识的是那个数）。
        /// 系统没给是 nil。
        public var why: String?
        /// 「结束」时系统说没说「可以恢复」。系统没给是 nil。
        public var resume: Bool?

        public init(why: String? = nil, resume: Bool? = nil) {
            self.why = why
            self.resume = resume
        }
    }

    public static let topic = "app.keepalive"
    /// 隔多久看一眼还在不在播。
    public static let watchInterval = TimeSpan.seconds(2)
    /// 声音的去向进出蓝牙通话之后，多久之内不去重新播。
    public static let handsFreeCooldown = TimeSpan.seconds(5)
    /// 「被打断」开始之后等「结束」等多久；过了还没等到，就不再只凭「被打断着」让着（见上面的说明）。
    public static let interruptionPatience = TimeSpan.seconds(15)
    /// 等过了头之后自己去恢复、没播起来：隔多久再试。
    public static let overdueRetryEvery = TimeSpan.seconds(10)
    /// 进后台时没开起来：隔这么久各再开一次。系统给后台的那几秒里就这几次机会。
    public static let backgroundRetryDelays: [TimeSpan] = [
        .milliseconds(500), .milliseconds(1000), .milliseconds(1500),
    ]

    private let playback: any SilentPlayback
    private let clock: any TimeSource
    private let notes: (any DiagnosticNotes)?
    /// 用户让不让保活。每到要开的时候现问（设置随时会改）；不让的时候一次都不去播。
    private let isAllowed: @Sendable () -> Bool

    private let lock = NSLock()
    private var running = false
    private var revives = 0
    private var watch: (any CancelToken)?
    /// 每开一次加一：上一次开的时候挂的定时器到点了，认得出自己已经过期。
    private var generation = 0
    /// 正被打断着（「开始」来了，「结束」还没来）：从什么时候起。没被打断着是 nil。
    private var interruptedSince: Instant?
    /// 等「结束」等过了头、自己去恢复没播起来：这个时刻之前不再试。
    private var overdueRetryAt: Instant?
    /// 这个时刻之前不去重新播（进出蓝牙通话之后的冷却）。
    private var quietUntil: Instant?
    /// 媒体服务重置过、还没用新播放器播起来：下一次播要先新建。
    private var rebuildPending = false
    /// 现在因为什么让着（记过一条了）；没在让是 nil。
    private var held: String?
    /// 记那一条时带的 `why=`（系统说的被打断的原因）；没带是 nil。
    private var heldWhy: String?
    /// 进后台之后排着的那一次补开；每排一轮加一，过期的认得出自己。
    private var retry: (any CancelToken)?
    private var retryRound = 0
    /// 每喊一次停加一（没开着时也加）：正开到一半的那一次认得出「这当口被喊过停」。
    private var stopCalls = 0
    /// 这一次开着以来播起来过（开的那一下，或者之后恢复的）。开着而一次都没播起来过的时候，用户把开关关了
    /// 就不再去播。
    private var playedThisRun = false

    /// - Parameter isAllowed: 用户让不让保活（设置里的开关）。不给就是一直让。
    public init(
        playback: any SilentPlayback, clock: any TimeSource, notes: (any DiagnosticNotes)?,
        isAllowed: @escaping @Sendable () -> Bool = { true }
    ) {
        self.playback = playback
        self.clock = clock
        self.notes = notes
        self.isAllowed = isAllowed
    }

    /// 现在是不是在保活（开着；让着通话的那一段、开着而还没播起来的那一段也算开着）。
    public var isRunning: Bool { lock.withLock { running } }

    /// 开始保活。已经开着时什么都不做、返回 true；没播起来（系统不让，或者正该让着通话）返回 false、不算
    /// 开着，调用方可以过一会儿再试。每开一次都从头来：上一次留下的「被打断着」「冷却」不算数。
    ///
    /// 投屏开始的那一刻走的不是这里，是「没播起来也算开着」的那一种（见 `castWillStart`）。
    @discardableResult
    public func start() -> Bool {
        begin(standingBy: false)
    }

    /// - Parameter standingBy: 没播起来也算开着：每 2 秒的那一眼照样挂上，之后和中途被停掉一样对待。
    /// - Returns: 这一刻是不是在播（已经开着的不看，答 true）。
    private func begin(standingBy: Bool) -> Bool {
        let stopsSeen: Int? = lock.withLock { running ? nil : stopCalls }
        guard let stopsSeen else { return true }
        // 没播起来的原因：正该让着通话（`call`），或者系统不让（nil）。
        var yielding = false
        var played = false
        if playback.shouldYield() {
            yielding = true
        } else {
            played = playback.play(rebuild: false)
        }
        guard played || standingBy else {
            notes?.note(Self.topic, yielding ? ["status": "held", "reason": "call"] : ["status": "failed"])
            return false
        }
        // 播是在锁外做的：这当口要是正好被喊了停（补开的那几次是定时器叫的，不和「投屏结束」排队），喊停的
        // 那一头看到的是「没开着」、什么也没停。这里要是照旧记成开着，静音和每 2 秒看一眼就没人管了，一直
        // 到下一次投屏结束。所以回头看一眼：被喊过停就不算开起来，把刚播的停掉。
        let outcome = lock.withLock { () -> StartOutcome in
            guard !running else { return .alreadyRunning }
            guard stopCalls == stopsSeen else { return .stoppedMeanwhile }
            running = true
            revives = 0
            generation += 1
            interruptedSince = nil
            overdueRetryAt = nil
            quietUntil = nil
            rebuildPending = false
            held = yielding ? "call" : nil
            heldWhy = nil
            playedThisRun = played
            return .started(round: generation)
        }
        switch outcome {
        case .alreadyRunning:
            return true
        case .stoppedMeanwhile:
            // 喊停之后别人又开起来了的话，在播的是它的，不动。
            if played, !lock.withLock({ running }) { playback.stop() }
            return false
        case .started(let round):
            if played {
                notes?.note(Self.topic, ["status": "started"])
            } else if yielding {
                notes?.note(Self.topic, ["status": "held", "reason": "call"])
            } else {
                notes?.note(Self.topic, ["status": "failed"])
            }
            armWatch(round)
            return played
        }
    }

    private enum StartOutcome {
        case started(round: Int)
        case alreadyRunning
        case stoppedMeanwhile
    }

    /// 停止保活。没开着时只把排着的补开撤掉。
    public func stop() {
        cancelBackgroundRetries()
        let ended: (token: (any CancelToken)?, revives: Int)? = lock.withLock {
            stopCalls += 1
            guard running else { return nil }
            running = false
            generation += 1
            let token = watch
            watch = nil
            return (token, revives)
        }
        guard let ended else { return }
        ended.token?.cancel()
        playback.stop()
        notes?.note(Self.topic, ["status": "stopped", "revives": "\(ended.revives)"])
    }

    /// 系统那边出了事（由苹果那一半的适配器听到通知时调）。
    ///
    /// - Parameter detail: 打断通知里另带的两样，只记不判（见 `InterruptionDetail`）；别的几种事不看它。
    public func disturbed(_ kind: Disturbance, detail: InterruptionDetail = InterruptionDetail()) {
        switch kind {
        case .interruptionBegan:
            let now = clock.now()
            let began = lock.withLock { () -> Bool in
                guard running else { return false }
                // 已经被打断着、还在等「结束」的工夫里又来一条「开始」：还是从头一条算起（连着来的「开始」不把
                // 等的时间一再往后推）。等过了头之后来的是新的一次打断：从它算起，重新等。
                if let since = interruptedSince, now.nanos &- since.nanos < Self.interruptionPatience.nanos {
                    return true
                }
                interruptedSince = now
                overdueRetryAt = nil
                return true
            }
            if began { hold("interruption", why: detail.why) }
        case .interruptionEnded:
            lock.withLock {
                interruptedSince = nil
                overdueRetryAt = nil
            }
            revive(reason: "interruption", onlyIfSilent: false, resume: detail.resume)
        case .mediaServicesReset:
            lock.withLock { if running { rebuildPending = true } }
            revive(reason: "media_reset", onlyIfSilent: false)
        case .routeChanged(.backToMediaBluetooth):
            // 通话结束了：冷却不用等了；正被打断着的话，这次打断也算过去了（「结束」那一条可能不来）。
            lock.withLock {
                quietUntil = nil
                interruptedSince = nil
                overdueRetryAt = nil
            }
            revive(reason: "route", onlyIfSilent: true)
        case .routeChanged(.involvesHandsFree):
            let until = clock.now().adding(Self.handsFreeCooldown)
            let cooling = lock.withLock { () -> Bool in
                guard running else { return false }
                quietUntil = until
                return true
            }
            if cooling { hold("hfp") }
        case .routeChanged(.other):
            revive(reason: "route", onlyIfSilent: true)
        }
    }

    private enum Gate {
        case notRunning
        case hold(String)
        /// - Parameter overdueSince: 不是 nil：正被打断着、等「结束」等过了头，这一次是自己去恢复。
        case open(overdueSince: Instant?)
    }

    /// 重新播一次——除非现在该让着。`onlyIfSilent`：还在播就不动它。返回之后是不是在播。
    ///
    /// - Parameter resume: 这一次是「打断结束」叫来的、系统说了可不可以恢复：记进这一笔（`resume=1|0`），
    ///   做法不因它而变。
    @discardableResult
    private func revive(reason: String, onlyIfSilent: Bool, resume: Bool? = nil) -> Bool {
        if onlyIfSilent, playback.isPlaying() { return true }
        // 开着而一次都没播起来过，这当口用户把开关关了：不去播（播起来过的照旧管到这一次投屏结束）。
        if !lock.withLock({ playedThisRun }), !isAllowed() { return false }
        let now = clock.now()
        // 先看自己记着的两样：正被打断着、还在冷却里。
        let gate = lock.withLock { () -> Gate in
            guard running else { return .notRunning }
            if let since = interruptedSince {
                // 「结束」还等得起，或者刚自己试过一次没播起来：接着让。
                if now.nanos &- since.nanos < Self.interruptionPatience.nanos { return .hold("interruption") }
                if let retryAt = overdueRetryAt, now < retryAt { return .hold("interruption") }
            }
            if let until = quietUntil {
                if now < until { return .hold("hfp") }
                quietUntil = nil
            }
            return .open(overdueSince: interruptedSince)
        }
        let overdueSince: Instant?
        switch gate {
        case .notRunning:
            return false
        case .hold(let why):
            hold(why)
            return false
        case .open(let since):
            overdueSince = since
        }
        // 再问播放那一头：声音正从听筒或蓝牙通话出去、会话在录音，也让。
        if playback.shouldYield() {
            hold("call")
            return false
        }
        let turn: (count: Int, round: Int, rebuild: Bool)? = lock.withLock {
            guard running else { return nil }
            revives += 1
            return (revives, generation, rebuildPending)
        }
        guard let turn else { return false }
        let revived = playback.play(rebuild: turn.rebuild)
        // 播是在锁外做的：这当口要是正好停了保活（或者停了又开了一次），这一下就把已经停掉的静音又播了起来，
        // 之后没人管它。回头再看一眼，不是原来那一次了就把它停掉。
        let current = lock.withLock { () -> Bool in
            guard running, generation == turn.round else { return false }
            if revived {
                rebuildPending = false
                held = nil
                heldWhy = nil
                playedThisRun = true
            }
            // 等「结束」等过了头、自己恢复的这一次：播起来了，这次打断就算过去了（这当口「结束」来了、或者又来了
            // 一条新的「开始」的话，记着的已经不是那一次，不动）；没播起来，过一阵再试。
            if let overdueSince, interruptedSince == overdueSince {
                if revived {
                    interruptedSince = nil
                    overdueRetryAt = nil
                } else {
                    overdueRetryAt = now.adding(Self.overdueRetryEvery)
                }
            }
            return true
        }
        guard current else {
            if revived, !lock.withLock({ running }) { playback.stop() }
            return false
        }
        // 自己恢复的那几笔不受「只留前 3 次」管：一次投屏里没几回，每一回都要看得到。
        if turn.count <= 3 || turn.count % 10 == 0 || overdueSince != nil {
            var fields = [
                DiagnosticNote.Field("status", revived ? "revived" : "revive_failed"),
                .init("reason", reason),
                .init("n", "\(turn.count)"),
            ]
            if let resume { fields.append(.init("resume", resume ? "1" : "0")) }
            if let overdueSince {
                fields.append(.init("interruptedMs", "\((now.nanos &- overdueSince.nanos) / 1_000_000)"))
            }
            notes?.record(DiagnosticNote(topic: Self.topic, fields: fields))
        }
        return revived
    }

    /// 让着：同一种原因只记一条，换了原因再记。播起来之后清掉。
    ///
    /// - Parameter why: 系统说的被打断的原因（只有「开始」那条通知带），记成 `why=`。同一种让着的原因下，
    ///   它和记过的不一样才另记一条；不带它的（每 2 秒那一眼接着让）不另记。
    private func hold(_ reason: String, why: String? = nil) {
        let fresh = lock.withLock { () -> Bool in
            guard running else { return false }
            if held == reason, why == nil || why == heldWhy { return false }
            held = reason
            heldWhy = why
            return true
        }
        guard fresh else { return }
        var fields = [DiagnosticNote.Field("status", "held"), .init("reason", reason)]
        if let why { fields.append(.init("why", why)) }
        notes?.record(DiagnosticNote(topic: Self.topic, fields: fields))
    }

    /// 进后台的那一下没有静音在播：这一下试一次（开着的重新播，没开着的开）。返回之后是不是在播。
    private func tryInBackground() -> Bool {
        if isRunning { return revive(reason: "background", onlyIfSilent: true) }
        guard isAllowed() else { return false }
        return begin(standingBy: true)
    }

    /// 进后台时没播起来：按 `backgroundRetryDelays` 再试几次，播起来了、停了、用户不让了就不再试。
    private func scheduleBackgroundRetry(step: Int, round: Int) {
        guard step < Self.backgroundRetryDelays.count else { return }
        let token = clock.schedule(after: Self.backgroundRetryDelays[step]) { [weak self] in
            guard let self else { return }
            guard self.lock.withLock({ self.retryRound == round }) else { return }
            guard self.isAllowed() else { return }
            if !self.tryInBackground() { self.scheduleBackgroundRetry(step: step + 1, round: round) }
        }
        let stale = lock.withLock { () -> Bool in
            guard retryRound == round else { return true }
            retry = token
            return false
        }
        if stale { token.cancel() }
    }

    private func cancelBackgroundRetries() {
        let token = lock.withLock { () -> (any CancelToken)? in
            retryRound += 1
            let token = retry
            retry = nil
            return token
        }
        token?.cancel()
    }

    private func armWatch(_ round: Int) {
        let token = clock.schedule(after: Self.watchInterval) { [weak self] in self?.watchFired(round) }
        let stale = lock.withLock { () -> Bool in
            guard running, generation == round else { return true }
            watch = token
            return false
        }
        if stale { token.cancel() }
    }

    private func watchFired(_ round: Int) {
        guard lock.withLock({ running && generation == round }) else { return }
        revive(reason: "watchdog", onlyIfSilent: true)
        armWatch(round)
    }
}

/// 控制器的三个时刻（`CastKeepAlive`）落到规则上。三个都是当场办完、不等别的事：慢不慢只看 `SilentPlayback.play`。
extension BackgroundKeepAlive: CastKeepAlive {
    /// 一次投屏要开始了：开保活。用户不让的时候什么都不做。这一刻没播起来（正接着电话、系统一时不让）也算
    /// 开着：那一眼照样挂上，电话挂了、能播了就播起来（见类型说明）。
    public func castWillStart() async {
        cancelBackgroundRetries()
        guard isAllowed() else { return }
        _ = begin(standingBy: true)
    }

    /// 没有在投的了：关保活。
    public func castDidEnd() async {
        stop()
    }

    /// 正投着进了后台。答的是「现在有没有静音在播」：开着而且在播就是保着；开着但没在播（刚被停掉、正让着
    /// 通话、开始时就没播起来）就当场再试一次，让着的时候不试；没开着（开始时用户还没让）就开。还是没在播
    /// 就照实答「没保着」，随后的几秒里再试几次（系统给后台的那几秒里就这几次机会；之后还有每 2 秒的那一眼）。
    /// 用户不让的时候不试，答「没保着」——这一次投屏会被系统挂起，控制器那边记得下来。
    public func appDidEnterBackgroundWhileCasting() async -> Bool {
        // 上一次进后台排的那一轮作废。
        cancelBackgroundRetries()
        guard isRunning || isAllowed() else { return false }
        if tryInBackground() { return true }
        scheduleBackgroundRetry(step: 0, round: lock.withLock { retryRound })
        return false
    }

    /// 正投着回到了前台。记着的「正被打断着」到此为止（人已经回到 App 了，「打断结束」多半不会补发）；没在播
    /// 就当场播起来——还在通话的照旧让着。开始时用户还没让、现在让了的，这时候开。
    public func appWillEnterForegroundWhileCasting() async {
        cancelBackgroundRetries()
        let wasRunning = lock.withLock { () -> Bool in
            guard running else { return false }
            interruptedSince = nil
            overdueRetryAt = nil
            return true
        }
        if wasRunning {
            revive(reason: "foreground", onlyIfSilent: true)
        } else if isAllowed() {
            _ = begin(standingBy: true)
        }
    }
}
