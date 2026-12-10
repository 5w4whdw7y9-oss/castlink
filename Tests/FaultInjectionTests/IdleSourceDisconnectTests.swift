import CarLifeSink
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 通知与快照对不上的连通性监听：快照可以先变而不发通知，也可以发一条与快照不符的通知。
private final class LaggingMonitor: ConnectivityMonitor, @unchecked Sendable {
    private let lock = NSLock()
    private var state = LinkConnectivity.up
    private let broadcast = ConnectivityBroadcast()

    var events: AsyncStream<LinkConnectivity> { broadcast.subscribe() }
    var subscriberCount: Int { broadcast.subscriberCount }
    func current() -> LinkConnectivity { lock.withLock { state } }
    /// 快照变成「断」，不发通知。
    func goDownSilently() { lock.withLock { state = .down } }
    /// 发一条通知，快照不动（通知到的时候事情已经过去了）。
    func announceWithoutChangingTheSnapshot(_ stale: LinkConnectivity) { broadcast.send(stale) }
}

/// 画面静止（内容源一帧都不出）的时候对端没了：宿自己知道连接断了，编排器也应当马上知道——
/// 不能等到下一帧画面出来、send 抛错了才开始重连。
final class IdleSourceDisconnectTests: XCTestCase {
    private func runScenario<Receiver: ScriptedReceiver>(
        _ what: String, receiver makeReceiver: (FaultWorld) throws -> Receiver, sink: any ProjectionSink,
        peer: DiscoveredPeer
    ) async throws {
        let world = FaultWorld()
        let receiver = try makeReceiver(world)
        let running = try await FaultScenarios.startStreaming(
            world: world, receiver: receiver, sink: sink, peer: peer)
        try await waitUntil("\(what)：对端收到 20 帧") { (receiver.latestFrames?.count ?? 0) >= 20 }
        running.source.stopTicking()  // 画面静止：之后内容源不再出帧
        // 回注慢一点（真的源要过一条加密通道）：下面等「关键帧请求到了内容源」等的就是它，
        // 不能看到「出画面」就当它已经到了。
        running.source.slowInjection(nanos: 30_000_000)
        try await Task.sleep(nanoseconds: 50_000_000)

        await receiver.powerOff()
        let log = running.log
        try await waitUntil("\(what)：画面静止时对端断电，编排器应当马上报中断", timeoutSeconds: 5) {
            log.count("interrupted") >= 1
        }
        try await waitUntil("\(what)：随后重连成功", timeoutSeconds: 10) { log.count("streaming") >= 2 }
        // 编排器是先把关键帧请求排进回注队列、再报「出画面」的，而请求由另一个任务送到内容源：
        // 「出画面」记下的那一刻它不一定已经到了。画面是静止的，没有别的东西可等，所以直接等它。
        let source = running.source
        try await waitUntil("\(what)：重连后要向内容源要关键帧", timeoutSeconds: 10) { source.keyframeRequests >= 1 }
        try await FaultScenarios.stop(running)
        await receiver.shutdown()
        await world.assertNothingLeftBehind(what)
    }

    func testEasyConnCarPowerOffWhileThePictureIsStill() async throws {
        // 握手时限给 3 秒（时间是真的，重连的握手是该成的，不压）。
        let sink = EasyConnReverseSink(
            handshakeTimeoutNanos: 3_000_000_000, pullHoldNanos: 5_000_000,
            livenessTimeout: .milliseconds(400))
        try await runScenario(
            "亿连",
            receiver: { world in
                let car = ScriptedEasyConnCar(fabric: world.wire)
                try car.start()
                return car
            }, sink: sink, peer: DiscoveredPeer(id: "car:10930", name: "scripted", sinkID: sink.id))
    }

    func testCarLifeCarPowerOffWhileThePictureIsStill() async throws {
        let sink = CarLifeSink(
            handshakeTimeoutNanos: 3_000_000_000, random: { Data(repeating: 7, count: $0) })
        try await runScenario(
            "CarLife",
            receiver: { world in
                let car = ScriptedCarLifeCar(fabric: world.wire)
                try car.start()
                return car
            }, sink: sink, peer: DiscoveredPeer(id: "carlife-car:7999", name: "scripted", sinkID: sink.id))
    }

    // MARK: 用可摆布的接收端把机制单独验一遍

    private struct Rig {
        let clock = VirtualClock()
        let monitor: VirtualConnectivityMonitor?
        let source = ScriptedSource()
        let sink = StagedSink()
        let log = SessionLog()
        let run: Outcome<Void>

