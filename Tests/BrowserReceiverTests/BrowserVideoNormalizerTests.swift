import CastLinkCore
import Foundation
import VideoFraming
import XCTest

@testable import BrowserReceiver

/// 视频帧规范化：保证晚加入的浏览器随时能起解。
final class BrowserVideoNormalizerTests: XCTestCase {
    private typealias F = H264Fixtures

    private func frame(_ units: [Data], keyframe: Bool, pts: Int64 = 0, codec: VideoCodec = .h264)
        -> VideoFrame
    {
        VideoFrame(codec: codec, annexB: F.annexB(units), ptsNanos: pts, keyframe: keyframe)
    }

    /// 模拟配置记录（SPS/PPS）单独成帧且被源标成 keyframe、后续 IDR 不带参数集的码流形态。
    func testCarPlayStyleStreamIsMadeSelfContained() throws {
        var normalizer = BrowserVideoNormalizer()
        XCTAssertNil(normalizer.normalize(frame([F.sps64x48, F.pps64x48], keyframe: true)), "配置记录不是画面，不下发")

        let key = try XCTUnwrap(normalizer.normalize(frame([F.idr], keyframe: true, pts: 42)))
        XCTAssertTrue(key.keyframe)
        XCTAssertEqual(key.ptsNanos, 42)
        XCTAssertEqual(try AnnexB.units(in: key.annexB), [F.sps64x48, F.pps64x48, F.idr], "缓存的参数集补在 IDR 之前")

        let delta = try XCTUnwrap(normalizer.normalize(frame([F.delta], keyframe: false)))
        XCTAssertEqual(delta.annexB, F.annexB([F.delta]), "差分帧原样通过")

        // 很久以后源应要求再发一个 IDR（新观众加入）：仍然补得上参数集。
        let later = try XCTUnwrap(normalizer.normalize(frame([F.idr], keyframe: true)))
        XCTAssertEqual(try AnnexB.units(in: later.annexB), [F.sps64x48, F.pps64x48, F.idr])
    }

    func testSelfContainedKeyframePassesThroughUntouched() throws {
        var normalizer = BrowserVideoNormalizer()
        let original = frame([F.sps64x48, F.pps64x48, F.sei, F.idr], keyframe: true)
        XCTAssertEqual(normalizer.normalize(original), original, "x264 这类自带参数集的关键帧不改一个字节")
    }

    func testKeyframeBeforeAnyParameterSetsIsDropped() {
        var normalizer = BrowserVideoNormalizer()
        XCTAssertNil(normalizer.normalize(frame([F.idr], keyframe: true)), "没有参数集，任何解码器都起不了")
        XCTAssertNil(normalizer.normalize(frame([F.sps64x48, F.idr], keyframe: true)), "只有 SPS 没有 PPS 也不行")
        // 补齐 PPS 之后就能发了：SPS 来自上一帧的缓存。
        let key = normalizer.normalize(frame([F.pps64x48, F.idr], keyframe: true))
        XCTAssertEqual(try key.map { try AnnexB.units(in: $0.annexB) }, [F.sps64x48, F.pps64x48, F.idr])
    }

    func testKeyframeFlagFollowsBitstreamNotSource() throws {
        var normalizer = BrowserVideoNormalizer()
        _ = normalizer.normalize(frame([F.sps64x48, F.pps64x48], keyframe: true))
        // 源把差分帧误标为关键帧：浏览器若当它是起解点会解码失败。
        let mislabeledDelta = try XCTUnwrap(normalizer.normalize(frame([F.delta], keyframe: true)))
        XCTAssertFalse(mislabeledDelta.keyframe)
        // 源漏标了关键帧：等关键帧的新观众会一直等不到。
        let unlabeledKey = try XCTUnwrap(
            normalizer.normalize(frame([F.sps64x48, F.pps64x48, F.idr], keyframe: false)))
        XCTAssertTrue(unlabeledKey.keyframe)
    }

    func testParameterSetChangeIsPickedUp() throws {
        var normalizer = BrowserVideoNormalizer()
        _ = normalizer.normalize(frame([F.sps64x48, F.pps64x48], keyframe: true))
        _ = normalizer.normalize(frame([F.sps720pHigh, F.pps720pHigh], keyframe: true))  // 分辨率切换
        let key = try XCTUnwrap(normalizer.normalize(frame([F.idr], keyframe: true)))
        XCTAssertEqual(try AnnexB.units(in: key.annexB), [F.sps720pHigh, F.pps720pHigh, F.idr], "用最新的参数集")
    }

    func testHEVCNeedsAllThreeParameterSets() throws {
        let vps = Data([0x40, 0x01, 0x0C, 0x01])
        let sps = Data([0x42, 0x01, 0x01, 0x01])
        let pps = Data([0x44, 0x01, 0xC1, 0x73])
        let idr = Data([0x28, 0x01, 0xAF, 0x08])
        var normalizer = BrowserVideoNormalizer()
        XCTAssertNil(normalizer.normalize(frame([sps, pps], keyframe: true, codec: .h265)))
        XCTAssertNil(normalizer.normalize(frame([idr], keyframe: true, codec: .h265)), "HEVC 缺 VPS 起不了")
        XCTAssertNil(normalizer.normalize(frame([vps], keyframe: true, codec: .h265)))
        let key = try XCTUnwrap(normalizer.normalize(frame([idr], keyframe: true, codec: .h265)))
        XCTAssertEqual(try AnnexB.units(in: key.annexB), [vps, sps, pps, idr], "按 VPS→SPS→PPS 规范序补齐")
    }

    func testMalformedFrameIsDropped() {
        var normalizer = BrowserVideoNormalizer()
        XCTAssertNil(
            normalizer.normalize(
                VideoFrame(codec: .h264, annexB: Data([1, 2, 3]), ptsNanos: 0, keyframe: true)))
        XCTAssertNil(
            normalizer.normalize(VideoFrame(codec: .h264, annexB: Data(), ptsNanos: 0, keyframe: false)))
    }
}
