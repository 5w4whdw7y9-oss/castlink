import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 边等边拨、封了顶的拨法（`VirtualClock.steps(of:upTo:)`）：一拍一拍走，走满上限就停，看多少眼都不再动。
///
/// 要它的原因在 `BoundedSteps` 的说明里：`waitUntil` 的条件里每看一眼拨一拍、不封顶，钟走多远就看机器忙不忙，
/// 被测的东西里别的定时器跟着到点。
final class VirtualClockBoundedStepsTests: XCTestCase {
    private final class Fired: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []

        func note(_ name: String) { lock.withLock { names.append(name) } }
        var all: [String] { lock.withLock { names } }
    }

    private static func millis(_ clock: VirtualClock) -> Int64 { clock.now().nanos / 1_000_000 }

    /// 一拍 100 毫秒、上限 250：走 100、100、50，之后不动。每一下说得出钟动没动。
    func testItWalksStrideByStrideAndStopsAtTheLimit() {
        let clock = VirtualClock()
        let steps = clock.steps(of: .milliseconds(100), upTo: .milliseconds(250))
        var readings: [Int64] = []
        var moved: [Bool] = []
        for _ in 0..<6 {
            moved.append(steps.next())
            readings.append(Self.millis(clock))
        }
        XCTAssertEqual(readings, [100, 200, 250, 250, 250, 250])
        XCTAssertEqual(moved, [true, true, true, false, false, false])
        XCTAssertEqual(steps.walkedSoFar, .milliseconds(250))
        XCTAssertTrue(steps.isSpent)
    }

    /// 要等的那只（1 秒）在上限以内，到点；被测的东西里别的那只（6 秒，判活那一类）在上限以外，看多少眼都不到点。
    /// 这就是封顶要的：换成条件里直接 `advance(by:)`，看到第 24 眼它就响了。
    func testATimerBeyondTheLimitNeverFiresHoweverManyTimesTheConditionIsChecked() {
        let clock = VirtualClock()
        let fired = Fired()
        _ = clock.schedule(after: .seconds(1)) { fired.note("稳住") }
        _ = clock.schedule(after: .seconds(6)) { fired.note("判活") }
        let steps = clock.steps(of: .milliseconds(250), upTo: .milliseconds(1_250))
        for _ in 0..<1_000 { steps.next() }
        XCTAssertEqual(fired.all, ["稳住"])
        XCTAssertEqual(Self.millis(clock), 1_250)
        XCTAssertEqual(clock.pendingDelays, [.milliseconds(4_750)], "判活那只还挂着，还剩 4.75 秒")
    }

    /// 还没走满的时候说得出走了多少、没走满。
    func testItSaysHowFarItHasWalked() {
        let clock = VirtualClock()
        let steps = clock.steps(of: .milliseconds(40), upTo: .milliseconds(100))
        XCTAssertEqual(steps.walkedSoFar, .milliseconds(0))
        XCTAssertFalse(steps.isSpent)
        steps.next()
        XCTAssertEqual(steps.walkedSoFar, .milliseconds(40))
        XCTAssertFalse(steps.isSpent)
        steps.next()
        steps.next()
        XCTAssertEqual(steps.walkedSoFar, .milliseconds(100))
        XCTAssertTrue(steps.isSpent)
    }

    /// 钟上别人拨的不算在它的上限里：它只管自己走的这几拍。
    func testWhatOthersAdvanceDoesNotCountAgainstTheLimit() {
        let clock = VirtualClock()
        let steps = clock.steps(of: .milliseconds(100), upTo: .milliseconds(200))
        clock.advance(by: .seconds(3))
        XCTAssertTrue(steps.next())
        XCTAssertTrue(steps.next())
        XCTAssertFalse(steps.next())
        XCTAssertEqual(Self.millis(clock), 3_200)
    }

    /// 上限是 0、一拍是 0 或者给了负数：一步不走。
    func testAZeroOrNegativeStrideOrLimitNeverMovesTheClock() {
        let clock = VirtualClock()
        let none = clock.steps(of: .milliseconds(100), upTo: .milliseconds(0))
        let still = clock.steps(of: .milliseconds(0), upTo: .seconds(1))
        let backwards = clock.steps(of: .milliseconds(-5), upTo: .seconds(1))
        let below = clock.steps(of: .milliseconds(100), upTo: .milliseconds(-1))
        for steps in [none, still, backwards, below] {
            XCTAssertFalse(steps.next())
            XCTAssertFalse(steps.next())
        }
        XCTAssertEqual(Self.millis(clock), 0)
        XCTAssertTrue(none.isSpent)
        XCTAssertTrue(below.isSpent)
    }

    /// 几处同时看（条件在别的线程上被叫）：加起来也不超过上限，上限以外的那只不响。
    func testChecksFromManyThreadsAtOnceTogetherStayWithinTheLimit() {
        let clock = VirtualClock()
        let fired = Fired()
        _ = clock.schedule(after: .milliseconds(1_000)) { fired.note("里面") }
        _ = clock.schedule(after: .milliseconds(1_001)) { fired.note("外面") }
        let steps = clock.steps(of: .milliseconds(7), upTo: .milliseconds(1_000))
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<200 { steps.next() }
        }
        XCTAssertEqual(Self.millis(clock), 1_000)
        XCTAssertEqual(steps.walkedSoFar, .milliseconds(1_000))
        XCTAssertEqual(fired.all, ["里面"])
    }
}
