import CastLinkCore
import XCTest

@testable import VideoFraming

final class AnnexBTests: XCTestCase {

    func testUnitsSplit4ByteStartCode() throws {
        let data = Data([0, 0, 0, 1, 0x67, 0xAA]) + Data([0, 0, 0, 1, 0x68, 0xBB, 0xCC])
        let units = try AnnexB.units(in: data)
        XCTAssertEqual(units, [Data([0x67, 0xAA]), Data([0x68, 0xBB, 0xCC])])
    }

    func testUnitsSplit3ByteStartCode() throws {
        let data = Data([0, 0, 1, 0x67, 0x11]) + Data([0, 0, 1, 0x68, 0x22])
        let units = try AnnexB.units(in: data)
        XCTAssertEqual(units, [Data([0x67, 0x11]), Data([0x68, 0x22])])
    }

    func testUnitsEmpty() throws {
        XCTAssertEqual(try AnnexB.units(in: Data()), [])
    }

    func testUnitsMissingStartCodeThrows() {
        XCTAssertThrowsError(try AnnexB.units(in: Data([0x67, 0x68, 0x69])))
    }

    func testAvccToAnnexBRoundTrip() throws {
        // 两个 NAL：长度前缀 avcC → Annex-B。
        let avcc = Data([0, 0, 0, 2, 0x67, 0xAA]) + Data([0, 0, 0, 3, 0x68, 0xBB, 0xCC])
        let annexB = try AnnexB.avccToAnnexB(avcc)
        XCTAssertEqual(
            annexB, Data([0, 0, 0, 1, 0x67, 0xAA]) + Data([0, 0, 0, 1, 0x68, 0xBB, 0xCC]))
        // 再切回 NAL 应一致。
        XCTAssertEqual(try AnnexB.units(in: annexB), [Data([0x67, 0xAA]), Data([0x68, 0xBB, 0xCC])])
    }

    func testAvccTruncatedThrows() {
        XCTAssertThrowsError(try AnnexB.avccToAnnexB(Data([0, 0, 0])))  // 长度前缀不全
        XCTAssertThrowsError(try AnnexB.avccToAnnexB(Data([0, 0, 0, 9, 0x67])))  // 长度超出
        XCTAssertThrowsError(try AnnexB.avccToAnnexB(Data([0, 0, 0, 0])))  // 长度 0
    }

    func testAvcConfigToAnnexB() throws {
        // 构造 avcC：版本1, profile, compat, level, lengthSizeMinusOne=3, numSPS=1
        var cfg = Data([1, 0x64, 0x00, 0x1F, 0xFF, 0xE1])  // 0xE1 = 111_00001 → numSPS=1
        cfg += Data([0, 2, 0x67, 0xAA])  // SPS len=2
        cfg += Data([1])  // numPPS=1
        cfg += Data([0, 2, 0x68, 0xBB])  // PPS len=2
        let out = try AnnexB.avcConfigToAnnexB(cfg)
        XCTAssertEqual(out, Data([0, 0, 0, 1, 0x67, 0xAA]) + Data([0, 0, 0, 1, 0x68, 0xBB]))
    }

    func testAvcConfigInvalidThrows() {
        XCTAssertThrowsError(try AnnexB.avcConfigToAnnexB(Data([2, 0, 0, 0, 0xFF, 0xE1, 0])))  // 版本非1
        XCTAssertThrowsError(try AnnexB.avcConfigToAnnexB(Data(count: 3)))  // 太短
    }

    func testAvccLengthSizeOne() throws {
        let avcc = Data([2, 0x67, 0xAA]) + Data([3, 0x68, 0xBB, 0xCC])
        let annexB = try AnnexB.avccToAnnexB(avcc, lengthSize: 1)
        XCTAssertEqual(try AnnexB.units(in: annexB), [Data([0x67, 0xAA]), Data([0x68, 0xBB, 0xCC])])
    }

    func testAvccRejectsBadLengthSize() {
        XCTAssertThrowsError(try AnnexB.avccToAnnexB(Data([1, 2]), lengthSize: 0))
        XCTAssertThrowsError(try AnnexB.avccToAnnexB(Data([1, 2]), lengthSize: 5))
    }

    func testUnitsRejectsEmptyNAL() {
        // 两个相邻起始码之间没有内容 → 空 NAL。
        XCTAssertThrowsError(try AnnexB.units(in: Data([0, 0, 1, 0, 0, 1, 0x67])))
    }

    func testAvcConfigZeroSpsMultiplePps() throws {
        var cfg = Data([1, 0x64, 0x00, 0x1F, 0xFF, 0xE0])  // 0xE0 → numSPS=0
        cfg += Data([2])  // numPPS=2
        cfg += Data([0, 1, 0x68])  // PPS1 len=1
        cfg += Data([0, 1, 0x69])  // PPS2 len=1
        let out = try AnnexB.avcConfigToAnnexB(cfg)
        XCTAssertEqual(out, Data([0, 0, 0, 1, 0x68]) + Data([0, 0, 0, 1, 0x69]))
    }

