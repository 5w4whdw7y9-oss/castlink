import CastLinkCore
import Foundation
import TLV8
import XCTest

@testable import CarPlayPairing

/// 确定性 mock crypto：返回固定字节，可切换为失败以测错误路径。
private struct MockCrypto: PairSetupCrypto {
    var failBegin = false
    var failVerify = false
    var failExchange = false

    func begin() throws -> (salt: Data, serverPublicKey: Data) {
        if failBegin { throw ProtocolError.negotiationFailed("begin") }
        return (salt: Data([0xAA, 0xBB]), serverPublicKey: Data([0x01, 0x02, 0x03]))
    }
    func verifyClient(publicKey: Data, proof: Data) throws -> Data {
        if failVerify { throw ProtocolError.authenticationFailed("verify") }
        return Data([0x44, 0x55])
    }
    func exchange(encrypted: Data) throws -> Data {
        if failExchange { throw ProtocolError.authenticationFailed("exchange") }
        return Data([0x66, 0x77])
    }
}

final class PairSetupServerTests: XCTestCase {

    private func tlv(state: UInt8, extra: [(UInt8, Data)] = []) -> Data {
        var items = [TLV8.Item(type: PairingTLV.Kind.state, value: Data([state]))]
        for (t, v) in extra { items.append(TLV8.Item(type: t, value: v)) }
        return TLV8.encode(items)
    }

    private func items(_ data: Data) -> [TLV8.Item] { (try? TLV8.decode(data)) ?? [] }
    private func state(_ data: Data) -> UInt8? {
        TLV8.firstValue(PairingTLV.Kind.state, in: items(data))?.first
    }
    private func error(_ data: Data) -> UInt8? {
        TLV8.firstValue(PairingTLV.Kind.error, in: items(data))?.first
    }

    func testHappyPathM1toM6() {
        var server = PairSetupServer(crypto: MockCrypto())

        let m2 = server.step(tlv(state: PairingTLV.State.m1))
        XCTAssertEqual(state(m2), PairingTLV.State.m2)
        XCTAssertEqual(server.stage, .expectM3)
        XCTAssertEqual(TLV8.firstValue(PairingTLV.Kind.salt, in: items(m2)), Data([0xAA, 0xBB]))
        XCTAssertEqual(
            TLV8.firstValue(PairingTLV.Kind.publicKey, in: items(m2)), Data([0x01, 0x02, 0x03]))

        let m4 = server.step(
            tlv(
                state: PairingTLV.State.m3,
                extra: [(PairingTLV.Kind.publicKey, Data([0x09])), (PairingTLV.Kind.proof, Data([0x08]))]))
        XCTAssertEqual(state(m4), PairingTLV.State.m4)
        XCTAssertEqual(TLV8.firstValue(PairingTLV.Kind.proof, in: items(m4)), Data([0x44, 0x55]))
        XCTAssertEqual(server.stage, .expectM5)

        let m6 = server.step(
            tlv(state: PairingTLV.State.m5, extra: [(PairingTLV.Kind.encryptedData, Data([0xEE]))]))
        XCTAssertEqual(state(m6), PairingTLV.State.m6)
        XCTAssertEqual(
            TLV8.firstValue(PairingTLV.Kind.encryptedData, in: items(m6)), Data([0x66, 0x77]))
        XCTAssertEqual(server.stage, .completed)
    }

    func testOutOfOrderRejected() {
        var server = PairSetupServer(crypto: MockCrypto())
        // 在期望 M1 时送 M3 → 错误 TLV，转失败态。
        let out = server.step(tlv(state: PairingTLV.State.m3))
        XCTAssertEqual(state(out), PairingTLV.State.m2)
        XCTAssertEqual(error(out), PairingTLV.PairError.unknown)
        XCTAssertEqual(server.stage, .failed)
    }

    func testMalformedInput() {
        var server = PairSetupServer(crypto: MockCrypto())
        let out = server.step(Data([0xFF, 0xFF, 0xFF]))  // 非法 TLV
        XCTAssertEqual(error(out), PairingTLV.PairError.unknown)
        XCTAssertEqual(server.stage, .failed)
    }

    func testBeginFailure() {
        var server = PairSetupServer(crypto: MockCrypto(failBegin: true))
        let out = server.step(tlv(state: PairingTLV.State.m1))
        XCTAssertEqual(state(out), PairingTLV.State.m2)
        XCTAssertEqual(error(out), PairingTLV.PairError.unavailable)
    }

    func testVerifyFailureAtM3() {
        var server = PairSetupServer(crypto: MockCrypto(failVerify: true))
        _ = server.step(tlv(state: PairingTLV.State.m1))
        let out = server.step(
            tlv(
                state: PairingTLV.State.m3,
                extra: [(PairingTLV.Kind.publicKey, Data([1])), (PairingTLV.Kind.proof, Data([2]))]))
        XCTAssertEqual(state(out), PairingTLV.State.m4)
        XCTAssertEqual(error(out), PairingTLV.PairError.authentication)
        XCTAssertEqual(server.stage, .failed)
    }

    func testM3MissingFields() {
        var server = PairSetupServer(crypto: MockCrypto())
        _ = server.step(tlv(state: PairingTLV.State.m1))
        let out = server.step(tlv(state: PairingTLV.State.m3))  // 缺 publicKey/proof
        XCTAssertEqual(error(out), PairingTLV.PairError.unknown)
    }

    func testExchangeFailureAtM5() {
        var server = PairSetupServer(crypto: MockCrypto(failExchange: true))
        _ = server.step(tlv(state: PairingTLV.State.m1))
        _ = server.step(
            tlv(
                state: PairingTLV.State.m3,
                extra: [(PairingTLV.Kind.publicKey, Data([1])), (PairingTLV.Kind.proof, Data([2]))]))
        let out = server.step(
            tlv(state: PairingTLV.State.m5, extra: [(PairingTLV.Kind.encryptedData, Data([9]))]))
        XCTAssertEqual(state(out), PairingTLV.State.m6)
        XCTAssertEqual(error(out), PairingTLV.PairError.authentication)
    }

    func testM5MissingEncryptedData() {
        var server = PairSetupServer(crypto: MockCrypto())
        _ = server.step(tlv(state: PairingTLV.State.m1))
        _ = server.step(
            tlv(
                state: PairingTLV.State.m3,
                extra: [(PairingTLV.Kind.publicKey, Data([1])), (PairingTLV.Kind.proof, Data([2]))]))
        let out = server.step(tlv(state: PairingTLV.State.m5))  // 缺 encryptedData
        XCTAssertEqual(error(out), PairingTLV.PairError.unknown)
    }
}
