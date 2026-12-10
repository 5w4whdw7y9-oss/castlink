import CastLinkCore
import CastLinkPorts
import Foundation

/// 首页那张车机清单里的一台（`CastSnapshot.cars`）。清单是「用过的车机 ∪ 这一轮搜到的」，一台车一项；选定的投屏
/// 协议是车机那几种时才有内容。
///
/// **「这一行是哪一台」由控制器说**：这台车此刻在办什么、上一次怎么收的场，都挂在它这一项上（`activity`）。
/// 界面不按名字、不按「清单里只有一台」去认哪一行是同一台车。
public struct CarEntry: Sendable, Equatable, Identifiable {
    /// 这一行稳定的标识。同一台车换了地址、从搜到变成没搜到，都不变。
    /// - 用过的、网络上发现且带身份的：协议加网络身份（和 `settingsKey` 是同一个）。
    /// - 只在蓝牙里听到、还没和网络上的哪一台对上号的：`ble|` 加这台外设的摘要。
    /// - 网络上发现、可没有身份的（广播里不带标识的、手填地址的、扫描出来的）：协议加地址；地址变了就是另一行。
    ///   连上车机的网之后试连到的那一台，控制器知道是在替哪一台找：算在那一台名下，不另起一行。
    public var id: String
    /// 名字，原样（没清洗过）：网络上发现的用它报的；只在蓝牙里听到的用广播里的（没带为空）；没搜到的用记着的。
    public var name: String
    public var sinkID: SinkID
    /// 用过的：投出过画面，或者名下存着热点。没搜到也列着。
    public var remembered: Bool
    /// 最近一次投出画面的时刻（墙上的钟）。没投成过、从只记一台的旧版本升级上来的为 nil。
    public var lastUsedAt: Date?
    /// 是不是自动连接认的那一台（上次用的）。
    public var isLastUsed: Bool
    /// 这一轮是怎么搜到的；空的就是没搜到。是「听了、没听到」还是我们自己没在听，要看 `CarSearch`。
    public var found: CarFound
    /// 网络上发现的那一台（`found` 里有 `network` 时）：点了直接投它。
    public var receiver: ReceiverRow?
    /// 这台车名下存东西用的键（热点、屏幕 DPI、「自动连接」开关；`ReceiverInterfaceSize.key(for:)`）。名下存不了
    /// 东西的为 nil：扫描出来的、只在蓝牙里听到还没对上号的。它的「自动连接」开没开、为什么按着不自动连，照这把键
    /// 查快照里现成的两张表（`CastSnapshot.carAutoConnect`、`autoConnectHolds`），不另放进这一项。
    public var settingsKey: String?
    /// 没搜到的那一台：手机此刻在不在它上次出画面的那个网段上。没记过端点、或者它此刻搜到了，为 nil。
    public var phoneIsOnItsNetwork: Bool?
    /// 这台车此刻在办什么、用的哪条路。同一时刻最多一台不是 `none`。
    public var activity: CarActivity
    /// 正在删这一台（`CastController.deleteCar`，等钥匙串回话的那一下）：这时点它、自动连它都不起，界面跟着灰。
    public var isBeingDeleted: Bool
    /// 这一项刚并掉的那一行的 `id`：蓝牙里听到的那一台和网络上的这一台对上了号，蓝牙那一行并进这一行。只在
    /// 这一次运行里有；界面手里要是还拿着那个旧的 `id`，照它改指到这一行。没并过为 nil。
    public var absorbed: String?

    public init(
        id: String, name: String, sinkID: SinkID, remembered: Bool = false, lastUsedAt: Date? = nil,
        isLastUsed: Bool = false, found: CarFound = [], receiver: ReceiverRow? = nil,
        settingsKey: String? = nil, phoneIsOnItsNetwork: Bool? = nil, activity: CarActivity = .none,
        isBeingDeleted: Bool = false, absorbed: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sinkID = sinkID
        self.remembered = remembered
        self.lastUsedAt = lastUsedAt
        self.isLastUsed = isLastUsed
        self.found = found
        self.receiver = receiver
        self.settingsKey = settingsKey
        self.phoneIsOnItsNetwork = phoneIsOnItsNetwork
        self.activity = activity
        self.isBeingDeleted = isBeingDeleted
        self.absorbed = absorbed
    }

