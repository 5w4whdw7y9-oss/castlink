import CastLinkAppCore
import CastLinkPorts
import Foundation

/// 配件证书在界面上的三处：设置里那一组、首页顶上
/// 「先说这个」的那一组、「关于」里那一行。
///
/// 三处都看快照里的 `accessoryIdentity`：它是空的（组合根没接这件事）时三处都不出现，App 和原来一个样。
/// **安装包里带着证书、用得了时三处也都不出现**：这种包里证书看不到、也换不了，不拿它占地方；
/// 装的是哪一种包看诊断记录（`cast.identity status=bundled`）。界面上只说有没有、哪天到哪天，
/// 不出现证书里的任何内容。

/// 设置里「配件证书」那一组：一行状态，下面是能做的几件。只在安装包没带证书时出现。
public struct CertificateSection: Sendable, Equatable {
    public enum Action: Sendable, Hashable {
        /// 打开文件选择：选证书链和私钥两个文件，或者一个装着它们的压缩包；可以分几次选。
        case chooseFiles
        /// 移除已导入的那一套（先问一句）。
        case remove
        /// 再读一次状态（这一刻读不出时）。
        case readAgain
    }

    public struct Button: Sendable, Equatable {
        public let action: Action
        public let title: String
        public let isDestructive: Bool

        public init(action: Action, title: String, isDestructive: Bool) {
            self.action = action
            self.title = title
            self.isDestructive = isDestructive
        }
    }

    /// 状态那一行的标题。这一组不另写组标题，名字就在这一行上。
    public let title: String
    /// 标题下面一行：证书上的日期（「有效期至 …」，还没生效的「… 起生效」）。没导入、读不出、日期读不懂时为 nil。
    public let detail: String?
    /// 那一行右边的值：未导入 / 已导入 / 已过期 / 尚未生效 / 暂时无法读取。
    public let value: String
    /// 要用户留意的（已过期、尚未生效、暂时无法读取）：值画成提醒的颜色。
    public let warns: Bool
    public let buttons: [Button]
    /// 选好的文件正在读（`CertificateImportFlow.isReading`）时的那一句；没在读为 nil。
    public let reading: String?
    /// 一个个选的时候：已经选了哪几样、还差哪几样。没在选、或者两样都齐了为 nil。
    public let progress: String?
    /// 这一次导入、移除没成的那一句；没有为 nil。正在读的时候不出：那是上一次的。
    public let problem: String?
    public let footer: String
    /// 点「移除」时先问的那一句。
    public let removeMessage: String

    /// 按钮点不点得了：读着的时候都点不了（按钮留在原处，布局不跳）。
    public var canAct: Bool { reading == nil }
}

/// 首页顶上那一组：没有证书（什么都投不了，先说这个），或者这一刻读不出。
public struct CertificateIssue: Sendable, Equatable {
    public let title: String
    public let message: String
    /// 能做的那一件；组合根没给导入的口子时为 nil（只说，不给按钮）。
    public let action: CertificateSection.Action?
    public let actionTitle: String?
    /// 没有证书时首页不列车机：一屏只说一件事，导入成了车机已经在列表里。读不出只是这一刻的事，车机照列。
    public let hidesReceivers: Bool
    /// 从这里选文件、一个个选的时候：已经选了哪几样、还差哪几样（和设置里那一组同一句）。
    public let progress: String?
    /// 这一次导入没成的那一句（和设置里那一组同一句）。
    public let problem: String?
    /// 这一组下面的小字：没有证书时说要选什么（和设置里那一组的页脚是同一句）；别的时候为 nil。
    public let footer: String?
    /// 选好的文件正在读时的那一句（和设置里那一组同一句）；没在读为 nil。
    public let reading: String?

    /// 按钮点不点得了：读着的时候点不了。
    public var canAct: Bool { reading == nil }

    public init(
        title: String, message: String, action: CertificateSection.Action?, actionTitle: String?,
        hidesReceivers: Bool, reading: String? = nil, progress: String? = nil, problem: String? = nil,
        footer: String? = nil
    ) {
        self.title = title
        self.message = message
        self.action = action
        self.actionTitle = actionTitle
        self.hidesReceivers = hidesReceivers
        self.reading = reading
        self.progress = progress
        self.problem = problem
        self.footer = footer
    }
}

/// 「关于」里那一行：装的是哪一种包、证书现在怎样。
public struct CertificateAboutRow: Sendable, Equatable {
    public let title: String
    public let value: String

    public init(title: String, value: String) {
        self.title = title
        self.value = value
    }
}

