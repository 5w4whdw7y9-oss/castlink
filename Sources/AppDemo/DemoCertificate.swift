import CastLinkPorts
import Foundation

/// 演示模式里摆样子用的 MFi 证书情形（调试启动参数 `-CastLinkDemo -CastLinkDemoCertificate <情形>`）。
///
/// 演示世界平常不接这件事（`DemoWorld.init` 的 `accessoryIdentity` 没给），证书那三处——设置里那一组、首页顶上
/// 那一组、「关于」里那一行——在演示版里一处都不出现，模拟器里截不到。带上这个参数，演示世界照指定的情形答，
/// 界面就画出那一种包的样子：自带证书的包（界面上哪里都没有证书）和不带证书、要导入的包
/// （各种状态）。
///
/// 只是摆样子：不读任何证书文件、不碰钥匙串。点「导入」选了文件，答的总是「没有认得出的文件」。
public struct DemoCertificate: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        /// 安装包里带着、用得了。
        case bundled
        /// 没带，也没导入过。
        case missing
        /// 导入过，在有效期里。
        case imported
        /// 导入过，证书上的日期已经过了。
        case expired
        /// 导入过，这一刻读不出。
        case unreadable
    }

    public let kind: Kind

    public init(_ kind: Kind) {
        self.kind = kind
    }

    /// 启动参数后面那个词（参数本身由组合根在 `#if DEBUG` 里读）；不是上面那几个词时为 nil——演示世界照旧不接
    /// 这件事。
    public init?(word: String) {
        guard let kind = Kind(rawValue: word) else { return nil }
        self.kind = kind
    }

    /// 控制器来问时答什么。
    /// - Parameter asOf: 「已导入」「已过期」的起止日期照它算（前后各一年；过期的是一个月前到期），好让界面上的
    ///   日期和状态对得上。给启动的那一刻，别每次现取——日期写到天，跨了零点会变。
    public func status(asOf: Date) -> AccessoryIdentityStatus {
        let day: TimeInterval = 86_400
        switch kind {
        case .bundled: return .bundled
        case .missing: return .missing
        case .imported:
            return .imported(
                validFrom: asOf.addingTimeInterval(-365 * day), validUntil: asOf.addingTimeInterval(365 * day)
            )
        case .expired:
            return .imported(
                validFrom: asOf.addingTimeInterval(-395 * day), validUntil: asOf.addingTimeInterval(-30 * day)
            )
        case .unreadable: return .unreadable
        }
    }

    /// 给界面的导入口子。带着证书的包没有：和产品的组合根一样。
    public var importer: (any AccessoryIdentityImporting)? {
        switch kind {
        case .bundled: return nil
        case .missing, .imported, .expired, .unreadable: return Importer()
        }
    }

    private struct Importer: AccessoryIdentityImporting {
        func add(files: [URL]) async -> AccessoryIdentityImportOutcome {
            AccessoryIdentityImportOutcome(problem: .nothingRecognized)
        }

        func discardDraft() async {}

        func remove() async -> Bool { false }
    }
}
