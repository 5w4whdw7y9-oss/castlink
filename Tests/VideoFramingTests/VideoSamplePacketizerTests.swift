import CastLinkCore
import Foundation
import VideoFraming
import XCTest

final class VideoSamplePacketizerTests: XCTestCase {
    private let sc = Data([0x00, 0x00, 0x00, 0x01])
    private let sps = Data([0x67, 0x64, 0x00, 0x28])
    private let pps = Data([0x68, 0xEE, 0x3C, 0x80])
    private let audH264 = Data([0x09, 0x10])
    private let idrH264 = Data([0x65, 0x88, 0x84, 0x01, 0x02])
    private let pSliceH264 = Data([0x41, 0x9A, 0x03, 0x04])

    private let vps = Data([0x40, 0x01, 0x0C, 0x01])
    private let hevcSPS = Data([0x42, 0x01, 0x01, 0x01])
    private let hevcPPS = Data([0x44, 0x01, 0xC1, 0x73])
    private let audHEVC = Data([0x46, 0x01, 0x50])
    private let idrHEVC = Data([0x26, 0x01, 0xAF, 0x05, 0x06])

    private func makeFrame(
        codec: VideoCodec = .h264, nals: [Data], keyframe: Bool, ptsNanos: Int64 = 1_000
    ) -> VideoFrame {
        var bytes = Data()
        for nal in nals {
            bytes.append(sc)
            bytes.append(nal)
        }
        return VideoFrame(
            codec: codec, annexB: bytes, ptsNanos: ptsNanos, keyframe: keyframe)
    }

