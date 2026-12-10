import BinaryPlist
import CarPlayCrypto
import CarPlayPairing
import CastLinkCore
import Foundation
import RTSPMessage
import TLV8
import XCTest

@testable import CarPlayReceiverControl

/// 接收端控制面端到端：真实加密的控制端在 RTSP 字节层驱动
/// pair-verify → 加密切换 → /info → SETUP → RECORD → /feedback → TEARDOWN。
final class CarPlayReceiverControlTests: XCTestCase {

    // MARK: - 测试侧 RTSP 工具

    private func request(
        _ method: String, _ uri: String, cseq: Int, body: Data = Data(), type: String? = nil
    ) -> Data {
        var headers = RTSPHeaders()
        headers.set("CSeq", String(cseq))
        if let type { headers.set("Content-Type", type) }
        return RTSPMessage.encode(
            RTSPMessage.Request(method: method, uri: uri, headers: headers, body: body))
    }

    /// 最小 RTSP 响应解析（仅测试用）：返回 (状态码, 正文)。
    private func parseResponse(_ data: Data) throws -> (status: Int, body: Data) {
        guard let headEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            throw ProtocolError.malformed("响应头不完整")
        }
        let head = String(decoding: data[data.startIndex..<headEnd.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines[0].components(separatedBy: " ")
        let status = Int(parts[1]) ?? 0
        var contentLength = 0
        for line in lines.dropFirst() {
            let pair = line.components(separatedBy: ": ")
            if pair.count == 2, pair[0].lowercased() == "content-length" {
                contentLength = Int(pair[1]) ?? 0
            }
        }
        let body = Data(data[headEnd.upperBound...].prefix(contentLength))
        return (status, body)
    }

    // MARK: - 环境搭建

    private struct World {
        let receiver: CarPlayReceiverControl
        let controller: CarPlayVerifyController
        var tornDown: [BinaryPlist.Value?] = []
    }

    private final class TeardownBox: @unchecked Sendable {
        var calls: [BinaryPlist.Value?] = []
    }

    private func makeWorld(
        teardowns: TeardownBox = TeardownBox(),
        authSetup: ((Data) throws -> Data)? = nil,
        onTrace: ((CarPlayReceiverControl.TraceEvent) -> Void)? = nil
    ) -> (
        CarPlayReceiverControl, CarPlayVerifyController, TeardownBox
    ) {
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKeys = CarPlayCrypto.generateEd25519()
        let accessoryID = Data("castlink-acc".utf8)
        let controllerID = Data("iphone-ctrl".utf8)

        let verifyCrypto = CarPlayVerifyCrypto(
            accessoryID: accessoryID, accessoryLTSK: accessory.privateKey,
            knownControllers: [controllerID: controllerKeys.publicKey])
        let setupCrypto = CarPlaySetupCrypto(
            pin: "3939", accessoryID: accessoryID, accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey)
        let handlers = CarPlayReceiverControl.Handlers(
            authSetup: authSetup,
            info: { .dict(["model": .string("CastLink"), "features": .integer(0x244F_8A00)]) },
            setup: { request in
                guard case .dict(let dict) = request else { return .dict([:]) }
                if dict["streams"] != nil {
                    return .dict([
                        "streams": .array([
                            .dict(["type": .integer(110), "dataPort": .integer(7000)])
                        ])
                    ])
                }
                return .dict(["eventPort": .integer(7001), "timingPort": .integer(7002)])
            },
            command: { plist in
                guard case .dict(let dict) = plist, dict["type"] == .string("ping") else {
                    return nil
                }
                return .dict(["pong": .bool(true)])
            },
            feedback: { nil },
            teardown: { teardowns.calls.append($0) },
            onTrace: onTrace)

        let receiver = CarPlayReceiverControl(
            pairSetup: PairSetupServer(crypto: setupCrypto),
            pairVerify: PairVerifyServer(crypto: verifyCrypto),
            verifyCrypto: verifyCrypto, handlers: handlers)
        let controller = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controllerKeys.privateKey,
            accessoryLTPK: accessory.publicKey)
        return (receiver, controller, teardowns)
    }

