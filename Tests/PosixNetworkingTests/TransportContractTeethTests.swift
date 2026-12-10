import CastLinkPorts
import Foundation
import PortContracts
import PosixNetworking
import XCTest

/// 传输契约得抓得住错：把 BSD socket 适配器包一层、逐个犯真实适配器犯过或容易犯的错，对应条款必须判违约。
/// 两条没有对应的缺陷：「关闭方有未读数据时不丢已发数据」要直接操作套接字才造得出来，包一层做不到；
/// 「描述符用光」是进程级的状态，也不是包一层能造的。
final class TransportContractTeethTests: XCTestCase {
    private enum Defect: String, Sendable {
        case none
        /// 监听刚建好时 port 读出 0，稍后才有数（Network.framework 的监听器就绪前就是这样）。
        case portReadsZeroAtFirst
        case corruptsFirstByte
        /// send 只是把数据排进后台就返回，close 不等它。
        case closeDoesNotWaitForSends
        /// 一次 send 拆成小块分别写，块与块之间别的 send 可以插进来。
        case sendsInPieces
        case closeDoesNothing
        case sendAfterCloseSucceeds
        case refusedReportedAsTimedOut
        /// 端口被占用时不抛错，返回一个永远没有连接的监听器（失败在后台才发现）。
        case busyPortDoesNotThrow
        /// 端口被占用时抛的是笼统的 refused：上层分不清「被别的应用占了」和别的监听失败。
        case busyPortReportedAsRefused
        /// 连自己的监听口时每一次都报「本地地址已被占用」：契约容忍偶尔一次，不能因此放过一直这样的。
        case connectAlwaysReportsAddressInUse
        /// 只有连 `TransportContract.replacementPorts` 里的监听口才连得上，连别的端口（系统分配的都在那一段之外）
        /// 一律报「本地地址已被占用」。系统里成片撞上时就是这个样子：接着让系统分，分到的还撞。
        case connectReportsAddressInUseOnSystemAssignedPorts
        /// 和上一种一样挑端口，报的却是「被拒绝」：契约只对「本地地址已被占用」换监听口重来，别的错不能跟着放过。
        case connectRefusedOnSystemAssignedPorts
        /// 头 `TransportContract.addressInUseRetries` 次连接报「本地地址已被占用」，之后照常：正好是容忍的次数。
        case connectReportsAddressInUseAsOftenAsTolerated
        /// 比容忍的次数多一次。
        case connectReportsAddressInUseOnceTooOften
        /// listener.close() 立刻返回，端口过一会儿才真的释放。
        case listenerCloseIsAsynchronous
        case connectionStreamNeverEnds
        /// 端点格式不对时悄悄改成一个能用的。
        case acceptsMalformedEndpoints
        case bindsAllInterfaces
        case rejectsIPv6
        case timedOutReportedAsRefused
        /// 出错的 send 不返回。
        case failedSendHangs
        /// send 出了错也当成功。
        case swallowsSendErrors
        /// 连接断了，入站流却不结束。
        case incomingNeverEnds
        /// 监听口关了，接进来但没被取走的连接不管。
        case keepsUntakenConnections
        /// connect 不理会调用方的取消，等到自己的超时才返回。
        case connectIgnoresCancellation
        /// send 不理会调用方的取消，卡住了就等到自己的停滞时限。
        case sendIgnoresCancellation
        /// 报不出对端地址（包装层忘了转给里层就是这样）。
        case peerAddressMissing
        /// 报的是本端回环地址，不是对端的来源地址。
        case peerAddressIsAlwaysLoopback
        /// IPv4 的对端写成映射到 IPv6 的样子（双栈套接字直接给的就是这种）。
        case peerAddressKeepsMappedForm
        /// 地址后面带着端口。
        case peerAddressCarriesPort
        /// 发送卡住被自己判死之后，不说是自己判死的（包装层忘了转给里层就是这样）。
        case sendStallNotReported
        /// 没连上之后说不出原因（包装层忘了转给里层就是这样）。
        case connectFailureNotReported
        /// 「到不了」和「对面拒了」不分，一律说成拒了、不带系统的错误号。
        case connectFailureAlwaysPlainRefused
        /// 连上之后还说着上一次没连上的原因。
        case connectFailureNeverForgotten
        /// 调用方自己关掉的监听口也说成「自己没了」。
        case closedListenerClaimsItWasLost
        /// 报不出自己是第几条建起来的（包装层忘了转给里层就是这样）。
        case establishedOrderMissing
        /// 编号倒着排：后接进来的号反而小。
        case establishedOrderRunsBackwards
    }

    private final class DefectiveTransport: Transport, @unchecked Sendable {
        private let inner: any Transport
        private let defect: Defect
        private let lock = NSLock()
        private var closed = false

        private let endless: AsyncStream<Data>

