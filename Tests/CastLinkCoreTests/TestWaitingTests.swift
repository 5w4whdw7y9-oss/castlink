import Foundation
import XCTest

/// 停在手里、不响应取消的操作：等一个只有 `release()` 才会恢复的 continuation。
private final class StuckOperation: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false

    func run() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let parked = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            let parked = waiter
            waiter = nil
            return parked
        }
        parked?.resume()
    }
}

/// 测试辅助自身的测试：限时必须真的限得住。
final class TestWaitingTests: XCTestCase {
    /// 回归：被限时的操作不响应取消时，限时也要按时返回。旧实现用任务组，任务组退出前会等这个操作结束，
    /// 于是「超时」形同虚设——一条网络用例的测试进程因此挂了两个小时。
    func testTimeoutFiresEvenWhenTheOperationIgnoresCancellation() async {
        let stuck = StuckOperation()
        defer { stuck.release() }
        // 保险：万一限时又退化成「等操作结束」，10 秒后放行，让这条用例失败而不是挂住。
        Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            stuck.release()
        }
        let started = Date()
        let outcome = await raceAgainstTimeout(seconds: 0.2) { () -> Int in
            await stuck.run()
            return 1
        }
        guard case .timedOut = outcome else { return XCTFail("应当超时，实际 \(outcome)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "超时后应立刻返回，不等那个卡住的操作")
    }

    func testReturnsTheValueWhenTheOperationFinishesInTime() async {
        let outcome = await raceAgainstTimeout(seconds: 30) { 42 }
        guard case .value(let value) = outcome else { return XCTFail("应返回操作的结果，实际 \(outcome)") }
        XCTAssertEqual(value, 42)
    }

    func testPropagatesTheErrorOfTheOperation() async {
        struct Boom: Error {}
        let outcome = await raceAgainstTimeout(seconds: 30) { () -> Int in throw Boom() }
        guard case .failed(let error) = outcome else { return XCTFail("应带回操作抛的错，实际 \(outcome)") }
        XCTAssertTrue(error is Boom)
    }

    func testWithTimeoutReturnsValueAndRethrows() async throws {
        struct Boom: Error {}
        let value = try await withTimeout("立刻完成的操作") { "ok" }
        XCTAssertEqual(value, "ok")
        do {
            _ = try await withTimeout("抛错的操作") { () -> Int in throw Boom() }
            XCTFail("应抛出操作自己的错")
        } catch {
            XCTAssertTrue(error is Boom)
        }
    }

    /// 限时取流：来了的按先后给；没来的到点就说「超时」，不一直等；超时之后才来的，下一次取得到；
    /// 流到头了说「到头」。
    func testTimedStreamHandsOutInOrderTimesOutAndSeesTheEnd() async throws {
        let (stream, continuation) = AsyncStream<Int>.makeStream()
        let timed = TimedStream(stream)
        continuation.yield(1)
        continuation.yield(2)
        guard case .element(1) = try await timed.take(seconds: 5),
            case .element(2) = try await timed.take(seconds: 5)
        else { return XCTFail("应当按先后拿到 1、2") }

        let started = Date()
        guard case .timedOut = try await timed.take(seconds: 0.2) else { return XCTFail("没有东西来：应当超时") }
        let waited = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(waited, 0.2, "等满了时限才说超时")
        XCTAssertLessThan(waited, 5, "到点就返回，不一直等")

        continuation.yield(3)
        guard case .element(3) = try await timed.take(seconds: 5) else { return XCTFail("超时之后才来的，下一次取得到") }
        continuation.finish()
        guard case .ended = try await timed.take(seconds: 5) else { return XCTFail("流到头了") }
        guard case .ended = try await timed.take(seconds: 5) else { return XCTFail("到头之后再取还是到头") }
    }
}
