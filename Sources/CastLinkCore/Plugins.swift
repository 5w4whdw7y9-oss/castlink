import Foundation

public struct SourceID: Hashable, Sendable {
    public let raw: String
    public init(_ raw: String) { self.raw = raw }
}
public struct SinkID: Hashable, Sendable {
    public let raw: String
    public init(_ raw: String) { self.raw = raw }
}

/// 发现到的一个接收端。
public struct DiscoveredPeer: Sendable, Equatable {
    /// 连接用的标识（各 Sink 自定；网络类 Sink 用的是可连接的端点）。对端换了地址，它会跟着变。
    public let id: String
    public let name: String
    public let sinkID: SinkID
    /// 跨地址变化保持不变的身份（如亿连车机的 huid）。界面记「上次使用」按它记；发现机制给不出时为 nil。
    public let identity: String?
    /// 这台接收端是怎么找到的。
    public enum Origin: Sendable, Equatable {
        /// 它自己宣告出来的（服务发现浏览到的），或者是配置里写定的。
        case announced
        /// 没人宣告，是对「它多半在的地址」试连出来的：只知道那个地址上有东西在等连接，还没确认是不是
        /// 本协议的接收端（连它的时候才见分晓），也没有身份。上层不能因为它出现就自动去连。
        case probed
        /// 蓝牙上听到的车机，还不知道它在网络上的地址：是一台
        /// **暂定的**接收端——拿它开投时，手机先连上车机的 Wi‑Fi，连之前再换成在网络上找到的那一台
        /// （`SessionCoordinator.run` 的 `locatePeer`）。它自己连不了，名下也什么都不记。
        case bluetooth
    }
    public let origin: Origin
    public init(
        id: String, name: String, sinkID: SinkID, identity: String? = nil, origin: Origin = .announced
    ) {
        self.id = id
        self.name = name
        self.sinkID = sinkID
        self.identity = identity
        self.origin = origin
    }
    public static func == (a: DiscoveredPeer, b: DiscoveredPeer) -> Bool {
        a.id == b.id && a.name == b.name && a.sinkID == b.sinkID && a.identity == b.identity
            && a.origin == b.origin
    }
}

/// 持续发现期间，接收端列表的变化。
public enum PeerEvent: Sendable, Equatable {
    case appeared(DiscoveredPeer)
    /// 同一个 `id` 的接收端，名字、身份或来源变了。
    case updated(DiscoveredPeer)
    case disappeared(id: String)
}

