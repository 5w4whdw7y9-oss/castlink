import CastLinkCore
import Foundation
import XCTest

@testable import VideoFraming

/// H.264 SPS 解析：向量全部是 x264（ffmpeg libx264）真实产出的 SPS，期望值取自 ffprobe 对同一码流的读数。
final class H264SPSTests: XCTestCase {
    private struct Vector {
        let name: String
        let hex: String
        let profile: UInt8
        let level: UInt8
        let chroma: Int
        let depth: Int
        let width: Int
        let height: Int
        var progressive = true
    }

    private let vectors: [Vector] = [
        Vector(
            name: "1080p High", hex: "67640028acb200f0044fcb8088000003000800000301e078c19240",
            profile: 100, level: 40, chroma: 1, depth: 8, width: 1920, height: 1080),
        Vector(
            name: "720p Main", hex: "674d401fd9005005bb0110000003001000000303c0f1832480",
            profile: 77, level: 31, chroma: 1, depth: 8, width: 1280, height: 720),
        Vector(
            name: "854x480 Baseline（宽高都要裁剪）", hex: "6742c01fd900d83de6f0110000030001000003003c0f183248",
            profile: 66, level: 31, chroma: 1, depth: 8, width: 854, height: 480),
        Vector(
            name: "640x360 High", hex: "6764001eacb201405ff2e022000003000200000300781e2c5c90",
            profile: 100, level: 30, chroma: 1, depth: 8, width: 640, height: 360),
        Vector(
            name: "1920x720 宽屏车机", hex: "67640028acb200f00b760220000003002000000781e30649",
            profile: 100, level: 40, chroma: 1, depth: 8, width: 1920, height: 720),
        Vector(
            name: "1366x768（宽裁剪）", hex: "67640020acb200ac0c3cde0220000003002000000781e30649",
            profile: 100, level: 32, chroma: 1, depth: 8, width: 1366, height: 768),
        Vector(
            name: "1080x1920 竖屏", hex: "67640028acb20088078f2f8088000003000800000301e078c19240",
            profile: 100, level: 40, chroma: 1, depth: 8, width: 1080, height: 1920),
        Vector(
            name: "64x48 极小", hex: "6742c00ad9047b0110000003001000000303c0f1226480",
            profile: 66, level: 10, chroma: 1, depth: 8, width: 64, height: 48),
        Vector(
            name: "High 4:2:2", hex: "677a001fbcb200a00b760220000003002000000781e30649",
            profile: 122, level: 31, chroma: 2, depth: 8, width: 1280, height: 720),
        Vector(
            name: "High 4:4:4", hex: "67f4001e919640280f6c0440000003004000000f03c58b92",
            profile: 244, level: 30, chroma: 3, depth: 8, width: 640, height: 480),
        Vector(
            name: "High 10（10 bit）", hex: "676e001fa6cb200a00b76022000003000200000300781e306490",
            profile: 110, level: 31, chroma: 1, depth: 10, width: 1280, height: 720),
        Vector(
            name: "隔行 720x576（高度按两场计）", hex: "6764001face402d0936022000003000200000300783e2c5c90",
            profile: 100, level: 31, chroma: 1, depth: 8, width: 720, height: 576, progressive: false),
        Vector(
            name: "带 B 帧（POC 类型 0）", hex: "6764001facd9405005bb0110000003001000000303c0f1831960",
            profile: 100, level: 31, chroma: 1, depth: 8, width: 1280, height: 720),
        Vector(
            name: "AVC-Intra 100（SPS 内带缩放矩阵，4:2:2 10 bit）",
            hex: "677a1029b6d420223319c6632321011198ce331918210256b93d7d7e4fe33f11f19e08b88c5443c0"
                + "780227e270110000030001000003003284",
            profile: 122, level: 41, chroma: 2, depth: 10, width: 1920, height: 1080),
    ]

    private func data(_ hex: String) -> Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    func testParsesRealEncoderParameterSets() throws {
        for vector in vectors {
            let sps = try H264SPS.parse(data(vector.hex))
            XCTAssertEqual(sps.profileIDC, vector.profile, vector.name)
            XCTAssertEqual(sps.levelIDC, vector.level, vector.name)
            XCTAssertEqual(sps.chromaFormatIDC, vector.chroma, vector.name)
            XCTAssertEqual(sps.bitDepthLuma, vector.depth, vector.name)
            XCTAssertEqual(sps.bitDepthChroma, vector.depth, vector.name)
            XCTAssertEqual(sps.width, vector.width, vector.name)
            XCTAssertEqual(sps.height, vector.height, vector.name)
            XCTAssertEqual(sps.frameMBsOnly, vector.progressive, vector.name)
        }
    }

