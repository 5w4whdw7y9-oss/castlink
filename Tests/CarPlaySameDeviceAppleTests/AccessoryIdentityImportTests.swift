import CastLinkPorts
import XCTest

@testable import CarPlaySameDeviceApple

/// 「安装包不带配件证书时在设置里导入」不分平台的那一半：按内容认文件、从证书链里
/// 找叶证书、一个个选时的暂存、存进钥匙串的那一项的拼法。全用现造的假身份，Linux 上也跑。
final class AccessoryIdentityFileTests: XCTestCase {
    private let identity = FakeIdentity(seed: 1)

    func testFilesAreRecognisedByContentWhateverTheyAreCalled() {
        let leaf = identity.certificate()
        let chain = FakeIdentity.chain([FakeIdentity.unrelatedCertificate(), leaf])
        XCTAssertEqual(AccessoryIdentityFile.kind(of: identity.privateKey), .privateKey)
        XCTAssertEqual(AccessoryIdentityFile.kind(of: chain), .certificateChain)
        XCTAssertEqual(AccessoryIdentityFile.kind(of: leaf), .certificate)
        XCTAssertEqual(AccessoryIdentityFile.kind(of: FakeIdentity.pem("PKCS7", chain)), .certificateChain)
        XCTAssertEqual(AccessoryIdentityFile.kind(of: FakeIdentity.pem("CERTIFICATE", leaf)), .certificate)
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: Data("\u{feff}\r\n".utf8) + FakeIdentity.pem("CERTIFICATE", leaf)),
            .certificate, "开头的 BOM 和空行不碍事")
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: FakeIdentity.indefiniteChain([leaf])), .certificateChain)
    }

    func testAPrivateKeyIsExactly97BytesStartingWith04() {
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: Data([0x04] + [UInt8](repeating: 7, count: 95))), .unknown)
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: Data([0x04] + [UInt8](repeating: 7, count: 97))), .unknown)
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: Data([0x03] + [UInt8](repeating: 7, count: 96))), .unknown)
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: Data([0x04] + [UInt8](repeating: 7, count: 96))), .privateKey)
    }

    func testOtherWaysOfWritingAPrivateKeyAreNamedAsUnsupportedNotGuessed() {
        let key = [UInt8](repeating: 9, count: 32)
        // PKCS#8：序列 { 版本 0, 算法, 八位串 }；SEC1：序列 { 版本 1, 八位串 }；`.p12`：序列 { 版本 3, 序列 }。
        let pkcs8 = FakeDER.sequence(
            FakeDER.integer([0]), FakeDER.sequence(FakeDER.oid(FakeDER.ecPublicKey)),
            FakeDER.element(0x04, key))
        let sec1 = FakeDER.sequence(FakeDER.integer([1]), FakeDER.element(0x04, key))
        let p12 = FakeDER.sequence(FakeDER.integer([3]), FakeDER.sequence(FakeDER.oid(FakeDER.plainData)))
        for file in [pkcs8, sec1, p12] {
            XCTAssertEqual(AccessoryIdentityFile.kind(of: Data(file)), .unsupportedPrivateKey)
        }
        for label in ["PRIVATE KEY", "EC PRIVATE KEY", "ENCRYPTED PRIVATE KEY", "RSA PRIVATE KEY"] {
            XCTAssertEqual(
                AccessoryIdentityFile.kind(of: FakeIdentity.pem(label, Data(sec1))), .unsupportedPrivateKey,
                label)
        }
        // 标签写着私钥的，正文是什么都不看（连解都不解）。
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: Data("-----BEGIN EC PRIVATE KEY-----\n不是 Base64".utf8)),
            .unsupportedPrivateKey)
    }

    func testArchivesAreRecognisedByTheirOpeningBytes() {
        XCTAssertEqual(AccessoryIdentityFile.kind(of: Data([0x50, 0x4b, 0x03, 0x04, 0, 0])), .archive(.zip))
        XCTAssertEqual(
            AccessoryIdentityFile.kind(
                of: Data([0x50, 0x4b, 0x05, 0x06] + [UInt8](repeating: 0, count: 18))), .archive(.zip))
        XCTAssertEqual(AccessoryIdentityFile.kind(of: Data([0x1f, 0x8b, 0x08, 0x00])), .archive(.gzip))
        var tar = [UInt8](repeating: 0, count: 1024)
        tar.replaceSubrange(257..<262, with: Array("ustar".utf8))
        XCTAssertEqual(AccessoryIdentityFile.kind(of: Data(tar)), .archive(.tar))
        XCTAssertEqual(AccessoryIdentityFile.kind(of: Data([0x50, 0x4b, 0x01, 0x02])), .unknown)
    }

    func testThingsThatClaimToBeCertificatesButCannotBeReadSaySo() {
        let leaf = identity.certificate()
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: FakeIdentity.pem("CERTIFICATE", Data("这不是证书".utf8))),
            .unreadableCertificate)
        // 开头是「签名数据」的对象标识，后面的结构不对。
        let broken = FakeDER.sequence(
            FakeDER.oid(FakeDER.signedData), FakeDER.tagged(0, FakeDER.integer([1])))
        XCTAssertEqual(AccessoryIdentityFile.kind(of: Data(broken)), .unreadableCertificate)
        // 证书链后面多出字节：握手时是原样出示的，多一个字节也不是原来那份。
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: FakeIdentity.chain([leaf]) + Data([0])), .unreadableCertificate)
    }

    func testAPEMFileIsJudgedByAllItsBlocksAndACertificateThatWillNotDecodeSaysSo() {
        let leaf = identity.certificate()
        // 有的工具写出来的私钥文件，头一段是曲线参数，第二段才是私钥：照样说「别种写法的私钥」。
        let parameters = FakeIdentity.pem(
            "EC PARAMETERS", Data([0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]))
        let key = FakeIdentity.pem("EC PRIVATE KEY", Data([1, 2, 3]))
        XCTAssertEqual(AccessoryIdentityFile.kind(of: parameters + key), .unsupportedPrivateKey)
        XCTAssertEqual(AccessoryIdentityFile.kind(of: parameters), .unknown, "只有曲线参数、没有私钥的不是")
        // 证书和私钥写在同一个文件里的：私钥是别种写法，整个文件照这个说。
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: FakeIdentity.pem("CERTIFICATE", leaf) + key),
            .unsupportedPrivateKey)

        // 自称证书 / 证书链，Base64 坏了、截断了、解开不是那种东西：都是「读不出」，不是「不认识」。
        for label in ["CERTIFICATE", "PKCS7", "CMS", "TRUSTED CERTIFICATE"] {
            XCTAssertEqual(
                AccessoryIdentityFile.kind(
                    of: Data("-----BEGIN \(label)-----\n这不是 Base64\n-----END \(label)-----\n".utf8)),
                .unreadableCertificate, label)
            XCTAssertEqual(
                AccessoryIdentityFile.kind(of: Data("-----BEGIN \(label)-----\nMIIB".utf8)),
                .unreadableCertificate,
                "\(label)：没有收尾那一行")
            XCTAssertEqual(
                AccessoryIdentityFile.kind(of: FakeIdentity.pem(label, Data([1, 2, 3]))),
                .unreadableCertificate, label)
        }
        // 别的标签解不开的，还是不认识。
        XCTAssertEqual(
            AccessoryIdentityFile.kind(
                of: Data("-----BEGIN X509 CRL-----\n这不是 Base64\n-----END X509 CRL-----\n".utf8)),
            .unknown)
    }

    func testEverythingElseIsUnknown() {
        let leaf = identity.certificate()
        XCTAssertEqual(AccessoryIdentityFile.kind(of: Data()), .unknown)
        XCTAssertEqual(AccessoryIdentityFile.kind(of: Data("说明：把这三个文件放进去".utf8)), .unknown)
        XCTAssertEqual(AccessoryIdentityFile.kind(of: leaf + Data([0])), .unknown, "证书后面多出字节")
        XCTAssertEqual(AccessoryIdentityFile.kind(of: leaf.dropLast()), .unknown)
        // 「序列套序列」开头、却不是证书的东西。
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: Data(FakeDER.sequence(FakeDER.sequence(FakeDER.integer([1]))))),
            .unknown)
        // 别种内容的 PKCS#7（不是「签名数据」）。
        XCTAssertEqual(
            AccessoryIdentityFile.kind(
                of: Data(FakeDER.sequence(FakeDER.oid(FakeDER.plainData), FakeDER.tagged(0)))),
            .unknown)
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: FakeIdentity.pem("X509 CRL", Data([1, 2, 3]))), .unknown)
        // 超过单个文件上限的，连看都不看。
        XCTAssertEqual(
            AccessoryIdentityFile.kind(of: leaf + Data(count: AccessoryIdentityFile.maximumFileBytes)),
            .unknown)
    }

    func testACertificateGivesItsPublicKeyAndValidity() throws {
        let leaf = try XCTUnwrap(AccessoryCertificate(der: identity.certificate()))
        XCTAssertEqual([UInt8](leaf.publicKey), identity.publicKey)
        XCTAssertEqual(leaf.publicKey, identity.privateKey.prefix(AccessoryIdentityFile.publicKeyByteCount))
        XCTAssertEqual(leaf.validity.notBefore, 1_767_225_600, "2026-01-01 00:00:00 协调世界时")
        XCTAssertEqual(leaf.validity.notAfter, 2_082_758_400, "2036-01-01 00:00:00 协调世界时")

        let old = try XCTUnwrap(AccessoryCertificate(der: identity.certificate(withVersion: false)))
        XCTAssertEqual([UInt8](old.publicKey), identity.publicKey, "没有版本那一项的老证书")

        // 从一个更大的 `Data` 里切出来的（下标不从 0 起）也读得对。
        let padded = Data([0xff, 0xff, 0xff]) + identity.certificate()
        let sliced = try XCTUnwrap(AccessoryCertificate(der: padded.dropFirst(3)))
        XCTAssertEqual([UInt8](sliced.publicKey), identity.publicKey)
    }

    func testBothWaysOfWritingADateAreReadAndOtherWaysAreLeftUnknown() throws {
        func validity(_ notBefore: [UInt8], _ notAfter: [UInt8]) throws -> AccessoryIdentityValidity {
            try XCTUnwrap(
                AccessoryCertificate(der: identity.certificate(notBefore: notBefore, notAfter: notAfter))
            )
            .validity
        }
        // 两位年份：50–99 算 19xx，00–49 算 20xx。
        let century = try validity(FakeDER.utcTime("500101000000Z"), FakeDER.utcTime("491231235959Z"))
        XCTAssertEqual(century.notBefore, -631_152_000, "1950-01-01")
        XCTAssertEqual(century.notAfter, 2_524_607_999, "2049-12-31 23:59:59")
        // 四位年份。
        let long = try validity(
            FakeDER.generalizedTime("20500101000000Z"), FakeDER.generalizedTime("21000301120000Z"))
        XCTAssertEqual(long.notBefore, 2_524_608_000, "2050-01-01")
        XCTAssertEqual(long.notAfter, 4_107_585_600, "2100-03-01 12:00:00（2100 年不是闰年）")
        // 不带秒、带时差、带小数、月份不对、不是数字：读不懂的那一头是 nil，证书照样读得出。
        for odd in [
            "2601010000Z", "260101000000+0800", "260101000000.5Z", "261301000000Z", "26010100000xZ",
            "260231000000Z", "230229000000Z", "260431000000Z", "260100000000Z",
        ] {
            let one = try validity(FakeDER.utcTime(odd), FakeDER.utcTime("360101000000Z"))
            XCTAssertNil(one.notBefore, odd)
            XCTAssertEqual(one.notAfter, 2_082_758_400)
        }
        XCTAssertNil(
            try validity(FakeDER.generalizedTime("260101000000Z"), FakeDER.utcTime("360101000000Z")).notBefore
        )
        // 闰年的 2 月 29 日是有的（2024；2000 也是，1900、2100 不是）。
        let leap = try validity(FakeDER.utcTime("240229000000Z"), FakeDER.generalizedTime("21000229000000Z"))
        XCTAssertEqual(leap.notBefore, 1_709_164_800, "2024-02-29")
        XCTAssertNil(leap.notAfter, "2100 年没有 2 月 29 日")
    }

    func testDatesAgreeWithTheSystemCalendarAcrossLeapYears() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        for (year, month, day) in [
            (1970, 1, 1), (1999, 12, 31), (2000, 2, 29), (2000, 3, 1), (2024, 2, 29), (2026, 12, 7),
            (2038, 1, 19), (2100, 2, 28), (2100, 3, 1), (2400, 2, 29), (1950, 6, 15),
        ] {
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day)))
            let expected = Int64(date.timeIntervalSince1970)
            let civil = CivilDate(year: year, month: month, day: day)
            XCTAssertEqual(civil.daysSince1970 * 86_400, expected, "\(year)-\(month)-\(day)")
            XCTAssertEqual(CivilDate(secondsSince1970: expected), civil)
            XCTAssertEqual(CivilDate(secondsSince1970: expected + 86_399), civil, "这一天的最后一秒")
        }
        // 连着数四百年，一天不差、一天不重。
        var previous = CivilDate(year: 1900, month: 1, day: 1).daysSince1970 - 1
        for offset in 0..<146_097 {
            let civil = CivilDate(secondsSince1970: (previous + 1) * 86_400)
            XCTAssertEqual(civil.daysSince1970, previous + 1, "第 \(offset) 天")
            previous += 1
        }
    }

    func testValidityIsOnlyEverALabelNeverAVerdict() {
        let validity = AccessoryIdentityValidity(notBefore: 1_000, notAfter: 2_000)
        XCTAssertEqual(validity.state(at: 999), .notYetValid(from: 1_000))
        XCTAssertEqual(validity.state(at: 1_000), .valid)
        XCTAssertEqual(validity.state(at: 2_000), .valid)
        XCTAssertEqual(validity.state(at: 2_001), .expired(since: 2_000))
        XCTAssertEqual(AccessoryIdentityValidity(notBefore: nil, notAfter: 2_000).state(at: 5), .valid)
        XCTAssertEqual(
            AccessoryIdentityValidity(notBefore: nil, notAfter: 2_000).state(at: 2_001),
            .expired(since: 2_000))
        XCTAssertEqual(AccessoryIdentityValidity(notBefore: nil, notAfter: nil).state(at: 5), .unknown)
    }

    func testAChainListsItsCertificatesInOrder() throws {
        let intermediate = FakeIdentity.unrelatedCertificate()
        let leaf = identity.certificate()
        for chain in [
            FakeIdentity.chain([intermediate, leaf]), FakeIdentity.indefiniteChain([intermediate, leaf]),
        ] {
            let found = try XCTUnwrap(AccessoryCertificateChain.certificates(in: chain))
            XCTAssertEqual(found.map(\.der), [intermediate, leaf])
            XCTAssertEqual([UInt8](found[1].publicKey), identity.publicKey)
        }
        XCTAssertEqual(AccessoryCertificateChain.certificates(in: FakeIdentity.chain([]))?.count, 0)
        // 没带「证书们」那一项的：不是读不出，是空的。
        let bare = FakeDER.sequence(
            FakeDER.oid(FakeDER.signedData),
            FakeDER.tagged(
                0,
                FakeDER.sequence(
                    FakeDER.integer([1]), FakeDER.set(), FakeDER.sequence(FakeDER.oid(FakeDER.plainData)),
                    FakeDER.set())))
        XCTAssertEqual(AccessoryCertificateChain.certificates(in: Data(bare))?.count, 0)
        XCTAssertNil(AccessoryCertificateChain.certificates(in: leaf), "一张证书不是证书链")
        XCTAssertNil(AccessoryCertificateChain.certificates(in: FakeIdentity.chain([leaf]) + Data([0])))
        // 证书多过上限的整份不要。
        let many = (0..<17).map { FakeIdentity(seed: UInt8($0 + 10)).certificate(serial: UInt8($0)) }
        XCTAssertNil(AccessoryCertificateChain.certificates(in: FakeIdentity.chain(many)))
        XCTAssertEqual(
            AccessoryCertificateChain.certificates(in: FakeIdentity.chain(Array(many.prefix(16))))?.count, 16)
    }

    /// 选进来的文件是不可信的输入：截短的、任何一个字节被改掉的，都只能是「认不出 / 读不出」，不能崩、不能读越界。
    func testDamagedFilesNeverCrashTheReader() {
        let leaf = identity.certificate()
        let files = [
            leaf, FakeIdentity.chain([FakeIdentity.unrelatedCertificate(), leaf]),
            FakeIdentity.indefiniteChain([leaf]), FakeIdentity.pem("CERTIFICATE", leaf),
        ]
        for file in files {
            for length in 0..<file.count {
                _ = AccessoryIdentityFile.kind(of: file.prefix(length))
                _ = AccessoryCertificateChain.certificates(in: file.prefix(length))
            }
            for index in 0..<file.count {
                for value: UInt8 in [0x00, 0x7f, 0x80, 0x81, 0x84, 0xff] where file[index] != value {
                    var damaged = file
                    damaged[index] = value
                    _ = AccessoryIdentityFile.kind(of: damaged)
                    _ = AccessoryCertificateChain.certificates(in: damaged)
                    _ = AccessoryCertificate(der: damaged)
                }
            }
        }
        // 一层套一层套到很深的：到上限就不读了。
        let deep = Data([UInt8](repeating: 0x30, count: 2_000).flatMap { [$0, 0x80] })
        XCTAssertEqual(AccessoryIdentityFile.kind(of: deep), .unknown)
        XCTAssertNil(AccessoryCertificate(der: deep))
        // 长度写得比文件还长、写成 5 个字节的。
        XCTAssertNil(AccessoryCertificate(der: Data([0x30, 0x84, 0x7f, 0xff, 0xff, 0xff, 0x30, 0x00])))
        XCTAssertNil(AccessoryCertificate(der: Data([0x30, 0x85, 0x00, 0x00, 0x00, 0x00, 0x02, 0x30, 0x00])))
    }
}

