import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 详情「车载界面」那一组里按车机记的那几项（车机热点、屏幕 DPI）：扫描找到的车机名下存不下，那几行点不了、
/// 页脚说为什么。帧率上限不在这一组里——它只有设置里全局的那一条，车机那一页没有它。
final class PerCarSettingsTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)

    /// 投着车机（内容源是车载界面）的快照。
    private func snapshot() async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: .casting)
        return await world.controller.snapshot
    }

    private func source(_ file: String) throws -> String {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: repository.appendingPathComponent(file), encoding: .utf8)
    }

    /// 扫描找到的那一台（认不出身份）：详情页「车载界面」那一组的页脚说一句按车机存的设置对不上它。别的车机、
    /// 正在投的那一台（浏览到的）没有这一句；内容源不是车载界面时也没有。
    ///
    /// 说到做到：同一种协议里别的没有身份的车机（手填地址的、广播里不带标识的）配过屏幕 DPI，这一台的那一页上
    /// 看不到——它查的是自己的那一把键，那下面什么都不存。
    func testACarFoundByScanningSaysItsSavedSettingsDoNotApply() async throws {
        var snapshot = try await snapshot()
        let sink = try XCTUnwrap(snapshot.session?.peer.sinkID)
        let probed = DiscoveredPeer(
            id: "192.168.43.57:10930", name: "车机（192.168.43.57）", sinkID: sink, origin: .probed)
        let typed = DiscoveredPeer(id: "192.168.43.9:10930", name: "192.168.43.9:10930", sinkID: sink)
        let shared = ReceiverInterfaceSize.key(for: typed)
        XCTAssertEqual(shared, "\(sink.raw)|", "手填地址的没有身份：同一种协议共用一份")
        XCTAssertNotEqual(ReceiverInterfaceSize.key(for: probed), shared)
        snapshot.interfaceSizes[shared] = ReceiverInterfaceSize(
            choice: .dotsPerInch(160), pixelWidth: 1920, pixelHeight: 720)
        let row = ReceiverRow(peer: probed, isLastUsed: false)
        XCTAssertEqual(
            chinese.perCarSettingsNote(about: row, in: snapshot), "扫描发现的车机无法识别身份，按车机保存的设置对其不生效。")
        XCTAssertEqual(
            CastPresentation(copy: .english).perCarSettingsNote(about: row, in: snapshot),
            "A car found by scanning can’t be identified, so settings saved per car don’t apply to it.")
        let density = try XCTUnwrap(chinese.screenDPI(about: row, in: snapshot))
        XCTAssertEqual(density.choices.filter(\.isSelected).map(\.id), ["auto"], "不是别的车机配的 160")
        XCTAssertFalse(density.knowsScreen, "别的车机那块屏的像素也不拿来用")

        XCTAssertNil(
            chinese.perCarSettingsNote(about: ReceiverRow(peer: typed, isLastUsed: false), in: snapshot),
            "手填地址的没有这一句")
        XCTAssertNil(chinese.perCarSettingsNote(about: nil, in: snapshot), "正在投的那一台是浏览到的：没有这一句")
        snapshot.selectedSource = SourceID("some.other.source")
        XCTAssertNil(chinese.perCarSettingsNote(about: row, in: snapshot), "内容源不是车载界面：没有这一组")
    }

    /// 扫描找到的那一台名下什么都存不下：详情「车载界面」那一组的两行（车机热点、屏幕 DPI）置灰、点不进去——
    /// 点进去改了也不会变。别的车机（有身份的、手填地址的）照常能点。蓝牙里听到、还没认出是哪台车的那一台：
    /// 屏幕 DPI 照常能点（蓝牙起的投屏用的就是它那一把键下面的）；**车机热点那一行不给**——存进去落到的是没有
    /// 身份的那几种共用的键，这台车用不上，等于白填。
    func testTheRowsOfACarFoundByScanningCannotBeOpened() async throws {
        let snapshot = try await snapshot()
        let sink = try XCTUnwrap(snapshot.session?.peer.sinkID)
        let probed = DiscoveredPeer(
            id: "192.168.43.57:10930", name: "车机（192.168.43.57）", sinkID: sink, origin: .probed)
        let row = ReceiverRow(peer: probed, isLastUsed: false)
        XCTAssertFalse(CastPresentation.keepsSettings(of: probed))
        XCTAssertFalse(try XCTUnwrap(chinese.screenDPI(about: row, in: snapshot)).isEditable)
        let wifi = try XCTUnwrap(chinese.receiverWiFi(of: probed, in: snapshot, savedWiFi: [:]))
        XCTAssertFalse(wifi.isEditable)
        XCTAssertEqual(wifi.value, "未设置")

        let typed = DiscoveredPeer(id: "192.168.43.9:10930", name: "192.168.43.9:10930", sinkID: sink)
        let known = DiscoveredPeer(id: "192.168.43.1:10930", name: "车机", sinkID: sink, identity: "HU-0001")
        let heard = DiscoveredPeer(id: "bluetooth", name: "车机", sinkID: sink, origin: .bluetooth)
        for peer in [typed, known, heard] {
            let row = ReceiverRow(peer: peer, isLastUsed: false)
            let which = "\(peer.origin)"
            XCTAssertTrue(CastPresentation.keepsSettings(of: peer), which)
            XCTAssertTrue(try XCTUnwrap(chinese.screenDPI(about: row, in: snapshot)).isEditable, which)
        }
        for peer in [typed, known] {
            let wifi = try XCTUnwrap(chinese.receiverWiFi(of: peer, in: snapshot, savedWiFi: [:]))
            XCTAssertTrue(wifi.isEditable, "\(peer.origin)")
        }
        XCTAssertNil(heard.identity, "前提：蓝牙里听到的那一台还没认出是哪台车")
        XCTAssertNil(
            chinese.receiverWiFi(
                of: heard, in: snapshot,
                savedWiFi: [
                    CastPresentation.wifiKey(for: heard): CarWiFiSummary(networkName: "X", hasPassword: true)
                ]),
            "没有身份的那一把键上存着东西也不给：那不是这台车的")
    }

    // MARK: 车机那一页没有帧率上限（界面那一半只在 Mac 上编，这里拿源码文字钉着；设置里那一条见 `VideoSettingsTests`）

    /// 车机那一页没有「帧率上限」：那一行、它点进去的那一页、「改为 30 帧/秒」的按钮、跟不上时的那句说明都没有；
    /// 界面也没有给某一台单独配帧率上限的入口。那一组的页脚只剩屏幕 DPI 的那一句和「扫描找到的车机」那一句。
    func testTheCarPageHasNoFrameRateLimit() throws {
        let detail = try source("Sources/AppUI/Views/CastDetailView.swift")
        for gone in ["maxFrameRate", "FrameRateView", "setFrameRate", "frameRate(about", "lowerFrameRate"] {
            XCTAssertFalse(detail.contains(gone), "CastDetailView.swift 里还有 \(gone)")
        }
        XCTAssertTrue(
            detail.contains(
                "let notes = [\n                    dpi?.note, "
                    + "model.presentation.perCarSettingsNote(about: receiver, in: model.snapshot),\n"
                    + "                ].compactMap { $0 }"))
        XCTAssertTrue(detail.contains("if dpi != nil || wifi != nil {"))
        let model = try source("Sources/AppUI/CastViewModel.swift")
        XCTAssertFalse(model.contains("setFrameRate"), "视图模型没有给某一台配帧率上限的入口")
        XCTAssertThrowsError(try source("Sources/AppUI/Views/FrameRateView.swift"), "那一页的文件不在了")

        let copy = try source("Sources/Presentation/CastCopy.swift")
        for gone in ["跟随设置", "改为 30 帧/秒", "仅适用于此车机", "运动时会模糊", "未单独设置帧率上限"] {
            XCTAssertFalse(copy.contains(gone), "文案里还有「\(gone)」")
        }
    }
}
