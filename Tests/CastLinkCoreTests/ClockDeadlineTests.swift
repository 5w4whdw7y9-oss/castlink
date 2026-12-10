import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// `TimeSource.withDeadline`：限时做一件事，时限按注入的时钟计；所在任务被取消不算到点。
final class ClockDeadlineTests: XCTestCase {
    private struct Refused: Error {}

    /// 一件由用例决定何时收场的事：等 `finish()`。记下它有没有被取消过。
    private final class Work: @unchecked Sendable {
        private let done = OneShotSignal()
        private let lock = NSLock()
        private var cancelled = false

        var sawCancellation: Bool { lock.withLock { cancelled } }

        func finish() { done.fire() }

        /// 等到 `finish()`；被取消时立刻返回。
        func waitRespondingToCancellation() async {
            if !(await done.wait()) { lock.withLock { cancelled = true } }
        }

        /// 等到 `finish()`，被取消了也接着等：像一个要花点时间才停得下来的操作。
        func waitIgnoringCancellation() async {
            let done = self.done
            // 另起的任务不随调用方取消，等它的结果也不会被取消打断。
            _ = await Task { await done.wait() }.value
            if Task.isCancelled { lock.withLock { cancelled = true } }
        }
    }

    private static let limit = TimeSpan.milliseconds(100)

    /// 在后台限时（100ms）做 `work`，等它的时限挂到时钟上再返回。
    private func start<T: Sendable>(
        on clock: VirtualClock, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> Task<T, any Error> {
        let limit = Self.limit
        let waiting = Task { try await clock.withDeadline(limit, "等那件事", work) }
        try await waitUntil("时限挂上", timeoutSeconds: 10) { clock.pendingDelays == [limit] }
        return waiting
    }

    private func outcome<T: Sendable>(of waiting: Task<T, any Error>, _ what: String) async throws
        -> Result<T, any Error>
    {
        try await withTimeout(what, seconds: 10) { await waiting.result }
    }

    func testAResultWithinTheLimitIsReturnedAndTheTimerWithdrawn() async throws {
        let (clock, work) = (VirtualClock(), Work())
        let waiting = try await start(on: clock) { () -> Int in
            await work.waitRespondingToCancellation()
            return 42
        }
        clock.advance(by: .milliseconds(99))

        work.finish()
        let result = try await outcome(of: waiting, "做完就返回")
        guard case .success(let value) = result else { return XCTFail("时限内做完了，实际：\(result)") }
        XCTAssertEqual(value, 42)
        XCTAssertEqual(clock.pendingCount, 0, "时限已撤")
        XCTAssertFalse(work.sawCancellation)
    }

    func testAnErrorWithinTheLimitIsPassedOnAsIs() async throws {
        let (clock, work) = (VirtualClock(), Work())
        let waiting = try await start(on: clock) { () -> Int in
            await work.waitRespondingToCancellation()
            throw Refused()
        }

        work.finish()
        let result = try await outcome(of: waiting, "失败了就返回")
        guard case .failure(let error) = result else { return XCTFail("那件事失败了，实际：\(result)") }
        XCTAssertTrue(error is Refused, "报的应是那件事自己的错，实际：\(error)")
        XCTAssertEqual(clock.pendingCount, 0, "时限已撤")
    }

    /// 到点：那件事被取消，报的是超时并写明在等什么。它被取消之后做出来的结果不算数。
    func testWhenTimeRunsOutTheWorkIsCancelledAndTheErrorSaysWhatWasBeingWaitedFor() async throws {
        let (clock, work) = (VirtualClock(), Work())
        let waiting = try await start(on: clock) { () -> Int in
            await work.waitRespondingToCancellation()
            return 42
        }
        clock.advance(by: .milliseconds(99))
        XCTAssertEqual(clock.pendingCount, 1, "差 1 毫秒到点：还在等")

        clock.advance(by: .milliseconds(1))
        let result = try await outcome(of: waiting, "到点就返回")
        guard case .failure(ProtocolError.timedOut(let what)) = result else {
            return XCTFail("到点了应报超时，实际：\(result)")
        }
        XCTAssertEqual(what, "等那件事")
        XCTAssertTrue(work.sawCancellation, "到点之后那件事被取消了")
    }

    func testALimitThatIsNotPositiveExpiresAtOnce() async throws {
        let (clock, work) = (VirtualClock(), Work())
        let waiting = Task {
            try await clock.withDeadline(.milliseconds(0), "等那件事") {
                await work.waitRespondingToCancellation()
            }
        }
        let result = try await outcome(of: waiting, "不必推时钟")
        guard case .failure(ProtocolError.timedOut) = result else {
            return XCTFail("时限为零应当即到点，实际：\(result)")
        }
    }

    /// 所在任务被取消时，睡着的时限也会提前醒，但那不是到点：那件事过一会儿才停下来并给出了结果，
    /// 拿到的就是这个结果，不是超时。
    func testCancellationIsNotATimeoutAResultTheWorkStillProducesIsReturned() async throws {
        let (clock, work) = (VirtualClock(), Work())
        let waiting = try await start(on: clock) { () -> Int in
            await work.waitIgnoringCancellation()
            return 7
        }

        waiting.cancel()
        try await waitUntil("时限随取消撤掉，不等那件事停下来", timeoutSeconds: 10) { clock.pendingCount == 0 }
        try await Self.letTheTimerSideSettle()
        work.finish()
        let result = try await outcome(of: waiting, "那件事停下来就返回")
        guard case .success(let value) = result else { return XCTFail("被取消不该报成到点，实际：\(result)") }
        XCTAssertEqual(value, 7)
        XCTAssertTrue(work.sawCancellation)
    }

    /// 同上，那件事被取消后以它自己的错收场：报的就是那个错。
    func testCancellationIsNotATimeoutAnErrorTheWorkEndsWithIsPassedOn() async throws {
        let (clock, work) = (VirtualClock(), Work())
        let waiting = try await start(on: clock) { () -> Int in
            await work.waitIgnoringCancellation()
            throw Refused()
        }

        waiting.cancel()
        try await Self.letTheTimerSideSettle()
        work.finish()
        let result = try await outcome(of: waiting, "那件事停下来就返回")
        guard case .failure(let error) = result else { return XCTFail("那件事是以失败收场的，实际：\(result)") }
        XCTAssertTrue(error is Refused, "被取消不该报成到点，实际：\(error)")
    }

    /// 取消之后先等一小会儿再让那件事收场，好让提前醒来的时限那一头先走完。
    /// 这一等只为保证「把取消当成到点」的写法一定会在这里露馅；正确的实现不论等不等结果都一样。
    private static func letTheTimerSideSettle() async throws {
        try await Task.sleep(nanoseconds: 100_000_000)
    }
}
