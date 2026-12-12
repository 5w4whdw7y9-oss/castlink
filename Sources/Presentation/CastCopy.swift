import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation

/// 界面上的全部文案，简体中文与英文两份。和原型 `mockups/index.html` 的文案表（`COPY_V2`）一一对应，改一边要改另一边。
///
/// 文案语气与用词规范：书面、简洁；标题用名词短语，状态用「正在… / 已… / 等待…」，
/// 错误按「现象 + 原因 + 建议操作」；不称呼用户，不用问句、感叹和语气词；协议与内部名词不进界面。
/// 不写口语：「没 / 这 / 那 / 里 / 着 / 连上 / 填的」一类写成「未 / 此 / 该 / 中 / 已连接 / 填写的」，
/// 一段说明不超过两句。能机检的都在 `CastCopyTests.testCopyFollowsTheToneRules` 的清单里，新加的句子过不去就改句子。
///
/// 没走 String Catalog：只有两种语言，而且文案要随展示层一起在 Linux 上测，集中成一份 Swift 表更直接。
public struct CastCopy: Sendable, Equatable {
    public enum Language: String, Sendable, CaseIterable {
        case chineseSimplified
        case english
    }

    public let language: Language

    public init(_ language: Language) {
        self.language = language
    }

    public static let chineseSimplified = CastCopy(.chineseSimplified)
    public static let english = CastCopy(.english)

    /// 按首选语言挑：第一个是中文（`zh` 开头）或英文（`en` 开头）的说了算；都不是就用英文。
    /// App 里传 `Bundle.main.preferredLocalizations`，这样「设置 › App › 语言」也生效。
    public static func preferred(_ languages: [String] = Locale.preferredLanguages) -> CastCopy {
        for language in languages {
            let code = language.lowercased()
            if code.hasPrefix("zh") { return .chineseSimplified }
            if code.hasPrefix("en") { return .english }
        }
        return .english
    }

    private func pick(_ chinese: String, _ english: String) -> String {
        language == .chineseSimplified ? chinese : english
    }

    /// 几处可能改口的用词，集中在这里，改主意时改这一处，用到它们的句子都跟着变。
    /// 「不称呼用户」体现在句式上，不是一个词，不在这里；它和其余语气规定由 `CastCopyTests.testCopyFollowsTheToneRules` 守着。
    public struct Terms: Sendable, Equatable {
        /// 点按的动词，与 iOS 中文的「轻点」一致。
        public var tap: String
        /// 配件证书在界面上的叫法：「MFi 证书」（之前叫「配件证书」）。只写在这一处，
        /// 用到它的句子都跟着变。这一项是**句子里**的写法：中文的前面都是汉字，所以带着
        /// 汉字和拉丁字母之间的那个空格（「导入 MFi 证书」）；放在句首、单独成一行的用 `certificateTitle`。
        public var certificate: String
        /// 同一个叫法，用在标题、按钮和句首（英文首字母大写；中文前面不带空格）。
        public var certificateTitle: String
        /// 把配件证书放进 App 的那个动词。文件不离开手机，所以不叫「上传」。只有中文的句子拿它拼。
        public var importing: String
    }

    public var terms: Terms {
        language == .chineseSimplified
            ? Terms(
                tap: "轻点", certificate: " MFi 证书", certificateTitle: "MFi 证书",
                importing: "导入")
            : Terms(
                tap: "Tap", certificate: "MFi certificate",
                certificateTitle: "MFi Certificate", importing: "import")
    }

    // MARK: 标签与标题

    public var tabCast: String { pick("投屏", "Cast") }
    public var tabSettings: String { pick("设置", "Settings") }
    public var homeTitle: String { pick("投屏", "Cast") }
    public var settingsTitle: String { pick("设置", "Settings") }

    // MARK: 首页

    public var nearby: String { pick("可用车机", "Available Cars") }
    /// 一台车机都还没找到、搜了 8 秒还是空的：只给一句简短的连接引导（不展开检查清单）。这是蓝牙这条路用不上时的
    /// 那一句（手机的蓝牙关着、没允许，或者选的投屏协议用不着蓝牙）：手动连车机热点就是正路。用得上时是下面那一句，
    /// 哪一句由 `CastPresentation.searchHint(bluetooth:snapshot:)` 选。
    /// 不再提「车机连手机的个人热点」：车载界面走那条路实车未验通。
    public var searchHint: String {
        pick(
            "请将手机连接到车机热点，并在车机上打开投屏应用。",
            "Connect the phone to the car’s hotspot and open the projection app on the car.")
    }
    /// 同一处，蓝牙这条路用得上时：只说车机那一头要做什么。车机一在蓝牙里露面，最前面那一组自己会出来、点一下由 App
    /// 去取热点，所以不叫人先去系统设置里连热点。听满一段还没听到的，换成 `bluetoothNotHeardAdvice`（那一句末了才提
    /// 手动连）。
    public var searchHintOverBluetooth: String {
        pick(
            "请在车机上打开投屏应用，并让手机靠近车机。",
            "Open the projection app on the car and keep the phone near the car.")
    }
    public var manualEntry: String { pick("手动连接", "Connect Manually") }
    public var lastUsed: String { pick("上次连接", "Last connected") }
    /// 首页那张车机表里，记着的车机这一趟找过了、没找到（`CastPresentation.carTable`）。说的是这一边的结果，
    /// 不替车机下「不在线」的结论。
    public var carNotDiscovered: String { pick("未发现", "Not found") }
    /// 手机本来就在车机的网络上、点了在连的那一步：说走的是哪条路。
    public var connectingOverWiFi: String {
        pick("正在通过 Wi‑Fi 连接车机", "Connecting to the car over Wi‑Fi")
    }
    /// 旁白念那张表里的一行时说怎么搜到的（屏上是紧跟在名字后面的小图标；蓝牙那一种用 `bluetoothHeard`）。
    public var foundOnWiFi: String { pick("Wi‑Fi 已发现", "Found on Wi‑Fi") }
    /// 手机的蓝牙关着 / 没允许这个 App 用蓝牙：蓝牙这条找车机的路断着，首页在三处说出来（`CastPresentation.carsAtHome`）。
    public var bluetoothIsOff: String { pick("蓝牙已关闭", "Bluetooth is off") }
    public var bluetoothNotAllowed: String { pick("未允许使用蓝牙", "Bluetooth not allowed") }
    /// 经蓝牙向车机要热点、因为手机的蓝牙用不了而没要到：那一句的前半（后面接括号里的原因；整句
    /// 「未能通过蓝牙获取车机热点」再接括号放不下一行）和那一组下面的一句——先说把蓝牙弄好再试，另一条路照旧。
    public var bluetoothGotNoHotspot: String { pick("未获取车机热点", "Couldn’t get its hotspot") }
    public var bluetoothOffAdvice: String {
        sentences(
            pick("请打开手机蓝牙后重试。", "Turn on the phone’s Bluetooth, then try again."),
            bluetoothOrJoinManuallyToSeeTheCar)
    }
    public var bluetoothNotAllowedAdvice: String {
        sentences(
            pick("请允许 CastLink 使用蓝牙后重试。", "Allow CastLink to use Bluetooth, then try again."),
            bluetoothOrJoinManuallyToSeeTheCar)
    }
    /// 没允许这个 App 用蓝牙时，车机那一页页顶和「设置」页最上面的那一行（`CastPresentation.bluetoothPermissionRow`）：
    /// 左边是什么、右边是此刻的情形，点了去系统设置。
    public var bluetoothPermissionTitle: String { pick("蓝牙", "Bluetooth") }
    public var bluetoothPermissionNotAllowed: String { pick("未允许使用", "Not Allowed") }
    /// 两件各自成立的事并排说（「上次连接 · 蓝牙已关闭」）。
    public func alongside(_ line: String, _ other: String) -> String { "\(line) · \(other)" }
    /// 一句话后面接「为什么」（「未找到车机（蓝牙已关闭）」）：中文全角括号、前面不空格；英文半角括号、前面空一格。
    public func because(_ line: String, _ why: String) -> String {
        pick("\(line)（\(why)）", "\(line) (\(why))")
    }
    public var dismiss: String { pick("关闭", "Close") }
    public var carBrowser: String { pick("车机浏览器", "Car Browser") }
    public var carLifeAuto: String { pick("自动搜索车机（实验性）", "Search for Cars (Experimental)") }
    public var carLifeAutoSubtitle: String {
        pick("连接首个响应的车机", "Connects to the first car that responds")
    }
    /// 按地址列出来的 CarLife 车机（它在向手机发查询）。
    public func carLifeCar(_ host: String) -> String { pick("车机 \(host)", "Car \(host)") }
    /// 车机切到了收音机、原厂导航等别的界面（`SessionSnapshot.presence == .away`）：不是错误，
    /// 不用警示色。切出分屏模式后车机不会自己回到投屏应用，所以说要在车机上再次打开。
    public var carAwayShort: String { pick("车机在其他界面", "Car on another screen") }
    public var carAwayTitle: String { pick("车机已切换到其他界面", "Car Is on Another Screen") }
    public var carAwayDetail: String {
        pick(
            "在车机上再次打开投屏应用后，画面将自动恢复。",
            "The picture returns when the projection app is opened on the car again.")
    }
    /// 没人宣告、对常见地址试连找到的车机（`DiscoveredPeer.Origin.probed`）：没有名字，按地址称呼。
    public func probedCar(_ host: String) -> String { pick("车机（\(host)）", "Car (\(host))") }
    /// 首页那一行名字下面：这一台是用户点「扫描整个网段」找到的。
    public var probedSubtitle: String { pick("扫描发现", "Found by scanning") }
    /// 那一台的详情页「车载界面」那一组的页脚：认不出是哪一台，按车机存的设置对不上号。首页不说这一句。
    public var probedCarNote: String {
        pick(
            "扫描发现的车机无法识别身份，按车机保存的设置对其不生效。",
            "A car found by scanning can’t be identified, so settings saved per car don’t apply to it.")
    }
    /// 首页「扫描整个网段」：一台车机都没发现、手机连着 Wi‑Fi 时，用户点一下，在手机所在的网段里逐个地址找一遍
    /// （带进度、可以停）。只有这一个按钮，没有先找一小圈的那一步。
    public var scanWholeNetwork: String { pick("扫描整个网段", "Scan Entire Network") }
    /// 正找着：已经试了几个 / 一共几个。只写数，不写百分比。
    public func scanningWholeNetwork(tried: Int, of total: Int) -> String {
        pick("正在扫描整个网段（\(tried) / \(total)）", "Scanning the network (\(tried) of \(total))")
    }
    public var stopScanning: String { pick("停止扫描", "Stop Scanning") }
    /// 找完了一台没找到（按钮照旧）。
    public var scanFoundNothing: String { pick("未扫描到车机。", "No car found by scanning.") }
    /// 自动查找到的那台连不上：多半那个地址上不是车机。接在原因后面。
    public var notCastable: String {
        pick("该地址上的设备可能不支持投屏。", "The device at this address may not support casting.")
    }
    public var notCastableHow: String {
        pick(
            "请确认手机连接的是车机热点，或使用「手动连接」。",
            "Make sure the phone is connected to the car’s hotspot, or use Connect Manually.")
    }
    public var carBrowserSubtitle: String {
        pick(
            "无需在车机上安装应用，用车机浏览器打开网址即可观看",
            "No app required on the car. Open the address in the car’s browser to watch.")
    }
    public var permissionTitle: String { pick("需要本地网络权限", "Local Network Access Required") }
    public var permissionBody: String {
        pick(
            "CastLink 需要访问本地网络以发现车机。开启后返回本页，将自动重新搜索。",
            "CastLink uses the local network to discover cars. Turn on access and return to this page to search again automatically."
        )
    }
    public var openSettings: String { pick("前往设置", "Open Settings") }
    public func unavailableTitle(_ protocolName: String) -> String {
        pick("\(protocolName)搜索失败", "\(protocolName) Search Failed")
    }
    public var unavailableBody: String {
        pick("请重新搜索，或手动连接车机。", "Search again, or connect to the car manually.")
    }
    public var searchAgain: String { pick("重新搜索", "Search Again") }

    // MARK: 协议与源的名字

    /// 设置里的「投屏协议」。各项的名字：第一种写协议名 EasyConn，另一种车机协议只写简写 CL。
    public var castProtocol: String { pick("投屏协议", "Cast Protocol") }
    public func protocolShortName(_ sink: SinkID) -> String {
        switch sink.raw {
        case "easyconn.reverse", "easyconn": return "EasyConn"
        case "carlife": return "CL"
        case "browser.receiver": return pick("浏览器", "Browser")
        default: return sink.raw
        }
    }
    public var protocolLockedWhileCasting: String {
        pick("正在投屏，停止后可更改。", "Can be changed after casting stops.")
    }
    /// 三项各是什么：只写名字不利于初次使用者理解。除 EasyConn 这个协议名之外，不出现第三方名称。
    public var protocolExplanation: String {
        pick(
            "EasyConn：车机上的投屏应用（默认）。CL：另一种车机投屏应用，尚未经实车验证，不传输声音。浏览器：在车机或电脑的浏览器中打开地址观看。",
            "EasyConn: the projection app on the car (default). CL: another projection app for cars, not yet verified with a real car, without audio. Browser: open an address in the car’s or a computer’s browser to watch."
        )
    }
    /// 选了浏览器时首页唯一的按钮：不用找车机，点了就开始发。
    public var startCasting: String { pick("开始投屏", "Start Casting") }
    /// 首页那一行没在投、也没别的可说时，名字下面那一句（行高不跟着状态变）。
    public var notCasting: String { pick("未在投屏", "Not casting") }
    /// 首页那一行右边的按钮：位置窄，只写「停止」。
    /// 协议的显示名。不认识的协议原样显示它的标识。
    public func protocolName(_ sink: SinkID) -> String {
        switch sink.raw {
        case "easyconn.reverse", "easyconn": return pick("车机", "Car")
        case "carlife": return pick("车机（实验性）", "Car (Experimental)")
        case "browser.receiver": return carBrowser
        default: return sink.raw
        }
    }

    /// 内容源的显示名。不认识的源原样显示它的标识。
    public func sourceName(_ source: SourceID) -> String {
        source.isInCarInterface ? pick("车载界面", "In-Car Interface") : source.raw
    }

    // MARK: 投屏状态

    public var shortConnecting: String { pick("正在连接", "Connecting") }
    public var shortStarting: String { pick("正在启动", "Starting") }
    public var shortCasting: String { pick("投屏中", "Casting") }
    /// 车机浏览器不知道观众数时：画面在发，但不能说「正在投屏」（可能还没有人打开）。
    public var shortSending: String { pick("正在发送", "Sending") }
    public var shortReconnecting: String { pick("正在重新连接", "Reconnecting") }
    public var shortWaitingForLink: String { pick("等待网络", "Waiting for network") }
    public var shortWaitingForViewer: String { pick("等待浏览器打开", "Waiting for a browser") }
    public func shortWatching(_ viewers: Int) -> String { pick("\(viewers) 个浏览器正在观看", "\(viewers) watching") }

