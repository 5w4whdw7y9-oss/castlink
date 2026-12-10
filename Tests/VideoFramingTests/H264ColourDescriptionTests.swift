import CastLinkCore
import Foundation
import XCTest

@testable import VideoFraming

/// 给 SPS 补颜色说明（VUI 的 `video_signal_type`）。
///
/// 真样本：苹果 VideoToolbox（Intel 硬件编码器）编出的 SPS——原样的、补过「不重排」声明的、
/// 拿到全范围画面时自己写了「全范围」的；以及 x264 的。期望的改写结果由一份独立写的参照实现算出，并用 ffmpeg
/// 核对过：`trace_headers` 读出 `video_format=5`、`video_full_range_flag=0`、三项颜色为 1 / 1 / 6，其余字段
/// （时基、HRD、`max_num_reorder_frames=0`、`max_dec_frame_buffering=4`）原样；整条码流改写前后解码出的 330 帧
/// 逐帧相同；`ffprobe` 报 `color_range=tv color_space=smpte170m color_transfer=bt709 color_primaries=bt709`。
/// 真浏览器里的效果（不写时偏差 39，写了之后 2）是另一条线量的。
final class H264ColourDescriptionTests: XCTestCase {
    private static let videoToolboxMain = "274d0020898b280ee0ab6001818002ee0000bb82f7be0a"
    private static let videoToolboxMainNoReorder = "274d0020898b280ee0ab6001818002ee0000bb82f7be0f844232c0"
    private static let videoToolboxHighNoReorder = "27640020ac1316501dc156c003030005dc00017705ef7c1f08846580"
    /// 输入是全范围的画面时编码器自己写的：有 `video_signal_type`（全范围），没有三项颜色。
    private static let videoToolboxFullRange = "274d0020898b280ee0ab600d8c0c0017700005dc17bdf07c221196"
    private static let x264Baseline = "6742c020da01dc156840000003004000000f03c60ca8"

