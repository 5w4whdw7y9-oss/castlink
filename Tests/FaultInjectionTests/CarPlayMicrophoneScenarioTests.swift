import BinaryPlist
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback

/// 手机向车要麦克风的声音（叫 Siri、打电话时），CarPlay 接收端管的那一半，整条走：认出手机在要、告诉外面
/// 「要 / 不要」、把交来的声音送到手机那头、各种收场。
///
/// 两条路都走：外面给了声音通道的（真机上的样子；这里的通道是假的，记着交给它的每一块），和接收端自己那条
/// 内置的路（仿真、预览工具里的样子：声音经那条按字节流的声音连接回手机，脚本手机真的拆包解密）。
/// 账本自己的规矩（排队、丢最旧的、换掉、顶掉）在 `MicrophoneDeskTests`。
final class CarPlayMicrophoneScenarioTests: XCTestCase {
    private static let width = 1280
    private static let height = 720
    private static let phoneAddress = "10.0.0.7"
    /// 手机收麦克风声音的口（它在 SETUP 里报的）。
    private static let phoneMicrophonePort = 6002
    /// 16 kHz / 24 kHz 单声道 PCM、24 kHz 单声道 Opus 的格式位。
    private static let pcm16k: UInt64 = 16
    private static let pcm24k: UInt64 = 64
    private static let opus24k: UInt64 = 0x2000_0000

    /// 手机要麦克风时这一路 SETUP 里多带的两项。
    private static let asking: [String: BinaryPlist.Value] = [
        "input": .bool(true), "dataPort": .integer(Int64(phoneMicrophonePort)),
    ]

    /// 20 毫秒的一块（单声道、16 位小端）：头一个采样是记号。
    private static func chunk(_ mark: Int, rate: Int = 16000) -> Data {
        var pcm = Data(capacity: rate / 50 * 2)
        for index in 0..<(rate / 50) {
            let sample = UInt16(truncatingIfNeeded: mark &+ index &* 3)
            pcm.append(UInt8(sample & 0xFF))
            pcm.append(UInt8(sample >> 8))
        }
        return pcm
    }

    // MARK: 假通道

    /// 外面给的一路声音（假的）。手机在这一路上要麦克风的话（`request.microphone`），它说自己送得了——
    /// 除非用例说这一条送不了；交给它的每一块都记下来。
    private final class Channel: CarPlayAudioChannel, @unchecked Sendable {
        let dataPort: UInt16
        let controlPort: UInt16
        let request: CarPlayMediaHooks.AudioRequest
        let microphone: CarPlayMicrophoneFormat?
        private let lock = NSLock()
        private var chunks: [Data] = []
        private var starts = 0
        private var stops = 0
        private var continuation: AsyncStream<AudioFrame>.Continuation?

        init(port: UInt16, request: CarPlayMediaHooks.AudioRequest, sendsMicrophone: Bool) {
            dataPort = port
            controlPort = port + 1
            self.request = request
            microphone = sendsMicrophone ? request.microphone?.format : nil
        }

        func start() async -> AsyncStream<AudioFrame> {
            let (stream, continuation) = AsyncStream<AudioFrame>.makeStream()
            let alreadyStopped = lock.withLock { () -> Bool in
                starts += 1
                self.continuation = continuation
                return stops > 0
            }
            if alreadyStopped { continuation.finish() }
            return stream
        }

        func feedback(ntpTimestamp: UInt64) async -> BinaryPlist.Value? { nil }

        func stop() async {
            let continuation = lock.withLock { () -> AsyncStream<AudioFrame>.Continuation? in
                stops += 1
                return self.continuation
            }
            continuation?.finish()
        }

        func sendMicrophone(_ pcm: Data) async {
            lock.withLock { chunks.append(pcm) }
        }

        /// 出一包声音（手机那头来的），内容是这一个字节。
        func speak(_ mark: UInt8) {
            let continuation = lock.withLock { self.continuation }
            continuation?.yield(
                AudioFrame(
                    encoding: .pcm, payload: Data([mark]), ptsNanos: 0, sampleRate: 16000, channels: 1,
                    lane: .main))
        }

