import CarPlaySameDevice
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 用真实存取实现（`EasyConnEndpointMemory`、`CarPlayLastReportedWiFiStore`、`CarWiFiVault`）
/// 端到端验证全清与删除车机：若任意一头改了键名、摘要算法或真实热点库吞了删除失败，此处必红。
final class CarDataRealStoresIntegrationTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let carA = DiscoveredPeer(
        id: "192.168.43.2:10930", name: "车机甲", sinkID: easyConn, identity: "HU-REAL-A")
    private static let carB = DiscoveredPeer(
        id: "192.168.50.7:10930", name: "车机乙", sinkID: easyConn, identity: "HU-REAL-B")
    private static let hotspotA = "Car-Hotspot-A"
    private static let hotspotB = "Car-Hotspot-B"

    private func populateRealStores(_ store: InMemoryKeyValueStore, _ vault: CarWiFiVault) throws {
        let keyA = ReceiverInterfaceSize.key(for: Self.carA)
        let keyB = ReceiverInterfaceSize.key(for: Self.carB)
        ReceiverMemory(store: store).rememberFormat(.hd1080p30, of: Self.carB)
        ReceiverMemory(store: store).remember(Self.carA)
        ReceiverMemory(store: store).rememberAddress(of: Self.carA)
        try vault.save(networkName: Self.hotspotA, password: "password-a-123", for: keyA)
        try vault.save(networkName: Self.hotspotB, password: "password-b-123", for: keyB)
        EasyConnEndpointMemory(store: store).note(Self.carB.id)
        EasyConnEndpointMemory(store: store).note(Self.carA.id)
        let reported = CarPlayLastReportedWiFiStore(store: store)
        reported.rememberSubnet("192.168.50.65", for: Self.hotspotB)
        reported.rememberSubnet("192.168.43.65", for: Self.hotspotA)
        reported.remember(ssid: Self.hotspotA)
        store.set(Data("install-id".utf8), forKey: AppDataSchema.installIdentifierKey)
        store.set(Data([1]), forKey: "castlink.onboarded")
        store.set(Data("zh-Hans".utf8), forKey: "AppleLanguages")
    }

    /// 真实 `EasyConnEndpointMemory`、`CarPlayLastReportedWiFiStore`、`CarWiFiVault` 全清：
    /// 只留格式号、安装标识与系统键，其余全部清净。
    func testFullResetClearsAllRealStoresAndKeepsInstallIdentifierAndSystemKeys() async throws {
        let store = InMemoryKeyValueStore()
        let shelf = ToggleFailingShelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        try populateRealStores(store, vault)

        let outcome = await AppDataSchema.resetIfNeeded(store: store, carWiFi: vault)
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(EasyConnEndpointMemory(store: store).all, [])
        let reported = CarPlayLastReportedWiFiStore(store: store)
        XCTAssertFalse(reported.matches(ssid: Self.hotspotA))
        XCTAssertNil(reported.rememberedSubnet(for: Self.hotspotA))
        XCTAssertNil(reported.rememberedSubnet(for: Self.hotspotB))
        XCTAssertTrue(vault.summaries().isEmpty)
        XCTAssertNil(store.data(forKey: "castlink.onboarded"))
        XCTAssertEqual(store.data(forKey: AppDataSchema.installIdentifierKey), Data("install-id".utf8))
        XCTAssertEqual(store.data(forKey: "AppleLanguages"), Data("zh-Hans".utf8))
    }

    /// 经真实 `CastController.deleteCar` 删除车机甲（控制器把已知端点递给 `CarDataRegistry`）：
    /// 真实 `EasyConnEndpointMemory`、`CarPlayLastReportedWiFiStore`、`CarWiFiVault` 中车机甲零残留，车机乙完好。
    func testDeleteCarThroughControllerClearsRealEndpointAndWiFiStoresForDeletedCarOnly() async throws {
        let store = InMemoryKeyValueStore()
        let shelf = ToggleFailingShelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        let keyA = ReceiverInterfaceSize.key(for: Self.carA)
        let keyB = ReceiverInterfaceSize.key(for: Self.carB)
        try populateRealStores(store, vault)
        // 关闭自动连接，避免列表一出现就自动连上车机甲导致删车被正常拒删。
        CarAutoConnectStore(store: store).set(false, for: keyA)
        // 故意不在 `ReceiverMemory.recentAddresses` 里放甲的地址，靠控制器当前列表里的 `peer.id` 递给删除入口。
        store.set(nil, forKey: "castlink.recentAddresses")

        let sink = SimpleDiscoverySink(id: Self.easyConn, announcing: Self.carA)
        let source = DummyProjectionSource()
        var env = CastEnvironment(
            runtime: RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric()),
            sinks: [sink], sources: [SourceOption(id: source.id) { _ in source }], store: store)
        env.carWiFi = vault
        let controller = CastController(env)
        await controller.startDiscovery()
        for _ in 0..<20 {
            if await controller.snapshot.receivers.rows.count == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let listedCount = await controller.snapshot.receivers.rows.count
        XCTAssertEqual(listedCount, 1)

        let deleted = await controller.deleteCar(receiverKey: keyA)
        XCTAssertTrue(deleted)

        XCTAssertEqual(EasyConnEndpointMemory(store: store).all, [Self.carB.id], "只删甲的地址，留乙的地址")
        let reported = CarPlayLastReportedWiFiStore(store: store)
        XCTAssertFalse(reported.matches(ssid: Self.hotspotA))
        XCTAssertNil(reported.rememberedSubnet(for: Self.hotspotA))
        XCTAssertEqual(reported.rememberedSubnet(for: Self.hotspotB), "192.168.50")
        XCTAssertNil(try vault.credentials(for: keyA))
        XCTAssertEqual(try vault.credentials(for: keyB)?.networkName, Self.hotspotB)
    }

    /// 真实 `CarWiFiVault` 遇到钥匙串删除报错：
    /// 1. 全清不吞错、写新号 + 记待补清，二次启动不重清用户新改设置，三次恢复后补清干净；
    /// 2. 删除车机返回 false、其余数据不动。
    func testRealCarWiFiVaultDeleteFailuresAreNeverSwallowed() async throws {
        let store = InMemoryKeyValueStore()
        let shelf = ToggleFailingShelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        let keyA = ReceiverInterfaceSize.key(for: Self.carA)
        try vault.save(networkName: Self.hotspotA, password: "password-a-123", for: keyA)
        ReceiverMemory(store: store).remember(Self.carA)
        shelf.failsDeletes = true

        let first = await AppDataSchema.resetIfNeeded(store: store, carWiFi: vault)
        XCTAssertFalse(first.succeeded)
        XCTAssertEqual(first.failed, [.carWiFi])
        XCTAssertEqual(AppDataSchema.storedVersion(in: store), AppDataSchema.currentVersion)
        XCTAssertEqual(AppDataSchema.pendingRetries(in: store), [.carWiFi])
        XCTAssertNotNil(try vault.credentials(for: keyA))

        // 用户修改设置后再次启动，钥匙串仍报错：只补清 carWiFi，不重清设置。
        store.set(Data("user-setting".utf8), forKey: "castlink.settings")
        let second = await AppDataSchema.resetIfNeeded(store: store, carWiFi: vault)
        XCTAssertFalse(second.succeeded)
        XCTAssertEqual(store.data(forKey: "castlink.settings"), Data("user-setting".utf8))

        // 钥匙串恢复后再次启动：补清成功。
        shelf.failsDeletes = false
        let third = await AppDataSchema.resetIfNeeded(store: store, carWiFi: vault)
        XCTAssertTrue(third.succeeded)
        XCTAssertEqual(AppDataSchema.pendingRetries(in: store), [])
        XCTAssertNil(try vault.credentials(for: keyA))
        XCTAssertEqual(store.data(forKey: "castlink.settings"), Data("user-setting".utf8))

        // 删车机时真实 CarWiFiVault 删除抛错：返回 false、数据不动。
        let store2 = InMemoryKeyValueStore()
        let shelf2 = ToggleFailingShelf()
        let vault2 = CarWiFiVault(storage: shelf2.storage)
        try vault2.save(networkName: Self.hotspotA, password: "password-a-123", for: keyA)
        ReceiverMemory(store: store2).remember(Self.carA)
        shelf2.failsDeletes = true
        let deleted = await CarDataRegistry(store: store2, carWiFi: vault2).delete(receiverKey: keyA)
        XCTAssertFalse(deleted)
        XCTAssertNotNil(ReceiverMemory(store: store2).lastUsed())
        XCTAssertNotNil(try vault2.credentials(for: keyA))
    }
}

private final class ToggleFailingShelf: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    var failsDeletes = false
    struct Refused: Error {}

    var storage: CarWiFiSecretStorage {
        CarWiFiSecretStorage(
            read: { [self] in lock.withLock { data } },
            write: { [self] new in lock.withLock { data = new } },
            delete: { [self] in
                if failsDeletes { throw Refused() }
                lock.withLock { data = nil }
            })
    }
}

private final class SimpleDiscoverySink: ProjectionSink, @unchecked Sendable {
    let id: SinkID
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 720, maxFPS: 60, wantsAudio: true, sendsInput: true)
    private let peer: DiscoveredPeer

    init(id: SinkID, announcing peer: DiscoveredPeer) {
        self.id = id
        self.peer = peer
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        AsyncStream { cont in cont.yield(peer) }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        throw TransportError.refused
    }
}

private final class DummyProjectionSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("carplay.same-device")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: true)

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { _ in }
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}
