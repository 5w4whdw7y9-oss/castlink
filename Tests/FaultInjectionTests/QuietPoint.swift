import Dispatch
import Foundation
import Simulation
import XCTest

/// 「各方手上的事都做完了」的那一刻，不靠猜。
///
/// 走虚拟时钟的场景用例是一步一步走的：拨一下钟、出一帧，**等各方把这一步的事做完**，再拨下一步。那个「等」
/// 以前是猜的——隔半毫秒看一眼几个计数，连着三眼没变就当做完了。猜有两个毛病：慢（每一步至少白等一毫秒半，
/// 一条用例几百上千步），而且机器一忙就可能猜错（有人正被操作系统晾在一边，三眼都没变，其实还没做完）。
///
/// 这里换成数：装上之后，运行时每排一个任务片段（一个任务从上一次挂起跑到下一次挂起的那一段）都先经这里
/// 的手——记一笔「欠一个」，放到自己的线程池里照原样跑，跑完销一笔。**欠的数回到 0，就是没有任何片段在排队
/// 或者在跑**：谁都在等别的东西（虚拟时钟、对面的字节），不拨钟就不会再有事发生。`reached()` 等的就是这一刻。
///
/// 管不到的（它们不经这里的手，欠的数里没有）：
/// - 靠**真时间**醒来的（`Task.sleep`、按墙钟算的时限）：醒来那一段在运行时自己的线程池里跑。所以它适合
///   「时间全走虚拟时钟」的用例，不适合等真套接字、真定时器的；
/// - `Task.yield()` 让出的那一小段：任务已经挂起、还没重新排上队的时候，这一版运行时不经那个入口。正好
///   卡在那一小段里，「还有人要接着跑」会被当成「都停下来了」。所以产品和仿真的代码里不留 `Task.yield()`
///   （`QuietPointTests` 里有一条扫着），要让别人先跑一轮写 `await Task {}.value`；
/// - 主线程上的（`@MainActor`）、自己开的线程和派发队列。仿真件、核心、各个宿和协议里都没有这些。
///
/// 只在 Linux 上装得上（用的是并发运行时留给测试的入口 `swift_task_enqueueGlobal_hook`）。别的平台、或者
/// 没装的时候，`reached()` 立刻回 `false`，调用方照旧用原来的办法等——所以用它的地方都留着原来的办法。
///
/// 用法：用例类的 `setUp` 里 `install()`、`tearDown` 里 `remove()`。同一个测试包里的用例是一条一条跑的，
/// 没装的用例不受影响。装着的时候，这个包里的 `waitUntil` 也先等这一刻再看条件，不再干睡。
///
/// 装着和不装有两处不一样，都不该有用例靠它：所有片段进同一个队列，任务优先级不起作用；用例总是在
/// 「都停下来」的那一刻才看条件，「等到了甲就当乙也好了」的写法在这里永远露不出来。后一条所以留了开关：
/// `CASTLINK_QUIET_POINT=0` 时不装，用例走原来的办法——两条路都要跑（Mac 上本来就装不了，在 Mac 上
/// 跑到这些类走的就是原来的办法）。关掉 `QuietPoint` 单独跑这批类时，可设 `CASTLINK_QUIET_POINT=0` 并用
/// `Tools/ci/quiet-point-classes.py` 从源码自动列出所有已安装 `QuietPoint` 的测试类。
///
/// **`CASTLINK_FAST_WAIT=1`（拿快的等待查用例的那一遍）照常装**——原来那一遍也不装，是错的：装它的类都是
/// 「拨一步、等各方停下来、再拨一步」的写法，不装就退回猜的（隔半毫秒看三眼），机器一挤就猜早，量出来的都是
/// 「差一步」（数定时器时对面的心跳正好撤了还没挂、「点停止到返回」多拨一步……）。那是猜的那条路本身的毛病，
/// 不是用例「等到甲就核乙」，谁拿到都改不了（快等模式下高负载连跑时这几个类的红全是这一种；平常模式稳定通过）。
/// 所以 `CASTLINK_QUIET_POINT=0` 那一遍只在**不挤**的机器上跑才有意义。
final class QuietPoint: @unchecked Sendable {
    static let shared = QuietPoint()

    /// 等这么久（真时间）还没有停下来的一刻，就不等了。一步的事通常几十微秒做完；到这个数只可能是有人在
    /// 空转（一直在重新排队）。
    static let defaultLimitSeconds = 10.0

