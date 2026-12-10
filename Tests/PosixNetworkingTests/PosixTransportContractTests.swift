import CastLinkPorts
import Foundation
import PortContracts
import PosixNetworking
import XCTest

/// BSD socket 适配器过传输契约（`TransportContract`）。同一套条款在 macOS 上还对着
/// Network.framework 适配器跑（`Tests/AppleAdapterTests`）。
final class PosixTransportContractTests: XCTestCase {
    /// 停滞时限配成 1 秒，免得「对端不读」那条每次都等默认的 5 秒；上限留 1 秒余量。
    /// 「取消」那几条用的 fabric 两个时限都是 30 秒：1 秒内返回只可能是取消生效了。
    private func setup() -> TransportContract.Setup {
        TransportContract.Setup(
            fabric: PosixTransportFabric(sendTimeoutMillis: 1000),
            quickConnectFabric: PosixTransportFabric(connectTimeoutMillis: 1000), quickConnectLimit: 4,
            sendStallLimit: 2,
            lanAddress: PosixTransportFabric.localIPv4Addresses().first,
            patientFabric: PosixTransportFabric(connectTimeoutMillis: 30_000, sendTimeoutMillis: 30_000),
            reportsSendStall: true, reportsConnectFailure: true)
    }

    /// 「是我们自己因为发送卡住判死的」只在那一种情形下说：照常关掉的连接不说。
    func testAConnectionClosedTheOrdinaryWayDoesNotClaimASendStall() async throws {
        let fabric = PosixTransportFabric(sendTimeoutMillis: 1000)
        let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let client = try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(listener.port)"))
        var accepted: (any Transport)?
        for await connection in listener.connections {
            accepted = connection
            break
        }
        let server = try XCTUnwrap(accepted)
        try await client.send(Data("hello".utf8))
        XCTAssertNil(client.sendStalledMillis)
        await client.close()
        await server.close()
        await listener.close()
        XCTAssertNil(client.sendStalledMillis, "调用方自己关的不算")
        XCTAssertNil(server.sendStalledMillis, "对端关的不算")
    }

    /// 条款在这台机器上验不了时报成「跳过」而不是通过。
    private func run(_ clause: (TransportContract.Setup) async throws -> Void) async throws {
        do {
            try await clause(setup())
        } catch let error as ContractNotApplicable {
            throw XCTSkip(error.description)
        }
    }

    func testListenReportsTheRealPortImmediately() async throws {
        try await run(TransportContract.listenReportsTheRealPortImmediately)
    }

    func testBytesFlowBothWays() async throws { try await run(TransportContract.bytesFlowBothWays) }

    func testDataSentBeforeCloseIsDelivered() async throws {
        try await run(TransportContract.dataSentBeforeCloseIsDelivered)
    }

    func testConcurrentSendsDoNotInterleave() async throws {
        try await run(TransportContract.concurrentSendsDoNotInterleave)
    }

    func testCloseEndsThePeerStream() async throws { try await run(TransportContract.closeEndsThePeerStream) }

    func testSendAfterCloseThrowsClosed() async throws {
        try await run(TransportContract.sendAfterCloseThrowsClosed)
    }

    func testCloseEndsOwnStream() async throws { try await run(TransportContract.closeEndsOwnStream) }

    func testConnectToClosedPortIsRefused() async throws {
        try await run(TransportContract.connectToClosedPortIsRefused)
    }

    func testConnectFailureIsForgottenOnceConnected() async throws {
        try await run(TransportContract.connectFailureIsForgottenOnceConnected)
    }

    /// 端点写法不对也算一次没连上，归在「别的」（调用方自己取消的那一次不记，契约的「取消」那一条里查）。
    func testAMalformedEndpointIsExplained() async throws {
        let fabric = PosixTransportFabric()
        let malformed = TransportEndpoint("no-port-here")
        do {
            _ = try await fabric.connect(to: malformed)
            XCTFail("写法不对的端点居然连上了")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
        XCTAssertEqual(fabric.lastConnectFailure(to: malformed), TransportConnectFailure(reason: .other))
    }

    func testListenOnBusyPortThrows() async throws { try await run(TransportContract.listenOnBusyPortThrows) }

    func testListenerCloseReleasesThePort() async throws {
        try await run(TransportContract.listenerCloseReleasesThePort)
    }

    func testListenerCloseEndsTheConnectionStream() async throws {
        try await run(TransportContract.listenerCloseEndsTheConnectionStream)
    }

    func testListenerCloseDropsUntakenConnections() async throws {
        try await run(TransportContract.listenerCloseDropsUntakenConnections)
    }

    func testMalformedEndpointsAreRejected() async throws {
        try await run(TransportContract.malformedEndpointsAreRejected)
    }

    func testListenBindsOnlyTheGivenAddress() async throws {
        try await run(TransportContract.listenBindsOnlyTheGivenAddress)
    }

    func testIPv6LoopbackWorks() async throws { try await run(TransportContract.ipv6LoopbackWorks) }

    func testConnectToSilentPeerTimesOut() async throws {
        try await run(TransportContract.connectToSilentPeerTimesOut)
    }

    func testSendToStalledPeerFailsInBoundedTime() async throws {
        try await run(TransportContract.sendToStalledPeerFailsInBoundedTime)
    }

    func testClosedConnectionIsReclaimedWhilePeerKeepsSending() async throws {
        try await run(TransportContract.closedConnectionIsReclaimedWhilePeerKeepsSending)
    }

    func testUnreadInboundDoesNotLoseOutbound() async throws {
        try await run(TransportContract.unreadInboundDoesNotLoseOutbound)
    }

    func testResetDuringPendingSendFailsTheSend() async throws {
        try await run(TransportContract.resetDuringPendingSendFailsTheSend)
    }

    func testPeerHalfCloseEndsTheConnection() async throws {
        try await run(TransportContract.peerHalfCloseEndsTheConnection)
    }

    func testIdleResetEndsTheConnection() async throws {
        try await run(TransportContract.idleResetEndsTheConnection)
    }

    func testCloseRacingWithTrafficSettles() async throws {
        try await run(TransportContract.closeRacingWithTrafficSettles)
    }

    func testChurnDoesNotLeak() async throws { try await run(TransportContract.churnDoesNotLeak) }

    func testDescriptorExhaustionIsSurvivable() async throws {
        try await run(TransportContract.descriptorExhaustionIsSurvivable)
    }

    func testCancelledConnectReturnsPromptly() async throws {
        try await run(TransportContract.cancelledConnectReturnsPromptly)
    }

    func testCancelledStalledSendReturnsPromptly() async throws {
        try await run(TransportContract.cancelledStalledSendReturnsPromptly)
    }

    func testStopThenRestartOnTheSamePort() async throws {
        try await run(TransportContract.stopThenRestartOnTheSamePort)
    }

    func testCloseFailsAStalledSendPromptly() async throws {
        try await run(TransportContract.closeFailsAStalledSendPromptly)
    }

    func testConnectionsReportThePeerAddress() async throws {
        try await run(TransportContract.connectionsReportThePeerAddress)
    }

    func testAcceptedConnectionsAreNumberedInOrder() async throws {
        try await run(TransportContract.acceptedConnectionsAreNumberedInOrder)
    }

    func testClauseListCoversEveryClause() {
        XCTAssertEqual(TransportContract.clauses.count, 32)
    }
}
