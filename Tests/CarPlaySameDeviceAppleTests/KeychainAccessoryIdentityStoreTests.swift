#if canImport(Security)
import CarPlaySameDevice
import CastLinkCore
import CastLinkPorts
import Foundation
import Security
import XCTest

@testable import CarPlaySameDeviceApple

/// 「导入配件证书」苹果平台的那一半：存成钥匙串里的一项、只问属性看在不在、
/// 取出来现建签名器、设置里「导入」的最后一步。
///
/// 钥匙串是假的（不碰这台机器的钥匙串）；钥匙是系统现生成的真钥匙，证书是照它的公钥现造的假证书
/// （只有结构，签名是摆样子的）。**没有一个字节来自真的配件证书。**
final class KeychainAccessoryIdentityStoreTests: XCTestCase {
    func testStoringWritesOneItemThatStaysOnThisDeviceAndComesBackTheSame() throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        let real = try RealKeyIdentity()
        let identity = try real.assembled()
        let summary = AccessoryIdentityRecord.Summary(
            importedAt: 1_796_600_000, validity: identity.leaf.validity)

        XCTAssertEqual(store.presence(), .missing)
        XCTAssertNil(try store.load())

        try store.store(identity, summary: summary)
        XCTAssertEqual(backend.writes, ["update", "add"], "先试原地更新，没有才新加")
        let written = try XCTUnwrap(backend.lastAttributes)
        XCTAssertEqual(written[kSecClass] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(written[kSecAttrService] as? String, "test.identity")
        XCTAssertEqual(
            written[kSecAttrAccessible] as? String,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
            "只在本机，不会随备份恢复到别的手机上；锁屏时被拉起来也读得到")
        XCTAssertNil(written[kSecAttrSynchronizable], "不同步")
        XCTAssertEqual(written[kSecAttrGeneric] as? Data, summary.encoded(), "日期那一小段放在不保密的属性里")

        XCTAssertEqual(store.presence(), .stored(summary))
        XCTAssertEqual(backend.contentReads, 0, "问在不在只要属性，不取内容——私钥不进内存")

        let read = try XCTUnwrap(try store.load())
        XCTAssertEqual(read.importedAt, 1_796_600_000)
        XCTAssertEqual(read.identity.certificateChain, identity.certificateChain)
        XCTAssertEqual(read.identity.leaf, identity.leaf)
        XCTAssertTrue(read.identity.privateKey.hasSameBytes(as: identity.privateKey))
    }

    func testStoringAgainReplacesInPlaceAndAFailedWriteLeavesTheOldOneAlone() throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        let first = try RealKeyIdentity().assembled()
        let second = try RealKeyIdentity().assembled()
        try store.store(first, summary: .init(importedAt: 1, validity: first.leaf.validity))
        backend.writes = []

        try store.store(second, summary: .init(importedAt: 2, validity: second.leaf.validity))
        XCTAssertEqual(backend.writes, ["update"], "已经有了就原地换，不先删再加")
        XCTAssertEqual(try store.load()?.importedAt, 2)

        backend.forcedWriteStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(
            try store.store(first, summary: .init(importedAt: 3, validity: first.leaf.validity))
        ) {
            XCTAssertEqual(
                $0 as? KeychainAccessoryIdentityStore.Failure,
                .writeFailed(status: errSecInteractionNotAllowed))
        }
        backend.forcedWriteStatus = nil
        let kept = try XCTUnwrap(try store.load())
        XCTAssertEqual(kept.importedAt, 2, "写不进去时原来那一套原样不动")
        XCTAssertTrue(kept.identity.privateKey.hasSameBytes(as: second.privateKey))
        XCTAssertEqual(backend.deletes, 0)

