import CastLinkCore
import CastLinkPorts
import Foundation

/// 浏览器观众接入监听口：每个连上来的车机浏览器产出一个 `BrowserChannel`。
/// 真实实现 = `BrowserHTTPListener`（HTTP 发 `BrowserReceiverPage` 接收页 + 升级 WebSocket，
/// 架在 `TransportListener` 端口上）；仿真 = 内存。会话逻辑只依赖此端口。
public protocol BrowserChannelListener: Sendable {
    /// 新观众（车机浏览器）连接流；每连上一个就产出它的消息通道。
    var viewers: AsyncStream<any BrowserChannel> { get }
    func close() async
    /// 监听口自己没了（系统报错或等网超时被回收）时的原因；还开着、或调用方自己关的是 nil。
    var lost: TransportListenerLoss? { get }
}

extension BrowserChannelListener {
    public var lost: TransportListenerLoss? { nil }
}

/// 自建浏览器接收端 Sink：手机起 HTTP+WebSocket，车机浏览器回连拉流。
///
/// 价值：不依赖车机上的投屏应用和它的授权——支持 WebCodecs 或 MSE 的车载浏览器即可使用。
/// **多观众**：一手机 → 多车屏/多观众，
/// 同一路画面广播；各观众的触控合流回注内容源。
public struct BrowserReceiverSink: ProjectionSink, Sendable {
    public let id = SinkID("browser.receiver")
    public private(set) var capabilities: SinkCapabilities
    private var preferred: NegotiatedFormat
    /// 下一条会话从多大的画面起步；没指定就从 `preferred` 的尺寸起步。`preferred` 的尺寸始终是上限。
    private var startingSize: (width: Int, height: Int)?
    private let sizing: BrowserSizing
    private let makeListener: @Sendable (RuntimeEnv) async throws -> any BrowserChannelListener
    private let nowMicros: @Sendable () -> Double
    private let onViewerReport: (@Sendable (BrowserWire.ViewerReport) -> Void)?
    /// 这一次投屏出没出过画面，跨会话记着（见 `BrowserCastMemory`）。这个接收端是个值、到处被拷（包装层、
    /// 限了分辨率的那一份），所以记在一个各份共用的对象里。
    private let cast = BrowserCastMemory()
    /// 问候里报给接收页的「页面是哪一版」。平时就是发出去的那一页自己的记号；页面发现和它身上的对不上会
    /// 重新载入一次。只有要摆「App 更新过、开着的页面还是旧的」时才另给。
    public var pageVersion: String = BrowserReceiverPage.version

    /// 不另外指定时向内容源要的格式：1080p、每秒 60 帧、H.264、带声音。
    /// 帧率给的是这条路能到的上限（网页 60 帧放得动）；用户在设置里把帧率上限调低，上层会把它收紧。
    public static let defaultFormat = NegotiatedFormat(
        width: 1920, height: 1080, fps: 60, videoCodec: .h264, hasAudio: true)

    /// - Parameters:
    ///   - preferred: 画面的尺寸（跟着窗口走时是上限）、帧率、编码。
    ///   - sizing: 画面编多大：固定，还是跟着观众的窗口走（见 `BrowserSizing`）。
    ///   - onViewerReport: 观众（接收页）每隔几秒自报一次播放情况时回调。
    public init(
        preferred: NegotiatedFormat = BrowserReceiverSink.defaultFormat,
        capabilities: SinkCapabilities = SinkCapabilities(
            codecs: [.h264, .h265], maxWidth: 1920, maxHeight: 1080, maxFPS: 60,
            wantsAudio: true, sendsInput: true),
        sizing: BrowserSizing = .fixed,
        nowMicros: @escaping @Sendable () -> Double = {
            Double(DispatchTime.now().uptimeNanoseconds) / 1000
        },
        onViewerReport: (@Sendable (BrowserWire.ViewerReport) -> Void)? = nil,
        makeListener: @escaping @Sendable (RuntimeEnv) async throws -> any BrowserChannelListener
    ) {
        self.preferred = preferred
        self.capabilities = capabilities
        self.sizing = sizing
        self.nowMicros = nowMicros
        self.onViewerReport = onViewerReport
        self.makeListener = makeListener
    }

    /// 真实网络版：在 `env.fabric` 上监听 `bind:port`，讲 HTTP + WebSocket。
    /// 浏览器打开 `http://<本机 IP>:<port>/` 即可看到画面。
    /// - Parameter onListening: 监听就绪后回调实际端口（`port` 传 0 时由系统分配）。
    /// - Parameter nowMicros: 会话里算时间用的钟（微秒）：观众时钟对齐、MSE 每帧的时长、留着的那一段画面还
    ///   新不新（`BrowserJoinBacklog`）。不给就是开机以来的时间；用例给自己拨的。
    public static func http(
        port: UInt16, bind: String = "0.0.0.0",
        preferred: NegotiatedFormat = BrowserReceiverSink.defaultFormat,
        sizing: BrowserSizing = .fixed,
        configuration: BrowserHTTPListener.Configuration = BrowserHTTPListener.Configuration(),
        onListening: (@Sendable (UInt16) -> Void)? = nil,
        onViewerReport: (@Sendable (BrowserWire.ViewerReport) -> Void)? = nil,
        nowMicros: (@Sendable () -> Double)? = nil
    ) -> BrowserReceiverSink {
        let codecs: [VideoCodec] = preferred.videoCodec == .h265 ? [.h265, .h264] : [.h264, .h265]
        let capabilities = SinkCapabilities(
            codecs: codecs,
            maxWidth: max(1920, preferred.width),
            maxHeight: max(1080, preferred.height),
            maxFPS: max(60, preferred.fps),
            wantsAudio: preferred.hasAudio,
            sendsInput: true)
        let uptime: @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1000 }
        return BrowserReceiverSink(
            preferred: preferred, capabilities: capabilities, sizing: sizing, nowMicros: nowMicros ?? uptime,
            onViewerReport: onViewerReport
        ) { env in
            let transportListener = try env.fabric.listen(on: TransportEndpoint("\(bind):\(port)"))
            let listener = BrowserHTTPListener(
                listener: transportListener, clock: env.clock, configuration: configuration, notes: env.notes)
            // 监听口起来了：在哪个口、挑不挑来源。
            env.notes?.note(
                "browser.receiver.listening",
                [
                    "port": "\(listener.port)",
                    "viewerAdmission": configuration.viewerAdmission == nil ? "0" : "1",
                ])
            onListening?(listener.port)
            return listener
        }
    }

    public func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let peer = DiscoveredPeer(id: "browser-receiver", name: "浏览器车机", sinkID: id)
        return AsyncStream { continuation in
            continuation.yield(peer)
            continuation.finish()
        }
    }

    /// 一次投屏开始了：「出没出过画面」从头记。
    public func castBegins() { cast.begin() }

    public func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let listener = try await makeListener(env)
        let session = BrowserMultiViewerSession(
            listener: listener, format: preferred, startingSize: startingSize, sizing: sizing,
            clock: env.clock, nowMicros: nowMicros, onViewerReport: onViewerReport, notes: env.notes,
            pageVersion: pageVersion, cast: cast)
        session.start()
        return session
    }
}