/// 内容来源插件：CarPlay 环回、调试用的测试画面 …
public protocol ProjectionSource: Sendable {
    var id: SourceID { get }
    var capabilities: SourceCapabilities { get }
    /// 启动后持续产出媒体帧。
    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame>
    /// 把车机回传的输入注入回内容源。
    func inject(_ event: InputEvent) async
    /// 接收端要的格式变了（重连后协商出了不一样的结果，或接收端在会话中途改了尺寸）。
    ///
    /// 返回 true：从返回这一刻起，源交出的帧都按新格式来，而且第一帧是关键帧；还没交出去的旧格式的帧
    /// 已经丢掉。帧流还是 `start` 给的那一条，源不重新启动。
    /// 返回 false：这个源中途换不了格式，照旧按原来的格式出帧。变的是画面尺寸或编码时，编排器会以
    /// 「协商失败」结束这次投屏（按旧尺寸出的画面接收端解不了）；只是帧率、带不带声音变了则继续。
    /// 默认实现返回 false。
    ///
    /// 所在任务被取消时要尽快返回（编排器在一条会话收尾、或者被喊停时会取消它）：已经换过去了返回
    /// true，没换成返回 false、照旧按原来的格式出。
    func reformat(to format: NegotiatedFormat) async -> Bool
    func stop() async
    /// 一帧画面都没出就结束了的话，源自己知道的原因；不知道、或者不属于那几种时为 nil。
    ///
    /// 帧流结束之后问（`stop()` 之后也可以问），答的是最近这一次 `start`。默认实现返回 nil。
    /// 包着别的源的源要转给里层，不转用到的就是默认实现。
    func endingBeforeFirstPicture() async -> ContentSourceEnding?
    /// 出过画面之后帧流自己结束了的话，是不是断掉的、为什么；正常结束（内容放完了）、不知道时为 nil。
    ///
    /// 帧流结束之后问，答的是最近这一次 `start`。默认实现返回 nil：上层就当它是正常结束。
    /// 包着别的源的源要转给里层，不转用到的就是默认实现。
    func endingAfterPicture() async -> ContentSourceInterruption?
    /// 登记一个听「源自己在忙什么」的人（见 `SourceActivity`）：有变化时叫一声，给的是变化之后的全貌。
    ///
    /// `start` 之前登记，至多登记一个，对这个源之后的每一次 `start` 都算数。在源自己的任务里同步叫，
    /// 所以登记的人别在里面等。默认实现不登记：没有这回事的源。
    /// 包着别的源的源要转给里层，不转用到的就是默认实现。
    func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void)
    /// 上层按用户的「车载界面大小」算好的显示设定（见 `SourceDisplay`）：`start` 之前调，对紧接着的那一次
    /// `start` 生效。中途换格式（`reformat`）之前也会按新的像素再给一次：换得了格式的源，换的时候用新给的；
    /// 换不了的不用理会（下一次 `start` 之前还会再给）。只有会把屏幕的物理尺寸报给对端的源（车载界面）
    /// 用得上；默认实现不理会。包着别的源的源要转给里层，不转用到的就是默认实现。
    func useDisplay(_ display: SourceDisplay)
    /// 内容源此刻要不要接收端那头的麦克风声音（车载界面：手机里的语音助手、电话要听车里的人说话）。
    ///
    /// 每调一次给一条独立的流，先给当前值，之后每变一次给一次；`nil` 是不要。`start` 返回之后才会有人来订。
    /// 默认实现给一次 `nil` 就结束：不要麦克风的源。包着别的源的源要转给里层，不转用到的就是默认实现。
    func microphoneRequests() -> AsyncStream<MicrophoneRequest?>
    /// 收一块接收端那头的麦克风声音（见 `MicrophoneAudio`：整 20 毫秒一块，采样率是它自己要的那个）。
    ///
    /// 不等、不攒：当场收下就返回，来不及送出去的由源自己丢最旧的——麦克风是实时的，攒着只会越来越晚。
    /// 默认实现不理会。包着别的源的源要转给里层，不转用到的就是默认实现。
    func deliverMicrophoneAudio(_ audio: MicrophoneAudio)
    /// 告诉内容源此刻是否没有接收端在收媒体帧（两条会话之间重连、等网络恢复时为 true，新会话建好为 false）。
    ///
    /// 源可据此跳过本机解码/转码（例如同机 CarPlay 的 AAC→PCM 音频解码），减少无宿接收期间的 CPU 与发热；
    /// 切回 false 后须立即恢复正常产出。默认实现不理会；包着别的源的源要转给里层。
    func setSinkSuspended(_ suspended: Bool) async
    /// 开投这一刻是否已明知会先触发 Wi‑Fi 重新关联（例如换网首遍或尚无成功网络记录）。
    /// 为 true 且上层先起内容源（`EarlySource`）时，上层可在首连前先 `suspendSink()`，
    /// 等换完网或源确认免换（`activity.isReconnectingWiFi` 变回 false）再放行首连，
    /// 避免在车机冷连握手中途掐断 Wi‑Fi。默认 false；包着别的源的源要转给里层。
    var holdsSinkUntilWiFiReady: Bool { get }
    /// 通知内容源接收端当前视频发送队列是否积压（true 时试验开关可短暂暂停读回环画面连接反压给手机）。
    /// 默认空实现；包着别的源的源要转给里层。
    func setVideoBackpressure(_ active: Bool) async
    /// 接收端那头的声音此刻归不归它自己别的音源（`SinkAudioOutput.displaced`：车机切到了收音机、自带的音乐）。
    ///
    /// 给 true：能告诉对端的源（车载界面）在这里把「主声音」从手机拿走，手机随之暂停、界面显示暂停；之后
    /// 用户在它的界面上按了播放，源从 `audioReclaims()` 报出来。给 false：声音不再归接收端别的音源了（自动恢复
    /// 已拿回声音、或上层要求停着）——源把主声音还给对端。同一个值连着给几次无妨。`start` 之前、对端
    /// 还没连上来时都可以调：源记着最新的，对端连上来时照它说。
    /// 默认实现不理会：没有这回事的源。包着别的源的源要转给里层。
    func setReceiverHoldsAudio(_ held: Bool) async
    /// 对端把声音要回去了（`setReceiverHoldsAudio(true)` 之后，用户在它的界面上按了播放）：每要回去一次出一个值。
    ///
    /// 每调一次给一条独立的流；`start` 返回之后才会有人来订，不听了就取消等在它上面的任务。源喊停时结束。
    /// 默认实现一个值都不出、直接结束：没有这回事的源。包着别的源的源要转给里层。
    func audioReclaims() async -> AsyncStream<Void>
}

