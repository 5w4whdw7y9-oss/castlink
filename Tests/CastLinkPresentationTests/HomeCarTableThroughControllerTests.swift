import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import EasyConnSink
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 首页那张车机表从头串到尾：虚拟钟 → 真的控制器（真的宿，对着仿真里的车机和服务目录）→ 界面记着的先后 →
/// 画出来的那张表。
///
/// 每一层自己的规矩各有各的用例（清单怎么拼在 `CarListInControllerTests`，那张表每一组写什么在
/// `CarTableTests`——那里的清单是现摆的）。这里看的是连起来之后人眼前的样子：两台用过的车，哪一行在上、每一步
/// 那一句是什么、按钮点不点得了。字照界面上的原文钉。
///
/// 界面的替身（`HomeCarTableScreen`）和真的界面一个做法：订着控制器那条快照流，每到一份就照它更新记着的先后、
/// 画一遍表；蓝牙那一头此刻说的两样（听到没有、能不能用）在这里由用例给——听车机的那一圈接上之后的样子在
/// `HomeCarTableWhileListeningTests`。
final class HomeCarTableThroughControllerTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let services = [
        ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp")),
        ServiceInstanceID(name: "EasyConn (2)", type: ServiceType("_EasyConn._tcp")),
    ]
    private static let atHome = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
    /// 没搜到的那一段下面只说一遍的那一句（蓝牙用得上时）。
    private static let hint = "请在车机上打开投屏应用，并让手机靠近车机。"

    private struct Car: Sendable {
        let identity: VirtualCarIdentity
        let address: String
        let service: ServiceInstanceID
        /// 手机连着它的热点时拿到的地址。
        let phoneOnItsNetwork: LocalAddress

        var peer: DiscoveredPeer {
            DiscoveredPeer(
                id: "\(address):10930", name: identity.name,
                sinkID: HomeCarTableThroughControllerTests.easyConn, identity: identity.announcedHUID)
        }
    }

    private static let wagon = Car(
        identity: .wagon, address: "192.168.43.77", service: services[0],
        phoneOnItsNetwork: LocalAddress(interfaceName: "en0", address: "192.168.43.20", prefixLength: 24))
    private static let camper = Car(
        identity: .camper, address: "192.168.50.77", service: services[1],
        phoneOnItsNetwork: LocalAddress(interfaceName: "en0", address: "192.168.50.20", prefixLength: 24))

    /// 一开始出一个带协商尺寸的关键帧，之后不再出帧，直到被叫停才结束。
    private final class SteadySource: ProjectionSource, @unchecked Sendable {
        let id = SourceID("synthetic.steady")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: false)
        private let lock = NSLock()
        private var continuation: AsyncStream<MediaFrame>.Continuation?

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            let (stream, continuation) = AsyncStream<MediaFrame>.makeStream()
            lock.withLock { self.continuation = continuation }
            let keyframe = SyntheticH264.keyframe(
                displayWidth: prefer.width, displayHeight: prefer.height, payload: Data([0x01]))
            continuation.yield(
                .video(VideoFrame(codec: .h264, annexB: keyframe, ptsNanos: 0, keyframe: true)))
            return stream
        }

        func inject(_ event: InputEvent) async {}

        func stop() async {
            lock.withLock { continuation }?.finish()
        }
    }

    private struct Stage: Sendable {
        let clock = VirtualClock()
        let directory = InMemoryServiceDirectory()
        let addresses: VirtualLocalAddresses
        let runtime: RuntimeEnv
        let controller: CastController
        let screen: HomeCarTableScreen

        /// 用过两台：旅行车是上次用的那一台，宽屏车机是更早用过的；两台的「自动连接」都开着（默认）。
        init(phoneAt: [LocalAddress]) {
            let store = InMemoryKeyValueStore()
            let wagon = HomeCarTableThroughControllerTests.wagon
            let camper = HomeCarTableThroughControllerTests.camper
            RememberedCars(store: store).used(wagon.peer, at: Date(timeIntervalSince1970: 1_799_000_000))
            RememberedCars(store: store).used(camper.peer, at: Date(timeIntervalSince1970: 1_799_900_000))
            ReceiverMemory(store: store).remember(camper.peer)
            addresses = VirtualLocalAddresses(phoneAt)
            runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                serviceBrowser: directory, videoEncoders: SyntheticVideoEncoderFactory())
            let sink = EasyConnReverseSink(
                handshakeTimeoutNanos: 1_000_000 * 1_000_000_000, audioCushion: nil, inviteStepTimeout: nil)
            var environment = CastEnvironment(
                runtime: runtime, sinks: [sink],
                sources: [SourceOption(id: SourceID("synthetic.steady")) { SteadySource() }], store: store,
                localAddresses: addresses)
            environment.carListProtocols = [sink.id]
            environment.wallClock = { Date(timeIntervalSince1970: 1_800_000_000) }
            controller = CastController(environment)
            screen = HomeCarTableScreen(controller.snapshots, receiverProtocol: sink.id)
        }

        func id(of car: Car) -> String { ReceiverInterfaceSize.key(for: car.peer) }

        /// 车机上电（它的邀请口听着，握手里报的编号是成套的那一份）。
        func powerOn(_ car: Car) {
            VirtualEasyConnCar(
                inviteEndpoint: TransportEndpoint(host: car.address, port: 10930), width: 1908, height: 672,
                pullCount: 50, enforceFirstFrameCheck: true, reconnectable: true,
                reportedHUID: car.identity.serial
            ).start(env: runtime)
        }

        func announce(_ car: Car) {
            directory.publish(
                ServiceInstance(
                    id: car.service, addresses: [car.address], port: 49850,
                    txt: car.identity.announcement()))
        }

        func withdraw(_ car: Car) { directory.withdraw(car.service) }

        /// 这台车此刻在清单里是不是搜到着（网络上）。
        func isFound(_ car: Car) async -> Bool {
            let wanted = id(of: car)
            return await controller.snapshot.cars.contains { $0.id == wanted && $0.found == .network }
        }

        func phoneMoves(to addresses: [LocalAddress]) async {
            self.addresses.set(addresses)
            await controller.refreshLocalAddresses()
        }

        /// 网络那一路找满一个窗口。
        func searchTheNetworkOut(file: StaticString = #filePath, line: UInt = #line) async throws {
            let controller = self.controller
            clock.advance(by: CastController.networkSearchWindow)
            try await waitUntil("网络那一路找满了", file: file, line: line) {
                await controller.snapshot.carSearch.network.hasCompletedAWindow
            }
        }

        /// 界面追上了控制器之后画的那一张：它最近画的那一张是照控制器此刻的清单、两路的说法和投屏的情形画的。
        func table(file: StaticString = #filePath, line: UInt = #line) async throws -> [String] {
            let (controller, screen) = (self.controller, self.screen)
            try await waitUntil("界面追上了控制器", file: file, line: line) {
                // 每看一眼都重新问控制器：等的这当中它又发了一份的话，拿早先问到的那一份去比就永远对不上了。
                let asked = await controller.snapshot
                guard let drawn = screen.drawnFrom else { return false }
                return drawn.cars == asked.cars && drawn.carSearch == asked.carSearch
                    && drawn.session == asked.session && drawn.lastEnding == asked.lastEnding
            }
            return screen.table
        }

        func close() async {
            await controller.applicationDidEnterBackground()
            screen.close()
        }
    }

    /// 一行里只留名字和那一句。
    private static func says(_ line: String) -> String {
        line.split(separator: "｜", omittingEmptySubsequences: false).prefix(2).joined(separator: "｜")
    }

    /// 两台用过的车，今天开的不是上次用的那一台，它的「自动连接」关着。行只在「搜到 ↔ 没搜到」变的时候挪；
    /// 「未发现」要两路都找满才说，怎么办只在最后一行下面说一遍；搜到的那一台开关关着就不自己投，点了才投；
    /// 投着的时候另一台留在表里、按钮灰着；投出了画面，「上次连接」换到它那一行。
    func testTheTableThroughADriveInACarWhoseAutoConnectIsOff() async throws {
        let wagon = Self.wagon
        let stage = Stage(phoneAt: [Self.atHome])
        stage.powerOn(wagon)
        await stage.controller.setCarAutoConnect(false, for: stage.id(of: wagon))
        await stage.controller.startDiscovery()

        // 刚打开：上次用的在前。两路还没找满，不说「未发现」。
        let justOpened = [
            "旅行车｜上次连接｜灰｜无图标｜开始投屏｜",
            "宽屏车机｜未在投屏｜灰｜无图标｜开始投屏｜",
        ]
        var table = try await stage.table()
        XCTAssertEqual(table, justOpened)
        // 网络那一路找满了，蓝牙还没听满一段：照旧不说。
        try await stage.searchTheNetworkOut()
        table = try await stage.table()
        XCTAssertEqual(table, justOpened)
        // 蓝牙听满一段、一台都没听到：这才说「未发现」；怎么办只在最后一行下面说一遍。
        stage.screen.bluetoothSays(.notHeard(stillListening: true))
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "旅行车｜上次连接 · 未发现｜灰｜无图标｜开始投屏｜",
                "宽屏车机｜未发现｜灰｜无图标｜开始投屏｜" + Self.hint,
            ])

        // 上了宽屏车机：手机连上它的热点，它的投屏应用还没开。换了网络，从头数——旅行车那一句退回去；行不动。
        // 手机就在它的网络上：没露面，「开始投屏」也点得了。
        await stage.phoneMoves(to: [wagon.phoneOnItsNetwork])
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "旅行车｜上次连接｜灰｜无图标｜开始投屏｜",
                "宽屏车机｜已连接车机热点，未发现车机｜灰｜无图标｜开始投屏｜请在车机上打开投屏应用。",
            ])

        // 它在网络上露面了：挪到上面，绿点、Wi‑Fi 图标。它的「自动连接」关着，不自己投。
        stage.announce(wagon)
        try await waitUntil("宽屏车机搜到了") { await stage.isFound(wagon) }
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "宽屏车机｜未在投屏｜绿点｜Wi‑Fi｜开始投屏｜",
                "旅行车｜上次连接｜灰｜无图标｜开始投屏｜",
            ])
        let listed = await stage.controller.snapshot
        XCTAssertNil(listed.session, "「自动连接」关着：不自己投")
        // 在这个网络上找满了：旅行车才又是「未发现」；行不动。
        try await stage.searchTheNetworkOut()
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "宽屏车机｜未在投屏｜绿点｜Wi‑Fi｜开始投屏｜",
                "旅行车｜上次连接 · 未发现｜灰｜无图标｜开始投屏｜" + Self.hint,
            ])

        // 点它：投着的那一行 Wi‑Fi 点亮、按钮是停止；另一台留在表里、按钮灰着，不说「未发现」。投出了画面，
        // 「上次连接」不再是旅行车的。
        stage.screen.bluetoothSays(.none)
        await stage.controller.cast(toCar: stage.id(of: wagon))
        try await waitUntil("出画面了") {
            if case .streaming? = await stage.controller.snapshot.session?.phase { return true }
            return false
        }
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "宽屏车机｜正在投屏 · 1904 × 672 · 60 帧/秒｜绿点｜Wi‑Fi亮｜停止投屏｜",
                "旅行车｜未在投屏｜灰｜无图标｜开始投屏（灰）｜",
            ])

        // 点了停止：上次用的是它了；另一台的按钮回来，「未发现」要再找满才说。
        await stage.controller.stopCasting()
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "宽屏车机｜上次连接｜绿点｜Wi‑Fi｜开始投屏｜",
                "旅行车｜未在投屏｜灰｜无图标｜开始投屏｜",
            ])
        try await stage.searchTheNetworkOut()
        stage.screen.bluetoothSays(.notHeard(stillListening: true))
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "宽屏车机｜上次连接｜绿点｜Wi‑Fi｜开始投屏｜",
                "旅行车｜未发现｜灰｜无图标｜开始投屏｜" + Self.hint,
            ])

        // 车机断电、人回到家，两路又找满：两台都没搜到，各说各的。刚停过的那一台排在哪一段这里不钉。
        stage.withdraw(wagon)
        try await waitUntil("宽屏车机撤了") { !(await stage.isFound(wagon)) }
        await stage.phoneMoves(to: [Self.atHome])
        try await stage.searchTheNetworkOut()
        table = try await stage.table()
        XCTAssertEqual(Set(table.map(Self.says)), ["宽屏车机｜上次连接 · 未发现", "旅行车｜未发现"])
        XCTAssertEqual(table.filter { $0.hasSuffix(Self.hint) }.count, 1, "怎么办只说一遍：\(table)")
        XCTAssertTrue(table.allSatisfy { $0.contains("｜灰｜无图标｜开始投屏｜") }, "\(table)")
        await stage.close()
    }

    /// 两台用过的车，今天开的不是上次用的那一台，它的「自动连接」开着：它在网络上一露面就自己投上，没人点。
    /// 投着的时候另一台留在表里、按钮灰着；点了停止，「上次连接」换到它那一行。
    func testACarUsedBeforeThatIsNotTheLastOneUsedIsCastToAsSoonAsItShowsUp() async throws {
        let wagon = Self.wagon
        let stage = Stage(phoneAt: [wagon.phoneOnItsNetwork])
        stage.powerOn(wagon)
        await stage.controller.startDiscovery()
        var table = try await stage.table()
        XCTAssertEqual(table.map(Self.says), ["旅行车｜上次连接", "宽屏车机｜已连接车机热点，未发现车机"])

        stage.announce(wagon)
        try await waitUntil("它露面了：自己投上、出画面了") {
            if case .streaming? = await stage.controller.snapshot.session?.phase { return true }
            return false
        }
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "宽屏车机｜正在投屏 · 1904 × 672 · 60 帧/秒｜绿点｜Wi‑Fi亮｜停止投屏｜",
                "旅行车｜未在投屏｜灰｜无图标｜开始投屏（灰）｜",
            ])

        await stage.controller.stopCasting()
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "宽屏车机｜上次连接｜绿点｜Wi‑Fi｜开始投屏｜",
                "旅行车｜未在投屏｜灰｜无图标｜开始投屏｜",
            ])
        await stage.close()
    }

    /// 手机的蓝牙关着：上次用的那一台那一句带上「蓝牙已关闭」，别的行不带。没允许 App 用：表里不说，表下面
    /// 单独一行、带箭头。两种时候网络那一路找满了就说得了「未发现」（不等蓝牙），下面不添怎么办的那一句。
    /// 蓝牙又能用了：没听满一段之前不说。
    func testTheTableWhileBluetoothIsOffOrNotAllowed() async throws {
        let stage = Stage(phoneAt: [Self.atHome])
        await stage.controller.startDiscovery()
        stage.screen.bluetoothIs(.off)
        var table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "旅行车｜上次连接 · 蓝牙已关闭｜灰｜无图标｜开始投屏｜",
                "宽屏车机｜未在投屏｜灰｜无图标｜开始投屏｜",
            ])
        try await stage.searchTheNetworkOut()
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "旅行车｜上次连接 · 蓝牙已关闭｜灰｜无图标｜开始投屏｜",
                "宽屏车机｜未发现｜灰｜无图标｜开始投屏｜",
            ])
        stage.screen.bluetoothIs(.notAllowed)
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "旅行车｜上次连接 · 未发现｜灰｜无图标｜开始投屏｜",
                "宽屏车机｜未发现｜灰｜无图标｜开始投屏｜",
                "表下面｜未允许使用蓝牙｜带箭头",
            ])
        stage.screen.bluetoothIs(.usable)
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "旅行车｜上次连接｜灰｜无图标｜开始投屏｜",
                "宽屏车机｜未在投屏｜灰｜无图标｜开始投屏｜",
            ])
        await stage.close()
    }
}
