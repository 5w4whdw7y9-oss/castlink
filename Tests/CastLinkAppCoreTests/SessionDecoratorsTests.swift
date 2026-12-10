import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 上游每被要一帧就记一次数的源：用来确认计量口不会提前把上游抽干。
private final class CountingSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("counting")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    private let lock = NSLock()
    private var pulls = 0
    private var injectedEvents: [InputEvent] = []
    private var stops = 0
    private var reformatRequests: [NegotiatedFormat] = []
    private var displaysGiven: [SourceDisplay] = []
    private let frameCount: Int
    /// 能换成的尺寸的宽；别的宽一律说换不了。
    private let reformableWidth: Int
    /// 问「为什么没出画面就结束了」时的回答。
    private let ending: ContentSourceEnding?
    /// 问「出过画面之后是不是断掉的」时的回答。
    private let interruption: ContentSourceInterruption?

    init(
        frameCount: Int, reformableWidth: Int = 0, ending: ContentSourceEnding? = nil,
        interruption: ContentSourceInterruption? = nil
    ) {
        self.frameCount = frameCount
        self.reformableWidth = reformableWidth
        self.ending = ending
        self.interruption = interruption
    }

    func endingBeforeFirstPicture() async -> ContentSourceEnding? { ending }
    func endingAfterPicture() async -> ContentSourceInterruption? { interruption }

    var pullCount: Int { lock.withLock { pulls } }
    var injected: [InputEvent] { lock.withLock { injectedEvents } }
    var stopCount: Int { lock.withLock { stops } }
    var reformats: [NegotiatedFormat] { lock.withLock { reformatRequests } }
    var displays: [SourceDisplay] { lock.withLock { displaysGiven } }
    private var microphoneBlocks: [MicrophoneAudio] = []
    /// 收到过的麦克风声音。
    var microphoneAudio: [MicrophoneAudio] { lock.withLock { microphoneBlocks } }
    /// 这个源说它要的麦克风（一条给一次就结束的流）。
    func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        AsyncStream { continuation in
            continuation.yield(MicrophoneRequest(sampleRate: 24000))
            continuation.finish()
        }
    }
    func deliverMicrophoneAudio(_ audio: MicrophoneAudio) { lock.withLock { microphoneBlocks.append(audio) } }
    private var audioHolds: [Bool] = []
    /// 被告知过的「声音归不归接收端别的音源」，按先后。
    var receiverHolds: [Bool] { lock.withLock { audioHolds } }
    func setReceiverHoldsAudio(_ held: Bool) async { lock.withLock { audioHolds.append(held) } }
    /// 这个源说对端把声音要回去了一次（一条给一次就结束的流）。
    func audioReclaims() async -> AsyncStream<Void> {
        AsyncStream { continuation in
            continuation.yield(())
            continuation.finish()
        }
    }

    func reformat(to format: NegotiatedFormat) async -> Bool {
        lock.withLock { reformatRequests.append(format) }
        return format.width == reformableWidth
    }

    func useDisplay(_ display: SourceDisplay) { lock.withLock { displaysGiven.append(display) } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let total = frameCount
        return AsyncStream(unfolding: { [self] in
            let index = lock.withLock {
                defer { pulls += 1 }
                return pulls
            }
            guard index < total else { return nil }
            if index == 1 { return .meta(StreamMeta(.orientation(.portrait))) }
            return .video(
                VideoFrame(
                    codec: .h264, annexB: Data(repeating: 0xAB, count: 100 * (index + 1)),
                    ptsNanos: Int64(index),
                    keyframe: index == 0))
        })
    }

    func inject(_ event: InputEvent) async { lock.withLock { injectedEvents.append(event) } }
    func stop() async { lock.withLock { stops += 1 } }
}

/// 数回调被叫了几次。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// 画面多大可以由上层指定的接收端（车机浏览器跟着看的那块屏出流时的样子）：从 `size` 起步，不超过 `ceiling`。
/// 「观众那块屏多少像素」由用例经 `formats` 来报。
private struct AdoptableSink: ProjectionSink, PictureSizeAdoptable, ResolutionLimitable {
    let id = SinkID("adoptable")
    var ceiling = (width: 1920, height: 1080)
    var size = (width: 1920, height: 1080)
    let formats = StateBroadcast<NegotiatedFormat>()

    var capabilities: SinkCapabilities {
        SinkCapabilities(
            codecs: [.h264], maxWidth: size.width, maxHeight: size.height, maxFPS: 60, wantsAudio: false,
            sendsInput: false)
    }

    func limitingResolution(maxWidth: Int, maxHeight: Int) -> any ProjectionSink {
        var limited = self
        limited.ceiling = VideoGeometry.fit(
            width: ceiling.width, height: ceiling.height, maxWidth: maxWidth, maxHeight: maxHeight)
        limited.size = VideoGeometry.fit(
            width: size.width, height: size.height, maxWidth: maxWidth, maxHeight: maxHeight)
        return limited
    }

    func adoptingPictureSize(width: Int, height: Int) -> any ProjectionSink {
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0, width <= ceiling.width,
            height <= ceiling.height
        else { return self }
        var adopted = self
        adopted.size = (width, height)
        return adopted
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let start = NegotiatedFormat(
            width: size.width, height: size.height, fps: 60, videoCodec: .h264, hasAudio: false)
        if formats.current == nil { formats.send(start) }
        return Session(initial: start, formats: formats)
    }

    private struct Session: SinkSession {
        let initial: NegotiatedFormat
        let formats: StateBroadcast<NegotiatedFormat>
        var negotiated: NegotiatedFormat { formats.current ?? initial }
        var formatChanges: AsyncStream<NegotiatedFormat> { formats.subscribe() }
        var inputEvents: AsyncStream<InputEvent> { AsyncStream { $0.finish() } }
        func send(_ frame: MediaFrame) async throws {}
        func teardown() async {}
    }
}

/// 记下每次去连的是哪一份接收端。
private final class ConnectedAs: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    func note(_ name: String) { lock.withLock { names.append(name) } }
    var list: [String] { lock.withLock { names } }
}

