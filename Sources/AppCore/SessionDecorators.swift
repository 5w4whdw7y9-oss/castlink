import CastLinkCore
import CastLinkPorts
import Foundation
import VideoFraming

/// 给内容源装一个计量口：视频帧经过时记一笔。不缓冲、不改帧——下游取一帧它才向上游要一帧，
/// 所以源自己的背压策略原样生效。
final class MeteredSource: ProjectionSource, @unchecked Sendable {
    private let inner: any ProjectionSource
    private let probe: ThroughputProbe
    private let firsts: FirstMediaNotes?
    private let dayNight: DayNightLane?
    private let preview: PreviewTap.Inlet?
    private let audioLanes: AudioLaneMeter?

    /// - Parameters:
    ///   - firsts: 给了它，内容源交出的第一帧画面、第一包声音各记一笔。
    ///   - dayNight: 给了它，昼夜经它送进内容源（接收端报的和手机自己的深浅色，听谁的由它定）；
    ///     不给，接收端报的昼夜原样转给内容源。
    ///   - preview: 给了它，每一帧画面经过时也让它看一眼（手机上的预览，见 `PreviewTap`）；它不等人、不改帧。
    ///     是这条码流自己的口子：这个内容源被换掉、这一次投屏结束之后它还吐出来的帧，预览不收。
    ///   - audioLanes: 给了它，每一包声音经过时记一下是哪一路、什么格式（给人看的实时状态用）；不留数据。
    init(
        _ inner: any ProjectionSource, probe: ThroughputProbe, firsts: FirstMediaNotes? = nil,
        dayNight: DayNightLane? = nil, preview: PreviewTap.Inlet? = nil, audioLanes: AudioLaneMeter? = nil
    ) {
        self.inner = inner
        self.probe = probe
        self.firsts = firsts
        self.dayNight = dayNight
        self.preview = preview
        self.audioLanes = audioLanes
    }

