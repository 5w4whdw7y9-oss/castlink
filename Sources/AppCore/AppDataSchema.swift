import CastLinkCore
import CastLinkPorts
import Foundation

/// App 本地持久化数据的格式号与「版本不一致即默认全清重来」入口。
///
/// 发布前不维护旧版存储迁移：凡修改存储结构直接将 `currentVersion` 加一。启动时读到的格式号与
/// `currentVersion` 不一致（或缺失，如旧版残留 / 卸载重装后钥匙串残留）：
/// 1. 仅清空 `ownedPrefixes` 下本 App 自己的全部键（不碰系统替 App 存的键如语言设置），保留 `keptKeys` 白名单；
/// 2. 全清只做一次并立刻写入新号；若有类别（如钥匙串热点）本次删不掉，把失败类别记进 `pendingRetryKey`，
///    以后每次启动**只补清失败类别**，不反复清空用户新改的设置、车机或诊断记录；
/// 3. **用户导入的 MFi 证书属于独立资产，绝不在此清理**。
public enum AppDataSchema {
    public static let versionKey = "castlink.dataSchemaVersion"
    public static let pendingRetryKey = "castlink.dataSchemaPendingRetry"
    /// 2：多了「用过的车机」那张表（`RememberedCars`，首页车机清单靠它）；每台车机名下的东西都要在表里有它
    /// 那一项，旧版本只记一台、对不上，所以加号全清。
    /// 3：拿掉了两样存盘的东西——人工断开的那一刻、带着原因按着不自动连的那几台（现在只记在内存里）。旧
    /// 版本存下的那两份里有车机的键，没人再读也没人再删，所以加号全清。
    public static let currentVersion = 3
    /// 蓝牙厂商数据摘要加盐键（与 `BluetoothMarkDigest.saltKey` 一致）。
    public static let bluetoothMarkSaltKey = "castlink.diagnostics.salt"
    /// 报给车机的安装标识（换了车机会当成另一部手机）：留在键值存储白名单里。
    public static let installIdentifierKey = "castlink.install.identifier"
    /// 本 App 持久化数据使用的全部键前缀：全清只清这些前缀下的键，不碰系统替 App 存的键。
    public static let ownedPrefixes: [String] = ["castlink.", "easyconn.", "carplay."]
    /// 全清时保留的白名单键（安装标识与失败补清清单）；其余本 App 前缀下的任何键默认全清。
    public static let keptKeys: Set<String> = [installIdentifierKey, pendingRetryKey]

    /// 每次格式重置报告与追踪的数据类别。
    public enum Category: String, CaseIterable, Sendable, Hashable {
        case settings
        case carRecords
        case carWiFi
        case diagnostics
        case bluetoothMarkSalt
    }

    public struct ResetOutcome: Sendable, Equatable {
        public let previousVersion: Int?
        public let currentVersion: Int
        public let cleared: [Category]
        public let failed: [Category]

        public var didReset: Bool { !cleared.isEmpty || !failed.isEmpty }
        public var succeeded: Bool { failed.isEmpty }

        public init(
            previousVersion: Int?, currentVersion: Int, cleared: [Category], failed: [Category] = []
        ) {
            self.previousVersion = previousVersion
            self.currentVersion = currentVersion
            self.cleared = cleared
            self.failed = failed
        }
    }

    public static func storedVersion(in store: any KeyValueStore) -> Int? {
        guard let data = store.data(forKey: versionKey),
            let text = String(data: data, encoding: .utf8)
        else { return nil }
        return Int(text)
    }

    /// 上次全清未清成、待后续启动单独补清的类别。
    public static func pendingRetries(in store: any KeyValueStore) -> [Category] {
        guard let data = store.data(forKey: pendingRetryKey),
            let names = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        let matched = Set(names.compactMap(Category.init(rawValue:)))
        return Category.allCases.filter { matched.contains($0) }
    }

