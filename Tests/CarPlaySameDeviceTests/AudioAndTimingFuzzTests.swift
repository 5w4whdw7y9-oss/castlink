import CarPlayCrypto
import CarPlaySameDevice
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 声音 UDP 接收器（`CarPlayUDPAudioReceiver` / `CarPlayWirePCMDecoder`）与对时通道
/// （`CarPlayMediaTiming`）的乱字节、变异与边界模糊测试。
final class AudioAndTimingFuzzTests: XCTestCase {
    private static func iterations(defaultCount: Int) -> Int {
        guard let raw = ProcessInfo.processInfo.environment["CASTLINK_FUZZ_ITERS"],
            let n = Int(raw), n > 0
        else { return defaultCount }
        return n
    }

    private struct RNG {
        var state: UInt64
        init() {
            if let raw = ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"],
                let s = UInt64(raw)
            {
                state = s
            } else {
                state = 20_261_205
            }
        }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func bytes(count: Int) -> Data {
            var d = Data(count: count)
            for i in 0..<count { d[i] = UInt8(truncatingIfNeeded: next()) }
            return d
        }
    }

    private func nonZeroSlice(_ data: Data, prefixLen: Int = 7) -> Data {
        var padded = Data(repeating: 0xF0, count: prefixLen)
        padded.append(data)
        padded.append(Data(repeating: 0x0F, count: 3))
        return padded[prefixLen..<(prefixLen + data.count)]
    }

    // MARK: - 1. NTP 编解码边界与专项回归（NaN / Infinity / 越界浮点不再触发浮点转整型陷阱）

    func testNTPEncodeDecodeEdgeValuesAndFuzzNeverCrash() {
        // 修复前 `encodeNTP(.nan)` / `.infinity` / `1e30` 会触发 `UInt64(Double)` 陷阱崩溃。
        let specialDoubles: [Double] = [
            .nan, .signalingNaN, .infinity, -.infinity, -1e12, -1.0, -0.0, 0.0,
            0.000_000_001, 0.5, 0.999_999_999_9, Double(UInt32.max),
            Double(UInt32.max) + 1.0, 1e20, 1e300,
        ]
        for v in specialDoubles {
            let encoded = CarPlayMediaTiming.encodeNTP(v)
            XCTAssertEqual(encoded.count, 8, "NTP 编码输出长度恒为 8 字节（输入 \(v)）")
            let decoded = CarPlayMediaTiming.decodeNTP(nonZeroSlice(encoded, prefixLen: 5))
            XCTAssertTrue(decoded.isFinite && decoded >= 0)
        }
        XCTAssertEqual(CarPlayMediaTiming.encodeNTP(.nan), Data(count: 8))
        XCTAssertEqual(CarPlayMediaTiming.encodeNTP(.infinity), Data(count: 8))
        XCTAssertEqual(CarPlayMediaTiming.encodeNTP(-.infinity), Data(count: 8))

        // decodeNTP 面对空输入 / 过短 / 过长 / 非零 startIndex 切片永不越界。
        XCTAssertEqual(CarPlayMediaTiming.decodeNTP(Data()), 0)
        XCTAssertEqual(CarPlayMediaTiming.decodeNTP(nonZeroSlice(Data([1, 2, 3, 4, 5, 6, 7]))), 0)

        var rng = RNG()
        let iters = Self.iterations(defaultCount: 1000)
        for i in 0..<iters {
            let len = Int(rng.next() % 24)
            let raw = rng.bytes(count: len)
            let slice = (i % 2 == 0) ? raw : nonZeroSlice(raw, prefixLen: (i % 11) + 1)
            let sec = CarPlayMediaTiming.decodeNTP(slice)
            XCTAssertTrue(sec.isFinite && sec >= 0)
            let bits = Double(bitPattern: rng.next())
            XCTAssertEqual(CarPlayMediaTiming.encodeNTP(bits).count, 8)
        }
    }

    // MARK: - 2. CarPlayWirePCMDecoder 乱字节与非对齐长度 Fuzz

