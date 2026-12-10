import CastLinkCore
import CastLinkPorts
import Foundation

/// 让「启动之后画面才来」的内容源（车载界面）先于接收端起来。
///
/// 平常的次序是先连接收端、谈成画面格式、再起内容源。车载界面的源起来之后还要请手机的系统来连，那一步
/// 不必等车机：同一台车机每次要的画面格式是固定的，记着上次谈成的，这一次就按它先把内容源起起来，
/// 同时照常去连接收端。
/// - 接收端连上、要的画面和先起用的一样（宽、高、编码、帧率）：已经在跑的这一个接上去。接上之前出的帧丢掉、
///   不攒；接上的那一刻向内容源要一个关键帧，带画面的关键帧到之前的增量帧也不发（接收端解不了）。
/// - 不一样，或者先起的这一个没起来，或者它在接上之前自己结束了：停掉它，照平常的次序新起一个。
///   所以先起只会更快，不会比平常差。
/// - 例外：它没起来 / 结束的原因是「再试也一样」的那两种（车机热点名称不是手机连着的那个、密码多半
///   不对，见 `endsTheCastForGood`）——不新起：新起的那一个只会再把手机踢下网一次、再等一遍，换来同一个
///   结果。编排器拿到的是一条已经结束的帧流，这一次投屏以内容源说的那个原因收场。
///
/// 对编排器来说它就是一个内容源：`start` 被调的那一刻就是「接上」。
///
/// 接收端换了格式、控制器重新开始的那一次不走这里：重连之后接收端要的不一定就是它刚换成的那个
/// （跟着观众窗口定尺寸的接收页，重连的那一刻又回到默认尺寸），按它先起会白起一通。
final class EarlySource: ProjectionSource, @unchecked Sendable {
    let id: SourceID
    let capabilities: SourceCapabilities

    private let make: @Sendable () -> any ProjectionSource
    private let format: NegotiatedFormat
    private let basis: Basis
    private let number: Int
    private let clock: any TimeSource
    private let notes: (any DiagnosticNotes)?
    /// 先起的那一个以「再试也一样」的原因（Wi‑Fi 名称对不上、密码多半不对）收了场，这一次投屏就到此为止、
    /// 不新起一个——平常是这样（见 `endsTheCastForGood`）。蓝牙一键开投的那一次给 false：那条路上 Wi‑Fi 是
    /// 车机刚给的、不是用户填的，先起的那一个早早判了「对不上」多半只是车机的热点起得慢；编排器来接的时候
    /// 手机已经在车机的网上、车机也找到了，这时放弃等于把已经连上的这一次判成失败。
    /// 给 false 就照别的原因一样新起一个；那一次等多久由控制器自己的时限管。
    private let givesUpOnWiFiEnding: Bool

    private let lock = NSLock()
    /// 现在用的那一个内容源：先起的，或者没接成之后新起的。回注、换格式、喊停都找它。
    private var current: any ProjectionSource
    /// 先起的那一趟。接上之后也留着：喊停时要取消它手里的那次取帧。没接成、新起了一个之后为 nil。
    private var early: EarlyRun?
    /// 编排器已经调过 `start`。
    private var attached = false
    private var stopped = false
    private var listener: (@Sendable (SourceActivity) -> Void)?
    private var onEarlyStart: (@Sendable () -> Void)?
    private var onEarlyStep: (@Sendable (EarlyStep) -> Void)?

    /// 先起的那一趟、接上之前走到的一步（见 `whenEarlyRunMoves`）。
    enum EarlyStep: Sendable, Equatable {
        /// 内容源的 `start` 返回了：起来了。
        case started
        /// 内容源的 `start` 抛了错：没起来。
        case failed
        /// 起来之后、接上之前，它的帧流自己结束了。
        case ended
    }

    /// 先起用的画面格式是哪来的。
    enum Basis: String, Sendable {
        /// 这台接收端上次出画面时谈成的。
        case remembered
        /// 没有记着的，按这种接收端多半会谈成的估的（一开始就没有网络时才这样先起）。
        case guess
    }

