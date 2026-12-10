import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation

/// 控制器用例里的内容源：合成采集（`SyntheticScreenCapture`）经合成编码器出画面；给了声音采集就把采到的声音
/// 换成约定的 PCM、切成 20 毫秒一包。
///
/// 这些用例原来借的是屏幕镜像源（已随屏幕投影删掉）。它们要的只是一个听用例指挥的源：送一帧出一帧，
/// 接收端要关键帧、要换尺寸时拿最近一帧重编（画面静止也不用等新画面），能带声音。节流、码率、
/// 补帧的时机这些内容源自己的逻辑不在这里。
final class TestScreenSource: ProjectionSource, @unchecked Sendable {
    static let sourceID = SourceID("test.screen")

    struct Stats: Sendable, Equatable {
        /// 编码循环拿到的画面数。
        var capturedFrames = 0
        /// 处理完的声音块数。
        var audioChunks = 0
    }

    /// 被问到「出过画面之后是不是断掉的」时怎么答：说出一个原因、说不是（nil），或者一直不答、直到问它的
    /// 那个任务被取消。
    enum InterruptionAnswer: Sendable {
        case says(ContentSourceInterruption?)
        case waitsUntilCancelled
    }

    enum Failure: Error, Equatable {
        case noVideoEncoder
        case alreadyStarted
        /// 用例安排的：这一个起不来（见 `StartPlan.fails`）。
        case plannedNotToStart
    }

    /// 用例安排这一个内容源起来时怎么表现（像车载界面的源「明知这一遍一起来就要让手机换一次网」那样）。
    struct StartPlan: Sendable {
        /// `holdsSinkUntilWiFiReady` 答什么。
        var holdsSink = false
        /// `start` 一进门先停住，等用例叫 `letStartProceed()`。
        var waitsAtTheDoor = false
        /// `start` 进门之后（停住的话是放行之后）先报这一下。
        var saysAtStart: SourceActivity?
        /// 报完就抛错，起不来。
        var fails = false
        /// 被问到「为什么没出画面就结束了」时这样答（nil 是说不出）。
        var endsBecause: ContentSourceEnding?
        /// 被问到「为什么没出画面就结束了」时迟迟不答，直到问它的那个任务被取消。
        var endingAnswerWaitsUntilCancelled = false
    }

    let id = TestScreenSource.sourceID
    let capabilities: SourceCapabilities

    private let capture: SyntheticScreenCapture
    private let audio: SyntheticAudioCapture?
    private let reformats: Bool
    private let plan: StartPlan
    private let door = AsyncStream<Void>.makeStream()
    private var startsAtTheDoor = 0
    private let lock = NSLock()
    private var statsValue = Stats()
    private var commands: AsyncStream<Command>.Continuation?
    private var tasks: [Task<Void, Never>] = []
    private var activityListener: (@Sendable (SourceActivity) -> Void)?
    private var startFormat: NegotiatedFormat?
    private var stops = 0
    private var displayHints: [SourceDisplay] = []
    private var displayHintsAtStart: [SourceDisplay] = []
    private var interruption: InterruptionAnswer = .says(nil)
    private var askedAfterPicture = 0
    private var askedBeforePicture = 0
    private var askersGoneBeforePicture = 0
    private var audioHolds: [Bool] = []
    private var reclaimListeners: [AsyncStream<Void>.Continuation] = []
    /// 「一直不答」时等在这上面：留着它，流就不会自己结束，只有任务被取消才醒。
    private let never = AsyncStream<Never>.makeStream()

    /// 编码循环按先后处理的事。画面、要关键帧、换格式都排在同一条队里：换格式返回时，
    /// 排在它前面的旧格式画面已经处理完，之后出的第一帧就是新格式的关键帧。
    private enum Command: Sendable {
        case frame(RawVideoFrame)
        case keyframe
        case reformat(NegotiatedFormat, OneShotAnswer)
    }

