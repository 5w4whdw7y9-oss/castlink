import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import EasyConnSink

/// 发送会「停在手里」的传输：记下各帧开始发送的先后，以及同一时刻有几个 `send` 在途。
private final class HeldTransport: Transport, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var holding = true
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var started: [Data] = []
    private var inFlight = 0
    private var peak = 0

    init() {
        var continuation: AsyncStream<Data>.Continuation!
        self.incoming = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    /// 已经开始发送的数据，按开始的先后。
    var startedSends: [Data] { lock.withLock { started } }
    /// 同一时刻在途的 `send` 个数的最大值。
    var peakConcurrentSends: Int { lock.withLock { peak } }
    var inFlightSends: Int { lock.withLock { inFlight } }

    /// 放行所有停在手里的发送；此后的发送立即完成。
    func release() {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding = false
            let list = waiters
            waiters = []
            return list
        }
        parked.forEach { $0.resume() }
    }

    func send(_ data: Data) async throws {
        lock.withLock {
            started.append(data)
            inFlight += 1
            peak = max(peak, inFlight)
        }
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if !holding { return true }
                waiters.append(waiter)
                return false
            }
            if resumeNow { waiter.resume() }
        }
        lock.withLock { inFlight -= 1 }
    }

    func close() async {
        continuation.finish()
        release()
    }
}

/// 一帧测试负载：最后一个字节是帧序号。
private func testFrame(_ index: Int) -> Data { Data([0xF0, UInt8(index)]) }

/// 亿连拉帧通道的发送顺序与信用记账。
///
/// 起因：`testEasyConnReverseSoak` 在 12 核满载下 100 轮有 29 轮失败——300 帧都到了，但相邻几帧次序
/// 颠倒（如 138→139→140→138）。差分帧乱序就是花屏。根因是 actor 重入：`MediaChannel.drain()` 在
/// `await transport.send` 处挂起时，另一个调用（又来一帧 / 车机又给了信用）进来再跑一遍 `drain()`，
/// 取出下一帧也去发——两帧同时在途，谁先到不由我们决定；信用又是发完才扣，挂起期间进来的调用看到的
/// 还是没扣过的值，领先的帧数也守不住 `prefetch`。
final class MediaChannelOrderingTests: XCTestCase {
    /// 各次发送里装的是第几帧（帧体最后一个字节）。
    private func order(_ transport: HeldTransport) -> [Int] {
        transport.startedSends.compactMap { $0.last.map(Int.init) }
    }

    func testNextFrameIsNotSentWhileThePreviousOneIsStillBeingSent() async throws {
        let channel = MediaChannel(maxDepth: 64, prefetch: 1)
        let transport = HeldTransport()
        defer { transport.release() }
        await channel.attach(transport, keyframeSink: {})

        // 第 0 帧：允许领先车机一帧，立刻开始发，并停在传输手里。
        let first = Task { await channel.enqueue(testFrame(0), keyframe: true) }
        try await waitUntil("第 0 帧开始发送") { transport.startedSends.count == 1 }

        // 它还没发完，源又产出 5 帧，车机又给了 5 个信用。
        let more = Task {
            for index in 1...5 { await channel.enqueue(testFrame(index), keyframe: false) }
            for _ in 0..<5 { await channel.grantCredit() }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(transport.peakConcurrentSends, 1, "上一帧没发完就去发下一帧：两帧同时在途，到达次序无法保证")
        XCTAssertEqual(order(transport), [0])

        transport.release()
        await first.value
        await more.value
        try await waitUntil("6 帧全部发完") { transport.startedSends.count == 6 && transport.inFlightSends == 0 }
        XCTAssertEqual(order(transport), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(transport.peakConcurrentSends, 1)
    }

    func testNeverRunsMoreThanPrefetchFramesAheadOfTheCar() async throws {
        let channel = MediaChannel(maxDepth: 64, prefetch: 1)
        let transport = HeldTransport()
        defer { transport.release() }
        await channel.attach(transport, keyframeSink: {})

        let first = Task { await channel.enqueue(testFrame(0), keyframe: true) }
        try await waitUntil("第 0 帧开始发送") { transport.startedSends.count == 1 }
        let more = Task {
            for index in 1...4 { await channel.enqueue(testFrame(index), keyframe: false) }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(order(transport), [0], "车机一个 0x72 都还没发：最多只能领先 prefetch（1）帧")

        transport.release()
        await first.value
        await more.value
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(order(transport), [0], "发完也一样：没有新的信用就不再发")

        await channel.grantCredit()
        await channel.grantCredit()
        try await waitUntil("两个信用换两帧") { transport.startedSends.count == 3 }
        XCTAssertEqual(order(transport), [0, 1, 2])
        let credit = await channel.creditSnapshot
        XCTAssertEqual(credit, -1, "信用 = 已收 0x72 数 − 已发帧数")
    }
}