    var id: SourceID { inner.id }
    var capabilities: SourceCapabilities { inner.capabilities }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let upstream = Upstream(try await inner.start(prefer: prefer, env: env))
        let (probe, firsts, preview, audioLanes) = (self.probe, self.firsts, self.preview, self.audioLanes)
        firsts?.sourceStarted()
        dayNight?.sourceStarted()
        return AsyncStream(unfolding: {
            guard let frame = await upstream.next() else { return nil }
            switch frame {
            case .video(let video):
                probe.record(bytes: video.annexB.count, keyframe: video.keyframe)
                firsts?.video(video)
                preview?.offer(video)
            case .audio(let audio):
                firsts?.sound(audio)
                audioLanes?.record(audio)
            case .meta:
                break
            }
            return frame
        })
    }

    func inject(_ event: InputEvent) async {
        if case .nightMode(let night) = event, let dayNight {
            await dayNight.receiverSays(night: night)
        } else {
            await inner.inject(event)
        }
    }

    /// 手机的深浅色变了（深色 = true）：这一遍投屏里接收端没报过昼夜的话，车载界面跟着它走。
    func phoneAppearanceChanged(isDark: Bool) { dayNight?.phoneSays(dark: isDark) }
    /// 这一遍投屏里接收端最近一次报的昼夜；没报过为 nil。
    var receiverDayNight: Bool? { dayNight?.receiverSaid }

    /// 换格式原样交给里层：不转的话用到的是协议的默认实现（「换不了」），接收端一改尺寸投屏就结束。
    func reformat(to format: NegotiatedFormat) async -> Bool { await inner.reformat(to: format) }
    func stop() async {
        dayNight?.close()
        await inner.stop()
    }
    /// 没出画面就结束的原因也原样问里层：不转的话用到的是协议的默认实现（「不知道」）。
    func endingBeforeFirstPicture() async -> ContentSourceEnding? { await inner.endingBeforeFirstPicture() }
    /// 出过画面之后是不是断掉的，同样问里层。
    func endingAfterPicture() async -> ContentSourceInterruption? { await inner.endingAfterPicture() }
    /// 「源自己在忙什么」也原样转给里层：不转的话用到的是协议的默认实现（不登记），界面永远收不到。
    func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        inner.observeActivity(onChange)
    }
    /// 显示设定同样转给里层：不转的话用到的是协议的默认实现（不理会）。
    func useDisplay(_ display: SourceDisplay) { inner.useDisplay(display) }
    /// 要不要接收端的麦克风、收麦克风的声音，也原样转给里层：不转的话用到的是协议的默认实现（不要、不理会），
    /// 手机里的语音助手和电话就听不到车里的人。
    func microphoneRequests() -> AsyncStream<MicrophoneRequest?> { inner.microphoneRequests() }
    func deliverMicrophoneAudio(_ audio: MicrophoneAudio) { inner.deliverMicrophoneAudio(audio) }
    func setSinkSuspended(_ suspended: Bool) async { await inner.setSinkSuspended(suspended) }
    var holdsSinkUntilWiFiReady: Bool { inner.holdsSinkUntilWiFiReady }
    func setVideoBackpressure(_ active: Bool) async { await inner.setVideoBackpressure(active) }
    /// 接收端的声音归不归它自己别的音源、对端把声音要回去了没有，也原样转给里层：不转的话用到的是协议的
    /// 默认实现（不理会、一个值都不出）。
    func setReceiverHoldsAudio(_ held: Bool) async { await inner.setReceiverHoldsAudio(held) }
    func audioReclaims() async -> AsyncStream<Void> { await inner.audioReclaims() }

    /// 上游流的迭代器只能由一个任务顺序使用；包起来让它可以被闭包带走。
    ///
    /// 不做成 actor：在 actor 里取下一帧要用 `next(isolation:)`，那是 iOS 18 / macOS 15 才有的，
    /// 而包的最低版本是 iOS 16 / macOS 13（Linux 上不查可用性，所以只有在苹果平台上编才报错）。
    /// 「顺序使用」由调用方保证：`next()` 只在下游那条流的 `unfolding` 闭包里调，下游按契约只有一个消费者，
    /// 上一次返回之后才会有下一次。
    private final class Upstream: @unchecked Sendable {
        private var iterator: AsyncStream<MediaFrame>.AsyncIterator

        init(_ stream: AsyncStream<MediaFrame>) {
            iterator = stream.makeAsyncIterator()
        }

        func next() async -> MediaFrame? {
            await iterator.next()
        }
    }
}

/// 内容源最近一次报的「自己在忙什么」。内容源在它自己的任务里报，问的人在别的任务里。
final class LatestSourceActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = SourceActivity.idle

    @discardableResult
    func set(_ activity: SourceActivity) -> Bool {
        lock.withLock {
            let previous = latest.isReconnectingWiFi
            latest = activity
            return previous
        }
    }

    var isReconnectingWiFi: Bool { lock.withLock { latest.isReconnectingWiFi } }
}

/// 先起的内容源以「再试也一样」的原因收了场、这一次投屏要当场结束的那一下（见 `EarlySource.endsTheCastForGood`）。
/// 说「该结束了」的在内容源那一头的任务里，等这一声的在投屏的那个任务里：谁先到都等得到，说几遍都只算一声。
///
/// 问内容源「为什么收场」也由它办（`ask`）：一个跟这一次投屏同生共死的任务挨个办交来的问话，这一次投屏收场
/// 时取消它、等它完（`settle`），之后再来的不办——问话的任务不比这一次投屏活得长。
///
/// 办问话的任务是造出来时就起好的，`ask` 只往它等着的队里送一件：不握锁，更不在锁里起任务
/// （遵循并发约定：持锁期间不启动非结构化任务或调用并发运行时）。
final class EarlyEnding: @unchecked Sendable {
    private typealias Question = @Sendable () async -> Void

    private let lock = NSLock()
    private var ended = false
    private let signal = AsyncStream<Never>.makeStream()
    private let questions: AsyncStream<Question>.Continuation
    private let asker: Task<Void, Never>

