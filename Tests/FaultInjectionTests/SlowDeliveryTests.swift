import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 查用例的开关 `CASTLINK_SLOW_DELIVERY_MS`（`SlowDelivery`）：环境变量读成什么，`FaultWorld` 拿它做了什么。
final class SlowDeliveryTests: XCTestCase {
    func testWithoutAUsableNumberOfMillisecondsNothingIsInjected() {
        XCTAssertTrue(SlowDelivery.rules(from: [:]).isEmpty)
        XCTAssertTrue(
            SlowDelivery.rules(from: ["CASTLINK_SLOW_DELIVERY_ENDPOINT": "a:1"]).isEmpty, "只给端点、没给毫秒数：不开")
        for bad in ["", "0", "-5", "fast", "1.5"] {
            XCTAssertTrue(
                SlowDelivery.rules(from: ["CASTLINK_SLOW_DELIVERY_MS": bad]).isEmpty, "「\(bad)」不是正整数，不开")
        }
    }

    func testTheSwitchSlowsOnlyTheInboundSideOnEveryLinkOrOnTheNamedEndpoints() {
        let everywhere = SlowDelivery.rules(from: ["CASTLINK_SLOW_DELIVERY_MS": "100"])
        XCTAssertEqual(everywhere.map(\.selector), [.all])
        var expected = LinkFaults()
        expected.inboundLatency = .milliseconds(100)
        XCTAssertEqual(everywhere.map(\.faults), [expected], "只有来的那一头慢，别的都是默认")

        let named = SlowDelivery.rules(from: [
            "CASTLINK_SLOW_DELIVERY_MS": "30", "CASTLINK_SLOW_DELIVERY_ENDPOINT": "a:1, b:2,,",
        ])
        XCTAssertEqual(named.map(\.selector), [LinkSelector(endpoint: "a:1"), LinkSelector(endpoint: "b:2")])
        XCTAssertEqual(named.map(\.faults.inboundLatency), [.milliseconds(30), .milliseconds(30)])
    }

    /// `FaultWorld` 把开关给的故障下到产品这一侧的连接上：点了名的端点，对端发来的在时延里排着；没点名的
    /// 端点当场到；产品自己发出去的哪一条都不等。
    func testAWorldBuiltWithTheSwitchHoldsBackWhatThePeerSendsOnTheNamedEndpoint() async throws {
        // 时延给一分钟：用例看的是「排着」，不拿真时间掐点。
        let world = FaultWorld(
            slowDelivery: SlowDelivery.rules(from: [
                "CASTLINK_SLOW_DELIVERY_MS": "60000", "CASTLINK_SLOW_DELIVERY_ENDPOINT": "slow:1",
            ]))
        let slowListener = try world.wire.listen(on: TransportEndpoint("slow:1"))
        let fastListener = try world.wire.listen(on: TransportEndpoint("fast:2"))
        let slowNear = try await world.faults.connect(to: TransportEndpoint("slow:1"))
        let fastNear = try await world.faults.connect(to: TransportEndpoint("fast:2"))
        let slowFar = try await accepted(slowListener)
        let fastFar = try await accepted(fastListener)
        let (slowNearInbox, fastNearInbox) = (Inbox(slowNear), Inbox(fastNear))
        let (slowFarInbox, fastFarInbox) = (Inbox(slowFar), Inbox(fastFar))

        try await slowNear.send(Data([1]))
        try await fastNear.send(Data([2]))
        try await waitUntil("产品发出去的两条都当场到") { slowFarInbox.count == 1 && fastFarInbox.count == 1 }

        try await fastFar.send(Data([12]))
        try await slowFar.send(Data([11]))
        try await waitUntil("没点名的端点：对端发来的当场到") { fastNearInbox.count == 1 }
        let faults = world.faults
        try await waitUntil("点了名的端点：对端发来的在时延里排着") { faults.census.queuedChunks == 1 }
        XCTAssertEqual(slowNearInbox.count, 0)

        for transport in [slowNear, fastNear, slowFar, fastFar] { await transport.close() }
        await slowListener.close()
        await fastListener.close()
    }

    private func accepted(_ listener: any TransportListener) async throws -> any Transport {
        let connections = listener.connections
        return try await withTimeout("对端接到连接", seconds: 10) { () -> any Transport in
            for await transport in connections { return transport }
            throw TransportError.closed
        }
    }
}
