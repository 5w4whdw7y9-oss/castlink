import BigInteger
import CarPlayPairing
import CastLinkCore
import Crypto
import Foundation
import TLV8

/// pair-setup 的真实加密实现（配件 = 服务端），满足 `PairSetupCrypto` 端口。
/// SRP-6a（已对 srptools 向量验证）+ M5/M6 交换（HKDF-SHA512 / ChaCha20-Poly1305 / Ed25519）。
/// 消息布局遵循 HAP/AirPlay 约定（标签/nonce/签名材料），CarPlay 个别细节建议真机核对。
public final class CarPlaySetupCrypto: PairSetupCrypto, @unchecked Sendable {
    private let pin: String
    private let accessoryID: Data
    private let accessoryLTSK: Data  // Ed25519 私钥
    private let accessoryLTPK: Data  // Ed25519 公钥
    private let server = SRP6aServer()

    // begin() 后的会话态。
    private var salt = Data()
    private var serverPrivate = BigUInt()
    private var verifier = BigUInt()
    private var serverPublic = BigUInt()
    private var sessionKey = Data()

    /// 配对成功后记录的控制端公钥（供后续 pair-verify）。
    public private(set) var pairedControllers: [Data: Data] = [:]

    public init(pin: String, accessoryID: Data, accessoryLTSK: Data, accessoryLTPK: Data) {
        self.pin = pin
        self.accessoryID = accessoryID
        self.accessoryLTSK = accessoryLTSK
        self.accessoryLTPK = accessoryLTPK
    }

    public func begin() throws -> (salt: Data, serverPublicKey: Data) {
        // 重新开始：上一次谈出来的会话密钥先清掉，没走完这一次的口令证明就不能用它做第 5 步。
        sessionKey = Data()
        salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        serverPrivate = BigUInt(bigEndian: Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
        verifier = server.verifier(pin: pin, salt: salt)
        serverPublic = server.serverPublic(verifier: verifier, serverPrivate: serverPrivate)
        return (salt, serverPublic.bytes(minCount: 384))
    }

    public func verifyClient(publicKey: Data, proof: Data) throws -> Data {
        // 3072 位群公钥至多 384 字节，先截住超长输入避免为畸形包构造超大 BigUInt。
        guard !publicKey.isEmpty, publicKey.count <= 384 else {
            throw ProtocolError.authenticationFailed("SRP 客户端公钥不在范围内")
        }
        let clientPublic = BigUInt(bigEndian: publicKey)
        guard server.accepts(clientPublic: clientPublic, serverPublic: serverPublic) else {
            throw ProtocolError.authenticationFailed("SRP 客户端公钥不在范围内")
        }
        let session = server.session(
            clientPublic: clientPublic, serverPrivate: serverPrivate, verifier: verifier,
            salt: salt, serverPublic: serverPublic)
        guard Self.sameBytes(session.expectedClientProof, proof) else {
            throw ProtocolError.authenticationFailed("SRP 客户端证明不符")
        }
        sessionKey = session.sessionKey
        return session.serverProof
    }

    /// 比两段字节是否相同，花的时间不随「第几个字节开始不同」变。
    static func sameBytes(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for (x, y) in zip(a, b) { difference |= x ^ y }
        return difference == 0
    }

    public func exchange(encrypted: Data) throws -> Data {
        guard !sessionKey.isEmpty else { throw ProtocolError.authenticationFailed("pair-setup 顺序错误") }
        return try exchange(encrypted: encrypted, sessionKey: sessionKey)
    }

    /// 第 5 / 6 步只用到前四步谈出来的会话密钥。对字节的用例直接给一把定值，不必先走一遍口令证明；
    /// 对外只有上面那个入口。
    func exchange(encrypted: Data, sessionKey: Data) throws -> Data {
        let setupKey = CarPlayCrypto.hkdfSHA512(
            ikm: sessionKey, salt: Data("Pair-Setup-Encrypt-Salt".utf8),
            info: Data("Pair-Setup-Encrypt-Info".utf8), count: 32)
        guard encrypted.count >= 16 else { throw ProtocolError.malformed("pair-setup M5 密文过短") }
        let plain = try CarPlayCrypto.chachaPolyOpen(
            key: setupKey, nonce: CarPlayVerifyCrypto.nonce("PS-Msg05"), aad: Data(),
            ciphertext: Data(encrypted.prefix(encrypted.count - 16)), tag: Data(encrypted.suffix(16)))

        let items = try TLV8.decode(plain)
        guard let controllerID = TLV8.firstValue(PairingTLV.Kind.identifier, in: items),
            let controllerLTPK = TLV8.firstValue(PairingTLV.Kind.publicKey, in: items),
            let controllerSig = TLV8.firstValue(PairingTLV.Kind.signature, in: items)
        else { throw ProtocolError.malformed("pair-setup M5 缺字段") }

        let controllerX = CarPlayCrypto.hkdfSHA512(
            ikm: sessionKey, salt: Data("Pair-Setup-Controller-Sign-Salt".utf8),
            info: Data("Pair-Setup-Controller-Sign-Info".utf8), count: 32)
        guard
            CarPlayCrypto.ed25519Verify(
                publicKey: controllerLTPK, message: controllerX + controllerID + controllerLTPK,
                signature: controllerSig)
        else { throw ProtocolError.authenticationFailed("控制端签名无效") }
        pairedControllers[controllerID] = controllerLTPK

        // 组 M6：配件签名 + 加密。
        let accessoryX = CarPlayCrypto.hkdfSHA512(
            ikm: sessionKey, salt: Data("Pair-Setup-Accessory-Sign-Salt".utf8),
            info: Data("Pair-Setup-Accessory-Sign-Info".utf8), count: 32)
        let accessorySig = try CarPlayCrypto.ed25519Sign(
            privateKey: accessoryLTSK, message: accessoryX + accessoryID + accessoryLTPK)
        let subTLV = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.identifier, value: accessoryID),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: accessoryLTPK),
            TLV8.Item(type: PairingTLV.Kind.signature, value: accessorySig),
        ])
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: setupKey, nonce: CarPlayVerifyCrypto.nonce("PS-Msg06"), aad: Data(), plaintext: subTLV)
        return sealed.ciphertext + sealed.tag
    }
}

