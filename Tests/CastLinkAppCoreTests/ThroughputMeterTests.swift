import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

final class ThroughputMeterTests: XCTestCase {
    private func at(_ milliseconds: Int64) -> Instant { Instant(nanos: milliseconds * 1_000_000) }

    func testSteadyStreamReadsItsFrameRateAndBitrate() {
        var meter = ThroughputMeter(window: .seconds(2))
        // 30 fps、每帧 5000 字节，送 3 秒。
        for frame in 0..<90 {
            meter.record(bytes: 5_000, keyframe: frame % 60 == 0, at: at(Int64(frame) * 1000 / 30))
        }
        let reading = meter.reading(at: at(2_967))
        XCTAssertEqual(reading.framesPerSecond, 30, accuracy: 0.5)
        XCTAssertEqual(reading.bitsPerSecond, 30 * 5_000 * 8, accuracy: 30_000)
        XCTAssertEqual(reading.totalFrames, 90)
        XCTAssertEqual(reading.totalKeyframes, 2)
    }

    func testReadingDecaysToZeroWhenFramesStop() {
        var meter = ThroughputMeter(window: .seconds(2))
        for frame in 0..<60 { meter.record(bytes: 1_000, keyframe: false, at: at(Int64(frame) * 1000 / 30)) }
        XCTAssertGreaterThan(meter.reading(at: at(2_000)).framesPerSecond, 25)
        XCTAssertEqual(meter.reading(at: at(3_000)).framesPerSecond, 14.5, accuracy: 1, "窗口里只剩后一半")
        let idle = meter.reading(at: at(10_000))
        XCTAssertEqual(idle.framesPerSecond, 0)
        XCTAssertEqual(idle.bitsPerSecond, 0)
        XCTAssertEqual(idle.totalFrames, 60, "总数不回落")
    }

    func testEmptyMeterReadsZero() {
        var meter = ThroughputMeter()
        XCTAssertEqual(meter.reading(at: at(0)), .zero)
    }

    func testSampleExactlyOneWindowOldIsDropped() {
        var meter = ThroughputMeter(window: .seconds(1))
        meter.record(bytes: 100, keyframe: true, at: at(0))
        XCTAssertEqual(meter.reading(at: at(999)).framesPerSecond, 1)
        XCTAssertEqual(meter.reading(at: at(1_000)).framesPerSecond, 0)
    }

    func testProbeStampsWithTheInjectedClock() {
        let clock = VirtualClock()
        let probe = ThroughputProbe(clock: clock, window: .seconds(1))
        probe.record(bytes: 1_000, keyframe: true)
        clock.advance(by: .milliseconds(500))
        probe.record(bytes: 3_000, keyframe: false)
        let reading = probe.reading()
        XCTAssertEqual(reading.framesPerSecond, 2)
        XCTAssertEqual(reading.bitsPerSecond, 32_000)
        clock.advance(by: .milliseconds(600))
        XCTAssertEqual(probe.reading().framesPerSecond, 1, "第一帧已滑出窗口")
        XCTAssertEqual(probe.reading().totalFrames, 2)
    }
}
