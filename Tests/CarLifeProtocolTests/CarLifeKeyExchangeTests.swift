import BigInteger
import CastLinkCore
import Foundation
import XCTest

@testable import CarLifeProtocol

/// RSA-PKCS#1 密钥交换：对 openssl 生成的 1024 位密钥做解析/加密/用私钥解密对账。
final class CarLifeKeyExchangeTests: XCTestCase {
    // openssl genrsa 1024（仅测试用途）。
    private let spkiBase64 =
        "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDMOMCNCvrdxpwayTSikDZU8mZ36pVpeoPW9FqKxd6FaTst"
        + "xssRU/exWfXY+EpqX5GenHpFbwhsYMEoYPEMopJxymveUa1uOGd3CkRS5PniWTrwIKApPaakuqQe39QIhEXJ"
        + "spQ95RhLVYwJczcArFA12tnGuMHMEHgYfrdrw3pTYQIDAQAB"
    private let modulusHex =
        "cc38c08d0afaddc69c1ac934a2903654f26677ea95697a83d6f45a8ac5de85693b2dc6cb1153f7b159f5"
        + "d8f84a6a5f919e9c7a456f086c60c12860f10ca29271ca6bde51ad6e3867770a4452e4f9e2593af020a0"
        + "293da6a4baa41edfd4088445c9b2943de5184b558c09733700ac5035dad9c6b8c1cc1078187eb76bc37a"
        + "5361"
    private let privateExponentHex =
        "24faa5cb2450d6b5aef09ebc5c2f56d73ce9570f702ca0559d27b3f96ae8e7296de0d51d522eed2bfd09"
        + "2a579349fdb225915a06969b64dc843d66885f6c54add8d8956165ae38097386ade6517634af91440581"
        + "226ba0416c36d82abb3e5d2fe2af69be5932354817e72b6acfbf11f2ea76d60c23c39487b61ce6088793"
        + "c841"

    private func fixedRandom(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(($0 % 254) + 1) })
    }

    func testParseSPKI() throws {
        let key = try CarLifeKeyExchange.parsePublicKey(der: Data(base64Encoded: spkiBase64)!)
        XCTAssertEqual(key.byteCount, 128)
        XCTAssertEqual(key.modulus, BigUInt(hex: modulusHex))
        XCTAssertEqual(key.exponent, BigUInt(65537))
    }

    func testEncryptDecryptWithPrivateKey() throws {
        let key = try CarLifeKeyExchange.parsePublicKey(der: Data(base64Encoded: spkiBase64)!)
        let message = Data((0..<16).map { UInt8($0 + 1) })
        let cipher = try CarLifeKeyExchange.encryptPKCS1(
            message, key: key, random: fixedRandom)
        XCTAssertEqual(cipher.count, 128)
        // 用私钥 d 解密还原 EM，检查 PKCS#1 v1.5 结构与明文。
        let d = try XCTUnwrap(BigUInt(hex: privateExponentHex))
        let em = BigUInt(bigEndian: cipher).modPow(d, key.modulus).bytes(minCount: 128)
        XCTAssertEqual(em[em.startIndex], 0x00)
        XCTAssertEqual(em[em.startIndex + 1], 0x02)
        let separator = try XCTUnwrap(
            em.dropFirst(2).firstIndex(of: 0x00), "应有 00 分隔符")
        XCTAssertGreaterThanOrEqual(separator - (em.startIndex + 2), 8, "PS ≥ 8 字节")
        XCTAssertEqual(Data(em[(separator + 1)...]), message)
    }

    func testNegotiateRoundTrip() throws {
        let result = try CarLifeKeyExchange.negotiate(
            publicKeyBase64: spkiBase64, random: fixedRandom)
        XCTAssertEqual(result.aesKey.count, 16)
        let cipher = try XCTUnwrap(Data(base64Encoded: result.encryptedBase64))
        let key = try CarLifeKeyExchange.parsePublicKey(der: Data(base64Encoded: spkiBase64)!)
        let d = try XCTUnwrap(BigUInt(hex: privateExponentHex))
        let em = BigUInt(bigEndian: cipher).modPow(d, key.modulus).bytes(minCount: 128)
        XCTAssertEqual(Data(em.suffix(16)), result.aesKey, "车机侧应能解出同一把 AES 密钥")
    }

    func testRejectsBadInput() {
        XCTAssertThrowsError(
            try CarLifeKeyExchange.negotiate(publicKeyBase64: "!!!", random: fixedRandom))
        XCTAssertThrowsError(try CarLifeKeyExchange.parsePublicKey(der: Data([0x30, 0x02, 1, 2])))
        // 明文太长（1024 位密钥最多 128-11=117 字节）。
        let key = try! CarLifeKeyExchange.parsePublicKey(der: Data(base64Encoded: spkiBase64)!)
        XCTAssertThrowsError(
            try CarLifeKeyExchange.encryptPKCS1(
                Data(count: 118), key: key, random: fixedRandom))
    }

    func testParseFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<1500 {
            let n = Int.random(in: 0...96, using: &rng)
            _ = try? CarLifeKeyExchange.parsePublicKey(
                der: Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) }))
        }
    }
}