    public var statusConnecting: String { pick("正在连接", "Connecting") }
    public var statusStarting: String { pick("已连接，正在启动画面", "Connected. Starting video.") }
    /// 车载界面在 `.starting`：要等手机的车载界面准备好，在这里最长停 45 秒。
    public var statusWaitingForInCar: String {
        pick("已连接，正在等待车载界面", "Connected. Waiting for the in-car interface.")
    }
    /// 车载界面的源正在让手机重新连一次 Wi‑Fi（`SourceActivity.isReconnectingWiFi`）：
    /// 实车上车机热点重连耗时到过 37.8 秒，首页那一行明示可能需半分钟，别让人以为卡死去点停。那一行是单行、放不下
    /// 就截尾，所以不写「以上」；详情的说明（`detailReconnectingWiFi`）里写的是半分钟以上。
    public var shortReconnectingWiFi: String {
        pick("正在重新连接 Wi‑Fi，可能需半分钟", "Reconnecting Wi‑Fi (may take 30+ s)")
    }
    public var statusReconnectingWiFi: String {
        pick("正在重新连接 Wi‑Fi，可能需半分钟", "Reconnecting Wi‑Fi (may take 30+ s)")
    }
    public var detailReconnectingWiFi: String {
        pick(
            "手机的 Wi‑Fi 会断开并自动重新连接，车机热点可能需要半分钟以上，请稍候无需操作。",
            "The phone’s Wi‑Fi disconnects and rejoins automatically. A car’s hotspot may take over 30 seconds. Please wait; no action is needed."
        )
    }
    /// 源让手机重新连过 Wi‑Fi、车机上还没出过画面，接收端在重连：多半是跟着那一秒断网断的（真机亿连出过一遍，
    /// 等车机放手旧会话等了 9 秒）。是预料之中的一步，不说「连接中断」。
    public var statusRejoiningCar: String { pick("正在重新连接车机", "Reconnecting to the car") }
    public var detailRejoiningCar: String {
        pick(
            "手机重新连接 Wi‑Fi 时，与车机的连接随之断开。",
            "The connection to the car dropped when the phone reconnected Wi‑Fi."
        )
    }
    /// 出过画面之后手机把车载界面断开了，源正在请它连回来（`SourceActivity.isRecallingPhone`，最多几十秒）：
    /// 车机上停在最后一帧，连回来画面接着出。
    public var statusRecallingPhone: String {
        pick("车载界面已断开，正在重新连接", "In-car interface disconnected. Reconnecting.")
    }
    public var detailRecallingPhone: String {
        pick(
            "手机网络短暂中断时会出现此情况。重新连接后画面自动恢复，恢复前车机显示最后一帧。",
            "This happens when the phone’s network drops briefly. The picture continues once the phone reconnects; until then the car shows the last frame."
        )
    }
    /// 车载界面等了 15 秒还没画面，源这会儿也没在重新连 Wi‑Fi（没连过，或者连过了手机还是没来）。
    /// 真机上有一遍就是关开一次 Wi‑Fi 之后通的。
    /// 首页那一行只有一行，长的在详情里。
    public var inCarWaitHint: String { pick("仍在等待：可关闭 Wi‑Fi 后重新打开", "Still waiting: turn Wi‑Fi off and on") }
    public var inCarWaitHintDetail: String {
        pick(
            "数秒后仍无画面时：打开控制中心，关闭 Wi‑Fi，两秒后重新打开，期间请勿离开 CastLink。",
            "If no picture appears after a few seconds, open Control Center, turn Wi‑Fi off, wait two seconds and turn it back on, without leaving CastLink."
        )
    }
    public var detailWaitingForInCar: String {
        pick(
            "手机的车载界面就绪后将显示画面，可能需要数十秒。",
            "The picture appears once the phone’s in-car interface is ready, which can take tens of seconds.")
    }
    public var statusCasting: String { pick("正在投屏", "Casting") }
    public var statusSending: String { pick("正在发送画面", "Sending video") }
    public func statusReconnecting(attempt: Int) -> String {
        pick("连接中断，正在重新连接（第 \(attempt) 次）", "Connection lost. Reconnecting (attempt \(attempt)).")
    }
    public var statusWaitingForLink: String { pick("等待网络恢复", "Waiting for the network") }
    public var statusWaitingForViewer: String { pick("等待浏览器打开", "Waiting for a browser") }
    public func statusViewers(_ viewers: Int) -> String {
        if language == .chineseSimplified { return "\(viewers) 个浏览器正在观看" }
        return viewers == 1 ? "1 browser watching" : "\(viewers) browsers watching"
    }

    public var detailConnecting: String { pick("正在与车机建立连接。", "Establishing a connection with the car.") }
    public var detailSending: String {
        pick("在车机浏览器中打开以下任一地址即可观看。", "Open any address below in the car browser to watch.")
    }
    public func detailReconnecting(_ reason: String) -> String { pick("原因：\(reason)", "Reason: \(reason)") }
    public var detailWaitingForLink: String {
        pick(
            "Wi‑Fi 或热点已断开，恢复后将自动继续投屏。",
            "Wi‑Fi or the hotspot disconnected. Casting resumes automatically when it’s back.")
    }
    /// 一帧画面都还没送出去就在等网络（多半是开始的时候手机就没连着）：说「恢复」「继续」都不对。
    public var statusWaitingForFirstLink: String { pick("等待网络连接", "Waiting for a network") }
    public var detailWaitingForFirstLink: String {
        pick(
            "手机连接 Wi‑Fi 或热点后，将自动开始投屏。",
            "Casting starts automatically once the phone joins Wi‑Fi or a hotspot.")
    }

    // MARK: 连接进度

    // MARK: 画面与实时数据

    public var video: String { pick("画面", "Video") }
    public var resolution: String { pick("分辨率", "Resolution") }
    public var frameRate: String { pick("帧率", "Frame Rate") }
    public var codec: String { pick("编码格式", "Codec") }
    public var sending: String { pick("实时数据", "Live Data") }
    public var sentFrameRate: String { pick("帧率", "Frame Rate") }
    public var sentBitrate: String { pick("码率", "Bitrate") }
    public var framesSent: String { pick("已发送帧数", "Frames Sent") }
    public var keyframes: String { pick("关键帧", "Keyframes") }
    public var reconnections: String { pick("重新连接", "Reconnections") }
    public func frames(_ count: String) -> String { count }
    public func times(_ count: Int) -> String { pick("\(count) 次", "\(count)") }
    public var lastMinute: String { pick("最近 60 秒", "Last 60 s") }
    public func scaleTop(_ value: String) -> String { pick("上限 \(value)", "Max \(value)") }
    public var staticScreenHint: String {
        pick("画面静止时发送帧率会降低，属正常现象。", "The frame rate drops when the screen is still. This is normal.")
    }
    public func framesPerSecond(_ value: String) -> String { pick("\(value) 帧/秒", "\(value) fps") }

    // MARK: 车机浏览器的地址

    public var openInBrowser: String { pick("车机浏览器访问地址", "Car Browser Address") }
    /// 地址走的是哪个网络。网卡名不给用户看，只说个人热点、Wi‑Fi，别的说「网络」。
    public func viaInterface(_ name: String) -> String {
        pick("通过\(networkName(name, spaced: true))", "Via \(networkName(name, spaced: false))")
    }
    public var copy: String { pick("复制", "Copy") }
    public var copied: String { pick("已复制", "Copied") }
    public var browserFooter: String {
        pick(
            "车机与手机需处于同一网络。存在多个地址时，请使用车机所在网络中的地址。",
            "The car and the phone must be on the same network. If several addresses are listed, use the one on the car’s network."
        )
    }
    /// 不提示开启手机个人热点：车载界面经手机个人热点路径尚未验通，引导直接连接车机热点。
    public var noAddress: String {
        pick(
            "手机当前无可用的网络地址。请将手机连接到车机热点。",
            "The phone has no network address. Connect the phone to the car’s hotspot.")
    }
    public var stopCasting: String { pick("停止投屏", "Stop Casting") }

    /// 网卡在界面上的叫法：`bridge*` 是个人热点，`en*` 是 Wi‑Fi，别的只说「网络」。
    /// `spaced` 时中文的「Wi‑Fi」前面留一个空格（跟在汉字后面时）。
    private func networkName(_ interface: String, spaced: Bool) -> String {
        if interface.hasPrefix("bridge") { return pick("个人热点", "Personal Hotspot") }
        if interface.hasPrefix("en") { return pick(spaced ? " Wi‑Fi" : "Wi‑Fi", "Wi‑Fi") }
        return pick("网络", "network")
    }

    // MARK: 失败

    /// 一次失败的标题（`FailureSummary.title`）：写现象。知道是哪台车机时点名。
    public func failureTitle(_ stage: CastStage, receiver: String?) -> String {
        guard let name = receiver else {
            switch stage {
            case .discovery: return pick("未发现车机", "No Car Found")
            case .link: return pick("无法连接车机", "Unable to Connect")
            case .handshake: return pick("连接未完成", "Connection Not Completed")
            case .negotiation: return pick("画面参数不兼容", "Video Settings Not Compatible")
            case .media: return pick("投屏已中断", "Casting Interrupted")
            }
        }
        switch stage {
        case .discovery: return pick("未发现“\(name)”", "“\(name)” Not Found")
        case .link: return pick("无法连接“\(name)”", "Unable to Connect to “\(name)”")
        case .handshake: return pick("与“\(name)”的连接未完成", "Connection to “\(name)” Not Completed")
        case .negotiation:
            return pick("与“\(name)”的画面参数不兼容", "Video Settings Not Compatible with “\(name)”")
        case .media: return pick("投屏到“\(name)”已中断", "Casting to “\(name)” Interrupted")
        }
    }
    /// 内容源没能开始时的失败标题：车机上一直没有画面，不说「已中断」。
    public func didNotStartTitle(receiver: String?) -> String {
        guard let name = receiver else { return pick("投屏未能开始", "Casting Couldn’t Start") }
        return pick("投屏到“\(name)”未能开始", "Couldn’t Start Casting to “\(name)”")
    }

    /// 原因的说法。
    public func reasonMessage(_ reason: CastFailure.Reason) -> String {
        switch reason {
        case .localNetworkPermissionDenied:
            return pick("CastLink 未获得本地网络访问权限。", "CastLink doesn’t have local network access.")
        case .receiverUnreachable: return pick("无法访问车机。", "The car can’t be reached.")
        case .localPortInUse:
            return pick(
                "所需端口已被其他投屏应用占用。",
                "Another casting app on the phone is using the required ports.")
        case .receiverNotResponding: return pick("车机未响应。", "The car isn’t responding.")
        case .receiverDidNotCallBack:
            return pick("车机已响应连接请求，但未建立连接。", "The car responded but didn’t connect.")
        case .connectionLost: return pick("连接已断开。", "The connection was lost.")
        case .rejectedByReceiver: return pick("车机拒绝了连接请求。", "The car declined the connection.")
        case .receiverNotActivated:
            return pick("车机的投屏应用尚未激活。", "The car’s projection app isn’t activated.")
        case .formatNotSupported:
            return pick("车机不支持当前的画面格式。", "The car doesn’t support the current video format.")
        case .encoderUnavailable:
            return pick("手机视频编码器当前不可用。", "The phone’s video encoder is unavailable.")
        case .protocolViolation: return pick("无法识别车机返回的数据。", "Data from the car couldn’t be recognized.")
        case .contentDidNotStart: return pick("投屏内容未能开始。", "The content couldn’t start.")
        case .phoneDidNotConnect:
            return pick("手机未能连接车载界面。", "The phone didn’t connect to the in-car interface.")
        case .carPlayNotOffered:
            return pick("手机未提供车载界面。", "The phone didn’t offer the in-car interface.")
        case .accessoryLinkNotOpened:
            return pick("手机未打开配件连接。", "The phone didn’t open the accessory connection.")
        case .identityRejected:
            return pick("手机未接受配件身份。", "The phone didn’t accept the accessory identity.")
        case .stalledAfterPhoneConnected:
            return pick("手机已连接，但未能显示画面。", "The phone connected, but no picture appeared.")
        case .phoneHasNoLocalNetwork:
            return pick("手机无可用的 Wi‑Fi 或热点网络。", "The phone has no usable Wi‑Fi or hotspot network.")
        case .identityMissing:
            return pick("缺少可用的\(terms.certificate)。", "No \(terms.certificate) is available.")
        // 证书在（用户导入过），这一刻取不出来：不是没有，不叫用户重新导入。
        case .identityUnreadable:
            return pick(
                "暂时无法读取\(terms.certificate)。", "The \(terms.certificate) can’t be read right now.")
        // 带着 Wi‑Fi 去请、系统没来连：说是哪一样不对，按钮先给改 Wi‑Fi（`CastDetail.offersWiFiSettings`）。
        case .wifiNameMismatch:
            return pick(
                "保存的车机热点名称不匹配。", "The saved car hotspot name doesn’t match.")
        case .wifiCredentialsFailed:
            return pick("手机未能连接保存的车机热点。", "The phone couldn’t join the saved car hotspot.")
        case .carNotFound:
            return pick("未找到车机。", "The car wasn’t found.")
        case .wifiRejoinTimedOut:
            return pick("重新连接车机热点超时。", "Rejoining the car’s hotspot timed out.")
        case .wifiRejoinedWithoutConnection:
            return pick(
                "回到车机热点后未能连接车载界面。",
                "The phone rejoined the car’s hotspot, but didn’t connect to the in-car interface.")
        case .phoneDidNotConnectOnHotspot:
            return pick(
                "使用个人热点时未能连接车载界面。",
                "The phone didn’t connect to the in-car interface over its own hotspot.")
        // 和投着时那一句（「车载界面已断开，正在重新连接」）、投屏记录里那一行同一个主语；投屏记录一行放得下「时刻 · 原因」
        case .phoneDidNotReturn:
            return pick("车载界面断开后未能重新连接。", "The in-car interface disconnected and didn’t reconnect.")
        case .unknown: return pick("发生未知错误。", "An unknown error occurred.")
        }
    }

    /// 手机上做什么都解决不了的那一句：手机连进来了却不出画面；安装包里带着的证书手机不接受。
    public var notFixableOnPhone: String {
        pick(
            "此问题无法在手机上自行解决。请在「设置 › 诊断信息」中导出诊断信息，便于查找原因。",
            "This can’t be fixed on the phone. Export the diagnostics in Settings › Diagnostics so the cause can be found."
        )
    }

