import CastLinkCore
import Foundation
import VideoFraming

/// 浏览器接收端会话编排（六边形核心：纯逻辑 over `BrowserChannel`，无具体 I/O）。
///
/// 流程：连接后发 `hello`；收到客户端 `ready`（带它选的解码路径）
/// 后才开始下发媒体，并向内容源要一个关键帧；`ping{t0}` 回 `pong{t0,s}`；`touches` 经 `TouchTracker`
/// 推导相位成 `InputEvent`。
///
/// 两条视频路径，由浏览器在 `ready.decoder` 里选：
/// - `webcodecs`：Annex-B 直传（操作码 1/2），浏览器用 WebCodecs 解。
/// - `mse`：复用成 fragmented MP4（操作码 4/5/6；H.264 = avc1，H.265 = hvc1），浏览器用 MediaSource 播。WebCodecs 只在安全上下文
///   （HTTPS/localhost）暴露，局域网 `http://IP` 打开的页面只能走这条。
///
/// 输入帧约定：**关键帧自带参数集**（`BrowserVideoNormalizer` 负责保证）。
///
/// **发送不等网络**：`send` 只把封好的消息放进这个观众自己的发送队列（`BrowserOutbox`）就返回，由单独的
/// 任务去发。观众收得慢或连接半死时，积压超过上限就停发画面、清掉还没发出的旧画面，等它消化完再从
/// 下一个关键帧接着发；长时间一点都消化不动就断开它。一个观众的问题不会冻住别的观众。
public actor BrowserReceiverSession {

    public struct VideoFormat: Sendable {
        public let decoder: String
        public let codec: String
        public let descriptionBase64: String
        public let width: Int
        public let height: Int
        public let fps: Int
        public let name: String
        public init(
            decoder: String = "webcodecs", codec: String, descriptionBase64: String,
            width: Int, height: Int, fps: Int, name: String
        ) {
            self.decoder = decoder
            self.codec = codec
            self.descriptionBase64 = descriptionBase64
            self.width = width
            self.height = height
            self.fps = fps
            self.name = name
        }
    }

    static let mseDecoder = "mse"
    static let mseTimescale: UInt32 = 90000

    private let channel: any BrowserChannel
    private let format: VideoFormat
    private let videoBytes: BrowserWire.VideoByteFormat
    private let pageVersion: String
    private let nowMicros: @Sendable () -> Double

    private var tracker = TouchTracker()
    private var clock = BrowserClockEstimator()

    /// 浏览器选择的解码路径。
    private var decoderKind = "webcodecs"
    /// 浏览器自报的能力：WebCodecs 能不能解 H.265。
    private var viewerDecodesH265 = false
    /// 全新的解码器只能从关键帧起解：`ready` 之后先丢差分帧，直到第一个关键帧。
    private var awaitingKeyframe = true
    private var packager: Fmp4StreamPackager?
    /// 上一帧 MSE 视频发出的时刻（`nowMicros`），用来算本帧声明的时长。
    private var lastMseFrameMicros: Double?
    private var framesSinceKeyframe = 0
    /// 定时的那个关键帧要过了、还没来：是在第几帧上要的（那时的 `framesSinceKeyframe`）。
    private var periodicKeyframeAskedAt: Int?
    /// 读每一帧切片头上的量化参数——定时的关键帧现在要，看不看得出来（见 `periodicKeyframeIsDue`）。
    private var quantizers = H264SliceQuantizer()
    /// 最近一帧画面的量化参数；读不出（不是 H.264、参数集没见过、片头读不下去）是 nil。
    private var latestQuantizer: Int?
    private var unsupportedNoticeSent = false
    /// WebCodecs 路径上已经告诉页面的编码（`h264` / `hvc1`）；空 = 还没告诉过。
    private var announcedCodec = ""

    static let congestionHighWater = ViewerCongestionGate.highWater
    static let congestionLowWater = ViewerCongestionGate.lowWater
    /// 排着队的**不可丢**消息（pong / format / init 段）超过这个字节数就断开。正常只有几百字节，
    /// 涨到这么大只可能是对端狂发请求却不收回应。
    static let controlBacklogLimit = 256 << 10

    private let outbox = BrowserOutbox()
    private var gate = ViewerCongestionGate()
    private var aborted = false

    public nonisolated let inputEvents: AsyncStream<InputEvent>
    private let inputContinuation: AsyncStream<InputEvent>.Continuation

    /// 对外可见的会话统计，便于测试断言。
    public private(set) var readyReceived = false
    public private(set) var pongsSent = 0
    /// 进入拥塞的次数。
    public var congestionEpisodes: Int { gate.episodes }
    /// 放进这个观众发送队列的媒体消息数（画面和声音；不等于它收到的——排着没发出去的不算少）。
    public private(set) var mediaQueued = 0
    /// 因为它收不动而没给它的媒体帧数：拥塞门判「丢」的那些，加上它缓过来之后、等关键帧的那一段里没给的画面。
    public private(set) var mediaHeldBack = 0
    /// 它缓过来了、该为它要关键帧，而离上一次为它要还不到 `congestedKeyframeMinGapMicros`、先没要的有几回。
    public private(set) var congestedKeyframesHeld = 0
    /// 它刚连上、该为它要关键帧，而同一个页面编号刚为这个要过（见 `BrowserJoinAskSpacing`）、先欠着的有几回。
    public private(set) var joinKeyframesHeld = 0
    /// MSE 那一路定时要的关键帧：要了几次。
    public private(set) var periodicKeyframesAsked = 0
    /// 到点了、因为画面已经压细了而先不要的有几回（每一组帧最多算一回）。
    public private(set) var periodicKeyframesHeld = 0
    /// 页面自己开口要的关键帧里，应了几次（一秒里再要的不应）。
    public private(set) var viewerKeyframesAsked = 0
    /// 上一次应页面要关键帧的时刻（`nowMicros`）。
    private var viewerKeyframeAnsweredMicros: Double?
    /// 页面要关键帧，最快多久应一次：对面发多少由它，一秒里只应一次——每应一次所有观众的画面都要糊一下。
    static let viewerKeyframeMinGapMicros: Double = 1_000_000
    /// 因为它收不动而替它向内容源要关键帧，同一位观众至少隔这么久才要下一次。
    ///
    /// 链路比码流慢一点的观众是一轮一轮转的：积到上限 → 清队 → 马上缓过来 → 要关键帧 → 几秒后再来一轮。内容源是
    /// 车载界面时每要一次手机就把编码器拆了重建，别的观众的画面都跟着糊一下——一位慢观众让所有人每几秒糊一次。
    /// 不到点的先不要：它停着等（别人要来的、定时的关键帧它照样接得上），到点了再替它要（`askCongestedKeyframeIfDue`）。
    static let congestedKeyframeMinGapMicros: Double = 10_000_000
    /// 上一次因为它收不动而要关键帧的时刻（`nowMicros`）。
    private var congestedKeyframeAskedMicros: Double?
    /// 它缓过来了、要从关键帧重新接上，而这个关键帧还没替它要。
    private var congestedKeyframeOwed = false
    /// 它缓过来了、还没等到关键帧：这一段里没给它的画面也算「因为它收不动而没给的」。
    private var catchingUp = false

    /// 这个观众的一笔账，走了之后记进诊断用：全是数和是非。
    public struct Account: Sendable, Equatable {
        /// 它说过「准备好了」没有（没说过就走的，一帧都不会发给它）。
        public var ready: Bool
        public var mediaQueued: Int
        public var mediaHeldBack: Int
        public var congestionEpisodes: Int
        /// 是我们把它断开的：它收不动（十秒里一条都没收完），或者只发请求不收回应。
        public var kicked: Bool
        /// 为它定时要的关键帧（MSE 那一路才有）：要了几次；到点了因为画面已经压细而先不要的有几回。
        public var periodicKeyframesAsked = 0
        public var periodicKeyframesHeld = 0
        /// 它自己开口要的关键帧里应了几次。
        public var viewerKeyframesAsked = 0
        /// 它缓过来了、该为它要关键帧而没到点、先没要的有几回。
        public var congestedKeyframesHeld = 0
        /// 它刚连上、该为它要关键帧，而同一个页面编号刚要过、先欠着的有几回。
        public var joinKeyframesHeld = 0
        /// 它太久没有任何动静、被监听口关掉的（`BrowserViewerSilence`）。
        public var silent = false
    }

    public var account: Account {
        Account(
            ready: readyReceived, mediaQueued: mediaQueued, mediaHeldBack: mediaHeldBack,
            congestionEpisodes: gate.episodes, kicked: aborted,
            periodicKeyframesAsked: periodicKeyframesAsked, periodicKeyframesHeld: periodicKeyframesHeld,
            viewerKeyframesAsked: viewerKeyframesAsked, congestedKeyframesHeld: congestedKeyframesHeld,
            joinKeyframesHeld: joinKeyframesHeld, silent: channel.wentSilent)
    }
    /// 这个观众还没真正发出去的字节数。
    public nonisolated var pendingOutboundBytes: Int { outbox.pendingBytes }
    /// 给人看的实时数里这个观众名下的三样（交给网络的画面幅数、我们没给它的幅数、清队几次），见
    /// `BrowserOutbox.Flow`。不进这个会话就读得到；它走了之后照样读得出。
    nonisolated var flow: BrowserOutbox.Flow { outbox.flow }

    /// 观众自报播放情况时回调（见 `BrowserWire.ViewerReport`）。
    private let onReport: (@Sendable (BrowserWire.ViewerReport) -> Void)?
    /// 知道了（或者又变了）这个观众的窗口有多大时回调：第一条消息里带的，和之后每份自报里的。
    private let onView: (@Sendable (BrowserWire.ViewPixels) -> Void)?
    /// 这个观众说了「准备好了」时回调（在 `onView` 之前）：它给自己起的编号，和画面多大跟不跟它的屏幕走。
    private let onArrival: (@Sendable (_ viewer: String, _ follows: Bool) -> Void)?
    /// 为这个观众向内容源要了一个关键帧时回调，带着为什么要：`join`（刚连上、或者页面换了解码器重新说准备
    /// 好了）、`congested`（它收不动、中间丢过帧，要从关键帧重新接上）、`periodic`（MSE 那一路隔一阵要一个）、
    /// `viewer`（页面自己开口要的）。
    private let onKeyframeAsk: (@Sendable (_ why: String) -> Void)?
    /// 手里留着的最近一段画面（最近一个关键帧和它之后的每一帧，见 `BrowserJoinBacklog`）现在给不给得出来。
    /// 给得出来，这个观众说「准备好了」时就从它接上，不向内容源要关键帧。
    private let joinBacklog: (@Sendable () -> BrowserJoinBacklog.Segment?)?
    /// 这个观众是从留着的那一段接上的（没向内容源要）时回调。
    private let onBacklogJoin: (@Sendable (BrowserJoinBacklog.Segment) -> Void)?
    /// 从留着的那一段接上的话，那一段最后一帧的序号：之后轮到它的现场帧里，序号不大于它的已经在那一段里
    /// 给过了，不再给一遍。
    private var replayedThrough = 0
    /// 从留着的那一段接上了几回（测试用）。
    private(set) var backlogJoins = 0
    /// 这个页面编号现在能不能为「刚连上」要一个关键帧（能的话对面当场记下这一次，见 `BrowserJoinAskSpacing`）。
    /// 没给就是随时能要。
    private let joinAskGate: (@Sendable (_ viewer: String) -> Bool)?
    /// 它说「准备好了」时报的页面编号。
    private var viewerID = ""
    /// 「刚连上」该要的那个关键帧还欠着（没到点）。每来一帧媒体、它每说一句话都来看一眼到点没有。
    private var joinKeyframeOwed = false

    public init(
        channel: any BrowserChannel,
        format: VideoFormat,
        videoBytes: BrowserWire.VideoByteFormat = .avcc(lengthSize: 4),
        pageVersion: String = BrowserReceiverPage.version,
        nowMicros: @escaping @Sendable () -> Double,
        onReport: (@Sendable (BrowserWire.ViewerReport) -> Void)? = nil,
        onView: (@Sendable (BrowserWire.ViewPixels) -> Void)? = nil,
        onArrival: (@Sendable (_ viewer: String, _ follows: Bool) -> Void)? = nil,
        onKeyframeAsk: (@Sendable (_ why: String) -> Void)? = nil
    ) {
        self.init(
            channel: channel, format: format, videoBytes: videoBytes, pageVersion: pageVersion,
            nowMicros: nowMicros, onReport: onReport, onView: onView, onArrival: onArrival,
            onKeyframeAsk: onKeyframeAsk, joinBacklog: nil, onBacklogJoin: nil)
    }

    /// 同上，多两样只有同一个接收端里的多观众会话给得出来的：留着的那一段画面，和「从它接上了」的回调。
    init(
        channel: any BrowserChannel,
        format: VideoFormat,
        videoBytes: BrowserWire.VideoByteFormat = .avcc(lengthSize: 4),
        pageVersion: String = BrowserReceiverPage.version,
        nowMicros: @escaping @Sendable () -> Double,
        onReport: (@Sendable (BrowserWire.ViewerReport) -> Void)? = nil,
        onView: (@Sendable (BrowserWire.ViewPixels) -> Void)? = nil,
        onArrival: (@Sendable (_ viewer: String, _ follows: Bool) -> Void)? = nil,
        onKeyframeAsk: (@Sendable (_ why: String) -> Void)? = nil,
        joinBacklog: (@Sendable () -> BrowserJoinBacklog.Segment?)?,
        onBacklogJoin: (@Sendable (BrowserJoinBacklog.Segment) -> Void)?,
        joinAskGate: (@Sendable (_ viewer: String) -> Bool)? = nil
    ) {
        self.joinBacklog = joinBacklog
        self.onBacklogJoin = onBacklogJoin
        self.joinAskGate = joinAskGate
        self.onArrival = onArrival
        self.onKeyframeAsk = onKeyframeAsk
        self.channel = channel
        self.format = format
        self.videoBytes = videoBytes
        self.pageVersion = pageVersion
        self.nowMicros = nowMicros
        self.onReport = onReport
        self.onView = onView
        var cont: AsyncStream<InputEvent>.Continuation!
        self.inputEvents = AsyncStream { cont = $0 }
        self.inputContinuation = cont
    }

    /// 发 hello，然后处理入站消息直到通道结束。
    public func run() async {
        // 唯一真正碰网络发送的地方：按入队顺序逐条发。
        let sender = Task.detached { [outbox, channel] in
            while let message = await outbox.next() {
                do {
                    try await channel.send(message)
                } catch {
                    // 发不出去说明连接已经坏了：关掉它，让下面的读循环随之结束。
                    outbox.close()
                    await channel.close()
                    return
                }
            }
        }
        enqueue(
            .text(BrowserWire.encodeHello(page: pageVersion, showTouches: true, audio: true, securePort: 0)))
        for await message in channel.incoming {
            handle(message)
        }
        outbox.close()
        sender.cancel()
        // 连接没了，还按着的手指得替它抬起来——否则内容源那边这根手指就一直按着。
        for event in tracker.reset() { inputContinuation.yield(event) }
        inputContinuation.finish()
    }

    /// 这一次投屏收场了：积压的画面不发了，发一条「结束」——接收页据此说「没能开始」还是「已停止」，
    /// 不再回到「正在连接手机」干等——并等它发出去。发不动的不等，最多 `limitNanos`；之后调用方关连接。
    public func farewell(_ code: BrowserWire.EndCode, limitNanos: UInt64 = 250_000_000) async {
        guard !aborted else { return }
        // 这一次投屏收场了，排着没发的画面不发了——不算「丢」。
        outbox.dropPendingMedia(counted: false)
        enqueue(.text(BrowserWire.encodeEnd(code: code)))
        // 调用方的任务多半已经被取消（收尾总是这样）：限时放在一个不受它牵连的任务里。
        let outbox = self.outbox
        let limit = Task.detached {
            try? await Task.sleep(nanoseconds: limitNanos)
            outbox.stopWaitingForIdle()
        }
        await outbox.idle()
        limit.cancel()
    }

    private func enqueue(_ message: BrowserMessage, droppable: Bool = false, picture: Bool = false) {
        // 可丢的只有媒体。
        if droppable { mediaQueued += 1 }
        outbox.enqueue(message, droppable: droppable, picture: picture)
        if !droppable, outbox.queuedControlBytes > Self.controlBacklogLimit { abortViewer() }
    }

    /// 断开这个观众。放到独立任务里做：断开本身也可能要等网络。
    private func abortViewer() {
        guard !aborted else { return }
        aborted = true
        outbox.close()
        Task { [channel] in await channel.close() }
    }

    /// 下发一帧媒体：封包后放进本观众的发送队列，**不等网络**。`ready` 之前什么都不发（还不知道对方走
    /// 哪条解码路径）；视频从第一个关键帧开始发。不支持或无法转码的帧忽略。
    ///
    /// - Parameter sequence: 这一帧画面在这条多观众会话里的序号（`BrowserJoinBacklog` 给的）；0 是没有序号
    ///   （声音、单独用这个会话的）。这个观众是从留着的那一段接上的话，那一段里已经给过的帧不再给一遍：
    ///   取那一段和「轮到它收这一帧」之间没有先后保证，这一帧可能两头都有。
    public func send(_ frame: MediaFrame, sequence: Int = 0) {
        if sequence != 0, sequence <= replayedThrough { return }
        deliver(frame)
    }

    private func deliver(_ frame: MediaFrame) {
        var picture = false
        var keyframe = false
        if case .video(let video) = frame {
            picture = true
            keyframe = video.keyframe
        }
        guard readyReceived, admitMedia(picture: picture) else { return }
        // 它缓过来之后欠着的那个关键帧：手上这一帧就是的话不用要；不是的话，到点了就要。刚连上欠着的那个同理。
        if !keyframe {
            askCongestedKeyframeIfDue()
            askJoinKeyframeIfDue()
        }
        switch frame {
        case .video(let video):
            guard canPlay(video) else { return }
            if awaitingKeyframe {
                guard video.keyframe else {
                    if catchingUp {
                        mediaHeldBack += 1
                        outbox.notePictureHeldBack()
                    }
                    return
                }
                awaitingKeyframe = false
                congestedKeyframeOwed = false
                joinKeyframeOwed = false
                catchingUp = false
            }
            if decoderKind == Self.mseDecoder {
                sendMseVideo(video)
            } else {
                announceCodecIfNeeded(video)
                sendPassthrough(frame)
            }
        case .audio:
            sendPassthrough(frame)
        case .meta:
            break
        }
    }

    /// 拥塞门控（判定见 `ViewerCongestionGate`）。返回 false 表示这一帧不发给这个观众。
    /// - Parameter picture: 这一帧是不是画面（没给它的画面要计进给人看的实时数）。
    private func admitMedia(picture: Bool) -> Bool {
        guard !aborted else { return false }
        let verdict = gate.onMedia(
            pendingBytes: outbox.pendingBytes, completedSends: outbox.completedSends, nowMicros: nowMicros())
        switch verdict {
        case .admit:
            return true
        case .overflow:
            mediaHeldBack += 1
            if picture { outbox.notePictureHeldBack() }
            outbox.dropPendingMedia()
            outbox.noteCleared()
            return false
        case .drop:
            mediaHeldBack += 1
            if picture { outbox.notePictureHeldBack() }
            return false
        case .resume:
            // 中间丢过帧，得从关键帧重新接上。为它去要的那一下不在这里（见 `deliver`）：手上这一帧就是关键帧的
            // 不用要，离上一次为它要还不到点的先不要。
            awaitingKeyframe = true
            congestedKeyframeOwed = true
            catchingUp = true
            if !congestedKeyframeIsDue(now: nowMicros()) { congestedKeyframesHeld += 1 }
            return true
        case .abort:
            abortViewer()
            return false
        }
    }

    private func congestedKeyframeIsDue(now: Double) -> Bool {
        guard let last = congestedKeyframeAskedMicros else { return true }
        return now - last >= Self.congestedKeyframeMinGapMicros
    }

    /// 它缓过来之后欠着的那个关键帧，到点了就替它要。每来一帧媒体、它每说一句话都来看一眼：画面静着、没有
    /// 帧来的时候，页面每两秒一份的自报和对表照样把这一下带出去，不用另挂定时器。
    private func askCongestedKeyframeIfDue() {
        guard congestedKeyframeOwed else { return }
        guard awaitingKeyframe else {
            congestedKeyframeOwed = false
            return
        }
        let now = nowMicros()
        guard congestedKeyframeIsDue(now: now) else { return }
        congestedKeyframeOwed = false
        congestedKeyframeAskedMicros = now
        onKeyframeAsk?("congested")
        inputContinuation.yield(.keyframeRequest)
    }

    /// 它刚连上、手里没有留着的那一段可接时该要的那个关键帧：同一个页面编号刚为这个要过的话先欠着，到点了
    /// 再要（规矩见 `BrowserJoinAskSpacing`）。和上面一样，每来一帧媒体、它每说一句话都来看一眼，不另挂定时器。
    /// 它要是同时还欠着「收不动之后」的那一个，两头各要各的：同一刻的两次由内容源那头的闸口并成一次。
    /// - Returns: false：没到点，还欠着。
    @discardableResult
    private func askJoinKeyframeIfDue() -> Bool {
        guard joinKeyframeOwed else { return true }
        guard awaitingKeyframe else {
            joinKeyframeOwed = false
            return true
        }
        guard joinAskGate?(viewerID) ?? true else { return false }
        joinKeyframeOwed = false
        onKeyframeAsk?("join")
        inputContinuation.yield(.keyframeRequest)
        return true
    }

    /// 这个观众播不了这路编码时不发画面，只提示一次。硬发过去的后果：页面解码报错 → 断开重连 →
    /// 再向手机要关键帧，每秒几轮地空转。
    private func canPlay(_ video: VideoFrame) -> Bool {
        // 两条路径都一样：浏览器自报「这条解码路径播不了 H.265」时不硬发。
        let problem: (code: String, text: String)?
        if video.codec == .h265, !viewerDecodesH265 {
            problem =
                decoderKind == Self.mseDecoder
                ? ("mse-h264-only", "当前画面为 H.265 编码，此浏览器的 MSE 不支持 H.265。请换用支持 H.265 的浏览器，或将手机改为发送 H.264。")
                : ("h265-unsupported", "当前画面为 H.265 编码，此浏览器不支持解码。请换用支持 H.265 的浏览器，或将手机改为发送 H.264。")
        } else {
            problem = nil
        }
        guard let problem else { return true }
        if !unsupportedNoticeSent {
            unsupportedNoticeSent = true
            enqueue(.text(BrowserWire.encodeNotice(code: problem.code, text: problem.text)))
        }
        // 码流之后若换回能播的编码：从关键帧重新起，并重新告知格式（页面收到 format 才撤掉提示）。
        awaitingKeyframe = true
        packager = nil
        announcedCodec = ""
        return false
    }

    /// WebCodecs 路径：`ready` 时告诉页面的编码是**协商值**，而实际码流由内容源决定（CarPlay 由手机定）。
    /// 关键帧的实际编码与已告知的不一致时，先补发一条 format 纠正，页面据此重建解码器。
    /// 只在 Annex-B 透传时做：带 `description` 的 avcC 模式下，配置记录本身就绑定了编码。
    private func announceCodecIfNeeded(_ video: VideoFrame) {
        guard video.keyframe, videoBytes == .annexB else { return }
        let actual = video.codec == .h265 ? "hvc1" : "h264"
        guard actual != announcedCodec else { return }
        announcedCodec = actual
        unsupportedNoticeSent = false
        enqueue(
            .text(
                BrowserWire.encodeFormat(
                    decoder: format.decoder, codec: actual, descriptionBase64: "",
                    width: format.width, height: format.height, fps: format.fps, name: format.name)))
    }

    private func sendPassthrough(_ frame: MediaFrame) {
        guard let media = BrowserWire.media(from: frame, videoFormat: videoBytes) else { return }
        var picture = false
        if case .video = frame { picture = true }
        enqueue(.binary(BrowserWire.encode(media)), droppable: true, picture: picture)
    }

    /// MSE 一帧在媒体时间线上占的时长上限：1/60s（协商帧率更高时取其倒数）。
    var mseMaxFrameDuration: UInt32 {
        Self.mseTimescale / UInt32(max(60, format.fps))
    }

    /// 时长下限 1ms：突发到达的帧在时间线上几乎不占位置。
    static let mseMinFrameDuration: UInt32 = mseTimescale / 1000

    /// 本帧声明的时长 = min(距上一帧发出的实际间隔, 上限)。
    ///
    /// 投屏要的是「来一帧立刻显示一帧」。这个取法保证**媒体时间线永远不会跑赢实际流逝的时间**：
    /// - 帧来得慢（30fps、静止画面）：每帧只占 ≤1/60s，播放头总是追到缓冲末尾等下一帧，新帧一到即显示；
    /// - 帧成批突发到达（Wi-Fi 卡顿后一起涌来）：间隔≈0，这些帧在时间线上被压成几毫秒，播放器直接
    ///   显示到最新一帧，不会把卡顿的那段时间变成永久延迟；
    /// - 源比标称帧率略快：按实际间隔声明，同样不累积。
    ///
    /// 若改用固定时长（如 1/60s），60fps 下任何一次突发都会在缓冲里留下抹不掉的延迟——
    /// 实测用 63fps 的源时延迟以每秒 50ms 的速度涨到 0.4s 才被追帧逻辑拉回。
    private func nextMseFrameDuration() -> UInt32 {
        let now = nowMicros()
        defer { lastMseFrameMicros = now }
        guard let last = lastMseFrameMicros else { return mseMaxFrameDuration }
        let ticks = (now - last) * Double(Self.mseTimescale) / 1_000_000
        guard ticks.isFinite else { return mseMaxFrameDuration }
        return UInt32(min(Double(mseMaxFrameDuration), max(Double(Self.mseMinFrameDuration), ticks)))
    }

    /// MSE 模式下这么多帧没见到关键帧，就该向内容源要一个了（画面正压得细的时候先不要，见下）。
    ///
    /// CarPlay 这类源除非被要求否则不再发 IDR（一个 GOP 可以无限长），而 MSE 只能按 GOP 整段丢弃旧数据、
    /// 追帧时也要从 GOP 头解起——所以必须把 GOP 限在几秒内，浏览器才能修剪缓冲、快速追到最新。
    var mseKeyframeInterval: Int {
        max(60, format.fps * 4)
    }

    /// 画面一直压得细的时候，最多等到这么多帧也要一个：缓冲里一组帧不能没有头。
    ///
    /// 每帧在 MSE 的时间线上最多占 1/60 秒（`mseMaxFrameDuration`），所以这是 15 秒的缓冲，帧来得再慢也是。
    /// 页面清缓冲的规矩是「超过 20 秒、留末尾 8 秒，只在关键帧处切」（`BrowserReceiverPage` 的 `pump` / `trim`）：
    /// 一组最长 15 秒，缓冲最多涨到 15 + 8 = 23 秒就一定切得动。这个数和页面那两个数是连着的，改一头要看另一头。
    var mseKeyframeHardInterval: Int {
        max(60, format.fps) * 15
    }

    /// 最近一帧的量化参数到了这个数，就算「画面在动、本来就压得粗」。
    ///
    /// 真机的码流里（9 遍 3846 帧）：动着的画面 23–33，静下来中位 0.68 秒掉到 12 以下、
    /// 停在 10；每个关键帧都是 28，它后面十来帧 30–36。
    static let coarseQuantizer = 24

    /// 定时的那个关键帧，现在该不该要。
    ///
    /// 不是到点就要：手机每出一个关键帧，整幅画面都重新粗压一遍，已经压到最细的画面要糊 0.7–2 秒才清楚回来
    /// （上面那几个数）。画面正在动的时候本来就粗，这时候要一个看不出来。所以到了 `mseKeyframeInterval` 先看
    /// 最近一帧压得粗不粗：粗就要；细就先不要，等画面动起来再要，最多等到 `mseKeyframeHardInterval`。
    /// 量化参数读不出来（不是 H.264、参数集没见过）照旧到点就要。要过了还没来的，每 `mseKeyframeInterval`
    /// 帧催一次。
    private func periodicKeyframeIsDue() -> Bool {
        let interval = mseKeyframeInterval
        guard framesSinceKeyframe >= interval else { return false }
        if let asked = periodicKeyframeAskedAt { return framesSinceKeyframe - asked >= interval }
        if framesSinceKeyframe >= mseKeyframeHardInterval { return true }
        guard let quantizer = latestQuantizer else { return true }
        if quantizer >= Self.coarseQuantizer { return true }
        if framesSinceKeyframe == interval { periodicKeyframesHeld += 1 }
        return false
    }

    /// 这一帧画面的量化参数（第一片的）。参数集顺带记下。
    private func pictureQuantizer(_ video: VideoFrame) -> Int? {
        guard video.codec == .h264, let ranges = try? AnnexB.nalRanges(in: video.annexB) else { return nil }
        var found: Int?
        for range in ranges {
            let value = quantizers.quantizer(of: video.annexB[range])
            if found == nil { found = value }
        }
        return found
    }

    /// MSE 视频：参数集就绪/变更时先发 `format(avc1 codec + 真实宽高)` 与 init 段，随后逐帧发片段。
    private func sendMseVideo(_ video: VideoFrame) {
        if packager?.codec != video.codec {
            // 首帧，或码流换了编码：重新打包（会重新发 format 与 init 段，页面据此重建缓冲）。
            packager = Fmp4StreamPackager(
                fallbackWidth: format.width, fallbackHeight: format.height,
                frameDuration: mseMaxFrameDuration, timescale: Self.mseTimescale, codec: video.codec)
        }
        let timestamp = video.ptsNanos <= 0 ? 0 : UInt64(video.ptsNanos / 1000)
        let duration = nextMseFrameDuration()
        for output in packager?.push(annexB: video.annexB, keyframe: video.keyframe, duration: duration) ?? []
        {
            switch output {
            case .initSegment(let data, let codec, let width, let height):
                // format 与 init 段不可丢：没有它们，后面的片段浏览器无从解起。
                unsupportedNoticeSent = false
                enqueue(
                    .text(
                        BrowserWire.encodeFormat(
                            decoder: Self.mseDecoder, codec: codec, descriptionBase64: "",
                            width: width, height: height, fps: format.fps, name: format.name)))
                enqueue(.binary(BrowserWire.encode(.fmp4Init(data))))
            case .fragment(let data, let keyframe):
                enqueue(
                    .binary(
                        BrowserWire.encode(
                            .fmp4Fragment(keyframe: keyframe, timestampMicros: timestamp, data: data))),
                    droppable: true, picture: true)
            }
        }

        latestQuantizer = pictureQuantizer(video)
        if video.keyframe {
            framesSinceKeyframe = 0
            periodicKeyframeAskedAt = nil
        } else {
            framesSinceKeyframe += 1
            if periodicKeyframeIsDue() {
                periodicKeyframeAskedAt = framesSinceKeyframe
                periodicKeyframesAsked += 1
                onKeyframeAsk?("periodic")
                inputContinuation.yield(.keyframeRequest)
            }
        }
    }

    /// 当前时钟偏移（微秒），无样本时 nil。
    public var clockOffsetMicros: Double? { clock.offsetMicros }

    private func handle(_ message: BrowserMessage) {
        guard case .text(let data) = message else { return }  // 浏览器→手机只发文本控制
        guard let inbound = try? BrowserWire.decodeControl(data) else { return }
        switch inbound {
        case .ready(let decoder, let viewer, let h265, let view, let follows):
            onArrival?(viewer, follows)
            if let view { onView?(view) }
            readyReceived = true
            viewerID = viewer
            joinKeyframeOwed = false
            decoderKind = decoder == Self.mseDecoder ? Self.mseDecoder : "webcodecs"
            viewerDecodesH265 = h265
            // 对方是个全新的解码器：重新从关键帧起、MSE 重新发 init 段。它之前欠着的关键帧不用再记（下面按
            // 「新来的」给它接上）。
            awaitingKeyframe = true
            congestedKeyframeOwed = false
            catchingUp = false
            packager = nil
            lastMseFrameMicros = nil
            framesSinceKeyframe = 0
            periodicKeyframeAskedAt = nil
            latestQuantizer = nil
            unsupportedNoticeSent = false
            announcedCodec = ""
            // 排着队还没发的旧画面是给上一个解码器的，新解码器用不上。
            outbox.dropPendingMedia()
            // webcodecs 立即告知格式；mse 等首个关键帧（codec 串与真实宽高要从 SPS 取）再发。
            if decoderKind != Self.mseDecoder {
                announcedCodec = format.codec
                enqueue(
                    .text(
                        BrowserWire.encodeFormat(
                            decoder: format.decoder, codec: format.codec,
                            descriptionBase64: format.descriptionBase64, width: format.width,
                            height: format.height, fps: format.fps, name: format.name)))
            }
            // 新观看端从流中间加入，要从一个关键帧起解。最近一个关键帧和它之后的每一帧还留在手里的话，把这一段
            // 给它、从那儿接上，不向内容源要：内容源是车载界面时每要一次手机就把编码器拆了重建，所有观众的
            // 画面都跟着糊一下。没留着才要。
            if let segment = joinBacklog?() {
                replayedThrough = segment.through
                for video in segment.frames { deliver(.video(video)) }
                // 起得来才算「从这一段接上了」。它播不了这路编码的（已经提示过）不算，也不为它去要：要来的还是
                // 它播不了的。
                if !awaitingKeyframe {
                    backlogJoins += 1
                    onBacklogJoin?(segment)
                }
            } else {
                // 没留着：向内容源要一个。同一个页面编号刚为这个要过的先欠着，到点再要。
                joinKeyframeOwed = true
                if !askJoinKeyframeIfDue() { joinKeyframesHeld += 1 }
            }
        case .ping(let t0):
            clock.accept(t0: t0, serverMicros: nowMicros(), t3: nowMicros())
            enqueue(.text(BrowserWire.encodePong(t0: t0, serverMicros: nowMicros())))
            pongsSent += 1
        case .touches(let points):
            for event in tracker.update(points) { inputContinuation.yield(event) }
        case .report(let report):
            if let view = report.viewPixels {
                onView?(BrowserWire.ViewPixels(width: view.width, height: view.height))
            }
            onReport?(report)
        case .keyframe:
            // 没说过「准备好了」的不理（一帧都还没给它）。
            guard readyReceived else { break }
            let now = nowMicros()
            if let last = viewerKeyframeAnsweredMicros, now - last < Self.viewerKeyframeMinGapMicros { break }
            viewerKeyframeAnsweredMicros = now
            viewerKeyframesAsked += 1
            onKeyframeAsk?("viewer")
            inputContinuation.yield(.keyframeRequest)
        }
        askCongestedKeyframeIfDue()
        askJoinKeyframeIfDue()
    }
}
