import Foundation

/// 一条会话里触控这一路的总账（`easyconn.touch.totals`，收场时记一笔）。**只有次数，没有坐标。**
///
/// 车机要是发来的包我们读不了、或者读了却没往上送，原来哪里都不留痕迹——用户
/// 点了屏幕没反应，记录里是空的。这一笔分得出是车机压根没发、包的样子不对、还是被哪一道规矩挡了。
struct TouchTally: Equatable, Sendable {
    /// 一个包怎么了。
    enum Outcome: String, Sendable {
        /// 往上送了：按下、移动、抬起。
        case down, move, up
        /// 画面尺寸还没谈好，换算不了位置。
        case unplaced
        /// 手指编号不在 0–9。
        case badSlot
        /// 没按下过就来的移动或抬起（也包括换了视图、被我们放开之后那根手指后面的）。
        case orphan
        /// 系统按键：认得的往上送了；不认得的没送。
        case key, unknownKey
        /// 包不够 10 字节；或者够长但类型不是按下、移动、抬起、按键。
        case tooShort, unknownType
    }

    /// 控制口上 `0x20` 的包一共几个；业务口上旧式触控包（`0x40010`）几个。
    var packets = 0
    var legacyPackets = 0
    var downs = 0
    var moves = 0
    var ups = 0
    var unplaced = 0
    var badSlot = 0
    var orphans = 0
    var keys = 0
    var unknownKeys = 0
    var tooShort = 0
    var unknownType = 0
    /// 见过的最大的手指编号（多指有没有来过；编号是不是从 0 起）。
    var highestSlot: Int?

    mutating func count(_ outcome: Outcome, slot: Int?) {
        switch outcome {
        case .down: downs += 1
        case .move: moves += 1
        case .up: ups += 1
        case .unplaced: unplaced += 1
        case .badSlot: badSlot += 1
        case .orphan: orphans += 1
        case .key: keys += 1
        case .unknownKey: unknownKeys += 1
        case .tooShort: tooShort += 1
        case .unknownType: unknownType += 1
        }
        if let slot { highestSlot = max(highestSlot ?? slot, slot) }
    }

    var isEmpty: Bool { self == TouchTally() }

    var noteFields: KeyValuePairs<String, String> {
        [
            "packets": "\(packets)", "legacy": "\(legacyPackets)", "downs": "\(downs)", "moves": "\(moves)",
            "ups": "\(ups)", "unplaced": "\(unplaced)", "badSlot": "\(badSlot)", "orphans": "\(orphans)",
            "keys": "\(keys)", "unknownKeys": "\(unknownKeys)", "tooShort": "\(tooShort)",
            "unknownType": "\(unknownType)", "highestSlot": highestSlot.map(String.init) ?? "-",
        ]
    }
}

/// 一条会话里实体按键（`0x10350`，和包在 `0x10600` 里的）的总账（`easyconn.button.totals`）。不带键码。
struct ButtonTally: Equatable, Sendable {
    /// 往上送了的：点按、长按。
    var clicks = 0
    var longPresses = 0
    /// 按下、抬起、双击：不触发。
    var ignored = 0
    /// 点按或长按，但这个键没有对应的语义。
    var unmapped = 0
    /// 切歌键 500 毫秒之内又来的。
    var debounced = 0
    /// 内容读不出来的。
    var unreadable = 0

    var isEmpty: Bool { self == ButtonTally() }

    var noteFields: KeyValuePairs<String, String> {
        [
            "clicks": "\(clicks)", "longPresses": "\(longPresses)", "ignored": "\(ignored)",
            "unmapped": "\(unmapped)", "debounced": "\(debounced)", "unreadable": "\(unreadable)",
        ]
    }
}
