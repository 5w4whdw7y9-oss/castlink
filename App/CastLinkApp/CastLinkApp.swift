import CastLinkAppCore
import CastLinkAppUI
import CastLinkPorts
import CastLinkPresentation
import Combine
import Foundation
import SwiftUI
import SystemRuntime

#if canImport(UIKit)
import UIKit
#endif

#if DEBUG
import CastLinkAppDemo
#endif

/// App 入口：组合根建好控制器，交给包里的界面（`CastLinkRootView`）。
///
/// DEBUG 构建带启动参数 `-CastLinkDemo` 时进演示模式：同一套界面跑在仿真的车机与网络上（`DemoWorld`，系统时钟），
/// 模拟器上不用真车就能把发现 → 投屏 → 发送情况走一遍。
@main
struct CastLinkApp: App {
    // 和「快捷指令」的后台动作共用同一个：动作可能在界面建起来之前就要模型（`CastIntentBridge`）
    @StateObject private var startup = Startup.shared
    /// 冷启动时系统先把链接送来、界面和模型还没建好：先记着，模型好了再办（`castlink://start` / `stop`）。
    @State private var pendingURL: URL?

    var body: some Scene {
        WindowGroup {
            content
                // 「快捷指令」/自动化的 `castlink://start`、`castlink://stop`：认得的当场办掉
                // （`CastViewModel.handleShortcutURL`），认不得的不吭声。
                .onOpenURL { url in
                    if let model = startup.model, model.handleShortcutURL(url) { return }
                    pendingURL = url
                }
        }
    }

    @ViewBuilder private var content: some View {
        if let model = startup.model {
            root(model).onAppear { takePendingURL(model) }
        } else {
            ProgressView().task { await startup.run() }
        }
    }

    /// 模型建好之后：把「快捷指令」里那两个系统动作等着的挂上，再补办冷启动那一下链接。
    private func takePendingURL(_ model: CastViewModel) {
        CastIntentBridge.shared.attach(model)
        guard let url = pendingURL else { return }
        pendingURL = nil
        _ = model.handleShortcutURL(url)
    }

    @ViewBuilder private func root(_ model: CastViewModel) -> some View {
        #if DEBUG
        CastLinkRootView(model: model).task { await Startup.turnAsAsked() }
        #else
        CastLinkRootView(model: model)
        #endif
    }
}

/// 启动只做一次：建控制器、取它此刻的快照、建 ViewModel。
@MainActor
final class Startup: ObservableObject {
    /// 整个进程只有这一份：界面的 `.task` 建它，被后台动作唤起时没有界面，也由那一侧来建
    /// （`CastIntentBridge.submit` 叫 `run()`），两处各建一份会有两个控制器抢同一张网。
    static let shared = Startup()

