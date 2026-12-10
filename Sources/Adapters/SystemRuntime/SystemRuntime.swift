import CastLinkPorts
import Foundation

/// 真实时间源：系统单调时钟 + GCD 定时。与仿真的 `VirtualClock` 同一接口。
public final class SystemClock: TimeSource, Sendable {
    private let queue = DispatchQueue(label: "castlink.clock", qos: .userInitiated, attributes: .concurrent)

    public init() {}

    public func now() -> Instant {
        Instant(nanos: Int64(clamping: DispatchTime.now().uptimeNanoseconds))
    }

    public func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
        let token = Token()
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(max(0, after.nanos)))) {
            if token.fire() { work() }
        }
        return token
    }

    /// 「到点执行」与「取消」二选一：先到的生效，保证取消后回调绝不再跑。
    private final class Token: CancelToken, @unchecked Sendable {
        private let lock = NSLock()
        private var settled = false

        func cancel() { lock.withLock { settled = true } }

        func fire() -> Bool {
            lock.withLock {
                guard !settled else { return false }
                settled = true
                return true
            }
        }
    }
}

/// 真实随机源：系统 CSPRNG。
public struct SystemRandom: RandomSource, Sendable {
    public init() {}

    public func bytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<max(0, count)).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
