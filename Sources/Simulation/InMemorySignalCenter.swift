import CastLinkPorts
import Foundation

/// 跨进程信号端口的仿真实现：同一个实例交给「两个进程」，一边发、另一边就收到。
public final class InMemorySignalCenter: CrossProcessSignal, @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [String: [Int: AsyncStream<Void>.Continuation]] = [:]
    private var nextID = 0
    private var posted: [String: Int] = [:]

    public init() {}

    /// 此刻某个名字有几个订阅者。测试据此确认订阅已经就位、退订之后没有残留。
    public func subscriberCount(named name: String) -> Int {
        lock.withLock { subscribers[name]?.count ?? 0 }
    }

    /// 某个名字一共发过几次。
    public func postCount(named name: String) -> Int {
        lock.withLock { posted[name] ?? 0 }
    }

    public func post(_ name: String) {
        let targets = lock.withLock { () -> [AsyncStream<Void>.Continuation] in
            posted[name, default: 0] += 1
            return Array((subscribers[name] ?? [:]).values)
        }
        for target in targets { target.yield() }
    }

    public func signals(named name: String) -> AsyncStream<Void> {
        // 只留最新的一个：对方没来得及取时连发多次，合成一次。
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = lock.withLock { () -> Int in
                nextID += 1
                subscribers[name, default: [:]][nextID] = continuation
                return nextID
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock {
                    self.subscribers[name]?[id] = nil
                    if self.subscribers[name]?.isEmpty == true { self.subscribers[name] = nil }
                }
            }
        }
    }
}
