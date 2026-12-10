import BinaryPlist
import CarPlayCrypto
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

/// 纯 Swift `/auth-setup`（MFiSAP v1）应答器的协议验算、错误处理与全链路闭环测试。
final class CarPlayAuthSetupResponderTests: XCTestCase {
    // MARK: - 1. 协议端到端验算：模拟 iPhone 侧独立派生 AES-KEY / AES-IV 并解密核对签名

    func testResponderProducesValidMFiSAPResponseDecodableByPeer() throws {
        let phoneKeys = CarPlayCrypto.generateX25519()
        let fixedAccessoryKeys = CarPlayCrypto.generateX25519()
        let signer = AuthSetupStubSigner(chain: Data([0x30, 0x82, 0x01, 0x02, 0xAA, 0xBB]))
        let responder = CarPlayAuthSetupResponder(
            signer: signer, generateEphemeral: { fixedAccessoryKeys })

        var request = Data([0x01])
        request.append(phoneKeys.publicKey)
        let response = try responder.respond(to: request)

        // 解析响应：[accPub:32][certLen:4 BE][cert][encSigLen:4 BE][encSig]
        XCTAssertGreaterThanOrEqual(response.count, 40)
        let accPub = Data(response.prefix(32))
        XCTAssertEqual(accPub, fixedAccessoryKeys.publicKey)

        let certLen = Int(readBE32(response, at: 32))
        XCTAssertEqual(certLen, signer.chain.count)
        let certStart = 36
        let certEnd = certStart + certLen
        XCTAssertEqual(Data(response[certStart..<certEnd]), signer.chain)

        let sigLen = Int(readBE32(response, at: certEnd))
        let sigStart = certEnd + 4
        let encryptedSig = Data(response[sigStart..<(sigStart + sigLen)])
        XCTAssertEqual(sigStart + sigLen, response.count)

        // 模拟 iPhone 侧用自己私钥 + accPub 独立计算共享密钥、派生 AES-KEY / AES-IV 解密签名。
        let phoneSecret = try CarPlayCrypto.x25519(
            privateKey: phoneKeys.privateKey, peerPublicKey: accPub)
        let aesKey = Data(CarPlayCrypto.sha1(Data("AES-KEY".utf8) + phoneSecret).prefix(16))
        let aesIV = Data(CarPlayCrypto.sha1(Data("AES-IV".utf8) + phoneSecret).prefix(16))
        let decryptedSig = try CarPlayCrypto.aes128CTR(key: aesKey, iv: aesIV, data: encryptedSig)

        let expectedDigest = CarPlayCrypto.sha256(accPub + phoneKeys.publicKey)
        XCTAssertEqual(decryptedSig, Data([0x53, 0x49, 0x47]) + expectedDigest)
    }

    // MARK: - 2. 畸形输入与低阶全零公钥拒绝

    func testResponderRejectsInvalidLengthVersionAndZeroPeerKey() {
        let responder = CarPlayAuthSetupResponder(signer: AuthSetupStubSigner())

        XCTAssertThrowsError(try responder.respond(to: Data())) { error in
            XCTAssertEqual(error as? CarPlayAuthSetupResponder.Failure, .invalidLength(0))
        }
        XCTAssertThrowsError(try responder.respond(to: Data(repeating: 0x01, count: 32))) { error in
            XCTAssertEqual(error as? CarPlayAuthSetupResponder.Failure, .invalidLength(32))
        }
        XCTAssertThrowsError(try responder.respond(to: Data([0x02]) + Data(repeating: 0x11, count: 32))) {
            error in
            XCTAssertEqual(error as? CarPlayAuthSetupResponder.Failure, .unsupportedVersion(2))
        }
        // 32 字节全 0 为 X25519 低阶点，共享密钥全零，必须拒绝。
        XCTAssertThrowsError(try responder.respond(to: Data([0x01]) + Data(repeating: 0x00, count: 32))) {
            error in
            guard let failure = error as? CarPlayAuthSetupResponder.Failure else {
                return XCTFail("期望 AuthSetupResponder.Failure，实际 \(error)")
            }
            XCTAssertTrue(failure == .zeroSharedSecret || failure == .invalidPeerKey)
        }
    }

    // MARK: - 3. 签名器/证书读取失败不泄漏敏感自由文本

    func testResponderHidesUnderlyingSignerErrorText() {
        let phoneKeys = CarPlayCrypto.generateX25519()
        let request = Data([0x01]) + phoneKeys.publicKey

        let failingSign = CarPlayAuthSetupResponder(
            signer: SecretThrowingSigner(failCert: false, failSign: true))
        XCTAssertThrowsError(try failingSign.respond(to: request)) { error in
            XCTAssertEqual(error as? CarPlayAuthSetupResponder.Failure, .signingFailed)
            XCTAssertEqual(CarPlayDiagnosticCode.classify(error), "auth_setup.signing_failed")
            XCTAssertFalse("\(error)".contains("SUPER-SECRET-PRIVATE-KEY"))
        }

        let failingCert = CarPlayAuthSetupResponder(
            signer: SecretThrowingSigner(failCert: true, failSign: false))
        XCTAssertThrowsError(try failingCert.respond(to: request)) { error in
            XCTAssertEqual(error as? CarPlayAuthSetupResponder.Failure, .certificateUnavailable)
            XCTAssertEqual(CarPlayDiagnosticCode.classify(error), "auth_setup.cert_unavailable")
            XCTAssertFalse("\(error)".contains("SUPER-SECRET-PRIVATE-KEY"))
        }
    }

