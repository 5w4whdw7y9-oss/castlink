/// 系统的服务发现里，一台实例的某一步（解析它的主机名和端口、查它的地址）出了错之后怎么办：隔一会儿再试，
/// 接连试够了就不试了——等它下一次被系统报上来再从头试。
///
/// 为什么要它：那两步出错时原来只是不理，查询句柄也不放。解析那一步因此永远停在「听到了名字」上：句柄占着，
/// 之后同一个名字再被报上来也不会重新解析，这台车机再也进不了列表。刚连上车机热点、
/// 网络还没稳的那一会儿正是容易出错的时候。
struct DNSSDRetry: Equatable, Sendable {
    /// 接连出错几次之后不再试。
    static let limit = 5
    /// 出错之后隔多久再试。
    static let delayMillis = 1_000

    private(set) var failures = 0

    /// 出了一次错：返回隔多少毫秒再试；试够了返回 nil。
    mutating func failed() -> Int? {
        failures += 1
        return failures <= Self.limit ? Self.delayMillis : nil
    }

    /// 这一步成了，或者要从头试了：之前的不算。
    mutating func reset() {
        failures = 0
    }
}