    /// - Parameters:
    ///   - reformats: 能不能在投屏中途换格式。给 false 就像车载界面的源那样：`reformat` 一律答「换不了」。
    ///   - picturesLater: 声明「启动之后画面才来」（车载界面的源也是这样）。画面本来就是用例送一帧才出一帧。
    init(
        capture: SyntheticScreenCapture, audio: SyntheticAudioCapture? = nil, reformats: Bool = true,
        picturesLater: Bool = false, plan: StartPlan = StartPlan()
    ) {
        self.capture = capture
        self.audio = audio
        self.reformats = reformats
        self.plan = plan
        capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: audio != nil,
            firstPictureComesLater: picturesLater)
    }

    var holdsSinkUntilWiFiReady: Bool { plan.holdsSink }
    /// `start` 进了门、正停在那里等放行（`StartPlan.waitsAtTheDoor`）。
    var isWaitingAtTheDoor: Bool { lock.withLock { startsAtTheDoor > 0 } }
    /// 用例指挥：停在门口的 `start` 接着往下走。
    func letStartProceed() { door.continuation.finish() }

    var stats: Stats { lock.withLock { statsValue } }
    /// `start` 走到了建好编码循环那一步。
    var isStarted: Bool { lock.withLock { commands != nil } }
    /// `start` 时给的画面格式；还没起来为 nil。
    var startedFormat: NegotiatedFormat? { lock.withLock { startFormat } }
    /// 被喊过停。
    var isStopped: Bool { lock.withLock { stops > 0 } }
    /// 上层给过的显示设定（`useDisplay`），按先后。
    var displays: [SourceDisplay] { lock.withLock { displayHints } }
    /// `start` 被调的那一刻已经给过的显示设定：启动之前给的才算数。
    var displaysBeforeStart: [SourceDisplay] { lock.withLock { displayHintsAtStart } }
    /// 编排器告知「接收端是否占着主声音」的记录（`setReceiverHoldsAudio`），按先后。
    var receiverHoldsAudio: [Bool] { lock.withLock { audioHolds } }

    func setReceiverHoldsAudio(_ held: Bool) async {
        lock.withLock { audioHolds.append(held) }
    }

    func audioReclaims() async -> AsyncStream<Void> {
        AsyncStream { continuation in
            let stopped = lock.withLock { () -> Bool in
                if stops > 0 { return true }
                reclaimListeners.append(continuation)
                return false
            }
            if stopped { continuation.finish() }
        }
    }

    /// 用例指挥：像车载界面的源那样报「对端把主声音要回去了」（例如手机侧点播放）。
    func reclaimAudio() {
        for listener in lock.withLock({ reclaimListeners }) { listener.yield(()) }
    }

    func useDisplay(_ display: SourceDisplay) {
        lock.withLock { displayHints.append(display) }
    }
    /// 被问过几次「出过画面之后是不是断掉的」、几次「为什么没出画面就结束了」。
    var timesAsked: (afterPicture: Int, beforePicture: Int) {
        lock.withLock { (askedAfterPicture, askedBeforePicture) }
    }

    /// 用例指挥：之后被问到「出过画面之后是不是断掉的」时这样答。
    func answerAboutInterruption(_ answer: InterruptionAnswer) { lock.withLock { interruption = answer } }

    func endingAfterPicture() async -> ContentSourceInterruption? {
        let answer = lock.withLock { () -> InterruptionAnswer in
            askedAfterPicture += 1
            return interruption
        }
        switch answer {
        case .says(let interruption):
            return interruption
        case .waitsUntilCancelled:
            for await _ in never.stream {}
            return nil
        }
    }

    func endingBeforeFirstPicture() async -> ContentSourceEnding? {
        lock.withLock { askedBeforePicture += 1 }
        if plan.endingAnswerWaitsUntilCancelled {
            for await _ in never.stream {}
            lock.withLock { askersGoneBeforePicture += 1 }
            return nil
        }
        return plan.endsBecause
    }

    /// 「为什么没出画面就结束了」那一问迟迟不答的时候，有几次是问的人走了（任务被取消）才收场的。
    var timesTheAskerLeft: Int { lock.withLock { askersGoneBeforePicture } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        lock.withLock { displayHintsAtStart = displayHints }
        if plan.waitsAtTheDoor {
            lock.withLock { startsAtTheDoor += 1 }
            for await _ in door.stream {}
            lock.withLock { startsAtTheDoor -= 1 }
        }
        if let said = plan.saysAtStart { report(said) }
        if plan.fails { throw Failure.plannedNotToStart }
        guard let factory = env.videoEncoders else { throw Failure.noVideoEncoder }
        let encoder = try await factory.makeEncoder(Self.configuration(prefer))
        let (queue, sender) = AsyncStream<Command>.makeStream()
        let (stream, output) = AsyncStream<MediaFrame>.makeStream()
        let alreadyStarted = lock.withLock { () -> Bool in
            guard commands == nil else { return true }
            commands = sender
            startFormat = prefer
            return false
        }
        guard !alreadyStarted else {
            await encoder.finish()
            throw Failure.alreadyStarted
        }
        let sound = SoundGate(wanted: prefer.hasAudio)

        let frames = capture.frames
        let pump = Task {
            for await raw in frames { sender.yield(.frame(raw)) }
            sender.finish()
        }
        let encode = Task { [weak self] in
            var encoder = encoder
            var latest: RawVideoFrame?
            var forceKeyframe = false
            for await command in queue {
                switch command {
                case .frame(let raw):
                    latest = raw
                    self?.lock.withLock { self?.statsValue.capturedFrames += 1 }
                    if let encoded = try? await encoder.encode(raw, forceKeyframe: forceKeyframe) {
                        forceKeyframe = false
                        output.yield(.video(encoded))
                    }
                case .keyframe:
                    // 画面静止时不等新画面：拿最近一帧重编成关键帧。还没有画面就记着，下一帧出关键帧。
                    guard let latest else {
                        forceKeyframe = true
                        continue
                    }
                    if let encoded = try? await encoder.encode(latest, forceKeyframe: true) {
                        output.yield(.video(encoded))
                    }
                case .reformat(let format, let answer):
                    guard let replacement = try? await factory.makeEncoder(Self.configuration(format)) else {
                        answer.give(false)
                        continue
                    }
                    await encoder.finish()
                    encoder = replacement
                    sound.set(format.hasAudio)
                    if let latest, let encoded = try? await encoder.encode(latest, forceKeyframe: true) {
                        output.yield(.video(encoded))
                    } else {
                        forceKeyframe = true
                    }
                    answer.give(true)
                }
            }
            await encoder.finish()
            output.finish()
        }
        var running = [pump, encode]
        if let audio {
            let chunks = audio.chunks
            running.append(
                Task { [weak self] in
                    var packets = SoundPackets()
                    for await chunk in chunks {
                        let ready = packets.add(chunk)
                        if sound.isWanted {
                            for packet in ready { output.yield(.audio(packet)) }
                        }
                        self?.lock.withLock { self?.statsValue.audioChunks += 1 }
                    }
                })
        }
        lock.withLock { tasks = running }
        return stream
    }

    func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        lock.withLock { activityListener = onChange }
    }

    /// 用例指挥：像车载界面的源那样报一次「自己在忙什么」。没人登记就没人听。
    func report(_ activity: SourceActivity) {
        lock.withLock { activityListener }?(activity)
    }

    func inject(_ event: InputEvent) async {
        guard case .keyframeRequest = event else { return }
        _ = lock.withLock { commands }?.yield(.keyframe)
    }

    func reformat(to format: NegotiatedFormat) async -> Bool {
        guard reformats, let sender = lock.withLock({ commands }) else { return false }
        let answer = OneShotAnswer()
        guard case .enqueued = sender.yield(.reformat(format, answer)) else { return false }
        return await answer.value()
    }

    func stop() async {
        let (running, listeners) = lock.withLock {
            () -> ([Task<Void, Never>], [AsyncStream<Void>.Continuation]) in
            defer {
                tasks = []
                reclaimListeners = []
            }
            stops += 1
            return (tasks, reclaimListeners)
        }
        for listener in listeners { listener.finish() }
        capture.finish()
        audio?.finish()
        for task in running { await task.value }
    }

    private static func configuration(_ format: NegotiatedFormat) -> VideoEncoderConfiguration {
        VideoEncoderConfiguration(
            codec: format.videoCodec, width: format.width, height: format.height, fps: max(1, format.fps),
            bitrate: 4_000_000, maxKeyframeInterval: max(1, format.fps * 2))
    }
}

