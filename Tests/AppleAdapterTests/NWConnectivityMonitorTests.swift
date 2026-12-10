#if canImport(Network)
import AppleNetworking
import CastLinkPorts
import Foundation
import PortContracts
import SystemRuntime
import XCTest

/// `NWConnectivityMonitor`：系统的路径监视器包成连通性端口。
final class NWConnectivityMonitorTests: XCTestCase {
    private struct NoEvent: Error {}

    /// 第一条事件（3 秒内）。
    private func firstEvent(_ monitor: NWConnectivityMonitor) async throws -> LinkConnectivity {
        let waiter = Task { () -> LinkConnectivity? in
            for await event in monitor.events { return event }
            return nil
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            waiter.cancel()
        }
        defer { timer.cancel() }
        guard let event = await waiter.value else { throw NoEvent() }
        return event
    }

    /// 监视器建好之后很快给出第一条事件，之后 `current()` 与它一致。
    func testFirstEventArrivesAndMatchesCurrent() async throws {
        let monitor = NWConnectivityMonitor()
        defer { monitor.stop() }
        let first = try await firstEvent(monitor)
        XCTAssertEqual(monitor.current(), first)
    }

    /// 这台机器有可用的局域网地址时，不限网卡的监视器应当报 up。
    func testReportsUpWhenTheMachineHasANetwork() async throws {
        try XCTSkipIf(SystemLocalAddresses().currentAddresses().isEmpty, "本机没有非回环的 IPv4 地址")
        let monitor = NWConnectivityMonitor()
        defer { monitor.stop() }
        let first = try await firstEvent(monitor)
        XCTAssertEqual(first, .up)
    }

    /// 只看蜂窝：Mac（和模拟器）没有蜂窝网卡，应当报 down。
    func testCellularOnlyIsDownWithoutACellularRadio() async throws {
        #if os(iOS) && !targetEnvironment(simulator)
        throw XCTSkip("真机有蜂窝网卡")
        #else
        let monitor = NWConnectivityMonitor(interface: .cellular)
        defer { monitor.stop() }
        let first = try await firstEvent(monitor)
        XCTAssertEqual(first, .down)
        XCTAssertEqual(monitor.current(), .down)
        #endif
    }

    /// 端口契约：每读一次 `events` 是一条独立的订阅、订阅后先收到当前状态、一个订阅者被取消不影响别的。
    /// 系统的路径监视器没法由测试来改链路状态，要改状态的那两条在这里不适用，由仿真实现去验。
    func testMeetsTheSharedContract() async throws {
        let setup = ConnectivityMonitorContract.Setup(patience: 3) {
            let monitor = NWConnectivityMonitor()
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

    func testStopEndsTheEventStream() async throws {
        let monitor = NWConnectivityMonitor()
        _ = try await firstEvent(monitor)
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
