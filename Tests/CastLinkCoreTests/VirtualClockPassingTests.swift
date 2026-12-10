import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 虚拟钟上「等那只闹钟挂上、正好拨过它」的两种走法：`advance(past:armedSince:)`（知道是哪一只）和
/// `passing(_:since:upTo:until:)`（要过几只说不准、可都是点了名的那几种）。给代替「等的条件里每看一眼拨
/// 一拍」用的：钟只走到点了名的闹钟到点为止，走多远不看机器忙不忙。
final class VirtualClockPassingTests: XCTestCase {
    private final class Fired: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func add(_ name: String) { lock.withLock { names.append(name) } }
        var all: [String] { lock.withLock { names } }
    }

    /// 时限给得很短的那几条用它：等不到是预期的。
    private static let brief = 0.05

    // MARK: advance(past:armedSince:)

    /// 记号之后挂上的那一只：正好拨过它，钟走的就是它的时长；回的记号是拨之前的，被叫醒的那一位续挂的认得出。
    func testItPassesExactlyTheTimerArmedAfterTheMark() async {
        let clock = VirtualClock()
        let fired = Fired()
        _ = clock.schedule(after: .seconds(1)) { fired.add("早就挂着的") }
        let mark = clock.scheduledCount
        _ = clock.schedule(after: .milliseconds(250)) {
            fired.add("退避")
            _ = clock.schedule(after: .milliseconds(250)) { fired.add("续挂的") }
        }

        let passed = await clock.advance(past: .milliseconds(250), armedSince: mark)
        XCTAssertTrue(passed.armed)
        XCTAssertEqual(fired.all, ["退避"], "只走到它到点：1 秒的那只没响")
        XCTAssertEqual(clock.now().nanos, 250_000_000)
        let next = await clock.newTimer(
            since: passed.mark, lasting: .milliseconds(250), withinSeconds: Self.brief)
        XCTAssertTrue(next, "被它叫醒时续挂的那一只，拿回来的记号认得出")
    }

    /// 回的记号是「拨之前」的：拨之前已经挂着的别的闹钟（拨过之后正好也剩这么久）不算被叫醒的那一位新挂的。
    func testTheMarkItHandsBackLeavesOutWhatWasArmedBeforeTheClockMoved() async {
        let clock = VirtualClock()
        let fired = Fired()
        let mark = clock.scheduledCount
        _ = clock.schedule(after: .milliseconds(250)) { fired.add("退避") }
        _ = clock.schedule(after: .milliseconds(500)) { fired.add("别人的") }

        let passed = await clock.advance(past: .milliseconds(250), armedSince: mark)
        XCTAssertTrue(passed.armed)
        XCTAssertEqual(fired.all, ["退避"])
        // 「别人的」那只现在也正好还剩 250 毫秒，可它是拨之前挂的。
        let next = await clock.newTimer(
            since: passed.mark, lasting: .milliseconds(250), withinSeconds: Self.brief)
        XCTAssertFalse(next, "拨之前就挂着的不算新挂的")
        XCTAssertEqual(passed.mark, mark + 2)
    }

    /// 它是之后才挂上的：等到它挂上再拨。
    func testItWaitsForTheTimerToBeArmed() async {
        let clock = VirtualClock()
        let fired = Fired()
        let mark = clock.scheduledCount
        let arming = Task {
            try? await Task.sleep(nanoseconds: 20_000_000)
            _ = clock.schedule(after: .seconds(2)) { fired.add("时限") }
        }
        let passed = await clock.advance(past: .seconds(2), armedSince: mark)
        await arming.value
        XCTAssertTrue(passed.armed)
        XCTAssertEqual(fired.all, ["时限"])
        XCTAssertEqual(clock.now().nanos, 2_000_000_000)
    }

    /// 没等到（记号之前挂的不算，时长对不上的不算）：不拨钟，说没等到，记号原样回来。
    func testWithoutSuchATimerTheClockDoesNotMove() async {
        let clock = VirtualClock()
        let fired = Fired()
        _ = clock.schedule(after: .milliseconds(250)) { fired.add("记号之前挂的") }
        let mark = clock.scheduledCount
        _ = clock.schedule(after: .seconds(1)) { fired.add("别的时长") }

        let passed = await clock.advance(
            past: .milliseconds(250), armedSince: mark, withinSeconds: Self.brief)
        XCTAssertFalse(passed.armed)
        XCTAssertEqual(passed.mark, mark)
        XCTAssertEqual(clock.now().nanos, 0)
        XCTAssertEqual(fired.all, [])
    }

    /// 配成 0 的等待：闹钟照挂，钟不动它不响；拨「0」就让它响，时刻不动。
    func testAZeroLengthTimerIsFiredWithoutMovingTheClock() async {
        let clock = VirtualClock()
        let fired = Fired()
        let mark = clock.scheduledCount
        _ = clock.schedule(after: .milliseconds(0)) { fired.add("零") }
        XCTAssertEqual(fired.all, [], "钟不动它不响")
        let passed = await clock.advance(past: .milliseconds(0), armedSince: mark)
        XCTAssertTrue(passed.armed)
        XCTAssertEqual(fired.all, ["零"])
        XCTAssertEqual(clock.now().nanos, 0)
    }

    // MARK: passing(_:since:upTo:until:)

    /// 条件靠一串点了名的闹钟才成立（连着三次退避，一次比一次长）：一只一只正好拨过，条件一成立就停——之后
    /// 挂上的、没点名的都不动。
    func testItPassesEachNamedTimerAsItIsArmedUntilTheConditionHolds() async {
        let clock = VirtualClock()
        let fired = Fired()
        _ = clock.schedule(after: .seconds(6)) { fired.add("判活") }
        let mark = clock.scheduledCount
        _ = clock.schedule(after: .milliseconds(100)) {
            fired.add("退避一")
            _ = clock.schedule(after: .milliseconds(200)) {
                fired.add("退避二")
                _ = clock.schedule(after: .milliseconds(400)) {
                    fired.add("退避三")
                    _ = clock.schedule(after: .milliseconds(100)) { fired.add("成立之后挂的") }
                }
            }
        }
        let spans: [TimeSpan] = [.milliseconds(100), .milliseconds(200), .milliseconds(400)]
        let outcome = await clock.passing(spans, since: mark, upTo: 8) { fired.all.contains("退避三") }
        XCTAssertTrue(outcome.reached)
        XCTAssertEqual(outcome.passed, spans)
        XCTAssertEqual(fired.all, ["退避一", "退避二", "退避三"], "条件成立就停；6 秒的那只没响")
        XCTAssertEqual(clock.now().nanos, 700_000_000)
    }

    /// 条件本来就成立：一只都不拨。
    func testNothingIsPassedWhenTheConditionAlreadyHolds() async {
        let clock = VirtualClock()
        let fired = Fired()
        let mark = clock.scheduledCount
        _ = clock.schedule(after: .milliseconds(100)) { fired.add("退避") }
        let outcome = await clock.passing([.milliseconds(100)], since: mark, upTo: 8) { true }
        XCTAssertEqual(outcome, VirtualClock.Passing(reached: true, passed: []))
        XCTAssertEqual(fired.all, [])
        XCTAssertEqual(clock.now().nanos, 0)
    }

    /// 没点名的、记号之前挂的都不拨：条件不成立就等到时限，说没成立。
    func testTimersThatWereNotNamedAreLeftAlone() async {
        let clock = VirtualClock()
        let fired = Fired()
        _ = clock.schedule(after: .milliseconds(100)) { fired.add("记号之前挂的") }
        let mark = clock.scheduledCount
        _ = clock.schedule(after: .seconds(1)) { fired.add("没点名的") }
        let named: [TimeSpan] = [.milliseconds(100)]
        let outcome = await clock.passing(named, since: mark, upTo: 8, withinSeconds: Self.brief) {
            !fired.all.isEmpty
        }
        XCTAssertEqual(outcome, VirtualClock.Passing(reached: false, passed: []))
        XCTAssertEqual(clock.now().nanos, 0)
        XCTAssertEqual(fired.all, [])
    }

    /// 最多拨 `limit` 只：点了名的闹钟一只接一只没完没了地挂，拨满了就只等不拨。
    func testNoMoreThanTheLimitArePassed() async {
        let clock = VirtualClock()
        let fired = Fired()
        let mark = clock.scheduledCount
        @Sendable func again() {
            _ = clock.schedule(after: .milliseconds(50)) {
                fired.add("又一只")
                again()
            }
        }
        again()
        let named: [TimeSpan] = [.milliseconds(50)]
        let outcome = await clock.passing(named, since: mark, upTo: 3, withinSeconds: Self.brief) {
            false
        }
        XCTAssertFalse(outcome.reached)
        XCTAssertEqual(outcome.passed.count, 3)
        XCTAssertEqual(fired.all.count, 3)
        XCTAssertEqual(clock.now().nanos, 150_000_000)
    }

    /// 那只闹钟是过一会儿才挂上的（被测的那几个任务要真的轮到才跑）：等它挂上再拨，不抢在前头。
    func testATimerArmedLaterIsStillPassed() async {
        let clock = VirtualClock()
        let fired = Fired()
        let mark = clock.scheduledCount
        let arming = Task {
            try? await Task.sleep(nanoseconds: 30_000_000)
            _ = clock.schedule(after: .milliseconds(500)) { fired.add("隔一会儿重发的那一只") }
        }
        let outcome = await clock.passing([.milliseconds(500)], since: mark, upTo: 2) { !fired.all.isEmpty }
        await arming.value
        XCTAssertEqual(outcome, VirtualClock.Passing(reached: true, passed: [.milliseconds(500)]))
        XCTAssertEqual(clock.now().nanos, 500_000_000)
    }
}
