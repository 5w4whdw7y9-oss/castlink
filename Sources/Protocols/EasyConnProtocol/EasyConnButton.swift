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
    /// 只发「按下、抬起」的车机（方向盘上的多媒体键常见）由 `PressDetector` 在抬起那一下补成一次点按，
    /// 到这里已经是点按。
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

    /// 多媒体键的报法归一：只发「按下、抬起」的车机，把抬起补成一次点按。
    ///
    /// 方向盘上的播放/切歌键，有的车机在「亿连」这条连接上只报按下与抬起，从不报点按。`inputEvent(from:)`
    /// 只认点按，于是这些键进来就被挡掉：声音走车机蓝牙音乐时它们根本不经过这条连接（车机本地就切了），
    /// 一改成声音随投屏，就变成「画面能点、方向盘切不了歌」。
    ///
    /// 这里按「这一次会话的报法」归一，两条路都只触发一次：
    /// - 只发按下、抬起的车机：抬起那一下补成一次点按（紧接着那一下真点按若来了，算重复，吃掉）。
    /// - 按下、抬起、点按三样都发的车机：抬起先触发，随后那一下点按被吃掉——和原来一样一次。
    /// - 只发点按的车机：按下、抬起都没有，点按照旧触发。
    ///
    /// 只管多媒体键（`codes`）：别的键（主页、返回、焦点旋钮、音量）维持原样，免得一次按键多触发一次。
    public struct PressDetector: Sendable {
        /// 归一的键：播放 4160、下一首 4161、上一首 4162、暂停 4163、停止 4164、播放/暂停切换 4167。
        public static let codes: Set<Int> = [4160, 4161, 4162, 4163, 4164, 4167]

        /// 抬起补出来的那一下之后，多久之内来的点按算同一次按键（三样都发的车机，点按紧跟抬起）。
        public static let duplicateWindow: Int64 = 800_000_000

        /// 这一下来算什么。
        public enum Decision: Equatable, Sendable {
            /// 触发一下：事件照旧交给 `inputEvent(from:)`。
            case trigger(Event)
            /// 按下攒着，等抬起（或者等这一次的点按）：这一下先不触发。
            case waiting
            /// 这一次按键已经算过了，或者抬起没等到按下：不触发。
            case duplicate
        }

        /// 按下过、还没抬起的键。
        private var pressed: Set<Int> = []
        /// 抬起补成点按的键 → 那一下的时刻（没有钟时为 nil）：紧接着跟来的点按算重复。
        private var convertedAt: [Int: Int64?] = [:]

        public init() {}

        /// 车机报来一个按键，问它算哪一下。`nanos` 是此刻的单调时刻；没有钟时「点按算重复」只认一次，
        /// 不看间隔。
        public mutating func decide(_ event: Event, atNanos nanos: Int64? = nil) -> Decision {
            guard Self.codes.contains(event.code) else { return .trigger(event) }
            switch event.type {
            case .down:
                // 新的一次按下：上一次留下的「点按算重复」作废（抬起那一下会重新补）。
                convertedAt[event.code] = nil
                pressed.insert(event.code)
                return .waiting
            case .up:
                guard pressed.remove(event.code) != nil else { return .duplicate }
                convertedAt[event.code] = .some(nanos)
                return .trigger(Event(code: event.code, type: .click, channel: event.channel))
            case .longPress:
                // 长按自己触发；这一次的抬起不再补。
                pressed.remove(event.code)
                return .trigger(event)
            case .click:
                // 点按已经把这一次按下说完了：随后若还有一下抬起，不再补。
                pressed.remove(event.code)
                guard let converted = convertedAt[event.code] else { return .trigger(event) }
                convertedAt[event.code] = nil
                if let converted, let nanos {
                    let duplicate = nanos >= converted && nanos - converted <= Self.duplicateWindow
                    return duplicate ? .duplicate : .trigger(event)
                }
                // 没有钟，或者补的时候就没有钟：只认「后面这一下」是重复。
                return .duplicate
            case .doubleClick:
                // 双击不触发（和原来一样：只认点按和长按）。
                return .duplicate
            }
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
