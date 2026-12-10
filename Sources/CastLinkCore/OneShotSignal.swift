import Foundation

/// 一次性的信号：`fire()` 之后，正在等的和之后才来等的都立刻通过。
/// 可以有多个等待者；等待响应任务取消。
public final class OneShotSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var cancelledBeforeWaiting: Set<Int> = []
    private var nextID = 0

    public init() {}

    public var isFired: Bool { lock.withLock { fired } }

    /// 发出信号。多次调用只有第一次起作用。
    public func fire() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            guard !fired else { return [] }
            fired = true
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        waiting.forEach { $0.resume(returning: true) }
    }

    /// 等到信号发出，返回 `true`；等待期间所在任务被取消，返回 `false`。
    public func wait() async -> Bool {
        let id = lock.withLock { () -> Int in
            nextID += 1
            return nextID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Bool, Never>) in
                let ready = lock.withLock { () -> Bool? in
                    if fired { return true }
                    if cancelledBeforeWaiting.remove(id) != nil { return false }
                    waiters[id] = waiter
                    return nil
                }
                if let ready { waiter.resume(returning: ready) }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                if let waiter = waiters.removeValue(forKey: id) { return waiter }
                if !fired { cancelledBeforeWaiting.insert(id) }
                return nil
            }
            waiter?.resume(returning: false)
        }
    }
}
