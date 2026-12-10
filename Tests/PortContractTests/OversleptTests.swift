import CastLinkPorts
import XCTest

/// `Overslept`：闹钟晚了一秒以上才算「进程被冻过」。各层认睡过头都用它，门槛只有这一个。
final class OversleptTests: XCTestCase {
    private let due = Instant(nanos: 50_000_000_000)

    private func late(byMillis millis: Int64) -> TimeSpan? {
        Overslept.lateness(due: due, now: Instant(nanos: due.nanos + millis * 1_000_000))
    }

    func testATimerThatFiresOnTimeOrALittleLateDidNotOversleep() {
        XCTAssertNil(late(byMillis: 0))
        XCTAssertNil(late(byMillis: 3))
        XCTAssertNil(late(byMillis: 999))
        // 钟的读数比该响的时刻还早（不该有，有也不算晚）。
        XCTAssertNil(late(byMillis: -5))
    }

    func testATimerThatFiresASecondOrMoreLateOverslept() {
        XCTAssertEqual(late(byMillis: 1000), .seconds(1))
        XCTAssertEqual(late(byMillis: 8000), .seconds(8))
        XCTAssertEqual(Overslept.slack, .seconds(1))
    }
}
