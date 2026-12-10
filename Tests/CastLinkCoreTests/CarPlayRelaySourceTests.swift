import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// `CarPlayRelaySource`：把别的源的画面经虚拟手机（开流单独发参数集，关键帧剥掉参数集以把下游补齐逻辑测严）
/// 送进产品的 CarPlay 接收端，再把接收端交出来的交给下游。预览工具拿它在真车机上验「接收端给关键帧补参数集」，
/// 所以它自己先得对：送进去的确实是不带参数集的关键帧，交出来的确实是接收端补过的；对照的那一档确实又剥掉了。
final class CarPlayRelaySourceTests: XCTestCase {
    private static let startCode = Data([0, 0, 0, 1])
    private static let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private static let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    private static let parameterSets = startCode + sps + startCode + pps

    private static func keyframe(_ tag: UInt8, sps: Data = sps) -> Data {
        startCode + sps + startCode + pps + startCode + Data([0x65, 0x88, tag])
    }

    private static func bareKeyframe(_ tag: UInt8) -> Data { startCode + Data([0x65, 0x88, tag]) }
    private static func delta(_ tag: UInt8) -> Data { startCode + Data([0x41, 0x9A, tag]) }

    /// 里面的源：用例一帧一帧往里放，记下它收到的输入。
    private final class Inner: ProjectionSource, @unchecked Sendable {
        let id = SourceID("test.inner")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 4096, maxHeight: 4096, maxFPS: 60, providesAudio: true)
        private let lock = NSLock()
        private var continuation: AsyncStream<MediaFrame>.Continuation?
        private var inputs: [String] = []
        private var stops = 0
        private var displays: [SourceDisplay] = []
        private var listener: (@Sendable (SourceActivity) -> Void)?

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            let (stream, continuation) = AsyncStream<MediaFrame>.makeStream()
            lock.withLock { self.continuation = continuation }
            return stream
        }

        func inject(_ event: InputEvent) async {
            let name: String
            switch event {
            case .keyframeRequest: name = "keyframeRequest"
            case .touch: name = "touch"
            default: name = "other"
            }
            lock.withLock { inputs.append(name) }
        }

        func stop() async {
            lock.withLock { stops += 1 }
            current?.finish()
        }

        func video(_ annexB: Data, keyframe: Bool) {
            current?.yield(.video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: keyframe)))
        }

        func yield(_ frame: MediaFrame) { current?.yield(frame) }
        func finish() { current?.finish() }

        /// 先把帧流的那一头取出来，出了锁再往里放东西。
        private var current: AsyncStream<MediaFrame>.Continuation? { lock.withLock { continuation } }

        var received: [String] { lock.withLock { inputs } }
        var stopCount: Int { lock.withLock { stops } }

        // 包着它的源该转过来的那几样。
        func endingBeforeFirstPicture() async -> ContentSourceEnding? { .phoneDidNotConnect }
        func endingAfterPicture() async -> ContentSourceInterruption? { .phoneDidNotReturn }
        func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
            lock.withLock { listener = onChange }
        }
        func useDisplay(_ display: SourceDisplay) { lock.withLock { displays.append(display) } }

        var givenDisplays: [SourceDisplay] { lock.withLock { displays } }
        /// 里面的源说自己在忙什么（听的人是外面登记的那一个）。
        func report(_ activity: SourceActivity) { lock.withLock { listener }?(activity) }
    }

    /// 记下听到的每一份「源在忙什么」。
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var activities: [SourceActivity] = []
        func add(_ activity: SourceActivity) { lock.withLock { activities.append(activity) } }
        var all: [SourceActivity] { lock.withLock { activities } }
    }

    /// 这个源自己说的那几句，按先后。
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    /// 「到哪一刻为止挂过的闹钟算旧的」：每拨一次钟之前挪到此刻。拨钟之前等的是这个记号之后新挂的那只闹钟
    /// （`VirtualClock.newTimer`），不是钟上碰巧有一只还剩这么久的。
    private final class StepMark: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var mark: Int {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private struct TimerNeverArmed: Error {}

    private struct Rig {
        let clock = VirtualClock()
        let steps = StepMark()
        let notes = RecordingNotes()
        let inner = Inner()
        let lines = Lines()
        let relay: CarPlayRelaySource
        let env: RuntimeEnv

        init(bareOutput: Bool = false, microphone: CarPlayRelaySource.MicrophonePlan? = nil) {
            let lines = self.lines
            relay = CarPlayRelaySource(inner: inner, bareOutput: bareOutput, microphone: microphone) {
                lines.add($0)
            }
            // 外面的环境里没有手机和接收端之间的那条路——它在这个源里面，自己带。
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes)
        }

        func start() async throws -> TimedStream<MediaFrame> {
            TimedStream(try await relay.start(prefer: .hd1080p30, env: env))
        }
    }

    /// 从交出来的帧流里取接下来的 `count` 帧画面（限时：等不到就失败，不一直挂着）。
    private func take(
        _ count: Int, from output: TimedStream<MediaFrame>, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> [Data] {
        var frames: [Data] = []
        while frames.count < count,
            let frame = try await output.next(
                "第 \(frames.count + 1) 帧画面（共要 \(count) 帧）", file: file, line: line)
        {
            if case .video(let video) = frame { frames.append(video.annexB) }
        }
        return frames
    }

    // MARK: 麦克风

    /// 上层听到的「要 / 不要」，按先后写成 `-`、`16000`。
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var heard: [String] = []
        private var ended = false
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<MicrophoneRequest?>) {
            let task = Task { [weak self] in
                for await request in stream { self?.note(request.map { "\($0.sampleRate)" } ?? "-") }
                self?.note(nil)
            }
            lock.withLock { self.task = task }
        }

        private func note(_ value: String?) {
            lock.withLock {
                if let value { heard.append(value) } else { ended = true }
            }
        }

        var trace: [String] { lock.withLock { heard } }
        var streamEnded: Bool { lock.withLock { ended } }
        func stop() { lock.withLock { task }?.cancel() }
    }

    /// 手机那头收到的每一块声音（小端 PCM）。
    private final class Sound: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [Data] = []
        func add(_ chunk: Data) { lock.withLock { chunks.append(chunk) } }
        var all: [Data] { lock.withLock { chunks } }
    }

    /// 20 毫秒的一块（单声道、16 位小端）：头一个采样是记号，整块的幅度是 `level`。
    private static func chunk(_ mark: Int, rate: Int = 16000, level: Int16 = 0) -> Data {
        var pcm = Data(capacity: rate / 50 * 2)
        for index in 0..<(rate / 50) {
            let wave = UInt16(bitPattern: index % 2 == 0 ? level : -level)
            let sample = index == 0 ? UInt16(truncatingIfNeeded: mark) : wave
            pcm.append(UInt8(sample & 0xFF))
            pcm.append(UInt8(sample >> 8))
        }
        return pcm
    }

    /// 交一块，等它到手机那头（最多等一小会儿：手机的声音连接在接收端那头坐下之前交的没处送，等不到）。
    /// 一次只有一块在路上，所以不会因为排不下被挤掉。
    private func deliver(
        _ pcm: Data, rate: Int = 16000, to relay: CarPlayRelaySource, heard: Sound
    ) async -> Bool {
        let before = heard.all.count
        relay.deliverMicrophoneAudio(MicrophoneAudio(sampleRate: rate, pcm: pcm))
        for _ in 0..<100 {
            if heard.all.count > before { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return false
    }

    /// 等这个源里那出戏排上了下一个钟点（上一次这样拨钟之后新挂的、还剩 `span` 的那只），再把钟拨过去。
    private func advance(
        _ rig: Rig, by span: TimeSpan, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        guard await rig.clock.newTimer(since: rig.steps.mark, lasting: span) else {
            XCTFail("\(what)：钟点没排上（挂着的：\(rig.clock.pendingDelays)）", file: file, line: line)
            throw TimerNeverArmed()
        }
        rig.steps.mark = rig.clock.scheduledCount
        rig.clock.advance(by: span)
    }

    /// 虚拟手机照安排向车要麦克风的声音：上层从这个源上听到「要」（是里面那台接收端认出来的）；上层交来的
    /// 声音手机收得到，先后不乱、内容是交去的；到点手机说不要，上层听到「不要」，这个源报一句收到了多少。
    func testTheVirtualPhoneAsksForTheMicrophoneOnScheduleAndHearsWhatIsDelivered() async throws {
        let sound = Sound()
        // 钟点取 11 秒、13 秒：接收端自己的钟点（追关键帧的 0.25 / 1 / 2 / 3 秒）里没有这两个数，等「排上了」
        // 的时候不会认错（撑开空当跑的时候认错过一次）。
        let rig = Rig(
            microphone: .init(
                audioType: "telephony", sampleRate: 16000, after: .seconds(11), duration: .seconds(13),
                onAudio: { sound.add($0) }))
        let output = try await rig.start()
        let requests = Requests(rig.relay.microphoneRequests())
        rig.inner.video(Self.keyframe(1), keyframe: true)
        _ = try await take(1, from: output)
        try await waitUntil("手机还没要") { requests.trace == ["-"] }

        try await advance(rig, by: .seconds(11), "打通之后到点")
        try await waitUntil("手机要了，上层听到") { requests.trace == ["-", "16000"] }

        // 一块一块交，直到手机收到 5 块（它的声音连接在接收端那头坐下之前交的没处送）。
        var delivered: [Data] = []
        let deadline = Date().addingTimeInterval(30)
        while sound.all.count < 5, Date() < deadline {
            let pcm = Self.chunk(1000 + delivered.count, level: 8192)
            delivered.append(pcm)
            _ = await deliver(pcm, to: rig.relay, heard: sound)
        }
        XCTAssertGreaterThanOrEqual(sound.all.count, 5, "交了 \(delivered.count) 块")
        let start = try XCTUnwrap(delivered.firstIndex(of: try XCTUnwrap(sound.all.first)))
        // 机器很忙时最后交的那一块可能还在路上：等齐了再比。
        let expected = Array(delivered[start...])
        try await waitUntil("坐下之后交的每一块都到了") { sound.all.count == expected.count }
        XCTAssertEqual(sound.all, expected, "先后不乱、内容是交去的")
        let lines = rig.lines

        try await advance(rig, by: .seconds(13), "要够了")
        try await waitUntil("手机不要了，上层听到") { requests.trace == ["-", "16000", "-"] }
        try await waitUntil("这个源报了数") { lines.all.contains { $0.contains("手机不要麦克风了（第 1 轮）") } }
        let asked = try XCTUnwrap(lines.all.first { $0.contains("手机向车要麦克风的声音（第 1 轮）") })
        XCTAssertTrue(asked.contains("telephony") && asked.contains("16000 Hz"), asked)
        let report = try XCTUnwrap(lines.all.first { $0.contains("手机不要麦克风了（第 1 轮）") })
        let count = sound.all.count
        XCTAssertTrue(report.contains("收到 \(count) 包"), report)
        XCTAssertTrue(report.contains("序号断 0 次、时刻跳 0 次、块长不对 0 包、拆不开 0 包"), report)
        // 方波、幅度 8192（满幅的四分之一）：均方根和峰值都在 −12 dBFS 上下。
        XCTAssertTrue(report.contains("均方根 -12.") && report.contains("峰值 -12.0 dBFS"), report)

        requests.stop()
        await rig.relay.stop()
    }

    /// 安排了「隔一会儿再要一轮」：手机到点再要，上层又听到「要」。里面的源换了参数集、手机挂断重拨之后，
    /// 那出戏从头演——旧的那一出确实收了，不会到点去替新的一通说「不要」。
    func testTheMicrophonePlanRepeatsAndStartsOverWhenThePhoneCallsAgain() async throws {
        // 钟点取 11 / 7 / 13 秒：接收端自己的钟点（追关键帧的 0.25 / 1 / 2 / 3 秒）里没有这几个数，好认。
        let rig = Rig(
            microphone: .init(
                sampleRate: 24000, after: .seconds(11), duration: .seconds(7), again: .seconds(13)))
        let output = try await rig.start()
        let requests = Requests(rig.relay.microphoneRequests())
        rig.inner.video(Self.keyframe(1), keyframe: true)
        _ = try await take(1, from: output)
        try await waitUntil("手机还没要") { requests.trace == ["-"] }

        try await advance(rig, by: .seconds(11), "第一轮：打通之后到点")
        try await waitUntil("第一轮要了") { requests.trace == ["-", "24000"] }
        try await advance(rig, by: .seconds(7), "第一轮：要了七秒")
        try await waitUntil("第一轮不要了") { requests.trace == ["-", "24000", "-"] }
        try await advance(rig, by: .seconds(13), "隔十三秒")
        try await waitUntil("第二轮要了") { requests.trace == ["-", "24000", "-", "24000"] }
        // 这个源自己那一句是手机那头要完了才说的，比上层听到「要」晚一步：等它，不当场数。
        let lines = rig.lines
        try await waitUntil("这个源说了第二轮") {
            lines.all.contains { $0.contains("手机向车要麦克风的声音（第 2 轮）") }
        }
        let clock = rig.clock
        let secondRound = await clock.newTimer(since: rig.steps.mark, lasting: .seconds(7))
        XCTAssertTrue(secondRound, "第二轮的「要七秒」排上了（挂着的：\(clock.pendingDelays)）")

        // 参数集换了：手机挂断重拨。正要着的跟着挂断收掉（上层听到不要），新的一通里从头演。
        let newSPS = Data([0x67, 0x42, 0x00, 0x28, 0xCD])
        rig.inner.video(Self.keyframe(2, sps: newSPS), keyframe: true)
        _ = try await take(1, from: output)
        try await waitUntil("挂断了：不要") { requests.trace == ["-", "24000", "-", "24000", "-"] }
        XCTAssertFalse(clock.pendingDelays.contains(.seconds(7)), "旧的那一出收了：它那个钟点撤掉了")
        XCTAssertTrue(lines.all.contains { $0.contains("（第 2 轮，到挂断为止）") })
        try await advance(rig, by: .seconds(11), "新的一通：打通之后到点")
        try await waitUntil("新的一通里又要了") { requests.trace.last == "24000" }
        try await waitUntil("这个源又说了一次第一轮") {
            lines.all.filter { $0.contains("手机向车要麦克风的声音（第 1 轮）") }.count == 2
        }
        let newCall = await clock.newTimer(since: rig.steps.mark, lasting: .seconds(7))
        XCTAssertTrue(newCall, "新的一通的「要七秒」排上了（挂着的：\(clock.pendingDelays)）")
        XCTAssertEqual(clock.pendingDelays.filter { $0 == .seconds(7) }.count, 1, "只有新的这一出在数钟点")
        XCTAssertFalse(lines.all.contains { $0.contains("手机不要麦克风了（第 2 轮）") }, "旧的那一出没有接着演")

        requests.stop()
        await rig.relay.stop()
    }

    /// 手机那头的账：包数、先后断没断、时刻跳没跳、块长对不对、拆不拆得开、声音多大。
    func testThePhoneSideTallyNoticesGapsJumpsOddSizesAndMeasuresLoudness() {
        /// 一包：线上是 16 位大端，整包都是 `level`。
        func packet(_ sequence: UInt16, at timestamp: UInt32, samples: Int = 320, level: Int16 = 0)
            -> PhoneMicrophoneInlet.Packet
        {
            var payload = Data(capacity: samples * 2)
            let bits = UInt16(bitPattern: level)
            for _ in 0..<samples {
                payload.append(UInt8(bits >> 8))
                payload.append(UInt8(bits & 0xFF))
            }
            return PhoneMicrophoneInlet.Packet(
                payloadType: 100, sequence: sequence, timestamp: timestamp, counter: UInt64(sequence),
                payload: payload)
        }

        let clean = "序号断 0 次、时刻跳 0 次、块长不对 0 包、拆不开 0 包"
        // 整整齐齐的三包，一点声音没有。
        let quiet = CarPlayRelaySource.MicrophoneTally(sampleRate: 16000)
        quiet.note(packet(0, at: 0))
        quiet.note(packet(1, at: 320))
        quiet.note(packet(2, at: 640))
        XCTAssertEqual(quiet.summary, "收到 3 包（0.06 秒的声音），\(clean)；音量 均方根 无声、峰值 无声")

        // 序号绕回去（65535 → 0）、时刻绕回去都不算断；半幅的声音是 −6.0 dBFS。
        let wrapping = CarPlayRelaySource.MicrophoneTally(sampleRate: 16000)
        wrapping.note(packet(65535, at: UInt32.max - 319, level: 16384))
        wrapping.note(packet(0, at: 0, level: -16384))
        XCTAssertEqual(
            wrapping.summary, "收到 2 包（0.04 秒的声音），\(clean)；音量 均方根 -6.0 dBFS、峰值 -6.0 dBFS")

        // 各出一次毛病：少了一包（序号、时刻都跳）、时刻单独跳、块长不对、拆不开。响的只有最后那半包
        // （幅度是满幅的四分之一，占全部采样的七分之一）：均方根 −12.0 − 8.5 = −20.5 dBFS。
        let rough = CarPlayRelaySource.MicrophoneTally(sampleRate: 16000)
        rough.note(packet(0, at: 0))
        rough.note(packet(2, at: 640))
        rough.note(packet(3, at: 1000))
        rough.note(packet(4, at: 1320, samples: 160, level: 8192))
        rough.note(nil)
        let flaws = "序号断 1 次、时刻跳 2 次、块长不对 1 包、拆不开 1 包"
        XCTAssertEqual(
            rough.summary, "收到 4 包（0.07 秒的声音），\(flaws)；音量 均方根 -20.5 dBFS、峰值 -12.0 dBFS")

        // 一包都没有：不报音量。
        let empty = CarPlayRelaySource.MicrophoneTally(sampleRate: 24000)
        XCTAssertEqual(empty.summary, "收到 0 包（0.00 秒的声音），\(clean)")
    }

    /// 没安排的话手机不要：上层听到的一直是「不要」。还没启动时问，答一声「不要」就结束。
    func testWithoutAPlanNobodyAsksAndBeforeStartTheAnswerIsNo() async throws {
        let rig = Rig()
        let early = Requests(rig.relay.microphoneRequests())
        try await waitUntil("没启动：不要，流结束") { early.trace == ["-"] && early.streamEnded }
        rig.relay.deliverMicrophoneAudio(MicrophoneAudio(sampleRate: 16000, pcm: Self.chunk(1)))

        let output = try await rig.start()
        let requests = Requests(rig.relay.microphoneRequests())
        rig.inner.video(Self.keyframe(1), keyframe: true)
        _ = try await take(1, from: output)
        try await waitUntil("启动了：不要，流不结束") { requests.trace == ["-"] }
        XCTAssertFalse(requests.streamEnded)
        rig.relay.deliverMicrophoneAudio(MicrophoneAudio(sampleRate: 16000, pcm: Self.chunk(2)))
        XCTAssertFalse(rig.lines.all.contains { $0.contains("麦克风") })

        requests.stop()
        await rig.relay.stop()
    }

    // MARK: 交出来的是什么样子

    /// 里面的源每个关键帧都自带参数集。交出来的：每个关键帧前面都有参数集——是产品的接收端补的（经它的手都
    /// 记了一笔），增量帧原样；开流时单独来的那份参数集不成帧（它不是画面）。
    func testKeyframesComeOutWithParameterSetsPutBackByTheReceiver() async throws {
        let rig = Rig()
        let output = try await rig.start()
        rig.inner.video(Self.keyframe(1), keyframe: true)
        rig.inner.video(Self.delta(2), keyframe: false)
        rig.inner.video(Self.keyframe(3), keyframe: true)

        let frames = try await take(3, from: output)
        XCTAssertEqual(
            frames,
            [
                Self.parameterSets + Self.bareKeyframe(1), Self.delta(2),
                Self.parameterSets + Self.bareKeyframe(3),
            ])
        // 确实走了产品的接收端：它那头记了通话开始、画面连上；头一帧画面是不带参数集的关键帧（手机剥掉了）。
        let events = rig.notes.notes(about: "carplay.receiver").compactMap { $0["event"] }
        XCTAssertEqual(Array(events.prefix(1)), ["callStarted"])
        XCTAssertTrue(events.contains("videoStarted"))
        let firstPicture = rig.notes.notes(about: "carplay.receiver.video").first {
            $0["event"] == "firstPicture"
        }
        XCTAssertEqual(firstPicture?["kind"], "keyframe", "送进接收端的关键帧不带参数集")
        await rig.relay.stop()
    }

    /// 对照的那一档：交出来的是手机发来的样子——参数集单独成一帧（只一次，没换就不再交），关键帧是裸的
    /// （接收端补上的参数集在交出来之前又剥掉）。
    func testTheBareVariantStripsWhatTheReceiverPutBack() async throws {
        let rig = Rig(bareOutput: true)
        let output = try await rig.start()
        rig.inner.video(Self.keyframe(1), keyframe: true)
        rig.inner.video(Self.delta(2), keyframe: false)
        rig.inner.video(Self.keyframe(3), keyframe: true)

        let frames = try await take(4, from: output)
        XCTAssertEqual(
            frames, [Self.parameterSets, Self.bareKeyframe(1), Self.delta(2), Self.bareKeyframe(3)])
        await rig.relay.stop()
    }

    /// 还没见过参数集就来的帧（里面的源从增量帧开始）不送：接收端解不了。见到带参数集的关键帧才打电话。
    func testFramesBeforeAnyParameterSetsAreSkipped() async throws {
        let rig = Rig()
        let output = try await rig.start()
        rig.inner.video(Self.delta(9), keyframe: false)
        rig.inner.video(Self.bareKeyframe(8), keyframe: true)
        rig.inner.video(Self.keyframe(1), keyframe: true)
        rig.inner.video(Self.delta(2), keyframe: false)

        let frames = try await take(2, from: output)
        XCTAssertEqual(frames, [Self.parameterSets + Self.bareKeyframe(1), Self.delta(2)])
        await rig.relay.stop()
    }

    /// 里面的源换了参数集（换了尺寸）：手机挂断重拨，新的一通用新的参数集。
    func testAChangeOfParameterSetsMakesThePhoneCallAgain() async throws {
        let rig = Rig()
        let output = try await rig.start()
        rig.inner.video(Self.keyframe(1), keyframe: true)
        var frames = try await take(1, from: output)
        XCTAssertEqual(frames, [Self.parameterSets + Self.bareKeyframe(1)])

        let newSPS = Data([0x67, 0x42, 0x00, 0x28, 0xCD])
        let newSets = Self.startCode + newSPS + Self.startCode + Self.pps
        rig.inner.video(Self.keyframe(2, sps: newSPS), keyframe: true)
        rig.inner.video(Self.delta(3), keyframe: false)
        frames = try await take(2, from: output)
        XCTAssertEqual(frames, [newSets + Self.bareKeyframe(2), Self.delta(3)])
        let notes = rig.notes
        try await waitUntil("接收端那头是第二通了") {
            notes.notes(about: "carplay.receiver").contains {
                $0["event"] == "callStarted" && $0["call"] == "2"
            }
        }
        await rig.relay.stop()
    }

    /// 声音这些不经过手机，原样交出来。
    func testAudioPassesStraightThrough() async throws {
        let rig = Rig()
        let output = try await rig.start()
        let audio = AudioFrame(
            encoding: .pcm, payload: Data([1, 2, 3, 4]), ptsNanos: 5, sampleRate: 48000, channels: 2)
        rig.inner.yield(.audio(audio))
        guard case .audio(let got)? = try await output.next("那一包声音") else {
            return XCTFail("应当先拿到那一包声音")
        }
        XCTAssertEqual(got.payload, audio.payload)
        await rig.relay.stop()
    }

    // MARK: 要关键帧

    /// 下游要关键帧走的是接收端那条路：事件通道上向手机要，手机收到才向里面的源要。上一次要的还没出来之前，
    /// 接收端每秒再要一次也不重复转给里面的源（它出关键帧靠重启编码器，一秒一次会一直在重启）；
    /// 关键帧出来之后再有人要，才转下一次。别的输入直接给里面的源。
    func testAKeyframeRequestReachesTheInnerSourceOnceUntilAKeyframeComesOut() async throws {
        let rig = Rig()
        let output = try await rig.start()
        rig.inner.video(Self.keyframe(1), keyframe: true)
        rig.inner.video(Self.delta(2), keyframe: false)
        _ = try await take(2, from: output)

        // 关键帧刚到的一秒里要的先不发（`KeyframeChaser`）：把这一秒拨过去，要的这一次才是当场发的。
        rig.clock.advance(by: .seconds(1))
        var mark = rig.clock.scheduledCount
        await rig.relay.inject(.keyframeRequest)
        let inner = rig.inner
        try await waitUntil("里面的源收到一次关键帧请求") { inner.received == ["keyframeRequest"] }

        // 关键帧一直不来：接收端每秒再要一次，手机每次都收到，但不重复转给里面的源。
        let clock = rig.clock
        for _ in 0..<3 {
            // 每一拍等的是上一拍之后新挂的那一只：这个源里别的定时器碰巧也剩一秒的不算。
            let chasing = await clock.newTimer(since: mark, lasting: .seconds(1))
            XCTAssertTrue(chasing, "接收端追关键帧的定时器挂上了（挂着的：\(clock.pendingDelays)）")
            mark = clock.scheduledCount
            clock.advance(by: .seconds(1))
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(inner.received, ["keyframeRequest"], "上一次要的还没出来，不重复要")

        // 关键帧出来了（接收端不再追）；之后再有人要，转下一次。
        rig.inner.video(Self.keyframe(3), keyframe: true)
        let afterKeyframe = try await take(1, from: output)
        XCTAssertEqual(afterKeyframe, [Self.parameterSets + Self.bareKeyframe(3)])
        clock.advance(by: .seconds(1))
        await rig.relay.inject(.keyframeRequest)
        try await waitUntil("关键帧出来之后的请求照转") { inner.received == ["keyframeRequest", "keyframeRequest"] }

        await rig.relay.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5))))
        XCTAssertEqual(inner.received.last, "touch", "别的输入里面的源照旧收到")
        await rig.relay.stop()
    }

    /// 触控和产品里一样走接收端那条路（派槽、编成 HID 报告、经事件通道发到手机），同时原样给里面的源一份。
    /// 不走的话，预览工具对着真车机点屏幕，点的那几下到不了接收端：真车机的触控一遍都没经过产品的那一段，
    /// 喊停时也没有触控的那一笔账（测试台上撞到过：亿连那头记着 5 次按下，接收端这头一笔没有）。
    /// 摆的是真车机三指同按时的编号：0、1、2 号手指，2 号没处放。
    func testTouchesGoThroughTheReceiverAsInTheProductAndStillReachTheInnerSource() async throws {
        let rig = Rig()
        let output = try await rig.start()
        rig.inner.video(Self.keyframe(1), keyframe: true)
        _ = try await take(1, from: output)
        // 画面出来了不等于事件通道挂上了（接收端那头是两条各走各的路）。通道挂上的那一下手指状态要清一遍、
        // 排着的报告补发：三根手指按到一半撞上它，后面那三下抬起每一下都会多报一份「都没按着」，手机收到的
        // 就不是 4 份（四路挤着、旁边还编着东西时撞到过一遍：5 份）。等开场那条昼夜到了手机再按。
        let relay = rig.relay
        try await waitUntil("事件通道的开场到了手机") { relay.phoneNightModes >= 1 }

        let point = NormalizedPoint(x: 0.5, y: 0.5)
        for finger in 0...2 {
            await rig.relay.inject(.touch(TouchEvent(phase: .began, point: point, pointerID: finger)))
        }
        for finger in 0...2 {
            await rig.relay.inject(.touch(TouchEvent(phase: .ended, point: point, pointerID: finger)))
        }
        XCTAssertEqual(rig.inner.received, Array(repeating: "touch", count: 6), "里面的源照旧每一下都收到")
        // 0、1 号各按下、抬起一份；2 号没处放、一份都不发。
        try await waitUntil("手机收到 4 份触控报告（此刻 \(relay.phoneHIDReports) 份）") { relay.phoneHIDReports == 4 }

        await rig.relay.stop()
        let totals = rig.notes.notes(about: "carplay.receiver.touch.totals").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }
        }
        XCTAssertEqual(
            totals,
            [
                [
                    "fingers=2", "reseated=0", "turnedAway=1", "together=1", "togetherMoves=0",
                    "spanChanged=0", "spanFrom=0", "spanTo=0",
                ]
            ],
            "接收端派过槽：两根坐上（同时按着过一回，按在同一处、相距 0 个像素）、一根没处放")
        XCTAssertEqual(relay.phoneHIDReports, 4, "没处放的那一根抬起也不发")
        let lines = rig.lines
        XCTAssertTrue(lines.all.contains { $0.contains("收到 4 份 HID 报告") }, "收场时说一句：\(lines.all)")
    }

    // MARK: 收场

    /// 喊停：里面的源也停，交出来的帧流读到头。里面的源自己放完了，帧流也到头。
    func testStoppingStopsTheInnerSourceAndEndsTheStream() async throws {
        let rig = Rig()
        let output = try await rig.start()
        rig.inner.video(Self.keyframe(1), keyframe: true)
        _ = try await take(1, from: output)
        await rig.relay.stop()
        XCTAssertEqual(rig.inner.stopCount, 1)
        let ended = try await output.next("喊停之后帧流到头")
        XCTAssertNil(ended, "喊停之后帧流到头")

        let finished = Rig()
        let stream = try await finished.start()
        finished.inner.video(Self.keyframe(1), keyframe: true)
        _ = try await take(1, from: stream)
        finished.inner.finish()
        let last = try await stream.next("里面的源放完之后帧流到头")
        XCTAssertNil(last, "里面的源放完了，帧流也到头")
        await finished.relay.stop()
    }

    // MARK: 包着别的源的源要转的那几样

    /// 为什么结束、源在忙什么，问的是里面真正出画面的那个源；显示设定转给它，同时里面那台真的接收端也照它
    /// 报给（虚拟）手机——记录里的 `carplay.receiver.display` 就是报出去的那一份。不转的话用到的是协议的默认
    /// 实现：没有原因、没人听、不理会。
    func testWhatAWrappingSourceMustPassOnReachesTheInnerSourceAndTheReceiver() async throws {
        let rig = Rig()
        let before = await rig.relay.endingBeforeFirstPicture()
        let after = await rig.relay.endingAfterPicture()
        XCTAssertEqual(before, .phoneDidNotConnect)
        XCTAssertEqual(after, .phoneDidNotReturn)

        let heard = Heard()
        rig.relay.observeActivity { heard.add($0) }
        var busy = SourceActivity()
        busy.isRecallingPhone = true
        rig.inner.report(busy)
        XCTAssertEqual(heard.all, [busy], "里面的源说的，外面登记的人听得到")

        let display = SourceDisplay(physicalWidthMM: 241, physicalHeightMM: 136)
        rig.relay.useDisplay(display)
        XCTAssertEqual(rig.inner.givenDisplays, [display], "显示设定转给了里面的源")
        let output = try await rig.start()
        rig.inner.video(Self.keyframe(1), keyframe: true)
        _ = try await take(1, from: output)
        let declared = rig.notes.notes(about: "carplay.receiver.display").map { note in
            note.fields.filter { ["pixels", "widthMM", "heightMM"].contains($0.name) }
                .map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(Set(declared), ["pixels=1920x1080 widthMM=241 heightMM=136"], "接收端照给的设定报给手机")
        await rig.relay.stop()

        // 没给过显示设定：照旧报默认的 200 毫米。
        let plain = Rig()
        let stream = try await plain.start()
        plain.inner.video(Self.keyframe(1), keyframe: true)
        _ = try await take(1, from: stream)
        let usual = plain.notes.notes(about: "carplay.receiver.display").compactMap { note in
            note.fields.first { $0.name == "widthMM" }?.value
        }
        XCTAssertEqual(Set(usual), ["200"])
        await plain.relay.stop()
    }

    // MARK: 切单元

    func testSplittingAnnexBIntoUnits() {
        let three = Data([0, 0, 1])
        XCTAssertEqual(
            CarPlayRelaySource.units(
                in: Self.startCode + Self.sps + three + Self.pps + Self.startCode + Data([0x65, 1])),
            [Self.sps, Self.pps, Data([0x65, 1])], "三字节、四字节的起始码都认")
        XCTAssertEqual(CarPlayRelaySource.units(in: Data()), [])
        XCTAssertEqual(CarPlayRelaySource.units(in: Data([1, 2, 3])), [], "没有起始码就没有单元")
        XCTAssertEqual(CarPlayRelaySource.units(in: Self.startCode), [], "起始码后面什么都没有")
        XCTAssertEqual(
            CarPlayRelaySource.units(in: Self.startCode + Data([0x41]) + Self.startCode), [Data([0x41])])
    }
}
