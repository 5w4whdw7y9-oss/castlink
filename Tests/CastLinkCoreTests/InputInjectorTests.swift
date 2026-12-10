import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkCore

/// 回注队列：编排器往里放，一个任务按序送进内容源。
final class InputInjectorTests: XCTestCase {
    private final class RecordingSource: ProjectionSource, @unchecked Sendable {
        let id = SourceID("recording")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 1, maxHeight: 1, maxFPS: 1, providesAudio: false)
        private let lock = NSLock()
        private var received: [String] = []
        private var stuck = false
        private var parked: [UnsafeContinuation<Void, Never>] = []

        var events: [String] { lock.withLock { received } }
        var parkedCount: Int { lock.withLock { parked.count } }

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            AsyncStream { $0.finish() }
        }

        func inject(_ event: InputEvent) async {
            if lock.withLock({ stuck }) {
                await withUnsafeContinuation { (continuation: UnsafeContinuation<Void, Never>) in
                    lock.withLock { parked.append(continuation) }
                }
            }
            let text: String
            switch event {
            case .touch(let touch): text = "touch:\(touch.pointerID)"
            case .keyframeRequest: text = "keyframe"
            default: text = "other"
            }
            lock.withLock { received.append(text) }
        }

        func stop() async {}

        /// 之后的回注都卡住，直到 `release()`。
        func jam() { lock.withLock { stuck = true } }

        func release() {
            let waiting = lock.withLock { () -> [UnsafeContinuation<Void, Never>] in
                stuck = false
                defer { parked.removeAll() }
                return parked
            }
            waiting.forEach { $0.resume() }
        }
    }

    private func touch(_ slot: Int) -> InputEvent {
        .touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5), pointerID: slot))
    }

    func testEventsReachTheSourceInTheOrderTheyWereQueued() async throws {
        let source = RecordingSource()
        let injector = InputInjector(source)
        for slot in 0..<50 { injector.send(touch(slot)) }
        injector.send(.keyframeRequest)
        injector.finish()
        try await waitUntil("全部送到") { source.events.count == 51 }
        XCTAssertEqual(source.events, (0..<50).map { "touch:\($0)" } + ["keyframe"])
    }

    /// 内容源的回注接口卡住：往队列里放照样立刻返回；它一松开，积着的按原来的先后送完。
    func testQueuingNeverWaitsForAStuckSource() async throws {
        let source = RecordingSource()
        let injector = InputInjector(source)
        source.jam()
        let begun = Date()
        for slot in 0..<200 { injector.send(touch(slot)) }
        injector.send(.keyframeRequest)
        injector.finish()
        XCTAssertLessThan(Date().timeIntervalSince(begun), 1, "放进队列不等内容源")
        try await waitUntil("第一条卡在内容源里") { source.parkedCount == 1 }
        XCTAssertEqual(source.events, [])

        source.release()
        try await waitUntil("松开之后全部送到") { source.events.count == 201 }
        XCTAssertEqual(source.events, (0..<200).map { "touch:\($0)" } + ["keyframe"])
    }

    func testNothingQueuedAfterFinishIsDelivered() async throws {
        let source = RecordingSource()
        let injector = InputInjector(source)
        injector.send(touch(1))
        injector.finish()
        injector.send(touch(2))
        try await waitUntil("收尾之前排进来的送到") { source.events == ["touch:1"] }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(source.events, ["touch:1"])
    }
}
