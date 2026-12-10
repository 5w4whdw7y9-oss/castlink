import Foundation
import XCTest

@testable import CastLinkAppCore

/// 记下「看」了几眼、同时最多有几眼在看；每一眼先等用例放行才往下走。
private final class Looks: @unchecked Sendable {
    private let lock = NSLock()
    private var started = 0
    private var finished = 0
    private var inFlight = 0
    private var mostAtOnce = 0
    private let permits: AsyncStream<Void>
    private let permit: AsyncStream<Void>.Continuation

    init() {
        (permits, permit) = AsyncStream<Void>.makeStream()
    }

    var begun: Int { lock.withLock { started } }
    var done: Int { lock.withLock { finished } }
    var mostInFlight: Int { lock.withLock { mostAtOnce } }

    /// 放行 `count` 眼（已经在等的先走，多的留给后来的）。
    func letThrough(_ count: Int) {
        for _ in 0..<count { permit.yield(()) }
    }

    func look() async {
        lock.withLock {
            started += 1
            inFlight += 1
            mostAtOnce = max(mostAtOnce, inFlight)
        }
        // 这条队一次只看一眼，所以同一时刻只有一位在取放行。
        for await _ in permits { break }
        lock.withLock {
            inFlight -= 1
            finished += 1
        }
    }
}

/// 数个数。
private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

/// 没人拿着了就记一笔。
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var isRaised: Bool { lock.withLock { raised } }
    func raise() { lock.withLock { raised = true } }
}

private final class RaisesWhenGone: Sendable {
    let flag: Flag
    init(_ flag: Flag) { self.flag = flag }
    deinit { flag.raise() }
}

/// 「去看一眼」排成的一条队（`LookLane`）和它的账（`LookTally`）。
final class LookLaneTests: XCTestCase {
    // MARK: 账

    /// 一眼开始看的时候已经送到的那几声都算它看过了：它们各自叫醒的那一下不再看一遍。
    func testALookCoversEveryNoticeThatHadArrivedWhenItBegan() {
        var tally = LookTally()
        XCTAssertTrue(tally.isSettled, "没送过：没有要看的")
        XCTAssertNil(tally.begin(), "没送过：醒了也不看")
        tally.ask()
        tally.ask()
        XCTAssertFalse(tally.isSettled)

        let covering = tally.begin()
        XCTAssertEqual(covering, 2, "头一声叫醒的那一下第二声已经送到了：这一眼连它一起盖住")
        XCTAssertFalse(tally.isSettled, "还在看")
        tally.end(covering: 2)
        XCTAssertTrue(tally.isSettled)
        XCTAssertNil(tally.begin(), "第二声叫醒的那一下已经没有没盖住的了：不再看一遍")
    }

    /// 看的当中送到的不算盖住：那一眼可能已经看过了它要看的地方，得再看一遍。
    func testANoticeThatArrivesDuringALookGetsALookOfItsOwn() {
        var tally = LookTally()
        tally.ask()
        let covering = tally.begin()
        XCTAssertEqual(covering, 1)
        tally.ask()
        tally.end(covering: 1)
        XCTAssertFalse(tally.isSettled, "看的当中送到的那一声还没看")
        XCTAssertEqual(tally.begin(), 2)
        tally.end(covering: 2)
        XCTAssertTrue(tally.isSettled)
    }

    /// 晚看完的那一眼不把「盖住到第几声」往回拨（两眼不会并排，这里只钉这个数只增不减）。
    func testCoverageNeverGoesBackwards() {
        var tally = LookTally()
        for _ in 1...3 { tally.ask() }
        tally.end(covering: 3)
        tally.end(covering: 1)
        XCTAssertTrue(tally.isSettled)
        XCTAssertNil(tally.begin())
    }

