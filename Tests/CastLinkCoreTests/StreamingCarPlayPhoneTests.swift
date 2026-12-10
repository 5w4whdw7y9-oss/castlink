import BinaryPlist
import CarPlayCrypto
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback

/// `StreamingCarPlayPhone`：握手走完之后一帧一帧往接收端送的虚拟手机（预览工具拿它把现编的码流按 CarPlay 的
/// 样子送进产品的接收端）。这里验它和接收端接得上：帧按先后到、命令收得到也答了、挂断之后还能再打。
final class StreamingCarPlayPhoneTests: XCTestCase {
    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    private let startCode = Data([0, 0, 0, 1])

    private final class Commands: @unchecked Sendable {
        private let lock = NSLock()
        private var types: [String] = []

        func note(_ command: BinaryPlist.Value) {
            guard case .dict(let fields) = command, case .string(let type)? = fields["type"] else { return }
            lock.withLock { types.append(type) }
        }

        var seen: [String] { lock.withLock { types } }
    }

    private struct Rig {
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
        let source: CarPlayLoopbackSource
        let phone: StreamingCarPlayPhone
        let commands = Commands()

        init() {
            let accessory = CarPlayCrypto.generateEd25519()
            let controller = CarPlayCrypto.generateEd25519()
            let controllerID = Data("iphone".utf8)
            source = CarPlayLoopbackSource(
                accessoryID: Data("castlink".utf8), accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey, knownControllers: [controllerID: controller.publicKey])
            phone = StreamingCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controller.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 5)
        }