extension ProjectionSource {
    public func reformat(to format: NegotiatedFormat) async -> Bool { false }
    public func endingBeforeFirstPicture() async -> ContentSourceEnding? { nil }
    public func endingAfterPicture() async -> ContentSourceInterruption? { nil }
    public func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {}
    public func useDisplay(_ display: SourceDisplay) {}
    public func setSinkSuspended(_ suspended: Bool) async {}
    public var holdsSinkUntilWiFiReady: Bool { false }
    public func setVideoBackpressure(_ active: Bool) async {}
    public func setReceiverHoldsAudio(_ held: Bool) async {}
    public func audioReclaims() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}

/// 上层给内容源的显示设定：对端（手机）据此决定按多大的画布画界面。
public struct SourceDisplay: Sendable, Equatable {
    /// 报给对端的屏幕物理宽度（毫米，可以带小数）。
    public var physicalWidthMM: Double
    /// 报给对端的屏幕物理高度（毫米，可以带小数）。nil 是没有单独指定：源按画面的宽高比自己折。
    public var physicalHeightMM: Double?
    /// 是否向对端请求系统侧圆角遮罩（`cornerMasks`，默认 false）。
    public var cornerMasks: Bool

    public init(physicalWidthMM: Double, physicalHeightMM: Double? = nil, cornerMasks: Bool = false) {
        self.physicalWidthMM = physicalWidthMM
        self.physicalHeightMM = physicalHeightMM
        self.cornerMasks = cornerMasks
    }
}

/// 内容源自己在忙的事，界面据此换一句话。出画面之前：车载界面的源为了让手机的系统来连，让手机重新连
/// 一次 Wi‑Fi。出过画面之后：手机断开了车载界面，源正在请它回来。
public struct SourceActivity: Sendable, Equatable {
    /// 此刻正在让手机重新连一次 Wi‑Fi：从动手到系统来连上（或者放弃）为真，几秒的事。这期间手机会短暂
    /// 断网，界面别在这时候提示用户自己去关开 Wi‑Fi。
    public var isReconnectingWiFi: Bool
    /// 浏览器模式手动开投时，配置的 Wi‑Fi 与当前网络不同（或当前无 Wi‑Fi），系统正切换至目标 Wi‑Fi。
    public var isSwitchingWiFi: Bool
    /// 这一次启动里已经那样做过了（做完了、没等来也算）。
    public var hasReconnectedWiFi: Bool
    /// 出过画面之后手机断开了车载界面，源正在请它回来：从再请的那一刻起为真（断开之后去抖的那一秒里
    /// 不算，闪一下就回来的不让界面跳），到手机连回来、或者源等到时限结束这一次为止。这期间接收端上停在
    /// 最后一帧，`phase` 照旧是「出着画面」。
    public var isRecallingPhone: Bool
    /// 手机的控制口在这一次启动里连进来过：
    /// - 手机控制口连进来的那一刻置 true；
    /// - 这一次启动之内单调锁存，控制口后来断了也不变回 false；`stop()` 或重新启动时清回 false；
    /// - 带着 Wi‑Fi 名称和密码发 `0x4301` 时，手机系统先把原来的车载网络取消标记、断开；它只在当前连着的
    ///   Wi‑Fi 就是这个名称、并且认它是车载网络时才来连本机控制口，
    ///   因此连入即说明手机此刻已在该目标 Wi‑Fi 上（刚切过去或原本就在）；除非目标 Wi‑Fi 与当前旧网恰好同名。
    public var phoneHasConnected: Bool
    /// 「请手机来连」的那一句（车载界面的 `0x4301`）在这一次启动里发出去过：头一回发出去的那一刻置 true，之后
    /// 不变回 false（重发不另算）。控制器拿它给「不带凭据、只请手机来连」的那一次试投掐表——3 秒里手机的控制口
    /// 没连进来就改走别的路（`CastController` 的 `cast.probe`）。
    public var hasAskedPhone: Bool
    /// 手机这一通里画面那一路已经建起来了，声音却一路都没开（车载界面的 `SETUP` 里没要过 100 / 101 / 102）：
    /// 手机没有把声音交给投屏，它的声音还在它原来的出口上（连着车机蓝牙就是蓝牙）。真手机声音好的时候，音乐那一路
    /// 排在画面那一路前面就要了，不等用户放歌——所以这不是「这会儿没在放东西」。手机后来开了声音流、换了一通，
    /// 变回 false。只有向手机报了投屏音频的内容源才会报 true；界面据此不写「暂无声音」。
    public var phoneWithholdsAudio: Bool

