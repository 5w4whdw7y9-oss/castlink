import Foundation

/// 每条连进来的连接一个任务，登记在这里：任务走完自己除名，所以连接来来去去多少条，这里记着的只有还没
/// 走完的那几个；喊停时把它们取消、等它们走完。
///
/// 这就是「不收结果的任务组」做的事。系统自带的那个（`withDiscardingTaskGroup`）要 macOS 14 / iOS 17，
/// 而这个包最低支持 macOS 13 / iOS 16——在 Linux 上编得过，在苹果平台上整包编不过。普通的任务组
/// （`withTaskGroup`）哪儿都有，但走完的子任务要等人来收才释放，接听循环一直不收的话，每来过一条连接就多
/// 攒一笔。所以自己记。
///
/// 锁里不起任务、不取消任务；这把锁不会被取消回调拿到。
final class HandlerTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var lastID = 0
    private var running: [Int: Task<Void, Never>] = [:]
    /// 还没来得及登记就已经走完的任务的号（任务一起来就可能跑完，比登记还快）。
    private var finishedBeforeListed: Set<Int> = []

    /// 起一个任务做 `work`，登记上；它走完自己除名。
    func run(_ work: @escaping @Sendable () async -> Void) {
        let id = lock.withLock { () -> Int in
            lastID += 1
            return lastID
        }
        let task = Task {
            await work()
            self.finished(id)
        }
        ReceiverInterleaving.at(.handlerSpawned)
        lock.withLock {
            if finishedBeforeListed.remove(id) == nil { running[id] = task }
        }
    }

    private func finished(_ id: Int) {
        lock.withLock {
            if running.removeValue(forKey: id) == nil { finishedBeforeListed.insert(id) }
        }
    }

    /// 还没走完的任务数。
    var count: Int { lock.withLock { running.count } }

    /// 把还没走完的都取消（它们各自收尾、走完）。
    func cancelAll() {
        let tasks = lock.withLock { Array(running.values) }
        tasks.forEach { $0.cancel() }
    }

    /// 等登记着的任务都走完。等的时候又登记进来的也等。
    func waitAll() async {
        while true {
            let tasks = lock.withLock { Array(running.values) }
            guard !tasks.isEmpty else { return }
            for task in tasks { await task.value }
        }
    }
}
