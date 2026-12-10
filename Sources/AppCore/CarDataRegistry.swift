import CastLinkCore
import CastLinkPorts
import Crypto
import Foundation

/// 每台车机的「自动连接」开关存在这里（JSON 进键值存储，默认开）。
/// 按 `ReceiverInterfaceSize.key(for:)` 存取，与屏幕 DPI、热点密码共用同一把键。
struct CarAutoConnectStore: Sendable {
    static let key = "castlink.carAutoConnect"
    static let maxEntries = RememberedCars.limit

    private let store: any KeyValueStore

    init(store: any KeyValueStore) {
        self.store = store
    }

    private struct Entry: Codable, Equatable {
        let receiver: String
        var enabled: Bool
    }

    /// 全部显式存着的开关；没存过的车机默认为开（`true`）。
    func all() -> [String: Bool] {
        Dictionary(entries().map { ($0.receiver, $0.enabled) }, uniquingKeysWith: { first, _ in first })
    }

    func isEnabled(for receiverKey: String) -> Bool {
        entries().first { $0.receiver == receiverKey }?.enabled ?? true
    }

    func contains(_ receiverKey: String) -> Bool {
        entries().contains { $0.receiver == receiverKey }
    }

    @discardableResult
    func set(_ enabled: Bool, for receiverKey: String) -> Bool {
        guard ReceiverInterfaceSize.isKept(key: receiverKey) else { return false }
        var all = entries()
        let index = all.firstIndex { $0.receiver == receiverKey }
        if enabled {
            guard let index else { return false }
            all.remove(at: index)
        } else {
            if let index, all[index].enabled == false { return false }
            if let index { all.remove(at: index) }
            all.insert(Entry(receiver: receiverKey, enabled: false), at: 0)
        }
        write(all)
        return true
    }

    func remove(for receiverKey: String) {
        var all = entries()
        let before = all.count
        all.removeAll { $0.receiver == receiverKey }
        if all.count != before { write(all) }
    }

    func clearAll() {
        store.set(nil, forKey: Self.key)
    }

    func receivers() -> [String] {
        entries().map(\.receiver)
    }

    private func write(_ all: [Entry]) {
        store.set(
            all.isEmpty ? nil : try? JSONEncoder().encode(Array(all.prefix(Self.maxEntries))),
            forKey: Self.key)
    }

    private func entries() -> [Entry] {
        guard let stored = store.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: stored)) ?? []
    }
}

/// 统一管理「一台车机名下全部保存数据」的唯一入口：存、查、删都按车机整组处理。
///
/// 凡新增任何按车机保存的存储项，必须加入 `Slot` 枚举并接入 `delete(receiverKey:endpoints:)` 与 `hasData(slot:for:)`，
/// 防止删除车机后留下孤立数据或密码。
public struct CarDataRegistry: Sendable {
    /// 与 `EasyConnEndpointMemory.key` 一致：连成功过的车机 IPv4 端点表。
    public static let connectedEndpointsKey = "easyconn.connectedEndpoints.v1"
    /// 与 `CarPlayLastReportedWiFiStore.defaultKey` 一致：上次报给手机的 Wi‑Fi SHA-256 摘要。
    public static let lastReportedWiFiDigestKey = "carplay.last_reported_wifi_digest"
    /// 与 `CarPlayLastReportedWiFiStore.defaultSubnetsKey` 一致：各 Wi‑Fi 摘要对应的 `/24` 网段表。
    public static let wifiSubnetsKey = "carplay.wifi_ssid_subnets"