    public init(
        isReconnectingWiFi: Bool = false, isSwitchingWiFi: Bool = false, hasReconnectedWiFi: Bool = false,
        isRecallingPhone: Bool = false, phoneHasConnected: Bool = false, hasAskedPhone: Bool = false,
        phoneWithholdsAudio: Bool = false
    ) {
        self.isReconnectingWiFi = isReconnectingWiFi
        self.isSwitchingWiFi = isSwitchingWiFi
        self.hasReconnectedWiFi = hasReconnectedWiFi
        self.isRecallingPhone = isRecallingPhone
        self.phoneHasConnected = phoneHasConnected
        self.hasAskedPhone = hasAskedPhone
        self.phoneWithholdsAudio = phoneWithholdsAudio
    }

    /// 没在忙什么，也没忙过。
    public static let idle = SourceActivity()
}

/// 车机协议插件：EasyConn / CarLife / 仪表 …
public protocol ProjectionSink: Sendable {
    var id: SinkID { get }
    var capabilities: SinkCapabilities { get }
    /// 发现接收端：吐出当前已知的接收端后结束。
    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer>
    /// 持续发现：接收端上线、变化、下线都有事件。流一直开着，直到消费方停下——取消正在消费它的任务，
    /// 或不再持有这条流；底层的浏览随之停止。发现不可用时（如没有本地网络权限）流以错误结束。
    ///
    /// 默认实现把 `discover(env:)` 的每个结果报成 `appeared` 然后结束，适合对端固定的 Sink。
    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error>
    /// 连接 + 本协议各自的握手/配对/鉴权。
    ///
    /// 失败时抛 `TransportError` / `ProtocolError`；宿分得清具体卡在哪一步时（本机端口开不起来、
    /// 对端答应了却不连过来）抛 `SinkConnectError`，上层据此给用户更具体的提示。
    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession
    /// 手机的网络马上要断一下的时候（内容源让手机重新连一次 Wi‑Fi），要不要先让这条会话正常收场、
    /// 网络回来再连（`SessionCoordinator.suspendSink`）。
    ///
    /// 对端握着会话、收不到告别就不放手的接收端答 true：亿连车机没收到告别要自己等满 10 秒，这期间新的
    /// 邀请只应答、不执行。对端连的是我们开的口、断了它自己会重连的（车机浏览器的接收页），答 false——
    /// 那条闲着的连接多半挡得过那一秒，先收场反而把页面踢掉一次。默认 false。
    /// 包在宿外面的包装层要把它原样转给里层。
    var wantsGoodbyeBeforeLinkLoss: Bool { get }
    /// 一次投屏开始了。编排器每一趟（`SessionCoordinator.run`）在头一次连接之前叫一次；中途重连——同一次
    /// 投屏里再连一条会话——不叫。
    ///
    /// 给要按「这一次投屏」而不是「这一条会话」记事情的接收端分界用：浏览器接收端收场时要告诉接收页这一次
    /// 出没出过画面，中途重连过的话「出过」是上一条会话的事。同步、马上返回。默认什么都不做；包在宿外面的
    /// 包装层要把它转给里层。
    func castBegins()
}

