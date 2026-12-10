import XCTest

@testable import ArchiveReading

/// 乱输入：改坏的包、截断的包、随手编的字节。只许两种结局——说一个 `Failure`，或者给出守着上限的文件。
/// 不许崩（越界、算术溢出在 Swift 里都是当场崩）、不许卡。随机的地方都用定种子的随机源，败了照原样重放；
/// `CASTLINK_FUZZ_ITERS=数字` 把轮数调大，`CASTLINK_FUZZ_SEED=数字` 换种子。
final class ArchiveFuzzTests: XCTestCase {
    private static func rounds(_ standard: Int) -> Int {
        guard let text = ProcessInfo.processInfo.environment["CASTLINK_FUZZ_ITERS"], let count = Int(text),
            count > 0
        else { return standard }
        return count
    }

    /// 比默认的小得多的一组上限：改坏的包更容易撞到上限那几条路。
    private static let tight = ArchiveReader.Limits(
        archiveBytes: 20_000, entries: 6, entryBytes: 700, totalBytes: 2_000)

    /// 拿来改的底子：真工具打的那三十个，加上用例自己拼的几个（带 pax、长名字、数据描述、不压缩的块）。
    private static func seeds() throws -> [(name: String, bytes: [UInt8])] {
        var seeds = try RealToolArchiveTests.fixtures().map { (name: $0.name, bytes: [UInt8]($0.archive)) }

        var tar = TarBuilder()
        tar.pax([("path", "identity/certificate.p7b"), ("size", "\(Fake.chain.bytes.count)")])
        tar.entry("short", Fake.chain.bytes)
        tar.gnuLongName(String(repeating: "long/", count: 30) + "leaf.cer")
        tar.entry("cut", Fake.cert.bytes, flavour: .gnu)
        tar.entry("identity/", type: "5")
        tar.entry("identity/link", type: "2")
        tar.entry("private.x963", Fake.key.bytes, flavour: .v7)
        tar.end()
        seeds.append(("built-tar", tar.bytes))
        seeds.append(
            ("built-tgz", GzipBuilder.member(tar.bytes, flags: 0x02, extra: [1, 2], name: "n", comment: "c")))
        seeds.append(
            (
                "built-tgz-stored",
                GzipBuilder.member(tar.bytes, packed: TestDeflate.stored(tar.bytes, blockSize: 300))
            ))

        var zip = ZipBuilder(entries: [
            ZipBuilder.Entry("identity/", []),
            ZipBuilder.Entry("identity/certificate.p7b", Fake.chain.bytes, method: 8),
            ZipBuilder.Entry("identity/leaf.cer", Fake.cert.bytes),
            ZipBuilder.Entry("identity/private.x963", Fake.key.bytes),
        ])
        zip.comment = [UInt8]("comment".utf8)
        zip.entries[1].usesDataDescriptor = true
        zip.entries[2].localExtra = [9, 9, 9, 9]
        zip.entries[3].packed = TestDeflate.stored(Fake.key.bytes, blockSize: 40)
        zip.entries[3].method = 8
        seeds.append(("built-zip", [UInt8](zip.build())))
        return seeds
    }

    /// 读一份，核结局。读得出的话把读出来的交回去，给要多核一样的用例用。
    @discardableResult
    private func check(
        _ bytes: [UInt8], limits: ArchiveReader.Limits, _ what: @autoclosure () -> String,
        file: StaticString = #filePath, line: UInt = #line
    ) -> [Data]? {
        do {
            let files = try ArchiveReader.files(in: Data(bytes), limits: limits)
            XCTAssertLessThanOrEqual(files.count, limits.entries, what(), file: file, line: line)
            XCTAssertLessThanOrEqual(
                files.reduce(0) { $0 + $1.count }, limits.totalBytes, what(), file: file, line: line)
            XCTAssertFalse(files.contains { $0.count > limits.entryBytes }, what(), file: file, line: line)
            return files
        } catch {
            return nil
        }
    }

    private static func describe(_ bytes: [UInt8]) -> String {
        bytes.count <= 4096 ? Data(bytes).base64EncodedString() : "\(bytes.count) 字节，太长不打"
    }

