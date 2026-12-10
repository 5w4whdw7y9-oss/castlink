import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 正投着的时候判通断只看这一次投屏走的那块网卡（实车上出过）：手机开着
/// 个人热点、同时连着车机的热点投着，Wi‑Fi 掉了——网桥还带着地址，哪一块都算的话控制器不进「等网络回来」，
/// 22 秒把重连的次数用完就断了。这里连通性用的是真的 `LocalLinkMonitor`（App 里就是它），网卡是脚本化的。
final class CastControllerCastInterfaceTests: XCTestCase {
    private static let wifi = LocalAddress(interfaceName: "en0", address: "192.168.43.230", prefixLength: 24)
    private static let hotspot = LocalAddress(
        interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)

    private struct Rig: Sendable {
        let addresses = VirtualLocalAddresses([CastControllerCastInterfaceTests.wifi, hotspot])
        let world: World
        let monitor: LocalLinkMonitor
        let sink = HeldSink()
        let controller: CastController

        init() {
            let clock = VirtualClock()
            let notes = RecordingNotes()
            let monitor = LocalLinkMonitor(addresses: addresses, clock: clock, notes: notes)
            self.monitor = monitor
            world = World(clock: clock, notes: notes, connectivity: monitor)
            controller = CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store))
        }

        /// 投到车机的地址上（手填的那条路：接收端的标识就是「地址:端口」），出一帧画面。
        func castUntilPicture(toHost host: String = "192.168.43.1") async throws {
            try await controller.cast(toHost: host, port: 10930, via: HeldSink.sinkID)
            let (controller, world) = (self.controller, self.world)
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFirstPicture(0)
            try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        }

        /// 认定了哪块网卡、放开了（`link.scope` 的 `via`），按先后。
        var scopes: [String] { world.notes.notes(about: "link.scope").compactMap { $0["via"] } }
    }

    /// Wi‑Fi 掉了、个人热点还开着：2.5 秒后控制器在「等网络回来」，不是连着重连把次数用完；过了 47 秒 Wi‑Fi
    /// 回来接着投，这一次投屏没有结束过。投完了放开，下一次投屏之前又是哪一块都算。
    func testAWiFiDropWithThePersonalHotspotOnIsSeenAsALinkLoss() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        try await rig.castUntilPicture()
        XCTAssertEqual(rig.scopes, ["en0"])
        let (controller, sink, clock) = (rig.controller, rig.sink, rig.world.clock)

        rig.addresses.set([Self.hotspot])
        rig.monitor.recheck()
        clock.advance(by: .milliseconds(2500))
        try await waitUntil("在等网络回来") {
            guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        clock.advance(by: .seconds(44))
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(sink.connectsBegun, 1, "等网络的时候不去连：重连的次数一次没用")
        let waiting = await controller.snapshot
        XCTAssertEqual(waiting.session?.phase, .waitingForLink)

        rig.addresses.set([Self.wifi, Self.hotspot])
        rig.monitor.recheck()
        try await waitUntil("网络回来：重新连上了") { sink.connects == 2 }
        try await waitUntil("接着投") { isStreaming(await controller.snapshot) }
        XCTAssertTrue(rig.world.notes.notes(about: "cast.end").isEmpty, "这一次投屏没有结束过")

        await controller.stopCasting()
        XCTAssertEqual(rig.scopes, ["en0", "any"])
        rig.addresses.set([Self.hotspot])
        clock.advance(by: .seconds(10))
        XCTAssertEqual(rig.monitor.current(), .up, "没有在投的：网桥算数")
    }

    /// 这一次投屏自己结束的（内容源结束了）也放开。
    func testACastThatEndsOnItsOwnAlsoReleasesTheInterface() async throws {
        let rig = Rig()
        defer { rig.monitor.stop() }
        try await rig.castUntilPicture()
        let controller = rig.controller
        rig.world.captures.latestCapture?.finish()
        try await waitUntil("这一次投屏结束了") { await controller.snapshot.session == nil }
        XCTAssertEqual(rig.scopes, ["en0", "any"])
    }
}