/// 接收端跨会话记着的几样：「这一次投屏」里出没出过画面，和跟屏出流要用的三样。
///
/// **出没出过画面**：收场时接收页要知道这一次是「没能开始」还是「已停止」。会话自己只知道它这一条：编排器
/// 中途重连一次（手机离开网络又回来）就是一条新会话，新的这条还没出画面投屏就收场的话，按会话算是「没出过」
/// ——可前一条明明出过，车机屏上写「本次投屏未能开始」、App 上写「已中断」，对不上。
/// 所以记在接收端身上、跨会话：`ProjectionSink.castBegins()`（编排器每一趟开头叫一次）清掉，哪条会话出了
/// 画面就记上。没人叫过 `castBegins()` 的用法（预览工具、用例里直接连的）等于一直是同一次投屏。
///
/// **跟屏出流**（`BrowserSizing.followsLeadViewer`）：按该听的那位观众窗口屏幕像素出流，换一次尺寸即拆掉当前会话重来
/// 一趟，所以「听谁的」「上一次报了多少」「刚才那一拆是不是为了换尺寸」都得活过会话：
/// - 该听的那位是谁（页面自己起的编号）：重来之后各位重新连上的先后是乱的，不记的话换个人先到就换个尺寸，
///   两位观众的屏不一样大时会来回重来。跨投屏也留着。
/// - 上一次报出去（或者认下）的观众像素：上层把它规整成手机画得了的，可能差几个像素；新会话上观众报回同一个
///   窗口，再报一遍没有用，还会让下面那一条误认。新的一次投屏从头记。
/// - 上一次报是什么时候、上一条会话是不是为换尺寸拆的：报出去之后几秒内被收尾就是为换尺寸而拆——告别里说
///   「正在调整」而不是「已停止」，接下来那一声 `castBegins()` 也不算新的一次投屏（重来之前出过画面的话，
///   重来之后一帧没出就收场，仍然是「已停止」）。
final class BrowserCastMemory: @unchecked Sendable {
    /// 报出去之后这么久之内被收尾，算为换尺寸而拆。上层从拿到新尺寸到拆会话是马上的事；恰好这几秒里用户
    /// 点了停止的话接收页会先说「正在调整」，它自己有时限（见接收页）。
    static let resizeTeardownWindow = TimeSpan.seconds(5)
    /// 为换尺寸拆掉之后这么久之内来的 `castBegins()` 才算「重来的那一趟」。重来是马上的事；隔了这么久还没来，
    /// 那一拆多半其实是用户停的，下一声就是新的一次投屏。
    static let restartWindow = TimeSpan.seconds(30)

    private let lock = NSLock()
    private var shown = false
    private var lead: String?
    private var asked: (width: Int, height: Int)?
    private var askedAt: Instant?
    /// 上一次报出去之后还没有哪一次收尾算在它头上（一次报只解释得了一次收尾：重来的那条会话紧接着又被
    /// 收尾的话，那是真的收场）。
    private var askUnanswered = false
    private var resized: (at: Instant, clock: any TimeSource)?

    /// 一次投屏开始了。为换尺寸重来的那一趟不算。
    func begin() {
        let pending = lock.withLock { () -> (at: Instant, clock: any TimeSource)? in
            defer { resized = nil }
            return resized
        }
        // 钟在锁外面读。
        if let pending, pending.clock.now().nanos - pending.at.nanos <= Self.restartWindow.nanos { return }
        lock.withLock {
            shown = false
            asked = nil
            askedAt = nil
            askUnanswered = false
        }
    }
    /// 这一次投屏里有一条会话出画面了。
    func pictureShown() { lock.withLock { shown = true } }
    /// 这一次投屏到现在出没出过画面。
    var hasShownPicture: Bool { lock.withLock { shown } }

    /// 该听的那位（页面自己起的编号）；还没有、或者上一位没有编号时为 nil。
    var leadViewer: String? {
        get { lock.withLock { lead } }
        set { lock.withLock { lead = (newValue ?? "").isEmpty ? nil : newValue } }
    }
    /// 上一次报出去或者认下的观众像素，和上一次真报出去的时刻。
    var lastAsked: (pixels: (width: Int, height: Int)?, at: Instant?) {
        lock.withLock { (pixels: asked, at: askedAt) }
    }
    /// 这个像素和现在的画面一样大：认下，不用报。
    func acknowledge(_ pixels: (width: Int, height: Int)) { lock.withLock { asked = pixels } }
    /// 这个像素报出去了。
    func askedFor(_ pixels: (width: Int, height: Int), at now: Instant) {
        lock.withLock {
            asked = pixels
            askedAt = now
            askUnanswered = true
        }
    }
    /// 会话要收尾了（此刻是 `now`）：是不是为换尺寸而拆的（刚报出去没多久）。是的话记下来，`begin()` 要用。
    func isTornDownToResize(now: Instant?, clock: (any TimeSource)?) -> Bool {
        guard let clock, let now else { return false }
        return lock.withLock {
            guard askUnanswered, let askedAt, now.nanos - askedAt.nanos <= Self.resizeTeardownWindow.nanos
            else { return false }
            askUnanswered = false
            resized = (now, clock)
            return true
        }
    }
}

extension BrowserReceiverSink: PictureSizeAdoptable {
    /// 一个从 `width × height` 起步的同类接收端：下一条会话一开始的画面就是这个像素。不超过配置的上限、
    /// 宽高都是正的偶数时原样用；否则返回自己，等于没指定。除了起步的尺寸，其余（监听口、跨会话记着的）
    /// 都和原来的是同一份；上限不变，之后观众的屏幕更大照样报得上去。
    /// 和 `limitingResolution` 不同：那个把上限等比缩进框里，这个不改比例、不动上限。
    ///
    /// 尺寸固定的配置（`.fixed`）也返回自己：那时没有观众来纠正一个过时的像素——用户把「分辨率上限」调高
    /// 之后，会一直卡在以前记着的小尺寸上。
    public func adoptingPictureSize(width: Int, height: Int) -> any ProjectionSink {
        guard sizing != .fixed, width > 0, height > 0, width % 2 == 0, height % 2 == 0,
            width <= preferred.width, height <= preferred.height
        else { return self }
        var adopted = self
        adopted.startingSize = (width, height)
        return adopted
    }
}

extension BrowserReceiverSink: ResolutionLimitable {
    /// 网页收什么尺寸都能播，画面多大由这边定：按上限等比缩小。
    public func limitingResolution(maxWidth: Int, maxHeight: Int) -> any ProjectionSink {
        var limited = self
        limited.preferred = preferred.limitingResolution(maxWidth: maxWidth, maxHeight: maxHeight)
        limited.capabilities = capabilities.limitingResolution(maxWidth: maxWidth, maxHeight: maxHeight)
        if let start = startingSize,
            start.width > limited.preferred.width || start.height > limited.preferred.height
        {
            limited.startingSize = nil
        }
        return limited
    }
}

