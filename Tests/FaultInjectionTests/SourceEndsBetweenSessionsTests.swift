import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 内容源在两条会话之间自己结束了（会话断了、编排器正在退避 / 等上层放行 / 等网络回来的时候）：编排器当场
/// 知道，不再重连，按「内容源结束了」收场——不是等到下一条会话建好、去要第一帧的时候才发现。
///
/// 真机上的来由：投着的时候手机离开了 Wi‑Fi，手机断开车载界面，内容源再请它 30 秒不回来就自己结束。
/// 连通性监听这时报着断，编排器在等网络（不设时限）；它要是不知道源已经没了，这一遍就一直停在「等待网络
/// 恢复」，等人带着手机走回来、网络恢复的那一刻才以失败结束。
final class SourceEndsBetweenSessionsTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let monitor = VirtualConnectivityMonitor(initial: .up)
        let source = ScriptedSource()
        let sink: StagedSink
        let log = SessionLog()
        let notes = RecordingNotes()
        let coordinator = SessionCoordinator()
        let run: Outcome<Void>

        init(_ plans: [StagedSink.Plan] = []) {
            sink = StagedSink(plans)
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                connectivity: monitor, notes: notes)
            let (source, sink, log, coordinator) = (self.source, self.sink, self.log, self.coordinator)
            let peer = sink.peer
            run = Outcome {
                try await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 5, backoff: .seconds(30),
                    onEvent: { log.record($0) })
            }
        }

        func streaming() async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("开始推流") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        }

        /// 编排器按「内容源结束了」收场：`run` 正常返回（不是抛错），内容源被停过，没有再去连接收端。
        func expectEndedBecauseTheSourceEnded(
            _ what: String, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let run = self.run
            try await waitUntil("\(what)：编排器收场", timeoutSeconds: 2, file: file, line: line) { run.isDone }
            XCTAssertNil(run.error, "\(what)：是内容源结束了，不是失败", file: file, line: line)
            XCTAssertEqual(sink.connectAttempts, 1, "\(what)：不再去连接收端", file: file, line: line)
            XCTAssertGreaterThanOrEqual(source.stopCount, 1, "\(what)：内容源照常被停一次", file: file, line: line)
            XCTAssertTrue(sink.sessions.allSatisfy(\.isTornDown), "\(what)：会话都拆了", file: file, line: line)
            XCTAssertEqual(
                notes.notes(about: "session.source_ended").map { $0["during"] }, ["reconnect"], what,
                file: file, line: line)
        }
    }

    /// 等网络回来的时候（监听报着断）内容源结束了：不等网络，当场收场。
    func testASourceThatEndsWhileWaitingForTheLinkEndsTheRunAtOnce() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.monitor.set(.down)
        _ = rig.source.emitVideo()  // 下一帧到来时发现网络断了
        let log = rig.log
        try await waitUntil("在等网络回来") { log.count("waitingForLink") == 1 }

        rig.source.finishStream()

        try await rig.expectEndedBecauseTheSourceEnded("等网络时内容源结束")
        XCTAssertEqual(rig.notes.notes(about: "link.restored").count, 0, "网络始终没回来")
        XCTAssertEqual(rig.clock.pendingCount, 0, "没有留下定时器")
    }

    /// 重连前退避的时候内容源结束了：不等退避完、不再连。
    func testASourceThatEndsWhileBackingOffEndsTheRunAtOnce() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.sink.sessions[0].reportClosed()
        let (log, clock) = (rig.log, rig.clock)
        try await waitUntil("进入退避") { log.count("interrupted") == 1 && clock.pendingCount == 1 }

        rig.source.finishStream()

        try await rig.expectEndedBecauseTheSourceEnded("退避时内容源结束")
        XCTAssertEqual(rig.clock.pendingCount, 0, "退避的定时器撤了")
        XCTAssertEqual(rig.log.count("interrupted"), 1, "没有因此多算一次失败")
    }

    /// 上层让接收端歇着的时候（等放行）内容源结束了：不等放行。
    func testASourceThatEndsWhileTheSinkIsRestingEndsTheRunAtOnce() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.coordinator.suspendSink()
        let (log, sink) = (rig.log, rig.sink)
        try await waitUntil("接收端歇着，在等放行") {
            log.count("waitingForLink") == 1 && sink.sessions[0].isTornDown
        }

        rig.source.finishStream()

        try await rig.expectEndedBecauseTheSourceEnded("歇着时内容源结束")
        XCTAssertEqual(rig.notes.notes(about: "sink.resume.timeout").count, 0, "没有等满歇着的时限")
    }

    /// 内容源在会话断掉之前就结束了、编排器还没来得及取到（先结束，会话随后断）：断了之后一样当场收场。
    func testASourceThatHadAlreadyEndedWhenTheSessionBrokeIsNoticedBeforeReconnecting() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.monitor.set(.down)
        _ = rig.source.emitVideo()
        let log = rig.log
        try await waitUntil("在等网络回来") { log.count("waitingForLink") == 1 }
        // 两条会话之间出的帧取出来就丢；丢完之后流结束。
        _ = rig.source.emitVideo()
        _ = rig.source.emitVideo()
        rig.source.finishStream()

        try await rig.expectEndedBecauseTheSourceEnded("丢了几帧之后内容源结束")
    }

    /// 对照：内容源没结束，网络回来照常重连（上面那几条不是「一断就收场」）。
    func testWithTheSourceStillRunningTheLinkComingBackReconnectsAsBefore() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.monitor.set(.down)
        _ = rig.source.emitVideo()
        let (log, sink) = (rig.log, rig.sink)
        try await waitUntil("在等网络回来") { log.count("waitingForLink") == 1 }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(rig.run.isDone)

        rig.monitor.set(.up)
        try await waitUntil("网络回来后重连、接着推流") { sink.connectAttempts == 2 && log.count("streaming") == 2 }
        XCTAssertEqual(rig.notes.notes(about: "session.source_ended").count, 0)
        rig.run.cancel()
        await rig.source.stop()
        let run = rig.run
        try await waitUntil("收尾") { run.isDone }
    }
    /// 正在重新连接收端的那一下（连接还没返回）内容源结束了：在途的那次连接当场取消，编排器按「内容源结束了」
    /// 收场——不等这次连接自己连完或者超时。连接认取消的接收端（四种真的
    /// 接收端都认）就到此为止：没有第二条会话。
    func testASourceThatEndsWhileTheSinkIsReconnectingCancelsThatConnectAndEndsAtOnce() async throws {
        let rig = Rig([.succeed, .hang])
        try await rig.streaming()
        let (sink, clock, source, log) = (rig.sink, rig.clock, rig.source, rig.log)

        // 会话断了，重连的那一下卡着没返回（要等到被取消才收手）。重连前的退避（这里配的 30 秒）：等它挂上，
        // 正好拨过它。
        let closed = clock.scheduledCount
        sink.sessions[0].reportClosed()
        let backoff = await clock.advance(past: .seconds(30), armedSince: closed)
        XCTAssertTrue(backoff.armed, "会话断了，重连前的退避挂上了")
        try await waitUntil("重连的连接在途") { sink.pendingConnects == 1 }
        source.finishStream()

        let run = rig.run
        try await waitUntil("在途的连接被取消，编排器收场", timeoutSeconds: 2) { run.isDone }
        XCTAssertNil(run.error, "是内容源结束了，不是失败")
        XCTAssertEqual(sink.connectAttempts, 2)
        XCTAssertEqual(sink.pendingConnects, 0, "那次连接收了手")
        XCTAssertEqual(sink.sessions.count, 1, "没有第二条会话")
        XCTAssertTrue(sink.sessions.allSatisfy(\.isTornDown))
        XCTAssertEqual(log.count("connected"), 1)
        XCTAssertEqual(log.count("streaming"), 1)
        XCTAssertEqual(rig.notes.notes(about: "session.source_ended").map { $0["during"] }, ["reconnect"])
    }

    /// 同上，可在途的那次连接偏偏在被取消的那一刻连成了（取消来得晚了一步，真连接会有的）：这条刚建好的
    /// 会话当场拆掉，不报「连上了」「开始推流」——不然界面会闪一下「正在投屏」再结束。
    func testAReconnectThatCompletesJustAsTheSourceEndsDoesNotFlashANewSession() async throws {
        let rig = Rig([.succeed, .succeedOnceCancelled])
        try await rig.streaming()
        let (sink, clock, source, log) = (rig.sink, rig.clock, rig.source, rig.log)

        let closed = clock.scheduledCount
        sink.sessions[0].reportClosed()
        let backoff = await clock.advance(past: .seconds(30), armedSince: closed)
        XCTAssertTrue(backoff.armed, "会话断了，重连前的退避挂上了")
        try await waitUntil("重连的连接在途") { sink.pendingConnects == 1 }
        source.finishStream()

        let run = rig.run
        try await waitUntil("连完之后编排器收场", timeoutSeconds: 2) { run.isDone }
        XCTAssertNil(run.error, "是内容源结束了，不是失败")
        XCTAssertEqual(sink.sessions.count, 2, "第二条会话连成了")
        XCTAssertTrue(sink.sessions.allSatisfy(\.isTornDown), "但当场拆掉了")
        XCTAssertEqual(log.count("connected"), 1, "没有报第二次「连上了」")
        XCTAssertEqual(log.count("streaming"), 1, "也没有报第二次「开始推流」")
        XCTAssertEqual(rig.notes.notes(about: "session.source_ended").map { $0["during"] }, ["reconnect"])
        XCTAssertEqual(sink.sessions[1].frames.count, 0, "新会话一帧都没送")
    }
}
