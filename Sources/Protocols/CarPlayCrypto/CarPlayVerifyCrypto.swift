import CarPlayPairing
import CastLinkCore
import Foundation
import TLV8

/// pair-verify 的真实加密实现（Curve25519 ECDH + HKDF-SHA512 + Ed25519 + ChaCha20-Poly1305）。
///
/// 加密操作与密钥派生都经 RFC 向量验证（见 CarPlayCryptoTests）。消息布局遵循 HAP/AirPlay 约定
/// （签名材料顺序、HKDF 盐/info 标签、ChaChaPoly nonce 标签）；CarPlay 的个别协议细节须以真机实测为准。
///
/// 配件（服务端）侧：持有自己的 Ed25519 长期密钥 + 已配对控制端的公钥表；实现 `PairVerifyCrypto`。
public final class CarPlayVerifyCrypto: PairVerifyCrypto, @unchecked Sendable {
    public static let hkdfSalt = Data("Pair-Verify-Encrypt-Salt".utf8)
    public static let hkdfInfo = Data("Pair-Verify-Encrypt-Info".utf8)
    public static func nonce(_ label: String) -> Data {
        var n = Data(repeating: 0, count: 12 - label.utf8.count)
        n.append(Data(label.utf8))
        return n
    }

    private let accessoryID: Data
    private let accessoryLTSK: Data  // Ed25519 私钥原始字节
    /// 按控制端 ID 查它的 Ed25519 长期公钥；不认识返回 nil。验证到那一步时才查，所以同一条连接上
    /// 刚做完配对（pair-setup）的控制端也查得到。
    private let controllerKey: @Sendable (Data) -> Data?
    /// 每次验证现造的那一对临时密钥从哪来。对外的入口都是随机造；对字节的用例给定值。
    private let ephemeral: @Sendable () -> (privateKey: Data, publicKey: Data)

    // 单次会话的中间态（respond 后到 verify 前）。
    private var sessionKey: Data?
    private var accessoryPublicKey: Data?
    private var controllerPublicKey: Data?
    private var pendingSharedSecret: Data?

    /// verify 成功后暴露：X25519 原始共享密钥（Control-Salt/DataStream-Salt 派生的输入）。
    public private(set) var sharedSecret: Data?
    /// verify 成功后暴露：通过验证的控制端 ID。
    public private(set) var verifiedControllerID: Data?

    /// 已配对的控制端是一张固定的表（controllerID → Ed25519 公钥）。
    public convenience init(accessoryID: Data, accessoryLTSK: Data, knownControllers: [Data: Data]) {
        self.init(accessoryID: accessoryID, accessoryLTSK: accessoryLTSK) { knownControllers[$0] }
    }

    /// 已配对的控制端到验证的那一步现查：给会变的表用（配对在先、验证在后，表是配对时才添上的）。
    public convenience init(
        accessoryID: Data, accessoryLTSK: Data, controllerKey: @escaping @Sendable (Data) -> Data?
    ) {
        self.init(
            accessoryID: accessoryID, accessoryLTSK: accessoryLTSK, controllerKey: controllerKey,
            ephemeral: { CarPlayCrypto.generateX25519() })
    }

    /// 临时密钥由调用方给。只给对字节的用例用：临时密钥定了，第 2 步的每个字节（签名除外）才定得下来。
    init(
        accessoryID: Data, accessoryLTSK: Data, controllerKey: @escaping @Sendable (Data) -> Data?,
        ephemeral: @escaping @Sendable () -> (privateKey: Data, publicKey: Data)
    ) {
        self.accessoryID = accessoryID
        self.accessoryLTSK = accessoryLTSK
        self.controllerKey = controllerKey
        self.ephemeral = ephemeral
    }