        var sent: [Data] { lock.withLock { chunks } }
        var startCount: Int { lock.withLock { starts } }
        var stopCount: Int { lock.withLock { stops } }
    }

    /// 外面那一头：记下接收端要过的每一条通道。
    private final class Outside: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [Channel] = []
        private var nextSendsMicrophone = true

        var hooks: CarPlayMediaHooks {
            CarPlayMediaHooks(makeAudio: { [self] request in
                lock.withLock {
                    let port = UInt16(6100 + 2 * made.count)
                    let channel = Channel(port: port, request: request, sendsMicrophone: nextSendsMicrophone)
                    nextSendsMicrophone = true
                    made.append(channel)
                    return channel
                }
            })
        }

        var channels: [Channel] { lock.withLock { made } }
        /// 下一条通道送不了麦克风的声音（没有对应的编码器）。
        func nextCannotSendMicrophone() { lock.withLock { nextSendsMicrophone = false } }
    }

    /// 听「要 / 不要」的人：听到的按先后写成 `-`（不要）、`16000`、`24000opus`。
    private final class Listener: @unchecked Sendable {
        private let lock = NSLock()
        private var heard: [String] = []
        private var task: Task<Void, Never>?

        init<Value: Sendable>(
            _ stream: AsyncStream<Value>, _ describe: @escaping @Sendable (Value) -> String
        ) {
            let task = Task { [weak self] in
                for await value in stream { self?.note(describe(value)) }
            }
            lock.withLock { self.task = task }
        }

        private func note(_ value: String) { lock.withLock { heard.append(value) } }
        var trace: [String] { lock.withLock { heard } }
        func stopListening() { lock.withLock { task }?.cancel() }
    }

    // MARK: 台子

    private struct Rig {
        let world = FaultWorld()
        let identities = CarPlayIdentities()
        let outside = Outside()
        let source: CarPlayLoopbackSource
        let sink = StagedSink()
        let log = SessionLog()
        let phone: ScriptedCarPlayPhone
        let run: Outcome<Void>
        /// 接收端还没启动就听上了。听到的带着是不是 Opus。
        let listener: Listener
        /// 照编排器的听法听（`ProjectionSource.microphoneRequests()`）：只有采样率。
        let requests: Listener

        /// - Parameter outsideChannels: 声音交给外面的通道收（真机上的样子）；否则走接收端内置的那条路。
        init(outsideChannels: Bool) {
            let identities = self.identities
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: [identities.controllerID: identities.controllerLTPK],
                media: outsideChannels ? outside.hooks : CarPlayMediaHooks())
            listener = Listener(source.microphoneDemands()) { format in
                format.map { "\($0.sampleRate)\($0.opus ? "opus" : "")" } ?? "-"
            }
            requests = Listener(source.microphoneRequests()) { $0.map { "\($0.sampleRate)" } ?? "-" }
            let (sink, log, env) = (self.sink, self.log, world.env)
            let peer = sink.peer
            self.source = source
            phone = ScriptedCarPlayPhone(
                fabric: world.wire.host(CarPlayMicrophoneScenarioTests.phoneAddress), identities: identities)
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 0,
                    onEvent: { log.record($0) })
            }
        }

        func ready() async throws {
            let (log, sink, listener, requests) = (self.log, self.sink, self.listener, self.requests)
            try await waitUntil("内容源启动、接收端开始监听") { log.count("streaming") == 1 && sink.sessions.count == 1 }
            try await waitUntil("听的人先听到「不要」") { listener.trace == ["-"] && requests.trace == ["-"] }
        }

        var session: StagedSession { sink.sessions[0] }

        func call() async throws -> ScriptedCarPlayPhone.Call {
            try await phone.call(
                width: CarPlayMicrophoneScenarioTests.width, height: CarPlayMicrophoneScenarioTests.height)
        }

        /// 手机在流 100 上起一路声音并要麦克风（外面收声音的那种台子），返回外面为它造的那条通道。
        func askOutside(
            _ call: ScriptedCarPlayPhone.Call, audioType: String = "speechRecognition", streamID: UInt64 = 9,
            formatBits: UInt64 = CarPlayMicrophoneScenarioTests.pcm16k,
            extra: [String: BinaryPlist.Value] = CarPlayMicrophoneScenarioTests.asking,
            file: StaticString = #filePath, line: UInt = #line
        ) async throws -> Channel {
            let before = outside.channels.count
            let ports = try await phone.startAudio(
                call, type: 100, audioType: audioType, streamID: streamID, formatBits: formatBits,
                extra: extra)
            XCTAssertNotNil(ports, "接收端接下了这一路", file: file, line: line)
            XCTAssertEqual(outside.channels.count, before + 1, "为这一路向外面要了一条通道", file: file, line: line)
            let channel = try XCTUnwrap(outside.channels.last, file: file, line: line)
            // 接收端是另起一个任务去叫它的：等它起来了再往下（之前让它出声，那一包没处去）。
            try await waitUntil("这条通道被叫起来", file: file, line: line) { channel.startCount == 1 }
            return channel
        }

        /// 交一块麦克风的声音（照编排器交来的样子）。
        func deliver(_ pcm: Data, rate: Int) {
            source.deliverMicrophoneAudio(MicrophoneAudio(sampleRate: rate, pcm: pcm))
        }

        /// 听的人听到的正好是这些。
        func assertHeard(
            _ expected: [String], _ what: String, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let listener = self.listener
            try await waitUntil("\(what)：听到 \(expected)", file: file, line: line) {
                listener.trace.count >= expected.count
            }
            XCTAssertEqual(listener.trace, expected, what, file: file, line: line)
        }

        /// 等此刻在要的那一路处理过这么多块：交出去的、形状对不上没收的、没处送的。
        func settled(
            sent: Int, refused: Int = 0, lost: Int = 0, _ what: String, file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let source = self.source
            try await waitUntil("\(what)：交出去 \(sent)、没收 \(refused)、没处送 \(lost)", file: file, line: line) {
                guard let tally = await source.microphoneTally else { return false }
                return tally.sent == sent && tally.refused == refused && tally.lost == lost
            }
        }

        /// 等「收掉」的那一笔记到第 `count` 笔。听的人听到「不要」不等于这一笔已经记下：内置的那条路上，声音
        /// 连接一断就先说「不要」，这一路收掉（记这一笔）是控制连接那头随后做的——撑开空当跑的时候两件事
        /// 隔得开（5000 微秒那一档 40 个种子撞到 18 次）。
        func released(_ count: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let notes = world.notes
            try await waitUntil("\(what)：收掉的那一笔记下了", file: file, line: line) {
                notes.notes(about: "carplay.receiver.microphone").filter { note in
                    note.fields.contains { $0.name == "state" && $0.value == "released" }
                }.count >= count
            }
        }

        /// `carplay.receiver.microphone` 下记的每一笔里的这几项，写成 `state=wanted rate=16000 …`。
        func notes(_ names: [String]) -> [String] {
            world.notes.notes(about: "carplay.receiver.microphone").map { note in
                names.compactMap { name in
                    note.fields.first { $0.name == name }.map { "\(name)=\($0.value)" }
                }.joined(separator: " ")
            }
        }

        func finish(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let (run, listener) = (self.run, self.listener)
            try await waitForWindDown(run, "\(what)：喊停后收尾", file: file, line: line)
            try await waitUntil("\(what)：喊停之后听的人听到的最后一个是「不要」", file: file, line: line) {
                listener.trace.last == "-"
            }
            await phone.shutdown()
            // 麦克风那本账：没有在要的、收了工；听的人不听了，登记也除掉。
            let source = self.source
            var census = await source.microphoneCensus
            XCTAssertEqual(census.lines, 0, "\(what)：喊停之后还有在要麦克风的", file: file, line: line)
            XCTAssertFalse(census.working, "\(what)：喊停之后麦克风那本账还开着工", file: file, line: line)
            XCTAssertEqual(census.listeners, 2, file: file, line: line)
            listener.stopListening()
            requests.stopListening()
            try await waitUntil("\(what)：不听了的人除名", file: file, line: line) {
                await source.microphoneCensus.listeners == 0
            }
            census = await source.microphoneCensus
            XCTAssertEqual(census.listeners, 0, file: file, line: line)
            for (index, channel) in outside.channels.enumerated() {
                XCTAssertGreaterThanOrEqual(
                    channel.stopCount, 1, "\(what)：喊停之后第 \(index) 条声音通道还没停", file: file, line: line)
            }
            await world.assertNothingLeftBehind(what, file: file, line: line)
        }
    }

    // MARK: 内置的那条路

    /// 手机在流 100 上要麦克风（Siri、16 kHz 单声道 PCM）：听的人听到「要 16000」；交来的每一块 20 毫秒
    /// 小端 PCM，手机在它的声音连接上收到一包——用这一路的流号拆得开，载荷类型 100，序号、时刻、计数器一包一包
    /// 往上走，内容是换成大端的那一块。手机停掉这一路，听的人听到「不要」。
    func testThePhoneAsksAndWhatTheCarHeardReachesItSealedTheWayItExpects() async throws {
        let rig = Rig(outsideChannels: false)
        try await rig.ready()
        let call = try await rig.call()
        let streamID: UInt64 = 0xA1B2_C3D4_0000_0051

        let ports = try await rig.phone.startAudio(
            call, type: 100, audioType: "speechRecognition", streamID: streamID, formatBits: Self.pcm16k,
            extra: Self.asking)
        // 内置的这条路上，声音经手机连上来的那条声音连接送回去：连接还没来，这一路记上了、还不算数。
        var census = await rig.source.microphoneCensus
        XCTAssertEqual(census.lines, 1)
        let early = await rig.source.microphoneTally
        XCTAssertNil(early.map { $0.sent }, "声音连接还没连上来：不算在要")

        // 手机连上声音口：这才告诉外面「要」。
        let audioPort = try XCTUnwrap(ports).dataPort
        let line = try await rig.phone.openAudioLine(call, port: audioPort, streamID: streamID)
        try await rig.assertHeard(["-", "16000"], "手机的声音连接连上了")
        census = await rig.source.microphoneCensus
        XCTAssertEqual(census.lines, 1)
        try await line.send(Data([0x77]))
        let session = rig.session
        try await waitUntil("手机发的声音到了宿") { session.audioPayloads == [Data([0x77])] }
        XCTAssertEqual(session.audioLanes, [.alternate], "Siri 的回答标成叠着响的那一路")

        for mark in 1...3 { rig.deliver(Self.chunk(mark), rate: 16000) }
        try await waitUntil("手机收到三包") { line.packets.count == 3 }
        let secret = try XCTUnwrap(call.sharedSecret)
        let inlet = PhoneMicrophoneInlet(sharedSecret: secret, connectionID: streamID)
        for (index, wire) in line.packets.enumerated() {
            let packet = try inlet.open(wire)
            XCTAssertEqual(packet.payloadType, 100)
            XCTAssertEqual(packet.sequence, UInt16(index))
            XCTAssertEqual(packet.timestamp, UInt32(index * 320))
            XCTAssertEqual(packet.counter, UInt64(index))
            XCTAssertEqual(packet.littleEndianPCM, Self.chunk(index + 1), "第 \(index) 包是交来的第 \(index + 1) 块")
        }

        // 形状不对的不送：块长不是 20 毫秒的；说的采样率不是手机要的（哪怕块长碰巧对）。
        rig.deliver(Self.chunk(4).dropLast(2), rate: 16000)
        rig.deliver(Self.chunk(5), rate: 24000)
        rig.deliver(Self.chunk(6), rate: 16000)
        try await waitUntil("手机收到第四包") { line.packets.count == 4 }
        XCTAssertEqual(try inlet.open(line.packets[3]).littleEndianPCM, Self.chunk(6))
        XCTAssertEqual(try inlet.open(line.packets[3]).sequence, 3, "没送的不占序号")
        try await rig.settled(sent: 4, refused: 2, "四块送了、两块没收")

        try await rig.phone.stopStreams(call, types: [100])
        try await rig.assertHeard(["-", "16000", "-"], "手机停掉这一路")
        try await waitUntil("这一路的声音连接也关了") { line.isClosedByPeer }
        try await rig.released(1, "手机停掉这一路")
        let fields = ["type", "state", "rate", "codec", "path", "why", "sent", "dropped", "refused", "lost"]
        XCTAssertEqual(
            rig.notes(["call"] + fields),
            [
                "call=1 type=100 state=wanted rate=16000 codec=pcm path=builtin",
                "call=1 type=100 state=released why=teardown sent=4 dropped=0 refused=2 lost=0",
            ])
        rig.deliver(Self.chunk(7), rate: 16000)
        try await rig.finish("内置的路上要过麦克风")
        XCTAssertEqual(line.packets.count, 4, "不要了之后交来的没有送")
    }

    /// 内置的路只送 PCM：手机要的是 Opus（这一层没有编码器）就不告诉外面「要」，只记一笔。
    /// 要的是 PCM 也得等手机把声音连接连上来才告诉外面「要」；那条连接断了说「不要」，再连上来又说「要」。
    func testTheBuiltInPathOnlySendsPCMAndWaitsForThePhonesAudioConnection() async throws {
        let rig = Rig(outsideChannels: false)
        try await rig.ready()
        let call = try await rig.call()

        _ = try await rig.phone.startAudio(
            call, type: 100, audioType: "telephony", streamID: 21, formatBits: Self.opus24k,
            extra: Self.asking)
        XCTAssertEqual(
            rig.notes(["call", "type", "state", "why"]), ["call=1 type=100 state=unsupported why=codec"])

        let ports = try await rig.phone.startAudio(
            call, type: 100, audioType: "telephony", streamID: 22, formatBits: Self.pcm24k,
            extra: Self.asking)
        // 手机还没把声音连接连上来：这一路记上了，还不算数——外面听到的仍是「不要」。
        let census = await rig.source.microphoneCensus
        XCTAssertEqual(census.lines, 1)
        let early = await rig.source.microphoneTally
        XCTAssertNil(early.map { $0.sent })
        XCTAssertEqual(rig.listener.trace, ["-"])

        let audioPort = try XCTUnwrap(ports).dataPort
        let line = try await rig.phone.openAudioLine(call, port: audioPort, streamID: 22)
        try await rig.assertHeard(["-", "24000"], "手机的声音连接连上了")
        try await line.send(Data([0x55]))
        let session = rig.session
        try await waitUntil("通话的声音到了宿") { session.audioPayloads == [Data([0x55])] }
        XCTAssertEqual(session.audioLanes, [.alternate], "通话的声音标成叠着响的那一路")
        rig.deliver(Self.chunk(3, rate: 24000), rate: 24000)
        try await waitUntil("手机收到一包") { line.packets.count == 1 }
        let inlet = PhoneMicrophoneInlet(sharedSecret: try XCTUnwrap(call.sharedSecret), connectionID: 22)
        let packet = try inlet.open(line.packets[0])
        XCTAssertEqual(packet.sequence, 0)
        XCTAssertEqual(packet.littleEndianPCM, Self.chunk(3, rate: 24000))
        XCTAssertEqual(packet.payload.count, 960, "24 kHz 的 20 毫秒")
        try await rig.settled(sent: 1, "头一块送了")

        // 手机把声音连接关了（没有 TEARDOWN）：送不出去了，外面听到「不要」；再连上来又是「要」，接着往下数。
        await line.close()
        try await rig.assertHeard(["-", "24000", "-"], "声音连接断了")
        let again = try await rig.phone.openAudioLine(call, port: audioPort, streamID: 22)
        try await rig.assertHeard(["-", "24000", "-", "24000"], "又连上来")
        rig.deliver(Self.chunk(4, rate: 24000), rate: 24000)
        try await waitUntil("新的连接上收到一包") { again.packets.count == 1 }
        XCTAssertEqual(try inlet.open(again.packets[0]).sequence, 1, "还是这一路：序号接着数")
        XCTAssertEqual(try inlet.open(again.packets[0]).littleEndianPCM, Self.chunk(4, rate: 24000))
        try await rig.settled(sent: 2, "第二块送了")

        await call.hangUp()
        try await rig.assertHeard(["-", "24000", "-", "24000", "-"], "手机挂断")
        try await rig.released(1, "手机挂断")
        XCTAssertEqual(
            rig.notes(["state", "why", "sent", "lost"]).last, "state=released why=callEnded sent=2 lost=0")
        try await rig.finish("内置的路上要过 Opus")
    }

    // MARK: 外面给通道的那条路

    /// 外面给了声音通道（真机上的样子）：通道拿到的请求里认得出手机在要麦克风、要什么样、往哪个口送；
    /// 听的人听到的是通道说的样子；交来的每一块原样交给这条通道（编码、封包、发 UDP 是它的事）。
    func testWithAnOutsideChannelTheSoundGoesThroughThatChannel() async throws {
        let rig = Rig(outsideChannels: true)
        try await rig.ready()
        let call = try await rig.call()

        let voice = try await rig.askOutside(call, audioType: "telephony", formatBits: Self.opus24k)
        let ask = try XCTUnwrap(voice.request.microphone)
        XCTAssertEqual(ask.format, CarPlayMicrophoneFormat(sampleRate: 24000, opus: true))
        XCTAssertEqual(ask.peerPort, Self.phoneMicrophonePort)
        XCTAssertEqual(voice.request.peerHost, Self.phoneAddress)
        try await rig.assertHeard(["-", "24000opus"], "手机要了")

        let chunks = (1...3).map { Self.chunk($0, rate: 24000) }
        for chunk in chunks { rig.deliver(chunk, rate: 24000) }
        try await waitUntil("三块都交给了通道") { voice.sent.count == 3 }
        XCTAssertEqual(voice.sent, chunks, "原样、按先后")

        // 下行的声音：这一路是通话，标成叠着响的那一路。
        voice.speak(0x31)
        let session = rig.session
        try await waitUntil("通话的声音到了宿") { session.audioPayloads == [Data([0x31])] }
        XCTAssertEqual(session.audioLanes, [.alternate])

        XCTAssertEqual(
            rig.notes(["call", "type", "state", "rate", "codec", "path"]),
            ["call=1 type=100 state=wanted rate=24000 codec=opus path=outside"])
        try await rig.finish("外面的通道送过麦克风")
    }

    /// 不是在要的不算：放音乐的那一路（流 102）、流 100 上放媒体声音的；手机要了、通道却送不了的只记一笔。
    /// 下行的声音标哪一路也在这里看：流 100 上只有 Siri / 通话标成叠着响的，别的照旧是主声音。
    func testStreamsThatDoNotAskAreLeftAloneAndAChannelThatCannotSendIsNoted() async throws {
        let rig = Rig(outsideChannels: true)
        try await rig.ready()
        let call = try await rig.call()

        // 流 102 的音乐，哪怕带了口：不算。
        _ = try await rig.phone.startAudio(
            call, type: 102, audioType: "media", streamID: 31, formatBits: 0x40_0000, extra: Self.asking)
        let music = try XCTUnwrap(rig.outside.channels.last)
        XCTAssertNil(music.request.microphone)
        try await waitUntil("音乐那条通道被叫起来") { music.startCount == 1 }
        // 流 100 上放的是媒体声音：不算。
        let media = try await rig.askOutside(call, audioType: "media", streamID: 32)
        XCTAssertNil(media.request.microphone)
        // 流 100、Siri，但是没给口：不算。
        let portless = try await rig.askOutside(call, streamID: 33, extra: ["input": .bool(true)])
        XCTAssertNil(portless.request.microphone)
        XCTAssertEqual(rig.notes(["state"]), [], "都不是在要：什么都不记")

        // 手机要了，通道说它送不了（比如没有 Opus 编码器）：记一笔，不告诉外面「要」。
        rig.outside.nextCannotSendMicrophone()
        let mute = try await rig.askOutside(call, streamID: 34, formatBits: Self.opus24k)
        XCTAssertNotNil(mute.request.microphone, "手机是要了的")
        XCTAssertNil(mute.microphone)
        XCTAssertEqual(
            rig.notes(["call", "type", "state", "why"]), ["call=1 type=100 state=unsupported why=channel"])
        rig.deliver(Self.chunk(1), rate: 16000)

        // 下行标哪一路：流 100 上依次是 媒体 / Siri（没给口的那条）/ Siri（送不了的那条）；流 102 是音乐。
        // 同一类型再 SETUP 会把前一条换掉，所以只有最后一条流 100 和流 102 还活着。
        mute.speak(0x41)
        music.speak(0x42)
        let session = rig.session
        try await waitUntil("两包声音到了宿") { session.audioPayloads.count == 2 }
        let marks = session.audioPayloads.map { $0.first ?? 0 }
        let lanes = Dictionary(uniqueKeysWithValues: zip(marks, session.audioLanes))
        XCTAssertEqual(lanes[0x41], .alternate, "流 100 上 Siri 的声音")
        XCTAssertEqual(lanes[0x42], .mainHigh, "流 102 的音乐照旧")

        let plain = try await rig.askOutside(call, audioType: "default", streamID: 35, extra: [:])
        plain.speak(0x43)
        try await waitUntil("第三包到了宿") { session.audioPayloads.count == 3 }
        XCTAssertEqual(session.audioLanes.last, .main, "流 100 上别的声音照旧是主声音")

        try await rig.assertHeard(["-"], "从头到尾没有人被告诉「要」")
        XCTAssertEqual(mute.sent, [], "没人要的时候交来的不送")
        try await rig.finish("没在要的几路")
    }

    /// 同一路再要一次：声音改交给新的通道。要的样子没变，听的人听不到第二遍；变了只听到新的。
    /// 再 SETUP 成不要麦克风的，听到「不要」。
    func testAskingAgainMovesTheSoundToTheNewChannelAndOnlyRealChangesAreHeard() async throws {
        let rig = Rig(outsideChannels: true)
        try await rig.ready()
        let call = try await rig.call()

        let first = try await rig.askOutside(call, streamID: 41)
        rig.deliver(Self.chunk(1), rate: 16000)
        try await rig.settled(sent: 1, "第一块交给头一条通道")
        XCTAssertEqual(first.sent, [Self.chunk(1)])

        let second = try await rig.askOutside(call, streamID: 42)
        XCTAssertEqual(first.stopCount, 1, "头一条通道换下来了")
        rig.deliver(Self.chunk(2), rate: 16000)
        try await rig.settled(sent: 1, "第二块交给新的通道")
        XCTAssertEqual(second.sent, [Self.chunk(2)])
        XCTAssertEqual(first.sent, [Self.chunk(1)])
        try await rig.assertHeard(["-", "16000"], "样子没变：不再说一遍")

        let third = try await rig.askOutside(call, streamID: 43, formatBits: Self.pcm24k)
        try await rig.assertHeard(["-", "16000", "24000"], "样子变了：只说新的，中间没有「不要」")
        rig.deliver(Self.chunk(3), rate: 16000)
        rig.deliver(Self.chunk(4, rate: 24000), rate: 24000)
        try await rig.settled(sent: 1, refused: 1, "照新的样子交来的才送")
        XCTAssertEqual(third.sent, [Self.chunk(4, rate: 24000)])

        // 采样率没变、PCM 换成 Opus：编排器那种听法（只有采样率）听不到第二遍，不会去重开车机的麦克风。
        _ = try await rig.askOutside(call, streamID: 44, formatBits: Self.opus24k)
        try await rig.assertHeard(["-", "16000", "24000", "24000opus"], "换成 Opus")
        // 只听采样率的那一位是另一个任务在听：上面那一位听到了，不等于它也已经听到 24000——当场去核，机器一忙
        // 它还停在 16000（长压的快等那一路红过）。等它听到；「换成 Opus 它没多听一遍」由下面
        // 那一句钉着（多听一遍的话，下面那串对不上）。
        let requests = rig.requests
        try await waitUntil("只听采样率的人：听到 24000，换成 Opus 不算变") {
            requests.trace == ["-", "16000", "24000"]
        }

        _ = try await rig.askOutside(call, audioType: "media", streamID: 45)
        try await rig.assertHeard(["-", "16000", "24000", "24000opus", "-"], "这一路改成不要麦克风的")
        try await waitUntil("只听采样率的人也听到不要") { requests.trace == ["-", "16000", "24000", "-"] }
        XCTAssertEqual(
            rig.notes(["state", "rate", "codec", "why", "sent", "refused"]),
            [
                "state=wanted rate=16000 codec=pcm", "state=released why=replaced sent=1 refused=0",
                "state=wanted rate=16000 codec=pcm", "state=released why=replaced sent=1 refused=0",
                "state=wanted rate=24000 codec=pcm", "state=released why=replaced sent=1 refused=1",
                "state=wanted rate=24000 codec=opus", "state=released why=replaced sent=0 refused=0",
            ])
        try await rig.finish("同一路要了几次")
    }

    /// 每一种收场听的人都听到「不要」：手机点名停掉这一路、不点名全停、挂断、被新的一通顶掉、喊停。
    /// 只停画面的不算。
    func testEveryWayItEndsTellsTheListenerNoMore() async throws {
        let rig = Rig(outsideChannels: true)
        try await rig.ready()
        var call = try await rig.call()
        var heard = ["-"]

        // 点名停掉这一路。
        _ = try await rig.askOutside(call)
        heard.append("16000")
        try await rig.assertHeard(heard, "要了")
        try await rig.phone.stopStreams(call, types: [100])
        heard.append("-")
        try await rig.assertHeard(heard, "点名停掉")

        // 只停画面、只停别的声音：还要着。不点名全停：不要了。
        _ = try await rig.askOutside(call)
        heard.append("16000")
        try await rig.phone.stopStreams(call, types: [110])
        try await rig.phone.stopStreams(call, types: [102])
        try await rig.assertHeard(heard, "只停画面、只停音乐：还要着")
        try await rig.phone.stopStreams(call, types: nil)
        heard.append("-")
        try await rig.assertHeard(heard, "不点名全停")

        // 挂断。
        _ = try await rig.askOutside(call)
        heard.append("16000")
        try await rig.assertHeard(heard, "又要了")
        await call.hangUp()
        heard.append("-")
        try await rig.assertHeard(heard, "手机挂断")

        // 被新的一通顶掉：上一通没挂，新的一通验证过了就算。
        call = try await rig.call()
        _ = try await rig.askOutside(call)
        heard.append("16000")
        try await rig.assertHeard(heard, "第二通要了")
        let next = try await rig.call()
        heard.append("-")
        try await rig.assertHeard(heard, "被第三通顶掉")

        // 喊停。
        let last = try await rig.askOutside(next)
        heard.append("16000")
        try await rig.assertHeard(heard, "第三通要了")
        rig.deliver(Self.chunk(1), rate: 16000)
        try await waitUntil("送得到") { last.sent.count == 1 }
        try await rig.finish("各种收场")
        heard.append("-")
        XCTAssertEqual(rig.listener.trace, heard)
        XCTAssertEqual(
            rig.notes(["call", "state", "why"]).filter { $0.contains("released") }.prefix(4).map { $0 },
            [
                "call=1 state=released why=teardown", "call=1 state=released why=teardown",
                "call=1 state=released why=callEnded", "call=2 state=released why=superseded",
            ])
        rig.deliver(Self.chunk(2), rate: 16000)
        XCTAssertEqual(last.sent.count, 1, "喊停之后交来的不送")
    }
}
