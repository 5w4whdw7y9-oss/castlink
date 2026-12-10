import CastLinkCore
import Foundation
import TLV8
import XCTest

@testable import CarPlayPairing

/// 配对的第 1 步什么时候来都从头开始。
///
/// 出错时接收端回错误码、连接留着；手机要是就在这条连接上重来，旧的状态机一律回错误，这条连接上再也配不成、
/// 验不过。这里钉的是：半路、失败之后、走完之后，第 1 步都收；从头开始以后前面走到哪一步不算数。
final class PairingRestartTests: XCTestCase {

    /// 记下每个加密操作被叫了几次；可以让指定的第几次失败。只在单个用例里按顺序用。
    private final class SetupScript: PairSetupCrypto, @unchecked Sendable {
        var begins = 0
        var verifies = 0
        var exchanges = 0
        var failingBegins: Set<Int> = []
        var failingVerifies: Set<Int> = []

        func begin() throws -> (salt: Data, serverPublicKey: Data) {
            begins += 1
            if failingBegins.contains(begins) { throw ProtocolError.negotiationFailed("begin") }
            // 每次给不一样的盐：看得出回包是这一次的。
            return (salt: Data([UInt8(begins)]), serverPublicKey: Data([0xB0, UInt8(begins)]))
        }
        func verifyClient(publicKey: Data, proof: Data) throws -> Data {
            verifies += 1
            if failingVerifies.contains(verifies) { throw ProtocolError.authenticationFailed("proof") }
            return Data([0x44])
        }
        func exchange(encrypted: Data) throws -> Data {
            exchanges += 1
            return Data([0x66])
        }
    }

    private final class VerifyScript: PairVerifyCrypto, @unchecked Sendable {
        var controllerKeys: [Data] = []
        var verifies = 0
        var failingResponds: Set<Int> = []
        var failingVerifies: Set<Int> = []

        func respond(controllerPublicKey: Data) throws -> (accessoryPublicKey: Data, encrypted: Data) {
            controllerKeys.append(controllerPublicKey)
            if failingResponds.contains(controllerKeys.count) {
                throw ProtocolError.authenticationFailed("respond")
            }
            return (accessoryPublicKey: Data([0xA0, UInt8(controllerKeys.count)]), encrypted: Data([0xE1]))
        }
        func verify(encrypted: Data) throws {
            verifies += 1
            if failingVerifies.contains(verifies) { throw ProtocolError.authenticationFailed("verify") }
        }
    }

    private func tlv(state: UInt8, _ extra: [(UInt8, Data)] = []) -> Data {
        var items = [TLV8.Item(type: PairingTLV.Kind.state, value: Data([state]))]
        for (type, value) in extra { items.append(TLV8.Item(type: type, value: value)) }
        return TLV8.encode(items)
    }
    private func value(_ kind: UInt8, in data: Data) -> Data? {
        TLV8.firstValue(kind, in: (try? TLV8.decode(data)) ?? [])
    }
    private func state(_ data: Data) -> UInt8? { value(PairingTLV.Kind.state, in: data)?.first }
    private func error(_ data: Data) -> UInt8? { value(PairingTLV.Kind.error, in: data)?.first }

    private var setupM1: Data { tlv(state: PairingTLV.State.m1) }
    private var setupM3: Data {
        tlv(
            state: PairingTLV.State.m3,
            [(PairingTLV.Kind.publicKey, Data([1])), (PairingTLV.Kind.proof, Data([2]))])
    }
    private var setupM5: Data {
        tlv(state: PairingTLV.State.m5, [(PairingTLV.Kind.encryptedData, Data([3]))])
    }
    private func verifyM1(key: UInt8 = 9) -> Data {
        tlv(state: PairingTLV.State.m1, [(PairingTLV.Kind.publicKey, Data([key]))])
    }
    private var verifyM3: Data {
        tlv(state: PairingTLV.State.m3, [(PairingTLV.Kind.encryptedData, Data([8]))])
    }

    // MARK: - pair-setup

