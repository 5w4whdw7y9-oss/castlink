import CastLinkCore
import CastLinkPorts
import Foundation
import VideoFraming
import XCTest

@testable import BrowserReceiver

/// H.265 的 MSE 回退：fMP4 复用（hvc1 + hvcC）、流式打包、会话下发。
/// 参数集与 hvcC 真值取自 ffmpeg 8 + libx265 编出的 320x240 Main 档码流；切片是占位字节
/// （这一层只看 NAL 类型，不解码）。复用产物经 ffprobe 识别、
/// ffmpeg 解码后逐帧 MD5 与原始码流一致。
final class Fmp4HEVCTests: XCTestCase {
    private static func bytes(_ hex: String) -> Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return out
    }

    private static let vps = bytes("40010c01ffff01600000030090000003000003003c928090")
    private static let sps = bytes(
        "42010101600000030090000003000003003ca00a080f16592a4932bc05a020000003002000000303c1")
    private static let pps = bytes("4401c172b46240")
    private static let ffmpegHvcC = bytes(
        "0101600000009000000000003cf000fcfdf8f800000f03a00001001840010c01ffff01600000030090000003000003003c928090a10001002942010101600000030090000003000003003ca00a080f16592a4932bc05a020000003002000000303c1a2000100074401c172b46240"
    )
    private static let startCode = Data([0, 0, 0, 1])

    /// IDR 切片（NAL 类型 19）与普通参考帧切片（类型 1）；第三字节最高位 = 本帧的第一个切片段。
    private static let idrSlice = Data([0x26, 0x01, 0x80, 0xAA, 0xBB])
    private static let trailSlice = Data([0x02, 0x01, 0x80, 0xCC])
    private static let aud = Data([0x46, 0x01, 0x50])

    private static func annexB(_ units: [Data]) -> Data {
        var out = Data()
        for unit in units {
            out.append(startCode)
            out.append(unit)
        }
        return out
    }

    private static var keyframe: Data { annexB([aud, vps, sps, pps, idrSlice]) }
    private static var delta: Data { annexB([aud, trailSlice]) }

    private func contains(_ haystack: Data, _ needle: Data) -> Bool { haystack.range(of: needle) != nil }

    func testInitSegmentCarriesHvc1EntryAndFFmpegIdenticalHvcC() throws {
        let muxer = try XCTUnwrap(
            Fmp4Muxer(annexBKeyframe: Self.keyframe, codec: .h265, width: 0, height: 0))
        XCTAssertEqual(muxer.codecString, "hvc1.1.6.L60.90")
        XCTAssertEqual(muxer.width, 320)
        XCTAssertEqual(muxer.height, 240)
        XCTAssertEqual(muxer.decoderConfigurationRecord(), Self.ffmpegHvcC, "hvcC 应与 ffmpeg 复用出的逐字节相同")

        let initSegment = muxer.initSegment()
        XCTAssertTrue(contains(initSegment, Data("hvc1".utf8)))
        XCTAssertTrue(contains(initSegment, Data("hvcC".utf8) + Self.ffmpegHvcC))
        XCTAssertFalse(contains(initSegment, Data("avcC".utf8)))
    }

    func testMuxerNeedsVPSSPSAndPPS() {
        let noVPS = Self.annexB([Self.sps, Self.pps, Self.idrSlice])
        XCTAssertNil(Fmp4Muxer(annexBKeyframe: noVPS, codec: .h265, width: 0, height: 0))
        // 同一段字节按 H.264 去认也认不出参数集。
        XCTAssertNil(Fmp4Muxer(annexBKeyframe: Self.keyframe, codec: .h264, width: 0, height: 0))
    }

    func testSampleKeepsSlicesAndDropsParameterSetsAndAUD() throws {
        let sample = try XCTUnwrap(Fmp4Muxer.sample(fromAnnexB: Self.keyframe, codec: .h265))
        XCTAssertEqual(sample, Data([0, 0, 0, 5]) + Self.idrSlice, "只留切片，4 字节大端长度前缀")
        XCTAssertNil(
            Fmp4Muxer.sample(fromAnnexB: Self.annexB([Self.vps, Self.sps, Self.pps]), codec: .h265),
            "只有参数集的「帧」不是画面")
    }

    func testPackagerEmitsInitOnceThenFragments() throws {
        var packager = Fmp4StreamPackager(
            fallbackWidth: 0, fallbackHeight: 0, frameDuration: 1500, codec: .h265)
        XCTAssertTrue(packager.push(annexB: Self.delta, keyframe: false).isEmpty, "关键帧到来前什么都不出")

        let first = packager.push(annexB: Self.keyframe, keyframe: true)
        guard first.count == 2, case .initSegment(_, let codec, let width, let height) = first[0],
            case .fragment(let fragment, let isKey) = first[1]
        else { return XCTFail("关键帧应产出 init 段 + 关键帧片段，实际 \(first.count) 项") }
        XCTAssertEqual(codec, "hvc1.1.6.L60.90")
        XCTAssertEqual(width, 320)
        XCTAssertEqual(height, 240)
        XCTAssertTrue(isKey)
        XCTAssertTrue(contains(fragment, Data([0, 0, 0, 5]) + Self.idrSlice))
        XCTAssertFalse(contains(fragment, Self.sps), "参数集只在 hvcC 里，不进样本")

        let second = packager.push(annexB: Self.delta, keyframe: false)
        guard second.count == 1, case .fragment(_, let deltaIsKey) = second[0] else {
            return XCTFail("差分帧应只产出一个片段")
        }
        XCTAssertFalse(deltaIsKey)
        let again = packager.push(annexB: Self.keyframe, keyframe: true)
        XCTAssertEqual(again.count, 1, "参数集没变：不重发 init 段")
    }

    func testMseViewerThatSupportsH265GetsHvc1Stream() async throws {
        let fixture = ViewerFixture(negotiatedCodec: "hvc1")
        try await fixture.ready(decoder: "mse", h265: true)
        let key = MediaFrame.video(
            VideoFrame(codec: .h265, annexB: Self.keyframe, ptsNanos: 0, keyframe: true))
        let delta = MediaFrame.video(
            VideoFrame(codec: .h265, annexB: Self.delta, ptsNanos: 0, keyframe: false))
        await fixture.send(key)
        await fixture.send(delta)
        try await fixture.settle()

        XCTAssertEqual(
            Array(fixture.channel.deliveredKinds.dropFirst()), ["text:format", "init", "fkey", "fdelta"])
        let format = try XCTUnwrap(fixture.channel.deliveredTexts(ofType: "format").first)
        XCTAssertEqual(format["decoder"] as? String, "mse")
        XCTAssertEqual(format["codec"] as? String, "hvc1.1.6.L60.90")
        XCTAssertEqual(format["width"] as? Int, 320)
        XCTAssertEqual(format["height"] as? Int, 240)
        XCTAssertTrue(fixture.channel.deliveredTexts(ofType: "notice").isEmpty)
    }

    func testMseViewerWithoutH265SupportStillGetsTheNotice() async throws {
        let fixture = ViewerFixture(negotiatedCodec: "hvc1")
        try await fixture.ready(decoder: "mse", h265: false)
        let key = MediaFrame.video(
            VideoFrame(codec: .h265, annexB: Self.keyframe, ptsNanos: 0, keyframe: true))
        await fixture.send(key)
        try await fixture.settle()
        XCTAssertEqual(fixture.channel.deliveredVideoKinds, [])
        let notices = fixture.channel.deliveredTexts(ofType: "notice").map { $0["code"] as? String }
        XCTAssertEqual(notices, ["mse-h264-only"])
    }

    func testMseStreamSwitchingCodecRestartsWithANewInitSegment() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready(decoder: "mse", h265: true)
        await fixture.send(ReviewFrames.key(100))  // H.264
        let hevcKey = MediaFrame.video(
            VideoFrame(codec: .h265, annexB: Self.keyframe, ptsNanos: 0, keyframe: true))
        await fixture.send(hevcKey)  // 码流换成 H.265
        try await fixture.settle()
        XCTAssertEqual(
            Array(fixture.channel.deliveredKinds.dropFirst()),
            ["text:format", "init", "fkey", "text:format", "init", "fkey"])
        let codecs = fixture.channel.deliveredTexts(ofType: "format").map { $0["codec"] as? String }
        XCTAssertEqual(codecs.count, 2)
        XCTAssertEqual(codecs.last, "hvc1.1.6.L60.90")
        XCTAssertTrue(codecs.first??.hasPrefix("avc1.") ?? false)
    }
}
