/// 冷启动时各台的 Wi‑Fi 还没读出来就点了「开始投屏」：先读完再开投。
///
/// 读着的时候再点（连点、或者改点另一台）不另起一趟读，读完只投最后点的那一台，同一趟不投两回；读着的时候
/// 用户做了别的（停止、取消、按地址重试、手动连接、换投屏协议），读完不投。
public struct CastAfterWiFiRead<Row: Sendable>: Sendable {
    /// 读完要投的那一台；没有在等的为 nil。
    public private(set) var row: Row?

    public init() {}

    /// 点了「开始投屏」：要不要现在起一趟读。已经有一台在等读完的话只换成这一台，不另起。
    public mutating func tapped(_ row: Row) -> Bool {
        defer { self.row = row }
        return self.row == nil
    }

    /// 一趟读完了：该投的那一台。交出去就没了，后到的那一趟读完拿到的是 nil。
    public mutating func readFinished() -> Row? {
        defer { row = nil }
        return row
    }

    /// 读着的时候用户做了别的：读完不投。
    public mutating func cancel() { row = nil }
}
