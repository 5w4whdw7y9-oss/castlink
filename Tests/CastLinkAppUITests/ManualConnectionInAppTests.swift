#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

private let easyConn = SinkID("easyconn.reverse")

/// 手动连接提交后的视图模型行为：
/// - 校验不通过时不立防误触时刻、不改现有状态；
/// - 校验通过起投后，与首页点击「开始投屏」一致，立上防误触时刻（短时忽略紧接着的「停止」与预览误点）
///   并立即清空上一趟投屏残留的吞吐历史。
@MainActor
final class ManualConnectionInAppTests: XCTestCase {
    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    private func eventually(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { throw TimedOut(description: "等不到：\(what)") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testManualCastArmsStartTapGuardOnlyWhenSubmissionSucceeds() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified)

        XCTAssertFalse(model.ignoresPreviewTap(), "起投前未立防误触时刻")

        let invalid = await model.castManually(
            host: "\(DemoWorld.carAddress):10930", port: "10930", via: easyConn)
        XCTAssertEqual(invalid, .invalidHost)
        XCTAssertFalse(model.ignoresPreviewTap(), "表单校验失败不得立防误触时刻")

        let accepted = await model.castManually(host: DemoWorld.carAddress, port: "10930", via: easyConn)
        XCTAssertNil(accepted)
        XCTAssertTrue(model.ignoresPreviewTap(), "手动连接起投后应立即进入防误触保护窗口")

        // 紧跟着点「停止」应被防误触保护忽略，会话仍在控制器里并正常进入投屏。
        model.stopCasting()
        try await world.waitUntil("瞬间点停止被防误触窗口拦下，会话继续进入投屏") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }

        await world.controller.stopCasting()
    }

    func testManualCastClearsThroughputHistoryFromPreviousSession() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == easyConn }
        }
        let listed = await world.controller.snapshot
        let receiver = try XCTUnwrap(listed.receivers.rows.first { $0.peer.sinkID == easyConn })
        let model = CastViewModel(
            controller: world.controller, initial: listed, copy: .chineseSimplified)
        model.start()
        defer { model.stop() }

        model.cast(to: receiver)
        try await eventually("上一趟投屏攒出吞吐历史") { !model.history.isEmpty }
        let beforeCount = model.history.samples.count

        // 校验失败的手动提交不得清掉现有历史。
        let invalid = await model.castManually(host: "[fe80::1]", port: "10930", via: easyConn)
        XCTAssertEqual(invalid, .invalidHost)
        XCTAssertEqual(model.history.samples.count, beforeCount)

        // 校验通过后应立刻清空上一趟吞吐历史，不再残留。
        let accepted = await model.castManually(host: "192.168.43.99", port: "10930", via: easyConn)
        XCTAssertNil(accepted)
        XCTAssertTrue(model.history.isEmpty, "手动连接起投后应立即清空上一趟残留的吞吐历史")
        XCTAssertTrue(model.ignoresPreviewTap())

        await world.controller.stopCasting()
        await world.controller.stopDiscovery()
    }
}
#endif