/// 「这一遍的声音留给手机」时有事要办的接收端（亿连那样的）：换出来的那一份和原来的只差一个标记。
private struct AudioAwareSink: ProjectionSink, AudioLeftToPhoneAware {
    let id = SinkID("audio-aware")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 30, wantsAudio: true, sendsInput: false)
    let connected: ConnectedAs
    var leaves = false

    func leavingAudioToThePhone() -> any ProjectionSink {
        var sink = self
        sink.leaves = true
        return sink
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        connected.note(leaves ? "leaving" : "carrying")
        return Session()
    }

    private struct Session: SinkSession {
        let negotiated = NegotiatedFormat(
            width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true)
        var inputEvents: AsyncStream<InputEvent> { AsyncStream { $0.finish() } }
        func send(_ frame: MediaFrame) async throws {}
        func teardown() async {}
    }
}

/// 记下报出来的格式。
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var formats: [NegotiatedFormat] = []
    func add(_ format: NegotiatedFormat) { lock.withLock { formats.append(format) } }
    var list: [NegotiatedFormat] { lock.withLock { formats } }
}

/// 记下被问过哪些尺寸「画不画得了」。
private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var sizes: [String] = []
    func note(_ width: Int, _ height: Int) { lock.withLock { sizes.append("\(width)x\(height)") } }
    var list: [String] { lock.withLock { sizes } }
}

private struct FixedFormatSink: ProjectionSink {
    let id = SinkID("fixed")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, wantsAudio: false, sendsInput: false)
    let format: NegotiatedFormat
    var wantsGoodbyeBeforeLinkLoss = false
    /// 被告诉过几次「一次投屏开始了」。
    let castsBegun = Counter()

    func castBegins() { castsBegun.increment() }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: id)
        return AsyncStream { continuation in
            continuation.yield(peer)
            continuation.finish()
        }
    }

    /// 会话那头的声音情况，以及上层对它调过的「停」「恢复」。
    let audio = AudioLedger()
    /// 接收端中途改的格式：`send` 一个就是改一次，`finish()` 就是会话收尾。
    let formats = StateBroadcast<NegotiatedFormat>()
    /// 接收端在不在显示投屏的画面。
    let presence = StateBroadcast<SinkPresence>(initial: .presenting)
    /// 接收端跟不跟得上，由用例拨。
    let pace = StateBroadcast<SinkPace>(initial: .keepingUp)
    /// 接收端明确不接受这台手机时的原因。
    let rejection = Rejection()

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        if formats.current == nil { formats.send(format) }
        return Session(
            initial: format, formats: formats, audio: audio, presence: presence, pace: pace,
            rejection: rejection)
    }

    private struct Session: SinkSession {
        let initial: NegotiatedFormat
        let formats: StateBroadcast<NegotiatedFormat>
        let audio: AudioLedger
        let presence: StateBroadcast<SinkPresence>
        let pace: StateBroadcast<SinkPace>
        let rejection: Rejection
        var terminalFailure: (any Error)? { rejection.reason }
        var pullStats: SinkPullStats? { SinkPullStats(pulls: 7, emptyPulls: 2, waitNanos: 3_000_000) }
        var liveStats: SinkLiveStats? {
            SinkLiveStats(
                videoFramesSent: 31, videoFramesDropped: 4, queueClears: 1, backlog: .milliseconds(120),
                viewers: 2)
        }
        var receiverHasMicrophone: Bool? { false }
        var negotiated: NegotiatedFormat { formats.current ?? initial }
        var formatChanges: AsyncStream<NegotiatedFormat> { formats.subscribe() }
        var presenceChanges: AsyncStream<SinkPresence> { presence.subscribe() }
        var paceChanges: AsyncStream<SinkPace> { pace.subscribe() }
        var inputEvents: AsyncStream<InputEvent> { AsyncStream { $0.finish() } }
        func send(_ frame: MediaFrame) async throws {}
        var audioOutputChanges: AsyncStream<SinkAudioOutput> { audio.states.subscribe() }
        func pauseAudio() async { audio.note("pause") }
        func resumeAudio() async { audio.note("resume") }
        func startMicrophone(sampleRate: Int) async -> AsyncStream<Data>? {
            audio.note("mic.start \(sampleRate)")
            return AsyncStream { continuation in
                continuation.yield(Data([1, 2, 3, 4]))
                continuation.finish()
            }
        }
        func stopMicrophone() async { audio.note("mic.stop") }
        func teardown() async {}
    }
}

private final class Rejection: @unchecked Sendable {
    private let lock = NSLock()
    private var error: (any Error)?

    func set(_ error: any Error) { lock.withLock { self.error = error } }
    var reason: (any Error)? { lock.withLock { error } }
}

private final class AudioLedger: @unchecked Sendable {
    let states = StateBroadcast<SinkAudioOutput>(initial: .idle)
    private let lock = NSLock()
    private var log: [String] = []

    func note(_ call: String) { lock.withLock { log.append(call) } }
    var calls: [String] { lock.withLock { log } }
}

/// 跨任务数数。
private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

