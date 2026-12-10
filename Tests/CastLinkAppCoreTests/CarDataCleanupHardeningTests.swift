import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 本地数据全清与删除车机的加固测试（不依赖自查清单，直接翻遍整个存储与热点库核验）：
/// 1. 全清 = 仅清本 App 登记前缀下除白名单外的全部键，不碰系统替 App 存的键；
/// 2. 删除此车机：全库翻遍确认该车机的键、地址、热点名、热点摘要、网段、密码 0 残留，另一台车数据完整保留；
/// 3. 钥匙串持续失败时：全清只做一次并写新号，失败类单独记进待补清、后续只补清它（不动用户新改设置与诊断）；
/// 4. 删车机等待热点库期间不许这台车起连；全仓存储键名必须带登记前缀。
final class CarDataCleanupHardeningTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let carA = DiscoveredPeer(
        id: "192.168.43.10:10930", name: "车机甲", sinkID: easyConn, identity: "HU-ALPHA")
    private static let carB = DiscoveredPeer(
        id: "192.168.50.20:10930", name: "车机乙", sinkID: easyConn, identity: "HU-BETA")

    /// 全清只清本 App 登记前缀（`castlink.`、`easyconn.`、`carplay.`）下不在白名单里的键，
    /// 包含未登记新键、`castlink.onboarded`、端点与 Wi‑Fi 摘要；不碰系统替 App 存的键（如 `AppleLanguages`）。
    func testFullResetDeletesUnregisteredAndAuxiliaryKeysKeepingOnlyWhitelist() async throws {
        let store = InMemoryKeyValueStore()
        let wifi = InMemoryCarWiFiStore()
        let notes = RecordingNotes()

        let installID = Data("phone-install-id-123".utf8)
        store.set(installID, forKey: AppDataSchema.installIdentifierKey)
        store.set(Data("zh-Hans".utf8), forKey: "AppleLanguages")
        store.set(Data([1]), forKey: "castlink.onboarded")
        store.set(
            try JSONEncoder().encode(["192.168.43.10:10930", "192.168.50.20:10930"]),
            forKey: CarDataRegistry.connectedEndpointsKey)
        let digestA = CarDataRegistry.sha256Hex("Hotspot-Alpha")
        store.set(Data(digestA.utf8), forKey: CarDataRegistry.lastReportedWiFiDigestKey)
        store.set(
            try JSONEncoder().encode([digestA: "192.168.43"]),
            forKey: CarDataRegistry.wifiSubnetsKey)
        store.set(Data("brand-new-secret".utf8), forKey: "castlink.future.unregistered.key")
        await wifi.save(
            networkName: "Hotspot-Alpha", password: "alpha-password", for: "easyconn.reverse|HU-ALPHA")

        let outcome = await AppDataSchema.resetIfNeeded(store: store, carWiFi: wifi, notes: notes)
        XCTAssertTrue(outcome.didReset)
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(
            Set(store.keys),
            [AppDataSchema.versionKey, AppDataSchema.installIdentifierKey, "AppleLanguages"],
            "本 App 前缀下除格式号与白名单外不得残留任何键；系统键保留")
        XCTAssertEqual(store.data(forKey: AppDataSchema.installIdentifierKey), installID)
        XCTAssertEqual(store.data(forKey: "AppleLanguages"), Data("zh-Hans".utf8))
        let wifiSummaries = await wifi.summaries()
        XCTAssertTrue(wifiSummaries.isEmpty)
    }

    /// 删除此车机：不依赖自查清单，而是给两台车按真实存法写满全部数据后删掉车机甲，
    /// 再把整个键值存储和热点库翻遍：车机甲的键、地址、热点名、热点摘要、密码一处不剩；车机乙原样保留。
    func testDeletingCarLeavesZeroTracesAnywhereInStoreOrWiFiWhilePreservingOtherCar() async throws {
        let store = InMemoryKeyValueStore()
        let wifi = InMemoryCarWiFiStore()
        let keyA = ReceiverInterfaceSize.key(for: Self.carA)
        let keyB = ReceiverInterfaceSize.key(for: Self.carB)
        let ssidA = "AlphaCarHotspot"
        let ssidB = "BetaCarHotspot"
        let digestA = CarDataRegistry.sha256Hex(ssidA)
        let digestB = CarDataRegistry.sha256Hex(ssidB)

        let memory = ReceiverMemory(store: store)
        memory.remember(Self.carA)
        memory.rememberAddress(of: Self.carA)
        memory.rememberFormat(.hd1080p30, of: Self.carA)
        memory.rememberFormat(.hd1080p30, of: Self.carB)
        InterfaceSizeStore(store: store).setChoice(.dotsPerInch(120), for: Self.carA)
        InterfaceSizeStore(store: store).setChoice(.dotsPerInch(180), for: Self.carB)
        ReceiverMicrophoneStore(store: store).remember(false, of: Self.carA)
        ReceiverMicrophoneStore(store: store).remember(true, of: Self.carB)
        CarAutoConnectStore(store: store).set(false, for: keyA)
        CarAutoConnectStore(store: store).set(false, for: keyB)
        let marksA = try JSONEncoder().encode(
            BluetoothCarMarks(advertisement: "adv-alpha", device: "dev-alpha"))
        let marksB = try JSONEncoder().encode(
            BluetoothCarMarks(advertisement: "adv-beta", device: "dev-beta"))
        store.set(marksA, forKey: BluetoothCarConnector.marksKeyPrefix + keyA)
        store.set(marksB, forKey: BluetoothCarConnector.marksKeyPrefix + keyB)
        store.set(
            try JSONEncoder().encode([Self.carA.id, Self.carB.id]),
            forKey: CarDataRegistry.connectedEndpointsKey)
        store.set(Data(digestA.utf8), forKey: CarDataRegistry.lastReportedWiFiDigestKey)
        store.set(
            try JSONEncoder().encode([digestA: "192.168.43", digestB: "192.168.50"]),
            forKey: CarDataRegistry.wifiSubnetsKey)
        await wifi.save(networkName: ssidA, password: "alpha-secret-password", for: keyA)
        await wifi.save(networkName: ssidB, password: "beta-secret-password", for: keyB)

        let deleted = await CarDataRegistry(store: store, carWiFi: wifi).delete(
            receiverKey: keyA, endpoints: [Self.carA.id])
        XCTAssertTrue(deleted)

        let forbiddenTraces = [keyA, "HU-ALPHA", Self.carA.id, ssidA, digestA, "adv-alpha", "dev-alpha"]
        for key in store.keys {
            for trace in forbiddenTraces {
                XCTAssertFalse(key.contains(trace), "残留键 \(key) 含已删车机痕迹 \(trace)")
            }
            if let data = store.data(forKey: key), let text = String(data: data, encoding: .utf8) {
                for trace in forbiddenTraces {
                    XCTAssertFalse(text.contains(trace), "残留值（键 \(key)）含已删车机痕迹 \(trace)")
                }
            }
        }
        let credA = await wifi.credentials(for: keyA)
        XCTAssertNil(credA, "车机甲热点密码必须删除")
        XCTAssertNil(store.data(forKey: CarDataRegistry.lastReportedWiFiDigestKey), "最近上报摘要为甲时须删除")

        let credB = await wifi.credentials(for: keyB)
        XCTAssertEqual(credB?.networkName, ssidB)
        XCTAssertEqual(credB?.password, "beta-secret-password")
        let endpointsData = try XCTUnwrap(store.data(forKey: CarDataRegistry.connectedEndpointsKey))
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: endpointsData), [Self.carB.id])
        let subnetsData = try XCTUnwrap(store.data(forKey: CarDataRegistry.wifiSubnetsKey))
        XCTAssertEqual(
            try JSONDecoder().decode([String: String].self, from: subnetsData), [digestB: "192.168.50"])
        XCTAssertEqual(InterfaceSizeStore(store: store).choice(for: Self.carB), .dotsPerInch(180))
        XCTAssertFalse(CarAutoConnectStore(store: store).isEnabled(for: keyB))
        XCTAssertNotNil(store.data(forKey: BluetoothCarConnector.marksKeyPrefix + keyB))
    }

    /// 钥匙串删除失败时：
    /// 1. 全清只做一次：新号照写、失败类单独记进 `pendingRetryKey`；后续启动只补清失败类，不反复清空用户新改的设置与诊断；
    /// 2. 删除车机停在第一步、其余数据与控制器状态均不动，记 `car.deleted ok=0 failed=wifi` 并返回 false。
    func testKeychainFailureRetriesOnlyFailedCategoryOnLaterLaunchesAndAbortsCarDeletionWithoutPartialLoss()
        async throws
    {
        let store = InMemoryKeyValueStore()
        let failingWiFi = FailingCarWiFiStore(initial: [
            "easyconn.reverse|HU-ALPHA": CarWiFiCredentials(networkName: "Alpha", password: "password123")
        ])
        await failingWiFi.setFailClears(true)
        let notes = RecordingNotes()
        var diagClearedCount = 0

        let firstReset = await AppDataSchema.prepareStorageOnLaunch(
            store: store, carWiFi: failingWiFi, clearDiagnostics: { diagClearedCount += 1 }, notes: notes)
        XCTAssertFalse(firstReset.succeeded)
        XCTAssertEqual(firstReset.failed, [.carWiFi])
        XCTAssertEqual(AppDataSchema.storedVersion(in: store), AppDataSchema.currentVersion)
        XCTAssertEqual(AppDataSchema.pendingRetries(in: store), [.carWiFi])
        XCTAssertTrue(AppDataSchema.needsReset(in: store))
        XCTAssertEqual(diagClearedCount, 1)
        XCTAssertEqual(notes.notes(about: "app.data_reset").last?["failed"], "carWiFi")

        // 第二次启动前用户改了设置；第二次启动钥匙串依然失败 → 只补清 carWiFi，不重清设置和诊断。
        SettingsStore(store: store).save(
            CastSettings(resolution: .hd720, maxFrameRate: 30, sendsAudio: false))
        let secondReset = await AppDataSchema.prepareStorageOnLaunch(
            store: store, carWiFi: failingWiFi, clearDiagnostics: { diagClearedCount += 1 }, notes: notes)
        XCTAssertFalse(secondReset.succeeded)
        XCTAssertEqual(secondReset.failed, [.carWiFi])
        XCTAssertEqual(secondReset.cleared, [])
        XCTAssertEqual(SettingsStore(store: store).load().maxFrameRate, 30, "不得清空用户刚改的设置")
        XCTAssertEqual(diagClearedCount, 1, "补清 carWiFi 时不得重清诊断")

        // 第三次启动钥匙串恢复：热点清净、pendingRetry 删掉、用户设置仍在。
        await failingWiFi.setFailClears(false)
        let thirdReset = await AppDataSchema.prepareStorageOnLaunch(
            store: store, carWiFi: failingWiFi, clearDiagnostics: { diagClearedCount += 1 }, notes: notes)
        XCTAssertTrue(thirdReset.succeeded)
        XCTAssertEqual(thirdReset.cleared, [.carWiFi])
        XCTAssertEqual(AppDataSchema.pendingRetries(in: store), [])
        XCTAssertFalse(AppDataSchema.needsReset(in: store))
        XCTAssertEqual(SettingsStore(store: store).load().maxFrameRate, 30)
        XCTAssertEqual(diagClearedCount, 1)
        let remainingWiFi = await failingWiFi.summaries()
        XCTAssertTrue(remainingWiFi.isEmpty)
        XCTAssertEqual(notes.notes(about: "app.data_reset").last?["cleared"], "carWiFi")
        XCTAssertNil(notes.notes(about: "app.data_reset").last?["failed"])

        // 删除车机时钥匙串失败 → 停在第一步，控制器状态与键值数据纹丝不动，记失败返回 false。
        let carStore = InMemoryKeyValueStore()
        let keyA = ReceiverInterfaceSize.key(for: Self.carA)
        let carWiFi = FailingCarWiFiStore(initial: [
            keyA: CarWiFiCredentials(networkName: "Alpha", password: "password123")
        ])
        await carWiFi.setFailClears(true)
        ReceiverMemory(store: carStore).remember(Self.carA)
        InterfaceSizeStore(store: carStore).setChoice(.dotsPerInch(120), for: Self.carA)
        CarAutoConnectStore(store: carStore).set(false, for: keyA)
        let carNotes = RecordingNotes()
        let sink = HeldSink(announcing: Self.carA)
        let source = TestScreenSource(capture: SyntheticScreenCapture())
        var env = CastEnvironment(
            runtime: RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(),
                notes: carNotes),
            sinks: [sink], sources: [SourceOption(id: source.id) { _ in source }], store: carStore)
        env.carWiFi = carWiFi

        let controller = CastController(env)
        let failedDelete = await controller.deleteCar(receiverKey: keyA)
        XCTAssertFalse(failedDelete)
        let afterFail = await controller.snapshot
        XCTAssertNotNil(afterFail.lastReceiver)
        XCTAssertEqual(InterfaceSizeStore(store: carStore).choice(for: Self.carA), .dotsPerInch(120))
        XCTAssertFalse(CarAutoConnectStore(store: carStore).isEnabled(for: keyA))
        XCTAssertEqual(carNotes.notes(about: "car.deleted").last?["ok"], "0")
        XCTAssertEqual(carNotes.notes(about: "car.deleted").last?["failed"], "wifi")

        await carWiFi.setFailClears(false)
        let succeededDelete = await controller.deleteCar(receiverKey: keyA)
        XCTAssertTrue(succeededDelete)
        let afterSuccess = await controller.snapshot
        XCTAssertNil(afterSuccess.lastReceiver)
        XCTAssertNil(InterfaceSizeStore(store: carStore).choice(for: Self.carA))
    }

    /// 覆盖 `needsReset`、`prepareStorageOnLaunch` 与 `CastDetailView.swift` 删除二次确认框的结构钉子。
    func testNeedsResetPrepareStorageOnLaunchAndDetailDeleteConfirmationDialog() async throws {
        let store = InMemoryKeyValueStore()
        let wifi = InMemoryCarWiFiStore()
        let notes = RecordingNotes()

        XCTAssertTrue(AppDataSchema.needsReset(in: store))
        await wifi.save(networkName: "OldAP", password: "oldpassword", for: "easyconn.reverse|HU-1")
        var diagClearedCount = 0
        let first = await AppDataSchema.prepareStorageOnLaunch(
            store: store, carWiFi: wifi, clearDiagnostics: { diagClearedCount += 1 }, notes: notes)
        XCTAssertTrue(first.didReset)
        XCTAssertEqual(diagClearedCount, 1)
        let afterFirstWiFi = await wifi.summaries()
        XCTAssertTrue(afterFirstWiFi.isEmpty)

        XCTAssertFalse(AppDataSchema.needsReset(in: store))
        await wifi.save(networkName: "NewAP", password: "newpassword", for: "easyconn.reverse|HU-2")
        let second = await AppDataSchema.prepareStorageOnLaunch(
            store: store, carWiFi: wifi, clearDiagnostics: { diagClearedCount += 1 }, notes: notes)
        XCTAssertFalse(second.didReset)
        XCTAssertEqual(diagClearedCount, 1)
        let afterSecondWiFi = await wifi.summaries()
        XCTAssertEqual(afterSecondWiFi["easyconn.reverse|HU-2"]?.networkName, "NewAP")

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let detailSource = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/CastDetailView.swift"),
            encoding: .utf8)
        let compact = detailSource.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }.joined(separator: " ")
        let buttonStart = try XCTUnwrap(
            compact.range(of: "Button(management.deleteTitle, role: .destructive) {"),
            "应存在「删除此车机」按钮")
        let buttonClose = try XCTUnwrap(
            compact[buttonStart.upperBound...].firstIndex(of: "}"),
            "「删除此车机」按钮闭包应闭合")
        let buttonAction = String(compact[buttonStart.upperBound..<buttonClose])
        XCTAssertTrue(buttonAction.contains("confirmsDeleteCar = true"), "删除按钮应弹出二次确认框")
        XCTAssertFalse(
            buttonAction.contains("deletingCarKey") || buttonAction.contains("deleteCar("),
            "删除按钮只能弹出二次确认框，不得直接删")
        XCTAssertTrue(
            compact.contains(
                ".confirmationDialog( management.deleteTitle, isPresented: $confirmsDeleteCar, titleVisibility: .hidden ) { Button(management.deleteConfirmTitle, role: .destructive) { deletingCarKey = management.receiverKey }"
            ),
            "只有确认框里的红色确认按钮才能触发删除")
    }

    /// 删车机停在等热点库返回的期间，用户点这台车或自动连接触发都不许起连；放开后删除干净完成。
    func testCastCannotStartWhileDeletingCarWaitsOnHotspotStore() async throws {
        let store = InMemoryKeyValueStore()
        let wifi = ParkingCarWiFiStore()
        let notes = RecordingNotes()
        let sink = HeldSink()
        let peer = HeldSink.peer
        let capture = SyntheticScreenCapture()
        let source = TestScreenSource(capture: capture)
        var env = CastEnvironment(
            runtime: RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(),
                videoEncoders: SyntheticVideoEncoderFactory(), notes: notes),
            sinks: [sink], sources: [SourceOption(id: source.id) { _ in source }], store: store)
        env.carWiFi = wifi

        let key = ReceiverInterfaceSize.key(for: peer)
        ReceiverMemory(store: store).remember(peer)
        ReceiverMemory(store: store).rememberAddress(of: peer)
        InterfaceSizeStore(store: store).setChoice(.dotsPerInch(120), for: peer)
        CarAutoConnectStore(store: store).set(false, for: key)
        try await wifi.save(networkName: "CarA-Hotspot", password: "secretpassword", for: key)

        let controller = CastController(env)
        await controller.startDiscovery()
        try await waitUntil("车机出现") { await controller.snapshot.receivers.rows.count == 1 }
        let firstRow = await controller.snapshot.receivers.rows.first
        let row: ReceiverRow = try XCTUnwrap(firstRow)

        await wifi.parkClears()
        let deleting = Task { await controller.deleteCar(receiverKey: key) }
        try await waitUntil("删除停在等待热点库返回") { await wifi.parked }

        // 删除进行中：用户点这台车机不许起连。
        await controller.cast(to: row)
        for _ in 0..<20 { await Task.yield() }
        let duringDelete = await controller.snapshot
        XCTAssertNil(duringDelete.session, "删车机等热点库期间不得起连")
        XCTAssertEqual(sink.connectsBegun, 0, "删车机期间不得向车机发起连接")

        // 放开热点库：删除干干净净收尾。
        await wifi.release()
        let deleted = await deleting.value
        XCTAssertTrue(deleted)
        let after = await controller.snapshot
        XCTAssertNil(after.lastReceiver)
        XCTAssertNil(after.session)
        let remaining = await CarDataRegistry(store: store, carWiFi: wifi).storedSlots(for: key)
        XCTAssertEqual(remaining, [])
    }

    /// 源码里认「这是一把存储键」的那条式子，三种写法都认：`forKey: "…"`；带类型的（参数的默认值
    /// `key: String = "…"`、`let key: String = "…"`）；名字里带 key 的常量（`static let key = "…"`、
    /// `let fooKey = "…"`、`…KeyPrefix = "…"`）。原先是把常量的名字一个个列出来的，`static let key = "…"`
    /// 这种最常见的写法反而不在里面，新加的存储键这道门看不见。
    private static let storedKeyPattern =
        #"(?:forKey:|\b\w*[Kk]ey\w*\s*:\s*String\s*=|\b(?:let|var)\s+\w*[Kk]ey\w*\s*=)\s*"([^"]+)""#

    private static func storedKeys(in text: String) throws -> [String] {
        let pattern = try NSRegularExpression(pattern: storedKeyPattern)
        let ns = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range(at: 1))
        }
    }

    /// 那条式子自己的牙：每一种声明键的写法都认得出来。
    func testTheStoredKeyPatternSeesEveryWayAKeyIsDeclared() throws {
        let declared = """
            static let key = "castlink.one"
            public static let wifiSubnetsKey = "carplay.two"
            public static let marksKeyPrefix = "castlink.three."
            init(store: any KeyValueStore, key: String = "castlink.four") {}
            let key: String = "easyconn.five"
            store.set(nil, forKey: "castlink.six")
            let name = "不是键"
            """
        XCTAssertEqual(
            try Self.storedKeys(in: declared),
            [
                "castlink.one", "carplay.two", "castlink.three.", "castlink.four", "easyconn.five",
                "castlink.six",
            ])
    }

    /// 门禁守护：全仓源码中所有落入 `KeyValueStore` 的键字面量必须以 `AppDataSchema.ownedPrefixes` 之一开头，
    /// 保证任何新增持久化键无需登记也会被全清清掉、且不会漏网。
    func testAllKeyValueStoreKeysInSourcesUseRegisteredAppOwnedPrefixes() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let app = root.appendingPathComponent("App")
        let fm = FileManager.default
        var seen: Set<String> = []
        var checked = 0
        for dir in [sources, app] {
            guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in enumerator where file.pathExtension == "swift" {
                // 契约条款里的键是拿调用方给的前缀现拼的，不是 App 存的东西。
                guard !file.pathComponents.contains("PortContracts") else { continue }
                let text = try String(contentsOf: file, encoding: .utf8)
                guard
                    text.contains("KeyValueStore") || text.contains("UserDefaults")
                        || file.lastPathComponent == "BluetoothMarkDigest.swift"
                else { continue }
                for keyName in try Self.storedKeys(in: text) {
                    if keyName.hasPrefix("CFBundle") || keyName.hasPrefix("CastLinkBuild") { continue }
                    checked += 1
                    seen.insert(keyName)
                    XCTAssertTrue(
                        AppDataSchema.ownedPrefixes.contains { keyName.hasPrefix($0) },
                        "\(file.lastPathComponent) 中的存储键「\(keyName)」未以 \(AppDataSchema.ownedPrefixes) 开头，全清会漏清"
                    )
                }
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 25, "应扫到全仓主要持久化键名")
        // 写成 `static let key = "…"` 的那几把也在里面（这道门原先看不见它们）。
        let declaredAsStaticKey = [
            CarAutoConnectStore.key, InterfaceSizeStore.key, ReceiverMicrophoneStore.key,
            RememberedCars.key,
        ]
        for key in declaredAsStaticKey { XCTAssertTrue(seen.contains(key), "这道门没扫到「\(key)」") }
    }
}