final class AccessoryIdentityDraftTests: XCTestCase {
    private let identity = FakeIdentity(seed: 1)
    private var leaf: Data { identity.certificate() }
    private var chain: Data { FakeIdentity.chain([FakeIdentity.unrelatedCertificate(), leaf]) }

    private func add(
        _ files: [Data], to draft: inout AccessoryIdentityDraft,
        expander: AccessoryIdentityDraft.Expander? = nil
    ) -> AccessoryIdentityDraft.Added {
        var copies = files.map { Data([UInt8]($0)) }
        let added = draft.add(&copies, expandingWith: expander)
        XCTAssertTrue(copies.isEmpty, "交进去的内容收走并清掉")
        return added
    }

    func testPickedOneAtATimeItSaysWhatIsStillMissingThenHandsOverTheSet() throws {
        var draft = AccessoryIdentityDraft()
        XCTAssertEqual(draft.lacking, [.certificateChain, .privateKey])
        guard case .failure(.incomplete) = draft.assembled() else { return XCTFail("没选齐不该交得出来") }

        XCTAssertEqual(
            add([chain], to: &draft),
            .init(taken: [.certificateChain], ignored: 0, problem: nil))
        XCTAssertEqual(draft.chosen, [.certificateChain])
        XCTAssertEqual(draft.lacking, [.privateKey])
        guard case .failure(.incomplete) = draft.assembled() else { return XCTFail("没选齐不该交得出来") }

        XCTAssertEqual(add([identity.privateKey], to: &draft).taken, [.privateKey])
        XCTAssertEqual(draft.lacking, [])
        let assembled = try draft.assembled().get()
        XCTAssertEqual(assembled.certificateChain, chain, "证书链原样，一个字节不动")
        XCTAssertEqual(assembled.leaf.der, leaf, "叶证书是链里公钥和私钥对得上的那一张，不是头一张")
        XCTAssertEqual(assembled.privateKey.withBytes { Data($0) }, identity.privateKey)
    }