    /// 原因对应的建议操作。
    public func reasonSuggestion(_ reason: CastFailure.Reason) -> String {
        let notSupportedYet = pick(
            "该车机可能尚未适配。请在「设置 › 诊断信息」中导出诊断信息，便于查找原因。",
            "This car may not be supported yet. Export the diagnostics in Settings › Diagnostics so the cause can be found."
        )
        switch reason {
        case .localNetworkPermissionDenied:
            return pick(
                "请前往「设置 › 隐私与安全性 › 本地网络」，开启 CastLink。",
                "Go to Settings › Privacy & Security › Local Network and turn on CastLink.")
        case .receiverUnreachable:
            return pick(
                "请确认车机上的投屏应用已打开，然后重试。",
                "Make sure the projection app is open on the car, then try again."
            )
        case .localPortInUse:
            return pick(
                "请关闭手机上的其他投屏应用，然后重试。",
                "Close other casting apps on the phone, then try again.")
        case .receiverNotResponding:
            // 车机卡在半握手状态：和「答应了却不反连」一样，退出重开能清掉
            return pick(
                "请在车机上退出并重新打开投屏应用，然后重试。",
                "Close and reopen the projection app on the car, then try again.")
        case .receiverDidNotCallBack:
            return pick(
                "请在车机上退出并重新打开投屏应用，然后重试。",
                "Close and reopen the projection app on the car, then try again.")
        case .connectionLost:
            return pick("网络不稳定时可能出现此情况，请重试。", "This can happen on an unstable network. Try again.")
        case .rejectedByReceiver:
            return pick(
                "请查看车机屏幕上是否有待确认的提示，确认后重试。", "Check the car’s screen for a prompt to confirm, then try again.")
        // 和排查里「车机提示软件尚未激活」那一项是同一句。
        case .receiverNotActivated: return carNotActivatedHow
        case .formatNotSupported, .protocolViolation: return notSupportedYet
        case .encoderUnavailable:
            return pick(
                "请关闭正在录屏或视频通话的应用，然后重试。",
                "Close apps that are recording the screen or on a video call, then try again.")
        // 说不出更具体的原因：不指向证书（真机上认证通过了的那几遍，以前给的就是证书那一句）。
        case .contentDidNotStart: return exportDiagnosticsToFindCause
        // 下一步都写成「可尝试」：这几条还没有在真机上验证过。
        case .phoneDidNotConnect:
            return pick(
                "可尝试：填写此车机热点的名称和密码；仍无法连接时，关闭手机 Wi‑Fi 后重新打开，并确认 Siri 已开启。",
                "Things to try: enter the name and password of this car’s hotspot. If it still doesn’t connect, turn the phone’s Wi‑Fi off and on, and make sure Siri is on."
            )
        case .carPlayNotOffered:
            return pick(
                "可尝试：确认 Siri 已开启，并在「设置 › 屏幕使用时间 › 内容和隐私访问限制 › 允许的 App」中保持车载一项开启。",
                "Things to try: make sure Siri is on, and keep the car item turned on in Settings › Screen Time › Content & Privacy Restrictions › Allowed Apps."
            )
        case .accessoryLinkNotOpened:
            return pick(
                "可尝试：在 App 切换器中关闭 CastLink 后重新打开，再开始投屏；仍未解决时重启手机。",
                "Things to try: swipe CastLink away in the App Switcher, open it again, and start casting. If it still doesn’t work, restart the phone."
            )
        // 只有这一项和下面的「没有证书」说证书。安装包里带着证书时这一项不说这一句（那种包里证书看不到、也换不了），
        // 换成 `notFixableOnPhone`——见 `CastPresentation.failure(_:receiver:identity:)`。
        case .identityRejected:
            return pick(
                "请确认\(terms.certificate)可用，然后重试。如问题持续，请在「设置 › 诊断信息」中导出诊断信息，便于查找原因。",
                "Make sure the \(terms.certificate) is available, then try again. If the problem continues, export the diagnostics in Settings › Diagnostics so the cause can be found."
            )
        case .stalledAfterPhoneConnected:
            return notFixableOnPhone
        case .phoneHasNoLocalNetwork:
            return pick(
                "请靠近车机后重试，CastLink 将自动连接车机热点。",
                "Stay near the car and try again; CastLink will join the car’s hotspot automatically.")
        case .identityMissing:
            // 重试没用：装的版本里没有，再点几次也没有
            return pick(
                "请确认安装的版本包含\(terms.certificate)。",
                "Make sure the installed version includes the \(terms.certificate).")
        // 和设置里那一组、首页那一组说的是同一句
        case .identityUnreadable:
            return certificateUnreadableBody
        // 请求发出后约 1 秒手机就离开了 Wi‑Fi，或在发请求前即检出保存的网络网段与手机当前 Wi‑Fi 不一致：
        // 明确告知用户手机当前连的不是这台车机保存的网络，并给出改热点入口。名称不写进来：这里拿不到，也不进诊断。
        case .wifiNameMismatch:
            return pick(
                "手机当前连接的并非此车机保存的网络，请改为投屏时手机所连车机热点的名称和密码。",
                "The phone isn’t currently on the network saved for this car. Change it to the name and password of the car hotspot the phone is on when casting."
            )
        // 车机这一回哪里都没露面（网络上没找到、蓝牙里没听到）：人多半不在车旁边。不提热点和密码——存着的
        // 那一份多半是对的。
        case .carNotFound:
            return pick(
                "车机可能不在附近或尚未开机。请靠近车机，确认其投屏应用已打开后重试。",
                "The car may be out of range or switched off. Move closer, make sure its projection app is open, then try again."
            )
        // 名称密码都对、系统重连慢过 15 秒时也会落进这一项（实车上出过），
        // 绝不能只说「密码错了、先更正密码」把人往错方向带；同时仍保留先核密码再重连热点的次序。
        case .wifiCredentialsFailed:
            return pick(
                "可能因系统未能及时重新连接，或密码有误、未填写。请核对此处密码无误后，在手机「设置 › 无线局域网」中重新连接车机热点，然后返回 CastLink。",
                "The phone may not have rejoined in time, or the password may be wrong or missing. Verify the password here, then rejoin the car’s hotspot in the phone’s Settings › Wi‑Fi and return to CastLink."
            )
        // 手机原本就在车机热点上，App 主动断开 Wi‑Fi 重连后等满长时限仍未连回：分清与密码错。
        case .wifiRejoinTimedOut:
            return pick(
                "为启动车载界面断开 Wi‑Fi 后，手机未能自动重新连接。请在手机「设置 › 无线局域网」中重新连接车机热点后返回 CastLink 重试；若反复出现，再核对此处保存的密码。",
                "After disconnecting Wi‑Fi to start the in-car interface, the phone didn’t rejoin automatically. Rejoin the car’s hotspot in the phone’s Settings › Wi‑Fi, then return to CastLink and retry; if this keeps happening, verify the saved password here."
            )
        // 手机已回到车机热点（同网段），但系统一直没连回投屏：不再支用户去系统设置重连热点。
        case .wifiRejoinedWithoutConnection:
            return pick(
                "请重试；若反复出现，再核对此处保存的热点密码。",
                "Try again; if this keeps happening, verify the saved hotspot password here."
            )
        // 个人热点连法尚未有成功验证记录，只如实说明现状；关掉个人热点后无「重试」可点，改由首页「开始投屏」起连。
        case .phoneDidNotConnectOnHotspot:
            return pick(
                "车载界面尚未通过此方式连接成功。请关闭手机的个人热点，靠近车机后\(terms.tap)「\(startCasting)」。",
                "This way of connecting hasn’t worked yet. Turn off the phone’s Personal Hotspot, stay near the car, and tap \(startCasting)."
            )
        // 「可尝试」：投着的时候手机断开、没再连回来，真机上还没有验证过这样做管不管用。
        case .phoneDidNotReturn:
            return pick(
                "可尝试：确认手机已连接 Wi‑Fi，然后重试；仍无法连接时，关闭手机 Wi‑Fi 后重新打开。",
                "Things to try: make sure the phone is on Wi‑Fi, then try again. If it still doesn’t work, turn the phone’s Wi‑Fi off and on."
            )
        case .unknown:
            return pick(
                "请重试。如问题持续，请在「设置 › 诊断信息」中导出诊断信息，便于查找原因。",
                "Try again. If the problem continues, export the diagnostics in Settings › Diagnostics so the cause can be found."
            )
        }
    }

    private var exportDiagnosticsToFindCause: String {
        pick(
            "请在「设置 › 诊断信息」中导出诊断信息，便于查找原因。",
            "Export the diagnostics in Settings › Diagnostics so the cause can be found.")
    }

    public var retry: String { pick("重试", "Try Again") }
    /// 详情里退成次要按钮的「重试」：建议的头一件是先改车机热点，不改就重试多半还是一样。
    public var retryAnyway: String { pick("仍然重试", "Try Again Anyway") }

    // MARK: 手动连接

    public var manualTitle: String { pick("手动连接", "Connect Manually") }
    public var cancel: String { pick("取消", "Cancel") }
    public var connect: String { pick("连接", "Connect") }
    public var host: String { pick("地址", "Address") }
    public var hostPlaceholder: String { pick("IP 地址或主机名", "IP address or hostname") }
    public var port: String { pick("端口", "Port") }
    public var portPlaceholder: String { pick("必填", "Required") }
    public var protocolLabel: String { pick("协议", "Protocol") }
    public var manualFooter: String {
        pick(
            "未能自动发现车机时使用。手动连接的车机不会记为「上次连接」，也不会自动连接。",
            "Use this when the car isn’t discovered automatically. Manually connected cars aren’t saved as the last connected car and never connect automatically."
        )
    }

    public func manualError(_ error: ManualReceiverError) -> String {
        switch error {
        case .invalidHost:
            return pick(
                "地址不能为空，且不能包含空格或 / \\ @ ? # 等字符。",
                "The address can’t be empty or contain spaces or the characters / \\ @ ? #.")
        case .invalidPort: return pick("端口须为 1 至 65535 之间的数字。", "The port must be a number from 1 to 65535.")
        case .unknownProtocol: return pick("不支持该协议。", "This protocol isn’t supported.")
        }
    }

    // MARK: 设置