        // 两处同时写、别人抢先加上了：再原地更新一次。
        let racing = FakeIdentityKeychain()
        racing.addRacesOnce = true
        let other = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: racing)
        try other.store(first, summary: .init(importedAt: 4, validity: first.leaf.validity))
        XCTAssertEqual(racing.writes, ["update", "add", "update"])
        XCTAssertEqual(try other.load()?.importedAt, 4)
    }

    func testNotBeingAbleToReadIsNeverMistakenForNotHavingOne() throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        let identity = try RealKeyIdentity().assembled()
        try store.store(identity, summary: .init(importedAt: 5, validity: identity.leaf.validity))

        // 重启后还没解锁过：-25308。是读错，不是没有；那一项不许动。
        backend.forcedReadStatus = errSecInteractionNotAllowed
        XCTAssertEqual(store.presence(), .unreadable(status: errSecInteractionNotAllowed))
        XCTAssertThrowsError(try store.load()) {
            XCTAssertEqual(
                $0 as? KeychainAccessoryIdentityStore.Failure,
                .readFailed(status: errSecInteractionNotAllowed))
        }
        let resolved = ImportedCarPlayIdentity.resolve(from: store)
        XCTAssertNil(resolved.signer)
        XCTAssertEqual(resolved.status, .unreadable)
        XCTAssertEqual(resolved.problem, .keychainReadFailed)
        XCTAssertEqual(resolved.keychainStatus, errSecInteractionNotAllowed)
        XCTAssertTrue(resolved.isTemporarilyUnreadable)
        XCTAssertEqual(backend.deletes, 0)
        XCTAssertEqual(backend.writes, ["update", "add"], "读错之后什么都没再写")

        backend.forcedReadStatus = nil
        XCTAssertEqual(try store.load()?.importedAt, 5, "过后读得出来了，还是那一套")
        XCTAssertFalse(ImportedCarPlayIdentity.resolve(from: store).isTemporarilyUnreadable)
    }

    func testAnItemThatIsNotOursIsReportedAsUnreadableNotUsed() throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        backend.content = Data("不是我们写的".utf8)
        backend.generic = Data([1, 2, 3])
        XCTAssertEqual(store.presence(), .stored(nil), "在，只是日期那一小段读不出")
        XCTAssertThrowsError(try store.load()) {
            XCTAssertEqual($0 as? KeychainAccessoryIdentityStore.Failure, .recordUnreadable)
        }
        let resolved = ImportedCarPlayIdentity.resolve(from: store)
        XCTAssertNil(resolved.signer)
        XCTAssertEqual(resolved.problem, .storedRecordUnreadable)
        XCTAssertFalse(resolved.isTemporarilyUnreadable)

        backend.returnsWrongType = true
        XCTAssertThrowsError(try store.load()) {
            XCTAssertEqual($0 as? KeychainAccessoryIdentityStore.Failure, .unexpectedItemFormat)
        }
    }

    func testRemovingDeletesTheItemAndRemovingNothingIsFine() throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        try store.remove()
        let identity = try RealKeyIdentity().assembled()
        try store.store(identity, summary: .init(importedAt: 5, validity: identity.leaf.validity))
        try store.remove()
        XCTAssertEqual(store.presence(), .missing)
        XCTAssertNil(try store.load())

        backend.forcedDeleteStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try store.remove()) {
            XCTAssertEqual(
                $0 as? KeychainAccessoryIdentityStore.Failure,
                .deleteFailed(status: errSecInteractionNotAllowed))
        }
    }

    func testTheImportedSetBuildsASignerThatTheLeafVerifies() throws {
        let real = try RealKeyIdentity()
        let identity = try real.assembled()
        let signer = try KeychainCarPlayAuthSigner.make(identity: identity)
        XCTAssertEqual(try signer.certificateChain(), identity.certificateChain, "出示的是原样的证书链")

        let challenge = Data((0..<32).map { UInt8($0) })
        let signature = try signer.sign(challenge: challenge)
        XCTAssertEqual(signature.count, 64)
        var error: Unmanaged<CFError>?
        XCTAssertTrue(
            SecKeyVerifySignature(
                real.publicKey, .ecdsaSignatureRFC4754, challenge as CFData, signature as CFData, &error))
        XCTAssertFalse(
            identity.privateKey.withBytes { $0.allSatisfy { $0 == 0 } }, "建签名器不清调用的人手里的那一份")
    }

    func testEachCastResolvesAFreshSignerFromWhatIsStoredNow() throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        let nothing = ImportedCarPlayIdentity.resolve(from: store)
        XCTAssertNil(nothing.signer)
        XCTAssertEqual(nothing.status, .missing)
        XCTAssertNil(nothing.problem, "从没导入过不是「出了问题」")

        let first = try RealKeyIdentity()
        let firstSet = try first.assembled()
        try store.store(firstSet, summary: .init(importedAt: 1_796_600_000, validity: firstSet.leaf.validity))
        let one = ImportedCarPlayIdentity.resolve(from: store)
        XCTAssertEqual(one.status, .imported(Date(timeIntervalSince1970: 1_796_600_000)))
        XCTAssertEqual(one.validity, firstSet.leaf.validity)
        XCTAssertEqual(try one.signer?.certificateChain(), firstSet.certificateChain)

        // 换了一套：下一次取到的是新的；先前取到的那一份（正投着的那一次）接着能签。
        let second = try RealKeyIdentity()
        let secondSet = try second.assembled()
        try store.store(
            secondSet, summary: .init(importedAt: 1_796_700_000, validity: secondSet.leaf.validity))
        let two = ImportedCarPlayIdentity.resolve(from: store)
        XCTAssertEqual(try two.signer?.certificateChain(), secondSet.certificateChain)
        XCTAssertEqual(try one.signer?.sign(challenge: Data(repeating: 1, count: 32)).count, 64)

        // 移除了：下一次是没有；先前取到的照样能签。
        try store.remove()
        XCTAssertNil(ImportedCarPlayIdentity.resolve(from: store).signer)
        XCTAssertEqual(try two.signer?.sign(challenge: Data(repeating: 2, count: 32)).count, 64)
    }

    func testASetTheSystemWillNotUseIsNotASigner() throws {
        // 公钥和证书对得上（字节上是一套），私钥那 32 个字节却是另一把的：系统要么不认这把钥匙，
        // 要么建得起来但签出来的拿证书验不过。哪一种都不能交出签名器。
        let real = try RealKeyIdentity()
        let other = try RealKeyIdentity()
        let mixed = real.x963.prefix(65) + other.x963.suffix(32)
        var files = [real.chain, Data(mixed)]
        var draft = AccessoryIdentityDraft()
        _ = draft.add(&files)
        let identity = try draft.assembled().get()

        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        try store.store(identity, summary: .init(importedAt: 1, validity: identity.leaf.validity))
        let resolved = ImportedCarPlayIdentity.resolve(from: store)
        XCTAssertNil(resolved.signer)
        XCTAssertEqual(resolved.status, .missing)
        let problem = try XCTUnwrap(resolved.problem)
        XCTAssertTrue([.certificateKeyMismatch, .privateKeyRejected].contains(problem), "\(problem)")
    }

    func testTheStatusForTheControllerAsksOnlyForAttributes() throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        XCTAssertEqual(store.status(), .missing)

        let identity = try RealKeyIdentity().assembled()
        try store.store(identity, summary: .init(importedAt: 5, validity: identity.leaf.validity))
        XCTAssertEqual(
            store.status(),
            .imported(
                validFrom: Date(timeIntervalSince1970: 1_767_225_600),
                validUntil: Date(timeIntervalSince1970: 2_082_758_400)))
        XCTAssertEqual(backend.contentReads, 0, "问状态不取内容")

        // 日期那一小段读不出：还是「已导入」，只是没有日期（界面只写「已导入」）。
        backend.generic = Data([9])
        XCTAssertEqual(store.status(), .imported(validFrom: nil, validUntil: nil))
        // 证书里有一头的日期读不懂：那一头没有。
        try store.store(identity, summary: .init(importedAt: 5, validity: .init(notBefore: nil, notAfter: 9)))
        XCTAssertEqual(store.status(), .imported(validFrom: nil, validUntil: Date(timeIntervalSince1970: 9)))

        // 这一刻问不出来：不是没有。
        backend.forcedReadStatus = errSecInteractionNotAllowed
        XCTAssertEqual(store.status(), .unreadable)
        XCTAssertFalse(store.status().isUsable)
    }

    func testABundledIdentityWinsAndABrokenBundleNeverFallsBackToTheImportedOne() throws {
        let backend = FakeIdentityKeychain()
        let imported = KeychainAccessoryIdentityStore(
            service: "test.identity", account: "a", backend: backend)
        let real = try RealKeyIdentity()
        let set = try real.assembled()
        try imported.store(set, summary: .init(importedAt: 5, validity: set.leaf.validity))

        // 安装包里的三个文件摆在一个临时目录里（现生成的假身份，用完就删）。
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castlink-bundled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try real.chain.write(to: directory.appendingPathComponent("certificate.p7b"))
        try real.leaf.write(to: directory.appendingPathComponent("leaf.cer"))
        try real.x963.write(to: directory.appendingPathComponent("private.x963"))
        let bundled = FileCarPlayIdentity(directory: directory)
        XCTAssertNotNil(bundled.signer)
        XCTAssertEqual(
            AccessoryIdentityOrigin.status(bundled: bundled, bundleCarriesIdentity: true, imported: imported),
            .bundled, "包里带着、用得了：内置，不看钥匙串")
        XCTAssertEqual(backend.contentReads, 0)

        // 包里带着那个目录却用不了（少一个文件）：照「没有」算，不退到导入的那一套上。
        try FileManager.default.removeItem(at: directory.appendingPathComponent("private.x963"))
        let broken = FileCarPlayIdentity(directory: directory)
        XCTAssertNil(broken.signer)
        XCTAssertEqual(
            AccessoryIdentityOrigin.status(bundled: broken, bundleCarriesIdentity: true, imported: imported),
            .missing)

        // 包里没带：看导入的那一项。
        let none = FileCarPlayIdentity(directory: directory.appendingPathComponent("没有这个目录"))
        XCTAssertEqual(
            AccessoryIdentityOrigin.status(bundled: none, bundleCarriesIdentity: false, imported: imported),
            .imported(
                validFrom: Date(timeIntervalSince1970: 1_767_225_600),
                validUntil: Date(timeIntervalSince1970: 2_082_758_400)))
        try imported.remove()
        XCTAssertEqual(
            AccessoryIdentityOrigin.status(bundled: none, bundleCarriesIdentity: false, imported: imported),
            .missing)
    }

    /// 钉死取配件身份的三条不变量：
    /// - 带证书的包投屏时不读钥匙串、不多任何一次等待（`imported` 闭包不调用、`attributeReads == 0`、`contentReads == 0`）；
    /// - 包内目录坏了绝不退回钥匙串，开投按 `.identityMissing` 收场；
    /// - 不带证书的包每次开投现从钥匙串取，读错（`-25308`）按 `.identityUnreadable` 收场、移除后下一次立即变 `.identityMissing`。
    func testResolveForCastBundledNeverTouchesKeychainBrokenNeverFallsBackAndUnbundledResolvesPerCast()
        async throws
    {
        let backend = FakeIdentityKeychain()
        let imported = KeychainAccessoryIdentityStore(
            service: "test.identity", account: "a", backend: backend)
        let real = try RealKeyIdentity()
        let set = try real.assembled()
        try imported.store(set, summary: .init(importedAt: 5, validity: set.leaf.validity))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castlink-resolve-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try real.chain.write(to: directory.appendingPathComponent("certificate.p7b"))
        try real.leaf.write(to: directory.appendingPathComponent("leaf.cer"))
        try real.x963.write(to: directory.appendingPathComponent("private.x963"))

        let lan = [LocalAddress(interfaceName: "en0", address: "192.168.43.2", prefixLength: 24)]
        let noopEnv = RuntimeEnv(clock: StubTimeSource(), random: StubRandom(), fabric: StubTransportFabric())

        // 1. 带证书的包：状态与开投两路均零钥匙串访问。
        let bundled = FileCarPlayIdentity(directory: directory)
        var importedCalls = 0
        let bundledNotes = ImportNotes()
        XCTAssertEqual(
            AccessoryIdentityOrigin.status(bundled: bundled, bundleCarriesIdentity: true, imported: imported),
            .bundled)
        let bundledChosen = AccessoryIdentityOrigin.resolveForCast(
            bundled: bundled, bundleCarriesIdentity: true,
            imported: {
                importedCalls += 1
                return ImportedCarPlayIdentity.resolve(from: imported)
            }, notes: bundledNotes)
        XCTAssertNotNil(bundledChosen.signer)
        XCTAssertEqual(importedCalls, 0, "带证书的包开投时不调用导入解析")
        XCTAssertEqual(backend.attributeReads, 0, "带证书的包不问钥匙串属性")
        XCTAssertEqual(backend.contentReads, 0, "带证书的包不读钥匙串内容")
        XCTAssertTrue(bundledNotes.lines.isEmpty)
        let bundledSourceNotes = ImportNotes()
        let bundledSource = AppleCarPlaySameDevice.makeSource(
            identity: .init(store: bundledChosen.store, signer: bundledChosen.signer),
            localAddresses: lan, clock: StubTimeSource(), notes: bundledSourceNotes)
        XCTAssertEqual(bundledSource.id.raw, "carplay.same-device")
        XCTAssertEqual(
            bundledSourceNotes.lines, ["carplay.same_device.local_address kind=wifi interface=en0"])

        // 2. 包里带着目录但坏了：绝不退回钥匙串，start() 抛 .identityMissing。
        try FileManager.default.removeItem(at: directory.appendingPathComponent("private.x963"))
        let broken = FileCarPlayIdentity(directory: directory)
        let brokenChosen = AccessoryIdentityOrigin.resolveForCast(
            bundled: broken, bundleCarriesIdentity: true,
            imported: {
                importedCalls += 1
                return ImportedCarPlayIdentity.resolve(from: imported)
            }, notes: bundledNotes)
        XCTAssertNil(brokenChosen.signer)
        XCTAssertEqual(brokenChosen.store.status, .missing)
        XCTAssertEqual(importedCalls, 0, "包内证书损坏也不得退回钥匙串")
        XCTAssertEqual(backend.attributeReads, 0)
        XCTAssertEqual(backend.contentReads, 0)
        let brokenSource = AppleCarPlaySameDevice.makeSource(
            identity: .init(store: brokenChosen.store, signer: brokenChosen.signer),
            localAddresses: lan, clock: StubTimeSource(), notes: nil)
        do {
            _ = try await brokenSource.start(prefer: .hd1080p30, env: noopEnv)
            XCTFail("包内证书损坏应报 identityMissing")
        } catch let error as CarPlaySameDeviceError {
            XCTAssertEqual(error, .identityMissing)
        }

        // 3. 不带证书的包：每次开投现从钥匙串取；锁屏读错报 identityUnreadable；移除后立变 identityMissing。
        let absent = FileCarPlayIdentity(directory: directory.appendingPathComponent("none"))
        let okNotes = ImportNotes()
        let importedChosen = AccessoryIdentityOrigin.resolveForCast(
            bundled: absent, bundleCarriesIdentity: false,
            imported: {
                importedCalls += 1
                return ImportedCarPlayIdentity.resolve(from: imported)
            }, notes: okNotes)
        XCTAssertNotNil(importedChosen.signer)
        XCTAssertEqual(importedCalls, 1)
        XCTAssertEqual(backend.contentReads, 1)
        XCTAssertEqual(okNotes.lines, ["carplay.identity status=imported source=imported"])

        backend.forcedReadStatus = errSecInteractionNotAllowed
        let unreadableNotes = ImportNotes()
        let unreadableChosen = AccessoryIdentityOrigin.resolveForCast(
            bundled: absent, bundleCarriesIdentity: false,
            imported: { ImportedCarPlayIdentity.resolve(from: imported) }, notes: unreadableNotes)
        XCTAssertNil(unreadableChosen.signer)
        XCTAssertEqual(unreadableChosen.store.status, .unreadable)
        XCTAssertEqual(
            unreadableNotes.lines,
            [
                "carplay.identity status=unreadable source=imported problem=keychain_read_failed osStatus=-25308"
            ])
        let unreadableSource = AppleCarPlaySameDevice.makeSource(
            identity: .init(store: unreadableChosen.store, signer: unreadableChosen.signer),
            localAddresses: lan, clock: StubTimeSource(), notes: nil)
        do {
            _ = try await unreadableSource.start(prefer: .hd1080p30, env: noopEnv)
            XCTFail("钥匙串暂时不可读应报 identityUnreadable")
        } catch let error as CarPlaySameDeviceError {
            XCTAssertEqual(error, .identityUnreadable)
            XCTAssertEqual(error.endingBeforeFirstPicture, .identityUnreadable)
        }

        backend.forcedReadStatus = nil
        try imported.remove()
        let afterRemove = AccessoryIdentityOrigin.resolveForCast(
            bundled: absent, bundleCarriesIdentity: false,
            imported: { ImportedCarPlayIdentity.resolve(from: imported) }, notes: nil)
        XCTAssertNil(afterRemove.signer)
        XCTAssertEqual(afterRemove.store.status, .missing)
        let afterRemoveSource = AppleCarPlaySameDevice.makeSource(
            identity: .init(store: afterRemove.store, signer: afterRemove.signer),
            localAddresses: lan, clock: StubTimeSource(), notes: nil)
        do {
            _ = try await afterRemoveSource.start(prefer: .hd1080p30, env: noopEnv)
            XCTFail("移除后应报 identityMissing")
        } catch let error as CarPlaySameDeviceError {
            XCTAssertEqual(error, .identityMissing)
        }
    }

    func testCommittingAnImportIsAllOrNothing() throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        let notes = ImportNotes()
        let now = Date(timeIntervalSince1970: 1_796_600_000)
        let real = try RealKeyIdentity()

        // 没凑齐：不存，暂存留着。
        var draft = AccessoryIdentityDraft()
        var chainOnly = [real.chain]
        _ = draft.add(&chainOnly)
        XCTAssertEqual(
            AccessoryIdentityImport.commit(&draft, to: store, now: now, notes: notes),
            .failure(.draft(.incomplete)))
        XCTAssertEqual(draft.chosen, [.certificateChain])
        XCTAssertEqual(store.presence(), .missing)

        // 凑齐了、系统验过：存成一项，暂存当场清掉。
        var key = [real.x963]
        _ = draft.add(&key)
        let handedOut = try draft.assembled().get().privateKey
        let summary = try AccessoryIdentityImport.commit(&draft, to: store, now: now, notes: notes).get()
        XCTAssertEqual(summary.importedAt, 1_796_600_000)
        XCTAssertEqual(summary.validity.notBefore, 1_767_225_600)
        XCTAssertEqual(store.presence(), .stored(summary))
        XCTAssertEqual(draft.chosen, [])
        XCTAssertTrue(handedOut.withBytes { $0.allSatisfy { $0 == 0 } }, "成了之后暂存的私钥清零")
        XCTAssertNotNil(ImportedCarPlayIdentity.resolve(from: store).signer)

        // 系统不认的一套：不存，原来那一套原样不动，暂存留着让用户换文件。
        let other = try RealKeyIdentity()
        var bad = [other.chain, Data(other.x963.prefix(65) + real.x963.suffix(32))]
        var second = AccessoryIdentityDraft()
        _ = second.add(&bad)
        guard
            case .failure(.rejected(let why)) = AccessoryIdentityImport.commit(
                &second, to: store, notes: notes)
        else { return XCTFail("系统不认的一套不该存进去") }
        XCTAssertTrue([.certificateKeyMismatch, .privateKeyRejected].contains(why), "\(why)")
        XCTAssertEqual(second.chosen, [.certificateChain, .privateKey])
        XCTAssertEqual(store.presence(), .stored(summary))

        // 钥匙串写不进去：说存不进，原来那一套原样不动。
        var good = [other.chain, other.x963]
        var third = AccessoryIdentityDraft()
        _ = third.add(&good)
        backend.forcedWriteStatus = errSecInteractionNotAllowed
        XCTAssertEqual(
            AccessoryIdentityImport.commit(&third, to: store, now: now, notes: notes),
            .failure(.notStored(status: errSecInteractionNotAllowed)))
        backend.forcedWriteStatus = nil
        XCTAssertEqual(store.presence(), .stored(summary))
        XCTAssertEqual(third.chosen, [.certificateChain, .privateKey])

        // 记下来的只有类别词和状态码。
        XCTAssertEqual(
            notes.lines,
            [
                "carplay.identity.import outcome=refused problem=incomplete",
                "carplay.identity.import outcome=stored",
                "carplay.identity.import outcome=refused problem=\(why.rawValue)",
                "carplay.identity.import outcome=refused problem=keychain_write_failed osStatus=-25308",
            ])
    }

    func testWhatIsNotedAboutAnImportedIdentityIsOnlyCategoryWords() throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        let notes = ImportNotes()
        ImportedCarPlayIdentity.resolve(from: store).note(to: notes)

        let identity = try RealKeyIdentity().assembled()
        try store.store(identity, summary: .init(importedAt: 1, validity: identity.leaf.validity))
        ImportedCarPlayIdentity.resolve(from: store).note(to: notes)

        backend.forcedReadStatus = errSecInteractionNotAllowed
        ImportedCarPlayIdentity.resolve(from: store).note(to: notes)
        backend.forcedReadStatus = nil
        backend.content = Data([1, 2, 3])
        ImportedCarPlayIdentity.resolve(from: store).note(to: notes)

        XCTAssertEqual(
            notes.lines,
            [
                "carplay.identity status=missing source=imported",
                "carplay.identity status=imported source=imported",
                "carplay.identity status=unreadable source=imported problem=keychain_read_failed osStatus=-25308",
                "carplay.identity status=missing source=imported problem=stored_record_unreadable",
            ])
        XCTAssertEqual(
            ImportedCarPlayIdentity.Problem.allCases.map(\.rawValue),
            [
                "keychain_read_failed", "stored_record_unreadable", "private_key_rejected",
                "certificate_unreadable", "certificate_key_mismatch", "self_check_failed", "other",
            ])
    }
}

