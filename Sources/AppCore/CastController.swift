import CastLinkCore
import CastLinkPorts
import Foundation

/// 重连策略。等待从 0.25 秒起逐次翻倍、5 秒封顶；未出画面、浏览器重新监听或遇到非「接收端不在了」的失败时，
/// 最多连续试 `maxReconnects` 次（默认 8 次；0 表示不重连）。出过画面之后（非浏览器）车机连不上或被拒时，
/// 沿用同一退避间隔继续重试，直到控制器的两分钟期限（`CastController.receiverReturnLimit`）为止。
public struct ReconnectPolicy: Sendable, Equatable {
    public var maxReconnects: Int
    public var backoff: TimeSpan
    public var maxBackoff: TimeSpan
    public var stableAfter: TimeSpan

    public init(
        maxReconnects: Int = 8, backoff: TimeSpan = .milliseconds(250), maxBackoff: TimeSpan = .seconds(5),
        stableAfter: TimeSpan = .seconds(10)
    ) {
        self.maxReconnects = maxReconnects
        self.backoff = backoff
        self.maxBackoff = maxBackoff
        self.stableAfter = stableAfter
    }
}

/// 造内容源的那一刻控制器告诉它的：这一次是投给谁的。
public struct SourceRequest: Sendable, Equatable {
    /// 这一次投屏的接收端的键（`ReceiverInterfaceSize.key`：协议加稳定身份）。按接收端分开记的东西照它查
    /// ——眼下是车载界面请手机来连时带的 Wi‑Fi（`CarWiFiStore.credentials(for:)`）。
    public let receiverKey: String
    /// 这台接收端上一次连上时自己说的有没有麦克风（`SinkSession.receiverHasMicrophone`）：`false` 明说没有，
    /// `true` 有，`nil` 没连上过、它没说、或者这种接收端谈不上。这一次连上之后它说的要到下一次造内容源才带得上。
    public let receiverHasMicrophone: Bool?
    /// 只管这一次投屏的 Wi‑Fi（蓝牙里刚从车机拿到的那一组）：给了它，
    /// 内容源请手机来连时带它，不查存着的。不落盘、不进任何记录；平常为 nil。
    public let wifiForThisCast: CarWiFiCredentials?
    /// 这一次要先请系统连上那个 Wi‑Fi（手机此刻不在车机的网络上）：内容源不管手机现在连着什么、开没开个人
    /// 热点，都走「带着 Wi‑Fi 请手机来连」那一条路。平常为 false。
    public let joinsWiFiFirst: Bool
    /// 这一次投屏目标的网络端点（`DiscoveredPeer.id`，如 `"192.168.43.1:10930"`；蓝牙暂定接收端尚无网络地址，为 nil）。
    /// 仅供同机路由探针（`carplay.same_device.route_probe`）核对系统所选本机地址，端点本身不进诊断记录。
    public let receiverEndpoint: String?
    /// 这一次是「不带凭据、只请手机来连」的试投：这台接收端名下没存着真的热点名称和
    /// 密码，而手机已经在它的网段上——内容源请手机来连时不查存着的，带一组系统会整个忽略的 Wi‑Fi（名称是固定词、
    /// 密码空），不重新连 Wi‑Fi。控制器从那一句发出去起掐 3 秒，手机没连进来就收掉这一次、改经蓝牙向车机要热点。
    /// 平常为 false。
    public let probesWithoutCredentials: Bool
    /// 这一遍投屏的声音经不经投屏走：开投那一刻设置里「投屏时传输声音」的值（`CastSettings.sendsAudio`）。false 时
    /// 内容源不向手机要声音——手机的声音照它自己的去向走（车载界面的源照
    /// `CarPlaySameDeviceConfig.applyAudioSwitches(leavesAudioToThePhone:)` 配）。同一遍里换布局重来、先起没接上
    /// 重新起的那几个带的都是开投时的这个值；投着的时候拨开关，下一次投屏才变。
    public let carriesAudio: Bool
    /// 浏览器模式用户手动开投：允许配置的 Wi‑Fi 与手机当前网络不一致（或手机当前无 Wi‑Fi），
    /// 不拦 `wifi_subnet_mismatch` / `wifi_name_mismatch`，改为让系统切至目标 Wi‑Fi 并最多等 30 秒。
    /// 自动连接（`by=auto`）及车机模式为 false。
    public let allowsWiFiSwitch: Bool
    /// 开投这一刻已知的昼夜状态（深色 / 夜间为 true：换布局重来时带车机已报过的值，否则带手机此刻深浅色，未知为 false）。
    /// 供同机内容源在开监听之前就写入事件通道初始值，避免已配对手机抢先连入时开场先发白天。
    public let startsInNightMode: Bool

    public init(
        receiverKey: String, receiverHasMicrophone: Bool? = nil, wifiForThisCast: CarWiFiCredentials? = nil,
        joinsWiFiFirst: Bool = false, receiverEndpoint: String? = nil, probesWithoutCredentials: Bool = false,
        carriesAudio: Bool = true, allowsWiFiSwitch: Bool = false, startsInNightMode: Bool = false
    ) {
        self.receiverKey = receiverKey
        self.receiverHasMicrophone = receiverHasMicrophone
        self.wifiForThisCast = wifiForThisCast
        self.joinsWiFiFirst = joinsWiFiFirst
        self.receiverEndpoint = receiverEndpoint
        self.probesWithoutCredentials = probesWithoutCredentials
        self.carriesAudio = carriesAudio
        self.allowsWiFiSwitch = allowsWiFiSwitch
        self.startsInNightMode = startsInNightMode
    }
}

/// 一种可选的内容源（CarPlay 环回、同机 CarPlay……）。整条链路都在 App 进程里。
public struct SourceOption: Sendable {
    public let id: SourceID
    private let build: @Sendable (SourceRequest) -> any ProjectionSource

    /// - Parameter make: 每次投屏调一次，新建一个源。
    public init(id: SourceID, make: @escaping @Sendable () -> any ProjectionSource) {
        self.id = id
        build = { _ in make() }
    }

    /// - Parameter makeFor: 每次投屏调一次，新建一个源；带着这一次是投给谁的。
    public init(id: SourceID, makeFor: @escaping @Sendable (SourceRequest) -> any ProjectionSource) {
        self.id = id
        build = makeFor
    }

    /// 为投给这台接收端的这一次新建一个源。
    /// - Parameter receiverHasMicrophone: 这台接收端上一次说的有没有麦克风；不知道为 nil。
    public func make(for peer: DiscoveredPeer, receiverHasMicrophone: Bool? = nil) -> any ProjectionSource {
        make(
            SourceRequest(
                receiverKey: ReceiverInterfaceSize.key(for: peer),
                receiverHasMicrophone: receiverHasMicrophone,
                receiverEndpoint: peer.origin == .bluetooth ? nil : peer.id))
    }

    /// 照这一份请求新建一个源。
    public func make(_ request: SourceRequest) -> any ProjectionSource { build(request) }
}

/// 控制器要的全部外部依赖。真机由组合根填真实适配器，测试与预览填仿真适配器。
public struct CastEnvironment: Sendable {
    public var runtime: RuntimeEnv
    /// 可用的接收端协议。
    public var sinks: [any ProjectionSink]
    /// 可用的内容源，至少一个；第一个是默认的。
    public var sources: [SourceOption]
    /// 设置与「上次用的接收端」存在这里。
    public var store: any KeyValueStore
    public var reconnect: ReconnectPolicy
    /// 本机地址的来源。给了它，快照里才有本机地址（界面用来提示「在车机浏览器里打开哪个地址」）。
    public var localAddresses: (any LocalAddressProvider)?
    /// 投屏期间不让 App 在后台被挂起的那一样（见 `CastKeepAlive`）。不给就什么都不调。
    public var keepAlive: (any CastKeepAlive)?
    /// 投给一台记着画面格式的接收端时，「启动之后画面才来」的内容源（车载界面）不等接收端连上就先起来。
    /// 关掉就一律是原来的次序：接收端连上、格式谈成之后才起内容源。
    public var startsSourceEarly: Bool
    /// 把接收端那头的麦克风声音（车机的麦克风）转给内容源（车载界面里的语音助手、电话）。默认不转：连问都
    /// 不问内容源要不要，和没有这回事一样。眼下只有调试启动参数会打开它（方案在试）。
    public var relaysMicrophone = false
    /// 「蓝牙上听到的车机一键开投」（`CastController.castToCarHeardOverBluetooth`）算不算数。默认不算，App 的
    /// 组合根打开（入口是首页「蓝牙听到车机」那一组）；整条链还没在实车上验过。
    public var allowsBluetoothCast = false
    /// 每台车机的 Wi‑Fi 存在哪。给了它，蓝牙一键开投出了画面之后把那一组 Wi‑Fi 记到真正的那台车机名下。
    public var carWiFi: (any CarWiFiStore)?
    /// 墙上的钟。`runtime.clock` 是程序的钟（真机上手机睡着时不走），「隔了几个小时」这种事要看墙上的钟；
    /// 用例里换成脚本化的。
    public var wallClock: @Sendable () -> Date = { Date() }
    /// 首页那张车机清单（`CastSnapshot.cars`）给哪几种投屏协议拼。不给就是都不拼（清单恒为空）：浏览器那一种
    /// 没有「一台台车机」，组合根只把车机那几种放进来。不在这里面的协议，它的车机投出了画面也不记进「用过的
    /// 车机」，网络那一路也不为它数「找满一个窗口」。
    public var carListProtocols: Set<SinkID> = []
    /// 自动连之前问一句：这一台**现在点「开始投屏」能不能直接投**。答出一个词就是不能、不自动连（那个词记进
    /// `cast.auto.skipped why=`）；nil 是能。不给就是都能。给的是要连的那一台和此刻的快照。
    ///
    /// 眼下只有一种不能：这条路要带 Wi‑Fi，而这一台名下没存（用户点它的话界面会先弹表单）——自动连不许绕过
    /// 那张表单、不带 Wi‑Fi 白等 45 秒。App 的组合根用
    /// `CarWiFiForCast.autoConnectBlocker` 给。
    public var autoConnectBlocker: (@Sendable (DiscoveredPeer, CastSnapshot) -> String?)?
    /// 新的连接流程要问、要叫的几样，App 的组合根用 `CarWiFiForCast.hotspotFlow` 给。
    /// **不给就照老样子**：这台接收端名下存着热点就带、没存不带，不试投、不找蓝牙（用例、演示、别的组合根）。
    public var hotspotFlow: HotspotFlow?
    /// 一次投屏真的开始了（`start`：用户点的、自动连上的、等着的那一台出现了的、带着热点先去连的）——在控制器
    /// 自己的次序里当场叫。App 的组合根拿它告诉蓝牙那一头「照平常那样开投了，让开」
    /// （`BluetoothCarConnector.castBegan`）。**为什么不靠界面看快照来说**：试投到点、控制器转去经蓝牙向车机要
    /// （`probeTimedOut` → `HotspotFlow.askCar`）的那一下，界面手里可能还排着试投那一次留下的旧快照（上面还有
    /// 一次投屏）；它晚到一步就把刚起的蓝牙连接当成「该让开」停掉了。这一声和
    /// 「向车机要」都从控制器按先后发出，先后就不会倒。画面格式变了重来的那一趟不叫（还是那一次投屏）。
    public var castBegan: (@Sendable () -> Void)?
    /// 一次投屏真的收场了（用户点了停止、它自己结束了、没成）——和 `castBegan` 成对，同样在控制器自己的次序里
    /// 当场叫；画面格式变了重来的那一趟不叫（还是那一次投屏）。App 的组合根拿它告诉蓝牙那一头
    /// （`BluetoothCarConnector.castEnded`）：要到热点之后留着的那条蓝牙连接，App 在后台时投屏一收场就放。
    public var castEnded: (@Sendable () -> Void)?
    /// 经蓝牙要到热点的那一次投屏，在那个网络上找到了车机——带着这台车机的键，在把热点记到它名下的那一刻
    /// 当场叫。App 的组合根拿它告诉蓝牙那一头（`BluetoothCarConnector.carLocated(as:)`）：那一头这一回连的
    /// 是哪一台，到这一刻才对得上是哪台车机。只为记一笔，不影响这一次投屏。
    public var bluetoothCarLocated: (@Sendable (String) -> Void)?
    /// 配件证书此刻是什么情形（`AccessoryIdentityStatus`）。给了它，快照里才有这一项，没有证书的时候上次用的
    /// 接收端出现也不自动连（记 `cast.auto.skipped why=no_identity|identity_unreadable`）。**不给，就和没有
    /// 这回事一样**：快照里那一项是 nil，什么都不问、什么都不拦、什么都不记。
    ///
    /// 问的时候是在控制器里当场问的，所以要快、不抛错：安装包带着证书的答常量；不带的只查「导入的那一项在
    /// 不在、哪天到哪天」，不取内容、不建签名器（那是开投时内容源的事）。控制器在四个时刻问：起来时、App 回到
    /// 前台、每次开投之前（自动连之前也算）、界面说「导入 / 移除了」的那一下（`accessoryIdentityChanged`）。
    public var accessoryIdentity: (@Sendable () -> AccessoryIdentityStatus)?
    /// 设置里「实验功能」那一组此刻对内容源和接收端生效的值（`Experiments`）：控制器读出存档的那一下叫一次
    /// （这时还没有任何一次投屏）；空闲时每次这一组有变再叫一次（叫完才轮得到下一次开投）；投屏进行期间只放行
    /// 非 `.nextCast` 的项，`.nextCast` 的改动暂不送进来、待这一次投屏收场再一并放行，
    /// 从而让内容源、接收端和会话快照三头天然读到开投那一刻的同一份值。
    /// App 的组合根拿它换 `CurrentExperiments` 里的值，造内容源、常驻的接收端从那里读。不给就没人听。在控制器里
    /// 当场叫，要快、不等。
    ///
    /// 拨成了什么控制器自己记进现场记录（`experiments.on`，`on=` 后面是不在默认上的那几项、都在默认上是 `-`）：
    /// 起来时（`at=launch`）和每一遍投屏开始时（`at=cast`，带 `n`）有拨过的才记，改动的那一下（`at=changed`）
    /// 总记——拨回去也是一笔。
    public var experimentsChanged: (@Sendable (ExperimentChoices) -> Void)?
    /// 用户在界面里重新保存了某台车机的 Wi‑Fi 热点配置（`CastController.carWiFiSaved(for:networkName:)`）时叫一次，
    /// 供组合根清掉该 SSID 记着的旧网段记忆，防止同一热点日后更换网段导致误拦。不给就没人听。
    public var onCarWiFiSaved: (@Sendable (_ receiver: String, _ networkName: String) -> Void)?

    public init(
        runtime: RuntimeEnv, sinks: [any ProjectionSink], sources: [SourceOption], store: any KeyValueStore,
        reconnect: ReconnectPolicy = ReconnectPolicy(), localAddresses: (any LocalAddressProvider)? = nil,
        keepAlive: (any CastKeepAlive)? = nil, startsSourceEarly: Bool = true
    ) {
        self.runtime = runtime
        self.sinks = sinks
        self.sources = sources
        self.store = store
        self.reconnect = reconnect
        self.localAddresses = localAddresses
        self.keepAlive = keepAlive
        self.startsSourceEarly = startsSourceEarly
    }
}

/// 投一台车机时「热点名称和密码」这件事怎么办要问、要叫的几样（`CastEnvironment.hotspotFlow`）：
///
/// - 甲、这台车机名下存着真的热点名称和密码 → 照平常带着去请手机。
/// - 乙 1、没存着，而手机已经在它的网段上 → 不带凭据试着请手机来连一次（`SourceRequest.probesWithoutCredentials`），
///   `CastController.probeLimit` 里手机连进来了就投。
/// - 乙 2、没连进来，或者手机本来就不在它的网段上 → 经蓝牙向车机要（`askCar`）。用户点的那一次都要；自动连
///   上的那一次只在试投没连进来时要（`askCarAndWait`：局域网那一路没投成，换到蓝牙这一路）——手机不在它的
///   网段上时自动连不去要，那是替用户换网。
public struct HotspotFlow: Sendable {
    /// 这一种内容源此刻要不要带着车机热点去请手机（车载界面、手机连着 Wi‑Fi；`CastPresentation.castsOverWiFi`）。
    /// 答不要的照老样子走。
    public var applies: @Sendable (CastSnapshot) -> Bool
    /// 这台接收端名下存没存着真的热点名称和密码（密码空着存的不算）。读不出来为 nil：
    /// 照「存着」走（不试投、不找蓝牙——钥匙串过一会儿读得出来的那一种，别把用户带去另一条路）。
    public var hasSavedHotspot: @Sendable (DiscoveredPeer) -> Bool?
    /// 经蓝牙向车机要热点名称和密码（要到了那一头自己开投，`CastController.castToCarHeardOverBluetooth`）。
    /// 没接蓝牙的组合根为 nil：到这一步这一次就以「手机没有来连」收场，界面叫人填。
    public var askCar: (@Sendable () async -> Void)?
    /// 这台接收端名下存着的那一组真的热点名称和密码（密码空着存的、读不出来的、没存过的都是 nil）。只给「上次用的
    /// 那一台不在列表里、手机也不在它的网络上」时用：带着它请系统去连车机的热点，连上了再找车机
    /// （`CastController.castToLastReceiverJoiningItsHotspot`）。
    public var savedHotspot: @Sendable (DiscoveredPeer) -> CarWiFiCredentials?
    /// 用户点了停止：经蓝牙向车机要到一半的也停（`BluetoothCarConnector.cancel`）。控制器在 `stopCasting` 里
    /// 当场叫——试投到点、控制器刚转去向车机要的那一下，这一次投屏已经不在了，「停止」在控制器这一头没有东西
    /// 可停，不叫这一声蓝牙就接着连车机、拿到热点还会自己开投。没在要的时候
    /// 那一头什么都不做。
    public var stopAsking: (@Sendable () async -> Void)?
    /// 和 `askCar` 是同一件事，**等那一回收了场才返回**，并说怎么收的
    /// （`BluetoothCarConnector.connectEvenIfNotHeardAndWait`）。控制器自己接着办的那一种用它——自动连上的那一次
    /// 试投没等来手机，不等用户点就换到蓝牙：这一回是不是还在办、要到了回来开投的是不是它起的头，控制器要
    /// 知道。用户点的那几处不用它（`askCar` 叫完就回来，「停止」不排在它后面）。组合根没接为 nil：自动连上的
    /// 那一次照旧到点为止、不找蓝牙。
    public var askCarAndWait: (@Sendable () async -> BluetoothCarAskOutcome)?
    /// 此刻蓝牙里听不听得到车机（`BluetoothCarConnector.hearsACar`）。带着存着的热点去连之前看它：听得到就先经
    /// 蓝牙向车机取一遍——车机那一头的热点可能改过，存着的那一份只在蓝牙用不上时顶上
    /// （`CastController.castToLastReceiverJoiningItsHotspot`）。组合根没接为 nil：照「听不到」办。
    public var carIsHeard: (@Sendable () -> Bool)?
    /// 紧接着的那一回 `askCar` / `askCarAndWait` 只连哪一台（`BluetoothCarConnector.aim(at:)`）：控制器知道要的是
    /// 哪一台用过的车机、蓝牙那一头在它名下记着记号时，叫那两个口子之前先说这一声——旁边另有一台车机在广播，
    /// 也不会连到那一台、取回那一台的热点。不知道是哪一台、它名下没记着记号的给 nil（不点名：听到像车机的就连）。
    /// 每一回都说，上一回说的不会留到下一回。组合根没接为 nil：一律不点名。
    ///
    /// 一起带着的（`BluetoothCarAim`）：别的记着的车机的记号（这几台不是它），和点名的那一台没听到时许不许
    /// 退到恰好听到的另一台——用户点的那一回许，控制器自己去的那几回不许（认不出的不自动）。
    public var aim: (@Sendable (BluetoothCarAim?) -> Void)?
    /// App 在前台了（`BluetoothCarConnector.cameToForeground`）。控制器从后台回来、接着要被后台收掉的那一回之前
    /// 先说这一声：蓝牙那一头不在前台时来叫的不起，而它自己听系统的那一声和控制器听到的不是同一声，谁先到
    /// 不一定——不靠那个先后。组合根没接为 nil。
    public var appIsInFront: (@Sendable () -> Void)?

    public init(
        applies: @escaping @Sendable (CastSnapshot) -> Bool,
        hasSavedHotspot: @escaping @Sendable (DiscoveredPeer) -> Bool?,
        askCar: (@Sendable () async -> Void)? = nil,
        savedHotspot: @escaping @Sendable (DiscoveredPeer) -> CarWiFiCredentials? = { _ in nil },
        stopAsking: (@Sendable () async -> Void)? = nil,
        askCarAndWait: (@Sendable () async -> BluetoothCarAskOutcome)? = nil,
        carIsHeard: (@Sendable () -> Bool)? = nil,
        aim: (@Sendable (BluetoothCarAim?) -> Void)? = nil,
        appIsInFront: (@Sendable () -> Void)? = nil
    ) {
        self.applies = applies
        self.hasSavedHotspot = hasSavedHotspot
        self.askCar = askCar
        self.savedHotspot = savedHotspot
        self.stopAsking = stopAsking
        self.askCarAndWait = askCarAndWait
        self.carIsHeard = carIsHeard
        self.aim = aim
        self.appIsInFront = appIsInFront
    }
}

/// 手动填的接收端地址不合法。
public enum ManualReceiverError: Error, Sendable, Equatable {
    /// 主机名或 IP 为空，或含空白、斜杠等不该有的字符。
    case invalidHost
    /// 端口不在 1...65535。
    case invalidPort
    /// 没有这种协议。
    case unknownProtocol
}

/// 一次投屏在界面上的样子。
public struct SessionSnapshot: Sendable, Equatable {
    public var peer: DiscoveredPeer
    /// 这一次投屏用的内容源。投屏中改 `selectedSource` 只影响下一次，这里不变。
    public var source: SourceID
    public var phase: SessionPhase
    /// 出过画面之后又成功接上的次数。
    public var reconnects: Int
    /// 发送速率；由 `refreshThroughput()` 更新。
    public var throughput: ThroughputMeter.Reading
    /// 这一次投屏的声音情况。`.off(.leftToPhone)` 是这一遍开投时「投屏时传输声音」关着（投着的时候再拨，这一遍
    /// 不变——设置页拿它和设置里的值比，不一样就说「下次投屏生效」）。排着队等上一次收尾的时候还没开投，跟着开关走。
    public var audio: SessionAudio
    /// 接收端此刻在不在显示投屏的画面。`phase` 照常是「出着画面」，这一项另说画面那头的情况：
    /// - `.away`：司机在车机上切到了别的界面（收音机、原厂导航）。不是故障，没有时限，声音照送；
    ///   它切回来画面自己接上，不用重新连接。
    /// - `.recovering`：车机正在自己恢复画面（来电时把投屏挪到另一块屏等），最多几秒；之后要么回到
    ///   `.presenting` / `.away`，要么这条会话判失败、`phase` 变成重连。
    /// 没连上、正在重连、等链路的时候恒为 `.presenting`。
    public var presence: SinkPresence = .presenting
    /// 内容源在出画面之前自己在忙的事（见 `SourceActivity`）：车载界面的源正在让手机重新连一次 Wi‑Fi、
    /// 这一次里那样做过没有。内容源报什么这里就是什么；不报的源恒为 `.idle`。
    public var sourceActivity: SourceActivity = .idle
    /// 「连接车机热点并投屏」/ 蓝牙拿到热点之后那一次：正等手机连上车机的热点时，已经等了几秒、最多等几秒
    /// （`CastController.bluetoothJoinLimit`）。控制器每秒更新一次，界面照它写「正在连接车机热点（12 / 30 秒）」——
    /// 这一段是系统在连，可能要十几秒，App 这一头没有别的进度可报，数不动的话像卡住了。等到了、不是这一种
    /// 投屏为 nil。
    public var joinWait: JoinWait?
}

/// 等手机连上车机热点的那一段：已经等了几秒、最多等几秒（`SessionSnapshot.joinWait`）。
public struct JoinWait: Sendable, Equatable {
    public var elapsedSeconds: Int
    public var limitSeconds: Int

    public init(elapsedSeconds: Int, limitSeconds: Int) {
        self.elapsedSeconds = elapsedSeconds
        self.limitSeconds = limitSeconds
    }
}

/// 用户点「扫描整个网段」找的那一遍（`CastController.scanForReceivers()`）。
public enum ReceiverScan: Sendable, Equatable {
    /// 正找着整个网段，带进度：已经试了几个地址 / 一共要试几个。
    case scanning(ReceiverScanReach, tried: Int, total: Int)
    /// 找完了：找的范围、试了几个地址、其中几个连得上（连得上的已经在接收端列表里）。
    case finished(ReceiverScanReach, tried: Int, found: Int)
}

/// 界面要画的全部状态。
public struct CastSnapshot: Sendable, Equatable {
    public var receivers: ReceiverList
    /// 正在进行的投屏；没在投为 nil。
    public var session: SessionSnapshot?
    /// 上一次投屏是怎么结束的（投到哪台、用的哪个源、原因）。开始新的投屏时清掉。
    public var lastEnding: SessionEnding?
    /// 上一次投屏失败的归因；不是失败结束的为 nil。
    public var lastFailure: CastFailure? { lastEnding?.failure }
    /// 上一次失败的是哪台接收端。与 `lastFailure` 同时有、同时没有；手填地址的失败也带（`id` 是「地址:端口」）。
    public var failedPeer: DiscoveredPeer? { lastEnding?.failure == nil ? nil : lastEnding?.peer }
    public var settings: CastSettings
    /// 记住的那台接收端（不在线时列表里没有它，设置页靠这个显示名字）。没记过为 nil。
    public var lastReceiver: RememberedReceiver?
    /// 记住的那台接收端上次出画面时的端点（「地址:端口」）。它不在列表里的时候，界面拿它看手机此刻在不在它的网段
    /// 上（首页「上次用的那一台没找到」那一组，`CastPresentation.carsAtHome`）。启动时取这一种协议最近出过画面的
    /// 那个端点（`ReceiverMemory.recentAddresses(for:)` 的头一个）；没记过为 nil。
    public var lastReceiverEndpoint: String?
    /// 可选的内容源，按组合根给的顺序。
    public var sources: [SourceID]
    /// 下一次投屏用哪个内容源。没有任何源时为 nil。
    public var selectedSource: SourceID?
    /// 组合根注册的投屏协议（接收端的种类），按注册的次序。设置里照它列。
    public var receiverProtocols: [SinkID]
    /// 现在选定的投屏协议：只找它的接收端，`receivers` 里只有它的，有 `session` 时也一定是投给它的
    /// （投屏进行中改不了）。一种都没注册时为 nil。
    public var selectedReceiverProtocol: SinkID?
    /// 本机此刻的 IPv4 地址（不含回环）。开始发现时和调 `refreshLocalAddresses()` 时更新。
    public var localAddresses: [LocalAddress]
    /// 每台接收端的「屏幕 DPI」：它自己配的（没配过是「自动」）、它上次出画面时的像素。键用
    /// `ReceiverInterfaceSize.key(for:)` 算；没配过、也没投过的接收端不在里面。
    public var interfaceSizes: [String: ReceiverInterfaceSize] = [:]
    /// 正等着它重新出现在列表里好开投的那一台（`CastController.castWhenListed`），或者等到了点没等到的那一台。
    /// 没有在等的为 nil。
    public var awaitedReceiver: AwaitedReceiver?
    /// 被按住、出现了也不自动连的接收端和原因（说得出确定原因的那两种：Wi‑Fi 名称对不上、车机的投屏软件没
    /// 激活；见 `AutoConnectHoldOffs`）。界面拿它说明「这一台为什么没有自动连」。键和 `interfaceSizes` 的一样
    /// （`ReceiverInterfaceSize.key(for:)`）。用户点了投这一台、给它存了新的 Wi‑Fi（界面存成之后叫
    /// `CastController.carWiFiSaved(for:)`；只放开「名称对不上」的）、它出了画面、App 从后台回到前台，那一项
    /// 就没了；重新打开 App 时是空的。别的「没开始成」不在里面——那些有 `lastEnding` 说明。
    public var autoConnectHolds: [String: AutoConnectHoldOffs.Why] = [:]
    /// 人工断开（点了停止、点了取消、在车机上退出投屏）之后的那十分钟此刻还按着：这期间上次用的那一台出现也
    /// 不自动连。满了十分钟、App 从后台回到前台、有一次投屏开始了，就不按着了。界面拿它决定还说不说「车机已
    /// 停止投屏…十分钟内不会自动连接」。
    public var autoConnectPausedByHand = false
    /// 每台车机的「自动连接」开关；未存过的车机默认为开（`true`）。键为 `ReceiverInterfaceSize.key(for:)`。
    public var carAutoConnect: [String: Bool] = [:]

    /// 这台车机是否开启自动连接（默认开）。
    public func autoConnects(for receiverKey: String) -> Bool {
        carAutoConnect[receiverKey] ?? true
    }
    /// 控制器自己往「车机热点」那个库里存成过几回（蓝牙里车机给的那一组记到某台车机名下，`ble.cast.saved ok=1`）。
    /// 库里的东西不在快照里（名称密码不进快照）；界面手里那一份是自己读来放着的，只在启动、回前台、表单存完时
    /// 重读——**看到这个数变了也要重读**，不然用户一直在前台、蓝牙刚拿到热点、出画面之前没成时，首页那一行照
    /// 旧的那一份说「尚未设置」、叫人去填。
    public var carWiFiSaves = 0
    /// 选定的那一种投屏协议找不找得了「扫描整个网段」（它的接收端种类会应要求找一遍，`ReceiverScanning`；运行环境给了
    /// 本机地址表）。界面照它决定「正在搜索车机」那一组给不给那个按钮。
    public var scansForReceivers = false
    /// 用户点「扫描整个网段」找的那一遍到哪了（`CastController.scanForReceivers()`）；没点过、停掉了、重新开始找了
    /// 为 nil。
    public var receiverScan: ReceiverScan?
    /// 配件证书此刻是什么情形：安装包里带着 / 用户导入的（带起止日期）/ 没有 / 这一刻读不出来。组合根没接
    /// 这件事的（`CastEnvironment.accessoryIdentity` 没给）为 nil——界面照「不显示这一项」办。过没过期这里
    /// 不判，界面拿日期自己说。它是控制器最近一次问到的（什么时候问见 `CastEnvironment.accessoryIdentity`）。
    public var accessoryIdentity: AccessoryIdentityStatus?
    /// 上一次投屏没成、App 正自己接着办的那一段（`AutoRetry`）；不在办为 nil。在办的时候 `session` 是 nil，
    /// `lastEnding` 还是没成的那一次。
    public var autoRetry: AutoRetry?
    /// 首页那张车机清单：用过的车机和这一轮搜到的并在一起，一台车一项（`CarEntry`）。清单自己不讲先后（按
    /// `id` 排，稳定）；首页怎么排由展示层定。**现在还是空的**：类型先定下来，内容由后面的提交填，首页照旧
    /// 用上面那几样拼。
    public var cars: [CarEntry] = []
    /// 两路搜车机（网络、蓝牙）此刻各是什么情形。**现在两路都还是「没开始」**，同上。
    public var carSearch = CarSearch()
}

/// 上一次投屏没成之后，App 不等用户点、自己接着办的那一段：局域网那一路没投成换到蓝牙去要热点，或者隔一会儿
/// 再试。界面照它说此刻在干什么；用户点「停止投屏」（`CastController.stopCasting()`）这一段就到此为止，自己点
/// 了开始、重试的也到此为止（之后算他点的）。正在再试的那一遍是一次平常的投屏（`CastSnapshot.session`），那时
/// 这一项为 nil。
public struct AutoRetry: Sendable, Equatable {
    public enum Step: Sendable, Equatable {
        /// 等着再试：还有几秒。每过一秒控制器发一份新快照。
        case waiting(secondsLeft: Int)
        /// 到点了，那一台此刻不在清单里：等它出现。
        case searchingForCar
        /// 局域网那一路没投成，正经蓝牙向车机要热点。走到哪一步看蓝牙连接器自己报的情形。
        case askingCarOverBluetooth
    }

    /// 没成的那一台（和 `CastSnapshot.failedPeer` 是同一台）。
    public var peer: DiscoveredPeer
    public var step: Step
    /// 这一轮已经自动再试过几次。
    public var retriesDone: Int
    /// 一轮最多自动再试几次。
    public var limit: Int
    /// 这一轮里最近没成的是「经蓝牙向车机要热点」那一步时，蓝牙那一头说的原因；最近没成的是一次投屏（原因在
    /// `CastSnapshot.lastFailure`）为 nil。
    public var bluetoothFailure: BluetoothCarConnection.Failure?

    public init(
        peer: DiscoveredPeer, step: Step, retriesDone: Int, limit: Int,
        bluetoothFailure: BluetoothCarConnection.Failure? = nil
    ) {
        self.peer = peer
        self.step = step
        self.retriesDone = retriesDone
        self.limit = limit
        self.bluetoothFailure = bluetoothFailure
    }
}

/// 要投、可它此刻不在列表里的那一台接收端：控制器记着它，等它重新出现就开投（`CastController.castWhenListed`）。
public struct AwaitedReceiver: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// 正等着：它一出现在列表里就自动开投。
        case waiting
        /// 等了 `CastController.receiverReappearLimit` 没等到：不再自动投，它出现之后要用户自己点。
        case timedOut
    }

    /// 要投的那一台（调用时给的样子；它重新出现时地址可能已经变了，按身份认）。
    public let peer: DiscoveredPeer
    public let state: State

    public init(peer: DiscoveredPeer, state: State) {
        self.peer = peer
        self.state = state
    }
}

/// App 的核心控制器：发现接收端、发起与停止投屏、跟踪进度、记住上次用的接收端。
///
/// 不依赖任何界面框架：状态经 `snapshots` 一份份推出来，SwiftUI 那层只管订阅和转发用户操作。
/// 全部依赖走 `CastEnvironment`，所以整套流程能在仿真里跑。
public actor CastController {
    private let environment: CastEnvironment
    private let settingsStore: SettingsStore
    private let memory: ReceiverMemory
    private let interfaceSizes: InterfaceSizeStore
    private let microphones: ReceiverMicrophoneStore
    /// 「这一台再出现时不自动连」里说得出确定原因的那两种（见 `AutoConnectHoldOffs`；只在内存里）。
    private var holdOffs = AutoConnectHoldOffs()
    /// 每台车机的自动连接开关（默认开）。
    private let carAutoConnect: CarAutoConnectStore
    /// 统一管理一台车机名下全部数据的唯一入口。
    private let carRecords: CarDataRegistry
    /// 正在异步删除中（等待钥匙串等慢存储返回）的车机键：删除完成或失败前，不允许对这台车机发起任何手动或自动连接。
    private var deletingCars: Set<String> = []
    /// 这一次投屏里接收端已经报过「跟不上」了（一次投屏只认头一回：重连出来的新会话会再报）。为换画面格式
    /// 重新开始的那一趟还是同一次投屏，不从头算。
    private var fellBehindInThisCast = false
    /// 给手机上的预览的取帧口。一个控制器一个，跨投屏活着：一次投屏结束、新的一次开始时让它清屏。
    private let previewTap: PreviewTap
    /// 这一次投屏里，上一次因为预览出现而向内容源要关键帧的时刻（投屏没了就清，见 `castEndedForPreview`）。
    private var previewKeyframeAskedAt: Instant?
    /// 离上一次要还不到时限、可又有预览在等关键帧：到时限再看一次的那个闹钟。
    private var previewKeyframeRetry: (any CancelToken)?
    /// 「有没有预览在等关键帧、该不该替它要」看过几回了（见 `previewKeyframeChecksSoFar`）。
    private var previewKeyframeChecks = 0
    /// 这一次投屏里，上一次因为预览停住而向内容源要关键帧的时刻（投屏没了就清，见 `castEndedForPreview`）。
    private var previewStallAskedAt: Instant?
    /// 到点去看「停住的预览还停着没有」的那个闹钟。
    private var previewStallCheck: (any CancelToken)?
    /// 「去看一眼停住的预览」排成的一条队：取帧口说一声、到点的闹钟响一声，都往这里送，一件一件办
    /// （`considerAskingForAStalledPreview`）。
    private let previewStallLooks = LookLane()
    /// 预览上的触摸此刻往哪一趟投屏送（见 `previewTouch(_:)`）。
    private let previewTouches = PreviewTouchRoute()
    /// 订着实时状态的那几位（`liveStats()`）。
    private let liveStatsHub = LiveStatsHub()
    /// 每秒出一份实时状态的那个闹钟；没人订、没在投的时候没有它。
    private var liveStatsTimer: (any CancelToken)?
    /// 和接收端的连接断着的时候挂的闹钟：到 `receiverReturnLimit` 还没连回来就把这一次投屏收了。
    private var receiverReturnTimer: (any CancelToken)?
    /// 那只闹钟是第几轮挂的。到点的那一声带着它挂上时的轮次来，对不上的不算数（见 `receiverReturnLimitDue`）。
    private var receiverReturnRound = 0
    private var state: CastSnapshot
    private let updates: AsyncStream<CastSnapshot>.Continuation
    /// 状态每变一次推一份；消费得慢时只留最新的一份。只支持一个订阅者。
    public nonisolated let snapshots: AsyncStream<CastSnapshot>

    private var discoveryTasks: [Task<Void, Never>] = []
    /// 正找着的那一遍「扫描整个网段」：第几遍、去找的那个任务、多大的范围、什么时候起的、最近报来的进度。没在找
    /// 为 nil（`scanForReceivers()`、`stopScanning`）。
    private var scan:
        (
            round: Int, task: Task<Void, Never>, reach: ReceiverScanReach, began: Instant,
            progress: ReceiverScanProgress
        )?
    private var scanRounds = 0
    /// 界面要不要找接收端（`startDiscovery` 之后要，`stopDiscovery` 之后不要）。换投屏协议时看它：
    /// 正找着就改找新的那一种。
    private var discoveryWanted = false
    /// 每次（重新）开始发现加一。被停掉的那一轮迟到的事件按它认出来、丢掉。
    private var discoveryRound = 0
    private var active: ActiveSession?
    private var nextSessionNumber = 0
    /// App 在后台（界面经 `applicationDidEnterBackground()` 告诉的）。
    private var inBackground = false
    /// 保活的三个时刻经它按先后送出去；没接保活时为 nil。
    private let keepAliveLane: KeepAliveLane?
    /// 手机自己的深浅色（深色 = true），界面经 `phoneAppearanceChanged(isDark:)` 告诉的；还没告诉过为 nil。
    private var phoneIsDark: Bool?
    /// 界面刚报来、还没等够 `appearanceSettleTime` 的那一次变化。
    private var unsettledAppearance: (dark: Bool, round: Int, timer: any CancelToken)?
    private var appearanceRound = 0
    /// 手机的深浅色变了之后，这么久没再变才算数。
    ///
    /// App 退到后台时系统给多任务界面截图，深色、浅色各截一张，界面读到的深浅色会跟着来回变两下
    /// （凭对系统行为的了解写的，没有在设备上量过那两下隔多久）。不挡的话，每退一次后台车载界面就收到
    /// 一反一正两条昼夜。不拿「在后台时报来的不算」来挡：那两下和进后台的通知谁先到说不准，一下在前、
    /// 一下在后的话反而停在错的那个值上。
    public static let appearanceSettleTime: TimeSpan = .seconds(1)
    /// 用户最近一次「投屏 / 停止」的编号。前一次点按还在等上一次投屏收尾时用户又点了别的，前一次就作废。
    private var intent = 0
    /// 上一次停止还在收尾的那一段（会话还没拆完、端口还没放）。新的投屏和再一次停止都先等它。
    private var teardown: (id: Int, task: Task<Void, Never>)?
    private var nextTeardown = 0
    /// 用户点了投这一台，正等上一次投屏收尾。这期间快照里先显示成「正在连接」它。
    private var queued: DiscoveredPeer?
    /// 用过的车机出现时要不要自动连（连哪几台、挑哪一台见 `autoConnectIfAUsedCarIsListed`）。一把，不分车：
    /// 连上过、人工断开过、或者用户在设置里换了投屏协议，就解除；上次用的那一台下线之后重新上膛，下次上车又能
    /// 自动连——人工断开解除的除外，那一种见 `manualDisconnect`。
    private var autoConnectArmed = true
    /// 最近一次**人工断开**：用户点了「停止投屏」、点了「取消」（不等车机重新出现了）、在车机上退出了投屏
    /// （车机要求停）。从那一刻起 `idleLongEnoughToRearm`（十分钟）之内不自动连，满了恢复——**只看时间**，
    /// 手机的网络动没动不看（网闪一下不等于人下过车；人先回到车上、手机先连回热点的也看不出来）。两只钟任
    /// 一只满了就算满：程序的钟在手机睡着时不走，墙上的钟用户可能拨。
    ///
    /// 按着的时候上次用的那一台下线又出现不重新上膛（没成之后、车机退出投屏之后它常在清单里闪一下，刚断开
    /// 又被它带着投起来就不对了）。放开有三样：满了十分钟（`letGoOfWhatHasLastedLongEnough`，在重新开始找、
    /// 它重新出现、「自动连接」拨开的那几下看，没有到点自己起投的闹钟），用户自己点了投，App 从后台回到前台
    /// （`openingTheAppLetsGoOfEveryHoldOff`）。
    ///
    /// 只记在内存里：这十分钟只管一直留在前台的那一段。切出去再回来、重新打开 App，照常自动连。
    private var manualDisconnect: (kind: ManualDisconnect, at: Instant, wall: Date)? {
        // 快照里那一项跟着走（`CastSnapshot.autoConnectPausedByHand`）；不在这里发快照，改它的那一处随后自己发。
        didSet { state.autoConnectPausedByHand = manualDisconnect != nil }
    }

    /// 哪一种人工断开。名字进记录（`cast.auto.skipped after=`、`cast.auto.released after=`）。
    private enum ManualDisconnect: String {
        /// 用户点了「停止投屏」。
        case stop
        /// 用户点了「取消」：不等那一台重新出现了。
        case cancel
        /// 在车机上退出了投屏（车机要求停）。
        case receiverAskedToStop
    }
    /// 上一次是「接收端没有再连回来」收场的、收的是上次用的那一台，而那一刻它还在列表里——多半是留下的旧行
    /// （不撤广播的车机下了电、手机离了网，发现那一头收不到它下线）。它没有「下线」这一下可等，所以下一次
    /// 重新开始找、列表清空的时候重新上膛（回到前台、下次上车）。开始任何一次投屏、用户点停止就作废。
    private var rearmsWhenDiscoveryRestarts = false
    /// 膛退着、又没有在投的这一段是从什么时候起的（人工断开、上一次投屏自己结束、换了投屏协议的那一刻）。
    /// 膛上着、或者正投着的时候为 nil。
    ///
    /// 「上次用的接收端下线」只有找接收端的时候才看得到，而 App 在后台、又没在投时是不找的：点了停止、锁了手机
    /// 下车，车机下线没人看见；回到前台重新找，列表是清空了重报的，那不算下线——膛就一直退着，第二天上车
    /// 不自动连，除非这中间 App 被系统收掉过。连不连不该取决于系统收没收掉
    /// App，所以这一段**满 `idleLongEnoughToRearm`** 就重新上膛——在重新开始找的那一下看（回到前台、界面上
    /// 重新找），见 `letGoOfWhatHasLastedLongEnough`。只看时间：手机的网络动没动不看。
    /// （「等车机两分钟没等到」收场的那一种不用它：那一种在下一次重新开始找时本来就上膛，见
    /// `rearmsWhenDiscoveryRestarts`。）
    /// 没满的照旧不连：喊停之后切出去一会儿再回来，不会被自动连回去。
    /// 「没开始成的那一台不自动连」（`autoConnectHeldOffFor`）另算，不受它影响。
    private var idleSinceDisarmed: (at: Instant, wall: Date)?
    /// 人工断开之后这么久不自动连；膛退着、没在投满这么久，下一次重新开始找时重新上膛；自己再试到头都没成
    /// 的那一台按这么久。这个数是定的，没有依据。
    public static let idleLongEnoughToRearm: TimeSpan = .seconds(600)
    /// 上一回没自动连、已经记过一笔的原因（`cast.auto.skipped`；自动连走到开投那一步却起不来的是
    /// `cast.start.skipped auto=1`）；没记过为 nil。
    private var autoConnectSkipNoted: String?
    /// 上一次投屏是被接收端明确不接受而结束的（车机的投屏软件没有激活），或者根本没开始成（填错了 Wi‑Fi、
    /// 手机没来连……）：再连只会得到同样的结果——前一种每连一次车机都弹一次「软件尚未激活」，后一种里填错
    /// Wi‑Fi 的每连一次手机都被踢下车机的网络一次。所以**那一台**再出现时不自动去连。记的是那一台的键
    /// （`ReceiverInterfaceSize.key`）：别的接收端（上次用的是另一台）不受它管。
    ///
    /// 按到什么时候，看那一次是为什么没成的（一起记着）：
    /// - 要用户先做点什么才好得了的那几种（`CastFailure.Reason.holdsAutoConnectUntilTheUserActs`：热点名称
    ///   对不上、密码多半不对、车机上没激活、证书的三种）：直到用户自己再点一次投屏。因为拿不出配件证书按着
    ///   的，证书拿得出来了也放开（`rereadAccessoryIdentity`）。
    /// - 别的（手机没来连、手机当时没有网络、等不来车机、说不出原因的……自己再试到头都没成的也在里面）：按
    ///   `idleLongEnoughToRearm`（十分钟），到点放开（`letGoOfWhatHasLastedLongEnough`）。不按这一歇的话它在
    ///   清单里闪一下就又是一轮；一直按到用户点的话，App 挂着好几天，第二天上车也不自动连。
    ///
    /// 说得出确定原因的两种——Wi‑Fi 名称对不上、没激活——另记一份给界面说明用，见 `holdOffs`
    /// （`AutoConnectHoldOffs`）。两处都只在内存里：重新打开 App、从后台回到前台，一律放开
    /// （`openingTheAppLetsGoOfEveryHoldOff`）。
    private var autoConnectHeldOffFor: (receiver: String, why: CastFailure.Reason, at: Instant, wall: Date)?

    /// 自动连上的那一次局域网这一路没投成、控制器不等用户点就换到蓝牙去要的那一回（`askTheCarAutomatically`）：
    /// 正在办是它的号，没在办为 nil。车机给了热点、蓝牙那一头回来开投时（`castToCarHeardOverBluetooth`、
    /// `castToCarAlreadyOnTheNetwork`）拿它认这一次是不是用户点的。用户这期间自己动了手（点了停止、点了投哪一台）
    /// 就清掉：之后回来开投的算他点的。
    private var automaticAsk: Int?
    /// 这一回是蓝牙里听到了清单里的一台、控制器自己去要的：替的是哪一台（它的键）。没投成之后换到蓝牙去要的
    /// 那一种为 nil。只拿来分「是不是听到起的头」；替哪一台要的看 `bluetoothAskIsFor`（哪一种起头都记）。
    private var automaticAskIsFor: String?
    /// 控制器自己正要着的这一回是替哪一台要的（`askTheCarAutomatically` 起头时记，收场时取走）：没要到、该再试
    /// 的照它起一轮。
    private var automaticAskAbout: DiscoveredPeer?
    /// 蓝牙里听到、控制器自己去要、没交成的那几台：什么时候没成的。满 `idleLongEnoughToRearm` 之前不再因为
    /// 听到它自己去要；用户动了手就清。交成了、之后那一次投屏没成、自动再试也到头了的那一台也记在这里
    /// （`afterAnAttemptForACarCameToNothing`）：车机还在广播，不记的话每听到一声就又是一圈。
    private var heardStartsThatFailed: [String: (at: Instant, wall: Date)] = [:]
    /// 蓝牙里听到该自己去连的车机、配件证书却拿不出来时，上一回为它重读证书的时刻：隔
    /// `identityRereadForAHeardCar` 才再读（车机一秒里广播好几次，不每听到一声就读一遍）。
    private var identityRereadForAHeardCarAt: Instant?
    static let identityRereadForAHeardCar: TimeSpan = .seconds(5)
    /// 控制器自己叫停的那一回自动去要（这一台的「自动连接」关了，`callOffWhatAutoConnectBegan`）是第几回。蓝牙
    /// 那一头正交给投屏、收不回来的话，带着热点回来开投的那一下不接（`castToCarHeardOverBluetooth`）；那一回
    /// 收了场、又起了一回就清。
    private var automaticAskCalledOff: Int?
    /// 经蓝牙去要、因为「没听到车机」收了场的那一台：之后蓝牙里头一次听到它，放它过去一回——哪怕它正按着
    /// 「先不自动连」（`startTheCarHeardOverBluetoothIfItShould`）。只一回：再没成照别的没成办。
    private var waitsToBeHeard: String?
    /// 控制器经蓝牙向车机要的这一回是替清单里哪一台要的（它的键）：点表里一台、试投到点转去蓝牙、自己接着办、
    /// 蓝牙里听到自己去——每一回起头的那一下记（`askCar(named:)` / `askCarAndWait(named:)`）。要来的热点带回来
    /// 开投时，这一次投屏算在它名下（`castToCarHeardOverBluetooth`）；蓝牙那几步、没成的原因挂在它那一行
    /// （`bluetoothConnection(_:)`）。交给了投屏、那一回收了场、用户接手了就清。界面自己叫连接器的那一组（蓝牙里
    /// 听到、认不出是哪一台的）不经控制器，为 nil。
    private var bluetoothAskIsFor: String?
    /// 记下「替哪一台要的」之后，连接器报过「在办」没有：之前就在路上的旧状态（没在办）不算这一回收了场。
    private var bluetoothAskWasSeenWorking = false
    /// 连接器此刻的状态（App 那一圈照先后报来的，`bluetoothConnection(_:)`）。没人报过是 `.none`。
    private var bluetoothNow = BluetoothCarConnection.none
    /// 替那一台要的那一回没成、为什么：挂在它那一行，到下一回去要、用户接手为止。
    private var bluetoothAskFailed: (carID: String, why: BluetoothCarConnection.Failure)?
    /// 用户点起头、经蓝牙向车机要热点的那一回（`askCar(named:)`：点表里一台、点清单里一行、他点的那一次试投
    /// 到点转过去的），名下没存着热点的那一种——没有存着的那一份可退。连接器报过「在办」之后，没说没要到、也
    /// 没交给投屏就不办了，而 App 这当口退到了后台：那一回是被后台收掉的，回到前台接着要
    /// （`resumeTheUsersAskCalledOffInBackground`），不用他再点一次。有一次投屏开始了、他又动了手、那一回没
    /// 要到，就清掉。连接器走到哪一步没人报的组合根（`bluetoothConnection(_:)`）分不出「被收掉」和「没要到」，
    /// 不接着要。
    private var usersAsk: UsersAsk?

    private struct UsersAsk {
        /// 替清单里哪一台要的（不知道为 nil）。
        var key: String?
        /// 他点的那一下占的号（`intent`）：之后又点过别的，号就对不上了。
        var intent: Int
        /// 这一回起头之后连接器报过「在办」：之前就在路上的旧状态不算这一回的。
        var wasSeenWorking = false
        /// 连接器报「不办了」（不是没要到）的那一刻。App 紧跟着退到后台的（`backgroundFollowsTheStopWithin`），
        /// 算被后台收掉的：两声到控制器的先后不一定。
        var stoppedAt: Instant?
        var resumesInFront = false
    }

    /// 连接器报「不办了」之后这么久之内 App 退到后台的，算那一回是被后台收掉的。这个数是定的，没有依据：两声
    /// 平常是前后脚到的。
    static let backgroundFollowsTheStopWithin: TimeSpan = .seconds(2)
    private var automaticAsks = 0
    /// 带着存着的热点去连之前先经蓝牙向车机取的那一回正办着：是用户哪一下点的、取不到时退回用哪一组
    /// （`castToLastReceiverJoiningItsHotspot`）。用户再动手（点停止、点别的一台、把这台车忘掉）、有一次投屏开始
    /// 了，就清掉：那一回之后怎么收场都不再拿存着的去连。
    private var fetchingFirst: (number: Int, saved: CarWiFiCredentials, carID: String)?
    /// 上一次投屏没成之后隔多久自动再试：第 1、2、3 次各等这么久，试完还不成就不再试（`considerRetrying`）。
    /// 这几个数是定的，没有实车依据。
    static let autoRetryDelays: [TimeSpan] = [.seconds(5), .seconds(15), .seconds(30)]
    /// 一轮里最多自动再试这么多次（`AutoRetry.limit`）。
    static var autoRetryLimit: Int { autoRetryDelays.count }
    /// 到点要再试时那一台不在清单里：等它出现，最多等这么久（实车上没成的那一下它常从清单里消失一两秒）。
    static let autoRetryCarWait: TimeSpan = .seconds(30)

    /// 没成之后「隔一会儿自动再试」的那一轮。从头一次没成起，到出了画面、试完了、用户自己动了手为止。
    private struct RetryRound {
        enum Stage: Equatable {
            /// 等着再试，到这一刻为止。
            case waiting(due: Instant)
            /// 到点了，那一台不在清单里：等它出现。
            case searching
            /// 正经蓝牙向车机要热点。
            case asking
            /// 再试的那一遍正投着（一次平常的投屏）。
            case casting
        }

        /// 没成的那一台。蓝牙里暂定的那一台没成的，再试时照清单里那一台认（`retryTarget`）。
        var peer: DiscoveredPeer
        /// 起这一轮的那一次没成的投屏是不是用户点的（这一轮里再试的那几遍都是自动的，不看它们）。自动连起的头
        /// 的那一轮归这一台的「自动连接」开关管：开关关了就取消、不再接着试（`callOffWhatAutoConnectBegan`）；
        /// 用户点起的头的不归它管。
        var startedByUser: Bool
        /// 最近一次为什么没成。
        var reason: CastFailure.Reason
        /// 最近一次是什么时候没成的。
        var failedAt: Instant
        /// 最近没成的那一次投屏的号（记录里 `cast.auto.ask after=`）。
        var lastCast: Int
        /// 已经再试过几次。
        var done = 0
        /// 这一轮里不带热点的试投到过点：原样再试一遍没用（手机没把这个网络认成车载用的时候，等多久都不来）。
        var probeTimedOut = false
        /// 这一轮是替清单里哪一台办的（它的键），起头时知道的话：蓝牙里听到它自己去要的、带着热点去连的那几种。
        /// 蓝牙里暂定的那一台没有自己的键，到点再试、开关关没关、收场之后「听到它不自己去」都照它认。
        var carID: String?
        /// 最近没成的是「经蓝牙向车机要热点」那一步（原因是过一会儿可能就好的那几种）：到点再要一遍，它不在
        /// 清单里也要——不在网络上报到的车机等不来它出现。
        var asksAgainOverBluetooth = false
        /// 最近没成的是「经蓝牙向车机要热点」那一步时，蓝牙那一头说的原因（界面在等着再试的那一段照它说）。
        var bluetoothFailure: BluetoothCarConnection.Failure?
        /// 这一轮是蓝牙里听到它起的头：再要的那一回、要到之后的那一次投屏照样记成听到起的。
        var beganHeard = false
        /// 最近没成的那一次是带着热点去连的、到收场都没在网络上认出车机：到点带着同一组再走一遍（连网、找、
        /// 试连），不等它出现在清单里。只在内存里，不进记录。
        var joining: Joining?
        var stage: Stage
        /// 每换一步加一：迟到的闹钟对不上号不算。
        var ticket = 0
        /// 到点的那一只：等着再试的挂到该试的那一刻，等那一台出现的挂到时限。
        var timer: (any CancelToken)?
        /// 等着再试时让界面上那个秒数跳的那一只。
        var tick: (any CancelToken)?

        /// 两只闹钟都撤掉。
        mutating func silence() {
            timer?.cancel()
            tick?.cancel()
            timer = nil
            tick = nil
        }

        /// 带着热点去连的那一次带的是什么（`castJoining` 的那几样）。
        struct Joining {
            var wifi: CarWiFiCredentials
            var name: String
            var sink: SinkID
            /// 这一组是车机刚在蓝牙里给的（找到车机时要记到它名下）；库里取出来的为 false。
            var cameOverBluetooth: Bool
            var carWasHeard: Bool
            /// 这一组是用户刚手填的（「添加车机」）：也要在找到车机时记到它名下。
            var typed = false
        }
    }

    private var retryRound: RetryRound?
    private var retryTickets = 0

    /// 等一台不在列表里的接收端重新出现，最多等这么久。
    static let receiverReappearLimit: TimeSpan = .seconds(60)
    /// 正等着的那一台是从什么时候起等的、到点的定时器。没有在等（含等到了点的）为 nil。
    private var awaiting: (since: Instant, timer: any CancelToken, round: Int)?
    private var awaitRounds = 0

    /// 上一次投屏不是用户停的，而且结束时声音正被接收端别的音源占着。接下来要是自动连上（不是用户的动作），
    /// 那一次也先不出声：一声明声音就会把车机正在放的打断。下一次投屏一开始（不管是谁发起的）就清掉。
    private var audioDisplacedAtLastEnding: (at: Instant, wall: Date)?
    /// 「上一次结束时声音被车机别的音源占着」这份记忆管多久：只管紧接着的那一次自动连上（Wi‑Fi 闪了一下、
    /// 车机重启了投屏应用）。过了这么久再自动连上的——熄火之后第二天上车——从有声开始：用户不可能猜到没声音
    /// 是因为昨天切过一次收音机。
    public static let displacedAudioMemory: TimeSpan = .seconds(120)

    /// 膛退着、没在投的这一段从现在算起（膛上着就没有这一段）。
    private func idleBeginsIfDisarmed() {
        guard !autoConnectArmed else {
            idleSinceDisarmed = nil
            return
        }
        idleSinceDisarmed = (environment.runtime.clock.now(), environment.wallClock())
    }

    /// 人工断开了（用户点了停止、点了取消、车机要求停）：从这一刻起十分钟之内不自动连，见 `manualDisconnect`。
    /// 膛退掉，欠着的那一次「重新找时上膛」作废。
    private func disconnectedByHand(_ kind: ManualDisconnect) {
        autoConnectArmed = false
        rearmsWhenDiscoveryRestarts = false
        idleBeginsIfDisarmed()
        manualDisconnect = (kind, environment.runtime.clock.now(), environment.wallClock())
    }

    /// 人工断开那一格清掉：有一次投屏开始了、满了十分钟、上次用的那一台被删了。
    private func forgetTheManualDisconnect() {
        manualDisconnect = nil
    }

    /// 从那一刻到现在满没满 `idleLongEnoughToRearm`：满了交回过了多少毫秒，没满为 nil。两只钟任一只满了就
    /// 算满：程序的钟在手机睡着时不走，墙上的钟用户可能拨。
    private func millisecondsIfLongEnough(since at: Instant, _ wall: Date) -> Int64? {
        let limit = Self.idleLongEnoughToRearm.nanos
        let byClock = environment.runtime.clock.now().nanos &- at.nanos
        let byWall = Int64(environment.wallClock().timeIntervalSince(wall) * 1_000_000_000)
        guard byClock >= limit || byWall >= limit else { return nil }
        return max(byClock, byWall) / 1_000_000
    }

    /// 按着、退着满了 `idleLongEnoughToRearm`（十分钟）的放开——**只看时间**：
    /// - 人工断开那一格（`manualDisconnect`）：清掉，记一笔 `cast.auto.released by=time after=stop|cancel|
    ///   receiverAskedToStop afterMs=`；
    /// - 没成之后按着的那一台（`autoConnectHeldOffFor`），原因不是要用户先做点什么的那几种：放开，记一笔
    ///   `cast.auto.released by=time after=failed afterMs=`；
    /// - 膛退着、没在投的那一段（`idleSinceDisarmed`）：重新上膛，记一笔 `cast.auto.rearmed why=idle afterMs=`。
    ///   人工断开还按着的时候不上。
    ///
    /// 在这几下看，没有到点自己起投的闹钟：重新开始找（回到前台、界面上重新找）、上次用的那一台重新出现、
    /// 它的「自动连接」从关拨到开。正投着、正收尾、有一台排着队等着开投的时候不看。
    private func letGoOfWhatHasLastedLongEnough() {
        guard active == nil, teardown == nil, queued == nil else { return }
        if let stopped = manualDisconnect,
            let waited = millisecondsIfLongEnough(since: stopped.at, stopped.wall)
        {
            forgetTheManualDisconnect()
            environment.runtime.note(
                "cast.auto.released", ["by": "time", "after": stopped.kind.rawValue, "afterMs": "\(waited)"])
        }
        if let held = autoConnectHeldOffFor, !held.why.holdsAutoConnectUntilTheUserActs,
            let waited = millisecondsIfLongEnough(since: held.at, held.wall)
        {
            autoConnectHeldOffFor = nil
            environment.runtime.note(
                "cast.auto.released", ["by": "time", "after": "failed", "afterMs": "\(waited)"])
        }
        guard manualDisconnect == nil, !autoConnectArmed, let idle = idleSinceDisarmed,
            let waited = millisecondsIfLongEnough(since: idle.at, idle.wall)
        else { return }
        autoConnectArmed = true
        idleSinceDisarmed = nil
        environment.runtime.note("cast.auto.rearmed", ["why": "idle", "afterMs": "\(waited)"])
    }

    /// App 从后台回到前台的那一下（真的进过后台；锁屏再解锁也算）：「先不自动连」的记号全部放开——人工断开
    /// 的十分钟、没成之后按着的那一台（要用户先做点什么的那几种也放）、说得出原因按着的那几台、「蓝牙里听到
    /// 它先不自己去」「没听到收场、听到了放一回」，膛重新上。规矩：点开 App 就照常自动连，之前为什么没连不带
    /// 到这一回；退避只管一直留在前台的那一段（没成之后自己再试几遍、到头歇十分钟，人工断开歇十分钟）。重新
    /// 启动用不着这一手：这几样都只在内存里。
    ///
    /// 正投着、正收尾、有一台排着队的时候膛不动（那一次不受影响）；自动再试的那一轮留着接着办。有东西放开
    /// 才记一笔 `cast.auto.released by=foreground`。不发快照、不去连：叫的那一处接着看一眼清单。
    ///
    /// - Returns: 放开了什么没有。
    private func openingTheAppLetsGoOfEveryHoldOff() -> Bool {
        let idle = active == nil && teardown == nil && queued == nil
        let held =
            manualDisconnect != nil || autoConnectHeldOffFor != nil || !holdOffs.all().isEmpty
            || !heardStartsThatFailed.isEmpty || waitsToBeHeard != nil || (idle && !autoConnectArmed)
        guard held else { return false }
        manualDisconnect = nil
        autoConnectHeldOffFor = nil
        holdOffs.releaseAll()
        state.autoConnectHolds = [:]
        heardStartsThatFailed = [:]
        waitsToBeHeard = nil
        autoConnectSkipNoted = nil
        if idle {
            autoConnectArmed = true
            idleSinceDisarmed = nil
        }
        environment.runtime.note("cast.auto.released", ["by": "foreground"])
        return true
    }

    /// 这一台从现在起按着不自动连（只记在内存里），连同为什么没成、这一刻。
    private func holdOffAutoConnect(for receiver: String, why: CastFailure.Reason) {
        autoConnectHeldOffFor = (receiver, why, environment.runtime.clock.now(), environment.wallClock())
    }

    /// 上一次结束时声音被占着，而且就是刚才的事。两只钟都看：程序的钟（手机睡着时不走）和墙上的钟。
    private func audioWasDisplacedJustNow() -> Bool {
        guard let ended = audioDisplacedAtLastEnding else { return false }
        let limit = Self.displacedAudioMemory.nanos
        let byClock = environment.runtime.clock.now().nanos &- ended.at.nanos
        let byWall = environment.wallClock().timeIntervalSince(ended.wall) * 1_000_000_000
        return byClock <= limit && byWall <= Double(limit)
    }

    /// 因为「接收端要的画面格式变了、内容源不能在投屏中途改」而自动重新开始，连着做了几次、
    /// 中间一帧画面都没出过。出过画面、或者开始了新的一次投屏（用户点的、自动连上的），从 0 再数。
    private var formatRestarts = 0
    /// 连着重来这么多次都没出过画面，就不再试，照常以失败结束。
    static let formatRestartLimit = 3

    private struct ActiveSession {
        let number: Int
        let sourceID: SourceID
        /// 控制器开始这一次投屏的时刻（`cast.end` 里的 `afterMs` 从它算）。
        let startedAt: Instant
        var progress: SessionProgress
        let source: MeteredSource
        let probe: ThroughputProbe
        /// 这一次投屏里内容源交出过画面没有，问它（只带参数集的视频单元不算画面）。
        let firsts: FirstMediaNotes
        let task: Task<Void, Never>
        /// 这一次投屏的编排器（预览操作与实时读数找它）。
        let coordinator: SessionCoordinator
        var audio: SessionAudioTracker
        var remembered = false
        /// 蓝牙一键开投的那一次带的 Wi‑Fi（出了画面之后记到真正的那台车机名下）；平常为 nil。
        var wifiToSave: CarWiFiCredentials?
        /// 这一次带去的热点是车机刚在蓝牙里给的（不是库里存着的那一组）。记到收场：`SessionEnding.hotspotCameOverBluetooth`。
        var hotspotCameOverBluetooth = false
        /// 这一次带去的热点是用户刚手填的（「添加车机」，`castToANewCar`）：还没有主，在网络上找到车机时记到它
        /// 名下——和蓝牙里给的那一种一样要记，可它不是车机给的。
        var hotspotWasTyped = false
        /// 这一次是怎么够着车机的（首页清单里那一行说的「走的哪条路」）。
        var route: CarRoute = .presentNetwork
        /// 起头时就知道这一次是为清单里哪一台起的（带着它名下存着的热点去连的那一种）；不知道为 nil。
        var carID: String?
        /// 带着热点去连的那一种：起这一次的时候蓝牙里听到了车机（见 `castJoining`）。
        var carWasHeardOverBluetooth = false
        /// 带着热点去连的那一种带的那一组：这一次没成、到收场都没在网络上认出车机的，自动再试带着它再连一遍
        /// （`RetryRound.joining`）。
        var joinedWith: CarWiFiCredentials?
        /// 这一次是「不带凭据、只请手机来连」的试投（`SourceRequest.probesWithoutCredentials`；换布局重来的那一趟
        /// 照样这么带）。是用户点的还是自动连上的。
        var withoutCredentials = false
        var startedByUser = false
        /// 浏览器模式手动开投允许换网（`SourceRequest.allowsWiFiSwitch`，换布局重来透传）。
        var allowsWiFiSwitch = false
        /// 试投没等来手机时回头经蓝牙向车机要不要（`probeTimedOut`）：车机在蓝牙里说「网已经通了」起的那一次不要。
        var asksCarWhenTheProbeTimesOut = true
        /// 试投掐表：请手机来连的那一句是什么时候发出去的（没发为 nil）、到点收掉这一次的闹钟、有没有了结
        /// （手机连进来了，或者到点了）。
        var probeAskedAt: Instant?
        var probeTimer: (any CancelToken)?
        /// 等手机连上车机热点的那一段每秒报一次已等了几秒的那只闹钟（`joinWaitTicks`）。
        var joinWaitTimer: (any CancelToken)?
        var probeSettled = false
        /// 这一次投屏里已经替这台接收端记下的画面格式（没变就不再去动存储）。
        var rememberedFormat: NegotiatedFormat?
        /// 内容源最近一次报的「自己在忙什么」。
        var sourceActivity: SourceActivity = .idle
        /// 这一次投屏开始时用的全局帧率上限。
        let frameRateCap: Int
        /// 这一遍开投那一刻「投屏时传输声音」开没开（`SourceRequest.carriesAudio`）。这一遍里不变：换布局重来的
        /// 那一趟照它，不重读设置。
        let carriesAudio: Bool
        /// 内容源交出来的声音按路记着（给人看的实时状态用）。
        let audioLanes: AudioLaneMeter
        /// 连着的那条会话是什么时候没的；连着的时候、头一次连上之前为 nil。
        var receiverLostAt: Instant?
        /// 同一刻墙上的钟：程序的钟在 App 被挂起、手机睡着时不走，回到前台时拿这一只看是不是早过了期限。
        var receiverLostOnTheWall: Date?
    }

    /// 最近一次送进 `environment.experimentsChanged`（即 `CurrentExperiments` 盒子）的值：
    /// 投屏期间 `.nextCast` 项冻在开投那一刻、不往盒子里放新值，收场后再一并放行。
    private var publishedExperiments: ExperimentChoices

    /// 编排器报上来的几样东西，排进同一条流里保持先后。
    private enum SessionReport: Sendable {
        case progress(SessionEvent)
        case audio(SinkAudioOutput)
        case format(NegotiatedFormat)
        case presence(SinkPresence)
        /// 接收端说它跟不上内容源出画面的速度了。
        case pace(SinkPace)
        /// 刚建好的那条会话上，接收端说了自己有没有麦克风。
        case microphone(Bool)
        /// 刚建好的那条会话上，接收端在握手里报了自己的身份（照它在网络上宣告的那个样子）。
        case identity(String)
        /// 内容源交出了这一次投屏的第一帧画面。
        case firstPicture
        /// 内容源自己在忙的事变了。不是编排器报的：内容源在编排器开始之前就可能报。
        case sourceActivity(SourceActivity)
    }

    public init(_ environment: CastEnvironment) {
        self.environment = environment
        keepAliveLane = environment.keepAlive.map(KeepAliveLane.init)
        settingsStore = SettingsStore(store: environment.store)
        memory = ReceiverMemory(store: environment.store)
        interfaceSizes = InterfaceSizeStore(store: environment.store)
        microphones = ReceiverMicrophoneStore(store: environment.store)
        carAutoConnect = CarAutoConnectStore(store: environment.store)
        carRecords = CarDataRegistry(store: environment.store, carWiFi: environment.carWiFi)
        rememberedCars = RememberedCars(store: environment.store)
        carsTable = rememberedCars.all()
        var marks: [String: BluetoothCarMarks] = [:]
        for car in carsTable {
            if let data = environment.store.data(forKey: BluetoothCarConnector.marksKeyPrefix + car.key),
                let decoded = try? JSONDecoder().decode(BluetoothCarMarks.self, from: data)
            {
                marks[car.key] = decoded
            }
        }
        carMarks = marks
        previewTap = PreviewTap(
            notes: environment.runtime.notes, now: { [clock = environment.runtime.clock] in clock.now() })
        let settings = settingsStore.load()
        publishedExperiments = settings.experiments
        environment.experimentsChanged?(settings.experiments)
        Self.noteExperiments(settings.experiments, at: "launch", to: environment.runtime)
        let remembered = memory.lastUsed()

        state = CastSnapshot(
            receivers: ReceiverList(lastUsed: remembered), session: nil,
            lastEnding: nil,
            settings: settings,
            lastReceiver: remembered, sources: environment.sources.map(\.id),
            selectedSource: Self.selectedSource(settings, among: environment.sources),
            receiverProtocols: environment.sinks.map(\.id),
            selectedReceiverProtocol: Self.selectedReceiverProtocol(settings, among: environment.sinks),
            localAddresses: environment.localAddresses?.currentAddresses() ?? [],
            interfaceSizes: interfaceSizes.all())
        state.carAutoConnect = carAutoConnect.all()
        state.scansForReceivers = Self.scanner(for: state.selectedReceiverProtocol, in: environment) != nil
        if let remembered {
            state.lastReceiverEndpoint = memory.recentAddresses(for: SinkID(remembered.sinkID)).first
        }
        if let identity = environment.accessoryIdentity?() {
            state.accessoryIdentity = identity
            environment.runtime.note("cast.identity", ["status": identity.word])
        }
        var continuation: AsyncStream<CastSnapshot>.Continuation!
        snapshots = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation = $0 }
        updates = continuation
        // 头一份快照里清单已经有用过的那几台了（都还没搜到）；两路的情形和之后发的是同一个说法——还没开始找
        // （这里还调不了隔离的方法，照 `refreshCarList` 的头一步现算）。
        state.cars = CarListBuilder.cars(
            selected: state.selectedReceiverProtocol, listed: environment.carListProtocols,
            remembered: carsTable, rows: [], lastUsed: state.lastReceiver, casting: nil, ended: nil,
            phoneIsOn: { [addresses = state.localAddresses] in
                Self.phoneIsOnNetwork(ofEndpoint: $0, among: addresses)
            })
        let listsCars = state.selectedReceiverProtocol.map(environment.carListProtocols.contains) ?? false
        state.carSearch = CarSearch(
            network: CarSearch.Path(state: listsCars ? .paused(.notStarted) : .unavailable(.otherProtocol)),
            bluetooth: CarSearch.Path(state: .unavailable(.notWired)))
        updates.yield(state)
        // 预览跟不上停住了、停着的预览情况变了，取帧口来说一声（它不等人：这里只是往队里送一声，由队里那个
        // 常在的任务去看）。停了多久到时候问取帧口，不在这头另记：记在两处会拿上一回的时刻当这一回的。
        let looks = previewStallLooks
        previewTap.whenStalled { looks.lookAgain() }
        looks.run { [weak self] in await self?.considerAskingForAStalledPreview() }
    }

    /// 当前状态。
    public var snapshot: CastSnapshot {
        refreshCarList()
        return state
    }

    // MARK: 首页那张车机清单

    /// 「用过的车机」那张表，和它在内存里的一份（每发一份快照都要拼清单，不每次去读存储）。写表的几处写完
    /// 都重读一遍。
    private let rememberedCars: RememberedCars
    private var carsTable: [RememberedCar]
    /// 带着热点去连的那一次投屏，起头时知道的两样：为清单里哪一台起的（带着它名下存着的热点的那一种知道，
    /// 蓝牙里刚给了热点、不知道是替谁要的那一种不知道）、热点是哪来的。`castJoining` 记下，开始之后放进那一次
    /// 投屏；排着队还没开始的那一段清单也照它说。认的是那一台暂定的接收端，对不上的不用。
    private var pendingJoin: (peer: DiscoveredPeer, carID: String?, route: CarRoute)?
    /// 上一次投屏是为清单里哪一台起的、用的哪条路。跟着 `state.lastEnding` 走：它没了这个也不算数。
    private var endedCar: (carID: String?, route: CarRoute)?
    /// 网络那一路从这一回数起，有没有找满一个窗口（`networkSearchWindow`）。重新开始找、手机换了局域网，都从头数。
    private var networkSearchSettled = false
    /// 「找满一个窗口」的那只闹钟和它的号：停下找接收端、从头数的时候撤掉、换号，迟到的那一下对不上号不算。
    private var networkSearchTimer: (any CancelToken)?
    private var networkSearchCount = 0
    /// 网络那一路找满这么久还没发现的，才说得了「找过了、没找到」。车机在同一个网络上时一两秒里就报上来；
    /// 取得比那宽松，是给刚连上的网络留的。这个数是定的，没有实测依据。
    static let networkSearchWindow: TimeSpan = .seconds(8)

    /// 把清单和两路搜车机的情形照此刻的状态重拼一遍。发快照之前、外面来要当前状态的时候各拼一次。
    private func refreshCarList() {
        let addresses = state.localAddresses
        let heard = heardCarsToldApart()
        state.cars = CarListBuilder.cars(
            selected: state.selectedReceiverProtocol, listed: environment.carListProtocols,
            remembered: carsTable, rows: state.receivers.rows, lastUsed: state.lastReceiver,
            casting: castingForTheCarList(), ended: endedForTheCarList(), pending: pendingForTheCarList(),
            deleting: deletingCars,
            bluetooth: heard.unknown, recognised: heard.known, bluetoothAsk: bluetoothAskForTheCarList(),
            phoneIsOn: { Self.phoneIsOnNetwork(ofEndpoint: $0, among: addresses) })
        state.carSearch = CarSearch(network: networkSearchPath(), bluetooth: bluetoothSearch)
    }

    // MARK: 蓝牙里听到的车机

    /// 蓝牙里听到过的一台：还没和网络上的哪一台对上号，清单里各占一行（`ble|` 加设备摘要）。
    private struct HeardCar {
        var name: String?
        var advertisement: String?
        /// 连着几个听满的段没再听到它。每台各数各的，不随新的一轮清零；被当场停掉的那一段不数。
        var missed = 0
        /// 此刻算不算发现着：听到了就算，到被拿掉为止；我们自己不听的时候不算（留在清单里）。
        var found = true
    }
    private var heardCars: [String: HeardCar] = [:]
    /// 正听着的这一段里听到了哪几台（设备摘要）。
    private var heardThisPart: Set<String> = []
    /// 蓝牙这一路此刻的情形。听的那一圈没接上（没人报过）之前是「没接上」。
    private var bluetoothSearch = CarSearch.Path(state: .unavailable(.notWired))
    /// 这一轮听满了几段。这一路说得了「找过了、没找到」要满 `bluetoothPartsBeforeNotFound` 段；每一轮从头数，
    /// 蓝牙用不了的那一阵不算听过。
    private var bluetoothWholeParts = 0
    /// 一台车连着这么多个听满的段没再听到，才从清单里拿掉；这一路也要听满这么多段才说得了「未发现」。一段 15 秒
    /// （`BluetoothSurveyPlanner.seconds`），听着的时候一段接一段。
    static let bluetoothPartsBeforeNotFound = 2

    /// 每台用过的车机名下记着的蓝牙记号：上一次经蓝牙要到热点、在那个网络上找到它时，蓝牙里连的是哪一台
    /// （设备的摘要、广播里厂商数据的摘要；`BluetoothCarConnector.carLocated(as:)` 记的）。认「蓝牙里听到的是
    /// 哪一台」只靠它——那一下是蓝牙里的那一台和网络上的那一台头一回对上号，之前不按名字猜。表变了、
    /// 记号刚记下的时候重读（`reloadCarMarks`）。
    private var carMarks: [String: BluetoothCarMarks] = [:]

    private func reloadCarMarks() {
        var marks: [String: BluetoothCarMarks] = [:]
        for car in carsTable {
            let key = BluetoothCarConnector.marksKeyPrefix + car.key
            guard let data = environment.store.data(forKey: key),
                let decoded = try? JSONDecoder().decode(BluetoothCarMarks.self, from: data)
            else { continue }
            marks[car.key] = decoded
        }
        carMarks = marks
    }

    /// 经蓝牙向车机要的那个口子（`HotspotFlow.askCar`），点名要这一台：蓝牙那一头在它名下记着记号的（连成过
    /// 一次），叫之前先说「这一回只连它」（`HotspotFlow.aim`）；没记着的、不知道是哪一台的说「不点名」。
    private func askCar(named key: String?) -> (@Sendable () async -> Void)? {
        guard let flow = environment.hotspotFlow, let ask = flow.askCar else { return nil }
        // 这个口子是用户点的那一回走的：点名的那一台没听到时许退。
        let aim = aim(at: key, mayStandIn: true)
        return { [weak self] in
            await self?.aBluetoothAskBegins(for: key, byTheUser: true)
            flow.aim?(aim)
            await ask()
        }
    }

    /// 同上，等那一回收了场才返回的那个口子（`HotspotFlow.askCarAndWait`）。
    ///
    /// - Parameter mayStandIn: 点名的那一台这一回没听到时，许不许退到恰好听到的另一台认不出的车机
    ///   （`BluetoothNamedCar`）。用户点起头的那一回许；控制器自己去的（蓝牙里听到就自己投、自动连上没投成
    ///   换到蓝牙、自动那一轮里再要）不许——认不出是哪一台的不自动去碰。
    private func askCarAndWait(
        named key: String?, mayStandIn: Bool
    ) -> (@Sendable () async -> BluetoothCarAskOutcome)? {
        guard let flow = environment.hotspotFlow, let ask = flow.askCarAndWait else { return nil }
        let aim = aim(at: key, mayStandIn: mayStandIn)
        return { [weak self] in
            await self?.aBluetoothAskBegins(for: key)
            flow.aim?(aim)
            return await ask()
        }
    }

    /// 点名连 `key` 这一台：它的记号、别的记着的车机的记号（照键排过）、许不许退。它名下没记着的：不点名。
    private func aim(at key: String?, mayStandIn: Bool) -> BluetoothCarAim? {
        guard let key, let marks = carMarks[key] else { return nil }
        let others = carMarks.filter { $0.key != key }.sorted { $0.key < $1.key }.map(\.value)
        return BluetoothCarAim(only: marks, notThese: others, mayStandIn: mayStandIn)
    }

    /// 控制器经蓝牙向车机要的一回起头了，替的是清单里这一台（不知道是哪一台为 nil）。上一回没成的那一句到此
    /// 收起来。`byTheUser`：走的是用户点起头的那个口子（`askCar(named:)`）——记下来，被后台收掉的回前台接着要
    /// （`usersAsk`）；控制器自己去要的那一种另有自己的收场，不记。
    private func aBluetoothAskBegins(for key: String?, byTheUser: Bool = false) {
        let before = state.cars
        bluetoothAskIsFor = key
        bluetoothAskWasSeenWorking = false
        bluetoothAskFailed = nil
        usersAsk = byTheUser ? UsersAsk(key: key, intent: intent) : nil
        refreshCarList()
        if state.cars != before { updates.yield(state) }
    }

    /// 首页蓝牙那一组的「开始投屏」/「重试」（蓝牙里听到、认不出是哪一台的那一组）：连接器是界面自己去叫的，
    /// 叫之前先说这一声——控制器记下「用户点起头的一回在办」（`usersAsk`，不知道是替哪一台）。取热点取到一半
    /// App 退到后台、那一回被收掉的，回到前台控制器接着要（`resumeTheUsersAskCalledOffInBackground`），不用他
    /// 再点一次。这一声只是记下，不去叫连接器。
    public func theUserAsksTheCarHeardOverBluetooth() {
        aBluetoothAskBegins(for: nil, byTheUser: true)
    }

    /// 蓝牙连接器走到哪一步了（App 的组合根照先后把 `BluetoothCarConnector.connections()` 的每一个值报来）。
    /// 控制器自己起的那一回（`bluetoothAskIsFor` 记着替哪一台）：在办的那几步、没成的原因挂到清单里那一台
    /// 名下（`CarActivity.bluetooth` / `CarEnding.Cause.bluetooth`），界面不用自己记「用户点的是哪一台」。界面
    /// 自己叫连接器的那一回不知道是替谁，不挂。清单变了才发快照。
    public func bluetoothConnection(_ now: BluetoothCarConnection) {
        let before = state.cars
        bluetoothNow = now
        switch now {
        case .working:
            if bluetoothAskIsFor != nil { bluetoothAskWasSeenWorking = true }
            // 「不办了」之后又在办：那是别人起的另一回（界面自己叫连接器的），用户点起头的那一回到此不记。
            if usersAsk?.stoppedAt != nil { usersAsk = nil }
            usersAsk?.wasSeenWorking = true
        case .failed(let why):
            if let key = bluetoothAskIsFor, bluetoothAskWasSeenWorking {
                bluetoothAskFailed = (key, why)
                bluetoothAskIsFor = nil
            }
            // 没要到：那是没成（屏上有那一句和「重试」），不是被收掉的，回前台不接着要。
            if usersAsk?.wasSeenWorking == true { usersAsk = nil }
        case .none, .heard, .notHeard:
            if bluetoothAskWasSeenWorking { bluetoothAskIsFor = nil }
            theUsersAskWasCalledOff()
        }
        refreshCarList()
        if state.cars != before { updates.yield(state) }
    }

    /// 连接器报「不办了」——没说没要到，也没交给投屏（交了的那一回 `start` 已经把 `usersAsk` 清了）。用户点起头
    /// 的那一回正办着的话：App 已经在后台，就是被后台收掉的，回前台接着要；还在前台，先记下这一刻——「退到
    /// 后台」那一声可能晚一步到（`applicationDidEnterBackground`）。
    private func theUsersAskWasCalledOff() {
        guard var ask = usersAsk, ask.wasSeenWorking, ask.stoppedAt == nil, !ask.resumesInFront
        else { return }
        if inBackground {
            ask.resumesInFront = true
        } else {
            ask.stoppedAt = environment.runtime.clock.now()
        }
        usersAsk = ask
    }

    /// App 退到后台的那一下：用户点起头的那一回正办着（连接器随后会报「不办了」），或者连接器刚报过「不办了」
    /// ——那一回是被后台收掉的，记下回前台接着要。「不办了」报了好一阵才退后台的不是这回事，那一回不记了。
    private func theUsersAskMeetsTheBackground() {
        guard var ask = usersAsk, ask.wasSeenWorking else { return }
        if let stopped = ask.stoppedAt {
            let since = environment.runtime.clock.now().nanos &- stopped.nanos
            guard since <= Self.backgroundFollowsTheStopWithin.nanos else {
                usersAsk = nil
                return
            }
        } else if !bluetoothNow.isWorking {
            return
        }
        ask.resumesInFront = true
        usersAsk = ask
    }

    /// 用户点起头、经蓝牙向车机要热点的那一回是被「App 退到后台」收掉的（`usersAsk`）：回到前台接着要，不用他
    /// 再点一次。这期间他点过停止、点过别的（`intent` 变过）、有一次投屏起来了、那一台删掉了的不接。名下存着
    /// 热点的那一种不走这里：它退回用存着的那一份接着连（`theAskBeforeJoiningEnded`）。记一笔
    /// `cast.join state=ask_car after=background`。
    private func resumeTheUsersAskCalledOffInBackground() async {
        guard let ask = usersAsk, ask.resumesInFront else { return }
        usersAsk = nil
        guard ask.intent == intent, !inBackground, state.session == nil, active == nil, queued == nil,
            teardown == nil, retryRound == nil, automaticAsk == nil, fetchingFirst == nil,
            environment.allowsBluetoothCast, ask.key.map({ !deletingCars.contains($0) }) ?? true,
            let again = askCar(named: ask.key)
        else { return }
        environment.runtime.note("cast.join", ["state": "ask_car", "after": "background"])
        // 先对蓝牙那一头说「App 在前台了」：它不在前台时来叫的不起，而它自己听系统的那一声可能比这里晚到。
        environment.hotspotFlow?.appIsInFront?()
        await again()
    }

    /// 蓝牙那一回在清单里挂在哪一台名下、是什么样：在办的（连接器报着「在办」、控制器记着替哪一台）说到哪
    /// 一步；没成的说原因。
    private func bluetoothAskForTheCarList() -> CarListBuilder.BluetoothAsk? {
        if let key = bluetoothAskIsFor, bluetoothAskWasSeenWorking, case .working(let step) = bluetoothNow {
            return CarListBuilder.BluetoothAsk(carID: key, state: .working(step))
        }
        if let failed = bluetoothAskFailed {
            return CarListBuilder.BluetoothAsk(carID: failed.carID, state: .failed(failed.why))
        }
        return nil
    }

    /// 蓝牙里听到的这一台是哪一台用过的车机：设备的摘要对得上的优先，没有再看广播那一串的摘要。对不上为
    /// nil。两台记着的车都对得上时（广播那一串正好一样）取键排在前面的那一台：每一份快照挑的是同一台。
    private func carRecognised(device: String, advertisement: String?) -> String? {
        let known = carMarks.sorted { $0.key < $1.key }
        if let byDevice = known.first(where: { $0.value.device == device }) { return byDevice.key }
        guard let advertisement else { return nil }
        return known.first { $0.value.advertisement == advertisement }?.key
    }

    /// 蓝牙里听到过的那几台分两拨：认出是哪一台用过的车机的（并进它那一行）、没认出的（各占一行）。同一台
    /// 车机名下认出两台设备的（换过地址）：有一台听到着就算听到着。
    private func heardCarsToldApart() -> (
        known: [String: CarListBuilder.HeardCar], unknown: [CarListBuilder.HeardCar]
    ) {
        var known: [String: CarListBuilder.HeardCar] = [:]
        var unknown: [CarListBuilder.HeardCar] = []
        for (device, car) in heardCars.sorted(by: { $0.key < $1.key }) {
            let heard = CarListBuilder.HeardCar(digest: device, name: car.name, found: car.found)
            guard let key = carRecognised(device: device, advertisement: car.advertisement) else {
                unknown.append(heard)
                continue
            }
            if let earlier = known[key], earlier.found, !heard.found { continue }
            known[key] = heard
        }
        return (known, unknown)
    }

    /// 听车机的那一圈报来的一声（照先后报）：记每台车听到着没有、蓝牙这一路此刻说得了什么，清单跟着变。
    /// 这里只记，不连任何设备、不开投。
    ///
    /// 清单和两路的情形没变就不发快照：真手机上同一台车机的广播一秒里来好几次，每来一次都发一份的话界面跟着
    /// 白比一遍。听到车机的那一下重读配件证书、读出来变了的也发。
    public func bluetoothListening(_ event: BluetoothListeningEvent) {
        let before = (cars: state.cars, search: state.carSearch, identity: state.accessoryIdentity)
        defer {
            refreshCarList()
            if state.cars != before.cars || state.carSearch != before.search
                || state.accessoryIdentity != before.identity
            {
                updates.yield(state)
            }
        }
        switch event {
        case .partBegan:
            heardThisPart = []
            bluetoothSearch = CarSearch.Path(
                state: .searching,
                hasCompletedAWindow: bluetoothWholeParts >= Self.bluetoothPartsBeforeNotFound)
        case .heard(let car):
            guard bluetoothSearch.state == .searching else { return }
            heardThisPart.insert(car.device)
            var known = heardCars[car.device] ?? HeardCar()
            known.name = car.name ?? known.name
            known.advertisement = car.advertisement ?? known.advertisement
            known.missed = 0
            known.found = true
            heardCars[car.device] = known
            startTheCarHeardOverBluetoothIfItShould()
        case .partEnded(let whole):
            defer { heardThisPart = [] }
            guard whole, bluetoothSearch.state == .searching else { return }
            bluetoothWholeParts += 1
            for (device, var car) in heardCars where !heardThisPart.contains(device) {
                car.missed += 1
                heardCars[device] = car.missed >= Self.bluetoothPartsBeforeNotFound ? nil : car
            }
            bluetoothSearch.hasCompletedAWindow =
                bluetoothWholeParts >= Self.bluetoothPartsBeforeNotFound
        case .stopped(let why):
            switch why {
            case .casting: weStoppedListening(.paused(.casting))
            case .notInFront: weStoppedListening(.paused(.notInFront))
            case .otherProtocol:
                weStoppedListening(.unavailable(.otherProtocol))
                heardCars = [:]
            }
        case .unavailable(let why):
            switch why {
            case .poweredOff: weStoppedListening(.unavailable(.bluetoothOff))
            case .unauthorized, .unknown: weStoppedListening(.unavailable(.bluetoothUnauthorized))
            case .unsupported: weStoppedListening(.unavailable(.bluetoothUnsupported))
            }
        }
    }

    /// 蓝牙里听到了一台认得出的用过的车机：它的「自动连接」开着、不在人工断开的十分钟里、此刻没有别的在投 /
    /// 在办、App 在前台——不等人点，自己走蓝牙那条路投（向它要热点 → 连上 → 在它的网络上找到它 → 投；用的是
    /// 没投成之后自己换到蓝牙去要的那一套，`askTheCarAutomatically`）。规矩：自动启动只在两种时候，蓝牙听到了
    /// 这台车机、局域网上搜到了这台车机；两样都没有不自己试。
    ///
    /// - 不限于上次用的那一台。同时听到几台都符合：先上次用的，再照最近用过的先后。
    /// - 认不出是哪一台的（没和哪一台用过的车机对上号）不自动：要用户点一次、连成了记下记号，下回才认得。
    /// - 它此刻在局域网的清单里：不在这里起，那一路自己管（`autoConnectIfAUsedCarIsListed`）。
    /// - 自己去要、没交成的那一台，十分钟里不再因为听到它自己去要（`heardStartsThatFailed`）；过一会儿可能就好
    ///   的原因没要到的，先在自动再试的那一轮里再要几遍（`afterTheCarWasNotAsked`），那一轮到头才算。交成了、
    ///   之后那一次投屏没成的也一样。
    /// - 上一回经蓝牙去要、因为没听到它收了场的那一台：头一次听到它放过去一回（`waitsToBeHeard`）。
    /// - 去连的那一下点名连认出来的那一台（`askCarAndWait(named:)`）：旁边另有一台车机在广播也不连它。
    private func startTheCarHeardOverBluetoothIfItShould() {
        guard environment.allowsBluetoothCast, !inBackground, environment.hotspotFlow?.askCarAndWait != nil
        else { return }
        guard active == nil, teardown == nil, queued == nil, awaiting == nil, state.session == nil,
            retryRound == nil, automaticAsk == nil, fetchingFirst == nil, state.awaitedReceiver == nil
        else { return }
        letGoOfWhatHasLastedLongEnough()
        guard manualDisconnect == nil else { return }
        let heard = heardCarsToldApart().known.filter { $0.value.found }
        guard !heard.isEmpty else { return }
        let lastKey = state.lastReceiver.map {
            ReceiverInterfaceSize.key(sinkID: $0.sinkID, identity: $0.identity)
        }
        let listed = Set(state.receivers.rows.map { ReceiverInterfaceSize.key(for: $0.peer) })
        // 几台都符合时挑的先后和局域网那一路是同一处（`autoConnectOrder`）：上次用的那一台排最前，其余照最近
        // 投出画面的先后；没投出过画面的不在里面。
        let order = Self.autoConnectOrder(of: Array(heard.keys), lastUsed: lastKey, remembered: carsTable)
        for key in order {
            guard let car = carsTable.first(where: { $0.key == key }) else { continue }
            // 上一回经蓝牙去要、因为没听到它收了场的那一台，现在听到了：放它过去一回——它在局域网清单里、按着
            // 「先不自动连」的也去（那一路正是因为够不着它才换到蓝牙的）。
            let awaited = waitsToBeHeard == key
            guard !deletingCars.contains(key), !listed.contains(key) || awaited, state.autoConnects(for: key),
                holdOffs.why(for: key) == nil, autoConnectHeldOffFor?.receiver != key || awaited
            else { continue }
            if let failed = heardStartsThatFailed[key] {
                guard millisecondsIfLongEnough(since: failed.at, failed.wall) != nil else { continue }
                heardStartsThatFailed[key] = nil
            }
            let now = environment.runtime.clock.now()
            if let identity = state.accessoryIdentity, !identity.isUsable,
                let read = identityRereadForAHeardCarAt,
                now.nanos &- read.nanos < Self.identityRereadForAHeardCar.nanos
            {
                return
            }
            identityRereadForAHeardCarAt = now
            rereadAccessoryIdentity()
            if let identity = state.accessoryIdentity, !identity.isUsable { return }
            guard let ask = askCarAndWait(named: key, mayStandIn: false) else { return }
            if awaited { waitsToBeHeard = nil }
            let peer = DiscoveredPeer(
                id: car.endpoint ?? "", name: car.name, sinkID: SinkID(car.sinkID), identity: car.identity)
            askTheCarAutomatically(ask, about: peer, after: 0, heardAs: key)
            return
        }
    }

    /// 我们自己不听了（停着、用不了）：听到过的留在清单里、不再算发现着；这一路「听满了几段」从头数。
    private func weStoppedListening(_ state: CarSearch.State) {
        heardThisPart = []
        bluetoothWholeParts = 0
        bluetoothSearch = CarSearch.Path(state: state)
        for device in heardCars.keys { heardCars[device]?.found = false }
    }

    /// 这一次投屏在清单里算在哪一台名下、用的哪条路。排着队等上一次收尾的那一段也算（那时还没有 `active`）。
    private func castingForTheCarList() -> CarListBuilder.Casting? {
        guard let shown = state.session else { return nil }
        let wait = shown.joinWait.map { (elapsedSeconds: $0.elapsedSeconds, limitSeconds: $0.limitSeconds) }
        if let session = active {
            // 在网络上找到了、换成有身份的那一台之后，照它自己认；还是暂定的那一台、或者试连到的没有身份的
            // 那一台时，照起头时知道的认。
            let peer = session.progress.peer
            return CarListBuilder.Casting(
                carID: peer.identity == nil ? session.carID : nil, peer: peer, route: session.route,
                joinWait: wait, locating: locating?.number == session.number)
        }
        if let pending = pendingJoin, pending.peer == shown.peer {
            return CarListBuilder.Casting(
                carID: pending.carID, peer: shown.peer, route: pending.route, joinWait: wait)
        }
        return CarListBuilder.Casting(carID: nil, peer: shown.peer, route: .presentNetwork, joinWait: wait)
    }

    private func endedForTheCarList() -> CarListBuilder.Ended? {
        guard let ending = state.lastEnding else { return nil }
        // 收场时还是没有身份的那一台（没在网络上认出车机）：照起头时知道的那一台认；认出过的照它自己认。
        return CarListBuilder.Ended(
            carID: ending.peer.identity == nil ? endedCar?.carID : nil, ending: ending,
            route: endedCar?.route ?? .presentNetwork)
    }

    /// 没成之后自己接着办的那一段、记着要投等它重新出现的那一项：各说的是哪一台。没有身份的那一台照上一次
    /// 收场认的那一台认（这两样都跟在一次没成的投屏后面）。
    private func pendingForTheCarList() -> [CarListBuilder.Pending] {
        var pending: [CarListBuilder.Pending] = []
        if let retry = state.autoRetry {
            pending.append(
                CarListBuilder.Pending(
                    carID: retry.peer.identity == nil ? endedCar?.carID : nil, peer: retry.peer,
                    what: .retrying(retry.step, retriesDone: retry.retriesDone, limit: retry.limit)))
        }
        if let awaited = state.awaitedReceiver {
            pending.append(
                CarListBuilder.Pending(
                    carID: awaited.peer.identity == nil ? endedCar?.carID : nil, peer: awaited.peer,
                    what: .awaited(awaited.state)))
        }
        return pending
    }

    /// 网络那一路此刻的情形。
    private func networkSearchPath() -> CarSearch.Path {
        guard let selected = state.selectedReceiverProtocol, environment.carListProtocols.contains(selected)
        else { return CarSearch.Path(state: .unavailable(.otherProtocol)) }
        if state.receivers.issues[selected] != nil {
            return CarSearch.Path(state: .unavailable(.discoveryIssue))
        }
        guard discoveryWanted, !discoveryTasks.isEmpty else {
            return CarSearch.Path(state: .paused(inBackground ? .notInFront : .notStarted))
        }
        guard state.localAddresses.contains(where: { $0.kind == .lan }) else {
            return CarSearch.Path(state: .unavailable(.noLocalNetwork))
        }
        return CarSearch.Path(state: .searching, hasCompletedAWindow: networkSearchSettled)
    }

    /// 网络那一路从头数「找满一个窗口」：重新开始找的那一下、手机连上一个新的局域网的那一下。没在找、选的
    /// 协议不拼清单的不挂闹钟。
    private func networkSearchCountsAgain() {
        networkSearchTimer?.cancel()
        networkSearchTimer = nil
        networkSearchSettled = false
        networkSearchCount += 1
        guard discoveryWanted, let selected = state.selectedReceiverProtocol,
            environment.carListProtocols.contains(selected)
        else { return }
        let count = networkSearchCount
        // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 它只是从钟的回调跳回控制器，不属于哪一次
        // 投屏，所以不看取消；② 撤的是那只闹钟（停下找、从头数的时候），闹钟没响就没有这个任务；③ 回到控制器先
        // 对号——之后又从头数过、停过的那一回不算。
        networkSearchTimer = environment.runtime.clock.schedule(after: Self.networkSearchWindow) {
            [weak self] in
            Task { await self?.networkSearchWindowPassed(count) }
        }
    }

    private func networkSearchWindowPassed(_ count: Int) {
        guard count == networkSearchCount, !networkSearchSettled else { return }
        networkSearchTimer = nil
        networkSearchSettled = true
        publish()
    }

    /// 这台车机投出了画面：记进「用过的车机」（名字、此刻、端点）。清单不拼的协议、没有稳定身份的不记。表满了
    /// 被挤掉的那一台整台删掉（和「删除此车机」同一个动作），记一笔 `cars.forgotten why=limit`。
    private func rememberTheCar(_ peer: DiscoveredPeer) {
        guard environment.carListProtocols.contains(peer.sinkID),
            let pushedOut = rememberedCars.used(peer, at: environment.wallClock())
        else { return }
        carsTable = rememberedCars.all()
        reloadCarMarks()
        forgetCarsPushedOut(pushedOut)
    }

    private func forgetCarsPushedOut(_ cars: [RememberedCar]) {
        for car in cars {
            environment.runtime.note("cars.forgotten", ["why": "limit"])
            let key = car.key
            // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 删的是另一台车机名下存的东西（要等
            // 钥匙串），和正在走的这一次投屏无关，所以不看取消；② 句柄不留：删完就完，没有要撤它的时候；③ 回到
            // 控制器走的就是「删除此车机」那一个入口，它自己对着此刻的状态办（正投着那一台的不删）。
            Task { [weak self] in _ = await self?.deleteCar(receiverKey: key) }
        }
    }

    // MARK: 发现

    /// App 退到后台时调。没有在投的话，停止找接收端：省电，也不在后台去探别人的网络
    /// （接收端的持续发现只在有人订阅时才干活）。正投着时不停——重连要靠发现找车机的新地址——
    /// 等这一次投完再停。
    ///
    /// 正投着、又接了保活：问它一声还保不保着（没在保的话它会再试一次），答案记一笔
    /// `cast.keepalive.background`。保不住时现在只记、不停投屏——停不停还没定。
    public func applicationDidEnterBackground() {
        inBackground = true
        theUsersAskMeetsTheBackground()
        stopScanning(why: "background")
        joinWaitPauses()
        retryPauses()
        stopDiscoveryIfIdleInBackground()
        if let session = active { askKeepAliveInBackground(castNumber: session.number) }
    }

    /// App 在后台、而且正投着：问保活一声还保不保着，答案记一笔。
    ///
    /// 没接保活（组合根漏了那一项）也记一笔 `alive=0 why=unwired`：不记的话记录里什么都没有，分不出是没退到
    /// 后台，还是退了、没有保活可问——而没有保活的投屏退到后台几秒就会被系统挂起。
    private func askKeepAliveInBackground(castNumber number: Int) {
        let runtime = environment.runtime
        guard let keepAliveLane else {
            runtime.note("cast.keepalive.background", ["n": "\(number)", "alive": "0", "why": "unwired"])
            return
        }
        keepAliveLane.appDidEnterBackgroundWhileCasting { alive in
            runtime.note("cast.keepalive.background", ["n": "\(number)", "alive": alive ? "1" : "0"])
        }
    }

    /// App 回到前台时调：重新找接收端（可以从「没有本地网络权限」里恢复），并重读本机地址。
    ///
    /// 发现本来就开着、没出问题的时候不重来，只重读本机地址：重来会把表清空再报一遍，正在投的那一行跟着
    /// 从首页消失再出现。这样的时候有两种——App 刚启动，界面先开始找、系统随后才报「到前台」（真机记录里
    /// 每次启动都有这一下）；正投着，发现在后台一直开着（重连要靠它）。没在投的时候进后台，发现是停了的
    /// （`stopDiscoveryIfIdleInBackground`），回来照旧重新开始。
    ///
    /// 真的进过后台再回来的（锁屏再解锁也算；下拉通知、系统弹框那种一闪的不经过「退到后台」那一声）：「先不
    /// 自动连」的记号全部放开，照常自动连（`openingTheAppLetsGoOfEveryHoldOff`）。
    ///
    /// 用户点起头、经蓝牙向车机要热点的那一回是被「退到后台」收掉的：最后接着要
    /// （`resumeTheUsersAskCalledOffInBackground`；叫蓝牙那一头的那一句要等，所以这个入口是 `async`）。
    public func applicationWillEnterForeground() async {
        theAppCameToTheFront()
        await resumeTheUsersAskCalledOffInBackground()
    }

    private func theAppCameToTheFront() {
        let cameBack = inBackground
        inBackground = false
        joinWaitResumes()
        // 配件证书的情形重读一遍：锁着屏时读不出来的，人回来了（手机解锁了）多半就读得出了。
        let identityChanged = rereadAccessoryIdentity()
        // 等接收端早就等过了期限的（App 被挂起时闹钟不响）：这一次当场到此为止，下面接着重新找。
        endTheCastIfTheReceiverHasBeenAwayPastTheLimit()
        // 正投着回到前台：叫保活一声（在后台被打断过、没恢复的这时候恢复）。上面当场收了的已经
        // 不算「正投着」。
        if active != nil { keepAliveLane?.appWillEnterForegroundWhileCasting() }
        // 正等着一台接收端重新出现的话，先看是不是已经等过了点：App 被挂起的时候到点的定时器不响，而下面
        // 重新开始找会把接收端重新报一遍——不先看的话界面还写着「正在等」，先后也要靠运气。
        timeOutTheWaitIfOverdue()
        let letGo = cameBack && openingTheAppLetsGoOfEveryHoldOff()
        // 发现开得好好的就不重来——除非欠着一次「重新找时上膛」：上一次是等接收端等到了点收的场，本该在后台
        // 把发现停掉、回前台时重新找，可收尾还没做完 App 就回来了，发现没来得及停。这时不重新找的话，留在
        // 列表里的还是那一行旧的，车机就在跟前也不自动连（见 `receiverReturnLimitDue`）。
        if discoveryIsRunningFine, !rearmsWhenDiscoveryRestarts {
            if identityChanged || letGo {
                // 发现没有重来，接收端不会重新报一遍：补看一眼该不该自动连（这一下拿得出证书了的、刚放开
                // 「先不自动连」的就连得上）。
                autoConnectIfAUsedCarIsListed()
                publish()
            }
            refreshLocalAddresses()
            retryResumes()
            return
        }
        startDiscovery()
        retryResumes()
    }

    /// 选定的那一种投屏协议的发现正开着，而且没有报过问题。
    private var discoveryIsRunningFine: Bool {
        guard discoveryWanted, !discoveryTasks.isEmpty, let selected = state.selectedReceiverProtocol else {
            return false
        }
        return state.receivers.issues[selected] == nil
    }

    /// 手机（App 界面）的深浅色，深色为 true。界面头一次知道它时、以及它变了时调；值没变可以放心重复调。
    ///
    /// 车载界面的昼夜平时听接收端的（车灯、车机自己的设置）。可是会报昼夜的接收端只有一种；别的不报，
    /// 车载界面就一直是白天的样子，手机是深色也一样。所以这一遍投屏里接收端没报过昼夜时，拿手机的深浅色
    /// 当昼夜交给内容源；接收端报过之后听接收端的，手机的不再转。之后开始的每一次投屏拿它当初值。
    /// 界面从没调过的话什么都不发，和以前一样。
    ///
    /// 头一次报的当场算数（App 一启动就可能自动连，要有初值）。之后的变化等 `appearanceSettleTime`
    /// 没再变才算数；这期间又变回去了，就当没变过。
    public func phoneAppearanceChanged(isDark: Bool) {
        // 正等着站稳的就是这个值：不重新计时。
        if unsettledAppearance?.dark == isDark { return }
        unsettledAppearance?.timer.cancel()
        unsettledAppearance = nil
        guard phoneIsDark != isDark else { return }
        guard phoneIsDark != nil else {
            adoptAppearance(dark: isDark)
            return
        }
        appearanceRound += 1
        let round = appearanceRound
        let timer = environment.runtime.clock.schedule(after: Self.appearanceSettleTime) { [weak self] in
            Task { await self?.appearanceSettled(round) }
        }
        unsettledAppearance = (isDark, round, timer)
    }

    private func appearanceSettled(_ round: Int) {
        guard let settled = unsettledAppearance, settled.round == round else { return }
        unsettledAppearance = nil
        adoptAppearance(dark: settled.dark)
    }

    private func adoptAppearance(dark: Bool) {
        phoneIsDark = dark
        active?.source.phoneAppearanceChanged(isDark: dark)
    }

    private func stopDiscoveryIfIdleInBackground() {
        guard inBackground, active == nil, teardown == nil, queued == nil else { return }
        stopDiscovery()
    }

    /// 开始（或重新开始）找接收端：只找选定的那一种投屏协议的。可以从「没有本地网络权限」里恢复。
    public func startDiscovery() {
        haltDiscovery()
        discoveryWanted = true
        if rearmsWhenDiscoveryRestarts {
            rearmsWhenDiscoveryRestarts = false
            autoConnectArmed = true
        }
        letGoOfWhatHasLastedLongEnough()
        localAddressesAre(environment.localAddresses?.currentAddresses() ?? [])
        let round = discoveryRound
        // 网络那一路从头找起：找满一个窗口之前，没发现的车机不算「找过了、没找到」。
        networkSearchCountsAgain()
        for sink in environment.sinks where sink.id == state.selectedReceiverProtocol {
            state.receivers.discoveryRestarted(for: sink.id)
            let events = sink.peerEvents(env: environment.runtime)
            let sinkID = sink.id
            discoveryTasks.append(
                Task { [weak self] in
                    do {
                        for try await event in events {
                            await self?.discovered(event, from: sinkID, round: round)
                        }
                        await self?.discoveryEnded(for: sinkID, error: nil, round: round)
                    } catch {
                        await self?.discoveryEnded(for: sinkID, error: error, round: round)
                    }
                })
        }
        publish()
    }

    /// 停止找接收端。已经列出的接收端留在表里。
    public func stopDiscovery() {
        discoveryWanted = false
        haltDiscovery()
    }

    private func haltDiscovery() {
        // 「扫描整个网段」找到的是从这一轮发现的流里报出来的：这一轮停了，正找着的那一遍也停，上一遍的结果不留。
        stopScanning(why: "search")
        state.receiverScan = nil
        discoveryRound += 1
        discoveryTasks.forEach { $0.cancel() }
        discoveryTasks.removeAll()
        networkSearchTimer?.cancel()
        networkSearchTimer = nil
        networkSearchCount += 1
    }

    private func discovered(_ event: PeerEvent, from sink: SinkID, round: Int) {
        guard round == discoveryRound else { return }
        let last = memory.lastUsed()
        let wasListed = last.map { state.receivers.row(matching: $0) != nil } ?? false
        let usedBefore = Set(usedCarsListed().map { ReceiverInterfaceSize.key(for: $0.peer) })
        state.receivers.apply(event, from: sink)
        // 接收端出现、下线多半是手机的网络刚变过（先开着 App、后连上车机热点，车机这才出现）：本机地址顺手重读
        // 一次。不读的话快照里还是连上热点之前的地址，界面照它判「这一次走不走 Wi‑Fi」会判错——新车机该先填
        // Wi‑Fi 的没拦住，点开始不带 Wi‑Fi 白等 45 秒。
        localAddressesAre(environment.localAddresses?.currentAddresses() ?? state.localAddresses)
        // 蓝牙一键开投正在网络上找车机：这一种协议里出现了一台就是它。
        theCarMayHaveBeenLocated()
        // 蓝牙一键开投还在等手机连上车机的 Wi‑Fi：这一种协议里新出现了一台，手机多半本来就在车机的网上。
        theCarMayAlreadyBeOnThePresentNetwork()
        // 等着的那一台出现了：开投。排在「上次用的接收端出现就自动连」前面——两头都想投同一台时只投这一次。
        awaitedReceiverMayHaveAppeared()
        // 自动再试到了点、正等着那一台出现：它来了就试。
        retryIfTheCarAppeared()
        let used = usedCarsListed()
        // 用过的车机里有一台刚（重新）出现：按着、退着满了十分钟的这一下放开（一直开在前台的人等不到「重新开始找」
        // 的那一下）。
        if used.contains(where: { !usedBefore.contains(ReceiverInterfaceSize.key(for: $0.peer)) }) {
            letGoOfWhatHasLastedLongEnough()
        }
        if let last, wasListed, state.receivers.row(matching: last) == nil {
            autoConnectSkipNoted = nil
            // 上次用的接收端下线了（这一条事件把它从表里拿走的）：重新上膛。清单里此刻还留着另一台用过的、
            // 「自动连接」开着的车机，下面那一眼当场就连它，不等谁再出现（和搜到就连是一回事）；
            // 没有就等下一台出现。
            // 只是「此刻不在表里」不算：重新开始找的时候表是清空了重报的，别的接收端先报上来的那一下它当然
            // 不在——那不是它下线了。按「不在」算的话，用户喊停之后一重新找就会被自动连回去，而且连不连
            // 取决于几台接收端报上来的先后。
            // 人工断开退的膛不在这里上：人说了停，它下线再出现（没成之后、退出投屏之后常闪一下）不该又投
            // 起来——那一种只等满十分钟。
            // 膛是一把、不分车，上膛只认上次用的那一台下线：别的车机下线也上的话，刚收了场、还留在清单里的那一台
            // 会跟着被连回去。
            if manualDisconnect == nil { autoConnectArmed = true }
        }
        if !used.isEmpty { autoConnectIfAUsedCarIsListed() }
        publish()
    }

    // MARK: 自动连接：哪几台、挑哪一台

    /// 几台用过的车机此刻都够得着、都该自动连：照这个先后挑——上次用的那一台排最前；别的照最近一次投出画面的
    /// 时刻，近的在前（时刻一样的照键排，稳定）。既不是上次用的、也没投出过画面的（只给它存过热点）不在里面：
    /// 头一回用一台车机要用户点一次。
    ///
    /// **局域网上搜到的、蓝牙里听到的两路都用这一处**，挑的先后不另写一份：把够得着的那几台的键给它，照交回
    /// 来的先后一台一台看该不该连，头一台该连的就是。
    ///
    /// - Parameters:
    ///   - keys: 此刻够得着的那几台的键（`ReceiverInterfaceSize.key`；重复的只算一回）。
    ///   - lastUsed: 上次用的那一台的键，没有为 nil。
    ///   - remembered: 「用过的车机」那张表。
    static func autoConnectOrder(
        of keys: [String], lastUsed: String?, remembered: [RememberedCar]
    ) -> [String] {
        var usedAt: [String: Date] = [:]
        for car in remembered {
            if let at = car.lastUsedAt { usedAt[car.key] = at }
        }
        return Set(keys).filter { $0 == lastUsed || usedAt[$0] != nil }.sorted { one, other in
            if (one == lastUsed) != (other == lastUsed) { return one == lastUsed }
            let (first, second) = (usedAt[one] ?? .distantPast, usedAt[other] ?? .distantPast)
            return first != second ? first > second : one < other
        }
    }

    /// 自动连接的对象里此刻在列表里的那几行，照挑的先后（`autoConnectOrder`）：上次用的那一台，和用过的车机
    /// 那张表里投出过画面的每一台（清单不拼的协议没有那张表，就只有上次用的那一台）。正在删的不算。
    /// `only` 给了就只看那一台。
    private func usedCarsListed(only: String? = nil) -> [ReceiverRow] {
        var rows: [String: ReceiverRow] = [:]
        let last = memory.lastUsed()
        if let last, let row = state.receivers.row(matching: last) {
            rows[ReceiverInterfaceSize.key(for: row.peer)] = row
        }
        if let selected = state.selectedReceiverProtocol?.raw {
            for car in carsTable where car.sinkID == selected && car.lastUsedAt != nil {
                guard rows[car.key] == nil,
                    let row = state.receivers.rows.first(where: { car.matches($0.peer) })
                else { continue }
                rows[car.key] = row
            }
        }
        let lastKey = last.map { ReceiverInterfaceSize.key(sinkID: $0.sinkID, identity: $0.identity) }
        return Self.autoConnectOrder(of: Array(rows.keys), lastUsed: lastKey, remembered: carsTable)
            .filter { (only == nil || $0 == only) && !deletingCars.contains($0) }
            .compactMap { rows[$0] }
    }

    /// 一台车机此刻该不该自动连。
    private enum AutoConnectVerdict {
        /// 连它；`probing` 是不带凭据的试投。
        case cast(probing: Bool)
        /// 不连，记一笔为什么（`cast.auto.skipped why=`；存着「不自动连」的带是哪一种）。
        case skip(why: String, held: String? = nil)
        /// 不在这里连，也不记：有别的在管着它。
        case leave
    }

    private func autoConnectVerdict(for row: ReceiverRow) -> AutoConnectVerdict {
        let key = ReceiverInterfaceSize.key(for: row.peer)
        // 没成之后按在内存里的那一台不连。「隔一会儿自动再试」的那一轮正管着这一台的时候也不在这里连：那一轮
        // 自己掐着间隔、数着次数，这里再连一次就是多试一回（没成的那一下车机常从清单里消失又出现，正好走到
        // 这里）。那一轮管的是另一台的不拦（`start` 里那一轮让开）。
        guard autoConnectHeldOffFor?.receiver != key, !theRetryRoundIs(for: row.peer) else { return .leave }
        if !state.autoConnects(for: key) { return .skip(why: "disabled") }
        // 说得出原因按着的那一台（`AutoConnectHoldOffs`）：不连，记一笔为什么。
        if let held = holdOffs.why(for: key) { return .skip(why: "held", held: held.rawValue) }
        // 拿不出配件证书（组合根接了这件事的才问）：连了也是当场失败一遍，不连，记一笔为什么。问的是此刻的
        // ——刚导入的、手机刚解锁过的，这一下就连得上。膛不退：拿得出来之后它再报上来、或者界面说「导入了」
        // 的那一下（`accessoryIdentityChanged`），照样自动连。
        rereadAccessoryIdentity()
        if let identity = state.accessoryIdentity, !identity.isUsable {
            return .skip(why: identity == .missing ? "no_identity" : "identity_unreadable")
        }
        // 只自动连「现在点开始就能直接投」的：要先填 Wi‑Fi 的那种不连，记一笔为什么。上着的膛不退：用户填好
        // 之后它再出现照样自动连。
        if let why = environment.autoConnectBlocker?(row.peer, state) { return .skip(why: why) }
        // 自动连上的也可以试投（手机已在车机的网段上、名下没存着热点）；试投没等来手机的，接着经蓝牙向
        // 车机要（`probeTimedOut`）。
        switch hotspotPlan(for: row.peer) {
        case .probe: return .cast(probing: true)
        case .asUsual: return .cast(probing: false)
        case .askCar:
            // 名下没存着真的热点（密码空着存的也算）、手机又不在它的网段上：用户点的话是经蓝牙向车机要，
            // 自动连不去要（要到了就是替用户换网），也不带着空的凭据去投。照「没存热点」记一笔。
            return .skip(why: "no_wifi")
        }
    }

    /// 用过的车机里有此刻在列表里的、自动连接算数、又没有在投的也没有在收尾的：自动连。对象是**任何一台用过的
    /// （投出过画面的）、「自动连接」开着的车机**，不只是上次用的那一台；几台都该连时照 `autoConnectOrder` 挑
    /// ——上次用的优先，再是最近用过的；排在前面的那一台此刻连不得（开关关着、按着、要先填 Wi‑Fi……）就看
    /// 下一台。没有一台连得的，记一笔排在最前面那一台为什么没连（同一个原因只记一次，到上次用的那一台下线、
    /// 或者开始了一次投屏为止）。`only` 给了就只看那一台（它的「自动连接」刚拨开）。
    ///
    /// 正等着另一台重新出现的时候（`castWhenListed`：用户刚给那一台改好 Wi‑Fi、点了保存接着重试）不自动连：
    /// 用户明说了要投的是那一台，别的车机碰巧这时候出现，不能把这一下抢走、还顺手把那一头的等待作废。
    /// 等到了点（不再自动投那一台）之后照旧。
    private func autoConnectIfAUsedCarIsListed(only: String? = nil) {
        let rows = usedCarsListed(only: only)
        guard !rows.isEmpty else { return }
        // 人工断开过、还按着：不连，记一笔为什么、是哪一种断开。
        if let stopped = manualDisconnect, active == nil, teardown == nil {
            if autoConnectSkipNoted != "stopped" {
                autoConnectSkipNoted = "stopped"
                environment.runtime.note(
                    "cast.auto.skipped", ["why": "stopped", "after": stopped.kind.rawValue])
            }
            return
        }
        guard autoConnectArmed, active == nil, teardown == nil, awaiting == nil else { return }
        var skipped: (why: String, held: String?)?
        for row in rows {
            switch autoConnectVerdict(for: row) {
            case .cast(let probing):
                start(row.peer, automatic: true, probing: probing)
                return
            case .skip(let why, let held):
                if skipped == nil { skipped = (why, held) }
            case .leave:
                continue
            }
        }
        guard let skipped, autoConnectSkipNoted != skipped.why else { return }
        autoConnectSkipNoted = skipped.why
        if let held = skipped.held {
            environment.runtime.note("cast.auto.skipped", ["why": skipped.why, "held": held])
        } else {
            environment.runtime.note("cast.auto.skipped", ["why": skipped.why])
        }
    }

    private func discoveryEnded(for sink: SinkID, error: (any Error)?, round: Int) {
        guard round == discoveryRound, !(error is CancellationError) else { return }
        state.receivers.discoveryEnded(for: sink, error: error)
        publish()
    }

    // MARK: 等一台不在列表里的接收端重新出现

    /// 投这一台——它此刻在列表里就当场投（和 `cast(to:)` 一样）；不在，就记着它，等它重新出现在列表里自动
    /// 开投，最多等 `receiverReappearLimit`（60 秒）。
    ///
    /// 给谁用：失败之后改好了 Wi‑Fi 名称和密码、点保存接着重试的那一下。填错
    /// Wi‑Fi 的那一次把手机踢下了车机的网络，车机跟着从列表里没了；手机自己连回去往往要二十来秒
    /// （Wi‑Fi 恢复后再过一两秒车机才会重新出现在列表里）。这时候「重试」没有
    /// 目标可投——原来是什么都不做，用户以为点了没反应。
    ///
    /// - 认「同一台」按身份（地址变了也认）；没有身份的按原来那一行。
    /// - 等的时候上一次的结局（`lastEnding`）不动；快照里 `awaitedReceiver` 是这一台、`.waiting`。
    /// - 等到了：`awaitedReceiver` 清掉，开投，记录里是 `by=user`（是用户点的那一下的后续）。
    /// - 到点没等到：`awaitedReceiver` 变成 `.timedOut` 留着，之后它再出现**不自动投**，只把这一项清掉
    ///   （这时列表里那一行可以点了）。上次用的接收端「出现就自动连」的规矩是另一回事，不受这里影响。
    /// - 等的中途开始了任何一次投屏、用户点了停止、又调了一次本方法：原来等着的作废。退到后台不作废
    ///   （去系统设置里连 Wi‑Fi 再回来的那种）：回来时没到点照样等，到了点就是到点。
    /// - 没在找接收端的话顺手开始找。
    ///
    /// 记录 `cast.await`：`status=waiting`、`status=appeared waitedMs=`、`status=timed_out`、
    /// `status=cancelled`。
    public func castWhenListed(_ peer: DiscoveredPeer) async {
        guard peer.sinkID == state.selectedReceiverProtocol else { return }
        if let listed = state.receivers.current(of: peer) {
            await begin(listed)
            return
        }
        theUserTookOver()
        stopAwaiting(noting: "cancelled")
        awaitRounds += 1
        let round = awaitRounds
        let timer = environment.runtime.clock.schedule(after: Self.receiverReappearLimit) { [weak self] in
            Task { await self?.awaitedReceiverDidNotAppear(round) }
        }
        awaiting = (environment.runtime.clock.now(), timer, round)
        state.awaitedReceiver = AwaitedReceiver(peer: peer, state: .waiting)
        environment.runtime.note("cast.await", ["status": "waiting"])
        // 没在找的话它永远不会出现：开始找（`startDiscovery` 自己会发布快照）。
        if discoveryIsRunningFine { publish() } else { startDiscovery() }
    }

    /// 不等了：`castWhenListed` 记着的那一台（正等着的、等到了点的）清掉。没有在等的时候什么都不做。
    ///
    /// 正等着的时候点的这一下（界面上的「取消」）是人工断开：用户说了不投了，之后十分钟之内不自动连——不然
    /// 上次用的那一台一回来又照「出现就自动连」投起来（见 `manualDisconnect`）。等到了点、留在快照里的那一项
    /// 只是拿掉，不算。
    public func stopWaitingForReceiver() {
        guard state.awaitedReceiver != nil else { return }
        if awaiting != nil { disconnectedByHand(.cancel) }
        stopAwaiting(noting: "cancelled")
        publish()
    }

    /// 把等着的那一台清掉（不发布快照）。正等着的才记一笔；等到了点留在快照里的那一种只是拿掉。
    private func stopAwaiting(noting status: String?) {
        if let waiting = awaiting {
            waiting.timer.cancel()
            awaiting = nil
            if let status { environment.runtime.note("cast.await", ["status": status]) }
        }
        state.awaitedReceiver = nil
    }

    private func awaitedReceiverDidNotAppear(_ round: Int) {
        guard let waiting = awaiting, waiting.round == round, let awaited = state.awaitedReceiver else {
            return
        }
        awaiting = nil
        state.awaitedReceiver = AwaitedReceiver(peer: awaited.peer, state: .timedOut)
        environment.runtime.note("cast.await", ["status": "timed_out"])
        publish()
    }

    /// 等着的那一台是不是已经等过了点（定时器的那一下没轮到）：过了就按到点算，发布快照。
    private func timeOutTheWaitIfOverdue() {
        guard let waiting = awaiting, let awaited = state.awaitedReceiver else { return }
        let waited = environment.runtime.clock.now().nanos &- waiting.since.nanos
        guard waited >= Self.receiverReappearLimit.nanos else { return }
        waiting.timer.cancel()
        awaiting = nil
        state.awaitedReceiver = AwaitedReceiver(peer: awaited.peer, state: .timedOut)
        environment.runtime.note("cast.await", ["status": "timed_out"])
        publish()
    }

    /// 列表刚变过：等着的那一台在不在里面了。不发布快照（调用方随后会发布）。
    private func awaitedReceiverMayHaveAppeared() {
        guard let awaited = state.awaitedReceiver, let listed = state.receivers.current(of: awaited.peer)
        else {
            return
        }
        guard let waiting = awaiting else {
            // 到点之后才出现的：不自动投，列表里那一行现在可以点了。
            state.awaitedReceiver = nil
            return
        }
        let waited = environment.runtime.clock.now().nanos &- waiting.since.nanos
        // 到了点、定时器的那一下还没轮到（App 被挂起过，回来时两件事一起到）：按到点算，不自动投。
        guard waited < Self.receiverReappearLimit.nanos else {
            waiting.timer.cancel()
            awaiting = nil
            state.awaitedReceiver = nil
            environment.runtime.note("cast.await", ["status": "timed_out"])
            return
        }
        waiting.timer.cancel()
        awaiting = nil
        state.awaitedReceiver = nil
        environment.runtime.note("cast.await", ["status": "appeared", "waitedMs": "\(waited / 1_000_000)"])
        if active == nil, teardown == nil, queued == nil {
            start(listed)
        } else if let mine = claim(listed) {
            // 少见：这当口正有一次投屏在投、或者收尾在途。照用户点它那样排队，等收尾完了再开始——占位在这里
            // 当场做（见 `claim`），要等的那一半另起任务去办。
            Task { [weak self] in await self?.carryOut(mine, listed) }
        }
    }

    // MARK: 蓝牙上听到的车机一键开投（默认关）

    /// 请系统连上车机的 Wi‑Fi 最多等这么久（内容源先起来、带着名称密码请手机来连的那一段）。和平常等网络
    /// 一样长（`SessionCoordinator.startLinkLimit`）：原来是 15 秒，撑着它的真机数只有一个——5.55 秒，而且是
    /// 手机记过、一直在广播的网；车机的热点是刚被请开的，起来要多久实车没量过。等短了用户白跑一趟，等长了
    /// 只是连不上时多等几秒。等了多久记在 `ble.cast.stage stage=wifi_joined afterMs=`。
    static let bluetoothJoinLimit: TimeSpan = .seconds(30)
    /// 连上车机的 Wi‑Fi 之后，在网络上找到它最多等这么久。手机本来就在车机网上时实车量到 0.2 秒（5 次）；
    /// 热点刚开、车机的广播刚在新网卡上起来的那一种没量过，所以从 10 秒放到 20 秒（同上）。
    static let bluetoothLocateLimit: TimeSpan = .seconds(20)
    /// 手机连上了车机的网、服务浏览却这么久还没报出车机：对它多半在的那几个地址试连一遍
    /// （`probeWhereTheCarShouldBe`）。平常浏览几百毫秒就报；车机一头的宣告有时没绑到热点那块网卡上（它等邀请
    /// 的那个口照样开着），那时等满 `bluetoothLocateLimit` 也等不来。
    static let bluetoothProbeAfter: TimeSpan = .seconds(3)
    /// 那一遍一个都没连上、车机还没找到：从头一遍算起每隔这么久再试一遍，到 `bluetoothLocateLimit` 为止——连上网
    /// 之后第 3、7、11、15、19 秒，至多 5 遍。手机刚连上网、车机那个口刚起来的头几秒正是一下连不上的时候；只试
    /// 一遍的话，那一下落空就干等到点。
    static let bluetoothProbeEvery: TimeSpan = .seconds(4)
    /// 正在网络上找蓝牙听到的那台车机的那一次等待。只在控制器里碰。
    private final class LocateWait {
        /// 是第几次投屏在找。
        let number: Int
        /// 不用再等了：找到了、到点了、这一次投屏没了。来问的那个任务被取消时，等的那一头自己也会醒
        /// （`OneShotSignal.wait()` 认取消）。
        let over = OneShotSignal()
        /// 到点的闹钟。
        var timer: (any CancelToken)?
        /// 找到的那一台；`over` 发出时已经填好，没找到的是 nil。
        var peer: DiscoveredPeer?
        /// 浏览迟迟不报时起试连的那只闹钟（最近挂的那一只）、去试连的那个任务（最近起的那一遍）：不找了的那一下
        /// 一起收掉。一遍收了场才挂下一只闹钟，所以没响的闹钟、没收场的那一遍，同一时刻至多有其中一样。
        var probeTimer: (any CancelToken)?
        var probe: Task<Void, Never>?
        /// 试连起过几遍。
        var probes = 0

        init(number: Int) { self.number = number }
    }
    private var locating: LocateWait?
    /// 蓝牙一键开投还在等手机连上车机的 Wi‑Fi 的那一段：是第几次投屏；开始的那一刻这一种协议的列表里已经有
    /// 的那几台（它们不算「新出现的」，见 `theCarMayAlreadyBeOnThePresentNetwork`）。网络等到了、这一次投屏
    /// 换了下一次，就不再管它。
    private var joiningCarWiFi: (number: Int, listedAtStart: Set<String>)?

    /// 蓝牙上听到了一台车机，而且在蓝牙里拿到了它热点的名称和密码：直接开投。手机此刻不在车机的网络上
    /// （只有蜂窝，或者连着别的 Wi‑Fi）也行——
    ///
    /// 1. 拿一台**暂定的**接收端开始这一次投屏（`origin == .bluetooth`，名字是蓝牙里听到的，没有地址）。从这
    ///    一刻起就是一次平常的投屏：快照里有它、能点停止、保活开着。
    /// 2. 内容源先起（`EarlySource`，按猜的格式），带着这一组 Wi‑Fi 请手机来连（`SourceRequest.wifiForThisCast`、
    ///    `joinsWiFiFirst`）——系统这才去连车机的 Wi‑Fi。判通断的那一头只认**新连上的**网络
    ///    （`castAwaitsNewNetwork()`）；`bluetoothJoinLimit` 之内没连上，以「手机没有可用的网络」结束。
    ///    手机本来就在车机的热点上时等不来「新的」，另有两样算数：内容源说手机的控制口连进来了
    ///    （`thePhoneHasJoinedTheCarWiFi`）；这一种协议的列表里新出现了一台、和手机此刻的某块网卡同网段
    ///    （`theCarMayAlreadyBeOnThePresentNetwork`）。
    /// 3. 网络来了，重新开始找接收端，这一种协议里**头一台出现的**就是它（手机刚连上的是车机自己的热点）；
    ///    `bluetoothLocateLimit` 之内没找到，以「连不上车机」结束。找到了：这一次投屏的接收端换成它，照常连、
    ///    先起的内容源接上；这一组 Wi‑Fi 在找到它的这一下就记到它名下（`CastEnvironment.carWiFi`），不等出画面。
    /// 4. 出了画面：「上次用的」、画面格式记在那台车机名下；没经过找车机那一步的，这一组 Wi‑Fi 到这里才记。
    ///    手机一直没连上那个网络、没找到车机的不记；暂定的那一台名下什么都不记。
    ///
    /// 默认不算数（`CastEnvironment.allowsBluetoothCast`，App 的组合根打开）。真机上验到的：同一部手机、同一台
    /// 车机，经蓝牙要到过 3 回热点，其中 2 回接着投出了画面、1 回连上热点后在网络上没找到车机；次数还少，
    /// 说不上稳定。
    /// 记录 `ble.cast.stage`：`stage=joining_wifi joinLimitMs= locateLimitMs=`（带着这一版的两个时限：这两个数
    /// 实车回来多半还要调，读记录的人不用去猜是哪一版）、`stage=phone_connected afterMs=` /
    /// `stage=already_on_car_wifi afterMs=`（网络不是等来的那两种，各记各的）、`stage=wifi_joined afterMs=`、
    /// `stage=car_located afterMs=`、
    /// `stage=fallback reason=car_not_found afterMs=`；`ble.cast.saved ok=0|1`。都不带名称、密码、是哪一台。
    ///
    /// - Returns: 这一次投屏开始了没有（`.taken`）。没开始的五种各记一笔 `stage=not_taken reason=`：`off`（没
    ///   打开）、`other_protocol`（用户此刻选的投屏协议不是这一种）、`already_casting`（已经有一次投屏了，见下）、
    ///   `superseded`（等上一次投屏收干净的工夫，用户又点了别的）、`called_off`（这一回是控制器自己去要、又被它
    ///   自己叫停的）。叫的那一头（`BluetoothCarConnector`）拿它知道
    ///   该不该说「交出去了」；`already_casting` 那一种答的是 `.alreadyCasting`，那一头不说「没成」。
    ///
    /// 已经有一次投屏了（在投的、正在连的、排着队的）就不接：首页那一行是清单空着、没在投的时候才有的，用户点
    /// 它到这里拿到热点隔着蓝牙里的几秒——这几秒里车机在网络上露了面、上次用的那一台自动连上了（或者用户点了
    /// 清单里的那一行），他要的投屏已经在投。接下来的话是把刚开始的那一次停掉，拿一台暂定的接收端从头再来。
    /// （上一次投屏刚停、还在收尾的不算「有一次投屏」：照旧等它收干净再开始。）
    @discardableResult
    public func castToCarHeardOverBluetooth(named name: String, wifi: CarWiFiCredentials, via sink: SinkID)
        async -> BluetoothCarCastAnswer
    {
        // 这一回是控制器自己去要、又被它自己叫停的（那一台的「自动连接」关了），蓝牙那一头正交给投屏、没收
        // 回来：不接。接了的话那一头随后把它停掉，记成一次人工断开。
        if automaticAskCalledOff != nil {
            automaticAskCalledOff = nil
            bluetoothAskIsFor = nil
            return bluetoothCastNotTaken("called_off")
        }
        // 这一回是「带着存着的去连之前先取一遍」取来的，可车机给的那一组没有密码：名下那一份带着密码，库里不拿
        // 空的盖它（`saveBluetoothWiFi`），这一次去连也用存着的那一份——拿空密码去连系统当场不认。
        if wifi.password.isEmpty, let pending = fetchingFirst {
            fetchingFirst = nil
            environment.runtime.note("cast.join", ["state": "saved", "after": "bluetooth_no_password"])
            bluetoothAskIsFor = nil
            return await castJoining(
                pending.saved, named: name, via: sink, savingIt: false, carWasHeard: true,
                for: pending.carID)
        }
        // 这一回是替清单里哪一台要的：控制器自己起的每一回都记着（`bluetoothAskIsFor`——点表里一台、试投到点转
        // 去蓝牙、自己接着办、蓝牙里听到自己去），带着存着的去连之前先取的那一回也知道。要来的热点和这一次投屏
        // 就算在它名下，不落到上次用的那一台。界面自己叫连接器要来的（蓝牙里听到、认不出是哪一台的那一组）不知道。
        var carID = fetchingFirst?.carID ?? bluetoothAskIsFor
        bluetoothAskIsFor = nil
        if carID == nil, automaticAsk != nil {
            let last = state.lastReceiver.map {
                ReceiverInterfaceSize.key(sinkID: $0.sinkID, identity: $0.identity)
            }
            carID = automaticAskIsFor ?? last
        }
        return await castJoining(
            wifi, named: name, via: sink, savingIt: true, carWasHeard: true, for: carID)
    }

    /// - Parameter savingIt: 这一组要不要记到找到的那台车机名下。蓝牙里车机刚给的要记；库里取出来的那一组
    ///   （`castToLastReceiverJoiningItsHotspot`）本来就存着，不再存一遍（`ble.cast.saved` 那一笔只说蓝牙拿来的）。
    /// - Parameter carWasHeard: 起这一次的时候蓝牙里听没听到车机（听得到、向它要过热点——要没要到都算）。记到
    ///   这一次投屏上，收场时拿它看「车机这一回露没露面」（`whereTheCarWas`）：投着的时候不听蓝牙，蓝牙那一头
    ///   在开投的那一声里就把「听得到」清了，等到收场再问是问不到的。
    private func castJoining(
        _ wifi: CarWiFiCredentials, named name: String, via sink: SinkID, savingIt: Bool, carWasHeard: Bool,
        for carID: String? = nil, typed: Bool = false
    ) async -> BluetoothCarCastAnswer {
        guard environment.allowsBluetoothCast else { return bluetoothCastNotTaken("off") }
        guard sink == state.selectedReceiverProtocol else { return bluetoothCastNotTaken("other_protocol") }
        guard state.session == nil else {
            _ = bluetoothCastNotTaken("already_casting")
            return .alreadyCasting
        }
        let peer = DiscoveredPeer(id: "bluetooth", name: name, sinkID: sink, origin: .bluetooth)
        stopAwaiting(noting: "cancelled")
        intent += 1
        let mine = intent
        queued = peer
        let route: CarRoute = savingIt && !typed ? .hotspotFromBluetooth : .savedHotspot
        pendingJoin = (peer, carID, route)
        await quiesce(mine)
        guard mine == intent else {
            if pendingJoin?.peer == peer { pendingJoin = nil }
            return bluetoothCastNotTaken("superseded")
        }
        queued = nil
        state.session = nil
        // 蓝牙那一头是控制器自己去叫的（自动连上的那一次没投成，换到蓝牙），用户这期间没动过手：这一次照
        // 自动的算（记录里 `by=auto`，按着的那一台不因为它放开）。库里取出来的那一组是用户点的那条路。
        let automatic = savingIt && !typed && automaticAsk != nil
        beginJoining(
            peer, wifi, savingIt: savingIt, carWasHeard: carWasHeard, for: carID, automatic: automatic,
            becauseHeard: automatic && automaticAskIsFor != nil, typed: typed)
        pendingJoin = nil
        publish()
        return .taken
    }

    /// 带着热点去连的那一次起头：`castJoining` 等完上一次收尾之后的那一半。自动再试带着同一组再走一遍时也从
    /// 这里起（`retryNow`：那时没有在投的、没有在收尾的，用不着等）。
    ///
    /// - Parameter typed: 这一组是用户刚手填的（「添加车机」）：照 `savingIt` 记到找到的那台车机名下，可不算车机
    ///   在蓝牙里给的——那一行说的是「带着一份热点去连」（`CarRoute.savedHotspot`）。
    private func beginJoining(
        _ peer: DiscoveredPeer, _ wifi: CarWiFiCredentials, savingIt: Bool, carWasHeard: Bool,
        for carID: String?, automatic: Bool, becauseHeard: Bool, typed: Bool = false
    ) {
        environment.runtime.note(
            "ble.cast.stage",
            [
                "stage": "joining_wifi",
                "joinLimitMs": "\(Self.bluetoothJoinLimit.nanos / 1_000_000)",
                "locateLimitMs": "\(Self.bluetoothLocateLimit.nanos / 1_000_000)",
            ])
        start(peer, automatic: automatic, joining: wifi, becauseHeard: becauseHeard)
        if !savingIt { active?.wifiToSave = nil }
        active?.hotspotCameOverBluetooth = savingIt && !typed
        active?.hotspotWasTyped = typed
        active?.carWasHeardOverBluetooth = carWasHeard
        active?.route = savingIt && !typed ? .hotspotFromBluetooth : .savedHotspot
        active?.carID = carID
        active?.joinedWith = wifi
    }

    /// 首页「连接车机热点并投屏」：上次用的那一台不在列表里、手机也不在它的网络上。App 能替用户做的那一条路：
    ///
    /// - 已经有一次投屏了（正连着、投着、排着队）：不接，哪怕它就在列表里。
    /// - 它此刻其实在列表里（界面慢了一拍）：照点它那一行办。
    /// - 它名下存着真的热点名称和密码，**蓝牙里此刻听得到车机**（`HotspotFlow.carIsHeard`）：先经蓝牙向车机取
    ///   一遍（`HotspotFlow.askCarAndWait`）——车机那一头的热点可能改过，每次都取。取到了那一头照蓝牙那条路自己
    ///   开投，在网络上找到车机时盖掉存着的那一份；没取到（没连上、超时……）退回用存着的那一份去连。等那一头
    ///   收场的是另起的任务：这个入口叫完就回来，「停止」不排在它后面。
    /// - 存着、蓝牙里听不到（蓝牙关着、车机没在广播、App 刚打开还没听到、组合根没接）或者 App 在后台：带着存着
    ///   的那一份请系统去连车机的热点，连上了再在网络上找车机——和蓝牙里拿到热点之后是同一条路
    ///   （`castToCarHeardOverBluetooth`：暂定的那一台、`bluetoothJoinLimit`、`bluetoothLocateLimit`），只是这一组
    ///   是库里的，出了画面不再往库里存一遍。发给系统的是存着的真名称和真密码。
    /// - 没存着（密码空着存的、读不出来的也算），**手机此刻就在它上次出画面的那个网段上**（多半正连着它的热点，
    ///   它只是没在网络上报到）：照记着的端点直接连它，和点清单里它那一行是同一条路——不带凭据试着请手机来连
    ///   一次，3 秒里手机没来再经蓝牙向车机要（`carryOut`、`probeTimedOut`）。够得着它用不着热点，也用不着蓝牙。
    ///   那个端点上的口连不上的，照平常以「无法访问车机」收场。握手里它报的编号这里不核：记着的端点上换了
    ///   另一台车机的，这一次照记着的那一台记。
    /// - 没存着、手机不在它的网段上：经蓝牙向车机要（`HotspotFlow.askCar`；要到了那一头自己开投）。
    ///
    /// 只有用户点了才到这里：自动连接不替用户换网，也不碰车机的蓝牙。
    ///
    /// 记录 `cast.join`：`state=listed`、`state=saved`（听到了没取到才退回来的带 `after=bluetooth_<没取到的原因>`）、
    /// `state=direct`（没存着、手机在它的网段上，照记着的端点直接连）、
    /// `state=ask_car`（名下存着、取不到就用它的带 `then=saved`）；没办的 `state=not_taken reason=`——`off`（组合根
    /// 没打开）、`no_car`（没有上次用的）、`other_protocol`（它不是此刻选的那一种协议）、`already_casting`、`no_way`
    /// （没存着、也没接蓝牙）、`background`（没存着、App 已经退到后台：不在后台起蓝牙）、`superseded`（等上一次
    /// 收尾的工夫里用户又点了别的）。都不带名称、密码、是哪一台。
    public func castToLastReceiverJoiningItsHotspot() async {
        await castJoiningTheHotspot(of: memory.lastUsed(), endpoint: state.lastReceiverEndpoint)
    }

    /// 「添加车机」：用户手填了一台车机热点的名称和密码——这台车机还没用过，蓝牙里也没要到。带着这一组请手机
    /// 去连那个热点、在那张网上找车机（它的宣告 3 秒没到就试连）、找到就投。走的就是带着热点去连的那条路
    /// （`castJoining`），只是这一组还没有主：在网络上找到车机的那一下记到它名下（和蓝牙里给的那一种一样），
    /// 出了画面它进「用过的车机」。清单里这一次投屏先占着暂定的那一行（名字是 `name`），找到车机之后是它自己
    /// 那一行。没找到的照平常收场、自己再试时带着同一组再走一遍；始终没找到的什么都不存。
    ///
    /// 记录 `cast.join state=new_car`；没办的 `state=not_taken reason=`——`off`（组合根没打开）、
    /// `other_protocol`（此刻选的协议没有车机清单）、`no_hotspot`（名称空着、密码空着）、`already_casting`。
    /// 都不带名称、密码。
    ///
    /// - Returns: 这一次投屏开始了没有（`.taken`）；已经有一次投屏了是 `.alreadyCasting`。
    @discardableResult
    public func castToANewCar(named name: String, joining wifi: CarWiFiCredentials) async
        -> BluetoothCarCastAnswer
    {
        let notTaken = { [runtime = environment.runtime] (reason: String) -> BluetoothCarCastAnswer in
            runtime.note("cast.join", ["state": "not_taken", "reason": reason])
            return .notTaken
        }
        guard environment.allowsBluetoothCast else { return notTaken("off") }
        guard let sink = state.selectedReceiverProtocol, environment.carListProtocols.contains(sink) else {
            return notTaken("other_protocol")
        }
        guard !wifi.networkName.isEmpty, wifi.countsAsOnRecord else { return notTaken("no_hotspot") }
        guard state.session == nil else {
            _ = notTaken("already_casting")
            return .alreadyCasting
        }
        // 用户点的，和点清单里一行同一套：正「扫描整个网段」的停掉，控制器自己起的那几样（自己再试、自己向
        // 车机要）到此不算数。
        stopScanning(why: "cast")
        autoConnectHeldOffFor = nil
        theUserTookOver()
        environment.runtime.note("cast.join", ["state": "new_car"])
        return await castJoining(
            wifi, named: name, via: sink, savingIt: true, carWasHeard: false, typed: true)
    }

    /// 首页那张清单里的一台（`CarEntry.id`）：开始投它。走哪条路照它此刻的情形挑——
    /// - 网络上搜到着：直接投那一行（和 `cast(to:)` 一样）。
    /// - 没搜到、是用过的：带着它名下存着的热点去连，和 `castToLastReceiverJoiningItsHotspot()` 是同一条路
    ///   （蓝牙里听得到先取一遍；没存着、手机就在它的网段上的照记着的端点直接连；没存着、手机不在它的网段上
    ///   的只经蓝牙要），只是不限于上次用的那一台。经蓝牙要的那一下点名连它（蓝牙那一头在它名下记着记号的，
    ///   `askCar(named:)`）：旁边另有一台车机在广播，也不会取回那一台的热点。它名下还没记着记号的（没经蓝牙
    ///   连成过）点不了名，照老样子听到像车机的就连。
    /// - 清单里没有这一项、它正在删、它既没搜到也不是用过的：不办，记 `cast.join state=not_taken reason=no_car`。
    /// - 它名下挂着的那一行是试连到的（没有身份）、手机已经不在那一行的网上：照没搜到的那一种办。
    /// - 没记过的那一项、说的是经蓝牙要到热点去连而没成的那一次：再经蓝牙向车机要一遍，不点名
    ///   （`askAnyCarOverBluetoothForTheUser`）。「添加车机」留下的那一项不在这里（再来一遍从表单进）。
    public func cast(toCar id: String) async {
        refreshCarList()
        let car = state.cars.first { $0.id == id && !$0.isBeingDeleted }
        let known = car == nil ? nil : carsTable.first { $0.key == id }
        if let row = car?.receiver {
            // 挂在这台用过的车机名下的那一行没有身份（连上它的网之后试连到的），而手机已经不在那一行的网上
            // （刚离开、那张网还没算断的那两三秒）：那一行够不着了，照它没身份的样子去办认不出是哪一台——名下
            // 存着的热点用不上、经蓝牙去要也点不了名。照「它没在网络上」办（下面那条路认的是这台车机自己）。
            // 点的这一下把本机地址重读一遍。
            var outOfReach = false
            if row.peer.identity == nil, known != nil {
                localAddressesAre(environment.localAddresses?.currentAddresses() ?? state.localAddresses)
                outOfReach = !Self.phoneIsOnNetwork(of: row.peer, among: state.localAddresses)
            }
            if !outOfReach { return await cast(to: row) }
        }
        // 没记过的那一项、说的是经蓝牙要到热点去连而没成的那一次（没在网络上认出车机，占着暂定的那一行）：不知道
        // 是哪一台——再经蓝牙向车机要一遍。
        if let car, known == nil, car.receiver == nil, case .ended(let ending) = car.activity,
            case .cast = ending.cause, ending.route == .hotspotFromBluetooth
        {
            return await askAnyCarOverBluetoothForTheUser()
        }
        await castJoiningTheHotspot(
            of: known.map { RememberedReceiver(sinkID: $0.sinkID, identity: $0.identity, name: $0.name) },
            endpoint: known?.endpoint)
    }

    /// 用户要再经蓝牙向车机要一遍热点，不知道是哪一台（清单里没记过的那一项的「重试」）：不点名，蓝牙里此刻
    /// 没听到车机也去——通道自己先听一段，听到像车机的才连，听不到以「未通过蓝牙发现车机」收场。用户点的，和点
    /// 清单里那一行同一套：原来等着的不等了、正扫描的停掉、上一次的收尾等它做完，这当口又点了别的就不办；
    /// 控制器自己接着办的那一段到此为止。记录 `cast.join state=ask_car`；没办的 `state=not_taken reason=`。
    private func askAnyCarOverBluetoothForTheUser() async {
        let notTaken = { [runtime = environment.runtime] (reason: String) in
            runtime.note("cast.join", ["state": "not_taken", "reason": reason])
        }
        guard environment.allowsBluetoothCast else { return notTaken("off") }
        guard state.session == nil else { return notTaken("already_casting") }
        guard environment.hotspotFlow?.askCar != nil else { return notTaken("no_way") }
        // 退到后台了的不找蓝牙（理由同 `carryOut`）。
        guard !inBackground else { return notTaken("background") }
        stopAwaiting(noting: "cancelled")
        stopScanning(why: "cast")
        intent += 1
        let mine = intent
        await quiesce(mine)
        guard mine == intent else { return notTaken("superseded") }
        autoConnectHeldOffFor = nil
        theUserTookOver()
        environment.runtime.note("cast.join", ["state": "ask_car"])
        publish()
        await askCar(named: nil)?()
    }

    /// 带着这台用过的车机名下存着的热点去连（规矩见 `castToLastReceiverJoiningItsHotspot()`，两个入口都走这里）。
    /// `car` 为 nil 是没有这一台；`endpoint` 是它上次出画面时的端点，没记着为 nil。
    private func castJoiningTheHotspot(of car: RememberedReceiver?, endpoint: String?) async {
        let notTaken = { [runtime = environment.runtime] (reason: String) in
            runtime.note("cast.join", ["state": "not_taken", "reason": reason])
        }
        guard environment.allowsBluetoothCast else { return notTaken("off") }
        guard let last = car else { return notTaken("no_car") }
        let lastKey = ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity)
        guard !deletingCars.contains(lastKey) else { return }
        let sink = SinkID(last.sinkID)
        guard sink == state.selectedReceiverProtocol else { return notTaken("other_protocol") }
        // 排在「它其实在列表里」前面：这个按钮正是在等车机露面的那几秒摆着的，车机一露面自动连就起来了，界面
        // 还没换过来手指已经落下——照点一行办会把刚开始的那一次停掉重来，车机一秒里收两次邀请
        // （实跑见过）。
        guard state.session == nil else { return notTaken("already_casting") }
        if let listed = state.receivers.row(matching: last) {
            environment.runtime.note("cast.join", ["state": "listed"])
            await begin(listed.peer)
            return
        }
        let peer = DiscoveredPeer(
            id: endpoint ?? "", name: last.name, sinkID: sink, identity: last.identity)
        let saved = environment.hotspotFlow?.savedHotspot(peer)
        // 名下没存着热点，可手机此刻就在它上次出画面的那个网段上（多半正连着它的热点，它只是没在网络上报到）：
        // 够得着它用不着热点——照记着的端点直接连，和点清单里它那一行是同一条路（`carryOut`：不带凭据试着请
        // 手机来连一次，3 秒里手机没来再经蓝牙向车机要）。原先这里只会经蓝牙要，蓝牙里听不到就没有路，而手机
        // 明明在它的网上。点的这一下把本机地址重读一遍：界面上那一句是照上一份地址说的。
        if saved == nil, let endpoint, !endpoint.isEmpty {
            localAddressesAre(environment.localAddresses?.currentAddresses() ?? state.localAddresses)
            if Self.phoneIsOnNetwork(ofEndpoint: endpoint, among: state.localAddresses) {
                environment.runtime.note("cast.join", ["state": "direct"])
                await begin(peer)
                return
            }
        }
        // 存着也先问蓝牙：此刻听得到车机、App 在前台、组合根接了「等它收了场才回来」的那个口子。
        let heard = !inBackground && environment.hotspotFlow?.carIsHeard?() == true
        let asksFirst = heard ? askCarAndWait(named: lastKey, mayStandIn: true) : nil
        if let saved, asksFirst == nil {
            environment.runtime.note("cast.join", ["state": "saved"])
            // 听得到却不先问的（在后台、没接等收场的那个口子）：听到了这件事照样记到这一次上。
            let around = environment.hotspotFlow?.carIsHeard?() == true
            _ = await castJoining(
                saved, named: last.name, via: sink, savingIt: false, carWasHeard: around, for: lastKey)
            return
        }
        guard saved != nil || environment.hotspotFlow?.askCar != nil else { return notTaken("no_way") }
        // 退到后台了的不找蓝牙（理由同 `carryOut`）。
        guard !inBackground else { return notTaken("background") }
        // 用户点的，和点清单里那一行同一套：原来等着的那一台不等了，上一次的收尾等它做完，这当口又点了别的
        // 就不办；这一台按着「不自动连」的放开。正在「扫描整个网段」的也停：向车机要热点的这几秒不该还在逐个地址探。
        stopAwaiting(noting: "cancelled")
        stopScanning(why: "cast")
        intent += 1
        let mine = intent
        await quiesce(mine)
        guard mine == intent else { return notTaken("superseded") }
        autoConnectHeldOffFor = nil
        releaseHold(on: ReceiverInterfaceSize.key(for: peer), by: "user")
        theUserTookOver()
        guard let saved, let asksFirst else {
            environment.runtime.note("cast.join", ["state": "ask_car"])
            publish()
            await askCar(named: lastKey)?()
            return
        }
        environment.runtime.note("cast.join", ["state": "ask_car", "then": "saved"])
        publish()
        fetchingFirst = (mine, saved, lastKey)
        let name = last.name
        // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 等的是蓝牙那一头这一回收场，这时还没有
        // 哪一次投屏，所以不看取消——要叫停走的是 `HotspotFlow.stopAsking`，那一头收了场这里就回来；② 句柄不留：
        // 那一头每一步都有时限，总会回来；③ 回到控制器先对号——用户这期间又动过手的、那一头已经带着热点回来
        // 开投了的，都不算。
        Task { [weak self] in
            let outcome = await asksFirst()
            await self?.theAskBeforeJoiningEnded(mine, outcome, named: name, via: sink)
        }
    }

    /// 带着存着的热点去连之前先经蓝牙向车机取的那一回收场了。取到了：那一头已经照蓝牙那条路开投，这里没有
    /// 要做的。没取到、或者那一头被收了（App 退到后台时蓝牙那一头当场收；这时就是「没有蓝牙可用」）：退回用
    /// 存着的那一份去连——带着存着的去连不碰蓝牙，在后台也照连。用户这期间动过手的（点了停止、点了别的
    /// 一台、把这台车忘掉了）、已经有一次投屏开始了的：`fetchingFirst` 清过了，不办。
    ///
    /// 记录 `cast.join state=saved after=bluetooth_<没取到的原因>`；被收了的是 `after=bluetooth_called_off`，
    /// 带 `background=0|1`（这一句到的时候控制器知不知道 App 在后台——它知道得可能比蓝牙那一头晚）。
    private func theAskBeforeJoiningEnded(
        _ mine: Int, _ outcome: BluetoothCarAskOutcome, named name: String, via sink: SinkID
    ) async {
        guard let pending = fetchingFirst, pending.number == mine else { return }
        fetchingFirst = nil
        if case .handed = outcome { return }
        guard case .failed(let failure) = outcome else {
            environment.runtime.note(
                "cast.join",
                ["state": "saved", "after": "bluetooth_called_off", "background": inBackground ? "1" : "0"])
            _ = await castJoining(
                pending.saved, named: name, via: sink, savingIt: false, carWasHeard: true,
                for: pending.carID)
            return
        }
        environment.runtime.note("cast.join", ["state": "saved", "after": "bluetooth_\(failure.rawValue)"])
        _ = await castJoining(
            pending.saved, named: name, via: sink, savingIt: false, carWasHeard: true, for: pending.carID)
    }

    // MARK: 「扫描整个网段」

    /// 选定的那一种投屏协议的接收端种类，会应要求找一遍的话就是它（还要运行环境给了本机地址表：找到的是从
    /// 持续发现的那条流里报出来的，没有地址表那条流不带这一手）。
    private static func scanner(for sink: SinkID?, in environment: CastEnvironment) -> (any ReceiverScanning)?
    {
        guard let sink, environment.runtime.localAddresses != nil else { return nil }
        return environment.sinks.first { $0.id == sink } as? any ReceiverScanning
    }

    /// 首页「扫描整个网段」：一台接收端都没浏览到时，用户点一下，在手机所在的网段里找一遍。找哪些地址、找多久是
    /// 接收端种类的事（亿连：`EasyConnReverseSink.scanForReceivers(_:progress:)`）。找到的照常进接收端列表（来源
    /// `.probed`：认不出是哪一台，按车机存的设置对不上号）。
    ///
    /// **点一下就是整个网段**（`.wholeNetwork`，带进度、可以停）：没有先找一小圈、没找到再点一下的那一步——
    /// 多点的那一下只换来一句「没找到」。亿连那一头整个网段的那一遍本来就先试车机多半在的那几个地址，车机在
    /// 常见地址上时不会因此晚找到。
    ///
    /// **只有用户点了才找，一次只找一遍**：自动连、回前台、重新开始找都不找。
    /// 正找着又点的不另起。用户点「停止扫描」（`stopScanningForReceivers()`）、退到后台、开投了、点了停止投屏、
    /// 重新开始找（含换投屏协议），正找着的那一遍当场停（`stopScanning`）。
    ///
    /// **起了头就返回**，不等找完：界面的点按是排着队一件一件来的（`OrderedActions`），等在这里的话，找的那一段
    /// 里点的「停止扫描」「开始投屏」都得排在它后面。找完由去找的那个任务回来说（`scanEnded`）。
    ///
    /// 记录 `cast.scan`（`reach=` 是找多大的范围，从这里起的都是 `wholeNetwork`）：`state=started by=user reach=` →
    /// `state=finished reach= tried=<试了几个地址> found=<连得上几个> ms=`；
    /// 接收端种类没去找、没找完的 `state=not_scanned reach= why=notSearching|alreadyFound|busy|cancelled tried=
    /// found= ms=`；控制器停掉的 `state=stopped reach= why=user|background|cast|stop|search tried= of= found= ms=`；
    /// 没起的 `state=not_taken reason=unsupported|background|casting|scanning`。都不带地址（试了哪几个、哪几个
    /// 连得上在同一时刻接收端种类自己的记录里，亿连是 `easyconn.probe.round`）。
    public func scanForReceivers() {
        let runtime = environment.runtime
        let notTaken = { (reason: String) in
            runtime.note("cast.scan", ["state": "not_taken", "reason": reason])
        }
        guard let scanner = Self.scanner(for: state.selectedReceiverProtocol, in: environment) else {
            return notTaken("unsupported")
        }
        guard !inBackground else { return notTaken("background") }
        guard state.session == nil, active == nil else { return notTaken("casting") }
        guard scan == nil else { return notTaken("scanning") }
        // 手机换没换网络当场再看一眼：换了的话上一遍的结果不算数。
        localAddressesAre(environment.localAddresses?.currentAddresses() ?? state.localAddresses)
        let reach = ReceiverScanReach.wholeNetwork
        scanRounds += 1
        let mine = scanRounds
        let task = Task { [weak self] in
            let outcome = await scanner.scanForReceivers(reach) { [weak self] progress in
                Task { await self?.scanProgressed(mine, progress) }
            }
            await self?.scanEnded(mine, outcome)
        }
        scan = (mine, task, reach, runtime.clock.now(), ReceiverScanProgress(tried: 0, total: 0, found: 0))
        state.receiverScan = .scanning(reach, tried: 0, total: 0)
        runtime.note("cast.scan", ["state": "started", "by": "user", "reach": reach.rawValue])
        publish()
    }

    /// 首页「停止扫描」：正找着的那一遍当场停（没在找时什么都不做）。按钮回到「扫描整个网段」。
    public func stopScanningForReceivers() {
        stopScanning(why: "user")
    }

    /// 找整个网段的那一遍报来进度。迟到的（已经停了、换了一遍、比手上的数还旧）不理。
    private func scanProgressed(_ round: Int, _ progress: ReceiverScanProgress) {
        guard let scanning = scan, scanning.round == round, progress.tried >= scanning.progress.tried else {
            return
        }
        scan?.progress = progress
        state.receiverScan = .scanning(scanning.reach, tried: progress.tried, total: progress.total)
        publish()
    }

    /// 那一遍找完了（或者接收端种类那一头没去找、没找完）。这当口被停掉的（`stopScanning`）那一头已经记了、
    /// 清了，不理。
    private func scanEnded(_ round: Int, _ outcome: ReceiverScanOutcome) {
        guard let scanning = scan, scanning.round == round else { return }
        scan = nil
        let runtime = environment.runtime
        let (reach, tried, found) = (scanning.reach.rawValue, "\(outcome.tried)", "\(outcome.found)")
        let took = "\((runtime.clock.now().nanos - scanning.began.nanos) / 1_000_000)"
        if let why = outcome.notScanned {
            state.receiverScan = nil
            runtime.note(
                "cast.scan",
                [
                    "state": "not_scanned", "reach": reach, "why": why.rawValue, "tried": tried,
                    "found": found, "ms": took,
                ])
        } else {
            state.receiverScan = .finished(scanning.reach, tried: outcome.tried, found: outcome.found)
            runtime.note(
                "cast.scan",
                [
                    "state": "finished", "reach": reach, "tried": tried, "found": found, "ms": took,
                ])
        }
        publish()
    }

    /// 正「扫描整个网段」找着的那一遍停下（没在找时什么都不做）：取消去找的任务，接收端种类那一头当场停手。
    private func stopScanning(why: String) {
        guard let scanning = scan else { return }
        scan = nil
        scanning.task.cancel()
        state.receiverScan = nil
        let runtime = environment.runtime
        runtime.note(
            "cast.scan",
            [
                "state": "stopped", "why": why, "reach": scanning.reach.rawValue,
                "tried": "\(scanning.progress.tried)", "of": "\(scanning.progress.total)",
                "found": "\(scanning.progress.found)",
                "ms": "\((runtime.clock.now().nanos - scanning.began.nanos) / 1_000_000)",
            ])
        publish()
    }

    /// 本机地址表读到了新的一份。和手上的不一样就是手机换了网络：上一遍扫描是在原来那个网络里找的，
    /// 「没找到」不算数了——清掉。正找着的那一遍不在这里管
    /// （接收端种类那一头自己看得见网络变了，会停）。不推快照：叫它的那一处自己推。
    private func localAddressesAre(_ addresses: [LocalAddress]) {
        guard addresses != state.localAddresses else { return }
        let before = state.localAddresses
        state.localAddresses = addresses
        if scan == nil { state.receiverScan = nil }
        // 手机连上了一个新的网络（原来没有局域网、或者换了网段）：车机的宣告要过一两秒才到，「找满一个窗口」
        // 从这一下重新数——不然开始找的时候还没连上网、过了 8 秒才连上的，一连上就说得了「未发现」。
        if Self.joinedANewNetwork(from: before, to: addresses), !discoveryTasks.isEmpty {
            networkSearchCountsAgain()
        }
    }

    /// 新的那一组局域网地址里，有没有哪一个不在原来任何一个局域网的网段里。同一个网段里换了个地址不算。
    static func joinedANewNetwork(from before: [LocalAddress], to now: [LocalAddress]) -> Bool {
        let known = before.filter { $0.kind == .lan }
        return now.contains { address in
            address.kind == .lan
                && !known.contains {
                    $0.prefixLength == address.prefixLength && $0.subnetContains(address.address)
                }
        }
    }

    /// 蓝牙里车机说「网已经通了」、没给热点：直接在手机此刻的网络上找它、开投。
    /// 清单里这一种协议的头一台就是它；它名下存着真的热点照旧带，没存着的不带凭据试投一次——**这一次试投没等来
    /// 手机不再回头找蓝牙**（刚从蓝牙那一头来的，再去只会兜圈子），以「手机没有来连」收场，界面叫人填。清单里
    /// 没有车机：答没接（`reason=car_not_listed`）——手机其实不在车机的网上，车机那一句帮不上忙。
    @discardableResult
    public func castToCarAlreadyOnTheNetwork(via sink: SinkID) async -> BluetoothCarCastAnswer {
        // 控制器自己叫停的那一回回来开投：不接（同 `castToCarHeardOverBluetooth` 开头那一句）。
        if automaticAskCalledOff != nil {
            automaticAskCalledOff = nil
            bluetoothAskIsFor = nil
            return bluetoothCastNotTaken("called_off")
        }
        guard environment.allowsBluetoothCast else { return bluetoothCastNotTaken("off") }
        guard sink == state.selectedReceiverProtocol else { return bluetoothCastNotTaken("other_protocol") }
        guard state.session == nil else {
            _ = bluetoothCastNotTaken("already_casting")
            return .alreadyCasting
        }
        // 清单里不止一台时取替它要的那一台（`bluetoothAskIsFor`）；不知道是替谁、它不在清单里的照旧取头一台。
        let asked = bluetoothAskIsFor
        bluetoothAskIsFor = nil
        let rows = state.receivers.rows.filter { $0.peer.sinkID == sink }
        let row = rows.first { ReceiverInterfaceSize.key(for: $0.peer) == asked } ?? rows.first
        guard let peer = row?.peer else { return bluetoothCastNotTaken("car_not_listed") }
        guard let mine = claim(peer) else { return bluetoothCastNotTaken("other_protocol") }
        await quiesce(mine)
        guard mine == intent else { return bluetoothCastNotTaken("superseded") }
        queued = nil
        state.session = nil
        environment.runtime.note("ble.cast.stage", ["stage": "already_up"])
        // 蓝牙那一头是控制器自己去叫的、用户没动过手：这一次照自动的算（见 `castJoining`）。
        let automatic = automaticAsk != nil
        // 试投不试投和别处一个口径（`hotspotPlan`）：没存着、而且手机的 Wi‑Fi 确实在它的网段上才试；别的照平常投
        // （试投那一组只许在手机已在车机网段上时发）。
        if case .probe = hotspotPlan(for: peer) {
            start(peer, automatic: automatic, probing: true)
            active?.asksCarWhenTheProbeTimesOut = false
        } else {
            start(peer, automatic: automatic)
        }
        publish()
        return .taken
    }

    private func bluetoothCastNotTaken(_ reason: String) -> BluetoothCarCastAnswer {
        environment.runtime.note("ble.cast.stage", ["stage": "not_taken", "reason": reason])
        return .notTaken
    }

    /// 编排器在首连之前来问：蓝牙听到的那台车机在网络上是哪一台。这时手机已经连上了新的网络。
    ///
    /// 来问的那个任务被取消了，这一问当场放手、答「没有」：平常取消它的是收场那一步，那一步自己会来叫停
    /// （`stopLocating`）；可哪天有一条路只取消、不经过收场，这里也不白等到点——真手机上最多白等 `bluetoothLocateLimit`，钟
    /// 不走的用例里是一直等下去。不是 `private`：用例要直接来问一次、再取消。
    func locateTheCarOnItsWiFi(castNumber number: Int) async -> DiscoveredPeer? {
        guard let session = active, session.number == number else { return nil }
        // 网络等到了（新连上的，或者认出来本来就在车机的网上）：「等手机连上车机的 Wi‑Fi」那一段到此为止。
        joinWaitIsOver()
        let clock = environment.runtime.clock
        let since = clock.now()
        environment.runtime.note(
            "ble.cast.stage",
            ["stage": "wifi_joined", "afterMs": "\((since.nanos &- session.startedAt.nanos) / 1_000_000)"])
        // 重新开始找：列表清空（旧网络里的不能算），在新网络上从头找。
        startDiscovery()
        let wait = LocateWait(number: number)
        wait.timer = clock.schedule(after: Self.bluetoothLocateLimit) { [weak self] in
            Task { await self?.stopLocating(castNumber: number, with: nil) }
        }
        armTheProbe(wait, since: since)
        locating = wait
        // 重新开始找的那一下要是已经报上来了。
        theCarMayHaveBeenLocated()
        let answered = await wait.over.wait()
        // 被取消醒的（没人来叫停）：闹钟、登记自己收掉。
        if locating === wait { stopLocating(castNumber: number, with: nil) }
        let located = wait.peer
        let waited = (clock.now().nanos &- since.nanos) / 1_000_000
        if let located {
            // `by`：服务浏览报上来的，还是浏览不出声、试连到的（`probeWhereTheCarShouldBe`；那一台没有身份）。
            environment.runtime.note(
                "ble.cast.stage",
                [
                    "stage": "car_located", "afterMs": "\(waited)",
                    "by": located.origin == .probed ? "probe" : "browse",
                ])
            // 判通断的那一头：还是等来的那块网卡，现在知道接收端在哪了。
            environment.runtime.connectivity?.castUses(TransportEndpoint(located.id))
            // 车机在它自己说的那个网络上找到了：这一组 Wi‑Fi 这时就记到它名下，不等出画面。等到出画面才记的话，
            // 这一次要是在出画面之前没成，首页留下的那一行是真的那一台、名下没有 Wi‑Fi，会叫人「设置车机热点」——
            // 而热点明明是车机刚在蓝牙里给的（蓝牙起的投屏不许退回去叫人填 Wi‑Fi）。
            // 试连到的那一台（没人宣告、没有身份）先不记：握手里它报了自己是谁再记到它名下
            // （`theReceiverSaidWhoItIs`）；到出画面还没报的，照认不出是哪一台办。
            if active?.number == number, ReceiverInterfaceSize.isKept(located),
                let wifi = active?.wifiToSave
            {
                active?.wifiToSave = nil
                saveBluetoothWiFi(wifi, for: located)
            }
            noteWhatThisCastDidNotTakeFrom(located, startedAs: session.progress.peer, castNumber: number)
        } else if answered, active?.number == number {
            // 到点了没找到。来问的任务被取消的不记这一笔：那不是「没找到」。`asked=1`：这一次的热点是车机刚在
            // 蓝牙里给的——蓝牙答了、热点连上了、网络上却没有它，是它的投屏应用网络那一半没就绪；`asked=0` 是带着
            // 存着的热点去连的，应用可能根本没开。
            environment.runtime.note(
                "ble.cast.stage",
                [
                    "stage": "fallback", "reason": "car_not_found", "afterMs": "\(waited)",
                    "asked": active?.hotspotCameOverBluetooth == true ? "1" : "0",
                ])
        }
        return located
    }

    /// 蓝牙那一种投屏是内容源先起、后找车机：开投那一刻还不知道是哪一台，屏幕 DPI 读的是暂定那一台
    /// 的键下面的（没有身份的接收端共用的那一份，通常是空的）。在网络上找到的这一台名下配的和这一次用的不一样
    /// 时记一笔 `ble.cast.unapplied n= what=dpi`（不带是哪一台、配的是多少）。
    ///
    /// 只记不改：这一次照旧投完。要用上它名下配的，得在开投之前就知道蓝牙里的这一台是网络上的哪一台；找到之后
    /// 收掉重投的话，车机几秒里被邀请两回。
    private func noteWhatThisCastDidNotTakeFrom(
        _ located: DiscoveredPeer, startedAs provisional: DiscoveredPeer, castNumber number: Int
    ) {
        var what: [String] = []
        if interfaceSizes.choice(for: located) != interfaceSizes.choice(for: provisional) {
            what.append("dpi")
        }
        guard !what.isEmpty else { return }
        environment.runtime.note(
            "ble.cast.unapplied", ["n": "\(number)", "what": what.joined(separator: ",")])
    }

    /// 列表刚变过：正在找车机的话，这一种协议里有一台了就是它。
    private func theCarMayHaveBeenLocated() {
        guard let waiting = locating, let session = active, session.number == waiting.number else { return }
        guard let row = state.receivers.rows.first(where: { $0.peer.sinkID == session.progress.peer.sinkID })
        else { return }
        stopLocating(castNumber: waiting.number, with: row.peer)
    }

    /// 蓝牙一键开投还在等手机连上车机的 Wi‑Fi（`castAwaitsNewNetwork()`），这一种协议的列表里**新出现**了一台
    /// （开始的那一刻没有它）：手机多半本来就连在车机的热点上——用户自己的车、记过的网，系统早就自动连上了，
    /// 只是点的时候车机还没在网络上露面。这种时候系统不会为一个已经连着的网络再连一次，「新连上的网络」
    /// 等不来；不认的话这一次干等满 `bluetoothJoinLimit`、以「手机没有可用的网络」结束，网和车机明明都在。
    ///
    /// 认不认由判通断的那一头定（`castFoundItsReceiverOnThePresentNetwork`）：那一台得和手机此刻的某一块网卡
    /// 同一个网段。认了就照平常往下走——编排器等到了网络，来问车机是哪一台（`locateTheCarOnItsWiFi`）。
    /// 开始时就在列表里的不算：那是点之前就有的（家里的测试台之类），不是蓝牙里听到的这一台刚冒出来；家里的
    /// Wi‑Fi、个人热点上没有新冒出来的同协议接收端，照旧不算数。记一笔
    /// `ble.cast.stage stage=already_on_car_wifi afterMs=`。
    private func theCarMayAlreadyBeOnThePresentNetwork() {
        guard let joining = joiningCarWiFi, let session = active, session.number == joining.number,
            let connectivity = environment.runtime.connectivity
        else { return }
        // 新出现的每一台都问一遍，不只问排在最前面的那一台：别的网络里留下的一条发现排在前面的话（它和手机
        // 哪一块网卡都不同网段，不认），后面真在这个网上的那一台不能因此轮不到。认了一台就够了。
        let fresh = state.receivers.rows.filter {
            $0.peer.sinkID == session.progress.peer.sinkID && !joining.listedAtStart.contains($0.peer.id)
        }
        guard
            fresh.contains(where: {
                connectivity.castFoundItsReceiverOnThePresentNetwork(TransportEndpoint($0.peer.id))
            })
        else { return }
        joinWaitIsOver()
        let waited = (environment.runtime.clock.now().nanos &- session.startedAt.nanos) / 1_000_000
        environment.runtime.note("ble.cast.stage", ["stage": "already_on_car_wifi", "afterMs": "\(waited)"])
    }

    /// 蓝牙一键开投还在等手机连上车机的 Wi‑Fi（`castAwaitsNewNetwork()`），内容源说手机的控制口连进来了
    /// （`SourceActivity.phoneHasConnected`）。这个内容源是带着车机热点的名称密码请手机来连的，手机只有在那个
    /// 名称的 Wi‑Fi 上才会连进来——所以连进来 = 手机此刻就在车机的热点上：刚连上的也好，本来就在也好。网络
    /// 到位了，不再等「新连上的网络」；之后照平常往下走——编排器等到了网络，
    /// 来问车机是哪一台（`locateTheCarOnItsWiFi`），`bluetoothLocateLimit` 之内没找到以「连不上车机」收场。
    ///
    /// 收掉的是 `theCarMayAlreadyBeOnThePresentNetwork` 管不到的两种：手机本来就在车机的热点上，而车机在
    /// 这一次开始之前就已经在列表里（开始时就在的不算「新出现」）；或者车机一直没在网络上露面——原来都是干等
    /// 满 `bluetoothJoinLimit`、以「手机没有可用的网络」结束，后一种说得还不对（网在，是车机的投屏那一头没
    /// 起来）。那一条（车机先露面）留着：内容源那一声晚到的时候它先到。
    ///
    /// 判通断的那一头这时还认不出是哪一块网卡（不知道车机的地址），先照哪一块本地网卡都算；找到车机之后
    /// `locateTheCarOnItsWiFi` 说它的地址，那时认定。记一笔 `ble.cast.stage stage=phone_connected afterMs=`。
    /// 不是蓝牙那一种投屏、网络已经等到了的：什么都不做。
    private func thePhoneHasJoinedTheCarWiFi(castNumber number: Int) {
        guard let joining = joiningCarWiFi, joining.number == number, let session = active,
            session.number == number, environment.runtime.connectivity?.castNetworkIsInPlace() == true
        else { return }
        joinWaitIsOver()
        let waited = (environment.runtime.clock.now().nanos &- session.startedAt.nanos) / 1_000_000
        environment.runtime.note("ble.cast.stage", ["stage": "phone_connected", "afterMs": "\(waited)"])
    }

    /// 给这一次找车机挂下一遍试连的闹钟：头一遍在连上网之后 `bluetoothProbeAfter`，往后每遍隔
    /// `bluetoothProbeEvery`（按连上网的那一刻排，上一遍用了多久不往后推）。闹钟由 `stopLocating` 收。
    private func armTheProbe(_ waiting: LocateWait, since: Instant) {
        let clock = environment.runtime.clock
        let number = waiting.number
        let due = Self.bluetoothProbeAfter.nanos + Int64(waiting.probes) * Self.bluetoothProbeEvery.nanos
        let wait = TimeSpan(nanos: max(due - (clock.now().nanos &- since.nanos), 0))
        // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：和到点的那一只一样，闹钟响了回到控制器
        // 先对号（还是不是这一次在找），不是就什么都不做；闹钟由 `stopLocating` 收。
        waiting.probeTimer = clock.schedule(after: wait) { [weak self] in
            Task { await self?.probeWhereTheCarShouldBe(castNumber: number, since: since) }
        }
    }

    /// 手机连上车机的网已经 `bluetoothProbeAfter`，服务浏览还没报出车机：对它多半在的那几个地址试连一遍——
    /// 接收端种类那一头现成的做法（`ReceiverScanReach.likely`：以前连成功过的、网段的第一个地址，至多 16 个；
    /// 只建连接、不发字节、连上就关，至多一秒；不扫整个网段）。连得上的照常从发现那条流里报进清单（来源
    /// `.probed`，没有身份），这一次找的就是它（`theCarMayHaveBeenLocated`）。
    ///
    /// **一个都没连上的隔 `bluetoothProbeEvery` 再试一遍**（`probeEnded`），到找到、到点、点了停止为止；没连上的
    /// 那几遍车机那个口上没有建成过连接，连上的那一遍就是找到的那一遍——车机的口至多被连上一回。
    ///
    /// **只在这一段里自己试**：用户点了开始，这张网是车机刚在蓝牙里给的（或者是它名下存着的）。首页平常找车机
    /// 时照旧只有用户点了才扫（`scanForReceivers()`）。浏览按时报出来的，闹钟被 `stopLocating` 收掉，一条试连
    /// 都不起。不找了（找到了、到点了、点了停止、这一次投屏没了）试连跟着停，下一遍不起。
    ///
    /// 记录 `ble.cast.stage`：`stage=probe_started afterMs= round=`（从连上网算起；这一次找车机里的第几遍）；试完了
    /// `stage=probe_finished tried= found= afterMs= round=`，没去试、没试完的多一项 `why=`
    /// （`ReceiverScanOutcome.NotScanned`）。**试连到了车机的那一遍
    /// 多半记的是 `tried=0 found=0 why=cancelled`**：一连上就找到了、试连当场被收掉，被收掉的那一问答回来不带数
    /// ——找没找到看紧挨着的 `car_located by=probe`。都不带地址（试了哪几个在接收端种类自己的记录里，亿连是
    /// `easyconn.probe.round reach=likely`；被收掉的那一遍它不记）。
    private func probeWhereTheCarShouldBe(castNumber number: Int, since: Instant) {
        guard let waiting = locating, waiting.number == number,
            let session = active, session.number == number,
            let scanner = Self.scanner(for: session.progress.peer.sinkID, in: environment)
        else { return }
        waiting.probes += 1
        let round = "\(waiting.probes)"
        let runtime = environment.runtime
        let sinceJoined = { (runtime.clock.now().nanos &- since.nanos) / 1_000_000 }
        runtime.note(
            "ble.cast.stage", ["stage": "probe_started", "afterMs": "\(sinceJoined())", "round": round])
        // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 句柄留在这一次等待里，`stopLocating` 取消
        // 它，接收端种类那一头被取消当场停手；② 一次等待同一时刻至多一遍：这一遍收了场才挂下一只闹钟；③ 回来
        // 记一笔，再回控制器对号（还是不是这一次在找）挂下一只闹钟，不碰会话的状态——找到的那一台是从发现那条
        // 流里报上来的，不从这里带回。
        waiting.probe = Task { [weak self] in
            let outcome = await scanner.scanForReceivers(.likely) { _ in }
            let (tried, found) = ("\(outcome.tried)", "\(outcome.found)")
            if let why = outcome.notScanned {
                runtime.note(
                    "ble.cast.stage",
                    [
                        "stage": "probe_finished", "tried": tried, "found": found, "why": why.rawValue,
                        "afterMs": "\(sinceJoined())", "round": round,
                    ])
            } else {
                runtime.note(
                    "ble.cast.stage",
                    [
                        "stage": "probe_finished", "tried": tried, "found": found,
                        "afterMs": "\(sinceJoined())", "round": round,
                    ])
            }
            await self?.probeEnded(castNumber: number, since: since)
        }
    }

    /// 试连的那一遍收了场，这一次还在找车机（没找到、没到点、没停）：挂下一遍。不找了的不挂——找到的那一遍、
    /// 被收掉的那一遍回到这里时，这一次等待已经不在了。
    private func probeEnded(castNumber number: Int, since: Instant) {
        guard let waiting = locating, waiting.number == number else { return }
        armTheProbe(waiting, since: since)
    }

    /// 不找了：找到了、到点了、这一次投屏没了。
    private func stopLocating(castNumber number: Int, with peer: DiscoveredPeer?) {
        guard let waiting = locating, waiting.number == number else { return }
        locating = nil
        waiting.timer?.cancel()
        waiting.probeTimer?.cancel()
        waiting.probe?.cancel()
        waiting.peer = peer
        waiting.over.fire()
    }

    /// 没人宣告、试连到的那一台在握手里报了自己的身份：它就是有那个身份的那一台车机，从这一下起照有身份的
    /// 那一台办——这一次投屏的接收端换成带身份的（地址不变；名字用记着的那一台的，没记着照旧）；车机刚在蓝牙里
    /// 给的热点这时记到它名下（连同蓝牙那一头的两样记号，`saveBluetoothWiFi`）；出了画面照常记成上次用的、
    /// 用过的车机、屏幕 DPI。车机宣告有时到不了（实车上经蓝牙开投 5 回里 2 回是试连到的），不这样的话那几回
    /// 什么都不记，下一次「自动连接」落空。
    ///
    /// 已经有身份的那一台、蓝牙里暂定的那一台、手填地址的那一台不动。身份的原文不进记录。
    private func theReceiverSaidWhoItIs(_ identity: String, in session: inout ActiveSession) {
        let before = session.progress.peer
        guard before.identity == nil, before.origin == .probed, !identity.isEmpty else { return }
        let key = ReceiverInterfaceSize.key(sinkID: before.sinkID.raw, identity: identity)
        session.progress.identified(as: identity, name: carsTable.first { $0.key == key }?.name)
        if let wifi = session.wifiToSave {
            session.wifiToSave = nil
            saveBluetoothWiFi(wifi, for: session.progress.peer)
        }
    }

    /// 蓝牙一键开投在车机给的那个网络上找到了车机（没经过找的那一步的，出了画面）：把这一组 Wi‑Fi 记到这台车机
    /// 名下。存不上只记一笔，不影响正在投的。
    ///
    /// 记录 `ble.cast.saved`：`ok=1` 存成了；`ok=0` 没存上（库报了错）；`ok=0 why=kept` 见下；`ok=0 why=no_store`
    /// 组合根没给库（`CastEnvironment.carWiFi`）。
    ///
    /// **车机给的那一组没有密码、而这台车机名下已经存着带密码的：不存**（`ble.cast.saved ok=0 why=kept`）。存着
    /// 的那一条是用户自己填的、或者上一回蓝牙里拿到的；拿一条没有密码的盖掉它，下一次投这台车带出去的就是
    /// 空密码，系统不认（实车上空密码被系统当场拒了）。
    ///
    /// 存成之后（`bluetoothWiFiSaved`）：快照里那个数加一（界面跟着重读它手里那一份）；这台车机要是因为
    /// 「Wi‑Fi 名称对不上」被按着不自动连、记着旧的网段，照用户在表单里存了一遍那样放开（`carWiFiSaved`）。
    private func saveBluetoothWiFi(_ wifi: CarWiFiCredentials, for peer: DiscoveredPeer) {
        let runtime = environment.runtime
        // 组合根没给库：存不了。记一笔，不一声不吭地过去——不记的话记录里什么都没有，看不出是没走到这里
        // 还是走到了没处存。
        guard let store = environment.carWiFi else {
            runtime.note("ble.cast.saved", ["ok": "0", "why": "no_store"])
            return
        }
        // 在网络上找到的是一台扫描到的车机：认不出是哪一台，车机给的热点不往它名下记。
        guard ReceiverInterfaceSize.isKept(peer) else {
            runtime.note("ble.cast.saved", ["ok": "0", "why": "scanned"])
            return
        }
        let key = ReceiverInterfaceSize.key(for: peer)
        // 蓝牙那一头这一回连的是哪一台，到这里才对得上是这台车机：说一声，它好把那一台的记号记到这台名下。
        environment.bluetoothCarLocated?(key)
        // 那一头这一下把这台车机的蓝牙记号记下了：重读，下一回蓝牙里听到它就认得出。
        reloadCarMarks()
        // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 它只往库里写一条（写钥匙串，不等别的），这一次投屏停了也照写——热点是车机
        // 给的，找到车机那一下就该记下，和这一次后来成没成无关，所以不看取消；② 句柄不留：没有要撤它的时候，写完
        // 就完；③ 回到控制器只做两件不看是哪一次投屏的事（那个数加一、照「存了一遍」说一声），不碰会话的状态，
        // 控制器没了就不做。
        Task { [weak self] in
            if wifi.password.isEmpty, await store.summaries()[key]?.hasPassword == true {
                runtime.note("ble.cast.saved", ["ok": "0", "why": "kept"])
                return
            }
            do {
                try await store.save(networkName: wifi.networkName, password: wifi.password, for: key)
                runtime.note("ble.cast.saved", ["ok": "1"])
                await self?.bluetoothWiFiSaved(for: key, networkName: wifi.networkName)
            } catch {
                runtime.note("ble.cast.saved", ["ok": "0"])
            }
        }
    }

    private func bluetoothWiFiSaved(for receiver: String, networkName: String) {
        state.carWiFiSaves += 1
        carWiFiSaved(for: receiver, networkName: networkName)
        publish()
    }

    // MARK: 投屏

    /// 投到这台接收端。已经在投别的就先停掉，并等它拆完（端口放掉）再开始。
    /// 等的工夫里用户又点了别的（停止、改投另一台），这一次就作废。
    public func cast(to row: ReceiverRow) async {
        // 上次用的那一台、不在列表里、手机也不在它的网段上（蓝牙没要到热点、用户填了「热点名称和密码」存好接着投的
        // 就是这一种）：照它的端点直接连是连不到的，走「连接车机热点并投屏」。
        if isTheLastReceiverAwayFromThePhone(row.peer) {
            await castToLastReceiverJoiningItsHotspot()
            return
        }
        await begin(row.peer)
    }

    private func isTheLastReceiverAwayFromThePhone(_ peer: DiscoveredPeer) -> Bool {
        guard environment.allowsBluetoothCast, environment.hotspotFlow != nil,
            let last = memory.lastUsed(), last.matches(peer), state.receivers.row(matching: last) == nil
        else { return false }
        let addresses = environment.localAddresses?.currentAddresses() ?? state.localAddresses
        return !Self.phoneIsOnNetwork(of: peer, among: addresses)
    }

    /// 一次「投这一台」的点按：先把别的都停掉、等它们拆完，再开始。
    private func begin(_ peer: DiscoveredPeer) async {
        guard let mine = claim(peer) else { return }
        await carryOut(mine, peer)
    }

    /// 「投这一台」当场办的那一半：占住「最新的一次点按」。之后用户再点别的（停止、改投另一台），这一次就
    /// 作废。不是选定的那一种投屏协议的接收端不理（返回 nil）。
    ///
    /// 和 `carryOut` 分开，是因为有一处不是用户点的、而是另起任务去办的（等着的那一台出现时正有收尾在途）：
    /// 占位要在决定去投的那一刻当场做。留到那个任务里才占的话，这中间用户点的停止反而排在它前面，被它盖掉
    /// ——用户点了停止，却又投上了。
    private func claim(_ peer: DiscoveredPeer) -> Int? {
        guard !isDeleting(peer) else { return nil }
        // 只投选定的那一种投屏协议的接收端。别的协议的行只可能是界面慢了一拍留下的，不理它。
        guard peer.sinkID == state.selectedReceiverProtocol else { return nil }
        // 用户点了要投哪一台：原来等着的那一台不等了（不然它在下面等收尾的工夫里出现，会来抢这一下点按）。
        stopAwaiting(noting: "cancelled")
        intent += 1
        queued = peer
        return intent
    }

    /// 「投这一台」要等的那一半：把别的都停掉、等它们拆完，再开始。这当口用户又点了别的就不开始。
    private func carryOut(_ mine: Int, _ peer: DiscoveredPeer) async {
        await quiesce(mine)
        guard mine == intent else { return }
        queued = nil
        // 等的时候快照里显示的是「正在连接」；真开始之前先收掉，开始不了（没有可用的源）就不会留着它。
        state.session = nil
        switch hotspotPlan(for: peer) {
        case .asUsual:
            start(peer)
        case .probe:
            start(peer, probing: true)
        case .askCar(let ask):
            // 这台车机名下没存着热点、手机也不在它的网段上：不带凭据请不来，直接经蓝牙向车机要。
            // 等上一次收尾的工夫里 App 退到了后台的不要：蓝牙那一头「退后台就收」的那一下已经过去了，这时新起
            // 的连接不受它管，进程一被挂起就把车机的蓝牙占着。
            let asks = !inBackground
            environment.runtime.note(
                "cast.probe",
                ["state": "skipped", "why": "not_on_network", "next": asks ? "ask_car" : "none"])
            theUserTookOver()
            publish()
            if asks { await ask() }
            return
        }
        publish()
    }

    /// 试投从「请手机来连」的那一句发出去起，等手机的控制口连进来最多等这么久。
    /// 实车上能连进来的 4 遍都在 0.03–0.07 秒；卡在系统没把这个网络认作车载网络的那一种不踢是不会来的。
    public static let probeLimit = TimeSpan.seconds(3)

    private enum HotspotPlan {
        case asUsual
        case probe
        case askCar(@Sendable () async -> Void)
    }

    /// 浏览器模式手动开投允许换网时，编排器首连等网络的上限：略长于激活器自己的 30 秒 `wifiSwitchTimeout`，
    /// 保证在手机无 Wi‑Fi 起投且 30 秒未能连上目标 Wi‑Fi 时由激活器先报 `.wifiCredentialsFailed`（显示「未能连接 <网络名>」）。
    static let browserWiFiSwitchLinkLimit: TimeSpan = .seconds(35)

    /// 投这一台时热点这件事怎么办（`HotspotFlow`）。蓝牙里听到的那台暂定的接收端不经过这里：它带着车机刚给的
    /// 那一组，从 `castToCarHeardOverBluetooth` 直接开始。浏览器模式也不走车机蓝牙热点流程。
    private func hotspotPlan(for peer: DiscoveredPeer) -> HotspotPlan {
        guard peer.sinkID != SinkID("browser.receiver"),
            let flow = environment.hotspotFlow, flow.applies(state), flow.hasSavedHotspot(peer) == false
        else { return .asUsual }
        if Self.phoneIsOnNetwork(of: peer, among: state.localAddresses) { return .probe }
        return askCar(named: ReceiverInterfaceSize.key(for: peer)).map(HotspotPlan.askCar) ?? .asUsual
    }

    /// 手机的 Wi‑Fi（`en0`）和这台接收端是不是在同一个网段上。
    static func phoneIsOnNetwork(of peer: DiscoveredPeer, among addresses: [LocalAddress]) -> Bool {
        phoneIsOnNetwork(ofEndpoint: peer.id, among: addresses)
    }

    /// 同上，给的是端点（「地址:端口」）：上次用的那一台不在列表里时，界面拿记着的端点来问
    /// （`CastSnapshot.lastReceiverEndpoint`）。
    public static func phoneIsOnNetwork(
        ofEndpoint endpoint: String, among addresses: [LocalAddress]
    ) -> Bool {
        let host = LocalAddress.host(ofEndpoint: endpoint)
        return addresses.contains { $0.interfaceName == "en0" && $0.kind == .lan && $0.subnetContains(host) }
    }

    /// 手机的个人热点开着：有一块网桥网卡（`bridge*`）拿着局域网地址。车机记着手机的热点时会转去连它、把正投着
    /// 的拆掉，界面和记录都拿这一句。
    public static func personalHotspotIsOn(among addresses: [LocalAddress]) -> Bool {
        addresses.contains { $0.interfaceName.hasPrefix("bridge") && $0.kind == .lan }
    }

    /// 停止投屏。返回时会话已拆完。
    public func stopCasting() async {
        intent += 1
        let mine = intent
        queued = nil
        disconnectedByHand(.stop)
        if state.awaitedReceiver != nil {
            stopAwaiting(noting: "cancelled")
            publish()
        }
        // 正「扫描整个网段」找着的那一遍也停。
        stopScanning(why: "stop")
        // 控制器自己接着办的那一段（换到蓝牙去要）到此为止：下面那一句把蓝牙那一头叫停。
        let wasGoingOn = state.autoRetry != nil
        theUserTookOver(why: "stop")
        if wasGoingOn { publish() }
        // 正投着的那一次当场收（`endNow` 里没有等待），排在下面那一句等待前面。那一句要等蓝牙那一头回话，等的
        // 工夫里别的事进得来：这一次还「在」的话，它正好这时自己收了场（连接没成、等车机等到了点），走的就是
        // 「不是用户停的」那一路——排上自动再试、给自动连接上膛，用户点了停止，过几秒它自己又投起来。
        if let session = active {
            endNow(session, cause: .stoppedInApp)
        } else if state.session != nil {
            // 没有正投着的，快照里却摆着一行：是排着队等上一次收尾的那一台（上面已经作废）。那一行当场拿掉，
            // 不指着下面「等收尾」那一步顺手拿：下面那一句等待里收尾要是正好做完，排着队的那一头醒来、看到
            // 自己作废就走了，这里再往下已经没有收尾可等——那一行「正在连接」就一直留在首页上，再点停止也拿不掉。
            state.session = nil
            publish()
        }
        // 经蓝牙向车机要到一半的也停（见 `HotspotFlow.stopAsking`）。排在等收尾前面：停止要当场管用。
        await environment.hotspotFlow?.stopAsking?()
        await quiesce(mine)
        stopDiscoveryIfIdleInBackground()
    }

    /// 把在投的、在等的都停掉，并等所有收尾做完：返回时什么都没在跑，上一次占的端口也放了。
    /// （一种例外在接收端那一头：会话是断着网判了失败收尾的，它的几条连接可能还被宿留着、等网通了再关，
    /// 最长十秒，不读不写、不占监听口——见 `SinkSession.teardown`。马上再投不受它妨碍。）
    ///
    /// 每一步等待都可能让别的调用插进来，所以是一个循环：停一样、等一样，再回头看还有没有。
    /// `mine` 不再是最新的点按时不再动手——后来的那次点按自己会接着处理。
    ///
    /// - Parameter cause: 在投的那一次记成怎么结束的：用户点的（停止、改投另一台）是 `.stoppedInApp`；
    ///   等接收端等到了时限是 `.receiverDidNotReturn`。
    private func quiesce(_ mine: Int, cause: SessionEnding.Cause = .stoppedInApp) async {
        while mine == intent {
            if let session = active {
                endNow(session, cause: cause)
                continue
            }
            guard let inFlight = teardown else { return }
            // 要等上一次收尾了：让界面先看到这一下点按的结果——排着队的那一台「正在连接」，或者（点的是停止）没在投。
            let waitingView = queuedSnapshot()
            if state.session != waitingView {
                state.session = waitingView
                publish()
            }
            await inFlight.task.value
            if teardown?.id == inFlight.id { teardown = nil }
        }
    }

    /// 「这一次投屏到此为止」里当场就做完的那一半：从这一句返回起，这一次投屏不在了（`active` 是空的）、它的
    /// 任务已经取消、结束那一笔已经记了、收尾已经挂上（`teardown`）。里面没有一处等待——定下「到此为止」的
    /// 那一步自己叫它，不交给另起的任务：交出去的话，那个任务起来之前这一次投屏还「在」，这当中到的回报
    /// （它自己结束了、它连回来了）会照着一次还活着的投屏去办，把已经定下的结局盖掉。
    /// 剩下的那一半是等收尾做完，谁要等谁去等 `teardown`（`quiesce`）。
    ///
    /// 先后有讲究，动之前先看每一句下面的话；想知道还有没有别的先后讲究，在取消后面卡 20 毫秒跑一遍控制器
    /// 整包。
    private func endNow(_ session: ActiveSession, cause given: SessionEnding.Cause) {
        let (cause, was) = asItLooksWithoutTheCar(given, session)
        keepWantingTheCarTheUserAskedFor(session, cause)
        active = nil
        session.probeTimer?.cancel()
        session.joinWaitTimer?.cancel()
        // 预览的触摸从这一下起不往这一次送，它还按着的手指当场放开——不等编排器收尾时再放（那在内容源停完
        // 之后；它停得慢的话，这当中内容源那头这根手指一直按着，界面上却早就是「没在投」了）。
        previewTouches.tripEnded()
        session.coordinator.previewStoppedOperating()
        // 先让预览不再收这一次的画面，再取消：取消一落，编排器在另一个核上马上去停内容源，内容源收尾时
        // 还会吐几帧——预览那一头没先关上的话，它们会赶在「清屏」前面露一下。
        castEndedForPreview()
        // 定下「这一次到此为止」的这一刻就把它的任务取消，不留到收尾那个另起的任务起来之后：那个任务
        // 晚起来一点（机器忙时几毫秒），这一次投屏就还活着——网要是正好这时回来、退避正好到点，它会
        // 再去连一下接收端才被叫停（点了停止、记了「结束」，车机却又被邀请了一回；挤着跑
        // 1200 遍撞到 3 遍）。取消是当场就做完的事，不用等。排在下面每一句前面：
        // 下面有几句要叫到外头去（连通性监听、保活），不把它们的工夫留给这一次投屏。
        session.task.cancel()
        castEndedForLiveStats()
        castEndedForReceiverReturn()
        environment.runtime.connectivity?.castUses(nil)
        stopLocating(castNumber: session.number, with: nil)
        keepAliveLane?.castDidEnd()
        environment.castEnded?()
        publishExperimentsToEnvironment()
        state.session = queuedSnapshot()
        state.lastEnding = SessionEnding(
            peer: session.progress.peer, source: session.sourceID, cause: cause,
            hotspotCameOverBluetooth: session.hotspotCameOverBluetooth,
            automaticRetries: retryRound?.done ?? 0)
        endedCar = (session.carID, session.route)
        // 一次投屏收了场：网络那一路从头数满一个窗口。投着的那一段别的车机没人去看；收场的那一下就说它们
        // 「未发现」，清单会在用户眼前整片改口。
        networkSearchCountsAgain()
        noteEnd(of: session, cause: cause, was: was)
        publish()
        let (task, source) = (session.task, session.source)
        beginTeardown {
            await source.stop()
            await task.value
        }
    }

    /// 这一次投屏里车机露没露面。在网络上：投的是网络上的一台——点的就是清单里的，或者带着热点去连、在网络上
    /// 认出了它（认出之后这一次投的就换成了那一台，不再是暂定的）；或者手机此刻就在它的网段上（连上了它的
    /// 热点、只是没找到它的投屏应用——车机在跟前）。蓝牙里：起这一次时蓝牙里听得到它、向它要过热点（要没
    /// 要到都算，热点是它给的也在里面）。
    private func whereTheCarWas(during session: ActiveSession) -> (onNetwork: Bool, overBluetooth: Bool) {
        let addresses = environment.localAddresses?.currentAddresses() ?? state.localAddresses
        let onItsNetwork =
            state.lastReceiverEndpoint.map { Self.phoneIsOnNetwork(ofEndpoint: $0, among: addresses) }
            ?? false
        let onNetwork = session.progress.peer.origin != .bluetooth || onItsNetwork
        // 蓝牙里：起这一次时记下的（那以后蓝牙那一头不听了），加上此刻要是正好听得到。
        let heard = session.carWasHeardOverBluetooth || environment.hotspotFlow?.carIsHeard?() == true
        return (onNetwork, heard)
    }

    /// 没成的这一次，车机哪里都没露面（没在网络上找到、蓝牙里也没听到）：原因换成「没找到车机」
    /// （`CastFailure.Reason.carNotFound`）——人多半不在车旁边。照旧说「手机未能连接保存的车机热点」「名称
    /// 不匹配」的话，是叫人去改一份本来对的热点。原来的原因一并交回去，记在 `cast.end` 的 `was=` 里。
    /// 出在手机这一头的原因（证书、权限、端口……）不换。
    private func asItLooksWithoutTheCar(_ cause: SessionEnding.Cause, _ session: ActiveSession)
        -> (cause: SessionEnding.Cause, was: CastFailure.Reason?)
    {
        guard case .failed(let failure) = cause, failure.reason.isWhatAnAbsentCarLooksLike else {
            return (cause, nil)
        }
        let seen = whereTheCarWas(during: session)
        guard !seen.onNetwork, !seen.overBluetooth else { return (cause, nil) }
        let asSeen = CastFailure(stage: failure.stage, reason: .carNotFound, detail: failure.detail)
        return (.failed(asSeen), failure.reason)
    }

    /// 用户点了开始、因为没找到车机没成：他要投的就是这一台，只是它这会儿不在。自动连接重新算数——它一出现就
    /// 照自动连的规矩连上，不用他再点一下，「未找到车机」那一句跟着翻篇。他之后点了「停止」的照停止的规矩
    /// （`manualDisconnect`）；没成的是暂定的那一台，「没开始成的那一台不自动连」按的是它的键，不按真的那一台。
    /// 记录 `cast.auto.rearmed why=car_not_found afterMs=0`。
    private func keepWantingTheCarTheUserAskedFor(_ session: ActiveSession, _ cause: SessionEnding.Cause) {
        guard session.startedByUser, case .failed(let failure) = cause, failure.reason == .carNotFound
        else { return }
        autoConnectArmed = true
        idleSinceDisarmed = nil
        environment.runtime.note("cast.auto.rearmed", ["why": "car_not_found", "afterMs": "0"])
    }

    /// 排着队等上一次收尾的那一台，在快照里的样子：正在连接。没有在排队的（或这一台根本开始不了）为 nil。
    private func queuedSnapshot() -> SessionSnapshot? {
        guard let peer = queued, environment.sinks.contains(where: { $0.id == peer.sinkID }),
            let selected = state.selectedSource,
            let option = environment.sources.first(where: { $0.id == selected })
        else { return nil }
        return SessionSnapshot(
            peer: peer, source: option.id, phase: .connecting, reconnects: 0,
            throughput: .zero, audio: audioBeforeConnecting)
    }

    /// 还没开投（排着队等上一次收尾）时快照里的声音情况：只知道开关——轮到它开投的那一刻开关是什么就是什么。
    private var audioBeforeConnecting: SessionAudio { state.settings.sendsAudio ? .idle : .off(.leftToPhone) }

    /// 起一段收尾并记下来。谁要等它，去等 `teardown`。
    ///
    /// 同一时刻至多有一段在途：收尾没做完之前什么都开始不了（投屏要先等它，自动连接也让着它），
    /// 也就不会有第二样东西需要拆。
    private func beginTeardown(_ work: @escaping @Sendable () async -> Void) {
        nextTeardown += 1
        teardown = (nextTeardown, Task { await work() })
    }

    /// 投到一个手动填的地址（发现不可用时的退路）。地址不合法就抛错，什么都不改。
    /// - Parameter sink: 用哪种投屏协议连它；只能是选定的那一种（`selectedReceiverProtocol`）。
    public func cast(toHost host: String, port: Int, via sink: SinkID) async throws {
        guard sink == state.selectedReceiverProtocol else { throw ManualReceiverError.unknownProtocol }
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidManualHost(trimmed) else { throw ManualReceiverError.invalidHost }
        guard let number = UInt16(exactly: port), number > 0 else { throw ManualReceiverError.invalidPort }
        let endpoint = TransportEndpoint(host: trimmed, port: number)
        // 手填的地址没有稳定身份：不会被记成「上次用的接收端」。
        await begin(DiscoveredPeer(id: endpoint.id, name: endpoint.id, sinkID: sink))
    }

    private static func isValidManualHost(_ host: String) -> Bool {
        let forbidden = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/\\@?#[]"))
        guard !host.isEmpty, host.rangeOfCharacter(from: forbidden) == nil else { return false }
        guard host.contains(":") else { return true }
        // 含冒号时只接受裸 IPv6 地址（可选 `%网卡名` 作用域），拒绝 `192.168.43.1:10930` 这类把端口填进地址栏的写法。
        let parts = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            let zone = parts[1]
            guard !zone.isEmpty, !zone.contains("%"), !zone.contains(":") else { return false }
        }
        let address = String(parts[0])
        if PeerAddress.ipv6Groups(address) != nil { return true }
        return PeerAddress.normalized(address) != address.lowercased()
    }

    /// - Parameter automatic: 这一次是上次用的接收端出现时自动连的，不是用户点的。
    /// - Parameter joining: 蓝牙一键开投的那一次：手机要先连上这个 Wi‑Fi（见 `castToCarHeardOverBluetooth`）。
    /// - Parameter probing: 这一次是「不带凭据、只请手机来连」的试投（`hotspotPlan`）。
    private func start(
        _ peer: DiscoveredPeer, automatic: Bool = false, joining: CarWiFiCredentials? = nil,
        probing: Bool = false, becauseHeard: Bool = false
    ) {
        guard !isDeleting(peer) else { return }
        guard let sink = environment.sinks.first(where: { $0.id == peer.sinkID }),
            let selected = state.selectedSource,
            let option = environment.sources.first(where: { $0.id == selected })
        else {
            // 这一次起不来：没有登记这一种接收端，或者一种内容源都没有（组合根漏了、那一块裁掉了）。记一笔，
            // 不一声不吭——不然用户点了没反应，记录里也什么都没有。
            let knowsTheSink = environment.sinks.contains { $0.id == peer.sinkID }
            let reason = knowsTheSink ? "no_source" : "no_sink"
            // 自动连的那一种，同一个原因只记一次（到它下线为止，和 `cast.auto.skipped` 同一个规矩）：走到这里膛
            // 没退，接收端的广播每更新一次都会再来一遍。用户点的每次都记。
            if automatic {
                guard autoConnectSkipNoted != reason else { return }
                autoConnectSkipNoted = reason
            }
            environment.runtime.note("cast.start.skipped", ["reason": reason, "auto": automatic ? "1" : "0"])
            return
        }
        autoConnectArmed = false
        forgetTheManualDisconnect()
        rearmsWhenDiscoveryRestarts = false
        idleSinceDisarmed = nil
        autoConnectSkipNoted = nil
        // 有一次投屏了：「App 正自己接着办」那一项收起来（这一次自己在快照里）。用户发起的这一次，连同
        // 「蓝牙那一头是控制器自己去叫的」也不算数了。先取热点的那一回之后怎么收场，也不再退回用存着的。
        state.autoRetry = nil
        fetchingFirst = nil
        waitsToBeHeard = nil
        usersAsk = nil
        if automatic {
            switch retryRound?.stage {
            case .asking:
                // 蓝牙那一头回来开投的这一遍是自动再试那一轮的。
                retryRound?.stage = .casting
            case .waiting, .searching:
                // 那一轮还没到点，上次用的另一台回来、自动连上了：那一轮让开。
                cancelTheRetryRound(why: "auto_connect")
            case .casting, nil:
                // 再试的那一遍（`retryNow` 起它之前已经记上了）；没有那一轮。
                break
            }
        } else {
            theUserTookOver()
        }
        // 照平常那样开投了：正经蓝牙向车机要热点的那一头让开（它自己交过来的那一次它认得，不动）。
        environment.castBegan?()
        // 每次开投之前把配件证书的情形重读一遍，界面跟着看到最新的。这里只是读：拿不出来也照常往下走——
        // 「没有证书」由内容源当场说（`identityMissing`），不在控制器里另写一份判断。
        rereadAccessoryIdentity()
        publishExperimentsToEnvironment()
        if !automatic {
            // 用户自己发起的：内存里按着的那一台放开（投的是哪一台都算）；存着的只放开他投的这一台。
            autoConnectHeldOffFor = nil
            releaseHold(on: ReceiverInterfaceSize.key(for: peer), by: "user")
        }
        // 开始了一次投屏（不管投的是哪一台、谁发起的）：等着的那一台不等了，「扫描整个网段」正找着的那一遍停下
        // （这个宿连着的时候不去碰别的地址）。
        stopAwaiting(noting: "cancelled")
        stopScanning(why: "cast")
        state.receiverScan = nil
        state.lastEnding = nil
        // 这一次投屏走哪块网卡，判通断的那一头从现在起只看它（手机开着个人热点时，不让网桥顶替掉了的 Wi‑Fi）。
        // 要在下面读「此刻有没有网络」之前说。换布局重来的那一趟不重说：还是这一次投屏、还是那块网卡。
        if joining == nil {
            environment.runtime.connectivity?.castUses(TransportEndpoint(peer.id))
        } else {
            // 蓝牙一键开投：手机此刻连着的网络都不算，要等它连上车机的那一个。
            environment.runtime.connectivity?.castAwaitsNewNetwork()
        }
        // 自动连上的这一次，声音先不先停着看上一次是怎么结束的。这份记忆只管紧接着的这一次开始：
        // 用户自己点的投屏不带着它，而且把它清掉（之后他停了、车机再出现自动连上，照常出声）。
        let inheritsDisplacedAudio = automatic && audioWasDisplacedJustNow()
        audioDisplacedAtLastEnding = nil
        formatRestarts = 0
        fellBehindInThisCast = false
        nextSessionNumber += 1
        joiningCarWiFi =
            joining == nil
            ? nil
            : (
                nextSessionNumber,
                Set(state.receivers.rows.filter { $0.peer.sinkID == peer.sinkID }.map(\.peer.id))
            )
        // 这一遍的声音经不经投屏走，照这一刻的「投屏时传输声音」：投着的时候再拨，下一次开投才读到。
        run(
            option, to: peer, via: sink, number: nextSessionNumber,
            startedBy: automatic ? (becauseHeard ? "heard" : "auto") : "user",
            carriesAudio: state.settings.sendsAudio,
            inheritsDisplacedAudio: inheritsDisplacedAudio,
            keepAliveReady: keepAliveLane?.castWillStart(), joining: joining, probing: probing)
        // 等手机连上车机热点的那一段：每秒报一次已经等了几秒（界面上那个数要在跳，见 `SessionSnapshot.joinWait`）。
        if joining != nil { joinWaitTicks(nextSessionNumber) }
        // 少见：这一次是 App 已经在后台时才开始的（点了投屏马上切走，而上一次还在收尾）。进后台的那一下
        // 没有在投的、没问过，这里补问。
        if inBackground { askKeepAliveInBackground(castNumber: nextSessionNumber) }
    }

    /// 把这个源投给这台接收端。
    /// - Parameter startedBy: 这一次是谁发起的，记进现场记录：`user`（用户点的）、`auto`（上次的车机出现时
    ///   自动连的）、`heard`（蓝牙里听到了一台认得出的车机，控制器自己经蓝牙要到热点起的）、`format`（接收端
    ///   换了画面格式、内容源跟不上，控制器自己重新开始的）。
    /// - Parameter carriesAudio: 这一遍的声音经不经投屏走（开投那一刻「投屏时传输声音」的值；换布局重来的那一趟
    ///   带的是原来那一趟的）。不经的：内容源不向手机要声音，接收端照「声音留给手机」办，快照里是
    ///   `.off(.leftToPhone)`。
    /// - Parameter keepAliveReady: 保活那一头办完「要开始了」时结束的流；这一次投屏等它结束再去连接收端。
    ///   没接保活、或者是换布局重来的那一次（保活一直开着），为 nil。
    /// - Parameter receiverSaidNight: 这一遍投屏里接收端已经报过的昼夜（换布局重来的那一次从上一个内容源
    ///   带过来：重来不是新的一遍，接收端报过的还算数）。
    private func run(
        _ option: SourceOption, to peer: DiscoveredPeer, via sink: any ProjectionSink,
        number: Int, startedBy: String, carriesAudio: Bool, inheritsDisplacedAudio: Bool = false,
        keepAliveReady: AsyncStream<Never>? = nil, receiverSaidNight: Bool? = nil,
        joining: CarWiFiCredentials? = nil, probing: Bool = false, probeSettled: Bool = false,
        allowsWiFiSwitch: Bool = false
    ) {
        let sourceID = option.id
        // 「屏幕 DPI」：每台接收端各存各的，没配过（nil）是「自动」——不再有设置里全局的那一条。
        // 每个内容源启动之前按当时要的像素现算报给手机多少毫米（`SizedSource`）；平常的次序、先起、
        // 先起没接上新起的那一个都经过它。投着的时候改了，下一次开始才生效。
        let choice = interfaceSizes.choice(for: peer)
        let cornerMasks = publishedExperiments.isOn(Experiments.cornerMasks)
        let switchesWiFi =
            allowsWiFiSwitch
            || (startedBy == "user" && peer.sinkID == SinkID("browser.receiver") && !probing)
        // 这台接收端上一次连上时说的有没有麦克风：造内容源时带上。这一次连上之后它说的下一次才用得上——
        // 这一趟里先起没接上、重新起的那一个带的也是开始时读到的这个值。
        let request = SourceRequest(
            receiverKey: ReceiverInterfaceSize.key(for: peer),
            receiverHasMicrophone: microphones.hasMicrophone(peer), wifiForThisCast: joining,
            joinsWiFiFirst: joining != nil,
            receiverEndpoint: peer.origin == .bluetooth ? nil : peer.id, probesWithoutCredentials: probing,
            carriesAudio: carriesAudio, allowsWiFiSwitch: switchesWiFi,
            startsInNightMode: receiverSaidNight ?? phoneIsDark ?? false)
        let sized: @Sendable () -> any ProjectionSource = { [notes = environment.runtime.notes] in
            SizedSource(
                inner: option.make(request), choice: choice, number: number, notes: notes,
                cornerMasks: cornerMasks)
        }
        let made = sized()
        environment.runtime.note(
            "cast.start",
            [
                "n": "\(number)", "source": sourceID.raw, "sink": sink.id.raw, "peer": peer.id,
                "by": startedBy,
                // 这一遍的声音经不经投屏走（开投那一刻「投屏时传输声音」的值）：读记录的人不用反推。
                "audio": carriesAudio ? "carried" : "leftToPhone",
            ])
        Self.noteExperiments(publishedExperiments, at: "cast", number: number, to: environment.runtime)
        // 「帧率上限」只有设置里全局的一条；投着的时候改了，下一次开始才生效。
        let settings = state.settings
        // 编排器的回调是同步的；事件先进一条流，再由一个任务按序送进来，保证先后不乱。
        let (events, report) = AsyncStream<SessionReport>.makeStream()
        let probe = ThroughputProbe(clock: environment.runtime.clock)
        let firsts = FirstMediaNotes(
            number: number, clock: environment.runtime.clock, notes: environment.runtime.notes,
            onFirstPicture: { report.yield(.firstPicture) })
        // 「启动之后画面才来」的内容源（车载界面），而且记着这台接收端上次谈成的画面格式：内容源不等接收端
        // 连上，先按这个格式起来（见 `EarlySource`）。换布局重来的那一次不先起，原因也写在那里。
        let mayStartEarly =
            environment.startsSourceEarly && made.capabilities.firstPictureComesLater && startedBy != "format"
        // 记着的帧率先按现在的帧率上限收紧：上限调低之后的头一次，先起的那一个就按新上限来，接得上。
        let remembered =
            mayStartEarly ? memory.lastFormat(of: peer).map(settings.limitingFrameRate(of:)) : nil
        // 没有记着的格式，而此刻没有网络：编排器要等网络来了才去连接收端，内容源照平常的次序就一直起不来。
        // 可车载界面的源正是靠起来之后让手机自己去连 Wi‑Fi、把网络带起来的——所以按这种接收端多半会谈成的
        // 格式先起；网络来了、接收端连上之后对得上就接上，对不上重起一次。有网络时不这样（平常的次序不白起）。
        // 这台接收端上次出画面时的像素：画面多大由上层指定的接收端（车机浏览器跟着看的那块屏出流）这一次从它
        // 起步——同一块屏第二次投、为换尺寸重新开始的那一趟，都不用再换一次。
        let lastPixels = interfaceSizes.pixels(of: peer)
        let guessed =
            mayStartEarly && remembered == nil && environment.runtime.connectivity?.current() == .down
            ? CastPipeline.likelyFormat(
                of: sink, with: made.capabilities, by: settings, startingAt: lastPixels) : nil
        let early = (remembered ?? guessed).map {
            // 蓝牙一键开投的那一次（`joining != nil`）：先起的那一个说「Wi‑Fi 对不上」不算这一次到此为止，
            // 见 `EarlySource.givesUpOnWiFiEnding`——下面「当场结束」的那一问和编排器来接时的那一问都从它来。
            EarlySource(
                first: made, make: sized, format: $0, basis: remembered == nil ? .guess : .remembered,
                number: number, clock: environment.runtime.clock, notes: environment.runtime.notes,
                givesUpOnWiFiEnding: joining == nil)
        }
        let content: any ProjectionSource = early ?? made
        let dayNight = DayNightLane(
            into: content, number: number, notes: environment.runtime.notes, receiverSaid: receiverSaidNight,
            phoneSaid: phoneIsDark)
        // 先起的那一个一起来，记着的昼夜就送得进去了：不等接上。
        early?.whenStartedEarly { dayNight.sourceStarted() }
        // 这一趟的内容源是另一条码流：预览从它的头一个关键帧起（画面不在这里清——上一次投屏结束时清过了；
        // 为换画面尺寸重新开始的这一趟不清，停在最后一帧）。
        // 旧的那个内容源收尾时还会吐几帧：它拿的是上一条码流的口子，从这一下起预览不收它的。
        let preview = previewTap.beginStream()
        let audioLanes = AudioLaneMeter(clock: environment.runtime.clock)
        let source = MeteredSource(
            content, probe: probe, firsts: firsts, dayNight: dayNight, preview: preview,
            audioLanes: audioLanes)
        let coordinator = SessionCoordinator()
        let restsSink = sink.wantsGoodbyeBeforeLinkLoss
        let sourceSays = LatestSourceActivity()
        let earlyEnding = EarlyEnding()
        source.observeActivity { activity in
            let wasReconnecting = sourceSays.set(activity)
            // 内容源要让手机重新连一次 Wi‑Fi：手机马上离开网络一两秒。接收端这条会话趁网还在先正常收场，
            // 等它连回来再连（见 `SessionCoordinator.suspendSink`）——不然接收端收不到告别，真亿连车机要
            // 自己等满 10 秒才放手。在内容源叫的这一下里当场办，不排队：告别要赶在断网之前发出去。
            // 先把这一下报进队里再办：界面先看到「正在重新连 Wi‑Fi」，再看到接收端在等。
            // 只对要这样的接收端办（`ProjectionSink.wantsGoodbyeBeforeLinkLoss`）：车机浏览器那一种不动。
            // 仅在 false→true 边沿叫 `suspendSink()`：Wi‑Fi 断网超过 suspendLimit（8 s）放行后，
            // 若其他字段（如 phoneHasConnected）先于 isReconnectingWiFi 清零更新，不再误把门闩重新关上。
            report.yield(.sourceActivity(activity))
            guard restsSink else { return }
            if activity.isReconnectingWiFi {
                if !wasReconnecting { coordinator.suspendSink() }
            } else {
                coordinator.resumeSink()
            }
        }
        // 接收端中途说「画面该是这么大」（观众那块屏的像素）：车载界面这一类内容源先认成手机画得了的像素，
        // 认完和现在一样就不动（换一次是整条重来）。别的内容源中途换得了，原样照办。
        let fit =
            made.capabilities.firstPictureComesLater
            ? CastPipeline.phoneDrawnFit(for: choice, number: number, notes: environment.runtime.notes) : nil
        let limited = CastPipeline.limited(
            sink, by: settings, sourceProvidesAudio: content.capabilities.providesAudio,
            leavesAudioToThePhone: !carriesAudio, startingAt: lastPixels, fit: fit)
        let (runtime, policy) = (environment.runtime, environment.reconnect)
        let relaysMicrophone =
            (environment.relaysMicrophone || publishedExperiments.isOn(Experiments.siriCarMic))
            && carriesAudio
        // 蓝牙一键开投的那一次：等网络的时限短一些，首连之前要先在网络上找到那台车机。
        let linkWaitAtStart =
            joining != nil
            ? Self.bluetoothJoinLimit
            : (switchesWiFi ? Self.browserWiFiSwitchLinkLimit : SessionCoordinator.startLinkLimit)
        var locatePeer: (@Sendable (DiscoveredPeer) async -> DiscoveredPeer?)?
        if joining != nil {
            locatePeer = { [weak self] _ in await self?.locateTheCarOnItsWiFi(castNumber: number) }
        }
        let locate = locatePeer
        // 出过画面之后（非浏览器、且允许重连）：接收端连不上 / 被拒 / 断开时按退避接着试，
        // 等多久只由控制器的两分钟期限（`receiverReturnLimit`）说了算，不在 8 次额度用完时提前收场。
        var keepReconnectingClosure: (@Sendable (any Error) -> Bool)?
        if sink.id != SinkID("browser.receiver"), policy.maxReconnects > 0 {
            keepReconnectingClosure = { error in
                guard firsts.hasSeenPicture else { return false }
                let failure = CastFailure.diagnose(error, afterConnected: true)
                return CastController.meansTheReceiverIsGone(failure.reason)
            }
        }
        let keepReconnecting = keepReconnectingClosure
        let audio = SessionAudioTracker(
            sourceProvides: content.capabilities.providesAudio, receiverTakes: sink.capabilities.wantsAudio,
            leftToPhone: !carriesAudio, inheritedDisplacement: inheritsDisplacedAudio)

        let task = Task { [weak self] in
            let pump = Task { [weak self] in
                for await event in events { await self?.sessionReported(event, number: number) }
            }
            // 先等保活起来再去连接收端、起内容源，但只等到 `keepAliveStartLimit`：保活是帮忙的，不能因为它
            // 起得慢就投不了屏。到点还没起来记一笔、接着投。这个任务被取消（用户点了停止）时不再等。
            if let keepAliveReady {
                do {
                    try await runtime.clock.withDeadline(Self.keepAliveStartLimit, "保活起来") {
                        for await _ in keepAliveReady {}
                    }
                } catch {
                    // 正好到点的那一刻用户也点了停止：这一次不投了，不算「没等它、照常投」。
                    if !Task.isCancelled { runtime.note("cast.keepalive.slow", ["n": "\(number)"]) }
                }
            }
            // 保活等完了再先起内容源（和平常「先等保活、再连接收端、起内容源」是同一个先后）。
            if !Task.isCancelled, let early {
                // 内容源明知这一遍一起来就要让手机换一次网（`ProjectionSource.holdsSinkUntilWiFiReady`）：接收端
                // 先歇着，等内容源说换完了再去连。不这样的话两头同时起步，连车机连到一半网被掐断——首连当场
                // 收掉、等网回来重新连，实车头一条会话那 5 秒冷连白走一遍。
                // 只在先起内容源的时候这样：照平常的次序内容源要等接收端连上才起，没有人来放行。
                //
                // 平常由内容源报的那一下放行（上面 `observeActivity` 里）。它也可能一声不吭——起来的那一刻改了
                // 主意（不用换了，没什么可报）、没起来（报错之前什么也没报过）、起来之后自己结束了——所以先起
                // 的那一趟每走到一步再看一眼：没起来、结束了的直接放行（它报过的跟着它作废）；起来了而此刻没说
                // 在换网的也放行。不然要白等满 `SessionCoordinator.suspendLimit` 才去连。
                let preHeld = restsSink && source.holdsSinkUntilWiFiReady
                if preHeld {
                    coordinator.suspendSink()
                    runtime.note("cast.sink.prehold", ["n": "\(number)"])
                }
                // 先起的那一趟（接上之前）没起来 / 自己结束了，而它说的原因是「再试也一样」的那两种（设置里的
                // Wi‑Fi 名称不是手机连着的那个、密码多半不对）：这一次投屏当场结束，不去连接收端——连上了也只是
                // 为了告别，实车冷连还要 5 秒；也不新起一个内容源再试一遍（`EarlySource`）——那只会再把手机踢
                // 下网一次。先问清楚再放行：放行在前的话接收端已经被邀请了。
                // 蓝牙一键开投的那一次不这样：那条路上 Wi‑Fi 是车机给的、不是用户填的，等手机连上它有自己的
                // 时限（`bluetoothJoinLimit`），到点以「没连上车机的网络」收场——照旧。认不认这两种原因由
                // `EarlySource` 自己答（`givesUpOnWiFiEnding`，上面造它的时候给的）：这里和编排器来接的时候
                // 问的是同一个它，不会一头放过、另一头放弃。
                early.whenEarlyRunMoves { step in
                    guard step != .started else {
                        if preHeld, !sourceSays.isReconnectingWiFi { coordinator.resumeSink() }
                        return
                    }
                    // 问它是另起的任务办的（这一声是在内容源自己的任务里叫的，不能在里面等）。那个任务由
                    // `earlyEnding` 拿着：这一次投屏收场时把它取消、等它完（下面 `settle`）——不然用户点了停止、
                    // 「停止」都返回了，它还可能带着问话的那只限时闹钟留在那里。
                    earlyEnding.ask {
                        if await early.earlyRunHasEndedForGood() {
                            earlyEnding.endTheCast()
                        } else if preHeld {
                            coordinator.resumeSink()
                        }
                    }
                }
                early.begin(env: runtime)
            }
            var failure: (any Error)?
            do {
                // 编排器和「该结束了」的那一声放在一个任务组里：先起的内容源以「再试也一样」的原因收场时，
                // 那一声一到就把编排器取消（上面）。用任务组、不另起一个不相干的任务：这个任务被取消（用户点了
                // 停止）时组里的跟着取消，而且**已经被取消了才走到这里的**（还在等保活的那两秒里就点了停止），
                // 编排器一起来就是取消的，不会去连接收端——另起的任务不跟着，会先去连一下才被叫停
                // （出过这一处，`CastControllerKeepAliveTests` 里一条用例偶发红才看出来）。
                // 已经被取消了：连任务组都不用建。
                try Task.checkCancellation()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await coordinator.run(
                            source: source, sink: limited, peer: peer, env: runtime,
                            maxReconnects: policy.maxReconnects, backoff: policy.backoff,
                            maxBackoff: policy.maxBackoff, stableAfter: policy.stableAfter,
                            linkWaitAtStart: linkWaitAtStart, relaysMicrophone: relaysMicrophone,
                            resolvePeer: { [weak self] original in
                                await self?.currentPeer(of: original) ?? original
                            },
                            locatePeer: locate,
                            keepReconnecting: keepReconnecting,
                            onEvent: { report.yield(.progress($0)) },
                            audioPaused: audio.startsPaused, audioDisplaced: audio.startsDisplaced,
                            onAudioOutput: { report.yield(.audio($0)) },
                            onFormatChange: { report.yield(.format($0)) },
                            onPresence: { report.yield(.presence($0)) },
                            onPace: { report.yield(.pace($0)) },
                            onReceiverMicrophone: { report.yield(.microphone($0)) },
                            onReceiverIdentity: { report.yield(.identity($0)) })
                    }
                    group.addTask { await earlyEnding.untilTheCastShouldEnd() }
                    // 头一个有结果的：编排器跑完了，或者该结束了。不管哪一个，另一个都取消掉，再等编排器收完
                    // （它抛的错原样往外抛）。
                    defer { group.cancelAll() }
                    try await group.next()
                    group.cancelAll()
                    try await group.next()
                }
            } catch {
                failure = error
            }
            // 是上面那一下叫停的：不是失败、也不是用户停的——内容源自己结束了、一帧画面没出，原因下面照常问它。
            if earlyEnding.endedTheCast, !Task.isCancelled { failure = nil }
            // 接收端没连上就结束了的话，编排器根本没碰过内容源：先起的那一个在这里停。
            await early?.stop()
            // 先起的内容源停了，不会再叫那一声；正问着它的那个任务到此为止，等它完。
            await earlyEnding.settle()
            let unfollowed = failure == nil ? nil : await coordinator.unfollowedFormatChange
            report.finish()
            await pump.value
            // 内容源一帧画面都没出就自己结束了：问它为什么，界面才说得出「手机没有来连」而不是笼统的一句。
            // 在这里问、把答案带进去，`sessionEnded` 里就不用等。只在这一种情况问：用户点停止时这个任务是被
            // 取消的，不问——停止不等内容源。问也限时：源该按已经记下的状态立刻答，到点没答就当它不知道
            // （不理会取消的实现限不住，那是源那一头的约定）。
            //
            // 出过画面之后自己结束的也问一声，问的是另一件事：是不是断掉的（手机挂了车载界面、没再连回来）。
            // 不问的话那一遍会被当成「投完了」。同样只在内容源自己结束时问、同样限时。
            var sourceEnding: ContentSourceEnding?
            var interruption: ContentSourceInterruption?
            if failure == nil, !Task.isCancelled {
                if firsts.hasSeenPicture {
                    interruption = try? await runtime.clock.withDeadline(
                        Self.sourceEndingAnswerLimit, "内容源说明是不是断掉的"
                    ) { await source.endingAfterPicture() }
                } else {
                    sourceEnding = try? await runtime.clock.withDeadline(
                        Self.sourceEndingAnswerLimit, "内容源说明为什么没出画面"
                    ) { await source.endingBeforeFirstPicture() }
                }
            }
            await self?.sessionEnded(
                number: number, error: failure, unfollowed: unfollowed, sourceEnding: sourceEnding,
                interruption: interruption)
        }
        active = ActiveSession(
            number: number, sourceID: sourceID, startedAt: environment.runtime.clock.now(),
            progress: SessionProgress(
                peer: peer, waitsForFirstPicture: content.capabilities.firstPictureComesLater),
            source: source, probe: probe, firsts: firsts, task: task, coordinator: coordinator, audio: audio,
            frameRateCap: settings.maxFrameRate, carriesAudio: carriesAudio, audioLanes: audioLanes)
        active?.wifiToSave = joining
        active?.withoutCredentials = probing
        active?.startedByUser = startedBy == "user"
        active?.allowsWiFiSwitch = switchesWiFi
        // 换布局重来的那一趟（手机早连进来过了）不再掐表。
        active?.probeSettled = probeSettled
        previewTouches.tripBegan(coordinator)
        state.session = SessionSnapshot(
            peer: peer, source: sourceID, phase: .connecting, reconnects: 0, throughput: .zero,
            audio: audio.snapshot)
        castStartedForLiveStats()
    }

    private func currentPeer(of peer: DiscoveredPeer) -> DiscoveredPeer? {
        state.receivers.current(of: peer)
    }

    // MARK: 不带凭据的试投

    /// 试投的那一次（`ActiveSession.withoutCredentials`）掐表：内容源说请手机来连的那一句发出去了
    /// （`SourceActivity.hasAskedPhone`），从这一下起等 `probeLimit`；这期间手机的控制口连进来了
    /// （`phoneHasConnected`）就成了，之后是一次平常的投屏。记录 `cast.probe n= state=asked limitMs=` →
    /// `state=connected afterMs=`，或者到点的 `state=timed_out afterMs= next=ask_car|none`（`probeTimedOut`）；
    /// 手机不在车机网段上、没试就改经蓝牙要的是 `state=skipped why=not_on_network next=ask_car`（`carryOut`）。
    /// 读记录的人靠这几笔分得清这一回走的是哪条路、用了多久。
    private func watchTheProbe(_ activity: SourceActivity, castNumber number: Int) {
        guard var session = active, session.number == number, session.withoutCredentials,
            !session.probeSettled
        else { return }
        let clock = environment.runtime.clock
        if activity.phoneHasConnected {
            session.probeSettled = true
            session.probeTimer?.cancel()
            session.probeTimer = nil
            let since = session.probeAskedAt ?? session.startedAt
            environment.runtime.note(
                "cast.probe",
                [
                    "n": "\(number)", "state": "connected",
                    "afterMs": "\(max(0, clock.now().nanos &- since.nanos) / 1_000_000)",
                ])
            active = session
            return
        }
        guard activity.hasAskedPhone, session.probeAskedAt == nil else { return }
        session.probeAskedAt = clock.now()
        // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 到点只做一件事——回到控制器看这一次还在不在、了结了没有，在、没了结才
        // 收掉它；这一次已经没了（用户停了、别处收了）闹钟就撤了，撤晚了那一下也是进去就出来。② 句柄不留：
        // 它只等回到控制器的那一下和可能的一句「经蓝牙向车机要」（那一头自己有时限）。③ 进去按是第几次投屏核。
        session.probeTimer = clock.schedule(after: Self.probeLimit) { [weak self] in
            Task { await self?.probeTimedOut(castNumber: number) }
        }
        active = session
        // 闹钟挂上了才记这一笔：读得到这一笔的时候，表已经在走了（用例等到它就可以拨钟）。
        environment.runtime.note(
            "cast.probe",
            ["n": "\(number)", "state": "asked", "limitMs": "\(Self.probeLimit.nanos / 1_000_000)"])
    }

    /// 试投到点了，手机的控制口没连进来：这一次到此为止（以「手机没有来连」收场——界面那一头有「填写热点名称
    /// 和密码」的退路），接着经蓝牙向车机要热点——局域网这一路没投成，换到蓝牙那一路。
    ///
    /// 用户点的那一次都要（`HotspotFlow.askCar`，叫完就回来）。自动连上的那一次也要，只是走另一个口子
    /// （`HotspotFlow.askCarAndWait`，见 `askTheCarAutomatically`），而且只对自动连接的对象（上次用的那一台、
    /// 用过的车机那张表里投出过画面的，`isAutoConnected`）：自动连本来只连它们，这里再核一遍——没出过画面的
    /// 车机，只有用户点了才去碰它的蓝牙。替哪一台要的一路记着（`bluetoothAskIsFor`）。实车上见过：
    /// 手机没把车机的网络认成车载用的，不带热点的这一遍等多久都不来，带上车机给的热点让手机重连一次才认。
    private func probeTimedOut(castNumber number: Int) async {
        guard let session = active, session.number == number, session.withoutCredentials,
            !session.probeSettled, let askedAt = session.probeAskedAt
        else { return }
        // 这 3 秒里 App 退到了后台的不找蓝牙（记 `next=none`），理由同 `carryOut`。用户这期间又点了别的一台
        // （排着队等这一次收尾）的也不找：他要的已经是那一台了。
        // 自动连起的头、而这一台的「自动连接」这当口已经关了的也不找：开关关了，App 不再自己替它去要热点
        // （用户点起的头的那一轮不归开关管）。
        let beganByUser = retryRound?.startedByUser ?? session.startedByUser
        let switchedOff =
            !beganByUser && autoConnectIsOff(for: session.progress.peer, knownAs: session.carID)
        let next = Self.afterTheProbeTimedOut(
            asksCar: session.asksCarWhenTheProbeTimesOut && !switchedOff, inBackground: inBackground,
            userMovedOn: queued != nil, startedByUser: session.startedByUser,
            isLastUsed: isAutoConnected(session.progress.peer))
        let askedKey = ReceiverInterfaceSize.key(for: session.progress.peer)
        let ask = next == .theUsersAsk ? askCar(named: askedKey) : nil
        let askAndWait =
            next == .theAutomaticAsk ? askCarAndWait(named: askedKey, mayStandIn: false) : nil
        let waited = max(0, environment.runtime.clock.now().nanos &- askedAt.nanos) / 1_000_000
        environment.runtime.note(
            "cast.probe",
            [
                "n": "\(number)", "state": "timed_out", "afterMs": "\(waited)",
                "next": ask == nil && askAndWait == nil ? "none" : "ask_car",
            ])
        if askAndWait != nil {
            // 换到蓝牙这一路：算在「自动再试」那一轮里（没有就从这里起一轮）。这一轮里试投到过点了，之后再试
            // 不再原样试投。排在收这一次之前：收场的那一份快照里就带着「正经蓝牙向车机要」，界面不会先看到
            // 一份「没成、等你点重试」。
            let now = environment.runtime.clock.now()
            var round =
                retryRound
                ?? RetryRound(
                    peer: session.progress.peer, startedByUser: session.startedByUser,
                    reason: .phoneDidNotConnect, failedAt: now, lastCast: number, stage: .asking)
            round.probeTimedOut = true
            round.stage = .asking
            retryRound = round
            state.autoRetry = AutoRetry(
                peer: round.peer, step: .askingCarOverBluetooth, retriesDone: round.done,
                limit: Self.autoRetryLimit)
        }
        // 用户这期间又点了别的（排着队的那一下）不受这里影响：只收这一次，占的号不动。
        endNow(
            session,
            cause: .failed(CastFailure(stage: .handshake, reason: .phoneDidNotConnect, detail: "probe")))
        // 没开始成的这一台先不再自动连，按十分钟或到用户动手——和别的「根本没开始成」的收场同一条规矩
        // （`sessionEnded`；`endNow` 平常只收用户停的、等到点的，不管这一件）。实车连上两三秒就从清单里消失、
        // 收场后两秒左右又出现：不按住的话就是每 5 秒自动试投一圈。经蓝牙要到热点、照那条路开投时放开
        // （用户发起的那一次，`start`）。
        holdOffAutoConnect(
            for: ReceiverInterfaceSize.key(for: session.progress.peer), why: .phoneDidNotConnect)
        idleBeginsIfDisarmed()
        if let askAndWait {
            askTheCarAutomatically(
                askAndWait, about: retryRound?.peer ?? session.progress.peer, after: number)
        } else if retryRound != nil {
            // 再试的那一遍是试投、又到点了，蓝牙那一路走不了：原样再试一遍没用，到此为止。
            endTheRetryRound(why: "probe_again")
        } else {
            // 用户点的那一次由他的那个口子接着办（要不到的那一组上有「重试」）；别的没有另一条路可换。
            environment.runtime.note(
                "cast.retry",
                ["state": "not_tried", "why": ask == nil ? "probe_no_other_way" : "user_asks_car"])
        }
        await ask?()
        // 在后台收的场：这一次的收尾做完之后，找车机也停下（别的收场都这样；收尾没做完那一句不动手）。
        if let inFlight = teardown {
            await inFlight.task.value
            if teardown?.id == inFlight.id { teardown = nil }
        }
        stopDiscoveryIfIdleInBackground()
    }

    /// 试投到点之后经蓝牙向车机要不要、走谁的口子。
    enum AfterTheProbe: Equatable {
        case nothing
        /// 用户点的那一次：走他的那个口子（叫完就回来）。
        case theUsersAsk
        /// 自动连上的那一次：控制器自己去要（等它收了场才回来的那个口子）。
        case theAutomaticAsk
    }

    /// 试投到点之后接着怎么办。App 退到了后台的、用户这期间又点了别的一台的，都不找蓝牙；用户点的那一次走他
    /// 的口子；自动连上的那一次只对自动连接的对象自己去要（`isLastUsed`：到点时再核一遍它还是不是——上次用的
    /// 那一台，或者用过的车机那张表里投出过画面的，`isAutoConnected`）。
    static func afterTheProbeTimedOut(
        asksCar: Bool, inBackground: Bool, userMovedOn: Bool, startedByUser: Bool, isLastUsed: Bool
    ) -> AfterTheProbe {
        guard asksCar, !inBackground, !userMovedOn else { return .nothing }
        if startedByUser { return .theUsersAsk }
        return isLastUsed ? .theAutomaticAsk : .nothing
    }

    /// 自动连上的那一次局域网这一路没投成：不等用户点，换到蓝牙去向车机要热点。要到了那一头自己回来开投
    /// （`castToCarHeardOverBluetooth` / `castToCarAlreadyOnTheNetwork`，照自动的算）；这一回办着的时候快照里说
    /// 「正经蓝牙向车机要」（`AutoRetry.Step.askingCarOverBluetooth`）。用户点了停止、自己点了投哪一台，这一回
    /// 就不算控制器起的了（`theUserTookOver`）。
    ///
    /// 记录 `cast.auto.ask`：`state=started after=<没成的那一次的号>`；`state=ended outcome=handed|failed|calledOff
    /// afterMs=`，没成的带 `reason=`（蓝牙那一头说的原因）。
    ///
    /// `heardAs` 给了的是另一种起头：蓝牙里听到了清单里那一台（它的键），没有哪一次投屏在前
    /// （`startTheCarHeardOverBluetoothIfItShould`）。记录 `cast.auto.ask state=started why=heard`。
    private func askTheCarAutomatically(
        _ ask: @escaping @Sendable () async -> BluetoothCarAskOutcome, about peer: DiscoveredPeer,
        after number: Int, heardAs key: String? = nil
    ) {
        automaticAsks += 1
        let mine = automaticAsks
        automaticAsk = mine
        automaticAskCalledOff = nil
        automaticAskIsFor = key
        automaticAskAbout = peer
        state.autoRetry = AutoRetry(
            peer: peer, step: .askingCarOverBluetooth, retriesDone: retryRound?.done ?? 0,
            limit: Self.autoRetryLimit, bluetoothFailure: retryRound?.bluetoothFailure)
        if key == nil {
            environment.runtime.note("cast.auto.ask", ["state": "started", "after": "\(number)"])
        } else {
            environment.runtime.note("cast.auto.ask", ["state": "started", "why": "heard"])
        }
        let began = environment.runtime.clock.now()
        // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 等的是蓝牙那一头这一回收场，不属于哪一次
        // 投屏（没成的那一次已经收了，下一次还没开始），所以不看取消——要叫停走的是 `HotspotFlow.stopAsking`，
        // 那一头收了场这里就回来；② 句柄不留：没有要撤它的时候，那一头每一步都有时限，总会回来；③ 回到控制器
        // 先对号——这期间用户动过手、又起过一回的不算。
        Task { [weak self] in
            let outcome = await ask()
            await self?.automaticAskEnded(mine, outcome, since: began)
        }
        publish()
    }

    private func automaticAskEnded(_ mine: Int, _ outcome: BluetoothCarAskOutcome, since began: Instant) {
        let took = "\(max(0, environment.runtime.clock.now().nanos &- began.nanos) / 1_000_000)"
        switch outcome {
        case .handed:
            environment.runtime.note(
                "cast.auto.ask", ["state": "ended", "outcome": "handed", "afterMs": took])
        case .calledOff:
            environment.runtime.note(
                "cast.auto.ask", ["state": "ended", "outcome": "calledOff", "afterMs": took])
        case .failed(let failure):
            environment.runtime.note(
                "cast.auto.ask",
                ["state": "ended", "outcome": "failed", "reason": failure.rawValue, "afterMs": took])
        }
        if automaticAskCalledOff == mine { automaticAskCalledOff = nil }
        guard automaticAsk == mine else { return }
        automaticAsk = nil
        let (heardKey, about) = (automaticAskIsFor, automaticAskAbout)
        // 蓝牙里听到它、自己去要的那一回没交成：这一台十分钟里不再因为听到它自己去要——车机还在广播，每听到
        // 一次就连它一回的话没有头。退到后台被收掉的那一回不算：回到前台又听到它，照常再去。
        if let key = heardKey, outcome != .handed, !(outcome == .calledOff && inBackground) {
            heardStartsThatFailed[key] = (environment.runtime.clock.now(), environment.wallClock())
        }
        automaticAskIsFor = nil
        automaticAskAbout = nil
        // 交给了投屏：那一次投屏已经是这一轮的了（`start`）——说交了却没有起来一次的，和没要到一样。被收了：
        // 这一轮到此为止。没要到的看原因（`afterTheCarWasNotAsked`）。
        switch outcome {
        case .handed:
            if retryRound?.stage == .asking { endTheRetryRound(why: "bluetooth_not_started") }
        case .failed(let failure):
            if afterTheCarWasNotAsked(failure, about: about, heardAs: heardKey) { return publish() }
        case .calledOff:
            if retryRound?.stage == .asking { endTheRetryRound(why: "bluetooth_called_off") }
        }
        guard state.autoRetry?.step == .askingCarOverBluetooth else { return }
        state.autoRetry = nil
        publish()
    }

    /// 控制器自己经蓝牙向车机要的那一回没要到：接着怎么办看原因。
    ///
    /// - 过一会儿可能就好的（听到了连不上、整件事到点了、半路断了，`mayPassByItself`）：和投屏没成是同一轮、
    ///   同一个数——隔 `autoRetryDelays` 再要一遍，一轮里连同头一次最多那么多次。蓝牙里听到它起的头的那一种
    ///   起头时没有那一轮，从这里起。到点再要不看它在不在清单里（`RetryRound.asksAgainOverBluetooth`）。
    /// - 没听到车机：不按秒再试——再连一遍也是听不到。这一轮到此为止；之后蓝牙里头一次听到它，放它过去一回
    ///   （`waitsToBeHeard`）。蓝牙里听到它起的头、却说没听到的不算在里面：那一头和听的那一圈对不上，照
    ///   「没交成」歇十分钟（`heardStartsThatFailed`）。
    /// - 要人先做点什么的（配对没完成、车机不支持 / 没放行、要连手机的热点、没给能连的热点、蓝牙用不了）：
    ///   这一轮到此为止。
    ///
    /// - Returns: 接着排了下一次再试（快照里那一段换成了「等着再试」，叫的那一处发快照）。
    private func afterTheCarWasNotAsked(
        _ failure: BluetoothCarConnection.Failure, about peer: DiscoveredPeer?, heardAs heardKey: String?
    ) -> Bool {
        let inARound = retryRound?.stage == .asking
        guard failure.mayPassByItself else {
            guard inARound, let round = retryRound else { return false }
            let key = carKey(of: round)
            endTheRetryRound(why: "bluetooth_\(failure.rawValue)")
            if failure == .carNotHeard, !round.beganHeard, let key {
                heardStartsThatFailed[key] = nil
                waitsToBeHeard = key
            }
            return false
        }
        // 接在那一轮后面；没有那一轮的只有蓝牙里听到它起头的那一种从这里起一轮。别的（那一轮正办着别的事、
        // 说不清这一回是谁的）不另起。
        guard inARound || (retryRound == nil && heardKey != nil), let peer = retryRound?.peer ?? peer else {
            return false
        }
        // 在后台没要到的不起一轮（和投屏没成一样）；已经在一轮里的不因此作废，停表等人回来。
        if !inARound, inBackground {
            environment.runtime.note("cast.retry", ["state": "not_tried", "why": "background"])
            return false
        }
        let now = environment.runtime.clock.now()
        var round =
            retryRound
            ?? RetryRound(
                peer: peer, startedByUser: false, reason: .receiverNotResponding, failedAt: now, lastCast: 0,
                stage: .asking)
        round.failedAt = now
        round.carID = round.carID ?? heardKey
        round.beganHeard = round.beganHeard || heardKey != nil
        round.asksAgainOverBluetooth = true
        round.joining = nil
        retryRound = round
        // 开关关了的不再替它去要（用户点起头的那一轮不归开关管）；用户这期间另点了一台的也不要了。
        if !round.startedByUser, autoConnectIsOff(for: round.peer, knownAs: round.carID) {
            endTheRetryRound(why: "switched_off")
            return false
        }
        if queued != nil {
            endTheRetryRound(why: "superseded")
            return false
        }
        scheduleTheNextRetry(why: "bluetooth", bluetooth: failure)
        return retryRound != nil
    }

    /// 用户自己动手了（点了停止、点了投哪一台、自己去向车机要、换了投屏协议）：控制器自己接着办的那一段到此
    /// 为止——自动再试的那一轮作废（之后再没成，次数从头算），蓝牙那一头之后回来开投的算他点的。不发快照：
    /// 叫的那一处自己发。
    private func theUserTookOver(why: String = "user") {
        automaticAsk = nil
        automaticAskIsFor = nil
        automaticAskAbout = nil
        heardStartsThatFailed = [:]
        waitsToBeHeard = nil
        usersAsk = nil
        bluetoothAskIsFor = nil
        bluetoothAskFailed = nil
        fetchingFirst = nil
        state.autoRetry = nil
        cancelTheRetryRound(why: why)
    }

    /// 自动再试的那一轮作废（用户动了手；上次用的另一台回来、自动连上了）：不按住谁，只记一笔。
    private func cancelTheRetryRound(why: String) {
        guard var round = retryRound else { return }
        round.silence()
        retryRound = nil
        environment.runtime.note("cast.retry", ["state": "cancelled", "why": why, "tried": "\(round.done)"])
    }

    /// 自动再试的那一轮管的是不是清单里的这一台。
    private func theRetryRoundIs(for listed: DiscoveredPeer) -> Bool {
        guard let round = retryRound, let target = retryTarget(of: round) else { return false }
        return ReceiverInterfaceSize.key(for: target) == ReceiverInterfaceSize.key(for: listed)
    }

    // MARK: 没成之后隔一会儿自动再试

    /// 一次投屏没成（不是用户停的、不是试投到点——那一种在 `probeTimedOut` 里换到蓝牙）：该不该隔一会儿自动
    /// 再试。
    ///
    /// 再试的：原因是「过一会儿可能就好」的那几种（`CastFailure.Reason.mayPassByItself`）、是在网络上认得出的
    /// 一台车机（有身份；蓝牙里暂定的那一台照清单里那一台认）、App 在前台、用户没有另点一台。隔
    /// `autoRetryDelays` 试一次，一轮最多那么多次；到点时那一台不在清单里就等它出现（`autoRetryCarWait`）。
    /// 试完了还不成、等不到它、中途碰上再试也一样的原因：这一轮到此为止，这一台歇十分钟不自动连
    /// （`endTheRetryRound`）。出了画面这一轮就结束，之后再没成从头算。用户点了停止、自己点了开始，这一轮作废
    /// （`theUserTookOver`）。
    ///
    /// 再试的那一遍是一次自动的投屏（`cast.start by=auto`），走的路照当时的情形定（`retryNow`）。
    ///
    /// 经蓝牙向车机要的那一步没要到也算这一轮的一次没成（`afterTheCarWasNotAsked`），排的是同一个数。
    ///
    /// 记录 `cast.retry`：`state=scheduled n=<第几次> of= afterMs= why=<没成的原因>`（经蓝牙没要到的是
    /// `why=bluetooth reason=<蓝牙那一头的原因>`）、
    /// `state=waiting_for_car n= limitMs=`、`state=started n= via=cast|probe|bluetooth|join waitedMs=`、
    /// `state=paused` / `state=resumed`（退到后台 / 回到前台）、`state=succeeded tried=`、
    /// `state=gave_up why= tried=`、`state=cancelled why=stop|user|protocol|forgot|auto_connect|switched_off
    /// tried=`；一开始就不试的 `state=not_tried why=`。都不带是哪一台。
    ///
    /// - Parameter startedByUser: 没成的这一次是不是用户点的。自动连起的头、而这一台的「自动连接」此刻关着的
    ///   不试（`switched_off`）：开关关了，App 不再自己往这一台上连。用户点起的头的那一轮不归开关管。
    /// - Parameter carID: 没成的这一次起头时知道是替清单里哪一台起的（没在网络上认出车机的那一种靠它认是
    ///   哪一台的开关）；不知道为 nil。
    /// - Parameter joining: 没成的这一次是带着热点去连的、到收场都没在网络上认出车机：带的是什么。到点时它
    ///   不在清单里的话，带着同一组再走一遍（连网、找、试连），不等它出现——不在网络上报到的车机等不来。
    private func considerRetrying(
        after failure: CastFailure, of peer: DiscoveredPeer, number: Int, startedByUser: Bool,
        carID: String? = nil, joining: RetryRound.Joining? = nil
    ) {
        // 在后台没成的不起一轮；已经在一轮里的（再试的那一遍投着的时候用户切走了）不因此作废，停表等他回来。
        let beganByUser = retryRound?.startedByUser ?? startedByUser
        let refusal =
            !beganByUser && autoConnectIsOff(for: peer, knownAs: carID)
            ? "switched_off"
            : Self.whyNotRetried(
                failure.reason, peer: peer, inBackground: inBackground && retryRound == nil,
                userMovedOn: queued != nil)
        if let refusal {
            // 因为原因本身再试也一样的：是哪一种原因单列一项（`reason=`）。和 `why` 拼成一个词的话，落盘前那道
            // 去敏把这么长的一串当成不透明数据遮掉，记录里就读不出为什么没试。
            let because = refusal == "reason" ? failure.reason : nil
            if retryRound != nil {
                endTheRetryRound(why: refusal, because: because)
            } else if let because {
                environment.runtime.note(
                    "cast.retry", ["state": "not_tried", "why": refusal, "reason": "\(because)"])
            } else {
                environment.runtime.note("cast.retry", ["state": "not_tried", "why": refusal])
            }
            return
        }
        let now = environment.runtime.clock.now()
        var round =
            retryRound
            ?? RetryRound(
                peer: peer, startedByUser: startedByUser, reason: failure.reason, failedAt: now,
                lastCast: number, stage: .casting)
        round.reason = failure.reason
        round.failedAt = now
        round.lastCast = number
        round.carID = round.carID ?? carID
        round.asksAgainOverBluetooth = false
        round.joining = joining
        retryRound = round
        scheduleTheNextRetry(why: "\(failure.reason)")
    }

    /// 这一轮接着排下一次再试：试完了的到此为止（`exhausted`）；没试完的等 `autoRetryDelays` 里轮到的那一段。
    /// 投屏没成、经蓝牙没要到都从这里排——同一轮、同一个数。不发快照：叫的那一处自己发。
    ///
    /// - Parameter why: 记录里 `cast.retry state=scheduled why=`。
    /// - Parameter bluetooth: 没成的是经蓝牙向车机要的那一步时，蓝牙那一头说的原因（单列一项 `reason=`，
    ///   `why=bluetooth`：拼成一个词太长，落盘前那道去敏会把它遮掉）。
    private func scheduleTheNextRetry(why: String, bluetooth: BluetoothCarConnection.Failure? = nil) {
        guard var round = retryRound else { return }
        guard round.done < Self.autoRetryLimit else { return endTheRetryRound(why: "exhausted") }
        let delay = Self.autoRetryDelays[round.done]
        retryTickets += 1
        round.ticket = retryTickets
        round.silence()
        round.stage = .waiting(due: environment.runtime.clock.now().adding(delay))
        round.bluetoothFailure = bluetooth
        retryRound = round
        let (nth, of) = ("\(round.done + 1)", "\(Self.autoRetryLimit)")
        let afterMs = "\(delay.nanos / 1_000_000)"
        if let bluetooth {
            environment.runtime.note(
                "cast.retry",
                [
                    "state": "scheduled", "n": nth, "of": of, "afterMs": afterMs, "why": why,
                    "reason": bluetooth.rawValue,
                ])
        } else {
            environment.runtime.note(
                "cast.retry", ["state": "scheduled", "n": nth, "of": of, "afterMs": afterMs, "why": why])
        }
        state.autoRetry = AutoRetry(
            peer: round.peer, step: .waiting(secondsLeft: Self.wholeSeconds(delay.nanos)),
            retriesDone: round.done, limit: Self.autoRetryLimit, bluetoothFailure: bluetooth)
        if inBackground {
            environment.runtime.note("cast.retry", ["state": "paused"])
        } else {
            armTheRetryTimer()
        }
    }

    /// 一次没成之后不自动再试的话，为什么（记录里的那个词）；该再试为 nil。
    static func whyNotRetried(
        _ reason: CastFailure.Reason, peer: DiscoveredPeer, inBackground: Bool, userMovedOn: Bool
    ) -> String? {
        if !reason.mayPassByItself { return "reason" }
        // 车机浏览器那一种：投的是用户自己去车机上打开的一页，不是「连一台车机」。
        if peer.sinkID == SinkID("browser.receiver") { return "browser" }
        // 手填的地址、「扫描整个网段」找到的：之后在清单里认不出是不是它。
        if peer.identity == nil, peer.origin != .bluetooth { return "no_identity" }
        if inBackground { return "background" }
        // 用户这期间已经另点了一台（排着队）。
        if userMovedOn { return "superseded" }
        return nil
    }

    /// 剩下这么多纳秒，界面上写几秒：往上取整（还剩 0.2 秒写 1，不写 0）。
    static func wholeSeconds(_ nanos: Int64) -> Int {
        Int((max(0, nanos) + 999_999_999) / 1_000_000_000)
    }

    /// 给「等着再试」「等那一台出现」挂闹钟：到点的那一只（等着再试的挂到该试的那一刻，等那一台出现的挂到
    /// 时限），外加等着再试时让界面上那个秒数跳的那一只（`armTheRetryTick`）。到点和跳秒各用各的闹钟：到点
    /// 不靠一秒一秒接力——接力的每一拍都要回到控制器重新读钟、重新挂，哪一拍慢了，到点就跟着晚。
    private func armTheRetryTimer() {
        guard var round = retryRound, round.timer == nil else { return }
        let wait: TimeSpan
        switch round.stage {
        case .waiting(let due):
            wait = TimeSpan(nanos: max(due.nanos &- environment.runtime.clock.now().nanos, 0))
        case .searching:
            wait = Self.autoRetryCarWait
        case .asking, .casting:
            return
        }
        round.timer = retryAlarm(after: wait, ticket: round.ticket, tick: false)
        retryRound = round
        armTheRetryTick()
    }

    /// 等着再试时界面上的秒数要跳：挂到那个数该变的那一刻（还剩 4.3 秒写的是 5，再过 0.3 秒该写 4）。写着 1
    /// 的时候不再挂——下一下就是到点。
    private func armTheRetryTick() {
        guard var round = retryRound, round.tick == nil, case .waiting(let due) = round.stage else { return }
        let left = due.nanos &- environment.runtime.clock.now().nanos
        let shown = Self.wholeSeconds(left)
        guard shown > 1 else { return }
        let wait = TimeSpan(nanos: left - Int64(shown - 1) * 1_000_000_000)
        round.tick = retryAlarm(after: wait, ticket: round.ticket, tick: true)
        retryRound = round
    }

    private func retryAlarm(after wait: TimeSpan, ticket: Int, tick: Bool) -> any CancelToken {
        // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 它只是从钟的回调跳回控制器，不属于哪一次
        // 投屏（这时没有在投的），所以不看取消；② 撤的是那只闹钟（用户动了手、这一轮结束、退到后台时），闹钟
        // 没响就没有这个任务；③ 回到控制器先对号——这一轮作废过、换过一步的不算。
        environment.runtime.clock.schedule(after: wait) { [weak self] in
            Task { await self?.theRetryAlarmRang(ticket, tick: tick) }
        }
    }

    private func theRetryAlarmRang(_ ticket: Int, tick: Bool) {
        guard var round = retryRound, round.ticket == ticket else { return }
        if tick { round.tick = nil } else { round.timer = nil }
        retryRound = round
        // 响的那一下 App 正好退到了后台：不动（回到前台接着办）。
        guard !inBackground else { return }
        switch (round.stage, tick) {
        case (.waiting(let due), true):
            let left = due.nanos &- environment.runtime.clock.now().nanos
            // 已经到点的不在这里办：到点的那一只自己会响。
            guard left > 0 else { return }
            state.autoRetry?.step = .waiting(secondsLeft: Self.wholeSeconds(left))
            // 先挂下一只再发快照：看到这一份的那一刻，下一只已经在了。
            armTheRetryTick()
            publish()
        case (.waiting, false):
            retryNow()
        case (.searching, false):
            endTheRetryRound(why: "car_gone")
        case (.searching, true), (.asking, _), (.casting, _):
            break
        }
    }

    /// 再试时投哪一台：没成的那一台此刻在清单里的那一行。蓝牙里暂定的那一台没有地址，照清单里的认——上次
    /// 用的那一台在就是它，不然这一种协议只有一台时是那一台。
    private func retryTarget(of peer: DiscoveredPeer) -> DiscoveredPeer? {
        guard peer.origin == .bluetooth else { return state.receivers.current(of: peer) }
        if let last = memory.lastUsed(), let row = state.receivers.row(matching: last) { return row.peer }
        let rows = state.receivers.rows.filter { $0.peer.sinkID == peer.sinkID && $0.peer.identity != nil }
        return rows.count == 1 ? rows[0].peer : nil
    }

    /// 这一轮再试时投哪一台：起头时知道是替清单里哪一台办的，就是清单里它那一行——它不在就是没有，不拿上次
    /// 用的那一台顶上。不知道的照没成的那一台认（上面那一个）。
    private func retryTarget(of round: RetryRound) -> DiscoveredPeer? {
        guard let carID = round.carID else { return retryTarget(of: round.peer) }
        return state.receivers.rows.first { ReceiverInterfaceSize.key(for: $0.peer) == carID }?.peer
    }

    /// 这一轮是替哪一台用过的车机办的（它的键）：起头时知道的照它；没成的那一台在网络上有身份的是它自己的键；
    /// 都没有（蓝牙里暂定的那一台、不知道替谁）为 nil。
    private func carKey(of round: RetryRound) -> String? {
        if let carID = round.carID { return carID }
        return round.peer.identity == nil ? nil : ReceiverInterfaceSize.key(for: round.peer)
    }

    /// 替清单里一台办的那一次（那一轮）没成、到此为止了：十分钟里不再因为蓝牙里听到它自己去要
    /// （`heardStartsThatFailed`）。车机还在广播，不记的话每听到一声就又是一圈——叫车机重新准备一遍热点、手机
    /// 重连一次。不知道是替哪一台的不记。
    private func afterAnAttemptForACarCameToNothing(_ carID: String?) {
        guard let carID else { return }
        heardStartsThatFailed[carID] = (environment.runtime.clock.now(), environment.wallClock())
    }

    /// 此刻能不能不等用户点就经蓝牙向这一台要热点：只对自动连接的对象（`isAutoConnected`），App 在前台，用户
    /// 没有另点一台，组合根接了「等它收了场才回来」的那个口子。
    private func automaticAsk(for peer: DiscoveredPeer) -> (@Sendable () async -> BluetoothCarAskOutcome)? {
        guard !inBackground, queued == nil, isAutoConnected(peer) else { return nil }
        return askCarAndWait(named: ReceiverInterfaceSize.key(for: peer), mayStandIn: false)
    }

    /// 这一台是不是自动连接的对象：上次用的那一台，或者用过的车机那张表里投出过画面的（和 `autoConnectOrder`
    /// 一个口径）。自动连上它、局域网那一路没投成时，控制器不等用户点就换到蓝牙去向它要——原先只对上次用的
    /// 那一台；要来的热点和那一次投屏算在它名下（`bluetoothAskIsFor`），所以别的车机也放得开。
    private func isAutoConnected(_ peer: DiscoveredPeer) -> Bool {
        if memory.lastUsed().map({ $0.matches(peer) }) ?? false { return true }
        let key = ReceiverInterfaceSize.key(for: peer)
        return carsTable.contains { $0.key == key && $0.lastUsedAt != nil }
    }

    /// 到点了（或者等着的那一台出现了）：试这一次。
    ///
    /// 走哪条路照此刻的情形（和用户点它时同一个口径，`hotspotPlan`）：名下存着热点——带着去；没存着、手机在
    /// 它的网段上——不带热点试投，可这一轮里试投到过点的不再原样试，直接经蓝牙向车机要（要不了的到此为止）；
    /// 手机不在它的网段上——不替用户换网，到此为止。
    ///
    /// 它不在清单里的：最近没成的是经蓝牙要的那一步，再要一遍（`askTheCarAgain`）；是带着热点去连、没在网络上
    /// 认出车机的那一次，带着同一组再走一遍（`joinAgain`）；别的等它出现（`autoRetryCarWait`）。
    private func retryNow() {
        guard var round = retryRound else { return }
        // 上一次的收尾还没做完（平常早做完了）：过一秒再看。
        if teardown != nil {
            round.silence()
            round.stage = .waiting(due: environment.runtime.clock.now().adding(.seconds(1)))
            retryRound = round
            return armTheRetryTimer()
        }
        guard state.session == nil, active == nil, queued == nil else {
            return endTheRetryRound(why: "superseded")
        }
        guard let target = retryTarget(of: round) else {
            // 它不在清单里。最近没成的是经蓝牙要的那一步：再要一遍；是带着热点去连、没认出车机的那一次：带着
            // 同一组再走一遍。哪一种都用不着它在清单里——不在网络上报到的车机等不来它出现。
            if round.asksAgainOverBluetooth { return askTheCarAgain(round) }
            if let joining = round.joining { return joinAgain(round, with: joining) }
            guard round.stage != .searching else { return }
            retryTickets += 1
            round.ticket = retryTickets
            round.stage = .searching
            retryRound = round
            environment.runtime.note(
                "cast.retry",
                [
                    "state": "waiting_for_car", "n": "\(round.done + 1)",
                    "limitMs": "\(Self.autoRetryCarWait.nanos / 1_000_000)",
                ])
            state.autoRetry = AutoRetry(
                peer: round.peer, step: .searchingForCar, retriesDone: round.done, limit: Self.autoRetryLimit,
                bluetoothFailure: round.bluetoothFailure)
            armTheRetryTimer()
            return publish()
        }
        // 和「出现就自动连」同一条：要先填热点的那一种不自动投。
        if let why = environment.autoConnectBlocker?(target, state) {
            return endTheRetryRound(why: "blocked_\(why)")
        }
        let waited = "\(max(0, environment.runtime.clock.now().nanos &- round.failedAt.nanos) / 1_000_000)"
        let began = { [runtime = environment.runtime] (via: String, number: Int) in
            runtime.note(
                "cast.retry", ["state": "started", "n": "\(number)", "via": via, "waitedMs": waited])
        }
        round.silence()
        retryTickets += 1
        round.ticket = retryTickets
        switch hotspotPlan(for: target) {
        case .asUsual:
            round.done += 1
            round.stage = .casting
            retryRound = round
            began("cast", round.done)
            start(target, automatic: true)
        case .probe where !round.probeTimedOut:
            round.done += 1
            round.stage = .casting
            retryRound = round
            began("probe", round.done)
            start(target, automatic: true, probing: true)
        case .probe:
            guard let ask = automaticAsk(for: target) else { return endTheRetryRound(why: "probe_again") }
            round.done += 1
            round.stage = .asking
            retryRound = round
            began("bluetooth", round.done)
            state.lastEnding?.automaticRetries = round.done
            return askTheCarAutomatically(ask, about: round.peer, after: round.lastCast)
        case .askCar:
            // 名下没存着、手机不在它的网段上：自动再试不替用户换网——除非这一轮本来就在经蓝牙向它要（蓝牙里
            // 听到它起的头、试投到点换过去的），那就再要一遍。
            if round.asksAgainOverBluetooth { return askTheCarAgain(round) }
            return endTheRetryRound(why: "not_on_network")
        }
        // 起不来的（没有登记这一种接收端、一种内容源都没有）：没有一次投屏可等，到此为止。
        guard active != nil else { return endTheRetryRound(why: "not_started") }
        publish()
    }

    /// 自动再试到点，最近没成的是经蓝牙向车机要的那一步：再要一遍，算这一轮的一次。点名要这一轮替的那一台；
    /// 蓝牙里听到它起头的那一轮照样记成听到起的。
    private func askTheCarAgain(_ given: RetryRound) {
        var round = given
        let key = carKey(of: round)
        // 用户点起头的那一轮里再要，照他点的那一回许退；自动起头的那一轮不许。
        guard let ask = askCarAndWait(named: key, mayStandIn: round.startedByUser) else {
            return endTheRetryRound(why: "not_started")
        }
        let waited = "\(max(0, environment.runtime.clock.now().nanos &- round.failedAt.nanos) / 1_000_000)"
        round.silence()
        retryTickets += 1
        round.ticket = retryTickets
        round.done += 1
        round.stage = .asking
        round.asksAgainOverBluetooth = false
        retryRound = round
        environment.runtime.note(
            "cast.retry", ["state": "started", "n": "\(round.done)", "via": "bluetooth", "waitedMs": waited])
        // 这一轮里有过一次投屏的，留在快照里的那一次跟着记上试过几次；没有过的（听到它、头一回就没要到）
        // 留着的是更早的事，不动它。
        if round.lastCast != 0 { state.lastEnding?.automaticRetries = round.done }
        askTheCarAutomatically(
            ask, about: round.peer, after: round.lastCast, heardAs: round.beganHeard ? key : nil)
    }

    /// 自动再试到点，最近没成的那一次是带着热点去连的、到收场都没在网络上认出车机，它此刻也不在清单里：带着
    /// 同一组再走一遍——请手机连它的热点、在那个网络上找它、浏览不出声就试连（`castJoining` 的那条路）。照
    /// 自动的算；算在起头时知道的那一台名下。
    private func joinAgain(_ given: RetryRound, with joining: RetryRound.Joining) {
        var round = given
        guard environment.allowsBluetoothCast, joining.sink == state.selectedReceiverProtocol else {
            return endTheRetryRound(why: "not_started")
        }
        let waited = "\(max(0, environment.runtime.clock.now().nanos &- round.failedAt.nanos) / 1_000_000)"
        round.silence()
        retryTickets += 1
        round.ticket = retryTickets
        round.done += 1
        round.stage = .casting
        retryRound = round
        environment.runtime.note(
            "cast.retry", ["state": "started", "n": "\(round.done)", "via": "join", "waitedMs": waited])
        let peer = DiscoveredPeer(
            id: "bluetooth", name: joining.name, sinkID: joining.sink, origin: .bluetooth)
        beginJoining(
            peer, joining.wifi, savingIt: joining.cameOverBluetooth || joining.typed,
            carWasHeard: joining.carWasHeard, for: round.carID, automatic: true, becauseHeard: false,
            typed: joining.typed)
        guard active != nil else { return endTheRetryRound(why: "not_started") }
        publish()
    }

    /// 清单刚变过：自动再试到了点、正等着的那一台在不在里面了。
    private func retryIfTheCarAppeared() {
        guard let round = retryRound, round.stage == .searching, !inBackground,
            retryTarget(of: round) != nil
        else { return }
        retryNow()
    }

    /// App 退到后台：自动再试的闹钟撤掉（在后台不试）。那一轮留着，回到前台接着办。
    private func retryPauses() {
        guard var round = retryRound, round.timer != nil || round.tick != nil else { return }
        round.silence()
        retryRound = round
        environment.runtime.note("cast.retry", ["state": "paused"])
    }

    /// App 回到前台：等着再试的接着数（已经过了点的当场试），等那一台出现的从头等一个时限。
    private func retryResumes() {
        guard let round = retryRound, round.timer == nil else { return }
        switch round.stage {
        case .waiting(let due):
            environment.runtime.note("cast.retry", ["state": "resumed"])
            let left = due.nanos &- environment.runtime.clock.now().nanos
            guard left > 0 else { return retryNow() }
            state.autoRetry?.step = .waiting(secondsLeft: Self.wholeSeconds(left))
            armTheRetryTimer()
            publish()
        case .searching:
            environment.runtime.note("cast.retry", ["state": "resumed"])
            // 回到前台那一下清单刚清空、等着重报（没在投的时候退后台，找车机是停了的）：从头等一个时限，它一报
            // 上来就试（`retryIfTheCarAppeared`）。
            armTheRetryTimer()
        case .asking, .casting:
            break
        }
    }

    /// 自动再试的那一轮到此为止，没投上（试完了还不成、等不到那一台、碰上再试也一样的原因、蓝牙那一路没要到）：
    /// 这一台按着不再自动连——不然它每在网络上闪一下就又是一轮。按十分钟，从这一轮收场的这一刻算起，到点
    /// 放开（`letGoOfWhatHasLastedLongEnough`）；最后那一次是要用户先做点什么才好得了的原因没成的，照那个
    /// 原因按到用户动手（见 `autoConnectHeldOffFor`）。留在快照里的是最后没成的那一次（带着已经再试过几次）。
    private func endTheRetryRound(why: String, because reason: CastFailure.Reason? = nil) {
        guard var round = retryRound else { return }
        round.silence()
        retryRound = nil
        if let reason {
            environment.runtime.note(
                "cast.retry",
                ["state": "gave_up", "why": why, "reason": "\(reason)", "tried": "\(round.done)"])
        } else {
            environment.runtime.note(
                "cast.retry", ["state": "gave_up", "why": why, "tried": "\(round.done)"])
        }
        let key = ReceiverInterfaceSize.key(for: retryTarget(of: round) ?? round.peer)
        if let held = autoConnectHeldOffFor, held.receiver == key {
            // 最后没成的那一次已经把它按上了：原因照它的，十分钟从这一轮收场算起。
            holdOffAutoConnect(for: key, why: held.why)
        } else if holdOffs.why(for: key) == nil {
            holdOffAutoConnect(for: key, why: round.reason)
        }
        // 上面按的是没成的那一台的键——蓝牙里暂定的那一台按不到真车头上；这一轮替的那一台另记一笔，蓝牙里
        // 听到它也歇十分钟。
        afterAnAttemptForACarCameToNothing(carKey(of: round))
        // 这一轮里一次投屏都没有过的（蓝牙里听到它、每一回都没要到）：留在快照里的是更早的事，不动它。
        if round.lastCast != 0 { state.lastEnding?.automaticRetries = round.done }
        state.autoRetry = nil
        publish()
    }

    private func sessionReported(_ report: SessionReport, number: Int) async {
        guard var session = active, session.number == number else { return }
        if case .sourceActivity(let activity) = report {
            // 不算编排器的回报：它开始之前内容源就可能报，声音的对账不能因此提前。
            guard session.sourceActivity != activity else { return }
            session.sourceActivity = activity
            // 手机这一通里有没有把声音交给投屏：快照里的声音那一项跟着说（`SessionAudio.Absence.phoneSendsNone`）。
            session.audio.phoneWithholds(activity.phoneWithholdsAudio)
            active = session
            // 蓝牙一键开投还在等手机连上车机的 Wi‑Fi：内容源说手机连进来了，网络就算到位。
            if activity.phoneHasConnected { thePhoneHasJoinedTheCarWiFi(castNumber: number) }
            watchTheProbe(activity, castNumber: number)
            state.session = snapshot(of: session)
            publish()
            return
        }
        var wasStreaming = false
        if case .streaming = session.progress.phase { wasStreaming = true }
        let wasConnected = Self.isConnected(session.progress.phase)
        switch report {
        case .progress(let event):
            session.progress.apply(event)
        case .firstPicture:
            session.progress.pictureArrived()
        case .audio(let output):
            session.audio.report(output)
        case .format(let format):
            session.progress.formatChanged(format)
        case .presence(let presence):
            session.progress.presenceChanged(presence)
        case .pace(let pace):
            fellBehind(pace, in: session)
        case .microphone(let hasMicrophone):
            // 按接收端记下，下一次给它造内容源时带上。和记着的一样就不写；变了记一笔（不带是哪一台）。
            if microphones.remember(hasMicrophone, of: session.progress.peer) {
                environment.runtime.note(
                    "cast.receiver.microphone", ["n": "\(number)", "has": hasMicrophone ? "1" : "0"])
            }
        case .identity(let identity):
            theReceiverSaidWhoItIs(identity, in: &session)
        case .sourceActivity:
            break
        }
        if case .streaming = session.progress.phase, !wasStreaming {
            if !session.remembered {
                // 出了画面才算「用过」：记下它，下次自动连。
                session.remembered = true
                if memory.remember(session.progress.peer) {
                    state.lastReceiver = memory.lastUsed()
                    state.lastReceiverEndpoint = session.progress.peer.id
                    state.receivers.setLastUsed(state.lastReceiver)
                }
                rememberTheCar(session.progress.peer)
                // 这一台出了画面：它名下存着的「不自动连」不作数了（上一次为什么没成已经是旧事）。
                let key = ReceiverInterfaceSize.key(for: session.progress.peer)
                releaseHold(on: key, by: "picture")
                // 只按在内存里的那一个也一样。用户点的那一次开始时就放开了；自动的这一次（局域网那一路没投成、
                // 换到蓝牙投上的）到这里才放——不放的话它下回出现就再也不自动连，直到重开 App。
                if autoConnectHeldOffFor?.receiver == key { autoConnectHeldOffFor = nil }
                // 「蓝牙里听到它先不自己去」的那一格也一样（这一轮里头几遍没要到、没投成时记的）：它出了画面，
                // 那是旧事。不清的话人十分钟里下车再上车，听到了也不自己起。
                heardStartsThatFailed[key] = nil
                if let carID = session.carID { heardStartsThatFailed[carID] = nil }
                // 自动再试的那一轮投上了：到此结束，之后再没成从头算。
                if let round = retryRound {
                    retryRound = nil
                    environment.runtime.note("cast.retry", ["state": "succeeded", "tried": "\(round.done)"])
                }
                // 蓝牙一键开投的那一次：平常在网络上找到车机的那一下就记了（`locateTheCarOnItsWiFi`），到这里
                // 已经没有要记的；没经过那一步的在这里补上。手机一直没连上那个网络、没找到车机的不记。
                if let wifi = session.wifiToSave {
                    session.wifiToSave = nil
                    saveBluetoothWiFi(wifi, for: session.progress.peer)
                }
            }
            // 连成功的端点每次都记（重连后地址可能换了）。
            memory.rememberAddress(of: session.progress.peer)
        }
        // 出着画面的格式也记（刚出画面的那一刻、出着画面时接收端中途换了格式的那一刻）：下一次投这一台，
        // 内容源可以在连上它之前就按这个尺寸准备。
        if case .streaming(let format) = session.progress.phase, session.rememberedFormat != format {
            session.rememberedFormat = format
            memory.rememberFormat(format, of: session.progress.peer)
            // 这一台的像素也记给「界面大小」那一页（没有稳定身份的按协议记一份，所以不和上面那一句合并）。
            if interfaceSizes.rememberPixels(
                width: format.width, height: format.height, of: session.progress.peer)
            {
                state.interfaceSizes = interfaceSizes.all()
            }
        }
        active = session
        // 连着的那条会话没了：从这一刻起等它回来有期限；连回来了期限作废。
        let isConnected = Self.isConnected(session.progress.phase)
        if wasConnected, !isConnected { receiverWentAway(number) }
        if isConnected {
            castEndedForReceiverReturn()
            active?.receiverLostAt = nil
            active?.receiverLostOnTheWall = nil
        }
        state.session = snapshot(of: session)
        publish()
    }

    /// 这一次投屏在快照里的样子。
    private func snapshot(of session: ActiveSession) -> SessionSnapshot {
        var snapshot = SessionSnapshot(
            peer: session.progress.peer, source: session.sourceID,
            phase: session.progress.phase, reconnects: session.progress.reconnects,
            throughput: session.probe.reading(), audio: session.audio.snapshot,
            presence: session.progress.presence, sourceActivity: session.sourceActivity)
        snapshot.joinWait = joinWait(of: session)
        return snapshot
    }

    /// 这一次投屏此刻是不是正等着手机连上车机的热点：是的话已经等了几秒（往下取整）、最多等几秒。
    private func joinWait(of session: ActiveSession) -> JoinWait? {
        guard joiningCarWiFi?.number == session.number else { return nil }
        let waited = environment.runtime.clock.now().nanos &- session.startedAt.nanos
        return Self.joinWait(waited: TimeSpan(nanos: waited))
    }

    /// 等了这么久在界面上是几秒：往下取整；不超过上限——内容源那一头的时限比这一次投屏开始晚挂一点，
    /// 进程被冻住再醒来读数也会一下跳过去，不让界面写出「（31 / 30 秒）」。
    static func joinWait(waited: TimeSpan) -> JoinWait {
        let limit = Int(bluetoothJoinLimit.nanos / 1_000_000_000)
        let seconds = Int(max(0, waited.nanos) / 1_000_000_000)
        return JoinWait(elapsedSeconds: min(seconds, limit), limitSeconds: limit)
    }

    /// 等手机连上车机热点的那一段，每秒把快照里「已经等了几秒」更新一次（`SessionSnapshot.joinWait`）。等到了、
    /// 这一次投屏没了就不再挂下一只闹钟；这一次收场时挂着的那一只跟着取消（`endNow`、`sessionEnded`）。
    private func joinWaitTicks(_ number: Int) {
        // App 在后台时不报：界面不画，每秒推一份快照只是白做比对。回到前台当场补一份、接着报（`joinWaitResumes`）。
        guard !inBackground, active?.number == number, joiningCarWiFi?.number == number else { return }
        active?.joinWaitTimer = environment.runtime.clock.schedule(after: .seconds(1)) { [weak self] in
            Task { await self?.joinWaitTicked(number) }
        }
    }

    /// 「等手机连上车机的热点」那一段到此为止（等到了，或者认出来本来就在它的网上）：每秒报数的那只闹钟撤掉，
    /// 快照里那个数当场拿掉——不然界面上还写着「（17 / 30 秒）」，直到下一次别的事来刷快照。
    private func joinWaitIsOver() {
        guard joiningCarWiFi != nil else { return }
        joiningCarWiFi = nil
        active?.joinWaitTimer?.cancel()
        active?.joinWaitTimer = nil
        guard let session = active, state.session?.joinWait != nil else { return }
        state.session = snapshot(of: session)
        publish()
    }

    /// App 回到前台：正等着手机连上车机热点的，那个数当场补到现在、接着每秒报。
    private func joinWaitResumes() {
        guard let session = active, joiningCarWiFi?.number == session.number, session.joinWaitTimer == nil
        else { return }
        state.session = snapshot(of: session)
        publish()
        joinWaitTicks(session.number)
    }

    /// App 退到后台：每秒报数的那只闹钟撤掉（那个数留在退后台那一刻，回来再补）。
    private func joinWaitPauses() {
        active?.joinWaitTimer?.cancel()
        active?.joinWaitTimer = nil
    }

    private func joinWaitTicked(_ number: Int) {
        guard active?.number == number else { return }
        active?.joinWaitTimer = nil
        // 到点的那一下 App 正好退到了后台：不报（回到前台补）。
        guard !inBackground, joiningCarWiFi?.number == number, let session = active else { return }
        state.session = snapshot(of: session)
        publish()
        joinWaitTicks(number)
    }

    /// 等内容源回答「为什么没出画面就结束了」最多这么久。
    static let sourceEndingAnswerLimit: TimeSpan = .seconds(2)

    /// 一次投屏开始时等保活起来，最多等这么久（平常是几十到几百毫秒的事）。
    static let keepAliveStartLimit: TimeSpan = .seconds(2)

    /// - Parameters:
    ///   - unfollowed: 这次投屏是因为接收端要的画面格式变了、内容源不能在投屏中途改才结束的
    ///     （编排器的 `unfollowedFormatChange`）。
    ///   - sourceEnding: 内容源没出画面就自己结束时，它自己说的原因；没问、它不知道时为 nil。
    ///   - interruption: 内容源出过画面之后自己结束、而且它说这不是正常结束时的原因；没问、是正常结束时为 nil。
    private func sessionEnded(
        number: Int, error: (any Error)?, unfollowed: SessionCoordinator.FormatChange? = nil,
        sourceEnding: ContentSourceEnding? = nil, interruption: ContentSourceInterruption? = nil
    ) {
        guard let session = active, session.number == number else { return }
        // 这个编号的投屏到此为止（下面要是为换格式重来，重来的那一次是新的编号）。
        session.probeTimer?.cancel()
        session.joinWaitTimer?.cancel()
        if let unfollowed, restart(session, for: unfollowed) { return }
        active = nil
        castEndedForPreview()
        castEndedForLiveStats()
        castEndedForReceiverReturn()
        environment.runtime.connectivity?.castUses(nil)
        stopLocating(castNumber: session.number, with: nil)
        keepAliveLane?.castDidEnd()
        environment.castEnded?()
        publishExperimentsToEnvironment()
        state.session = nil
        // 用户主动停止不走到这里：`stopCasting` 先把 `active` 清掉了，上面的 guard 就拦下了。
        var cause: SessionEnding.Cause
        // 出过画面之后和接收端的连接断了，连着重连到额度用完也没连上：这时为什么没连上（`gaveUp`）只进记录。
        var gaveUp: CastFailure?
        // `gaveUp` 是怎么来的：重连用完了（`retries`），还是内容源自己的时限先到了（`source`）。
        var gaveUpWhy = "retries"
        if error is ReceiverAskedToStop {
            // 接收端自己要求停的（司机在车机上退出了投屏、车机换了别的连接）：不是失败，不出失败卡。
            cause = .receiverAskedToStop
        } else if let error {
            let failure = CastFailure.diagnose(error, afterConnected: session.progress.isPastHandshake)
            if session.firsts.hasSeenPicture, Self.meansTheReceiverIsGone(failure.reason) {
                // 这一次投屏出过画面，之后只是连不上接收端了（用户下车回家、手机连上了家里的 Wi‑Fi，是最常见的
                // 收场）：和等到了期限是同一种结束，不算失败、不出失败卡。还没出过画面
                // 就连不上的照旧算失败。
                cause = .receiverDidNotReturn
                gaveUp = failure
            } else {
                cause = .failed(failure)
            }
        } else if !session.firsts.hasSeenPicture {
            // 内容源自己结束了，却一帧画面都没出过（只交过参数集也算没出过）：对用户来说这次投屏没成，
            // 不是「投完了」。源说得出原因的按它说的归，说不出的是笼统的「投屏内容未能开始」。
            cause = .failed(.sourceEndedBeforeFirstPicture(sourceEnding))
        } else if let interruption {
            // 出过画面，内容源自己结束了，而且它说是断掉的：不是「投完了」。
            let failure = CastFailure.sourceInterrupted(interruption)
            if interruption == .phoneDidNotReturn, !Self.isConnected(session.progress.phase) {
                // 内容源说「手机没再连回来」，而这一刻接收端本来就没连着（熄火下车：车机下电，手机也离开了它的
                // 网络）：和等车机等到了两分钟是同一种收场，不出失败卡——出过画面之后「等多久」只有控制器的
                // 两分钟说了算，内容源自己的 30 秒时限只是先到了。
                // 接收端连着、只是手机不回来的，照旧是失败。
                cause = .receiverDidNotReturn
                gaveUp = failure
                gaveUpWhy = "source"
            } else {
                cause = .failed(failure)
            }
        } else {
            cause = .sourceFinished
        }
        let seenAs = asItLooksWithoutTheCar(cause, session)
        cause = seenAs.cause
        keepWantingTheCarTheUserAskedFor(session, cause)
        state.lastEnding = SessionEnding(
            peer: session.progress.peer, source: session.sourceID, cause: cause,
            hotspotCameOverBluetooth: session.hotspotCameOverBluetooth,
            automaticRetries: retryRound?.done ?? 0)
        endedCar = (session.carID, session.route)
        // 一次投屏收了场：网络那一路从头数满一个窗口。投着的那一段别的车机没人去看；收场的那一下就说它们
        // 「未发现」，清单会在用户眼前整片改口。
        networkSearchCountsAgain()
        noteEnd(of: session, cause: cause, gaveUp: gaveUp, why: gaveUpWhy, was: seenAs.was)
        if cause == .receiverDidNotReturn { rearmAfterTheReceiverDidNotReturn(session.progress.peer) }
        idleBeginsIfDisarmed()
        // 再连只会得到同样的结果的那几种，这台再出现时不自动去连，直到用户自己动手（点它，或者改好 Wi‑Fi 点
        // 保存）：车机的投屏软件没激活的；这一次根本没开始成的（填错了 Wi‑Fi、手机没来连……）——后一种里填错
        // Wi‑Fi 的每试一次都把手机踢下车机的网络一次，车机跟着下线、二十来秒后又出现，自动连就成了没完没了的
        // 一圈。不是要用户先做点什么的原因只按十分钟（见 `autoConnectHeldOffFor`）。
        if case .failed(let failure) = cause,
            failure.reason == .receiverNotActivated || failure.reason.meansCastNeverStarted
        {
            let key = ReceiverInterfaceSize.key(for: session.progress.peer)
            if let why = AutoConnectHoldOffs.Why(failure.reason, failingOn: session.progress.peer) {
                // 确定再试也一样的那两种：连同原因记着，到用户对这一台动手、它出了画面、App 从后台回到前台为止
                // （`releaseHold`、`openingTheAppLetsGoOfEveryHoldOff`）。给这一台存新的 Wi‑Fi 不经过「开始
                // 投屏」，所以这两种不记在 `autoConnectHeldOffFor` 上，只认这一份。
                holdOffs.hold(key, why: why)
                state.autoConnectHolds = holdOffs.all()
                environment.runtime.note("cast.auto.held", ["why": why.rawValue])
            } else {
                holdOffAutoConnect(for: key, why: failure.reason)
            }
        }
        // 接收端自己要求停的（在车机上退出了投屏）：人工断开，十分钟之内不自动连回去——它多半还在列表里、
        // 还接邀请，一连就把刚退出的投屏又拉回来（见 `manualDisconnect`）。不记 `cast.auto.held`（那一笔说的
        // 是「这一台不自动连」里存下来的那两种）：记录里看这一次的 `cast.end cause=receiverAskedToStop`。
        if cause == .receiverAskedToStop { disconnectedByHand(.receiverAskedToStop) }
        // 不是用户停的。结束时声音正被接收端别的音源占着的话记下来：接下来要是自动连上，那一次也先不出声。
        audioDisplacedAtLastEnding =
            session.audio.snapshot == .displaced
            ? (environment.runtime.clock.now(), environment.wallClock()) : nil
        // 没成的：该不该隔一会儿自动再试。不是没成的收场（车机自己要求停、等它等到了期限……）碰上自动再试的
        // 那一轮还在：那一轮到此为止。
        if case .failed(let failure) = cause {
            considerRetrying(
                after: failure, of: session.progress.peer, number: session.number,
                startedByUser: session.startedByUser, carID: session.carID,
                joining: joiningToRepeat(after: session))
            // 没有自动再试接着的：替清单里那一台起的这一次到此为止，蓝牙里听到它先不自己去
            // （`afterAnAttemptForACarCameToNothing`；那一轮收场时另记）。哪里都没露面的那一种不算——它之后
            // 被听到，正该自己去（`keepWantingTheCarTheUserAskedFor`）。
            if retryRound == nil, failure.reason != .carNotFound {
                afterAnAttemptForACarCameToNothing(session.carID)
            }
        } else if retryRound != nil {
            endTheRetryRound(why: "ended_otherwise")
        }
        publish()
        stopDiscoveryIfIdleInBackground()
    }

    /// 没成的这一次是带着热点去连的、到收场都没在网络上认出车机（还是蓝牙里暂定的那一台）：自动再试要带着
    /// 再走一遍的那几样（`RetryRound.joining`）。不是这一种为 nil。
    private func joiningToRepeat(after session: ActiveSession) -> RetryRound.Joining? {
        let peer = session.progress.peer
        guard peer.origin == .bluetooth, peer.identity == nil, let wifi = session.joinedWith
        else { return nil }
        return RetryRound.Joining(
            wifi: wifi, name: peer.name, sink: peer.sinkID,
            cameOverBluetooth: session.hotspotCameOverBluetooth,
            carWasHeard: session.carWasHeardOverBluetooth, typed: session.hotspotWasTyped)
    }

    /// 接收端要的画面格式变了，而内容源不能在投屏中途改（车载界面的源就是这样；车机换一档布局就会碰到）：
    /// 这不是失败。对同一台接收端、用同一种内容重新开始一次——新建的内容源按接收端现在要的格式出。
    /// 界面上这段时间是「正在连接」。
    ///
    /// 连着这样重来 `formatRestartLimit` 次、中间一帧画面都没出过，就不再试（返回 false，照常以失败结束）：
    /// 那多半是新格式内容源根本出不了，再试也是一样。
    private func restart(_ session: ActiveSession, for change: SessionCoordinator.FormatChange) -> Bool {
        let frames = session.probe.reading().totalFrames
        if session.firsts.hasSeenPicture { formatRestarts = 0 }
        let peer = session.progress.peer
        guard formatRestarts < Self.formatRestartLimit,
            let sink = environment.sinks.first(where: { $0.id == peer.sinkID }),
            let option = environment.sources.first(where: { $0.id == session.sourceID })
        else { return false }
        formatRestarts += 1
        environment.runtime.note(
            "cast.end",
            [
                "n": "\(session.number)", "cause": "formatChanged",
                "from": Self.describe(change.from), "to": Self.describe(change.to), "frames": "\(frames)",
                "afterMs": "\((environment.runtime.clock.now().nanos - session.startedAt.nanos) / 1_000_000)",
                "restart": "\(formatRestarts)",
            ])
        active = nil
        castEndedForReceiverReturn()
        nextSessionNumber += 1
        // 接收端现在要的像素记进它那一份：画面多大由上层指定的接收端，重新开始的这一趟直接从它起步
        // （不然又从默认尺寸起步，观众连回来再报一遍，再重来一次）。
        if interfaceSizes.rememberPixels(width: change.to.width, height: change.to.height, of: peer) {
            state.interfaceSizes = interfaceSizes.all()
        }
        // 声音正被接收端别的音源占着的话，重新开始的这一次也先不出声（和自动连上时一样）。
        run(
            option, to: peer, via: sink, number: nextSessionNumber,
            startedBy: "format", carriesAudio: session.carriesAudio,
            inheritsDisplacedAudio: session.audio.snapshot == .displaced,
            receiverSaidNight: session.source.receiverDayNight, probing: session.withoutCredentials,
            probeSettled: session.probeSettled, allowsWiFiSwitch: session.allowsWiFiSwitch)
        // 还是那一次投屏：谁起的、到点要不要向车机要，照原来的（`run` 按 `startedBy` 填的是「format」）。手机还没
        // 连进来就重来的，新的内容源说「那一句发出去了」时重新掐 3 秒；已经连进来过的不再掐。
        active?.startedByUser = session.startedByUser
        active?.asksCarWhenTheProbeTimesOut = session.asksCarWhenTheProbeTimesOut
        // 在后台重来的：保活那一问按新的编号再记一笔（进后台时问的那一笔记在上一个编号下，读记录的人
        // 在新编号下找不到）。
        if inBackground { askKeepAliveInBackground(castNumber: nextSessionNumber) }
        publish()
        return true
    }

    private static func describe(_ format: NegotiatedFormat) -> String {
        "\(format.width)x\(format.height)@\(format.fps) \(format.videoCodec)"
    }

    /// 这一次投屏结束了，记一笔：怎么结束的、内容源一共交出过多少帧画面、从开始到现在多久。
    ///
    /// - Parameter gaveUp: 结束方式是「接收端没有再连回来」、而且是重连的额度用完了才收的时候，最后一次为什么
    ///   没连上；等到了期限才收的没有它。
    /// - Parameter why: `gaveUp` 给了的时候它是怎么来的（记进 `why=`）。
    private func noteEnd(
        of session: ActiveSession, cause: SessionEnding.Cause, gaveUp: CastFailure? = nil,
        why: String = "retries", was: CastFailure.Reason? = nil
    ) {
        let now = environment.runtime.clock.now()
        let frames = "\(session.probe.reading().totalFrames)"
        let after = "\((now.nanos - session.startedAt.nanos) / 1_000_000)"
        let number = "\(session.number)"
        switch cause {
        case .stoppedInApp:
            environment.runtime.note(
                "cast.end", ["n": number, "cause": "stoppedInApp", "frames": frames, "afterMs": after])
        case .sourceFinished:
            environment.runtime.note(
                "cast.end", ["n": number, "cause": "sourceFinished", "frames": frames, "afterMs": after])
        case .receiverAskedToStop:
            environment.runtime.note(
                "cast.end", ["n": number, "cause": "receiverAskedToStop", "frames": frames, "afterMs": after])
        case .receiverDidNotReturn:
            // 从连着的那条会话没了算起等了多久：程序的钟和墙上的钟里大的那个（手机睡着时程序的钟不走）。
            let byClock = session.receiverLostAt.map { (now.nanos - $0.nanos) / 1_000_000 } ?? 0
            let byWall = session.receiverLostOnTheWall.map {
                Int64(environment.wallClock().timeIntervalSince($0) * 1000)
            }
            let waited = "\(max(byClock, byWall ?? 0))"
            if let gaveUp {
                environment.runtime.note(
                    "cast.end",
                    [
                        "n": number, "cause": "receiverDidNotReturn", "why": why, "frames": frames,
                        "afterMs": after, "waitedMs": waited, "reason": "\(gaveUp.reason)",
                        "detail": gaveUp.detail,
                    ])
            } else {
                environment.runtime.note(
                    "cast.end",
                    [
                        "n": number, "cause": "receiverDidNotReturn", "why": "limit", "frames": frames,
                        "afterMs": after, "waitedMs": waited,
                    ])
            }
        case .failed(let failure):
            // `lan` / `ble`：没成的这一次车机露没露面（在网络上找到过、蓝牙里听到过）。两样都是 0 的、原因
            // 属于「热点连不上、等不来车机」那一类的，`reason` 记成 `carNotFound`，原来的原因另记在 `was` 里
            // （`detail` 照原样：内容源说的是卡在哪一步）。
            let seen = whereTheCarWas(during: session)
            let (lan, ble) = (seen.onNetwork ? "1" : "0", seen.overBluetooth ? "1" : "0")
            if let was {
                environment.runtime.note(
                    "cast.end",
                    [
                        "n": number, "cause": "failed", "stage": "\(failure.stage)",
                        "reason": "\(failure.reason)", "was": "\(was)", "detail": failure.detail,
                        "frames": frames, "afterMs": after, "lan": lan, "ble": ble,
                    ])
            } else {
                environment.runtime.note(
                    "cast.end",
                    [
                        "n": number, "cause": "failed", "stage": "\(failure.stage)",
                        "reason": "\(failure.reason)", "detail": failure.detail, "frames": frames,
                        "afterMs": after, "lan": lan, "ble": ble,
                    ])
            }
        }
    }

    // MARK: 设置与诊断

    /// 到现在为止登记过几次「开始 / 停止 / 到此为止」。用例拿它确认某一下点按已经登记上了，再往下摆先后
    /// （「停止」登记上之后才放行卡着的收尾，之类）——登记是那一下调用里当场做的头一件事，可调用什么时候
    /// 轮到跑，从外面看不出来。
    var intentsSoFar: Int { intent }

    /// 「投屏时传输声音」改了。对下一次投屏生效：正投着的那一遍不动——要不要接管手机的声音是开投那一下定的
    /// （内容源向手机报没报声音、接收端请没请车机切到蓝牙音乐），中途改不了；它的快照照旧说开投时的样子，
    /// 设置页据此说「下次投屏生效」。还没开投、排着队等上一次收尾的那一台，快照里跟着开关变：轮到它开投时读的
    /// 就是这个新值。
    private func audioSettingChanged() {
        guard active == nil, state.session != nil, queued != nil else { return }
        // （先算出来再写：直接写在赋值右边的话，读 `state` 和改 `state.session` 是同时的，运行时会判冲突。）
        let audio = audioBeforeConnecting
        state.session?.audio = audio
        publish()
    }

    public func updateSettings(_ settings: CastSettings) async {
        var settings = settings
        // 投屏进行中（含排着队等上一次收尾的）不换投屏协议：这一项照旧，别的照改。进度只画在选定协议的
        // 那一行上，所以正在投的那一次必须一直属于选定的协议；界面上这一项这时是灰的。
        if state.session != nil {
            settings.preferredReceiverProtocol = state.settings.preferredReceiverProtocol
        }
        let audioChanged = settings.sendsAudio != state.settings.sendsAudio
        let previousProtocol = state.selectedReceiverProtocol
        // 分辨率上限变了：自己定尺寸的接收端下一次谈成的画面跟着变，记着的格式都不作数了。留着的话
        // 内容源会按旧尺寸先起一通，再停掉重来。
        if settings.resolution != state.settings.resolution { memory.forgetFormats() }
        let changedExperiments = settings.experiments.changed(from: state.settings.experiments)
        state.settings = settings
        state.selectedSource = Self.selectedSource(settings, among: environment.sources)
        state.selectedReceiverProtocol = Self.selectedReceiverProtocol(settings, among: environment.sinks)
        settingsStore.save(settings)
        if !changedExperiments.isEmpty {
            publishExperimentsToEnvironment()
            Self.noteExperiments(settings.experiments, at: "changed", to: environment.runtime)
        }
        publish()
        // 投屏协议改了当场改找新的那一种；别的设置（「投屏时传输声音」在内）对下一次投屏生效。
        var stopsAskingTheCar = false
        if state.selectedReceiverProtocol != previousProtocol {
            // 正经蓝牙向车机要着热点的那一回是替原来那一种协议要的：叫停（见 `HotspotFlow.stopAsking`）。
            stopsAskingTheCar = automaticAsk != nil || fetchingFirst != nil || bluetoothAskIsFor != nil
            if case .working = bluetoothNow { stopsAskingTheCar = true }
            receiverProtocolChanged()
        }
        if audioChanged { audioSettingChanged() }
        // 叫停那一句要等，排在最后：等的工夫里别的事进得来，这一次要改的都已经改完。
        if stopsAskingTheCar { await environment.hotspotFlow?.stopAsking?() }
    }

    /// 把此刻应该生效的实验开关送进外部盒子（`CastEnvironment.experimentsChanged`）：
    /// - 未在投屏（`active == nil`）：全部以 `state.settings.experiments` 为准；
    /// - 投屏进行中（`active != nil`）：冻住表里所有 `.nextCast` 项不送新值，其余项照常当场送进盒子；等本次投屏
    ///   收场再一并放行。
    private func publishExperimentsToEnvironment() {
        let next: ExperimentChoices
        if active != nil {
            next = publishedExperiments.merging(state.settings.experiments, where: { $0.effect != .nextCast })
        } else {
            next = state.settings.experiments
        }
        guard !next.changed(from: publishedExperiments).isEmpty else { return }
        publishedExperiments = next
        environment.experimentsChanged?(publishedExperiments)
    }

    /// 用户在设置里改了一样要重新找接收端的东西（换投屏协议）：把自动连的膛
    /// 退干净。要退两样：`autoConnectArmed`，和欠着的那一次「重新找时上膛」（`rearmsWhenDiscoveryRestarts`——上一次是
    /// 等接收端等到了点收的场、那一行还留在列表里时记下的）。只退前一样的话，紧接着的 `startDiscovery` 头一件事就照
    /// 后一样把膛上回去，车机一重新报上来 App 就自己投了（实跑到过：出画 → 断网满两分钟收场 →
    /// 网回来 → 拨「逐个地址找」）。
    ///
    /// 之后靠「闲够久」重新上膛（`idleSinceDisarmed` 从这一刻算起），或者那一台真的下线再上线：下次上车照旧
    /// 自动连。
    private func disarmBecauseSettingsChanged() {
        autoConnectArmed = false
        rearmsWhenDiscoveryRestarts = false
        idleBeginsIfDisarmed()
    }

    /// 「实验功能」那一组拨成了什么，记一笔（见 `CastEnvironment.experimentsChanged`）。
    private static func noteExperiments(
        _ choices: ExperimentChoices, at moment: String, number: Int? = nil, to runtime: RuntimeEnv
    ) {
        let summary = choices.summary()
        if summary.isEmpty, moment != "changed" { return }
        let on = summary.isEmpty ? "-" : summary.joined(separator: ",")
        if let number {
            runtime.note("experiments.on", ["at": moment, "n": "\(number)", "on": on])
        } else {
            runtime.note("experiments.on", ["at": moment, "on": on])
        }
    }

    /// 选投屏协议（接收端的种类）。不认识的忽略；投屏进行中不生效（先停止投屏再改）。
    public func selectReceiverProtocol(_ id: SinkID) async {
        guard environment.sinks.contains(where: { $0.id == id }) else { return }
        var settings = state.settings
        settings.preferredReceiverProtocol = id.raw
        await updateSettings(settings)
    }

    private static func selectedReceiverProtocol(
        _ settings: CastSettings, among sinks: [any ProjectionSink]
    ) -> SinkID? {
        sinks.first(where: { $0.id.raw == settings.preferredReceiverProtocol })?.id ?? sinks.first?.id
    }

    /// 换了投屏协议（这时没有在投的）：原来那一种的寻找停掉，它的接收端、问题和上一次投屏的结局从快照里
    /// 拿掉；正找着接收端的话改找新的这一种。
    ///
    /// 换完之后「上次用的接收端出现就自动连」先不算数：用户是在设置里挑协议，不是要开始投——新的这一种里
    /// 正好有上次用的那台时，不能他一换就自己投上去（真机上出过）。
    /// 要投他自己点；那台下线再上线、或者重新打开 App，照旧自动连。
    private func receiverProtocolChanged() {
        disarmBecauseSettingsChanged()
        state.receivers.keepOnly(state.selectedReceiverProtocol)
        state.scansForReceivers = Self.scanner(for: state.selectedReceiverProtocol, in: environment) != nil
        // 上一次投屏的结局（含失败）是原来那一种的：换了协议就不再提它——首页上没有它的行，「重试」也够不着它。
        if let ending = state.lastEnding, ending.peer.sinkID != state.selectedReceiverProtocol {
            state.lastEnding = nil
        }
        if let awaited = state.awaitedReceiver, awaited.peer.sinkID != state.selectedReceiverProtocol {
            stopAwaiting(noting: "cancelled")
        }
        theUserTookOver(why: "protocol")
        // 没在找的时候（界面不在前台）只是记下，不因此开始找；`startDiscovery` 自己会先停掉原来那一种的。
        if discoveryWanted { startDiscovery() } else { publish() }
    }

    /// 选内容源，对下一次投屏生效（正在进行的投屏不受影响）。不认识的源忽略。
    public func selectSource(_ id: SourceID) async {
        guard environment.sources.contains(where: { $0.id == id }) else { return }
        var settings = state.settings
        settings.preferredSource = id.raw
        await updateSettings(settings)
    }

    private static func selectedSource(_ settings: CastSettings, among sources: [SourceOption]) -> SourceID? {
        sources.first(where: { $0.id.raw == settings.preferredSource })?.id ?? sources.first?.id
    }

    // MARK: 系统的媒体键

    /// 系统的媒体键（方向盘的蓝牙 AVRCP、锁屏、耳机线控）→ 车载界面：转成一次多媒体键送进正在投的那一路。
    ///
    /// 声音随投屏送到车机（不经车机蓝牙音乐）时，车机不把方向盘的切歌键交给投屏这条连接：按键到的是手机，
    /// 由系统派给「正在播放」的那个 App。投屏期间那个 App 就是本 App（保活的那段静音拿着播放会话），
    /// App 不接这些系统媒体键的话，按下去就没有任何一件事发生——这正是「声音不走蓝牙时切不了歌」的样子。
    ///
    /// 送到内容源之后走的是车机自己按键的同一条路（`InputEvent.key` → 车载界面一侧的多媒体键）。
    /// 没在投、或者这一路已经断了时不送，返回 false。
    @discardableResult
    public func sendMediaKey(_ key: KeyEvent.Key) async -> Bool {
        guard let session = active, Self.isConnected(session.progress.phase) else { return false }
        environment.runtime.note(
            "cast.mediaKey",
            ["press": "\(key)", "audio": session.audio.leftToPhone ? "phone" : "cast"])
        await session.source.inject(.key(KeyEvent(key)))
        return true
    }

    // MARK: 手机上的预览

    /// 两次「因为预览出现而要关键帧」之间至少隔这么久：界面刷新时预览那一块会接连出现、消失几下，
    /// 不能每一下都让手机出一个关键帧——每要一次，手机是把编码器整个拆了重建（读系统日志读到的，
    /// 重建 38–84 毫秒不出帧，之后码率控制从头来），接收端那边的画面要糊一下。
    static let previewKeyframeInterval: TimeSpan = .seconds(2)

    /// 手机上的预览看到的画面：订上就是「看得见」，流被丢弃、取它的任务被取消就是「看不见」。
    ///
    /// - 订上之后头一个到的一定是带齐参数集的关键帧。码流走到一半时订上的，控制器替它向内容源要**一次**
    ///   关键帧；`previewKeyframeInterval` 之内不要第二次——上一次要来的那个还没到的话它到了大家都接得上，
    ///   已经过去了而有人没赶上的话，到时限再替他要。之后不定时要。
    /// - 跟不上就丢到下一个关键帧（每位最多排 `PreviewTap.backlog` 帧），投屏那一路不等它。这样停住的不当场
    ///   替它要；停满 `previewStallLimit` 还没等到才要一次，这一种 `previewStallAskInterval` 之内最多一次。
    /// - 一次投屏结束时给一个 `.cleared`；投着的时候接收端断了重连、为换画面尺寸重新开始的那一趟不给
    ///   （停在最后一帧）。
    /// - 没人订时投屏那一路上不为它拷贝画面。
    ///
    /// 只管送帧，界面放不放预览（设置里的开关、App 在不在前台）是界面那一层的事。
    public nonisolated func previewEvents() -> AsyncStream<PreviewEvent> {
        previewTap.subscribe { [weak self] midStream in
            // 订上的那一刻码流还没出过画面：头一帧本来就是关键帧，不用要。
            guard midStream else { return }
            Task { await self?.askPreviewKeyframeIfAViewerNeedsOne() }
        }
    }

    /// 有预览是码流走到一半时订上的、还没等到关键帧，而且正在投：向内容源要一个——新订上的人只能从关键帧起看，
    /// 不要的话要等到手机自己出下一个（车载界面很久才出一个）。离上一次要还不到 `previewKeyframeInterval`
    /// 就先不要，到时限再来看一次：那时还有人在等（上一次要来的那个他没赶上）才要。
    ///
    /// 接收端没连着的时候（在重连、在等网络）不要：这时候向手机要关键帧，手机白白重建一次编码器，而接收端
    /// 一连上编排器本来就会要一个，等着的预览跟着就接上了。
    private func askPreviewKeyframeIfAViewerNeedsOne() async {
        previewKeyframeChecks += 1
        guard let session = active, Self.isConnected(session.progress.phase),
            previewTap.hasViewerWaitingForARequestedKeyframe
        else { return }
        let clock = environment.runtime.clock
        let now = clock.now()
        if let last = previewKeyframeAskedAt {
            let since = now.nanos - last.nanos
            if since < Self.previewKeyframeInterval.nanos {
                guard previewKeyframeRetry == nil else { return }
                let wait = TimeSpan(nanos: Self.previewKeyframeInterval.nanos - since)
                previewKeyframeRetry = clock.schedule(after: wait) { [weak self] in
                    Task { await self?.previewKeyframeRetryDue() }
                }
                return
            }
        }
        previewKeyframeAskedAt = now
        environment.runtime.note("cast.preview.keyframe", ["n": "\(session.number)", "why": "appeared"])
        await session.source.inject(.keyframeRequest)
    }

    private func previewKeyframeRetryDue() async {
        previewKeyframeRetry = nil
        await askPreviewKeyframeIfAViewerNeedsOne()
    }

    /// 「有没有预览在等关键帧、该不该替它要」控制器看过几回了（预览半路出现一回、到时限再看一回）。看过 =
    /// 那一回要不要已经定了，要的话那一笔已经记了。用例拿它确认预览出现的那一下控制器已经看过，再往下
    /// 摆先后（比如这才让接收端连回来）——预览是界面那头当场出现的，控制器什么时候轮到看，从外面看不
    /// 出来；让出去多少步都只是猜。
    var previewKeyframeChecksSoFar: Int { previewKeyframeChecks }

    /// 预览跟不上、被丢到下一个关键帧之后，停住满这么久还没等到关键帧，才替它向内容源要一次。
    /// 不当场要：要一次，车机那块屏要糊 0.7–2.3 秒，它排在手机上的预览前面；多半这当中别处会要来
    /// 一个（亿连清队、新来的观众），预览跟着就接上了。
    static let previewStallLimit: TimeSpan = .seconds(3)
    /// 「因为预览停住而要关键帧」两次之间至少隔这么久。预览出现时要的那一种不算在内（那一种照旧按
    /// `previewKeyframeInterval`）。
    static let previewStallAskInterval: TimeSpan = .seconds(30)

    /// 预览那一头自己丢了帧、在等关键帧（显示层来不及画的时候当场丢——它一直在取，取帧口看不出它停着）。
    /// 界面在**刚转入**等关键帧的那一下叫一声；等来的关键帧又没接住的话再叫一声。之后和取帧口自己看到的
    /// 停住同一套规矩：停满 `previewStallLimit` 还没有关键帧经过才替它要一次，`previewStallAskInterval` 之内
    /// 最多一次，两种共用这个额度。不要拿「退订再订」来代替——那算一次出现，会当场要。
    public nonisolated func previewFellBehind() {
        previewTap.viewerFellBehind()
    }

    /// 预览那一头要收起了，为什么（界面在要退订的那一下说一声）。只是记一笔 `cast.preview.hide why=…`：
    /// 订的人走了的那一笔（`cast.preview state=hidden`）是取帧口记的，它只看得到「取它的任务被取消了」，
    /// 为什么走只有界面知道；两笔谁先谁后说不准，读记录时拿时刻对（前后一秒之内）。缺这一笔时，
    /// 预览收起从日志里分不出是用户碰了屏还是别的原因。
    ///
    /// 预览上正按着的手指也在这一下替它放开（`previewStoppedOperating()`）：收起来之后界面再也送不来「抬起」。
    public nonisolated func previewWillHide(_ why: PreviewHideReason) {
        previewStoppedOperating()
        environment.runtime.note(
            "cast.preview.hide", ["why": why.rawValue, "viewers": "\(previewTap.viewerCount)"])
    }

    /// 在手机的预览上直接操作：把预览上的一下触摸送进正在投的这一次，和接收端屏幕上的触摸进同一条队，
    /// 同一时刻只让一头操作——先按下的那一头，到它的手指全抬起为止（`SessionCoordinator.previewTouch(_:)`）。
    /// 位置是画面里的比例（整幅画面，按内容自己的方向），原样送给内容源；只看、还是操作，是界面自己的事，
    /// 这里不记。
    ///
    /// 不等、哪个线程都能叫：界面在触摸回调里直接叫，叫的先后就是送进去的先后。看返回值知道落到了哪里：
    /// 按下得到 `.receiverIsOperating` 是接收端那一头正在操作（这一次触摸整段作废）；没在投、还没出画、
    /// 已经收场是 `.notCasting`，不留着以后再发。内容源收不收触摸这里不知道，不收的照送、它自己不理。
    public nonisolated func previewTouch(_ touch: TouchEvent) -> PreviewTouchOutcome {
        previewTouches.current?.previewTouch(touch) ?? .notCasting
    }

    /// 预览那一头不操作了（切回只看、点了完成、换了横竖）：它还按着的手指各补一个「取消」，操作权让出来。
    /// 没有手指按着、没在投时什么都不做。预览收起（`previewWillHide(_:)`）、这一次投屏收场、为换画面格式
    /// 重新开始，都不用界面来叫：前两种控制器自己叫，后一种（连同投屏自己结束的）编排器收尾时放开。
    public nonisolated func previewStoppedOperating() {
        previewTouches.current?.previewStoppedOperating()
    }

    /// 停住的预览该不该要关键帧了：最早停住的那一位停满了 `previewStallLimit`、离上一次为这种事要满了
    /// `previewStallAskInterval`、而且它现在接得住（排着的有空位，或者正干等着——根本没在取的不替它要）。
    /// 时候没到就挂一个到点再看的闹钟；没有人停着、接不住的，什么都不做（它开始取了取帧口会再说一声）。
    ///
    /// 取帧口每说一声、每个闹钟到点都往一条队里送一声（`previewStallLooks`），队里一件一件来这里看；看的是
    /// 取帧口此刻的账（谁停着、从什么时候起），所以几声并成一眼、上一回留下的闹钟都不会让它早要。
    ///
    /// 这一眼自己不等任何东西（当场看完、该挂的闹钟挂上、该记的记了）：
    /// - 真要去要关键帧的那一下另起一个任务送给内容源，这一眼不等它——内容源那一头卡住的话，等它会把
    ///   队里后面的每一眼（包括下一次投屏的）都堵住。那个任务没人取消、没人等：它只是把「要一个关键帧」
    ///   交给定下这一眼时在投的那个内容源，这一次投屏已经收了的话那个内容源已经停了，交过去什么都不发生。
    /// - 投屏收场不来管这条队（「停止」不排在它后面）：闹钟由 `castEndedForPreview` 撤掉；排着还没看的那
    ///   几声轮到时这一次投屏已经不在了，下面头一句就回去了。
    private func considerAskingForAStalledPreview() {
        previewStallCheck?.cancel()
        previewStallCheck = nil
        // 接收端没连着的时候不要（同上：它一连上就会有一个关键帧，停住的预览跟着接上）。
        guard let session = active, Self.isConnected(session.progress.phase),
            let stalledAt = previewTap.earliestStallThatCouldResume
        else { return }
        let clock = environment.runtime.clock
        let now = clock.now()
        var due = stalledAt.adding(Self.previewStallLimit)
        if let last = previewStallAskedAt { due = max(due, last.adding(Self.previewStallAskInterval)) }
        guard now >= due else {
            previewStallCheck = clock.schedule(after: TimeSpan(nanos: due.nanos - now.nanos)) {
                [weak looks = previewStallLooks] in looks?.lookAgain()
            }
            return
        }
        previewStallAskedAt = now
        // 这个关键帧，这当中出现的预览也接得上：它们那一种的时限从这一刻起算。
        previewKeyframeAskedAt = now
        environment.runtime.note("cast.preview.keyframe", ["n": "\(session.number)", "why": "stalled"])
        // 要来的那个没到、或者到的时候它又排满了：到下一次允许的时刻再看一次。
        previewStallCheck = clock.schedule(after: Self.previewStallAskInterval) {
            [weak looks = previewStallLooks] in looks?.lookAgain()
        }
        let source = session.source
        Task { await source.inject(.keyframeRequest) }
    }

    /// 「去看一眼停住的预览」送过的每一声都看过了，手上也没有正在看的。用例拿它确认该看的都看完了（拨钟让
    /// 闹钟响的那一下，那一声是当场送进队里的），再断言「没去要」——让出去多少步、读一次快照都只是猜。
    nonisolated var previewStallLooksAreSettled: Bool { previewStallLooks.isSettled }

    /// 这一次投屏没了：预览清屏，等着到点再要关键帧的那两个闹钟也撤掉，「上一回替预览要关键帧是什么时候」
    /// 也不再记着——两种时限（`previewStallAskInterval` 的 30 秒、`previewKeyframeInterval` 的 2 秒）都是每次
    /// 投屏从头算。
    ///
    /// 这两个时限护的是手机那只编码器（每要一次它拆了重建、接收端糊一下）。停了再投是另一条码流、编码器本来
    /// 就是新起的，上一次投屏里要过没要过和它无关；留着的话，停止后 30 秒之内再投、预览又正好停住，要干等到
    /// 上一次那 30 秒满。2 秒那一种一样的道理，一起清：留一个清一个，说不出为什么不一样。
    ///
    /// 只在这一次投屏真的没了的时候来这里。投着的时候接收端断了重连、为换画面尺寸重新开始的那一趟不来
    /// （还是同一次投屏、同一只编码器或者紧接着的那一只）：时限照旧管着，不然接收端抖几下就能让手机连着
    /// 重建编码器。
    private func castEndedForPreview() {
        previewKeyframeRetry?.cancel()
        previewKeyframeRetry = nil
        previewStallCheck?.cancel()
        previewStallCheck = nil
        previewStallAskedAt = nil
        previewKeyframeAskedAt = nil
        previewTap.clear()
    }

    // MARK: 等接收端回来的期限

    /// 投着的时候和接收端的连接断了，最多等这么久；还连不回来就把这一次投屏正常收了（用户
    /// 下车不点停止时，App 不能一直占着后台、一直请手机回来。实车上出过：下车后一直停在「等待网络恢复」，
    /// 直到用户自己点停止）。
    static let receiverReturnLimit: TimeSpan = .seconds(120)

    /// 一次投屏此刻是不是连着接收端（连上了在等第一帧、出着画面）。
    private static func isConnected(_ phase: SessionPhase) -> Bool {
        switch phase {
        case .starting, .streaming: return true
        case .connecting, .reconnecting, .waitingForLink: return false
        }
    }

    /// 出过画面之后以这种原因结束的，是「接收端不在了、连不上」：连不上、不应答、连接断了。
    /// 别的是真出了问题，照旧算失败、照旧告诉用户——被拒绝、没激活、格式谈不拢、编码器、协议不对……，还有
    /// 「答应了邀请却不连回来」：那是接收端就在跟前、还在应答，只是它以为上一条会话还连着，用户在车机上
    /// 退出再打开投屏应用就好了，这句话得让他看到。
    private static func meansTheReceiverIsGone(_ reason: CastFailure.Reason) -> Bool {
        switch reason {
        case .receiverUnreachable, .receiverNotResponding, .connectionLost:
            return true
        case .receiverDidNotCallBack, .localNetworkPermissionDenied, .localPortInUse, .rejectedByReceiver,
            .receiverNotActivated,
            .formatNotSupported, .encoderUnavailable, .protocolViolation, .contentDidNotStart,
            .phoneDidNotConnect, .carPlayNotOffered, .accessoryLinkNotOpened, .identityRejected,
            .stalledAfterPhoneConnected, .phoneHasNoLocalNetwork, .identityMissing, .identityUnreadable,
            .wifiNameMismatch, .wifiCredentialsFailed, .wifiRejoinTimedOut, .wifiRejoinedWithoutConnection,
            .phoneDidNotConnectOnHotspot, .phoneDidNotReturn, .carNotFound,
            .unknown:
            return false
        }
    }

    /// 连着的那条会话没了（断了在重连、在等网络回来，或者内容源让它先歇着）：从这一刻起算期限。已经在算的
    /// 不重算——一次次重连不上、网络断了又通，都还是「没连回来」。头一次连上之前不归这里管（那有它自己的
    /// 时限和重试额度）。
    private func receiverWentAway(_ number: Int) {
        guard receiverReturnTimer == nil else { return }
        // 断的那一刻手机的个人热点开没开、Wi‑Fi 还在不在（车机记着手机的热点时会转去
        // 连它而把投屏拆掉——读记录的人要看得出这一回是不是那一种）。地址当场重读一遍。
        let addresses = environment.localAddresses?.currentAddresses() ?? state.localAddresses
        localAddressesAre(addresses)
        environment.runtime.note(
            "cast.drop",
            [
                "n": "\(number)",
                "hotspot": Self.personalHotspotIsOn(among: addresses) ? "1" : "0",
                "wifi": addresses.contains { $0.interfaceName == "en0" && $0.kind == .lan } ? "1" : "0",
            ])
        active?.receiverLostAt = environment.runtime.clock.now()
        active?.receiverLostOnTheWall = environment.wallClock()
        receiverReturnRound += 1
        let round = receiverReturnRound
        receiverReturnTimer = environment.runtime.clock.schedule(after: Self.receiverReturnLimit) {
            [weak self] in
            Task { await self?.receiverReturnLimitDue(number, round: round) }
        }
    }

    /// 连回来了，或者这一次投屏没了：期限作废。
    private func castEndedForReceiverReturn() {
        receiverReturnTimer?.cancel()
        receiverReturnTimer = nil
    }

    /// 到期限了：还是没连着的话，这一次投屏到此为止——内容源停、保活停，记成「接收端没有再连回来」，不算
    /// 失败。自动连接的规矩不动：这台接收端下线再出现（或者 App 回到前台重新找到它）照旧自动连。
    private func receiverReturnLimitDue(_ number: Int, round: Int) async {
        // 闹钟已经不作数了的（连回来过；或者回到前台时按墙上的钟先收了，见下）晚到的这一下不算。光看「现在
        // 挂没挂着闹钟」不够：撤闹钟撤不回一声已经响了的——它响的那一刻接收端正好连回来（闹钟撤了）、紧接着
        // 又断了（新挂一只，从头算），晚一步才到这里的这一声看到的是「挂着、没连着」，会把刚开始的这一轮当场
        // 收掉。所以到点的那一声带着轮次来，不是现在这一轮的不算。
        guard round == receiverReturnRound, receiverReturnTimer != nil, let session = active,
            session.number == number, !Self.isConnected(session.progress.phase)
        else { return }
        receiverReturnTimer = nil
        guard let mine = decideTheReceiverDidNotReturn(session) else { return }
        await carryOutTheReceiverDidNotReturn(mine)
    }

    /// 回到前台的那一步先看一眼：等接收端是不是**早就过了期限**——App 被系统挂起的时候到点的闹钟不响，手机
    /// 睡着时程序的钟也不走，所以两只钟都看（程序的钟、墙上的钟），任一只过了就算。过了就当场定下「到此为止」，
    /// 不等那只闹钟：闹钟要是在回前台**之后**才响，收场时 App 已经在前台，照规矩「到点的那一刻不连、等下一次
    /// 回前台」，人就在车上却不自动连（熄火下车再上车，两种先后都要连得上）。在这里定下，
    /// 紧跟着的「欠着就重新找」（`applicationWillEnterForeground`）就接得上。
    ///
    /// 没过期限的不动（接着等，等满为止）；墙上的钟被往回拨了的算没过；一幅画面都没出过的不归期限管，也不动。
    private func endTheCastIfTheReceiverHasBeenAwayPastTheLimit() {
        guard let session = active, receiverReturnTimer != nil, !Self.isConnected(session.progress.phase),
            let lostAt = session.receiverLostAt, let lostOnTheWall = session.receiverLostOnTheWall
        else { return }
        let limit = Self.receiverReturnLimit.nanos
        let byClock = environment.runtime.clock.now().nanos &- lostAt.nanos
        let byWall = environment.wallClock().timeIntervalSince(lostOnTheWall) * 1_000_000_000
        guard byClock >= limit || byWall >= Double(limit) else { return }
        guard let mine = decideTheReceiverDidNotReturn(session) else { return }
        // 当场那一半就在这一步里做完（这一次投屏从这一句起不在了，结束那一笔记的是这里定的结局）；另起的
        // 任务只管等收尾做完、收完补看一眼。回前台这一步不等收尾：这一步随后还要当场重新找，而且界面上的
        // 操作是排着队做的，等收尾会把紧跟着的点按堵在后面。用户在收尾的工夫里动了手的，`mine` 不再是最新
        // 的那一下，那个任务到那儿就不往下做。
        endNow(session, cause: .receiverDidNotReturn)
        Task { [weak self] in await self?.carryOutTheReceiverDidNotReturn(mine) }
    }

    /// 定下「接收端没有再连回来，这一次到此为止」，当场把该占的占住，返回占的那个号；收尾交给
    /// `carryOutTheReceiverDidNotReturn`。期限只管出过画面的：一幅画面都还没出就断了的不在这里收（不能把一次
    /// 根本没成的投屏说成「已自动结束」）——它照旧等下去，由内容源自己的时限、重连的额度把它以失败收掉，和
    /// 「出过画面之后连不上才不算失败」是一个口径；这时返回 nil。
    private func decideTheReceiverDidNotReturn(_ session: ActiveSession) -> Int? {
        guard session.firsts.hasSeenPicture else { return nil }
        // 结束时声音正被接收端别的音源占着的话记下来：接下来要是自动连上，那一次也先不出声（不是用户停的）。
        audioDisplacedAtLastEnding =
            session.audio.snapshot == .displaced
            ? (environment.runtime.clock.now(), environment.wallClock()) : nil
        intent += 1
        // 上面那一句把在它之前占的位都作废了，排着队等着开投的那一台跟着清掉。等着的那一台出现时控制器当场占了位
        // （`claim`）、它另起的那个任务还没轮到，这一步正好插在中间的话，那个任务醒来看到自己作废就走了，没人
        // 再清它——收场的那一下快照照它摆上一行「正在连接」，其实什么都没在连，一直留在首页上。
        queued = nil
        // 「下次它出现要能自动连上」在决定收场的这一刻就定下，不留到收尾做完之后：收尾要一会儿（内容源挂断
        // 手机、会话告别），这一会儿里 App 要是正好回到前台（熄火下车之后 App 被系统挂起的话，这只两分钟的
        // 闹钟就是在回到前台的那一下才到点的——两件事几乎总是撞在一起），回前台的那一下得已经知道「欠着一次
        // 重新找」，好当场重新找、上膛（`applicationWillEnterForeground`）。留到收尾之后才定的话，那一下发现
        // 还开着、什么都不做；收尾做完 App 已经在前台，发现也不会再停——留下的旧行一直留着，人就在车上、
        // App 就在前台，却不自动连（门禁挤着跑撞到过，`testACarThatNeverLeftTheList…`
        // 等满 30 秒）。用户在收尾的工夫里动了手（点了停止、点了投）的，各自那一步照旧把它作废。
        rearmAfterTheReceiverDidNotReturn(session.progress.peer)
        return intent
    }

    /// 把定下的「到此为止」做完：收尾，收完补看一眼。`mine` 不再是最新的那一下（收尾的工夫里用户动了手）就
    /// 不再往下做。
    private func carryOutTheReceiverDidNotReturn(_ mine: Int) async {
        await quiesce(mine, cause: .receiverDidNotReturn)
        // 收尾的那一会儿里它要是正好又出现了，那一下没连成（收尾没做完什么都开始不了）：收完了补看一眼。
        // 没下线过、也没重新找过的不会在这里被连上——自动连接要它下线过（或者重新找过）才算数。
        if mine == intent {
            autoConnectIfAUsedCarIsListed()
            publish()
        }
        stopDiscoveryIfIdleInBackground()
    }

    /// 「接收端没有再连回来」收场之后，下次它出现要能自动连上（下车 → 再上车是主路）。
    /// 自动连要它「下线过」才算数，可这一种收场里它不一定有下线的那一下：
    /// - 这一刻它不在列表里：已经下线了，当场上膛（多半早就上着了）；
    /// - 还在列表里：是留下的旧行，或者它真在、只是连不上——**不当场上膛**（那样会立刻对着旧行再投一次、
    ///   换来一张失败卡），记下来，等下一次重新开始找、列表清空时上膛；旧行自己过期、被拿掉的那一下照老规矩
    ///   也会上膛。
    /// 只管上次用的那一台。
    private func rearmAfterTheReceiverDidNotReturn(_ peer: DiscoveredPeer) {
        guard let last = memory.lastUsed(), last.matches(peer) else { return }
        if state.receivers.row(matching: last) == nil {
            autoConnectArmed = true
        } else {
            // 投屏中途若曾下线又重现（如换地址），`autoConnectArmed` 可能已被置为 true；此刻它仍在列表里且刚连了两分钟
            // 都连不上，清掉免得收尾后立刻对着这一行再投一次换来失败卡。
            autoConnectArmed = false
            rearmsWhenDiscoveryRestarts = true
        }
    }

    // MARK: 给人看的实时状态

    /// 两份实时状态之间隔这么久。
    static let liveStatsInterval: TimeSpan = .seconds(1)

    /// 正在投的这一次此刻的状态（码率、帧率、送了多少、丢了多少、积着多少、声音哪几路在出声），给人看的。
    /// 订上 = 在看；流被丢弃、取它的任务被取消 = 不看了。
    ///
    /// - 有人订着而且正在投：头一位订上的那一下先给一份，之后每 `liveStatsInterval` 一份（每位只留最新的）；
    ///   已经有人在看时再订上的等下一份（不到一秒），不为他多读一次。没在投不出；投屏开始了自己接着出
    ///   （开始之后满一个间隔出头一份）。
    /// - 没人订的时候不挂闹钟、不去问接收端——这些数不算。App 退到后台由界面退订（和预览一样）。
    /// - 只是读现成的计数，不为它多拷画面或声音，不往现场记录里记（每秒一笔会把记录冲掉）。
    /// - 这些数只给人看：控制器不拿它做任何判断。
    public nonisolated func liveStats() -> AsyncStream<LiveStats> {
        liveStatsHub.subscribe { [weak self] in
            Task { await self?.liveStatsWatchersChanged() }
        }
    }

    /// 有人订上了、有人走了：该出的话当场出一份并挂上闹钟；没人看了把闹钟撤掉。
    private func liveStatsWatchersChanged() async {
        guard liveStatsHub.hasWatchers else {
            liveStatsTimer?.cancel()
            liveStatsTimer = nil
            return
        }
        guard liveStatsTimer == nil else { return }
        await publishLiveStats()
    }

    /// 出一份，再挂下一次的闹钟。没人订、没在投就到此为止（有人订上、投屏开始时再来）。
    private func publishLiveStats() async {
        liveStatsTimer?.cancel()
        liveStatsTimer = nil
        guard liveStatsHub.hasWatchers, let session = active else { return }
        liveStatsTimer = environment.runtime.clock.schedule(after: Self.liveStatsInterval) { [weak self] in
            Task { await self?.liveStatsTimerDue() }
        }
        // 接收端那一头的数和麦克风要去问编排器（另一个 actor）；问回来这一次投屏还在才出。
        let sink = await session.coordinator.sinkLiveStats
        let microphone = await session.coordinator.microphoneUplink
        guard let now = active, now.number == session.number else { return }
        let reading = now.probe.reading()
        var video = LiveStats.Video(
            bitsPerSecond: reading.bitsPerSecond, framesPerSecond: reading.framesPerSecond)
        // 尺寸是谈成的那个格式的：出着画面、或者连上了在等第一帧时才有。
        switch now.progress.phase {
        case .starting(let format), .streaming(let format):
            video.width = format.width
            video.height = format.height
        case .connecting, .reconnecting, .waitingForLink:
            break
        }
        let transport = sink.map {
            LiveStats.Transport(
                framesSent: $0.videoFramesSent, framesDropped: $0.videoFramesDropped,
                queueClears: $0.queueClears, backlog: $0.backlog, backlogClearsAt: $0.backlogClearsAt)
        }
        liveStatsHub.publish(
            LiveStats(
                video: video, transport: transport,
                audio: LiveStats.Audio(
                    state: now.audio.snapshot, lanes: now.audioLanes.reading(), microphone: microphone),
                viewers: sink?.viewers))
    }

    private func liveStatsTimerDue() async {
        liveStatsTimer = nil
        await publishLiveStats()
    }

    /// 一次投屏开始了：有人订着实时状态的话，从现在起每 `liveStatsInterval` 一份。
    private func castStartedForLiveStats() {
        guard liveStatsHub.hasWatchers, liveStatsTimer == nil else { return }
        liveStatsTimer = environment.runtime.clock.schedule(after: Self.liveStatsInterval) { [weak self] in
            Task { await self?.liveStatsTimerDue() }
        }
    }

    /// 这一次投屏没了：不再出实时状态（闹钟撤掉；订着的人留着，下一次投屏开始接着给他）。
    private func castEndedForLiveStats() {
        liveStatsTimer?.cancel()
        liveStatsTimer = nil
    }

    // MARK: 画面节奏现场记录

    /// 接收端说它跟不上内容源出画面的速度了：记一笔 `cast.pace` 留作现场排查线索，一次投屏只认头一回。
    /// 这一次投屏照常送，不自己降帧率，也不再按车机持久保存或展示到界面。
    private func fellBehind(_ pace: SinkPace, in session: ActiveSession) {
        guard case .fallingBehind(let why, let takenPerSecond) = pace, !fellBehindInThisCast else { return }
        fellBehindInThisCast = true
        // 那时画面是每秒多少幅：出着画面的那个格式说的；这一刻没在出画面就认这一次投屏记过的格式，
        // 再没有才按这一次开始时的全局上限——不读「现在」的上限，用户可能刚改过。
        var frameRate = session.rememberedFormat?.fps ?? session.frameRateCap
        if case .streaming(let format) = session.progress.phase { frameRate = format.fps }
        environment.runtime.note(
            "cast.pace",
            [
                "n": "\(session.number)", "state": "behind", "fps": "\(frameRate)", "cause": "\(why)",
                "takenPerSecond": "\(takenPerSecond)",
            ])
    }

    /// 给这一台接收端单独选「车载界面大小」；nil 是改回「自动」（每台各选各的，没有全局的那一条默认）。
    /// 对下一次投屏生效。
    /// 按协议加稳定身份记；没有稳定身份的（车机浏览器的接收页、手填的地址）同一种协议共用一份。
    ///
    /// 扫描到的车机不记（`ReceiverInterfaceSize.isKept`）：记一笔 `receiver.not_kept what=dpi why=scanned`。
    public func setInterfaceSize(_ choice: InterfaceSizeChoice?, for peer: DiscoveredPeer) {
        guard ReceiverInterfaceSize.isKept(peer) else {
            environment.runtime.note("receiver.not_kept", ["what": "dpi", "why": "scanned"])
            return
        }
        guard interfaceSizes.setChoice(choice, for: peer) else { return }
        state.interfaceSizes = interfaceSizes.all()
        publish()
    }

    /// 设置指定车机的「自动连接」开关（默认开）。关着 = 它出现时不自动投，别的都不变。
    ///
    /// 从关拨到开的那一下，它要是一台用过的车机（投出过画面的）、此刻就在清单里、没在投：当场连，不等它下
    /// 一次出现——拨开就是说「要自动连」。人工断开之后的十分钟里、没成之后按着的时候不连（满了十分钟的这一下放开）；要先填
    /// Wi‑Fi、拿不出证书的那几种照旧不连（`autoConnectIfAUsedCarIsListed`）。
    ///
    /// 从开拨到关的那一下：由自动连起头的那一轮「没成之后自己接着办」当场取消，见
    /// `callOffWhatAutoConnectBegan`。正投着的不动。
    public func setCarAutoConnect(_ enabled: Bool, for receiverKey: String) async {
        guard carAutoConnect.set(enabled, for: receiverKey) else { return }
        state.carAutoConnect = carAutoConnect.all()
        environment.runtime.note("car.auto_connect", ["enabled": enabled ? "1" : "0"])
        var stopsAskingTheCar = false
        if enabled {
            autoConnectNowThatItIsSwitchedOn(receiverKey)
        } else {
            stopsAskingTheCar = callOffWhatAutoConnectBegan(for: receiverKey)
        }
        publish()
        // 经蓝牙向车机要到一半的也停（见 `HotspotFlow.stopAsking`）：不停的话那一头要到了热点照样回来开投。
        if stopsAskingTheCar { await environment.hotspotFlow?.stopAsking?() }
    }

    /// 这一台的「自动连接」此刻是不是关着。蓝牙里暂定的那一台没有自己的键：起头时知道是替哪一台起的（`carID`：
    /// 蓝牙里听到它、控制器自己去要的那一种，带着它名下存着的热点去连的那一种）照那一台认，不知道的照上次
    /// 用的那一台认。
    private func autoConnectIsOff(for peer: DiscoveredPeer, knownAs carID: String? = nil) -> Bool {
        if peer.origin == .bluetooth, peer.identity == nil {
            if let carID { return !state.autoConnects(for: carID) }
            guard let last = memory.lastUsed(), last.sinkID == peer.sinkID.raw else { return false }
            return !state.autoConnects(
                for: ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity))
        }
        return !state.autoConnects(for: ReceiverInterfaceSize.key(for: peer))
    }

    /// 这一台的「自动连接」从开拨到关：**由自动连起头的**那一轮「没成之后自己接着办」当场取消——等着再试的、
    /// 等它出现的、控制器自己正经蓝牙向车机要热点的——不然开关关了，排着的那一下照样自己投起来。记一笔
    /// `cast.retry state=cancelled why=switched_off`。
    ///
    /// **用户自己点起头的**那一轮不归开关管，照旧试：开关管的是「它出现时自不自动投」，他点的那一下是他要投。
    /// 正投着的不动（这一轮里再试的那一遍正投着的也算）：它要是也没成，不再接着试（`considerRetrying`）。
    ///
    /// 蓝牙里听到它、控制器自己正向它要热点的那一回（`startTheCarHeardOverBluetoothIfItShould`）也是自动起的头，
    /// 没有「再试的那一轮」：一样当场不算数，蓝牙那一头叫停。
    ///
    /// - Returns: 蓝牙那一头正替这一轮要着热点，要叫停（由叫的那一处去叫：那一句要等）。
    private func callOffWhatAutoConnectBegan(for receiverKey: String) -> Bool {
        if retryRound == nil, automaticAsk != nil, automaticAskIsFor == receiverKey {
            automaticAskCalledOff = automaticAsk
            automaticAsk = nil
            automaticAskIsFor = nil
            state.autoRetry = nil
            return true
        }
        // 起头时知道是替哪一台办的那一轮照它认；不知道的照没成的那一台认。
        guard let round = retryRound, !round.startedByUser, round.stage != .casting,
            round.carID.map({ $0 == receiverKey })
                ?? CarDataRegistry.peer(
                    retryTarget(of: round) ?? round.peer, belongsTo: receiverKey,
                    lastReceiver: state.lastReceiver)
        else { return false }
        let asking = round.stage == .asking
        if asking {
            automaticAskCalledOff = automaticAsk
            automaticAsk = nil
        }
        state.autoRetry = nil
        cancelTheRetryRound(why: "switched_off")
        return asking
    }

    private func autoConnectNowThatItIsSwitchedOn(_ receiverKey: String) {
        guard !usedCarsListed(only: receiverKey).isEmpty, active == nil, teardown == nil, queued == nil
        else { return }
        letGoOfWhatHasLastedLongEnough()
        // 关着的那一段里记过的「为什么没连」翻篇：下面这一眼为什么不连（还在十分钟里的）重新记一笔。
        autoConnectSkipNoted = nil
        if manualDisconnect == nil {
            autoConnectArmed = true
            idleSinceDisarmed = nil
        }
        // 只看拨开的这一台：清单里另有用过的车机也不借这一下去连它们。
        autoConnectIfAUsedCarIsListed(only: receiverKey)
    }

    /// 这一台是不是正在删的那几台里的（`deletingCars`：等钥匙串回话的那一下）。
    private func isDeleting(_ peer: DiscoveredPeer) -> Bool {
        deletingCars.contains { key in
            CarDataRegistry.peer(peer, belongsTo: key, lastReceiver: state.lastReceiver)
        }
    }

    /// 整组删除指定车机：先删钥匙串热点密码（失败则立刻停止、其余数据不动并记一笔，返回 false）；
    /// 热点删成后再清全部名下保存数据（屏幕 DPI、自动连接开关、核对身份摘要、上次连接记录、连过端点与热点网段等），
    /// 并叫停控制器正为它办的蓝牙要热点 / 自动重试。正投着或正连着这一台时不给删，返回 false。
    @discardableResult
    public func deleteCar(receiverKey: String) async -> Bool {
        guard !deletingCars.contains(receiverKey) else { return false }
        let deletedLastReceiver: RememberedReceiver? =
            state.lastReceiver.flatMap {
                ReceiverInterfaceSize.key(sinkID: $0.sinkID, identity: $0.identity) == receiverKey ? $0 : nil
            }
        let isLastUsed = deletedLastReceiver != nil
        func belongsToDeletedCar(_ peer: DiscoveredPeer) -> Bool {
            CarDataRegistry.peer(peer, belongsTo: receiverKey, lastReceiver: deletedLastReceiver)
        }
        if let active, belongsToDeletedCar(active.progress.peer) {
            return false
        }
        if let session = state.session, belongsToDeletedCar(session.peer) {
            return false
        }
        // 这一次是替这一台起的、还在暂定的那一台上（带着热点去连、没在网络上认出车机）：也是正连着它。
        if let active, active.progress.peer.identity == nil, active.carID == receiverKey {
            return false
        }
        if pendingJoin?.carID == receiverKey {
            return false
        }
        // 在任何 await 之前同步立起「正在删」标记：等待钥匙串返回期间点它或自动连它都不起。
        deletingCars.insert(receiverKey)
        defer { deletingCars.remove(receiverKey) }
        var endpoints: [String] = []
        if isLastUsed, let endpoint = state.lastReceiverEndpoint { endpoints.append(endpoint) }
        for row in state.receivers.rows where ReceiverInterfaceSize.key(for: row.peer) == receiverKey {
            endpoints.append(row.peer.id)
        }
        if let lastEnding = state.lastEnding,
            ReceiverInterfaceSize.key(for: lastEnding.peer) == receiverKey
        {
            endpoints.append(lastEnding.peer.id)
        }

        // 先删持久化数据（首位为钥匙串热点）：失败即停，内存状态与其余数据均不动，返回 false。
        guard await carRecords.delete(receiverKey: receiverKey, endpoints: endpoints) else {
            environment.runtime.note("car.deleted", ["ok": "0", "failed": "wifi"])
            return false
        }

        // 替删掉的这一台经蓝牙要着热点的那一回（点表里它那一行、蓝牙里听到它自己去的——不一定是上次用的那
        // 一台）：不算数了，蓝牙那一头叫停。不然要到了照样带着热点回来开投，投的是一台刚删掉的车机。
        let askingForIt = bluetoothAskIsFor == receiverKey
        let asking = (isLastUsed && (automaticAsk != nil || fetchingFirst != nil)) || askingForIt
        if bluetoothAskFailed?.carID == receiverKey { bluetoothAskFailed = nil }
        // 自动再试的那一轮是替删掉的这一台办的（等着再试、等它出现——不一定是上次用的那一台）：作废。不然到点
        // 照样再试，要的、连的是一台刚删掉的车机。起头时知道是替哪一台的照它认，不知道的照没成的那一台认。
        let retryingIt =
            retryRound.map { round in
                round.carID.map { $0 == receiverKey }
                    ?? belongsToDeletedCar(retryTarget(of: round) ?? round.peer)
            } ?? false
        // 「听到它先不自己去」「没听到收场、听到了放一回」「被后台收掉、回前台接着要」这几格是记在它名下的：
        // 跟着清。
        heardStartsThatFailed[receiverKey] = nil
        if waitsToBeHeard == receiverKey { waitsToBeHeard = nil }
        if usersAsk?.key == receiverKey { usersAsk = nil }
        if isLastUsed {
            // 上面那一步是等着的。等的工夫里另一台出了画面、成了上次用的：记着的已经是那一台了，它的不清——删掉的
            // 不是它。照开头那一眼清的话，快照里没有上次用的、清单里没有一行标着，存储里却记着那一台，到下一次
            // 出画面或者重开 App 才对上。
            let stillTheLastUsed =
                state.lastReceiver.map {
                    ReceiverInterfaceSize.key(sinkID: $0.sinkID, identity: $0.identity) == receiverKey
                } ?? true
            if stillTheLastUsed {
                state.lastReceiver = nil
                state.lastReceiverEndpoint = nil
                state.receivers.setLastUsed(nil)
                // 人工断开那一格是记在它名下的：跟着清。没有上次用的那一台了，也就没有可自动连的。
                forgetTheManualDisconnect()
            }
            theUserTookOver(why: "deleted")
        } else if let awaited = state.awaitedReceiver?.peer,
            belongsToDeletedCar(awaited)
        {
            theUserTookOver(why: "deleted")
        } else if askingForIt || retryingIt {
            theUserTookOver(why: "deleted")
        }
        // 正等着它重新出现的（改好热点、点了保存接着重试的那一种），或者等到了点还留在首页上的那一项：删掉的
        // 就是它，当场不等了、那一项拿掉。不然它一出现照「等到了」开投，投的是一台刚删掉的车机。
        if let awaited = state.awaitedReceiver?.peer, belongsToDeletedCar(awaited) {
            stopAwaiting(noting: "cancelled")
        }
        if let lastEnding = state.lastEnding, belongsToDeletedCar(lastEnding.peer) {
            state.lastEnding = nil
        }
        let tentativeKey = deletedLastReceiver.map {
            ReceiverInterfaceSize.key(sinkID: $0.sinkID, identity: nil)
        }
        if let held = autoConnectHeldOffFor,
            held.receiver == receiverKey || (tentativeKey != nil && held.receiver == tentativeKey)
        {
            autoConnectHeldOffFor = nil
        }
        state.interfaceSizes = interfaceSizes.all()
        holdOffs.release(receiverKey)
        state.autoConnectHolds = holdOffs.all()
        state.carAutoConnect = carAutoConnect.all()
        state.carWiFiSaves += 1
        carsTable = rememberedCars.all()
        reloadCarMarks()
        environment.runtime.note("car.deleted", [:])
        publish()
        if asking { await environment.hotspotFlow?.stopAsking?() }
        return true
    }

    /// 重新读一次本机地址（连上或断开热点之后调）。
    public func refreshLocalAddresses() {
        let addresses = environment.localAddresses?.currentAddresses() ?? []
        guard addresses != state.localAddresses else { return }
        localAddressesAre(addresses)
        publish()
    }

    /// 此刻的发送读数，只读：不改快照、不推给界面（界面退到后台时只为诊断里的汇总读）。
    /// 没在投为 nil。
    public func throughputReading() -> ThroughputMeter.Reading? {
        active?.probe.reading()
    }

    /// 刷新发送速率的读数。界面按自己的节拍调（比如每秒一次）；没在投时什么都不做。
    public func refreshThroughput() {
        guard let session = active else { return }
        let reading = session.probe.reading()
        guard state.session?.throughput != reading else { return }
        state.session?.throughput = reading
        publish()
    }

    private func publish() {
        refreshCarList()
        updates.yield(state)
    }

    // MARK: 配件证书的情形

    /// 界面导入、更换或者移除配件证书**真的成了**之后叫。重读一遍；此刻拿得出来的话，上一次要是因为证书没
    /// 投成（`identityMissing` / `identityUnreadable` / `identityRejected`），那一次结局清掉、它留在内存里的
    /// 「这一台不自动连」放开（记一笔 `cast.auto.released by=identity`）——让它没成的那个原因，用户刚刚处理过了，
    /// 界面不该接着叫他「请重新导入」。然后补看一眼自动连（上次用的接收端就在列表里、只因为没有证书没连的，
    /// 这一下连它），发快照。
    ///
    /// 按「界面叫了这一句」算，不按「状态变了」算：状态前后都是「已导入」（把一套过期的换成了新的、把同一套
    /// 重新导了一遍）也清。清掉之后不替用户重试——要不要接着投是界面的事。移除之后拿不出来了的，什么都不清，
    /// 只是状态变了发快照。正投着的那一次不受影响（它用的是开头拿到的那一套）。没接这件事的什么都不做。
    ///
    /// - Parameter thenCasting: 界面紧接着就要自己开投（用户是从失败那里点进去换证书的，存好接着投那一台）。
    ///   给 true 的话这里不补看自动连：不然上次用的那一台正好上着膛时，这一下先自动连起半下，紧跟着又被界面
    ///   那一下停掉重来——接收端白被邀请一回。
    public func accessoryIdentityChanged(thenCasting: Bool = false) {
        let changed = rereadAccessoryIdentity(lettingGoOfTheHold: false)
        guard state.accessoryIdentity?.isUsable == true else {
            if changed { publish() }
            return
        }
        if let reason = state.lastEnding?.failure?.reason,
            Self.isLeftByTheIdentity(reason, orRejected: true)
        {
            state.lastEnding = nil
        }
        releaseTheHoldLeftByTheIdentity(orRejected: true)
        if !thenCasting { autoConnectIfAUsedCarIsListed() }
        publish()
    }

    /// 只是再看一眼配件证书此刻拿不拿得出来（「暂时无法读取」旁边的「重试」、回到前台）：重读，**变了**才发
    /// 快照、补看一眼自动连；变成拿得出来的那一下照老规矩放开 `identityMissing` / `identityUnreadable` 留下的
    /// 按住。**不清上一次的失败**，`identityRejected` 留下的按住也不放——证书没有换过，再投还是那个结果。
    /// 没接这件事、或者没变，什么都不做。
    public func accessoryIdentityMayBeReadableNow() {
        guard rereadAccessoryIdentity() else { return }
        autoConnectIfAUsedCarIsListed()
        publish()
    }

    /// 把配件证书的情形重读一遍（组合根没接这件事的什么都不做）。变了：快照里那一项跟着改，记一笔
    /// `cast.identity status=bundled|imported|missing|unreadable`（只有这个词，不带日期），返回 true。
    /// 不发布快照：叫它的地方随后自己发。
    ///
    /// 变成拿得出来的那一下，内存里按着不自动连的那一台要是因为拿不出证书才没开始成的（`identityMissing` /
    /// `identityUnreadable`），放开：按住它的原因没有了。只放开，不上膛——那一次投屏退下的膛照老规矩等它下线
    /// 再出现；别的原因按着的不动。`lettingGoOfTheHold` 给 false 的不在这里放：界面说「换过了」的那一句自己放
    /// （它放得更宽，记的也是它那个词）。
    @discardableResult
    private func rereadAccessoryIdentity(lettingGoOfTheHold: Bool = true) -> Bool {
        guard let ask = environment.accessoryIdentity else { return false }
        let identity = ask()
        guard identity != state.accessoryIdentity else { return false }
        state.accessoryIdentity = identity
        environment.runtime.note("cast.identity", ["status": identity.word])
        if lettingGoOfTheHold, identity.isUsable { releaseTheHoldLeftByTheIdentity(orRejected: false) }
        return true
    }

    /// 这个失败原因是不是「拿不出证书」留下的；`orRejected` 时「手机不认这份证书」也算（证书换过之后才算）。
    private static func isLeftByTheIdentity(_ why: CastFailure.Reason, orRejected: Bool) -> Bool {
        why == .identityMissing || why == .identityUnreadable || (orRejected && why == .identityRejected)
    }

    /// 内存里按着不自动连的那一台要是因为证书才没开始成的，放开，记一笔
    /// `cast.auto.released by=identity after=replaced|readable`：`replaced` 是界面说「导入 / 更换成了」那一句放的
    /// （`orRejected`），`readable` 是只是再看一眼、状态变成拿得出来时放的。
    private func releaseTheHoldLeftByTheIdentity(orRejected: Bool) {
        guard let held = autoConnectHeldOffFor else { return }
        // 两种拿不出来的随时放；「不认这份证书」的只在证书换过之后放（`orRejected`）。
        guard
            held.why == .identityMissing || held.why == .identityUnreadable
                || (orRejected && held.why == .identityRejected)
        else { return }
        autoConnectHeldOffFor = nil
        let after = orRejected ? "replaced" : "readable"
        environment.runtime.note("cast.auto.released", ["by": "identity", "after": after])
    }

    // MARK: 存下来的「这一台不自动连」

    /// 用户给这一台接收端存了新的 Wi‑Fi（界面存成之后叫；`receiver` 是 `ReceiverInterfaceSize.key`）：它要是
    /// 因为 Wi‑Fi 名称对不上被按着不自动连，这就放开——上一次为什么没成已经不作数。只放开，不在这一下去
    /// 连它：它下一次出现在列表里时照常自动连。
    ///
    /// 因为没激活按着的不放开：改 Wi‑Fi 和激活没有关系，放开了只是让车机再弹一遍「尚未激活」。那一种靠用户
    /// 自己点一次投它放开。
    public func carWiFiSaved(for receiver: String, networkName: String? = nil) {
        if let networkName, !networkName.isEmpty {
            environment.onCarWiFiSaved?(receiver, networkName)
        }
        let adopted = adoptTheCarThatJustGotAHotspot(receiver)
        let released =
            holdOffs.why(for: receiver) == .wifiNameMismatch && releaseHold(on: receiver, by: "wifi")
        guard adopted || released else { return }
        publish()
    }

    /// 刚给这台车机存了热点：它还不是用过的车机就记成一台（没有时刻，名字和端点照它此刻在清单里的那一行；不在
    /// 清单里的名字为空）。没有稳定身份的（同一种协议共用的那一把键）、清单不拼的协议不记。返回记没记上。
    private func adoptTheCarThatJustGotAHotspot(_ receiver: String) -> Bool {
        guard !carsTable.contains(where: { $0.key == receiver }) else { return false }
        let listed = state.receivers.rows.first {
            $0.peer.identity != nil && ReceiverInterfaceSize.key(for: $0.peer) == receiver
        }
        var known: (sinkID: String, identity: String, name: String, endpoint: String?)?
        if let peer = listed?.peer, let identity = peer.identity {
            known = (peer.sinkID.raw, identity, peer.name, peer.id)
        } else if let last = state.lastReceiver,
            ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity) == receiver
        {
            known = (last.sinkID, last.identity, last.name, state.lastReceiverEndpoint)
        }
        guard let known, environment.carListProtocols.contains(SinkID(known.sinkID)),
            let pushedOut = rememberedCars.adopt(
                sinkID: known.sinkID, identity: known.identity, name: known.name, endpoint: known.endpoint)
        else { return false }
        carsTable = rememberedCars.all()
        reloadCarMarks()
        forgetCarsPushedOut(pushedOut)
        return true
    }

    /// 放开说得出原因的那一项（没有就什么都不做），快照跟着改，记一笔
    /// `cast.auto.released by=user|wifi|picture`。不发布快照：叫它的地方随后自己发。返回原来是不是按着。
    @discardableResult
    private func releaseHold(on receiver: String, by who: String) -> Bool {
        guard holdOffs.release(receiver) else { return false }
        state.autoConnectHolds = holdOffs.all()
        environment.runtime.note("cast.auto.released", ["by": who])
        return true
    }
}