extension ProjectionSink {
    public var wantsGoodbyeBeforeLinkLoss: Bool { false }

    public func castBegins() {}

    public func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        PeerEvents.fixed(discover(env: env))
    }
}

/// 「这一遍投屏的声音不经投屏走」时有事要办的接收端。
///
/// 设置里「投屏时传输声音」关着开的投就是这一种：内容源不向手机要声音，手机的声音照它自己的去向走（连着车机
/// 蓝牙就从车机蓝牙出，没连就手机自己响）。亿连属于这一类：开投连成、整条会话断线重建时请车机把音源切到蓝牙
/// 音乐，方向盘的切歌键才到得了手机。上层在开投那一刻知道这一遍带不带声音：不带的拿它造一份同类的接收端去连，
/// 带的原样用——所以同一遍投屏里重连几次都是一个样，投着的时候拨开关碰不到它。
public protocol AudioLeftToPhoneAware: ProjectionSink {
    /// 一个知道「这一遍的声音留给手机自己走」的同类接收端。除此之外（发现、端口、内部共享的状态）都与原来的是
    /// 同一份。
    func leavingAudioToThePhone() -> any ProjectionSink
}

/// 接收端取画面这一路的累计数：接收端每来要一次画面记一次（亿连的车机就是这样取画面的）。
///
/// 两个比值最有用：
/// - `emptyPulls / pulls`：接收端来要的时候这边没有新画面的比例。高，说明画面出得比接收端要得慢
///   （内容源帧率低、编码慢）——接收端在空转，不是网络的事。
/// - `waitNanos / pulls`：接收端每要一次平均干等多久才拿到应答。它直接加在画面延迟上。
public struct SinkPullStats: Sendable, Equatable {
    /// 接收端来要画面的次数（已经得到应答的）。
    public var pulls: Int
    /// 其中这边当时没有新画面、等到保活时限回了空应答的次数。
    public var emptyPulls: Int
    /// 从收到请求到把应答交出去，累计等了多久（纳秒）。请求到的时候应答已经提前发过了的，不计等待。
    public var waitNanos: Int64

    public init(pulls: Int = 0, emptyPulls: Int = 0, waitNanos: Int64 = 0) {
        self.pulls = pulls
        self.emptyPulls = emptyPulls
        self.waitNanos = waitNanos
    }
}

