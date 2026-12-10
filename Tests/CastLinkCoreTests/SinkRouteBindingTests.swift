import CarLifeSink
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import XCTest

@testable import Simulation

/// Sink 出站连接按 `RouteHint` 绑定网卡：绑错网卡确定性连不上，绑对则正常建链。
/// 验证 `RouteHint` 真正接进了 EasyConn 邀请 / CarLife poke 两条真实路径。
final class SinkRouteBindingTests: XCTestCase {
    func testEasyConnInviteRefusedOnInterfaceMismatch() async {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: TransportEndpoint("car:10930"))
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let sink = EasyConnReverseSink(route: .interface(.wiredEthernet))
        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        await assertRefused { try await sink.connect(to: peers[0], env: env) }
    }

    func testEasyConnInviteProceedsOnInterfaceMatch() async throws {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: TransportEndpoint("car:10930"))
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, fps: 30, pullCount: 1)
        car.start(env: env)
        let sink = EasyConnReverseSink(route: .interface(.wifi))
        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        let session = try await sink.connect(to: peers[0], env: env)
        XCTAssertEqual(session.negotiated.width, 2016, "绑对网卡应正常协商建链")
        await session.teardown()
    }

    func testCarLifePokeRefusedOnInterfaceMismatch() async {
        let fabric = InMemoryFabric()
        fabric.setInterface(
            .wifi, address: "192.168.43.10", for: TransportEndpoint("carlife-car:7999"))
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let sink = CarLifeSink(route: .interface(.wiredEthernet))
        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        await assertRefused { try await sink.connect(to: peers[0], env: env) }
    }

    private func assertRefused(
        _ body: () async throws -> any SinkSession, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await body()
            XCTFail("绑错网卡应连不上", file: file, line: line)
        } catch let error as TransportError {
            XCTAssertEqual(error, .refused, file: file, line: line)
        } catch {
            XCTFail("应为 TransportError.refused，实际 \(error)", file: file, line: line)
        }
    }
}