    func testAvcConfigMissingPpsCountThrows() {
        // SPS 吃完后正好到结尾，没有 PPS 数量字节。
        let cfg = Data([1, 0x64, 0x00, 0x1F, 0xFF, 0xE1, 0, 1, 0x67])
        XCTAssertThrowsError(try AnnexB.avcConfigToAnnexB(cfg))
    }

    func testAnnexBToAvccRoundTrip() throws {
        let annexB = Data([0, 0, 0, 1, 0x67, 0xAA]) + Data([0, 0, 1, 0x68, 0xBB, 0xCC])
        let avcc = try AnnexB.annexBToAvcc(annexB)
        XCTAssertEqual(
            avcc, Data([0, 0, 0, 2, 0x67, 0xAA]) + Data([0, 0, 0, 3, 0x68, 0xBB, 0xCC]))
        // 再转回 Annex-B 应等价（都用 4 字节起始码）。
        XCTAssertEqual(
            try AnnexB.avccToAnnexB(avcc), try AnnexB.avccToAnnexB(try AnnexB.annexBToAvcc(annexB)))
        XCTAssertEqual(try AnnexB.units(in: try AnnexB.avccToAnnexB(avcc)), try AnnexB.units(in: annexB))
    }

    func testAnnexBToAvccLengthSizeOne() throws {
        let annexB = Data([0, 0, 0, 1, 0x09, 0xF0])
        XCTAssertEqual(try AnnexB.annexBToAvcc(annexB, lengthSize: 1), Data([2, 0x09, 0xF0]))
    }

    func testAnnexBToAvccRejects() {
        XCTAssertThrowsError(try AnnexB.annexBToAvcc(Data([1, 2, 3]), lengthSize: 0))
        XCTAssertThrowsError(try AnnexB.annexBToAvcc(Data([1, 2, 3])))  // 无起始码
        // 单字节前缀装不下 >255 的 NAL。
        let big = Data([0, 0, 0, 1]) + Data(repeating: 0x41, count: 300)
        XCTAssertThrowsError(try AnnexB.annexBToAvcc(big, lengthSize: 1))
    }

    func testHvcConfigToAnnexB() throws {
        // 22 字节固定头 + numArrays=2（VPS 1 个、SPS 1 个）。
        var cfg = Data(count: 22)
        cfg[0] = 1
        cfg += Data([2])  // numArrays
        cfg += Data([0x20, 0, 1, 0, 2, 0x40, 0x01])  // VPS: type0x20, 1 个, len2
        cfg += Data([0x21, 0, 1, 0, 3, 0x42, 0x01, 0x02])  // SPS: type0x21, 1 个, len3
        let out = try AnnexB.hvcConfigToAnnexB(cfg)
        XCTAssertEqual(
            out, Data([0, 0, 0, 1, 0x40, 0x01]) + Data([0, 0, 0, 1, 0x42, 0x01, 0x02]))
        XCTAssertEqual(
            try AnnexB.units(in: out), [Data([0x40, 0x01]), Data([0x42, 0x01, 0x02])])
    }

    func testHvcConfigInvalidThrows() {
        XCTAssertThrowsError(try AnnexB.hvcConfigToAnnexB(Data(count: 10)))  // 太短
        var badVer = Data(count: 23)
        badVer[0] = 2
        XCTAssertThrowsError(try AnnexB.hvcConfigToAnnexB(badVer))  // 版本非 1
        var truncated = Data(count: 23)
        truncated[0] = 1
        truncated[22] = 1  // 声明 1 个数组但没有数组数据
        XCTAssertThrowsError(try AnnexB.hvcConfigToAnnexB(truncated))
    }

    /// 模糊：任意字节，解析器永不崩溃，只能返回或抛 ProtocolError。
    func testFuzzNeverCrashes() {
        // 只验「不崩」：种子固定，真崩了每一遍都崩在同一份输入上。
        var rng = SeededGenerator(seed: SeededGenerator.seedForThisRun)
        for _ in 0..<3000 {
            let n = Int.random(in: 0...64, using: &rng)
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? AnnexB.units(in: data)
            _ = try? AnnexB.avccToAnnexB(data)
            _ = try? AnnexB.avcConfigToAnnexB(data)
            _ = try? AnnexB.hvcConfigToAnnexB(data)
            _ = try? AnnexB.annexBToAvcc(data)
        }
    }

    // MARK: 就地把长度前缀换成起始码