    /// 只在蓝牙里听到的那一台的 `id` 都以它开头。
    public static let bluetoothIDPrefix = "ble|"
}

/// 一台车这一轮是怎么搜到的：网络上发现的、蓝牙里听到的，可以两样都有。
public struct CarFound: OptionSet, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) { self.rawValue = rawValue }

    /// 手机现在所在的网络上发现了它（它自己宣告的，或者扫描出来的）。
    public static let network = CarFound(rawValue: 1 << 0)
    /// 最近听的那几段里收到过它的蓝牙广播。
    public static let bluetooth = CarFound(rawValue: 1 << 1)
}

/// 一次投屏是怎么够着车机的。
public enum CarRoute: Sendable, Equatable {
    /// 手机本来就在车机的网络上（点清单里的一行、自动连接、不带凭据的试投成了，或者车机在蓝牙里说网已经通了）。
    case presentNetwork
    /// 带着名下存着的热点，请系统去连。
    case savedHotspot
    /// 带着车机这一次在蓝牙里给的热点，请系统去连。
    case hotspotFromBluetooth
}

/// 请系统去连的那个车机热点是哪来的。
public enum CarHotspotSource: Sendable, Equatable {
    /// 名下存着的。
    case saved
    /// 车机这一次在蓝牙里给的。
    case fromBluetooth
}

/// 一台车此刻在办什么。
public enum CarActivity: Sendable, Equatable {
    case none
    /// 正经蓝牙向车机要热点，办到哪一步（`searching` 是只在听、还没碰到车机）。
    case bluetooth(BluetoothCarConnection.Step)
    /// 正请系统去连车机热点：已经等了几秒、最多等几秒。
    case joiningHotspot(elapsedSeconds: Int, limitSeconds: Int, hotspot: CarHotspotSource)
    /// 手机连上车机的热点了，正在那张网上找它（等它宣告、试连网关）。
    case locating(hotspot: CarHotspotSource)
    /// 一次投屏在走：阶段照旧看 `CastSnapshot.session`。
    case session(CarRoute)
    /// 上一次没成，App 不等人点、自己接着办的那一段（`AutoRetry`）：等着再试、等它出现、换到蓝牙去要热点；
    /// 这一轮已经自己再试过几次、最多几次。
    case retrying(AutoRetry.Step, retriesDone: Int, limit: Int)
    /// 要投它、可它此刻不在清单里，控制器记着、等它重新出现（`AwaitedReceiver`：存好热点接着重试的那一种）。
    case awaited(AwaitedReceiver.State)
    /// 上一次在这台车上是怎么收的场。开始新的一次（不管投哪一台）就没有了。
    case ended(CarEnding)
}

/// 上一次在一台车上怎么收的场。
public struct CarEnding: Sendable, Equatable {
    public enum Cause: Sendable, Equatable {
        /// 一次投屏的收场（用户停的、车机自己停的、没成和原因……）。
        case cast(SessionEnding.Cause)
        /// 经蓝牙向车机要热点那一段没成：还没到投屏那一步。
        case bluetooth(BluetoothCarConnection.Failure)
    }

    public var cause: Cause
    /// 那一次用的哪条路（热点是车机刚在蓝牙里给的，就是 `hotspotFromBluetooth`）。蓝牙那一段没成的，还没走到
    /// 哪条路上，为 nil。
    public var route: CarRoute?
    /// 收场的这一次之前，这一轮里 App 已经自己再试过几次（`SessionEnding.automaticRetries`）。
    public var automaticRetries: Int

