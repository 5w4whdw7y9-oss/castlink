import Foundation

/// 「快捷指令」和自动化用 URL 打开 CastLink 时认的那两条链接：`castlink://start`、`castlink://stop`。
///
/// 只认 scheme 和主机名，别的都不管：大小写不敏感；带不带结尾的 `/`、带不带查询串都一样
/// （`castlink://Stop/`、`castlink://start?from=shortcut` 都算）。别的 scheme、别的主机一律不认——
/// 系统也可能因为别的原因把这个 App 拎起来，那时什么都不该做。
public enum CastShortcutLink {
    /// `Info.plist` 里登记的 scheme。
    public static let scheme = "castlink"
    /// 展示给用户的那两条链接原样写在这里：设置页照它显示、长按拷走的也是它。
    public static let start = "castlink://start"
    public static let stop = "castlink://stop"

    public static var startURL: URL { URL(string: start)! }
    public static var stopURL: URL { URL(string: stop)! }

    /// 链接要办的那件事。
    public enum Command: Sendable, Equatable {
        /// 向上次用的那一台车机开始投屏。
        case start
        /// 停掉正在进行的投屏。
        case stop
    }

    /// 认出链接；不认识的为 nil。
    public static func command(for url: URL) -> Command? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        // 结尾多一个斜杠算同一个（自动化里手写的人会这么写），别的路径不算——`castlink://start/stop` 是别的意思
        guard url.path.isEmpty || url.path == "/" else { return nil }
        switch url.host?.lowercased() {
        case "start": return .start
        case "stop": return .stop
        default: return nil
        }
    }
}
