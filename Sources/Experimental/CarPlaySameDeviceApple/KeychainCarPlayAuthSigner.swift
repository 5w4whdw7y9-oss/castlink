#if canImport(Security)
import CarPlaySameDevice
import Foundation
import Security

/// `CarPlayAuthSigner` 的真机实现：从本机一个目录里的三件配件身份文件出示证书链、对挑战做签名。
///
/// 纯 Swift 模块（`CarPlaySameDevice`）绝不碰证书字节，这一层才碰：它读文件、建私钥、签名，向上只交出
/// 不透明的证书链数据和签名结果。证书本身永远不进仓库，放在仓库外的本地目录（默认 `~/.mfi-cert`）。
///
/// 三件文件（和 CarWithin 的配件身份一致）：
/// - `certificate.p7b`：证书链（PKCS#7），`0xAA01` 原样出示。
/// - `leaf.cer`：叶证书（DER），只用来取公钥、自验「证书与私钥配对」。
/// - `private.x963`：配件私钥，P-256 的 X9.63 表示（97 字节 = 65 字节未压缩公钥点 + 32 字节私钥标量）。
///
/// 做法参考 CarWithin 的 `AccessoryIdentity.swift`：
/// 签名用 ECDSA + RFC 4754（裸 r‖s，不是 DER 包装），挑战是 32 字节。
/// `@unchecked Sendable`：存的两样都是不可变的——证书链是值，`SecKey` 是 CF 对象，Security 框架的签名调用
/// 本身线程安全（`SecKeyCreateSignature` 可在任意线程调）。Swift 不认识 `SecKey` 的 Sendable 性，这里担保。
public final class KeychainCarPlayAuthSigner: CarPlayAuthSigner, @unchecked Sendable {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case missing(file: String)
        case tooLarge(file: String, bytes: Int)
        case malformedPrivateKey(bytes: Int)
        case keyCreationFailed(String)
        case leafUnreadable
        case leafHasNoPublicKey
        case certificateKeyMismatch
        case signingFailed(String)

        public var description: String {
            switch self {
            case .missing(let file): return "配件身份缺文件：\(file)（放到 ~/.mfi-cert 下，或传 directory 指定目录）"
            case .tooLarge(let file, let bytes): return "\(file) 太大（\(bytes) 字节），不像配件身份文件"
            case .malformedPrivateKey(let bytes):
                return "private.x963 应是 97 字节的 P-256 X9.63 私钥，实际 \(bytes) 字节"
            case .keyCreationFailed(let detail): return "从 private.x963 建私钥失败：\(detail)"
            case .leafUnreadable: return "leaf.cer 不是一张能读的证书（应为 DER）"
            case .leafHasNoPublicKey: return "leaf.cer 里取不到公钥"
            case .certificateKeyMismatch: return "leaf.cer 的公钥和 private.x963 不配对——证书和私钥不是一套"
            case .signingFailed(let detail): return "ECDSA 签名失败：\(detail)"
            }
        }
    }

    /// 配件身份只在建的时候读一次：文件读进来、私钥建好、自验过配对，之后不再碰磁盘。
    private let chain: Data
    private let privateKey: SecKey

    public static let defaultDirectory = ("~/.mfi-cert" as NSString).expandingTildeInPath
    public static let privateKeyByteCount = 97
    static let maximumFileSize = 65_536

    /// 从一个目录里的三件文件建起。默认目录 `~/.mfi-cert`。建好时已经自验过「证书与私钥配对」。
    public convenience init(directory: String = KeychainCarPlayAuthSigner.defaultDirectory) throws {
        let base = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath, isDirectory: true)
        let chain = try Self.read("certificate.p7b", in: base)
        let leaf = try Self.read("leaf.cer", in: base)
        var key = try Self.read("private.x963", in: base)
        defer { key.resetBytes(in: 0..<key.count) }
        try self.init(certificateChain: chain, leafCertificate: leaf, privateKeyX963: key)
    }

    /// 直接给三件内容（给用例注入内存中的身份用；证书不落磁盘）。
    public init(certificateChain: Data, leafCertificate: Data, privateKeyX963: Data) throws {
        guard privateKeyX963.count == Self.privateKeyByteCount else {
            throw Failure.malformedPrivateKey(bytes: privateKeyX963.count)
        }
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256,
        ]
        guard let key = SecKeyCreateWithData(privateKeyX963 as CFData, attributes as CFDictionary, &error)
        else {
            throw Failure.keyCreationFailed(Self.message(error))
        }
        self.chain = certificateChain
        self.privateKey = key
        try verifyPairing(leafCertificate: leafCertificate)
    }

    public func certificateChain() throws -> Data { chain }

    public func sign(challenge: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard
            let signature = SecKeyCreateSignature(
                privateKey, .ecdsaSignatureRFC4754, challenge as CFData, &error)
        else {
            throw Failure.signingFailed(Self.message(error))
        }
        return signature as Data
    }

    /// 用叶证书的公钥验一遍自己签的，确认证书和私钥确实是一套——不配对的话早报错，别等握手到一半才发现。
    private func verifyPairing(leafCertificate: Data) throws {
        guard let certificate = SecCertificateCreateWithData(nil, leafCertificate as CFData) else {
            throw Failure.leafUnreadable
        }
        guard let publicKey = SecCertificateCopyKey(certificate) else { throw Failure.leafHasNoPublicKey }
        let sample = Data(repeating: 0x5a, count: 32)
        let signature = try sign(challenge: sample)
        var error: Unmanaged<CFError>?
        guard
            SecKeyVerifySignature(
                publicKey, .ecdsaSignatureRFC4754, sample as CFData, signature as CFData, &error)
        else {
            throw Failure.certificateKeyMismatch
        }
    }

    private static func read(_ name: String, in directory: URL) throws -> Data {
        let url = directory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else { throw Failure.missing(file: name) }
        guard data.count <= maximumFileSize else { throw Failure.tooLarge(file: name, bytes: data.count) }
        return data
    }

    private static func message(_ error: Unmanaged<CFError>?) -> String {
        guard let error else { return "（没有错误信息）" }
        return CFErrorCopyDescription(error.takeRetainedValue()) as String? ?? "（无法取错误信息）"
    }
}
#endif
