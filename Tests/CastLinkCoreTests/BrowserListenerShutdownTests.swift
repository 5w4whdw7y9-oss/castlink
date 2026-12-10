import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import WebSocketCodec
import XCTest

@testable import Simulation

/// 可以让发送「卡住」的传输：模拟对端不收数据（TCP 窗口塞满）。卡住的 `send` 在连接被关闭时失败返回。
private final class StallableTransport: Transport, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var stalled = false
    private var closed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var sentStorage: [Data] = []

    init() {
        var continuation: AsyncStream<Data>.Continuation!
        self.incoming = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    var sent: [Data] { lock.withLock { sentStorage } }
    var isClosed: Bool { lock.withLock { closed } }

    /// 对端发来的字节。
    func receive(_ data: Data) { continuation.yield(data) }
    func stall() { lock.withLock { stalled = true } }

    func send(_ data: Data) async throws {
        while true {
            let step = lock.withLock { () -> Int in
                if closed { return 2 }
                if stalled { return 1 }
                sentStorage.append(data)
                return 0
            }
            if step == 0 { return }
            if step == 2 { throw TransportError.closed }
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if closed || !stalled { return true }
                    waiters.append(waiter)
                    return false
                }
                if resumeNow { waiter.resume() }
            }
        }
    }

    func close() async {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            closed = true
            let list = waiters
            waiters = []
            return list
        }
        continuation.finish()
        parked.forEach { $0.resume() }
    }
}

private final class ManualTransportListener: TransportListener, @unchecked Sendable {
    let connections: AsyncStream<any Transport>
    let port: UInt16 = 8080
    private let continuation: AsyncStream<any Transport>.Continuation
    private let lock = NSLock()
    private var lossValue: TransportListenerLoss?

    init() {
        var continuation: AsyncStream<any Transport>.Continuation!
        self.connections = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    var lost: TransportListenerLoss? { lock.withLock { lossValue } }

    func accept(_ transport: any Transport) { continuation.yield(transport) }
    func close() async { continuation.finish() }

    /// 模拟底层监听口意外失效（如系统回收或等网宽限到期）：先记下原因再结束连接流。
    func lose(_ reason: TransportListenerLoss) {
        lock.withLock { lossValue = reason }
        continuation.finish()
    }
}

private final class SessionEventCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func record(_ event: SessionEvent) {
        let key: String
        switch event {
        case .streaming: key = "streaming"
        case .interrupted: key = "interrupted"
        default: return
        }
        lock.withLock { counts[key, default: 0] += 1 }
    }

    func count(_ key: String) -> Int { lock.withLock { counts[key] ?? 0 } }
}

/// 启动后不出任何帧的静态源：专门验证画面完全静止、没有 `send` 调用时，监听口失效也能立刻唤醒编排器。
private final class IdleVideoSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("idle-video")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    private let lock = NSLock()
    private var continuation: AsyncStream<MediaFrame>.Continuation?

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { continuation in
            self.lock.withLock { self.continuation = continuation }
        }
    }

    func stop() async {
        let current = lock.withLock { () -> AsyncStream<MediaFrame>.Continuation? in
            let current = continuation
            continuation = nil
            return current
        }
        current?.finish()
    }

    func inject(_ event: InputEvent) async {}
}

private final class ScriptedListenerFabric: TransportFabric, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Result<any TransportListener, TransportError>]

    init(_ outcomes: [Result<any TransportListener, TransportError>]) {
        self.queue = outcomes
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        throw TransportError.refused
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        let next = lock.withLock { () -> Result<any TransportListener, TransportError> in
            guard !queue.isEmpty else { return .failure(.addressInUse) }
            return queue.removeFirst()
        }
        return try next.get()
    }
}

private final class DoneFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func set() { lock.withLock { done = true } }
    var isSet: Bool { lock.withLock { done } }
}

/// 关闭帧的发送要有时限。对端不收数据时关闭帧发不出去，关监听口不能跟着无限期地等。
final class BrowserListenerShutdownTests: XCTestCase {
    func testShutdownDoesNotWaitForAViewerThatStoppedReading() async throws {
        let clock = VirtualClock()
        let transports = ManualTransportListener()
        let listener = BrowserHTTPListener(listener: transports, clock: clock)

        let stuck = StallableTransport()
        transports.accept(stuck)
        stuck.receive(
            WebSocketHandshake.upgradeRequest(
                host: "127.0.0.1:8080", path: "/stream", key: "dGhlIHNhbXBsZSBub25jZQ=="))
        try await waitUntil("WebSocket 握手完成") { stuck.sent.count == 1 }
        XCTAssertTrue(String(decoding: stuck.sent[0], as: UTF8.self).hasPrefix("HTTP/1.1 101"))

        // 这位观众从此不收数据。
        stuck.stall()
        let timersBefore = clock.pendingCount
        let closed = DoneFlag()
        Task {
            await listener.close()
            closed.set()
        }
        // 关闭帧发不出去；限时挂上之后、到点之前，关闭还在等。
        try await waitUntil("关闭帧的发送挂上了限时") { clock.pendingCount > timersBefore }
        XCTAssertFalse(closed.isSet)
        XCTAssertFalse(stuck.isClosed)

        clock.advance(by: .milliseconds(1100))
        try await waitUntil("到时限后放弃关闭帧、直接断开，监听口关闭完成") { closed.isSet }
        XCTAssertTrue(stuck.isClosed)
        XCTAssertEqual(stuck.sent.count, 1, "关闭帧没有发出去")
    }

