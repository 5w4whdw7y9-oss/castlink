import CastLinkCore
import Foundation
import XCTest

@testable import VideoFraming

/// 给 SPS 补「不重排」声明。
///
/// 真样本：
/// - 苹果 VideoToolbox（Intel 硬件编码器，低延迟模式）编出的三种档位的 SPS，不带这组声明；
/// - x264 的 SPS，本来就带。
///
/// 期望的改写结果由一份独立写的参照实现算出，并用 ffmpeg 核对过：参数集里只多了那一组字段
/// （`max_num_reorder_frames = 0`、`max_dec_frame_buffering = 4`），整条码流改写前后解码出的 330 帧逐帧相同。
/// 在真接收端上的效果（解码器少攒 3 帧，上屏延迟约 173 ms → 72 ms）是测试台量的。
final class H264ReorderDeclarationTests: XCTestCase {
    private static let videoToolboxMain = "274d0020898b280ee0ab6001818002ee0000bb82f7be0a"
    private static let videoToolboxBaseline = "27420020898b280ee0ab6001818002ee0000bb82f7be0a"
    private static let videoToolboxHigh = "27640020ac1316501dc156c003030005dc00017705ef7c14"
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

    private func added(_ sps: Data, file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        guard case .added(let rewritten) = try H264ReorderDeclaration.addingNoReordering(toSPS: sps) else {
            XCTFail("应当补上声明", file: file, line: line)
            return sps
        }
        return rewritten
    }

    /// 补上之后那一组字段读出来是什么。
    private func restriction(_ sps: Data) throws -> (reorder: Int, buffering: Int, fields: [Int]) {
        var reader = RBSPBitReader(nalPayload: sps.dropFirst())
        let layout = try H264ReorderDeclaration.locate(&reader)
        XCTAssertTrue(layout.vuiPresent)
        XCTAssertTrue(layout.restrictionPresent)
        // `locate` 停在标志位之后：接着读这一组。
        let over = try reader.bit()
        let bytesDenom = try reader.ue()
        let bitsDenom = try reader.ue()
        let horizontal = try reader.ue()
        let vertical = try reader.ue()
        let reorder = try reader.ue()
        let buffering = try reader.ue()
        // 后面只剩结尾：一个 1，再补 0 到整字节，之后没有东西。
        XCTAssertEqual(try reader.bit(), 1, "这一组之后应当是结束位")
        while reader.position % 8 != 0 { XCTAssertEqual(try reader.bit(), 0) }
        XCTAssertEqual(reader.position, reader.rbsp.count * 8, "结束位之后不该还有字节")
        return (reorder, buffering, [over, bytesDenom, bitsDenom, horizontal, vertical])
    }

    // MARK: 真样本

    func testAddsTheDeclarationToVideoToolboxParameterSets() throws {
        let expected = [
            (Self.videoToolboxMain, "274d0020898b280ee0ab6001818002ee0000bb82f7be0f844232c0"),
            (Self.videoToolboxBaseline, "27420020898b280ee0ab6001818002ee0000bb82f7be0f844232c0"),
            (Self.videoToolboxHigh, "27640020ac1316501dc156c003030005dc00017705ef7c1f08846580"),
        ]
        for (original, rewrittenHex) in expected {
            let sps = Self.bytes(original)
            let rewritten = try added(sps)
            XCTAssertEqual(Self.hex(rewritten), rewrittenHex)

            let declared = try restriction(rewritten)
            XCTAssertEqual(declared.reorder, 0, "不重排")
            XCTAssertEqual(declared.buffering, 4, "解码缓冲够放全部 4 个参考帧")
            XCTAssertEqual(declared.fields, [1, 0, 0, 16, 16], "同组的其余几项都是「不作限制」的值")

            // 别的一位都没动：声明之前的部分逐位相同，解析出来的档位、级别、尺寸也一样。
            XCTAssertEqual(try H264SPS.parse(rewritten), try H264SPS.parse(sps))
            var before = RBSPBitReader(nalPayload: sps.dropFirst())
            var after = RBSPBitReader(nalPayload: rewritten.dropFirst())
            let layout = try H264ReorderDeclaration.locate(&before)
            XCTAssertEqual(layout.maxNumRefFrames, 4)
            for index in 0..<layout.insertAt {
                let was = (before.rbsp[index >> 3] >> (7 - (index & 7))) & 1
                let now = (after.rbsp[index >> 3] >> (7 - (index & 7))) & 1
                XCTAssertEqual(was, now, "第 \(index) 位变了")
            }
            _ = try H264ReorderDeclaration.locate(&after)
        }
    }

