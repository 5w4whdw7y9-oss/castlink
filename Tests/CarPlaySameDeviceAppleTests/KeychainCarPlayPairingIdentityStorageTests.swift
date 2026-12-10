#if canImport(Security)
import CarPlaySameDevice
import CastLinkPorts
import Foundation
import Security
import XCTest

@testable import CarPlaySameDeviceApple

final class KeychainCarPlayPairingIdentityStorageTests: XCTestCase {
    func testNotFoundReturnsNilWhileOtherStatusesThrowWithoutReturningNil() throws {
        let backend = StubKeychainBackend()
        let storage = KeychainCarPlayPairingIdentityStorage(
            service: "test.service", account: "test.account", backend: backend)

        XCTAssertNil(try storage.read(), "errSecItemNotFound 应返回 nil")

        // -34018 (errSecMissingEntitlement) 与 -25308 (errSecInteractionNotAllowed) 必须抛错，绝不能返回 nil。
        backend.forcedReadStatus = errSecMissingEntitlement
        XCTAssertThrowsError(try storage.read()) { error in
            XCTAssertEqual(
                error as? KeychainCarPlayPairingIdentityStorage.Failure,
                .readFailed(status: errSecMissingEntitlement))
            XCTAssertEqual(
                ErrorDigest.of(error),
                "KeychainCarPlayPairingIdentityStorage.Failure.readFailed(status: -34018)")
        }

        backend.forcedReadStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try storage.read()) { error in
            XCTAssertEqual(
                error as? KeychainCarPlayPairingIdentityStorage.Failure,
                .readFailed(status: errSecInteractionNotAllowed))
        }
    }

    func testWriteSetsThisDeviceOnlyAccessibilityAndNeverSetsSynchronizable() throws {
        let backend = StubKeychainBackend()
        let storage = KeychainCarPlayPairingIdentityStorage(
            service: "test.service", account: "test.account", backend: backend)

        let first = Data([0x01, 0x02, 0x03, 0x04])
        try storage.write(first)
        XCTAssertEqual(try storage.read(), first)

        let addAttrs = try XCTUnwrap(backend.lastAddAttributes)
        XCTAssertEqual(
            addAttrs[kSecAttrAccessible] as? String,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
            "新增记录必须设 AfterFirstUnlockThisDeviceOnly（仅本机，不会随备份恢复到别的手机上）")
        XCTAssertNil(addAttrs[kSecAttrSynchronizable], "绝不得设置 kSecAttrSynchronizable")

        // 二次写入应走原地 SecItemUpdate（不先删后加），且同样带 AfterFirstUnlockThisDeviceOnly、不设同步。
        let second = Data([0x05, 0x06, 0x07, 0x08])
        try storage.write(second)
        XCTAssertEqual(try storage.read(), second)
        XCTAssertEqual(backend.deleteCount, 0, "更新时不得先删后加，避免写失败抹掉旧身份")

        let updateAttrs = try XCTUnwrap(backend.lastUpdateAttributes)
        XCTAssertEqual(
            updateAttrs[kSecAttrAccessible] as? String,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertNil(updateAttrs[kSecAttrSynchronizable])
    }

    func testWriteRetriesUpdateWhenAddHitsDuplicateItemAndThrowsOnWriteFailure() throws {
        let backend = StubKeychainBackend()
        backend.simulateRaceDuplicateOnce = true
        let storage = KeychainCarPlayPairingIdentityStorage(
            service: "test.service", account: "test.account", backend: backend)

        let payload = Data("raced-record".utf8)
        try storage.write(payload)
        XCTAssertEqual(try storage.read(), payload)

        backend.forcedUpdateStatus = errSecAuthFailed
        XCTAssertThrowsError(try storage.write(Data("secret-key-bytes".utf8))) { error in
            XCTAssertEqual(
                error as? KeychainCarPlayPairingIdentityStorage.Failure,
                .writeFailed(status: errSecAuthFailed))
            let digest = ErrorDigest.of(error)
            XCTAssertFalse(digest.contains("secret-key-bytes"))
            XCTAssertFalse(digest.contains("test.service"))
        }
    }

    func testUnexpectedItemFormatThrowsWithoutLeakingContent() {
        let backend = StubKeychainBackend()
        backend.forcedReadItem = "not-data-secret-string"
        let storage = KeychainCarPlayPairingIdentityStorage(
            service: "test.service", account: "test.account", backend: backend)

        XCTAssertThrowsError(try storage.read()) { error in
            XCTAssertEqual(
                error as? KeychainCarPlayPairingIdentityStorage.Failure,
                .unexpectedItemFormat)
            XCTAssertFalse(ErrorDigest.of(error).contains("not-data-secret-string"))
        }
    }

    func testIntegratesWithCarPlayPairingIdentityStoreAcrossRestartsAndReadErrors() throws {
        let backend = StubKeychainBackend()
        let storage = KeychainCarPlayPairingIdentityStorage(
            service: "test.integration", account: "default", backend: backend)

        let store1 = CarPlayPairingIdentityStore(storage: storage)
        XCTAssertEqual(store1.origin, .created)
        let phoneID = Data("iphone-keychain".utf8)
        let phoneKey = Data(repeating: 0x42, count: 32)
        store1.remember(controllerID: phoneID, publicKey: phoneKey)

        // 模拟重启：从同一钥匙串读回。
        let store2 = CarPlayPairingIdentityStore(storage: storage)
        XCTAssertEqual(store2.origin, .loaded)
        XCTAssertEqual(store2.identity.deviceID, store1.identity.deviceID)
        XCTAssertEqual(store2.identity.pairingID, store1.identity.pairingID)
        XCTAssertEqual(store2.identity.knownControllers, [phoneID: phoneKey])

        // 模拟设备未解锁（errSecInteractionNotAllowed）：store3 切 temporary 且绝不覆盖已存记录。
        backend.forcedReadStatus = errSecInteractionNotAllowed
        let store3 = CarPlayPairingIdentityStore(storage: storage)
        XCTAssertEqual(store3.origin, .temporary)
        XCTAssertEqual(store3.failedOperation, .read)
        store3.remember(controllerID: Data("other".utf8), publicKey: Data(repeating: 0x99, count: 32))

        // 解锁恢复后再次读回：原始 store1 记录完好无损。
        backend.forcedReadStatus = nil
        let store4 = CarPlayPairingIdentityStore(storage: storage)
        XCTAssertEqual(store4.origin, .loaded)
        XCTAssertEqual(store4.identity.deviceID, store1.identity.deviceID)
        XCTAssertEqual(store4.identity.knownControllers, [phoneID: phoneKey])
    }
}