    /// 帧率上限只有设置里这一条，所有车机都按它（没有按车机单独配的）。
    public var maxFrameRate: String { pick("帧率上限", "Frame Rate Limit") }
    public var frameRateFooter: String {
        pick(
            "下次投屏时生效。车机要求的帧率更低时，以车机为准。",
            "Takes effect from the next cast. If the car requests a lower frame rate, the car’s rate is used."
        )
    }
    public var resolutionLimit: String { pick("分辨率上限", "Resolution Limit") }
    /// 写这一档的宽 × 高，不写「720p / 1080p」：车机多是宽屏（比如 1904 × 672），电视的叫法对不上。
    public func resolutionName(_ resolution: CastSettings.Resolution) -> String {
        guard let box = resolution.box else { return pick("自动", "Automatic") }
        return "\(box.width) × \(box.height)"
    }
    public var resolutionFooter: String {
        pick(
            "限制画面的最大宽度和高度：超出时按比例缩小，未超出时不放大。下次投屏时生效。仅在画面尺寸由手机决定时有效（如车机浏览器）；由车机决定时以车机为准。",
            "Limits the largest width and height: bigger video is scaled down proportionally, smaller video isn’t enlarged. Takes effect from the next cast. It applies only when the phone sets the video size, such as with the car browser; when the car sets it, the car’s size is used."
        )
    }
    // 屏幕 DPI：每台接收端一项，默认自动。手机拿它怎么画不归我们管：不说缩不缩、不评价。
    public var inCarInterface: String { pick("车载界面", "In-Car Interface") }
    public var screenDPI: String { pick("屏幕 DPI", "Screen DPI") }
    public var dpiAutomatic: String { pick("自动", "Automatic") }
    /// 那一行右边：自动，带出按这块屏算出来的数。
    public func dpiAutomatic(_ dotsPerInch: Int) -> String {
        pick("自动（\(dotsPerInch)）", "Automatic (\(dotsPerInch))")
    }
    /// 带出相当于多宽的屏：像素宽 × 25.4 ÷ DPI，取整毫米。
    public func dpiAutomatic(_ dotsPerInch: Int, widthMM: Int) -> String {
        pick("自动（\(dotsPerInch)，屏宽 \(widthMM) 毫米）", "Automatic (\(dotsPerInch), \(widthMM) mm wide)")
    }
    public func dpiWithWidth(_ dotsPerInch: Int, widthMM: Int) -> String {
        pick("\(dotsPerInch)（屏宽 \(widthMM) 毫米）", "\(dotsPerInch) (\(widthMM) mm wide)")
    }
    public func dpiScreenWidth(_ widthMM: Int) -> String { pick("屏宽 \(widthMM) 毫米", "\(widthMM) mm wide") }
    /// 「自动」那一行下面：这块屏还没投过，算不出数。
    public var dpiNotYetKnown: String { pick("首次投屏后显示", "Known After Casting") }
    public var dpiOther: String { pick("其他", "Other") }
    public var dpiPlaceholder: String { pick("输入数值", "Enter a number") }
    public var dpiUse: String { pick("使用", "Use") }
    /// 「其他」里填的数用不了：说能填的范围。像素知道时是这块屏的；不知道时是先收着的那一段。
    public func dpiRange(_ lower: Int, _ upper: Int, thisScreen: Bool) -> String {
        thisScreen
            ? pick("此屏幕的可用范围为 \(lower) 至 \(upper)", "This screen accepts \(lower) to \(upper)")
            : pick("可用范围为 \(lower) 至 \(upper)", "Accepts \(lower) to \(upper)")
    }
    public var dpiFooter: String {
        pick(
            "DPI 越低，图标越小，一屏显示的内容越多；具体显示效果由手机决定。下次投屏时生效。",
            "Lower DPI shows smaller icons and fits more on screen; the phone decides exactly how to draw it. Takes effect the next time casting starts."
        )
    }
    /// 没投过时填的数，在这块屏上用不了：开始投屏时按自动算了。
    public var dpiRejected: String {
        pick("填写的 DPI 不适用于此屏幕，已改用自动。", "This screen can’t use the DPI entered, so Automatic was used.")
    }
    public var noneYet: String { pick("无", "None") }
    public var carAutoConnect: String { pick("自动连接", "Auto-Connect") }
    /// 「先不自动连」只管一直留在前台的那一段：从后台回到前台、重新打开 App 都照常自动连，所以说「再次打开后恢复」。
    public var carAutoConnectFooter: String {
        pick(
            "此车机出现时自动开始投屏。手动停止或在车机上退出投屏后，十分钟内不自动连接；再次打开 CastLink 后恢复。",
            "Casting starts automatically when this car appears. After casting is stopped manually or exited on the car, automatic connection pauses for 10 minutes, or until CastLink is opened again."
        )
    }
    public var deleteCar: String { pick("删除此车机", "Delete This Car") }
    /// 首页车机那几组下面的那一行，也是它弹出的表单的标题：手填一台没用过的车机的热点。
    public var addCar: String { pick("添加车机", "Add a Car") }
    /// 「添加车机」表单下面那一句：填什么、填了之后 App 做什么。
    public var addCarFooter: String {
        pick(
            "填写车机热点的名称和密码。CastLink 将连接该热点并查找车机。",
            "Enter the name and password of the car’s hotspot. CastLink will join it and look for the car.")
    }
    public var deleteCarConfirm: String { pick("删除", "Delete") }
    /// 删的是存着的东西，首页的车机清单来自发现：车机还在网络上时删完它照样列着（只是不再算上次用的那一台），所以
    /// 不说「从首页移除」，说它被搜索到时还会出现——不然人在车上删完看它还在，会当成没删成。
    public func deleteCarMessage(_ name: String) -> String {
        pick(
            "将删除“\(name)”的车机热点、屏幕 DPI 及自动连接等全部保存数据，无法恢复。搜索到此车机时，仍会出现在首页。",
            "All saved data for “\(name)”, including its hotspot, screen DPI, and auto-connect setting, will be deleted. This can’t be undone. The car still appears on the Home screen whenever it’s found."
        )
    }
    public var deleteCarWhileCasting: String {
        pick("正在连接或投屏时无法删除。", "Can’t delete while connecting or casting.")
    }
    /// 删除此车机时存储清理失败（如钥匙串删不掉）：页面留在原处，当场在按钮下方说明并提示重试。
    public var deleteCarFailed: String {
        pick("未能删除此车机，请重试。", "Couldn’t delete this car. Try again.")
    }
    public var diagnostics: String { pick("诊断信息", "Diagnostics") }
    /// 设置 ›「快捷指令」：两条 `castlink://` 链接，放进「快捷指令」App 的「打开 URL」或者自动化里用。
    public var shortcuts: String { pick("快捷指令", "Shortcuts") }
    /// 那两行左边叫的：和首页上那个按钮同名，不另造词。
    public var shortcutStart: String { pick("开始投屏", "Start Casting") }
    public var shortcutStop: String { pick("停止投屏", "Stop Casting") }
    /// 长按链接（或长按那一行）之后能点的那个动作。
    public var shortcutCopy: String { pick("复制链接", "Copy Link") }
    /// 「快捷指令」这一组的脚注：怎么用、点了会发生什么、怎么拷。
    public var shortcutsFooter: String {
        pick(
            "在“快捷指令”App 中用“打开 URL”运行链接，也可放进自动化。链接会打开 CastLink，并向上次使用的车机开始或停止投屏。长按链接可复制。",
            "Run these links with “Open URLs” in the Shortcuts app, or use them in automations. They open CastLink and start or stop casting with the last used car. Touch and hold a link to copy it."
        )
    }
    /// 设置 › 诊断信息：把存着的全部记录合成一个文件导出。原来叫「导出诊断信息」；有了只导出一遍的那个按钮
    /// （`exportThisCast`）之后写明是「全部」。
    public var exportAllDiagnostics: String { pick("导出全部诊断信息", "Export All Diagnostics") }
    /// 一遍投屏的记录页、详情 › 连接诊断：只导出这一遍（连同它开投前后那一段、版本和机型）。
    public var exportThisCast: String { pick("导出本次记录", "Export This Cast") }
    /// 设置 › 诊断信息（红字）：把存着的投屏记录和诊断日志全部删掉。先弹确认框：正文 `clearDiagnosticsMessage`，
    /// 红色按钮 `clearDiagnosticsConfirm`。
    public var clearDiagnostics: String { pick("清空诊断信息", "Clear Diagnostics") }
    /// - Parameter mentionsCertificate: 这个包的 MFi 证书是用户导入的那一种（组合根给了导入的口子）。只有这时才把它
    ///   列进「不受影响」的几样里；安装包内置证书的构建无需向用户暴露证书条目。
    public func clearDiagnosticsMessage(mentionsCertificate: Bool) -> String {
        // 两句各自写全（不拿半句去拼）：原型自检拿整句和原型里的比
        guard mentionsCertificate else {
            return pick(
                "将删除全部投屏记录和诊断日志，无法恢复。设置、车机热点和车机列表不受影响。",
                "All cast history and diagnostic logs will be deleted. This can’t be undone. Settings, car hotspots, and the car list aren’t affected."
            )
        }
        return pick(
            "将删除全部投屏记录和诊断日志，无法恢复。设置、车机热点、\(terms.certificateTitle)和车机列表不受影响。",
            "All cast history and diagnostic logs will be deleted. This can’t be undone. Settings, car hotspots, the \(terms.certificate), and the car list aren’t affected."
        )
    }
    public var clearDiagnosticsConfirm: String { pick("清空", "Clear") }
    /// 正投着的时候不让清（这一遍开头的记录没了，剩下半截读不了）：按钮灰着，那一组的脚注多这一句。
    public var clearDiagnosticsWhileCasting: String {
        pick("投屏时无法清空。", "Diagnostics can’t be cleared while casting.")
    }
    public var diagnosticsFileTitle: String { pick("CastLink 诊断信息", "CastLink Diagnostics") }
    /// Wi‑Fi 名称只说「可能」：各版均只记短摘要（早先的调试版曾记过原文，旧记录里还可能有；见 `IAP2SameDeviceActivator.diagnosticNetworkValue`）。
    public var diagnosticsExportFooter: String {
        pick(
            "记录最近几次投屏的连接过程与传输数据，包含车机名称与手机网络地址，也可能包含填写的车机热点名称；不包含密码和画面内容。可通过系统分享发送给开发者。",
            "A record of recent connections and transmission data, including car names and phone addresses, and possibly the car hotspot names you entered. Passwords and screen content are never included. Share it with the developers using the share sheet."
        )
    }
    public var audioSection: String { pick("声音", "Audio") }
    /// 这一次投屏的声音此刻是什么情况（「详情」里「声音」一行；车机把声音切走了时首页那一行也说）。
    public func audioState(_ audio: SessionAudio) -> String {
        switch audio {
        case .playing: return pick("正在传输", "Sending")
        case .idle: return pick("暂无声音", "No audio right now")
        case .displaced: return pick("车机正在播放其他音源", "Car is playing another source")
        case .off(.sourceHasNone): return pick("未传输（投屏内容无声音）", "Not sent (the content has no audio)")
        case .off(.receiverTakesNone): return pick("未传输（此车机不支持声音）", "Not sent (not supported by this car)")
        // 「投屏时传输声音」关着开的投：这一遍的声音没经投屏走（首页「声音」那一行也是这一句，中文不超过 17 个字）。
        case .off(.leftToPhone):
            return pick("未传输（声音由手机自行播放）", "Not sent (the phone plays its own audio)")
        // 这一遍本该带声音，手机却一路声音都没开：不是「暂无声音」——
        // 那一句留给「声音这一路开了、此刻没在响」。
        case .off(.phoneSendsNone):
            return pick("未传输（手机未向投屏提供声音）", "Not sent (the phone provided no audio for casting)")
        }
    }
    public var audioDisplacedHow: String {
        pick(
            "车机已切换至收音机或本地音乐，投屏声音已暂停。",
            "The car switched to the radio or its own music, so casting audio is paused."
        )
    }
    public var sendsAudio: String { pick("投屏时传输声音", "Send Audio to Car") }
    /// 关 = 投屏不碰声音：手机的声音照它自己的去向走，连着车机蓝牙就从车机蓝牙出；
    /// 开始投屏时 App 请车机切到蓝牙音乐。方向盘的切歌键写成「以便使用」、不写「由此生效」：车机收到之后切没切、
    /// 按键到没到手机，实车上还没验过。要不要接管声音是开投那一下定的，所以写明下次投屏生效。
    public var sendsAudioFooter: String {
        pick(
            "关闭后投屏不传输声音，手机的声音（包括 Siri 与通话）仍由手机自行播放，已连接车机蓝牙时经车机蓝牙播放；开始投屏时会请车机切换到蓝牙音乐，以便使用方向盘的切歌按键。更改将于下次投屏时生效。",
            "When off, casting sends no audio. The phone keeps playing its own sound, including Siri and calls, over the car’s Bluetooth when connected. When casting starts, the car is asked to switch to Bluetooth audio so the steering wheel’s track buttons can be used. Changes take effect on the next cast."
        )
    }
    /// 正投着的时候拨了这个开关：这一遍照开投时的走，页脚后面接这一句（`CastPresentation.audioSetting`）。
    /// 往哪边拨都是这一句，不说「仍在传输」：接收端不收声音的那几种（车机浏览器）开着也没在传。
    public var sendsAudioPending: String {
        pick(
            "本次投屏仍按开始时的设置进行。",
            "This cast continues with the setting it started with."
        )
    }
    /// 首页的投屏画面预览：设置里的开关和页脚。
    public var previewToggle: String { pick("首页显示投屏画面", "Show Cast Picture on Home") }
    public var previewFooter: String {
        pick(
            "投屏时在首页显示预览区域，\(terms.tap)可显示或暂停画面；返回 App 后需重新\(terms.tap)。每次开始显示时，车机画面会短暂模糊。",
            "While casting, a preview area appears on Home; tap it to show or pause the picture. After returning to CastLink, tap it again. Each time the preview starts, the car’s screen blurs briefly."
        )
    }
    // MARK: 实时状态
    // 不叫丢包、不叫延迟：连接是 TCP，看不到网络丢包；积压是锯齿形的。

    public var liveStats: String { pick("实时状态", "Live status") }
    /// 旁白里两样之间的停顿。
    public var spokenPause: String { pick("，", ", ") }
    /// 屏上那一句给旁白念的样子：「 · 」换成停顿，单位的缩写和斜杠写全，拿不到的「—」说「暂无」。
    /// 「 · 」念不念、停不停看旁白的标点设置；「帧/秒」会念出斜杠。单位只认空格隔开的整个词，车名里的不动。
    public func spoken(_ text: String) -> String {
        if text == CastPresentation.missingValue { return pick("暂无", "Not available") }
        let units: [String: String] =
            language == .chineseSimplified
            ? [
                "帧/秒": "帧每秒", "×": "乘", "Mbps": "兆比特每秒", "kbps": "千比特每秒", "bps": "比特每秒", "KB": "千字节",
                "kHz": "千赫",
            ]
            : [
                "fps": "frames per second", "×": "by", "Mbps": "megabits per second",
                "kbps": "kilobits per second",
                "bps": "bits per second", "KB": "kilobytes", "kHz": "kilohertz", "ms": "milliseconds",
            ]
        return text.split(separator: " ", omittingEmptySubsequences: false)
            .map { units[String($0)] ?? String($0) }
            .joined(separator: " ")
            .replacingOccurrences(of: " · ", with: spokenPause)
    }
    public var liveVideo: String { pick("画面", "Video") }
    public var liveTransport: String { pick("传输", "Sending") }
    public var liveAudio: String { pick("声音", "Audio") }
    /// `frames` 是分好节的数（「1,234」）。英文里数是 1 时用单数。
    public func liveSent(_ frames: String) -> String {
        pick("已发送 \(frames) 帧", frames == "1" ? "1 frame sent" : "\(frames) frames sent")
    }
    public func liveDropped(_ frames: String) -> String { pick("丢帧 \(frames)", "\(frames) dropped") }
    public func liveBacklogMilliseconds(_ value: Int) -> String {
        pick("积压 \(value) 毫秒", "\(value) ms queued")
    }
    public func liveBacklogKilobytes(_ value: Int) -> String { pick("积压 \(value) KB", "\(value) KB queued") }
    public func liveViewers(_ count: Int) -> String { pick("浏览器 \(count)", "\(count) watching") }
    /// 声音的几路先用中性的名字：哪一路是音乐、提示音、通话，记录里核过才换。
    public func liveLane(_ index: Int) -> String {
        switch index {
        case 0: return pick("第一路", "Lane 1")
        case 1: return pick("第二路", "Lane 2")
        default: return pick("第三路", "Lane 3")
        }
    }
    public func kilohertz(_ value: String) -> String { "\(value) kHz" }
    public var liveFlowing: String { pick("有声", "playing") }
    public var liveSilent: String { pick("无声", "silent") }
    public func liveMicrophone(_ kilohertz: String) -> String {
        pick("麦克风 \(kilohertz) kHz", "mic \(kilohertz) kHz")
    }
    public var liveMicrophoneOff: String { pick("麦克风关闭", "mic off") }
    /// 转车机麦克风的那一项开着、而这台车机在握手里明说它没有麦克风：不请它录，这里说一句。
    public var liveMicrophoneNone: String { pick("车机报告无麦克风", "car reports no mic") }
    public var liveStatsFooter: String {
        pick(
            "每秒更新。「丢帧」为未送达车机的帧数；「积压」为尚未发出的数据：毫秒表示最早一帧已等待的时间，KB 表示数据量。",
            "Updated every second. Dropped frames never reached the car. Queued is what hasn’t been sent yet: in ms, how long the oldest frame has waited; in KB, how much data."
        )
    }

    /// 默认不显示：灰色无边框的占位，点中间显示，再点暂停停在最后一帧。占位和暂停时整块朗读的话。
    public var previewTapToShow: String { pick("\(terms.tap)显示投屏画面", "Tap to show the cast picture") }
    public var previewPaused: String { pick("投屏画面，已暂停", "Cast picture, paused") }
    /// 旁白在显示、暂停时念的提示：点这一块是做什么。
    public var previewTapToPause: String { pick("\(terms.tap)暂停", "Tap to pause") }
    public var previewTapToResume: String { pick("\(terms.tap)继续播放", "Tap to resume") }
    /// 预览里还没有画面时那一句。
    public var previewWaiting: String { pick("正在接收画面", "Receiving picture…") }
    /// 预览整块朗读成一张图。
    public var previewLabel: String { pick("投屏画面", "Cast picture") }

    // MARK: 在预览上操作车载界面
    //
    // 界面上看得见的就这几个词：入口「操作」，整屏里「观看 / 操作」、切方向、「完成」。被操作的东西叫
    // 「车载界面」。「整屏」「全屏」这两个词界面上不出现；这一页里没有「停止投屏」。

    /// 卡片预览右上角的入口，也是整屏里两段切换的第二段。
    public var previewOperate: String { pick("操作", "Control") }
    /// 两段切换的第一段：只看，触摸不送进车载界面。
    public var previewWatch: String { pick("观看", "View") }
    /// 切方向的按钮：写的是点了之后变成什么（竖放时写「横屏」，横放时写「竖屏」）。
    public var previewLandscape: String { pick("横屏", "Landscape") }
    public var previewPortrait: String { pick("竖屏", "Portrait") }
    /// 回到首页那张卡，预览接着显示。
    public var previewDone: String { pick("完成", "Done") }
    /// 按下被车机那一头挡掉时画面上的一句：同一时刻只让先按下的一头操作。
    public var previewBlockedByCar: String { pick("车机屏幕正在操作", "The car’s screen is in use") }
    /// 旁白读入口的话。
    public var previewOperateLabel: String { pick("操作车载界面", "Control the in-car interface") }
    /// 旁白读整屏里画面那一块的话（触摸此刻会送进车载界面时）。
    public var previewOperatingLabel: String { pick("车载界面，操作中", "In-car interface, control on") }

