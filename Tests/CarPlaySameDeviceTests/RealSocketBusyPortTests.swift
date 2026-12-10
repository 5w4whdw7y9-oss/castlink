import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import PosixNetworking
import RTSPMessage
import SystemRuntime
import XCTest

/// 真套接字上的「配的端口被别人占着」。
///
/// 退路本身的逻辑（哪几个口挪、诊断怎么记、整通电话照常）在仿真里验（`CarPlayDiagnosticsScenarioTests`）。
/// 这里验它靠的那几件事在真的内核上成立：占着的端口报的是「地址已被占用」而不是别的错、端口写 0 真的由系统
/// 分配、监听口报出来的端口就是连得上的那一个、停了之后那个端口放掉了。
final class RealSocketBusyPortTests: XCTestCase {
    func testABusyControlPortMovesToASystemAssignedOneThatReallyAnswers() async throws {
        let fabric = PosixTransportFabric(connectTimeoutMillis: 3000, sendTimeoutMillis: 3000)
        // 「手机上另一个用同样端口的应用」：先把控制口要用的端口听上。
        let squatter = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let busy = squatter.port
        let strays = CarPlayTestStreamInbox(squatter.connections)
        defer { strays.cancel() }

        let keys = CarPlayCrypto.generateEd25519()
        let source = CarPlayLoopbackSource(
            controlEndpoint: TransportEndpoint("127.0.0.1:\(busy)"),
            // 另外三个口本来就交给系统挑（免得和这台机器上别的测试抢端口）：这不算「挪了」。
            mediaEndpoint: TransportEndpoint("127.0.0.1:0"),
            eventEndpoint: TransportEndpoint("127.0.0.1:0"),
            audioEndpoint: TransportEndpoint("127.0.0.1:0"),
            accessoryID: Data("busy-port".utf8), accessoryLTSK: keys.privateKey,
            accessoryLTPK: keys.publicKey,
            knownControllers: [:])
        let env = RuntimeEnv(clock: SystemClock(), random: SystemRandom(), fabric: fabric)
        _ = try await source.start(prefer: .hd1080p30, env: env)

        let ports = try XCTUnwrap(source.listeningPorts)
        XCTAssertEqual(ports.movedOffConfigured, ["control"], "只有控制口配的端口被占着")
        XCTAssertNotEqual(ports.control, busy, "控制口不在被占的那个端口上")
        XCTAssertEqual(
            Set([ports.control, ports.media, ports.event, ports.audio, busy]).count, 5, "各在各的端口上，都不是 0 也不重")
        XCTAssertFalse([ports.control, ports.media, ports.event, ports.audio].contains(0), "报的是系统实际分配的端口")

        // 照报出来的控制口去连：答话的是接收端。
        let phone = try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(ports.control)"))
        let inbox = CarPlayTestStreamInbox(phone.incoming)
        defer { inbox.cancel() }
        try await phone.send(
            RTSPMessage.encode(
                RTSPMessage.Request(method: "GET", uri: "/info", headers: RTSPHeaders([("CSeq", "1")]))))
        var received = Data()
        var answer: RTSPMessage.Response?
        for _ in 0..<8 {
            received.append(try await inbox.next(description: "挪过之后的控制口上 /info 的应答"))
            if let (response, _) = try RTSPMessage.parseResponse(received) {
                answer = response
                break
            }
        }
        XCTAssertEqual(try XCTUnwrap(answer).statusCode, 200)
        await phone.close()

        await source.stop()
        XCTAssertNil(source.listeningPorts, "停了之后没有在听的口")
        // 实际用的那个端口放掉了：马上能再听上。
        let again = try fabric.listen(on: TransportEndpoint("127.0.0.1:\(ports.control)"))
        await again.close()

        await squatter.close()
        let stray = try await strays.nextOrEnd(description: "占着原来端口的那一位关掉之后流结束")
        XCTAssertNil(stray, "占着原来端口的那一位一条连接也没收到")
    }
}
