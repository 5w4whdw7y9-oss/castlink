#if canImport(Security)
import CarPlaySameDevice
import CastLinkPorts
import Foundation

extension KeychainCarPlayAuthSigner {
    /// 拿导入的一套建签名器。建的时候照样让系统验一遍：这 97 个字节是不是一把它肯用的钥匙、
    /// 拿它签出来的东西用叶证书验不验得过。
    ///
    /// 交给系统的是私钥的一份拷贝，建完就地清零；包在自己的自动释放池里，是为了清的时候桥接出去的
    /// 临时对象已经都放掉了（不然清掉的是新拷出来的那一份）。系统自己留在钥匙对象里的那一份我们管不到。
    public static func make(identity: AccessoryIdentity) throws -> KeychainCarPlayAuthSigner {
        var key = identity.privateKey.withBytes { Data($0) }
        defer { SecretBytes.wipe(&key) }
        return try autoreleasepool {
            try KeychainCarPlayAuthSigner(
                certificateChain: identity.certificateChain, leafCertificate: identity.leaf.der,
                privateKeyX963: key)
        }
    }
}

/// 不带证书的安装包运行时用的配件身份：**每次开投现从钥匙串取、现建签名器**。
///
/// 和安装包里带着的那一种（`FileCarPlayIdentity`）给内容源的是同样两样：一个「有 / 没有」的状态，
/// 一个可有可无的签名器。区别是这一种不在启动时定死——导入、更换、移除之后，下一次开投取到的就是新的；
/// 正投着的那一次接着用它开头取到的这一份。
public struct ImportedCarPlayIdentity: CarPlayIdentityStore {
    /// 为什么用不了。只有类别；写进诊断的就是 `rawValue`。
    public enum Problem: String, Sendable, Equatable, CaseIterable {
        /// 钥匙串这一刻读不出（重启后还没解锁过之类）。**不是没有**：那一项原样不动，过后再读。
        case keychainReadFailed = "keychain_read_failed"
        /// 读出来了，但不是我们写的样子。
        case storedRecordUnreadable = "stored_record_unreadable"
        /// 系统不认那 97 个字节是一把私钥。
        case privateKeyRejected = "private_key_rejected"
        case certificateUnreadable = "certificate_unreadable"
        /// 签出来的东西拿叶证书验不过。
        case certificateKeyMismatch = "certificate_key_mismatch"
        case selfCheckFailed = "self_check_failed"
        case other

        init(_ problem: FileCarPlayIdentity.Problem) {
            switch problem {
            case .privateKeyMalformed, .privateKeyRejected: self = .privateKeyRejected
            case .certificateUnreadable: self = .certificateUnreadable
            case .certificateKeyMismatch: self = .certificateKeyMismatch
            case .selfCheckFailed: self = .selfCheckFailed
            case .missingFile, .fileTooLarge, .other: self = .other
            }
        }
    }

    public let status: CarPlayIdentityStatus
    public let mountConfig: CarPlayIdentityMountConfig
    /// 取到并且建得起来时有。
    public let signer: KeychainCarPlayAuthSigner?
    /// 没有签名器、又不是「从没导入过」时：为什么。
    public let problem: Problem?
    /// 钥匙串读错时系统给的状态码。
    public let keychainStatus: Int32?
    /// 叶证书的起止时刻。过没过期这里不判，只带出去给界面标（过期不拦）。
    public let validity: AccessoryIdentityValidity?

    /// 这一刻读不到，不是没有：界面给「重试」，不给「导入」。
    public var isTemporarilyUnreadable: Bool { problem == .keychainReadFailed }

    private init(
        status: CarPlayIdentityStatus = .missing, signer: KeychainCarPlayAuthSigner? = nil,
        problem: Problem? = nil, keychainStatus: Int32? = nil, validity: AccessoryIdentityValidity? = nil
    ) {
        self.status = status
        mountConfig = CarPlayIdentityMountConfig()
        self.signer = signer
        self.problem = problem
        self.keychainStatus = keychainStatus
        self.validity = validity
    }

