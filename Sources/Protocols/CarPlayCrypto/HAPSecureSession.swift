import CastLinkCore
import Foundation

/// 配对完成后的加密会话通道（HAP secure session）。CarPlay/AirPlay 控制通道在 pair-verify 后用它。
/// 帧格式（HAP 规范）：`[2 字节小端长度 L（同时作 AAD）] + [L 字节密文] + [16 字节 tag]`，
/// ChaCha20-Poly1305，nonce = 4 个零字节 + 8 字节小端递增计数器，收发各一套密钥与计数器。
/// 密钥由配对会话密钥经 HKDF 派生（标签因上层而异，这里把密钥作为输入，便于复用与测试）。
public final class HAPSecureSession: @unchecked Sendable {
    private let sendKey: Data
    private let recvKey: Data
    private var sendCounter: UInt64 = 0
    private var recvCounter: UInt64 = 0
    private var inbound = Data()
    /// 收的一侧出过错：之后一律不再收（参考实现也是这样，出错就把缓冲清掉、这条通道作废）。
    private var failed = false

    public init(sendKey: Data, recvKey: Data) {
        self.sendKey = sendKey
        self.recvKey = recvKey
    }

    /// 两个计数从给定的值数起。只给用例用（核「计数到头就不再用」），对外的入口都从 0 数起。
    init(sendKey: Data, recvKey: Data, sendCounter: UInt64, recvCounter: UInt64) {
        self.sendKey = sendKey
        self.recvKey = recvKey
        self.sendCounter = sendCounter
        self.recvCounter = recvCounter
    }

    static let maxFrame = 0xFFFF
    static let maxInbound = 4 * 1024 * 1024

    private static func nonce(_ counter: UInt64) -> Data {
        var n = Data(repeating: 0, count: 4)
        for i in 0..<8 { n.append(UInt8((counter >> (8 * i)) & 0xFF)) }
        return n
    }

    private static func lengthLE(_ length: Int) -> Data {
        Data([UInt8(length & 0xFF), UInt8((length >> 8) & 0xFF)])
    }

    /// 加密一个消息成一帧（消息长度上限 65535）。
    public func encrypt(_ message: Data) throws -> Data {
        guard message.count <= Self.maxFrame else { throw ProtocolError.limitExceeded("HAP 帧") }
        // 计数到头了就不再加密：再数下去会绕回 0，同一把密钥下同一个随机数就用了第二次。
        guard sendCounter < UInt64.max else { throw ProtocolError.limitExceeded("HAP 发送计数") }
        let aad = Self.lengthLE(message.count)
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: sendKey, nonce: Self.nonce(sendCounter), aad: aad, plaintext: message)
        sendCounter += 1
        return aad + sealed.ciphertext + sealed.tag
    }

    /// 往入站缓冲追加字节，解出所有已完整到达的消息（支持粘包/半包）。
    /// 出过一次错（校验不过、缓冲超限、计数到头）之后这条通道就作废了：缓冲清掉，再来的一律报已关闭。
    public func pushInbound(_ data: Data) throws -> [Data] {
        guard !failed else { throw ProtocolError.closed }
        do {
            return try drain(data)
        } catch {
            failed = true
            inbound = Data()
            throw error
        }
    }

    private func drain(_ data: Data) throws -> [Data] {
        guard inbound.count + data.count <= Self.maxInbound else {
            throw ProtocolError.limitExceeded("HAP 入站缓冲")
        }
        inbound.append(data)
        var messages: [Data] = []
        // 一帧一帧往后走，走完再把读过的那一段一次去掉：粘在一起的帧再多也只挪一次。
        var cursor = inbound.startIndex
        while inbound.endIndex - cursor >= 2 {
            let length = Int(inbound[cursor]) | (Int(inbound[cursor + 1]) << 8)
            let total = 2 + length + 16
            guard inbound.endIndex - cursor >= total else { break }
            guard recvCounter < UInt64.max else { throw ProtocolError.limitExceeded("HAP 接收计数") }
            let plain = try CarPlayCrypto.chachaPolyOpen(
                key: recvKey, nonce: Self.nonce(recvCounter), aad: inbound[cursor..<cursor + 2],
                ciphertext: inbound[cursor + 2..<cursor + 2 + length],
                tag: inbound[cursor + 2 + length..<cursor + total])
            recvCounter += 1
            messages.append(plain)
            cursor += total
        }
        if cursor > inbound.startIndex { inbound = Data(inbound[cursor...]) }
        return messages
    }
}
