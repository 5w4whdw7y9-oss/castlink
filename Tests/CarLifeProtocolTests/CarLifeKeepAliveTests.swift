import Foundation
import XCTest

@testable import CarLifeProtocol

/// 心跳与定期刷新的时间规则（纯逻辑）。
final class CarLifeKeepAliveTests: XCTestCase {
    private let second: Int64 = 1_000_000_000
    private let milli: Int64 = 1_000_000

    func testHeartbeatIsDueOnlyAfterMoreThanOneSecondOfSilence() {
        var keepAlive = CarLifeKeepAlive(nowNanos: 5 * second)
        XCTAssertEqual(keepAlive.poll(nowNanos: 5 * second), .init(), "刚建好")
        XCTAssertEqual(keepAlive.poll(nowNanos: 6 * second), .init(), "正好 1 秒：还不发")
        XCTAssertEqual(keepAlive.nextCheckNanos, 6 * second + 1)
        XCTAssertEqual(keepAlive.poll(nowNanos: 6 * second + 1), .init(heartbeat: true), "超过 1 秒")
        XCTAssertEqual(keepAlive.poll(nowNanos: 6 * second + 2), .init(), "发过了，重新计时")
        XCTAssertEqual(keepAlive.nextCheckNanos, 7 * second + 2)
    }

    func testAnythingSentPostponesTheHeartbeat() {
        var keepAlive = CarLifeKeepAlive(nowNanos: 0)
        keepAlive.sent(nowNanos: 900 * milli)
        XCTAssertEqual(keepAlive.poll(nowNanos: 1_500 * milli), .init(), "0.6 秒前刚发过一帧")
        XCTAssertEqual(keepAlive.nextCheckNanos, 1_900 * milli + 1)
        XCTAssertEqual(keepAlive.poll(nowNanos: 1_900 * milli + 1), .init(heartbeat: true))
        // 时间倒着报（不该发生）不会把计时往回拨。
        keepAlive.sent(nowNanos: 0)
        XCTAssertEqual(keepAlive.nextCheckNanos, 2_900 * milli + 2)
    }

    func testKeyframeRefreshRunsOnlyWhileStreaming() {
        var keepAlive = CarLifeKeepAlive(nowNanos: 0)
        keepAlive.sent(nowNanos: 10 * second)
        XCTAssertEqual(keepAlive.poll(nowNanos: 10 * second), .init(), "没在投屏：不刷新")
        XCTAssertEqual(keepAlive.nextCheckNanos, 11 * second + 1, "没在投屏时只等心跳")

        keepAlive.setStreaming(true, nowNanos: 10 * second)
        XCTAssertTrue(keepAlive.streaming)
        XCTAssertEqual(keepAlive.nextCheckNanos, 11 * second + 1, "心跳先到")
        keepAlive.sent(nowNanos: 11 * second)
        XCTAssertEqual(keepAlive.nextCheckNanos, 11_500 * milli, "刷新先到")
        XCTAssertEqual(keepAlive.poll(nowNanos: 11_500 * milli - 1), .init(), "差 1 纳秒")
        XCTAssertEqual(keepAlive.poll(nowNanos: 11_500 * milli), .init(keyframe: true), "正好 1.5 秒")
        XCTAssertEqual(keepAlive.poll(nowNanos: 11_500 * milli), .init(), "要过了，重新计时")

        keepAlive.setStreaming(false, nowNanos: 12 * second)
        keepAlive.sent(nowNanos: 20 * second)
        XCTAssertEqual(keepAlive.poll(nowNanos: 20 * second), .init(), "暂停之后不再刷新")
    }

    func testAnyKeyframeRequestPostponesTheRefresh() {
        var keepAlive = CarLifeKeepAlive(nowNanos: 0)
        keepAlive.setStreaming(true, nowNanos: 0)
        keepAlive.sent(nowNanos: second)
        keepAlive.keyframeRequested(nowNanos: second)  // 比如网络积压时要的
        XCTAssertEqual(keepAlive.poll(nowNanos: 1_500 * milli), .init(), "半秒前刚要过")
        keepAlive.sent(nowNanos: 2_400 * milli)
        XCTAssertEqual(keepAlive.poll(nowNanos: 2_500 * milli), .init(keyframe: true))
    }

    func testRefreshIntervalIsConfigurableAndCanBeTurnedOff() {
        var slow = CarLifeKeepAlive(nowNanos: 0, keyframeIntervalNanos: 10 * second)
        slow.setStreaming(true, nowNanos: 0)
        slow.sent(nowNanos: 9 * second)
        XCTAssertEqual(slow.poll(nowNanos: 10 * second - 1), .init())
        XCTAssertEqual(slow.poll(nowNanos: 10 * second), .init(keyframe: true))

        var off = CarLifeKeepAlive(nowNanos: 0, keyframeIntervalNanos: nil)
        off.setStreaming(true, nowNanos: 0)
        off.sent(nowNanos: 100 * second)
        XCTAssertEqual(off.poll(nowNanos: 100 * second), .init(), "关掉了：投屏再久也不刷新")
        XCTAssertEqual(off.nextCheckNanos, 101 * second + 1, "只等心跳")

        // 间隔给成 0 或负数：按 1 纳秒算，「下一次」仍然在当前之后。
        var degenerate = CarLifeKeepAlive(nowNanos: 0, keyframeIntervalNanos: 0)
        degenerate.setStreaming(true, nowNanos: 0)
        XCTAssertEqual(degenerate.keyframeIntervalNanos, 1)
        _ = degenerate.poll(nowNanos: 5)
        XCTAssertGreaterThan(degenerate.nextCheckNanos, 5)
        XCTAssertEqual(CarLifeKeepAlive(nowNanos: 0).keyframeIntervalNanos, 1_500 * milli, "默认照参考实现")
    }