    /// - Parameters:
    ///   - first: 已经建好的那一个内容源（先起的就是它）。
    ///   - make: 再建一个：没接成的时候新起的那一个从这里来。
    ///   - format: 先起用的画面格式。
    ///   - basis: 这个格式是哪来的（只进记录）。
    ///   - number: 控制器给这一次投屏的编号（和 `cast.start` 里的 `n` 是同一个）。
    ///   - givesUpOnWiFiEnding: 先起的那一个以 Wi‑Fi 对不上的那两种原因收场时，这一次投屏是不是到此为止
    ///     （蓝牙一键开投的那一次给 false，见这个属性的说明）。
    init(
        first: any ProjectionSource, make: @escaping @Sendable () -> any ProjectionSource,
        format: NegotiatedFormat, basis: Basis = .remembered, number: Int, clock: any TimeSource,
        notes: (any DiagnosticNotes)?, givesUpOnWiFiEnding: Bool = true
    ) {
        id = first.id
        capabilities = first.capabilities
        current = first
        self.make = make
        self.format = format
        self.basis = basis
        self.number = number
        self.clock = clock
        self.notes = notes
        self.givesUpOnWiFiEnding = givesUpOnWiFiEnding
    }

    /// 先起的那一个的 `start` 返回时叫一声（在它自己的任务里叫，别在里面等）。`begin` 之前登记。
    func whenStartedEarly(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { onEarlyStart = handler }
    }

    /// 先起的那一趟在接上之前每走到一步叫一声（在它自己的任务里叫，别在里面等）。`begin` 之前登记。
    /// 被喊停之后的不叫。
    func whenEarlyRunMoves(_ handler: @escaping @Sendable (EarlyStep) -> Void) {
        lock.withLock { onEarlyStep = handler }
    }

    /// 编排器已经来接过（用例等它，好让「喊停」落在接到一半的时候）。
    var hasBeenAttached: Bool { lock.withLock { attached } }

    /// 接上之后编排器已经来取过帧（用例等它，好让「取消」落在取到一半的时候）。
    var hasBeenPulled: Bool { lock.withLock { early }?.hasHandedOver ?? false }

    /// 先起的那一个的帧流在接上之前已经自己结束了（用例等它，好让「接上」落在结束之后）。
    var earlyRunHasEnded: Bool { lock.withLock { early }?.hasEnded ?? false }

    /// 先起的那一个以这个原因收了场，这一次投屏就到此为止（不新起一个再试）：再试也是同样的结果，而每试
    /// 一次手机都被带离现在的网络一次。别的原因（手机没来连……）可能只是一时的，照旧新起一个。
    static func endsTheCastForGood(_ ending: ContentSourceEnding?) -> Bool {
        switch ending {
        case .wifiNameMismatch?, .wifiCredentialsFailed?, .wifiRejoinTimedOut?,
            .wifiRejoinedWithoutConnection?:
            return true
        default: return false
        }
    }

    /// 问先起的那一个为什么没出画面就结束了。限时：源该按已经记下的状态立刻答，到点没答就当它不知道。
    private func answer(of run: EarlyRun) async -> ContentSourceEnding? {
        let source = run.source
        let limit = CastController.sourceEndingAnswerLimit
        let answered = try? await clock.withDeadline(limit, "先起的内容源说明为什么结束") {
            await source.endingBeforeFirstPicture()
        }
        return answered ?? nil
    }

    /// 先起的那一个（接上之前）没起来、或者自己结束了：它是不是以「再试也一样」的原因收的场。控制器在
    /// 它走到这一步时问（见 `whenEarlyRunMoves`），是的话当场结束这一次投屏、不再去连接收端。
    func earlyRunHasEndedForGood() async -> Bool {
        guard givesUpOnWiFiEnding, let run = lock.withLock({ attached ? nil : early }) else { return false }
        return Self.endsTheCastForGood(await answer(of: run))
    }

    /// 先起的那一个没起来、或者接上之前自己结束了：它说的原因是不是「再试也一样」的那两种。是的话记一笔，
    /// 之后不新起。不因此放弃的那一种投屏（`givesUpOnWiFiEnding` 是 false）一律答「不是」，连问都不问。
    private func earlyRunEndedForGood(_ run: EarlyRun, how: String) async -> Bool {
        guard givesUpOnWiFiEnding else { return false }
        let ending = await answer(of: run)
        guard Self.endsTheCastForGood(ending), let ending else { return false }
        notes?.note(
            "cast.source.attach",
            [
                "n": "\(number)", "outcome": "gave_up", "reason": how, "ending": "\(ending)",
                "earlyMs": Self.millis(from: run.startedAt, to: clock.now()),
            ])
        return true
    }

