import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation

/// 亿连反向连接 Sink：手机监听三端口、向车机发邀请、接受车机反向连接、
/// 跑握手/视频协商、按拉帧式供帧、解析触控回传。
///
/// 把握说明：本文件里讲的「车机」行为（时序、超时、怎么应答），依据是测试台上的一版接收端和一台实车——
/// 有的是量到、见到的，有的是推出来的；别的车机、别的版本可能不一样。已知没在实车上验过的地方单独写明。
public struct EasyConnReverseSink: ProjectionSink, AudioLeftToPhoneAware, Sendable {
    public let id = SinkID("easyconn.reverse")
    public let capabilities: SinkCapabilities
    /// 车机收不到告别就握着旧会话：它要自己数满约 10 秒才放手，这期间新的邀请只应答、不执行。
    /// 正常收场时车机当场放手、不到半秒即可连回。所以手机网络即将短断前，请上层先让会话正常收场
    /// （构造时可关掉供调试对照）。
    public let wantsGoodbyeBeforeLinkLoss: Bool
    private let carInvite: TransportEndpoint
    private let phoneHost: String
    private let handshakeTimeoutNanos: UInt64
    let route: RouteHint
    private let maxDepth: Int
    private let maximumFrameAge: TimeSpan?
    private let prefetch: Int
    private let pullHoldNanos: UInt64
    private let audioCushion: EasyConnAudioCushion?
    /// 每次开投现读（见 `init`）。
    private let quietAfterSilence: @Sendable () -> TimeSpan?
    private let livenessTimeout: TimeSpan?
    private let liveness: EasyConnLiveness
    private let inviteCooldown: TimeSpan?
    private let inviteRetryInterval: TimeSpan?
    private let inviteStepTimeout: TimeSpan?
    private let listenRetryDelays: [TimeSpan]
    let pinsInviteToPeerSubnet: Bool
    private let callbackAdmission: EasyConnCallbackAdmission?
    let rememberedAddresses: @Sendable () -> [String]
    let endpointMemory: EasyConnEndpointMemory?
    private let phoneInfo: EasyConnPhoneInfo
    /// 跨会话共享：这个进程里最近连成功过的端点（探测时先试它们），和此刻有没有正在连、连着的会话
    /// （有的时候不探测）。
    let recentEndpoints = RecentEndpoints()
    let activity = ConnectActivity()
    /// 用户点「扫描整个网段」的请求递到正开着的那条发现流里（`scanForReceivers()`，见 `EasyConnProbing.swift`）。
    let scanDesk = ScanDesk()
    /// 同一次投屏里跨会话共享的上一关键帧（重连补帧，R-C）。Sink 是值类型，用引用类型持有可变状态。
    /// 一次投屏开始时清掉（`castBegins`）。
    private let keyframeCache = KeyframeCache()
    /// 跨会话共享：各车机上一次会话收尾的时刻（再次邀请前的冷却要用）。
    private let sessionEnds = SessionEndLog()
    /// 跨会话共享：上一条会话收尾时先没关的连接（见 `HeldConnections`）。
    private let heldConnections = HeldConnections()
    private let lateCloseLimit: TimeSpan?
    private let nudgesMirror: Bool
    private let recordsUnhandledCommandBodies: Bool
    /// 每次开投现读（见 `init`）。
    private let ignoresActivation: @Sendable () -> Bool
    /// 每次开投现读（见 `init`）。
    private let playsPromptsWhileDisplaced: @Sendable () -> Bool
    /// 这一遍的声音留给手机自己走：见 `init`、`leavingAudioToThePhone`。
    private var acquiresBluetoothAudio: Bool
    /// 每次开投现读（见 `init`）。
    private let asksForMicrophoneEvenIfTheCarSaysNone: @Sendable () -> Bool
    /// 请车机录麦克风后若在此时限内未收到第一包 `0x10060` 音频，本端主动发 `0x20100` 结束本次录音请求，
    /// 避免在无声音回传时长期悬着未配对的开始录音命令。
    private let microphoneFirstPacketTimeout: TimeSpan?

    /// 请车机录麦克风后等待第一包声音的默认上限：2.5 秒。
    public static let defaultMicrophoneFirstPacketTimeout = TimeSpan.milliseconds(2500)

    /// 握手总时限的默认值：12 秒。
    ///
    /// 要比「车机放开一条没好好收尾的旧会话」的时间长。车机手上还占着会话时，来的邀请只应答、不执行；旧会话
    /// 的连接要是没被好好关掉（投着的时候 App 被强杀、连接没来得及关），它要等视频口硬静默满约 10 秒才放手
    /// （具体看握手里报的 `socketTimeoutPeriodWifi`，记在 `easyconn.car` 的 `socketTimeoutWifi`），
    /// 放手之后下一次重发的邀请（`defaultInviteRetryInterval`，每 0.5 秒）它才来连——从头一次邀请算起最长约
    /// 10.7 秒。取 12 秒可覆盖这一恢复窗口，避免强杀秒重开时误报失败；代价是车机真不可达时晚 2 秒报失败。
    public static let defaultHandshakeLimit = TimeSpan.seconds(12)

    /// 待发队列三个参数的默认值。单独列出来，是为了让测试工具在「只改其中一个」时其余两个能引用
    /// 同一份默认值，不必各写一遍。
    ///
    /// 队深上限只是内存的保险，不是清队的策略：清队由 `defaultMaximumFrameAge` 决定。30 fps 下 500ms
    /// 是 15 帧，64 远在它之上，只有车机完全停拉时才会碰到。原来是 8（267ms），总是抢在 500ms 之前
    /// 触发，一次几百毫秒的抖动就清队、赔一个关键帧。
    public static let defaultMaxDepth = 64
    public static let defaultMaximumFrameAge: TimeSpan? = .milliseconds(500)
    /// 路上同时最多有 `1 + prefetch` 帧，所以帧率上限是 `(1 + prefetch) / 往返延迟`。原来是 1：往返 100ms
    /// 时上限 20 fps，带不走 30 fps 的源。取 4 之后，30 fps 下往返约 150ms 以内、60 fps 下约 83ms 以内
    /// 预取不再是瓶颈（链路本身带不带得动是另一回事）。链路好的时候没有代价——预取只是允许领先，
    /// 帧还没产生时不会多发。
    ///
    /// 真接收端上改前改后（像真实源的发送端，3.8 Mbps，240 帧里显示的帧数；改前各跑 1 次，改后各 3 次）：
    /// 限速 2 Mbps 33 → 67–72，往返 100ms 加乱序 14 → 20–23，3% 丢包没有变化（11 → 10–12），
    /// 正常网络不变（240）。这些差别来自预取；队深 64 单独的作用在这几组里分不出来（在波动之内），
    /// 改它的理由是上面 `defaultMaxDepth` 写的那条机制，不是这组数字。
    public static let defaultPrefetch = 4

    /// 画面帧率的上限。车机在视频配置里把帧率写成 0（按需拉帧，不限帧率；我们测试过的车机写成 0），那时就按
    /// 这个数出帧；车机写了数的取两者里小的。上层（设置里的「帧率上限」）还可以再往下收。
    ///
    /// 默认上限为 60 fps（实际可达帧率取决于车机硬件解码能力与无线链路带宽）。
    public static let defaultMaxFPS = 60

    /// 每种声音起播之前先垫多长的静音（见 `EasyConnAudioCushion`）：垫的这一段一直压在车机的播放队列里，
    /// 成批来的声音下一批晚到这么久以内都不断；代价是声音整体晚这么久。
    public static let defaultAudioCushion: EasyConnAudioCushion? = .standard

    /// 「没声音时不发全零」开着的时候，一路声音连着全零多久才停发（见 `init` 的 `quietAfterSilence`，默认不开）。
    /// 取 2 秒：歌和歌之间、播报两句之间的空当一般不到 2 秒，不为它们把车机的播放器停了再起。
    public static let quietAfterSilenceWhenOn = TimeSpan.seconds(2)

    /// 车机有一段时间对邀请只应答、不执行：它还认为上一次会话连着的时候，以及发现会话断开之后的
    /// 100ms 里（真接收端实测：断开后 101.5ms 以内的邀请都回了 `{"status":true}` 却不反连，114.8ms 起
    /// 每次都连上）。这时发出去的邀请是白发的，以前要等满握手时限才知道。下面两个值对付它。
    ///
    /// 冷却：同一台车机上一次会话收尾后不满这么久，先不发邀请。取实测窗口的两倍；它又不超过编排器
    /// 自动重连的首次退避（200ms），所以自动重连不会因此多等。
    public static let defaultInviteCooldown: TimeSpan? = .milliseconds(200)
    /// 兜底：邀请被应答之后这么久还没有一条反连到，就再邀一次，之后每隔这么久一次，直到握手时限。
    /// 冷却挡不住的情形靠它：窗口是从车机发现断开算起的，断开的通知在路上丢了、或链路不通时车机
    /// 根本还不知道断了，冷却再长也不够。
    /// 重发本身没有副作用（真接收端实测）：会话进行中、或车机正在反连的途中再收到邀请，它只应答，
    /// 不会再发起一组反连，正在进行的会话也不受影响。所以间隔只需要明显长于「应答之后第一条反连到达」
    /// 的正常时间——局域网里是几毫秒，往返 150ms 的链路上也只有一两个往返——免得每次握手都白发一个。
    public static let defaultInviteRetryInterval: TimeSpan? = .milliseconds(500)
    /// 邀请里的每一步——连上车机等邀请的端口、等它应答——最多等这么久。局域网里这两步各只要几毫秒；
    /// 对方够不着的时候（网络断着、车机还没起来）底层要等好几秒甚至十秒才放弃，这期间网络即使恢复了，
    /// 这一次尝试也已经没有希望。所以一步只等这么久，等不到就放弃这一次、换一条连接从头再邀，一共不超过
    /// 握手时限。
    ///
    /// 短断网时若不设单步时限，邀请的「等应答」或建连一步可能卡 5 秒以上，即使网络很快恢复也赶不上当前轮重连；
    /// 设 1 秒单步时限后，卡住即可迅速放弃并在握手总时限内换新连接重邀。
    public static let defaultInviteStepTimeout: TimeSpan? = .seconds(1)
    /// 监听端口「已被占用」时，隔这么久再试，一次握手里三个端口合起来最多试这么多次（一共 1.75 秒）。
    ///
    /// 短暂被占的来源是我们自己：停止投屏后马上再开始，上一轮的监听还差一点没放掉，等一下就好。被另一个
    /// 投屏应用占着的等不来，所以总时长要短——过了就报「端口被占用」，让界面在三秒内说出「请关闭其他投屏
    /// 应用」，而不是陷在重连里。只对「已被占用」重试；别的原因（地址不属于本机、没有权限）再试也没用。
    public static let defaultListenRetryDelays: [TimeSpan] = [
        .milliseconds(250), .milliseconds(500), .seconds(1),
    ]

    /// 画面这一路（控制口、视频口）没了、业务口还通着的时候，等车机把它恢复等多久。从两种时刻算起：
    /// 控制口或视频口被车机关掉（它没说为什么）；车机说「回到前台了」。过了还没连回来才按掉线处理。
    /// 真接收端实测：回到前台后 45–54 毫秒就连上；认 `mirrorRequestReconnect` 时关口后 0.66 秒连回来。
    /// 来电时车机把投屏应用挪到另一块屏，是「停画面、紧接着重新起画面」，中间间隔从几百毫秒到一两秒不等，
    /// 因此关口之后不能只等一两秒。
    public static let defaultMirrorReturnLimit = TimeSpan.seconds(10)

    /// 上面那段等待里，过了多久还没有结果才告诉上层「正在恢复画面」（`SinkPresence.recovering`）。
    /// 正常的切走（关口后约半秒车机报「已到后台」）和正常的切回（几十毫秒连上）都远短于它，
    /// 界面不会因此闪一下。
    public static let defaultMirrorRecoveryNotice = TimeSpan.milliseconds(1500)

    /// 会话是判了失败、或链路报了断才收尾的时候，它的连接先不关，最多留这么久（见 `HeldConnections`）。
    /// 车机等不到画面满 10 秒自己也就放手了，留得再久没有用。
    public static let defaultLateCloseLimit = TimeSpan.seconds(10)

    /// 车机发了授权校验（`0x103B0`）之后这么久以内把连接断了，就认定是它的投屏应用没有激活。
    /// 收到本端回的「不支持」后，未激活车机约 0.1 秒即拆掉业务口（尚未建控制口与视频口），并弹出「软件尚未激活」。
    public static let notActivatedWindow = TimeSpan.seconds(1)

    public init(
        carInvite: TransportEndpoint = TransportEndpoint("car:10930"),
        phoneHost: String = "phone",
        capabilities: SinkCapabilities = SinkCapabilities(
            codecs: [.h264], maxWidth: 2016, maxHeight: 756, maxFPS: EasyConnReverseSink.defaultMaxFPS,
            // 车机收网络音频（真接收端实测出声）。会话的协商结果里带不带声音跟着这一项走；
            // 源有没有声音宿不知道，上层（`CastPipeline`）把两头相与之后再交给编排器。
            wantsAudio: true, sendsInput: true),
        // 握手总时限：从发邀请到车机把各通道都连回来、谈好视频配置（默认值的来历见 `defaultHandshakeLimit`）。
        // 按 `env.clock` 计时（下面的冷却、重发间隔、邀请的单步时限也是）。仿真里是虚拟时钟：握手还在跑的时候
        // 拨钟，就是在吃这几个时限——要么等宿停在某一步再拨，要么把总时限放长、单步时限关掉。
        handshakeTimeoutNanos: UInt64 = UInt64(EasyConnReverseSink.defaultHandshakeLimit.nanos),
        route: RouteHint = .any,
        // 队深上限：内存的保险（见 `defaultMaxDepth`）。
        maxDepth: Int = EasyConnReverseSink.defaultMaxDepth,
        // 拉帧式下队头滞留时间≈带给车机的额外延迟；超过此阈值的积压增量帧跳到新关键帧，
        // 把积压造成的延迟封顶（默认 500ms，约 15 帧@30fps——只在真积压时触发，不误伤正常抖动）。
        maximumFrameAge: TimeSpan? = EasyConnReverseSink.defaultMaximumFrameAge,
        // 预取：领先车机多少帧主动推（见 `defaultPrefetch`）。
        prefetch: Int = EasyConnReverseSink.defaultPrefetch,
        // 保活超时：车机在等但持续无帧时，挂满这么久回一个空帧（车机 sleep 30ms 再拉），不挂死它。
        pullHoldNanos: UInt64 = 80_000_000,
        // 每种声音起播之前先垫多长的静音（见 `defaultAudioCushion`）；nil 不垫。
        audioCushion: EasyConnAudioCushion? = EasyConnReverseSink.defaultAudioCushion,
        // 一路声音连着这么久全是零就不再发它的全零包、把车机那一种的播放器停掉，再有声音时重新起（见
        // `AudioSender.quietAfterSilence`）。nil 照发（默认）——手机什么都不放时也按满速发全零。给的话用
        // `quietAfterSilenceWhenOn`。
        // **每次开投现读**（这个宿是常驻的，App 里的实验开关拨了之后下一次投屏就生效，不用重开 App）：传进来的
        // 表达式不在这里算，留到 `connect` 时算——所以它得是随时读得到当前值、经得起在别的任务里读的东西。
        // 已经连上的会话不跟着变。下面的 `ignoresActivation` 同理。
        quietAfterSilence: @autoclosure @escaping @Sendable () -> TimeSpan? = nil,
        // 判活：所有通道加起来这么久收不到车机任何东西，就认定连接已死、触发重连（nil = 不判）。
        // 活着的车机从不安静：视频口不停地拉帧，控制口每秒一个心跳；它自己对手机的判活约 10 秒。
        livenessTimeout: TimeSpan? = EasyConnLiveness.standard.silenceLimit,
        // 判活用的其余几个时长（各条通道各判各的、互相对照、业务口第二条上的心跳），见 `EasyConnLiveness`。
        // 绝对时限以上面的 `livenessTimeout` 为准：给 nil 整个判活都关掉。
        liveness: EasyConnLiveness = .standard,
        // 再次邀请同一台车机前的冷却，和邀请没有换来反连时的重发间隔（见两个默认值的说明；nil = 不做）。
        // 两者都按 `env.clock` 计时。
        inviteCooldown: TimeSpan? = EasyConnReverseSink.defaultInviteCooldown,
        inviteRetryInterval: TimeSpan? = EasyConnReverseSink.defaultInviteRetryInterval,
        // 邀请里的一步（连上邀请端口、等应答）最多等多久，等不到就重来（见默认值的说明；nil = 不设，
        // 只邀一次，等到握手时限或底层自己放弃为止）。按 `env.clock` 计时。
        inviteStepTimeout: TimeSpan? = EasyConnReverseSink.defaultInviteStepTimeout,
        // 监听端口已被占用时的重试间隔（见默认值的说明；空 = 不重试）。按 `env.clock` 计时。
        listenRetryDelays: [TimeSpan] = EasyConnReverseSink.defaultListenRetryDelays,
        // 发邀请的连接先钉在「和车机同一网段」的那块网卡上（车机地址是 IPv4 时）：手机同时连着蜂窝和没有外网的
        // 车机热点时，不钉的连接可能被系统派到蜂窝上去。钉不上（本机没有同网段的地址）或钉上了没连通，下一次
        // 改用 `route`，两种轮着来，所以开着它不会比不开差。不按「是不是 Wi-Fi」来钉：车机连手机热点时，
        // 手机热点那块网卡不算 Wi-Fi。
        pinsInviteToPeerSubnet: Bool = false,
        // 反连进来的连接接不接（见 `EasyConnCallbackAdmission`）。默认不核对，谁连进来都接（和以前一样）；
        // 由组合根打开：手机对车机的那条路给 `EasyConnReverseSink.admitsOnlyTheInvitedAddress`，对端地址和
        // 邀请的地址本来就不一样的接法给它自己的判断。
        callbackAdmission: EasyConnCallbackAdmission? = nil,
        // 以前连成功过的端点（`地址:端口`，最近的在前），用户点「扫描整个网段」找一遍时排在前头试（见
        // `EasyConnProbing.swift`；不自己找，没有开关）。跨启动的记忆在组合根那里
        // （接收端记忆）；不给就只有这个进程里连成功过的。
        rememberedAddresses: @escaping @Sendable () -> [String] = { [] },
        // 连成功过的端点跨启动记在哪（见 `EasyConnEndpointMemory`）：给了就每连成一次记一笔，探测时排在前头试。
        // 不给就只有这个进程里连成功过的。
        endpointMemory: EasyConnEndpointMemory? = nil,
        // 握手里向车机报的自己的情况（应用的包名、构建号、系统版本、安装时生成的标识），由组合根给；
        // 不给就只报固定的那几项（见 `EasyConnPhoneInfo`）。
        phoneInfo: EasyConnPhoneInfo = EasyConnPhoneInfo(),
        // 手机的网络要断一下之前，要不要上层先让这条会话正常收场（见 `wantsGoodbyeBeforeLinkLoss`）。
        goodbyeBeforeLinkLoss: Bool = true,
        // 会话是判了失败、或链路报了断才收尾的时候，它的连接先不关，等下一次邀请连得上了再关，最多留这么久
        // （见 `HeldConnections`；nil = 收尾时当场关，和以前一样）。按 `env.clock` 计时。
        lateCloseLimit: TimeSpan? = EasyConnReverseSink.defaultLateCloseLimit,
        // 视频口单独断了、车机却像是不知道的时候，要不要把控制口关掉、让车机把画面那一路重新连上
        // （见会话里的 `controlToCloseAsANudgeLocked`）。
        nudgesMirror: Bool = true,
        // 没有专门处理的命令，把内容也记进记录（见会话里的 `noteUnhandled`）。**只给调试构建开**：车机发来的
        // 原文里可能有它的热点名称和密码，记录是能导出的。默认关。
        recordsUnhandledCommandBodies: Bool = false,
        // 实验性开关，默认关。关着时对未激活车机的 `0x103B0` 校验照旧回「不支持」，车机弹「尚未激活」拆会话。
        // 开着时仅回空载荷 `0x103B1` 而不给授权结果，让车机校验线程继续等待、不拆投屏会话。
        // **只改本端应答**：车机发来的校验载荷一律不读、不记；`0x103E0` 不动。**每次开投现读**。
        ignoresActivation: @autoclosure @escaping @Sendable () -> Bool = false,
        // 声音被车机别的音源占着的时候（它报了永久失去），导航播报这一类短的声音还发不发（见
        // `AudioSender.promptsWhileDisplaced`）。默认发。**每次开投现读**。
        playsPromptsWhileDisplaced: @autoclosure @escaping @Sendable () -> Bool = true,
        // 这一遍的声音不经投屏走、留给手机自己走的时候（设置里「投屏时传输声音」关着开的投），在开投连成与
        // 整条会话断线重建时经 P2C 发 `0x20210`（`{"sendPlayEvent":false}`），请车机把当前音源切到蓝牙
        // （为的是方向盘切歌；发了之后方向盘键到没到手机，实车上没验过）；车机回前台与局部画面重建不发。默认不发；控制器在不传声音时通过
        // `leavingAudioToThePhone()` 构造实例。直接给 true 供测试使用。
        acquiresBluetoothAudio: Bool = false,
        // 车机在握手里明说它没有麦克风（`0x10010` 的 `supportMic` 是假）时，还请不请它录（`0x200F0`）。默认不请；
        // **每次开投现读**（实验开关 `siriCarMic` 或测试对照会打开，见 `EasyConnReverseSession.startMicrophone`）。
        asksForMicrophoneEvenIfTheCarSaysNone: @autoclosure @escaping @Sendable () -> Bool = false,
        // 请车机录麦克风后等待第一包 `0x10060` 声音的时限；超时未收到任何声音包即主动发 `0x20100` 叫停。
        // nil 关闭超时保险（仅供测试）。
        microphoneFirstPacketTimeout: TimeSpan? = EasyConnReverseSink.defaultMicrophoneFirstPacketTimeout
    ) {
        self.asksForMicrophoneEvenIfTheCarSaysNone = asksForMicrophoneEvenIfTheCarSaysNone
        self.microphoneFirstPacketTimeout = microphoneFirstPacketTimeout
        self.nudgesMirror = nudgesMirror
        self.recordsUnhandledCommandBodies = recordsUnhandledCommandBodies
        self.ignoresActivation = ignoresActivation
        self.playsPromptsWhileDisplaced = playsPromptsWhileDisplaced
        self.acquiresBluetoothAudio = acquiresBluetoothAudio
        self.wantsGoodbyeBeforeLinkLoss = goodbyeBeforeLinkLoss
        self.lateCloseLimit = lateCloseLimit
        self.phoneInfo = phoneInfo
        self.carInvite = carInvite
        self.phoneHost = phoneHost
        self.capabilities = capabilities
        self.handshakeTimeoutNanos = handshakeTimeoutNanos
        self.route = route
        self.maxDepth = maxDepth
        self.maximumFrameAge = maximumFrameAge
        self.prefetch = prefetch
        self.pullHoldNanos = pullHoldNanos
        self.audioCushion = audioCushion
        self.quietAfterSilence = quietAfterSilence
        self.livenessTimeout = livenessTimeout
        self.liveness = liveness
        self.inviteCooldown = inviteCooldown
        self.inviteRetryInterval = inviteRetryInterval
        self.inviteStepTimeout = inviteStepTimeout
        self.listenRetryDelays = listenRetryDelays
        self.pinsInviteToPeerSubnet = pinsInviteToPeerSubnet
        self.callbackAdmission = callbackAdmission
        self.rememberedAddresses = rememberedAddresses
        self.endpointMemory = endpointMemory
    }

    /// 握手里向车机报的自己的情况（见 `EasyConnPhoneInfo`）。起这个别名是让只引了本模块的组合根也写得出来。
    public typealias PhoneInfo = EasyConnPhoneInfo

    private func endpoint(_ port: Int) -> TransportEndpoint { TransportEndpoint("\(phoneHost):\(port)") }

