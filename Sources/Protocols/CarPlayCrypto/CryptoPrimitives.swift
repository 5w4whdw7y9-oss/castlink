import Crypto
import Foundation

/// CarPlay/AirPlay 配对会用到的密码学原语（薄封装 swift-crypto），刻意暴露原始字节以便对 RFC 向量。
/// 本模块是唯一依赖 swift-crypto（BoringSSL）的部分。
public enum CarPlayCrypto {

    /// X25519 ECDH，返回 32 字节原始共享密钥（RFC 7748）。
    public static func x25519(privateKey: Data, peerPublicKey: Data) throws -> Data {
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
        let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey)
        let shared = try priv.sharedSecretFromKeyAgreement(with: pub)
        return shared.withUnsafeBytes { Data($0) }
    }

    /// HKDF-SHA512 派生（RFC 5869 结构，SHA-512）。
    public static func hkdfSHA512(ikm: Data, salt: Data, info: Data, count: Int) -> Data {
        hkdf(SHA512.self, ikm: ikm, salt: salt, info: info, count: count)
    }

    /// HKDF-SHA256 派生（用于对 RFC 5869 官方向量）。
    public static func hkdfSHA256(ikm: Data, salt: Data, info: Data, count: Int) -> Data {
        hkdf(SHA256.self, ikm: ikm, salt: salt, info: info, count: count)
    }

    private static func hkdf<H: HashFunction>(
        _ hash: H.Type, ikm: Data, salt: Data, info: Data, count: Int
    ) -> Data {
        let key = HKDF<H>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: info, outputByteCount: count)
        return key.withUnsafeBytes { Data($0) }
    }

    /// ChaCha20-Poly1305 加密（RFC 8439）。nonce 12 字节；返回密文与 16 字节 tag。
    public static func chachaPolySeal(key: Data, nonce: Data, aad: Data, plaintext: Data) throws
        -> (ciphertext: Data, tag: Data)
    {
        let sealed = try ChaChaPoly.seal(
            plaintext, using: SymmetricKey(data: key), nonce: ChaChaPoly.Nonce(data: nonce),
            authenticating: aad)
        return (Data(sealed.ciphertext), Data(sealed.tag))
    }

    /// ChaCha20-Poly1305 解密；认证失败抛错。
    public static func chachaPolyOpen<C: DataProtocol, T: DataProtocol, A: DataProtocol>(
        key: Data, nonce: Data, aad: A, ciphertext: C, tag: T
    ) throws -> Data {
        let box = try ChaChaPoly.SealedBox(
            nonce: ChaChaPoly.Nonce(data: nonce), ciphertext: ciphertext, tag: tag)
        return try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: aad)
    }

    /// ChaCha20-Poly1305 解密，输入是连成一块的「12 字节随机数 + 密文 + 16 字节校验」；认证失败抛错。
    ///
    /// 结果和分开给随机数 / 密文 / 校验的那个一样，少的是拷贝：解密库自己要的就是这样连成一块的输入，分开给的话
    /// 它得先拼起来——实测整段密文多分配三块、多拷两三遍。每一帧画面都要过的路上用这个。
    /// 不够 28 字节（放不下随机数和校验）抛错。
    public static func chachaPolyOpen<C: DataProtocol, A: DataProtocol>(
        key: Data, combined: C, aad: A
    ) throws -> Data {
        let box = try ChaChaPoly.SealedBox(combined: combined)
        return try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: aad)
    }

    /// Ed25519 签名（RFC 8032）。
    public static func ed25519Sign(privateKey: Data, message: Data) throws -> Data {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey)
        return try key.signature(for: message)
    }

    /// Ed25519 验签。
    public static func ed25519Verify(publicKey: Data, message: Data, signature: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            return false
        }
        return key.isValidSignature(signature, for: message)
    }

    /// 生成 Ed25519 长期身份密钥对（原始字节）。
    public static func generateEd25519() -> (privateKey: Data, publicKey: Data) {
        let key = Curve25519.Signing.PrivateKey()
        return (key.rawRepresentation, key.publicKey.rawRepresentation)
    }

    /// 由 Ed25519 私钥（原始 32 字节）算出它的公钥。存下来的只有私钥时用它还原出一对；长度不对时抛错。
    public static func ed25519PublicKey(privateKey: Data) throws -> Data {
        try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey).publicKey.rawRepresentation
    }

    /// 生成 X25519 临时密钥对（原始字节）。
    public static func generateX25519() -> (privateKey: Data, publicKey: Data) {
        let key = Curve25519.KeyAgreement.PrivateKey()
        return (key.rawRepresentation, key.publicKey.rawRepresentation)
    }
}
