import CastLinkCore
import Foundation

/// 车机自定义数据（业务 `0x10600`，应答 `0x10601`）的信封：16 字节头 + 载荷，
/// `[0]subcommand(4) [4]channel(4) [8]request(4) [12]response(4)`，载荷按 `subcommand` 的 body 语义解释。
///
/// 16 字节头依次为命令类型、渠道号、请求序号（从 1 起自增）、应答序号。我们见过的一版车机每 2 秒发一包，
/// 命令类型 -2，载荷为 29 字节时间戳文本，应答序号为 0（别的版本没验过）。
///
/// **应答不看这个头**：车机发完同步等 `0x10601`，等不到 10 秒就拆会话，所以收到 `0x10600` 一律回
/// `0x10601`，哪怕载荷不足 16 字节、或者应答序号不为 0。这里的解析只用来认出「头里包着一个实体按键」。
public enum EasyConnExtended {
    public static let command: UInt32 = 0x0001_0600
    public static let replyCommand: UInt32 = 0x0001_0601

    public struct Envelope: Equatable, Sendable {
        public let subcommand: UInt32
        public let channel: UInt32
        public let request: UInt32
        public let response: UInt32
        public let payload: Data

        public var isRequest: Bool { response == 0 }

        public init(
            subcommand: UInt32, channel: UInt32 = 0, request: UInt32 = 0, response: UInt32 = 0,
            payload: Data = Data()
        ) {
            self.subcommand = subcommand
            self.channel = channel
            self.request = request
            self.response = response
            self.payload = payload
        }
    }

    public static func parse(_ body: Data) throws -> Envelope {
        guard body.count >= 16 else { throw ProtocolError.malformed("扩展协议头不足 16 字节") }
        return Envelope(
            subcommand: EasyConnFraming.readLE(body, 0),
            channel: EasyConnFraming.readLE(body, 4),
            request: EasyConnFraming.readLE(body, 8),
            response: EasyConnFraming.readLE(body, 12),
            payload: Data(body.dropFirst(16)))
    }

    public static func encode(_ envelope: Envelope) -> Data {
        EasyConnFraming.le(envelope.subcommand) + EasyConnFraming.le(envelope.channel)
            + EasyConnFraming.le(envelope.request) + EasyConnFraming.le(envelope.response)
            + envelope.payload
    }

    /// 车机每 2 秒发一包的那种「对时」数据的总长：16 字节头 + 29 字节时间文本。
    public static let timeSyncLength = 45

    /// 这一包是不是车机的「对时」数据：正好 45 字节，头后面是形如 `2027-01-15 08:00:00.123456789`
    /// 的时间文本（年份以 20 开头，秒后面 9 位小数）。
    ///
    /// 这一种的应答要把请求体**原样带回**（别的 `0x10600` 回空体）：我们见过的一版车机不看应答体，带不带都一样；
    /// 别的版本要是拿带回来的时间算来回用了多久，带回去才对。头里的四个字段不看——认的是长度和时间文本。
    public static func isTimeSync(_ body: Data) -> Bool {
        guard body.count == timeSyncLength else { return false }
        // 头 16 字节之后的 29 字节。`D` 是一位数字，其余是原样的字符。
        let pattern = [UInt8]("20DD-DD-DD DD:DD:DD.DDDDDDDDD".utf8)
        for (byte, expected) in zip(body.dropFirst(16), pattern) {
            if expected == UInt8(ascii: "D") {
                guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return false }
            } else if byte != expected {
                return false
            }
        }
        return true
    }
}
