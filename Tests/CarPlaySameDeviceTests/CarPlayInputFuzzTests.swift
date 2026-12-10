import CarPlayCrypto
import CarPlayPairing
import CarPlaySameDevice
import CastLinkCore
import Foundation
import TLV8
import XCTest

/// 车载界面解析入口的畸形字节 / 变异模糊测试：
/// 覆盖 iAP2 链路解码、控制消息与 0x4300 嵌套参数、iAP2 状态机、pair-setup / pair-verify TLV、
/// `/auth-setup` 请求体与 `CarPlayPairingIdentity(decoding:)`。
///
/// 约束：
/// - 默认每入口跑 2,000–3,000 次（整组 < 1.5 秒），绝不拖慢全量；
/// - 设置 `CASTLINK_FUZZ_SCALE=N` 可按倍率放大做后台长连跑；
/// - 全部入口只能正常返回或抛出预期错误，绝不崩溃、不越界、不因长度字段暴涨内存、不死循环。
final class CarPlayInputFuzzTests: XCTestCase {
    private static var scale: Int {
        max(1, Int(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SCALE"] ?? "") ?? 1)
    }

    // MARK: - 1. iAP2 链路解码器 IAP2LinkDecoder

    func testIAP2LinkDecoderNeverCrashesOrOverflowsOnRandomAndMutatedStreams() throws {
        var rng = SeededFuzzRNG(seed: 0x1A_92_0001)
        let validSYN = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.syn, sequence: 1, acknowledgement: 0, session: 0,
            payload: IAP2AccessoryMessages.initialSYNPayload
        ).encoded()
        let validACK = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: 2, acknowledgement: 1, session: 0
        ).encoded()
        let validMsg = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: 3, acknowledgement: 2, session: 1,
            payload: try IAP2ControlMessage(
                id: IAP2AccessoryMessages.carPlayAvailable,
                parameters: [
                    IAP2ControlParam(id: 0, value: Data([0x00, 0x05, 0x00, 0x00, 0x01]))
                ]
            ).encoded()
        ).encoded()
        let corpus: [Data] = [Data(), IAP2LinkPacket.presence, validSYN, validACK, validMsg]

        let iterations = 3_000 * Self.scale
        for i in 0..<iterations {
            var decoder = IAP2LinkDecoder()
            let wire: Data
            switch i % 4 {
            case 0:
                wire = rng.bytes(count: Int(rng.next() % 128))
            case 1:
                wire = rng.mutate(corpus[i % corpus.count])
            case 2:
                // 刻意构造合法同步字 0xFF 0x5A + 极端长度字段（0 / 1 / 8 / 9 / 10 / 11 / 65535）+ 合法头校验和。
                let extremeLengths: [UInt16] = [0, 1, 8, 9, 10, 11, 12, 65535]
                let len = extremeLengths[i % extremeLengths.count]
                var head = Data([
                    0xFF, 0x5A, UInt8(len >> 8), UInt8(len & 0xFF),
                    UInt8(truncatingIfNeeded: rng.next()),
                    UInt8(truncatingIfNeeded: rng.next()),
                    UInt8(truncatingIfNeeded: rng.next()),
                    UInt8(truncatingIfNeeded: rng.next()),
                ])
                head.append(IAP2LinkPacket.checksum(head))
                head.append(rng.bytes(count: Int(rng.next() % 32)))
                wire = head
            default:
                wire = corpus[i % corpus.count] + rng.mutate(corpus[(i + 1) % corpus.count])
            }

            // 分成 1–3 段逐块喂入（覆盖半包、粘包与非零 startIndex 切片）。
            let split = wire.isEmpty ? 0 : Int(rng.next() % UInt64(wire.count))
            let first = wire.prefix(split)
            let second = wire.dropFirst(split)
            do {
                _ = try decoder.append(first)
                _ = try decoder.append(second)
            } catch is ProtocolError {
                // 合法拒绝。
            } catch {
                XCTFail("IAP2LinkDecoder 只应抛 ProtocolError，实际 \(error)")
            }
        }