    /// 宽、高、编码、帧率都一样才接得上；带不带声音不一样不要紧。
    ///
    /// 帧率也要一样：车载界面的帧率是启动那一刻报给手机的，中途改不了（`reformat` 返回 false）。帧率不一样
    /// 还接上去，内容源就一直按先起时的帧率出——设置里刚调的帧率上限这一次不作数，界面上写的帧率也是错的。
    static func fits(_ early: NegotiatedFormat, _ wanted: NegotiatedFormat) -> Bool {
        early.width == wanted.width && early.height == wanted.height && early.videoCodec == wanted.videoCodec
            && early.fps == wanted.fps
    }

    private static func text(_ format: NegotiatedFormat) -> String {
        "\(format.width)x\(format.height)@\(format.fps) \(format.videoCodec)"
    }

    /// 把内容源先起起来。马上返回：起没起来、出了多少帧都不等。喊过停、已经起过、编排器已经来过，
    /// 都什么也不做。
    func begin(env: RuntimeEnv) {
        let now = clock.now()
        let (started, onStarted, onStep) = lock.withLock {
            () -> (EarlyRun?, (@Sendable () -> Void)?, (@Sendable (EarlyStep) -> Void)?) in
            guard !stopped, !attached, early == nil else { return (nil, nil, nil) }
            let run = EarlyRun(source: current, startedAt: now)
            early = run
            return (run, onEarlyStart, onEarlyStep)
        }
        guard let run = started else { return }
        notes?.note(
            "cast.source.early",
            [
                "n": "\(number)", "width": "\(format.width)", "height": "\(format.height)",
                "fps": "\(format.fps)", "codec": "\(format.videoCodec)", "basis": basis.rawValue,
            ])
        run.begin(format: format, env: env, onStarted: onStarted, onStep: onStep)
    }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let (run, source, alreadyStopped) = lock.withLock {
            () -> (EarlyRun?, any ProjectionSource, Bool) in
            defer { attached = true }
            return (attached ? nil : early, current, stopped)
        }
        // 没有先起：就是里面那个源自己的事。
        guard let run else { return try await source.start(prefer: prefer, env: env) }
        // 先起的那一个已经被喊停了：不接，也不新起。
        if alreadyStopped { throw CancellationError() }
        guard Self.fits(format, prefer) else {
            return try await startOver(run, reason: "format", wanted: prefer, env: env)
        }
        if let failure = await run.startFailure() {
            if await earlyRunEndedForGood(run, how: "failed") { return AsyncStream { $0.finish() } }
            return try await startOver(run, reason: "failed", error: failure, wanted: prefer, env: env)
        }
        let attachedAt = clock.now()
        let (number, clock, notes) = (self.number, self.clock, self.notes)
        let dropped = run.beginDelivering { skipped in
            notes?.note(
                "cast.source.keyframe",
                [
                    "n": "\(number)", "skipped": "\(skipped)",
                    "afterMs": "\((clock.now().nanos - attachedAt.nanos) / 1_000_000)",
                ])
        }
        guard let dropped else {
            if await earlyRunEndedForGood(run, how: "ended") { return AsyncStream { $0.finish() } }
            return try await startOver(run, reason: "ended", wanted: prefer, env: env)
        }
        // 等它起来的工夫里被喊停了：不接了（停它的事喊停的那一头已经做了）。
        if isStopped || Task.isCancelled { throw CancellationError() }
        notes?.note(
            "cast.source.attach",
            [
                "n": "\(number)", "outcome": "joined",
                "earlyMs": Self.millis(from: run.startedAt, to: attachedAt),
                "dropped": "\(dropped.video)", "droppedAudio": "\(dropped.audio)",
            ])
        // 带不带声音和先起用的不一样：让它跟一下。跟不了就照旧出，画面那一路是一样的。
        if format != prefer { _ = await source.reformat(to: prefer) }
        await source.inject(.keyframeRequest)
        return AsyncStream(unfolding: { await run.next() })
    }

    /// 先起的那一个用不上：停掉它，照平常的次序新起一个。
    private func startOver(
        _ run: EarlyRun, reason: String, error: (any Error)? = nil, wanted: NegotiatedFormat, env: RuntimeEnv
    ) async throws -> AsyncStream<MediaFrame> {
        let dropped = run.dropped
        let stoppedAt = clock.now()
        await run.stop()
        // 这期间被喊停了：新的不建、不起（也不算「换了一个」，不记）。
        if isStopped || Task.isCancelled { throw CancellationError() }
        var fields: [DiagnosticNote.Field] = [
            .init("n", "\(number)"), .init("outcome", "restarted"), .init("reason", reason),
            .init("earlyMs", Self.millis(from: run.startedAt, to: stoppedAt)),
            .init("dropped", "\(dropped.video)"), .init("droppedAudio", "\(dropped.audio)"),
            .init("from", Self.text(format)), .init("to", Self.text(wanted)),
        ]
        if let error { fields.append(.init("error", ErrorDigest.of(error))) }
        notes?.record(DiagnosticNote(topic: "cast.source.attach", fields: fields))
        let fresh = make()
        let (listener, stoppedMeanwhile) = lock.withLock {
            () -> ((@Sendable (SourceActivity) -> Void)?, Bool) in
            if !stopped {
                current = fresh
                early = nil
            }
            return (self.listener, stopped)
        }
        // 建它的那一下被喊停了：它还没起，不用停。
        if stoppedMeanwhile { throw CancellationError() }
        if let listener {
            // 先起的那一个报过的（正在重新连 Wi‑Fi）跟着它一起作废。
            listener(.idle)
            fresh.observeActivity(listener)
        }
        let stream = try await fresh.start(prefer: wanted, env: env)
        if isStopped || Task.isCancelled {
            await fresh.stop()
            throw CancellationError()
        }
        return stream
    }

    /// 被喊过停。
    private var isStopped: Bool { lock.withLock { stopped } }

    private static func millis(from start: Instant, to end: Instant) -> String {
        "\((end.nanos - start.nanos) / 1_000_000)"
    }

    func inject(_ event: InputEvent) async {
        await lock.withLock { current }.inject(event)
    }

    func reformat(to format: NegotiatedFormat) async -> Bool {
        await lock.withLock { current }.reformat(to: format)
    }

    /// 可以重复调、可以几处同时调：每一次都把此刻在用的那一个停掉（先起的那一趟连同它手里的那次取帧）。
    func stop() async {
        let (run, source) = lock.withLock { () -> (EarlyRun?, any ProjectionSource) in
            stopped = true
            return (early, current)
        }
        if let run {
            await run.stop()
        } else {
            await source.stop()
        }
    }

    func endingBeforeFirstPicture() async -> ContentSourceEnding? {
        await lock.withLock { current }.endingBeforeFirstPicture()
    }

    func endingAfterPicture() async -> ContentSourceInterruption? {
        await lock.withLock { current }.endingAfterPicture()
    }

    func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        let source = lock.withLock { () -> any ProjectionSource in
            listener = onChange
            return current
        }
        source.observeActivity(onChange)
    }

    /// 显示设定转给此刻在用的那一个：不转的话用到的是协议的默认实现（不理会）。平常没有人从上面给——每个
    /// 内容源启动之前，包在它外面的那一层（`SizedSource`）自己按像素算好交过去。
    func useDisplay(_ display: SourceDisplay) {
        lock.withLock { current }.useDisplay(display)
    }

    /// 要不要接收端的麦克风：问此刻在用的那一个。编排器在 `start` 返回之后才来订，那时用的是哪一个已经定了
    /// （先起的那一个，或者没接成之后新起的）。先起、还没接上的那一段没有人订；接上之后订到的第一下就是
    /// 当前值，不会漏。
    func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        lock.withLock { current }.microphoneRequests()
    }

    func deliverMicrophoneAudio(_ audio: MicrophoneAudio) {
        lock.withLock { current }.deliverMicrophoneAudio(audio)
    }

    func setSinkSuspended(_ suspended: Bool) async {
        let target = lock.withLock { current }
        await target.setSinkSuspended(suspended)
    }

    var holdsSinkUntilWiFiReady: Bool {
        lock.withLock { current }.holdsSinkUntilWiFiReady
    }

    func setVideoBackpressure(_ active: Bool) async {
        let target = lock.withLock { current }
        await target.setVideoBackpressure(active)
    }

    /// 接收端的声音归不归它自己别的音源：告诉此刻在用的那一个。对端把声音要回去了没有，也听它的——编排器在
    /// `start` 返回之后才来订，那时用的是哪一个已经定了（和麦克风一样）。
    func setReceiverHoldsAudio(_ held: Bool) async {
        let target = lock.withLock { current }
        await target.setReceiverHoldsAudio(held)
    }

    func audioReclaims() async -> AsyncStream<Void> {
        let target = lock.withLock { current }
        return await target.audioReclaims()
    }
}

