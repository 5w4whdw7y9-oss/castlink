#if canImport(Network)
import Foundation

/// 已经接进来、还没被使用方取走的连接。监听器的 `connections` 流从这里取；监听口关闭时，
/// 没取走的由监听口关掉。
///
/// 不直接往 `AsyncStream` 的缓冲里放，是因为那样分不清哪些已经被取走：监听口关了以后，缓冲里剩下的
/// 连接没人管，描述符和读线程一直留着，对端也干等（传输契约「没被取走的连接由监听口关掉」）。
///
/// `PosixNetworking` 里有一份相同的实现：两个适配器互不依赖，`CastLinkPorts` 只放接口。
final class AcceptQueue<Connection: Sendable>: @unchecked Sendable {
    private enum Step {
        case deliver(Connection)
        case end
        case wait
    }

    private let lock = NSLock()
    private var arrived: [Connection] = []
    private var waiters: [Int: CheckedContinuation<Connection?, Never>] = [:]
    private var waitingOrder: [Int] = []
    /// 还没来得及登记就被取消的等待。
    private var cancelledEarly: Set<Int> = []
    private var nextID = 0
    private var finished = false

    /// 接进来一条。监听口已经关了返回 false，调用方自己把它关掉。
    func push(_ connection: Connection) -> Bool {
        let outcome = lock.withLock {
            () -> (accepted: Bool, waiter: CheckedContinuation<Connection?, Never>?) in
            if finished { return (false, nil) }
            if let id = waitingOrder.first, let waiter = waiters.removeValue(forKey: id) {
                waitingOrder.removeFirst()
                return (true, waiter)
            }
            arrived.append(connection)
            return (true, nil)
        }
        outcome.waiter?.resume(returning: connection)
        return outcome.accepted
    }

    /// 取下一条。监听口关了、或者调用它的任务被取消，返回 nil。
    func next() async -> Connection? {
        let id = lock.withLock { () -> Int in
            nextID += 1
            return nextID
        }
        let connection = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Connection?, Never>) in
                let step = lock.withLock { () -> Step in
                    if !arrived.isEmpty { return .deliver(arrived.removeFirst()) }
                    if finished || cancelledEarly.contains(id) { return .end }
                    waiters[id] = continuation
                    waitingOrder.append(id)
                    return .wait
                }
                switch step {
                case .deliver(let connection): continuation.resume(returning: connection)
                case .end: continuation.resume(returning: nil)
                case .wait: break
                }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<Connection?, Never>? in
                guard let waiter = waiters.removeValue(forKey: id) else {
                    cancelledEarly.insert(id)
                    return nil
                }
                waitingOrder.removeAll { $0 == id }
                return waiter
            }
            waiter?.resume(returning: nil)
        }
        lock.withLock { _ = cancelledEarly.remove(id) }
        return connection
    }

    /// 监听口关了：等着的使用方拿到 nil；返回还没被取走的那些，由调用方关掉。
    func finish() -> [Connection] {
        let outcome = lock.withLock {
            () -> (untaken: [Connection], waiters: [CheckedContinuation<Connection?, Never>]) in
            finished = true
            let untaken = arrived
            arrived = []
            let pending = waitingOrder.compactMap { waiters.removeValue(forKey: $0) }
            waitingOrder = []
            return (untaken, pending)
        }
        outcome.waiters.forEach { $0.resume(returning: nil) }
        return outcome.untaken
    }
}
#endif
