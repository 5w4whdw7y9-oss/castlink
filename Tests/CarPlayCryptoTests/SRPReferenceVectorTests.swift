import BigInteger
import Foundation
import XCTest

@testable import CarPlayCrypto

/// pair-setup 的 SRP 各量，和照参考实现的写法独立算出来的值逐个比。
///
/// 期望值不是用我们的实现生成的：是照参考的公式用另一份独立的实现算的
/// （`Tools/reference-vectors/srp_vectors.py`）。四组的盐相同，私钥不同，挑的是四种情形：两个公钥和共享值都不以零字节开头；
/// 客户端公钥 A 以零字节开头；服务端公钥 B 以零字节开头；共享值 S 以零字节开头。后三种各约 256 次才撞到
/// 一次，靠随机数的往返用例几乎测不到，而「定长」和「去掉前导零」两种写法正是在这里算得不一样。
final class SRPReferenceVectorTests: XCTestCase {
    private struct Vector {
        let name: String
        let clientPrivate: String
        let serverPrivate: String
        /// A、B、S 写成 384 字节时的第一个字节。
        let firstBytes: (a: UInt8, b: UInt8)
        let sessionKey: String
        let clientProof: String
        let serverProof: String
    }

    private let salt = Data((0x10..<0x20).map { UInt8($0) })

    private let vectors = [
        Vector(
            name: "都不以零开头",
            clientPrivate: "5609d14c60105181506d05b5b68348d5a05b04ddc196c25f8d8d98265526720a",
            serverPrivate: "4edc22ee3cd151992b842648473659a8f56f7030ba4f4ce7d9017047d6010a0a",
            firstBytes: (0xC9, 0x05),
            sessionKey: "f409b66f6832e7bfb77eb5b80c2e1e42e5815236b3d539afdfa469cb2eb59219"
                + "275fa2ae975adcbcf540b7ef0e1142a9af35af960bf28baf80ca08ab508e123e",
            clientProof: "1a74d9a9d2035c82f388a976f394fd25f6e6a65411f1f852a0ddce58c68bff3a"
                + "6817d7d46346fb62be677b4aa4d6b3463b1cde70e27eed3b33e5b2d0545d2fb8",
            serverProof: "09f6e04e1c1daed83a8de472815ab26ab66d57c4c6744b781fcc35cd46e39f26"
                + "fbf10fa0510946c9272ff35d0007bba609a202b48b3f207d1b9ddebd3eeaf7a8"),
        Vector(
            name: "A 以零字节开头",
            clientPrivate: "5609d14c60105181506d05b5b68348d5a05b04ddc196c25f8d8d98265526726f",
            serverPrivate: "4edc22ee3cd151992b842648473659a8f56f7030ba4f4ce7d9017047d6010a0a",
            firstBytes: (0x00, 0x05),
            sessionKey: "a222ebd5ba554ab458a64bf18233b341e79fd906db7c0910bfe23bddcae835ec"
                + "2bc300f651b8ea5edf297c1d32b21ce08180b9ddb57ccacf768c722859745448",
            clientProof: "3ed596ef90ab4269c9869beea7b78cf4f6fd27638c158179909c98b3445acd5e"
                + "32c29e404a62294b2cf1d1092b91b2c3817d02e258fcacd354eee020798c9b20",
            serverProof: "5445f6f77cf1247103620b73ccc71679369d501ca79bc57558123e40b5d0b056"
                + "b32c33b1ad4252c08c161401f8de7256a163e89855669c58b14f8c79d37d9b1d"),
        Vector(
            name: "B 以零字节开头",
            clientPrivate: "5609d14c60105181506d05b5b68348d5a05b04ddc196c25f8d8d98265526720a",
            serverPrivate: "4edc22ee3cd151992b842648473659a8f56f7030ba4f4ce7d9017047d6010a22",
            firstBytes: (0xC9, 0x00),
            sessionKey: "c04d9194a847ad10eb15fffa8bd2190bb2a90bbb150a941bbd63ebe8e0c5ab11"
                + "5ee7508050e2afd15f6af28a5c07df0b0b3f1c92a3f3cbfafedf5c16821a0de3",
            clientProof: "b446e5bce894836d0fa02c503036c83137e43988b11f522b6ebdb58823c1c5fe"
                + "1d6748a353a340f14586f52e20101788648bb25bb4b87effe520994479a534c7",
            serverProof: "71ddf77e97e2077edd10987b1a00fc4255b732b5273cb2454390c3943805952b"
                + "da5ea7e62be64286cd6da5b7eabb8f63ac8e3ad5fb0534520cbe54ca194fbcce"),
        Vector(
            name: "S 以零字节开头",
            clientPrivate: "5609d14c60105181506d05b5b68348d5a05b04ddc196c25f8d8d98265526769c",
            serverPrivate: "4edc22ee3cd151992b842648473659a8f56f7030ba4f4ce7d9017047d6010a0a",
            firstBytes: (0xF2, 0x05),
            sessionKey: "6d5f758f08e74ffca9db51853c5ab8c25278e74084aa626988f68ea9014d9e69"
                + "301fde8d41d8c1bd88c06edb77e35fd78a961b25b8e77b254a07bc376ada7e26",
            clientProof: "7b10e83587fcd7d4ec334b313dc67ef962eac0a70f50c8d6c9d62be74a373935"
                + "8de139442a8465b920288eba9712b700eb77cd7efe84c920f87bb725b7acc68b",
            serverProof: "83c892b4210d00bed3ec856123b46986f90d749fe107747f841dbbc15fd93317"
                + "c490bac0f787e06c6ada82f98e3917545cbb99eb5e476db3f89fbba0d88696f5"),
    ]