    /// 现取现建。取出来的私钥建完签名器就清零；长期留着的只有系统的钥匙对象。
    public static func resolve(from store: KeychainAccessoryIdentityStore) -> ImportedCarPlayIdentity {
        let stored: (identity: AccessoryIdentity, importedAt: Int64)?
        do {
            stored = try store.load()
        } catch KeychainAccessoryIdentityStore.Failure.readFailed(let status) {
            return ImportedCarPlayIdentity(
                status: .unreadable, problem: .keychainReadFailed, keychainStatus: status)
        } catch {
            return ImportedCarPlayIdentity(problem: .storedRecordUnreadable)
        }
        guard let stored else { return ImportedCarPlayIdentity() }
        defer { stored.identity.privateKey.wipe() }
        do {
            let signer = try KeychainCarPlayAuthSigner.make(identity: stored.identity)
            return ImportedCarPlayIdentity(
                status: .imported(Date(timeIntervalSince1970: TimeInterval(stored.importedAt))),
                signer: signer, validity: stored.identity.leaf.validity)
        } catch {
            return ImportedCarPlayIdentity(problem: Problem(FileCarPlayIdentity.classify(error).0))
        }
    }

    /// 写进诊断的一笔：有没有、没有的话是哪一类原因。和安装包里带着的那一种同一个主题，多一项 `source=imported`。
    public func note(to notes: (any DiagnosticNotes)?) {
        guard let notes else { return }
        // 这一刻读不出的写 `unreadable`，不写 `missing`：只看 `status` 的人不会把「读不出」读成「没有」，和控制器的
        // `cast.identity status=unreadable`、内容源的 `carplay.same_device.identity_unreadable` 说法一样。
        let word: String
        switch status {
        case .imported: word = "imported"
        case .unreadable: word = "unreadable"
        case .missing: word = "missing"
        }
        var fields = [DiagnosticNote.Field("status", word), DiagnosticNote.Field("source", "imported")]
        if let problem { fields.append(DiagnosticNote.Field("problem", problem.rawValue)) }
        if let keychainStatus { fields.append(DiagnosticNote.Field("osStatus", String(keychainStatus))) }
        notes.record(DiagnosticNote(topic: "carplay.identity", fields: fields))
    }
}

/// 这个进程用哪一套配件证书、此刻是什么情形。
public enum AccessoryIdentityOrigin {
    /// 控制器问「配件证书此刻是什么情形」时的回答。
    ///
    /// - 安装包里带着、读得出、验得过：「内置」，这个进程里就定死用它，不看钥匙串。
    /// - 安装包里带着那个目录却用不了（打包脚本把过关，按说到不了这里）：照「没有」算——**不悄悄退到导入的
    ///   那一套上**，两套不混用；包里那一份哪里不对记在 `carplay.identity` 里。
    /// - 安装包里没带：看导入的那一项（只问属性）。
    ///
    /// - bundleCarriesIdentity: 安装包里有没有 `AccessoryIdentity/` 这个目录。
    public static func status(
        bundled: FileCarPlayIdentity, bundleCarriesIdentity: Bool, imported: KeychainAccessoryIdentityStore
    ) -> AccessoryIdentityStatus {
        if bundled.signer != nil { return .bundled }
        if bundleCarriesIdentity { return .missing }
        return imported.status()
    }