    /// 判断某个 `peer` 是否对应正在管理或删除的指定车机 `receiverKey`（控制器与展示层共用同一条规矩）：
    /// 1. 直接同键（`ReceiverInterfaceSize.key(for: peer) == receiverKey`）；
    /// 2. 若 `receiverKey` 正是记住的上次车机 `lastReceiver`，经蓝牙先起、尚未在局域网认出身份的
    ///    同协议暂定 peer（`peer.origin == .bluetooth && peer.identity == nil`）也算这一台。
    public static func peer(
        _ peer: DiscoveredPeer,
        belongsTo receiverKey: String,
        lastReceiver: RememberedReceiver?
    ) -> Bool {
        if ReceiverInterfaceSize.key(for: peer) == receiverKey { return true }
        if peer.origin == .bluetooth,
            peer.identity == nil,
            let last = lastReceiver,
            ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity) == receiverKey,
            peer.sinkID.raw == last.sinkID
        {
            return true
        }
        return false
    }

    /// 一台车机名下保存的全部数据槽位。
    public enum Slot: String, CaseIterable, Sendable, Hashable {
        case lastReceiver
        case interfaceSize
        case microphone
        case autoConnect
        case bluetoothMarks
        case wifi
        /// 「用过的车机」那张表里它那一项（`RememberedCars`）：删了它，首页那张清单里就不再列着。
        case rememberedCar
    }

    private let store: any KeyValueStore
    private let carWiFi: (any CarWiFiStore)?

    public init(store: any KeyValueStore, carWiFi: (any CarWiFiStore)? = nil) {
        self.store = store
        self.carWiFi = carWiFi
    }

    /// 整组删除指定车机名下的全部数据（含钥匙串热点密码、蓝牙身份摘要、已连车机地址、热点网段与摘要及全部按车机设置）。
    ///
    /// 先删最容易失败的钥匙串热点：若钥匙串删除抛错则立即停止，其余数据不动并返回 `false`，不谎报删除成功。
    @discardableResult
    public func delete(receiverKey: String, endpoints: [String] = []) async -> Bool {
        let savedNetworkName = await carWiFi?.summaries()[receiverKey]?.networkName

        // 1. 先删钥匙串热点：失败即停，其余数据纹丝不动。
        if let carWiFi {
            do {
                try await carWiFi.clear(for: receiverKey)
            } catch {
                return false
            }
        }

        // 2. 收集与该车机关联的端点（在清 ReceiverMemory 之前取出，便于从 easyconn.connectedEndpoints.v1 精确移除）。
        // `ReceiverMemory.recentAddresses` 与 `easyconn.connectedEndpoints.v1` 均只存 IPv4 地址、不带车机身份：
        // 删除上次用过的车机时移除该协议最近端点宁可多删（若同协议另有第二台车机，下次扫网段仍可发现）。
        var endpointsToRemove = Set(endpoints.filter { !$0.isEmpty })
        let memory = ReceiverMemory(store: store)
        if let last = memory.lastUsed(),
            ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity) == receiverKey
        {
            endpointsToRemove.formUnion(memory.recentAddresses(for: SinkID(last.sinkID)))
        }
        removeConnectedEndpoints(endpointsToRemove)

        // 3. 若这台车机名下存过热点，一并清掉该热点的网段记录与最近上报摘要（不误伤别的车机热点）。
        if let ssid = savedNetworkName, !ssid.isEmpty {
            removeWiFiDigestMemory(for: ssid)
        }

        // 4. 逐槽清空其余按车机存储的数据。
        for slot in Slot.allCases {
            switch slot {
            case .lastReceiver:
                memory.forget(receiverKey: receiverKey)
            case .interfaceSize:
                InterfaceSizeStore(store: store).remove(for: receiverKey)
            case .microphone:
                ReceiverMicrophoneStore(store: store).remove(for: receiverKey)
            case .autoConnect:
                CarAutoConnectStore(store: store).remove(for: receiverKey)
            case .bluetoothMarks:
                store.set(nil, forKey: BluetoothCarConnector.marksKeyPrefix + receiverKey)
            case .wifi:
                break
            case .rememberedCar:
                RememberedCars(store: store).forget(key: receiverKey)
            }
        }
        return true
    }

    /// 查询某台车机当前在全部槽位中哪些仍存有数据（供单测核空）。
    public func storedSlots(for receiverKey: String) async -> Set<Slot> {
        var present = Set<Slot>()
        for slot in Slot.allCases where await hasData(slot: slot, for: receiverKey) {
            present.insert(slot)
        }
        return present
    }

    private func removeConnectedEndpoints(_ targets: Set<String>) {
        guard !targets.isEmpty,
            let data = store.data(forKey: Self.connectedEndpointsKey),
            var list = try? JSONDecoder().decode([String].self, from: data)
        else { return }
        let before = list.count
        list.removeAll { targets.contains($0) }
        guard list.count != before else { return }
        store.set(list.isEmpty ? nil : try? JSONEncoder().encode(list), forKey: Self.connectedEndpointsKey)
    }

    private func removeWiFiDigestMemory(for ssid: String) {
        let digest = Self.sha256Hex(ssid)
        if let data = store.data(forKey: Self.lastReportedWiFiDigestKey),
            let text = String(data: data, encoding: .utf8),
            text == digest
        {
            store.set(nil, forKey: Self.lastReportedWiFiDigestKey)
        }
        if let data = store.data(forKey: Self.wifiSubnetsKey),
            var map = try? JSONDecoder().decode([String: String].self, from: data),
            map.removeValue(forKey: digest) != nil
        {
            store.set(map.isEmpty ? nil : try? JSONEncoder().encode(map), forKey: Self.wifiSubnetsKey)
        }
    }

    /// 与 `CarPlayLastReportedWiFiStore.digest(for:)` 同算法的 SHA-256 小写十六进制摘要。
    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    private func hasData(slot: Slot, for receiverKey: String) async -> Bool {
        switch slot {
        case .lastReceiver:
            return ReceiverMemory(store: store).hasData(for: receiverKey)
        case .interfaceSize:
            return InterfaceSizeStore(store: store).contains(receiverKey)
        case .microphone:
            return ReceiverMicrophoneStore(store: store).contains(receiverKey)
        case .autoConnect:
            return CarAutoConnectStore(store: store).contains(receiverKey)
        case .bluetoothMarks:
            return store.data(forKey: BluetoothCarConnector.marksKeyPrefix + receiverKey) != nil
        case .wifi:
            guard let carWiFi else { return false }
            return await carWiFi.summaries()[receiverKey] != nil
        case .rememberedCar:
            return RememberedCars(store: store).all().contains { $0.key == receiverKey }
        }
    }
}