private actor FailingCarWiFiStore: CarWiFiStore {
    private var stored: [String: CarWiFiCredentials]
    private var failClears = false

    struct SimulatedFailure: Error {}

    init(initial: [String: CarWiFiCredentials]) {
        self.stored = initial
    }

    func setFailClears(_ value: Bool) { failClears = value }

    func summaries() -> [String: CarWiFiSummary] {
        stored.mapValues(\.summary)
    }

    func credentials(for receiver: String) throws -> CarWiFiCredentials? {
        stored[receiver]
    }

    func save(networkName: String, password: String?, for receiver: String) throws {
        stored[receiver] = CarWiFiCredentials(networkName: networkName, password: password ?? "")
    }

    func clear(for receiver: String) throws {
        if failClears { throw SimulatedFailure() }
        stored[receiver] = nil
    }
}

private actor ParkingCarWiFiStore: CarWiFiStore {
    private var stored: [String: CarWiFiCredentials] = [:]
    private var parks = false
    private(set) var parked = false

    func parkClears() { parks = true }

    func release() {
        parks = false
    }

    func summaries() -> [String: CarWiFiSummary] { stored.mapValues(\.summary) }
    func credentials(for receiver: String) throws -> CarWiFiCredentials? { stored[receiver] }
    func save(networkName: String, password: String?, for receiver: String) throws {
        stored[receiver] = CarWiFiCredentials(networkName: networkName, password: password ?? "")
    }
    func clear(for receiver: String) async throws {
        if parks {
            parked = true
            for _ in 0..<2500 where parks && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        stored[receiver] = nil
    }
}
