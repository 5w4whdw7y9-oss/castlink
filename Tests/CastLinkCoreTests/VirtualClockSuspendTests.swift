import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 虚拟时钟的「进程被挂起、再醒来」（`suspendAndWake(for:)`）：读数先一口气拨过去，过了期的定时器再一次触发。
///
/// 和 `advance(by:)` 的差别，就是真机上「进程被冻住一段时间」和「时间照常流过」的差别：醒来时每个回调读到的都是
/// 醒来的时刻、各自独立的几只连着到点、续挂的从醒来的时刻算起。被测代码在这两种情形下做的事可以不一样
/// （比如 3 / 6 / 9 秒三只独立的重发定时器，挂起 10 秒醒来同一毫秒连发三条）——这里钉的是钟自己
/// 摆出来的样子对不对。
final class VirtualClockSuspendTests: XCTestCase {
    /// 按先后记下发生的事。
    private final class Journal: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []

        func note(_ entry: String) { lock.withLock { entries.append(entry) } }
        var all: [String] { lock.withLock { entries } }
    }

    /// 过了期的每一只读到的都是醒来的时刻，中间没有时间流过；没到期的留着。同样的几只用 `advance` 走，各自读到的
    /// 是自己的到期时刻。
    func testEveryOverdueTimerSeesTheMomentOfWaking() {
        func arm(_ clock: VirtualClock, _ journal: Journal) {
            for after in [3, 6, 9] as [Int64] {
                _ = clock.schedule(after: .seconds(after)) {
                    journal.note("\(after) 秒的在 \(seconds(clock.now()))")
                }
            }
            _ = clock.schedule(after: .seconds(15)) { journal.note("15 秒的不该触发") }
        }

        let (frozen, woke) = (VirtualClock(), Journal())
        arm(frozen, woke)
        frozen.suspendAndWake(for: .seconds(10))
        XCTAssertEqual(woke.all, ["3 秒的在 10.0", "6 秒的在 10.0", "9 秒的在 10.0"])
        XCTAssertEqual(frozen.now(), Instant(nanos: 10_000_000_000))
        XCTAssertEqual(frozen.pendingDelays, [.seconds(5)], "没到期的留着，剩下的时间少了挂起的那一段")

        let (running, walked) = (VirtualClock(), Journal())
        arm(running, walked)
        running.advance(by: .seconds(10))
        XCTAssertEqual(walked.all, ["3 秒的在 3.0", "6 秒的在 6.0", "9 秒的在 9.0"], "对照：时间照常流过")
    }

    /// 醒来到点的那几只按到期的先后触发，同一时刻到期的按挂上的先后——和挂的次序无关。
    func testOverdueTimersFireInTheOrderTheyWereDue() {
        let clock = VirtualClock()
        let journal = Journal()
        _ = clock.schedule(after: .seconds(7)) { journal.note("7") }
        _ = clock.schedule(after: .seconds(2)) { journal.note("2") }
        _ = clock.schedule(after: .seconds(7)) { journal.note("7（后挂的）") }
        _ = clock.schedule(after: .seconds(5)) { journal.note("5") }
        _ = clock.schedule(after: .seconds(0)) { journal.note("0") }

        clock.suspendAndWake(for: .seconds(8))
        XCTAssertEqual(journal.all, ["0", "2", "5", "7", "7（后挂的）"])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 回调里续挂的定时器从醒来的时刻算起，不在这一次里触发：一只「到点就续挂 1 秒」的，挂起 10 秒醒来只响一次，
    /// 下一只还剩整 1 秒。同样的写法 `advance` 走 10 秒响 10 次。
    func testATimerRearmedOnWakingCountsFromTheMomentOfWaking() {
        @Sendable func tick(_ clock: VirtualClock, _ journal: Journal) {
            _ = clock.schedule(after: .seconds(1)) {
                journal.note("\(seconds(clock.now()))")
                tick(clock, journal)
            }
        }

        let (frozen, woke) = (VirtualClock(), Journal())
        tick(frozen, woke)
        frozen.suspendAndWake(for: .seconds(10))
        XCTAssertEqual(woke.all, ["10.0"], "挂起再醒来：只响一次")
        XCTAssertEqual(frozen.pendingDelays, [.seconds(1)], "续挂的那只从醒来的时刻算起")
        frozen.advance(by: .seconds(1))
        XCTAssertEqual(woke.all, ["10.0", "11.0"], "之后照常一秒一次")

        let (running, walked) = (VirtualClock(), Journal())
        tick(running, walked)
        running.advance(by: .seconds(10))
        XCTAssertEqual(walked.all, (1...10).map { "\($0).0" }, "对照：时间照常流过，一秒一次响了 10 次")
    }

    /// 醒来的回调里挂的「立刻就做」（时长为 0）在这一次里做掉，排在本来就过了期的那几只后面——和拨钟时一样，
    /// 这一次返回时没有哪只过了期还挂着。
    func testWhatAWakingTimerSchedulesForRightNowRunsInTheSameWake() {
        let clock = VirtualClock()
        let journal = Journal()
        _ = clock.schedule(after: .seconds(2)) {
            journal.note("2 秒的")
            _ = clock.schedule(after: .milliseconds(0)) { journal.note("回调里挂的、立刻做的") }
            _ = clock.schedule(after: .milliseconds(1)) { journal.note("回调里挂的 1 毫秒的，不该触发") }
        }
        _ = clock.schedule(after: .seconds(4)) { journal.note("4 秒的") }

        clock.suspendAndWake(for: .seconds(5))
        XCTAssertEqual(journal.all, ["2 秒的", "4 秒的", "回调里挂的、立刻做的"])
        XCTAssertEqual(clock.pendingDelays, [.milliseconds(1)])
    }

    /// 仿真设施自己挂的定时器（用例里的「对端」）和被测代码的一样：过了期的醒来时触发一次，按到期的先后排在一起。
    /// 真的对端没被冻住——这一条钉的是这只钟现在的做法，说明见 `suspendAndWake(for:)`。
    func testTheFixturesOwnTimersWakeTheSameWay() {
        let clock = VirtualClock()
        let journal = Journal()
        @Sendable func heartbeat() {
            _ = clock.scheduleForFixture(after: .seconds(1)) {
                journal.note("对端的心跳在 \(seconds(clock.now()))")
                heartbeat()
            }
        }
        heartbeat()
        for (after, name) in [(TimeSpan.milliseconds(500), "0.5"), (.seconds(3), "3")] {
            _ = clock.schedule(after: after) { journal.note("我们 \(name) 秒的在 \(seconds(clock.now()))") }
        }

        clock.suspendAndWake(for: .seconds(8))
        XCTAssertEqual(journal.all, ["我们 0.5 秒的在 8.0", "对端的心跳在 8.0", "我们 3 秒的在 8.0"])
        XCTAssertEqual(clock.fixturePendingDelays, [.seconds(1)], "对端的心跳只响了一次，下一拍从醒来的时刻算起")
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 时长为 0 或负数：读数不动、不倒退；已经过期的照样触发。
    func testAZeroOrNegativeSuspensionDoesNotMoveTheClock() {
        let clock = VirtualClock()
        clock.advance(by: .seconds(5))
        let journal = Journal()
        _ = clock.schedule(after: .milliseconds(-300)) { journal.note("过去的在 \(seconds(clock.now()))") }
        _ = clock.schedule(after: .seconds(1)) { journal.note("1 秒的不该触发") }

        clock.suspendAndWake(for: .seconds(-2))
        XCTAssertEqual(clock.now(), Instant(nanos: 5_000_000_000), "负数不让时刻倒退")
        XCTAssertEqual(journal.all, ["过去的在 5.0"])
        clock.suspendAndWake(for: .milliseconds(0))
        XCTAssertEqual(clock.now(), Instant(nanos: 5_000_000_000))
        XCTAssertEqual(journal.all, ["过去的在 5.0"])
        XCTAssertEqual(clock.pendingDelays, [.seconds(1)])
    }

    /// 按这只钟睡觉的循环（`clock.sleep(for:)`，被测代码里一拍一拍做事的都这么写）挂起 60 秒，醒来只做一次，
    /// 然后又睡下：下一只从醒来的时刻算起。
    func testALoopSleepingOnTheClockWakesOnce() async {
        let clock = VirtualClock()
        let journal = Journal()
        let start = clock.scheduledCount
        let loop = Task {
            while !Task.isCancelled {
                await clock.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                journal.note("醒在 \(seconds(clock.now()))")
            }
        }
        let asleep = await clock.newTimer(since: start, lasting: .seconds(1))
        XCTAssertTrue(asleep, "前提：它睡下了")

        let mark = clock.scheduledCount
        clock.suspendAndWake(for: .seconds(60))
        let asleepAgain = await clock.newTimer(since: mark, lasting: .seconds(1))
        XCTAssertTrue(asleepAgain, "醒来做完事又睡下了：这一只从醒来的时刻算起，还剩整 1 秒")
        XCTAssertEqual(journal.all, ["醒在 60.0"], "挂起 60 秒，只醒一次")
        XCTAssertEqual(clock.pendingDelays, [.seconds(1)])

        loop.cancel()
        await loop.value
    }

    /// 在等「记号之后挂的那只闹钟还剩某个时长」的用例，钟一口气拨过去之后也再看一遍。
    func testSomeoneWaitingForATimerWithSoMuchLeftIsAnsweredByTheJump() async {
        let clock = VirtualClock()
        _ = clock.schedule(after: .seconds(15)) {}
        let waiting = Task { await clock.newTimer(since: 0, lasting: .seconds(5), withinSeconds: 10) }
        for _ in 0..<2000 where clock.timerWaiterCount == 0 {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(clock.timerWaiterCount, 1, "前提：15 秒的那只现在不是剩 5 秒，它在等")

        clock.suspendAndWake(for: .seconds(10))
        let answered = await waiting.value
        XCTAssertTrue(answered, "挂起 10 秒之后那只正好剩 5 秒")
        XCTAssertEqual(clock.timerWaiterCount, 0)
    }

    /// 定时器回调里挂起再醒来（同一个线程、外面正在拨钟）：不会自己等死自己，两段时间加起来；里面那一次醒来时
    /// 过了期的，读到的是里面醒来的时刻。
    func testSuspendingFromInsideATimerCallbackAddsToTheOuterAdvance() {
        let clock = VirtualClock()
        let journal = Journal()
        _ = clock.schedule(after: .seconds(1)) {
            journal.note("1 秒的在 \(seconds(clock.now()))")
            clock.suspendAndWake(for: .seconds(5))
            journal.note("回调里醒来是 \(seconds(clock.now()))")
        }
        _ = clock.schedule(after: .seconds(3)) { journal.note("3 秒的在 \(seconds(clock.now()))") }
        _ = clock.schedule(after: .milliseconds(7500)) { journal.note("7.5 秒的不该触发") }

        clock.advance(by: .seconds(2))
        XCTAssertEqual(journal.all, ["1 秒的在 1.0", "3 秒的在 6.0", "回调里醒来是 6.0"])
        XCTAssertEqual(clock.now(), Instant(nanos: 7_000_000_000), "外面拨 2 秒、回调里挂起 5 秒：一共 7 秒")
        XCTAssertEqual(clock.pendingDelays, [.milliseconds(500)])
    }

    /// 醒来的回调还在跑的时候别的线程来拨钟：排在这一次后面。醒来到点的那几只读到的都是醒来的时刻，别处拨的
    /// 那一段一点不少地加在后面。
    func testAnAdvanceFromAnotherThreadWaitsForTheWakeToFinish() {
        let clock = VirtualClock()
        let journal = Journal()
        let callbackRunning = DispatchSemaphore(value: 0)
        let otherIsAdvancing = DispatchSemaphore(value: 0)
        let otherDone = DispatchSemaphore(value: 0)
        _ = clock.schedule(after: .seconds(2)) {
            callbackRunning.signal()
            otherIsAdvancing.wait()
            // 让另一个线程有时间真的走进拨钟（它该排在后面等着）。
            Thread.sleep(forTimeInterval: 0.05)
            journal.note("2 秒的在 \(seconds(clock.now()))")
        }
        _ = clock.schedule(after: .seconds(4)) { journal.note("4 秒的在 \(seconds(clock.now()))") }
        _ = clock.schedule(after: .milliseconds(10_500)) {
            journal.note("10.5 秒的在 \(seconds(clock.now()))")
        }
        Thread.detachNewThread {
            callbackRunning.wait()
            otherIsAdvancing.signal()
            clock.advance(by: .seconds(1))
            otherDone.signal()
        }

        clock.suspendAndWake(for: .seconds(10))
        XCTAssertEqual(otherDone.wait(timeout: .now() + 10), .success, "别处的拨钟应当在这一次醒来做完之后接着做完")
        XCTAssertEqual(journal.all, ["2 秒的在 10.0", "4 秒的在 10.0", "10.5 秒的在 10.5"])
        XCTAssertEqual(clock.now(), Instant(nanos: 11_000_000_000), "挂起 10 秒、别处拨 1 秒：一共 11 秒")
    }
}

/// 时刻读成秒。写成文件里的自由函数而不是类上的静态方法：我们在 macOS 上用的那一版 Swift 编译器（6.3.x）在异步用例的
/// `Task { … }` 里遇到 `Self.` 会报「pattern that the region-based isolation checker does not understand」。
private func seconds(_ instant: Instant) -> Double { Double(instant.nanos) / 1e9 }
