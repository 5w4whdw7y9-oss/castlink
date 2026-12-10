import CastLinkCore
import Foundation
import XCTest

@testable import VideoFraming

/// NAL 归类 + 参数集缓存。H.264/HEVC 的 NAL 头字节取自 x264/x265 真实码流。
final class NALInspectorTests: XCTestCase {
    private let sc = Data([0, 0, 0, 1])

    // x264 真实 NAL 头：SPS 0x67、PPS 0x68、SEI 0x06、IDR 0x65、非 IDR 切片 0x41。
    private let sps = Data([0x67, 0x42, 0xC0, 0x0A, 0xD9])
    private let pps = Data([0x68, 0xCB, 0x83, 0xCB, 0x20])
    private let sei = Data([0x06, 0x05, 0xFF])
    private let idr = Data([0x65, 0x88, 0x84])
    private let slice = Data([0x41, 0x9A, 0x38])

    // x265 真实 NAL 头：VPS 0x40 0x01、SPS 0x42 0x01、PPS 0x44 0x01、SEI 0x4E 0x01、
    // IDR_N_LP 0x28 0x01（类型 20）、CRA 0x2A 0x01（类型 21）、TRAIL_R 0x02 0x01（类型 1）。
    private let hevcVPS = Data([0x40, 0x01, 0x0C, 0x01])
    private let hevcSPS = Data([0x42, 0x01, 0x01, 0x01])
    private let hevcPPS = Data([0x44, 0x01, 0xC1, 0x73])
    private let hevcSEI = Data([0x4E, 0x01, 0x05])
    private let hevcIDR = Data([0x28, 0x01, 0xAF, 0x08])
    private let hevcCRA = Data([0x2A, 0x01, 0xAC, 0x08])
    private let hevcTrail = Data([0x02, 0x01, 0xD0, 0x09])

    private func annexB(_ units: [Data]) -> Data { units.reduce(Data()) { $0 + sc + $1 } }

    func testH264KeyframeWithParameterSets() throws {
        let summary = try NALInspector.summarize(annexB([sps, pps, sei, idr]), codec: .h264)
        XCTAssertEqual(summary.parameterSets, [sps, pps])
        XCTAssertEqual(summary.others, [sei, idr])
        XCTAssertTrue(summary.hasVCL)
        XCTAssertTrue(summary.isRandomAccess)
    }

    func testH264DeltaAndParameterOnlyFrames() throws {
        let delta = try NALInspector.summarize(annexB([slice]), codec: .h264)
        XCTAssertTrue(delta.hasVCL)
        XCTAssertFalse(delta.isRandomAccess)
        XCTAssertTrue(delta.parameterSets.isEmpty)

        // CarPlay 的配置记录：只有参数集、没有切片。
        let config = try NALInspector.summarize(annexB([sps, pps]), codec: .h264)
        XCTAssertFalse(config.hasVCL, "纯参数集不是可显示的帧")
        XCTAssertFalse(config.isRandomAccess)
        XCTAssertEqual(config.parameterSets, [sps, pps])
    }

    func testHEVCClassification() throws {
        let key = try NALInspector.summarize(
            annexB([hevcVPS, hevcSPS, hevcPPS, hevcSEI, hevcIDR]), codec: .h265)
        XCTAssertEqual(key.parameterSets, [hevcVPS, hevcSPS, hevcPPS])
        XCTAssertEqual(key.others, [hevcSEI, hevcIDR])
        XCTAssertTrue(key.isRandomAccess)

        let cra = try NALInspector.summarize(annexB([hevcCRA]), codec: .h265)
        XCTAssertTrue(cra.isRandomAccess, "CRA 也是随机接入点（ffprobe 对它报 key_frame=1）")

        let trail = try NALInspector.summarize(annexB([hevcTrail]), codec: .h265)
        XCTAssertTrue(trail.hasVCL)
        XCTAssertFalse(trail.isRandomAccess)
    }

    /// 同样的字节按错的编码标准归类会得到不同结论——归类必须带 codec。
    func testClassificationIsCodecSpecific() {
        XCTAssertEqual(NALInspector.parameterSetRank(hevcVPS, codec: .h265), 0)
        XCTAssertNil(NALInspector.parameterSetRank(hevcVPS, codec: .h264))
        XCTAssertEqual(NALInspector.parameterSetRank(sps, codec: .h264), 0)
        XCTAssertEqual(NALInspector.parameterSetRank(pps, codec: .h264), 1)
    }

    func testMalformedAnnexBThrows() {
        XCTAssertThrowsError(try NALInspector.summarize(Data([0x65, 0x88]), codec: .h264))
    }

    func testRebuildAnnexBUsesFourByteStartCodes() throws {
        let rebuilt = NALInspector.annexB([sps, idr])
        XCTAssertEqual(rebuilt, sc + sps + sc + idr)
        XCTAssertEqual(try AnnexB.units(in: rebuilt), [sps, idr])
    }

    // MARK: - 参数集缓存

    func testCacheCollectsAcrossFrames() {
        var cache = ParameterSetCache()
        XCTAssertFalse(cache.isComplete)
        cache.observe([sps], codec: .h264)
        XCTAssertFalse(cache.isComplete, "只有 SPS 还不够起解")
        cache.observe([pps], codec: .h264)
        XCTAssertTrue(cache.isComplete)
        XCTAssertEqual(cache.units, [sps, pps])
    }

    func testCacheReplacesByRankAndKeepsCanonicalOrder() {
        var cache = ParameterSetCache()
        cache.observe([pps, sps], codec: .h264)  // 乱序进，规范序出
        XCTAssertEqual(cache.units, [sps, pps])

        let newSPS = Data([0x67, 0x64, 0x00, 0x28, 0xAC])
        cache.observe([newSPS], codec: .h264)  // 分辨率切换：SPS 换新，PPS 保留
        XCTAssertEqual(cache.units, [newSPS, pps])

        cache.observe([], codec: .h264)  // 没带参数集的帧不清缓存
        XCTAssertEqual(cache.units, [newSPS, pps])
    }

    func testCacheResetsOnCodecChange() {
        var cache = ParameterSetCache()
        cache.observe([sps, pps], codec: .h264)
        cache.observe([hevcVPS, hevcSPS], codec: .h265)
        XCTAssertEqual(cache.codec, .h265)
        XCTAssertFalse(cache.isComplete, "HEVC 还缺 PPS；H.264 的旧参数集不能混进来")
        XCTAssertEqual(cache.units, [hevcVPS, hevcSPS])
        cache.observe([hevcPPS], codec: .h265)
        XCTAssertTrue(cache.isComplete)
    }

    func testCompletenessOfAGivenSet() {
        XCTAssertTrue(ParameterSetCache.isComplete([sps, pps], codec: .h264))
        XCTAssertFalse(ParameterSetCache.isComplete([sps], codec: .h264))
        XCTAssertFalse(ParameterSetCache.isComplete([hevcSPS, hevcPPS], codec: .h265), "缺 VPS")
        XCTAssertTrue(ParameterSetCache.isComplete([hevcVPS, hevcSPS, hevcPPS], codec: .h265))
    }
}
