import CastLinkPorts
import Foundation
import PortContracts
import Simulation
import XCTest

/// 契约得抓得住错：把仿真网络包一层、逐个犯真实 UDP 适配器会犯的错，对应条款必须判违约。
final class DatagramContractTeethTests: XCTestCase {
    /// 一处可配置的缺陷。
    private struct Defect: Sendable {
        /// 改写收到的数据报（如把来源写成通配地址）。
        var rewrite: @Sendable (DatagramPacket) -> DatagramPacket = { $0 }
        /// 像字节流那样把相邻的报粘成一个。
        var coalesces = false
        /// 端口给 0 时照样报 0。
        var reportsPortZero = false
        /// 抢占着的端口时不报错（等于开了端口复用）。
        var allowsRebinding = false
        /// close 只做标记，端口不放。
        var keepsPortAfterClose = false
        /// close 之后接收流不结束。
        var streamSurvivesClose = false
        /// close 之后 send 悄悄成功。
        var sendsAfterClose = false
        /// 发给没人收的端口时报错（把 ICMP 端口不可达当成了失败）。
        var failsWhenNobodyListens = false
        /// 目的地址不合法时悄悄丢掉。
        var swallowsInvalidDestinations = false
        /// 不管选项，一律开广播。
        var alwaysAllowsBroadcast = false
        /// 广播一律不发，也不报错。
        var dropsBroadcast = false
        /// 关掉一个套接字，同一主机上的其余套接字也跟着关。
        var closesSiblings = false
    }

    /// 同一主机上由带缺陷的端口开出来的套接字。
    private final class Siblings: @unchecked Sendable {
        private let lock = NSLock()
        private var members: [DefectiveSocket] = []
        private var held: Set<UInt16> = []

        func add(_ socket: DefectiveSocket) { lock.withLock { members.append(socket) } }
        func all() -> [DefectiveSocket] { lock.withLock { members } }
        func hold(_ port: UInt16) { lock.withLock { _ = held.insert(port) } }
        func isHeld(_ port: UInt16) -> Bool { lock.withLock { held.contains(port) } }
        func listens(on port: UInt16) -> Bool {
            lock.withLock { members.contains { $0.realPort == port && !$0.isClosed } }
        }
    }

    /// 各主机地址 → 那台主机上开着的套接字。带缺陷的发送方据此知道「对面那个端口有没有人收」。
    private final class Hosts: @unchecked Sendable {
        private let lock = NSLock()
        private var byAddress: [String: Siblings] = [:]

        func siblings(at address: String) -> Siblings {
            lock.withLock {
                if let known = byAddress[address] { return known }
                let made = Siblings()
                byAddress[address] = made
                return made
            }
        }

        func listens(host: String, port: UInt16) -> Bool {
            lock.withLock { byAddress[host] }?.listens(on: port) ?? false
        }
    }

    private final class DefectiveFabric: DatagramFabric, @unchecked Sendable {
        let inner: any DatagramFabric
        let defect: Defect
        let hosts: Hosts
        let mine: Siblings

        init(_ inner: any DatagramFabric, at address: String, _ defect: Defect, hosts: Hosts) {
            self.inner = inner
            self.defect = defect
            self.hosts = hosts
            self.mine = hosts.siblings(at: address)
        }

        func bind(port: UInt16, options: DatagramOptions) throws -> any DatagramSocket {
            if defect.keepsPortAfterClose, mine.isHeld(port) { throw DatagramError.addressInUse }
            var actual = options
            if defect.alwaysAllowsBroadcast { actual.allowBroadcast = true }
            var reported: UInt16?
            let socket: any DatagramSocket
            do {
                socket = try inner.bind(port: port, options: actual)
            } catch DatagramError.addressInUse where defect.allowsRebinding {
                // 等于开了端口复用：第二个也「绑上」了同一个端口号。
                socket = try inner.bind(port: 0, options: actual)
                reported = port
            }
            if defect.reportsPortZero, port == 0 { reported = 0 }
            let made = DefectiveSocket(socket, reportedPort: reported ?? socket.localPort, fabric: self)
            mine.add(made)
            return made
        }
    }