/// 先起的那一趟：把内容源起起来，接上之前把它出的帧取走丢掉，接上之后把帧交给编排器。
///
/// 丢帧的是一个任务，它一帧一帧向内容源取；接上的那一刻它手里正等着的那一帧归编排器，它交出这一帧就退场，
/// 之后编排器自己向内容源取——和没有先起时一样是「下游取一帧才向上游要一帧」，内容源自己的背压照旧生效。
private final class EarlyRun: @unchecked Sendable {
    let source: any ProjectionSource
    let startedAt: Instant

    private let lock = NSLock()
    private var starting: Task<(any Error)?, Never>?
    private var draining: Task<MediaFrame?, Never>?
    private var frames: FrameIterator?
    private var stopped = false
    private var delivering = false
    private var endedEarly = false
    private var handedOver = false
    private var droppedVideo = 0
    private var droppedAudio = 0
    private var awaitingKeyframe = true
    private var skipped = 0
    private var onKeyframe: (@Sendable (Int) -> Void)?

    init(source: any ProjectionSource, startedAt: Instant) {
        self.source = source
        self.startedAt = startedAt
    }

    func begin(
        format: NegotiatedFormat, env: RuntimeEnv, onStarted: (@Sendable () -> Void)?,
        onStep: (@Sendable (EarlySource.EarlyStep) -> Void)? = nil
    ) {
        guard !lock.withLock({ stopped }) else { return }
        let source = self.source
        let starting = Task { () -> (any Error)? in
            guard !self.lock.withLock({ self.stopped }) else { return CancellationError() }
            do {
                let stream = try await source.start(prefer: format, env: env)
                let stoppedMeanwhile = self.lock.withLock { () -> Bool in
                    if self.stopped { return true }
                    self.frames = FrameIterator(stream)
                    return false
                }
                if stoppedMeanwhile {
                    await source.stop()
                    return CancellationError()
                }
                onStarted?()
                onStep?(.started)
                return nil
            } catch {
                if !self.lock.withLock({ self.stopped }) { onStep?(.failed) }
                return error
            }
        }
        let draining = Task { () -> MediaFrame? in
            _ = await starting.value
            guard let frames = self.lock.withLock({ self.stopped ? nil : self.frames }) else {
                return nil
            }
            while true {
                let frame = await frames.next()
                if self.drops(frame) { continue }
                if frame == nil, self.lock.withLock({ self.endedEarly && !self.stopped }) { onStep?(.ended) }
                return frame
            }
        }
        let cancelNow = lock.withLock { () -> Bool in
            if stopped { return true }
            self.starting = starting
            self.draining = draining
            return false
        }
        if cancelNow {
            starting.cancel()
            draining.cancel()
        }
    }