/// pair-setup 的**控制端**侧（iOS/联调/测试用）：处理 M2、产出 M3(A,M1)、M5、校验 M4/M6。
public struct CarPlaySetupController {
    private let pin: String
    private let controllerID: Data
    private let controllerLTSK: Data
    private let controllerLTPK: Data
    private let client = SRP6aClient()

    public init(pin: String, controllerID: Data, controllerLTSK: Data, controllerLTPK: Data) {
        self.pin = pin
        self.controllerID = controllerID
        self.controllerLTSK = controllerLTSK
        self.controllerLTPK = controllerLTPK
    }

    public struct M3: Sendable {
        public let clientPublic: Data  // A
        public let clientProof: Data  // M1
        public let sessionKey: Data  // K（后续 M5 用）
    }

    /// 处理 M2（salt + B），算出 A、M1、会话密钥。
    public func respondM2(salt: Data, serverPublic: Data) -> M3 {
        let a = BigUInt(bigEndian: Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
        let result = client.compute(
            pin: pin, salt: salt, serverPublic: BigUInt(bigEndian: serverPublic), clientPrivate: a)
        return M3(
            clientPublic: result.clientPublic, clientProof: result.clientProof,
            sessionKey: result.sessionKey)
    }

    /// 产出 M5 的加密数据（控制端签名 + 加密）。
    public func makeM5(sessionKey: Data) throws -> Data {
        let setupKey = CarPlayCrypto.hkdfSHA512(
            ikm: sessionKey, salt: Data("Pair-Setup-Encrypt-Salt".utf8),
            info: Data("Pair-Setup-Encrypt-Info".utf8), count: 32)
        let controllerX = CarPlayCrypto.hkdfSHA512(
            ikm: sessionKey, salt: Data("Pair-Setup-Controller-Sign-Salt".utf8),
            info: Data("Pair-Setup-Controller-Sign-Info".utf8), count: 32)
        let sig = try CarPlayCrypto.ed25519Sign(
            privateKey: controllerLTSK, message: controllerX + controllerID + controllerLTPK)
        let subTLV = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.identifier, value: controllerID),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: controllerLTPK),
            TLV8.Item(type: PairingTLV.Kind.signature, value: sig),
        ])
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: setupKey, nonce: CarPlayVerifyCrypto.nonce("PS-Msg05"), aad: Data(), plaintext: subTLV)
        return sealed.ciphertext + sealed.tag
    }

    /// 校验 M6（配件签名），返回配件身份与公钥。
    public func verifyM6(sessionKey: Data, encrypted: Data) throws -> (
        accessoryID: Data, accessoryLTPK: Data
    ) {
        let setupKey = CarPlayCrypto.hkdfSHA512(
            ikm: sessionKey, salt: Data("Pair-Setup-Encrypt-Salt".utf8),
            info: Data("Pair-Setup-Encrypt-Info".utf8), count: 32)
        guard encrypted.count >= 16 else { throw ProtocolError.malformed("pair-setup M6 密文过短") }
        let plain = try CarPlayCrypto.chachaPolyOpen(
            key: setupKey, nonce: CarPlayVerifyCrypto.nonce("PS-Msg06"), aad: Data(),
            ciphertext: Data(encrypted.prefix(encrypted.count - 16)), tag: Data(encrypted.suffix(16)))
        let items = try TLV8.decode(plain)
        guard let accessoryID = TLV8.firstValue(PairingTLV.Kind.identifier, in: items),
            let accessoryLTPK = TLV8.firstValue(PairingTLV.Kind.publicKey, in: items),
            let sig = TLV8.firstValue(PairingTLV.Kind.signature, in: items)
        else { throw ProtocolError.malformed("pair-setup M6 缺字段") }
        let accessoryX = CarPlayCrypto.hkdfSHA512(
            ikm: sessionKey, salt: Data("Pair-Setup-Accessory-Sign-Salt".utf8),
            info: Data("Pair-Setup-Accessory-Sign-Info".utf8), count: 32)
        guard
            CarPlayCrypto.ed25519Verify(
                publicKey: accessoryLTPK, message: accessoryX + accessoryID + accessoryLTPK,
                signature: sig)
        else { throw ProtocolError.authenticationFailed("配件签名无效") }
        return (accessoryID, accessoryLTPK)
    }
}
