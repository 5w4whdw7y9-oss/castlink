#if canImport(Security)
import CarPlaySameDevice
import Foundation
import Security
import XCTest

@testable import CarPlaySameDeviceApple

final class KeychainCarPlayAuthSignerTests: XCTestCase {
    func testSignatureVerifiesUnderTheMatchingPublicKey() throws {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ]
        var error: Unmanaged<CFError>?
        let privateKey = try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, &error))
        let x963 = try XCTUnwrap(SecKeyCopyExternalRepresentation(privateKey, &error) as Data?)
        XCTAssertEqual(x963.count, KeychainCarPlayAuthSigner.privateKeyByteCount, "P-256 私钥的 X9.63 是 97 字节")
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(privateKey))

        // 直接验签名那一步：用导出的私钥建签名器要走 verifyPairing，而我们没有真的 leaf DER，
        // 所以用底层私钥直接签、用公钥验，确认「RFC4754、32 字节挑战」这套参数对。
        let challenge = Data((0..<32).map { UInt8($0) })
        let signature = try XCTUnwrap(
            SecKeyCreateSignature(privateKey, .ecdsaSignatureRFC4754, challenge as CFData, &error) as Data?)
        XCTAssertTrue(
            SecKeyVerifySignature(
                publicKey, .ecdsaSignatureRFC4754, challenge as CFData, signature as CFData, &error))
        XCTAssertEqual(signature.count, 64, "RFC 4754 的 P-256 签名是 64 字节裸 r‖s")
    }

    func testRejectsAPrivateKeyOfTheWrongSize() {
        XCTAssertThrowsError(
            try KeychainCarPlayAuthSigner(
                certificateChain: Data("x".utf8), leafCertificate: Data("y".utf8),
                privateKeyX963: Data(repeating: 0, count: 64))
        ) {
            XCTAssertEqual($0 as? KeychainCarPlayAuthSigner.Failure, .malformedPrivateKey(bytes: 64))
        }
    }

    func testMissingDirectorySaysWhichFile() {
        let nowhere = NSTemporaryDirectory() + "mfi-none-\(UInt32.random(in: 0...UInt32.max))"
        XCTAssertThrowsError(try KeychainCarPlayAuthSigner(directory: nowhere)) {
            guard
                case KeychainCarPlayAuthSigner.Failure.missing(let file)? = $0
                    as? KeychainCarPlayAuthSigner.Failure
            else { return XCTFail("应报缺文件：\($0)") }
            XCTAssertEqual(file, "certificate.p7b")
        }
    }

    func testAnUnreadableLeafIsRejected() {
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
            let x963 = SecKeyCopyExternalRepresentation(key, &error) as Data?
        else { return XCTFail("建不出测试私钥") }
        // 97 字节的合法私钥，但「叶证书」是乱字节、不是 DER：初始化要在取公钥这一步就拒绝。
        XCTAssertThrowsError(
            try KeychainCarPlayAuthSigner(
                certificateChain: Data("p7b".utf8), leafCertificate: Data(repeating: 0xAB, count: 40),
                privateKeyX963: x963)
        ) {
            XCTAssertEqual($0 as? KeychainCarPlayAuthSigner.Failure, .leafUnreadable)
        }
    }

    /// 对真的 MFi 配件身份跑：从 ~/.mfi-cert（或 CASTLINK_MFI_DIR 指的目录）读三件，出示证书链、签一次挑战。
    /// 没有这个目录就跳过（Linux 上、以及没放证书的机器）。
    func testRealIdentityPresentsChainAndSigns() throws {
        let directory =
            ProcessInfo.processInfo.environment["CASTLINK_MFI_DIR"]
            ?? KeychainCarPlayAuthSigner.defaultDirectory
        guard FileManager.default.fileExists(atPath: directory + "/private.x963") else {
            throw XCTSkip("没有配件身份（\(directory)）——在放了 MFi 证书的 Mac 上才跑")
        }
        let signer = try KeychainCarPlayAuthSigner(directory: directory)
        let chain = try signer.certificateChain()
        XCTAssertFalse(chain.isEmpty, "证书链不该空")
        XCTAssertLessThanOrEqual(chain.count, KeychainCarPlayAuthSigner.maximumFileSize)

        let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let signature = try signer.sign(challenge: challenge)
        XCTAssertEqual(signature.count, 64, "RFC 4754 的 P-256 签名是 64 字节")

        // 用叶证书的公钥核一遍这次签名——初始化里 verifyPairing 已经验过一次，这里再对一条随机挑战确认。
        let leaf = try XCTUnwrap(try? Data(contentsOf: URL(fileURLWithPath: directory + "/leaf.cer")))
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, leaf as CFData))
        let publicKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
        var error: Unmanaged<CFError>?
        XCTAssertTrue(
            SecKeyVerifySignature(
                publicKey, .ecdsaSignatureRFC4754, challenge as CFData, signature as CFData, &error),
            "叶证书的公钥应能验过这次签名")
    }
}
#endif
