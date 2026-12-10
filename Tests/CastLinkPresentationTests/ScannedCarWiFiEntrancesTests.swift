import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import XCTest

@testable import CastLinkPresentation

/// 扫描找到的车机名下存不下车机热点（`CastPresentation.keepsSettings(of:)`）：填了也白填。所以首页和详情
/// 都不给通向那张表单的入口——不先叫填；投它失败了也不给「设置 / 修改车机热点」，只留「重试」。
/// 每一条都拿一台手填地址的车机对照：它没有身份、名下存得下，照旧。
/// 详情「车载界面」那一组里置灰的那两行在 `PerCarSettingsTests`。
final class ScannedCarWiFiEntrancesTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")
    private let scanned = DiscoveredPeer(
        id: "192.168.43.1:10930", name: "192.168.43.1", sinkID: easyConn, origin: .probed)
    private let typed = DiscoveredPeer(id: "192.168.43.9:10930", name: "192.168.43.9:10930", sinkID: easyConn)

    /// 内容源是车载界面、手机连着 Wi‑Fi（这一路要带车机热点），清单里只有给的这一台；给了原因就是投它刚失败。
    private func snapshot(with peer: DiscoveredPeer, failedFor reason: CastFailure.Reason? = nil) async throws
        -> CastSnapshot
    {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedSource = SourceID("carplay.same-device")
        snapshot.localAddresses = [
            LocalAddress(interfaceName: "en0", address: "192.168.43.20", prefixLength: 24)
        ]
        XCTAssertTrue(CastPresentation.castsOverWiFi(snapshot), "前提：这一路要带车机热点")
        var list = ReceiverList()
        list.apply(.appeared(peer), from: peer.sinkID)
        snapshot.receivers = list
        let source = try XCTUnwrap(snapshot.lastEnding).source
        snapshot.lastEnding = reason.map {
            SessionEnding(
                peer: peer, source: source,
                cause: .failed(CastFailure(stage: .media, reason: $0, detail: "")))
        }
        return snapshot
    }

    private func row(of peer: DiscoveredPeer, in snapshot: CastSnapshot, savedWiFi: [String: CarWiFiSummary]?)
        throws -> CastHomeRow
    {
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: savedWiFi)
        return try XCTUnwrap((home.rows + home.fallbacks).first { $0.receiver?.peer.id == peer.id })
    }

    /// 没存过热点、这一路又要带热点：别的车机先叫填（「设置车机热点」）；扫描到的这一台不叫——直接「开始投屏」，
    /// 点了就投，不弹表单。
    func testItIsNotAskedToFillInTheHotspotFirst() async throws {
        let nothingSaved: [String: CarWiFiSummary] = [:]

        let usual = try await snapshot(with: typed)
        XCTAssertEqual(
            CastPresentation.startStep(for: typed, savedWiFi: nothingSaved, wifiPending: false, usual),
            .setWiFiFirst, "对照：手填地址的那一台没存过，先填")
        XCTAssertEqual(try row(of: typed, in: usual, savedWiFi: nothingSaved).action, .setWiFi)
        let usualDetail = chinese.castDetail(
            usual, history: nil, receiver: ReceiverRow(peer: typed, isLastUsed: false),
            savedWiFi: nothingSaved)
        XCTAssertEqual(usualDetail.action, .setWiFi)

        let snapshot = try await snapshot(with: scanned)
        XCTAssertEqual(
            CastPresentation.startStep(for: scanned, savedWiFi: nothingSaved, wifiPending: false, snapshot),
            .cast, "点「开始投屏」直接投，不弹表单")
        let row = try row(of: scanned, in: snapshot, savedWiFi: nothingSaved)
        XCTAssertEqual(row.action, .start)
        XCTAssertNotEqual(row.subtitle, chinese.copy.wifiNeeded, "也不说「尚未设置车机热点」")
        let detail = chinese.castDetail(
            snapshot, history: nil, receiver: ReceiverRow(peer: scanned, isLastUsed: false),
            savedWiFi: nothingSaved)
        XCTAssertEqual(detail.action, .start)
        XCTAssertNotEqual(detail.status, chinese.copy.wifiNeeded)
    }

    /// 投它失败、原因属「改热点管用」的那几种：别的车机在详情里给「设置 / 修改车机热点」；扫描到的这一台不给，
    /// 只留「重试」。存没存过热点、界面知不知道存没存过，都一样。
    func testAFailedCastOffersOnlyToRetry() async throws {
        for reason in CastPresentation.wifiFixable {
            let usual = try await snapshot(with: typed, failedFor: reason)
            XCTAssertTrue(
                chinese.castDetail(usual, history: nil).offersWiFiSettings, "对照：手填地址的那一台，\(reason)")

            let snapshot = try await snapshot(with: scanned, failedFor: reason)
            for savedWiFi in [nil, [:]] as [[String: CarWiFiSummary]?] {
                let detail = chinese.castDetail(snapshot, history: nil, savedWiFi: savedWiFi)
                XCTAssertEqual(detail.state, .failed, "\(reason)")
                XCTAssertFalse(detail.offersWiFiSettings, "\(reason)")
                guard case .retry? = detail.action else {
                    return XCTFail("详情只留「重试」，\(reason)：\(String(describing: detail.action))")
                }
                let row = try row(of: scanned, in: snapshot, savedWiFi: savedWiFi)
                XCTAssertEqual(row.state, .failed, "\(reason)")
                guard case .retry = row.action else {
                    return XCTFail("首页那一行也是「重试」，\(reason)：\(String(describing: row.action))")
                }
            }
        }
        // 对照：热点对不上的那两种，别的车机首页那一行的「重试」换成改热点
        for reason in CastPresentation.wifiFailures {
            let usual = try await snapshot(with: typed, failedFor: reason)
            XCTAssertEqual(try row(of: typed, in: usual, savedWiFi: nil).action, .setWiFi, "\(reason)")
        }
    }
}
