#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 仿真里那台车机的投屏协议。写在类外面：用例类隔离在主线程上，等待用的闭包不在。
private let easyConn = SinkID("easyconn.reverse")

/// 证书的导入不许挡住投屏的开停（「停止」不许排在任何要等的动作后面）。
/// 读文件可能要现去云盘下载，多久没准——交文件的那一头卡着不返回时，点「停止投屏」「开始投屏」照样当场走完。
///
/// 这里建的是真的 `CastViewModel`（它只在有 SwiftUI 的平台上编得到，所以这个测试包在 Linux 上是空的），
/// 控制器是仿真里的那一个。
@MainActor
final class CertificateImportDoesNotBlockCastingTests: XCTestCase {
    /// 交文件不返回的导入器：`add` 被叫到之后一直卡着，到 `release()` 才答。
    private final class StuckImporter: AccessoryIdentityImporting, Sendable {
        private let gate: AsyncStream<Void>
        private let open: AsyncStream<Void>.Continuation
        private let entered: AsyncStream<Void>
        private let enter: AsyncStream<Void>.Continuation

        init() {
            (gate, open) = AsyncStream<Void>.makeStream()
            (entered, enter) = AsyncStream<Void>.makeStream()
        }

        func add(files: [URL]) async -> AccessoryIdentityImportOutcome {
            enter.yield()
            for await _ in gate { break }
            return AccessoryIdentityImportOutcome(chosen: [.certificateChain])
        }

        func discardDraft() async {}

        func remove() async -> Bool { true }

        /// 等到 `add` 被叫到（这时它已经卡在里面）。
        func waitUntilAdding() async {
            for await _ in entered { break }
        }

        func release() {
            open.yield()
            open.finish()
        }
    }

    /// 正投着，交文件的那一头卡住了：点「停止投屏」照样把这一次收掉，再点「开始投屏」照样开得起来——都不等导入。
    /// 把导入排回投屏那条队（`CastViewModel.actions`），停止就排在卡着的那一句后面，这一条等不到「停了」，红。
    func testStoppingAndStartingAreNotQueuedBehindAnImportThatIsStuck() async throws {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == easyConn }
        }
        let listed = await world.controller.snapshot
        let car = try XCTUnwrap(listed.receivers.rows.first { $0.peer.sinkID == easyConn })
        let importer = StuckImporter()
        let model = CastViewModel(
            controller: world.controller, initial: listed, copy: .chineseSimplified,
            certificateImporter: importer)

        // 开投不经 `model.cast(to:)`：它记着点开始的时刻，一秒之内的「停止」不当真（防连点）。这里要停止立刻算数
        await world.controller.cast(to: car)
        try await world.waitUntil("出画面") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }

        model.importCertificate(files: [URL(fileURLWithPath: "/dev/null")])
        await importer.waitUntilAdding()
        XCTAssertTrue(model.certificateReading, "交出去了、还没答：界面这时说「正在读取所选文件」")

        model.stopCasting()
        try await world.waitUntil("导入卡着，停止照样走完", seconds: 5) { $0.session == nil }
        XCTAssertTrue(model.certificateReading, "导入的那一头还卡着")

        model.cast(to: car)
        try await world.waitUntil("导入卡着，开始照样走", seconds: 5) { $0.session != nil }
        XCTAssertTrue(model.certificateReading)

        importer.release()
        await world.controller.stopCasting()
    }
}
#endif
