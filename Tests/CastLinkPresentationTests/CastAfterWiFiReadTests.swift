import XCTest

@testable import CastLinkPresentation

/// 冷启动时 Wi‑Fi 还没读出来就点了「开始投屏」：连点不投两回。
final class CastAfterWiFiReadTests: XCTestCase {
    func testASecondTapWhileReadingStartsNoSecondReadAndCastsOnce() {
        var gate = CastAfterWiFiRead<String>()
        XCTAssertTrue(gate.tapped("我的车"), "头一下：起一趟读")
        XCTAssertFalse(gate.tapped("我的车"), "读着又点：不另起")
        XCTAssertEqual(gate.readFinished(), "我的车")
        XCTAssertNil(gate.readFinished(), "同一趟不投两回")
    }

    func testTheLastTappedCarIsTheOneCast() {
        var gate = CastAfterWiFiRead<String>()
        XCTAssertTrue(gate.tapped("我的车"))
        XCTAssertFalse(gate.tapped("家里的测试台"), "改点另一台：只换目标")
        XCTAssertEqual(gate.readFinished(), "家里的测试台")
    }

    func testDoingSomethingElseWhileReadingCastsNothing() {
        var gate = CastAfterWiFiRead<String>()
        XCTAssertTrue(gate.tapped("我的车"))
        gate.cancel()
        XCTAssertNil(gate.readFinished(), "读着的时候点了停止：读完不投")
    }

    /// 停了又点：再起一趟读；两趟谁先读完谁投，另一趟什么都不做。
    func testTappingAgainAfterCancellingStillCastsOnlyOnce() {
        var gate = CastAfterWiFiRead<String>()
        XCTAssertTrue(gate.tapped("我的车"))
        gate.cancel()
        XCTAssertTrue(gate.tapped("家里的测试台"))
        XCTAssertEqual(gate.readFinished(), "家里的测试台")
        XCTAssertNil(gate.readFinished())
    }
}