/// 界面用的那个口子（`AccessoryIdentityImporting`）在这一层的实现：从「界面交来几个文件的地址」一路走到「存好了」。
final class AccessoryIdentityImporterTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castlink-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 把一份内容写成临时目录里的一个文件（名字随便起：认文件不看名字）。
    private func file(_ content: Data, named name: String = UUID().uuidString) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try content.write(to: url)
        return url
    }

    func testFilesGivenOneAtATimeAreStoredOnceBothAreThere() async throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        let notes = ImportNotes()
        let importer = AccessoryIdentityImporter(
            store: store, notes: notes, now: { Date(timeIntervalSince1970: 1_796_600_000) })
        let real = try RealKeyIdentity()

        let first = try await importer.add(files: [file(real.chain, named: "随便什么名字.bin")])
        XCTAssertEqual(first, .init(chosen: [.certificateChain]))
        XCTAssertEqual(first.lacking, [.privateKey])
        XCTAssertEqual(store.presence(), .missing, "没凑齐不存")

        let second = try await importer.add(files: [file(real.x963)])
        XCTAssertEqual(second, .init(stored: true), "凑齐、验过、存好；暂存清空")
        XCTAssertEqual(
            store.status(),
            .imported(
                validFrom: Date(timeIntervalSince1970: 1_767_225_600),
                validUntil: Date(timeIntervalSince1970: 2_082_758_400)))
        XCTAssertNotNil(ImportedCarPlayIdentity.resolve(from: store).signer, "存好的那一套开投时取得出、建得起来")

        // 存好之后再给一样：从头算，不带着上一套。
        let again = try await importer.add(files: [file(real.x963)])
        XCTAssertEqual(again, .init(chosen: [.privateKey]))
        XCTAssertEqual(notes.lines, ["carplay.identity.import outcome=stored"])
    }

    func testAWholeSetInOneGoAndInAnArchive() async throws {
        let real = try RealKeyIdentity()
        for files in try [
            [file(real.chain), file(real.x963), file(Data("说明".utf8), named: "README.txt")],
            [
                file(
                    FakeArchive.tar([("a/chain", real.chain), ("a/key", real.x963), ("a/说明", Data("x".utf8))])
                )
            ],
            [file(FakeArchive.storedZip([("chain.p7b", real.chain), ("private.x963", real.x963)]))],
        ] {
            let store = KeychainAccessoryIdentityStore(
                service: "test.identity", account: "a", backend: FakeIdentityKeychain())
            let importer = AccessoryIdentityImporter(store: store)
            let outcome = try await importer.add(files: files)
            XCTAssertEqual(outcome, .init(stored: true))
            XCTAssertNotNil(ImportedCarPlayIdentity.resolve(from: store).signer)
        }
    }

    func testWhatIsWrongIsSaidInTheInterfacesWordsAndNothingIsStored() async throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        let notes = ImportNotes()
        let importer = AccessoryIdentityImporter(store: store, notes: notes)
        let real = try RealKeyIdentity()
        let other = try RealKeyIdentity()

        // 一个认得出的都没有；地址读不出来的（文件没了）也是这一种，记录里说有几个读不出。
        let nothing = try await importer.add(files: [
            file(Data("说明".utf8)), directory.appendingPathComponent("没有这个文件"),
        ])
        XCTAssertEqual(nothing, .init(problem: .nothingRecognized))
        // 别种写法的私钥。
        let pem = try await importer.add(files: [file(FakeIdentity.pem("EC PRIVATE KEY", Data([1, 2, 3])))])
        XCTAssertEqual(pem, .init(problem: .unsupportedPrivateKey))
        // 两把不一样的私钥一起选。
        let two = try await importer.add(files: [file(real.x963), file(other.x963)])
        XCTAssertEqual(two, .init(problem: .multipleIdentities))
        // 带口令的、别种压缩法的包由解包的那一头说；这里摆一个 7z 的开头。
        let sevenZip = try await importer.add(files: [
            file(Data([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c, 0, 4]) + Data(count: 64))
        ])
        XCTAssertEqual(sevenZip, .init(problem: .archiveUnsupported))

        // 不是一套：不存，两样都留着，换一把私钥就好了。
        let mismatched = try await importer.add(files: [file(real.chain), file(other.x963)])
        XCTAssertEqual(mismatched, .init(chosen: [.certificateChain, .privateKey], problem: .mismatch))
        XCTAssertEqual(store.presence(), .missing)
        let fixed = try await importer.add(files: [file(real.x963)])
        XCTAssertEqual(fixed, .init(stored: true))

        // 字节上是一套、系统不认的（私钥那 32 个字节是另一把的）：说不匹配或者私钥读不出，原来那一套不动。
        let before = store.presence()
        let bad = try await importer.add(files: [
            file(other.chain), file(Data(other.x963.prefix(65) + real.x963.suffix(32))),
        ])
        XCTAssertFalse(bad.stored)
        XCTAssertTrue(
            [.mismatch, .privateKeyUnreadable].contains(bad.problem), "\(String(describing: bad.problem))")
        XCTAssertEqual(store.presence(), before)

        // 钥匙串写不进去。
        await importer.discardDraft()
        backend.forcedWriteStatus = errSecInteractionNotAllowed
        let unsaved = try await importer.add(files: [file(other.chain), file(other.x963)])
        XCTAssertEqual(unsaved, .init(chosen: [.certificateChain, .privateKey], problem: .notStored))
        backend.forcedWriteStatus = nil
        XCTAssertEqual(store.presence(), before, "没存成不动旧的")

        XCTAssertEqual(
            Array(notes.lines.prefix(4)),
            [
                "carplay.identity.import outcome=refused problem=nothing_recognized unreadable=1",
                "carplay.identity.import outcome=refused problem=private_key_unsupported",
                "carplay.identity.import outcome=refused problem=multiple_identities",
                "carplay.identity.import outcome=refused problem=archive_unsupported",
            ])
    }

    func testAFileOverTheLimitIsNeverReadWhole() async throws {
        let store = KeychainAccessoryIdentityStore(
            service: "test.identity", account: "a", backend: FakeIdentityKeychain())
        let importer = AccessoryIdentityImporter(store: store)
        let limit = AccessoryIdentityFile.maximumArchiveBytes
        // 读的那一步最多读「上限 + 1」个字节。
        let big = try file(Data(count: limit * 4))
        XCTAssertEqual(AccessoryIdentityImporter.readInPlace(big, limit)?.count, limit + 1)
        XCTAssertEqual(AccessoryIdentityImporter.readInPlace(try file(Data(count: 10)), limit)?.count, 10)
        XCTAssertNil(AccessoryIdentityImporter.readInPlace(directory.appendingPathComponent("没有"), limit))

        // 过大的压缩包：说「过大」；过大的别的东西：无关的文件。
        let bigZip = try file(Data([0x50, 0x4b, 0x03, 0x04]) + Data(count: limit * 2))
        let tooLarge = try await importer.add(files: [bigZip])
        XCTAssertEqual(tooLarge, .init(problem: .archiveTooLarge))
        let ignored = try await importer.add(files: [big])
        XCTAssertEqual(ignored, .init(problem: .nothingRecognized))
    }

    /// 误把一整个文件夹全选进来的：一个都不读，整个不要，先前选的不动。
    func testTooManyFilesAtOnceAreRefusedWithoutReadingAny() async throws {
        final class Reads: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func add() { lock.withLock { count += 1 } }
            var total: Int { lock.withLock { count } }
        }
        let reads = Reads()
        let notes = ImportNotes()
        let store = KeychainAccessoryIdentityStore(
            service: "test.identity", account: "a", backend: FakeIdentityKeychain())
        let importer = AccessoryIdentityImporter(
            store: store, notes: notes,
            read: { url, limit in
                reads.add()
                return AccessoryIdentityImporter.readInPlace(url, limit)
            })
        let real = try RealKeyIdentity()
        let kept = try await importer.add(files: [file(real.chain)])
        XCTAssertEqual(kept, .init(chosen: [.certificateChain]))
        XCTAssertEqual(reads.total, 1)

        let many = (0...AccessoryIdentityImporter.maximumFilesAtOnce).map {
            directory.appendingPathComponent("f\($0)")
        }
        let refused = await importer.add(files: many)
        XCTAssertEqual(refused, .init(chosen: [.certificateChain], problem: .tooManyFiles), "先前选的还在")
        XCTAssertEqual(reads.total, 1, "一个都没读")
        XCTAssertEqual(
            notes.lines, ["carplay.identity.import outcome=refused problem=too_many_files files=65"])

        // 正好到上限的照收（这里都是不存在的文件：一个个都去读了，都读不出）。
        let atLimit = await importer.add(files: Array(many.dropLast()))
        XCTAssertEqual(atLimit.problem, .filesUnreadable)
        XCTAssertEqual(reads.total, 1 + AccessoryIdentityImporter.maximumFilesAtOnce)
    }

    /// 选的文件一个都读不出（云盘上还没下载到本机的）：说「读不出」，不说「没找到证书」；先前选的不动。
    /// 有一个读得出、只是认不出的，还是「一个认得出的都没有」，读不出的个数在记录里。
    func testFilesThatCannotBeReadAtAllAreNotCalledUnrecognized() async throws {
        let notes = ImportNotes()
        let store = KeychainAccessoryIdentityStore(
            service: "test.identity", account: "a", backend: FakeIdentityKeychain())
        let importer = AccessoryIdentityImporter(store: store, notes: notes)
        let real = try RealKeyIdentity()
        _ = try await importer.add(files: [file(real.chain)])

        let gone = await importer.add(files: [
            directory.appendingPathComponent("没有一"), directory.appendingPathComponent("没有二"),
        ])
        XCTAssertEqual(gone, .init(chosen: [.certificateChain], problem: .filesUnreadable))
        let mixed = try await importer.add(files: [
            file(Data("说明".utf8)), directory.appendingPathComponent("没有一"),
        ])
        XCTAssertEqual(mixed, .init(chosen: [.certificateChain], problem: .nothingRecognized))
        // 一个都没给不算读不出。
        let none = await importer.add(files: [])
        XCTAssertEqual(none, .init(chosen: [.certificateChain], problem: .nothingRecognized))
        XCTAssertEqual(
            notes.lines,
            [
                "carplay.identity.import outcome=refused problem=files_unreadable unreadable=2",
                "carplay.identity.import outcome=refused problem=nothing_recognized unreadable=1",
                "carplay.identity.import outcome=refused problem=nothing_recognized",
            ])
    }

    /// 读卡住了（云盘上没下载到本机的文件，读的那一下在等下载）：到点照「读不出」说，不一直等；先前选的不动。
    /// 卡住的那一下后来读回来的东西不进暂存——哪怕它是私钥、和先前选的证书链正好是一套。
    func testAReadThatHangsIsGivenUpOnAndWhatArrivesLateIsNotKept() async throws {
        let gate = ReadGate()
        let watched = WatchedBytes()
        let notes = ImportNotes()
        let store = KeychainAccessoryIdentityStore(
            service: "test.identity", account: "a", backend: FakeIdentityKeychain())
        let real = try RealKeyIdentity()
        let key = try file(real.x963)
        let behind = try file(Data("排在卡住的那一个后面".utf8))
        let readsBehind = ReadCount()
        let secret = real.x963
        let importer = AccessoryIdentityImporter(
            store: store, notes: notes,
            read: { url, limit in
                if url == behind { readsBehind.add() }
                guard url == key else { return AccessoryIdentityImporter.readInPlace(url, limit) }
                gate.enter()
                return watched.data(secret)
            }, readTimeLimit: 0.2)
        _ = try await importer.add(files: [file(real.chain)])

        let started = Date()
        let hung = await importer.add(files: [key, behind])
        XCTAssertEqual(hung, .init(chosen: [.certificateChain], problem: .filesUnreadable))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "到点就回，不等那一下读回来")
        XCTAssertEqual(
            notes.lines, ["carplay.identity.import outcome=refused problem=read_timed_out files=2"])

        // 卡住的那一下现在读回来了：读到的是私钥，和暂存里的证书链是一套——不收、不存。
        gate.open()
        gate.waitUntilEveryoneIsThrough()
        XCTAssertEqual(watched.releases(1), [true], "晚到的那一份：放掉的那一刻那块内存已经全是零")
        XCTAssertEqual(readsBehind.total, 0, "到点之后，排在卡住的那一个后面的不再去打开")
        XCTAssertEqual(store.presence(), .missing)
        gate.stayOpen()
        let again = try await importer.add(files: [file(Data("说明".utf8))])
        XCTAssertEqual(again, .init(chosen: [.certificateChain], problem: .nothingRecognized), "私钥没进暂存")
        // 不卡了再给一遍，照常收下、存上。
        let stored = await importer.add(files: [key])
        XCTAssertEqual(stored, .init(stored: true))
        XCTAssertEqual(watched.releases(2), [true, true], "照常收下的那一份也一样：清到的是读进来的原件，不是拷出来的一份")
    }

    /// 读的那一段这个对象是放开的：这中间叫了「丢」（离开那一页、退到后台），读回来的不收。
    func testWhatIsReadWhileTheDraftIsBeingDiscardedIsNotKept() async throws {
        let gate = ReadGate()
        let watched = WatchedBytes()
        let store = KeychainAccessoryIdentityStore(
            service: "test.identity", account: "a", backend: FakeIdentityKeychain())
        let real = try RealKeyIdentity()
        let key = try file(real.x963)
        let chain = try file(real.chain)
        let secret = real.x963
        let importer = AccessoryIdentityImporter(
            store: store,
            read: { url, limit in
                guard url == key else { return AccessoryIdentityImporter.readInPlace(url, limit) }
                gate.enter()
                return watched.data(secret)
            })
        async let reading = importer.add(files: [key])
        gate.waitUntilSomeoneIsWaiting()
        await importer.discardDraft()
        gate.open()
        let discarded = await reading
        XCTAssertEqual(discarded, .init(), "丢了之后才读回来的：不收，也没有不对")
        XCTAssertEqual(watched.releases(1), [true], "不收的那一份当场清零")
        gate.stayOpen()
        let after = await importer.add(files: [chain])
        XCTAssertEqual(after, .init(chosen: [.certificateChain]), "读回来的那把私钥不在暂存里，不会凑成一套存进去")
        XCTAssertEqual(store.presence(), .missing)
    }

    /// 两次交文件交错着来（界面那一头是排着队的，撞不到；这个对象自己要说得通）：一批还在读，另一批已经凑齐
    /// 存好、暂存清了——先前那一批是给上一套凑的，读回来不收，不落进清空了的暂存里。
    func testWhatWasStillBeingReadWhenAnotherBatchGotStoredIsNotKept() async throws {
        let gate = ReadGate()
        let watched = WatchedBytes()
        let store = KeychainAccessoryIdentityStore(
            service: "test.identity", account: "a", backend: FakeIdentityKeychain())
        let real = try RealKeyIdentity()
        let other = try RealKeyIdentity()
        let slowKey = try file(other.x963)
        let secret = other.x963
        let importer = AccessoryIdentityImporter(
            store: store,
            read: { url, limit in
                guard url == slowKey else { return AccessoryIdentityImporter.readInPlace(url, limit) }
                gate.enter()
                return watched.data(secret)
            })
        async let slow = importer.add(files: [slowKey])
        gate.waitUntilSomeoneIsWaiting()
        let stored = try await importer.add(files: [file(real.chain), file(real.x963)])
        XCTAssertEqual(stored, .init(stored: true))
        gate.open()
        let late = await slow
        XCTAssertEqual(late, .init(), "存好之后才读回来的那一把：不收")
        XCTAssertEqual(watched.releases(1), [true])
        gate.stayOpen()
        let after = try await importer.add(files: [file(Data("说明".utf8))])
        XCTAssertEqual(after, .init(problem: .nothingRecognized), "暂存里没有那把晚到的私钥")
    }

    /// 没有下文的两种：选了两个、一个读不出（记录里要有一笔）；两样都在时只再给一张单张证书（要有一句话，
    /// 不能是「两样都选了、没有不对、没存」）。
    func testNothingIsLeftWithoutAWord() async throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        let notes = ImportNotes()
        let importer = AccessoryIdentityImporter(store: store, notes: notes)
        let real = try RealKeyIdentity()
        let other = try RealKeyIdentity()

        let half = try await importer.add(files: [
            file(real.chain), directory.appendingPathComponent("没有这个文件"),
        ])
        XCTAssertEqual(half, .init(chosen: [.certificateChain]))
        XCTAssertEqual(notes.lines, ["carplay.identity.import outcome=incomplete unreadable=1"])

        let mismatched = try await importer.add(files: [file(other.x963)])
        XCTAssertEqual(mismatched, .init(chosen: [.certificateChain, .privateKey], problem: .mismatch))
        let loose = try await importer.add(files: [file(other.leaf)])
        XCTAssertEqual(loose, .init(chosen: [.certificateChain, .privateKey], problem: .mismatch))
        XCTAssertEqual(store.presence(), .missing)

        // 钥匙串那一下没成的：之后再给一样没有不对的，再试一遍，这一回写得进去就存上。
        await importer.discardDraft()
        backend.forcedWriteStatus = errSecInteractionNotAllowed
        let unsaved = try await importer.add(files: [file(real.chain), file(real.x963)])
        XCTAssertEqual(unsaved, .init(chosen: [.certificateChain, .privateKey], problem: .notStored))
        backend.forcedWriteStatus = nil
        let retried = try await importer.add(files: [file(real.leaf)])
        XCTAssertEqual(retried, .init(stored: true))
        XCTAssertNotEqual(store.presence(), .missing)
    }

    func testDiscardingForgetsWhatWasChosenAndRemovingDeletesTheStoredSet() async throws {
        let backend = FakeIdentityKeychain()
        let store = KeychainAccessoryIdentityStore(service: "test.identity", account: "a", backend: backend)
        let notes = ImportNotes()
        let importer = AccessoryIdentityImporter(store: store, notes: notes)
        let real = try RealKeyIdentity()

        _ = try await importer.add(files: [file(real.x963)])
        await importer.discardDraft()
        let afterDiscard = try await importer.add(files: [file(real.chain)])
        XCTAssertEqual(afterDiscard, .init(chosen: [.certificateChain]), "丢掉之后先前选的私钥不在了，不会凑成一套存进去")
        XCTAssertEqual(store.presence(), .missing)

        _ = try await importer.add(files: [file(real.x963)])
        XCTAssertNotEqual(store.presence(), .missing)
        let removed = await importer.remove()
        XCTAssertTrue(removed)
        XCTAssertEqual(store.presence(), .missing)

        backend.forcedDeleteStatus = errSecInteractionNotAllowed
        let failed = await importer.remove()
        XCTAssertFalse(failed)
        XCTAssertEqual(
            Array(notes.lines.suffix(2)),
            [
                "carplay.identity.import outcome=removed",
                "carplay.identity.import outcome=remove_failed osStatus=-25308",
            ])
    }
}