        init(_ inner: any Transport, _ defect: Defect) {
            self.inner = inner
            self.defect = defect
            // 把内层的数据原样转出来，但内层结束时不结束。
            endless = AsyncStream { continuation in
                guard defect == .incomingNeverEnds else { return continuation.finish() }
                let forwarding = Task {
                    for await chunk in inner.incoming { continuation.yield(chunk) }
                }
                continuation.onTermination = { _ in forwarding.cancel() }
            }
        }

        var incoming: AsyncStream<Data> { defect == .incomingNeverEnds ? endless : inner.incoming }

        var peerAddress: String? {
            switch defect {
            case .peerAddressMissing: return nil
            case .peerAddressIsAlwaysLoopback: return "127.0.0.1"
            case .peerAddressKeepsMappedForm:
                return inner.peerAddress.map { $0.contains(":") ? $0 : "::ffff:" + $0 }
            case .peerAddressCarriesPort: return inner.peerAddress.map { $0 + ":10922" }
            default: return inner.peerAddress
            }
        }

        var sendStalledMillis: Int? {
            defect == .sendStallNotReported ? nil : inner.sendStalledMillis
        }

        var establishedOrder: UInt64? {
            switch defect {
            case .establishedOrderMissing: return nil
            case .establishedOrderRunsBackwards: return inner.establishedOrder.map { UInt64.max - $0 }
            default: return inner.establishedOrder
            }
        }

        func send(_ data: Data) async throws {
            switch defect {
            case .corruptsFirstByte:
                var copy = Data(data)
                if !copy.isEmpty { copy[0] ^= 0xFF }
                try await inner.send(copy)
            case .closeDoesNotWaitForSends:
                let inner = self.inner
                Task {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    try? await inner.send(data)
                }
            case .sendsInPieces:
                var offset = data.startIndex
                while offset < data.endIndex {
                    let end = min(offset + 4096, data.endIndex)
                    try await inner.send(Data(data[offset..<end]))
                    offset = end
                    await Task.yield()
                }
            case .sendAfterCloseSucceeds:
                do {
                    try await inner.send(data)
                } catch {
                    if lock.withLock({ closed }) { return }
                    throw error
                }
            case .failedSendHangs:
                do {
                    try await inner.send(data)
                } catch {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                    throw error
                }
            case .swallowsSendErrors:
                try? await inner.send(data)
            case .sendIgnoresCancellation:
                // 另起一个不随调用方取消的任务去发：取消传不到里面。
                let inner = self.inner
                try await Task.detached { try await inner.send(data) }.value
            default:
                try await inner.send(data)
            }
        }

        func close() async {
            lock.withLock { closed = true }
            if defect == .closeDoesNothing { return }
            await inner.close()
        }

        /// 测试收尾用：不管缺陷，真的关掉。
        func reallyClose() async { await inner.close() }
    }

    /// 包装监听器自己的待取队列：内层的连接一来就包一层放进这里，使用方从这里取。
    /// 这样包装层分得清哪些连接还没被取走，关闭时照规矩把它们关掉（或者按缺陷故意不关）。
    private final class Waiting: @unchecked Sendable {
        private let lock = NSLock()
        private var arrived: [any Transport] = []
        private var waiters: [CheckedContinuation<(any Transport)?, Never>] = []
        private var ended = false

        func push(_ transport: any Transport) {
            let waiter = lock.withLock { () -> CheckedContinuation<(any Transport)?, Never>? in
                if !waiters.isEmpty { return waiters.removeFirst() }
                arrived.append(transport)
                return nil
            }
            waiter?.resume(returning: transport)
        }

        func next() async -> (any Transport)? {
            await withCheckedContinuation { continuation in
                let ready = lock.withLock { () -> ((any Transport)?, Bool) in
                    if !arrived.isEmpty { return (arrived.removeFirst(), true) }
                    if ended { return (nil, true) }
                    waiters.append(continuation)
                    return (nil, false)
                }
                if ready.1 { continuation.resume(returning: ready.0) }
            }
        }

        /// 拿走还没被取走的连接。`endStream` 为假时等着的使用方继续等（「连接流不结束」那种缺陷）。
        func drain(endStream: Bool) -> [any Transport] {
            let outcome = lock.withLock {
                () -> (untaken: [any Transport], waiters: [CheckedContinuation<(any Transport)?, Never>]) in
                let untaken = arrived
                arrived = []
                guard endStream else { return (untaken, []) }
                ended = true
                let pending = waiters
                waiters = []
                return (untaken, pending)
            }
            outcome.waiters.forEach { $0.resume(returning: nil) }
            return outcome.untaken
        }
    }