    init() {
        let (stream, questions) = AsyncStream<Question>.makeStream()
        self.questions = questions
        // 只拿着队、不拿着 `self`：这一个没人用了，队在 `deinit` 里收掉，它跟着结束。
        // 被取消之后队里还排着的不办，但要取出来丢掉（流被取消时已经排进去的照样会交出来）：留在队里的话，
        // 那一件拿着的东西（先起的内容源、编排器、这一个自己）就一直没人放。
        asker = Task {
            for await question in stream {
                if Task.isCancelled { continue }
                await question()
            }
        }
    }

    deinit {
        questions.finish()
    }

    /// 这一次投屏是不是被它叫停的。
    var endedTheCast: Bool { lock.withLock { ended } }

    /// 该结束了。
    func endTheCast() {
        lock.withLock { ended = true }
        signal.continuation.finish()
    }

    /// 等到「该结束了」那一声才返回（已经说过的当场返回）；所在任务被取消也返回。只给一处等。
    func untilTheCastShouldEnd() async {
        for await _ in signal.stream {}
    }

    /// 交一件 `work`（问内容源、再决定叫停还是放行）给办问话的那个任务，不等它办。收过场之后交来的不办。
    func ask(_ work: @escaping @Sendable () async -> Void) {
        questions.yield(work)
    }

    /// 这一次投屏收场了：正办着的那一件取消、等它完，还排着的不办；之后 `ask` 什么都不做。可以重复调。
    func settle() async {
        questions.finish()
        asker.cancel()
        await asker.value
    }
}

/// 一次投屏里内容源交出的第一帧画面（第一个带画面的视频单元）、第一包声音，各记一笔
/// （`cast.picture.first` / `cast.sound.first`）。
///
/// 编排器的「出画面」是内容源起来那一刻报的；画面到没到、起来之后多久到的，只有这里看得到——界面上的
/// 「正在投屏」就等这里的第一帧（`onFirstPicture`）。
/// 只记大小、是不是关键帧、声音的格式——不记帧的内容。
final class FirstMediaNotes: @unchecked Sendable {
    private let number: Int
    private let clock: any TimeSource
    private let notes: (any DiagnosticNotes)?
    private let lock = NSLock()
    private let onFirstPicture: (@Sendable () -> Void)?
    private var startedAt: Instant?
    private var sawPicture = false
    private var sawSound = false

    /// - Parameters:
    ///   - number: 控制器给这一次投屏的编号（和 `cast.start` / `cast.end` 里的 `n` 是同一个）。
    ///   - onFirstPicture: 第一帧画面经过时叫一声（在取帧的那个任务里叫，别在里面等）。
    init(
        number: Int, clock: any TimeSource, notes: (any DiagnosticNotes)?,
        onFirstPicture: (@Sendable () -> Void)? = nil
    ) {
        self.number = number
        self.clock = clock
        self.notes = notes
        self.onFirstPicture = onFirstPicture
    }

    /// 内容源的 `start` 返回了：之后的「多久」从这一刻算。
    func sourceStarted() {
        let now = clock.now()
        lock.withLock { if startedAt == nil { startedAt = now } }
    }

    /// 内容源交出过画面没有。
    var hasSeenPicture: Bool { lock.withLock { sawPicture } }

    /// 一个视频单元经过。第一个带画面的记一笔、叫一声；只带参数集的那种单元不算。
    func video(_ frame: VideoFrame) {
        // 每一帧都会问到这里：已经见过画面的只看一眼标记就走，不去读单元。
        guard !hasSeenPicture, Self.carriesPicture(frame) else { return }
        guard let after = firstTime(\.sawPicture) else { return }
        notes?.note(
            "cast.picture.first",
            [
                "n": "\(number)", "afterMs": "\(after)", "keyframe": "\(frame.keyframe)",
                "bytes": "\(frame.annexB.count)",
            ])
        onFirstPicture?()
    }

    /// 这个视频单元里有没有画面。只由参数集组成的没有：车载界面的接收端在画面口连上之后先交这么一个
    /// 单元，图像随后才到（也可能不到）。别的都算有——带片的、带别的单元的、读不出单元的——宁可早算，
    /// 不让一种没见过的码流永远等不到「第一帧」。
    static func carriesPicture(_ frame: VideoFrame) -> Bool {
        // 空的单元里什么都没有。
        guard !frame.annexB.isEmpty else { return false }
        guard let summary = try? NALInspector.summarize(frame.annexB, codec: frame.codec) else { return true }
        return !summary.others.isEmpty || summary.parameterSets.isEmpty
    }

