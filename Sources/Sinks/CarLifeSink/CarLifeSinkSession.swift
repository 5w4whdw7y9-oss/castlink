import CarLifeProtocol
import CastLinkCore
import CastLinkPorts
import Foundation
import VideoFraming

/// 一次 CarLife 会话：通道连接按号登记，所有进站消息喂状态机，出站按通道路由。
///
/// 除了转发，它还管这几件状态机管不了的事（做法对齐 CarWithin 的真机实现）：
/// - **任何一条通道断了，整条会话就算断了**：`send` 抛错、输入流结束，由编排器去重连。协商还没完成时断的，
///   `connect` 当场失败，不等握手时限。
/// - **读到的消息不合协议**（版本不支持、认证被拒、畸形报文）：同样当场断，并把原因带出去。
/// - **心跳与定期刷新**：规则见 `CarLifeKeepAlive`，定时器走运行环境的时间源；握手时限也是。
/// - **参数集**：从经过的帧里记下 SPS/PPS，关键帧一律带上记下的那一套；还没见过完整参数集时不发画面。
/// - **视频通道积压**超过 1 MiB：跳到下一个关键帧，并向内容源要一个。
public final class CarLifeSinkSession: SinkSession, @unchecked Sendable {
    /// 运行期计数，给诊断与用例看。
    public struct Stats: Equatable, Sendable {
        /// 交给视频通道的画面帧数。
        public var framesSent = 0
        public var heartbeatsSent = 0
        /// 定期刷新向内容源要关键帧的次数。
        public var keyframeRefreshes = 0
        /// 视频通道积压过多、跳到下一个关键帧的次数。
        public var backlogSkips = 0
        /// 不是 H.264 而被丢掉的帧数（CarLife 只收 H.264）。
        public var droppedNotH264 = 0
        /// 码流切不出 NAL 单元而被丢掉的帧数。
        public var droppedMalformed = 0
        /// 还没见过完整参数集而没发的帧数。
        public var droppedAwaitingParameterSets = 0
        /// 定时检查跑完的次数（每次跑完都已排好下一次）。
        public var keepAliveTicks = 0
        /// 处理完的车机消息数：该回的包已经交给发送器、该报的事件已经报出去。
        public var messagesHandled = 0
        /// 最近一次收到车机消息的时刻（时间源的纳秒数）；还没收到过为 nil。
        public var lastInboundNanos: Int64?

        public init() {}
    }

    /// 视频通道的积压界限交给状态机判断（`CarLifeSession.video` 的 `pendingBytes`）。
    private static let videoChannel = 2

    private let kernel: CarLifeSession
    private let clock: any TimeSource
    /// 诊断记录。只在锁外调；记的只有步骤的名字和计数（见 `CarLifeSink.connect` 开头的说明）。
    private let notes: (any DiagnosticNotes)?
    private var summaryNoted = false
    private let lock = NSLock()
    private var links: [Int: any Transport] = [:]
    /// 每条通道一个串行发送器：保证同一通道的出站帧不并发、不乱序。
    private var writers: [Int: CarLifeChannelWriter] = [:]
    private var negotiatedStorage: NegotiatedFormat?
    public var negotiated: NegotiatedFormat { lock.withLock { negotiatedStorage } ?? .hd1080p30 }

    public let inputEvents: AsyncStream<InputEvent>
    private let inputContinuation: AsyncStream<InputEvent>.Continuation
    private let negotiationTimeoutNanos: UInt64
    private let formatPromise = CarLifeFormatPromise()
    /// 反连监听器（会话持有，teardown 时统一关，避免端口泄漏到下一次重连）。
    private var listeners: [any TransportListener] = []
    /// 本次连接的 UDP 发现（会话持有，teardown 时放掉它占的端口）。
    private var discovery: CarLifeDiscoveryRun?
    private let outputWidth: Int
    private let outputHeight: Int
    /// 多指触控相位跟踪：车机每次上报全部触点，对比前后快照推导每根手指的相位。
    private var touchTracker = TouchSetTracker()
    private var parameterSets = ParameterSetCache()
    private var keepAlive: CarLifeKeepAlive
    private var keepAliveTimer: (any CancelToken)?
    /// 每排一次定时器加一：到点的回调带着它排上时的数，对不上的就是已经被换掉的。
    private var keepAliveGeneration = 0
    private var handshakeTimer: (any CancelToken)?
    private var counters = Stats()
    /// 区分主动 teardown 与车机掉线：掉线要让 send 抛错触发 SessionCoordinator 重连。
    private var tornDown = false
    private var failure: (any Error)?
    /// 会话断了的信号：编排器等着它，没有画面可发的时候也能马上知道（见 `closed()`）。
    private let closedSignal = OneShotSignal()

