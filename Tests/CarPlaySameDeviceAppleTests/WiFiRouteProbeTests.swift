#if canImport(Network)
import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlaySameDeviceApple

/// 「不发包问系统：走 Wi‑Fi 去车机，本机用哪个地址」。这几条跑在 Mac 上，问的是跑用例那台机器的系统——它连没连 Wi‑Fi
/// 用例管不着，所以只核和那无关的：结果只回一次、到点一定回、叫停就停、不该问的不问。
/// 用的地址是回环和文档专用的那一段（192.0.2.x），**一个包都不发**，也不碰这台机器的网络设置。
final class WiFiRouteProbeTests: XCTestCase {
    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [WiFiRouteProbe.Report] = []
        func add(_ report: WiFiRouteProbe.Report) { lock.withLock { list.append(report) } }
        var all: [WiFiRouteProbe.Report] { lock.withLock { list } }
    }

    /// 问一次，等它回结果；再多等一会儿，看它会不会回第二次。
    private func ask(
        _ host: String, port: UInt16 = 10930, timeout: TimeSpan = .seconds(2), cancelAtOnce: Bool = false
    ) -> [WiFiRouteProbe.Report] {
        let reports = Reports()
        let answered = expectation(description: "回了结果")
        answered.assertForOverFulfill = false
        let probe = WiFiRouteProbe(host: host, port: port, timeout: timeout) { report in
            reports.add(report)
            answered.fulfill()
        }
        probe.start()
        if cancelAtOnce { probe.cancel() }
        probe.start()
        wait(for: [answered], timeout: 10)
        let quiet = expectation(description: "之后没有第二次")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { quiet.fulfill() }
        wait(for: [quiet], timeout: 5)
        return reports.all
    }

    func testWhatIsNotAnIPv4AddressIsNotAsked() {
        for host in [
            "", "车机", "example.invalid", "::1", "fe80::1%en0", "192.168.43", "192.168.43.1:10930",
            "192.168.043.1",
        ] {
            let reports = ask(host)
            XCTAssertEqual(reports.map(\.outcome), [.notAsked], host)
        }
        XCTAssertEqual(ask("192.0.2.1", port: 0).map(\.outcome), [.notAsked], "端口是 0")
    }

    func testTheLoopbackIsNeverAnAnswerOverWiFi() {
        // 回环不在 Wi‑Fi 上：系统要么说不通，要么（万一给了）读出来的是 127 开头、不算数。
        let reports = ask("127.0.0.1")
        XCTAssertEqual(reports.count, 1, "结果只回一次")
        if case .answered = reports.first?.outcome { XCTFail("回环不该有「走 Wi‑Fi 的本机地址」：\(reports)") }
        XCTAssertNotEqual(reports.first?.outcome, .notAsked)
        XCTAssertNotEqual(reports.first?.outcome, .cancelled)
    }

    func testItAnswersExactlyOnceAndWithinTheTimeLimit() {
        // 跑用例的机器连没连 Wi‑Fi 不知道：连着是 `answered`，没连是 `unsatisfied`，都行——核的是只回一次、没拖过时限。
        let reports = ask("192.0.2.1", timeout: .seconds(2))
        XCTAssertEqual(reports.count, 1, "结果只回一次：\(reports)")
        let report = try? XCTUnwrap(reports.first)
        XCTAssertLessThan(report?.milliseconds ?? .max, 4_000)
        XCTAssertGreaterThanOrEqual(report?.milliseconds ?? -1, 0)
        if case .answered(let address, _)? = report?.outcome {
            XCTAssertEqual(address.split(separator: ".").count, 4, "点分的四段")
            XCTAssertFalse(address.hasPrefix("127."))
        }
    }

    func testATimeLimitOfZeroStillAnswersOnce() {
        let reports = ask("192.0.2.1", timeout: .milliseconds(0))
        XCTAssertEqual(reports.count, 1, "\(reports)")
        XCTAssertNotEqual(reports.first?.outcome, .notAsked)
    }

    func testBeingCancelledAnswersOnceAndStartingAgainDoesNothing() {
        let reports = ask("192.0.2.1", timeout: .seconds(5), cancelAtOnce: true)
        XCTAssertEqual(reports.count, 1, "叫停之后只有一个结果，再 start 也不重新问：\(reports)")
        XCTAssertLessThan(reports.first?.milliseconds ?? .max, 2_000, "叫停不用等到时限")

        // 还没开始就叫停：结果是「被叫停」，之后 start 不问。
        let log = Reports()
        let probe = WiFiRouteProbe(host: "192.0.2.1", port: 10930, timeout: .seconds(5)) { log.add($0) }
        probe.cancel()
        probe.start()
        XCTAssertEqual(log.all.map(\.outcome), [.cancelled])
    }

    func testTheAsyncFormReturnsAndFollowsTaskCancellation() async {
        let notAsked = await WiFiRouteProbe.ask(host: "不是地址", port: 10930, timeout: .seconds(2))
        XCTAssertEqual(notAsked.outcome, .notAsked)

        let once = await WiFiRouteProbe.ask(host: "127.0.0.1", port: 10930, timeout: .seconds(2))
        if case .answered = once.outcome { XCTFail("回环不该有答案") }

        // 等着的任务被取消：这边跟着叫停，马上回来（不等 30 秒的时限）。
        let began = Date()
        let report = await withTaskGroup(of: WiFiRouteProbe.Report.self) { group -> WiFiRouteProbe.Report? in
            group.addTask { await WiFiRouteProbe.ask(host: "192.0.2.1", port: 10930, timeout: .seconds(30)) }
            group.cancelAll()
            return await group.next()
        }
        XCTAssertNotNil(report)
        XCTAssertLessThan(Date().timeIntervalSince(began), 10, "取消之后没有拖到时限：\(String(describing: report))")
    }

    /// 早有了结果的探针当场就放得掉，不拖到时限到点（时限给 60 秒，结果是当场的）。
    func testAProbeThatAnsweredEarlyIsReleasedWithoutWaitingForTheTimeLimit() {
        final class Watched: @unchecked Sendable {
            weak var probe: WiFiRouteProbe?
        }
        let watched = Watched()
        let answered = expectation(description: "回了结果")
        do {
            let probe = WiFiRouteProbe(host: "192.0.2.1", port: 10930, timeout: .seconds(60)) { _ in
                answered.fulfill()
            }
            watched.probe = probe
            probe.start()
            probe.cancel()
        }
        wait(for: [answered], timeout: 10)
        // 连接撤掉是在探针自己的队列上收尾的，给它一点工夫；最多等 3 秒，远小于 60 秒的时限。
        var tries = 0
        while watched.probe != nil, tries < 60 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            tries += 1
        }
        XCTAssertNil(watched.probe, "有了结果之后没有东西还握着它")
    }

    func testOnlyAFullDottedAddressIsRead() {
        XCTAssertEqual(WiFiRouteProbe.octets("192.168.43.1"), [192, 168, 43, 1])
        XCTAssertEqual(WiFiRouteProbe.octets("10.0.0.255"), [10, 0, 0, 255])
        XCTAssertEqual(WiFiRouteProbe.octets("0.0.0.0"), [0, 0, 0, 0])
        // 系统的构造函数收这些简写和怪写法（「192.168.43」当成 192.168.0.43）；我们不收。
        for odd in [
            "192.168.43", "192.168", "1", "192.168.43.1.2", "192.168.43.256", "192.168.43.", ".168.43.1",
            "192.168.043.1", "192.168.43.1 ", " 192.168.43.1", "192.168.43.１", "0x7f.0.0.1", "192.168.-1.1",
            "1921.68.43.1", "",
        ] {
            XCTAssertNil(WiFiRouteProbe.octets(odd), odd)
        }
    }

    func testOnlyAPlainUnicastAddressIsWrittenOut() {
        XCTAssertEqual(WiFiRouteProbe.dotted([192, 168, 43, 2]), "192.168.43.2")
        XCTAssertEqual(WiFiRouteProbe.dotted([10, 0, 0, 1]), "10.0.0.1")
        XCTAssertNil(WiFiRouteProbe.dotted([127, 0, 0, 1]), "回环")
        XCTAssertNil(WiFiRouteProbe.dotted([224, 0, 0, 251]), "组播")
        XCTAssertNil(WiFiRouteProbe.dotted([255, 255, 255, 255]))
        XCTAssertNil(WiFiRouteProbe.dotted([0, 0, 0, 0]))
        XCTAssertNil(WiFiRouteProbe.dotted([192, 168, 43]))
        XCTAssertNil(WiFiRouteProbe.dotted([192, 168, 43, 2, 1]))
    }
}
#endif