    func sound(_ frame: AudioFrame) {
        guard let after = firstTime(\.sawSound) else { return }
        notes?.note(
            "cast.sound.first",
            [
                "n": "\(number)", "afterMs": "\(after)", "encoding": "\(frame.encoding)",
                "rate": "\(frame.sampleRate)", "channels": "\(frame.channels)",
            ])
    }

    /// 这一种是不是头一回；是的话返回距内容源起来过了多少毫秒。每一帧都会问到这里，所以不是头一回时
    /// 只看一眼标记就走，不读时钟。
    private func firstTime(_ seen: ReferenceWritableKeyPath<FirstMediaNotes, Bool>) -> Int64? {
        let (first, started) = lock.withLock { () -> (Bool, Instant?) in
            guard !self[keyPath: seen] else { return (false, nil) }
            self[keyPath: seen] = true
            return (true, startedAt)
        }
        guard first else { return nil }
        let now = clock.now()
        return (now.nanos - (started ?? now).nanos) / 1_000_000
    }
}

/// 接收端说「画面该是这么大」（车机浏览器报观众那块屏的像素）时，这一次投屏认哪个像素：返回内容源画得了的
/// 那一个；nil 是没有画得了的，维持现在的尺寸。
typealias PictureFit = @Sendable (_ width: Int, _ height: Int) -> (width: Int, height: Int)?

/// 按这一次投屏收紧接收端。
enum CastPipeline {
    /// 分辨率上限只对自己定尺寸的接收端有效；车机指定尺寸的（亿连）原样用。帧率上限对谁都有效。
    /// - Parameters:
    ///   - sourceProvidesAudio: 这一次投屏的内容源出不出声音。
    ///   - leavesAudioToThePhone: 这一遍开投时「投屏时传输声音」关着，声音留给手机自己走：这时有事要办的接收端
    ///     （`AudioLeftToPhoneAware`，亿连要请车机切到蓝牙音乐）换成它知道这件事的那一份；别的接收端原样。
    ///   - startingAt: 这台接收端上次出画面时的像素。画面多大可以由上层指定的接收端（`PictureSizeAdoptable`）
    ///     从它起步；别的接收端不理会。先收紧上限、再指定：超过上限的它自己不认。
    ///   - fit: 接收端中途说「画面该是这么大」时怎么认（见 `PictureFit`）；nil 是原样照办。只对
    ///     `PictureSizeAdoptable` 的接收端用，别的接收端给了也不用。
    static func limited(
        _ sink: any ProjectionSink, by settings: CastSettings, sourceProvidesAudio: Bool,
        leavesAudioToThePhone: Bool = false,
        startingAt pixels: (width: Int, height: Int)? = nil, fit: PictureFit? = nil
    ) -> any ProjectionSink {
        var target = sink
        if leavesAudioToThePhone, let aware = sink as? any AudioLeftToPhoneAware {
            target = aware.leavingAudioToThePhone()
        }
        // 认像素只对「画面多大由我们定」的接收端：尺寸由车机指定的（亿连）说多大就得是多大，差一个像素它的
        // 首帧校验就拒收。
        return TailoredSink(
            inner: sized(target, by: settings, startingAt: pixels), maxFrameRate: settings.maxFrameRate,
            sourceProvidesAudio: sourceProvidesAudio, fit: sink is any PictureSizeAdoptable ? fit : nil)
    }

    /// 尺寸这一样：先按「分辨率上限」收紧，再从记着的像素起步（认这个的接收端才认）。
    private static func sized(
        _ sink: any ProjectionSink, by settings: CastSettings, startingAt pixels: (width: Int, height: Int)?
    ) -> any ProjectionSink {
        var target = sink
        if let box = settings.resolution.box, let adjustable = sink as? any ResolutionLimitable {
            target = adjustable.limitingResolution(maxWidth: box.width, maxHeight: box.height)
        }
        if let pixels, let adoptable = target as? any PictureSizeAdoptable {
            target = adoptable.adoptingPictureSize(width: pixels.width, height: pixels.height)
        }
        return target
    }

