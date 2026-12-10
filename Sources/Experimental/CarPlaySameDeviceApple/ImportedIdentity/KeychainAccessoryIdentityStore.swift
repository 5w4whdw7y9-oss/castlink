#if canImport(Security)
import CastLinkPorts
import Foundation
import Security

/// 导入的配件身份在钥匙串里的那一项。
///
/// 一整套存成**一项**（通用口令那一类）：内容是 `AccessoryIdentityRecord` 拼的那一份（证书链 + 私钥），
/// 另有一个不保密的属性放 `AccessoryIdentityRecord.Summary`（导入时刻、证书的起止时刻）。
///
/// 和配对身份、车机 Wi‑Fi 那两项同样的规矩（`KeychainCarPlayPairingIdentityStorage`）：
/// - 只在本机：`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`；不设同步，也不会随备份恢复到别的手机上。
///   选「首次解锁后」而不是「解锁时」：App 可能在锁屏时被系统拉起来接着投，那时也要读得到。
/// - 只有「没有这一项」才算没有；别的错（重启后还没解锁过的 `-25308` 之类）一律当读错，
///   上层不能把它当成「没导入」而去覆盖好好的一套。
/// - 换是一次原地更新，不存在换了一半；写不进去时原来那一项原样不动。
/// - 错误只带系统的状态码，不带任何内容。
public final class KeychainAccessoryIdentityStore: @unchecked Sendable {
    public static let defaultService = "com.castlink.carplay.identity"
    public static let defaultAccount = "default"

    public enum Failure: Error, Sendable, Equatable {
        case readFailed(status: Int32)
        case writeFailed(status: Int32)
        case deleteFailed(status: Int32)
        case unexpectedItemFormat
        /// 读出来了，但不是我们写的样子：记号、版本、长度不对，或者证书链里没有和私钥对得上的证书。
        case recordUnreadable
    }

    /// 那一项在不在、带着什么日期。**只问属性，不取内容**——私钥不进内存。
    public enum Presence: Equatable, Sendable {
        case missing
        /// 在。日期那一小段读不出时是 nil（内容照样可以用）。
        case stored(AccessoryIdentityRecord.Summary?)
        /// 这一刻问不出来。带系统的状态码。
        case unreadable(status: Int32)
    }

    typealias Backend = KeychainCarPlayPairingIdentityStorage.Backend

    public let service: String
    public let account: String
    private let backend: any Backend
    private let lock = NSLock()

    public convenience init(
        service: String = KeychainAccessoryIdentityStore.defaultService,
        account: String = KeychainAccessoryIdentityStore.defaultAccount
    ) {
        self.init(
            service: service, account: account, backend: KeychainCarPlayPairingIdentityStorage.SystemBackend()
        )
    }

    init(service: String, account: String, backend: any Backend) {
        self.service = service
        self.account = account
        self.backend = backend
    }

    public func presence() -> Presence {
        lock.withLock { () -> Presence in
            var query = baseQuery()
            query[kSecReturnAttributes] = kCFBooleanTrue
            query[kSecMatchLimit] = kSecMatchLimitOne
            let (status, item) = backend.copyMatching(query)
            if status == errSecItemNotFound { return .missing }
            guard status == errSecSuccess else { return .unreadable(status: status) }
            let attributes = item as? [String: Any]
            let summary = (attributes?[kSecAttrGeneric as String] as? Data)
                .flatMap(AccessoryIdentityRecord.Summary.init(encoded:))
            return .stored(summary)
        }
    }

    /// 导入的那一套此刻是什么情形，照控制器要的样子答（`CastEnvironment.accessoryIdentity`）。
    /// 同步、不抛错、只问属性：私钥不进内存，也不建签名器。日期是导入时从证书里读出来存着的，读不出为 nil。
    ///
    /// 待真机验证：重启后还没解锁过手机的那一段，「只问属性」的查找系统可能照样答得出、而取内容读不出：那时这里答
    /// 「已导入」，到开投取内容才读错（内容源报 `identityUnreadable`）。
    public func status() -> AccessoryIdentityStatus {
        switch presence() {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .stored(let summary):
            func date(_ seconds: Int64?) -> Date? {
                seconds.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            }
            return .imported(
                validFrom: date(summary?.validity.notBefore), validUntil: date(summary?.validity.notAfter))
        }
    }

    /// 存进去，换掉原来的那一项（有的话）。写的是一份自己的拷贝，写完就地清零。
    public func store(_ identity: AccessoryIdentity, summary: AccessoryIdentityRecord.Summary) throws {
        let record = AccessoryIdentityRecord.encode(identity, importedAt: summary.importedAt)
        defer { record.wipe() }
        var payload = record.withBytes { Data($0) }
        // 清零清得到原件，要等桥接给系统的那些临时对象都放掉——所以写的那一段包在自己的自动释放池里，
        // 字典也只活在那个闭包里。后端要是把这份内容留到调用之后，清掉的就只是我们手里的拷贝（内存上是安全的）。
        defer { SecretBytes.wipe(&payload) }
        try lock.withLock {
            try autoreleasepool {
                try write(payload, summary: summary.encoded())
            }
        }
    }

    /// 取出来。没有这一项是 nil；读错、读出来不是我们写的样子，抛错。
    ///
    /// 系统还回来的那一份是不可变的对象，我们清不到，只能用完尽快放掉；交出去的私钥是另拷的一份（`SecretBytes`）。
    public func load() throws -> (identity: AccessoryIdentity, importedAt: Int64)? {
        try lock.withLock {
            try autoreleasepool { () throws -> (identity: AccessoryIdentity, importedAt: Int64)? in
                var query = baseQuery()
                query[kSecReturnData] = kCFBooleanTrue
                query[kSecMatchLimit] = kSecMatchLimitOne
                let (status, item) = backend.copyMatching(query)
                if status == errSecItemNotFound { return nil }
                guard status == errSecSuccess else { throw Failure.readFailed(status: status) }
                guard let data = item as? Data else { throw Failure.unexpectedItemFormat }
                guard let read = data.withUnsafeBytes({ AccessoryIdentityRecord.decode($0) }) else {
                    throw Failure.recordUnreadable
                }
                return read
            }
        }
    }

    /// 删掉这一项（本来就没有也算成）。
    public func remove() throws {
        try lock.withLock {
            let status = backend.delete(baseQuery())
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw Failure.deleteFailed(status: status)
            }
        }
    }

    private func write(_ payload: Data, summary: Data) throws {
        let query = baseQuery()
        let attributes: [CFString: Any] = [
            kSecValueData: payload,
            kSecAttrGeneric: summary,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updated = backend.update(query, attributes: attributes)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw Failure.writeFailed(status: updated) }

        let added = backend.add(query.merging(attributes) { _, new in new })
        if added == errSecSuccess { return }
        // 两处同时写、别人抢先加上了：再原地更新一次。
        guard added == errSecDuplicateItem else { throw Failure.writeFailed(status: added) }
        let retried = backend.update(query, attributes: attributes)
        guard retried == errSecSuccess else { throw Failure.writeFailed(status: retried) }
    }

    private func baseQuery() -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
    }
}
#endif
