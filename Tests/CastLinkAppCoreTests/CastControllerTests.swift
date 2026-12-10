import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

private let easyConnType = ServiceType("_EasyConn._tcp")
let carServiceID = ServiceInstanceID(name: "EasyConn", type: easyConnType)

/// 每次投屏新建的那路「画面采集」，留个把手给用例送画面（`withAudio` 时还有声音）。
final class CaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private let withAudio: Bool
    private let reformats: Bool
    private let picturesLater: Bool
    private var captures: [SyntheticScreenCapture] = []
    private var audios: [SyntheticAudioCapture] = []
    private var sources: [TestScreenSource] = []
    private var nextPlan: TestScreenSource.StartPlan?

    /// 下一个建出来的内容源起来时这样表现（只管下一个；再往后的照平常）。
    func planNextStart(_ plan: TestScreenSource.StartPlan) { lock.withLock { nextPlan = plan } }

    init(withAudio: Bool = false, reformats: Bool = true, picturesLater: Bool = false) {
        self.withAudio = withAudio
        self.reformats = reformats
        self.picturesLater = picturesLater
    }

    func makeSource() -> TestScreenSource {
        let capture = SyntheticScreenCapture()
        let audio = withAudio ? SyntheticAudioCapture() : nil
        let plan = lock.withLock { () -> TestScreenSource.StartPlan in
            defer { nextPlan = nil }
            return nextPlan ?? TestScreenSource.StartPlan()
        }
        let source = TestScreenSource(
            capture: capture, audio: audio, reformats: reformats, picturesLater: picturesLater, plan: plan)
        lock.withLock {
            captures.append(capture)
            if let audio { audios.append(audio) }
            sources.append(source)
        }
        return source
    }

    var count: Int { lock.withLock { captures.count } }
    var latestCapture: SyntheticScreenCapture? { lock.withLock { captures.last } }
    var latestAudio: SyntheticAudioCapture? { lock.withLock { audios.last } }
    var latestSource: TestScreenSource? { lock.withLock { sources.last } }
    /// 第 `number` 个建出来的内容源（从 1 数）。
    func source(_ number: Int) -> TestScreenSource? {
        lock.withLock { sources.indices.contains(number - 1) ? sources[number - 1] : nil }
    }
}

/// 包一层的 Sink：可以让下一次发视频帧报错一回，用来触发重连。发现照旧走里面那个。
///
/// 「这一遍的声音留给手机」照转给里面那个（`AudioLeftToPhoneAware`）：换出来的那一份和原来的共用「下一次发视频帧
/// 报错」那一下——用例手里拿的还是原来这一个。
final class BreakableSink: ProjectionSink, AudioLeftToPhoneAware, @unchecked Sendable {
    let inner: EasyConnReverseSink
    /// 真去连的那一个：平常就是 `inner`；「声音留给手机」的那一份是里面那个知道这件事的那一份。
    private let connecting: any ProjectionSink
    private let state: BreakState

    private final class BreakState: @unchecked Sendable {
        private let lock = NSLock()
        private var shouldBreak = false
        func breakNextSend() { lock.withLock { shouldBreak = true } }
        func takeBreak() -> Bool {
            lock.withLock {
                defer { shouldBreak = false }
                return shouldBreak
            }
        }
    }

    init(_ inner: EasyConnReverseSink) {
        self.inner = inner
        connecting = inner
        state = BreakState()
    }

    private init(leavingAudioToThePhone original: BreakableSink) {
        inner = original.inner
        connecting = original.inner.leavingAudioToThePhone()
        state = original.state
    }

    func leavingAudioToThePhone() -> any ProjectionSink { BreakableSink(leavingAudioToThePhone: self) }

    var id: SinkID { inner.id }
    var capabilities: SinkCapabilities { inner.capabilities }
    var wantsGoodbyeBeforeLinkLoss: Bool { inner.wantsGoodbyeBeforeLinkLoss }
    func breakNextSend() { state.breakNextSend() }

    fileprivate func takeBreak() -> Bool { state.takeBreak() }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        inner.peerEvents(env: env)
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        Session(inner: try await connecting.connect(to: peer, env: env), owner: self)
    }

    private struct Session: SinkSession {
        let inner: any SinkSession
        let owner: BreakableSink
        var negotiated: NegotiatedFormat { inner.negotiated }
        var inputEvents: AsyncStream<InputEvent> { inner.inputEvents }

        func send(_ frame: MediaFrame) async throws {
            if case .video = frame, owner.takeBreak() { throw TransportError.closed }
            try await inner.send(frame)
        }

        func closed() async { await inner.closed() }
        var formatChanges: AsyncStream<NegotiatedFormat> { inner.formatChanges }
        var audioOutputChanges: AsyncStream<SinkAudioOutput> { inner.audioOutputChanges }
        var presenceChanges: AsyncStream<SinkPresence> { inner.presenceChanges }
        var terminalFailure: (any Error)? { inner.terminalFailure }
        var pullStats: SinkPullStats? { inner.pullStats }
        func pauseAudio() async { await inner.pauseAudio() }
        func displaceAudio() async { await inner.displaceAudio() }
        func resumeAudio() async { await inner.resumeAudio() }
        func teardown() async { await inner.teardown() }
    }
}

/// 自己定画面尺寸的接收端（像 CarLife、浏览器接收页那样）：连上就用它自己的格式，可以按上限缩小。
struct SelfSizedSink: ProjectionSink, ResolutionLimitable {
    static let sinkID = SinkID("self-sized")
    var format = NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)

    var id: SinkID { Self.sinkID }
    var capabilities: SinkCapabilities {
        SinkCapabilities(
            codecs: [.h264], maxWidth: format.width, maxHeight: format.height, maxFPS: format.fps,
            wantsAudio: false, sendsInput: false)
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        AsyncStream { $0.finish() }
    }

    func limitingResolution(maxWidth: Int, maxHeight: Int) -> any ProjectionSink {
        SelfSizedSink(format: format.limitingResolution(maxWidth: maxWidth, maxHeight: maxHeight))
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        Session(negotiated: format)
    }

    private struct Session: SinkSession {
        let negotiated: NegotiatedFormat
        var inputEvents: AsyncStream<InputEvent> { AsyncStream { _ in } }
        func send(_ frame: MediaFrame) async throws {}
        func teardown() async {}
    }
}

/// 一套仿真世界：虚拟钟、内存网络、服务目录、合成编码器、键值存储，外加一台（或几台）虚拟亿连车机。
struct World: Sendable {
    let clock: VirtualClock
    let directory = InMemoryServiceDirectory()
    let encoders = SyntheticVideoEncoderFactory()
    let captures: CaptureBox
    let store: InMemoryKeyValueStore
    /// 这里的用例大多「边等边拨钟」：每轮询一次就把虚拟时钟往前拨一段，好让冷却、退避这些等待过去，
    /// 而握手本身是照真实时间一步步跑的。亿连宿握手里的时限（握手总时限、邀请每一步的 1 秒）也按这只钟计，
    /// 这样拨钟会在握手还没跑完的时候就把它们拨到点（机器忙的时候尤其容易），握手凭空失败。
    /// 所以这个世界里的宿不设这两个时限：总时限放到拨不到的长度，单步时限关掉。
    /// 要验这两个时限的用例自己造宿，并且等宿停在那一步之后再拨钟（见
    /// `testACarThatAcceptsTheInviteButNeverConnectsBackGetsItsOwnReason`）。
    /// 亿连宿起播前垫的那段静音也关掉：这里的用例按包数核车机收到的声音。
    /// 判了失败的会话「连接留着晚点关」照产品的默认开着。关过半天：车机那头整个
    /// 断掉（`dropSession`）之后，重连偶尔要拖到晚关的 10 秒时限才成，挤着跑 360 遍里十来遍。查下来是假车机
    /// 的毛病，不是晚关的：视频口刚连上、还没登记进会话的那一下会话被断掉，那条连接就没人关，车机拿着它接着
    /// 等画面、腾不出手接下一个邀请，手机这头又把它留着晚关。假车机改了（`SessionChannels.track`）之后，
    /// `CastControllerDropBeforePictureTests` 挤着跑 720 遍 0 败（改之前 360 遍 3 败）。
    let sink = BreakableSink(
        EasyConnReverseSink(
            handshakeTimeoutNanos: World.unreachableHandshakeLimit, audioCushion: nil, inviteStepTimeout: nil)
    )
    /// 一百万秒（约 11 天半）：一条用例里拨钟拨不到这么远。
    static let unreachableHandshakeLimit: UInt64 = 1_000_000 * 1_000_000_000
    /// 插件往现场记录里记的每一笔。
    let notes: RecordingNotes
    let runtime: RuntimeEnv

