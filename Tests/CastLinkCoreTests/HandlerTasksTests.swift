import CastLinkCore
import Foundation
import XCTest

@testable import CarPlayLoopback

/// `HandlerTasks`：每条连接一个任务，走完自己除名；喊停时取消、等它们走完。
final class HandlerTasksTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    /// 走完的任务不留在册上：来过多少条连接都一样（不然每来过一条就多攒一笔）。
    func testFinishedTasksAreNotKept() async throws {
        let tasks = HandlerTasks()
        let done = Counter()
        for _ in 0..<2_000 { tasks.run { done.add() } }
        await tasks.waitAll()
        XCTAssertEqual(done.value, 2_000, "每个任务都跑了")
        try await waitUntil("走完的都除了名") { tasks.count == 0 }
    }

    /// 还没走完的记着；`waitAll()` 等到它们走完才返回，等的时候新登记进来的也等。
    func testWaitAllWaitsForTheOnesStillRunningIncludingLateComers() async throws {
        let tasks = HandlerTasks()
        let (gate, lateGate) = (OneShotSignal(), OneShotSignal())
        let finished = Counter()
        tasks.run {
            _ = await gate.wait()
            // 走完之前又登记进来一个。
            tasks.run {
                _ = await lateGate.wait()
                finished.add()
            }
            finished.add()
        }
        XCTAssertEqual(tasks.count, 1)
        let waiting = Task { await tasks.waitAll() }
        let waited = Counter()
        Task {
            await waiting.value
            waited.add()
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(waited.value, 0, "还有任务没走完：不返回")
        gate.fire()
        try await waitUntil("第一个走完、后来的那个登记上了") { finished.value == 1 && tasks.count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(waited.value, 0, "后来登记的那个还没走完：还是不返回")
        lateGate.fire()
        await waiting.value
        XCTAssertEqual(finished.value, 2)
        try await waitUntil("都除了名") { tasks.count == 0 }
    }

    /// `cancelAll()` 把还没走完的都取消；它们各自收尾。没有任务时两样都当场返回。
    func testCancelAllCancelsWhatIsStillRunning() async throws {
        let tasks = HandlerTasks()
        tasks.cancelAll()
        await tasks.waitAll()

        let cancelled = Counter()
        for _ in 0..<5 {
            tasks.run {
                // 一直等到被取消。
                _ = await OneShotSignal().wait()
                if Task.isCancelled { cancelled.add() }
            }
        }
        XCTAssertEqual(tasks.count, 5)
        tasks.cancelAll()
        await tasks.waitAll()
        XCTAssertEqual(cancelled.value, 5)
        try await waitUntil("都除了名") { tasks.count == 0 }
    }
}
