import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 发令枪：两个线程都在原地打转等它响，响了同时起跑。用来让两件事尽量撞在同一刻。
private final class StartingGun: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() { lock.withLock { fired = true } }

    func wait() {
        while !lock.withLock({ fired }) {}
    }
}

/// `TimeSource.sleep(for:)`：按注入的时钟睡，到点醒，取消也醒，不留下定时器。
final class ClockSleepTests: XCTestCase {
    /// 包着虚拟时钟，另外记下一共排过几个定时器（`pendingCount` 只看得到还挂着的）。
    private final class CountingClock: TimeSource, @unchecked Sendable {
        let base = VirtualClock()
        private let lock = NSLock()
        private var scheduled = 0

        var scheduledCount: Int { lock.withLock { scheduled } }

        func now() -> Instant { base.now() }

        func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
            lock.withLock { scheduled += 1 }
            return base.schedule(after: after, work)
        }
    }

    func testSleepEndsWhenTheClockReachesTheTime() async throws {
        let clock = CountingClock()
        let sleeper = Task { await clock.sleep(for: .milliseconds(100)) }
        try await waitUntil("定时器挂上", timeoutSeconds: 10) { clock.base.pendingCount == 1 }

        clock.base.advance(by: .milliseconds(99))
        XCTAssertEqual(clock.base.pendingCount, 1, "差 1 毫秒：定时器还挂着，没醒")
        clock.base.advance(by: .milliseconds(1))
        try await withTimeout("到点醒来", seconds: 10) { await sleeper.value }
        XCTAssertEqual(clock.scheduledCount, 1)
    }

    func testCancellationEndsTheSleepAtOnceAndRemovesTheTimer() async throws {
        let clock = CountingClock()
        let sleeper = Task { await clock.sleep(for: .seconds(3600)) }
        try await waitUntil("定时器挂上", timeoutSeconds: 10) { clock.base.pendingCount == 1 }

        sleeper.cancel()
        try await withTimeout("取消后立刻醒来，不等时钟", seconds: 10) { await sleeper.value }
        XCTAssertEqual(clock.base.pendingCount, 0, "定时器已撤")
    }

    /// 进来时任务已经被取消：直接返回，连定时器都不排（否则时钟上会闪过一个马上又被撤掉的定时器，
    /// 数定时器的用例会被它晃到）。
    func testAnAlreadyCancelledTaskReturnsWithoutEverArmingATimer() async throws {
        let clock = CountingClock()
        let sleeper = Task {
            while !Task.isCancelled { await Task.yield() }
            await clock.sleep(for: .seconds(3600))
        }
        sleeper.cancel()
        try await withTimeout("已取消的任务不睡", seconds: 10) { await sleeper.value }
        XCTAssertEqual(clock.scheduledCount, 0, "一个定时器都没排过")
    }

    /// 到点和取消从两个线程同时来叫醒同一次睡眠，撞很多次：不能卡住（叫醒抢在睡下之前到的次序也得醒），
    /// 也不能叫醒两次（那会当场崩）。一半的轮次等定时器挂上之后两头同时放行，另一半不等，
    /// 两种先后都撞得到。
    func testTheClockAndCancellationWakingTheSameSleepTogetherNeverHangs() async throws {
        try await withTimeout("到点与取消同时发生 4000 次", seconds: 120) {
            for round in 0..<4000 {
                let clock = VirtualClock()
                let sleeper = Task { await clock.sleep(for: .milliseconds(10)) }
                if round.isMultiple(of: 2) {
                    while clock.pendingCount == 0 { await Task.yield() }
                }
                let start = StartingGun()
                let advancing = Task.detached {
                    start.wait()
                    clock.advance(by: .milliseconds(10))
                }
                let cancelling = Task.detached {
                    start.wait()
                    sleeper.cancel()
                }
                start.fire()
                await advancing.value
                await cancelling.value
                await sleeper.value
            }
        }
    }

    func testANonPositiveDurationReturnsAtOnceWithoutATimer() async {
        let clock = CountingClock()
        await clock.sleep(for: .milliseconds(0))
        await clock.sleep(for: TimeSpan(nanos: -5))
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    /// 排定定时器的当场同步触发回调时：不会在 `Nap` 的锁上互相等死，也不会重复恢复续体。
    func testAClockThatFiresSynchronouslyInsideScheduleDoesNotDeadlock() async throws {
        final class ImmediateClock: TimeSource, @unchecked Sendable {
            private let lock = NSLock()
            private var cancelled = 0
            var cancelCount: Int { lock.withLock { cancelled } }

            private struct Token: CancelToken {
                let onCancel: @Sendable () -> Void
                func cancel() { onCancel() }
            }

            func now() -> Instant { Instant(nanos: 0) }

            func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
                work()
                return Token { [weak self] in self?.lock.withLock { self?.cancelled += 1 } }
            }
        }

        let clock = ImmediateClock()
        try await withTimeout("同步触发的时钟不死锁", seconds: 5) {
            await clock.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(clock.cancelCount, 1)
    }
}
