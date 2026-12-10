import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 会话期间往留着的两个口（控制口、视频口）上连的，只认这条会话的那台车机——核对这件事本身的边界：
/// 记多少笔、地址怎么比、怎么写、报不出地址的怎么办。
final class EasyConnSessionAdmissionTests: XCTestCase {
    /// 一条包了一层的连接：别的照旧，报的对端地址换成给定的。
    private struct RewrittenTransport: Transport {
        let inner: any Transport
        let peerAddress: String?
        var incoming: AsyncStream<Data> { inner.incoming }
        func send(_ data: Data) async throws { try await inner.send(data) }
        func close() async { await inner.close() }
    }

    private final class RewritingListener: TransportListener, @unchecked Sendable {
        let connections: AsyncStream<any Transport>
        let port: UInt16
        private let inner: any TransportListener

        init(_ inner: any TransportListener, rewrite: @escaping @Sendable (Int, String?) -> String?) {
            self.inner = inner
            port = inner.port
            let (accepted, portNumber) = (inner.connections, Int(inner.port))
            connections = AsyncStream { continuation in
                let task = Task {
                    for await transport in accepted {
                        continuation.yield(
                            RewrittenTransport(
                                inner: transport, peerAddress: rewrite(portNumber, transport.peerAddress)))
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        func close() async { await inner.close() }
    }

    /// 手机这头的网络：连进来的连接报的对端地址按监听的端口改写一下。用来摆「同一台车机，有的连接报成
    /// 另一种写法」和「有的连接报不出地址」——真的适配器平时不会这样，所以要自己摆。
    private struct AddressRewritingFabric: TransportFabric {
        let base: any TransportFabric
        let rewrite: @Sendable (_ port: Int, _ address: String?) -> String?

        func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
            RewritingListener(try base.listen(on: endpoint), rewrite: rewrite)
        }
        func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
            try await base.connect(to: endpoint)
        }
        func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
            try await base.connect(to: endpoint, route: route)
        }
    }

    private struct Rig {
        static let carAddress = "192.168.1.10"
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let car = VirtualEasyConnCar(width: 1908, height: 672, pullCount: 1_000_000)
        let sink = EasyConnReverseSink(
            pullHoldNanos: 0, liveness: EasyConnLiveness(p2cHeartbeatInterval: nil), inviteCooldown: nil)
        let env: RuntimeEnv
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        /// - Parameter rewrite: 给了的话，手机这头接进来的连接报的对端地址先过它（端口、原来的地址）。
        init(rewrite: (@Sendable (_ port: Int, _ address: String?) -> String?)? = nil) {
            let network = fabric
            var phone: any TransportFabric = network
            if let rewrite { phone = AddressRewritingFabric(base: network, rewrite: rewrite) }
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: phone, notes: notes)
            // 车机从它自己的局域网地址连过来。
            car.start(
                env: RuntimeEnv(
                    clock: clock, random: DeterministicRandom(), fabric: network.host(Self.carAddress)))
        }

        func connect() async throws -> any SinkSession {
            let (sink, peer, env) = (self.sink, self.peer, self.env)
            return try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
        }

        func count(_ topic: String) -> Int { notes.notes(about: topic).count }

        /// 车机切到别的界面再回来（两条口关掉、重新连上），等到画面接上。
        func carLeavesAndComesBack() async throws {
            let notes = self.notes
            let ended = notes.easyConnMirrorEndsNoted
            let closed = await car.goToBackground()
            try await waitUntil("手机读到两条口都断了", timeoutSeconds: 10) {
                notes.easyConnMirrorEndsNoted >= ended + closed
            }
            clock.advance(by: VirtualEasyConnCar.measuredBackgroundAnnounceDelay)
            try await waitUntil("手机知道车机到后台了", timeoutSeconds: 10) {
                notes.notes(about: "easyconn.background").count == 1
            }
            await car.returnToForeground()
            try await waitUntil("车机回来，画面接上", timeoutSeconds: 10) {
                notes.notes(about: "easyconn.foreground").count == 1
            }
        }
    }

