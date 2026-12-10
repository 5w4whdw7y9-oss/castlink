import CastLinkPorts
import Foundation

/// 码率调节器：宿一侧根据「每一帧在待发队列里等了多久、实际送出了多少字节」，给内容源定一个码率上限。
///
/// **现在没有任何地方用它**。它是给「我们自己编码的内容源」写的：那样的源能听一个码率上限。那条线
/// （屏幕镜像）后来整条删了，现在唯一的内容源是手机，码流是手机编好的、码率它自己定，我们没有能传上限给它的
/// 口子，所以这个调节器没有接进任何宿。留着没删：哪天又有了肯听上限的源，从这里接。
///
/// 纯逻辑，不碰 I/O，时间由调用方以纳秒传入（和 `MediaRecoveryQueue` 一样）。参数都是起始值。
///
/// 规则：
/// - **起步放低**：新会话从 `start` 开始（首个关键帧小，丢包链路上首帧快）。
/// - **爬升要有证据**：一个观察窗口里每一帧的等待都不到一个帧间隔，**并且**这个窗口实际送出的码率达到了
///   当前上限的七成——也就是链路确实带走过接近上限的码率、而且没有排队——才往上走一档。
///   没遇到过拥塞时一档是乘 1.5；遇到过之后改成慢慢试探（见下）。画面静止时源出的码率很低，
///   没有证据，上限留在原地。
/// - **降**：一个窗口里**等待最短的那一帧**也等了两个帧间隔以上，说明队列一直没排空过，链路持续带不走。
///   这时队列是满的，窗口里实际送出的速率就是链路带得动的速率，降到它的 0.85 倍。
///   一次抖动只会让几帧等很久，最短等待仍接近 0，不降。
///   如果实际送出的速率的 0.85 倍并不低于当前上限（源还没按新上限出帧，或在排空旧的积压），不再往下降，
///   等它见效。
/// - **清队是最强的拥塞信号**：队头滞留超限被清掉时立刻降（清队之后送出的是新关键帧，等待为 0，
///   只看等待时间会漏掉这种情况）。用的是清队前实际送出的速率；一点速率数据都没有时降到当前上限的七成。
/// - 以上两条合起来：源不听上限时，上限停在链路速率的 0.85 倍，不会越降越低。
/// - **试探**：降过之后，连续 `probeWait` 没有排队也没有抖动（这期间不必一直有证据——画面是一阵一阵
///   动的），并且当前这个窗口有证据，加上限的一成。试探后在 `probeWait` 之内又拥塞，算试探失败，
///   下次试探前的等待翻倍（封顶 `maximumProbeWait`）；试探站住了，等待恢复原值。
///
/// 已知局限：它分不清「链路慢」和「对端解码慢」。对端解码慢时降码率没有用，会一路降到下限。
public struct VideoBitrateGovernor: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// 码率上限（bit/s），来自协商（比如车机给的码率提示）。
        public var ceiling: Int
        /// 新会话的起步码率（bit/s）。
        public var start: Int
        /// 下限（bit/s）：再拥塞也不低于它。
        public var floor: Int
        /// 源的帧间隔。
        public var frameInterval: TimeSpan
        /// 观察窗口的长度。
        public var window: TimeSpan
        /// 降过之后，连续这么久不拥塞才试着往上加。
        public var probeWait: TimeSpan
        /// 试探反复失败时，等待最多翻到这么长。
        public var maximumProbeWait: TimeSpan

        /// `start` 被夹到 `floor...ceiling` 之间；`ceiling` 比 `floor` 还低时下限跟着降。
        public init(
            ceiling: Int, framesPerSecond: Int, start: Int = 1_500_000, floor: Int = 500_000,
            window: TimeSpan = .milliseconds(500), probeWait: TimeSpan = .seconds(2),
            maximumProbeWait: TimeSpan = .seconds(60)
        ) {
            let top = max(1, ceiling)
            let bottom = max(1, min(floor, top))
            self.ceiling = top
            self.floor = bottom
            self.start = min(top, max(bottom, start))
            self.frameInterval = TimeSpan(nanos: 1_000_000_000 / Int64(max(1, framesPerSecond)))
            self.window = window
            self.probeWait = probeWait
            self.maximumProbeWait = max(probeWait, maximumProbeWait)
        }
    }

    public let configuration: Configuration
    /// 当前给内容源的码率上限（bit/s）。
    public private(set) var limit: Int

    /// 遇到过拥塞没有。没遇到过时大步爬升，遇到过之后小步试探。
    private var hasSeenCongestion = false
    private var windowStart: Int64?
    private var windowBytes = 0
    private var windowShortestWait = Int64.max
    private var windowLongestWait: Int64 = 0
    /// 上一个走完的窗口里实际送出的速率。
    private var lastWindowRate: Double?
    /// 这一串连续的「不拥塞且有证据」的窗口从什么时候开始。
    private var healthySince: Int64?
    /// 上一次试探性上调的时刻（只在遇到过拥塞之后记）。
    private var lastProbeAt: Int64?
    private var currentProbeWait: Int64

    public init(_ configuration: Configuration) {
        self.configuration = configuration
        limit = configuration.start
        currentProbeWait = configuration.probeWait.nanos
    }

    /// 一帧视频上线了。`waitedNanos` 是它在待发队列里等的时间。
    /// 返回非 nil 表示码率上限变了，调用方应把新值告诉内容源。
    public mutating func frameSent(bytes: Int, waitedNanos: Int64, nowNanos: Int64) -> Int? {
        guard let start = windowStart else {
            // 第一帧只是给窗口定个起点：速率量的是「从起点之后」送出的字节，它自己的字节不算进去
            // （算进去的话第一个窗口会多读一帧）。它等了多久照记。
            beginWindow(at: nowNanos)
            windowShortestWait = waitedNanos
            windowLongestWait = waitedNanos
            return nil
        }
        windowBytes += bytes
        windowShortestWait = min(windowShortestWait, waitedNanos)
        windowLongestWait = max(windowLongestWait, waitedNanos)
        let elapsed = nowNanos - start
        guard elapsed >= configuration.window.nanos else { return nil }

        let rate = Self.bitsPerSecond(bytes: windowBytes, nanos: elapsed)
        lastWindowRate = rate
        let shortest = windowShortestWait
        let longest = windowLongestWait
        beginWindow(at: nowNanos)

        let interval = configuration.frameInterval.nanos
        if shortest >= 2 * interval {
            return congested(sentRate: rate, at: nowNanos)
        }
        if longest < interval {
            return healthy(sentRate: rate, windowStart: start, at: nowNanos)
        }
        // 有帧等得久、也有帧没怎么等：抖动。不降，也不算在「连续不拥塞」里。
        healthySince = nil
        return nil
    }

    /// 待发队列因积压被清掉了（队头滞留超限，或积到了上限）。
    /// 返回非 nil 表示码率上限变了。调用方应**先**把新上限告诉内容源，**再**去要关键帧——
    /// 反过来的话，补的那个关键帧还是按旧码率编的。
    public mutating func backlogCleared(nowNanos: Int64) -> Int? {
        let start = windowStart ?? nowNanos
        let elapsed = nowNanos - start
        // 清队之前队列一直是满的，窗口里送出的速率就是链路带得动的速率。窗口才刚开始、还没什么数据时
        // 这个速率不可信，改用刚走完的上一个窗口的（那段时间队列同样是满的）；连上一个窗口都没有，
        // 才只按比例降。不这样的话，恰好落在窗口刚开始时的清队每次都把上限砍掉三成，
        // 源不听上限（比如 CarPlay）时会一路砍到下限。
        let rate: Double? =
            elapsed >= configuration.window.nanos / 4 && windowBytes > 0
            ? Self.bitsPerSecond(bytes: windowBytes, nanos: elapsed) : lastWindowRate
        beginWindow(at: nowNanos)
        return congested(sentRate: rate, at: nowNanos)
    }

    // MARK: - 私有

    private mutating func beginWindow(at now: Int64) {
        windowStart = now
        windowBytes = 0
        windowShortestWait = .max
        windowLongestWait = 0
    }

    /// `sentRate` 为 nil 表示没有可信的速率，按当前上限的七成降。
    private mutating func congested(sentRate: Double?, at now: Int64) -> Int? {
        hasSeenCongestion = true
        healthySince = nil
        if let probe = lastProbeAt, now - probe < currentProbeWait {
            // 上次试探之后很快又拥塞：试探失败，下次多等一倍。
            currentProbeWait = min(configuration.maximumProbeWait.nanos, currentProbeWait * 2)
        }
        lastProbeAt = nil
        let target = sentRate.map { Int($0 * 0.85) } ?? Int(Double(limit) * 0.7)
        // 目标并不低于当前上限：源还没按上限出帧，或在排空旧积压。不动，等它见效。
        guard target < limit else { return nil }
        return change(to: max(configuration.floor, target))
    }

    private mutating func healthy(sentRate: Double, windowStart: Int64, at now: Int64) -> Int? {
        // 不排队的这一段从哪里开始。它只被排队和抖动打断，与这期间有没有证据无关：画面是一阵一阵动的，
        // 要求「连续两秒都贴着上限出帧」的话，降过一次之后几乎永远升不回去。
        let since = healthySince ?? windowStart
        healthySince = since
        if let probe = lastProbeAt, now - probe >= currentProbeWait {
            // 上一次试探之后稳住了这么久：它站住了，等待恢复原值。
            // （只在站住时恢复。在发起试探时就恢复的话，连续失败时等待永远只翻一倍。）
            currentProbeWait = configuration.probeWait.nanos
            lastProbeAt = nil
        }
        // 往上走的这一步要有证据：已到上限，或这个窗口里源出的码率远低于上限（看不出链路带不带得动），不动。
        guard limit < configuration.ceiling, sentRate >= 0.7 * Double(limit) else { return nil }
        guard hasSeenCongestion else {
            return change(to: min(configuration.ceiling, limit + limit / 2))
        }
        guard now - since >= currentProbeWait else { return nil }
        healthySince = now
        lastProbeAt = now
        return change(to: min(configuration.ceiling, limit + configuration.ceiling / 10))
    }

    private mutating func change(to newLimit: Int) -> Int? {
        guard newLimit != limit else { return nil }
        limit = newLimit
        return newLimit
    }

    private static func bitsPerSecond(bytes: Int, nanos: Int64) -> Double {
        guard nanos > 0 else { return 0 }
        return Double(bytes) * 8 * 1_000_000_000 / Double(nanos)
    }
}