/// 一次已建立的宿会话。
public protocol SinkSession: Sendable {
    var negotiated: NegotiatedFormat { get }
    /// 把统一媒体帧按本协议打包发出去。
    ///
    /// 所在任务被取消时要尽快返回（抛不抛错都行）：编排器要中断一条会话、或者被喊停时，
    /// 会取消正在调用它的任务。写往传输的那一步本身响应取消，别在它外面再套一层不响应取消的等待。
    func send(_ frame: MediaFrame) async throws
    /// 车机侧回传的输入事件。
    var inputEvents: AsyncStream<InputEvent> { get }
    /// 会话自己判定对端已经没了（连接断开、判活超时）时返回；所在任务被取消时也返回。
    ///
    /// 编排器靠它在**没有画面可发的时候**也能马上知道掉线——否则它只在 `send` 抛错时才知道，
    /// 画面静止时车机断电，要等到下一帧画面出来才开始重连。
    /// 默认实现一直等到所在任务被取消：说不清自己死活的宿照旧靠 `send` 抛错来报。
    func closed() async
    /// 这条会话要的格式。**每读一次得到一条独立的订阅**：先给当前的格式（就是此刻的 `negotiated`），
    /// 随后接收端每在会话中途改一次给一个新值（亿连：车机在同一条控制连接上又发了一次视频配置）；
    /// 会话收尾时结束。新值出来的时候 `negotiated` 已经是它（编排器收到通知后读的是 `negotiated`：
    /// 接连改了几次，源只按最后一个重来一次）。
    /// 默认实现给出当前的 `negotiated` 就结束：中途不改格式的宿。
    var formatChanges: AsyncStream<NegotiatedFormat> { get }
    /// 接收端此刻在不在显示投屏的画面。**每读一次得到一条独立的订阅**：先给当前状态，随后每变一次给一个值，
    /// 会话收尾时结束。接收端切到别的界面（`.away`）、或正在自己恢复画面那一路（`.recovering`）期间会话
    /// 照常活着：`send` 照常调，画面帧宿自己丢掉，声音照送；编排器不重连、不算失败。
    /// 默认实现一个值都不出、直接结束（没有这回事的宿，见 `SinkPresence`）。
    /// 包在宿外面的包装层要把它原样转给里层。
    var presenceChanges: AsyncStream<SinkPresence> { get }
    /// 这条会话已经断了，而且接收端明确表示不接受这台手机时的原因（亿连：车机的投屏应用没有激活，
    /// 它查完授权就把会话拆了，`SinkConnectError.receiverNotActivated`）。重连只会得到同样的结果，
    /// 所以编排器看到它就不再重连，把它当成这次投屏结束的原因。别的时候是 nil——掉线、判活超时都不算。
    /// 接收端自己要求停下的那一种也从这里给（`ReceiverAskedToStop`，不是失败）：同样不重连。
    /// 默认实现恒为 nil。包在宿外面的包装层要把它原样转给里层。
    var terminalFailure: (any Error)? { get }
    /// 接收端取画面这一路到此刻为止的累计数（见 `SinkPullStats`）。只有「接收端来要一次、这边答一帧」
    /// 的接收端才有（亿连）；别的是 nil。读的人自己按时间段相减。
    /// 默认实现恒为 nil。包在宿外面的包装层要把它原样转给里层。
    var pullStats: SinkPullStats? { get }
    /// 给人看的实时状态里这条会话的数（见 `SinkLiveStats`）：送了多少幅、自己丢了多少、清过几次队、此刻积着
    /// 多少。**是读的不是流**：有人在看的时候上层每秒读一次，没人看就没人读——接收端不用为它起任务、不用算
    /// 「最近一秒」，给这条会话到现在的累计数就行；读它要快、不等人。会话收尾之后也要读得出最后的累计
    /// （编排器在会话没了之后读一次，并进这一次投屏的累计里）。
    /// 默认实现恒为 nil（说不出这些数的接收端）。包在宿外面的包装层要把它原样转给里层。
    var liveStats: SinkLiveStats? { get }
    /// 这台接收端自己说的有没有麦克风（亿连车机握手时报的 `supportMic`）：`true` 有、`false` 明说没有、
    /// `nil` 没说或者这种接收端谈不上。会话建好（`connect` 返回）时就要读得出，之后不变。上层把它按接收端
    /// 记下来，下一次给这一台造内容源时带上（没有麦克风的车机上，语音助手要换一条路）。
    /// 默认实现恒为 nil。包在宿外面的包装层要把它原样转给里层。
    var receiverHasMicrophone: Bool? { get }
    /// 这台接收端在握手里自己报的身份，照它在网络上宣告的那个样子（`DiscoveredPeer.identity` 的那一种：跨地址
    /// 不变）。没报、或者这种接收端谈不上为 nil。会话建好（`connect` 返回）时就要读得出，之后不变。上层拿它认
    /// 「没人宣告、试连到的那一台是哪一台」。默认实现恒为 nil。包在宿外面的包装层要把它原样转给里层。
    var receiverIdentity: String? { get }
    /// 接收端跟不跟得上内容源现在出画面的速度（见 `SinkPace`）。**每读一次得到一条独立的订阅**：先给当前的，
    /// 随后每变一次给一个值，会话收尾时结束。一条会话里最多从「跟得上」变成「跟不上」一次，不变回去；
    /// 重连出来的新会话从头算。
    /// 默认实现一个值都不出、直接结束。包在宿外面的包装层要把它原样转给里层。
    var paceChanges: AsyncStream<SinkPace> { get }
    /// 接收端视频发送队列是否处于短期积压态（供试验性回环视频背压使用）。
    /// 默认空流；包在宿外面的包装层要原样转给里层。
    var videoPressureChanges: AsyncStream<Bool> { get }
    /// 接收端那头的声音情况。**每读一次得到一条独立的订阅**：先给当前状态，随后每变一次给一个值，
    /// 会话收尾时结束。几处一起看（包装层、编排器）互不影响。
    /// 默认实现一个值都不出、直接结束（没有这回事的宿，见 `SinkAudioOutput`）。
    var audioOutputChanges: AsyncStream<SinkAudioOutput> { get }
    /// 先不往接收端送声音，直到 `resumeAudio()`。已经声明过声音的话，告诉接收端停掉（让它放掉播放器和
    /// 声音焦点），而不只是不再发数据；之后到来的声音帧丢掉。画面不受影响。用于上层要求彻底停声
    /// （如用户关掉了「传声音」）。默认实现什么都不做。
    func pauseAudio() async
    /// 告知新会话当前声音归接收端别的音源所有（例如重连、换格式重来或自动重连继承了先前的被占态）：
    /// 音乐先不出（不发 AudioStart 去抢车机正在放的收音机 / 本地音乐），但播报与语音仍按接收端策略照常发，
    /// 且接收端主动交还焦点时仍可恢复。默认实现回落到 `pauseAudio()`。
    func displaceAudio() async
    /// 重新往接收端送声音：下一包声音之前重新声明。在 `.displaced` 或 `pauseAudio()` 之后起作用，
    /// 别的时候什么都不做。接收端会把声音从它别的音源那里拿回来（会打断正在放的那一方），
    /// 所以只能由用户的明确动作触发。画面不受影响。默认实现什么都不做。
    func resumeAudio() async
    /// 拆掉会话：连接、监听口、定时器、任务全部放掉。可以重复调用。
    ///
    /// 编排器总是在一个**已经取消**的任务里调用它：发给对端的告别消息写得动就发，写不动不等
    /// （传输端口保证被取消的任务里卡住的写很快放手）；该放掉的东西照常放掉，不能因为被取消就跳过。
    ///
    /// 一种例外，只限连接本身：会话是自己判了失败、或者连通性监听正报着断的时候收尾的，宿可以把这条会话
    /// 的连接先留在自己手里、晚一点再关（那一刻网多半不通，关了对端也收不到；亿连见
    /// `EasyConnReverseSink.defaultLateCloseLimit`）。留的时间有上限（亿连 10 秒），到时不管怎样都关掉；
    /// 这期间挂着的只有那几条不读不写的连接和一个到时限的定时器。监听口、任务、别的定时器照常当场放掉，
    /// 所以返回之后马上再连同一个接收端没有妨碍。会话好好的时候收尾（用户停了、趁网还在先收场）不留，
    /// 当场全关。
    func teardown() async
    /// 开始录接收端那头的麦克风（车机的麦克风）。返回的流里是**这个采样率**的单声道、16 位、小端 PCM，
    /// 每一块多长不限（上层自己切成整块），但每一块都从采样边界开始、字节数是偶数——上层只按字节数切，
    /// 来了半个采样后面就全错位了；接收端录的是别的采样率的话由宿自己折算好再给。
    ///
    /// 没有麦克风、录不了这个采样率返回 `nil`。流自己不攒（只留最新的几包，丢了多少宿自己记）；这条会话
    /// 没了流就结束，还没返回的这一次调用也要跟着返回（`nil` 就行）——编排器等它返回了才接着重连。
    /// 已经在录时再调：先前那条流结束，按新的采样率重新开始。
    /// 默认实现返回 `nil`：没有麦克风的接收端。包着别的会话的会话要转给里层。
    func startMicrophone(sampleRate: Int) async -> AsyncStream<Data>?
    /// 停录：告诉接收端不用再送，先前给出去的流结束。没在录时什么都不做。
    ///
    /// 编排器只在内容源说「不要了」（或者换了采样率）时调它。会话收尾时**不**另调：`teardown` 自己知道
    /// 这一下该不该往接收端发停录（正常收尾发，留着连接晚关的那一种不发）。默认实现什么都不做。
    func stopMicrophone() async
}

extension SinkSession {
    public func closed() async {
        _ = await OneShotSignal().wait()
    }

    public var terminalFailure: (any Error)? { nil }
    public var pullStats: SinkPullStats? { nil }
    public var liveStats: SinkLiveStats? { nil }
    public var receiverHasMicrophone: Bool? { nil }
    public var receiverIdentity: String? { nil }

    public var formatChanges: AsyncStream<NegotiatedFormat> {
        let current = negotiated
        return AsyncStream { continuation in
            continuation.yield(current)
            continuation.finish()
        }
    }
}
