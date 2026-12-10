import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 接收端要的画面格式变了，编排器让内容源按新格式重来。
///
/// 背景（真接收端实测）：车机换了一档布局之后重连，协商出的尺寸和上一条会话不一样；以前编排器只向源
/// 要一个关键帧，源照旧按旧尺寸出，车机每一帧都报尺寸不符，全程黑屏。
///
/// 前一半用真的亿连宿对虚拟车机（开着首帧尺寸校验，记着视频这一路按先后发生的事）；
/// 后一半用一条照脚本走的会话，把编排器自己的判断单独摆出来。
final class SessionCoordinatorFormatTests: XCTestCase {
    /// 逐帧可控、记着自己该按什么尺寸出的源。
    private final class SizedSource: ProjectionSource, @unchecked Sendable {
        let id = SourceID("manual.sized")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 4096, maxHeight: 4096, maxFPS: 60, providesAudio: true)
        private let lock = NSLock()
        private var continuation: AsyncStream<MediaFrame>.Continuation?
        private var current: NegotiatedFormat?
        private var asked: [NegotiatedFormat] = []
        private var keyframeRequests = 0
        private var stops = 0
        private let canReformat: Bool
        /// 给了它，换格式要等它发出（或所在任务被取消）才返回。
        private let reformatGate: OneShotSignal?
        /// 给了它，换格式要等它放行才返回——取消也不管用（一个不响应取消的源）。
        private let stubbornGate: Latch?
        /// 给了它，启动要等它放行才返回。
        private let startGate: Latch?
        private var reformatting = 0
        private var mostReformattingAtOnce = 0
        private var startsBegun = 0

        init(
            canReformat: Bool = true, reformatGate: OneShotSignal? = nil, stubbornGate: Latch? = nil,
            startGate: Latch? = nil
        ) {
            self.canReformat = canReformat
            self.reformatGate = reformatGate
            self.stubbornGate = stubbornGate
            self.startGate = startGate
        }

        /// 编排器已经来启动过它（可能还卡在 `startGate` 上没返回）。
        var startBegun: Bool { lock.withLock { startsBegun > 0 } }

        /// 同一时刻最多有几次换格式在源里面。
        var peakConcurrentReformats: Int { lock.withLock { mostReformattingAtOnce } }

        var isStarted: Bool { lock.withLock { continuation != nil } }
        var reformats: [String] { lock.withLock { asked.map(Self.describe) } }
        var keyframeRequestCount: Int { lock.withLock { keyframeRequests } }
        var stopCount: Int { lock.withLock { stops } }
        var producing: String { lock.withLock { current.map(Self.describe) ?? "-" } }