    func testAPEMChainIsStoredUnwrapped() throws {
        var draft = AccessoryIdentityDraft()
        _ = add([FakeIdentity.pem("PKCS7", chain), identity.privateKey], to: &draft)
        XCTAssertEqual(try draft.assembled().get().certificateChain, chain, "手机要的是二进制的那一份")
    }

    func testPickingTheSameKindAgainReplacesTheEarlierOne() throws {
        let other = FakeIdentity(seed: 2)
        let otherChain = FakeIdentity.chain([other.certificate()])
        var draft = AccessoryIdentityDraft()
        _ = add([chain, identity.privateKey], to: &draft)
        let first = try draft.assembled().get().privateKey

        XCTAssertEqual(add([other.privateKey], to: &draft).taken, [.privateKey])
        XCTAssertTrue(first.withBytes { $0.allSatisfy { $0 == 0 } }, "被顶掉的那把私钥当场清零")
        guard case .failure(.certificateKeyMismatch) = draft.assembled() else {
            return XCTFail("新私钥和旧证书链不是一套")
        }
        XCTAssertEqual(add([otherChain], to: &draft).taken, [.certificateChain])
        XCTAssertEqual(try draft.assembled().get().leaf.der, other.certificate())
    }

    func testTwoDifferentSetsInOneGoAreRefusedAndNothingChanges() throws {
        let other = FakeIdentity(seed: 2)
        var draft = AccessoryIdentityDraft()
        _ = add([chain, identity.privateKey], to: &draft)

        let twoKeys = add([other.privateKey, FakeIdentity(seed: 3).privateKey], to: &draft)
        XCTAssertEqual(
            twoKeys, .init(taken: [], ignored: 0, problem: .multipleIdentities))
        let twoChains = add(
            [FakeIdentity.chain([other.certificate()]), FakeIdentity.chain([leaf])], to: &draft)
        XCTAssertEqual(twoChains.problem, .multipleIdentities)
        XCTAssertEqual(try draft.assembled().get().leaf.der, leaf, "原来那一套原样不动")

        // 一模一样的好几份算一份；写法不同（PEM 包着的）但内容一样的证书链也算一份。
        var fresh = AccessoryIdentityDraft()
        let same = add(
            [identity.privateKey, chain, identity.privateKey, FakeIdentity.pem("PKCS7", chain)], to: &fresh)
        XCTAssertEqual(
            same,
            .init(taken: [.certificateChain, .privateKey], ignored: 0, problem: nil))
    }

