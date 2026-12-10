import CarLifeProtocol
import XCTest

/// 「此刻正在找手机的车机」名单：出现、刷新、到期、容量。
final class CarLifePeerTrackerTests: XCTestCase {
    private let second: Int64 = 1_000_000_000

    func testFirstQueryFromAHostIsAnAppearanceAndLaterOnesAreNot() {
        var tracker = CarLifePeerTracker()
        XCTAssertTrue(tracker.sawQuery(from: "192.168.43.77", nowNanos: 0))
        XCTAssertFalse(tracker.sawQuery(from: "192.168.43.77", nowNanos: second))
        XCTAssertTrue(tracker.sawQuery(from: "192.168.43.78", nowNanos: second))
        XCTAssertEqual(tracker.hosts, ["192.168.43.77", "192.168.43.78"])
    }

    func testHostExpiresTenSecondsAfterItsLastQuery() {
        var tracker = CarLifePeerTracker()
        _ = tracker.sawQuery(from: "192.168.43.77", nowNanos: 0)
        XCTAssertEqual(tracker.nextExpiryNanos, 10 * second)
        XCTAssertEqual(tracker.expire(nowNanos: 10 * second - 1), [], "差 1 纳秒不算到期")
        XCTAssertEqual(tracker.expire(nowNanos: 10 * second), ["192.168.43.77"])
        XCTAssertEqual(tracker.hosts, [])
        XCTAssertNil(tracker.nextExpiryNanos)
        XCTAssertEqual(tracker.expire(nowNanos: 20 * second), [], "已经清掉的不会再报一次")
    }

    func testEveryQueryPushesTheExpiryBack() {
        var tracker = CarLifePeerTracker()
        _ = tracker.sawQuery(from: "192.168.43.77", nowNanos: 0)
        _ = tracker.sawQuery(from: "192.168.43.77", nowNanos: 9 * second)
        XCTAssertEqual(tracker.expire(nowNanos: 10 * second), [], "9 秒时又问过一次")
        XCTAssertEqual(tracker.nextExpiryNanos, 19 * second)
        XCTAssertEqual(tracker.expire(nowNanos: 19 * second), ["192.168.43.77"])
    }

    func testHostThatCameBackIsAnAppearanceAgain() {
        var tracker = CarLifePeerTracker()
        _ = tracker.sawQuery(from: "192.168.43.77", nowNanos: 0)
        _ = tracker.expire(nowNanos: 10 * second)
        XCTAssertTrue(tracker.sawQuery(from: "192.168.43.77", nowNanos: 11 * second))
    }

    func testOnlyTheOverdueHostsExpireAndTheNextExpiryIsTheEarliest() {
        var tracker = CarLifePeerTracker()
        _ = tracker.sawQuery(from: "192.168.43.9", nowNanos: 0)
        _ = tracker.sawQuery(from: "192.168.43.10", nowNanos: 0)
        _ = tracker.sawQuery(from: "192.168.43.77", nowNanos: 4 * second)
        XCTAssertEqual(tracker.nextExpiryNanos, 10 * second)
        XCTAssertEqual(tracker.expire(nowNanos: 12 * second), ["192.168.43.10", "192.168.43.9"], "按地址文本排序")
        XCTAssertEqual(tracker.hosts, ["192.168.43.77"])
        XCTAssertEqual(tracker.nextExpiryNanos, 14 * second)
    }

    func testCustomLifetime() {
        var tracker = CarLifePeerTracker(ttlNanos: 3 * second)
        _ = tracker.sawQuery(from: "10.0.0.2", nowNanos: second)
        XCTAssertEqual(tracker.expire(nowNanos: 4 * second - 1), [])
        XCTAssertEqual(tracker.expire(nowNanos: 4 * second), ["10.0.0.2"])
        XCTAssertEqual(CarLifePeerTracker(ttlNanos: 0).ttlNanos, 1, "寿命至少 1 纳秒")
    }

    /// 别的设备伪造一堆来源：名单不会无限长；已在名单里的照常刷新；腾出位置后新的能进来。
    func testCapacityBoundsTheListWithoutStarvingKnownHosts() {
        var tracker = CarLifePeerTracker(capacity: 3)
        for index in 1...3 { XCTAssertTrue(tracker.sawQuery(from: "10.0.0.\(index)", nowNanos: 0)) }
        XCTAssertFalse(tracker.sawQuery(from: "10.0.0.4", nowNanos: second), "满了，新来的不记")
        XCTAssertEqual(tracker.hosts.count, 3)
        XCTAssertFalse(tracker.sawQuery(from: "10.0.0.1", nowNanos: 5 * second), "已记着的只是刷新")
        XCTAssertEqual(tracker.expire(nowNanos: 10 * second), ["10.0.0.2", "10.0.0.3"])
        XCTAssertTrue(tracker.sawQuery(from: "10.0.0.4", nowNanos: 10 * second), "腾出位置后进得来")
        XCTAssertEqual(tracker.hosts, ["10.0.0.1", "10.0.0.4"])
        XCTAssertEqual(CarLifePeerTracker(capacity: 0).capacity, 1)
    }

    func testAClockThatStepsBackDoesNotExpireAnything() {
        var tracker = CarLifePeerTracker()
        _ = tracker.sawQuery(from: "10.0.0.2", nowNanos: 50 * second)
        XCTAssertEqual(tracker.expire(nowNanos: 0), [])
        XCTAssertEqual(tracker.hosts, ["10.0.0.2"])
    }
}