    public init(cause: Cause, route: CarRoute? = nil, automaticRetries: Int = 0) {
        self.cause = cause
        self.route = route
        self.automaticRetries = automaticRetries
    }
}

/// 两路搜车机此刻各是什么情形（`CastSnapshot.carSearch`）。
///
/// 界面拿它分清「没搜到」是哪一种：**听了、没听到**才算「未发现」；我们自己没在听（停着、用不了、还没
/// 听满一个窗口）的那一路不出结论。蓝牙那一路听着的时候一段接一段、不歇（`BluetoothSurveyPlanner`），所以没有
/// 「歇着」这一种。说的始终是我们这边的结果，不替车机下「不在线」的结论——车机在蓝牙里
/// 不露面的时候，车也可能就在旁边。
public struct CarSearch: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// 正在搜。
        case searching
        /// 我们自己停着没搜，过后会再搜。
        case paused(Pause)
        /// 这一路此刻用不了。
        case unavailable(Unavailable)
    }

    public enum Pause: Sendable, Equatable {
        /// 还没开始搜（控制器刚起来）。
        case notStarted
        /// 正在投屏：这一段不听蓝牙。
        case casting
        /// App 不在前台。
        case notInFront
    }

    public enum Unavailable: Sendable, Equatable {
        /// 这一路没接上（组合根没给）。
        case notWired
        /// 选定的投屏协议用不着这一路。
        case otherProtocol
        /// 蓝牙关着。
        case bluetoothOff
        /// 没给蓝牙权限。
        case bluetoothUnauthorized
        /// 这台设备没有蓝牙。
        case bluetoothUnsupported
        /// 找车机出了问题（没有本地网络权限……）：细节在 `CastSnapshot.receivers.issues`。
        case discoveryIssue
        /// 手机没有局域网地址。
        case noLocalNetwork
    }

    public struct Path: Sendable, Equatable {
        public var state: State
        /// 从上一次起头到现在，这一路听没听满过一个窗口。没听满之前，这一路「没搜到」不作数。
        public var hasCompletedAWindow: Bool

        public init(state: State, hasCompletedAWindow: Bool = false) {
            self.state = state
            self.hasCompletedAWindow = hasCompletedAWindow
        }

        /// 这一路此刻说得了「找过了、没找到」：在搜，而且听满过一个窗口。
        public var canSayNotFound: Bool {
            switch state {
            case .searching: return hasCompletedAWindow
            case .paused, .unavailable: return false
            }
        }
    }

    public var network: Path
    public var bluetooth: Path

    public init(
        network: Path = Path(state: .paused(.notStarted)), bluetooth: Path = Path(state: .paused(.notStarted))
    ) {
        self.network = network
        self.bluetooth = bluetooth
    }

    /// 至少有一路正在搜：列表顶上画不画「正在搜索」看它。
    public var isSearching: Bool {
        network.state == .searching || bluetooth.state == .searching
    }
}

extension CarEntry {
    /// 搜到了（哪一路都算）。
    public var isFound: Bool { !found.isEmpty }

    /// 这台车此刻说得了「未发现」：找过了、没找到。哪一路都没搜到，而且够得着它的每一路都听满过、此刻也在听
    /// （`CarSearch.Path.canSayNotFound`）。有一路我们自己没在听——停着、用不了、还没听满一个窗口——就不出这个
    /// 结论：那时候该说的是那一路为什么没在听（`CarSearch`），不是「未发现」。
    ///
    /// - Parameter viaBluetooth: 这台车走不走得了蓝牙那一路（亿连的车机走得了）。走不了的只看网络那一路。
    public func isLookedForAndNotFound(_ search: CarSearch, viaBluetooth: Bool) -> Bool {
        guard found.isEmpty, search.network.canSayNotFound else { return false }
        return !viaBluetooth || search.bluetooth.canSayNotFound
    }
}