    /// 改一下：翻一位、换一个字节、把一个 16 / 32 位的格子写成边界上的数、删一段、插一段、抄一段、截断。
    private static func mutate(_ bytes: inout [UInt8], using generator: inout SeededGenerator) {
        guard !bytes.isEmpty else {
            bytes = (0..<Int.random(in: 1...40, using: &generator)).map { _ in
                .random(in: 0...255, using: &generator)
            }
            return
        }
        let at = Int.random(in: 0..<bytes.count, using: &generator)
        switch Int.random(in: 0..<9, using: &generator) {
        case 0: bytes[at] ^= 1 << UInt8.random(in: 0..<8, using: &generator)
        case 1: bytes[at] = .random(in: 0...255, using: &generator)
        case 2:
            let value =
                [0, 1, 0x7F, 0x80, 0xFF, 0xFFFF, 0x7FFF_FFFF, 0xFFFF_FFFF, 0xFFFF_FFFE].randomElement(
                    using: &generator) ?? 0
            let width = Bool.random(using: &generator) ? 2 : 4
            for index in 0..<width where at + index < bytes.count {
                bytes[at + index] = UInt8(value >> (8 * index) & 0xFF)
            }
        case 3: bytes.removeSubrange(at..<min(bytes.count, at + Int.random(in: 1...600, using: &generator)))
        case 4:
            let more = (0..<Int.random(in: 1...16, using: &generator)).map { _ in
                UInt8.random(in: 0...255, using: &generator)
            }
            bytes.insert(contentsOf: more, at: at)
        case 5:
            let from = Int.random(in: 0..<bytes.count, using: &generator)
            let chunk = Array(
                bytes[from..<min(bytes.count, from + Int.random(in: 1...700, using: &generator))])
            bytes.insert(contentsOf: chunk, at: at)
        case 6: bytes.removeSubrange(at...)
        case 7: bytes[at] = [0x00, 0xFF, 0x30, 0x37, 0x20][Int.random(in: 0..<5, using: &generator)]
        default:
            // 换成八进制数字：tar 头里的数都是这样写的。
            for index in 0..<Int.random(in: 1...11, using: &generator) where at + index < bytes.count {
                bytes[at + index] = UInt8(ascii: "0") + .random(in: 0...7, using: &generator)
            }
        }
    }

    func testMutatedArchivesNeverCrashAndNeverBreakTheLimits() throws {
        var generator = SeededGenerator()
        let seeds = try Self.seeds()
        let rounds = Self.rounds(1500)
        var accepted = 0
        for seed in seeds {
            for round in 0..<rounds {
                var bytes = seed.bytes
                for _ in 0..<[1, 1, 1, 2, 3, 6][round % 6] { Self.mutate(&bytes, using: &generator) }
                let limits = round % 2 == 0 ? ArchiveReader.Limits.standard : Self.tight
                if check(bytes, limits: limits, "底子 \(seed.name)，第 \(round) 轮：\(Self.describe(bytes))") != nil
                {
                    accepted += 1
                }
            }
        }
        // 改坏的包多数该被拒，也总有一些照样读得出（改的是不要紧的地方）：两头都得有，不然这一条没测到东西。
        XCTAssertGreaterThan(accepted, seeds.count * rounds / 50, "读得出的太少：底子本身就读不出？")
        XCTAssertLessThan(accepted, seeds.count * rounds * 9 / 10, "几乎都读得出：没改到要紧的地方？")
    }

    func testEveryTruncationOfEveryKindOfArchive() throws {
        for seed in try Self.seeds() {
            let step = seed.bytes.count > 6000 ? 13 : 1
            for length in stride(from: 0, to: seed.bytes.count, by: step) {
                check(Array(seed.bytes[..<length]), limits: .standard, "底子 \(seed.name) 只给前 \(length) 个字节")
            }
        }
    }

