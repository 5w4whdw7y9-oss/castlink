import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

final class BrowserMappingTests: XCTestCase {

    func testVideoFrameMapsToPacket() {
        let frame = MediaFrame.video(
            VideoFrame(codec: .h264, annexB: Data([0, 0, 0, 1, 0x65]), ptsNanos: 2_000_000, keyframe: true))
        guard case .video(let packet)? = BrowserWire.media(from: frame) else {
            return XCTFail("应映射为视频封包")
        }
        XCTAssertTrue(packet.keyframe)
        XCTAssertEqual(packet.timestampMicros, 2000)  // 2ms = 2000us
        XCTAssertEqual(packet.data, Data([0, 0, 0, 1, 0x65]))
    }

    func testPcmAudioMapsToPacket() {
        let frame = MediaFrame.audio(
            AudioFrame(
                encoding: .pcm, payload: Data([1, 2, 3, 4]), ptsNanos: 1_000_000, sampleRate: 48000,
                channels: 2))
        guard case .audio(let packet)? = BrowserWire.media(from: frame) else {
            return XCTFail("应映射为音频封包")
        }
        XCTAssertEqual(packet.sampleRate, 48000)
        XCTAssertEqual(packet.channels, 2)
        XCTAssertEqual(packet.streamID, 0, "没另外标的是主声音")
        XCTAssertEqual(packet.timestampMicros, 1000)
    }

    /// 一帧声音是哪一路，原样写进线上那一个字节（主声音 0、另一路 1、高质量的那一路 2），采样率和声道数
    /// 各带各的：网页按这个数给每一路各排一条时间线。
    func testEachSoundLaneKeepsItsOwnNumberAndFormatOnTheWire() throws {
        let lanes: [(AudioFrame.Lane, Int, Int, Int)] = [
            (.main, 0, 48000, 2), (.alternate, 1, 24000, 1), (.mainHigh, 2, 44100, 2),
        ]
        XCTAssertEqual(Set(lanes.map(\.0)), Set(AudioFrame.Lane.allCases), "每一路都有对应的数")
        for (lane, number, rate, channels) in lanes {
            let frame = MediaFrame.audio(
                AudioFrame(
                    encoding: .pcm, payload: Data(repeating: 7, count: 2 * channels * 4), ptsNanos: 0,
                    sampleRate: rate, channels: channels, lane: lane))
            let media = try XCTUnwrap(BrowserWire.media(from: frame))
            guard case .audio(let packet) = try BrowserWire.decodeMedia(BrowserWire.encode(media)) else {
                return XCTFail("\(lane)：线上解回来应当还是声音")
            }
            XCTAssertEqual(packet.streamID, number, "\(lane)")
            XCTAssertEqual(packet.sampleRate, rate, "\(lane)")
            XCTAssertEqual(packet.channels, channels, "\(lane)")
            XCTAssertEqual(BrowserWire.encode(media)[14], UInt8(number), "\(lane)：是哪一路在第 15 个字节")
        }
    }

    func testVideoAvccOutputMode() {
        let frame = MediaFrame.video(
            VideoFrame(codec: .h264, annexB: Data([0, 0, 0, 1, 0x67, 0xAA]), ptsNanos: 0, keyframe: true))
        guard case .video(let packet)? = BrowserWire.media(from: frame, videoFormat: .avcc(lengthSize: 4))
        else {
            return XCTFail("应映射为视频封包")
        }
        XCTAssertEqual(packet.data, Data([0, 0, 0, 2, 0x67, 0xAA]))  // 长度前缀 avcC
    }

    func testVideoAvccModeDropsUnframable() {
        // 无起始码的数据无法转 avcC → 返回 nil（丢帧而非崩溃）。
        let frame = MediaFrame.video(
            VideoFrame(codec: .h264, annexB: Data([0x67, 0xAA]), ptsNanos: 0, keyframe: true))
        XCTAssertNil(BrowserWire.media(from: frame, videoFormat: .avcc(lengthSize: 4)))
    }

    func testNonPcmAudioAndMetaUnsupported() {
        let aac = MediaFrame.audio(
            AudioFrame(
                encoding: .aac, payload: Data([1]), ptsNanos: 0, sampleRate: 48000, channels: 2))
        XCTAssertNil(BrowserWire.media(from: aac))
        XCTAssertNil(BrowserWire.media(from: .meta(StreamMeta(.teardown))))
    }

    func testNegativeTimestampClampsToZero() {
        let frame = MediaFrame.video(
            VideoFrame(codec: .h264, annexB: Data([1]), ptsNanos: -5, keyframe: false))
        guard case .video(let packet)? = BrowserWire.media(from: frame) else {
            return XCTFail("应映射")
        }
        XCTAssertEqual(packet.timestampMicros, 0)
    }

    func testTouchMapsToInputEvent() {
        let touch = BrowserWire.Touch(id: 3, x: 0.5, y: 0.25)
        guard case .touch(let event) = BrowserWire.inputEvent(from: touch, phase: .moved) else {
            return XCTFail("应为触控事件")
        }
        XCTAssertEqual(event.phase, .moved)
        XCTAssertEqual(event.pointerID, 3)
        XCTAssertEqual(event.point.x, 0.5, accuracy: 1e-9)
        XCTAssertEqual(event.point.y, 0.25, accuracy: 1e-9)
    }

    func testTouchCoordinatesClampViaNormalizedPoint() {
        let touch = BrowserWire.Touch(id: 0, x: 1.5, y: -0.2)
        guard case .touch(let event) = BrowserWire.inputEvent(from: touch, phase: .began) else {
            return XCTFail("应为触控事件")
        }
        XCTAssertEqual(event.point.x, 1.0, accuracy: 1e-9)
        XCTAssertEqual(event.point.y, 0.0, accuracy: 1e-9)
    }
}
