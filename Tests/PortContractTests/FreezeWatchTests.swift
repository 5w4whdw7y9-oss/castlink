import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// `FreezeWatch`：进程被冻过没有、冻了多久，全 App 只这一处记（`process.frozen`）。
///
/// 用的是一只手拨的钟：读数和「哪只闹钟现在响」分开拨——进程被冻住再醒来正是这个样子（读数先跳过去，
/// 过期的闹钟才响，响的时候读到的已经是醒来的时刻）。
final class FreezeWatchTests: XCTestCase {
    /// 手拨的钟：`now` 想拨到几点拨到几点；闹钟不自己响，叫 `ring()` 才响最早的那一只。
    private final class HandClock: TimeSource, @unchecked Sendable {
        private final class Token: CancelToken, @unchecked Sendable {
            var cancelled = false
            func cancel() { cancelled = true }
        }
        private var alarms: [(due: Int64, token: Token, work: @Sendable () -> Void)] = []
        var nanos: Int64 = 10_000_000_000

        func now() -> Instant { Instant(nanos: nanos) }

        func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
            let token = Token()
            alarms.append((nanos + after.nanos, token, work))
            return token
        }

        /// 挂着的（没撤掉的）闹钟各该几点响。
        var due: [Int64] { alarms.filter { !$0.token.cancelled }.map(\.due).sorted() }

        /// 最早的那一只现在响（读数不动：拨没拨过点由用例定）。
        func ring() {
            alarms.removeAll { $0.token.cancelled }
            guard let index = alarms.indices.min(by: { alarms[$0].due < alarms[$1].due }) else { return }
            alarms.remove(at: index).work()
        }
    }

    /// 墙上的钟，也是手拨的。
    private final class Wall: @unchecked Sendable {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private let clock = HandClock()
    private let wall = Wall()
    private let notes = RecordingNotes()
    private lazy var watch = FreezeWatch(
        clock: clock, wallClock: { [wall] in wall.date }, notes: notes)

    private var story: [String] {
        notes.notes(about: FreezeWatch.topic).map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// 两只钟一起走这么多毫秒（设备醒着：进程在跑、或者只是进程被冻着）。
    private func awake(_ millis: Int64) {
        clock.nanos += millis * 1_000_000
        wall.date += Double(millis) / 1000
    }

    /// 只有墙钟走这么多毫秒（整机深睡：那只钟停着）。
    private func asleep(_ millis: Int64) {
        wall.date += Double(millis) / 1000
    }

    func testAProcessThatKeepsRunningNotesNothing() {
        watch.start()
        for _ in 0..<5 {
            awake(1000)
            clock.ring()
        }
        // 调度上晚一点、对时把墙钟修了半秒：都不到门槛。
        awake(1999)
        clock.ring()
        awake(1000)
        asleep(500)
        clock.ring()
        XCTAssertEqual(story, [])
        XCTAssertEqual(clock.due.count, 1, "一条链：到点才排下一次")
    }

    func testAProcessFrozenWhileTheDeviceStayedAwakeIsNotedWithHowLateItWoke() {
        watch.start()
        awake(1000)
        clock.ring()
        // 被挂起 8 秒：两只钟都照走，闹钟晚了 8 秒才响。
        awake(1000 + 8000)
        clock.ring()
        XCTAssertEqual(story, ["kind=suspended ms=8000"])
        // 醒来之后照常走：不再记。
        awake(1000)
        clock.ring()
        XCTAssertEqual(story.count, 1)
        // 正好晚一秒：算。
        awake(2000)
        clock.ring()
        XCTAssertEqual(story.last, "kind=suspended ms=1000")
    }

    func testADeviceThatSleptIsNotedByWhatTheWallClockGained() {
        watch.start()
        awake(400)
        // 整机睡了 5 分钟：那只钟停着，闹钟没晚。
        asleep(300_000)
        awake(600)
        clock.ring()
        XCTAssertEqual(story, ["kind=asleep ms=300000"])
        awake(1000)
        clock.ring()
        XCTAssertEqual(story.count, 1)
    }

    func testFrozenAndThenAsleepAreBothNotedOnTheSameWake() {
        watch.start()
        // 先被冻了 4 秒（设备还醒着），接着整机睡了 1 分钟，然后醒来。
        awake(1000 + 4000)
        asleep(60_000)
        clock.ring()
        XCTAssertEqual(story, ["kind=suspended ms=4000", "kind=asleep ms=60000"])
    }

    func testAWallClockSetBackwardsIsNotSleep() {
        watch.start()
        awake(1000)
        wall.date -= 3600
        clock.ring()
        awake(1000)
        clock.ring()
        XCTAssertEqual(story, [])
    }

    func testStoppingEndsTheChainAndStartingTwiceKeepsOne() {
        watch.start()
        watch.start()
        XCTAssertEqual(clock.due.count, 1)
        watch.stop()
        XCTAssertEqual(clock.due, [])
        // 停着的时候过了很久再开：不把停着的那一段当成被冻住。
        awake(30_000)
        asleep(30_000)
        watch.start()
        awake(1000)
        clock.ring()
        XCTAssertEqual(story, [])
        XCTAssertEqual(clock.due.count, 1)
    }
}
