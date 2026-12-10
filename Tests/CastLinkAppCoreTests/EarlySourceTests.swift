import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

private let small = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
private let slower = NegotiatedFormat(width: 1280, height: 720, fps: 24, videoCodec: .h264, hasAudio: false)
private let withSound = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true)
private let large = NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)

private let parameterSets = Data([0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1F, 0, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80])

/// 带画面的关键帧（参数集 + 关键片）。
private func keyPicture(_ pts: Int64) -> MediaFrame {
    .video(
        VideoFrame(
            codec: .h264, annexB: parameterSets + Data([0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00]), ptsNanos: pts,
            keyframe: true))
}

/// 增量帧。
private func delta(_ pts: Int64) -> MediaFrame {
    .video(
        VideoFrame(
            codec: .h264, annexB: Data([0, 0, 0, 1, 0x41, 0x9A, 0x24, 0x6C]), ptsNanos: pts, keyframe: false))
}

/// 只带参数集的单元：标着「关键帧」，可是里面没有画面（车载界面的源在画面口连上之后先交这么一个）。
private func parameterSetsOnly(_ pts: Int64) -> MediaFrame {
    .video(VideoFrame(codec: .h264, annexB: parameterSets, ptsNanos: pts, keyframe: true))
}

private func sound(_ pts: Int64) -> MediaFrame {
    .audio(
        AudioFrame(
            encoding: .pcm, payload: Data(repeating: 0, count: 8), ptsNanos: pts, sampleRate: 44100,
            channels: 2))
}

private func pts(_ frame: MediaFrame?) -> Int64? {
    switch frame {
    case .video(let video)?: return video.ptsNanos
    case .audio(let audio)?: return audio.ptsNanos
    default: return nil
    }
}

/// 帧一个个放进来、一个个被取走的信箱：数着被取过几次（取的人等在里面也算一次），取的任务被取消就
/// 到此为止（和 `AsyncStream` 一样）。
private final class FrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [MediaFrame] = []
    private var finished = false
    private var waiter: CheckedContinuation<MediaFrame?, Never>?
    private var pullCount = 0

    /// 被取过几次（正等在里面的那一次也算）。
    var pulls: Int { lock.withLock { pullCount } }

    func put(_ frame: MediaFrame) {
        let waiting = lock.withLock { () -> CheckedContinuation<MediaFrame?, Never>? in
            guard let waiting = waiter else {
                queue.append(frame)
                return nil
            }
            waiter = nil
            return waiting
        }
        waiting?.resume(returning: frame)
    }

    func finish() {
        let waiting = lock.withLock { () -> CheckedContinuation<MediaFrame?, Never>? in
            finished = true
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(returning: nil)
    }

    func next() async -> MediaFrame? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<MediaFrame?, Never>) in
                let ready = lock.withLock { () -> MediaFrame?? in
                    pullCount += 1
                    if !queue.isEmpty { return .some(queue.removeFirst()) }
                    if finished { return .some(nil) }
                    waiter = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            finish()
        }
    }
}

/// 听用例指挥的内容源：帧由用例放进信箱；记着被怎么调过。
private final class ScriptedSource: ProjectionSource, @unchecked Sendable {
    struct Broken: Error {}

