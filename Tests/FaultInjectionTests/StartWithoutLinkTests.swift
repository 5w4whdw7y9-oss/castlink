import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 点开始的那一刻就没有网络：编排器在连接收端之前等网络，但只等到时限；到点这一次投屏以一个说得出的
/// 原因结束（`SessionCoordinator.LinkNeverCameUp`），不是一直等。投着的时候掉了网、等它回来没有这个时限。
final class StartWithoutLinkTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let monitor: VirtualConnectivityMonitor
        let source = ScriptedSource()
        let sink: StagedSink
        let log = SessionLog()
        let notes = RecordingNotes()
        let run: Outcome<Void>

        /// - Parameter limit: nil 是用编排器自己的默认时限。
        init(link: LinkConnectivity, limit: TimeSpan? = nil, _ plans: [StagedSink.Plan] = []) {
            sink = StagedSink(plans)
            monitor = VirtualConnectivityMonitor(initial: link)
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                connectivity: monitor, notes: notes)
            let (source, sink, log) = (self.source, self.sink, self.log)
            let peer = sink.peer
            run = Outcome {
                if let limit {
                    try await SessionCoordinator().run(
                        source: source, sink: sink, peer: peer, env: env, linkWaitAtStart: limit,
                        onEvent: { log.record($0) })
                } else {
                    try await SessionCoordinator().run(
                        source: source, sink: sink, peer: peer, env: env, onEvent: { log.record($0) })
                }
            }
        }

        /// 在等网络，而且时限的定时器已经挂上了（之后拨钟才算数）。
        func waiting() async throws {
            let (log, clock) = (self.log, self.clock)
            try await waitUntil("在等网络，时限挂上了") { log.count("waitingForLink") == 1 && clock.pendingCount >= 1 }
        }

        func fields(_ topic: String) -> [[String: String]] {
            notes.notes(about: topic).map { note in
                Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
            }
        }
    }

    /// 网络一直不来：等满 30 秒，以「一开始就没有网络」结束。接收端没去连，内容源没起（编排器这一层要等
    /// 接收端连上才起它；要它先起是上层的事）。
    func testANetworkThatNeverComesEndsTheCastAfterTheLimitWithItsOwnReason() async throws {
        let rig = Rig(link: .down)
        try await rig.waiting()

        rig.clock.advance(by: .milliseconds(29_999))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(rig.run.isDone, "还没到时限")
        rig.clock.advance(by: .milliseconds(1))
        let run = rig.run
        try await waitUntil("到点结束") { run.isDone }

        XCTAssertEqual(
            rig.run.error as? SessionCoordinator.LinkNeverCameUp,
            SessionCoordinator.LinkNeverCameUp(waited: .seconds(30)))
        XCTAssertEqual(SessionCoordinator.startLinkLimit, .seconds(30))
        XCTAssertEqual(rig.sink.connectAttempts, 0, "没有网络，不去连接收端")
        XCTAssertEqual(rig.source.startCount, 0)
        XCTAssertEqual(rig.log.events, ["waitingForLink"])
        XCTAssertEqual(rig.notes.topics, ["link.waiting", "link.wait.timeout"])
        XCTAssertEqual(rig.fields("link.wait.timeout"), [["afterMs": "30000"]])
        XCTAssertEqual(rig.clock.pendingCount, 0, "没有留下定时器")
    }

    /// 时限之内网络来了：照常去连、出画面，记 `link.restored`；之后时限的定时器不再作数。
    func testANetworkThatComesInTimeIsUsedAndTheLimitNoLongerApplies() async throws {
        let rig = Rig(link: .down)
        try await rig.waiting()
        rig.clock.advance(by: .seconds(12))
        rig.monitor.set(.up)

        let (log, sink) = (rig.log, rig.sink)
        try await waitUntil("网络来了之后连上、开始推流") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        XCTAssertEqual(rig.notes.topics.filter { $0.hasPrefix("link.") }, ["link.waiting", "link.restored"])
        XCTAssertEqual(rig.source.startCount, 1)

        rig.clock.advance(by: .seconds(60))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(rig.run.isDone, "已经连上了：开头的时限过了也不结束")
        XCTAssertEqual(rig.fields("link.wait.timeout").count, 0)
        rig.run.cancel()
        await rig.source.stop()
        let run = rig.run
        try await waitUntil("收尾") { run.isDone }
    }

    /// 时限由调用方给。
    func testTheLimitIsTheCallersToSet() async throws {
        let rig = Rig(link: .down, limit: .seconds(5))
        try await rig.waiting()
        rig.clock.advance(by: .milliseconds(4_999))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(rig.run.isDone)
        rig.clock.advance(by: .milliseconds(1))
        let run = rig.run
        try await waitUntil("到点结束") { run.isDone }
        XCTAssertEqual(
            rig.run.error as? SessionCoordinator.LinkNeverCameUp,
            SessionCoordinator.LinkNeverCameUp(waited: .seconds(5)))
        XCTAssertEqual(rig.fields("link.wait.timeout"), [["afterMs": "5000"]])
    }

    /// 等网络的时候用户点了停止：是「被喊停」，不是「没有网络」，也不记到点的那一笔。
    func testStoppingWhileWaitingIsNotReportedAsNoNetwork() async throws {
        let rig = Rig(link: .down)
        try await rig.waiting()
        rig.run.cancel()
        let run = rig.run
        try await waitUntil("喊停后马上收尾", timeoutSeconds: 2) { run.isDone }
        XCTAssertTrue(rig.run.error is CancellationError, "实际是 \(String(describing: rig.run.error))")
        XCTAssertEqual(rig.notes.topics, ["link.waiting"])
        XCTAssertEqual(rig.sink.connectAttempts, 0)
        XCTAssertEqual(rig.clock.pendingCount, 0, "时限的定时器撤了")
    }

    /// 一开始网络是通的：不等、不挂时限。
    func testWithTheNetworkUpNothingIsWaitedFor() async throws {
        let rig = Rig(link: .up)
        let (log, sink) = (rig.log, rig.sink)
        try await waitUntil("直接连上、开始推流") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        XCTAssertEqual(rig.log.count("waitingForLink"), 0)
        XCTAssertEqual(rig.notes.topics.filter { $0.hasPrefix("link.") }, [])
        rig.run.cancel()
        await rig.source.stop()
        let run = rig.run
        try await waitUntil("收尾") { run.isDone }
    }

    /// 投着的时候掉了网：等它回来没有时限——过了开头那个时限的十倍还在等，回来了照常重连。
    func testAnOutageInTheMiddleOfACastIsWaitedOutWithoutALimit() async throws {
        let rig = Rig(link: .up)
        let (log, sink) = (rig.log, rig.sink)
        try await waitUntil("开始推流") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        rig.monitor.set(.down)
        _ = rig.source.emitVideo()  // 下一帧到来时发现网络断了
        try await waitUntil("在等网络回来") { log.count("waitingForLink") == 1 }

        rig.clock.advance(by: .seconds(300))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(rig.run.isDone, "投着的时候掉网：一直等")
        XCTAssertEqual(rig.fields("link.wait.timeout").count, 0)
        XCTAssertEqual(rig.sink.connectAttempts, 1, "网络没回来，不去连")

        rig.monitor.set(.up)
        try await waitUntil("网络回来后重连") { sink.connectAttempts == 2 }
        rig.run.cancel()
        await rig.source.stop()
        let run = rig.run
        try await waitUntil("收尾") { run.isDone }
    }
    /// 投着的时候网断了几秒，而连通性监听要过一阵才报断（真机上的监听去抖 2.5 秒：断得短就不报）。它报断
    /// 之前，会话是靠发送报错发现断了的，走的是「算失败、退避、再连」那条路，每一次都连不上、都算一次；
    /// 它报断之后才转成等网络，不再算。按 App 的默认重连办法（最多连着失败 8 次，退避 0.25 秒起翻倍），
    /// 就算每次都是马上连不上（最费次数的情形），这 2.5 秒里也只用掉 4 次：这一次投屏不结束，网络回来照常接上。
    func testAnOutageReportedOnlyAfterADebounceDoesNotUseUpTheReconnectAllowance() async throws {
        let clock = VirtualClock()
        let monitor = VirtualConnectivityMonitor(initial: .up)
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
            connectivity: monitor, notes: notes)
        let refused = StagedSink.Plan.fail(.timedOut)
        let (source, log) = (ScriptedSource(), SessionLog())
        let sink = StagedSink([.succeed, refused, refused, refused])
        let peer = sink.peer
        // 和 `ReconnectPolicy()` 的默认值一样（那个类型在 App 这一层，这个测试包够不着）。
        let (allowance, firstBackoff, backoffCap) = (8, TimeSpan.milliseconds(250), TimeSpan.seconds(5))
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, maxReconnects: allowance,
                backoff: firstBackoff, maxBackoff: backoffCap, onEvent: { log.record($0) })
        }
        try await waitUntil("开始推流") { log.count("streaming") == 1 && sink.sessions.count == 1 }

        // 网断了。监听还没报；会话自己先报断（发送报错）。之后每次再连都马上连不上。
        sink.sessions[0].reportClosed()
        var elapsed: Int64 = 0
        for (failures, backoff) in [(1, 250), (2, 500), (3, 1000)] {
            try await waitUntil("第 \(failures) 次失败，在退避") {
                log.count("interrupted") == failures && clock.pendingCount == 1
            }
            clock.advance(by: .milliseconds(Int64(backoff)))
            elapsed += Int64(backoff)
        }
        try await waitUntil("第 4 次失败，在退避（2 秒）") { log.count("interrupted") == 4 && clock.pendingCount == 1 }
        XCTAssertEqual(elapsed, 1750, "这时离断网 1.75 秒")
        XCTAssertEqual(sink.connectAttempts, 4, "头一次连上的，加三次连不上的")

        // 断网 2.5 秒：监听报断。退避完了不再去连，改成等网络；之后多久都不再算失败。
        clock.advance(by: .milliseconds(750))
        monitor.set(.down)
        clock.advance(by: .milliseconds(1250))
        try await waitUntil("转成等网络") { log.count("waitingForLink") == 1 }
        clock.advance(by: .seconds(120))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(run.isDone, "这一次投屏没有因此结束")
        XCTAssertEqual(sink.connectAttempts, 4, "等网络的时候不去连")
        XCTAssertEqual(log.count("interrupted"), 4, "也不再算失败")
        XCTAssertLessThan(log.count("interrupted"), allowance, "离用完重连的额度还远")
        XCTAssertEqual(
            notes.notes(about: "session.interrupted").map { $0["failures"] }, ["1", "2", "3", "4"])

        // 网络回来：照常接上。
        monitor.set(.up)
        try await waitUntil("网络回来后连上、接着推流") { sink.connectAttempts == 5 && log.count("streaming") == 2 }
        XCTAssertEqual(notes.topics.filter { $0.hasPrefix("link.") }, ["link.waiting", "link.restored"])
        run.cancel()
        await source.stop()
        try await waitUntil("收尾") { run.isDone }
    }
}