/// 系统现生成的一把真的 P-256 钥匙，加照它的公钥现造的假证书和证书链。
private struct RealKeyIdentity {
    let x963: Data
    let publicKey: SecKey
    let leaf: Data
    let chain: Data

    init() throws {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ]
        var error: Unmanaged<CFError>?
        let privateKey = try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, &error))
        x963 = try XCTUnwrap(SecKeyCopyExternalRepresentation(privateKey, &error) as Data?)
        publicKey = try XCTUnwrap(SecKeyCopyPublicKey(privateKey))
        leaf = Data(FakeIdentity.certificate(publicKey: [UInt8](x963.prefix(65))))
        chain = FakeIdentity.chain([FakeIdentity.unrelatedCertificate(), leaf])
    }

    func assembled() throws -> AccessoryIdentity {
        var files = [chain, x963]
        var draft = AccessoryIdentityDraft()
        _ = draft.add(&files)
        return try draft.assembled().get()
    }
}

/// 数某个文件被读了几回。
private final class ReadCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var total: Int { lock.withLock { count } }
}

/// 一块自己管的内存包成 `Data` 交出去（不拷贝）：`Data` 放掉它的那一刻，记下里面是不是已经全是零。
/// 拿它看「就地清零清到的是不是原件」——清的要是当场拷出来的一份，这块内存放掉时还是原来的内容。
/// 内容要比 `Data` 能直接装在自己身上的那几个字节长（私钥 97 字节够了），不然交出去时就被拷走了。
private final class WatchedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var zeroWhenReleased: [Bool] = []
    private let released = DispatchSemaphore(value: 0)

    func data(_ bytes: Data) -> Data {
        let count = bytes.count
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 1)
        bytes.copyBytes(to: pointer.assumingMemoryBound(to: UInt8.self), count: count)
        return Data(
            bytesNoCopy: pointer, count: count,
            deallocator: .custom { [self] pointer, count in
                let zero = UnsafeRawBufferPointer(start: pointer, count: count).allSatisfy { $0 == 0 }
                lock.lock()
                zeroWhenReleased.append(zero)
                lock.unlock()
                pointer.deallocate()
                released.signal()
            })
    }

    /// 等到一共放掉过 `count` 份（每一份最多等 5 秒），交回每一份放掉时是不是全零。
    func releases(_ count: Int) -> [Bool] {
        while true {
            lock.lock()
            let seen = zeroWhenReleased
            lock.unlock()
            if seen.count >= count { return seen }
            if released.wait(timeout: .now() + 5) == .timedOut { return seen }
        }
    }
}

