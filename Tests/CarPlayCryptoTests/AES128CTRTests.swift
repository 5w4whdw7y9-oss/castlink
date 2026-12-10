import CarPlayCrypto
import CastLinkCore
import Foundation
import XCTest

/// 对照 NIST SP 800-38A F.5.1（AES-128-CTR）与 FIPS 180-4（SHA-1 / SHA-256）官方向量校验原语。
final class AES128CTRTests: XCTestCase {
    private func hex(_ text: String) -> Data {
        let clean = text.replacingOccurrences(of: " ", with: "")
        var out = Data(capacity: clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            out.append(UInt8(clean[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    /// NIST SP 800-38A Appendix F.5.1: CTR-AES128.Encrypt (4 blocks = 64 bytes).
    func testNISTSP80038AF51Vector() throws {
        let key = hex("2b7e151628aed2a6abf7158809cf4f3c")
        let iv = hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
        let plaintext = hex(
            "6bc1bee22e409f96e93d7e117393172a"
                + "ae2d8a571e03ac9c9eb76fac45af8e51"
                + "30c81c46a35ce411e5fbc1191a0a52ef"
                + "f69f2445df4f9b17ad2b417be66c3710")
        let expectedCiphertext = hex(
            "874d6191b620e3261bef6864990db6ce"
                + "9806f66b7970fdff8617187bb9fffdff"
                + "5ae4df3edbd5d35e5b4f09020db03eab"
                + "1e031dda2fbe03d1792170a0f3009cee")

        let encrypted = try CarPlayCrypto.aes128CTR(key: key, iv: iv, data: plaintext)
        XCTAssertEqual(encrypted, expectedCiphertext)

        // CTR 加解密对称。
        let decrypted = try CarPlayCrypto.aes128CTR(key: key, iv: iv, data: encrypted)
        XCTAssertEqual(decrypted, plaintext)
    }

    func testAES128CTRCounterCarryAndPartialBlock() throws {
        let key = Data(repeating: 0x11, count: 16)
        // 低位全 0xFF，验证跨块 128 位大端进位。
        let iv = Data(repeating: 0xFF, count: 16)
        let message = Data((0..<37).map { UInt8($0) })
        let cipher = try CarPlayCrypto.aes128CTR(key: key, iv: iv, data: message)
        XCTAssertNotEqual(cipher, message)
        XCTAssertEqual(try CarPlayCrypto.aes128CTR(key: key, iv: iv, data: cipher), message)
        XCTAssertTrue(try CarPlayCrypto.aes128CTR(key: key, iv: iv, data: Data()).isEmpty)

        XCTAssertThrowsError(try CarPlayCrypto.aes128CTR(key: Data([1, 2]), iv: iv, data: message))
        XCTAssertThrowsError(try CarPlayCrypto.aes128CTR(key: key, iv: Data([1, 2]), data: message))
    }

    func testSHA1AndSHA256KnownVectors() {
        XCTAssertEqual(
            CarPlayCrypto.sha1(Data("abc".utf8)),
            hex("a9993e364706816aba3e25717850c26c9cd0d89d"))
        XCTAssertEqual(
            CarPlayCrypto.sha256(Data("abc".utf8)),
            hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
    }
}
