import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

private let hd = NegotiatedFormat(width: 1280, height: 720, fps: 60, videoCodec: .h264, hasAudio: true)

// MARK: 测试替身

/// 用例一帧一帧、一包一包喂的内容源；每次投屏重新起一条流。可以说它要麦克风。
private final class FedSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("fed.stats")
    let capabilities: SourceCapabilities
    private let lock = NSLock()
    private var continuation: AsyncStream<MediaFrame>.Continuation?
    private var starts = 0
    private let wish = StateBroadcast<MicrophoneRequest?>(initial: nil)

    /// - Parameter picturesLater: 声明「启动之后画面才来」（车载界面的源是这样）：出第一幅之前这一次投屏是
    ///   「已连接，等第一帧」。
    init(picturesLater: Bool = false) {
        capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: true,
            firstPictureComesLater: picturesLater)
    }

    var startCount: Int { lock.withLock { starts } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { made in
            lock.withLock {
                continuation = made
                starts += 1
            }
        }
    }

    /// 一幅 `bytes` 字节的画面。
    func picture(_ index: Int, bytes: Int = 1000) {
        var unit = SyntheticVideoSource.syntheticAnnexB(frameIndex: index)
        if unit.count < bytes { unit.append(Data(repeating: 0x55, count: bytes - unit.count)) }
        let frame = VideoFrame(codec: .h264, annexB: unit, ptsNanos: Int64(index), keyframe: index == 0)
        _ = lock.withLock { continuation }?.yield(.video(frame))
    }

    func sound(
        _ lane: AudioFrame.Lane, _ encoding: AudioFrame.Encoding = .pcm, rate: Int = 44100, channels: Int = 2
    ) {
        let frame = AudioFrame(
            encoding: encoding, payload: Data([1, 2, 3, 4]), ptsNanos: 0, sampleRate: rate,
            channels: channels,
            lane: lane)
        _ = lock.withLock { continuation }?.yield(.audio(frame))
    }

    func wantMicrophone(_ rate: Int?) { wish.send(rate.map { MicrophoneRequest(sampleRate: $0) }) }
    func microphoneRequests() -> AsyncStream<MicrophoneRequest?> { wish.subscribe() }

    func inject(_ event: InputEvent) async {}
    func stop() async { lock.withLock { continuation }?.finish() }
}

/// 说得出（或说不出）实时状态的会话：说的数由用例定，被读了几次记着；可以由用例报「对端没了」。
private final class StatsSession: SinkSession, @unchecked Sendable {
    let negotiated = hd
    let inputEvents = AsyncStream<InputEvent> { _ in }
    private let lock = NSLock()
    private var stats: SinkLiveStats?
    private var reads = 0
    private var frames = 0
    private var sounds = 0
    private var recordings = (started: 0, stopped: 0)
    private let gone = AsyncStream<Void>.makeStream()
    private let recording = AsyncStream<Data>.makeStream()

    init(_ stats: SinkLiveStats?) { self.stats = stats }

    var liveStats: SinkLiveStats? {
        lock.withLock {
            reads += 1
            return stats
        }
    }
    var readCount: Int { lock.withLock { reads } }
    var pictureCount: Int { lock.withLock { frames } }
    var soundCount: Int { lock.withLock { sounds } }
    /// 被叫过几次开录、几次停录。
    var microphoneStarts: Int { lock.withLock { recordings.started } }
    var microphoneStops: Int { lock.withLock { recordings.stopped } }
    func say(_ next: SinkLiveStats?) { lock.withLock { stats = next } }
    func reportClosed() { gone.continuation.finish() }
    func closed() async { for await _ in gone.stream {} }

    func send(_ frame: MediaFrame) async throws {
        lock.withLock {
            switch frame {
            case .video: frames += 1
            case .audio: sounds += 1
            case .meta: break
            }
        }
    }
    func startMicrophone(sampleRate: Int) async -> AsyncStream<Data>? {
        lock.withLock { recordings.started += 1 }
        return recording.stream
    }
    func stopMicrophone() async { lock.withLock { recordings.stopped += 1 } }
    func teardown() async { recording.continuation.finish() }
}