/// 多观众会话：每个车机浏览器一个 `BrowserReceiverSession`；`send` 广播到所有观众，
/// 各观众 `inputEvents`（触控/关键帧请求）经 `TouchArbiter` 合流成本会话的 `inputEvents` 回注内容源——
/// 同一时刻只让一个观众操作：各观众的触点编号互不相干、会撞号（比如两边的鼠标都是 1），两个屏幕同时按下时
/// 若原样合流，内容源会看到「同一根手指」在两处来回跳。
///
/// 画面编多大（`BrowserSizing.followsLargestWindow`）：每个观众在第一条消息和之后的自报里带着自己窗口的大小。
/// 取在线观众里最大的窗口定尺寸，经 `formatChanges` 报给编排器，由它让内容源按新尺寸重来；网页这头码流中途
/// 换尺寸本来就接得住。宽或高差出两成、而且稳定了一秒才改；第一次知道窗口大小时不等。
///
/// 跟屏出流（`BrowserSizing.followsLeadViewer`）：只听那一位观众的，它的窗口
/// 是多少屏幕像素就报多少。规矩见那个枚举值；跨会话记着的见 `BrowserCastMemory`。
public final class BrowserMultiViewerSession: SinkSession, @unchecked Sendable {
    private let listener: any BrowserChannelListener
    /// 配置的格式：尺寸跟着窗口走时，它是上限（起步的尺寸可以另给，见 `adoptingPictureSize`）。
    private let ceiling: NegotiatedFormat
    private let sizing: BrowserSizing
    /// 「稳定一秒才改」的那个闹钟走它；没给的话不等，直接改。
    private let clock: (any TimeSource)?
    private let formats: StateBroadcast<NegotiatedFormat>
    /// 定尺寸这件事一次做完一件（算、报出去）：两处同时来算时，后算的后报，不会报反。取消回调不拿它。
    private let sizingOrder = NSLock()
    /// 各在线观众的窗口（屏幕像素）；还没报过的不在里面。
    private var windows: [ObjectIdentifier: BrowserWire.ViewPixels] = [:]
    /// 在等它稳定下来的目标尺寸，和到点的闹钟。
    private var settling: (width: Int, height: Int, timer: (any CancelToken)?)?
    /// 已经有观众报过窗口了（第一次不等稳定，之后才等）。
    private var windowSeen = false
    /// 跟屏出流：各在线观众说「准备好了」时报的编号，和画面跟不跟它的屏幕走（`follow=0` 的不跟）。
    private var identities: [ObjectIdentifier: (viewer: String, follows: Bool)] = [:]
    /// 跟屏出流：这条会话里现在听的是谁；这条会话里听过人没有（听过之后换人要等稳）。
    private var lead: ObjectIdentifier?
    private var hadLead = false
    /// 跟屏出流：排在最前、在等它稳下来才接手的那位，和它从什么时候起排在最前。
    private var candidate: (key: ObjectIdentifier, since: Instant)?
    /// 跟屏出流：该听的那位（或者排在最前、正等着接手的那位）现在要的像素，和从什么时候起是这个数。
    private var wanted: (key: ObjectIdentifier, width: Int, height: Int, since: Instant)?
    /// 跟屏出流：到点再看一遍的闹钟（换人等稳、窗口变了等稳、离上一次报不够久）。
    private var leadTimer: (any CancelToken)?
    private var tornDown = false
    /// 底层监听口自己没了（非主动收尾）：之后发送直接报错，且通过 `closed()` 立即通知编排器重连。
    private var listenerLost = false
    private let closedSignal = OneShotSignal()
    /// 这条会话往下发过画面没有（只有参数集的不算）。收场那笔账里记的是它。
    private var sentPicture = false
    /// 这一次投屏（可能不止这一条会话）出没出过画面：收场时接收页据此说「没能开始」还是「已停止」。
    private let cast: BrowserCastMemory
    private let nowMicros: @Sendable () -> Double
    private let onViewerReport: (@Sendable (BrowserWire.ViewerReport) -> Void)?
    private let pageVersion: String
    /// 诊断记录：观众来去、页面自报的播放情况、收场时的一笔账。只在 `lock` 外面调。
    /// 记的只有固定的词和数——观众的地址、它自己起的编号、它报来的出错文字和状态栏那行字都不记。
    private let notes: (any DiagnosticNotes)?
    /// 「一个观众走了」那一笔和收场那笔账，一次记完一笔：定下「这一笔归谁记」（拿着 `lock` 定）和真记下去
    /// 之间不让另一头插进来。没有它的话，观众自己那一头定下归它记、还没记下去的时候，收场那一头已经
    /// 把账记完、`teardown` 也返回了——人走的那一笔落在账后面，读记录的人（和用例）那一刻看不到它。
    /// 先拿它、再拿 `lock`，不反过来；送画面那条路只拿 `lock`，不会被记录这件事拖住。
    private let noteOrder = NSLock()
    /// 已经从在线的里面摘掉、「走了」那一笔还没记下去的观众有几个，和等它们记完的闸（`teardown` 等）。
    /// 光有 `noteOrder` 不够：观众自己那一头摘掉之后要先去取它的账（要等），这一段里它既不在 `viewers`
    /// 里、任务句柄也摘了，`teardown` 看不到它——记完总账返回了，它那一笔才落下来。
    private var departing = 0
    private var departureGates: [Gate] = []
    /// 收场已经开始了（`teardown` 一进来就立起来，比 `tornDown` 早：中间隔着和各个观众告别）。
    /// 一个观众是「自己走的」还是「收场了才走的」，看它被摘掉那一刻这个立没立。
    private var windingDown = false
    /// 观众在这条会话里的序号（第几个来的），只为把同一个观众的几笔记录对起来。
    private var ordinals: [ObjectIdentifier: Int] = [:]
    private var reportTraces: [ObjectIdentifier: ViewerReportTrace] = [:]
    /// 各位在线观众最近一次报的窗口（屏幕像素）。和 `windows` 不是一回事：那一份只在画面跟着窗口走的时候才记、
    /// 拿来定编多大；这一份不管哪种出流方式都记，只为它走的那一笔里带上（`window=`）——车机的屏和电脑分得开。
    private var lastWindows: [ObjectIdentifier: BrowserWire.ViewPixels] = [:]
    /// 各个页面编号上一次为「刚连上」要关键帧是什么时候：同一个页面五秒之内只要一次。
    private var joinAsks = BrowserJoinAskSpacing()
    private var tally = ViewerTally()
    /// 「为谁要了关键帧」那种记录这条会话最多记这么多笔，和已经记了几笔。
    static let keyframeAsksNoted = 40
    /// 来、去、自报逐位记的观众，一条会话最多这么多位（按来的先后）。接收页是对端：一个不停掉线重连的页面
    /// （解码一直出错的车机浏览器一秒能连两三回）每回都是一位新观众，逐位记下去一分钟几百笔，会把记录里别的
    /// 东西冲掉。多出来的照样服务，只是不逐位记：收场那笔账里 `viewers=` 还是全数，另写 `unnoted=` 有几位没记。
    static let viewersNotedLimit = 40
    private var keyframeAsks = 0
    private let lock = NSLock()
    private var viewers: [ObjectIdentifier: BrowserReceiverSession] = [:]
    private var acceptTask: Task<Void, Never>?
    /// 每个在线观众的任务句柄。观众离开时一并移除——否则长会话里观众每重连一次就多留两个句柄。
    private var viewerTasks: [ObjectIdentifier: [Task<Void, Never>]] = [:]
    /// 从会话一建立就全程看着码流（哪怕还没有观众）：记住参数集，晚来的观众才起得了解。
    private var normalizer = BrowserVideoNormalizer()
    /// 最近一个关键帧和它之后的每一帧，留一小段：这段时间里连上的观众从它接上，不向内容源要关键帧。
    private var backlog = BrowserJoinBacklog()
    /// 已经走了的观众留下的实时数累计（见 `liveStats`）。
    private var departedFlow = BrowserOutbox.Flow()
    private var arbiter = TouchArbiter<ObjectIdentifier>()

