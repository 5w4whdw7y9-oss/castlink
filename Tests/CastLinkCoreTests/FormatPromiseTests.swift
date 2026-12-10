import CastLinkCore
import XCTest

@testable import EasyConnSink

/// 一次性协商结果：等待的一方被取消时必须立刻脱身。
final class FormatPromiseTests: XCTestCase {
    /// 没有人给结果，等待的任务被取消：`value()` 立刻以 `CancellationError` 返回，而不是一直等。
    /// 取消可能赶在任务开始等之前、也可能在它等的时候到，两种次序都要对，所以多跑几轮。
    func testValueReturnsAtOnceWhenTheWaitingTaskIsCancelled() async throws {
        for round in 0..<200 {
            let promise = FormatPromise()
            let waiter = Task { try await promise.value() }
            if round % 2 == 0 { await Task.yield() }
            waiter.cancel()
            do {
                _ = try await withTimeout("第 \(round) 轮：取消后应立刻返回", seconds: 10) {
                    try await waiter.value
                }
                XCTFail("第 \(round) 轮：没有结果却返回了值")
            } catch is CancellationError {
                // 期望的结局
            }
        }
    }

    /// 取消不影响正常路径：先给结果再取，或先等再给结果，拿到的都是那个结果。
    func testValueStillDeliversTheResult() async throws {
        let ready = FormatPromise()
        await ready.resolve(.success(.hd1080p30))
        let immediate = try await ready.value()
        XCTAssertEqual(immediate, .hd1080p30)

        let later = FormatPromise()
        let waiter = Task { try await later.value() }
        await Task.yield()
        await later.resolve(.success(.hd1080p30))
        let delivered = try await waiter.value
        XCTAssertEqual(delivered, .hd1080p30)
    }

    /// 先到先得：已经有了结果，之后的取消改不了它。
    func testCancellationAfterTheResultDoesNotChangeIt() async throws {
        let promise = FormatPromise()
        await promise.resolve(.success(.hd1080p30))
        let waiter = Task { try await promise.value() }
        waiter.cancel()
        let value = try await waiter.value
        XCTAssertEqual(value, .hd1080p30)
    }
}