    /// 现场诊断记录写在 App 自己的 Application Support/Diagnostics/app.jsonl：快照的变化，加插件与编排器
    /// 「记一笔」的那些（`notes` 交给运行环境）。整条投屏都在 App 进程里，只有这一份记录。
    private static func liveDiagnostics(_ copy: CastCopy) -> (
        setup: DiagnosticsSetup, notes: DiagnosticsNotebook
    )? {
        let bases = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        guard let base = bases.first else { return nil }
        let directory = base.appendingPathComponent("Diagnostics", isDirectory: true)
        let app = FileDiagnosticsStore(directory: directory, name: "app")
        let notes = DiagnosticsNotebook(store: app)
        // [裁:CarPlay同机 开始]
        ExperimentalCarPlayRegistration.installExceptionRecorder(notes: notes, flush: { app.flush() })
        // [裁:CarPlay同机 结束]
        #if canImport(UIKit)
        // 系统说「要结束这个进程了」（用户从多任务里划掉、系统正常地收掉一个还在跑的 App）：当场记一笔
        // `app.terminating`、写到盘上。闪退、界面卡死被杀、因内存被杀没有这一声——下一次启动的
        // `app.previous_exit willTerminate=` 靠它分得出来。只记，不做别的。
        // `queue: nil`：在发通知的那条线上当场做完，不另排队（系统只给约 5 秒）。跟进程一样长，不留句柄。
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: nil
        ) { _ in UnfinishedCast.noteTerminating(in: app) }
        #endif
        let setup = DiagnosticsSetup(
            recorder: DiagnosticsRecorder(store: app), stores: [app], info: deviceInfo(copy))
        return (setup, notes)
    }

    private static func deviceInfo(_ copy: CastCopy) -> DiagnosticsInfo {
        // 哪一笔提交、什么时候编的（构建时写进 Info.plist 的）；没有时退回版本号。
        let stamp = AppBuildStamp(info: Bundle.main.infoDictionary ?? [:])
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        #if canImport(UIKit)
        let os = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        #else
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        #endif
        return DiagnosticsInfo(
            app: stamp.display, device: model, system: os,
            language: copy.language == .chineseSimplified ? "zh-Hans" : "en")
    }

    @Published private(set) var model: CastViewModel?
    /// 系统媒体键（方向盘的蓝牙 AVRCP、锁屏、耳机线控）接进投屏的那一头（见 `LiveMediaKeys`）。
    /// 和 App 同寿：接一次，之后一直是它。
    private var mediaKeys: LiveMediaKeys?
    /// 手机的温控档位和电量，变了就记进现场记录（`device.thermal` / `device.battery`）。
    private var deviceCondition: DeviceConditionWatcher?
    /// 进程被冻过没有、冻了多久（`process.frozen`）：全 App 只这一处记，App 一启动就看着。
    private var freezeWatch: FreezeWatch?
    /// 蓝牙上只听不连的那一头（见 `surveyBluetoothIfIdle`）：听完之前要留着它；什么时候能听的规矩
    /// （`BluetoothSurveyPlanner`）；看着「开投了没有」和「App 回到前台了没有」的那两样。
    private var bluetoothSurvey: BluetoothSurveyScanner?
    /// 正在听的那一段听到过像车机的没有（`BluetoothPartEars`）。
    private var bluetoothEars: BluetoothPartEars?
    /// 听车机的那一圈往控制器报的那几声（`CastController.bluetoothListening`）走这一条流，照先后到。各起各的任务
    /// 的话先后不保证，「听上了」可能落在「听到一台」后面。
    private var bluetoothReporter: AsyncStream<BluetoothListeningEvent>.Continuation?
    private var bluetoothReports: Task<Void, Never>?
    private var bluetoothPlanner = BluetoothSurveyPlanner(casting: false)
    /// 一轮里几段共用的记性（旁人的设备列过的不再列）。
    private let bluetoothRound = BluetoothSurveyRound()
    private var bluetoothSurveyWatch: AnyCancellable?
    private var bluetoothOnboardingWatch: AnyCancellable?
    private var bluetoothProtocolWatch: AnyCancellable?
    private var bluetoothSurveyForeground: (any NSObjectProtocol)?
    private var bluetoothSurveyBackground: (any NSObjectProtocol)?
    /// 首页「蓝牙听到车机」那一组背后的那一个（见 `makeBluetoothCar`），和看着它「正在办没有」的那个任务。
    private var bluetoothCar: BluetoothCarConnector?
    private var bluetoothCarWatch: Task<Void, Never>?
    /// 正在蓝牙里连车机、问热点（从用户点了到交给投屏）：这期间只听的那一头让开。
    private var bluetoothConnecting = false
    /// 这个进程里连过、不用再连的那几台（连上发现没有那个服务的、总连不上的），几次共用。
    private let bluetoothLinkMemory = BluetoothCarPicker.Memory()
    #if DEBUG
    private var demo: DemoWorld?
    private var autoCast: Task<Void, Never>?
    /// 预约了的那一次蓝牙探测（见 `probeBluetoothIfBooked`）：跑完之前要留着它和它的通道。
    private var bluetoothProbe: BluetoothProbeRun?
    private var bluetoothProbeLink: BluetoothCarLinkCentral?
    private var bluetoothProbeSaidNoScript = false
    /// 把排着的记录写到盘上（探测收场时叫：探完用户多半就把 App 划掉了）。
    private var flushDiagnostics: @Sendable () -> Void = {}
    #endif

    func run() async {
        guard model == nil else { return }
        let copy = CastCopy.preferred(Bundle.main.preferredLocalizations)
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-CastLinkDemo") {
            // `-CastLinkDemoCertificate <情形>`：演示世界平常不接 MFi 证书这件事，证书那三处在演示版里一处都不出；
            // 带上它，照指定的那一种包、那一种状态画（`DemoCertificate`），好在模拟器里截图。不读文件、不碰钥匙串。
            let certificate = Self.demoCertificate(ProcessInfo.processInfo.arguments)
            let launched = Date()
            var accessoryIdentity: (@Sendable () -> AccessoryIdentityStatus)?
            if let certificate {
                accessoryIdentity = { certificate.status(asOf: launched) }
            }
            let world = DemoWorld(clock: SystemClock(), accessoryIdentity: accessoryIdentity)
            world.startCar()
            // 带 `-CastLinkDemoBluetooth <情形>` 时首页摆出「蓝牙听到车机」那一组，而且车机不在网络上露面——
            // 真用的时候就是这样：网络上找到车机了，那一组就收起来。
            let bluetoothCar = DemoBluetoothCar.asked()
            if bluetoothCar == nil { world.announceCar() }
            world.keepScreenMoving()
            demo = world
            let store = InMemoryDiagnosticsStore()
            // 模拟器里点不了按钮，正在投的样子只有靠启动参数走到、截图看：
            // - `-CastLinkAutoCast <接收端种类>`：等那一种接收端出现就自己开投，停在首页正在投的那张卡上。这时不拦
            //   「开始投屏」（演示世界里没存 Wi‑Fi，平常点开始会先弹表单）；预览播不播照 `-CastLinkPreview on|off`。
            // - 再带 `-CastLinkOperate <样子>`：一出画面就自己点开「在预览上操作车载界面」那一页并停在那里，预览直接播。
            // - `-CastLinkSettings top|experiments|…`：一起来就停在设置页（见 `settingsStart`）。
            // 都没带时演示模式和原来一样。
            let arguments = ProcessInfo.processInfo.arguments
            let operation = Self.operationStart(arguments)
            let autoCasts = arguments.contains("-CastLinkAutoCast")
            model = CastViewModel(
                controller: world.controller, initial: await world.controller.snapshot, copy: copy,
                browserReceiverPort: DemoWorld.browserReceiverPort,
                manualProtocols: DemoWorld.manualProtocols,
                diagnostics: DiagnosticsSetup(
                    recorder: DiagnosticsRecorder(store: store), stores: [store], info: Self.deviceInfo(copy)),
                carWiFi: InMemoryCarWiFiStore(), certificateImporter: certificate?.importer,
                bluetoothCar: bluetoothCar,
                previewOverride: operation == nil ? Self.previewOverride(arguments) : true,
                previewOperationStart: operation,
                settingsStart: Self.settingsStart(arguments),
                hasWiFiOverride: operation != nil || autoCasts
            )
            startAutoCastIfAsked(notes: nil)
            return
        }
        #endif
        let diagnostics = Self.liveDiagnostics(copy)
        if let notes = diagnostics?.notes {
            let watcher = DeviceConditionWatcher(notes: notes)
            watcher.start()
            deviceCondition = watcher
            let frozen = FreezeWatch(clock: SystemClock(), wallClock: { Date() }, notes: notes)
            frozen.start()
            freezeWatch = frozen
        }
        var carWiFi: CarWiFiVault?
        // [裁:CarPlay同机 开始]
        carWiFi = ExperimentalCarPlayRegistration.makeCarWiFiVault(notes: diagnostics?.notes)
        // [裁:CarPlay同机 结束]
        // 启动前核对数据格式号：格式号缺失或与本版不一致时默认全清本地键值、钥匙串热点密码与诊断记录
        // （仅留安装标识与用户导入的 MFi 证书），避免旧版残留或卸载重装后的钥匙串孤立密码回流。
        if let defaultsStore = UserDefaultsKeyValueStore() {
            _ = await AppDataSchema.prepareStorageOnLaunch(
                store: defaultsStore,
                carWiFi: carWiFi,
                clearDiagnostics: {
                    if let setup = diagnostics?.setup {
                        for store in setup.stores { store.removeAll() }
                        DiagnosticsExports.removeAll(in: FileManager.default.temporaryDirectory)
                        setup.recorder.cleared(setup.info)
                    }
                },
                notes: diagnostics?.notes)
        }
        #if DEBUG
        let wifiOverride = seedCarWiFiIfAsked(carWiFi: carWiFi, notes: diagnostics?.notes)
        #else
        let wifiOverride: CarWiFiCredentials? = nil
        #endif
        // 调试用的启动参数 `-CastLinkTestPicture`：内容源换成测试画面（见 `LiveEnvironment.make`）。
        // 可以和 `-CastLinkAutoCast <接收端种类>` 一起给。只在调试构建里认；记一笔，读记录的人看得出这一遍
        // 投的不是车载界面。
        //
        // `-CastLinkNoEarlySource`：内容源不先于接收端起来，一律是原来的次序（`CastEnvironment.startsSourceEarly`）。
        // 真机上拿它对照「先起」和「不先起」两种次序；同样只在调试构建里认、记一笔。
        //
        // `-CastLinkPreview off|on`：只在这一个进程里盖过「首页显示投屏画面」，不写存档（量预览发热时用）。
        #if DEBUG
        let testPicture = ProcessInfo.processInfo.arguments.contains("-CastLinkTestPicture")
        if testPicture { diagnostics?.notes.note("debug.testpicture", ["state": "on"]) }
        let startsSourceEarly = !ProcessInfo.processInfo.arguments.contains("-CastLinkNoEarlySource")
        if !startsSourceEarly { diagnostics?.notes.note("debug.earlysource", ["state": "off"]) }
        let previewOverride = Self.previewOverride(ProcessInfo.processInfo.arguments)
        if let previewOverride {
            diagnostics?.notes.note("debug.preview", ["state": previewOverride ? "on" : "off"])
        }
        #else
        let testPicture = false
        let startsSourceEarly = true
        let previewOverride: Bool? = nil
        #endif
        var environment = LiveEnvironment.make(
            notes: diagnostics?.notes, carWiFi: carWiFi, wifiOverride: wifiOverride,
            testPicture: testPicture, startsSourceEarly: startsSourceEarly)
        // 自动连只连「现在点开始就能直接投」的那台：要先填 Wi‑Fi 的（界面会弹表单的那种）不自动连。规矩和界面
        // 弹不弹表单用同一条（`CastPresentation.castsOverWiFi`）。
        // 新的连接流程：名下没存着热点、手机已在车机网段上的不带凭据试投一次（自动连也算），
        // 没连进来、或者手机不在车机网段上的经蓝牙向车机要（自动连上的那一次只在试投没连进来时要，走的是
        // 「等它收了场才回来」的那一个）——蓝牙连接器要拿到控制器才建得出来，先给控制器一个后接上的口子。
        let askCar = HotspotAsker()
        environment.autoConnectBlocker = CarWiFiForCast.autoConnectBlocker(
            vault: carWiFi, override: wifiOverride, castsOverWiFi: { CastPresentation.castsOverWiFi($0) },
            probesOnCarNetwork: true)
        environment.hotspotFlow = CarWiFiForCast.hotspotFlow(
            vault: carWiFi, override: wifiOverride, castsOverWiFi: { CastPresentation.castsOverWiFi($0) },
            aim: { askCar.aim($0) },
            askCar: { await askCar.ask() }, stopAsking: { await askCar.stop() },
            askCarAndWait: { await askCar.askAndWait() }, carIsHeard: { askCar.hearsACar() },
            appIsInFront: { askCar.appIsInFront() })
        // 「照平常那样开投了，蓝牙让开」由控制器在开投的那一下当场说，和「经蓝牙向车机要」走同一个口子、同一个
        // 先后——不靠下面看快照的那一处补（快照晚到一步会把刚起的蓝牙连接停掉）。
        environment.castBegan = { askCar.castBegan() }
        // 「这一次投屏收场了」走同一个口子：要到热点之后留着的那条蓝牙连接，App 在后台时投屏一收场就放。
        environment.castEnded = { askCar.castEnded() }
        // 「经蓝牙要到热点的那一次，在那个网络上找到了这台车机」也走这个口子：蓝牙那一头拿它记一笔核对。
        environment.bluetoothCarLocated = { askCar.carLocated($0) }
        // 开投 / 收场时另把自己报成（撤掉）「正在播放」：车机的蓝牙媒体键派给的是系统认定的正在播放的 App，
        // 不报的话一条也派不到这里（见 `LiveMediaKeys.castDidStart`）。`CastEnvironment` 是值类型、控制器
        // 拿的是这一刻的副本，所以要赶在造控制器之前把这两个口子包好；媒体键那一头还没造出来，先用盒子装着。
        let mediaKeysBox = MediaKeysBox()
        let castBeganBefore = environment.castBegan
        environment.castBegan = {
            castBeganBefore?()
            Task { @MainActor in mediaKeysBox.keys?.castDidStart() }
        }
        let castEndedBefore = environment.castEnded
        environment.castEnded = {
            castEndedBefore?()
            Task { @MainActor in mediaKeysBox.keys?.castDidEnd() }
        }
        let controller = CastController(environment)
        // 系统媒体键接管：声音随投屏走（不经车机蓝牙音乐）时，方向盘的切歌键到的是手机、不是车机那条连接，
        // 只有接了才送得进车载界面（见 `LiveMediaKeys`）。
        let mediaKeys = LiveMediaKeys(
            send: { await controller.sendMediaKey($0) }, notes: diagnostics?.notes)
        mediaKeys.start()
        mediaKeysBox.keys = mediaKeys
        self.mediaKeys = mediaKeys
        var certificateImporter: (any AccessoryIdentityImporting)?
        // [裁:CarPlay同机 开始]
        certificateImporter = ExperimentalCarPlayRegistration.makeCertificateImporter(
            notes: diagnostics?.notes)
        // [裁:CarPlay同机 结束]
        let bluetoothCar = makeBluetoothCar(controller: controller, copy: copy, notes: diagnostics?.notes)
        if let bluetoothCar {
            askCar.bind(
                { await bluetoothCar.connectEvenIfNotHeard() }, castBegan: { bluetoothCar.castBegan() },
                stop: { await bluetoothCar.cancel() }, castEnded: { bluetoothCar.castEnded() },
                askAndWait: { await bluetoothCar.connectEvenIfNotHeardAndWait() },
                aim: { bluetoothCar.aim($0) },
                heard: { bluetoothCar.hearsACar }, located: { bluetoothCar.carLocated(as: $0) },
                inFront: { bluetoothCar.cameToForeground() })
        }
        model = CastViewModel(
            controller: controller, initial: await controller.snapshot, copy: copy,
            browserReceiverPort: LiveEnvironment.browserReceiverPort,
            manualProtocols: LiveEnvironment.manualProtocols, defaults: .standard,
            diagnostics: diagnostics?.setup, carWiFi: carWiFi,
            certificateImporter: certificateImporter,
            bluetoothCar: bluetoothCar,
            previewOverride: previewOverride,
            hasWiFiOverride: wifiOverride != nil,
            asksCarForHotspot: environment.hotspotFlow != nil)
        #if DEBUG
        startAutoCastIfAsked(notes: diagnostics?.notes)
        if let stores = diagnostics?.setup.stores {
            flushDiagnostics = { stores.forEach { $0.flush() } }
        }
        #endif
        let (reports, reporter) = AsyncStream.makeStream(of: BluetoothListeningEvent.self)
        bluetoothReporter = reporter
        // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 它只是把听车机那一圈报来的几声照先后
        // 递给控制器，不属于哪一次投屏，所以不看取消；② 句柄留着（`bluetoothReports`），和 App 同寿，没有要撤它的
        // 时候；③ 控制器那一头只记不办（不连设备、不开投），多报、晚报都只是清单晚一拍。
        bluetoothReports = Task { for await event in reports { await controller.bluetoothListening(event) } }
        startBluetoothSurvey(notes: diagnostics?.notes)
        if let bluetoothCar, let notes = diagnostics?.notes {
            watchBluetoothCar(bluetoothCar, controller: controller, notes: notes)
        }
    }

    // MARK: 蓝牙听到的车机

    /// 一次点了之后，听多久还没有像车机的就算「没听到车机」。从「蓝牙已发现」那一组点的，车机刚刚才被听到过，
    /// 广播间隔是一秒上下的事；点车机自己那一行的（名下没存着热点）点之前可能一次都没听到过——车机不在跟前时
    /// 这一段会听满，那一行这期间说的是「查找」（`BluetoothCarConnection.Step.searching`）。
    /// 取的是只听的那一头一段的长度。
    private static let bluetoothConnectListenSeconds = BluetoothSurveyPlanner.seconds

    /// 首页「蓝牙听到车机」那一组背后的那一个：听到 → 用户点 → 连车机蓝牙、请它准备热点 →
    /// 拿到名称密码 → 叫控制器照「蓝牙听到的车机」开投（手机去连车机的 Wi‑Fi、在上面找到车机）。**只有用户点了
    /// 才去碰车机**。名称密码只在内存里从脚本的读器交到控制器，不进记录。没有现场记录的地方（存不了盘）不接，
    /// 那一组就不出现。
    private func makeBluetoothCar(
        controller: CastController, copy: CastCopy, notes: (any DiagnosticNotes)?
    ) -> BluetoothCarConnector? {
        #if canImport(UIKit)
        guard let notes else { return nil }
        let memory = bluetoothLinkMemory
        let unnamed = copy.bluetoothCarUnnamed
        let seconds = Self.bluetoothConnectListenSeconds
        let marks = LiveEnvironment.bluetoothMarks()
        let connector = BluetoothCarConnector(
            makeScript: { LiveEnvironment.bluetoothConnectScript(answered: $0) },
            openLink: { script, events in
                let link = BluetoothCarLinkCentral(
                    notes: notes, seconds: seconds, channels: script.channels, only: script.only,
                    notThese: script.notThese, mayStandIn: script.mayStandIn,
                    memory: memory, marks: marks, events: events)
                return BluetoothCarConnector.Link(link: link) { link.start() }
            },
            cast: { name, network in
                await controller.castToCarHeardOverBluetooth(
                    named: name ?? unnamed,
                    wifi: CarWiFiCredentials(networkName: network.name, password: network.password),
                    via: LiveEnvironment.bluetoothCarProtocol)
            },
            castOnPresentNetwork: {
                await controller.castToCarAlreadyOnTheNetwork(via: LiveEnvironment.bluetoothCarProtocol)
            },
            stopCast: { await controller.stopCasting() },
            backgroundTime: { expiring in
                // 和车机的蓝牙连接还保着没断、App 又在后台的那一下叫：向系统要一小段后台时间，把「连上至少保持
                // 2 秒」保满。系统不给为 nil（那一头当场断）。
                // 叫它的有两处，不在同一条线程上：退到后台的那一下（`BluetoothCarConnector.leftForeground()`，
                // 主线程上）；在后台里投屏收场、放掉留着的那一条的那一下（`castEnded()`，控制器自己的线程上）。
                // 向系统要的那一句只能在主线程上说，所以后一处换到主线程上问完再回来——在那里断言「我在主线程上」
                // 会让 App 当场退出。
                let asks: @MainActor @Sendable () -> Int? = {
                    let identifier = UIApplication.shared.beginBackgroundTask(
                        withName: "castlink.ble.hold"
                    ) { expiring() }
                    return identifier == .invalid ? nil : identifier.rawValue
                }
                let granted =
                    Thread.isMainThread
                    ? MainActor.assumeIsolated(asks)
                    : DispatchQueue.main.sync { MainActor.assumeIsolated(asks) }
                guard let task = granted else { return nil }
                return {
                    // 连接断开的那一下叫，哪条线程上都有可能。系统说时间到了的那一回是在主线程上，要当场交还。
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: task))
                        }
                    } else {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                UIApplication.shared.endBackgroundTask(
                                    UIBackgroundTaskIdentifier(rawValue: task))
                            }
                        }
                    }
                }
            },
            notes: notes, clock: SystemClock(), marksStore: UserDefaultsKeyValueStore())
        bluetoothCar = connector
        return connector
        #else
        return nil
        #endif
    }

    /// 看着连接器「正在办没有」：办着的时候只听的那一头让开（两头同时用蓝牙没有好处，听到的也不再往那一行上
    /// 报）；办完了再照「在不在投」决定听不听。办完的那一下问的是控制器——成了的话那一次投屏已经开始，界面
    /// 手里那份快照可能还没到。
    ///
    /// 连接器每走一步也照先后报给控制器（`CastController.bluetoothConnection`）：控制器自己起的那一回，它把
    /// 那几步和没成的原因挂到首页车机表里那一台名下。
    private func watchBluetoothCar(
        _ connector: BluetoothCarConnector, controller: CastController, notes: any DiagnosticNotes
    ) {
        let connections = connector.connections()
        // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 它跟 App 一样长（连接器的流不会完），句柄留着，没有要取消它的时候；
        // ② 里面只等三样——流的下一个值、把这个值报给控制器、问控制器一句现在的快照（后两样都是控制器自己的
        // 队上答，不等投屏办完）；
        // ③ 流是按先后给的，一次处理完一个值再取下一个，`bluetoothConnecting` 只在这里改。
        bluetoothCarWatch = Task { @MainActor [weak self] in
            for await connection in connections {
                await controller.bluetoothConnection(connection)
                guard let self else { return }
                let working = connection.isWorking
                guard working != self.bluetoothConnecting else { continue }
                self.bluetoothConnecting = working
                let casting = working ? true : await controller.snapshot.session != nil
                self.bluetoothCastingChanged(to: casting || self.bluetoothConnecting, notes: notes)
            }
        }
    }

    /// 蓝牙上只听不连的那一头：听车机的投屏应用在低功耗蓝牙上的广播——它用这条路把热点名称和密码交给手机。
    /// 听到像车机的，首页出「蓝牙听到车机」那一组（`makeBluetoothCar`）。
    /// 记什么、不记什么的规矩在 `BluetoothSurveyLog`：旁人的设备不记名字，谁的地址都不记。头一次听时系统会问
    /// 许不许用蓝牙。
    ///
    /// - 只在选的投屏协议是蓝牙帮得上的那一种（`LiveEnvironment.bluetoothCarProtocol`）时起头听：帮不上的时候
    ///   不去问用户要蓝牙权限。点了名要听的（调试启动参数、预约的探测）不看这一条。听着的时候协议换成了别的：
    ///   这一段听满了就不再起下一段（记 `why=protocol`）。
    /// - 自动的：App 在前台、**没在投也没在开投**的时候一直听（网络上已经有车机也接着听——首页那张车机清单要
    ///   接着找别的车机；听到了谁、这一段怎么收的场，照先后报给控制器，`bluetoothReporter`）：15 秒一段，一段听满紧接着
    ///   起下一段，不歇，也没有时间上限（车机只在上电后头 3 分钟、或者它的投屏应用在前台时广播，人和车谁先到位
    ///   说不准）。**只听，不连任何设备。** 没有界面开关（用户在车上是点图标启动的，带不了
    ///   启动参数）。头一次打开、还在引导页上的时候不听，引导走完再听；没听上的（用户还在看系统的许可框、
    ///   蓝牙关着）这一轮不再试，回到前台是新的一轮。
    /// - **开投了、App 离开前台了，当场停**，这一轮到此为止：蓝牙不碰投屏那条路。投屏结束、App 还在前台，就
    ///   再起一轮。规矩和耗电上的考虑在 `BluetoothSurveyPlanner`（有用例）。
    /// - 启动参数（我们自己用，只在调试构建里认）：`-CastLinkBLEScan <秒>` 这一次启动就听这么多秒（1…120，同样没在投才听）；
    ///   `-CastLinkBLEServices <标识,标识>` 广播了这些服务标识的也算像车机；`-CastLinkBLEConnect` 这个进程里
    ///   像车机的连上去列服务和特征（不读值、不写）——车机被连上会不会换界面读清楚之前，不许在实车上带它。
    /// - 预约一次探测（调试构建里的 `-CastLinkBLEProbeOnce`，见 `probeBluetoothIfBooked`）：约着的时候，轮到听的
    ///   那一段改成探测。
    /// 各记一笔 `debug.ble`（题目的名字是只在调试构建里听的时候起的，读记录的工具认它，没改）。
    private func startBluetoothSurvey(notes: (any DiagnosticNotes)?) {
        guard let notes, let model else { return }
        bluetoothPlanner = BluetoothSurveyPlanner(casting: model.snapshot.session != nil)
        #if DEBUG
        bookBluetoothProbeIfAsked(notes: notes)
        #endif
        // 开投了（连接中也算）就停，那一段不算数；投屏结束了，App 还在前台，再起一轮。
        // 这两种时候「蓝牙听到车机」那一组也收起来：照平常那样投着、车机已经在清单里，用不着蓝牙这条路。
        // 开投了的那一种，连接器要是正连着车机问热点（用户点了那一组之后车机才在网络上露面、自动连上了），
        // 当场让开——那一声由控制器在开投的那一下说（`CastEnvironment.castBegan`，上面接的），不在这里看快照说；
        // 只是清单里有了车机、没人去投它的，正在问的接着问。
        bluetoothSurveyWatch = model.$snapshot.sink { [weak self] snapshot in
            guard let self else { return }
            if snapshot.session == nil, !snapshot.receivers.rows.isEmpty {
                self.bluetoothCar?.dismiss()
            }
            // 网络上已经有车机时也接着听（首页那张车机清单要接着找别的车机）：不再把「找到车机了」说给规矩听。
            self.bluetoothCastingChanged(
                to: snapshot.session != nil || self.bluetoothConnecting, notes: notes)
        }
        // 投屏协议换成了蓝牙帮得上的那一种：起一轮（换之前因为帮不上没听）。
        bluetoothProtocolWatch = model.$snapshot.map(\.selectedReceiverProtocol).removeDuplicates()
            .dropFirst()
            .sink { [weak self] selected in
                guard selected == LiveEnvironment.bluetoothCarProtocol else { return }
                // 另起的任务（和上面「再起一轮」那一处一个道理）：快照是在改之前发出来的，等它落定再问；进去之后
                // 问的是 `bluetoothPlanner`，这一轮该不该听由它答，来晚了、来重了都不会多听一段。
                Task { @MainActor [weak self] in
                    self?.surveyBluetoothIfIdle(
                        notes: notes, seconds: BluetoothSurveyPlanner.seconds, why: "protocol")
                }
            }
        // 头一次打开时引导页还在：不听（头一次听系统会弹许可框，不抢在引导前面）；引导走完那一下补上。
        bluetoothOnboardingWatch = model.$onboarding.dropFirst().sink { [weak self] onboarding in
            guard onboarding == nil else { return }
            Task { @MainActor [weak self] in
                self?.surveyBluetoothIfIdle(
                    notes: notes, seconds: BluetoothSurveyPlanner.seconds, why: "onboarded")
            }
        }
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-CastLinkBLEScan"), index + 1 < arguments.count,
            let seconds = Int(arguments[index + 1]), (1...120).contains(seconds)
        {
            surveyBluetoothIfIdle(notes: notes, seconds: seconds, why: "launch", onlyInFront: false)
        }
        #endif
        #if canImport(UIKit)
        // 回到前台：先告诉连接器，再看要不要听一轮。告诉连接器的这一句和下面退到后台的那一句成对，连接器在两句
        // 之间不起新的蓝牙连接（`BluetoothCarConnector.inForeground`）。**两句都在通知到的那一下当场说**（通知是在
        // 主线程上到的），不放进另起的任务里：两个各自另起的任务不保证先后，快切出去又切回来时「回」跑在「退」
        // 前面，连接器就一直当自己在后台、蓝牙那条路不起。听不听一轮照旧另起任务去问。
        bluetoothSurveyForeground = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bluetoothCar?.cameToForeground()
            }
            Task { @MainActor in
                self?.surveyBluetoothIfIdle(
                    notes: notes, seconds: BluetoothSurveyPlanner.seconds, why: "foreground")
            }
        }
        // 离开前台就停：退到后台之后系统本来就不让接着听；连着车机问到一半的更不能挂在那里（App 被挂起之后
        // 超时的闹钟不走，和车机的蓝牙连接会一直占着）。被这样打断的那一次不算数，回到前台再来。
        bluetoothSurveyBackground = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bluetoothCar?.leftForeground()
            }
            Task { @MainActor in
                guard let self else { return }
                switch self.bluetoothPlanner.leftForeground() {
                case .stop: self.stopBluetooth(notes: notes, why: "background", resting: false)
                case .roundOver: self.stopBluetooth(notes: notes, why: "background", resting: true)
                case .none, .listenAgain: break
                }
            }
        }
        // 走到这里时 App 多半已经在前台了，那一声通知早过了：补这一次。被系统在后台拉起来的反过来——退到后台的
        // 那一声不会再来，先告诉连接器「不在前台」（现在没有在后台去碰蓝牙的路；以后有了后台启动不至于漏）。
        if UIApplication.shared.applicationState == .active {
            surveyBluetoothIfIdle(notes: notes, seconds: BluetoothSurveyPlanner.seconds, why: "foreground")
        } else if UIApplication.shared.applicationState == .background {
            bluetoothCar?.leftForeground()
        }
        #endif
    }

    /// 「在投」变了（对听的那一头来说，正在蓝牙里连车机、问热点也算在投）：该停的停，该再起一轮的再起。
    private func bluetoothCastingChanged(to casting: Bool, notes: any DiagnosticNotes) {
        apply(bluetoothPlanner.castingChanged(to: casting), stopped: "cast", again: "afterCast", notes: notes)
    }

    private func apply(
        _ change: BluetoothSurveyPlanner.Change, stopped: String, again: String, notes: any DiagnosticNotes
    ) {
        switch change {
        case .stop:
            stopBluetooth(notes: notes, why: stopped, resting: false)
        case .roundOver:
            stopBluetooth(notes: notes, why: stopped, resting: true)
        case .listenAgain:
            // 快照是在改之前发出来的：等它落定再看「没在投」「没找到车机」。
            Task { @MainActor [weak self] in
                self?.surveyBluetoothIfIdle(notes: notes, seconds: BluetoothSurveyPlanner.seconds, why: again)
            }
        case .none:
            break
        }
    }

    /// 这一轮到此为止（开投了 / 退到后台了）：正在听的、正在探的停掉。记一笔——`resting` 是
    /// 那一刻正好在两段之间、没有要停的：也记，不然读记录的人只看得到「后面没有下一段了」。收尾的每一笔都带
    /// `parts`（这一轮起听过几段，当场停掉的那一段也算）：一轮里第 9 段起大多数段不逐笔记
    /// （`BluetoothSurveyRound.notesInFull`），没有它就不知道这一轮听了多久。
    private func stopBluetooth(notes: any DiagnosticNotes, why: String, resting: Bool) {
        // 被提前收掉的这一段不算「听了一段没听到」：先说一声，再停（它收场是在自己的队列上回话的）。
        bluetoothEars?.cutShort()
        bluetoothEars = nil
        bluetoothSurvey?.stop()
        bluetoothSurvey = nil
        bluetoothReporter?.yield(.stopped(why == "background" ? .notInFront : .casting))
        #if DEBUG
        bluetoothProbe?.stop()
        bluetoothProbe = nil
        bluetoothProbeLink = nil
        #endif
        notes.note(
            "debug.ble",
            [
                "param": "stopped", "why": why, "during": resting ? "resting" : "listening",
                "parts": "\(bluetoothPlanner.partsThisRound)",
            ])
    }

    /// 这一次是不是点了名要听的（预约着一次探测）：点了名的不看「选的投屏协议帮不帮得上」。只在调试构建里有。
    private func bluetoothIsAskedForByName() -> Bool {
        #if DEBUG
        guard let store = UserDefaultsKeyValueStore() else { return false }
        return BluetoothProbeBooking(store: store).booked(at: Date()) != nil
        #else
        return false
        #endif
    }

    /// 一段自己收场之后：听满了的紧接着问下一段（不歇；那一问不算起头，`why` 还是这一轮起头的那件事），没听上的
    /// 这一轮完了、记一笔收尾（`why=unavailable`）——连同被打断时的那几种、一段听满了回来却听不了的那几种
    /// （`surveyBluetoothIfIdle` 里 `.over`），起听过的每一轮都以一笔 `debug.ble param=stopped` 收尾。后面没有
    /// 下一段、又没有这一笔的，是记录取得早、进程没了，或者后面跟着另一笔 `param=scan`（听着时来了新的起头，
    /// 这一轮从那一次重新算）。
    private func afterBluetoothPart(
        _ finish: BluetoothSurveyPlanner.Finish, notes: any DiagnosticNotes, why: String
    ) {
        switch finish {
        case .again:
            surveyBluetoothIfIdle(
                notes: notes, seconds: BluetoothSurveyPlanner.seconds, why: why, opens: false)
        case .roundAbandoned:
            notes.note(
                "debug.ble",
                ["param": "stopped", "why": "unavailable", "parts": "\(bluetoothPlanner.partsThisRound)"])
        case .stale:
            break
        }
    }

    /// - opens: 这一问是不是一次起头（回到前台、引导走完、投屏结束、车机不见了、启动参数点名）；一段听满了回来问的不是。
    private func surveyBluetoothIfIdle(
        notes: any DiagnosticNotes, seconds: Int, why: String, onlyInFront: Bool = true, opens: Bool = true
    ) {
        guard let model else { return }
        #if canImport(UIKit)
        let inFront = UIApplication.shared.applicationState == .active
        #else
        let inFront = true
        #endif
        // 系统此刻说 App 是活动的：再告诉连接器一遍「在前台」。平常回前台那一声通知已经说过了（上面那一处）；这里
        // 是另一条不靠那一声的路——那一声万一没到、或者和退后台那一句到反了，连接器会一直当自己在后台、蓝牙那条
        // 路再也不起，有了这一句下一回问要不要听的时候就改回来。
        if inFront { bluetoothCar?.cameToForeground() }
        let clock = SystemClock()
        // 正在蓝牙里连车机、问热点的时候也不听（那一条通道在用蓝牙）。
        let casting = model.snapshot.session != nil || bluetoothConnecting
        // 选的投屏协议不是蓝牙帮得上的那一种：不起头听（头一次听系统会问许不许用蓝牙，帮不上的时候不去问）。
        // 点了名要听的（启动参数那一种不限前台、预约着探测）不看这一条。一轮已经起了头、听着的时候协议换成了
        // 别的：这一段听满了回来问下一段时到此为止（`useful`；一轮没有时间上限，不收住就一直听下去）。
        let useful =
            model.snapshot.selectedReceiverProtocol == LiveEnvironment.bluetoothCarProtocol
            || bluetoothIsAskedForByName()
        if opens, onlyInFront, !useful {
            if !casting, inFront, model.onboarding == nil {
                notes.note("debug.ble", ["param": "skipped", "why": "protocol", "asked": why])
            }
            bluetoothReporter?.yield(.stopped(.otherProtocol))
            return
        }
        let ticket: Int
        let part: Int
        switch bluetoothPlanner.mayListen(
            opens: opens, casting: casting, inFront: inFront, introducing: model.onboarding != nil,
            mustBeInFront: onlyInFront, useful: useful || opens)
        {
        case .no:
            return
        case .over(let ending):
            // 一段听满了回来问下一段却听不了：这一轮到此为止，照样记一笔收尾（不然它就悄悄完了）。
            // 这时没有正在听的，没有要停的。
            let ended: String
            switch ending {
            case .cast: ended = "cast"
            case .carFound: ended = "carFound"
            // 不在前台活动状态、又没退到后台（下拉通知栏、盖着横幅）：和退到后台的 `background` 分开说。
            case .notInFront:
                ended = "inactive"
                bluetoothCar?.stoppedListening()
            case .introducing: ended = "introducing"
            case .notUseful: ended = "protocol"
            }
            switch ending {
            case .cast, .carFound: bluetoothReporter?.yield(.stopped(.casting))
            case .notInFront, .introducing: bluetoothReporter?.yield(.stopped(.notInFront))
            case .notUseful: bluetoothReporter?.yield(.stopped(.otherProtocol))
            }
            notes.note(
                "debug.ble",
                [
                    "param": "stopped", "why": ended, "during": "resting",
                    "parts": "\(bluetoothPlanner.partsThisRound)",
                ])
            return
        case .listen(let granted, let number):
            ticket = granted
            part = number
        }
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        var services: [String] = []
        if let index = arguments.firstIndex(of: "-CastLinkBLEServices"), index + 1 < arguments.count {
            services = arguments[index + 1].split(separator: ",").map(String.init)
        }
        // 预约着探测的时候，一轮里只有头几段拿去探测，之后这一轮照平常那样只听不连；下一轮重新算。一轮没有
        // 时间上限：段段都探的话，认不出是同一台的车机（它换了随机地址）每 15 秒被连一回没有头，探测每段固定记的
        // 那几笔也会把现场记录的额度用完——用完之后真问到的回答记不上。
        if part <= Self.bluetoothProbeParts,
            probeBluetoothIfBooked(
                notes: notes, seconds: seconds, services: services, why: why, ticket: ticket)
        {
            return
        }
        // 连上去列服务的那一种（我们自己带参数才有）一轮只在头一段做：不隔 15 秒去连同一台一回。
        let connects = arguments.contains("-CastLinkBLEConnect") && part == 1
        #else
        let services: [String] = []
        let connects = false
        #endif
        // 这一笔一轮只记一次（头一段）：后面照记的段各有自己的 `ble.scan state=started part=`，不再占这个题目的
        // 额度（预约探测的那几笔也记在这个题目下）。
        if part == 1 {
            notes.note(
                "debug.ble",
                ["param": "scan", "why": why, "seconds": "\(seconds)", "connects": connects ? "1" : "0"])
        }
        bluetoothRound.begins(part: part, now: clock.now())
        // 这一段听到像车机的：告诉首页那一组（只是听到，不连）。听满了一段却没有像车机的：那一组收起来，
        // 首页一台车机都没找到的话在「正在搜索车机」下面说一句该怎么办（`noLongerHeard(afterListening:)`）。
        // 两样都是扫描器在它自己的队列上说的，有先后；被提前收掉的那一段不算「没听到」（`stopBluetooth`）。
        let ears = BluetoothPartEars()
        let car = bluetoothCar
        let reporter = bluetoothReporter
        // 上一轮听完了还没听到的：现在又在听了。
        car?.listening()
        // 收场时把它放掉（它在自己的队列上说的，回主线程再动）：之后开投就没有「正在听的」可停了。
        let scanner = BluetoothSurveyScanner(
            notes: notes, seconds: seconds, carServices: services, connects: connects,
            round: bluetoothRound, part: part, marks: LiveEnvironment.bluetoothMarks(),
            availability: { now in
                car?.bluetoothIs(now)
                switch now {
                case .usable: reporter?.yield(.partBegan)
                case .off:
                    ears.saidWhyItCouldNotListen()
                    reporter?.yield(.unavailable(.poweredOff))
                case .notAllowed:
                    ears.saidWhyItCouldNotListen()
                    reporter?.yield(.unavailable(.unauthorized))
                }
            },
            finished: { [weak self] listened in
                if listened, ears.heardNothingInAWholePart { car?.noLongerHeard(afterListening: seconds) }
                // 听上了的：听满的才算一段（被当场停掉的不算）。没听上、又没说过为什么的（这台设备没有蓝牙、
                // 系统还没说——用户还在看许可框）：照「还没说」报。被我们自己停掉的（开投了、退到后台了）什么
                // 都不报：为什么不听 `stopBluetooth` 已经报过了，这一声落在它后面会把「在投」盖成「没许可」。
                if listened {
                    reporter?.yield(.partEnded(whole: !ears.wasCutShortBeforeItEnded))
                } else if !ears.hasSaidWhyItCouldNotListen, !ears.wasCutShortBeforeItEnded {
                    reporter?.yield(.unavailable(.unknown))
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let finish = self.bluetoothPlanner.finished(ticket, listened: listened)
                    if !self.bluetoothPlanner.isListening {
                        self.bluetoothSurvey = nil
                        self.bluetoothEars = nil
                    }
                    self.afterBluetoothPart(finish, notes: notes, why: why)
                }
            },
            heardCar: { name in
                ears.heard()
                car?.heard(name: name)
            },
            sighted: { heard in reporter?.yield(.heard(heard)) })
        bluetoothSurvey = scanner
        bluetoothEars = ears
        scanner.start()
    }

    #if DEBUG
    /// 启动参数 `-CastLinkBLEProbeOnce [手机种类]`：预约一次蓝牙探测（存在本机，48 小时没用上就作废），只问车机的
    /// 能力。后面可以跟一个数，是报给车机的手机种类；不跟就是 1——车机把不是 0 的当苹果手机（0 会让车机等手机
    /// 开热点，实车上不用）。同时带 `-CastLinkBLEProbeBuildNet` 才连「请车机建网」一起问：热点已经开着时车机
    /// 该是只把现有的名称密码答回来、不重开不改，车机屏换不换界面不清楚，实车上没验——带之前先征得车主
    /// 同意，带的那一次要有人在车上看着车机屏。`-CastLinkBLEProbeCancel`：取消。没带这些、但约着的，记一笔让读记录的人知道。
    /// `-CastLinkBLEProbeAlso <服务号[,服务号][/厂商数据字节数]>`（和 `-CastLinkBLEProbeOnce` 一起给）：这一次额外
    /// 认哪种广播（`BluetoothCarHint`）。跟预约一起存——车上是点图标启动的，带不了启动参数；写得不对的不要，
    /// 记一笔。
    private func bookBluetoothProbeIfAsked(notes: any DiagnosticNotes) {
        guard let store = UserDefaultsKeyValueStore() else { return }
        let booking = BluetoothProbeBooking(store: store)
        let arguments = ProcessInfo.processInfo.arguments
        func plan(_ booked: BluetoothProbeBooking.Booked, state: String) -> [DiagnosticNote.Field] {
            var fields: [DiagnosticNote.Field] = [
                .init("param", "probe"), .init("state", state), .init("phoneType", "\(booked.phoneType)"),
                .init("plan", booked.buildsNetwork ? "buildNet" : "ask"),
            ]
            if let hint = booked.hint { fields.append(.init("also", hint.word)) }
            return fields
        }
        if arguments.contains("-CastLinkBLEProbeCancel") {
            booking.clear()
            notes.note("debug.ble", ["param": "probe", "state": "cancelled"])
        } else if let index = arguments.firstIndex(of: "-CastLinkBLEProbeOnce") {
            // 后面跟着一个数就照它报手机种类；没跟就照苹果手机报。
            let given = index + 1 < arguments.count ? Int(arguments[index + 1]) : nil
            let phoneType = given ?? BluetoothProbeBooking.defaultPhoneType
            let buildsNetwork = arguments.contains("-CastLinkBLEProbeBuildNet")
            var hint: BluetoothCarHint?
            if let also = arguments.firstIndex(of: "-CastLinkBLEProbeAlso") {
                hint = also + 1 < arguments.count ? BluetoothCarHint(word: arguments[also + 1]) : nil
                if hint == nil { notes.note("debug.ble", ["param": "probe", "state": "badAlso"]) }
            }
            let booked = BluetoothProbeBooking.Booked(
                at: Date(), phoneType: phoneType, buildsNetwork: buildsNetwork, hint: hint)
            booking.book(booked)
            notes.record(DiagnosticNote(topic: "debug.ble", fields: plan(booked, state: "booked")))
        } else if let booked = booking.booked(at: Date()) {
            notes.record(DiagnosticNote(topic: "debug.ble", fields: plan(booked, state: "pending")))
        }
    }

    /// 预约着探测的时候，一轮里头几段拿去探测（`probeBluetoothIfBooked`；叫它的那一处写着为什么只有头几段）。
    private static let bluetoothProbeParts = 8

    /// 预约着一次探测的话，轮到听的这一段改成探测：听到像车机的那一台就连上去，照脚本问一遍它的热点信息，
    /// 把回答记下来（`ble.probe`；密码只记长度），断开。返回这一段是不是拿去探测了。
    ///
    /// **没预约就什么都不做**——不带 `-CastLinkBLEProbeOnce` 启动过，这里一个字节都不写、不连任何设备。
    /// 预约是一次性的：一开始连就先清掉（App 这时被杀掉也不会下次再去连）。收场时一个字节都没写出去、而且是
    /// 下面这几种，不算用掉，把预约放回去：被开投 / 退后台打断；连上的那一台没有那个服务、或者根本没连上
    /// （车上另有一台同名的普通蓝牙；那一台记在 `bluetoothLinkMemory` 里，
    /// 这个进程里下一轮不再连它）。进到了那个服务里才出的事（订不上通知、建立超时、对方断开——可能弹过配对框）
    /// 算用掉，不再去碰车机；对面要求先配对的（`pairingRequired`）也算用掉。没听到像车机的也不算。
    /// 这是会去连车机蓝牙的调试手段：在实车上用之前先征得车主同意。
    private func probeBluetoothIfBooked(
        notes: any DiagnosticNotes, seconds: Int, services: [String], why: String, ticket: Int
    ) -> Bool {
        guard let store = UserDefaultsKeyValueStore() else { return false }
        let booking = BluetoothProbeBooking(store: store)
        guard let booked = booking.booked(at: Date()) else { return false }
        let script = LiveEnvironment.bluetoothProbeScript(
            phoneType: booked.phoneType, buildsNetwork: booked.buildsNetwork)
        guard let script else {
            if !bluetoothProbeSaidNoScript {
                bluetoothProbeSaidNoScript = true
                notes.note("debug.ble", ["param": "probe", "state": "noScript"])
            }
            return false
        }
        notes.note(
            "debug.ble", ["param": "probe", "state": "listening", "why": why, "seconds": "\(seconds)"])
        // 一开始连就把预约清掉（App 这时被杀掉也不会下次再去连）。这一下是在跑法的锁里叫的，和「被开投叫停」
        // 有定的先后：先开始连的，叫停时算试过，没写出字节的话下面把预约放回去；先被叫停的，这一下不叫。
        let run = BluetoothProbeRun(
            script: script, notes: notes, clock: SystemClock(), began: { booking.clear() }
        ) { [weak self] outcome in
            let neverReachedTheService: [BluetoothProbeRun.Ending] = [
                .stopped, .serviceMissing, .connectFailed, .connectTimedOut,
            ]
            let keeps = !outcome.wrote && neverReachedTheService.contains(outcome.ending)
            if outcome.attempted, keeps { booking.book(booked) }
            let used = outcome.attempted && !keeps
            notes.note(
                "debug.ble",
                ["param": "probe", "state": used ? "used" : "kept", "why": outcome.ending.rawValue])
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 收场的那几笔当场写到盘上：探完用户多半马上把 App 划掉，排着没写的就丢了。
                self.flushDiagnostics()
                let finish = self.bluetoothPlanner.finished(
                    ticket, listened: outcome.ending != .unavailable)
                if !self.bluetoothPlanner.isListening {
                    self.bluetoothProbe = nil
                    self.bluetoothProbeLink = nil
                }
                self.afterBluetoothPart(finish, notes: notes, why: why)
            }
        }
        let link = BluetoothCarLinkCentral(
            notes: notes, seconds: seconds, carServices: services, hints: booked.hint.map { [$0] } ?? [],
            channels: script.channels, memory: bluetoothLinkMemory
        ) { [run] event in run.handle(event) }
        run.attach(link)
        bluetoothProbe = run
        bluetoothProbeLink = link
        link.start()
        return true
    }

    /// `-CastLinkPreview off|on` 后面那个词；没给、给的不是这两个时为 nil（照设置）。
    private static func previewOverride(_ arguments: [String]) -> Bool? {
        guard let index = arguments.firstIndex(of: "-CastLinkPreview"), index + 1 < arguments.count else {
            return nil
        }
        switch arguments[index + 1] {
        case "on": return true
        case "off": return false
        default: return nil
        }
    }

    /// `-CastLinkOperate landscape|portrait|watch` 后面那个词；没给、给的不是这三个时为 nil。只在演示模式里用
    /// （见 `run()` 里演示那一支）。
    private static func operationStart(_ arguments: [String]) -> PreviewOperationStart? {
        guard let index = arguments.firstIndex(of: "-CastLinkOperate"), index + 1 < arguments.count else {
            return nil
        }
        switch arguments[index + 1] {
        case "landscape": return .landscape
        case "portrait": return .portrait
        case "watch": return .watching
        default: return nil
        }
    }

    /// `-CastLinkSettings top|experiments|experimentChoice|diagnostics|certificate` 后面那个词；没给、给的不是
    /// 这几个时为 nil。
    /// 只在演示模式里用（见 `run()` 里演示那一支）。
    private static func settingsStart(_ arguments: [String]) -> SettingsStart? {
        guard let index = arguments.firstIndex(of: "-CastLinkSettings"), index + 1 < arguments.count else {
            return nil
        }
        switch arguments[index + 1] {
        case "top": return .top
        case "experiments": return .experiments
        case "experimentChoice": return .experimentChoice
        case "diagnostics": return .diagnostics
        case "certificate": return .certificate
        default: return nil
        }
    }

    /// `-CastLinkDemoCertificate <情形>` 后面那个词（`DemoCertificate.Kind`）；没给、给的不是那几个词时为 nil。
    /// 只在演示模式里用。
    private static func demoCertificate(_ arguments: [String]) -> DemoCertificate? {
        guard let index = arguments.firstIndex(of: "-CastLinkDemoCertificate"), index + 1 < arguments.count
        else { return nil }
        return DemoCertificate(word: arguments[index + 1])
    }

    /// 调试用的启动参数 `-CastLinkOrientation landscape|portrait|roundtrip`：界面一出来就请系统把它横过来 / 竖回来。
    /// 模拟器里转不了屏（`simctl` 没有这一样），横放的排法只有靠它截图看。`portrait` 是转回来用的：模拟器里请系统
    /// 横过去之后，那台「设备」就一直横着——关了再开、换一个没带这个参数的启动，还是横的。
    /// `roundtrip`：用着的时候横过去再竖回来——起来 15 秒后横过去，再过 15 秒竖回来，之后不动（截图在启动后 50 秒起）。
    /// 看的是转回竖屏之后首页的样子（大标题回没回来、预览那一块重建之后的比例）：`portrait` 那一种是启动的那一下就在转，
    /// 和用着的时候转不是一回事。只在调试构建里认；没给、给的是别的词，什么都不做。
    static func turnAsAsked() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "-CastLinkOrientation"), flag + 1 < arguments.count else {
            return
        }
        switch arguments[flag + 1] {
        case "landscape": turn(to: .landscapeRight)
        case "portrait": turn(to: .portrait)
        case "roundtrip":
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            turn(to: .landscapeRight)
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            turn(to: .portrait)
        default: return
        }
    }

    private static func turn(to asked: UIInterfaceOrientationMask) {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: asked))
        }
    }

    /// 调试用的启动参数：给测试环境的 Wi‑Fi 名称 / 密码，免得在手机上手打。Wi‑Fi 是每台接收端各记各的，所以：
    /// - `-CastLinkWiFiName <名称>` + 可选 `-CastLinkWiFiPassword <密码>`（不传按开放网络空密码）：**不落盘**，只在
    ///   这一个进程里盖过存着的——这个进程投哪一台都带它，进程没了就没了，用户给各台接收端存的一样不动
    ///   （返回值就是它；`debug.wifi_seed status=override`。在家试投不该改掉存给那台车的）。
    /// - 再加 `-CastLinkWiFiFor <键>`：存进钥匙串，存给那一台（键是 `协议|身份`，比如 `easyconn.reverse|HU-0001`、
    ///   `browser.receiver|`，和画面尺寸、帧率那两样同一个键）。`status=saved`。
    /// - `-CastLinkWiFiClear`：清除已保存的 Wi‑Fi 凭据——带 `-CastLinkWiFiFor <键>` 只清那一台（`scope=one`），
    ///   不带清每一台（`scope=all`，会删用户存的）。
    /// - 键不像样（`ReceiverKeyShape`）：`status=bad_key`，这一次什么都不做。
    /// 仅 `#if DEBUG` 编入，诊断只记 `debug.wifi_seed status=`，绝不记名称、密码和键（键里有接收端的身份）。
    private func seedCarWiFiIfAsked(
        carWiFi: CarWiFiVault?, notes: (any DiagnosticNotes)?
    ) -> CarWiFiCredentials? {
        let arguments = ProcessInfo.processInfo.arguments
        func word(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        let receiver = word(after: "-CastLinkWiFiFor")
        // 键不像「协议|身份」（引号没被命令行剥掉、少了 `|`、被空格拆开）：什么都不存、不清，也不拿它当
        // 覆盖值——存进去不报错，可之后哪一台也对不上。
        if let receiver, !ReceiverKeyShape.isPlausible(receiver) {
            notes?.note("debug.wifi_seed", ["status": "bad_key"])
            return nil
        }
        if arguments.contains("-CastLinkWiFiClear") {
            guard let carWiFi else {
                notes?.note("debug.wifi_seed", ["status": "unavailable"])
                return nil
            }
            do {
                if let receiver {
                    try carWiFi.clear(for: receiver)
                } else {
                    try carWiFi.clearAll()
                }
                notes?.note(
                    "debug.wifi_seed", ["status": "cleared", "scope": receiver == nil ? "all" : "one"])
            } catch {
                notes?.note("debug.wifi_seed", ["status": "clear_failed"])
            }
            return nil
        }
        guard let name = word(after: "-CastLinkWiFiName") else { return nil }
        let password = word(after: "-CastLinkWiFiPassword") ?? ""
        let secured = password.isEmpty ? "0" : "1"
        guard let receiver else {
            notes?.note("debug.wifi_seed", ["status": "override", "secured": secured])
            return CarWiFiCredentials(networkName: name, password: password)
        }
        guard let carWiFi else {
            notes?.note("debug.wifi_seed", ["status": "unavailable"])
            return nil
        }
        do {
            try carWiFi.save(networkName: name, password: password, for: receiver)
            notes?.note("debug.wifi_seed", ["status": "saved", "secured": secured])
        } catch {
            notes?.note("debug.wifi_seed", ["status": "failed"])
        }
        return nil
    }

    /// 调试用的启动参数 `-CastLinkAutoCast <接收端种类>`（例如 `browser.receiver`）：启动之后，等这一种接收端出现在
    /// 列表里，就自动向它开始投屏——和在首页点那一行走的是同一个入口。
    ///
    /// 给「装到手机 → 自动投 → 取诊断」的真机回路用（`Tools/xcode/device-cast.sh`），这样验证一遍不用人去点。
    /// 启动参数只有经数据线从配对过的电脑启动 App 时才给得了；这段代码只在调试构建里，发布构建里没有。
    /// 只起一次；30 秒里没等到那一种接收端就算了。每一步都记进诊断（`debug.autocast`），读记录的人看得出这一遍
    /// 不是人点的。轮到它点的时候控制器已经自己在投这一种了（上次用的接收端出现时自动连的），就不再点：
    /// 记 `state=already_casting`，那一遍接着投。
    ///
    /// 列表里只有设置里选定的那一种投屏协议的接收端，所以先把投屏协议换成这一种——和在设置里选一样，会记住。
    ///
    /// 再给 `-CastLinkAutoStopAfter <秒>`：开始投屏之后过这么多秒自己停（和点「停止投屏」走同一个入口）。
    /// 这样每一遍都有收场的那几笔（`cast.end`、各路的总账），不用靠结束进程收场——那样记录停在半截。
    private func startAutoCastIfAsked(notes: (any DiagnosticNotes)?) {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "-CastLinkAutoCast"), flag + 1 < arguments.count else {
            return
        }
        let sink = arguments[flag + 1]
        var stopAfter: UInt64?
        if let stopFlag = arguments.firstIndex(of: "-CastLinkAutoStopAfter"), stopFlag + 1 < arguments.count,
            let seconds = UInt64(arguments[stopFlag + 1]), (1...3600).contains(seconds)
        {
            stopAfter = seconds
        }
        notes?.note("debug.autocast", ["sink": sink, "state": "waiting"])
        autoCast = Task { [weak self] in
            for _ in 0..<60 {
                guard let model = self?.model else { return }
                if model.snapshot.selectedReceiverProtocol?.raw != sink,
                    let id = model.snapshot.receiverProtocols.first(where: { $0.raw == sink })
                {
                    model.selectReceiverProtocol(id)
                }
                // 上次用的那一台一出现，控制器自己就去连了（`cast.start by=auto`）：那一遍就是要的。这里再点一次
                // 会把它停掉重来——真机上每一遍开头都多出一段 0.8 秒就被停掉的投屏，车机也多收一次邀请。
                let alreadyCasting = model.snapshot.session?.peer.sinkID.raw == sink
                let row = model.snapshot.receivers.rows.first(where: { $0.peer.sinkID.raw == sink })
                if alreadyCasting || row != nil {
                    if alreadyCasting {
                        notes?.note("debug.autocast", ["sink": sink, "state": "already_casting"])
                    } else if let row {
                        notes?.note("debug.autocast", ["sink": sink, "state": "starting"])
                        model.cast(to: row)
                    }
                    guard let stopAfter else { return }
                    try? await Task.sleep(nanoseconds: stopAfter * 1_000_000_000)
                    notes?.note(
                        "debug.autocast", ["sink": sink, "state": "stopping", "afterS": "\(stopAfter)"])
                    self?.model?.stopCasting()
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            notes?.note("debug.autocast", ["sink": sink, "state": "no_receiver"])
        }
    }
    #endif
}

#if DEBUG
/// 演示模式里摆样子用的「蓝牙听到的车机」：模拟器没有蓝牙，演示世界也没有连接器，首页那一组画出来什么样一眼
/// 看不到。`-CastLinkDemo -CastLinkDemoBluetooth <情形>` 让那一组停在指定的情形上，好在模拟器里截图看
/// （字放不放得下、特大字号、深色）。按钮点了什么都不做。只在调试构建里。
///
/// 情形：`heard`（听到了，带名字）、`unnamed`（听到了，广播里没带名字）、`reaching`、`pairing`、`asking`、
/// `handing`（办着的四步）、`failed`（没成）、`pairingFailed`（配对没完成）。办着、没成的先给一次「听到了」，
/// 界面记着名字——和真用时的先后一样。`tour`：上面八种轮着来，每种停 5 秒，转个不停（模拟器启动一次很贵，
/// 一次启动隔几秒截一张就把八种都看到了）。另有两种不出那一组、只在「正在搜索车机」下面多一句的：`notHeard`
/// （听了一阵没听到，还在听）、`notHeardOver`（这一轮听完了还没听到）——不在 `tour` 里。
private final class DemoBluetoothCar: BluetoothCarConnecting {
    static let tourDwell: UInt64 = 5_000_000_000

    private let shown: [BluetoothCarConnection]
    private let tours: Bool

    private init(_ shown: [BluetoothCarConnection], tours: Bool = false) {
        self.shown = shown
        self.tours = tours
    }

    static func asked() -> DemoBluetoothCar? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-CastLinkDemoBluetooth"), index + 1 < arguments.count
        else { return nil }
        let heard = BluetoothCarConnection.heard(name: "我的车")
        switch arguments[index + 1] {
        case "heard": return DemoBluetoothCar([heard])
        case "unnamed": return DemoBluetoothCar([.heard(name: nil)])
        case "reaching": return DemoBluetoothCar([heard, .working(.reaching)])
        case "pairing": return DemoBluetoothCar([heard, .working(.pairing)])
        case "asking": return DemoBluetoothCar([heard, .working(.asking)])
        case "handing": return DemoBluetoothCar([heard, .working(.handing)])
        case "failed": return DemoBluetoothCar([heard, .failed(.timedOut)])
        case "pairingFailed": return DemoBluetoothCar([heard, .failed(.pairingNotCompleted)])
        case "notHeard": return DemoBluetoothCar([.notHeard(stillListening: true)])
        case "notHeardOver": return DemoBluetoothCar([.notHeard(stillListening: false)])
        case "tour":
            return DemoBluetoothCar(
                [
                    heard, .working(.reaching), .working(.pairing), .working(.asking), .working(.handing),
                    .failed(.timedOut), .failed(.pairingNotCompleted), .none, .heard(name: nil),
                ], tours: true)
        default: return nil
        }
    }

    func connections() -> AsyncStream<BluetoothCarConnection> {
        let (shown, tours) = (self.shown, self.tours)
        guard tours else {
            // 给完就挂着不收：流一收，界面那一头的订阅也就完了，和真的连接器（一直开着）不一样。
            return AsyncStream { continuation in
                for state in shown { continuation.yield(state) }
            }
        }
        return AsyncStream { continuation in
            // 另起的任务（只在调试构建的演示模式里）：订的那一头不订了它就停（`onTermination` 取消它）；
            // 它只睡和送，不等别的；一个订阅一个任务，各转各的。「收起来」那一下不停留，紧接着是没带名字的那一种。
            let turning = Task {
                while !Task.isCancelled {
                    for state in shown {
                        continuation.yield(state)
                        if state == .none { continue }
                        try? await Task.sleep(nanoseconds: Self.tourDwell)
                        if Task.isCancelled { return }
                    }
                }
            }
            continuation.onTermination = { _ in turning.cancel() }
        }
    }

    func connect() async {}
    func cancel() async {}
}
#endif

/// 只听的那一头正在听的那一段：听到过像车机的没有、是不是被提前收掉的。扫描器在它自己的队列上报，App 在主线程上
/// 说「这一段被收掉了」，所以带一把锁。
private final class BluetoothPartEars: @unchecked Sendable {
    private let lock = NSLock()
    private var heardCar = false
    private var wasCutShort = false
    private var saidWhy = false

    func heard() { lock.withLock { heardCar = true } }
    func cutShort() { lock.withLock { wasCutShort = true } }
    /// 这一段没听上、为什么已经报过了（蓝牙关着 / 没许可）。
    func saidWhyItCouldNotListen() { lock.withLock { saidWhy = true } }
    var hasSaidWhyItCouldNotListen: Bool { lock.withLock { saidWhy } }
    var wasCutShortBeforeItEnded: Bool { lock.withLock { wasCutShort } }
    /// 整段听下来没有像车机的。被提前收掉的（开投了、在连车机了、退到后台了）不算。
    var heardNothingInAWholePart: Bool { lock.withLock { !heardCar && !wasCutShort } }
}
