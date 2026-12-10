import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Simulation
import XCTest

/// 演示模式里摆样子用的 MFi 证书情形（`-CastLinkDemo -CastLinkDemoCertificate <情形>`）：每个词让演示世界答什么，
/// 界面上那三处跟着画成什么样。模拟器里的截图靠它——钉住词和样子的对应，别截出来的不是说好的那一种。
final class DemoCertificateTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")
    private let utc = TimeZone(secondsFromGMT: 0)!
    /// 用例里固定的「此刻」
    private let now = Date(timeIntervalSince1970: 1_796_716_800)

    private func asked(_ word: String) -> DemoCertificate? {
        DemoCertificate(word: word)
    }

    /// 照这个词起一个演示世界，等车机出现，取这一刻的快照。
    private func snapshot(_ word: String) async throws -> (CastSnapshot, DemoCertificate) {
        let certificate = try XCTUnwrap(asked(word), word)
        let now = self.now
        let world = DemoWorld(clock: VirtualClock(), accessoryIdentity: { certificate.status(asOf: now) })
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == Self.easyConn }
        }
        return (await world.controller.snapshot, certificate)
    }

    private struct Look: Equatable {
        var issue: String?
        var listsCars: Bool
        var section: String?
        var detail: String?
        var buttons: [String] = []
        var about: String?
    }

    private func look(_ word: String) async throws -> Look {
        let (snapshot, certificate) = try await snapshot(word)
        let canImport = certificate.importer != nil
        let home = chinese.castHome(
            snapshot, receiverProtocol: Self.easyConn, manualProtocols: [Self.easyConn],
            canImportCertificate: canImport)
        let section = chinese.certificateSection(snapshot, canImport: canImport, now: now, timeZone: utc)
        return Look(
            issue: home.certificateIssue?.title, listsCars: !home.rows.isEmpty, section: section?.value,
            detail: section?.detail, buttons: section?.buttons.map(\.title) ?? [],
            about: chinese.certificateAbout(snapshot, canImport: canImport, now: now)?.value)
    }

    func testTheWordsAreTheOnesInTheDocument() {
        XCTAssertEqual(
            DemoCertificate.Kind.allCases.map(\.rawValue),
            ["bundled", "missing", "imported", "expired", "unreadable"])
        for kind in DemoCertificate.Kind.allCases {
            XCTAssertEqual(asked(kind.rawValue), DemoCertificate(kind))
        }
    }

    /// 给的不是那几个词：演示世界照旧不接这件事。
    func testWithoutAKnownWordTheDemoStaysAsItWas() {
        XCTAssertNil(asked("builtin"))
        XCTAssertNil(asked("Bundled"))
        XCTAssertNil(asked(""))
    }

    /// 自带证书的包：界面上哪里都没有证书，车机照列。
    func testBundledShowsNoCertificateAnywhere() async throws {
        let shown = try await look("bundled")
        XCTAssertEqual(shown, Look(issue: nil, listsCars: true, section: nil, detail: nil, about: nil))
        XCTAssertNil(asked("bundled")?.importer, "这种包不给导入的口子")
    }

    /// 不带证书的包的四种状态：三处都在。
    func testThePackagesThatImportShowAllThreePlaces() async throws {
        let missing = try await look("missing")
        XCTAssertEqual(
            missing,
            Look(
                issue: "尚未导入 MFi 证书", listsCars: false, section: "未导入", detail: nil, buttons: ["导入 MFi 证书"],
                about: "未导入"))
        let imported = try await look("imported")
        XCTAssertEqual(
            imported,
            Look(
                issue: nil, listsCars: true, section: "已导入", detail: "有效期至 2027年12月8日",
                buttons: ["更换 MFi 证书", "移除 MFi 证书"], about: "已导入"))
        let expired = try await look("expired")
        XCTAssertEqual(
            expired,
            Look(
                issue: nil, listsCars: true, section: "已过期", detail: "有效期至 2026年11月8日",
                buttons: ["更换 MFi 证书", "移除 MFi 证书"], about: "已过期"))
        let unreadable = try await look("unreadable")
        XCTAssertEqual(
            unreadable,
            Look(
                issue: "暂时无法读取 MFi 证书", listsCars: true, section: "暂时无法读取", detail: nil, buttons: ["重试"],
                about: "暂时无法读取"))
        for word in ["missing", "imported", "expired", "unreadable"] {
            XCTAssertNotNil(asked(word)?.importer, word)
        }
    }

    /// 摆样子的导入口子什么都不读、不存。
    func testTheDemoImporterTakesNothing() async throws {
        let importer = try XCTUnwrap(asked("missing")?.importer)
        let outcome = await importer.add(files: [URL(fileURLWithPath: "/nonexistent/picked-file")])
        XCTAssertEqual(outcome, AccessoryIdentityImportOutcome(problem: .nothingRecognized))
        await importer.discardDraft()
        let removed = await importer.remove()
        XCTAssertFalse(removed)
    }
}