    func testSetupAFirstStepHalfWayThroughStartsOver() {
        let script = SetupScript()
        var server = PairSetupServer(crypto: script)
        XCTAssertEqual(state(server.step(setupM1)), PairingTLV.State.m2)
        XCTAssertEqual(state(server.step(setupM3)), PairingTLV.State.m4)
        XCTAssertEqual(server.stage, .expectM5)

        let again = server.step(setupM1)
        XCTAssertEqual(state(again), PairingTLV.State.m2)
        XCTAssertNil(error(again))
        XCTAssertEqual(value(PairingTLV.Kind.salt, in: again), Data([2]), "回的是新的一次的盐")
        XCTAssertEqual(script.begins, 2)
        XCTAssertEqual(server.stage, .expectM3)

        XCTAssertEqual(state(server.step(setupM3)), PairingTLV.State.m4)
        let m6 = server.step(setupM5)
        XCTAssertEqual(state(m6), PairingTLV.State.m6)
        XCTAssertNil(error(m6))
        XCTAssertEqual(server.stage, .completed)
    }

    func testSetupStartingOverForgetsHowFarTheEarlierRunGot() {
        let script = SetupScript()
        var server = PairSetupServer(crypto: script)
        _ = server.step(setupM1)
        _ = server.step(setupM3)
        XCTAssertEqual(server.stage, .expectM5)
        _ = server.step(setupM1)

        // 前一次已经过了第 3 步，但从头开始以后第 5 步不能直接来。
        let skipped = server.step(setupM5)
        XCTAssertEqual(error(skipped), PairingTLV.PairError.unknown)
        XCTAssertEqual(script.exchanges, 0, "没有走到交换")
        XCTAssertEqual(server.stage, .failed)
    }

    func testSetupAFirstStepAfterAFailureStartsOver() {
        let script = SetupScript()
        script.failingVerifies = [1]
        var server = PairSetupServer(crypto: script)
        _ = server.step(setupM1)
        let refused = server.step(setupM3)
        XCTAssertEqual(error(refused), PairingTLV.PairError.authentication)
        XCTAssertEqual(server.stage, .failed)

        XCTAssertEqual(state(server.step(setupM1)), PairingTLV.State.m2)
        XCTAssertEqual(server.stage, .expectM3)
        let m4 = server.step(setupM3)
        XCTAssertEqual(state(m4), PairingTLV.State.m4)
        XCTAssertNil(error(m4))
        XCTAssertEqual(state(server.step(setupM5)), PairingTLV.State.m6)
        XCTAssertEqual(server.stage, .completed)
    }

    func testSetupAFirstStepAfterCompletionStartsOver() {
        let script = SetupScript()
        var server = PairSetupServer(crypto: script)
        _ = server.step(setupM1)
        _ = server.step(setupM3)
        _ = server.step(setupM5)
        XCTAssertEqual(server.stage, .completed)

        let again = server.step(setupM1)
        XCTAssertEqual(state(again), PairingTLV.State.m2)
        XCTAssertNil(error(again))
        XCTAssertEqual(server.stage, .expectM3)
        _ = server.step(setupM3)
        _ = server.step(setupM5)
        XCTAssertEqual(server.stage, .completed)
        XCTAssertEqual(script.exchanges, 2, "配了两次")
    }

    func testSetupWhenStartingOverFailsTheErrorAnswersTheFirstStep() {
        let script = SetupScript()
        script.failingBegins = [2]
        var server = PairSetupServer(crypto: script)
        _ = server.step(setupM1)
        _ = server.step(setupM3)
        XCTAssertEqual(server.stage, .expectM5)

        // 重来的第 1 步起不来：错误回的是第 2 步（对第 1 步的应答），不是按前一次的进度回第 6 步。
        let refused = server.step(setupM1)
        XCTAssertEqual(state(refused), PairingTLV.State.m2)
        XCTAssertEqual(error(refused), PairingTLV.PairError.unavailable)
        XCTAssertEqual(server.stage, .failed)
    }

    func testSetupLaterStepsStillHaveToComeInOrderAfterAFailure() {
        let script = SetupScript()
        var server = PairSetupServer(crypto: script)
        _ = server.step(setupM3)  // 没有第 1 步就来第 3 步
        XCTAssertEqual(server.stage, .failed)
        // 失败之后只有第 1 步能重新开始；第 3、5 步照旧回错误。
        XCTAssertEqual(error(server.step(setupM3)), PairingTLV.PairError.unknown)
        XCTAssertEqual(error(server.step(setupM5)), PairingTLV.PairError.unknown)
        XCTAssertEqual(script.begins, 0)
        XCTAssertEqual(script.verifies, 0)
        XCTAssertEqual(server.stage, .failed)
    }

