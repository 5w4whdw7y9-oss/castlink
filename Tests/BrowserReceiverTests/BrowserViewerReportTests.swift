import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 接收页自报播放情况：车机浏览器接不了调试器，手机这头靠它知道对面有没有在放。
final class BrowserViewerReportTests: XCTestCase {
    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [BrowserWire.ViewerReport] = []
        func add(_ report: BrowserWire.ViewerReport) { lock.withLock { items.append(report) } }
        var all: [BrowserWire.ViewerReport] { lock.withLock { items } }
    }

    private func makeSession(_ reports: Reports) -> (GatedBrowserChannel, BrowserReceiverSession) {
        let channel = GatedBrowserChannel()
        let session = BrowserReceiverSession(
            channel: channel,
            format: BrowserReceiverSession.VideoFormat(
                codec: "h264", descriptionBase64: "", width: 1280, height: 720, fps: 30, name: "t"),
            videoBytes: .annexB, nowMicros: { 0 }, onReport: { reports.add($0) })
        Task { await session.run() }
        return (channel, session)
    }

    func testReportsReachTheCallbackInOrder() async throws {
        let reports = Reports()
        let (channel, session) = makeSession(reports)
        channel.push(
            #"{"type":"report","viewer":"v","decoder":"webcodecs","codec":"avc1.42c01f","framesShown":10}"#)
        channel.push(
            #"{"type":"report","viewer":"v","decoder":"webcodecs","codec":"avc1.42c01f","framesShown":70}"#)
        try await eventually("两份自报都交到回调") { reports.all.count == 2 }
        XCTAssertEqual(reports.all.map(\.framesShown), [10, 70])
        XCTAssertEqual(reports.all.first?.codec, "avc1.42c01f")
        _ = session
    }

    /// 自报只是旁路信息：不要关键帧、不产生输入事件、不往回发东西。
    func testReportHasNoSideEffects() async throws {
        let reports = Reports()
        let (channel, session) = makeSession(reports)
        let inputs = RecordedInputs()
        Task {
            for await event in session.inputEvents { inputs.record(event) }
        }
        try await eventually("hello 已发出") { channel.deliveredCount == 1 }
        channel.push(#"{"type":"report","viewer":"v","decoder":"mse","framesIn":5}"#)
        try await eventually("自报交到回调") { reports.all.count == 1 }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(inputs.all.count, 0, "自报不该变成输入事件")
        XCTAssertEqual(channel.deliveredCount, 1, "自报不该引出任何回包")
    }

    /// 没人听自报时（没给回调）照常工作。
    func testReportWithoutACallbackIsIgnored() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        let before = fixture.channel.deliveredCount
        fixture.channel.push(#"{"type":"report","viewer":"v","decoder":"mse"}"#)
        fixture.channel.push(#"{"type":"ping","t0":1}"#)
        try await eventually("后面的消息照常处理") { fixture.channel.deliveredCount == before + 1 }
    }

    func testPageSendsTheReportPeriodically() {
        let page = BrowserReceiverPage.html
        XCTAssertTrue(page.contains("type:'report'"), "接收页应当自报播放情况")
        for field in [
            "decoder:", "secure:", "visible:", "codec:", "framesIn:", "framesShown:", "audio:",
            "audioPlayed:",
            "errors:", "lastError:", "status:",
        ] {
            XCTAssertTrue(page.contains(field), "自报里应带 \(field)")
        }
    }
}
