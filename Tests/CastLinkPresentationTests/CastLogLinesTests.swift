import CastLinkAppCore
import CastLinkCore
import XCTest

@testable import CastLinkPresentation

/// 「查看日志」那一页（`CastHistoryDetail.logLines`）：这一遍投屏记下的每一条，原样，带钟点。
final class CastLogLinesTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    /// 2027-01-15 08:00:00 UTC。
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!

    private func record(_ kind: DiagnosticsRecord.Kind, at seconds: Double) -> DiagnosticsRecord {
        DiagnosticsRecord(time: start + seconds, process: .app, kind: kind)
    }

    private func note(_ topic: String, at seconds: Double, _ fields: [(String, String)] = [])
        -> DiagnosticsRecord
    {
        var note = record(.note, at: seconds)
        note.note = .init(topic: topic, fields: fields.map { .init(name: $0.0, value: $0.1) })
        return note
    }

    /// 一遍走到出画面的车载界面：开始之前记的本机地址、开始、手机来连、第一帧、结束。
    private var cast: [DiagnosticsRecord] {
        var started = record(.sessionStarted, at: 10.01)
        started.session = .init(
            peer: .init(
                sink: "browser.receiver", id: "browser", name: "Browser", identity: nil, lastUsed: nil),
            source: "carplay.same-device", launch: "inApp")
        return [
            record(.launched, at: 0),
            note("carplay.same_device.local_address", at: 9.99, [("kind", "wifi"), ("interface", "en0")]),
            note(
                "cast.start", at: 10,
                [("n", "1"), ("source", "carplay.same-device"), ("sink", "browser.receiver")]),
            started,
            note("carplay.iap2.session_requested", at: 11.7, [("wifi", "1"), ("secured", "1")]),
            note("carplay.receiver.control", at: 11.767, [("event", "accepted"), ("conn", "1")]),
            note("cast.picture.first", at: 11.884, [("n", "1"), ("afterMs", "1884")]),
            note("cast.end", at: 130.5, [("n", "1"), ("cause", "stoppedInApp"), ("frames", "1437")]),
        ]
    }

    private func detail(timeZone: TimeZone? = nil) throws -> CastHistoryDetail {
        try XCTUnwrap(chinese.castHistory(cast, now: start + 200, timeZone: timeZone ?? utc).first).detail
    }

    /// 一行一条，先后就是记下的先后；钟点精确到毫秒，相对秒数从这一遍开始算，原文是「主题 字段=值」。
    func testEachRecordOfTheCastIsOneLineWithItsClockTime() throws {
        let lines = try detail().logLines
        XCTAssertEqual(lines.map(\.id), Array(0..<7))
        XCTAssertEqual(
            lines.map { [$0.time, $0.offset, $0.text] },
            [
                ["08:00:09.990", "-0.0", "carplay.same_device.local_address kind=wifi interface=en0"],
                ["08:00:10.000", "+0.0", "cast.start n=1 source=carplay.same-device sink=browser.receiver"],
                [
                    "08:00:10.010", "+0.0",
                    "[sessionStarted] sink=browser.receiver source=carplay.same-device",
                ],
                ["08:00:11.700", "+1.7", "carplay.iap2.session_requested wifi=1 secured=1"],
                ["08:00:11.767", "+1.8", "carplay.receiver.control event=accepted conn=1"],
                ["08:00:11.884", "+1.9", "cast.picture.first n=1 afterMs=1884"],
                ["08:02:10.500", "+120.5", "cast.end n=1 cause=stoppedInApp frames=1437"],
            ])
    }

    /// 和「复制本次原始记录」是同一批、同一种写法：每一行去掉钟点就是 `rawText` 里的那一行。
    func testTheLinesAreTheRawTextWithTheClockTimeInFront() throws {
        let detail = try detail()
        XCTAssertEqual(
            detail.logLines.map { "\($0.offset) \($0.text)" }.joined(separator: "\n"), detail.rawText)
        XCTAssertFalse(detail.rawText.isEmpty)
    }

    /// 阶段那一条带上接收端那头的画面和内容源在忙的事：看不到手机屏幕时，从这里知道界面那几秒说的是什么。
    func testThePhaseLineSaysWhatTheCarShowsAndWhatTheSourceIsDoing() {
        var phase = record(.phase, at: 70)
        phase.phase = .init(
            name: "streaming", format: "1904x672@60 h264", reconnects: 0, audio: "playing", presence: "away",
            activity: "recallingPhone")
        XCTAssertEqual(
            CastHistoryParser.lineText(phase),
            "[phase] phase=streaming reconnects=0 presence=away activity=recallingPhone")
        phase.phase = .init(name: "starting", reconnects: 0)
        XCTAssertEqual(CastHistoryParser.lineText(phase), "[phase] phase=starting reconnects=0")
    }

    /// 钟点按手机当地的时区写（和手机上看到的时间、系统日志里的时间对得上）。
    func testTheClockTimeIsInTheGivenTimeZone() throws {
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        XCTAssertEqual(try detail(timeZone: shanghai).logLines.first?.time, "16:00:09.990")
        XCTAssertEqual(try detail(timeZone: shanghai).logLines.last?.time, "16:02:10.500")
    }
}