    // MARK: - pair-verify

    func testVerifyAFirstStepHalfWayThroughStartsOver() {
        let script = VerifyScript()
        var server = PairVerifyServer(crypto: script)
        XCTAssertEqual(state(server.step(verifyM1(key: 1))), PairingTLV.State.m2)
        XCTAssertEqual(server.stage, .expectM3)

        let again = server.step(verifyM1(key: 2))
        XCTAssertEqual(state(again), PairingTLV.State.m2)
        XCTAssertNil(error(again))
        XCTAssertEqual(value(PairingTLV.Kind.publicKey, in: again), Data([0xA0, 2]), "回的是新的一次的公钥")
        XCTAssertEqual(script.controllerKeys, [Data([1]), Data([2])], "第二次用的是手机新给的公钥")
        XCTAssertEqual(server.stage, .expectM3)

        let m4 = server.step(verifyM3)
        XCTAssertEqual(state(m4), PairingTLV.State.m4)
        XCTAssertNil(error(m4))
        XCTAssertEqual(server.stage, .completed)
    }

    func testVerifyAFirstStepAfterAFailedVerificationStartsOver() {
        let script = VerifyScript()
        script.failingVerifies = [1]
        var server = PairVerifyServer(crypto: script)
        _ = server.step(verifyM1())
        let refused = server.step(verifyM3)
        XCTAssertEqual(state(refused), PairingTLV.State.m4)
        XCTAssertEqual(error(refused), PairingTLV.PairError.authentication)
        XCTAssertEqual(server.stage, .failed)

        let m2 = server.step(verifyM1())
        XCTAssertEqual(state(m2), PairingTLV.State.m2)
        XCTAssertNil(error(m2))
        let m4 = server.step(verifyM3)
        XCTAssertEqual(state(m4), PairingTLV.State.m4)
        XCTAssertNil(error(m4))
        XCTAssertEqual(server.stage, .completed)
    }

    func testVerifyAFirstStepAfterCompletionStartsOver() {
        let script = VerifyScript()
        var server = PairVerifyServer(crypto: script)
        _ = server.step(verifyM1())
        _ = server.step(verifyM3)
        XCTAssertEqual(server.stage, .completed)

        XCTAssertEqual(state(server.step(verifyM1())), PairingTLV.State.m2)
        XCTAssertEqual(server.stage, .expectM3, "从头开始以后不再算已经通过")
    }

    func testVerifyWhenStartingOverFailsTheErrorAnswersTheFirstStep() {
        let script = VerifyScript()
        script.failingResponds = [2]
        var server = PairVerifyServer(crypto: script)
        _ = server.step(verifyM1())
        XCTAssertEqual(server.stage, .expectM3)

        let refused = server.step(verifyM1())
        XCTAssertEqual(state(refused), PairingTLV.State.m2, "回的是对第 1 步的应答，不是第 4 步")
        XCTAssertEqual(error(refused), PairingTLV.PairError.authentication)
        XCTAssertEqual(server.stage, .failed)
    }

    func testVerifyTheThirdStepStillNeedsAFirstStepBeforeIt() {
        let script = VerifyScript()
        var server = PairVerifyServer(crypto: script)
        XCTAssertEqual(error(server.step(verifyM3)), PairingTLV.PairError.unknown)
        XCTAssertEqual(server.stage, .failed)
        XCTAssertEqual(error(server.step(verifyM3)), PairingTLV.PairError.unknown)
        XCTAssertEqual(script.verifies, 0, "没有第 1 步，校验没有被叫到")

        // 通过之后再来一个第 3 步也不行。
        _ = server.step(verifyM1())
        _ = server.step(verifyM3)
        XCTAssertEqual(server.stage, .completed)
        XCTAssertEqual(error(server.step(verifyM3)), PairingTLV.PairError.unknown)
        XCTAssertEqual(script.verifies, 1)
    }
}