extension CastPresentation {
    /// 设置里那一组。快照里那一项是空的、或者安装包里带着证书时为 nil（这一组不出现）。
    /// - Parameters:
    ///   - importing: 用户最近一次选文件之后的情形（`AccessoryIdentityImporting.add`）；没在选时为 nil。
    ///   - reading: 选好的文件交出去了、那一头还没答（`CertificateImportFlow.isReading`）。
    ///   - canImport: 组合根给没给导入的口子；没给时只有状态，没有按钮。
    ///   - now: 拿来比证书上的起止日期。
    public func certificateSection(
        _ snapshot: CastSnapshot, importing: AccessoryIdentityImportOutcome? = nil, reading: Bool = false,
        canImport: Bool, now: Date, timeZone: TimeZone = .current
    ) -> CertificateSection? {
        guard let identity = snapshot.accessoryIdentity else { return nil }
        let progress = certificateProgress(importing)
        let problem = reading ? nil : importing?.problem.map(copy.certificateProblem)
        var detail: String?
        var buttons: [CertificateSection.Button] = []
        let footer: String
        switch identity {
        case .bundled:
            // 安装包里带着的那一套：设置里不出现这一组
            return nil
        case .missing:
            // 没有证书、也没有导入的口子：安装包里带着的那一份用不了（这种包不看导入的那一套，组合根不给口子）。
            // 这一组没有可做的事，不出；首页那一组会说
            guard canImport else { return nil }
            buttons = [.init(action: .chooseFiles, title: copy.certificateImport, isDestructive: false)]
            footer = copy.certificateMissingFooter
        case .imported(let validFrom, let validUntil):
            if let validFrom, validFrom > now {
                detail = copy.certificateValidFrom(copy.certificateDate(validFrom, timeZone: timeZone))
            } else if let validUntil {
                detail = copy.certificateValidUntil(copy.certificateDate(validUntil, timeZone: timeZone))
            }
            if canImport {
                buttons = [
                    .init(action: .chooseFiles, title: copy.certificateReplace, isDestructive: false),
                    .init(action: .remove, title: copy.certificateRemove, isDestructive: true),
                ]
            }
            // 投着的时候更换、移除，正在投的这一次不受影响：说一声几时生效
            footer =
                snapshot.session == nil
                ? copy.certificateImportedFooter
                : copy.sentences(copy.certificateImportedFooter, copy.certificateNextCast)
        case .unreadable:
            buttons = [.init(action: .readAgain, title: copy.retry, isDestructive: false)]
            footer = copy.certificateUnreadableBody
        }
        return CertificateSection(
            title: copy.certificateTitle, detail: detail,
            value: Self.certificateState(identity, now: now, copy),
            warns: Self.certificateWarns(identity, now: now), buttons: buttons,
            reading: reading ? copy.certificateReading : nil, progress: progress,
            problem: problem, footer: footer, removeMessage: copy.certificateRemoveMessage)
    }

    /// 一个个选的时候那一句：一样都没收下、两样都齐了（当场校验、存）、存好了都不说。
    private func certificateProgress(_ importing: AccessoryIdentityImportOutcome?) -> String? {
        guard let importing, !importing.stored, !importing.chosen.isEmpty, !importing.lacking.isEmpty else {
            return nil
        }
        return copy.certificateChosen(importing.chosen, lacking: importing.lacking)
    }

    /// 首页顶上那一组。正在投的时候不出（那一次用的是开头拿到的那一套，照常投着）；快照里那一项是空的、
    /// 证书拿得出来时为 nil。
    /// - Parameters:
    ///   - importing: 同 `certificateSection`：按钮就在这一组上，选了一样、没成，也在这里说。
    ///   - reading: 同 `certificateSection`。
    public func certificateIssue(
        _ snapshot: CastSnapshot, importing: AccessoryIdentityImportOutcome? = nil, reading: Bool = false,
        canImport: Bool
    ) -> CertificateIssue? {
        guard snapshot.session == nil, let identity = snapshot.accessoryIdentity else { return nil }
        switch identity {
        case .bundled, .imported:
            return nil
        case .missing:
            // 没有导入的口子：安装包里带着的那一份用不了，导入帮不上——不叫用户去导入，说缺少可用的证书、
            // 请确认装的版本（就是投屏因为没有证书失败时的那两句）。照样投不了，车机不列
            guard canImport else {
                return CertificateIssue(
                    title: copy.certificateUnavailableTitle, message: copy.reasonSuggestion(.identityMissing),
                    action: nil, actionTitle: nil, hidesReceivers: true)
            }
            return CertificateIssue(
                title: copy.certificateMissingTitle, message: copy.certificateMissingBody,
                action: .chooseFiles, actionTitle: copy.certificateImport,
                hidesReceivers: true, reading: reading ? copy.certificateReading : nil,
                progress: certificateProgress(importing),
                problem: reading ? nil : importing?.problem.map(copy.certificateProblem),
                footer: copy.certificateWhatToChoose)
        case .unreadable:
            return CertificateIssue(
                title: copy.certificateUnreadableTitle, message: copy.certificateUnreadableBody,
                action: .readAgain, actionTitle: copy.retry, hidesReceivers: false)
        }
    }

