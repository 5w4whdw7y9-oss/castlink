import CastLinkCore
import CastLinkPorts
import Foundation

/// 每台接收端自己说的「有没有麦克风」记在这里（JSON 进键值存储）。最近动过的排前面，最多留 `maxEntries` 台。
/// 认接收端用的键和「屏幕 DPI」那一份一样（`ReceiverInterfaceSize.key(for:)`）：没有稳定身份的
/// 接收端同一种协议共用一条。
///
/// 只存键和一个真假——不存名称、地址、凭据。接收端没说过的不在里面（读出来是 nil：不知道）。给谁用：没有
/// 麦克风的车机上语音助手要换一条路；车机有没有麦克风
/// 要连上了才知道，所以这一次连上时记下，**下一次**给这一台造内容源时带上（`SourceRequest.receiverHasMicrophone`）。
struct ReceiverMicrophoneStore: Sendable {
    static let key = "castlink.receiverMicrophones"
    static let maxEntries = RememberedCars.limit

    private let store: any KeyValueStore

    init(store: any KeyValueStore) {
        self.store = store
    }

    /// 存进去的样子。
    private struct Entry: Codable, Equatable {
        let receiver: String
        var hasMicrophone: Bool
    }

    /// 这一台上次说的有没有麦克风；没说过（或者存档读不出来）为 nil。
    func hasMicrophone(_ peer: DiscoveredPeer) -> Bool? {
        let key = ReceiverInterfaceSize.key(for: peer)
        return entries().first { $0.receiver == key }?.hasMicrophone
    }

    /// 这一台这一次说的。和记着的一样时不写存储、也不往前挪。返回有没有变。
    @discardableResult
    func remember(_ hasMicrophone: Bool, of peer: DiscoveredPeer) -> Bool {
        // 扫描到的车机名下什么都不记（`ReceiverInterfaceSize.isKept`）。
        guard ReceiverInterfaceSize.isKept(peer) else { return false }
        let key = ReceiverInterfaceSize.key(for: peer)
        var all = entries()
        let index = all.firstIndex { $0.receiver == key }
        if let index, all[index].hasMicrophone == hasMicrophone { return false }
        if let index { all.remove(at: index) }
        all.insert(Entry(receiver: key, hasMicrophone: hasMicrophone), at: 0)
        store.set(try? JSONEncoder().encode(Array(all.prefix(Self.maxEntries))), forKey: Self.key)
        return true
    }

    /// 读不出来（没存过、存档损坏）就当没有。
    private func entries() -> [Entry] {
        guard let stored = store.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: stored)) ?? []
    }

    func receivers() -> [String] {
        entries().map(\.receiver)
    }

    func contains(_ key: String) -> Bool {
        entries().contains { $0.receiver == key }
    }

    func remove(for key: String) {
        var all = entries()
        let before = all.count
        all.removeAll { $0.receiver == key }
        if all.count != before {
            store.set(all.isEmpty ? nil : try? JSONEncoder().encode(all), forKey: Self.key)
        }
    }
}