/// 现在要不要出声音（跟着谈成的格式走，换格式时会变）。
private final class SoundGate: @unchecked Sendable {
    private let lock = NSLock()
    private var wanted: Bool

    init(wanted: Bool) { self.wanted = wanted }
    var isWanted: Bool { lock.withLock { wanted } }
    func set(_ value: Bool) { lock.withLock { wanted = value } }
}

/// 换格式那一问的回音：编码循环给一次，问的人等它。队列先结束了（源停了）就答「没换成」。
private final class OneShotAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?

    func give(_ value: Bool) {
        let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard answer == nil else { return nil }
            answer = value
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(returning: value)
    }

    func value() async -> Bool {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool? in
                if let answer { return answer }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    deinit {
        // 命令没被处理就丢了（源停了、队列收了）：别让问的人一直等。
        waiter?.resume(returning: false)
    }
}

/// 把采到的声音换成约定的 PCM，切成 20 毫秒一包；不够一包的留到下一块。
private struct SoundPackets {
    private var converter = PCMConverter()
    private var pending = Data()
    private var sampleRate = 0
    private var channels = 0
    private var nextPTS: Int64 = 0

    mutating func add(_ chunk: CapturedAudio) -> [AudioFrame] {
        guard let converted = try? converter.convert(chunk) else { return [] }
        if converted.sampleRate != sampleRate || converted.channels != channels || pending.isEmpty {
            if converted.sampleRate != sampleRate || converted.channels != channels { pending.removeAll() }
            sampleRate = converted.sampleRate
            channels = converted.channels
            if pending.isEmpty { nextPTS = converted.ptsNanos }
        }
        pending.append(converted.samples)
        let framesPerPacket = sampleRate / 50
        let packetBytes = framesPerPacket * channels * 2
        guard packetBytes > 0 else { return [] }
        var packets: [AudioFrame] = []
        while pending.count >= packetBytes {
            packets.append(
                AudioFrame(
                    encoding: .pcm, payload: Data(pending.prefix(packetBytes)), ptsNanos: nextPTS,
                    sampleRate: sampleRate, channels: channels))
            pending.removeFirst(packetBytes)
            nextPTS += 20_000_000
        }
        return packets
    }
}
