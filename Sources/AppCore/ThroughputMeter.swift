import CastLinkCore
import CastLinkPorts
import Foundation

/// 最近一小段时间里送出了多少帧、多少字节（纯状态，时间由调用方传入）。
///
/// 这是「发出去的」速率，在源和接收端之间量。接收端实际显示了多少、端到端延迟多少，这里量不到。
public struct ThroughputMeter: Sendable {
    public struct Reading: Sendable, Equatable {
        /// 窗口内平均每秒帧数。
        public let framesPerSecond: Double
        /// 窗口内平均每秒比特数。
        public let bitsPerSecond: Double
        /// 自开始以来的总帧数与关键帧数。
        public let totalFrames: Int
        public let totalKeyframes: Int

        public static let zero = Reading(
            framesPerSecond: 0, bitsPerSecond: 0, totalFrames: 0, totalKeyframes: 0)
    }

    private let windowNanos: Int64
    private var samples: [(atNanos: Int64, bytes: Int)] = []
    private var totalFrames = 0
    private var totalKeyframes = 0

    /// - Parameter window: 统计窗口，默认 2 秒：够平滑，又跟得上帧率的变化。
    public init(window: TimeSpan = .seconds(2)) {
        windowNanos = max(1, window.nanos)
    }

    public mutating func record(bytes: Int, keyframe: Bool, at now: Instant) {
        samples.append((now.nanos, bytes))
        totalFrames += 1
        if keyframe { totalKeyframes += 1 }
        prune(now)
    }

    /// 截至 `now` 的读数。没有新帧时读数会随时间回落到 0。
    public mutating func reading(at now: Instant) -> Reading {
        prune(now)
        let seconds = Double(windowNanos) / 1_000_000_000
        let bytes = samples.reduce(0) { $0 + $1.bytes }
        return Reading(
            framesPerSecond: Double(samples.count) / seconds, bitsPerSecond: Double(bytes * 8) / seconds,
            totalFrames: totalFrames, totalKeyframes: totalKeyframes)
    }

    private mutating func prune(_ now: Instant) {
        let cutoff = now.nanos - windowNanos
        if let firstKept = samples.firstIndex(where: { $0.atNanos > cutoff }) {
            samples.removeFirst(firstKept)
        } else {
            samples.removeAll(keepingCapacity: true)
        }
    }
}

/// 线程安全地共用一个 `ThroughputMeter`：源那边记，界面这边读。
public final class ThroughputProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var meter: ThroughputMeter
    private let clock: any TimeSource

    public init(clock: any TimeSource, window: TimeSpan = .seconds(2)) {
        self.clock = clock
        meter = ThroughputMeter(window: window)
    }

    public func record(bytes: Int, keyframe: Bool) {
        let now = clock.now()
        lock.withLock { meter.record(bytes: bytes, keyframe: keyframe, at: now) }
    }

    public func reading() -> ThroughputMeter.Reading {
        let now = clock.now()
        return lock.withLock { meter.reading(at: now) }
    }
}
