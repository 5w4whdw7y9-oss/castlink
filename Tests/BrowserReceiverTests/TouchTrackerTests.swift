import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

final class TouchTrackerTests: XCTestCase {

    private func tags(_ events: [InputEvent]) -> [String] {
        events.compactMap {
            if case .touch(let t) = $0 { return "\(t.phase):\(t.pointerID)" }
            return nil
        }
    }

    private func points(_ events: [InputEvent]) -> [[Double]] {
        events.compactMap {
            if case .touch(let t) = $0 { return [t.point.x, t.point.y] }
            return nil
        }
    }

    private func onlyPhases(_ events: [InputEvent]) -> [String] {
        events.compactMap {
            if case .touch(let t) = $0 { return "\(t.phase)" }
            return nil
        }
    }

    func testBeganMovedEnded() {
        var tracker = TouchTracker()
        let down = tracker.update([BrowserWire.Touch(id: 1, x: 0.1, y: 0.1)])
        XCTAssertEqual(onlyPhases(down), ["began"])

        let move = tracker.update([BrowserWire.Touch(id: 1, x: 0.2, y: 0.1)])
        XCTAssertEqual(onlyPhases(move), ["moved"])

        let up = tracker.update([])
        XCTAssertEqual(onlyPhases(up), ["ended"])
    }

    func testNoMoveWhenUnchanged() {
        var tracker = TouchTracker()
        _ = tracker.update([BrowserWire.Touch(id: 1, x: 0.5, y: 0.5)])
        let same = tracker.update([BrowserWire.Touch(id: 1, x: 0.5, y: 0.5)])
        XCTAssertTrue(same.isEmpty, "坐标未变不应产生 moved")
    }

    func testMultiFingerDeterministicOrder() {
        var tracker = TouchTracker()
        let events = tracker.update([
            BrowserWire.Touch(id: 2, x: 0.2, y: 0.2),
            BrowserWire.Touch(id: 1, x: 0.1, y: 0.1),
        ])
        // began 按浏览器 id 升序分配槽位：id 1 → 槽 0，id 2 → 槽 1。
        XCTAssertEqual(tags(events), ["began:0", "began:1"])
        XCTAssertEqual(points(events), [[0.1, 0.1], [0.2, 0.2]])
    }

    func testMixedBeganEndedMovedInOneUpdate() {
        var tracker = TouchTracker()
        _ = tracker.update([
            BrowserWire.Touch(id: 1, x: 0.1, y: 0.1),
            BrowserWire.Touch(id: 2, x: 0.2, y: 0.2),
        ])
        // 1 移动、2 抬起、3 新按。
        let events = tracker.update([
            BrowserWire.Touch(id: 1, x: 0.15, y: 0.1),
            BrowserWire.Touch(id: 3, x: 0.3, y: 0.3),
        ])
        // ended 在前（腾出槽 1），然后按 id 升序：id 1 在槽 0 移动、id 3 复用槽 1。
        XCTAssertEqual(tags(events), ["ended:1", "moved:0", "began:1"])
    }

    func testResetEndsAllHeld() {
        var tracker = TouchTracker()
        _ = tracker.update([
            BrowserWire.Touch(id: 5, x: 0.5, y: 0.5),
            BrowserWire.Touch(id: 1, x: 0.1, y: 0.1),
        ])
        let ended = tracker.reset()
        XCTAssertEqual(tags(ended), ["ended:0", "ended:1"])
        XCTAssertEqual(points(ended), [[0.1, 0.1], [0.5, 0.5]], "各自带着最后的坐标")
        // reset 后再次 reset 无事件。
        XCTAssertTrue(tracker.reset().isEmpty)
    }

    /// 真 Chrome 的触点 id（实测）：鼠标恒为 1；触摸从 2 起每按一次递增、永不回头。
    /// 内容源按槽位寻址（CarPlay HID 只有 0、1 两个槽），所以单指必须永远落在槽 0。
    func testBrowserPointerIDsMapToLowestFreeSlot() {
        var tracker = TouchTracker()
        // 鼠标点一下。
        XCTAssertEqual(tags(tracker.update([BrowserWire.Touch(id: 1, x: 0.5, y: 0.5)])), ["began:0"])
        XCTAssertEqual(tags(tracker.update([])), ["ended:0"])
        // 手指一次次点：id 一路涨上去，槽位始终是 0。
        for id in [2, 3, 4, 250, 300, 70000, 2_000_000_000] {
            XCTAssertEqual(
                tags(tracker.update([BrowserWire.Touch(id: id, x: 0.3, y: 0.3)])), ["began:0"], "id \(id)")
            XCTAssertEqual(tags(tracker.update([BrowserWire.Touch(id: id, x: 0.4, y: 0.3)])), ["moved:0"])
            XCTAssertEqual(tags(tracker.update([])), ["ended:0"])
        }
    }