    /// 接上之前到手的这一帧丢不丢。接上之后到手的、帧流结束的那一下，都不丢（交给等着的那一头）。
    private func drops(_ frame: MediaFrame?) -> Bool {
        lock.withLock {
            if delivering { return false }
            guard let frame else {
                endedEarly = true
                return false
            }
            switch frame {
            case .video: droppedVideo += 1
            case .audio: droppedAudio += 1
            case .meta: break
            }
            return true
        }
    }

    /// 到此刻为止丢了多少帧。
    var dropped: (video: Int, audio: Int) { lock.withLock { (droppedVideo, droppedAudio) } }
    /// 帧流在接上之前已经自己结束了。
    var hasEnded: Bool { lock.withLock { endedEarly } }
    /// 接上之后编排器已经来取过帧。
    var hasHandedOver: Bool { lock.withLock { handedOver } }

    /// 等内容源的 `start` 有结果：没起来的话给出它抛的错。等的那一头被取消（这一次投屏在收场）时，先起的
    /// 这一趟也不用起了：让它的 `start` 一起取消，等的人不必等到它自己返回。
    func startFailure() async -> (any Error)? {
        guard let starting = lock.withLock({ starting }) else { return nil }
        return await withTaskCancellationHandler {
            await starting.value
        } onCancel: {
            starting.cancel()
        }
    }

