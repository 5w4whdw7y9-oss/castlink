#if canImport(Security)
import CarPlaySameDevice
import Foundation
import Security

/// 将配件配对身份档案（`CarPlayPairingIdentity` 编码后的二进制 plist，含配件长期 Ed25519 私钥）
/// 存入苹果系统钥匙串的 `CarPlayPairingIdentityStorage` 实现。
///
/// 安全约束：
/// - 固定使用 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`（仅留在本机，不会随备份恢复到别的手机上）；
/// - 绝不设置 `kSecAttrSynchronizable`（不同步至 iCloud 钥匙串）；
/// - 仅 `errSecItemNotFound` 返回 `nil`，其余任何 `OSStatus`（含 `-34018`、`-25308`）一律抛错，
///   避免上层把暂时读不到误判为「从未存过」而覆盖旧身份；
/// - 写入优先 `SecItemUpdate` 原地原子更新，仅不存在时 `SecItemAdd`，不在失败时误删旧记录；
/// - 全部错误为封闭枚举（仅含 `OSStatus` 整数），绝不夹带记录字节、路径或自由文本。
public final class KeychainCarPlayPairingIdentityStorage: CarPlayPairingIdentityStorage,
    @unchecked Sendable
{
    public static let defaultService = "com.castlink.carplay.pairing-identity"
    public static let defaultAccount = "default"

    /// 钥匙串操作失败原因（仅携带系统 `OSStatus` 数值，零敏感字节、零自由文本）。
    public enum Failure: Error, Sendable, Equatable {
        case readFailed(status: Int32)
        case writeFailed(status: Int32)
        case deleteFailed(status: Int32)
        case unexpectedItemFormat
    }

    protocol Backend: Sendable {
        func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, item: Any?)
        func add(_ attributes: [CFString: Any]) -> OSStatus
        func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus
        func delete(_ query: [CFString: Any]) -> OSStatus
    }

    struct SystemBackend: Backend {
        func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, item: Any?) {
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            return (status, result)
        }

        func add(_ attributes: [CFString: Any]) -> OSStatus {
            SecItemAdd(attributes as CFDictionary, nil)
        }

        func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus {
            SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        }

        func delete(_ query: [CFString: Any]) -> OSStatus {
            SecItemDelete(query as CFDictionary)
        }
    }

    public let service: String
    public let account: String
    private let backend: any Backend
    private let lock = NSLock()

    public convenience init(
        service: String = KeychainCarPlayPairingIdentityStorage.defaultService,
        account: String = KeychainCarPlayPairingIdentityStorage.defaultAccount
    ) {
        self.init(service: service, account: account, backend: SystemBackend())
    }

    init(service: String, account: String, backend: any Backend) {
        self.service = service
        self.account = account
        self.backend = backend
    }

    public func read() throws -> Data? {
        try lock.withLock {
            var query = baseQuery()
            query[kSecReturnData] = kCFBooleanTrue
            query[kSecMatchLimit] = kSecMatchLimitOne

            let (status, item) = backend.copyMatching(query)
            if status == errSecItemNotFound {
                return nil
            }
            guard status == errSecSuccess else {
                throw Failure.readFailed(status: status)
            }
            guard let data = item as? Data else {
                throw Failure.unexpectedItemFormat
            }
            return data
        }
    }

    public func write(_ record: Data) throws {
        try lock.withLock {
            let query = baseQuery()
            let updateAttributes: [CFString: Any] = [
                kSecValueData: record,
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]

            let updateStatus = backend.update(query, attributes: updateAttributes)
            if updateStatus == errSecSuccess {
                return
            }
            guard updateStatus == errSecItemNotFound else {
                throw Failure.writeFailed(status: updateStatus)
            }

            var addAttributes = query
            addAttributes[kSecValueData] = record
            addAttributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = backend.add(addAttributes)
            if addStatus == errSecSuccess {
                return
            }
            if addStatus == errSecDuplicateItem {
                let retryStatus = backend.update(query, attributes: updateAttributes)
                if retryStatus == errSecSuccess {
                    return
                }
                throw Failure.writeFailed(status: retryStatus)
            }
            throw Failure.writeFailed(status: addStatus)
        }
    }

    /// 删除本项记录（若本来就不存在视为成功）。
    public func delete() throws {
        try lock.withLock {
            let status = backend.delete(baseQuery())
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw Failure.deleteFailed(status: status)
            }
        }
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
