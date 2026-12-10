import CastLinkCore
import Foundation
import VideoFraming
import XCTest

/// `VideoFraming` 全入口乱字节、变异与改写往返不变式模糊测试。
/// 覆盖：`H264SPS`、`HEVCSPS`、`HEVCConfigurationRecord`、`H264ColourDescription`、
/// `H264ReorderDeclaration`、`H264StreamDeclarations`、`H264SliceKind`、`NALInspector`、
/// `ParameterSetCache`、`H264AccessUnitSplitter`、`HEVCAccessUnitSplitter` 与 `AnnexB`。
/// 默认跑轻量一组（< 0.5 秒）；设 `CASTLINK_FUZZ_ITERS=30000` 与 `CASTLINK_FUZZ_SEED` 可拉长重放。
final class VideoFramingFuzzTests: XCTestCase {
    private static func iterations(defaultCount: Int) -> Int {
        guard let raw = ProcessInfo.processInfo.environment["CASTLINK_FUZZ_ITERS"],
            let n = Int(raw), n > 0
        else { return defaultCount }
        return n
    }

    private func nonZeroSlice(_ data: Data, prefixLen: Int = 9) -> Data {
        var padded = Data(repeating: 0xAA, count: prefixLen)
        padded.append(data)
        padded.append(Data(repeating: 0x55, count: 4))
        return padded[prefixLen..<(prefixLen + data.count)]
    }

    private func randomBytes(count: Int, rng: inout SeededGenerator) -> Data {
        var out = Data(count: count)
        for i in 0..<count { out[i] = UInt8.random(in: 0...255, using: &rng) }
        return out
    }

    private func mutate(_ seed: Data, rng: inout SeededGenerator) -> Data {
        var bytes = [UInt8](seed)
        guard !bytes.isEmpty else { return seed }
        switch Int.random(in: 0..<6, using: &rng) {
        case 0:  // 翻 1~3 位
            for _ in 0..<Int.random(in: 1...3, using: &rng) {
                let idx = Int.random(in: 0..<bytes.count, using: &rng)
                bytes[idx] ^= UInt8(1 << Int.random(in: 0..<8, using: &rng))
            }
        case 1:  // 截断
            bytes = Array(bytes.prefix(Int.random(in: 0..<bytes.count, using: &rng)))
        case 2:  // 插入防竞争字节 00 00 03 或起始码 00 00 01
            let idx = Int.random(in: 0...bytes.count, using: &rng)
            let inject: [UInt8] = Bool.random(using: &rng) ? [0, 0, 3] : [0, 0, 0, 1]
            bytes.insert(contentsOf: inject, at: idx)
        case 3:  // 尾部追加随机字节
            bytes.append(
                contentsOf: (0..<Int.random(in: 1...16, using: &rng)).map { _ in
                    UInt8.random(in: 0...255, using: &rng)
                })
        case 4:  // 拼接两份
            bytes.append(contentsOf: seed)
        default:  // 随机覆写 1~4 字节
            for _ in 0..<Int.random(in: 1...min(4, bytes.count), using: &rng) {
                bytes[Int.random(in: 0..<bytes.count, using: &rng)] = UInt8.random(
                    in: 0...255, using: &rng)
            }
        }
        return Data(bytes)
    }

    // 真实合法种子：H.264 1280×720 High Profile SPS（无 VUI）与 HEVC Main Profile 1280×720 SPS。
    private let validH264SPS = Data([
        0x67, 0x64, 0x00, 0x1F, 0xAC, 0xD9, 0x40, 0x50,
        0x05, 0xBB, 0x01, 0x10, 0x00, 0x00, 0x03, 0x00,
        0x10, 0x00, 0x00, 0x03, 0x03, 0xC0, 0xF1, 0x83,
        0x19, 0x60,
    ])
    private let validH264BaselineSPS = Data([
        0x67, 0x42, 0xE0, 0x1E, 0xDA, 0x02, 0x80, 0x2D, 0x88,
    ])
    private let validHEVCVPS = Data([
        0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60,
        0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00, 0x03,
        0x00, 0x00, 0x03, 0x00, 0x5D, 0x95, 0x98, 0x09,
    ])
    private let validHEVCSPS = Data([
        0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03,
        0x00, 0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03,
        0x00, 0x5D, 0xA0, 0x02, 0x80, 0x80, 0x2D, 0x16,
        0x59, 0x59, 0xA4, 0x93, 0x2B, 0xC0, 0x5A, 0x80,
        0x80, 0x80, 0x82,
    ])
    private let validHEVCPPS = Data([0x44, 0x01, 0xC1, 0x72, 0xB4, 0x62, 0x40])

