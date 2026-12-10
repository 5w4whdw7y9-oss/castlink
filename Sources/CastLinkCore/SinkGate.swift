import Foundation

/// 「接收端先歇着」的门：关上（`close()`）之后，正在送的那条会话收场、不去重连；打开（`open()`）才接着连。
/// 等的人按门的状态等，响应任务取消。可以反复关开。
///
/// 这把锁不会在取消回调里被拿（等待走的是 `OneShotSignal` 自己的锁），持锁期间只换状态，叫醒人放在锁外。
final class SinkGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    /// 这一次「关上」的信号：关的时候发；门开着的时候是下一次关用的那一个。
    private var closing = OneShotSignal()
    /// 这一次「打开」的信号：开的时候发；只在门关着的时候有人等。
    private var opening = OneShotSignal()

    var isClosed: Bool { lock.withLock { closed } }

    /// 关门。已经关着返回 false，什么都不做。
    @discardableResult
    func close() -> Bool {
        let signal = lock.withLock { () -> OneShotSignal? in
            guard !closed else { return nil }
            closed = true
            opening = OneShotSignal()
            return closing
        }
        signal?.fire()
        return signal != nil
    }

    /// 开门。已经开着返回 false，什么都不做。
    @discardableResult
    func open() -> Bool {
        let signal = lock.withLock { () -> OneShotSignal? in
            guard closed else { return nil }
            closed = false
            closing = OneShotSignal()
            return opening
        }
        signal?.fire()
        return signal != nil
    }

    /// 等到门关上：关着的马上返回 true；等的时候所在任务被取消返回 false。
    func untilClosed() async -> Bool {
        await lock.withLock { closing }.wait()
    }

    /// 等到门打开：开着的马上返回 true；等的时候所在任务被取消返回 false。
    func untilOpen() async -> Bool {
        guard let signal = lock.withLock({ closed ? opening : nil }) else { return true }
        return await signal.wait()
    }
}