    let id = SourceID("scripted")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: true,
        firstPictureComesLater: true)
    let mailbox = FrameMailbox()

    private let startFails: Bool
    private let holdsStart: Bool
    private let startYieldsToCancellation: Bool
    private var cancelledStarts = 0
    private var startGate: CheckedContinuation<Void, Never>?
    private var startReleased = false
    private let stopEndsTheStream: Bool
    private let holdsStop: Bool
    private var stopGate: [CheckedContinuation<Void, Never>] = []
    private var stopReleased = false
    private let reformats: Bool
    private let ending: ContentSourceEnding?
    private let interruption: ContentSourceInterruption?
    private let lock = NSLock()
    private var startFormats: [NegotiatedFormat] = []
    private var injectedEvents: [InputEvent] = []
    private var reformatRequests: [NegotiatedFormat] = []
    private var displaysGiven: [SourceDisplay] = []
    private var stops = 0
    private var listener: (@Sendable (SourceActivity) -> Void)?

    /// - Parameters:
    ///   - holdsStart: `start` 卡住，等 `releaseStart()`（或者 `stop()`）才返回。
    ///   - startYieldsToCancellation: 卡着的 `start` 所在任务被取消时当场以取消收手（真的内容源这样）；不给
    ///     就不理会取消，只认 `releaseStart()` / `stop()`。
    ///   - holdsStop: `stop()` 卡住，等 `releaseStop()` 才返回（被喊停的次数在卡住之前就数上了）。
    init(
        startFails: Bool = false, holdsStart: Bool = false, startYieldsToCancellation: Bool = false,
        stopEndsTheStream: Bool = true,
        holdsStop: Bool = false, reformats: Bool = false, ending: ContentSourceEnding? = nil,
        interruption: ContentSourceInterruption? = nil
    ) {
        self.startFails = startFails
        self.holdsStart = holdsStart
        self.startYieldsToCancellation = startYieldsToCancellation
        self.holdsStop = holdsStop
        self.stopEndsTheStream = stopEndsTheStream
        self.reformats = reformats
        self.ending = ending
        self.interruption = interruption
    }

    var started: [NegotiatedFormat] { lock.withLock { startFormats } }
    /// 卡着的 `start` 因为被取消而收手过几次。
    var startsCancelled: Int { lock.withLock { cancelledStarts } }
    var injected: [InputEvent] { lock.withLock { injectedEvents } }
    var reformatted: [NegotiatedFormat] { lock.withLock { reformatRequests } }
    var displays: [SourceDisplay] { lock.withLock { displaysGiven } }
    func useDisplay(_ display: SourceDisplay) { lock.withLock { displaysGiven.append(display) } }
    private var microphoneBlocks: [MicrophoneAudio] = []
    private var microphoneRate: Int?
    var microphoneAudio: [MicrophoneAudio] { lock.withLock { microphoneBlocks } }
    /// 这个源从现在起说它要这个采样率的麦克风（nil：不要）。
    func wantMicrophone(_ sampleRate: Int?) { lock.withLock { microphoneRate = sampleRate } }
    func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        let wanted = lock.withLock { microphoneRate }.map { MicrophoneRequest(sampleRate: $0) }
        return AsyncStream { continuation in
            continuation.yield(wanted)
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
    var stopCount: Int { lock.withLock { stops } }
    func report(_ activity: SourceActivity) { lock.withLock { listener }?(activity) }

    func releaseStart() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            startReleased = true
            defer { startGate = nil }
            return startGate
        }
        waiting?.resume()
    }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        lock.withLock { startFormats.append(prefer) }
        if holdsStart {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let proceed = lock.withLock { () -> Bool in
                        if startReleased { return true }
                        startGate = continuation
                        return false
                    }
                    if proceed { continuation.resume() }
                }
            } onCancel: {
                if startYieldsToCancellation { releaseStart() }
            }
            if startYieldsToCancellation, Task.isCancelled {
                lock.withLock { cancelledStarts += 1 }
                throw CancellationError()
            }
        }
        if startFails { throw Broken() }
        let mailbox = self.mailbox
        return AsyncStream(unfolding: { await mailbox.next() })
    }

    func inject(_ event: InputEvent) async { lock.withLock { injectedEvents.append(event) } }

    func reformat(to format: NegotiatedFormat) async -> Bool {
        lock.withLock { reformatRequests.append(format) }
        return reformats
    }

    func releaseStop() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            stopReleased = true
            defer { stopGate = [] }
            return stopGate
        }
        waiting.forEach { $0.resume() }
    }

    func stop() async {
        lock.withLock { stops += 1 }
        releaseStart()
        if stopEndsTheStream { mailbox.finish() }
        guard holdsStop else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let proceed = lock.withLock { () -> Bool in
                if stopReleased { return true }
                stopGate.append(continuation)
                return false
            }
            if proceed { continuation.resume() }
        }
    }

    func endingBeforeFirstPicture() async -> ContentSourceEnding? { ending }
    func endingAfterPicture() async -> ContentSourceInterruption? { interruption }

    func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        lock.withLock { listener = onChange }
    }
}

/// 依次交出事先备好的内容源（先起的那一个、没接成时新起的那一个）。
private final class SourceShelf: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [ScriptedSource]
    private var taken = 0

    init(_ sources: [ScriptedSource]) { waiting = sources }

    var made: Int { lock.withLock { taken } }

    func make() -> any ProjectionSource {
        lock.withLock {
            taken += 1
            return waiting.isEmpty ? ScriptedSource() : waiting.removeFirst()
        }
    }
}

private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var activities: [SourceActivity] = []
    private var earlyStarts = 0

    var all: [SourceActivity] { lock.withLock { activities } }
    var earlyStartCount: Int { lock.withLock { earlyStarts } }
    func hear(_ activity: SourceActivity) { lock.withLock { activities.append(activity) } }
    func startedEarly() { lock.withLock { earlyStarts += 1 } }
}

/// 把流包起来，好在几处接着取。
private final class Puller: @unchecked Sendable {
    private var iterator: AsyncStream<MediaFrame>.AsyncIterator
    init(_ stream: AsyncStream<MediaFrame>) { iterator = stream.makeAsyncIterator() }
    func next() async -> MediaFrame? { await iterator.next() }
}