    /// 小包翻遍每一位。zip 的每个条目、gzip 的整段内容都带着校验：翻了一位还读得出来的，读出来的每一份
    /// 必须还是原来的某一份——不许悄悄给出别的内容。
    func testEverySingleBitFlipOfSmallChecksummedArchives() throws {
        // 小的内容：包小，翻得遍。
        let small = [Array(Fake.chain.bytes[..<60]), Array(Fake.cert.bytes[..<40]), Fake.key.bytes]
        let zip = ZipBuilder(entries: [
            ZipBuilder.Entry("a/certificate.p7b", small[0], method: 8),
            ZipBuilder.Entry("a/leaf.cer", small[1]),
            ZipBuilder.Entry("a/private.x963", small[2]),
        ])
        var tar = TarBuilder()
        tar.entry("private.x963", Fake.key.bytes)
        tar.end(blocks: 1)
        let fixtures = try RealToolArchiveTests.fixtures()
        let packed = try XCTUnwrap(fixtures.first { $0.name == "python-tar-gz" }.map { [UInt8]($0.archive) })

        for (name, archive, contents) in [
            ("zip", [UInt8](zip.build()), small.map { Data($0) }),
            ("tgz", GzipBuilder.member(tar.bytes, packed: TestDeflate.stored(tar.bytes)), [Fake.key.data]),
            ("python-tar-gz", packed, [Fake.key.data]),
        ] {
            XCTAssertEqual(check(archive, limits: .standard, name), contents, "\(name)：没改的读得出")
            var survived = 0
            for bit in 0..<(archive.count * 8) {
                var bytes = archive
                bytes[bit / 8] ^= 1 << UInt8(bit % 8)
                guard let files = check(bytes, limits: .standard, "\(name) 翻第 \(bit) 位") else { continue }
                survived += 1
                XCTAssertFalse(
                    files.contains { !contents.contains($0) }, "\(name) 翻了第 \(bit) 位，读出来的内容和原来的不一样")
            }
            XCTAssertLessThan(survived, archive.count * 8 / 2, "\(name)：翻一位多数该被拒")
        }
    }

    func testRandomBytesBehindEachSignature() {
        var generator = SeededGenerator()
        var tarHeader = TarBuilder()
        tarHeader.entry("x", [])
        let openings: [[UInt8]] = [
            [], [0x50, 0x4B, 3, 4], [0x50, 0x4B, 5, 6], [0x50, 0x4B, 7, 8], [0x1F, 0x8B, 8],
            [0x1F, 0x8B, 8, 0x1F],
            [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3], Array(tarHeader.bytes[..<512]),
        ]
        for round in 0..<Self.rounds(12_000) {
            var bytes = openings[round % openings.count]
            let length = [0, 1, 7, 22, 46, 64, 300, 600, 2000][Int.random(in: 0..<9, using: &generator)]
            bytes += (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
            // 一半的时候在末尾补一条像样的 zip 目录结束记录，让它走得更深。
            if round % 2 == 1 {
                let offset = Int.random(in: 0...max(1, bytes.count), using: &generator)
                bytes +=
                    le32(0x0605_4B50) + le16(0) + le16(0) + le16(1) + le16(1) + le32(46) + le32(offset)
                    + le16(0)
            }
            check(
                bytes, limits: round % 3 == 0 ? Self.tight : .standard, "第 \(round) 轮：\(Self.describe(bytes))"
            )
        }
    }

    func testInflateOnRandomBitsNeverCrashesAndNeverPassesItsLimit() {
        var generator = SeededGenerator()
        var finished = 0
        for round in 0..<Self.rounds(20_000) {
            let length = Int.random(in: 0...200, using: &generator)
            var stream = (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
            // 头三位定块的类型：轮着来，三种块都走到。
            if !stream.isEmpty { stream[0] = stream[0] & 0xF8 | UInt8(round % 8) }
            var output: [UInt8] = []
            let limit = [0, 1, 100, 5000][round % 4]
            if (try? Inflate.inflate(stream, from: 0, to: stream.count, into: &output, limit: limit)) != nil {
                finished += 1
            }
            XCTAssertLessThanOrEqual(output.count, limit, "第 \(round) 轮：\(Self.describe(stream))")
        }
        XCTAssertGreaterThan(finished, 0, "乱字节里总有几条碰巧是完整的码流")
    }
}
