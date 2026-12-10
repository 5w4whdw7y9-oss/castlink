#if canImport(Network)
import AppleNetworking
import CastLinkPorts
import Foundation
import PortContracts
import SystemRuntime
import XCTest

/// Network.framework 适配器过传输契约（`TransportContract`）。同一套条款对 BSD socket 适配器的那一份在
/// `Tests/PosixNetworkingTests/PosixTransportContractTests`。
final class NWTransportContractTests: XCTestCase {
    /// 停滞与连接时限都配成 1 秒，免得每条都等默认的 5 秒、10 秒。
    private func setup() -> TransportContract.Setup {
        TransportContract.Setup(
            fabric: NWTransportFabric(connectTimeoutSeconds: 10, sendStallSeconds: 1),
            quickConnectFabric: NWTransportFabric(connectTimeoutSeconds: 1), quickConnectLimit: 4,
            sendStallLimit: 2, lanAddress: SystemLocalAddresses().currentAddresses().first?.address,
            // 「取消」那几条用的：两个时限都是 30 秒，1 秒内返回只可能是取消生效了。
            patientFabric: NWTransportFabric(connectTimeoutSeconds: 30, sendStallSeconds: 30),
            reportsSendStall: true, reportsConnectFailure: true)
    }

    private func run(_ clause: (TransportContract.Setup) async throws -> Void) async throws {
        let setup = setup()
        try await runningContractClause { try await clause(setup) }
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

    /// 要求和对端同一个网段、而本机在那个网段没有地址：照旧抛 refused，原因说得出是「本机没有合适的地址」。
    /// 192.0.2.0/24 是留给文档用的网段，哪台机器上都不会有。
    func testNoAddressInThePeersSubnetIsExplained() async throws {
        let fabric = NWTransportFabric(connectTimeoutSeconds: 1)
        let endpoint = TransportEndpoint("192.0.2.7:10922")
        do {
            let transport = try await fabric.connect(to: endpoint, route: .matchingSubnet("192.0.2.7"))
            await transport.close()
            XCTFail("本机没有那个网段的地址，居然连上了")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
        XCTAssertEqual(
            fabric.lastConnectFailure(to: endpoint), TransportConnectFailure(reason: .noLocalAddress))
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

    func testEveryClauseHasATest() {
        XCTAssertEqual(TransportContract.clauses.count, 32, "契约加了条款，这里要补对应的用例")
    }
}
#endif
