import CastLinkPresentation
import XCTest

/// 设置页「版本」和诊断开头显示的那一行：提交号 + 编译时间，不是 `0.1.0`。
final class AppBuildStampTests: XCTestCase {
    private let versions: [String: Any] = ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1"]

    private func stamp(commit: Any? = nil, time: Any? = nil) -> AppBuildStamp {
        var info = versions
        info[AppBuildStamp.commitKey] = commit
        info[AppBuildStamp.buildTimeKey] = time
        return AppBuildStamp(info: info)
    }

    func testShowsTheCommitAndWhenItWasBuilt() {
        let built = stamp(commit: "a1b2c3d", time: "2027-01-15T08:00")
        XCTAssertEqual(built.display, "a1b2c3d · 2027-01-15 08:00")
        XCTAssertEqual(built.commit, "a1b2c3d")
        XCTAssertEqual(built.builtAt, "2027-01-15 08:00", "脚本给的是不带空格的，显示时换回空格")
        XCTAssertFalse(built.display.contains("0.1.0"), "版本号不再显示")
    }

    /// 设置页那一行放不下年份：短写法不带年，别的一样；诊断开头用的完整写法带年。
    func testTheShortFormDropsTheYear() {
        let built = stamp(commit: "a1b2c3d", time: "2027-01-15T08:00")
        XCTAssertEqual(built.shortDisplay, "a1b2c3d · 01-15 08:00")
        XCTAssertEqual(built.display, "a1b2c3d · 2027-01-15 08:00")
        XCTAssertEqual(stamp(time: "2027-01-15T08:00").shortDisplay, "01-15 08:00")
        XCTAssertEqual(stamp(commit: "a1b2c3d").shortDisplay, "a1b2c3d")
        XCTAssertEqual(stamp().shortDisplay, "0.1.0 (1)", "没有构建信息时一样退回版本号")
        XCTAssertEqual(stamp(commit: "a1b2c3d", time: "今天上午").shortDisplay, "a1b2c3d · 今天上午", "认不出年份的原样留着")
    }

    func testUncommittedChangesKeepTheirMark() {
        XCTAssertEqual(
            stamp(commit: "a1b2c3d+", time: "2027-01-15T08:00").display, "a1b2c3d+ · 2027-01-15 08:00")
    }

    func testWithOnlyOneOfTheTwoItShowsThatOne() {
        XCTAssertEqual(stamp(commit: "a1b2c3d").display, "a1b2c3d")
        XCTAssertEqual(stamp(time: "2027-01-15T08:00").display, "2027-01-15 08:00")
    }

    /// 直接在 Xcode 里点运行：构建设置是空的，退回原来的版本号。构建设置没被替换（`$(…)` 原样进了
    /// Info.plist）、只有空白、类型不对，也都当没给。
    func testWithoutABuildStampItFallsBackToTheVersion() {
        XCTAssertEqual(stamp().display, "0.1.0 (1)")
        XCTAssertEqual(stamp(commit: "", time: "  ").display, "0.1.0 (1)")
        XCTAssertEqual(
            stamp(commit: "$(CASTLINK_GIT_COMMIT)", time: "$(CASTLINK_BUILD_TIME)").display, "0.1.0 (1)")
        XCTAssertEqual(stamp(commit: 7, time: 8).display, "0.1.0 (1)")
        XCTAssertEqual(AppBuildStamp(info: [:]).display, "? (?)")
    }

    func testSurroundingWhitespaceIsTrimmed() {
        XCTAssertEqual(
            stamp(commit: " a1b2c3d\n", time: " 2027-01-15T08:00 ").display, "a1b2c3d · 2027-01-15 08:00")
    }
}