    public var audioDelay: String { pick("声音延迟", "Audio Delay") }
    /// 「声音延迟」的几档：0 是「无」。
    public func audioDelayValue(_ milliseconds: Int) -> String {
        milliseconds == 0 ? pick("无", "None") : pick("\(milliseconds) 毫秒", "\(milliseconds) ms")
    }
    public var audioDelayFooter: String {
        pick(
            "声音早于画面时可增加延迟，使二者同步。下次投屏时生效。",
            "Add delay if the sound comes before the picture, so the two line up. Applies from the next cast."
        )
    }

    // MARK: 车机热点

    /// 界面上这件事统一叫「车机热点」：给这台车机记的那一组名称和密码、
    /// 填它的表单、因为它没投成的那几句，都是这个词；系统设置里的路径照旧写「无线局域网」，手机自己的无线局域网照旧写 Wi‑Fi。
    public var wifi: String { pick("车机热点", "Car Hotspot") }
    public var wifiName: String { pick("名称", "Name") }
    public var wifiNameRequired: String { pick("必填", "Required") }
    public var wifiPassword: String { pick("密码", "Password") }
    public var wifiPasswordSaved: String { pick("已保存", "Saved") }
    /// 不写「无密码时留空」：照着它留空，车机热点就被存成了开放网络。
    public var wifiPasswordPlaceholder: String { pick("此热点的密码", "This hotspot’s password") }
    public var wifiSave: String { pick("保存", "Save") }
    /// 从「设置车机热点」「修改车机热点」点进来的表单：存好就接着投（或者重试），按钮上直说。
    public var wifiSaveAndCast: String { pick("保存并投屏", "Save and Cast") }
    /// 详情页「车机热点」或「投屏 Wi‑Fi」行没存时右边写的；细的说明在点开的表单里（`wifiFooter`）。
    public var wifiNotSet: String { pick("未设置", "Not Set") }
    /// 用过的车机名下没存着热点：它是手机自己连上那张网之后投成的（系统记着那个网），App 没拿到过名称和密码。
    /// 写「未设置」像是坏了；照实说没存、手机自己会连。点开照样是那张表单，可以自己填。
    public var wifiNotSavedPhoneJoins: String {
        pick("未保存（手机自行连接）", "Not Saved (iPhone Joins on Its Own)")
    }
    /// 首页、详情里就地弹出 Wi‑Fi 表单的按钮。
    public var setWiFi: String { pick("设置车机热点", "Set Up Car Hotspot") }
    /// 存过 Wi‑Fi 时同一个按钮的说法：Wi‑Fi 对不上而失败，要改的是存着的那一份。
    public var changeWiFi: String { pick("修改车机热点", "Change Car Hotspot") }
    /// 首页那一行：要先填 Wi‑Fi 才能开始。
    public var wifiNeeded: String { pick("尚未设置车机热点", "Car hotspot not set up") }
    /// 被按住、再出现也不自动连的那一台（只管一直留在前台的那一段）：首页那一行说为什么。
    /// 不说的话车机就在列表里、却不连也不说话。
    /// 首页那一行只有一行、放不下截断：两句都要短到一行放得下。
    public func autoConnectHeld(_ why: AutoConnectHoldOffs.Why) -> String {
        switch why {
        case .wifiNameMismatch:
            return pick(
                "上次热点名称不匹配，未自动连接",
                "The hotspot name didn’t match last time, so it didn’t connect automatically")
        case .receiverNotActivated:
            return pick(
                "上次投屏应用未激活，未自动连接",
                "The car’s projection app wasn’t activated last time, so it didn’t connect automatically")
        }
    }
    /// 上一次是车机那边自己停的（司机在车机上退出了投屏、车机换了别的连接）：首页那一行
    /// 直说，不写成「未在投屏」——它多半还在列表里、却没有自动连回去，要看得出为什么。只有一行，要短。
    public var receiverAskedToStop: String { pick("车机已停止投屏", "The car stopped casting") }
    /// 详情里跟在上面那一句下面的说明：这十分钟不会自己连回去（切出去再回来、重新打开 App 就照常连），要投再点开始。
    public var receiverAskedToStopHow: String {
        pick(
            "投屏已在车机上停止，十分钟内不会自动连接；再次打开 CastLink 后恢复。需要投屏时，\(terms.tap)「\(startCasting)」。",
            "Casting was stopped on the car, so CastLink won’t connect automatically for 10 minutes or until it is opened again. \(terms.tap) \(startCasting) when you want to cast again."
        )
    }
    /// 表单的标题：每台车机各记各的，填的是哪一台写在标题上。
    public func wifiTitle(for receiver: String) -> String {
        pick("“\(receiver)”的热点", "Hotspot for “\(receiver)”")
    }
    public var wifiClear: String { pick("清除车机热点信息", "Clear Car Hotspot Details") }
    /// 清除前的确认框不显示标题，按钮就是 `wifiClear`，所以这里只说后果。
    public var wifiClearMessage: String {
        pick("已保存的车机热点名称和密码将从本机删除。", "The saved hotspot name and password will be removed from this phone.")
    }
    /// 填哪一个，两句以内直说：填错的后果现在有当场的原因和按钮，密码存在哪不再写。
    /// 不必是手机此刻连着的；车机热点是实车上打通的那条路，手机的个人热点不提。
    public var wifiFooter: String {
        pick(
            "请填写此车机热点的名称和密码，可在车机的热点设置中查看。名称须与手机「设置 › 无线局域网」中显示的完全一致。",
            "Enter the name and password of this car’s hotspot, shown in the car’s hotspot settings. The name must match the phone’s Settings › Wi‑Fi exactly."
        )
    }
    /// 显示 / 隐藏正在填的密码（车机热点的密码是随机串）；存着的密码从不显示。
    public var wifiShowPassword: String { pick("显示密码", "Show Password") }
    public var wifiHidePassword: String { pick("隐藏密码", "Hide Password") }
    public func wifiProblem(_ problem: WiFiProblem) -> String {
        switch problem {
        case .nameTooLong:
            return pick("名称过长：热点名称不超过 32 个字节。", "The name is too long. Hotspot names are at most 32 bytes.")
        case .passwordTooShort:
            return pick(
                "密码至少 8 位；无密码的网络请留空。",
                "The password needs at least 8 characters. Leave it empty for an open network.")
        case .passwordTooLong: return pick("密码不超过 63 位。", "The password can have at most 63 characters.")
        case .invalidCharacter:
            return pick("名称或密码中含有无法使用的字符。", "The name or password contains a character that can’t be used.")
        case .saveFailed: return pick("未能保存，请重试。", "Couldn’t save. Try again.")
        case .smartPunctuation:
            return pick(
                "名称中含有弯引号或长破折号，请确认与「设置 › 无线局域网」中显示的完全一致。",
                "The name contains curly quotes or a long dash. Make sure it matches Settings › Wi‑Fi exactly."
            )
        case .edgeWhitespace:
            return pick(
                "名称的开头或末尾有空格，请确认与「设置 › 无线局域网」中显示的完全一致。",
                "The name starts or ends with a space. Make sure it matches Settings › Wi‑Fi exactly."
            )
        case .noPassword:
            return pick(
                "未填写密码，将按无密码网络保存。车机热点通常设有密码；密码有误时手机会断开 Wi‑Fi，投屏无法开始。",
                "No password entered, so this is saved as an open network. A car’s hotspot usually has a password. With a wrong password the phone drops its Wi‑Fi and casting can’t start."
            )
        }
    }

    // MARK: 配件证书

    // 叫法和动词只在 `terms` 里各写一次，下面每一句都拿它们拼（`CastCopyTests` 钉着：别处不许再写出这两个词）。
    // 界面上只说有没有、哪天到哪天，不出现证书里的任何内容。

    /// 设置里那一组的标题、那一行的标题，「关于」里那一行的标题。
    public var certificateTitle: String { terms.certificateTitle }
    public var certificateImport: String {
        pick("\(terms.importing)\(terms.certificate)", "Import \(terms.certificateTitle)")
    }
    public var certificateReplace: String {
        pick("更换\(terms.certificate)", "Replace \(terms.certificateTitle)")
    }
    public var certificateRemove: String {
        pick("移除\(terms.certificate)", "Remove \(terms.certificateTitle)")
    }
    /// 状态那一行右边的值。
    public var certificateBundled: String { pick("内置", "Built In") }
    public var certificateImported: String { pick("已\(terms.importing)", "Imported") }
    public var certificateNotImported: String { pick("未\(terms.importing)", "Not Imported") }
    /// 过期的照样能导入、照样拿去用（手机认不认过期的不知道，拦错了用户没有别的路），状态上直说。
    public var certificateExpired: String { pick("已过期", "Expired") }
    public var certificateNotYetValid: String { pick("尚未生效", "Not Yet Valid") }
    /// 存着的那一套这一刻读不出：不是没有，不叫用户重新导入。
    public var certificateUnreadable: String { pick("暂时无法读取", "Can’t Be Read Now") }
    /// 状态那一行下面：证书上的日期。过期的也是这一句（右边的值写着「已过期」）。
    public func certificateValidUntil(_ date: String) -> String {
        pick("有效期至 \(date)", "Valid until \(date)")
    }
    public func certificateValidFrom(_ date: String) -> String {
        pick("\(date)起生效", "Valid from \(date)")
    }
    /// 证书上的日期，写到天。
    public func certificateDate(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let month = c.month ?? 1
        return pick(
            "\(c.year ?? 0)年\(month)月\(c.day ?? 0)日",
            "\(months[(month - 1) % 12]) \(c.day ?? 0), \(c.year ?? 0)")
    }
    public func certificatePart(_ part: AccessoryIdentityPart) -> String {
        switch part {
        case .certificateChain: return pick("证书链", "certificate chain")
        case .privateKey: return pick("私钥", "private key")
        }
    }
    /// 选好的文件交出去、还没答的那一段（读文件可能要现去云盘下载）：说一句，这段工夫按钮点不了。
    public var certificateReading: String { pick("正在读取所选文件", "Reading the selected files") }
    /// 一个个选的时候：已经选了哪几样、还差哪几样。两样都选了就不出这一句（当场校验、存）。
    public func certificateChosen(_ chosen: [AccessoryIdentityPart], lacking: [AccessoryIdentityPart])
        -> String
    {
        let names = { (parts: [AccessoryIdentityPart]) in
            parts.map(self.certificatePart).joined(separator: self.pick("、", ", "))
        }
        return pick(
            "已选择：\(names(chosen))；尚缺：\(names(lacking))",
            "Selected: \(names(chosen)). Still needed: \(names(lacking)).")
    }
    /// 首页顶上那一组（没有证书时什么都投不了，先说这个）。
    public var certificateMissingTitle: String {
        pick("尚未\(terms.importing)\(terms.certificate)", "No \(terms.certificateTitle) Imported")
    }
    public var certificateMissingBody: String {
        pick("\(terms.importing)后才能投屏。", "Casting needs an \(terms.certificate).")
    }
    public var certificateUnreadableTitle: String {
        pick("暂时无法读取\(terms.certificate)", "The \(terms.certificateTitle) Can’t Be Read Now")
    }
    public var certificateUnreadableBody: String { pick("请解锁手机后重试。", "Unlock the phone, then try again.") }

    // 投屏因为证书没成时，那一行和详情里的建议按证书此刻的情形换，按钮换成去换证书（`CastPresentation.certificateFix`）。