    enum Rest: Equatable {
        /// 没有任何任务片段在排队或者在跑。
        case reached
        /// 没装（或者这个平台装不上）：没等。
        case unavailable
        /// 到时限了还有片段没跑完。
        case timedOut(outstanding: Int)
    }

    private struct Waiter {
        let since: UInt64
        let limitNanos: UInt64
        let continuation: CheckedContinuation<Rest, Never>
    }

    private let lock = NSLock()
    private var installed = false
    private var outstanding = 0
    private var finished = 0
    private var waiters: [Waiter] = []
    private var watchdog: (any DispatchSourceTimer)?
    private let jobs: DispatchQueue = {
        let queue = DispatchQueue(label: "castlink.tests.quiet-point.jobs", attributes: .concurrent)
        queue.setSpecific(key: QuietPoint.runsCountedPieces, value: true)
        return queue
    }()
    /// 标在自己那个线程池上：在它上面跑的，都是经这里的手接下来的任务片段。
    private static let runsCountedPieces = DispatchSpecificKey<Bool>()
    private let watching = DispatchQueue(label: "castlink.tests.quiet-point.watchdog")

    /// 环境变量说了不装。
    static let switchedOff: Bool = isSwitchedOff(by: ProcessInfo.processInfo.environment)

    /// 关它的只有 `CASTLINK_QUIET_POINT=0`。拿快的等待查用例（`CASTLINK_FAST_WAIT=1`）不算——见上。
    static func isSwitchedOff(by environment: [String: String]) -> Bool {
        environment["CASTLINK_QUIET_POINT"] == "0"
    }

    var isInstalled: Bool { lock.withLock { installed } }

    /// 经这里的手跑完的任务片段一共多少个（自检用）。
    var piecesFinished: Int { lock.withLock { finished } }

