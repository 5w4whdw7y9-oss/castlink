#if canImport(Security)
import CarPlaySameDevice
import CastLinkPorts
import Foundation

/// 配件身份放在一个目录里（`certificate.p7b`、`leaf.cer`、`private.x963` 三个文件）时的身份存储。
///
/// 建的时候读一次：拿这三个文件试着建签名器（它会自验证书和私钥是一套）。建得起来就是「已导入」，
/// 之后签名器一直用内存里那份，不再碰磁盘；建不起来就是「没有」，并留下一个原因类别。状态定下之后不变。
///
/// 证书永远不进仓库、不进安装包：这个目录在仓库之外（开发机上是 `~/.mfi-cert`，手机上是 App 自己的数据目录，
/// 由电脑在安装之后放进去）。
public struct FileCarPlayIdentity: CarPlayIdentityStore {
    /// 为什么用不了。只有类别；写进诊断的就是 `rawValue`，不带文件里的任何内容，也不带系统给的说明文字。
    public enum Problem: String, Sendable, Equatable, CaseIterable {
        case missingFile = "missing_file"
        case fileTooLarge = "file_too_large"
        /// 私钥文件的长度不对。
        case privateKeyMalformed = "private_key_malformed"
        /// 长度对，但系统不认它是一把私钥。
        case privateKeyRejected = "private_key_rejected"
        case certificateUnreadable = "certificate_unreadable"
        /// 证书和私钥不是一套。
        case certificateKeyMismatch = "certificate_key_mismatch"
        /// 自验时签不出名。
        case selfCheckFailed = "self_check_failed"
        case other
    }

    public let status: CarPlayIdentityStatus
    public let mountConfig: CarPlayIdentityMountConfig
    /// 已导入时有；没有身份时为 nil。
    public let signer: KeychainCarPlayAuthSigner?
    public let problem: Problem?
    /// 缺的或太大的是哪个文件（三个固定文件名之一）；别的原因为 nil。
    public let problemFile: String?

    public init(directory: URL) {
        mountConfig = CarPlayIdentityMountConfig(directoryURL: directory)
        do {
            signer = try KeychainCarPlayAuthSigner(directory: directory.path)
            status = .imported(Self.newestModification(in: directory, of: mountConfig.requiredFileNames))
            problem = nil
            problemFile = nil
        } catch {
            signer = nil
            status = .missing
            (problem, problemFile) = Self.classify(error)
        }
    }

    /// 写进诊断的一笔：有没有身份、没有的话是哪一类原因。
    public func note(to notes: (any DiagnosticNotes)?) {
        guard let notes else { return }
        var fields = [DiagnosticNote.Field("status", signer == nil ? "missing" : "imported")]
        if let problem { fields.append(DiagnosticNote.Field("problem", problem.rawValue)) }
        if let problemFile { fields.append(DiagnosticNote.Field("file", problemFile)) }
        notes.record(DiagnosticNote(topic: "carplay.identity", fields: fields))
    }

    static func classify(_ error: any Error) -> (Problem, String?) {
        guard let failure = error as? KeychainCarPlayAuthSigner.Failure else { return (.other, nil) }
        switch failure {
        case .missing(let file): return (.missingFile, file)
        case .tooLarge(let file, _): return (.fileTooLarge, file)
        case .malformedPrivateKey: return (.privateKeyMalformed, nil)
        case .keyCreationFailed: return (.privateKeyRejected, nil)
        case .leafUnreadable, .leafHasNoPublicKey: return (.certificateUnreadable, nil)
        case .certificateKeyMismatch: return (.certificateKeyMismatch, nil)
        case .signingFailed: return (.selfCheckFailed, nil)
        }
    }

    /// 三个文件里最晚的修改时间，当作「什么时候导入的」。读不到时间就用现在。
    private static func newestModification(in directory: URL, of names: [String]) -> Date {
        let dates = names.compactMap { name -> Date? in
            let path = directory.appendingPathComponent(name).path
            return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
        return dates.max() ?? Date()
    }
}
#endif