    func testSecondFingerTakesSlotOneAndSlotsAreReused() {
        var tracker = TouchTracker()
        _ = tracker.update([BrowserWire.Touch(id: 8, x: 0.1, y: 0.1)])
        // 第二根手指（id 更大）按下 → 槽 1。
        let two = tracker.update([
            BrowserWire.Touch(id: 8, x: 0.1, y: 0.1), BrowserWire.Touch(id: 9, x: 0.9, y: 0.9),
        ])
        XCTAssertEqual(tags(two), ["began:1"])
        // 第一根抬起：槽 0 空出来，第二根仍在槽 1（按着的手指不能中途换槽）。
        XCTAssertEqual(
            tags(tracker.update([BrowserWire.Touch(id: 9, x: 0.8, y: 0.9)])), ["ended:0", "moved:1"])
        // 再按下一根新手指：拿到空闲的最小槽 0，哪怕它的浏览器 id 比槽 1 上那根还大。
        let again = tracker.update([
            BrowserWire.Touch(id: 9, x: 0.8, y: 0.9), BrowserWire.Touch(id: 10, x: 0.2, y: 0.2),
        ])
        XCTAssertEqual(tags(again), ["began:0"])
        XCTAssertEqual(tags(tracker.reset()), ["ended:0", "ended:1"])
    }

    func testNegativeAndHugeIDsAreJustLabels() {
        var tracker = TouchTracker()
        let events = tracker.update([
            BrowserWire.Touch(id: Int.max, x: 0.9, y: 0.9), BrowserWire.Touch(id: Int.min, x: 0.1, y: 0.1),
        ])
        XCTAssertEqual(tags(events), ["began:0", "began:1"])
        XCTAssertEqual(tags(tracker.update([])), ["ended:0", "ended:1"])
    }

    func testMoreFingersThanSlotsAreIgnoredUntilASlotFrees() {
        var tracker = TouchTracker()
        let ten = (0..<10).map { BrowserWire.Touch(id: 100 + $0, x: 0.5, y: 0.5) }
        XCTAssertEqual(tags(tracker.update(ten)), (0..<10).map { "began:\($0)" })
        // 第 11 根：没有槽位，不产生事件，它之后的移动与抬起也都没有事件。
        XCTAssertTrue(tracker.update(ten + [BrowserWire.Touch(id: 999, x: 0.2, y: 0.2)]).isEmpty)
        XCTAssertTrue(tracker.update(ten + [BrowserWire.Touch(id: 999, x: 0.3, y: 0.2)]).isEmpty)
        XCTAssertTrue(tracker.update(ten).isEmpty)
        // 抬起槽 4 上那根后再按一根新的：新手指拿到腾出来的槽 4。
        let nine = ten.filter { $0.id != 104 }
        XCTAssertEqual(tags(tracker.update(nine)), ["ended:4"])
        XCTAssertEqual(
            tags(tracker.update(nine + [BrowserWire.Touch(id: 1000, x: 0.2, y: 0.2)])), ["began:4"])
    }

    func testEndedUsesLastKnownPoint() {
        var tracker = TouchTracker()
        _ = tracker.update([BrowserWire.Touch(id: 1, x: 0.7, y: 0.3)])
        let up = tracker.update([])
        guard case .touch(let t)? = up.first else { return XCTFail("应有 ended") }
        XCTAssertEqual(t.point.x, 0.7, accuracy: 1e-9)
        XCTAssertEqual(t.point.y, 0.3, accuracy: 1e-9)
    }

    /// 页面拿滚轮 / 触控板合成的两根手指，编号是 -1、-2（真指针的编号不是负数，撞不上）。它们照样一根一根来：
    /// 各占一槽，各有各的按下、移动、抬起；中间插进来一根真手指（编号 5）时页面先把合成的两根收掉，槽空出来给它。
    /// 页面那一头的行为在真 Chrome 里验（`Tools/browser-e2e/run.mjs` 的 `exerciseWheel`），门禁不跑；这里守住
    /// 手机这一头认负数编号。
    func testTheTwoFingersSynthesizedFromTheWheelAreTrackedUnderTheirNegativeIDs() {
        var tracker = TouchTracker()
        let left = { (x: Double) in BrowserWire.Touch(id: -1, x: x, y: 0.5) }
        let right = { (x: Double) in BrowserWire.Touch(id: -2, x: x, y: 0.5) }
        // 页面一根一根按下：先 -1，再 -2。
        XCTAssertEqual(tags(tracker.update([left(0.4)])), ["began:0"])
        XCTAssertEqual(tags(tracker.update([left(0.4), right(0.6)])), ["began:1"])
        // 张开：页面先挪 -1、再挪 -2，各发一份全量。
        let firstMove = tracker.update([left(0.35), right(0.6)])
        XCTAssertEqual(tags(firstMove), ["moved:0"])
        XCTAssertEqual(points(firstMove), [[0.35, 0.5]])
        let secondMove = tracker.update([left(0.35), right(0.65)])
        XCTAssertEqual(tags(secondMove), ["moved:1"])
        XCTAssertEqual(points(secondMove), [[0.65, 0.5]])
        // 抬起：先 -1，再 -2，各在自己最后的位置。
        let firstLift = tracker.update([right(0.65)])
        XCTAssertEqual(tags(firstLift), ["ended:0"])
        XCTAssertEqual(points(firstLift), [[0.35, 0.5]])
        XCTAssertEqual(tags(tracker.update([])), ["ended:1"])
        // 槽都空出来了：随后的真手指从 0 号槽起。
        XCTAssertEqual(tags(tracker.update([BrowserWire.Touch(id: 5, x: 0.5, y: 0.3)])), ["began:0"])
    }
}
