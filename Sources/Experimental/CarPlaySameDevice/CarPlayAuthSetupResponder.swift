import CarPlayCrypto
import Foundation

/// RTSP `POST /auth-setup`（MFiSAP v1）纯 Swift 应答器。
///
/// 职责与安全边界：
/// - 只负责协议报文的解析与封装：校验 33 字节请求（`[0x01][peerX25519Pub:32]`）、生成临时
/// X25519 密钥协商共享密钥、派生 `AES-KEY`/`AES-IV` 与 `SHA256(accPub || peerPub)` 挑战摘要、
/// 用 AES-128-CTR 加密签名并输出 `[accPub:32][certLen:4 BE][cert][encSigLen:4 BE][encSig]`；
/// - 证书链读取与 ECDSA 签名完全委托给注入的 `CarPlayAuthSigner` 端口，本层**绝不触碰证书文件或私钥**；
/// - 所有错误均为强类型固定枚举（`Failure` 遵循 `IAP2TransportErrorCoded`），绝不向诊断暴露任何
/// 底层自由文本、证书内容、私钥或请求体字节。
public struct CarPlayAuthSetupResponder: Sendable {
    public static let expectedRequestLength = 33
    public static let supportedVersion: UInt8 = 0x01

    public enum Failure: IAP2TransportErrorCoded, Sendable, Equatable {
        case invalidLength(Int)
        case unsupportedVersion(UInt8)
        case invalidPeerKey
        case zeroSharedSecret
        case certificateUnavailable
        case signingFailed
        case cipherFailed

        public var diagnosticCode: String {
            switch self {
            case .invalidLength: return "auth_setup.invalid_length"
            case .unsupportedVersion: return "auth_setup.unsupported_version"
            case .invalidPeerKey: return "auth_setup.invalid_peer_key"
            case .zeroSharedSecret: return "auth_setup.zero_shared_secret"
            case .certificateUnavailable: return "auth_setup.cert_unavailable"
            case .signingFailed: return "auth_setup.signing_failed"
            case .cipherFailed: return "auth_setup.cipher_failed"
            }
        }
    }

    private let signer: any CarPlayAuthSigner
    private let generateEphemeral: @Sendable () -> (privateKey: Data, publicKey: Data)

    public init(
        signer: any CarPlayAuthSigner,
        generateEphemeral: @escaping @Sendable () -> (privateKey: Data, publicKey: Data) =
            CarPlayCrypto.generateX25519
    ) {
        self.signer = signer
        self.generateEphemeral = generateEphemeral
    }

    /// 便捷回调，可直接传给 `CarPlaySameDeviceSource(..., authSetup: responder.handler)`。
    public var handler: @Sendable (Data) throws -> Data {
        { [self] request in
            try self.respond(to: request)
        }
    }

    /// 处理一条 `POST /auth-setup` 请求体，返回应答体。
    public func respond(to request: Data) throws -> Data {
        guard request.count == Self.expectedRequestLength else {
            throw Failure.invalidLength(request.count)
        }
        let version = request[request.startIndex]
        guard version == Self.supportedVersion else {
            throw Failure.unsupportedVersion(version)
        }

        let peerPublicKey = Data(request.dropFirst())
        let ephemeral = generateEphemeral()
        guard ephemeral.publicKey.count == 32, ephemeral.privateKey.count == 32 else {
            throw Failure.cipherFailed
        }

        let sharedSecret: Data
        do {
            sharedSecret = try CarPlayCrypto.x25519(
                privateKey: ephemeral.privateKey, peerPublicKey: peerPublicKey)
        } catch {
            throw Failure.invalidPeerKey
        }
        guard sharedSecret.contains(where: { $0 != 0 }) else {
            throw Failure.zeroSharedSecret
        }

        let aesKey = Data(CarPlayCrypto.sha1(Data("AES-KEY".utf8) + sharedSecret).prefix(16))
        let aesIV = Data(CarPlayCrypto.sha1(Data("AES-IV".utf8) + sharedSecret).prefix(16))
        let challengeDigest = CarPlayCrypto.sha256(ephemeral.publicKey + peerPublicKey)

        let signature: Data
        do {
            signature = try signer.sign(challenge: challengeDigest)
        } catch {
            throw Failure.signingFailed
        }

        let certificateChain: Data
        do {
            certificateChain = try signer.certificateChain()
        } catch {
            throw Failure.certificateUnavailable
        }

        let encryptedSignature: Data
        do {
            encryptedSignature = try CarPlayCrypto.aes128CTR(
                key: aesKey, iv: aesIV, data: signature)
        } catch {
            throw Failure.cipherFailed
        }

        var response = Data(capacity: 32 + 4 + certificateChain.count + 4 + encryptedSignature.count)
        response.append(ephemeral.publicKey)
        appendBE32(UInt32(certificateChain.count), to: &response)
        response.append(certificateChain)
        appendBE32(UInt32(encryptedSignature.count), to: &response)
        response.append(encryptedSignature)
        return response
    }

    private func appendBE32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
