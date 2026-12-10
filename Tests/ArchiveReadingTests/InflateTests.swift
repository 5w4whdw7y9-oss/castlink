import XCTest

@testable import ArchiveReading

/// 自己写的 deflate 解压：好的码流解出来一字不差；坏的码流只会得到「坏了」，不越界、不卡住；
/// 输出达到上限即终止；合法与非法码流的接收与拒绝口径与 zlib 保持一致。
final class InflateTests: XCTestCase {
    private func inflate(
        _ stream: [UInt8], limit: Int = 1 << 20
    ) throws -> (output: [UInt8], next: Int) {
        var output: [UInt8] = []
        let next = try Inflate.inflate(stream, from: 0, to: stream.count, into: &output, limit: limit)
        return (output, next)
    }

    private func assertDamaged(
        _ stream: [UInt8], _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try inflate(stream), what, file: file, line: line) { error in
            XCTAssertEqual(error as? Inflate.Failure, .damaged, what, file: file, line: line)
        }
    }

    /// 和 `archive_fixtures.py` 里同样的式子。
    static func content(_ spec: String) -> [UInt8] {
        let parts = spec.split(separator: ":")
        let count = Int(parts[1]) ?? 0
        let phrase = [UInt8]("CastLink test fixture, not a certificate. ".utf8)
        // 这几个式子都写成一步一步的循环、每一步标明类型：写成一行的话，Mac 上的编译器可能
        // 报类型推断超时。
        func text(_ count: Int) -> [UInt8] {
            var bytes: [UInt8] = []
            for index in 0..<count {
                let letter: UInt8 = phrase[index % phrase.count]
                let twist = UInt8((index / 97) & 3)
                bytes.append(letter ^ twist)
            }
            return bytes
        }
        func squares(_ count: Int) -> [UInt8] {
            var bytes: [UInt8] = []
            for index in 0..<count {
                let value: Int = index * index + 5 * index + 1
                bytes.append(UInt8(value & 0xFF))
            }
            return bytes
        }
        func lcg(_ count: Int) -> [UInt8] {
            var state = UInt64(count)
            var bytes: [UInt8] = []
            for _ in 0..<count {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes.append(UInt8(state >> 56))
            }
            return bytes
        }
        switch parts[0] {
        case "zeros": return [UInt8](repeating: 0, count: count)
        case "text": return text(count)
        case "squares": return squares(count)
        case "lcg": return lcg(count)
        default:
            var out: [UInt8] = []
            var chunk = 0
            while out.count < count {
                out += chunk % 3 == 0 ? lcg(64) : Array(text(64 + chunk)[chunk...])
                chunk += 1
            }
            return Array(out[..<count])
        }
    }

    // MARK: - 好的码流

    func testStreamsCompressedByZlibComeOutByteForByte() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "deflate", withExtension: "txt"))
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter {
            !$0.hasPrefix("#")
        }
        XCTAssertGreaterThanOrEqual(lines.count, 20, "对照的码流少了：文件没读全？")
        for line in lines {
            let fields = line.split(separator: "\t").map(String.init)
            let stream = [UInt8](try XCTUnwrap(Data(base64Encoded: fields[2]), fields[0]))
            let what = "\(fields[0])（\(fields[1])）"
            let result = try inflate(stream)
            XCTAssertEqual(result.output, Self.content(fields[0]), what)
            XCTAssertEqual(result.next, stream.count, "\(what)：码流到哪结束")
        }
    }

    func testStoredBlocks() throws {
        XCTAssertEqual(try inflate(TestDeflate.stored([])).output, [], "空的一块")
        let content = Self.content("lcg:1000")
        XCTAssertEqual(try inflate(TestDeflate.stored(content)).output, content, "一块")
        XCTAssertEqual(try inflate(TestDeflate.stored(content, blockSize: 7)).output, content, "好多小块")
        let big = Self.content("lcg:70000")
        XCTAssertEqual(try inflate(TestDeflate.stored(big)).output, big, "超过一块装得下的 65535")
    }

    func testEveryByteValueAsAFixedCodeLiteral() throws {
        let content = (0...255).map { UInt8($0) }
        XCTAssertEqual(try inflate(TestDeflate.fixedLiterals(content)).output, content)
    }

    func testACopyMayOverlapWhatItIsWriting() throws {
        var writer = BitWriter()
        writer.bits(1, 1)
        writer.bits(1, 2)
        for byte in "abc".utf8 { TestDeflate.literal(Int(byte), into: &writer) }
        TestDeflate.match(length: 10, distance: 3, into: &writer)
        TestDeflate.literal(Int(UInt8(ascii: "z")), into: &writer)
        TestDeflate.match(length: 258, distance: 1, into: &writer)
        TestDeflate.endOfBlock(into: &writer)
        let expected = [UInt8]("abcabcabcabcaz".utf8) + [UInt8](repeating: UInt8(ascii: "z"), count: 258)
        XCTAssertEqual(try inflate(writer.bytes).output, expected)
    }

    /// 每一种长度码、每一种距离码，各取它管的头一个数和最后一个数：解出来的就是往回那么远、那么长的一段。
    func testEveryLengthAndDistanceCode() throws {
        let window = Self.content("lcg:32768")
        var lengths: [Int] = []
        for index in TestDeflate.lengthBase.indices {
            lengths.append(TestDeflate.lengthBase[index])
            lengths.append(TestDeflate.lengthBase[index] + (1 << TestDeflate.lengthExtra[index]) - 1)
        }
        // 第 284 号码带 5 位附加位，最大到 258；可 258 另有它自己的码（285 号），两种写法都要认。
        XCTAssertEqual(lengths.max(), 258)
        var distances: [Int] = []
        for index in TestDeflate.distanceBase.indices {
            distances.append(TestDeflate.distanceBase[index])
            distances.append(TestDeflate.distanceBase[index] + (1 << TestDeflate.distanceExtra[index]) - 1)
        }
        XCTAssertEqual(distances.max(), 32768)

        for round in 0..<max(lengths.count, distances.count) {
            let length = lengths[round % lengths.count]
            let distance = distances[round % distances.count]
            var writer = BitWriter()
            writer.bits(0, 1)
            writer.bits(0, 2)
            writer.raw([0x00, 0x80, 0xFF, 0x7F] + window)  // 不压缩的一块，32768 个字节
            writer.bits(1, 1)
            writer.bits(1, 2)
            TestDeflate.match(length: length, distance: distance, into: &writer)
            TestDeflate.endOfBlock(into: &writer)

            var expected = window
            for _ in 0..<length { expected.append(expected[expected.count - distance]) }
            XCTAssertEqual(try inflate(writer.bytes).output, expected, "长度 \(length)、距离 \(distance)")
        }
    }

    func testLength258WrittenTheLongWay() throws {
        // 284 号码 + 附加位 31 也是 258。zlib 收，这里也收。
        var writer = BitWriter()
        writer.bits(1, 1)
        writer.bits(1, 2)
        TestDeflate.literal(7, into: &writer)
        TestDeflate.literal(284, into: &writer)
        writer.bits(31, 5)
        writer.code(0, 5)
        TestDeflate.endOfBlock(into: &writer)
        XCTAssertEqual(try inflate(writer.bytes).output, [UInt8](repeating: 7, count: 259))
    }

    // MARK: - 到哪结束、从哪开始、接在什么后面

    func testItSaysWhereTheStreamEnded() throws {
        let content = Self.content("text:100")
        for stream in [TestDeflate.stored(content), TestDeflate.fixedLiterals(content)] {
            let padded = [0xAA, 0xBB, 0xCC] + stream + [0xDE, 0xAD, 0xBE, 0xEF]
            var output: [UInt8] = []
            let next = try Inflate.inflate(padded, from: 3, to: padded.count, into: &output, limit: 1000)
            XCTAssertEqual(output, content)
            XCTAssertEqual(next, 3 + stream.count, "码流后面跟着别的字节：结束的位置是码流的最后一个字节之后")
        }
    }

    func testItNeverReadsPastTheEndItWasGiven() {
        let stream = TestDeflate.fixedLiterals(Self.content("text:100"))
        let padded = stream + stream
        var output: [UInt8] = []
        XCTAssertThrowsError(
            try Inflate.inflate(padded, from: 0, to: stream.count - 1, into: &output, limit: 1000),
            "给的范围比码流短一个字节：后面明明还有字节，也不许去读")
        for (start, end) in [(-1, 4), (4, 3), (0, padded.count + 1)] {
            XCTAssertThrowsError(
                try Inflate.inflate(padded, from: start, to: end, into: &output, limit: 1000),
                "范围 \(start)..<\(end) 不在这段字节里")
        }
    }

    func testOutputIsAppendedAndTheLimitCountsWhatWasAlreadyThere() throws {
        let content = Self.content("text:50")
        var output: [UInt8] = [1, 2, 3]
        try Inflate.inflate(TestDeflate.stored(content), from: 0, to: 55, into: &output, limit: 53)
        XCTAssertEqual(output, [1, 2, 3] + content)

        output = [1, 2, 3]
        XCTAssertThrowsError(
            try Inflate.inflate(TestDeflate.stored(content), from: 0, to: 55, into: &output, limit: 52)
        ) { XCTAssertEqual($0 as? Inflate.Failure, .overLimit) }
    }

    func testACopyCannotReachBackBeforeItsOwnStream() {
        var writer = BitWriter()
        writer.bits(1, 1)
        writer.bits(1, 2)
        TestDeflate.literal(9, into: &writer)
        TestDeflate.match(length: 3, distance: 2, into: &writer)
        TestDeflate.endOfBlock(into: &writer)
        var output: [UInt8] = [1, 2, 3, 4, 5]
        XCTAssertThrowsError(
            try Inflate.inflate(writer.bytes, from: 0, to: writer.bytes.count, into: &output, limit: 100),
            "往回 2 个字节，可这条码流自己才解出 1 个：前面是别人的内容，不许抄"
        ) { XCTAssertEqual($0 as? Inflate.Failure, .damaged) }
    }

    // MARK: - 上限

    func testItStopsAtTheLimit() throws {
        let content = Self.content("text:300")
        var copying = BitWriter()
        copying.bits(1, 1)
        copying.bits(1, 2)
        TestDeflate.literal(1, into: &copying)
        TestDeflate.match(length: 258, distance: 1, into: &copying)
        TestDeflate.match(length: 41, distance: 1, into: &copying)
        TestDeflate.endOfBlock(into: &copying)

        for (name, stream) in [
            ("不压缩的块", TestDeflate.stored(content)), ("字面", TestDeflate.fixedLiterals(content)),
            ("往回抄", copying.bytes),
        ] {
            XCTAssertEqual(try inflate(stream, limit: 300).output.count, 300, "\(name)：正好到上限，收")
            var output: [UInt8] = []
            XCTAssertThrowsError(
                try Inflate.inflate(stream, from: 0, to: stream.count, into: &output, limit: 299),
                "\(name)：比上限多一个字节"
            ) { XCTAssertEqual($0 as? Inflate.Failure, .overLimit, name) }
            XCTAssertLessThanOrEqual(output.count, 299, "\(name)：停下时手里的也没超过上限")
        }
    }

    /// 压缩炸弹：一个字面，后面四万次「往回 1 个字节抄 258 个」——十几 KB 的码流要解出十兆。到上限当场停。
    func testABombStopsAtTheLimitInsteadOfBeingUnpacked() {
        var writer = BitWriter()
        writer.bits(1, 1)
        writer.bits(1, 2)
        TestDeflate.literal(0, into: &writer)
        for _ in 0..<40_000 { TestDeflate.match(length: 258, distance: 1, into: &writer) }
        TestDeflate.endOfBlock(into: &writer)
        XCTAssertLessThan(writer.bytes.count, 70_000)

        var output: [UInt8] = []
        let started = Date()
        XCTAssertThrowsError(
            try Inflate.inflate(writer.bytes, from: 0, to: writer.bytes.count, into: &output, limit: 65_536)
        ) { XCTAssertEqual($0 as? Inflate.Failure, .overLimit) }
        XCTAssertLessThanOrEqual(output.count, 65_536)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "到线就停，不是解完了再量")
    }

    // MARK: - 坏的码流

    func testBrokenBlockHeaders() {
        assertDamaged([], "空的")
        assertDamaged([0x07], "块类型 3（没有这种）")
        assertDamaged([0x01, 0x05, 0x00, 0xFA, 0xFE, 1, 2, 3, 4, 5], "不压缩的块：长度和它的反码对不上")
        assertDamaged([0x01, 0x05, 0x00, 0xFA, 0xFF, 1, 2, 3, 4], "不压缩的块：说有 5 个字节，只来了 4 个")
        assertDamaged([0x01, 0x05, 0x00, 0xFA], "不压缩的块：头没来全")
        assertDamaged(Array(TestDeflate.stored([1, 2, 3], blockSize: 2).dropLast(6)), "后一块整个没来")
    }

    func testEveryTruncationOfAGoodStreamIsRejected() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "deflate", withExtension: "txt"))
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter {
            !$0.hasPrefix("#")
        }
        var streams = lines.compactMap { Data(base64Encoded: String($0.split(separator: "\t")[2])) }.map {
            [UInt8]($0)
        }
        streams = streams.filter { $0.count < 700 }
        streams.append(TestDeflate.stored(Self.content("text:40"), blockSize: 9))
        streams.append(TestDeflate.fixedLiterals(Self.content("lcg:40")))
        XCTAssertGreaterThanOrEqual(streams.count, 15)
        for stream in streams {
            for length in 0..<stream.count {
                var output: [UInt8] = []
                XCTAssertThrowsError(
                    try Inflate.inflate(stream, from: 0, to: length, into: &output, limit: 1 << 20),
                    "\(stream.count) 字节的码流只给前 \(length) 个"
                ) { XCTAssertEqual($0 as? Inflate.Failure, .damaged) }
            }
        }
    }

    func testSymbolsTheFixedCodeHasRoomForButMayNotUse() {
        for symbol in [286, 287] {
            var writer = BitWriter()
            writer.bits(1, 1)
            writer.bits(1, 2)
            TestDeflate.literal(0, into: &writer)
            TestDeflate.literal(symbol, into: &writer)
            writer.bits(0, 16)
            assertDamaged(writer.bytes, "长度符号 \(symbol)")
        }
        for code in [30, 31] {
            var writer = BitWriter()
            writer.bits(1, 1)
            writer.bits(1, 2)
            TestDeflate.literal(0, into: &writer)
            TestDeflate.literal(257, into: &writer)
            writer.code(code, 5)
            writer.bits(0, 16)
            assertDamaged(writer.bytes, "距离码 \(code)")
        }
    }

    func testACopyFromBeforeTheStart() {
        for produced in [0, 1, 5] {
            var writer = BitWriter()
            writer.bits(1, 1)
            writer.bits(1, 2)
            for _ in 0..<produced { TestDeflate.literal(1, into: &writer) }
            TestDeflate.match(length: 3, distance: produced + 1, into: &writer)
            TestDeflate.endOfBlock(into: &writer)
            assertDamaged(writer.bytes, "才解出 \(produced) 个字节，就要往回 \(produced + 1) 个")
        }
    }

    // MARK: - 块自带码表的那一种

    /// 拼一个自带码表的块的头。码长一个个照直写（不用「重复」那三个符号），除非另给 `lengthSymbols`。
    private struct TableHeader {
        var literalLengths: [Int]
        var distanceLengths: [Int]
        /// 「码长的码表」里 19 个符号各自的码长。默认这一组正好分完：0…12 号 4 位，13…18 号 5 位。
        var lengthCodeLengths: [Int] = (0..<19).map { $0 <= 12 ? 4 : 5 }
        /// 要写的码长符号（符号、附加位的值、附加位的位数）。不给就把两张表的码长一个个照直写。
        var lengthSymbols: [(symbol: Int, extra: Int, extraBits: Int)]?
        var literalCountField: Int?
        var distanceCountField: Int?

        func write(into writer: inout BitWriter, isLast: Bool = true) {
            writer.bits(isLast ? 1 : 0, 1)
            writer.bits(2, 2)
            writer.bits(literalCountField ?? literalLengths.count - 257, 5)
            writer.bits(distanceCountField ?? distanceLengths.count - 1, 5)
            let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
            let used = (order.lastIndex(where: { lengthCodeLengths[$0] != 0 }) ?? 3) + 1
            writer.bits(max(used, 4) - 4, 4)
            for index in 0..<max(used, 4) { writer.bits(lengthCodeLengths[order[index]], 3) }
            let codes = canonicalCodes(lengthCodeLengths)
            let symbols = lengthSymbols ?? (literalLengths + distanceLengths).map { ($0, 0, 0) }
            for (symbol, extra, extraBits) in symbols {
                writer.code(codes[symbol], lengthCodeLengths[symbol])
                writer.bits(extra, extraBits)
            }
        }
    }

    /// 照规矩给每个符号派码：码长短的在前，同样码长的按符号的号（RFC 1951 3.2.2）。
    private static func canonicalCodes(_ lengths: [Int]) -> [Int] {
        var codes = [Int](repeating: 0, count: lengths.count)
        var code = 0
        for length in 1...15 {
            for symbol in lengths.indices where lengths[symbol] == length {
                codes[symbol] = code
                code += 1
            }
            code <<= 1
        }
        return codes
    }

    /// 字面 `a`、`b` 和块结束各有码；距离码照给的。
    private func smallTable(distances: [Int] = [1, 1]) -> TableHeader {
        var literals = [Int](repeating: 0, count: 258)
        literals[Int(UInt8(ascii: "a"))] = 2
        literals[Int(UInt8(ascii: "b"))] = 2
        literals[256] = 2
        literals[257] = 2  // 长度 3
        return TableHeader(literalLengths: literals, distanceLengths: distances)
    }

    func testABlockWithItsOwnTables() throws {
        let table = smallTable()
        let codes = Self.canonicalCodes(table.literalLengths)
        var writer = BitWriter()
        table.write(into: &writer)
        for symbol in [97, 98, 97] { writer.code(codes[symbol], 2) }
        writer.code(codes[257], 2)  // 往回抄 3 个
        writer.code(1, 1)  // 距离码 1：往回 2 个
        writer.code(codes[256], 2)
        XCTAssertEqual(try inflate(writer.bytes).output, [UInt8]("ababab".utf8))
    }

    func testTheRepeatSymbolsInATableHeader() throws {
        // a…d 四个字面都是 3 位，块结束和长度 3 是 2 位；两张表一共 260 个码长，用三种「重复」的符号写：
        // 16 号把前一个码长再抄 3…6 遍，17 号写 3…10 个 0，18 号写 11…138 个 0。
        var literals = [Int](repeating: 0, count: 258)
        for symbol in 97...100 { literals[symbol] = 3 }
        literals[256] = 2
        literals[257] = 2
        var table = smallTable()
        table.literalLengths = literals
        table.lengthSymbols = [
            (18, 97 - 11, 7),  // 0…96 号：97 个 0
            (3, 0, 0), (16, 0, 2),  // a 是 3 位，再抄 3 遍：b、c、d
            (18, 138 - 11, 7), (17, 10 - 3, 3), (17, 7 - 3, 3),  // 101…255 号：155 个 0，分三次（138 + 10 + 7）
            (2, 0, 0), (2, 0, 0),  // 块结束、长度 3
            (1, 0, 0), (1, 0, 0),  // 两个距离码
        ]
        let codes = Self.canonicalCodes(literals)
        var writer = BitWriter()
        table.write(into: &writer)
        for symbol in [97, 100, 99, 98] { writer.code(codes[symbol], 3) }
        writer.code(codes[256], 2)
        XCTAssertEqual(try inflate(writer.bytes).output, [UInt8]("adcb".utf8))
    }

    func testBrokenTableHeaders() {
        func stream(_ change: (inout TableHeader) -> Void) -> [UInt8] {
            var table = smallTable()
            change(&table)
            var writer = BitWriter()
            table.write(into: &writer)
            writer.bits(0, 32)
            return writer.bytes
        }
        assertDamaged(stream { $0.literalCountField = 30 }, "字面和长度的符号说有 287 个（最多 286）")
        assertDamaged(stream { $0.distanceCountField = 30 }, "距离的符号说有 31 个（最多 30）")
        assertDamaged(
            stream { $0.lengthCodeLengths = (0..<19).map { $0 <= 12 ? 4 : ($0 == 18 ? 0 : 5) } },
            "码长的码表没分完")
        assertDamaged(
            stream { $0.lengthCodeLengths = (0..<19).map { $0 <= 13 ? 4 : 5 } }, "码长的码表分超了")
        assertDamaged(
            stream { $0.lengthCodeLengths = [Int](repeating: 0, count: 19) }, "码长的码表一个码都没有")
        assertDamaged(
            stream { $0.lengthSymbols = [(16, 0, 2)] }, "头一个码长就说「把前一个再抄几遍」：前面没有")
        assertDamaged(
            stream { $0.lengthSymbols = [(18, 127, 7), (18, 127, 7)] },
            "重复的遍数超出了两张表一共的符号数（260 个，这里要 276 个）")
        assertDamaged(stream { $0.literalLengths[256] = 0 }, "块结束的符号没有码")
        assertDamaged(stream { $0.literalLengths[99] = 2 }, "字面的码表分超了（五个 2 位的码）")
        assertDamaged(stream { $0.literalLengths[257] = 0 }, "字面的码表没分完（三个 2 位的码）")
        assertDamaged(stream { $0.distanceLengths = [1, 1, 1] }, "距离的码表分超了")
        assertDamaged(stream { $0.distanceLengths = [2, 2, 2] }, "距离的码表没分完（最长的码不止 1 位）")
    }

    /// 块结束的符号没有码、别的码正好分完：这一块永远完不了。得在读码表的时候就说「坏了」——放过去的话会一直
    /// 解到上限，说成「超过上限」（到了外面就成了「压缩包过大」，话不对）。
    func testATableWithoutAnEndOfBlockCodeIsRejectedAtTheTableNotAtTheLimit() {
        var table = smallTable()
        table.literalLengths[256] = 0
        table.literalLengths[99] = 2  // a、b、c、长度 3：四个 2 位的码，正好分完
        let codes = Self.canonicalCodes(table.literalLengths)
        var writer = BitWriter()
        table.write(into: &writer)
        for _ in 0..<100 { writer.code(codes[97], 2) }
        var output: [UInt8] = []
        XCTAssertThrowsError(
            try Inflate.inflate(writer.bytes, from: 0, to: writer.bytes.count, into: &output, limit: 10)
        ) { XCTAssertEqual($0 as? Inflate.Failure, .damaged) }
        XCTAssertEqual(output, [], "一个字节都没解")
    }

    /// 码表没分完，可后面的内容照这张表全都解得出来：照样拒（zlib 的规矩，拒在读码表的时候）。
    /// 上面 `testBrokenTableHeaders` 里的坏码表后面跟的是一串 0，就算放过码表也会在别处败；这里专门摆
    /// 「只有码表这一处不对」的，三张表各一条。
    func testAnIncompleteTableIsRejectedEvenWhenTheRestWouldDecode() throws {
        // 对照：三张表都分完的，解得出。
        var table = smallTable(distances: [1, 1])
        var codes = Self.canonicalCodes(table.literalLengths)
        func stream(_ table: TableHeader, _ symbols: [Int], width: Int) -> [UInt8] {
            var writer = BitWriter()
            table.write(into: &writer)
            for symbol in symbols { writer.code(codes[symbol], width) }
            return writer.bytes
        }
        XCTAssertEqual(try inflate(stream(table, [97, 98, 256], width: 2)).output, [UInt8]("ab".utf8))

        // 「码长的码表」没分完：只给用得到的 0、1、2 三种码长各派一个码（1 位、2 位、3 位，还剩 1/8 没派）。
        table.lengthCodeLengths = [1, 2, 3] + [Int](repeating: 0, count: 16)
        assertDamaged(stream(table, [97, 98, 256], width: 2), "码长的码表没分完，别的都对")
        table.lengthCodeLengths = [1, 2, 2] + [Int](repeating: 0, count: 16)
        XCTAssertEqual(
            try inflate(stream(table, [97, 98, 256], width: 2)).output, [UInt8]("ab".utf8), "对照：这一组分完了")

        // 字面的码表没分完：a、b、块结束三个 2 位的码（第四个没派），内容只用这三个。
        table = smallTable(distances: [1, 1])
        table.literalLengths[257] = 0
        codes = Self.canonicalCodes(table.literalLengths)
        assertDamaged(stream(table, [97, 98, 256], width: 2), "字面的码表没分完，内容用到的码都在")

        // 距离的码表没分完（两个 2 位的码），内容根本不往回抄。
        table = smallTable(distances: [2, 2])
        codes = Self.canonicalCodes(table.literalLengths)
        assertDamaged(stream(table, [97, 98, 256], width: 2), "距离的码表没分完，内容没用到距离")
    }

    /// zlib 放行的两种「没分完」：只有一个码、而且才 1 位；一个码都没有。这里也放行——真去用没有的码，那时再拒。
    func testTheTwoKindsOfIncompleteTablesZlibLetsThrough() throws {
        // 只有一种距离：一个 1 位的码。
        var table = smallTable(distances: [1])
        let codes = Self.canonicalCodes(table.literalLengths)
        var writer = BitWriter()
        table.write(into: &writer)
        writer.code(codes[97], 2)
        writer.code(codes[257], 2)
        writer.code(0, 1)  // 那唯一的一个距离码：往回 1 个
        writer.code(codes[256], 2)
        XCTAssertEqual(try inflate(writer.bytes).output, [UInt8]("aaaa".utf8), "只有一种距离的块")

        writer = BitWriter()
        table.write(into: &writer)
        writer.code(codes[97], 2)
        writer.code(codes[257], 2)
        writer.code(1, 1)  // 没有派给任何距离的那一位
        writer.bits(0, 32)
        assertDamaged(writer.bytes, "只有一种距离的块里用了没派出去的码")

        // 一个距离码都没有：全是字面的块可以这么写。
        table = smallTable(distances: [0])
        writer = BitWriter()
        table.write(into: &writer)
        writer.code(codes[97], 2)
        writer.code(codes[98], 2)
        writer.code(codes[256], 2)
        XCTAssertEqual(try inflate(writer.bytes).output, [UInt8]("ab".utf8), "没有距离码、也没用到")

        writer = BitWriter()
        table.write(into: &writer)
        writer.code(codes[97], 2)
        writer.code(codes[257], 2)
        writer.bits(0, 32)
        assertDamaged(writer.bytes, "没有距离码，却要往回抄")

        // 字面的码表只有块结束一个码、1 位：一个空块。
        var onlyEnd = [Int](repeating: 0, count: 257)
        onlyEnd[256] = 1
        writer = BitWriter()
        TableHeader(literalLengths: onlyEnd, distanceLengths: [0]).write(into: &writer)
        writer.code(0, 1)
        XCTAssertEqual(try inflate(writer.bytes).output, [], "只有块结束一个码的空块")
    }

    // MARK: - 校验和

    func testCRC32() {
        XCTAssertEqual(CRC32.checksum([UInt8]("123456789".utf8)[...]), 0xCBF4_3926, "公认的对照值")
        XCTAssertEqual(CRC32.checksum([]), 0)
        for spec in ["lcg:1", "lcg:97", "text:600", "zeros:4096"] {
            let content = Self.content(spec)
            XCTAssertEqual(CRC32.checksum(content[...]), referenceCRC32(content), spec)
            XCTAssertEqual(
                CRC32.checksum(([0xEE] + content)[1...]), referenceCRC32(content), "\(spec)，切片不从 0 起")
        }
    }
}
