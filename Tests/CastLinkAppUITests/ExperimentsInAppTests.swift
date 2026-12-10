#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

/// 设置里「实验功能」那一组在视图模型里的两个入口：拨了开关，界面手里那一份当场变、控制器随后
/// 收到、画出来的那一行跟着变。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的）；控制器是仿真里的。
@MainActor
final class ExperimentsInAppTests: XCTestCase {
    func testFlippingASwitchChangesTheRowAtOnceAndReachesTheController() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified)
        let id = Experiments.cornerMasks
        func row() -> ExperimentRow? {
            model.presentation.experimentRows(model.snapshot.settings.experiments).first { $0.id == id }
        }
        XCTAssertEqual(row()?.control, .toggle(isOn: false))
        XCTAssertEqual(row()?.title, "屏幕圆角遮罩")
        XCTAssertEqual(row()?.note.hasSuffix("下次投屏时生效。"), true)

        model.setExperiment(id, on: true)
        XCTAssertEqual(row()?.control, .toggle(isOn: true), "界面手里那一份当场就变，不等控制器回话")
        XCTAssertTrue(model.snapshot.settings.cornerMasks)
        try await world.waitUntil("控制器收到了") { $0.settings.experiments.isOn(Experiments.cornerMasks) }

        model.setExperiment(id, on: false)
        XCTAssertEqual(row()?.control, .toggle(isOn: false))
        try await world.waitUntil("控制器收到了关") { !$0.settings.experiments.isOn(Experiments.cornerMasks) }
    }

    /// 调试启动参数 `-CastLinkSettings …` 给了的：一起来就在设置页上（模拟器里点不了标签）；平常在首页。
    /// 「实验功能」在二级页里，要看它就直接停在那一页；要看几选一的那一项，再往里一页。
    func testTheDebugSettingsStartOpensOnTheSettingsTab() async {
        let world = DemoWorld(clock: VirtualClock())
        let usual = CastViewModel(controller: world.controller, initial: await world.controller.snapshot)
        XCTAssertEqual(usual.tab, .cast)
        XCTAssertNil(usual.settingsStart)
        XCTAssertEqual(usual.settingsPath, [])

        let choice = Experiments.all.first { experiment in
            if case .choice = experiment.kind { return true }
            return false
        }
        let choicePage = choice.map { [SettingsRoute.experimentChoice($0.id)] } ?? []
        let expected: [(SettingsStart, [SettingsRoute])] = [
            (.top, []), (.diagnostics, []), (.certificate, []), (.experiments, [.experiments]),
            (.experimentChoice, [.experiments] + choicePage),
        ]
        for (start, path) in expected {
            let asked = CastViewModel(
                controller: world.controller, initial: await world.controller.snapshot, settingsStart: start)
            XCTAssertEqual(asked.tab, .settings)
            XCTAssertEqual(asked.settingsStart, start)
            XCTAssertEqual(asked.settingsPath, path, "\(start)")
        }
    }

    /// 设置页上那一行写那一页里开着几个开关（默认开着的那一项也算）：拨开一项，视图模型手里那一份当场变，
    /// 那一行跟着变。
    func testTheSettingsRowCountsWhatIsOn() async {
        let world = DemoWorld(clock: VirtualClock())
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified)
        func entry() -> ExperimentsEntry? {
            model.presentation.experimentsEntry(model.snapshot.settings.experiments)
        }
        XCTAssertEqual(entry(), ExperimentsEntry(title: "实验功能", value: "已开启 1 项"), "什么都没拨过：默认开着的那一项")
        model.setExperiment(Experiments.cornerMasks, on: true)
        XCTAssertEqual(entry()?.value, "已开启 2 项")
        model.setExperiment(Experiments.cornerMasks, on: false)
        XCTAssertEqual(entry()?.value, "已开启 1 项")
        model.setExperiment(Experiments.ignoreActivation, on: false)
        XCTAssertNil(entry()?.value, "默认开着的那一项手动关掉：一个都没开，不写")
    }

    /// 表里没有的标识、对开关去「选一档」：什么都不改，也不往控制器那里多说一次有变化的设置。
    func testAnUnknownIdentifierOrTheWrongKindChangesNothing() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified)
        let before = model.snapshot.settings
        model.setExperiment("noSuchExperiment", on: true)
        model.chooseExperiment(Experiments.cornerMasks, "on")
        XCTAssertEqual(model.snapshot.settings, before)
        // 后面再拨一次真的：它到了，排在它前面的那两下也早该到了——到了的也都没改什么。
        model.setExperiment(Experiments.cornerMasks, on: true)
        try await world.waitUntil("控制器收到了") { $0.settings.experiments.isOn(Experiments.cornerMasks) }
        let after = await world.controller.snapshot.settings
        XCTAssertEqual(after.experiments.summary(), [Experiments.cornerMasks])
    }
}
#endif