    /// 从这一刻起到手的帧不再丢，返回这之前丢了多少。帧流在这之前已经自己结束了的话返回 nil。
    /// - Parameter onKeyframe: 之后第一个带画面的关键帧放行时叫一声，给的是它之前没发的画面帧数。
    func beginDelivering(onKeyframe: @escaping @Sendable (Int) -> Void) -> (video: Int, audio: Int)? {
        lock.withLock {
            guard !endedEarly else { return nil }
            delivering = true
            self.onKeyframe = onKeyframe
            return (droppedVideo, droppedAudio)
        }
    }

    /// 接上之后编排器来取下一帧。帧流结束、或者这一趟被停了，返回 nil。
    func next() async -> MediaFrame? {
        while true {
            guard let frame = await pull() else { return nil }
            if admits(frame) { return frame }
        }
    }

    private func pull() async -> MediaFrame? {
        let (handover, frames) = lock.withLock { () -> (Task<MediaFrame?, Never>?, FrameIterator?) in
            defer { handedOver = true }
            return (handedOver ? nil : draining, self.frames)
        }
        if let handover {
            // 丢帧的那个任务手里正等着的那一帧。取帧的这一头被取消（编排器收场）时让它也放手。
            return await withTaskCancellationHandler {
                await handover.value
            } onCancel: {
                handover.cancel()
            }
        }
        return await frames?.next()
    }

    /// 接上之后、第一个带画面的关键帧之前的增量帧不发：接收端从空解码器开始，解不了。只带参数集的单元
    /// 照发（它不靠前面的帧；接上的时候手机还没来连的话，交出去的就和没有先起时一模一样），但不算等到了
    /// 关键帧。声音和元数据不受影响。
    private func admits(_ frame: MediaFrame) -> Bool {
        guard case .video(let video) = frame else { return true }
        let (admitted, report) = lock.withLock { () -> (Bool, (@Sendable () -> Void)?) in
            guard awaitingKeyframe else { return (true, nil) }
            guard video.keyframe else {
                skipped += 1
                return (false, nil)
            }
            guard FirstMediaNotes.carriesPicture(video) else { return (true, nil) }
            awaitingKeyframe = false
            let (count, onKeyframe) = (skipped, self.onKeyframe)
            return (true, { onKeyframe?(count) })
        }
        report?()
        return admitted
    }

    /// 停掉这一趟：内容源停掉，丢帧的任务退场。可以重复调。
    func stop() async {
        let (starting, draining) = lock.withLock {
            () -> (Task<(any Error)?, Never>?, Task<MediaFrame?, Never>?) in
            stopped = true
            return (self.starting, self.draining)
        }
        starting?.cancel()
        draining?.cancel()
        await source.stop()
        _ = await starting?.value
        _ = await draining?.value
    }
}

/// 内容源那条帧流的迭代器。只能由一个任务顺序使用：接上之前是丢帧的那个任务，它退场之后是编排器取帧的
/// 那一头。不做成 actor 的原因和 `MeteredSource.Upstream` 一样。
private final class FrameIterator: @unchecked Sendable {
    private var iterator: AsyncStream<MediaFrame>.AsyncIterator

    init(_ stream: AsyncStream<MediaFrame>) {
        iterator = stream.makeAsyncIterator()
    }

    func next() async -> MediaFrame? {
        await iterator.next()
    }
}
