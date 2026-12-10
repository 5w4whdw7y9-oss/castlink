import Foundation

/// 基于 ping/pong 的时钟偏移估计（纯状态机，无 I/O）。
///
/// 客户端发 `ping{t0}`，服务端回 `pong{t0, s}`，客户端收到时取当前
/// 本地时刻 t3，RTT = t3 - t0。偏移估计 `offset ≈ s - (t0 + t3) / 2`（类 NTP，忽略单程不对称）。
/// 只在遇到「更优 RTT」或距上次更新过久时才采用新样本，避免被抖动污染。
public struct BrowserClockEstimator: Sendable, Equatable {
    public private(set) var offsetMicros: Double?
    public private(set) var bestRTTMicros: Double

    private let acceptStaleAfterMicros: Double

    public init(acceptStaleAfterMicros: Double = 30_000_000) {
        self.offsetMicros = nil
        self.bestRTTMicros = .infinity
        self.acceptStaleAfterMicros = acceptStaleAfterMicros
    }

    /// 收到一个 pong 样本。`t0`=发 ping 时刻，`serverMicros`=服务端时刻，`t3`=收到 pong 的本地时刻。
    /// 返回是否采用了该样本更新偏移。所有量单位为微秒。
    @discardableResult
    public mutating func accept(t0: Double, serverMicros: Double, t3: Double) -> Bool {
        let rtt = t3 - t0
        guard rtt >= 0 else { return false }
        let fresherThanWindow = (t3 - lastUpdateT3) > acceptStaleAfterMicros
        let better = rtt <= bestRTTMicros * 1.5
        bestRTTMicros = Swift.min(rtt, bestRTTMicros)
        guard better || fresherThanWindow else { return false }
        offsetMicros = serverMicros - (t0 + t3) / 2
        lastUpdateT3 = t3
        return true
    }

    /// 用当前偏移把本地时刻换算到服务端时间轴；无样本时返回 nil。
    public func toServer(localMicros: Double) -> Double? {
        guard let offset = offsetMicros else { return nil }
        return localMicros + offset
    }

    private var lastUpdateT3: Double = -.infinity
}
