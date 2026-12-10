import Foundation

/// 「发送情况」两张图的历史：界面每秒调一次 `refreshThroughput()`，把读数记进来，最多留 60 个。
public struct ThroughputHistory: Sendable, Equatable {
    public struct Sample: Sendable, Equatable {
        public let framesPerSecond: Double
        public let bitsPerSecond: Double

        public init(framesPerSecond: Double, bitsPerSecond: Double) {
            self.framesPerSecond = framesPerSecond
            self.bitsPerSecond = bitsPerSecond
        }
    }

    /// 一分钟，每秒一个点。
    public static let capacity = 60

    public private(set) var samples: [Sample] = []

    public init() {}

    public var isEmpty: Bool { samples.isEmpty }

    public mutating func append(_ sample: Sample) {
        samples.append(sample)
        if samples.count > Self.capacity { samples.removeFirst(samples.count - Self.capacity) }
    }

    public mutating func removeAll() {
        samples.removeAll()
    }

    /// 帧率图的满格：协商帧率与数据最大值里大的那个（没协商出来按 30），取好读的数。
    public func framesPerSecondScale(negotiated: Int?) -> Double {
        let peak = samples.map(\.framesPerSecond).max() ?? 0
        return max(Double(negotiated ?? 30), Self.niceCeiling(peak))
    }

    /// 码率图的满格：数据最大值（至少按 1 Mbps 算）的 1.15 倍，取好读的数——线不贴着顶。
    public func bitsPerSecondScale() -> Double {
        let peak = samples.map(\.bitsPerSecond).max() ?? 0
        return Self.niceCeiling(max(1_000_000, peak) * 1.15)
    }

    /// 不小于 `value` 的「好读的数」：1、1.5、2、2.5、3、4、5、6、8 乘以 10 的整数次幂。
    public static func niceCeiling(_ value: Double) -> Double {
        guard value > 0, value.isFinite else { return 1 }
        let magnitude = pow(10, floor(log10(value)))
        for step in [1, 1.5, 2, 2.5, 3, 4, 5, 6, 8] as [Double] where step * magnitude >= value {
            return step * magnitude
        }
        return 10 * magnitude
    }
}