    /// 本来就带声明的（x264）原样放过；补过一次的再来一次也不再动。
    func testLeavesParameterSetsThatAlreadyDeclareIt() throws {
        XCTAssertEqual(
            try H264ReorderDeclaration.addingNoReordering(toSPS: Self.bytes(Self.x264Baseline)),
            .alreadyPresent)
        let once = try added(Self.bytes(Self.videoToolboxMain))
        XCTAssertEqual(try H264ReorderDeclaration.addingNoReordering(toSPS: once), .alreadyPresent)
    }

    // MARK: 造出来的样本

    /// 造一个 SPS：Baseline，`refs` 个参考帧，`widthMBs`×`heightMBs` 个宏块；`vui` 决定带不带 VUI
    /// （带的话里面只有一个时间信息，没有那组声明）。
    private func synthetic(refs: Int, widthMBs: Int, heightMBs: Int, id: Int, vui: Bool, ticks: Int = 1)
        -> Data
    {
        var writer = H264ReorderDeclaration.BitWriter()
        writer.write(66, bits: 8)
        writer.write(0, bits: 8)
        writer.write(31, bits: 8)
        writer.writeUE(id)
        writer.writeUE(0)  // log2_max_frame_num_minus4
        writer.writeUE(2)  // pic_order_cnt_type
        writer.writeUE(refs)
        writer.write(0, bits: 1)
        writer.writeUE(widthMBs - 1)
        writer.writeUE(heightMBs - 1)
        writer.write(1, bits: 1)  // frame_mbs_only_flag
        writer.write(1, bits: 1)  // direct_8x8_inference_flag
        writer.write(0, bits: 1)  // frame_cropping_flag
        writer.write(vui ? 1 : 0, bits: 1)
        if vui {
            writer.write(0, bits: 4)  // aspect_ratio、overscan、video_signal_type、chroma_loc
            writer.write(1, bits: 1)  // timing_info_present_flag
            writer.write(ticks, bits: 32)
            writer.write(60, bits: 32)
            writer.write(1, bits: 1)
            writer.write(0, bits: 2)  // nal_hrd、vcl_hrd
            writer.write(0, bits: 1)  // pic_struct_present_flag
            writer.write(0, bits: 1)  // bitstream_restriction_flag
        }
        writer.writeTrailingBits()
        return Data([0x67]) + Data(H264ReorderDeclaration.escaped(writer.bytes))
    }

    /// 原来没有 VUI：加一个只含这组声明的 VUI。
    func testAddsAVUIWhenThereIsNone() throws {
        let sps = synthetic(refs: 1, widthMBs: 20, heightMBs: 15, id: 0, vui: false)
        var reader = RBSPBitReader(nalPayload: sps.dropFirst())
        XCTAssertFalse(try H264ReorderDeclaration.locate(&reader).vuiPresent)
        let rewritten = try added(sps)
        let declared = try restriction(rewritten)
        XCTAssertEqual(declared.reorder, 0)
        XCTAssertEqual(declared.buffering, 1)
        XCTAssertEqual(try H264SPS.parse(rewritten), try H264SPS.parse(sps))
        XCTAssertEqual(try H264SPS.parse(rewritten).width, 320)
    }

    /// 参考帧数写的是 0 时，解码缓冲至少声明 1。
    func testBufferingIsAtLeastOne() throws {
        let rewritten = try added(synthetic(refs: 0, widthMBs: 20, heightMBs: 15, id: 0, vui: true))
        XCTAssertEqual(try restriction(rewritten).buffering, 1)
        let many = try added(synthetic(refs: 16, widthMBs: 20, heightMBs: 15, id: 0, vui: true))
        XCTAssertEqual(try restriction(many).buffering, 16)
    }