    public func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let peer = DiscoveredPeer(id: carInvite.id, name: "亿连车机", sinkID: id)
        return AsyncStream { continuation in
            continuation.yield(peer)
            continuation.finish()
        }
    }

    /// 一次投屏开始了：上一次投屏留下的那幅画面不要了（见 `KeyframeCache`）。同一次投屏里的重连不叫这个，
    /// 照旧拿上一个关键帧垫着。
    public func castBegins() {
        keyframeCache.forget()
    }

    /// 这一遍的声音不经投屏走、留给手机自己走（`AudioLeftToPhoneAware`）：同一个宿，只是连成之后请车机把音源切到
    /// 蓝牙音乐（见 `init` 的 `acquiresBluetoothAudio`）。跨会话共享的那几样（关键帧、冷却、先没关的连接、连成功过
    /// 的端点）是引用，和原来的是同一份。
    public func leavingAudioToThePhone() -> any ProjectionSink {
        var sink = self
        sink.acquiresBluetoothAudio = true
        return sink
    }

    public func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let fabric = env.fabric
        let clock = env.clock
        // 从这里起到连接失败、或连成的会话收尾为止，这个宿算「忙着」：持续发现里的探测这段时间不做。
        let (activity, busy) = (self.activity, self.activity.begin(peer.id))
        var connected = false
        defer { if !connected { activity.end(busy) } }
        try await waitOutCooldown(for: peer.id, clock: clock)
        // 三个监听器里，业务口的只为接受车机那一次反连，握手走完就关；控制口、视频口的两个握手之后交给会话
        // 留着（车机应用从后台回到前台时要往上面连），会话收尾或判失败时关。中途任何失败都必须把还在手上的
        // 关掉，否则端口一直被占着，下一次重连在同一端口再 listen 会撞 EADDRINUSE（真机
        // PosixTransportFabric 上实测会炸，仿真 InMemoryFabric 上原本静默覆盖、掩盖了这个泄漏）。
        var listeners: [any TransportListener] = []
        func closeListeners() async {
            for listener in listeners { await listener.close() }
            listeners.removeAll()
        }
        // 开一个监听。开不起来只可能是本机这边的原因（端口被别的应用占着、地址用不了），和车机无关，
        // 所以单独报：这三个端口是协议定死的，手机上另一个投屏应用开着时就会撞上。
        // 「已被占用」先等一等再试（见 `defaultListenRetryDelays`）；三个端口共用一份重试额度。
        var listenRetriesUsed = 0
        func listen(_ port: Int) async throws -> any TransportListener {
            var retriesOnThisPort = 0
            while true {
                do {
                    let listener = try fabric.listen(on: endpoint(port))
                    listeners.append(listener)
                    if retriesOnThisPort > 0 {
                        env.note(
                            "easyconn.listen.recovered",
                            ["port": "\(port)", "retries": "\(retriesOnThisPort)"])
                    }
                    return listener
                } catch {
                    let inUse = (error as? TransportError) == .addressInUse
                    if inUse, listenRetriesUsed < listenRetryDelays.count {
                        let delay = listenRetryDelays[listenRetriesUsed]
                        listenRetriesUsed += 1
                        retriesOnThisPort += 1
                        await clock.sleep(for: delay)
                        // 等的时候被喊停：不再去开监听。
                        try Task.checkCancellation()
                        continue
                    }
                    env.note(
                        "easyconn.listen.failed",
                        [
                            "port": "\(port)", "error": ErrorDigest.of(error),
                            "inUse": "\(inUse)", "retries": "\(retriesOnThisPort)",
                        ])
                    throw SinkConnectError.localPortUnavailable(port: port, inUse: inUse)
                }
            }
        }
        let invites = InviteTally()
        // 邀请走哪条路由（见 `pinsInviteToPeerSubnet`）。本机在车机那个网段上的地址只为记进现场记录。
        let local = Self.localAddress(onTheSubnetOf: peer, among: env.localAddresses)
        let routing = InviteRouting(routes: inviteRoutes(to: peer)) { from, to, reason in
            env.note(
                "easyconn.invite.rerouted",
                [
                    "peer": peer.id, "from": InviteRouting.label(from), "to": InviteRouting.label(to),
                    "reason": reason, "local": local,
                ])
        }
        // 反连进来的连接先过这道门：判断不接的关掉、记一笔，握手接着等（见 `callbackAdmission`；没给判断就都接）。
        // 各口交给握手几条也由它数着，握手超时的时候要用。
        let admission = callbackAdmission ?? { _, _ in true }
        let gate = CallbackGate(
            invited: peer.id, admission: admission,
            note: { port, from in
                // 来源只有局域网里的地址记原文，其余一律记 `<non-lan>`。
                env.note(
                    "easyconn.callback.rejected",
                    ["peer": peer.id, "port": "\(port)", "from": PeerAdmissionGate.noted(from)])
            },
            stale: { port, nth in
                // 被邀请的那台自己的连接，但比这一次的业务口第二条还早连上来：不是这一次的（见 `accept`）。
                env.note("easyconn.callback.stale", ["peer": peer.id, "port": "\(port)", "n": "\(nth)"])
            })
        do {
            // iOS WiFi App 反连端口：业务 10922、控制 10711、视频 10710
            // （10921/10920 为 Android WiFi 端口）。
            let bizListener = GatedListener(try await listen(10922), port: 10922, gate: gate)
            let ctrlListener = GatedListener(try await listen(10711), port: 10711, gate: gate)
            let mediaListener = GatedListener(try await listen(10710), port: 10710, gate: gate)

            // 发邀请并等车机接受。
            let timeout = handshakeTimeoutNanos
            do {
                try await invite(peer, fabric: fabric, clock: clock, tally: invites, routing: routing)
            } catch {
                // 被取消不是失败（用户喊停），不记。看任务有没有被取消，不看错误的类型：取消时等应答的那一步
                // 是以「连接被关了」返回的。
                if !Task.isCancelled {
                    var note = DiagnosticNote(
                        "easyconn.invite.failed",
                        [
                            "peer": peer.id, "reason": Self.inviteFailureReason(error),
                            "error": ErrorDigest.of(error),
                            "connectTimeouts": "\(invites.snapshot.connectTimeouts)",
                            "answerTimeouts": "\(invites.snapshot.answerTimeouts)",
                            "route": InviteRouting.label(routing.current), "local": local,
                        ])
                    // 连都没连上的，带上系统给的原因（对面明确拒了 / 根本到不了 / 没人应……）和错误号：`reason`
                    // 那一项把「被拒」和「到不了」都归成 unreachable，记录系统细因便于区分。
                    // 适配器说不出的（仿真的、连上了之后才出的事）不带这两项。
                    if let system = fabric.lastConnectFailure(to: TransportEndpoint(peer.id)) {
                        note.fields.append(.init("system", system.reason.rawValue))
                        note.fields.append(.init("code", system.code.map { "\($0)" } ?? "-"))
                    }
                    env.notes?.record(note)
                }
                throw error
            }

            // 用注入的单调钟给拉帧队列打时间戳（仿真=虚拟钟，默认不推进→不触发超龄丢弃）。
            let sessionEnds = self.sessionEnds
            let peerID = peer.id
            let (held, connectivity, notes) = (heldConnections, env.connectivity, env.notes)
            var closeLater: EasyConnReverseSession.CloseLater?
            if let limit = lateCloseLimit {
                closeLater = { first, rest, why, ended in
                    held.hold(
                        first: first, rest: rest, for: peerID, why: why, ended: ended, clock: clock,
                        limit: limit, notes: notes)
                }
            }
            let session = EasyConnReverseSession(
                negotiationTimeoutNanos: timeout, maxFPS: capabilities.maxFPS,
                wantsAudio: capabilities.wantsAudio,
                maxDepth: maxDepth, maximumFrameAge: maximumFrameAge, prefetch: prefetch,
                pullHoldNanos: pullHoldNanos, audioCushion: audioCushion,
                quietAfterSilence: quietAfterSilence(),
                keyframeCache: keyframeCache,
                livenessTimeout: livenessTimeout, liveness: liveness, phoneInfo: phoneInfo, clock: clock,
                notes: env.notes, now: { clock.now().nanos },
                linkIsDown: { connectivity?.current() == .down }, closeLater: closeLater,
                nudgesMirror: nudgesMirror, recordsUnhandledCommandBodies: recordsUnhandledCommandBodies,
                ignoresActivation: ignoresActivation(),
                playsPromptsWhileDisplaced: playsPromptsWhileDisplaced(),
                acquiresBluetoothAudio: acquiresBluetoothAudio,
                asksForMicrophoneEvenIfTheCarSaysNone: asksForMicrophoneEvenIfTheCarSaysNone(),
                microphoneFirstPacketTimeout: microphoneFirstPacketTimeout,
                announcedIdentity: peer.identity,
                onClosed: {
                    sessionEnds.note(peerID, endedAt: clock.now())
                    activity.end(busy)
                })
            // 邀请被应答了，但车机可能并没有执行它（见 `defaultInviteRetryInterval`）。等不到反连就再邀。
            // 用同步可撤的定时器（`ReinviteLoop`）而不是放进下面的任务组：握手一有结论（成、败、取消）
            // `stop()` 当场把挂着的定时器撤掉，同时仍不等已经在途的那一次邀请，免得拖住走完的握手。
            let reinviting: ReinviteLoop? = inviteRetryInterval.flatMap { interval in
                guard interval.nanos > 0 else { return nil }
                let loop = ReinviteLoop()
                loop.start(
                    interval: interval, clock: clock,
                    shouldContinue: { !session.carHasConnected },
                    action: {
                        // 重发失败不算数：前一次邀请也许已经生效，接着等反连。
                        try? await invite(
                            peer, fabric: fabric, clock: clock, tally: invites, routing: routing)
                    })
                return loop
            }
            defer { reinviting?.stop() }
            // 车机**严格按阶段**反连：10922 先后建两条（C2P→P2C）、C2P 握手完才建 P2C、业务两条完
            // 才连 10711、控制握手完才连 10710。所以必须边 accept 边把对应处理循环起来（C2P 的
            // 0x10001 要在车机建 P2C 之前回出去），不能等三路全 accept 完再启——那样会死锁。
            do {
                try await clock.withDeadline(handshakeLimit, "等待车机反连各通道") {
                    // 握手途中某条已建好的通道断了，这次连接就不可能成了：不等满时限，立刻以「连接已断」
                    // 结束，让编排器马上进入下一次重连。两个任务谁先结束听谁的，另一个随即被取消。
                    // 子任务返回 true 表示握手走完了；返回 false 表示「我这边没有结论」，接着等另一个。
                    try await withThrowingTaskGroup(of: Bool.self) { group in
                        group.addTask {
                            try await session.accept(
                                biz: bizListener, ctrl: ctrlListener, media: mediaListener
                            ) { gate.ignoreEarlierCallbacks(than: $0, on: 10922) }
                            return true
                        }
                        group.addTask {
                            if await session.waitUntilFailed() { throw TransportError.closed }
                            return false
                        }
                        while let handshakeDone = try await group.next() {
                            if handshakeDone { break }
                        }
                        group.cancelAll()
                    }
                }
            } catch {
                // 握手走到了哪一步，收场之前先看好。
                let progress = HandshakeProgress(
                    businessConnections: gate.admitted(on: 10922), control: gate.admitted(on: 10711) > 0,
                    video: gate.admitted(on: 10710) > 0, configured: session.hasVideoConfig)
                await session.teardown()
                // 车机是因为它的投屏应用没有激活，才在握手途中把连接断了的（见 `terminalFailure`）：
                // 带着这个原因结束，不当成一般的「连到一半断了」。
                if let rejection = session.terminalFailure { throw rejection }
                // 时限到了，车机一条都没有连回来。走到这里说明第一个邀请是被答应了的，车机只是没有执行它
                // （它认为上一次会话还连着的时候就是这样）。这和「连到一半停了」不是一回事，单独报。
                if case ProtocolError.timedOut = error, !session.carHasConnected {
                    let count = invites.snapshot
                    env.note(
                        "easyconn.callback.missing",
                        [
                            "peer": peer.id, "invites": "\(count.sent)", "accepted": "\(count.accepted)",
                            "rejectedCallbacks": "\(gate.rejected)",
                        ])
                    throw SinkConnectError.invitedButNoCallback(
                        invitesSent: count.sent, invitesAccepted: count.accepted)
                }
                // 时限到了，车机连回来了一部分：报出去的只是一个超时，这里记下四条连接各自到没到、
                // 停在等哪一步，现场记录里看得出卡在哪个口。
                if case ProtocolError.timedOut = error {
                    env.note(
                        "easyconn.handshake.timeout",
                        [
                            "peer": peer.id, "waitingFor": progress.waitingFor,
                            "c2p": "\(progress.c2p)", "p2c": "\(progress.p2c)",
                            "control": "\(progress.control)", "config": "\(progress.configured)",
                            "video": "\(progress.video)", "rejectedCallbacks": "\(gate.rejected)",
                        ])
                }
                throw error
            }
            // 各通道都反连上了。业务口的监听使命完成，关掉；控制口、视频口的两个交给会话留着——车机应用
            // 从后台回到前台时会往上面各连一条新的。会话收尾（或判失败）时它们就关，端口留给下一次连接。
            await bizListener.close()
            listeners.removeAll()
            session.keepListening(ctrl: ctrlListener, media: mediaListener)
            let count = invites.snapshot
            env.note(
                "easyconn.connected",
                [
                    "peer": peer.id, "invites": "\(count.sent)",
                    "connectTimeouts": "\(count.connectTimeouts)",
                    "answerTimeouts": "\(count.answerTimeouts)",
                    "route": InviteRouting.label(routing.current), "local": local,
                    "rejectedCallbacks": "\(gate.rejected)",
                ])
            recentEndpoints.note(peer.id)
            endpointMemory?.note(peer.id)
            activity.established(busy)
            connected = true
            // 新会话建好了：上一条会话还留着的（视频口）到这里关。
            await heldConnections.closeAll(peer.id, by: "connected")
            return session
        } catch {
            // 中途任何失败（邀请被拒、反连超时、协商失败）都要关掉已建的监听器。
            await closeListeners()
            // 被喊停的连接一律以「取消」收场。取消让握手里正等着的那一步提前返回，那一步报出来的却未必是取消
            // （等邀请应答的那一下会以「连接被关了」返回）；不统一的话，调用方得自己再看一遍任务的状态。
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    /// 握手里每一处等待的时限，按运行环境的时钟计。
    private var handshakeLimit: TimeSpan { TimeSpan(nanos: Int64(clamping: handshakeTimeoutNanos)) }

    /// 邀请车机并等到它应答。连接用完就关，不论成败（按路由约束绑定网卡，绑错即连不上）。
    /// 报文发出去了、应答是「接受」，各在 `tally` 里记一次。
    ///
    /// 一次邀请里的两步——连上邀请端口、等应答——各自最多等 `inviteStepTimeout`（见默认值的说明）。哪一步
    /// 等不到，就放弃这一次、换一条连接从头再来，一共不超过握手时限；到时限还没有应答，按卡在的那一步报
    /// （连不通是 `TransportError.timedOut`，连上了不应答是 `ProtocolError.timedOut`）。
    /// 重试是安全的：实测接收端对重复邀请仅作应答，不会额外发起多组反连。
    private func invite(
        _ peer: DiscoveredPeer, fabric: any TransportFabric, clock: any TimeSource, tally: InviteTally,
        routing: InviteRouting
    ) async throws {
        // phoneType 必须正好是 "iOS"（长度 3 且精确匹配 "IOS"/"iOS" 才走 iOS WiFi App 反连，见 EasyConnInvite）；
        // "iPhone" 会被判成安卓、走错分支。
        let body =
            (try? JSONSerialization.data(withJSONObject: [
                "phoneType": EasyConnInvite.phoneType, "packageName": "castlink",
            ])) ?? Data()
        let giveUpAt = clock.now().adding(handshakeLimit)
        while true {
            let invite: any Transport
            do {
                invite = try await openInviteConnection(
                    to: peer, fabric: fabric, clock: clock, tally: tally, routing: routing, giveUpAt: giveUpAt
                )
            } catch {
                await closeHeldIfTheCarRefused(peer, fabric: fabric, error: error)
                throw error
            }
            do {
                // 邀请端口连上了，说明网是通的：上一条会话留着没关的业务口、控制口这时候关，车机收得到。
                // 关完不另等：车机收到关闭之后要 0.3–1.7 秒才放手（见 `HeldConnections`），这一个邀请它多半
                // 只应答、不执行，靠每 500 毫秒重发的那一个接上；留着的连接其实早被车机关了的话（是车机先断
                // 的），它这时是空闲的，这一个邀请当场就执行，一点不耽搁。
                await heldConnections.closeFirst(peer.id, by: "invite")
                // 建连接的这一会儿里可能已经被取消了（用户喊停，或握手已经有了结论）：邀请就不发了，
                // 免得车机照着它白连一趟。
                try Task.checkCancellation()
                // 先记数再发：车机收到邀请就动手反连，握手可能赶在这边的 `send` 返回之前走完，
                // 那时记下的邀请数里要已经有这一个。没发出去再减掉。
                tally.noteSent()
                do {
                    try await invite.send(EasyConnFraming.business(0x70000010, body))
                } catch {
                    tally.retractSent()
                    throw error
                }
                let inviteReader = ChannelReader(invite)
                let wait = stepLimit(until: giveUpAt, clock: clock)
                let ack = try await clock.withDeadline(wait, "等待邀请应答") {
                    try await inviteReader.nextBusiness()
                }
                // 没应答就把连接关了：不是拒绝。车机正在重启、邀请端口还没起来时就是这样，报成「连接断了」，
                // 上层按连不上处理，不提示「车机拒绝」。
                guard let ack else { throw TransportError.closed }
                // 明确拒绝：回的不是邀请应答，或者应答里写着 status 为假。（真接收端上只见过 status 为真，
                // 连它不打算反连的时候也是。）
                guard ack.command == 0x70000011, Self.inviteAccepted(ack.body) else {
                    throw ProtocolError.authenticationFailed("车机拒绝邀请")
                }
                tally.noteAccepted()
                await invite.close()
                return
            } catch {
                // 邀请没谈成（发不出去、等不到应答、被拒）：这条连接也要关，不能留给系统去猜。
                await invite.close()
                // 只是这一次没等到应答、握手时限还没到：换一条连接再邀一次。别的失败原样抛出
                // （被喊停不会走进来：那不算到点，见 `withDeadline`）。
                if case ProtocolError.timedOut = error {
                    tally.noteAnswerTimeout()
                    if clock.now() < giveUpAt { continue }
                }
                throw error
            }
        }
    }

    /// 邀请口没连上，而且是车机**明确拒的**（那个口这时没人听）：包到了车机又回来，网是通的——上一条会话留着
    /// 没关的业务口、控制口这时候关，车机收得到。
    ///
    /// 我们见过的一版车机在占着旧会话时会直接拒绝新的邀请连接（`refused`），而不再接受后静默忽略。若只等「邀请口连上」
    /// 才关闭暂存的旧连接，会一直干等到 10 秒时限；只要底层明确收到对端拒连，即说明网络已通，可立即关掉暂存连接
    /// 让车机迅速释放旧会话并接受新邀请。
    ///
    /// 只认适配器说的「对面明确拒了」。到不了、没回音、本机没有地址都不算（`TransportError` 把它们和拒连并成
    /// 一种，分不出，所以问 `lastConnectFailure`——那一项别处只给诊断用，这里是拿它办事的唯一一处）：那几种
    /// 是网没通，这时候关，结束通知到不了车机（见 `HeldConnections`）。适配器说不出原因的（仿真的内存网络）
    /// 照旧等邀请口连上或者时限。
    private func closeHeldIfTheCarRefused(
        _ peer: DiscoveredPeer, fabric: any TransportFabric, error: any Error
    ) async {
        guard !Task.isCancelled, case TransportError.refused = error,
            fabric.lastConnectFailure(to: TransportEndpoint(peer.id))?.reason == .refused
        else { return }
        await heldConnections.closeFirst(peer.id, by: "refused")
    }

    /// 邀请里的一步最多等多久：`inviteStepTimeout`，但不越过握手时限；没设单步时限就等到握手时限。
    private func stepLimit(until giveUpAt: Instant, clock: any TimeSource) -> TimeSpan {
        let remaining = TimeSpan(nanos: max(0, giveUpAt.nanos - clock.now().nanos))
        guard let step = inviteStepTimeout else { return remaining }
        return min(step, remaining)
    }

    /// 连车机等邀请的端口：一次没连通就放弃它再连，不越过 `giveUpAt`。每放弃一次在 `tally` 里记一次。
    ///
    /// 只有「等不到结果」才再连。对方明确拒绝连接（端口没人听）时底层立刻就有结论，原样抛出，由上层退避后
    /// 重试——在这里接着试只会空转。
    ///
    /// 走哪条路由听 `routing` 的：钉在车机那个网段的网卡上的那一次当场失败（本机没有那个网段的地址，或那块
    /// 网卡上连不出去），马上换成不钉的再来，不算放弃；哪一种到点没连通，下一次换另一种。连通了就不换。
    private func openInviteConnection(
        to peer: DiscoveredPeer, fabric: any TransportFabric, clock: any TimeSource, tally: InviteTally,
        routing: InviteRouting, giveUpAt: Instant
    ) async throws -> any Transport {
        let endpoint = TransportEndpoint(peer.id)
        while true {
            let route = routing.current
            let connected: (any Transport)?
            do {
                if inviteStepTimeout == nil {
                    connected = try await fabric.connect(to: endpoint, route: route)
                } else {
                    let limit = stepLimit(until: giveUpAt, clock: clock)
                    connected = try await Self.connecting(within: limit, on: clock) {
                        try await fabric.connect(to: endpoint, route: route)
                    }
                }
            } catch {
                guard routing.isPinned(route), !Task.isCancelled else { throw error }
                routing.switchRoute(because: Self.rerouteReason(error))
                continue
            }
            if let connected { return connected }
            // 没等到结果。是被喊停了就此结束；否则算放弃了一次，时限没到就换一种路由再连。
            try Task.checkCancellation()
            tally.noteConnectAbandoned()
            routing.switchRoute(because: "noConnect")
            guard clock.now() < giveUpAt else { throw TransportError.timedOut }
        }
    }

    /// 换路由的原因记进现场记录时的写法。传输层自己的几种错误不带任何内容，照旧只写名字（记录和文档里
    /// 一直是这个词）；别的错误（系统的错误对象之类）走去敏，不原样写。
    private static func rerouteReason(_ error: any Error) -> String {
        (error as? TransportError).map { String(describing: $0) } ?? ErrorDigest.of(error)
    }

    /// 邀请可以走的路由，按先后：车机地址是 IPv4 且开着 `pinsInviteToPeerSubnet` 时，先钉同网段、再用 `route`；
    /// 否则只有 `route`。
    private func inviteRoutes(to peer: DiscoveredPeer) -> [RouteHint] {
        guard pinsInviteToPeerSubnet, let host = Self.ipv4Host(of: peer.id) else { return [route] }
        return [.matchingSubnet(host), route]
    }

    /// 端点标识（`地址:端口`）里的 IPv4 地址；主机名或别的写法返回 nil。
    static func ipv4Host(of endpoint: String) -> String? {
        guard let colon = endpoint.lastIndex(of: ":") else { return nil }
        let host = String(endpoint[..<colon])
        return ipv4Octets(host) == nil ? nil : host
    }

    /// 本机在车机那个网段（/24，和路由约束的算法一致）上的地址，记进现场记录用。没有就是 "none"；
    /// 车机地址不是 IPv4、或运行环境没给本机地址表，无从判断，记 "unknown"。在蜂窝、VPN 网卡上的只记类别和网卡名。
    private static func localAddress(
        onTheSubnetOf peer: DiscoveredPeer, among provider: (any LocalAddressProvider)?
    ) -> String {
        guard let provider, let host = ipv4Host(of: peer.id) else { return "unknown" }
        let subnet = host.split(separator: ".").prefix(3)
        let match = provider.currentAddresses().first { $0.address.split(separator: ".").prefix(3) == subnet }
        return match.map { $0.addressMayBeWritten ? $0.address : $0.categoryText } ?? "none"
    }

    /// 在时限内等一次连接的结果：连上了返回它；到点还没有结果就取消这次连接，返回 nil；连接自己报的错
    /// 原样抛出。到点的那一刻它若恰好连上了，关掉，不留着。
    private static func connecting(
        within limit: TimeSpan, on clock: any TimeSource,
        _ connect: @escaping @Sendable () async throws -> any Transport
    ) async throws -> (any Transport)? {
        try await withThrowingTaskGroup(of: (any Transport)?.self) { group in
            group.addTask { try await connect() }
            group.addTask {
                await clock.sleep(for: limit)
                return nil
            }
            guard let first = try await group.next() else { return nil }
            group.cancelAll()
            if let first { return first }
            while let late = try? await group.next() {
                if let late { await late.close() }
            }
            return nil
        }
    }

    /// 邀请应答的载荷是不是「接受」。只有明确写着 `"status": false` 才算拒绝；没有这一项、或载荷不是 JSON
    /// 都按接受处理（有的接收端回空对象）。
    private static func inviteAccepted(_ body: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let status = (object["status"] as? NSNumber)?.boolValue
        else { return true }
        return status
    }

    /// 第一个邀请没谈成时，记在现场记录里的原因。几种情形在错误类型上已经分开，这里只是给看记录的人
    /// 一个不用查代码就懂的词。
    private static func inviteFailureReason(_ error: any Error) -> String {
        switch error {
        case TransportError.refused, TransportError.timedOut: return "unreachable"
        case TransportError.closed: return "closedWithoutAnswer"
        case ProtocolError.timedOut: return "noAnswer"
        case ProtocolError.authenticationFailed: return "rejected"
        default: return "other"
        }
    }

    /// 同一台车机上一次会话刚收尾时，先等满冷却再邀请（见 `defaultInviteCooldown`）。
    /// 冷却和握手时限按同一个注入的时钟走；冷却配得比握手时限还长时，到时限就报出是在等冷却。
    private func waitOutCooldown(for peer: String, clock: any TimeSource) async throws {
        guard let cooldown = inviteCooldown, let ended = sessionEnds.lastEnd(of: peer) else { return }
        let remaining = ended.adding(cooldown).nanos - clock.now().nanos
        guard remaining > 0 else { return }
        try await clock.withDeadline(handshakeLimit, "等待上一次会话的冷却") {
            await clock.sleep(for: TimeSpan(nanos: remaining))
            try Task.checkCancellation()
        }
    }

    private static func firstConnection(_ listener: any TransportListener) async throws -> any Transport {
        for await transport in listener.connections { return transport }
        throw TransportError.closed
    }
}

/// 握手期间按固定间隔重发邀请的定时器。
///
/// `stop()` 当场把挂着的定时器撤掉，并取消已在途的那次重发任务而不等它收尾：既保证快速握手结束时
/// 时钟上不再残留未撤的定时器，也不让一次卡在途中的重发邀请拖住已经走完的握手。
/// 排定时器、撤定时器与起任务都不在锁里做，避免和同步触发的时钟或取消回调发生锁次序反转。
private final class ReinviteLoop: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var generation: UInt64 = 0
    private var timer: (any CancelToken)?
    private var inFlight: Task<Void, Never>?

    func start(
        interval: TimeSpan,
        clock: any TimeSource,
        shouldContinue: @escaping @Sendable () -> Bool,
        action: @escaping @Sendable () async -> Void
    ) {
        arm(interval: interval, clock: clock, shouldContinue: shouldContinue, action: action)
    }

    func stop() {
        let (pendingTimer, pendingTask) = lock.withLock {
            () -> ((any CancelToken)?, Task<Void, Never>?) in
            stopped = true
            let currentTimer = timer
            let currentTask = inFlight
            timer = nil
            inFlight = nil
            return (currentTimer, currentTask)
        }
        pendingTimer?.cancel()
        pendingTask?.cancel()
    }

    private func arm(
        interval: TimeSpan,
        clock: any TimeSource,
        shouldContinue: @escaping @Sendable () -> Bool,
        action: @escaping @Sendable () async -> Void
    ) {
        let currentGen: UInt64? = lock.withLock { stopped ? nil : generation }
        guard let currentGen else { return }
        let token = clock.schedule(after: interval) { [weak self] in
            self?.fired(
                interval: interval, clock: clock, shouldContinue: shouldContinue, action: action)
        }
        let shouldCancel = lock.withLock { () -> Bool in
            if stopped || generation != currentGen { return true }
            timer = token
            return false
        }
        if shouldCancel { token.cancel() }
    }

    private func fired(
        interval: TimeSpan,
        clock: any TimeSource,
        shouldContinue: @escaping @Sendable () -> Bool,
        action: @escaping @Sendable () async -> Void
    ) {
        let firedGen: UInt64? = lock.withLock {
            generation &+= 1
            timer = nil
            return stopped ? nil : generation
        }
        guard let firedGen, shouldContinue() else { return }
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await action()
            guard !Task.isCancelled, let self, shouldContinue() else { return }
            self.arm(interval: interval, clock: clock, shouldContinue: shouldContinue, action: action)
        }
        let cancelImmediately = lock.withLock { () -> Bool in
            if stopped { return true }
            if generation == firedGen { inFlight = task }
            return false
        }
        if cancelImmediately { task.cancel() }
    }
}

/// 待发帧队列（拉帧式）：car 拉一帧取一帧，空则返回空帧。
///
/// 两道背压都用「清积压 + 等下一个关键帧」恢复（丢中间增量帧会破坏解码）：
/// - **深度**：队列到上限说明车机拉取跟不上或停拉，清空防内存膨胀。
/// - **时间**：队头增量帧滞留超过 `maximumFrameAge` 即判过期——拉帧式下，车机每消费一帧
///   立刻再拉（拿到帧就发下一个 0x72），队头滞留时间就是该帧将带给车机的额外延迟；超阈值不如直接跳到新关键帧。
///   时间由注入的单调钟提供（仿真用虚拟钟则恒为 0、此路不触发，E2E 行为不变）。
///   关键帧是解码恢复点，永不因超龄被丢。
/// 拉帧式视频通道：持队列 + 信用（credit）流控，把帧**主动推**给车机，而不是傻等每个
/// 0x72 的往返。
///
/// 实测接收端可正常消费在 `0x72` 之前预先写入 socket 的下一帧，且约 10 秒收不到响应会断开；
/// 因此手机可以在 `0x72` 到达前就把下一帧塞进 socket，车机下一次读帧立刻读到，
/// **省掉 `0x72` 往返那半个 RTT**。链路抖动时这半个 RTT 的波动正是卡顿来源，预取把它从每帧关键路径上挪走。
///
/// 信用 = 已收 0x72 数 − 已发帧数；允许在 `credit > -prefetch` 时发（prefetch=1 即保持领先
/// 车机一帧）。超限由 TCP 背压自然挡住。长时间无帧时按 `holdNanos` 回一个空帧保活（车机据此
/// 等待约 30ms 再拉），避免把车机拉帧读循环永久挂住。
///
/// **保序**：往视频通道写的只有 `pump()` 一处，且任一时刻至多一轮在跑（见该方法的说明）。
/// 待发队列到此刻为止没送到车机的帧，分开记的几个累计数。
///
/// 读法：`jumps` 涨、`clears` 不涨，是车机一时取得慢、队里正好排着更新的关键帧，画面跳了一下但没停；
/// `clears` 涨就是画面停过——整队清空，向源要了关键帧，关键帧来之前到的帧（`skipped`）都用不上。
/// `clears` 一直在涨说明车机取帧的速度长期跟不上源，该让源把帧率降下来。
struct QueueLosses: Equatable, Sendable {
    /// 积压太多、滞留太久，从队里清掉的帧数。
    var dropped = 0
    /// 清的时候队里排着更新的关键帧、直接从它接上的次数。
    var jumps = 0
    /// 清的时候队里没有可接的关键帧，整队清空并向源要了关键帧的次数。
    var clears = 0
    /// 等关键帧的时候到了又用不上、当场扔掉的帧数（因为积压清空在等、车机换了一条视频连接在等、
    /// 换了画面尺寸在等，都算）。
    var skipped = 0
}

/// 车机取画面的累计数（见 `SinkPullStats`）。视频通道往里记，会话随时来读，所以带锁。
final class PullCounters: @unchecked Sendable {
    /// 投着的时候隔多久记一笔进度（`easyconn.progress`）：从第一次应答拉帧算起，第 5、15、30、60 秒各一笔，
    /// 之后到第 10 分钟每分钟一笔，再往后每 5 分钟一笔。三小时的一趟约 47 笔。
    ///
    /// 收场时本来有一笔总账（`easyconn.pulls`），可是进程中途没了（被系统结束、崩了、用户划掉）就没有收场——
    /// 头一次真手机投到真车机应用，记录停在开头 2 秒，之后一分多钟里发了多少帧一个数都读不到。
    static func progressMark(after index: Int) -> Int64 {
        let early: [Int64] = [5, 15, 30, 60]
        let seconds: Int64
        if index < early.count {
            seconds = early[index]
        } else if index < early.count + 9 {
            seconds = 60 * Int64(index - early.count + 2)
        } else {
            seconds = 600 + 300 * Int64(index - early.count - 8)
        }
        return seconds * 1_000_000_000
    }

    private let lock = NSLock()
    private var stats = SinkPullStats()
    private var losses = QueueLosses()
    private var now: (@Sendable () -> Int64)?
    private var notes: (any DiagnosticNotes)?
    private var firstAnswerAt: Int64?
    private var marksPassed = 0
    private var picturesSent = 0
    private var queueHeadAt: Int64?
    private var hitches = Hitches()
    /// 上一次记「卡了几下」时的两个累计数：没有新的就不再记。
    private var notedHitches = (slow: 0, pauses: 0)

    /// 画面卡在哪一头的两样数（`easyconn.video.hitches`）。
    ///
    /// 用于把接收端/链路卡顿与内容源帧间隔顿挫分开统计：接收端一头看拉取一帧耗时，内容源一头看相邻两帧间隔。
    struct Hitches: Equatable {
        /// 接收端取一幅花了 `PullCounters.hitch` 以上的次数（累计）：车机或链路卡了一下。
        var slow = 0
        /// 上一次记过之后，最久的一次花了多久。
        var slowestNanos: Int64 = 0
        /// 内容源相邻两幅隔了 `PullCounters.pause` 那么久的次数（累计）：画面正动着顿了一下——也可能只是
        /// 画面停了不到 0.8 秒，单看这个数分不出来，要结合现场时刻看。
        var pauses = 0
        /// 上一次记过之后，最久的一次隔了多久。
        var longestPauseNanos: Int64 = 0
    }

    /// 接收端从能动手到回头来要下一幅花了这么久以上，算卡了一下：按每秒 60 幅每幅十几毫秒，这是六幅的工夫。
    static let hitch: Int64 = 100_000_000
    /// 内容源相邻两幅隔了这么久，算顿了一下。比它短的是正常的节拍（每秒 10 幅以上）；到 0.8 秒及以上的不算：
    /// 静止画面下系统约每 0.92–0.95 秒补发一帧，若上限取 1 秒会把正常补帧计入顿挫、淹没真卡顿。
    /// 0.8 秒到 1 秒之间的真实顿挫单看间隔无法与静止补帧区分。
    static let pause: Range<Int64> = 100_000_000..<800_000_000

    /// 接收端取一幅花了这么久以上，算画面停了一段：当场记一笔（`easyconn.video.stall`），带着停了多久。
    ///
    /// 「卡了几下」那一笔（`easyconn.video.hitches`）一段进度才一笔、只留最久的一次，投久了五分钟才一笔：
    /// 画面停了一两秒又自己好了的，是哪一刻、各停了多久，从它读不出来；判活动手的那几次另有记录，可是没到它
    /// 的门槛就自己缓过来的没有。链路不好时「不动手的话多久自己缓过来」也只有逐段记下来才数得出分布。
    static let stall: Int64 = 1_000_000_000
    /// 停了这么久以上的另算额度（见 `notedStalls`）。
    static let longStall: Int64 = 3_000_000_000
    /// 一条会话里当场记的额度：停了不到 `longStall` 的头这么多段、`longStall` 以上的头这么多段，各算各的——
    /// 短的多，不能把长的额度占掉。多出来的不记，后面记下的那几笔里的序号（`n`）照样把它们数在内。
    static let notedStalls = 80

    /// 停了一段的画面一共几段、两种额度各用了多少。
    private var stalls = (all: 0, short: 0, long: 0)

    /// 接收端取走了一幅：从它能动手到回头来要下一幅花了这么久。
    func took(_ nanos: Int64) {
        guard nanos >= Self.hitch else { return }
        let stalled = lock.withLock { () -> Stall? in
            hitches.slow += 1
            hitches.slowestNanos = max(hitches.slowestNanos, nanos)
            return stallToNoteLocked(nanos)
        }
        stalled?.note(recovered: true)
    }

    /// 交出去的一幅接收端一直没回头来要，这条视频口就没了（它自己关的、我们判它卡住关的、会话收尾了）：
    /// 到那一刻它已经等了这么久。不算「取得慢」（它没取完），停了一段照记，标明没等到它回头。
    func neverTook(_ nanos: Int64) {
        lock.withLock { stallToNoteLocked(nanos) }?.note(recovered: false)
    }

    private struct Stall {
        let notes: any DiagnosticNotes
        let number: Int
        let nanos: Int64

        func note(recovered: Bool) {
            notes.note(
                "easyconn.video.stall",
                ["n": "\(number)", "ms": "\(nanos / 1_000_000)", "recovered": "\(recovered)"])
        }
    }

    /// 够得上「停了一段」的数一段；额度之内的给出来让调用方放了锁去记。要拿着锁调。
    private func stallToNoteLocked(_ nanos: Int64) -> Stall? {
        guard nanos >= Self.stall else { return nil }
        stalls.all += 1
        let used: Int
        if nanos >= Self.longStall {
            stalls.long += 1
            used = stalls.long
        } else {
            stalls.short += 1
            used = stalls.short
        }
        guard used <= Self.notedStalls, let notes else { return nil }
        return Stall(notes: notes, number: stalls.all, nanos: nanos)
    }

    /// 内容源交来一幅：离它交上一幅隔了这么久。
    func sourceGap(_ nanos: Int64) {
        guard Self.pause.contains(nanos) else { return }
        lock.withLock {
            hitches.pauses += 1
            hitches.longestPauseNanos = max(hitches.longestPauseNanos, nanos)
        }
    }

    /// 到此刻为止卡过、顿过几下。
    var hitchesSnapshot: Hitches { lock.withLock { hitches } }

    /// 上一次记过之后又卡过、顿过就给出来（并从这一刻起重新找「最久的一次」）；没有新的给 nil。要拿着锁调。
    private func hitchesToNoteLocked() -> Hitches? {
        guard hitches.slow != notedHitches.slow || hitches.pauses != notedHitches.pauses else { return nil }
        defer {
            notedHitches = (hitches.slow, hitches.pauses)
            (hitches.slowestNanos, hitches.longestPauseNanos) = (0, 0)
        }
        return hitches
    }

    /// 收场时：上一笔进度之后又卡过、顿过的，补记一笔。
    func noteHitchesAtClose() {
        let (notes, due) = lock.withLock { (self.notes, hitchesToNoteLocked()) }
        if let notes, let due { Self.note(due, to: notes) }
    }

    private static func note(_ hitches: Hitches, to notes: any DiagnosticNotes) {
        notes.note(
            "easyconn.video.hitches",
            [
                "slow": "\(hitches.slow)", "slowestMs": "\(hitches.slowestNanos / 1_000_000)",
                "pauses": "\(hitches.pauses)", "longestPauseMs": "\(hitches.longestPauseNanos / 1_000_000)",
            ])
    }

    /// 进度往哪记、钟怎么读。不给就不记（只留收场那一笔）。不另挂定时器：每应答一次拉帧顺手看一眼钟，
    /// 所以车机不来拉的时候（它在别的界面）也不记——那时本来就没有进度。
    func reportProgress(now: @escaping @Sendable () -> Int64, to notes: (any DiagnosticNotes)?) {
        lock.withLock {
            self.now = now
            self.notes = notes
        }
    }

    /// 一次拉帧请求得到了应答。
    func answered(waitedNanos: Int64, empty: Bool) {
        struct Due {
            let notes: any DiagnosticNotes
            let afterMillis: Int64
            let stats: SinkPullStats
            let losses: QueueLosses
            let hitches: Hitches?
        }
        let due = lock.withLock { () -> Due? in
            stats.pulls += 1
            if empty { stats.emptyPulls += 1 }
            stats.waitNanos += max(waitedNanos, 0)
            guard let now, let notes else { return nil }
            let at = now()
            guard let first = firstAnswerAt else {
                firstAnswerAt = at
                return nil
            }
            guard at - first >= Self.progressMark(after: marksPassed) else { return nil }
            // 隔了很久才又来拉（车机切走又回来）：中间落下的几档只记这一笔。
            while at - first >= Self.progressMark(after: marksPassed) { marksPassed += 1 }
            return Due(
                notes: notes, afterMillis: (at - first) / 1_000_000, stats: stats, losses: losses,
                hitches: hitchesToNoteLocked())
        }
        guard let due else { return }
        // 进度那一笔之后紧跟着：这一段里卡过、顿过的。
        defer { if let hitches = due.hitches { Self.note(hitches, to: due.notes) } }
        let average = Double(due.stats.waitNanos) / Double(due.stats.pulls) / 1_000_000
        due.notes.note(
            "easyconn.progress",
            [
                "afterMs": "\(due.afterMillis)", "pulls": "\(due.stats.pulls)",
                "empty": "\(due.stats.emptyPulls)", "avgWaitMillis": String(format: "%.1f", average),
                "dropped": "\(due.losses.dropped)", "jumps": "\(due.losses.jumps)",
                "clears": "\(due.losses.clears)", "skipped": "\(due.losses.skipped)",
            ])
    }

    /// 整队清空、从队里的关键帧接上，每发生一次当场记一笔，各记头这么多次（多出来的靠进度和总账里的累计数
    /// 知道）。进度那一笔一分钟才一次，只看得出「这一分钟里清过几回」，看不出是哪一刻——和网卡的那一下、手机
    /// 那头的日志对不上时刻。
    static let notedLossEvents = 20
    /// 整队清空的头这么多次，把当时折线索用的原始数（每幅多大、接收端隔多久来要下一幅）也列在那一笔里。
    /// 判法还只在测试台上对过；真手机、实车上头几次清队的原始数留下来，事后可以拿别的判法重算。一笔最多
    /// 1800 个字符，一条会话最多多记十几 KB。
    static let listedLossEvents = 8

    /// 待发队列那头的数变了就报过来一次：进度和收场的总账都带着最新的这一份（最后一次应答拉帧之后
    /// 又丢的也算得进去）。清空了、跳了的那一次另记一笔（`easyconn.video.cleared` / `easyconn.video.jumped`：
    /// 第几次、这一次从队里清掉几帧）。
    ///
    /// - Parameters:
    ///   - evidence: 整队清空的那一刻，慢在哪一头的线索（见 `PaceEvidence`）。清空的那一笔带上它：
    ///     一趟里每一次清队当时像是链路带不走还是接收端慢，按时刻读得出来。
    ///   - recent: 这份线索是拿哪些画面折的。头 `listedLossEvents` 次清空把它们的原始数也列出来。
    func report(_ reported: QueueLosses, evidence: PaceEvidence? = nil, recent: [PictureTurnaround] = []) {
        let (notes, previous) = lock.withLock { () -> ((any DiagnosticNotes)?, QueueLosses) in
            defer { losses = reported }
            return (self.notes, losses)
        }
        guard let notes else { return }
        let dropped = "\(reported.dropped - previous.dropped)"
        if reported.clears > previous.clears, reported.clears <= Self.notedLossEvents {
            if let evidence {
                notes.note(
                    "easyconn.video.cleared",
                    [
                        "n": "\(reported.clears)", "dropped": dropped, "cause": evidence.verdict.rawValue,
                        "kbps": evidence.kilobitsPerSecond.map { "\($0)" } ?? "-",
                        "atOneRatePercent": evidence.atOneRatePercent.map { "\($0)" } ?? "-",
                        "otherSizes": "\(evidence.otherSizes)", "pictures": "\(evidence.pictures)",
                        "recent": reported.clears <= Self.listedLossEvents
                            ? PaceEvidence.listed(recent) : "-",
                    ])
            } else {
                notes.note("easyconn.video.cleared", ["n": "\(reported.clears)", "dropped": dropped])
            }
        }
        if reported.jumps > previous.jumps, reported.jumps <= Self.notedLossEvents {
            notes.note("easyconn.video.jumped", ["n": "\(reported.jumps)", "dropped": dropped])
        }
    }

    var snapshot: SinkPullStats { lock.withLock { stats } }
    var lossesSnapshot: QueueLosses { lock.withLock { losses } }

    /// 往视频口上发了一幅画面（空帧不算）。
    func sentPicture() { lock.withLock { picturesSent += 1 } }

    /// 待发队列里最旧的一帧是什么时刻入队的（队空着是 nil）。队头换了就报过来。
    func queueHead(_ enqueuedAt: Int64?) { lock.withLock { queueHeadAt = enqueuedAt } }

    /// 此刻的几样数，给界面上的实时状态看：这条会话累计发了几幅、没送到几幅、整队清空过几次，和队里最旧
    /// 的一帧已经等了多久。读它不等人（只拿一下这把锁）。
    struct Live: Equatable {
        var picturesSent = 0
        /// 没送到接收端的：积压、滞留清掉的（整队清空和跳到关键帧时丢的都在里面），加上等关键帧时到了又
        /// 用不上、当场扔掉的。
        var notDelivered = 0
        var clears = 0
        var backlogMillis = 0
    }

    /// 同上，时刻取进度用的那只钟（`reportProgress` 给的；没给过就当 0）。
    var liveNow: Live {
        let clock = lock.withLock { now }
        return live(at: clock?() ?? 0)
    }

    func live(at now: Int64) -> Live {
        lock.withLock {
            Live(
                picturesSent: picturesSent, notDelivered: losses.dropped + losses.skipped,
                clears: losses.clears,
                backlogMillis: queueHeadAt.map { Int(max(now - $0, 0) / 1_000_000) } ?? 0)
        }
    }
}