/// 内容源先于接收端起来（`EarlySource`）：接上之前的帧丢掉，接上之后从一个带画面的关键帧开始交；
/// 接不上的时候停掉先起的、照平常的次序新起一个。
final class EarlySourceTests: XCTestCase {
    private let clock = VirtualClock()
    private let notes = RecordingNotes()
    private var env: RuntimeEnv {
        RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes)
    }

    private func makeEarly(
        _ first: ScriptedSource, then shelf: SourceShelf = SourceShelf([]), format: NegotiatedFormat = small
    ) -> EarlySource {
        EarlySource(
            first: first, make: { shelf.make() }, format: format, number: 7, clock: clock, notes: notes)
    }

    private func fields(_ topic: String) -> [[String: String]] {
        notes.notes(about: topic).map { note in
            Dictionary(note.fields.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// 先起：内容源按记着的格式起来，记一笔；接上之前出的帧一帧不留。接上的那一刻要一个关键帧，
    /// 带画面的关键帧到之前的增量帧不交；声音照交，只带参数集的单元也照交（但它不算关键帧）。
    func testFramesBeforeTheReceiverConnectsAreDroppedAndDeliveryStartsAtAKeyPicture() async throws {
        let first = ScriptedSource()
        let early = makeEarly(first)
        early.begin(env: env)
        try await waitUntil("先起的那一个起来了") { first.started == [small] }
        XCTAssertEqual(
            fields("cast.source.early"),
            [
                [
                    "n": "7", "width": "1280", "height": "720", "fps": "30", "codec": "h264",
                    "basis": "remembered",
                ]
            ])

        for frame in [keyPicture(1), delta(2), sound(3), delta(4)] { first.mailbox.put(frame) }
        try await waitUntil("四帧都被取走了，正等第五帧") { first.mailbox.pulls == 5 }
        clock.advance(by: .milliseconds(1500))

        let frames = Puller(try await early.start(prefer: small, env: env))
        XCTAssertEqual(
            fields("cast.source.attach"),
            [["n": "7", "outcome": "joined", "earlyMs": "1500", "dropped": "3", "droppedAudio": "1"]])
        XCTAssertEqual(first.injected, [.keyframeRequest], "接上的那一刻向内容源要了关键帧")
        XCTAssertEqual(first.started, [small], "没有再起一次")
        XCTAssertEqual(first.reformatted, [], "格式一样，不用换")

        for frame in [delta(5), parameterSetsOnly(6), delta(7), sound(8), keyPicture(9), delta(10)] {
            first.mailbox.put(frame)
        }
        clock.advance(by: .milliseconds(40))
        var delivered: [Int64?] = []
        for _ in 0..<4 { delivered.append(pts(await frames.next())) }
        XCTAssertEqual(delivered, [6, 8, 9, 10], "参数集、声音照交；增量帧要等带画面的关键帧之后")
        XCTAssertEqual(fields("cast.source.keyframe"), [["n": "7", "skipped": "2", "afterMs": "40"]])
        await early.stop()
    }

    /// 接上之后不抢着取：下游取一帧，才向内容源要一帧（内容源自己的背压照旧生效）。
    func testAfterAttachingFramesArePulledOnlyWhenTheCoordinatorAsks() async throws {
        let first = ScriptedSource()
        let early = makeEarly(first)
        early.begin(env: env)
        try await waitUntil("先起的那一个在等第一帧") { first.mailbox.pulls == 1 }
        let frames = Puller(try await early.start(prefer: small, env: env))
        for index in 1...6 { first.mailbox.put(keyPicture(Int64(index))) }

        let one = await frames.next()
        let two = await frames.next()
        XCTAssertEqual([pts(one), pts(two)], [1, 2])
        XCTAssertEqual(first.mailbox.pulls, 2, "交出去两帧，就只向内容源要过两次")
        await early.stop()
    }

    /// 接收端要的尺寸和先起用的不一样：先起的停掉，照平常的次序新起一个，记一笔原因。新起的那一个的帧
    /// 原样交（它的第一帧本来就是关键帧，不用另外要、也不挡）。
    func testADifferentSizeStopsTheEarlyOneAndStartsAFreshOne() async throws {
        let (first, second) = (ScriptedSource(), ScriptedSource())
        let shelf = SourceShelf([second])
        let early = makeEarly(first, then: shelf)
        early.begin(env: env)
        try await waitUntil("先起的那一个在等第一帧") { first.mailbox.pulls == 1 }
        first.mailbox.put(keyPicture(1))
        try await waitUntil("那一帧被取走了") { first.mailbox.pulls == 2 }
        clock.advance(by: .milliseconds(300))

        let frames = Puller(try await early.start(prefer: large, env: env))
        XCTAssertEqual(first.stopCount, 1, "先起的那一个停了")
        XCTAssertEqual(second.started, [large], "新起的按接收端现在要的来")
        XCTAssertEqual(shelf.made, 1)
        XCTAssertEqual(
            fields("cast.source.attach"),
            [
                [
                    "n": "7", "outcome": "restarted", "reason": "format", "earlyMs": "300", "dropped": "1",
                    "droppedAudio": "0", "from": "1280x720@30 h264", "to": "1920x1080@30 h264",
                ]
            ])
        XCTAssertEqual(second.injected, [], "新起的不用另外要关键帧")

        second.mailbox.put(delta(5))
        let delivered = await frames.next()
        XCTAssertEqual(pts(delivered), 5, "新起的那一个交什么就是什么")
        XCTAssertEqual(fields("cast.source.keyframe").count, 0)

        // 之后的回注、换格式、显示设定、喊停、问原因，找的都是新起的那一个。
        await early.inject(.nightMode(true))
        _ = await early.reformat(to: slower)
        early.useDisplay(SourceDisplay(physicalWidthMM: 318))
        XCTAssertEqual(second.injected, [.nightMode(true)])
        XCTAssertEqual(second.reformatted, [slower])
        XCTAssertEqual(second.displays, [SourceDisplay(physicalWidthMM: 318)])
        XCTAssertEqual(first.injected, [])
        XCTAssertEqual(first.displays, [])
        // 麦克风也一样：要不要问的是新起的那一个，声音交给新起的那一个。
        first.wantMicrophone(8000)
        second.wantMicrophone(24000)
        var wanted: [MicrophoneRequest?] = []
        for await request in early.microphoneRequests() { wanted.append(request) }
        XCTAssertEqual(wanted, [MicrophoneRequest(sampleRate: 24000)])
        let block = MicrophoneAudio(sampleRate: 24000, pcm: Data(repeating: 3, count: 960))
        early.deliverMicrophoneAudio(block)
        XCTAssertEqual(second.microphoneAudio, [block])
        XCTAssertEqual(first.microphoneAudio, [])
        // 声音归不归接收端别的音源、对端把声音要回去了没有，也一样。
        await early.setReceiverHoldsAudio(true)
        XCTAssertEqual(second.receiverHolds, [true])
        XCTAssertEqual(first.receiverHolds, [])
        var reclaims = 0
        for await _ in await early.audioReclaims() { reclaims += 1 }
        XCTAssertEqual(reclaims, 1)
        await early.stop()
        XCTAssertEqual(second.stopCount, 1)
    }

    /// 先起的那一个没起来：照平常的次序新起一个（它再起不来，错照常抛给编排器）。
    func testAnEarlyOneThatFailedToStartIsReplaced() async throws {
        let (first, second) = (ScriptedSource(startFails: true), ScriptedSource())
        let early = makeEarly(first, then: SourceShelf([second]))
        early.begin(env: env)
        try await waitUntil("先起的那一个试过了") { first.started == [small] }

        _ = try await early.start(prefer: small, env: env)
        XCTAssertEqual(second.started, [small])
        let attach = try XCTUnwrap(fields("cast.source.attach").first)
        XCTAssertEqual([attach["outcome"], attach["reason"]], ["restarted", "failed"])
        XCTAssertNotNil(attach["error"], "带上它为什么没起来")
        await early.stop()
    }

    func testWhenTheFreshOneAlsoFailsTheErrorReachesTheCoordinator() async throws {
        let (first, second) = (ScriptedSource(startFails: true), ScriptedSource(startFails: true))
        let early = makeEarly(first, then: SourceShelf([second]))
        early.begin(env: env)
        do {
            _ = try await early.start(prefer: small, env: env)
            XCTFail("新起的也起不来，应该抛错")
        } catch {
            XCTAssertTrue(error is ScriptedSource.Broken, "\(error)")
        }
        await early.stop()
    }

    /// 先起的那一个在接上之前自己结束了（等手机等到了它自己的时限）：照平常的次序新起一个。
    func testAnEarlyOneThatEndedBeforeAttachIsReplaced() async throws {
        let (first, second) = (ScriptedSource(), ScriptedSource())
        let early = makeEarly(first, then: SourceShelf([second]))
        early.begin(env: env)
        first.mailbox.finish()
        try await waitUntil("先起的那一个的帧流结束了") { early.earlyRunHasEnded }

        _ = try await early.start(prefer: small, env: env)
        XCTAssertEqual(second.started, [small])
        XCTAssertEqual(fields("cast.source.attach").first?["reason"], "ended")
        await early.stop()
    }

    /// 先起的那一个在接上之前以「再试也一样」的原因结束了（车机热点名称不是手机连着的那个、密码多半
    /// 不对）：不新起——新起的只会再把手机踢下网一次。编排器拿到的是一条已经结束的帧流；问原因，答的是它说的。
    func testAnEarlyOneThatEndedForGoodIsNotReplaced() async throws {
        for ending in [
            ContentSourceEnding.wifiNameMismatch, .wifiCredentialsFailed, .wifiRejoinTimedOut,
            .wifiRejoinedWithoutConnection,
        ] {
            let (first, second) = (ScriptedSource(ending: ending), ScriptedSource())
            let early = makeEarly(first, then: SourceShelf([second]))
            early.begin(env: env)
            first.mailbox.finish()
            try await waitUntil("先起的那一个的帧流结束了") { early.earlyRunHasEnded }
            let forGood = await early.earlyRunHasEndedForGood()
            XCTAssertTrue(forGood, "\(ending)")

            let stream = try await early.start(prefer: small, env: env)
            // 先看有没有新起：新起了的话下面那条流是新的那一个的，一帧都不会来，取帧会一直等下去。
            guard second.started.isEmpty else {
                XCTFail("\(ending)：不该新起一个")
                await early.stop()
                continue
            }
            var frames = stream.makeAsyncIterator()
            let frame = await frames.next()
            XCTAssertNil(frame, "\(ending)：一条已经结束的帧流")
            let answered = await early.endingBeforeFirstPicture()
            XCTAssertEqual(answered, ending)
            let attach = try XCTUnwrap(fields("cast.source.attach").last)
            XCTAssertEqual(
                [attach["outcome"], attach["reason"], attach["ending"]], ["gave_up", "ended", "\(ending)"])
            await early.stop()
        }
    }

    /// 先起的那一个根本没起来，说的也是这一种原因：一样不新起。
    func testAnEarlyOneThatFailedToStartForGoodIsNotReplaced() async throws {
        let (first, second) = (ScriptedSource(startFails: true, ending: .wifiNameMismatch), ScriptedSource())
        let early = makeEarly(first, then: SourceShelf([second]))
        early.begin(env: env)
        try await waitUntil("先起的那一个试过了") { first.started == [small] }

        let stream = try await early.start(prefer: small, env: env)
        guard second.started.isEmpty else {
            XCTFail("不该新起一个")
            await early.stop()
            return
        }
        var frames = stream.makeAsyncIterator()
        let frame = await frames.next()
        XCTAssertNil(frame)
        let attach = try XCTUnwrap(fields("cast.source.attach").last)
        XCTAssertEqual([attach["outcome"], attach["reason"]], ["gave_up", "failed"])
        await early.stop()
    }

    /// 蓝牙一键开投的那一次（`givesUpOnWiFiEnding: false`）：先起的那一个以那两种原因结束了，也照旧新起一个，
    /// 也不算「这一次到此为止」。那条路上 Wi‑Fi 是车机刚给的，先起的那一个早早判了「对不上」多半只是车机的
    /// 热点起得慢；编排器来接的时候手机已经在车机的网上、车机也找到了，这时放弃等于把已经连上的这一次判成
    /// 失败。
    func testOnACastThatJoinsWiFiFirstAnEarlyOneThatEndedOverTheWiFiIsStillReplaced() async throws {
        for ending in [
            ContentSourceEnding.wifiNameMismatch, .wifiCredentialsFailed, .wifiRejoinTimedOut,
            .wifiRejoinedWithoutConnection,
        ] {
            let (first, second) = (ScriptedSource(ending: ending), ScriptedSource())
            let shelf = SourceShelf([second])
            let early = EarlySource(
                first: first, make: { shelf.make() }, format: small, number: 7, clock: clock, notes: notes,
                givesUpOnWiFiEnding: false)
            early.begin(env: env)
            first.mailbox.finish()
            try await waitUntil("先起的那一个的帧流结束了") { early.earlyRunHasEnded }
            let forGood = await early.earlyRunHasEndedForGood()
            XCTAssertFalse(forGood, "\(ending)：这一种投屏不因此当场结束")

            _ = try await early.start(prefer: small, env: env)
            XCTAssertEqual(second.started, [small], "\(ending)：新起了一个")
            let attach = try XCTUnwrap(fields("cast.source.attach").last)
            XCTAssertEqual([attach["outcome"], attach["reason"]], ["restarted", "ended"], "\(ending)")
            await early.stop()
        }
    }

    /// 同上，先起的那一个根本没起来、说的也是这一种原因：一样新起一个。
    func testOnACastThatJoinsWiFiFirstAnEarlyOneThatFailedToStartOverTheWiFiIsStillReplaced() async throws {
        let (first, second) = (ScriptedSource(startFails: true, ending: .wifiNameMismatch), ScriptedSource())
        let shelf = SourceShelf([second])
        let early = EarlySource(
            first: first, make: { shelf.make() }, format: small, number: 7, clock: clock, notes: notes,
            givesUpOnWiFiEnding: false)
        early.begin(env: env)
        try await waitUntil("先起的那一个试过了") { first.started == [small] }

        _ = try await early.start(prefer: small, env: env)
        XCTAssertEqual(second.started, [small], "新起了一个")
        let attach = try XCTUnwrap(fields("cast.source.attach").last)
        XCTAssertEqual([attach["outcome"], attach["reason"]], ["restarted", "failed"])
        await early.stop()
    }

    /// 说得出原因、但不是那两种（手机没来连——可能只是一时的）：照旧新起一个。
    func testAnEarlyOneThatEndedForAnotherReasonIsStillReplaced() async throws {
        let (first, second) = (ScriptedSource(ending: .phoneDidNotConnect), ScriptedSource())
        let early = makeEarly(first, then: SourceShelf([second]))
        early.begin(env: env)
        first.mailbox.finish()
        try await waitUntil("先起的那一个的帧流结束了") { early.earlyRunHasEnded }
        let forGood = await early.earlyRunHasEndedForGood()
        XCTAssertFalse(forGood)

        _ = try await early.start(prefer: small, env: env)
        XCTAssertEqual(second.started, [small])
        await early.stop()
    }

    /// 只是带不带声音不一样：接上（画面那一路是一样的），并让内容源跟一下。
    func testADifferenceInSoundOnlyStillJoins() async throws {
        let first = ScriptedSource()
        let shelf = SourceShelf([])
        let early = makeEarly(first, then: shelf)
        early.begin(env: env)
        try await waitUntil("先起的那一个在等第一帧") { first.mailbox.pulls == 1 }

        _ = try await early.start(prefer: withSound, env: env)
        XCTAssertEqual(fields("cast.source.attach").first?["outcome"], "joined")
        XCTAssertEqual(first.reformatted, [withSound])
        XCTAssertEqual(shelf.made, 0, "没有新起")
        await early.stop()
    }

    /// 只是帧率不一样（设置里调了帧率上限、车机换了帧率）：不接。内容源的帧率是启动那一刻定的，接上去
    /// 就是一直按旧帧率出；停掉它，按现在要的帧率新起一个。记的那一笔里两头的帧率都写着。
    func testADifferentFrameRateStartsAFreshOne() async throws {
        let (first, second) = (ScriptedSource(), ScriptedSource())
        let shelf = SourceShelf([second])
        let early = makeEarly(first, then: shelf)
        early.begin(env: env)
        try await waitUntil("先起的那一个在等第一帧") { first.mailbox.pulls == 1 }

        _ = try await early.start(prefer: slower, env: env)
        XCTAssertEqual(first.stopCount, 1, "先起的那一个停了")
        XCTAssertEqual(first.reformatted, [], "没有指望它中途跟上")
        XCTAssertEqual(second.started, [slower], "新起的按现在要的帧率来")
        let attach = try XCTUnwrap(fields("cast.source.attach").first)
        XCTAssertEqual(
            [attach["outcome"], attach["reason"], attach["from"], attach["to"]],
            ["restarted", "format", "1280x720@30 h264", "1280x720@24 h264"])
        await early.stop()
    }

    /// 接收端连上的时候先起的那一个还没起完：等它起完再接，不另起一个。
    func testAttachingWaitsForAnEarlyStartThatIsStillInFlight() async throws {
        let first = ScriptedSource(holdsStart: true)
        let shelf = SourceShelf([])
        let early = makeEarly(first, then: shelf)
        let env = self.env
        early.begin(env: env)
        try await waitUntil("先起的那一个正在起，卡着") { first.started == [small] }
        let attaching = Task { Puller(try await early.start(prefer: small, env: env)) }
        first.releaseStart()
        let frames = try await withTimeout("起完之后接上了") { try await attaching.value }
        XCTAssertEqual(first.started, [small])
        XCTAssertEqual(shelf.made, 0)
        XCTAssertEqual(fields("cast.source.attach").first?["outcome"], "joined")
        first.mailbox.put(keyPicture(1))
        let delivered = await frames.next()
        XCTAssertEqual(pts(delivered), 1)
        await early.stop()
    }

    /// 先起的那一个还没起完就喊停：它被停掉，等着接的那一头不接、也不新起。
    func testStoppingWhileTheEarlyStartIsInFlightEndsTheAttachToo() async throws {
        let first = ScriptedSource(holdsStart: true)
        let shelf = SourceShelf([])
        let early = makeEarly(first, then: shelf)
        let env = self.env
        early.begin(env: env)
        try await waitUntil("先起的那一个正在起，卡着") { first.started == [small] }
        let attaching = Task { () -> String in
            do {
                _ = try await early.start(prefer: small, env: env)
                return "接上了"
            } catch {
                return error is CancellationError ? "取消" : "\(error)"
            }
        }
        try await waitUntil("编排器来接了，正等先起的那一个起完") { early.hasBeenAttached }
        await early.stop()
        let outcome = try await withTimeout("等着接的那一头有了结果") { await attaching.value }
        XCTAssertEqual(outcome, "取消", "喊停之后不接上")
        XCTAssertEqual(shelf.made, 0, "也不新起")
        XCTAssertGreaterThanOrEqual(first.stopCount, 1)
    }

    /// 等先起的那一个起完的那一头被取消了（这一次投屏在收场，偏偏没有人先喊 `stop()`）：先起的那一趟的
    /// `start` 跟着被取消，等的人当场有结果——不必等到它自己返回，也不新起一个。
    func testCancellingAnAttachThatWaitsForTheEarlyStartCancelsThatStartToo() async throws {
        let first = ScriptedSource(holdsStart: true, startYieldsToCancellation: true)
        let shelf = SourceShelf([])
        let early = makeEarly(first, then: shelf)
        let env = self.env
        early.begin(env: env)
        try await waitUntil("先起的那一个正在起，卡着") { first.started == [small] }
        let attaching = Task { () -> String in
            do {
                _ = try await early.start(prefer: small, env: env)
                return "接上了"
            } catch {
                return error is CancellationError ? "取消" : "\(error)"
            }
        }
        try await waitUntil("编排器来接了，正等先起的那一个起完") { early.hasBeenAttached }
        attaching.cancel()
        let outcome = try await withTimeout("等着接的那一头有了结果", seconds: 5) { await attaching.value }
        XCTAssertEqual(outcome, "取消")
        XCTAssertEqual(first.startsCancelled, 1, "先起的那一趟的 start 跟着被取消了")
        XCTAssertEqual(shelf.made, 0, "不新起")
        await early.stop()
    }

    /// 接收端要的尺寸不一样、正在停先起的那一个的时候喊停：不新起。
    func testStoppingWhileTheEarlyOneIsBeingReplacedStartsNothingNew() async throws {
        let first = ScriptedSource(holdsStop: true)
        let shelf = SourceShelf([])
        let early = makeEarly(first, then: shelf)
        let env = self.env
        early.begin(env: env)
        try await waitUntil("先起的那一个在等第一帧") { first.mailbox.pulls == 1 }
        let attaching = Task { () -> String in
            do {
                _ = try await early.start(prefer: large, env: env)
                return "新起了一个"
            } catch {
                return error is CancellationError ? "取消" : "\(error)"
            }
        }
        try await waitUntil("正在停先起的那一个，卡着") { first.stopCount == 1 }
        let stopping = Task { await early.stop() }
        try await waitUntil("喊停也到了内容源那里") { first.stopCount == 2 }
        first.releaseStop()
        let outcome = try await withTimeout("等着接的那一头有了结果") { await attaching.value }
        await stopping.value
        XCTAssertEqual(outcome, "取消")
        XCTAssertEqual(shelf.made, 0, "喊过停了，不新建内容源")
        XCTAssertEqual(fields("cast.source.attach").count, 0, "没接上、也没换，不记")
    }

    /// 接上之后编排器正等着第一帧，它那个取帧的任务被取消（编排器收场）：马上拿到「结束」，不等内容源。
    /// 取消要落在「已经在等」之后：还没开始取就被取消的话，流自己就不取了，看不出这一层放不放手。
    func testCancellingAPullThatWaitsForTheFirstFrameReleasesIt() async throws {
        let first = ScriptedSource(stopEndsTheStream: false)
        let early = makeEarly(first)
        early.begin(env: env)
        try await waitUntil("先起的那一个在等第一帧") { first.mailbox.pulls == 1 }
        let frames = Puller(try await early.start(prefer: small, env: env))
        let waiting = Task { await frames.next() }
        try await waitUntil("编排器已经在等第一帧") { early.hasBeenPulled }
        waiting.cancel()
        let ended = try await withTimeout("被取消的那一头醒过来") { await waiting.value }
        XCTAssertNil(ended)
        await early.stop()
    }

    /// 没有先起过（`begin` 没调）：`start` 就是里面那个源自己的事，不记先起的那几笔。
    func testWithoutAnEarlyStartItIsJustTheSourceInside() async throws {
        let first = ScriptedSource()
        let early = makeEarly(first)
        let frames = Puller(try await early.start(prefer: large, env: env))
        XCTAssertEqual(first.started, [large])
        first.mailbox.put(delta(1))
        let delivered = await frames.next()
        XCTAssertEqual(pts(delivered), 1, "不挡、不等关键帧")
        XCTAssertEqual(notes.topics.filter { $0.hasPrefix("cast.source.") }, [])
        XCTAssertEqual(first.injected, [])
        await early.stop()
    }

    /// 接上之前就喊停：先起的那一个停掉；之后编排器再来接，不接、也不新起。
    func testStoppingBeforeAttachStopsTheEarlyOneAndNothingStartsAfterwards() async throws {
        let first = ScriptedSource()
        let shelf = SourceShelf([])
        let early = makeEarly(first, then: shelf)
        early.begin(env: env)
        try await waitUntil("先起的那一个在等第一帧") { first.mailbox.pulls == 1 }
        await early.stop()
        XCTAssertEqual(first.stopCount, 1)

        do {
            _ = try await early.start(prefer: small, env: env)
            XCTFail("喊过停了，不该接上")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(shelf.made, 0, "没有新建内容源")
        XCTAssertEqual(first.stopCount, 1, "已经停过的不再去停一遍")
        early.begin(env: env)
        XCTAssertEqual(first.started, [small], "喊过停之后也不再先起")
    }

    /// 还没先起就喊了停（用户点了开始马上又点停止）：之后不再先起，一笔都不记。
    func testAfterAStopThatCameFirstNothingIsStartedEarly() async throws {
        let first = ScriptedSource()
        let early = makeEarly(first)
        await early.stop()
        early.begin(env: env)
        XCTAssertEqual(fields("cast.source.early").count, 0, "喊过停了：不先起，也不记")
        XCTAssertEqual(first.started, [])
    }

    /// 接上之后编排器正等着下一帧时喊停：等着的那一头醒过来，拿到「结束」——哪怕内容源的 `stop()`
    /// 没有把它的帧流结束。
    func testStoppingWakesAPullThatIsWaitingEvenIfTheSourceLeavesItsStreamOpen() async throws {
        let first = ScriptedSource(stopEndsTheStream: false)
        let early = makeEarly(first)
        early.begin(env: env)
        try await waitUntil("先起的那一个在等第一帧") { first.mailbox.pulls == 1 }
        let frames = Puller(try await early.start(prefer: small, env: env))
        let waiting = Task { await frames.next() }
        await early.stop()
        let ended = try await withTimeout("等着的那一头醒过来") { await waiting.value }
        XCTAssertNil(ended)
    }

    /// 内容源报的「自己在忙什么」转给登记的人；先起的停掉、新起一个的时候，先起的报过的作废（报一次
    /// 「没在忙」），之后听新起的那一个的。
    func testActivityIsForwardedAndResetWhenAFreshOneIsStarted() async throws {
        let (first, second) = (ScriptedSource(), ScriptedSource())
        let early = makeEarly(first, then: SourceShelf([second]))
        let heard = Heard()
        early.observeActivity { heard.hear($0) }
        early.begin(env: env)
        let busy = SourceActivity(isReconnectingWiFi: true, hasReconnectedWiFi: true)
        first.report(busy)
        XCTAssertEqual(heard.all, [busy])

        _ = try await early.start(prefer: large, env: env)
        XCTAssertEqual(heard.all, [busy, .idle])
        let done = SourceActivity(isReconnectingWiFi: false, hasReconnectedWiFi: true)
        second.report(done)
        XCTAssertEqual(heard.all, [busy, .idle, done])
        await early.stop()
    }

    /// 先起的那一个一起来就叫一声（控制器靠它把记着的昼夜送进去，不等接上）；没起来不叫。
    func testTheEarlyStartIsAnnouncedOnceItIsUp() async throws {
        let first = ScriptedSource()
        let early = makeEarly(first)
        let heard = Heard()
        early.whenStartedEarly { heard.startedEarly() }
        early.begin(env: env)
        try await waitUntil("叫了一声") { heard.earlyStartCount == 1 }
        await early.stop()

        let broken = ScriptedSource(startFails: true)
        let failing = makeEarly(broken)
        let unheard = Heard()
        failing.whenStartedEarly { unheard.startedEarly() }
        failing.begin(env: env)
        try await waitUntil("试过了") { broken.started == [small] }
        _ = try? await failing.start(prefer: small, env: env)
        XCTAssertEqual(unheard.earlyStartCount, 0)
        await failing.stop()
    }

    /// 「为什么没出画面就结束了」「出过画面之后是不是断掉的」问的都是此刻在用的那一个。
    func testTheEndingIsAskedOfTheSourceInUse() async throws {
        let first = ScriptedSource(ending: .phoneDidNotConnect, interruption: .phoneDidNotReturn)
        let early = makeEarly(first)
        early.begin(env: env)
        _ = try await early.start(prefer: small, env: env)
        let ending = await early.endingBeforeFirstPicture()
        XCTAssertEqual(ending, .phoneDidNotConnect)
        let interruption = await early.endingAfterPicture()
        XCTAssertEqual(interruption, .phoneDidNotReturn)
        await early.stop()
    }

    func testSizeCodecAndFrameRateDecideWhetherItFits() {
        XCTAssertTrue(EarlySource.fits(small, small))
        XCTAssertTrue(EarlySource.fits(small, withSound), "带不带声音不一样不要紧")
        XCTAssertFalse(EarlySource.fits(small, slower), "帧率低了不接")
        XCTAssertFalse(EarlySource.fits(slower, small), "帧率高了也不接")
        XCTAssertFalse(EarlySource.fits(small, large))
        XCTAssertFalse(
            EarlySource.fits(
                small,
                NegotiatedFormat(width: 1280, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)))
        XCTAssertFalse(
            EarlySource.fits(
                small, NegotiatedFormat(width: 1920, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
            ))
        XCTAssertFalse(
            EarlySource.fits(
                small, NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h265, hasAudio: false)
            ))
    }

    /// `begin()` 记 `cast.source.early` 诊断的窗口里撞上 `stop()`：先起的内容源不能被拉活泄漏。
    func testStoppingInsideBeginDiagnosticWindowDoesNotLeakStartedSource() async throws {
        let first = ScriptedSource()
        let heard = Heard()
        let stopTrigger = DiagnosticInterceptNotes()
        let early = EarlySource(
            first: first, make: { first }, format: small, number: 1, clock: clock, notes: stopTrigger)
        early.whenStartedEarly { heard.startedEarly() }

        stopTrigger.onTopic("cast.source.early") {
            let done = DispatchSemaphore(value: 0)
            Task {
                await early.stop()
                done.signal()
            }
            done.wait()
        }

        early.begin(env: env)
        // 给任何误起的任务一个调度机会，确认它绝不会启动底层内容源。
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(first.started, [], "stop() 发生在 run.begin() 之前，不应再去启动底层内容源")
        XCTAssertEqual(heard.earlyStartCount, 0)
        XCTAssertGreaterThanOrEqual(first.stopCount, 1)
    }

    /// `startOver` 正在 `fresh.start(...)` 上挂起时收到 `stop()`：新源必须立刻停掉并抛 `CancellationError`，
    /// 不能把一条已停投后的活帧流交出去。
    func testStoppingWhileFreshSourceIsStartingInStartOverStopsTheFreshSource() async throws {
        let first = ScriptedSource()
        let second = ScriptedSource(holdsStart: true)
        let early = makeEarly(first, then: SourceShelf([second]))
        early.begin(env: env)
        try await waitUntil("先起的那一个已经起来") { first.mailbox.pulls == 1 }

        let env = self.env
        let attachTask = Task { try await early.start(prefer: large, env: env) }
        try await waitUntil("换尺寸后新源已经进入 start") { second.started == [large] }

        await early.stop()

        do {
            _ = try await attachTask.value
            XCTFail("新源启动途中已被 stop()，不应再返回活流")
        } catch is CancellationError {
            // 预期路径
        } catch {
            XCTFail("意外错误：\(error)")
        }
        XCTAssertGreaterThanOrEqual(second.stopCount, 2, "新源在 start 返回后应被补停一次")
    }
}

/// 「这一次投屏该结束了」那一声：先说后等、先等后说都等得到；等的那个任务被取消也返回（`EarlyEnding`）。
final class EarlyEndingTests: XCTestCase {
    func testWaitingAfterItWasSaidReturnsAtOnce() async {
        let ending = EarlyEnding()
        XCTAssertFalse(ending.endedTheCast)
        ending.endTheCast()
        ending.endTheCast()
        XCTAssertTrue(ending.endedTheCast)
        await ending.untilTheCastShouldEnd()
    }

    func testWaitingBeforeItIsSaidReturnsWhenItIs() async throws {
        let (ending, returned) = (EarlyEnding(), Raised())
        let waiting = Task {
            await ending.untilTheCastShouldEnd()
            returned.raise()
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(returned.isRaised, "还没说：接着等")

        ending.endTheCast()
        await waiting.value
        XCTAssertTrue(returned.isRaised)
    }

    func testWaitingEndsWhenItsTaskIsCancelled() async {
        let ending = EarlyEnding()
        let waiting = Task { await ending.untilTheCastShouldEnd() }
        waiting.cancel()
        await waiting.value
        XCTAssertFalse(ending.endedTheCast, "取消不是「该结束了」")
    }
}

private final class Raised: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func raise() { lock.withLock { raised = true } }
    var isRaised: Bool { lock.withLock { raised } }
}

private final class DiagnosticInterceptNotes: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var hooks: [String: @Sendable () -> Void] = [:]

    func onTopic(_ topic: String, _ hook: @escaping @Sendable () -> Void) {
        lock.withLock { hooks[topic] = hook }
    }

    func record(_ note: DiagnosticNote) {
        let hook = lock.withLock { hooks[note.topic] }
        hook?()
    }
}
