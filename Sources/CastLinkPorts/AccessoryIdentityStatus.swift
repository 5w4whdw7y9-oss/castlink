import Foundation

/// App 里的配件证书此刻是什么情形。
///
/// 界面拿它说明（设置里那一行、首页头一组、「关于」）；控制器拿它决定上次用的接收端出现时自动连不连——拿不出
/// 证书的时候连了也是当场失败一遍。
///
/// 只说「有没有、哪来的、哪天到哪天」，不带证书的任何内容。过没过期这里不判：两个日期原样交给界面。
public enum AccessoryIdentityStatus: Sendable, Equatable {
    /// 安装包里带着的那一套。
    case bundled
    /// 用户在设置里导入的那一套。起止日期是导入时从证书里读出来存着的，读不出为 nil。
    case imported(validFrom: Date?, validUntil: Date?)
    /// 没有：安装包里没带，也没导入过。
    case missing
    /// 说不上有没有：存着导入那一套的地方这一刻读不出来（重启之后还没解锁过手机之类）。过一会儿再问可能就好了
    /// ——不能因此叫用户重新导入。
    case unreadable

    /// 此刻拿不拿得出一套来开投。
    public var isUsable: Bool {
        switch self {
        case .bundled, .imported: return true
        case .missing, .unreadable: return false
        }
    }

    /// 写进诊断记录的那个固定的词（不带日期）。
    public var word: String {
        switch self {
        case .bundled: return "bundled"
        case .imported: return "imported"
        case .missing: return "missing"
        case .unreadable: return "unreadable"
        }
    }
}