actor MediaChannel {
    /// 队里排着的一帧。出队时还要知道它是不是关键帧（见 `PictureTurnaround.keyframe`）。
    private struct Queued: Sendable {
        let data: Data
        let keyframe: Bool
    }

    private var core: MediaRecoveryQueue<Queued>
    private let now: @Sendable () -> Int64
    private let prefetch: Int
    private let holdNanos: UInt64
    private var transport: (any Transport)?
    /// 当前这条视频连接是会话里的第几条（见 `attach`）。
    private var link = 0
    private var keyframeSink: (@Sendable () -> Void)?
    /// 每次要发一个单元、每次收到拉帧请求时调：此刻是不是「该车机来拉了」——我们把它要的都答完了
    /// （信用不大于 0）。信用大于 0 是该我们动（没帧可发，最多压到保活到点）。判活据此知道视频口上
    /// 此刻该不该有车机的数据。
    ///
    /// 第二个参数是这件事从哪一刻算起（`stamp` 给的时刻）。
    ///
    /// **在把应答交给传输之前调，不等它发完**：发这一下可能挂很久（对端不收），而「该车机来拉了」的钟
    /// 从我们把应答交出去就在走；并且对端拿到这次应答的时候，这件事已经记下了（仿真里用例看到帧到了
    /// 就去拨钟，回调要是排在发送之后，可能还没轮到）。
    private var flow: (@Sendable (_ carOwesPull: Bool, _ since: Int64) -> Void)?
    /// 取「此刻」（会话的时钟）。和 `flow` 一起给。
    private var stamp: @Sendable () -> Int64 = { 0 }
    private var credit = 0
    private var livenessTask: Task<Void, Never>?
    /// 每起或每取消一个保活定时器加一；定时器醒来时凭它确认自己仍是当前这一个。
    private var livenessEpoch = 0
    /// 保活已到点、欠车机一个空帧（由 `pump()` 在轮到它时决定发不发）。
    private var emptyFrameDue = false
    /// 有一轮 `pump()` 正在跑（可能正挂在 `send` 上）。
    private var pumping = false
    /// 接收端每换一次画面尺寸加一（由会话给）。比它旧的帧是按上一个尺寸放行的，不再收。
    private var formatEpoch = 0
    /// 到了、还没答的拉帧请求各是什么时刻到的（按先后）。提前发出去的帧对应的请求不进这里。
    private var waitingPulls: [Int64] = []
    private let counters: PullCounters?
    /// 整队清空之后向源要过几次关键帧。
    private var clears = 0
    private var reportedLosses = QueueLosses()
    private var reportedQueueHead: Int64?
    /// 会话收尾了（见 `close`）。
    private var closed = false
    /// 内容源上一幅是什么时刻交来的。视频口没了就忘掉（见 `detach`）。
    private var lastPictureFromSourceAt: Int64?
    /// 往线上写画面花掉的时间累计、正在写的那一下是什么时刻开始的、送出去了几幅画面（空帧不算）。
    /// 写占了一半以上的时间肯定是链路带不走；反过来不成立——真 TCP 上系统的发送缓冲把写都吸走了，链路再窄
    /// 写也几乎不花时间（见 `PaceEvidence`）。
    private var sendBusyNanos: Int64 = 0
    private var sendBeganAt: Int64?
    private var picturesSent = 0
    /// 交给线上、车机还没回头来要下一个的那几个单元（按先后）：各多少字节（空帧是 0）、是不是关键帧、
    /// 哪一刻交出去的。最多 `prefetch + 1` 个。
    private var onTheWay: [(bytes: Int, keyframe: Bool, handedAt: Int64)] = []
    /// 这条视频连接上，上一个拉帧请求是哪一刻到的（还没来过是 nil）。
    private var lastPullAt: Int64?
    /// 最近送到的画面各多大、车机隔了多久回头来要下一幅（最近的 `PaceEvidence.kept` 幅）。
    private var turnarounds: [PictureTurnaround] = []
    /// 刚才那次整队清空时的线索和折它用的画面，等着随清空的那一笔记下去（见 `reportLossesIfChanged`）。
    private var evidenceAtClear: (evidence: PaceEvidence, recent: [PictureTurnaround])?
    /// 上一次整队清空的时刻和那一刻的两个累计数。
    private var lastClear: (at: Int64, busy: Int64, pictures: Int)?
    /// 「跟不上」这条会话里报过了（只报一次）。
    private var fellBehind = false
    /// 接连清了两次队、等着接收端接着取够数再报的那一份，和这之后它已经取走了几幅
    /// （见 `picturesToConfirmFallingBehind`）。
    private var unconfirmedFallingBehind: (report: FallingBehind, takenSince: Int)?
    private let onFallingBehind: (@Sendable (FallingBehind) -> Void)?

    /// 接连清队：内容源出画面的速度，这条视频口长期送不出去。
    struct FallingBehind: Sendable, Equatable {
        /// 慢在哪一头。两次清队之间一半以上的时间花在往线上写，是链路带不走（系统的发送缓冲都满了）；
        /// 不然看 `evidence`。
        var cause: PaceEvidence.Verdict
        /// 两次清队之间接收端每秒实际取走几幅。
        var takenPerSecond: Int
        /// 两次清队隔了多久（毫秒）、其中往线上写占了百分之几。
        var withinMillis: Int64
        var busyPercent: Int
        /// 这段时间（`fallingBehindWindow` 之内）送到的画面折出来的线索，和这些画面本身（按先后）。
        var evidence: PaceEvidence
        var recent: [PictureTurnaround]
    }

    /// 这么久之内整队清空两次，就算「跟不上」：清一次可能只是卡了一下；接连清，是内容源出得比这条口送得
    /// 出去的快，只要画面在动就会一直清下去——每清一次手机都要把编码从头来一遍，画面一直是刚开始编的样子。
    /// 测试台上（软件解码的车机，每秒解 35–45 幅）按 60 幅送，两次清队隔 1–2 秒。
    static let fallingBehindWindow = TimeSpan.seconds(10)
    /// 两次清队之间接收端至少真的取走过这么多幅，才可能是「跟不上」。一幅都没取——连接断了、对端不动了——
    /// 不是「跟不上现在的帧率」，那归判活管。
    static let minimumTakenBetweenClears = 1
    /// 两次清队之后，接收端又接着取走了这么多幅才往上报。连接快断时（如离车、车机熄火）也会接连清队，
    /// 若 Wi‑Fi 断开数秒期间一帧未取就报「跟不上」，上层会误劝降帧；真跟不上的接收端清完队仍会持续取帧，
    /// 连接断掉的取不满此阈值，因此不会误报。
    static let picturesToConfirmFallingBehind = 60

    /// 试验性视频背压滞回阈值：入队深达高水位报 true，出队/清队降回低水位报 false。
    static let backpressureHighDepth = 4
    static let backpressureLowDepth = 1
    private let onBackpressure: (@Sendable (Bool) -> Void)?
    private var reportedBackpressure = false

    /// 这里几个参数的缺省值只是给单元测试直接构造时用的；产品用的默认值在
    /// `EasyConnReverseSink.defaultMaxDepth` / `defaultMaximumFrameAge` / `defaultPrefetch`。
    init(
        maxDepth: Int = 8, maximumFrameAge: TimeSpan? = nil, prefetch: Int = 1,
        holdNanos: UInt64 = 80_000_000, now: @escaping @Sendable () -> Int64 = { 0 },
        counters: PullCounters? = nil, onFallingBehind: (@Sendable (FallingBehind) -> Void)? = nil,
        onBackpressure: (@Sendable (Bool) -> Void)? = nil
    ) {
        core = MediaRecoveryQueue(maxDepth: maxDepth, maximumFrameAge: maximumFrameAge)
        self.counters = counters
        self.onFallingBehind = onFallingBehind
        self.onBackpressure = onBackpressure
        self.now = now
        self.prefetch = max(0, prefetch)
        self.holdNanos = holdNanos
    }

    /// 媒体通道就绪：登记传输与「要关键帧」回调，并尝试把已积压的帧推出去。
    ///
    /// - Parameter link: 这是会话里的第几条视频连接（车机应用从后台回来时会换一条新的）。
    func attach(
        _ transport: any Transport, link: Int = 0, keyframeSink: @escaping @Sendable () -> Void,
        flow: (@Sendable (_ carOwesPull: Bool, _ since: Int64) -> Void)? = nil,
        stamp: @escaping @Sendable () -> Int64 = { 0 }
    ) async {
        guard !closed else { return }
        self.transport = transport
        self.link = link
        self.keyframeSink = keyframeSink
        self.flow = flow
        self.stamp = stamp
        await pump()
    }

    /// 源产出一帧：入队并尝试推送（可领先车机 prefetch 帧）。
    /// 已有一轮推送在跑时入队即返回，不等这一帧上线。
    ///
    /// - Parameter formatEpoch: 这一帧是按第几个画面尺寸放行的（见 `discardQueued`）。
    func enqueue(_ data: Data, keyframe: Bool, formatEpoch epoch: Int = 0) async {
        // 放行之后、入队之前接收端换了尺寸：这一帧是旧尺寸的，和清掉的那些一样不要。
        guard epoch >= formatEpoch else { return }
        let at = now()
        if let last = lastPictureFromSourceAt { counters?.sourceGap(at - last) }
        lastPictureFromSourceAt = at
        if core.enqueue(Queued(data: data, keyframe: keyframe), keyframe: keyframe, nowNanos: at) {
            askForKeyframe()
        }
        reportLossesIfChanged()
        reportQueueHeadIfChanged()
        await pump()
    }

    /// 重连补帧：把上一个关键帧立刻推给车机（车机先解出上一帧画面，不黑屏干等新 IDR），
    /// 随后进入等关键帧态——丢掉引用了缺失参考帧的增量，直到源补的新 IDR 到达才恢复正常。
    ///
    /// - Parameters:
    ///   - onlyWhileWaiting: 只在这条通道还在等关键帧时才补（画面这一路中途回来时用）。
    ///     换上一条新的视频连接时通道就进了等关键帧态；源的新关键帧要是已经先排进来了，就不在等了——
    ///     这时再补一个更旧的，车机会先出新画面、再跳回旧画面。通道没在等也说明这条连接上不缺关键帧
    ///     （连接没换过：车机屏上的画面比补的这一个还新）。
    ///   - formatEpoch: 这个关键帧是按第几个画面尺寸取出来的。取出来之后、交到这里之前接收端换了尺寸
    ///     的话（见 `discardQueued`），它是旧尺寸的，和清掉的那些一样不要——车机拿新尺寸校验首帧，
    ///     对不上就一直黑着。
    /// - Returns: 补没补（没补的两种：这一个是旧尺寸的；只在等关键帧时才补、而通道没在等）。
    @discardableResult
    func prime(_ keyframe: Data, formatEpoch epoch: Int = 0, onlyWhileWaiting: Bool = false) async -> Bool {
        guard !closed, epoch >= formatEpoch else { return false }
        if onlyWhileWaiting, !core.isWaitingForKeyframe { return false }
        // 入队与进入等关键帧态之间不留挂起点：否则这中间入队的增量帧会跟在补帧后面被发出去。
        core.enqueue(Queued(data: keyframe, keyframe: true), keyframe: true, nowNanos: now())
        core.beginWaitingForKeyframe()
        reportQueueHeadIfChanged()
        await pump()
        return true
    }

    /// 车机发来一个 0x72：加一点信用并尝试推送；仍无帧则起保活超时。
    func grantCredit() async {
        let arrived = stamp()
        cameBackForMore()
        if credit < 0 {
            // 它要的这一帧我们已经提前发过了：没让它等。
            counters?.answered(waitedNanos: 0, empty: false)
        } else {
            waitingPulls.append(arrived)
        }
        credit += 1
        flow?(credit <= 0, arrived)
        await pump()
        scheduleLivenessIfWaiting()
    }

    /// 会话收尾了：放下连接，**从此什么都不再往线上写**——之后再来的 `attach` 不作数（手里没有连接，入队的、
    /// 来要的都写不出去），补帧也说没补。
    ///
    /// 收尾和「车机新连上一条视频口」会前后脚：新连接在会话的锁里记下了、还没接到这条通道上，会话就收了
    /// 尾，把那条连接交出去留着晚点关（留着的这段时间里不许往上写：断着网去写，系统会把连接废掉），或者
    /// 当场关掉。接着那一头走到 `attach`，要是还认，这条通道就又握着那条连接，下一帧会写上去。
    func close() {
        closed = true
        cancelLiveness()
        giveUpOnWhatIsOnTheWay()
        transport = nil
        if reportedBackpressure {
            reportedBackpressure = false
            onBackpressure?(false)
        }
    }

    /// 这条视频口到此为止：交出去、接收端还没回头来要下一个的那几个单元不会再有回音了。最早的那个是画面
    /// 的话，它到这一刻已经等了多久报给 `counters`（等得久的记一笔「停了一段、没等到它回头」，见
    /// `PullCounters.neverTook`）。算法和 `cameBackForMore` 一样；这条连接上它一次都没来要过的，从交出去算起。
    private func giveUpOnWhatIsOnTheWay() {
        defer { onTheWay.removeAll() }
        guard let unit = onTheWay.first, unit.bytes > 0 else { return }
        counters?.neverTook(now() - max(lastPullAt ?? unit.handedAt, unit.handedAt))
    }

    /// 视频口没了（车机应用退到后台时它自己关的），会话还在：放下这条连接，队里的帧全丢，
    /// 已经收到的拉帧请求作废。车机回来时会连一条新的，再 `attach`；那时从关键帧接上。
    ///
    /// - Parameter link: 没了的是第几条连接。这时已经换上更新的一条了就什么都不做——旧连接的读循环
    ///   收尾得晚（车机切走又马上切回来时会碰到），不能把新接上的那条放下。不给就是放下当前这条。
    func detach(link closed: Int? = nil) {
        if let closed, closed < link { return }
        cancelLiveness()
        transport = nil
        credit = 0
        waitingPulls.removeAll()
        // 交出去没回音的那几个单元不会再有回音了；下一条连接上头一次来要也不对应哪个单元。
        giveUpOnWhatIsOnTheWay()
        lastPullAt = nil
        // 视频口没了的这一段，画面不往这里交（车机在别的界面、或者它在重建画面的口）：接上之后的头一幅
        // 离上一幅隔了多久，不是内容源顿了。
        lastPictureFromSourceAt = nil
        emptyFrameDue = false
        while core.depth > 0 { _ = core.dequeue(nowNanos: now()) }
        core.beginWaitingForKeyframe()
        reportQueueHeadIfChanged()
    }

    /// 接收端换了画面尺寸：队里按旧尺寸编的帧都用不上了，全部丢掉；此后只收按第 `epoch` 个尺寸
    /// （或更新的）放行的帧，并且从关键帧接上。已经出队、正在往线上写的那一帧收不回来。
    func discardQueued(startingFormatEpoch epoch: Int) {
        formatEpoch = max(formatEpoch, epoch)
        while core.depth > 0 { _ = core.dequeue(nowNanos: now()) }
        core.beginWaitingForKeyframe()
        reportQueueHeadIfChanged()
    }

    var depth: Int { core.depth }
    var creditSnapshot: Int { credit }
    /// 预先发了、车机的拉帧请求还没处理到的有几幅；手上没有连接（视频口没了、收尾了）是 0。
    var framesAheadOfPulls: Int { transport == nil ? 0 : max(-credit, 0) }
    var recentTurnarounds: [PictureTurnaround] { turnarounds }

    // MARK: - 私有

    /// 把此刻该上线的东西按序发给车机。本通道**只有这里**调用 `transport.send`，且任一时刻至多一轮在跑。
    ///
    /// actor 在 `await` 上会放行别的调用：`send` 挂起期间，车机的 0x72、源的下一帧、保活定时器都能进来。
    /// 若它们各自出队各自发，两次 `send` 就并发了——各自跳到线程池上执行，谁先上线不确定，
    /// 增量帧乱序即车机花屏。所以已有一轮在跑时后来者直接返回；在跑的这一轮每次 `send` 回来都重读
    /// 队列、信用和传输，期间新到的帧与 0x72 由它接着发。
    private func pump() async {
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        while let transport, let unit = nextWireUnit() {
            // 信用在 `nextWireUnit` 里已经扣过：这里报的就是这次应答交出去之后的状态。
            flow?(credit <= 0, stamp())
            let began = now()
            sendBeganAt = began
            let sent = (try? await transport.send(unit)) != nil
            sendBusyNanos += max(now() - began, 0)
            sendBeganAt = nil
            guard sent else { return }
        }
    }

    /// 取下一个该上线的单元。有信用且有帧 → 帧；否则保活到点且车机仍在空等 → 空帧。
    /// 超龄/溢出清队时发「要关键帧」。
    ///
    /// 信用在这里**当场**扣，不等 `send` 返回：否则 `send` 挂起期间到的 0x72 会把在途这一帧正在应答的
    /// 那次拉取也算成「车机在空等」，白起一个保活定时器。
    private func nextWireUnit() -> Data? {
        if credit > -prefetch {
            let before = core.stats.keyframeRequests
            let frame = core.dequeue(nowNanos: now())
            if core.stats.keyframeRequests > before { askForKeyframe() }
            // 出队时也会清（队头滞留太久）：先把数报了，下面记应答时进度里带的才是这一刻的。
            reportLossesIfChanged()
            reportQueueHeadIfChanged()
            if let frame {
                cancelLiveness()
                emptyFrameDue = false
                credit -= 1
                picturesSent += 1
                counters?.sentPicture()
                onTheWay.append((frame.data.count, frame.keyframe, now()))
                countAnswer(empty: false)
                // 线级封帧：4 字节长度前缀 + 裸 Annex-B 帧体（车机先读长度再读帧体）。
                return EasyConnFraming.pullFrame(frame.data)
            }
        }
        guard emptyFrameDue else { return nil }
        emptyFrameDue = false
        guard credit > 0, core.depth == 0 else { return nil }
        credit -= 1
        onTheWay.append((0, false, now()))
        countAnswer(empty: true)
        // 空帧：4 字节长度前缀为 0、无帧体——车机读到长度 0 后短暂等待（约 30 ms）再拉下一帧。
        return EasyConnFraming.le(0)
    }

    /// 要发出去的这个单元答的是最早到的那个还没答的拉帧请求：记它等了多久。没有在等的请求
    /// （这一帧是提前发的）就不记，等那个请求到了再记。
    private func countAnswer(empty: Bool) {
        guard !waitingPulls.isEmpty else { return }
        counters?.answered(waitedNanos: stamp() - waitingPulls.removeFirst(), empty: empty)
    }

    /// 整队清空了：向源要一个关键帧。真的要了才记数——视频口还没接上的时候没处要。
    private func askForKeyframe() {
        guard let keyframeSink else { return }
        clears += 1
        keyframeSink()
        let at = now()
        let recent = turnarounds.filter { at - $0.at <= Self.fallingBehindWindow.nanos }
        let evidence = PaceEvidence(recent)
        evidenceAtClear = (evidence, recent)
        clearedForPace(at: at, evidence: evidence, recent: recent)
    }

    /// 整队清空了一次：和上一次隔得近（`fallingBehindWindow` 之内）就是「跟不上」，一条会话报一次。
    private func clearedForPace(at: Int64, evidence: PaceEvidence, recent: [PictureTurnaround]) {
        // 正在写的那一下也算进去：写真的卡住时，清队多半就发生在它卡着的时候。
        let busy = sendBusyNanos + (sendBeganAt.map { max(at - $0, 0) } ?? 0)
        defer { lastClear = (at, busy, picturesSent) }
        guard !fellBehind, unconfirmedFallingBehind == nil, let last = lastClear, at > last.at,
            at - last.at <= Self.fallingBehindWindow.nanos,
            recent.count(where: { $0.at > last.at }) >= Self.minimumTakenBetweenClears
        else { return }
        let elapsed = at - last.at
        let wrote = min(max(busy - last.busy, 0), elapsed)
        // 先不报：等接收端接着取够数（见 `picturesToConfirmFallingBehind`）。
        unconfirmedFallingBehind = (
            FallingBehind(
                cause: wrote * 2 >= elapsed ? .link : evidence.verdict,
                takenPerSecond: Int(
                    (Int64(picturesSent - last.pictures) * 1_000_000_000 + elapsed / 2) / elapsed),
                withinMillis: elapsed / 1_000_000, busyPercent: Int(wrote * 100 / elapsed),
                evidence: evidence, recent: recent), 0
        )
    }

    /// 接收端又取走了一幅：等着报的「跟不上」数一幅，够数了就报。
    private func tookOneMore() {
        guard var waiting = unconfirmedFallingBehind else { return }
        waiting.takenSince += 1
        guard waiting.takenSince >= Self.picturesToConfirmFallingBehind else {
            unconfirmedFallingBehind = waiting
            return
        }
        unconfirmedFallingBehind = nil
        fellBehind = true
        onFallingBehind?(waiting.report)
    }

    /// 车机又来要一个：它是读完、用掉上一个单元才来要的（见本类型开头），所以最早交出去的那个单元到这一刻
    /// 算用完了。它用这一个花的时间，从它能动手的那一刻算起：上一个用完了（它上一次来要），并且这一个我们也
    /// 交出去了——我们提前发的从前者算，它空等着我们的从后者算。
    ///
    /// 一条连接上的头一次来要不对应哪个单元（它还什么都没用）。空帧不算画面，不记。
    private func cameBackForMore() {
        let at = now()
        defer { lastPullAt = at }
        guard let last = lastPullAt, !onTheWay.isEmpty else { return }
        let unit = onTheWay.removeFirst()
        guard unit.bytes > 0 else { return }
        turnarounds.append(
            PictureTurnaround(
                at: at, bytes: unit.bytes, keyframe: unit.keyframe, nanos: at - max(last, unit.handedAt)))
        if turnarounds.count > PaceEvidence.kept { turnarounds.removeFirst() }
        counters?.took(at - max(last, unit.handedAt))
        tookOneMore()
    }

    /// 待发队列的队头换了（入队、出队、清掉）就把它是什么时刻入队的报给 `counters`：界面上的「积压多久」是
    /// 从那边读的（读的人不进这个 actor、不等它）。
    private func reportQueueHeadIfChanged() {
        let head = core.oldestEnqueuedNanos
        if head != reportedQueueHead {
            reportedQueueHead = head
            counters?.queueHead(head)
        }
        if !reportedBackpressure, !closed, core.depth >= Self.backpressureHighDepth {
            reportedBackpressure = true
            onBackpressure?(true)
        } else if reportedBackpressure, closed || core.depth <= Self.backpressureLowDepth {
            reportedBackpressure = false
            onBackpressure?(false)
        }
    }

    /// 待发队列没送到的帧的累计数变了就报给 `counters`。
    private func reportLossesIfChanged() {
        let losses = QueueLosses(
            dropped: core.stats.droppedByDepth + core.stats.droppedByBytes + core.stats.droppedByAge,
            jumps: core.stats.resumedFromQueuedKeyframe, clears: clears,
            skipped: core.stats.skippedAwaitingKeyframe)
        guard losses != reportedLosses else { return }
        reportedLosses = losses
        counters?.report(losses, evidence: evidenceAtClear?.evidence, recent: evidenceAtClear?.recent ?? [])
        evidenceAtClear = nil
    }

    private func scheduleLivenessIfWaiting() {
        guard credit > 0, holdNanos > 0, livenessTask == nil, core.depth == 0 else { return }
        livenessEpoch += 1
        let epoch = livenessEpoch
        let hold = holdNanos
        livenessTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: hold)
            await self?.livenessFire(epoch)
        }
    }

    /// 保活超时：车机还在等但持续无帧 → 欠它一个空帧，交给 `pump()` 排在在途的帧之后发，
    /// 避免车机拉帧读循环永久挂住。
    private func livenessFire(_ epoch: Int) async {
        // 取消只是让定时器的 sleep 提前返回，它照样会走到这里：被取消的不是到点，不算数。
        guard epoch == livenessEpoch else { return }
        livenessTask = nil
        emptyFrameDue = true
        await pump()
    }

    private func cancelLiveness() {
        livenessTask?.cancel()
        livenessTask = nil
        livenessEpoch += 1
    }
}

/// 一次性协商结果：先到先得（控制环成功 / 流结束失败 / 看门狗超时），竞态安全。
actor FormatPromise {
    private var result: Result<NegotiatedFormat, Error>?
    private var waiter: CheckedContinuation<NegotiatedFormat, Error>?

    func resolve(_ outcome: Result<NegotiatedFormat, Error>) {
        guard result == nil else { return }
        result = outcome
        waiter?.resume(with: outcome)
        waiter = nil
    }

    /// 只允许一个等待者（start 调用一次）。
    ///
    /// 等待的任务被取消时立刻以 `CancellationError` 返回，不必等到别人来给结果——握手被放弃
    /// （超时，或某条通道已经断了）时，调用方要能马上脱身。
    func value() async throws -> NegotiatedFormat {
        if let result { return try result.get() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // 进到这里之前任务可能已被取消（那时取消回调早跑过了，没有等待者可叫）。
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if let result {
                    continuation.resume(with: result)
                } else {
                    waiter = continuation
                }
            }
        } onCancel: {
            Task { await self.resolve(.failure(CancellationError())) }
        }
    }
}

/// 同一次投屏里跨会话的「上一个关键帧」（引用类型，被 struct Sink 的各次 connect 共享）。
/// 重连时立刻重发记着的关键帧，让车机先解出上一帧画面、不黑屏干等源补新 IDR。
/// 只在协商尺寸一致时才用——尺寸变了，旧帧的 SPS 过不了车机首帧校验，必须丢。
///
/// **只管同一次投屏里的重连**：一次投屏开始时（`EasyConnReverseSink.castBegins`）全部忘掉。
/// 若跨次投屏保留旧帧，新一次开投尚未出首帧时会误闪出上一次投屏的历史画面（甚至暴露上次的导航或通知）。
final class KeyframeCache: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: Data?
    private var width = 0
    private var height = 0
    private var storedAt: Int64 = 0
    private var sets: EasyConnMirrorVideo.ParameterSets?

    /// 源交来的画面里见过的参数集（最近的）。有的源只在开头单独交一次参数集，之后的关键帧不带：
    /// 车机每次重建解码器都要一个参数集打头的关键帧，得拿这里记着的补上。跨会话留着——重连之后源
    /// 不一定再交一次。新的一次投屏源是重新起的，会再交，所以和画面一起忘。
    var parameterSets: EasyConnMirrorVideo.ParameterSets? {
        get { lock.withLock { sets } }
        set { lock.withLock { sets = newValue } }
    }

    /// - Parameter now: 记下的时刻（会话的钟）。垫帧时拿它算这一幅是多久以前的。
    func store(_ frame: Data, width: Int, height: Int, at now: Int64 = 0) {
        lock.withLock {
            self.frame = frame
            self.width = width
            self.height = height
            storedAt = now
        }
    }

    /// 返回与给定尺寸匹配的缓存关键帧和它是什么时刻记下的；尺寸不符返回 nil（不能用，旧 SPS 会被车机首帧
    /// 校验拒）。
    func matching(width: Int, height: Int) -> (frame: Data, storedAt: Int64)? {
        lock.withLock {
            guard let frame, self.width == width, self.height == height else { return nil }
            return (frame, storedAt)
        }
    }

    /// 一次投屏开始了：上一次投屏留下的画面和参数集都不要了。
    func forget() {
        lock.withLock {
            frame = nil
            (width, height, storedAt) = (0, 0, 0)
            sets = nil
        }
    }
}

/// 各车机上一次会话收尾的时刻（引用类型，被 struct Sink 的各次 connect 共享）。
/// 只记连上过的会话：车机一条反连都没来过，它那边就没有会话要收。
final class SessionEndLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ends: [String: Instant] = [:]

    func note(_ peer: String, endedAt instant: Instant) {
        lock.withLock { ends[peer] = instant }
    }

    func lastEnd(of peer: String) -> Instant? {
        lock.withLock { ends[peer] }
    }
}

/// 上一条会话收尾时先没关的连接，替它留着，晚一点关。
///
/// 会话是判了失败、或链路报了断才收尾的时候，网多半正断着。这时候关连接，结束通知到不了车机——Wi‑Fi 短闪
/// 期间系统可能废掉部分连接，若在地址尚未配回时立刻关闭，FIN 发不出去，车机会握着旧会话等满约 10 秒超时，
/// 这期间的邀请只应答不执行。所以先不关：
/// - 下一次邀请的连接连上了（网通了），关**业务口的两条，紧接着关控制口**，随即发邀请。车机只认业务口：
///   关闭业务口即可让车机约 0.3–1.7 秒内释放旧会话；控制口紧跟其后一起关还可省去等待控制口超时的约 1 秒。
///   车机放手之前到的邀请只应答、不执行，靠重发的邀请接上。
/// - 邀请口没连上、但是车机明确拒的（占着旧会话时邀请口拒连），一样算网通了，一样关这三条
///   （`EasyConnReverseSink.closeHeldIfTheCarRefused`）。
/// - 视频口留到新会话建好再关：和别的一起关没有量过，它多半也是最先被废掉的那一条。
/// - 一直没有下一次的话，到时限全部关掉。
///
/// 不分哪条还活着，四条一起留：会话读到头的那一条，分不清是车机关的还是本机系统废的；已经断了的连接
/// 留着再关没有害处（车机先断的那种，留到下一次邀请连上也就是几百毫秒的事）。留着的这段时间里不读也不写：
/// 系统那套网络栈在断着的时候去写会把连接废掉。
final class HeldConnections: @unchecked Sendable {
    private struct Held {
        var first: [any Transport]
        var rest: [any Transport]
        var timer: (any CancelToken)?
        /// 这一批是第几次留下的。到时限的定时器只认自己那一批：定时器到点和「又留下一批」前后脚的时候，
        /// 旧定时器排好的那一下不能把新的一批关掉。
        var batch: Int
        var since: Instant
        var clock: any TimeSource
        var notes: (any DiagnosticNotes)?
    }

    private let lock = NSLock()
    private var held: [String: Held] = [:]
    private var batches = 0

    deinit {
        // 宿没了：定时器撤掉，还留着的连接关掉，什么都不剩。
        let leftovers = held.values
        for entry in leftovers { entry.timer?.cancel() }
        let transports = leftovers.flatMap { $0.first + $0.rest }
        if !transports.isEmpty {
            Task { for transport in transports { await transport.close() } }
        }
    }

    /// 留下这几条连接：`first` 是网通了就关的（业务口两条、控制口，关的时候照给的次序），`rest` 是留到
    /// 新会话建好才关的（视频口）。同一台车机上已经留着的接着留，时限从现在重新算。
    /// - Parameter ended: 哪几条口的读循环在交过来之前就自己到头了（会话说的，见
    ///   `EasyConnReverseSession.readsEnded`）；只记进现场记录，留和关照旧不分。不知道的给 nil，不记这一项。
    /// - Returns: 这一批的号（给 `expire` 用）；什么都没给就不留，返回 nil。
    @discardableResult
    func hold(
        first: [any Transport], rest: [any Transport], for peer: String, why: String, ended: [String]? = nil,
        clock: any TimeSource, limit: TimeSpan, notes: (any DiagnosticNotes)?
    ) -> Int? {
        guard !first.isEmpty || !rest.isEmpty else { return nil }
        let (old, batch) = lock.withLock { () -> ((any CancelToken)?, Int) in
            batches += 1
            let before = held[peer]
            held[peer] = Held(
                first: (before?.first ?? []) + first, rest: (before?.rest ?? []) + rest, timer: nil,
                batch: batches, since: before?.since ?? clock.now(), clock: clock, notes: notes)
            return (before?.timer, batches)
        }
        old?.cancel()
        // 到时限：没有等到下一次邀请，也关掉。
        let timer = clock.schedule(after: limit) { [weak self] in
            Task { await self?.expire(peer, batch: batch) }
        }
        // 挂定时器的这一下里，这一批可能已经被关掉或者被新的一批顶替了：那就不要这个定时器。
        let stale = lock.withLock { () -> Bool in
            guard held[peer]?.batch == batch else { return true }
            held[peer]?.timer = timer
            return false
        }
        if stale { timer.cancel() }
        var note = DiagnosticNote(
            topic: "easyconn.held",
            fields: [
                DiagnosticNote.Field("n", "\(first.count + rest.count)"), DiagnosticNote.Field("why", why),
            ])
        if let ended {
            note.fields.append(
                DiagnosticNote.Field("ended", ended.isEmpty ? "-" : ended.joined(separator: "+")))
        }
        notes?.record(note)
        return batch
    }

    /// 网通了：把这台车机上留着的、该先关的那几条关掉。没有别的要留到后面的，这一批就此结束。
    /// - Parameter trigger: 凭什么说网通了，记进现场记录（`invite` 邀请口连上了 / `refused` 邀请口被车机明确拒了）。
    func closeFirst(_ peer: String, by trigger: String) async {
        let (entry, done) = lock.withLock { () -> (Held?, Bool) in
            guard let entry = held[peer], !entry.first.isEmpty else { return (nil, false) }
            if entry.rest.isEmpty {
                held.removeValue(forKey: peer)
                return (entry, true)
            }
            held[peer]?.first = []
            return (entry, false)
        }
        guard let entry else { return }
        if done { entry.timer?.cancel() }
        for transport in entry.first { await transport.close() }
        Self.note(entry, closed: entry.first.count, by: trigger)
    }

    /// 把这台车机上还留着的都关掉（新会话建好了）。
    func closeAll(_ peer: String, by trigger: String) async {
        await close(peer, by: trigger, onlyBatch: nil)
    }

    /// 第 `batch` 批的时限到了：这台车机上留着的还是那一批就全部关掉；已经换成新的一批了就不动。
    func expire(_ peer: String, batch: Int) async {
        await close(peer, by: "limit", onlyBatch: batch)
    }

    private func close(_ peer: String, by trigger: String, onlyBatch: Int?) async {
        let entry = lock.withLock { () -> Held? in
            guard let entry = held[peer], onlyBatch == nil || entry.batch == onlyBatch else { return nil }
            held.removeValue(forKey: peer)
            return entry
        }
        guard let entry else { return }
        entry.timer?.cancel()
        for transport in entry.first + entry.rest { await transport.close() }
        Self.note(entry, closed: entry.first.count + entry.rest.count, by: trigger)
    }

    private static func note(_ entry: Held, closed: Int, by trigger: String) {
        let waited = (entry.clock.now().nanos - entry.since.nanos) / 1_000_000
        entry.notes?.note("easyconn.held.closed", ["n": "\(closed)", "by": trigger, "afterMs": "\(waited)"])
    }
}

/// 一次握手里邀请的计数：发出去几个，其中几个被答应；连邀请端口有几次到点没连通，发出去之后有几次到点
/// 没等到应答。
/// 重发邀请的任务不在握手的任务组里，握手超时来读数的时候它可能正在记，所以带锁。
final class InviteTally: @unchecked Sendable {
    private let lock = NSLock()
    private var sent = 0
    private var accepted = 0
    private var connectTimeouts = 0
    private var answerTimeouts = 0

    /// 一个邀请正要发出去。
    func noteSent() { lock.withLock { sent += 1 } }
    /// 刚记的那个邀请没能发出去，不算。
    func retractSent() { lock.withLock { sent -= 1 } }
    func noteAccepted() { lock.withLock { accepted += 1 } }
    /// 连邀请端口的一次尝试到点没连通，被放弃了。
    func noteConnectAbandoned() { lock.withLock { connectTimeouts += 1 } }
    /// 邀请发出去了，到点没等到应答。
    func noteAnswerTimeout() { lock.withLock { answerTimeouts += 1 } }
    var snapshot: (sent: Int, accepted: Int, connectTimeouts: Int, answerTimeouts: Int) {
        lock.withLock { (sent, accepted, connectTimeouts, answerTimeouts) }
    }
}

/// 握手走到了哪一步：四条反连各自到没到（交给握手了没有），车机的视频配置到了没有。
struct HandshakeProgress: Equatable {
    /// 业务口上交给握手的连接数：第一条是 C2P，第二条是 P2C。
    let businessConnections: Int
    let control: Bool
    let video: Bool
    /// 车机在控制口上发的视频配置（`0x10`）到了。
    let configured: Bool

    var c2p: Bool { businessConnections >= 1 }
    var p2c: Bool { businessConnections >= 2 }

    /// 按车机建连的先后（C2P → P2C → 控制口 → 视频配置 → 画面口），头一样还没到的。都到了是 "none"。
    var waitingFor: String {
        if !c2p { return "c2p" }
        if !p2c { return "p2c" }
        if !control { return "control" }
        if !configured { return "config" }
        if !video { return "video" }
        return "none"
    }
}

/// 一次握手里邀请的连接走哪条路由：在几种路由里轮换，哪一种没连通，下一次用下一种；连通了就不换。
/// 头一回换的时候叫一次 `onFirstSwitch`（记一笔用），之后不再叫。
/// 重发邀请的任务和握手并行，所以带锁。
final class InviteRouting: @unchecked Sendable {
    private let lock = NSLock()
    private let routes: [RouteHint]
    private let onFirstSwitch: @Sendable (_ from: RouteHint, _ to: RouteHint, _ reason: String) -> Void
    private var turn = 0

    init(
        routes: [RouteHint],
        onFirstSwitch: @escaping @Sendable (_ from: RouteHint, _ to: RouteHint, _ reason: String) -> Void
    ) {
        self.routes = routes
        self.onFirstSwitch = onFirstSwitch
    }

    /// 这一次该用的路由。
    var current: RouteHint { lock.withLock { routes[turn % routes.count] } }

    /// 这条路由是不是「钉在车机网段」的那一种，而且还有别的可以换。
    func isPinned(_ route: RouteHint) -> Bool {
        guard routes.count > 1, case .matchingSubnet = route else { return false }
        return true
    }

    /// 当前这一种没连通，换下一种。只有一种路由时什么都不做。
    func switchRoute(because reason: String) {
        guard routes.count > 1 else { return }
        let switched = lock.withLock { () -> (from: RouteHint, to: RouteHint)? in
            let from = routes[turn % routes.count]
            turn += 1
            return turn == 1 ? (from, routes[turn % routes.count]) : nil
        }
        if let switched { onFirstSwitch(switched.from, switched.to, reason) }
    }

    /// 记进现场记录的名字。
    static func label(_ route: RouteHint) -> String {
        switch route {
        case .any: return "any"
        case .interface: return "interface"
        case .matchingSubnet: return "peerSubnet"
        }
    }
}