/// 把读文件的那一下卡住的门：进来的线程等在这里，到开门为止。
private final class ReadGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var staysOpen = false
    private var waiting = 0
    private var through = 0
    private var entered = 0

    /// 读的线程叫：门关着就等。
    func enter() {
        condition.lock()
        entered += 1
        if !staysOpen {
            waiting += 1
            condition.broadcast()
            while !isOpen { condition.wait() }
            waiting -= 1
        }
        through += 1
        condition.broadcast()
        condition.unlock()
    }

    func open() {
        condition.lock()
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }

    /// 之后进来的不等了。
    func stayOpen() {
        condition.lock()
        isOpen = true
        staysOpen = true
        condition.broadcast()
        condition.unlock()
    }

    func waitUntilSomeoneIsWaiting() {
        condition.lock()
        while waiting == 0 { condition.wait() }
        condition.unlock()
    }

    /// 进来过的都出去了。
    func waitUntilEveryoneIsThrough() {
        condition.lock()
        while through < entered || entered == 0 { condition.wait() }
        condition.unlock()
    }
}

/// 假的钥匙串：记着一项的内容和那个不保密的属性。每次给出去的都是另拷的一份。
private final class FakeIdentityKeychain: KeychainCarPlayPairingIdentityStorage.Backend, @unchecked Sendable {
    private let lock = NSLock()
    var content: Data?
    var generic: Data?
    var forcedReadStatus: OSStatus?
    var forcedWriteStatus: OSStatus?
    var forcedDeleteStatus: OSStatus?
    var returnsWrongType = false
    var addRacesOnce = false
    var writes: [String] = []
    var deletes = 0
    var attributeReads = 0
    var contentReads = 0
    var lastAttributes: [CFString: Any]?

