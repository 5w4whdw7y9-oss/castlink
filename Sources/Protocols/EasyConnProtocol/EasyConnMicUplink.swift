import CastLinkCore
import Foundation

/// 亿连「车麦上行」（Siri / 蓝牙通话语音回传）。方向：手机请求车机录车载麦克风，车机把录音回传手机。
///
/// 线格式：
/// - 开始：手机→车 `0x200F0`，body = UTF-8 JSON `{"sampleRate":int,"channel":int,"format":int}`，回执 `0x200F1`。
///   三键缺一或非整数时车机丢弃请求、不启动录音。
/// - 上行音频：车→手机 `0x10060`，body = **裸 PCM 字节**（按协商的 format/channel/sampleRate）。
/// - 停止：手机→车 `0x20100`，回执 `0x20101`，无 body。
///
/// 枚举值对应车机音频声道与采样格式定义。
public enum EasyConnMicUplink {
    /// 开始录车麦（手机→车）。
    public static let startCommand = EasyConnCommand.P2C.carRecordStart  // 0x200F0
    /// 开始回执（车→手机）。
    public static let startReplyCommand: UInt32 = 0x0002_00F1
    /// 停止录车麦（手机→车）。
    public static let stopCommand = EasyConnCommand.P2C.carRecordStop  // 0x20100
    /// 停止回执（车→手机）。
    public static let stopReplyCommand: UInt32 = 0x0002_0101
    /// 车麦音频上行（车→手机，裸 PCM）。
    public static let audioDataCommand = EasyConnCommand.C2P.carRecordData  // 0x10060
    /// 上行音频的回执（手机→车，无 body）。车机每发一包都同步等它，等不到 10 秒就拆会话。
    public static let audioDataReply: UInt32 = 0x0001_0061

    /// 声道编码。
    public enum Channel: Int, Sendable {
        case mono = 1
        case stereo = 2
    }

    /// 采样格式编码（序号即协议字段值）。车麦常用 `s16le`。
    public enum Format: Int, Sendable {
        case u8 = 0
        case s8 = 1
        case u16le = 2
        case s16le = 3
        case u16be = 4
        case s16be = 5
        case u24le = 6
        case s24le = 7
        case u24be = 8
        case s24be = 9
        case u32le = 10
        case s32le = 11
    }

    /// 录音配置。
    public struct StartConfig: Equatable, Sendable {
        public let sampleRate: Int
        public let channel: Int
        public let format: Int
        public init(sampleRate: Int, channel: Int, format: Int) {
            self.sampleRate = sampleRate
            self.channel = channel
            self.format = format
        }
        /// 便捷构造（枚举入参）。
        public init(sampleRate: Int, channel: Channel = .mono, format: Format = .s16le) {
            self.init(sampleRate: sampleRate, channel: channel.rawValue, format: format.rawValue)
        }
    }

    /// 编码 `0x200F0` 的 config body（JSON）。键序用 `.sortedKeys` 产出确定字节。
    public static func encodeStartConfig(_ config: StartConfig) -> Data {
        let object: [String: Any] = [
            "sampleRate": config.sampleRate,
            "channel": config.channel,
            "format": config.format,
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    /// 解析车麦启动配置：三键必须齐全且为 int，否则判为非法。
    public static func decodeStartConfig(_ body: Data) throws -> StartConfig {
        guard let object = try? JSONSerialization.jsonObject(with: body),
            let root = object as? [String: Any]
        else {
            throw ProtocolError.malformed("车麦 config 非合法 JSON 对象")
        }
        guard let sampleRate = Self.int(root, "sampleRate"),
            let channel = Self.int(root, "channel"),
            let format = Self.int(root, "format")
        else {
            throw ProtocolError.malformed("车麦 config 缺键或类型非 int")
        }
        return StartConfig(sampleRate: sampleRate, channel: channel, format: format)
    }

    private static func int(_ root: [String: Any], _ key: String) -> Int? {
        switch root[key] {
        case let number as NSNumber: return number.intValue
        case let value as Int: return value
        default: return nil
        }
    }
}
