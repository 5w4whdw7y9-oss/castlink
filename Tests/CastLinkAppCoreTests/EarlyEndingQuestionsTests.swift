import Foundation
import XCTest

@testable import CastLinkAppCore

/// `EarlyEnding` 办问话的那一半（问先起的内容源「为什么收场」）：这一次投屏收场时，正问着的取消、等它完，还排着的
/// 不办也不留着；收场返回之后没有它的东西还在跑。控制器那一头的用例在
/// `CastControllerEarlySourceEndedForGoodTests`（正问着时点停止）；「该结束了」那一声的在 `EarlyEndingTests`。
final class EarlyEndingQuestionsTests: XCTestCase {
    /// 正问着一件、后面还排着一件时收场：正问着的那一件被取消，收场等它走完才返回；排着的那一件一下都没办。
    func testSettlingCancelsTheQuestionInFlightWaitsForItAndNeverAsksTheOneStillQueued() async throws {
        let ending = EarlyEnding()
        let log = Log()
        let untilCancelled = AsyncStream<Never>.makeStream()
        let door = Door()
        ending.ask {
            log.add("first began")
            for await _ in untilCancelled.stream {}
            log.add(Task.isCancelled ? "first told to leave" : "first left on its own")
            await door.passes()
            log.add("first left")
        }
        ending.ask { log.add("second asked") }
        try await waitUntil("头一件问上了") { log.all == ["first began"] }

        let settling = Task {
            await ending.settle()
            log.add("settled")
        }
        try await waitUntil("头一件被叫停了") { log.all.count >= 2 }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(log.all, ["first began", "first told to leave"], "它还没走完：收场不返回")

        door.open()
        try await waitUntil("收场返回了") { log.all.last == "settled" }
        await settling.value
        XCTAssertEqual(
            log.all, ["first began", "first told to leave", "first left", "settled"], "排着的那一件没办")

        ending.ask { log.add("asked after the end") }
        await ending.settle()
        XCTAssertEqual(log.all.count, 4, "收过场之后交来的不办；再收一次当场返回")
    }

    /// 收场时还排着没办的那几件不留在队里：它们拿着的东西（这里是 `EarlyEnding` 自己，控制器里还有先起的内容源
    /// 和编排器）跟着放掉。排两件：只排一件的话，它在办问话的任务发现自己被取消之前就已经被取出来了。
    func testQuestionsStillQueuedWhenTheCastEndsKeepNothingAlive() async throws {
        var ending: EarlyEnding? = EarlyEnding()
        weak var kept = ending
        let log = Log()
        let untilCancelled = AsyncStream<Never>.makeStream()
        ending?.ask {
            log.add("first began")
            for await _ in untilCancelled.stream {}
        }
        ending?.ask { [ending] in log.add("second asked, ended=\(ending?.endedTheCast == true)") }
        ending?.ask { [ending] in log.add("third asked, ended=\(ending?.endedTheCast == true)") }
        try await waitUntil("头一件问上了") { log.all == ["first began"] }

        await ending?.settle()
        // 收过场之后交来的也一样：不办、不留着。
        ending?.ask { [ending] in log.add("asked after the end, ended=\(ending?.endedTheCast == true)") }
        ending = nil
        XCTAssertEqual(log.all, ["first began"])
        XCTAssertNil(kept, "排着的、收场之后交来的都被丢掉了，它们拿着的也放了")
    }

    /// 问话一件一件办，照交来的先后。
    func testQuestionsAreAskedOneAtATimeInTheOrderTheyCame() async throws {
        let ending = EarlyEnding()
        let log = Log()
        let door = Door()
        ending.ask {
            log.add("first began")
            await door.passes()
            log.add("first done")
        }
        ending.ask { log.add("second") }
        try await waitUntil("头一件问上了") { log.all == ["first began"] }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(log.all, ["first began"], "头一件没办完，第二件不开始")
        door.open()
        try await waitUntil("都办了") { log.all.count == 3 }
        XCTAssertEqual(log.all, ["first began", "first done", "second"])
        await ending.settle()
    }
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// 一扇门：开之前 `passes()` 等着（不认取消），开了之后都放行。
private final class Door: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func passes() async {
        await withCheckedContinuation { continuation in
            let through = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiting.append(continuation)
                return false
            }
            if through { continuation.resume() }
        }
    }

    func open() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { waiting = [] }
            return waiting
        }
        for waiter in waiters { waiter.resume() }
    }
}