    private final class DefectiveSocket: DatagramSocket, @unchecked Sendable {
        let inner: any DatagramSocket
        let localPort: UInt16
        let incoming: AsyncStream<DatagramPacket>
        let fabric: DefectiveFabric
        private let lock = NSLock()
        private var closed = false
        private var pump: Task<Void, Never>?

        var realPort: UInt16 { inner.localPort }
        var isClosed: Bool { lock.withLock { closed } }

        init(_ inner: any DatagramSocket, reportedPort: UInt16, fabric: DefectiveFabric) {
            self.inner = inner
            self.localPort = reportedPort
            self.fabric = fabric
            let defect = fabric.defect
            let (stream, continuation) = AsyncStream<DatagramPacket>.makeStream()
            incoming = stream
            let upstream = inner.incoming
            pump = Task {
                var pending: DatagramPacket?
                for await packet in upstream {
                    let rewritten = defect.rewrite(packet)
                    guard defect.coalesces else {
                        continuation.yield(rewritten)
                        continue
                    }
                    // 粘包：攒两个报合成一个再交出去。
                    if let first = pending {
                        continuation.yield(
                            DatagramPacket(data: first.data + rewritten.data, from: first.from))
                        pending = nil
                    } else {
                        pending = rewritten
                    }
                }
                if !defect.streamSurvivesClose { continuation.finish() }
            }
        }

        func send(_ data: Data, to destination: DatagramEndpoint) async throws {
            let defect = fabric.defect
            if isClosed {
                if defect.sendsAfterClose { return }
                throw DatagramError.closed
            }
            if defect.failsWhenNobodyListens,
                !fabric.hosts.listens(host: destination.host, port: destination.port)
            {
                throw DatagramError.sendFailed("ECONNREFUSED")
            }
            if defect.dropsBroadcast, destination.host.hasSuffix(".255") { return }
            do {
                try await inner.send(data, to: destination)
            } catch DatagramError.invalidEndpoint where defect.swallowsInvalidDestinations {
            }
        }

        func close() async {
            let first = lock.withLock {
                defer { closed = true }
                return !closed
            }
            guard first else { return }
            if fabric.defect.keepsPortAfterClose { fabric.mine.hold(localPort) }
            await inner.close()
            if fabric.defect.closesSiblings {
                for sibling in fabric.mine.all() where sibling !== self { await sibling.close() }
            }
        }
    }

    private func setup(_ defect: Defect) -> DatagramContract.Setup {
        let network = InMemoryDatagramNetwork()
        let hosts = Hosts()
        return DatagramContract.Setup(
            near: DefectiveFabric(network.host("192.168.43.1"), at: "192.168.43.1", defect, hosts: hosts),
            far: DefectiveFabric(network.host("192.168.43.77"), at: "192.168.43.77", defect, hosts: hosts),
            nearAddress: "192.168.43.1", farAddress: "192.168.43.77", broadcastReachesFar: true, patience: 0.3
        )
    }