    public var negotiated: NegotiatedFormat { formats.current ?? ceiling }
    /// 每读一次是一条独立的订阅：先给当前的格式，尺寸跟着窗口改一次给一个，会话拆掉时结束。
    public var formatChanges: AsyncStream<NegotiatedFormat> { formats.subscribe() }
    public let inputEvents: AsyncStream<InputEvent>
    private let inputContinuation: AsyncStream<InputEvent>.Continuation

    /// 当前在线观众数（测试/状态用）。
    public var viewerCount: Int { lock.withLock { viewers.count } }

    /// 给人看的实时数（`SinkLiveStats`）。这一种接收端可以同时有好几位观众，发没发、丢没丢是各位
    /// 各算各的，所以三个累计数是**各位合起来的**（走了的观众留下的也在内）：
    /// - `videoFramesSent`：交给网络去发的画面幅数。两位观众各收到同一幅，算两幅；晚来的观众从留着的那一段
    ///   接上时拿到的那几幅（`BrowserJoinBacklog`）也算给它；
    /// - `videoFramesDropped`：我们自己决定不给的——哪一位收不动时没放进它队列的、放进了又清掉的，和它缓过来
    ///   之后等关键帧的那一段里没给的；
    /// - `queueClears`：因为哪一位收不动，把它排着的整队清掉的次数。
    /// `backlog` 是此刻积得最多的那一位还没发出去的字节数（一位观众都没有时说不出，为 nil）；`viewers` 是此刻
    /// 几位。读它只拿几把很短的锁、不等人；会话收尾之后照样读得出最后的累计。
    public var liveStats: SinkLiveStats? {
        lock.withLock {
            var total = departedFlow
            var most: Int?
            for viewer in viewers.values {
                total.add(viewer.flow)
                most = max(most ?? 0, viewer.pendingOutboundBytes)
            }
            // 清队线：一位观众没发出去的到了拥塞门的高水位就清（`ViewerCongestionGate.highWater`）
            return SinkLiveStats(
                videoFramesSent: total.picturesSent, videoFramesDropped: total.picturesDropped,
                queueClears: total.clears, backlog: most.map { .bytes($0) },
                backlogClearsAt: .bytes(ViewerCongestionGate.highWater), viewers: viewers.count)
        }
    }

    init(
        listener: any BrowserChannelListener, format: NegotiatedFormat,
        startingSize: (width: Int, height: Int)? = nil, sizing: BrowserSizing = .fixed,
        clock: (any TimeSource)? = nil, nowMicros: @escaping @Sendable () -> Double,
        onViewerReport: (@Sendable (BrowserWire.ViewerReport) -> Void)? = nil,
        notes: (any DiagnosticNotes)? = nil, pageVersion: String = BrowserReceiverPage.version,
        cast: BrowserCastMemory = BrowserCastMemory()
    ) {
        self.notes = notes
        self.cast = cast
        self.pageVersion = pageVersion
        self.listener = listener
        self.ceiling = format
        self.sizing = sizing
        self.clock = clock
        self.formats = StateBroadcast(
            initial: startingSize.map {
                NegotiatedFormat(
                    width: $0.width, height: $0.height, fps: format.fps, videoCodec: format.videoCodec,
                    hasAudio: format.hasAudio)
            } ?? format)
        self.nowMicros = nowMicros
        self.onViewerReport = onViewerReport
        var cont: AsyncStream<InputEvent>.Continuation!
        self.inputEvents = AsyncStream { cont = $0 }
        self.inputContinuation = cont
    }

    func start() {
        let accept = Task { [weak self] in
            guard let self else { return }
            for await channel in self.listener.viewers {
                self.onViewer(channel)
            }
            self.onListenerEnded()
        }
        lock.withLock { acceptTask = accept }
    }

    /// 监听口意外失效（`listener.lost != nil`）时返回，让编排器在无帧可发时也立即得知并重连，
    /// 避免端口已死而界面仍停留在「正在投屏」。
    public func closed() async {
        _ = await closedSignal.wait()
    }

    private func onListenerEnded() {
        guard listener.lost != nil else { return }
        let shouldNotify = lock.withLock { () -> Bool in
            guard !windingDown, !tornDown, !listenerLost else { return false }
            listenerLost = true
            return true
        }
        guard shouldNotify else { return }
        closedSignal.fire()
    }

    private func onViewer(_ channel: any BrowserChannel) {
        let format = negotiated
        let videoFormat = BrowserReceiverSession.VideoFormat(
            decoder: "webcodecs",
            codec: format.videoCodec == .h265 ? "hvc1" : "h264",
            descriptionBase64: "",  // Annex-B 透传：参数集内联于关键帧，由接收页解析
            width: format.width, height: format.height, fps: format.fps, name: "CastLink")
        // 这个观众的窗口多大由它自己报；回调里要用到会话对象的身份，所以先留一个空位。
        let identity = ViewerIdentity()
        let onViewerReport = onViewerReport
        let session = BrowserReceiverSession(
            channel: channel, format: videoFormat, videoBytes: .annexB, pageVersion: pageVersion,
            nowMicros: nowMicros,
            onReport: { [weak self] report in
                if let key = identity.key { self?.noteReport(report, from: key) }
                onViewerReport?(report)
            },
            onView: { [weak self] view in
                guard let key = identity.key else { return }
                self?.viewerWindow(view, of: key)
            },
            onArrival: { [weak self] viewer, follows in
                guard let key = identity.key else { return }
                self?.viewerArrived(viewer, follows: follows, as: key)
            },
            onKeyframeAsk: { [weak self] why in
                guard let key = identity.key else { return }
                self?.noteKeyframeAsk(why, from: key)
            },
            joinBacklog: { [weak self] in self?.joinSegment() },
            onBacklogJoin: { [weak self] segment in
                guard let key = identity.key else { return }
                self?.noteBacklogJoin(segment, from: key)
            },
            joinAskGate: { [weak self] viewer in self?.takeJoinAsk(viewer) ?? true })
        let key = ObjectIdentifier(session)
        identity.key = key
        // 先登记 viewer，再起任务：否则 run 任务可能在登记前就跑完并试图移除（竞态/泄漏）。
        let admitted = lock.withLock { () -> (ordinal: Int, online: Int)? in
            // 收场已经开始了才轮到的连接不收。和各位告别的名单那时已经定了：收进来的话它得不到告别，也不在收场
            // 替大家记的那一轮里——它「来了」「走了」那两笔会落在总账后面。连接这里不另关：监听口收场时把接进来
            // 的都关掉（`BrowserHTTPListener.close`），页面随后自己重连到下一条会话。
            guard !windingDown else { return nil }
            viewers[key] = session
            tally.arrived(nowOnline: viewers.count)
            ordinals[key] = tally.arrivals
            return (tally.arrivals, viewers.count)
        }
        guard let (ordinal, online) = admitted else { return }
        if ordinal <= Self.viewersNotedLimit {
            notes?.note("browser.viewer.connected", ["viewer": "\(ordinal)", "viewers": "\(online)"])
        }
        let runTask = Task { [weak self] in
            await session.run()
            // 先摘掉它、撤掉它的窗口（和原来一样，中间不等任何东西），再去取它的账、记那一笔。
            // 摘掉的那一刻起它算「正在走」，记完那一笔才算走完：这期间收场的话，总账等它。
            let removed = self?.remove(key)
            self?.viewerWindow(nil, of: key)
            let account = await session.account
            if let removed {
                self?.viewerLeft(key, online: removed.online, ending: removed.ending, account: account)
                self?.departed()
            }
        }
        let inputTask = Task { [weak self] in
            for await event in session.inputEvents { self?.forward(event, from: key) }
        }
        let late = lock.withLock { () -> Bool in
            // run 任务可能已经结束并做完了清理（连接一上来就断）：那就不再登记，免得留下孤儿句柄。
            guard viewers[key] != nil else { return false }
            // 收场已经来过了：登记着的任务它都取消了。这一位上了名单、任务这才起来，登记上去也没人再来取消。
            guard !tornDown else { return true }
            viewerTasks[key] = [runTask, inputTask]
            return false
        }
        // 没人管的自己取消：`run` 随之走完、把它从名单上摘掉。真的监听口关的时候会把已经接进来的连接都关掉
        // （`BrowserHTTPListener.close`），那样它本来也会走完；会话自己的任务不靠那一层兜着。
        if late {
            runTask.cancel()
            inputTask.cancel()
        }
    }

