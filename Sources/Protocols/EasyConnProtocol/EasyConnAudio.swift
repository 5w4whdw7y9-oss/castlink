import CastLinkCore
import Foundation

/// 亿连音频下行协议（手机→车机放音）。
///
/// 线格式：
/// - `AudioStart`（0x00020090）载荷是 **JSON**：`{type, sampleRate, channel, format}`；
/// - `AudioData` 载荷是**裸音频字节**，按 `type` 投递到车机对应混音队列。
public enum EasyConnAudio {
    public static let startCommand: UInt32 = 0x0002_0090
    // 手机→车的请求命令号是偶数（奇数号为对应回包）。
    public static let volumeCommand: UInt32 = 0x0002_00A0
    public static let stopCommand: UInt32 = 0x0002_00D0
    public static let interruptCommand: UInt32 = 0x0002_00E0

    /// 车机→手机的音频配置（C2P `0x10020`，body JSON `{autoChangeToBT,music,talkie,tts,vr}`）；
    /// 手机须回 `0x10021`，否则车机下载音频初始化会持续重试。
    public static let configCommand: UInt32 = 0x0001_0020
    public static let configReply: UInt32 = 0x0001_0021

    /// 请车机切换车机蓝牙音频通道（P2C `0x20210`，回执 `0x20211`）。
    /// 音乐走蓝牙通道时发出，默认载荷 `{"sendPlayEvent":false}`。
    public static let acquireBluetoothCommand: UInt32 = EasyConnCommand.P2C.acquireBluetooth
    public static let acquireBluetoothReply: UInt32 = EasyConnCommand.P2C.acquireBluetooth + 1

    public static func encodeAcquireBluetooth(sendPlayEvent: Bool = false) -> Data {
        Data(#"{"sendPlayEvent":\#(sendPlayEvent ? "true" : "false")}"#.utf8)
    }

    public static func parseAcquireBluetooth(_ body: Data) -> Bool? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let value = object["sendPlayEvent"]
        else { return nil }
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber {
            let d = number.doubleValue
            return d == 0 ? false : d == 1 ? true : nil
        }
        return nil
    }

    /// `0x10020` 里车机说的：每一类声音要不要经这条连接发给它，和「要不要自动切到蓝牙」。
    ///
    /// 五项都是可有可无的布尔值（也认 0 / 1）；没有、读不出的是 nil。缺省 `autoChangeToBT`
    /// 在不同车机上的默认行为未实测验证——这里照实留 nil，默认策略交由调用方决定。
    public struct Routing: Equatable, Sendable {
        public var tts: Bool?
        public var vr: Bool?
        public var talkie: Bool?
        public var music: Bool?
        public var autoChangeToBT: Bool?

        public init(_ body: Data) {
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            func flag(_ key: String) -> Bool? {
                guard let number = object[key] as? NSNumber else { return nil }
                let value = number.doubleValue
                return value == 0 ? false : value == 1 ? true : nil
            }
            tts = flag("tts")
            vr = flag("vr")
            talkie = flag("talkie")
            music = flag("music")
            autoChangeToBT = flag("autoChangeToBT")
        }

        /// 记录里的样子：`1` / `0`，没有的写 `-`。
        public var noteFields: KeyValuePairs<String, String> {
            func text(_ value: Bool?) -> String { value.map { $0 ? "1" : "0" } ?? "-" }
            return [
                "tts": text(tts), "vr": text(vr), "talkie": text(talkie), "music": text(music),
                "autoChangeToBT": text(autoChangeToBT),
            ]
        }
    }

    /// 16 位小端 PCM（S16_LE）在亿连协议里的枚举编码。AudioStart 的 `format` 字段必须发枚举值 **3**，
    /// 不能发位深 16，否则车机会判格式非法、拒绝建音轨导致无声。
    public static let formatS16LE = 3

