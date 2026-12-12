#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 投屏标签里能推进去的页面。
public enum CastRoute: Hashable, Sendable {
    /// 这一次投屏的详情：投着的、刚失败的，或者最近那一次。
    case details
    /// 在首页点的那一台的详情（`CastHomeRow.id`）：不是正在投的、刚失败的那一台时，说的就是它，能开始就给「开始投屏」。
    case receiverDetails(String)
    /// 首页最前面那一组替上次用的那一台说话时，点名字那一行进的那一台车机的详情（`BluetoothCarCard.detailCarKey`，
    /// 它名下那几样设置的键）：它此刻不在清单里也打得开，不用先开始投屏。
    case carDetails(String)
}

/// 根视图的两个标签。
public enum CastTab: Hashable, Sendable {
    case cast
    case settings
}

/// 调试启动参数 `-CastLinkOperate …` 让整屏操作那一页一出画面就自己打开时，摆成哪一种样子。
public enum PreviewOperationStart: Sendable, Equatable {
    /// 「操作」、横屏（点开时本来的样子）。
    case landscape
    /// 「操作」、竖屏。
    case portrait
    /// 横屏、「观看」。
    case watching
}

/// 调试启动参数 `-CastLinkSettings …` 让 App 一起来就停在设置页时，要看的是哪里。
public enum SettingsStart: Sendable, Equatable {
    /// 页首。
    case top
    /// 「实验功能」那一页（设置页上那一行点进去的二级页）。
    case experiments
    /// 「实验功能」里几选一的那一项点进去的那一页（表里头一项几选一的；表里没有几选一时停在「实验功能」那一页）。
    case experimentChoice
    /// 设置页，把「诊断信息」那一组和它下面「实验功能」那一行提到最前面画（平常在页尾，模拟器里滚不到）。
    case diagnostics
    /// 设置页，把「MFi 证书」那一组和「关于」提到最前面画（同上）：看得到这种包里证书那两处出不出现、写的什么。
    case certificate
}

/// 设置那一栏里按值推进去的页：用户点进去和调试启动参数直接停在上面走同一条路（`CastViewModel.settingsPath`）。
public enum SettingsRoute: Hashable, Sendable {
    /// 「实验功能」（放在二级页面）。
    case experiments
    /// 「实验功能」里几选一的那一项，带着它的标识。
    case experimentChoice(String)
}

/// SwiftUI 那层唯一的状态来源：订阅 `CastController.snapshots`、按节拍刷新、转发用户操作。
///
/// 用 `ObservableObject` 而不是 `@Observable`：后者要 iOS 17，我们最低 iOS 16。
@MainActor
public final class CastViewModel: ObservableObject {
    @Published public private(set) var snapshot: CastSnapshot
    @Published public private(set) var history = ThroughputHistory()
    @Published public var castPath: [CastRoute] = []
    @Published public var tab: CastTab = .cast
    /// 「添加车机」的表单弹着（首页车机那几组下面那一行点开的）。
    @Published public var showsAddCar = false
    /// 「添加车机」的表单上回点了「开始投屏」时填的那一组：再点开时表单带着，没成之后不用从头再填。只留在内存里
    /// （这一次运行）：不落盘，不进快照、诊断和记录；那一回出了画面就清掉。
    public private(set) var addCarDraft = WiFiForm()
    /// 填 Wi‑Fi 名称和密码的表单弹着：首页和详情的「设置车机热点」以及详情里的热点行都弹它，不换标签。
    /// 表单收起时（存好或取消）清掉「存好就重试」，取消了就不重试。
    @Published public var showsWiFiEditor = false {
        didSet {
            if !showsWiFiEditor {
                retriesAfterWiFiSave = false
                castsAfterWiFiSave = nil
                castsCarAfterWiFiSave = nil
                wifiEditorReceiver = nil
                wifiEditorName = nil
            }
        }
    }
    /// 从失败那里点进来改 Wi‑Fi：存好就接着重试那一台。
    private var retriesAfterWiFiSave = false
    /// 从「开始投屏」那里点进来填 Wi‑Fi：存好就开始投这一台（他点的本来就是开始）。
    private var castsAfterWiFiSave: ReceiverRow?
    /// 从首页那张车机表里一台没成的车机下面点进来填热点：存好就照那张表的入口开始投这一台（`cast(toCar:)`）。
    private var castsCarAfterWiFiSave: String?
    /// 第一次打开的引导；看过了、或者组合根不要引导时为 nil。不为 nil 时不找车机（见 `Onboarding`）。
    @Published public private(set) var onboarding: Onboarding?

    public let presentation: CastPresentation
    /// 浏览器接收端监听的端口（组合根创建它时定）；没配浏览器接收端时为 nil。
    public let browserReceiverPort: UInt16?
    /// 手动连接里可选的协议（组合根给的网络类接收端）。为空时不提供手动连接。
    public let manualProtocols: [SinkID]
    /// 现场诊断记录；没有时（预览）不记，也没有导出。
    public let diagnostics: DiagnosticsSetup?
    /// 每台车机热点与浏览器投屏 Wi‑Fi 存在哪；组合根没给时详情页不显示相关入口。
    public let carWiFi: (any CarWiFiStore)?
    /// 导入、更换、移除配件证书的口子。组合根没给时为 nil：
    /// 界面上没有导入的按钮。快照里没有证书那一项（组合根没接这件事）时，界面上本来就一处都不出现。
    public let certificateImporter: (any AccessoryIdentityImporting)?
    /// 首页「蓝牙听到车机」那一组的口子：现在是哪一种情形、点了开始 / 停止叫谁。组合根没接
    /// 这件事（演示、预览、别的平台）时为 nil，那一组不出现。
    public let bluetoothCar: (any BluetoothCarConnecting)?
    /// 蓝牙那一头现在的情形；没接时一直是 nil。
    @Published public private(set) var bluetoothCarConnection: BluetoothCarConnection?
    /// 手机的蓝牙用不用得了（关着、没允许这个 App 用时首页要说出来）；还不知道为 nil。
    @Published public private(set) var bluetoothAvailability: BluetoothAvailability?
    /// 最近一次听到时车机广播里的名字：点了之后那一组的名字不换（办着、没成的情形里不带名字）。
    public private(set) var bluetoothCarName: String?
    /// 系统的文件选择弹着：设置里那一组、首页那一组的「导入配件证书」都弹它（`CertificateFilePicker`）。
    @Published public var showsCertificatePicker = false
    /// 导入配件证书走到哪了：什么时候叫导入的那一头丢掉选了一半的、哪个结果作数，都照它（`CertificateImportFlow`）。
    @Published private var certificateFlow = CertificateImportFlow()
    /// 从失败那里点「更换证书」时那一台是谁（清单里那一行的，或者上一次没成的那一台）。证书存好的那一下它不在
    /// 手里这份清单里时，拿它交给控制器等着（`castWhenListed`）。只管这一回：还要不要接着投照 `certificateFlow`
    /// 记着的那一行算，那边忘了，这里记着的也不作数。
    private var peerToCastAfterCertificate: DiscoveredPeer?
    /// 用户最近一次选证书文件之后的情形：一个个选时还差哪样、哪里不对。没在选、导入成了、丢掉了为 nil。
    public var certificateImport: AccessoryIdentityImportOutcome? { certificateFlow.outcome }
    /// 选好的证书文件交出去了、导入的那一头还没答：界面说一句「正在读取所选文件」，这段工夫按钮点不了。
    public var certificateReading: Bool { certificateFlow.isReading }
    /// 调试启动参数 `-CastLinkPreview off|on`：只在这一个进程里盖过「首页显示投屏画面」，不写存档；nil 照设置。
    public let previewOverride: Bool?
    /// 调试启动参数给了 Wi‑Fi（只在调试构建里认）：这一遍投屏用它、不看各台存着的，所以哪一台都不拦「开始投屏」、
    /// 也不等读出来（和控制器「调试参数给了的算有」对齐；带调试参数的联调不被表单拦住）。
    public let hasWiFiOverride: Bool
    /// 组合根给控制器接了新的连接流程（`CastEnvironment.hotspotFlow`）：见 `savedWiFi`。
    public let asksCarForHotspot: Bool
    /// 每台接收端存着的 Wi‑Fi 名称和「有没有密码」，按 `ReceiverInterfaceSize.key` 查（`reloadCarWiFi()` 读）。
    /// Wi‑Fi 是每台各记各的。
    @Published public private(set) var carWiFiSummaries: [String: CarWiFiSummary] = [:]
    /// Wi‑Fi 表单是为哪一台接收端打开的（`showWiFiEditor(for:)` 定，表单收起时清掉）。
    @Published private var wifiEditorReceiver: String?
    /// 表单为它打开的那一台的名字，写在表单标题上（每台各记各的，填的是哪一台要看得出）；不知道时为 nil。
    @Published public private(set) var wifiEditorName: String?
    /// 每台接收端记着的 Wi‑Fi，给首页、详情逐行看（`castHome` / `castDetail` 的 `savedWiFi`）：没有存取口、还没读到时为 nil，
    /// 不拦「开始投屏」。
    ///
    /// 新的连接流程（`asksCarForHotspot`）开着时，车机协议下为 nil（名下存没存着热点由控制器
    /// 看着办：存着照旧带、没存着试投或者经蓝牙向车机要，首页不再先拦着叫人填）；浏览器模式下
    /// 不走车机蓝牙热点流程，照旧返回已存摘要以供显示「正在连接“<网络名>”」/「未能连接“<网络名>”」及未设提示。
    public var savedWiFi: [String: CarWiFiSummary]? {
        guard carWiFi != nil, carWiFiRead, !hasWiFiOverride else { return nil }
        if asksCarForHotspot, snapshot.selectedReceiverProtocol != SinkID("browser.receiver") {
            return nil
        }
        return carWiFiSummaries
    }

