import CastLinkCore
import Foundation
import XCTest

@testable import VideoFraming

/// 基本流 → 访问单元切分。夹具是 x264 真实码流，期望值取自 ffprobe / ffmpeg `trace_headers`：
/// - `fx_nob.h264`：64x48，5 帧 I P P I P（无 B 帧，每帧 1 切片）。
/// - `fx_b.h264`：64x48，6 帧，解码序 I P B B P B（每帧 2 切片，`first_mb_in_slice` = 0 / 8）。
final class H264AccessUnitSplitterTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "h264"))
        return try Data(contentsOf: url)
    }

    private func split(_ data: Data, chunk: Int) -> [H264AccessUnitSplitter.AccessUnit] {
        var splitter = H264AccessUnitSplitter()
        var units: [H264AccessUnitSplitter.AccessUnit] = []
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + chunk)
            units += splitter.append(Data(data[offset..<end]))
            offset = end
        }
        units += splitter.finish()
        return units
    }

    func testSplitsStreamWithoutBFrames() throws {
        let stream = try fixture("fx_nob")
        let units = split(stream, chunk: stream.count)
        XCTAssertEqual(units.map(\.isKeyframe), [true, false, false, true, false], "ffprobe: I P P I P")
        XCTAssertEqual(units.map(\.hasBSlice), [false, false, false, false, false])
        // ffprobe 的包长：1493 / 10 / 10 / 904 / 36；x264 对非首 NAL 用 3 字节起始码，
        // 这里统一成 4 字节，所以首帧多 2（SEI、IDR）、第四帧多 1（IDR）。
        XCTAssertEqual(units.map(\.annexB.count), [1495, 10, 10, 905, 36])
        let types = try units.map { try AnnexB.units(in: $0.annexB).map { $0[$0.startIndex] & 0x1F } }
        XCTAssertEqual(types, [[7, 8, 6, 5], [1], [1], [7, 8, 5], [1]])
    }

    func testSplitsMultiSliceStreamAndFlagsBFrames() throws {
        let stream = try fixture("fx_b")
        let units = split(stream, chunk: stream.count)
        XCTAssertEqual(units.count, 6, "两个切片属于同一帧，不能切成两帧")
        XCTAssertEqual(units.map(\.isKeyframe), [true, false, false, false, false, false])
        XCTAssertEqual(
            units.map(\.hasBSlice), [false, false, true, true, false, true],
            "trace_headers 的 slice_type：7,5,6,6,5,6（%5==1 为 B）")
        let types = try units.map { try AnnexB.units(in: $0.annexB).map { $0[$0.startIndex] & 0x1F } }
        XCTAssertEqual(types, [[7, 8, 6, 5, 5], [1, 1], [1, 1], [1, 1], [1, 1], [1, 1]])
    }

    /// 切出来的 NAL 内容与原码流逐字节一致（不丢、不多、不改）。
    func testPreservesEveryNALByte() throws {
        for name in ["fx_nob", "fx_b"] {
            let stream = try fixture(name)
            let original = try AnnexB.units(in: stream)
            let rebuilt = try split(stream, chunk: stream.count).flatMap { try AnnexB.units(in: $0.annexB) }
            XCTAssertEqual(rebuilt, original, name)
        }
    }

    /// 增量喂入：无论网络/管道怎么切块（含把起始码劈开），结果都与一次喂完相同。
    func testChunkingDoesNotChangeResult() throws {
        for name in ["fx_nob", "fx_b"] {
            let stream = try fixture(name)
            let whole = split(stream, chunk: stream.count)
            for chunk in [1, 2, 3, 4, 5, 7, 13, 64, 511, 1024] {
                XCTAssertEqual(split(stream, chunk: chunk), whole, "\(name) 每块 \(chunk) 字节")
            }
        }
    }

    /// 实时管道的固有滞后：一帧要等下一帧的首个 NAL 到了才确认结束。
    func testFrameIsEmittedOnlyWhenNextFrameStarts() throws {
        let sc = Data([0, 0, 0, 1])
        let idr = Data([0x65, 0x88, 0x84, 0x21])
        let slice = Data([0x41, 0x9A, 0x38, 0x11])
        var splitter = H264AccessUnitSplitter()
        XCTAssertTrue(splitter.append(sc + idr).isEmpty, "只有一帧时还不知道它结束没有")
        XCTAssertTrue(splitter.append(sc + slice).isEmpty, "下一帧的 NAL 还没读完整")
        let emitted = splitter.append(sc)
        XCTAssertEqual(emitted.count, 1, "见到下一帧首 NAL 的结束边界才吐出前一帧")
        XCTAssertEqual(emitted.first?.annexB, sc + idr)
        XCTAssertTrue(emitted.first?.isKeyframe ?? false)
        XCTAssertEqual(splitter.finish().map(\.annexB), [sc + slice])
    }

    func testLeadingGarbageAndTrailingZerosAreIgnored() throws {
        let idr = Data([0x65, 0x88, 0x84, 0x21])
        var splitter = H264AccessUnitSplitter()
        var units = splitter.append(Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00]))
        units += splitter.append(Data([0, 0, 1]) + idr + Data([0, 0, 0]))
        units += splitter.finish()
        XCTAssertEqual(units.map(\.annexB), [Data([0, 0, 0, 1]) + idr])
    }

    func testParameterSetsOnlyStreamYieldsNoFrame() {
        var splitter = H264AccessUnitSplitter()
        var units = splitter.append(Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xCB]))
        units += splitter.finish()
        XCTAssertTrue(units.isEmpty, "没有切片就没有帧")
    }

    func testRandomBytesNeverCrash() {
        // 只验「不崩」：种子固定，真崩了每一遍都崩在同一份输入上。
        var generator = SeededGenerator(seed: SeededGenerator.seedForThisRun)
        for _ in 0..<200 {
            let length = Int.random(in: 0...600, using: &generator)
            // 偏向 0/1，让随机数据里真的出现起始码。
            let bytes = (0..<length).map { _ in UInt8.random(in: 0...3, using: &generator) }
            var splitter = H264AccessUnitSplitter()
            _ = splitter.append(Data(bytes))
            _ = splitter.finish()
        }
    }
}
