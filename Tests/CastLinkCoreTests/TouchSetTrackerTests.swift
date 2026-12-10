import CastLinkCore
import XCTest

/// 全量触点快照 → 每根手指的相位事件（浏览器接收端与 CarLife 共用的纯状态机）。
final class TouchSetTrackerTests: XCTestCase {
    private func point(_ x: Double, _ y: Double) -> NormalizedPoint { NormalizedPoint(x: x, y: y) }

    private func touch(_ phase: TouchEvent.Phase, _ x: Double, _ y: Double, _ id: Int) -> InputEvent {
        .touch(TouchEvent(phase: phase, point: point(x, y), pointerID: id))
    }

    func testSingleFingerLifecycle() {
        var tracker = TouchSetTracker()
        XCTAssertEqual(tracker.update([(0, point(0.1, 0.2))]), [touch(.began, 0.1, 0.2, 0)])
        XCTAssertEqual(tracker.update([(0, point(0.3, 0.2))]), [touch(.moved, 0.3, 0.2, 0)])
        XCTAssertEqual(tracker.update([(0, point(0.3, 0.2))]), [], "位置没变不产生事件")
        XCTAssertEqual(tracker.update([]), [touch(.ended, 0.3, 0.2, 0)], "抬起落在最后的位置")
        XCTAssertEqual(tracker.update([]), [], "已经抬起不重复上报")
    }

    func testTwoFingersKeepIdentity() {
        var tracker = TouchSetTracker()
        _ = tracker.update([(0, point(0.2, 0.5))])
        XCTAssertEqual(
            tracker.update([(0, point(0.2, 0.5)), (1, point(0.8, 0.5))]),
            [touch(.began, 0.8, 0.5, 1)], "第二指落下，第一指不动则不产生事件")
        XCTAssertEqual(
            tracker.update([(1, point(0.7, 0.5)), (0, point(0.3, 0.5))]),
            [touch(.moved, 0.3, 0.5, 0), touch(.moved, 0.7, 0.5, 1)], "同批事件按手指编号升序")
        XCTAssertEqual(
            tracker.update([(0, point(0.3, 0.5))]), [touch(.ended, 0.7, 0.5, 1)],
            "抬起一指不影响另一指")
    }

    func testEndedComesBeforeBeganInSameSnapshot() {
        var tracker = TouchSetTracker()
        _ = tracker.update([(0, point(0.1, 0.1))])
        XCTAssertEqual(
            tracker.update([(1, point(0.9, 0.9))]),
            [touch(.ended, 0.1, 0.1, 0), touch(.began, 0.9, 0.9, 1)])
    }

    func testDuplicateIDsLastWins() {
        var tracker = TouchSetTracker()
        XCTAssertEqual(
            tracker.update([(0, point(0.1, 0.1)), (0, point(0.4, 0.4))]),
            [touch(.began, 0.4, 0.4, 0)])
    }

    func testResetEndsEveryHeldFingerInOrder() {
        var tracker = TouchSetTracker()
        _ = tracker.update([(2, point(0.2, 0.2)), (0, point(0.1, 0.1)), (1, point(0.3, 0.3))])
        XCTAssertEqual(
            tracker.reset(),
            [touch(.ended, 0.1, 0.1, 0), touch(.ended, 0.3, 0.3, 1), touch(.ended, 0.2, 0.2, 2)])
        XCTAssertEqual(tracker.reset(), [])
    }
}
