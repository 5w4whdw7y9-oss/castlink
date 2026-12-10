import Foundation

/// 小块持久化数据的键值存储端口。真实 = UserDefaults（`UserDefaultsKeyValueStore`；App 用的是进程自己的
/// 标准存储）；仿真 = 内存。
public protocol KeyValueStore: Sendable {
    func data(forKey key: String) -> Data?
    /// 写入；传 nil 即删除这个键。
    func set(_ data: Data?, forKey key: String)
    /// 删除所有以 `prefix` 开头的键（数据格式重置时清动态前缀键，如各台车机的蓝牙摘要）。
    func removeKeys(withPrefix prefix: String)
    /// 删除此存储中除 `keptKeys` 之外、且以 `prefixes` 中任一前缀开头的全部键
    /// （数据格式不一致时只清本 App 自己的键，不碰系统替 App 存的键）。
    func removeKeys(withPrefixes prefixes: [String], keeping keptKeys: Set<String>)
    /// 删除此存储中除 `keptKeys` 之外的全部键。
    func removeAll(keeping keptKeys: Set<String>)
}