    /// 每台车机名下存没存着热点，照实说，给首页那个「填写热点名称和密码」看（`carsAtHome` 的 `savedWiFi`：名下
    /// 存着的不给那个按钮）。和 `savedWiFi` 不一样：新的连接流程开着时那一份在车机协议下是 nil（为的是不拦
    /// 「开始投屏」），拿它去问永远是「不知道」；这一份不管连接流程。没有存取口、还没读到、调试参数给了 Wi‑Fi
    /// 时为 nil。
    public var hotspotsOnRecord: [String: CarWiFiSummary]? {
        guard carWiFi != nil, carWiFiRead, !hasWiFiOverride else { return nil }
        return carWiFiSummaries
    }

    /// 当前打开的 Wi‑Fi 表单是否为浏览器模式（`carWiFiReceiver` 属于 `browser.receiver`）。
    public var wifiEditorIsBrowser: Bool {
        carWiFiReceiver?.hasPrefix("browser.receiver|") == true
    }
    /// Wi‑Fi 那一组现在管的是哪一台接收端的（它的键）：表单开着时是表单为它打开的那一台；不然是正在投的、
    /// 上一次投的（成了没成都算）、上次用的、列表里头一台，依次往下找。一台都找不到为 nil。
    public var carWiFiReceiver: String? {
        if let wifiEditorReceiver { return wifiEditorReceiver }
        if let peer = snapshot.session?.peer ?? snapshot.lastEnding?.peer {
            return ReceiverInterfaceSize.key(for: peer)
        }
        if let last = snapshot.lastReceiver {
            return ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity)
        }
        return snapshot.receivers.rows.first.map { ReceiverInterfaceSize.key(for: $0.peer) }
    }
    /// `carWiFiReceiver` 那一台存着的 Wi‑Fi 名称和「有没有密码」；它没存过（或者没有这样一台）为 nil。
    public var carWiFiSummary: CarWiFiSummary? { carWiFiReceiver.flatMap { carWiFiSummaries[$0] } }
    /// `carWiFiReceiver` 那一台存没存着 Wi‑Fi，读到过一次才知道；没有存取口、还没读到、或者没有这样一台时
    /// 为 nil（首页不拦「开始投屏」）。
    public var wifiSaved: Bool? {
        carWiFi == nil || !carWiFiRead || carWiFiReceiver == nil ? nil : carWiFiSummary != nil
    }
    @Published private var carWiFiRead = false
    /// 车载界面在「等手机准备好」这一步等了 15 秒还没画面：首页和详情换成关开一次 Wi‑Fi 的提示（我们的源 4 秒
    /// 没回连会自己踢一次 Wi‑Fi，提示要让开那几秒
    /// 给这句，不打断正在等的这一遍）。这一步一过就收起。
    @Published public private(set) var waitedForInCar = false
    private var inCarWait: Task<Void, Never>?
    /// 首页各台车机在屏幕上的先后（`CastPresentation.homeOrder`）：投起来、新车机冒出来时，正在操作的那一组不被挤走。
    /// 和快照同时更新，快照一变首页就重画，所以不用另外发布。
    public private(set) var homeOrder: [String] = []
    /// 首页那张车机表在屏幕上的先后（`CastPresentation.carTableOrder`）：搜到的在上，行只在「搜到 ↔ 没搜到」变的
    /// 时候挪。和快照、蓝牙那一头的情形同时更新（赶在它们发布之前），不用另外发布。
    public private(set) var carTableOrder = CarTableOrder()
    /// 车机浏览器的地址正显示在屏幕上：这时每 3 秒重读一次本机地址，用户开关热点后能跟上。
    /// 投屏页自己报；首页在投给车机浏览器时总把地址列在卡下面，按会话算（见 `tick`）。
    var showsBrowserAddresses = false
    /// 在预览上操作车载界面的那一页：开没开、观看还是操作、横竖、是不是刚被车机挡了。
    /// 怎么变都在展示层（`PreviewOperation`），这里只是拿着它、把该放开手指的那几下告诉控制器。
    @Published public private(set) var previewOperation = PreviewOperation()
    /// 首页卡片里的预览此刻的样子，卡片自己报上来（`cardPreviewChanged`）：那一块在不在、显示层里有没有画面。
    /// 整屏那一页显示的就是卡片里的那一个显示层，卡片的预览一停它跟着收起。
    @Published private var cardPreview: CastPreview?
    @Published private var cardPreviewHasPicture = false
    /// 卡片的预览此刻在不在播（卡片自己报的）。
    private var cardPreviewPlaying = false
    /// 这一刻报上来的是哪一块预览。首页竖放时预览在卡里、横放时在右边单独一栏，手机一转就换一块、是重新建的：
    /// 旧的那一块说「没了」可能排在新的那一块说「出现了」之后，认得出是谁说的，旧的那一句就清不掉新的那一块。
    private var cardPreviewBlock: UUID?
    /// 调试启动参数 `-CastLinkOperate …` 要的那一下（组合根只在调试构建里给）：一出画面、卡片的预览一播起来，就替用户
    /// 点开整屏操作那一页、摆成这个样子，然后停在那里——模拟器里点不了按钮，这一页画出来什么样只有靠它截图看。
    /// 开过一次就清掉；平常是 nil。
    private var previewOperationStart: PreviewOperationStart?
    /// 调试启动参数 `-CastLinkSettings …` 给的（组合根只在调试构建里给）：一起来就停在设置页；要看的是靠下的一组时
    /// 设置页把那一组提到最前面画，要看的是二级页时直接停在那一页（`settingsPath`）——模拟器里点不了标签、
    /// 滚不了屏，设置页画出来什么样只有靠它截图看。平常是 nil。
    public let settingsStart: SettingsStart?
    /// 设置那一栏推进去了哪几页（只记按值推的那几页，见 `SettingsRoute`）。
    @Published public var settingsPath: [SettingsRoute] = []
    /// 在整屏那一页上按下、被车机那一头挡掉了几回：每挡一回，「车机屏幕正在操作」那一句从头数两秒
    /// （视图拿它当 `.task(id:)`）。
    @Published public private(set) var previewRefusals = 0
    /// 卡片和整屏那一页轮流装的同一个显示层（`PreviewDisplayLink`）。
    public let previewDisplay = PreviewDisplayLink()

    public var copy: CastCopy { presentation.copy }

    /// 「看过引导」记在这里的 `onboardedKey` 下。
    public static let onboardedKey = "castlink.onboarded"

    private let controller: CastController
    /// 用户操作按点的先后送到控制器：每一下各起一个任务的话，先点的不一定先到。
    private let actions = OrderedActions()
    /// 证书的导入、丢弃、移除自己排一条队，它们之间照样有先后，可不和投屏的开停排在一起：读文件可能要现去
    /// 云盘下载、多久没准，「停止投屏」不许排在这种要等的动作后面。
    /// 存好、移除成了之后要告诉控制器的那一句不等东西，排回 `actions`。
    private let certificateActions = OrderedActions()
    /// 蓝牙那一组的开始、停止自己排一条队：它们之间有先后；都是叫一下就回来的，不等车机。
    private let bluetoothActions = OrderedActions()
    private let defaults: UserDefaults?
    private var tasks: [Task<Void, Never>] = []
    private var ticker: Task<Void, Never>?
    /// `start()` 过、还没 `stop()`：读数的刷新该不该有，看这个和有没有在投。
    private var refreshing = false
    private var ticks = 0
    /// 上一次点「开始投屏」/「重试」的时刻（`systemUptime`）：紧跟着点到的「停止投屏」不当真（`CastPresentation.ignoresStop`）。
    private var startTappedAt: TimeInterval?
    /// 图表历史属于哪次投屏；换了接收端、或总帧数变少（新的一次）就重记。
    private var historyOwner: (receiver: DiscoveredPeer, totalFrames: Int)?

    /// - Parameters:
    ///   - initial: 控制器此刻的快照（`await controller.snapshot`）。
    ///   - defaults: 记「看过引导」的地方；里面没记过就先走第一次打开的引导。传 nil（预览、演示）不走引导。
    ///   - diagnostics: 现场诊断记录（见 `diagnostics`）。
    ///   - carWiFi: 每台接收端的热点与投屏 Wi‑Fi 存在哪（见 `carWiFi`）。
    ///   - certificateImporter: 见 `certificateImporter`。
    ///   - bluetoothCar: 见 `bluetoothCar`。
    ///   - previewOverride: 见 `previewOverride`。
    ///   - previewOperationStart: 调试启动参数 `-CastLinkOperate …` 给的：一出画面就自己点开整屏操作那一页、摆成这个
    ///     样子（见 `PreviewOperationStart`）。平常不给。
    ///   - settingsStart: 见 `settingsStart`。
    ///   - hasWiFiOverride: 见 `hasWiFiOverride`。
    public init(
        controller: CastController, initial: CastSnapshot, copy: CastCopy = .preferred(),
        browserReceiverPort: UInt16? = nil, manualProtocols: [SinkID] = [], defaults: UserDefaults? = nil,
        diagnostics: DiagnosticsSetup? = nil, carWiFi: (any CarWiFiStore)? = nil,
        certificateImporter: (any AccessoryIdentityImporting)? = nil,
        bluetoothCar: (any BluetoothCarConnecting)? = nil,
        previewOverride: Bool? = nil,
        previewOperationStart: PreviewOperationStart? = nil,
        settingsStart: SettingsStart? = nil,
        hasWiFiOverride: Bool = false,
        asksCarForHotspot: Bool = false
    ) {
        self.controller = controller
        snapshot = initial
        homeOrder = CastPresentation.homeOrder([], for: initial)
        carTableOrder = CastPresentation.carTableOrder(
            CarTableOrder(), for: initial, connection: nil, bluetooth: nil)
        presentation = CastPresentation(copy: copy)
        self.browserReceiverPort = browserReceiverPort
        self.manualProtocols = manualProtocols
        self.diagnostics = diagnostics
        self.carWiFi = carWiFi
        self.certificateImporter = certificateImporter
        self.bluetoothCar = bluetoothCar
        self.previewOverride = previewOverride
        self.previewOperationStart = previewOperationStart
        self.settingsStart = settingsStart
        self.hasWiFiOverride = hasWiFiOverride
        self.asksCarForHotspot = asksCarForHotspot
        if let diagnostics {
            diagnostics.recorder.launched(diagnostics.info)
            diagnostics.recorder.record(initial)
        }
        self.defaults = defaults
        if let defaults, !defaults.bool(forKey: Self.onboardedKey) { onboarding = Onboarding() }
        if let settingsStart {
            tab = .settings
            settingsPath = Self.settingsPath(for: settingsStart)
        }
    }

    /// 调试启动参数要看的那一处，是设置那一栏推进去的哪几页。
    static func settingsPath(for start: SettingsStart, in table: [Experiment] = Experiments.all)
        -> [SettingsRoute]
    {
        switch start {
        case .top, .diagnostics, .certificate:
            return []
        case .experiments:
            return [.experiments]
        case .experimentChoice:
            let choice = table.first { experiment in
                if case .choice = experiment.kind { return true }
                return false
            }
            return [.experiments] + (choice.map { [.experimentChoice($0.id)] } ?? [])
        }
    }

    // MARK: 生命周期

    /// 订阅快照（投着时每秒刷新读数）；看过引导的话开始找接收端（没看过的等引导走完）。重复调用无害。
    public func start() {
        guard tasks.isEmpty else { return }
        // 首页要知道存没存着 Wi‑Fi：没存时开始换成「设置车机热点」
        tasks.append(Task { [weak self] in await self?.reloadCarWiFi() })
        let stream = controller.snapshots
        let controller = self.controller
        tasks.append(
            Task { [weak self] in
                for await snapshot in stream {
                    // 控制器自己往车机热点那个库里存了东西（蓝牙里车机给的那一组，`CastSnapshot.carWiFiSaves`）：
                    // 手里那一份先重读，再换上这一份快照——不然用户一直在前台、出画面之前没成的那一次，首页照
                    // 旧的那一份说「尚未设置」、叫人去填刚刚才拿到的热点。
                    if let self, snapshot.carWiFiSaves != self.snapshot.carWiFiSaves {
                        await self.reloadCarWiFi()
                    }
                    self?.receive(snapshot)
                }
            })
        if let bluetoothCar {
            let connections = bluetoothCar.connections()
            // 和上面订快照的那一个一样：句柄进 `tasks`，`stop()` 时取消；按流给的先后一个一个收。
            tasks.append(
                Task { [weak self] in
                    for await connection in connections {
                        self?.receive(connection)
                    }
                })
            let availabilities = bluetoothCar.availabilities()
            // 同上：句柄进 `tasks`，`stop()` 时取消。
            tasks.append(
                Task { [weak self] in
                    for await availability in availabilities {
                        self?.receiveAvailability(availability)
                    }
                })
        }
        refreshing = true
        updateTicking(restart: true)
        if onboarding == nil { actions.send { await controller.startDiscovery() } }
    }

    /// 停掉订阅与刷新（App 退出前或预览结束时）。之后不能再 `start()`：快照流只支持一个订阅者，
    /// 取消订阅它就结束了。
    public func stop() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        castAfterWiFiRead.cancel()
        refreshing = false
        updateTicking()
        inForeground = false
        updateScreenWake()
    }

    /// 回到前台：重新找接收端（可以从「没有本地网络权限」里恢复），并重读本机地址。引导没走完时什么都不做。
    public func sceneBecameActive() {
        diagnostics?.recorder.lifecycle(foreground: true)
        inForeground = true
        updateScreenWake()
        updateTicking(restart: true)
        if ticker != nil { Task { [weak self] in await self?.tick() } }
        // 钥匙串读不出来时（重启后还没解锁过就被拉起）读到的是「一台都没存」，首页会叫用户重填：回到前台再读一次
        Task { [weak self] in await self?.reloadCarWiFi() }
        guard onboarding == nil else { return }
        let controller = self.controller
        actions.send { await controller.applicationWillEnterForeground() }
    }

    /// 根视图出现时场景已经在前台（或后台）：`.onChange(of: scenePhase)` 不报初始值，不补的话这一次启动一条前后台记录都没有，
    /// 下一次启动的 `app.previous_exit … state=` 也就说不出来。只补这一笔，不动控制器（`start()` 已经在找）。
    /// 手机此刻的深浅色：接收端没报过昼夜时，车载界面跟着它。值没变控制器不重发，界面出现、
    /// 变了、回到前台时都可以调。
    public func noteAppearance(dark: Bool) {
        let controller = self.controller
        actions.send { await controller.phoneAppearanceChanged(isDark: dark) }
    }

    /// 启动时场景不活动（系统弹窗盖着、熄屏时点开）：记一笔；之后到了前台 `sceneBecameActive` 照常记。
    public func noteInactiveLaunch() {
        diagnostics?.recorder.launchedInactive()
    }

    public func noteLaunchScene(foreground: Bool) {
        guard !launchSceneNoted else { return }
        launchSceneNoted = true
        diagnostics?.recorder.lifecycle(foreground: foreground)
        inForeground = foreground
        updateScreenWake()
        updateTicking(restart: true)
    }

    /// 退到后台：记一笔（广播期间 App 多半在后台，诊断记录里要看得出那一段 App 不在）；
    /// 控制器在没有于 App 里投着时停止找车机。
    public func sceneEnteredBackground() {
        diagnostics?.recorder.lifecycle(foreground: false)
        inForeground = false
        updateScreenWake()
        updateTicking(restart: true)
        diagnostics?.stores.forEach { $0.flush() }
        // 选了一半的证书文件不留到后台去（场景只是不活动时不丢：文件选择盖着时就是不活动）
        discardCertificateDraft()
        let controller = self.controller
        actions.send { await controller.applicationDidEnterBackground() }
    }

    private var inForeground = true
    private var launchSceneNoted = false
    private var keepsScreenAwake = false

    /// 前台投屏时关掉自动锁定，停止或退到后台时复原。
    private func updateScreenWake() {
        let wanted = CastPresentation.keepsScreenAwake(snapshot, inForeground: inForeground)
        guard wanted != keepsScreenAwake else { return }
        keepsScreenAwake = wanted
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = wanted
        #endif
    }

    private func receive(_ snapshot: CastSnapshot) {
        diagnostics?.recorder.record(snapshot)
        if snapshot.session == nil {
            history.removeAll()
            historyOwner = nil
        }
        homeOrder = CastPresentation.homeOrder(homeOrder, for: snapshot)
        carTableOrder = CastPresentation.carTableOrder(
            carTableOrder, for: snapshot, connection: bluetoothCarConnection, bluetooth: bluetoothAvailability
        )
        self.snapshot = snapshot
        // 「添加车机」填的那一组：这一回出了画面就用不着回填了，密码不在内存里多留。
        if !addCarDraft.networkName.isEmpty, case .streaming? = snapshot.session?.phase {
            addCarDraft = WiFiForm()
        }
        // 这一次投屏收场了：整屏操作那一页跟着收起。不收的话它记着「开着」，下一次开投自己又冒出来
        if snapshot.session == nil { closePreviewOperation() }
        startPreviewOperationIfAsked()
        updateScreenWake()
        updateTicking()
        followInCarWait(snapshot)
    }

    private func receive(_ connection: BluetoothCarConnection) {
        if case .heard(let name) = connection, let name, !name.isEmpty { bluetoothCarName = name }
        switch connection {
        case .none, .notHeard: bluetoothCarName = nil
        case .heard, .working, .failed: break
        }
        carTableOrder = CastPresentation.carTableOrder(
            carTableOrder, for: snapshot, connection: connection, bluetooth: bluetoothAvailability)
        bluetoothCarConnection = connection
    }

    /// 手机的蓝牙能不能用变了（还没问过许可时为 nil）。
    private func receiveAvailability(_ availability: BluetoothAvailability?) {
        carTableOrder = CastPresentation.carTableOrder(
            carTableOrder, for: snapshot, connection: bluetoothCarConnection, bluetooth: availability)
        bluetoothAvailability = availability
    }

    private func followInCarWait(_ snapshot: CastSnapshot) {
        guard CastPresentation.isWaitingForInCar(snapshot) else {
            inCarWait?.cancel()
            inCarWait = nil
            waitedForInCar = false
            return
        }
        guard inCarWait == nil else { return }
        inCarWait = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled, let self, CastPresentation.isWaitingForInCar(self.snapshot) else {
                return
            }
            self.waitedForInCar = true
        }
    }

    /// 读数的刷新，间隔按前后台定（`CastPresentation.refreshInterval`）；前后台一换就按新的间隔重起，回到前台另当场补一次。
    /// 没在投时不起：要刷的读数、车机浏览器的地址都只在投着时有，不投还每秒醒一下是白醒。
    private func updateTicking(restart: Bool = false) {
        guard refreshing, snapshot.session != nil else {
            ticker?.cancel()
            ticker = nil
            return
        }
        guard restart || ticker == nil else { return }
        ticker?.cancel()
        let nanoseconds = UInt64(CastPresentation.refreshInterval(inForeground: inForeground) * 1_000_000_000)
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled, let self else { return }
                await self.tick()
            }
        }
    }

    private func tick() async {
        ticks += 1
        let castsToBrowser = snapshot.session.map { ReceiverStyle.of($0.peer.sinkID).group == .web } ?? false
        if showsBrowserAddresses || (castsToBrowser && inForeground), ticks % 3 == 0 {
            await controller.refreshLocalAddresses()
        }
        guard snapshot.session != nil else { return }
        // 在后台只读数、交诊断汇总，不推快照：界面不在屏上，推了只是白做一遍比对；回到前台当场补一次
        guard inForeground else {
            if case .streaming? = snapshot.session?.phase, let reading = await controller.throughputReading()
            {
                diagnostics?.recorder.recordThroughput(reading)
            }
            return
        }
        await controller.refreshThroughput()
        // 读数直接问控制器：快照流只留最新一份，读数没变时也不会推新的。这里只拿它记历史。
        let session = await controller.snapshot.session
        record(session)
        if let session, historyOwner != nil { diagnostics?.recorder.recordThroughput(session.throughput) }
    }

    private func record(_ session: SessionSnapshot?) {
        guard let session else {
            history.removeAll()
            historyOwner = nil
            return
        }
        let total = session.throughput.totalFrames
        if let owner = historyOwner,
            !CastPresentation.isSameReceiver(owner.receiver, session.peer) || total < owner.totalFrames
        {
            history.removeAll()
            historyOwner = nil
        }
        if historyOwner == nil {
            // 出过画面才开始记：连接阶段的 0 不画。
            guard case .streaming = session.phase else { return }
        }
        historyOwner = (session.peer, total)
        history.append(
            ThroughputHistory.Sample(
                framesPerSecond: session.throughput.framesPerSecond,
                bitsPerSecond: session.throughput.bitsPerSecond))
    }

    // MARK: 第一次打开

    /// 「继续」；在权限说明那一页上就是「开始找车机」：引导结束、记下来、第一次找车机（iOS 的权限弹窗这时出现）。
    public func advanceOnboarding() {
        guard var onboarding else { return }
        guard onboarding.advance() else {
            self.onboarding = onboarding
            return
        }
        self.onboarding = nil
        defaults?.set(true, forKey: Self.onboardedKey)
        restartDiscovery()
    }

    public func skipOnboarding() {
        onboarding?.skip()
    }

    /// 订阅手机上的投屏实时画面流：订上即视为「看得见」，任务取消即停喂。
    public nonisolated func previewEvents() -> AsyncStream<PreviewEvent> {
        controller.previewEvents()
    }

    /// 实时状态：订上 = 在看，控制器才每秒算一份。
    public nonisolated func liveStats() -> AsyncStream<LiveStats> {
        controller.liveStats()
    }

    /// 显示层背压丢帧、首次转入等关键帧时通知控制器（走 3 秒停住 / 30 秒节流规则）。
    public nonisolated func previewFellBehind() {
        controller.previewFellBehind()
    }

    /// 预览收起前记下原因（退后台 / 场景不活动 / 离开屏幕 / 开关关了）。
    public nonisolated func previewWillHide(_ why: PreviewHideReason) {
        controller.previewWillHide(why)
    }

    // MARK: 在预览上操作车载界面

    /// 整屏操作那一页要画的东西；没开着为 nil。
    public var previewOperationScreen: PreviewOperationScreen? {
        presentation.previewOperation(
            previewOperation, preview: cardPreview, snapshot: snapshot, hasPicture: cardPreviewHasPicture)
    }

    /// 卡片预览右上角的「操作」此刻点不点得了：正在出画面时才行。
    public var canOperatePreview: Bool { CastPresentation.canOperatePreview(snapshot) }

    /// 点卡片预览右上角的「操作」：整屏打开，直接就是「操作」。卡片的预览没在播的话，由卡片先让它播起来
    /// （整屏那一页显示的是卡片的那一个显示层）。
    /// - Returns: 开了没有；不在出画面时不开。
    @discardableResult
    public func openPreviewOperation(on preview: CastPreview) -> Bool {
        guard canOperatePreview else { return false }
        // 卡片暂停时显示层留着旧的静态最后一帧；须等恢复播放后的新帧送达才放行触控。
        if !cardPreviewPlaying { cardPreviewHasPicture = false }
        cardPreview = preview
        previewOperation.open()
        return true
    }

    /// 首页卡片里的预览报它此刻的样子：出现了、比例变了、播 / 停、显示层里有了画面或者清掉了；那一块没了报 nil。
    /// 预览停了（用户点了暂停的不会有——整屏盖着点不到；这里是退到后台、锁屏、连着恢复不过来）、那一块没了、
    /// 换成了另一台的，开着的整屏那一页跟着收起。
    ///
    /// - Parameter block: 报的是哪一块（每一块自己起的号）。给了的话，别的一块已经报过「在」之后，这一块迟到的
    ///   「没了」不算数；没给（用例里直接叫）照字面算。
    public func cardPreviewChanged(
        _ preview: CastPreview?, playing: Bool, hasPicture: Bool, from block: UUID? = nil
    ) {
        if preview == nil, let block, let current = cardPreviewBlock, current != block { return }
        cardPreviewBlock = preview == nil ? nil : block
        if preview == nil || !playing || preview?.rowID != cardPreview?.rowID { closePreviewOperation() }
        if cardPreview != preview { cardPreview = preview }
        let livePicture = playing && hasPicture && preview != nil
        if cardPreviewHasPicture != livePicture { cardPreviewHasPicture = livePicture }
        cardPreviewPlaying = playing && preview != nil
        startPreviewOperationIfAsked()
    }

    /// 调试启动参数要的那一下（`previewOperationStart`）：出着画面、卡片的预览在播时，替用户点开整屏那一页并摆成要的
    /// 样子。只做一次；条件还不齐就留着，快照变了、卡片再报时再看。平常（没给参数）什么都不做。
    private func startPreviewOperationIfAsked() {
        guard let start = previewOperationStart, let preview = cardPreview, cardPreviewPlaying,
            openPreviewOperation(on: preview)
        else { return }
        previewOperationStart = nil
        switch start {
        case .landscape: break
        case .portrait: togglePreviewOrientation()
        case .watching: selectPreviewMode(.watching)
        }
    }

    /// 「观看 / 操作」两段。从「操作」切走的那一下把还按着的手指放开。
    public func selectPreviewMode(_ mode: PreviewOperation.Mode) {
        guard previewOperation.isOpen, previewOperation.mode != mode else { return }
        if previewOperation.select(mode) { controller.previewStoppedOperating() }
    }

    /// 切横竖。画面要转过去，手指底下的东西全变了：正在操作的话把还按着的手指放开。
    public func togglePreviewOrientation() {
        guard previewOperation.isOpen else { return }
        if previewOperation.toggleOrientation() { controller.previewStoppedOperating() }
    }

    /// 「完成」；预览停了、这一次投屏收场了也走这里。还按着的手指放开。没开着什么都不做。
    public func closePreviewOperation() {
        guard previewOperation.isOpen else { return }
        if previewOperation.close() { controller.previewStoppedOperating() }
    }

    /// 整屏那一页画面上的一下触摸（位置已经换成画面里的比例）：当场送给控制器，叫的先后就是送进去的先后。
    /// 按下只在这一页正收触摸时送（开着、选的是「操作」、显示层里有画面）；移动、抬起照送——它所在的那一次
    /// 触摸不在送的话，控制器自己不理。按下被车机那一头挡掉时屏上说一句（`PreviewOperation.isBlockedByCar`）。
    public func previewTouch(_ touch: TouchEvent) {
        guard touch.phase == .began else {
            _ = controller.previewTouch(touch)
            return
        }
        guard previewOperation.acceptsTouches(hasPicture: cardPreviewHasPicture) else { return }
        switch controller.previewTouch(touch) {
        case .receiverIsOperating:
            previewOperation.pressRefused()
            previewRefusals &+= 1
        case .delivered:
            // 每一下都写的话整页跟着重画：只在那一句还挂着时撤
            if previewOperation.isBlockedByCar { previewOperation.pressAccepted() }
        case .ignored, .notCasting:
            break
        }
    }

    /// 收触摸的那一层没了（切到「观看」、切了横竖、显示层里的画面清掉了、这一页收起了）：还按着的手指放开。
    /// 没有手指按着时叫了什么都不做。
    public func previewTouchesReleased() {
        controller.previewStoppedOperating()
    }

    /// 「车机屏幕正在操作」那一句到点了。
    public func previewBlockedNoticeExpired() {
        if previewOperation.isBlockedByCar { previewOperation.blockedNoticeExpired() }
    }

    // MARK: 操作

    /// 投到列表里的这一台。不跳页：进度就在首页那一行。
    /// 点「开始投屏」：要先填 Wi‑Fi 就先弹表单（存好再投）；冷启动时各台的 Wi‑Fi 还没读出来就点了，先读完再判断。
    public func cast(to row: ReceiverRow) {
        forgetCastAfterCertificate()
        let gatesWiFi = !asksCarForHotspot || row.peer.sinkID == SinkID("browser.receiver")
        let pending = carWiFi != nil && !carWiFiRead && !hasWiFiOverride && gatesWiFi
        switch CastPresentation.startStep(for: row.peer, savedWiFi: savedWiFi, wifiPending: pending, snapshot)
        {
        case .cast:
            startCasting(row)
        case .setWiFiFirst:
            showWiFiEditor(for: row.peer, thenCast: row)
        case .readWiFiFirst:
            guard castAfterWiFiRead.tapped(row) else { return }
            Task { [weak self] in
                await self?.reloadCarWiFi()
                guard let self, let row = self.castAfterWiFiRead.readFinished() else { return }
                self.cast(to: row)
            }
        }
    }

    private var castAfterWiFiRead = CastAfterWiFiRead<ReceiverRow>()

    private func startCasting(_ row: ReceiverRow) {
        history.removeAll()
        historyOwner = nil
        tab = .cast
        startTappedAt = ProcessInfo.processInfo.systemUptime
        let controller = self.controller
        actions.send { await controller.cast(to: row) }
    }

    /// 首页那张车机表里一台没在网络上发现的车机的「开始投屏」「重试」：走哪条路由控制器挑——它名下存着热点就
    /// 带着去连（蓝牙里听得到先向车机取一遍），没存着经蓝牙向车机要（`CastController.cast(toCar:)`）。
    public func cast(toCar id: String) {
        forgetCastAfterCertificate()
        history.removeAll()
        historyOwner = nil
        tab = .cast
        startTappedAt = ProcessInfo.processInfo.systemUptime
        castAfterWiFiRead.cancel()
        let controller = self.controller
        actions.send { await controller.cast(toCar: id) }
    }

    /// 首页摆不摆「添加车机」那一行：组合根接了带着热点去连的那条路才摆。
    public var addsCars: Bool { asksCarForHotspot }

    /// 「添加车机」表单里的「开始投屏」：带着填的那一组去连、在那张网上找到车机就投；热点在找到它的那一下由
    /// 控制器记到它名下（`CastController.castToANewCar`），这里什么都不存。找到之前首页那一行叫什么由展示层给
    /// （`CastPresentation.newCarRequest`：不是填的热点名称）。
    public func addCar(_ form: WiFiForm) {
        addCarDraft = form
        forgetCastAfterCertificate()
        history.removeAll()
        historyOwner = nil
        tab = .cast
        startTappedAt = ProcessInfo.processInfo.systemUptime
        castAfterWiFiRead.cancel()
        let controller = self.controller
        let request = presentation.newCarRequest(form)
        actions.send { _ = await controller.castToANewCar(named: request.name, joining: request.wifi) }
    }

    /// 投到手填的地址。不合法时返回错误、什么都不改；成功了进度同样在首页那一行。
    public func castManually(host: String, port: String, via sink: SinkID) async -> ManualReceiverError? {
        forgetCastAfterCertificate()
        castAfterWiFiRead.cancel()
        let controller = self.controller
        let error = await actions.run {
            await ManualConnection.submit(controller, host: host, port: port, via: sink)
        }
        if let error { return error }
        history.removeAll()
        historyOwner = nil
        tab = .cast
        startTappedAt = ProcessInfo.processInfo.systemUptime
        return nil
    }

    /// 「重试」：还在列表里的照列表里那一行投；手填的地址原样再连。
    /// 失败之后给那一台存过 Wi‑Fi 时的那一次结局：还是这一次结局时首页那一行给「重试」（`CastPresentation.castHome(wifiSavedAfter:)`）。
    @Published public private(set) var wifiSavedAfter: SessionEnding?

    /// 存好 Wi‑Fi 之后的重试：给得出目标就照旧；若失败的是归属上次车机的暂定蓝牙 peer，则直接带着刚存好的热点
    /// 起连（`joinCarHotspotAndCast`），不再对永不会出现在局域网发现里的 `bluetooth` 调 `castWhenListed`；
    /// 其余不在列表里的局域网车机照旧等它重新出现再开投。手填地址的照旧重试。
    private func retryOrWaitForReceiver() {
        guard
            CastPresentation.retryTarget(failedPeer: snapshot.failedPeer, receivers: snapshot.receivers)
                == nil,
            let failed = snapshot.failedPeer
        else { return retry() }
        if failed.origin == .bluetooth {
            if let last = snapshot.lastReceiver,
                CarDataRegistry.peer(
                    failed,
                    belongsTo: ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity),
                    lastReceiver: last)
            {
                joinCarHotspotAndCast()
            }
            return
        }
        castAfterWiFiRead.cancel()
        let controller = self.controller
        actions.send { await controller.castWhenListed(failed) }
    }

    /// 首页、详情那一行的「取消」：不等那一台重新出现了。
    public func stopWaitingForReceiver() {
        forgetCastAfterCertificate()
        castAfterWiFiRead.cancel()
        let controller = self.controller
        actions.send { await controller.stopWaitingForReceiver() }
    }

    public func retry() {
        forgetCastAfterCertificate()
        switch CastPresentation.retryTarget(failedPeer: snapshot.failedPeer, receivers: snapshot.receivers) {
        case .receiver(let row)?:
            cast(to: row)
        case .address(let host, let port, let via)?:
            castAfterWiFiRead.cancel()
            history.removeAll()
            historyOwner = nil
            startTappedAt = ProcessInfo.processInfo.systemUptime
            let controller = self.controller
            actions.send { _ = await ManualConnection.submit(controller, host: host, port: port, via: via) }
        case nil:
            break
        }
    }

    /// 某一台接收端的「屏幕 DPI」；nil 是自动。下次开始投屏时生效。
    public func setScreenDPI(_ dotsPerInch: Int?, for peer: DiscoveredPeer) {
        let controller = self.controller
        let choice = dotsPerInch.map { InterfaceSizeChoice.dotsPerInch(Double($0)) }
        actions.send { await controller.setInterfaceSize(choice, for: peer) }
    }

    // MARK: 蓝牙听到的车机

    /// 首页「蓝牙听到车机」那一组的「开始投屏」/「重试」：连车机蓝牙、请它准备热点，拿到之后自己开投。
    public func connectBluetoothCar() {
        guard let bluetoothCar else { return }
        forgetCastAfterCertificate()
        history.removeAll()
        historyOwner = nil
        tab = .cast
        startTappedAt = ProcessInfo.processInfo.systemUptime
        // 先告诉控制器「用户点起头的一回在办」、再叫连接器：被后台收掉的那一回，回前台由控制器接着要。
        let controller = self.controller
        bluetoothActions.send {
            await controller.theUserAsksTheCarHeardOverBluetooth()
            await bluetoothCar.connect()
        }
    }

    /// 首页上次用的那一台没找到、手机不在它的网络上时的「开始投屏」，和那一组没成之后的「重试」：控制器
    /// 看着办——它名下存着热点就请系统去连、连上了找车机，没存着经蓝牙向车机要
    /// （`CastController.castToLastReceiverJoiningItsHotspot`）。
    public func joinCarHotspotAndCast() {
        forgetCastAfterCertificate()
        history.removeAll()
        historyOwner = nil
        tab = .cast
        startTappedAt = ProcessInfo.processInfo.systemUptime
        castAfterWiFiRead.cancel()
        let controller = self.controller
        actions.send { await controller.castToLastReceiverJoiningItsHotspot() }
    }

    /// 那一组的「停止投屏」。按钮是在「开始投屏」原地换的字：紧跟着点到的不当真，和平常的停止同一条规矩。
    ///
    /// 两头都说一声，不看手里这份情形走到哪一步了（它可能比连接器慢一步）：连接器那一头管「还没交出去」和
    /// 「正在交」的（正在交、投屏还是开始了的，它自己接着停掉）；控制器这一头管「已经交出去、那一组还没来得及
    /// 换成投屏自己那一组」的那一下。没在投的时候叫控制器停是空的一下。
    public func stopBluetoothCar() {
        guard let bluetoothCar else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard !CastPresentation.ignoresStop(startTappedAt: startTappedAt, now: now) else { return }
        forgetCastAfterCertificate()
        castAfterWiFiRead.cancel()
        bluetoothActions.send { await bluetoothCar.cancel() }
        let controller = self.controller
        actions.send { await controller.stopCasting() }
    }

    public func stopCasting() {
        let now = ProcessInfo.processInfo.systemUptime
        guard !CastPresentation.ignoresStop(startTappedAt: startTappedAt, now: now) else { return }
        forgetCastAfterCertificate()
        castAfterWiFiRead.cancel()
        let controller = self.controller
        actions.send { await controller.stopCasting() }
    }

    /// 系统把这个 App 用某条链接拎起来（`castlink://start` / `castlink://stop`，见 `CastShortcutLink`）：
    /// 认得的办掉、返回 true，别的一律不动、返回 false。
    ///
    /// 开始投的那条走的是首页点那一台车机同一条路（`cast(toCar:)`：记着热点就带着去连、没记着经蓝牙向车机要），
    /// 所以它和点一下的区别只在「省了找那一行」。已经在投、或者一台都没记过时什么都不做——链接是给自动化用的，
    /// 不替用户猜该投给谁。
    @discardableResult
    public func handleShortcutURL(_ url: URL) -> Bool {
        guard let command = CastShortcutLink.command(for: url) else { return false }
        perform(command)
        return true
    }

    /// 链接和「快捷指令」里那两个系统动作（App Intents，`StartCastingIntent` / `StopCastingIntent`）最后都落到这里：
    /// 一处写清楚「开始」「停止」各是什么，免得两条入口各办各的。
    public func perform(_ command: CastShortcutLink.Command) {
        switch command {
        case .start:
            guard snapshot.session == nil, let last = snapshot.lastReceiver else { return }
            cast(toCar: ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity))
        case .stop:
            stopCasting()
        }
    }

    /// 首页那张卡里的预览该不该理会这一下点按。竖放时点「开始投屏」那一下卡展开，按钮原来的位置换成了预览的占位
    /// （「停止投屏」在卡底的排法）：连点的第二下落在占位上，会把预览点播起来——多花电，手机还要重发一幅完整画面，
    /// 预览因此默认不播。和紧跟着点到的「停止投屏」同一条规矩（`CastPresentation.ignoresStop`）。
    public func ignoresPreviewTap() -> Bool {
        CastPresentation.ignoresStop(startTappedAt: startTappedAt, now: ProcessInfo.processInfo.systemUptime)
    }

    /// 设置里的「投屏协议」：只搜选定的那一种。投着的时候控制器不理会（设置里那一项也是灰的）。
    public func selectReceiverProtocol(_ id: SinkID) {
        castAfterWiFiRead.cancel()
        let controller = self.controller
        actions.send { await controller.selectReceiverProtocol(id) }
    }

    public func selectSource(_ source: SourceID) {
        snapshot.selectedSource = source
        let controller = self.controller
        actions.send { await controller.selectSource(source) }
    }

    public func update(_ settings: CastSettings) {
        snapshot.settings = settings
        let controller = self.controller
        actions.send { await controller.updateSettings(settings) }
    }

    /// 「投屏时传输声音」：对下一次投屏生效。
    public func setSendsAudio(_ sendsAudio: Bool) {
        var settings = snapshot.settings
        settings.sendsAudio = sendsAudio
        update(settings)
    }

    /// 设置里「实验功能」那一组：拨一个开关（`Experiments`）。什么时候算数看那一项自己写的。
    public func setExperiment(_ id: String, on: Bool) {
        var settings = snapshot.settings
        settings.experiments.set(id, on: on)
        update(settings)
    }

    /// 「实验功能」里几选一的那一种：选一档。
    public func chooseExperiment(_ id: String, _ option: String) {
        var settings = snapshot.settings
        settings.experiments.choose(id, option)
        update(settings)
    }

    /// 首页此刻按设置（或调试参数覆盖）是不是开着预览。
    public var showsPreview: Bool { previewOverride ?? snapshot.settings.showsPreview }

    /// 「首页显示投屏画面」：当场生效。
    public func setShowsPreview(_ showsPreview: Bool) {
        if !showsPreview, snapshot.session != nil, self.showsPreview {
            controller.previewWillHide(.switchedOff)
        }
        var settings = snapshot.settings
        settings.showsPreview = showsPreview
        update(settings)
    }

    /// 设置指定车机的自动连接开关（默认开）。
    public func setCarAutoConnect(_ enabled: Bool, for receiverKey: String) {
        if enabled {
            snapshot.carAutoConnect.removeValue(forKey: receiverKey)
        } else {
            snapshot.carAutoConnect[receiverKey] = false
        }
        let controller = self.controller
        actions.send { await controller.setCarAutoConnect(enabled, for: receiverKey) }
    }

    /// 整组删除指定车机名下的全部保存数据（含车机热点密码、屏幕 DPI、自动连接、核对身份摘要与上次连接记录），
    /// 并退回首页。正投着或正连着该车机时不给删、返回 false。
    @discardableResult
    public func deleteCar(receiverKey: String) async -> Bool {
        let deleted = await controller.deleteCar(receiverKey: receiverKey)
        guard deleted else { return false }
        // 证书存好之后要接着投的正是这一台（文件还在读）：不投了——它还在网络上的话清单里有它那一行，不忘掉
        // 的话存好的那一下投的就是刚删掉的这一台。
        let pending =
            peerToCastAfterCertificate
            ?? certificateFlow.castsAfterStoring.flatMap { id in
                snapshot.receivers.rows.first { $0.peer.id == id }?.peer
            }
        if let pending, ReceiverInterfaceSize.key(for: pending) == receiverKey {
            peerToCastAfterCertificate = nil
            forgetCastAfterCertificate()
        }
        snapshot = await controller.snapshot
        await reloadCarWiFi()
        castPath.removeAll()
        return true
    }

    /// 首页「扫描整个网段」：一台车机都没发现时，在手机所在的网段里逐个地址找一遍。找到哪了在快照的
    /// `receiverScan` 里，找到的照常进车机清单。
    public func scanForCars() {
        let controller = self.controller
        actions.send { await controller.scanForReceivers() }
    }

    /// 首页「停止扫描」：正找着的那一遍停下。
    public func stopScanningForCars() {
        let controller = self.controller
        actions.send { await controller.stopScanningForReceivers() }
    }

    public func restartDiscovery() {
        let controller = self.controller
        actions.send { await controller.startDiscovery() }
    }

    // MARK: 车机热点与投屏 Wi‑Fi

    /// - Parameters:
    ///   - peer: 为哪一台接收端填；不给就是 `carWiFiReceiver` 此刻指的那一台。表单开着的时候不跟着快照换人。
    ///   - thenRetry: 从失败那里点进来的：存好就接着重试，不用再点一次「重试」。
    ///   - thenCast: 从「开始投屏」点进来的：存好就开始投这一台。
    ///   - thenCastCar: 从首页那张车机表里一台没在网络上发现的车机下面点进来的（`CarTableGroup.carID`）：存好就
    ///     照那张表的入口投它（`cast(toCar:)`，带着刚存的热点去连）。
    public func showWiFiEditor(
        for peer: DiscoveredPeer? = nil, thenRetry: Bool = false, thenCast: ReceiverRow? = nil,
        thenCastCar: String? = nil
    ) {
        wifiEditorReceiver = peer.map { ReceiverInterfaceSize.key(for: $0) } ?? carWiFiReceiver
        wifiEditorName = peer.map { presentation.displayName(of: $0) }
        retriesAfterWiFiSave = thenRetry
        castsAfterWiFiSave = thenCast
        castsCarAfterWiFiSave = thenCastCar
        showsWiFiEditor = true
    }

    /// 表单存好之后会不会接着投（从「设置车机热点」「修改车机热点」点进来的）：是的话右上角写「保存并投屏」。
    public var wifiEditorCastsAfterSaving: Bool {
        retriesAfterWiFiSave || castsAfterWiFiSave != nil || castsCarAfterWiFiSave != nil
    }

    public func reloadCarWiFi() async {
        carWiFiSummaries = await carWiFi?.summaries() ?? [:]
        carWiFiRead = true
    }

    /// 表单打开时把这一台存着的密码读出来，放进密码栏（默认遮掩，点眼睛可查看与修改）。没有密码的网络是空串；这一台没存过、这一刻读不出来是 nil（表单照
    /// 老规矩：密码栏空着算「不动」）。只交给表单：不留在视图模型里，不进快照、诊断和导出。
    public func savedCarWiFiPassword() async -> String? {
        guard let receiver = carWiFiReceiver else { return nil }
        return await savedCarWiFiPassword(for: receiver)
    }

    /// 按键读出这一台存着的密码（浏览器详情页点眼睛时调用）。返回值只交给当前页面状态，不留在视图模型里，
    /// 不进快照、诊断和导出。
    public func savedCarWiFiPassword(for receiverKey: String) async -> String? {
        guard let carWiFi else { return nil }
        return (try? await carWiFi.credentials(for: receiverKey))?.password
    }

    /// 存不上时返回 false。
    public func saveCarWiFi(_ save: WiFiSection.Save) async -> Bool {
        guard let carWiFi, let receiver = carWiFiReceiver else { return false }
        do {
            try await carWiFi.save(networkName: save.networkName, password: save.password, for: receiver)
        } catch {
            return false
        }
        // 这一台要是因为 Wi‑Fi 不对被按着不自动连，存成了就放开（排在随后的「重试」前面）。
        let controller = self.controller
        let networkName = save.networkName
        actions.send { await controller.carWiFiSaved(for: receiver, networkName: networkName) }
        await reloadCarWiFi()
        if retriesAfterWiFiSave {
            retriesAfterWiFiSave = false
            wifiSavedAfter = snapshot.lastEnding
            retryOrWaitForReceiver()
        } else if let row = castsAfterWiFiSave {
            castsAfterWiFiSave = nil
            // 填表的那十几秒里车机露面、自动连上了（或者从别处开投了）：热点照存，可是不把正投着的停掉重来——和
            // 证书存好接着投的防重入规则一致。
            if snapshot.session == nil { cast(to: row) }
        } else if let car = castsCarAfterWiFiSave {
            castsCarAfterWiFiSave = nil
            if snapshot.session == nil { cast(toCar: car) }
        }
        return true
    }

    /// 清不掉时返回 false。
    public func clearCarWiFi() async -> Bool {
        guard let receiver = carWiFiReceiver else { return false }
        return await clearCarWiFi(for: receiver)
    }

    /// 按键清除这一台存着的 Wi‑Fi（浏览器详情页独立的清除按钮调用）；清不掉时返回 false。
    public func clearCarWiFi(for receiverKey: String) async -> Bool {
        guard let carWiFi else { return false }
        do {
            try await carWiFi.clear(for: receiverKey)
        } catch {
            return false
        }
        await reloadCarWiFi()
        return true
    }

    // MARK: 设置 › 配件证书

    /// 「导入配件证书」「更换配件证书」：弹系统的文件选择。可以反复点，一个个选。
    ///
    /// - Parameter row: 从失败的那一行、详情里点的（上一次是因为证书没投成的），给那一行的标识：存好了接着投它。
    ///   从设置、首页顶上那一组点的不给——不替用户投。
    public func chooseCertificateFiles(thenCasting row: String? = nil) {
        guard certificateImporter != nil else { return }
        certificateFlow.willChoose(thenCast: row)
        // 一个个选的时候每选一次都到这里。这一下认不出是谁的（清单正空着、那一次失败也不在了），先前记着的
        // 同一台留着。
        let listed = snapshot.receivers.rows.first { $0.peer.id == row }?.peer
        let failed = snapshot.failedPeer.flatMap { $0.id == row ? $0 : nil }
        let kept = peerToCastAfterCertificate.flatMap { $0.id == row ? $0 : nil }
        peerToCastAfterCertificate = row == nil ? nil : listed ?? failed ?? kept
        showsCertificatePicker = true
    }

    /// 文件选择收起来、交回结果。选了文件就交给导入的那一头；系统那一头出了错说一句通用的，先前选的照样在。
    public func certificateFilesPicked(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let files): importCertificate(files: files)
        case .failure: certificateFlow.pickerFailed()
        }
    }

    /// 把用户选的文件交给导入的那一头：界面只交地址，自己不读、不拷，也不显示文件名。两样凑齐、验过、存好了，
    /// 让控制器把证书的情形重读一遍——上次用的接收端就在列表里的话当场连它。
    ///
    /// 排在证书自己的那条队上（`certificateActions`）：读文件的那一段可能很久，这期间点「停止投屏」「开始投屏」
    /// 照常走，不等它。
    ///
    /// 从失败的那一行点进来换的：存好了接着投它。先告诉控制器「换过了、我这就接着投」
    /// （`thenCasting: true`：它清掉因为证书没投成的那一次，但不补看自动连——不然上次用的那一台正等着自动连时会先
    /// 连起半下、紧跟着被这里的开投停掉重来），再去投；两句排在投屏那条队上，有先后。那一台在手里这份清单里的
    /// 照点「开始投屏」的路投；不在的交给控制器等着（见 `CastAfterCertificate`）。
    public func importCertificate(files: [URL]) {
        guard let importer = certificateImporter, let epoch = certificateFlow.picked(fileCount: files.count)
        else { return }
        let controller = self.controller
        let actions = self.actions
        certificateActions.send { [weak self] in
            let outcome = await importer.add(files: files)
            let next = await self?.certificateAdded(outcome, epoch: epoch) ?? nil
            let castsNext = next != nil
            if outcome.stored {
                actions.send { await controller.accessoryIdentityChanged(thenCasting: castsNext) }
            }
            switch next {
            case .listed(let row)?: await self?.cast(to: row)
            case .whenListed(let peer)?: await self?.castWhenListed(peer)
            case nil: break
            }
        }
    }

    /// 证书存好之后接着投的那一台，怎么投。
    private enum CastAfterCertificate: Sendable {
        /// 它在手里这份清单里：照点「开始投屏」的路投这一行。
        case listed(ReceiverRow)
        /// 它此刻不在手里这份清单里：交给控制器——它那里有就当场投，没有就等它重新出现再投
        /// （`CastController.castWhenListed`）。重新开始找的那一下清单先清空、车机一两拍之后才报回来（回到前台
        /// 就会重新找，文件选择收起的那一下正是），存好的那一下落在这一拍里的，原先找不到那一行就不接着投了。
        case whenListed(DiscoveredPeer)
    }

    /// - Returns: 存好之后要接着投的那一台（从它的失败点进来换的）；别的为 nil。
    ///
    /// 读文件的那一段可能很久，这期间别的事照常走。存好的那一下已经有一次投屏了（自动连上的、从别处开的），
    /// 就不接着投——不把正在投的换掉；这期间用户自己点过开始 / 停止的，记着的那一台早已忘了
    /// （`forgetCastAfterCertificate`），`added` 交不出来。
    private func certificateAdded(_ outcome: AccessoryIdentityImportOutcome, epoch: Int)
        -> CastAfterCertificate?
    {
        guard let id = certificateFlow.added(outcome, epoch: epoch) else { return nil }
        let remembered = peerToCastAfterCertificate
        peerToCastAfterCertificate = nil
        guard snapshot.session == nil else { return nil }
        if let row = snapshot.receivers.rows.first(where: { $0.peer.id == id }) { return .listed(row) }
        return remembered.flatMap { $0.id == id ? .whenListed($0) : nil }
    }

    /// 证书存好了、要接着投的那一台此刻不在手里这份清单里：交给控制器等它（`CastAfterCertificate.whenListed`）。
    private func castWhenListed(_ peer: DiscoveredPeer) {
        history.removeAll()
        historyOwner = nil
        tab = .cast
        startTappedAt = ProcessInfo.processInfo.systemUptime
        castAfterWiFiRead.cancel()
        let controller = self.controller
        actions.send { await controller.castWhenListed(peer) }
    }

    /// 用户自己点了开始或停止投屏：从失败那里记着的「证书存好了接着投那一台」作废（`CertificateImportFlow`）。
    /// 没记着的时候什么都不碰——那个状态是要发布的，白改一下界面跟着白算一遍。
    private func forgetCastAfterCertificate() {
        guard certificateFlow.castsAfterStoring != nil else { return }
        certificateFlow.userStartedOrStoppedCasting()
    }

    /// 丢掉选了一半的那一部分：App 退到后台、在文件选择里点取消时叫（里面可能
    /// 已经有私钥）。没交过文件时只把界面上那一句撤掉。
    public func discardCertificateDraft() {
        guard certificateFlow.discard(), let importer = certificateImporter else { return }
        certificateActions.send { await importer.discardDraft() }
    }

    /// 发起导入的那一页（首页、设置）消失了：选了一半的丢掉。文件选择正盖着时不算离开——一个个选就是选一个、
    /// 回来、再选一个。
    public func certificatePageDisappeared() {
        guard certificateFlow.pageDisappeared(pickerShown: showsCertificatePicker),
            let importer = certificateImporter
        else { return }
        certificateActions.send { await importer.discardDraft() }
    }

    /// 「移除配件证书」（设置里先问过一句）：选了一半的一并丢掉；移除成了让控制器重读，没成说一句。
    /// 正在投的那一次不受影响（它用的是开头拿到的那一套）。
    public func removeCertificate() {
        guard let importer = certificateImporter else { return }
        let epoch = certificateFlow.willRemove()
        let controller = self.controller
        let actions = self.actions
        certificateActions.send { [weak self] in
            await importer.discardDraft()
            let removed = await importer.remove()
            if removed { actions.send { await controller.accessoryIdentityChanged() } }
            await self?.certificateRemoved(removed, epoch: epoch)
        }
    }

    private func certificateRemoved(_ removed: Bool, epoch: Int) {
        certificateFlow.removed(removed, epoch: epoch)
    }

    /// 「重试」（存着的那一套这一刻读不出时）：让控制器把证书的情形再读一遍。只是再读——证书没有换过，
    /// 所以叫的是「只重读」那一句，不是「导入 / 更换 / 移除成了」那一句（那一句会把因为证书没投成的失败清掉）。
    public func rereadCertificate() {
        let controller = self.controller
        actions.send { await controller.accessoryIdentityMayBeReadableNow() }
    }
}

#endif
