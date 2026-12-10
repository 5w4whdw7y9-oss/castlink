import CastLinkCore
import Foundation
import XCTest

@testable import CarPlayCrypto

/// 用官方 RFC 测试向量验证密码学原语在本平台（Linux/BoringSSL）上正确。
final class CryptoPrimitivesTests: XCTestCase {

    private func hex(_ s: String) -> Data {
        var d = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            d.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    /// RFC 7748 §6.1：X25519 共享密钥。
    func testX25519RFC7748() throws {
        let alicePriv = hex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
        let bobPub = hex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
        let expected = hex("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
        XCTAssertEqual(try CarPlayCrypto.x25519(privateKey: alicePriv, peerPublicKey: bobPub), expected)
    }

    /// RFC 5869 Test Case 1：HKDF-SHA256。
    func testHKDFSHA256RFC5869() {
        let ikm = hex("0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b")
        let salt = hex("000102030405060708090a0b0c")
        let info = hex("f0f1f2f3f4f5f6f7f8f9")
        let expected = hex(
            "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
        XCTAssertEqual(
            CarPlayCrypto.hkdfSHA256(ikm: ikm, salt: salt, info: info, count: 42), expected)
    }

    /// RFC 8439 §2.8.2：ChaCha20-Poly1305 AEAD 加解密。
    func testChaChaPolyRFC8439() throws {
        let key = hex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f")
        let nonce = hex("070000004041424344454647")
        let aad = hex("50515253c0c1c2c3c4c5c6c7")
        let plaintext = hex(
            "4c616469657320616e642047656e746c656d656e206f662074686520636c617373206f66202739393a"
                + "204966204920636f756c64206f6666657220796f75206f6e6c79206f6e652074697020666f722074"
                + "6865206675747572652c2073756e73637265656e20776f756c642062652069742e")
        let expectedCipher = hex(
            "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fa"
                + "fb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab32"
                + "4e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b6116")
        let expectedTag = hex("1ae10b594f09e26a7e902ecbd0600691")

        let (cipher, tag) = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: nonce, aad: aad, plaintext: plaintext)
        XCTAssertEqual(cipher, expectedCipher)
        XCTAssertEqual(tag, expectedTag)

        let opened = try CarPlayCrypto.chachaPolyOpen(
            key: key, nonce: nonce, aad: aad, ciphertext: cipher, tag: tag)
        XCTAssertEqual(opened, plaintext)
    }

    /// 连成一块给的（随机数 + 密文 + 校验）和分开给的解出来一样；随机数、密文、校验、附加数据哪一处动一位
    /// 都解不开；放不下随机数和校验的（不到 28 字节）抛错；给的是一段切片（起点不在 0）也一样。
    func testChaChaPolyOpensACombinedBoxTheSameAsSeparateParts() throws {
        for size in [0, 1, 15, 16, 17, 255, 4096] {
            let key = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 5 &+ size) })
            let nonce = Data((0..<12).map { UInt8(truncatingIfNeeded: $0 &+ size &* 3) })
            let aad = Data((0..<128).map { UInt8(truncatingIfNeeded: $0 &* 7) })
            let plaintext = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 11 &+ 1) })
            let (cipher, tag) = try CarPlayCrypto.chachaPolySeal(
                key: key, nonce: nonce, aad: aad, plaintext: plaintext)
            let combined = nonce + cipher + tag
            XCTAssertEqual(combined.count, size + 28)

            XCTAssertEqual(
                try CarPlayCrypto.chachaPolyOpen(key: key, combined: combined, aad: aad), plaintext,
                "\(size) 字节")
            XCTAssertEqual(
                try CarPlayCrypto.chachaPolyOpen(
                    key: key, nonce: nonce, aad: aad, ciphertext: cipher, tag: tag),
                plaintext, "\(size) 字节：分开给的")
            // 切片：前面垫三个字节、后面垫两个，取中间那一段。
            let padded = Data([9, 9, 9]) + combined + Data([7, 7])
            XCTAssertEqual(
                try CarPlayCrypto.chachaPolyOpen(
                    key: key, combined: padded[(padded.startIndex + 3)..<(padded.endIndex - 2)], aad: aad),
                plaintext, "\(size) 字节：切片")

            // 哪一处动一位都解不开：随机数、密文（有的话）、校验、附加数据、密钥。
            var places = [0, 11, combined.count - 16, combined.count - 1]
            if size > 0 { places += [12, 12 + size - 1] }
            for place in places {
                var tampered = combined
                tampered[place] ^= 0x01
                XCTAssertThrowsError(
                    try CarPlayCrypto.chachaPolyOpen(key: key, combined: tampered, aad: aad),
                    "\(size) 字节：第 \(place) 个字节动了一位")
            }
            var otherAAD = aad
            otherAAD[127] ^= 0x80
            XCTAssertThrowsError(
                try CarPlayCrypto.chachaPolyOpen(key: key, combined: combined, aad: otherAAD), "附加数据动了一位")
            var otherKey = key
            otherKey[0] ^= 0x01
            XCTAssertThrowsError(
                try CarPlayCrypto.chachaPolyOpen(key: otherKey, combined: combined, aad: aad), "密钥动了一位")
        }
        // 放不下随机数和校验。
        for short in [0, 1, 27] {
            XCTAssertThrowsError(
                try CarPlayCrypto.chachaPolyOpen(
                    key: Data(repeating: 1, count: 32), combined: Data(repeating: 0, count: short),
                    aad: Data()),
                "\(short) 字节")
        }
    }

    func testChaChaPolyRejectsTamper() throws {
        let key = Data(repeating: 1, count: 32)
        let nonce = Data(repeating: 2, count: 12)
        let (cipher, tag) = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: nonce, aad: Data(), plaintext: Data([9, 9, 9]))
        var badTag = tag
        badTag[0] ^= 0xFF
        XCTAssertThrowsError(
            try CarPlayCrypto.chachaPolyOpen(
                key: key, nonce: nonce, aad: Data(), ciphertext: cipher, tag: badTag))
    }

    func testEd25519SignVerify() throws {
        let keys = CarPlayCrypto.generateEd25519()
        let sig = try CarPlayCrypto.ed25519Sign(
            privateKey: keys.privateKey, message: Data("hello".utf8))
        XCTAssertTrue(
            CarPlayCrypto.ed25519Verify(
                publicKey: keys.publicKey, message: Data("hello".utf8), signature: sig))
        XCTAssertFalse(
            CarPlayCrypto.ed25519Verify(
                publicKey: keys.publicKey, message: Data("tampered".utf8), signature: sig))
        XCTAssertFalse(
            CarPlayCrypto.ed25519Verify(
                publicKey: Data(repeating: 0, count: 32), message: Data("hello".utf8), signature: sig))
    }

    func testEd25519PublicKeyFromPrivateKey() throws {
        // RFC 8032 第 7.1 节第 1、2 组。
        let vectors = [
            (
                "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
                "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
            ),
            (
                "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
                "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"
            ),
        ]
        for (privateHex, publicHex) in vectors {
            XCTAssertEqual(
                try CarPlayCrypto.ed25519PublicKey(privateKey: bytes(privateHex)), bytes(publicHex))
        }

        let pair = CarPlayCrypto.generateEd25519()
        XCTAssertEqual(try CarPlayCrypto.ed25519PublicKey(privateKey: pair.privateKey), pair.publicKey)

        for length in [0, 31, 33, 64] {
            XCTAssertThrowsError(
                try CarPlayCrypto.ed25519PublicKey(privateKey: Data(repeating: 1, count: length)),
                "\(length) 字节不是一把私钥")
        }
    }

    private func bytes(_ hex: String) -> Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    func testHKDFSHA512Deterministic() {
        let a = CarPlayCrypto.hkdfSHA512(
            ikm: Data([1, 2, 3]), salt: Data("Pair-Verify-Encrypt-Salt".utf8),
            info: Data("Pair-Verify-Encrypt-Info".utf8), count: 32)
        let b = CarPlayCrypto.hkdfSHA512(
            ikm: Data([1, 2, 3]), salt: Data("Pair-Verify-Encrypt-Salt".utf8),
            info: Data("Pair-Verify-Encrypt-Info".utf8), count: 32)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.count, 32)
    }
}
