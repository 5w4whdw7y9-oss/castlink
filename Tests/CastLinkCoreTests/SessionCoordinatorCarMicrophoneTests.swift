import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 麦克风那条反着走的路，编排器接**真的亿连宿**、对虚拟车机：内容源说要，车机被请去录；车机照真接收端的
/// 样子每包 30 毫秒地送，到内容源手里是整 20 毫秒一块、采样一个不差；要 24 kHz 时车机录的是 48 kHz、宿抽
/// 一半；会话断了重连，新会话自己再请车机录；停录的消息谁发——内容源说不要了是编排器叫宿发，用户点停止是
/// 宿收尾时自己发。
///
/// 车机送的是一个 1 kHz、幅度 8000 的正弦（`VirtualEasyConnCar.microphoneSample`）。时间走虚拟时钟。
final class SessionCoordinatorCarMicrophoneTests: XCTestCase {
    /// 会说「要 / 不要麦克风」的源：画面一帧不出（车机一直在拉），只记收到了哪些块。
    private final class WishingSource: ProjectionSource, @unchecked Sendable {
        let id = SourceID("manual.car.microphone")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 4096, maxHeight: 4096, maxFPS: 60, providesAudio: false)
        private let lock = NSLock()
        private var continuation: AsyncStream<MediaFrame>.Continuation?
        private var received: [MicrophoneAudio] = []
        private let wish = StateBroadcast<MicrophoneRequest?>(initial: .some(nil))

        var delivered: [MicrophoneAudio] { lock.withLock { received } }
        /// 此刻有没有人订着「要 / 不要」（会话建好、看守任务起来之后才有）。
        var isBeingWatched: Bool { wish.subscriberCount > 0 }