    /// 每次开投时按下面的次序取这一趟投屏用的配件身份与签名器：
    /// - 安装包带着且可用：定死用包内那一份，**绝不触碰钥匙串**（`imported` 闭包不调用，零额外等待）；
    /// - 安装包带着 `AccessoryIdentity/` 目录却坏了：按缺失收场，**绝不悄悄退回钥匙串**；
    /// - 安装包没带证书：每次开投现从钥匙串取、现建签名器并记一笔 `carplay.identity`。
    public static func resolveForCast(
        bundled: FileCarPlayIdentity,
        bundleCarriesIdentity: Bool,
        imported: () -> ImportedCarPlayIdentity,
        notes: (any DiagnosticNotes)? = nil
    ) -> (store: any CarPlayIdentityStore, signer: (any CarPlayAuthSigner)?) {
        if let signer = bundled.signer {
            return (bundled, signer)
        }
        if bundleCarriesIdentity {
            return (bundled, nil)
        }
        let resolved = imported()
        resolved.note(to: notes)
        return (resolved, resolved.signer)
    }
}

/// 设置里「导入」的最后一步。
public enum AccessoryIdentityImport {
    public enum Failure: Error, Equatable, Sendable {
        /// 还没凑齐，或者凑齐的在字节上就不是一套。
        case draft(AccessoryIdentityDraft.Problem)
        /// 字节上是一套，系统不认：私钥建不起来、证书读不出、签出来的验不过。
        case rejected(ImportedCarPlayIdentity.Problem)
        /// 存不进钥匙串。带系统的状态码（有的话）。
        case notStored(status: Int32?)

        /// 写进诊断的类别词。
        public var word: String {
            switch self {
            case .draft(let problem): return problem.rawValue
            case .rejected(let problem): return problem.rawValue
            case .notStored: return "keychain_write_failed"
            }
        }
    }

    /// 核对是一套 → 让系统验一遍 → 存成钥匙串里的一项 → 清掉暂存。
    ///
    /// **全有或全无**：全过了才写，而且只写一次；哪一步不过，钥匙串里现有的那一套原样不动，
    /// 暂存也原样留着（用户可以换一个文件再来）。成了之后暂存当场清掉。
    /// 记一笔 `carplay.identity.import outcome=stored|refused [problem=] [osStatus=]`：只有类别词和状态码。
    public static func commit(
        _ draft: inout AccessoryIdentityDraft, to store: KeychainAccessoryIdentityStore, now: Date = Date(),
        notes: (any DiagnosticNotes)? = nil
    ) -> Result<AccessoryIdentityRecord.Summary, Failure> {
        let outcome = attempt(draft, store: store, now: now)
        var fields: [DiagnosticNote.Field]
        switch outcome {
        case .success:
            draft.wipe()
            fields = [DiagnosticNote.Field("outcome", "stored")]
        case .failure(let failure):
            fields = [
                DiagnosticNote.Field("outcome", "refused"), DiagnosticNote.Field("problem", failure.word),
            ]
            if case .notStored(let status?) = failure {
                fields.append(DiagnosticNote.Field("osStatus", String(status)))
            }
        }
        notes?.record(DiagnosticNote(topic: "carplay.identity.import", fields: fields))
        return outcome
    }

    private static func attempt(
        _ draft: AccessoryIdentityDraft, store: KeychainAccessoryIdentityStore, now: Date
    ) -> Result<AccessoryIdentityRecord.Summary, Failure> {
        let identity: AccessoryIdentity
        switch draft.assembled() {
        case .success(let assembled): identity = assembled
        case .failure(let problem): return .failure(.draft(problem))
        }
        do {
            _ = try KeychainCarPlayAuthSigner.make(identity: identity)
        } catch {
            return .failure(.rejected(ImportedCarPlayIdentity.Problem(FileCarPlayIdentity.classify(error).0)))
        }
        let summary = AccessoryIdentityRecord.Summary(
            importedAt: Int64(now.timeIntervalSince1970), validity: identity.leaf.validity)
        do {
            try store.store(identity, summary: summary)
        } catch KeychainAccessoryIdentityStore.Failure.writeFailed(let status) {
            return .failure(.notStored(status: status))
        } catch {
            return .failure(.notStored(status: nil))
        }
        return .success(summary)
    }
}
#endif