    /// 车载界面这一类内容源（画面是手机画的、中途换不了尺寸）认像素的办法：
    /// - 这台接收端的「屏幕 DPI」是自动：认「不超过说的那么大、手机又正好按它直接画」的最大的像素
    ///   （`InterfaceSizing.pixelSize`）；没有这样的（太矮、竖着的）不认。
    /// - 配了 DPI（或者调试参数直接填了毫米）：屏幕多少像素就要多少，取成偶数原样认——手机拿它怎么画不归我们管。
    ///   只有太矮的不认（`shortestPhoneDrawnHeight`；「自动」那一种的算法自己就不认它们）。
    /// - 竖着的一律不认：车载界面竖着怎么画没人见过。
    ///
    /// 每问一次记一笔 `cast.picture.fit`（认了哪个，或者没认——没认就是页面自己在缩）。
    static func phoneDrawnFit(
        for choice: InterfaceSizeChoice?, number: Int, notes: (any DiagnosticNotes)?
    ) -> PictureFit {
        { width, height in
            let fitted = phoneDrawnSize(near: width, height: height, for: choice)
            var fields: [DiagnosticNote.Field] = [
                .init("n", "\(number)"), .init("asked", "\(width)x\(height)"),
            ]
            if let fitted {
                fields.append(.init("outcome", "fitted"))
                fields.append(.init("to", "\(fitted.width)x\(fitted.height)"))
            } else {
                fields.append(.init("outcome", "kept"))
            }
            notes?.record(DiagnosticNote(topic: "cast.picture.fit", fields: fields))
            return fitted
        }
    }

    /// 车载界面的画面最矮认到这么多像素：手机最小的画布是 240 点高，用 2 倍图画也要 480 像素。比它矮的
    /// 手机没有直接画的办法，内容源那头还会把太小的尺寸拉回去——认了只会白白重来一次。
    static let shortestPhoneDrawnHeight = 480

    static func phoneDrawnSize(
        near width: Int, height: Int, for choice: InterfaceSizeChoice?
    ) -> (width: Int, height: Int)? {
        guard width > 1, height > 1, width >= height else { return nil }
        switch choice {
        case .dotsPerInch?, .physicalWidth?:
            let size = (width: width - width % 2, height: height - height % 2)
            return size.height >= shortestPhoneDrawnHeight ? size : nil
        case nil:
            let size = InterfaceSizing.pixelSize(near: width, height: height, for: nil)
            let exact = InterfaceSizing.resolve(nil, width: size.width, height: size.height)
                .isPixelExact(width: size.width, height: size.height)
            return exact ? size : nil
        }
    }

    /// 还没连上接收端时，估这种接收端多半会谈成什么画面格式：它的能力（先照 `limited` 的收法按设置收紧）
    /// 和内容源的能力取交集。谈不拢为 nil。
    ///
    /// 尺寸自己定的接收端（车机浏览器不另外指定时）估得准；尺寸由对端定的（亿连车机报它那块屏多大）估不准。
    /// 只在没有记着的格式、又非得让内容源先起来的时候用（一开始就没有网络），估错了先起的那一个重起一次。
    static func likelyFormat(
        of sink: any ProjectionSink, with source: SourceCapabilities, by settings: CastSettings,
        startingAt pixels: (width: Int, height: Int)? = nil
    ) -> NegotiatedFormat? {
        let target = sized(sink, by: settings, startingAt: pixels)
        guard let format = try? FormatNegotiator.negotiate(source: source, sink: target.capabilities) else {
            return nil
        }
        return settings.limitingFrameRate(of: format)
    }
}