    public var stats: Stats { lock.withLock { counters } }

    init(
        capabilities: SinkCapabilities, random: @escaping @Sendable (Int) -> Data,
        negotiationTimeoutNanos: UInt64, keyframeRefreshNanos: Int64?, clock: any TimeSource,
        notes: (any DiagnosticNotes)? = nil
    ) {
        self.notes = notes
        self.outputWidth = capabilities.maxWidth
        self.outputHeight = capabilities.maxHeight
        self.kernel = CarLifeSession(
            width: capabilities.maxWidth, height: capabilities.maxHeight,
            maxFPS: capabilities.maxFPS, random: random)
        self.negotiationTimeoutNanos = negotiationTimeoutNanos
        self.clock = clock
        self.keepAlive = CarLifeKeepAlive(
            nowNanos: clock.now().nanos, keyframeIntervalNanos: keyframeRefreshNanos)
        var cont: AsyncStream<InputEvent>.Continuation!
        self.inputEvents = AsyncStream { cont = $0 }
        self.inputContinuation = cont
    }

    func adopt(_ discovery: CarLifeDiscoveryRun?) {
        lock.withLock { self.discovery = discovery }
    }

    /// 开始接车机的反连，等视频协商完成。协商没完成就断了、读到不合协议的消息、等满时限、所在任务被取消：
    /// 都当场抛错（调用方随后要 `teardown`）。
    func start(listeners: [Int: any TransportListener]) async throws {
        let promise = formatPromise
        let timeout = TimeSpan(nanos: Int64(clamping: negotiationTimeoutNanos))
        let handshake = clock.schedule(after: timeout) {
            promise.resolve(.failure(ProtocolError.timedOut("等待 CarLife 视频协商")))
        }
        // 每条通道一个任务：接第一条连进来的连接，读到它结束。这些任务不靠取消来收：监听器一关，等连接的
        // 那一步自然结束；连接一关，读循环自然结束（见 `teardown`）。
        for (channel, listener) in listeners {
            Task {
                for await transport in listener.connections {
                    await self.serve(channel: channel, transport: transport)
                    break
                }
            }
        }
        lock.withLock {
            self.listeners = Array(listeners.values)
            handshakeTimer = handshake
        }
        armKeepAlive()
        defer {
            handshake.cancel()
            lock.withLock { handshakeTimer = nil }
        }
        let format = try await promise.value()
        lock.withLock { negotiatedStorage = format }
    }

    /// 一条通道连进来之后：登记、读到它结束。它一结束（或它上面出了协议错误），整条会话就算断了。
    private func serve(channel: Int, transport: any Transport) async {
        let writer = CarLifeChannelWriter(transport: transport) { [weak self] in
            self?.fail(TransportError.closed)
        }
        let accepted = lock.withLock { () -> Bool in
            // 会话已经在收尾了才接进来的连接：不登记，当场关掉。
            guard !tornDown else { return false }
            links[channel] = transport
            writers[channel] = writer
            return true
        }
        guard accepted else {
            await transport.close()
            return
        }
        // 车机连回了这一条通道（1–7，协议里固定的编号）。
        notes?.note("carlife.channel", ["channel": "\(channel)"])
        let error = await pump(channel: channel, transport: transport)
        fail(error ?? TransportError.closed)
    }