    /// 刷新的间隔从开始投屏那一刻算起，不从会话建立时算。
    func testRefreshIntervalCountsFromWhenStreamingStarts() {
        var keepAlive = CarLifeKeepAlive(nowNanos: 0)
        keepAlive.sent(nowNanos: 5 * second)
        keepAlive.setStreaming(true, nowNanos: 5 * second)
        XCTAssertEqual(keepAlive.poll(nowNanos: 5 * second), .init(), "会话建了 5 秒才开始投屏：不是立刻就到期")
        keepAlive.sent(nowNanos: 6 * second)
        XCTAssertEqual(keepAlive.poll(nowNanos: 6_500 * milli - 1), .init())
        XCTAssertEqual(keepAlive.poll(nowNanos: 6_500 * milli), .init(keyframe: true))

        // 已经在投屏时再说一次「开始」：不改计时。
        keepAlive.sent(nowNanos: 7_500 * milli)
        keepAlive.setStreaming(true, nowNanos: 7_900 * milli)
        XCTAssertEqual(keepAlive.poll(nowNanos: 8 * second), .init(keyframe: true), "仍按上一次要关键帧的时刻算")

        // 暂停再开始：从重新开始那一刻算。
        keepAlive.setStreaming(false, nowNanos: 8 * second)
        keepAlive.sent(nowNanos: 20 * second)
        keepAlive.setStreaming(true, nowNanos: 20 * second)
        XCTAssertEqual(keepAlive.poll(nowNanos: 20 * second), .init())
        XCTAssertEqual(keepAlive.nextCheckNanos, 21 * second + 1)
        keepAlive.sent(nowNanos: 21 * second)
        XCTAssertEqual(keepAlive.nextCheckNanos, 21_500 * milli)
    }

    /// 两处要关键帧的记录先后颠倒着到（一处在读循环里、一处在定时检查里）：以晚的那个时刻为准，不往回拨。
    func testAnEarlierKeyframeRequestDoesNotMoveTheRefreshBack() {
        var keepAlive = CarLifeKeepAlive(nowNanos: 0)
        keepAlive.setStreaming(true, nowNanos: 0)
        keepAlive.keyframeRequested(nowNanos: 2 * second)
        keepAlive.keyframeRequested(nowNanos: second)
        keepAlive.sent(nowNanos: 3 * second)
        XCTAssertEqual(keepAlive.poll(nowNanos: 3_400 * milli), .init(), "从第 2 秒起算，3.5 秒才到")
        XCTAssertEqual(keepAlive.poll(nowNanos: 3_500 * milli), .init(keyframe: true))
    }

    func testBothCanBeDueAtOnce() {
        var keepAlive = CarLifeKeepAlive(nowNanos: 0)
        keepAlive.setStreaming(true, nowNanos: 0)
        XCTAssertEqual(keepAlive.poll(nowNanos: 3 * second), .init(heartbeat: true, keyframe: true))
        XCTAssertEqual(keepAlive.poll(nowNanos: 3 * second), .init())
    }

    /// 不管中间发生什么，按「下一次该来看的时刻」来看，一定有事做；而且这个时刻总在当前之后——
    /// 定时器链不会原地打转，也不会漏。
    func testNextCheckIsAlwaysInTheFutureAndNeverIdle() {
        var generator = SeededGenerator()
        for _ in 0..<200 {
            var now = Int64.random(in: 0...(100 * second), using: &generator)
            let interval: Int64? = [nil, 1, 700 * milli, 1_500 * milli, 4 * second].randomElement(
                using: &generator)!
            var keepAlive = CarLifeKeepAlive(nowNanos: now, keyframeIntervalNanos: interval)
            for _ in 0..<200 {
                switch Int.random(in: 0..<6, using: &generator) {
                case 0: keepAlive.sent(nowNanos: now)
                case 1: keepAlive.keyframeRequested(nowNanos: now)
                case 2: keepAlive.setStreaming(Bool.random(using: &generator), nowNanos: now)
                case 3: now += Int64.random(in: 0...(3 * second), using: &generator)
                default:
                    _ = keepAlive.poll(nowNanos: now)
                    let next = keepAlive.nextCheckNanos
                    XCTAssertGreaterThan(next, now, "刚看过，下一次一定在之后")
                    var later = keepAlive
                    XCTAssertNotEqual(later.poll(nowNanos: next), .init(), "到了那个时刻一定有事做")
                    var justBefore = keepAlive
                    XCTAssertEqual(justBefore.poll(nowNanos: next - 1), .init(), "早 1 纳秒则没有")
                }
            }
        }
    }
}