    private func assertViolates(
        _ clause: (DatagramContract.Setup) async throws -> Void, _ defect: Defect, _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await clause(setup(defect))
            XCTFail("契约没抓住：\(what)", file: file, line: line)
        } catch is ContractViolation {
        } catch {
            XCTFail("\(what)：应判违约，实际抛出 \(error)", file: file, line: line)
        }
    }

    /// 包装层自己不能改变行为：不带缺陷时全部条款照过。
    func testWrapperWithoutDefectsPassesEveryClause() async throws {
        for clause in DatagramContract.clauses {
            do {
                try await clause.run(setup(Defect()))
            } catch {
                XCTFail("条款「\(clause.name)」：\(error)")
            }
        }
    }

    func testCatchesWildcardSourceAddress() async {
        var defect = Defect()
        defect.rewrite = {
            DatagramPacket(data: $0.data, from: DatagramEndpoint(host: "0.0.0.0", port: $0.from.port))
        }
        await assertViolates(DatagramContract.unicastKeepsBoundariesAndSource, defect, "来源地址报成通配地址")
        await assertViolates(DatagramContract.replyReachesTheSender, defect, "来源地址报成通配地址，回信送不回去")
    }

    func testCatchesLostSourcePort() async {
        var defect = Defect()
        defect.rewrite = {
            DatagramPacket(data: $0.data, from: DatagramEndpoint(host: $0.from.host, port: 0))
        }
        await assertViolates(DatagramContract.unicastKeepsBoundariesAndSource, defect, "来源端口丢了")
        await assertViolates(DatagramContract.replyReachesTheSender, defect, "来源端口丢了，回信送不回去")
    }

    func testCatchesCoalescedDatagrams() async {
        var defect = Defect()
        defect.coalesces = true
        await assertViolates(DatagramContract.unicastKeepsBoundariesAndSource, defect, "相邻的报被粘成一个")
    }

    func testCatchesTruncatedDatagrams() async {
        var defect = Defect()
        defect.rewrite = { DatagramPacket(data: $0.data.prefix(1024), from: $0.from) }
        await assertViolates(DatagramContract.unicastKeepsBoundariesAndSource, defect, "接收缓冲太小，大报被截断")
    }

    func testCatchesUnreportedEphemeralPort() async {
        var defect = Defect()
        defect.reportsPortZero = true
        await assertViolates(DatagramContract.portZeroGetsAnEphemeralPort, defect, "端口给 0 时 localPort 仍报 0")
    }

    func testCatchesSilentRebinding() async {
        var defect = Defect()
        defect.allowsRebinding = true
        await assertViolates(DatagramContract.busyPortCannotBeBoundUntilClosed, defect, "占着的端口被第二个套接字绑走")
    }

    func testCatchesPortHeldAfterClose() async {
        var defect = Defect()
        defect.keepsPortAfterClose = true
        await assertViolates(DatagramContract.busyPortCannotBeBoundUntilClosed, defect, "close 返回时端口还没放")
    }

    func testCatchesStreamThatOutlivesClose() async {
        var defect = Defect()
        defect.streamSurvivesClose = true
        await assertViolates(DatagramContract.closeIsFinalAndRepeatable, defect, "close 之后接收流不结束")
    }

    func testCatchesSendAfterClose() async {
        var defect = Defect()
        defect.sendsAfterClose = true
        await assertViolates(DatagramContract.closeIsFinalAndRepeatable, defect, "close 之后 send 悄悄成功")
    }

    func testCatchesFailureWhenNobodyListens() async {
        var defect = Defect()
        defect.failsWhenNobodyListens = true
        await assertViolates(DatagramContract.sendingToNobodyIsHarmless, defect, "发给没人收的端口时报错")
    }

    func testCatchesSwallowedInvalidDestination() async {
        var defect = Defect()
        defect.swallowsInvalidDestinations = true
        await assertViolates(DatagramContract.rejectsInvalidDestination, defect, "目的地址不合法时悄悄丢掉")
    }

    func testCatchesBroadcastWithoutPermission() async {
        var defect = Defect()
        defect.alwaysAllowsBroadcast = true
        await assertViolates(DatagramContract.broadcastNeedsPermission, defect, "没开广播也能发广播")
    }

    func testCatchesBroadcastThatNeverArrives() async {
        var defect = Defect()
        defect.dropsBroadcast = true
        await assertViolates(DatagramContract.broadcastNeedsPermission, defect, "开了广播、发了不报错，对端却收不到")
    }

    func testCatchesSiblingClosedAlongside() async {
        var defect = Defect()
        defect.closesSiblings = true
        await assertViolates(DatagramContract.socketsAreIndependent, defect, "关掉一个套接字，其余的跟着关")
    }
}
