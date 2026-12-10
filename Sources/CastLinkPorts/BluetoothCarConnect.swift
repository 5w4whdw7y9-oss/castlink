import Foundation

/// 车机在蓝牙里给的、要手机去连的那个热点。只在内存里交接：打印、`dump`、调试器里都不出名称和密码。
public struct BluetoothCarNetwork: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var name: String
    /// 开放网络为空串。
    public var password: String

    public init(name: String, password: String) {
        self.name = name
        self.password = password
    }

    public var description: String { "BluetoothCarNetwork(password: \(password.isEmpty ? "none" : "set"))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// 车机对「请建网」的最后回答，读成这几种（「还在办」不算最后的回答，不到这里）。
public enum BluetoothCarNetworkAnswer: Sendable, Equatable {
    /// 车机开着热点，要手机去连：名称和密码。
    case join(BluetoothCarNetwork)
    /// 车机说网已经通了，没给热点。手机不在它的网上的话，这一句帮不上忙。
    case alreadyUp
    /// 车机要连手机开的热点。这条路我们不跟。
    case wantsPhoneHotspot
    /// 车机给的不是能照平常那样加入的热点（无线直连那一种）。
    case notJoinable
    /// 车机没放行（身份那一道没过）。
    case refused
    /// 说了要手机去连，可没给名称。
    case incomplete

    /// 记录里的词。不带名称、密码。
    public var word: String {
        switch self {
        case .join: return "join"
        case .alreadyUp: return "already_up"
        case .wantsPhoneHotspot: return "phone_hotspot"
        case .notJoinable: return "not_joinable"
        case .refused: return "refused"
        case .incomplete: return "incomplete"
        }
    }
}

/// 首页「蓝牙听到车机」那一行看的情形。
public enum BluetoothCarConnection: Sendable, Equatable {
    /// 没有可说的：还没听、没听上，或者已经交给投屏了。
    case none
    /// 蓝牙上听了至少一整段，没有像车机的。不能点；首页一台车机都没找到的时候照它说一句该怎么办
    /// （`CastPresentation.bluetoothNotHeardAdvice`）。`stillListening`：还在一段接一段地听，车机一露面就会
    /// 变成「听到了」；false 是听的那一头说了不会自己再听（`stoppedListening()`）——那一句要多说怎么让它再听。
    case notHeard(stillListening: Bool)
    /// 蓝牙上听到了一台像车机的，还没碰它。可以点。名字是它广播里的（没带名字为 nil）。
    case heard(name: String?)
    /// 用户点了，正在办。
    case working(Step)
    /// 没办成，说得出是哪一种。可以再点。
    case failed(Failure)

    public enum Step: String, Sendable, Equatable, CaseIterable {
        /// 上一次连车机蓝牙刚收场，等够间隔才连（`BluetoothCarConnector.gapBetweenAttempts`）：界面上说还要等。
        case resting
        /// 在蓝牙里找车机：起头的那一下蓝牙里没听到它，通道正听着广播，还没碰到任何一台。车机不在跟前时会
        /// 一直停在这一步，到通道听满为止——界面不能在这时候说「正在连接」。听到了、开始连才是 `reaching`。
        case searching
        /// 在连车机的蓝牙：听到它了（起头时就听到着的，或者通道刚听到的），正在连、建通道。
        case reaching
        /// 蓝牙连上了，通道过了一会儿还没建好：多半是车机和手机上各弹着一个配对框，等人点。只是给界面的一句
        /// 提示——系统不告诉 App 配对框弹没弹；已经配过对的车机这一步一闪而过，到不了这里。
        case pairing
        /// 连上了，在请车机准备热点（车机先答「在办」、再给结果）。
        case asking
        /// 车机答了「在办」（它在开热点）：隔一会儿再问一遍，一直问到整件事的时限。界面上换一句，让人看得出是在
        /// 等车机、最多等多久（别让「正在获取」一动不动几十秒）。
        case waiting
        /// 拿到热点了，交给投屏那一头：手机去连车机的 Wi‑Fi、在上面找到车机、开投。
        case handing
    }

    public enum Failure: String, Sendable, Equatable, CaseIterable {
        /// 蓝牙关着、没给权限，或者这台设备做不了。
        case bluetoothUnavailable
        /// 蓝牙里听满了一段，没有像车机的：这一回一台都没碰到（车机不在跟前，或者它的投屏应用没开着）。
        case carNotHeard
        /// 听到了像车机的，可连不上，或者连上的那一台不是车机（没有那个服务）。
        case carNotReached
        /// 车机要求先配对，配对没完成（点了取消、车机屏上没确认、到点没人点）。
        case pairingNotCompleted
        /// 这台车机不支持在蓝牙里准备网络（它自己说的，或者它的摆法我们不认）。
        case carDoesNotSupport
        /// 车机没放行。
        case carRefused
        /// 车机要连手机开的热点：这条路不跟，请照平常那样手动连。
        case carWantsPhoneHotspot
        /// 车机答了，可没给能去连的热点。
        case noNetworkGiven
        /// 整件事到点了（车机一直答「在办」、或者一直没答）。
        case timedOut
        /// 半路断了（车机先断、写不出去、回答读不懂）。
        case interrupted
    }
}

/// 手机的蓝牙此刻用不用得了——听广播的那一头在系统告诉它状态的那一下说的。关着、没允许这个 App 用的时候，
/// 蓝牙这条找车机的路是断的，屏上哪里都看不出来；界面拿它在那几处说一句（`CastPresentation.carsAtHome`）。
/// 没听过广播（系统的蓝牙许可还没问过）时没有这一项，界面什么都不说：那不算「没允许」。
///
/// 原始值就是记录里的词（`usable` / `off` / `not_allowed`）。
public enum BluetoothAvailability: String, Sendable, Equatable, CaseIterable {
    case usable
    /// 手机的蓝牙关着（系统开关，App 开不了）。
    case off
    /// 用户没允许这个 App 用蓝牙（系统不会再弹许可框，只能去系统设置里开）。
    case notAllowed = "not_allowed"
}

/// 界面用的口子：蓝牙听到车机之后「点一下，连上车机开投」。组合根没接这件事时界面拿不到它，那一行就不出现。
///
/// **听到广播不连、不写**：请车机准备热点不是只读的（车机自己连着的外部 Wi‑Fi 会被断开），所以听到了不自动起。
/// 去碰车机的只有两种：用户点了（`connect()`）；控制器来叫（`connectEvenIfNotHeard()` 那两个）——用户点了车机
/// 自己的那一行，或者上次用的那一台自动连上了、局域网那一路没投成，换到蓝牙这一路。
public protocol BluetoothCarConnecting: Sendable {
    /// 现在的情形，和之后的每一次变化。订上的那一下先给一次现在的。
    func connections() -> AsyncStream<BluetoothCarConnection>
    /// 手机的蓝牙用不用得了，和之后的每一次变化；还不知道（没听过广播）为 nil。订上的那一下先给一次现在的。
    func availabilities() -> AsyncStream<BluetoothAvailability?>
    /// 用户点了那一行（或者没成之后点「重试」）。正在办、没听到车机时什么都不做。
    func connect() async
    /// 用户不要了：还没拿到热点的话当场断开蓝牙，回到「听到了」。正交给投屏的那一下（`working(.handing)`）
    /// 叫投屏的那一下收不回来：记下「用户不要了」，等投屏那一头回话——没接的到此为止，开始了的这里接着停掉。
    /// 哪一种都回到「听到了」，不算没成。
    func cancel() async
}

/// 经蓝牙向车机要热点的那一回是怎么收的场（`BluetoothCarConnector.connectEvenIfNotHeardAndWait()`）。
public enum BluetoothCarAskOutcome: Sendable, Equatable {
    /// 要到了，交给了投屏那一头，它也接了：之后是一次平常的投屏，成不成看那一次。
    case handed
    /// 没成，为什么（和界面上那一行说的是同一个原因）。
    case failed(BluetoothCarConnection.Failure)
    /// 没起来（已经有一回在办、App 不在前台），或者中途被收了（用户点了停止、另一次投屏开始了、退到后台了）：
    /// 不算没成。
    case calledOff
}

/// 热点交给投屏那一头之后，它怎么答的（`BluetoothCarConnector.Cast`）。
public enum BluetoothCarCastAnswer: Sendable, Equatable {
    /// 接了：照「蓝牙听到的车机」的那一次投屏已经开始。
    case taken
    /// 没接，因为这时已经有一次投屏了（在投的、正在连的）：从用户点那一行到拿到热点的这几秒里，车机在网络上露了
    /// 面，上次用的那一台自动连上了，或者用户点了清单里的那一行。用户要的投屏在投着——不算没成。
    case alreadyCasting
    /// 没接，别的原因（这中间用户把投屏协议换成了别的一种、等上一次投屏收干净的工夫里又点了别的……）。不能当成
    /// 交出去了。
    case notTaken
}

extension BluetoothCarConnection {
    /// 正在办（从用户点了到交给投屏）。这期间只听不连的那一头要让开。
    public var isWorking: Bool {
        if case .working = self { return true }
        return false
    }
}

extension BluetoothCarConnecting {
    /// 不知道手机的蓝牙用不用得了的（演示用的、替身）：一直没有这一项，界面什么都不说。
    public func availabilities() -> AsyncStream<BluetoothAvailability?> {
        AsyncStream { continuation in
            continuation.yield(nil)
            continuation.finish()
        }
    }
}

/// 「听到 → 用户点 → 连车机蓝牙 → 请它准备热点 → 拿到名称密码 → 交给投屏」的平台无关那一半。
///
/// 连蓝牙、收发块是平台那一层的通道（`BluetoothCarLink`）；问哪几句、怎么读回答是协议内核给的脚本
/// （`BluetoothProbeScript`）；照脚本一步步问、各步的时限、「在办就再问」是 `BluetoothProbeRun`。这里把它们接起来，
/// 管三件事：界面看得到走到哪一步；每一种结局都落到一个说得出的原因上，没成就停在「可以再点」，**不自己重试**
/// （每连一次车机屏上都可能弹一次配对码）；拿到的名称密码只在内存里，交给投屏那一头就放手。
///
/// 时限都在下面那几层里（听 / 连接 / 建立各自的，整件事从蓝牙连上起 30 秒），这里不另设管收场的钟：
/// `BluetoothProbeRun` 每一条路都以一次 `finished` 收场，这里就以它为准。这里唯一的一个闹钟（`pairingHintAfter`）
/// 只换界面上的一句话，不收场、不碰通道。
///
/// 记录 `ble.connect`：`state=started`（起头时蓝牙里没听到着车机的带 `heard=0`：那一行先说「查找」，通道听到了
/// 才说「连接」）→ [`state=pairing`] → `state=opened` → `state=granted answer=join` →
/// `state=handed`（交接的那一下用户点了停止的是 `state=cancelled why=user`，开始了的那一次投屏随即被停掉）；
/// 没成是 `state=failed reason=<Failure> ending=<探测怎么收的场> [answer=<车机最后答的哪一种>]`
/// （`ending` 另有三个这里自己的词：`noScript`、`noLink`、`castNotTaken`）；半路不要了是
/// `state=cancelled why=user|background|cast`（`cast`：照平常那样开投了，蓝牙这一头让开，见 `castBegan()`）；
/// App 不在前台时来叫的不起，记 `state=not_started why=background`（见 `inForeground`）。
/// 不带名称、密码、是哪一台。问答的细节在 `ble.probe`（密码只有长度）。
public final class BluetoothCarConnector: BluetoothCarConnecting, @unchecked Sendable {
    public static let topic = "ble.connect"
    /// 「蓝牙等了多久、听到没有」，见 `noLongerHeard(afterListening:)`。
    public static let unheardTopic = "ble.unheard"
    /// 蓝牙连上之后这么久通道还没建好，界面上那一句换成「请确认配对」。已经配过对的车机建通道是一秒上下的事
    /// （找服务、订通知）；这个数没有实测的依据，是照「比平常建通道长、比人看到配对框再去读一句话短」取的。
    public static let pairingHintAfter = TimeSpan.seconds(2)
    /// 上一条和车机的蓝牙连接**真的断开**之后，至少隔这么久才再连它一次（用户紧跟着点「重试」的，那一行照样
    /// 转圈，连接等够了才开始）。**对车机轻**的三条之一：任何时候只有一条蓝牙连接（正在办
    /// 的时候再点什么都不做；上一条没真的断开，下一条不起——拿「断开了」当门，不拿钟估，见 `unreleased`）；一回里
    /// 「请建网」最多问 `EasyConnBluetooth.buildNetAsksAtMost` 遍、两遍之间隔 `buildNetAsksAgainAfter`；两回
    /// 之间隔这么久。实车上每回我们断开之后车机在蓝牙里都有一阵听不到（8 秒以上、约 90 秒、15 秒），这个
    /// 数取的是「不至于一断开就又连上去」，没有实车依据。
    public static let gapBetweenAttempts = TimeSpan.seconds(5)
    /// 蓝牙连上之后至少保持这么久才断开（办完了、没成、通道没建成、用户点了停止、App 退到后台都一样；结果当场
    /// 报，连接晚一点放）：亿连的车机连上约 1.5 秒后自己推一条通知，等它发完。
    ///
    /// App 退到后台时照样保满（`leftForeground()`）：进程被挂起之后闹钟不走，所以那时向系统要一小段后台时间
    /// （`BackgroundTime`）；要不到、或者系统说那一段快用完了，当场断。
    public static let holdAfterConnecting = TimeSpan.seconds(2)
    /// 断开之前要静默这么久：没有写出去还没被应的块，离最后一次读写满这么久才断。车机断连那一下撞上正在
    /// 进行的读写会崩；实车上车机的回答是我们写完之后 65–92 毫秒到的、一条回答
    /// 分十来块连着推——取的是它的好几倍。没有实车依据。
    public static let quietBeforeDisconnecting = TimeSpan.milliseconds(500)
    /// 为等静默，收场之后最多再等这么久就断（不比 `holdAfterConnecting` 长：等下一条的上限不因它变）。
    public static let disconnectsWithin = TimeSpan.seconds(2)
    /// 用户点了之后最多等多久才开始连：上一条连接还保着的那一段（连上满 2 秒、静默最多等 2 秒，取长的），加上
    /// 断开之后的间隔。界面上那一句里的秒数。
    public static let restsAtMost = TimeSpan(
        nanos: max(holdAfterConnecting.nanos, disconnectsWithin.nanos) + gapBetweenAttempts.nanos)
    /// 平常用的各项时限：带着上面那几条。
    public static let limits = BluetoothProbeRun.Limits(
        holdsAtLeast: holdAfterConnecting, quietBeforeClosing: quietBeforeDisconnecting,
        closesWithin: disconnectsWithin)

    /// 一条还没开始的蓝牙通道，和让它开始的那一下。
    public struct Link: Sendable {
        public var link: any BluetoothCarLink
        public var start: @Sendable () -> Void

        public init(link: any BluetoothCarLink, start: @escaping @Sendable () -> Void) {
            self.link = link
            self.start = start
        }
    }

    /// 造这一次要用的脚本。车机对「请建网」有了最后的回答时，脚本里的读器叫一次 `answered`（在通道报事件的
    /// 那个线程上）。造不出来（协议内核说这台手机的标识放不进一帧）为 nil。
    public typealias MakeScript =
        @Sendable (_ answered: @escaping @Sendable (BluetoothCarNetworkAnswer) -> Void) ->
        BluetoothProbeScript?
    /// 建一条通道（先不开始）：听到像车机的就连上去（脚本里点了名的只连那一台，`BluetoothProbeScript.only`），
    /// 事件报给 `events`。这台设备做不了为 nil。
    public typealias OpenLink =
        @Sendable (
            _ script: BluetoothProbeScript, _ events: @escaping @Sendable (BluetoothCarLinkEvent) -> Void
        ) -> Link?
    /// 拿到热点了：照「蓝牙听到的车机」开投（手机去连这个 Wi‑Fi、在上面找车机）。答 `.taken` 时那一次投屏已经
    /// 开始了；别的两种是投屏那一头没接（`BluetoothCarCastAnswer`）——不能当成交出去了。
    public typealias Cast =
        @Sendable (_ carName: String?, _ network: BluetoothCarNetwork) async -> BluetoothCarCastAnswer
    /// 车机说「网已经通了」、没给热点（`BluetoothCarNetworkAnswer.alreadyUp`）：直接在手机此刻
    /// 的网络上找它、开投。回话和 `Cast` 一样。
    public typealias CastOnPresentNetwork = @Sendable () async -> BluetoothCarCastAnswer
    /// 把刚才 `Cast` 开始的那一次投屏停掉：用户在交接的那一下点了停止，而那一次投屏还是开始了。
    public typealias StopCast = @Sendable () async -> Void
    /// 向系统要一小段后台时间（App 退到后台、上一条蓝牙连接还保着没断时用，见 `leftForeground()`）。要到了返回
    /// 「用完了」的那一下（这里叫一次）；要不到为 nil。`expiring`：系统说这一段快用完了——这里会当场把连接断掉，
    /// 再叫「用完了」。
    public typealias BackgroundTime =
        @Sendable (_ expiring: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)?

    private let makeScript: MakeScript
    private let openLink: OpenLink
    private let cast: Cast
    private let castOnPresentNetwork: CastOnPresentNetwork?
    private let stopCast: StopCast
    private let backgroundTime: BackgroundTime?
    private let notes: any DiagnosticNotes
    private let clock: any TimeSource
    private let limits: BluetoothProbeRun.Limits
    private let gap: TimeSpan

    /// 每台车机上一次「经蓝牙要到热点、在那个网络上找到了它」时连的那一台的记号存在哪（`carLocated(as:)`）。
    /// 不给就不存，每一回都算头一回。
    private let marksStore: (any KeyValueStore)?
    /// 这一回连上的那一台的记号（通道报的）；交给投屏、投屏接了之后挪到 `handedMarks`，等投屏那一头说
    /// 「在那个网络上找到它了」。
    private var marks: BluetoothCarMarks?
    private var handedMarks: BluetoothCarMarks?
    /// 下一回点名连哪一台、哪几台不是它（`aim(at:notThese:)` 说的）；起头的那一下取走、清空——只管紧接着的
    /// 那一回。
    private var aimed: BluetoothCarAim?
    /// 正在办的这一回点名连的那一台、哪几台不是它；没点名为 nil。
    private var wanted: BluetoothCarAim?

    private let lock = NSLock()
    private var state = BluetoothCarConnection.none
    /// 最近听到的那一台的名字；`heardAny` 是「听到过、还没说它不在了」。
    private var heardName: String?
    private var heardAny = false
    /// 一连几个整段没听到像车机的、加起来听了多少秒（`ble.unheard` 记的数）。
    private var unheardParts = 0
    private var unheardSeconds = 0
    /// 每点一次、每取消一次加一：迟到的事件、迟到的收场对不上号就不理。
    private var attempt = 0
    /// 有人等着它收场的那几回（`connectEvenIfNotHeardAndWait()` 起的）：还在办的记在 `awaited` 里，收了场的把
    /// 怎么收的记进 `endings`，等的那一头来取走。和改状态同一把锁、同一下记（`ended`）。
    private var awaited: Set<Int> = []
    private var endings: [Int: BluetoothCarAskOutcome] = [:]
    private var run: BluetoothProbeRun?
    private var answer: BluetoothCarNetworkAnswer?
    private var pairingHint: (any CancelToken)?
    /// 正交给投屏的那一下用户点了停止。
    private var abandonedWhileHanding = false
    /// 这一回是用户点车机自己的那一行起的（`connectEvenIfNotHeard()`：车机在网络上找到了，可名下没存着热点）。
    /// 这样起的没成之后，「车机已经在清单里」那一声（`dismiss()`）不把没成的那一句收走——它正是为清单里的这台
    /// 车机办的，用户要看得到为什么没成、接着去填热点；开投了、退到后台了才收。
    private var askedForListedCar = false
    /// 上一条和车机的蓝牙连接：起了、还没**真的断开**的那一次（是第几号、它的探测）——在办的，或者收场了连接还
    /// 保着 `holdAfterConnecting` 的。断开了为 nil（`released`）。**它在，下一条就不起**：`connect()` 先等它断开，
    /// 再等够间隔。
    private var unreleased: (attempt: Int, run: BluetoothProbeRun)?
    /// 上一条蓝牙连接是什么时候真的断开的（没连过为 nil）：见 `gapBetweenAttempts`。
    private var lastLinkEnded: Instant?
    /// `unreleased` 的那一条是**留着的**（车机答了热点 / 说网已经通了之后不断，见下面「要到之后连接留着」）：
    /// 是第几号。没有留着的为 nil。
    private var keptAttempt: Int?
    /// 此刻有没有一次投屏（`castBegan()` 到 `castEnded()` 之间）。退到后台时留着的那一条放不放看它。
    private var casting = false
    /// 退到后台时为了把上一条连接保满向系统要来的那一段后台时间：「用完了」的那一下。连接断开时叫。
    private var backgroundTimeEnds: (@Sendable () -> Void)?
    /// App 在前台（`leftForeground()` 到 `cameToForeground()` 之间为假）。**不在前台时不起新的蓝牙连接**
    /// （`begin`）：退到后台的那一下「在办的当场收」只管得到那时已经起了的；之后才来叫的——控制器试投到点转来
    /// 问车机，而它那一头晚一步才知道退了后台——起了就没人收，进程一被挂起就把车机的蓝牙占着。
    /// 在这里记着，和那一下收场同一把锁：先叫的被收掉，后叫的不起。
    private var inForeground = true
    /// 记录是在状态锁里记的（和改状态同一下）：几处同时改时，记录的先后就是状态改的先后；记一笔不回头叫这里，
    /// 也不叫醒谁。
    /// 往外报用的。报的那一下不拿着状态锁（`StateBroadcast` 开头说的：往流里送东西会去叫醒消费方，和消费方被
    /// 取消时的退订回调互相等）；`publishing` 只管先后——几处同时改时，报出去的最后一个就是最后的状态。
    // 起头的值是「还不知道」（里面那层 nil）：订上的人当场拿到它，不是什么都拿不到。
    private let availabilityBroadcast = StateBroadcast<BluetoothAvailability?>(
        initial: BluetoothAvailability??.some(nil))
    private var availability: BluetoothAvailability?
    private let broadcast = StateBroadcast<BluetoothCarConnection>(initial: BluetoothCarConnection.none)
    private let publishing = NSLock()
    private var published = BluetoothCarConnection.none

    /// - castOnPresentNetwork: 车机说网已经通了、没给热点时怎么开投。不给的照「车机没给热点」算没成。
    /// - backgroundTime: 怎么向系统要后台时间。不给的（用例、做不了的平台）等同要不到：退到后台时上一条连接
    ///   当场断。
    public init(
        makeScript: @escaping MakeScript, openLink: @escaping OpenLink, cast: @escaping Cast,
        castOnPresentNetwork: CastOnPresentNetwork? = nil,
        stopCast: @escaping StopCast, backgroundTime: BackgroundTime? = nil, notes: any DiagnosticNotes,
        clock: any TimeSource, limits: BluetoothProbeRun.Limits = BluetoothCarConnector.limits,
        gapBetweenAttempts: TimeSpan = BluetoothCarConnector.gapBetweenAttempts,
        marksStore: (any KeyValueStore)? = nil
    ) {
        self.marksStore = marksStore
        self.makeScript = makeScript
        self.openLink = openLink
        self.cast = cast
        self.castOnPresentNetwork = castOnPresentNetwork
        self.stopCast = stopCast
        self.backgroundTime = backgroundTime
        self.notes = notes
        self.clock = clock
        self.limits = limits
        self.gap = gapBetweenAttempts
    }

    // MARK: 听的那一头告诉它

    /// 蓝牙上听到了一台像车机的。正在办的时候不理（办的就是它）；没成之后又听到，那一句没成的话留着。
    public func heard(name: String?) {
        lock.withLock {
            heardAny = true
            if let name, !name.isEmpty { heardName = name }
            if unheardParts > 0 { noteUnheard("heard") }
            unheardParts = 0
            unheardSeconds = 0
            switch state {
            case .none, .heard, .notHeard: state = .heard(name: heardName)
            case .working, .failed: break
            }
        }
        publish()
    }

    /// 整整听了一段（`seconds` 秒），没有像车机的。「听到了」的那一行收起来，换成「没听到」（界面在一台车机都没
    /// 找到的时候照它说一句该怎么办）；没成的那一句留着（用户刚点过，要看得到为什么没成——再点会落到「没连上
    /// 车机」）；正在办的不动。
    ///
    /// 记录 `ble.unheard`（蓝牙等了多久、听到没有）：一连几段没听到，头一段记 `state=began`；之后听到了记
    /// `state=heard`，这一轮听完了还没听到记 `state=ended`（`stoppedListening()`）——后两种带着一共听了几段、
    /// 多少秒。用不着蓝牙了（开投了、网络上找到车机了、退到后台了）不另记：那一刻听的那一头自己有一笔
    /// `debug.ble param=stopped why=…`。
    public func noLongerHeard(afterListening seconds: Int = BluetoothSurveyPlanner.seconds) {
        lock.withLock {
            // 和车机的蓝牙连接留着的那一段里它不广播，听不到是应该的——连接在就是车机在，不算「没听到」。
            guard keptAttempt == nil else { return }
            // 蓝牙用不了的时候也不算：这一段是被蓝牙关掉收掉的（或者压根没听上），不是听满了没有。
            guard availability != .off, availability != .notAllowed else { return }
            heardAny = false
            heardName = nil
            unheardParts += 1
            unheardSeconds += seconds
            if unheardParts == 1 { noteUnheard("began") }
            switch state {
            case .none, .heard, .notHeard: state = .notHeard(stillListening: true)
            case .working, .failed: break
            }
        }
        publish()
    }

    /// 又起听了一段。上一轮听完了还没听到的（`notHeard(stillListening: false)`）：现在又在听了。
    public func listening() {
        lock.withLock {
            if state == .notHeard(stillListening: false) { state = .notHeard(stillListening: true) }
        }
        publish()
    }

    /// 听的那一头说：之后不会自己再听，直到下一次起头（App 回到前台……）。一直没听到的：「没听到」那一句
    /// 从此要多说怎么让 App 再听。
    public func stoppedListening() {
        lock.withLock {
            guard unheardParts > 0 else { return }
            endTheStretchOfNotHearing()
            if state == .notHeard(stillListening: true) { state = .notHeard(stillListening: false) }
        }
        publish()
    }

    /// 一连没听到的那几段到此为止：记一笔 `ended`（带着一共听了几段、多少秒），从头数。没有在数的不记。须持锁调用。
    private func endTheStretchOfNotHearing() {
        guard unheardParts > 0 else { return }
        noteUnheard("ended")
        unheardParts = 0
        unheardSeconds = 0
    }

    /// 用不着蓝牙这条路了：车机已经在网络上找到了（首页清单里有了）。「听到了」「没听到」「没成」的那一行都收
    /// 起来；正在办的不动。**为清单里那台车机办的那一回没成的那一句不收**（`askedForListedCar`）：车机在清单里
    /// 正是那一回的前提。
    public func dismiss() {
        dismiss(keepingWhatWasAskedForAListedCar: true)
    }

    private func dismiss(keepingWhatWasAskedForAListedCar keeps: Bool) {
        lock.withLock {
            heardAny = false
            heardName = nil
            unheardParts = 0
            unheardSeconds = 0
            switch state {
            case .heard, .notHeard: state = .none
            case .failed:
                if !(keeps && askedForListedCar) { state = .none }
            case .none, .working: break
            }
        }
        publish()
    }

    /// 须持锁调用。
    private func noteUnheard(_ what: String) {
        notes.note(
            Self.unheardTopic,
            ["state": what, "parts": "\(unheardParts)", "seconds": "\(unheardSeconds)"])
    }

    /// App 退到后台了：连着车机问到一半的当场收场，那一行收起来；回到前台重新听。已经交给投屏的不动。
    ///
    /// **上一条蓝牙连接这时还保着没断的**（连上不到 `holdAfterConnecting`：刚被这一下收场的、刚办完的）：App 被
    /// 挂起之后到点断开的那只闹钟不走，连接会一直占着车机，回到前台还可能和下一条叠上。
    /// 所以向系统要一小段后台时间把它保满——连上不到这么久就断，正是车机那一头没人验过的窗口，不为了退后台放弃；
    /// **要不到就当场断**，系统说那一段快用完了也当场断。连接断开的那一下把后台时间还
    /// 回去。记一笔 `state=background task=granted|refused|expired`（没有保着的连接时不记）。
    ///
    /// 从这一下起到 `cameToForeground()`，再来叫 `connect()` / `connectEvenIfNotHeard()` 的不起（见 `inForeground`）。
    public func leftForeground() {
        lock.withLock { inForeground = false }
        stop(why: "background")
        dismiss(keepingWhatWasAskedForAListedCar: false)
        // 留着的那一条：正投着的不放（进程因为投屏活着，之后收场时还管得了它，`castEnded()`）；没在投的放手——
        // 进程一被挂起就什么都做不了，车机却因为连着一直不广播，别的手机也找不到它。
        let (unreleasedNow, staysForTheCast) = lock.withLock { (unreleased, keptAttempt != nil && casting) }
        guard let held = unreleasedNow, !staysForTheCast else { return }
        held.run.letGo(why: "background")
        holdOnBackgroundTime(held.run, attempt: held.attempt)
    }

    /// App 在后台、有一条蓝牙连接还没断开（要保满连上之后的那两秒、要等静默）：进程一被挂起，到点断开的那只
    /// 闹钟就不走，连接会一直占着车机。所以向系统要一小段后台时间；**要不到就当场断**，系统说那一段快用完了
    /// 也当场断。连接断开的那一下把后台时间还回去（`released`）。已经断了的什么都不做。
    ///
    /// 退到后台的那一下（`leftForeground()`）和在后台里投屏收场、放掉留着的那一条的那一下（`castEnded()`）
    /// 都走这里。
    private func holdOnBackgroundTime(_ run: BluetoothProbeRun, attempt held: Int) {
        // 放手之后当场就断了的（留了一阵、早过了保持和静默的那两条）：没有要保满的了。
        guard lock.withLock({ unreleased?.attempt == held }) else { return }
        let ends = backgroundTime? { [weak self, run] in
            self?.notes.note(Self.topic, ["state": "background", "task": "expired"])
            run.releaseNow()
        }
        guard let ends else {
            notes.note(Self.topic, ["state": "background", "task": "refused"])
            return run.releaseNow()
        }
        notes.note(Self.topic, ["state": "background", "task": "granted"])
        // 要的工夫里连接已经断了、或者手上已经有一段（连着退了两回后台）：这一段用不着，当场还。
        let unused = lock.withLock { () -> Bool in
            guard unreleased?.attempt == held, backgroundTimeEnds == nil else { return true }
            backgroundTimeEnds = ends
            return false
        }
        if unused { ends() }
    }

    /// App 在前台：从这一下起又可以起蓝牙连接。和 `leftForeground()` 成对；组合根漏叫的话，退过一次后台之后
    /// 这条路就再也不起了。所以组合根有两处叫它，互不依赖：回到前台的那一声通知；每回问要不要听一轮蓝牙时，
    /// 系统说 App 此刻是活动的（`testTheCompositionRootWiresTheWholeWay` 拿源码文字钉着这两句）。多叫不碍事。
    public func cameToForeground() {
        lock.withLock { inForeground = true }
    }

    /// 照平常那样开投了——用户点了之后的那几秒里车机在网络上露了面，上次用的那一台自动连上了，或者用户点了
    /// 清单里的那一行。蓝牙这一头正在连车机、问热点的当场断开：那一次投屏用不着它，问到了热点再去开投只会把
    /// 刚开始的那一次顶掉重来。那一行收起来。
    ///
    /// 已经交给投屏的（`working(.handing)`）不动，也不记什么——这时候在投的多半就是它自己起的那一次；是不是
    /// 别处先开投了、把蓝牙这一次挡在了外面，由投屏那一头的回话说（`BluetoothCarCastAnswer.alreadyCasting`），
    /// 不靠这一声和那一句回话谁先到。
    public func castBegan() {
        lock.withLock { casting = true }
        stop(why: "cast")
        dismiss(keepingWhatWasAskedForAListedCar: false)
    }

    /// 那一次投屏收场了（控制器在一次投屏真的结束时说，`CastEnvironment.castEnded`；画面格式变了重来的那一趟
    /// 不说）。留着的那条蓝牙连接：App 在前台就接着留；**已经在后台的这一下放手**（投着退到后台时没放，是
    /// 因为进程还活着；投屏没了，进程随时会被挂起）。
    ///
    /// 放手之后还要等一会儿才断的（连上不满 2 秒、车机刚推过东西）：和退到后台时一样向系统要一小段后台
    /// 时间，要不到当场断（`holdOnBackgroundTime`）——不然那只闹钟跟着进程停摆，连接一直占着车机。
    public func castEnded() {
        let held = lock.withLock { () -> (run: BluetoothProbeRun, attempt: Int)? in
            casting = false
            guard !inForeground, let kept = keptAttempt, let unreleased, unreleased.attempt == kept else {
                return nil
            }
            return (unreleased.run, unreleased.attempt)
        }
        guard let held else { return }
        held.run.letGo(why: "cast_ended")
        holdOnBackgroundTime(held.run, attempt: held.attempt)
    }

    // MARK: BluetoothCarConnecting

    public func connections() -> AsyncStream<BluetoothCarConnection> {
        broadcast.subscribe()
    }

    public func availabilities() -> AsyncStream<BluetoothAvailability?> {
        availabilityBroadcast.subscribe()
    }

    /// 听广播的那一头说：手机的蓝牙此刻是这样。变了才记一笔 `ble.connect state=bluetooth availability=usable|off|
    /// not_allowed`、才告诉界面；每一段听广播开头都会来说一遍，同样的不重复。
    ///
    /// **变成用不了的那一下（关着、没允许），先前「听到了」「没听到」都作废**：那是蓝牙还开着时的事，现在听不了。
    /// 留着的话首页还摆着一台点了也连不上的车机、还说着「未通过蓝牙发现车机」，控制器也还当车机就在旁边。那一行
    /// 收起来（蓝牙用不了由界面另说一句），一连没听到的那几段到此为止（`ble.unheard state=ended`）；蓝牙开回来、
    /// 又听到了再摆。正在办的、没成的那一句不动：办着的那一回自己会走到「没要到」。
    public func bluetoothIs(_ now: BluetoothAvailability) {
        let changed = lock.withLock { () -> Bool in
            guard availability != now else { return false }
            availability = now
            notes.note(Self.topic, ["state": "bluetooth", "availability": now.rawValue])
            guard now != .usable else { return true }
            heardAny = false
            heardName = nil
            endTheStretchOfNotHearing()
            switch state {
            case .heard, .notHeard: state = .none
            case .none, .working, .failed: break
            }
            return true
        }
        guard changed else { return }
        availabilityBroadcast.send(now)
        publish()
    }

    /// 此刻蓝牙里听不听得到车机：听到过、还没说它不在了（听满一段没有、连过去发现一台都没碰到的都算不在了）。
    /// 正在办的那一回里也照这个说。
    public var hearsACar: Bool {
        lock.withLock { heardAny }
    }

    public func connect() async {
        await connect(evenIfNotHeard: false)
    }

    /// 紧接着的那一回（`connectEvenIfNotHeard()` / `connectEvenIfNotHeardAndWait()` / `connect()`）只连这一台：
    /// 蓝牙里听到的别的车机不连，旁边另有一台在广播也不会连到那一台。给 nil、给一份两样都空着的：不点名。
    /// 只管一回——那一回起没起来都清掉；不先说这一声的照老样子，听到像车机的就连。控制器知道要的是哪一台
    /// 用过的车机、它名下记着记号时说（`HotspotFlow.aim`）。
    ///
    /// `others` 是别的记着的车机的记号。点名的那一台这一回没听到（多半是它的记号变了）、恰好听到一台像车机的、
    /// 它又不在 `others` 里：通道照没点名时那样连它（`BluetoothNamedCar`），记一笔 `ble.connect state=stood_in`。
    public func aim(at marks: BluetoothCarMarks?, notThese others: [BluetoothCarMarks] = []) {
        aim(marks.map { BluetoothCarAim(only: $0, notThese: others) })
    }

    /// 同上，连同「许不许退」一起说（`BluetoothCarAim`）：控制器自己去的那几回不许退。
    public func aim(_ aim: BluetoothCarAim?) {
        lock.withLock { aimed = aim.flatMap { $0.only.namesACar ? $0 : nil } }
    }

    /// 用户点的是车机自己的那一行（这台车机名下没存着热点，要经蓝牙向它要）：蓝牙里
    /// 还没听到它也去连——通道自己先听一段（App 里是一段听的长度），听到像车机的才连，听不到以「没连上车机」
    /// 收场。正在办的时候什么都不做。
    public func connectEvenIfNotHeard() async {
        await connect(evenIfNotHeard: true)
    }

    /// 同上，**等这一回收了场才返回**，并说怎么收的：要到了交给了投屏、没成（为什么）、没起来或者中途被收了。
    /// 控制器自己接着办的那一种用它（上次用的那一台自动连上、局域网那一路没投成，换到蓝牙）：这一回办完了
    /// 没有，它得知道。等的是连接器自己往外报的状态，不另挂闹钟——这一回每一步的时限都在连接器和探测那一头，
    /// 总有收场的时候。
    public func connectEvenIfNotHeardAndWait() async -> BluetoothCarAskOutcome {
        // 先订上、再起头：这一回从起头到收场往外报的每一步都在这条流里。
        let states = connections()
        guard let mine = await connect(evenIfNotHeard: true, awaited: true) else { return .calledOff }
        for await _ in states {
            if let outcome = lock.withLock({ endings.removeValue(forKey: mine) }) { return outcome }
        }
        return .calledOff
    }

    /// 第 `mine` 号那一回收场了：有人等着它的话，把怎么收的记下。须持锁叫，和改状态同一下。
    private func ended(_ mine: Int, _ outcome: BluetoothCarAskOutcome) {
        if awaited.remove(mine) != nil { endings[mine] = outcome }
    }

    /// - Parameter awaited: 有人等着这一回收场（`connectEvenIfNotHeardAndWait()`）。
    /// - Returns: 起了头的这一回是第几号；没起来为 nil。
    @discardableResult
    private func connect(evenIfNotHeard: Bool, awaited: Bool = false) async -> Int? {
        guard let mine = begin(evenIfNotHeard: evenIfNotHeard, awaited: awaited) else { return nil }
        publish()
        // 上一条蓝牙连接还没真的断开、或者断开还不到间隔：先歇着（界面上说「还要等」），到时候接着办（`rested`）。
        // 不在这里挂着等：等的是「断开了」那一下和一只闹钟，都自己来叫。
        enum Rest {
            case no
            case untilReleased
            case some(TimeSpan)
            case gone
        }
        let rest = lock.withLock { () -> Rest in
            guard attempt == mine, Self.isSettingOut(state) else { return .gone }
            let rest: Rest
            if unreleased != nil {
                rest = .untilReleased
            } else if let ended = lastLinkEnded, clock.now().nanos &- ended.nanos < gap.nanos {
                rest = .some(TimeSpan(nanos: gap.nanos - (clock.now().nanos &- ended.nanos)))
            } else {
                return .no
            }
            state = .working(.resting)
            // `waitMs`：断开之后还要等多久。上一条还没断开的（`held=1`）是从它断开那一下起算的整段间隔。
            var fields: [DiagnosticNote.Field] = [.init("state", "resting")]
            if case .some(let wait) = rest {
                fields.append(.init("waitMs", "\(wait.nanos / 1_000_000)"))
            } else {
                fields.append(.init("waitMs", "\(gap.nanos / 1_000_000)"))
                fields.append(.init("held", "1"))
            }
            notes.record(DiagnosticNote(topic: Self.topic, fields: fields))
            return rest
        }
        switch rest {
        case .gone:
            break
        case .no:
            open(attempt: mine)
        case .untilReleased:
            // 接着办的那一下由 `released` 起：断开了，再等够间隔。上一条是留着的（要到过热点）：用户又来要
            // 一回（改连另一台、这台名下的热点清掉了），这一条先放——任何时候只有一条蓝牙连接。
            publish()
            lock.withLock { keptAttempt == nil ? nil : unreleased?.run }?.letGo(why: "replaced")
        case .some(let wait):
            publish()
            self.rest(wait, attempt: mine)
        }
        return mine
    }

    /// 歇这么久再接着办。闹钟的句柄不留：到点进锁核号、核还在歇着，对不上（这期间用户点了停止、又点了一回）就
    /// 不动。
    private func rest(_ wait: TimeSpan, attempt mine: Int) {
        guard wait.nanos > 0 else { return rested(attempt: mine) }
        _ = clock.schedule(after: wait) { [weak self] in self?.rested(attempt: mine) }
    }

    private func rested(attempt mine: Int) {
        let mineStill = lock.withLock { () -> Bool in
            guard attempt == mine, state == .working(.resting), unreleased == nil else { return false }
            state = settingOut
            return true
        }
        guard mineStill else { return }
        publish()
        open(attempt: mine)
    }

    /// 那一次的蓝牙连接真的断开了（当场断的、保满了才断的、被叫着断的、对方先断的、从头没连上的）：记下时刻，
    /// 退到后台时要来的那一段后台时间还回去；有一次正歇着等它断开的，从这一刻起再等够间隔。
    private func released(attempt mine: Int) {
        let after = lock.withLock { () -> (ends: (@Sendable () -> Void)?, resting: Int?) in
            guard unreleased?.attempt == mine else { return (nil, nil) }
            unreleased = nil
            if keptAttempt == mine { keptAttempt = nil }
            lastLinkEnded = clock.now()
            let ends = backgroundTimeEnds
            backgroundTimeEnds = nil
            return (ends, state == .working(.resting) ? attempt : nil)
        }
        after.ends?()
        if let resting = after.resting { rest(gap, attempt: resting) }
    }

    /// 建通道、开始连（这一回还是我的话）。
    private func open(attempt mine: Int) {
        let made = makeScript { [weak self] answer in self?.answered(answer, attempt: mine) }
        guard var script = made else { return fail(.interrupted, ending: "noScript", attempt: mine) }
        let named = lock.withLock { attempt == mine ? wanted : nil }
        script.only = named?.only
        script.notThese = named?.notThese ?? []
        script.mayStandIn = named?.mayStandIn ?? true
        let run = BluetoothProbeRun(
            script: script, notes: notes, clock: clock, limits: limits,
            askedAgain: { [weak self] _ in self?.carIsStillWorking(attempt: mine) },
            released: { [weak self] in self?.released(attempt: mine) }
        ) {
            [weak self] outcome in self?.finished(outcome, attempt: mine)
        }
        let opened = openLink(script) { [weak self, run] event in
            self?.saw(event, attempt: mine)
            run.handle(event)
        }
        guard let opened else { return fail(.bluetoothUnavailable, ending: "noLink", attempt: mine) }
        run.attach(opened.link)
        // 这中间用户点了取消：通道不开始，一个字节都不碰车机。
        let stillMine = lock.withLock { () -> Bool in
            guard attempt == mine else { return false }
            self.run = run
            unreleased = (mine, run)
            return true
        }
        guard stillMine else { return opened.link.close() }
        opened.start()
    }

    public func cancel() async {
        stop(why: "user")
    }

    /// 能点的时候（听到了、没成之后）进到「在连」（蓝牙里没听到着车机的是「在找」），返回这一次的号；正在办、
    /// 没听到时为 nil。
    /// `evenIfNotHeard`：没听到也算能点（`connectEvenIfNotHeard()`）。
    private func begin(evenIfNotHeard: Bool, awaited waits: Bool = false) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        let only = aimed
        aimed = nil
        // App 不在前台：不起（见 `inForeground`）。那一行什么都不变；记一笔，好知道有人来叫过。
        guard inForeground else {
            notes.note(Self.topic, ["state": "not_started", "why": "background"])
            return nil
        }
        switch state {
        case .heard: askedForListedCar = evenIfNotHeard
        // 没成之后再点（那一组的「重试」）：还是上一回那一种。
        case .failed: askedForListedCar = askedForListedCar || evenIfNotHeard
        case .none, .notHeard:
            guard evenIfNotHeard else { return nil }
            askedForListedCar = true
        case .working: return nil
        }
        attempt += 1
        if waits { awaited.insert(attempt) }
        wanted = only
        marks = nil
        answer = nil
        run = nil
        abandonedWhileHanding = false
        // 起头时蓝牙里听到着车机的，直接是「在连」。没听到着的先是「在找」：通道这时只是在听广播，听到了才去连
        // （那一下它报 `connecting`，见 `saw`）——车机不在跟前的人点了，看到的是「查找」，不是「连接」。
        // 记录里没听到着的那一种多带一个 `heard=0`。
        state = settingOut
        var fields: [DiagnosticNote.Field] = [.init("state", "started")]
        if !heardAny { fields.append(.init("heard", "0")) }
        // 点了名的那一种多带一个 `named=1`（是哪一台不进记录）。
        if only != nil { fields.append(.init("named", "1")) }
        notes.record(DiagnosticNote(topic: Self.topic, fields: fields))
        return attempt
    }

    /// 起了头、通道还没开的那一段是哪一步：蓝牙里听到着车机是「在连」，没听到着是「在找」。须持锁读。
    private var settingOut: BluetoothCarConnection {
        .working(heardAny ? .reaching : .searching)
    }

    /// 起了头、通道还没开的那两步（在找、在连）之一。
    private static func isSettingOut(_ state: BluetoothCarConnection) -> Bool {
        state == .working(.searching) || state == .working(.reaching)
    }

    private func stop(why: String) {
        let cancelled = lock.withLock { () -> (run: BluetoothProbeRun?, hint: (any CancelToken)?)? in
            guard case .working(let step) = state else { return nil }
            guard step != .handing else {
                if why == "user" { abandonedWhileHanding = true }
                return nil
            }
            ended(attempt, .calledOff)
            attempt += 1
            let running = run
            let hint = pairingHint
            run = nil
            answer = nil
            pairingHint = nil
            state = heardAny ? .heard(name: heardName) : .none
            notes.note(Self.topic, ["state": "cancelled", "why": why])
            return (running, hint)
        }
        guard let cancelled else { return }
        cancelled.hint?.cancel()
        publish()
        // 在锁外面叫：它收场时会回头叫 `finished`（那一次对不上号，不理）。通道还没建好就取消的没有它：
        // `connect()` 那一头看到号对不上，建好的通道不开始、当场关掉。
        cancelled.run?.stop()
    }

    // MARK: 这一次怎么走的

    private func saw(_ event: BluetoothCarLinkEvent, attempt mine: Int) {
        switch event {
        case .connected:
            // 闹钟到点和「通道建好了」「收场了」「不要了」可能撞上：到点的那一下进锁核号、核还停在「在连」，
            // 对不上就不动；那几处各自把它撤掉。它只换一句话。
            let hint = clock.schedule(after: Self.pairingHintAfter) { [weak self] in
                self?.pairingMayBeWaiting(attempt: mine)
            }
            let (kept, found) = lock.withLock { () -> (Bool, Bool) in
                guard attempt == mine, Self.isSettingOut(state), pairingHint == nil else {
                    return (false, false)
                }
                // 还停在「在找」的（通道没报「开始连」就报了连上，不该有）：连上了就是找到了，不留在那一句上。
                let found = state == .working(.searching)
                state = .working(.reaching)
                pairingHint = hint
                return (true, found)
            }
            if !kept { hint.cancel() }
            if found { publish() }
        case .opened:
            let noted = lock.withLock { () -> (any CancelToken)?? in
                guard attempt == mine else { return nil }
                switch state {
                case .working(.searching), .working(.reaching), .working(.pairing): break
                default: return nil
                }
                state = .working(.asking)
                let hint = pairingHint
                pairingHint = nil
                notes.note(Self.topic, ["state": "opened"])
                return .some(hint)
            }
            guard let noted else { return }
            noted?.cancel()
            publish()
        case .connecting:
            // 通道每连一台报一次：上一台连上了、发现不是车机（没有那个服务）、回头又听到一台再连的时候，上一台
            // 的闹钟不能留着——它会在没连着谁的时候把那一句换成「请确认配对」，还会顶掉这一台自己的闹钟。
            // 已经换成那一句的，退回「在连」。还在「在找」的（起头时没听到着车机）到这里才是「在连」：通道
            // 听到了像车机的一台，从这一刻起才碰到它。
            let stale = lock.withLock { () -> (any CancelToken)?? in
                guard attempt == mine else { return nil }
                let hint = pairingHint
                pairingHint = nil
                if state == .working(.pairing) || state == .working(.searching) {
                    state = .working(.reaching)
                }
                return .some(hint)
            }
            guard let stale else { return }
            stale?.cancel()
            publish()
        case .identified(let marks):
            lock.withLock {
                guard attempt == mine else { return }
                self.marks = marks
                // 点了名、连上的却不是记号对得上的那一台：通道走了退路（点名的那一台没听到，恰好听到的另一台
                // 认不出的）。记一笔，读记录的人看得出这一回连的不是照记号认的。
                if let only = wanted?.only,
                    !only.matches(device: marks.device, advertisement: marks.advertisement)
                {
                    notes.note(Self.topic, ["state": "stood_in"])
                }
            }
        case .received, .failed, .closed:
            break
        }
    }

    /// 经蓝牙要到热点的那一次投屏，在那个网络上找到了车机（控制器把热点记到它名下的那一刻说的，
    /// `CastEnvironment.bluetoothCarLocated`）。这一回连的那一台的两样记号，和上一次在这台车机名下记的比一比，
    /// 记一笔 `ble.connect state=confirmed adv= device=`——各是 `same` / `different` / `first`（这台车机名下头一回
    /// 有）/ `none`（这一回通道没报这一样）——再把这一回的存到它名下。比出来的结果这里不拿来做任何事；存下的那两样记号，控制器拿来认
    /// 「蓝牙里听到的是哪一台用过的车机」（`CastController.carRecognised`）。
    /// 没有交出去过的那一回（热点不是这里要来的）不记。
    public func carLocated(as receiver: String) {
        let marks = lock.withLock { () -> BluetoothCarMarks? in
            defer { handedMarks = nil }
            return handedMarks
        }
        guard let marks else { return }
        let key = Self.marksKeyPrefix + receiver
        let before = marksStore?.data(forKey: key).flatMap {
            try? JSONDecoder().decode(BluetoothCarMarks.self, from: $0)
        }
        func compared(_ now: String?, _ then: String?) -> String {
            guard let now else { return "none" }
            guard let then else { return "first" }
            return now == then ? "same" : "different"
        }
        notes.note(
            Self.topic,
            [
                "state": "confirmed", "adv": compared(marks.advertisement, before?.advertisement),
                "device": compared(marks.device, before?.device),
            ])
        // 这一回没报的那一样不盖掉上一次记的。
        let kept = BluetoothCarMarks(
            advertisement: marks.advertisement ?? before?.advertisement,
            device: marks.device ?? before?.device)
        if let data = try? JSONEncoder().encode(kept) { marksStore?.set(data, forKey: key) }
    }

    /// 每台车机的记号存在这个前缀加它的键下面。
    public static let marksKeyPrefix = "castlink.bluetooth.marks."

    private func pairingMayBeWaiting(attempt mine: Int) {
        let noted = lock.withLock { () -> Bool in
            guard attempt == mine, state == .working(.reaching) else { return false }
            pairingHint = nil
            state = .working(.pairing)
            notes.note(Self.topic, ["state": "pairing"])
            return true
        }
        guard noted else { return }
        publish()
    }

    /// 车机答了「在办」、又问了一遍：界面上从「在问」换成「在等车机」。只换一次、只记一笔。
    private func carIsStillWorking(attempt mine: Int) {
        let changed = lock.withLock { () -> Bool in
            guard attempt == mine, state == .working(.asking) else { return false }
            state = .working(.waiting)
            notes.note(Self.topic, ["state": "waiting"])
            return true
        }
        if changed { publish() }
    }

    private func answered(_ answer: BluetoothCarNetworkAnswer, attempt mine: Int) {
        lock.withLock {
            // 只认头一次的：车机再多答几条，照头一条办。
            guard attempt == mine, self.answer == nil else { return }
            self.answer = answer
        }
    }

    private func finished(_ outcome: BluetoothProbeRun.Outcome, attempt mine: Int) {
        enum Next {
            case hand(@Sendable () async -> BluetoothCarCastAnswer)
            case fail
        }
        let next = lock.withLock { () -> (Next, (any CancelToken)?)? in
            guard attempt == mine, case .working = state else { return nil }
            run = nil
            let hint = pairingHint
            pairingHint = nil
            let answer = self.answer
            self.answer = nil
            if case .join(let network)? = answer {
                state = .working(.handing)
                // 要到了：这一条蓝牙连接从此留着（探测那一头收场时没断，`BluetoothProbeRun` 的「留着」）。
                if unreleased?.attempt == mine { keptAttempt = mine }
                notes.note(Self.topic, ["state": "granted", "answer": "join"])
                let (cast, name) = (cast, heardName)
                return (.hand({ await cast(name, network) }), hint)
            }
            // 车机说网已经通了、没给热点：直接在当前网络上找它、开投（接了这件事的才算）。
            if answer == .alreadyUp, let castOnPresentNetwork {
                state = .working(.handing)
                if unreleased?.attempt == mine { keptAttempt = mine }
                notes.note(Self.topic, ["state": "granted", "answer": "already_up"])
                return (.hand(castOnPresentNetwork), hint)
            }
            let failure = Self.failure(ending: outcome.ending, answer: answer)
            state = .failed(failure)
            ended(mine, .failed(failure))
            // 通道听满了、一台像车机的都没听到：先前「听到着」的那一下作废（车机走开了、关了）。不清的话，刚说完
            // 「没听到车机」，紧跟着点「重试」又是「在连」、点停止又跳回「听到了」——说的都是一台刚确认没听到的
            // 车机。听到了没连上、连上的不是车机的那几种不清：那几种确实听到过。
            if failure == .carNotHeard {
                heardAny = false
                heardName = nil
            }
            var fields: [DiagnosticNote.Field] = [
                .init("state", "failed"), .init("reason", failure.rawValue),
                .init("ending", outcome.ending.rawValue),
            ]
            if let word = answer?.word { fields.append(.init("answer", word)) }
            notes.record(DiagnosticNote(topic: Self.topic, fields: fields))
            return (.fail, hint)
        }
        guard let next else {
            // 这一回已经不算数了（收场的那一下用户正好不要了、又点了一回）：车机要是答了「要到了」，探测那一头把
            // 连接留下了，可没有人用它——放。
            notUsed(attempt: mine)
            return
        }
        next.1?.cancel()
        // 车机答了「网已经通了」而这里不接那一种：探测那一头照「要到了」留下的连接没人用，放。同样放在说出
        // 「没成」之前。
        if case .fail = next.0 { notUsed(attempt: mine) }
        publish()
        switch next.0 {
        case .fail:
            break
        case .hand(let cast):
            // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 到这里热点已经拿到（或者车机说网通了）、蓝牙这一头办完了，叫投屏那
            // 一头的这一下收不回来——用户这时不要了（`cancel()`）只记下来，等它回话：开始了的由这里接着停掉。
            // ② 句柄不留：它只等投屏那一头的入口返回（那一次投屏开始了，或者那一头说不做），再加可能的一句
            // 「停掉」，没有别的可等。③ 回来改状态有代次守着（`handed`）。
            Task { [weak self, stopCast] in
                let answer = await cast()
                guard let self else { return }
                if self.handed(answer, attempt: mine) { await stopCast() }
            }
        }
    }

    /// 那一回留下的蓝牙连接没人用（没交给投屏、交了没接）：放手，照平常的保持 / 静默规矩断。没留着的什么都不做。
    private func notUsed(attempt mine: Int) {
        let run = lock.withLock { () -> BluetoothProbeRun? in
            guard unreleased?.attempt == mine else { return nil }
            if keptAttempt == mine { keptAttempt = nil }
            return unreleased?.run
        }
        run?.letGo(why: "not_used")
    }

    /// 投屏那一头回话了。返回 true 是「那一次投屏开始了，可用户在交接的那一下已经点了停止」：叫的那一头接着
    /// 把它停掉。
    private func handed(_ answer: BluetoothCarCastAnswer, attempt mine: Int) -> Bool {
        let taken = answer == .taken
        let outcome = lock.withLock { () -> (changed: Bool, stops: Bool, unused: Bool) in
            guard attempt == mine, state == .working(.handing) else { return (false, false, true) }
            let abandoned = abandonedWhileHanding
            abandonedWhileHanding = false
            if abandoned {
                // 用户在这一下点了停止：不是没成，回到「听到了」。投屏那一头没接的（界面那边的停止先到了）到此
                // 为止；接了、已经开始的，由这里停掉——界面手里的情形可能还停在上一步，它那一下「停止」
                // 不一定落在这一次投屏上。
                state = heardAny ? .heard(name: heardName) : .none
                ended(mine, .calledOff)
                notes.note(Self.topic, ["state": "cancelled", "why": "user"])
                return (true, taken, true)
            }
            switch answer {
            case .taken:
                // 之后是一次平常的投屏：成不成、为什么没成，都在投屏自己的界面和记录里。
                heardAny = false
                heardName = nil
                handedMarks = marks
                state = .none
                ended(mine, .handed)
                notes.note(Self.topic, ["state": "handed"])
            case .alreadyCasting:
                // 没接，因为已经有一次投屏了：别处先开投了（上次用的那一台自动连上了、用户点了清单里的那一行），
                // 投屏那一头把蓝牙这一次挡在了外面。用户要的投屏在投着——不是没成，那一行收起来。
                heardAny = false
                heardName = nil
                state = .none
                ended(mine, .calledOff)
                notes.note(Self.topic, ["state": "cancelled", "why": "cast"])
            case .notTaken:
                state = .failed(.interrupted)
                ended(mine, .failed(.interrupted))
                notes.note(
                    Self.topic, ["state": "failed", "reason": "interrupted", "ending": "castNotTaken"])
            }
            return (true, false, answer == .notTaken)
        }
        // 热点要到了，可没用上——投屏那一头没接（这中间换了投屏协议、又点了别的）、用户在交接的那一下点了停止、
        // 这一回已经不算数了：留下的那条连接放掉。接了的、已经有一次投屏在投的，留着。
        // 放在说出新的样子之前：看到「没成」「听到了」的人紧跟着再点一回时，这一条已经在放了（不用保满的已经
        // 断了），不会先撞上一条还留着的连接。
        if outcome.unused { notUsed(attempt: mine) }
        if outcome.changed { publish() }
        return outcome.stops
    }

    private func fail(_ failure: BluetoothCarConnection.Failure, ending: String, attempt mine: Int) {
        let noted = lock.withLock { () -> (any CancelToken)?? in
            guard attempt == mine, case .working = state else { return nil }
            run = nil
            answer = nil
            let hint = pairingHint
            pairingHint = nil
            state = .failed(failure)
            ended(mine, .failed(failure))
            notes.note(Self.topic, ["state": "failed", "reason": failure.rawValue, "ending": ending])
            return .some(hint)
        }
        guard let noted else { return }
        noted?.cancel()
        publish()
    }

    /// 探测怎么收的场、车机最后答的哪一种 → 界面说得出的原因。车机答了的照它答的说；没答到那一步的看收场。
    static func failure(ending: BluetoothProbeRun.Ending, answer: BluetoothCarNetworkAnswer?)
        -> BluetoothCarConnection.Failure
    {
        switch answer {
        case .refused?: return .carRefused
        case .wantsPhoneHotspot?: return .carWantsPhoneHotspot
        case .notJoinable?: return .carDoesNotSupport
        case .alreadyUp?, .incomplete?: return .noNetworkGiven
        case .join?, nil: break
        }
        switch ending {
        case .unavailable: return .bluetoothUnavailable
        // 听满了一段、一台像车机的都没听到：和「听到了、没连上」分开说——车机不在跟前的人看到的该是「没发现」。
        case .noCar: return .carNotHeard
        case .connectFailed, .connectTimedOut, .serviceMissing: return .carNotReached
        // 配对框弹着没人点的那一种系统不来回话，到点按「建立超时」收场（`BluetoothCarLinkCentral`）。
        case .pairingRequired, .setupTimedOut: return .pairingNotCompleted
        // 车机没说它支持建网（问能力那一句答完就不往下问了）；特征凑不成认得的摆法。
        case .declined, .unsupported: return .carDoesNotSupport
        case .noReply, .timedOut: return .timedOut
        // 每一步都问了、都有回答，可没有一条是「去连这个热点」。
        case .done: return .noNetworkGiven
        case .unreadable, .tooMuch, .badScript, .writeFailed, .subscribeFailed, .peerClosed, .closed,
            .stopped:
            return .interrupted
        }
    }

    // MARK: 往外报

    /// 状态改过之后叫，**不拿着状态锁叫**。把现在的状态报给订着的；和上一次报的一样就不报。
    private func publish() {
        publishing.withLock {
            let current = lock.withLock { state }
            guard current != published else { return }
            published = current
            broadcast.send(current)
        }
    }
}
