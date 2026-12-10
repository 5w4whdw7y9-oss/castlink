import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 用例卡住时的现场（`StallWatch`）：记的东西对不对、「卡住了」判得对不对。
///
/// 真卡住时它要结束进程，这里不走那一步——判断是纯计算（`StallJudge`），记的是纯状态（`StallBook`），分开验。
/// 整条路（卡住 → 打现场 → 结束进程）是拿一次真的挂住验的：虚拟车机丢回包、用例停在
/// `returnToForeground()`，现场里第一行就是「车机等手机对 C2P 请求 0x10460 的回包」。
final class StallWatchTests: XCTestCase {
    private static let second: UInt64 = 1_000_000_000

    // MARK: 记

    /// 开着的等待按开始的先后列，等完的不再列；最近的几笔最后一笔在最下面。
    func testTheSceneListsOpenWaitsOldestFirstAndTheLatestMarksLast() {
        var book = StallBook()
        book.mark("第 1 步：拨钟", at: 1 * Self.second)
        let first = book.begin("车机等手机对 C2P 请求 0x10460 的回包（账上第 22 个）", at: 2 * Self.second)
        let second = book.begin("车机在连手机的控制口（10711）", at: 3 * Self.second)
        book.mark("第 2 步：车机回前台", at: 4 * Self.second)
        book.end(second, at: 5 * Self.second)

        XCTAssertEqual(book.openWaits, ["车机等手机对 C2P 请求 0x10460 的回包（账上第 22 个）"])
        let scene = book.scene(at: 10 * Self.second).split(separator: "\n").map(String.init)
        XCTAssertEqual(
            scene,
            [
                "开着的等待（没有时限的，最早的在前）：",
                "  8.000 秒前起：车机等手机对 C2P 请求 0x10460 的回包（账上第 22 个）",
                "最近的 2 笔（最后一笔在最下面）：",
                "  9.000 秒前  第 1 步：拨钟",
                "  6.000 秒前  第 2 步：车机回前台",
            ])

        book.end(first, at: 11 * Self.second)
        XCTAssertEqual(book.openWaits, [])
        XCTAssertTrue(
            book.scene(at: 12 * Self.second).hasPrefix("开着的等待：没有登记着的"),
            "一处都没登记着的时候要说出来：卡在一处没登记的 await 上，得看最近的几笔")
    }