    /// 改写后的字节里不会出现起始码：各种取值扫一遍（时间信息那两个 32 位字段专门用来造出成串的 0）。
    func testOutputNeverContainsAStartCode() throws {
        var checked = 0
        for refs in [0, 1, 4, 16] {
            for id in [0, 1, 7, 31] {
                for width in [1, 20, 119, 256] {
                    for ticks in [0, 1, 256, 65536, 1 << 24] {
                        for vui in [false, true] {
                            let sps = synthetic(
                                refs: refs, widthMBs: width, heightMBs: 42, id: id, vui: vui, ticks: ticks)
                            let rewritten = try added(sps)
                            let raw = [UInt8](rewritten)
                            for index in 0..<max(0, raw.count - 2)
                            where raw[index] == 0 && raw[index + 1] == 0 {
                                XCTAssertGreaterThanOrEqual(
                                    raw[index + 2], 3, "连续两个 00 之后不能是 00、01、02：\(Self.hex(rewritten))")
                            }
                            XCTAssertEqual(try restriction(rewritten).reorder, 0)
                            XCTAssertEqual(try H264SPS.parse(rewritten), try H264SPS.parse(sps))
                            checked += 1
                        }
                    }
                }
            }
        }
        XCTAssertEqual(checked, 4 * 4 * 4 * 5 * 2)
    }

    // MARK: 解析不了的

    func testUnparseableParameterSetsThrow() {
        let main = Self.bytes(Self.videoToolboxMain)
        // 不是 SPS、太短、截断在各个位置。
        XCTAssertThrowsError(try H264ReorderDeclaration.addingNoReordering(toSPS: Data([0x68, 1, 2, 3])))
        XCTAssertThrowsError(try H264ReorderDeclaration.addingNoReordering(toSPS: Data([0x67])))
        XCTAssertThrowsError(try H264ReorderDeclaration.addingNoReordering(toSPS: Data()))
        for length in 4..<(main.count - 1) {
            XCTAssertThrowsError(
                try H264ReorderDeclaration.addingNoReordering(toSPS: main.prefix(length)), "截到 \(length) 字节")
        }
    }

