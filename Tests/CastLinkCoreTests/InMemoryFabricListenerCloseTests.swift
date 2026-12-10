import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 内存网络上，监听口关掉的那一下正好有连接连进来。
///
/// 真机上这一下的结局只有两种：连接被拒，或者连上了、随即被关（没被 accept 的连接在监听口关闭时复位）。
/// 仿真里原先还有第三种：发起的一头拿到一条连接，对面既没人接、也没人关——它等「对面关连接」会一直等下去。
/// 高负载下并发连接与停止时容易落入该窗口：空当位于 `InMemoryFabric.connect` 查到监听口之后、
/// 把连接交过去之前。
final class InMemoryFabricListenerCloseTests: XCTestCase {
    private let endpoint = TransportEndpoint("phone:7000")

    /// 站在那个空当里关监听口：这一次连接被拒，而不是交给调用方一条没人管的连接。
    func testAConnectThatLosesTheRaceWithTheListenerClosingIsRefused() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: endpoint)
        fabric.beforeHandOver { await listener.close() }
        do {
            _ = try await fabric.connect(to: endpoint)
            XCTFail("监听口已经关了，不该连得上")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
        // 端点放掉了：再听得上，再连就连得上、有人接。
        fabric.beforeHandOver(nil)
        let again = try fabric.listen(on: endpoint)
        let outbound = try await fabric.connect(to: endpoint)
        let inbound = try await withTimeout("重新听上之后接住连接", seconds: 10) { () -> any Transport in
            for await transport in again.connections { return transport }
            throw TransportError.closed
        }
        await inbound.close()
        try await withTimeout("对面关了，这一头读到头", seconds: 10) { for await _ in outbound.incoming {} }
    }

    /// 带来源地址的连接走的是同一条路。
    func testAConnectFromAHostThatLosesTheRaceIsRefusedToo() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: endpoint)
        fabric.beforeHandOver { await listener.close() }
        do {
            _ = try await fabric.host("car").connect(to: endpoint)
            XCTFail("监听口已经关了，不该连得上")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
    }

    /// 没站在空当里的时候：关之前连上、还没被取走的，监听口关的时候由它关掉；关之后再连，被拒。
    func testAConnectionNobodyTookIsClosedWithTheListenerAndLaterConnectsAreRefused() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: endpoint)
        let early = try await fabric.connect(to: endpoint)
        await listener.close()
        do {
            _ = try await fabric.connect(to: endpoint)
            XCTFail("关了之后不该连得上")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
        // 关之前已经到了、还没被取走的那一条：监听口关的时候把它关掉（和真套接字一样），不再从连接流里交出来。
        try await withTimeout("关之前到的那一条被监听口关掉", seconds: 10) { for await _ in early.incoming {} }
        let taken = try await withTimeout("关了之后连接流到头", seconds: 10) { () -> (any Transport)? in
            for await transport in listener.connections { return transport }
            return nil
        }
        XCTAssertNil(taken)
    }

    /// 监听口还在册、只是它的连接流没人读了（读的任务被取消了，或者监听口对象没人留着）：这不是那个空当，
    /// 照旧——连得上，没人理（相当于真机上听着却没人 accept）。只有监听口真关了才是「被拒」。
    func testAListenerNobodyReadsFromStillAcceptsConnections() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: endpoint)
        let reader = Task {
            for await transport in listener.connections { await transport.close() }
        }
        reader.cancel()
        await reader.value
        let unanswered = try await fabric.connect(to: endpoint)
        await unanswered.close()

        // 监听口对象没人留着也一样（好些用例只为了「连得上」起一个监听口，起完就不管了）。
        let other = TransportEndpoint("phone:7001")
        _ = try fabric.listen(on: other)
        let dangling = try await fabric.connect(to: other)
        await dangling.close()

        await listener.close()
        do {
            _ = try await fabric.connect(to: endpoint)
            XCTFail("关了之后不该连得上")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
    }

    /// 套着故障装饰器的监听口（产品在场景用例里用的就是它）：一批连接正连进来、一条都没取走的时候关掉，
    /// 每一条要么当场被拒，要么过后被关——没有哪一条悬着。
    func testNoDialerIsLeftHangingWhenADecoratedListenerClosesUnderConnects() async throws {
        for round in 0..<60 {
            let wire = InMemoryFabric()
            let fabric = FaultInjectingFabric(wire, clock: VirtualClock(), seed: UInt64(round + 1))
            let endpoint = self.endpoint
            let listener = try fabric.listen(on: endpoint)
            let refused = Counter()
            let dialers = (0..<8).map { _ in
                Task {
                    guard let transport = try? await wire.connect(to: endpoint) else {
                        refused.add()
                        return
                    }
                    for await _ in transport.incoming {}
                }
            }
            if round % 2 == 1 { await Task.yield() }
            await listener.close()
            try await withTimeout("第 \(round) 轮：八个拨号的都有了下文（被拒 \(refused.count) 个）", seconds: 20) {
                for dialer in dialers { await dialer.value }
            }
            let census = await fabric.settledCensus()
            XCTAssertTrue(census.isQuiet, "第 \(round) 轮：收尾后还剩 \(census)")
        }
    }

    /// 站在空当里关的是套着装饰器的监听口：一样被拒。
    func testAConnectThatLosesTheRaceWithADecoratedListenerClosingIsRefused() async throws {
        let wire = InMemoryFabric()
        let fabric = FaultInjectingFabric(wire, clock: VirtualClock(), seed: 1)
        let listener = try fabric.listen(on: endpoint)
        wire.beforeHandOver { await listener.close() }
        do {
            _ = try await wire.connect(to: endpoint)
            XCTFail("监听口已经关了，不该连得上")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
        let census = await fabric.settledCensus()
        XCTAssertTrue(census.isQuiet, "收尾后还剩 \(census)")
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    // MARK: 端口交给系统分配

    /// 端口写 0 是「替我挑一个」，和真的网络一样：给的是这个主机上没人听的端口，监听口报得出是哪个，照那个
    /// 端口连得上；几个都要就各给各的；关了之后那个端口又空出来。写明端口的照旧——被占着就报被占。
    func testListeningOnPortZeroGetsAFreePortOnThatHost() async throws {
        let fabric = InMemoryFabric()
        let first = try fabric.listen(on: TransportEndpoint("phone:0"))
        let second = try fabric.listen(on: TransportEndpoint("phone:0"))
        let elsewhere = try fabric.listen(on: TransportEndpoint("car:0"))
        XCTAssertGreaterThanOrEqual(first.port, 49152)
        XCTAssertNotEqual(first.port, second.port, "同一个主机上各给各的")
        XCTAssertEqual(elsewhere.port, first.port, "另一个主机上从头挑")
        XCTAssertThrowsError(try fabric.listen(on: TransportEndpoint("phone:\(first.port)"))) {
            XCTAssertEqual($0 as? TransportError, .addressInUse)
        }

        let client = try await fabric.connect(to: TransportEndpoint("phone:\(second.port)"))
        var accepted: (any Transport)?
        for await transport in second.connections {
            accepted = transport
            break
        }
        XCTAssertNotNil(accepted, "照监听口报的端口连得上")
        do {
            _ = try await fabric.connect(to: TransportEndpoint("phone:0"))
            XCTFail("0 不是一个连得上的端口")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }

        await first.close()
        let again = try fabric.listen(on: TransportEndpoint("phone:0"))
        XCTAssertEqual(again.port, first.port, "关掉之后那个端口空出来了")
        await client.close()
        await accepted?.close()
        for listener in [second, elsewhere, again] { await listener.close() }
    }

    /// 接听的任务被取消之后（它不会再来取了）到的连接，也在监听口关的时候关掉。接收端关闭的次序就是这样：
    /// 先取消接听循环，再关监听口——原先正好排在中间的这一条两头都没人管，对面的读循环永远不结束
    /// （机器很忙时在 `BrowserViewerAdmissionTests` 里撞到过一次）。
    func testConnectionsArrivingAfterTheAcceptLoopWasCancelledAreClosedWithTheListener() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: TransportEndpoint("phone:9000"))
        let seen = Counter()
        let accepting = Task {
            for await transport in listener.connections {
                seen.add()
                await transport.close()
            }
        }
        let served = try await fabric.connect(to: TransportEndpoint("phone:9000"))
        try await withTimeout("接听循环取走并关掉了头一条", seconds: 5) { for await _ in served.incoming {} }
        XCTAssertEqual(seen.count, 1)

        accepting.cancel()
        await accepting.value
        let stranded = try await fabric.connect(to: TransportEndpoint("phone:9000"))
        await listener.close()
        try await withTimeout("没人取的那一条在监听口关的时候被关掉", seconds: 5) {
            for await _ in stranded.incoming {}
        }
        XCTAssertEqual(seen.count, 1, "接听循环取消之后没有再取")
    }
}