    /// 读这条通道直到它结束。因为协议错误而停的，返回那个错误。
    private func pump(channel: Int, transport: any Transport) async -> (any Error)? {
        var buffer = Data()
        var problem: (any Error)?
        reading: for await chunk in transport.incoming {
            buffer.append(chunk)
            do {
                while let message = try CarLifeFraming.take(from: &buffer, channel: channel) {
                    let now = clock.now().nanos
                    let outputs = try lock.withLock { () -> [CarLifeSession.Output] in
                        counters.lastInboundNanos = now
                        return try kernel.receive(message)
                    }
                    await handle(outputs)
                    lock.withLock { counters.messagesHandled += 1 }
                }
            } catch {
                problem = error
                break reading
            }
        }
        await transport.close()
        return problem
    }

    /// `at`：这批输出算在哪个时刻发的。定时检查产出的（心跳）算在定时器到点的那一刻；其余取当前时刻。
    private func handle(_ outputs: [CarLifeSession.Output], at moment: Int64? = nil) async {
        var streamingStarted = false
        for output in outputs {
            switch output {
            case .send(let message):
                // 每条通道经各自的串行发送器发出：不并发、不乱序；写失败上报掉线（见 CarLifeChannelWriter）。
                guard let writer = lock.withLock({ writers[message.channel] }),
                    let wire = try? CarLifeFraming.encode(message)
                else { continue }
                let now = moment ?? clock.now().nanos
                lock.withLock {
                    keepAlive.sent(nowNanos: now)
                    switch message.id {
                    case 131_073: counters.framesSent += 1
                    case 131_074: counters.heartbeatsSent += 1
                    default: break
                    }
                }
                await writer.enqueue(wire)
            case .event(let event):
                handle(event)
                if event == .streamingStarted { streamingStarted = true }
            }
        }
        // 开始投屏之后多了「定期刷新」这个到期时刻，它可能比已经排好的那一次（只按心跳算的）早：重排。
        // 放在整批输出处理完之后：同一批里紧跟着的「车机要关键帧」先记上，排出来的时刻才是对的。
        if streamingStarted { armKeepAlive() }
    }

    private func handle(_ event: CarLifeSession.Event) {
        switch event {
        case .displayNegotiated(let width, let height, let fps, _):
            // 车机报的屏幕尺寸和帧率（数字）。
            notes?.note(
                "carlife.session",
                ["step": "negotiated", "width": "\(width)", "height": "\(height)", "fps": "\(fps)"])
            let format = NegotiatedFormat(
                width: outputWidth, height: outputHeight, fps: max(1, fps),
                videoCodec: .h264, hasAudio: false)
            formatPromise.resolve(.success(format))
        case .touches(let points):
            let events = lock.withLock {
                touchTracker.update(
                    points.map { (id: $0.id, point: NormalizedPoint(x: $0.x, y: $0.y)) })
            }
            for event in events { inputContinuation.yield(event) }
        case .input(let event):
            inputContinuation.yield(event)
        case .keyframeRequested:
            let now = clock.now().nanos
            lock.withLock { keepAlive.keyframeRequested(nowNanos: now) }
            inputContinuation.yield(.keyframeRequest)
        case .streamingStarted:
            let now = clock.now().nanos
            lock.withLock { keepAlive.setStreaming(true, nowNanos: now) }
            notes?.note("carlife.session", ["step": "streaming"])
        case .streamingPaused:
            let now = clock.now().nanos
            lock.withLock { keepAlive.setStreaming(false, nowNanos: now) }
            notes?.note("carlife.session", ["step": "paused"])
        // 车机在这一步带来的那段文字不记。
        case .established:
            notes?.note("carlife.session", ["step": "established"])
        case .encryptionEnabled:
            notes?.note("carlife.session", ["step": "encrypted"])
        }
    }

    /// 会话断了（通道结束、写失败、协议错误）：记下原因、结束输入流、停掉定时器；还在等协商的 `connect` 当场失败。
    /// 主动 teardown 之后不再生效，也只生效一次。
    private func fail(_ cause: any Error) {
        var timer: (any CancelToken)?
        let first = lock.withLock { () -> Bool in
            guard !tornDown, failure == nil else { return false }
            failure = cause
            timer = keepAliveTimer
            keepAliveTimer = nil
            return true
        }
        guard first else { return }
        notes?.note("carlife.failed", ["error": ErrorDigest.of(cause)])
        timer?.cancel()
        inputContinuation.finish()
        closedSignal.fire()
        formatPromise.resolve(.failure(cause))
    }

