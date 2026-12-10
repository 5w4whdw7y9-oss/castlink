import Foundation
import Simulation
import XCTest

struct WaitTimeout: Error, CustomStringConvertible {
    let description: String
}

/// 两次查看之间歇多久。平时照旧：每次睡 `ceilingNanos`。
///
/// 环境变量 `CASTLINK_FAST_WAIT=1` 时换成快的：头 16 轮只让出执行、不睡，之后 20 微秒起每轮翻倍，封顶在
/// `ceilingNanos`。用于暴露隐含时序假设的用例：若缩短轮询间隔即失败，说明用例误把前一步完成等同于
/// 后续状态就绪，负载变化时容易偶发失败。总时限仍按真实墙钟计算，不受该开关影响。
private let waitsFast = ProcessInfo.processInfo.environment["CASTLINK_FAST_WAIT"] == "1"

private func pauseBetweenChecks(round: Int, ceilingNanos: UInt64) async throws {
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

/// 轮询等待条件成立。超时一律计为失败而非跳过，避免真实回归被 `XCTSkip` 掩盖。
func waitUntil(
    _ what: String, timeoutSeconds: Double = 30, file: StaticString = #filePath, line: UInt = #line,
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
        try await pauseBetweenChecks(round: round, ceilingNanos: 2_000_000)
        round += 1
    }
}