    /// 底层监听口意外失效（`listener.lost != nil`）：浏览器监听口应结束观众流并透传失效原因，
    /// 会话的 `closed()` 立即返回且 `send(_:)` 抛 `TransportError.closed`；而普通流结束（`lost == nil`）不触发。
    func testUnderlyingListenerLossEndsViewersAndWakesSessionClosed() async throws {
        let clock = VirtualClock()
        let transports = ManualTransportListener()
        let httpListener = BrowserHTTPListener(listener: transports, clock: clock)
        let sink = BrowserReceiverSink { _ in httpListener }
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(seed: 1), fabric: ScriptedListenerFabric([]))
        let session = try await sink.connect(
            to: DiscoveredPeer(id: "browser-receiver", name: "browser", sinkID: sink.id), env: env)

        let sessionClosed = DoneFlag()
        let watcher = Task {
            await session.closed()
            sessionClosed.set()
        }
        await Task.yield()
        XCTAssertFalse(sessionClosed.isSet)
        XCTAssertNil(httpListener.lost)

        transports.lose(.failed)
        try await waitUntil("底层监听口失效后会话 closed() 立即唤醒") { sessionClosed.isSet }
        XCTAssertEqual(httpListener.lost, .failed)

        let dummyAudio = MediaFrame.audio(
            AudioFrame(
                encoding: .pcm, payload: Data(repeating: 0, count: 16), ptsNanos: 0,
                sampleRate: 48000, channels: 2))
        do {
            try await session.send(dummyAudio)
            XCTFail("监听口失效后 send 应抛出 TransportError.closed")
        } catch let error as TransportError {
            XCTAssertEqual(error, .closed)
        }
        watcher.cancel()
        await session.teardown()

        // 对照：监听流正常结束但 lost == nil（如内存测试台）不应误判会话断开。
        let normalTransports = ManualTransportListener()
        let normalListener = BrowserHTTPListener(listener: normalTransports, clock: clock)
        let normalSink = BrowserReceiverSink { _ in normalListener }
        let normalSession = try await normalSink.connect(
            to: DiscoveredPeer(id: "browser-receiver", name: "browser", sinkID: normalSink.id), env: env)
        let normalClosed = DoneFlag()
        let normalWatcher = Task {
            await normalSession.closed()
            normalClosed.set()
        }
        await normalTransports.close()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(normalClosed.isSet, "非意外失效结束不应触发会话 closed()")
        try await normalSession.send(dummyAudio)
        normalWatcher.cancel()
        await normalSession.teardown()
    }

    /// 编排器场景：车机浏览器投屏中底层监听口意外失效（哪怕画面静止无新帧），编排器应立即退出「正在投屏」
    /// 并尝试重新监听；重监听恢复则继续投，若端口不可用则正常以失败收场，不再假死在「正在投屏」。
    func testCoordinatorLeavesStreamingAndReconnectsWhenBrowserListenerIsLost() async throws {
        let clock = VirtualClock()
        let first = ManualTransportListener()
        let second = ManualTransportListener()
        let fabric = ScriptedListenerFabric([.success(first), .success(second), .failure(.addressInUse)])
        let sink = BrowserReceiverSink.http(port: 8080, bind: "0.0.0.0")
        let source = IdleVideoSource()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(seed: 1), fabric: fabric)
        let peer = DiscoveredPeer(id: "browser-receiver", name: "browser", sinkID: sink.id)
        let log = SessionEventCounter()

        let runTask = Task {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, maxReconnects: 2,
                backoff: .milliseconds(5), onEvent: { log.record($0) })
        }

        try await waitUntil("进入第一次投屏") { log.count("streaming") == 1 }
        // 刻意不发任何帧（模拟静止画面）：监听口意外失效也必须立刻打破投屏并重连。
        first.lose(.gaveUpWaiting)
        try await waitUntil("监听口失效后离开投屏并触发重连") {
            log.count("interrupted") >= 1 && clock.pendingCount > 0
        }
        clock.advance(by: .milliseconds(10))
        try await waitUntil("重新监听第二个端口并恢复投屏") { log.count("streaming") == 2 }

        // 第二个监听口也失效且无法重新绑定：编排器应结束并报错，不再假死。
        second.lose(.failed)
        try await waitUntil("第二次失效后排入重连退避") { clock.pendingCount > 0 }
        clock.advance(by: .milliseconds(20))

        do {
            try await runTask.value
            XCTFail("重新监听失败后编排器应报错收场")
        } catch let error as TransportError {
            XCTAssertEqual(error, .addressInUse)
        }
        await source.stop()
    }
}
