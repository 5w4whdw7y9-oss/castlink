import Foundation
import XCTest

/// `QuietPoint`（「各方手上的事都做完了」的那一刻）自己对不对。
///
/// 它靠的是并发运行时留给测试的一个入口，哪天运行时变了样，这里先红——而不是用它的场景用例悄悄变得不稳。
final class QuietPointTests: XCTestCase {
    private actor Tally {
        private(set) var count = 0
        func add() { count += 1 }
    }

    override func tearDown() {
        QuietPoint.shared.remove()
        super.tearDown()
    }

    /// 装不上的话（不在 Linux 上，或者环境变量关了），下面几条没有可验的东西。
    private func installed() throws {
        guard QuietPoint.shared.install() else {
            throw XCTSkip(
                QuietPoint.switchedOff ? "环境变量关了数任务片段，用它的用例走原来的办法等" : "这个平台上数不了任务片段，用它的用例走原来的办法等")
        }
    }

    /// 等到了的那一刻，之前排下去的事全都做完了：几十个任务，各自在 actor 上来回几十趟、中间还重新排队，
    /// 一个数都不少。猜着等（看几眼没变化）在这里是会少的。
    func testWhenItIsReachedEverythingStartedBeforeHasRunToItsEnd() async throws {
        try installed()
        for round in 0..<200 {
            let tally = Tally()
            for _ in 0..<40 {
                Task {
                    for _ in 0..<25 {
                        await tally.add()
                        await Task {}.value
                    }
                }
            }
            let rest = await QuietPoint.shared.rest()
            XCTAssertEqual(rest, .reached, "第 \(round) 轮")
            let count = await tally.count
            XCTAssertEqual(count, 40 * 25, "第 \(round) 轮：停下来的那一刻还有没做完的")
            if rest != .reached || count != 40 * 25 { return }
        }
    }

    /// 一件事引出下一件（任务里再起任务）也算在内：引出来的那些做完了才算停。
    func testWorkStartedByOtherWorkIsWaitedForToo() async throws {
        try installed()
        let tally = Tally()
        @Sendable func spawn(_ depth: Int) {
            Task {
                await tally.add()
                if depth > 0 {
                    spawn(depth - 1)
                    spawn(depth - 1)
                }
            }
        }
        spawn(9)
        let rest = await QuietPoint.shared.rest()
        XCTAssertEqual(rest, .reached)
        let count = await tally.count
        XCTAssertEqual(count, (1 << 10) - 1)
    }

    /// 事情从一个任务交到另一个任务手上的各种办法——任务组、`async let`、异步流、别的任务来恢复的
    /// continuation、actor 之间来回、不同优先级的独立任务、取消——都数得到：停下来的那一刻，一件都不少。
    func testEveryWayOfHandingWorkOnIsCounted() async throws {
        try installed()
        actor Relay {
            private var other: Relay?
            private(set) var bounces = 0
            func pair(with other: Relay) { self.other = other }
            func bounce(_ left: Int) async {
                bounces += 1
                if left > 0 { await other?.bounce(left - 1) }
            }
        }
        final class Parked: @unchecked Sendable {
            private let lock = NSLock()
            private var waiting: [CheckedContinuation<Void, Never>] = []
            func park(_ continuation: CheckedContinuation<Void, Never>) {
                lock.withLock { waiting.append(continuation) }
            }
            func takeAll() -> [CheckedContinuation<Void, Never>] {
                lock.withLock {
                    defer { waiting = [] }
                    return waiting
                }
            }
        }
        for round in 0..<30 {
            let tally = Tally()
            // 任务组和 async let。
            Task {
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<50 { group.addTask { await tally.add() } }
                }
                async let one: Void = tally.add()
                async let two: Void = tally.add()
                _ = await (one, two)
            }
            // 异步流：一头出，一头收。
            let (stream, feed) = AsyncStream.makeStream(of: Int.self)
            Task { for await _ in stream { await tally.add() } }
            Task {
                for value in 0..<100 { feed.yield(value) }
                feed.finish()
            }
            // 停在 continuation 上的，由别的任务来恢复。
            let parked = Parked()
            for _ in 0..<20 {
                Task {
                    await withCheckedContinuation { parked.park($0) }
                    await tally.add()
                }
            }
            Task {
                var resumed = 0
                while resumed < 20 {
                    let ready = parked.takeAll()
                    for continuation in ready { continuation.resume() }
                    resumed += ready.count
                    if ready.isEmpty { await Task {}.value }
                }
            }
            // 两个 actor 之间来回。
            let (here, there) = (Relay(), Relay())
            await here.pair(with: there)
            await there.pair(with: here)
            Task { await here.bounce(99) }
            // 不同优先级的独立任务；一个被取消的。
            for priority in [TaskPriority.background, .utility, .medium, .high] {
                Task.detached(priority: priority) { await tally.add() }
            }
            let shelved = Parked()
            let cancelled = Task {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { shelved.park($0) }
                } onCancel: {
                    Task { await tally.add() }
                }
            }
            cancelled.cancel()

