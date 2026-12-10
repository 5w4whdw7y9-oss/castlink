import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CarLifeSink

/// CarLife 单通道串行发送器：同一通道任一时刻只有一个 `send` 在途、严格按入队顺序上线、
/// 写失败立即上报（不再像旧实现 `try?` 那样静默吞掉）。起因见 `CarLifeChannelWriter` 的说明
/// （与亿连那一头同类：两个并发写同一通道会让增量帧乱序 → 车机花屏）。
final class CarLifeChannelWriterTests: XCTestCase {
    /// 发送会「停在手里」的传输：记录每次发送的开始顺序与同时在途的 send 数。
    private final class HeldTransport: Transport, @unchecked Sendable {
        let incoming: AsyncStream<Data>
        private let lock = NSLock()
        private var holding: Bool
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var started: [Data] = []
        private var inFlight = 0
        private var peak = 0
        private let failing: Bool

        init(holding: Bool = false, failing: Bool = false) {
            self.holding = holding
            self.failing = failing
            self.incoming = AsyncStream { _ in }
        }

        var startedSends: [Data] { lock.withLock { started } }
        var peakConcurrentSends: Int { lock.withLock { peak } }

        func release() {
            let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                holding = false
                defer { waiters = [] }
                return waiters
            }
            parked.forEach { $0.resume() }
        }

        func send(_ data: Data) async throws {
            if failing { throw TransportError.closed }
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

        func close() async { release() }
    }

    private final class FailureFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var onFailure: @Sendable () -> Void { { self.lock.withLock { self.n += 1 } } }
        var count: Int { lock.withLock { n } }
    }

    private func frame(_ index: Int) -> Data { Data([0xC0, UInt8(index)]) }

    /// 前一条没发完时，后入队的不得并发发出；放行后严格按入队顺序上线。
    func testSerializesAndPreservesOrder() async throws {
        let transport = HeldTransport(holding: true)
        let flag = FailureFlag()
        let writer = CarLifeChannelWriter(transport: transport, onFailure: flag.onFailure)

        // 第 0 条开始发并停在传输手里。
        let head = frame(0)
        let first = Task { await writer.enqueue(head) }
        let parked = await eventually { transport.startedSends.count == 1 }
        XCTAssertTrue(parked, "第 0 条应开始发送并卡住")

        // 它还没发完，另外 5 条在一个并发任务里依次入队（与停住的第 0 条并发，但彼此按序）。
        let followers = (1...5).map { frame($0) }
        let rest = Task {
            for data in followers { await writer.enqueue(data) }
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(transport.peakConcurrentSends, 1, "同一通道不得有两个 send 同时在途")
        XCTAssertEqual(transport.startedSends.map { Int($0.last!) }, [0])

        transport.release()
        await first.value
        await rest.value
        let done = await eventually { transport.startedSends.count == 6 }
        XCTAssertTrue(done)
        XCTAssertEqual(
            transport.startedSends.map { Int($0.last!) }, [0, 1, 2, 3, 4, 5], "严格按入队顺序")
        XCTAssertEqual(transport.peakConcurrentSends, 1)
        XCTAssertEqual(flag.count, 0, "正常路径不应上报失败")
    }

    /// 写失败立即上报，且此后不再尝试（不把帧默默丢给死链路）。
    func testWriteFailureReportsAndStops() async throws {
        let transport = HeldTransport(failing: true)
        let flag = FailureFlag()
        let writer = CarLifeChannelWriter(transport: transport, onFailure: flag.onFailure)

        await writer.enqueue(frame(0))
        XCTAssertEqual(flag.count, 1, "写失败应上报一次")
        await writer.enqueue(frame(1))
        XCTAssertEqual(flag.count, 1, "broken 之后不再尝试、不再上报")
        XCTAssertEqual(transport.startedSends.count, 0, "失败的传输没有任何 send 真正上线")
    }

    private func eventually(
        timeoutSeconds: Double = 5, _ condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }
}
