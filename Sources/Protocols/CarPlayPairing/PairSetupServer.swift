import CastLinkCore
import Foundation
import TLV8

/// 配对所需的加密操作端口（SRP/签名/加密的细节由实现提供；真实实现用 swift-crypto，
/// 测试用确定性 mock）。状态机本身不碰密码学，只管 M1–M6 时序与 TLV 组装。
public protocol PairSetupCrypto: Sendable {
    /// M1→M2：生成盐与服务端 SRP 公钥（B）。
    func begin() throws -> (salt: Data, serverPublicKey: Data)
    /// M3→M4：校验客户端公钥（A）与证明；成功返回服务端证明，失败抛错。
    func verifyClient(publicKey: Data, proof: Data) throws -> Data
    /// M5→M6：解密客户端交换数据、校验签名，返回要回给客户端的加密数据；失败抛错。
    func exchange(encrypted: Data) throws -> Data
}

/// CarPlay/AirPlay pair-setup 的**配件（服务端）**侧状态机。
/// 纯时序逻辑：校验进来的 `State` 是否符合预期、调用 crypto 端口、组装带正确 `State` 的回包；
/// 任意一步失败都回一个 `State + Error` 的 TLV 并转入失败态。
///
/// 第 1 步什么时候来都从头开始（半路、失败之后、已经配完之后都一样）。出错时我们回错误码、连接留着；
/// 手机要是就在这条连接上重来，不收的话这条连接上再也配不成。参考实现是出错就断开、让手机重连后从头来，
/// 我们留着连接，所以要在原地收下重来的第 1 步。
public struct PairSetupServer {
    public enum Stage: Equatable, Sendable {
        case expectM1, expectM3, expectM5, completed, failed
    }

    public private(set) var stage: Stage = .expectM1
    private let crypto: any PairSetupCrypto

    public init(crypto: any PairSetupCrypto) {
        self.crypto = crypto
    }

    /// 处理一条进来的配对 TLV，返回要发回去的 TLV。非法/失败时返回携带 `Error` 的 TLV（不抛）。
    public mutating func step(_ incoming: Data) -> Data {
        guard let items = try? TLV8.decode(incoming),
            let stateValue = TLV8.firstValue(PairingTLV.Kind.state, in: items)?.first
        else {
            return fail(PairingTLV.PairError.unknown)
        }
        switch (stage, stateValue) {
        case (_, PairingTLV.State.m1):
            stage = .expectM1
            return handleM1()
        case (.expectM3, PairingTLV.State.m3):
            return handleM3(items)
        case (.expectM5, PairingTLV.State.m5):
            return handleM5(items)
        default:
            return fail(PairingTLV.PairError.unknown)  // 乱序或非法状态
        }
    }

    // MARK: - 各步

    private mutating func handleM1() -> Data {
        guard let material = try? crypto.begin() else { return fail(PairingTLV.PairError.unavailable) }
        stage = .expectM3
        return TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m2])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: material.serverPublicKey),
            TLV8.Item(type: PairingTLV.Kind.salt, value: material.salt),
        ])
    }

    private mutating func handleM3(_ items: [TLV8.Item]) -> Data {
        guard let publicKey = TLV8.firstValue(PairingTLV.Kind.publicKey, in: items),
            let proof = TLV8.firstValue(PairingTLV.Kind.proof, in: items)
        else { return fail(PairingTLV.PairError.unknown) }
        guard let serverProof = try? crypto.verifyClient(publicKey: publicKey, proof: proof) else {
            return fail(PairingTLV.PairError.authentication)
        }
        stage = .expectM5
        return TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m4])),
            TLV8.Item(type: PairingTLV.Kind.proof, value: serverProof),
        ])
    }

    private mutating func handleM5(_ items: [TLV8.Item]) -> Data {
        guard let encrypted = TLV8.firstValue(PairingTLV.Kind.encryptedData, in: items) else {
            return fail(PairingTLV.PairError.unknown)
        }
        guard let response = try? crypto.exchange(encrypted: encrypted) else {
            return fail(PairingTLV.PairError.authentication)
        }
        stage = .completed
        return TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m6])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: response),
        ])
    }

    private mutating func fail(_ error: UInt8) -> Data {
        // 错误回包的 State 回显「当前期望阶段对应的偶数步」，Apple 实现里带 State + Error。
        let state = failState()
        stage = .failed
        return TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([state])),
            TLV8.Item(type: PairingTLV.Kind.error, value: Data([error])),
        ])
    }

    private func failState() -> UInt8 {
        switch stage {
        case .expectM1: return PairingTLV.State.m2
        case .expectM3: return PairingTLV.State.m4
        case .expectM5: return PairingTLV.State.m6
        default: return PairingTLV.State.m2
        }
    }
}