    func testBothSidesComputeTheReferenceValuesIncludingLeadingZeroKeys() throws {
        let server = SRP6aServer()
        let client = SRP6aClient()
        for vector in vectors {
            let a = try XCTUnwrap(BigUInt(hex: vector.clientPrivate))
            let b = try XCTUnwrap(BigUInt(hex: vector.serverPrivate))
            let verifier = server.verifier(pin: "3939", salt: salt)
            let serverPublic = server.serverPublic(verifier: verifier, serverPrivate: b)
            XCTAssertEqual(serverPublic.bytes(minCount: 384).first, vector.firstBytes.b, vector.name)

            // 手机这一侧（仿真里的虚拟手机用的就是它）。
            let phone = client.compute(pin: "3939", salt: salt, serverPublic: serverPublic, clientPrivate: a)
            XCTAssertEqual(phone.clientPublic.count, 384, vector.name)
            XCTAssertEqual(phone.clientPublic.first, vector.firstBytes.a, vector.name)
            XCTAssertEqual(hex(phone.sessionKey), vector.sessionKey, "\(vector.name)：手机算的会话密钥")
            XCTAssertEqual(hex(phone.clientProof), vector.clientProof, "\(vector.name)：手机算的证明")

            // 配件这一侧（真机上跑的就是它）：公钥照线上的 384 字节收进来。
            let clientPublic = BigUInt(bigEndian: phone.clientPublic)
            XCTAssertTrue(server.accepts(clientPublic: clientPublic, serverPublic: serverPublic), vector.name)
            let session = server.session(
                clientPublic: clientPublic, serverPrivate: b, verifier: verifier, salt: salt,
                serverPublic: serverPublic)
            XCTAssertEqual(hex(session.sessionKey), vector.sessionKey, "\(vector.name)：配件算的会话密钥")
            XCTAssertEqual(hex(session.expectedClientProof), vector.clientProof, "\(vector.name)：配件等的证明")
            XCTAssertEqual(hex(session.serverProof), vector.serverProof, "\(vector.name)：配件回的证明")
        }
    }

    func testClientPublicKeysOutsideTheGroupAreNotAccepted() throws {
        let server = SRP6aServer()
        let modulus = try XCTUnwrap(BigUInt(hex: SRP6aClient.primeHex))
        let serverPublic = server.serverPublic(
            verifier: server.verifier(pin: "3939", salt: salt), serverPrivate: BigUInt(7))
        let one = BigUInt(1)
        XCTAssertFalse(server.accepts(clientPublic: BigUInt(), serverPublic: serverPublic), "0")
        XCTAssertFalse(server.accepts(clientPublic: modulus, serverPublic: serverPublic), "N")
        XCTAssertFalse(server.accepts(clientPublic: modulus + one, serverPublic: serverPublic), "N + 1")
        XCTAssertFalse(server.accepts(clientPublic: modulus + modulus, serverPublic: serverPublic), "2N")
        XCTAssertTrue(server.accepts(clientPublic: one, serverPublic: serverPublic), "1")
        XCTAssertTrue(server.accepts(clientPublic: modulus - one, serverPublic: serverPublic), "N − 1")
    }

    /// 公钥是 N 的倍数时共享值恒为 0，和口令、和服务端的私钥都没关系：不知道口令的人照样算得出证明。
    /// 这样的公钥要在比证明之前就拒掉。
    func testAProofForgedWithoutThePINIsRefused() throws {
        let modulus = try XCTUnwrap(BigUInt(hex: SRP6aClient.primeHex))
        for forgedPublic in [BigUInt(), modulus, modulus + modulus] {
            let accessory = CarPlaySetupCrypto(
                pin: "3939", accessoryID: Data("accessory".utf8), accessoryLTSK: Data(count: 32),
                accessoryLTPK: Data(count: 32))
            let opening = try accessory.begin()
            // 伪造的一方不知道口令：验证器、私钥随便填，只用线上看得到的盐和 B。
            let forged = SRP6aServer().session(
                clientPublic: forgedPublic, serverPrivate: BigUInt(1), verifier: BigUInt(1),
                salt: opening.salt, serverPublic: BigUInt(bigEndian: opening.serverPublicKey))
            XCTAssertThrowsError(
                try accessory.verifyClient(
                    publicKey: forgedPublic.bytes(minCount: 384), proof: forged.expectedClientProof))
        }
    }

    func testProofComparisonChecksEveryByteAndTheLength() {
        let proof = Data((0..<64).map { UInt8($0) })
        XCTAssertTrue(CarPlaySetupCrypto.sameBytes(proof, proof))
        for index in [0, 31, 63] {
            var other = proof
            other[index] ^= 0x80
            XCTAssertFalse(CarPlaySetupCrypto.sameBytes(proof, other), "第 \(index) 个字节不同")
        }
        XCTAssertFalse(CarPlaySetupCrypto.sameBytes(proof, proof.dropLast()))
        XCTAssertFalse(CarPlaySetupCrypto.sameBytes(proof, proof + Data([0])))
        XCTAssertFalse(CarPlaySetupCrypto.sameBytes(proof, Data()))
        XCTAssertTrue(CarPlaySetupCrypto.sameBytes(Data(), Data()))
    }

    private func hex(_ data: Data) -> String {
        data.map { byte -> String in
            let text = String(byte, radix: 16)
            return byte < 0x10 ? "0" + text : text
        }.joined()
    }
}