private final class StubKeychainBackend: KeychainCarPlayPairingIdentityStorage.Backend,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var stored: Data?
    var forcedReadStatus: OSStatus?
    var forcedReadItem: Any?
    var forcedUpdateStatus: OSStatus?
    var simulateRaceDuplicateOnce = false
    var lastAddAttributes: [CFString: Any]?
    var lastUpdateAttributes: [CFString: Any]?
    var deleteCount = 0

    func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, item: Any?) {
        lock.withLock {
            if let forcedReadStatus {
                return (forcedReadStatus, nil)
            }
            if let forcedReadItem {
                return (errSecSuccess, forcedReadItem)
            }
            guard let stored else {
                return (errSecItemNotFound, nil)
            }
            return (errSecSuccess, stored)
        }
    }

    func add(_ attributes: [CFString: Any]) -> OSStatus {
        lock.withLock {
            lastAddAttributes = attributes
            if simulateRaceDuplicateOnce {
                simulateRaceDuplicateOnce = false
                stored = Data()
                return errSecDuplicateItem
            }
            guard stored == nil else { return errSecDuplicateItem }
            stored = attributes[kSecValueData] as? Data
            return errSecSuccess
        }
    }

    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus {
        lock.withLock {
            if let forcedUpdateStatus {
                return forcedUpdateStatus
            }
            guard stored != nil else { return errSecItemNotFound }
            lastUpdateAttributes = attributes
            stored = attributes[kSecValueData] as? Data
            return errSecSuccess
        }
    }

    func delete(_ query: [CFString: Any]) -> OSStatus {
        lock.withLock {
            deleteCount += 1
            guard stored != nil else { return errSecItemNotFound }
            stored = nil
            return errSecSuccess
        }
    }
}
#endif
