import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 虚拟时钟的拨钟：几处同时拨要一秒不少地加起来，时刻不倒退，定时器按到期的先后各触发一次。
///
/// 「边等边拨钟」的用例有几十处，被测代码的钩子里也会拨；两处的拨钟撞在一起是常事。
/// 撞出过的事：甲拨 1 秒、正在跑到期的定时器回调时，乙也拨了 1 秒；甲回来把时刻写回自己一开始算好的
/// 目标，乙那 1 秒被吞掉，时钟还倒退了——用例一共拨了 5 秒、钟只走了 4 秒，等的那件事永远到不了。
final class VirtualClockAdvanceTests: XCTestCase {
    /// 按先后记下发生的事。
    private final class Journal: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []

        func note(_ entry: String) { lock.withLock { entries.append(entry) } }
        var all: [String] { lock.withLock { entries } }
    }

    private static func seconds(_ instant: Instant) -> Double { Double(instant.nanos) / 1e9 }

    /// 甲拨的那 1 秒里有个定时器到期；回调还在跑的时候乙也拨 1 秒。最后一共走 2 秒。
    func testAnAdvanceFromAnotherThreadDuringATimerCallbackIsNotLost() {
        let clock = VirtualClock()
        let callbackRunning = DispatchSemaphore(value: 0)
        let otherIsAdvancing = DispatchSemaphore(value: 0)
        let otherDone = DispatchSemaphore(value: 0)
        _ = clock.schedule(after: .milliseconds(500)) {
            callbackRunning.signal()
            otherIsAdvancing.wait()
            // 让乙有时间真的走进拨钟（它该排在甲后面等着）。
            Thread.sleep(forTimeInterval: 0.05)
        }
        Thread.detachNewThread {
            callbackRunning.wait()
            otherIsAdvancing.signal()
            clock.advance(by: .seconds(1))
            otherDone.signal()
        }

        clock.advance(by: .seconds(1))
        XCTAssertEqual(otherDone.wait(timeout: .now() + 10), .success, "乙的拨钟应当在甲拨完之后接着做完")
        XCTAssertEqual(clock.now(), Instant(nanos: 2_000_000_000), "两处各拨 1 秒，一共走 2 秒")
    }

    /// 许多线程同时拨：加起来一步不少；另一个线程一直在读时刻，从不倒退。
    func testConcurrentAdvancesAddUpAndTimeNeverGoesBackwards() {
        let clock = VirtualClock()
        let (threads, rounds) = (8, 200)
        // 每 7 毫秒一个定时器，回调里再让出一下线程，把「回调还在跑、别人来拨」的机会放大。
        let fired = Journal()
        for index in 1...400 {
            _ = clock.schedule(after: .milliseconds(Int64(index) * 7)) {
                fired.note("\(index)")
                Thread.sleep(forTimeInterval: 0.0001)
            }
        }
        let stop = DispatchSemaphore(value: 0)
        let watcherDone = DispatchSemaphore(value: 0)
        let backwards = Journal()
        Thread.detachNewThread {
            var last = clock.now()
            while stop.wait(timeout: .now()) == .timedOut {
                let now = clock.now()
                if now < last { backwards.note("\(Self.seconds(last)) → \(Self.seconds(now))") }
                last = now
            }
            watcherDone.signal()
        }

        let done = DispatchGroup()
        for _ in 0..<threads {
            done.enter()
            Thread.detachNewThread {
                for _ in 0..<rounds { clock.advance(by: .milliseconds(2)) }
                done.leave()
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 60), .success)
        stop.signal()
        watcherDone.wait()

        XCTAssertEqual(
            clock.now(), Instant(nanos: Int64(threads * rounds) * 2_000_000), "8 × 200 × 2 毫秒 = 3.2 秒，一步不少")
        XCTAssertEqual(backwards.all, [], "时刻不能倒退")
        // 到期时间不晚于 3.2 秒的定时器（第 1 到第 457 个里的前 400 个都在内）：各触发一次，按到期的先后。
        XCTAssertEqual(fired.all, (1...400).map(String.init), "定时器按到期的先后各触发一次")
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 定时器回调里又拨钟（被测代码的钩子里常这么干）：不会自己等死自己，两段时间加起来。
    func testAdvancingFromInsideATimerCallbackAddsToTheOuterAdvance() {
        let clock = VirtualClock()
        let journal = Journal()
        _ = clock.schedule(after: .milliseconds(400)) {
            journal.note("回调在 \(Self.seconds(clock.now()))")
            clock.advance(by: .seconds(1))
            journal.note("回调里拨完是 \(Self.seconds(clock.now()))")
        }
        _ = clock.schedule(after: .milliseconds(900)) { journal.note("0.9 秒的在 \(Self.seconds(clock.now()))") }
        _ = clock.schedule(after: .milliseconds(1900)) {
            journal.note("1.9 秒的在 \(Self.seconds(clock.now()))")
        }
        _ = clock.schedule(after: .milliseconds(2100)) { journal.note("2.1 秒的不该触发") }

        clock.advance(by: .seconds(1))
        XCTAssertEqual(clock.now(), Instant(nanos: 2_000_000_000), "外面拨 1 秒、回调里又拨 1 秒：一共 2 秒")
        XCTAssertEqual(
            journal.all,
            ["回调在 0.4", "0.9 秒的在 0.9", "回调里拨完是 1.4", "1.9 秒的在 1.9"],
            "回调里那一秒走到 1.4 秒，沿途到期的当场触发；外面剩下的 0.6 秒接着走到 2.0 秒")
        XCTAssertEqual(clock.pendingCount, 1)
    }

    /// 一次拨钟里到期的定时器按到期时间的先后触发；同一时刻到期的按挂上的先后；回调里新挂的、
    /// 到期时间还在这次拨钟之内的，也在这一次里触发。
    func testTimersFireInOrderWithinOneAdvance() {
        let clock = VirtualClock()
        let journal = Journal()
        _ = clock.schedule(after: .milliseconds(30)) { journal.note("30") }
        _ = clock.schedule(after: .milliseconds(10)) {
            journal.note("10")
            _ = clock.schedule(after: .milliseconds(15)) { journal.note("回调里挂的 25") }
            _ = clock.schedule(after: .milliseconds(200)) { journal.note("回调里挂的 210，不该触发") }
        }
        _ = clock.schedule(after: .milliseconds(30)) { journal.note("30（后挂的）") }
        _ = clock.schedule(after: .milliseconds(0)) { journal.note("0") }

        clock.advance(by: .milliseconds(100))
        XCTAssertEqual(journal.all, ["0", "10", "回调里挂的 25", "30", "30（后挂的）"])
        XCTAssertEqual(clock.now(), Instant(nanos: 100_000_000))
    }

    /// 拨 0、拨负数：时刻不动、不倒退；到期时间已经在过去的定时器（时长给了负数）照样触发，时刻也不倒退。
    func testTimeNeverMovesBackwards() {
        let clock = VirtualClock()
        clock.advance(by: .seconds(5))
        let journal = Journal()
        _ = clock.schedule(after: .milliseconds(-300)) { journal.note("过去的在 \(Self.seconds(clock.now()))") }
        clock.advance(by: .milliseconds(0))
        XCTAssertEqual(journal.all, ["过去的在 5.0"])
        XCTAssertEqual(clock.now(), Instant(nanos: 5_000_000_000))

        clock.advance(by: .seconds(-2))
        XCTAssertEqual(clock.now(), Instant(nanos: 5_000_000_000), "拨负数不让时刻倒退")
    }
}