    /// 一个观众的连接结束了：从在线的里面摘掉它，记成「正在走」（调用方记完它那一笔之后调 `departed()`）。
    /// 返回还在线几个，和这一刻收场开始了没有。
    private func remove(_ key: ObjectIdentifier) -> (online: Int, ending: Bool) {
        lock.withLock {
            // 它名下的实时数留下来：这条会话的累计不因为它走了往回跳。
            if let leaving = viewers[key] { departedFlow.add(leaving.flow) }
            viewers[key] = nil
            viewerTasks[key] = nil
            departing += 1
            return (viewers.count, windingDown)
        }
    }

    /// 一个「正在走」的观众走完了（它那一笔记下去了，或者已经有人替它记过）。都走完时放开等着的闸。
    private func departed() {
        let gates = lock.withLock { () -> [Gate] in
            departing -= 1
            guard departing == 0 else { return [] }
            defer { departureGates = [] }
            return departureGates
        }
        gates.forEach { $0.open() }
    }

    /// 「正在走」的观众都走完才返回；最多等 `limitNanos`（它们只剩取账和记一笔，平常是几十微秒的事——
    /// 限时是不让收场被哪一个卡住的观众拖死，到点就不等了，那一笔晚到也比收不了场强）。
    /// 调用方的任务被取消了也照等：收场多半就是在已经取消的任务里做的。
    private func departuresNoted(limitNanos: UInt64 = 250_000_000) async {
        let gate = Gate()
        let idle = lock.withLock { () -> Bool in
            if departing == 0 { return true }
            departureGates.append(gate)
            return false
        }
        if idle { return }
        let limit = Task.detached {
            try? await Task.sleep(nanoseconds: limitNanos)
            gate.open()
        }
        await gate.passed()
        limit.cancel()
    }