/// 一次反向连接会话：三通道各自跑循环；视频拉帧式供给，触控回传成 InputEvent。
public final class EasyConnReverseSession: SinkSession, @unchecked Sendable {
    /// 车机触控坐标所在的空间：镜像视图的像素尺寸（`EasyConnCapture.viewSize`），和视图在屏区里的
    /// 留边偏移——车机发来的触控坐标少了这么多（`EasyConnCapture.viewOffset`）。
    private struct TouchSpace: Equatable {
        let width: Int
        let height: Int
        let offsetX: Int
        let offsetY: Int
    }

    /// 协商结果：码流格式（应答给车机、也是源该出的图）+ 触控换算正在用的视图。
    private struct Negotiation {
        var format: NegotiatedFormat
        var touch: TouchSpace
        /// 车机在会话中途改了尺寸、新尺寸的画面还没开始送的这段时间里：新视图先放在这，
        /// 触控照旧按 `touch`（屏上还是旧画面）。第一个新尺寸的关键帧进待发队列时换过去。
        var pendingTouch: TouchSpace?
        /// 尺寸对不上的画面不发：最近一个带参数集的关键帧写的编码尺寸和 `format` 不一样，或者车机刚在
        /// 会话中途改了尺寸。为真时所有画面都丢，直到来一个尺寸对的关键帧。
        var videoBlocked = false
        /// 这条会话还没有发过关键帧——车机的解码器是空的，增量帧发过去也解不了（没有参数集的帧当首帧，
        /// 车机的首帧校验直接拒掉）；或者刚丢掉了一帧超限的画面，后面的增量帧缺了参考；或者画面这一路
        /// 刚回来（车机不在投屏页面期间的帧都没发，见 `backToShowingLocked`）。
        /// 为真时增量帧都丢，直到来一个关键帧。
        var awaitingKeyframe = true
        /// 这是这条会话的第几个画面尺寸（从 0 起，车机每改一次尺寸加一）。
        var epoch = 0
        /// `videoBlocked` 期间丢了几帧。闸重新打开时记一笔、清零。
        var droppedWhileBlocked = 0
        /// 已经记过一笔的那个对不上的编码尺寸。源一直按它出的话不再重复记（每两秒一个关键帧，
        /// 记下去没有头）；换了一个尺寸、或者对上过之后又对不上，才再记。
        var mismatchNoted: String?
    }

    /// 一帧画面过了尺寸闸：是按第几个画面尺寸放行的，那个尺寸是多少。
    private struct Admission {
        let epoch: Int
        let width: Int
        let height: Int
    }

    /// 收到一次视频配置之后要办的事。
    private struct FormatUpdate {
        /// 这条会话的第一次配置（握手的一部分）。
        let first: Bool
        /// 会话中途再来的配置：此前的格式。
        let previous: NegotiatedFormat?
        /// 画面尺寸变了的话，新尺寸是第几个。
        let resizedEpoch: Int?
    }

    private let negotiationLock = NSLock()
    private var negotiation: Negotiation?

    /// 触控这一路的次序锁：「把车机的一次触控换算好、送给上层」和「触控换算换到新视图、把还按着的手指
    /// 放开」各是一步，互不穿插。不这样的话，按旧视图换算好的一次移动可能排在「放开」后面才送到，
    /// 上层会以为那根手指又按下了，而它之后的抬起已经被我们吞掉——手指就一直按着。
    /// 持着它往 `inputEvents` 里送东西是有意的：这把锁没有任何取消回调会拿（`inputEvents` 没有
    /// 退订回调），不会出现「握着任务状态锁的人等这把锁」。拿锁的次序：先它，后 `negotiationLock`。
    private let touchDelivery = NSLock()
    /// 还按着的手指（槽位 → 最后的位置）。`touchDelivery` 保护。
    private var heldTouches: [Int: NormalizedPoint] = [:]
    /// 触控换算换视图时被我们放开的手指：车机那头它还按着，之后为它发来的移动和抬起都不再往上送，
    /// 直到它抬起（或者重新按下）。`touchDelivery` 保护。
    private var releasedSlots: Set<Int> = []
    /// 协商格式。控制通道解出配置时就地写入（锁保护），这样同一任务紧接着解析触控时
    /// 立刻读到真实尺寸，而不是在 start() 尚未从 promise 恢复前误用 1080p 兜底值。
    public var negotiated: NegotiatedFormat {
        negotiationLock.withLock { negotiation?.format } ?? .hd1080p30
    }
    /// 协商格式，连同它是这条会话的第几个画面尺寸——同一步里取。给「按这个格式去取东西、过一会儿才交给
    /// 视频通道」的地方用：交的时候带上第几个尺寸，这一会儿里车机要是改了尺寸，视频通道认得出来。
    private var negotiatedWithEpoch: (format: NegotiatedFormat, epoch: Int) {
        negotiationLock.withLock { (negotiation?.format ?? .hd1080p30, negotiation?.epoch ?? 0) }
    }
    private let formats = StateBroadcast<NegotiatedFormat>()
    /// 这条会话要的格式：先给当前的，车机在同一条控制连接上再发一次视频配置时给新的。
    public var formatChanges: AsyncStream<NegotiatedFormat> { formats.subscribe() }
    /// 车机触控坐标的归一化基准，以及控制通道触控要加回去的留边偏移。
    private var touchSpace: (width: Int, height: Int, offsetX: Int, offsetY: Int) {
        let current = negotiationLock.withLock { negotiation?.touch }
        guard let current else {
            return (NegotiatedFormat.hd1080p30.width, NegotiatedFormat.hd1080p30.height, 0, 0)
        }
        return (current.width, current.height, current.offsetX, current.offsetY)
    }

    /// 车机发来一次触控：按当前的视图换算，送给上层，并记着哪些手指还按着。
    ///
    /// - Parameters:
    ///   - addingViewOffset: 控制口上的坐标比视图内的真实位置少一个留边偏移，要加回去；
    ///     旧参考工程的业务口触控不加（没有它少不少偏移的任何证据）。
    ///   - control: 是从第几条控制口上来的；业务口上来的给 nil。车机换了一条新的控制口之后，旧的那条上晚到
    ///     的不再收（照「没按下过就来的」算）：新口换上的那一刻按着的手指都放开了（见 `adoptControl`），
    ///     旧口上再来一个按下，就没有谁会来报它的抬起。
    @discardableResult
    private func deliverTouch(
        _ touch: EasyConnTouch.Event, addingViewOffset: Bool, control: Int? = nil
    ) -> TouchTally.Outcome {
        touchDelivery.withLock {
            var outcome = TouchTally.Outcome.orphan
            if control.map({ $0 >= touchControlGeneration }) ?? true {
                outcome = deliverTouchLocked(touch, addingViewOffset: addingViewOffset)
            }
            touchTally.count(outcome, slot: touch.slot)
            return outcome
        }
    }

    /// 触控认第几条控制口上来的（见 `deliverTouch`）。`touchDelivery` 保护。
    private var touchControlGeneration = 0

    /// 调用方须持 `touchDelivery`。返回这一下怎么了（送上去了、还是为什么没送），给触控的总账用。
    private func deliverTouchLocked(_ touch: EasyConnTouch.Event, addingViewOffset: Bool)
        -> TouchTally.Outcome
    {
        let space = touchSpace
        guard
            case .touch(let event)? = EasyConnTouch.inputEvent(
                from: touch, captureWidth: space.width, captureHeight: space.height,
                offsetX: addingViewOffset ? space.offsetX : 0,
                offsetY: addingViewOffset ? space.offsetY : 0)
        else { return .unplaced }
        // 手指编号只收 0–9。一根手指的事件只在它按下到抬起之间往上送：没按下过就来的移动（上层会
        // 当成凭空多出一根手指）和抬起都丢掉。
        guard EasyConnTouch.slots.contains(event.pointerID) else { return .badSlot }
        let outcome: TouchTally.Outcome
        switch event.phase {
        case .began:
            releasedSlots.remove(event.pointerID)
            heldTouches[event.pointerID] = event.point
            outcome = .down
        case .moved:
            guard !releasedSlots.contains(event.pointerID), heldTouches[event.pointerID] != nil else {
                return .orphan
            }
            heldTouches[event.pointerID] = event.point
            outcome = .move
        case .ended, .cancelled:
            guard releasedSlots.remove(event.pointerID) == nil, heldTouches[event.pointerID] != nil else {
                return .orphan
            }
            heldTouches[event.pointerID] = nil
            outcome = .up
        }
        inputContinuation.yield(.touch(event))
        return outcome
    }

    /// 收到的每一个业务包记一笔（`easyconn.c2p.packet`：通道、命令号、体长），心跳不记。
    ///
    /// 为的是回答一句话：**按方向盘的那一下，车机到底有没有发东西过来**。`easyconn.command.unhandled` 是
    /// 一条命令一条会话只记头一次，按键那一下来的是不是个熟号，从那份记录里看不出来；封顶防着车机不停换号发。
    ///
    /// `0x10600`（车机自定义数据）另把前 24 字节的内容记几回（`easyconn.packet.hex`）：方向盘键被包在这一层里
    /// 是已知的一种报法，头一次在实车上看到它长什么样，只能把内容记下来看。
    private func noteInboundPacket(_ packet: EasyConnFraming.Packet, on channel: String) {
        // 心跳两条不算：每两秒一次，记满一屏就看不见别的了。
        guard packet.command != 0x7000_0000, packet.command != 0x7000_0001 else { return }
        let isEnvelope = channel == "c2p" && packet.command == EasyConnExtended.command
        let verdict = lifecycle.withLock { () -> (room: Bool, head: Bool) in
            guard inboundPacketsNoted < Self.inboundNoteLimit else { return (false, false) }
            inboundPacketsNoted += 1
            guard isEnvelope, envelopeHeadsNoted < Self.envelopeHeadNoteLimit, packet.body.count >= 2
            else { return (true, false) }
            envelopeHeadsNoted += 1
            return (true, true)
        }
        guard verdict.room else { return }
        let name = "0x" + String(packet.command, radix: 16)
        notes?.note(
            "easyconn.c2p.packet",
            ["channel": channel, "command": name, "bytes": "\(packet.body.count)"])
        guard verdict.head else { return }
        let head = [UInt8](packet.body.prefix(24)).map { String(format: "%02x", $0) }.joined()
        notes?.note(
            "easyconn.packet.hex",
            ["channel": channel, "command": name, "bytes": "\(packet.body.count)", "hex": head])
    }

    /// 触控这一路的总账，由 `touchDelivery` 护着（见 `TouchTally`）。
    private var touchTally = TouchTally()
    /// 实体按键的总账，由 `lifecycle` 护着。
    private var buttonTally = ButtonTally()
    /// 这条会话里已经记了多少笔 `easyconn.c2p.packet`、以及 `0x10600` 的内容头记了几回。由 `lifecycle` 护着。
    private var inboundPacketsNoted = 0
    private var envelopeHeadsNoted = 0

    /// 控制口上来了一个 `0x20` 的包：数进总账；头一个包当场记一笔 `easyconn.touch.first`（包多长、哪一种、
    /// 送上去没有）——实车上头一次点屏幕，会话没正常收场也看得到这一笔。
    private func controlInput(_ packet: EasyConnFraming.Packet, generation: Int) {
        let outcome: TouchTally.Outcome
        var kind = "-"
        switch EasyConnTouch.parseControlEvent(packet) {
        case .touch(let touch):
            // 车机在控制通道上发的坐标比视图内的真实位置少一个留边偏移，这里加回去。
            outcome = deliverTouch(touch, addingViewOffset: true, control: generation)
            kind = "touch"
        case .key(let code):
            let event = EasyConnTouch.keyInputEvent(code: code)
            if let event { inputContinuation.yield(event) }
            outcome = event == nil ? .unknownKey : .key
            touchDelivery.withLock { touchTally.count(outcome, slot: nil) }
            kind = "key"
        case nil:
            outcome = packet.body.count < EasyConnTouch.minimumControlBody ? .tooShort : .unknownType
            touchDelivery.withLock { touchTally.count(outcome, slot: nil) }
        }
        let first = touchDelivery.withLock { () -> Bool in
            touchTally.packets += 1
            return touchTally.packets == 1
        }
        guard first else { return }
        notes?.note(
            "easyconn.touch.first",
            ["bytes": "\(packet.body.count)", "kind": kind, "outcome": outcome.rawValue])
    }

    /// 收场时记触控和实体按键的总账（各一笔；一下都没来过的不记）。不带坐标、不带键码。
    private func noteInputTotals() {
        let touches = touchDelivery.withLock { touchTally }
        if !touches.isEmpty { notes?.record(DiagnosticNote("easyconn.touch.totals", touches.noteFields)) }
        let buttons = lifecycle.withLock { buttonTally }
        if !buttons.isEmpty { notes?.record(DiagnosticNote("easyconn.button.totals", buttons.noteFields)) }
    }

    /// 触控换算换到了新视图：还按着的手指在上层那头放开（「取消」，位置是它最后报的位置）。
    /// 这些手指按下时屏上是旧画面，之后报来的坐标是新布局的，接着往上送会跳一下。
    /// 车机那头它们还按着：直到抬起，它们的移动和抬起都不再往上送。调用方须持 `touchDelivery`。
    private func releaseHeldTouchesLocked() {
        for (slot, point) in heldTouches.sorted(by: { $0.key < $1.key }) {
            releasedSlots.insert(slot)
            inputContinuation.yield(.touch(TouchEvent(phase: .cancelled, point: point, pointerID: slot)))
        }
        heldTouches.removeAll()
    }

    /// 一帧画面最多多少字节（见 `send` 里用它的地方）。
    ///
    /// 单帧画面大小上限（`3 × 宽 × 高 / 2`，按协商宽高未压缩单帧限幅）：超限帧接收端会出错，本端不发。
    static func frameByteLimit(width: Int, height: Int) -> Int {
        3 * width * height / 2
    }

    /// 带参数集的帧（关键帧）里写的编码尺寸，按车机首帧校验的算法算。帧不是参数集打头的、
    /// 或者参数集残缺到读不出宽高的，返回 nil。
    private static func codedSize(ofWireFrame frame: Data) -> (width: Int, height: Int)? {
        guard frame.count > 5, frame[frame.startIndex + 4] & 0x1F == 7 else { return nil }
        return EasyConnFirstFrameCheck.codedSizeReadFromStream(firstFrame: frame)
    }

    /// 源交来的关键帧整理不成车机要的样子（见 `EasyConnMirrorVideo.prepare`）：同一种原因只记一笔，
    /// 直到有一个整理得成的关键帧发出去。不向源要关键帧——再要一个也是同样的。
    private func keyframeUnusable(_ problem: EasyConnMirrorVideo.KeyframeProblem) {
        let first = negotiationLock.withLock { () -> Bool in
            guard unusableKeyframeNoted != problem else { return false }
            unusableKeyframeNoted = problem
            return true
        }
        guard first else { return }
        switch problem {
        case .noParameterSets:
            notes?.note("easyconn.video.keyframe.unusable", ["reason": "noParameterSets"])
        case .unsupportedProfile(let profile):
            notes?.note("easyconn.video.keyframe.unusable", ["reason": "profile", "profile": "\(profile)"])
        }
    }

    /// 源交来的码流自己说了什么，记给诊断（只读序列参数集和每帧第一个片头的头两个字段，不碰画面）：
    ///
    /// - 序列参数集第一次见到、或者换了：记一笔 `easyconn.video.stream`（档次、级别、尺寸、显示顺序的
    ///   编码方式、参考帧数、有没有声明「不重排」，见 `EasyConnMirrorVideo.streamFacts`）；
    /// - 第一次见到 B 片：记一笔 `easyconn.video.bslice`；
    /// - 三种片各见过多少帧，收场时记一笔（`noteSlices`）。
    ///
    /// 要回答的问题：这条码流会不会重排（有没有 B 片）、它有没有把「不重排」告诉解码器。没声明的话
    /// 解码器只能先攒几帧再出画，每一帧都晚（真接收端的软件解码器上量过，多约 100 毫秒）。
    private func noteStream(_ prepared: EasyConnMirrorVideo.Prepared) {
        let lead = prepared.parameterSets?.sequence.first
        let (changed, firstB) = negotiationLock.withLock { () -> (Bool, Bool) in
            var firstB = false
            switch prepared.slice {
            case .intra?: streamNoted.intra += 1
            case .predicted?: streamNoted.predicted += 1
            case .bidirectional?:
                streamNoted.bidirectional += 1
                firstB = !streamNoted.sawB
                streamNoted.sawB = true
            case nil: break
            }
            guard let lead, lead != streamNoted.sequence else { return (false, firstB) }
            streamNoted.sequence = lead
            return (true, firstB)
        }
        if changed, let lead {
            notes?.note("easyconn.video.stream", EasyConnMirrorVideo.streamFacts(sequenceParameterSet: lead))
        }
        if firstB { notes?.note("easyconn.video.bslice") }
    }

    /// 收场时把三种片各见过多少帧记一笔（一条会话一次；一帧画面都没见过就不记）。
    private func noteSlices() {
        let seen = negotiationLock.withLock { streamNoted }
        guard seen.intra + seen.predicted + seen.bidirectional > 0 else { return }
        notes?.note(
            "easyconn.video.slices",
            ["i": "\(seen.intra)", "p": "\(seen.predicted)", "b": "\(seen.bidirectional)"])
    }

    /// 尺寸闸：这一帧画面该不该发。该发返回它是按哪个尺寸放行的，不该发返回 nil。
    ///
    /// 车机拿应答给它的尺寸开解码器、校验首帧；编码尺寸对不上的画面它解不了（重连后尺寸变了而源还按
    /// 旧尺寸出，真接收端上实测是全程黑屏）。所以带参数集的帧先核对尺寸：对不上，这一帧和它后面的
    /// 增量帧都不发，直到来一个对得上的。没有参数集的帧（和参数集残缺、读不出宽高的帧）判断不了尺寸，
    /// 闸开着就放行。
    ///
    /// 另外，一条会话发出去的第一帧必须是关键帧：在那之前到的增量帧不发。它们是上一条会话断开前后源
    /// 攒下的（重连后尺寸变了的话还是旧尺寸的，而增量帧里没有尺寸可核对），车机反正解不了。
    private func admitVideo(_ frame: Data, keyframe: Bool) -> Admission? {
        let decision: AdmissionDecision
        if let coded = Self.codedSize(ofWireFrame: frame) {
            // 触控换算只会在带参数集的帧上换视图；换视图和放开还按着的手指，对触控那一路要是一步。
            decision = touchDelivery.withLock {
                let decision = decideAdmission(coded: coded, keyframe: keyframe)
                if decision.touchSwitched { releaseHeldTouchesLocked() }
                return decision
            }
        } else {
            decision = decideAdmission(coded: nil, keyframe: keyframe)
        }
        if let note = decision.note { notes?.note(note.topic, note.fields) }
        return decision.admission
    }

    private struct AdmissionDecision {
        var admission: Admission?
        /// 触控换算从这一帧起换到了新视图。
        var touchSwitched = false
        var note: (topic: String, fields: KeyValuePairs<String, String>)?
    }

    private func decideAdmission(coded: (width: Int, height: Int)?, keyframe: Bool) -> AdmissionDecision {
        var note: (topic: String, fields: KeyValuePairs<String, String>)?
        var touchSwitched = false
        let admission = negotiationLock.withLock { () -> Admission? in
            guard var current = negotiation else {
                let fallback = NegotiatedFormat.hd1080p30
                return Admission(epoch: 0, width: fallback.width, height: fallback.height)
            }
            defer { negotiation = current }
            let wanted = "\(current.format.width)x\(current.format.height)"
            if let coded {
                if coded.width == current.format.width, coded.height == current.format.height {
                    if current.videoBlocked {
                        note = (
                            "easyconn.video.size.matched",
                            ["size": wanted, "dropped": "\(current.droppedWhileBlocked)"]
                        )
                    }
                    current.videoBlocked = false
                    current.awaitingKeyframe = false
                    current.droppedWhileBlocked = 0
                    current.mismatchNoted = nil
                    // 新尺寸的画面从这一帧开始：触控也从这里起按新视图换算。
                    if let pending = current.pendingTouch {
                        current.touch = pending
                        current.pendingTouch = nil
                        touchSwitched = true
                    }
                } else {
                    // 源出的是多大、车机要的是多大，记一笔。
                    let produced = "\(coded.width)x\(coded.height)"
                    if current.mismatchNoted != produced {
                        current.mismatchNoted = produced
                        note = ("easyconn.video.size.mismatch", ["coded": produced, "negotiated": wanted])
                    }
                    current.videoBlocked = true
                }
            }
            guard !current.videoBlocked else {
                current.droppedWhileBlocked += 1
                return nil
            }
            if current.awaitingKeyframe {
                guard keyframe else { return nil }
                current.awaitingKeyframe = false
            }
            return Admission(
                epoch: current.epoch, width: current.format.width, height: current.format.height)
        }
        return AdmissionDecision(admission: admission, touchSwitched: touchSwitched, note: note)
    }

    /// 车机能力信息（收到 0x10010 后可用；真机上含 HUID/蓝牙/屏型/判活超时等）。
    ///
    /// 业务口的读循环写它，别的任务随时会读：读写都过 `lifecycle`（不要在已经拿着 `lifecycle` 的地方读它）。
    public private(set) var carInfo: EasyConnClientInfo? {
        get { lifecycle.withLock { carInfoStorage } }
        set { lifecycle.withLock { carInfoStorage = newValue } }
    }
    private var carInfoStorage: EasyConnClientInfo?

    public var receiverHasMicrophone: Bool? { carInfo?.supportMic }
    public var receiverIdentity: String? { carInfo?.identityAsAnnounced }

    public let inputEvents: AsyncStream<InputEvent>
    private let inputContinuation: AsyncStream<InputEvent>.Continuation
    /// 会话判失败时发一次（`markFailed` 是唯一的入口）；会话收尾时结束。握手期间用它提前结束等待：
    /// 某条通道已经断了，就不必等满握手时限。
    private let failures: AsyncStream<Void>
    private let failureContinuation: AsyncStream<Void>.Continuation
    /// 同样在判失败时发出，但可以有多个等待者、可以晚来（`closed()` 用它）。
    private let closedSignal = OneShotSignal()
    private let media: MediaChannel
    /// 车机回传的车载麦克风音频（`requestCarMic` 后，车端 `0x10060` 裸 PCM 流）。
    public let carMicAudio: AsyncStream<AudioFrame>
    private let carMicContinuation: AsyncStream<AudioFrame>.Continuation
    /// 上层让车机开录时给的参数。`requestCarMic` 写、业务口的读循环读，是两个任务：读写都过 `lifecycle`。
    private var micConfig: EasyConnMicUplink.StartConfig? {
        get { lifecycle.withLock { micConfigStorage } }
        set { lifecycle.withLock { micConfigStorage = newValue } }
    }
    private var micConfigStorage: EasyConnMicUplink.StartConfig?
    /// 正在录的那一次车机麦克风（`startMicrophone`）。由 `lifecycle` 护着。
    private struct Microphone {
        /// 本次录音序号，用于防止超时保险误停后续新的录音。
        var id: Int
        /// 上层要的采样率，和为它让车机录的采样率（要 24 kHz 时车机录 48 kHz）。
        var sampleRate: Int
        var carSampleRate: Int
        var startedAtNanos: Int64
        var continuation: AsyncStream<Data>.Continuation
        /// 车机来的包怎么变成交上去的包。只有读业务口第一条的那一个任务会碰它。
        var shaper: MicrophoneShaper
        /// 等待第一包 `0x10060` 音频的超时保险，收到首包或停录时取消。
        var firstPacketTimer: CancelToken?
        /// 车机来了几包；上层没取走、被新的顶掉了几包。
        var packets = 0
        var dropped = 0
    }
    /// 把车机来的一包变成交上去的一包：车机录的采样率和上层要的不一样的先换算（减半或者翻倍）；交上去的
    /// 每一包都从采样边界开始、字节数是偶数（车机来了奇数个字节的包，多出来的那半个采样留给下一包）。
    private final class MicrophoneShaper: @unchecked Sendable {
        private var decimator: HalfRateDecimator?
        private var interpolator: DoubleRateInterpolator?
        private var half: UInt8?

        /// - Parameters:
        ///   - carRate: 车机录的采样率。
        ///   - wanted: 上层要的采样率：和车机的一样、是它的一半、或者是它的两倍。
        init(from carRate: Int, to wanted: Int) {
            decimator = carRate == 2 * wanted ? HalfRateDecimator() : nil
            interpolator = wanted == 2 * carRate ? DoubleRateInterpolator() : nil
        }

        func shape(_ pcm: Data) -> Data {
            if decimator != nil { return decimator?.process(pcm) ?? Data() }
            if interpolator != nil { return interpolator?.process(pcm) ?? Data() }
            var whole = Data(capacity: pcm.count + 1)
            if let half { whole.append(half) }
            whole.append(pcm)
            half = whole.count % 2 == 1 ? whole.removeLast() : nil
            return whole
        }
    }
    private var microphone: Microphone?
    private var nextMicrophoneID = 0
    /// 叫停后车机仍持续发送 `0x10060` 音频包时，间隔这么久补发一次 `0x20100` 停录。
    static let unrequestedMicrophoneStopRetryInterval = TimeSpan.seconds(3)
    /// 叫停后车机仍持续送包时，最多补发这么多次 `0x20100` 停录。
    static let maxUnrequestedMicrophoneStopRetries = 3
    /// 未请求车麦包的统计封顶，避免超长会话下无上限增长。
    static let maxUnrequestedMicrophoneCount = 10_000
    private struct UnrequestedMicrophone {
        var packets = 0
        var capped = false
        var reportedPackets = 0
        var stoppedAtNanos: Int64?
        var stopRetries = 0
        var lastStopRetryNanos: Int64?
    }
    private var unrequestedMicrophone = UnrequestedMicrophone()
    /// 发给车机的开录 / 停录。只由一个任务按先后一条一条发：各发各的话，「开」和紧跟着的「停」会乱了
    /// 先后，车机就一直录下去。
    ///
    /// 先后是这样定的：「记下在录 / 不在录」的那一下（握着 `lifecycle`）顺手领一个号，出了锁再把带号的命令
    /// 送进队列；发令的任务按号的次序发，后领号的先送到也要等前面的。（不握着锁往流里送东西，见
    /// `Tools/ci/audit-locks.py`。）
    private enum MicrophoneCommand {
        case start(sampleRate: Int)
        case stop
    }
    private let microphoneCommands: AsyncStream<(number: Int, command: MicrophoneCommand)>.Continuation
    /// 下一条命令领几号。由 `lifecycle` 护着。
    private var nextMicrophoneCommand = 0
    /// 发令的那个任务。会话建出来就有（没人开录的话它只是等着），收尾时停下。建好之后不再改。
    private var microphoneCommander: Task<Void, Never>?
    /// 车机那头此刻是不是可能在录：开录开始往上写了就算，停录写完了才不算。收尾要不要补一句停录看它——
    /// 不看「这边还记不记得有一次在录」：说了停、那条停录还排着没发就收尾的，这边已经不记得了，车机却还在录。
    /// 由 `lifecycle` 护着。
    private var carMayBeRecording = false
    /// 流里最多留这么多包没被取走的（一包 30 毫秒）：麦克风是实时的，上层慢了就丢最旧的，不让说话越来越晚。
    static let microphoneBacklog = 8
    private let negotiationTimeoutNanos: UInt64
    private let maxFPS: Int
    private let wantsAudio: Bool
    /// 跨会话共享的上一关键帧缓存（重连补帧）。
    private let keyframeCache: KeyframeCache?
    /// 记着源交来的参数集的地方：宿给了关键帧缓存就是它（跨会话），没给就是这条会话自己的。
    private let parameterSetMemory: KeyframeCache
    /// 已经记过一笔的「关键帧整理不成」的原因；有关键帧发出去了就清掉。`negotiationLock` 保护。
    private var unusableKeyframeNoted: EasyConnMirrorVideo.KeyframeProblem?
    /// 源交来的码流的几样事实（见 `noteStream`）：上一次记的是哪个序列参数集、三种片各见过多少帧、
    /// 「见到 B 片」记过没有。`negotiationLock` 保护。
    private var streamNoted: (sequence: Data?, intra: Int, predicted: Int, bidirectional: Int, sawB: Bool) = (
        nil, 0, 0, 0, false
    )
    private var tasks: [Task<Void, Never>] = []
    private var bizTransport: (any Transport)?
    /// 业务通道第 1 条（C2P）。它只被处理循环用着（只回车机的请求），但收尾时同样要由我们关掉。
    private var c2pTransport: (any Transport)?
    private var ctrlTransport: (any Transport)?
    private var mediaTransport: (any Transport)?
    /// 会话自己定了要关、还没关完的连接：只重建画面时放下的那两条、催车机重建画面时关的控制口。
    ///
    /// 这些都是「在锁里定、出了锁才动手」的。定的那一刻连接就从 `ctrlTransport` / `mediaTransport` 挪到这里；
    /// 动手的那一步来这里把它取走再关。这两步之间会话要是收尾了，收尾把这里的都接过去——照常关掉，或者
    /// 和别的连接一起交出去留着（见 `HeldConnections`）——晚到的那一步取不到，就不再动手。所以收尾返回
    /// 之后，没有哪个晚到的任务才开始去关连接；已经取走、正在关的那一条归关它的那一步。
    /// 由 `lifecycle` 护着。
    private var doomed: [Int: (transport: any Transport, control: Bool)] = [:]
    private var lastDoomed = 0

    /// 生命周期状态：区分「我方主动 teardown」与「车机掉线」。掉线要让 `send` 抛错，
    /// 上层 `SessionCoordinator` 据此重连；主动 teardown 则安静结束。
    private let lifecycle = NSLock()
    private var tornDown = false
    private var failed = false
    private var reverseConnectStarted = false
    /// 握手走完了、交给上层用了（`keepListening` 之后）。握手途中就散了的会话，收尾时连接当场关，不留。
    private var established = false
    /// 收尾时四条连接交给宿留着了（见 `HeldConnections`）：之后再收尾，不去关它们。
    private var connectionsHeld = false
    /// 哪几条口的读循环在收尾之前就自己到头了（对端关的、系统废的、出了错）：`c2p` / `p2c` / `control` /
    /// `video`。收尾撤任务造成的不算；控制口、视频口换上新连接时把它的名字拿掉。连接交出去留着的那一刻记进
    /// `easyconn.held` 的 `ended=`：留着的几条里哪几条那时已经没了、哪几条还开着，事后只有凭它分
    /// （Wi‑Fi 掉一下时系统废掉哪几条不一定）。
    private var readsEnded: Set<String> = []

    /// 画面这一路（控制口 + 视频口）现在怎样。业务口两条是会话的命脉，这两条不是：在车机上切到别的
    /// 界面时，车机把这两条关掉、业务口留着（声音和心跳照常），回到投屏页面再自己连回来。
    private enum MirrorPhase {
        /// 两条都连着，车机在取画面。
        case showing
        /// 两条里有一条被对端关了，业务口还通着，车机没说为什么。不判掉线、不发邀请：要么它随后说
        /// 「已到后台」（那条通知比关口晚半秒左右），要么它自己把两条口连回来（来电挪屏、
        /// 认 `mirrorRequestReconnect` 时的画面重建）。等满 `mirrorReturnLimit` 都没有，才按掉线处理。
        case interrupted
        /// 车机说了它在后台。不发画面、不判掉线，没有时限。
        case away
        /// 车机说回到前台了，等它把两条口连回来。等满 `mirrorReturnLimit` 没连回来按掉线处理。
        case returning
    }
    private var mirrorPhase = MirrorPhase.showing
    /// `interrupted` / `returning` 这两段等待用的定时器（先是「告知」那一段，再是剩下的）。
    private var mirrorTimer: (any CancelToken)?
    /// 每开始一段等待加一、等待有了结果也加一：定时器到点时对不上号的就是过时的，不算数。
    private var mirrorWaitEpoch = 0
    /// 给这两段等待排定时器，每排一次领一个号（见 `scheduleMirrorWait`）：排完凭号记句柄，记的时候已经有人
    /// 领了更新的号，手上这只就是过时的。
    private var mirrorArming = 0
    /// 这一段等待已经过了「告知」的时刻：上层被告知「正在恢复画面」。
    private var mirrorRecovering = false
    /// 每接上一条新的控制口 / 视频口各加一。读循环凭它认出自己那条连接是不是已经被换掉了。
    private var ctrlGeneration = 0
    private var mediaGeneration = 0
    /// 画面是在第几条视频连接上开始（或重新开始）显示的。每次回到「车机在取画面」时记下。车机新连上
    /// 一条视频连接、而画面看着一直在显示时，凭它认出「这条新连接上还没从关键帧开始过」
    /// （见 `mirrorMayBeBack`）。
    private var shownOnVideoLink = 0
    /// 画面不在显示的这一段里，`easyconn.mirror.closed.later` 记了几笔。一段里最多记两笔（两条口各一笔
    /// 的量）：车机这期间要是反复连上又断开，不让它把诊断记录刷满。回到显示时清零。
    private var laterClosesNoted = 0
    /// 当前有没有连着的控制口 / 视频口。
    private var ctrlAttached = false
    private var mediaAttached = false
    /// 视频口单独断掉之后的那一段（见 `controlToCloseAsANudgeLocked`）。视频口每单独断一次从头算。
    private struct MirrorNudge {
        /// 视频口断的那一刻连着的是第几条控制口；nil 是这一段不归这里管（控制口先断的、判活动的手）。
        /// 只认这一条：车机后来新连上来的控制口不能碰。
        var control: Int?
        /// 断掉的是第几条视频口。车机后来新连上一条视频口（哪怕还在换的半路上），这一段就作废。
        var video = 0
        /// 视频口是什么时刻断的（会话的时钟，纳秒）。
        var videoLostAt: Int64 = 0
        /// 等了 `mirrorRecoveryNotice`，画面还没连回来。
        var due = false
        /// 视频口断了之后（隔开 `settle` 以上），那条控制口上又收到过车机的东西：网是通的，车机也还活着。
        var controlHeard = false
        var done = false
        /// 视频口刚断的那一下，控制口上已经在本机缓冲里的包不算数。
        static let settle = TimeSpan.milliseconds(200)
    }
    private var nudge = MirrorNudge()
    /// 会话期间留着的两个监听口：车机回到前台时往这上面连。
    private var mirrorListeners: [any TransportListener] = []
    /// 只接这个地址连进来的（被邀请的那台车机）；nil 表示不核对。
    private var invitedAddress: String?
    /// 会话期间挡掉了几条不是这台车机连来的连接（头 `notedRefusals` 条各记一笔）。
    private var connectionsRefused = 0
    /// 「业务口报得出地址、新连进来的这条报不出」记过没有（一条会话只记一次）。
    private var unidentifiedConnectionNoted = false
    /// 车机说过它在后台，而且画面这一路还没回来。报给上层的「在不在投屏页面」就看它。
    private var carIsAway = false
    private var awaySince: Instant?
    private let mirrorReturnLimit: TimeSpan
    private let mirrorRecoveryNotice: TimeSpan
    private let presence = StateBroadcast<SinkPresence>(initial: .presenting)
    public var presenceChanges: AsyncStream<SinkPresence> { presence.subscribe() }
    private let pace = StateBroadcast<SinkPace>(initial: .keepingUp)
    public var paceChanges: AsyncStream<SinkPace> { pace.subscribe() }
    private let videoPressure = StateBroadcast<Bool>(initial: false)
    public var videoPressureChanges: AsyncStream<Bool> { videoPressure.subscribe() }
    /// 报「在不在投屏页面」的次序锁，和上一次报的是什么。见 `announcePresence`。
    private let presenceOrder = NSLock()
    private var announcedPresence = SinkPresence.presenting
    /// 已经为「包头后 4 字节不是 0」记过一笔（见 `noteHeaderTrailer`）。
    private var headerTrailerNoted = false
    /// 已经记过一笔的「没有专门处理的命令」（「通道:命令号」），见 `noteUnhandled`。
    private var unhandledNoted: Set<String> = []
    /// 上面那些命令各来了几次、头一次和最近一次是什么时刻（见 `noteUnhandledAgain`）。
    private var unhandledSeen:
        [String: (channel: String, command: UInt32, times: Int, first: Int64, last: Int64)] =
            [:]
    /// 上一次记下的声音去向（见 `noteAudioRouting`）。由 `lifecycle` 护着。
    private var audioRoutingNoted: String?
    /// 切歌键的防抖（见 `buttonInput`）。由 `lifecycle` 护着。
    private var buttonDebounce = EasyConnButton.Debounce()
    /// 多媒体键的报法归一（只发按下、抬起的车机，见 `buttonInput`）。由 `lifecycle` 护着。
    private var pressDetector = EasyConnButton.PressDetector()
    /// 已经记过几笔按键（见 `noteButtonEvent`）。由 `lifecycle` 护着。
    private var buttonEventsNoted = 0
    /// 一次会话最多记几笔按键。
    static let buttonEventNotes = 8
    /// 已经记过一笔的授权校验命令号。
    private var licenseChecksNoted: Set<UInt32> = []
    /// 车机最近一次发 `0x103B0`（没有授权文件的车机才发）是什么时刻。
    private var carUuidCheckAt: Int64?
    /// 车机明确不接受这台手机时的原因（见 `terminalFailure`）。
    private var rejection: SinkConnectError?
    /// 车机要求过手机停止投屏（C2P `0x106F0`，见 `carAskedToStop`）。记下就不再变：这之后不管哪条口先断、
    /// 会话是怎么判的失败，它都是「车机要求停的」。
    private var stopRequested = false
    /// 车机的第一条反连到了没有。到了就说明邀请被车机执行了，不必再重发。
    var carHasConnected: Bool { lifecycle.withLock { reverseConnectStarted } }