        // 明确校验 128 KiB 缓冲上限：超限必抛 limitExceeded，不无限分配。
        var capped = IAP2LinkDecoder()
        let huge = Data(repeating: 0x00, count: IAP2LinkDecoder.maxBufferBytes + 1)
        XCTAssertThrowsError(try capped.append(huge)) { error in
            guard case ProtocolError.limitExceeded = error else {
                return XCTFail("期望 limitExceeded，实际 \(error)")
            }
        }
    }

    // MARK: - 2. iAP2 控制消息与 0x4300 嵌套参数解码

    func testIAP2ControlMessageAndNestedParamsDecodeNeverCrash() throws {
        var rng = SeededFuzzRNG(seed: 0x1A_92_0002)
        let idMsg = try IAP2AccessoryMessages.buildIdentification(
            name: "CastLink", deviceID: "02:43:4C:53:44:01"
        ).encoded()
        let availMsg = try IAP2ControlMessage(
            id: IAP2AccessoryMessages.carPlayAvailable,
            parameters: [
                IAP2ControlParam(id: 0, value: Data([0x00, 0x05, 0x00, 0x00, 0x01])),
                IAP2ControlParam(id: 1, value: Data([0x00, 0x05, 0x00, 0x00, 0x00])),
            ]
        ).encoded()
        let corpus = [Data(), idMsg, availMsg]

        let iterations = 3_000 * Self.scale
        for i in 0..<iterations {
            let candidate: Data
            switch i % 3 {
            case 0:
                candidate = rng.bytes(count: Int(rng.next() % 128))
            case 1:
                candidate = rng.mutate(corpus[i % corpus.count])
            default:
                // 合法魔数 0x40 0x40 + 极端长度 + 乱参数。
                let extremeLengths: [UInt16] = [0, 4, 5, 6, 7, 10, 65535]
                let len = extremeLengths[i % extremeLengths.count]
                var raw = Data([0x40, 0x40, UInt8(len >> 8), UInt8(len & 0xFF), 0x43, 0x00])
                raw.append(rng.bytes(count: Int(rng.next() % 48)))
                candidate = raw
            }

            // 非零 startIndex 切片同样测试。
            let sliced = (Data([0xAA, 0xBB]) + candidate).dropFirst(2)
            for input in [candidate, sliced] {
                if let msg = try? IAP2ControlMessage.decode(input) {
                    for param in msg.parameters {
                        _ = try? IAP2ControlParam.decodeAll(param.value)
                    }
                }
                _ = try? IAP2ControlParam.decodeAll(input)
            }
        }
    }

    // MARK: - 3. iAP2 状态机 IAP2AccessorySession（含 0x4300 嵌套参数与全阶段畸形帧）

    func testIAP2AccessorySessionReceiveNeverCrashesAcrossStages() throws {
        var rng = SeededFuzzRNG(seed: 0x1A_92_0003)
        let signer = FuzzAuthSigner()
        let params = IAP2AccessorySession.Parameters(
            accessoryName: "CastLink", deviceID: "02:43:4C:53:44:01",
            localAddress: "192.168.43.2", controlPort: 7000, wifi: nil)

        let hostSYN = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.syn, sequence: 1, acknowledgement: 0x10, session: 0,
            payload: IAP2AccessoryMessages.initialSYNPayload
        ).encoded()
        let authOK = try makeHostFrame(seq: 2, msg: IAP2ControlMessage(id: 0xAA05))
        let idOK = try makeHostFrame(seq: 3, msg: IAP2ControlMessage(id: 0x1D02))

        let iterations = 2_000 * Self.scale
        for i in 0..<iterations {
            var session = IAP2AccessorySession(parameters: params)
            _ = session.begin()

            // 让不同轮次分别停在探测态、已建链、已认证、已识别四种阶段再灌乱字节 / 畸形 0x4300。
            let stage = i % 4
            if stage >= 1 { _ = session.receive(hostSYN, signer: signer) }
            if stage >= 2 { _ = session.receive(authOK, signer: signer) }
            if stage >= 3 { _ = session.receive(idOK, signer: signer) }

            let payload: Data
            if i % 3 == 0 {
                // 合法链路包装着任意畸形 0x4300 / 0x1D03 / 0xAA02 控制消息载荷。
                let ids: [UInt16] = [0x4300, 0x1D03, 0xAA02, 0xAA00, 0x1D00, 0xFFFF]
                let msgID = ids[i % ids.count]
                let junkParam = IAP2ControlParam(
                    id: UInt16(truncatingIfNeeded: rng.next()),
                    value: rng.bytes(count: Int(rng.next() % 40)))
                let msg = IAP2ControlMessage(id: msgID, parameters: [junkParam])
                payload = try makeHostFrame(seq: 4, msg: msg)
            } else if i % 3 == 1 {
                // 合法链路包里放非 0x4040 或截断的控制消息字节，测重组与 decode 错误路径。
                let rawCtrl = rng.bytes(count: Int(rng.next() % 64) + 1)
                payload = try IAP2LinkPacket(
                    control: IAP2LinkPacket.Control.ack, sequence: 4, acknowledgement: 0x10,
                    session: 1, payload: rawCtrl
                ).encoded()
            } else {
                payload = rng.bytes(count: Int(rng.next() % 96))
            }

            _ = session.receive(payload, signer: signer)
            _ = session.makeResendStartSession()
        }
    }

    // MARK: - 4. PairSetupServer + CarPlaySetupCrypto（含超长公钥防分配炸弹回归）

    func testPairSetupServerNeverCrashesOnRandomAndMutatedTLVs() throws {
        var rng = SeededFuzzRNG(seed: 0x50_53_0004)
        let accessory = CarPlayCrypto.generateEd25519()
        let setupCrypto = CarPlaySetupCrypto(
            pin: "3939", accessoryID: Data("02434C53-4401-4C4C-8000-02434C534401".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey)
        var server = PairSetupServer(crypto: setupCrypto)

        // 先跑一次合法 M1 进入 expectM3（耗时仅 ~30ms，因 BigInteger Debug 已开 -O）。
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.method, value: Data([0])),
        ])
        let m2 = server.step(m1)
        XCTAssertEqual(server.stage, .expectM3)
        XCTAssertFalse(m2.isEmpty)

        // 回归测试：64 KiB 超长客户端公钥 TLV 必须立即被拒，绝不为恶意输入构造超大 BigUInt。
        let oversizedKeyM3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: Data(repeating: 0x00, count: 65_536)),
            TLV8.Item(type: PairingTLV.Kind.proof, value: Data(repeating: 0x11, count: 64)),
        ])
        let oversizedReply = server.step(oversizedKeyM3)
        let oversizedItems = try TLV8.decode(oversizedReply)
        XCTAssertEqual(
            TLV8.firstValue(PairingTLV.Kind.error, in: oversizedItems),
            Data([PairingTLV.PairError.authentication]))

        // 2,000 次随机与变异 TLV 轰炸 PairSetupServer（避免每次触发昂贵 SRP M1，用桩+真 M3/M5 混合覆盖）。
        let iterations = 2_000 * Self.scale
        let stubCrypto = FuzzPairSetupCrypto()
        var stubServer = PairSetupServer(crypto: stubCrypto)
        let validM3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: Data(repeating: 0x22, count: 384)),
            TLV8.Item(type: PairingTLV.Kind.proof, value: Data(repeating: 0x33, count: 64)),
        ])
        let validM5 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m5])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: Data(repeating: 0x44, count: 48)),
        ])
        let corpus = [Data(), m1, validM3, validM5]
        for i in 0..<iterations {
            let payload =
                (i % 2 == 0)
                ? rng.bytes(count: Int(rng.next() % 160))
                : rng.mutate(corpus[i % corpus.count])
            let reply = stubServer.step(payload)
            XCTAssertFalse(reply.isEmpty)
        }

        // 真 CarPlaySetupCrypto.verifyClient 对边界长度/零值/随机公钥的直接模糊（每次均走真实范围校验）。
        let realIterations = 40 * Self.scale
        for i in 0..<realIterations {
            let keyLen: Int
            switch i % 5 {
            case 0: keyLen = 0
            case 1: keyLen = 384
            case 2: keyLen = 385
            case 3: keyLen = 1024
            default: keyLen = Int(rng.next() % 420)
            }
            let key = (i % 7 == 0) ? Data(repeating: 0, count: keyLen) : rng.bytes(count: keyLen)
            let proof = rng.bytes(count: Int(rng.next() % 80))
            _ = try? setupCrypto.verifyClient(publicKey: key, proof: proof)
            _ = try? setupCrypto.exchange(encrypted: rng.bytes(count: Int(rng.next() % 64)))
        }
    }

    // MARK: - 5. PairVerifyServer + CarPlayVerifyCrypto（含全零 X25519 低阶点与乱字节）

    func testPairVerifyServerNeverCrashesOnRandomAndMutatedTLVs() throws {
        var rng = SeededFuzzRNG(seed: 0x50_56_0005)
        let accessory = CarPlayCrypto.generateEd25519()
        let phone = CarPlayCrypto.generateEd25519()
        let verifyCrypto = CarPlayVerifyCrypto(
            accessoryID: Data("02434C53-4401-4C4C-8000-02434C534401".utf8),
            accessoryLTSK: accessory.privateKey,
            knownControllers: [Data("iphone".utf8): phone.publicKey])
        var server = PairVerifyServer(crypto: verifyCrypto)

        // 全零 32 字节低阶 X25519 公钥必须干净返回错误 TLV，绝不崩溃。
        let zeroM1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: Data(repeating: 0x00, count: 32)),
        ])
        let zeroReply = server.step(zeroM1)
        let zeroItems = try TLV8.decode(zeroReply)
        XCTAssertNotNil(TLV8.firstValue(PairingTLV.Kind.error, in: zeroItems))

        let validM1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: CarPlayCrypto.generateX25519().publicKey),
        ])
        let validM3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: Data(repeating: 0xAA, count: 48)),
        ])
        let corpus = [Data(), zeroM1, validM1, validM3]

        let iterations = 2_000 * Self.scale
        for i in 0..<iterations {
            let input =
                (i % 2 == 0)
                ? rng.bytes(count: Int(rng.next() % 128))
                : rng.mutate(corpus[i % corpus.count])
            let reply = server.step(input)
            XCTAssertFalse(reply.isEmpty)
        }
    }

    // MARK: - 6. CarPlayAuthSetupResponder（/auth-setup 请求体）

    func testAuthSetupResponderNeverCrashesOnRandomAndMutatedRequests() {
        var rng = SeededFuzzRNG(seed: 0xA0_5E_0006)
        let fixedKeys = CarPlayCrypto.generateX25519()
        let responder = CarPlayAuthSetupResponder(
            signer: FuzzAuthSigner(), generateEphemeral: { fixedKeys })
        let validRequest = Data([0x01]) + CarPlayCrypto.generateX25519().publicKey

        // 覆盖全部 256 种版本字节。
        for version in UInt8.min...UInt8.max {
            let req = Data([version]) + validRequest.dropFirst()
            if version == 0x01 {
                XCTAssertNoThrow(try responder.respond(to: req))
            } else {
                XCTAssertThrowsError(try responder.respond(to: req)) { error in
                    XCTAssertEqual(
                        error as? CarPlayAuthSetupResponder.Failure, .unsupportedVersion(version))
                }
            }
        }

        // 默认 400 × 2（原数据 + 非零 startIndex 切片）+ 256 版本枚举 = 1,056 次（< 0.8s）；CASTLINK_FUZZ_SCALE 可放大。
        let iterations = 400 * Self.scale
        for i in 0..<iterations {
            let candidate: Data
            switch i % 3 {
            case 0:
                candidate = rng.bytes(count: Int(rng.next() % 96))
            case 1:
                candidate = Data([0x01]) + rng.bytes(count: 32)
            default:
                candidate = rng.mutate(validRequest)
            }
            let sliced = (Data([0x12, 0x34, 0x56]) + candidate).dropFirst(3)
            for input in [candidate, sliced] {
                do {
                    let reply = try responder.respond(to: input)
                    XCTAssertGreaterThanOrEqual(reply.count, 40)
                } catch is CarPlayAuthSetupResponder.Failure {
                    // 预期封闭枚举错误。
                } catch {
                    XCTFail("CarPlayAuthSetupResponder 只应抛 Failure，实际 \(error)")
                }
            }
        }
    }

    // MARK: - 7. CarPlayPairingIdentity(decoding:)（持久化二进制 plist 抗损测试）

    func testPairingIdentityDecodingNeverCrashesOnCorruptedRecords() throws {
        var rng = SeededFuzzRNG(seed: 0x50_49_0007)
        var identity = CarPlayPairingIdentity.generate()
        _ = identity.remember(
            controllerID: Data("iphone-fuzz".utf8), publicKey: Data(repeating: 0x33, count: 32))
        let validRecord = try identity.encoded()

        let iterations = 2_000 * Self.scale
        for i in 0..<iterations {
            let input =
                (i % 3 == 0)
                ? rng.bytes(count: Int(rng.next() % 256))
                : rng.mutate(validRecord)
            do {
                _ = try CarPlayPairingIdentity(decoding: input)
            } catch is CarPlayPairingIdentity.Problem {
                // 预期错误。
            } catch {
                XCTFail("CarPlayPairingIdentity(decoding:) 只应抛 Problem，实际 \(error)")
            }
        }
    }

    // MARK: - Helpers

    private func makeHostFrame(seq: UInt8, msg: IAP2ControlMessage) throws -> Data {
        try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: seq, acknowledgement: 0x10,
            session: 1, payload: try msg.encoded()
        ).encoded()
    }
}

