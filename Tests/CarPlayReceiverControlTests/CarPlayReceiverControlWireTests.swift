import BinaryPlist
import CarPlayCrypto
import CarPlayPairing
import CastLinkCore
import Foundation
import RTSPMessage
import TLV8
import XCTest

@testable import CarPlayReceiverControl

/// 控制面在线上的几条「第一次接真手机容易断」的行为：
/// 起始行的协议名两种都收、应答照请求的回；空体应答也写长度；配对在同一条连接上能重来；
/// 16 字节整数的流号不让整条 SETUP 失败。
final class CarPlayReceiverControlWireTests: XCTestCase {

    private struct World {
        let receiver: CarPlayReceiverControl
        let controller: CarPlayVerifyController
        let setups: SetupLog
    }

    private final class SetupLog: @unchecked Sendable {
        var requests: [BinaryPlist.Value] = []
    }

    private func makeWorld() -> World {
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
        let setups = SetupLog()
        let handlers = CarPlayReceiverControl.Handlers(
            info: { .dict(["model": .string("CastLink")]) },
            setup: { request in
                setups.requests.append(request)
                return .dict(["eventPort": .integer(7001), "timingPort": .integer(7002)])
            })
        let receiver = CarPlayReceiverControl(
            pairSetup: PairSetupServer(crypto: setupCrypto),
            pairVerify: PairVerifyServer(crypto: verifyCrypto),
            verifyCrypto: verifyCrypto, handlers: handlers)
        let controller = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controllerKeys.privateKey,
            accessoryLTPK: accessory.publicKey)
        return World(receiver: receiver, controller: controller, setups: setups)
    }

    private func request(
        _ method: String, _ uri: String, cseq: Int, body: Data = Data(), type: String? = nil,
        version: String = "RTSP/1.0"
    ) -> Data {
        var headers = RTSPHeaders()
        headers.set("CSeq", String(cseq))
        if let type { headers.set("Content-Type", type) }
        return RTSPMessage.encode(
            RTSPMessage.Request(method: method, uri: uri, headers: headers, body: body, version: version))
    }

    private func reply(_ data: Data) throws -> RTSPMessage.Response {
        let parsed = try XCTUnwrap(try RTSPMessage.parseResponse(data), "应答不完整")
        XCTAssertEqual(parsed.1, data.count, "应答后面还有多余的字节")
        return parsed.0
    }

    private func tlv(_ data: Data, _ kind: UInt8) throws -> Data? {
        TLV8.firstValue(kind, in: try TLV8.decode(data))
    }

    private func verifyM1(_ controller: CarPlayVerifyController) -> Data {
        TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: controller.m1PublicKey),
        ])
    }

    /// 走完验证（两步请求都用给定的协议名），返回手机这一侧的加密通道。
    private func verify(_ world: World, cseq: inout Int, version: String = "RTSP/1.0") throws
        -> HAPSecureSession
    {
        cseq += 1
        let m2 = try reply(
            try world.receiver.receive(
                request(
                    "POST", "/pair-verify", cseq: cseq, body: verifyM1(world.controller),
                    type: CarPlayReceiverControl.tlv8Type, version: version)))
        XCTAssertEqual(m2.statusCode, 200)
        XCTAssertEqual(m2.version, version)
        XCTAssertNil(try tlv(m2.body, PairingTLV.Kind.error), "第 1 步被拒了")
        let accessoryKey = try XCTUnwrap(try tlv(m2.body, PairingTLV.Kind.publicKey))
        let proof = try XCTUnwrap(try tlv(m2.body, PairingTLV.Kind.encryptedData))
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(
                type: PairingTLV.Kind.encryptedData,
                value: try world.controller.finish(accessoryPublicKey: accessoryKey, encrypted: proof)),
        ])
        cseq += 1
        let m4 = try reply(
            try world.receiver.receive(
                request(
                    "POST", "/pair-verify", cseq: cseq, body: m3,
                    type: CarPlayReceiverControl.tlv8Type, version: version)))
        XCTAssertEqual(m4.statusCode, 200)
        XCTAssertNil(try tlv(m4.body, PairingTLV.Kind.error), "第 3 步被拒了")
        XCTAssertTrue(world.receiver.encrypted)
        let secret = try world.controller.sharedSecret(accessoryPublicKey: accessoryKey)
        return HAPSecureSession(
            sendKey: CarPlayReceiverControl.deriveControlKey(secret, info: "Control-Write-Encryption-Key"),
            recvKey: CarPlayReceiverControl.deriveControlKey(secret, info: "Control-Read-Encryption-Key"))
    }

    /// 加密通道里发一条请求，返回解出来的应答。
    private func exchange(_ world: World, _ cipher: HAPSecureSession, _ plain: Data) throws
        -> RTSPMessage.Response
    {
        let wire = try world.receiver.receive(try cipher.encrypt(plain))
        var plainReply = Data()
        for part in try cipher.pushInbound(wire) { plainReply.append(part) }
        return try reply(plainReply)
    }

    // MARK: - 起始行的协议名

    func testEachReplyUsesTheProtocolNameOfItsRequest() throws {
        let world = makeWorld()
        let http = try world.receiver.receive(request("GET", "/info", cseq: 1, version: "HTTP/1.1"))
        XCTAssertTrue(String(decoding: http, as: UTF8.self).hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertEqual(try reply(http).headers.cseq, 1)

        // 同一条连接上下一条换了协议名：应答跟着这一条走，不记上一条的。
        let rtsp = try world.receiver.receive(request("OPTIONS", "*", cseq: 2))
        XCTAssertTrue(String(decoding: rtsp, as: UTF8.self).hasPrefix("RTSP/1.0 200 OK\r\n"))

        let refused = try world.receiver.receive(
            request("GET_PARAMETER", "rtsp://x", cseq: 3, version: "HTTP/1.1"))
        XCTAssertTrue(String(decoding: refused, as: UTF8.self).hasPrefix("HTTP/1.1 501 Not Implemented\r\n"))
    }

    // MARK: - 应答的头部

    /// 项和次序照参考实现：`Server`、`Content-Length`、`Content-Type`、`CSeq`，OPTIONS 另带 `Public`。
    /// 参考每条应答都是这一组，空体也写长度和内容类型。
    func testEveryReplyCarriesTheReferenceHeadersInTheReferenceOrder() throws {
        let world = makeWorld()
        func head(_ wire: Data) -> String {
            let text = String(decoding: wire, as: UTF8.self)
            return text.components(separatedBy: "\r\n\r\n")[0] + "\r\n\r\n"
        }

        // 空体：长度写 0，内容类型是通用的那一种；OPTIONS 多一条 Public。
        XCTAssertEqual(
            String(decoding: try world.receiver.receive(request("OPTIONS", "*", cseq: 2)), as: UTF8.self),
            "RTSP/1.0 200 OK\r\nServer: CastLink/1.0\r\nContent-Length: 0\r\n"
                + "Content-Type: application/octet-stream\r\nCSeq: 2\r\n"
                + "Public: OPTIONS, GET, POST, SETUP, RECORD, TEARDOWN\r\n\r\n")

        // 不认的请求：501，同一组头部，没有 Public。
        XCTAssertEqual(
            String(
                decoding: try world.receiver.receive(request("GET_PARAMETER", "rtsp://x", cseq: 3)),
                as: UTF8.self),
            "RTSP/1.0 501 Not Implemented\r\nServer: CastLink/1.0\r\nContent-Length: 0\r\n"
                + "Content-Type: application/octet-stream\r\nCSeq: 3\r\n\r\n")

        // 带体的：长度是体的字节数，内容类型是这一条自己的。
        let info = try world.receiver.receive(request("GET", "/info", cseq: 4))
        let infoBody = try reply(info).body
        XCTAssertFalse(infoBody.isEmpty)
        XCTAssertEqual(
            head(info),
            "RTSP/1.0 200 OK\r\nServer: CastLink/1.0\r\nContent-Length: \(infoBody.count)\r\n"
                + "Content-Type: application/x-apple-binary-plist\r\nCSeq: 4\r\n\r\n")

        let pairing = try world.receiver.receive(
            request(
                "POST", "/pair-setup", cseq: 5,
                body: TLV8.encode([TLV8.Item(type: PairingTLV.Kind.state, value: Data([1]))]),
                type: CarPlayReceiverControl.tlv8Type))
        let pairingBody = try reply(pairing).body
        XCTAssertEqual(
            head(pairing),
            "RTSP/1.0 200 OK\r\nServer: CastLink/1.0\r\nContent-Length: \(pairingBody.count)\r\n"
                + "Content-Type: application/pairing+tlv8\r\nCSeq: 5\r\n\r\n")

        // 请求没带 CSeq：应答也不带，别的照旧。
        XCTAssertEqual(
            String(
                decoding: try world.receiver.receive(Data("OPTIONS * RTSP/1.0\r\n\r\n".utf8)),
                as: UTF8.self),
            "RTSP/1.0 200 OK\r\nServer: CastLink/1.0\r\nContent-Length: 0\r\n"
                + "Content-Type: application/octet-stream\r\n"
                + "Public: OPTIONS, GET, POST, SETUP, RECORD, TEARDOWN\r\n\r\n")

        // CSeq 原样带回（参考不把它当数字解析）。
        let odd = try world.receiver.receive(Data("OPTIONS * RTSP/1.0\r\nCSeq: 007\r\n\r\n".utf8))
        XCTAssertTrue(String(decoding: odd, as: UTF8.self).contains("\r\nCSeq: 007\r\n"))
    }

    func testAWholeSessionSpokenWithTheOtherProtocolNameWorks() throws {
        let world = makeWorld()
        var cseq = 0
        let cipher = try verify(world, cseq: &cseq, version: "HTTP/1.1")

        let info = try exchange(world, cipher, request("GET", "/info", cseq: 10, version: "HTTP/1.1"))
        XCTAssertEqual(info.statusCode, 200)
        XCTAssertEqual(info.version, "HTTP/1.1")
        XCTAssertEqual(try BinaryPlist.parse(info.body), .dict(["model": .string("CastLink")]))

        let setup = try exchange(
            world, cipher,
            request(
                "SETUP", "rtsp://192.168.1.2/1", cseq: 11,
                body: try BinaryPlist.serialize(.dict(["timingPort": .integer(5000)])),
                type: CarPlayReceiverControl.plistType, version: "HTTP/1.1"))
        XCTAssertEqual(setup.statusCode, 200)
        XCTAssertEqual(setup.version, "HTTP/1.1")
        let record = try exchange(
            world, cipher, request("RECORD", "rtsp://192.168.1.2/1", cseq: 12, version: "HTTP/1.1"))
        XCTAssertEqual(record.statusCode, 200)
        XCTAssertEqual(record.headers.contentLength, 0, "空体应答也写长度")
    }

    func testAProtocolNameThatIsNeitherStillEndsTheSession() throws {
        let world = makeWorld()
        XCTAssertThrowsError(
            try world.receiver.receive(Data("GET /info HTTP/1.0\r\nCSeq: 1\r\n\r\n".utf8))
        ) { error in
            XCTAssertFalse("\(error)".contains("/info"), "报错里带了对端的原文：\(error)")
        }
        XCTAssertThrowsError(try world.receiver.receive(request("OPTIONS", "*", cseq: 2))) { error in
            XCTAssertEqual(error as? ProtocolError, .closed)
        }
    }

    // MARK: - 配对在同一条连接上重来

    func testAVerificationLeftHalfWayCanBeStartedAgainOnTheSameConnection() throws {
        let world = makeWorld()
        // 手机发了第 1 步、拿到第 2 步之后没有接着走，而是从第 1 步重新来。
        let first = try reply(
            try world.receiver.receive(
                request(
                    "POST", "/pair-verify", cseq: 1, body: verifyM1(world.controller),
                    type: CarPlayReceiverControl.tlv8Type)))
        XCTAssertNil(try tlv(first.body, PairingTLV.Kind.error))
        XCTAssertFalse(world.receiver.encrypted)

        var cseq = 1
        let cipher = try verify(world, cseq: &cseq)
        let info = try exchange(world, cipher, request("GET", "/info", cseq: 10))
        XCTAssertEqual(info.statusCode, 200)
    }

    func testAFailedVerificationDoesNotSpoilTheConnectionForTheNextOne() throws {
        let world = makeWorld()
        // 第一次验证：第 3 步交了一段解不开的东西，被拒。
        _ = try world.receiver.receive(
            request(
                "POST", "/pair-verify", cseq: 1, body: verifyM1(world.controller),
                type: CarPlayReceiverControl.tlv8Type))
        let bogus = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: Data(repeating: 0x5A, count: 48)),
        ])
        let refused = try reply(
            try world.receiver.receive(
                request(
                    "POST", "/pair-verify", cseq: 2, body: bogus, type: CarPlayReceiverControl.tlv8Type)))
        XCTAssertEqual(refused.statusCode, 200)
        XCTAssertEqual(
            try tlv(refused.body, PairingTLV.Kind.error), Data([PairingTLV.PairError.authentication]))
        XCTAssertFalse(world.receiver.encrypted)
        XCTAssertNil(world.receiver.mediaSecret)

        // 同一条连接上从第 1 步重来：这次走得通，通道切到加密，之后的请求照常答。
        var cseq = 2
        let cipher = try verify(world, cseq: &cseq)
        XCTAssertNotNil(world.receiver.mediaSecret)
        let setup = try exchange(
            world, cipher,
            request(
                "SETUP", "rtsp://192.168.1.2/1", cseq: 10,
                body: try BinaryPlist.serialize(.dict(["timingPort": .integer(5000)])),
                type: CarPlayReceiverControl.plistType))
        XCTAssertEqual(setup.statusCode, 200)
    }

    /// pair-setup 走到一半从第 1 步重来（真的加密，不是假的）：重来换一份盐和公钥，按新的这一份走得通。
    func testAPairingLeftHalfWayStartsOverWithFreshMaterial() throws {
        let world = makeWorld()
        let phoneKeys = CarPlayCrypto.generateEd25519()
        let phone = CarPlaySetupController(
            pin: "3939", controllerID: Data("new-iphone".utf8), controllerLTSK: phoneKeys.privateKey,
            controllerLTPK: phoneKeys.publicKey)
        var cseq = 0
        func pairSetup(_ body: Data) throws -> Data {
            cseq += 1
            let response = try reply(
                try world.receiver.receive(
                    request(
                        "POST", "/pair-setup", cseq: cseq, body: body,
                        type: CarPlayReceiverControl.tlv8Type)))
            XCTAssertEqual(response.statusCode, 200)
            return response.body
        }
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.method, value: Data([0])),
        ])

        let firstM2 = try pairSetup(m1)
        let secondM2 = try pairSetup(m1)
        XCTAssertNil(try tlv(secondM2, PairingTLV.Kind.error), "重来的第 1 步被拒了")
        XCTAssertNotEqual(
            try tlv(firstM2, PairingTLV.Kind.salt), try tlv(secondM2, PairingTLV.Kind.salt), "重来要换盐")
        XCTAssertNotEqual(
            try tlv(firstM2, PairingTLV.Kind.publicKey), try tlv(secondM2, PairingTLV.Kind.publicKey),
            "重来要换公钥")

        let answer = phone.respondM2(
            salt: try XCTUnwrap(try tlv(secondM2, PairingTLV.Kind.salt)),
            serverPublic: try XCTUnwrap(try tlv(secondM2, PairingTLV.Kind.publicKey)))
        let m4 = try pairSetup(
            TLV8.encode([
                TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
                TLV8.Item(type: PairingTLV.Kind.publicKey, value: answer.clientPublic),
                TLV8.Item(type: PairingTLV.Kind.proof, value: answer.clientProof),
            ]))
        XCTAssertNil(try tlv(m4, PairingTLV.Kind.error))
        let m6 = try pairSetup(
            TLV8.encode([
                TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m5])),
                TLV8.Item(
                    type: PairingTLV.Kind.encryptedData,
                    value: try phone.makeM5(sessionKey: answer.sessionKey)),
            ]))
        XCTAssertNil(try tlv(m6, PairingTLV.Kind.error))
        let accessory = try phone.verifyM6(
            sessionKey: answer.sessionKey,
            encrypted: try XCTUnwrap(try tlv(m6, PairingTLV.Kind.encryptedData)))
        XCTAssertEqual(accessory.accessoryID, Data("castlink-acc".utf8))
        XCTAssertFalse(world.receiver.encrypted, "配对不切加密通道，验证才切")
    }

    // MARK: - 16 字节整数的流号

    /// 手机把流号写成 16 字节整数（苹果的格式对超过有符号 64 位上限的无符号数就是这么写的）时，
    /// SETUP 照常交到处理回调手里，流号是读出来的那个无符号数。正文由 Python `plistlib` 生成：
    /// `{"streams": [{"type": 110, "streamConnectionID": 2**64 - 3}]}`。
    func testASetupWhoseStreamNumberIsASixteenByteIntegerReachesTheHandler() throws {
        let world = makeWorld()
        var cseq = 0
        let cipher = try verify(world, cseq: &cseq)
        let body = Self.bytes(
            "62706c6973743030d101025773747265616d73a103d2040506075f101273747265616d436f6e6e656374696f6e"
                + "49445474797065140000000000000000fffffffffffffffd106e080b13151a2f344500000000000001"
                + "01000000000000000800000000000000000000000000000047")
        let setup = try exchange(
            world, cipher,
            request(
                "SETUP", "rtsp://192.168.1.2/1", cseq: 10, body: body,
                type: CarPlayReceiverControl.plistType))
        XCTAssertEqual(setup.statusCode, 200)
        XCTAssertEqual(
            world.setups.requests,
            [
                .dict([
                    "streams": .array([
                        .dict([
                            "type": .integer(110),
                            "streamConnectionID": .unsigned(UInt64.max - 2),
                        ])
                    ])
                ])
            ])
    }

    private static func bytes(_ hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return data
    }
}