    /// 车机的视频配置（控制口 `0x10`）到了没有。
    var hasVideoConfig: Bool { negotiationLock.withLock { negotiation != nil } }
    /// 连上过的会话收尾、我们这边的连接都关掉之后调一次（记下时刻，给下一次邀请算冷却）。
    private let onClosed: @Sendable () -> Void
    /// 链路此刻是不是报着断（连通性监听说的）。
    private let linkIsDown: @Sendable () -> Bool
    /// 收尾时不该当场关的连接交给它留着（见 `HeldConnections`）：网通了就关的（业务口两条、控制口）、
    /// 留到新会话建好才关的（视频口）、为什么留、哪几条口的读循环那时已经自己到头了（见 `readsEnded`）。
    /// nil 就当场关。
    typealias CloseLater =
        @Sendable (_ first: [any Transport], _ rest: [any Transport], _ why: String, _ ended: [String]) ->
        Void
    private let closeLater: CloseLater?
    private let nudgesMirror: Bool
    private let recordsUnhandledCommandBodies: Bool
    private let ignoresActivation: Bool
    private let acquiresBluetoothAudio: Bool
    private let asksForMicrophoneEvenIfTheCarSaysNone: Bool
    private let microphoneFirstPacketTimeout: TimeSpan?
    /// 这条会话里对 `0x103B0` 回了几次空的「收到」（`ignoresActivation` 开着才可能，见 `noteActivationIgnored`）。
    private var activationChecksIgnored = 0

    /// 判活看门狗（见 `EasyConnReverseSink.init` 的 `livenessTimeout` 与 `EasyConnLiveness`）。黑洞里——
    /// 热点掉了、车机断电——没有任何一条连接会报错：视频按信用发，收不到拉帧请求就不再写；其余通道上手机
    /// 只回车机的请求，车机不问就什么都不写。所以只能靠「太久没收到车机的东西」来发现。规则在
    /// `ChannelWatch`：四条通道各记各的，各判各的，并且互相对照。
    /// 走注入的时钟：仿真里时间不推进就不会误判，推进了就确定性地触发。nil 是不判。
    private let liveness: EasyConnLiveness?
    private let clock: (any TimeSource)?
    private let notes: (any DiagnosticNotes)?
    /// 握完手开始判活时才有。和下面几样都由 `lifecycle` 护着。
    private var watch: ChannelWatch?
    /// 判活只留这一个定时器：到点时评一次、该发心跳就发，再按「下一次最早该在什么时刻」重排。
    private var livenessTimer: (any CancelToken)?
    /// 那个定时器排在什么时刻（纳秒）。
    private var livenessDueAt: Int64?
    /// 视频口上最近一次得知的「是不是该车机来拉了」（见 `MediaChannel` 的 `flow`）。
    private var carOwesPull = false
    /// 业务口第二条上的心跳：下一个什么时刻发、发到第几个了、哪几个还没等到应答（序号与发出的时刻）。
    private var nextHeartbeatAt: Int64?
    private var heartbeatSequence: UInt32 = 0
    private var unansweredHeartbeats: [(sequence: UInt32, sentAt: Int64)] = []
    /// 车机应答过我们的心跳；以及「它一直不应答」这件事记过一笔了。
    private var heartbeatEverAnswered = false
    private var heartbeatSilenceNoted = false
    /// 上一次「只重建画面」是什么时刻动的手（见 `EasyConnLiveness.mirrorRebuildLimit`）。
    private var lastMirrorRebuildAt: Int64?
    private let phoneInfo: EasyConnPhoneInfo
    /// 这台车机在局域网上宣告的编号（发现时拿到的；手填地址连的、扫描到的没有）。只拿来和它在会话里报的
    /// 编号对一遍、记个结果（`noteCar`）。
    private let announcedIdentity: String?

    init(
        negotiationTimeoutNanos: UInt64 = 10_000_000_000,
        maxFPS: Int = EasyConnReverseSink.defaultMaxFPS,
        wantsAudio: Bool = false,
        maxDepth: Int = 8,
        maximumFrameAge: TimeSpan? = nil,
        prefetch: Int = 1,
        pullHoldNanos: UInt64 = 80_000_000,
        audioCushion: EasyConnAudioCushion? = nil,
        quietAfterSilence: TimeSpan? = nil,
        keyframeCache: KeyframeCache? = nil,
        livenessTimeout: TimeSpan? = nil,
        liveness: EasyConnLiveness = .standard,
        phoneInfo: EasyConnPhoneInfo = EasyConnPhoneInfo(),
        clock: (any TimeSource)? = nil,
        notes: (any DiagnosticNotes)? = nil,
        mirrorReturnLimit: TimeSpan = EasyConnReverseSink.defaultMirrorReturnLimit,
        mirrorRecoveryNotice: TimeSpan = EasyConnReverseSink.defaultMirrorRecoveryNotice,
        now: @escaping @Sendable () -> Int64 = { 0 },
        linkIsDown: @escaping @Sendable () -> Bool = { false },
        closeLater: CloseLater? = nil,
        nudgesMirror: Bool = true,
        recordsUnhandledCommandBodies: Bool = false,
        ignoresActivation: Bool = false,
        playsPromptsWhileDisplaced: Bool = true,
        acquiresBluetoothAudio: Bool = false,
        asksForMicrophoneEvenIfTheCarSaysNone: Bool = false,
        microphoneFirstPacketTimeout: TimeSpan? = EasyConnReverseSink.defaultMicrophoneFirstPacketTimeout,
        announcedIdentity: String? = nil,
        onClosed: @escaping @Sendable () -> Void = {}
    ) {
        self.asksForMicrophoneEvenIfTheCarSaysNone = asksForMicrophoneEvenIfTheCarSaysNone
        self.microphoneFirstPacketTimeout = microphoneFirstPacketTimeout
        self.announcedIdentity = announcedIdentity
        self.nudgesMirror = nudgesMirror
        self.recordsUnhandledCommandBodies = recordsUnhandledCommandBodies
        self.ignoresActivation = ignoresActivation
        self.acquiresBluetoothAudio = acquiresBluetoothAudio
        self.onClosed = onClosed
        self.linkIsDown = linkIsDown
        self.closeLater = closeLater
        self.phoneInfo = phoneInfo
        self.notes = notes
        self.mirrorReturnLimit = mirrorReturnLimit
        self.mirrorRecoveryNotice = mirrorRecoveryNotice
        self.liveness = livenessTimeout.map { limit in
            var tuning = liveness
            tuning.silenceLimit = limit
            return tuning
        }
        self.clock = clock
        self.negotiationTimeoutNanos = negotiationTimeoutNanos
        self.maxFPS = max(1, maxFPS)
        self.wantsAudio = wantsAudio
        self.videoClearsAfter = maximumFrameAge
        self.keyframeCache = keyframeCache
        self.parameterSetMemory = keyframeCache ?? KeyframeCache()
        pullCounters.reportProgress(now: now, to: notes)
        let pace = self.pace
        let videoPressure = self.videoPressure
        self.media = MediaChannel(
            maxDepth: maxDepth, maximumFrameAge: maximumFrameAge, prefetch: prefetch,
            holdNanos: pullHoldNanos, now: now, counters: pullCounters,
            onFallingBehind: { behind in
                // 先记、再往上报：看到上层有了动作的人，记录里已经有这一笔。
                notes?.note(
                    "easyconn.video.behind",
                    [
                        "cause": behind.cause.rawValue,
                        "takenPerSecond": "\(behind.takenPerSecond)", "withinMs": "\(behind.withinMillis)",
                        "busyPercent": "\(behind.busyPercent)",
                        "kbps": behind.evidence.kilobitsPerSecond.map { "\($0)" } ?? "-",
                        "atOneRatePercent": behind.evidence.atOneRatePercent.map { "\($0)" } ?? "-",
                        "otherSizes": "\(behind.evidence.otherSizes)",
                        "pictures": "\(behind.evidence.pictures)",
                        "recent": PaceEvidence.listed(behind.recent),
                    ])
                // 口子上只有两种原因：比不出来的也算在 `.receiver` 里（见 `SinkPace.Cause`）。
                pace.send(
                    .fallingBehind(
                        why: behind.cause == .link ? .link : .receiver, takenPerSecond: behind.takenPerSecond)
                )
            },
            onBackpressure: { pressured in
                videoPressure.send(pressured)
            })
        var cont: AsyncStream<InputEvent>.Continuation!
        self.inputEvents = AsyncStream { cont = $0 }
        self.inputContinuation = cont
        (self.failures, self.failureContinuation) = AsyncStream<Void>.makeStream()
        let audioOutput = self.audioOutput
        self.audioSender = AudioSender(
            notes: notes, cushion: audioCushion, quietAfterSilence: quietAfterSilence,
            promptsWhileDisplaced: playsPromptsWhileDisplaced, now: now, clock: clock,
            onOutputChange: { audioOutput.send($0) })
        var micCont: AsyncStream<AudioFrame>.Continuation!
        self.carMicAudio = AsyncStream { micCont = $0 }
        self.carMicContinuation = micCont
        let (microphoneCommandStream, microphoneCommands) = AsyncStream<
            (number: Int, command: MicrophoneCommand)
        >.makeStream()
        self.microphoneCommands = microphoneCommands
        // 发令的任务：按号的次序一条一条发；后领号的先送到，等前面的到了再发。
        microphoneCommander = Task { [weak self] in
            var order = InNumberOrder<MicrophoneCommand>()
            for await (number, command) in microphoneCommandStream {
                for next in order.arrived(number, command) {
                    Interleaving.at(.microphoneCommandTaken)
                    await self?.send(next)
                }
            }
        }
    }

    deinit {
        // 没走到收尾就放掉的会话：发令的任务还等在那条流上，流不结束它就一直挂着。
        microphoneCommands.finish()
    }

    /// 边 accept 边起处理循环，忠实车机的严格分阶段反连：
    /// 1. 业务 10922 第 1 条（车机请求通道）：起 runBiz，回 0x10000→0x10001、0x10010→0x10011、
    ///    车机的心跳 0x70000000→0x70000001；只回不问（见下面不发心跳的说明）；
    /// 2. 业务 10922 第 2 条（手机下行通道）：起 runBiz，回 0x20000→0x20001；作为手机→车下行通道；
    /// 3. 控制 10711：起 runCtrl，跑 0x10/0x11 尺寸协商、0x40/0x41、0x70/0x71，并解析触控回传；
    /// 4. 视频 10710：登记 MediaChannel（拉帧式供帧）。
    /// 每步用前一步的处理循环把车机推进到下一步（C2P 不回 0x10001，车机不会建 P2C）。
    ///
    /// - Parameter businessIsUp: 业务口第二条刚取到、它的读循环还没起的那一刻叫一次，交出那一条。宿拿它
    ///   告诉那道门：控制口、视频口上**比这一条还早建起来的**连接不认（`CallbackGate.ignoreEarlierCallbacks`）。
    ///   车机严格分阶段反连——业务口两条都握完才连控制口，控制口握完才连视频口——所以比业务口第二条还早
    ///   连上来的不可能是这一次的：是车机上一次会话留下的（它那头还在重建画面的口：连上来、发了 `0x10`，
    ///   发现会话没了又关掉）。监听口按「谁排在前头」交连接，不认的话取到的就是它：读到 `0x10`、配置照常谈完
    ///   （宿读到 `0x10` 就算拿到了视频配置），接着读到结束——那是「控制口断了」，整轮握手报「连接已断」；
    ///   车机这一次真正的控制口排在后面没人取，它等不到我们对它那包 `0x10` 的应答，也就不去连视频口。
    ///   按**谁先建起来**认，不按「读没读到头」认：握手当中车机把控制口关了（没激活的车机查完授权就是
    ///   这样拆的）照旧当场有结论，不等。
    func accept(
        biz bizListener: any TransportListener, ctrl ctrlListener: any TransportListener,
        media mediaListener: any TransportListener,
        businessIsUp: @Sendable (_ second: any Transport) -> Void = { _ in }
    ) async throws {
        var bizIterator = bizListener.connections.makeAsyncIterator()
        // 业务通道第 1 条（C2P）：先起处理循环，车机握完手才会建第 2 条。
        guard let c2p = await bizIterator.next() else { throw TransportError.closed }
        lifecycle.withLock { reverseConnectStarted = true }
        c2pTransport = c2p
        startBiz(c2p, carAsks: true)
        // 业务通道第 2 条（P2C）：手机→车的下行（设备信息之外的推送、音频）走它。
        guard let p2c = await bizIterator.next() else { throw TransportError.closed }
        // 控制口、视频口上比这一条还早连上来的，不可能是这一次的（见 `businessIsUp` 的说明）。
        businessIsUp(p2c)
        bizTransport = p2c
        await audioSender.attach(p2c)
        startBiz(p2c, carAsks: false)

        // 手机不在 C2P 上主动发任何包，心跳也不发。这条通道由车机发起、严格一问一答（车机自己每 3 秒
        // 发一个 0x70000000 等我们回 0x70000001，见 `runBiz`）；我们多发一个，车机此后读到的回包就全部
        // 错一位。以前这里每 4 秒发一个心跳，真接收端上实测 4 秒之后车机的每条命令都报回包不对，
        // 实体返回键也在其中。

        // 控制通道：车机在业务两条都建完后才连。
        let ctrl = try await Self.firstConnection(of: ctrlListener)
        ctrlTransport = ctrl
        let promise = FormatPromise()
        // 控制通道也是关键通道：车机对任一通道断开都会拆整条会话，所以协商后
        // 控制通道流结束即标记会话失败、触发整会话重连（而不是继续往半死的会话推视频）。
        tasks.append(
            Task {
                await self.runCtrl(ctrl, generation: 0, promise: promise)
                // 协商完成之前控制口就断了：`runCtrl` 收尾时已经让协商以「未收到视频配置」失败，握手会带着
                // 这个具体的原因结束。这时不再另发「会话已断」——两个结论同时到，握手报哪一个就成了赛跑
                // （实测 300 次里有 16 次报成笼统的「连接已断」）。
                let negotiated = self.negotiationLock.withLock { self.negotiation != nil }
                if negotiated { await self.mirrorChannelClosed(control: true, generation: 0) }
            })
        // 看门狗：车机连上但一直不发 0x10 时不永久挂起。按运行环境的时钟计（没给时钟的单元测试里按真实时间）。
        // 有注入时钟时用同步可撤的定时器，协商一有结果就当场撤掉，不在时钟上留未收尾的任务。
        let timeout = negotiationTimeoutNanos
        let clock = self.clock
        let cancelWatchdog: @Sendable () -> Void
        if let clock {
            if timeout == 0 {
                await promise.resolve(.failure(ProtocolError.timedOut("等待视频配置")))
                cancelWatchdog = {}
            } else {
                let token = clock.schedule(after: TimeSpan(nanos: Int64(clamping: timeout))) {
                    Task { await promise.resolve(.failure(ProtocolError.timedOut("等待视频配置"))) }
                }
                cancelWatchdog = { token.cancel() }
            }
        } else {
            let watchdog = Task {
                try? await Task.sleep(nanoseconds: timeout)
                await promise.resolve(.failure(ProtocolError.timedOut("等待视频配置")))
            }
            tasks.append(watchdog)
            cancelWatchdog = { watchdog.cancel() }
        }
        defer { cancelWatchdog() }

        // 视频通道：车机在控制握手（0x70→0x71）后才连。
        let media = try await Self.firstConnection(of: mediaListener)
        mediaTransport = media
        let continuation = inputContinuation
        await self.media.attach(
            media, keyframeSink: { continuation.yield(.keyframeRequest) },
            flow: { [weak self] owes, since in self?.videoFlowChanged(carOwesPull: owes, since: since) },
            stamp: { [weak self] in self?.clock?.now().nanos ?? 0 })
        tasks.append(
            Task {
                await self.runMedia(media)
                await self.mirrorChannelClosed(control: false, generation: 0)
            })

        _ = try await promise.value()
        // R-C 重连补帧：若缓存里有与本次协商尺寸一致的上一关键帧，立刻重发——车机先解出上一帧画面，
        // 不黑屏干等源补的新 IDR。MediaChannel.prime 随后进入等关键帧态，丢掉引用缺失参考帧的增量。
        let (format, epoch) = negotiatedWithEpoch
        if let primed = keyframeCache?.matching(width: format.width, height: format.height),
            await self.media.prime(primed.frame, formatEpoch: epoch)
        {
            notePrimed(primed, why: "reconnect")
        }
        // 握手有自己的时限；握完手开始判活。
        armLiveness()
        await acquireBluetoothAudio(why: "start")
    }

    /// 拿上一个关键帧垫了一下，记一笔：这一幅是多久以前的、多大、是会话重连还是画面口回来。车机屏上
    /// 此刻那一幅不是源现出的——读记录的人一眼看得出（实车上头一回看到「画面」就是垫的这一幅）。
    private func notePrimed(_ primed: (frame: Data, storedAt: Int64), why: String) {
        notes?.note(
            "easyconn.video.primed",
            [
                "why": why, "ageMs": "\(max((clock?.now().nanos ?? 0) - primed.storedAt, 0) / 1_000_000)",
                "bytes": "\(primed.frame.count)",
            ])
    }

    /// 从 `channel` 收到了车机的一个包。`periodic`：它是这条通道上周期性的那一种（心跳、拉帧请求、
    /// 我们心跳的应答）。已经有通道静默过了「卡住」的门槛时当场评一次——只有「别的通道刚收到数据」
    /// 能让那条规则提前成立；别的时候等定时器。
    private func noteInbound(_ channel: ChannelWatch.Channel, periodic: Bool = false) {
        guard let clock else { return }
        let now = clock.now().nanos
        var revival: (channel: ChannelWatch.Channel, quietNanos: Int64)?
        let outcome = lifecycle.withLock { () -> LivenessOutcome? in
            guard !tornDown, !failed, watch != nil else { return nil }
            watch?.received(channel, at: now, periodic: periodic)
            revival = watch?.takeRevival()
            // 判活的闹钟早该响了还没轮到、这个包先到（睡过头了）：这一下不值得评。那只闹钟马上就到，重排、
            // 记「放过了这一次」都由它那一下办。
            guard watch?.worthEvaluating(at: now) == true else { return nil }
            return evaluateLivenessLocked(at: now)
        }
        if let revival { noteRevival(revival) }
        if let outcome { act(on: outcome) }
    }

    /// 该有数据的一条口安静了好一阵、自己又来了包（多半是断了一下网、等到了对面的那次重传）：哪条口、安静了
    /// 多久。几个「卡住」的门槛该取多少，看的就是这个数在真手机、实车上落在哪。
    private func noteRevival(_ revival: (channel: ChannelWatch.Channel, quietNanos: Int64)) {
        notes?.note(
            "easyconn.revived",
            ["channel": revival.channel.name, "afterMs": "\(revival.quietNanos / 1_000_000)"])
    }

    /// 评一次判活的结果，带出锁外去办的事。
    private struct LivenessOutcome {
        var dead: ChannelWatch.Reason?
        /// 被判的只是画面这一路的口：不拆会话，只重建画面。带着判的理由和等车机连回来的时限。
        ///
        /// 要关的是哪两条连接也在判的那一刻（同一把锁里）定下来（给的是它们在 `doomed` 里的号）。不能等到
        /// 出了锁再去取「当前的」控制口、视频口：那一会儿里车机要是已经把新的连上来了，关掉的就成了新的那两条。
        var rebuild: (reason: ChannelWatch.Reason, limit: TimeSpan, control: Int?, video: Int?)?
        /// 要撤掉的旧定时器，和要新排的时刻（纳秒；nil 是不用重排）。
        var stale: (any CancelToken)?
        var rearmAt: Int64?
        /// 这一次要发的心跳的序号。
        var heartbeat: UInt32?
        /// 「车机一直不应答心跳」要记一笔。
        var noteHeartbeatSilence = false
        /// 因为睡过头放过去的那一次判断（见 `ChannelWatch` 的「睡过头」），要记一笔。
        var spared: (lateNanos: Int64, reason: ChannelWatch.Reason)?
    }

    /// 握手有自己的时限；握完手调一次，开始判活。
    private func armLiveness() {
        guard let clock, let liveness, liveness.silenceLimit.nanos > 0 else { return }
        let now = clock.now().nanos
        let outcome = lifecycle.withLock { () -> LivenessOutcome? in
            guard !tornDown, !failed else { return nil }
            var watch = ChannelWatch(tuning: liveness, armedAt: now)
            watch.expect(.c2p, since: now)
            if mirrorPhase == .showing {
                watch.expect(.control, since: now)
                if carOwesPull { watch.expect(.video, since: now) }
            }
            self.watch = watch
            nextHeartbeatAt = liveness.p2cHeartbeatInterval.map { now + max($0.nanos, 1_000_000) }
            return evaluateLivenessLocked(at: now)
        }
        if let outcome { act(on: outcome) }
    }

    /// 评一次，并算好定时器该排在什么时刻。拿着 `lifecycle` 调。
    ///
    /// 定时器排在「没有新包到的话最早该再评的那一刻」和「下一个心跳该发的那一刻」里早的那个：
    /// 所以最后一个包之后恰好满时限就动手，正常会话里也只是每个心跳间隔醒一次。
    private func evaluateLivenessLocked(at now: Int64) -> LivenessOutcome {
        var outcome = LivenessOutcome()
        guard var watch, let liveness else { return outcome }
        // 车机不在投屏页面（它切走了；画面的口断了、在等它的说法或者等它连回来）：按宽限判，见
        // `EasyConnLiveness.awaySilenceLimit`。哪一档只在这一处定。切走时时限只是变长，等下一次评的时候
        // 换档就行；回来时时限变短，所以回来的那一刻要当场评一次（`reviewLiveness`）。
        watch.setRelaxed(mirrorPhase != .showing, at: now)
        // 该发心跳了：记下发出的时刻，从这一刻起业务口第二条「该有应答」。
        if let due = nextHeartbeatAt, let interval = liveness.p2cHeartbeatInterval, now >= due {
            // 节拍不漂移：下一个排在原定时刻之后的整数个间隔上。
            let step = max(interval.nanos, 1_000_000)
            nextHeartbeatAt = due + ((now - due) / step + 1) * step
            heartbeatSequence &+= 1
            outcome.heartbeat = heartbeatSequence
            unansweredHeartbeats.append((heartbeatSequence, now))
            // 车机一直不应答的话不让它越攒越多：只留最早的那一个和最近的几个。
            if unansweredHeartbeats.count > 8 { unansweredHeartbeats.remove(at: 1) }
            watch.expect(.p2c, since: unansweredHeartbeats[0].sentAt)
            if !heartbeatEverAnswered, !heartbeatSilenceNoted, heartbeatSequence > 3 {
                heartbeatSilenceNoted = true
                outcome.noteHeartbeatSilence = true
            }
        }
        var next: Int64
        var verdict = watch.evaluate(at: now)
        outcome.spared = watch.takeSpared()
        if case .dead(let reason) = verdict,
            let limit = mirrorRebuildLimitLocked(for: reason, at: now, watch: watch)
        {
            // 只是画面这一路的口卡住了：放下这两条口（出了锁去关），等车机自己连回来。从这一刻起就是
            // 「画面的口断了、在等它」：这两条口上见过的周期不作数；判活下一次评的时候按宽限来。
            mirrorPhase = .interrupted
            lastMirrorRebuildAt = now
            nudge = MirrorNudge()
            outcome.rebuild = (
                reason, limit, ctrlTransport.map { doomLocked($0, control: true) },
                mediaTransport.map { doomLocked($0, control: false) }
            )
            ctrlTransport = nil
            mediaTransport = nil
            // 这两条连接从此不算数（它们的读循环收尾要等关口之后才轮到）：车机这时要是说它在前台，
            // 不能拿它们当「两条口都连着」。
            ctrlAttached = false
            mediaAttached = false
            carOwesPull = false
            watch.reset(.control)
            watch.reset(.video)
            verdict = watch.evaluate(at: now)
        }
        switch verdict {
        case .dead(let reason):
            self.watch = watch
            outcome.dead = reason
            return outcome
        case .alive(let nextCheck):
            next = nextCheck
        }
        self.watch = watch
        if let heartbeat = nextHeartbeatAt { next = min(next, heartbeat) }
        // 「该不该有数据」会在没有包到的时候变（视频口轮到车机来拉了、画面回来了），那一刻起算的门槛
        // 不在上面算好的时刻里。所以最晚隔一个最短的门槛就再评一次：新起的门槛不会比这更早到，赶得上准点。
        next = min(next, now + liveness.shortestStallAfter.nanos)
        if let due = livenessDueAt, livenessTimer != nil, due <= next { return outcome }
        outcome.stale = livenessTimer
        outcome.rearmAt = next
        livenessTimer = nil
        livenessDueAt = next
        // 排在了哪一刻也告诉判活：这只闹钟要是晚了一秒以上才响（进程被冻过），那一下它不判。
        self.watch?.timerArmed(dueAt: next)
        return outcome
    }

    /// 这个理由判下来，是不是只重建画面就行；是的话返回等车机连回来的时限。拿着 `lifecycle` 调。
    ///
    /// 要被判的是控制口或视频口（业务口两条有事、或者四条都没动静，都是整条重连）；画面正在显示；
    /// 会话还留着那两个监听口（车机才连得回来）；上一次这样重建不是刚刚的事。
    private func mirrorRebuildLimitLocked(for reason: ChannelWatch.Reason, at now: Int64, watch: ChannelWatch)
        -> TimeSpan?
    {
        guard let liveness, let limit = liveness.mirrorRebuildLimit, mirrorPhase == .showing,
            !mirrorListeners.isEmpty
        else { return nil }
        switch reason {
        case .silent:
            return nil
        case .channelSilent(let channel, _):
            // 画面那一路的口静默满时限。要只重建画面，先得有证据网络还通着：别的口在最近「时限的五分之三」
            // 之内收到过东西（`ChannelWatch.hasWitness`，窗口为什么是这个数见那里）——那才是「坏的只是画面
            // 那两条口、别的口还活着」。没有的话四条口是一起没的、真黑洞，返回 nil 让它走整条重连，不白等
            // 画面重建超时。`channelStalled` 本来就只在有见证时才成立（见 `ChannelWatch.judge` 的第 3 条规则），不用再核。
            guard channel == .control || channel == .video else { return nil }
            guard watch.hasWitness(besides: channel, at: now) else { return nil }
        case .channelStalled(let channel, _, _):
            guard channel == .control || channel == .video else { return nil }
        }
        if let last = lastMirrorRebuildAt, now - last < liveness.mirrorRebuildSpacing.nanos { return nil }
        return limit
    }

    private func act(on outcome: LivenessOutcome) {
        Interleaving.at(.livenessJudged)
        outcome.stale?.cancel()
        if let spared = outcome.spared { noteSparedByOversleep(spared) }
        if outcome.noteHeartbeatSilence {
            // 这台车机不应答业务口第二条上的心跳（别的版本也许如此）：那条连接的死活就不靠它判，记一笔。
            notes?.note("easyconn.p2c.heartbeat.unanswered")
        }
        if let sequence = outcome.heartbeat, let biz = bizTransport {
            // 不等应答、也不排在声音数据后面：应答在这条连接的读循环里按命令号认。
            // 定了要发和发出去之间会话没了的不发：连接这时可能正留着晚点关，断着网往上写，系统会把它废掉。
            Task { [weak self] in
                guard let self, self.lifecycle.withLock({ !self.tornDown && !self.failed }) else { return }
                try? await biz.send(EasyConnFraming.business(0x7000_0000, extra: sequence))
            }
        }
        if let reason = outcome.dead {
            noteLivenessVerdict(reason, action: "reconnect")
            markFailed()
            return
        }
        if let rebuild = outcome.rebuild {
            noteLivenessVerdict(rebuild.reason, action: "rebuild-mirror")
            rebuildMirror(waitingAtMost: rebuild.limit, closing: (rebuild.control, rebuild.video))
        }
        guard let due = outcome.rearmAt, let clock else { return }
        let delay = TimeSpan(nanos: max(due - clock.now().nanos, 1_000_000))
        let token = clock.schedule(after: delay) { [weak self] in self?.livenessWake() }
        let unwanted = lifecycle.withLock { () -> Bool in
            // 排的这一会儿里会话没了，或者别人已经排了一个更早的：这个不要了。
            guard !tornDown, !failed, livenessDueAt == due, livenessTimer == nil else { return true }
            livenessTimer = token
            return false
        }
        if unwanted { token.cancel() }
    }

    private func livenessWake() {
        guard let clock else { return }
        let now = clock.now().nanos
        let outcome = lifecycle.withLock { () -> LivenessOutcome? in
            livenessTimer = nil
            livenessDueAt = nil
            guard !tornDown, !failed else { return nil }
            return evaluateLivenessLocked(at: now)
        }
        if let outcome { act(on: outcome) }
    }

    /// 画面回来了，判活从宽限回到正常：当场评一次（各条的静默从这一刻重新算），定时器按短的时限重排。
    private func reviewLiveness() {
        guard let clock else { return }
        let now = clock.now().nanos
        let outcome = lifecycle.withLock { () -> LivenessOutcome? in
            guard !tornDown, !failed, watch != nil else { return nil }
            return evaluateLivenessLocked(at: now)
        }
        if let outcome { act(on: outcome) }
    }

    /// 判活的闹钟晚了一秒以上才轮到（进程被系统冻过），那一下本来要判、放过去了：记一笔——闹钟晚了多久、
    /// 本来要按哪一条判、当时读到的是多久没动静。进程被冻了多久全 App 另有一处记（`process.frozen`）；这一笔说的
    /// 是「判活为此放过了一次」。一秒之后照常评，真没动静的那时照判（另记 `easyconn.liveness`）。
    private func noteSparedByOversleep(_ spared: (lateNanos: Int64, reason: ChannelWatch.Reason)) {
        let late = "\(spared.lateNanos / 1_000_000)"
        switch spared.reason {
        case .silent(let nanos):
            notes?.note(
                "easyconn.liveness.overslept",
                ["lateMs": late, "rule": "silent", "silentMillis": "\(nanos / 1_000_000)"])
        case .channelSilent(let channel, let nanos):
            notes?.note(
                "easyconn.liveness.overslept",
                [
                    "lateMs": late, "rule": "channel-silent", "channel": channel.name,
                    "silentMillis": "\(nanos / 1_000_000)",
                ])
        case .channelStalled(let channel, let nanos, _):
            notes?.note(
                "easyconn.liveness.overslept",
                [
                    "lateMs": late, "rule": "channel-stalled", "channel": channel.name,
                    "silentMillis": "\(nanos / 1_000_000)",
                ])
        }
    }

    /// - Parameter action: 判了之后怎么办：`reconnect`（整条重连）或 `rebuild-mirror`（只重建画面）。
    private func noteLivenessVerdict(_ reason: ChannelWatch.Reason, action: String) {
        switch reason {
        case .silent(let nanos):
            notes?.note(
                "easyconn.liveness",
                ["rule": "silent", "silentMillis": "\(nanos / 1_000_000)", "action": action])
        case .channelSilent(let channel, let nanos):
            notes?.note(
                "easyconn.liveness",
                [
                    "rule": "channel-silent", "channel": channel.name,
                    "silentMillis": "\(nanos / 1_000_000)", "action": action,
                ])
        case .channelStalled(let channel, let nanos, let witness):
            notes?.note(
                "easyconn.liveness",
                [
                    "rule": "channel-stalled", "channel": channel.name,
                    "silentMillis": "\(nanos / 1_000_000)", "witness": witness.name, "action": action,
                ])
        }
    }

    /// 只重建画面：把控制口、视频口关掉，等车机自己连回来（它认 `mirrorRequestReconnect` 的话，实测
    /// 0.66 秒）；业务口和声音不动。会话状态已经在判的那一刻改成「画面的口断了、在等」。连回来走的是
    /// 车机自己重建画面的那条路（`adoptControl` / `adoptMedia`）；`limit` 之内没连回来，整条重连。
    ///
    /// 先关控制口：断网刚恢复时视频口上多半还压着我们没被确认的帧，关它的通知要排在那些数据后面，
    /// 等下一次重传才出得去；控制口上我们几乎不发东西，通知当场就到，车机收到任何一条口断开都会重建。
    ///
    /// - Parameter closing: 判的那一刻的控制口、视频口在 `doomed` 里的号（见 `LivenessOutcome.rebuild`）。
    private func rebuildMirror(waitingAtMost limit: TimeSpan, closing: (control: Int?, video: Int?)) {
        // 先上时限、再记这一笔：看到这一笔的人（用例）可以认定时限已经在走。
        beginMirrorWait(while: .interrupted, failingWith: "easyconn.mirror.rebuild.timeout", limit: limit)
        notes?.note("easyconn.mirror.rebuild")
        Interleaving.at(.rebuildNoted)
        // 关的是判的那一刻的两条，不是此刻的：车机动作快的话（或者这里被换下去一会儿），此刻的可能已经是
        // 它新连上来的了。这一会儿里会话收尾了的话，那两条归收尾处置，这里不动（见 `doomed`）。
        Task { [weak self] in
            Interleaving.at(.rebuildClosing)
            if let control = closing.control { await self?.closeDoomed(control) }
            Interleaving.at(.rebuildControlClosed)
            if let video = closing.video { await self?.closeDoomed(video) }
        }
    }

    /// 把一条连接记成「定了要关」，返回它的号。拿着 `lifecycle` 调。
    private func doomLocked(_ transport: any Transport, control: Bool) -> Int {
        lastDoomed += 1
        doomed[lastDoomed] = (transport, control)
        return lastDoomed
    }

    /// 动手关一条定了要关的连接：先把它从 `doomed` 里取走（从这一刻起它归这一步，收尾不再接手、也不会把
    /// 一条正在关的连接交出去留着），再关。会话已经收尾的不动——收尾把 `doomed` 里的都接过去了，这里取不到。
    private func closeDoomed(_ ticket: Int) async {
        guard let transport = lifecycle.withLock({ doomed.removeValue(forKey: ticket)?.transport }) else {
            return
        }
        await transport.close()
    }

    /// 给走虚拟时钟的用例看的（包外看不到）：视频口上此刻是不是轮到车机来拉——应答交出去了，它的下一次
    /// 拉帧请求还没处理到。车机的请求其实马上就到，可用例要是在这一会儿里把钟拨过去几秒，这条口就显得
    /// 几秒没动静、被判成卡住。用例每拨一下钟之前等它变回 false。
    ///
    /// 会话失败了、收尾了就是 false：这条会话上不会再有拉帧请求来。用例手里记着的常常是「最近连出来的
    /// 那一条」，重连的当口记着的还是失败的那一条——它要是一直说「在等车机来拉」，拨钟的人就干等到超时。
    var isWaitingForTheCarsPull: Bool {
        lifecycle.withLock { !tornDown && !failed && mediaAttached && carOwesPull }
    }

