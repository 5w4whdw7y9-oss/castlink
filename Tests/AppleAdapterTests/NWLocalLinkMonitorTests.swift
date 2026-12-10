#if canImport(Network)
import AppleNetworking
import CastLinkPorts
import Foundation
import PortContracts
import SystemRuntime
import XCTest

/// `NWLocalLinkMonitor`：`LocalLinkMonitor` 接上系统的路径通知。通断的规矩在 `LocalLinkMonitorTests` 里用
/// 虚拟时钟验过了；这里验的是接在真系统上的那几样——构造完就有准的读数、有本地网络就是通、停得掉。
final class NWLocalLinkMonitorTests: XCTestCase {
    private final class Notes: DiagnosticNotes, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [DiagnosticNote] = []

        func record(_ note: DiagnosticNote) { lock.withLock { recorded.append(note) } }

        func topics() -> [String] { lock.withLock { recorded.map(\.topic) } }

        func first(_ topic: String) -> DiagnosticNote? {
            lock.withLock { recorded.first { $0.topic == topic } }
        }
    }

    private func make(notes: Notes? = nil) -> NWLocalLinkMonitor {
        NWLocalLinkMonitor(addresses: SystemLocalAddresses(), clock: SystemClock(), notes: notes)
    }

    private var machineHasALocalNetwork: Bool {
        !LocalLinkMonitor.localNetworks(in: SystemLocalAddresses().currentAddresses()).isEmpty
    }

    /// 控制器在点开始的那一刻读它，所以不能像 `NWConnectivityMonitor` 那样「第一条系统通知到之前读到 down」。
    func testTheSnapshotIsRightAsSoonAsItIsBuilt() throws {
        try XCTSkipUnless(machineHasALocalNetwork, "本机没有连着本地网络")
        let notes = Notes()
        let monitor = make(notes: notes)
        defer { monitor.stop() }
        XCTAssertEqual(monitor.current(), .up)
        XCTAssertEqual(notes.first("link.local")?["state"], "present")
    }

    func testTheSystemPathIsNotedOnceItIsKnown() async throws {
        let notes = Notes()
        let monitor = make(notes: notes)
        defer { monitor.stop() }
        let deadline = Date().addingTimeInterval(3)
        while notes.first("link.path") == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let path = try XCTUnwrap(notes.first("link.path"), "3 秒里系统没有给出第一条路径")
        XCTAssertNotNil(path["status"])
        XCTAssertNotNil(path["uses"])
    }

    func testMeetsTheSharedContract() async throws {
        let setup = ConnectivityMonitorContract.Setup(patience: 3) {
            let monitor = NWLocalLinkMonitor(addresses: SystemLocalAddresses(), clock: SystemClock())
            return ConnectivityMonitorContract.Subject(monitor: monitor, stop: { monitor.stop() })
        }
        var verified = 0
        for clause in ConnectivityMonitorContract.clauses {
            do {
                try await clause.run(setup)
                verified += 1
            } catch is ContractNotApplicable {
                continue
            } catch {
                XCTFail("条款「\(clause.name)」：\(error)")
            }
        }
        XCTAssertEqual(verified, 3, "不用改链路状态就能验的条款有 3 条")
    }

    /// 用例给定的本机地址（不读真网卡）。
    private final class GivenAddresses: LocalAddressProvider, @unchecked Sendable {
        private let addresses: [LocalAddress]
        init(_ addresses: [LocalAddress]) { self.addresses = addresses }
        func currentAddresses() -> [LocalAddress] { addresses }
    }

    /// 「这一次投屏看哪块网卡」的那几句都转给了里面那一个。漏转一句编译照过——协议给的默认实现是「什么都
    /// 不做」——真手机上那一句就不算数了，Linux 上的用例（直接对着 `LocalLinkMonitor`）看不出来。
    func testTheWordsAboutWhichNetworkTheCastUsesReachTheInnerMonitor() {
        let carWiFi = LocalAddress(interfaceName: "en0", address: "192.168.43.230", prefixLength: 24)
        let monitor = NWLocalLinkMonitor(addresses: GivenAddresses([carWiFi]), clock: SystemClock())
        defer { monitor.stop() }
        XCTAssertEqual(monitor.current(), .up)

        monitor.castAwaitsNewNetwork()
        XCTAssertEqual(monitor.current(), .down, "等新网络：此刻连着的不算")
        let elsewhere = TransportEndpoint(host: "192.0.2.10", port: 10930)
        XCTAssertFalse(monitor.castFoundItsReceiverOnThePresentNetwork(elsewhere), "不在现在的网段里")
        XCTAssertEqual(monitor.current(), .down)
        let car = TransportEndpoint(host: "192.168.43.1", port: 10930)
        XCTAssertTrue(monitor.castFoundItsReceiverOnThePresentNetwork(car), "要找的那一台就在现在连着的网上")
        XCTAssertEqual(monitor.current(), .up)

        monitor.castAwaitsNewNetwork()
        XCTAssertEqual(monitor.current(), .down)
        XCTAssertTrue(monitor.castNetworkIsInPlace(), "手机连进来了：网络到位")
        XCTAssertEqual(monitor.current(), .up)

        monitor.castAwaitsNewNetwork()
        XCTAssertEqual(monitor.current(), .down)
        monitor.castUses(nil)
        XCTAssertEqual(monitor.current(), .up, "放开：哪一块本地网卡都算")
    }

    func testStopEndsTheEventStream() async throws {
        let monitor = make()
        monitor.stop()
        let ended = Task { () -> Bool in
            for await _ in monitor.events {}
            return true
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            ended.cancel()
        }
        defer { timer.cancel() }
        let finished = await ended.value
        XCTAssertTrue(finished && !ended.isCancelled, "stop() 之后 2 秒事件流仍未结束")
    }
}
#endif