    public func respond(controllerPublicKey cPub: Data) throws -> (
        accessoryPublicKey: Data, encrypted: Data
    ) {
        // 第 1 步每来一次都从头开始：上一次留下的中间值和结果先清掉，这一步要是半路抛错，后面的第 3 步
        // 就没有旧值可用（外面的状态机本来也挡着，这里再挡一层；参考实现在第 1 步也是先清空）。
        sessionKey = nil
        accessoryPublicKey = nil
        controllerPublicKey = nil
        pendingSharedSecret = nil
        sharedSecret = nil
        verifiedControllerID = nil
        let eph = ephemeral()
        let shared = try CarPlayCrypto.x25519(privateKey: eph.privateKey, peerPublicKey: cPub)
        // RFC 7748 §6.1：拒绝低阶点（如全零公钥）导出的全零共享密钥。整串按位或了再比，不在第一个
        // 非零字节上提前返回。
        guard shared.reduce(UInt8(0), |) != 0 else {
            throw ProtocolError.authenticationFailed("pair-verify 共享密钥为全零")
        }
        let key = CarPlayCrypto.hkdfSHA512(
            ikm: shared, salt: Self.hkdfSalt, info: Self.hkdfInfo, count: 32)

        let signMaterial = eph.publicKey + accessoryID + cPub
        let signature = try CarPlayCrypto.ed25519Sign(privateKey: accessoryLTSK, message: signMaterial)
        let subTLV = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.identifier, value: accessoryID),
            TLV8.Item(type: PairingTLV.Kind.signature, value: signature),
        ])
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: Self.nonce("PV-Msg02"), aad: Data(), plaintext: subTLV)

        sessionKey = key
        accessoryPublicKey = eph.publicKey
        controllerPublicKey = cPub
        pendingSharedSecret = shared
        return (eph.publicKey, sealed.ciphertext + sealed.tag)
    }

    public func verify(encrypted: Data) throws {
        guard let key = sessionKey, let aPub = accessoryPublicKey, let cPub = controllerPublicKey
        else {
            throw ProtocolError.authenticationFailed("pair-verify 顺序错误")
        }
        guard encrypted.count >= 16 else { throw ProtocolError.malformed("pair-verify M3 密文过短") }
        let tag = encrypted.suffix(16)
        let cipher = encrypted.prefix(encrypted.count - 16)
        let plain = try CarPlayCrypto.chachaPolyOpen(
            key: key, nonce: Self.nonce("PV-Msg03"), aad: Data(), ciphertext: Data(cipher),
            tag: Data(tag))

        let items = try TLV8.decode(plain)
        guard let controllerID = TLV8.firstValue(PairingTLV.Kind.identifier, in: items),
            let signature = TLV8.firstValue(PairingTLV.Kind.signature, in: items)
        else { throw ProtocolError.malformed("pair-verify M3 缺字段") }
        guard let controllerLTPK = controllerKey(controllerID) else {
            throw ProtocolError.authenticationFailed("未知控制端")
        }
        let expected = cPub + controllerID + aPub
        guard
            CarPlayCrypto.ed25519Verify(
                publicKey: controllerLTPK, message: expected, signature: signature)
        else {
            throw ProtocolError.authenticationFailed("控制端签名无效")
        }
        sharedSecret = pendingSharedSecret
        verifiedControllerID = controllerID
    }
}

/// pair-verify 的**控制端**侧（用于联调与测试）：发起 M1、处理 M2、产出 M3。
public struct CarPlayVerifyController {
    private let controllerID: Data
    private let controllerLTSK: Data
    private let accessoryLTPK: Data

    public let ephemeralPrivate: Data
    public let ephemeralPublic: Data

    public init(controllerID: Data, controllerLTSK: Data, accessoryLTPK: Data) {
        self.controllerID = controllerID
        self.controllerLTSK = controllerLTSK
        self.accessoryLTPK = accessoryLTPK
        let eph = CarPlayCrypto.generateX25519()
        self.ephemeralPrivate = eph.privateKey
        self.ephemeralPublic = eph.publicKey
    }

    /// M1 载荷：控制端临时公钥。
    public var m1PublicKey: Data { ephemeralPublic }

    /// 控制端侧的 X25519 原始共享密钥（与配件侧 `sharedSecret` 相同）。
    public func sharedSecret(accessoryPublicKey aPub: Data) throws -> Data {
        try CarPlayCrypto.x25519(privateKey: ephemeralPrivate, peerPublicKey: aPub)
    }

    /// 处理 M2（配件临时公钥 + 加密证明），校验配件签名，产出 M3 加密数据。
    public func finish(accessoryPublicKey aPub: Data, encrypted: Data) throws -> Data {
        let shared = try CarPlayCrypto.x25519(
            privateKey: ephemeralPrivate, peerPublicKey: aPub)
        guard shared.reduce(UInt8(0), |) != 0 else {
            throw ProtocolError.authenticationFailed("pair-verify 共享密钥为全零")
        }
        let key = CarPlayCrypto.hkdfSHA512(
            ikm: shared, salt: CarPlayVerifyCrypto.hkdfSalt, info: CarPlayVerifyCrypto.hkdfInfo,
            count: 32)
        guard encrypted.count >= 16 else { throw ProtocolError.malformed("pair-verify M2 密文过短") }
        let plain = try CarPlayCrypto.chachaPolyOpen(
            key: key, nonce: CarPlayVerifyCrypto.nonce("PV-Msg02"), aad: Data(),
            ciphertext: Data(encrypted.prefix(encrypted.count - 16)),
            tag: Data(encrypted.suffix(16)))
        let items = try TLV8.decode(plain)
        guard let accessoryID = TLV8.firstValue(PairingTLV.Kind.identifier, in: items),
            let signature = TLV8.firstValue(PairingTLV.Kind.signature, in: items)
        else { throw ProtocolError.malformed("pair-verify M2 缺字段") }
        guard
            CarPlayCrypto.ed25519Verify(
                publicKey: accessoryLTPK, message: aPub + accessoryID + ephemeralPublic,
                signature: signature)
        else { throw ProtocolError.authenticationFailed("配件签名无效") }

        // 构造 M3：控制端签名 + 加密。
        let signMaterial = ephemeralPublic + controllerID + aPub
        let cSig = try CarPlayCrypto.ed25519Sign(privateKey: controllerLTSK, message: signMaterial)
        let subTLV = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.identifier, value: controllerID),
            TLV8.Item(type: PairingTLV.Kind.signature, value: cSig),
        ])
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: CarPlayVerifyCrypto.nonce("PV-Msg03"), aad: Data(), plaintext: subTLV)
        return sealed.ciphertext + sealed.tag
    }
}