    /// AudioData 业务命令族：`(cmd - 0x60000000) >> 4 ∈ 0..3` 映射为音频类型 1..4，车机不回包。
    public static let dataCommandBase: UInt32 = 0x6000_0000

    public static func dataCommand(for type: AudioType) -> UInt32 {
        dataCommandBase + (UInt32(type.rawValue - 1) << 4)
    }

    /// 从 AudioData 命令号解出音频类型；不在族内返回 nil。
    public static func audioType(forDataCommand command: UInt32) -> AudioType? {
        guard command >= dataCommandBase else { return nil }
        let sub = command - dataCommandBase
        guard sub & 0xF == 0, sub <= 0x30 else { return nil }
        return AudioType(rawValue: Int(sub >> 4) + 1)
    }

    /// 亿连音频类型枚举。
    public enum AudioType: Int, Sendable, CaseIterable {
        case tts = 1
        case vr = 2
        case talkie = 3
        case music = 4
    }

    /// `AudioStart` 的 JSON 协商参数。
    public struct StartConfig: Equatable, Sendable {
        public let type: AudioType
        public let sampleRate: Int
        public let channel: Int
        public let format: Int

        public init(type: AudioType, sampleRate: Int, channel: Int, format: Int) {
            self.type = type
            self.sampleRate = sampleRate
            self.channel = channel
            self.format = format
        }
    }

    /// 编码 `AudioStop`（`0x200D0`）的 JSON body：`{"type":N}`——告诉车机停哪一路混音队列。
    public static func encodeStop(_ type: AudioType) -> Data {
        Data("{\"type\":\(type.rawValue)}".utf8)
    }

    /// 解析 `AudioStop` 的 JSON body（`{"type":N}`），取出停的是哪种类型；读不出来返回 nil。
    public static func parseStop(_ body: Data) -> AudioType? {
        guard let object = try? JSONSerialization.jsonObject(with: body), let dict = object as? [String: Any],
            let raw = (dict["type"] as? Int) ?? (dict["type"] as? NSNumber)?.intValue
        else { return nil }
        return AudioType(rawValue: raw)
    }

    /// 编码 `AudioStart` 的 JSON body。字段顺序固定便于测试与抓包比对。
    public static func encodeStart(_ config: StartConfig) -> Data {
        let json =
            "{\"type\":\(config.type.rawValue),"
            + "\"sampleRate\":\(config.sampleRate),"
            + "\"channel\":\(config.channel),"
            + "\"format\":\(config.format)}"
        return Data(json.utf8)
    }

    /// 解析 `AudioStart` 的 JSON body；缺字段/类型非法/枚举越界均抛错（与车机一致：整包丢弃）。
    public static func parseStart(_ body: Data) throws -> StartConfig {
        guard
            let object = try? JSONSerialization.jsonObject(with: body),
            let dict = object as? [String: Any]
        else {
            throw ProtocolError.malformed("AudioStart 非法 JSON")
        }
        func intField(_ key: String) throws -> Int {
            guard let value = dict[key] as? Int else {
                // JSONSerialization 可能给 NSNumber，再试一次。
                if let number = dict[key] as? NSNumber { return number.intValue }
                throw ProtocolError.malformed("AudioStart 缺字段 \(key)")
            }
            return value
        }
        let rawType = try intField("type")
        guard let type = AudioType(rawValue: rawType) else {
            throw ProtocolError.malformed("AudioStart type 越界：\(rawType)")
        }
        let sampleRate = try intField("sampleRate")
        let channel = try intField("channel")
        let format = try intField("format")
        guard (8000...192_000).contains(sampleRate) else {
            throw ProtocolError.malformed("采样率不支持：\(sampleRate)")
        }
        guard (1...8).contains(channel) else {
            throw ProtocolError.malformed("声道数不支持：\(channel)")
        }
        return StartConfig(type: type, sampleRate: sampleRate, channel: channel, format: format)
    }
}
