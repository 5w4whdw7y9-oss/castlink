import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 「在车上蓝牙里听到过车机 → 关了蓝牙（或者不许 App 用了）→ 回到家再点上次用的那一台」这条路，拿真的连接器
/// 接上控制器、再照展示层画一遍。
///
/// 蓝牙一用不了，先前听到的当场作废：控制器点的那一下问「听不听得到车机」，答的是听不到——不先经蓝牙去取，带着
/// 存着的热点去连；等满没连上，说的是「未找到车机（蓝牙已关闭）」、只有「重试」，记录里 `ble=0`。
/// 原先听到的一直留着：控制器当车机就在旁边，等满之后说的是「手机没连上车机热点」那一类，还叫人去填热点。
final class BluetoothOffAfterHearingTheCarTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let car = DiscoveredPeer(
        id: "192.168.43.2:10930", name: "我的车", sinkID: easyConn, identity: "HU-0001")
    private static let atHome = LocalAddress(
        interfaceName: "en0", address: "192.168.1.50", prefixLength: 24)

    /// 一台用过、名下存着热点的车机，人在家（手机不在它的网络上）；控制器问的「听不听得到」「先取一遍」接在
    /// 真的连接器上（先取的那一回这里直接答没取到——要看的是问没问它）。
    private struct AtHome {
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let connector: BluetoothCarConnector
        let controller: CastController
        let asked = Counter()
        let saved: [String: CarWiFiSummary]

        init() async {
            let store = InMemoryKeyValueStore()
            let wifi = InMemoryCarWiFiStore()
            let key = ReceiverInterfaceSize.key(for: BluetoothOffAfterHearingTheCarTests.car)
            await wifi.save(networkName: "CarHotspot", password: "password123", for: key)
            saved = [key: CarWiFiSummary(networkName: "CarHotspot", hasPassword: true)]
            ReceiverMemory(store: store).remember(BluetoothOffAfterHearingTheCarTests.car)
            ReceiverMemory(store: store).rememberAddress(of: BluetoothOffAfterHearingTheCarTests.car)
            let connector = BluetoothCarConnector(
                makeScript: { _ in nil }, openLink: { _, _ in nil }, cast: { _, _ in .notTaken },
                stopCast: {}, notes: notes, clock: clock)
            self.connector = connector
            let source = PassiveSource()
            var env = CastEnvironment(
                runtime: RuntimeEnv(
                    clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes),
                sinks: [QuietSink(id: BluetoothOffAfterHearingTheCarTests.easyConn)],
                sources: [SourceOption(id: source.id) { _ in source }],
                store: store,
                localAddresses: StaticAddresses([BluetoothOffAfterHearingTheCarTests.atHome]))
            env.carWiFi = wifi
            env.allowsBluetoothCast = true
            env.hotspotFlow = HotspotFlow(
                applies: { _ in true },
                hasSavedHotspot: { _ in true },
                askCar: nil,
                savedHotspot: { _ in CarWiFiCredentials(networkName: "CarHotspot", password: "password123") },
                askCarAndWait: { [asked] in
                    asked.add()
                    return .failed(.timedOut)
                },
                carIsHeard: { connector.hearsACar })
            controller = CastController(env)
            await controller.startDiscovery()
        }

        /// 点上次用的那一台的「开始投屏」，等满，等到这一次收场。
        func tapAndWaitItOut() async throws -> CastSnapshot {
            let before = clock.scheduledCount
            await controller.castToLastReceiverJoiningItsHotspot()
            let armed = await clock.newTimer(since: before, lasting: .seconds(20))
            XCTAssertTrue(armed, "前提：带着热点去连、等车机的那只闹钟挂上了")
            clock.advance(by: .seconds(20))
            try await waitUntil("这一次收场了") { [controller] in
                let snapshot = await controller.snapshot
                return snapshot.session == nil && snapshot.lastFailure != nil
            }
            return await controller.snapshot
        }

        /// 首页车机那几组，照连接器此刻说的两样画。
        func home(_ snapshot: CastSnapshot) async -> BluetoothCarHome {
            var connection = BluetoothCarConnection.none
            for await now in connector.connections() {
                connection = now
                break
            }
            var bluetooth: BluetoothAvailability?
            for await now in connector.availabilities() {
                bluetooth = now
                break
            }
            let chinese = CastPresentation(copy: .chineseSimplified)
            let home = chinese.castHome(
                snapshot, receiverProtocol: BluetoothOffAfterHearingTheCarTests.easyConn,
                manualProtocols: [], savedWiFi: saved)
            return chinese.carsAtHome(
                connection, home: home, snapshot: snapshot, bluetooth: bluetooth, savedWiFi: saved)
        }

        var lastEnd: DiagnosticNote? { notes.notes(about: "cast.end").last }
    }

    func testAfterBluetoothGoesOffATapAtHomeEndsAsCarNotFoundAndSaysBluetoothIsOff() async throws {
        let words: [(BluetoothAvailability, String)] = [(.off, "蓝牙已关闭"), (.notAllowed, "未允许使用蓝牙")]
        for (unusable, word) in words {
            let world = await AtHome()
            // 在车上：蓝牙开着，听到了车机。
            world.connector.bluetoothIs(.usable)
            world.connector.heard(name: "我的车")
            XCTAssertTrue(world.connector.hearsACar)
            // 关了蓝牙（或者不许用了），回到家点上次用的那一台。
            world.connector.bluetoothIs(unusable)
            let snapshot = try await world.tapAndWaitItOut()

            XCTAssertEqual(world.asked.count, 0, "\(unusable)：听不到了，不先经蓝牙去取")
            XCTAssertEqual(snapshot.lastFailure?.reason, .carNotFound, "\(unusable)")
            XCTAssertEqual(world.lastEnd?["reason"], "carNotFound")
            XCTAssertEqual(world.lastEnd?["ble"], "0", "\(unusable)：这一次蓝牙里没听到车机")
            XCTAssertEqual(world.lastEnd?["lan"], "0")
            let shown = await world.home(snapshot)
            let card = try XCTUnwrap(shown.card)
            XCTAssertEqual(card.subtitle, "未找到车机（\(word)）")
            XCTAssertEqual(card.action, .retryJoin)
            XCTAssertNil(card.fillsHotspotFor, "只有「重试」")
        }
    }

    /// 对照：蓝牙还开着、听到着的时候点——车机就在旁边，先经蓝牙去取（这里没取到），带着存着的去连没连上，
    /// 说的不是「未找到车机」，记录里 `ble=1`。上面那一条和它只差「蓝牙用不了了」这一下。
    func testWhileTheCarIsStillHeardTheSameTapIsNotCarNotFound() async throws {
        let world = await AtHome()
        world.connector.bluetoothIs(.usable)
        world.connector.heard(name: "我的车")
        let snapshot = try await world.tapAndWaitItOut()

        XCTAssertEqual(world.asked.count, 1, "听得到：先经蓝牙取一遍")
        XCTAssertNotNil(snapshot.lastFailure)
        XCTAssertNotEqual(snapshot.lastFailure?.reason, .carNotFound)
        XCTAssertEqual(world.lastEnd?["ble"], "1")
        let shown = await world.home(snapshot)
        let lines = ([shown.card?.subtitle] + shown.rows.map { Optional($0.subtitle) }).compactMap { $0 }
        XCTAssertFalse(lines.isEmpty, "前提：首页上有它那一行")
        XCTAssertFalse(lines.contains { $0.contains("未找到车机") }, "\(lines)")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class QuietSink: ProjectionSink, @unchecked Sendable {
    let id: SinkID
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 720, maxFPS: 60, wantsAudio: true, sendsInput: true)

    init(id: SinkID) { self.id = id }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        AsyncStream { _ in }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        throw TransportError.refused
    }
}

private final class PassiveSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("carplay.same-device")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: true)
    var holdsSinkUntilWiFiReady: Bool { true }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { _ in }
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

private struct StaticAddresses: LocalAddressProvider {
    let list: [LocalAddress]
    init(_ list: [LocalAddress]) { self.list = list }
    func currentAddresses() -> [LocalAddress] { list }
}
