import Foundation

/// 先在锁里排好先后，出了锁再往外交。
///
/// 往流里写、收流、叫醒续体这些事不该握着锁做（取消回调是握着任务的状态锁跑的，两头拿锁的先后一反就互锁）。
/// 可有的先后只有在锁里才定得下来——「听上了」要排在这当中新来的那一件前面。用它把两件事分开：
/// - `queue` 只排、不交，可以握着自己的锁叫：先后就是在锁里排进来的先后；
/// - `flush` 才真的交（叫 `deliver`），**放开锁之后**叫。
///
/// 几处同时来 `flush`：只有一处在交，别处排进来的由它接着交完——不会有两处各拿着一段、谁先写出去看运气。
/// 正交着的时候又排进来的，等手上这一批交完再交。
final class OrderedOutbox<Item: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [Item] = []
    private var draining = false
    private let deliver: @Sendable (Item) -> Void

    init(deliver: @escaping @Sendable (Item) -> Void) {
        self.deliver = deliver
    }

    /// 排一件。只排，不交。
    func queue(_ item: Item) {
        lock.withLock { waiting.append(item) }
    }

    /// 把排着的照先后交出去。不要握着锁叫。已经有一处在交的话当场回来，排着的由那一处交。
    func flush() {
        var batch = lock.withLock { () -> [Item] in
            guard !draining, !waiting.isEmpty else { return [] }
            draining = true
            defer { waiting = [] }
            return waiting
        }
        while !batch.isEmpty {
            for item in batch { deliver(item) }
            batch = lock.withLock { () -> [Item] in
                defer { waiting = [] }
                if waiting.isEmpty { draining = false }
                return waiting
            }
        }
    }
}