    func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, item: Any?) {
        lock.withLock {
            if query[kSecReturnAttributes] != nil { attributeReads += 1 }
            if let forcedReadStatus { return (forcedReadStatus, nil) }
            guard let content else { return (errSecItemNotFound, nil) }
            if query[kSecReturnAttributes] != nil {
                var attributes: [String: Any] = [kSecAttrService as String: "test.identity"]
                if let generic { attributes[kSecAttrGeneric as String] = Data([UInt8](generic)) }
                return (errSecSuccess, attributes)
            }
            contentReads += 1
            if returnsWrongType { return (errSecSuccess, "不是数据") }
            return (errSecSuccess, Data([UInt8](content)))
        }
    }

    func add(_ attributes: [CFString: Any]) -> OSStatus {
        lock.withLock {
            writes.append("add")
            if let forcedWriteStatus { return forcedWriteStatus }
            if addRacesOnce {
                addRacesOnce = false
                content = Data()
                return errSecDuplicateItem
            }
            guard content == nil else { return errSecDuplicateItem }
            keep(attributes)
            return errSecSuccess
        }
    }

    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus {
        lock.withLock {
            writes.append("update")
            if let forcedWriteStatus { return forcedWriteStatus }
            guard content != nil else { return errSecItemNotFound }
            keep(query.merging(attributes) { _, new in new })
            return errSecSuccess
        }
    }

    func delete(_ query: [CFString: Any]) -> OSStatus {
        lock.withLock {
            if let forcedDeleteStatus { return forcedDeleteStatus }
            deletes += 1
            guard content != nil else { return errSecItemNotFound }
            content = nil
            generic = nil
            return errSecSuccess
        }
    }

    /// 记下写进来的东西——内容另拷一份，不留着调用的人那一份（它写完就清零）。
    private func keep(_ attributes: [CFString: Any]) {
        content = (attributes[kSecValueData] as? Data).map { Data([UInt8]($0)) }
        generic = (attributes[kSecAttrGeneric] as? Data).map { Data([UInt8]($0)) }
        var kept = attributes
        kept[kSecValueData] = nil
        lastAttributes = kept
    }
}

private final class ImportNotes: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var written: [DiagnosticNote] = []

    func record(_ note: DiagnosticNote) {
        lock.withLock { written.append(note) }
    }

    var lines: [String] {
        lock.withLock {
            written.map { note in
                ([note.topic] + note.fields.map { "\($0.name)=\($0.value)" }).joined(separator: " ")
            }
        }
    }
}

private struct StubTimeSource: TimeSource {
    private struct Never: CancelToken { func cancel() {} }
    func now() -> Instant { Instant(nanos: 0) }
    func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken { Never() }
}

private struct StubRandom: RandomSource {
    func bytes(_ count: Int) -> Data { Data(count: count) }
}

private struct StubTransportFabric: TransportFabric {
    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        throw TransportError.refused
    }
    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        throw TransportError.refused
    }
}
#endif