    func testEmptyAndBoundaryInputsNeverCrash() throws {
        let empty = Data()
        let emptySlice = nonZeroSlice(empty)
        for data in [empty, emptySlice, Data([0x67]), Data([0x42, 0x01])] {
            XCTAssertThrowsError(try H264SPS.parse(data))
            XCTAssertThrowsError(try HEVCSPS.parse(data))
            XCTAssertThrowsError(try H264ColourDescription.declared(inSPS: data))
            XCTAssertThrowsError(try H264ColourDescription.adding(.bt601Matrix, toSPS: data))
            XCTAssertThrowsError(try H264ReorderDeclaration.addingNoReordering(toSPS: data))
            XCTAssertThrowsError(try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: data))
            XCTAssertNil(H264SliceKind.of(data))
            XCTAssertEqual(
                H264StreamDeclarations.declaring(inSPS: data, noReordering: true, colour: .bt601Matrix), data)
            XCTAssertEqual(H264ReorderDeclaration.addingNoReordering(toAnnexB: data), data)
            XCTAssertTrue(HEVCAccessUnitSplitter.split(data).isEmpty)
        }
        XCTAssertNil(HEVCConfigurationRecord.build(parameterSets: []))

        // 非零 startIndex 切片对合法 H.264 / HEVC SPS 必须正常解析。
        let parsed264 = try H264SPS.parse(nonZeroSlice(validH264SPS, prefixLen: 11))
        XCTAssertGreaterThan(parsed264.width, 0)
        XCTAssertGreaterThan(parsed264.height, 0)
        let parsed265 = try HEVCSPS.parse(nonZeroSlice(validHEVCSPS, prefixLen: 13))
        XCTAssertGreaterThan(parsed265.width, 0)
        XCTAssertGreaterThan(parsed265.height, 0)
        XCTAssertFalse(parsed265.codecString().isEmpty)
        let hvcc = HEVCConfigurationRecord.build(
            parameterSets: [
                nonZeroSlice(validHEVCVPS), nonZeroSlice(validHEVCSPS), nonZeroSlice(validHEVCPPS),
            ])
        XCTAssertNotNil(hvcc)
    }

    func testFuzzH264AndHEVCSPSParsingAndRewritingInvariants() throws {
        var rng = SeededGenerator(seed: SeededGenerator.seedForThisRun)
        let iters = Self.iterations(defaultCount: 1000)

        for i in 0..<iters {
            let h264Cand: Data
            let hevcCand: Data
            switch i % 4 {
            case 0:  // 纯随机但带合法 SPS 头字节（强迫深入 RBSP 位解码路径）
                var d = Data([0x67])
                d.append(randomBytes(count: Int.random(in: 0...96, using: &rng), rng: &rng))
                h264Cand = d
                var h = Data([0x42, 0x01])
                h.append(randomBytes(count: Int.random(in: 0...96, using: &rng), rng: &rng))
                hevcCand = h
            case 1:  // 合法 H.264 / HEVC SPS 变异
                h264Cand = mutate(i % 2 == 0 ? validH264SPS : validH264BaselineSPS, rng: &rng)
                hevcCand = mutate(validHEVCSPS, rng: &rng)
            case 2:  // 完全随机字节（含任意 NAL 类型）
                h264Cand = randomBytes(count: Int.random(in: 0...128, using: &rng), rng: &rng)
                hevcCand = randomBytes(count: Int.random(in: 0...128, using: &rng), rng: &rng)
            default:  // 高密度 0x00 / 0x03（测防竞争字节边界与 Exp-Golomb 前导零上限）
                let len = Int.random(in: 4...48, using: &rng)
                var d = Data([0x67])
                var h = Data([0x42, 0x01])
                let alphabet: [UInt8] = [0x00, 0x01, 0x02, 0x03, 0x80, 0xFF]
                for _ in 0..<len {
                    d.append(alphabet[Int.random(in: 0..<alphabet.count, using: &rng)])
                    h.append(alphabet[Int.random(in: 0..<alphabet.count, using: &rng)])
                }
                h264Cand = d
                hevcCand = h
            }

            let h264Input = (i % 2 == 0) ? h264Cand : nonZeroSlice(h264Cand, prefixLen: (i % 13) + 1)
            let hevcInput = (i % 2 == 0) ? hevcCand : nonZeroSlice(hevcCand, prefixLen: (i % 11) + 1)

            let parsedBefore = try? H264SPS.parse(h264Input)
            _ = try? H264ColourDescription.declared(inSPS: h264Input)
            _ = try? H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: h264Input)
            _ = H264SliceKind.of(h264Input)

            // 差量不变式：改写成功的 H.264 SPS 必须仍能被 H264SPS.parse 正常解析且尺寸不变。
            if case .added(let rewritten)? = try? H264ReorderDeclaration.addingNoReordering(toSPS: h264Input)
            {
                if let before = parsedBefore {
                    let after = try H264SPS.parse(rewritten)
                    XCTAssertEqual(after.width, before.width)
                    XCTAssertEqual(after.height, before.height)
                    XCTAssertEqual(after.profileIDC, before.profileIDC)
                    XCTAssertEqual(after.levelIDC, before.levelIDC)
                }
                XCTAssertEqual(try? H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: rewritten), 0)
            }
            if case .added(let coloured)? = try? H264ColourDescription.adding(.bt601Matrix, toSPS: h264Input)
            {
                if let before = parsedBefore {
                    let after = try H264SPS.parse(coloured)
                    XCTAssertEqual(after.width, before.width)
                    XCTAssertEqual(after.height, before.height)
                }
                let declared = try? H264ColourDescription.declared(inSPS: coloured)
                XCTAssertEqual(declared?.values, .bt601Matrix)
            }
            _ = H264StreamDeclarations.declaring(
                inSPS: h264Input, noReordering: true, colour: .bt601Matrix)

            if let hevc = try? HEVCSPS.parse(hevcInput) {
                XCTAssertGreaterThan(hevc.width, 0)
                XCTAssertGreaterThan(hevc.height, 0)
                XCTAssertFalse(hevc.codecString().isEmpty)
            }
            _ = HEVCConfigurationRecord.build(parameterSets: [validHEVCVPS, hevcInput, validHEVCPPS])
        }
    }

    func testFuzzSplittersInspectorAndCacheNeverCrash() {
        var rng = SeededGenerator(seed: SeededGenerator.seedForThisRun)
        let iters = Self.iterations(defaultCount: 800)

        let seedH264Stream =
            Data([0, 0, 0, 1]) + validH264SPS
            + Data([0, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80])
            + Data([0, 0, 0, 1, 0x65, 0x88, 0x84, 0x01, 0xAA])
            + Data([0, 0, 1, 0x41, 0x9A, 0x02, 0xBB])
        let seedHEVCStream =
            Data([0, 0, 0, 1]) + validHEVCVPS
            + Data([0, 0, 0, 1]) + validHEVCSPS
            + Data([0, 0, 0, 1]) + validHEVCPPS
            + Data([0, 0, 0, 1, 0x26, 0x01, 0xAF, 0x01, 0x02])

        var cache = ParameterSetCache()
        for i in 0..<iters {
            let stream264: Data
            let stream265: Data
            if i % 3 == 0 {
                stream264 = randomBytes(count: Int.random(in: 0...192, using: &rng), rng: &rng)
                stream265 = randomBytes(count: Int.random(in: 0...192, using: &rng), rng: &rng)
            } else {
                stream264 = mutate(seedH264Stream, rng: &rng)
                stream265 = mutate(seedHEVCStream, rng: &rng)
            }

            // 增量碎片喂入 H264AccessUnitSplitter（含非零 startIndex 切片）。
            var splitter = H264AccessUnitSplitter()
            var pos = 0
            while pos < stream264.count {
                let step = Int.random(in: 1...max(1, min(32, stream264.count - pos)), using: &rng)
                let slice = nonZeroSlice(Data(stream264[pos..<(pos + step)]), prefixLen: (pos % 7) + 1)
                _ = splitter.append(slice)
                pos += step
            }
            _ = splitter.finish()

            let s264Slice = (i % 2 == 0) ? stream264 : nonZeroSlice(stream264, prefixLen: 5)
            let s265Slice = (i % 2 == 0) ? stream265 : nonZeroSlice(stream265, prefixLen: 7)

            _ = HEVCAccessUnitSplitter.split(s265Slice)
            _ = H264ReorderDeclaration.addingNoReordering(toAnnexB: s264Slice)

            if let summary264 = try? NALInspector.summarize(s264Slice, codec: .h264) {
                cache.observe(summary264.parameterSets, codec: .h264)
            }
            if let summary265 = try? NALInspector.summarize(s265Slice, codec: .h265) {
                cache.observe(summary265.parameterSets, codec: .h265)
            }
        }
    }
}