final class SessionDecoratorsTests: XCTestCase {
    private let env = RuntimeEnv(
        clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
    private let format = NegotiatedFormat(
        width: 1280, height: 720, fps: 60, videoCodec: .h264, hasAudio: false)

    func testMeteredSourcePassesFramesThroughAndCountsVideo() async throws {
        let inner = CountingSource(frameCount: 4)
        let probe = ThroughputProbe(clock: env.clock, window: .seconds(1))
        let metered = MeteredSource(inner, probe: probe)
        XCTAssertEqual(metered.id, inner.id)
        XCTAssertEqual(metered.capabilities, inner.capabilities)

        // 收到流结束为止，有时限：流要是不结束，败在这里，不是挂住。
        let (format, env) = (self.format, self.env)
        let frames = try await withTimeout("计量口把这几帧交完、流结束", seconds: 10) {
            var frames: [MediaFrame] = []
            for await frame in try await metered.start(prefer: format, env: env) { frames.append(frame) }
            return frames
        }

        XCTAssertEqual(frames.count, 4)
        XCTAssertEqual(frames[1], .meta(StreamMeta(.orientation(.portrait))), "元信息原样通过")
        let reading = probe.reading()
        XCTAssertEqual(reading.totalFrames, 3, "只计视频帧")
        XCTAssertEqual(reading.totalKeyframes, 1)
        XCTAssertEqual(reading.bitsPerSecond, Double((100 + 300 + 400) * 8))
    }

    // MARK: 第一帧画面

    private func unit(_ nals: [[UInt8]], codec: VideoCodec = .h264, keyframe: Bool = false) -> VideoFrame {
        var bytes = Data()
        for nal in nals { bytes.append(contentsOf: [0, 0, 0, 1] + nal) }
        return VideoFrame(codec: codec, annexB: bytes, ptsNanos: 0, keyframe: keyframe)
    }

    /// 只由参数集组成的视频单元里没有画面（车载界面的接收端在画面口连上之后先交这么一个）；别的都算有。
    func testAVideoUnitMadeOnlyOfParameterSetsCarriesNoPicture() {
        let (sps, pps, idr, slice, sei): ([UInt8], [UInt8], [UInt8], [UInt8], [UInt8]) = (
            [0x67, 0x42, 0x00], [0x68, 0xCE], [0x65, 0x88], [0x41, 0x9A], [0x06, 0x05]
        )
        XCTAssertFalse(FirstMediaNotes.carriesPicture(unit([sps, pps], keyframe: true)))
        XCTAssertFalse(FirstMediaNotes.carriesPicture(unit([sps])))
        XCTAssertTrue(FirstMediaNotes.carriesPicture(unit([sps, pps, idr], keyframe: true)), "参数集后面跟着关键帧")
        XCTAssertTrue(FirstMediaNotes.carriesPicture(unit([idr], keyframe: true)))
        XCTAssertTrue(FirstMediaNotes.carriesPicture(unit([slice])))
        XCTAssertTrue(FirstMediaNotes.carriesPicture(unit([sps, pps, sei])), "带着别的单元：宁可早算")

        let (vps, hevcSPS, hevcPPS, hevcIDR): ([UInt8], [UInt8], [UInt8], [UInt8]) = (
            [0x40, 0x01], [0x42, 0x01], [0x44, 0x01], [0x26, 0x01]
        )
        XCTAssertFalse(FirstMediaNotes.carriesPicture(unit([vps, hevcSPS, hevcPPS], codec: .h265)))
        XCTAssertTrue(FirstMediaNotes.carriesPicture(unit([vps, hevcSPS, hevcPPS, hevcIDR], codec: .h265)))
        // 同样的字节按另一种编码读就不是参数集了：照帧自己说的编码认。
        XCTAssertTrue(FirstMediaNotes.carriesPicture(unit([vps, hevcSPS, hevcPPS], codec: .h264)))

        let unreadable = VideoFrame(
            codec: .h264, annexB: Data(repeating: 0xAB, count: 64), ptsNanos: 0, keyframe: false)
        XCTAssertTrue(FirstMediaNotes.carriesPicture(unreadable), "读不出单元的：算有，不让它永远等不到第一帧")
        let empty = VideoFrame(codec: .h264, annexB: Data(), ptsNanos: 0, keyframe: false)
        XCTAssertFalse(FirstMediaNotes.carriesPicture(empty), "空的单元里什么都没有")
    }

    /// `cast.picture.first` 记的是第一个带画面的单元：前面只带参数集的那个不记、不叫。
    func testTheFirstPictureIsTheFirstUnitThatCarriesOne() {
        let notes = RecordingNotes()
        let calls = Counter()
        let firsts = FirstMediaNotes(number: 3, clock: env.clock, notes: notes) { calls.increment() }
        firsts.sourceStarted()
        firsts.video(unit([[0x67, 0x42], [0x68, 0xCE]], keyframe: true))
        XCTAssertFalse(firsts.hasSeenPicture)
        XCTAssertTrue(notes.notes(about: "cast.picture.first").isEmpty)
        XCTAssertEqual(calls.value, 0)

        let keyframe = unit([[0x65, 0x88, 0x84, 0x00]], keyframe: true)
        firsts.video(keyframe)
        XCTAssertTrue(firsts.hasSeenPicture)
        XCTAssertEqual(calls.value, 1)
        let note = notes.notes(about: "cast.picture.first")
        XCTAssertEqual(note.count, 1)
        XCTAssertEqual(note.first?["n"], "3")
        XCTAssertEqual(note.first?["keyframe"], "true")
        XCTAssertEqual(note.first?["bytes"], "\(keyframe.annexB.count)")

        firsts.video(unit([[0x41, 0x9A]]))
        firsts.video(unit([[0x67, 0x42], [0x68, 0xCE]], keyframe: true))
        XCTAssertEqual(notes.notes(about: "cast.picture.first").count, 1, "只记第一帧")
        XCTAssertEqual(calls.value, 1)
    }

    /// 下游取一帧，计量口才向上游要一帧：源自己的背压（积压了就丢到关键帧）不被架空。
    func testMeteredSourceDoesNotReadAhead() async throws {
        let inner = CountingSource(frameCount: 100)
        let metered = MeteredSource(inner, probe: ThroughputProbe(clock: env.clock))
        let iterator = BoundedStreamIterator(try await metered.start(prefer: format, env: env))
        XCTAssertEqual(inner.pullCount, 0, "没人取就不向上游要")
        _ = try await iterator.next()
        _ = try await iterator.next()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(inner.pullCount, 2)
    }

    func testMeteredSourceForwardsInputAndStop() async throws {
        let inner = CountingSource(frameCount: 1)
        let metered = MeteredSource(inner, probe: ThroughputProbe(clock: env.clock))
        await metered.inject(.keyframeRequest)
        await metered.stop()
        XCTAssertEqual(inner.injected, [.keyframeRequest])
        XCTAssertEqual(inner.stopCount, 1)
    }

    /// 换格式原样交给里层的源，里层怎么答就怎么答。不转的话用到的是协议的默认实现（「换不了」），
    /// 接收端一改尺寸，这次投屏就以「协商失败」结束。
    func testMeteredSourceForwardsReformat() async throws {
        let inner = CountingSource(frameCount: 1, reformableWidth: 2348)
        let metered = MeteredSource(inner, probe: ThroughputProbe(clock: env.clock))
        let wide = NegotiatedFormat(width: 2348, height: 816, fps: 30, videoCodec: .h264, hasAudio: false)
        let odd = NegotiatedFormat(width: 1000, height: 500, fps: 30, videoCodec: .h264, hasAudio: false)
        let changed = await metered.reformat(to: wide)
        XCTAssertTrue(changed, "里层换成了")
        let refused = await metered.reformat(to: odd)
        XCTAssertFalse(refused, "里层说换不了")
        XCTAssertEqual(inner.reformats, [wide, odd])
    }

    /// 「为什么没出画面就结束了」也原样问里层。控制器手里的是包过的源：不转的话问到的永远是协议的默认
    /// 实现（「不知道」），内容源说了原因界面也还是笼统的那一句。
    func testMeteredSourceForwardsWhyTheSourceEndedBeforeAPicture() async throws {
        XCTAssertEqual(ContentSourceEnding.allCases.count, 13)
        for ending in ContentSourceEnding.allCases {
            let metered = MeteredSource(
                CountingSource(frameCount: 0, ending: ending), probe: ThroughputProbe(clock: env.clock))
            let told = await metered.endingBeforeFirstPicture()
            XCTAssertEqual(told, ending)
        }
        let silent = MeteredSource(CountingSource(frameCount: 0), probe: ThroughputProbe(clock: env.clock))
        let unknown = await silent.endingBeforeFirstPicture()
        XCTAssertNil(unknown, "里层不知道，就是不知道")
    }

    /// 「出过画面之后是不是断掉的」同样原样问里层：不转的话那一遍会被当成「投完了」。
    func testMeteredSourceForwardsWhetherTheSourceWasInterrupted() async throws {
        for interruption in ContentSourceInterruption.allCases {
            let metered = MeteredSource(
                CountingSource(frameCount: 0, interruption: interruption),
                probe: ThroughputProbe(clock: env.clock))
            let told = await metered.endingAfterPicture()
            XCTAssertEqual(told, interruption)
        }
        let silent = MeteredSource(CountingSource(frameCount: 0), probe: ThroughputProbe(clock: env.clock))
        let normal = await silent.endingAfterPicture()
        XCTAssertNil(normal, "里层说是正常结束")
    }

    /// 显示设定（报给手机的屏幕物理尺寸）原样转给里层。
    func testMeteredSourceForwardsTheDisplay() {
        let inner = CountingSource(frameCount: 0)
        let metered = MeteredSource(inner, probe: ThroughputProbe(clock: env.clock))
        metered.useDisplay(SourceDisplay(physicalWidthMM: 241.2, physicalHeightMM: 135.7))
        XCTAssertEqual(inner.displays, [SourceDisplay(physicalWidthMM: 241.2, physicalHeightMM: 135.7)])
    }

    /// 要不要接收端的麦克风、收麦克风的声音，都原样转给里层。
    func testMeteredSourceForwardsTheMicrophone() async throws {
        let inner = CountingSource(frameCount: 0)
        let metered = MeteredSource(inner, probe: ThroughputProbe(clock: env.clock))
        var wanted: [MicrophoneRequest?] = []
        for await request in metered.microphoneRequests() { wanted.append(request) }
        XCTAssertEqual(wanted, [MicrophoneRequest(sampleRate: 24000)], "里层说要，就是要")
        let block = MicrophoneAudio(sampleRate: 24000, pcm: Data(repeating: 7, count: 960))
        metered.deliverMicrophoneAudio(block)
        XCTAssertEqual(inner.microphoneAudio, [block])
    }

    /// 接收端的声音归不归它自己别的音源、对端把声音要回去了没有，都原样转给里层：不转的话车载界面的源
    /// 不知道该让手机暂停，它报的「要回去了」也到不了编排器。
    func testMeteredSourceForwardsWhoHoldsTheAudio() async throws {
        let inner = CountingSource(frameCount: 0)
        let metered = MeteredSource(inner, probe: ThroughputProbe(clock: env.clock))
        await metered.setReceiverHoldsAudio(true)
        await metered.setReceiverHoldsAudio(false)
        XCTAssertEqual(inner.receiverHolds, [true, false])
        var reclaims = 0
        for await _ in await metered.audioReclaims() { reclaims += 1 }
        XCTAssertEqual(reclaims, 1, "里层说要回去了一次")
    }

    /// 接收端的麦克风（开录、停录）原样转给里层的会话：不转的话这台接收端就成了没有麦克风的。
    func testTailoredSinkForwardsTheMicrophone() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let inner = FixedFormatSink(format: format)
        let session = try await TailoredSink(inner: inner, maxFrameRate: 30, sourceProvidesAudio: false)
            .connect(to: peer, env: env)
        let started = await session.startMicrophone(sampleRate: 16000)
        let recorded = try XCTUnwrap(started, "里层有麦克风")
        var blocks: [Data] = []
        for await block in recorded { blocks.append(block) }
        XCTAssertEqual(blocks, [Data([1, 2, 3, 4])], "里层录到的原样给出来")
        await session.stopMicrophone()
        XCTAssertEqual(inner.audio.calls, ["mic.start 16000", "mic.stop"])
    }

