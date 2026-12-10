import Foundation

/// 记住最近向手机发过查询的 CarLife 车机（纯逻辑，时间由调用方给）。
///
/// 主动发查询的车机每隔一会儿问一次，直到连上为止。问过的记下来，过了 `ttlNanos` 没再问就算走了。
/// 这样设备列表里能按地址列出「此刻正在找手机的车机」。
public struct CarLifePeerTracker: Sendable, Equatable {
    /// 多久没再收到查询就算车机走了。真实车机多久问一次没有实测过，这里按「漏掉几次也不至于闪」取 10 秒。
    public let ttlNanos: Int64
    /// 最多同时记多少台（防别的设备伪造一堆来源把表撑大）。
    public let capacity: Int
    private var lastSeen: [String: Int64] = [:]

    public init(ttlNanos: Int64 = 10_000_000_000, capacity: Int = 64) {
        self.ttlNanos = max(1, ttlNanos)
        self.capacity = max(1, capacity)
    }

    /// 此刻记着的车机地址，按地址文本排序。
    public var hosts: [String] { lastSeen.keys.sorted() }

    /// 记一次来自 `host` 的查询。返回 true 表示这台车机是新出现的；已记着的只刷新时间。
    /// 表满了时新来的不记（返回 false），已记着的照常刷新。
    public mutating func sawQuery(from host: String, nowNanos: Int64) -> Bool {
        if lastSeen[host] != nil {
            lastSeen[host] = nowNanos
            return false
        }
        guard lastSeen.count < capacity else { return false }
        lastSeen[host] = nowNanos
        return true
    }

    /// 把到期的清掉并返回它们（按地址文本排序）。
    public mutating func expire(nowNanos: Int64) -> [String] {
        let gone = lastSeen.filter { nowNanos - $0.value >= ttlNanos }.keys.sorted()
        for host in gone { lastSeen[host] = nil }
        return gone
    }

    /// 最早一台到期的时刻；一台都没有时为 nil。
    public var nextExpiryNanos: Int64? {
        lastSeen.values.min().map { $0 + ttlNanos }
    }
}