            let rest = await QuietPoint.shared.rest()
            XCTAssertEqual(rest, .reached, "第 \(round) 轮")
            let count = await tally.count
            let bounces = await (here.bounces, there.bounces)
            XCTAssertEqual(count, 50 + 2 + 100 + 20 + 4 + 1, "第 \(round) 轮：停下来的那一刻还有没做完的")
            XCTAssertEqual(bounces.0 + bounces.1, 100, "第 \(round) 轮")
            for continuation in shelved.takeAll() { continuation.resume() }
            if rest != .reached || count != 177 || bounces.0 + bounces.1 != 100 { return }
        }
    }

    /// 靠真时间醒来的不算「手上的事」：有人睡着（要睡很久）的时候照样等得到。
    func testSomeoneAsleepOnRealTimeDoesNotHoldItUp() async throws {
        try installed()
        let sleeper = Task { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        let started = DispatchTime.now().uptimeNanoseconds
        let rest = await QuietPoint.shared.rest(withinSeconds: 30)
        sleeper.cancel()
        XCTAssertEqual(rest, .reached)
        XCTAssertLessThan(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9, 20)
    }

    /// 来等的人自己可以不在数里：刚从真时间的睡眠里醒来就来等，照样等得到，不会干等到时限。
    func testACallerWhoJustWokeFromARealSleepIsAnsweredToo() async throws {
        try installed()
        let tally = Tally()
        for round in 0..<100 {
            try await Task.sleep(nanoseconds: 200_000)
            for _ in 0..<10 { Task { await tally.add() } }
            let rest = await QuietPoint.shared.rest(withinSeconds: 5)
            XCTAssertEqual(rest, .reached, "第 \(round) 轮")
            let count = await tally.count
            XCTAssertEqual(count, (round + 1) * 10, "第 \(round) 轮")
            if rest != .reached || count != (round + 1) * 10 { return }
        }
    }

    /// 有人空转（一直在重新排队）就永远没有停下来的一刻：到时限报出来，不会一直等下去。
    func testSomeoneSpinningIsReportedAtTheLimit() async throws {
        try installed()
        let spinner = Task {
            while !Task.isCancelled { await Task {}.value }
        }
        let rest = await QuietPoint.shared.rest(withinSeconds: 0.3)
        spinner.cancel()
        guard case .timedOut(let outstanding) = rest else { return XCTFail("空转着却报了 \(rest)") }
        XCTAssertGreaterThanOrEqual(outstanding, 1)
        // 空转的停了之后又等得到。
        let after = await QuietPoint.shared.rest()
        XCTAssertEqual(after, .reached)
    }

    /// 没装的时候不等，立刻说「没等」——调用方凭这个改用原来的办法。
    func testWithoutInstallingItSaysSoAtOnce() async {
        QuietPoint.shared.remove()
        let rest = await QuietPoint.shared.rest()
        XCTAssertEqual(rest, .unavailable)
        let reached = await QuietPoint.shared.reached()
        XCTAssertFalse(reached)
    }

    /// 关它的只有它自己的开关。拿快的等待查用例的那一遍（`CASTLINK_FAST_WAIT=1`）不关：装它的类都是「拨一步、
    /// 等各方停下来」的写法，那一遍不装就退回猜的，挤着跑量出来的全是「差一步」（以前那一遍是不装的）。
    func testOnlyItsOwnSwitchTurnsItOff() {
        XCTAssertFalse(QuietPoint.isSwitchedOff(by: [:]))
        XCTAssertFalse(QuietPoint.isSwitchedOff(by: ["CASTLINK_FAST_WAIT": "1"]), "快等那一遍照常装")
        XCTAssertFalse(QuietPoint.isSwitchedOff(by: ["CASTLINK_QUIET_POINT": "1"]))
        XCTAssertTrue(QuietPoint.isSwitchedOff(by: ["CASTLINK_QUIET_POINT": "0"]))
        XCTAssertTrue(QuietPoint.isSwitchedOff(by: ["CASTLINK_QUIET_POINT": "0", "CASTLINK_FAST_WAIT": "1"]))
    }

    /// 该装得上的地方装不上要红，不能只是跳过。在 Linux 上、开关没关却装不上，就是运行时那个入口不见了或者
    /// 变了样——用它的类那时全都悄悄退回猜的那条路，而上面几条只会显示「跳过」。别的平台、关了开关：说装不上，
    /// 什么都不改。该不该装这里照环境变量自己算，不问 `switchedOff`：快等那一遍跑到这里，验的就是「照常装」。
    func testItInstallsWhereverItShould() {
        #if os(Linux)
        let should = ProcessInfo.processInfo.environment["CASTLINK_QUIET_POINT"] != "0"
        #else
        let should = false
        #endif
        XCTAssertEqual(QuietPoint.shared.install(), should)
        XCTAssertEqual(QuietPoint.shared.isInstalled, should)
    }

    /// 卸掉的时候还在等的人拿到「没等」，不会被晾着。
    func testRemovingWhileSomeoneWaitsLetsThemGo() async throws {
        try installed()
        let spinner = Task {
            while !Task.isCancelled { await Task {}.value }
        }
        let waiting = Task { await QuietPoint.shared.rest(withinSeconds: 60) }
        try await Task.sleep(nanoseconds: 20_000_000)
        QuietPoint.shared.remove()
        let rest = await waiting.value
        spinner.cancel()
        XCTAssertEqual(rest, .unavailable)
    }

    /// 接手的任务片段是照「在默认执行器上」跑的。要是被当成在别的执行器上，片段里每进一个不属于任何 actor 的
    /// 异步函数都会重新排一次队：结果照样对，可是慢，而且跑的次序和不装的时候不是一回事了。
    /// 这里看的就是这个：一连串不挂起的异步调用，从头到尾是一个片段。
    func testAChainOfPlainAsyncCallsRunsAsOnePiece() async throws {
        try installed()
        @Sendable func nested(_ depth: Int) async -> Int {
            depth == 0 ? 0 : 1 + (await nested(depth - 1))
        }
        _ = await QuietPoint.shared.rest()
        let before = QuietPoint.shared.piecesFinished
        let depth = await Task { await nested(500) }.value
        _ = await QuietPoint.shared.rest()
        XCTAssertEqual(depth, 500)
        XCTAssertLessThan(QuietPoint.shared.piecesFinished - before, 50, "每进一个异步函数都重新排了队")
    }

    /// 用它的场景跑到的代码里不能有数不到的 `Task.yield()`：让出的那一小段（任务已经挂起、还没重新排上队）
    /// 运行时不经这里的手——正好卡在那一小段里的话，会把「还有人要接着跑」当成「都停下来了」。
    /// 产品和仿真的代码里（工具除外，它们不在用例里跑）每一处都要有交代，两条路：
    /// - 改成 `await Task {}.value`：效果一样，数得到。它每次要建一个任务，写在 actor 里时那个空任务还会排到
    ///   同一个 actor 上——仿真件和不常走的地方合适，每一帧都走的地方不该为了用例换成它；
    /// - 留着，记进下面这张表：路径，和为什么数不到也不要紧（比如走虚拟时钟的场景跑不到它）。
    private static let yieldsThatNeedNotBeCounted: [String: String] = [:]

    func testProductAndSimulationCodeNeverYieldsBehindItsBack() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        let files = try XCTUnwrap(
            FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var scanned = 0
        var offenders: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let path = String(file.path.dropFirst(sources.path.count + 1))
            guard !path.hasPrefix("Tools/"), Self.yieldsThatNeedNotBeCounted[path] == nil else { continue }
            scanned += 1
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("Task.yield()") else { continue }
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let code = line.components(separatedBy: "//")[0]
                if code.contains("Task.yield()") { offenders.append("\(path):\(index + 1)") }
            }
        }
        XCTAssertGreaterThan(scanned, 100, "没扫到源文件：\(sources.path)")
        XCTAssertEqual(
            offenders, [],
            "这些地方用了 Task.yield()，数任务片段的用例设施数不到它。要么改成 await Task {}.value（仿真件、不常走的地方），"
                + "要么确认走虚拟时钟的场景跑不到它，把路径和理由记进 QuietPointTests.yieldsThatNeedNotBeCounted")
        for path in Self.yieldsThatNeedNotBeCounted.keys {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: sources.appendingPathComponent(path).path),
                "豁免表里的 \(path) 已经不在了，删掉这一行")
        }
    }

    /// 装着的时候，`waitUntil` 等的事要是手上这些任务就能带来，一觉都不用睡；要靠真时间的照旧等得到。
    func testWaitUntilSeesWhatTheWorkAtHandBrings() async throws {
        try installed()
        let tally = Tally()
        Task {
            for _ in 0..<100 {
                await tally.add()
                await Task {}.value
            }
        }
        try await waitUntil("手上的事做完") { await tally.count == 100 }

        let late = Tally()
        Task {
            try? await Task.sleep(nanoseconds: 30_000_000)
            await late.add()
        }
        try await waitUntil("靠真时间才来的", timeoutSeconds: 20) { await late.count == 1 }
    }
}
