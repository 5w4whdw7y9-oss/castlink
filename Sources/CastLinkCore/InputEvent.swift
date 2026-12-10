import Foundation

/// 归一化坐标，0..1，跨分辨率通用。
public struct NormalizedPoint: Sendable, Equatable {
    public let x: Double
    public let y: Double
    public init(x: Double, y: Double) {
        self.x = min(1, max(0, x))
        self.y = min(1, max(0, y))
    }
}

public struct TouchEvent: Sendable, Equatable {
    public enum Phase: Sendable, Equatable { case began, moved, ended, cancelled }
    public let phase: Phase
    public let point: NormalizedPoint
    /// 触点槽位：同时按着的手指各占一个从 0 起的小整数（第一根 0、第二根 1…），抬起后槽位可复用。
    /// 宿负责把各自协议里的触点标识映射成槽位；源按槽位寻址（如 CarPlay 的 HID 触控只有 0、1 两个槽）。
    public let pointerID: Int
    public init(phase: Phase, point: NormalizedPoint, pointerID: Int = 0) {
        self.phase = phase
        self.point = point
        self.pointerID = pointerID
    }
}

public struct RotaryEvent: Sendable, Equatable {
    public enum Action: Sendable, Equatable { case stepCW, stepCCW, press }
    public let action: Action
    public init(_ action: Action) { self.action = action }
}

public struct KeyEvent: Sendable, Equatable {
    public enum Key: Sendable, Equatable {
        case back, home, menu
        case volumeUp, volumeDown, mute
        case play, pause, playPause, stop, next, previous, rewind, fastForward
        case power
        case up, down, left, right
    }
    public let key: Key
    public init(_ key: Key) { self.key = key }
}

public struct SiriEvent: Sendable, Equatable {
    public enum Action: Sendable, Equatable { case invoke, pushToTalkStart, pushToTalkEnd }
    public let action: Action
    public init(_ action: Action) { self.action = action }
}

/// 车机回传给手机的输入/状态，统一成这一组事件。
public enum InputEvent: Sendable, Equatable {
    case touch(TouchEvent)
    case rotary(RotaryEvent)
    case key(KeyEvent)
    case siri(SiriEvent)
    /// 车机昼夜模式切换（夜间 = true），用于内容源切换 UI 外观。
    case nightMode(Bool)
    /// 下游（Sink）请求内容源立即产出关键帧（积压清队/解码恢复/新观看端加入）。
    case keyframeRequest
}
