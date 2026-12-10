import AppleMedia
import CastLinkAppCore
import CastLinkPorts
import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// 后台保活在 App 里的接法：规则（AppCore 的 `BackgroundKeepAlive`）+ 真去播静音的那一头（AppleMedia 的
/// `SilenceLoopPlayer`）+ 声音会话的系统通知（`SilenceDisturbanceWatcher`）。
///
/// 控制器只认 `CastKeepAlive` 的四个时刻，这里原样转给规则；另外一直听着系统通知，听到就告诉规则
/// （没在保活的时候规则不理）。要 `Info.plist` 里声明后台模式 `audio` 才有用：没声明的话静音照播，
/// 但 App 进后台照样被挂起。
///
/// 第二道：正投着进后台时另向系统要一个「后台任务」（`CastBackgroundTask`）。它撑不了一趟投屏——
/// 系统只给几十秒——但静音万一没起来，这几十秒里 App 不会立刻被挂起（比如去设置里关开一次 Wi‑Fi）。
///
/// 保活被打扰的时候再要一段：来电、Siri、导航播报会打断静音，规则这时候
/// 要让着（通话结束后还有 5 秒冷却），这一段没有静音在播；进后台时要的那一段早就到点了，系统可以在规则
/// 醒过来重新播之前把 App 挂起。所以每收到一次系统通知（被打断、打断结束、媒体服务重置、声音去向变了），
/// 只要还在投、App 在后台，就再向系统要一段兜住。
final class LiveKeepAlive: CastKeepAlive {
    private let rules: BackgroundKeepAlive
    private let watcher: SilenceDisturbanceWatcher
    #if canImport(UIKit)
    private let backgroundTask: CastBackgroundTask
    #endif

    init(clock: any TimeSource, notes: (any DiagnosticNotes)?) {
        let rules = BackgroundKeepAlive(playback: SilenceLoopPlayer(notes: notes), clock: clock, notes: notes)
        self.rules = rules
        #if canImport(UIKit)
        let backgroundTask = CastBackgroundTask(notes: notes)
        self.backgroundTask = backgroundTask
        #endif
        // 打断通知里另带的两样（开始的原因、结束时系统说没说可以恢复）只转给规则去记，规则不拿它们做判断。
        watcher = SilenceDisturbanceWatcher(onDisturbanceWithDetail: { disturbance, heard in
            let detail = BackgroundKeepAlive.InterruptionDetail(why: heard.why, resume: heard.resume)
            switch disturbance {
            case .interruptionBegan: rules.disturbed(.interruptionBegan, detail: detail)
            case .interruptionEnded: rules.disturbed(.interruptionEnded, detail: detail)
            case .mediaServicesReset: rules.disturbed(.mediaServicesReset)
            case .routeChanged(.backToMediaBluetooth): rules.disturbed(.routeChanged(.backToMediaBluetooth))
            case .routeChanged(.involvesHandsFree): rules.disturbed(.routeChanged(.involvesHandsFree))
            case .routeChanged(.other): rules.disturbed(.routeChanged(.other))
            }
            #if canImport(UIKit)
            Task { @MainActor in backgroundTask.renewIfCastingInBackground() }
            #endif
        })
        watcher.start()
    }

    func castWillStart() async {
        #if canImport(UIKit)
        await backgroundTask.castBegan()
        #endif
        await rules.castWillStart()
    }

    func castDidEnd() async {
        #if canImport(UIKit)
        await backgroundTask.castEnded()
        #endif
        await rules.castDidEnd()
    }

    func appDidEnterBackgroundWhileCasting() async -> Bool {
        #if canImport(UIKit)
        await backgroundTask.begin(why: "background")
        #endif
        return await rules.appDidEnterBackgroundWhileCasting()
    }

    func appWillEnterForegroundWhileCasting() async {
        await rules.appWillEnterForegroundWhileCasting()
    }
}

#if canImport(UIKit)
/// 正投着进后台时向系统要的「后台任务」：系统答应之后，App 在后台还能跑一小段（现在的系统一般是 30 秒
/// 左右，到点必须交还，不能续）。投屏结束、回到前台、或者系统说时间到了，就交还。
///
/// 每次要的时候把系统报的「还剩多少秒」记一笔（`cast.keepalive.task state=started why=… remainingS=…`）：这个数
/// 各版本系统不一样，装到手机上才知道是多少；时间到了记 `state=expired`。静音保活起着的时候系统报的是
/// 一个极大的数（不限时），记成 `unlimited`。`why` 是为什么要的：`background` 正投着进了后台；`disturbed`
/// 保活在后台被打扰了（见 `renewIfCastingInBackground`）。
@MainActor
final class CastBackgroundTask {
    private let notes: (any DiagnosticNotes)?
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var foreground: (any NSObjectProtocol)?
    /// 正投着（从「投屏要开始了」到「投完了」）。
    private var casting = false
    /// 向系统要过几次；手上这一段是第几次要的。到点的回调拿它认自己是不是已经被换下去了。
    private var requests = 0
    private var held = 0

    nonisolated init(notes: (any DiagnosticNotes)?) {
        self.notes = notes
    }

    func castBegan() {
        casting = true
    }

    func castEnded() {
        casting = false
        end()
    }

    /// 保活被打扰了（声音被打断、打断结束、媒体服务重置、声音的去向变了）：还在投、App 在后台，就向系统要一段
    /// 新的——**先要新的，再交还旧的**。进后台时要的那一段多半还拿在手上（静音播着的时候它不到点），只看
    /// 「手上有没有」的话这里什么都不会做，也留不下记录。新的没要到，旧的
    /// 接着拿着。在前台不用要——在前台本来就不会被挂起。
    func renewIfCastingInBackground() {
        guard casting, UIApplication.shared.applicationState == .background else { return }
        let old = identifier
        let before = held
        request(why: "disturbed")
        if held != before, old != .invalid { UIApplication.shared.endBackgroundTask(old) }
    }

    /// 正投着进了后台：要一段。手上已经有就不再要。
    func begin(why: String) {
        guard identifier == .invalid else { return }
        request(why: why)
    }

    /// 向系统要一段，要到了就换到手上（原来手上的那一段由叫它的人处置）。
    private func request(why: String) {
        if foreground == nil {
            foreground = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.end() }
            }
        }
        requests += 1
        let mine = requests
        let granted = UIApplication.shared.beginBackgroundTask(withName: "castlink.cast") { [weak self] in
            // 系统说时间到了：马上交还，不交的话 App 会被系统杀掉。已经被换下去的那一段早交还过了，不理。
            MainActor.assumeIsolated {
                guard let self, self.held == mine, self.identifier != .invalid else { return }
                self.notes?.note("cast.keepalive.task", ["state": "expired"])
                self.end()
            }
        }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        notes?.note(
            "cast.keepalive.task",
            [
                "state": granted == .invalid ? "refused" : "started", "why": why,
                "remainingS": remaining > 86_400 ? "unlimited" : "\(Int(max(0, remaining)))",
            ])
        guard granted != .invalid else { return }
        identifier = granted
        held = mine
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
#endif

/// 适配器不依赖 AppCore，四个方法和规则要的同名同义，在这里对上。
extension SilenceLoopPlayer: @retroactive SilentPlayback {}
