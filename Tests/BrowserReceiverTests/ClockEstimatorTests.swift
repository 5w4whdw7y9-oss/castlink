import Foundation
import XCTest

@testable import BrowserReceiver

final class ClockEstimatorTests: XCTestCase {

    func testFirstSampleAccepted() {
        var est = BrowserClockEstimator()
        XCTAssertNil(est.offsetMicros)
        XCTAssertNil(est.toServer(localMicros: 0))
        XCTAssertTrue(est.accept(t0: 0, serverMicros: 1000, t3: 100))
        XCTAssertEqual(est.offsetMicros ?? .nan, 950, accuracy: 1e-9)  // 1000-(0+100)/2
        XCTAssertEqual(est.toServer(localMicros: 0) ?? .nan, 950, accuracy: 1e-9)
    }

    func testWorseRTTRejectedWithinWindow() {
        var est = BrowserClockEstimator()
        est.accept(t0: 0, serverMicros: 1000, t3: 100)  // rtt 100, offset 950
        let accepted = est.accept(t0: 200, serverMicros: 1300, t3: 600)  // rtt 400 > 150
        XCTAssertFalse(accepted)
        XCTAssertEqual(est.offsetMicros ?? .nan, 950, accuracy: 1e-9)
    }

    func testBetterRTTAccepted() {
        var est = BrowserClockEstimator()
        est.accept(t0: 0, serverMicros: 1000, t3: 100)
        let accepted = est.accept(t0: 1000, serverMicros: 2000, t3: 1050)  // rtt 50
        XCTAssertTrue(accepted)
        XCTAssertEqual(est.offsetMicros ?? .nan, 975, accuracy: 1e-9)  // 2000-(1000+1050)/2
        XCTAssertEqual(est.bestRTTMicros, 50, accuracy: 1e-9)
    }

    func testNegativeRTTRejected() {
        var est = BrowserClockEstimator()
        XCTAssertFalse(est.accept(t0: 100, serverMicros: 1000, t3: 50))
        XCTAssertNil(est.offsetMicros)
    }

    func testStaleSampleAcceptedAfterWindow() {
        var est = BrowserClockEstimator(acceptStaleAfterMicros: 10)
        est.accept(t0: 0, serverMicros: 1000, t3: 100)  // rtt 100
        // 更差的 RTT，但距上次更新已超过窗口 → 仍采用。
        let accepted = est.accept(t0: 200, serverMicros: 2000, t3: 1200)  // rtt 1000
        XCTAssertTrue(accepted)
        XCTAssertEqual(est.offsetMicros ?? .nan, 2000 - (200 + 1200) / 2, accuracy: 1e-9)
    }
}