    /// 装上。装不上（不是 Linux，运行时的样子和预想的不一样，或者环境变量说了不装）回 `false`，什么都不改。
    ///
    /// 给一个用例类装之前，先看它跑得到的代码里有没有 `Task.yield()`——产品和仿真的有用例扫着，**用例自己
    /// 的帮手没有人扫**（写这段话时有 5 处：`FaultScenarios.swift`、`BrowserFaultScenarioTests`、
    /// `CarPlaySourceFaultScenarioTests`、`StopWhileFramesFlowTests`、`CancellationDeadlockTests`）。
    @discardableResult
    func install() -> Bool {
        guard !Self.switchedOff else { return false }
        guard let slot = Runtime.hookSlot, Runtime.layoutIsAsExpected else { return false }
        let timer = DispatchSource.makeTimerSource(queue: watching)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.giveUpOnTheOverdue() }
        let previous = lock.withLock { () -> (any DispatchSourceTimer)? in
            installed = true
            defer { watchdog = timer }
            return watchdog
        }
        previous?.cancel()
        timer.resume()
        slot.pointee = { job, _ in QuietPoint.shared.took(job) }
        // 用例卡住时的现场里带上这里的读数：欠的数是 0 而用例不动，就是所有任务都停在 await 上。
        StallWatch.shared.arm()
        StallWatch.shared.setDescriber("数任务片段的（QuietPoint）") { QuietPoint.shared.describeForStall() }
        return true
    }

    private func describeForStall() -> String {
        lock.withLock {
            "\(installed ? "装着" : "没装")，在排队或者在跑的任务片段 \(outstanding) 个，跑完过 \(finished) 个，"
                + "在等「都停下来」的 \(waiters.count) 位"
        }
    }

    /// 卸掉：之后排的任务片段回到运行时自己的线程池。已经接手的照样跑完。还在等的人拿到「没等」。
    func remove() {
        Runtime.hookSlot?.pointee = nil
        let (timer, stranded) = lock.withLock { () -> ((any DispatchSourceTimer)?, [Waiter]) in
            installed = false
            defer {
                watchdog = nil
                waiters = []
            }
            return (watchdog, waiters)
        }
        timer?.cancel()
        for waiter in stranded { waiter.continuation.resume(returning: .unavailable) }
    }

    /// 等到停下来的那一刻。等到了回 `true`。
    ///
    /// 没装回 `false`（调用方用原来的办法等）。装着却到时限也没等到：记一条失败、卸掉、回 `false`——之后的
    /// 每一步都走原来的办法，不会每一步再各等一个时限。
    func reached(
        withinSeconds limit: Double = QuietPoint.defaultLimitSeconds, file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Bool {
        switch await rest(withinSeconds: limit) {
        case .reached:
            return true
        case .unavailable:
            return false
        case .timedOut(let outstanding):
            remove()
            XCTFail(
                "等了 \(String(format: "%.1f", limit)) 秒，一直有任务片段在排队或者在跑（此刻还有 \(outstanding) 个），没有停下来的一刻："
                    + "有人在空转。之后改回原来的办法等。\(VirtualClock.describeLiveClocks())", file: file, line: line)
            return false
        }
    }

    /// 同 `reached()`，只报结果，不记失败也不卸。
    func rest(withinSeconds limit: Double = QuietPoint.defaultLimitSeconds) async -> Rest {
        guard isInstalled else { return .unavailable }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Rest, Never>) in
            let waiter = Waiter(
                since: DispatchTime.now().uptimeNanoseconds,
                limitNanos: UInt64(max(0, limit) * 1_000_000_000),
                continuation: continuation)
            // 跑着这段代码的片段是不是经这里的手排的（是的话欠的数里有它）。是：登记了就走，它自己这一段跑完
            // 销账的时候会数到 0、来叫。不是（比如刚从真时间的睡眠里醒来的那一段）：没有人会替它销账，
            // 所以当场数——除它之外已经是 0，就不用等了。登记和数在同一把锁里，和别人的销账不会错开。
            let counted = DispatchQueue.getSpecific(key: Self.runsCountedPieces) == true
            let answer = lock.withLock { () -> Rest? in
                guard installed else { return .unavailable }
                if !counted, outstanding == 0 { return .reached }
                waiters.append(waiter)
                return nil
            }
            if let answer { continuation.resume(returning: answer) }
        }
    }

    private func took(_ job: UnownedJob) {
        lock.withLock { outstanding += 1 }
        jobs.async {
            Runtime.run(job)
            self.finishedOne()
        }
    }

    private func finishedOne() {
        let resting = lock.withLock { () -> [Waiter] in
            outstanding -= 1
            finished += 1
            guard outstanding == 0, !waiters.isEmpty else { return [] }
            defer { waiters = [] }
            return waiters
        }
        for waiter in resting { waiter.continuation.resume(returning: .reached) }
    }

    private func giveUpOnTheOverdue() {
        let (overdue, left) = lock.withLock { () -> ([Waiter], Int) in
            // 钟在锁里读：名单上的人都是先读了钟、再拿锁登记的，读数不会比这里的晚。
            let now = DispatchTime.now().uptimeNanoseconds
            let isOverdue = { (waiter: Waiter) in
                now > waiter.since && now - waiter.since >= waiter.limitNanos
            }
            let overdue = waiters.filter(isOverdue)
            guard !overdue.isEmpty else { return ([], outstanding) }
            waiters.removeAll(where: isOverdue)
            return (overdue, outstanding)
        }
        for waiter in overdue { waiter.continuation.resume(returning: .timedOut(outstanding: left)) }
    }
}

private typealias EnqueueOriginal = @convention(thin) (UnownedJob) -> Void
private typealias EnqueueHook = @convention(thin) (UnownedJob, EnqueueOriginal) -> Void

#if os(Linux)
import Glibc

private enum Runtime {
    /// 运行时里那个留给测试的入口：不空的话，每个要排到默认线程池的任务片段都改交给它。
    nonisolated(unsafe) static let hookSlot: UnsafeMutablePointer<EnqueueHook?>? =
        dlsym(dlopen(nil, RTLD_LAZY), "swift_task_enqueueGlobal_hook")?.assumingMemoryBound(
            to: EnqueueHook?.self)

    /// 「默认执行器」的写法是两个全零的字。大小对不上就是运行时变了样，不装。
    static let layoutIsAsExpected =
        MemoryLayout<UnownedSerialExecutor>.size == MemoryLayout<(Int, Int)>.size

    /// 照运行时自己的线程池那样跑一个片段：告诉它「这是在默认执行器上」。说成别的执行器的话，片段里每进
    /// 一个不属于任何 actor 的异步函数都会被重新排一次队（`QuietPointTests` 里有一条看着这件事）。
    static func run(_ job: UnownedJob) {
        job.runSynchronously(on: unsafeBitCast((0, 0), to: UnownedSerialExecutor.self))
    }
}
#else
private enum Runtime {
    nonisolated(unsafe) static let hookSlot: UnsafeMutablePointer<EnqueueHook?>? = nil
    static let layoutIsAsExpected = false
    static func run(_ job: UnownedJob) {}
}
#endif
