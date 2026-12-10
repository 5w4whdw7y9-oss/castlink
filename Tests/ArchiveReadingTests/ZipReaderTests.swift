import XCTest

@testable import ArchiveReading

/// zip：照末尾的目录读；不是普通文件的、明显无关的不给；不认的几种说得出是哪一种；每个数都核；上限。
final class ZipReaderTests: XCTestCase {
    private typealias Entry = ZipBuilder.Entry

    private func read(_ zip: ZipBuilder, limits: ArchiveReader.Limits = .standard) throws -> [Data] {
        try ArchiveReader.files(in: zip.build(), limits: limits)
    }

    private func assertFails(
        _ archive: Data, _ expected: ArchiveReader.Failure, _ what: String,
        limits: ArchiveReader.Limits = .standard, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try ArchiveReader.files(in: archive, limits: limits), what, file: file, line: line
        ) {
            XCTAssertEqual($0 as? ArchiveReader.Failure, expected, what, file: file, line: line)
        }
    }

    /// 三样假文件：证书链 deflate 压过，另两样不压。
    private func threeFiles() -> ZipBuilder {
        ZipBuilder(entries: [
            Entry("identity/certificate.p7b", Fake.chain.bytes, method: 8),
            Entry("identity/leaf.cer", Fake.cert.bytes),
            Entry("identity/private.x963", Fake.key.bytes),
        ])
    }

    /// 改一个条目的一处，其余照 `threeFiles()`。
    private func changing(_ index: Int, _ change: (inout Entry) -> Void) -> Data {
        var zip = threeFiles()
        change(&zip.entries[index])
        return zip.build()
    }

    private let all = [Fake.chain.data, Fake.cert.data, Fake.key.data]

    // MARK: - 读得出的

    func testFilesComeOutInDirectoryOrder() throws {
        XCTAssertEqual(try read(threeFiles()), all)
        XCTAssertEqual(try read(ZipBuilder()), [], "空包：只有一条目录结束记录")
        for file in try read(threeFiles()) { XCTAssertEqual(file.startIndex, 0, "每一份是自己单独的一块存储") }
    }

    func testShapesRealToolsProduce() throws {
        var zip = threeFiles()
        zip.comment = [UInt8]("a comment after the directory".utf8)
        for index in zip.entries.indices {
            zip.entries[index].usesDataDescriptor = true  // 流式写的：条目头里大小是 0，真的数在内容后面和目录里
            zip.entries[index].localExtra = [UInt8](repeating: 0x55, count: 28)  // 条目头和目录里的附加字段不一样长
            zip.entries[index].directoryExtra = [UInt8](repeating: 0x66, count: 9)
            zip.entries[index].comment = [UInt8]("per-entry comment".utf8)
            zip.entries[index].madeBy = index == 0 ? 0x0014 : 0x031E  // 头一个是 Windows 上打的
            if index == 0 { zip.entries[index].attributes = 0x20 }
        }
        XCTAssertEqual(try read(zip), all)

        var stored = ZipBuilder(entries: [Entry("a", Fake.chain.bytes, method: 8)])
        stored.entries[0].packed = TestDeflate.stored(Fake.chain.bytes, blockSize: 100)
        XCTAssertEqual(try read(stored), [Fake.chain.data], "deflate 里面是一串不压缩的块")

        XCTAssertEqual(try read(ZipBuilder(entries: [Entry("empty", [])])), [Data()], "空文件")
        XCTAssertEqual(try read(ZipBuilder(entries: [Entry("empty", [], method: 8)])), [Data()], "压过的空文件")
    }

    func testBytesInFrontOfTheArchive() throws {
        // 前面垫着别的东西、偏移照着改过的（自解压包是这样的）：开头不是 zip 的标记，靠末尾的目录认。
        var zip = threeFiles()
        zip.prefix = [UInt8]("#!/bin/sh\nexit 0\n".utf8)
        XCTAssertEqual(try read(zip), all)

        // 垫了东西、偏移没改：目录不在它说的地方。
        let shifted = Data([UInt8](repeating: 0x20, count: 10)) + threeFiles().build()
        assertFails(shifted, .damaged, "前面垫了 10 个字节，偏移没跟着改")
    }

    func testThingsThatAreNotOrdinaryFilesAreLeftOut() throws {
        func unix(_ name: String, type: Int) -> Entry {
            var entry = Entry(name, Fake.clutter.bytes)
            entry.attributes = (type | 0o644) << 16
            return entry
        }
        var dosDirectory = Entry("windows-folder", [])
        dosDirectory.madeBy = 0x0014
        dosDirectory.attributes = 0x10
        var darwin = unix("made-on-darwin-link", type: 0o120000)
        darwin.madeBy = 19 << 8
        var notUnix = Entry("identity/private.x963", Fake.key.bytes)
        notUnix.madeBy = 0x0014
        notUnix.attributes = 0o120000 << 16  // 不是 Unix 上打的：高 16 位不是文件类型，不看
        let zip = ZipBuilder(entries: [
            Entry("identity/", []), dosDirectory, unix("link", type: 0o120000), darwin,
            unix("pipe", type: 0o010000),
            unix("char", type: 0o020000), unix("block", type: 0o060000), unix("socket", type: 0o140000),
            unix("directory-without-slash", type: 0o040000), Entry("identity/leaf.cer", Fake.cert.bytes),
            notUnix,
        ])
        XCTAssertEqual(try read(zip), [Fake.cert.data, Fake.key.data])
    }

    func testClutterIsLeftOutByName() throws {
        let clutter = [
            "__MACOSX/identity/._leaf.cer", "identity/._leaf.cer", "identity/.DS_Store", ".DS_Store", "._x",
        ]
        let kept = ["identity/x._leaf.cer", "DS_Store", "__MACOSX-not/leaf.cer", "._dir/leaf.cer", ""]
        let zip = ZipBuilder(
            entries: clutter.map { Entry($0, Fake.clutter.bytes) } + kept.map { Entry($0, Fake.cert.bytes) })
        XCTAssertEqual(try read(zip), [Data](repeating: Fake.cert.data, count: kept.count))
    }

    func testEntriesThatAreLeftOutAreNotLookedAtAnyFurther() throws {
        // 不读的条目用的什么压缩办法、带不带口令、内容对不对，都不看：不因为它们拒掉整个包。
        var encryptedClutter = Entry("__MACOSX/._leaf.cer", Fake.clutter.bytes)
        encryptedClutter.flags = 1
        var oddDirectory = Entry("identity/", [])
        oddDirectory.method = 12
        var hugeAndOdd = Entry("movie.mov", Fake.note.bytes)
        hugeAndOdd.size = 70_000
        hugeAndOdd.method = 14
        hugeAndOdd.flags = 1
        var brokenClutter = Entry(".DS_Store", Fake.clutter.bytes)
        brokenClutter.checksum = 0
        brokenClutter.headerOffset = 0x7FFF_FFFF
        let zip = ZipBuilder(entries: [
            encryptedClutter, oddDirectory, hugeAndOdd, brokenClutter, Entry("private.x963", Fake.key.bytes),
        ])
        XCTAssertEqual(try read(zip), [Fake.key.data])
    }

    // MARK: - 不认的几种，各说各的

    func testEncrypted() {
        assertFails(changing(1) { $0.flags = 0x01 }, .encrypted, "带口令")
        assertFails(changing(1) { $0.flags = 0x40 }, .encrypted, "另一种加密（标志第 6 位）")
        assertFails(
            changing(1) {
                $0.flags = 0x01
                $0.method = 99
            }, .encrypted, "AES（办法 99，带口令那一位也是 1）")
    }

    func testOtherCompressionMethods() {
        for method in [1, 6, 9, 12, 14, 93, 95, 98, 99] {
            assertFails(changing(1) { $0.method = method }, .unsupportedCompression, "压缩办法 \(method)")
        }
    }

    func testZip64() {
        var zip = threeFiles()
        zip.totalEntries = 0xFFFF
        zip.entriesOnThisDisk = 0xFFFF
        assertFails(zip.build(), .zip64, "条目数那一格写满")
        zip = threeFiles()
        zip.directoryOffset = 0xFFFF_FFFF
        assertFails(zip.build(), .zip64, "目录偏移那一格写满")
        zip = threeFiles()
        zip.directorySize = 0xFFFF_FFFF
        assertFails(zip.build(), .zip64, "目录大小那一格写满")
        zip = threeFiles()
        zip.disk = 0xFFFF
        assertFails(zip.build(), .zip64, "卷号那一格写满")
        zip = threeFiles()
        zip.beforeEndRecord = le32(0x0706_4B50) + [UInt8](repeating: 0, count: 16)
        assertFails(zip.build(), .zip64, "目录结束记录前面有 ZIP64 的定位记录")
        assertFails(changing(1) { $0.size = 0xFFFF_FFFF }, .zip64, "条目的大小那一格写满")
        assertFails(changing(1) { $0.packedSize = 0xFFFF_FFFF }, .zip64, "条目压缩后的大小那一格写满")
        assertFails(changing(1) { $0.headerOffset = 0xFFFF_FFFF }, .zip64, "条目的偏移那一格写满")
        assertFails(changing(1) { $0.startDisk = 0xFFFF }, .zip64, "条目的卷号那一格写满")
        // 不读的条目写满了也说：这种包整个都是 ZIP64 写法的。
        assertFails(
            changing(1) {
                $0.name = "._x"
                $0.size = 0xFFFF_FFFF
            }, .zip64, "不读的条目也是 ZIP64 写法")
    }

    func testMultiDisk() {
        var zip = threeFiles()
        zip.disk = 1
        assertFails(zip.build(), .multiDisk, "这是第 2 卷")
        zip = threeFiles()
        zip.directoryDisk = 2
        assertFails(zip.build(), .multiDisk, "目录在别的卷上")
        zip = threeFiles()
        zip.entriesOnThisDisk = 2
        assertFails(zip.build(), .multiDisk, "这一卷上的条目数比总数少")
        assertFails(changing(2) { $0.startDisk = 1 }, .multiDisk, "有条目在别的卷上")
        assertFails(Data(le32(0x0807_4B50)) + threeFiles().build(), .multiDisk, "开头是分卷的标记")
    }

    // MARK: - 坏的

    func testEveryTruncationIsRejected() throws {
        let archive = [UInt8](threeFiles().build())
        for length in 0..<archive.count {
            XCTAssertThrowsError(
                try ArchiveReader.files(in: Data(archive[..<length])), "\(archive.count) 字节只给前 \(length) 个"
            ) { error in
                let expected: ArchiveReader.Failure = length < 4 ? .notAnArchive : .damaged
                XCTAssertEqual(error as? ArchiveReader.Failure, expected, "只给前 \(length) 个字节")
            }
        }
        assertFails(Data(archive + [0]), .damaged, "末尾多一个字节：目录结束记录的注释长度对不上")
    }

    func testTheDirectoryIsNotWhereTheEndRecordSays() {
        var zip = threeFiles()
        let size = zip.build().count
        zip.directoryOffset = size
        assertFails(zip.build(), .damaged, "目录偏移在文件外面")
        zip = threeFiles()
        zip.directorySize = size
        assertFails(zip.build(), .damaged, "目录大小比文件还大")
        zip = threeFiles()
        zip.directoryOffset = 0
        assertFails(zip.build(), .damaged, "目录偏移指着头一个条目（那里不是目录）")
        zip = threeFiles()
        zip.directorySize = 50
        assertFails(zip.build(), .damaged, "目录大小只够放一条")
        zip = threeFiles()
        zip.totalEntries = 4
        zip.entriesOnThisDisk = 4
        assertFails(zip.build(), .damaged, "说有 4 个条目，目录里只有 3 条")
    }

    func testEntryFieldsThatDoNotAddUp() {
        let size = threeFiles().build().count
        assertFails(changing(1) { $0.headerOffset = size }, .damaged, "条目的偏移在文件外面")
        assertFails(changing(2) { $0.headerOffset = 7 }, .damaged, "条目的偏移指着的不是条目头")
        assertFails(changing(1) { $0.packedSize = size }, .damaged, "条目的内容伸进了目录")
        assertFails(changing(1) { $0.size = 299 }, .damaged, "不压缩的条目，两个大小不一样")
        assertFails(changing(1) { $0.checksum = 0x1234_5678 }, .damaged, "不压缩的条目，校验对不上")
        assertFails(changing(0) { $0.checksum = 0x1234_5678 }, .damaged, "压过的条目，校验对不上")
        assertFails(changing(0) { $0.size = 599 }, .damaged, "压过的条目，解出来比自报的多一个字节")
        assertFails(changing(0) { $0.size = 601 }, .damaged, "压过的条目，解出来比自报的少一个字节")
        assertFails(
            changing(0) { $0.packedSize = ($0.packed ?? TestDeflate.fixedLiterals($0.content)).count - 1 },
            .damaged, "压过的条目，码流少一个字节")
        assertFails(changing(0) { $0.packed = [0x07, 0x00] }, .damaged, "压过的条目，码流是坏的")

        // 最后一个条目说自己比实际长 10 个字节：多出来的 10 个字节是目录的开头，都还在文件里面，校验也照着这
        // 107 个字节算好了——只有「内容得落在目录前面」这一条拦得住。
        let spill: [UInt8] = [0x50, 0x4B, 0x01, 0x02, 0x1E, 0x03, 0x14, 0x00, 0x00, 0x00]
        let intoTheDirectory = changing(2) {
            $0.size = 107
            $0.packedSize = 107
            $0.checksum = Int(referenceCRC32(Fake.key.bytes + spill))
        }
        XCTAssertNotNil(intoTheDirectory.range(of: Data(Fake.key.bytes + spill)), "前提：私钥后面紧跟着的就是目录的开头")
        assertFails(intoTheDirectory, .damaged, "最后一个条目的内容伸进目录 10 个字节（校验是照着算好的）")

        // 条目头得整个落在目录前面。
        var bytes = [UInt8](threeFiles().build())
        let directoryOffset = Int(bytes[bytes.count - 6]) | Int(bytes[bytes.count - 5]) << 8
        assertFails(changing(1) { $0.headerOffset = directoryOffset - 10 }, .damaged, "条目头的后一半伸进了目录")
        assertFails(changing(1) { $0.headerOffset = directoryOffset }, .damaged, "条目的偏移指着目录")
        // 条目头里名字的长度写满：内容的起点算出来在目录后面。
        bytes[26] = 0xFF
        bytes[27] = 0xFF
        assertFails(Data(bytes), .damaged, "照条目头里的长度算，内容的起点越过了目录")
    }

    func testTheLocalHeaderIsTrustedOnlyForWhereTheContentStarts() throws {
        // 条目自己的头里那一份大小、校验全写错：不信它，照目录里的读。
        var bytes = [UInt8](threeFiles().build())
        let second = try XCTUnwrap(
            bytes.indices.dropFirst(4).first { bytes[$0...].starts(with: [0x50, 0x4B, 3, 4]) })
        for offset in (second + 14)..<(second + 26) { bytes[offset] = 0xEE }
        XCTAssertEqual(try ArchiveReader.files(in: Data(bytes)), all)
    }

    // MARK: - 上限和炸弹

    func testLimits() throws {
        func many(_ count: Int) -> ZipBuilder {
            ZipBuilder(entries: (0..<count).map { Entry($0 % 2 == 0 ? "f\($0)" : "d\($0)/", [UInt8($0)]) })
        }
        XCTAssertEqual(try read(many(64)).count, 32, "正好 64 个条目（一半是目录）")
        assertFails(many(65).build(), .tooManyEntries, "65 个条目，目录也算数")
        var claims = threeFiles()
        claims.totalEntries = 65
        claims.entriesOnThisDisk = 65
        assertFails(claims.build(), .tooManyEntries, "光是说有 65 个：不去读目录就拒")

        let small = ArchiveReader.Limits(archiveBytes: 4096, entries: 4, entryBytes: 300, totalBytes: 700)
        XCTAssertEqual(
            try read(threeFiles(), limits: small), [Fake.cert.data, Fake.key.data], "自报 600 的那个跳过")
        let three = ZipBuilder(entries: ["a", "b", "c"].map { Entry($0, Fake.cert.bytes, method: 8) })
        assertFails(three.build(), .tooLarge, "三个 300 字节，总量上限 700", limits: small)
        var fits = small
        fits.totalBytes = 900
        XCTAssertEqual(try read(three, limits: fits).count, 3, "总量正好 900")
        var tooBig = small
        tooBig.archiveBytes = three.build().count - 1
        assertFails(three.build(), .tooLarge, "包本身比上限大一个字节", limits: tooBig)
    }

    func testAnEntryThatUnpacksToMoreThanItClaims() {
        // 自报 100 字节、码流其实能解出几兆：解到自报的大小就停，不是解完了再量。
        var writer = BitWriter()
        writer.bits(1, 1)
        writer.bits(1, 2)
        TestDeflate.literal(0, into: &writer)
        for _ in 0..<20_000 { TestDeflate.match(length: 258, distance: 1, into: &writer) }
        TestDeflate.endOfBlock(into: &writer)
        var bomb = Entry("certificate.p7b", [UInt8](repeating: 0, count: 100), method: 8)
        bomb.packed = writer.bytes
        let started = Date()
        assertFails(ZipBuilder(entries: [bomb]).build(), .damaged, "自报 100，其实 5 兆")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testManyEntriesSharingOneBlobHitTheTotalLimit() {
        // 目录里 64 个条目都指着同一块 5 KB 的内容：每个都不超，加起来 320 KB，超过总量。
        let content = InflateTests.content("lcg:5000")
        let single = [UInt8](ZipBuilder(entries: [Entry("certificate.p7b", content)]).build())
        var zip = ZipBuilder()
        zip.prefix = Array(single[..<(30 + "certificate.p7b".utf8.count + content.count)])  // 一个条目头加它的内容
        zip.entries = (0..<64).map { _ in
            var entry = Entry("certificate.p7b", content)
            entry.packed = []  // 不各带一份内容
            entry.packedSize = content.count
            entry.headerOffset = 0  // 都指着最前面那一块
            return entry
        }
        let archive = zip.build()
        XCTAssertLessThan(archive.count, 13_000, "整个包才十来 KB")
        assertFails(archive, .tooLarge, "64 × 5000 字节")
        var roomy = ArchiveReader.Limits.standard
        roomy.totalBytes = 64 * 5000
        XCTAssertEqual(try? ArchiveReader.files(in: archive, limits: roomy).count, 64, "对照：总量放宽就读得出")
    }
}
