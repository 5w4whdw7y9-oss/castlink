import CastLinkPorts
import Foundation

/// 键值存储端口的真实适配器：UserDefaults。
///
/// 传 App Group 标识（`group.…`）时，传同一个标识的几个进程读到同一份数据；不传则用进程自己的标准存储。
/// 传标识这条路当初是给主 App 和广播扩展共用设的；广播扩展已经随屏幕镜像那条路移除，现在 App 不传，
/// 用的是标准存储。App Group 没在工程里配好时系统不报错，只是各存各的——这个类查不出来，要在真机上验。
public final class UserDefaultsKeyValueStore: KeyValueStore, @unchecked Sendable {
    /// 所有实例共用一把锁，读写都在锁里。Apple 平台的 UserDefaults 文档明示线程安全，这把锁在那边是多余的；
    /// Linux 上的 UserDefaults（swift-corelibs-foundation）不是：实测 8 个线程各写各的键，刚写完就读，
    /// 20 轮里有 17 轮读到别的值。锁按进程设而不是按实例设，因为同一个套件可以被打开多次。
    private static let lock = NSLock()
    private let defaults: UserDefaults
    private let prefix: String
    private let domainName: String?

    /// - Parameters:
    ///   - suiteName: App Group 标识；nil 用 `UserDefaults.standard`。系统拒绝这个名字时返回 nil
    ///     （例如传了 App 自己的包标识）。
    ///   - keyPrefix: 加在每个键前面。默认不加：上层给的键名自己带着 `castlink.` 前缀。
    ///     与别的代码共用一个存储、又信不过对方的键名时才需要。
    public init?(suiteName: String? = nil, keyPrefix: String = "") {
        if let suiteName {
            guard let suite = UserDefaults(suiteName: suiteName) else { return nil }
            defaults = suite
            domainName = suiteName
        } else {
            defaults = .standard
            domainName = Bundle.main.bundleIdentifier
        }
        prefix = keyPrefix
    }

    public func data(forKey key: String) -> Data? {
        Self.lock.withLock { defaults.data(forKey: prefix + key) }
    }

    public func set(_ data: Data?, forKey key: String) {
        Self.lock.withLock {
            if let data {
                defaults.set(data, forKey: prefix + key)
            } else {
                defaults.removeObject(forKey: prefix + key)
            }
        }
    }

    public func removeKeys(withPrefix keyPrefix: String) {
        let fullPrefix = prefix + keyPrefix
        Self.lock.withLock {
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(fullPrefix) {
                defaults.removeObject(forKey: key)
            }
        }
    }

    public func removeKeys(withPrefixes prefixes: [String], keeping keptKeys: Set<String>) {
        let keptFull = Set(keptKeys.map { prefix + $0 })
        let ownedFull = prefixes.map { prefix + $0 }
        Self.lock.withLock {
            let candidates: [String]
            if let domainName, let domain = defaults.persistentDomain(forName: domainName) {
                candidates = Array(domain.keys)
            } else {
                candidates = Array(defaults.dictionaryRepresentation().keys)
            }
            for key in candidates {
                guard ownedFull.contains(where: { key.hasPrefix($0) }) else { continue }
                if keptFull.contains(key) { continue }
                defaults.removeObject(forKey: key)
            }
        }
    }

    public func removeAll(keeping keptKeys: Set<String>) {
        let keptFull = Set(keptKeys.map { prefix + $0 })
        Self.lock.withLock {
            let candidates: [String]
            if let domainName, let domain = defaults.persistentDomain(forName: domainName) {
                candidates = Array(domain.keys)
            } else {
                candidates = Array(defaults.dictionaryRepresentation().keys)
            }
            for key in candidates {
                if !prefix.isEmpty, !key.hasPrefix(prefix) { continue }
                if keptFull.contains(key) { continue }
                defaults.removeObject(forKey: key)
            }
        }
    }
}