    /// 别的地址反复往留着的口上连：每一条都当场关掉，可只为头几条各记一笔——不让它把诊断记录写满。
    /// 记下来的两个地址（来的、车机的）是局域网地址，写原文。
    func testOnlyTheFirstFewRefusalsAreNoted() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let stranger = rig.fabric.host("192.168.1.66")
        let attempts = EasyConnReverseSession.notedRefusals + 4
        for attempt in 1...attempts {
            let port = attempt % 2 == 0 ? 10710 : 10711
            let connection = try await stranger.connect(to: TransportEndpoint("phone:\(port)"))
            try await withTimeout("第 \(attempt) 条：别的地址连进来的被手机关掉", seconds: 10) {
                for await _ in connection.incoming {}
            }
        }
        let refused = rig.notes.notes(about: "easyconn.connection.refused")
        XCTAssertEqual(refused.count, EasyConnReverseSession.notedRefusals, "挡了 \(attempts) 条，只记头几条")
        XCTAssertEqual(Set(refused.map { $0["from"] }), ["192.168.1.66"])
        XCTAssertEqual(Set(refused.map { $0["car"] }), [Rig.carAddress])
        XCTAssertEqual(rig.count("easyconn.mirror.closed"), 0, "正在用的两条连接不受影响")
        await session.teardown()
    }

    /// 车机不在局域网地址上（这里是个公网地址）：记下来的「车机的地址」也不写原文。
    func testTheCarsOwnAddressIsWrittenOnlyWhenItIsOnTheLocalNetwork() async throws {
        // 业务口那条报的是公网地址（车机就在那儿），别的地址来连。
        let rig = Rig(rewrite: { _, address in address == Rig.carAddress ? "203.0.113.7" : address })
        let session = try await rig.connect()
        let stranger = rig.fabric.host("192.168.1.66")
        let connection = try await stranger.connect(to: TransportEndpoint("phone:10711"))
        try await withTimeout("别的地址连进来的被手机关掉", seconds: 10) {
            for await _ in connection.incoming {}
        }
        let refused = rig.notes.notes(about: "easyconn.connection.refused")
        XCTAssertEqual(refused.map { $0["car"] }, ["<non-lan>"])
        XCTAssertEqual(refused.map { $0["from"] }, ["192.168.1.66"])
        await session.teardown()
    }

    /// 同一台车机，业务口那条报的是 IPv4 的写法，后来连回来的两条报成了映射到 IPv6 的写法：还是它，照收。
    /// 按字面比的话这两条会被当成别的地址挡掉，车机切回来就再也接不上。
    func testTheSameCarReportedInAnotherWrittenFormIsStillTheCar() async throws {
        let rig = Rig(rewrite: { port, address in
            guard port != 10922, let address else { return address }
            return "::ffff:" + address
        })
        let session = try await rig.connect()
        try await rig.carLeavesAndComesBack()
        XCTAssertEqual(rig.count("easyconn.connection.refused"), 0)
        await session.teardown()
    }

    /// 业务口那条报得出地址，后来连进来的报不出：没法核对，照收（握手时也是这样）；记一笔，只记一次。
    func testAConnectionThatCannotSayWhereItIsFromIsLetInAndNotedOnce() async throws {
        let rig = Rig(rewrite: { port, address in port == 10922 ? address : nil })
        let session = try await rig.connect()
        try await rig.carLeavesAndComesBack()
        XCTAssertEqual(rig.count("easyconn.connection.refused"), 0)
        let unidentified = rig.notes.notes(about: "easyconn.connection.unidentified")
        XCTAssertEqual(unidentified.count, 1, "回来连了两条（控制口、视频口），只记一笔")
        XCTAssertEqual(unidentified.first?["port"], "10711", "先连回来的是控制口")
        await session.teardown()
    }

    /// 两头都报不出地址（没有地址概念的传输）：不核对，也不记。
    func testWithNoAddressesAtAllNothingIsCheckedOrNoted() async throws {
        let rig = Rig(rewrite: { _, _ in nil })
        let session = try await rig.connect()
        try await rig.carLeavesAndComesBack()
        XCTAssertEqual(rig.count("easyconn.connection.refused"), 0)
        XCTAssertEqual(rig.count("easyconn.connection.unidentified"), 0)
        await session.teardown()
    }
}