    public static func needsReset(
        in store: any KeyValueStore, targetVersion: Int = currentVersion
    ) -> Bool {
        storedVersion(in: store) != targetVersion || !pendingRetries(in: store).isEmpty
    }

    /// 核对数据格式号与待补清清单：
    /// - 格式号一致且无待补清项：什么都不清；
    /// - 格式号缺失或不一致：执行一次性全清（仅清 `ownedPrefixes` 下除 `keptKeys` 外的键 + 热点 + 诊断），
    ///   立刻写入新号，若某类失败则仅把失败类记入 `pendingRetryKey` 留待下次单独补清；
    /// - 格式号已一致但存在 `pendingRetryKey`：只补清那些失败类，绝不重清用户新改的设置、车机或诊断记录。
    @discardableResult
    public static func resetIfNeeded(
        store: any KeyValueStore,
        carWiFi: (any CarWiFiStore)? = nil,
        clearDiagnostics: (@Sendable () throws -> Void)? = nil,
        notes: (any DiagnosticNotes)? = nil,
        targetVersion: Int = currentVersion
    ) async -> ResetOutcome {
        let previous = storedVersion(in: store)
        let pending = pendingRetries(in: store)
        let isFullReset = previous != targetVersion
        if !isFullReset, pending.isEmpty {
            return ResetOutcome(previousVersion: previous, currentVersion: targetVersion, cleared: [])
        }

        let categoriesToClear: Set<Category> = isFullReset ? Set(Category.allCases) : Set(pending)
        var clearedList: [Category] = []
        var failedList: [Category] = []

        if isFullReset {
            // 只清本 App 前缀下的全部键（保留白名单），不碰系统替 App 存的键。
            store.removeKeys(withPrefixes: Self.ownedPrefixes, keeping: Self.keptKeys)
            clearedList.append(contentsOf: [.settings, .carRecords, .bluetoothMarkSalt])
            // 全清只做一次：立刻写入新格式号，防止后续某外部存储（如钥匙串）持续报错时反复重清全部设置。
            store.set(Data("\(targetVersion)".utf8), forKey: versionKey)
        }

        if categoriesToClear.contains(.carWiFi) {
            var wifiCleared = true
            if let vault = carWiFi as? CarWiFiVault {
                do {
                    try vault.clearAll()
                } catch {
                    wifiCleared = false
                }
            } else if let carWiFi {
                let keys = Array(await carWiFi.summaries().keys)
                for key in keys {
                    do {
                        try await carWiFi.clear(for: key)
                    } catch {
                        wifiCleared = false
                    }
                }
            }
            if wifiCleared { clearedList.append(.carWiFi) } else { failedList.append(.carWiFi) }
        }

        if categoriesToClear.contains(.diagnostics) {
            var diagnosticsCleared = true
            if let clearDiagnostics {
                do {
                    try clearDiagnostics()
                } catch {
                    diagnosticsCleared = false
                }
            }
            if diagnosticsCleared {
                clearedList.append(.diagnostics)
            } else {
                failedList.append(.diagnostics)
            }
        }

        let cleared = Category.allCases.filter { clearedList.contains($0) }
        let failed = Category.allCases.filter { failedList.contains($0) }

        if failed.isEmpty {
            store.set(nil, forKey: pendingRetryKey)
            notes?.note(
                "app.data_reset",
                [
                    "from": previous.map(String.init) ?? "none",
                    "to": "\(targetVersion)",
                    "cleared": cleared.map(\.rawValue).joined(separator: ","),
                ])
        } else {
            let encoded = try? JSONEncoder().encode(failed.map(\.rawValue))
            store.set(encoded, forKey: pendingRetryKey)
            notes?.note(
                "app.data_reset",
                [
                    "from": previous.map(String.init) ?? "none",
                    "to": "\(targetVersion)",
                    "cleared": cleared.map(\.rawValue).joined(separator: ","),
                    "failed": failed.map(\.rawValue).joined(separator: ","),
                ])
        }
        return ResetOutcome(
            previousVersion: previous, currentVersion: targetVersion, cleared: cleared, failed: failed)
    }

