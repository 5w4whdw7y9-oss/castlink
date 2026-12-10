import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 帧流 → 「init 段 + 逐帧片段」的打包状态机。
final class Fmp4StreamPackagerTests: XCTestCase {
    private typealias F = H264Fixtures

    private func packager() -> Fmp4StreamPackager {
        Fmp4StreamPackager(fallbackWidth: 1920, fallbackHeight: 1080, frameDuration: 1500)
    }

    private func kinds(_ outputs: [Fmp4StreamPackager.Output]) -> [String] {
        outputs.map {
            switch $0 {
            case .initSegment(_, let codec, let width, let height): return "init \(codec) \(width)x\(height)"
            case .fragment(_, let keyframe): return keyframe ? "key" : "delta"
            }
        }
    }

    private struct NotAFragment: Error {}

    private func moof(_ output: Fmp4StreamPackager.Output) throws -> Mp4Box {
        guard case .fragment(let data, _) = output else {
            XCTFail("应为片段，实际是 \(kinds([output]))")
            throw NotAFragment()
        }
        return try XCTUnwrap(Mp4Box.parse(data)?.first)
    }

    private func decodeTime(_ output: Fmp4StreamPackager.Output) throws -> UInt64 {
        try XCTUnwrap(try moof(output).find(["traf", "tfdt"])).uint(at: 4, bytes: 8)
    }

    private func sequence(_ output: Fmp4StreamPackager.Output) throws -> UInt64 {
        try XCTUnwrap(try moof(output).find(["mfhd"])).uint(at: 4, bytes: 4)
    }

    func testNothingIsEmittedBeforeAKeyframeWithParameterSets() {
        var packager = packager()
        XCTAssertTrue(packager.push(annexB: F.annexB([F.delta]), keyframe: false).isEmpty, "差分帧起不了解")
        XCTAssertTrue(packager.push(annexB: F.annexB([F.idr]), keyframe: true).isEmpty, "没带参数集的 IDR 也起不了")
        XCTAssertFalse(packager.isStarted)
        XCTAssertTrue(packager.push(annexB: F.annexB([F.delta]), keyframe: false).isEmpty)
    }

    func testFirstKeyframeEmitsInitThenFragment() {
        var packager = packager()
        let outputs = packager.push(annexB: F.keyframe64x48, keyframe: true)
        XCTAssertEqual(kinds(outputs), ["init avc1.42C00A 64x48", "key"], "宽高来自 SPS，而不是协商值 1920x1080")
        XCTAssertTrue(packager.isStarted)
        XCTAssertEqual(kinds(packager.push(annexB: F.annexB([F.delta]), keyframe: false)), ["delta"])
    }

    func testTimelineIsContiguous() throws {
        var packager = packager()
        var fragments: [Fmp4StreamPackager.Output] = []
        fragments += packager.push(annexB: F.keyframe64x48, keyframe: true).dropFirst()
        fragments += packager.push(annexB: F.annexB([F.delta]), keyframe: false)
        fragments += packager.push(annexB: F.annexB([F.delta2]), keyframe: false)
        XCTAssertEqual(try fragments.map(decodeTime), [0, 1500, 3000], "每帧占一个固定时长，首尾相接")
        XCTAssertEqual(try fragments.map(sequence), [1, 2, 3])
    }

    func testPerFrameDurationOverridesDefault() throws {
        var packager = packager()
        var fragments: [Fmp4StreamPackager.Output] = []
        fragments += packager.push(annexB: F.keyframe64x48, keyframe: true).dropFirst()
        fragments += packager.push(annexB: F.annexB([F.delta]), keyframe: false, duration: 90)
        fragments += packager.push(annexB: F.annexB([F.delta2]), keyframe: false, duration: 0)  // 0 → 至少 1 刻度
        fragments += packager.push(annexB: F.annexB([F.delta]), keyframe: false)
        XCTAssertEqual(try fragments.map(decodeTime), [0, 1500, 1590, 1591], "时间线按各帧自己的时长累加")
        let durations = try fragments.map {
            try XCTUnwrap(try moof($0).find(["traf", "trun"])).uint(at: 12, bytes: 4)
        }
        XCTAssertEqual(durations, [1500, 90, 1, 1500])
    }

    func testRepeatedParameterSetsDoNotReemitInit() {
        var packager = packager()
        _ = packager.push(annexB: F.keyframe64x48, keyframe: true)
        XCTAssertEqual(
            kinds(packager.push(annexB: F.keyframe64x48, keyframe: true)), ["key"], "x264 每个 IDR 都重复参数集")
        XCTAssertEqual(
            kinds(packager.push(annexB: F.annexB([F.idr]), keyframe: true)), ["key"], "不带参数集的 IDR 沿用")
    }

    func testChangedParameterSetsEmitNewInitWithContinuousTimeline() throws {
        var packager = packager()
        _ = packager.push(annexB: F.keyframe64x48, keyframe: true)
        _ = packager.push(annexB: F.annexB([F.delta]), keyframe: false)
        // 分辨率切换：新的 SPS/PPS 随关键帧到来。
        let switched = packager.push(annexB: F.keyframe720p, keyframe: true)
        XCTAssertEqual(kinds(switched), ["init avc1.64001F 1280x720", "key"])
        XCTAssertEqual(try decodeTime(switched[1]), 3000, "换 init 段后时间线接着走，不回零")
        XCTAssertEqual(try sequence(switched[1]), 3)
    }

    func testParameterSetChangeOnDeltaFrameIsIgnored() {
        var packager = packager()
        _ = packager.push(annexB: F.keyframe64x48, keyframe: true)
        // 只有关键帧才能换 init 段（解码器要从同步点重新起）。
        let outputs = packager.push(
            annexB: F.annexB([F.sps720pHigh, F.pps720pHigh, F.delta]), keyframe: false)
        XCTAssertEqual(kinds(outputs), ["delta"])
    }

    func testParameterSetOnlyFrameProducesNoFragment() {
        var packager = packager()
        // CarPlay 的配置记录：只有参数集。标成 keyframe 也只会（至多）产出 init 段，不产出片段。
        XCTAssertEqual(
            kinds(packager.push(annexB: F.annexB([F.sps64x48, F.pps64x48]), keyframe: true)),
            ["init avc1.42C00A 64x48"])
        XCTAssertEqual(kinds(packager.push(annexB: F.annexB([F.idr]), keyframe: true)), ["key"])
    }

    func testMalformedInputIsDropped() {
        var packager = packager()
        _ = packager.push(annexB: F.keyframe64x48, keyframe: true)
        XCTAssertTrue(packager.push(annexB: Data([0xDE, 0xAD]), keyframe: false).isEmpty)
        XCTAssertEqual(
            kinds(packager.push(annexB: F.annexB([F.delta]), keyframe: false)), ["delta"], "坏帧不影响后续")
    }

    func testFragmentPayloadIsTheStrippedSample() throws {
        var packager = packager()
        let outputs = packager.push(
            annexB: F.annexB([F.aud, F.sps64x48, F.pps64x48, F.sei, F.idr]), keyframe: true)
        guard case .fragment(let data, _) = try XCTUnwrap(outputs.last) else { return XCTFail("应有片段") }
        let mdat = try XCTUnwrap(Mp4Box.parse(data)?.last)
        XCTAssertEqual(mdat.type, "mdat")
        XCTAssertEqual(mdat.payload, Data([0, 0, 0, 5]) + F.sei + Data([0, 0, 0, 5]) + F.idr)
    }
}