        func want(_ sampleRate: Int) { wish.send(MicrophoneRequest(sampleRate: sampleRate)) }
        func release() { wish.send(nil) }

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            AsyncStream { made in lock.withLock { continuation = made } }
        }

        func inject(_ event: InputEvent) async {}
        func stop() async {}
        func microphoneRequests() -> AsyncStream<MicrophoneRequest?> { wish.subscribe() }

        func deliverMicrophoneAudio(_ audio: MicrophoneAudio) {
            lock.withLock { received.append(audio) }
        }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var interrupted = 0

        func note(_ event: SessionEvent) {
            if case .interrupted = event { lock.withLock { interrupted += 1 } }
        }

        var interruptedCount: Int { lock.withLock { interrupted } }
    }

    private struct Rig {
        /// 车机每次被请去录就送这么多包（30 毫秒一包）。不超过宿的流留得住的 8 包：这里不看丢包。
        static let packetsPerRequest = 6

        let clock = VirtualClock()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        let notes = RecordingNotes()
        // 判活看门狗、留着晚点关都挂在这个钟上，这里的重连靠一点一点拨钟推过去，所以都关掉。
        let sink = EasyConnReverseSink(audioCushion: nil, livenessTimeout: nil, lateCloseLimit: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))
        let source = WishingSource()
        let log = Log()

        init() {
            car = VirtualEasyConnCar(
                pullCount: 1_000_000, reconnectable: true, microphonePackets: Self.packetsPerRequest)
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes)
            car.start(env: env)
        }

        func cast() -> Task<Void, any Error> {
            let (source, sink, peer, env, log) = (source, sink, peer, env, log)
            return Task {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, relaysMicrophone: true,
                    onEvent: { log.note($0) })
            }
        }

        func stop(_ casting: Task<Void, any Error>) async throws {
            casting.cancel()
            _ = try await withTimeout("停止投屏", seconds: 10) { await casting.result }
        }

        /// 车机被请去录的采样率，按先后。
        func carAsked(_ expected: [Int], _ what: String) async throws {
            let car = self.car
            try await waitUntil(what, timeoutSeconds: 10) { await car.mirror.microphoneRequests == expected }
        }

        func delivered(_ count: Int, _ what: String) async throws {
            let source = self.source
            try await waitUntil(what, timeoutSeconds: 10) { source.delivered.count == count }
        }

        /// 编排器记的那几笔，写成 `started rate=16000` 这样。
        var coordinatorNotes: [String] {
            notes.notes(about: "session.microphone").map { note in
                note.fields.map { $0.name == "state" ? $0.value : "\($0.name)=\($0.value)" }
                    .joined(separator: " ")
            }
        }

        /// 宿自己记的开和停（`easyconn.mic`）。
        var sinkStates: [String] { notes.notes(about: "easyconn.mic").compactMap { $0["state"] } }
    }

    private static func samples(_ chunks: [MicrophoneAudio]) -> [Int16] {
        let bytes = [UInt8](chunks.reduce(into: Data()) { $0.append($1.pcm) })
        return stride(from: 0, to: bytes.count - 1, by: 2).map {
            Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)
        }
    }

    /// 车机那一头送出来的头 `count` 个采样。
    private static func carSamples(_ count: Int, sampleRate: Int) -> [Int16] {
        (0..<count).map { VirtualEasyConnCar.microphoneSample($0, sampleRate: sampleRate) }
    }

    func testTheCarsThirtyMillisecondPacketsReachTheSourceAsWholeTwentyMillisecondChunks() async throws {
        let rig = Rig()
        let casting = rig.cast()
        rig.source.want(16_000)
        try await rig.carAsked([16_000], "车机被请去按 16 kHz 录")
        // 六包 30 毫秒 = 180 毫秒 = 九块 20 毫秒。
        try await rig.delivered(9, "九块到了内容源手里")
        XCTAssertEqual(rig.source.delivered.map(\.pcm.count), Array(repeating: 640, count: 9))
        XCTAssertEqual(rig.source.delivered.map(\.sampleRate), Array(repeating: 16_000, count: 9))
        XCTAssertEqual(
            Self.samples(rig.source.delivered), Self.carSamples(2_880, sampleRate: 16_000),
            "车机录的每一个采样原样、按先后到了内容源手里")

        // 内容源说不要了：编排器叫宿停录，宿告诉车机。
        rig.source.release()
        let car = rig.car
        try await waitUntil("车机收到停录", timeoutSeconds: 10) { await car.mirror.microphoneStops == 1 }
        let (notes, source) = (rig.notes, rig.source)
        try await waitUntil("编排器记了停", timeoutSeconds: 10) {
            notes.notes(about: "session.microphone").contains { $0["state"] == "stopped" }
        }
        XCTAssertEqual(
            rig.coordinatorNotes, ["started rate=16000", "stopped rate=16000 chunks=9 why=released"])
        XCTAssertEqual(rig.sinkStates, ["started", "stopped"])

        try await rig.stop(casting)
        let commands = await car.mirror.microphoneCommands
        XCTAssertEqual(commands, ["start 16000", "stop"], "已经停了录：收尾时不再发第二次")
        XCTAssertEqual(source.delivered.count, 9)
    }

    func testAskingFor24kGetsTheCarsFortyEightHalvedAndStillInWholeChunks() async throws {
        let rig = Rig()
        let casting = rig.cast()
        rig.source.want(24_000)
        try await rig.carAsked([48_000], "24 kHz：宿请车机录的是 48 kHz")
        // 六包 30 毫秒抽成 24 kHz 还是 180 毫秒：九块，每块 480 个采样。
        try await rig.delivered(9, "九块到了内容源手里")
        XCTAssertEqual(rig.source.delivered.map(\.pcm.count), Array(repeating: 960, count: 9))
        XCTAssertEqual(rig.source.delivered.map(\.sampleRate), Array(repeating: 24_000, count: 9))

        // 还是那个 1 kHz 的正弦、一样响（稳下来之后看）。
        let settled = Self.samples(rig.source.delivered).dropFirst(64)
        let level = (settled.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(settled.count))
            .squareRoot()
        XCTAssertEqual(level, 8_000 / 2.0.squareRoot(), accuracy: 8_000 * 0.03)
        XCTAssertEqual(rig.coordinatorNotes, ["started rate=24000"])
        try await rig.stop(casting)
    }

    func testChangingTheRateStopsTheCarAndAsksItAgainAtTheNewRate() async throws {
        let rig = Rig()
        let casting = rig.cast()
        rig.source.want(16_000)
        try await rig.carAsked([16_000], "车机被请去按 16 kHz 录")
        try await rig.delivered(9, "16 kHz 的九块")

        // 手机换了一种要法（比如从语音助手换成通话）：先停，再按新的采样率请。
        rig.source.want(48_000)
        try await rig.carAsked([16_000, 48_000], "车机又被请去按 48 kHz 录")
        try await rig.delivered(18, "48 kHz 的九块")
        let later = Array(rig.source.delivered.dropFirst(9))
        XCTAssertEqual(later.map(\.pcm.count), Array(repeating: 1_920, count: 9))
        XCTAssertEqual(later.map(\.sampleRate), Array(repeating: 48_000, count: 9))
        XCTAssertEqual(Self.samples(later), Self.carSamples(8_640, sampleRate: 48_000))
        let commands = await rig.car.mirror.microphoneCommands
        XCTAssertEqual(commands, ["start 16000", "stop", "start 48000"], "先停旧的，再按新的采样率请")
        XCTAssertEqual(
            rig.coordinatorNotes,
            ["started rate=16000", "stopped rate=16000 chunks=9 why=released", "started rate=48000"])
        try await rig.stop(casting)
    }

    func testAfterTheCarDropsAndThePhoneReconnectsTheNewSessionAsksTheCarToRecordAgain() async throws {
        let rig = Rig()
        // 投屏开始之前内容源就说了要。
        rig.source.want(16_000)
        let casting = rig.cast()
        try await rig.carAsked([16_000], "第一条会话上车机被请去录")
        try await rig.delivered(9, "第一条会话的九块")

        let (log, clock, car) = (rig.log, rig.clock, rig.car)
        let dropped = clock.scheduledCount
        await car.dropSession()
        try await waitUntil("编排器发现掉线", timeoutSeconds: 10) { log.interruptedCount == 1 }
        // 重连前的退避（编排器默认的 200 毫秒）走这个钟：等它挂上，正好拨过它。再次邀请同一台车机前的冷却
        // 也是从断开算起 200 毫秒，这一下一起过去了。
        let backoff = await clock.advance(past: .milliseconds(200), armedSince: dropped)
        XCTAssertTrue(backoff.armed, "掉线之后重连前的退避挂上了")
        try await waitUntil("重连上，车机又被请去录", timeoutSeconds: 10) {
            await car.mirror.microphoneRequests == [16_000, 16_000]
        }
        try await rig.delivered(18, "新会话的九块也到了")
        let again = Self.carSamples(2_880, sampleRate: 16_000)
        XCTAssertEqual(
            Self.samples(rig.source.delivered), again + again, "两条会话各九块，旧会话的零头不带到新会话里")
        XCTAssertEqual(
            rig.coordinatorNotes,
            ["started rate=16000", "stopped rate=16000 chunks=9 why=ended", "started rate=16000"])

        try await rig.stop(casting)
    }

    func testStoppingTheCastWhileRecordingLetsTheSinkTellTheCarToStop() async throws {
        let rig = Rig()
        let casting = rig.cast()
        rig.source.want(16_000)
        try await rig.carAsked([16_000], "车机被请去录")
        try await rig.delivered(9, "九块")

        // 用户点停止：编排器不叫停录（会话没了），宿好好收尾时自己告诉车机。
        try await rig.stop(casting)
        let car = rig.car
        try await waitUntil("车机收到停录", timeoutSeconds: 10) { await car.mirror.microphoneStops == 1 }
        let commands = await car.mirror.microphoneCommands
        XCTAssertEqual(commands, ["start 16000", "stop"])
        XCTAssertEqual(
            rig.coordinatorNotes, ["started rate=16000", "stopped rate=16000 chunks=9 why=ended"])
        XCTAssertEqual(rig.source.delivered.count, 9)
    }

    func testAskingAndReleasingInQuickSuccessionReachesTheCarInTheSameOrder() async throws {
        let rig = Rig()
        let casting = rig.cast()
        // 会话建好、看守任务订上之后才开始（之前说的话只有最后一句作数）。
        let source = rig.source
        try await waitUntil("会话建好，有人在听内容源要不要麦克风", timeoutSeconds: 10) { source.isBeingWatched }
        // 手机一会儿要、一会儿不要，一句紧挨着一句（语音助手刚唤起就取消，再唤起）：不等车机、不等声音。
        let rounds = 8
        for round in 0..<rounds {
            rig.source.want(round.isMultiple(of: 2) ? 16_000 : 48_000)
            rig.source.release()
        }
        let (car, notes) = (rig.car, rig.notes)
        // 车机收到第 8 次停的时候，编排器那一笔「停了」可能还没记下（先叫宿停、再记）：两样都等齐。
        try await waitUntil("车机收齐 \(rounds) 次开、\(rounds) 次停，编排器也都记下了", timeoutSeconds: 10) {
            let stopped = notes.notes(about: "session.microphone").filter { $0["state"] == "stopped" }
            return await car.mirror.microphoneCommands.count == 2 * rounds && stopped.count == rounds
        }
        let commands = await car.mirror.microphoneCommands
        let expected = (0..<rounds).flatMap { ["start \($0.isMultiple(of: 2) ? 16_000 : 48_000)", "stop"] }
        XCTAssertEqual(commands, expected, "每一次开后面跟着它自己的停，最后停着——车机的麦克风没有留着开")
        let states = rig.notes.notes(about: "session.microphone").compactMap { $0["state"] }
        XCTAssertEqual(states.filter { $0 == "started" }.count, rounds)
        XCTAssertEqual(states.filter { $0 == "stopped" }.count, rounds)
        try await rig.stop(casting)
        let after = await car.mirror.microphoneCommands
        XCTAssertEqual(after, expected, "已经停着：收尾时不再发")
    }
}