    /// 状态写着「已导入」，可投的时候拿不出来（存着的那一套读出来不是我们写的样子、系统不认那把私钥）。
    public var certificateReimportAdvice: String {
        pick("请重新\(terms.importing)\(terms.certificate)。", "Import the \(terms.certificate) again.")
    }
    /// 没有。少见：这时首页本来就只有导入那一组。
    public var certificateImportAdvice: String {
        pick("请\(terms.importing)\(terms.certificate)。", "Import an \(terms.certificate).")
    }
    /// 手机没接受，证书上的日期已经过了。
    public var certificateExpiredAdvice: String {
        pick("\(terms.certificateTitle)已过期，请更换。", "The \(terms.certificate) has expired. Replace it.")
    }
    /// 没有证书、又没有导入的口子（安装包里带着的那一份用不了：这种包不看导入的那一套）：首页那一组的标题。
    /// 下面那一句是投屏因为没有证书失败时的建议（`reasonSuggestion(.identityMissing)`）。
    public var certificateUnavailableTitle: String {
        pick("缺少可用的\(terms.certificate)", "No \(terms.certificateTitle) Available")
    }
    /// 同一种情形，「关于」那一行右边的值。
    public var certificateUnavailable: String { pick("不可用", "Unavailable") }
    /// 几句接成一段：中文直接接，英文句子之间空一格。
    func sentences(_ parts: String...) -> String { parts.joined(separator: pick("", " ")) }
    /// 导入时要选什么：两个文件，或者装着这两个文件的压缩包。设置里那一组的页脚、首页那一组下面的小字是同一句——
    /// 首页的按钮直接打开文件选择，从那里进去的人也要先知道选什么。
    public var certificateWhatToChoose: String {
        pick(
            "请选择\(terms.certificate)的证书链和私钥两个文件，或包含两者的 zip、tar 压缩包。",
            "Choose the \(terms.certificate)’s chain and private key, or a zip or tar archive that contains both."
        )
    }
    var certificateStaysOnPhone: String { pick("证书仅保存在本机。", "The certificate stays on this phone.") }
    /// 设置里那一组的页脚，没导入时：为什么要导入、要选什么、存在哪。
    public var certificateMissingFooter: String {
        sentences(
            pick(
                "此版本未包含\(terms.certificate)，\(terms.importing)后才能投屏。",
                "This version doesn’t include an \(terms.certificate). Casting needs one."),
            certificateWhatToChoose, certificateStaysOnPhone)
    }
    /// 设置里那一组的页脚，已导入时。
    public var certificateImportedFooter: String {
        sentences(
            certificateStaysOnPhone,
            pick(
                "更换手机或重新安装后，可能需重新\(terms.importing)。",
                "After changing phones or reinstalling, it may have to be imported again."))
    }
    /// 投着的时候更换、移除：正在投的这一次照旧用它开头拿到的那一套。
    public var certificateNextCast: String {
        pick("更换或移除后，下次投屏时生效。", "Replacing or removing it takes effect at the next cast.")
    }
    public var certificateRemoveMessage: String {
        pick("移除后无法投屏，需重新\(terms.importing)。", "Casting won’t work until one is imported again.")
    }
    /// 导入没成：哪里不对、能怎么办，一种一句。不写文件名，不写证书里的内容。
    public func certificateProblem(_ problem: AccessoryIdentityImportProblem) -> String {
        switch problem {
        case .nothingRecognized:
            return pick(
                "所选文件中未找到\(terms.certificate)，请重新选择。",
                "No \(terms.certificate) was found in the selected files. Choose again.")
        case .filesUnreadable:
            return pick(
                "无法读取所选文件，请确认文件已下载到本机后重新选择。",
                "The selected files can’t be read. Make sure they are downloaded to this phone and choose again."
            )
        case .tooManyFiles:
            return pick(
                "所选文件过多，请只选择证书链和私钥两个文件，或一个压缩包。",
                "Too many files were selected. Choose only the certificate chain and the private key, or one archive."
            )
        case .unsupportedPrivateKey:
            return pick(
                "不支持此格式的私钥，请转换为 X9.63 格式（97 字节）后重新选择。",
                "This private key format isn’t supported. Convert it to X9.63 (97 bytes) and choose again.")
        case .certificateUnreadable:
            return pick(
                "无法读取证书链，请确认文件完整后重新选择。",
                "The certificate chain can’t be read. Check that the file is complete and choose again.")
        case .privateKeyUnreadable:
            return pick(
                "无法读取私钥，请确认文件完整后重新选择。",
                "The private key can’t be read. Check that the file is complete and choose again.")
        case .mismatch:
            return pick(
                "证书链与私钥不匹配，请确认两者属于同一套。",
                "The certificate chain and the private key don’t match. Make sure they belong together.")
        case .multipleIdentities:
            return pick(
                "所选文件中有多套\(terms.certificate)，请只选择一套。",
                "The selected files contain more than one \(terms.certificate). Choose only one.")
        case .multipleIdentitiesInArchive:
            return pick(
                "压缩包中有多套\(terms.certificate)，请只保留一套。",
                "The archive contains more than one \(terms.certificate). Keep only one in it.")
        case .archiveTooLarge:
            return pick(
                "压缩包过大，请只放入证书链和私钥。",
                "The archive is too large. Put only the certificate chain and the private key in it.")
        case .archiveUnreadable:
            return pick(
                "无法读取压缩包，请确认文件完整，或直接选择证书链和私钥。",
                "The archive can’t be read. Check that it is complete, or choose the certificate chain and the private key directly."
            )
        case .archiveEncrypted:
            return pick(
                "不支持带密码的压缩包，请去除密码后重新选择。",
                "Password-protected archives aren’t supported. Remove the password and choose again.")
        case .archiveUnsupported:
            return pick("不支持此压缩格式，请使用 zip 或 tar。", "This archive format isn’t supported. Use zip or tar.")
        case .notStored:
            return pick(
                "无法保存\(terms.certificate)，请重试。", "The \(terms.certificate) couldn’t be saved. Try again.")
        case .temporarilyUnreadable:
            return pick(
                "暂时无法读取\(terms.certificate)，请解锁手机后重试。",
                "The \(terms.certificate) can’t be read right now. Unlock the phone, then try again.")
        case .notRemoved:
            return pick(
                "无法移除\(terms.certificate)，请重试。", "The \(terms.certificate) couldn’t be removed. Try again.")
        case .other:
            return pick(
                "无法\(terms.importing)\(terms.certificate)，请重试。",
                "The \(terms.certificate) couldn’t be imported. Try again.")
        }
    }

    /// 首页「投屏内容」：不止一种内容源时平级地选一种；只有一种时不画这一组。
    public var castContent: String { pick("投屏内容", "Cast Content") }
    // MARK: 设置里「实验功能」那一组

    public var experimentsSection: String { pick("实验功能", "Experimental Features") }
    /// 设置页上那一行的行尾：开了几项。一项都没开时那里不写。
    public func experimentsTurnedOn(_ count: Int) -> String {
        pick("已开启 \(count) 项", "\(count) On")
    }
    public var experimentsFooter: String {
        pick(
            "以下功能仍在测试，可能不稳定，也可能在后续版本中移除。更改过默认设置的项目会记入诊断信息。",
            "These features are still being tested. They may be unstable and may be removed in a later version. "
                + "Items changed from their defaults are noted in the diagnostics.")
    }

    /// 拨了之后什么时候算数：接在每一项的说明后面，各项不自己写。
    public func experimentEffect(_ effect: Experiment.Effect) -> String {
        switch effect {
        case .nextCast: return pick("下次投屏时生效。", "Takes effect at the next cast.")
        case .nextLaunch: return pick("重新打开 CastLink 后生效。", "Takes effect after CastLink is reopened.")
        }
    }

    /// 一项实验功能的标题（`Experiment.id`）。表里有、这里没有的是 nil——用例拦着，不许这样进主干。
    /// 标题和说明照文案规范写成书面语（不出现第三方名称，车机上的应用叫「投屏应用」）。
    public func experimentTitle(_ id: String) -> String? {
        switch id {
        case Experiments.cornerMasks: return pick("屏幕圆角遮罩", "Corner Masks")
        case Experiments.audioFeedbackV2: return pick("新的声音进度回报方式", "New Audio Progress Reporting")
        case Experiments.videoBackpressure: return pick("画面积压时暂缓取帧", "Pause Frame Requests When Backlogged")
        case Experiments.ignoreActivation: return pick("车机未激活时继续投屏", "Keep Casting to an Unactivated Car")
        case Experiments.quietWhenSilent: return pick("无声时不发送声音数据", "Send No Audio Data While Silent")
        case Experiments.siriCarMic: return pick("Siri 使用车机麦克风", "Use Car Microphone for Siri")
        default: return nil
        }
    }

    /// 一项实验功能的那一句说明：开了会怎样。
    public func experimentNote(_ id: String) -> String? {
        switch id {
        case Experiments.cornerMasks:
            return pick(
                "向手机声明车机屏幕为圆角，由系统按圆角裁剪画面，不再预留矩形安全区。",
                "Tells the phone the car’s screen has rounded corners, so the system clips the picture to them "
                    + "instead of keeping a rectangular safe area.")
        case Experiments.audioFeedbackV2:
            return pick(
                "以标准采样率和时间格式向手机回报声音播放进度，用于验证能否消除手机的音频时钟告警。",
                "Reports audio playback progress to the phone using the standard sample rate and timestamp format, "
                    + "to verify whether the phone’s audio clock warnings go away.")
        case Experiments.videoBackpressure:
            return pick(
                "发往车机的画面积压时，暂缓向手机请求新帧，以减少卡顿和发热。",
                "When video for the car backs up, new frames aren’t requested from the phone for a moment, "
                    + "to reduce stutter and heat.")
        case Experiments.ignoreActivation:
            return pick(
                "车机上的投屏应用尚未激活时，查询授权后会断开连接；开启后不因此断开。不联网，也不代为激活。",
                "A projection app on the car that isn’t activated drops the connection after checking its license. "
                    + "With this on, the connection is kept. Nothing goes online, and the car isn’t activated."
            )
        case Experiments.quietWhenSilent:
            return pick(
                "手机无声时不再向车机发送静音数据，以减少发热。重新出声时，开头可能缺失少许。",
                "While the phone is silent, no silent audio is sent to the car, to reduce heat. "
                    + "When sound resumes, its very beginning may be cut off.")
        case Experiments.siriCarMic:
            return pick(
                "将车机麦克风声音传给手机，并经车机播放 Siri 回复。车机未声明支持时仍会尝试，无声音输入时将自动停止。",
                "Send the car’s microphone to the phone and play Siri responses through the car. "
                    + "Attempts recording even when the car does not advertise a microphone, "
                    + "and stops automatically if no audio arrives.")
        default: return nil
        }
    }

    /// 某项实验功能因其他设置关闭而暂不可用时的说明。
    public func experimentDisabledNote(_ id: String) -> String? {
        switch id {
        case Experiments.siriCarMic:
            return pick("需先开启「\(sendsAudio)」。", "Turn on \(sendsAudio) first.")
        default: return nil
        }
    }

    /// 「几选一」的那一种，各档在界面上的叫法。现在没有这一种的项（双指的三档转正成一档、连开关删了）；
    /// 再加几选一的项时在这里给各档起名字。
    public func experimentOption(_ id: String, _ option: String) -> String? {
        nil
    }

    public var about: String { pick("关于", "About") }
    public var version: String { pick("版本", "Version") }
    public var license: String { pick("开源许可", "License") }
    public var sourceCode: String { pick("源代码", "Source Code") }
    public var opensInBrowserHint: String { pick("在浏览器中打开", "Opens in browser") }

    // MARK: 第一次打开

    public var onboardingPages: [Onboarding.Page] {
        if language == .chineseSimplified {
            return [
                Onboarding.Page(
                    title: "将手机画面投屏到车机", body: "CastLink 可将手机画面投屏到车机，也可通过车机浏览器观看。"),
                Onboarding.Page(
                    title: "连接车机", body: "CastLink 通过蓝牙发现车机，并自动连接车机热点。首次使用时：",
                    options: ["在车机上打开投屏应用", "打开手机蓝牙，靠近车机", "车机出现后，\(terms.tap)「\(startCasting)」"],
                    note: "无法使用蓝牙时，也可在手机的「设置 › 无线局域网」中连接车机热点。"),
                Onboarding.Page(
                    title: "允许本地网络和蓝牙", body: "CastLink 通过蓝牙发现车机，通过本地网络传输画面。系统将分别请求授权，请允许。"),
            ]
        }
        return [
            Onboarding.Page(
                title: "Cast Your iPhone to Your Car",
                body:
                    "CastLink casts your iPhone’s screen to your car’s projection app or its web browser."
            ),
            Onboarding.Page(
                title: "Connect to Your Car",
                body:
                    "CastLink finds your car over Bluetooth and joins its hotspot automatically. The first time:",
                options: [
                    "Open the projection app on the car",
                    "Turn on Bluetooth on your iPhone and stay near the car",
                    "When the car appears, tap \(startCasting)",
                ],
                note:
                    "If Bluetooth can’t be used, you can also join the car’s hotspot in Settings › Wi‑Fi on your iPhone."
            ),
            Onboarding.Page(
                title: "Allow Local Network and Bluetooth",
                body:
                    "CastLink uses Bluetooth to find your car and the local network to send video. iOS asks for each permission separately; allow both."
            ),
        ]
    }
    public var onboardingNext: String { pick("继续", "Continue") }
    public var onboardingDone: String { pick("开始搜索", "Start Searching") }
    public var onboardingSkip: String { pick("跳过", "Skip") }

    // MARK: 车机没激活、重连了几次

    /// 车机的投屏应用自己没有授权：说清是谁的授权、CastLink 办不了，怎么激活就直说用安卓手机连一次
    /// （实车上这样激活过）；不说激活了就能投，不出现第三方的名字。
    public var carNotActivatedHow: String {
        pick(
            "此授权属于车机上的投屏应用，CastLink 无法代为激活。请用已联网的安卓手机安装其配套的手机应用，向此车机投屏一次即可激活。",
            "This license belongs to the projection app on the car, and CastLink can’t activate it. Use an Android phone that’s online: install the phone app that pairs with the car’s projection app and cast to this car once to activate it."
        )
    }
    /// 失败了、那台车机又不在列表里了（车机的投屏应用退了、车熄火了），重试不了：说怎么让它回来。
    public var failedCarGone: String {
        pick(
            "车机已不在列表中。在车机上重新打开投屏应用后，车机将重新出现，可能需要一分钟。",
            "The car is no longer in the list. Reopen the projection app on the car; it comes back here, which can take up to a minute."
        )
    }
    /// 存好 Wi‑Fi 时那一台不在列表里：等它重新出现就自动开投，最多一分钟。
    public var awaitingReceiver: String { pick("正在等待车机重新出现", "Waiting for the car to reappear") }
    public var awaitingReceiverHow: String {
        pick(
            "已保存。车机重新出现后将自动开始投屏，最多等待一分钟。",
            "Saved. Casting starts automatically when the car is back in the list, for up to a minute.")
    }
    /// 密码不对而失败、存好之后在等车机重新出现的那一分钟：手机自己连不回车机热点。
    public var rejoinCarHotspot: String {
        pick(
            "手机当前未连接车机热点。请在手机「设置 › 无线局域网」中重新连接车机热点（需再次输入密码），然后返回 CastLink。",
            "The phone isn’t on the car’s hotspot now. Rejoin it in the phone’s Settings › Wi‑Fi (enter the password again), then return to CastLink."
        )
    }
    /// 一分钟没等到：之后它再出现不自动投，让用户自己点（那时那一行给「重试」）。
    public var awaitTimedOut: String { pick("车机未重新出现", "The car didn’t reappear") }
    public var awaitTimedOutHow: String {
        pick(
            "等待一分钟后，车机仍未出现。请确认手机已连接车机热点，且车机上已打开投屏应用；车机出现后\(terms.tap)「\(retry)」。",
            "Waited a minute, but the car didn’t come back to the list. Make sure the phone is on the car’s hotspot and the projection app is open on the car. When the car is back in the list, tap Try Again."
        )
    }
    // 上一次没连成、App 不等人点自己接着办的那一段（`AutoRetry`）：首页那一行和详情顶上说此刻在干什么，按钮是
    // 「停止投屏」。那一行只占一行，所以不写原因、不写第几次——原因在详情的说明里。
    /// 等着再试：还有几秒，每秒跳一下。
    public func autoRetryIn(seconds: Int) -> String {
        pick(
            "未能连接，\(seconds) 秒后自动重试",
            "Couldn’t connect. Trying again in \(seconds) " + (seconds == 1 ? "second" : "seconds"))
    }
    /// 到点了，那一台此时不在列表中：等它出现。
    public var autoRetrySearching: String {
        pick("未能连接，正在搜索车机", "Couldn’t connect. Searching for the car")
    }
    /// 自动再试过、最后还是未连成：详情的说明前面先说这一句，再说下一步可以做什么。
    public func autoRetried(times: Int) -> String {
        pick(
            "已自动重试 \(times) 次。",
            times == 1 ? "Tried again automatically once." : "Tried again automatically \(times) times.")
    }
    /// Wi‑Fi 对不上而失败、车机跟着手机掉下 Wi‑Fi 离开了列表：不是投屏应用退了，手机连回去它就回来。
    public var failedCarGoneAfterWiFi: String {
        pick(
            "车机暂时不在列表中。手机重新连接车机热点后，车机将重新出现。",
            "The car isn’t in the list for now. It comes back here once the phone rejoins the car’s hotspot."
        )
    }

    public func reconnected(_ count: Int) -> String {
        if language == .chineseSimplified { return "本次投屏已重新连接 \(count) 次" }
        return count == 1
            ? "Reconnected once during this cast" : "Reconnected \(count) times during this cast"
    }

    // MARK: 蓝牙听到的车机（首页那一组）