    /// 应答器抛的错，控制口的诊断里只留「错误域#错误码」（`why=refused POST /auth-setup: <域>#<码>`）。
    /// 这里钉住每一种的域和码，以及这一句过了落盘前的去敏还是原样：枚举调了次序、改了名字，这条先红，
    /// 提醒调用方同步更新对应的错误码映射。
    func testEachFailureKeepsItsDomainAndCodeInDiagnostics() {
        let failures: [CarPlayAuthSetupResponder.Failure] = [
            .invalidLength(0), .unsupportedVersion(2), .invalidPeerKey, .zeroSharedSecret,
            .certificateUnavailable, .signingFailed, .cipherFailed,
        ]
        for (code, failure) in failures.enumerated() {
            let bridged = failure as NSError
            XCTAssertEqual(
                bridged.domain, "CarPlaySameDevice.CarPlayAuthSetupResponder.Failure", "\(failure)")
            XCTAssertEqual(bridged.code, code, "\(failure)")
            let why = "refused POST /auth-setup: \(bridged.domain)#\(bridged.code)"
            XCTAssertEqual(ErrorDigest.redacting(why), why, "去敏不该动这一句：\(failure)")
            XCTAssertLessThanOrEqual(why.count, ErrorDigest.textLimit, "这一句不该被截短")
        }
    }

    // MARK: - 4. 通过 responder.handler 接入 CarPlaySameDeviceSource 跑通真实 RTSP /auth-setup

    func testResponderWiresIntoSameDeviceSourceOverRTSP() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let signer = AuthSetupStubSigner()
        let responder = CarPlayAuthSetupResponder(signer: signer)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-auth-setup".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-MFiSAP",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource(
            identityStore: AuthSetupReadyIdentityStore(),
            activator: NoOpStubActivator(),
            config: config,
            authSetup: responder.handler)

        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        _ = try await source.start(prefer: .hd1080p30, env: env)

        let control = try await fabric.connect(to: config.controlEndpoint)
        let incomingInbox = CarPlayTestStreamInbox(control.incoming)
        defer { incomingInbox.cancel() }

        let phoneX25519 = CarPlayCrypto.generateX25519()
        var headers = RTSPHeaders()
        headers.set("CSeq", "1")
        let req = RTSPMessage.encode(
            RTSPMessage.Request(
                method: "POST", uri: "/auth-setup", headers: headers,
                body: Data([0x01]) + phoneX25519.publicKey))
        try await control.send(req)

        let replyBytes = try await incomingInbox.next(description: "/auth-setup 应答")
        guard let headEnd = replyBytes.range(of: Data("\r\n\r\n".utf8)) else {
            return XCTFail("响应头不完整")
        }
        let head = String(decoding: replyBytes[replyBytes.startIndex..<headEnd.lowerBound], as: UTF8.self)
        XCTAssertTrue(head.hasPrefix("RTSP/1.0 200 OK"))
        let body = Data(replyBytes[headEnd.upperBound...])
        XCTAssertGreaterThan(body.count, 40)

        // 核对响应中证书链段。
        let certLen = Int(readBE32(body, at: 32))
        XCTAssertEqual(Data(body[36..<(36 + certLen)]), signer.chain)

        await control.close()
        await source.stop()
    }

    // MARK: - Helpers

    private func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }
}

private struct AuthSetupReadyIdentityStore: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

private struct AuthSetupStubSigner: CarPlayAuthSigner {
    let chain: Data

    init(chain: Data = Data([0xDE, 0xAD, 0xBE, 0xEF])) {
        self.chain = chain
    }

    func certificateChain() throws -> Data { chain }

    func sign(challenge: Data) throws -> Data {
        Data([0x53, 0x49, 0x47]) + challenge
    }
}

private struct SecretThrowingSigner: CarPlayAuthSigner {
    struct LeakyError: Error, CustomStringConvertible {
        var description: String { "SUPER-SECRET-PRIVATE-KEY-BYTES" }
    }

    let failCert: Bool
    let failSign: Bool

    func certificateChain() throws -> Data {
        if failCert { throw LeakyError() }
        return Data([0x01, 0x02])
    }

    func sign(challenge: Data) throws -> Data {
        if failSign { throw LeakyError() }
        return Data(repeating: 0xAA, count: 64)
    }
}

private struct NoOpStubActivator: SameDeviceActivator {
    func activate(request: SameDeviceActivationRequest) async throws -> any SameDeviceActivationHandle {
        Handle()
    }

    private final class Handle: SameDeviceActivationHandle, Sendable {
        let events: AsyncStream<SameDeviceActivatorEvent>
        private let continuation: AsyncStream<SameDeviceActivatorEvent>.Continuation

        init() {
            let (s, c) = AsyncStream<SameDeviceActivatorEvent>.makeStream()
            self.events = s
            self.continuation = c
        }

        func deactivate() async {
            continuation.finish()
        }
    }
}
