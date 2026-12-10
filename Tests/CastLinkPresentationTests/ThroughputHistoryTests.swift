import CastLinkPresentation
import XCTest

final class ThroughputHistoryTests: XCTestCase {
    func testKeepsTheLastMinute() {
        var history = ThroughputHistory()
        for second in 0..<75 {
            history.append(ThroughputHistory.Sample(framesPerSecond: Double(second), bitsPerSecond: 0))
        }
        XCTAssertEqual(history.samples.count, ThroughputHistory.capacity)
        XCTAssertEqual(history.samples.first?.framesPerSecond, 15, "丢最旧的")
        XCTAssertEqual(history.samples.last?.framesPerSecond, 74)
        history.removeAll()
        XCTAssertTrue(history.isEmpty)
    }

    func testFrameRateScaleCoversTheNegotiatedRate() {
        var history = ThroughputHistory()
        XCTAssertEqual(history.framesPerSecondScale(negotiated: nil), 30)
        XCTAssertEqual(history.framesPerSecondScale(negotiated: 60), 60)
        history.append(ThroughputHistory.Sample(framesPerSecond: 44, bitsPerSecond: 0))
        XCTAssertEqual(history.framesPerSecondScale(negotiated: 30), 50, "数据超过协商帧率时取数据的好读上界")
    }

    func testBitrateScaleLeavesHeadroom() {
        var history = ThroughputHistory()
        XCTAssertEqual(history.bitsPerSecondScale(), 1_500_000, "没数据也按 1 Mbps 留出空间")
        history.append(ThroughputHistory.Sample(framesPerSecond: 30, bitsPerSecond: 3_400_000))
        XCTAssertEqual(history.bitsPerSecondScale(), 4_000_000)
    }

    func testNiceCeiling() {
        let cases: [(Double, Double)] = [
            (0, 1), (-3, 1), (7, 8), (30, 30), (31, 40), (95, 100), (1_000, 1_000), (0.3, 0.3),
            (1_150_000, 1_500_000),
        ]
        for (value, expected) in cases {
            XCTAssertEqual(
                ThroughputHistory.niceCeiling(value), expected, accuracy: expected * 1e-9, "\(value)")
        }
        XCTAssertEqual(ThroughputHistory.niceCeiling(.infinity), 1)
        XCTAssertEqual(ThroughputHistory.niceCeiling(.nan), 1)
    }
}
