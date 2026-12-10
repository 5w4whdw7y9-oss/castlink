import BinaryPlist
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback

/// 手机向车要麦克风的声音那本账（`MicrophoneDesk`）、「这一条 SETUP 是不是在要」的认法（`CarPlayMicrophoneAsk`），
/// 和内置那条路上怎么封包送回手机（`BuiltInMicrophone`）。接收端整条走下来的在
/// `CarPlayMicrophoneScenarioTests`。
final class MicrophoneDeskTests: XCTestCase {
    /// 一条线的那一头：记下交给它的每一块（记的是块上的记号）；可以按住不放，可以说「没处送」。
    private final class Outlet: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [Int] = []
        private var entered = 0
        private var gate: OneShotSignal?
        private var refuses = false

        func line(
            call: Int = 1, type: Int = 100, rate: Int = 16000, opus: Bool = false
        ) -> MicrophoneDesk.Line {
            MicrophoneDesk.Line(
                call: call, streamType: type, format: CarPlayMicrophoneFormat(sampleRate: rate, opus: opus),
                path: "outside", send: { [self] in await take($0) })
        }

        private func take(_ pcm: Data) async -> Bool {
            let (gate, refuses) = lock.withLock { () -> (OneShotSignal?, Bool) in
                entered += 1
                return (self.gate, self.refuses)
            }
            if let gate { _ = await gate.wait() }
            guard !refuses else { return false }
            lock.withLock { got.append(MicrophoneDeskTests.mark(of: pcm)) }
            return true
        }

        /// 之后交来的都按住，直到 `release()`。
        func hold() { lock.withLock { gate = OneShotSignal() } }

        func release() {
            let gate = lock.withLock { () -> OneShotSignal? in
                defer { self.gate = nil }
                return self.gate
            }
            gate?.fire()
        }

        /// 之后交来的都说「没处送」。
        func refuse() { lock.withLock { refuses = true } }