    /// 只留最近的几百笔；现场里只列其中最后的几十笔。
    func testOnlyTheLatestMarksAreKeptAndShown() {
        var book = StallBook()
        for index in 0..<(StallBook.capacity + 50) { book.mark("第 \(index) 笔", at: UInt64(index + 1)) }
        let lines = book.scene(at: 1_000).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines[1], "最近的 \(StallBook.shownMarks) 笔（最后一笔在最下面）：")
        XCTAssertEqual(lines.count, 2 + StallBook.shownMarks)
        XCTAssertTrue(lines.last?.hasSuffix("第 \(StallBook.capacity + 49) 笔") == true)
        XCTAssertTrue(lines[2].hasSuffix("第 \(StallBook.capacity + 50 - StallBook.shownMarks) 笔"))
    }

    /// 记一笔、说一声「还在动」、一次等待的开始和结束，都算「最后有动静的时刻」。
    func testEveryKindOfEntryCountsAsActivity() {
        var book = StallBook()
        XCTAssertEqual(book.lastActivity, 0)
        book.mark("一笔", at: 10)
        XCTAssertEqual(book.lastActivity, 10)
        book.touch(at: 20)
        XCTAssertEqual(book.lastActivity, 20)
        let wait = book.begin("等", at: 30)
        XCTAssertEqual(book.lastActivity, 30)
        book.end(wait, at: 40)
        XCTAssertEqual(book.lastActivity, 40)
        book.touch(at: 35)
        XCTAssertEqual(book.lastActivity, 40, "晚到的旧时刻不往回拨")
    }

    // MARK: 判

    private func samples(everySecondUpTo last: Int, cpuPerSecondMillis: Int) -> [StallJudge.Sample] {
        (0...last).map {
            StallJudge.Sample(
                at: UInt64($0) * Self.second, cpuNanos: UInt64($0 * cpuPerSecondMillis) * 1_000_000)
        }
    }

    private func judge(_ samples: [StallJudge.Sample], lastActivity seconds: Double, quiet: Double = 8)
        -> StallJudge.Stall?
    {
        StallJudge.judge(
            samples: samples, lastActivity: UInt64(seconds * 1e9), quietSeconds: quiet, idleCPUFraction: 0.05)
    }

    /// 满了时限没有动静、这段时间 CPU 也几乎没走：卡住了。
    func testQuietAndIdleForTheWholeWindowIsAStall() {
        // 每秒 2 毫秒 CPU（闲着的测试进程里几只周期定时器的量）。
        let idle = samples(everySecondUpTo: 20, cpuPerSecondMillis: 2)
        XCTAssertEqual(judge(idle, lastActivity: 12), StallJudge.Stall(quietSeconds: 8, cpuMillis: 16))
        XCTAssertNil(judge(idle, lastActivity: 12.5), "还差半秒没满时限")
        XCTAssertNil(judge(idle, lastActivity: 20), "刚刚还有动静")
    }

    /// 没有新的一笔，可是 CPU 在走（在算东西、在空转）：不是这种卡住——那种线程栈看得出来，归外面的时限管。
    func testQuietButBusyIsNotThisKindOfStall() {
        // 每秒 600 毫秒 CPU。
        let busy = samples(everySecondUpTo: 20, cpuPerSecondMillis: 600)
        XCTAssertNil(judge(busy, lastActivity: 5))
        // 正好在门槛上（8 秒里 400 毫秒 = 5%）算闲着；多一点就不算。
        XCTAssertNotNil(judge(samples(everySecondUpTo: 20, cpuPerSecondMillis: 50), lastActivity: 5))
        XCTAssertNil(judge(samples(everySecondUpTo: 20, cpuPerSecondMillis: 51), lastActivity: 5))
    }

    /// 看门的自己还没看满一个时限（进程刚起来、它刚上岗）：不判。
    func testNothingIsJudgedBeforeTheWatchHasSeenAWholeWindow() {
        XCTAssertNil(judge(samples(everySecondUpTo: 7, cpuPerSecondMillis: 0), lastActivity: 0))
        XCTAssertNotNil(judge(samples(everySecondUpTo: 8, cpuPerSecondMillis: 0), lastActivity: 0))
        XCTAssertNil(judge([], lastActivity: 0))
        XCTAssertNil(
            judge(samples(everySecondUpTo: 30, cpuPerSecondMillis: 0), lastActivity: 0, quiet: 0), "0 是不看")
    }

    /// 窗口从「满时限之前最近的那一眼」算起：最后一笔之后还忙了一阵（到第 10 秒）、后来闲下来，闲满了时限才认。
    func testABusySpellAfterTheLastEntryPutsTheStallOff() throws {
        var mixed = samples(everySecondUpTo: 10, cpuPerSecondMillis: 800)
        let busyUntil = try XCTUnwrap(mixed.last).cpuNanos
        mixed += (11...30).map {
            StallJudge.Sample(at: UInt64($0) * Self.second, cpuNanos: busyUntil + UInt64($0))
        }
        // 最后一笔在第 5 秒。看到第 17 秒：没动静早满 8 秒了，可是窗口（第 9 秒起）里还带着忙的那一秒。
        XCTAssertNil(judge(mixed.filter { $0.at <= 17 * Self.second }, lastActivity: 5))
        XCTAssertNotNil(judge(mixed.filter { $0.at <= 19 * Self.second }, lastActivity: 5))
    }

    // MARK: 在哪儿看

    /// 跑着这条用例的进程，它自己认得出是测试进程（Linux 上各测试包的测试程序、Mac 上的 xctest）——认不出的话
    /// 看门的不上岗，卡住了又只能等外面的时限。别的进程（工具、预览）不认。
    func testItKnowsATestProcessWhenItIsInOne() {
        let process = ProcessInfo.processInfo
        XCTAssertTrue(
            StallWatch.isTestProcess(name: process.processName, process.environment),
            "这个进程叫 \(process.processName)，没被认成测试进程")
        XCTAssertTrue(StallWatch.isTestProcess(name: "FaultInjectionTests-test-runner", [:]))
        XCTAssertTrue(StallWatch.isTestProcess(name: "CastLinkPackageTests.xctest", [:]))
        XCTAssertTrue(StallWatch.isTestProcess(name: "xctest", [:]))
        XCTAssertFalse(StallWatch.isTestProcess(name: "castlink-preview", [:]))
        XCTAssertFalse(StallWatch.isTestProcess(name: "castlink-lab", ["PATH": "/usr/bin"]))
    }

    // MARK: 整件

    /// 登记着的等待出现在现场和它的短版里，等完就没有了；现场里带着各只虚拟钟和各张假链路。
    func testAnOpenWaitShowsInTheSceneUntilItEnds() async {
        let clock = VirtualClock()
        clock.advance(by: .milliseconds(12_345))
        let fabric = FaultInjectingFabric(InMemoryFabric(clock: clock), clock: clock)
        let what = "用例等一件永远不来的事 \(UUID().uuidString)"
        let wait = StallWatch.shared.beginWaiting(what)
        StallWatch.shared.mark("刚做过的一步 \(what)")

        let scene = StallWatch.shared.scene()
        XCTAssertTrue(scene.contains("秒前起：\(what)"), scene)
        XCTAssertTrue(scene.contains("刚做过的一步 \(what)"), scene)
        XCTAssertTrue(scene.contains("读数 12.345 秒"), "现场里带着各只虚拟钟：\(scene)")
        XCTAssertTrue(scene.contains("挂着的 send 0，挂着的 connect 0"), "也带着各张假链路：\(scene)")
        XCTAssertTrue(StallWatch.shared.brief().contains(what))

        StallWatch.shared.endWaiting(wait)
        XCTAssertFalse(StallWatch.shared.scene().contains("秒前起：\(what)"))
        XCTAssertFalse(StallWatch.shared.brief().contains(what))
        _ = fabric
    }

    /// 好几条线程同时头一回 `arm()`（一条用例一上来就并排起几个等待，是常有的）：不许崩。没抢到的那几路
    /// 要是各造一只定时器源、没 `resume` 就放掉，libdispatch 当成用错了，进程当场结束。
    /// 每一轮用一只新的，放掉时它的定时器跟着放掉，不会留下来盯着这个测试进程。
    func testArmingFromManyThreadsAtOnceDoesNotCrash() {
        for _ in 0..<200 {
            let watch = StallWatch()
            DispatchQueue.concurrentPerform(iterations: 8) { _ in watch.arm() }
        }
    }

    /// 给门禁的脚本用例看整条路用的（`Tools/ci/script-tests/test_stall_watch.py`）：环境变量
    /// `CASTLINK_STALL_SELFTEST=1` 时这一条故意停在一处永远不来的等待上——看门的要认出来、打出现场（里面有
    /// 这一处等待）、结束进程。平时一进来就返回。
    func testItHangsOnPurposeWhenTheSelfTestAsks() async {
        guard ProcessInfo.processInfo.environment["CASTLINK_STALL_SELFTEST"] == "1" else { return }
        StallWatch.shared.arm()
        StallWatch.shared.mark("自检：这就停住")
        let open = StallWatch.shared.beginWaiting("自检：等一件永远不来的事")
        await withCheckedContinuation { (never: CheckedContinuation<Void, Never>) in
            // 留着不恢复也不放掉（放掉的话运行时会报「续体漏了」，不是这里要看的东西）。
            NeverResumed.shared.keep(never)
        }
        StallWatch.shared.endWaiting(open)
    }
}

/// 故意不恢复的续体放在这里（见 `testItHangsOnPurposeWhenTheSelfTestAsks`）。
private final class NeverResumed: @unchecked Sendable {
    static let shared = NeverResumed()
    private let lock = NSLock()
    private var kept: [CheckedContinuation<Void, Never>] = []

    func keep(_ continuation: CheckedContinuation<Void, Never>) {
        lock.withLock { kept.append(continuation) }
    }
}
