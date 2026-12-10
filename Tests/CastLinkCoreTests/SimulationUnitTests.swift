import BinaryPlist
import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import XCTest

@testable import Simulation

/// 覆盖仿真组件的边界：随机源、虚拟时钟取消/排序、内存 fabric 拒连/关闭。
final class SimulationUnitTests: XCTestCase {

    func testDeterministicRandom() {
        let a = DeterministicRandom(seed: 1)
        let b = DeterministicRandom(seed: 1)
        XCTAssertEqual(a.bytes(16), b.bytes(16), "同种子同序列")
        XCTAssertEqual(a.bytes(8).count, 8)
        let c = DeterministicRandom(seed: 2)
        XCTAssertNotEqual(DeterministicRandom(seed: 1).bytes(16), c.bytes(16), "不同种子不同序列")
        XCTAssertEqual(DeterministicRandom(seed: 0).bytes(4).count, 4, "种子 0 也应可用")
    }

    func testVirtualClockCancel() {
        final class Flag: @unchecked Sendable { var v = false }
        let clock = VirtualClock()
        let flag = Flag()
        let token = clock.schedule(after: .milliseconds(10)) { flag.v = true }
        token.cancel()
        clock.advance(by: .milliseconds(20))
        XCTAssertFalse(flag.v, "取消后不应触发")
        XCTAssertEqual(clock.now().nanos, 20_000_000)
    }

    func testVirtualClockOrder() {
        final class Log: @unchecked Sendable { var order: [Int] = [] }
        let clock = VirtualClock()
        let log = Log()
        _ = clock.schedule(after: .milliseconds(30)) { log.order.append(3) }
        _ = clock.schedule(after: .milliseconds(10)) { log.order.append(1) }
        _ = clock.schedule(after: .milliseconds(20)) { log.order.append(2) }
        clock.advance(by: .milliseconds(100))
        XCTAssertEqual(log.order, [1, 2, 3], "应按到期时间顺序触发")
    }

    func testFabricRefusesUnknownEndpoint() async {
        let fabric = InMemoryFabric()
        do {
            _ = try await fabric.connect(to: TransportEndpoint("nope:1"))
            XCTFail("连接未注册端点应抛错")
        } catch let error as TransportError {
            XCTAssertEqual(error, .refused)
        } catch {
            XCTFail("错误类型应为 TransportError.refused")
        }
    }