    /// 接收端中途改格式：里层每报一次，按同样的规矩收紧之后再报出去。
    func testFormatChangesAreTailoredTheSameWayAsTheNegotiatedFormat() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let withSound = NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true)
        let inner = FixedFormatSink(format: withSound)
        let session = try await TailoredSink(inner: inner, maxFrameRate: 30, sourceProvidesAudio: false)
            .connect(to: peer, env: env)

        let changes = BoundedStreamIterator(session.formatChanges)
        let current = try await changes.next()
        XCTAssertEqual(
            current, NegotiatedFormat(width: 1904, height: 672, fps: 30, videoCodec: .h264, hasAudio: false),
            "先给当前的格式：帧率压到上限，这一次的源没有声音")
        XCTAssertEqual(current, session.negotiated)

        inner.formats.send(
            NegotiatedFormat(width: 2348, height: 816, fps: 60, videoCodec: .h264, hasAudio: true))
        let resized = try await changes.next()
        XCTAssertEqual(
            resized, NegotiatedFormat(width: 2348, height: 816, fps: 30, videoCodec: .h264, hasAudio: false))
        XCTAssertEqual(resized, session.negotiated, "新值出来的时候 negotiated 已经是它")

        // 后订的一条：先拿到此刻的格式；两条互不影响。
        let late = BoundedStreamIterator(session.formatChanges)
        let lateCurrent = try await late.next()
        XCTAssertEqual(lateCurrent, resized)

        inner.formats.send(
            NegotiatedFormat(width: 2348, height: 816, fps: 20, videoCodec: .h264, hasAudio: true))
        let slowed = try await changes.next()
        XCTAssertEqual(slowed?.fps, 20, "低于上限的帧率原样报")
        let lateSlowed = try await late.next()
        XCTAssertEqual(lateSlowed, slowed)

        inner.formats.finish()
        let ended = try await changes.next()
        XCTAssertNil(ended, "会话收尾，流结束")
        let lateEnded = try await late.next()
        XCTAssertNil(lateEnded)
    }

    /// 收紧完和上一次报的一样就不报：每报一次，源都要清队、重出关键帧。
    func testFormatChangesThatTailorToTheSameThingAreNotRepeated() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let inner = FixedFormatSink(format: format)
        let session = try await TailoredSink(inner: inner, maxFrameRate: 30, sourceProvidesAudio: false)
            .connect(to: peer, env: env)
        let changes = BoundedStreamIterator(session.formatChanges)
        let current = try await changes.next()
        XCTAssertEqual(current?.fps, 30)

        // 接收端在上限之上改帧率、开关声音（这一次的源没有声音）：收紧之后都还是原样。
        inner.formats.send(
            NegotiatedFormat(width: 1280, height: 720, fps: 50, videoCodec: .h264, hasAudio: false))
        inner.formats.send(
            NegotiatedFormat(width: 1280, height: 720, fps: 50, videoCodec: .h264, hasAudio: true))
        inner.formats.send(
            NegotiatedFormat(width: 1920, height: 1080, fps: 50, videoCodec: .h264, hasAudio: true))
        let next = try await changes.next()
        XCTAssertEqual(
            next, NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false),
            "中间两次不报，直接是改了尺寸的这一次")

        // 改回原来的格式是一次真的变化，照报。
        inner.formats.send(format)
        let back = try await changes.next()
        XCTAssertEqual(back, current)
    }

    // MARK: 认像素（车机浏览器跟着看的那块屏出流）

    private static func picture(_ width: Int, _ height: Int, fps: Int = 60) -> NegotiatedFormat {
        NegotiatedFormat(width: width, height: height, fps: fps, videoCodec: .h264, hasAudio: false)
    }

    /// 要认像素的会话：接收端说的尺寸先认成内容源画得了的那一个；认完和现在一样的、认不了的，都不往上报；
    /// `negotiated` 给的是认下的那个（编排器收到通知之后读的是它）。
    func testASessionThatFitsPicturesOnlyReportsSizesTheSourceCanDraw() async throws {
        let peer = DiscoveredPeer(id: "viewer-1", name: "观众", sinkID: SinkID("adoptable"))
        let sink = AdoptableSink()
        let asked = Asked()
        // 假的认法：宽往下挪到 8 的倍数；不到 480 高的不认。
        let fit: PictureFit = { width, height in
            asked.note(width, height)
            return height < 480 ? nil : (width - width % 8, height)
        }
        let session = try await CastPipeline.limited(
            sink, by: CastSettings(maxFrameRate: 30), sourceProvidesAudio: false, fit: fit
        ).connect(to: peer, env: env)
        XCTAssertEqual(session.negotiated, Self.picture(1920, 1080, fps: 30))
        // 像编排器那样一直取着（不取，里层报的就没人去认）。
        let seen = Seen()
        let pump = Task {
            for await format in session.formatChanges { seen.add(format) }
        }
        defer { pump.cancel() }

        // 等它订上（订上的那一刻先拿到当前值）再让接收端说话：当前值和谈成的一样，不报，也不问——所以下面
        // 这一个才是头一个报出来的。不等的话，订上时拿到的「当前值」可能已经是下面这个新的，看不出当前值报没报。
        try await waitUntil("订上了") { sink.formats.subscriberCount == 1 }
        sink.formats.send(Self.picture(1706, 960))
        try await waitUntil("头一个报出来了") { seen.list.count == 1 }
        let first = Self.picture(1704, 960, fps: 30)
        XCTAssertEqual(seen.list, [first], "认成画得了的那一个；帧率照旧压在上限上")
        XCTAssertEqual(session.negotiated, first, "编排器读到的是认下的，不是接收端说的 1706")
        XCTAssertEqual(asked.list, ["1706x960"])

        // 认完和现在一样的（1708 → 1704）、认不了的（太矮）：都不报，现在的格式不动。
        sink.formats.send(Self.picture(1708, 960))
        try await waitUntil("1708 问过了") { asked.list.count == 2 }
        sink.formats.send(Self.picture(1280, 400))
        try await waitUntil("太矮的问过了") { asked.list.count == 3 }
        XCTAssertEqual(session.negotiated, first)
        XCTAssertEqual(seen.list, [first])
        // 认不了的那个尺寸又说一遍、这回帧率也变了：尺寸问过了不再问，还是现在的；帧率的变化照报。
        sink.formats.send(Self.picture(1280, 400, fps: 20))
        try await waitUntil("帧率的变化报出来了") { seen.list.count == 2 }
        XCTAssertEqual(seen.list.last, Self.picture(1704, 960, fps: 20))
        XCTAssertEqual(asked.list.count, 3, "同一个尺寸不问第二遍")
        // 真变了的照报。
        sink.formats.send(Self.picture(1600, 900))
        try await waitUntil("换了尺寸的报出来了") { seen.list.count == 3 }
        let resized = Self.picture(1600, 900, fps: 30)
        XCTAssertEqual(seen.list.last, resized)
        XCTAssertEqual(session.negotiated, resized)
        XCTAssertEqual(asked.list, ["1706x960", "1708x960", "1280x400", "1600x900"])

        // 尺寸还是现在用着的、只改帧率：不问，照报。
        sink.formats.send(Self.picture(1600, 900, fps: 20))
        try await waitUntil("又一个报出来了") { seen.list.count == 4 }
        XCTAssertEqual(seen.list.last, Self.picture(1600, 900, fps: 20))
        XCTAssertEqual(asked.list.count, 4)
    }

    /// 认像素只对「画面多大由我们定」的接收端：尺寸由对端定的（亿连车机说多大就得是多大），给了认法也不用。
    func testFittingIsNotAppliedToAReceiverThatDictatesItsOwnSize() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let inner = FixedFormatSink(format: format)
        let asked = Asked()
        let session = try await CastPipeline.limited(
            inner, by: CastSettings(maxFrameRate: 30), sourceProvidesAudio: false,
            startingAt: (1704, 960),
            fit: { width, height in
                asked.note(width, height)
                return nil
            }
        ).connect(to: peer, env: env)
        XCTAssertEqual([session.negotiated.width, session.negotiated.height], [1280, 720], "记着的像素它也不理会")
        let changes = BoundedStreamIterator(session.formatChanges)
        let current = try await changes.next()
        XCTAssertEqual(current, session.negotiated, "照旧先给当前值")
        inner.formats.send(Self.picture(2348, 816))
        let resized = try await changes.next()
        XCTAssertEqual([resized?.width, resized?.height], [2348, 816], "车机说多大就是多大")
        XCTAssertEqual(asked.list, [])
    }

    /// 记着的像素：先按「分辨率上限」收紧，再从它起步；超过上限的、不是偶数的不认。估格式时用的是同一套。
    func testAReceiverStartsAtTheRememberedPixelsWithinTheResolutionLimit() async throws {
        let peer = DiscoveredPeer(id: "viewer-1", name: "观众", sinkID: SinkID("adoptable"))
        let source = SourceCapabilities(
            codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: false)
        let cases: [(CastSettings, (width: Int, height: Int)?, [Int])] = [
            (CastSettings(), nil, [1920, 1080]),
            (CastSettings(), (1704, 960), [1704, 960]),
            (CastSettings(), (1705, 960), [1920, 1080]),
            (CastSettings(), (2556, 1440), [1920, 1080]),
            (CastSettings(resolution: .hd720), (1704, 960), [1280, 720]),
            (CastSettings(resolution: .hd720), (1280, 660), [1280, 660]),
        ]
        for (settings, pixels, expected) in cases {
            let why = "\(settings.resolution) 记着 \(String(describing: pixels))"
            let session = try await CastPipeline.limited(
                AdoptableSink(), by: settings, sourceProvidesAudio: false, startingAt: pixels
            ).connect(to: peer, env: env)
            XCTAssertEqual([session.negotiated.width, session.negotiated.height], expected, why)
            let likely = CastPipeline.likelyFormat(
                of: AdoptableSink(), with: source, by: settings, startingAt: pixels)
            XCTAssertEqual(likely, session.negotiated, "估的和真谈成的一样：\(why)")
        }
    }

    /// 车载界面这一类内容源认哪个像素。「自动」下的数是照算法算的（真机上跑过的只有 1920×1080 和 1904×672）。
    func testThePixelsAPhoneDrawnSourceTakesForAViewersScreen() {
        func fitted(_ width: Int, _ height: Int, _ choice: InterfaceSizeChoice? = nil) -> [Int]? {
            CastPipeline.phoneDrawnSize(near: width, height: height, for: choice).map {
                [$0.width, $0.height]
            }
        }
        // 自动：不超过说的那么大、手机又正好按它直接画的最大的那一个。
        XCTAssertEqual(fitted(1920, 1080), [1920, 1080])
        XCTAssertEqual(fitted(1707, 960), [1704, 960])
        XCTAssertEqual(fitted(2560, 1440), [2556, 1440])
        XCTAssertEqual(fitted(1904, 672), [1904, 672], "不到 720 高的：2 倍图那一组")
        XCTAssertEqual(fitted(1905, 673), [1904, 672])
        XCTAssertNil(fitted(1280, 400), "太矮：没有直接画的办法")
        XCTAssertNil(fitted(1080, 1920), "竖着的不认")
        XCTAssertNil(fitted(0, 0))
        // 配了 DPI（或者直接填了毫米）：屏幕多少像素就要多少，只取成偶数；竖着的、太矮的照样不认
        // （不到 480 高：手机最小的画布都比它大，内容源那头也会把它拉回去）。
        for choice in [InterfaceSizeChoice.dotsPerInch(160), .physicalWidth(millimeters: 300)] {
            XCTAssertEqual(fitted(1707, 961, choice), [1706, 960])
            XCTAssertEqual(fitted(1280, 481, choice), [1280, 480], "正好够高")
            XCTAssertNil(fitted(1280, 479, choice), "取成偶数是 478：太矮")
            XCTAssertNil(fitted(1280, 400, choice))
            XCTAssertNil(fitted(400, 240, choice))
            XCTAssertNil(fitted(1080, 1920, choice))
            XCTAssertNil(fitted(1, 1, choice))
        }
    }

    /// 每问一次记一笔：认了哪个，或者没认（那就是页面自己在缩）。
    func testEveryFitIsNoted() {
        let notes = RecordingNotes()
        let fit = CastPipeline.phoneDrawnFit(for: nil, number: 7, notes: notes)
        XCTAssertEqual(fit(1707, 960).map { [$0.width, $0.height] }, [1704, 960])
        XCTAssertNil(fit(1280, 400))
        let lines = notes.notes(about: "cast.picture.fit").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(
            lines, ["n=7 asked=1707x960 outcome=fitted to=1704x960", "n=7 asked=1280x400 outcome=kept"])
    }

    /// 订阅「格式变化」的任务被取消：等着的那一下马上返回，里层的订阅也退掉。
    func testCancellingAFormatSubscriptionReleasesTheInnerOne() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let inner = FixedFormatSink(format: format)
        let session = try await TailoredSink(inner: inner, maxFrameRate: 30, sourceProvidesAudio: false)
            .connect(to: peer, env: env)
        let formats = inner.formats
        let seen = Tally()
        let watcher = Task {
            let changes = session.formatChanges
            // 订阅里层与读取首个当前格式分属两步。此处故意拉开两者间隔，验证用例必须等到读出首值后再取消，
            // 否则取消抢在读取之前会导致一个值也读不到。
            try? await Task.sleep(nanoseconds: 30_000_000)
            for await _ in changes { seen.add() }
        }
        try await waitUntil("读到了当前的格式") { seen.count == 1 }
        XCTAssertEqual(formats.subscriberCount, 1, "这时订着里层")
        watcher.cancel()
        try await withTimeout("被取消的订阅应当马上结束", seconds: 5) { await watcher.value }
        XCTAssertEqual(seen.count, 1, "只拿到过当前的格式")
        try await waitUntil("里层的订阅退掉") { formats.subscriberCount == 0 }
    }

    func testFrameRateLimitOnlyLowersTheRate() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let fast = FixedFormatSink(format: format)

        let capped = try await TailoredSink(inner: fast, maxFrameRate: 30, sourceProvidesAudio: false)
            .connect(to: peer, env: env)
        XCTAssertEqual(
            capped.negotiated,
            NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false),
            "帧率压到上限，尺寸与编码不动")

        let roomy = try await TailoredSink(inner: fast, maxFrameRate: 120, sourceProvidesAudio: false)
            .connect(to: peer, env: env)
        XCTAssertEqual(roomy.negotiated.fps, 60, "上限比协商值高时不抬高帧率")

        let floor = try await TailoredSink(inner: fast, maxFrameRate: 0, sourceProvidesAudio: false)
            .connect(to: peer, env: env)
        XCTAssertEqual(floor.negotiated.fps, 1)
    }

    /// 还没连上接收端时估它多半会谈成的格式：接收端的能力按设置收紧之后，和内容源的能力取交集。
    /// 尺寸自己定的接收端按这个估出来的，就是它连上之后经 `limited` 那一层报出来的。
    func testTheLikelyFormatIsWhatASelfSizedReceiverWouldNegotiateUnderTheSettings() async throws {
        let source = SourceCapabilities(
            codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: true)
        let sink = SelfSizedSink(
            format: NegotiatedFormat(width: 1920, height: 1080, fps: 60, videoCodec: .h264, hasAudio: false))
        let peer = DiscoveredPeer(id: "self-1", name: "自己定尺寸的", sinkID: sink.id)
        for settings in [
            CastSettings(), CastSettings(resolution: .hd720), CastSettings(maxFrameRate: 30),
            CastSettings(resolution: .hd720, maxFrameRate: 30),
        ] {
            let likely = CastPipeline.likelyFormat(of: sink, with: source, by: settings)
            let actual = try await CastPipeline.limited(sink, by: settings, sourceProvidesAudio: true)
                .connect(to: peer, env: env).negotiated
            XCTAssertEqual(likely, actual, "\(settings.resolution) / \(settings.maxFrameRate) 帧")
        }
        XCTAssertEqual(
            CastPipeline.likelyFormat(of: sink, with: source, by: CastSettings()),
            NegotiatedFormat(width: 1920, height: 1080, fps: 60, videoCodec: .h264, hasAudio: false))
        XCTAssertEqual(
            CastPipeline.likelyFormat(
                of: sink, with: source, by: CastSettings(resolution: .hd720, maxFrameRate: 30)),
            NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false),
            "分辨率上限、帧率上限都算进去")
    }

    /// 这一遍的声音留给手机自己走（「投屏时传输声音」关着开的投）：有事要办的接收端（`AudioLeftToPhoneAware`）
    /// 换成它知道这件事的那一份去连；声音经投屏走的那一遍用原来的；不认这回事的接收端两种都原样。
    func testACastThatLeavesAudioToThePhoneConnectsThroughTheSinkMadeForIt() async throws {
        let connected = ConnectedAs()
        let aware = AudioAwareSink(connected: connected)
        let peer = DiscoveredPeer(id: "aware-1", name: "认得声音去向的", sinkID: aware.id)
        _ = try await CastPipeline.limited(aware, by: CastSettings(), sourceProvidesAudio: true)
            .connect(to: peer, env: env)
        _ = try await CastPipeline.limited(
            aware, by: CastSettings(), sourceProvidesAudio: false, leavesAudioToThePhone: true
        ).connect(to: peer, env: env)
        _ = try await CastPipeline.limited(
            aware, by: CastSettings(), sourceProvidesAudio: true, leavesAudioToThePhone: false
        ).connect(to: peer, env: env)
        XCTAssertEqual(connected.list, ["carrying", "leaving", "carrying"])

        let plain = SelfSizedSink()
        let limited = CastPipeline.limited(
            plain, by: CastSettings(), sourceProvidesAudio: false, leavesAudioToThePhone: true)
        XCTAssertEqual(limited.id, plain.id)
        let session = try await limited.connect(
            to: DiscoveredPeer(id: "self-1", name: "自己定尺寸的", sinkID: plain.id), env: env)
        XCTAssertEqual(session.negotiated.width, 1920, "不认这回事的接收端原样用")
    }

    /// 内容源的能力也算数（它出不了那么大、那么快就按它的）；两头没有共同的编码就估不出来。
    func testTheLikelyFormatIsBoundedByTheSourceAndNeedsACommonCodec() {
        let sink = SelfSizedSink()
        let modest = SourceCapabilities(
            codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 20, providesAudio: false)
        XCTAssertEqual(
            CastPipeline.likelyFormat(of: sink, with: modest, by: CastSettings()),
            NegotiatedFormat(width: 1280, height: 720, fps: 20, videoCodec: .h264, hasAudio: false))
        let other = SourceCapabilities(
            codecs: [.h265], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, providesAudio: false)
        XCTAssertNil(CastPipeline.likelyFormat(of: sink, with: other, by: CastSettings()))
    }

    func testAudioIsNegotiatedOnlyWhenBothEndsAgree() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let withSound = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true)
        func negotiated(sink: NegotiatedFormat, source: Bool) async throws -> Bool {
            try await TailoredSink(
                inner: FixedFormatSink(format: sink), maxFrameRate: 30, sourceProvidesAudio: source
            ).connect(to: peer, env: env).negotiated.hasAudio
        }
        let both = try await negotiated(sink: withSound, source: true)
        XCTAssertTrue(both, "接收端收、源也出")
        let silentSource = try await negotiated(sink: withSound, source: false)
        XCTAssertFalse(silentSource, "接收端收声音，但这一次的源没有声音：不算带声音")
        let deafSink = try await negotiated(sink: format, source: true)
        XCTAssertFalse(deafSink, "源有声音，接收端不收")
        let neither = try await negotiated(sink: format, source: false)
        XCTAssertFalse(neither)
    }

    func testTheAudioControlsReachTheInnerSession() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let inner = FixedFormatSink(format: format)
        let session = try await TailoredSink(inner: inner, maxFrameRate: 30, sourceProvidesAudio: true)
            .connect(to: peer, env: env)

        await session.pauseAudio()
        await session.resumeAudio()
        await session.pauseAudio()
        XCTAssertEqual(inner.audio.calls, ["pause", "resume", "pause"], "停与恢复原样转到里层")

        // 状态流也是里层的那一条：先给当前状态，之后每变一次给一个；几处各订各的。
        let first = BoundedStreamIterator(session.audioOutputChanges)
        let initial = try await first.next()
        XCTAssertEqual(initial, .idle)
        inner.audio.states.send(.playing)
        let second = BoundedStreamIterator(session.audioOutputChanges)
        let late = try await second.next()
        XCTAssertEqual(late, .playing, "后订的先拿到当前状态")
        inner.audio.states.send(.displaced)
        let firstNext = try await first.next()
        let firstAfter = try await first.next()
        XCTAssertEqual([firstNext, firstAfter], [.playing, .displaced], "先订的一个不漏")
        let secondNext = try await second.next()
        XCTAssertEqual(secondNext, .displaced)
    }

    /// 「接收端在不在投屏页面」是里层会话的那一条：包装层不转的话，编排器永远看不到接收端切走了。
    func testThePresenceOfTheReceiverComesFromTheInnerSession() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let inner = FixedFormatSink(format: format)
        let session = try await TailoredSink(inner: inner, maxFrameRate: 30, sourceProvidesAudio: true)
            .connect(to: peer, env: env)

        let changes = BoundedStreamIterator(session.presenceChanges)
        let initial = try await changes.next()
        XCTAssertEqual(initial, .presenting, "先给当前状态")
        inner.presence.send(.away)
        inner.presence.send(.presenting)
        let left = try await changes.next()
        let back = try await changes.next()
        XCTAssertEqual([left, back], [.away, .presenting])
        inner.presence.finish()
        let end = try await changes.next()
        XCTAssertNil(end, "里层会话收尾，这条也结束")
    }

    /// 「接收端跟不跟得上」也是里层会话的那一条：包装层不转的话，用到的是协议的默认实现（一个值都不出），
    /// 上层永远不知道这台接收端跟不上。
    func testWhetherTheReceiverKeepsUpComesFromTheInnerSession() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let inner = FixedFormatSink(format: format)
        let session = try await TailoredSink(inner: inner, maxFrameRate: 30, sourceProvidesAudio: true)
            .connect(to: peer, env: env)

        let changes = BoundedStreamIterator(session.paceChanges)
        let initial = try await changes.next()
        XCTAssertEqual(initial, .keepingUp, "先给当前状态")
        inner.pace.send(.fallingBehind(why: .receiver, takenPerSecond: 40))
        let behind = try await changes.next()
        XCTAssertEqual(behind, .fallingBehind(why: .receiver, takenPerSecond: 40))
        inner.pace.finish()
        let end = try await changes.next()
        XCTAssertNil(end, "里层会话收尾，这条也结束")
    }

    /// 「接收端明确不接受这台手机」的原因是里层会话报的：包装层不转的话，编排器看不到，只会一直重连。
    func testTheReceiversRejectionComesFromTheInnerSession() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let inner = FixedFormatSink(format: format)
        let session = try await TailoredSink(inner: inner, maxFrameRate: 30, sourceProvidesAudio: true)
            .connect(to: peer, env: env)
        XCTAssertNil(session.terminalFailure, "没有这回事的时候是 nil")
        inner.rejection.set(ProtocolError.authenticationFailed("没有激活"))
        XCTAssertEqual(session.terminalFailure as? ProtocolError, .authenticationFailed("没有激活"))
    }

    /// 接收端取画面的累计数也是里层会话的。
    func testThePullStatisticsComeFromTheInnerSession() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let session = try await TailoredSink(
            inner: FixedFormatSink(format: format), maxFrameRate: 30, sourceProvidesAudio: true
        ).connect(to: peer, env: env)
        XCTAssertEqual(session.pullStats, SinkPullStats(pulls: 7, emptyPulls: 2, waitNanos: 3_000_000))
    }

    /// 给人看的实时状态里接收端这一头的数也是里层会话的：包装层不转的话用到的是协议的默认实现（nil），
    /// 界面上「传输」那一行永远是空的。
    func testTheLiveStatsComeFromTheInnerSession() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let session = try await TailoredSink(
            inner: FixedFormatSink(format: format), maxFrameRate: 30, sourceProvidesAudio: true
        ).connect(to: peer, env: env)
        XCTAssertEqual(
            session.liveStats,
            SinkLiveStats(
                videoFramesSent: 31, videoFramesDropped: 4, queueClears: 1, backlog: .milliseconds(120),
                viewers: 2))
    }

    /// 接收端自己说的有没有麦克风也是里层会话的：包装层不转的话用到的是协议的默认实现（nil），等于这台车机
    /// 从来没说过。
    func testWhetherTheReceiverHasAMicrophoneComesFromTheInnerSession() async throws {
        let peer = DiscoveredPeer(id: "fixed-1", name: "固定格式", sinkID: SinkID("fixed"))
        let session = try await TailoredSink(
            inner: FixedFormatSink(format: format), maxFrameRate: 30, sourceProvidesAudio: true
        ).connect(to: peer, env: env)
        XCTAssertEqual(session.receiverHasMicrophone, false)
    }

    func testTailoredSinkIsOtherwiseTransparent() async throws {
        let fast = FixedFormatSink(format: format)
        let limited = TailoredSink(inner: fast, maxFrameRate: 30, sourceProvidesAudio: false)
        XCTAssertEqual(limited.id, fast.id)
        XCTAssertEqual(limited.capabilities, fast.capabilities)
        // 「网络要断之前先收场」也原样转：不转的话亿连车机那一种永远是默认的「不要」。
        XCTAssertFalse(limited.wantsGoodbyeBeforeLinkLoss)
        let clingy = TailoredSink(
            inner: FixedFormatSink(format: format, wantsGoodbyeBeforeLinkLoss: true), maxFrameRate: 30,
            sourceProvidesAudio: false)
        XCTAssertTrue(clingy.wantsGoodbyeBeforeLinkLoss)
        // 「一次投屏开始了」也转给里层：不转的话浏览器接收端分不清这一次投屏和上一次。
        limited.castBegins()
        limited.castBegins()
        XCTAssertEqual(fast.castsBegun.value, 2)
        let env = self.env
        let discovered = try await withTimeout("发现的结果列完、流结束", seconds: 10) {
            var discovered: [DiscoveredPeer] = []
            for await peer in limited.discover(env: env) { discovered.append(peer) }
            return discovered
        }
        XCTAssertEqual(discovered.map(\.id), ["fixed-1"])
        let events = try await withTimeout("接收端事件报完、流结束", seconds: 10) {
            var events: [PeerEvent] = []
            for try await event in limited.peerEvents(env: env) { events.append(event) }
            return events
        }
        XCTAssertEqual(events.count, 1)
    }
}
