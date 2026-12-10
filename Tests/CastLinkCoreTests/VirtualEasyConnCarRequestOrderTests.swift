import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 虚拟车机在 C2P 上同时发两个请求时，账上的先后和线上的先后是同一个。
///
/// C2P 是一问一答：手机按收到的先后回，车机按自己记的先后销账。车机「记账」和「写到线上」要是两步、中间能
/// 插进别的请求，同一时刻发的两个请求就可以账上是甲、乙而线上是乙、甲——头一个回包对不上队头，被当成
/// 「不请自来」丢掉，那个请求从此等不到回包，`sendC2P` 不返回。场景用例里 3 秒一次的心跳和「已到后台」的
/// 通知碰在同一个虚拟时刻就是这样，整条用例挂住、所有线程都闲着（`CarOnAnotherScreenScenarioTests`
/// 的随机往返那一条，挤着单独连跑 2686 遍挂 3 遍；门禁里测试进程活着不动的那一种）。
///
/// 这里把那一下摆成必现的：把头一个请求的写按住，看后一个请求能不能抢到它前面。治它的是车机里的
/// `C2PLedger.post`（记账和上线是同一步，前一条写完才写下一条）；靠数量撞的那一条是
/// `EasyConnBusinessChannelRulesTests.testRequestsTheCarSendsAtTheSameMomentEachGetTheirOwnReply`。
final class VirtualEasyConnCarRequestOrderTests: XCTestCase {
    /// 包在车机那头的假链路外面：车机连出去的第一条业务连接（C2P）上，可以把「下一个写」按住——那次 `send`
    /// 停在这里，直到用例放行。按住期间别的写照常过，过了几个记下来。
    private final class HoldableFabric: TransportFabric, @unchecked Sendable {
        private let base: any TransportFabric
        private let lock = NSLock()
        private var first: Line?

        init(_ base: any TransportFabric) { self.base = base }

        var c2p: Line? { lock.withLock { first } }

        func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
            let transport = try await base.connect(to: endpoint)
            guard endpoint.id.hasSuffix(":10922") else { return transport }
            return lock.withLock { () -> any Transport in
                guard first == nil else { return transport }
                let line = Line(transport)
                first = line
                return line
            }
        }

        func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
            try base.listen(on: endpoint)
        }

        final class Line: Transport, @unchecked Sendable {
            private let base: any Transport
            private let lock = NSLock()
            private var holdNext = false
            private var held: CheckedContinuation<Void, Never>?
            private var passedWhileHolding = 0

            init(_ base: any Transport) { self.base = base }

            var incoming: AsyncStream<Data> { base.incoming }
            var peerAddress: String? { base.peerAddress }

            /// 下一个写按住。
            func holdNextWrite() { lock.withLock { holdNext = true } }
            /// 有一个写正按着。
            var isHolding: Bool { lock.withLock { held != nil } }
            /// 按着一个写的时候，有几个别的写抢到了它前面。
            var overtakes: Int { lock.withLock { passedWhileHolding } }

            func release() {
                let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    defer { held = nil }
                    return held
                }
                waiting?.resume()
            }

            func send(_ data: Data) async throws {
                let hold = lock.withLock { () -> Bool in
                    if !holdNext, held != nil { passedWhileHolding += 1 }
                    defer { holdNext = false }
                    return holdNext
                }
                if hold {
                    await withCheckedContinuation { waiting in lock.withLock { held = waiting } }
                }
                try await base.send(data)
            }

            func close() async {
                release()
                await base.close()
            }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false

        func raise() { lock.withLock { raised = true } }
        var isRaised: Bool { lock.withLock { raised } }
    }

    private struct Rig {
        let car: VirtualEasyConnCar
        let wire = InMemoryFabric()
        let clock = VirtualClock()
        let carSide: HoldableFabric
        let sink = EasyConnReverseSink(audioCushion: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        init() {
            // 视频帧从不供给：车机一直在拉帧，会话一直活着。
            car = VirtualEasyConnCar(pullCount: 1)
            carSide = HoldableFabric(wire)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: carSide))
        }

        func connect() async throws -> EasyConnReverseSession {
            let (sink, peer) = (self.sink, self.peer)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire)
            let session = try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            return try XCTUnwrap(session as? EasyConnReverseSession)
        }
    }

    /// 两个任务各发一个请求（一个心跳、一个车机状态通知），头一个的写被按住：后一个不许抢到它前面；放行之后
    /// 两个都等到自己的回包，手机回的没有一个被当成「不请自来」，账上不欠。
    ///
    /// 改之前：后一个记完账就直接写了（抢到了前面），它的回包对不上队头被丢掉——头一个放行后拿到回包，
    /// 后一个永远等下去。
    func testARequestIssuedWhileAnotherIsBeingWrittenDoesNotOvertakeIt() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let car = rig.car
        let line = try XCTUnwrap(rig.carSide.c2p, "车机的 C2P 是它连出去的第一条业务连接")
        // 握手里车机自己发的请求先都回完，账上是空的再开始。
        try await waitUntil("握手里的请求都回了", timeoutSeconds: 10) { await car.unansweredC2P().isEmpty }

        line.holdNextWrite()
        let heartbeatAnswered = Flag()
        Task {
            await car.sendC2P(0x7000_0000)
            heartbeatAnswered.raise()
        }
        try await waitUntil("头一个请求的写按住了", timeoutSeconds: 10) { line.isHolding }
        let statusAnswered = Flag()
        Task {
            await car.sendCarStatus(EasyConnCarStatus.encode(EasyConnCarStatus.RunStatus.background))
            statusAnswered.raise()
        }
        // 后一个请求要是能抢，这一会儿就抢了（它只隔着几次任务切换）。等不到「抢了」不说明什么都没发生，所以
        // 给它 0.2 秒真时间；之后放行。
        let deadline = Date().addingTimeInterval(0.2)
        while line.overtakes == 0, Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(line.overtakes, 0, "头一个请求还没写完，后一个就写到线上了：线上的先后和账上的反了")
        line.release()

        try await waitUntil("两个请求都等到了回包", timeoutSeconds: 10) {
            heartbeatAnswered.isRaised && statusAnswered.isRaised
        }
        let unsolicited = await car.mirror.unsolicitedC2P
        XCTAssertEqual(unsolicited.map { String($0, radix: 16) }, [], "手机回的包没有被当成不请自来的")
        let unanswered = await car.unansweredC2P()
        XCTAssertEqual(unanswered.map { String($0, radix: 16) }, [], "账上不欠回包")
        await session.teardown()
    }
}