    func testRandomBytesNeverCrash() {
        let seed = SeededGenerator.seedForThisRun
        var generator = SeededGenerator(seed: seed)
        for round in 0..<5000 {
            let length = Int.random(in: 0...48, using: &generator)
            var data = Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) })
            if !data.isEmpty, Bool.random(using: &generator) { data[0] = 0x67 }
            if let outcome = try? H264ReorderDeclaration.addingNoReordering(toSPS: data),
                case .added(let rewritten) = outcome
            {
                // 改得动的，改完还得解析得出那组声明。
                var reader = RBSPBitReader(nalPayload: rewritten.dropFirst())
                XCTAssertEqual(
                    try? H264ReorderDeclaration.locate(&reader).restrictionPresent, true,
                    "种子 \(seed) 第 \(round) 份：\(SeededGenerator.hex(data))")
            }
            _ = H264ReorderDeclaration.addingNoReordering(toAnnexB: data)
        }
    }

    // MARK: 整段 Annex-B

    func testRewritesOnlyTheSPSInAnAccessUnit() throws {
        let sps = Self.bytes(Self.videoToolboxMain)
        let pps = Data([0x28, 0xEE, 0x3C, 0x80])
        let slice = Data([0x25, 0x88, 0x84, 0x00, 0x00, 0x03, 0x00, 0x7F, 0xFF])
        // 输入里混着 4 字节和 3 字节的起始码。
        var unit = Data([0, 0, 0, 1]) + sps
        unit += Data([0, 0, 1]) + pps
        unit += Data([0, 0, 0, 1]) + slice
        unit += Data([0, 0, 1]) + slice
        let rewritten = H264ReorderDeclaration.addingNoReordering(toAnnexB: unit)
        let units = try AnnexB.units(in: rewritten)
        XCTAssertEqual(units.count, 4)
        XCTAssertEqual(Self.hex(units[0]), "274d0020898b280ee0ab6001818002ee0000bb82f7be0f844232c0")
        XCTAssertEqual(units[1], pps)
        XCTAssertEqual(units[2], slice)
        XCTAssertEqual(units[3], slice)
        XCTAssertTrue(rewritten.starts(with: [0, 0, 0, 1]))
        // 再来一次：已经带声明，原样返回。
        XCTAssertEqual(H264ReorderDeclaration.addingNoReordering(toAnnexB: rewritten), rewritten)
    }

    /// 没有 SPS、SPS 已带声明、SPS 坏了：逐字节原样返回，不因为改不了而丢东西。
    func testPassesThroughWhatItCannotOrNeedNotChange() {
        let slice = Data([0, 0, 0, 1, 0x21, 0x9A, 0x00, 0x10])
        XCTAssertEqual(H264ReorderDeclaration.addingNoReordering(toAnnexB: slice), slice)
        let declared = Data([0, 0, 1]) + Self.bytes(Self.x264Baseline) + slice
        XCTAssertEqual(H264ReorderDeclaration.addingNoReordering(toAnnexB: declared), declared)
        let broken = Data([0, 0, 0, 1, 0x67, 0x4D, 0x00]) + slice
        XCTAssertEqual(H264ReorderDeclaration.addingNoReordering(toAnnexB: broken), broken)
        XCTAssertEqual(H264ReorderDeclaration.addingNoReordering(toAnnexB: Data()), Data())
        let noStartCode = Data([1, 2, 3, 4, 5])
        XCTAssertEqual(H264ReorderDeclaration.addingNoReordering(toAnnexB: noStartCode), noStartCode)
    }

    /// 仓库里那段带 B 帧的 x264 码流：它的参数集自己声明了要重排几帧，我们一个字节都不动。
    func testLeavesAStreamWithBFramesUntouched() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "fx_b", withExtension: "h264"))
        let stream = try Data(contentsOf: url)
        XCTAssertEqual(H264ReorderDeclaration.addingNoReordering(toAnnexB: stream), stream)
        let plain = try Data(
            contentsOf: try XCTUnwrap(Bundle.module.url(forResource: "fx_nob", withExtension: "h264")))
        XCTAssertEqual(H264ReorderDeclaration.addingNoReordering(toAnnexB: plain), plain)
    }

    // MARK: 读出声明

    /// 期望值是 ffmpeg（trace_headers）对同一批样本读出来的。
    func testReadsTheDeclaredReorderDepth() throws {
        for sample in [Self.videoToolboxMain, Self.videoToolboxBaseline, Self.videoToolboxHigh] {
            let sps = Self.bytes(sample)
            XCTAssertNil(try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: sps), "编码器原样输出里没有声明")
            XCTAssertEqual(try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: try added(sps)), 0)
        }
        XCTAssertEqual(
            try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: Self.bytes(Self.x264Baseline)), 0)

        func firstSPS(_ name: String) throws -> Data {
            let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "h264"))
            let units = try AnnexB.units(in: try Data(contentsOf: url))
            return try XCTUnwrap(units.first { ($0.first ?? 0) & 0x1F == 7 })
        }
        XCTAssertEqual(try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: try firstSPS("fx_b")), 2)
        XCTAssertEqual(try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: try firstSPS("fx_nob")), 0)

        XCTAssertThrowsError(
            try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: Data([0x68, 1, 2, 3])))
        XCTAssertThrowsError(
            try H264ReorderDeclaration.declaredMaxReorderFrames(
                inSPS: Self.bytes(Self.videoToolboxMain).prefix(9)))
    }

    // MARK: 按位写

    func testBitWriterRoundTripsThroughTheReader() throws {
        var writer = H264ReorderDeclaration.BitWriter()
        let values = [0, 1, 2, 3, 4, 7, 8, 15, 16, 255, 256, 1023, 65535]
        for value in values { writer.writeUE(value) }
        writer.write(0b101, bits: 3)
        writer.writeTrailingBits()
        var reader = RBSPBitReader(nalPayload: Data(writer.bytes))
        for value in values { XCTAssertEqual(try reader.ue(), value) }
        XCTAssertEqual(try reader.bits(3), 0b101)
        XCTAssertEqual(try reader.bit(), 1)
    }

    /// 出整份码流用的工具（平时什么都不做）：
    /// `CASTLINK_SPS_IN=<输入.h264> CASTLINK_SPS_OUT=<输出.h264> swift test --filter H264ReorderDeclarationTests/testRewriteAFile`
    /// 用来把真码流整个改写一遍，再拿 ffmpeg 去核对字段和解码结果。
    func testRewriteAFile() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["CASTLINK_SPS_IN"], let output = environment["CASTLINK_SPS_OUT"] else {
            return
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: input))
        try H264ReorderDeclaration.addingNoReordering(toAnnexB: data).write(to: URL(fileURLWithPath: output))
    }
}