        init(link: LinkConnectivity? = nil) {
            monitor = link.map { VirtualConnectivityMonitor(initial: $0) }
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                connectivity: monitor)
            let (source, sink, log) = (self.source, self.sink, self.log)
            let peer = sink.peer
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 3, backoff: .seconds(1),
                    onEvent: { log.record($0) })
            }
        }

        func streaming(_ sessions: Int = 1) async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("第 \(sessions) 条会话开始推流") {
                log.count("streaming") >= sessions && sink.sessions.count >= sessions
            }
        }

        func stop() async throws {
            run.cancel()
            await source.stop()
            let run = self.run
            try await waitUntil("喊停后收尾", timeoutSeconds: 5) { run.isDone }
        }
    }

    /// 会话自己说「我断了」，一帧都没有发：编排器拆掉它、按失败处理（计数、退避、重连）。
    func testASessionThatReportsItselfClosedIsReplacedWithoutAnyFrame() async throws {
        let rig = Rig()
        try await rig.streaming()
        let first = rig.sink.sessions[0]
        first.reportClosed()
        let (log, clock) = (rig.log, rig.clock)
        try await waitUntil("拆掉旧会话、进入退避") {
            first.isTornDown && log.count("interrupted") == 1 && clock.pendingCount == 1
        }
        XCTAssertEqual(first.sentCount, 0, "没有任何一帧被送进去")
        clock.advance(by: .seconds(1))
        try await rig.streaming(2)
        XCTAssertEqual(
            log.events,
            [
                "connecting(0)", "connected", "streaming", "interrupted", "connecting(1)", "connected",
                "streaming",
            ])
        let source = rig.source
        try await waitUntil("重连后向内容源要关键帧") { source.keyframeRequests == 1 }

        // 旧会话迟到的「我断了」不能把新会话也带走。
        first.reportClosed()
        rig.source.emitVideo()
        let second = rig.sink.sessions[1]
        try await waitUntil("新会话照常收帧") { second.sentCount == 1 }
        XCTAssertFalse(second.isTornDown)
        try await rig.stop()
    }

    /// 会话在一帧发到一半的时候断了（这一帧本身没有报错）：发完回头就得知，不等下一帧。
    func testASessionThatClosesWhileAFrameIsBeingSentIsNoticedRightAfterwards() async throws {
        let rig = Rig()
        try await rig.streaming()
        let first = rig.sink.sessions[0]
        first.holdSends()
        rig.source.emitVideo()
        try await waitUntil("一帧正在发送中") { first.stuckSends == 1 }
        first.reportClosed()
        try await Task.sleep(nanoseconds: 20_000_000)
        first.releaseSends()
        let log = rig.log
        try await waitUntil("这一帧发完，编排器马上得知会话断了") { first.isTornDown && log.count("interrupted") == 1 }
        XCTAssertEqual(first.sentCount, 1)
        try await rig.stop()
    }

    /// 会话收尾之后，没有人还在等它的「我断了」。
    func testNobodyKeepsWatchingASessionAfterItIsTornDown() async throws {
        let rig = Rig()
        try await rig.streaming()
        let first = rig.sink.sessions[0]
        try await waitUntil("推流时有人在等它的「我断了」") { first.closedWatchers == 1 }
        first.reportClosed()
        let (log, clock) = (rig.log, rig.clock)
        try await waitUntil("进入退避") { log.count("interrupted") == 1 && clock.pendingCount == 1 }
        clock.advance(by: .seconds(1))
        try await rig.streaming(2)
        let second = rig.sink.sessions[1]
        try await waitUntil("新会话有人看着") { second.closedWatchers == 1 }
        try await rig.stop()
        try await waitUntil("喊停之后没有人还在等") { second.closedWatchers == 0 && first.closedWatchers == 0 }
    }

    /// 两条会话之间来的帧不留给下一条会话：旧会话已经拆了、新会话还没连上的这一段，内容源交出来的画面
    /// 取出来就丢；新会话从它要来的那个关键帧接着收。
    ///
    /// 原来的规矩是「一帧不丢，留给下一条会话」。真手机上断了 10 秒，这 10 秒里攒的声音接上时补发
    /// 给了车机，车机的声音从此比画面慢。
    func testFramesThatCameBetweenSessionsAreNotGivenToTheNextSession() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.sink.sessions[0].reportClosed()
        let (log, clock, source) = (rig.log, rig.clock, rig.source)
        try await waitUntil("进入退避") { log.count("interrupted") == 1 && clock.pendingCount == 1 }
        // 会话之间来的帧：旧会话已经拆了，新会话还没连上。
        rig.source.emitVideo()
        rig.source.emitVideo()
        try await waitUntil("这两帧被取走了（不攒在内容源那里）") { source.pendingFrames == 0 }
        clock.advance(by: .seconds(1))
        try await rig.streaming(2)
        try await waitUntil("重连后向内容源要关键帧") { source.keyframeRequests == 1 }
        // 新会话建好之后出的：头一帧是它要来的关键帧，后面跟一帧增量。
        rig.source.emitVideo()
        rig.source.emitVideo()
        let second = rig.sink.sessions[1]
        try await waitUntil("新出的两帧送进新会话") { second.sentCount == 2 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(second.sentCount, 2, "会话之间来的那两帧没有跟着送进来")
        XCTAssertEqual(rig.sink.sessions[0].sentCount, 0)
        try await rig.stop()
    }

    /// 画面静止时热点掉了：不等下一帧，马上拆会话去等热点；恢复后立刻重连，不算失败、不退避。
    func testLinkLossWhileThePictureIsStillIsNoticedWithoutAnyFrame() async throws {
        let rig = Rig(link: .up)
        try await rig.streaming()
        let first = rig.sink.sessions[0]
        let monitor = try XCTUnwrap(rig.monitor)
        monitor.set(.down)
        let (log, clock, sink) = (rig.log, rig.clock, rig.sink)
        try await waitUntil("拆掉会话、转去等热点") { first.isTornDown && log.count("waitingForLink") == 1 }
        XCTAssertEqual(first.sentCount, 0)
        XCTAssertEqual(log.count("interrupted"), 0, "掉线不算失败")
        XCTAssertEqual(clock.pendingCount, 0, "不退避")
        XCTAssertEqual(sink.connectAttempts, 1, "热点断着不去连")

        monitor.set(.up)
        try await rig.streaming(2)
        XCTAssertEqual(
            log.events,
            [
                "connecting(0)", "connected", "streaming", "waitingForLink", "connecting(0)", "connected",
                "streaming",
            ])
        try await rig.stop()
        try await waitUntil("收尾后不留连通性订阅") { monitor.subscriberCount == 0 }
    }

    /// 链路已经断了、通知却还没到（快照先变）：这时来的帧不往死链路上送，直接转去等热点。
    func testAFrameArrivingWhileTheLinkIsAlreadyDownIsNotSent() async throws {
        let monitor = LaggingMonitor()
        let clock = VirtualClock()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
            connectivity: monitor
        )
        let (source, sink, log) = (ScriptedSource(), StagedSink(), SessionLog())
        let peer = sink.peer
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, onEvent: { log.record($0) })
        }
        try await waitUntil("开始推流") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        monitor.goDownSilently()
        source.emitVideo()
        let first = sink.sessions[0]
        try await waitUntil("拆掉会话、转去等热点") { first.isTornDown && log.count("waitingForLink") == 1 }
        XCTAssertEqual(first.sentCount, 0, "那一帧没有送进死链路")
        run.cancel()
        await source.stop()
        try await waitUntil("喊停后收尾", timeoutSeconds: 5) { run.isDone }
    }

    /// 一闪而过的掉线（「断」的通知到的时候快照已经是「通」）不拆会话。
    func testALinkBlipThatIsAlreadyOverDoesNotTearTheSessionDown() async throws {
        let monitor = LaggingMonitor()
        let clock = VirtualClock()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
            connectivity: monitor
        )
        let (source, sink, log) = (ScriptedSource(), StagedSink(), SessionLog())
        let peer = sink.peer
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, onEvent: { log.record($0) })
        }
        try await waitUntil("开始推流") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        let first = sink.sessions[0]
        try await waitUntil("盯着链路的订阅已经就位") { monitor.subscriberCount == 1 }

        monitor.announceWithoutChangingTheSnapshot(.down)
        try await Task.sleep(nanoseconds: 50_000_000)
        source.emitVideo()
        try await waitUntil("会话还在、照常收帧") { first.sentCount == 1 }
        XCTAssertFalse(first.isTornDown)
        XCTAssertEqual(log.count("waitingForLink"), 0)
        run.cancel()
        await source.stop()
        try await waitUntil("喊停后收尾", timeoutSeconds: 5) { run.isDone }
    }

    /// 控制器给接收端套了一层包装（帧率上限）：会话「我断了」的报告要穿得过去。
    func testTheControllerNoticesAClosedSessionThroughItsSinkDecorator() async throws {
        let sink = StagedSink()
        let source = ScriptedSource()
        let clock = VirtualClock()
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock))
        let controller = CastController(
            CastEnvironment(
                runtime: runtime, sinks: [sink], sources: [SourceOption(id: source.id) { source }],
                store: InMemoryKeyValueStore(),
                reconnect: ReconnectPolicy(maxReconnects: 5, backoff: .seconds(30), maxBackoff: .seconds(30)))
        )
        try await controller.cast(toHost: "car", port: 1, via: sink.id)
        try await waitUntil("开始推流") { source.startCount == 1 && sink.sessions.count == 1 }
        try await waitUntil("界面显示正在投屏") {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }
        sink.sessions[0].reportClosed()
        try await waitUntil("旧会话拆掉、界面显示正在重连") {
            guard sink.sessions[0].isTornDown else { return false }
            if case .reconnecting(attempt: 1, _)? = await controller.snapshot.session?.phase { return true }
            return false
        }
        await controller.stopCasting()
    }
}
