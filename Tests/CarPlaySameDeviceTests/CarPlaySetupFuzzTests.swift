import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CarPlayPairing
import CarPlayReceiverControl
import CarPlaySameDevice
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import TLV8
import XCTest

@testable import Simulation

/// SETUP 请求与接收端控制面（任意 `BinaryPlist.Value` 喂给 `CarPlayLoopbackSource.answerSetup`
/// 以及 `CarPlayReceiverControl`）的乱字节与变异模糊测试。
final class CarPlaySetupFuzzTests: XCTestCase {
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
        mutating func int(in range: ClosedRange<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound + 1)
            return range.lowerBound + Int(next() % span)
        }
        mutating func bytes(count: Int) -> Data {
            var d = Data(count: count)
            for i in 0..<count { d[i] = UInt8(truncatingIfNeeded: next()) }
            return d
        }
    }

    /// 递归生成任意 `BinaryPlist.Value`（覆盖所有标量、越界整数、NaN/Inf、数组与字典）。
    private func randomPlist(depth: Int, rng: inout RNG) -> BinaryPlist.Value {
        let choice = depth >= 3 ? rng.int(in: 0...8) : rng.int(in: 0...10)
        switch choice {
        case 0: return .null
        case 1: return .bool(rng.next() & 1 == 0)
        case 2:
            let interesting: [Int64] = [
                Int64.min, -1, 0, 1, 100, 101, 102, 110, 120, 65535, 65536, 999_999, Int64.max,
            ]
            return .integer(
                (rng.next() & 1 == 0)
                    ? interesting[rng.int(in: 0...(interesting.count - 1))]
                    : Int64(bitPattern: rng.next()))
        case 3:
            let hi = (rng.next() | (UInt64(1) << 63))
            return .unsigned(hi)
        case 4:
            let vals: [Double] = [0.0, -1.0, .pi, 1e20]
            return .real(vals[rng.int(in: 0...(vals.count - 1))])
        case 5: return .date(Double(rng.int(in: -1000...1000)))
        case 6: return .data(rng.bytes(count: rng.int(in: 0...24)))
        case 7:
            let words = [
                "", "media", "telephony", "speechrecognition", "alert", "default", "compatibility",
                "evil\r\nheader", "中文名称", "unknown-type",
            ]
            return .string(words[rng.int(in: 0...(words.count - 1))])
        case 8: return .uid(rng.next() & 0xFFFF)
        case 9:
            let count = rng.int(in: 0...5)
            return .array((0..<count).map { _ in randomPlist(depth: depth + 1, rng: &rng) })
        default:
            let keys = [
                "streams", "timingPort", "type", "streamConnectionID", "audioFormat",
                "audioType", "eiv", "ekey", "deviceID", "latencyMs", "unknown",
            ]
            let count = rng.int(in: 0...5)
            var dict: [String: BinaryPlist.Value] = [:]
            for _ in 0..<count {
                let k = keys[rng.int(in: 0...(keys.count - 1))]
                dict[k] = randomPlist(depth: depth + 1, rng: &rng)
            }
            return .dict(dict)
        }
    }

    /// 构造带变异的 SETUP 请求 plist（混合合法结构、越界端口、坏格式位、64 位高置位流号与任意类型字段）。
    private func mutatedSetupPlist(index: Int, rng: inout RNG) -> BinaryPlist.Value {
        switch index % 5 {
        case 0:  // 完全随机任意类型顶层 plist（非 dict / 空 dict / 深嵌套）
            return randomPlist(depth: 0, rng: &rng)
        case 1:  // 第一段 SETUP（timingPort 各种极值与非法类型）
            let portValues: [BinaryPlist.Value] = [
                .integer(-1), .integer(0), .integer(7010), .integer(65535), .integer(65536),
                .integer(Int64.max), .integer(Int64.min), .unsigned(UInt64.max),
                .string("7010"), .null, .bool(true), .array([]),
            ]
            return .dict([
                "timingPort": portValues[index % portValues.count],
                "eiv": randomPlist(depth: 2, rng: &rng),
                "ekey": randomPlist(depth: 2, rng: &rng),
            ])
        case 2:  // 第二段 SETUP：streams 数组含多种音频/视频/未知类型与坏字段
            let n = rng.int(in: 0...6)
            var streams: [BinaryPlist.Value] = []
            for _ in 0..<n {
                let stypes: [BinaryPlist.Value] = [
                    .integer(100), .integer(101), .integer(102), .integer(110),
                    .integer(-100), .integer(Int64.max), .string("100"), .null,
                ]
                let fmts: [BinaryPlist.Value] = [
                    .integer(32768), .integer(2048), .integer(0x80_0000), .integer(0),
                    .integer(-1), .unsigned(UInt64.max), .string("pcm"), .null,
                ]
                streams.append(
                    .dict([
                        "type": stypes[rng.int(in: 0...(stypes.count - 1))],
                        "streamConnectionID": randomPlist(depth: 2, rng: &rng),
                        "audioFormat": fmts[rng.int(in: 0...(fmts.count - 1))],
                        "audioType": randomPlist(depth: 2, rng: &rng),
                    ]))
            }
            return .dict(["streams": .array(streams)])
        case 3:  // streams 不是数组（是字典/整数/字符串）
            return .dict(["streams": randomPlist(depth: 1, rng: &rng)])
        default:  // 混合真合法音视频流请求 + 随机垃圾键
            return .dict([
                "streams": .array([
                    .dict([
                        "type": .integer(100),
                        "audioFormat": .integer(32768),
                        "audioType": .string("media"),
                        "streamConnectionID": .uint64(rng.next()),
                    ]),
                    .dict([
                        "type": .integer(110),
                        "streamConnectionID": .integer(Int64(bitPattern: rng.next())),
                    ]),
                ]),
                "extra": randomPlist(depth: 1, rng: &rng),
            ])
        }
    }

    // MARK: - 1. 活体 CarPlayLoopbackSource.answerSetup 喂任意 plist（含超长 streams 与越界 timingPort 回归）

    func testFuzzAnswerSetupOnLiveLoopbackSourceNeverCrashesOrLeaksSockets() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let directory = InMemoryServiceDirectory()
        let datagramNet = InMemoryDatagramNetwork()
        let receiverDatagrams = datagramNet.host("10.0.0.2")

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let accessoryID = Data("castlink-fuzz-acc".utf8)
        let controllerID = Data("iphone-fuzz".utf8)

        let controlEndpoint = TransportEndpoint("carplay-fuzz:7000")
        let media = CarPlaySameDeviceMediaHooks.make(
            datagrams: receiverDatagrams, clock: clock)
        let source = CarPlayLoopbackSource(
            controlEndpoint: controlEndpoint,
            mediaEndpoint: TransportEndpoint("carplay-fuzz:7100"),
            eventEndpoint: TransportEndpoint("carplay-fuzz:7200"),
            audioEndpoint: TransportEndpoint("carplay-fuzz:7300"),
            accessoryID: accessoryID,
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey],
            deviceName: "CastLink-SetupFuzz",
            media: media)

        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory,
            datagrams: receiverDatagrams)
        _ = try await source.start(prefer: .hd1080p30, env: env)

        let control = try await fabric.connect(to: controlEndpoint, from: "10.0.0.1")
        let rxInbox = CarPlayTestStreamInbox(control.incoming)
        defer { rxInbox.cancel() }

        let verifier = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey)
        var cseq = 1

        func sendRawAndReadReply(_ bytes: Data) async throws -> RTSPMessage.Response {
            try await control.send(bytes)
            var acc = Data()
            while true {
                let chunk = try await rxInbox.next(description: "pair-verify 应答")
                acc.append(chunk)
                if let (resp, consumed) = try RTSPMessage.parseResponse(acc), consumed == acc.count {
                    return resp
                }
            }
        }

        // pair-verify M1 → M2 → M3 → M4
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: verifier.m1PublicKey),
        ])
        var h1 = RTSPHeaders([
            ("CSeq", "\(cseq)"), ("Content-Type", CarPlayReceiverControl.tlv8Type),
        ])
        cseq += 1
        let m2Resp = try await sendRawAndReadReply(
            RTSPMessage.encode(
                RTSPMessage.Request(method: "POST", uri: "/pair-verify", headers: h1, body: m1)))
        XCTAssertEqual(m2Resp.statusCode, 200)
        let m2Items = try TLV8.decode(m2Resp.body)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))
        let m3Enc = try verifier.finish(accessoryPublicKey: aPub, encrypted: m2Enc)
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m3Enc),
        ])
        h1.set("CSeq", "\(cseq)")
        cseq += 1
        let m4Resp = try await sendRawAndReadReply(
            RTSPMessage.encode(
                RTSPMessage.Request(method: "POST", uri: "/pair-verify", headers: h1, body: m3)))
        XCTAssertEqual(m4Resp.statusCode, 200)
        let secret = try verifier.sharedSecret(accessoryPublicKey: aPub)

        let cipher = HAPSecureSession(
            sendKey: CarPlayReceiverControl.deriveControlKey(
                secret, info: "Control-Write-Encryption-Key"),
            recvKey: CarPlayReceiverControl.deriveControlKey(
                secret, info: "Control-Read-Encryption-Key"))

        var plainBuf = Data()
        func sendEncryptedSetup(_ plist: BinaryPlist.Value) async throws -> BinaryPlist.Value {
            let body = try BinaryPlist.serialize(plist)
            let req = RTSPMessage.encode(
                RTSPMessage.Request(
                    method: "SETUP", uri: "rtsp://10.0.0.2/session",
                    headers: RTSPHeaders([
                        ("CSeq", "\(cseq)"),
                        ("Content-Type", CarPlayReceiverControl.plistType),
                    ]),
                    body: body))
            cseq += 1
            try await control.send(try cipher.encrypt(req))
            while true {
                if let (resp, consumed) = try RTSPMessage.parseResponse(plainBuf) {
                    plainBuf.removeSubrange(plainBuf.startIndex..<(plainBuf.startIndex + consumed))
                    XCTAssertEqual(resp.statusCode, 200)
                    return try BinaryPlist.parse(resp.body)
                }
                let chunk = try await rxInbox.next(description: "加密 SETUP 应答")
                for p in try cipher.pushInbound(chunk) { plainBuf.append(p) }
            }
        }

        // 专项回归 1：超长 200 项 streams 数组不得无限建/耗尽 UDP socket（上限 32）。
        let hugeStreams: [BinaryPlist.Value] = (0..<200).map { i in
            .dict([
                "type": .integer(100),
                "audioFormat": .integer(32768),
                "audioType": .string("media"),
                "streamConnectionID": .integer(Int64(i)),
            ])
        }
        let hugeReply = try await sendEncryptedSetup(.dict(["streams": .array(hugeStreams)]))
        if case .dict(let d) = hugeReply, case .array(let arr)? = d["streams"] {
            XCTAssertLessThanOrEqual(arr.count, 32, "单次 SETUP 不得处理超过 32 路")
        } else {
            XCTFail("应返回带 streams 的字典")
        }

        // 专项回归 2：越界 timingPort（-5 与 100000）应被当作 0 安全处理。
        for badPort in [Int64(-5), 100_000, Int64.max] {
            let reply = try await sendEncryptedSetup(.dict(["timingPort": .integer(badPort)]))
            guard case .dict(let d) = reply, d["eventPort"] != nil, d["timingPort"] != nil else {
                XCTFail("第一段 SETUP 应返回 eventPort/timingPort")
                continue
            }
        }

        // 任意 / 变异 plist 批量模糊压测。
        var rng = RNG()
        // 每次涉及内存传输往返与 UDP 绑定，默认 120 轮保持 <0.3s；开大 CASTLINK_FUZZ_ITERS 时可跑到数千轮。
        let iters = min(Self.iterations(defaultCount: 120), 5000)
        for i in 0..<iters {
            let reqPlist = mutatedSetupPlist(index: i, rng: &rng)
            _ = try await sendEncryptedSetup(reqPlist)
        }

        await control.close()
        await source.stop()
        XCTAssertEqual(datagramNet.activeSocketCount, 0, "停止后所有 UDP 音频/对时套接字必须全部释放")
    }

    // MARK: - 2. CarPlayReceiverControl 乱字节与畸形 SETUP 载荷直接压测

    func testFuzzReceiverControlRawBytesNeverCrash() throws {
        var rng = RNG()
        let iters = Self.iterations(defaultCount: 400)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let accID = Data("acc".utf8)
        let ctrlID = Data("ctrl".utf8)

        for i in 0..<iters {
            let verifyCrypto = CarPlayVerifyCrypto(
                accessoryID: accID, accessoryLTSK: accessory.privateKey,
                knownControllers: [ctrlID: controller.publicKey])
            let setupCrypto = CarPlaySetupCrypto(
                pin: "3939", accessoryID: accID, accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey)
            let control = CarPlayReceiverControl(
                pairSetup: PairSetupServer(crypto: setupCrypto),
                pairVerify: PairVerifyServer(crypto: verifyCrypto),
                verifyCrypto: verifyCrypto,
                handlers: CarPlayReceiverControl.Handlers())

            let payload: Data
            if i % 2 == 0 {
                payload = rng.bytes(count: rng.int(in: 0...256))
            } else {
                let methods = ["OPTIONS", "GET", "POST", "SETUP", "RECORD", "TEARDOWN", "BOGUS"]
                let paths = ["*", "/info", "/pair-setup", "/pair-verify", "/command", "/feedback", "/x"]
                let req = RTSPMessage.Request(
                    method: methods[i % methods.count],
                    uri: paths[(i / 2) % paths.count],
                    headers: RTSPHeaders([("CSeq", "\(i)")]),
                    body: rng.bytes(count: rng.int(in: 0...96)))
                payload = RTSPMessage.encode(req)
            }
            var padded = Data(repeating: 0xAA, count: (i % 7) + 1)
            padded.append(payload)
            let slice = padded[((i % 7) + 1)...]
            _ = try? control.receive(slice)
        }
    }
}
