#if canImport(Network)
import AppleNetworking
import CastLinkPorts
import Foundation
import PortContracts
import SystemRuntime
import XCTest

/// `connect(to:route:)` 的路由约束。只有 Network.framework 适配器实现了它（BSD socket 适配器用端口的默认
/// 实现：忽略约束）。约束满足不了时抛 `refused`，与内存仿真的语义一致。
final class NWRouteHintTests: XCTestCase {
    private enum Outcome: Equatable {
        case connected
        case refused
        case other(String)
    }

    /// 在 `host` 上起监听，带着约束连过去。连不上时监听口由那个帮手关掉。
    private func attempt(host: String, route: RouteHint) async throws -> Outcome {
        let fabric = NWTransportFabric(connectTimeoutSeconds: 3)
        do {
            let pair = try await TransportContract.listenAndConnect(on: fabric, host: host) { endpoint in
                try await fabric.connect(to: endpoint, route: route)
            }
            await pair.client.close()
            await pair.listener.close()
            return .connected
        } catch TransportError.refused {
            return .refused
        } catch {
            return .other("\(error)")
        }
    }

    func testLoopbackInterfaceReachesLoopback() async throws {
        let outcome = try await attempt(host: "127.0.0.1", route: .interface(.loopback))
        XCTAssertEqual(outcome, .connected)
    }

    /// Mac（和模拟器）没有蜂窝网卡：这个约束满足不了。真 iPhone 上有蜂窝，这条不适用。
    func testCellularInterfaceIsRefusedWithoutACellularRadio() async throws {
        #if os(iOS) && !targetEnvironment(simulator)
        throw XCTSkip("真机有蜂窝网卡")
        #else
        let outcome = try await attempt(host: "127.0.0.1", route: .interface(.cellular))
        XCTAssertEqual(outcome, .refused)
        #endif
    }

    func testMatchingSubnetConnectsWhenALocalAddressIsInThatSubnet() async throws {
        let outcome = try await attempt(host: "127.0.0.1", route: .matchingSubnet("127.0.0.9"))
        XCTAssertEqual(outcome, .connected)
    }

    /// 203.0.113.0/24 是文档专用网段，本机不会有那里的地址。
    func testMatchingSubnetIsRefusedWithoutALocalAddressInThatSubnet() async throws {
        let outcome = try await attempt(host: "127.0.0.1", route: .matchingSubnet("203.0.113.7"))
        XCTAssertEqual(outcome, .refused)
    }

    func testMatchingSubnetConnectsOverTheLAN() async throws {
        let lan = try XCTUnwrap(
            SystemLocalAddresses().currentAddresses().first?.address, "本机没有非回环的 IPv4 地址")
        let peer = lan.split(separator: ".").prefix(3).joined(separator: ".") + ".1"
        let outcome = try await attempt(host: lan, route: .matchingSubnet(peer))
        XCTAssertEqual(outcome, .connected)
    }
}
#endif
