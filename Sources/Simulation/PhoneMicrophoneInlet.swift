import CarPlayCrypto
import CastLinkCore
import Foundation

/// 手机收麦克风声音的那一头（车 → 手机）：拆包、解密。真手机自己做这件事；这里给仿真里的手机和用例用，
/// 好核对接收端送出去的东西手机拆得开、先后和时刻是对的。
///
/// 包的样子和下行的声音包一样：`[0]=0x80 [1]载荷类型 [2..4)序号 [4..8)时刻 [8..12)SSRC | 密文 | 标签(16) |
/// 计数器(8，小端)`，附加认证数据是 `[4..12)`。和下行不同的两处：密钥从 "DataStream-Input-Encryption-Key"
/// 派生（盐还是 "DataStream-Salt{流号}"）；序号、时刻、计数器是上行自己的一套，都从 0 起。
public struct PhoneMicrophoneInlet: Sendable {
    public struct Packet: Sendable, Equatable {
        public let payloadType: UInt8
        public let sequence: UInt16
        /// 这一包头一个采样的时刻，单位是采样数。
        public let timestamp: UInt32
        /// 包尾的计数器。
        public let counter: UInt64
        /// 解出来的声音，线上的样子：PCM 是 16 位大端。
        public let payload: Data

        /// 把线上的 16 位大端 PCM 换回小端（交给接收端时的样子）。
        public var littleEndianPCM: Data {
            var swapped = Data(capacity: payload.count)
            var index = payload.startIndex
            while index + 1 < payload.endIndex {
                swapped.append(payload[index + 1])
                swapped.append(payload[index])
                index += 2
            }
            return swapped
        }
    }

    private let key: Data

    public init(sharedSecret: Data, connectionID: UInt64) {
        key = CarPlayCrypto.hkdfSHA512(
            ikm: sharedSecret, salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Input-Encryption-Key".utf8), count: 32)
    }

    /// 拆一包。头不对、认证不过（密钥不对、被改过）都抛错。
    public func open(_ packet: Data) throws -> Packet {
        guard (36...65507).contains(packet.count), packet[packet.startIndex] == 0x80 else {
            throw ProtocolError.malformed("麦克风包的头不对")
        }
        let base = packet.startIndex
        let shortNonce = Data(packet.suffix(8))
        let payload = try CarPlayCrypto.chachaPolyOpen(
            key: key, nonce: Data(count: 4) + shortNonce, aad: packet[(base + 4)..<(base + 12)],
            ciphertext: packet.dropFirst(12).dropLast(24), tag: packet.dropLast(8).suffix(16))
        let counter = (0..<8).reduce(UInt64(0)) {
            $0 | (UInt64(shortNonce[shortNonce.startIndex + $1]) << ($1 * 8))
        }
        let timestamp = (0..<4).reduce(UInt32(0)) { ($0 << 8) | UInt32(packet[base + 4 + $1]) }
        return Packet(
            payloadType: packet[base + 1],
            sequence: UInt16(packet[base + 2]) << 8 | UInt16(packet[base + 3]), timestamp: timestamp,
            counter: counter, payload: payload)
    }
}
