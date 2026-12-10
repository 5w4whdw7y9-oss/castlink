import CastLinkCore
import Foundation
import XCTest

/// 一次性信号：发出之后，正在等的和之后才来等的都立刻通过；等待响应任务取消。
final class OneShotSignalTests: XCTestCase {
    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Bool] = []
        var all: [Bool] { lock.withLock { values } }
        func add(_ value: Bool) { lock.withLock { values.append(value) } }
    }

    func testFiringWakesEveryWaiter() async throws {
        let signal = OneShotSignal()
        let results = Results()
        let waiters = (0..<5).map { _ in Task { results.add(await signal.wait()) } }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(results.all, [], "信号没发，都还在等")
        XCTAssertFalse(signal.isFired)

        signal.fire()
        try await waitUntil("五个等待者都通过", timeoutSeconds: 5) { results.all.count == 5 }
        XCTAssertEqual(results.all, Array(repeating: true, count: 5))
        XCTAssertTrue(signal.isFired)
        for waiter in waiters { await waiter.value }
    }

    func testWaitingAfterTheSignalFiredReturnsAtOnce() async throws {
        let signal = OneShotSignal()
        signal.fire()
        signal.fire()
        let passed = Results()
        Task { passed.add(await signal.wait()) }
        try await waitUntil("发过之后才来等的立刻通过", timeoutSeconds: 5) { passed.all == [true] }
    }

    func testACancelledWaiterGetsFalseAndTheOthersKeepWaiting() async throws {
        let signal = OneShotSignal()
        let cancelled = Results()
        let patient = Results()
        let leaving = Task { cancelled.add(await signal.wait()) }
        let staying = Task { patient.add(await signal.wait()) }
        try await Task.sleep(nanoseconds: 20_000_000)

        leaving.cancel()
        try await waitUntil("被取消的等待者立刻返回 false", timeoutSeconds: 5) { cancelled.all == [false] }
        XCTAssertEqual(patient.all, [], "别人被取消，不影响还在等的")

        signal.fire()
        try await waitUntil("还在等的那个通过", timeoutSeconds: 5) { patient.all == [true] }
        await staying.value
    }

    /// 还没来得及登记就已经被取消：登记时当场返回，不能挂在那里等一个也许永远不来的信号。
    func testWaitingInAnAlreadyCancelledTaskReturnsAtOnce() async throws {
        let signal = OneShotSignal()
        let results = Results()
        let task = Task {
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
            results.add(await signal.wait())
        }
        task.cancel()
        try await waitUntil("已被取消的任务来等：立刻返回", timeoutSeconds: 5) { results.all == [false] }
        XCTAssertFalse(signal.isFired)
    }

    /// 取消与发信号同时发生，反复做：每个等待者都恰好返回一次，不挂住、不重复。
    func testCancellationRacingWithFiringResumesEveryWaiterExactlyOnce() async throws {
        for _ in 0..<300 {
            let signal = OneShotSignal()
            let results = Results()
            let waiters = (0..<4).map { _ in Task { results.add(await signal.wait()) } }
            let jitter = UInt64.random(in: 0...100_000)
            async let firing: Void = {
                try? await Task.sleep(nanoseconds: jitter)
                signal.fire()
            }()
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...100_000))
            waiters.forEach { $0.cancel() }
            await firing
            try await waitUntil("四个等待者都有结果", timeoutSeconds: 5) { results.all.count == 4 }
            for waiter in waiters { await waiter.value }
            XCTAssertEqual(results.all.count, 4)
        }
    }
}