    /// 醒来该不该看只看「送过几声、盖住到第几声」，不看是哪一声叫醒的。出过事的那个先后：
    /// 第 2 声记了数、还没来得及叫醒；第 3 声叫醒了一眼（盖住到 3）；那一眼看的当中第 4 声到了；这时第 2 声
    /// 那一下迟到的「醒一下」把第 4 声的顶掉了——醒来的是「第 2 声叫的」。照是哪一声叫的去比（2 早就盖住了）
    /// 就不看了，第 4 声从此没人看；照两个数比，还有一声没盖住，看。
    func testAWakeUpFromAnOldNoticeStillLooksWhenANewerOneIsUncovered() {
        var tally = LookTally()
        tally.ask()  // 第 1 声
        XCTAssertEqual(tally.begin(), 1)  // 第 1 眼在看
        tally.ask()  // 第 2 声：记了数，「醒一下」还没送到
        tally.ask()  // 第 3 声：记了数，也送到了
        tally.end(covering: 1)
        XCTAssertEqual(tally.begin(), 3, "第 3 声叫醒的那一眼：连第 2 声一起盖住")
        tally.ask()  // 第 4 声：第 2 眼看的当中到的
        tally.end(covering: 3)
        // 流里只剩一个「醒一下」，是第 2 声那个迟到的（它把第 4 声的顶掉了）。
        XCTAssertFalse(tally.isSettled)
        XCTAssertEqual(tally.begin(), 4, "不管是哪一声叫醒的：还有一声没盖住，看")
        tally.end(covering: 4)
        XCTAssertTrue(tally.isSettled)
    }

    // MARK: 队

    /// 来一声办一件，办完才办下一件；看的当中又送来的几声并成一眼。
    func testLooksHappenOneAtATimeAndNoticesThatPileUpShareOneLook() async throws {
        let looks = Looks()
        let lane = LookLane()
        lane.run { await looks.look() }
        XCTAssertTrue(lane.isSettled)

        lane.lookAgain()
        try await waitUntil("头一眼开始看了（停在闸上）") { looks.begun == 1 }
        XCTAssertFalse(lane.isSettled)
        // 看的当中又送来三声。
        for _ in 1...3 { lane.lookAgain() }
        XCTAssertEqual(looks.begun, 1, "头一眼没看完：后面的不并排去看")

        looks.letThrough(1)
        try await waitUntil("头一眼看完，后面三声并成的那一眼开始看了") { looks.done == 1 && looks.begun == 2 }
        XCTAssertFalse(lane.isSettled)
        looks.letThrough(1)
        try await waitUntil("都看完了") { lane.isSettled }
        XCTAssertEqual(looks.begun, 2, "三声并成了一眼")
        XCTAssertEqual(looks.done, 2)
        XCTAssertEqual(looks.mostInFlight, 1, "从没有两眼并排")

        // 之后再送一声，照样有人看。
        lane.lookAgain()
        looks.letThrough(1)
        try await waitUntil("又看了一眼") { looks.done == 3 && lane.isSettled }
    }

    /// 几条线程同时送（取帧口的回调、观众那头、到点的闹钟本来就不在一条线程上）：送完之后一定回到「都看完
    /// 了」，一声都不漏。流里带着号、醒来拿号去比的那种写法在这里会漏：晚送到的旧号把新号从流里顶掉，
    /// 新的那一声没人看，「都看完了」再也回不来。
    func testNoticesSentFromSeveralThreadsAtOnceAreAllLookedAt() async throws {
        for round in 1...800 {
            let lane = LookLane()
            let looked = Count()
            lane.run { looked.add() }
            DispatchQueue.concurrentPerform(iterations: 6) { _ in
                for _ in 0..<40 { lane.lookAgain() }
            }
            try await waitUntil("第 \(round) 轮：240 声送完之后都看完了", timeoutSeconds: 5) { lane.isSettled }
            XCTAssertGreaterThanOrEqual(looked.value, 1)
        }
    }

    /// 拿着这条队的那一位没了：常在的那个任务收了（它拿着的东西也放了），不留在那儿空等。
    func testWhenItsOwnerIsGoneTheStandingTaskEnds() async throws {
        let gone = Flag()
        do {
            let lane = LookLane()
            let held = RaisesWhenGone(gone)
            lane.run { _ = held }
            lane.lookAgain()
            try await waitUntil("那一声看过了") { lane.isSettled }
            XCTAssertFalse(gone.isRaised, "队还在：常在的那个任务拿着它要办的事")
        }
        try await waitUntil("拿着队的人没了：常在的那个任务收了，它拿着的东西也放了") { gone.isRaised }
    }
}