    /// 「关过了」的标记。
    private final class Raised: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var isSet: Bool { lock.withLock { raised } }
        func set() { lock.withLock { raised = true } }
    }

    private final class DefectiveListener: TransportListener, @unchecked Sendable {
        let connections: AsyncStream<any Transport>
        private let waiting = Waiting()
        private let inner: (any TransportListener)?
        private let defect: Defect
        private let fallbackPort: UInt16
        private let created = Date()
        private let closed = Raised()

        init(
            _ inner: (any TransportListener)?, _ defect: Defect, fallbackPort: UInt16, owner: DefectiveFabric
        ) {
            self.inner = inner
            self.defect = defect
            self.fallbackPort = fallbackPort
            connections = AsyncStream(unfolding: { [waiting] in await waiting.next() })
            guard let inner else { return }
            Task { [waiting] in
                for await connection in inner.connections {
                    waiting.push(owner.wrap(connection))
                }
            }
        }

        var port: UInt16 {
            if defect == .portReadsZeroAtFirst, Date().timeIntervalSince(created) < 0.05 { return 0 }
            return inner?.port ?? fallbackPort
        }

        var lost: TransportListenerLoss? {
            if defect == .closedListenerClaimsItWasLost, closed.isSet { return .failed }
            return inner?.lost
        }

        func close() async {
            closed.set()
            if let inner {
                if defect == .listenerCloseIsAsynchronous {
                    Task {
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        await inner.close()
                    }
                } else {
                    await inner.close()
                }
            }
            let untaken = waiting.drain(endStream: defect != .connectionStreamNeverEnds)
            if defect != .keepsUntakenConnections {
                for transport in untaken { await transport.close() }
            }
        }

        func reallyClose() async {
            await inner?.close()
            for transport in waiting.drain(endStream: true) { await transport.close() }
        }
    }

    private final class DefectiveFabric: TransportFabric, @unchecked Sendable {
        private let inner: PosixTransportFabric
        private let defect: Defect
        private let lock = NSLock()
        private var transports: [DefectiveTransport] = []
        private var listeners: [DefectiveListener] = []
        private var remembered: [TransportEndpoint: TransportConnectFailure] = [:]
        /// 已经报过几次「本地地址已被占用」（只给按次数报的那两种缺陷用）。
        private var addressInUseReported = 0

        init(_ defect: Defect, inner: PosixTransportFabric) {
            self.defect = defect
            self.inner = inner
        }

        func wrap(_ transport: any Transport) -> any Transport {
            let wrapped = DefectiveTransport(transport, defect)
            lock.withLock { transports.append(wrapped) }
            return wrapped
        }

        private static func port(of endpoint: TransportEndpoint) -> UInt16? {
            endpoint.id.split(separator: ":").last.flatMap { UInt16($0) }
        }

        func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
            var target = endpoint
            switch defect {
            case .acceptsMalformedEndpoints:
                if (try? inner.listen(on: endpoint)).map({ listener in Task { await listener.close() } })
                    == nil
                {
                    target = TransportEndpoint("127.0.0.1:0")
                }
            case .bindsAllInterfaces:
                if endpoint.id.hasPrefix("127.0.0.1:") {
                    target = TransportEndpoint("0.0.0.0:" + endpoint.id.dropFirst("127.0.0.1:".count))
                }
            case .rejectsIPv6:
                if endpoint.id.hasPrefix("[") { throw TransportError.refused }
            default:
                break
            }
            let listener: DefectiveListener
            do {
                listener = DefectiveListener(
                    try inner.listen(on: target), defect, fallbackPort: 0, owner: self)
            } catch {
                if defect == .busyPortReportedAsRefused, error as? TransportError == .addressInUse {
                    throw TransportError.refused
                }
                guard defect == .busyPortDoesNotThrow, let port = Self.port(of: target) else { throw error }
                listener = DefectiveListener(nil, defect, fallbackPort: port, owner: self)
            }
            lock.withLock { listeners.append(listener) }
            return listener
        }

        func lastConnectFailure(to endpoint: TransportEndpoint) -> TransportConnectFailure? {
            switch defect {
            case .connectFailureNotReported:
                return nil
            case .connectFailureAlwaysPlainRefused:
                return inner.lastConnectFailure(to: endpoint).map { _ in
                    TransportConnectFailure(reason: .refused)
                }
            case .connectFailureNeverForgotten:
                let now = inner.lastConnectFailure(to: endpoint)
                return lock.withLock {
                    if let now { remembered[endpoint] = now }
                    return remembered[endpoint]
                }
            default:
                return inner.lastConnectFailure(to: endpoint)
            }
        }

        func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
            if defect == .rejectsIPv6, endpoint.id.hasPrefix("[") { throw TransportError.refused }
            if defect == .connectAlwaysReportsAddressInUse { throw TransportError.addressInUse }
            if let port = Self.port(of: endpoint), !TransportContract.replacementPorts.contains(port) {
                switch defect {
                case .connectReportsAddressInUseOnSystemAssignedPorts: throw TransportError.addressInUse
                case .connectRefusedOnSystemAssignedPorts: throw TransportError.refused
                default: break
                }
            }
            let tolerated = TransportContract.addressInUseRetries
            let reports: Int? =
                switch defect {
                case .connectReportsAddressInUseAsOftenAsTolerated: tolerated
                case .connectReportsAddressInUseOnceTooOften: tolerated + 1
                default: nil
                }
            if let reports {
                let again = lock.withLock { () -> Bool in
                    guard addressInUseReported < reports else { return false }
                    addressInUseReported += 1
                    return true
                }
                if again { throw TransportError.addressInUse }
            }
            if defect == .connectIgnoresCancellation {
                // 另起一个不随调用方取消的任务去连：取消传不到里面。
                let inner = self.inner
                return wrap(try await Task.detached { try await inner.connect(to: endpoint) }.value)
            }
            do {
                return wrap(try await inner.connect(to: endpoint))
            } catch let error as TransportError {
                switch (defect, error) {
                case (.refusedReportedAsTimedOut, .refused): throw TransportError.timedOut
                case (.timedOutReportedAsRefused, .timedOut): throw TransportError.refused
                default: throw error
                }
            }
        }

        func closeEverything() async {
            let (openTransports, openListeners) = lock.withLock { (transports, listeners) }
            for transport in openTransports { await transport.reallyClose() }
            for listener in openListeners { await listener.reallyClose() }
        }
    }

    /// 时限都收得很短（1 秒）：缺陷多半表现为「等不到」，不必等默认的十几秒。
    private static func setup(
        _ defect: Defect, sendTimeoutMillis: Int32 = 1000
    ) -> (setup: TransportContract.Setup, fabrics: [DefectiveFabric]) {
        let fabric = DefectiveFabric(
            defect, inner: PosixTransportFabric(sendTimeoutMillis: sendTimeoutMillis))
        let quick = DefectiveFabric(defect, inner: PosixTransportFabric(connectTimeoutMillis: 1000))
        // 「取消」那几条用的：两个时限比取消的上限长得多（五倍以上），被取消的调用很快返回只可能是取消生效了；
        // 又不至于让不理会取消的缺陷把线程留到测试结束很久以后。
        //
        // 带着缺陷跑的时候等的是「它没有在时限内返回」，时限短一点结论一样、等得少：取消的上限 0.3 秒、
        // 时限 2 秒。不带缺陷的对照要在时限内真的返回，机器忙的时候不能卡得太紧，还用 1 秒和 6 秒。
        let (cancelLimit, patientMillis): (Double, Int32) = defect == .none ? (1, 6000) : (0.3, 2000)
        let patient = DefectiveFabric(
            defect,
            inner: PosixTransportFabric(connectTimeoutMillis: patientMillis, sendTimeoutMillis: patientMillis)
        )
        let setup = TransportContract.Setup(
            fabric: fabric, quickConnectFabric: quick, quickConnectLimit: 4, sendStallLimit: 1,
            reclaimLimit: 1, churnConnections: 20,
            lanAddress: PosixTransportFabric.localIPv4Addresses().first, patience: 1, patientFabric: patient,
            cancelLimit: cancelLimit, reportsSendStall: true, reportsConnectFailure: true)
        return (setup, [fabric, quick, patient])
    }

    /// 带着缺陷跑一条条款：必须判违约。返回没抓住时的说明（抓住了返回 nil）。
    private static func escape(
        _ defect: Defect, sendTimeoutMillis: Int32 = 1000,
        _ clause: @Sendable (TransportContract.Setup) async throws -> Void
    ) async -> String? {
        let (setup, fabrics) = Self.setup(defect, sendTimeoutMillis: sendTimeoutMillis)
        var problem: String?
        do {
            try await clause(setup)
            problem = "缺陷 \(defect.rawValue)：条款没有判违约"
        } catch is ContractViolation {
        } catch let error as ContractNotApplicable {
            problem = "缺陷 \(defect.rawValue)：条款在这台机器上验不了（\(error)）"
        } catch {
            problem = "缺陷 \(defect.rawValue)：应判违约，实际抛出 \(error)"
        }
        for fabric in fabrics { await fabric.closeEverything() }
        return problem
    }

    private func assertCaught(
        _ defect: Defect, _ clause: @Sendable (TransportContract.Setup) async throws -> Void,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        if let problem = await Self.escape(defect, clause) { XCTFail(problem, file: file, line: line) }
    }

    /// 带着缺陷跑一条条款：这一种是契约该扛过去的，条款要照常通过。
    private func assertRiddenOut(
        _ defect: Defect, _ clause: @Sendable (TransportContract.Setup) async throws -> Void,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let (setup, fabrics) = Self.setup(defect)
        do {
            try await clause(setup)
        } catch {
            XCTFail("缺陷 \(defect.rawValue)：条款该照常通过，实际抛出 \(error)", file: file, line: line)
        }
        for fabric in fabrics { await fabric.closeEverything() }
    }

    /// 对照：不带缺陷地包一层，条款照常通过——违约来自缺陷，不是来自包的这一层。
    /// 要等时限或要跑很多轮的几条条款由 `PosixTransportContractTests` 直接对着适配器跑，这里不重复等。
    /// 平时再少跑四条本身要等半秒到两秒的（取消、关闭时卡着的发送、喊停后马上再来）：它们同样由那一类直接跑；
    /// 开了全轮数（`StressRounds`）时这四条也过一遍。
    func testWrapperWithoutDefectPassesTheContract() async throws {
        var slow: Set<String> = [
            "对端不应答时 connect 限时失败", "对端不读数据时 send 限时失败", "本端已 close、对端仍不停发：连接限时回收",
            "send 挂起期间对端复位：send 抛错", "关闭与收发同时发生：各方都有始有终",
            "反复建连、关闭之后描述符与线程都不增长", "描述符用光时 connect 与 listen 抛错，腾出来之后恢复正常",
        ]
        let waiting: Set<String> = [
            "任务被取消：等对端应答的 connect 很快返回", "喊停之后马上再来：同一端口立刻能重新监听并接到连接",
            "任务被取消：停滞的 send 很快返回，连接随之作废", "close() 时有 send 卡着：那次 send 很快抛错，不拖到停滞时限",
        ]
        XCTAssertTrue(
            waiting.isSubset(of: Set(TransportContract.clauses.map(\.name))), "条款改了名字的话这里要跟着改")
        if !StressRounds.isFull { slow.formUnion(waiting) }
        for clause in TransportContract.clauses where !slow.contains(clause.name) {
            let (setup, fabrics) = Self.setup(.none)
            do {
                try await clause.run(setup)
            } catch is ContractNotApplicable {
            } catch {
                XCTFail("不带缺陷时「\(clause.name)」没通过：\(error)")
            }
            for fabric in fabrics { await fabric.closeEverything() }
        }
    }

    func testCatchesPortReadingZeroAtFirst() async {
        await assertCaught(.portReadsZeroAtFirst, TransportContract.listenReportsTheRealPortImmediately)
    }

    func testCatchesCorruptedBytes() async {
        await assertCaught(.corruptsFirstByte, TransportContract.bytesFlowBothWays)
    }

    func testCatchesCloseNotWaitingForSends() async {
        await assertCaught(.closeDoesNotWaitForSends, TransportContract.dataSentBeforeCloseIsDelivered)
    }

    func testCatchesInterleavedSends() async {
        await assertCaught(.sendsInPieces, TransportContract.concurrentSendsDoNotInterleave)
    }

    func testCatchesSendSucceedingAfterClose() async {
        await assertCaught(.sendAfterCloseSucceeds, TransportContract.sendAfterCloseThrowsClosed)
    }

    func testCatchesRefusedReportedAsTimedOut() async {
        await assertCaught(.refusedReportedAsTimedOut, TransportContract.connectToClosedPortIsRefused)
    }

    func testCatchesBusyPortNotThrowing() async {
        await assertCaught(.busyPortDoesNotThrow, TransportContract.listenOnBusyPortThrows)
    }

    func testCatchesAsynchronousListenerClose() async {
        await assertCaught(.listenerCloseIsAsynchronous, TransportContract.listenerCloseReleasesThePort)
    }

    func testCatchesAcceptingMalformedEndpoints() async {
        await assertCaught(.acceptsMalformedEndpoints, TransportContract.malformedEndpointsAreRejected)
    }

    func testCatchesBindingAllInterfaces() async throws {
        try XCTSkipIf(PosixTransportFabric.localIPv4Addresses().isEmpty, "本机没有非回环的 IPv4 地址")
        await assertCaught(.bindsAllInterfaces, TransportContract.listenBindsOnlyTheGivenAddress)
    }

    /// 关闭不生效：每轮留下三个描述符（两条连接、一个监听口）。
    func testCatchesLeakedDescriptors() async {
        await assertCaught(.closeDoesNothing, TransportContract.churnDoesNotLeak)
    }

    func testCatchesSwallowedSendErrorsAfterHalfClose() async {
        await assertCaught(.swallowsSendErrors, TransportContract.peerHalfCloseEndsTheConnection)
    }

    func testCatchesSwallowedSendErrorsAfterReset() async {
        await assertCaught(.swallowsSendErrors, TransportContract.idleResetEndsTheConnection)
    }

    /// 这几种缺陷要等上一两秒才显出来——等的是「该很快返回的没有返回」，然后还要等卡着的那次调用自己到时限、
    /// 才收得了场。五条并排跑，免得一条条等（原来分成四条用例，加起来十几秒）：
    /// - 监听口关了，没被取走的连接还留着；
    /// - close() 不生效：卡着的 send 一直卡到自己的停滞时限；
    /// - 取消了还在等的 connect：用户点停止之后要等满连接超时才收得了场；
    /// - 取消了还卡着的 send：收尾被它拖住，端口也跟着占着——两条条款都该抓到。
    func testCatchesDefectsThatTakeSecondsToShow() async {
        async let untaken = Self.escape(
            .keepsUntakenConnections, TransportContract.listenerCloseDropsUntakenConnections)
        async let stalledClose = Self.escape(
            .closeDoesNothing, TransportContract.closeFailsAStalledSendPromptly)
        async let connectCancel = Self.escape(
            .connectIgnoresCancellation, TransportContract.cancelledConnectReturnsPromptly)
        async let sendCancel = Self.escape(
            .sendIgnoresCancellation, TransportContract.cancelledStalledSendReturnsPromptly)
        async let restart = Self.escape(
            .sendIgnoresCancellation, TransportContract.stopThenRestartOnTheSamePort)
        for problem in await [untaken, stalledClose, connectCancel, sendCancel, restart] {
            if let problem { XCTFail(problem) }
        }
    }

    /// 发送卡住、被自己判死了，却不说是自己判死的：上层收场时分不清是对方关的还是我们关的。
    func testCatchesAStallThatIsNotOwnedUpTo() async {
        await assertCaught(.sendStallNotReported, TransportContract.sendToStalledPeerFailsInBoundedTime)
    }

    /// 没连上却说不出原因、或者不分「拒了」和别的：记录里那几趟邀请没成就还是只有一个 refused。
    func testCatchesAConnectFailureThatIsNotExplained() async {
        await assertCaught(.connectFailureNotReported, TransportContract.connectToClosedPortIsRefused)
        await assertCaught(.connectFailureAlwaysPlainRefused, TransportContract.connectToClosedPortIsRefused)
        await assertCaught(.connectFailureNotReported, TransportContract.connectToSilentPeerTimesOut)
        await assertCaught(
            .connectFailureNotReported, TransportContract.connectFailureIsForgottenOnceConnected)
    }

    /// 连上之后还带着上一次的原因：一台车机拒过一次，之后每一笔都像又被拒了。
    func testCatchesAConnectFailureThatOutlivesASuccessfulConnect() async {
        await assertCaught(
            .connectFailureNeverForgotten, TransportContract.connectFailureIsForgottenOnceConnected)
    }

    /// 自己关的监听口说成「自己没了」：上层每次正常收场都会去重新监听。
    func testCatchesAClosedListenerThatClaimsItWasLost() async {
        await assertCaught(
            .closedListenerClaimsItWasLost, TransportContract.listenerCloseEndsTheConnectionStream)
    }

    /// 报不出对端地址：上层没法只认被邀请的那台车机。
    func testCatchesMissingPeerAddress() async {
        await assertCaught(.peerAddressMissing, TransportContract.connectionsReportThePeerAddress)
    }

    /// 报成了本端的地址：上层会把任何来源都当成「就是它」。要本机有局域网地址才造得出「来源与目的不同」。
    func testCatchesOwnAddressReportedAsThePeer() async throws {
        try XCTSkipIf(PosixTransportFabric.localIPv4Addresses().isEmpty, "本机没有非回环的 IPv4 地址")
        await assertCaught(.peerAddressIsAlwaysLoopback, TransportContract.connectionsReportThePeerAddress)
    }

    func testCatchesPeerAddressInMappedForm() async {
        await assertCaught(.peerAddressKeepsMappedForm, TransportContract.connectionsReportThePeerAddress)
    }

    func testCatchesPeerAddressCarryingAPort() async {
        await assertCaught(.peerAddressCarriesPort, TransportContract.connectionsReportThePeerAddress)
    }

    /// 报不出编号：上层认不出「比业务口第二条还早连上来的控制口」，那一步不起作用。
    func testCatchesMissingEstablishedOrder() async {
        await assertCaught(.establishedOrderMissing, TransportContract.acceptedConnectionsAreNumberedInOrder)
    }

    /// 编号倒着排：上层会把这一次真正的控制口当成早到的作废掉，每一次握手都过不去。
    func testCatchesEstablishedOrderRunningBackwards() async {
        await assertCaught(
            .establishedOrderRunsBackwards, TransportContract.acceptedConnectionsAreNumberedInOrder)
    }

    /// 端口被占时只报笼统的 refused：界面就没法说「端口被其他应用占用」。
    func testCatchesBusyPortReportedAsRefused() async {
        await assertCaught(.busyPortReportedAsRefused, TransportContract.listenOnBusyPortThrows)
    }

    /// 契约对「连自己的监听口报地址已被占用」只容忍有限几次（系统偶尔会这样）；每次都这样的适配器照样判违约。
    func testCatchesConnectThatAlwaysReportsAddressInUse() async {
        await assertCaught(.connectAlwaysReportsAddressInUse, TransportContract.bytesFlowBothWays)
        await assertCaught(.connectAlwaysReportsAddressInUse, TransportContract.churnDoesNotLeak)
        await assertCaught(.connectAlwaysReportsAddressInUse, TransportContract.closeRacingWithTrafficSettles)
    }

    /// 系统里成片撞上的时候，连系统分配的监听口一连一个撞。契约撞上之后把监听口换到系统发临时端口的那一段
    /// 之外，条款照常通过；换的监听口要是还让系统分，这里每一次都撞，条款判违约。三条各走一种连法：
    /// 一对连接、同一个监听口上一轮一轮连、同一个监听口上连着建几十条。
    func testRidesOutAddressInUseByMovingTheListenerOffTheSystemAssignedPorts() async {
        XCTAssertFalse(
            TransportContract.replacementPorts.overlaps(32768...65535),
            "换的监听口要在系统发临时端口的那一段之外（macOS 49152–65535，Linux 默认 32768–60999）")
        await assertRiddenOut(
            .connectReportsAddressInUseOnSystemAssignedPorts, TransportContract.bytesFlowBothWays)
        await assertRiddenOut(
            .connectReportsAddressInUseOnSystemAssignedPorts, TransportContract.closeRacingWithTrafficSettles)
        await assertRiddenOut(
            .connectReportsAddressInUseOnSystemAssignedPorts, TransportContract.churnDoesNotLeak)
    }

    /// 换监听口重来只认「本地地址已被占用」这一种错。同样的挑法、报的是「被拒绝」：条款不能通过（换了监听口
    /// 就连得上，可那不是这一种，不该替它换）。
    func testOnlyAddressInUseIsRiddenOut() async {
        for clause in [
            TransportContract.bytesFlowBothWays, TransportContract.closeRacingWithTrafficSettles,
            TransportContract.churnDoesNotLeak,
        ] {
            let (setup, fabrics) = Self.setup(.connectRefusedOnSystemAssignedPorts)
            do {
                try await clause(setup)
                XCTFail("连接被拒绝，条款却通过了：别的错也被当成「本地地址已被占用」换监听口重来了")
            } catch {
            }
            for fabric in fabrics { await fabric.closeEverything() }
        }
    }

    /// 契约之外的用例经 `TransportContract.listenAndConnect(on:)` 连自己刚开的监听口：撞上的时候同样把监听口
    /// 换到那一段里，交回来的端口就是换过之后的。
    func testTheSharedEntryMovesTheListenerOffTheSystemAssignedPorts() async throws {
        let (_, fabrics) = Self.setup(.connectReportsAddressInUseOnSystemAssignedPorts)
        let pair = try await TransportContract.listenAndConnect(on: fabrics[0], patience: 1)
        XCTAssertTrue(
            TransportContract.replacementPorts.contains(pair.port),
            "撞上之后交回来的端口 \(pair.port) 该在换的那一段里")
        XCTAssertEqual(pair.listener.port, pair.port, "交回来的端口就是交回来的监听口的端口")
        await pair.client.close()
        await pair.listener.close()
        for fabric in fabrics { await fabric.closeEverything() }
    }

    /// 调用方给的连法照用（带路由约束的用例靠它）；连不上而又不是「本地地址已被占用」的，原样抛，抛之前
    /// 把监听口关掉——那个端口随后连不上了。
    func testTheSharedEntryUsesTheGivenConnectAndClosesTheListenerOnOtherErrors() async throws {
        final class Dialed: @unchecked Sendable {
            private let lock = NSLock()
            private var endpoints: [TransportEndpoint] = []
            var all: [TransportEndpoint] { lock.withLock { endpoints } }
            func add(_ endpoint: TransportEndpoint) { lock.withLock { endpoints.append(endpoint) } }
        }
        let plain = PosixTransportFabric(connectTimeoutMillis: 1000)
        let dialed = Dialed()
        let pair = try await TransportContract.listenAndConnect(on: plain, patience: 1) { endpoint in
            dialed.add(endpoint)
            return try await plain.connect(to: endpoint)
        }
        XCTAssertEqual(dialed.all, [TransportEndpoint("127.0.0.1:\(pair.port)")], "连的是调用方给的那一种连法")
        await pair.client.close()
        await pair.listener.close()

        let (_, fabrics) = Self.setup(.connectRefusedOnSystemAssignedPorts)
        let refused = Dialed()
        do {
            let pair = try await TransportContract.listenAndConnect(on: fabrics[0], patience: 1) { endpoint in
                refused.add(endpoint)
                return try await fabrics[0].connect(to: endpoint)
            }
            await pair.client.close()
            await pair.listener.close()
            XCTFail("连接被拒绝，却交回了一对连接")
        } catch let error as TransportError {
            XCTAssertEqual(error, .refused, "别的错原样抛")
        }
        XCTAssertEqual(refused.all.count, 1, "被拒绝的不重来")
        if let tried = refused.all.first {
            do {
                let stray = try await plain.connect(to: tried)
                await stray.close()
                XCTFail("抛错之后监听口 \(tried.id) 还开着")
            } catch {
            }
        }
        for fabric in fabrics { await fabric.closeEverything() }
    }

    /// 只在苹果平台上跑的用例里，「连自己刚开的监听口」都经 `TransportContract.listenAndConnect(on:)`：各自
    /// 直接连的话，系统里成片撞上「本地地址已被占用」时撞一次就败。那些用例这台机器编不了，照写法钉住。
    /// 留着直接连的只有一处：从已经取消的任务里去连——它要的就是连不成，报的也是「取消」。
    func testAppleOnlyTestsDialTheirOwnListenersThroughTheSharedEntry() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = repository.appendingPathComponent("Tests/AppleAdapterTests")
        let direct = try NSRegularExpression(pattern: #"connect\(\s*to:\s*TransportEndpoint\("[^"\n]*\\\("#)
        var found: [String: Int] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        where name.hasSuffix(".swift") {
            let text = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            let count = direct.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
            if count > 0 { found[name] = count }
        }
        XCTAssertEqual(found, ["NWCancellationTests.swift": 1], "直接连自己刚开的监听口的地方变了")
        for name in [
            "NWCancellationTests.swift", "NWTransportFrozenProcessTests.swift",
            "NWTransportReadyTwiceTests.swift", "NWRouteHintTests.swift",
        ] {
            let text = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            XCTAssertTrue(
                text.contains("try await TransportContract.listenAndConnect(on: fabric"),
                "\(name) 里连自己刚开的监听口没经那个入口")
        }
    }

    /// 容忍几次是定数：正好那么多次的照常通过，多一次的判违约。
    func testToleratesAddressInUseOnlySoManyTimes() async {
        XCTAssertEqual(TransportContract.addressInUseRetries, 8)
        await assertRiddenOut(
            .connectReportsAddressInUseAsOftenAsTolerated, TransportContract.bytesFlowBothWays)
        await assertCaught(.connectReportsAddressInUseOnceTooOften, TransportContract.bytesFlowBothWays)
    }

    /// 限时帮手的计时不能是一个睡着的任务：撤掉它时抛的「取消」在苹果平台上会盖住条款自己的错，失败的条款
    /// 屏上就成了 `CancellationError()`（见 `within` 的说明）。这件事只有苹果平台的测试框架上看得出来，
    /// 所以照写法钉住。
    func testTheTimeLimitIsNotASleepingTask() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: repository.appendingPathComponent("Sources/PortContracts/ContractSupport.swift"),
            encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "func within<T: Sendable>("), "找不到限时帮手")
        let end = try XCTUnwrap(source.range(of: "\n}\n", range: start.upperBound..<source.endIndex))
        let body = String(source[start.lowerBound..<end.upperBound])
        XCTAssertTrue(body.contains("let expiry = DispatchWorkItem { [weak race] in"), "计时该是队列上一件到点才做的活")
        XCTAssertTrue(body.contains("expiry.cancel()"), "有了结果要把它撤掉")
        XCTAssertFalse(body.contains("Task.sleep"), "计时不能是一个睡着的任务")
    }

    func testCatchesMissingIPv6() async {
        let (setup, fabrics) = Self.setup(.rejectsIPv6)
        do {
            try await TransportContract.ipv6LoopbackWorks(setup)
            XCTFail("条款没有判违约")
        } catch is ContractViolation {
        } catch is ContractNotApplicable {
            // 这台机器没有 IPv6 回环：条款本来就验不了，缺陷也就无从抓。
        } catch {
            XCTFail("应判违约，实际抛出 \(error)")
        }
        for fabric in fabrics { await fabric.closeEverything() }
    }

    /// 这几种缺陷都表现为「等不到」，每条要等满 1 秒左右的时限；并排跑，免得一条条等。
    func testCatchesDefectsThatShowUpAsWaiting() async {
        async let peerStream = Self.escape(.closeDoesNothing, TransportContract.closeEndsThePeerStream)
        async let ownStream = Self.escape(.closeDoesNothing, TransportContract.closeEndsOwnStream)
        async let reclaim = Self.escape(
            .closeDoesNothing, TransportContract.closedConnectionIsReclaimedWhilePeerKeepsSending)
        async let connectionStream = Self.escape(
            .connectionStreamNeverEnds, TransportContract.listenerCloseEndsTheConnectionStream)
        async let silent = Self.escape(
            .timedOutReportedAsRefused, TransportContract.connectToSilentPeerTimesOut)
        async let stalled = Self.escape(
            .none, sendTimeoutMillis: 60_000, TransportContract.sendToStalledPeerFailsInBoundedTime)
        async let reset = Self.escape(.failedSendHangs, TransportContract.resetDuringPendingSendFailsTheSend)
        async let halfClose = Self.escape(
            .incomingNeverEnds, TransportContract.peerHalfCloseEndsTheConnection)
        async let idleReset = Self.escape(.incomingNeverEnds, TransportContract.idleResetEndsTheConnection)
        async let race = Self.escape(.failedSendHangs, TransportContract.closeRacingWithTrafficSettles)
        let problems = await [
            peerStream, ownStream, reclaim, connectionStream, silent, stalled, reset, halfClose, idleReset,
            race,
        ]
        for problem in problems {
            if let problem { XCTFail(problem) }
        }
    }
}