    /// 也是给走虚拟时钟的用例看的：视频口上预先发了、车机的拉帧请求还没处理到的有几幅（一幅不欠是 0）。
    /// 预先发着的时候（`prefetch` 不是 0）帧先到车机、它的拉帧请求后到手机——用例读到帧，不等于手机处理过
    /// 那次请求。用例每拨一下钟之前等这个数回到该有的值，不然那次请求会被记在拨过之后的时刻上。
    /// 视频口没了、会话收尾了的时候是 0（那时没有哪一次请求还等得到）。
    var framesAheadOfTheCarsPulls: Int {
        get async { await media.framesAheadOfPulls }
    }

    /// 也是给走虚拟时钟的用例看的：判活记下的「最近一次从车机收到东西」是哪一刻（会话的钟，纳秒）；没在判活
    /// 是 nil。用例让车机发了一个包之后，等它变成钟此刻的读数再拨钟——靠真睡几十毫秒等那个包落地，机器忙的
    /// 时候不够（落地晚了就记在拨过之后的时刻上）。
    var lastHeardFromTheCarNanos: Int64? { lifecycle.withLock { watch?.lastHeardAt } }

    /// 视频口上「是不是该车机来拉了」变了（见 `MediaChannel` 的 `flow`）。画面这一路在显示时，
    /// 从 `since` 起视频口该有（或不该有）车机的数据。`since` 是我们把这次应答交给传输（或收到这次
    /// 拉帧请求）的那一刻。
    ///
    /// 它已经欠着一次拉帧、这期间我们又交出去一幅（预取，见 `defaultPrefetch`）或者它来拉了一次还是欠着：
    /// 「从什么时候起该有数据」不往后挪，还是头一次欠下的那一刻（它来拉过的话，静默从它最后一次来拉算，
    /// 见 `ChannelWatch.quietSince`）。原来每交一幅就重记一遍：车机不来拉了、画面隔一两秒才动一下的时候
    /// （进度条、时钟），每预先发一幅就把「卡住」的计时重来一遍，最多拖 `prefetch` 幅——一秒一幅是第 9 秒
    /// 才起嫌疑，两秒一幅是第 13 秒，拖过车机自己 10 秒的判死，它把整条会话拆掉，只重建画面就轮不到了。
    /// 每秒几十幅的画面上这几幅是一百多毫秒里发完的，看不出来；测试台量门槛时用的就是这种画面。
    private func videoFlowChanged(carOwesPull owes: Bool, since: Int64) {
        lifecycle.withLock {
            carOwesPull = owes
            guard mirrorPhase == .showing, mediaAttached else { return }
            if owes, watch?.isExpecting(.video) == true { return }
            watch?.expect(.video, since: owes ? since : nil)
        }
    }

    /// 业务口第二条上来了我们心跳的应答（`0x70000001`，或者不认得这条命令的车机回的「不支持」），
    /// 包头里带回了序号：到这个序号为止的心跳都算答了。
    /// 返回这个序号是不是我们某个还没应答的心跳。
    private func heartbeatAnswered(sequence: UInt32) -> Bool {
        let now = clock?.now().nanos
        var revival: (channel: ChannelWatch.Channel, quietNanos: Int64)?
        defer { if let revival { noteRevival(revival) } }
        return lifecycle.withLock {
            guard unansweredHeartbeats.contains(where: { $0.sequence == sequence }) else { return false }
            heartbeatEverAnswered = true
            // 这个应答等了多久，从还没被应答的最早那个心跳发出算起（判这条口卡没卡住就是从它算的）。等得久的
            // 那一笔在同一把锁里当场取走：留到出了锁再取，别的口的读循环会抢在中间把它盖掉。
            if let now, let asked = unansweredHeartbeats.first?.sentAt {
                watch?.answered(.p2c, after: now - asked, at: now)
                revival = watch?.takeRevival()
            }
            unansweredHeartbeats.removeAll { $0.sequence <= sequence }
            watch?.expect(.p2c, since: unansweredHeartbeats.first?.sentAt)
            return true
        }
    }

    // MARK: - 车机切到别的界面再回来

    /// 握手走完之后由 `connect` 调一次：控制口、视频口的两个监听交给会话留着，会话收尾（或判失败）时关。
    /// 车机应用从后台回到前台时，会往这两个口上各连一条新的。只接和业务口同一个地址连进来的。
    func keepListening(ctrl: any TransportListener, media: any TransportListener) {
        let kept = lifecycle.withLock { () -> Bool in
            established = true
            guard !tornDown, !failed else { return false }
            mirrorListeners = [ctrl, media]
            invitedAddress = c2pTransport?.peerAddress
            ctrlAttached = true
            mediaAttached = true
            return true
        }
        guard kept else {
            Task {
                await ctrl.close()
                await media.close()
            }
            return
        }
        track(Task { for await transport in ctrl.connections { await self.adoptControl(transport) } })
        track(Task { for await transport in media.connections { await self.adoptMedia(transport) } })
    }

    /// 记下一个会话期间起的任务，收尾时一起取消；已经收尾了就当场取消。
    private func track(_ task: Task<Void, Never>) {
        let late = lifecycle.withLock { () -> Bool in
            if tornDown { return true }
            tasks.append(task)
            return false
        }
        if late { task.cancel() }
    }

    /// 会话期间被挡掉的连接，最多为头几条各记一笔（和握手时那道门一样）：同一个网络里有人反复往这两个口上
    /// 连的话，不让它把诊断记录写满。
    static let notedRefusals = CallbackGate.notedRejections

    /// 连进来的是不是这条会话的那台车机。拿不到地址（对端的，或者当初业务口的）就不核对。
    ///
    /// 两头的地址都先按 `PeerAddress.normalized` 规整再比（同一台车机，一条连接报成 IPv4、另一条报成映射到
    /// IPv6 的写法，不能当成两台）。记下来的地址——来的那个、车机的那个——都只在是局域网地址时写原文
    /// （`PeerAdmissionGate.noted`）。
    private func admits(_ transport: any Transport, port: Int) -> Bool {
        let expected = lifecycle.withLock { invitedAddress }
        guard let expected else { return true }
        guard let actual = transport.peerAddress else {
            // 业务口那条报得出地址、这一条报不出：没法核对，照收（握手时也是这样），头一次记一笔——真机上
            // 要是出现，说明「只认被邀请的那台车机」这道核对在这条连接上其实没起作用。
            let first = lifecycle.withLock { () -> Bool in
                defer { unidentifiedConnectionNoted = true }
                return !unidentifiedConnectionNoted
            }
            if first { notes?.note("easyconn.connection.unidentified", ["port": "\(port)"]) }
            return true
        }
        guard PeerAddress.normalized(actual) != PeerAddress.normalized(expected) else { return true }
        let noted = lifecycle.withLock { () -> Bool in
            connectionsRefused += 1
            return connectionsRefused <= Self.notedRefusals
        }
        if noted {
            notes?.note(
                "easyconn.connection.refused",
                [
                    "port": "\(port)", "from": PeerAdmissionGate.noted(actual),
                    "car": PeerAdmissionGate.noted(expected),
                ])
        }
        return false
    }

    /// 控制口或视频口的读循环结束了（对端把它关了）。业务口还通着的话不判掉线、不发邀请：车机应用退到
    /// 后台时就是这样关的，过半秒左右它会说（`runStatus` 4177）；它也可能什么都不说、自己把两条口重新
    /// 连上（见 `MirrorPhase.interrupted`）。握手还没走完、或者没法等（没给时钟）时照旧按掉线处理。
    private func mirrorChannelClosed(control: Bool, generation: Int) async {
        enum Step { case stale, ignore, fail, wait }
        let (step, noteLater) = lifecycle.withLock { () -> (Step, Bool) in
            // 会话已经判了失败也记：几条口一起没的时候，后到的这几条就是从这里知道的（见 `readsEnded`）。
            if !tornDown, generation == (control ? ctrlGeneration : mediaGeneration) {
                readsEnded.insert(control ? "control" : "video")
            }
            guard !tornDown, !failed else { return (.stale, false) }
            // 这条连接已经被车机新连上的换掉了：旧的读到头不算数，新的那条什么都不要动。
            guard generation == (control ? ctrlGeneration : mediaGeneration) else { return (.stale, false) }
            // 这条连接没了：判活不再指望它上面有数据，之前在它上面见过的周期也不作数。
            if control {
                ctrlAttached = false
                nudge.control = nil
                watch?.reset(.control)
            } else {
                mediaAttached = false
                carOwesPull = false
                watch?.reset(.video)
            }
            guard clock != nil, !mirrorListeners.isEmpty else { return (.fail, false) }
            switch mirrorPhase {
            case .away, .interrupted, .returning:
                // 车机先说了在后台、口后关；或者另一条先关的，已经在等了；或者车机已经说它回到前台、
                // 我们正等它连回来，这时才轮到处理旧连接的收尾（它切走又马上切回来）——等的时限照旧。
                // 这一条的收尾也记一笔（出了锁记）；记不记见 `laterClosesNoted`。
                guard laterClosesNoted < 2 else { return (.ignore, false) }
                laterClosesNoted += 1
                return (.ignore, true)
            case .showing:
                mirrorPhase = .interrupted
                // 视频口单独断了、控制口还连着：记下是哪一条控制口（见 `controlToCloseAsANudgeLocked`）。
                nudge =
                    control || !ctrlAttached
                    ? MirrorNudge()
                    : MirrorNudge(
                        control: ctrlGeneration, video: mediaGeneration,
                        videoLostAt: clock?.now().nanos ?? 0)
                return (.wait, false)
            }
        }
        Interleaving.at(.channelEndJudged)
        if step == .stale { return }
        // 视频口没了：放下这条连接，队里的帧不要了。控制口没了：车机再也发不来「抬起」，按着的手指放开。
        if control {
            touchDelivery.withLock { releaseHeldTouchesLocked() }
        } else if step != .fail {
            // 带上是第几条：这一会儿里车机要是已经连了条新的上来，放下的不能是新的那条。
            await media.detach(link: generation)
        }
        switch step {
        case .stale:
            return
        case .ignore:
            // 已经在等了，又一条口读到头：诊断里看得出两条口各是什么时候断的、谁先谁后；用例拿它等
            // 「两条的断开都处理完了」。记在放下连接之后。
            if noteLater {
                notes?.note("easyconn.mirror.closed.later", ["channel": control ? "control" : "video"])
            }
        case .fail:
            markFailed(carClosedAChannel: true, ended: control ? "control" : "video")
        case .wait:
            // 先上时限、再记这一笔：看到这一笔的人（用例）可以认定时限已经在走。
            beginMirrorWait(while: .interrupted, failingWith: "easyconn.mirror.lost")
            notes?.note("easyconn.mirror.closed", ["channel": control ? "control" : "video"])
        }
    }

    /// 视频口断了、控制口还连着、车机也没说它在后台，等了 `mirrorRecoveryNotice` 画面还没连回来，而且这期间
    /// 控制口上又收到过车机的东西：车机多半不知道视频口没了。拿着 `lifecycle` 调；该动手时返回要关的那条
    /// 控制口（一段等待里只动一次手）。
    ///
    /// 车机自己收画面的时候两条口是一起关的（退到后台、把应用挪到另一块屏），前后差不到一秒。视频口没了
    /// 一秒半、控制口还好好地在说话，多半是 Wi‑Fi 短闪时系统废掉了正在往外写的视频口，而对端没有收到关闭：
    /// 车机那头视频口仍挂着等画面，我们在等它重连，两边会干等到约 10 秒超时。
    ///
    /// 主动把控制口关掉，车机就会按「画面的口断了只重建画面」把两条口一起重连，会话不断（约 1.5 秒连回、
    /// 3 秒恢复画面，而不必干等 10 秒）。非要等控制口上再来过东西才动手：断着网的时候关，关闭到不了车机，
    /// 这条控制口也就白搭上了。
    ///
    /// 只在我们这头开着「只重建画面」（`EasyConnLiveness.mirrorRebuildLimit`，握手里跟着声明）时做。车机那头
    /// 认不认不另看：不认的车机控制口一断就拆整条会话，我们整条重连，也比两边干等 10 秒快。
    private func controlToCloseAsANudgeLocked() -> Int? {
        guard nudgesMirror, !tornDown, !failed, liveness?.mirrorRebuildLimit != nil,
            mirrorPhase == .interrupted, ctrlAttached, !mediaAttached, nudge.control == ctrlGeneration,
            nudge.video == mediaGeneration, nudge.due, nudge.controlHeard, !nudge.done,
            let control = ctrlTransport
        else { return nil }
        nudge.done = true
        // 这条控制口从这一刻起不作数了（它的读循环收尾要等关上之后才轮到）：车机这时要是自己把视频口连了
        // 回来，不能拿它当「两条口都连着」——不然画面先算回来一次，它随后一关又算断一次。
        ctrlAttached = false
        watch?.reset(.control)
        // 决定和动手之间隔着一步（出了锁才关）：这一步里会话要是收尾了，这一条归收尾处置（见 `doomed`）。
        ctrlTransport = nil
        return doomLocked(control, control: true)
    }

    /// 第 `generation` 条控制口上收到了车机的一个包。视频口单独断着的那一段里记下来；该动手了就动手。
    private func heardControl(generation: Int) {
        guard let clock else { return }
        let now = clock.now().nanos
        let nudged = lifecycle.withLock { () -> Int? in
            guard mirrorPhase == .interrupted, ctrlAttached, !mediaAttached, !nudge.done,
                generation == ctrlGeneration, nudge.control == generation,
                now - nudge.videoLostAt >= MirrorNudge.settle.nanos
            else { return nil }
            nudge.controlHeard = true
            return controlToCloseAsANudgeLocked()
        }
        if let nudged { nudgeTheCar(closing: nudged) }
    }

    /// - Parameter control: 要关的那条控制口在 `doomed` 里的号。
    private func nudgeTheCar(closing control: Int) {
        // 决定和动手之间会话收尾了（那条控制口被收尾接过去了）：不动手，也不记这一笔。
        guard lifecycle.withLock({ doomed[control] != nil }) else { return }
        notes?.note("easyconn.mirror.nudged")
        track(Task { [weak self] in await self?.closeDoomed(control) })
    }

    /// 开始等画面这一路回来（`phase` 是 `interrupted` 或 `returning`）。分两段计时：过了
    /// `mirrorRecoveryNotice` 还没有结果，告诉上层「正在恢复画面」；满 `mirrorReturnLimit` 还没有，
    /// 记一笔 `topic` 并按掉线处理。这期间有了结果（车机说它在后台、两条口连回来了、会话没了），
    /// 计时作废。
    ///
    /// - Parameter limit: 这一次等多久；不给就是 `mirrorReturnLimit`。
    private func beginMirrorWait(while phase: MirrorPhase, failingWith topic: String, limit: TimeSpan? = nil)
    {
        let epoch = lifecycle.withLock { () -> Int? in
            guard !tornDown, !failed, mirrorPhase == phase else { return nil }
            mirrorWaitEpoch += 1
            return mirrorWaitEpoch
        }
        guard let epoch else { return }
        Interleaving.at(.mirrorWaitBegun)
        let limit = limit ?? mirrorReturnLimit
        scheduleMirrorWait(min(mirrorRecoveryNotice, limit), epoch: epoch) { [weak self] in
            self?.mirrorWaitNoticeDue(epoch, topic: topic, limit: limit)
        }
    }

    /// 排一个属于第 `epoch` 段等待的定时器。排的这一会儿里那段等待已经有了结果，就当场撤掉。
    ///
    /// 三步：领号、排、凭号记句柄。排定时器不在锁里做（钟到点是同步回调，回调要拿这把锁），所以「排上了」和
    /// 「句柄记下了」之间有一条缝，定时器可以在这条缝里到点——虚拟钟下用例一看到钟上有它就拨；真手机上是
    /// 进程正好冻在这两句之间、醒来已经过点。到点的回调照常往下走：第一截的回调会排上第二截。排第一截的这一头
    /// 随后才来记句柄，那时 `mirrorTimer` 里已经是第二截的那只：照原来的写法它被当成「原来那只」撤掉，这一段
    /// 等待就再没有谁来叫醒（车机不连回来，会话一直停在「正在恢复画面」，不判掉线、不重连）。
    /// 所以先领号：记句柄时号已经不是最新的（有人在这条缝里又排了一只），手上这只就是过时的——只撤它自己，
    /// 不动 `mirrorTimer`。
    private func scheduleMirrorWait(_ delay: TimeSpan, epoch: Int, _ work: @escaping @Sendable () -> Void) {
        guard let clock else { return }
        let arming = lifecycle.withLock { () -> Int? in
            guard !tornDown, !failed, mirrorWaitEpoch == epoch else { return nil }
            mirrorArming += 1
            return mirrorArming
        }
        guard let arming else { return }
        let token = clock.schedule(after: delay, work)
        let unwanted = lifecycle.withLock { () -> (any CancelToken)? in
            guard !tornDown, !failed, mirrorWaitEpoch == epoch, mirrorArming == arming else { return token }
            defer { mirrorTimer = token }
            return mirrorTimer
        }
        unwanted?.cancel()
    }

    /// 等了 `mirrorRecoveryNotice` 还没有结果：告诉上层正在恢复画面，接着等到满 `limit`。
    private func mirrorWaitNoticeDue(_ epoch: Int, topic: String, limit: TimeSpan) {
        let (due, nudged) = lifecycle.withLock { () -> (Bool, Int?) in
            guard !tornDown, !failed, mirrorWaitEpoch == epoch else { return (false, nil) }
            mirrorTimer = nil
            mirrorRecovering = true
            nudge.due = true
            return (true, controlToCloseAsANudgeLocked())
        }
        guard due else { return }
        Interleaving.at(.waitNoticeJudged)
        let rest = TimeSpan(nanos: max(limit.nanos - mirrorRecoveryNotice.nanos, 0))
        scheduleMirrorWait(rest, epoch: epoch) { [weak self] in self?.mirrorWaitExpired(epoch, topic: topic) }
        notes?.note("easyconn.mirror.waiting")
        // 记录里先有「等满了」那一笔，再有「动手」那一笔：读记录的人和工具都按这个先后认。
        if let nudged { nudgeTheCar(closing: nudged) }
        announcePresence()
    }

    /// 等满了：按掉线处理。「这一段等待还作数」和「会话判失败」在同一把锁里定下来——要是先定「到点了」、
    /// 出了锁再去判失败，这一会儿里车机正好把两条口连回来的话，刚接上的会话会被这个过时的结论拆掉。
    /// 到点之后才连回来的不算数：那两条新连接由接它们的那一头关掉。
    private func mirrorWaitExpired(_ epoch: Int, topic: String) {
        Interleaving.at(.waitExpiryDue)
        let failing = lifecycle.withLock { () -> Failing? in
            guard mirrorWaitEpoch == epoch else { return nil }
            return failLocked(carClosedAChannel: false, at: nil)
        }
        guard let failing else { return }
        Interleaving.at(.waitExpiryJudged)
        notes?.note(topic)
        finishFailing(failing)
    }

    /// 车机说它的投屏应用退到后台了 / 回到前台了。
    private func carRunStatusChanged(_ status: EasyConnCarStatus.RunStatus) async {
        switch status {
        case .background:
            let (entered, timer) = lifecycle.withLock { () -> (Bool, (any CancelToken)?) in
                guard !tornDown, !failed, mirrorPhase != .away else { return (false, nil) }
                mirrorPhase = .away
                nudge = MirrorNudge()
                carIsAway = true
                awaySince = clock?.now()
                // 车机不在投屏页面：控制口、视频口上不该有数据（哪怕连接还在）；业务口上的按宽限判。
                watch?.expect(.control, since: nil)
                watch?.expect(.video, since: nil)
                // 在等它恢复画面的话，不用等了：它在后台，没有时限。
                mirrorWaitEpoch += 1
                mirrorRecovering = false
                defer { mirrorTimer = nil }
                return (true, mirrorTimer)
            }
            Interleaving.at(.backgroundJudged)
            timer?.cancel()
            guard entered else { return }
            // 车机的投屏页面不在屏上了（切到别的界面、弹出倒车影像）：按着的手指它不会再报「抬起」——有的
            // 车机这时连控制口都不关——在上层那头放开。
            touchDelivery.withLock { releaseHeldTouchesLocked() }
            notes?.note("easyconn.background")
            announcePresence()
        case .foreground:
            enum Step { case ignore, wait, back(Return) }
            let step = lifecycle.withLock { () -> Step in
                guard !tornDown, !failed else { return .ignore }
                switch mirrorPhase {
                case .showing, .returning:
                    return .ignore
                case .away, .interrupted:
                    // `interrupted`：口关了、没等到「已到后台」，车机却先说它在前台——它切走又马上
                    // 切回来了。和从后台回来一样，等它把两条口连回来（时限从这一刻重新算）。
                    // 两条口一直没关的车机：当场接着发画面。
                    if ctrlAttached, mediaAttached { return .back(backToShowingLocked()) }
                    mirrorPhase = .returning
                    return .wait
                }
            }
            Interleaving.at(.foregroundJudged)
            switch step {
            case .ignore:
                return
            case .back(let back):
                back.timer?.cancel()
                reviewLiveness()
                inputContinuation.yield(.keyframeRequest)
                noteMirrorIsBack(back)
            case .wait:
                beginMirrorWait(while: .returning, failingWith: "easyconn.foreground.timeout")
            }
        }
    }

    /// 画面这一路回来时要带出锁外的东西：要撤的时限、车机是不是从后台回来的、在后台待了多久。
    private struct Return {
        let timer: (any CancelToken)?
        let wasAway: Bool
        let awayMillis: Int64?
    }

    /// 回到「车机在取画面」。拿着 `lifecycle` 调。
    ///
    /// 「从关键帧开始」和「又可以发画面了」是同一步：不在显示的这段时间里源交来的画面都没发，车机缺了
    /// 这些帧，接下来的增量帧它解不了。所以在这里（还拿着锁）就让增量帧等关键帧——要是等出了锁再设，
    /// 这一会儿里到的增量帧已经看到「可以发了」，会抢在关键帧前面发出去。拿锁的次序：先 `lifecycle`，
    /// 后 `negotiationLock`（没有反过来拿的地方）。
    private func backToShowingLocked() -> Return {
        negotiationLock.withLock { negotiation?.awaitingKeyframe = true }
        defer {
            mirrorPhase = .showing
            nudge = MirrorNudge()
            shownOnVideoLink = mediaGeneration
            laterClosesNoted = 0
            mirrorTimer = nil
            mirrorWaitEpoch += 1
            mirrorRecovering = false
            carIsAway = false
            awaySince = nil
        }
        var millis: Int64?
        if let since = awaySince, let clock { millis = (clock.now().nanos - since.nanos) / 1_000_000 }
        // 画面又在显示了：从此刻起控制口该有心跳；视频口按最近一次得知的「该不该车机来拉」。
        // 判活回到正常的时限，由调用方出了锁当场评一次（`reviewLiveness`）。
        if let now = clock?.now().nanos {
            watch?.expect(.control, since: now)
            watch?.expect(.video, since: carOwesPull ? now : nil)
        }
        return Return(timer: mirrorTimer, wasAway: carIsAway, awayMillis: millis)
    }

    /// 把「车机在不在投屏页面」报给上层。报的是**此刻**的状态，和上一次报的一样就不报；谁先拿到次序锁
    /// 谁先报。这样两头几乎同时变（车机的「已到后台」刚处理到一半，它的两条口已经连回来了）时，
    /// 上层最后看到的一定是真实的那个，不会停在过时的「在别的界面」上。
    private func announcePresence() {
        presenceOrder.withLock {
            let now: SinkPresence = lifecycle.withLock {
                mirrorRecovering ? .recovering : carIsAway ? .away : .presenting
            }
            guard now != announcedPresence else { return }
            announcedPresence = now
            presence.send(now)
        }
    }

    /// 车机往控制口的监听上连了一条新的（它的投屏应用回到前台了）：换上它，视频配置、启动由读循环照常应答
    /// ——这次要的尺寸可能和之前不一样，走的还是「会话中途改格式」那条路。
    private func adoptControl(_ transport: any Transport) async {
        guard admits(transport, port: 10711) else { return await transport.close() }
        let (generation, old) = lifecycle.withLock { () -> (Int?, (any Transport)?) in
            guard !tornDown, !failed else { return (nil, nil) }
            ctrlGeneration += 1
            ctrlAttached = true
            readsEnded.remove("control")
            // 新的控制口：之前见过的周期不作数；画面正在显示的话（旧连接的收尾还没轮到处理），从此刻起算。
            watch?.reset(.control)
            if mirrorPhase == .showing { watch?.expect(.control, since: clock?.now().nanos) }
            defer { ctrlTransport = transport }
            return (ctrlGeneration, ctrlTransport)
        }
        guard let generation else { return await transport.close() }
        // 旧的那条控制口上按着的手指，车机不会在新的这条上补「抬起」：在上层那头放开。旧口这时多半还没
        // 读到头——等它读到头时已经不是当前这一条，那边的收尾什么都不动（见 `mirrorChannelClosed`），所以
        // 得在这里放；不放的话那根手指在手机上一直按着，直到同一个编号再按一次。从这一刻起旧口上晚到的
        // 触控也不再收。
        touchDelivery.withLock {
            touchControlGeneration = generation
            releaseHeldTouchesLocked()
        }
        Interleaving.at(.controlSwapped)
        await old?.close()
        // 被我们放开、还在等「抬起」的手指照旧记着：新的控制口上它们要是又来了移动或抬起（没有先
        // 按下），照旧不往上送；重新按下才算新的一次。
        track(
            Task {
                await self.runCtrl(transport, generation: generation, promise: FormatPromise())
                await self.mirrorChannelClosed(control: true, generation: generation)
            })
        Interleaving.at(.controlReading)
        await mirrorMayBeBack()
    }

    /// 车机往视频口的监听上连了一条新的：换上它，从关键帧接着发。
    ///
    /// 「视频口连着」要等新连接真的换到视频通道上之后才算。换的这一会儿里（关旧的、放下、接上）控制口那一头
    /// 要是来问「两条口都连着了吗」，答案是还没有——不然画面会被提前当成「回来了」（补发的关键帧送进一条
    /// 还没接上的通道、白要一次关键帧、多记一笔），等这里走完又算一次。
    private func adoptMedia(_ transport: any Transport) async {
        guard admits(transport, port: 10710) else { return await transport.close() }
        let (generation, old) = lifecycle.withLock { () -> (Int?, (any Transport)?) in
            guard !tornDown, !failed else { return (nil, nil) }
            mediaGeneration += 1
            mediaAttached = false
            readsEnded.remove("video")
            // 新的视频口：该不该有数据等它上面第一次收发之后由 `videoFlowChanged` 给。
            carOwesPull = false
            watch?.reset(.video)
            defer { mediaTransport = transport }
            return (mediaGeneration, mediaTransport)
        }
        guard let generation else { return await transport.close() }
        Interleaving.at(.videoSwapped)
        await old?.close()
        await media.detach()
        Interleaving.at(.videoDetached)
        let continuation = inputContinuation
        await media.attach(
            transport, link: generation, keyframeSink: { continuation.yield(.keyframeRequest) },
            flow: { [weak self] owes, since in self?.videoFlowChanged(carOwesPull: owes, since: since) },
            stamp: { [weak self] in self?.clock?.now().nanos ?? 0 })
        // 换好了，这才算「视频口连着」。（视频口上的新连接是一条一条接的，这期间不会有更新的一条插进来。）
        // 换的这一会儿里会话收了尾、或者判了失败：这条连接已经归收尾处置（关掉，或者留着晚点关——留着的
        // 不许读写），不算连着，也不在它上面起读循环。上面那一下 `attach` 在通道关了之后本来就不作数。
        Interleaving.at(.videoAttached)
        let stillLive = lifecycle.withLock { () -> Bool in
            guard !tornDown, !failed else { return false }
            mediaAttached = true
            return true
        }
        guard stillLive else { return }
        track(
            Task {
                await self.runMedia(transport)
                await self.mirrorChannelClosed(control: false, generation: generation)
            })
        Interleaving.at(.videoReading)
        await mirrorMayBeBack()
    }

    /// 车机新连上一条控制口或视频口之后问一次：两条口都连着了吗？都连着，画面这一路就回来了。
    ///
    /// 两头各问各的，谁先问到「都连着了」谁办，后问的那一头不再办第二遍。
    ///
    /// 还有一种要办的：画面看着一直在显示，可现在连着的视频连接不是开始显示时的那一条。那头的解码器是
    /// 新建的，得从关键帧重新开始、向源再要一个。「看着一直在显示」是这样来的：车机切走又马上切回来，
    /// 它的「回到前台」先处理到了，而旧连接的收尾还排在后面——那一刻两条旧连接看着还连着，画面当场算
    /// 回来了，新的视频连接随后才到。
    private func mirrorMayBeBack() async {
        enum Step { case nothing, back(Return), restart }
        let step = lifecycle.withLock { () -> Step in
            guard !tornDown, !failed, ctrlAttached, mediaAttached else { return .nothing }
            if mirrorPhase != .showing { return .back(backToShowingLocked()) }
            guard shownOnVideoLink != mediaGeneration else { return .nothing }
            shownOnVideoLink = mediaGeneration
            return .restart
        }
        Interleaving.at(.returnJudged)
        let back: Return
        switch step {
        case .nothing:
            return
        case .back(let returned):
            returned.timer?.cancel()
            reviewLiveness()
            back = returned
        case .restart:
            back = Return(timer: nil, wasAway: false, awayMillis: nil)
        }
        // 先向源要新的关键帧，再补旧的：源出一个关键帧要时间，早一步要、新画面就早一步到。补旧的那一下
        // 可能要等它写上线（车机已经来拉了的话），不能让向源要的这一声排在它后面——那一会儿里源交来的
        // 增量帧都在等关键帧，白白丢掉。
        inputContinuation.yield(.keyframeRequest)
        // 和重连一样：缓存里有尺寸对得上的上一个关键帧就先补给车机，它不用黑着等新的。源的新关键帧要是
        // 已经抢先排进视频通道了，或者取出来之后车机又改了尺寸，就不补（见 `MediaChannel.prime`）。
        let (format, epoch) = negotiatedWithEpoch
        if let primed = keyframeCache?.matching(width: format.width, height: format.height) {
            Interleaving.at(.returnPriming)
            if await media.prime(primed.frame, formatEpoch: epoch, onlyWhileWaiting: true) {
                notePrimed(primed, why: "return")
            }
        }
        Interleaving.at(.returnPrimed)
        noteMirrorIsBack(back)
    }

    /// 画面这一路回来了：记一笔，往上报。（向源要关键帧由调用方先做了。增量帧等关键帧这件事也不在这里设：
    /// 回到「车机在取画面」的那一步已经设了，见 `backToShowingLocked`；换了新的视频连接的，视频通道在
    /// 放下旧连接时就在等关键帧了。）
    ///
    /// 注意：车机从后台回到前台时**不补发** `0x20210`，避免用户改听车机收音机后一回投屏页面音源就被抢走。
    private func noteMirrorIsBack(_ back: Return) {
        if back.wasAway {
            notes?.note("easyconn.foreground", back.awayMillis.map { ["awayMillis": "\($0)"] } ?? [:])
        } else {
            // 车机没说过它在后台，两条口却是新连上的（它自己把画面这一路重建了一遍）。
            notes?.note("easyconn.mirror.reopened")
        }
        announcePresence()
    }

    /// 请车机切换车机蓝牙音频通道（P2C `0x20210`，`{"sendPlayEvent":false}`）。
    /// 仅在这一遍的声音留给手机自己走时（「投屏时传输声音」关着开的投）于开投连成与整条会话断线重建时发出；
    /// 发送失败只记诊断不拆会话。
    private func acquireBluetoothAudio(why: String) async {
        guard acquiresBluetoothAudio, let biz = bizTransport,
            lifecycle.withLock({ !tornDown && !failed })
        else { return }
        let packet = EasyConnFraming.business(
            EasyConnAudio.acquireBluetoothCommand,
            EasyConnAudio.encodeAcquireBluetooth(sendPlayEvent: false))
        do {
            try await biz.send(packet)
            notes?.note("easyconn.bluetooth.acquire", ["state": "sent", "why": why])
        } catch {
            notes?.note("easyconn.bluetooth.acquire", ["state": "failed", "why": why])
        }
    }

    /// 取监听器上的第一条反连；流结束（取消/关闭）即抛 `closed`。
    private static func firstConnection(of listener: any TransportListener) async throws
        -> any Transport
    {
        for await transport in listener.connections { return transport }
        throw TransportError.closed
    }

    /// 起一条业务通道的处理循环；通道流结束（车机掉线）即标记会话失败，让 send 抛错触发重连。
    /// - Parameter carAsks: 这条是不是「车机问、手机答」的那一条（C2P，业务口的第一条连接）。
    private func startBiz(_ biz: any Transport, carAsks: Bool) {
        tasks.append(
            Task {
                await self.runBiz(biz, carAsks: carAsks)
                self.markFailed(carClosedAChannel: true, ended: carAsks ? "c2p" : "p2c")
            })
    }

    /// 收场时把四条口各自的总账记一笔（一条会话一次；没开判活的不记）：收到几个包、对面的节拍（相邻两个
    /// 周期性的包最常见隔多久）、该有数据的时候最长一次安静了多久又自己来了包。车机那一版的心跳多久一个、
    /// 断一下网之后各条口多久自己缓过来，测试台量的是它那一版车机、那条链路；这一笔让每一趟真的投屏都留下
    /// 自己的数。
    private func noteHeard() {
        guard let watch = lifecycle.withLock({ self.watch }) else { return }
        var fields: [DiagnosticNote.Field] = []
        for channel in ChannelWatch.Channel.allCases {
            let heard = watch.heard(channel)
            fields.append(DiagnosticNote.Field(channel.name, "\(heard.packets)"))
            fields.append(
                DiagnosticNote.Field(
                    "\(channel.name)BeatMs", heard.beat.map { "\($0 / 1_000_000)" } ?? "-"))
            fields.append(DiagnosticNote.Field("\(channel.name)BeatOf", "\(heard.beatPairs)"))
            fields.append(
                DiagnosticNote.Field("\(channel.name)LongestMs", "\(heard.longestQuiet / 1_000_000)"))
        }
        notes?.record(DiagnosticNote(topic: "easyconn.heard", fields: fields))
    }

    /// 收场时把车机取画面的累计数记一笔（一条会话一次；一次都没来要过就不记）。
    private func notePulls() {
        let stats = pullCounters.snapshot
        guard stats.pulls > 0 else { return }
        let average = Double(stats.waitNanos) / Double(stats.pulls) / 1_000_000
        let losses = pullCounters.lossesSnapshot
        notes?.note(
            "easyconn.pulls",
            [
                "pulls": "\(stats.pulls)", "empty": "\(stats.emptyPulls)",
                "avgWaitMillis": String(format: "%.1f", average),
                "dropped": "\(losses.dropped)", "jumps": "\(losses.jumps)",
                "clears": "\(losses.clears)", "skipped": "\(losses.skipped)",
            ])
        pullCounters.noteHitchesAtClose()
    }

    private let pullCounters = PullCounters()
    /// 待发队列里队头那一帧等满这么久就清队（构造时给的 `maximumFrameAge`）；只为了在实时数里说出这条线。
    private let videoClearsAfter: TimeSpan?
    /// 车机取画面到此刻为止的累计数：来要了多少次、其中多少次这边没有新画面、每次平均等多久。
    public var pullStats: SinkPullStats? { pullCounters.snapshot }

    /// 给人看的实时状态里这条会话的数（见 `SinkLiveStats`）。读它只拿一下计数那把锁，不进视频通道。
    /// - 送出去的：往视频口上写了的画面（空帧不算）。视频口中途换过连接接着数。
    /// - 没送的：积压、滞留清掉的（整队清空和跳到关键帧时丢的都在里面），加上等关键帧时到了又用不上、当场扔掉
    ///   的——和记录里的 `dropped + skipped` 是同一个数。
    /// - 积着的：待发队列里最旧的一帧已经等了多久（队空着是 0）。**不含已经交给系统、还在路上的**（这头看
    ///   不到系统缓冲里还剩多少），所以链路窄的时候它是涨到半秒、清队、归零的锯齿，不是「延迟」。
    /// - 清队线：队头那一帧等满 `maximumFrameAge` 就整队清掉（`EasyConnReverseSink.defaultMaximumFrameAge`）；没设
    ///   这个时限的（用例里）不给。
    public var liveStats: SinkLiveStats? {
        let live = pullCounters.liveNow
        return SinkLiveStats(
            videoFramesSent: live.picturesSent, videoFramesDropped: live.notDelivered,
            queueClears: live.clears,
            backlog: .milliseconds(live.backlogMillis),
            backlogClearsAt: videoClearsAfter.map { .milliseconds(Int($0.nanos / 1_000_000)) })
    }

