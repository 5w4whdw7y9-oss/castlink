import CastLinkCore
import Foundation

/// iAP2 链路层分帧（纯函数式，无 I/O），用于承载无线 CarPlay 控制消息。
///
/// 包布局：
/// ```
/// [0xFF][0x5A][packetLength:2 大端][control:1][headerChecksum:1][payload…][payloadChecksum:1]
/// ```
/// - `packetLength` = 整包字节数（含 2 个同步字、6 字节头、载荷、1 字节载荷校验）。
/// - `headerChecksum` 使前 6 个头字节之和 ≡ 0 (mod 256)。
/// - `payloadChecksum` 使全部载荷字节之和 ≡ 0 (mod 256)（即二补）。
public enum IAP2Frame {
    public static let sync: [UInt8] = [0xFF, 0x5A]
    static let headerSize = 6  // sync(2) + length(2) + control(1) + headerChecksum(1)

    public struct Packet: Equatable, Sendable {
        public let control: UInt8
        public let payload: Data
        public init(control: UInt8, payload: Data) {
            self.control = control
            self.payload = payload
        }
    }

    /// 二补校验和：使 `sum(bytes) + checksum ≡ 0 (mod 256)`。
    static func checksum<S: Sequence>(_ bytes: S) -> UInt8 where S.Element == UInt8 {
        let sum = bytes.reduce(0) { ($0 &+ Int($1)) & 0xFF }
        return UInt8((256 - sum) & 0xFF)
    }

    public static func encode(_ packet: Packet) -> Data {
        let total = headerSize + packet.payload.count + 1
        let lenHi = UInt8((total >> 8) & 0xFF)
        let lenLo = UInt8(total & 0xFF)
        let headerNoChecksum: [UInt8] = [sync[0], sync[1], lenHi, lenLo, packet.control]
        var out = Data(headerNoChecksum)
        out.append(checksum(headerNoChecksum))
        out.append(packet.payload)
        out.append(checksum(packet.payload))
        return out
    }

    public static func encode(control: UInt8, payload: Data) -> Data {
        encode(Packet(control: control, payload: payload))
    }

    /// 解析单个 iAP2 包；同步字/长度/校验和错误均抛 `ProtocolError`。
    public static func decode(_ data: Data) throws -> Packet {
        guard data.count >= headerSize + 1 else { throw ProtocolError.malformed("iAP2 包过短") }
        let base = data.startIndex
        guard data[base] == sync[0], data[base + 1] == sync[1] else {
            throw ProtocolError.malformed("iAP2 同步字错误")
        }
        let total = (Int(data[base + 2]) << 8) | Int(data[base + 3])
        guard total == data.count else {
            throw ProtocolError.malformed("iAP2 长度不符：声明 \(total) 实际 \(data.count)")
        }
        let header = data[base..<base + 5]
        guard checksum(header) == data[base + 5] else {
            throw ProtocolError.malformed("iAP2 头校验和错误")
        }
        let payload = Data(data[(base + headerSize)..<(data.endIndex - 1)])
        guard checksum(payload) == data[data.endIndex - 1] else {
            throw ProtocolError.malformed("iAP2 载荷校验和错误")
        }
        return Packet(control: data[base + 4], payload: payload)
    }
}