    func testLooseCertificatesNextToTheChainAreNotASecondSet() throws {
        // 别人的目录里常并排放着中间证书和叶证书两张 `.cer`：都不算「不止一套」。
        var draft = AccessoryIdentityDraft()
        let added = add([FakeIdentity.unrelatedCertificate(), leaf, chain, identity.privateKey], to: &draft)
        XCTAssertEqual(
            added,
            .init(taken: [.certificateChain, .privateKey], ignored: 0, problem: nil))
        XCTAssertEqual(try draft.assembled().get().leaf.der, leaf)

        // 只选了一张单独的证书：不算认不出，也不算选齐了哪一样。
        var onlyLeaf = AccessoryIdentityDraft()
        XCTAssertEqual(
            add([leaf], to: &onlyLeaf), .init(taken: [], ignored: 0, problem: nil))
        XCTAssertEqual(onlyLeaf.lacking, [.certificateChain, .privateKey])
    }

    /// 选错过一张单独的证书（续期之前的旧叶证书）：重新选一次证书链就好了——旧的那一张不跟着留下。
    func testPickingTheChainAgainForgetsTheLooseCertificatesGivenBefore() throws {
        var draft = AccessoryIdentityDraft()
        _ = add([chain, identity.privateKey, identity.certificate(serial: 2)], to: &draft)
        guard case .failure(.leafNotInChain) = draft.assembled() else { return XCTFail("另给的不是链里那一张") }

        XCTAssertEqual(add([chain], to: &draft).taken, [.certificateChain])
        XCTAssertEqual(try draft.assembled().get().leaf.der, leaf, "只换证书链：先前那一张旧的不再算")

        // 和证书链同一次选进来的照样核。
        _ = add([chain, identity.certificate(serial: 2)], to: &draft)
        guard case .failure(.leafNotInChain) = draft.assembled() else { return XCTFail("这一次一起给的要核") }
        // 只换私钥不清：另给的证书是对着证书链给的。
        _ = add([identity.privateKey], to: &draft)
        guard case .failure(.leafNotInChain) = draft.assembled() else { return XCTFail("换私钥不该把它清掉") }
    }

