import Foundation
import Simulation
import XCTest

/// 等待超时。
struct WaitTimeout: Error, CustomStringConvertible {
    let description: String
}

enum TimedOutcome<T: Sendable>: Sendable {
    case value(T)
    case failed(any Error)
    case timedOut
}

/// 「操作」与「计时器」赛跑的一次性信箱：谁先到用谁的，后到的作废。
private final class TimeoutRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: TimedOutcome<T>?
    private var waiter: CheckedContinuation<TimedOutcome<T>, Never>?

    func finish(_ value: TimedOutcome<T>) {
        let parked = lock.withLock { () -> CheckedContinuation<TimedOutcome<T>, Never>? in
            guard outcome == nil else { return nil }
            outcome = value
            let parked = waiter
            waiter = nil
            return parked
        }
        parked?.resume(returning: value)
    }

    func wait() async -> TimedOutcome<T> {
        await withCheckedContinuation { (continuation: CheckedContinuation<TimedOutcome<T>, Never>) in
            let ready = lock.withLock { () -> TimedOutcome<T>? in
                if let outcome { return outcome }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// 让一段异步操作与计时器赛跑，返回先到的那个结果。超时后取消操作，但**不等它结束**。
///
/// 不能用任务组来做：任务组退出前会等所有子任务结束，而被限时的往往正是「不响应取消、永远不返回」
/// 的操作（比如等一个没人去恢复的 continuation）——那样计时器先到也没用，调用方照样被挂住。
/// 实际出过这种事：一条网络用例的测试进程挂了两个小时没退出。
func raceAgainstTimeout<T: Sendable>(
    seconds: Double, _ work: @escaping @Sendable () async throws -> T
) async -> TimedOutcome<T> {
    let race = TimeoutRace<T>()
    let worker = Task {
        do {
            race.finish(.value(try await work()))
        } catch {
            race.finish(.failed(error))
        }
    }
    let timer = Task {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        if !Task.isCancelled { race.finish(.timedOut) }
    }
    let outcome = await race.wait()
    timer.cancel()
    if case .timedOut = outcome { worker.cancel() }
    return outcome
}

/// 两次查看之间歇多久。平时照旧：每次睡 `ceilingNanos`。用例类装了 `QuietPoint` 的时候不睡，等各方做完。
///
/// 环境变量 `CASTLINK_FAST_WAIT=1` 时换成快的：头 16 轮只让出执行、不睡，之后 20 微秒起每轮翻倍，封顶在
/// `ceilingNanos`。用于暴露隐含时序假设的用例：若缩短轮询间隔即失败，说明用例误把前一步完成等同于
/// 后续状态就绪，负载变化时容易偶发失败。总时限仍按真实墙钟计算，不受该开关影响。
private let waitsFast = ProcessInfo.processInfo.environment["CASTLINK_FAST_WAIT"] == "1"

private func pauseBetweenChecks(
    round: Int, ceilingNanos: UInt64, until deadline: Date, file: StaticString, line: UInt
) async throws {
    if QuietPoint.shared.isInstalled {
        // 装着「停下来的那一刻」（`QuietPoint`）：头一回没等到，只等各方把手上的事做完再看，不睡。做完了还是
        // 没等到，等的东西就不是手上这些事能带来的（要靠真时间），之后每轮照旧先睡。
        if round > 0 { try await Task.sleep(nanoseconds: ceilingNanos) }
        try Task.checkCancellation()
        // 有人空转的话永远没有停下来的一刻。最多等到调用方自己的时限（不超过 `QuietPoint` 的），到点它记一条
        // 「有人在空转」、卸掉；回到 `waitUntil` 再报超时——不会让一个只肯等 2 秒的等待拖到 10 秒。
        let left = max(0.05, deadline.timeIntervalSinceNow)
        _ = await QuietPoint.shared.reached(
            withinSeconds: min(QuietPoint.defaultLimitSeconds, left), file: file, line: line)
        return
    }
    guard waitsFast else {
        try await Task.sleep(nanoseconds: ceilingNanos)
        return
    }
    let yieldingRounds = 16
    if round < yieldingRounds {
        try Task.checkCancellation()
        await Task.yield()
        return
    }
    let doubled = UInt64(20_000) << UInt64(min(round - yieldingRounds, 12))
    try await Task.sleep(nanoseconds: min(ceilingNanos, doubled))
}

/// 轮询等待条件成立（内存传输/AsyncStream 走真实执行器，需异步等待投递）。
///
/// 超时是**失败**而不是跳过：等的是「预期一定会发生的事」，没发生就是回归。
/// （早先这里抛 `XCTSkip`，结果端到端用例在链路断掉时显示为 skipped、套件照样写 passed。）
/// 按墙钟计时，机器被别的任务抢占 CPU 时也有足够余量。
func waitUntil(
    _ what: String = "条件成立", timeoutSeconds: Double = 30,
    file: StaticString = #filePath, line: UInt = #line,
    _ condition: @Sendable () async -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    var round = 0
    // 卡住时的现场（`StallWatch`）：这一次在等什么记一笔，每看一眼说一声「还在动」。条件自己卡在一个没有时限的
    // await 上的话，看门的认得出、说得出停在这里。
    StallWatch.shared.arm()
    StallWatch.shared.mark("等：\(what)")
    while !(await condition()) {
        StallWatch.shared.touch()
        if Date() >= deadline {
            // 是慢还是卡住了：把虚拟时钟此刻的读数和挂着的定时器一起打出来（挂着定时器而没人拨，就是卡住）。
            XCTFail(
                "等待超时（\(Int(timeoutSeconds))s）：\(what)。\(StallWatch.shared.brief())", file: file,
                line: line)
            throw WaitTimeout(description: "等待超时：\(what)")
        }
        try await pauseBetweenChecks(
            round: round, ceilingNanos: 5_000_000, until: deadline, file: file, line: line)
        round += 1
    }
}

/// 喊停之后，等后台那段操作走完（编排器的 `run` 返回、读帧流的读到头）。
///
/// 等的是一定会发生的事——内容源已经停了、帧流到头了，剩下的只是收尾、返回——所以用默认的宽时限。
/// 这里量的不是「喊停快不快」：收尾只有几次任务切换，没有哪一步依赖真实时间；真卡住的话，再宽也等不到。
/// 为在偶发超时时保留排查现场（而非静默失败），此处采用宽松时限并补充两项诊断输出：
/// - 用得久（超过一秒）时打一行出来：日志里看得出慢了多少；
/// - 没等到时把 `whenStuck` 给的现场写进失败信息：卡在哪一步之前。
func waitForWindDown<Value: Sendable>(
    _ work: Outcome<Value>, _ what: String = "喊停后收尾", file: StaticString = #filePath, line: UInt = #line,
    whenStuck describe: (@Sendable () -> String)? = nil
) async throws {
    let started = DispatchTime.now().uptimeNanoseconds
    do {
        try await waitUntil(what, file: file, line: line) { work.isDone }
    } catch {
        if let describe { XCTFail("\(what)：没等到。此刻：\(describe())", file: file, line: line) }
        throw error
    }
    let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
    if seconds > 1 { print("【慢】\(what)：用了 \(String(format: "%.1f", seconds)) 秒") }
}

/// 给一段「读到对端关连接为止」之类可能永远不返回的异步操作加上限时：超时即失败并取消它，
/// 而不是让整个测试进程挂死——哪怕这段操作不响应取消。
func withTimeout<T: Sendable>(
    _ what: String, seconds: Double = 30, file: StaticString = #filePath, line: UInt = #line,
    scene: (@Sendable () async -> String)? = nil,
    _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    StallWatch.shared.arm()
    StallWatch.shared.mark("限时做（\(Int(seconds)) 秒）：\(what)")
    switch await raceAgainstTimeout(seconds: seconds, work) {
    case .value(let value):
        return value
    case .failed(let error):
        throw error
    case .timedOut:
        // 到点了：是慢还是卡住、卡的话是谁在等谁的什么——开着的没有时限的等待和各只钟都带上；调用的人给了
        // 自己的现场（`scene`：台子知道的那些，阶段、最近的记录）也带上。
        var message = "超时（\(Int(seconds))s）：\(what)。\(StallWatch.shared.brief())"
        if let scene { message += "\n  " + (await scene()) }
        XCTFail(message, file: file, line: line)
        throw WaitTimeout(description: "超时：\(what)")
    }
}
