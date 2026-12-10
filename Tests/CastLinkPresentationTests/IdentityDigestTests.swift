import CastLinkCore
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 设备的编号（亿连车机的 `huid`）进诊断时不写原文，写短摘要：记录器写的时候换，
/// 落盘和导出时再把关一遍——别处写进来的、旧文件里已经有的原文，也出不了手机。
final class IdentityDigestTests: XCTestCase {
    private static let info = DiagnosticsInfo(
        app: "0.1.0 (1)", device: "iPhone15,2", system: "iOS 26.1", language: "zh-Hans",
        timeZone: "Asia/Shanghai")
    /// `HU-0001` 的 SHA‑256 前 8 位（拿 Python 的 hashlib 另算的）。
    private let digestOfHU0001 = "sha256:ca8c4161"

    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

    private func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "castlink-identity-digest-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func peer(identity: String?) -> DiagnosticsRecord.Peer {
        DiagnosticsRecord.Peer(
            sink: "easyconn.reverse", id: "192.168.43.77:10930", name: "我的车", identity: identity,
            lastUsed: nil)
    }

    /// 带着原文编号的三种记录：列表、开始、结束。
    private func recordsCarrying(_ identity: String) -> [DiagnosticsRecord] {
        var listed = DiagnosticsRecord(time: at(1), process: .app, kind: .receivers)
        listed.receivers = [peer(identity: identity), peer(identity: nil)]
        var started = DiagnosticsRecord(time: at(2), process: .app, kind: .sessionStarted)
        started.session = .init(
            peer: peer(identity: identity), source: "carplay.same-device", launch: "inApp")
        var ended = DiagnosticsRecord(time: at(3), process: .app, kind: .sessionEnded)
        ended.ending = .init(
            peer: peer(identity: identity), source: "carplay.same-device", cause: "stoppedInApp", failure: nil
        )
        return [listed, started, ended]
    }

    private func identities(in records: [DiagnosticsRecord]) -> [String?] {
        records.flatMap { record -> [String?] in
            (record.receivers ?? []).map(\.identity) + [record.session?.peer.identity]
                + [record.ending?.peer.identity]
        }
    }

    // MARK: 摘要本身

    func testTheSameIdentityAlwaysGivesTheSameShortDigestAndDifferentOnesDiffer() {
        XCTAssertEqual(IdentityDigest.of("HU-0001"), digestOfHU0001)
        XCTAssertEqual(IdentityDigest.of("HU-0001"), IdentityDigest.of("HU-0001"))
        XCTAssertEqual(IdentityDigest.of("HU-0002"), "sha256:c0aeb4a4")
        XCTAssertEqual(IdentityDigest.of("车机一号"), "sha256:a9264c58")
        XCTAssertFalse(IdentityDigest.of("HU-0001").contains("HU-0001"))
    }

    /// 去敏要做两遍（落盘一遍、导出一遍）：已经是摘要的不再变。
    func testADigestIsLeftAsItIs() {
        let once = IdentityDigest.of("HU-0001")
        XCTAssertEqual(IdentityDigest.of(once), once)
        XCTAssertTrue(IdentityDigest.isDigest(once))
    }

    /// 只有带着记号的才算摘要。原文恰好长得像十六进制的编号照样要换掉，不能当成摘要放过去。
    func testOnlyTheMarkedFormCountsAsADigest() {
        XCTAssertEqual(IdentityDigest.of("deadbeef"), "sha256:2baf1f40")
        for raw in [
            "deadbeef", "sha256:", "sha256:DEADBEEF", "sha256:deadbee", "sha256:deadbeef0", "sha256:deadbeeg",
            "SHA256:deadbeef", " sha256:deadbeef",
        ] {
            XCTAssertFalse(IdentityDigest.isDigest(raw), raw)
            XCTAssertNotEqual(IdentityDigest.of(raw), raw, raw)
            XCTAssertTrue(IdentityDigest.isDigest(IdentityDigest.of(raw)), raw)
        }
        XCTAssertEqual(IdentityDigest.of(""), "", "没有编号，不造一个出来")
    }

    // MARK: 进记录的每一条路

    func testTheRecorderWritesTheDigestNotTheIdentity() {
        let car = DiscoveredPeer(
            id: "192.168.43.77:10930", name: "我的车", sinkID: SinkID("easyconn.reverse"), identity: "HU-0001")
        XCTAssertEqual(DiagnosticsRecorder.peer(car).identity, digestOfHU0001)
        XCTAssertEqual(DiagnosticsRecorder.peer(car, lastUsed: true).identity, digestOfHU0001)
        let browser = DiscoveredPeer(id: "browser", name: "车机浏览器", sinkID: SinkID("browser.receiver"))
        XCTAssertNil(DiagnosticsRecorder.peer(browser).identity, "没有编号的还是没有")
    }

    /// 别处写进来的记录带着原文：落盘时换掉，文件里一个字节的原文都没有。
    func testTheFileNeverHoldsTheIdentity() throws {
        let directory = temporaryDirectory()
        let store = FileDiagnosticsStore(directory: directory, name: "app")
        recordsCarrying("HU-0001").forEach(store.append)

        XCTAssertEqual(
            identities(in: store.records()).compactMap { $0 }, Array(repeating: digestOfHU0001, count: 3),
            "列表、开始、结束三处都换了")
        store.flush()
        let file = try String(contentsOf: directory.appendingPathComponent("app.jsonl"), encoding: .utf8)
        XCTAssertFalse(file.contains("HU-0001"))
        XCTAssertTrue(file.contains(digestOfHU0001))
    }

    /// 旧版本写的文件里已经有原文（落盘时没换）。读回来还是原文，但导出的文件里是摘要。
    func testAnOldFileThatHoldsTheIdentityIsExportedWithTheDigest() throws {
        let directory = temporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var lines = Data()
        for record in recordsCarrying("HU-0001") {
            lines.append(try DiagnosticsCoding.encodeLine(record))
            lines.append(0x0A)
        }
        try lines.write(to: directory.appendingPathComponent("app.jsonl"))

        let store = FileDiagnosticsStore(directory: directory, name: "app", startsNewRun: false)
        XCTAssertTrue(identities(in: store.records()).contains("HU-0001"), "文件里的旧记录没人动过")

        let bundle = DiagnosticsBundle(exportedAt: at(10), info: Self.info, stores: [store])
        XCTAssertEqual(
            identities(in: bundle.records).compactMap { $0 }, Array(repeating: digestOfHU0001, count: 3))
        let exported = try XCTUnwrap(String(data: try bundle.encoded(), encoding: .utf8))
        XCTAssertFalse(exported.contains("HU-0001"))
        XCTAssertTrue(exported.contains(digestOfHU0001))
    }

    /// 同一台车在一份记录里处处是同一个值，两台车是两个值：读诊断的人照样分得清。
    func testTwoCarsStayDistinguishable() {
        let memory = InMemoryDiagnosticsStore()
        (recordsCarrying("HU-0001") + recordsCarrying("HU-0002")).forEach(memory.append)
        let exported = DiagnosticsBundle(exportedAt: at(10), info: Self.info, stores: [memory]).records
        let seen = identities(in: exported).compactMap { $0 }
        XCTAssertEqual(Set(seen), [digestOfHU0001, "sha256:c0aeb4a4"])
        XCTAssertEqual(seen.filter { $0 == digestOfHU0001 }.count, 3)
        // 名字、地址照旧是原文。
        XCTAssertEqual(exported.first?.receivers?.first?.name, "我的车")
        XCTAssertEqual(exported.first?.receivers?.first?.id, "192.168.43.77:10930")
    }
}