    /// 就地换出来的结果和拷一遍的那个（`avccToAnnexB`）逐字节相同：随机的 NAL 个数和长度，各 500 组；
    /// 给的是一段切片（起点不在 0）也一样。
    func testConvertingInPlaceGivesTheSameBytesAsTheCopyingConversion() throws {
        var generator = SeededGenerator(seed: 20_261_206)
        for round in 0..<500 {
            var avcc = Data()
            for _ in 0..<Int.random(in: 1...6, using: &generator) {
                let length = Int.random(in: 1...300, using: &generator)
                avcc.append(contentsOf: [0, 0, UInt8(length >> 8), UInt8(length & 0xFF)])
                avcc.append(
                    contentsOf: (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) })
            }
            let expected = try AnnexB.avccToAnnexB(avcc)
            var inPlace = avcc
            try AnnexB.convertAvccToAnnexBInPlace(&inPlace)
            XCTAssertEqual(inPlace, expected, "第 \(round) 组")
            XCTAssertEqual(inPlace.count, avcc.count, "一样长：长度前缀和起始码都是 4 字节")

            // 切片：前后各垫几个字节，取中间那一段来换。
            let padded = Data([9, 9, 9]) + avcc + Data([7, 7])
            var slice = padded[(padded.startIndex + 3)..<(padded.endIndex - 2)]
            try AnnexB.convertAvccToAnnexBInPlace(&slice)
            XCTAssertEqual(Data(slice), expected, "第 \(round) 组（切片）")
            XCTAssertEqual(padded.prefix(3), Data([9, 9, 9]), "切片外面的字节没被碰（原来那一块没有被改）")
        }
    }

    /// 收不下的输入和拷一遍的那个收不下的一样、报的错一样；抛错时数据原样不动（哪怕前面几个 NAL 是好的）。
    /// 空的输入不算错，什么都不做。
    func testConvertingInPlaceRefusesWhatTheCopyingConversionRefusesAndLeavesTheBytesAlone() throws {
        let good = Data([0, 0, 0, 2, 0x65, 0x88])
        let cases: [(Data, String)] = [
            (Data([0, 0, 0]), "avcC 长度前缀截断"),
            (Data([0, 0, 0, 9, 0x67]), "avcC NAL 长度非法"),
            (Data([0, 0, 0, 0]), "avcC NAL 长度非法"),
            (good + Data([0, 0]), "avcC 长度前缀截断"),
            (good + Data([0, 0, 0, 5, 1, 2]), "avcC NAL 长度非法"),
            (good + Data([0xFF, 0xFF, 0xFF, 0xFF, 1]), "avcC NAL 长度非法"),
        ]
        for (input, saying) in cases {
            var data = input
            XCTAssertThrowsError(try AnnexB.convertAvccToAnnexBInPlace(&data), "\([UInt8](input))") { error in
                XCTAssertEqual(error as? ProtocolError, .malformed(saying), "\([UInt8](input))")
            }
            XCTAssertEqual(data, input, "抛了错，数据不动：\([UInt8](input))")
            XCTAssertThrowsError(try AnnexB.avccToAnnexB(input)) { error in
                XCTAssertEqual(error as? ProtocolError, .malformed(saying), "拷一遍的那个报的是同一句")
            }
        }
        var empty = Data()
        XCTAssertNoThrow(try AnnexB.convertAvccToAnnexBInPlace(&empty))
        XCTAssertEqual(try AnnexB.avccToAnnexB(Data()), Data())
    }

    /// 单个 NAL 的上限（8 MiB）两种换法是同一条线：正好 8 MiB 收，多一个字节不收。
    func testConvertingInPlaceHasTheSameSizeLimitAsTheCopyingConversion() throws {
        let limit = 8 * 1024 * 1024
        for (length, accepted) in [(limit, true), (limit + 1, false)] {
            var avcc = Data(count: 4 + length)
            for k in 0..<4 { avcc[k] = UInt8((length >> (8 * (3 - k))) & 0xFF) }
            avcc[4] = 0x65
            var inPlace = avcc
            if accepted {
                XCTAssertNoThrow(try AnnexB.convertAvccToAnnexBInPlace(&inPlace))
                XCTAssertEqual(inPlace.prefix(5), Data([0, 0, 0, 1, 0x65]))
                XCTAssertEqual(try AnnexB.avccToAnnexB(avcc).count, 4 + length)
            } else {
                XCTAssertThrowsError(try AnnexB.convertAvccToAnnexBInPlace(&inPlace)) { error in
                    XCTAssertEqual(error as? ProtocolError, .malformed("avcC NAL 长度非法"))
                }
                XCTAssertEqual(inPlace.prefix(5), avcc.prefix(5), "不收的时候数据不动")
                XCTAssertThrowsError(try AnnexB.avccToAnnexB(avcc))
            }
        }
    }
}
