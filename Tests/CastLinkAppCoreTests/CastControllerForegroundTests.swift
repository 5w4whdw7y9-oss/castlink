import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 包一层的接收端：数着「开始找」了几次（每订阅一次发现事件算一次），别的照里面那个。
private final class CountingDiscoverySink: ProjectionSink, @unchecked Sendable {
    private let inner: BreakableSink
    private let lock = NSLock()
    private var starts = 0

    init(_ inner: BreakableSink) { self.inner = inner }

    var id: SinkID { inner.id }
    var capabilities: SinkCapabilities { inner.capabilities }
    /// 发现被（重新）开始过几次。
    var discoveryStarts: Int { lock.withLock { starts } }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        lock.withLock { starts += 1 }
        return inner.peerEvents(env: env)
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        try await inner.connect(to: peer, env: env)
    }
}

/// App 回到前台时发现重不重来。重来会把首页的表清空再报一遍——正在投的那一行跟着消失再出现——所以发现
/// 本来就好好开着的时候不重来；因为进后台停过、或者出过问题的才重来。
final class CastControllerForegroundTests: XCTestCase {
    private struct Rig: Sendable {
        let world: World
        let sink: CountingDiscoverySink
        let addresses = VirtualLocalAddresses([])
        let controller: CastController

        init() {
            world = World()
            sink = CountingDiscoverySink(world.sink)
            controller = CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store,
                    localAddresses: addresses))
        }

        /// 开始找、车机宣告自己，等它出现在列表里。
        func discoverCar() async throws -> ReceiverRow {
            await controller.startDiscovery()
            world.announceCar()
            let controller = self.controller
            try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            return try unwrap(await controller.snapshot.receivers.rows.first)
        }
    }

    /// App 刚启动：界面先开始找，系统随后才报「到前台」。这一下不重来，表不清。
    func testTheForegroundNoticeRightAfterLaunchDoesNotRestartDiscovery() async throws {
        let rig = Rig()
        _ = try await rig.discoverCar()
        let wifi = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
        rig.addresses.set([wifi])

        await rig.controller.applicationWillEnterForeground()
        let snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.receivers.rows.count, 1, "表没有清")
        XCTAssertEqual(rig.sink.discoveryStarts, 1, "没有重新开始找")
        XCTAssertEqual(snapshot.localAddresses, [wifi], "本机地址照样重读")
    }

    /// 正投着的时候从后台回来：发现在后台一直开着，不重来；正在投的那一行一直在表里。
    func testComingBackWhileCastingDoesNotRestartDiscovery() async throws {
        let rig = Rig()
        rig.world.startCar()
        await rig.controller.cast(to: try await rig.discoverCar())
        try await waitUntil("开始出画面") { isStreaming(await rig.controller.snapshot) }

        await rig.controller.applicationDidEnterBackground()
        let hotspot = LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
        rig.addresses.set([hotspot])
        await rig.controller.applicationWillEnterForeground()
        let snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.receivers.rows.count, 1, "正在投的那一行没有从表里消失")
        XCTAssertEqual(rig.sink.discoveryStarts, 1)
        XCTAssertEqual(snapshot.localAddresses, [hotspot], "本机地址照样重读")

        // 发现真的还开着：车机改了名字，列表跟着变。
        rig.world.directory.publish(
            ServiceInstance(
                id: carServiceID, addresses: ["192.168.43.77"], port: 49850,
                txt: ["ec_name": "宽屏车机（已改名）", "port": "10930", "huid": "HU-0001"]))
        try await waitUntil("列表更新了名字") {
            await rig.controller.snapshot.receivers.rows.first?.peer.name == "宽屏车机（已改名）"
        }
        await rig.controller.stopCasting()
    }

    /// 没在投的时候进后台，发现停了：回来要重来。
    func testComingBackWhenIdleRestartsDiscovery() async throws {
        let rig = Rig()
        _ = try await rig.discoverCar()
        await rig.controller.applicationDidEnterBackground()
        let world = rig.world
        try await waitUntil("退到后台：浏览停了") { world.directory.activeBrowseCount == 0 }

        await rig.controller.applicationWillEnterForeground()
        try await waitUntil("回到前台：重新找，车机重新列出") {
            let listed = await rig.controller.snapshot.receivers.rows.count == 1
            return listed && world.directory.activeBrowseCount == 1
        }
        XCTAssertEqual(rig.sink.discoveryStarts, 2)
    }

    /// 发现出过问题（没有本地网络权限）：哪怕没进过后台，报「到前台」时也重来——用户可能刚去设置里开了权限。
    func testDiscoveryThatHadAProblemIsRestartedEvenWithoutABackgroundTrip() async throws {
        let rig = Rig()
        rig.world.directory.denyPermission()
        await rig.controller.startDiscovery()
        try await waitUntil("发现报了没有权限") {
            await rig.controller.snapshot.receivers.issues[rig.sink.id] == .localNetworkPermissionDenied
        }

        rig.world.directory.grantPermission()
        rig.world.announceCar()
        await rig.controller.applicationWillEnterForeground()
        try await waitUntil("重新找到了车机，问题清掉了") {
            let snapshot = await rig.controller.snapshot
            return snapshot.receivers.rows.count == 1 && snapshot.receivers.issues.isEmpty
        }
        XCTAssertEqual(rig.sink.discoveryStarts, 2)
    }

    /// 界面自己停过找（`stopDiscovery`）之后报「到前台」：照旧重新开始找。
    func testAfterTheInterfaceStoppedDiscoveryTheForegroundNoticeStartsItAgain() async throws {
        let rig = Rig()
        _ = try await rig.discoverCar()
        await rig.controller.stopDiscovery()
        await rig.controller.applicationWillEnterForeground()
        let world = rig.world
        try await waitUntil("又在找了") { world.directory.activeBrowseCount == 1 }
        XCTAssertEqual(rig.sink.discoveryStarts, 2)
    }
}