    func testFuzzWirePCMDecoderNeverCrashes() throws {
        var rng = RNG()
        let iters = Self.iterations(defaultCount: 800)
        let decoders = [
            CarPlayWirePCMDecoder(sampleRate: 48000, channels: 2),
            CarPlayWirePCMDecoder(sampleRate: 16000, channels: 1),
            CarPlayWirePCMDecoder(sampleRate: 44100, channels: 0),  // 边界：0 声道必须 cleanly 报错
        ]

        XCTAssertEqual(try decoders[0].decode(Data()), Data())
        XCTAssertThrowsError(try decoders[0].decode(Data([1, 2, 3])))
        XCTAssertThrowsError(try decoders[2].decode(Data([1, 2, 3, 4])))

        for i in 0..<iters {
            let dec = decoders[i % decoders.count]
            let len = Int(rng.next() % 256)
            let raw = rng.bytes(count: len)
            let input = (i % 2 == 0) ? raw : nonZeroSlice(raw, prefixLen: (i % 9) + 1)
            if let out = try? dec.decode(input) {
                XCTAssertEqual(out.count, input.count)
            }
        }
    }

    // MARK: - 3. 活体 CarPlayMediaTiming 乱字节 UDP 轰炸（210/211 变异、截断、越长、陌生源）

    func testFuzzMediaTimingUDPPacketStormNeverCrashesAndPreservesSync() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("10.0.0.2")
        let phoneHost = network.host("10.0.0.1")
        let strangerHost = network.host("10.0.0.99")
        let phoneSock = try phoneHost.bind(port: 0, options: DatagramOptions())
        let strangerSock = try strangerHost.bind(port: 0, options: DatagramOptions())
        let clock = VirtualClock()

        let timing = try CarPlayMediaTiming(
            datagrams: receiverHost, clock: clock,
            peer: DatagramEndpoint(host: "10.0.0.1", port: phoneSock.localPort),
            originUnixSeconds: 1_796_480_000.0)
        await timing.start()
        let dest = DatagramEndpoint(host: "10.0.0.2", port: timing.localPort)

        // 先消费启动自动发出的第 1 条 210 探测。
        let phoneInbox = CarPlayTestStreamInbox(phoneSock.incoming)
        defer { phoneInbox.cancel() }
        _ = try await phoneInbox.next(description: "启动 210 探测")

        var rng = RNG()
        let iters = min(Self.iterations(defaultCount: 300), 10_000)
        let valid210 =
            Data([0x80, 210, 0, 7]) + Data(count: 20)
            + CarPlayMediaTiming.encodeNTP(4_005_468_801.25)
        let valid211 =
            Data([0x80, 211, 0, 7, 0, 0, 0, 0])
            + CarPlayMediaTiming.encodeNTP(4_005_468_800.0)
            + CarPlayMediaTiming.encodeNTP(4_005_468_800.5)
            + CarPlayMediaTiming.encodeNTP(4_005_468_800.5)

        for i in 0..<iters {
            let pkt: Data
            switch i % 5 {
            case 0:  // 随机长度 0..128 乱字节
                pkt = rng.bytes(count: Int(rng.next() % 128))
            case 1:  // 合法 210 翻位或截断（保留非 0x80/210 与合法 210 两种分支）
                var b = [UInt8](valid210)
                if i % 10 == 1 {
                    b = Array(b.prefix(Int(rng.next() % 32)))
                } else {
                    let idx = Int(rng.next() % UInt64(b.count))
                    b[idx] ^= UInt8(1 << Int(rng.next() % 8))
                }
                pkt = Data(b)
            case 2:  // 合法 211 变异（篡改时间戳、极值 0xFF、超长拼接）
                var b = [UInt8](valid211)
                let idx = Int(rng.next() % UInt64(b.count))
                b[idx] = UInt8(truncatingIfNeeded: rng.next())
                if i % 10 == 2 { b.append(contentsOf: [1, 2, 3, 4]) }
                pkt = Data(b)
            case 3:  // 边界长度：0, 1, 31, 32, 33
                let lens = [0, 1, 31, 32, 33]
                pkt = rng.bytes(count: lens[i % lens.count])
            default:  // 陌生来源伪造 210/211
                try await strangerSock.send(valid210, to: dest)
                continue
            }
            try await phoneSock.send(pkt, to: dest)
        }

        // 轰炸后发送一条完整合法的 210 哨兵包，确认对时通道仍健在并正确回 211。
        let sentinelStamp = Data([0xFA, 0xFB, 0xFC, 0xFD, 0x11, 0x22, 0x33, 0x44])
        let sentinel210 = Data([0x80, 210, 0, 7]) + Data(count: 20) + sentinelStamp
        try await phoneSock.send(sentinel210, to: dest)

        var sawSentinelReply = false
        for _ in 0..<(iters + 16) {
            let reply = try await phoneInbox.next(description: "哨兵 211 应答")
            XCTAssertEqual(reply.data.count, 32)
            XCTAssertEqual(reply.data[0], 0x80)
            if reply.data[1] == 211 && Data(reply.data[8..<16]) == sentinelStamp {
                sawSentinelReply = true
                break
            }
        }
        XCTAssertTrue(sawSentinelReply, "乱字节轰炸后对时通道仍应正常应答合法 210")

