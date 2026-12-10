import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 用纯内核模拟一次完整的浏览器接收端会话往返（无真实 I/O）：
/// 手机(服务端)编码 format/视频/音频 → 浏览器(客户端)解码 → 浏览器回 touches →
/// 手机解码 + TouchTracker 推导相位。验证各内核拼在一起端到端自洽。
final class BrowserSessionScenarioTests: XCTestCase {

    func testFullRoundTripSession() throws {
        // 1) 服务端下发 format（JSON 文本帧）。
        let format = BrowserWire.encodeFormat(
            decoder: "webcodecs", codec: "avc1.42E01E", descriptionBase64: "AAECAw==",
            width: 1280, height: 720, fps: 30, name: "H.264")
        let formatObj = try JSONSerialization.jsonObject(with: format) as? [String: Any]
        XCTAssertEqual(formatObj?["codec"] as? String, "avc1.42E01E")

        // 2) 服务端把统一 MediaFrame 映射并编码，客户端解码还原。
        let frames: [MediaFrame] = [
            .video(
                VideoFrame(codec: .h264, annexB: Data([0, 0, 0, 1, 0x67, 0x42]), ptsNanos: 0, keyframe: true)),
            .video(
                VideoFrame(
                    codec: .h264, annexB: Data([0, 0, 0, 1, 0x41, 0x9A]), ptsNanos: 33_000_000,
                    keyframe: false)),
            .audio(
                AudioFrame(
                    encoding: .pcm, payload: Data(repeating: 7, count: 8), ptsNanos: 10_000_000,
                    sampleRate: 48000, channels: 2)),
            .meta(StreamMeta(.teardown)),
        ]
        var decoded: [BrowserWire.Media] = []
        for frame in frames {
            guard let media = BrowserWire.media(from: frame) else { continue }  // meta 跳过
            let wire = BrowserWire.encode(media)
            decoded.append(try BrowserWire.decodeMedia(wire))
        }
        XCTAssertEqual(decoded.count, 3, "两帧视频 + 一帧 PCM 音频，meta 被跳过")
        guard case .video(let key) = decoded[0] else { return XCTFail("首帧应为视频") }
        XCTAssertTrue(key.keyframe)
        guard case .audio(let audio) = decoded[2] else { return XCTFail("第三个应为音频") }
        XCTAssertEqual(audio.sampleRate, 48000)
        XCTAssertEqual(audio.timestampMicros, 10_000)  // 10ms

        // 3) 浏览器回触控（两帧：先两指按下，再一指移动一指抬起），服务端解码 + 推导相位。
        var tracker = TouchTracker()
        let frame1 = Data(
            "{\"type\":\"touches\",\"points\":[{\"id\":1,\"x\":0.1,\"y\":0.1},{\"id\":2,\"x\":0.9,\"y\":0.9}]}"
                .utf8)
        guard case .touches(let p1) = try BrowserWire.decodeControl(frame1) else {
            return XCTFail("应为 touches")
        }
        let e1 = tracker.update(p1)
        XCTAssertEqual(e1.count, 2)  // 两个 began

        let frame2 = Data(
            "{\"type\":\"touches\",\"points\":[{\"id\":1,\"x\":0.2,\"y\":0.1}]}".utf8)
        guard case .touches(let p2) = try BrowserWire.decodeControl(frame2) else {
            return XCTFail("应为 touches")
        }
        let e2 = tracker.update(p2)
        // 事件按槽位编号：id1 → 槽 0，id2 → 槽 1。id2 抬起(ended) + id1 移动(moved)
        let kinds = e2.compactMap { event -> String? in
            if case .touch(let t) = event { return "\(t.phase):\(t.pointerID)" }
            return nil
        }
        XCTAssertEqual(kinds, ["ended:1", "moved:0"])

        // 4) ping/pong 时钟同步贯穿会话。
        var clock = BrowserClockEstimator()
        let pong = BrowserWire.encodePong(t0: 0, serverMicros: 1000)
        let pongObj = try JSONSerialization.jsonObject(with: pong) as? [String: Any]
        let s = pongObj?["s"] as? Double ?? Double(pongObj?["s"] as? Int ?? 0)
        XCTAssertTrue(clock.accept(t0: 0, serverMicros: s, t3: 100))
        XCTAssertEqual(clock.offsetMicros ?? .nan, 950, accuracy: 1e-9)
    }
}
