import BrowserReceiver
import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import VideoFraming
import XCTest

@testable import Simulation

/// 自建浏览器接收端 Sink（不经亿连、直接用车机浏览器拉流）端到端：
/// 源帧 → 规范化 → 多观众广播 → 虚拟车机浏览器按 Receiver 协议收到；浏览器触控 → 会话输入回注。
///
/// 虚拟浏览器不解码，所以这里验证的是「下发的字节对不对、时机对不对」；
/// 「真浏览器能不能解」由 `Tools/browser-e2e` 用真 Chrome 验证。
final class BrowserReceiverSinkTests: XCTestCase {
    private actor InputCollector {
        private(set) var events: [InputEvent] = []
        func add(_ event: InputEvent) { events.append(event) }
        func touchCount() -> Int {
            events.filter { if case .touch = $0 { return true } else { return false } }.count
        }
        func keyframeRequests() -> Int { events.filter { $0 == .keyframeRequest }.count }
    }

    // x264 真实参数集（64x48 Baseline）；切片取真实 NAL 头 + 占位负载。
    private let sps = Data([
        0x67, 0x42, 0xC0, 0x0A, 0xD9, 0x04, 0x7B, 0x01, 0x10, 0x00, 0x00, 0x03, 0x00, 0x10, 0x00, 0x00,
        0x03, 0x03, 0xC0, 0xF1, 0x22, 0x64, 0x80,
    ])
    private let pps = Data([0x68, 0xCB, 0x83, 0xCB, 0x20])
    private let idr = Data([0x65, 0x88, 0x84, 0x21, 0xA0])
    private let delta = Data([0x41, 0x9A, 0x38, 0x11])

    private func annexB(_ units: [Data]) -> Data { units.reduce(Data()) { $0 + Data([0, 0, 0, 1]) + $1 } }

    private func video(_ units: [Data], keyframe: Bool, pts: Int64 = 1_000_000) -> MediaFrame {
        .video(VideoFrame(codec: .h264, annexB: annexB(units), ptsNanos: pts, keyframe: keyframe))
    }

    /// 自带参数集的关键帧（x264 形态）。
    private func keyframe() -> MediaFrame { video([sps, pps, idr], keyframe: true) }

    private func makeEnv() -> RuntimeEnv {
        RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
    }

