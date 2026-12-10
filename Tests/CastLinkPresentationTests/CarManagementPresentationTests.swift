import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import XCTest

@testable import CastLinkAppCore

/// 车机详情页里的「自动连接」开关与底部「删除此车机」（`CastPresentation.carManagement`）。
final class CarManagementPresentationTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let browserSink = SinkID("browser.receiver")
    private static let usedCar = DiscoveredPeer(
        id: "192.168.43.2:10930", name: "我的车", sinkID: easyConn, identity: "HU-0001")
    private static let newCar = DiscoveredPeer(
        id: "192.168.43.9:10930", name: "陌生车机", sinkID: easyConn, identity: "HU-9999")
    private static let scannedCar = DiscoveredPeer(
        id: "192.168.43.8:10930", name: "扫描车机", sinkID: easyConn, identity: nil, origin: .probed)
    private static let browserPeer = DiscoveredPeer(
        id: "browser", name: "车机浏览器", sinkID: browserSink, identity: "browser")

    private func baseSnapshot(last: RememberedReceiver? = nil, sessionPeer: DiscoveredPeer? = nil)
        -> CastSnapshot
    {
        var snap = CastSnapshot(
            receivers: ReceiverList(lastUsed: last),
            session: sessionPeer.map {
                SessionSnapshot(
                    peer: $0, source: SourceID("carplay.same-device"),
                    phase: .connecting, reconnects: 0,
                    throughput: ThroughputMeter.Reading(
                        framesPerSecond: 0, bitsPerSecond: 0, totalFrames: 0, totalKeyframes: 0),
                    audio: .idle)
            },
            lastEnding: nil,
            settings: CastSettings(),
            lastReceiver: last,
            sources: [SourceID("carplay.same-device")],
            selectedSource: SourceID("carplay.same-device"),
            receiverProtocols: [Self.easyConn, Self.browserSink],
            selectedReceiverProtocol: Self.easyConn,
            localAddresses: [])
        snap.carAutoConnect = [:]
        return snap
    }

    /// 开关和删除只出在「用过的车机」详情页；仅搜到没投过的车机、浏览器、扫描无身份车机不出。
    func testCarManagementAppearsOnlyForUsedNonBrowserKeptCars() throws {
        let zh = CastPresentation(copy: .chineseSimplified)
        let en = CastPresentation(copy: .english)
        let last = RememberedReceiver(sinkID: Self.easyConn.raw, identity: "HU-0001", name: "我的车")
        var snapshot = baseSnapshot(last: last)

        let usedRow = ReceiverRow(peer: Self.usedCar, isLastUsed: true)
        let shown = try XCTUnwrap(zh.carManagement(about: usedRow, in: snapshot))
        XCTAssertEqual(shown.receiverKey, ReceiverInterfaceSize.key(for: Self.usedCar))
        XCTAssertTrue(shown.autoConnect, "默认开")
        XCTAssertEqual(shown.autoConnectTitle, "自动连接")
        XCTAssertEqual(
            shown.autoConnectFooter,
            "此车机出现时自动开始投屏。手动停止或在车机上退出投屏后，十分钟内不自动连接；再次打开 CastLink 后恢复。")
        XCTAssertEqual(shown.deleteTitle, "删除此车机")
        XCTAssertEqual(shown.deleteConfirmTitle, "删除")
        XCTAssertTrue(shown.deleteMessage.contains("我的车"))
        // 确认框不许诺「从首页移除」：删的是存着的东西，车机还在网络上时删完它照样列在首页（控制器那一头的用例钉着）。
        XCTAssertEqual(
            shown.deleteMessage,
            "将删除“我的车”的车机热点、屏幕 DPI 及自动连接等全部保存数据，无法恢复。搜索到此车机时，仍会出现在首页。")
        XCTAssertEqual(
            CastCopy.english.deleteCarMessage("My Car"),
            "All saved data for “My Car”, including its hotspot, screen DPI, and auto-connect setting, will be deleted. "
                + "This can’t be undone. The car still appears on the Home screen whenever it’s found.")
        for copy in [CastCopy.chineseSimplified, .english] {
            let message = copy.deleteCarMessage("X")
            XCTAssertFalse(message.contains("移除") || message.lowercased().contains("removed"), message)
        }
        XCTAssertTrue(shown.canDelete)
        XCTAssertNil(shown.deleteDisabledNote)

        // 关闭开关时同步反映。
        snapshot.carAutoConnect[shown.receiverKey] = false
        let off = try XCTUnwrap(en.carManagement(about: usedRow, in: snapshot))
        XCTAssertFalse(off.autoConnect)
        XCTAssertEqual(off.autoConnectTitle, "Auto-Connect")
        XCTAssertEqual(off.deleteTitle, "Delete This Car")

        // 未投过的车机、扫描车机、浏览器：都不出开关和删除。
        XCTAssertNil(zh.carManagement(about: ReceiverRow(peer: Self.newCar, isLastUsed: false), in: snapshot))
        XCTAssertNil(
            zh.carManagement(about: ReceiverRow(peer: Self.scannedCar, isLastUsed: false), in: snapshot))
        let browserLast = RememberedReceiver(
            sinkID: Self.browserSink.raw, identity: "browser", name: "车机浏览器")
        let browserSnap = baseSnapshot(last: browserLast)
        XCTAssertNil(
            zh.carManagement(about: ReceiverRow(peer: Self.browserPeer, isLastUsed: true), in: browserSnap))
    }

    /// 正连着或正投着这一台车机时不给点删除；并核对 `CastDetailView.swift` 接线了自动连接、底部删除与二次确认框。
    func testDeleteCarDisablesWhileCastingAndDetailViewWiresIt() throws {
        let zh = CastPresentation(copy: .chineseSimplified)
        let last = RememberedReceiver(sinkID: Self.easyConn.raw, identity: "HU-0001", name: "我的车")
        let castingSnap = baseSnapshot(last: last, sessionPeer: Self.usedCar)
        let usedRow = ReceiverRow(peer: Self.usedCar, isLastUsed: true)

        let busy = try XCTUnwrap(zh.carManagement(about: usedRow, in: castingSnap))
        XCTAssertFalse(busy.canDelete, "正连着 / 正投着这一台时禁用删除")
        XCTAssertEqual(busy.deleteDisabledNote, "正在连接或投屏时无法删除。")

        // 经蓝牙先起、尚未认出真车机身份的同协议暂定 peer：同样算正连着这一台，禁用删除。
        let sameProtoBluetooth = DiscoveredPeer(
            id: "bluetooth", name: "我的车", sinkID: Self.easyConn, origin: .bluetooth)
        let provisionalBusy = try XCTUnwrap(
            zh.carManagement(
                about: usedRow,
                in: baseSnapshot(last: last, sessionPeer: sameProtoBluetooth)))
        XCTAssertFalse(provisionalBusy.canDelete, "正用暂定蓝牙 peer 连着这一台时同样禁用删除")
        XCTAssertEqual(provisionalBusy.deleteDisabledNote, "正在连接或投屏时无法删除。")

        // 异协议的暂定蓝牙 peer 不算这一台：仍允许删除。
        let otherProtoBluetooth = DiscoveredPeer(
            id: "bluetooth", name: "别协议车机", sinkID: SinkID("carplay.wifi"), origin: .bluetooth)
        let otherProtoRow = try XCTUnwrap(
            zh.carManagement(
                about: usedRow,
                in: baseSnapshot(last: last, sessionPeer: otherProtoBluetooth)))
        XCTAssertTrue(otherProtoRow.canDelete, "异协议的暂定蓝牙 peer 不应禁用本车删除")
        XCTAssertNil(otherProtoRow.deleteDisabledNote)

        // 同协议的另一台车机正投着不算这一台：仍允许删除。
        let otherCarRow = try XCTUnwrap(
            zh.carManagement(
                about: usedRow,
                in: baseSnapshot(last: last, sessionPeer: Self.newCar)))
        XCTAssertTrue(otherCarRow.canDelete, "同协议别的车机正投着不应禁用本车删除")
        XCTAssertNil(otherCarRow.deleteDisabledNote)

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let detailSource = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/CastDetailView.swift"),
            encoding: .utf8)
        for wired in [
            "model.presentation.carManagement(about: receiver, in: model.snapshot)",
            "model.setCarAutoConnect($0, for: management.receiverKey)",
            "Button(management.deleteTitle, role: .destructive)",
            ".disabled(!management.canDelete || deletingCarKey != nil)",
            "management.deleteTitle, isPresented: $confirmsDeleteCar, titleVisibility: .hidden",
            "let deleted = await model.deleteCar(receiverKey: key)",
            "if deleted { dismiss() } else { deleteCarFailed = true }",
            "Text(copy.deleteCarFailed).foregroundStyle(.red)",
        ] {
            XCTAssertTrue(detailSource.contains(wired), "CastDetailView.swift 缺少接线：\(wired)")
        }

        XCTAssertEqual(CastCopy.chineseSimplified.deleteCarFailed, "未能删除此车机，请重试。")
        XCTAssertEqual(CastCopy.english.deleteCarFailed, "Couldn’t delete this car. Try again.")
    }
}
