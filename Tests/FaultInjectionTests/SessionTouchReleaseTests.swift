import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 一条由用例摆布的会话：可以替车机发输入事件，可以让下一次发帧报错。
final class PuppetSession: SinkSession, @unchecked Sendable {
    let negotiated = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
    let inputEvents: AsyncStream<InputEvent>
    private let input: AsyncStream<InputEvent>.Continuation
    private let lock = NSLock()
    private var failure: (any Error)?
    private var sent = 0
    private var teardowns = 0

    init() {
        var made: AsyncStream<InputEvent>.Continuation!
        inputEvents = AsyncStream { made = $0 }
        input = made
    }

    var sentCount: Int { lock.withLock { sent } }
    var isTornDown: Bool { lock.withLock { teardowns > 0 } }

    func touch(_ phase: TouchEvent.Phase, slot: Int, x: Double, y: Double) {
        input.yield(.touch(TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: y), pointerID: slot)))
    }

    /// 替车机发一个不是触摸的输入事件。
    func say(_ event: InputEvent) {
        input.yield(event)
    }

    func breakOnNextSend() { lock.withLock { failure = TransportError.closed } }

    func send(_ frame: MediaFrame) async throws {
        let failure = lock.withLock { () -> (any Error)? in
            defer { self.failure = nil }
            if self.failure == nil { sent += 1 }
            return self.failure
        }
        if let failure { throw failure }
    }

    func teardown() async {
        lock.withLock { teardowns += 1 }
        input.finish()
    }
}

final class PuppetSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("puppet")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 30, wantsAudio: false, sendsInput: true)
    private let lock = NSLock()
    private var made: [PuppetSession] = []
    private var gate: OneShotSignal?
    private var waiting = 0

    var sessions: [PuppetSession] { lock.withLock { made } }
    /// 正停在 `connect` 里等放行的有几个。
    var connectsWaiting: Int { lock.withLock { waiting } }

    /// 从这一下起 `connect` 先停着，直到 `releaseConnects()`（所在任务被取消也放行）。
    func holdConnects() { lock.withLock { gate = OneShotSignal() } }

    func releaseConnects() {
        lock.withLock { () -> OneShotSignal? in
            defer { gate = nil }
            return gate
        }?.fire()
    }
    var peer: DiscoveredPeer { DiscoveredPeer(id: "puppet", name: "puppet", sinkID: id) }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let peer = self.peer
        return AsyncStream { continuation in
            continuation.yield(peer)
            continuation.finish()
        }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        if let gate = lock.withLock({ gate }) {
            lock.withLock { waiting += 1 }
            _ = await gate.wait()
            lock.withLock { waiting -= 1 }
            try Task.checkCancellation()
        }
        let session = PuppetSession()
        lock.withLock { made.append(session) }
        return session
    }
}

/// 会话结束时，车机那头再也发不来「抬起」——编排器要替还按着的手指补一个「取消」。
final class SessionTouchReleaseTests: XCTestCase {
    private struct Rig {
        let world = FaultWorld()
        let source = ScriptedSource()
        let sink = PuppetSink()
        let log = SessionLog()
        let run: Outcome<Void>