private final class StatsSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("scripted.stats")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 60, wantsAudio: true, sendsInput: false)

    private let lock = NSLock()
    private var made: [StatsSession] = []
    /// 每条新会话一开始说的；nil 是说不出这些数的接收端。
    private let starting: SinkLiveStats?

    init(starting: SinkLiveStats? = SinkLiveStats()) { self.starting = starting }

    var sessions: [StatsSession] { lock.withLock { made } }
    /// 所有会话的实时状态一共被读过几次。
    var readCount: Int { sessions.reduce(0) { $0 + $1.readCount } }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let session = StatsSession(starting)
        lock.withLock { made.append(session) }
        return session
    }
}

/// 把订到的每一份收下来，留着最新的：给「拨着钟等某个状态出现」的用例用（虚拟的一秒一眨眼就过，被测的
/// 那几个任务却要真的轮到才跑——数着份数等会抢在它们前面）。
private final class Watcher: @unchecked Sendable {
    private let lock = NSLock()
    private var newest: LiveStats?
    private var received = 0
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<LiveStats>) {
        task = Task { [weak self] in
            for await stats in stream {
                self?.lock.withLock {
                    self?.newest = stats
                    self?.received += 1
                }
            }
        }
    }

    deinit { task?.cancel() }

    var latest: LiveStats? { lock.withLock { newest } }
    /// 到现在收到过几份。
    var count: Int { lock.withLock { received } }

    /// 一份一份地等，直到收到的那一份合条件：每拨过一个间隔（那只每秒的闹钟一直挂着），等这一位收到下一份，
    /// 看一眼；不合就再拨一个间隔。最多 `limit` 份——被测的那几个任务要真的轮到才跑，要看的那件事可能赶不上
    /// 头一份（每一份都要等这一位真的收到，那几个任务这期间也在跑），但不会晚出二十份。
    ///
    /// 代替「等的条件里每看一眼拨一秒」：那样钟一眨眼走出去几十秒，出多少份看的是机器忙不忙。
    func next(
        on clock: VirtualClock, upTo limit: Int = 20, _ what: String, file: StaticString = #filePath,
        line: UInt = #line, until matches: @escaping @Sendable (LiveStats) -> Bool
    ) async throws {
        for _ in 0..<limit {
            if let latest, matches(latest) { return }
            let seen = count
            clock.advance(by: ControllerLimits.liveStatsInterval)
            try await waitUntil("\(what)：拨过一个间隔，下一份到了", file: file, line: line) { self.count > seen }
        }
        XCTAssertTrue(latest.map(matches) ?? false, "\(what)（出了 \(limit) 份还不是）", file: file, line: line)
    }
}

// MARK: 用例

/// 给人看的实时状态在控制器这一层：订上 = 在看，订着而且正在投才每秒出
/// 一份；没人订不挂闹钟、不去读接收端的数；投屏结束就停，下一次投屏接着给；中途重连累计接着数。
final class CastControllerLiveStatsTests: XCTestCase {
    private struct Rig: Sendable {
        let clock = VirtualClock()
        let source: FedSource
        let sink: StatsSink
        let controller: CastController

        init(sink: StatsSink = StatsSink(), relaysMicrophone: Bool = false, picturesLater: Bool = false) {
            self.sink = sink
            let source = FedSource(picturesLater: picturesLater)
            self.source = source
            var environment = CastEnvironment(
                runtime: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric()),
                sinks: [sink], sources: [SourceOption(id: source.id) { source }],
                store: InMemoryKeyValueStore())
            environment.relaysMicrophone = relaysMicrophone
            controller = CastController(environment)
        }

        /// 投一次，出第一幅画面，等到出着画面、这一幅也送到了接收端。
        func castUntilPicture() async throws {
            let casts = source.startCount
            let sessions = sink.sessions.count
            try await controller.cast(toHost: "car", port: 7000, via: sink.id)
            let (source, sink, controller) = (self.source, self.sink, self.controller)
            try await waitUntil("内容源起来了") { source.startCount == casts + 1 }
            source.picture(0)
            try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
            try await waitUntil("头一幅送到了") {
                sink.sessions.count == sessions + 1 && sink.sessions[sessions].pictureCount == 1
            }
        }

