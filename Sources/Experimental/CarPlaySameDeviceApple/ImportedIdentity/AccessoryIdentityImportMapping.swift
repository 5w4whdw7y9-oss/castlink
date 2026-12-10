import CastLinkPorts
import Foundation

/// 这一层更细的词，接到界面那个口子（`AccessoryIdentityImporting`）时并成界面分得开的那几种。
/// 界面上说法一样的不拆成两种；「还没凑齐」不是错。
extension AccessoryIdentityImportProblem {
    /// 暂存那一步的词。`incomplete`（还没凑齐）不算不对：nil，界面拿「已选择 / 尚缺」去说。
    init?(_ problem: AccessoryIdentityDraft.Problem) {
        switch problem {
        case .nothingRecognized: self = .nothingRecognized
        case .unsupportedPrivateKey: self = .unsupportedPrivateKey
        case .certificateUnreadable: self = .certificateUnreadable
        case .multipleIdentities: self = .multipleIdentities
        case .multipleIdentitiesInArchive: self = .multipleIdentitiesInArchive
        case .archiveTooLarge: self = .archiveTooLarge
        case .archiveUnreadable: self = .archiveUnreadable
        case .archiveEncrypted: self = .archiveEncrypted
        case .archiveUnsupported: self = .archiveUnsupported
        // 两种对不上界面说同一句「证书链与私钥不匹配。」
        case .certificateKeyMismatch, .leafNotInChain: self = .mismatch
        case .incomplete: return nil
        }
    }
}

extension AccessoryIdentityPart {
    init(_ part: AccessoryIdentityDraft.Part) {
        switch part {
        case .certificateChain: self = .certificateChain
        case .privateKey: self = .privateKey
        }
    }
}
