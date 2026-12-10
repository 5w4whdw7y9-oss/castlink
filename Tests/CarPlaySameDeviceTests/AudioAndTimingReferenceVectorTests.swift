import BinaryPlist
import CarPlayReceiverControl
import CarPlaySameDevice
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlayLoopback
@testable import Simulation

/// 声音 UDP 接收与对时通道的独立参考字节对照与健壮性回归用例（
/// 向量由 `Tools/reference-vectors/audio_timing_vectors.py` 独立生成）。
final class AudioAndTimingReferenceVectorTests: XCTestCase {
    private let secret = hex("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")

    func testEveryAudioOutputFormatBitAdvertisedInInfoIsRecognizedByCarPlayAudioFormat() throws {
        let info = CarPlayReceiverInfo.infoPlist(
            config: CarPlayReceiverInfo.Config(
                name: "CastLink", deviceID: "11:22:33:44:55:66", width: 1920, height: 1080,
                audioEnabled: true))
        guard case .dict(let root) = info,
            case .array(let entries)? = root["audioFormats"]
        else {
            return XCTFail("/info 应包含 audioFormats 数组")
        }
        XCTAssertEqual(entries.count, 9)
        var checkedOutputBits: Set<UInt64> = []
        var checkedInputBits: Set<UInt64> = []
        for entry in entries {
            guard case .dict(let dict) = entry else { continue }
            if let mask = dict["audioOutputFormats"]?.bits64 {
                var remaining = mask
                while remaining != 0 {
                    let bit = remaining & (~remaining &+ 1)
                    remaining &= remaining &- 1
                    let format = try CarPlayAudioFormat(bits: bit)
                    XCTAssertGreaterThan(format.sampleRate, 0)
                    XCTAssertTrue((1...2).contains(format.channels))
                    if format.codec == .pcm {
                        let decoder = CarPlayWirePCMDecoder(
                            sampleRate: format.sampleRate, channels: format.channels)
                        let oneFrame = Data(repeating: 0x12, count: format.channels * 2)
                        XCTAssertEqual(try decoder.decode(oneFrame).count, oneFrame.count)
                    }
                    checkedOutputBits.insert(bit)
                }
            }
            if let inMask = dict["audioInputFormats"]?.bits64 {
                var remaining = inMask
                while remaining != 0 {
                    let bit = remaining & (~remaining &+ 1)
                    remaining &= remaining &- 1
                    let format = try CarPlayAudioFormat(bits: bit)
                    XCTAssertEqual(format.channels, 1, "麦克风输入格式须为单声道")
                    XCTAssertNotEqual(format.codec, .aacLC, "麦克风输入格式不应声明 AAC")
                    checkedInputBits.insert(bit)
                }
            }
        }
        XCTAssertGreaterThanOrEqual(checkedOutputBits.count, 10, "应逐位核对 /info 声明的全部输出声音格式位")
        XCTAssertGreaterThanOrEqual(checkedInputBits.count, 4, "应逐位核对 /info 声明的全部输入声音格式位")
    }

