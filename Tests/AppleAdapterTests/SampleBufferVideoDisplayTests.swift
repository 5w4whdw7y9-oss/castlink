#if canImport(AVFoundation) && canImport(CoreMedia) && canImport(VideoToolbox)
import AVFoundation
import AppleMedia
import CastLinkPorts
import CoreMedia
import CoreVideo
import Foundation
import VideoFraming
import XCTest

/// 在真实 Apple CoreMedia / VideoToolbox / AVSampleBufferDisplayLayer 上验预览编码→封包→入队闭环。
final class SampleBufferVideoDisplayTests: XCTestCase {
    @MainActor
    func testRealVTVideoEncoderH264FramesBuildValidSampleBuffersAndEnqueueIntoDisplayLayer() async throws {
        let factory = VTVideoEncoderFactory()
        let config = VideoEncoderConfiguration(
            codec: .h264, width: 640, height: 360, fps: 30, bitrate: 1_500_000, maxKeyframeInterval: 30)
        let encoder = try await factory.makeEncoder(config)

        var encoded: [VideoFrame] = []
        for index in 0..<3 {
            let buffer = try XCTUnwrap(
                PixelBufferFixtures.solid(
                    width: 640, height: 360, format: kCVPixelFormatType_32BGRA,
                    shade: UInt8(40 + index * 30)))
            let raw = RawVideoFrame(
                width: 640, height: 360, ptsNanos: Int64(index) * 33_333_333, rotation: .zero,
                pixels: PixelBufferStorage(buffer))
            if let frame = try await encoder.encode(raw, forceKeyframe: index == 0) {
                encoded.append(frame)
            }
        }
        await encoder.finish()
        XCTAssertGreaterThanOrEqual(encoded.count, 2, "真实编码器应产出至少 2 帧 H.264")
        XCTAssertTrue(encoded[0].keyframe)

        // 1. 验证 SampleBufferBuilder 生成的 CMVideoFormatDescription 尺寸与 CMSampleBuffer 合法性。
        var packetizer = VideoSamplePacketizer()
        let firstPacket = try XCTUnwrap(packetizer.feed(encoded[0]))
        let sets = try XCTUnwrap(firstPacket.parameterSets)
        let desc = try XCTUnwrap(
            SampleBufferBuilder.makeFormatDescription(codec: .h264, parameterSets: sets))
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        XCTAssertEqual(dims.width, 640)
        XCTAssertEqual(dims.height, 360)

        let sample = try XCTUnwrap(
            SampleBufferBuilder.makeSampleBuffer(from: firstPacket, formatDescription: desc))
        XCTAssertTrue(CMSampleBufferIsValid(sample))
        XCTAssertEqual(CMSampleBufferGetNumSamples(sample), 1)

        // 2. 验证 SampleBufferVideoDisplay 驱动真实 AVSampleBufferDisplayLayer 入队、暂停跳 P 帧与清屏复位。
        let display = SampleBufferVideoDisplay()
        XCTAssertEqual(display.enqueue(encoded[0]), .enqueued)
        XCTAssertNotEqual(display.layer.status, .failed)
        XCTAssertEqual(display.enqueue(encoded[1]), .enqueued)

        display.pause()
        if !encoded[1].keyframe {
            XCTAssertEqual(display.enqueue(encoded[1]), .skipped)
        }
        XCTAssertEqual(display.enqueue(encoded[0]), .enqueued)

        display.clear()
        XCTAssertNotEqual(display.layer.status, .failed)
        if !encoded[1].keyframe {
            XCTAssertEqual(display.enqueue(encoded[1]), .skipped, "clear() 后必须重新等带参数集的关键帧")
        }
        XCTAssertEqual(display.enqueue(encoded[0]), .enqueued)
    }

    @MainActor
    func testHEVCParameterSetsBuildValid1080pFormatDescriptionAndSampleBuffer() throws {
        // 真实 libx265 1920×1080 Main 10 参数集（同 HEVCSPSTests main10_1080），跨 Intel/Apple Silicon Mac 均可运行。
        let vps = hex("40010c01ffff022000000300900000030000030078928090")
        let sps = hex(
            "420101022000000300900000030000030078a003c08010e4d964a924caf0168080000003008000000f04")
        let pps = hex("4401c172b46240")
        let fakeIRAP = Data([0x26, 0x01, 0xAF, 0x05, 0x06, 0x07])
        let sc = Data([0x00, 0x00, 0x00, 0x01])
        let annexB = sc + vps + sc + sps + sc + pps + sc + fakeIRAP
        let frame = VideoFrame(codec: .h265, annexB: annexB, ptsNanos: 1_000_000, keyframe: true)

        var packetizer = VideoSamplePacketizer()
        let packet = try XCTUnwrap(packetizer.feed(frame))
        let sets = try XCTUnwrap(packet.parameterSets)
        let desc = try XCTUnwrap(
            SampleBufferBuilder.makeFormatDescription(codec: .h265, parameterSets: sets))
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        XCTAssertEqual(dims.width, 1920)
        XCTAssertEqual(dims.height, 1080)

        let sample = try XCTUnwrap(
            SampleBufferBuilder.makeSampleBuffer(from: packet, formatDescription: desc))
        XCTAssertTrue(CMSampleBufferIsValid(sample))
        XCTAssertEqual(CMSampleBufferGetNumSamples(sample), 1)
    }

    private func hex(_ text: String) -> Data {
        var out = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            out.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return out
    }
}
#endif