        init() {
            let (source, sink, log, env) = (self.source, self.sink, self.log, world.env)
            let peer = sink.peer
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 3,
                    backoff: .milliseconds(2),
                    onEvent: { log.record($0) })
            }
        }

        func streaming(_ sessions: Int = 1) async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("第 \(sessions) 条会话开始推流") {
                log.count("streaming") >= sessions && sink.sessions.count >= sessions
            }
        }

        /// 让第 `index` 条会话在下一帧上断掉，等编排器把它拆了。
        func breakSession(_ index: Int) async throws {
            let session = sink.sessions[index]
            session.breakOnNextSend()
            source.emitVideo()
            try await waitUntil("会话 \(index) 被拆掉") { session.isTornDown }
        }
    }

    func testHeldFingersAreCancelledAtTheirLastPositionWhenTheSessionBreaks() async throws {
        let rig = Rig()
        try await rig.streaming()
        let session = rig.sink.sessions[0]
        session.touch(.began, slot: 0, x: 0.25, y: 0.50)
        session.touch(.began, slot: 1, x: 0.75, y: 0.50)
        session.touch(.moved, slot: 0, x: 0.30, y: 0.60)
        session.touch(.ended, slot: 1, x: 0.75, y: 0.50)
        let source = rig.source
        try await waitUntil("四条触控都回注了") { source.touchTrace.count == 4 }

        try await rig.breakSession(0)
        try await waitUntil("补上取消") { source.touchTrace.count == 5 }
        XCTAssertEqual(
            source.touchTrace,
            [
                "began:0@0.25,0.50", "began:1@0.75,0.50", "moved:0@0.30,0.60", "ended:1@0.75,0.50",
                "cancelled:0@0.30,0.60",
            ], "只放开还按着的那一根，位置是它最后所在的地方")
        try await rig.streaming(2)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(source.touchTrace.count, 5, "只补一次")
        rig.run.cancel()
        await source.stop()
    }

    func testNothingIsInjectedWhenNoFingerIsDown() async throws {
        let rig = Rig()
        try await rig.streaming()
        let session = rig.sink.sessions[0]
        session.touch(.began, slot: 0, x: 0.1, y: 0.1)
        session.touch(.ended, slot: 0, x: 0.1, y: 0.1)
        session.touch(.began, slot: 3, x: 0.2, y: 0.2)
        session.touch(.cancelled, slot: 3, x: 0.2, y: 0.2)
        let source = rig.source
        try await waitUntil("四条触控都回注了") { source.touchPhases.count == 4 }
        try await rig.breakSession(0)
        try await rig.streaming(2)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(source.touchPhases, ["began:0", "ended:0", "began:3", "cancelled:3"])
        rig.run.cancel()
        await source.stop()
    }

    func testHeldFingersAreCancelledWhenTheUserStops() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.sink.sessions[0].touch(.began, slot: 1, x: 0.5, y: 0.5)
        let source = rig.source
        try await waitUntil("按下回注了") { source.heldSlots == [1] }
        rig.run.cancel()
        await source.stop()
        let run = rig.run
        try await waitUntil("编排器收尾") { run.isDone }
        // 「取消」排在回注队列里、由回注任务送进源；编排器收尾不等它，所以这里等一下。
        try await waitUntil("补上取消") { source.touchTrace.count == 2 }
        XCTAssertEqual(source.touchTrace, ["began:1@0.50,0.50", "cancelled:1@0.50,0.50"])
    }

    func testHeldFingersAreCancelledWhenTheSourceEnds() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.sink.sessions[0].touch(.began, slot: 0, x: 0.5, y: 0.5)
        let source = rig.source
        try await waitUntil("按下回注了") { source.heldSlots == [0] }
        source.finishStream()
        let run = rig.run
        try await waitUntil("编排器收尾") { run.isDone }
        XCTAssertNil(run.error)
        try await waitUntil("补上取消") { source.touchPhases.count == 2 }
        XCTAssertEqual(source.touchPhases, ["began:0", "cancelled:0"])
    }

    /// 回注很慢时（真源要过一条加密通道），会话断开的那一刻可能正有一条「按下」回注到一半：
    /// 「取消」必须排在它后面，否则先取消、后按下，手指反而卡住。
    func testCancelComesAfterAnInjectionThatWasStillInFlight() async throws {
        let rig = Rig()
        try await rig.streaming()
        let source = rig.source
        source.slowInjection(nanos: 60_000_000)
        rig.sink.sessions[0].touch(.began, slot: 0, x: 0.4, y: 0.4)
        try await Task.sleep(nanoseconds: 10_000_000)  // 「按下」正在回注的路上
        try await rig.breakSession(0)
        try await waitUntil("按下与取消都到了") { source.touchPhases.count == 2 }
        XCTAssertEqual(source.touchPhases, ["began:0", "cancelled:0"])
        XCTAssertEqual(source.heldSlots, [])
        rig.run.cancel()
        await source.stop()
    }

    /// 上一条会话的手指状态不带到下一条：新会话里重新按下、抬起，一切照常。
    func testTheNextSessionStartsWithNoFingersDown() async throws {
        let rig = Rig()
        try await rig.streaming()
        rig.sink.sessions[0].touch(.began, slot: 0, x: 0.1, y: 0.1)
        let source = rig.source
        try await waitUntil("按下回注了") { source.heldSlots == [0] }
        try await rig.breakSession(0)
        try await rig.streaming(2)
        let second = rig.sink.sessions[1]
        second.touch(.began, slot: 0, x: 0.2, y: 0.2)
        second.touch(.ended, slot: 0, x: 0.2, y: 0.2)
        try await waitUntil("新会话的触控回注了") { source.touchPhases.count == 4 }
        try await rig.breakSession(1)
        try await rig.streaming(3)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(source.touchPhases, ["began:0", "cancelled:0", "began:0", "ended:0"])
        rig.run.cancel()
        await source.stop()
    }
}