    /// 用例自己拨的钟（微秒）。接收端手里留着的那一段画面新不新是照它算的。
    private final class Micros: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Double = 1_000
        var now: Double { lock.withLock { value } }
        func advance(seconds: Double) { lock.withLock { value += seconds * 1_000_000 } }
    }

    /// - Parameter micros: 会话用的钟；不给就停在一个时刻不动。
    private func connect(_ listener: InMemoryBrowserListener, micros: Micros? = nil) async throws
        -> BrowserMultiViewerSession
    {
        let env = makeEnv()
        let sink = BrowserReceiverSink(nowMicros: { micros?.now ?? 1_000 }, makeListener: { _ in listener })
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let anySession = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        return try XCTUnwrap(anySession as? BrowserMultiViewerSession)
    }

    /// 一个虚拟浏览器连上并 `ready`，等会话侧登记好、收到它引发的关键帧请求。
    /// - Parameter asks: 它的 `ready` 会不会引出关键帧请求。接收端手里还留着最近一个关键帧和它之后的帧时
    ///   （`BrowserJoinBacklog`）不会——它从那一段接上；这时等的是它的 ping 有了回音（同一位观众的消息按序处理）。
    private func join(
        _ listener: InMemoryBrowserListener, _ session: BrowserMultiViewerSession,
        decoder: String, viewerID: String = "viewer-1", inputs: InputCollector, asks: Bool = true
    ) async throws -> VirtualCarBrowser {
        let before = await inputs.keyframeRequests()
        let browser = VirtualCarBrowser(channel: listener.connectViewer(), viewerID: viewerID)
        await browser.start()
        await browser.sendReady(decoder: decoder)
        try await waitUntil("\(viewerID) 收到 hello") { await browser.helloReceived }
        if asks {
            try await waitUntil("\(viewerID) 的 ready 引发关键帧请求") { await inputs.keyframeRequests() > before }
        } else {
            await browser.sendPing(t0: 1)
            try await waitUntil("\(viewerID) 的 ready 处理完了") { await browser.pongCount >= 1 }
        }
        return browser
    }

    private func collectInputs(_ session: BrowserMultiViewerSession) -> (InputCollector, Task<Void, Never>) {
        let collector = InputCollector()
        let task = Task { for await event in session.inputEvents { await collector.add(event) } }
        return (collector, task)
    }

    /// 不另外指定格式时向内容源要 1080p、每秒 60 帧（网页放得动；用户在设置里调低帧率上限，由上层收紧）。
    /// 指定了就照指定的。
    func testTheDefaultFormatAsksForSixtyFramesPerSecond() async throws {
        let session = try await connect(InMemoryBrowserListener())
        XCTAssertEqual(session.negotiated, BrowserReceiverSink.defaultFormat)
        XCTAssertEqual(
            [session.negotiated.width, session.negotiated.height, session.negotiated.fps], [1920, 1080, 60])
        XCTAssertEqual(
            BrowserReceiverSink(makeListener: { _ in InMemoryBrowserListener() }).capabilities.maxFPS, 60)
        await session.teardown()

        let env = makeEnv()
        let slower = BrowserReceiverSink(
            preferred: .hd1080p30, makeListener: { _ in InMemoryBrowserListener() })
        let peer = DiscoveredPeer(id: "browser-receiver", name: "浏览器车机", sinkID: slower.id)
        let chosen = try await slower.connect(to: peer, env: env)
        XCTAssertEqual(chosen.negotiated.fps, 30)
        await chosen.teardown()
    }

    // MARK: - WebCodecs 路径

    func testStreamsToViewerAndRelaysTouch() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let (inputs, inputTask) = collectInputs(session)
        let browser = try await join(listener, session, decoder: "webcodecs", inputs: inputs)

        try await waitUntil("收到 format") { await browser.formatCodec != nil }
        let codec = await browser.formatCodec
        XCTAssertEqual(codec, "h264", "按协商格式告知车机浏览器")

        try await session.send(keyframe())
        try await session.send(video([delta], keyframe: false))
        try await waitUntil("两帧到达浏览器") { await browser.videoCount() >= 2 }
        let frames = await browser.videoFrames
        XCTAssertEqual(frames.map(\.keyframe), [true, false])
        XCTAssertEqual(frames.first?.data, annexB([sps, pps, idr]), "自带参数集的关键帧 Annex-B 原样透传")

        await browser.sendTouch(id: 0, x: 0.5, y: 0.5)
        try await waitUntil("触控回注") { await inputs.touchCount() >= 1 }
        inputTask.cancel()
        await session.teardown()
    }

    func testMultiViewerBroadcast() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let (inputs, inputTask) = collectInputs(session)
        let b1 = try await join(listener, session, decoder: "webcodecs", viewerID: "v1", inputs: inputs)
        let b2 = try await join(listener, session, decoder: "webcodecs", viewerID: "v2", inputs: inputs)
        try await waitUntil("两个观众都登记") { session.viewerCount >= 2 }

        try await session.send(keyframe())  // 一次广播到两个观众
        try await waitUntil("两个观众都收到") {
            let n1 = await b1.videoCount()
            let n2 = await b2.videoCount()
            return n1 >= 1 && n2 >= 1
        }
        let d1 = await b1.videoFrames.first?.data
        let d2 = await b2.videoFrames.first?.data
        XCTAssertEqual(d1, d2)
        XCTAssertEqual(d1, annexB([sps, pps, idr]))
        inputTask.cancel()
        await session.teardown()
    }

    /// 真实使用顺序：先开投屏（流已经在走），后开浏览器。有的源（如 CarPlay）开流时先单独发参数集、
    /// 头一个关键帧不自带（89/89 读到；按个数推：后来的关键帧自己也不带，不是直接读到的），晚来的观众必须靠 Sink 缓存的参数集才能起解。
    /// 观众来得晚、离上一个关键帧已经过了 2 秒（手里那一段不留了）：向源要一个。源补发的关键帧不带参数集，
    /// 到观众手里时补上了缓存的那一份。
    func testLateJoinerGetsCachedParameterSets() async throws {
        let listener = InMemoryBrowserListener()
        let micros = Micros()
        let session = try await connect(listener, micros: micros)
        let (inputs, inputTask) = collectInputs(session)

        // 还没有任何观众：配置记录（纯参数集帧）、IDR、差分帧都已经流过去了。
        try await session.send(video([sps, pps], keyframe: true))
        try await session.send(video([idr], keyframe: true))
        try await session.send(video([delta], keyframe: false))

        micros.advance(seconds: 2.1)
        let browser = try await join(listener, session, decoder: "webcodecs", inputs: inputs)
        // 模拟源应请求补发一个不带参数集的 IDR。在它之前的差分帧对新观众没用。
        try await session.send(video([delta], keyframe: false))
        try await session.send(video([idr], keyframe: true))
        try await session.send(video([delta], keyframe: false))

        try await waitUntil("晚加入的观众收到关键帧 + 差分帧") { await browser.videoCount() >= 2 }
        let frames = await browser.videoFrames
        XCTAssertEqual(frames.map(\.keyframe), [true, false], "从关键帧起，之前的差分帧不发")
        XCTAssertEqual(
            try AnnexB.units(in: try XCTUnwrap(frames.first).data), [sps, pps, idr],
            "IDR 前补上了缓存的 SPS/PPS——否则浏览器解码器起不来")
        inputTask.cancel()
        await session.teardown()
    }

    /// 观众在关键帧到了之后 2 秒以内连上：最近那个关键帧和它之后的帧还留着，原样给它——关键帧已经补齐了
    /// 参数集——它当场起解；不向源要关键帧（源是车载界面时，要一次手机就把编码器重建一次）。
    func testLateJoinerWithinTwoSecondsStartsFromTheKeptFramesWithoutAsking() async throws {
        let listener = InMemoryBrowserListener()
        let micros = Micros()
        let session = try await connect(listener, micros: micros)
        let (inputs, inputTask) = collectInputs(session)
        try await session.send(video([sps, pps], keyframe: true))
        try await session.send(video([idr], keyframe: true))
        try await session.send(video([delta], keyframe: false))

        micros.advance(seconds: 1.9)
        let browser = try await join(listener, session, decoder: "webcodecs", inputs: inputs, asks: false)
        try await waitUntil("晚加入的观众当场拿到留着的那两帧") { await browser.videoCount() >= 2 }
        var frames = await browser.videoFrames
        XCTAssertEqual(frames.map(\.keyframe), [true, false])
        XCTAssertEqual(
            try AnnexB.units(in: try XCTUnwrap(frames.first).data), [sps, pps, idr],
            "留着的关键帧是补齐了参数集的那一个")
        XCTAssertEqual(frames.last?.data, annexB([delta]))

        // 之后的帧接着来，只来一遍。
        try await session.send(video([delta], keyframe: false))
        try await waitUntil("下一帧") { await browser.videoCount() >= 3 }
        try await Task.sleep(nanoseconds: 30_000_000)
        frames = await browser.videoFrames
        XCTAssertEqual(frames.map(\.keyframe), [true, false, false])
        let requests = await inputs.keyframeRequests()
        XCTAssertEqual(requests, 0, "没向源要关键帧")
        inputTask.cancel()
        await session.teardown()
    }

    func testParameterSetOnlyFrameIsNotForwarded() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let (inputs, inputTask) = collectInputs(session)
        let browser = try await join(listener, session, decoder: "webcodecs", inputs: inputs)

        try await session.send(video([sps, pps], keyframe: true))  // 开流时的配置记录：不是画面
        try await session.send(video([idr], keyframe: true))
        // 已经起播之后源又发了一次配置记录（如重申参数集）：同样只进缓存，不能当成一帧发给浏览器。
        try await session.send(video([sps, pps], keyframe: true))
        try await session.send(video([delta], keyframe: false))
        try await waitUntil("收到关键帧 + 差分帧") { await browser.videoCount() >= 2 }
        try await Task.sleep(nanoseconds: 30_000_000)
        let frames = await browser.videoFrames
        XCTAssertEqual(frames.count, 2, "只有真正的画面帧被下发")
        XCTAssertEqual(frames.map(\.keyframe), [true, false])
        XCTAssertEqual(frames.last?.data, annexB([delta]))
        inputTask.cancel()
        await session.teardown()
    }

    // MARK: - 收场

    /// 一帧画面都没出过就收场（手机那边这一次没能开始）：还连着的接收页收到的最后一条是「收场：没能开始」，
    /// 不然它只会回到「正在连接手机」干等。只来过参数集的不算出过画面。
    func testTeardownBeforeAnyPictureTellsViewersTheCastDidNotStart() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let (inputs, inputTask) = collectInputs(session)
        let first = try await join(listener, session, decoder: "webcodecs", inputs: inputs)
        let second = try await join(listener, session, decoder: "mse", viewerID: "viewer-2", inputs: inputs)
        try await session.send(video([sps, pps], keyframe: true))

        inputTask.cancel()
        await session.teardown()
        for browser in [first, second] {
            try await waitUntil("收到收场") { await browser.endCode != nil }
            let (code, after, frames) = (
                await browser.endCode, await browser.messagesAfterEnd, await browser.videoCount()
            )
            XCTAssertEqual(code, "not-started")
            XCTAssertEqual(after, 0, "收场是连接上的最后一条")
            XCTAssertEqual(frames, 0)
        }
    }

    /// 出过画面之后收场：最后一条是「收场：已停止」。重复收尾不再发第二遍。
    func testTeardownAfterPictureTellsViewersTheCastStopped() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let (inputs, inputTask) = collectInputs(session)
        let browser = try await join(listener, session, decoder: "webcodecs", inputs: inputs)
        try await session.send(keyframe())
        try await waitUntil("画面到了") { await browser.videoCount() == 1 }

        inputTask.cancel()
        await session.teardown()
        try await waitUntil("收到收场") { await browser.endCode != nil }
        let code = await browser.endCode
        XCTAssertEqual(code, "stopped")
        await session.teardown()
        let after = await browser.messagesAfterEnd
        XCTAssertEqual(after, 0, "重复收尾不再发")
    }

    /// 收场之后观众那一头的连接是断的：手机关监听口时把接进来的连接一并关掉（真的监听口 `BrowserHTTPListener`
    /// 就是这样，仿真的这一个照做——不照做的话，「收场之后观众走没走」在仿真里和真机上是两个样子）。先说「收场」
    /// 再断，那一条是连接上的最后一条；之后再来连的连不上。
    func testAfterTeardownTheViewersConnectionsAreClosedAndNewOnesAreRefused() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let (inputs, inputTask) = collectInputs(session)
        let browser = try await join(listener, session, decoder: "webcodecs", inputs: inputs)
        let closedWhileCasting = await browser.closed
        XCTAssertFalse(closedWhileCasting)

        inputTask.cancel()
        await session.teardown()
        try await waitUntil("观众那一头的连接断了") { await browser.closed }
        let (code, after) = (await browser.endCode, await browser.messagesAfterEnd)
        XCTAssertEqual(code, "not-started", "断之前说过收场")
        XCTAssertEqual(after, 0, "收场是连接上的最后一条")
        try await waitUntil("名单上没有人了") { session.viewerCount == 0 }

        let late = VirtualCarBrowser(channel: listener.connectViewer(), viewerID: "late")
        await late.start()
        try await waitUntil("收场之后来连的：连不上") { await late.closed }
        let greeted = await late.helloReceived
        XCTAssertFalse(greeted, "没有人招呼它")
    }

    /// 一个接收端先后连几条会话：每连一次给下一个监听口。
    private final class Handout: @unchecked Sendable {
        private let lock = NSLock()
        private var listeners: [InMemoryBrowserListener]
        init(_ listeners: [InMemoryBrowserListener]) { self.listeners = listeners }
        func next() -> InMemoryBrowserListener { lock.withLock { listeners.removeFirst() } }
    }

    /// 在这个接收端上连一条会话、来一位观众；`showsPicture` 为真就出一帧画面。然后收场，返回观众被告诉的代号。
    private func castOnce(
        _ sink: BrowserReceiverSink, _ listener: InMemoryBrowserListener, peer: DiscoveredPeer,
        env: RuntimeEnv, showsPicture: Bool
    ) async throws -> String? {
        let connected = try await sink.connect(to: peer, env: env)
        let session = try XCTUnwrap(connected as? BrowserMultiViewerSession)
        let (inputs, task) = collectInputs(session)
        let browser = try await join(listener, session, decoder: "webcodecs", inputs: inputs)
        if showsPicture {
            try await session.send(keyframe())
            try await waitUntil("画面到了") { await browser.videoCount() == 1 }
        }
        task.cancel()
        await session.teardown()
        try await waitUntil("收到收场") { await browser.endCode != nil }
        return await browser.endCode
    }

    /// 「出没出过画面」按这一次投屏算，不按会话算。同一次投屏里重连过：第一条会话
    /// 出过画面、拆掉；第二条建好、观众接上、画面还没来，投屏就收场了（手机没再连回来）。接收页该被告诉
    /// 「已停止」，不是「没能开始」——它前面明明放过画面，App 上写的也是「已中断」。
    /// 下一次投屏（编排器开头说过「开始了」）一帧没出就收场，才是「没能开始」；说了「开始了」之后出过画面的，
    /// 又是「已停止」。接收端这个值被拷过（包装层、限分辨率都会拷）也记在一处。
    func testWhetherACastShowedPicturesIsCountedPerCastNotPerSession() async throws {
        let listeners = (0..<5).map { _ in InMemoryBrowserListener() }
        let handout = Handout(listeners)
        let env = makeEnv()
        let sink = BrowserReceiverSink(nowMicros: { 1_000 }, makeListener: { _ in handout.next() })
        var peers: [DiscoveredPeer] = []
        for await found in sink.discover(env: env) { peers.append(found) }
        let peer = try XCTUnwrap(peers.first)

        sink.castBegins()
        var code = try await castOnce(sink, listeners[0], peer: peer, env: env, showsPicture: true)
        XCTAssertEqual(code, "stopped", "出过画面的那一条")
        code = try await castOnce(sink, listeners[1], peer: peer, env: env, showsPicture: false)
        XCTAssertEqual(code, "stopped", "同一次投屏里重连上的那一条没出画面：这一次投屏出过，不该说「没能开始」")

        // 下一次投屏：从头记。拷出来的那一份（限了分辨率的）和原来的记在一处。
        let limited = try XCTUnwrap(
            sink.limitingResolution(maxWidth: 1280, maxHeight: 720) as? BrowserReceiverSink)
        limited.castBegins()
        code = try await castOnce(sink, listeners[2], peer: peer, env: env, showsPicture: false)
        XCTAssertEqual(code, "not-started", "新的一次投屏一帧没出就收场")
        code = try await castOnce(limited, listeners[3], peer: peer, env: env, showsPicture: true)
        XCTAssertEqual(code, "stopped")
        code = try await castOnce(sink, listeners[4], peer: peer, env: env, showsPicture: false)
        XCTAssertEqual(code, "stopped", "拷出来的那一份上出的画面，原来的这一份也算数")
    }

    /// 收尾是在已经取消的任务里做的（编排器总是这样）：告别照样发得出去。
    func testTheFarewellStillGoesOutWhenTeardownRunsInACancelledTask() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let (inputs, inputTask) = collectInputs(session)
        let browser = try await join(listener, session, decoder: "webcodecs", inputs: inputs)
        inputTask.cancel()

        let tearing = Task {
            // 等到自己被取消了再收尾。
            while !Task.isCancelled { await Task.yield() }
            await session.teardown()
        }
        tearing.cancel()
        await tearing.value
        try await waitUntil("收到收场") { await browser.endCode != nil }
        let code = await browser.endCode
        XCTAssertEqual(code, "not-started")
    }

    // MARK: - MSE 路径

    func testMseViewerGetsInitSegmentAndFragments() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let (inputs, inputTask) = collectInputs(session)
        let browser = try await join(listener, session, decoder: "mse", inputs: inputs)

        try await session.send(keyframe())
        try await session.send(video([delta], keyframe: false))
        try await waitUntil("收到 init 段与两片") { await browser.fmp4FragmentCount() >= 2 }

        let decoder = await browser.formatDecoder
        let codec = await browser.formatCodec
        let width = await browser.formatWidth
        let height = await browser.formatHeight
        XCTAssertEqual(decoder, "mse")
        XCTAssertEqual(codec, "avc1.42C00A", "codecs 串取自 SPS")
        XCTAssertEqual([width, height], [64, 48], "真实宽高取自 SPS，而不是协商的 1920x1080")

        let lastInit = await browser.fmp4InitSegment
        let initSegment = try XCTUnwrap(lastInit)
        XCTAssertEqual(Array(initSegment[4..<8]), Array("ftyp".utf8))
        XCTAssertNotNil(initSegment.range(of: sps), "SPS 在 avcC 里")
        let flags = await browser.fmp4KeyFlags
        XCTAssertEqual(flags, [true, false])
        let fragments = await browser.fmp4Fragments
        XCTAssertEqual(Array(try XCTUnwrap(fragments.first)[4..<8]), Array("moof".utf8))
        let annexBFrames = await browser.videoCount()
        XCTAssertEqual(annexBFrames, 0, "MSE 观众不收 WebCodecs 的 Annex-B 帧")
        inputTask.cancel()
        await session.teardown()
    }

    func testLateMseJoinerStartsFromCachedParameterSets() async throws {
        let listener = InMemoryBrowserListener()
        let micros = Micros()
        let session = try await connect(listener, micros: micros)
        let (inputs, inputTask) = collectInputs(session)
        try await session.send(video([sps, pps], keyframe: true))
        try await session.send(video([idr], keyframe: true))

        // 离上一个关键帧过了 2 秒才来：手里那一段不留了，向源要。
        micros.advance(seconds: 2.1)
        let browser = try await join(listener, session, decoder: "mse", inputs: inputs)
        try await session.send(video([idr], keyframe: true))  // 不带参数集的 IDR
        try await waitUntil("晚加入的 MSE 观众拿到 init 段和首片") { await browser.fmp4FragmentCount() >= 1 }
        let lastInit = await browser.fmp4InitSegment
        let initSegment = try XCTUnwrap(lastInit)
        XCTAssertNotNil(initSegment.range(of: sps))
        XCTAssertNotNil(initSegment.range(of: pps))
        inputTask.cancel()
        await session.teardown()
    }

    /// 走 MSE 的观众 2 秒以内连上：一样从留着的那一段接上——初始化段（带参数集）和关键片段当场就有，不向源要。
    func testLateMseJoinerWithinTwoSecondsStartsFromTheKeptFrames() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let (inputs, inputTask) = collectInputs(session)
        try await session.send(video([sps, pps], keyframe: true))
        try await session.send(video([idr], keyframe: true))
        try await session.send(video([delta], keyframe: false))

        let browser = try await join(listener, session, decoder: "mse", inputs: inputs, asks: false)
        try await waitUntil("晚加入的 MSE 观众当场拿到 init 段和两个片段") { await browser.fmp4FragmentCount() >= 2 }
        let lastInit = await browser.fmp4InitSegment
        let initSegment = try XCTUnwrap(lastInit)
        XCTAssertNotNil(initSegment.range(of: sps))
        XCTAssertNotNil(initSegment.range(of: pps))
        let flags = await browser.fmp4KeyFlags
        XCTAssertEqual(flags, [true, false])
        let requests = await inputs.keyframeRequests()
        XCTAssertEqual(requests, 0, "没向源要关键帧")
        inputTask.cancel()
        await session.teardown()
    }

    /// 同一路码流，观众各走各的解码路径（安全上下文走 WebCodecs，`http://IP` 走 MSE）。
    func testMixedDecodersShareOneStream() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let (inputs, inputTask) = collectInputs(session)
        let webcodecs = try await join(
            listener, session, decoder: "webcodecs", viewerID: "wc", inputs: inputs)
        let mse = try await join(listener, session, decoder: "mse", viewerID: "mse", inputs: inputs)

        try await session.send(keyframe())
        try await waitUntil("两条路径都收到") {
            let a = await webcodecs.videoCount()
            let b = await mse.fmp4FragmentCount()
            return a >= 1 && b >= 1
        }
        let wcFragments = await webcodecs.fmp4FragmentCount()
        let mseAnnexB = await mse.videoCount()
        XCTAssertEqual(wcFragments, 0)
        XCTAssertEqual(mseAnnexB, 0)
        inputTask.cancel()
        await session.teardown()
    }

    // MARK: - 观众生命周期

    func testDisconnectedViewerIsRemoved() async throws {
        let listener = InMemoryBrowserListener()
        let session = try await connect(listener)
        let channel = listener.connectViewer()
        let browser = VirtualCarBrowser(channel: channel)
        await browser.start()
        try await waitUntil("观众登记") { session.viewerCount == 1 }
        channel.disconnect()
        try await waitUntil("断开的观众被移除") { session.viewerCount == 0 }
        try await session.send(keyframe())  // 没有观众也不该出错
        await session.teardown()
    }

    // MARK: - 整机全链

    /// 虚拟 iPhone CarPlay → CarPlayLoopbackSource → SessionCoordinator → BrowserReceiverSink →
    /// 虚拟车机浏览器。这条路不经亿连、直接由车机浏览器接收。CarPlay 的配置记录与 IDR 是分开的两条记录。
    private func runCarPlayToBrowser(decoder: String) async throws -> VirtualCarBrowser {
        let env = makeEnv()
        let listener = InMemoryBrowserListener()
        let sink = BrowserReceiverSink(nowMicros: { 1_000 }, makeListener: { _ in listener })

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        let pipeline = Task {
            try await SessionCoordinator().run(source: source, sink: sink, peer: peer, env: env)
        }
        addTeardownBlock { pipeline.cancel() }

        // 一个车机浏览器连上来并就绪。
        let browser = VirtualCarBrowser(channel: listener.connectViewer())
        await browser.start()
        await browser.sendReady(decoder: decoder)
        // 会话按序处理入站消息：收到 pong 就说明前面的 ready 已处理完（此后来的帧才会发给它）。
        await browser.sendPing(t0: 1)
        try await waitUntil("浏览器的 ready 已被会话处理") { await browser.pongCount >= 1 }

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 88)
        var projected = false
        for _ in 0..<2000 where !projected {
            do {
                try await phone.project(
                    env: env, host: "carplay-receiver", sps: sps, pps: pps,
                    frames: [annexB([idr])], closeMedia: false)
                projected = true
            } catch is TransportError {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        XCTAssertTrue(projected, "虚拟 iPhone 应连上回环接收端")
        return browser
    }

    func testFullChainCarPlayToBrowser() async throws {
        let browser = try await runCarPlayToBrowser(decoder: "webcodecs")
        try await waitUntil("CarPlay 画面到达浏览器") { await browser.videoCount() >= 1 }
        let received = await browser.videoFrames
        let firstFrame = try XCTUnwrap(received.first)
        XCTAssertTrue(firstFrame.keyframe)
        XCTAssertEqual(
            try AnnexB.units(in: firstFrame.data), [sps, pps, idr],
            "CarPlay 分开发的配置记录与 IDR 合成了一个自带参数集的关键帧")
        let count = await browser.videoCount()
        XCTAssertEqual(count, 1, "配置记录本身不作为一帧下发")
    }

    func testFullChainCarPlayToBrowserOverMse() async throws {
        let browser = try await runCarPlayToBrowser(decoder: "mse")
        try await waitUntil("CarPlay 画面经 fMP4 到达浏览器") { await browser.fmp4FragmentCount() >= 1 }
        let codec = await browser.formatCodec
        XCTAssertEqual(codec, "avc1.42C00A")
        let lastInit = await browser.fmp4InitSegment
        let initSegment = try XCTUnwrap(lastInit)
        XCTAssertNotNil(initSegment.range(of: sps))
        let flags = await browser.fmp4KeyFlags
        XCTAssertEqual(flags.first, true)
    }
}
