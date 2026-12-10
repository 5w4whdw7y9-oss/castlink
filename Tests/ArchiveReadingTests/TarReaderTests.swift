import XCTest

@testable import ArchiveReading

/// tar：几种写法都读得出；不是普通文件的、明显无关的不给；头里的每个数都核；上限。
final class TarReaderTests: XCTestCase {
    private func read(_ tar: TarBuilder, limits: ArchiveReader.Limits = .standard) throws -> [Data] {
        try ArchiveReader.files(in: tar.data, limits: limits)
    }

    private func assertFails(
        _ tar: TarBuilder, _ expected: ArchiveReader.Failure, _ what: String,
        limits: ArchiveReader.Limits = .standard, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try read(tar, limits: limits), what, file: file, line: line) { error in
            XCTAssertEqual(error as? ArchiveReader.Failure, expected, what, file: file, line: line)
        }
    }

    /// 三样假文件，照给的写法。
    private func threeFiles(_ flavour: TarBuilder.Flavour) -> TarBuilder {
        var tar = TarBuilder()
        tar.entry("identity/certificate.p7b", Fake.chain.bytes, flavour: flavour)
        tar.entry("identity/leaf.cer", Fake.cert.bytes, flavour: flavour)
        tar.entry(
            "identity/private.x963", Fake.key.bytes, type: flavour == .v7 ? "\0" : "0", flavour: flavour)
        tar.end()
        return tar
    }

    func testFilesComeOutInOrderInEveryFlavour() throws {
        for flavour in [TarBuilder.Flavour.v7, .ustar, .gnu] {
            XCTAssertEqual(
                try read(threeFiles(flavour)), [Fake.chain.data, Fake.cert.data, Fake.key.data], "\(flavour)")
        }
    }

    func testEachFileIsItsOwnStorage() throws {
        // 调用的人拿到以后会把私钥那一份就地抹掉：每一份得是自己单独的一块，不是从同一块大缓冲上切下来的。
        for file in try read(threeFiles(.ustar)) { XCTAssertEqual(file.startIndex, 0) }
    }

    func testThingsThatAreNotOrdinaryFilesAreLeftOut() throws {
        var tar = TarBuilder()
        tar.entry("identity/", type: "5")
        tar.entry("old-style-directory/", type: "\0", flavour: .v7)
        tar.entry("identity/link", type: "2")
        tar.entry("identity/hard", type: "1")
        tar.entry("identity/char", type: "3")
        tar.entry("identity/block", type: "4")
        tar.entry("identity/pipe", type: "6")
        tar.entry("identity/contiguous", Fake.note.bytes, type: "7")
        tar.entry("identity/private.x963", Fake.key.bytes)
        tar.end()
        XCTAssertEqual(try read(tar), [Fake.note.data, Fake.key.data], "类型 7（连续文件）当普通文件；别的都不给")
    }

    func testLinksAndDirectoriesCarryNoContentWhateverTheirSizeFieldSays() throws {
        // 照规矩，链接、目录、设备后面不跟内容；老工具有往它们的大小里写数的。要是照那个数跳，后面的条目就丢了。
        for type: Character in ["1", "2", "3", "4", "5", "6"] {
            var tar = TarBuilder()
            tar.entry("something", type: type, sizeField: TarBuilder.octal(4096, width: 12))
            tar.entry("private.x963", Fake.key.bytes)
            tar.end()
            XCTAssertEqual(try read(tar), [Fake.key.data], "类型 \(type) 的大小写着 4096")
        }
    }

    func testAnUnknownTypeIsSkippedTogetherWithItsContent() throws {
        var tar = TarBuilder()
        tar.entry("volume-header", Fake.note.bytes, type: "V")
        tar.entry("sparse", Fake.chain.bytes, type: "S")
        tar.entry("private.x963", Fake.key.bytes)
        tar.end()
        XCTAssertEqual(try read(tar), [Fake.key.data])
    }

    func testClutterIsLeftOutByName() throws {
        let clutter = [
            "._leaf.cer", "identity/._leaf.cer", ".DS_Store", "identity/.DS_Store", "__MACOSX/leaf.cer",
            "identity/__MACOSX/deeper/leaf.cer", "./__MACOSX/._x",
        ]
        let kept = [
            "x._leaf.cer", "my.DS_Store", "__MACOSX.cer", "identity/__MACOSX-not/leaf.cer", ".hidden",
            "._dir/x",
        ]
        var tar = TarBuilder()
        for name in clutter { tar.entry(name, Fake.clutter.bytes) }
        for name in kept { tar.entry(name, Fake.cert.bytes) }
        tar.end()
        // 「._dir/x」：只看最后一段名字，目录叫 ._dir 不算。
        XCTAssertEqual(try read(tar), [Data](repeating: Fake.cert.data, count: kept.count))
    }

    func testTheUstarPrefixIsPartOfTheName() throws {
        var tar = TarBuilder()
        tar.entry("leaf.cer", Fake.clutter.bytes, prefix: "identity/__MACOSX")
        tar.entry("leaf.cer", Fake.cert.bytes, prefix: "identity")
        // GNU 的写法里「前缀」那一段另有用处，不是名字的一部分。
        tar.entry("leaf.cer", Fake.key.bytes, flavour: .gnu, prefix: "__MACOSX")
        tar.end()
        XCTAssertEqual(try read(tar), [Fake.cert.data, Fake.key.data])
    }

    func testAGnuLongNameSpeaksForTheNextEntryOnly() throws {
        var tar = TarBuilder()
        tar.gnuLongName("identity/" + String(repeating: "long-", count: 40) + "/__MACOSX/leaf.cer")
        tar.entry("identity/truncated-name", Fake.clutter.bytes, flavour: .gnu)
        tar.entry("identity/leaf.cer", Fake.cert.bytes, flavour: .gnu)
        tar.gnuLongName(String(repeating: "x", count: 300) + "/private.x963")
        tar.entry("._truncated", Fake.key.bytes, flavour: .gnu)
        tar.entry("anything", [1, 2, 3], type: "K", flavour: .gnu)
        tar.entry("identity/note", Fake.note.bytes, flavour: .gnu)
        tar.end()
        XCTAssertEqual(
            try read(tar), [Fake.cert.data, Fake.key.data, Fake.note.data],
            "长名字里有 __MACOSX 的不给；头里的短名字像无关文件、长名字不像的给；K（长链接名）跳过")
    }

    func testPaxHeaders() throws {
        var tar = TarBuilder()
        tar.pax([("comment", "global"), ("path", "__MACOSX/everything")], type: "g")
        tar.pax([("mtime", "1765000000.5"), ("path", "identity/__MACOSX/._leaf.cer")])
        tar.entry("identity/leaf.cer", Fake.clutter.bytes)
        tar.pax([("path", "identity/证书链.p7b"), ("atime", "1")])
        tar.entry("._short", Fake.chain.bytes)
        tar.entry("identity/leaf.cer", Fake.cert.bytes)
        // 内容的大小由扩展头说：头里那一格写 0。
        tar.pax([("size", "\(Fake.key.bytes.count)")])
        tar.entry("identity/private.x963", [], sizeField: TarBuilder.octal(0, width: 12))
        tar.raw(Fake.key.bytes + [UInt8](repeating: 0, count: 512 - Fake.key.bytes.count))
        tar.entry("identity/note", Fake.note.bytes)
        tar.end()
        XCTAssertEqual(
            try read(tar), [Fake.chain.data, Fake.cert.data, Fake.key.data, Fake.note.data],
            "全局的那一种不管；path 替下一个条目说名字、只管下一个；size 替下一个条目说大小")
    }

    func testBrokenPaxRecords() {
        func wellFramed(_ key: String, _ value: String) -> String {
            String(decoding: TarBuilder.paxRecords([(key, value)]), as: UTF8.self)
        }
        XCTAssertEqual(wellFramed("path", "x"), "9 path=x\n", "用例自己拼的记录，长度是对的")
        for (records, what) in [
            ("0 path=x\n", "长度是 0"), ("8 path=x\n", "长度比实际短"), ("11 path=x\n", "长度比实际长"),
            ("10 path=x ", "末尾不是换行"), ("7 path\n", "没有等号"), ("path=x\n", "没有长度"),
            ("99999999999999999999999 path=x\n", "长度大得装不下"), ("3 =\n", "长度只够放数字和空格"),
            (wellFramed("size", ""), "大小是空的"), (wellFramed("size", "1x"), "大小里有别的字"),
            (wellFramed("size", "-1"), "大小是负的"),
            (wellFramed("size", "99999999999999999999999"), "大小大得装不下"),
            (wellFramed("path", "fine") + "5 x", "后一条没来全"),
        ] {
            var tar = TarBuilder()
            tar.entry("PaxHeaders/x", [UInt8](records.utf8), type: "x")
            tar.entry("leaf.cer", Fake.cert.bytes)
            tar.end()
            assertFails(tar, .damaged, "pax 记录「\(records.dropLast())」：\(what)")
        }
        // 对照：记录是好的，就读得出。
        var good = TarBuilder()
        good.entry(
            "PaxHeaders/x", [UInt8]((wellFramed("path", "fine") + wellFramed("size", "300")).utf8), type: "x")
        good.entry("leaf.cer", Fake.cert.bytes)
        good.end()
        XCTAssertEqual(try? read(good), [Fake.cert.data])
    }

    func testTheSizeField() throws {
        func tar(size: [UInt8]) -> TarBuilder {
            var tar = TarBuilder()
            tar.entry("private.x963", Fake.key.bytes, sizeField: size)
            tar.end()
            return tar
        }
        XCTAssertEqual(try read(tar(size: [UInt8]("        141 ".utf8))), [Fake.key.data], "前面空格、后面空格收尾")
        XCTAssertEqual(try read(tar(size: [UInt8]("141\0\0\0\0\0\0\0\0\0".utf8))), [Fake.key.data], "不补前面的 0")
        XCTAssertEqual(
            try read(tar(size: [0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 97])), [Fake.key.data], "GNU 的二进制写法")
        assertFails(tar(size: [0x80, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 97]), .damaged, "二进制写法，大得离谱")
        assertFails(
            tar(size: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x9F]), .damaged,
            "负数")
        assertFails(tar(size: [UInt8]("00000000x41\0".utf8)), .damaged, "数字里夹着别的字")
        assertFails(tar(size: [UInt8]("00000000149\0".utf8)), .damaged, "9 不是八进制数字")
        assertFails(tar(size: [UInt8]("77777777777\0".utf8)), .damaged, "说有 8 GB，后面没有那么多")

        // 头后面一共还有 512 个字节：说 512 读得出（连垫的 0 一起当内容），说 513 就是包坏了。
        func lastEntry(size: Int) -> TarBuilder {
            var tar = TarBuilder()
            tar.entry("private.x963", Fake.key.bytes, sizeField: TarBuilder.octal(size, width: 12))
            return tar
        }
        XCTAssertEqual(try read(lastEntry(size: 512)).first?.count, 512)
        assertFails(lastEntry(size: 513), .damaged, "说的比剩下的多一个字节")
    }

    func testTheChecksum() throws {
        var signed = TarBuilder()
        signed.entry("证书/private.x963", Fake.key.bytes, checksum: .signed)
        signed.end()
        XCTAssertEqual(try read(signed), [Fake.key.data], "名字里有高位是 1 的字节、校验和按有符号字节加的（老工具）")

        var second = TarBuilder()
        second.entry("leaf.cer", Fake.cert.bytes)
        second.entry("private.x963", Fake.key.bytes, checksum: .wrong)
        second.end()
        assertFails(second, .damaged, "第二个条目的校验和不对")

        var garbage = TarBuilder()
        garbage.entry("leaf.cer", Fake.cert.bytes)
        garbage.entry("private.x963", Fake.key.bytes, checksum: .text("zzzzzz\0 "))
        garbage.end()
        assertFails(garbage, .damaged, "校验和那一格不是数")
    }

    func testWhereItEnds() throws {
        var noMarker = TarBuilder()
        noMarker.entry("private.x963", Fake.key.bytes)
        XCTAssertEqual(try read(noMarker), [Fake.key.data], "没有结束标记、正好停在整块上")

        var oneBlock = noMarker
        oneBlock.end(blocks: 1)
        XCTAssertEqual(try read(oneBlock), [Fake.key.data], "结束标记只有一块")

        var afterEnd = noMarker
        afterEnd.end()
        afterEnd.entry("leaf.cer", Fake.cert.bytes)
        afterEnd.raw([1, 2, 3])
        XCTAssertEqual(try read(afterEnd), [Fake.key.data], "结束标记后面的不看")

        var unpadded = TarBuilder()
        unpadded.entry("private.x963", Fake.key.bytes, padded: false)
        XCTAssertEqual(try read(unpadded), [Fake.key.data], "最后一个条目的内容后面没垫满")

        var ragged = noMarker
        ragged.raw([UInt8](repeating: 0, count: 100))
        assertFails(ragged, .damaged, "末尾剩下不满一块的零头")

        var cut = TarBuilder()
        cut.entry("leaf.cer", Fake.cert.bytes)
        cut.raw(Array(threeFiles(.ustar).bytes[..<(512 + 599)]))
        assertFails(cut, .damaged, "最后一个条目的内容没来全")
    }

    func testNotATar() {
        for (bytes, what) in [
            ([UInt8](repeating: 0, count: 10240), "全是 0"), (InflateTests.content("lcg:2048"), "乱字节"),
            (Array(threeFiles(.ustar).bytes[..<511]), "不满一块"), (Fake.chain.bytes, "一个证书链文件"),
            ([], "空的"),
        ] {
            XCTAssertThrowsError(try ArchiveReader.files(in: Data(bytes)), what) {
                XCTAssertEqual($0 as? ArchiveReader.Failure, .notAnArchive, what)
            }
        }
    }

    func testLimits() throws {
        func many(_ count: Int, type: Character = "0") -> TarBuilder {
            var tar = TarBuilder()
            for index in 0..<count { tar.entry("f\(index)", type == "0" ? [UInt8(index)] : [], type: type) }
            tar.end()
            return tar
        }
        XCTAssertEqual(try read(many(64)).count, 64, "正好 64 个条目")
        assertFails(many(65), .tooManyEntries, "65 个条目")
        assertFails(many(65, type: "5"), .tooManyEntries, "不读的条目（目录）也算数")

        var extensions = TarBuilder()
        for index in 0..<64 {
            extensions.pax([("path", "renamed-\(index)")])
            extensions.entry("f\(index)", [UInt8(index)])
        }
        extensions.end()
        XCTAssertEqual(try read(extensions).count, 64, "扩展头不算条目")

        let small = ArchiveReader.Limits(archiveBytes: 8192, entries: 4, entryBytes: 300, totalBytes: 700)
        var tar = TarBuilder()
        tar.entry("leaf.cer", Fake.cert.bytes)  // 300：正好
        tar.entry("certificate.p7b", Fake.chain.bytes)  // 600：自报超过单个的上限，跳过
        tar.entry("private.x963", Fake.key.bytes)
        tar.end()
        XCTAssertEqual(try read(tar, limits: small), [Fake.cert.data, Fake.key.data], "自报太大的条目跳过，别的照给")

        var total = TarBuilder()
        for name in ["a", "b", "c"] { total.entry(name, Fake.cert.bytes) }
        total.end()
        assertFails(total, .tooLarge, "三个 300 字节，总量上限 700", limits: small)
        var fits = small
        fits.totalBytes = 900
        XCTAssertEqual(try read(total, limits: fits).count, 3, "总量正好 900")

        var tooBig = small
        tooBig.archiveBytes = total.bytes.count - 1
        assertFails(total, .tooLarge, "包本身比上限大一个字节", limits: tooBig)
    }
}
