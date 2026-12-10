import XCTest

@testable import CastLinkPresentation

/// 屏上的短写法给旁白念的样子。
final class SpokenTextTests: XCTestCase {
    private let chinese = CastCopy.chineseSimplified
    private let english = CastCopy.english

    func testMiddleDotsBecomePausesAndUnitsAreSpelledOut() {
        XCTAssertEqual(chinese.spoken("正在投屏 · 1904 × 672 · 60 帧/秒"), "正在投屏，1904 乘 672，60 帧每秒")
        XCTAssertEqual(
            english.spoken("Casting · 1904 × 672 · 60 fps"), "Casting, 1904 by 672, 60 frames per second")
        XCTAssertEqual(chinese.spoken("6.2 Mbps · 积压 12 KB"), "6.2 兆比特每秒，积压 12 千字节")
        XCTAssertEqual(
            english.spoken("820 kbps · 40 ms queued"), "820 kilobits per second, 40 milliseconds queued")
        XCTAssertEqual(chinese.spoken("未在投屏"), "未在投屏", "没有可换的照原样")
    }

    func testOnlyWholeWordsAreTreatedAsUnits() {
        XCTAssertEqual(chinese.spoken("KBox · 3 KB"), "KBox，3 千字节")
        XCTAssertEqual(english.spoken("msg · 5 ms"), "msg, 5 milliseconds")
    }

    func testAMissingValueIsSpokenAsNotAvailable() {
        XCTAssertEqual(chinese.spoken(CastPresentation.missingValue), "暂无")
        XCTAssertEqual(english.spoken(CastPresentation.missingValue), "Not available")
    }

    /// 连接过程每一段左边的打勾、叉旁白不念：状态说成词；过不去时念那句人话，不念代号。
    func testStagesSayTheirStateInWords() {
        typealias Stage = CastHistoryDetail.Stage
        let done = Stage(id: 0, title: "准备连接", state: .done, value: "+1.7 秒 · 未发送热点", explanation: nil)
        XCTAssertEqual(done.spoken(chinese), "准备连接，完成，+1.7 秒，未发送热点")
        let failed = Stage(
            id: 1, title: "手机连接", state: .failed, value: "control_connect_timeout", explanation: "手机未发起连接")
        XCTAssertEqual(failed.spoken(chinese), "手机连接，失败，手机未发起连接")
        let failedWithoutWords = Stage(
            id: 1, title: "Phone Connection", state: .failed, value: "control_connect_timeout",
            explanation: nil)
        XCTAssertEqual(
            failedWithoutWords.spoken(english), "Phone Connection, Failed, control_connect_timeout")
        let going = Stage(id: 2, title: "配对验证", state: .inProgress, value: nil, explanation: nil)
        XCTAssertEqual(going.spoken(chinese), "配对验证，进行中")
        let later = Stage(id: 3, title: "传输画面", state: .notReached, value: nil, explanation: nil)
        XCTAssertEqual(later.spoken(chinese), "传输画面，\(chinese.notReached)")
    }
}
