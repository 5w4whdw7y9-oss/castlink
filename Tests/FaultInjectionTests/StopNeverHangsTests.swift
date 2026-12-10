import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 最不配合的内容源：帧流一帧不出，要帧的那一下也不响应取消。
private final class DeafSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("deaf")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 30, providesAudio: false)
    private let lock = NSLock()
    private var pullCount = 0

    /// 帧流被要过几次帧。
    var pulls: Int { lock.withLock { pullCount } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream(unfolding: { [self] in
            lock.withLock { pullCount += 1 }
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            return nil
        })
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

/// 在每个阶段喊停，时钟一点都不推进：必须在限定的真实时间内收尾，不能等一段只有时钟走了才会结束的等待，
/// 也不能被内容源的回注接口拖住。
final class StopNeverHangsTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let monitor: VirtualConnectivityMonitor?
        let source = ScriptedSource()
        let sink: StagedSink
        let log = SessionLog()
        let run: Outcome<Void>

        init(_ plans: [StagedSink.Plan] = [], link: LinkConnectivity? = nil) {
            sink = StagedSink(plans)
            monitor = link.map { VirtualConnectivityMonitor(initial: $0) }
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                connectivity: monitor)
            let (source, sink, log) = (self.source, self.sink, self.log)
            let peer = sink.peer
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 5, backoff: .seconds(30),
                    onEvent: { log.record($0) })
            }
        }

        func streaming(_ sessions: Int = 1) async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("第 \(sessions) 条会话开始推流") {
                log.count("streaming") >= sessions && sink.sessions.count >= sessions
            }
        }

        /// 喊停（与控制器做的一样：取消编排任务、停掉内容源），要求 2 秒真实时间内收尾。
        func stopAndExpectPromptExit(
            _ what: String, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let begun = Date()
            run.cancel()
            await source.stop()
            let run = self.run
            try await waitUntil("\(what)：喊停后编排器应马上收尾", timeoutSeconds: 2, file: file, line: line) {
                run.isDone
            }
            XCTAssertLessThan(Date().timeIntervalSince(begun), 2, what, file: file, line: line)
            XCTAssertTrue(sink.sessions.allSatisfy(\.isTornDown), "\(what)：每条会话都要拆掉", file: file, line: line)
        }
    }

    // MARK: 各个阶段

    func testStopWhileTheFirstConnectIsPending() async throws {
        let rig = Rig([.hang])
        let sink = rig.sink
        try await waitUntil("首连卡在半路") { sink.pendingConnects == 1 }
        try await rig.stopAndExpectPromptExit("首连进行中")
        XCTAssertEqual(rig.source.startCount, 0, "还没连上，内容源不该被启动")
    }

    /// 连上的那一刻正好被喊停：这条会话用不上了，当场拆掉；内容源不必启动。
    func testStopArrivingJustAsTheFirstConnectCompletesDoesNotStartTheSource() async throws {
        let rig = Rig([.succeedOnceCancelled])
        let sink = rig.sink
        try await waitUntil("首连卡在半路") { sink.pendingConnects == 1 }
        try await rig.stopAndExpectPromptExit("连上的同时喊停")
        XCTAssertEqual(sink.sessions.count, 1, "那条会话确实建出来了")
        XCTAssertEqual(rig.source.startCount, 0, "内容源不该被启动")
        XCTAssertEqual(rig.log.events, ["connecting(0)"], "不报已连上、不报开始推流")
    }

    func testStopWhileStreamingWithNothingToSend() async throws {
        let rig = Rig()
        try await rig.streaming()
        try await rig.stopAndExpectPromptExit("画面静止、没有帧要发")
    }

    func testStopWhileASendIsStuck() async throws {
        let rig = Rig()
        try await rig.streaming()
        let session = rig.sink.sessions[0]
        session.hangSends()
        rig.source.emitVideo()
        try await waitUntil("发帧卡住") { session.stuckSends == 1 }
        try await rig.stopAndExpectPromptExit("一帧正卡在发送里")
    }

    func testStopDuringReconnectBackoff() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.sink.sessions[0].reportClosed()
        let (log, clock) = (rig.log, rig.clock)
        try await waitUntil("会话断开、进入退避（时钟不走，退避永远到不了点）") {
            log.count("interrupted") == 1 && clock.pendingCount == 1
        }
        try await rig.stopAndExpectPromptExit("重连退避中")
        XCTAssertEqual(rig.clock.pendingCount, 0, "退避的定时器要撤掉")
        XCTAssertEqual(rig.sink.connectAttempts, 1, "喊停之后不该再去连")
    }

    /// 退避中热点又断了，这时喊停：直接收尾，不再报「在等热点」、更不去连。
    func testStopDuringBackoffWithTheLinkDownDoesNotStartWaitingForIt() async throws {
        let rig = Rig(link: .up)
        try await rig.streaming()
        rig.sink.sessions[0].reportClosed()
        let (log, clock) = (rig.log, rig.clock)
        try await waitUntil("进入退避") { log.count("interrupted") == 1 && clock.pendingCount == 1 }
        rig.monitor?.set(.down)
        try await rig.stopAndExpectPromptExit("退避中、热点断着")
        XCTAssertEqual(log.count("waitingForLink"), 0, "喊停之后不该再报在等热点")
        XCTAssertEqual(rig.sink.connectAttempts, 1, "喊停之后不该再去连")
    }

    func testStopWhileAReconnectAttemptIsPending() async throws {
        let rig = Rig([.succeed, .hang])
        try await rig.streaming()
        rig.sink.sessions[0].reportClosed()
        let (log, clock, sink) = (rig.log, rig.clock, rig.sink)
        try await waitUntil("进入退避") { log.count("interrupted") == 1 && clock.pendingCount == 1 }
        clock.advance(by: .seconds(30))
        try await waitUntil("重连卡在半路") { sink.pendingConnects == 1 }
        try await rig.stopAndExpectPromptExit("重连进行中")
    }

    func testStopWhileWaitingForTheLinkBeforeTheFirstConnect() async throws {
        let rig = Rig(link: .down)
        let log = rig.log
        try await waitUntil("在等热点恢复") { log.count("waitingForLink") == 1 }
        try await rig.stopAndExpectPromptExit("首连前等热点")
        XCTAssertEqual(rig.sink.connectAttempts, 0)
    }

    /// 等热点的时候喊停，之后再投一次（热点还断着）：新的一次照样要等热点，不能直接去连。
    func testWaitingForTheLinkStillWorksAfterAnEarlierCastWasStoppedWhileWaiting() async throws {
        let clock = VirtualClock()
        let monitor = VirtualConnectivityMonitor(initial: .down)
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
            connectivity: monitor)

        func cast() -> (StagedSink, ScriptedSource, SessionLog, Outcome<Void>) {
            let (sink, source, log) = (StagedSink(), ScriptedSource(), SessionLog())
            let peer = sink.peer
            let run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, onEvent: { log.record($0) })
            }
            return (sink, source, log, run)
        }

        let first = cast()
        try await waitUntil("第一次：在等热点") { first.2.count("waitingForLink") == 1 }
        first.3.cancel()
        await first.1.stop()
        try await waitUntil("第一次：喊停后收尾", timeoutSeconds: 2) { first.3.isDone }

        let second = cast()
        try await waitUntil("第二次：也在等热点") { second.2.count("waitingForLink") == 1 }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(second.0.connectAttempts, 0, "热点还断着，不该去连")
        monitor.set(.up)
        try await waitUntil("热点恢复后才去连") { second.0.connectAttempts == 1 }
        second.3.cancel()
        await second.1.stop()
        try await waitUntil("第二次：喊停后收尾", timeoutSeconds: 2) { second.3.isDone }
    }

    func testStopWhileWaitingForTheLinkAfterItDropped() async throws {
        let rig = Rig(link: .up)
        try await rig.streaming()
        rig.monitor?.set(.down)
        rig.source.emitVideo()  // 下一帧到来时发现热点断了
        let log = rig.log
        try await waitUntil("在等热点恢复") { log.count("waitingForLink") == 1 }
        try await rig.stopAndExpectPromptExit("掉线后等热点")
        XCTAssertEqual(rig.sink.connectAttempts, 1, "喊停之后不该再去连")
    }

    // MARK: 内容源的回注接口不返回

    /// 手指按着、回注接口卡死：喊停照样马上收尾，会话照样拆掉。
    func testStopWithAFingerHeldIsNotHeldUpByAnInjectThatNeverReturns() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.source.blockInjection()
        rig.sink.sessions[0].touchDown(slot: 0)
        let source = rig.source
        try await waitUntil("按下卡在回注接口里") { source.stuckInjectionCount == 1 }
        try await rig.stopAndExpectPromptExit("回注接口卡死、手指按着")
    }

    /// 回注接口卡死的时候会话断了：拆会话、退避、重连都不被它拖住。
    func testSessionBreakIsNotHeldUpByAnInjectThatNeverReturns() async throws {
        let rig = Rig([.succeed, .hang])
        try await rig.streaming()
        rig.source.blockInjection()
        let first = rig.sink.sessions[0]
        first.touchDown(slot: 0)
        let (source, log, clock, sink) = (rig.source, rig.log, rig.clock, rig.sink)
        try await waitUntil("按下卡在回注接口里") { source.stuckInjectionCount == 1 }
        first.reportClosed()
        try await waitUntil("会话照样拆掉并进入退避") {
            first.isTornDown && log.count("interrupted") == 1 && clock.pendingCount == 1
        }
        clock.advance(by: .seconds(30))
        try await waitUntil("照样去重连") { sink.pendingConnects == 1 }
        try await rig.stopAndExpectPromptExit("回注接口卡死、重连进行中")
    }

    /// 重连上了之后要向内容源要关键帧。回注接口卡死也不耽误新会话出画面，喊停照样马上收尾。
    func testAStuckKeyframeRequestAfterReconnectDoesNotHoldUpTheNewSession() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.source.blockInjection()
        rig.sink.sessions[0].reportClosed()
        let (log, clock, sink, source) = (rig.log, rig.clock, rig.sink, rig.source)
        try await waitUntil("进入退避") { log.count("interrupted") == 1 && clock.pendingCount == 1 }
        clock.advance(by: .seconds(30))
        try await waitUntil("重连上了，要关键帧卡在回注接口里") {
            sink.sessions.count == 2 && source.stuckInjectionCount == 1
        }
        try await waitUntil("新会话照样报开始推流") { log.count("streaming") == 2 }
        source.emitVideo()
        let second = sink.sessions[1]
        try await waitUntil("帧照样送进新会话") { second.sentCount == 1 }
        try await rig.stopAndExpectPromptExit("重连后要关键帧时回注接口卡死")
    }

    // MARK: 不配合的宿与源

    /// 会话拆掉之后输入流还开着（宿没有在收尾时结束它）：编排器不等它自己结束。
    func testStopIsNotHeldUpByASessionWhoseInputStreamStaysOpen() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.sink.sessions[0].keepInputOpenAfterTeardown()
        rig.sink.sessions[0].touchDown(slot: 0)
        let source = rig.source
        try await waitUntil("按下回注了") { source.heldSlots == [0] }
        try await rig.stopAndExpectPromptExit("输入流不结束的宿")
        try await waitUntil("按着的手指照样被放开") { source.heldSlots.isEmpty }
    }

    /// 内容源的帧流不响应取消（要帧的那一下永不返回）：喊停不等它。
    func testStopIsNotHeldUpByASourceWhoseStreamIgnoresCancellation() async throws {
        let source = DeafSource()
        let sink = StagedSink()
        let log = SessionLog()
        let clock = VirtualClock()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock))
        let peer = sink.peer
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, onEvent: { log.record($0) })
        }
        try await waitUntil("开始推流、已经去要帧") { log.count("streaming") == 1 && source.pulls == 1 }

        run.cancel()
        await source.stop()
        try await waitUntil("帧流不响应取消的源：喊停后应马上收尾", timeoutSeconds: 2) { run.isDone }
        XCTAssertTrue(sink.sessions[0].isTornDown)
        XCTAssertEqual(source.pulls, 1, "喊停之后不再向源要帧")
    }

    // MARK: 喊停与别的事撞在一起

    /// 会话自己断开的同时喊停，先后随机，反复 300 次（平时 50 次，`StressRounds`）：每次都要马上收尾。
    func testStopRacingWithTheSessionClosingItself() async throws {
        for round in 0..<StressRounds.count(full: 300, quick: 50) {
            let rig = Rig()
            try await rig.streaming()
            let session = rig.sink.sessions[0]
            if round % 3 == 0 { rig.source.emitVideo() }
            let jitter = UInt64.random(in: 0...200_000)
            async let closing: Void = {
                try? await Task.sleep(nanoseconds: jitter)
                session.reportClosed()
            }()
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...200_000))
            try await rig.stopAndExpectPromptExit("第 \(round) 轮：会话自己断开的同时喊停")
            await closing
        }
    }

    /// 首连失败的同时喊停，反复 300 次（平时 50 次）。
    func testStopRacingWithAFailingFirstConnect() async throws {
        for round in 0..<StressRounds.count(full: 300, quick: 50) {
            let rig = Rig([.fail(.refused)])
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...100_000))
            try await rig.stopAndExpectPromptExit("第 \(round) 轮：首连失败的同时喊停")
        }
    }

    // MARK: 经控制器喊停

    private func makeController(_ sink: StagedSink, clock: VirtualClock) -> (CastController, ScriptedSource) {
        let source = ScriptedSource()
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock))
        let controller = CastController(
            CastEnvironment(
                runtime: runtime, sinks: [sink], sources: [SourceOption(id: source.id) { source }],
                store: InMemoryKeyValueStore(),
                reconnect: ReconnectPolicy(maxReconnects: 5, backoff: .seconds(30), maxBackoff: .seconds(30)))
        )
        return (controller, source)
    }

    /// `stopCasting()` 要在 2 秒真实时间内返回。
    private func assertStopCastingReturns(
        _ controller: CastController, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let stopping = Outcome { await controller.stopCasting() }
        try await waitUntil("\(what)：stopCasting 应马上返回", timeoutSeconds: 2, file: file, line: line) {
            stopping.isDone
        }
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session, what, file: file, line: line)
    }

    private func phase(_ controller: CastController) async -> SessionPhase? {
        await controller.snapshot.session?.phase
    }

    func testStopCastingReturnsWhileConnecting() async throws {
        let sink = StagedSink([.hang])
        let (controller, _) = makeController(sink, clock: VirtualClock())
        try await controller.cast(toHost: "car", port: 1, via: sink.id)
        try await waitUntil("连接卡在半路") { sink.pendingConnects == 1 }
        try await assertStopCastingReturns(controller, "连接中")
    }

    func testStopCastingReturnsWhileStreaming() async throws {
        let sink = StagedSink()
        let (controller, source) = makeController(sink, clock: VirtualClock())
        try await controller.cast(toHost: "car", port: 1, via: sink.id)
        try await waitUntil("开始推流") { source.startCount == 1 && sink.sessions.count == 1 }
        source.emitVideo()
        try await waitUntil("送出一帧") { sink.sessions[0].sentCount == 1 }
        try await assertStopCastingReturns(controller, "推流中")
        XCTAssertTrue(sink.sessions[0].isTornDown)
    }

    func testStopCastingReturnsDuringReconnectBackoff() async throws {
        let sink = StagedSink()
        let clock = VirtualClock()
        let (controller, source) = makeController(sink, clock: clock)
        try await controller.cast(toHost: "car", port: 1, via: sink.id)
        try await waitUntil("开始推流") { source.startCount == 1 && sink.sessions.count == 1 }
        sink.sessions[0].reportClosed()
        try await waitUntil("进入退避（时钟不走）") { clock.pendingCount >= 1 && sink.sessions[0].isTornDown }
        try await assertStopCastingReturns(controller, "重连退避中")
    }

    /// 会话因为连不上正在自行结束的同时调 `stopCasting()`，反复 200 次（平时 40 次）。
    func testStopCastingRacingWithACastThatIsFailingOnItsOwn() async throws {
        for round in 0..<StressRounds.count(full: 200, quick: 40) {
            let sink = StagedSink([.fail(.refused)])
            let (controller, _) = makeController(sink, clock: VirtualClock())
            try await controller.cast(toHost: "car", port: 1, via: sink.id)
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...150_000))
            try await assertStopCastingReturns(controller, "第 \(round) 轮：连不上、自行结束的同时喊停")
        }
    }

    /// 推流中会话自己断开的同时调 `stopCasting()`，反复 200 次（平时 40 次）。
    func testStopCastingRacingWithTheSessionClosingItself() async throws {
        for round in 0..<StressRounds.count(full: 200, quick: 40) {
            let sink = StagedSink()
            let (controller, source) = makeController(sink, clock: VirtualClock())
            try await controller.cast(toHost: "car", port: 1, via: sink.id)
            try await waitUntil("开始推流") { source.startCount == 1 && sink.sessions.count == 1 }
            let session = sink.sessions[0]
            let jitter = UInt64.random(in: 0...150_000)
            async let closing: Void = {
                try? await Task.sleep(nanoseconds: jitter)
                session.reportClosed()
            }()
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...150_000))
            try await assertStopCastingReturns(controller, "第 \(round) 轮：会话自己断开的同时喊停")
            await closing
        }
    }
}
