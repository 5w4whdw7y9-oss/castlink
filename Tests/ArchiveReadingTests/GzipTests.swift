import XCTest

@testable import ArchiveReading

/// gzip 那一层：头里各种可有可无的字段、一段接一段、头尾的校验、到上限当场停。
final class GzipTests: XCTestCase {
    private let content = InflateTests.content("text:500")

    private func unpack(_ bytes: [UInt8], limit: Int = 1 << 20) throws -> [UInt8] {
        var output: [UInt8] = []
        try Gzip.unpack(bytes, into: &output, limit: limit)
        return output
    }

    private func assertFails(
        _ bytes: [UInt8], _ expected: ArchiveReader.Failure, _ what: String, limit: Int = 1 << 20,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try unpack(bytes, limit: limit), what, file: file, line: line) { error in
            XCTAssertEqual(error as? ArchiveReader.Failure, expected, what, file: file, line: line)
        }
    }

    func testAPlainMember() throws {
        XCTAssertEqual(try unpack(GzipBuilder.member(content)), content)
        XCTAssertEqual(try unpack(GzipBuilder.member([])), [], "空内容")
    }

    func testEveryCombinationOfOptionalHeaderFields() throws {
        for mask in 0..<16 {
            let member = GzipBuilder.member(
                content, flags: mask & 1 != 0 ? 0x02 : 0, extra: mask & 2 != 0 ? [1, 2, 3, 4, 5] : nil,
                name: mask & 4 != 0 ? "identity.tar" : nil, comment: mask & 8 != 0 ? "made for a test" : nil)
            XCTAssertEqual(try unpack(member), content, "头里带着的可选字段：第 \(mask) 种搭配")
        }
        // 「是文本」那一位只是个提示。
        XCTAssertEqual(try unpack(GzipBuilder.member(content, flags: 0x01)), content)
    }

    func testMembersOneAfterAnother() throws {
        let first = GzipBuilder.member(Array(content[..<200]))
        let second = GzipBuilder.member(Array(content[200...]), name: "second")
        XCTAssertEqual(try unpack(first + second), content, "两段接起来")
        XCTAssertEqual(try unpack(first + [0, 0, 0] + second + [0, 0]), content, "段之间、末尾垫着 0")
        assertFails(first + [0x55] + second, .damaged, "两段之间夹着别的字节")
        assertFails(first + second + [0x1F], .damaged, "末尾多出半个头")
    }

    func testBrokenHeaders() {
        let good = GzipBuilder.member(content)
        var wrong = good
        wrong[1] = 0x8C
        assertFails(wrong, .damaged, "标记的第二个字节不对")
        assertFails(GzipBuilder.member(content, method: 7), .damaged, "压缩办法不是 8")
        for bit: UInt8 in [0x20, 0x40, 0x80] {
            assertFails(GzipBuilder.member(content, flags: bit), .damaged, "标志里留着没用的位是 1")
        }
        assertFails(
            GzipBuilder.member(content, flags: 0x02, headerChecksum: 0x1234), .damaged, "头的校验对不上")
        assertFails([0x1F, 0x8B, 8, 0x08, 0, 0, 0, 0, 0, 3] + [UInt8]("no-end".utf8), .damaged, "文件名没有收尾的 0")
        assertFails([0x1F, 0x8B, 8, 0x04, 0, 0, 0, 0, 0, 3, 0xFF, 0xFF, 1, 2], .damaged, "附加字段说的长度比文件还长")
        assertFails([0x1F, 0x8B, 8, 0x04, 0, 0, 0, 0, 0, 3, 0xFF], .damaged, "附加字段的长度只来了一半")
        assertFails([0x1F, 0x8B, 8, 0x02, 0, 0, 0, 0, 0, 3, 0xFF], .damaged, "头的校验只来了一半")
        assertFails([0x1F, 0x8B], .damaged, "只有标记")
    }

    func testBrokenTrailers() {
        assertFails(GzipBuilder.member(content, checksum: 1), .damaged, "内容的校验对不上")
        assertFails(GzipBuilder.member(content, size: content.count + 1), .damaged, "内容的长度对不上")
        var flipped = GzipBuilder.member(content, packed: TestDeflate.stored(content))
        flipped[40] ^= 0x01
        assertFails(flipped, .damaged, "内容里错了一位（不压缩的块，只有校验看得出来）")
    }

    func testEveryTruncationIsRejected() {
        let member = GzipBuilder.member(
            Array(content[..<60]), flags: 0x02, extra: [9, 9], name: "n", comment: "c")
        for length in 0..<member.count {
            XCTAssertThrowsError(try unpack(Array(member[..<length])), "\(member.count) 字节只给前 \(length) 个")
        }
        XCTAssertEqual(try unpack(member), Array(content[..<60]))
    }

    func testTheLimit() throws {
        let member = GzipBuilder.member(content)
        XCTAssertEqual(try unpack(member, limit: 500), content, "正好到上限")
        assertFails(member, .tooLarge, "比上限多一个字节", limit: 499)
        assertFails(member + member, .tooLarge, "上限是几段加起来算的", limit: 999)
        XCTAssertEqual(try unpack(member + member, limit: 1000).count, 1000)
    }

    func testOutputGoesAfterWhatIsAlreadyThere() throws {
        var output: [UInt8] = [7, 7]
        let next = try Gzip.member(GzipBuilder.member(content) + [0xAA], at: 0, into: &output, limit: 502)
        XCTAssertEqual(output, [7, 7] + content)
        XCTAssertEqual(next, GzipBuilder.member(content).count, "这一段到哪结束")
        XCTAssertThrowsError(
            try Gzip.member([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3], at: 4, into: &output, limit: 999))
        XCTAssertThrowsError(try Gzip.member(GzipBuilder.member(content), at: -1, into: &output, limit: 999))
    }
}