    /// 一次性的闸：`open()` 之后，正在等的和之后才来的都立刻通过。等的人所在的任务被取消了也照等。
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func open() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                isOpen = true
                defer { waiters = [] }
                return waiters
            }
            waiting.forEach { $0.resume() }
        }

        func passed() async {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let through = lock.withLock { () -> Bool in
                    if isOpen { return true }
                    waiters.append(waiter)
                    return false
                }
                if through { waiter.resume() }
            }
        }
    }

    /// 一个观众走了：记一笔它是怎么走的、给过它多少、它自己最后说放出了多少。
    /// - Parameter ending: 它被摘掉的那一刻收场开始了没有（不是记这一笔的时候：它自己走掉、还没来得及记，
    ///   收场就开始了的，是它自己走的）。
    private func viewerLeft(
        _ key: ObjectIdentifier, online: Int, ending: Bool, account: BrowserReceiverSession.Account
    ) {
        noteOrder.withLock {
            let leaving = lock.withLock { () -> Leaving? in
                if account.kicked { tally.kicked += 1 }
                return forget(key)
            }
            // 没有序号：收场时已经替它记过了（见 `teardown`）。
            guard let leaving else { return }
            noteLeft(leaving, online: online, ending: ending, account: account)
        }
    }

    /// 走的那个观众留在这条会话里的东西：它的序号，它最近一份自报里的帧数、解码路径（没报过是 nil），和它
    /// 最近一次报的窗口（没报过是 nil）。
    private typealias Leaving = (
        ordinal: Int, latest: ViewerReportTrace.Latest?, window: BrowserWire.ViewPixels?
    )

    /// 把一个观众的序号、自报的记账、记着的窗口摘掉（拿着 `lock` 调）。已经摘过返回 nil。
    private func forget(_ key: ObjectIdentifier) -> Leaving? {
        let latest = reportTraces.removeValue(forKey: key)?.latest
        let window = lastWindows.removeValue(forKey: key)
        return ordinals.removeValue(forKey: key).map { ($0, latest, window) }
    }

    /// 怎么走的：它收不动、被我们断开（`stalled`）；这一次投屏收场了（`ended`）；它太久没有任何动静、被监听口
    /// 关掉（`silent`，设备关了机、走出了网络的那种，见 `BrowserViewerSilence`）；别的都是它那一头关的或者
    /// 连接断了（`closed`）。
    /// `received` / `shown` 是它自己最近一份自报里的数（夹过范围），`decoder` 是那一份里走的哪条解码路径，`fit` 是
    /// 按帧到的间隔算屏上最多画得下几帧（老页面不报就没有这一项）；一份都没报过就这几项都没有。
    /// `window` 是它最近一次报的窗口大小（屏幕像素）；没报过就没有。
    /// 拿着 `noteOrder` 调。
    private func noteLeft(
        _ leaving: Leaving, online: Int, ending: Bool, account: BrowserReceiverSession.Account
    ) {
        // 来的时候没逐位记的（超过 `viewersNotedLimit` 位之后来的），走的时候也不记。
        guard leaving.ordinal <= Self.viewersNotedLimit else { return }
        let why = account.kicked ? "stalled" : ending ? "ended" : account.silent ? "silent" : "closed"
        var note = DiagnosticNote(
            "browser.viewer.left",
            [
                "viewer": "\(leaving.ordinal)", "viewers": "\(online)", "why": why,
                "ready": account.ready ? "1" : "0", "queued": "\(account.mediaQueued)",
                "heldBack": "\(account.mediaHeldBack)", "congested": "\(account.congestionEpisodes)",
            ])
        if let latest = leaving.latest {
            note.fields += [.init("received", "\(latest.received)"), .init("shown", "\(latest.shown)")]
            if let fit = latest.fit { note.fields.append(.init("fit", "\(fit)")) }
            note.fields.append(.init("decoder", latest.decoder))
        }
        // 它最近一次报的窗口，按屏幕像素（页面报的窗口 × 设备像素比，收的时候夹过范围）。一次都没报过的
        // （老页面）没有这一项。
        if let window = leaving.window {
            note.fields.append(.init("window", "\(window.width)x\(window.height)"))
        }
        // 为它定时要过关键帧、或者到点了先没要的（MSE 那一路、看得够久才有）：各几回。
        if account.periodicKeyframesAsked > 0 || account.periodicKeyframesHeld > 0 {
            note.fields += [
                .init("keyAsked", "\(account.periodicKeyframesAsked)"),
                .init("keyHeld", "\(account.periodicKeyframesHeld)"),
            ]
        }
        // 它自己开口要的关键帧（要跳到最新、离上一个关键帧又太远的时候）里应了几次。
        if account.viewerKeyframesAsked > 0 {
            note.fields.append(.init("keyWanted", "\(account.viewerKeyframesAsked)"))
        }
        // 它收不动、缓过来之后该为它要关键帧，而离上一次为它要还不到十秒、让它停着等的有几回。
        if account.congestedKeyframesHeld > 0 {
            note.fields.append(.init("keyWaited", "\(account.congestedKeyframesHeld)"))
        }
        // 它刚连上、该为它要关键帧，而同一个页面刚为这个要过（五秒之内）、让它先等着的有几回。
        if account.joinKeyframesHeld > 0 {
            note.fields.append(.init("joinWaited", "\(account.joinKeyframesHeld)"))
        }
        notes?.record(note)
    }

    /// 为哪位观众、为什么向内容源要了一个关键帧，当场记一笔（头 `keyframeAsksNoted` 笔）。内容源那头每要一次
    /// 手机就把编码器拆了重建，画面要一两秒才清楚回来：要了几次、谁要的得看得见。发没发、并没并是内容源
    /// 那头的事（车载界面：`carplay.receiver.keyframe.asked`），按时刻对。
    private func noteKeyframeAsk(_ why: String, from key: ObjectIdentifier) {
        guard let notes else { return }
        let ordinal = lock.withLock { () -> Int? in
            guard let ordinal = ordinals[key], keyframeAsks < Self.keyframeAsksNoted else { return nil }
            keyframeAsks += 1
            return ordinal
        }
        guard let ordinal else { return }
        notes.note("browser.keyframe.asked", ["viewer": "\(ordinal)", "why": why])
    }

    /// 这个页面编号现在能不能为「刚连上」向内容源要一个关键帧；能的话记下这一次（见 `BrowserJoinAskSpacing`）。
    private func takeJoinAsk(_ viewer: String) -> Bool {
        let now = nowMicros()
        return lock.withLock { joinAsks.take(viewer: viewer, nowMicros: now) }
    }

    /// 现在连上的观众能不能从留着的那一段画面接上（见 `BrowserJoinBacklog`）。
    private func joinSegment() -> BrowserJoinBacklog.Segment? {
        let now = nowMicros()
        return lock.withLock { backlog.segment(nowMicros: now) }
    }

    /// 一位观众是从留着的那一段接上的、没向内容源要关键帧，记一笔：给了它几帧、多少字节、那个关键帧是多久
    /// 以前到的。和「要了」那种记录共用一个上限。
    private func noteBacklogJoin(_ segment: BrowserJoinBacklog.Segment, from key: ObjectIdentifier) {
        guard let notes else { return }
        let ordinal = lock.withLock { () -> Int? in
            guard let ordinal = ordinals[key], keyframeAsks < Self.keyframeAsksNoted else { return nil }
            keyframeAsks += 1
            return ordinal
        }
        guard let ordinal else { return }
        notes.note(
            "browser.keyframe.reused",
            [
                "viewer": "\(ordinal)", "frames": "\(segment.frames.count)", "bytes": "\(segment.bytes)",
                "ageMs": "\(Int((segment.ageMicros / 1000).rounded()))",
            ])
    }

    /// 页面自报的播放情况。页面几秒报一份，这里只在要紧的几项变了时记一笔，每个观众最多
    /// `ViewerReportTrace.limit` 笔：报什么、报多勤都是对面说了算，不能它报一份就记一份。
    private func noteReport(_ report: BrowserWire.ViewerReport, from key: ObjectIdentifier) {
        guard let notes else { return }
        let state = ViewerReportState(report)
        let ordinal = lock.withLock { () -> Int? in
            guard let ordinal = ordinals[key], ordinal <= Self.viewersNotedLimit else { return nil }
            var trace = reportTraces[key] ?? ViewerReportTrace()
            let wanted = trace.shouldNote(state)
            // 不记的那几份也要存回去：它最近报的帧数留在里面，它走的时候要用。
            reportTraces[key] = trace
            guard wanted else { return nil }
            tally.reportsNoted += 1
            return ordinal
        }
        guard let ordinal else { return }
        notes.record(state.note(viewer: ordinal))
    }

    /// 仲裁与转发在同一把锁里做：两个观众的事件各自成序，不会在合流里交错出半截手势。
    private func forward(_ event: InputEvent, from viewer: ObjectIdentifier) {
        lock.withLock {
            guard arbiter.admit(event, from: viewer) else { return }
            inputContinuation.yield(event)
        }
    }

    public func send(_ frame: MediaFrame) async throws {
        guard !lock.withLock({ listenerLost }) else { throw TransportError.closed }
        var outgoing = frame
        // 画面在这条会话里的序号（声音没有，是 0）：从留着的那一段接上的观众凭它认出哪些帧已经给过了。
        var sequence = 0
        if case .video(let video) = frame {
            // 规范化：关键帧补齐参数集、纯参数集帧只进缓存不下发。没有观众时也要过一遍。
            // 规范化之后的每一帧都编上号、过一遍「留着的那一段」——和规范化在同一把锁里，号和帧序才对得上。
            let now = nowMicros()
            guard
                let (normalized, number) = lock.withLock({ () -> (VideoFrame, Int)? in
                    guard let normalized = normalizer.normalize(video) else { return nil }
                    sentPicture = true
                    tally.pictures += 1
                    return (normalized, backlog.push(normalized, nowMicros: now))
                })
            else { return }
            // 这一次投屏出过画面了（跨会话记着，见 `BrowserCastMemory`）。
            cast.pictureShown()
            outgoing = .video(normalized)
            sequence = number
        }
        // 每个观众的 `send` 只是把这一帧放进它自己的发送队列，不等网络：收得慢、连接半死的观众
        // 只拖累它自己，别的观众和内容源都不受影响。按调用顺序逐帧入队，帧序不变。
        for session in lock.withLock({ Array(viewers.values) }) {
            await session.send(outgoing, sequence: sequence)
        }
    }

    public func teardown() async {
        // 先告别：告诉还连着的接收页这一次投屏收场了、出没出过画面。发得出去就发，各自限时，并排做。
        let now = clock?.now()
        let (leaving, code) = lock.withLock { () -> ([BrowserReceiverSession], BrowserWire.EndCode) in
            guard !tornDown else { return ([], .stopped) }
            windingDown = true
            // 刚把新尺寸报出去就被收尾：是为换尺寸拆的，马上会重来——不说停止（见 `BrowserCastMemory`）。
            if cast.isTornDownToResize(now: now, clock: clock) { return (Array(viewers.values), .resizing) }
            return (Array(viewers.values), cast.hasShownPicture ? .stopped : .notStarted)
        }
        await withTaskGroup(of: Void.self) { group in
            for viewer in leaving { group.addTask { await viewer.farewell(code) } }
        }
        let (current, timers, closing) = lock.withLock {
            () -> ([Task<Void, Never>], [any CancelToken], ViewerTally?) in
            let all = (acceptTask.map { [$0] } ?? []) + viewerTasks.values.flatMap { $0 }
            acceptTask = nil
            viewerTasks = [:]
            // 收场的那笔账只记一次（`teardown` 可以重复调）。
            let closing = tornDown ? nil : tally
            tornDown = true
            defer {
                settling = nil
                leadTimer = nil
            }
            return (all, [settling?.timer, leadTimer].compactMap { $0 }, closing)
        }
        timers.forEach { $0.cancel() }
        current.forEach { $0.cancel() }
        await listener.close()
        closedSignal.fire()
        inputContinuation.finish()
        formats.finish()
        guard closing != nil, notes != nil else { return }
        // 收场时还连着的观众在这里各记一笔：它们自己的任务已经被取消，等它们走到记的那一步时这条会话
        // 可能已经不在了。在这里记过的（序号已经摘掉），它们那一头不会再记一遍；它们那一头抢先定下归它记的
        // （序号已经被它摘掉），这里拿到 `noteOrder` 时它那一笔已经记下去了。
        // 各人的账先取齐（要等），再一口气记：走的每人一笔，最后是收场那笔账。
        var accounts: [(key: ObjectIdentifier, account: BrowserReceiverSession.Account)] = []
        for viewer in leaving { accounts.append((ObjectIdentifier(viewer), await viewer.account)) }
        // 收场前一刻自己走掉的观众（已经摘掉、那一笔还没记）不在 `leaving` 里：等它们记完，总账才排在后面。
        await departuresNoted()
        noteOrder.withLock {
            for (index, viewer) in accounts.enumerated() {
                guard let left = lock.withLock({ forget(viewer.key) }) else { continue }
                noteLeft(left, online: accounts.count - index - 1, ending: true, account: viewer.account)
            }
            // 账在这里才读：收场开始之后才走到「记一笔」的观众，它被断开的那一次也算进去了。
            let final = lock.withLock { tally }
            var summary = DiagnosticNote(
                "browser.receiver.summary",
                [
                    "viewers": "\(final.arrivals)", "peak": "\(final.peak)",
                    "kicked": "\(final.kicked)", "pictures": "\(final.pictures)",
                    "reports": "\(final.reportsNoted)",
                    // 对接收页说的是哪一种收场（记录里的值只用小写的词：「没能开始」记成 unstarted）。
                    "farewell": code == .notStarted ? "unstarted" : code.rawValue,
                ])
            // 来过的比逐位记的多：有几位没逐位记（多半是同一个页面在不停地重连）。
            if final.arrivals > Self.viewersNotedLimit {
                summary.fields.append(.init("unnoted", "\(final.arrivals - Self.viewersNotedLimit)"))
            }
            notes?.record(summary)
        }
    }

    // MARK: 画面编多大

    /// 回调里要的观众身份：会话对象建出来之后才有。
    private final class ViewerIdentity: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: ObjectIdentifier?
        var key: ObjectIdentifier? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// 某个观众说了「准备好了」：记下它的编号、跟不跟（跟屏出流用）。同一条连接上再说一遍就照新的记。
    private func viewerArrived(_ viewer: String, follows: Bool, as key: ObjectIdentifier) {
        guard case .followsLeadViewer = sizing else { return }
        lock.withLock {
            // 已经走了的观众晚到的这一条不算。
            if viewers[key] != nil { identities[key] = (viewer, follows) }
        }
        followLead()
    }

    /// 某个观众报了窗口大小（`view` 为 nil：它走了）。重新算该编多大。
    private func viewerWindow(_ view: BrowserWire.ViewPixels?, of viewer: ObjectIdentifier) {
        // 它走的那一笔里要带上窗口多大：不管画面跟不跟窗口走都记着最近的一次。已经不在名单上的不记。
        if let view {
            lock.withLock { if viewers[viewer] != nil { lastWindows[viewer] = view } }
        }
        if case .followsLeadViewer = sizing {
            lock.withLock {
                windows[viewer] = viewers[viewer] == nil ? nil : view
                if view == nil { identities[viewer] = nil }
            }
            followLead()
            return
        }
        guard case .followsLargestWindow(let minimumChange, let settle) = sizing else { return }
        // 作废的闹钟放开锁之后再撤：它要是抢在撤之前到点，`settled` 发现等的已经不是它那个尺寸，什么都不做。
        var obsoleteTimers: [any CancelToken] = []
        sizingOrder.withLock {
            let (apply, stale, wait) = lock.withLock {
                () -> ((width: Int, height: Int)?, (any CancelToken)?, (width: Int, height: Int)?) in
                guard !tornDown else { return (nil, nil, nil) }
                // 走了的观众不再算数；晚到的自报（它已经走了）也不算。
                windows[viewer] = viewers[viewer] == nil ? nil : view
                let current = formats.current ?? ceiling
                guard
                    let target = BrowserWindowSizing.target(
                        windows: Array(windows.values), ceilingWidth: ceiling.width,
                        ceilingHeight: ceiling.height),
                    BrowserWindowSizing.differsEnough(
                        target, from: (current.width, current.height), minimumChange: minimumChange)
                else {
                    // 没有观众报过窗口，或者又回到了现在的尺寸附近：维持现状，在等的也不等了。
                    if !windows.isEmpty { windowSeen = true }
                    defer { settling = nil }
                    return (nil, settling?.timer, nil)
                }
                let first = !windowSeen
                windowSeen = true
                if let settling, settling.width == target.width, settling.height == target.height {
                    return (nil, nil, nil)  // 已经在等这个尺寸稳定下来
                }
                let stale = settling?.timer
                if first || settle.nanos <= 0 || clock == nil {
                    settling = nil
                    return (target, stale, nil)
                }
                settling = (target.width, target.height, nil)
                return (nil, stale, target)
            }
            if let stale { obsoleteTimers.append(stale) }
            if let apply { announceLocked(apply) }
            if let wait, let clock {
                let timer = clock.schedule(after: settle) { [weak self] in self?.settled(wait) }
                let obsolete = lock.withLock { () -> Bool in
                    guard let settling, settling.width == wait.width, settling.height == wait.height,
                        !tornDown
                    else { return true }
                    self.settling = (wait.width, wait.height, timer)
                    return false
                }
                if obsolete { obsoleteTimers.append(timer) }
            }
        }
        obsoleteTimers.forEach { $0.cancel() }
    }

    /// 目标尺寸稳定够久了：改。
    private func settled(_ target: (width: Int, height: Int)) {
        sizingOrder.withLock {
            let still = lock.withLock { () -> Bool in
                guard let settling, settling.width == target.width, settling.height == target.height,
                    !tornDown
                else { return false }
                self.settling = nil
                return true
            }
            if still { announceLocked(target) }
        }
    }

    /// 跟屏出流：重新看一遍该听谁的、要不要报。哪一样变了都来这里：观众说了准备好了、报了窗口、走了，
    /// 等的时间到了。看一遍是幂等的——没变化就什么都不做，所以晚到的闹钟、重复的自报都不要紧。
    private func followLead() {
        guard case .followsLeadViewer(let settle, let minimumInterval) = sizing else { return }
        // 要撤的闹钟（放开锁之后再撤）：上一回挂的那个；这一回刚挂上、会话却已经收尾了的那个。两个可能都有。
        var stale: [any CancelToken] = []
        var note: DiagnosticNote?
        sizingOrder.withLock {
            // 没有钟就没法等：能报的当场报（只有用例里直接建会话时才没有钟）。
            let now = clock?.now() ?? Instant(nanos: 0)
            let verdict = lock.withLock {
                leadVerdict(now: now, settle: settle, minimumInterval: minimumInterval)
            }
            if let old = verdict.stale { stale.append(old) }
            note = verdict.note
            if let ask = verdict.ask { announceLocked(ask) }
            guard let until = verdict.wakeAt, let clock, until > now else { return }
            let timer = clock.schedule(after: TimeSpan(nanos: until.nanos - now.nanos)) { [weak self] in
                self?.followLead()
            }
            let late = lock.withLock { () -> Bool in
                if tornDown { return true }
                leadTimer = timer
                return false
            }
            if late { stale.append(timer) }
        }
        stale.forEach { $0.cancel() }
        if let note { notes?.record(note) }
    }

    /// 跟屏出流的一位候选人：在线、跟、报过窗口的。
    private struct LeadCandidate {
        let key: ObjectIdentifier
        /// 第几个来的。
        let ordinal: Int
        /// 页面自己起的编号。
        let viewer: String
        let window: BrowserWire.ViewPixels
    }

    /// `followLead` 的判断部分，拿着 `lock` 调：该报什么（没有就是 nil）、什么时候再看一遍、要撤的旧闹钟、
    /// 要记的一笔。
    private func leadVerdict(now: Instant, settle: TimeSpan, minimumInterval: TimeSpan) -> (
        ask: (width: Int, height: Int)?, wakeAt: Instant?, stale: (any CancelToken)?, note: DiagnosticNote?
    ) {
        // 旧闹钟一律作废：要等的话下面重新挂。
        let stale = leadTimer
        leadTimer = nil
        guard !tornDown else { return (nil, nil, stale, nil) }
        // 候选：在线、跟、报过窗口的，按来的先后。
        let candidates = windows.compactMap { key, window -> LeadCandidate? in
            guard let identity = identities[key], identity.follows, let ordinal = ordinals[key] else {
                return nil
            }
            return LeadCandidate(key: key, ordinal: ordinal, viewer: identity.viewer, window: window)
        }.sorted { $0.ordinal < $1.ordinal }
        guard let first = candidates.first else {
            candidate = nil
            wanted = nil
            return (nil, nil, stale, nil)
        }
        // 听谁的：这条会话里已经在听的那位还在，就是它；上一次听的那位（跨会话记着编号）在，就是它；
        // 都不在，排在最前的接手——从来没听过谁的话当场接，否则等过 `settle`（原来那位可能马上回来）。
        var chosen = candidates.first { $0.key == lead }
        var how = "same"
        if chosen == nil, let remembered = cast.leadViewer {
            chosen = candidates.first { $0.viewer == remembered }
            how = "returned"
        }
        var takeover: Instant?
        if chosen == nil {
            if !hadLead && cast.leadViewer == nil {
                chosen = first
                how = "first"
            } else {
                if candidate?.key != first.key { candidate = (first.key, now) }
                let ready = (candidate?.since ?? now).adding(settle)
                if now >= ready {
                    chosen = first
                    how = "tookover"
                } else {
                    takeover = ready
                }
            }
        }
        // 它（或者正等着接手的那位）要多少像素、从什么时候起是这个数：等接手的这段时间也算在「稳定」里。
        let watched = chosen ?? first
        guard
            let target = BrowserWindowSizing.screenTarget(
                window: watched.window, ceilingWidth: ceiling.width, ceilingHeight: ceiling.height)
        else {
            wanted = nil
            return (nil, takeover, stale, nil)
        }
        if wanted?.key != watched.key || wanted?.width != target.width || wanted?.height != target.height {
            wanted = (watched.key, target.width, target.height, now)
        }
        guard let chosen else { return (nil, takeover, stale, nil) }
        candidate = nil
        if lead != chosen.key {
            lead = chosen.key
            hadLead = true
            cast.leadViewer = chosen.viewer
        }
        let current = formats.current ?? ceiling
        let last = cast.lastAsked
        // 同一个像素不报第二次。
        if let asked = last.pixels, asked == target { return (nil, nil, stale, nil) }
        // 和现在的画面一样大：认下，不用报。
        if target.width == current.width, target.height == current.height {
            cast.acknowledge(target)
            return (nil, nil, stale, nil)
        }
        // 这一次投屏头一次知道该听的那位的窗口：不等。之后：稳定够久、离上一次报也够久才报。
        if last.pixels != nil {
            var ready = (wanted?.since ?? now).adding(settle)
            if let at = last.at { ready = max(ready, at.adding(minimumInterval)) }
            guard now >= ready else { return (nil, ready, stale, nil) }
        }
        cast.askedFor(target, at: now)
        let note = DiagnosticNote(
            "browser.sizing.asked",
            [
                "viewer": "\(chosen.ordinal)", "pixels": "\(target.width)x\(target.height)",
                "window": "\(chosen.window.width)x\(chosen.window.height)",
                "was": "\(current.width)x\(current.height)", "first": last.pixels == nil ? "1" : "0",
                "lead": how,
            ])
        return (target, nil, stale, note)
    }

    /// 报出新的格式（尺寸换了，帧率、编码、带不带声音照旧）。调用方持 `sizingOrder`。
    private func announceLocked(_ size: (width: Int, height: Int)) {
        formats.send(
            NegotiatedFormat(
                width: size.width, height: size.height, fps: ceiling.fps, videoCodec: ceiling.videoCodec,
                hasAudio: ceiling.hasAudio))
    }

    /// 仍登记着任务句柄的观众数（测试用：应与在线观众数一致，不随重连次数增长）。
    var trackedViewerTaskCount: Int { lock.withLock { viewerTasks.count } }
    /// 记着窗口的观众有几位（测试用：走了的要摘掉，不跟着来来去去越攒越多）。
    var trackedViewerWindowCount: Int { lock.withLock { lastWindows.count } }

    /// 触控裁决里谁的账都不剩（没人握着操作权，也没有哪位观众还有被挡着没抬起的手指）。给用例看的。
    var touchArbiterIsIdle: Bool { lock.withLock { arbiter.isIdle } }
    /// 跟屏出流记着编号的观众数（测试用：走了的要摘掉，不随来去的次数增长）。
    var trackedIdentityCount: Int { lock.withLock { identities.count } }
}