    func testAChainThatDoesNotCarryTheMatchingCertificateIsAMismatch() {
        let other = FakeIdentity(seed: 2)
        var draft = AccessoryIdentityDraft()
        _ = add([FakeIdentity.chain([other.certificate()]), identity.privateKey], to: &draft)
        guard case .failure(.certificateKeyMismatch) = draft.assembled() else { return XCTFail("证书链和私钥不是一套") }

        // 另给的叶证书和私钥对得上、证书链里却没有它：说的是「叶证书与证书链不匹配」。
        _ = add([leaf], to: &draft)
        guard case .failure(.leafNotInChain) = draft.assembled() else { return XCTFail("叶证书不在链里") }

        // 链里有一张公钥对得上的，另给的那张公钥也对得上、却不是同一张（比如续期前后的两张）。
        var renewed = AccessoryIdentityDraft()
        _ = add([chain, identity.privateKey, identity.certificate(serial: 2)], to: &renewed)
        guard case .failure(.leafNotInChain) = renewed.assembled() else { return XCTFail("另给的不是链里那一张") }

        var empty = AccessoryIdentityDraft()
        _ = add([FakeIdentity.chain([]), identity.privateKey], to: &empty)
        guard case .failure(.certificateKeyMismatch) = empty.assembled() else { return XCTFail("链里一张都没有") }
    }

    func testFilesItCannotUseAreCountedOrNamed() {
        var draft = AccessoryIdentityDraft()
        let readme = Data("说明".utf8)
        XCTAssertEqual(
            add([readme, Data([1, 2, 3])], to: &draft),
            .init(taken: [], ignored: 2, problem: .nothingRecognized))
        XCTAssertEqual(
            add([readme, chain], to: &draft),
            .init(taken: [.certificateChain], ignored: 1, problem: nil))

        // 还缺私钥，而给的是别种写法的：收下别的，把这一样说出来。
        let pemKey = FakeIdentity.pem("EC PRIVATE KEY", Data([1, 2, 3]))
        var second = AccessoryIdentityDraft()
        XCTAssertEqual(
            add([chain, pemKey], to: &second),
            .init(taken: [.certificateChain], ignored: 0, problem: .unsupportedPrivateKey)
        )
        // 私钥已经有了，包里顺带的别种写法不用提。
        _ = add([identity.privateKey], to: &second)
        XCTAssertNil(add([chain, pemKey], to: &second).problem)
        // 私钥已经有了，单独再选一个别种写法的：要说，不然像是没反应。
        XCTAssertEqual(add([pemKey], to: &second).problem, .unsupportedPrivateKey)

        let brokenChain = FakeIdentity.chain([leaf]) + Data([0])
        var third = AccessoryIdentityDraft()
        XCTAssertEqual(add([brokenChain, identity.privateKey], to: &third).problem, .certificateUnreadable)
        XCTAssertEqual(third.chosen, [.privateKey])
    }

    func testAnArchiveIsOpenedByTheExpanderAndItsEntriesAreTreatedLikePickedFiles() throws {
        let zip = Data([0x50, 0x4b, 0x03, 0x04, 1, 2, 3])
        let entries = [Data("说明".utf8), chain, leaf, identity.privateKey, Data([0x1f, 0x8b, 0x08])]
        var asked: [Data] = []
        var draft = AccessoryIdentityDraft()
        let added = add([zip], to: &draft) { archive in
            asked.append(archive)
            return entries
        }
        XCTAssertEqual(asked, [zip], "整个文件交给解包的那一头，只交一次")
        // 说明文件和包里套着的压缩包不理：两个都算「已忽略」，套着的不往里解。
        XCTAssertEqual(
            added,
            .init(taken: [.certificateChain, .privateKey], ignored: 2, problem: nil))
        XCTAssertEqual(try draft.assembled().get().leaf.der, leaf)
    }

    /// 是不是压缩包由解包的那一头说：认不出的文件（开头看着不像压缩包的也算）都问它一句。
    func testFilesItDoesNotRecogniseAreOfferedToTheArchiveReader() throws {
        let readme = Data("说明：把证书链和私钥放进来".utf8)
        let oldTar = Data([UInt8](repeating: 0x41, count: 600))  // 开头没有记号的东西：只有解包的那一头认得出
        var asked: [Data] = []
        var draft = AccessoryIdentityDraft()
        let added = add([readme, oldTar, chain], to: &draft) { archive in
            asked.append(archive)
            if archive == oldTar { return [self.identity.privateKey, Data("包里的说明".utf8)] }
            throw AccessoryIdentityArchiveFailure.notAnArchive
        }
        XCTAssertEqual(asked, [readme, oldTar], "认得出是证书链的不去问")
        XCTAssertEqual(added, .init(taken: [.certificateChain, .privateKey], ignored: 2, problem: nil))

        // 看着不像压缩包、解包的那一头说它是、可又解不开的：照压缩包的毛病说，不悄悄忽略。
        var other = AccessoryIdentityDraft()
        let damaged = add([oldTar], to: &other) { _ in throw AccessoryIdentityArchiveFailure.unreadable }
        XCTAssertEqual(damaged.problem, .archiveUnreadable)
        // 看着像压缩包（开头是 zip 的记号）、解包的那一头却说不是：读不出。
        let zipLike = Data([0x50, 0x4b, 0x03, 0x04, 9, 9])
        let refused = add([zipLike], to: &other) { _ in throw AccessoryIdentityArchiveFailure.notAnArchive }
        XCTAssertEqual(refused.problem, .archiveUnreadable)
        // 认不出、又大过压缩包上限的：不问，照无关的文件算。
        let big = Data(count: AccessoryIdentityFile.maximumArchiveBytes + 1)
        let ignored = add([big], to: &other) { _ in
            XCTFail("不该问")
            return []
        }
        XCTAssertEqual(ignored, .init(taken: [], ignored: 1, problem: .nothingRecognized))
    }