    /// 上一次是因为证书没投成的：重试是白试，那一行和详情的按钮换成去换证书、建议说证书此刻的情形；存好了接着投
    /// 那一台（`CastViewModel` 做）。
    ///
    /// | 失败原因 | 证书此刻 | 建议 | 按钮 |
    /// |---|---|---|---|
    /// | `identityMissing` | 已导入（存着的那一套读出来不是我们写的样子、系统不认那把私钥） | 请重新导入 MFi 证书。 | 更换 MFi 证书 |
    /// | `identityMissing` | 没有（少见：这时首页只有导入那一组） | 请导入 MFi 证书。 | 导入 MFi 证书 |
    /// | `identityRejected` | 已导入、证书上的日期已经过了 | MFi 证书已过期，请更换。 | 更换 MFi 证书 |
    ///
    /// 别的都是 nil，照平常的建议和「重试」：
    /// - 没有导入的口子（证书是装在包里的那一种）：换不了。
    /// - 这一刻只是读不出（`identityUnreadable`，或者状态是「暂时无法读取」）：过一会儿就好，不叫用户把好好的一套又导一遍。
    /// - 手机没接受、证书没过期（或者读不出日期）：不知道换一套有没有用。
    /// - 正在投：那一次失败不在屏上。
    struct CertificateFix: Equatable {
        /// 「更换」还是「导入」。
        let replacing: Bool
        let advice: String
    }

    func certificateFix(_ snapshot: CastSnapshot, canImport: Bool, now: Date) -> CertificateFix? {
        guard canImport, snapshot.session == nil, let failure = snapshot.lastFailure,
            let identity = snapshot.accessoryIdentity
        else { return nil }
        switch (failure.reason, identity) {
        case (.identityMissing, .imported):
            return CertificateFix(replacing: true, advice: copy.certificateReimportAdvice)
        case (.identityMissing, .missing):
            return CertificateFix(replacing: false, advice: copy.certificateImportAdvice)
        case (.identityRejected, .imported(_, let validUntil?)) where validUntil < now:
            return CertificateFix(replacing: true, advice: copy.certificateExpiredAdvice)
        default:
            return nil
        }
    }

    /// 「关于」里那一行。快照里那一项是空的、安装包里带着证书（用得了）时为 nil（不出现）；原来带着证书的包写
    /// 「内置」，已经不要了。包里那一份用不了的那一种没动，照旧写「不可用」。
    /// - Parameter canImport: 同 `certificateSection`。没有证书、又没有导入的口子时写「不可用」，不写「未导入」。
    public func certificateAbout(_ snapshot: CastSnapshot, canImport: Bool, now: Date) -> CertificateAboutRow?
    {
        guard let identity = snapshot.accessoryIdentity, identity != .bundled else { return nil }
        let value =
            identity == .missing && !canImport
            ? copy.certificateUnavailable : Self.certificateState(identity, now: now, copy)
        return CertificateAboutRow(title: copy.certificateTitle, value: value)
    }

    /// 状态那一行右边的值。过期的照样能用（手机认不认不知道），所以不拦，只直说。
    static func certificateState(_ identity: AccessoryIdentityStatus, now: Date, _ copy: CastCopy) -> String {
        switch identity {
        case .bundled: return copy.certificateBundled
        case .missing: return copy.certificateNotImported
        case .unreadable: return copy.certificateUnreadable
        case .imported(let validFrom, let validUntil):
            if let validFrom, validFrom > now { return copy.certificateNotYetValid }
            if let validUntil, validUntil < now { return copy.certificateExpired }
            return copy.certificateImported
        }
    }

    static func certificateWarns(_ identity: AccessoryIdentityStatus, now: Date) -> Bool {
        switch identity {
        case .bundled, .missing: return false
        case .unreadable: return true
        case .imported(let validFrom, let validUntil):
            if let validFrom, validFrom > now { return true }
            if let validUntil, validUntil < now { return true }
            return false
        }
    }
}
