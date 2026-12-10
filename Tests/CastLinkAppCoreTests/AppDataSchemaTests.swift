import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 数据格式号与「不一致即全清」（`AppDataSchema`）：
/// - 格式号一致时什么都不清；
/// - 格式号缺失或不一致时逐类清干净（含钥匙串热点密码与动态前缀蓝牙摘要），不动用户导入的 MFi 证书，并记 `app.data_reset`。
final class AppDataSchemaTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let car = DiscoveredPeer(
        id: "192.168.43.2:10930", name: "测试车机", sinkID: easyConn, identity: "HU-SCHEMA-1")

    private func populateAllCategories(
        store: InMemoryKeyValueStore, wifi: InMemoryCarWiFiStore, diagnosticsFlag: Box<Bool>
    ) async throws {
        SettingsStore(store: store).save(
            CastSettings(resolution: .hd720, maxFrameRate: 30, sendsAudio: false))
        let key = ReceiverInterfaceSize.key(for: Self.car)
        ReceiverMemory(store: store).remember(Self.car)
        ReceiverMemory(store: store).rememberAddress(of: Self.car)
        ReceiverMemory(store: store).rememberFormat(.hd1080p30, of: Self.car)
        InterfaceSizeStore(store: store).setChoice(.dotsPerInch(120), for: Self.car)
        ReceiverMicrophoneStore(store: store).remember(true, of: Self.car)
        CarAutoConnectStore(store: store).set(false, for: key)
        RememberedCars(store: store).used(Self.car, at: Date(timeIntervalSince1970: 1_800_000_000))
        // 含一条孤立的动态前缀蓝牙摘要键，确认按前缀彻底清除。
        let marks = try JSONEncoder().encode(BluetoothCarMarks(advertisement: "adv", device: "dev"))
        store.set(marks, forKey: BluetoothCarConnector.marksKeyPrefix + "easyconn.reverse|ORPHAN")
        await wifi.save(networkName: "Car-Hotspot", password: "password123", for: key)
        diagnosticsFlag.value = true
        store.set(Data("random-salt".utf8), forKey: AppDataSchema.bluetoothMarkSaltKey)
    }

    /// 号一样时什么都不清（不能每次启动都清），也不记 `app.data_reset`。
    func testMatchingVersionLeavesAllDataUntouched() async throws {
        let store = InMemoryKeyValueStore()
        let wifi = InMemoryCarWiFiStore()
        let diagnosticsFlag = Box(false)
        let notes = RecordingNotes()
        try await populateAllCategories(store: store, wifi: wifi, diagnosticsFlag: diagnosticsFlag)
        store.set(Data("\(AppDataSchema.currentVersion)".utf8), forKey: AppDataSchema.versionKey)

        let outcome = await AppDataSchema.resetIfNeeded(
            store: store, carWiFi: wifi, clearDiagnostics: { diagnosticsFlag.value = false }, notes: notes)
        XCTAssertFalse(outcome.didReset)
        XCTAssertEqual(outcome.previousVersion, AppDataSchema.currentVersion)
        XCTAssertEqual(outcome.cleared, [])
        XCTAssertEqual(notes.notes(about: "app.data_reset").count, 0)

        let remaining = await AppDataSchema.presentCategories(
            in: store, carWiFi: wifi, hasDiagnostics: { diagnosticsFlag.value },
            hasBluetoothMarks: {
                store.keys.contains { $0.hasPrefix(BluetoothCarConnector.marksKeyPrefix) }
            })
        XCTAssertEqual(remaining, Set(AppDataSchema.Category.allCases), "格式号一致时全部数据应保持完好")
    }

    /// 格式号缺失或不一致时，逐类清干净（含钥匙串热点密码与动态前缀蓝牙摘要），
    /// 写入新号并记 `app.data_reset`；用户导入的 MFi 证书保持原样不动。
    func testMissingOrMismatchedVersionClearsEveryCategoryAndPreservesCertificate() async throws {
        for (storedRaw, expectedFrom) in [(nil as String?, "none"), ("0", "0"), ("999", "999")] {
            let store = InMemoryKeyValueStore()
            let wifi = InMemoryCarWiFiStore()
            let diagnosticsFlag = Box(false)
            // 用户导入的 MFi 证书在独立钥匙串里，与 App 的键值存储物理隔离；此处用独立存储模拟确认不被触碰。
            let certificateStore = InMemoryKeyValueStore([
                "com.castlink.carplay.identity": Data("mfi-certificate-bytes".utf8)
            ])
            // 安装标识在白名单里必须保留；系统替 App 存的键（不带本 App 前缀）不动；
            // 本 App 前缀下未登记的键与 onboarded 必须默认全清。
            let installID = Data("install-id-kept".utf8)
            let systemLang = Data("zh-Hans".utf8)
            store.set(installID, forKey: AppDataSchema.installIdentifierKey)
            store.set(systemLang, forKey: "AppleLanguages")
            store.set(Data([1]), forKey: "castlink.onboarded")
            store.set(Data("stale".utf8), forKey: "castlink.unregistered.future.key")

            try await populateAllCategories(store: store, wifi: wifi, diagnosticsFlag: diagnosticsFlag)
            if let storedRaw {
                store.set(Data(storedRaw.utf8), forKey: AppDataSchema.versionKey)
            }
            let before = await AppDataSchema.presentCategories(
                in: store, carWiFi: wifi, hasDiagnostics: { diagnosticsFlag.value },
                hasBluetoothMarks: {
                    store.keys.contains { $0.hasPrefix(BluetoothCarConnector.marksKeyPrefix) }
                })
            XCTAssertEqual(before, Set(AppDataSchema.Category.allCases), "前提：全部类别都有数据")

            let notes = RecordingNotes()
            let clearedDiagnosticsBeforeNoting = Box(false)
            let outcome = await AppDataSchema.resetIfNeeded(
                store: store,
                carWiFi: wifi,
                clearDiagnostics: {
                    diagnosticsFlag.value = false
                    clearedDiagnosticsBeforeNoting.value = notes.notes(about: "app.data_reset").isEmpty
                },
                notes: notes)
            XCTAssertTrue(outcome.didReset)
            XCTAssertTrue(outcome.succeeded)
            XCTAssertEqual(outcome.cleared, AppDataSchema.Category.allCases)
            XCTAssertTrue(clearedDiagnosticsBeforeNoting.value, "应先清旧诊断再记 app.data_reset")
            XCTAssertEqual(AppDataSchema.storedVersion(in: store), AppDataSchema.currentVersion)

            let after = await AppDataSchema.presentCategories(
                in: store, carWiFi: wifi, hasDiagnostics: { diagnosticsFlag.value },
                hasBluetoothMarks: {
                    store.keys.contains { $0.hasPrefix(BluetoothCarConnector.marksKeyPrefix) }
                })
            XCTAssertEqual(after, [], "重置后全部类别必须逐样为空（stored=\(storedRaw ?? "nil")）")
            XCTAssertEqual(
                Set(store.keys),
                [AppDataSchema.versionKey, AppDataSchema.installIdentifierKey, "AppleLanguages"],
                "默认全清只清本 App 前缀下的键（保留格式号、安装标识与系统键）")
            XCTAssertEqual(store.data(forKey: AppDataSchema.installIdentifierKey), installID)
            XCTAssertEqual(store.data(forKey: "AppleLanguages"), systemLang, "不碰系统替 App 存的键")
            XCTAssertEqual(
                certificateStore.data(forKey: "com.castlink.carplay.identity"),
                Data("mfi-certificate-bytes".utf8),
                "用户导入的 MFi 证书不得被清")

            let resetNotes = notes.notes(about: "app.data_reset")
            XCTAssertEqual(resetNotes.count, 1)
            XCTAssertEqual(resetNotes[0]["from"], expectedFrom)
            XCTAssertEqual(resetNotes[0]["to"], "\(AppDataSchema.currentVersion)")
            XCTAssertEqual(
                resetNotes[0]["cleared"],
                AppDataSchema.Category.allCases.map(\.rawValue).joined(separator: ","))
        }
    }

    /// 苹果端启动入口接线钉子：`CastLinkApp.swift` 须在 `LiveEnvironment.make` 之前调用 `AppDataSchema.prepareStorageOnLaunch`
    /// 并传递 `store`、`carWiFi`、`clearDiagnostics` 与 `notes`。
    func testCastLinkAppWiresAppDataSchemaResetBeforeEnvironmentCreation() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appSource = try String(
            contentsOf: root.appendingPathComponent("App/CastLinkApp/CastLinkApp.swift"), encoding: .utf8)
        let resetRange = try XCTUnwrap(appSource.range(of: "AppDataSchema.prepareStorageOnLaunch("))
        let envRange = try XCTUnwrap(appSource.range(of: "LiveEnvironment.make("))
        XCTAssertLessThan(resetRange.lowerBound, envRange.lowerBound, "格式号重置必须在建环境/控制器之前运行")
        // 精确截出 `prepareStorageOnLaunch(...)` 这一整句调用（按圆括号配对），防止被后续其他调用骗过。
        var depth = 0
        var endIndex = resetRange.upperBound
        var idx = appSource.index(before: resetRange.upperBound)
        while idx < appSource.endIndex {
            let ch = appSource[idx]
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    endIndex = appSource.index(after: idx)
                    break
                }
            }
            idx = appSource.index(after: idx)
        }
        let callSlice = String(appSource[resetRange.lowerBound..<endIndex])
        for wired in [
            "store: defaultsStore",
            "carWiFi: carWiFi",
            "clearDiagnostics:",
            "for store in setup.stores { store.removeAll() }",
            "DiagnosticsExports.removeAll(in: FileManager.default.temporaryDirectory)",
            "setup.recorder.cleared(setup.info)",
            "notes: diagnostics?.notes",
        ] {
            XCTAssertTrue(callSlice.contains(wired), "CastLinkApp.swift 启动全清缺少：\(wired)")
        }
    }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