    /// 接上真的解包（`ArchiveReading`）走一遍：现造的 tar（带记号的、不带记号的老式的）和不压缩的 zip。
    func testRealArchivesAreOpenedByTheDefaultReader() throws {
        let entries: [(String, Data)] = [
            ("说明.txt", Data("说明".utf8)), ("certs/chain.p7b", chain), ("certs/key.bin", identity.privateKey),
        ]
        for (name, archive) in [
            ("tar", FakeArchive.tar(entries)), ("老式 tar", FakeArchive.tar(entries, ustar: false)),
            ("zip", FakeArchive.storedZip(entries)),
        ] {
            var draft = AccessoryIdentityDraft()
            var files = [archive]
            let added = draft.add(&files)
            XCTAssertEqual(
                added, .init(taken: [.certificateChain, .privateKey], ignored: 1, problem: nil), name)
            XCTAssertEqual(try draft.assembled().get().leaf.der, leaf, name)
        }

        // 一个包里两把不一样的私钥。
        var two = AccessoryIdentityDraft()
        var twoKeys = [
            FakeArchive.tar([("a.bin", identity.privateKey), ("b.bin", FakeIdentity(seed: 2).privateKey)])
        ]
        XCTAssertEqual(two.add(&twoKeys).problem, .multipleIdentitiesInArchive)

        // 解包的那一头的几种「不行」各换成哪一句。
        var draft = AccessoryIdentityDraft()
        var sevenZip = [Data([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c, 0, 4]) + Data(count: 64)]
        XCTAssertEqual(draft.add(&sevenZip).problem, .archiveUnsupported, "7z：不支持此压缩格式")
        var cut = [FakeArchive.storedZip(entries).dropLast(30)]
        XCTAssertEqual(draft.add(&cut).problem, .archiveUnreadable, "截断的 zip：无法读取压缩包")
        var text = [Data("只是一段说明".utf8)]
        XCTAssertEqual(
            draft.add(&text), .init(taken: [], ignored: 1, problem: .nothingRecognized), "不是压缩包：无关的文件")
        var tooMany = [FakeArchive.tar((0..<65).map { ("f\($0)", Data([UInt8($0)])) })]
        XCTAssertEqual(draft.add(&tooMany).problem, .archiveTooLarge, "条目太多：压缩包过大")
    }

    func testAnArchiveWithTwoSetsOrOneThatCannotBeOpenedIsRefusedWhole() {
        let zip = Data([0x50, 0x4b, 0x03, 0x04])
        var draft = AccessoryIdentityDraft()
        _ = add([chain], to: &draft)

        let two = add([zip], to: &draft) { _ in
            [self.identity.privateKey, FakeIdentity(seed: 2).privateKey]
        }
        XCTAssertEqual(two, .init(taken: [], ignored: 0, problem: .multipleIdentitiesInArchive))

        // 包里只有一把、包外面又选了另一把：不是包的毛病，是选的毛病——话不一样（请重新选 / 请改包）。
        let across = add([FakeIdentity(seed: 3).privateKey, zip], to: &draft) { _ in
            [self.identity.privateKey, Data("说明".utf8)]
        }
        XCTAssertEqual(across, .init(taken: [], ignored: 1, problem: .multipleIdentities))
        // 包里包外是同一把：算一份，照收。
        var fresh = AccessoryIdentityDraft()
        let same = add([identity.privateKey, zip], to: &fresh) { _ in
            [self.identity.privateKey, self.chain]
        }
        XCTAssertEqual(same, .init(taken: [.certificateChain, .privateKey], ignored: 0, problem: nil))

        let cases: [(AccessoryIdentityArchiveFailure, AccessoryIdentityDraft.Problem)] = [
            (.tooLarge, .archiveTooLarge), (.unreadable, .archiveUnreadable),
            (.encrypted, .archiveEncrypted), (.unsupported, .archiveUnsupported),
        ]
        for (failure, problem) in cases {
            XCTAssertEqual(add([zip], to: &draft) { _ in throw failure }.problem, problem)
        }
        struct SomethingElse: Error {}
        XCTAssertEqual(add([zip], to: &draft) { _ in throw SomethingElse() }.problem, .archiveUnreadable)
        XCTAssertEqual(add([zip], to: &draft).problem, .archiveUnsupported, "没有接解包的那一头时明说，不当成认不出")

        // 超过上限的压缩包不交给解包的那一头。
        let huge = zip + Data(count: AccessoryIdentityFile.maximumArchiveBytes)
        XCTAssertEqual(
            add([huge], to: &draft) { _ in
                XCTFail("不该解")
                return []
            }.problem, .archiveTooLarge)

        // 和压缩包一起选的别的文件：压缩包不行，这一次整个不要。
        XCTAssertEqual(
            add([identity.privateKey, zip], to: &draft) { _ in
                throw AccessoryIdentityArchiveFailure.encrypted
            }.taken, [])
        XCTAssertEqual(draft.chosen, [.certificateChain], "先前选的原样不动")
    }

