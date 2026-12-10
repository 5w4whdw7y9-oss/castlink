import Foundation

/// CarLife 会话里两件按时间做的事（纯逻辑，时间由调用方给）。做法对齐 CarWithin 每秒一次的 `tick()`：
///
/// - **心跳**：超过 1 秒什么都没发，就发一条 `131074`。画面静止时没有视频帧可发，靠它让车机知道手机还在；
///   反过来，心跳写不出去也是手机发现「车机没了」的一条途径。
/// - **定期刷新**：投屏期间每隔一段时间（参考实现是 1.5 秒）向内容源要一个关键帧。有的车机解码器重置之后
///   只能从关键帧恢复，而它重置时并不告诉手机。间隔可配，给 nil 就不做。
public struct CarLifeKeepAlive: Equatable, Sendable {
    /// 超过这么久没发过任何消息就发心跳。
    public static let heartbeatIdleNanos: Int64 = 1_000_000_000
    /// 参考实现用的刷新间隔。
    public static let referenceKeyframeIntervalNanos: Int64 = 1_500_000_000

    /// 投屏期间两次关键帧请求之间最多隔这么久；nil 表示不做定期刷新。
    public let keyframeIntervalNanos: Int64?

    public struct Due: Equatable, Sendable {
        public var heartbeat = false
        public var keyframe = false

        public init(heartbeat: Bool = false, keyframe: Bool = false) {
            self.heartbeat = heartbeat
            self.keyframe = keyframe
        }
    }

    private var lastSentNanos: Int64
    private var lastKeyframeRequestNanos: Int64
    public private(set) var streaming = false

    public init(
        nowNanos: Int64, keyframeIntervalNanos: Int64? = CarLifeKeepAlive.referenceKeyframeIntervalNanos
    ) {
        // 间隔至少 1 纳秒：给了 0 或负数的话每次检查都到期，定时器会原地打转。
        self.keyframeIntervalNanos = keyframeIntervalNanos.map { max(1, $0) }
        lastSentNanos = nowNanos
        lastKeyframeRequestNanos = nowNanos
    }

    /// 刚发出了一条消息（任何通道、任何消息）。
    public mutating func sent(nowNanos: Int64) {
        lastSentNanos = max(lastSentNanos, nowNanos)
    }

    /// 刚向内容源要过关键帧（不论起因：车机开始投屏、网络积压、定期刷新）。
    public mutating func keyframeRequested(nowNanos: Int64) {
        lastKeyframeRequestNanos = max(lastKeyframeRequestNanos, nowNanos)
    }

    /// 车机开始或暂停了投屏。暂停期间不做定期刷新；开始时刷新的间隔从这一刻算起
    /// （车机开始投屏时本来就会要一个关键帧）。已经在投屏时再说一次「开始」不改计时。
    public mutating func setStreaming(_ on: Bool, nowNanos: Int64) {
        if on, !streaming { lastKeyframeRequestNanos = max(lastKeyframeRequestNanos, nowNanos) }
        streaming = on
    }

    /// 现在该做什么。该做的当场记为「已做」：调用方这一次做不成（比如协议版本还没协商、没有可发的通道）
    /// 也要等到下一个周期再来，不会原地反复触发。
    public mutating func poll(nowNanos: Int64) -> Due {
        var due = Due()
        if nowNanos - lastSentNanos > Self.heartbeatIdleNanos {
            due.heartbeat = true
            lastSentNanos = nowNanos
        }
        if streaming, let interval = keyframeIntervalNanos, nowNanos - lastKeyframeRequestNanos >= interval {
            due.keyframe = true
            lastKeyframeRequestNanos = nowNanos
        }
        return due
    }

    /// 下一次该来看的时刻：到了这个时刻（中间没有新的发送与关键帧请求的话）`poll` 一定有事要做。
    public var nextCheckNanos: Int64 {
        let heartbeat = lastSentNanos + Self.heartbeatIdleNanos + 1
        guard streaming, let interval = keyframeIntervalNanos else { return heartbeat }
        return min(heartbeat, lastKeyframeRequestNanos + interval)
    }
}
