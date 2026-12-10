import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 虚拟钟自带的等法 `newTimer(since:lasting:withinSeconds:)`：用例拨钟之前，等的是「记号之后新挂上、此刻还挂着
/// 的那只闹钟」，不是「钟上碰巧有一只还剩这么久的」。
final class VirtualClockNewTimerTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    /// 时限给得很短的那几条用它：等不到是预期的。
    private static let brief = 0.05

    /// 等那一位确实排上了队。最多等 2 秒：排不上说明它没在等（实现错了、当场就回来了），由紧跟着的断言说出来，
    /// 不在这里空转。
    private func queued(_ clock: VirtualClock) async {
        for _ in 0..<2000 where clock.timerWaiterCount == 0 {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// 记号之后已经挂上了：当场回 true。时长对不上的不算。
    func testATimerAlreadyScheduledAfterTheMarkCountsAtOnce() async {
        let clock = VirtualClock()
        let mark = clock.scheduledCount
        _ = clock.schedule(after: .seconds(1)) {}

        let any = await clock.newTimer(since: mark)
        XCTAssertTrue(any)
        let exact = await clock.newTimer(since: mark, lasting: .seconds(1))
        XCTAssertTrue(exact)
        let wrong = await clock.newTimer(since: mark, lasting: .seconds(2), withinSeconds: Self.brief)
        XCTAssertFalse(wrong, "新挂的那只剩 1 秒，不是 2 秒")
        XCTAssertEqual(clock.timerWaiterCount, 0, "等到了的、到时限了的都不留")
    }

    /// 这个等法要治的那种看走眼：记号之前就挂着的闹钟，哪怕正好也剩这么久，不算。
    func testATimerFromBeforeTheMarkDoesNotCountEvenWithTheSameTimeLeft() async {
        let clock = VirtualClock()
        _ = clock.schedule(after: .seconds(1)) {}
        XCTAssertEqual(clock.pendingDelays, [.seconds(1)], "前提：照老办法看，钟上确实有一只还剩 1 秒的")
        let mark = clock.scheduledCount

        let stale = await clock.newTimer(since: mark, lasting: .seconds(1), withinSeconds: Self.brief)
        XCTAssertFalse(stale, "那是记号之前挂的")

        _ = clock.schedule(after: .seconds(1)) {}
        let fresh = await clock.newTimer(since: mark, lasting: .seconds(1))
        XCTAssertTrue(fresh, "记号之后又挂了一只")
    }

    /// 挂上又撤掉的（被撤的任务一闪而过的那种）不算；之后真挂上的那一只才算。
    func testANewTimerThatWasCancelledDoesNotCount() async {
        let clock = VirtualClock()
        let mark = clock.scheduledCount
        clock.schedule(after: .seconds(2)) {}.cancel()
        XCTAssertEqual(clock.scheduledCount, mark + 1, "前提：照数个数的办法，它算挂过一只")

        let flash = await clock.newTimer(since: mark, lasting: .seconds(2), withinSeconds: Self.brief)
        XCTAssertFalse(flash, "已经撤了")
        _ = clock.schedule(after: .seconds(2)) {}
        let real = await clock.newTimer(since: mark, lasting: .seconds(2))
        XCTAssertTrue(real)
    }

    /// 还没挂上就先等着：挂上的那一下当场叫醒（不是隔一会儿看一眼——时限给 30 秒，回来却只用了一眨眼）。
    func testAWaiterIsWokenTheMomentTheTimerIsScheduled() async {
        let clock = VirtualClock()
        let mark = clock.scheduledCount
        let started = DispatchTime.now().uptimeNanoseconds
        async let woken = clock.newTimer(since: mark, lasting: .seconds(3), withinSeconds: 30)
        // 等它确实排上了队，再去挂。
        await queued(clock)
        XCTAssertEqual(clock.timerWaiterCount, 1, "前提：还没有新闹钟，它在等")
        _ = clock.schedule(after: .seconds(1)) {}
        XCTAssertEqual(clock.timerWaiterCount, 1, "挂的是 1 秒的：它等的是 3 秒的，接着等")
        _ = clock.schedule(after: .seconds(3)) {}

        let result = await woken
        XCTAssertTrue(result)
        let waited = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        XCTAssertLessThan(waited, 10, "是被叫醒的，不是等到时限")
        XCTAssertEqual(clock.timerWaiterCount, 0)
    }

    /// 仿真设施自己挂的（虚拟车机的心跳之类）不算。
    func testFixtureTimersDoNotCount() async {
        let clock = VirtualClock()
        let mark = clock.scheduledCount
        _ = clock.scheduleForFixture(after: .seconds(1)) {}
        let fixture = await clock.newTimer(since: mark, withinSeconds: Self.brief)
        XCTAssertFalse(fixture)
    }

    /// 「还剩多久」是此刻的：新闹钟挂的是 3 秒，钟走了 1 秒之后，等「还剩 2 秒」的那位被叫醒。
    func testTheTimeLeftIsReadNowSoAdvancingCanSatisfyAWaiter() async {
        let clock = VirtualClock()
        let mark = clock.scheduledCount
        _ = clock.schedule(after: .seconds(3)) {}
        async let woken = clock.newTimer(since: mark, lasting: .seconds(2), withinSeconds: 30)
        await queued(clock)
        XCTAssertEqual(clock.timerWaiterCount, 1, "前提：新挂的那只还剩 3 秒，它在等")
        clock.advance(by: .seconds(1))
        let result = await woken
        XCTAssertTrue(result)
    }

    /// 一拍一拍拨：被叫醒的那位每一拍续挂下一只。旁边另有一只每一拍都「碰巧也剩 1 秒」的闹钟——照老办法
    /// （钟上有没有一只剩 1 秒的）每一拍都会当场放行，这里等的始终是新挂的那一只。
    func testSteppingWaitsForTheReArmEachBeat() async {
        let clock = VirtualClock()
        let beats = Counter()
        // 被测的那一位：每一拍醒来，隔一小会儿（真时间）才数一下、把下一只挂上。
        let mark = clock.scheduledCount
        let ticking = Task {
            while !Task.isCancelled {
                await clock.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                // 醒来之后磨蹭一会儿（真时间）才数、才续挂：拨钟的那一头要是没等它续挂就往下走，这里看得出来。
                try? await Task.sleep(nanoseconds: 3_000_000)
                beats.add()
            }
        }
        let armed = await clock.newTimer(since: mark, lasting: .seconds(1))
        XCTAssertTrue(armed)
        // 旁边那一只：5 秒后到，所以第 4 拍之前它正好也剩 1 秒。
        _ = clock.schedule(after: .seconds(5)) {}

        for beat in 1...4 {
            let rearmed = await clock.advance(by: .seconds(1), thenAwaitTimer: .seconds(1))
            XCTAssertTrue(rearmed, "第 \(beat) 拍之后下一只挂上了")
            XCTAssertEqual(beats.count, beat, "第 \(beat) 拍：它醒过 \(beat) 次——没有哪一拍拨在它续挂之前")
        }
        ticking.cancel()
        clock.advance(by: .seconds(1))
        await ticking.value
    }
}
