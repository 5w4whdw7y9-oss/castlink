import AppIntents
import CastLinkAppUI
import CastLinkPresentation
import Foundation

/// 「快捷指令」里那两个系统动作（App Intents）和设置页那两条 URL 链接的落点。
///
/// 动作跑起来时 App 可能还没建好视图模型（冷启动、被动作唤起的那一下）：先记着，模型一挂上来就补办。
/// 之后的动作直接办。全部在主线程上，调用的一方负责先切过来。
@available(iOS 16.0, *)
@MainActor
final class CastIntentBridge {
    static let shared = CastIntentBridge()

    private weak var model: CastViewModel?
    /// 还没挂上模型时收到的动作，按先后排着。
    private var pending: [CastShortcutLink.Command] = []

    /// 视图模型建好了：挂上，并把等着的那几个动作补办掉。
    func attach(_ model: CastViewModel) {
        self.model = model
        let waiting = pending
        pending.removeAll()
        for command in waiting { model.perform(command) }
    }

    /// 动作来了：有模型就当下办，没有就排着。
    func submit(_ command: CastShortcutLink.Command) {
        guard let model else {
            // 排着的只留最后一条：连点两下「开始」不该投两次，点完开始又点停止该只停
            if pending.last != command { pending = [command] }
            return
        }
        model.perform(command)
    }
}

/// 「快捷指令」里搜 CastLink 就能看到的「开始投屏」。
///
/// `openAppWhenRun`：投屏这件事只能在 App 里办（采屏、建连都在前台那套里），所以动作先把 App 带到前台，
/// 再照设置页 `castlink://start` 那条一样——向上次用的那台车机开始投。
@available(iOS 16.0, *)
struct StartCastingIntent: AppIntent {
    static var title: LocalizedStringResource { "开始投屏" }
    static var description: IntentDescription { IntentDescription("向上次使用的车机开始投屏。") }
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult {
        await MainActor.run { CastIntentBridge.shared.submit(.start) }
        return .result()
    }
}

/// 「快捷指令」里的「停止投屏」：和设置页 `castlink://stop` 一样，停掉正在进行的投屏。
@available(iOS 16.0, *)
struct StopCastingIntent: AppIntent {
    static var title: LocalizedStringResource { "停止投屏" }
    static var description: IntentDescription { IntentDescription("停止正在进行的投屏。") }
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult {
        await MainActor.run { CastIntentBridge.shared.submit(.stop) }
        return .result()
    }
}

/// 把两个动作交给系统：不用先「添加到快捷指令」，装好、开过一次之后，快捷指令里搜 CastLink 就有它们，
/// 也可以直接用这几句话跟 Siri 说。
@available(iOS 16.0, *)
struct CastLinkShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartCastingIntent(),
            phrases: ["用\(.applicationName)投屏", "用\(.applicationName)开始投屏"],
            shortTitle: "开始投屏",
            systemImageName: "play.tv.fill")
        AppShortcut(
            intent: StopCastingIntent(),
            phrases: ["用\(.applicationName)停止投屏"],
            shortTitle: "停止投屏",
            systemImageName: "stop.tv.fill")
    }
}