    /// - Parameters:
    ///   - withAudio: 内容源带不带声音采集。
    ///   - reformats: 内容源能不能在投屏中途换格式（车载界面的源不能）。
    ///   - picturesLater: 内容源声明「启动之后画面才来」（车载界面的源是这样）。
    ///   - clock、notes: 用例要先拿它们造别的东西（按这只钟走的连通性监听）再造这个世界时自己给。
    ///   - connectivity: 连通性监听（手机此刻有没有网络）；不给就是没有这一项，当作一直通着。
    init(
        store: InMemoryKeyValueStore = InMemoryKeyValueStore(), withEncoder: Bool = true,
        withAudio: Bool = false, reformats: Bool = true, picturesLater: Bool = false,
        clock: VirtualClock = VirtualClock(), notes: RecordingNotes = RecordingNotes(),
        connectivity: (any ConnectivityMonitor)? = nil
    ) {
        self.clock = clock
        self.notes = notes
        self.store = store
        captures = CaptureBox(withAudio: withAudio, reformats: reformats, picturesLater: picturesLater)
        runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
            connectivity: connectivity, serviceBrowser: directory,
            videoEncoders: withEncoder ? encoders : nil, notes: notes)
    }

    func controller(
        reconnect: ReconnectPolicy = ReconnectPolicy(), selfSized: SelfSizedSink = SelfSizedSink()
    ) -> CastController {
        CastController(
            CastEnvironment(
                runtime: runtime, sinks: [sink, selfSized], sources: sources, store: store,
                reconnect: reconnect))
    }

    /// 可选的内容源：听用例指挥的那个（合成采集），以及一个只吐一帧就保持打开的「另一路源」。
    var sources: [SourceOption] {
        let captures = self.captures
        return [
            SourceOption(id: TestScreenSource.sourceID) { captures.makeSource() },
            SourceOption(id: SourceID("recording")) { RecordingSource(frameCount: 1, keepOpen: true) },
        ]
    }

    /// 起一台虚拟车机（监听在给定地址的邀请口上）。
    @discardableResult
    func startCar(at address: String = "192.168.43.77", pullCount: Int = 50) -> VirtualEasyConnCar {
        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(host: address, port: 10930), width: 1908, height: 672,
            pullCount: pullCount, enforceFirstFrameCheck: true, reconnectable: true)
        car.start(env: runtime)
        return car
    }

    /// 让一台车机出现在网络上（只是广播；有没有真车在听是另一回事）。
    func announceCar(at address: String = "192.168.43.77", huid: String? = "HU-0001") {
        var txt = ["ec_name": "宽屏车机", "port": "10930"]
        if let huid { txt["huid"] = huid }
        directory.publish(ServiceInstance(id: carServiceID, addresses: [address], port: 49850, txt: txt))
    }

    /// 采到的声音的排法：故意和约定的不一样（大端），源要换过来。
    static let capturedAudio = PCMFormat.int16(sampleRate: 44100, channels: 2, byteOrder: .big)

    /// 送一块声音，并等源处理完。返回这一块第一帧的帧号。
    @discardableResult
    func emitAudio(frames: Int, ptsNanos: Int64) async throws -> Int {
        let capture = try XCTUnwrap(captures.latestAudio)
        let source = try XCTUnwrap(captures.latestSource)
        let expected = source.stats.audioChunks + 1
        let first = capture.emit(frames: frames, ptsNanos: ptsNanos, format: World.capturedAudio)
        try await waitUntil("声音那一路处理完第 \(expected) 块") { source.stats.audioChunks == expected }
        return first
    }

    /// 让正在投的这条会话断一次，过重连前的那一次退避，不多拨。
    ///
    /// 下一帧画面送不出去（`BreakableSink`）→ 编排器记一次失败、挂上退避的闹钟 → 这里等到那只闹钟挂上了，
    /// 正好拨过它。之后连回来、出画面是各方自己转出来的：调用的人接着等它要的样子，不用再拨钟（亿连宿对
    /// 同一台车机留的 200 毫秒冷却也在这 250 毫秒里过去了）。
    ///
    /// 代替「等的条件里每看一眼拨 250 毫秒」：那样钟走多远看的是机器忙不忙（`BoundedSteps` 开头的说明）
    /// ——控制器整包挤着跑，同样的写法把钟拨过了头、红过一遍。
    ///
    /// - Parameter backoff: 这一次重连前退避多久（头一次失败是 `ReconnectPolicy.backoff`）。
    func dropTheSessionAndPassTheBackoff(
        framePtsNanos: Int64 = 33_333_333, backoff: TimeSpan = ReconnectPolicy().backoff,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let mark = dropTheSession(framePtsNanos: framePtsNanos)
        await passTheBackoff(since: mark, backoff: backoff, file: file, line: line)
    }

    /// 上面那一下的前一半：让下一帧画面送不出去、送一帧。返回断之前钟上的记号，交给 `passTheBackoff`
    /// ——中间要先看一眼「正在重连」的用例分两步叫。
    func dropTheSession(framePtsNanos: Int64 = 33_333_333) -> Int {
        let mark = clock.scheduledCount
        sink.breakNextSend()
        captures.latestCapture?.emit(ptsNanos: framePtsNanos)
        return mark
    }

    /// 后一半：等 `mark` 之后挂上的那只退避的闹钟，正好拨过它。
    func passTheBackoff(
        since mark: Int, backoff: TimeSpan = ReconnectPolicy().backoff, file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let armed = await clock.newTimer(since: mark, lasting: backoff)
        XCTAssertTrue(armed, "会话断了，重连前的退避挂上了", file: file, line: line)
        clock.advance(by: backoff)
    }

    /// 送一帧画面，并等编码循环拿到它。
    func emitFrame(_ index: Int) async throws {
        let capture = try XCTUnwrap(captures.latestCapture)
        let source = try XCTUnwrap(captures.latestSource)
        let expected = source.stats.capturedFrames + 1
        capture.emit(ptsNanos: Int64(index) * 33_333_333)
        try await waitUntil("编码循环拿到第 \(index) 帧") { source.stats.capturedFrames == expected }
    }
}

/// 只交出一个参数集单元就结束的内容源（画面口连上了、图像一直没来）。
struct ParameterSetsOnlySource: ProjectionSource {
    static let sourceID = SourceID("parameter-sets-only")
    let id = ParameterSetsOnlySource.sourceID
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let parameterSets = Data([0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1F, 0, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80])
        return AsyncStream { continuation in
            continuation.yield(
                .video(VideoFrame(codec: .h264, annexB: parameterSets, ptsNanos: 0, keyframe: true)))
            continuation.finish()
        }
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

/// 起不来的内容源：`start` 就抛「开始的条件不具备」。
struct UnavailableSource: ProjectionSource {
    let id = SourceID("unavailable")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        throw ContentSourceError.unavailable("没有导入证书")
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

/// 起不来的内容源，而且它抛的错说得出是哪一种。
struct UnavailableSourceThatSaysWhy: ProjectionSource {
    struct Failure: ContentSourceFailure, Equatable {
        let endingBeforeFirstPicture: ContentSourceEnding?
    }

    let id = SourceID("unavailable-says-why")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    let why: ContentSourceEnding

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        throw Failure(endingBeforeFirstPicture: why)
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

/// 一帧画面都不出的内容源，被问到「为什么」时怎么答可以配：说出一个原因、说不知道，或者一直不答、
/// 直到问它的那个任务被取消。可以配成交出参数集就自己结束，也可以配成一直开着、等 `stop()`。
final class ExplainingSource: ProjectionSource, @unchecked Sendable {
    enum Answer: Sendable {
        case says(ContentSourceEnding?)
        case waitsUntilCancelled
    }

    static let sourceID = SourceID("explaining")
    let id = ExplainingSource.sourceID
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)

    private let answer: Answer
    private let endsByItself: Bool
    private let lock = NSLock()
    private var asked = 0
    private var started = 0
    private var open: AsyncStream<MediaFrame>.Continuation?
    /// 「一直不答」时等在这上面：留着它，流就不会自己结束，只有任务被取消才醒。
    private let never = AsyncStream<Never>.makeStream()

    init(answer: Answer, endsByItself: Bool = true) {
        self.answer = answer
        self.endsByItself = endsByItself
    }

    var timesAsked: Int { lock.withLock { asked } }
    var timesStarted: Int { lock.withLock { started } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let parameterSets = Data([0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1F, 0, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80])
        let (stream, continuation) = AsyncStream<MediaFrame>.makeStream()
        continuation.yield(
            .video(VideoFrame(codec: .h264, annexB: parameterSets, ptsNanos: 0, keyframe: true)))
        if endsByItself {
            continuation.finish()
        }
        lock.withLock {
            if !endsByItself { open = continuation }
            started += 1
        }
        return stream
    }

    func inject(_ event: InputEvent) async {}

    func stop() async {
        lock.withLock { open }?.finish()
    }

    func endingBeforeFirstPicture() async -> ContentSourceEnding? {
        lock.withLock { asked += 1 }
        switch answer {
        case .says(let ending):
            return ending
        case .waitsUntilCancelled:
            for await _ in never.stream {}
            return nil
        }
    }
}

let remembered = RememberedReceiver(sinkID: "easyconn.reverse", identity: "HU-0001", name: "宽屏车机")

/// `XCTUnwrap` 的参数是自动闭包，里面不能 `await`；这个普通函数可以。
func unwrap<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}

func isStreaming(_ snapshot: CastSnapshot) -> Bool {
    if case .streaming? = snapshot.session?.phase { return true }
    return false
}

/// 控制器在仿真里走整套流程：发现 → 投屏 → 进度与失败归因 → 重连 → 记住并自动连上次的车。
final class CastControllerTests: XCTestCase {
    // MARK: 发现

    func testDiscoveryListsReceiversAndTracksThemLeaving() async throws {
        let world = World()
        let controller = world.controller()
        let initial = await controller.snapshot
        XCTAssertTrue(initial.receivers.rows.isEmpty)
        XCTAssertNil(initial.session)

        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        XCTAssertEqual(row.peer.name, "宽屏车机")
        XCTAssertEqual(row.peer.id, "192.168.43.77:10930")
        XCTAssertFalse(row.isLastUsed)

        world.directory.withdraw(carServiceID)
        try await waitUntil("车机下线后从列表消失") { await controller.snapshot.receivers.rows.isEmpty }
    }

    func testPermissionDenialShowsAsAnIssueAndRestartRecovers() async throws {
        let world = World()
        world.directory.denyPermission()
        let controller = world.controller()
        await controller.startDiscovery()
        try await waitUntil("报出没有本地网络权限") {
            await controller.snapshot.receivers.issues[world.sink.id] == .localNetworkPermissionDenied
        }

        // 用户去系统设置里打开了权限，回到前台：重新开始发现。
        world.directory.grantPermission()
        world.announceCar()
        await controller.startDiscovery()
        try await waitUntil("恢复后列出车机") { await controller.snapshot.receivers.rows.count == 1 }
        let issues = await controller.snapshot.receivers.issues
        XCTAssertTrue(issues.isEmpty)
    }

    func testStoppingDiscoveryStopsTheBrowse() async throws {
        let world = World()
        let controller = world.controller()
        await controller.startDiscovery()
        try await waitUntil("浏览已开始") { world.directory.activeBrowseCount == 1 }
        await controller.stopDiscovery()
        try await waitUntil("浏览已停止") { world.directory.activeBrowseCount == 0 }
        // 已经没有人在听服务目录了：这时公布的车机没有谁会报给控制器，不用再等一会儿看它来不来。
        world.announceCar()
        let rows = await controller.snapshot.receivers.rows
        XCTAssertTrue(rows.isEmpty, "停了之后不再更新列表")
    }

    // MARK: 投屏

    /// 发现车机后点「连接」，返回这一行。
    private func discoverCar(_ world: World, _ controller: CastController) async throws -> ReceiverRow {
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        return try unwrap(await controller.snapshot.receivers.rows.first)
    }

    func testCastingStreamsToTheCarAndReportsProgress() async throws {
        let world = World()
        let car = world.startCar()
        let controller = world.controller()
        let row = try await discoverCar(world, controller)

        await controller.cast(to: row)
        let connecting = await controller.snapshot.session
        XCTAssertEqual(connecting?.peer, row.peer)
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        let session = try unwrap(await controller.snapshot.session)
        XCTAssertEqual(
            session.phase,
            .streaming(
                NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: false)))
        XCTAssertEqual(session.reconnects, 0)

        for index in 0..<5 { try await world.emitFrame(index) }
        try await waitUntil("车机上屏 5 帧") { await car.recorder.videoCount() == 5 }
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)