    /// 广播里没带名字的那一台。
    public var bluetoothCarUnnamed: String { pick("车机", "Car") }
    /// 只说搜到了。手机没连车机热点这件事不写：点「开始投屏」之后热点由蓝牙取来、由系统去连，
    /// 写出来像是要人先自己去连。
    public var bluetoothHeard: String { pick("蓝牙已发现", "Found by Bluetooth") }
    /// 上一次连车机蓝牙刚收场，这一次要等够间隔才连（对车机轻，`BluetoothCarConnector.gapBetweenAttempts`，5 秒；
    /// 有用例对着那个数）：告诉人还要等、最多等多久。
    public var bluetoothResting: String {
        pick("稍候连接车机蓝牙，最多等 7 秒", "Connecting over Bluetooth in up to 7 seconds")
    }
    /// 用户点了、蓝牙里还没听到车机：先在蓝牙里找它（`BluetoothCarConnection.Step.searching`），听到了才换成
    /// 下面那一句。车机不在跟前时一直是这一句——那时不能说「连接」。
    public var bluetoothSearching: String {
        pick("正在通过蓝牙查找车机", "Looking for the car over Bluetooth")
    }
    public var bluetoothReaching: String {
        pick("正在通过蓝牙连接车机", "Connecting to the car over Bluetooth")
    }
    public var bluetoothPairing: String {
        pick("请在车机和手机上确认配对", "Confirm pairing on the car and the phone")
    }
    public var bluetoothAsking: String { pick("正在获取车机热点", "Getting the car’s hotspot details") }
    /// 蓝牙没要到热点、说的是网络上找到的那台车机时多给的那个按钮（`BluetoothCarCard.fillsHotspotFor`；字照原型
    /// 新的连接流程那一组）。
    public var fillInHotspot: String { pick("填写热点名称和密码", "Enter Hotspot Name and Password") }
    // 上次用的那一台没找到时留着的那一组、个人热点那一句（`CastPresentation.carsAtHome`）。字照原型 `L.b.net` 原样写
    // （原型自检末尾逐句比）。手机不在它的网络上时那一组不另有句子：名字、「上次连接」、「开始投屏」。
    public var onCarHotspotButNoCar: String {
        pick("已连接车机热点，未发现车机", "On the car’s hotspot, car not found")
    }
    public var openCarAppOnCar: String { pick("请在车机上打开投屏应用。", "Open the projection app on the car.") }
    public var personalHotspotNotice: String {
        pick(
            "手机的个人热点已开启，车机可能改连手机热点而中断投屏。投屏时请关闭个人热点。",
            "The phone’s Personal Hotspot is on. The car may switch to it and interrupt casting; turn it off while casting."
        )
    }
    /// 车机答了「在办」（它在开热点）：隔一秒问一遍，一直问到整件事的 30 秒时限（`EasyConnBluetooth.groupingWithin`，
    /// 数钉在 `BluetoothProbeWithCarTests`）。换这一句是让人看得出在等车机、最多等多久。
    public var bluetoothWaitingForHotspot: String {
        pick("车机正在准备热点，最多等 30 秒", "The car is preparing its hotspot (up to 30 seconds)")
    }
    /// 拿到车机热点之后、手机正在连它的那一段（之后是一次平常的投屏在说话，见 `CastPresentation.status(of:viewers:)`）。
    public var bluetoothJoining: String { pick("正在连接车机热点", "Joining the car’s hotspot") }
    /// 等手机连上车机热点的那一段，首页那一行：已经等了几秒 / 最多等几秒（上限跟着控制器真的那个数走）。
    public func bluetoothJoining(waited seconds: Int, of limit: Int) -> String {
        pick("正在连接车机热点（\(seconds) / \(limit) 秒）", "Joining the car’s hotspot (\(seconds) of \(limit) s)")
    }
    /// 同一段，详情里的说明、首页那一组下面的那一句。
    public func bluetoothJoiningDetail(upTo limit: Int) -> String {
        pick(
            "手机正在连接车机热点，最长需 \(limit) 秒；连接后将自动开始投屏，请稍候无需操作。",
            "The phone is joining the car’s hotspot, which can take up to \(limit) seconds. "
                + "Casting starts automatically once it’s connected. Please wait; no action is needed.")
    }
    public var bluetoothJoiningDetail: String {
        pick(
            "手机正在连接车机热点，连接后将自动开始投屏。",
            "The phone is joining the car’s hotspot. Casting starts automatically once it’s connected.")
    }
    public var bluetoothPairingFailed: String {
        pick("蓝牙配对未完成", "Bluetooth pairing wasn’t completed")
    }
    public var bluetoothFailed: String {
        pick("未能通过蓝牙获取车机热点", "Couldn’t get its hotspot over Bluetooth")
    }
    /// 那一行的话（`bluetoothFailed` 这一类，行里不带句号）放进成段的说明里时，作一整句。
    public func asSentence(_ line: String) -> String { pick("\(line)。", "\(line).") }
    /// 那一组下面，只在「听到、还没点」时有。请车机准备热点时会断开车机当前连接的外部 Wi‑Fi：界面上不写，写在
    /// 文档里。不提配对：经蓝牙取热点多数时候连上就通，没有等人点「配对」的那一段，写了会让人等一个不出现的提示；
    /// 车机真要求配对时那一行当场会说（`bluetoothPairing`）。
    public var bluetoothFooter: String {
        pick(
            "开始投屏后，将通过蓝牙获取车机热点并连接。",
            "Casting starts by getting the car’s hotspot over Bluetooth and joining it."
        )
    }
    /// 没成之后那一组下面，车机这一回哪里都没露面的（没在网络上找到、蓝牙里也没听到）：不提热点。
    public var carNotFoundAdvice: String {
        pick("请确认车机已开机并在附近。", "Make sure the car is switched on and nearby.")
    }
    /// 说了「未找到车机」之后蓝牙听到了车机：那一组下面不再说它可能不在附近——它就在跟前，再试就行。
    public var carHeardAfterNotFound: String {
        pick("已通过蓝牙发现车机，请重试。", "The car has been found over Bluetooth. Try again.")
    }
    /// 没成之后那一组下面：退回手动连。
    public var bluetoothManualAdvice: String {
        pick(
            "请在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。",
            "Join the car’s hotspot in the phone’s Settings › Wi‑Fi; the car then shows up here.")
    }
    /// 配对没完成的那一种：先说再试一次时选「配对」，再说另一条路——手动连。第二句写成「也可…」：两句连着读，
    /// 不该像两步都要做。
    public var bluetoothPairAgainAdvice: String {
        sentences(
            pick("请重试，并在车机和手机上选择「配对」。", "Try again and choose Pair on the car and the phone."),
            bluetoothOrJoinManuallyToSeeTheCar)
    }
    /// 点了之后蓝牙里听满了一段、从头到尾没听到车机（`BluetoothCarConnection.Failure.carNotHeard`）：车机不在跟前，
    /// 或者它的投屏应用没开着。不说「未能获取车机热点」——根本没碰到车机。
    public var bluetoothCarNotHeard: String {
        pick("未通过蓝牙发现车机", "The car wasn’t found over Bluetooth")
    }
    /// 同上，那一组下面：先说怎么让车机在蓝牙里露面，再说另一条路——手动连。
    public var bluetoothCarNotHeardAdvice: String {
        sentences(
            pick(
                "请靠近车机，在车机上打开投屏应用并停留在其界面，然后重试。",
                "Stay near the car, open the projection app on the car and keep it on screen, then try again."
            ),
            bluetoothOrJoinManuallyToSeeTheCar)
    }
    private var bluetoothOrJoinManuallyToSeeTheCar: String {
        pick(
            "也可在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。",
            "Or join the car’s hotspot in the phone’s Settings › Wi‑Fi; the car then shows up here.")
    }

    /// 蓝牙听了一阵没听到车机、首页一台车机都没找到时，「正在搜索车机」下面那一句（`bluetoothNotHeardAdvice`）：
    /// 先说没发现，再说在车机上做什么，末了是另一条路——手动连。车机一露面那一组自己会出来，
    /// 不用再叫人做什么。不写车机多久后停止蓝牙广播。
    public var bluetoothNotHeardAdvice: String {
        sentences(
            pick("未通过蓝牙发现车机。", "The car wasn’t found over Bluetooth."),
            pick(
                "请在车机上打开投屏应用，并停留在其界面。",
                "Open the projection app on the car and keep it on screen."),
            bluetoothOrJoinManually)
    }
    private var bluetoothOrJoinManually: String {
        pick(
            "也可在手机的「设置 › 无线局域网」中连接车机热点。",
            "Or join the car’s hotspot in the phone’s Settings › Wi‑Fi.")
    }

    // MARK: 从蓝牙那一组开的投屏没成

    /// 等手机连上车机刚给的热点、到点了也没连上（`phoneHasNoLocalNetwork`）。平常那一句「手机无可用的 Wi‑Fi 或热点
    /// 网络」在这里不对：手机这时多半好好地连着别的 Wi‑Fi。英文不写 its hotspot——主语是手机，会读成手机自己的热点。
    public var bluetoothDidNotJoin: String {
        pick("手机未能连接车机热点。", "The phone didn’t join the car’s hotspot.")
    }
    /// 手机连上了车机热点，在上面没找到车机（`receiverUnreachable`）：车机上的投屏应用没起来。首页那一行只有一行，
    /// 「手机已连接车机热点」放在建议的头一句里。
    public var bluetoothCarAppNotFound: String {
        pick("未找到车机上的投屏应用。", "The car’s projection app wasn’t found.")
    }
    /// 上一句的建议。平常那一句「请确认手机已连接车机热点」在这里指错了方向。
    public var bluetoothCarAppNotFoundHow: String {
        pick(
            "手机已连接车机热点。请在车机上打开投屏应用，然后重试。",
            "The phone is on the car’s hotspot. Open the projection app on the car, then try again.")
    }
    /// 同一种收场、而这一次的热点是车机刚在蓝牙里给的：它的投屏应用开着（刚答过），只是网络上找不到它——再叫人
    /// 「打开」是空话，叫他退出重开。不说应用出了什么事（不知道）。
    public var bluetoothCarAppRestartHow: String {
        pick(
            "手机已连接车机热点。请在车机上退出并重新打开投屏应用，然后重试。",
            "The phone is on the car’s hotspot. Close and reopen the projection app on the car, then try again."
        )
    }

    /// 原因的说法，分这一次是不是从「蓝牙听到车机」那一组开的（`overBluetooth`）或浏览器模式（`forBrowser`）。
    /// `networkName` 仅在界面当场画浏览器模式「未能连接」时传入，绝不进失败对象、诊断或投屏记录。
    public func reasonMessage(
        _ reason: CastFailure.Reason, overBluetooth: Bool = false, forBrowser: Bool = false,
        networkName: String? = nil
    ) -> String {
        if overBluetooth {
            switch reason {
            case .phoneHasNoLocalNetwork: return bluetoothDidNotJoin
            case .receiverUnreachable: return bluetoothCarAppNotFound
            default: return reasonMessage(reason)
            }
        }
        guard forBrowser else { return reasonMessage(reason) }
        switch reason {
        case .wifiCredentialsFailed:
            return browserWiFiCredentialsFailedTitle(networkName)
        case .wifiNameMismatch:
            return browserWiFiNameMismatchTitle
        default:
            return reasonMessage(reason)
        }
    }

    /// 原因对应的建议，同上。车机模式下所有句子一字不变；浏览器模式下会出现的几项换为「投屏 Wi‑Fi」。
    /// - Parameter carJustAnswered: 这一次带去的热点是车机刚在蓝牙里给的（`SessionEnding.hotspotCameOverBluetooth`）。
    public func reasonSuggestion(
        _ reason: CastFailure.Reason, overBluetooth: Bool = false, forBrowser: Bool = false,
        carJustAnswered: Bool = false
    ) -> String {
        if overBluetooth, reason == .receiverUnreachable {
            return carJustAnswered ? bluetoothCarAppRestartHow : bluetoothCarAppNotFoundHow
        }
        guard forBrowser else { return reasonSuggestion(reason) }
        switch reason {
        case .wifiCredentialsFailed: return browserWiFiCredentialsFailedSuggestion
        case .wifiNameMismatch: return browserWiFiNameMismatchSuggestion
        case .phoneDidNotConnect: return browserPhoneDidNotConnectSuggestion
        case .phoneDidNotConnectOnHotspot: return browserPhoneDidNotConnectOnHotspotSuggestion
        case .phoneHasNoLocalNetwork: return browserPhoneHasNoLocalNetworkSuggestion
        default: return reasonSuggestion(reason)
        }
    }

    // MARK: 浏览器模式「投屏 Wi‑Fi」