    func testFabricListenPortParsingAndClose() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: TransportEndpoint("phone:10922"))
        XCTAssertEqual(listener.port, 10922)
        await listener.close()
        // 关闭后连接应被拒。
        do {
            _ = try await fabric.connect(to: TransportEndpoint("phone:10922"))
            XCTFail("关闭后应拒连")
        } catch let error as TransportError {
            XCTAssertEqual(error, .refused)
        }
    }

    /// 关掉监听口后它的连接流要结束（真监听口如此，传输契约里有这一条）：等下一条连接的得到「没有了」，
    /// 而不是一直等下去。关之前到了、还没被取走的那一条由监听口关掉，不再交出来（真套接字也是这样）。
    func testClosingAListenerEndsItsConnectionStream() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: TransportEndpoint("phone:10922"))
        let early = try await fabric.connect(to: TransportEndpoint("phone:10922"))
        await listener.close()

        let taken = try await withTimeout("关掉监听口后连接流应当结束", seconds: 10) {
            var count = 0
            for await connection in listener.connections {
                count += 1
                await connection.close()
            }
            return count
        }
        XCTAssertEqual(taken, 0, "流结束；关之前到的那一条不再交出来")
        try await withTimeout("关之前到的那一条被监听口关掉了", seconds: 10) { for await _ in early.incoming {} }
    }

    /// 同一端点关了再开：旧监听口再关一次（重复收尾）不能动到新的那个。
    func testClosingAnOldListenerAgainLeavesTheNewOneOnTheSameEndpointAlone() async throws {
        let fabric = InMemoryFabric()
        let old = try fabric.listen(on: TransportEndpoint("phone:10922"))
        await old.close()
        let new = try fabric.listen(on: TransportEndpoint("phone:10922"))
        await old.close()

        let client = try await fabric.connect(to: TransportEndpoint("phone:10922"))
        let accepted = try await withTimeout("新监听口照常收到连接", seconds: 10) {
            var connections = new.connections.makeAsyncIterator()
            return await connections.next() != nil
        }
        XCTAssertTrue(accepted)
        await client.close()
        await new.close()
    }

    func testSyntheticSourceLifecycle() async throws {
        let source = SyntheticVideoSource(frameCount: 2)
        await source.inject(.key(KeyEvent(.home)))  // 无操作，仅覆盖生命周期
        await source.stop()
        let stream = try await source.start(prefer: .hd1080p30, env: makeEnvLocal())
        var count = 0
        for await _ in stream { count += 1 }
        XCTAssertEqual(count, 2)
    }

    func testRecordingSourceClosedVariant() async throws {
        // keepOpen=false → 流自结束（覆盖 finish 分支）；inject 记录事件。
        let source = RecordingSource(frameCount: 2, keepOpen: false)
        await source.inject(.key(KeyEvent(.back)))
        await source.stop()
        let injected = await source.inputRecorder.count()
        XCTAssertEqual(injected, 1)
        let stream = try await source.start(prefer: .hd1080p30, env: makeEnvLocal())
        var count = 0
        for await _ in stream { count += 1 }
        XCTAssertEqual(count, 2, "keepOpen=false 时流应结束")
    }

    func testHeadUnitInjectTouchPhases() async throws {
        let (a, b) = InMemoryTransport.pair()
        let headUnit = VirtualEasyConnHeadUnit()
        // 未 serve 时 injectTouch 应安全早返回（覆盖 guard）。
        await headUnit.injectTouch(x: 1, y: 2, phase: .down)
        headUnit.serve(a)
        await headUnit.injectTouch(x: 10, y: 20, phase: .down)
        await headUnit.injectTouch(x: 11, y: 21, phase: .move)
        await headUnit.injectTouch(x: 12, y: 22, phase: .up)
        await a.close()
        var packets = 0
        var buffer = Data()
        for await chunk in b.incoming {
            buffer.append(chunk)
            while let packet = try? EasyConnFraming.next(&buffer, business: true) {
                if packet.command == EasyConnTouch.command { packets += 1 }
            }
        }
        XCTAssertEqual(packets, 3, "三次触控（down/move/up）各一包")
    }

    private func makeEnvLocal() -> RuntimeEnv {
        RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
    }

    func testNetworkImpairmentFlags() {
        XCTAssertFalse(NetworkImpairment.perfect.isActive)
        XCTAssertTrue(NetworkImpairment(dropEvery: 3).isActive)
        XCTAssertTrue(NetworkImpairment(latency: .milliseconds(1)).isActive)
        XCTAssertTrue(NetworkImpairment(duplicateEvery: 2).isActive)
        XCTAssertTrue(NetworkImpairment(reorderEvery: 2).isActive)
    }

    func testImpairedTransportDuplicates() async throws {
        let (a, b) = InMemoryTransport.pair()
        let impaired = ImpairedTransport(
            a, impairment: NetworkImpairment(duplicateEvery: 2), clock: VirtualClock())
        // 发 4 个：第 2、4 个各重复一次 → 对端收到 6 个。
        for i in 0..<4 { try await impaired.send(Data([UInt8(i)])) }
        await impaired.close()
        var received: [Data] = []
        for await chunk in b.incoming { received.append(chunk) }
        XCTAssertEqual(received, [Data([0]), Data([1]), Data([1]), Data([2]), Data([3]), Data([3])])
    }

    func testImpairedTransportReorders() async throws {
        let (a, b) = InMemoryTransport.pair()
        let impaired = ImpairedTransport(
            a, impairment: NetworkImpairment(reorderEvery: 2), clock: VirtualClock())
        // 计数从 1 起：第 2 个（值 1）暂存，第 3 个（值 2）发完补发它 → [0,2,1,…]；
        // 第 4 个（值 3）暂存，close 时补发 → 末尾 3。
        for i in 0..<4 { try await impaired.send(Data([UInt8(i)])) }
        await impaired.close()
        var received: [Data] = []
        for await chunk in b.incoming { received.append(chunk) }
        XCTAssertEqual(received, [Data([0]), Data([2]), Data([1]), Data([3])])
    }

    func testImpairedTransportDropTakesPriorityOverDuplicate() async throws {
        let (a, b) = InMemoryTransport.pair()
        let impaired = ImpairedTransport(
            a, impairment: NetworkImpairment(dropEvery: 2, duplicateEvery: 2), clock: VirtualClock())
        // 第 2、4 个本该重复，但丢包优先级更高 → 被丢，不重复。只剩第 1、3 个。
        for i in 0..<4 { try await impaired.send(Data([UInt8(i)])) }
        await impaired.close()
        var received: [Data] = []
        for await chunk in b.incoming { received.append(chunk) }
        XCTAssertEqual(received, [Data([0]), Data([2])])
    }

    func testTransportErrorEquatable() {
        XCTAssertEqual(TransportError.closed, TransportError.closed)
        XCTAssertNotEqual(TransportError.closed, TransportError.refused)
    }

    /// 内存传输自己这一头关了之后再发，抛 `closed`——和真套接字一样（传输契约第 6 条）。上层靠这个错知道连接
    /// 没了：不抛的话，「这边先关了、另一个任务还在发」的那个任务等不到结局。关之前发出去的照常送达。
    /// 对端关了、自己没关时发：不抛，数据丢掉（这是仿真的简化；要造「对端没了之后发送报错」用故障注入层）。
    func testInMemoryTransportRefusesToSendOnceItsOwnEndIsClosed() async throws {
        let (a, b) = InMemoryTransport.pair()
        try await a.send(Data([1]))
        await a.close()
        do {
            try await a.send(Data([2]))
            XCTFail("自己关了之后再发应当抛错")
        } catch {
            XCTAssertEqual(error as? TransportError, .closed)
        }
        await a.close()  // 关两遍无妨
        var received: [Data] = []
        for await chunk in b.incoming { received.append(chunk) }
        XCTAssertEqual(received, [Data([1])], "关之前发的到了，关之后的那一包没有上线")

        // 对端关了、自己这一头还开着：发不抛错，对端也收不到。
        let (c, d) = InMemoryTransport.pair()
        await d.close()
        try await c.send(Data([3]))
        var leftover: [Data] = []
        for await chunk in d.incoming { leftover.append(chunk) }
        XCTAssertEqual(leftover, [])
        await c.close()
    }

    /// 假手机的命令记录把每条事件通道的开场（接收端先说的那一条昼夜）单独收着。只有昼夜才算开场：通道上来的
    /// 第一条是别的命令（接收端没发开场），它照常算进收到的命令里——不然「接收端不发开场了」会被这个记录
    /// 悄悄吞掉一条命令盖过去。一条通道只认第一条；下一条通道连上再认一次。
    func testTheCommandRecorderSetsOnlyANightModeAsideAsAChannelsOpening() async {
        let night: BinaryPlist.Value = .dict([
            "type": .string("setNightMode"), "params": .dict(["nightMode": .bool(true)]),
        ])
        let keyframe: BinaryPlist.Value = .dict(["type": .string("forceKeyFrame")])

        let recorder = CommandRecorder()
        await recorder.channelOpened()
        await recorder.record(night)
        await recorder.record(night)
        await recorder.record(keyframe)
        var (openings, received) = (await recorder.openings, await recorder.received)
        XCTAssertEqual(openings, [night], "通道上来的第一条是昼夜：算开场")
        XCTAssertEqual(received, [night, keyframe], "之后再来的昼夜是切换，照常算收到的命令")
        var count = await recorder.count()
        XCTAssertEqual(count, 2)

        // 下一条通道：第一条不是昼夜——没有开场，这一条照常算数。
        await recorder.channelOpened()
        await recorder.record(keyframe)
        await recorder.record(night)
        (openings, received) = (await recorder.openings, await recorder.received)
        XCTAssertEqual(openings, [night], "第一条不是昼夜：这条通道没有开场")
        XCTAssertEqual(received, [night, keyframe, keyframe, night], "后来的那条昼夜也不补认成开场")
        count = await recorder.count()
        XCTAssertEqual(count, 4)

        // 没说过「通道连上了」就来的昼夜（直接往记录里放）：不算开场。
        let bare = CommandRecorder()
        await bare.record(night)
        (openings, received) = (await bare.openings, await bare.received)
        XCTAssertEqual(openings, [])
        XCTAssertEqual(received, [night])
        let arrived = await bare.waitForOpenings(1, timeoutNanos: 20_000_000)
        XCTAssertFalse(arrived, "没有开场：等开场的到点返回 false")
    }
}
