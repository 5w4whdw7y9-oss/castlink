import CastLinkCore
import CastLinkPorts
import Simulation
import XCTest

/// `Transport.establishedOrder`：连接是第几条建起来的。亿连握手拿它认「比这一次的业务口第二条还早连在
/// 控制口上的连接」——那不可能是这一次的（`CallbackGate.ignoreEarlierCallbacks`）。真套接字那两个适配器
/// 由传输契约的条款管（`TransportContract.acceptedConnectionsAreNumberedInOrder`）；这里管仿真这一头：内存
/// 连接的号是准的，包在它外面的几层照里面那条的报。
final class TransportOrderTests: XCTestCase {
    /// 没有这个概念的实现（没写这个属性的）默认报 nil：上层那一步对它不起作用。
    func testTransportsThatDoNotNumberThemselvesReportNil() {
        struct Plain: Transport {
            let incoming = AsyncStream<Data> { $0.finish() }
            func send(_ data: Data) async throws {}
            func close() async {}
        }
        XCTAssertNil(Plain().establishedOrder)
    }

    func testNumbersOnlyGoUp() {
        let first = TransportOrder.next()
        let second = TransportOrder.next()
        XCTAssertLessThan(first, second)
    }

    /// 一对内存连接的两头是同一个号；后建的一对号大。
    func testAnInMemoryPairSharesOneNumberAndLaterPairsGetLargerOnes() throws {
        let (a, b) = InMemoryTransport.pair()
        let (c, d) = InMemoryTransport.pair()
        let first = try XCTUnwrap(a.establishedOrder)
        XCTAssertEqual(b.establishedOrder, first)
        let second = try XCTUnwrap(c.establishedOrder)
        XCTAssertEqual(d.establishedOrder, second)
        XCTAssertLessThan(first, second)
    }

    /// 握手靠的就是这一条：两个监听口上各连进来一条，**谁都还没被取走**，先连的那条号小——和之后先取哪条
    /// 无关。这里先连甲口、再连乙口，然后倒着取（先取乙口的）。
    func testConnectionsOnDifferentListenersAreNumberedInTheOrderTheyConnectedNotTheOrderTheyAreTaken()
        async throws
    {
        let fabric = InMemoryFabric()
        try await assertNumberedInConnectOrder(fabric)
    }

    /// 故障注入层包出来的连接照里面那条的号报——垫慢、断网的用例走的都是这一层，它不转的话握手那一步在
    /// 这些用例里就不起作用。
    func testTheFaultInjectingLayerReportsTheNumberOfTheConnectionInside() async throws {
        let fabric = FaultInjectingFabric(InMemoryFabric(), clock: VirtualClock())
        try await assertNumberedInConnectOrder(fabric)
    }

    /// 加了延迟、丢包的那一层也照里面那条的报。
    func testAnImpairedTransportReportsTheNumberOfTheConnectionInside() throws {
        let (a, _) = InMemoryTransport.pair()
        let impaired = ImpairedTransport(a, impairment: NetworkImpairment(), clock: VirtualClock())
        XCTAssertEqual(impaired.establishedOrder, try XCTUnwrap(a.establishedOrder))
    }

    private func assertNumberedInConnectOrder(
        _ fabric: any TransportFabric, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let first = try fabric.listen(on: TransportEndpoint("phone:10711"))
        let second = try fabric.listen(on: TransportEndpoint("phone:10922"))
        let earlyCaller = try await fabric.connect(to: TransportEndpoint("phone:10711"))
        let lateCaller = try await fabric.connect(to: TransportEndpoint("phone:10922"))
        // 倒着取：后连的那条先取出来。
        let late = try await withTimeout("取乙口上的那条", seconds: 10) { () -> any Transport in
            for await transport in second.connections { return transport }
            throw TransportError.closed
        }
        let early = try await withTimeout("取甲口上的那条", seconds: 10) { () -> any Transport in
            for await transport in first.connections { return transport }
            throw TransportError.closed
        }
        let earlyOrder = try XCTUnwrap(early.establishedOrder, "接进来的连接报得出号", file: file, line: line)
        let lateOrder = try XCTUnwrap(late.establishedOrder, "接进来的连接报得出号", file: file, line: line)
        XCTAssertLessThan(earlyOrder, lateOrder, "先连上来的号小，不看谁先被取走", file: file, line: line)
        for transport in [earlyCaller, lateCaller, early, late] { await transport.close() }
        await first.close()
        await second.close()
    }
}