    /// 清理网络名中的换行与控制字符（与展示车机名同规矩）。
    public static func cleanWiFiName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let scalars = raw.unicodeScalars.map { scalar -> UnicodeScalar in
            scalar.properties.generalCategory == .control ? " " : scalar
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    public var browserWiFi: String { pick("投屏 Wi‑Fi", "Casting Wi‑Fi") }
    public var browserSetWiFi: String { pick("设置投屏 Wi‑Fi", "Set Up Casting Wi‑Fi") }
    public var browserChangeWiFi: String { pick("修改投屏 Wi‑Fi", "Change Casting Wi‑Fi") }
    public var browserWiFiNeeded: String { pick("尚未设置投屏 Wi‑Fi", "Casting Wi‑Fi not set up") }
    public var browserWiFiClear: String { pick("清除投屏 Wi‑Fi 信息", "Clear Casting Wi‑Fi Details") }
    public var browserWiFiClearMessage: String {
        pick(
            "已保存的 Wi‑Fi 名称和密码将从本机删除。",
            "The saved Wi‑Fi name and password will be removed from this phone.")
    }
    public var browserWiFiPasswordPlaceholder: String { pick("此 Wi‑Fi 的密码", "This Wi‑Fi’s password") }
    public var browserWiFiFooter: String {
        pick(
            "请填写投屏时手机连接的 Wi‑Fi 的名称和密码，名称须与手机「设置 › 无线局域网」中显示的完全一致。手动开始投屏时，如手机未连接该 Wi‑Fi，系统将自动切换。",
            "Enter the name and password of the Wi‑Fi the phone uses while casting. The name must match the phone’s Settings › Wi‑Fi exactly. When casting is started manually, the phone switches to this Wi‑Fi if it isn’t already on it."
        )
    }

    public func browserWiFiProblem(_ problem: WiFiProblem) -> String {
        switch problem {
        case .nameTooLong:
            return pick(
                "名称过长：Wi‑Fi 名称不超过 32 个字节。",
                "The name is too long. Wi‑Fi names are at most 32 bytes.")
        case .noPassword:
            return pick(
                "未填写密码，将按无密码网络保存。密码有误时手机会断开 Wi‑Fi，投屏无法开始。",
                "No password entered, so this is saved as an open network. With a wrong password the phone drops its Wi‑Fi and casting can’t start."
            )
        default:
            return wifiProblem(problem)
        }
    }

    public func statusSwitchingWiFi(_ networkName: String?) -> String {
        if let clean = Self.cleanWiFiName(networkName) {
            return pick("正在连接“\(clean)”", "Joining “\(clean)”")
        }
        return pick("正在连接投屏 Wi‑Fi", "Joining the casting Wi‑Fi")
    }

    public var detailSwitchingWiFi: String {
        pick(
            "手机正在连接此 Wi‑Fi，最多等 30 秒；连接后将自动开始投屏。",
            "The phone is joining this Wi‑Fi (up to 30 seconds). Casting starts automatically once it’s connected."
        )
    }

    public func browserWiFiCredentialsFailedTitle(_ networkName: String?) -> String {
        if let clean = Self.cleanWiFiName(networkName) {
            return pick("未能连接“\(clean)”。", "Couldn’t join “\(clean)”.")
        }
        return pick("手机未能连接保存的投屏 Wi‑Fi。", "The phone couldn’t join the saved casting Wi‑Fi.")
    }

    public var browserWiFiCredentialsFailedSuggestion: String {
        pick(
            "请核对此处保存的 Wi‑Fi 名称和密码，并确认该 Wi‑Fi 在附近，然后重试。",
            "Verify the Wi‑Fi name and password saved here, make sure the network is in range, then try again."
        )
    }

    public var browserWiFiNameMismatchTitle: String {
        pick("投屏 Wi‑Fi 与当前网络不一致。", "The casting Wi‑Fi doesn’t match the current network.")
    }

    public var browserWiFiNameMismatchSuggestion: String {
        pick(
            "自动连接不会切换 Wi‑Fi。请手动开始投屏，或修改此处保存的投屏 Wi‑Fi。",
            "Automatic connection doesn’t switch Wi‑Fi. Start casting manually, or change the casting Wi‑Fi saved here."
        )
    }

    public var browserAutoConnectHeldWiFiNameMismatch: String {
        pick(
            "投屏 Wi‑Fi 不一致，未自动连接",
            "Casting Wi‑Fi didn’t match, so it didn’t connect automatically")
    }

    public func autoConnectHeld(_ why: AutoConnectHoldOffs.Why, forBrowser: Bool) -> String {
        if forBrowser, why == .wifiNameMismatch { return browserAutoConnectHeldWiFiNameMismatch }
        return autoConnectHeld(why)
    }

    public var browserPhoneDidNotConnectSuggestion: String {
        pick(
            "可尝试：填写投屏 Wi‑Fi 的名称和密码；仍无法连接时，关闭手机 Wi‑Fi 后重新打开，并确认 Siri 已开启。",
            "Things to try: enter the name and password of the casting Wi‑Fi. If it still doesn’t connect, turn the phone’s Wi‑Fi off and on, and make sure Siri is on."
        )
    }

    public var browserPhoneDidNotConnectOnHotspotSuggestion: String {
        pick(
            "车载界面尚未通过此方式连接成功。请改为手机连接 Wi‑Fi，并填写该投屏 Wi‑Fi 的名称和密码。",
            "This way of connecting hasn’t worked yet. Connect the phone to Wi‑Fi instead, and enter that casting Wi‑Fi’s name and password."
        )
    }

    public var browserPhoneHasNoLocalNetworkSuggestion: String {
        pick(
            "请将手机连接到 Wi‑Fi，或核对保存的投屏 Wi‑Fi 后重试。",
            "Connect the phone to Wi‑Fi, or verify the saved casting Wi‑Fi, then try again.")
    }

    // MARK: 首页与详情

    public var cardSearching: String { pick("正在搜索车机", "Searching for cars") }
    public var cardDetails: String { pick("查看详情", "Details") }
    /// 首页那一行按钮给旁白念的：好几台车机时每组的按钮字都一样，要说出是哪一台。
    public func action(_ action: String, on car: String) -> String {
        pick("\(action)：\(car)", "\(action): \(car)")
    }
    public var sessionDetails: String { pick("详细信息", "Details") }
    /// 车机详情里二级「连接诊断」的入口名与页面标题：收起连接过程、实时吞吐图与日志。
    public var connectionDiagnostics: String { pick("连接诊断", "Connection Diagnostics") }
    func diagnosticsStagesNormal(_ count: Int) -> String {
        pick("\(count) 步正常", count == 1 ? "1 step OK" : "\(count) steps OK")
    }
    func diagnosticsStagesReached(_ done: Int, of total: Int) -> String {
        pick("完成 \(done)/\(total) 步", "\(done)/\(total) steps done")
    }
    /// 四段连接过程全绿但整次投屏失败收场时的页脚说明：明确四段只管手机侧启动过程。
    public var historyStagesScopeFooter: String {
        pick(
            "以上四段仅记录手机侧车载界面的启动过程；本次投屏失败发生在与车机连接或后续传输阶段。",
            "These four stages record only the startup of the in-car interface on the phone. This cast failed while connecting to the car or later during streaming."
        )
    }

    // MARK: 投屏记录（设置 › 诊断信息）

    public var recentCasts: String { pick("投屏记录", "Cast History") }
    public var noRecentCasts: String { pick("暂无投屏记录", "No Casts Yet") }
    public var recentCastsFooter: String {
        pick(
            "逐次列出每次投屏到达的步骤，用于排查问题。仅在本机查看，不会上传。",
            "Shows how far each cast got, to help with troubleshooting. Viewed on this phone only; nothing is uploaded."
        )
    }
    public var inCarSteps: String { pick("车载界面的步骤", "In-Car Interface Steps") }
    /// 精简的进度：四段的名字，次序同 `CastHistoryDetail.stages`。
    public var historyStages: String { pick("连接过程", "Connection") }
    func historyStage(_ index: Int) -> String {
        switch index {
        case 0: return pick("准备连接", "Preparation")
        case 1: return pick("手机连接", "Phone Connection")
        case 2: return pick("配对验证", "Pairing and Verification")
        default: return pick("传输画面", "Picture")
        }
    }
    public var inProgress: String { pick("进行中", "In progress") }
    /// 连接过程每一段左边的标记（打勾、叉）旁白不念，换成这两个词。
    public var stageDone: String { pick("完成", "Done") }
    public var stageFailed: String { pick("失败", "Failed") }
    /// 点开看详细的真实日志。
    /// 「详情」「投屏记录」里那一行：点进去是单独一页列这一遍的每一条记录，不在原页面就地展开。
    public var viewLog: String { pick("查看日志", "View Log") }
    /// 那一页的标题。
    public var logTitle: String { pick("日志", "Log") }
    public var notReached: String { pick("未到达", "Not reached") }
    public var notRecorded: String { pick("未记录", "Not recorded") }
    public var historyCasting: String { pick("投屏", "Casting") }
    public var copyRawRecords: String { pick("复制本次原始记录", "Copy Raw Records") }
    public var rawRecordsFooter: String {
        pick(
            "原始记录包含本次投屏各步骤的技术参数，不包含画面内容、证书和密钥。",
            "Raw records contain the technical details of each step of this cast, without picture content, certificates, or keys."
        )
    }
    /// 记录里按名字写的失败原因（`"\(reason)"`）认回来。
    static func failureReason(named name: String) -> CastFailure.Reason? {
        failureReasons.first { "\($0)" == name }
    }
    func stoppedAt(_ step: String) -> String { pick("中止于：\(step)", "Stopped at: \(step)") }
    var historyInProgress: String { pick("正在投屏", "In progress") }
    var historyNotEnded: String { pick("未正常结束", "Didn’t end normally") }
    /// 下一次启动认出了当时在前台还是后台（`app.previous_exit`）：在后台没了的多半是被系统收掉，在前台没了的多半是
    /// 闪退或者被划掉——分不出是哪一种，所以只说在哪，不说「崩溃」。
    func historyNotEnded(state: String?) -> String {
        switch state {
        case "foreground": return pick("未正常结束（当时在前台）", "Didn’t end normally (app was in the foreground)")
        case "background": return pick("未正常结束（当时在后台）", "Didn’t end normally (app was in the background)")
        default: return historyNotEnded
        }
    }
    var historyFirstSound: String { pick("第一段声音", "First audio") }
    var historyEnded: String { pick("结束", "Ended") }
    var historyFrames: String { pick("画面帧数", "Frames") }
    var historyContent: String { castContent }
    var historyFirstPicture: String { historyStepTitle(.firstPicture) }
    func historyDuration(_ seconds: Int) -> String {
        let minutes = seconds / 60
        let rest = seconds % 60
        if minutes == 0 { return pick("\(rest) 秒", "\(rest) s") }
        return pick("\(minutes) 分 \(rest) 秒", "\(minutes) min \(rest) s")
    }
    func historyAfter(_ seconds: TimeInterval) -> String {
        let text = String(format: "%.1f", seconds)
        return pick("+\(text) 秒", "+\(text) s")
    }
    func historyEnding(_ cause: String) -> String {
        guard cause == "formatChanged" else { return endingText(cause) }
        return pick("车机更改了画面布局，已重新开始", "The car changed its layout; started again")
    }
    /// 「请求手机连接」那一步发没发保存的车机热点名称和密码。
    var historyWiFiSent: String { pick("已发送热点", "Hotspot sent") }
    var historyOpenWiFiSent: String { pick("已发送热点（无密码）", "Open hotspot sent") }
    var historyWiFiNotSent: String { pick("未发送热点", "No hotspot sent") }
    /// 「手机连接」之前 App 让手机重新连了一次 Wi‑Fi（`carplay.iap2.reassociate step=rejoin`）：不说的话，等了五六秒看着像慢。
    var historyRejoinedWiFi: String { pick("已重新连接 Wi‑Fi 一次", "Wi‑Fi reconnected once") }
    /// 出过画面之后车载界面断开、源再请手机的次数（`carplay.iap2.reconnect_started`）。
    var historyInCarDropped: String { pick("车载界面断开", "In-car interface dropped") }
    /// 出过画面之后手机没了本地网络（Wi‑Fi、热点）、停下来等网络的次数（`link.waiting`）。断得短、连通性监听
    /// 去抖期间就回来了的不在里面；开头还没网络、等来了的那一次也不算。
    var historyNetworkDropped: String { pick("网络断开", "Network dropped") }
    var historyPictureBehind: String { pick("画面滞后", "Picture fell behind") }
    func historyNetwork(_ kind: String) -> String {
        switch kind {
        case "wifi": return "Wi‑Fi"
        case "hotspot": return pick("个人热点", "Personal Hotspot")
        default: return pick("其他网络", "Other network")
        }
    }
    /// 当天的只写时刻；别的天写上日期。
    func historyTime(_ date: Date, now: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        guard !calendar.isDate(date, inSameDayAs: now) else { return time }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let month = c.month ?? 1
        return pick("\(month)月\(c.day ?? 0)日 \(time)", "\(months[(month - 1) % 12]) \(c.day ?? 0), \(time)")
    }
    /// 车载界面这一路的步骤名（照连接过程的先后，并成 16 步）。不写协议名。
    func historyStepTitle(_ step: InCarStep) -> String {
        switch step {
        case .certificate:
            return pick(
                terms.certificateTitle,
                terms.certificate.prefix(1).uppercased() + terms.certificate.dropFirst())
        case .address: return pick("本机地址", "Phone address")
        case .listening: return pick("本机端口", "Local ports")
        case .advertised: return pick("广播", "Announcement")
        case .accessoryService: return pick("系统配件服务", "System accessory service")
        case .link: return pick("配件链路", "Accessory link")
        case .authentication: return pick("配件认证", "Accessory authentication")
        case .identification: return pick("配件识别", "Accessory identification")
        case .ready: return pick("手机车载界面就绪", "Phone ready for the in-car interface")
        case .requested: return pick("请求手机连接", "Asked the phone to connect")
        case .control: return pick("控制连接", "Control connection")
        case .verified: return pick("配对与验证", "Pairing and verification")
        case .eventChannel: return pick("事件通道", "Event channel")
        case .streams: return pick("请求画面和声音", "Picture and sound requested")
        case .video: return pick("画面连接", "Picture connection")
        case .firstPicture: return pick("第一帧画面", "First picture")
        }
    }

    /// 这一步过不去、出了状况时的一句人话。
    func historyStepFailed(_ step: InCarStep) -> String {
        switch step {
        case .certificate:
            return pick("\(terms.certificateTitle)不可用", "The \(terms.certificate) can’t be used")
        case .address: return pick("手机无可用的本地网络地址", "The phone has no usable local network address")
        case .listening: return pick("本机端口不可用", "A local port couldn’t be opened")
        case .advertised: return pick("广播未发出", "The announcement wasn’t sent")
        case .accessoryService: return pick("系统未提供配件连接", "iOS didn’t open the accessory connection")
        case .link: return pick("配件链路未建立", "The accessory link didn’t come up")
        case .authentication: return pick("配件认证未通过", "Accessory authentication didn’t pass")
        case .identification: return pick("手机未接受配件信息", "The phone didn’t accept the accessory details")
        case .ready: return pick("手机车载界面未就绪", "The phone didn’t get the in-car interface ready")
        case .requested: return pick("手机未响应连接请求", "The phone didn’t answer the request to connect")
        case .control: return pick("手机未发起连接", "The phone didn’t connect")
        case .verified: return pick("配对或验证未通过", "Pairing or verification didn’t pass")
        case .eventChannel: return pick("事件通道未打开", "The event channel didn’t open")
        case .streams: return pick("手机未请求画面和声音", "The phone didn’t ask for picture and sound")
        case .video: return pick("画面连接未建立", "The picture connection didn’t come up")
        case .firstPicture: return pick("未收到画面", "No picture arrived")
        }
    }

    private func endingText(_ raw: String) -> String {
        switch raw {
        case "stoppedInApp": return pick("在 CastLink 中停止", "Stopped in CastLink")
        case "sourceFinished": return pick("投屏内容已结束", "Content ended")
        // 和车机断开后等了 2 分钟没连回来，自动收掉：不算失败，「时刻 · 原因」一行放得下
        case "receiverDidNotReturn": return pick("车机未重新连接，已自动结束", "Ended: the car didn’t reconnect")
        // 车机那边自己停的：不算失败
        case "receiverAskedToStop": return receiverAskedToStop
        case "withdrawn": return pick("开始前已取消", "Canceled before starting")
        default:
            guard raw.hasPrefix("failed") else { return raw }
            let name = raw.split(separator: ":").dropFirst().first.map(String.init)
            guard let reason = Self.failureReasons.first(where: { "\($0)" == name }) else {
                return pick("失败", "Failed")
            }
            var message = reasonMessage(reason)
            if message.hasSuffix("。") || message.hasSuffix(".") { message.removeLast() }
            return pick("失败（\(message)）", "Failed (\(message))")
        }
    }

    /// 全部原因：记录里写的是原因的名字，按名字找回来。用 `allCases`，新加的原因不会漏在这里。
    private static let failureReasons = CastFailure.Reason.allCases
}