        func connect(sps: Data, pps: Data) async throws {
            let commands = self.commands
            try await phone.connect(env: env, host: "carplay-receiver", sps: sps, pps: pps) {
                commands.note($0)
            }
        }
    }

    /// 从帧流里取接下来的 `count` 帧画面。
    private func take(_ count: Int, from iterator: inout AsyncStream<MediaFrame>.AsyncIterator) async
        -> [VideoFrame]
    {
        var frames: [VideoFrame] = []
        while frames.count < count, let frame = await iterator.next() {
            if case .video(let video) = frame { frames.append(video) }
        }
        return frames
    }

    /// 一帧一帧送：每帧按先后到——不带参数集的关键帧被接收端补上，增量帧原样；开流时的参数集不单独成帧。
    func testFramesSentOneByOneArriveInOrder() async throws {
        let rig = Rig()
        let stream = try await rig.source.start(prefer: .hd1080p30, env: rig.env)
        var iterator = stream.makeAsyncIterator()
        try await rig.connect(sps: sps, pps: pps)

        let parameterSets = startCode + sps + startCode + pps
        let idr = startCode + Data([0x65, 0x88, 0x01])
        var sent: [Data] = [idr]
        try await rig.phone.send(idr)
        for index in 0..<20 {
            let delta = startCode + Data([0x41, 0x9A, UInt8(index)])
            sent.append(delta)
            try await rig.phone.send(delta)
        }
        try await rig.phone.send(idr)

        let received = await take(22, from: &iterator)
        XCTAssertEqual(received.count, 22)
        XCTAssertEqual(received[0].annexB, parameterSets + idr, "关键帧前面补上了参数集")
        XCTAssertEqual(received[1...20].map(\.annexB), Array(sent[1...]), "增量帧原样、按先后")
        XCTAssertEqual(received[21].annexB, parameterSets + idr, "后来的关键帧也补")
        XCTAssertEqual(received.map(\.keyframe), [true] + Array(repeating: false, count: 20) + [true])

        await rig.phone.close()
        await rig.source.stop()
    }

    /// 接收端经事件通道发来的命令手机收得到（按先后），而且每条都答了：接收端要关键帧、送触控。
    func testCommandsFromTheReceiverReachThePhone() async throws {
        let rig = Rig()
        _ = try await rig.source.start(prefer: .hd1080p30, env: rig.env)
        try await rig.connect(sps: sps, pps: pps)
        try await rig.phone.send(startCode + Data([0x65, 0x88, 0x01]))

        // 头一条是事件通道的开场（此刻的昼夜：白天）。等它到了再送下面两条：手机连上事件口和接收端把这条连接
        // 挂上是两边各走各的，昼夜要是赶在挂上之前报，开场说的就是报来的那个值、后面不再单发——手机一共只收到
        // 两条（整机负载高的时候撞到过，这条用例等第三条等到超时）。
        let commands = rig.commands
        try await waitUntil("手机收到事件通道的开场") { !commands.seen.isEmpty }
        await rig.source.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5))))
        await rig.source.inject(.nightMode(true))
        try await waitUntil("手机收到开场之后的两条命令") { commands.seen.count >= 3 }
        XCTAssertEqual(commands.seen, ["setNightMode", "hidSendReport", "setNightMode"])

        await rig.phone.close()
        await rig.source.stop()
    }

    /// 挂断之后再打一通（参数集换了：里面的码流换了尺寸）：接收端当成新的一通，关键帧前面补的是新的参数集。
    func testHangingUpAndCallingAgainWithNewParameterSets() async throws {
        let rig = Rig()
        let stream = try await rig.source.start(prefer: .hd1080p30, env: rig.env)
        var iterator = stream.makeAsyncIterator()
        let idr = startCode + Data([0x65, 0x88, 0x01])

        try await rig.connect(sps: sps, pps: pps)
        try await rig.phone.send(idr)
        let first = await take(1, from: &iterator)
        XCTAssertEqual(first.map(\.annexB), [startCode + sps + startCode + pps + idr])
        await rig.phone.close()

        let newSPS = Data([0x67, 0x42, 0x00, 0x28, 0xCD])
        try await rig.connect(sps: newSPS, pps: pps)
        try await rig.phone.send(idr)
        let second = await take(1, from: &iterator)
        XCTAssertEqual(
            second.map(\.annexB), [startCode + newSPS + startCode + pps + idr], "新的一通用新的参数集")

        await rig.phone.close()
        await rig.source.stop()
    }

    /// 手机收到的麦克风声音包，按先后（拆不开的记成 nil）。
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var packets: [PhoneMicrophoneInlet.Packet?] = []
        func add(_ packet: PhoneMicrophoneInlet.Packet?) { lock.withLock { packets.append(packet) } }
        var all: [PhoneMicrophoneInlet.Packet?] { lock.withLock { packets } }
    }

    /// 接收端说的「要 / 不要」，按先后写成 `-`、`16000`。
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var heard: [String] = []
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<MicrophoneRequest?>) {
            let task = Task { [weak self] in
                for await request in stream { self?.note(request.map { "\($0.sampleRate)" } ?? "-") }
            }
            lock.withLock { self.task = task }
        }

        private func note(_ value: String) { lock.withLock { heard.append(value) } }
        var trace: [String] { lock.withLock { heard } }
        func stop() { lock.withLock { task }?.cancel() }
    }

    /// 20 毫秒的一块（单声道、16 位小端），头一个采样是记号。
    private func chunk(_ mark: Int, rate: Int) -> Data {
        var pcm = Data(capacity: rate / 50 * 2)
        for index in 0..<(rate / 50) {
            let sample = UInt16(truncatingIfNeeded: mark &+ index &* 3)
            pcm.append(UInt8(sample & 0xFF))
            pcm.append(UInt8(sample >> 8))
        }
        return pcm
    }

    /// 一块一块交给接收端，直到手机收到了 `count` 包为止（手机的声音连接在接收端那头坐下之前交的没处送，
    /// 所以不是交几块就收到几块）。交一块、等它到（最多等一小会儿）再交下一块：一次只有一块在路上，不会因为
    /// 排不下被挤掉。返回交过的每一块。
    private func deliver(
        until count: Int, rate: Int, to source: CarPlayLoopbackSource, heard: Heard, from first: Int,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> [Data] {
        var delivered: [Data] = []
        var mark = first
        let deadline = Date().addingTimeInterval(30)
        while heard.all.count < count {
            guard Date() < deadline else {
                XCTFail("交了 \(delivered.count) 块，手机只收到 \(heard.all.count) 包", file: file, line: line)
                break
            }
            let pcm = chunk(mark, rate: rate)
            delivered.append(pcm)
            let before = heard.all.count
            source.deliverMicrophoneAudio(MicrophoneAudio(sampleRate: rate, pcm: pcm))
            mark += 1
            for _ in 0..<100 where heard.all.count == before {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        return delivered
    }

    /// 手机向车要麦克风的声音：接收端说「要」；交给接收端的声音手机收得到——拆得开、先后不乱、内容是交去的；
    /// 手机说不要了，接收端说「不要」；换一个采样率再要一次也行。
    func testThePhoneAsksForTheMicrophoneHearsItAndLetsGo() async throws {
        let rig = Rig()
        _ = try await rig.source.start(prefer: .hd1080p30, env: rig.env)
        let requests = Requests(rig.source.microphoneRequests())
        try await rig.connect(sps: sps, pps: pps)
        try await waitUntil("先听到不要") { requests.trace == ["-"] }

        let heard = Heard()
        let accepted = try await rig.phone.askForMicrophone(env: rig.env, sampleRate: 24000) { heard.add($0) }
        XCTAssertTrue(accepted)
        try await waitUntil("接收端说要 24000") { requests.trace == ["-", "24000"] }

        let delivered = try await deliver(until: 3, rate: 24000, to: rig.source, heard: heard, from: 100)
        let packets = heard.all.prefix(3).compactMap { $0 }
        XCTAssertEqual(packets.count, 3, "三包都拆得开")
        XCTAssertEqual(packets.map(\.payloadType), [100, 100, 100])
        XCTAssertEqual(packets.map(\.sequence), [0, 1, 2], "头一包就是序号 0：没处送的那几块不占序号")
        XCTAssertEqual(packets.map(\.timestamp), [0, 480, 960], "24 kHz 的 20 毫秒是 480 个采样")
        // 收到的是交去的里面连着的三块（前面可能有几块赶在声音连接坐下之前，没处送）。
        let got = packets.map(\.littleEndianPCM)
        let start = try XCTUnwrap(delivered.firstIndex(of: got[0]))
        XCTAssertEqual(got, Array(delivered[start...].prefix(3)), "坐下之后交的头三块都到了，先后不乱")

        let whileAsking = await rig.source.microphoneCensus
        XCTAssertEqual(whileAsking.lines, 1, "前提：这一路在接收端记着")
        try await rig.phone.releaseMicrophone()
        try await waitUntil("手机不要了") { requests.trace == ["-", "24000", "-"] }
        // 手机是明说「这一路不要了」（TEARDOWN 流 100），不是光把声音连接一关——光关连接的话接收端只是不算它在要，
        // 这一路还记在账上。停的也确实是流 100，不是画面那一路。（改坏检查里漏过网的两处。）
        let source = rig.source
        try await waitUntil("这一路在接收端销了账") { await source.microphoneCensus.lines == 0 }
        try await rig.phone.releaseMicrophone()

        let again = Heard()
        let second = try await rig.phone.askForMicrophone(
            env: rig.env, audioType: "telephony", sampleRate: 16000
        ) { again.add($0) }
        XCTAssertTrue(second)
        try await waitUntil("再要一次") { requests.trace == ["-", "24000", "-", "16000"] }
        _ = try await deliver(until: 1, rate: 16000, to: rig.source, heard: again, from: 200)
        XCTAssertEqual(again.all.first??.payload.count, 640)
        XCTAssertEqual(again.all.first??.sequence, 0, "新的一路从头数")

        await rig.phone.close()
        try await waitUntil("挂断了也是不要") { requests.trace.last == "-" }
        requests.stop()
        await rig.source.stop()
    }

    /// 没打通时要麦克风：抛错；没有的采样率：抛错，不发请求。
    func testAskingForTheMicrophoneNeedsACallAndAKnownRate() async throws {
        let rig = Rig()
        do {
            _ = try await rig.phone.askForMicrophone(env: rig.env) { _ in }
            XCTFail("没打通时要麦克风应该抛错")
        } catch {}
        _ = try await rig.source.start(prefer: .hd1080p30, env: rig.env)
        try await rig.connect(sps: sps, pps: pps)
        do {
            _ = try await rig.phone.askForMicrophone(env: rig.env, sampleRate: 22050) { _ in }
            XCTFail("没有 22050 Hz 这种格式")
        } catch {}
        // 没在要的时候说不要：什么都不做。
        try await rig.phone.releaseMicrophone()
        await rig.phone.close()
        await rig.source.stop()
    }

    /// 没打通、或者挂断之后发帧：抛错，不挂住。
    func testSendingWithoutACallThrows() async throws {
        let rig = Rig()
        do {
            try await rig.phone.send(startCode + Data([0x65]))
            XCTFail("没打通时发帧应该抛错")
        } catch {}
        _ = try await rig.source.start(prefer: .hd1080p30, env: rig.env)
        try await rig.connect(sps: sps, pps: pps)
        await rig.phone.close()
        do {
            try await rig.phone.send(startCode + Data([0x65]))
            XCTFail("挂断之后发帧应该抛错")
        } catch {}
        await rig.phone.close()
        await rig.source.stop()
    }

    /// 接收端没在听：打不通，抛错。
    func testConnectingToNobodyThrows() async throws {
        let rig = Rig()
        do {
            try await rig.connect(sps: sps, pps: pps)
            XCTFail("接收端没起来时不该打得通")
        } catch {}
    }
}
