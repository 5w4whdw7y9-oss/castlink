import CastLinkCore
import Foundation
import XCTest

/// 一帧声音属于哪一路（`AudioFrame.Lane`）：只加了这一项，谁也还没按它分路。这里钉住它本身。
final class AudioFrameLaneTests: XCTestCase {
    private let frame = AudioFrame(
        encoding: .pcm, payload: Data([1, 2, 3, 4]), ptsNanos: 42, sampleRate: 48000, channels: 2)

    /// 不说是哪一路的，就是主声音：现有的每一个内容源、每一条用例都不用改。
    func testAFrameIsOnTheMainLaneUnlessToldOtherwise() {
        XCTAssertEqual(frame.lane, .main)
        let explicit = AudioFrame(
            encoding: .pcm, payload: Data([1, 2, 3, 4]), ptsNanos: 42, sampleRate: 48000, channels: 2,
            lane: .main)
        XCTAssertEqual(frame, explicit)
    }

    /// 标成另一路：只有这一项变，别的原样。
    func testMovingAFrameToAnotherLaneChangesNothingElse() {
        for lane in AudioFrame.Lane.allCases {
            let moved = frame.onLane(lane)
            XCTAssertEqual(moved.lane, lane)
            XCTAssertEqual(moved.encoding, frame.encoding)
            XCTAssertEqual(moved.payload, frame.payload)
            XCTAssertEqual(moved.ptsNanos, frame.ptsNanos)
            XCTAssertEqual(moved.sampleRate, frame.sampleRate)
            XCTAssertEqual(moved.channels, frame.channels)
        }
        XCTAssertEqual(frame.onLane(.main), frame)
    }

    /// 两帧别的都一样、不在同一路，就是不同的帧：接收端按路分的时候不能把它们当成一回事。
    func testFramesOnDifferentLanesAreDifferentFrames() {
        XCTAssertNotEqual(frame.onLane(.alternate), frame)
        XCTAssertNotEqual(frame.onLane(.mainHigh), frame.onLane(.alternate))
        XCTAssertEqual(Set(AudioFrame.Lane.allCases).count, 3, "车载界面的三种声音流各一路")
        XCTAssertEqual(MediaFrame.audio(frame.onLane(.mainHigh)), .audio(frame.onLane(.mainHigh)))
        XCTAssertNotEqual(MediaFrame.audio(frame.onLane(.mainHigh)), .audio(frame))
    }
}