        static func describe(_ format: NegotiatedFormat) -> String {
            "\(format.width)×\(format.height)@\(format.fps)" + (format.hasAudio ? "" : "（无声）")
        }

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            lock.withLock { startsBegun += 1 }
            if let startGate { await startGate.wait() }
            return AsyncStream { made in
                lock.withLock {
                    continuation = made
                    current = prefer
                }
            }
        }

        func reformat(to format: NegotiatedFormat) async -> Bool {
            lock.withLock {
                asked.append(format)
                reformatting += 1
                mostReformattingAtOnce = max(mostReformattingAtOnce, reformatting)
            }
            defer { lock.withLock { reformatting -= 1 } }
            if let stubbornGate { await stubbornGate.wait() }
            if let reformatGate, await !reformatGate.wait() { return false }
            guard canReformat else { return false }
            lock.withLock { current = format }
            // 约定：换过去之后交出的第一帧是新格式的关键帧。
            emitKeyframe()
            return true
        }

        /// 一个带参数集的关键帧，尺寸是源此刻该出的尺寸。
        func emitKeyframe() {
            let (made, format) = lock.withLock { (continuation, current) }
            guard let format else { return }
            let frame = VideoFrame(
                codec: .h264,
                annexB: SyntheticH264.keyframe(displayWidth: format.width, displayHeight: format.height),
                ptsNanos: 0, keyframe: true)
            made?.yield(.video(frame))
        }

        /// 一个不带参数集的增量帧。
        func emitDelta() {
            let frame = VideoFrame(
                codec: .h264, annexB: Data([0, 0, 0, 1, 0x41, 0x9A, 0x01]), ptsNanos: 0, keyframe: false)
            _ = lock.withLock { continuation }?.yield(.video(frame))
        }

        func inject(_ event: InputEvent) async {
            if case .keyframeRequest = event { lock.withLock { keyframeRequests += 1 } }
        }

        func stop() async { lock.withLock { stops += 1 } }
    }

    /// 一道闸：`open()` 之前来等的都停着，取消也不放行。
    private final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let pass = lock.withLock { () -> Bool in
                    if opened { return true }
                    waiters.append(continuation)
                    return false
                }
                if pass { continuation.resume() }
            }
        }

        func open() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                opened = true
                defer { waiters = [] }
                return waiters
            }
            waiting.forEach { $0.resume() }
        }
    }

    /// 编排器报上来的东西。
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var streaming = 0
        private var interrupted = 0
        private var connected: [String] = []
        private var changed: [String] = []

        func note(_ event: SessionEvent) {
            lock.withLock {
                switch event {
                case .streaming: streaming += 1
                case .interrupted: interrupted += 1
                case .connected(let format): connected.append(SizedSource.describe(format))
                default: break
                }
            }
        }

        func note(_ format: NegotiatedFormat) {
            lock.withLock { changed.append(SizedSource.describe(format)) }
        }

        var streamingCount: Int { lock.withLock { streaming } }
        var interruptedCount: Int { lock.withLock { interrupted } }
        var connectedFormats: [String] { lock.withLock { connected } }
        var formatChanges: [String] { lock.withLock { changed } }
    }

    /// 一次投屏的结局。
    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Void, any Error>?

        func set(_ result: Result<Void, any Error>) { lock.withLock { self.result = result } }
        var value: Result<Void, any Error>? { lock.withLock { result } }
    }

    private func assertNegotiationFailed(
        _ result: Result<Void, any Error>, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case .failure(let error) = result else {
            return XCTFail("投屏应当以「协商失败」结束，实际正常返回", file: file, line: line)
        }
        guard case ProtocolError.negotiationFailed(let why) = error else {
            return XCTFail("投屏应当以「协商失败」结束，实际：\(error)", file: file, line: line)
        }
        XCTAssertTrue(why.contains("1904x672") && why.contains("1280x720"), "原因里写着新旧尺寸：\(why)")
    }

    // MARK: - 真的亿连宿对虚拟车机

    private struct CarRig {
        let clock = VirtualClock()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        // 判活看门狗关掉：它也挂在这个时钟上，开着的话 `pendingCount` 里会多一个与本题无关的定时器。
        // 再次邀请前的冷却同理（这个时钟只在用例推的时候走）。
        // 两条会话之间靠「钟上只挂着退避那一个定时器」来认，所以收尾时连接当场关，不留着晚点关（那要挂一个）。
        let sink = EasyConnReverseSink(livenessTimeout: nil, inviteCooldown: nil, lateCloseLimit: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))
        let source: SizedSource
        let coordinator = SessionCoordinator()
        let log = Log()

        /// 车机要宽屏车机的半屏 1908×672（应答 1904×672），一直拉帧，开着首帧尺寸校验。
        ///
        /// - Parameter busyUntilSessionEnds: 开后车机照真车的规矩处理邀请：上一条会话的连接没断干净
        ///   （断了之后还要再过 100 毫秒）就不执行新的邀请。用来确认手机这头把会话拆掉了。
        init(source: SizedSource = SizedSource(), busyUntilSessionEnds: Bool = false) {
            self.source = source
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                reconnectable: true,
                disconnectSettleTime: busyUntilSessionEnds ? .milliseconds(100) : nil)
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric())
            car.start(env: env)
        }

        /// 等条件成立；这期间要过的钟——重连前的退避（编排器默认的 200 毫秒）、邀请没被执行时隔一会儿重发的
        /// 那一只（车机在上一条会话收尾的 100 毫秒里只应答、不执行）——挂上一只、正好拨过一只，条件成立就停。
        /// - Parameter mark: 起头的那一步（让会话掉线、再投一次）之前钟上的记号。
        func passingTimers(
            since mark: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line,
            until condition: @escaping @Sendable () async -> Bool
        ) async {
            let retry = EasyConnReverseSink.defaultInviteRetryInterval ?? .milliseconds(500)
            let outcome = await clock.passing(
                [.milliseconds(200), retry], since: mark, upTo: 6, withinSeconds: 10, until: condition)
            XCTAssertTrue(outcome.reached, "\(what)（拨过 \(outcome.passed)）", file: file, line: line)
        }

        func cast() -> Task<Void, any Error> {
            let (coordinator, source, sink, peer, env, log) = (coordinator, source, sink, peer, env, log)
            return Task {
                try await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env,
                    onEvent: { log.note($0) }, onFormatChange: { log.note($0) })
            }
        }

        func streaming(_ count: Int, _ what: String) async throws {
            let (log, source) = (log, source)
            try await waitUntil(what, timeoutSeconds: 10) { log.streamingCount == count && source.isStarted }
        }

        /// 等车机的视频时间线走到这么多条，返回当时的全部。
        func timeline(_ count: Int, _ what: String) async throws -> [String] {
            let car = self.car
            try await waitUntil(what, timeoutSeconds: 10) { await car.mirror.videoTimeline.count >= count }
            return await car.mirror.videoTimeline
        }

        /// 车机那头把会话断掉，等编排器进入重连前的退避。
        func dropAndWaitForBackoff() async throws {
            let before = log.interruptedCount
            await car.dropSession()
            let (log, clock) = (log, clock)
            try await waitUntil("编排器发现掉线，开始退避", timeoutSeconds: 10) {
                log.interruptedCount == before + 1 && clock.pendingCount == 1
            }
        }

        func result(of casting: Task<Void, any Error>, _ what: String) async throws -> Result<Void, any Error>
        {
            try await withTimeout(what, seconds: 10) { await casting.result }
        }

        func stop(_ casting: Task<Void, any Error>) async throws {
            casting.cancel()
            _ = try await result(of: casting, "停止投屏")
        }
    }

    /// 车机换了一档布局之后重连：编排器让源按新尺寸重来，新会话的第一帧就是新尺寸的关键帧，
    /// 过得了车机的首帧校验。掉线期间源按旧尺寸出的那一帧不会带进新会话。
    func testReconnectingAtAnotherSizeReformatsTheSourceAndThePictureComesBack() async throws {
        let rig = CarRig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitKeyframe()
        _ = try await rig.timeline(2, "第一条会话的关键帧到了车机")

        rig.car.setRequestedSize(width: 1280, height: 720)
        try await rig.dropAndWaitForBackoff()
        // 掉线期间源还在出：这一帧是旧尺寸的，被取在手里等下一条会话。
        rig.source.emitDelta()
        rig.clock.advance(by: .milliseconds(200))
        try await rig.streaming(2, "自动重连上，重新出帧")

        XCTAssertEqual(rig.source.reformats, ["1280×720@60"], "源被要求按新会话协商出的格式重来")
        XCTAssertEqual(rig.log.connectedFormats, ["1904×672@60", "1280×720@60"])
        rig.source.emitDelta()
        let timeline = try await rig.timeline(5, "新尺寸的两帧到了车机")
        XCTAssertEqual(
            timeline, ["应答 1904×672", "关键帧 1904×672", "应答 1280×720", "关键帧 1280×720", "帧"],
            "新会话里车机收到的第一帧就是新尺寸的关键帧")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "车机的首帧校验一帧都没拒")
        XCTAssertEqual(rig.source.keyframeRequestCount, 0, "源换格式时已经出了关键帧，不用再要一个")
        XCTAssertEqual(rig.log.formatChanges, [], "重连后格式不一样由「已连上」带着，不另报")
        try await rig.stop(casting)
    }

    /// 对照：重连后协商出的格式没变，不动源的格式，只要一个关键帧。
    func testReconnectingAtTheSameSizeOnlyAsksForAKeyframe() async throws {
        let rig = CarRig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitKeyframe()
        _ = try await rig.timeline(2, "第一条会话的关键帧到了车机")

        try await rig.dropAndWaitForBackoff()
        rig.clock.advance(by: .milliseconds(200))
        try await rig.streaming(2, "自动重连上，重新出帧")
        let source = rig.source
        try await waitUntil("向源要了关键帧", timeoutSeconds: 10) { source.keyframeRequestCount == 1 }
        XCTAssertEqual(rig.source.reformats, [])
        try await rig.stop(casting)
    }

    /// 源中途换不了格式，而重连后车机要的尺寸变了：这次投屏以「协商失败」结束，原因里写着新旧尺寸；
    /// 新建的那条会话拆掉，源停掉，一帧旧尺寸的画面都没有发给车机。停了再投（源从头按新尺寸启动）就好了
    /// ——车机肯执行这次邀请，说明刚才那条会话在手机这头确实拆了。
    /// 改之前：投屏照常「进行中」，车机全程黑屏。
    func testASourceThatCannotReformatEndsTheCastWhenTheSizeChangesAcrossAReconnect() async throws {
        let rig = CarRig(source: SizedSource(canReformat: false), busyUntilSessionEnds: true)
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitKeyframe()
        _ = try await rig.timeline(2, "第一条会话的关键帧到了车机")

        rig.car.setRequestedSize(width: 1280, height: 720)
        let dropped = rig.clock.scheduledCount
        await rig.car.dropSession()
        let outcome = Outcome()
        Task { outcome.set(await casting.result) }
        await rig.passingTimers(since: dropped, "重连上之后投屏结束") { outcome.value != nil }
        assertNegotiationFailed(try XCTUnwrap(outcome.value))

        XCTAssertEqual(rig.source.reformats, ["1280×720@60"])
        XCTAssertEqual(rig.source.stopCount, 1)
        XCTAssertEqual(rig.log.streamingCount, 1, "新会话没有开始出帧")
        var timeline = await rig.car.mirror.videoTimeline
        XCTAssertEqual(timeline, ["应答 1904×672", "关键帧 1904×672", "应答 1280×720"])

        let recast = rig.clock.scheduledCount
        let again = rig.cast()
        let log = rig.log
        await rig.passingTimers(since: recast, "停了再投，连上了") { log.streamingCount == 2 }
        rig.source.emitKeyframe()
        timeline = try await rig.timeline(5, "新尺寸的关键帧到了车机")
        XCTAssertEqual(Array(timeline.suffix(2)), ["应答 1280×720", "关键帧 1280×720"])
        XCTAssertEqual(rig.source.reformats, ["1280×720@60"], "从头启动的源不用换格式")
        try await rig.stop(again)
    }

    /// 车机在会话中途改尺寸：不重连，源按新尺寸重来，新格式往上报一次；车机收到的下一帧就是
    /// 新尺寸的关键帧。
    func testAMidSessionResizeReformatsTheSourceWithoutReconnecting() async throws {
        let rig = CarRig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitKeyframe()
        _ = try await rig.timeline(2, "旧尺寸的关键帧到了车机")

        let car = rig.car
        let replied = try await withTimeout("手机应答第二次视频配置", seconds: 10) {
            await car.reconfigure(width: 1280, height: 720)
        }
        XCTAssertTrue(try XCTUnwrap(replied) == (1280, 720))
        let timeline = try await rig.timeline(4, "新尺寸的关键帧到了车机")
        // 应答走控制口、画面走视频口，车机这头谁先记下来说不准：分开核对。
        XCTAssertEqual(timeline.filter { $0.hasPrefix("应答") }, ["应答 1904×672", "应答 1280×720"])
        XCTAssertEqual(
            timeline.filter { !$0.hasPrefix("应答") }, ["关键帧 1904×672", "关键帧 1280×720"],
            "旧尺寸的关键帧之后，车机收到的下一帧就是新尺寸的关键帧")
        try await waitUntil("车机的布局换到了新尺寸", timeoutSeconds: 10) {
            await car.mirror.viewSize.map { $0 == (1280, 720) } ?? false
        }
        XCTAssertEqual(rig.source.reformats, ["1280×720@60"])
        let log = rig.log
        try await waitUntil("新格式报了上来", timeoutSeconds: 10) { log.formatChanges == ["1280×720@60"] }
        XCTAssertEqual(rig.log.interruptedCount, 0, "没有重连")
        XCTAssertEqual(rig.log.streamingCount, 1)
        XCTAssertEqual(rig.source.keyframeRequestCount, 0)
        try await rig.stop(casting)
    }

    /// 源中途换不了格式，而车机在会话中途改了尺寸：这次投屏以「协商失败」结束，不去重连
    /// （重连回来还是这个尺寸）；会话拆掉，源停掉。
    func testASourceThatCannotReformatEndsTheCastOnAMidSessionResize() async throws {
        let rig = CarRig(source: SizedSource(canReformat: false))
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitKeyframe()
        _ = try await rig.timeline(2, "旧尺寸的关键帧到了车机")

        let car = rig.car
        _ = try await withTimeout("手机应答第二次视频配置", seconds: 10) {
            await car.reconfigure(width: 1280, height: 720)
        }
        assertNegotiationFailed(try await rig.result(of: casting, "投屏结束"))
        XCTAssertEqual(rig.source.stopCount, 1)
        XCTAssertEqual(rig.log.interruptedCount, 0, "没有去重连")
        XCTAssertEqual(rig.log.formatChanges, [], "没成的变化不往上报")
        let invites = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1, "没有再邀请车机")
        try await waitUntil("车机那头看到连接被手机关了", timeoutSeconds: 10) { await car.mirror.c2pEnded }
    }

    // MARK: - 照脚本走的会话

    /// 一条照脚本走的会话：格式由用例改，发来的帧只计数。
    private final class ScriptedSession: SinkSession, @unchecked Sendable {
        private let formats: StateBroadcast<NegotiatedFormat>
        var inputEvents: AsyncStream<InputEvent> { AsyncStream { $0.finish() } }
        private let lock = NSLock()
        private var teardowns = 0
        private var received: [String] = []
        private let ended = OneShotSignal()

        init(_ format: NegotiatedFormat) {
            formats = StateBroadcast(initial: format)
        }

        var negotiated: NegotiatedFormat { formats.current ?? .hd1080p30 }
        var formatChanges: AsyncStream<NegotiatedFormat> { formats.subscribe() }
        var teardownCount: Int { lock.withLock { teardowns } }
        /// 发给这条会话的画面，按先后：「关键帧 宽×高」（参数集里写的尺寸）或「帧」。
        var frames: [String] { lock.withLock { received } }

        /// 接收端在会话中途改了它要的格式。
        func change(to format: NegotiatedFormat) { formats.send(format) }
        /// 对端没了。
        func drop() { ended.fire() }

        func send(_ frame: MediaFrame) async throws {
            guard case .video(let video) = frame else { return }
            let entry: String
            if video.keyframe, let size = EasyConnFirstFrameCheck.codedSize(firstFrame: video.annexB) {
                entry = "关键帧 \(size.width)×\(size.height)"
            } else {
                entry = "帧"
            }
            lock.withLock { received.append(entry) }
        }
        func closed() async { _ = await ended.wait() }
        func teardown() async {
            lock.withLock { teardowns += 1 }
            formats.finish()
            ended.fire()
        }
    }

    /// 每次连接依次交出事先备好的会话。
    private final class ScriptedSink: ProjectionSink, @unchecked Sendable {
        let id = SinkID("scripted")
        let capabilities = SinkCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, wantsAudio: true, sendsInput: false)
        private let lock = NSLock()
        private var sessions: [ScriptedSession]
        private var connects = 0

        init(_ sessions: [ScriptedSession]) { self.sessions = sessions }

        var connectCount: Int { lock.withLock { connects } }

        func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }
        func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
            try lock.withLock {
                connects += 1
                guard !sessions.isEmpty else { throw TransportError.refused }
                return sessions.removeFirst()
            }
        }
    }

    private static func format(_ width: Int, _ height: Int, fps: Int = 30, audio: Bool = true)
        -> NegotiatedFormat
    {
        NegotiatedFormat(width: width, height: height, fps: fps, videoCodec: .h264, hasAudio: audio)
    }

    private struct ScriptRig {
        let clock = VirtualClock()
        let coordinator = SessionCoordinator()
        let source: SizedSource
        let sink: ScriptedSink
        let log = Log()

        init(source: SizedSource, sessions: [ScriptedSession]) {
            self.source = source
            sink = ScriptedSink(sessions)
        }

        func cast() -> Task<Void, any Error> {
            let (coordinator, source, sink, log) = (coordinator, source, sink, log)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric())
            let peer = DiscoveredPeer(id: "scripted", name: "照脚本走的接收端", sinkID: sink.id)
            return Task {
                try await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env,
                    onEvent: { log.note($0) }, onFormatChange: { log.note($0) })
            }
        }

        func started() async throws {
            let source = self.source
            try await waitUntil("投屏开始", timeoutSeconds: 10) { source.isStarted }
        }

        /// 等到条件成立；等不到时把当时报上来的格式变化、源被要求换成的格式都打出来。
        func settle(
            _ what: String, file: StaticString = #filePath, line: UInt = #line,
            _ condition: @escaping @Sendable (_ changes: [String], _ reformats: [String]) -> Bool
        ) async throws {
            let (log, source) = (log, source)
            do {
                try await waitUntil(what, timeoutSeconds: 10, file: file, line: line) {
                    condition(log.formatChanges, source.reformats)
                }
            } catch {
                XCTFail(
                    "\(what)：等不到。报上来的格式变化 \(log.formatChanges)，源被要求换成 \(source.reformats)，"
                        + "源正在出 \(source.producing)", file: file, line: line)
                throw error
            }
        }

        /// 当前会话断掉，把重连前的退避推过去，等下一条会话开始出帧。
        func reconnect(after session: ScriptedSession, streaming total: Int) async throws {
            let before = log.interruptedCount
            session.drop()
            let (log, clock) = (log, clock)
            try await waitUntil("编排器发现掉线，开始退避", timeoutSeconds: 10) {
                log.interruptedCount == before + 1 && clock.pendingCount == 1
            }
            clock.advance(by: .milliseconds(200))
            try await waitUntil("自动重连上", timeoutSeconds: 10) { log.streamingCount == total }
        }

        func stop(_ casting: Task<Void, any Error>) async throws {
            casting.cancel()
            _ = try await withTimeout("停止投屏", seconds: 10) { await casting.result }
        }
    }

    /// 只是帧率、带不带声音变了，而源换不了格式：画面照样解得了，投屏继续；新格式照报，
    /// 同一个格式不问源第二遍。
    func testOnlyTheFrameRateChangingDoesNotEndACastWhoseSourceCannotReformat() async throws {
        let session = ScriptedSession(Self.format(1280, 720))
        let rig = ScriptRig(source: SizedSource(canReformat: false), sessions: [session])
        let casting = rig.cast()
        try await rig.started()

        session.change(to: Self.format(1280, 720, fps: 60))
        let (log, source) = (rig.log, rig.source)
        try await waitUntil("新帧率报了上来", timeoutSeconds: 10) { log.formatChanges == ["1280×720@60"] }
        session.change(to: Self.format(1280, 720, fps: 60))
        session.change(to: Self.format(1280, 720, fps: 60, audio: false))
        try await waitUntil("不带声音了也报了上来", timeoutSeconds: 10) {
            log.formatChanges == ["1280×720@60", "1280×720@60（无声）"]
        }
        XCTAssertEqual(source.reformats, ["1280×720@60", "1280×720@60（无声）"], "重复的那一次没有再问源")
        XCTAssertEqual(session.teardownCount, 0, "会话还在")
        XCTAssertEqual(source.stopCount, 0)
        try await rig.stop(casting)
    }

    /// 同上，变化出在重连之后：投屏继续，照常向源要一个关键帧。
    func testAFrameRateOnlyChangeAcrossAReconnectCarriesOn() async throws {
        let first = ScriptedSession(Self.format(1280, 720))
        let second = ScriptedSession(Self.format(1280, 720, fps: 60))
        let rig = ScriptRig(source: SizedSource(canReformat: false), sessions: [first, second])
        let casting = rig.cast()
        try await rig.started()

        try await rig.reconnect(after: first, streaming: 2)
        let source = rig.source
        try await waitUntil("向源要了关键帧", timeoutSeconds: 10) { source.keyframeRequestCount == 1 }
        XCTAssertEqual(source.reformats, ["1280×720@60"])
        XCTAssertEqual(rig.log.connectedFormats, ["1280×720@30", "1280×720@60"])
        XCTAssertEqual(second.teardownCount, 0)
        try await rig.stop(casting)
    }

    /// 接收端接连改两次：源最后停在后一个上，往上报的最后一个也是它。中间那个不保证交给源——
    /// 编排器每次办的是会话此刻要的格式，第一次去办时会话要的要是已经是后一个了，就只换一次
    /// （少开一次编码器）。两次都来得及分开办的话，次序不会颠倒。
    func testChangesInARowEndOnTheLastOne() async throws {
        let session = ScriptedSession(Self.format(1904, 672))
        let rig = ScriptRig(source: SizedSource(), sessions: [session])
        let casting = rig.cast()
        try await rig.started()

        session.change(to: Self.format(1280, 720))
        session.change(to: Self.format(1600, 720))
        try await rig.settle("停在最后一个格式上") { changes, _ in changes.last == "1600×720@30" }
        let source = rig.source
        XCTAssertEqual(source.producing, "1600×720@30")
        XCTAssertTrue(
            [["1600×720@30"], ["1280×720@30", "1600×720@30"]].contains(source.reformats),
            "源被要求换成 \(source.reformats)")
        XCTAssertEqual(rig.log.formatChanges, source.reformats, "换一次报一次")
        // 之后不再有动静：同一个格式不换第二遍。
        session.change(to: Self.format(1600, 720))
        session.change(to: Self.format(1280, 720))
        try await rig.settle("又改了一次") { changes, _ in changes.last == "1280×720@30" }
        XCTAssertEqual(source.reformats.filter { $0 == "1600×720@30" }.count, 1)
        try await rig.stop(casting)
    }

    /// 两次改动一先一后、各自办完：次序照旧。
    func testChangesOneAfterAnotherReachTheSourceInOrder() async throws {
        let session = ScriptedSession(Self.format(1904, 672))
        let rig = ScriptRig(source: SizedSource(), sessions: [session])
        let casting = rig.cast()
        try await rig.started()

        session.change(to: Self.format(1280, 720))
        try await rig.settle("第一次改动办完") { changes, _ in changes == ["1280×720@30"] }
        session.change(to: Self.format(1600, 720))
        try await rig.settle("第二次改动办完") { changes, _ in changes == ["1280×720@30", "1600×720@30"] }
        XCTAssertEqual(rig.source.reformats, ["1280×720@30", "1600×720@30"])
        try await rig.stop(casting)
    }

    /// 接收端在「会话建好」到「编排器开始盯着它的格式」之间就改了格式（这里用一个启动得慢的源把这段
    /// 时间撑开：源是按改之前的格式启动的）。编排器一开始盯就发现会话要的和源在出的不一样，照样让源换。
    /// 要是把开始盯时拿到的那个值当成起点跳过去，源会一直按旧格式出，宿一直拦，画面回不来。
    func testAChangeMadeBeforeTheCoordinatorStartsWatchingIsStillFollowed() async throws {
        let session = ScriptedSession(Self.format(1904, 672))
        let gate = Latch()
        let source = SizedSource(startGate: gate)
        let rig = ScriptRig(source: source, sessions: [session])
        let casting = rig.cast()
        try await waitUntil("编排器去启动源了", timeoutSeconds: 10) { source.startBegun }

        session.change(to: Self.format(1280, 720))
        gate.open()
        try await rig.settle("源换成了新格式") { _, reformats in reformats == ["1280×720@30"] }
        // 「被要求换」和「换好了、按新格式在出」是先后两步：等后一步，不在前一步上就去看。
        try await waitUntil("源按新格式在出了", timeoutSeconds: 10) { source.producing == "1280×720@30" }
        try await rig.settle("新格式报了上来") { changes, _ in changes == ["1280×720@30"] }
        try await rig.stop(casting)
    }

    /// 源换格式换到一半（迟迟不返回）时喊停：停得下来，不等它换完；也不把这当成「协商失败」。
    func testStoppingWhileTheSourceIsStillReformattingDoesNotWait() async throws {
        let session = ScriptedSession(Self.format(1904, 672))
        let source = SizedSource(reformatGate: OneShotSignal())
        let rig = ScriptRig(source: source, sessions: [session])
        let casting = rig.cast()
        try await rig.started()

        session.change(to: Self.format(1280, 720))
        try await waitUntil("源开始换格式，卡着", timeoutSeconds: 10) { source.reformats == ["1280×720@30"] }
        casting.cancel()
        let result = try await withTimeout("停止投屏", seconds: 10) { await casting.result }
        if case .failure(let error) = result { XCTAssertTrue(error is CancellationError, "实际：\(error)") }
        XCTAssertEqual(session.teardownCount, 1)
        XCTAssertEqual(source.stopCount, 1)
        XCTAssertEqual(rig.log.formatChanges, [])
    }

    /// 源换格式换到一半时这条会话断了：不判「协商失败」，照常重连；新会话要的还是那个新格式，
    /// 再让源换一次，这回换成了。两次换格式一先一后，不交错。
    func testASessionLostWhileTheSourceIsReformattingReconnectsAndAsksAgain() async throws {
        let first = ScriptedSession(Self.format(1904, 672))
        let second = ScriptedSession(Self.format(1280, 720))
        let gate = OneShotSignal()
        let source = SizedSource(reformatGate: gate)
        let rig = ScriptRig(source: source, sessions: [first, second])
        let casting = rig.cast()
        try await rig.started()

        first.change(to: Self.format(1280, 720))
        try await waitUntil("源开始换格式，卡着", timeoutSeconds: 10) { source.reformats == ["1280×720@30"] }
        XCTAssertEqual(source.producing, "1904×672@30")
        // 之后的换格式不再卡。
        let before = rig.log.interruptedCount
        first.drop()
        let (log, clock) = (rig.log, rig.clock)
        try await waitUntil("编排器发现掉线，开始退避", timeoutSeconds: 10) {
            log.interruptedCount == before + 1 && clock.pendingCount == 1
        }
        gate.fire()
        clock.advance(by: .milliseconds(200))
        try await waitUntil("自动重连上", timeoutSeconds: 10) { log.streamingCount == 2 }
        XCTAssertEqual(source.reformats, ["1280×720@30", "1280×720@30"], "新会话建好之后又让源换了一次")
        XCTAssertEqual(source.producing, "1280×720@30")
        XCTAssertEqual(rig.sink.connectCount, 2)
        try await rig.stop(casting)
    }

    /// 源换格式换到一半时这条会话断了，而这条会话还有一个没办的格式通知排着（车机接连改了两次；订阅时先到的
    /// 「当前值」那一个还没取走时车机就改了，也是这样）：会话已经在收尾，排着的那个不再拿去问源。
    /// 问了也换不成——那个任务已经被取消了——可是对源来说是又一次换格式的请求。
    func testANotificationStillQueuedWhenTheSessionEndsDoesNotAskTheSourceAgain() async throws {
        let first = ScriptedSession(Self.format(1904, 672))
        let second = ScriptedSession(Self.format(1280, 720))
        let gate = OneShotSignal()
        let source = SizedSource(reformatGate: gate)
        let rig = ScriptRig(source: source, sessions: [first, second])
        let casting = rig.cast()
        try await rig.started()

        first.change(to: Self.format(1280, 720))
        try await waitUntil("源开始换格式，卡着", timeoutSeconds: 10) { source.reformats == ["1280×720@30"] }
        // 头一个通知正办到一半；再来一个，排在它后面。
        first.change(to: Self.format(1280, 720))
        let before = rig.log.interruptedCount
        first.drop()
        let (log, clock) = (rig.log, rig.clock)
        try await waitUntil("编排器发现掉线，开始退避", timeoutSeconds: 10) {
            log.interruptedCount == before + 1 && clock.pendingCount == 1
        }
        XCTAssertEqual(source.reformats, ["1280×720@30"], "会话收尾时排着的那个通知没有拿去问源")
        gate.fire()
        clock.advance(by: .milliseconds(200))
        try await waitUntil("自动重连上", timeoutSeconds: 10) { log.streamingCount == 2 }
        XCTAssertEqual(source.reformats, ["1280×720@30", "1280×720@30"], "新会话建好之后问了一次，一共两次")
        XCTAssertEqual(source.producing, "1280×720@30")
        try await rig.stop(casting)
    }

    /// 会话中途换成了新格式之后掉线，新会话协商出的就是这个格式：源已经在按它出了，不再换一遍，
    /// 照常只要一个关键帧。
    func testAfterAMidSessionChangeAReconnectAtThatFormatDoesNotReformatAgain() async throws {
        let first = ScriptedSession(Self.format(1904, 672))
        let second = ScriptedSession(Self.format(1280, 720))
        let rig = ScriptRig(source: SizedSource(), sessions: [first, second])
        let casting = rig.cast()
        try await rig.started()

        first.change(to: Self.format(1280, 720))
        let (log, source) = (rig.log, rig.source)
        try await waitUntil("新格式报了上来", timeoutSeconds: 10) { log.formatChanges == ["1280×720@30"] }
        try await rig.reconnect(after: first, streaming: 2)
        try await waitUntil("向源要了关键帧", timeoutSeconds: 10) { source.keyframeRequestCount == 1 }
        XCTAssertEqual(source.reformats, ["1280×720@30"], "只在会话中途换过那一次")
        try await rig.stop(casting)
    }

    /// 掉线期间源按旧格式出的那一帧被编排器取在手里；重连后格式变了，这一帧不发给新会话——
    /// 新会话收到的第一帧就是源换格式之后出的关键帧。（宿不一定认得出旧格式的增量帧，不能指望它拦。）
    func testAFrameHeldFromBeforeTheChangeIsNotSentToTheNewSession() async throws {
        let first = ScriptedSession(Self.format(1904, 672))
        let second = ScriptedSession(Self.format(1280, 720))
        let rig = ScriptRig(source: SizedSource(), sessions: [first, second])
        let casting = rig.cast()
        try await rig.started()
        rig.source.emitKeyframe()
        try await waitUntil("第一条会话收到关键帧", timeoutSeconds: 10) { first.frames == ["关键帧 1904×672"] }

        let before = rig.log.interruptedCount
        first.drop()
        let (log, clock) = (rig.log, rig.clock)
        try await waitUntil("编排器发现掉线，开始退避", timeoutSeconds: 10) {
            log.interruptedCount == before + 1 && clock.pendingCount == 1
        }
        rig.source.emitDelta()
        clock.advance(by: .milliseconds(200))
        try await waitUntil("自动重连上", timeoutSeconds: 10) { log.streamingCount == 2 }
        rig.source.emitDelta()
        try await waitUntil("新会话收到两帧", timeoutSeconds: 10) { second.frames.count >= 2 }
        XCTAssertEqual(second.frames, ["关键帧 1280×720", "帧"])
        XCTAssertEqual(first.frames, ["关键帧 1904×672"])
        try await rig.stop(casting)
    }

    /// 源换格式迟迟不返回、取消也不管用，这时会话断了：编排器等它返回了才去建下一条会话、再让它换。
    /// 两次换格式不会同时在源里面。
    func testTheNextReformatWaitsForTheOneStillInFlight() async throws {
        let first = ScriptedSession(Self.format(1904, 672))
        let second = ScriptedSession(Self.format(1600, 720))
        let latch = Latch()
        let source = SizedSource(stubbornGate: latch)
        let rig = ScriptRig(source: source, sessions: [first, second])
        let casting = rig.cast()
        try await rig.started()

        first.change(to: Self.format(1280, 720))
        try await waitUntil("源开始换格式，卡着", timeoutSeconds: 10) { source.reformats == ["1280×720@30"] }
        first.drop()
        try await waitUntil("第一条会话拆掉了", timeoutSeconds: 10) { first.teardownCount == 1 }
        // 这种「不会发生」只能等一小段真实时间来看：拆会话不等源，但下一步（报中断、退避、重连）要等。
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(rig.log.interruptedCount, 0, "源的换格式还没返回，编排器不往下走")
        XCTAssertEqual(rig.sink.connectCount, 1)

        latch.open()
        let (log, clock) = (rig.log, rig.clock)
        try await waitUntil("编排器报中断，开始退避", timeoutSeconds: 10) {
            log.interruptedCount == 1 && clock.pendingCount == 1
        }
        clock.advance(by: .milliseconds(200))
        try await waitUntil("自动重连上", timeoutSeconds: 10) { log.streamingCount == 2 }
        XCTAssertEqual(source.reformats, ["1280×720@30", "1600×720@30"])
        XCTAssertEqual(source.peakConcurrentReformats, 1)
        XCTAssertEqual(source.producing, "1600×720@30")
        try await rig.stop(casting)
    }
}