        var marks: [Int] { lock.withLock { got } }
        var sendsEntered: Int { lock.withLock { entered } }
    }

    /// 听「要 / 不要」的人：听到的按先后写成 `-`（不要）、`16000`、`24000opus`。
    private final class Listener: @unchecked Sendable {
        private let lock = NSLock()
        private var heard: [String] = []
        private var ended = false
        private var task: Task<Void, Never>?

        convenience init(_ stream: AsyncStream<CarPlayMicrophoneFormat?>) {
            self.init(stream) { format in format.map { "\($0.sampleRate)\($0.opus ? "opus" : "")" } ?? "-" }
        }

        init<Value: Sendable>(
            _ stream: AsyncStream<Value>, _ describe: @escaping @Sendable (Value) -> String
        ) {
            let task = Task { [weak self] in
                for await value in stream { self?.note(describe(value)) }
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
        func stopListening() { lock.withLock { task }?.cancel() }
    }

    /// 20 毫秒的一块（单声道、16 位小端）：头一个采样是记号，后面的由记号和位置定。
    static func chunk(_ mark: Int, rate: Int = 16000) -> Data {
        var pcm = Data(capacity: rate / 50 * 2)
        for index in 0..<(rate / 50) {
            let sample = UInt16(truncatingIfNeeded: mark &+ index &* 3)
            pcm.append(UInt8(sample & 0xFF))
            pcm.append(UInt8(sample >> 8))
        }
        return pcm
    }

    static func mark(of pcm: Data) -> Int {
        guard pcm.count >= 2 else { return -1 }
        return Int(pcm[pcm.startIndex]) | Int(pcm[pcm.startIndex + 1]) << 8
    }

    /// `carplay.receiver.microphone` 下记的每一笔，写成 `state=wanted rate=16000 …`（不带是哪一通、哪一路）。
    private func microphoneNotes(_ notes: RecordingNotes, with names: [String]) -> [String] {
        notes.notes(about: "carplay.receiver.microphone").map { note in
            names.compactMap { name in
                note.fields.first { $0.name == name }.map { "\(name)=\($0.value)" }
            }.joined(separator: " ")
        }
    }

    // MARK: 认法

    /// 照参考实现的认法：流 100、`audioType` 是 telephony / speechRecognition / default（不分大小写）、带了
    /// 1…65535 的 `dataPort`、格式是单声道的 PCM 或 Opus。别的都不算在要。
    func testOnlyAVoiceStreamWithAPortAndAMonoFormatAsksForTheMicrophone() {
        func ask(
            type: Int = 100, audioType: String = "speechRecognition", bits: UInt64 = 16,
            fields: [String: BinaryPlist.Value] = ["input": .bool(true), "dataPort": .integer(6002)]
        ) -> CarPlayMicrophoneAsk? {
            CarPlayMicrophoneAsk(
                streamType: type, audioType: audioType, formatBits: bits, fields: .dict(fields))
        }
        let plain = ask()
        XCTAssertEqual(plain?.format, CarPlayMicrophoneFormat(sampleRate: 16000, opus: false))
        XCTAssertEqual(plain?.peerPort, 6002)

        let voices = ["telephony", "speechRecognition", "default"]
        for name in voices + ["TELEPHONY", "SpeechRecognition", "Default"] {
            XCTAssertNotNil(ask(audioType: name), "\(name) 算")
        }
        for name in ["media", "", "alert", "compatibility", "speech"] {
            XCTAssertNil(ask(audioType: name), "「\(name)」不算")
        }
        for type in [101, 102, 110, 0] { XCTAssertNil(ask(type: type), "流 \(type) 不算") }

        // 口：有没有 `input` 不要紧，要紧的是有一个能发过去的口。
        XCTAssertEqual(ask(fields: ["dataPort": .integer(1)])?.peerPort, 1, "不带 input、带口：算")
        XCTAssertEqual(ask(fields: ["dataPort": .integer(65535)])?.peerPort, 65535)
        XCTAssertNil(ask(fields: ["input": .bool(true)]), "说了要、没给口：没处发，不算")
        XCTAssertNil(ask(fields: ["input": .bool(true), "dataPort": .integer(0)]))
        XCTAssertNil(ask(fields: ["input": .bool(true), "dataPort": .integer(65536)]))
        XCTAssertNil(ask(fields: ["input": .bool(true), "dataPort": .integer(-1)]))
        XCTAssertNil(ask(fields: ["input": .bool(true), "dataPort": .string("6002")]))
        XCTAssertNil(
            CarPlayMicrophoneAsk(
                streamType: 100, audioType: "telephony", formatBits: 16, fields: .array([])), "不是字典")

        // 格式：单声道的 PCM、Opus 算，各自的采样率和一块（20 毫秒）的字节数。
        let shapes: [(bits: UInt64, rate: Int, opus: Bool, bytes: Int)] = [
            (4, 8000, false, 320), (16, 16000, false, 640), (64, 24000, false, 960),
            (256, 32000, false, 1280), (1024, 44100, false, 1764), (16384, 48000, false, 1920),
            (0x1000_0000, 16000, true, 640), (0x2000_0000, 24000, true, 960),
            (0x4000_0000, 48000, true, 1920),
        ]
        for shape in shapes {
            let format = ask(bits: shape.bits)?.format
            let expected = CarPlayMicrophoneFormat(sampleRate: shape.rate, opus: shape.opus)
            XCTAssertEqual(format, expected, "格式位 \(shape.bits)")
            XCTAssertEqual(format?.chunkBytes, shape.bytes, "格式位 \(shape.bits) 一块的字节数")
        }
        for bits: UInt64 in [8, 32, 128, 2048, 32768, 0x40_0000, 0x80_0000, 0, 3] {
            XCTAssertNil(ask(bits: bits), "格式位 \(bits)（双声道、AAC、不认识的）不算")
        }
    }

    // MARK: 要 / 不要

    /// 每听一次先听到当前值，之后每变一次听到一次；后来才听的人，头一个听到的是那时的值。
    func testAListenerHearsTheCurrentValueFirstAndThenEveryChange() async throws {
        let desk = MicrophoneDesk()
        await desk.begin(notes: nil)
        let early = Listener(desk.demands())
        try await waitUntil("先听到当前值") { early.trace == ["-"] }

        await desk.open(Outlet().line(rate: 16000))
        try await waitUntil("手机要了") { early.trace == ["-", "16000"] }
        let late = Listener(desk.demands())
        try await waitUntil("后来的人先听到此刻的值") { late.trace == ["16000"] }

        await desk.close(call: 1, types: [100], why: "teardown")
        try await waitUntil("不要了，两个人都听到") {
            early.trace == ["-", "16000", "-"] && late.trace == ["16000", "-"]
        }
        let demand = await desk.demand
        XCTAssertNil(demand)
        await desk.stop()
    }

    /// 同一通、同一路再记一条：旧的换掉。要的样子没变就不再说一遍，变了只说新的——中间不会先说一声「不要」。
    func testAskingAgainOnTheSameStreamReplacesWithoutSayingNoInBetween() async throws {
        let notes = RecordingNotes()
        let desk = MicrophoneDesk()
        await desk.begin(notes: notes)
        let listener = Listener(desk.demands())
        try await waitUntil("听上了") { listener.trace == ["-"] }
        let (first, second, third) = (Outlet(), Outlet(), Outlet())

        await desk.open(first.line(rate: 16000))
        await desk.open(second.line(rate: 16000))
        var census = await desk.census.lines
        XCTAssertEqual(census, 1, "旧的换掉了，不是多了一条")
        desk.deliver(Self.chunk(1), sampleRate: 16000)
        try await waitUntil("声音交给新的那一条") { await desk.tally?.sent == 1 }
        XCTAssertEqual(second.marks, [1])
        XCTAssertEqual(first.marks, [])

        await desk.open(third.line(rate: 24000))
        census = await desk.census.lines
        XCTAssertEqual(census, 1)
        try await waitUntil("样子变了才再说") { listener.trace == ["-", "16000", "24000"] }
        XCTAssertEqual(
            microphoneNotes(notes, with: ["state", "rate", "why", "sent"]),
            [
                "state=wanted rate=16000", "state=released why=replaced sent=0", "state=wanted rate=16000",
                "state=released why=replaced sent=1", "state=wanted rate=24000",
            ])
        await desk.stop()
    }

    /// 换一种听法（只听采样率——编排器要的就是这个）：换出来和上一次一样的不重复给。同一路从 PCM 换成
    /// Opus、采样率没变，这样听的人听不到第二遍；照原样听的人听得到。
    func testAListenerOnlyHearsWhatChangesInTheShapeItAskedFor() async throws {
        let desk = MicrophoneDesk()
        await desk.begin(notes: nil)
        let whole = Listener(desk.demands())
        let ratesOnly = Listener(desk.demands(as: { $0?.sampleRate })) { $0.map { "\($0)" } ?? "-" }
        try await waitUntil("都听上了") { whole.trace == ["-"] && ratesOnly.trace == ["-"] }

        await desk.open(Outlet().line(rate: 16000))
        await desk.open(Outlet().line(rate: 16000, opus: true))
        await desk.open(Outlet().line(rate: 24000, opus: true))
        await desk.close(call: 1, types: nil, why: "teardown")
        try await waitUntil("照原样听的：每一次变化") { whole.trace == ["-", "16000", "16000opus", "24000opus", "-"] }
        try await waitUntil("只听采样率的：采样率变了才有") { ratesOnly.trace == ["-", "16000", "24000", "-"] }
        await desk.stop()
    }

    /// 内置的那条路上的线要等这一通的声音连接坐下才算数：坐下之前不告诉听的人、交来的不往它身上送；
    /// 连接走了又不算数，再坐下又算。外面的通道那种线记上就算。
    func testALineThatNeedsTheAudioConnectionOnlyCountsWhileOneIsSeated() async throws {
        let desk = MicrophoneDesk()
        await desk.begin(notes: nil)
        let listener = Listener(desk.demands())
        try await waitUntil("听上了") { listener.trace == ["-"] }
        let outlet = Outlet()
        var line = outlet.line(call: 2, rate: 16000)
        line.needsOutlet = true
        await desk.open(line)
        var demand = await desk.demand
        XCTAssertNil(demand, "声音连接还没坐下：不算数")
        var tally = await desk.tally
        XCTAssertNil(tally.map { $0.sent })
        desk.deliver(Self.chunk(1), sampleRate: 16000)
        await desk.drain()

        let (seated, _) = InMemoryTransport.pair()
        let (other, _) = InMemoryTransport.pair()
        await desk.outletSeated(other, call: 1)
        demand = await desk.demand
        XCTAssertNil(demand, "别的通话的声音连接不算")
        await desk.outletSeated(seated, call: 2)
        try await waitUntil("坐下了：要") { listener.trace == ["-", "16000"] }
        desk.deliver(Self.chunk(2), sampleRate: 16000)
        try await waitUntil("坐下之后交来的才送") { await desk.tally?.sent == 1 }
        XCTAssertEqual(outlet.marks, [2], "坐下之前交来的那一块没有留到这时候")

        await desk.outletLeft(other, call: 2)
        demand = await desk.demand
        XCTAssertNotNil(demand, "走的不是坐着的那一条：不动")
        await desk.outletLeft(seated, call: 2)
        try await waitUntil("连接走了：不要") { listener.trace == ["-", "16000", "-"] }
        tally = await desk.tally
        XCTAssertNil(tally.map { $0.sent })
        desk.deliver(Self.chunk(3), sampleRate: 16000)
        await desk.drain()
        await desk.outletSeated(seated, call: 2)
        try await waitUntil("又坐下：要") { listener.trace == ["-", "16000", "-", "16000"] }
        tally = await desk.tally
        XCTAssertEqual(tally?.sent, 1, "不算数的那一阵交来的没有送")

        // 接收端自己把这条连接关了（手机停掉这一路、换了参数）：当场不算，不等那条连接的任务来说。之后那个
        // 任务才赶到说「走了」，什么都不动；别的连接被关不相干。
        await desk.outletClosed(other)
        demand = await desk.demand
        XCTAssertNotNil(demand, "关的是别的通话的连接：这一通照旧")
        await desk.outletClosed(seated)
        try await waitUntil("坐着的那条被关了：不要") { listener.trace == ["-", "16000", "-", "16000", "-"] }
        let (replacement, _) = InMemoryTransport.pair()
        await desk.outletSeated(replacement, call: 2)
        try await waitUntil("新的连接坐下：要") { listener.trace.count == 6 && listener.trace.last == "16000" }
        await desk.outletLeft(seated, call: 2)
        demand = await desk.demand
        XCTAssertNotNil(demand, "早先那条连接的任务晚到：坐着的已经是新的，不动")

        // 被新的一通顶掉：连接和线一起收掉。那一通坐着的声音连接也从账上拿掉——名下已经没有线了，留在账上只是
        // 白攥着一条连接（改坏检查里漏过网的一处）。
        let seatedBefore = await desk.outlet(call: 2)
        XCTAssertNotNil(seatedBefore, "前提：顶掉之前这一通的声音连接坐着")
        await desk.close(callsBefore: 3)
        try await waitUntil("顶掉了：不要") { listener.trace.last == "-" }
        let seatedAfter = await desk.outlet(call: 2)
        XCTAssertNil(seatedAfter, "顶掉的那一通坐着的声音连接从账上拿掉了")
        // 外面的通道那种线：记上就算数。
        await desk.open(Outlet().line(call: 3, rate: 24000))
        try await waitUntil("外面的通道：记上就要") { listener.trace.last == "24000" }
        await desk.stop()
    }

    /// 几条线同时在（没见过，但账上容得下）：最后记上的那条算数；它收掉了，轮到前一条。
    func testTheLineOpenedLastIsTheOneThatCounts() async throws {
        let desk = MicrophoneDesk()
        await desk.begin(notes: nil)
        let listener = Listener(desk.demands())
        try await waitUntil("听上了") { listener.trace == ["-"] }
        let (voice, other) = (Outlet(), Outlet())
        await desk.open(voice.line(type: 100, rate: 16000))
        await desk.open(other.line(type: 101, rate: 24000))
        desk.deliver(Self.chunk(5, rate: 24000), sampleRate: 24000)
        try await waitUntil("交给后记上的那条") { other.marks == [5] }

        await desk.close(call: 1, types: [101], why: "teardown")
        desk.deliver(Self.chunk(6), sampleRate: 16000)
        try await waitUntil("它收掉之后交给前一条") { voice.marks == [6] }
        try await waitUntil("听的人跟着变") { listener.trace == ["-", "16000", "24000", "16000"] }

        await desk.close(call: 2, types: nil, why: "callEnded")
        var census = await desk.census.lines
        XCTAssertEqual(census, 1, "别的通话的不动")
        await desk.close(call: 1, types: nil, why: "callEnded")
        census = await desk.census.lines
        XCTAssertEqual(census, 0)
        try await waitUntil("都收掉了") { listener.trace.last == "-" }
        await desk.stop()
    }

    /// 新的一通成立：比它早的通话名下的都收掉，而且那些通话再来记的不收（旧通话的控制连接可能还在处理
    /// 被顶掉之前收到的 SETUP）。
    func testASupersededCallLosesItsLinesAndCannotOpenMore() async throws {
        let notes = RecordingNotes()
        let desk = MicrophoneDesk()
        await desk.begin(notes: notes)
        let listener = Listener(desk.demands())
        try await waitUntil("听上了") { listener.trace == ["-"] }
        await desk.open(Outlet().line(call: 1))
        await desk.close(callsBefore: 2)
        try await waitUntil("上一通的收掉了") { listener.trace == ["-", "16000", "-"] }

        await desk.open(Outlet().line(call: 1))
        var census = await desk.census.lines
        XCTAssertEqual(census, 0, "被顶掉的那一通再来记，不收")
        await desk.open(Outlet().line(call: 2, rate: 24000))
        // 「比它早的」不含它自己：再说一遍「第 2 通成立了」，第 2 通名下的不动。
        await desk.close(callsBefore: 2)
        census = await desk.census.lines
        XCTAssertEqual(census, 1)
        try await waitUntil("新的一通要了") { listener.trace == ["-", "16000", "-", "24000"] }
        XCTAssertEqual(
            microphoneNotes(notes, with: ["call", "state", "why"]),
            ["call=1 state=wanted", "call=1 state=released why=superseded", "call=2 state=wanted"])
        await desk.stop()
    }

    /// 不听了（任务取消、流丢掉），登记自己除掉；账本没了，还在听的人的流结束。
    func testListenersAreForgottenAndTheStreamEndsWithTheDesk() async throws {
        var desk: MicrophoneDesk? = MicrophoneDesk()
        await desk?.begin(notes: nil)
        let leaving = Listener(try XCTUnwrap(desk).demands())
        let staying = Listener(try XCTUnwrap(desk).demands())
        try await waitUntil("两个人都听上了") { leaving.trace == ["-"] && staying.trace == ["-"] }
        var count = await desk?.census.listeners
        XCTAssertEqual(count, 2)

        leaving.stopListening()
        do {
            let watched = try XCTUnwrap(desk)
            try await waitUntil("不听的那个除名了") { await watched.census.listeners == 1 }
        }
        count = await desk?.census.listeners
        XCTAssertEqual(count, 1)

        await desk?.stop()
        XCTAssertFalse(staying.streamEnded, "喊停不结束流：再开工接着听")
        desk = nil
        try await waitUntil("账本没了，流结束") { staying.streamEnded }
    }

    // MARK: 送声音

    /// 交来的按先后一块一块送；采样率、块长和手机要的对不上的不收。收掉的时候记下各有多少。
    func testChunksGoOutInOrderAndOnlyInTheShapeThePhoneAskedFor() async throws {
        let notes = RecordingNotes()
        let desk = MicrophoneDesk()
        await desk.begin(notes: notes)
        let outlet = Outlet()
        await desk.open(outlet.line(rate: 16000))

        // 一口气交来的不超过排得下的那 4 块（再多就要丢最旧的了，那是另一条用例）。
        desk.deliver(Self.chunk(1), sampleRate: 16000)
        desk.deliver(Self.chunk(2).dropLast(2), sampleRate: 16000)
        desk.deliver(Self.chunk(3, rate: 24000), sampleRate: 24000)
        desk.deliver(Self.chunk(4), sampleRate: 24000)
        try await waitUntil("头四块处理完") { await desk.tally?.refused == 3 }
        desk.deliver(Self.chunk(5), sampleRate: 16000)
        desk.deliver(Data(), sampleRate: 16000)
        desk.deliver(Self.chunk(6), sampleRate: 16000)
        try await waitUntil("对得上的三块都送了") { await desk.tally?.sent == 3 }
        XCTAssertEqual(outlet.marks, [1, 5, 6])

        await desk.close(call: 1, types: nil, why: "teardown")
        let fields = ["state", "rate", "codec", "path", "why", "sent", "dropped", "refused", "lost"]
        XCTAssertEqual(
            microphoneNotes(notes, with: fields),
            [
                "state=wanted rate=16000 codec=pcm path=outside",
                "state=released why=teardown sent=3 dropped=0 refused=4 lost=0",
            ])
        await desk.stop()
    }

    /// 送得慢的时候不攒：排着的最多 4 块，再来就丢最旧的。说话不会越来越晚。
    func testTheBacklogHoldsFourChunksAndDropsTheOldest() async throws {
        let notes = RecordingNotes()
        let desk = MicrophoneDesk()
        await desk.begin(notes: notes)
        let outlet = Outlet()
        await desk.open(outlet.line())
        outlet.hold()

        desk.deliver(Self.chunk(0), sampleRate: 16000)
        try await waitUntil("头一块正在送（按住了）") { outlet.sendsEntered == 1 }
        for mark in 1...9 { desk.deliver(Self.chunk(mark), sampleRate: 16000) }
        outlet.release()
        try await waitUntil("放行之后送完") { await desk.tally?.sent == 5 }
        XCTAssertEqual(outlet.marks, [0, 6, 7, 8, 9], "正在送的那一块，和最新的 4 块")
        XCTAssertEqual(MicrophoneDesk.backlogLimit, 4)

        await desk.close(call: 1, types: nil, why: "teardown")
        XCTAssertEqual(
            microphoneNotes(notes, with: ["state", "sent", "dropped", "refused", "lost"]),
            ["state=wanted", "state=released sent=5 dropped=5 refused=0 lost=0"])
        await desk.stop()
    }

    /// 没有线在要的时候交来的丢掉，不留到下一次有人要；那条路说「没处送」的另记一个数。
    func testChunksWithNobodyAskingAreDroppedAndTheOnesWithNoWayOutAreCounted() async throws {
        let notes = RecordingNotes()
        let desk = MicrophoneDesk()
        await desk.begin(notes: notes)
        desk.deliver(Self.chunk(1), sampleRate: 16000)
        desk.deliver(Self.chunk(2), sampleRate: 16000)
        await desk.drain()

        let outlet = Outlet()
        await desk.open(outlet.line())
        desk.deliver(Self.chunk(3), sampleRate: 16000)
        try await waitUntil("有人要之后交来的才送") { await desk.tally?.sent == 1 }
        XCTAssertEqual(outlet.marks, [3], "没人要的时候交来的那两块没有留到这时候")

        outlet.refuse()
        desk.deliver(Self.chunk(4), sampleRate: 16000)
        desk.deliver(Self.chunk(5), sampleRate: 16000)
        try await waitUntil("两块都没处送") { await desk.tally?.lost == 2 }
        XCTAssertEqual(outlet.sendsEntered, 3)
        await desk.close(call: 1, types: nil, why: "teardown")
        XCTAssertEqual(
            microphoneNotes(notes, with: ["state", "sent", "dropped", "refused", "lost"]),
            ["state=wanted", "state=released sent=1 dropped=0 refused=0 lost=2"])
        await desk.stop()
    }

    /// 喊停：线都收掉、听的人听到「不要」，之后来记的、交来的都不收；再开工照常。
    func testStoppingReleasesEverythingAndBeginningAgainWorks() async throws {
        let notes = RecordingNotes()
        let desk = MicrophoneDesk()
        await desk.begin(notes: notes)
        let listener = Listener(desk.demands())
        try await waitUntil("听上了") { listener.trace == ["-"] }
        let before = Outlet()
        await desk.open(before.line())
        await desk.close(callsBefore: 5)
        await desk.open(before.line(call: 5))
        await desk.stop()
        try await waitUntil("喊停之后听到不要") { listener.trace == ["-", "16000", "-", "16000", "-"] }
        XCTAssertEqual(
            microphoneNotes(notes, with: ["call", "state", "why"]).last, "call=5 state=released why=stopped")

        await desk.open(Outlet().line(call: 5))
        let census = await desk.census.lines
        XCTAssertEqual(census, 0, "喊停之后来记的不收")
        desk.deliver(Self.chunk(1), sampleRate: 16000)

        await desk.begin(notes: notes)
        let after = Outlet()
        // 通话的号从头数：上一次开工时被顶掉过的号，这一次照样收。
        await desk.open(after.line(call: 1, rate: 24000))
        desk.deliver(Self.chunk(2, rate: 24000), sampleRate: 24000)
        try await waitUntil("再开工之后照常送") { await desk.tally?.sent == 1 }
        XCTAssertEqual(after.marks, [2])
        XCTAssertEqual(before.marks, [], "喊停期间交来的那一块没有留到后面")
        let refused = await desk.tally?.refused
        XCTAssertEqual(refused, 0, "……也没有排着等到再开工")
        try await waitUntil("同一个人接着听到") { listener.trace.last == "24000" }
        var working = await desk.census.working
        XCTAssertTrue(working)
        await desk.stop()
        working = await desk.census.working
        XCTAssertFalse(working)
    }

    // MARK: 内置的那条路

    /// 内置的路：交来的小端 PCM 换成大端，照上行的规矩封好，经这一通坐着的那条声音连接送出去；手机那头用
    /// 这一路的流号拆得开，序号、时刻、计数器从 0 起一包一包往上走。没有坐着的连接时说「没处送」。
    func testTheBuiltInPathSealsBigEndianPacketsOntoTheSeatedAudioConnection() async throws {
        let desk = MicrophoneDesk()
        await desk.begin(notes: nil)
        let secret = Data((0..<32).map { UInt8($0) })
        let microphone = BuiltInMicrophone(
            desk: desk, call: 3, sharedSecret: secret, connectionID: 0x51,
            format: CarPlayMicrophoneFormat(sampleRate: 16000, opus: false))
        var handed = await microphone.send(Self.chunk(1))
        XCTAssertFalse(handed, "这一通还没有声音连接坐下：没处送")

        let (receiverEnd, phoneEnd) = InMemoryTransport.pair()
        let (otherEnd, _) = InMemoryTransport.pair()
        await desk.outletSeated(otherEnd, call: 4)
        handed = await microphone.send(Self.chunk(1))
        XCTAssertFalse(handed, "别的通话的声音连接不算")
        await desk.outletSeated(receiverEnd, call: 3)

        var incoming = phoneEnd.incoming.makeAsyncIterator()
        let inlet = PhoneMicrophoneInlet(sharedSecret: secret, connectionID: 0x51)
        for index in 0..<3 {
            handed = await microphone.send(Self.chunk(100 + index))
            XCTAssertTrue(handed)
            let arrived = await incoming.next()
            let wire = try XCTUnwrap(arrived)
            let packet = try inlet.open(wire)
            XCTAssertEqual(packet.payloadType, 100)
            XCTAssertEqual(packet.sequence, UInt16(index))
            XCTAssertEqual(packet.timestamp, UInt32(index * 320), "每包 20 毫秒：16 kHz 下 320 个采样")
            XCTAssertEqual(packet.counter, UInt64(index))
            XCTAssertEqual(packet.payload.count, 640)
            XCTAssertEqual(packet.littleEndianPCM, Self.chunk(100 + index), "换回小端就是交来的那一块")
            XCTAssertEqual(
                Array(packet.payload.prefix(2)), [UInt8((100 + index) >> 8), UInt8((100 + index) & 0xFF)],
                "线上是大端")
            XCTAssertThrowsError(
                try PhoneMicrophoneInlet(sharedSecret: secret, connectionID: 0x52).open(wire), "别的流号拆不开")
        }

        // 别的连接走了不动它；说一遍「第 3 通成立了」也不动它（顶掉的是比它早的）；它自己走了，就又没处送了。
        await desk.outletLeft(otherEnd, call: 3)
        await desk.close(callsBefore: 3)
        handed = await microphone.send(Self.chunk(9))
        XCTAssertTrue(handed)
        await desk.outletLeft(receiverEnd, call: 3)
        handed = await microphone.send(Self.chunk(9))
        XCTAssertFalse(handed)

        // 被新的一通顶掉之后，旧通话的连接再坐下也不算。
        await desk.close(callsBefore: 5)
        await desk.outletSeated(receiverEnd, call: 3)
        handed = await microphone.send(Self.chunk(9))
        XCTAssertFalse(handed)
        await desk.stop()
    }
}