        /// 接着出一幅画面，等它送到当前这条会话上（先前出的都已经送到了）。
        func picture(_ index: Int, bytes: Int = 1000) async throws {
            let session = try XCTUnwrap(sink.sessions.last)
            let before = session.pictureCount
            source.picture(index, bytes: bytes)
            try await waitUntil("第 \(index) 幅送到了") { session.pictureCount == before + 1 }
        }

        /// 出一包声音，等它经过了量的地方：紧跟着出一幅画面，画面送到了，排在它前面的那包声音也就经过了
        /// （声音送不送给接收端看设置，画面一定送）。
        func sound(_ lane: AudioFrame.Lane, _ encoding: AudioFrame.Encoding = .pcm, rate: Int = 44100)
            async throws
        {
            source.sound(lane, encoding, rate: rate)
            try await picture(1)
        }

        /// 等到所有会话的实时状态一共被读过 `count` 次。
        func waitForReads(_ count: Int, _ what: String) async throws {
            let sink = self.sink
            try await waitUntil(what) { sink.readCount >= count }
            XCTAssertEqual(sink.readCount, count, what)
        }

        /// 让出去好多轮：有不该来的东西的话，这会儿它就来了。
        func settle() async {
            for _ in 0..<200 { await Task.yield() }
        }
    }

    /// 没人订：不挂闹钟、不去读接收端的数——出着画面过了好几秒，一次都没读过。
    func testNobodyWatchingMeansNoTimerAndTheSinkIsNeverAsked() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let timers = rig.clock.pendingCount
        for index in 1...5 {
            try await rig.picture(index)
            rig.clock.advance(by: .seconds(1))
        }
        await rig.settle()
        XCTAssertEqual(rig.sink.readCount, 0, "没人在看：接收端的数一次都不读")
        XCTAssertEqual(rig.clock.pendingCount, timers, "也没有为它挂闹钟")
        await rig.controller.stopCasting()
    }

    /// 订上的那一下先给一份；之后每秒一份——差 1 毫秒不出，满了出；每一份都是当场去读的。画面的码率、帧率是
    /// 最近两秒的平均，尺寸是谈成的那个；接收端的数原样在 `transport` 里。
    func testAWatcherGetsOneAtOnceAndThenOneEachSecond() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let session = try XCTUnwrap(rig.sink.sessions.first)
        session.say(
            SinkLiveStats(
                videoFramesSent: 1, videoFramesDropped: 0, queueClears: 0, backlog: .milliseconds(12)))
        let timers = rig.clock.pendingCount

        let stats = BoundedStreamIterator(rig.controller.liveStats())
        let first = try await unwrap(await stats.next())
        // 头一幅是 `syntheticAnnexB` 那么大：帧率 = 1 幅 / 2 秒。
        XCTAssertEqual(first.video.framesPerSecond, 0.5)
        XCTAssertGreaterThan(first.video.bitsPerSecond, 0)
        XCTAssertEqual([first.video.width, first.video.height], [1280, 720])
        XCTAssertEqual(
            first.transport,
            LiveStats.Transport(framesSent: 1, framesDropped: 0, queueClears: 0, backlog: .milliseconds(12)))
        XCTAssertNil(first.viewers)
        XCTAssertEqual(first.audio.lanes, [])
        XCTAssertNil(first.audio.microphone, "这一次投屏不转麦克风")
        try await rig.waitForReads(1, "订上的那一下读了一次")
        XCTAssertEqual(rig.clock.pendingCount, timers + 1, "挂了一只闹钟")

        rig.clock.advance(by: .milliseconds(999))
        await rig.settle()
        XCTAssertEqual(rig.sink.readCount, 1, "差 1 毫秒满一秒：不出")
        // 又出三幅 1000 字节的；接收端的数也变了。
        for index in 1...3 { try await rig.picture(index, bytes: 1000) }
        session.say(
            SinkLiveStats(
                videoFramesSent: 3, videoFramesDropped: 1, queueClears: 1, backlog: .bytes(4096),
                backlogClearsAt: .bytes(1 << 20), viewers: 2))
        rig.clock.advance(by: .milliseconds(1))
        try await rig.waitForReads(2, "满一秒：出第二份")
        let second = try await unwrap(await stats.next())
        XCTAssertEqual(second.video.framesPerSecond, 2, "两秒的窗口里 4 幅")
        XCTAssertEqual(
            second.video.bitsPerSecond, first.video.bitsPerSecond + 3 * 1000 * 8 / 2, "多了三幅 1000 字节的")
        XCTAssertEqual(
            second.transport,
            LiveStats.Transport(
                framesSent: 3, framesDropped: 1, queueClears: 1, backlog: .bytes(4096),
                backlogClearsAt: .bytes(1 << 20)),
            "接收端说的清队线原样转给界面（界面拿它说积压偏高）")
        XCTAssertEqual(second.viewers, 2)

        rig.clock.advance(by: .seconds(1))
        try await rig.waitForReads(3, "再过一秒：第三份")
        let third = try await unwrap(await stats.next())
        XCTAssertEqual(third.video.framesPerSecond, 1.5, "头一幅出了窗口，没有新画面：读数跟着回落")
        XCTAssertEqual(rig.clock.pendingCount, timers + 1, "闹钟始终只有一只")
        await rig.controller.stopCasting()
    }

    /// 几位一起看：共用一只闹钟，每秒只读一次；走了一位照出；都走了闹钟撤掉、不再读。再有人订上又开始。
    func testWatchersShareOneTickerAndItStopsWhenTheLastOneLeaves() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let timers = rig.clock.pendingCount

        var first: BoundedStreamIterator<LiveStats>? = BoundedStreamIterator(rig.controller.liveStats())
        _ = try await unwrap(await first?.next())
        try await rig.waitForReads(1, "头一位订上：读一次")
        var second: BoundedStreamIterator<LiveStats>? = BoundedStreamIterator(rig.controller.liveStats())
        await rig.settle()
        XCTAssertEqual(rig.sink.readCount, 1, "第二位订上时闹钟已经挂着：不为他多读一次")
        XCTAssertEqual(rig.clock.pendingCount, timers + 1)

        rig.clock.advance(by: .seconds(1))
        try await rig.waitForReads(2, "两位在看：一秒只读一次")
        let forFirst = try await unwrap(await first?.next())
        let forSecond = try await unwrap(await second?.next())
        XCTAssertEqual(forFirst, forSecond, "两位收到的是同一份")

        first = nil
        await rig.settle()
        rig.clock.advance(by: .seconds(1))
        try await rig.waitForReads(3, "走了一位：照出")
        _ = try await unwrap(await second?.next())

        second = nil
        let clock = rig.clock
        try await waitUntil("都走了：闹钟撤掉") { clock.pendingCount == timers }
        rig.clock.advance(by: .seconds(5))
        await rig.settle()
        XCTAssertEqual(rig.sink.readCount, 3, "没人看了：不再读")

        let back = BoundedStreamIterator(rig.controller.liveStats())
        _ = try await unwrap(await back.next())
        try await rig.waitForReads(4, "又有人订上：当场一份")
        XCTAssertEqual(rig.clock.pendingCount, timers + 1)
        await rig.controller.stopCasting()
    }

    /// 没在投的时候订上：什么都不出、不挂闹钟。投屏开始了自己接着出（开始之后满一秒出头一份）；投屏结束，
    /// 闹钟撤掉、不再出；下一次投屏又接着给同一位，数从头数。
    func testItOnlyRunsWhileACastIsOnAndCarriesOnWithTheNextCast() async throws {
        let rig = Rig()
        let idleTimers = rig.clock.pendingCount
        let stats = BoundedStreamIterator(rig.controller.liveStats())
        await rig.settle()
        XCTAssertEqual(rig.clock.pendingCount, idleTimers, "没在投：订上了也不挂闹钟")

        try await rig.castUntilPicture()
        let first = try XCTUnwrap(rig.sink.sessions.first)
        first.say(SinkLiveStats(videoFramesSent: 40, videoFramesDropped: 2, queueClears: 1))
        XCTAssertEqual(rig.sink.readCount, 0, "投屏刚开始：还没到点")
        rig.clock.advance(by: .seconds(1))
        let during = try await unwrap(await stats.next())
        XCTAssertEqual(during.transport?.framesSent, 40)

        await rig.controller.stopCasting()
        // 会话收尾时编排器读了一次它最后的累计；之后再没有人读。
        let readsAtTheEnd = rig.sink.readCount
        let endedTimers = rig.clock.pendingCount
        rig.clock.advance(by: .seconds(5))
        await rig.settle()
        XCTAssertEqual(rig.sink.readCount, readsAtTheEnd, "投屏结束了：不再读")
        XCTAssertEqual(rig.clock.pendingCount, endedTimers, "也没有闹钟留着")

        try await rig.castUntilPicture()
        XCTAssertEqual(rig.sink.sessions.count, 2)
        rig.sink.sessions[1].say(SinkLiveStats(videoFramesSent: 3, videoFramesDropped: 0, queueClears: 0))
        rig.clock.advance(by: .seconds(1))
        let next = try await unwrap(await stats.next())
        XCTAssertEqual(
            next.transport, LiveStats.Transport(framesSent: 3, framesDropped: 0, queueClears: 0),
            "新的一次投屏：从头数，上一次的不带过来")
        await rig.controller.stopCasting()
    }

    /// 中途重连：前一条会话的累计留着，新会话的接着往上加；重连的那一会儿没有谈成的尺寸、没有积压。
    func testCountsCarryOverAReconnect() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let first = try XCTUnwrap(rig.sink.sessions.first)
        first.say(
            SinkLiveStats(
                videoFramesSent: 100, videoFramesDropped: 5, queueClears: 2, backlog: .milliseconds(80),
                backlogClearsAt: .milliseconds(500)))
        let stats = BoundedStreamIterator(rig.controller.liveStats())
        let before = try await unwrap(await stats.next())
        XCTAssertEqual(before.transport?.backlog, .milliseconds(80))

        let (controller, sink, clock, source) = (rig.controller, rig.sink, rig.clock, rig.source)
        // 会话断了：等重连前的退避挂上，正好拨过它，第二条会话建好。
        let dropped = clock.scheduledCount
        first.reportClosed()
        await clock.pass(ReconnectPolicy().backoff, armedSince: dropped, "会话断了，重连前的退避")
        try await waitUntil("第二条会话建好") { sink.sessions.count == 2 }
        sink.sessions[1].say(
            SinkLiveStats(
                videoFramesSent: 7, videoFramesDropped: 1, queueClears: 0, backlog: .bytes(900),
                backlogClearsAt: .bytes(2048)))
        // 重连的那一会儿出的画面是丢掉的：一幅一幅出，直到新会话收到一幅。
        try await waitUntil("又出画面了") {
            source.picture(0)
            let streaming = isStreaming(await controller.snapshot)
            return sink.sessions[1].pictureCount > 0 && streaming
        }

        // 之后的一份：两条会话的累计加在一起，积压和清队线是当前这一条的。
        let watcher = Watcher(rig.controller.liveStats())
        let wanted = LiveStats.Transport(
            framesSent: 107, framesDropped: 6, queueClears: 2, backlog: .bytes(900),
            backlogClearsAt: .bytes(2048))
        try await watcher.next(on: clock, "两条会话的累计加在一起") { $0.transport == wanted }
        let latest = watcher.latest
        XCTAssertEqual([latest?.video.width, latest?.video.height], [1280, 720])
        await rig.controller.stopCasting()
    }

    /// 说不出这些数的接收端（协议的默认实现）：`transport` 是 nil，不拿 0 充；画面和声音照有。
    func testASinkThatSaysNothingLeavesTheTransportOut() async throws {
        let rig = Rig(sink: StatsSink(starting: nil))
        try await rig.castUntilPicture()
        let stats = BoundedStreamIterator(rig.controller.liveStats())
        let first = try await unwrap(await stats.next())
        XCTAssertNil(first.transport)
        XCTAssertNil(first.viewers)
        XCTAssertEqual(first.video.framesPerSecond, 0.5)
        await rig.controller.stopCasting()
    }

    /// 连上了、格式谈成了，还在等第一帧（车载界面要等手机的系统连过来）：谈成的尺寸这时就有了；码率、帧率
    /// 还是 0。正在连、还没谈成的时候没有尺寸。
    func testThePictureSizeIsThereOnceTheFormatIsAgreedEvenBeforeTheFirstPicture() async throws {
        let rig = Rig(picturesLater: true)
        let stats = BoundedStreamIterator(rig.controller.liveStats())
        try await rig.controller.cast(toHost: "car", port: 7000, via: rig.sink.id)
        let (source, controller) = (rig.source, rig.controller)
        try await waitUntil("连上了，内容源起来了，在等第一帧") {
            guard case .starting? = await controller.snapshot.session?.phase else { return false }
            return source.startCount == 1
        }
        rig.clock.advance(by: .seconds(1))
        let waiting = try await unwrap(await stats.next())
        XCTAssertEqual([waiting.video.width, waiting.video.height], [1280, 720], "等第一帧的时候尺寸已经谈成了")
        XCTAssertEqual(waiting.video.framesPerSecond, 0)
        XCTAssertEqual(waiting.video.bitsPerSecond, 0)
        await rig.controller.stopCasting()
    }

    /// 声音：状态和快照里的是同一个；内容源交出过声音的每一路各一条（格式是最近一包的），最近一秒有数据才算
    /// 在出声。
    func testEachAudioLaneShowsItsFormatAndWhetherItIsFlowing() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let stats = BoundedStreamIterator(rig.controller.liveStats())
        let quiet = try await unwrap(await stats.next())
        XCTAssertEqual(quiet.audio.lanes, [])
        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(quiet.audio.state, snapshot.session?.audio)

        try await rig.sound(.alternate, .aac, rate: 24000)
        try await rig.sound(.main, .pcm, rate: 44100)
        rig.clock.advance(by: .seconds(1))
        try await rig.waitForReads(2, "满一秒：第二份")
        let stale = try await unwrap(await stats.next())
        XCTAssertEqual(
            stale.audio.lanes,
            [
                LiveStats.AudioLane(
                    lane: .main, encoding: .pcm, sampleRate: 44100, channels: 2, flowing: false),
                LiveStats.AudioLane(
                    lane: .alternate, encoding: .aac, sampleRate: 24000, channels: 2, flowing: false),
            ], "整整一秒没有新的声音：两路都列着，都没在出声")

        // 另一路现在来一包，主声音在下一份之前 1 毫秒来一包（换了采样率）。
        try await rig.sound(.alternate, .aac, rate: 24000)
        rig.clock.advance(by: .milliseconds(999))
        try await rig.sound(.main, .pcm, rate: 48000)
        rig.clock.advance(by: .milliseconds(1))
        try await rig.waitForReads(3, "再过一秒：第三份")
        let later = try await unwrap(await stats.next())
        XCTAssertEqual(
            later.audio.lanes,
            [
                LiveStats.AudioLane(
                    lane: .main, encoding: .pcm, sampleRate: 48000, channels: 2, flowing: true),
                LiveStats.AudioLane(
                    lane: .alternate, encoding: .aac, sampleRate: 24000, channels: 2, flowing: false),
            ], "主声音 1 毫秒前刚来过；另一路正好满一秒")
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(later.audio.state, snapshot.session?.audio)
        await rig.controller.stopCasting()
    }

    /// 麦克风：这一次投屏转麦克风的话，内容源没要是「没在送」，要了、接收端开录了是「在送」带采样率。
    func testTheMicrophoneShowsWhetherItIsBeingRelayed() async throws {
        let rig = Rig(relaysMicrophone: true)
        try await rig.castUntilPicture()
        let watcher = Watcher(rig.controller.liveStats())
        try await waitUntil("头一份") { watcher.latest != nil }
        XCTAssertEqual(watcher.latest?.audio.microphone, .off, "内容源还没说要")

        // 内容源要麦克风 → 编排器叫接收端开录 → 之后的那一份里是「在送」。先等接收端真的被叫到开录（那是另外
        // 几个任务转出来的，和钟无关），再一份一份等：不然钟拨得比它们转得快，出多少份都还是「没在送」。
        let (clock, session) = (rig.clock, try XCTUnwrap(rig.sink.sessions.last))
        rig.source.wantMicrophone(16000)
        try await waitUntil("接收端被叫到开录") { session.microphoneStarts == 1 }
        try await watcher.next(on: clock, "开录了：在送") { $0.audio.microphone == .on(sampleRate: 16000) }
        rig.source.wantMicrophone(nil)
        try await waitUntil("接收端被叫到停录") { session.microphoneStops == 1 }
        try await watcher.next(on: clock, "内容源不要了：没在送") { $0.audio.microphone == .off }
        await rig.controller.stopCasting()
    }
}