private struct FuzzAuthSigner: CarPlayAuthSigner {
    func certificateChain() throws -> Data { Data([0x30, 0x82, 0x01, 0x02, 0xCA, 0xFE]) }
    func sign(challenge: Data) throws -> Data { Data(repeating: 0xAB, count: 64) }
}

private final class FuzzPairSetupCrypto: PairSetupCrypto, @unchecked Sendable {
    func begin() throws -> (salt: Data, serverPublicKey: Data) {
        (Data(repeating: 0x11, count: 16), Data(repeating: 0x22, count: 384))
    }
    func verifyClient(publicKey: Data, proof: Data) throws -> Data {
        guard publicKey.count == 384, proof.count == 64 else {
            throw ProtocolError.authenticationFailed("bad")
        }
        return Data(repeating: 0x33, count: 64)
    }
    func exchange(encrypted: Data) throws -> Data {
        guard encrypted.count >= 16 else { throw ProtocolError.malformed("short") }
        return Data(repeating: 0x44, count: 48)
    }
}

private struct SeededFuzzRNG {
    var state: UInt64
    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }

    mutating func bytes(count: Int) -> Data {
        var out = Data(count: count)
        for i in 0..<count { out[i] = UInt8(truncatingIfNeeded: next() >> 24) }
        return out
    }

    mutating func mutate(_ base: Data) -> Data {
        var copy = [UInt8](base)
        switch next() % 6 {
        case 0:  // 翻位
            if !copy.isEmpty {
                let idx = Int(next() % UInt64(copy.count))
                copy[idx] ^= UInt8(1 << (next() % 8))
            }
        case 1:  // 截断
            if !copy.isEmpty {
                let cut = Int(next() % UInt64(copy.count))
                copy.removeSubrange(cut...)
            }
        case 2:  // 替换长度字段为极端值
            if copy.count >= 4 {
                let idx = Int(next() % UInt64(copy.count - 1))
                copy[idx] = (next() % 2 == 0) ? 0xFF : 0x00
                copy[idx + 1] = (next() % 2 == 0) ? 0xFF : 0x00
            }
        case 3:  // 拼接尾部乱字节
            copy.append(contentsOf: bytes(count: Int(next() % 48)))
        case 4:  // 头部插乱字节
            copy.insert(contentsOf: bytes(count: Int(next() % 16)), at: 0)
        default:  // 拼接两份
            copy.append(contentsOf: base)
        }
        return Data(copy)
    }
}