    private func lengthPrefixed(_ nals: [Data]) -> Data {
        var out = Data()
        for nal in nals {
            let len = UInt32(nal.count)
            out.append(contentsOf: [
                UInt8((len >> 24) & 0xFF), UInt8((len >> 16) & 0xFF),
                UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF),
            ])
            out.append(nal)
        }
        return out
    }

    func testH264SeparateConfigFrameThenIDRThenPSliceStripsAUDAndCachesParameterSets() {
        var packetizer = VideoSamplePacketizer()
        XCTAssertTrue(packetizer.awaitingKeyframe)

        // 起播前来的增量帧丢弃。
        XCTAssertNil(packetizer.feed(makeFrame(nals: [pSliceH264], keyframe: false, ptsNanos: 10)))

        // 纯参数集帧（CarPlay 起流常见）：只更新缓存、不产出空包。
        XCTAssertNil(packetizer.feed(makeFrame(nals: [sps, pps], keyframe: true, ptsNanos: 20)))
        XCTAssertTrue(packetizer.awaitingKeyframe)

        // 随后的 IDR（不带参数集、带 AUD）：补发缓存的 [SPS, PPS]，剥离 AUD，按 4 字节长度前缀打包。
        let first = packetizer.feed(makeFrame(nals: [audH264, idrH264], keyframe: true, ptsNanos: 30))
        XCTAssertEqual(
            first,
            VideoSamplePacket(
                codec: .h264,
                parameterSets: [sps, pps],
                lengthPrefixedData: lengthPrefixed([idrH264]),
                keyframe: true,
                ptsNanos: 30))
        XCTAssertFalse(packetizer.awaitingKeyframe)

        // 后续增量帧不再重复带参数集。
        let second = packetizer.feed(makeFrame(nals: [pSliceH264], keyframe: false, ptsNanos: 40))
        XCTAssertEqual(
            second,
            VideoSamplePacket(
                codec: .h264,
                parameterSets: nil,
                lengthPrefixedData: lengthPrefixed([pSliceH264]),
                keyframe: false,
                ptsNanos: 40))
    }

    func testMarkDroppedWaitsForNextKeyframeWhileKeepingParameterSets() {
        var packetizer = VideoSamplePacketizer()
        _ = packetizer.feed(makeFrame(nals: [sps, pps, idrH264], keyframe: true, ptsNanos: 100))

        packetizer.markDropped()
        XCTAssertTrue(packetizer.awaitingKeyframe)
        XCTAssertNil(packetizer.feed(makeFrame(nals: [pSliceH264], keyframe: false, ptsNanos: 200)))

        // 下一帧关键帧即使不含参数集也可复用缓存恢复，且不重复下发未变的参数集。
        let recovered = packetizer.feed(makeFrame(nals: [idrH264], keyframe: true, ptsNanos: 300))
        XCTAssertEqual(recovered?.keyframe, true)
        XCTAssertNil(recovered?.parameterSets)
        XCTAssertEqual(recovered?.lengthPrefixedData, lengthPrefixed([idrH264]))
        XCTAssertFalse(packetizer.awaitingKeyframe)
    }

    func testResetClearsParameterSetsAndRequiresCompleteSetsAgain() {
        var packetizer = VideoSamplePacketizer()
        _ = packetizer.feed(makeFrame(nals: [sps, pps, idrH264], keyframe: true, ptsNanos: 100))

        packetizer.reset()
        XCTAssertTrue(packetizer.awaitingKeyframe)
        // 无参数集的 IDR 不能起解。
        XCTAssertNil(packetizer.feed(makeFrame(nals: [idrH264], keyframe: true, ptsNanos: 200)))

        // 带齐新参数集的关键帧起解，并重新给出 parameterSets。
        let newSPS = Data([0x67, 0x64, 0x00, 0x33])
        let restarted = packetizer.feed(
            makeFrame(nals: [newSPS, pps, idrH264], keyframe: true, ptsNanos: 300))
        XCTAssertEqual(restarted?.parameterSets, [newSPS, pps])
    }

    func testHEVCPacketizesVPSSPSPPSInCanonicalOrderAndStripsHEVCAUD() {
        var packetizer = VideoSamplePacketizer()
        // 故意打乱参数集顺序（PPS → VPS → SPS），校验输出按 VPS → SPS → PPS 排好。
        let packet = packetizer.feed(
            makeFrame(
                codec: .h265, nals: [audHEVC, hevcPPS, vps, hevcSPS, idrHEVC], keyframe: true,
                ptsNanos: 500))
        XCTAssertEqual(
            packet,
            VideoSamplePacket(
                codec: .h265,
                parameterSets: [vps, hevcSPS, hevcPPS],
                lengthPrefixedData: lengthPrefixed([idrHEVC]),
                keyframe: true,
                ptsNanos: 500))
    }

    func testMalformedAnnexBReturnsNilWithoutCrashing() {
        var packetizer = VideoSamplePacketizer()
        let bad = VideoFrame(
            codec: .h264, annexB: Data([0x01, 0x02, 0x03]), ptsNanos: 0, keyframe: true)
        XCTAssertNil(packetizer.feed(bad))
        XCTAssertTrue(packetizer.awaitingKeyframe)
    }

    /// H.264 切到 H.265 且首帧不带参数集时，绝不能把旧 H.264 的 SPS/PPS 喂给 HEVC 格式描述。
    func testSwitchingCodecWithoutNewParameterSetsDoesNotReuseOldCodecParameterSets() {
        var packetizer = VideoSamplePacketizer()
        XCTAssertNotNil(
            packetizer.feed(makeFrame(codec: .h264, nals: [sps, pps, idrH264], keyframe: true, ptsNanos: 10)))

        XCTAssertNil(
            packetizer.feed(makeFrame(codec: .h265, nals: [idrHEVC], keyframe: true, ptsNanos: 20)))
        XCTAssertTrue(packetizer.awaitingKeyframe)

        let switched = packetizer.feed(
            makeFrame(codec: .h265, nals: [vps, hevcSPS, hevcPPS, idrHEVC], keyframe: true, ptsNanos: 30))
        XCTAssertEqual(switched?.codec, .h265)
        XCTAssertEqual(switched?.parameterSets, [vps, hevcSPS, hevcPPS])
        XCTAssertFalse(packetizer.awaitingKeyframe)
    }
}
