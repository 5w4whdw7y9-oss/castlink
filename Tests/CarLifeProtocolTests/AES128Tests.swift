import CastLinkCore
import Foundation
import XCTest

@testable import CarLifeProtocol

/// 纯 Swift AES-128 对 FIPS-197 向量验证 + ECB/PKCS#7 组合 + 内容加密状态机。
final class AES128Tests: XCTestCase {
    private let fipsKey = Data((0...15).map { UInt8($0) })  // 000102...0f
    private let fipsPlain = Data([
        0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
        0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
    ])
    private let fipsCipher = Data([
        0x69, 0xC4, 0xE0, 0xD8, 0x6A, 0x7B, 0x04, 0x30,
        0xD8, 0xCD, 0xB7, 0x80, 0x70, 0xB4, 0xC5, 0x5A,
    ])

    func testFIPS197Vector() {
        let schedule = AES128.expandKey([UInt8](fipsKey))
        XCTAssertEqual(
            Data(AES128.encryptBlock([UInt8](fipsPlain), schedule: schedule)), fipsCipher)
        XCTAssertEqual(
            Data(AES128.decryptBlock([UInt8](fipsCipher), schedule: schedule)), fipsPlain)
    }

    func testECBRoundTripVariousLengths() throws {
        let key = Data(repeating: 0x42, count: 16)
        for length in [0, 1, 15, 16, 17, 100] {
            let plain = Data((0..<length).map { UInt8($0 & 0xFF) })
            let cipher = try AES128ECB.encrypt(plain, key: key)
            XCTAssertEqual(cipher.count % 16, 0)
            XCTAssertEqual(try AES128ECB.decrypt(cipher, key: key), plain, "长度 \(length)")
        }
    }

    func testECBRejectsBadInput() throws {
        let key = Data(repeating: 1, count: 16)
        XCTAssertThrowsError(try AES128ECB.encrypt(Data(), key: Data(count: 8)), "短密钥")
        XCTAssertThrowsError(try AES128ECB.decrypt(Data(count: 15), key: key), "非块对齐")
        XCTAssertThrowsError(try AES128ECB.decrypt(Data(), key: key), "空密文")
        // 坏填充。
        var cipher = try AES128ECB.encrypt(Data([1, 2, 3]), key: key)
        cipher[cipher.count - 1] ^= 0xFF
        XCTAssertThrowsError(try AES128ECB.decrypt(cipher, key: key))
    }

    func testContentCipherRules() throws {
        let cipher = CarLifeContentCipher()
        let message = CarLifeMessage(channel: 1, id: 65540, payload: Data([1, 2, 3]))
        // 未激活：原样。
        XCTAssertEqual(try cipher.transform(message, encrypt: true), message)
        XCTAssertThrowsError(try cipher.activate(), "未装密钥不能激活")
        try cipher.install(key: Data(repeating: 9, count: 16))
        XCTAssertEqual(try cipher.transform(message, encrypt: true), message, "装了密钥未激活仍原样")
        try cipher.activate()
        let sealed = try cipher.transform(message, encrypt: true)
        XCTAssertNotEqual(sealed.payload, message.payload)
        XCTAssertEqual(try cipher.transform(sealed, encrypt: false), message)
        // 豁免：版本协商与空载荷。
        let version = CarLifeMessage(channel: 1, id: 98305, payload: Data([1]))
        XCTAssertEqual(try cipher.transform(version, encrypt: true), version)
        let empty = CarLifeMessage(channel: 1, id: 131074)
        XCTAssertEqual(try cipher.transform(empty, encrypt: true), empty)
    }
}