    func testTimingPacketsMatchIndependentReferenceWireVectors() async throws {
        // 2026 年 NTP 时间戳（4005468800.5 = 0xEEBE9A8080000000，最高位恒为 1）。
        let originUnix = 1_796_480_000.5
        let expectedT1Hex = "eebe9a8080000000"
        let expectedReq210 = Self.hex(
            "80d200070000000000000000000000000000000000000000eebe9a8080000000")
        let reply211 = Self.hex(
            "80d3000700000000eebe9a8080000000eebe9a80c28f6000eebe9a80c28f6000")

        XCTAssertEqual(
            CarPlayMediaTiming.encodeNTP(originUnix + CarPlayMediaTiming.ntpEpochDeltaSeconds),
            Self.hex(expectedT1Hex))

        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("10.0.0.2")
        let phoneHost = network.host("10.0.0.1")
        let phoneSocket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let clock = VirtualClock()

        let timing = try CarPlayMediaTiming(
            datagrams: receiverHost, clock: clock,
            peer: DatagramEndpoint(host: "10.0.0.1", port: phoneSocket.localPort),
            originUnixSeconds: originUnix)
        await timing.start()

        // 1. 发出的 210 探测报文与独立 Python 向量逐字节一致。
        let phoneInbox = CarPlayTestStreamInbox(phoneSocket.incoming)
        defer { phoneInbox.cancel() }
        let probe = try await phoneInbox.next(description: "第 1 次 210 探测")
        XCTAssertEqual(probe.data, expectedReq210)

        // 2. 回传 211（模拟 RTT 20ms、对端快 +250ms），核对 offset 修正精度。
        let armed1 = await waitUntil { clock.pendingCount >= 1 }
        XCTAssertTrue(armed1, "第 1 次探测后应挂上下一次周期定时器")
        clock.advance(by: .milliseconds(20))
        try await phoneSocket.send(
            reply211, to: DatagramEndpoint(host: "10.0.0.2", port: timing.localPort))
        let synced = await waitUntil { abs(await timing.currentOffsetSeconds - 0.25) < 0.001 }
        XCTAssertTrue(synced)

        // 3. RTT >= 1.0 s 或回显不匹配的 211 必须忽略（不破坏已采纳的 offset）。
        clock.advance(by: .milliseconds(980))  // 触发第 2 次 210 探测
        let probe2 = try await phoneInbox.next(description: "第 2 次 210 探测")
        XCTAssertEqual(probe2.data[1], 210)
        // 必须等被测任务在 await send 之后挂上下一个定时器再拨钟，防高负载下抢跑导致第 3 次探测永远不发。
        let armed2 = await waitUntil { clock.pendingCount >= 1 }
        XCTAssertTrue(armed2, "第 2 次探测后应挂上第 3 次周期定时器")
        // 用本轮 t1 构造 RTT = 1.2s (>= 1.0s) 的 211（同步消耗第 3 次周期 210 探测）。
        clock.advance(by: .milliseconds(1200))
        let probe3 = try await phoneInbox.next(description: "第 3 次 210 探测")
        XCTAssertEqual(probe3.data[1], 210)
        try await phoneSocket.send(
            reply211, to: DatagramEndpoint(host: "10.0.0.2", port: timing.localPort))
        let offsetAfterBad = await timing.currentOffsetSeconds
        XCTAssertEqual(offsetAfterBad, 0.25, accuracy: 0.002)

        // 4. 手机发 210 请求，接收端回 32 字节 211：头部 80 d3 00 07 00 00 00 00 + 原样回显 [24..<32]。
        let customStamp = Self.hex("f001020304050607")
        let reqFromPhone = Data([0x80, 210, 0, 7]) + Data(count: 20) + customStamp
        try await phoneSocket.send(
            reqFromPhone, to: DatagramEndpoint(host: "10.0.0.2", port: timing.localPort))
        let answer = try await phoneInbox.next(description: "对手机 210 的 211 应答")
        XCTAssertEqual(answer.data.count, 32)
        XCTAssertEqual(answer.data.prefix(8), Data([0x80, 211, 0, 7, 0, 0, 0, 0]))
        XCTAssertEqual(Data(answer.data[8..<16]), customStamp)

        await timing.stop()
        await phoneSocket.close()
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    func testUDPAudioEndToEndDecryptsIndependentWirePacketAndSwapsBEPCMToLE() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("10.0.0.2")
        let phoneSocket = try network.host("10.0.0.1").bind(port: 0, options: DatagramOptions())
        let pcm48kStereo = try CarPlayAudioFormat(bits: 32768)

        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost, sharedSecret: secret, peerHost: "10.0.0.1",
            streamType: 100, audioType: "media", connectionID: 1234, format: pcm48kStereo)
        let frames = await receiver.start()

        // 喂入独立 Python 向量（BE L16 12 34 ff ff 80 00 7f ff → LE L16 34 12 ff ff 00 80 ff 7f）。
        let wire = Self.hex(
            "806000010000040011223344374b146082b98f2a2e80f6affd8dfb0c496dbe01b52c2edb0200000000000000")
        try await phoneSocket.send(
            wire, to: DatagramEndpoint(host: "10.0.0.2", port: receiver.dataPort))

        // 同时向 controlPort 发包，确认排空任务正常消费、不影响数据面且 stop 干净释放。
        for i in 0..<8 {
            try await phoneSocket.send(
                Data([0x80, 0xD5, 0, UInt8(i)]),
                to: DatagramEndpoint(host: "10.0.0.2", port: receiver.controlPort))
        }

