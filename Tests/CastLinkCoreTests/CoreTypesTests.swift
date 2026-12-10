import CastLinkPorts
import XCTest

@testable import CastLinkCore

/// 覆盖核心值类型（时间、媒体帧、输入事件、ID、协商）的构造/等值/边界。
final class CoreTypesTests: XCTestCase {

    func testTimeSpanAndInstant() {
        XCTAssertEqual(TimeSpan.milliseconds(2).nanos, 2_000_000)
        XCTAssertEqual(TimeSpan.seconds(1).nanos, 1_000_000_000)
        XCTAssertTrue(TimeSpan.milliseconds(1) < TimeSpan.milliseconds(2))
        let base = Instant(nanos: 100)
        XCTAssertEqual(base.adding(.milliseconds(1)).nanos, 100 + 1_000_000)
        XCTAssertTrue(Instant(nanos: 1) < Instant(nanos: 2))
        XCTAssertEqual(Instant(nanos: 5), Instant(nanos: 5))
    }

    func testMediaFrameVariants() {
        let audio = AudioFrame(
            encoding: .opus, payload: Data([1, 2]), ptsNanos: 10, sampleRate: 48000, channels: 1)
        XCTAssertEqual(MediaFrame.audio(audio), .audio(audio))
        XCTAssertNotEqual(MediaFrame.audio(audio), .meta(StreamMeta(.teardown)))

        let fmt = StreamMeta(.formatChanged(width: 1920, height: 1080, fps: 30))
        XCTAssertEqual(
            MediaFrame.meta(fmt), .meta(StreamMeta(.formatChanged(width: 1920, height: 1080, fps: 30))))
        XCTAssertEqual(
            MediaFrame.meta(StreamMeta(.orientation(.landscapeLeft))),
            .meta(StreamMeta(.orientation(.landscapeLeft))))
        XCTAssertNotEqual(Orientation.portrait, .landscapeRight)

        let v = VideoFrame(codec: .h265, annexB: Data([0, 0, 0, 1]), ptsNanos: 0, keyframe: true)
        XCTAssertEqual(MediaFrame.video(v), .video(v))
        XCTAssertNotEqual(MediaFrame.video(v), .audio(audio))
    }

    func testInputEventVariants() {
        XCTAssertEqual(InputEvent.rotary(RotaryEvent(.stepCW)), .rotary(RotaryEvent(.stepCW)))
        XCTAssertNotEqual(InputEvent.rotary(RotaryEvent(.stepCW)), .rotary(RotaryEvent(.press)))
        XCTAssertEqual(InputEvent.key(KeyEvent(.back)), .key(KeyEvent(.back)))
        XCTAssertEqual(InputEvent.siri(SiriEvent(.invoke)), .siri(SiriEvent(.invoke)))
        let t = TouchEvent(phase: .moved, point: NormalizedPoint(x: 0.5, y: 0.5), pointerID: 2)
        XCTAssertEqual(InputEvent.touch(t), .touch(t))
        XCTAssertNotEqual(InputEvent.key(KeyEvent(.home)), .key(KeyEvent(.back)))
    }

    func testNormalizedPointClamps() {
        XCTAssertEqual(NormalizedPoint(x: -1, y: 2).x, 0)
        XCTAssertEqual(NormalizedPoint(x: -1, y: 2).y, 1)
        XCTAssertEqual(NormalizedPoint(x: 0.3, y: 0.7).x, 0.3, accuracy: 1e-9)
    }

    func testIdentifiersAndPeer() {
        XCTAssertEqual(SourceID("a"), SourceID("a"))
        XCTAssertNotEqual(SinkID("a"), SinkID("b"))
        let p1 = DiscoveredPeer(id: "1", name: "x", sinkID: SinkID("s"))
        let p2 = DiscoveredPeer(id: "1", name: "x", sinkID: SinkID("s"))
        XCTAssertEqual(p1, p2)
        XCTAssertNotEqual(p1, DiscoveredPeer(id: "2", name: "x", sinkID: SinkID("s")))
    }

    func testNegotiatedPreset() {
        XCTAssertEqual(NegotiatedFormat.hd1080p30.width, 1920)
        XCTAssertEqual(NegotiatedFormat.hd1080p30.videoCodec, .h264)
        XCTAssertTrue(NegotiatedFormat.hd1080p30.hasAudio)
    }
}
