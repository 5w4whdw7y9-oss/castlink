import CastLinkPorts
import Foundation

/// 键值存储端口的仿真实现：数据只在内存里。同一个实例交给先后两个被测对象，就是「重启后读回」。
public final class InMemoryKeyValueStore: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data]

    public init(_ values: [String: Data] = [:]) {
        self.values = values
    }

    /// 当前存着的键，按字典序。
    public var keys: [String] { lock.withLock { values.keys.sorted() } }

    public func data(forKey key: String) -> Data? {
        lock.withLock { values[key] }
    }

    public func set(_ data: Data?, forKey key: String) {
        lock.withLock { values[key] = data }
    }

    public func removeKeys(withPrefix prefix: String) {
        lock.withLock {
            for key in values.keys where key.hasPrefix(prefix) {
                values.removeValue(forKey: key)
            }
        }
    }

    public func removeKeys(withPrefixes prefixes: [String], keeping keptKeys: Set<String>) {
        lock.withLock {
            for key in Array(values.keys)
            where prefixes.contains(where: { key.hasPrefix($0) }) && !keptKeys.contains(key) {
                values.removeValue(forKey: key)
            }
        }
    }

    public func removeAll(keeping keptKeys: Set<String>) {
        lock.withLock {
            for key in Array(values.keys) where !keptKeys.contains(key) {
                values.removeValue(forKey: key)
            }
        }
    }
}
