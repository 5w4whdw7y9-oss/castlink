#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppUI

/// 仿真里那台车机的投屏协议。写在类外面：用例类隔离在主线程上，等待用的闭包不在。
private let easyConn = SinkID("easyconn.reverse")

/// 设置 › 诊断信息「导出全部诊断信息」「清空诊断信息」和一遍投屏的记录页「导出本次记录」，视图模型这一层。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的），控制器是演示世界里
/// 的那一个。把记录切成一遍一遍、「本次」带哪些、存储怎么删空，在 `CastHistoryCutAndExportTests` /
/// `DiagnosticsClearingTests`（Linux 上也跑）；这里验的是接在一起之后：几时让清、清完记录里是什么、导出来的是哪一份。
@MainActor
final class DiagnosticsExportAndClearInAppTests: XCTestCase {
    private static let info = DiagnosticsInfo(
        app: "0.1.0 (1)", device: "iPhone15,2", system: "iOS 26.1", language: "zh-Hans",
        timeZone: "Asia/Shanghai")

    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    private struct Rig {
        let world: DemoWorld
        let model: CastViewModel
        let car: ReceiverRow
        let store: InMemoryDiagnosticsStore
        let notebook: DiagnosticsNotebook
    }

    /// 等主线程上的一个条件。轮询，最多等 `seconds` 秒真实时间。
    private func until(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { throw TimedOut(description: "等不到：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// 车机找到了、视图模型订着快照、带着诊断记录，还没投。
    private func listedRig() async throws -> Rig {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == easyConn }
        }
        let listed = await world.controller.snapshot
        let car = try XCTUnwrap(listed.receivers.rows.first { $0.peer.sinkID == easyConn })
        let store = InMemoryDiagnosticsStore()
        let model = CastViewModel(
            controller: world.controller, initial: listed, copy: .chineseSimplified,
            diagnostics: DiagnosticsSetup(
                recorder: DiagnosticsRecorder(store: store), stores: [store], info: Self.info))
        model.start()
        return Rig(
            world: world, model: model, car: car, store: store, notebook: DiagnosticsNotebook(store: store))
    }

    /// 控制器记的那一笔 `cast.start` 这里没接到记录里（演示世界的「记一笔」不进这个存储），照它的样子补一笔：
    /// 「投屏记录」是照它把记录切成一遍一遍的。
    private func noteCastStart(_ rig: Rig, n: Int) {
        rig.notebook.note(
            "cast.start",
            ["n": "\(n)", "source": "carplay.same-device", "sink": easyConn.raw, "peer": rig.car.peer.id])
    }

    func testRecordsCanBeClearedOnlyWhileNotCastingAndRecordingStartsOver() async throws {
        let rig = try await listedRig()
        XCTAssertEqual(rig.store.records().first?.kind, .launched)
        XCTAssertTrue(rig.model.canClearDiagnostics, "没在投：让清")

        // 正投着：不让清（这一遍开头的记录没了，剩下半截读不了）；硬叫也不清。
        noteCastStart(rig, n: 1)
        await rig.world.controller.cast(to: rig.car)
        try await until("视图模型看到在投了") { rig.model.snapshot.session != nil }
        try await until("会话开始那一条记下了") { rig.store.records().contains { $0.kind == .sessionStarted } }
        XCTAssertFalse(rig.model.canClearDiagnostics)
        let whileCasting = rig.store.records().count
        rig.model.clearDiagnostics()
        XCTAssertGreaterThanOrEqual(rig.store.records().count, whileCasting, "投着的时候叫清空：一条不删")
        XCTAssertTrue(rig.store.records().contains { $0.kind == .sessionStarted })

        // 停了之后：清空，随即从头记——启动那一条（版本、机型）、「清空过」那一笔、此刻的车机清单这些。
        await rig.world.controller.stopCasting()
        try await until("视图模型看到收场了") { rig.model.snapshot.session == nil }
        XCTAssertTrue(rig.model.canClearDiagnostics)
        rig.model.clearDiagnostics()
        let after = rig.store.records()
        XCTAssertEqual(after.prefix(2).map(\.kind), [.launched, .note])
        XCTAssertEqual(after.first?.info, Self.info)
        XCTAssertEqual(after.dropFirst().first?.note?.topic, "diagnostics.cleared")
        XCTAssertTrue(after.contains { $0.kind == .receivers }, "此刻的车机清单重新记了一条")
        XCTAssertFalse(
            after.contains {
                $0.kind == .sessionStarted || $0.kind == .sessionEnded || $0.note?.topic == "cast.start"
            },
            "清之前那一遍的记录一条不剩")
        XCTAssertEqual(rig.model.presentation.castHistory(after, now: Date()), [], "投屏记录是空的")

        // 没有诊断记录的（预览、演示）：没有可清的，也没有导出的文件。
        let bare = CastViewModel(controller: rig.world.controller, initial: rig.model.snapshot)
        XCTAssertFalse(bare.canClearDiagnostics)
        XCTAssertNil(bare.diagnosticsFile)
        XCTAssertNil(bare.diagnosticsFile(forCastStartedAt: Date()))
    }

    func testOneCastIsExportedOnItsOwnAndEverythingWhenThatCastIsNoLongerThere() async throws {
        let rig = try await listedRig()
        // 投两遍，各停掉。
        var started: [Date] = []
        for n in 1...2 {
            noteCastStart(rig, n: n)
            started.append(try XCTUnwrap(rig.store.records().last { $0.note?.topic == "cast.start" }?.time))
            await rig.world.controller.cast(to: rig.car)
            try await until("第 \(n) 遍在投了") { rig.model.snapshot.session != nil }
            await rig.world.controller.stopCasting()
            try await until("第 \(n) 遍收场了") { rig.model.snapshot.session == nil }
            try await until("第 \(n) 遍的收场记下了") {
                rig.store.records().filter { $0.kind == .sessionEnded }.count == n
            }
        }
        let history = rig.model.presentation.castHistory(rig.store.records(), now: Date())
        XCTAssertEqual(history.map(\.detail.started), started.reversed(), "两遍，新的在前")
        let now = Date()

        // 导出全部：存着的每一条。
        let everything = try XCTUnwrap(rig.model.diagnosticsFile).bundle(at: now)
        XCTAssertEqual(everything.0.records.count, rig.store.records().count)
        XCTAssertEqual(everything.1, DiagnosticsBundle.fileName(at: now))
        XCTAssertEqual(everything.0.info, Self.info)

        // 导出本次：只有那一遍的 cast.start，带着启动那一条；文件名里是那一遍开始的钟点。
        for (index, at) in started.enumerated() {
            let (bundle, name) = try XCTUnwrap(rig.model.diagnosticsFile(forCastStartedAt: at)).bundle(
                at: now)
            let starts = bundle.records.filter { $0.note?.topic == "cast.start" }
            XCTAssertEqual(starts.map(\.time), [at], "第 \(index + 1) 遍：只带它自己")
            XCTAssertEqual(bundle.records.filter { $0.kind == .launched }.count, 1, "版本、机型那一条带着")
            XCTAssertEqual(bundle.records.filter { $0.kind == .sessionStarted }.count, 1)
            XCTAssertLessThan(bundle.records.count, everything.0.records.count)
            XCTAssertEqual(name, DiagnosticsBundle.fileName(at: now, castStartedAt: at))
            XCTAssertEqual(bundle.info, Self.info)
        }

        // 那一遍的记录已经不在了（写满挪掉了、清空了）：导出全部，不给人一个空文件。
        let gone = try XCTUnwrap(
            rig.model.diagnosticsFile(forCastStartedAt: started[0].addingTimeInterval(-1000))
        )
        .bundle(at: now)
        XCTAssertEqual(gone.0.records.count, rig.store.records().count)
        XCTAssertEqual(gone.1, DiagnosticsBundle.fileName(at: now))
    }
}
#endif
