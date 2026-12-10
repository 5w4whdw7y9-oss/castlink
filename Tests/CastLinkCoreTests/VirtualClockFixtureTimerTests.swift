import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 虚拟时钟上「仿真设施自己的定时器」：到点和别的一样按先后触发，但不算进用例拿来判断
/// 「被测代码挂上了定时器」的那两个读数。
final class VirtualClockFixtureTimerTests: XCTestCase {
    /// 按触发的先后记下名字。
    private final class Order: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []

        func note(_ name: String) { lock.withLock { names.append(name) } }
        var value: [String] { lock.withLock { names } }
    }

    /// 记下经它排了几个定时器的时钟（不是虚拟时钟）。
    private final class PlainClock: TimeSource, @unchecked Sendable {
        private struct Token: CancelToken {
            func cancel() {}
        }
        private let lock = NSLock()
        private var scheduled: [TimeSpan] = []

        var delays: [TimeSpan] { lock.withLock { scheduled } }

        func now() -> Instant { Instant(nanos: 42) }

        func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
            lock.withLock { scheduled.append(after) }
            return Token()
        }
    }

    /// 仿真设施自己挂着的定时器各还有多久到期，另有一个读数（从近到远）：用例拿它认「对端就位了」。被测代码
    /// 挂的不在里面；拨过钟之后是剩下的时间；撤掉的、到点的不在了。
    func testFixtureTimersHaveTheirOwnListOfRemainingDelays() {
        let clock = VirtualClock()
        _ = clock.schedule(after: .milliseconds(300)) {}
        let silence = clock.scheduleForFixture(after: .seconds(10)) {}
        _ = clock.scheduleForFixture(after: .seconds(3)) {}
        XCTAssertEqual(clock.fixturePendingDelays, [.seconds(3), .seconds(10)])
        XCTAssertEqual(clock.pendingDelays, [.milliseconds(300)])
        clock.advance(by: .seconds(1))
        XCTAssertEqual(clock.fixturePendingDelays, [.seconds(2), .seconds(9)])
        silence.cancel()
        clock.advance(by: .seconds(2))
        XCTAssertEqual(clock.fixturePendingDelays, [])
    }

    func testFixtureTimersAreNotCountedAmongTheCodeUnderTestsTimers() {
        let clock = VirtualClock()
        _ = clock.schedule(after: .milliseconds(300)) {}
        let heartbeat = clock.scheduleForFixture(after: .seconds(3)) {}
        _ = clock.scheduleForFixture(after: .seconds(1)) {}

        XCTAssertEqual(clock.pendingCount, 1, "只数被测代码挂的那一个")
        XCTAssertEqual(clock.pendingDelays, [.milliseconds(300)])
        XCTAssertEqual(clock.fixturePendingCount, 2)

        heartbeat.cancel()
        XCTAssertEqual(clock.fixturePendingCount, 1, "撤掉的不再挂着")
        XCTAssertEqual(clock.pendingCount, 1)

        clock.advance(by: .seconds(5))
        XCTAssertEqual(clock.pendingCount, 0)
        XCTAssertEqual(clock.fixturePendingCount, 0)
    }

    func testBothKindsFireInOrderOfTheirDueTimes() {
        let clock = VirtualClock()
        let order = Order()
        _ = clock.schedule(after: .milliseconds(30)) { order.note("被测代码 30") }
        _ = clock.scheduleForFixture(after: .milliseconds(20)) { order.note("设施 20") }
        _ = clock.schedule(after: .milliseconds(10)) { order.note("被测代码 10") }
        _ = clock.scheduleForFixture(after: .milliseconds(40)) { order.note("设施 40") }
        let cancelled = clock.scheduleForFixture(after: .milliseconds(25)) { order.note("撤掉的") }
        cancelled.cancel()

        clock.advance(by: .milliseconds(35))
        XCTAssertEqual(order.value, ["被测代码 10", "设施 20", "被测代码 30"], "没到点的不触发，撤掉的不触发")
        XCTAssertEqual(clock.fixturePendingCount, 1)

        clock.advance(by: .milliseconds(5))
        XCTAssertEqual(order.value.last, "设施 40")
    }

    /// 到点的回调里当场再挂一个（周期性的心跳就是这么写的）：新挂的那个也按它的到期时间参加同一次拨钟。
    func testAFixtureTimerRearmedFromItsCallbackKeepsItsPeriodWithinOneAdvance() {
        let clock = VirtualClock()
        let order = Order()
        final class Beat: @unchecked Sendable {
            let clock: VirtualClock
            let order: Order
            init(clock: VirtualClock, order: Order) {
                self.clock = clock
                self.order = order
            }
            func arm() {
                _ = clock.scheduleForFixture(after: .seconds(3)) { [self] in
                    order.note("心跳 \(clock.now().nanos / 1_000_000_000)")
                    arm()
                }
            }
        }
        Beat(clock: clock, order: order).arm()

        clock.advance(by: .seconds(10))
        XCTAssertEqual(order.value, ["心跳 3", "心跳 6", "心跳 9"])
        XCTAssertEqual(clock.fixturePendingCount, 1)
        XCTAssertEqual(clock.pendingCount, 0)
    }

    func testSleepingOnAFixtureClockDoesNotShowUpInPendingCount() async throws {
        let clock = VirtualClock()
        let fixture = FixtureClock(clock)
        XCTAssertEqual(fixture.now(), clock.now())

        let sleeper = Task { await fixture.sleep(for: .milliseconds(100)) }
        try await waitUntil("设施的定时器挂上") { clock.fixturePendingCount == 1 }
        XCTAssertEqual(clock.pendingCount, 0)
        XCTAssertEqual(clock.pendingDelays, [])

        clock.advance(by: .milliseconds(100))
        await sleeper.value
        XCTAssertEqual(clock.fixturePendingCount, 0)
        XCTAssertEqual(fixture.now(), Instant(nanos: 100_000_000))
    }

    func testACancelledSleepOnAFixtureClockLeavesNoTimerBehind() async throws {
        let clock = VirtualClock()
        let fixture = FixtureClock(clock)
        let sleeper = Task { await fixture.sleep(for: .seconds(3)) }
        try await waitUntil("设施的定时器挂上") { clock.fixturePendingCount == 1 }
        sleeper.cancel()
        await sleeper.value
        XCTAssertEqual(clock.fixturePendingCount, 0)
    }

    /// 等待超时的时候打出来的那段话：哪只钟、读数多少、谁挂着几个定时器、各自多久之后到期。
    func testLiveClocksDescribeTheirReadingAndWhatIsPendingOnThem() {
        let clock = VirtualClock()
        clock.advance(by: .milliseconds(250))
        _ = clock.schedule(after: .seconds(3)) {}
        _ = clock.schedule(after: .milliseconds(100)) {}
        _ = clock.scheduleForFixture(after: .seconds(1)) {}
        let text = VirtualClock.describeLiveClocks()
        XCTAssertTrue(
            text.contains("读数 0.250 秒，被测代码挂着 2 个定时器（0.100 秒后、3.000 秒后），仿真设施挂着 1 个（1.000 秒后）"),
            text)

        // 别的用例没放掉的钟也会列出来，所以只看有没有这一只；放掉之后它不再出现。
        let idle = VirtualClock()
        idle.advance(by: .seconds(7))
        XCTAssertTrue(VirtualClock.describeLiveClocks().contains("读数 7.000 秒，被测代码没有挂定时器"))
    }

    func testAClockThatIsGoneIsNoLongerDescribed() {
        do {
            let clock = VirtualClock()
            clock.advance(by: .milliseconds(123_456))
            XCTAssertTrue(VirtualClock.describeLiveClocks().contains("读数 123.456 秒"))
        }
        XCTAssertFalse(VirtualClock.describeLiveClocks().contains("读数 123.456 秒"))
    }

    /// 只列最近建的那几只，更早的只说还有几只：一个测试进程跑到后面，前面的用例没放掉的钟有几百只，全列出来
    /// 等待超时的那段话就没法看了；这一条用例自己的钟总是最后建的。
    func testOnlyTheMostRecentClocksAreListedAndTheRestAreCounted() throws {
        let clocks = (0..<20).map { index -> VirtualClock in
            let clock = VirtualClock()
            clock.advance(by: TimeSpan(nanos: Int64(777_000 + index) * 1_000_000))
            return clock
        }
        let text = VirtualClock.describeLiveClocks()
        let listed = (0..<clocks.count).filter { text.contains(String(format: "读数 777.%03d 秒", $0)) }
        XCTAssertFalse(listed.isEmpty, text)
        XCTAssertLessThan(listed.count, clocks.count, "二十只没有全列：\(text)")
        XCTAssertEqual(listed, Array((clocks.count - listed.count)..<clocks.count), "列的是最后建的那几只：\(text)")
        // 别的用例没放掉的也算在「更早建的」里，所以只看不少于这一条自己没列的那几只。
        XCTAssertTrue(text.contains("更早建的还有 "), text)
        let counted = try XCTUnwrap(text.components(separatedBy: "更早建的还有 ").last, text)
        XCTAssertGreaterThanOrEqual(
            Int(counted.prefix { $0.isNumber }) ?? 0, clocks.count - listed.count, text)
    }

    /// 不是虚拟时钟的（真实时间）照常用那只钟自己的定时器；包两层和包一层一样。
    func testOtherClocksAreUsedAsTheyAre() {
        let plain = PlainClock()
        let fixture = FixtureClock(FixtureClock(plain))
        XCTAssertTrue(fixture.base is PlainClock, "已经包过的不再包一层")
        XCTAssertEqual(fixture.now(), Instant(nanos: 42))
        _ = fixture.schedule(after: .milliseconds(7)) {}
        XCTAssertEqual(plain.delays, [.milliseconds(7)])
    }
}
