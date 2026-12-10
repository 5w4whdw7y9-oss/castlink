import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 记录型消息通道：会话发出的消息按序存下；测试从「浏览器侧」推入站消息。
private final class RecordingBrowserChannel: BrowserChannel, @unchecked Sendable {
    let incoming: AsyncStream<BrowserMessage>
    private let inContinuation: AsyncStream<BrowserMessage>.Continuation
    private let lock = NSLock()
    private var sent: [BrowserMessage] = []

    init() {
        var continuation: AsyncStream<BrowserMessage>.Continuation!
        self.incoming = AsyncStream { continuation = $0 }
        self.inContinuation = continuation
    }

    func send(_ message: BrowserMessage) async throws { lock.withLock { sent.append(message) } }
    func push(_ json: String) { inContinuation.yield(.text(Data(json.utf8))) }
    func pushRaw(_ message: BrowserMessage) { inContinuation.yield(message) }
    func finishBrowser() { inContinuation.finish() }

    var messages: [BrowserMessage] { lock.withLock { sent } }

    /// 文本消息解成 JSON 字典。
    var texts: [[String: Any]] {
        messages.compactMap {
            guard case .text(let data) = $0 else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    /// 二进制消息解成媒体封包。
    var media: [BrowserWire.Media] {
        messages.compactMap {
            guard case .binary(let data) = $0 else { return nil }
            return try? BrowserWire.decodeMedia(data)
        }
    }

    private static func kind(_ media: BrowserWire.Media) -> String {
        switch media {
        case .video(let packet): return packet.keyframe ? "video-key" : "video-delta"
        case .audio: return "audio"
        case .fmp4Init: return "fmp4-init"
        case .fmp4Fragment(let keyframe, _, _): return keyframe ? "fmp4-key" : "fmp4-delta"
        }
    }

    /// 媒体封包的种类序列，便于整体断言顺序。
    var mediaKinds: [String] { media.map(Self.kind) }

    /// 全部消息按发出顺序：文本取其 `type`，二进制取媒体种类。
    var timeline: [String] {
        messages.map { message in
            switch message {
            case .text(let data):
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                return object?["type"] as? String ?? "?"
            case .binary(let data):
                return (try? BrowserWire.decodeMedia(data)).map(Self.kind) ?? "?"
            }
        }
    }
}

/// 可手动拨动的微秒时钟：让「距上一帧多久」在测试里可控。
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var micros: Double = 1_000
    var now: Double { lock.withLock { micros } }
    func advance(milliseconds: Double) { lock.withLock { micros += milliseconds * 1000 } }
}

/// 后台收集会话的输入事件。
private final class InputRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [InputEvent] = []
    func add(_ event: InputEvent) { lock.withLock { events.append(event) } }
    var all: [InputEvent] { lock.withLock { events } }
    var keyframeRequests: Int { all.filter { $0 == .keyframeRequest }.count }
}

final class BrowserReceiverSessionTests: XCTestCase {
    private typealias F = H264Fixtures

    private struct Timeout: Error {}

