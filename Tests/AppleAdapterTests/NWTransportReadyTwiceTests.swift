#if canImport(Network)
import CastLinkPorts
import Foundation
import Network
import PortContracts
import XCTest

@testable import AppleNetworking

/// 同一条连接报了不止一次 `ready`：读循环只起一次，收到的字节先后不乱。契约管不到这里——真的连接不会
/// 听话地再报一次，只能直接喂。
final class NWTransportReadyTwiceTests: XCTestCase {
    private let fabric = NWTransportFabric(connectTimeoutSeconds: 10, sendStallSeconds: 5)

    private struct ListenerGaveNoConnection: Error {}

    func testASecondReadyDoesNotStartASecondReadLoop() async throws {
        let (listener, _, client) = try await TransportContract.listenAndConnect(on: fabric)
        var accepted: (any Transport)?
        for await connection in listener.connections {
            accepted = connection
            break
        }
        guard let server = accepted else { throw ListenerGaveNoConnection() }
        let transport = try XCTUnwrap(client as? NWTransport, "连出去的那一头应该是 NWTransport")
        XCTAssertEqual(transport.readLoops, 1)
        // 再报两次连上了，关掉之后再迟到一次：都不该再起读循环。
        transport.handle(.ready)
        transport.handle(.ready)
        XCTAssertEqual(transport.readLoops, 1, "再报 ready 不再起读循环")

        // 字节照发的先后到：一块一块发 200 块带序号的，收到的拼起来和发的一样。
        var expected = Data()
        for index in 0..<200 {
            let piece = Data("\(index);".utf8) + Data(repeating: UInt8(truncatingIfNeeded: index), count: 700)
            expected.append(piece)
            try await server.send(piece)
        }
        var received = Data()
        for await chunk in client.incoming {
            received.append(chunk)
            if received.count >= expected.count { break }
        }
        XCTAssertEqual(received, expected)

        await client.close()
        transport.handle(.ready)
        XCTAssertEqual(transport.readLoops, 1, "关了之后迟到的 ready 也不起")
        await server.close()
        await listener.close()
    }

    /// 系统的错误怎么归类：错误号原样带出来；不是错误号的那两类（域名解析、TLS）归在「别的」。
    func testSystemErrorsAreClassified() {
        XCTAssertEqual(NWTransport.connectFailure(.posix(.ECONNREFUSED)), .system(ECONNREFUSED))
        XCTAssertEqual(NWTransport.connectFailure(.posix(.ECONNREFUSED)).reason, .refused)
        XCTAssertEqual(NWTransport.connectFailure(.posix(.EHOSTUNREACH)).reason, .unreachable)
        XCTAssertEqual(NWTransport.connectFailure(.posix(.ENETDOWN)).reason, .unreachable)
        XCTAssertEqual(NWTransport.connectFailure(.posix(.ETIMEDOUT)).error, .timedOut)
        XCTAssertEqual(NWTransport.connectFailure(.posix(.EADDRINUSE)).error, .addressInUse)
        XCTAssertEqual(NWTransport.connectFailure(.posix(.EHOSTUNREACH)).error, .refused)
        XCTAssertEqual(NWTransport.connectFailure(.dns(-65554)), TransportConnectFailure(reason: .other))
        XCTAssertEqual(NWTransport.connectFailure(.dns(-65554)).error, .refused)
    }
}
#endif
