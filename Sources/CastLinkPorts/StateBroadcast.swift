import Foundation

/// 一个状态的广播：每次订阅各得一条独立的流，先给已知的当前状态，随后是之后每一次报出的状态。
///
/// 几个订阅者互不影响，各收各的一份；丢弃其中一条流、或取消消费它的任务，只是那一个退订。
/// `finish()` 之后所有订阅一起结束。给「一个状态、几处要看」的地方用：把同一条 `AsyncStream` 交给所有人
/// 是不行的——那样的流只容一个消费者，几处一起读会分着拿值，而且消费它的任务一被取消，流就永久结束。
/// 用到它的：连通性监听（`ConnectivityBroadcast`）、宿会话报告接收端那头的声音情况。
public final class StateBroadcast<Value: Sendable>: @unchecked Sendable {
    private typealias Subscriber = AsyncStream<Value>.Continuation

    /// 状态锁。订阅流的退订回调（消费方被取消时，在取消它的那个线程上跑）也要拿它，所以**持着它的时候
    /// 不往任何流里送东西**：送东西会去叫醒消费方，叫醒要拿消费方任务的状态锁，而那把锁可能正被
    /// 「取消」握着、等着拿这把锁——两头互相等死。
    private let lock = NSLock()
    /// 次序锁：一次 `send`（或一次订阅的登记与补发）做完，下一次才开始，每个订阅者收到的先后一致。
    /// 退订回调不拿它。
    private let delivery = NSLock()
    private var latest: Value?
    private var subscribers: [Int: Subscriber] = [:]
    private var nextID = 0
    private var finished = false

    /// - Parameter initial: 一开始就知道的状态；还不知道给 `nil`，新订阅就没有「当前状态」那一条。
    public init(initial: Value? = nil) {
        latest = initial
    }

    /// 最近一次报出的状态；还没有报过为 `nil`。
    public var current: Value? { lock.withLock { latest } }

    /// 此刻有几条订阅。测试据此确认退订之后没有残留。
    public var subscriberCount: Int { lock.withLock { subscribers.count } }

    /// 新开一条订阅。
    public func subscribe() -> AsyncStream<Value> {
        var made: Subscriber!
        let stream = AsyncStream<Value> { made = $0 }
        let continuation: Subscriber = made
        // 登记与补发当前状态同 `send` 互斥：新订阅要么先拿到旧状态、再收到这次变化，
        // 要么直接拿到新状态，不会两头落空，也不会重复。
        delivery.withLock {
            let (known, id) = lock.withLock { () -> (Value?, Int?) in
                guard !finished else { return (latest, nil) }
                nextID += 1
                subscribers[nextID] = continuation
                return (latest, nextID)
            }
            if let known { continuation.yield(known) }
            guard let id else {
                continuation.finish()
                return
            }
            // 这条流被丢弃、或消费它的任务被取消时退订。
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.subscribers[id] = nil }
            }
        }
        return stream
    }

    /// 报一次状态，每条订阅各收到一份。相同的状态也照发，要不要去重由调用方定。
    public func send(_ next: Value) {
        delivery.withLock {
            let targets = lock.withLock { () -> [Subscriber] in
                guard !finished else { return [] }
                latest = next
                return Array(subscribers.values)
            }
            for target in targets { target.yield(next) }
        }
    }

    /// 结束所有订阅；之后新开的订阅（补发最后的状态后）立刻结束。
    public func finish() {
        delivery.withLock {
            let ending = lock.withLock { () -> [Subscriber] in
                finished = true
                defer { subscribers.removeAll() }
                return Array(subscribers.values)
            }
            for subscriber in ending { subscriber.finish() }
        }
    }
}
