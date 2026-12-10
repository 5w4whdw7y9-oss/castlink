import CastLinkCore
import Foundation
import TLV8
import XCTest

@testable import CarPlayPairing

private struct MockVerifyCrypto: PairVerifyCrypto {
    var failRespond = false
    var failVerify = false

    func respond(controllerPublicKey: Data) throws -> (accessoryPublicKey: Data, encrypted: Data) {
        if failRespond { throw ProtocolError.authenticationFailed("respond") }
        return (accessoryPublicKey: Data([0xA1, 0xA2]), encrypted: Data([0xE1, 0xE2]))
    }
    func verify(encrypted: Data) throws {
        if failVerify { throw ProtocolError.authenticationFailed("verify") }
    }
}

final class PairVerifyServerTests: XCTestCase {

    private func tlv(state: UInt8, extra: [(UInt8, Data)] = []) -> Data {
        var items = [TLV8.Item(type: PairingTLV.Kind.state, value: Data([state]))]
        for (t, v) in extra { items.append(TLV8.Item(type: t, value: v)) }
        return TLV8.encode(items)
    }
    private func items(_ d: Data) -> [TLV8.Item] { (try? TLV8.decode(d)) ?? [] }
    private func state(_ d: Data) -> UInt8? {
        TLV8.firstValue(PairingTLV.Kind.state, in: items(d))?.first
    }
    private func error(_ d: Data) -> UInt8? {
        TLV8.firstValue(PairingTLV.Kind.error, in: items(d))?.first
    }

    func testHappyPath() {
        var server = PairVerifyServer(crypto: MockVerifyCrypto())
        let m2 = server.step(
            tlv(state: PairingTLV.State.m1, extra: [(PairingTLV.Kind.publicKey, Data([0x01]))]))
        XCTAssertEqual(state(m2), PairingTLV.State.m2)
        XCTAssertEqual(TLV8.firstValue(PairingTLV.Kind.publicKey, in: items(m2)), Data([0xA1, 0xA2]))
        XCTAssertEqual(
            TLV8.firstValue(PairingTLV.Kind.encryptedData, in: items(m2)), Data([0xE1, 0xE2]))
        XCTAssertEqual(server.stage, .expectM3)

        let m4 = server.step(
            tlv(state: PairingTLV.State.m3, extra: [(PairingTLV.Kind.encryptedData, Data([0x09]))]))
        XCTAssertEqual(state(m4), PairingTLV.State.m4)
        XCTAssertNil(error(m4))
        XCTAssertEqual(server.stage, .completed)
    }

    func testOutOfOrder() {
        var server = PairVerifyServer(crypto: MockVerifyCrypto())
        let out = server.step(tlv(state: PairingTLV.State.m3))
        XCTAssertEqual(error(out), PairingTLV.PairError.unknown)
        XCTAssertEqual(server.stage, .failed)
    }

    func testMalformed() {
        var server = PairVerifyServer(crypto: MockVerifyCrypto())
        XCTAssertEqual(error(server.step(Data([0xFF, 0xFF]))), PairingTLV.PairError.unknown)
    }

    func testM1MissingKey() {
        var server = PairVerifyServer(crypto: MockVerifyCrypto())
        XCTAssertEqual(error(server.step(tlv(state: PairingTLV.State.m1))), PairingTLV.PairError.unknown)
    }

    func testRespondFailure() {
        var server = PairVerifyServer(crypto: MockVerifyCrypto(failRespond: true))
        let out = server.step(
            tlv(state: PairingTLV.State.m1, extra: [(PairingTLV.Kind.publicKey, Data([1]))]))
        XCTAssertEqual(state(out), PairingTLV.State.m2)
        XCTAssertEqual(error(out), PairingTLV.PairError.authentication)
    }

    func testVerifyFailure() {
        var server = PairVerifyServer(crypto: MockVerifyCrypto(failVerify: true))
        _ = server.step(tlv(state: PairingTLV.State.m1, extra: [(PairingTLV.Kind.publicKey, Data([1]))]))
        let out = server.step(
            tlv(state: PairingTLV.State.m3, extra: [(PairingTLV.Kind.encryptedData, Data([9]))]))
        XCTAssertEqual(state(out), PairingTLV.State.m4)
        XCTAssertEqual(error(out), PairingTLV.PairError.authentication)
        XCTAssertEqual(server.stage, .failed)
    }

    func testM3MissingEncrypted() {
        var server = PairVerifyServer(crypto: MockVerifyCrypto())
        _ = server.step(tlv(state: PairingTLV.State.m1, extra: [(PairingTLV.Kind.publicKey, Data([1]))]))
        XCTAssertEqual(
            error(server.step(tlv(state: PairingTLV.State.m3))), PairingTLV.PairError.unknown)
    }

    /// 完整配对场景：pair-setup（M1–M6）走完建立长期密钥，随后 pair-verify（M1–M4）建立会话。
    /// 用 mock crypto 串起两个状态机，验证它们组成一次完整握手。
    func testFullPairingHandshakeScenario() {
        // 阶段一：pair-setup。
        var setup = PairSetupServer(crypto: SetupMock())
        XCTAssertEqual(state(setup.step(tlv(state: PairingTLV.State.m1))), PairingTLV.State.m2)
        XCTAssertEqual(
            state(
                setup.step(
                    tlv(
                        state: PairingTLV.State.m3,
                        extra: [
                            (PairingTLV.Kind.publicKey, Data([1])), (PairingTLV.Kind.proof, Data([2])),
                        ]))), PairingTLV.State.m4)
        XCTAssertEqual(
            state(
                setup.step(
                    tlv(state: PairingTLV.State.m5, extra: [(PairingTLV.Kind.encryptedData, Data([3]))]))),
            PairingTLV.State.m6)
        XCTAssertEqual(setup.stage, .completed)

        // 阶段二：pair-verify（配对完成后的会话建立）。
        var verify = PairVerifyServer(crypto: MockVerifyCrypto())
        XCTAssertEqual(
            state(
                verify.step(tlv(state: PairingTLV.State.m1, extra: [(PairingTLV.Kind.publicKey, Data([9]))]))),
            PairingTLV.State.m2)
        XCTAssertEqual(
            state(
                verify.step(
                    tlv(state: PairingTLV.State.m3, extra: [(PairingTLV.Kind.encryptedData, Data([8]))]))),
            PairingTLV.State.m4)
        XCTAssertEqual(verify.stage, .completed)
    }
}

/// pair-setup 用的最小 mock（与 PairSetupServerTests 中独立，避免跨文件耦合）。
private struct SetupMock: PairSetupCrypto {
    func begin() throws -> (salt: Data, serverPublicKey: Data) { (Data([1]), Data([2])) }
    func verifyClient(publicKey: Data, proof: Data) throws -> Data { Data([3]) }
    func exchange(encrypted: Data) throws -> Data { Data([4]) }
}
