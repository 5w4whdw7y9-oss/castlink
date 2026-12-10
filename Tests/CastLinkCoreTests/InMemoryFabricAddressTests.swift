import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 内存网络上的连接报不报得出对端地址。上层拿它把关「只认被邀请的那台车机连进来的连接」，
/// 所以仿真里也得能摆出「这条连接是从哪儿来的」。
final class InMemoryFabricAddressTests: XCTestCase {
    private func accept(_ listener: any TransportListener) async throws -> any Transport {
        try await withTimeout("接住连进来的连接", seconds: 10) {
            for await transport in listener.connections { return transport }
            throw TransportError.closed
        }
    }

    /// 从一台主机连出去：监听的那一端报的是来源地址，发起的那一端报的是它连的那台主机。
    func testAConnectionFromAHostCarriesItsAddress() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: TransportEndpoint("phone:10711"))
        let outbound = try await fabric.host("car").connect(to: TransportEndpoint("phone:10711"))
        let inbound = try await accept(listener)
        XCTAssertEqual(inbound.peerAddress, "car", "接进来的连接报的是对端的来源地址")
        XCTAssertEqual(outbound.peerAddress, "phone", "连出去的连接报的是连到的地址，不带端口")
        // 关了之后还读得到（真适配器也是这样）。
        await inbound.close()
        XCTAssertEqual(inbound.peerAddress, "car")
    }

    /// 没说从哪儿来的连接：监听的那一端不知道对端地址，报 nil——和拿不到来源地址的真适配器一样。
    /// 上层这时不核对。
    func testAConnectionWithoutASourceReportsNoAddress() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: TransportEndpoint("phone:10711"))
        let outbound = try await fabric.connect(to: TransportEndpoint("phone:10711"))
        let inbound = try await accept(listener)
        XCTAssertNil(inbound.peerAddress)
        XCTAssertEqual(outbound.peerAddress, "phone")
    }

    /// 两台主机连同一个监听口：各报各的。
    func testTwoHostsAreToldApart() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: TransportEndpoint("phone:10710"))
        _ = try await fabric.host("car").connect(to: TransportEndpoint("phone:10710"))
        let first = try await accept(listener)
        _ = try await fabric.host("stranger").connect(to: TransportEndpoint("phone:10710"))
        let second = try await accept(listener)
        XCTAssertEqual([first.peerAddress, second.peerAddress], ["car", "stranger"])
    }

    /// 地址的写法和真适配器统一：映射成 IPv6 的 IPv4 还原、去掉作用域、字母小写。
    func testAddressesAreWrittenTheSameWayAsTheRealAdapters() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: TransportEndpoint("192.168.43.20:10922"))
        let outbound = try await fabric.host("::FFFF:192.168.43.1").connect(
            to: TransportEndpoint("192.168.43.20:10922"))
        let inbound = try await accept(listener)
        XCTAssertEqual(inbound.peerAddress, "192.168.43.1")
        XCTAssertEqual(outbound.peerAddress, "192.168.43.20")
    }

    /// 主机用的还是同一张网络：它开的监听别人连得到，端点被占照样报占用，路由约束照旧起作用。
    func testAHostIsOnTheSameNetwork() async throws {
        let fabric = InMemoryFabric()
        let car = fabric.host("car")
        let listener = try car.listen(on: TransportEndpoint("car:10930"))
        XCTAssertThrowsError(try fabric.listen(on: TransportEndpoint("car:10930"))) { error in
            XCTAssertEqual(error as? TransportError, .addressInUse)
        }
        let outbound = try await fabric.connect(to: TransportEndpoint("car:10930"))
        XCTAssertEqual(outbound.peerAddress, "car")
        _ = try await accept(listener)

        // 没登记网卡的端点只接受「随便哪条路」；指定走热点的连不上。
        let phone = try fabric.listen(on: TransportEndpoint("phone:10922"))
        do {
            _ = try await car.connect(to: TransportEndpoint("phone:10922"), route: .interface(.wifi))
            XCTFail("没登记网卡的端点不该连得上")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
        fabric.setInterface(.wifi, for: TransportEndpoint("phone:10922"))
        _ = try await car.connect(to: TransportEndpoint("phone:10922"), route: .interface(.wifi))
        let inbound = try await accept(phone)
        XCTAssertEqual(inbound.peerAddress, "car", "带路由约束连出去的，来源地址一样带着")
    }
}