        let frameInbox = CarPlayTestStreamInbox(frames)
        defer { frameInbox.cancel() }
        let frame = try await frameInbox.next(description: "解码后的 PCM 音频帧")
        XCTAssertEqual(frame.encoding, .pcm)
        XCTAssertEqual(frame.sampleRate, 48000)
        XCTAssertEqual(frame.channels, 2)
        XCTAssertEqual(frame.payload, Self.hex("3412ffff0080ff7f"))

        await receiver.stop()
        await phoneSocket.close()
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    func testTelephonyAdapterReportsFeedbackWhileNotForwardingAudioToSink() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("10.0.0.2")
        let phoneSocket = try network.host("10.0.0.1").bind(port: 0, options: DatagramOptions())
        let hooks = CarPlaySameDeviceMediaHooks.make(datagrams: receiverHost, clock: VirtualClock())
        let makeAudio = try XCTUnwrap(hooks.makeAudio)
        let channel = try makeAudio(
            .init(
                call: 1, sharedSecret: secret, peerHost: "10.0.0.1", streamType: 100,
                audioType: "telephony", connectionID: 1234, formatBits: 32768, fields: .dict([:])))

        let stream = await channel.start()
        let wire = Self.hex(
            "806000010000040011223344374b146082b98f2a2e80f6affd8dfb0c496dbe01b52c2edb0200000000000000")
        try await phoneSocket.send(
            wire, to: DatagramEndpoint(host: "10.0.0.2", port: channel.dataPort))

        let gotFeedback = await waitUntil {
            guard case .dict(let dict)? = await channel.feedback(ntpTimestamp: 0xEEBE_9A80_8000_0000) else {
                return false
            }
            return dict["sampleTime"] == .integer(1024)
        }
        XCTAssertTrue(gotFeedback, "通话流虽不外发车机，仍应照参考上报 /feedback 同步时间戳")

        await channel.stop()
        await phoneSocket.close()
        let streamInbox = CarPlayTestStreamInbox(stream)
        defer { streamInbox.cancel() }
        let forwarded = try await streamInbox.nextOrEnd(description: "通话流停止后应无转发帧且结束")
        XCTAssertNil(forwarded)
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    private func waitUntil(
        attempts: Int = 400, condition: @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    private static func hex(_ text: String) -> Data {
        var out = Data()
        out.reserveCapacity(text.count / 2)
        var i = text.startIndex
        while i < text.endIndex {
            let next = text.index(i, offsetBy: 2)
            out.append(UInt8(text[i..<next], radix: 16)!)
            i = next
        }
        return out
    }
}

/// 带时限的 `AsyncStream` 接收盒：避免用例里的 `await iterator.next` 在高负载漏触发时无限挂起。
final class CarPlayTestStreamInbox<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [Element] = []
    private var ended = false
    private var drainTask: Task<Void, Never>?

    init(_ stream: AsyncStream<Element>) {
        drainTask = Task { [weak self] in
            for await item in stream {
                guard let self else { return }
                self.lock.withLock { self.buffer.append(item) }
            }
            self?.lock.withLock { self?.ended = true }
        }
    }

    func next(
        timeoutAttempts: Int = 5000, description: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> Element {
        guard
            let item = try await nextOrEnd(
                timeoutAttempts: timeoutAttempts, description: description, file: file, line: line)
        else {
            XCTFail("流已提前结束，未收到：\(description)", file: file, line: line)
            throw ProtocolError.closed
        }
        return item
    }

    /// 限时取下一项；流正常结束返回 `nil`，超时则失败并抛 `ProtocolError.timedOut`。
    func nextOrEnd(
        timeoutAttempts: Int = 5000, description: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> Element? {
        for _ in 0..<timeoutAttempts {
            let snapshot: (item: Element?, isEnded: Bool) = lock.withLock {
                if !buffer.isEmpty { return (buffer.removeFirst(), false) }
                return (nil, ended)
            }
            if let item = snapshot.item { return item }
            if snapshot.isEnded { return nil }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("等待超时，未收到：\(description)", file: file, line: line)
        throw ProtocolError.timedOut("等待超时：\(description)")
    }

    func cancel() {
        drainTask?.cancel()
        drainTask = nil
    }
}
