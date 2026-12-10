import CastLinkCore
import Foundation

/// CarLife 内容加密状态：密钥协商（RSA 包好的 AES-128 密钥）→ 98415 生效后，
/// 除版本协商消息（98305）与空载荷外，所有消息载荷 AES-128-ECB + PKCS#7。
public final class CarLifeContentCipher {
    public static let exemptMessageID = 98305

    /// 协商出的密钥展开成的 11 轮轮密钥（176 字节）；没协商过为 nil。
    private var schedule: [UInt8]?
    public private(set) var active = false

    public init() {}

    /// 安装协商出的 AES-128 密钥（加密尚未生效，等 98415）。加密生效之后不许再换。
    public func install(key: Data) throws {
        guard key.count == 16 else { throw ProtocolError.malformed("CarLife AES 密钥须 16 字节") }
        guard !active else { throw ProtocolError.malformed("加密已生效，不能再换密钥") }
        schedule = AES128.expandKey([UInt8](key))
    }

    /// 98415：加密生效。未协商过密钥时抛错。
    public func activate() throws {
        guard schedule != nil else { throw ProtocolError.malformed("未协商密钥就启用加密") }
        active = true
    }

    /// 这条消息的载荷要不要过加密：生效之后，除版本协商消息与空载荷之外都要。
    private func applies(to message: CarLifeMessage) -> [UInt8]? {
        guard active, message.id != Self.exemptMessageID, !message.payload.isEmpty else { return nil }
        return schedule
    }

    /// 出站：该加密的加密。不会失败。
    public func seal(_ message: CarLifeMessage) -> CarLifeMessage {
        guard let schedule = applies(to: message) else { return message }
        var result = message
        result.payload = AES128ECB.encrypt(message.payload, schedule: schedule)
        return result
    }

    /// 进站：该解密的解密。密文长度或填充不对时抛错。
    public func open(_ message: CarLifeMessage) throws -> CarLifeMessage {
        guard let schedule = applies(to: message) else { return message }
        var result = message
        result.payload = try AES128ECB.decrypt(message.payload, schedule: schedule)
        return result
    }

    public func transform(_ message: CarLifeMessage, encrypt: Bool) throws -> CarLifeMessage {
        encrypt ? seal(message) : try open(message)
    }
}
