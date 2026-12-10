import CastLinkCore
import Foundation

/// 车机实体按键事件（业务 `0x10350`，应答 `0x10351`）。
/// body 为 JSON `{code, type, channel}`；
/// type 取值：0=抬起、1=按下、2=点按、3=双击、4=长按。
/// 常见按键码：焦点 4353..4358、确认 4359、返回 4224 / 4610、主页 4609、菜单 4608、
/// 播放 4160、下一首 4161、上一首 4162、暂停 4163、停止 4164、播放暂停 4167、音量± 4176/4177、
/// 导航 4128、语音助手 4144。
public enum EasyConnButton {
    public static let command: UInt32 = 0x0001_0350
    public static let replyCommand: UInt32 = 0x0001_0351

    public enum EventType: Int, Sendable, Equatable {
        case up = 0
        case down = 1
        case click = 2
        case doubleClick = 3
        case longPress = 4
    }

    public struct Event: Equatable, Sendable {
        public let code: Int
        public let type: EventType
        public let channel: Int?
    }

    public static func parse(_ body: Data) throws -> Event {
        guard let object = try? JSONSerialization.jsonObject(with: body),
            let dict = object as? [String: Any],
            let code = (dict["code"] as? NSNumber)?.intValue,
            let rawType = (dict["type"] as? NSNumber)?.intValue,
            let type = EventType(rawValue: rawType)
        else {
            throw ProtocolError.malformed("btnEvent JSON 非法")
        }
        return Event(code: code, type: type, channel: (dict["channel"] as? NSNumber)?.intValue)
    }

    /// 映射到统一输入事件。**只认点按和长按**：按下、抬起、双击都不触发。
    ///
    /// 若按下也触发，车机一次按键依次发「按下、抬起、点按」时会重复触发两次（切两首歌、确认两次）。
    /// 返回 nil = 这一种不触发，或者这个键没有对应的语义（导航键等）；调用方照常应答即可。
    public static func inputEvent(from event: Event) -> InputEvent? {
        guard event.type == .click || event.type == .longPress else { return nil }
        switch event.code {
        case 4353: return .rotary(RotaryEvent(.stepCCW))  // 焦点向后
        case 4354: return .rotary(RotaryEvent(.stepCW))  // 焦点向前
        case 4355: return .key(KeyEvent(.left))
        case 4356: return .key(KeyEvent(.right))
        case 4357: return .key(KeyEvent(.up))
        case 4358: return .key(KeyEvent(.down))
        case 4359: return .rotary(RotaryEvent(.press))  // 确认
        case 4224: return .key(KeyEvent(.back))
        case 4160: return .key(KeyEvent(.play))
        case 4161: return .key(KeyEvent(.next))
        case 4162: return .key(KeyEvent(.previous))
        case 4163: return .key(KeyEvent(.pause))
        case 4164: return .key(KeyEvent(.stop))
        case 4167: return .key(KeyEvent(.playPause))  // 播放/暂停合并键，送切换而非纯播放
        case 4176: return .key(KeyEvent(.volumeUp))
        case 4177: return .key(KeyEvent(.volumeDown))
        case 4144: return .siri(SiriEvent(.invoke))  // 语音助手
        case 4608: return .key(KeyEvent(.menu))
        case 4609: return .key(KeyEvent(.home))
        case 4610: return .key(KeyEvent(.back))
        default: return nil
        }
    }

    /// 切歌和播放/暂停切换三个键（下一首 4161、上一首 4162、播放/暂停 4167）：同一个键 500 毫秒之内
    /// 又来一次的不算，防车机一次按下报两回（实车上没见到过，先防着）。
    public struct Debounce: Sendable {
        public static let interval: Int64 = 500_000_000
        public static let codes: Set<Int> = [4161, 4162, 4167]

        private var lastAccepted: [Int: Int64] = [:]

        public init() {}

        /// 这一下算不算数。`nanos` 是此刻的单调时刻。不在 `codes` 里的键都算数。
        public mutating func admits(_ event: Event, atNanos nanos: Int64) -> Bool {
            guard Self.codes.contains(event.code) else { return true }
            if let last = lastAccepted[event.code], nanos - last < Self.interval, nanos >= last {
                return false
            }
            lastAccepted[event.code] = nanos
            return true
        }
    }
}