    /// 车机明确不接受这台手机（它的投屏应用没有激活）而把会话断了时的原因
    /// （`SinkConnectError.receiverNotActivated`）；车机自己要求停止投屏的（`0x106F0`）是
    /// `ReceiverAskedToStop`——那不是失败；别的时候 nil。
    /// 编排器看到它就不再重连——没激活的再连也是同样的结果，每连一次车机都弹一次「软件尚未激活」；车机要求
    /// 停的再去邀请，等于把它刚退出的投屏又拉回来。两样都有时说没激活的那一种（那一种要带着原因按着）。
    public var terminalFailure: (any Error)? {
        // 两种错误类型分开返回并显式标注闭包返回类型，兼容不同版本的 Swift 编译器类型推断。
        lifecycle.withLock { () -> (any Error)? in
            if let rejection { return rejection }
            return stopRequested ? ReceiverAskedToStop() : nil
        }
    }

    /// 车机报来的一项文字记进诊断时最多留这么多个字符。
    public static let carFieldLimit = 64

    /// 握手里车机报的自己的情况（`0x10010`）：记一笔，诊断时看得出是哪种车机、投屏应用哪个版本。
    /// 只记型号和版本这一类；车机的编号、蓝牙地址和配对码不记（编号只记「和它宣告的那个对不对得上」）。
    ///
    /// 这些文字是对端给的：每一项先去敏（控制字符和换行去掉、成串的不透明数据换成长度，见
    /// `ErrorDigest.redacting`），再截到 `carFieldLimit` 个字符——一项不许带出一大段东西。
    private func noteCar(_ info: EasyConnClientInfo?) {
        guard let info, let notes else { return }
        var fields: [DiagnosticNote.Field] = []
        func add(_ name: String, _ value: String?) {
            guard let value else { return }
            let clean = ErrorDigest.redacting(value)
            guard !clean.isEmpty else { return }
            let kept =
                clean.count > Self.carFieldLimit ? String(clean.prefix(Self.carFieldLimit)) + "…" : clean
            fields.append(DiagnosticNote.Field(name, kept))
        }
        add("name", info.huName)
        add("brand", info.carBrand)
        add("model", info.carModel)
        add("app", info.appPackage)
        add("appVersion", info.appVersion)
        add("appBuild", info.appBuild)
        add("channel", info.channel)
        add("flavor", info.flavor)
        add("sdk", info.sdkVersion)
        add("pxc", info.pxcVersion)
        add("product", info.productType)
        add("screenType", info.screenType.map { "\($0)" })
        add("dpi", info.dpi.map { "\($0)" })
        add("mirrorReconnect", info.supportMirrorReconnect.map { $0 ? "true" : "false" })
        // 车机说它给不给麦克风（它的配置里「用车机的麦克风还是手机的」）：要不要请它录音回传先看这一项。
        add("mic", info.supportMic.map { $0 ? "true" : "false" })
        // 车机在握手里上报的断线超时秒数：本端判活门槛必须短于该值，记录下来便于核对各机型差异。
        add("socketTimeout", info.socketTimeoutPeriod.map { "\($0)" })
        add("socketTimeoutWifi", info.socketTimeoutPeriodWifi.map { "\($0)" })
        // 车机说它的屏收不收触摸（`supportScreenTouch`）：实车上点不动时先看这一项。
        add("touch", info.supportScreenTouch.map { $0 ? "true" : "false" })
        // 车机说它要不要手机帮它对时（`supportSyncCorrectTime`）。它问「手机几点」（`0x10450`）我们不答；
        // 对端拿到时间后的具体用途尚未实测验证，先记录车机是否上报这一项。
        add("syncTime", info.supportSyncCorrectTime.map { $0 ? "true" : "false" })
        // 它在会话里报的编号，和它在局域网上宣告的那个对不对得上：只记结果和报的那个有多长，记下来好核对
        // （`EasyConnClientInfo.identityCheck`）。两头的原文照旧不记。
        let check = info.identityCheck(against: announcedIdentity)
        fields.append(DiagnosticNote.Field("identity", check.verdict.rawValue))
        if let bytes = check.reportedBytes {
            fields.append(DiagnosticNote.Field("identityBytes", "\(bytes)"))
        }
        func flag(_ name: String, _ value: Bool?) {
            if let value { fields.append(DiagnosticNote.Field(name, value ? "1" : "0")) }
        }
        flag("identityRaw", check.rawEqual)
        flag("identityRawNoCase", check.rawEqualIgnoringCase)
        flag("identityDigestNoCase", check.digestEqualIgnoringCase)
        notes.record(DiagnosticNote(topic: "easyconn.car", fields: fields))
    }

    /// 一条会话里「没有专门处理的命令」最多记这么多笔（各通道合计）：防着哪台车机不停地换着号发。
    private static let unhandledNoteLimit = 32

    /// 一条会话里最多记这么多笔收到的业务包（`easyconn.c2p.packet`）：够看清按方向盘那几下有没有东西来。
    private static let inboundNoteLimit = 600

    /// `0x10600` 的内容头最多记几回（`easyconn.packet.hex`）。
    private static let envelopeHeadNoteLimit = 4

    /// 收到一个没有专门处理的命令：这条会话里每条通道、每个命令号只记一次——记号和体长，不记内容。
    /// 换了一版的车机多发了什么、我们没接什么，诊断文件里看得出来。
    ///
    /// 开着 `recordsUnhandledCommandBodies`（只给调试构建开）时，`bodyNotedCommands` 白名单里的命令头一次
    /// 另把内容记下来（`easyconn.command.body`，见 `bodyNotes`），用于观测不同车机版本的载荷；名单外的只有号和体长。
    private func noteUnhandled(_ command: UInt32, body: Data, on channel: String) {
        guard countCommand(command, on: channel) else { return }
        let name = "0x" + String(command, radix: 16)
        notes?.note(
            "easyconn.command.unhandled", ["channel": channel, "command": name, "bytes": "\(body.count)"])
        guard recordsUnhandledCommandBodies, channel == "c2p", Self.bodyNotedCommands.contains(command) else {
            return
        }
        let parts = Self.bodyNotes(body)
        for (index, hex) in parts.enumerated() {
            notes?.note(
                "easyconn.command.body",
                [
                    "channel": channel, "command": name, "bytes": "\(body.count)",
                    "part": "\(index + 1)/\(parts.count)", "hex": hex,
                ])
        }
    }

    /// 内容可以记下来的命令（车机在业务口第一条上发的；别的口上来的一律不记内容）。**只记白名单里的**：
    /// 部分未专门处理的命令（如车机 FTP 服务请求）可能携带车机侧账号口令，不能按默认原样记入导出日志。
    ///
    /// 加入白名单前须确认载荷不含口令、密钥或账号：
    /// - `0x10040`（车机要不要导航小图标）：两个整数。
    /// - `0x10450`（问手机时间）：空载荷。
    ///
    /// 明确不入白名单：FTP 服务请求命令、`0x10370`（运行统计，编码数据不可读）、授权校验命令
    /// （`EasyConnCommand.C2P.licenseChecks`）；`0x10430`（问位置）有专门处理，不走此处。
    static let bodyNotedCommands: Set<UInt32> = [0x10040, 0x10450]

    /// 车机说它每一类声音要不要经这条连接收（`0x10020`）：记一笔 `easyconn.audio.routing`，内容变了再记。
    ///
    /// 供排查车机不放音或双路冲突时核对各音源开关字段（字段含义在实车上未逐项验证）。
    private func noteAudioRouting(_ body: Data) {
        let routing = EasyConnAudio.Routing(body)
        let text = routing.noteFields.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
        let changed = lifecycle.withLock { () -> Bool in
            guard audioRoutingNoted != text else { return false }
            audioRoutingNoted = text
            return true
        }
        guard changed else { return }
        notes?.record(DiagnosticNote("easyconn.audio.routing", routing.noteFields))
    }

    /// 车机的一个实体按键该不该往上送、送成什么。
    ///
    /// 多媒体键（`EasyConnButton.PressDetector.codes`）先过 `pressDetector`：只发「按下、抬起」的车机，
    /// 抬起那一下补成一次点按——声音随投屏送（不经车机蓝牙音乐）时，方向盘的切歌键只有这样才切得了歌。
    /// 其余键照旧只认点按和长按（`EasyConnButton.inputEvent`）。切歌键 500 毫秒之内连着来的只算一次
    /// （`EasyConnButton.Debounce`；没给钟就不挡）。
    private func buttonInput(_ button: EasyConnButton.Event) -> InputEvent? {
        let at = clock?.now().nanos
        let outcome = lifecycle.withLock { () -> (event: InputEvent?, outcome: String) in
            let pressable: EasyConnButton.Event
            if EasyConnButton.PressDetector.codes.contains(button.code) {
                switch pressDetector.decide(button, atNanos: at) {
                case .trigger(let decided):
                    pressable = decided
                case .waiting:
                    buttonTally.ignored += 1
                    return (nil, "pressed")
                case .duplicate:
                    buttonTally.ignored += 1
                    return (nil, "duplicate")
                }
            } else {
                guard button.type == .click || button.type == .longPress else {
                    buttonTally.ignored += 1
                    return (nil, "ignored")
                }
                pressable = button
            }
            guard let event = EasyConnButton.inputEvent(from: pressable) else {
                buttonTally.unmapped += 1
                return (nil, "unmapped")
            }
            if let at, !buttonDebounce.admits(pressable, atNanos: at) {
                buttonTally.debounced += 1
                return (nil, "debounced")
            }
            if pressable.type == .click { buttonTally.clicks += 1 } else { buttonTally.longPresses += 1 }
            return (event, "sent")
        }
        noteButtonEvent(button, outcome: outcome.outcome)
        return outcome.event
    }

    /// 车机报来的按键头几笔（`easyconn.button.event`：键码、报法、送上去没有），一次会话最多记
    /// `buttonEventNotes` 笔，只记键码不记载荷。
    ///
    /// 「方向盘切不了歌」是不是车机压根没把按键报过来，只有这几笔分得出来：一笔都没有 = 车机没发；
    /// 有 `pressed` = 只报了按下；有 `duplicate` = 同一次按键报了两回；有 `unmapped` = 键码没有对应的语义。
    private func noteButtonEvent(_ button: EasyConnButton.Event, outcome: String) {
        guard let notes else { return }
        let seen = lifecycle.withLock { () -> Int? in
            guard buttonEventsNoted < Self.buttonEventNotes else { return nil }
            buttonEventsNoted += 1
            return buttonEventsNoted
        }
        guard let seen else { return }
        notes.note(
            "easyconn.button.event",
            [
                "n": "\(seen)", "code": "\(button.code)", "type": "\(button.type)",
                "outcome": outcome,
            ])
    }

    /// 车机问手机在哪（`0x10430`）：头一次记一笔 `easyconn.location.asked`，之后的照「又来了」那样数——
    /// 答了「没有位置」之后它还问不问、隔多久问一次，实车上没见过，要看得出来。
    private func noteLocationAsked(bytes: Int) {
        guard countCommand(EasyConnLocationQuery.command, on: "c2p") else { return }
        notes?.note("easyconn.location.asked", ["bytes": "\(bytes)", "answered": "noFix"])
    }

    /// 车机发来昼夜通知（`0x10200`）却解析不出布尔 `night`：头一次记一笔 `easyconn.nightmode.unreadable`
    /// （只记通道与体长，不记原始载荷），之后的照「又来了」那样数，避免静默拒收后现场诊断看不出车机发过该命令。
    private func noteNightModeUnreadable(bytes: Int, on channel: String) {
        guard countCommand(EasyConnCommand.C2P.nightMode, on: channel) else { return }
        notes?.note("easyconn.nightmode.unreadable", ["channel": channel, "bytes": "\(bytes)"])
    }

    /// 数一条命令来了几次（按「通道:命令号」）。头一次返回 true（由调用方记它自己的那一笔）；第 2 到第 4 次
    /// 在这里各记一笔 `easyconn.command.again`；一条会话最多数 `unhandledNoteLimit` 种，再多的不数、返回 false。
    private func countCommand(_ command: UInt32, on channel: String) -> Bool {
        let key = "\(channel):\(command)"
        let at = clock?.now().nanos
        let (first, again) = lifecycle.withLock {
            () -> (Bool, (times: Int, sinceFirst: Int64, sinceLast: Int64)?) in
            if var seen = unhandledSeen[key] {
                // 钟读不到（没给）就只数次数。
                let now = at ?? seen.last
                let again = (seen.times + 1, now - seen.first, now - seen.last)
                (seen.times, seen.last) = (seen.times + 1, now)
                unhandledSeen[key] = seen
                return (false, again)
            }
            guard unhandledNoted.count < Self.unhandledNoteLimit else { return (false, nil) }
            unhandledNoted.insert(key)
            unhandledSeen[key] = (channel, command, 1, at ?? 0, at ?? 0)
            return (true, nil)
        }
        if let again, again.times <= Self.unhandledRepeatsNoted {
            noteUnhandledAgain(command, on: channel, again)
        }
        return first
    }

    /// 同一条命令，第 2 到第 4 次来各记一笔；再多的只在收场时记个总数（`noteUnhandledRepeats`）。
    static let unhandledRepeatsNoted = 4

    /// 同一条没专门处理的命令又来了（`easyconn.command.again`）：第几次、离头一次多久、离上一次多久。
    ///
    /// 车机把哪条命令重发了、隔多久重发（得到「不支持」之后的重试，或者一路上隔一阵问一次），原来的记录
    /// 看不出来：每条命令只记头一次。测试台上「问位置」得到「不支持」会隔 2 秒重试 3 次；实车上有没有哪条
    /// 命令在反复来，要靠这一笔。
    private func noteUnhandledAgain(
        _ command: UInt32, on channel: String, _ again: (times: Int, sinceFirst: Int64, sinceLast: Int64)
    ) {
        notes?.note(
            "easyconn.command.again",
            [
                "channel": channel, "command": "0x" + String(command, radix: 16), "n": "\(again.times)",
                "afterMs": "\(again.sinceFirst / 1_000_000)", "sinceLastMs": "\(again.sinceLast / 1_000_000)",
            ])
    }

    /// 收场时：来了不止 `unhandledRepeatsNoted` 次的命令各记一笔总数（`easyconn.command.repeated`）——一共几次、
    /// 头一次到最后一次隔了多久。车机一路上隔一阵问一次的那种命令在这里看得出来。
    private func noteUnhandledRepeats() {
        let repeated = lifecycle.withLock {
            unhandledSeen.values.filter { $0.times > Self.unhandledRepeatsNoted }
        }
        for seen in repeated.sorted(by: { ($0.channel, $0.command) < ($1.channel, $1.command) }) {
            notes?.note(
                "easyconn.command.repeated",
                [
                    "channel": seen.channel, "command": "0x" + String(seen.command, radix: 16),
                    "times": "\(seen.times)", "spanMs": "\((seen.last - seen.first) / 1_000_000)",
                ])
        }
    }

    /// 一条命令的内容最多记这么多字节（多出来的不记，`bytes` 里有全长）。
    static let bodyNoteLimit = 1200
    /// 一笔里放这么多字节：记录里一个值最多 2000 个字符，再长会被截断。
    static let bodyNoteBytesPerPart = 800

    /// 把内容写成记录里放得下、不会被当成「成串的不透明数据」遮掉的样子：十六进制、每 4 个字节一组、组间
    /// 一个空格（连着 16 个以上十六进制字符会被遮成 `…(N)`）；一笔 800 字节，最多 1200 字节。空的内容没有。
    static func bodyNotes(_ body: Data) -> [String] {
        let kept = [UInt8](body.prefix(bodyNoteLimit))
        return stride(from: 0, to: kept.count, by: bodyNoteBytesPerPart).map { start in
            let part = kept[start..<min(start + bodyNoteBytesPerPart, kept.count)]
            return stride(from: part.startIndex, to: part.endIndex, by: 4).map { group in
                part[group..<min(group + 4, part.endIndex)].map { String(format: "%02x", $0) }.joined()
            }.joined(separator: " ")
        }
    }

    /// 车机发来授权校验：`0x103E0`（已激活的车机每次连接都发，我们回「不支持」它就静默跳过）或
    /// `0x103B0`（没有授权文件的车机才发，我们回「不支持」之后它拆会话）。每种一条会话记一次；
    /// `0x103B0` 另记下时刻，会话随后被车机断掉时据此归因（见 `markFailed(carClosedAChannel:)`）。
    private func noteLicenseCheck(_ command: UInt32) {
        let now = clock?.now().nanos
        let first = lifecycle.withLock { () -> Bool in
            if command == EasyConnCommand.C2P.checkCarUuid { carUuidCheckAt = now }
            return licenseChecksNoted.insert(command).inserted
        }
        guard first else { return }
        notes?.note(
            "easyconn.license.check",
            [
                "command": "0x" + String(command, radix: 16),
                "kind": command == EasyConnCommand.C2P.checkCarUuid ? "carUuid" : "serial",
            ])
    }

    /// 「忽略激活」开着、对车机那句 `0x103B0` 回了空的「收到」：记一笔（哪条命令、这条会话里第几次）。
    /// 配合是否随后出现 `easyconn.car.notActivated` 可判断车机是否拆链。车机校验载荷一个字节都不读、不记。
    private func noteActivationIgnored() {
        let nth = lifecycle.withLock { () -> Int in
            activationChecksIgnored += 1
            return activationChecksIgnored
        }
        notes?.note(
            "easyconn.license.ignored",
            [
                "command": "0x" + String(EasyConnCommand.C2P.checkCarUuid, radix: 16),
                "answer": "empty", "nth": "\(nth)",
            ])
    }

    private let audioSender: AudioSender
    private let audioOutput = StateBroadcast<SinkAudioOutput>(initial: .idle)
    public var audioOutputChanges: AsyncStream<SinkAudioOutput> { audioOutput.subscribe() }

    /// 先不往车机送声音（用户关了「传声音」）。已经声明过的话发 AudioStop，
    /// 让车机停掉播放器（实测：播放器停了，声音焦点它并不放）。直到 `resumeAudio()`。
    public func pauseAudio() async {
        await audioSender.pause()
    }

    /// 告知新会话当前声音归车机别的音源所有（重连 / 继承被占态）：音乐先不出，播报/语音照发且车机还回焦点可恢复。
    public func displaceAudio() async {
        await audioSender.displace()
    }

    /// 重新在车机上出声（车机把声音让给了收音机之类之后，或 `pauseAudio()` 之后）。下一包声音之前重新声明，
    /// 车机会把声音焦点拿回来；画面不受影响。别的时候什么都不做。
    public func resumeAudio() async {
        await audioSender.resume()
    }

    /// 车机掉线（媒体通道流结束）→ 标记失败并结束输入流；仅在非主动 teardown 时生效。
    ///
    /// - Parameter carClosedAChannel: 这次是不是因为哪条连接读到头了（车机把它关了），而不是我们自己等到了
    ///   时限。是的话，它要是刚发过授权校验 `0x103B0`（`notActivatedWindow` 以内），那就是它的投屏应用
    ///   没有激活、因此拆了会话——它是几条连接一起关的，我们先发现哪一条不一定，所以哪一条都算。原因和
    ///   「失败」在同一步里定下来：等在 `closed()` 上的人醒来时读得到，那一笔记录也已经在了。
    ///   我们对那条校验回的是「不支持」——替车机的授权机制编一个「通过」的事不做。
    /// - Parameter channel: 是哪条口读到头（被关了、出了错）才判的失败；到点判活判的没有这一项。记进
    ///   `easyconn.lastheard` 的 `ended=`：几条口一起没了的时候（Wi‑Fi 掉了），看得出最先报出来的是哪一条。
    ///   已经判过失败之后才到头的那几条也从这里过，记在 `readsEnded` 里。
    private func markFailed(carClosedAChannel: Bool = false, ended channel: String? = nil) {
        let now = clock?.now().nanos
        let failing = lifecycle.withLock { () -> Failing? in
            if let channel, !tornDown { readsEnded.insert(channel) }
            return failLocked(carClosedAChannel: carClosedAChannel, ended: channel, at: now)
        }
        guard let failing else { return }
        finishFailing(failing)
    }

    /// 车机要求手机停止投屏、我们应答之后：记一笔，这条会话到此为止。等在 `closed()` 上的人醒来时
    /// `terminalFailure` 已经是 `ReceiverAskedToStop`（`stopRequested` 在应答之前就记下了）。会话已经因为别的
    /// 判过失败、或者已经在收尾的，只记这一笔。
    ///
    /// 走的是判失败的那条路（撤定时器、放监听口、叫醒等着的人），可这不是掉线：收尾时四条连接当场关、声音照常
    /// 告诉车机停，不留着晚点关（见 `teardown`）。
    ///
    /// - Parameter answered: 那一句应答写没写出去。没写出去（连接正好断了）的记 `answered=-`，便于事后确认
    ///   车机是否收到回执。写没写出去都照「车机要求停的」收场。
    private func carAskedToStop(answered: Bool) {
        notes?.note("easyconn.stop.requested", ["answered": answered ? "0x106f1" : "-"])
        markFailed()
    }

    /// 判失败时在锁里定下来、要带出锁外去办的东西。
    private struct Failing {
        /// 车机是因为投屏应用没有激活拆的会话（见 `markFailed`）。
        let refused: Bool
        let timers: [any CancelToken]
        let listeners: [any TransportListener]
        /// 判失败的那一刻，四条口各自最后一次收到车机的东西是多少毫秒以前（没收到过的是 `-`）；还没开始
        /// 判活（握手没走完）的会话没有。
        let lastHeard: [DiagnosticNote.Field]?
    }

    /// 把会话判成失败。拿着 `lifecycle` 调；已经判过、或者已经收尾了，返回 nil。
    /// 调用方出了锁要接着调 `finishFailing`。
    ///
    /// - Parameter now: 此刻（会话的时钟），核对「车机刚发过授权校验」用；不关心这件事的给 nil。
    private func failLocked(carClosedAChannel: Bool, ended channel: String? = nil, at now: Int64?) -> Failing?
    {
        guard !tornDown, !failed else { return nil }
        failed = true
        var refused = false
        if carClosedAChannel, let now, let asked = carUuidCheckAt,
            now - asked <= EasyConnReverseSink.notActivatedWindow.nanos
        {
            rejection = .receiverNotActivated
            refused = true
        }
        defer {
            livenessTimer = nil
            mirrorTimer = nil
        }
        var lastHeard: [DiagnosticNote.Field]?
        if let watch, let at = now ?? clock?.now().nanos {
            lastHeard = ChannelWatch.Channel.allCases.map { channel in
                DiagnosticNote.Field(
                    "\(channel.name)Ms",
                    watch.lastInbound(channel).map { "\(max(at - $0, 0) / 1_000_000)" } ?? "-")
            }
            if let channel { lastHeard?.append(DiagnosticNote.Field("ended", channel)) }
        }
        // 监听口不从这里清掉：收尾时还要再关一遍、等它们确实放掉（见 `teardown`）。
        return Failing(
            refused: refused, timers: [livenessTimer, mirrorTimer].compactMap { $0 },
            listeners: mirrorListeners, lastHeard: lastHeard)
    }

    /// 判失败之后出了锁要办的：撤定时器、放掉监听口、叫醒等着的人。
    private func finishFailing(_ failing: Failing) {
        Interleaving.at(.failureJudged)
        if failing.refused { notes?.note("easyconn.car.notActivated") }
        // 会话是怎么没的，看这一笔分得出几种：四条口差不多同时没了动静（车机下电、Wi‑Fi 没了）、只有一条
        // 早就不动了（那条口卡住）、都刚收到过（车机自己关的）。
        if let lastHeard = failing.lastHeard {
            notes?.record(DiagnosticNote(topic: "easyconn.lastheard", fields: lastHeard))
        }
        failing.timers.forEach { $0.cancel() }
        // 这条会话不会再接车机连回来的口了：监听马上放掉，不等上层来收尾——下一次连接要在同样的端口上再听。
        if !failing.listeners.isEmpty {
            let listeners = failing.listeners
            Task { for listener in listeners { await listener.close() } }
        }
        inputContinuation.finish()
        failureContinuation.yield()
        failureContinuation.finish()
        closedSignal.fire()
    }

    /// 会话判失败（通道断了、判活超时）时返回，编排器据此马上重连，不必等下一帧发不出去。
    public func closed() async {
        _ = await closedSignal.wait()
    }

    /// 等到会话判失败，返回 true。会话正常收尾、或等待的任务被取消，返回 false。只给握手那一处用。
    func waitUntilFailed() async -> Bool {
        for await _ in failures { return true }
        return false
    }

    public func send(_ frame: MediaFrame) async throws {
        // 车机已掉线：抛错让 SessionCoordinator 走重连，而不是把帧默默丢进死队列。
        if lifecycle.withLock({ failed }) { throw TransportError.closed }
        switch frame {
        case .video(let video):
            // Wi-Fi AppMirror(10710) 线上格式走 [4 字节小端长度][裸 Annex-B AU]，**不是** Fubs264
            // （Fubs264 仅用于有线 QuickTime 路径）。规整成去 AUD/SEI 的 AU，关键帧另外保证参数集打头
            // （见 `EasyConnMirrorVideo.prepare`）；长度前缀由 MediaChannel 的 pullFrame 加。参数集先记下——车机不在投屏页面时来的也记。
            let prepared = EasyConnMirrorVideo.prepare(
                annexB: video.annexB, keyframe: video.keyframe, remembered: parameterSetMemory.parameterSets)
            if prepared.parameterSets != nil { parameterSetMemory.parameterSets = prepared.parameterSets }
            noteStream(prepared)
            // 只有参数集、没有画面的单元不发：参数集已经记下，之后每个关键帧前面都会补上。源把它标成了
            // 关键帧，照着办的话——它会放开「等关键帧」的几道闸（后面的增量帧跟着过去，车机解不了）、顶掉
            // 留着重连时补发的那个真关键帧、清队时被当成可以接上的起点。真手机上这种单元流中途也有（个数是
            // 记录里读到的：74 条流里 72 条不带画面的单元数为 `2 × 关键帧数 − 1`，开流一份、之后每多一个关键帧
            // 多两份）。单独发给车机也没有用处：车机的解码器只在关键帧那里用得上参数集。
            guard !prepared.parameterSetsOnly else { return }
            // 车机不在投屏页面（或者正在等它说在不在）：画面不发，也不排队——它回来时从新的关键帧开始。
            guard lifecycle.withLock({ mirrorPhase == .showing }) else { return }
            Interleaving.at(.videoAllowed)
            // 整理不成车机要的样子的关键帧照发（和以前一样），但车机不会认：记一笔，黑屏时看得出原因。
            if let problem = prepared.problem { keyframeUnusable(problem) }
            let frame = prepared.frame
            guard !frame.isEmpty else { return }
            let format = negotiated  // 只取一次（计算属性带锁），别在热路径上反复取
            // 单帧上限：不超过协商宽高对应的未压缩单帧上限（3 × 宽 × 高 / 2），超限帧接收端会出错，
            // 因此直接丢弃不发，且后续增量帧也不发（少了这一帧，后面的解不出来），
            // 直到下一个关键帧；同时向源要一个。正常的压缩帧远小于这个数，撞上的只会是异常数据。
            let limit = Self.frameByteLimit(width: format.width, height: format.height)
            guard frame.count <= limit else {
                negotiationLock.withLock { negotiation?.awaitingKeyframe = true }
                notes?.note("easyconn.video.oversized", ["bytes": "\(frame.count)", "limit": "\(limit)"])
                inputContinuation.yield(.keyframeRequest)
                return
            }
            // 尺寸对不上的画面一帧都不发（见 `admitVideo`）。
            guard let admitted = admitVideo(frame, keyframe: video.keyframe) else { return }
            Interleaving.at(.videoAdmitted)
            // R-C：缓存关键帧（连同它被放行时的协商尺寸）供重连立即重发。
            if video.keyframe {
                keyframeCache?.store(
                    frame, width: admitted.width, height: admitted.height, at: clock?.now().nanos ?? 0)
                if prepared.problem == nil { negotiationLock.withLock { unusableKeyframeNoted = nil } }
            }
            // 入队即交给 MediaChannel 按信用主动推（可领先车机一帧），清队时它回调要关键帧。
            await media.enqueue(frame, keyframe: video.keyframe, formatEpoch: admitted.epoch)
        case .audio(let audio):
            // 音频走业务通道，但交给独立的保序/实时发送器入队即返回：不让音频的网络写
            // 阻塞发帧循环里的视频（见 AudioSender）。首帧前它会发 AudioStart。
            await audioSender.enqueue(audio)
        case .meta(let meta):
            guard let biz = bizTransport else { return }
            switch meta.kind {
            case .nowPlaying(let info):
                // 正在播放 → 业务通道 musicInfo(0x202B0)，有封面再发 0x20450。
                try await biz.send(
                    EasyConnFraming.business(EasyConnMusic.infoCommand, EasyConnMusic.encodeInfo(info)))
                if let format = info.coverFormat, let data = info.coverData {
                    try await biz.send(
                        EasyConnFraming.business(
                            EasyConnMusic.coverCommand,
                            EasyConnMusic.encodeCover(format: format, data: data)))
                }
            case .navigation(let info):
                // 导航 HUD → 业务通道 appHud(0x20110)，把转向指示推到车机仪表。
                try await biz.send(
                    EasyConnFraming.business(EasyConnNavHud.hudCommand, EasyConnNavHud.encode(info)))
            case .formatChanged, .orientation, .teardown:
                break
            }
        }
    }

    // MARK: - 控制面下行（手机→车，业务通道；报文格式定义在各 EasyConn* 协议类型中）

    /// 蓝牙电话动作（来/去电状态推车机电话 UI）：`0x20080`。
    public func sendPhoneCall(_ info: EasyConnPhoneCall.CallInfo) async throws {
        guard let biz = bizTransport else { return }
        try await biz.send(
            EasyConnFraming.business(EasyConnPhoneCall.command, EasyConnPhoneCall.encode(info)))
    }

    /// 语音识别文本（推车机语音 UI）：`0x202E0`。
    public func sendVRText(_ info: EasyConnVRText.Info) async throws {
        guard let biz = bizTransport else { return }
        try await biz.send(EasyConnFraming.business(EasyConnVRText.command, EasyConnVRText.encode(info)))
    }

    /// 文字输入开始：`0x202C0`，把文本框描述推车机弹输入法。
    public func sendInputStart(_ info: EasyConnInput.FieldInfo) async throws {
        guard let biz = bizTransport else { return }
        try await biz.send(
            EasyConnFraming.business(EasyConnInput.startCommand, EasyConnInput.encodeStart(info)))
    }

    /// 文字输入当前文本：`0x20300`（裸 UTF-8）。
    public func sendInputText(_ text: String) async throws {
        guard let biz = bizTransport else { return }
        try await biz.send(
            EasyConnFraming.business(EasyConnInput.textCommand, EasyConnInput.encodeText(text)))
    }

    /// 文字输入选区：`0x70000030`（JSON {start,stop}）。
    public func sendInputSelection(start: Int, stop: Int) async throws {
        guard let biz = bizTransport else { return }
        try await biz.send(
            EasyConnFraming.business(
                EasyConnInput.selectionCommand, EasyConnInput.encodeSelection(start: start, stop: stop)))
    }

    /// 取消文字输入：`0x202D0`（无 body）。
    public func cancelInput() async throws {
        guard let biz = bizTransport else { return }
        try await biz.send(EasyConnFraming.business(EasyConnInput.cancelCommand))
    }

    /// 请求车机开始录车载麦克风（Siri/通话语音回传）：`0x200F0`（JSON config）。
    /// 车端随后用 `0x10060` 把裸 PCM 回传，经 `carMicAudio` 流取用。
    public func requestCarMic(_ config: EasyConnMicUplink.StartConfig) async throws {
        guard let biz = bizTransport else { return }
        let pending = lifecycle.withLock { () -> (packets: Int, stopRetries: Int, capped: Bool)? in
            micConfigStorage = config
            let summary =
                unrequestedMicrophone.packets > unrequestedMicrophone.reportedPackets
                ? (
                    unrequestedMicrophone.packets, unrequestedMicrophone.stopRetries,
                    unrequestedMicrophone.capped
                ) : nil
            unrequestedMicrophone = UnrequestedMicrophone()
            return summary
        }
        if let pending {
            noteUnrequestedMicrophone(
                packets: pending.packets, stopRetries: pending.stopRetries, capped: pending.capped)
        }
        try await biz.send(
            EasyConnFraming.business(
                EasyConnMicUplink.startCommand, EasyConnMicUplink.encodeStartConfig(config)))
    }

    /// 请求车机停止录车麦：`0x20100`（无 body）。
    public func stopCarMic() async throws {
        guard let biz = bizTransport else { return }
        let nowNanos = clock?.now().nanos ?? 0
        lifecycle.withLock {
            micConfigStorage = nil
            unrequestedMicrophone.stoppedAtNanos = nowNanos
            unrequestedMicrophone.stopRetries = 0
            unrequestedMicrophone.lastStopRetryNanos = nil
        }
        try await biz.send(EasyConnFraming.business(EasyConnMicUplink.stopCommand))
    }

    /// 车机整帧给得出的采样率（真接收端实测：这三档一包正好 30 毫秒）。24 kHz 它一包要攒 100 多毫秒，所以
    /// 上层要 24 kHz 时让它录 48 kHz、这边抽一半。
    ///
    /// 32 kHz 车机没有量过；手机打电话时可以要它（我们对手机声明的电话那一类里有 PCM 32 kHz）。让车机录
    /// 16 kHz、这边翻一倍：送上去的是 32 kHz，频宽还是 16 kHz 录音的（8 kHz 以下），打电话够用。
    static func carMicrophoneRate(for sampleRate: Int) -> Int? {
        switch sampleRate {
        case 48_000, 16_000, 8_000: return sampleRate
        case 24_000: return 48_000
        case 32_000: return 16_000
        default: return nil
        }
    }