    func testWipingTheDraftZeroesTheKeyEvenWhereItWasHandedOut() throws {
        var draft = AccessoryIdentityDraft()
        _ = add([chain, identity.privateKey], to: &draft)
        let handedOut = try draft.assembled().get().privateKey
        XCTAssertFalse(handedOut.withBytes { $0.allSatisfy { $0 == 0 } })

        draft.wipe()
        XCTAssertTrue(handedOut.withBytes { $0.allSatisfy { $0 == 0 } }, "交出去的和暂存的是同一份")
        XCTAssertEqual(handedOut.count, 97)
        XCTAssertEqual(draft.chosen, [])
        guard case .failure(.incomplete) = draft.assembled() else { return XCTFail("清掉之后什么都没有") }
    }

    func testTheWordsWrittenToDiagnosticsAreFixed() {
        // 记进 `carplay.identity problem=` 的就是这几个词，属于对外记录格式，不可随意改名。
        XCTAssertEqual(
            AccessoryIdentityDraft.Problem.allCases.map(\.rawValue),
            [
                "nothing_recognized", "private_key_unsupported", "certificate_unreadable",
                "multiple_identities", "multiple_identities_in_archive",
                "archive_too_large", "archive_unreadable", "archive_encrypted", "archive_unsupported",
                "certificate_key_mismatch", "leaf_not_in_chain", "incomplete",
            ])
        XCTAssertEqual(
            AccessoryIdentityDraft.Part.allCases.map(\.rawValue), ["certificate_chain", "private_key"])
    }
}

/// 这一层的词接到界面那个口子（`CastLinkPorts.AccessoryIdentityImporting`）时怎么并。
final class AccessoryIdentityImportMappingTests: XCTestCase {
    func testEveryWordOfTheDraftHasItsPlaceOnTheInterfaceSide() {
        let expected: [AccessoryIdentityDraft.Problem: AccessoryIdentityImportProblem?] = [
            .nothingRecognized: .nothingRecognized, .unsupportedPrivateKey: .unsupportedPrivateKey,
            .certificateUnreadable: .certificateUnreadable, .multipleIdentities: .multipleIdentities,
            .multipleIdentitiesInArchive: .multipleIdentitiesInArchive, .archiveTooLarge: .archiveTooLarge,
            .archiveUnreadable: .archiveUnreadable, .archiveEncrypted: .archiveEncrypted,
            .archiveUnsupported: .archiveUnsupported,
            // 两种对不上，界面说同一句。
            .certificateKeyMismatch: .mismatch, .leafNotInChain: .mismatch,
            // 还没凑齐不是错。
            .incomplete: nil,
        ]
        XCTAssertEqual(expected.count, AccessoryIdentityDraft.Problem.allCases.count, "加了词要在这里定它并到哪一种")
        for problem in AccessoryIdentityDraft.Problem.allCases {
            XCTAssertEqual(AccessoryIdentityImportProblem(problem), expected[problem] ?? nil, "\(problem)")
        }
        XCTAssertEqual(AccessoryIdentityPart(.certificateChain), .certificateChain)
        XCTAssertEqual(AccessoryIdentityPart(.privateKey), .privateKey)
        XCTAssertEqual(AccessoryIdentityDraft.Part.allCases.count, AccessoryIdentityPart.allCases.count)
    }
}

final class AccessoryIdentityRecordTests: XCTestCase {
    private let identity = FakeIdentity(seed: 1)

    private func assembled() throws -> AccessoryIdentity {
        var draft = AccessoryIdentityDraft()
        var files = [
            FakeIdentity.chain([FakeIdentity.unrelatedCertificate(), identity.certificate()]),
            identity.privateKey,
        ]
        _ = draft.add(&files)
        return try draft.assembled().get()
    }

    func testTheRecordIsOneCompactBinaryItemWithAFixedLayout() throws {
        let set = try assembled()
        let record = AccessoryIdentityRecord.encode(set, importedAt: 0x0102_0304_0506_0708)
        let bytes = record.withBytes { [UInt8]($0) }
        let chain = [UInt8](set.certificateChain)
        var expected = Array("CLAI".utf8) + [1] + [1, 2, 3, 4, 5, 6, 7, 8]
        expected += [0, 0, UInt8(chain.count >> 8), UInt8(chain.count & 0xff)] + chain
        expected += [0, 0, 0, 97] + [UInt8](identity.privateKey)
        XCTAssertEqual(bytes, expected)
    }

    func testReadingItBackFindsTheLeafAgainAndGivesTheSameSet() throws {
        let set = try assembled()
        for importedAt: Int64 in [0, 1_796_600_000, -1, .max] {
            let record = AccessoryIdentityRecord.encode(set, importedAt: importedAt)
            let read = try XCTUnwrap(record.withBytes { AccessoryIdentityRecord.decode($0) })
            XCTAssertEqual(read.importedAt, importedAt)
            XCTAssertEqual(read.identity.certificateChain, set.certificateChain)
            XCTAssertEqual(read.identity.leaf, set.leaf)
            XCTAssertTrue(read.identity.privateKey.hasSameBytes(as: set.privateKey))
            XCTAssertFalse(read.identity.privateKey === set.privateKey, "读出来的是另一份，各清各的")
        }
    }

    func testADamagedRecordIsNotRead() throws {
        let set = try assembled()
        let good = AccessoryIdentityRecord.encode(set, importedAt: 5).withBytes { [UInt8]($0) }
        func read(_ bytes: [UInt8]) -> Bool {
            bytes.withUnsafeBytes { AccessoryIdentityRecord.decode($0) } != nil
        }
        XCTAssertTrue(read(good))
        for length in 0..<good.count { XCTAssertFalse(read(Array(good.prefix(length))), "截到 \(length) 字节") }
        XCTAssertFalse(read(good + [0]), "后面多出字节")
        var other = good
        other[0] = UInt8(ascii: "X")
        XCTAssertFalse(read(other), "记号不对")
        other = good
        other[4] = 2
        XCTAssertFalse(read(other), "不认识的版本")
        // 私钥那一段换成另一把：链里没有和它对得上的证书。
        other = good
        other.replaceSubrange((good.count - 97)..., with: [UInt8](FakeIdentity(seed: 2).privateKey))
        XCTAssertFalse(read(other), "证书链和私钥不是一套")
        // 任何一个字节被改掉都不能崩（读不读得出不论）。
        for index in good.indices {
            var damaged = good
            damaged[index] ^= 0xff
            _ = read(damaged)
        }
    }
}

