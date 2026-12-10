import BinaryPlist
import CarPlayCrypto
import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlaySameDevice

/// 配对身份：生成、存和读、认得的手机，以及存的地方用不了时怎么办。全程用内存里的存储，不碰钥匙串。
final class CarPlayPairingIdentityTests: XCTestCase {
    /// RFC 8032 第 7.1 节第 1 组：私钥和它的公钥。
    private let rfcPrivateKey = Data(hex: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
    private let rfcPublicKey = Data(hex: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")

    /// Python `plistlib` 写出的一份记录（和我们的编码器无关，字段都是编的）：版本 1、设备地址 `02:A1:B2:C3:D4:E5`、
    /// 配对标识 `1B4E28BA-…`、上面那把私钥、一部手机（标识 `3E9A7C10-…`，公钥是 0…31）。
    private let goldenRecord = Data(
        hex:
            "62706c6973743030d50102030405060c0d0e0f5b636f6e74726f6c6c6572735864657669636549445970616972696e67"
            + "49445a7369676e696e674b65795776657273696f6ea107d208090a0b526964536b65794f102433453941374331302d35"
            + "3541412d344231432d394432452d3046314132423343344435454f1020000102030405060708090a0b0c0d0e0f101112"
            + "131415161718191a1b1c1d1e1f5f101130323a41313a42323a43333a44343a45355f102431423445323842412d324641"
            + "312d343144322d383833462d3030313644334343413432374f10209d61b19deffd5a60ba844af492ec2cc44449c5697b"
            + "326919703bac031cae7f60100108131f28323d45474c4f537a9db1d8fb00000000000001010000000000000010000000"
            + "000000000000000000000000fd")

    // MARK: 生成

    func testAFreshIdentityHasARandomAddressAPrintableIDAndAMatchingKeyPair() throws {
        let identity = CarPlayPairingIdentity.generate()
        XCTAssertTrue(CarPlayPairingIdentity.isUnicastLocalMAC(identity.deviceID), identity.deviceID)
        XCTAssertTrue(CarPlayPairingIdentity.isUUIDText(identity.pairingID), identity.pairingID)
        XCTAssertTrue(identity.pairingID.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7F })
        XCTAssertEqual(identity.signingKey.count, 32)
        XCTAssertEqual(
            identity.publicKey, try CarPlayCrypto.ed25519PublicKey(privateKey: identity.signingKey))
        XCTAssertTrue(identity.controllers.isEmpty)

        // 不沿用配置里那两个写死的默认值。
        XCTAssertNotEqual(identity.deviceID, CarPlaySameDeviceConfig.defaultDeviceID)
        XCTAssertNotEqual(identity.pairingID, CarPlaySameDeviceConfig.defaultPairingID)

        let another = CarPlayPairingIdentity.generate()
        XCTAssertNotEqual(another.deviceID, identity.deviceID)
        XCTAssertNotEqual(another.pairingID, identity.pairingID)
        XCTAssertNotEqual(another.signingKey, identity.signingKey)
    }

    func testTheGeneratedIDIsAVersion4UUIDFromTheGivenRandomSource() {
        var zeros = ConstantGenerator(byte: 0x00)
        XCTAssertEqual(
            CarPlayPairingIdentity.makeUUID(using: &zeros), "00000000-0000-4000-8000-000000000000")
        var ones = ConstantGenerator(byte: 0xFF)
        XCTAssertEqual(
            CarPlayPairingIdentity.makeUUID(using: &ones), "FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF")
        var mixed = ConstantGenerator(byte: 0x0A)
        XCTAssertEqual(
            CarPlayPairingIdentity.makeUUID(using: &mixed), "0A0A0A0A-0A0A-4A0A-8A0A-0A0A0A0A0A0A",
            "不到 0x10 的字节也要写满两位")

        var random = ConstantGenerator(byte: 0xFF)
        let identity = CarPlayPairingIdentity.generate(
            using: &random, key: (privateKey: rfcPrivateKey, publicKey: rfcPublicKey))
        XCTAssertEqual(identity.deviceID, "FE:FF:FF:FF:FF:FF", "首字节清组播位、置本地管理位")
        XCTAssertEqual(identity.signingKey, rfcPrivateKey)
        XCTAssertEqual(identity.publicKey, rfcPublicKey)
    }

    // MARK: 存和读

    func testARecordRoundTripsWithItsControllersInOrder() throws {
        var identity = CarPlayPairingIdentity.generate()
        XCTAssertTrue(identity.remember(controllerID: Data("phone-b".utf8), publicKey: key(2)))
        XCTAssertTrue(identity.remember(controllerID: Data("phone-a".utf8), publicKey: key(1)))

        let restored = try CarPlayPairingIdentity(decoding: try identity.encoded())
        XCTAssertEqual(restored, identity)
        XCTAssertEqual(restored.controllers.map(\.id), [Data("phone-b".utf8), Data("phone-a".utf8)])
        XCTAssertEqual(restored.publicKey, identity.publicKey, "公钥不存，读回来时由私钥算出")
    }

    func testARecordWrittenByAnotherEncoderIsReadFieldByField() throws {
        let identity = try CarPlayPairingIdentity(decoding: goldenRecord)
        XCTAssertEqual(identity.deviceID, "02:A1:B2:C3:D4:E5")
        XCTAssertEqual(identity.pairingID, "1B4E28BA-2FA1-41D2-883F-0016D3CCA427")
        XCTAssertEqual(identity.signingKey, rfcPrivateKey)
        XCTAssertEqual(identity.publicKey, rfcPublicKey)
        XCTAssertEqual(
            identity.controllers,
            [
                .init(
                    id: Data("3E9A7C10-55AA-4B1C-9D2E-0F1A2B3C4D5E".utf8),
                    publicKey: Data((0..<32).map { UInt8($0) }))
            ])
        // 我们自己写出来的那份，别的解码器（这里是同一个内核的解析）读回来是同样的内容。
        XCTAssertEqual(try CarPlayPairingIdentity(decoding: try identity.encoded()), identity)
    }

    func testRecordsThatAreNotUsableAreRefusedWithTheirKind() throws {
        typealias Problem = CarPlayPairingIdentity.Problem
        let good: [String: BinaryPlist.Value] = [
            "version": .integer(1), "deviceID": .string("02:A1:B2:C3:D4:E5"),
            "pairingID": .string("1B4E28BA-2FA1-41D2-883F-0016D3CCA427"),
            "signingKey": .data(rfcPrivateKey),
            "controllers": .array([.dict(["id": .data(Data("phone".utf8)), "key": .data(key(1))])]),
        ]
        XCTAssertNoThrow(try CarPlayPairingIdentity(decoding: try BinaryPlist.serialize(.dict(good))))

        func controllers(_ entries: [BinaryPlist.Value]) -> BinaryPlist.Value { .array(entries) }
        func entry(id: Data, key: Data) -> BinaryPlist.Value { .dict(["id": .data(id), "key": .data(key)]) }
        let phone = Data("phone".utf8)
        let cases: [(String, BinaryPlist.Value?, Problem, String)] = [
            ("version", nil, .unreadable, "没有版本号"),
            ("version", .string("1"), .unreadable, "版本号不是整数"),
            ("version", .integer(2), .unsupportedVersion, "更新的版本"),
            ("version", .integer(0), .unsupportedVersion, "版本 0"),
            ("deviceID", nil, .invalidDeviceID, "没有设备地址"),
            ("deviceID", .string("03:A1:B2:C3:D4:E5"), .invalidDeviceID, "组播地址"),
            ("deviceID", .string("00:A1:B2:C3:D4:E5"), .invalidDeviceID, "不是本地管理的地址"),
            ("deviceID", .string("02:A1:B2:C3:D4"), .invalidDeviceID, "只有五段"),
            ("deviceID", .string("02:A1:B2:C3:D4:E5:F6"), .invalidDeviceID, "七段"),
            ("deviceID", .string("02:A1:B2:C3:D4:G5"), .invalidDeviceID, "不是十六进制"),
            ("deviceID", .string("02:A1:B2:C3:D4:5"), .invalidDeviceID, "有一段只有一位"),
            ("deviceID", .string("02-A1-B2-C3-D4-E5"), .invalidDeviceID, "不是冒号隔开"),
            ("deviceID", .data(Data([2, 1, 2, 3, 4, 5])), .invalidDeviceID, "不是文字"),
            ("pairingID", nil, .invalidPairingID, "没有配对标识"),
            ("pairingID", .string(""), .invalidPairingID, "空的"),
            ("pairingID", .string("\u{02}CLSD\u{01}"), .invalidPairingID, "带控制字符"),
            ("pairingID", .string("1B4E28BA2FA141D2883F0016D3CCA427"), .invalidPairingID, "没有分段"),
            ("pairingID", .string("1B4E28BA-2FA1-41D2-883F-0016D3CCA42"), .invalidPairingID, "少一位"),
            ("pairingID", .string("1B4E28BA-2FA1-41D2-883F-0016D3CCA42Z"), .invalidPairingID, "不是十六进制"),
            ("signingKey", nil, .invalidKey, "没有密钥"),
            ("signingKey", .data(rfcPrivateKey.dropLast()), .invalidKey, "密钥 31 字节"),
            ("signingKey", .data(rfcPrivateKey + Data([0])), .invalidKey, "密钥 33 字节"),
            ("signingKey", .string("key"), .invalidKey, "密钥不是数据"),
            ("controllers", nil, .invalidController, "没有手机表"),
            ("controllers", .dict([:]), .invalidController, "手机表不是数组"),
            ("controllers", controllers([.string("phone")]), .invalidController, "一项不是字典"),
            ("controllers", controllers([entry(id: Data(), key: key(1))]), .invalidController, "标识是空的"),
            (
                "controllers", controllers([entry(id: Data(count: 129), key: key(1))]), .invalidController,
                "标识太长"
            ),
            (
                "controllers", controllers([entry(id: phone, key: key(1).dropLast())]), .invalidController,
                "公钥 31 字节"
            ),
            (
                "controllers", controllers([entry(id: phone, key: key(1)), entry(id: phone, key: key(2))]),
                .invalidController, "同一个标识出现两次"
            ),
            (
                "controllers",
                controllers((0..<17).map { entry(id: Data("phone-\($0)".utf8), key: key(1)) }),
                .invalidController, "超过上限的 17 部"
            ),
        ]
        for (name, value, problem, what) in cases {
            var fields = good
            fields[name] = value
            let record = try BinaryPlist.serialize(.dict(fields))
            XCTAssertThrowsError(try CarPlayPairingIdentity(decoding: record), what) { error in
                XCTAssertEqual(error as? Problem, problem, what)
            }
        }

        for (record, what) in [
            (Data(), "空的"), (Data("not a plist".utf8), "不是 plist"),
            (try BinaryPlist.serialize(.array([])), "顶层不是字典"),
            (goldenRecord.dropLast(8), "截断的"),
        ] {
            XCTAssertThrowsError(try CarPlayPairingIdentity(decoding: record), what) { error in
                XCTAssertEqual(error as? Problem, .unreadable, what)
            }
        }

        // 边界上的仍然收：标识恰好 128 字节、手机恰好 16 部、小写的十六进制。
        var edge = good
        edge["controllers"] = controllers(
            [entry(id: Data(count: 128), key: key(1))]
                + (0..<15).map { entry(id: Data("phone-\($0)".utf8), key: key(2)) })
        edge["deviceID"] = .string("0a:a1:b2:c3:d4:e5")
        edge["pairingID"] = .string("1b4e28ba-2fa1-41d2-883f-0016d3cca427")
        let edgeIdentity = try CarPlayPairingIdentity(decoding: try BinaryPlist.serialize(.dict(edge)))
        XCTAssertEqual(edgeIdentity.controllers.count, 16)
    }

    // MARK: 认得的手机

    func testRememberingAPhoneAddsReplacesAndForgetsTheOldest() {
        var identity = CarPlayPairingIdentity.generate()
        let phone = Data("phone".utf8)
        XCTAssertTrue(identity.remember(controllerID: phone, publicKey: key(1)))
        XCTAssertFalse(identity.remember(controllerID: phone, publicKey: key(1)), "同一部、同一把公钥不算变")
        XCTAssertEqual(identity.knownControllers, [phone: key(1)])

        // 同一个标识换了公钥：以新的为准，并且排到最后（它是最近配上的）。
        XCTAssertTrue(identity.remember(controllerID: Data("other".utf8), publicKey: key(3)))
        XCTAssertTrue(identity.remember(controllerID: phone, publicKey: key(2)))
        XCTAssertEqual(identity.controllers.map(\.id), [Data("other".utf8), phone])
        XCTAssertEqual(identity.knownControllers[phone], key(2))

        // 形状不对的不记。
        XCTAssertFalse(identity.remember(controllerID: Data(), publicKey: key(1)))
        XCTAssertFalse(identity.remember(controllerID: Data(count: 129), publicKey: key(1)))
        XCTAssertFalse(identity.remember(controllerID: Data("short".utf8), publicKey: key(1).dropLast()))
        XCTAssertEqual(identity.controllers.count, 2)

        // 超过上限时忘掉最早记下的。
        for index in 0..<CarPlayPairingIdentity.controllerLimit {
            XCTAssertTrue(identity.remember(controllerID: Data("extra-\(index)".utf8), publicKey: key(9)))
        }
        XCTAssertEqual(identity.controllers.count, CarPlayPairingIdentity.controllerLimit)
        XCTAssertNil(identity.knownControllers[Data("other".utf8)])
        XCTAssertNil(identity.knownControllers[phone])
        XCTAssertEqual(identity.controllers.first?.id, Data("extra-0".utf8))
        XCTAssertEqual(identity.controllers.last?.id, Data("extra-15".utf8))
    }

    func testApplyingToAConfigurationFillsTheFiveItemsAndLeavesTheRest() throws {
        var identity = try CarPlayPairingIdentity(decoding: goldenRecord)
        _ = identity.remember(controllerID: Data("phone".utf8), publicKey: key(7))
        let base = CarPlaySameDeviceConfig(
            deviceName: "别的名字", usesPersonalHotspot: true, controlConnectTimeout: .seconds(30),
            setupPIN: "1234")
        let config = identity.applied(to: base)

        XCTAssertEqual(config.deviceID, "02:A1:B2:C3:D4:E5")
        XCTAssertEqual(config.pairingID, "1B4E28BA-2FA1-41D2-883F-0016D3CCA427")
        XCTAssertEqual(config.accessoryID, Data("1B4E28BA-2FA1-41D2-883F-0016D3CCA427".utf8))
        XCTAssertEqual(config.accessoryLTSK, rfcPrivateKey)
        XCTAssertEqual(config.accessoryLTPK, rfcPublicKey)
        XCTAssertEqual(config.knownControllers.count, 2)
        XCTAssertEqual(config.knownControllers[Data("phone".utf8)], key(7))

        var expected = base
        expected.deviceID = config.deviceID
        expected.pairingID = config.pairingID
        expected.accessoryLTSK = config.accessoryLTSK
        expected.accessoryLTPK = config.accessoryLTPK
        expected.knownControllers = config.knownControllers
        XCTAssertEqual(config, expected, "别的项不动")
    }

    func testPrintingAnIdentityShowsNoneOfItsContents() throws {
        var identity = try CarPlayPairingIdentity(decoding: goldenRecord)
        _ = identity.remember(controllerID: Data("phone-secret-id".utf8), publicKey: key(0xAB))
        var dumped = ""
        dump(identity, to: &dumped)
        dump(identity.controllers, to: &dumped)
        dump(identity.controllers[0], to: &dumped)
        let printed = [
            String(describing: identity), String(reflecting: identity), "\(identity)", dumped,
            String(describing: identity.controllers), String(reflecting: identity.controllers[0]),
            String(describing: Optional(identity)), String(describing: [identity]),
        ].joined(separator: "\n")

        XCTAssertTrue(printed.contains("CarPlayPairingIdentity(controllers: 2)"), printed)
        for secret in secrets(of: identity) + ["phone-secret-id", "abab", "ABAB", "171, 171"] {
            XCTAssertFalse(printed.contains(secret), "印出来的文字里有 \(secret.prefix(6))…：\(printed)")
        }
    }

    // MARK: 保管

    func testTheFirstRunCreatesAndStoresAndLaterRunsLoadTheSameIdentity() throws {
        let storage = MemoryStorage()
        let notes = NoteRecorder()
        let first = CarPlayPairingIdentityStore(storage: storage, notes: notes)
        XCTAssertEqual(first.origin, .created)
        XCTAssertNil(first.problem)
        XCTAssertNil(first.failedOperation)
        XCTAssertEqual(storage.writes, 1)
        XCTAssertEqual(try CarPlayPairingIdentity(decoding: try XCTUnwrap(storage.record)), first.identity)
        XCTAssertEqual(notes.lines, ["carplay.pairing_identity status=created controllers=0"])

        let second = CarPlayPairingIdentityStore(storage: storage, notes: notes)
        XCTAssertEqual(second.origin, .loaded)
        XCTAssertEqual(second.identity, first.identity)
        XCTAssertEqual(storage.writes, 1, "读得出来就不再写")
        XCTAssertEqual(notes.lines.last, "carplay.pairing_identity status=loaded controllers=0")

        // 同一次运行里每次投屏拿到的都是同一份。
        XCTAssertEqual(second.configuration(), second.configuration())
        XCTAssertEqual(second.configuration().deviceID, first.identity.deviceID)
        XCTAssertEqual(second.configuration().pairingID, first.identity.pairingID)
        XCTAssertEqual(second.configuration().accessoryLTPK, first.identity.publicKey)
    }

    func testAPairedPhoneIsStoredAndKnownOnTheNextRun() throws {
        let storage = MemoryStorage()
        let notes = NoteRecorder()
        let store = CarPlayPairingIdentityStore(storage: storage, notes: notes)
        let phone = Data("3E9A7C10-55AA-4B1C-9D2E-0F1A2B3C4D5E".utf8)

        XCTAssertTrue(store.configuration().knownControllers.isEmpty)
        store.onPairing(phone, key(5))
        XCTAssertEqual(store.configuration().knownControllers, [phone: key(5)], "下一次投屏就认得")
        XCTAssertEqual(storage.writes, 2)
        XCTAssertEqual(notes.lines.last, "carplay.pairing_identity.remembered controllers=1 saved=1")

        // 同一部手机再配一次：不写、不记。
        store.onPairing(phone, key(5))
        XCTAssertEqual(storage.writes, 2)
        XCTAssertEqual(notes.lines.count, 2)

        let nextRun = CarPlayPairingIdentityStore(storage: storage, notes: notes)
        XCTAssertEqual(nextRun.origin, .loaded)
        XCTAssertEqual(nextRun.identity, store.identity)
        XCTAssertEqual(nextRun.configuration().knownControllers, [phone: key(5)])
        XCTAssertEqual(notes.lines.last, "carplay.pairing_identity status=loaded controllers=1")
    }

    func testAnUnusableStoredRecordIsReplacedAndItsKindIsNoted() throws {
        for (record, problem) in [
            (Data("garbage".utf8), "unreadable"),
            (
                try BinaryPlist.serialize(.dict(["version": .integer(9)])), "unsupported_version"
            ),
        ] {
            let storage = MemoryStorage(record: record)
            let notes = NoteRecorder()
            let store = CarPlayPairingIdentityStore(storage: storage, notes: notes)
            XCTAssertEqual(store.origin, .replaced)
            XCTAssertEqual(store.problem?.rawValue, problem)
            XCTAssertEqual(storage.writes, 1)
            XCTAssertEqual(
                try CarPlayPairingIdentity(decoding: try XCTUnwrap(storage.record)), store.identity)
            XCTAssertEqual(
                notes.lines, ["carplay.pairing_identity status=replaced controllers=0 problem=\(problem)"])
        }
    }

    func testWhenTheStoredRecordCannotBeReadItIsLeftAloneAndAnInMemoryIdentityIsUsed() throws {
        let kept = try CarPlayPairingIdentity(decoding: goldenRecord)
        let storage = MemoryStorage(record: goldenRecord)
        storage.readFailure = NSError(domain: "NSOSStatusErrorDomain", code: -34018)
        let notes = NoteRecorder()
        let store = CarPlayPairingIdentityStore(storage: storage, notes: notes)

        XCTAssertEqual(store.origin, .temporary)
        XCTAssertEqual(store.failedOperation, .read)
        XCTAssertNotEqual(store.identity.pairingID, kept.pairingID)
        XCTAssertEqual(
            notes.lines,
            [
                "carplay.pairing_identity status=temporary controllers=0 failed=read detail=NSOSStatusErrorDomain#-34018"
            ])

        // 这一次运行里照样记得配上的手机，但绝不去写：存着的那份可能是好的，只是这会儿读不到。
        let before = store.identity
        store.remember(controllerID: Data("phone".utf8), publicKey: key(1))
        XCTAssertEqual(store.identity.deviceID, before.deviceID)
        XCTAssertEqual(store.identity.pairingID, before.pairingID)
        XCTAssertEqual(store.configuration().knownControllers.count, 1)
        XCTAssertEqual(storage.writes, 0)
        XCTAssertEqual(storage.record, goldenRecord, "存着的那份原封不动")
        XCTAssertEqual(notes.lines.last, "carplay.pairing_identity.remembered controllers=1 saved=skipped")

        // 存的地方好了之后，下一次运行读回来的还是原来那份。
        storage.readFailure = nil
        XCTAssertEqual(CarPlayPairingIdentityStore(storage: storage).identity, kept)
    }

    func testWhenANewIdentityCannotBeStoredItIsKeptInMemoryAndStoredOnceWritingWorks() throws {
        let storage = MemoryStorage()
        storage.writeFailure = NSError(domain: "NSOSStatusErrorDomain", code: -25308)
        let notes = NoteRecorder()
        let store = CarPlayPairingIdentityStore(storage: storage, notes: notes)
        XCTAssertEqual(store.origin, .temporary)
        XCTAssertEqual(store.failedOperation, .write)
        XCTAssertNil(storage.record)
        XCTAssertEqual(
            notes.lines,
            [
                "carplay.pairing_identity status=temporary controllers=0 failed=write detail=NSOSStatusErrorDomain#-25308"
            ])

        // 还是存不进去：内存里记着，诊断里说没存成。
        store.remember(controllerID: Data("phone-1".utf8), publicKey: key(1))
        XCTAssertEqual(store.configuration().knownControllers.count, 1)
        XCTAssertEqual(
            notes.lines.last,
            "carplay.pairing_identity.remembered controllers=1 saved=0 detail=NSOSStatusErrorDomain#-25308")

        // 之后能写了：下一次记手机时把整份（含之前没存成的）存下来。
        storage.writeFailure = nil
        store.remember(controllerID: Data("phone-2".utf8), publicKey: key(2))
        XCTAssertEqual(notes.lines.last, "carplay.pairing_identity.remembered controllers=2 saved=1")
        let nextRun = CarPlayPairingIdentityStore(storage: storage)
        XCTAssertEqual(nextRun.origin, .loaded)
        XCTAssertEqual(nextRun.identity, store.identity)
    }

    func testAFailedSaveOfAPhoneKeepsItForThisRunAndSaysSo() throws {
        let storage = MemoryStorage()
        let notes = NoteRecorder()
        let store = CarPlayPairingIdentityStore(storage: storage, notes: notes)
        let stored = storage.record

        storage.writeFailure = NSError(domain: "NSOSStatusErrorDomain", code: -25308)
        store.remember(controllerID: Data("phone".utf8), publicKey: key(1))
        XCTAssertEqual(store.configuration().knownControllers.count, 1)
        XCTAssertEqual(storage.record, stored)
        XCTAssertEqual(
            notes.lines.last,
            "carplay.pairing_identity.remembered controllers=1 saved=0 detail=NSOSStatusErrorDomain#-25308")
    }

    func testNotesNeverCarryAnyPartOfTheIdentity() throws {
        let notes = NoteRecorder()
        let storage = MemoryStorage()
        var identities: [CarPlayPairingIdentity] = []

        let created = CarPlayPairingIdentityStore(storage: storage, notes: notes)
        created.remember(controllerID: Data("phone-secret-id".utf8), publicKey: key(0xAB))
        identities.append(created.identity)
        identities.append(CarPlayPairingIdentityStore(storage: storage, notes: notes).identity)

        // 存储的错误里夹带了记录本身（实现的一方不该这样写）：摘要也不能把它带出来。
        let leaked = try created.identity.encoded().base64EncodedString()
        let leaky = MemoryStorage()
        leaky.writeFailure = LeakyError(text: leaked)
        let temporary = CarPlayPairingIdentityStore(storage: leaky, notes: notes)
        temporary.remember(controllerID: Data("phone-secret-id".utf8), publicKey: key(0xAB))
        identities.append(temporary.identity)

        let corrupt = MemoryStorage(record: Data("garbage".utf8))
        identities.append(CarPlayPairingIdentityStore(storage: corrupt, notes: notes).identity)

        let text = notes.lines.joined(separator: "\n")
        XCTAssertGreaterThanOrEqual(notes.lines.count, 6)
        XCTAssertTrue(text.contains("failed=write detail="), text)
        for start in stride(from: 0, to: leaked.count - 16, by: 16) {
            let from = leaked.index(leaked.startIndex, offsetBy: start)
            let window = String(leaked[from..<leaked.index(from, offsetBy: 16)])
            XCTAssertFalse(text.contains(window), "诊断里有存储错误夹带的记录内容：\(text)")
        }
        for identity in identities {
            for secret in secrets(of: identity) + ["phone-secret-id"] {
                XCTAssertFalse(text.contains(secret), "诊断里有身份的内容（\(secret.prefix(6))…）：\(text)")
            }
        }
        let allowed: Set<String> = ["status", "controllers", "problem", "failed", "detail", "saved"]
        for note in notes.snapshot() {
            XCTAssertTrue(note.fields.allSatisfy { allowed.contains($0.name) }, "\(note)")
        }
    }

    func testTheCallbackDoesNotKeepTheStoreAlive() {
        let storage = MemoryStorage()
        var store: CarPlayPairingIdentityStore? = CarPlayPairingIdentityStore(storage: storage)
        let callback = store!.onPairing
        weak let released = store
        store = nil
        XCTAssertNil(released)
        callback(Data("phone".utf8), key(1))
        XCTAssertEqual(storage.writes, 1, "保管的人不在了，回调什么都不做")
    }

    func testPhonesRememberedFromManyThreadsAllLandAndTheStoredRecordMatches() throws {
        let storage = MemoryStorage()
        let store = CarPlayPairingIdentityStore(storage: storage)
        let phones = CarPlayPairingIdentity.controllerLimit
        DispatchQueue.concurrentPerform(iterations: 400) { index in
            let phone = index % phones
            store.remember(
                controllerID: Data("phone-\(phone)".utf8), publicKey: Data(repeating: UInt8(phone), count: 32)
            )
            _ = store.configuration()
        }
        let identity = store.identity
        XCTAssertEqual(identity.controllers.count, phones)
        XCTAssertEqual(Set(identity.controllers.map(\.id)).count, phones)
        XCTAssertEqual(storage.writes, 1 + phones, "每部手机只在第一次配上时写一次")
        XCTAssertEqual(
            try CarPlayPairingIdentity(decoding: try XCTUnwrap(storage.record)), identity,
            "最后存下的那份就是内存里的这份")
    }

    // MARK: 辅助

    private func key(_ byte: UInt8) -> Data { Data(repeating: byte, count: 32) }

    /// 一份身份里不该出现在任何输出里的东西：设备地址、配对标识、两把钥的十六进制和 Base64。
    private func secrets(of identity: CarPlayPairingIdentity) -> [String] {
        var found = [identity.deviceID, identity.pairingID]
        for data in [identity.signingKey, identity.publicKey] {
            let hex = data.map { byte -> String in
                let text = String(byte, radix: 16)
                return byte < 0x10 ? "0" + text : text
            }.joined()
            found += [String(hex.prefix(16)), String(hex.prefix(16)).uppercased()]
            found.append(String(data.base64EncodedString().prefix(12)))
        }
        return found
    }
}

/// 每个字节都一样的「随机」源。
private struct ConstantGenerator: RandomNumberGenerator {
    let byte: UInt8
    mutating func next() -> UInt64 { UInt64(byte) &* 0x0101_0101_0101_0101 }
}

private struct LeakyError: Error, CustomStringConvertible {
    let text: String
    var description: String { "write failed for \(text)" }
}

private final class MemoryStorage: CarPlayPairingIdentityStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    private var writeCount = 0
    private var failRead: (any Error)?
    private var failWrite: (any Error)?

    init(record: Data? = nil) { stored = record }

    var record: Data? { lock.withLock { stored } }
    var writes: Int { lock.withLock { writeCount } }
    var readFailure: (any Error)? {
        get { lock.withLock { failRead } }
        set { lock.withLock { failRead = newValue } }
    }
    var writeFailure: (any Error)? {
        get { lock.withLock { failWrite } }
        set { lock.withLock { failWrite = newValue } }
    }

    func read() throws -> Data? {
        try lock.withLock {
            if let failRead { throw failRead }
            return stored
        }
    }

    func write(_ record: Data) throws {
        try lock.withLock {
            if let failWrite { throw failWrite }
            stored = record
            writeCount += 1
        }
    }
}

private final class NoteRecorder: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [DiagnosticNote] = []

    func record(_ note: DiagnosticNote) { lock.withLock { entries.append(note) } }
    func snapshot() -> [DiagnosticNote] { lock.withLock { entries } }

    /// `主题 名=值 名=值`，按写的顺序。
    var lines: [String] {
        snapshot().map { note in
            ([note.topic] + note.fields.map { "\($0.name)=\($0.value)" }).joined(separator: " ")
        }
    }
}

extension Data {
    fileprivate init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
