import XCTest

@testable import ArchiveReading

/// 最外面那一层：认出是哪一种包、几种读不了各说各的词、上限、不往里解。
final class ArchiveReaderTests: XCTestCase {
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

    private func tar(_ files: [(String, [UInt8])]) -> TarBuilder {
        var tar = TarBuilder()
        for (name, content) in files { tar.entry(name, content) }
        tar.end()
        return tar
    }

    private var threeInATar: TarBuilder {
        tar([
            ("certificate.p7b", Fake.chain.bytes), ("leaf.cer", Fake.cert.bytes),
            ("private.x963", Fake.key.bytes),
        ])
    }

    private let all = [Fake.chain.data, Fake.cert.data, Fake.key.data]

    func testTheStandardLimitsAreTheOnesInTheDesign() {
        // 上限：整个包 256 KB、64 个条目、单个 64 KB、解出来一共 256 KB。
        XCTAssertEqual(
            ArchiveReader.Limits.standard,
            ArchiveReader.Limits(archiveBytes: 262_144, entries: 64, entryBytes: 65_536, totalBytes: 262_144))
    }

    func testTheThreeContainers() throws {
        let zip = ZipBuilder(entries: [
            ZipBuilder.Entry("certificate.p7b", Fake.chain.bytes, method: 8),
            ZipBuilder.Entry("leaf.cer", Fake.cert.bytes), ZipBuilder.Entry("private.x963", Fake.key.bytes),
        ])
        XCTAssertEqual(try ArchiveReader.files(in: zip.build()), all, "zip")
        XCTAssertEqual(try ArchiveReader.files(in: threeInATar.data), all, "tar")
        XCTAssertEqual(
            try ArchiveReader.files(in: Data(GzipBuilder.member(threeInATar.bytes))), all, "tar.gz")
    }

    func testItTakesASliceOfALargerBuffer() throws {
        // 传进来的 Data 可能是从更大的一块上切下来的（下标不从 0 起）。
        for archive in [threeInATar.data, Data(GzipBuilder.member(threeInATar.bytes))] {
            let padded = Data([0xBE, 0xEF, 0xBE, 0xEF, 0xBE]) + archive + Data([0xEF, 0xEF])
            XCTAssertEqual(try ArchiveReader.files(in: padded[5..<(5 + archive.count)]), all)
        }
    }

    func testThingsThatAreNotArchives() {
        let pem = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
        for (bytes, what) in [
            ([], "空的"), ([0x1F], "一个字节"), (Fake.chain.bytes, "证书链"), (Fake.cert.bytes, "证书"),
            (Fake.key.bytes, "私钥"), ([UInt8](pem.utf8), "PEM 文本"),
            ([UInt8](repeating: 0, count: 2048), "全是 0"),
            ([UInt8]("PK".utf8), "只有 PK 两个字"), ([UInt8]("ustar".utf8), "只有 ustar 五个字"),
        ] as [([UInt8], String)] {
            assertFails(Data(bytes), .notAnArchive, what)
        }
    }

    func testOtherCompressedFormatsAreNamedAsUnsupported() {
        for (magic, what) in [
            ([0x42, 0x5A, 0x68, 0x39], "bzip2"), ([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00], "xz"),
            ([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], "7z"),
            ([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01], "rar"),
            ([0x28, 0xB5, 0x2F, 0xFD], "zstd"), ([0x1F, 0x9D, 0x90], "compress"),
            ([0x4C, 0x5A, 0x49, 0x50], "lzip"),
        ] as [([UInt8], String)] {
            assertFails(Data(magic + [UInt8](repeating: 0x33, count: 40)), .unsupportedCompression, what)
            assertFails(Data(magic), .unsupportedCompression, "\(what)，只有开头")
        }
    }

    func testAGzipThatDoesNotHoldATar() {
        assertFails(Data(GzipBuilder.member(Fake.cert.bytes)), .unsupportedCompression, "gzip 里是单个文件")
        assertFails(Data(GzipBuilder.member([])), .unsupportedCompression, "gzip 里是空的")
        let zip = ZipBuilder(entries: [ZipBuilder.Entry("leaf.cer", Fake.cert.bytes)]).build()
        assertFails(Data(GzipBuilder.member([UInt8](zip))), .unsupportedCompression, "gzip 里是 zip")
        let inner = GzipBuilder.member(threeInATar.bytes)
        assertFails(Data(GzipBuilder.member(inner)), .unsupportedCompression, "gzip 里又是 gzip：不往里解")
        assertFails(Data(GzipBuilder.member(threeInATar.bytes, checksum: 5)), .damaged, "gzip 自己的校验不过")
    }