    /// 供 App 启动入口直接调用的统一协调方法（在 Linux 上也可直接真跑测试）：
    /// - 格式号一致且无待补清：什么都不清，也不调用 `clearDiagnostics`；
    /// - 仅补清非诊断类（如 `carWiFi`）：不调用 `clearDiagnostics`，保护用户新的现场记录；
    /// - 完整全清或补清诊断类：先清诊断再执行 `resetIfNeeded`。
    @discardableResult
    public static func prepareStorageOnLaunch(
        isolation: isolated (any Actor)? = #isolation,
        store: any KeyValueStore,
        carWiFi: (any CarWiFiStore)?,
        clearDiagnostics: () throws -> Void,
        notes: (any DiagnosticNotes)?,
        targetVersion: Int = currentVersion
    ) async -> ResetOutcome {
        guard needsReset(in: store, targetVersion: targetVersion) else {
            return ResetOutcome(
                previousVersion: targetVersion, currentVersion: targetVersion, cleared: [])
        }
        let shouldClearDiagnostics =
            storedVersion(in: store) != targetVersion
            || pendingRetries(in: store).contains(.diagnostics)
        var diagnosticsError = false
        if shouldClearDiagnostics {
            do {
                try clearDiagnostics()
            } catch {
                diagnosticsError = true
            }
        }
        let diagFailed = diagnosticsError
        let clearDiagAction: (@Sendable () throws -> Void)? =
            shouldClearDiagnostics
            ? { @Sendable in
                if diagFailed { throw DiagnosticsClearFailure() }
            } : nil
        return await resetIfNeeded(
            store: store,
            carWiFi: carWiFi,
            clearDiagnostics: clearDiagAction,
            notes: notes,
            targetVersion: targetVersion)
    }

    private struct DiagnosticsClearFailure: Error {}

    /// 检查当前还有哪些类别存着数据（供全量枚举核空单测验证）。
    public static func presentCategories(
        in store: any KeyValueStore,
        carWiFi: (any CarWiFiStore)? = nil,
        hasDiagnostics: () -> Bool = { false },
        hasBluetoothMarks: () -> Bool = { false }
    ) async -> Set<Category> {
        var present = Set<Category>()
        for category in Category.allCases {
            switch category {
            case .settings:
                if store.data(forKey: "castlink.settings") != nil { present.insert(.settings) }
            case .carRecords:
                let hasAnyCarKey =
                    store.data(forKey: "castlink.lastReceiver") != nil
                    || store.data(forKey: "castlink.recentAddresses") != nil
                    || store.data(forKey: "castlink.receiverFormats") != nil
                    || store.data(forKey: InterfaceSizeStore.key) != nil
                    || store.data(forKey: ReceiverMicrophoneStore.key) != nil
                    || store.data(forKey: CarAutoConnectStore.key) != nil
                    || store.data(forKey: RememberedCars.key) != nil
                    || store.data(forKey: CarDataRegistry.connectedEndpointsKey) != nil
                    || store.data(forKey: CarDataRegistry.lastReportedWiFiDigestKey) != nil
                    || store.data(forKey: CarDataRegistry.wifiSubnetsKey) != nil
                    || hasBluetoothMarks()
                if hasAnyCarKey { present.insert(.carRecords) }
            case .carWiFi:
                if let carWiFi {
                    if !(await carWiFi.summaries().isEmpty) { present.insert(.carWiFi) }
                }
            case .diagnostics:
                if hasDiagnostics() { present.insert(.diagnostics) }
            case .bluetoothMarkSalt:
                if store.data(forKey: bluetoothMarkSaltKey) != nil { present.insert(.bluetoothMarkSalt) }
            }
        }
        return present
    }
}