    /// 显示顺序的编码方式和参考帧数（期望值由另写的一份参照实现算出）：苹果硬件编码器的是 0 和 4，
    /// x264 不出 B 帧时是 2 和 1。
    func testPictureOrderCountTypeAndReferenceFrames() throws {
        let apple = try H264SPS.parse(data("274d0020898b280ee0ab6001818002ee0000bb82f7be0a"))
        XCTAssertEqual(apple.pictureOrderCountType, 0)
        XCTAssertEqual(apple.maxReferenceFrames, 4)
        let appleHigh = try H264SPS.parse(data("27640020ac1316501dc156c003030005dc00017705ef7c14"))
        XCTAssertEqual(appleHigh.pictureOrderCountType, 0)
        XCTAssertEqual(appleHigh.maxReferenceFrames, 4)
        let x264 = try H264SPS.parse(data("6742c020da01dc156840000003004000000f03c60ca8"))
        XCTAssertEqual(x264.pictureOrderCountType, 2)
        XCTAssertEqual(x264.maxReferenceFrames, 1)
    }

    func testRejectsOtherNALTypes() {
        XCTAssertThrowsError(try H264SPS.parse(data("68ebc3cb22c0")), "PPS 不是 SPS")
        XCTAssertThrowsError(try H264SPS.parse(Data()))
        XCTAssertThrowsError(try H264SPS.parse(data("6764")))
    }

    /// 任意截断只允许抛错或给出结果，绝不越界崩溃。
    func testTruncationNeverCrashes() {
        for vector in vectors {
            let full = data(vector.hex)
            for length in 0..<full.count {
                _ = try? H264SPS.parse(Data(full.prefix(length)))
            }
        }
    }

    func testRandomMutationNeverCrashes() {
        let seed = SeededGenerator.seedForThisRun
        var generator = SeededGenerator(seed: seed)
        for vector in vectors {
            let full = data(vector.hex)
            for round in 0..<200 {
                var mutated = full
                for _ in 0..<3 {
                    let at = Int.random(in: 1..<mutated.count, using: &generator)
                    mutated[at] = UInt8.random(in: 0...255, using: &generator)
                }
                if let sps = try? H264SPS.parse(mutated) {
                    let input = "种子 \(seed) 第 \(round) 份：\(SeededGenerator.hex(mutated))"
                    XCTAssertGreaterThan(sps.width, 0, input)
                    XCTAssertGreaterThan(sps.height, 0, input)
                }
            }
        }
    }

    func testBitReaderStripsEmulationPrevention() throws {
        // 00 00 03 01 → RBSP 00 00 01；随后的 03 不在两个零之后，原样保留。
        var reader = RBSPBitReader(nalPayload: Data([0x00, 0x00, 0x03, 0x01, 0x03]))
        XCTAssertEqual(try reader.bits(8), 0x00)
        XCTAssertEqual(try reader.bits(8), 0x00)
        XCTAssertEqual(try reader.bits(8), 0x01)
        XCTAssertEqual(try reader.bits(8), 0x03)
        XCTAssertThrowsError(try reader.bit(), "读完即越界")
    }

    func testExpGolomb() throws {
        // ue: 1→0, 010→1, 011→2, 00100→3；se: 1→0, 010→+1, 011→-1, 00100→+2
        var unsigned = RBSPBitReader(nalPayload: Data([0b1010_0110, 0b0100_0000]))
        XCTAssertEqual(try unsigned.ue(), 0)
        XCTAssertEqual(try unsigned.ue(), 1)
        XCTAssertEqual(try unsigned.ue(), 2)
        XCTAssertEqual(try unsigned.ue(), 3)
        var signed = RBSPBitReader(nalPayload: Data([0b1010_0110, 0b0100_0000]))
        XCTAssertEqual(try signed.se(), 0)
        XCTAssertEqual(try signed.se(), 1)
        XCTAssertEqual(try signed.se(), -1)
        XCTAssertEqual(try signed.se(), 2)
    }
}