    private static func bytes(_ hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return data
    }

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    private func added(
        _ values: H264ColourDescription.Values, _ sps: Data, file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> Data {
        guard case .added(let rewritten) = try H264ColourDescription.adding(values, toSPS: sps) else {
            XCTFail("应当补上颜色说明", file: file, line: line)
            return sps
        }
        return rewritten
    }

    // MARK: 真样本

    func testAddsTheDescriptionToRealParameterSets() throws {
        let cases: [(String, String, String)] = [
            (
                "VideoToolbox Main 原样", Self.videoToolboxMain,
                "274d0020898b280ee0ab600d4040418c0c0017700005dc17bdf050"
            ),
            (
                "VideoToolbox Main，已补不重排", Self.videoToolboxMainNoReorder,
                "274d0020898b280ee0ab600d4040418c0c0017700005dc17bdf07c221196"
            ),
            (
                "VideoToolbox High，已补不重排", Self.videoToolboxHighNoReorder,
                "27640020ac1316501dc156c01a8080831818002ee0000bb82f7be0f844232c"
            ),
            ("x264 Baseline", Self.x264Baseline, "6742c020da01dc1569a8080832000003000200000300781e306540"),
        ]
        for (name, input, expected) in cases {
            let rewritten = try added(.bt601Matrix, Self.bytes(input))
            XCTAssertEqual(Self.hex(rewritten), expected, name)
            XCTAssertEqual(
                try H264ColourDescription.declared(inSPS: rewritten),
                H264ColourDescription.Declared(fullRange: false, values: .bt601Matrix), name)
        }
    }

    /// 改写前后别的东西不变：尺寸、档位、级别照旧；「不重排」的声明还在、数值没变。
    func testNothingElseChanges() throws {
        for input in [
            Self.videoToolboxMain, Self.videoToolboxMainNoReorder, Self.videoToolboxHighNoReorder,
            Self.x264Baseline,
        ] {
            let before = Self.bytes(input)
            let after = try added(.bt709, before)
            XCTAssertEqual(try H264SPS.parse(after), try H264SPS.parse(before), input)
            XCTAssertEqual(
                try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: after),
                try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: before), input)
            var beforeReader = RBSPBitReader(nalPayload: before.dropFirst())
            var afterReader = RBSPBitReader(nalPayload: after.dropFirst())
            let beforeLayout = try H264ReorderDeclaration.locate(&beforeReader)
            let afterLayout = try H264ReorderDeclaration.locate(&afterReader)
            XCTAssertEqual(afterLayout.maxNumRefFrames, beforeLayout.maxNumRefFrames)
            XCTAssertEqual(afterLayout.restrictionPresent, beforeLayout.restrictionPresent)
            // 多出来的正好是这一段的 29 位（格式 3 + 范围 1 + 有无颜色 1 + 三项颜色 3×8；标志位本来就占着一位）。
            XCTAssertEqual(afterLayout.insertAt, beforeLayout.insertAt + 29, input)
        }
    }

    func testWritesTheGivenValues() throws {
        let custom = H264ColourDescription.Values(primaries: 12, transfer: 13, matrix: 5)
        for values in [H264ColourDescription.Values.bt601Matrix, .bt709, custom] {
            let rewritten = try added(values, Self.bytes(Self.videoToolboxMain))
            XCTAssertEqual(
                try H264ColourDescription.declared(inSPS: rewritten),
                H264ColourDescription.Declared(fullRange: false, values: values))
        }
        XCTAssertEqual(H264ColourDescription.Values.bt601Matrix.matrix, 6)
        XCTAssertEqual(H264ColourDescription.Values.bt601Matrix.primaries, 1, "原色仍是 709 / sRGB 那一套，不是 601 的")
        XCTAssertEqual(H264ColourDescription.Values.bt709.matrix, 1)
    }

    // MARK: 已经有的不动

    /// 编码器自己写了「全范围」、没写三项颜色（它拿到的画面确实是全范围）：只把三项颜色补进去，
    /// 范围照它写的，不替它改成视频范围。期望字节来自参照实现，ffprobe 读出 `pc, bt709, bt709, bt709`。
    func testKeepsTheRangeAnEncoderWroteAndAddsOnlyTheColours() throws {
        let sps = Self.bytes(Self.videoToolboxFullRange)
        XCTAssertEqual(
            try H264ColourDescription.declared(inSPS: sps),
            H264ColourDescription.Declared(fullRange: true, values: nil))
        let rewritten = try added(.bt709, sps)
        XCTAssertEqual(Self.hex(rewritten), "274d0020898b280ee0ab600dc040404c0c0017700005dc17bdf07c221196")
        XCTAssertEqual(
            try H264ColourDescription.declared(inSPS: rewritten),
            H264ColourDescription.Declared(fullRange: true, values: .bt709), "范围还是全范围")
        XCTAssertEqual(try H264SPS.parse(rewritten), try H264SPS.parse(sps))
        XCTAssertEqual(try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: rewritten), 0)
    }

    /// 三项颜色已经写着的：不管写的是什么，都不动。
    func testAddingTwiceChangesNothingTheSecondTime() throws {
        for input in [Self.videoToolboxMain, Self.videoToolboxFullRange] {
            let once = try added(.bt601Matrix, Self.bytes(input))
            XCTAssertEqual(try H264ColourDescription.adding(.bt709, toSPS: once), .alreadyPresent, input)
            XCTAssertEqual(try H264ColourDescription.declared(inSPS: once)?.values, .bt601Matrix, input)
        }
    }

    func testReportsNothingWhenThereIsNoSignalType() throws {
        for input in [Self.videoToolboxMain, Self.videoToolboxMainNoReorder, Self.x264Baseline] {
            XCTAssertNil(try H264ColourDescription.declared(inSPS: Self.bytes(input)), input)
        }
    }

    // MARK: 没有 VUI 的

    /// 没有 VUI 的参数集（合成的那种）：加一个只含这一段的 VUI；再补「不重排」也照常。
    func testAddsAVUIWhenThereIsNone() throws {
        // profile 66、level 40、640×480、没有 VUI（手写的位串，见下）。
        var writer = H264ReorderDeclaration.BitWriter()
        writer.write(66, bits: 8)
        writer.write(0xC0, bits: 8)
        writer.write(40, bits: 8)
        writer.writeUE(0)  // seq_parameter_set_id
        writer.writeUE(0)  // log2_max_frame_num_minus4
        writer.writeUE(2)  // pic_order_cnt_type
        writer.writeUE(1)  // max_num_ref_frames
        writer.write(0, bits: 1)
        writer.writeUE(39)  // 640 / 16 - 1
        writer.writeUE(29)  // 480 / 16 - 1
        writer.write(1, bits: 1)  // frame_mbs_only_flag
        writer.write(1, bits: 1)  // direct_8x8_inference_flag
        writer.write(0, bits: 1)  // frame_cropping_flag
        writer.write(0, bits: 1)  // vui_parameters_present_flag
        writer.writeTrailingBits()
        let plain = Data([0x67]) + Data(H264ReorderDeclaration.escaped(writer.bytes))
        XCTAssertNil(try H264ColourDescription.declared(inSPS: plain))

        let coloured = try added(.bt601Matrix, plain)
        XCTAssertEqual(try H264SPS.parse(coloured), try H264SPS.parse(plain))
        XCTAssertEqual(
            try H264ColourDescription.declared(inSPS: coloured),
            H264ColourDescription.Declared(fullRange: false, values: .bt601Matrix))
        XCTAssertNil(try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: coloured))

        let both = H264StreamDeclarations.declaring(inSPS: plain, noReordering: true, colour: .bt601Matrix)
        XCTAssertEqual(try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: both), 0)
        XCTAssertEqual(try H264ColourDescription.declared(inSPS: both)?.values, .bt601Matrix)
        XCTAssertEqual(try H264SPS.parse(both), try H264SPS.parse(plain))
    }

    // MARK: 两句声明合在一处

    /// 编码适配器的用法：两句一起补。先后次序不影响结果；结果与参照实现的字节一致。
    func testBothDeclarationsTogether() throws {
        let raw = Self.bytes(Self.videoToolboxMain)
        let both = H264StreamDeclarations.declaring(inSPS: raw, noReordering: true, colour: .bt601Matrix)
        XCTAssertEqual(Self.hex(both), "274d0020898b280ee0ab600d4040418c0c0017700005dc17bdf07c221196")

        let colourFirst = try added(.bt601Matrix, raw)
        guard case .added(let thenReorder) = try H264ReorderDeclaration.addingNoReordering(toSPS: colourFirst)
        else { return XCTFail("应当补上不重排") }
        XCTAssertEqual(thenReorder, both, "先补颜色再补不重排，结果一样")

        // 已经都有的：原样。
        XCTAssertEqual(
            H264StreamDeclarations.declaring(inSPS: both, noReordering: true, colour: .bt709), both)
        // 只要其中一句。
        XCTAssertEqual(
            Self.hex(H264StreamDeclarations.declaring(inSPS: raw, noReordering: true, colour: nil)),
            Self.videoToolboxMainNoReorder)
        XCTAssertEqual(
            H264StreamDeclarations.declaring(inSPS: raw, noReordering: false, colour: .bt601Matrix),
            colourFirst)
        XCTAssertEqual(H264StreamDeclarations.declaring(inSPS: raw, noReordering: false, colour: nil), raw)
    }

    /// 编码器自己写了「全范围」的参数集：调用方不知道实际的颜色（传 nil）时一个字节都不动；
    /// 知道的话只补三项颜色，范围不动。
    func testFullRangeParameterSetKeepsItsOwnRange() throws {
        let sps = Self.bytes(Self.videoToolboxFullRange)
        XCTAssertEqual(
            H264StreamDeclarations.declaring(inSPS: sps, noReordering: true, colour: nil), sps,
            "这份已经带着不重排声明，颜色又不知道：一个字节都不动")
        let out = H264StreamDeclarations.declaring(inSPS: sps, noReordering: true, colour: .bt709)
        XCTAssertEqual(
            try H264ColourDescription.declared(inSPS: out),
            H264ColourDescription.Declared(fullRange: true, values: .bt709))
    }

    // MARK: 坏输入

    func testNeverCrashesOnBadInput() {
        XCTAssertThrowsError(try H264ColourDescription.adding(.bt709, toSPS: Data([0x68, 1, 2, 3])))
        XCTAssertThrowsError(try H264ColourDescription.declared(inSPS: Data()))
        let good = Self.bytes(Self.videoToolboxMainNoReorder)
        for length in 0..<good.count {
            let cut = good.prefix(length)
            _ = try? H264ColourDescription.adding(.bt601Matrix, toSPS: cut)
            _ = try? H264ColourDescription.declared(inSPS: cut)
            XCTAssertEqual(
                H264StreamDeclarations.declaring(inSPS: cut, noReordering: true, colour: .bt601Matrix).first,
                cut.first)
        }
        let seed = SeededGenerator.seedForThisRun
        var generator = SeededGenerator(seed: seed)
        for round in 0..<2000 {
            var junk = Data([0x67])
            for _ in 0..<Int.random(in: 3...40, using: &generator) {
                junk.append(UInt8.random(in: 0...255, using: &generator))
            }
            let input = "种子 \(seed) 第 \(round) 份：\(SeededGenerator.hex(junk))"
            // 解析得了就改、解析不了就原样，都不能崩。原来整份解析得了的，改完也得解析得了，尺寸不变。
            let out = H264StreamDeclarations.declaring(inSPS: junk, noReordering: true, colour: .bt601Matrix)
            XCTAssertEqual(out.first, 0x67, input)
            guard let before = try? H264SPS.parse(junk),
                (try? H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: junk)) != nil
            else { continue }
            XCTAssertEqual(try? H264SPS.parse(out), before, input)
            XCTAssertNoThrow(try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: out), input)
            XCTAssertNoThrow(try H264ColourDescription.declared(inSPS: out), input)
        }
    }

    /// 结尾不合规的参数集不改（当作解析不了，原样放过）：改写要照抄「直到结束位之前」的全部内容，
    /// 结束位对不上时抄出来的东西不可信。这一条是随机输入的用例撞出来的：没有结束位、最后一个字段后面
    /// 又带着几位 0 的参数集，原来会被改成读不到底的。
    func testLeavesParameterSetsWithAMalformedEndingAlone() throws {
        let good = Self.bytes(Self.videoToolboxMainNoReorder)
        var reader = RBSPBitReader(nalPayload: good.dropFirst())
        let layout = try H264ReorderDeclaration.locate(&reader)
        let endAt = try H264ReorderDeclaration.syntaxEnd(
            &reader, restrictionPresent: layout.restrictionPresent)

        // 一、去掉结束位（结尾全是 0）。
        var noStop = H264ReorderDeclaration.BitWriter()
        noStop.copy(bits: endAt, from: reader.rbsp)
        noStop.write(0, bits: 16)
        // 二、结束位之后还有别的位。
        var trailing = H264ReorderDeclaration.BitWriter()
        trailing.copy(bits: endAt, from: reader.rbsp)
        trailing.write(0b1000_0001, bits: 8)
        trailing.write(0, bits: 8)
        for (name, writer) in [("没有结束位", noStop), ("结束位之后还有数据", trailing)] {
            let sps = Data([0x27]) + Data(H264ReorderDeclaration.escaped(writer.bytes))
            XCTAssertNoThrow(try H264SPS.parse(sps), name)
            XCTAssertThrowsError(try H264ColourDescription.adding(.bt601Matrix, toSPS: sps), name)
            XCTAssertEqual(
                H264StreamDeclarations.declaring(inSPS: sps, noReordering: true, colour: .bt601Matrix), sps,
                name)
        }

        // 「不重排」那一句同理：拿没补过的那份做同样的两种结尾。
        let raw = Self.bytes(Self.videoToolboxMain)
        var rawReader = RBSPBitReader(nalPayload: raw.dropFirst())
        let rawLayout = try H264ReorderDeclaration.locate(&rawReader)
        XCTAssertFalse(rawLayout.restrictionPresent)
        var rawNoStop = H264ReorderDeclaration.BitWriter()
        rawNoStop.copy(bits: rawReader.position, from: rawReader.rbsp)
        rawNoStop.write(0, bits: 16)
        let sps = Data([0x27]) + Data(H264ReorderDeclaration.escaped(rawNoStop.bytes))
        XCTAssertThrowsError(try H264ReorderDeclaration.addingNoReordering(toSPS: sps))
        XCTAssertEqual(
            H264StreamDeclarations.declaring(inSPS: sps, noReordering: true, colour: .bt601Matrix), sps)

        // 结束位之后带着几个整字节的 0（有的切分方式会把后面起始码的头一个 0 留在这里）：照常改。
        let padded = good + Data([0, 0])
        XCTAssertNoThrow(try added(.bt601Matrix, padded))
    }

    /// 全量里撞出那处缺陷时抓到的三份输入（随机字节，碰巧解析得了、也读得出不重排声明，但结尾不合规），
    /// 原来改写之后「不重排」那一句读越界。改写前读得出的，改写后必须还读得出、值不变。
    func testInputsThatOnceCameOutUnreadable() throws {
        for hex in [
            "6798710f2ef1e5dd14b841bc2a20",
            "671fe1d41db5b98cc6063de46d32c092962dc100",
            "675c3906de0cbcf3ed92a1d8f3c50e20023a34b8a0",
        ] {
            let sps = Self.bytes(hex)
            let size = try H264SPS.parse(sps)
            let reorder = try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: sps)
            let colour = try H264ColourDescription.declared(inSPS: sps)
            for values in [H264ColourDescription.Values.bt601Matrix, .bt709] {
                let out = H264StreamDeclarations.declaring(inSPS: sps, noReordering: true, colour: values)
                XCTAssertEqual(try H264SPS.parse(out), size, hex)
                let reorderAfter = try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: out)
                let colourAfter = try H264ColourDescription.declared(inSPS: out)
                if out == sps {
                    XCTAssertEqual(reorderAfter, reorder, hex)
                    XCTAssertEqual(colourAfter, colour, hex)
                } else {
                    XCTAssertEqual(reorderAfter, 0, "改了就得读得出不重排：\(hex)")
                    XCTAssertEqual(colourAfter?.fullRange, colour?.fullRange ?? false, hex)
                    XCTAssertEqual(colourAfter?.values, colour?.values ?? values, hex)
                }
            }
        }
    }

    /// 改写出来的参数集里不会出现起始码（防竞争字节加对了）。
    func testOutputNeverContainsAStartCode() throws {
        for primaries in [UInt8(0), 1, 2] {
            for matrix in [UInt8(0), 1, 6] {
                let values = H264ColourDescription.Values(primaries: primaries, transfer: 0, matrix: matrix)
                for input in [Self.videoToolboxMain, Self.videoToolboxHighNoReorder, Self.x264Baseline] {
                    let out = [UInt8](try added(values, Self.bytes(input)))
                    for index in 0..<max(0, out.count - 2) {
                        XCTAssertFalse(
                            out[index] == 0 && out[index + 1] == 0 && out[index + 2] <= 1,
                            "原色 \(primaries) 矩阵 \(matrix)：第 \(index) 字节起出现了起始码")
                    }
                    XCTAssertEqual(try H264ColourDescription.declared(inSPS: Data(out))?.values, values)
                }
            }
        }
    }

    /// 出整份码流用的工具（平时什么都不做）：
    /// `CASTLINK_SPS_IN=<输入.h264> CASTLINK_SPS_OUT=<输出.h264> CASTLINK_SPS_COLOUR=601|709 swift test --filter H264ColourDescriptionTests/testRewriteAFile`
    /// 对文件里每个 SPS 做编码适配器做的那件事（补不重排 + 补颜色说明），其余原样，起始码一律 4 字节。
    func testRewriteAFile() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["CASTLINK_SPS_IN"], let output = environment["CASTLINK_SPS_OUT"] else {
            return
        }
        let colour: H264ColourDescription.Values =
            environment["CASTLINK_SPS_COLOUR"] == "709" ? .bt709 : .bt601Matrix
        var out = Data()
        for unit in try AnnexB.units(in: try Data(contentsOf: URL(fileURLWithPath: input))) {
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(
                (unit.first ?? 0) & 0x1F == 7
                    ? H264StreamDeclarations.declaring(inSPS: unit, noReordering: true, colour: colour) : unit
            )
        }
        try out.write(to: URL(fileURLWithPath: output))
    }
}