    func testArchivesInsideArchivesComeOutAsPlainFiles() throws {
        let innerZip = [UInt8](ZipBuilder(entries: [ZipBuilder.Entry("leaf.cer", Fake.cert.bytes)]).build())
        let innerTar = tar([("leaf.cer", Fake.cert.bytes)]).bytes
        let outerTar = tar([
            ("inner.zip", innerZip), ("inner.tar", innerTar), ("private.x963", Fake.key.bytes),
        ])
        XCTAssertEqual(
            try ArchiveReader.files(in: outerTar.data), [Data(innerZip), Data(innerTar), Fake.key.data],
            "tar 里套着的包原样当文件给出来")
        let outerZip = ZipBuilder(entries: [
            ZipBuilder.Entry("inner.tar", innerTar),
            ZipBuilder.Entry("inner.tgz", GzipBuilder.member(innerTar)),
        ])
        XCTAssertEqual(
            try ArchiveReader.files(in: outerZip.build()),
            [Data(innerTar), Data(GzipBuilder.member(innerTar))],
            "zip 里套着的也是")
    }

    func testTheArchiveSizeLimitComesFirst() {
        var limits = ArchiveReader.Limits.standard
        limits.archiveBytes = 100
        assertFails(
            Data([UInt8](repeating: 0x41, count: 101)), .tooLarge, "不是压缩包，可是超过了上限：先说太大", limits: limits)
        assertFails(Data([UInt8](repeating: 0x41, count: 100)), .notAnArchive, "正好到上限：接着往下认", limits: limits)
        assertFails(Data([UInt8](repeating: 0x41, count: 262_145)), .tooLarge, "默认的上限 256 KB，多一个字节")
    }

    func testAGzipBombStopsAtTheTotalLimit() {
        // 300 KB 的 0 压成几百个字节。外面那一层解到 256 KB 当场停。
        var writer = BitWriter()
        writer.bits(1, 1)
        writer.bits(1, 2)
        TestDeflate.literal(0, into: &writer)
        for _ in 0..<1200 { TestDeflate.match(length: 258, distance: 1, into: &writer) }
        TestDeflate.endOfBlock(into: &writer)
        let zeros = [UInt8](repeating: 0, count: 1 + 1200 * 258)
        let bomb = GzipBuilder.member(zeros, packed: writer.bytes)
        XCTAssertLessThan(bomb.count, 2100)
        assertFails(Data(bomb), .tooLarge, "解出来 30 万字节")

        var roomy = ArchiveReader.Limits.standard
        roomy.totalBytes = zeros.count
        assertFails(Data(bomb), .unsupportedCompression, "对照：上限放宽，解得完，里面不是 tar", limits: roomy)
    }

    func testATarInsideGzipIsHeldToTheSameLimits() throws {
        var limits = ArchiveReader.Limits(archiveBytes: 4096, entries: 2, entryBytes: 300, totalBytes: 8192)
        let packed = Data(
            GzipBuilder.member(threeInATar.bytes, packed: TestDeflate.stored(threeInATar.bytes)))
        limits.archiveBytes = packed.count
        assertFails(packed, .tooManyEntries, "里面 3 个条目，上限 2", limits: limits)
        limits.entries = 3
        XCTAssertEqual(
            try ArchiveReader.files(in: packed, limits: limits), [Fake.cert.data, Fake.key.data], "600 字节那个跳过"
        )
        limits.totalBytes = threeInATar.bytes.count - 1
        assertFails(packed, .tooLarge, "外面那一层解出来的 tar 比总量上限大一个字节", limits: limits)
    }

    func testFailuresCarryNothingButTheWord() {
        // 错误只有八个词，不带关联的内容：名字、路径、字节都带不出去。
        XCTAssertEqual(ArchiveReader.Failure.allCases.count, 8)
        for failure in ArchiveReader.Failure.allCases {
            XCTAssertEqual(Mirror(reflecting: failure).children.count, 0, "\(failure)")
            XCTAssertFalse("\(failure)".contains("("), "\(failure)")
        }
    }
}
