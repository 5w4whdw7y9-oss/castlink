import CarPlayPairing
import CastLinkCore
import Foundation
import TLV8
import XCTest

@testable import CarPlayCrypto

/// 用真实加密把 pair-setup 状态机端到端跑通（SRP + M5/M6）：
/// 配件 CarPlaySetupCrypto ↔ 控制端 CarPlaySetupController，经 PairSetupServer。
final class PairSetupHandshakeTests: XCTestCase {

    private func tlvState(_ d: Data) -> UInt8? {
        TLV8.firstValue(PairingTLV.Kind.state, in: (try? TLV8.decode(d)) ?? [])?.first
    }
    private func tlvError(_ d: Data) -> UInt8? {
        TLV8.firstValue(PairingTLV.Kind.error, in: (try? TLV8.decode(d)) ?? [])?.first
    }
    private func tlv(_ items: [(UInt8, Data)]) -> Data {
        TLV8.encode(items.map { TLV8.Item(type: $0.0, value: $0.1) })
    }

    func testRealPairSetupSucceeds() throws {
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let accessoryID = Data("accessory-xyz".utf8)
        let controllerID = Data("controller-abc".utf8)

        let crypto = CarPlaySetupCrypto(
            pin: "8888", accessoryID: accessoryID, accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey)
        let ctrl = CarPlaySetupController(
            pin: "8888", controllerID: controllerID, controllerLTSK: controller.privateKey,
            controllerLTPK: controller.publicKey)
        var server = PairSetupServer(crypto: crypto)

        // M1 → M2（salt + B）
        let m1 = tlv([
            (PairingTLV.Kind.state, Data([PairingTLV.State.m1])),
            (PairingTLV.Kind.method, Data([0])),
        ])
        let m2 = server.step(m1)
        XCTAssertEqual(tlvState(m2), PairingTLV.State.m2)
        let m2Items = try TLV8.decode(m2)
        let salt = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.salt, in: m2Items))
        let bPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))

        // 控制端算 A、M1proof、K
        let m3data = ctrl.respondM2(salt: salt, serverPublic: bPub)
        let m3 = tlv([
            (PairingTLV.Kind.state, Data([PairingTLV.State.m3])),
            (PairingTLV.Kind.publicKey, m3data.clientPublic),
            (PairingTLV.Kind.proof, m3data.clientProof),
        ])
        let m4 = server.step(m3)
        XCTAssertEqual(tlvState(m4), PairingTLV.State.m4)
        XCTAssertNil(tlvError(m4), "SRP 证明应通过")

        // M5（控制端加密设备信息）→ M6（配件加密设备信息）
        let m5enc = try ctrl.makeM5(sessionKey: m3data.sessionKey)
        let m5 = tlv([
            (PairingTLV.Kind.state, Data([PairingTLV.State.m5])),
            (PairingTLV.Kind.encryptedData, m5enc),
        ])
        let m6 = server.step(m5)
        XCTAssertEqual(tlvState(m6), PairingTLV.State.m6)
        XCTAssertNil(tlvError(m6))
        XCTAssertEqual(server.stage, .completed)

        // 控制端校验 M6，拿到配件身份；配件侧记录了控制端公钥。
        let m6Items = try TLV8.decode(m6)
        let m6enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m6Items))
        let (gotAccessoryID, gotAccessoryLTPK) = try ctrl.verifyM6(
            sessionKey: m3data.sessionKey, encrypted: m6enc)
        XCTAssertEqual(gotAccessoryID, accessoryID)
        XCTAssertEqual(gotAccessoryLTPK, accessory.publicKey)
        XCTAssertEqual(crypto.pairedControllers[controllerID], controller.publicKey)
    }

    private func driveToM4(pin: String = "8888") throws -> (
        server: PairSetupServer, crypto: CarPlaySetupCrypto, sessionKey: Data
    ) {
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let crypto = CarPlaySetupCrypto(
            pin: pin, accessoryID: Data("a".utf8), accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey)
        let ctrl = CarPlaySetupController(
            pin: pin, controllerID: Data("c".utf8), controllerLTSK: controller.privateKey,
            controllerLTPK: controller.publicKey)
        var server = PairSetupServer(crypto: crypto)
        let m2 = server.step(
            tlv([
                (PairingTLV.Kind.state, Data([PairingTLV.State.m1])),
                (PairingTLV.Kind.method, Data([0])),
            ]))
        let m2Items = try TLV8.decode(m2)
        let salt = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.salt, in: m2Items))
        let bPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m3data = ctrl.respondM2(salt: salt, serverPublic: bPub)
        _ = server.step(
            tlv([
                (PairingTLV.Kind.state, Data([PairingTLV.State.m3])),
                (PairingTLV.Kind.publicKey, m3data.clientPublic),
                (PairingTLV.Kind.proof, m3data.clientProof),
            ]))
        return (server, crypto, m3data.sessionKey)
    }

    func testExchangeBeforeVerifyThrows() {
        let accessory = CarPlayCrypto.generateEd25519()
        let crypto = CarPlaySetupCrypto(
            pin: "1", accessoryID: Data("a".utf8), accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey)
        XCTAssertThrowsError(try crypto.exchange(encrypted: Data(count: 20)))  // 未经 verify
    }

    /// 口令证明走完之后又从第 1 步重来：上一次谈出来的会话密钥先清掉，新的一次没走完之前不能拿它做第 5 步
    /// ——报的是「顺序不对」，而不是拿旧密钥去解。
    func testBeginningAgainForgetsTheSessionKeyOfTheLastRun() throws {
        let (_, crypto, _) = try driveToM4()

        _ = try crypto.begin()

        XCTAssertThrowsError(try crypto.exchange(encrypted: Data(count: 40))) { error in
            guard case ProtocolError.authenticationFailed = error else {
                return XCTFail("应报顺序不对，实际：\(error)")
            }
        }
    }

    func testShortM5RejectedByServer() throws {
        var (server, _, _) = try driveToM4()
        let m6 = server.step(
            tlv([
                (PairingTLV.Kind.state, Data([PairingTLV.State.m5])),
                (PairingTLV.Kind.encryptedData, Data([1, 2, 3])),  // 过短
            ]))
        XCTAssertEqual(tlvError(m6), PairingTLV.PairError.authentication)
    }

    func testTamperedM5RejectedByServer() throws {
        var (server, _, sessionKey) = try driveToM4()
        // 用正确 setupKey 加密一个「签名错误」的 TLV → 解密成功但验签失败。
        let setupKey = CarPlayCrypto.hkdfSHA512(
            ikm: sessionKey, salt: Data("Pair-Setup-Encrypt-Salt".utf8),
            info: Data("Pair-Setup-Encrypt-Info".utf8), count: 32)
        let badTLV = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.identifier, value: Data("c".utf8)),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: Data(repeating: 7, count: 32)),
            TLV8.Item(type: PairingTLV.Kind.signature, value: Data(repeating: 0, count: 64)),
        ])
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: setupKey, nonce: CarPlayVerifyCrypto.nonce("PS-Msg05"), aad: Data(), plaintext: badTLV)
        let m6 = server.step(
            tlv([
                (PairingTLV.Kind.state, Data([PairingTLV.State.m5])),
                (PairingTLV.Kind.encryptedData, sealed.ciphertext + sealed.tag),
            ]))
        XCTAssertEqual(tlvError(m6), PairingTLV.PairError.authentication)
    }

    func testM5MissingFieldsRejected() throws {
        var (server, _, sessionKey) = try driveToM4()
        let setupKey = CarPlayCrypto.hkdfSHA512(
            ikm: sessionKey, salt: Data("Pair-Setup-Encrypt-Salt".utf8),
            info: Data("Pair-Setup-Encrypt-Info".utf8), count: 32)
        let incomplete = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.identifier, value: Data("c".utf8))
        ])  // 缺 PublicKey/Signature
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: setupKey, nonce: CarPlayVerifyCrypto.nonce("PS-Msg05"), aad: Data(), plaintext: incomplete)
        let m6 = server.step(
            tlv([
                (PairingTLV.Kind.state, Data([PairingTLV.State.m5])),
                (PairingTLV.Kind.encryptedData, sealed.ciphertext + sealed.tag),
            ]))
        XCTAssertEqual(tlvError(m6), PairingTLV.PairError.authentication)
    }

    func testControllerVerifyM6Guards() {
        let ctrl = CarPlaySetupController(
            pin: "1", controllerID: Data("c".utf8),
            controllerLTSK: CarPlayCrypto.generateEd25519().privateKey,
            controllerLTPK: Data(repeating: 1, count: 32))
        XCTAssertThrowsError(
            try ctrl.verifyM6(sessionKey: Data(repeating: 1, count: 64), encrypted: Data([1, 2])))
    }

    func testWrongPinRejected() throws {
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let crypto = CarPlaySetupCrypto(
            pin: "0000", accessoryID: Data("a".utf8), accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey)
        let ctrl = CarPlaySetupController(
            pin: "9999", controllerID: Data("c".utf8), controllerLTSK: controller.privateKey,
            controllerLTPK: controller.publicKey)  // PIN 不一致
        var server = PairSetupServer(crypto: crypto)

        let m2 = server.step(
            tlv([
                (PairingTLV.Kind.state, Data([PairingTLV.State.m1])),
                (PairingTLV.Kind.method, Data([0])),
            ]))
        let m2Items = try TLV8.decode(m2)
        let salt = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.salt, in: m2Items))
        let bPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m3data = ctrl.respondM2(salt: salt, serverPublic: bPub)
        let m4 = server.step(
            tlv([
                (PairingTLV.Kind.state, Data([PairingTLV.State.m3])),
                (PairingTLV.Kind.publicKey, m3data.clientPublic),
                (PairingTLV.Kind.proof, m3data.clientProof),
            ]))
        // PIN 不符 → SRP 证明不符 → M4 带 authentication 错误。
        XCTAssertEqual(tlvError(m4), PairingTLV.PairError.authentication)
        XCTAssertEqual(server.stage, .failed)
    }
}