    /// 请车机录它的麦克风：返回的流里是这个采样率的单声道 16 位小端 PCM，一包多长随车机（30 毫秒上下）。
    /// 录不了这个采样率、会话已经没了、请求发不出去：nil。
    ///
    /// 流不攒：上层没取走的最多留 `microphoneBacklog` 包，再来就丢最旧的。会话收尾、或者再开一次、
    /// 或者 `stopMicrophone()`，这条流就结束。车机的每一包照旧都回执，上层取不取都回。
    ///
    /// **车机在握手里明说它没有麦克风（`supportMic` 是假）的不请**：不发 `0x200F0`，记一笔
    /// `easyconn.mic state=unsupported`，返回 nil。
    /// 未声明（nil）时照旧请求；测试需强制走录音路径时传入 `asksForMicrophoneEvenIfTheCarSaysNone`。
    public func startMicrophone(sampleRate: Int) async -> AsyncStream<Data>? {
        let carSupportMic = carInfo?.supportMic
        if carSupportMic == false, !asksForMicrophoneEvenIfTheCarSaysNone {
            notes?.note("easyconn.mic", ["state": "unsupported", "rate": "\(sampleRate)"])
            return nil
        }
        guard let carRate = Self.carMicrophoneRate(for: sampleRate), bizTransport != nil else {
            notes?.note("easyconn.mic", ["state": "unavailable", "rate": "\(sampleRate)"])
            return nil
        }
        let (stream, continuation) = AsyncStream<Data>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.microphoneBacklog))
        let startedAt = clock?.now().nanos ?? 0
        // 「会话还在」、「记下这一次在录」和「领发令的号」在同一把锁里：收尾在这之后才来的话，一定看得到这
        // 一次、把流结束掉；两次开录谁先记下，谁的命令就先发。
        let (installed, micID, previous, firstNumber, pendingUnrequested) = lifecycle.withLock {
            () -> (Bool, Int, Microphone?, Int, (packets: Int, stopRetries: Int, capped: Bool)?) in
            guard !tornDown, !failed else { return (false, 0, nil, 0, nil) }
            let previous = microphone
            nextMicrophoneID += 1
            let id = nextMicrophoneID
            microphone = Microphone(
                id: id, sampleRate: sampleRate, carSampleRate: carRate, startedAtNanos: startedAt,
                continuation: continuation, shaper: MicrophoneShaper(from: carRate, to: sampleRate))
            let summary =
                unrequestedMicrophone.packets > unrequestedMicrophone.reportedPackets
                ? (
                    unrequestedMicrophone.packets, unrequestedMicrophone.stopRetries,
                    unrequestedMicrophone.capped
                ) : nil
            unrequestedMicrophone = UnrequestedMicrophone()
            let number = nextMicrophoneCommand
            nextMicrophoneCommand += previous == nil ? 1 : 2
            return (true, id, previous, number, summary)
        }
        if let pendingUnrequested {
            noteUnrequestedMicrophone(
                packets: pendingUnrequested.packets, stopRetries: pendingUnrequested.stopRetries,
                capped: pendingUnrequested.capped)
        }
        guard installed else {
            continuation.finish()
            notes?.note("easyconn.mic", ["state": "unavailable", "rate": "\(sampleRate)"])
            return nil
        }
        // 上一次还在录的：那条流到此为止，记它那一笔。车机须先停下释放旧录音器再按新格式重开，
        // 否则会继续沿用原来的录音器与采样率。
        var number = firstNumber
        if let previous {
            previous.firstPacketTimer?.cancel()
            noteMicrophoneStopped(previous, why: "replaced")
            microphoneCommands.yield((number, .stop))
            number += 1
        }
        microphoneCommands.yield((number, .start(sampleRate: carRate)))
        let carMicWord: String =
            switch carSupportMic {
            case true?: "yes"
            case false?: "no"
            case nil: "unknown"
            }
        let forced = carSupportMic == false && asksForMicrophoneEvenIfTheCarSaysNone
        notes?.note(
            "easyconn.mic",
            [
                "state": "started", "rate": "\(sampleRate)", "carRate": "\(carRate)",
                "carMic": carMicWord, "forced": forced ? "1" : "0",
            ])
        // 首包超时保险：发出 0x200F0 后在时限内若未收到任何 0x10060 音频包，本端主动发 0x20100 结束本次录音请求，
        // 避免无回传时长期悬着未配对的开始录音命令。
        if let clock, let timeout = microphoneFirstPacketTimeout, timeout.nanos > 0 {
            let timer = clock.schedule(after: timeout) { [weak self] in
                self?.microphoneTimedOutWithoutAudio(id: micID)
            }
            let keepTimer = lifecycle.withLock { () -> Bool in
                guard var current = microphone, current.id == micID, current.packets == 0 else {
                    return false
                }
                current.firstPacketTimer = timer
                microphone = current
                return true
            }
            if !keepTimer { timer.cancel() }
        }
        // 请求不在这里等着发完（它在发令的队列里）：业务口正写不动的话（网断着），这个调用不能跟着卡住——
        // 上层要等它返回才接着办别的事。发不出去的话流里就一直没有东西，会话收尾时结束。
        return stream
    }

    /// 首包超时未收到车机任何麦克风数据：主动发 `0x20100` 叫停车机并结束录音流。
    private func microphoneTimedOutWithoutAudio(id: Int) {
        let nowNanos = clock?.now().nanos ?? 0
        let timedOut = lifecycle.withLock { () -> (recording: Microphone, number: Int)? in
            guard let current = microphone, current.id == id, current.packets == 0 else { return nil }
            microphone = nil
            unrequestedMicrophone.stoppedAtNanos = nowNanos
            unrequestedMicrophone.stopRetries = 0
            unrequestedMicrophone.lastStopRetryNanos = nil
            defer { nextMicrophoneCommand += 1 }
            return (current, nextMicrophoneCommand)
        }
        guard let timedOut else { return }
        timedOut.recording.firstPacketTimer?.cancel()
        microphoneCommands.yield((timedOut.number, .stop))
        noteMicrophoneStopped(timedOut.recording, why: "no_audio")
    }

    /// 请车机停录。没在录时什么都不做。
    public func stopMicrophone() async {
        // 「不在录了」和「领发令的号」同一把锁里定：排在它前面的开录一定先发。
        let nowNanos = clock?.now().nanos ?? 0
        let stopping = lifecycle.withLock { () -> (recording: Microphone, number: Int)? in
            guard let recording = microphone else { return nil }
            microphone = nil
            unrequestedMicrophone.stoppedAtNanos = nowNanos
            unrequestedMicrophone.stopRetries = 0
            unrequestedMicrophone.lastStopRetryNanos = nil
            defer { nextMicrophoneCommand += 1 }
            return (recording, nextMicrophoneCommand)
        }
        guard let stopping else { return }
        stopping.recording.firstPacketTimer?.cancel()
        // 会话已经判了失败的，这一条排进去也不会发（发令的那头查）。
        microphoneCommands.yield((stopping.number, .stop))
        noteMicrophoneStopped(stopping.recording, why: "released")
    }

    /// 发令的任务一条一条发到这里。会话没了就不发了（连接可能正留着晚点关，不能往上写）。
    private func send(_ command: MicrophoneCommand) async {
        guard !Task.isCancelled, let biz = bizTransport else { return }
        let live = lifecycle.withLock { () -> Bool in
            guard !tornDown, !failed else { return false }
            // 开录从开始写的这一刻起就算车机可能在录了：写到一半被打断的，也可能已经到了。
            if case .start = command { carMayBeRecording = true }
            return true
        }
        guard live else { return }
        switch command {
        case .start(let sampleRate):
            try? await biz.send(
                EasyConnFraming.business(
                    EasyConnMicUplink.startCommand,
                    EasyConnMicUplink.encodeStartConfig(
                        EasyConnMicUplink.StartConfig(sampleRate: sampleRate))))
        case .stop:
            let written =
                (try? await biz.send(EasyConnFraming.business(EasyConnMicUplink.stopCommand))) != nil
            if written { lifecycle.withLock { carMayBeRecording = false } }
        }
    }

    /// 一次录音结束了：它的流到此为止，记一笔来了几包、丢了几包、持续时长与原因（不记任何声音内容）。
    private func noteMicrophoneStopped(_ ended: Microphone, why: String) {
        ended.continuation.finish()
        let durationMs = max(
            0, ((clock?.now().nanos ?? ended.startedAtNanos) - ended.startedAtNanos) / 1_000_000)
        notes?.note(
            "easyconn.mic",
            [
                "state": "stopped", "why": why, "rate": "\(ended.sampleRate)",
                "packets": "\(ended.packets)", "dropped": "\(ended.dropped)", "ms": "\(durationMs)",
            ])
    }

    /// 会话收尾：发令的任务停下、等它手上那一条发完或放手（之后连接要么关、要么交出去留着，都不能再有
    /// 开录 / 停录往上写）；还在录的那一次到此为止。返回车机那头是不是可能还在录（要不要补一句停录由
    /// 调用方看连接留不留）；问过这一次就不再算。
    private func endMicrophoneForTeardown() async -> Bool {
        let (ended, pendingUnrequested) = lifecycle.withLock {
            () -> (Microphone?, (packets: Int, stopRetries: Int, capped: Bool)?) in
            let current = microphone
            microphone = nil
            let summary =
                unrequestedMicrophone.packets > unrequestedMicrophone.reportedPackets
                ? (
                    unrequestedMicrophone.packets, unrequestedMicrophone.stopRetries,
                    unrequestedMicrophone.capped
                ) : nil
            unrequestedMicrophone.reportedPackets = unrequestedMicrophone.packets
            return (current, summary)
        }
        ended?.firstPacketTimer?.cancel()
        microphoneCommands.finish()
        microphoneCommander?.cancel()
        await microphoneCommander?.value
        if let ended { noteMicrophoneStopped(ended, why: "ended") }
        if let pendingUnrequested {
            noteUnrequestedMicrophone(
                packets: pendingUnrequested.packets, stopRetries: pendingUnrequested.stopRetries,
                capped: pendingUnrequested.capped)
        }
        return lifecycle.withLock {
            defer { carMayBeRecording = false }
            return carMayBeRecording
        }
    }

    /// 没有任何一种开录在进行时车机仍送来 `0x10060` 音频包：直接丢弃不留存，按上限计数；
    /// 若先前叫停过车机且已满重试间隔，再补发停录 `0x20100`（有次数上限）。
    private func handleUnrequestedMicrophonePacket() {
        let nowNanos = clock?.now().nanos ?? 0
        let outcome = lifecycle.withLock {
            () -> (retryNumber: Int?, report: (packets: Int, stopRetries: Int, capped: Bool)?) in
            if unrequestedMicrophone.packets < Self.maxUnrequestedMicrophoneCount {
                unrequestedMicrophone.packets += 1
            } else {
                unrequestedMicrophone.capped = true
            }
            var retryNumber: Int?
            if !tornDown, !failed, let stoppedAt = unrequestedMicrophone.stoppedAtNanos,
                unrequestedMicrophone.stopRetries < Self.maxUnrequestedMicrophoneStopRetries
            {
                let anchor = unrequestedMicrophone.lastStopRetryNanos ?? stoppedAt
                if nowNanos - anchor >= Self.unrequestedMicrophoneStopRetryInterval.nanos {
                    unrequestedMicrophone.stopRetries += 1
                    unrequestedMicrophone.lastStopRetryNanos = nowNanos
                    retryNumber = nextMicrophoneCommand
                    nextMicrophoneCommand += 1
                }
            }
            let shouldReport = unrequestedMicrophone.packets == 1 || retryNumber != nil
            if shouldReport {
                unrequestedMicrophone.reportedPackets = unrequestedMicrophone.packets
                return (
                    retryNumber,
                    (
                        unrequestedMicrophone.packets, unrequestedMicrophone.stopRetries,
                        unrequestedMicrophone.capped
                    )
                )
            }
            return (retryNumber, nil)
        }
        if let retryNumber = outcome.retryNumber {
            microphoneCommands.yield((retryNumber, .stop))
        }
        if let report = outcome.report {
            noteUnrequestedMicrophone(
                packets: report.packets, stopRetries: report.stopRetries, capped: report.capped)
        }
    }

    private func noteUnrequestedMicrophone(packets: Int, stopRetries: Int, capped: Bool) {
        if capped {
            notes?.note(
                "easyconn.mic",
                [
                    "state": "unrequested",
                    "packets": "\(packets)",
                    "stopRetries": "\(stopRetries)",
                    "capped": "1",
                ])
        } else {
            notes?.note(
                "easyconn.mic",
                [
                    "state": "unrequested",
                    "packets": "\(packets)",
                    "stopRetries": "\(stopRetries)",
                ])
        }
    }

    /// 车机来了一包麦克风声音。有一次 `startMicrophone` 在录就交给它（要抽样的先抽），返回 true；没有返回 false。
    private func deliverMicrophone(_ pcm: Data) -> Bool {
        let recording = lifecycle.withLock {
            () -> (AsyncStream<Data>.Continuation, MicrophoneShaper, CancelToken?)? in
            guard var current = microphone else { return nil }
            current.packets += 1
            let timer = current.firstPacketTimer
            current.firstPacketTimer = nil
            microphone = current
            return (current.continuation, current.shaper, timer)
        }
        guard let (continuation, shaper, timer) = recording else { return false }
        timer?.cancel()
        let shaped = shaper.shape(pcm)
        guard !shaped.isEmpty else { return true }
        if case .dropped = continuation.yield(shaped) {
            // 被顶掉的算在还在录的那一次头上（这一会儿里换了一次的话，不算到新的那一次上）。
            lifecycle.withLock {
                if microphone?.shaper === shaper { microphone?.dropped += 1 }
            }
        }
        return true
    }

    /// 路口放大图 / 车道引导图（导航图形放大，推车机 HUD）：分帧发 `0x203E0`(junction) 或 `0x20440`(lane)。
    public func sendHudPicture(
        _ info: EasyConnHudPicture.PictureInfo, kind: EasyConnHudPicture.Kind = .junction
    ) async throws {
        guard let biz = bizTransport else { return }
        for packet in EasyConnHudPicture.fragment(info) {
            try await biz.send(EasyConnFraming.business(kind.command, packet))
        }
    }

    /// 天气信息（响应车机 `0x10630`）：`0x20340`，body = 裸 UTF-8 串（内容结构由车机天气组件定义）。
    public func sendWeather(_ payload: String) async throws {
        guard let biz = bizTransport else { return }
        try await biz.send(
            EasyConnFraming.business(EasyConnCommand.P2C.weatherResult, Data(payload.utf8)))
    }

    /// 语音提示文本（响应车机语音提示查询 `0x10640`）：`0x20350`，body = 裸 UTF-8 提示串。
    public func sendVRTips(_ text: String) async throws {
        guard let biz = bizTransport else { return }
        try await biz.send(
            EasyConnFraming.business(EasyConnCommand.P2C.vRTipsResult, Data(text.utf8)))
    }

    public func teardown() async {
        // 监听此刻是不是报着断：进锁之前先问好（它是外面给的闭包，不拿着锁去调）。
        let linkDown = closeLater != nil && linkIsDown()
        let state = lifecycle.withLock {
            () -> (
                timers: [any CancelToken], firstTime: Bool, listeners: [any TransportListener],
                tasks: [Task<Void, Never>], ctrl: (any Transport)?, media: (any Transport)?,
                doomed: [(transport: any Transport, control: Bool)], heldBecause: String?, alreadyHeld: Bool,
                ended: [String]
            ) in
            let firstTime = !tornDown
            tornDown = true
            defer {
                livenessTimer = nil
                mirrorTimer = nil
                mirrorListeners = []
                doomed = [:]
            }
            // 连接留不留（见下面），和「已经收尾过」在同一把锁里定下来：收尾可以重复调，后来的那几遍
            // 看到的是「已经交出去留着了」，不会再去关它们。
            let alreadyHeld = connectionsHeld
            var heldBecause: String?
            // 车机自己要求停的不留：网是通的，它正等着我们收场（见 `carAskedToStop`）。
            if firstTime, established, closeLater != nil, !stopRequested {
                heldBecause = failed ? "failed" : linkDown ? "linkDown" : nil
            }
            if heldBecause != nil { connectionsHeld = true }
            // 定了要关、还没关完的（见 `doomed`）：从这一刻起归收尾处置，按定的先后。
            return (
                [livenessTimer, mirrorTimer].compactMap { $0 }, firstTime, mirrorListeners, tasks,
                ctrlTransport, mediaTransport, doomed.sorted { $0.key < $1.key }.map(\.value), heldBecause,
                alreadyHeld, ChannelWatch.Channel.allCases.map(\.name).filter(readsEnded.contains)
            )
        }
        let firstTime = state.firstTime
        if firstTime {
            notePulls()
            noteHeard()
            noteSlices()
            noteUnhandledRepeats()
            noteInputTotals()
        }
        state.timers.forEach { $0.cancel() }
        // 留着等车机连回来的两个监听口先关：下一次连接要在同样的端口上再听。会话是先判了失败的话，
        // 那时已经有一个任务在关了；这里照样再关一遍——`close()` 关几遍都行，每一遍都等到端口确实
        // 放掉才返回——所以上层收尾一返回，就能在这两个端口上重新听。
        for listener in state.listeners { await listener.close() }
        inputContinuation.finish()
        failureContinuation.finish()
        audioOutput.finish()
        formats.finish()
        presence.finish()
        pace.finish()
        videoPressure.send(false)
        videoPressure.finish()
        await media.close()
        // 建好了的会话，是自己判了失败、或链路正报着断的时候收尾的：网多半不通，这时关连接，结束通知到不了
        // 车机。四条都交出去留着，等下一次邀请连得上了再关（见 `HeldConnections`）；这期间也不往上面写——
        // 断着的时候去写，系统会把那条连接废掉，车机就更没有机会得知了。别的时候（用户停了、趁网还在先
        // 收场、握手途中就散了）照旧：声明过声音的先发 AudioStop（停车机混音队列），然后当场关。
        // 收尾可以重复调：头一遍把连接交出去留着了，后来的几遍不去关它们，也不往上面写。一遍接一遍地调时，
        // 声音这一路头一遍就放下了，再停什么都不写；两遍同时在跑、后来的那一遍抢在前头停声音时，要靠这里的
        // 「已经留着了」拦住那一句停止。
        let heldBecause = state.heldBecause
        await audioSender.stop(tellingTheCar: heldBecause == nil && !state.alreadyHeld)
        // 车机的麦克风同理：在录的话流到此为止；好好收尾的告诉车机停录，留着晚关的不往上面写。
        if await endMicrophoneForTeardown(), heldBecause == nil, !state.alreadyHeld, let biz = bizTransport {
            try? await biz.send(EasyConnFraming.business(EasyConnMicUplink.stopCommand))
        }
        carMicContinuation.finish()
        state.tasks.forEach { $0.cancel() }
        // 定了要关、还没关完的控制口和视频口，和手上的那两条一样处置。
        let controls = [state.ctrl].compactMap { $0 } + state.doomed.filter(\.control).map(\.transport)
        let videos = [state.media].compactMap { $0 } + state.doomed.filter { !$0.control }.map(\.transport)
        if let heldBecause, let closeLater {
            // 网通了就关的照这个次序关：业务口两条在前，控制口跟着；视频口晚关（见 `HeldConnections`）。
            closeLater(
                [bizTransport, c2pTransport].compactMap { $0 } + controls, videos, heldBecause, state.ended)
        } else if !state.alreadyHeld {
            await c2pTransport?.close()
            await bizTransport?.close()
            for control in controls { await control.close() }
            for video in videos { await video.close() }
        }
        // 冷却从我们这边的连接全部关掉这一刻算。车机也可能更早就发现了（我们关第一条的时候，或者是它
        // 先断的），那样只会多等，不会少等。断开的通知在路上耽搁的时间不在这里算，靠重发邀请兜底。
        if firstTime, carHasConnected { onClosed() }
    }

    // MARK: - 通道循环

    private func runBiz(_ biz: any Transport, carAsks: Bool) async {
        let reader = ChannelReader(biz)
        // 画面的口断了只重建画面、不拆会话（见 `EasyConnLiveness.mirrorRebuildLimit`）：要车机也这样办，
        // 得在握手里声明。
        let info = phoneInfo.handshakeBody(requestsMirrorRebuild: liveness?.mirrorRebuildLimit != nil)
        while let packet = try? await reader.nextBusiness() {
            if carAsks {
                noteInbound(.c2p, periodic: packet.command == 0x7000_0000)
            } else {
                // 我们在这条连接上发的心跳的应答：车机回 0x70000001；不认得这条命令的车机回「不支持」。
                // 两种都带回包头里的序号，都说明这条连接是通的。
                let answered =
                    (packet.command == 0x7000_0001 || packet.command == 0x8000_0010)
                    && heartbeatAnswered(sequence: packet.extra)
                noteInbound(.p2c, periodic: answered)
            }
            noteInboundPacket(packet, on: carAsks ? "c2p" : "p2c")
            switch packet.command {
            case 0x10000:
                try? await biz.send(EasyConnFraming.business(0x10001, extra: packet.extra))
            case 0x20000:
                try? await biz.send(EasyConnFraming.business(0x20001, extra: packet.extra))
            case 0x10010:
                let reported = try? EasyConnClientInfo.parse(packet.body)
                carInfo = reported
                noteCar(reported)
                try? await biz.send(EasyConnFraming.business(0x10011, info, extra: packet.extra))
            case 0x7000_0000:
                // 车机侧心跳 → 回 +1。
                try? await biz.send(EasyConnFraming.business(0x7000_0001, extra: packet.extra))
            case EasyConnAudio.configCommand:
                // 车机音频配置查询（0x10020，JSON {autoChangeToBT,music,...}）→ 回 0x10021，
                // 否则车机音频初始化会连续重试。
                // 里面说的是每一类声音要不要经这条连接发给它：先读出来记一笔，行为不变（见 `noteAudioRouting`）。
                noteAudioRouting(packet.body)
                try? await biz.send(
                    EasyConnFraming.business(EasyConnAudio.configReply, extra: packet.extra))
            case EasyConnNetworkingCheck.command:
                // 车机每 2 秒问一次手机应用能不能联网。答「不能」：答「能」之后车机会拿它做什么不清楚，
                // 我们也确实没有替车机联网的功能。按格式回只是让车机不再每次记一条告警，它照样会接着问。
                try? await biz.send(
                    EasyConnFraming.business(
                        EasyConnNetworkingCheck.replyCommand,
                        EasyConnNetworkingCheck.reply(canReachNetwork: false), extra: packet.extra))
            case EasyConnCarStatus.command:
                // 车机状态通知（0x10460）。一律应答，否则车机侧记发送状态失败。其中声音焦点的变化
                // 交给音频发送器；先处理完再应答，车机收到应答时这边已经生效。
                if let change = EasyConnCarStatus.audioFocusChange(in: packet.body) {
                    await audioSender.focusChanged(change)
                }
                // 车机的投屏应用退到后台 / 回到前台。同样先处理完再应答。
                if let status = EasyConnCarStatus.runStatus(in: packet.body) {
                    await carRunStatusChanged(status)
                }
                try? await biz.send(
                    EasyConnFraming.business(EasyConnCarStatus.replyCommand, extra: packet.extra))
            case EasyConnTouch.command:
                // 旧参考工程的业务通道触控。真接收端不走这条路，没有它少不少偏移的任何证据，所以不加。
                touchDelivery.withLock { touchTally.legacyPackets += 1 }
                if let touch = EasyConnTouch.parse(packet) {
                    deliverTouch(touch, addingViewOffset: false)
                }
            case EasyConnCommand.C2P.nightMode:
                // 昼夜模式通知（JSON {night}，应答 0x10201）。
                if let object = try? JSONSerialization.jsonObject(with: packet.body),
                    let dict = object as? [String: Any],
                    let night = (dict["night"] as? NSNumber)?.boolValue
                {
                    inputContinuation.yield(.nightMode(night))
                    try? await biz.send(EasyConnFraming.business(0x10201, extra: packet.extra))
                } else {
                    noteNightModeUnreadable(bytes: packet.body.count, on: carAsks ? "c2p" : "p2c")
                    try? await biz.send(
                        EasyConnFraming.business(0x8000_0010, extra: packet.extra))
                }
            case EasyConnButton.command:
                // 实体按键（方向盘/面板）→ 统一输入事件，并按协议应答。
                if let button = try? EasyConnButton.parse(packet.body) {
                    if let event = buttonInput(button) {
                        inputContinuation.yield(event)
                    }
                    try? await biz.send(
                        EasyConnFraming.business(
                            EasyConnButton.replyCommand, extra: packet.extra))
                } else {
                    lifecycle.withLock { buttonTally.unreadable += 1 }
                    try? await biz.send(
                        EasyConnFraming.business(0x8000_0010, extra: packet.extra))
                }
            case EasyConnExtended.command:
                // 车机自定义数据（0x10600）。**不管里面是什么都回 0x10601**：车机发完同步等 0x10601，
                // 等不到约 10 秒就拆会话。我们见过的一版车机每 2 秒发一包 45 字节（16 字节头 + 29 字节时间戳，
                // 别的版本没验过）；一律回执以兼容应答序号非 0 或不带 16 字节头的载荷格式。
                // 头里包着的是实体按键时，照旧路由成输入事件；说是按键、里面却读不出来的，和直接发来的一样
                // 记进「读不出来」（原来这里一声不吭）。
                if let envelope = try? EasyConnExtended.parse(packet.body),
                    envelope.subcommand == EasyConnButton.command
                {
                    if let button = try? EasyConnButton.parse(envelope.payload) {
                        if let event = buttonInput(button) { inputContinuation.yield(event) }
                    } else {
                        lifecycle.withLock { buttonTally.unreadable += 1 }
                    }
                }
                // 那包 45 字节的「对时」数据，应答把请求体原样带回；别的回空体（见 `isTimeSync`）。
                let echoed = EasyConnExtended.isTimeSync(packet.body) ? packet.body : Data()
                try? await biz.send(
                    EasyConnFraming.business(EasyConnExtended.replyCommand, echoed, extra: packet.extra))
            case EasyConnMicUplink.audioDataCommand:
                // 车机回传车麦裸 PCM（0x10060）：新入口在录交给新入口；旧入口在录送进 carMicAudio；
                // 没有任何一种开录在进行时直接丢弃不攒流、按上限记数并按需补发停录，但 0x10061 应答照回。
                if !deliverMicrophone(packet.body) {
                    if let config = micConfig {
                        carMicContinuation.yield(
                            AudioFrame(
                                encoding: .pcm, payload: packet.body, ptsNanos: 0,
                                sampleRate: config.sampleRate,
                                channels: config.channel))
                    } else {
                        handleUnrequestedMicrophonePacket()
                    }
                }
                // 每一包都要回执：车机发完车麦数据会同步等 0x10061，等不到约 10 秒就拆会话。
                try? await biz.send(
                    EasyConnFraming.business(EasyConnMicUplink.audioDataReply, extra: packet.extra))
            case EasyConnLocationQuery.command where carAsks:
                // 车机问手机在哪：答「没有位置」，不回「不支持」（见 `EasyConnLocationQuery`）。
                noteLocationAsked(bytes: packet.body.count)
                try? await biz.send(
                    EasyConnFraming.business(
                        EasyConnLocationQuery.replyCommand, EasyConnLocationQuery.noFix, extra: packet.extra))
            case _ where carAsks && EasyConnCommand.C2P.acknowledgedUnread.contains(packet.command):
                // 只回「命令号 + 1」空体：内容不解析，也不留存（见 `acknowledgedUnread`）。
                try? await biz.send(EasyConnFraming.business(packet.command + 1, extra: packet.extra))
            case EasyConnCommand.C2P.requestAppStopService where carAsks:
                // 车机请手机停止投屏（`0x106F0`，无载荷，用户在车机上主动退出投屏或切换连接时发）：收到即停投
                // 且本台不再自动连回，避免把车机刚退出的投屏又拉回来。
                // 先记下「车机要求停的」，再应答，最后才让这条会话到此为止：应答要赶在连接关掉之前写出去；
                // 记在前头，是因为车机可能不等别的就把另外几条口关了——哪条口先读到头都还是这一种收场。
                lifecycle.withLock { stopRequested = true }
                let answered =
                    (try? await biz.send(EasyConnFraming.business(packet.command + 1, extra: packet.extra)))
                    != nil
                carAskedToStop(answered: answered)
            case EasyConnAudio.acquireBluetoothReply where !carAsks && acquiresBluetoothAudio:
                notes?.note("easyconn.bluetooth.acquire", ["state": "acked"])
            case EasyConnMicUplink.startReplyCommand where !carAsks:
                notes?.note("easyconn.mic.reply", ["cmd": "start"])
            case EasyConnMicUplink.stopReplyCommand where !carAsks:
                break
            default:
                // 没有专门处理的命令。
                // 「车机问、手机答」的那一条（C2P）上：车机发完就同步等应答，等不到 10 秒拆会话，所以
                // 一律回「不支持」（0x80000010，空体，带回包头里的序号），涵盖如 `0x70000030`（输入法选区）在内
                // 的全部非白名单请求。例外是车机发完不读应答的 4 条单向命令：回了会让车机此后读到的应答全部错位
                // （见 `EasyConnCommand.C2P.oneWay`）。
                // 「手机问、车机答」的那一条（P2C）上：到这里的是车机对我们请求的应答，不回。
                //
                // 授权校验的两条（`0x103E0` / `0x103B0`）也走这里，默认回「不支持」，**不要改成回成功**：
                // 回成功之后车机会等待后续校验结果，本端不伪造车机授权。`0x103E0` 收到「不支持」后车机静默跳过。
                if carAsks {
                    if EasyConnCommand.C2P.licenseChecks.contains(packet.command) {
                        noteLicenseCheck(packet.command)
                    } else {
                        noteUnhandled(packet.command, body: packet.body, on: "c2p")
                    }
                } else if packet.command & 0xF == 0, packet.command != 0x8000_0010 {
                    // 这条连接上车机只该发应答（请求号 + 1，或者「不支持」）；长得像请求的才值得记。
                    noteUnhandled(packet.command, body: packet.body, on: "p2c")
                }
                if carAsks, !EasyConnCommand.C2P.oneWay.contains(packet.command) {
                    // 「忽略激活」开着、而且这是没有授权文件的车发的那句校验（`0x103B0`）：回一句空的「收到」
                    // （`0x103B1 = 命令号 + 1`，零载荷，走 `acknowledgedUnread` 同一套编码），不回「不支持」。
                    // 别的命令（含已激活的车发的 `0x103E0`）照旧回「不支持」。只动我们回什么，不读那句的内容。
                    if ignoresActivation, packet.command == EasyConnCommand.C2P.checkCarUuid {
                        noteActivationIgnored()
                        try? await biz.send(
                            EasyConnFraming.business(packet.command + 1, extra: packet.extra))
                    } else {
                        try? await biz.send(
                            EasyConnFraming.business(0x8000_0010, extra: packet.extra))
                    }
                }
            }
        }
        noteSendStall(of: biz, channel: carAsks ? "c2p" : "p2c")
    }

    private func runCtrl(_ ctrl: any Transport, generation: Int, promise: FormatPromise) async {
        let reader = ChannelReader(ctrl)
        while let packet = try? await reader.nextControl() {
            noteInbound(.control, periodic: packet.command == 0x40)
            heardControl(generation: generation)
            if packet.command == 0x10 {
                guard let config = try? EasyConnCapture.parse(packet.body) else { continue }
                // 应答宏块对齐的码流尺寸：车机拿它校验 iPhone 首帧的 SPS，不等就丢掉全部帧。
                let stream = EasyConnCapture.streamSize(
                    requestedWidth: config.width, requestedHeight: config.height)
                // 车机 fps=0 表示按需拉帧（不限定帧率），此时按本端上限出帧。
                let format = NegotiatedFormat(
                    width: stream.width, height: stream.height,
                    fps: config.fps > 0 ? min(config.fps, maxFPS) : maxFPS,
                    videoCodec: .h264, hasAudio: wantsAudio)
                let view = EasyConnCapture.viewSize(
                    requestedWidth: config.width, requestedHeight: config.height,
                    streamWidth: stream.width, streamHeight: stream.height)
                let offset = EasyConnCapture.viewOffset(
                    requestedWidth: config.width, requestedHeight: config.height,
                    streamWidth: stream.width, streamHeight: stream.height)
                let touch = TouchSpace(
                    width: view.width, height: view.height, offsetX: offset.x, offsetY: offset.y)
                // 先就地落尺寸，再应答、再 resolve——保证本任务随后解析的触控用的是真实视图尺寸。
                // （外面套着触控的次序锁：码流尺寸没变时视图当场换，还按着的手指要在同一步里放开。）
                let change = touchDelivery.withLock { () -> FormatUpdate in
                    var viewSwitched = false
                    let change = negotiationLock.withLock { () -> FormatUpdate in
                        guard var current = negotiation else {
                            negotiation = Negotiation(format: format, touch: touch)
                            return FormatUpdate(first: true, previous: nil, resizedEpoch: nil)
                        }
                        // 会话中途车机又发了一次配置。
                        let previous = current.format
                        let resized = previous.width != format.width || previous.height != format.height
                        current.format = format
                        if resized {
                            // 画面尺寸变了：从现在起旧尺寸的画面一帧都不再发；屏上在新尺寸的第一帧到之前
                            // 还是旧画面，触控先照旧换算。
                            current.videoBlocked = true
                            current.pendingTouch = touch
                            current.epoch += 1
                        } else if current.pendingTouch != nil {
                            // 上一次改尺寸的新画面还没到，屏上还是更早的画面：接着等，到时换成这一次的视图。
                            current.pendingTouch = touch
                        } else {
                            // 码流尺寸没变（变的是帧率，或车机屏区差了几个像素）：视图当场换。
                            viewSwitched = current.touch != touch
                            current.touch = touch
                        }
                        negotiation = current
                        return FormatUpdate(
                            first: false, previous: previous, resizedEpoch: resized ? current.epoch : nil)
                    }
                    if viewSwitched { releaseHeldTouchesLocked() }
                    return change
                }
                Interleaving.at(.formatJudged)
                // 队里按旧尺寸编的帧在应答新尺寸之前清掉；已经过了闸、还没入队的也不再收。
                if let epoch = change.resizedEpoch {
                    await media.discardQueued(startingFormatEpoch: epoch)
                }
                Interleaving.at(.formatAnswering)
                try? await ctrl.send(
                    EasyConnFraming.control(
                        0x11,
                        EasyConnCapture.reply(config, width: stream.width, height: stream.height)))
                if let previous = change.previous, previous != format {
                    notes?.note(
                        "easyconn.format.changed",
                        [
                            "from": "\(previous.width)x\(previous.height)@\(previous.fps)",
                            "to": "\(format.width)x\(format.height)@\(format.fps)",
                        ])
                }
                if change.first || change.previous != format { formats.send(format) }
                if change.first { await promise.resolve(.success(format)) }
            } else if packet.command == 0x70 {
                noteHeaderTrailer(of: packet)
                try? await ctrl.send(EasyConnFraming.control(0x71))
            } else if packet.command == 0x40 {
                // 控制通道心跳 → 回 0x41。
                try? await ctrl.send(EasyConnFraming.control(0x41))
            } else if packet.command == EasyConnTouch.controlCommand {
                // 权威触控/按键路径：控制通道 0x20（见 EasyConnTouch）。
                controlInput(packet, generation: generation)
            } else {
                // 不认得的控制命令：记一笔并回「不支持」（`0x7f02`，空体）。车机发控制命令后同步等回包，
                // 不回会在控制口干等到超时拆会话；回了之后车机怎样没有在实车上验过（真记录里还没来过不认得的控制命令）。
                noteUnhandled(packet.command, body: packet.body, on: "control")
                try? await ctrl.send(EasyConnFraming.control(EasyConnCommand.Control.unsupported))
            }
        }
        noteSendStall(of: ctrl, channel: "control")
        await promise.resolve(.failure(ProtocolError.negotiationFailed("未收到视频配置")))
    }

    /// 一条口的读循环到头了：这条连接要是我们自己判死关掉的（在途的数据一个时限里一点都没走，见
    /// `Transport.sendStalledMillis`），记一笔——哪条口、判死时卡了多久。车机关的、我们照常关的不记。
    /// 用于在记录中区分对端突然停止接收导致的本端判死关断与常规断连。
    private func noteSendStall(of transport: any Transport, channel: String) {
        guard let stalled = transport.sendStalledMillis else { return }
        notes?.note("easyconn.send.stalled", ["channel": channel, "ms": "\(stalled)"])
    }

    /// 车机在 `0x70`、`0x72` 的包头后 4 字节里写的是手机在 `0x10011` 里报的 `token`。我们报的是 0，
    /// 读到的应当总是 0。不是 0 的话照常继续，但记一笔（一条会话只记一次）：`token` 非 0 时车机会把每帧
    /// 画面的前 4 字节和它异或，我们不做这个异或，结果会是黑屏——诊断文件里得看得出原因。
    private func noteHeaderTrailer(of packet: EasyConnFraming.Packet) {
        guard packet.extra != 0 else { return }
        let first = lifecycle.withLock { () -> Bool in
            defer { headerTrailerNoted = true }
            return !headerTrailerNoted
        }
        guard first else { return }
        notes?.note(
            "easyconn.control.trailer",
            [
                "command": "0x" + String(packet.command, radix: 16),
                "value": "0x" + String(packet.extra, radix: 16),
            ])
    }

    /// 只读 0x72 攒信用；实际发帧由 MediaChannel 在信用允许时主动推（可领先车机一帧）。
    private func runMedia(_ transport: any Transport) async {
        let reader = ChannelReader(transport)
        while let packet = try? await reader.nextControl() {
            noteInbound(.video, periodic: packet.command == 0x72)
            guard packet.command == 0x72 else {
                noteUnhandled(packet.command, body: packet.body, on: "video")
                continue
            }
            noteHeaderTrailer(of: packet)
            await media.grantCredit()
        }
        noteSendStall(of: transport, channel: "video")
    }
}