/// 给接收端套一层，把会话的协商结果按这一次投屏收紧之后再交给编排器和源：
/// - 帧率高于上限时按上限报，尺寸与编码不动。对任何接收端都成立——源少出几帧不违反任何协议。
/// - 「带不带声音」要两头都点头：接收端收声音、这一次的源也出声音。接收端自己不知道源有没有声音，
///   不在这里相与的话，没有声音的源会被显示成带声音、排查也跟着说错。
///
/// 别的一律原样转给里层，包括声音的三样（状态、停、恢复）——不转的话用到的是协议的默认实现，等于没有。
struct TailoredSink: ProjectionSink {
    let inner: any ProjectionSink
    let maxFrameRate: Int
    let sourceProvidesAudio: Bool
    /// 接收端中途说「画面该是这么大」时怎么认（见 `PictureFit`）。nil：原样照办。
    var fit: PictureFit?

    var id: SinkID { inner.id }
    var capabilities: SinkCapabilities { inner.capabilities }
    var wantsGoodbyeBeforeLinkLoss: Bool { inner.wantsGoodbyeBeforeLinkLoss }

    func castBegins() { inner.castBegins() }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        inner.peerEvents(env: env)
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let session = try await inner.connect(to: peer, env: env)
        let start = Session.tailored(
            session.negotiated, maxFrameRate: maxFrameRate, sourceProvidesAudio: sourceProvidesAudio)
        return Session(
            inner: session, maxFrameRate: maxFrameRate, sourceProvidesAudio: sourceProvidesAudio,
            fitted: fit.map { FittedFormat(start: start, fit: $0) })
    }

    private struct Session: SinkSession {
        let inner: any SinkSession
        let maxFrameRate: Int
        let sourceProvidesAudio: Bool
        /// 要认像素的会话：它此刻认下的格式和认的办法。不认像素为 nil。
        let fitted: FittedFormat?

        /// 编排器收到格式变化的通知之后读的是它（不是通知里带的值），所以认像素的会话这里给的是认下的那个，
        /// 不是里层说的那个。
        var negotiated: NegotiatedFormat { fitted?.current ?? tailored(inner.negotiated) }

        /// 里层每报一次格式，收紧之后再报出去；收紧完和上一次报的一样就不报（比如帧率本来就压在上限上，
        /// 接收端只是在上限之上改了帧率）——每报一次，源都要清队、重出关键帧，画面会顿一下。
        ///
        /// 要认像素的：里层要的尺寸先认成内容源画得了的那一个，没有画得了的就维持现在的尺寸；认完和这条
        /// 会话此刻的格式一样就不报——订阅时先到的那个当前值、观众连上来报的还是这条会话起步的尺寸，都是
        /// 这样压下的（内容源换不了尺寸的话，报一次就是整条重来一次）。
        var formatChanges: AsyncStream<NegotiatedFormat> {
            guard let fitted else {
                let formats = TailoredFormats(inner.formatChanges) { self.tailored($0) }
                return AsyncStream(unfolding: { await formats.next() })
            }
            let (inner, session) = (self.inner, self)
            let formats = TailoredFormats(inner.formatChanges, reported: fitted.current) { _ in
                // 照约定，通知到的时候里层的 `negotiated` 已经是新的：接连改了几次的，办最后那一个。
                fitted.adopt(session.tailored(inner.negotiated))
            }
            return AsyncStream(unfolding: { await formats.next() })
        }

        private func tailored(_ format: NegotiatedFormat) -> NegotiatedFormat {
            Self.tailored(format, maxFrameRate: maxFrameRate, sourceProvidesAudio: sourceProvidesAudio)
        }

        static func tailored(
            _ format: NegotiatedFormat, maxFrameRate: Int, sourceProvidesAudio: Bool
        ) -> NegotiatedFormat {
            NegotiatedFormat(
                width: format.width, height: format.height, fps: min(format.fps, max(1, maxFrameRate)),
                videoCodec: format.videoCodec, hasAudio: format.hasAudio && sourceProvidesAudio)
        }

        var inputEvents: AsyncStream<InputEvent> { inner.inputEvents }
        func send(_ frame: MediaFrame) async throws { try await inner.send(frame) }
        func closed() async { await inner.closed() }
        var audioOutputChanges: AsyncStream<SinkAudioOutput> { inner.audioOutputChanges }
        var presenceChanges: AsyncStream<SinkPresence> { inner.presenceChanges }
        var terminalFailure: (any Error)? { inner.terminalFailure }
        var pullStats: SinkPullStats? { inner.pullStats }
        var liveStats: SinkLiveStats? { inner.liveStats }
        var receiverHasMicrophone: Bool? { inner.receiverHasMicrophone }
        var receiverIdentity: String? { inner.receiverIdentity }
        var paceChanges: AsyncStream<SinkPace> { inner.paceChanges }
        var videoPressureChanges: AsyncStream<Bool> { inner.videoPressureChanges }
        func pauseAudio() async { await inner.pauseAudio() }
        func displaceAudio() async { await inner.displaceAudio() }
        func resumeAudio() async { await inner.resumeAudio() }
        /// 麦克风的两样原样转给里层：不转的话用到的是协议的默认实现，等于这台接收端没有麦克风。
        func startMicrophone(sampleRate: Int) async -> AsyncStream<Data>? {
            await inner.startMicrophone(sampleRate: sampleRate)
        }
        func stopMicrophone() async { await inner.stopMicrophone() }
        func teardown() async { await inner.teardown() }
    }

    /// 一条「格式变化」的订阅：里层的流加上上一次报出去的格式。迭代器只能由一个任务顺序使用；
    /// 和 `MeteredSource.Upstream` 一样不做成 actor，「顺序使用」由那条流只有一个消费者来保证。
    /// 认像素的会话此刻认下的格式。里层说「画面该是这么大」时，尺寸先认成内容源画得了的那一个（认不了的
    /// 维持现在的尺寸），别的几样（帧率、编码、带不带声音）照里层的。
    private final class FittedFormat: @unchecked Sendable {
        private let lock = NSLock()
        private var format: NegotiatedFormat
        /// 上一次拿去问「画不画得了」的尺寸。
        private var asked: (width: Int, height: Int)?
        private let fit: PictureFit

        init(start: NegotiatedFormat, fit: @escaping PictureFit) {
            format = start
            self.fit = fit
        }

        var current: NegotiatedFormat { lock.withLock { format } }

        /// 里层现在要 `wanted`：认下来，返回认下的格式（和先前一样的话就是先前那个）。只有一个任务顺序调。
        ///
        /// 不去问「画不画得了」的两种：要的就是现在用着的尺寸；要的和上一次问过的是同一个尺寸（接连来了
        /// 几个通知、办的都是最后那一个时就是这样——问过了，答案也用上了）。
        func adopt(_ wanted: NegotiatedFormat) -> NegotiatedFormat {
            let (before, last) = lock.withLock { (format, asked) }
            var size = (width: before.width, height: before.height)
            let isCurrent = wanted.width == before.width && wanted.height == before.height
            let askedAlready = last.map { $0.width == wanted.width && $0.height == wanted.height } ?? false
            if !isCurrent, !askedAlready { size = fit(wanted.width, wanted.height) ?? size }
            let adopted = NegotiatedFormat(
                width: size.width, height: size.height, fps: wanted.fps, videoCodec: wanted.videoCodec,
                hasAudio: wanted.hasAudio)
            lock.withLock {
                format = adopted
                asked = (wanted.width, wanted.height)
            }
            return adopted
        }
    }

    private final class TailoredFormats: @unchecked Sendable {
        private var iterator: AsyncStream<NegotiatedFormat>.AsyncIterator
        private let tailor: @Sendable (NegotiatedFormat) -> NegotiatedFormat
        private var reported: NegotiatedFormat?

        /// - Parameters:
        ///   - reported: 当成「上一次报出去的」那个格式：头一次报的和它一样也不报。nil 是头一次一定报。
        ///   - tailor: 收紧一个格式。
        init(
            _ stream: AsyncStream<NegotiatedFormat>, reported: NegotiatedFormat? = nil,
            tailor: @escaping @Sendable (NegotiatedFormat) -> NegotiatedFormat
        ) {
            iterator = stream.makeAsyncIterator()
            self.reported = reported
            self.tailor = tailor
        }

        func next() async -> NegotiatedFormat? {
            while let format = await iterator.next() {
                let tailored = tailor(format)
                if tailored != reported {
                    reported = tailored
                    return tailored
                }
            }
            return nil
        }
    }
}