        let offset = await timing.currentOffsetSeconds
        XCTAssertTrue(offset.isFinite, "偏移量必须保持有限数")

        await timing.stop()
        await phoneSock.close()
        await strangerSock.close()
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    // MARK: - 4. 活体 CarPlayUDPAudioReceiver 乱字节轰炸（数据口 + 控制口 + 陌生源 + 哨兵包验收）

    func testFuzzUDPAudioReceiverStormNeverCrashesAndStillDecodesSentinel() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("10.0.0.2")
        let phoneHost = network.host("10.0.0.1")
        let strangerHost = network.host("10.0.0.88")
        let phoneSock = try phoneHost.bind(port: 0, options: DatagramOptions())
        let strangerSock = try strangerHost.bind(port: 0, options: DatagramOptions())

        let secret = Data(repeating: 0x5A, count: 32)
        let connID: UInt64 = 9001
        let pcm48k = try CarPlayAudioFormat(bits: 32768)
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost, sharedSecret: secret, peerHost: "10.0.0.1",
            streamType: 100, audioType: "media", connectionID: connID, format: pcm48k)
        let frames = await receiver.start()
        let dataDest = DatagramEndpoint(host: "10.0.0.2", port: receiver.dataPort)
        let ctrlDest = DatagramEndpoint(host: "10.0.0.2", port: receiver.controlPort)

        let key = CarPlayCrypto.hkdfSHA512(
            ikm: secret, salt: Data("DataStream-Salt\(connID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8), count: 32)
        func sealAudio(nonce: UInt64, ts: UInt32, pcm: Data) throws -> Data {
            let header = Data([
                0x80, 0x60, 0, 1,
                UInt8(truncatingIfNeeded: ts >> 24), UInt8(truncatingIfNeeded: ts >> 16),
                UInt8(truncatingIfNeeded: ts >> 8), UInt8(truncatingIfNeeded: ts),
                0, 0, 0, 1,
            ])
            let shortNonce = Data(
                stride(from: 0, through: 56, by: 8).map { UInt8(truncatingIfNeeded: nonce >> $0) })
            let s = try CarPlayCrypto.chachaPolySeal(
                key: key, nonce: Data(count: 4) + shortNonce, aad: header.suffix(8), plaintext: pcm)
            return header + s.ciphertext + s.tag + shortNonce
        }

        var rng = RNG()
        let iters = min(Self.iterations(defaultCount: 300), 10_000)
        for i in 0..<iters {
            switch i % 4 {
            case 0:  // 乱字节打数据口
                try await phoneSock.send(rng.bytes(count: Int(rng.next() % 180)), to: dataDest)
            case 1:  // 乱字节打控制口（验排空任务不积压不崩）
                try await phoneSock.send(rng.bytes(count: Int(rng.next() % 96)), to: ctrlDest)
            case 2:  // 合法加密但 PCM 字节长度不对齐（奇数 3 字节）→ 触发 payload_malformed 拒收不崩
                let badPcm = try sealAudio(
                    nonce: UInt64(i + 1), ts: UInt32(i + 100), pcm: Data([0x11, 0x22, 0x33]))
                try await phoneSock.send(badPcm, to: dataDest)
            default:  // 陌生源打数据口
                try await strangerSock.send(rng.bytes(count: 64), to: dataDest)
            }
        }

        // 发一条完整合法的 L16 BE 哨兵包（0x12 0x34 0x56 0x78 → LE 0x34 0x12 0x78 0x56），确认接收器仍正常工作。
        let sentinel = try sealAudio(
            nonce: 999_999, ts: 500_000, pcm: Data([0x12, 0x34, 0x56, 0x78]))
        try await phoneSock.send(sentinel, to: dataDest)

        let frameInbox = CarPlayTestStreamInbox(frames)
        defer { frameInbox.cancel() }
        let frame = try await frameInbox.next(description: "音频哨兵帧")
        XCTAssertEqual(frame.payload, Data([0x34, 0x12, 0x78, 0x56]))
        let stats = await receiver.currentStats()
        XCTAssertGreaterThan(stats.rejectedPackets, 0)
        XCTAssertEqual(stats.decodedFrames, 1)

        await receiver.stop()
        await phoneSock.close()
        await strangerSock.close()
        XCTAssertEqual(network.activeSocketCount, 0)
    }
}