    /// 会话断了（见 `fail`）时返回；所在任务被取消时也返回。编排器据此马上重连，不必等下一帧发不出去。
    public func closed() async {
        _ = await closedSignal.wait()
    }

    // MARK: 心跳与定期刷新

    /// 按 `CarLifeKeepAlive` 给的时刻排下一次检查，换掉之前排的那一个：任何时候最多只有一个定时器在等。
    /// 时间源的调用都放在锁外。
    private func armKeepAlive() {
        let now = clock.now().nanos
        guard
            let (delay, generation) = lock.withLock({ () -> (Int64, Int)? in
                guard !tornDown, failure == nil else { return nil }
                keepAliveGeneration += 1
                return (max(1, keepAlive.nextCheckNanos - now), keepAliveGeneration)
            })
        else { return }
        let token = clock.schedule(after: TimeSpan(nanos: delay)) { [weak self] in
            guard let self else { return }
            // 到点的时刻在回调里当场取：检查本身是另起任务去做的，等它跑起来时钟可能又走了。
            let firedAt = self.clock.now().nanos
            Task { await self.keepAliveTick(at: firedAt, generation: generation) }
        }
        var unwanted: (any CancelToken)?
        lock.withLock {
            if tornDown || failure != nil || keepAliveGeneration != generation {
                // 排定时器的工夫里会话收了，或者别处又排了更新的一个：这一个不要了。
                unwanted = token
            } else {
                unwanted = keepAliveTimer
                keepAliveTimer = token
            }
        }
        unwanted?.cancel()
    }

    /// 定时器到点。`generation` 不是最新的那一个，说明它已经被换掉（只是没来得及撤），不理。
    private func keepAliveTick(at now: Int64, generation: Int) async {
        let (due, outputs) = lock.withLock { () -> (CarLifeKeepAlive.Due?, [CarLifeSession.Output]) in
            guard !tornDown, failure == nil, generation == keepAliveGeneration else { return (nil, []) }
            keepAliveTimer = nil
            let due = keepAlive.poll(nowNanos: now)
            if due.keyframe { counters.keyframeRefreshes += 1 }
            let outputs =
                due.heartbeat ? kernel.heartbeat(hasVideoChannel: writers[Self.videoChannel] != nil) : []
            return (due, outputs)
        }
        guard let due else { return }
        if due.keyframe { inputContinuation.yield(.keyframeRequest) }
        await handle(outputs, at: now)
        armKeepAlive()
        lock.withLock { counters.keepAliveTicks += 1 }
    }

    // MARK: 媒体

    public func send(_ frame: MediaFrame) async throws {
        // 车机已掉线：抛错让 SessionCoordinator 走重连，而不是把帧默默丢给死链路。
        if let failure = lock.withLock({ failure }) { throw failure }
        guard case .video(let video) = frame else { return }
        // CarLife 只收 H.264。别的编码发过去车机解不了，丢掉并记数。
        guard video.codec == .h264 else {
            lock.withLock { counters.droppedNotH264 += 1 }
            return
        }
        // 切不出 NAL 的一帧：丢掉这一帧，会话照常（为一帧坏数据去重连不值得）。
        guard let units = try? AnnexB.units(in: video.annexB) else {
            lock.withLock { counters.droppedMalformed += 1 }
            return
        }
        var sets: [Data] = []
        var picture: [Data] = []
        // 是不是关键帧看码流里有没有 IDR，不看帧上的标记：车机的解码器只能从 IDR 起解。
        var keyframe = false
        for unit in units {
            guard let header = unit.first else { continue }
            switch header & 0x1F {
            case 7, 8:
                sets.append(unit)
            case 5:
                keyframe = true
                picture.append(unit)
            default:
                picture.append(unit)
            }
        }
        let videoWriter = lock.withLock { writers[Self.videoChannel] }
        let pending = await videoWriter?.pendingBytes ?? 0
        let outputs = lock.withLock { () -> [CarLifeSession.Output] in
            parameterSets.observe(sets, codec: .h264)
            guard !picture.isEmpty else { return [] }
            guard parameterSets.isComplete else {
                counters.droppedAwaitingParameterSets += 1
                return []
            }
            let outputs = kernel.video(
                picture: picture, keyframe: keyframe, parameterSets: parameterSets.units,
                pendingBytes: pending)
            // 状态机只在「积压过多、跳到下一个关键帧」时才从这里要关键帧。
            if outputs.contains(where: Self.isKeyframeRequest) { counters.backlogSkips += 1 }
            return outputs
        }
        await handle(outputs)
    }

