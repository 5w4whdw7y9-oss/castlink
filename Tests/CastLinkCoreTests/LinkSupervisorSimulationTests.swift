import CastLinkCore
import CastLinkPorts
import Simulation
import XCTest

/// 把 `ConnectivityMonitor` 端口（仿真实现）接到纯 `LinkSupervisor`：脚本化一次热点通断，
/// 确定性验证「掉线即拆除、恢复即重连且重置额度」这条链路，不触碰 SessionCoordinator。
final class LinkSupervisorSimulationTests: XCTestCase {
    func testScriptedFlapDrivesReconnect() async {
        let monitor = VirtualConnectivityMonitor(initial: .up)
        var supervisor = LinkSupervisor()
        var actions: [LinkSupervisor.Action] = []

        actions += supervisor.handle(.start)
        actions += supervisor.handle(.connected)
        XCTAssertEqual(supervisor.state, .streaming)

        // 先订阅、再脚本化推送、最后消费：订阅之后的变化都攒在这条订阅里，顺序确定、无时序竞态。
        // 订阅一开始先给一条当前状态（通），正在推流的状态机对它不作反应。
        let events = monitor.events
        monitor.set(.down)
        monitor.set(.up)
        monitor.finish()

        for await connectivity in events {
            switch connectivity {
            case .down: actions += supervisor.handle(.linkDown)
            case .up: actions += supervisor.handle(.linkUp)
            }
        }

        XCTAssertEqual(supervisor.state, .connecting(attempt: 1), "链路恢复后重连并重置重连额度")
        XCTAssertEqual(actions, [.connect, .teardown, .connect])
        XCTAssertEqual(monitor.current(), .up)
    }

    /// 连通性接进 SessionCoordinator 主流程：热点掉线时主动拆链、等恢复再重连（不计重连额度），
    /// 重连后向源补关键帧。
    func testCoordinatorProactivelyReconnectsOnLinkFlap() async throws {
        let monitor = VirtualConnectivityMonitor(initial: .up)
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(),
            connectivity: monitor)
        let source = ContinuousSource()
        let sink = CountingSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        let coordinator = SessionCoordinator()
        let runTask = Task {
            try await coordinator.run(
                source: source, sink: sink, peer: peer, env: env, maxReconnects: 0)
        }

        // 首连 + 媒体开始流动。
        try await waitUntilAsync { await sink.connectCount() == 1 }
        try await waitUntilAsync { await sink.framesSent() > 0 }

        // 热点掉线 → 协调器应在下一帧拆链；此时不应再有新连接。
        monitor.set(.down)
        try await Task.sleep(nanoseconds: 50_000_000)
        let whileDown = await sink.connectCount()
        XCTAssertEqual(whileDown, 1, "掉线期间不应重连（在等恢复）")

        // 热点恢复 → 立即重连，并向源补关键帧。
        monitor.set(.up)
        try await waitUntilAsync { await sink.connectCount() == 2 }
        try await waitUntilAsync { await source.injected().contains(.keyframeRequest) }
        // maxReconnects=0 却仍重连，证明掉线没走「失败重连」额度那条路。
        let afterUp = await sink.connectCount()
        XCTAssertEqual(afterUp, 2, "恢复后应重连")

        runTask.cancel()
        _ = try? await runTask.value
        monitor.finish()
    }

    private func waitUntilAsync(
        timeoutSeconds: Double = 10, _ condition: @Sendable () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while await !condition() {
            if Date() >= deadline { return XCTFail("等待超时") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

/// 持续产帧的测试源（不自然结束），并记录被注入的事件（断言 keyframeRequest）。
private final class ContinuousSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("test.continuous")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    private let recorder = InputRecorder()

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { continuation in
            let task = Task {
                var i = 0
                while !Task.isCancelled {
                    continuation.yield(
                        .video(
                            VideoFrame(
                                codec: .h264,
                                annexB: SyntheticVideoSource.syntheticAnnexB(frameIndex: i),
                                ptsNanos: 0, keyframe: i % 30 == 0)))
                    i += 1
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func inject(_ event: InputEvent) async { await recorder.record(event) }
    func injected() async -> [InputEvent] { await recorder.events }
    func stop() async {}
}

/// 记录 connect 次数与收帧数、永不失败的测试宿。
private final class CountingSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("test.counting")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, wantsAudio: false,
        sendsInput: false)
    private let state = Counters()

    actor Counters {
        var connects = 0
        var frames = 0
        func connected() -> Int {
            connects += 1
            return connects
        }
        func sent() { frames += 1 }
        func connectSnapshot() -> Int { connects }
        func frameSnapshot() -> Int { frames }
    }

    func connectCount() async -> Int { await state.connectSnapshot() }
    func framesSent() async -> Int { await state.frameSnapshot() }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let sinkID = id
        return AsyncStream { continuation in
            continuation.yield(DiscoveredPeer(id: "counting-1", name: "计数宿", sinkID: sinkID))
            continuation.finish()
        }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        _ = await state.connected()
        return Session(state: state)
    }

    private final class Session: SinkSession, @unchecked Sendable {
        let negotiated = NegotiatedFormat(
            width: 1920, height: 1080, fps: 60, videoCodec: .h264, hasAudio: false)
        let inputEvents: AsyncStream<InputEvent>
        private let continuation: AsyncStream<InputEvent>.Continuation
        private let state: Counters

        init(state: Counters) {
            self.state = state
            var cont: AsyncStream<InputEvent>.Continuation!
            self.inputEvents = AsyncStream { cont = $0 }
            self.continuation = cont
        }

        func send(_ frame: MediaFrame) async throws {
            if case .video = frame { await state.sent() }
        }
        func teardown() async { continuation.finish() }
    }
}
