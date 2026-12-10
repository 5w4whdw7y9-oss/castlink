import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 真时钟：让内存网络的时延损伤按真实时间流逝（VirtualClock 不自动推进，无法驱动时延）。
private final class RealTimeClock: TimeSource, @unchecked Sendable {
    func now() -> Instant { Instant(nanos: Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)) }
    func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
        let task = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, after.nanos)))
            if !Task.isCancelled { work() }
        }
        return Handle(task: task)
    }
    private struct Handle: CancelToken {
        let task: Task<Void, Never>
        func cancel() { task.cancel() }
    }
}

/// 拉帧预取的延迟证明：实测接收端可正常消费在 0x72 之前预先写入 socket 的下一帧。
/// 所以手机可以在 0x72 到达前就把下一帧塞进 socket，省掉 0x72 往返那半个 RTT。用内存网络给「车机→手机」方向（0x72 所在的腿）注入
/// 时延，对比 prefetch=1 与 prefetch=0 时一帧什么时候被车机收到。
///
/// 两条断言都拿「车机发出第一个 0x72 的时刻」做基准，不依赖机器忙不忙：
/// - 无预取时，帧不可能早于「0x72 发出 + 那条腿的时延」到车机——这是下界，机器再忙也只会更晚；
/// - 有预取时，帧在那个时刻**之前**就到了。这一条要求从发出 0x72 到帧送达总共不超过那条腿的时延，
///   所以时延给得很宽（0.6 秒），满载的机器上也够。
/// （早先的写法是量「入队到送达」并要求无预取时大于 90ms：入队之前那 10ms 的等待在满载的机器上会拖到
/// 三四十毫秒，量出来的数就少了这么多，限核全量里出过一次 84ms。）
final class PullPrefetchLatencyTests: XCTestCase {

    /// 某件事第一次发生的时刻。
    private final class Deadline: @unchecked Sendable {
        private let lock = NSLock()
        private var at: Date?
        func fire() { lock.withLock { if at == nil { at = Date() } } }
        var time: Date? { lock.withLock { at } }
    }

    /// 脚本车机：握手+协商后在媒体通道持续拉帧（0x72），收到首个真帧记录时刻。
    /// 车机的 0x72（出站）经内存损伤被延迟 `rttLegNanos`，模拟拉帧请求那条腿的 RTT。
    private final class PullCar: @unchecked Sendable {
        let firstFrameAt = Deadline()
        /// 第一个 0x72 交给传输的时刻（之后它还要在路上走 `rttLegNanos`）。
        let firstPullAt = Deadline()
        private let fabric: InMemoryFabric
        private let rttLegNanos: UInt64

        init(fabric: InMemoryFabric, rttLegNanos: UInt64) {
            self.fabric = fabric
            self.rttLegNanos = rttLegNanos
        }

        func start() {
            guard let listener = try? fabric.listen(on: TransportEndpoint("car:10930")) else { return }
            Task {
                for await invite in listener.connections {
                    await self.run(invite)
                    break
                }
            }
        }

        private func config() -> Data {
            let c = EasyConnCapture.encode(
                EasyConnCapture.Config(width: 2016, height: 756))
            return c
        }

        private func run(_ invite: any Transport) async {
            // 给「手机:10710」连接（车机→手机的 0x72 腿）注入时延。
            fabric.setImpairment(
                NetworkImpairment(latency: TimeSpan(nanos: Int64(rttLegNanos))),
                for: TransportEndpoint("phone:10710"))
            guard let ch = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else { return }
            try? await ch.ctrl.send(EasyConnFraming.control(0x10, config()))
            let mediaReader = ChannelReader(ch.media)
            for _ in 0..<10000 {
                firstPullAt.fire()
                try? await ch.media.send(EasyConnFraming.control(0x72))
                guard let packet = await mediaReader.readPulledFrame() else { return }
                if packet.isEmpty { continue }
                firstFrameAt.fire()
                return
            }
        }
    }

    /// 投一帧，返回它在车机发出第一个 0x72 之后多久送达。
    private func measureDelivery(prefetch: Int, rttLegNanos: UInt64) async throws -> TimeInterval {
        // 内存网络用真时钟驱动时延损伤；会话本身用虚拟钟（二者独立）。
        let fabric = InMemoryFabric(clock: RealTimeClock())
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = PullCar(fabric: fabric, rttLegNanos: rttLegNanos)
        car.start()
        let sink = EasyConnReverseSink(prefetch: prefetch, pullHoldNanos: 0)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        // 协商完成。等车机的第一个 0x72 打出去（它因时延还到不了手机）再出帧。
        try await waitUntil("车机发出第一个 0x72", timeoutSeconds: 10) { car.firstPullAt.time != nil }
        try await session.send(
            .video(
                VideoFrame(
                    codec: .h264, annexB: Data([0, 0, 0, 1, 0x65, 0x01]), ptsNanos: 0,
                    keyframe: true)))
        try await waitUntil("车机收到首帧", timeoutSeconds: 10) { car.firstFrameAt.time != nil }
        let pulled = try XCTUnwrap(car.firstPullAt.time)
        let arrived = try XCTUnwrap(car.firstFrameAt.time)
        await session.teardown()
        return arrived.timeIntervalSince(pulled)
    }

    /// prefetch=1：帧入队即推进车机 socket，不等被延迟的 0x72 到达 → 省掉那条腿的 RTT。
    /// prefetch=0：帧要等 0x72 到手机才发 → 多等一个被延迟的腿。
    func testPrefetchCutsPullRoundTripLatency() async throws {
        let rttLeg: UInt64 = 600_000_000
        let leg = Double(rttLeg) / 1e9
        let withPrefetch = try await measureDelivery(prefetch: 1, rttLegNanos: rttLeg)
        let withoutPrefetch = try await measureDelivery(prefetch: 0, rttLegNanos: rttLeg)

        XCTAssertLessThan(
            withPrefetch, leg - 0.1,
            "预取：0x72 还在路上（要走 \(leg)s）帧就到了车机，实测发出 0x72 后 \(withPrefetch)s")
        // 留 5ms 给两个时刻各自取整。
        XCTAssertGreaterThan(
            withoutPrefetch, leg - 0.005,
            "无预取：帧要等 0x72 走完 \(leg)s 到手机才发，实测发出 0x72 后 \(withoutPrefetch)s")
    }
}