        let before = try unwrap(await controller.snapshot.session?.throughput)
        let quiet = try unwrap(await controller.throughputReading())
        XCTAssertEqual(quiet.totalFrames, 5, "只读一下（界面退到后台时只为诊断汇总这样读）")
        let untouched = try unwrap(await controller.snapshot.session?.throughput)
        XCTAssertEqual(untouched, before, "不改快照、不推")
        await controller.refreshThroughput()
        let throughput = try unwrap(await controller.snapshot.session?.throughput)
        XCTAssertEqual(throughput.totalFrames, 5)
        XCTAssertEqual(throughput.totalKeyframes, 1)
        XCTAssertEqual(throughput.framesPerSecond, 2.5, "虚拟钟没走，5 帧都在 2 秒的窗口里")
        XCTAssertGreaterThan(throughput.bitsPerSecond, 0)
        let failure = await controller.snapshot.lastFailure
        XCTAssertNil(failure)
    }

    /// 源带声音、接收端也收：协商结果带声音，声音经控制器搭的整条管线到车机。
    /// （上一条用例是另一半：亿连收声音，但源没有声音，协商结果就不带。）
    func testAScreenSourceWithSoundIsHeardInTheCar() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        let session = try unwrap(await controller.snapshot.session)
        XCTAssertEqual(
            session.phase,
            .streaming(NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true))
        )

        try await world.emitFrame(0)
        try await world.emitAudio(frames: 1764, ptsNanos: 0)
        try await waitUntil("车机收到 2 包声音") { await car.recorder.audioCount() == 2 }
        let heard = await car.recorder.frames.compactMap { frame -> AudioFrame? in
            guard case .audio(let audio) = frame else { return nil }
            return audio
        }
        XCTAssertEqual(heard.map(\.sampleRate), [44100, 44100])
        XCTAssertEqual(
            heard.map(\.payload),
            [
                SyntheticAudioCapture.expectedPCM(firstFrame: 0, frames: 882, channels: 2),
                SyntheticAudioCapture.expectedPCM(firstFrame: 882, frames: 882, channels: 2),
            ])
        let starts = await car.mirror.audioStarts
        XCTAssertEqual(starts, 1)
        await controller.stopCasting()
    }

    func testStoppingTearsTheSessionDownWithoutCallingItAFailure() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }

        await controller.stopCasting()
        let after = await controller.snapshot
        XCTAssertNil(after.session)
        XCTAssertNil(after.lastFailure, "用户主动停止不是失败")
        XCTAssertTrue(try XCTUnwrap(world.encoders.encoders.first).isFinished, "返回时会话已经拆完")

        await controller.stopCasting()
        await controller.refreshThroughput()
        let again = await controller.snapshot
        XCTAssertNil(again.session)
    }

    func testCastingToAnotherReceiverReplacesTheSession() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        let row = try await discoverCar(world, controller)
        await controller.cast(to: row)
        try await waitUntil("第一次出画面") { isStreaming(await controller.snapshot) }

        let mark = world.clock.scheduledCount
        await controller.cast(to: row)
        // 同一台车机刚停掉：亿连宿要留 200ms 冷却才再发邀请（车机断开后的 100ms 里不执行邀请）。
        await world.passTheInviteCooldown(since: mark)
        try await waitUntil("第二次出画面") {
            let snapshot = await controller.snapshot
            return world.captures.count == 2 && isStreaming(snapshot)
        }
        XCTAssertTrue(try XCTUnwrap(world.encoders.encoders.first).isFinished, "前一个会话已收尾")
        XCTAssertEqual(world.encoders.encoders.count, 2)
    }

    /// 出过画面之后源自己结束：会话结束，不算失败。
    func testASourceEndingAfterItShowedPictureEndsTheSessionCleanly() async throws {
        let world = World()
        let car = world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }

        world.captures.latestCapture?.finish()
        try await waitUntil("会话结束") { await controller.snapshot.session == nil }
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(snapshot.lastEnding?.cause, .sourceFinished)
    }

    /// 内容源起来了、画面还没有的那一段：界面上一直是「等第一帧」，这台车机也还不算用过。
    /// 编排器的「出画面」在内容源起来之后紧跟着就报，所以连着看一会儿。
    private func assertKeepsWaitingForTheFirstPicture(
        _ world: World, _ controller: CastController, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil("连上了，内容源起来了", file: file, line: line) {
            guard case .starting? = await controller.snapshot.session?.phase else { return false }
            return world.captures.latestSource?.isStarted == true
        }
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 2_000_000)
            let snapshot = await controller.snapshot
            guard case .starting? = snapshot.session?.phase else {
                return XCTFail(
                    "画面还没有，不该是 \(String(describing: snapshot.session?.phase))", file: file, line: line)
            }
            XCTAssertNil(snapshot.lastReceiver, "没出过画面的不算用过", file: file, line: line)
        }
    }

    /// 车载界面那样的内容源（启动之后画面才来）：内容源起来了、会话在送了，界面上还是「等第一帧」；
    /// 第一帧画面到手才是「正在出画面」，这时才把这台车机记成用过的。
    func testASourceWhosePicturesComeLaterIsNotStreamingUntilItsFirstPicture() async throws {
        let world = World(picturesLater: true)
        let car = world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await assertKeepsWaitingForTheFirstPicture(world, controller)

        try await world.emitFrame(0)
        try await waitUntil("第一帧到手，正在出画面") { isStreaming(await controller.snapshot) }
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        try await waitUntil("出过画面，记成用过的") { await controller.snapshot.lastReceiver != nil }
        let first = try XCTUnwrap(world.notes.notes(about: "cast.picture.first").first)
        XCTAssertEqual(first["n"], "1")
    }

    /// 等第一帧的时候内容源自己结束了：从头到尾没到过「正在出画面」，以「投屏内容未能开始」收场，
    /// 这台车机不记成用过的。
    func testASourceWhosePicturesNeverComeEndsWithoutEverStreaming() async throws {
        let world = World(picturesLater: true)
        world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await assertKeepsWaitingForTheFirstPicture(world, controller)

        world.captures.latestCapture?.finish()
        try await waitUntil("会话结束") { await controller.snapshot.session == nil }
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.lastFailure?.reason, .contentDidNotStart)
        XCTAssertNil(snapshot.lastReceiver)
    }

    /// 内容源只交出过参数集（没有图像）就结束了：和一帧都没出一样，是「投屏内容未能开始」，不是「投完了」。
    func testASourceThatOnlyHandedOverParameterSetsNeverStarted() async throws {
        let world = World()
        world.startCar()
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink],
                sources: [SourceOption(id: ParameterSetsOnlySource.sourceID) { ParameterSetsOnlySource() }],
                store: world.store))
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("会话结束") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.lastFailure?.reason, .contentDidNotStart)
        XCTAssertEqual(snapshot.lastFailure?.detail, "ContentSourceError.endedBeforeFirstPicture")
        XCTAssertTrue(world.notes.notes(about: "cast.picture.first").isEmpty)
        let ended = try XCTUnwrap(world.notes.notes(about: "cast.end").first)
        XCTAssertEqual(ended["frames"], "1", "交出过一个视频单元，但里面没有画面")
    }

    /// 源起来了，却一帧画面都没出就自己结束了（车载界面的源等不到手机接上时就是这样）：
    /// 这次投屏没成，算失败，归到「出画面」这一步、原因是投屏内容没能开始——不能静悄悄地回到首页。
    func testASourceEndingBeforeAnyPictureIsAFailure() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("源起来了") { isStreaming(await controller.snapshot) }

        world.captures.latestCapture?.finish()
        try await waitUntil("会话结束") { await controller.snapshot.session == nil }
        let snapshot = await controller.snapshot
        let failure = try XCTUnwrap(snapshot.lastFailure, "没出过画面就结束：是失败")
        XCTAssertEqual(failure.stage, .media)
        XCTAssertEqual(failure.reason, .contentDidNotStart)
        XCTAssertEqual(failure.detail, "ContentSourceError.endedBeforeFirstPicture")
        XCTAssertEqual(snapshot.failedPeer?.name, "宽屏车机")
        XCTAssertEqual(snapshot.lastEnding?.source, TestScreenSource.sourceID)
        // 现场记录里也看得出来：结束那一笔写着一帧都没出过，也没有「第一帧画面」那一笔。
        let ended = try XCTUnwrap(world.notes.notes(about: "cast.end").first)
        XCTAssertEqual(
            [ended["cause"], ended["stage"], ended["reason"], ended["frames"]],
            ["failed", "media", "contentDidNotStart", "0"])
        XCTAssertEqual(ended["detail"], "ContentSourceError.endedBeforeFirstPicture")
        XCTAssertEqual(world.notes.notes(about: "cast.picture.first"), [])
    }

    private func controller(_ world: World, casting source: ExplainingSource) -> CastController {
        CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink],
                sources: [SourceOption(id: ExplainingSource.sourceID) { source }], store: world.store))
    }

    /// 内容源没出画面就自己结束，而且说得出为什么：失败原因就是它说的那一项，现场记录的 `cast.end` 里
    /// 也是那个名字。真机上手机没有来连的那几遍，以前只有笼统的一句，建议还指向了证书。
    func testASourceThatSaysWhyItNeverShowedAPictureGetsThatReason() async throws {
        for ending in ContentSourceEnding.allCases {
            let world = World()
            world.startCar()
            let source = ExplainingSource(answer: .says(ending))
            let controller = controller(world, casting: source)
            await controller.cast(to: try await discoverCar(world, controller))
            try await waitUntil("会话结束（\(ending)）") {
                let snapshot = await controller.snapshot
                return snapshot.session == nil && snapshot.lastEnding != nil
            }
            let lastFailure = await controller.snapshot.lastFailure
            let failure = try XCTUnwrap(lastFailure, "\(ending)")
            XCTAssertEqual(failure.stage, .media)
            XCTAssertEqual(failure.reason, CastFailure.Reason(ending))
            XCTAssertEqual(failure.detail, "ContentSourceError.endedBeforeFirstPicture")
            XCTAssertEqual(source.timesAsked, 1, "问一次")
            let ended = try XCTUnwrap(world.notes.notes(about: "cast.end").first)
            XCTAssertEqual(
                [ended["cause"], ended["stage"], ended["reason"]], ["failed", "media", "\(ending)"])
        }
    }

    /// 问了，源说不知道：和以前一样，是笼统的「投屏内容未能开始」。
    func testASourceThatCannotSayWhyGetsTheGeneralReason() async throws {
        let world = World()
        world.startCar()
        let source = ExplainingSource(answer: .says(nil))
        let controller = controller(world, casting: source)
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("会话结束") { await controller.snapshot.session == nil }
        let reason = await controller.snapshot.lastFailure?.reason
        XCTAssertEqual(reason, .contentDidNotStart)
        XCTAssertEqual(source.timesAsked, 1)
    }

    /// 用户点停止时不去问内容源「为什么没出画面」：停止这条路不等内容源的回答。这个源被问到会一直不答
    /// （直到问它的任务被取消），所以要是问了，这里也看得出来——它数着被问的次数。
    func testStoppingNeverAsksTheSourceWhyThereWasNoPicture() async throws {
        let world = World()
        world.startCar()
        let source = ExplainingSource(answer: .waitsUntilCancelled, endsByItself: false)
        let controller = controller(world, casting: source)
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("内容源起来了，还没出画面") { source.timesStarted == 1 }
        let casting = await controller.snapshot.session
        XCTAssertNotNil(casting)

        let stopped = await raceAgainstTimeout(seconds: 20) { await controller.stopCasting() }
        guard case .value = stopped else { return XCTFail("停止没有在时限内返回：\(stopped)") }
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
        XCTAssertEqual(source.timesAsked, 0, "点停止不问")
    }

    /// 内容源自己结束了，被问到「为什么」却迟迟不答（但被取消时会醒）：等到时限为止，然后按「不知道」收场，
    /// 不会一直停在「正在启动」。时限按运行环境的时钟算，这里拨虚拟时钟。
    /// 不理会取消的实现这个时限管不住（`withDeadline` 要等它自己结束），那是内容源那一头的约定。
    func testASourceSlowToSayWhyIsOnlyWaitedForUntilTheLimit() async throws {
        let world = World()
        world.startCar()
        let source = ExplainingSource(answer: .waitsUntilCancelled)
        let controller = controller(world, casting: source)
        let row = try await discoverCar(world, controller)
        let mark = world.clock.scheduledCount
        await controller.cast(to: row)
        try await waitUntil("内容源结束了，控制器在问它") { source.timesAsked == 1 }
        let waiting = await controller.snapshot.session
        XCTAssertNotNil(waiting, "还在等回答：这一次还没收场")

        await world.clock.pass(
            ControllerLimits.sourceEndingAnswer, armedSince: mark, "问内容源为什么结束，只等到时限")
        try await waitUntil("到时限了，会话收场") { await controller.snapshot.session == nil }
        let last = await controller.snapshot.lastFailure
        let failure = try XCTUnwrap(last)
        XCTAssertEqual(failure.reason, .contentDidNotStart)
        XCTAssertEqual(source.timesAsked, 1)
    }

    /// 一次投屏在现场记录里留下的几笔：开始（用哪个源、投给谁、是用户点的还是自动连的）、第一帧画面、
    /// 第一包声音、结束（怎么结束的、一共出过多少帧画面）。界面上的「正在投屏」是内容源起来那一刻报的，
    /// 画面到没到、多久到的，要看这几笔。
    func testACastLeavesItsStartFirstPictureFirstSoundAndEndInTheNotes() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("内容源起来了") { isStreaming(await controller.snapshot) }
        let started = try XCTUnwrap(world.notes.notes(about: "cast.start").first)
        XCTAssertEqual(started["source"], TestScreenSource.sourceID.raw)
        XCTAssertEqual(started["sink"], "easyconn.reverse")
        XCTAssertEqual(started["peer"], "192.168.43.77:10930")
        XCTAssertEqual(started["by"], "user")
        XCTAssertEqual(world.notes.notes(about: "cast.picture.first"), [], "还没有画面：不记")

        world.clock.advance(by: .milliseconds(300))
        try await world.emitFrame(0)
        try await world.emitFrame(1)
        try await world.emitAudio(frames: 1764, ptsNanos: 0)
        try await waitUntil("两帧画面、两包声音到了车机") {
            let (video, audio) = await (car.recorder.videoCount(), car.recorder.audioCount())
            return video == 2 && audio == 2
        }
        let pictures = world.notes.notes(about: "cast.picture.first")
        XCTAssertEqual(pictures.count, 1, "只记第一帧")
        XCTAssertEqual(pictures.first?["n"], started["n"])
        XCTAssertEqual(pictures.first?["afterMs"], "300", "内容源起来之后过了多久才有画面")
        XCTAssertEqual(pictures.first?["keyframe"], "true")
        XCTAssertGreaterThan(Int(pictures.first?["bytes"] ?? "") ?? 0, 0)
        let sounds = world.notes.notes(about: "cast.sound.first")
        XCTAssertEqual(sounds.count, 1, "只记第一包")
        XCTAssertEqual(
            [sounds.first?["encoding"], sounds.first?["rate"], sounds.first?["channels"]],
            ["pcm", "44100", "2"])

        await controller.stopCasting()
        let ended = try XCTUnwrap(world.notes.notes(about: "cast.end").first)
        XCTAssertEqual(ended["n"], started["n"])
        XCTAssertEqual(ended["cause"], "stoppedInApp")
        XCTAssertEqual(ended["frames"], "2")
        XCTAssertNil(ended["reason"], "不是失败：没有原因那几项")
        XCTAssertEqual(world.notes.notes(about: "cast.end").count, 1)
    }

    /// 源根本起不来，并且说了是自己这一头的问题（车载界面的源没有导入证书、系统接口用不了时就是这样）：
    /// 同样归到投屏内容没能开始，细节进诊断；不是「未知错误」。
    func testASourceThatCannotStartSaysTheContentDidNotStart() async throws {
        let world = World()
        world.startCar()
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink],
                sources: [SourceOption(id: SourceID("unavailable")) { UnavailableSource() }],
                store: world.store))
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("启动失败后会话结束") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let failure = try unwrap(await controller.snapshot.lastFailure)
        XCTAssertEqual(failure.stage, .media)
        XCTAssertEqual(failure.reason, .contentDidNotStart)
        XCTAssertEqual(failure.detail, "ContentSourceError.unavailable(没有导入证书)")
    }

    /// 源根本起不来，而且它抛的错说得出是哪一种（手机没连 Wi‑Fi、没有配件证书、配件证书这一刻读不出来）：
    /// 失败原因就是那一项，现场记录的 `cast.end` 里也是那个名字。以前这几种都是笼统的「投屏内容未能开始，
    /// 请导出诊断」。
    func testASourceThatCannotStartAndSaysWhyGetsThatReason() async throws {
        for why in [ContentSourceEnding.phoneHasNoLocalNetwork, .identityMissing, .identityUnreadable] {
            let world = World()
            world.startCar()
            let source = UnavailableSourceThatSaysWhy(why: why)
            let controller = CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [world.sink],
                    sources: [SourceOption(id: source.id) { source }], store: world.store))
            await controller.cast(to: try await discoverCar(world, controller))
            try await waitUntil("启动失败后会话结束（\(why)）") {
                let snapshot = await controller.snapshot
                return snapshot.session == nil && snapshot.lastEnding != nil
            }
            let failure = try unwrap(await controller.snapshot.lastFailure)
            XCTAssertEqual(failure.stage, .media)
            XCTAssertEqual(failure.reason, CastFailure.Reason(why))
            XCTAssertTrue(failure.reason.meansCastNeverStarted)
            let ended = try XCTUnwrap(world.notes.notes(about: "cast.end").first)
            XCTAssertEqual([ended["cause"], ended["stage"], ended["reason"]], ["failed", "media", "\(why)"])
        }
    }

    // MARK: 失败归因

    /// 广播里有这台车，但它的邀请口没人听：连不上，归到「建立连接」这一步。
    func testUnreachableReceiverIsDiagnosedAtTheLinkStage() async throws {
        let world = World()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("连接失败后会话结束") { await controller.snapshot.session == nil }

        let failure = try unwrap(await controller.snapshot.lastFailure)
        XCTAssertEqual(failure.stage, .link)
        XCTAssertEqual(failure.reason, .receiverUnreachable)
        XCTAssertEqual(world.captures.latestSource?.stats.capturedFrames, 0)
    }

    /// 连上了、协商也过了，但编码器开不起来：归到「出画面」这一步；会话拆掉。
    func testEncoderProblemIsDiagnosedAtTheMediaStage() async throws {
        let world = World(withEncoder: false)
        world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("启动失败后会话结束") { await controller.snapshot.session == nil }

        let failure = try unwrap(await controller.snapshot.lastFailure)
        XCTAssertEqual(failure.stage, .media)
        XCTAssertTrue(failure.detail.contains("noVideoEncoder"), failure.detail)
    }

    /// 车机的投屏软件没有激活：它查完授权就把会话拆了。失败页上是单列的原因（不是「车机拒绝了连接请求」），
    /// 而且不再重连——每连一次车机就再弹一次「软件尚未激活」。
    func testACarWhoseSoftwareIsNotActivatedGetsItsOwnReasonAndIsNotRetried() async throws {
        let world = World()
        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(host: "192.168.43.77", port: 10930), width: 1908, height: 672,
            pullCount: 50, enforceFirstFrameCheck: true, reconnectable: true, license: .notActivated)
        car.start(env: world.runtime)
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("车机查完授权、决定拆会话") { await car.mirror.notActivatedTeardowns == 1 }
        world.clock.advance(by: VirtualEasyConnCar.measuredNotActivatedTeardown)
        try await waitUntil("这次投屏结束") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let failure = try unwrap(await controller.snapshot.lastFailure)
        XCTAssertEqual(failure.stage, .handshake)
        XCTAssertEqual(failure.reason, .receiverNotActivated)

        // 这次投屏已经结束：编排器的 `run` 返回了才会报结束，重连是它在 `run` 里做的，到这里已经定了。
        let (teardowns, session) = await (car.mirror.notActivatedTeardowns, controller.snapshot.session)
        XCTAssertEqual(teardowns, 1, "车机只被连了一次：没有再去重连")
        XCTAssertNil(session)
    }

    /// 上次用的车机现在没有激活：它一出现，自动连过去一次，被它拒了。之后它下线再上线，不再自动去连
    /// （每连一次它就弹一次「软件尚未激活」）；用户自己再点，才再连。
    func testACarThatIsNotActivatedIsNotAutoConnectedAgainUntilTheUserCasts() async throws {
        let world = World()
        ReceiverMemory(store: world.store).remember(
            DiscoveredPeer(id: "x", name: "宽屏车机", sinkID: world.sink.id, identity: "HU-0001"))
        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(host: "192.168.43.77", port: 10930), width: 1908, height: 672,
            pullCount: 50, enforceFirstFrameCheck: true, reconnectable: true, license: .notActivated)
        car.start(env: world.runtime)
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("自动连了一次，车机查完授权、决定拆会话") { await car.mirror.notActivatedTeardowns == 1 }
        world.clock.advance(by: VirtualEasyConnCar.measuredNotActivatedTeardown)
        try await waitUntil("这次投屏结束") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let reason = await controller.snapshot.lastFailure?.reason
        XCTAssertEqual(reason, .receiverNotActivated)

        // 车机下线又上线：平时这会再自动连一次。
        world.directory.withdraw(carServiceID)
        try await waitUntil("车下线") { await controller.snapshot.receivers.rows.isEmpty }
        world.announceCar()
        try await waitUntil("车回来了") { await controller.snapshot.receivers.rows.count == 1 }
        // 自动连不连是在处理那一条发现事件的同一步里定的：车在表里的这份快照，要连的话已经在连了。
        let (teardowns, session) = await (car.mirror.notActivatedTeardowns, controller.snapshot.session)
        XCTAssertEqual(teardowns, 1, "没有再自动去连")
        XCTAssertNil(session)
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["auto"])

        // 用户自己点：照连（车机也许已经激活了）。同一台车机刚断开，亿连宿要过了冷却才再发邀请：先把钟拨过去。
        world.clock.advance(by: .milliseconds(1500))
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("用户点的这一次连过去了") { await car.mirror.notActivatedTeardowns == 2 }
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["auto", "user"])
        world.clock.advance(by: VirtualEasyConnCar.measuredNotActivatedTeardown)
        try await waitUntil("又被拒了") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
    }

    func testStartingANewCastClearsTheOldFailure() async throws {
        let world = World()
        let controller = world.controller()
        let row = try await discoverCar(world, controller)
        await controller.cast(to: row)
        try await waitUntil("第一次连接失败") { await controller.snapshot.lastFailure != nil }

        world.startCar()
        await controller.cast(to: row)
        let during = await controller.snapshot.lastFailure
        XCTAssertNil(during, "开始新的投屏时清掉上一次的失败")
        try await waitUntil("这次连上了") { isStreaming(await controller.snapshot) }
    }

    /// 手机上另一个投屏应用占着我们要监听的端口（它们在后台也占着）：宿重试几次仍开不起来，
    /// 这种失败单独归成一种，界面据此提示去关掉别的投屏应用——只说「连不上」的话用户会去折腾车机和网络。
    /// 整条链是真的亿连宿；端口被占时监听都没开全，一个邀请都不发。
    func testAPortHeldByAnotherAppGetsItsOwnReason() async throws {
        let world = World()
        let car = world.startCar(at: "car")
        let fabric = try XCTUnwrap(world.runtime.fabric as? InMemoryFabric)
        let squatter = try fabric.listen(on: TransportEndpoint("phone:10711"))
        let controller = world.controller()

        var mark = world.clock.scheduledCount
        try await controller.cast(toHost: "car", port: 10930, via: world.sink.id)
        // 宿对「已被占用」隔一会儿再试几次，按注入的时钟等：每一次等的那只闹钟挂上了，正好拨过它。
        for delay in EasyConnReverseSink.defaultListenRetryDelays {
            mark = await world.clock.pass(delay, armedSince: mark, "监听口被占着，隔一会儿再试")
        }
        try await waitUntil("重试用尽，投屏以失败结束") { await controller.snapshot.lastFailure != nil }
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.lastFailure?.stage, .link)
        XCTAssertEqual(snapshot.lastFailure?.reason, .localPortInUse)
        XCTAssertEqual(snapshot.failedPeer?.id, "car:10930")
        XCTAssertNil(snapshot.session)
        let answered = await car.mirror.invitesAnswered
        XCTAssertEqual(answered, 0, "监听都没开全，不该发邀请")
        XCTAssertEqual(world.encoders.encoders.count, 0, "没连上，内容源没有启动")

        // 那个应用退了（端口放出来）之后再投：连得上。
        await squatter.close()
        try await controller.cast(toHost: "car", port: 10930, via: world.sink.id)
        try await waitUntil("这次连上了") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
    }

    /// 车机答应了邀请，却一条连接都没连回来（它认为上一次会话还连着）：这种失败单独归成一种，
    /// 界面据此提示去车机上退出再打开投屏应用。整条链是真的亿连宿，对面是一台只答应不反连的车机。
    func testACarThatAcceptsTheInviteButNeverConnectsBackGetsItsOwnReason() async throws {
        let world = World()
        let fabric = try XCTUnwrap(world.runtime.fabric as? InMemoryFabric)
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                let reader = ChannelReader(invite)
                _ = try? await reader.nextBusiness()
                try? await invite.send(EasyConnFraming.business(0x7000_0011, Data("{}".utf8)))
            }
        }
        let sink = EasyConnReverseSink(handshakeTimeoutNanos: 100_000_000)
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
        )
        try await controller.cast(toHost: "car", port: 10930, via: sink.id)
        // 握手时限按注入的时钟计。等宿停在「邀请已被答应、等车机连回来」这一步再把时间推过去：时钟上这时
        // 挂着握手时限（100ms）和重发邀请的间隔（500ms）。早拨的话，到点的会是「等邀请应答」那一步，
        // 归出来的就不是这一种失败了。
        let clock = world.clock
        try await waitUntil("邀请已被答应，宿在等车机连回来") {
            let pending = clock.pendingDelays
            return pending.contains(.milliseconds(100)) && pending.contains(.milliseconds(500))
        }
        clock.advance(by: .milliseconds(100))
        try await waitUntil("握手时限到，投屏以失败结束") { await controller.snapshot.lastFailure != nil }
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.lastFailure?.stage, .handshake)
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverDidNotCallBack)
        XCTAssertEqual(snapshot.failedPeer?.id, "car:10930")
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(world.encoders.encoders.count, 0, "没连上，内容源没有启动（编码器没开过）")
    }

    // MARK: 重连

    /// 出着画面断了：显示正在重连及原因；接上之后重连次数加一。
    func testInterruptionIsShownAndReconnectIsCounted() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        try await world.emitFrame(0)

        let mark = world.dropTheSession()
        try await waitUntil("显示正在重连") {
            if case .reconnecting(1, let cause)? = await controller.snapshot.session?.phase {
                return cause.stage == .media && cause.reason == .connectionLost
            }
            return false
        }

        await world.passTheBackoff(since: mark)
        try await waitUntil("退避到期后接上") { isStreaming(await controller.snapshot) }
        let session = try unwrap(await controller.snapshot.session)
        XCTAssertEqual(session.reconnects, 1)
        let failure = await controller.snapshot.lastFailure
        XCTAssertNil(failure, "重连成功不留失败")
    }

    /// 车机重启热点后换了地址：重连前按身份找到它的新地址，而不是一直连旧地址。
    func testReconnectFollowsTheCarToItsNewAddress() async throws {
        let world = World()
        world.startCar(at: "192.168.43.77")
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        try await world.emitFrame(0)

        // 车机在新地址上线（同一个 huid），旧地址的广播被新的取代。
        let movedCar = world.startCar(at: "192.168.43.91")
        world.announceCar(at: "192.168.43.91")
        try await waitUntil("列表里换成新地址") {
            await controller.snapshot.receivers.rows.map(\.peer.id) == ["192.168.43.91:10930"]
        }

        await world.dropTheSessionAndPassTheBackoff()
        try await waitUntil("在新地址接上") {
            let snapshot = await controller.snapshot
            return snapshot.session?.peer.id == "192.168.43.91:10930" && isStreaming(snapshot)
        }
        try await waitUntil("新地址的车机拿到重连后的关键帧") { await movedCar.recorder.videoCount() >= 1 }
    }

    /// 连成功的端点记下来（给「没发现车机时先试哪个地址」用）：出了画面才记；重连到新地址后新地址排最前。
    func testAddressesThatWorkedAreRememberedNewestFirst() async throws {
        let world = World()
        world.startCar(at: "192.168.43.77")
        let controller = world.controller()
        let memory = ReceiverMemory(store: world.store)
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(memory.recentAddresses(for: world.sink.id), ["192.168.43.77:10930"])
        try await world.emitFrame(0)

        world.startCar(at: "192.168.43.91")
        world.announceCar(at: "192.168.43.91")
        try await waitUntil("列表里换成新地址") {
            await controller.snapshot.receivers.rows.map(\.peer.id) == ["192.168.43.91:10930"]
        }
        await world.dropTheSessionAndPassTheBackoff()
        try await waitUntil("在新地址接上") {
            let snapshot = await controller.snapshot
            return snapshot.session?.peer.id == "192.168.43.91:10930" && isStreaming(snapshot)
        }
        XCTAssertEqual(
            memory.recentAddresses(for: world.sink.id), ["192.168.43.91:10930", "192.168.43.77:10930"])

        // 删除此车机时一起清掉。
        await controller.stopCasting()
        let key = ReceiverInterfaceSize.key(sinkID: world.sink.id.raw, identity: "HU-0001")
        let deleted = await controller.deleteCar(receiverKey: key)
        XCTAssertTrue(deleted)
        XCTAssertEqual(memory.recentAddresses(for: world.sink.id), [])
    }

    /// 没连上的地址不记。
    func testAnAddressThatNeverStreamedIsNotRemembered() async throws {
        let world = World()
        let controller = world.controller(reconnect: ReconnectPolicy(maxReconnects: 0))
        // 这个地址上没有车机：连接被拒。
        try await controller.cast(toHost: "192.168.43.50", port: 10930, via: world.sink.id)
        try await waitUntil("以失败结束") { await controller.snapshot.lastFailure != nil }
        XCTAssertEqual(ReceiverMemory(store: world.store).recentAddresses(for: world.sink.id), [])
    }

    /// 出过画面之后车机连不回来了：跨过 `maxReconnects` 继续按退避重试，直到两分钟期限结束。
    /// 这不算失败（用户下车回家或车机应用重启未恢复）——结束方式是「接收端没有再连回来」。
    func testGivingUpAfterAPictureEndsTheSessionWithoutAFailureAndRecordsWhy() async throws {
        let world = World()
        world.startCar()
        let impatient = ReconnectPolicy(maxReconnects: 2, backoff: .milliseconds(100))
        let controller = world.controller(reconnect: impatient)
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        try await world.emitFrame(0)

        // 车机的广播换到了一个没人在听的地址：之后的重连全部被拒。
        world.announceCar(at: "192.168.43.99")
        try await waitUntil("列表里换成新地址") {
            await controller.snapshot.receivers.rows.map(\.peer.id) == ["192.168.43.99:10930"]
        }
        let mark = world.dropTheSession()
        await world.clock.passEveryBackoff(of: impatient, since: mark)
        for _ in 0..<40 { await Task.yield() }
        let stillActive = await controller.snapshot.session
        XCTAssertNotNil(stillActive, "出过画面后不因 maxReconnects 提前收场")
        world.clock.advance(by: ControllerLimits.receiverReturn)
        try await waitUntil("等满两分钟期限后会话结束") { await controller.snapshot.session == nil }

        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertNil(snapshot.lastFailure, "出过画面之后只是连不上了：不算失败")
        let ended = try XCTUnwrap(world.notes.notes(about: "cast.end").first)
        XCTAssertEqual(
            [ended["cause"], ended["why"]],
            ["receiverDidNotReturn", "limit"],
            "出过画面后按两分钟期限收场")
        XCTAssertTrue(try XCTUnwrap(world.encoders.encoders.first).isFinished)
    }

    // MARK: 记住上次的接收端

    func testReceiverIsRememberedOnceItStreams() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        let row = try await discoverCar(world, controller)
        XCTAssertNil(ReceiverMemory(store: world.store).lastUsed(), "只是发现到，不算用过")

        await controller.cast(to: row)
        try await waitUntil("出画面后记下这台车") { ReceiverMemory(store: world.store).lastUsed() == remembered }
        try await waitUntil("列表里标出上次用过") {
            await controller.snapshot.receivers.rows.first?.isLastUsed == true
        }
    }

    func testReceiverThatNeverStreamedIsNotRemembered() async throws {
        let world = World()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("连接失败") { await controller.snapshot.lastFailure != nil }
        XCTAssertNil(ReceiverMemory(store: world.store).lastUsed())
    }

    /// 上车：上次用的车一出现就自动连上。
    func testLastReceiverIsConnectedAutomaticallyWhenItAppears() async throws {
        let world = World()
        ReceiverMemory(store: world.store).remember(
            DiscoveredPeer(id: "旧地址:10930", name: "宽屏车机", sinkID: world.sink.id, identity: "HU-0001"))
        world.startCar(at: "192.168.43.91")
        let controller = world.controller()
        await controller.startDiscovery()
        let before = await controller.snapshot.session
        XCTAssertNil(before, "车还没出现")

        world.announceCar(at: "192.168.43.91")
        try await waitUntil("自动连上并出画面") { isStreaming(await controller.snapshot) }
        let session = try unwrap(await controller.snapshot.session)
        XCTAssertEqual(session.peer.id, "192.168.43.91:10930", "按身份认车，地址换了也认得")
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        XCTAssertTrue(row.isLastUsed)
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["auto"], "现场记录里写着是自动连的")
    }

    func testAnotherCarIsNotConnectedAutomatically() async throws {
        let world = World()
        ReceiverMemory(store: world.store).remember(
            DiscoveredPeer(id: "x", name: "宽屏车机", sinkID: world.sink.id, identity: "HU-0001"))
        world.startCar()
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar(huid: "HU-9999")
        try await waitUntil("别人的车出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        // 自动连不连是在处理那一条发现事件的同一步里定的：车在表里的这份快照，要连的话已经在连了。
        // （下面几条「不会自动连」的用例同理，都是等到表里有了变化就当场看。）
        let session = await controller.snapshot.session
        XCTAssertNil(session)
        XCTAssertEqual(world.captures.count, 0)
    }

    func testAutomaticConnectionCanBeTurnedOff() async throws {
        let world = World()
        let peer = DiscoveredPeer(id: "x", name: "宽屏车机", sinkID: world.sink.id, identity: "HU-0001")
        ReceiverMemory(store: world.store).remember(peer)
        world.startCar()
        let controller = world.controller()
        await controller.setCarAutoConnect(false, for: ReceiverInterfaceSize.key(for: peer))
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let session = await controller.snapshot.session
        XCTAssertNil(session, "关掉了这台车机的自动连接")
    }

    /// 用户点了停止就算数：车机的广播更新不连回去，车机下线又出现（没成之后它常在清单里闪一下）也不连回去，
    /// 记一笔为什么没连。满了十分钟它再出现（下一次上车），才重新自动连。
    func testStoppingIsRespectedEvenWhenTheCarGoesOfflineAndComesBackUntilTenMinutesHavePassed() async throws
    {
        let world = World()
        ReceiverMemory(store: world.store).remember(
            DiscoveredPeer(id: "x", name: "宽屏车机", sinkID: world.sink.id, identity: "HU-0001"))
        world.startCar()
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("自动连上") { isStreaming(await controller.snapshot) }

        await controller.stopCasting()
        // 车还在，广播内容有更新：不应触发自动连接。
        world.directory.publish(
            ServiceInstance(
                id: carServiceID, addresses: ["192.168.43.77"], port: 49850,
                txt: ["ec_name": "宽屏车机（已改名）", "port": "10930", "huid": "HU-0001"]))
        try await waitUntil("列表更新了名字") {
            await controller.snapshot.receivers.rows.first?.peer.name == "宽屏车机（已改名）"
        }
        let stayedStopped = await controller.snapshot.session
        XCTAssertNil(stayedStopped, "喊停之后不自动连回去")
        XCTAssertEqual(world.captures.count, 1)
        XCTAssertEqual(world.notes.notes(about: "cast.auto.skipped").map { $0["why"] }, ["stopped"])
        // 它还在表里、广播再更新一回：为什么没连只记那一笔，不每来一条广播记一笔。
        world.directory.publish(
            ServiceInstance(
                id: carServiceID, addresses: ["192.168.43.77"], port: 49850,
                txt: ["ec_name": "宽屏车机（又改名）", "port": "10930", "huid": "HU-0001"]))
        try await waitUntil("列表又更新了名字") {
            await controller.snapshot.receivers.rows.first?.peer.name == "宽屏车机（又改名）"
        }
        XCTAssertEqual(world.notes.notes(about: "cast.auto.skipped").map { $0["why"] }, ["stopped"])

        // 车机下线、两秒后又出现：还是不连。
        world.directory.withdraw(carServiceID)
        try await waitUntil("车下线") { await controller.snapshot.receivers.rows.isEmpty }
        world.clock.advance(by: .seconds(2))
        world.announceCar()
        try await waitUntil("车又在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        for _ in 0..<300 { await Task.yield() }
        let stillStopped = await controller.snapshot.session
        XCTAssertNil(stillStopped, "下线又出现：点过停止，不自己投")
        XCTAssertEqual(world.captures.count, 1)
        XCTAssertEqual(
            world.notes.notes(about: "cast.auto.skipped").map { $0["why"] }, ["stopped", "stopped"],
            "为什么没连：它每露一回面记一笔")
        XCTAssertEqual(world.notes.notes(about: "cast.auto.rearmed").count, 0)

        // 满了十分钟，它一直在表里、只是广播更新了一回（人还坐在车里，App 一直开着）：不因此自己投起来——
        // 满没满只在它重新出现的那一下看。
        world.clock.advance(by: CastController.idleLongEnoughToRearm)
        world.directory.publish(
            ServiceInstance(
                id: carServiceID, addresses: ["192.168.43.77"], port: 49850,
                txt: ["ec_name": "宽屏车机（十分钟后）", "port": "10930", "huid": "HU-0001"]))
        try await waitUntil("列表更新了名字") {
            await controller.snapshot.receivers.rows.first?.peer.name == "宽屏车机（十分钟后）"
        }
        for _ in 0..<300 { await Task.yield() }
        let afterTenMinutes = await controller.snapshot.session
        XCTAssertNil(afterTenMinutes, "满了十分钟、它没下线过：广播更新不算它重新出现")
        XCTAssertEqual(world.captures.count, 1)
        XCTAssertEqual(world.notes.notes(about: "cast.auto.rearmed").count, 0)

        // 满了十分钟它再出现（下一次上车）：照旧自动连。
        world.directory.withdraw(carServiceID)
        try await waitUntil("车又下线") { await controller.snapshot.receivers.rows.isEmpty }
        world.announceCar()
        try await waitUntil("满了时限、车回来后再次自动连上") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(world.captures.count, 2)
        XCTAssertEqual(world.notes.notes(about: "cast.auto.rearmed").map { $0["why"] }, ["idle"])
    }

    /// 投屏期间车机的广播闪断过一次（下线又上线）。之后用户喊停，同样不能被自动连回去。
    func testStoppingIsRespectedEvenIfTheCarFlappedDuringTheSession() async throws {
        let world = World()
        ReceiverMemory(store: world.store).remember(
            DiscoveredPeer(id: "x", name: "宽屏车机", sinkID: world.sink.id, identity: "HU-0001"))
        world.startCar()
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("自动连上") { isStreaming(await controller.snapshot) }

        world.directory.withdraw(carServiceID)
        try await waitUntil("广播消失") { await controller.snapshot.receivers.rows.isEmpty }
        world.announceCar()
        try await waitUntil("广播回来") { await controller.snapshot.receivers.rows.count == 1 }
        let stillCasting = await controller.snapshot
        XCTAssertTrue(isStreaming(stillCasting), "广播闪断不影响已经连着的会话")
        XCTAssertEqual(world.captures.count, 1, "也不会另起一个会话")

        await controller.stopCasting()
        world.directory.publish(
            ServiceInstance(
                id: carServiceID, addresses: ["192.168.43.77"], port: 49850,
                txt: ["ec_name": "宽屏车机（已改名）", "port": "10930", "huid": "HU-0001"]))
        try await waitUntil("列表更新了名字") {
            await controller.snapshot.receivers.rows.first?.peer.name == "宽屏车机（已改名）"
        }
        let afterStop = await controller.snapshot.session
        XCTAssertNil(afterStop, "喊停之后不自动连回去")
        XCTAssertEqual(world.captures.count, 1)
    }

    /// 用户喊停之后重新开始找（回到前台、界面上重新找）：表是清空了重报的。旁边还有别的接收端时，不管哪一台
    /// 先报上来，都不会被自动连回去。以前别的那一台先报上来的话，上次用的那台「此刻不在表里」被当成了下线，
    /// 接着它一报上来就自动连了——连不连取决于报上来的先后。
    func testStoppingIsRespectedAcrossRediscoveryWhicheverReceiverReportsFirst() async throws {
        // 仿真的服务目录按服务名的先后报：一个名字排在车机（EasyConn）前面，一个排在后面。
        for otherName in ["AAA-other", "zzz-other"] {
            let world = World()
            ReceiverMemory(store: world.store).remember(
                DiscoveredPeer(id: "x", name: "宽屏车机", sinkID: world.sink.id, identity: "HU-0001"))
            world.startCar()
            let controller = world.controller()
            await controller.startDiscovery()
            world.announceCar()
            world.directory.publish(
                ServiceInstance(
                    id: ServiceInstanceID(name: otherName, type: easyConnType), addresses: ["192.168.43.200"],
                    port: 49850, txt: ["ec_name": "别人的车", "port": "10930", "huid": "HU-9999"]))
            try await waitUntil("自动连上（\(otherName)）") { isStreaming(await controller.snapshot) }
            try await waitUntil("两台都在表里") { await controller.snapshot.receivers.rows.count == 2 }
            await controller.stopCasting()

            await controller.startDiscovery()
            // 连不连是在处理那一条发现事件的同一步里定的：两台都重新列出的那份快照里，该连的已经在连了。
            try await waitUntil("重新找：两台都重新列出") { await controller.snapshot.receivers.rows.count == 2 }
            let relisted = await controller.snapshot
            XCTAssertNil(relisted.session, "喊停之后重新找，不自动连回去（\(otherName)）")
            XCTAssertEqual(world.captures.count, 1, otherName)
            XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["auto"], otherName)

            // 车下线、满了十分钟再回来（别的那台一直在）：照常自动连。
            world.directory.withdraw(carServiceID)
            try await waitUntil("车下线") { await controller.snapshot.receivers.rows.count == 1 }
            world.clock.advance(by: CastController.idleLongEnoughToRearm)
            world.announceCar()
            try await waitUntil("车回来后再次自动连上（\(otherName)）") {
                let snapshot = await controller.snapshot
                return world.captures.count == 2 && isStreaming(snapshot)
            }
            await controller.stopCasting()
        }
    }

    /// 不是用户停的收场之后（这里是出过画面、内容源自己结束了：不算失败，那一台没下线过、不该自动连回去）
    /// 重新开始找：表是清空了重报的，别的接收端先报上来的那一下，上次用的那台「此刻不在表里」不算它下线——
    /// 算的话它一报上来就自动连了，连不连取决于两台报上来的先后。
    func testRediscoveryAfterAnEndingThatWasNotAStopDoesNotCountAsTheCarGoingOffline() async throws {
        // 仿真的服务目录按服务名的先后报：一个名字排在车机（EasyConn）前面，一个排在后面。
        for otherName in ["AAA-other", "zzz-other"] {
            let world = World()
            ReceiverMemory(store: world.store).remember(
                DiscoveredPeer(id: "x", name: "宽屏车机", sinkID: world.sink.id, identity: "HU-0001"))
            let car = world.startCar()
            let controller = world.controller()
            await controller.startDiscovery()
            world.announceCar()
            world.directory.publish(
                ServiceInstance(
                    id: ServiceInstanceID(name: otherName, type: easyConnType), addresses: ["192.168.43.200"],
                    port: 49850, txt: ["ec_name": "别人的车", "port": "10930", "huid": "HU-9999"]))
            try await waitUntil("自动连上（\(otherName)）") { isStreaming(await controller.snapshot) }
            try await waitUntil("两台都在表里") { await controller.snapshot.receivers.rows.count == 2 }
            try await world.emitFrame(0)
            try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
            world.captures.latestCapture?.finish()
            try await waitUntil("内容源自己结束，这一次收了场（\(otherName)）") {
                let snapshot = await controller.snapshot
                return snapshot.session == nil && world.notes.notes(about: "cast.end").count == 1
            }
            let ended = await controller.snapshot
            XCTAssertEqual(ended.lastEnding?.cause, .sourceFinished, "前提：不是失败、不是用户停的（\(otherName)）")
            XCTAssertNil(ended.autoRetry, otherName)

            await controller.startDiscovery()
            try await waitUntil("重新找：两台都重新列出") { await controller.snapshot.receivers.rows.count == 2 }
            for _ in 0..<300 { await Task.yield() }
            let relisted = await controller.snapshot
            XCTAssertNil(relisted.session, "它没下线过：重新找不自动连回去（\(otherName)）")
            XCTAssertEqual(world.captures.count, 1, otherName)
            XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["auto"], otherName)
            XCTAssertEqual(world.notes.notes(about: "cast.auto.skipped").count, 0, otherName)

            // 对照：它真的下线再回来（别的那一台一直在），照常自动连——上面没连不是因为别的什么按着它。
            world.directory.withdraw(carServiceID)
            try await waitUntil("车下线") { await controller.snapshot.receivers.rows.count == 1 }
            let mark = world.clock.scheduledCount
            world.announceCar()
            await world.passTheInviteCooldown(since: mark)
            try await waitUntil("车回来后再次自动连上（\(otherName)）") {
                let snapshot = await controller.snapshot
                return world.captures.count == 2 && isStreaming(snapshot)
            }
            await controller.stopCasting()
        }
    }

    func testForgettingTheLastReceiverStopsAutomaticConnection() async throws {
        let world = World()
        let peer = DiscoveredPeer(id: "x", name: "宽屏车机", sinkID: world.sink.id, identity: "HU-0001")
        ReceiverMemory(store: world.store).remember(peer)
        world.startCar()
        let controller = world.controller()
        let deleted = await controller.deleteCar(receiverKey: ReceiverInterfaceSize.key(for: peer))
        XCTAssertTrue(deleted)
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.receivers.rows.first?.isLastUsed, false)
        XCTAssertNil(ReceiverMemory(store: world.store).lastUsed())
    }

    // MARK: 设置

    func testSettingsPersistAcrossRestarts() async throws {
        let world = World()
        let first = world.controller()
        let defaults = await first.snapshot.settings
        XCTAssertEqual(defaults, CastSettings())

        let changed = CastSettings(resolution: .hd720, maxFrameRate: 60, sendsAudio: false)
        await first.updateSettings(changed)
        let afterUpdate = await first.snapshot.settings
        XCTAssertEqual(afterUpdate, changed)

        let afterRestart = await world.controller().snapshot.settings
        XCTAssertEqual(afterRestart, changed)
    }

    /// 帧率上限对任何接收端都生效：亿连这头最高 60，设置限到 30，编码器就按 30 开；
    /// 旧存档里存着 15 / 24 的，读出来也按最低档 30 显示并按 30 开。
    func testFrameRateSettingCapsWhatTheSourceIsAskedFor() async throws {
        let world = World()
        world.startCar()
        world.store.set(Data(#"{"maxFrameRate": 24}"#.utf8), forKey: "castlink.settings")
        let controller = world.controller()
        let initial = await controller.snapshot.settings.maxFrameRate
        XCTAssertEqual(initial, 30, "旧存档里的 24 读出为最低档 30")
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }

        let configuration = try XCTUnwrap(world.encoders.encoders.first).configuration
        XCTAssertEqual(configuration.fps, 30)
        XCTAssertEqual(configuration.width, 1904, "尺寸仍由车机决定")
        let session = try unwrap(await controller.snapshot.session)
        XCTAssertEqual(
            session.phase,
            .streaming(
                NegotiatedFormat(width: 1904, height: 672, fps: 30, videoCodec: .h264, hasAudio: false)))
    }

    /// 分辨率上限对自己定尺寸的接收端生效：1080p 的接收端，设置限到 720p，编码器就按 1280×720 开。
    func testResolutionSettingShrinksReceiversThatChooseTheirOwnSize() async throws {
        let world = World()
        let controller = world.controller()
        await controller.updateSettings(CastSettings(resolution: .hd720))
        await controller.selectReceiverProtocol(SelfSizedSink.sinkID)
        try await controller.cast(toHost: "10.0.0.9", port: 80, via: SelfSizedSink.sinkID)
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }

        let configuration = try XCTUnwrap(world.encoders.encoders.first).configuration
        XCTAssertEqual([configuration.width, configuration.height], [1280, 720])
        let session = try unwrap(await controller.snapshot.session)
        XCTAssertEqual(
            session.phase,
            .streaming(
                NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)),
            "快照里是这一次实际用的尺寸")
        await controller.stopCasting()
    }

    func testResolutionSettingKeepsTheAspectRatioAndNeverEnlarges() async throws {
        // 超宽的接收端：等比缩进 720p 的框，宽度先顶到。
        let wide = World()
        let wideController = wide.controller(
            selfSized: SelfSizedSink(
                format: NegotiatedFormat(
                    width: 2400, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)))
        await wideController.updateSettings(CastSettings(resolution: .hd720))
        await wideController.selectReceiverProtocol(SelfSizedSink.sinkID)
        try await wideController.cast(toHost: "10.0.0.9", port: 80, via: SelfSizedSink.sinkID)
        try await waitUntil("开始出画面") { isStreaming(await wideController.snapshot) }
        let wideConfiguration = try XCTUnwrap(wide.encoders.encoders.first).configuration
        XCTAssertEqual([wideConfiguration.width, wideConfiguration.height], [1280, 576])
        await wideController.stopCasting()

        // 接收端本来就小于上限：不放大。
        let small = World()
        let smallController = small.controller(
            selfSized: SelfSizedSink(
                format: NegotiatedFormat(width: 800, height: 480, fps: 30, videoCodec: .h264, hasAudio: false)
            ))
        await smallController.updateSettings(CastSettings(resolution: .hd1080))
        await smallController.selectReceiverProtocol(SelfSizedSink.sinkID)
        try await smallController.cast(toHost: "10.0.0.9", port: 80, via: SelfSizedSink.sinkID)
        try await waitUntil("开始出画面") { isStreaming(await smallController.snapshot) }
        let smallConfiguration = try XCTUnwrap(small.encoders.encoders.first).configuration
        XCTAssertEqual([smallConfiguration.width, smallConfiguration.height], [800, 480])
        await smallController.stopCasting()
    }

    func testAutomaticResolutionLeavesTheReceiversOwnSize() async throws {
        let world = World()
        let controller = world.controller()
        await controller.selectReceiverProtocol(SelfSizedSink.sinkID)
        try await controller.cast(toHost: "10.0.0.9", port: 80, via: SelfSizedSink.sinkID)
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        let configuration = try XCTUnwrap(world.encoders.encoders.first).configuration
        XCTAssertEqual([configuration.width, configuration.height], [1920, 1080])
        await controller.stopCasting()
    }

    /// 亿连的尺寸是车机定的，码流尺寸必须与之相等：分辨率上限管不到它，哪怕车机要的比上限大。
    func testResolutionSettingLeavesCarDictatedSizesAlone() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        await controller.updateSettings(CastSettings(resolution: .hd720))
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }

        let configuration = try XCTUnwrap(world.encoders.encoders.first).configuration
        XCTAssertEqual([configuration.width, configuration.height], [1904, 672], "仍是车机协商出的尺寸，比 1280 宽也不动")
        await controller.stopCasting()
    }

    /// 快照里写着这一次投屏用的是哪个源；投屏中改选的源只影响下一次。
    func testSessionKeepsTheSourceItStartedWith() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.source, TestScreenSource.sourceID)

        await controller.selectSource(SourceID("recording"))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.selectedSource, SourceID("recording"), "下一次用新选的")
        XCTAssertEqual(snapshot.session?.source, TestScreenSource.sourceID, "正在投的这一次不变")

        // 会话之后再有进展（这里是断线重连，快照里的会话整份重算）：源仍然是开始时的那个。
        try await world.emitFrame(0)
        await world.dropTheSessionAndPassTheBackoff()
        try await waitUntil("退避到期后重新接上") { await controller.snapshot.session?.reconnects == 1 }
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.source, TestScreenSource.sourceID, "重连之后也不变")

        await controller.stopCasting()
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("新的一次投屏开始") { await controller.snapshot.session != nil }
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.source, SourceID("recording"))
        await controller.stopCasting()
    }

    /// 失败时快照里写着是哪台接收端（界面只留最新一份快照，可能根本没见过那次会话）。
    func testFailureNamesTheReceiverItBelongsTo() async throws {
        let world = World()
        let controller = world.controller()
        // 手填一个没有车机在听的地址：第一次就连不上。
        try await controller.cast(toHost: "10.0.2.99", port: 10930, via: world.sink.id)
        try await waitUntil("这次投屏以失败结束") { await controller.snapshot.lastFailure != nil }
        var snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.failedPeer?.id, "10.0.2.99:10930", "手填地址的失败也带，可以回填表单")
        XCTAssertEqual(snapshot.failedPeer?.sinkID, world.sink.id)

        // 开始新的一次投屏：两个字段一起清掉。
        world.startCar()
        await controller.cast(to: try await discoverCar(world, controller))
        snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertNil(snapshot.failedPeer)
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }

        // 用户主动停止不是失败：不留名字。
        await controller.stopCasting()
        snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertNil(snapshot.failedPeer)
    }

    /// 出过画面之后连接断了、重连用尽：这一次记在当时那台车机名下，但不是失败——没有「失败的那一台」。
    func testAnEndingAfterStreamingBecauseTheCarIsGoneNamesTheCarButIsNotAFailure() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller(reconnect: ReconnectPolicy(maxReconnects: 0))
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }

        world.sink.breakNextSend()
        try await world.emitFrame(0)
        try await waitUntil("这次投屏结束了") { await controller.snapshot.lastEnding != nil }
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertEqual(snapshot.lastEnding?.peer.name, "宽屏车机")
        XCTAssertEqual(snapshot.lastEnding?.peer.id, "192.168.43.77:10930")
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertNil(snapshot.failedPeer)
    }

    /// 「上一次怎么结束的」：在 App 里停的、失败的、内容源自己结束的，都带着接收端和用的源。
    func testLastEndingSaysHowTheCastEnded() async throws {
        let carPeer = DiscoveredPeer(
            id: "192.168.43.77:10930", name: "宽屏车机", sinkID: SinkID("easyconn.reverse"), identity: "HU-0001")
        let world = World()
        world.startCar()
        let controller = world.controller()
        let initial = await controller.snapshot
        XCTAssertNil(initial.lastEnding)

        // 用户在 App 里停止。
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        var snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastEnding, "投屏进行中没有「上一次」")
        await controller.stopCasting()
        snapshot = await controller.snapshot
        XCTAssertEqual(
            snapshot.lastEnding,
            SessionEnding(peer: carPeer, source: TestScreenSource.sourceID, cause: .stoppedInApp))
        XCTAssertNil(snapshot.lastFailure, "不是失败")
        XCTAssertNil(snapshot.failedPeer)

        // 开始新的一次：上一次的记录清掉。
        await controller.selectReceiverProtocol(SelfSizedSink.sinkID)
        try await controller.cast(toHost: "10.0.0.9", port: 80, via: SelfSizedSink.sinkID)
        snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastEnding)
        await controller.stopCasting()
    }

    /// 失败结束时，`lastEnding` 带着归因；`lastFailure` 与 `failedPeer` 是从它算出来的。
    func testFailedEndingCarriesTheFailureAndTheReceiver() async throws {
        let carPeer = DiscoveredPeer(
            id: "192.168.43.77:10930", name: "宽屏车机", sinkID: SinkID("easyconn.reverse"), identity: "HU-0001")
        let world = World()
        // 车机在广播，可那个地址上没人在听；重连额度为 0：头一次连不上，这次投屏就以失败结束（一帧画面都没出过）。
        let controller = world.controller(reconnect: ReconnectPolicy(maxReconnects: 0))
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("这次投屏以失败结束") { await controller.snapshot.lastEnding != nil }
        let snapshot = await controller.snapshot
        guard case .failed(let failure)? = snapshot.lastEnding?.cause else {
            return XCTFail("应是失败：\(String(describing: snapshot.lastEnding))")
        }
        XCTAssertEqual(failure.stage, .link)
        XCTAssertEqual(failure.reason, .receiverUnreachable)
        XCTAssertEqual(snapshot.lastEnding?.peer, carPeer)
        XCTAssertEqual(snapshot.lastEnding?.source, TestScreenSource.sourceID)
        XCTAssertEqual(snapshot.lastFailure, failure)
        XCTAssertEqual(snapshot.failedPeer, carPeer)
    }

    /// 内容源自己结束（比如录制的内容放完了）：正常结束，不是失败。
    func testSourceFinishingIsANormalEnding() async throws {
        let world = World()
        let finite = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [SelfSizedSink()],
                sources: [
                    SourceOption(id: SourceID("recording")) {
                        RecordingSource(frameCount: 2, keepOpen: false)
                    }
                ],
                store: world.store))
        await finite.selectReceiverProtocol(SelfSizedSink.sinkID)
        try await finite.cast(toHost: "10.0.0.9", port: 80, via: SelfSizedSink.sinkID)
        try await waitUntil("内容放完，投屏结束") {
            let snapshot = await finite.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let snapshot = await finite.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .sourceFinished)
        XCTAssertEqual(snapshot.lastEnding?.source, SourceID("recording"))
        XCTAssertEqual(snapshot.lastEnding?.peer.id, "10.0.0.9:80")
        XCTAssertNil(snapshot.lastFailure)
    }

    func testSnapshotShowsTheRememberedReceiverEvenWhenItIsOffline() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        let initial = await controller.snapshot.lastReceiver
        XCTAssertNil(initial)

        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("出画面后快照里有记住的接收端") { await controller.snapshot.lastReceiver == remembered }

        // 重启后车机不在线：列表是空的，但快照仍然知道记着哪台。
        let afterRestart = await world.controller().snapshot
        XCTAssertTrue(afterRestart.receivers.rows.isEmpty)
        XCTAssertEqual(afterRestart.lastReceiver, remembered)

        await controller.stopCasting()
        let deleted = await controller.deleteCar(
            receiverKey: ReceiverInterfaceSize.key(
                sinkID: remembered.sinkID, identity: remembered.identity))
        XCTAssertTrue(deleted)
        let forgotten = await controller.snapshot.lastReceiver
        XCTAssertNil(forgotten)
    }

    // MARK: 内容源

    func testSourceSelectionAppliesToTheNextCastAndPersists() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        let initial = await controller.snapshot
        XCTAssertEqual(initial.sources, [TestScreenSource.sourceID, SourceID("recording")])
        XCTAssertEqual(initial.selectedSource, TestScreenSource.sourceID, "默认用第一个")

        await controller.selectSource(SourceID("不存在的源"))
        let unchanged = await controller.snapshot
        XCTAssertEqual(unchanged.selectedSource, TestScreenSource.sourceID, "不认识的源忽略")
        XCTAssertNil(unchanged.settings.preferredSource, "也不写进设置")

        await controller.selectSource(SourceID("recording"))
        let selected = await controller.snapshot.selectedSource
        XCTAssertEqual(selected, SourceID("recording"))
        let restarted = await world.controller().snapshot.selectedSource
        XCTAssertEqual(restarted, SourceID("recording"), "选择记在设置里")

        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("用选中的源出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(world.captures.count, 0, "没有去建第一个源")
    }

    func testSelectionFallsBackWhenTheSavedSourceIsGone() async throws {
        let world = World()
        SettingsStore(store: world.store).save(CastSettings(preferredSource: "carplay.loopback"))
        let snapshot = await world.controller().snapshot
        XCTAssertEqual(snapshot.selectedSource, TestScreenSource.sourceID, "存着的源这次不可用，退回第一个")
        XCTAssertEqual(snapshot.settings.preferredSource, "carplay.loopback", "用户的选择不被改写")
    }

    // MARK: 手动填地址

    /// 发现不可用时的退路：直接填车机的地址。
    func testManualAddressCastsWithoutDiscovery() async throws {
        let world = World()
        let car = world.startCar(at: "10.0.2.2")
        let controller = world.controller()

        try await controller.cast(toHost: " 10.0.2.2 ", port: 10930, via: world.sink.id)
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        let session = try unwrap(await controller.snapshot.session)
        XCTAssertEqual(session.peer.id, "10.0.2.2:10930", "首尾空白去掉")
        try await world.emitFrame(0)
        try await waitUntil("车机上屏") { await car.recorder.videoCount() == 1 }

        let lastReceiver = await controller.snapshot.lastReceiver
        XCTAssertNil(lastReceiver, "手填的地址没有稳定身份，不记")
    }

    func testManualAddressIsValidatedBeforeAnythingHappens() async throws {
        let world = World()
        let controller = world.controller()
        let sink = world.sink.id
        let badHosts = [
            "", "   ", "192.168.43 .1", "http://192.168.43.1", "192.168.43.1/path", "user@host",
            "192.168.43.1:10930", "car.local:10930", ":10930", "192.168.43.1:",
            "[fe80::1]", "[::1]", "[fe80::1]:10930", "fe80::1%", "fe80::1%en0:10930",
        ]
        for host in badHosts {
            do {
                try await controller.cast(toHost: host, port: 10930, via: sink)
                XCTFail("主机「\(host)」应被拒绝")
            } catch let error as ManualReceiverError {
                XCTAssertEqual(error, .invalidHost, host)
            }
        }
        for port in [0, -1, 65_536, 1_000_000] {
            do {
                try await controller.cast(toHost: "192.168.43.1", port: port, via: sink)
                XCTFail("端口 \(port) 应被拒绝")
            } catch let error as ManualReceiverError {
                XCTAssertEqual(error, .invalidPort)
            }
        }
        do {
            try await controller.cast(toHost: "192.168.43.1", port: 10930, via: SinkID("没有这种协议"))
            XCTFail("不存在的协议应被拒绝")
        } catch let error as ManualReceiverError {
            XCTAssertEqual(error, .unknownProtocol)
        }
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session, "不合法的输入不开始投屏")
        XCTAssertEqual(world.captures.count, 0)
    }

    func testManualIPv6AddressIsBracketed() async throws {
        let world = World()
        let controller = world.controller()
        for (input, expected) in [
            ("fe80::1%en0", "[fe80::1%en0]:7000"),
            ("::1", "[::1]:7000"),
            ("::ffff:192.168.43.1", "[::ffff:192.168.43.1]:7000"),
        ] {
            try await controller.cast(toHost: input, port: 7000, via: world.sink.id)
            let peer = await controller.snapshot.session?.peer
            XCTAssertEqual(peer?.id, expected, input)
            await controller.stopCasting()
        }
    }

    // MARK: 本机地址

    func testSnapshotCarriesTheLocalAddresses() async throws {
        let world = World()
        let hotspot = LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
        let wifi = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
        let addresses = VirtualLocalAddresses([wifi])
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store,
                localAddresses: addresses))
        let initial = await controller.snapshot.localAddresses
        XCTAssertEqual(initial, [wifi], "一开始就有")

        // 开了个人热点：多出一块网卡。调刷新之前快照不变，调了才更新。
        addresses.set([wifi, hotspot])
        let stale = await controller.snapshot.localAddresses
        XCTAssertEqual(stale, [wifi])
        await controller.refreshLocalAddresses()
        let refreshed = await controller.snapshot.localAddresses
        XCTAssertEqual(refreshed, [hotspot, wifi], "按网卡名排")

        // 重新开始发现时也会读一次。
        addresses.set([hotspot])
        await controller.startDiscovery()
        let afterDiscovery = await controller.snapshot.localAddresses
        XCTAssertEqual(afterDiscovery, [hotspot])
    }

    /// 先开着 App、后连上车机热点，车机这才出现：车机出现的那一下本机地址也跟着重读了——界面照快照里的地址判
    /// 「这一次走不走 Wi‑Fi」，还是连上热点之前的旧地址的话，新车机该先填 Wi‑Fi 的就拦不住。
    func testTheLocalAddressesAreReadAgainWhenAReceiverAppears() async throws {
        let world = World()
        let wifi = LocalAddress(interfaceName: "en0", address: "192.168.43.230", prefixLength: 24)
        let addresses = VirtualLocalAddresses([])
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store,
                localAddresses: addresses))
        await controller.startDiscovery()
        let before = await controller.snapshot.localAddresses
        XCTAssertEqual(before, [], "开始找的时候手机还没连上热点")

        addresses.set([wifi])
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let after = await controller.snapshot.localAddresses
        XCTAssertEqual(after, [wifi], "车机出现的那一下，本机地址也是新的")
    }

    func testWithoutAnAddressProviderTheListIsEmpty() async throws {
        let world = World()
        let controller = world.controller()
        await controller.refreshLocalAddresses()
        let addresses = await controller.snapshot.localAddresses
        XCTAssertEqual(addresses, [])
    }

    // MARK: 前台与后台

    /// 退到后台、又没有在 App 里投着：停止找接收端（接收端的持续发现只在有人订阅时干活）；回到前台重新开始。
    func testDiscoveryStopsInTheBackgroundAndRestartsInTheForeground() async throws {
        let world = World()
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("浏览已开始，车机在列表里") {
            let listed = await controller.snapshot.receivers.rows.count == 1
            return listed && world.directory.activeBrowseCount == 1
        }

        await controller.applicationDidEnterBackground()
        try await waitUntil("退到后台：浏览停了") { world.directory.activeBrowseCount == 0 }
        let rows = await controller.snapshot.receivers.rows
        XCTAssertEqual(rows.count, 1, "已经列出的留在表里")

        await controller.applicationWillEnterForeground()
        try await waitUntil("回到前台：浏览重新开始，车机重新列出") {
            let listed = await controller.snapshot.receivers.rows.count == 1
            return listed && world.directory.activeBrowseCount == 1
        }
    }

    /// App 里正投着的时候退到后台：不停——重连要靠发现找车机的新地址。这一次投完才停。
    func testDiscoveryKeepsRunningInTheBackgroundWhileCastingInApp() async throws {
        let world = World()
        world.startCar(at: "192.168.43.77")
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        try await world.emitFrame(0)

        await controller.applicationDidEnterBackground()
        XCTAssertEqual(world.directory.activeBrowseCount, 1, "正投着：浏览还开着")

        // 在后台时车机换了地址：重连照样跟得过去。（列表跟着换成新地址，就是浏览还开着的凭据——
        // 要是进后台那一下把浏览停了，这一步等不到。）
        let movedCar = world.startCar(at: "192.168.43.91")
        world.announceCar(at: "192.168.43.91")
        try await waitUntil("列表里换成新地址") {
            await controller.snapshot.receivers.rows.map(\.peer.id) == ["192.168.43.91:10930"]
        }
        await world.dropTheSessionAndPassTheBackoff()
        try await waitUntil("在新地址接上") {
            let snapshot = await controller.snapshot
            return snapshot.session?.peer.id == "192.168.43.91:10930" && isStreaming(snapshot)
        }
        try await waitUntil("新地址的车机拿到画面") { await movedCar.recorder.videoCount() >= 1 }

        // 这一次投完（用户在通知里停了，或者自己结束）：还在后台，浏览随之停掉。
        await controller.stopCasting()
        try await waitUntil("投完之后浏览停了") { world.directory.activeBrowseCount == 0 }
    }

    /// 在后台时投屏自己结束（不是用户停的）：同样随之停止找接收端。
    func testDiscoveryStopsWhenAnInAppCastEndsByItselfInTheBackground() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        await controller.applicationDidEnterBackground()
        XCTAssertEqual(world.directory.activeBrowseCount, 1)

        world.captures.latestCapture?.finish()
        try await waitUntil("投屏结束") { await controller.snapshot.session == nil }
        try await waitUntil("浏览停了") { world.directory.activeBrowseCount == 0 }
    }

    /// 在前台时投屏结束不影响发现。
    func testEndingACastInTheForegroundLeavesDiscoveryRunning() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        await controller.applicationDidEnterBackground()
        await controller.applicationWillEnterForeground()
        try await waitUntil("回到前台后车机重新列出") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.stopCasting()
        XCTAssertEqual(world.directory.activeBrowseCount, 1)
        // 浏览真的还开着：车机的广播有更新，列表跟着变。
        world.directory.publish(
            ServiceInstance(
                id: carServiceID, addresses: ["192.168.43.77"], port: 49850,
                txt: ["ec_name": "宽屏车机（已改名）", "port": "10930", "huid": "HU-0001"]))
        try await waitUntil("列表更新了名字") {
            await controller.snapshot.receivers.rows.first?.peer.name == "宽屏车机（已改名）"
        }
    }

    // MARK: 状态推送

    func testSnapshotsStreamDeliversTheLatestState() async throws {
        let world = World()
        let controller = world.controller()
        let snapshots = controller.snapshots
        await controller.startDiscovery()
        world.announceCar()
        let seen = try await withTimeout("订阅者收到带车机的状态") { () -> CastSnapshot? in
            for await snapshot in snapshots where snapshot.receivers.rows.count == 1 { return snapshot }
            return nil
        }
        XCTAssertEqual(seen?.receivers.rows.first?.peer.name, "宽屏车机")
    }
}
