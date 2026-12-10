import CarPlayPairing
import CastLinkCore
import Foundation
import TLV8
import XCTest

@testable import CarPlayCrypto

/// 用真实加密把 pair-verify 状态机端到端跑通：配件(CarPlayVerifyCrypto) ↔ 控制端(CarPlayVerifyController)。
final class PairVerifyHandshakeTests: XCTestCase {

    private func tlvState(_ data: Data) -> UInt8? {
        TLV8.firstValue(PairingTLV.Kind.state, in: (try? TLV8.decode(data)) ?? [])?.first
    }
    private func tlvError(_ data: Data) -> UInt8? {
        TLV8.firstValue(PairingTLV.Kind.error, in: (try? TLV8.decode(data)) ?? [])?.first
    }

    private func makeParties() -> (accessory: CarPlayVerifyCrypto, controller: CarPlayVerifyController) {
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let accessoryID = Data("accessory-1".utf8)
        let controllerID = Data("controller-1".utf8)
        let crypto = CarPlayVerifyCrypto(
            accessoryID: accessoryID, accessoryLTSK: accessory.privateKey,
            knownControllers: [controllerID: controller.publicKey])
        let ctrl = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey)
        return (crypto, ctrl)
    }

    func testRealPairVerifySucceeds() throws {
        let (accessoryCrypto, controller) = makeParties()
        var server = PairVerifyServer(crypto: accessoryCrypto)

        // M1: 控制端临时公钥。
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: controller.m1PublicKey),
        ])
        let m2 = server.step(m1)
        XCTAssertEqual(tlvState(m2), PairingTLV.State.m2)
        let m2Items = try TLV8.decode(m2)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))

        // 控制端校验配件签名、产出 M3。
        let m3Enc = try controller.finish(accessoryPublicKey: aPub, encrypted: m2Enc)
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m3Enc),
        ])
        let m4 = server.step(m3)
        XCTAssertEqual(tlvState(m4), PairingTLV.State.m4)
        XCTAssertNil(tlvError(m4), "真实握手应成功，无错误")
        XCTAssertEqual(server.stage, .completed)
    }

    func testUnknownControllerRejected() throws {
        // 配件不认识这个控制端（knownControllers 为空）→ M3 校验失败。
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let crypto = CarPlayVerifyCrypto(
            accessoryID: Data("acc".utf8), accessoryLTSK: accessory.privateKey, knownControllers: [:])
        let ctrl = CarPlayVerifyController(
            controllerID: Data("ctrl".utf8), controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey)
        var server = PairVerifyServer(crypto: crypto)

        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: ctrl.m1PublicKey),
        ])
        let m2 = server.step(m1)
        let m2Items = try TLV8.decode(m2)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))
        let m3Enc = try ctrl.finish(accessoryPublicKey: aPub, encrypted: m2Enc)
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m3Enc),
        ])
        let m4 = server.step(m3)
        XCTAssertEqual(tlvError(m4), PairingTLV.PairError.authentication)
        XCTAssertEqual(server.stage, .failed)
    }

    /// 控制端的公钥到验证的最后一步才查：握手开始时还不认得、中途才配上的控制端，也验得过
    /// （接收端上配对和验证紧挨着，配对时学到的公钥是这样接到验证上的）。查的是它报上来的那个 ID。
    func testTheControllerKeyIsLookedUpAtTheLastStepNotWhenTheHandshakeBegins() throws {
        final class Table: @unchecked Sendable {
            private let lock = NSLock()
            private var keys: [Data: Data] = [:]
            private var asked: [Data] = []
            func add(_ id: Data, _ key: Data) { lock.withLock { keys[id] = key } }
            func key(for id: Data) -> Data? {
                lock.withLock {
                    asked.append(id)
                    return keys[id]
                }
            }
            var lookups: [Data] { lock.withLock { asked } }
        }
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("ctrl".utf8)
        let table = Table()
        let crypto = CarPlayVerifyCrypto(
            accessoryID: Data("acc".utf8), accessoryLTSK: accessory.privateKey,
            controllerKey: { table.key(for: $0) })
        let ctrl = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey)
        var server = PairVerifyServer(crypto: crypto)

        let m2 = server.step(
            TLV8.encode([
                TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
                TLV8.Item(type: PairingTLV.Kind.publicKey, value: ctrl.m1PublicKey),
            ]))
        XCTAssertEqual(table.lookups, [], "第一步还不知道对面是谁，不查")
        let m2Items = try TLV8.decode(m2)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))

        // 握手走到一半，这个控制端才配上。
        table.add(controllerID, controller.publicKey)

        let m4 = server.step(
            TLV8.encode([
                TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
                TLV8.Item(
                    type: PairingTLV.Kind.encryptedData,
                    value: try ctrl.finish(accessoryPublicKey: aPub, encrypted: m2Enc)),
            ]))
        XCTAssertNil(tlvError(m4), "中途配上的控制端应验得过")
        XCTAssertEqual(server.stage, .completed)
        XCTAssertEqual(table.lookups, [controllerID], "只查一次，查的是它报上来的 ID")
        XCTAssertEqual(crypto.verifiedControllerID, controllerID)
    }

    /// 第 1 步每来一次都从头开始。第二次的第 1 步半路失败（这里给的是全零的公钥），上一次留下的中间值不能
    /// 还在：拿上一次的第 3 步来，按「顺序不对」拒掉，而不是照旧验过去。
    func testAFirstStepThatFailsLeavesNothingOfTheEarlierOneBehind() throws {
        let (accessory, controller) = makeParties()
        let first = try accessory.respond(controllerPublicKey: controller.m1PublicKey)
        let third = try controller.finish(
            accessoryPublicKey: first.accessoryPublicKey, encrypted: first.encrypted)

        XCTAssertThrowsError(try accessory.respond(controllerPublicKey: Data(count: 32)))

        XCTAssertThrowsError(try accessory.verify(encrypted: third))
        XCTAssertNil(accessory.sharedSecret)
        XCTAssertNil(accessory.verifiedControllerID)
    }

    /// 验证过了之后同一个对象上又来第 1 步：上一次的结果先清掉，新的没走完之前拿不到共享密钥。
    func testANewFirstStepForgetsTheResultOfTheLastRun() throws {
        let (accessory, controller) = makeParties()
        let first = try accessory.respond(controllerPublicKey: controller.m1PublicKey)
        try accessory.verify(
            encrypted: try controller.finish(
                accessoryPublicKey: first.accessoryPublicKey, encrypted: first.encrypted))
        XCTAssertNotNil(accessory.sharedSecret)

        _ = try accessory.respond(controllerPublicKey: controller.m1PublicKey)

        XCTAssertNil(accessory.sharedSecret)
        XCTAssertNil(accessory.verifiedControllerID)
    }

    func testVerifyBeforeRespondThrows() {
        let accessory = CarPlayCrypto.generateEd25519()
        let crypto = CarPlayVerifyCrypto(
            accessoryID: Data("a".utf8), accessoryLTSK: accessory.privateKey, knownControllers: [:])
        XCTAssertThrowsError(try crypto.verify(encrypted: Data(repeating: 0, count: 32)))
    }

    func testShortCiphertextThrows() throws {
        let (accessoryCrypto, controller) = makeParties()
        var server = PairVerifyServer(crypto: accessoryCrypto)
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: controller.m1PublicKey),
        ])
        _ = server.step(m1)  // respond 后进入 expectM3
        // M3 密文过短（<16 字节 tag）→ 认证失败。
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: Data([1, 2, 3])),
        ])
        let m4 = server.step(m3)
        XCTAssertEqual(tlvError(m4), PairingTLV.PairError.authentication)
    }

    func testControllerRejectsShortM2() {
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let ctrl = CarPlayVerifyController(
            controllerID: Data("c".utf8), controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey)
        XCTAssertThrowsError(
            try ctrl.finish(accessoryPublicKey: Data(repeating: 1, count: 32), encrypted: Data([1, 2])))
    }

    func testTamperedM3Rejected() throws {
        let (accessoryCrypto, controller) = makeParties()
        var server = PairVerifyServer(crypto: accessoryCrypto)
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: controller.m1PublicKey),
        ])
        let m2 = server.step(m1)
        let m2Items = try TLV8.decode(m2)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))
        var m3Enc = try controller.finish(accessoryPublicKey: aPub, encrypted: m2Enc)
        m3Enc[0] ^= 0xFF  // 篡改密文 → AEAD 认证失败。
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m3Enc),
        ])
        XCTAssertEqual(tlvError(server.step(m3)), PairingTLV.PairError.authentication)
    }

    func testControllerRejectsForgedAccessory() throws {
        // 控制端以为的配件公钥和真实签名方不一致 → finish 抛错。
        let realAccessory = CarPlayCrypto.generateEd25519()
        let fakeAccessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let crypto = CarPlayVerifyCrypto(
            accessoryID: Data("acc".utf8), accessoryLTSK: realAccessory.privateKey,
            knownControllers: [Data("ctrl".utf8): controller.publicKey])
        // 控制端拿到的是「假」配件公钥。
        let ctrl = CarPlayVerifyController(
            controllerID: Data("ctrl".utf8), controllerLTSK: controller.privateKey,
            accessoryLTPK: fakeAccessory.publicKey)
        var server = PairVerifyServer(crypto: crypto)
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: ctrl.m1PublicKey),
        ])
        let m2 = server.step(m1)
        let m2Items = try TLV8.decode(m2)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))
        XCTAssertThrowsError(try ctrl.finish(accessoryPublicKey: aPub, encrypted: m2Enc))
    }
}
