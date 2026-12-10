import CastLinkPorts
import XCTest

@testable import Simulation

/// `RouteHint` 让连接按网卡类型/子网绑定，而不是硬编网卡名 `en0`
/// （iPhone 热点给车机常是 bridge100/ap1）。仿真层据此让「错网卡 → 连不上」可确定性复现。
final class RouteHintTests: XCTestCase {
    private let endpoint = TransportEndpoint("headunit:8080")

    func testDefaultConnectIgnoresRoute() async throws {
        // 既有调用（不带 route）等价于 .any，永远放行——保证现有路径零影响。
        let fabric = InMemoryFabric()
        _ = try fabric.listen(on: endpoint)
        let transport = try await fabric.connect(to: endpoint)
        await transport.close()
    }

    func testAnyHintConnectsRegardlessOfInterface() async throws {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: endpoint)
        _ = try fabric.listen(on: endpoint)
        let transport = try await fabric.connect(to: endpoint, route: .any)
        await transport.close()
    }

    func testInterfaceMatchConnects() async throws {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: endpoint)
        _ = try fabric.listen(on: endpoint)
        let transport = try await fabric.connect(to: endpoint, route: .interface(.wifi))
        await transport.close()
    }

    func testInterfaceMismatchRefused() async {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: endpoint)
        _ = try? fabric.listen(on: endpoint)
        await assertRefused {
            try await fabric.connect(to: self.endpoint, route: .interface(.wiredEthernet))
        }
    }

    func testSubnetMatchConnects() async throws {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: endpoint)
        _ = try fabric.listen(on: endpoint)
        let transport = try await fabric.connect(to: endpoint, route: .matchingSubnet("192.168.43.1"))
        await transport.close()
    }

    func testSubnetMismatchRefused() async {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: endpoint)
        _ = try? fabric.listen(on: endpoint)
        await assertRefused {
            try await fabric.connect(to: self.endpoint, route: .matchingSubnet("10.0.0.1"))
        }
    }

    func testUnregisteredEndpointRefusesSpecificInterface() async {
        // 未登记接口信息时，带具体接口约束的连接无法确认 → 保守拒绝（.any 仍放行）。
        let fabric = InMemoryFabric()
        _ = try? fabric.listen(on: endpoint)
        await assertRefused {
            try await fabric.connect(to: self.endpoint, route: .interface(.wifi))
        }
    }

    private func assertRefused(
        _ body: () async throws -> any Transport, file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await body()
            XCTFail("应被拒", file: file, line: line)
        } catch let error as TransportError {
            XCTAssertEqual(error, .refused, file: file, line: line)
        } catch {
            XCTFail("应为 TransportError.refused，实际 \(error)", file: file, line: line)
        }
    }
}