    /// 轮询等待；超时即失败（不跳过、不挂死）。
    private func waitUntil(
        _ what: String, file: StaticString = #filePath, line: UInt = #line,
        _ condition: @Sendable () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !(await condition()) {
            if Date() >= deadline {
                XCTFail("等待超时：\(what)", file: file, line: line)
                throw Timeout()
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private struct Harness {
        let channel: RecordingBrowserChannel
        let session: BrowserReceiverSession
        let inputs: InputRecorder
        let runTask: Task<Void, Never>

        func finish() async {
            channel.finishBrowser()
            await runTask.value
        }

        /// 会话的 `send` 只把消息放进这个观众的发送队列、不等网络。测试要看「通道上收到了什么」，
        /// 得先等队列发空。
        func settle(file: StaticString = #filePath, line: UInt = #line) async throws {
            let deadline = Date().addingTimeInterval(20)
            while session.pendingOutboundBytes > 0 {
                if Date() >= deadline {
                    XCTFail("发送队列迟迟没发空", file: file, line: line)
                    throw Timeout()
                }
                await Task.yield()
            }
        }

        /// 发一帧并等它真正到达通道。
        func send(_ frame: MediaFrame, file: StaticString = #filePath, line: UInt = #line) async throws {
            await session.send(frame)
            try await settle(file: file, line: line)
        }
    }

    private func makeSession(
        videoBytes: BrowserWire.VideoByteFormat = .annexB, fps: Int = 30, clock: ManualClock = ManualClock()
    ) -> Harness {
        let channel = RecordingBrowserChannel()
        let format = BrowserReceiverSession.VideoFormat(
            codec: "h264", descriptionBase64: "", width: 1920, height: 1080, fps: fps, name: "CastLink")
        let session = BrowserReceiverSession(
            channel: channel, format: format, videoBytes: videoBytes, nowMicros: { clock.now })
        let inputs = InputRecorder()
        let runTask = Task { await session.run() }
        Task { for await event in session.inputEvents { inputs.add(event) } }
        return Harness(channel: channel, session: session, inputs: inputs, runTask: runTask)
    }

    /// 发 `ready` 并等会话处理完。
    private func ready(_ harness: Harness, decoder: String) async throws {
        let before = harness.inputs.keyframeRequests
        harness.channel.push(#"{"type":"ready","decoder":"\#(decoder)","viewer":"v"}"#)
        try await waitUntil("会话处理 ready") {
            let received = await harness.session.readyReceived
            return received && harness.inputs.keyframeRequests > before
        }
        try await harness.settle()
    }

    // MARK: - 握手与输入

    func testHandshakeClockAndTouch() async throws {
        let harness = makeSession()
        try await waitUntil("连接即发 hello") { harness.channel.texts.first?["type"] as? String == "hello" }
        // 问候里带着「页面是哪一版」：就是发出去的那一页自己的记号（页面拿它和自己身上的对）。
        XCTAssertEqual(harness.channel.texts.first?["page"] as? String, BrowserReceiverPage.version)

        try await ready(harness, decoder: "webcodecs")
        let format = try XCTUnwrap(harness.channel.texts.first { $0["type"] as? String == "format" })
        XCTAssertEqual(format["decoder"] as? String, "webcodecs")
        XCTAssertEqual(format["codec"] as? String, "h264")
        XCTAssertEqual(harness.inputs.all.first, .keyframeRequest, "新观看端加入 → 向内容源要关键帧")

        harness.channel.push(#"{"type":"ping","t0":0}"#)
        try await waitUntil("回 pong") { harness.channel.texts.contains { $0["type"] as? String == "pong" } }
        let pongs = await harness.session.pongsSent
        let offset = await harness.session.clockOffsetMicros
        XCTAssertEqual(pongs, 1)
        XCTAssertNotNil(offset)

        harness.channel.push(#"{"type":"touches","points":[{"id":1,"x":0.5,"y":0.25}]}"#)
        try await waitUntil("触控转成输入事件") { harness.inputs.all.count >= 2 }
        guard case .touch(let touch) = harness.inputs.all[1] else { return XCTFail("应为触控") }
        XCTAssertEqual(touch.phase, .began)
        XCTAssertEqual(touch.pointerID, 0, "浏览器触点 id 1 → 第一根手指 = 槽位 0")
        XCTAssertEqual(touch.point, NormalizedPoint(x: 0.5, y: 0.25))
        await harness.finish()
    }

    func testIgnoresBinaryInboundAndBadJSON() async throws {
        let harness = makeSession()
        harness.channel.pushRaw(.binary(Data([1, 2, 3])))
        harness.channel.push("not json")
        harness.channel.push(#"{"type":"unknown"}"#)
        try await harness.send(.meta(StreamMeta(.teardown)))
        await harness.finish()
        let received = await harness.session.readyReceived
        XCTAssertFalse(received)
        XCTAssertTrue(harness.channel.media.isEmpty)
    }

    // MARK: - 下发门控

    func testNoMediaBeforeReady() async throws {
        let harness = makeSession()
        // 还不知道对方走哪条解码路径：什么媒体都不发。
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        try await harness.send(
            .audio(
                AudioFrame(
                    encoding: .pcm, payload: Data(count: 8), ptsNanos: 0, sampleRate: 48000, channels: 2)))
        XCTAssertTrue(harness.channel.media.isEmpty)
        await harness.finish()
    }

    func testVideoStartsAtFirstKeyframe() async throws {
        let harness = makeSession()
        try await ready(harness, decoder: "webcodecs")
        try await harness.send(F.video(F.annexB([F.delta]), keyframe: false))
        try await harness.send(F.video(F.annexB([F.delta2]), keyframe: false))
        XCTAssertTrue(harness.channel.media.isEmpty, "全新解码器起不了差分帧：关键帧之前的全丢")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        try await harness.send(F.video(F.annexB([F.delta]), keyframe: false))
        XCTAssertEqual(harness.channel.mediaKinds, ["video-key", "video-delta"])
        await harness.finish()
    }

    func testSecondReadyRestartsFromKeyframe() async throws {
        let harness = makeSession()
        try await ready(harness, decoder: "webcodecs")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        // 页面重建了解码器并重新 ready：又得从关键帧起，并再要一次关键帧。
        try await ready(harness, decoder: "webcodecs")
        XCTAssertEqual(harness.inputs.keyframeRequests, 2)
        try await harness.send(F.video(F.annexB([F.delta]), keyframe: false))
        XCTAssertEqual(harness.channel.mediaKinds, ["video-key"], "第二次 ready 后的差分帧被门控住")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        XCTAssertEqual(harness.channel.mediaKinds, ["video-key", "video-key"])
        await harness.finish()
    }

    // MARK: - WebCodecs 路径

    func testAnnexBPassthroughCarriesTimestamp() async throws {
        let harness = makeSession(videoBytes: .annexB)
        try await ready(harness, decoder: "webcodecs")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true, pts: 5_000_000))
        guard case .video(let packet) = try XCTUnwrap(harness.channel.media.first) else {
            return XCTFail("应为视频")
        }
        XCTAssertTrue(packet.keyframe)
        XCTAssertEqual(packet.timestampMicros, 5_000, "纳秒 → 微秒")
        XCTAssertEqual(packet.data, F.keyframe64x48, "Annex-B 原样透传（参数集内联，WebCodecs 的 annexb 模式）")
        await harness.finish()
    }

    func testAvccVideoMode() async throws {
        let harness = makeSession(videoBytes: .avcc(lengthSize: 4))
        try await ready(harness, decoder: "webcodecs")
        try await harness.send(F.video(F.annexB([F.idr]), keyframe: true))
        guard case .video(let packet) = try XCTUnwrap(harness.channel.media.first) else {
            return XCTFail("应为视频")
        }
        XCTAssertEqual(packet.data, Data([0, 0, 0, 5]) + F.idr, "起始码换成 4 字节长度前缀")
        await harness.finish()
    }

    func testUnknownDecoderIsTreatedAsWebCodecs() async throws {
        let harness = makeSession()
        try await ready(harness, decoder: "something-new")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        XCTAssertEqual(harness.channel.mediaKinds, ["video-key"])
        await harness.finish()
    }

    func testAudioPassthrough() async throws {
        let harness = makeSession()
        try await ready(harness, decoder: "mse")
        let pcm = Data([1, 0, 2, 0, 3, 0, 4, 0])
        try await harness.send(
            .audio(
                AudioFrame(encoding: .pcm, payload: pcm, ptsNanos: 20_000_000, sampleRate: 48000, channels: 2)
            ))
        guard case .audio(let packet) = try XCTUnwrap(harness.channel.media.first) else {
            return XCTFail("应为音频")
        }
        XCTAssertEqual(packet.pcm16, pcm, "音频在两条视频路径下都走 PCM")
        XCTAssertEqual(packet.sampleRate, 48000)
        XCTAssertEqual(packet.timestampMicros, 20_000)
        await harness.finish()
    }

    // MARK: - MSE 路径

    func testMseSendsFormatThenInitThenFragments() async throws {
        let harness = makeSession()
        try await ready(harness, decoder: "mse")
        XCTAssertFalse(
            harness.channel.texts.contains { $0["type"] as? String == "format" },
            "MSE 的 format 要等首个关键帧：codec 串和真实宽高得从 SPS 取")

        try await harness.send(F.video(F.keyframe64x48, keyframe: true, pts: 7_000_000))
        try await harness.send(F.video(F.annexB([F.delta]), keyframe: false, pts: 40_000_000))

        let format = try XCTUnwrap(harness.channel.texts.first { $0["type"] as? String == "format" })
        XCTAssertEqual(format["decoder"] as? String, "mse")
        XCTAssertEqual(format["codec"] as? String, "avc1.42C00A")
        XCTAssertEqual(format["width"] as? Int, 64, "真实宽高，而不是协商的 1920x1080")
        XCTAssertEqual(format["height"] as? Int, 48)

        XCTAssertEqual(harness.channel.mediaKinds, ["fmp4-init", "fmp4-key", "fmp4-delta"])
        guard case .fmp4Init(let initSegment) = harness.channel.media[0],
            case .fmp4Fragment(_, let keyTimestamp, let keyFragment) = harness.channel.media[1]
        else { return XCTFail("应为 init + 片段") }
        XCTAssertEqual(Mp4Box.parse(initSegment)?.map(\.type), ["ftyp", "moov"])
        XCTAssertEqual(Mp4Box.parse(keyFragment)?.map(\.type), ["moof", "mdat"])
        XCTAssertEqual(keyTimestamp, 7_000)

        // format 文本必须先于 init 段到达：页面要先按 codec 建好 SourceBuffer。
        XCTAssertEqual(harness.channel.timeline, ["hello", "format", "fmp4-init", "fmp4-key", "fmp4-delta"])
        await harness.finish()
    }

    /// 取出已下发的各 fMP4 片段在时间线上的 (起点, 时长)，单位 1/90000 秒。
    private func fragmentTimeline(_ channel: RecordingBrowserChannel) throws -> [(
        start: UInt64, duration: UInt64
    )] {
        try channel.media.compactMap { media -> (start: UInt64, duration: UInt64)? in
            guard case .fmp4Fragment(_, _, let data) = media else { return nil }
            let moof = try XCTUnwrap(Mp4Box.parse(data)?.first)
            let tfdt = try XCTUnwrap(moof.find(["traf", "tfdt"]))
            let trun = try XCTUnwrap(moof.find(["traf", "trun"]))
            return (tfdt.uint(at: 4, bytes: 8), trun.uint(at: 12, bytes: 4))
        }
    }

    /// 每帧声明的时长 = min(距上一帧的实际间隔, 1/60s)：媒体时间线永远不跑赢实际时间。
    func testMseFrameDurationFollowsRealIntervalCappedAtOneSixtieth() async throws {
        let clock = ManualClock()
        let harness = makeSession(fps: 30, clock: clock)
        try await ready(harness, decoder: "mse")
        let delta = F.video(F.annexB([F.delta]), keyframe: false)

        try await harness.send(F.video(F.keyframe64x48, keyframe: true))  // 首帧：没有「上一帧」，取上限
        clock.advance(milliseconds: 33.333)
        try await harness.send(delta)  // 30fps 的节奏：间隔 33ms > 上限 → 仍是 1/60s
        clock.advance(milliseconds: 2000)
        try await harness.send(delta)  // 画面静止了 2 秒才来下一帧 → 仍是 1/60s，不会声明成 2 秒
        clock.advance(milliseconds: 10)
        try await harness.send(delta)  // 比 60fps 还快：按实际间隔 10ms = 900 刻度
        try await harness.send(delta)  // 突发：与上一帧同时到 → 下限 1ms = 90 刻度
        try await harness.send(delta)

        let timeline = try fragmentTimeline(harness.channel)
        XCTAssertEqual(timeline.map(\.duration), [1500, 1500, 1500, 900, 90, 90])
        XCTAssertEqual(timeline.map(\.start), [0, 1500, 3000, 4500, 5400, 5490], "各片首尾相接")
        await harness.finish()
    }

    /// 卡顿后一批帧同时涌到：它们在时间线上只占几毫秒，播放器会直接显示到最新一帧，卡顿不变成永久延迟。
    func testMseBurstDoesNotAccumulateLatency() async throws {
        let clock = ManualClock()
        let harness = makeSession(fps: 60, clock: clock)
        try await ready(harness, decoder: "mse")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        clock.advance(milliseconds: 200)  // 网络卡了 200ms……
        // ……然后 12 帧一起到。
        for _ in 0..<12 { try await harness.send(F.video(F.annexB([F.delta]), keyframe: false)) }

        let burst = try fragmentTimeline(harness.channel).dropFirst()
        let mediaMillis = Double(burst.reduce(0) { $0 + $1.duration }) / 90
        XCTAssertEqual(mediaMillis, 16.667 + 11, accuracy: 0.1, "12 帧共占 ≈28ms 媒体时间，而不是 12×16.7=200ms")
        XCTAssertLessThan(mediaMillis, 200, "新增的媒体时间不超过实际流逝的时间")
        await harness.finish()
    }

    func testMseDurationCapFollowsHighFrameRates() async throws {
        let thirty = makeSession(fps: 30)
        let cap30 = await thirty.session.mseMaxFrameDuration
        XCTAssertEqual(cap30, 1500, "90000/60")
        await thirty.finish()
        let fast = makeSession(fps: 120)
        let cap120 = await fast.session.mseMaxFrameDuration
        XCTAssertEqual(cap120, 750, "协商 120fps 时上限随之缩短")
        await fast.finish()
    }

    /// 时钟不动（或倒退）也不能产出 0 时长的帧。
    func testMseDurationHasAFloorWhenClockDoesNotAdvance() async throws {
        let harness = makeSession()
        try await ready(harness, decoder: "mse")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        try await harness.send(F.video(F.annexB([F.delta]), keyframe: false))
        XCTAssertEqual(try fragmentTimeline(harness.channel).map(\.duration), [1500, 90])
        await harness.finish()
    }

    /// 重新 `ready`（页面重建了播放器）后，时长计算也从头来，不把断开的那段时间算进去。
    func testMseDurationRestartsOnNewReady() async throws {
        let clock = ManualClock()
        let harness = makeSession(clock: clock)
        try await ready(harness, decoder: "mse")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        clock.advance(milliseconds: 5)
        try await ready(harness, decoder: "mse")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        XCTAssertEqual(try fragmentTimeline(harness.channel).map(\.duration), [1500, 1500])
        XCTAssertEqual(try fragmentTimeline(harness.channel).map(\.start), [0, 0], "新的 init 段、新的时间线")
        await harness.finish()
    }

    func testMseResendsInitWhenParameterSetsChange() async throws {
        let harness = makeSession()
        try await ready(harness, decoder: "mse")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))  // 同一组参数集：不重发
        try await harness.send(F.video(F.keyframe720p, keyframe: true))  // 分辨率切换
        XCTAssertEqual(
            harness.channel.mediaKinds, ["fmp4-init", "fmp4-key", "fmp4-key", "fmp4-init", "fmp4-key"])
        let formats = harness.channel.texts.filter { $0["type"] as? String == "format" }
        XCTAssertEqual(formats.map { $0["codec"] as? String }, ["avc1.42C00A", "avc1.64001F"])
        XCTAssertEqual(formats.last?["width"] as? Int, 1280)
        await harness.finish()
    }

    func testMseWaitsForKeyframeWithParameterSets() async throws {
        let harness = makeSession()
        try await ready(harness, decoder: "mse")
        try await harness.send(F.video(F.annexB([F.idr]), keyframe: true))  // 没带参数集：建不了 init 段
        try await harness.send(F.video(F.annexB([F.delta]), keyframe: false))
        XCTAssertTrue(harness.channel.media.isEmpty)
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        XCTAssertEqual(harness.channel.mediaKinds, ["fmp4-init", "fmp4-key"])
        await harness.finish()
    }

    /// 量化参数读不出来的码流（不是 H.264、参数集没见过）：定时的关键帧照旧到点就要。
    func testMseRequestsKeyframeToBoundGopLength() async throws {
        let harness = makeSession(fps: 30)
        let interval = await harness.session.mseKeyframeInterval
        XCTAssertEqual(interval, 120, "30fps → 每 4 秒的帧数")
        try await ready(harness, decoder: "mse")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        XCTAssertEqual(harness.inputs.keyframeRequests, 1, "只有 ready 时那一次")

        let opaque = F.video(F.annexB([F.deltaUnreadable]), keyframe: false)
        for _ in 0..<(interval - 1) { try await harness.send(opaque) }
        XCTAssertEqual(harness.inputs.keyframeRequests, 1, "GOP 还没到上限")
        try await harness.send(opaque)
        try await waitUntil("GOP 到上限 → 再要一个关键帧") { harness.inputs.keyframeRequests == 2 }

        // 源没理会：再过一个周期重申一次，而不是每帧都催。
        for _ in 0..<(interval - 1) { try await harness.send(opaque) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(harness.inputs.keyframeRequests, 2, "催也是隔一个周期才催")
        try await harness.send(opaque)
        try await waitUntil("仍没关键帧 → 周期性重申") { harness.inputs.keyframeRequests == 3 }

        // 关键帧来了：计数清零。
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        for _ in 0..<(interval - 1) { try await harness.send(opaque) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(harness.inputs.keyframeRequests, 3)
        let account = await harness.session.account
        XCTAssertEqual([account.periodicKeyframesAsked, account.periodicKeyframesHeld], [2, 0])
        await harness.finish()
    }

    /// 手机每出一个关键帧，整幅画面都重新粗压一遍：已经压到最细（QP 10）的画面要糊 0.7–2 秒才清楚回来（真机
    /// 码流里读到的）。所以画面压得细的时候，到点了先不要，一直等到上限（15 秒的缓冲）才要；要过了还没来的，
    /// 照旧每个周期催一次。
    func testThePeriodicKeyframeWaitsWhileThePictureIsAlreadyFine() async throws {
        let harness = makeSession(fps: 30)
        let interval = await harness.session.mseKeyframeInterval
        let limit = await harness.session.mseKeyframeHardInterval
        XCTAssertEqual([interval, limit], [120, 900])
        try await ready(harness, decoder: "mse")
        try await harness.send(F.video(F.keyframePhone, keyframe: true))
        let fine = F.video(F.annexB([F.deltaPhoneQP10]), keyframe: false)

        for _ in 0..<(limit - 1) { try await harness.send(fine) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(harness.inputs.keyframeRequests, 1, "画面压得细：到了周期、一直到上限之前都不要")
        var account = await harness.session.account
        XCTAssertEqual([account.periodicKeyframesAsked, account.periodicKeyframesHeld], [0, 1], "先没要的记一回")

        try await harness.send(fine)
        try await waitUntil("到了上限：画面再细也要一个") { harness.inputs.keyframeRequests == 2 }

        // 要了没来：隔一个周期催一次。
        for _ in 0..<(interval - 1) { try await harness.send(fine) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(harness.inputs.keyframeRequests, 2)
        try await harness.send(fine)
        try await waitUntil("要过了还没来 → 隔一个周期催一次") { harness.inputs.keyframeRequests == 3 }
        account = await harness.session.account
        XCTAssertEqual([account.periodicKeyframesAsked, account.periodicKeyframesHeld], [2, 1])
        await harness.finish()
    }

    /// 画面动起来（压得粗了）的那一帧就要：这时候要关键帧看不出来。一直在动的画面和早先一样，到点就要。
    func testThePeriodicKeyframeIsAskedForAsSoonAsThePictureMoves() async throws {
        let harness = makeSession(fps: 30)
        let interval = await harness.session.mseKeyframeInterval
        try await ready(harness, decoder: "mse")
        try await harness.send(F.video(F.keyframePhone, keyframe: true))
        let fine = F.video(F.annexB([F.deltaPhoneQP10]), keyframe: false)
        let moving = F.video(F.annexB([F.deltaPhoneQP36]), keyframe: false)

        // 没到周期的时候动：不要（一组帧还短）。
        for _ in 0..<(interval - 1) { try await harness.send(moving) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(harness.inputs.keyframeRequests, 1, "周期还没到")
        // 过了周期、画面压得细：等着。
        for _ in 0..<50 { try await harness.send(fine) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(harness.inputs.keyframeRequests, 1, "压得细的时候等着")
        // 动起来的那一帧：要。
        try await harness.send(moving)
        try await waitUntil("画面一动就要") { harness.inputs.keyframeRequests == 2 }

        // 关键帧来了之后一直在动：到点就要，和早先一样。
        try await harness.send(F.video(F.keyframePhone, keyframe: true))
        for _ in 0..<(interval - 1) { try await harness.send(moving) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(harness.inputs.keyframeRequests, 2)
        try await harness.send(moving)
        try await waitUntil("一直在动：到点就要") { harness.inputs.keyframeRequests == 3 }
        let account = await harness.session.account
        XCTAssertEqual(
            [account.periodicKeyframesAsked, account.periodicKeyframesHeld], [2, 1], "先没要的只有压得细的那一回")
        await harness.finish()
    }

    /// 一帧切成几片的时候看头一片（真手机一帧只有一片，这里是把取法钉住）：头一片压得细、后面的粗，算细，
    /// 到了周期等着；头一片粗、后面的细，算粗，当场要。
    func testAPictureInSeveralSlicesIsJudgedByItsFirstSlice() async throws {
        let harness = makeSession(fps: 30)
        let interval = await harness.session.mseKeyframeInterval
        try await ready(harness, decoder: "mse")
        try await harness.send(F.video(F.keyframePhone, keyframe: true))
        let fineFirst = F.video(F.annexB([F.deltaPhoneQP10, F.deltaPhoneQP36]), keyframe: false)
        let coarseFirst = F.video(F.annexB([F.deltaPhoneQP36, F.deltaPhoneQP10]), keyframe: false)

        for _ in 0..<(interval + 20) { try await harness.send(fineFirst) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(harness.inputs.keyframeRequests, 1, "头一片压得细：等着")
        try await harness.send(coarseFirst)
        try await waitUntil("头一片压得粗：要") { harness.inputs.keyframeRequests == 2 }
        await harness.finish()
    }

    /// 上限和页面清缓冲的规矩是连着的：每帧在 MSE 的时间线上最多占 1/60 秒，一组帧最长就是「上限 ÷ 60」秒；
    /// 页面超过 20 秒才清、留末尾 8 秒、只在关键帧处切——缓冲最多涨到「一组的长 + 8 秒」。这里把它守在 24 秒
    /// 以内（早先一组 4 秒时是 20–24 秒）。改上限、改页面那两个数，都要过这一条。
    func testTheLongestGroupStillLetsThePageTrimItsBuffer() async throws {
        for fps in [30, 60, 120] {
            let harness = makeSession(fps: fps)
            let limit = await harness.session.mseKeyframeHardInterval
            let frameSeconds = Double(await harness.session.mseMaxFrameDuration) / 90000
            XCTAssertLessThanOrEqual(Double(limit) * frameSeconds + 8, 24, "\(fps) 帧每秒")
            let interval = await harness.session.mseKeyframeInterval
            XCTAssertGreaterThan(limit, interval, "\(fps) 帧每秒：上限比周期长才有得等")
            await harness.finish()
        }
        XCTAssertTrue(
            BrowserReceiverPage.html.contains("if(span>20&&trim(8)) return;"),
            "页面清缓冲的规矩：超过 20 秒、留末尾 8 秒")
    }

    /// 页面自己开口要关键帧（要跳到最新、离上一个关键帧又太远的时候）：应，但一秒里只应一次——每应一次所有
    /// 观众的画面都要糊一下，发多少又是对面说了算。没说过「准备好了」的不理。
    func testThePageCanAskForAKeyframeButIsAnsweredAtMostOncePerSecond() async throws {
        let clock = ManualClock()
        let harness = makeSession(clock: clock)
        let ask = #"{"type":"keyframe"}"#
        harness.channel.push(ask)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(harness.inputs.keyframeRequests, 0, "还没说准备好：不理")

        try await ready(harness, decoder: "mse")
        XCTAssertEqual(harness.inputs.keyframeRequests, 1, "ready 时那一次")
        harness.channel.push(ask)
        try await waitUntil("页面要的：应") { harness.inputs.keyframeRequests == 2 }
        harness.channel.push(ask)
        harness.channel.push(ask)
        clock.advance(milliseconds: 999)
        harness.channel.push(ask)
        // 用一条问候当栅栏：它的回话到了，前面那几条要关键帧的也都处理过了。
        harness.channel.push(#"{"type":"ping","t0":1}"#)
        try await waitUntil("前面几条都处理过了") { await harness.session.pongsSent == 1 }
        XCTAssertEqual(harness.inputs.keyframeRequests, 2, "一秒里再要的不应")

        clock.advance(milliseconds: 1)
        harness.channel.push(ask)
        try await waitUntil("过了一秒：再应一次") { harness.inputs.keyframeRequests == 3 }
        let account = await harness.session.account
        XCTAssertEqual(account.viewerKeyframesAsked, 2, "应了两次（ready 的那一次不算在这里）")
        await harness.finish()
    }

    func testWebCodecsPathNeverRequestsPeriodicKeyframes() async throws {
        let harness = makeSession(fps: 30)
        try await ready(harness, decoder: "webcodecs")
        try await harness.send(F.video(F.keyframe64x48, keyframe: true))
        for _ in 0..<400 { try await harness.send(F.video(F.annexB([F.delta]), keyframe: false)) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(harness.inputs.keyframeRequests, 1, "WebCodecs 不缓冲，不需要限 GOP")
        await harness.finish()
    }

    func testMseTellsViewerWhenStreamIsH265() async throws {
        let harness = makeSession()
        try await ready(harness, decoder: "mse")
        let hevcKey = F.annexB([
            Data([0x40, 0x01, 0x0C]), Data([0x42, 0x01, 0x01]), Data([0x44, 0x01, 0xC1]),
            Data([0x28, 0x01, 0xAF]),
        ])
        try await harness.send(F.video(hevcKey, keyframe: true, codec: .h265))
        try await harness.send(F.video(hevcKey, keyframe: true, codec: .h265))
        XCTAssertTrue(harness.channel.media.isEmpty, "MSE 回退只会复用 H.264，不能把 H.265 当 H.264 打包")
        let notices = harness.channel.texts.filter { $0["type"] as? String == "notice" }
        XCTAssertEqual(notices.count, 1, "只提示一次")
        XCTAssertEqual(notices.first?["code"] as? String, "mse-h264-only")
        await harness.finish()
    }
}