    /// 跑完 pair-verify，返回控制端侧的加密通道。
    private func verify(
        _ receiver: CarPlayReceiverControl, _ controller: CarPlayVerifyController, cseq: inout Int
    ) throws -> HAPSecureSession {
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: controller.m1PublicKey),
        ])
        cseq += 1
        let m2Raw = try receiver.receive(
            request(
                "POST", "/pair-verify", cseq: cseq, body: m1,
                type: CarPlayReceiverControl.tlv8Type))
        let m2 = try parseResponse(m2Raw)
        XCTAssertEqual(m2.status, 200)
        let m2Items = try TLV8.decode(m2.body)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))
        let m3Enc = try controller.finish(accessoryPublicKey: aPub, encrypted: m2Enc)
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m3Enc),
        ])
        cseq += 1
        let m4Raw = try receiver.receive(
            request(
                "POST", "/pair-verify", cseq: cseq, body: m3,
                type: CarPlayReceiverControl.tlv8Type))
        XCTAssertEqual(try parseResponse(m4Raw).status, 200)
        XCTAssertTrue(receiver.encrypted, "M4 之后应切到加密通道")

        let secret = try controller.sharedSecret(accessoryPublicKey: aPub)
        XCTAssertEqual(receiver.mediaSecret, secret, "双方媒体密钥应一致")
        // 控制端视角：写 = Control-Write，读 = Control-Read。
        return HAPSecureSession(
            sendKey: CarPlayReceiverControl.deriveControlKey(
                secret, info: "Control-Write-Encryption-Key"),
            recvKey: CarPlayReceiverControl.deriveControlKey(
                secret, info: "Control-Read-Encryption-Key"))
    }

    private func roundTripEncrypted(
        _ receiver: CarPlayReceiverControl, _ cipher: HAPSecureSession, _ plaintext: Data
    ) throws -> (status: Int, body: Data) {
        let out = try receiver.receive(try cipher.encrypt(plaintext))
        let plain = try cipher.pushInbound(out).reduce(Data(), +)
        return try parseResponse(plain)
    }

    // MARK: - 用例

    func testFullControlPlaneFlow() throws {
        let (receiver, controller, teardowns) = makeWorld()
        var cseq = 0

        // OPTIONS 明文可用。
        let options = try receiver.receive(request("OPTIONS", "*", cseq: cseq))
        XCTAssertEqual(try parseResponse(options).status, 200)

        let cipher = try verify(receiver, controller, cseq: &cseq)

        // 加密 /info。
        cseq += 1
        let info = try roundTripEncrypted(
            receiver, cipher, request("GET", "/info", cseq: cseq))
        XCTAssertEqual(info.status, 200)
        guard case .dict(let infoDict) = try BinaryPlist.parse(info.body) else {
            return XCTFail("info 应为字典")
        }
        XCTAssertEqual(infoDict["model"], .string("CastLink"))

        // SETUP 第一阶段（无 streams）→ 事件/时钟端口。
        cseq += 1
        let setup1Body = try BinaryPlist.serialize(.dict(["timingPort": .integer(55555)]))
        let setup1 = try roundTripEncrypted(
            receiver, cipher,
            request(
                "SETUP", "rtsp://x/1", cseq: cseq, body: setup1Body,
                type: CarPlayReceiverControl.plistType))
        guard case .dict(let ports) = try BinaryPlist.parse(setup1.body) else {
            return XCTFail("SETUP 应回字典")
        }
        XCTAssertEqual(ports["eventPort"], .integer(7001))

        // SETUP 第二阶段（type 110 投屏流）→ dataPort。
        cseq += 1
        let streams = try BinaryPlist.serialize(
            .dict([
                "streams": .array([
                    .dict(["type": .integer(110), "streamConnectionID": .integer(99)])
                ])
            ]))
        let setup2 = try roundTripEncrypted(
            receiver, cipher,
            request(
                "SETUP", "rtsp://x/1", cseq: cseq, body: streams,
                type: CarPlayReceiverControl.plistType))
        guard case .dict(let reply) = try BinaryPlist.parse(setup2.body),
            case .array(let replyStreams)? = reply["streams"],
            case .dict(let stream0) = replyStreams[0]
        else { return XCTFail("SETUP streams 应回流数组") }
        XCTAssertEqual(stream0["dataPort"], .integer(7000))

        // RECORD / feedback / command / TEARDOWN。
        cseq += 1
        XCTAssertEqual(
            try roundTripEncrypted(receiver, cipher, request("RECORD", "rtsp://x/1", cseq: cseq))
                .status, 200)
        cseq += 1
        XCTAssertEqual(
            try roundTripEncrypted(
                receiver, cipher, request("POST", "/feedback", cseq: cseq)
            ).status, 200)
        cseq += 1
        let pingBody = try BinaryPlist.serialize(.dict(["type": .string("ping")]))
        let pong = try roundTripEncrypted(
            receiver, cipher,
            request(
                "POST", "/command", cseq: cseq, body: pingBody,
                type: CarPlayReceiverControl.plistType))
        guard case .dict(let pongDict) = try BinaryPlist.parse(pong.body) else {
            return XCTFail("command 应回字典")
        }
        XCTAssertEqual(pongDict["pong"], .bool(true))
        cseq += 1
        XCTAssertEqual(
            try roundTripEncrypted(receiver, cipher, request("TEARDOWN", "rtsp://x/1", cseq: cseq))
                .status, 200)
        XCTAssertEqual(teardowns.calls.count, 1)
    }

    func testSetupBeforeVerifyRejected() throws {
        let (receiver, _, _) = makeWorld()
        XCTAssertThrowsError(
            try receiver.receive(request("SETUP", "rtsp://x/1", cseq: 1)))
        // 协议错误后会话永久失效。
        XCTAssertThrowsError(try receiver.receive(Data()))
    }

    func testUnknownEndpointGets501() throws {
        let (receiver, _, _) = makeWorld()
        let out = try receiver.receive(request("GET", "/nonsense", cseq: 1))
        XCTAssertEqual(try parseResponse(out).status, 501)
    }

    func testPairSetupEndpointSpeaksTLV8() throws {
        let (receiver, _, _) = makeWorld()
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.method, value: Data([0])),
        ])
        let out = try receiver.receive(
            request(
                "POST", "/pair-setup", cseq: 1, body: m1,
                type: CarPlayReceiverControl.tlv8Type))
        let response = try parseResponse(out)
        XCTAssertEqual(response.status, 200)
        let items = try TLV8.decode(response.body)
        XCTAssertEqual(
            TLV8.firstValue(PairingTLV.Kind.state, in: items)?.first, PairingTLV.State.m2)
        XCTAssertNotNil(TLV8.firstValue(PairingTLV.Kind.salt, in: items), "M2 应带 SRP 盐")
    }

    /// /feedback 有 plist 时回 bplist 正文；/command 无应答时回空 200；大响应分块加密。
    func testFeedbackPlistAndLargeEncryptedResponse() throws {
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKeys = CarPlayCrypto.generateEd25519()
        let controllerID = Data("ctrl".utf8)
        let verifyCrypto = CarPlayVerifyCrypto(
            accessoryID: Data("acc".utf8), accessoryLTSK: accessory.privateKey,
            knownControllers: [controllerID: controllerKeys.publicKey])
        let setupCrypto = CarPlaySetupCrypto(
            pin: "0000", accessoryID: Data("acc".utf8), accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey)
        // info 放一块超过 16384 的数据，逼响应走分块加密。
        let bigBlob = Data(repeating: 0xAB, count: 40_000)
        let handlers = CarPlayReceiverControl.Handlers(
            info: { .dict(["blob": .data(bigBlob)]) },
            feedback: { .dict(["streams": .array([])]) })
        let receiver = CarPlayReceiverControl(
            pairSetup: PairSetupServer(crypto: setupCrypto),
            pairVerify: PairVerifyServer(crypto: verifyCrypto),
            verifyCrypto: verifyCrypto, handlers: handlers)
        let controller = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controllerKeys.privateKey,
            accessoryLTPK: accessory.publicKey)
        var cseq = 0
        let cipher = try verify(receiver, controller, cseq: &cseq)

        cseq += 1
        let feedback = try roundTripEncrypted(
            receiver, cipher, request("POST", "/feedback", cseq: cseq))
        XCTAssertEqual(feedback.status, 200)
        guard case .dict(let fb) = try BinaryPlist.parse(feedback.body) else {
            return XCTFail("feedback 应回 plist")
        }
        XCTAssertEqual(fb["streams"], .array([]))

        cseq += 1
        let info = try roundTripEncrypted(receiver, cipher, request("GET", "/info", cseq: cseq))
        guard case .dict(let infoDict) = try BinaryPlist.parse(info.body) else {
            return XCTFail("info 应回 plist")
        }
        XCTAssertEqual(infoDict["blob"], .data(bigBlob), "超过 16384 的响应应分块加密后完整复原")
    }

    func testTeardownAndNonDictCommand() throws {
        let (receiver, controller, teardowns) = makeWorld()
        var cseq = 0
        let cipher = try verify(receiver, controller, cseq: &cseq)
        // /command 正文是数组（handler 只认 dict）→ 空 200。
        cseq += 1
        let array = try BinaryPlist.serialize(.array([.integer(1)]))
        let reply = try roundTripEncrypted(
            receiver, cipher,
            request(
                "POST", "/command", cseq: cseq, body: array,
                type: CarPlayReceiverControl.plistType))
        XCTAssertEqual(reply.status, 200)
        XCTAssertTrue(reply.body.isEmpty)
        // TEARDOWN 带 plist 正文 → 处理器拿到解析值。
        cseq += 1
        let teardownBody = try BinaryPlist.serialize(.dict(["streams": .array([])]))
        _ = try roundTripEncrypted(
            receiver, cipher,
            request(
                "TEARDOWN", "rtsp://x/1", cseq: cseq, body: teardownBody,
                type: CarPlayReceiverControl.plistType))
        XCTAssertEqual(teardowns.calls.count, 1)
        XCTAssertEqual(teardowns.calls[0], .dict(["streams": .array([])]))
    }

    /// L2 模糊：任意字节喂控制面，只能返回响应或抛 ProtocolError。
    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<300 {
            let (receiver, _, _) = makeWorld()
            let n = Int.random(in: 0...256, using: &rng)
            let garbage = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            do {
                _ = try receiver.receive(garbage)
            } catch is ProtocolError {
                // 预期
            } catch {
                return XCTFail("只应抛 ProtocolError，实际 \(error)")
            }
        }
    }

    func testFragmentedRequestAcrossReceives() throws {
        let (receiver, _, _) = makeWorld()
        let bytes = request("OPTIONS", "*", cseq: 3)
        let half = bytes.count / 2
        let first = try receiver.receive(bytes.prefix(half))
        XCTAssertTrue(first.isEmpty, "半个请求不应产生响应")
        let second = try receiver.receive(bytes.suffix(bytes.count - half))
        XCTAssertEqual(try parseResponse(second).status, 200)
    }

    /// 走到验证的最后一步之前：发第 1 步、收应答，备好第 3 步的明文请求和手机这一头的加密通道。
    private func readyForTheLastVerifyStep(
        _ receiver: CarPlayReceiverControl, _ controller: CarPlayVerifyController
    ) throws -> (lastStep: Data, cipher: HAPSecureSession) {
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: controller.m1PublicKey),
        ])
        let m2 = try parseResponse(
            try receiver.receive(
                request("POST", "/pair-verify", cseq: 1, body: m1, type: CarPlayReceiverControl.tlv8Type)))
        let m2Items = try TLV8.decode(m2.body)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(
                type: PairingTLV.Kind.encryptedData,
                value: try controller.finish(accessoryPublicKey: aPub, encrypted: m2Enc)),
        ])
        let secret = try controller.sharedSecret(accessoryPublicKey: aPub)
        let cipher = HAPSecureSession(
            sendKey: CarPlayReceiverControl.deriveControlKey(secret, info: "Control-Write-Encryption-Key"),
            recvKey: CarPlayReceiverControl.deriveControlKey(secret, info: "Control-Read-Encryption-Key"))
        return (
            request("POST", "/pair-verify", cseq: 2, body: m3, type: CarPlayReceiverControl.tlv8Type), cipher
        )
    }

    /// 一条明文应答占多少字节（头部 + 正文）。
    private func plainResponseLength(_ data: Data) throws -> Int {
        let headEnd = try XCTUnwrap(data.range(of: Data("\r\n\r\n".utf8)))
        return (headEnd.upperBound - data.startIndex) + (try parseResponse(data)).body.count
    }

    /// 验证最后一步的应答是明文回的，之后才加密。手机把第一条加密请求紧跟在最后一步后面、同一次写里发来时，
    /// 那条请求要被读到、被答复，后面的请求也照常——参考实现收得下这种写法（把已经读进来的余下字节交给新密钥）。
    /// 要是把它们留在缓冲里当明文，这条请求没有应答，之后每一条都解不开。
    func testAnEncryptedRequestGluedBehindTheLastVerifyStepIsAnswered() throws {
        let (receiver, controller, _) = makeWorld()
        let (lastStep, cipher) = try readyForTheLastVerifyStep(receiver, controller)

        var glued = lastStep
        glued.append(try cipher.encrypt(request("OPTIONS", "*", cseq: 3)))
        let out = try receiver.receive(glued)

        let plainLength = try plainResponseLength(out)
        XCTAssertEqual(try parseResponse(out).status, 200, "最后一步的应答是明文的")
        XCTAssertTrue(receiver.encrypted)
        let rest = Data(out.dropFirst(plainLength))
        XCTAssertFalse(rest.isEmpty, "紧跟着的那条加密请求也有应答")
        let answered = try parseResponse(try cipher.pushInbound(rest).reduce(Data(), +))
        XCTAssertEqual(answered.status, 200)

        let next = try roundTripEncrypted(receiver, cipher, request("GET", "/info", cseq: 4))
        XCTAssertEqual(next.status, 200, "之后的请求照常")
    }

    /// 同上，但紧跟着的那条加密请求只到了一半，另一半下一次才到。
    func testHalfAnEncryptedRequestGluedBehindTheLastVerifyStepIsFinishedByTheNextRead() throws {
        let (receiver, controller, _) = makeWorld()
        let (lastStep, cipher) = try readyForTheLastVerifyStep(receiver, controller)
        let sealed = try cipher.encrypt(request("OPTIONS", "*", cseq: 3))
        let half = sealed.count / 2

        let first = try receiver.receive(lastStep + sealed.prefix(half))
        XCTAssertEqual(first.count, try plainResponseLength(first), "这一次只有最后一步的明文应答")
        let second = try receiver.receive(Data(sealed.dropFirst(half)))
        XCTAssertEqual(try parseResponse(try cipher.pushInbound(second).reduce(Data(), +)).status, 200)
    }

    /// 最后一步后面紧跟着的要是明文（没按规矩加密），不当成请求去答：它被当成密文，等不到一整帧。
    func testPlainBytesGluedBehindTheLastVerifyStepAreNotAnsweredAsARequest() throws {
        let (receiver, controller, _) = makeWorld()
        let (lastStep, _) = try readyForTheLastVerifyStep(receiver, controller)
        let out = try receiver.receive(lastStep + request("OPTIONS", "*", cseq: 3))
        XCTAssertEqual(out.count, try plainResponseLength(out), "只有最后一步的应答，后面那条明文没有被答复")
    }

    func testPairVerifyInsideCipherRejected() throws {
        let (receiver, controller, _) = makeWorld()
        var cseq = 0
        let cipher = try verify(receiver, controller, cseq: &cseq)
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: controller.m1PublicKey),
        ])
        XCTAssertThrowsError(
            try receiver.receive(
                try cipher.encrypt(
                    request(
                        "POST", "/pair-verify", cseq: 9, body: m1,
                        type: CarPlayReceiverControl.tlv8Type))))
    }

    // MARK: - /auth-setup 可选回调槽位

    func testAuthSetupSlotSucceedsBeforePairVerifyAndAllowsSetup() throws {
        var seenRequest = Data()
        let expectedReply = Data([0xAA, 0xBB, 0xCC, 0xDD])
        let (receiver, controller, _) = makeWorld(authSetup: { body in
            seenRequest = body
            return expectedReply
        })
        XCTAssertFalse(receiver.authSetupCompleted)

        let challenge = Data([0x01, 0x02, 0x03, 0x04])
        let rawReply = try receiver.receive(request("POST", "/auth-setup", cseq: 1, body: challenge))
        let parsed = try parseResponse(rawReply)
        XCTAssertEqual(parsed.status, 200)
        XCTAssertEqual(parsed.body, expectedReply)
        XCTAssertEqual(seenRequest, challenge)
        XCTAssertTrue(receiver.authSetupCompleted)

        // 随后走 pair-verify 并 SETUP 应放行。
        var cseq = 1
        let cipher = try verify(receiver, controller, cseq: &cseq)
        cseq += 1
        let setupBody = try BinaryPlist.serialize(.dict(["timingPort": .integer(5000)]))
        let setupReply = try roundTripEncrypted(
            receiver, cipher,
            request(
                "SETUP", "rtsp://x/1", cseq: cseq, body: setupBody, type: CarPlayReceiverControl.plistType))
        XCTAssertEqual(setupReply.status, 200)
    }

    func testSetupBeforeAuthSetupIsRejectedWhenSlotConfigured() throws {
        let (receiver, controller, _) = makeWorld(authSetup: { _ in Data([0x01]) })
        var cseq = 0
        let cipher = try verify(receiver, controller, cseq: &cseq)
        cseq += 1
        let setupBody = try BinaryPlist.serialize(.dict(["timingPort": .integer(5000)]))
        XCTAssertThrowsError(
            try receiver.receive(
                try cipher.encrypt(
                    request(
                        "SETUP", "rtsp://x/1", cseq: cseq, body: setupBody,
                        type: CarPlayReceiverControl.plistType)))
        ) { error in
            guard case ProtocolError.authenticationFailed = error else {
                return XCTFail("期望 authenticationFailed，实际 \(error)")
            }
        }
    }

    func testAuthSetupFailureTerminatesSession() throws {
        struct AuthError: Error {}
        let (receiver, _, _) = makeWorld(authSetup: { _ in throw AuthError() })
        XCTAssertThrowsError(
            try receiver.receive(request("POST", "/auth-setup", cseq: 1, body: Data([0x01]))))
        XCTAssertFalse(receiver.authSetupCompleted)
        // 失败后会话永久失效。
        XCTAssertThrowsError(try receiver.receive(request("OPTIONS", "*", cseq: 2))) { error in
            XCTAssertEqual(error as? ProtocolError, .closed)
        }
    }

    func testAuthSetupWithoutHandlerReturns501() throws {
        let (receiver, _, _) = makeWorld(authSetup: nil)
        let rawReply = try receiver.receive(request("POST", "/auth-setup", cseq: 1, body: Data([0x01])))
        let parsed = try parseResponse(rawReply)
        XCTAssertEqual(parsed.status, 501)
        XCTAssertFalse(receiver.authSetupCompleted)
    }

    /// 手机把配件认证排在验证之后（加密通道里）时照样应答，之后的 SETUP 放行。
    /// 我们自己的真机记录里 `/auth-setup` 均排在 `/pair-verify` 之后，参考实现两种都收；原先只收验证之前的，排在之后的话这条控制连接当场作废。
    func testAuthSetupInsideEncryptedChannelIsAnsweredAndAllowsSetup() throws {
        var seenRequest = Data()
        let expectedReply = Data([0xAA, 0xBB, 0xCC, 0xDD])
        let (receiver, controller, _) = makeWorld(authSetup: { body in
            seenRequest = body
            return expectedReply
        })
        var cseq = 0
        let cipher = try verify(receiver, controller, cseq: &cseq)
        XCTAssertFalse(receiver.authSetupCompleted)

        cseq += 1
        let challenge = Data([0x01, 0x02, 0x03, 0x04])
        let authReply = try roundTripEncrypted(
            receiver, cipher, request("POST", "/auth-setup", cseq: cseq, body: challenge))
        XCTAssertEqual(authReply.status, 200)
        XCTAssertEqual(authReply.body, expectedReply)
        XCTAssertEqual(seenRequest, challenge)
        XCTAssertTrue(receiver.authSetupCompleted)

        cseq += 1
        let setupBody = try BinaryPlist.serialize(.dict(["timingPort": .integer(5000)]))
        let setupReply = try roundTripEncrypted(
            receiver, cipher,
            request(
                "SETUP", "rtsp://x/1", cseq: cseq, body: setupBody, type: CarPlayReceiverControl.plistType))
        XCTAssertEqual(setupReply.status, 200)
    }

    func testOnTraceReportsMethodPathStatusStagesAndErrorsWithoutPayloadBytes() throws {
        var events: [CarPlayReceiverControl.TraceEvent] = []
        let (receiver, controller, _) = makeWorld(authSetup: nil, onTrace: { events.append($0) })

        // 1. 收到未实现的 /auth-setup 返回 501，onTrace 必须记下 status=501 供真机排查。
        _ = try receiver.receive(request("POST", "/auth-setup", cseq: 1, body: Data([0xAA, 0xBB])))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].method, "POST")
        XCTAssertEqual(events[0].path, "/auth-setup")
        XCTAssertEqual(events[0].status, 501)
        XCTAssertEqual(events[0].requestBytes, 2)
        XCTAssertFalse(events[0].encrypted)
        XCTAssertNil(events[0].error)

        // 2. pair-verify M1/M3 推进 stage。
        var cseq = 1
        _ = try verify(receiver, controller, cseq: &cseq)
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events[1].path, "/pair-verify")
        XCTAssertEqual(events[1].pairVerifyStage, .expectM3)
        XCTAssertEqual(events[2].pairVerifyStage, .completed)

        // 3. 验证前直接 SETUP 抛错时，onTrace 记下结构化 error 枚举（无自由文本）且 rtsp:// 路径已脱敏为 "rtsp:"。
        var failEvents: [CarPlayReceiverControl.TraceEvent] = []
        let (receiver2, _, _) = makeWorld(authSetup: nil, onTrace: { failEvents.append($0) })
        let setupBody = try BinaryPlist.serialize(.dict([:]))
        XCTAssertThrowsError(
            try receiver2.receive(
                request(
                    "SETUP", "rtsp://192.168.43.1/secret-session-id", cseq: 1, body: setupBody,
                    type: CarPlayReceiverControl.plistType)))
        XCTAssertEqual(failEvents.count, 1)
        XCTAssertEqual(failEvents[0].method, "SETUP")
        XCTAssertEqual(failEvents[0].path, "rtsp:")
        XCTAssertNil(failEvents[0].status)
        XCTAssertEqual(failEvents[0].error, .authenticationFailed)
    }

    func testCommandBeforeVerifyIsRejected() throws {
        let (receiver, _, _) = makeWorld()
        let body = try BinaryPlist.serialize(.dict(["type": .string("modesChanged")]))
        XCTAssertThrowsError(
            try receiver.receive(
                request("POST", "/command", cseq: 1, body: body, type: CarPlayReceiverControl.plistType))
        ) { error in
            guard case ProtocolError.authenticationFailed = error else {
                return XCTFail("期望 authenticationFailed，实际 \(error)")
            }
        }
    }
}
