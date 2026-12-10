import CastLinkPorts
import Foundation
import XCTest

final class TransportConnectFailureTests: XCTestCase {
    func testSystemErrorNumbersAreSortedIntoReasons() {
        let expected: [(Int32, TransportConnectFailure.Reason)] = [
            (ECONNREFUSED, .refused), (ECONNRESET, .refused),
            (ENETUNREACH, .unreachable), (EHOSTUNREACH, .unreachable), (ENETDOWN, .unreachable),
            (EHOSTDOWN, .unreachable),
            (EADDRNOTAVAIL, .noLocalAddress), (ETIMEDOUT, .timedOut), (EADDRINUSE, .addressInUse),
            (EPERM, .other), (EACCES, .other), (0, .other),
        ]
        for (code, reason) in expected {
            let failure = TransportConnectFailure.system(code)
            XCTAssertEqual(failure.reason, reason, "\(code)")
            XCTAssertEqual(failure.code, code)
        }
    }

    /// 上层照旧只按 `TransportError` 办事：这张对应表动了，各处的重试 / 退避就跟着变。
    func testEveryReasonKeepsTheErrorItAlwaysThrew() {
        let expected: [TransportConnectFailure.Reason: TransportError] = [
            .refused: .refused, .unreachable: .refused, .noLocalAddress: .refused, .other: .refused,
            .timedOut: .timedOut, .addressInUse: .addressInUse,
        ]
        XCTAssertEqual(Set(expected.keys), Set(TransportConnectFailure.Reason.allCases))
        for (reason, error) in expected {
            XCTAssertEqual(TransportConnectFailure(reason: reason).error, error, reason.rawValue)
        }
    }

    func testTheLedgerKeepsTheLatestPerEndpointAndForgetsOnConnect() {
        let ledger = TransportConnectFailureLedger()
        let car = TransportEndpoint("192.168.43.1:10922")
        let other = TransportEndpoint("192.168.43.1:10923")
        XCTAssertNil(ledger.last(car))
        ledger.failed(car, .system(ECONNREFUSED))
        ledger.failed(other, TransportConnectFailure(reason: .timedOut))
        ledger.failed(car, .system(EHOSTUNREACH))
        XCTAssertEqual(ledger.last(car), .system(EHOSTUNREACH))
        XCTAssertEqual(ledger.last(other), TransportConnectFailure(reason: .timedOut))
        ledger.connected(car)
        XCTAssertNil(ledger.last(car))
        XCTAssertEqual(ledger.last(other), TransportConnectFailure(reason: .timedOut))
    }

    func testTheLedgerIsBounded() {
        let ledger = TransportConnectFailureLedger()
        let count = TransportConnectFailureLedger.capacity + 4
        for index in 0..<count {
            ledger.failed(TransportEndpoint("10.0.0.\(index):1"), .system(ECONNREFUSED))
        }
        // 最早记的 4 个被挤掉；第 1 个又失败一次的话排回最后。
        for index in 0..<4 { XCTAssertNil(ledger.last(TransportEndpoint("10.0.0.\(index):1"))) }
        for index in 4..<count { XCTAssertNotNil(ledger.last(TransportEndpoint("10.0.0.\(index):1"))) }
        ledger.failed(TransportEndpoint("10.0.0.4:1"), .system(ETIMEDOUT))
        ledger.failed(TransportEndpoint("10.0.0.99:1"), .system(ECONNREFUSED))
        XCTAssertEqual(ledger.last(TransportEndpoint("10.0.0.4:1")), .system(ETIMEDOUT))
        XCTAssertNil(ledger.last(TransportEndpoint("10.0.0.5:1")))
    }

    /// 仿真的、没有这个概念的实现：默认什么都不说。
    func testConnectorsThatDoNotKnowSayNothing() {
        struct Plain: TransportConnector {
            func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
                throw TransportError.refused
            }
        }
        XCTAssertNil(Plain().lastConnectFailure(to: TransportEndpoint("a:1")))
    }
}