    private static func isKeyframeRequest(_ output: CarLifeSession.Output) -> Bool {
        if case .event(.keyframeRequested) = output { return true }
        return false
    }

    public func teardown() async {
        let firstTeardown = lock.withLock { () -> Bool in
            defer { summaryNoted = true }
            return !summaryNoted
        }
        let (timers, listeners, links, discovery) = lock.withLock {
            () -> ([(any CancelToken)?], [any TransportListener], [any Transport], CarLifeDiscoveryRun?) in
            tornDown = true
            defer {
                keepAliveTimer = nil
                handshakeTimer = nil
                self.listeners = []
                self.links = [:]
                writers = [:]
                self.discovery = nil
            }
            return (
                [keepAliveTimer, handshakeTimer], self.listeners, Array(self.links.values), self.discovery
            )
        }
        for timer in timers { timer?.cancel() }
        inputContinuation.finish()
        // 接连接的任务不取消：监听器关的那一刻正好接进来的连接，要由它接住再当场关掉（见 `serve`）。
        // 取消了的话，那条连接就留在监听器的流里没人取、没人关。
        for listener in listeners { await listener.close() }
        await discovery?.stop()
        for link in links { await link.close() }
        if firstTeardown { noteSummary(discovery: discovery?.stats) }
    }

    /// 收场时记一笔这条会话的账：全是计数。发现那几项只在走 UDP 发现时有。
    private func noteSummary(discovery: CarLifeDiscoveryRun.Stats?) {
        guard let notes else { return }
        let stats = self.stats
        var note = DiagnosticNote(
            "carlife.summary",
            [
                "frames": "\(stats.framesSent)", "heartbeats": "\(stats.heartbeatsSent)",
                "handled": "\(stats.messagesHandled)", "keyframeRefreshes": "\(stats.keyframeRefreshes)",
                "backlogSkips": "\(stats.backlogSkips)", "droppedNotH264": "\(stats.droppedNotH264)",
                "droppedMalformed": "\(stats.droppedMalformed)",
                "droppedAwaitingParameterSets": "\(stats.droppedAwaitingParameterSets)",
            ])
        if let discovery {
            note.fields += [
                .init("beaconRounds", "\(discovery.beaconRounds)"),
                .init("beaconsSent", "\(discovery.beaconsSent)"),
                .init("beaconsFailed", "\(discovery.beaconsFailed)"),
                .init("queries", "\(discovery.queriesReceived)"),
                .init("answered", "\(discovery.queriesAnswered)"),
            ]
        }
        notes.record(note)
    }
}

/// 协商结果一次性 promise。等的人所在的任务被取消时当场以取消结束，不等到握手时限。
final class CarLifeFormatPromise: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<NegotiatedFormat, any Error>?
    private var waiter: CheckedContinuation<NegotiatedFormat, any Error>?

    /// 只有第一次生效。
    func resolve(_ outcome: Result<NegotiatedFormat, any Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<NegotiatedFormat, any Error>? in
            guard result == nil else { return nil }
            result = outcome
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(with: outcome)
    }

    func value() async throws -> NegotiatedFormat {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = lock.withLock { () -> Result<NegotiatedFormat, any Error>? in
                    if let result { return result }
                    waiter = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            resolve(.failure(CancellationError()))
        }
    }
}