final class AccessoryIdentitySummaryTests: XCTestCase {
    func testTheSummaryKeepsOnlyDatesAndRoundTrips() throws {
        typealias Summary = AccessoryIdentityRecord.Summary
        let full = Summary(importedAt: 0x0102_0304_0506_0708, validity: .init(notBefore: -5, notAfter: 9))
        let bytes = [UInt8](full.encoded())
        XCTAssertEqual(bytes.count, 30)
        XCTAssertEqual(Array(bytes.prefix(14)), Array("CLAS".utf8) + [1, 3] + [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(Array(bytes[14..<22]), [UInt8](repeating: 0xff, count: 7) + [0xfb], "负数（1970 年以前）")
        XCTAssertEqual(Array(bytes[22...]), [0, 0, 0, 0, 0, 0, 0, 9])
        XCTAssertEqual(Summary(encoded: full.encoded()), full)

        // 日期读不懂的那一头存成「没有」，读回来还是没有——和「正好是 1970 年整」分得开。
        for validity in [
            AccessoryIdentityValidity(notBefore: nil, notAfter: 9),
            AccessoryIdentityValidity(notBefore: 0, notAfter: nil),
            AccessoryIdentityValidity(notBefore: nil, notAfter: nil),
        ] {
            let summary = Summary(importedAt: 7, validity: validity)
            XCTAssertEqual(Summary(encoded: summary.encoded()), summary)
        }
    }

    func testADamagedSummaryIsNotRead() {
        typealias Summary = AccessoryIdentityRecord.Summary
        let good = [UInt8](Summary(importedAt: 7, validity: .init(notBefore: 1, notAfter: 2)).encoded())
        XCTAssertNotNil(Summary(encoded: Data(good)))
        for length in 0..<good.count { XCTAssertNil(Summary(encoded: Data(good.prefix(length)))) }
        XCTAssertNil(Summary(encoded: Data(good + [0])))
        for (index, value) in [(0, UInt8(ascii: "X")), (4, 2), (5, 4)] {
            var other = good
            other[index] = value
            XCTAssertNil(Summary(encoded: Data(other)), "第 \(index) 个字节")
        }
        // 从别的 `Data` 里切出来的（下标不从 0 起）也读得对。
        XCTAssertNotNil(Summary(encoded: Data([9, 9] + good).dropFirst(2)))
    }
}

final class SecretBytesTests: XCTestCase {
    func testItHoldsItsOwnCopyAndWipesInPlace() {
        var source: [UInt8] = [1, 2, 3, 4]
        let secret = source.withUnsafeBytes { SecretBytes(copying: $0) }
        source[0] = 9
        XCTAssertEqual(secret.withBytes { [UInt8]($0) }, [1, 2, 3, 4])
        XCTAssertEqual(secret.count, 4)

        let same = [UInt8]([1, 2, 3, 4]).withUnsafeBytes { SecretBytes(copying: $0) }
        let shorter = [UInt8]([1, 2, 3]).withUnsafeBytes { SecretBytes(copying: $0) }
        XCTAssertTrue(secret.hasSameBytes(as: same))
        XCTAssertFalse(secret.hasSameBytes(as: shorter))

        secret.wipe()
        XCTAssertEqual(secret.withBytes { [UInt8]($0) }, [0, 0, 0, 0])
        XCTAssertFalse(secret.hasSameBytes(as: same))
    }

    /// 两个线程同时互相比：各拿各的锁再拿对方的会一个等着一个。等 20 秒没比完就是锁死了。
    func testTwoThreadsComparingEachOtherDoNotDeadlock() {
        let one = [UInt8](repeating: 7, count: 97).withUnsafeBytes { SecretBytes(copying: $0) }
        let other = [UInt8](repeating: 7, count: 97).withUnsafeBytes { SecretBytes(copying: $0) }
        let different = [UInt8](repeating: 8, count: 97).withUnsafeBytes { SecretBytes(copying: $0) }
        let group = DispatchGroup()
        for worker in 0..<8 {
            DispatchQueue.global().async(group: group) {
                for _ in 0..<4_000 {
                    let same = worker % 2 == 0 ? one.hasSameBytes(as: other) : other.hasSameBytes(as: one)
                    if !same { XCTFail("内容一样却说不一样") }
                }
            }
        }
        guard group.wait(timeout: .now() + 20) == .success else {
            // 锁死了：那两把锁还被卡住的线程握着，下面再去比会把这条用例自己也卡住——说完就到此为止。
            return XCTFail("互相比的两个线程锁死了")
        }
        XCTAssertFalse(one.hasSameBytes(as: different))
        XCTAssertFalse(different.hasSameBytes(as: one))
        XCTAssertTrue(one.hasSameBytes(as: one))
    }

    func testWipingADataZeroesTheBufferItOwns() {
        // 让 `Data` 就用我们给的这块内存（不拷贝、也不替我们释放），清完回头看这块内存。
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 97, alignment: 1)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0xaa)
        var data = Data(bytesNoCopy: buffer.baseAddress!, count: buffer.count, deallocator: .none)
        SecretBytes.wipe(&data)
        XCTAssertTrue(data.isEmpty)
        XCTAssertTrue(buffer.allSatisfy { $0 == 0 }, "独占那块存储时，清的是原件")

        // 别处还握着同一块存储时，清掉的不是原件——所以私钥一律拷进 `SecretBytes`，不只靠这个。
        var shared = Data([UInt8](repeating: 0xbb, count: 97))
        let other = shared
        SecretBytes.wipe(&shared)
        XCTAssertEqual(other, Data([UInt8](repeating: 0xbb, count: 97)))
    }

    func testAnEmptyOneIsFine() {
        let empty = SecretBytes(count: 0) { _ in }
        XCTAssertEqual(empty.count, 0)
        empty.wipe()
        XCTAssertEqual(empty.withBytes { $0.count }, 0)
    }
}
