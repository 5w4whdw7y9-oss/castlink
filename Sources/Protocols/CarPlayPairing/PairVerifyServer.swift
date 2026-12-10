import CastLinkCore
import Foundation
import TLV8

/// pair-verify 所需加密操作端口（Curve25519 ECDH + HKDF + 签名/ChaChaPoly；
/// 真实实现用 swift-crypto，测试用 mock）。状态机只管 M1–M4 时序与 TLV 组装。
public protocol PairVerifyCrypto: Sendable {
    /// M1→M2：收到控制端临时公钥，返回配件临时公钥与加密的证明数据。
    func respond(controllerPublicKey: Data) throws -> (accessoryPublicKey: Data, encrypted: Data)
    /// M3→M4：校验控制端加密证明；失败抛错。
    func verify(encrypted: Data) throws
}

/// CarPlay/AirPlay pair-verify 的**配件（服务端）**侧状态机（配对完成后的会话建立）。
/// 纯时序：M1(PublicKey)→M2(PublicKey+EncryptedData)→M3(EncryptedData)→M4(成功/错误)。
///
/// 第 1 步什么时候来都从头开始，参考实现也是这样。要防的情形：
/// 手机带着旧记录先来验证、没过，在同一条连接上重新配对，再来验证——第二次的第 1 步不收，这条连接就废了。
/// 真手机是不是这样走没有实测过。
public struct PairVerifyServer {
    public enum Stage: Equatable, Sendable {
        case expectM1, expectM3, completed, failed
    }

    public private(set) var stage: Stage = .expectM1
    private let crypto: any PairVerifyCrypto

    public init(crypto: any PairVerifyCrypto) {
        self.crypto = crypto
    }

    public mutating func step(_ incoming: Data) -> Data {
        guard let items = try? TLV8.decode(incoming),
            let stateValue = TLV8.firstValue(PairingTLV.Kind.state, in: items)?.first
        else {
            return fail(PairingTLV.PairError.unknown)
        }
        switch (stage, stateValue) {
        case (_, PairingTLV.State.m1):
            stage = .expectM1
            return handleM1(items)
        case (.expectM3, PairingTLV.State.m3):
            return handleM3(items)
        default:
            return fail(PairingTLV.PairError.unknown)
        }
    }

    private mutating func handleM1(_ items: [TLV8.Item]) -> Data {
        guard let controllerKey = TLV8.firstValue(PairingTLV.Kind.publicKey, in: items) else {
            return fail(PairingTLV.PairError.unknown)
        }
        guard let result = try? crypto.respond(controllerPublicKey: controllerKey) else {
            return fail(PairingTLV.PairError.authentication)
        }
        stage = .expectM3
        return TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m2])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: result.accessoryPublicKey),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: result.encrypted),
        ])
    }

    private mutating func handleM3(_ items: [TLV8.Item]) -> Data {
        guard let encrypted = TLV8.firstValue(PairingTLV.Kind.encryptedData, in: items) else {
            return fail(PairingTLV.PairError.unknown)
        }
        guard (try? crypto.verify(encrypted: encrypted)) != nil else {
            return fail(PairingTLV.PairError.authentication)
        }
        stage = .completed
        return TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m4]))
        ])
    }

    private mutating func fail(_ error: UInt8) -> Data {
        let state = stage == .expectM3 ? PairingTLV.State.m4 : PairingTLV.State.m2
        stage = .failed
        return TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([state])),
            TLV8.Item(type: PairingTLV.Kind.error, value: Data([error])),
        ])
    }
}
