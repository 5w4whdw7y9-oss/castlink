import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation

/// 一种接收端协议在界面上的样子：归在首页哪一组、用什么图标、什么色块。
public struct ReceiverStyle: Sendable, Equatable {
    public enum Group: Sendable, Equatable {
        /// 附近的车机：要在网络上发现的协议。
        case nearby
        /// 车机浏览器：手机自己起服务，车机打开一个网址来看。
        case web
    }

    public enum Tint: Sendable, Equatable {
        case blue, indigo, teal, gray
    }

    public let group: Group
    /// SF Symbol 的名字。
    public let symbol: String
    public let tint: Tint

    public static func of(_ sink: SinkID) -> ReceiverStyle {
        switch sink.raw {
        case "easyconn.reverse", "easyconn":
            return ReceiverStyle(group: .nearby, symbol: "car.fill", tint: .blue)
        case "carlife": return ReceiverStyle(group: .nearby, symbol: "car.fill", tint: .indigo)
        case "browser.receiver": return ReceiverStyle(group: .web, symbol: "globe", tint: .teal)
        default: return ReceiverStyle(group: .nearby, symbol: "display", tint: .gray)
        }
    }
}

/// 状态行的语气。
public enum StatusTone: Sendable, Equatable {
    /// 正在进行：转圈。
    case busy
    /// 正常出画面：绿点。
    case live
    /// 出了状况、正在自己恢复：橙色。
    case attention
    /// 等用户动一下（车机切到了别的界面，等司机切回来）：什么都没在进行，不转圈。
    case yourTurn
}

/// 一次投屏此刻的说法。
public struct SessionStatus: Sendable, Equatable {
    public let tone: StatusTone
    /// 首页一行里的简短说法。
    public let short: String
    public let title: String
    public let detail: String
}

/// 一次失败：标题、为什么、可以试试什么。
public struct FailureSummary: Sendable, Equatable {
    public let title: String
    public let message: String
    public let suggestion: String
}

/// 失败之后的「重试」投给谁。
public enum RetryTarget: Sendable, Equatable {
    /// 它还在列表里：照列表里那一行再投一次（地址可能已经变了）。
    case receiver(ReceiverRow)
    /// 手填的地址：原样再连一次。
    case address(host: String, port: String, via: SinkID)
}

/// 车机浏览器里要打开的一个地址。
public struct BrowserAddress: Sendable, Equatable, Identifiable {
    public let url: String
    public let interfaceName: String
    public var id: String { url }
}

/// 设置页「关于」里的源代码仓库一行：完整地址写在一处常量，显示文本与打开目标由此派生。
public struct RepositoryLink: Sendable, Equatable {
    public static let urlString = "https://github.com/nononc/castlink"
    public static let url = URL(string: urlString)!
    public static var displayAddress: String {
        urlString.hasPrefix("https://") ? String(urlString.dropFirst("https://".count)) : urlString
    }

    public let title: String
    public let display: String
    public let url: URL
    public let accessibilityHint: String

    public init(title: String, display: String, url: URL, accessibilityHint: String) {
        self.title = title
        self.display = display
        self.url = url
        self.accessibilityHint = accessibilityHint
    }
}

/// 首页要画哪些组。
public struct HomeLayout: Sendable, Equatable {
    /// 源不止一个时才画分段控件。
    public let showsSourcePicker: Bool
    /// 有协议因为没有本地网络权限而找不了车机（多个协议同时被拒只画一张卡片）。
    public let localNetworkDenied: Bool
    /// 查找出了别的问题的协议，按标识排序。
    public let unavailableProtocols: [SinkID]
    /// 找到的车机。
    public let nearby: [ReceiverRow]
    /// 不是某一台车的连法：「自动查找 CarLife 车机」与车机浏览器。
    public let otherWays: [ReceiverRow]
    /// 一台车机都还没找到、也不是权限问题：画「正在查找」和「没找到车机？」的引导。
    public let showsSearchHelp: Bool
}

/// 快照 → 界面要显示的东西。纯函数，不碰界面框架，Linux 上可测；原型 `mockups/index.html` 里同名的逻辑与它一一对应。
public struct CastPresentation: Sendable {
    public let copy: CastCopy

    public init(copy: CastCopy) {
        self.copy = copy
    }

    /// CarLife 的「自动查找车机」条目（= `CarLifeSink.autoDiscoveryPeerID`）：点它就广播并逐个地址找，谁先反连连谁。
    public static let carLifeAutoPeerID = "carlife:auto"

    // MARK: 接收端

    /// 是不是找到的一台车机。车机浏览器和「自动查找 CarLife 车机」不是某一台车，归「其他方式」。
    public static func isFoundCar(_ peer: DiscoveredPeer) -> Bool {
        ReceiverStyle.of(peer.sinkID).group == .nearby && peer.id != carLifeAutoPeerID
    }

    /// 列表与页头上显示的名字。车机浏览器和 CarLife 条目的 `peer.name` 是内核里写死的中文，按标识换成文案里的说法
    /// （CarLife 条目没有身份：「自动查找」，或者按地址列出来的那台）。
    public func displayName(of peer: DiscoveredPeer) -> String {
        if ReceiverStyle.of(peer.sinkID).group == .web { return copy.carBrowser }
        // 自动查找到的车机没有名字（内核拿地址当名字）：写成「车机（地址）」
        if peer.origin == .probed { return copy.probedCar(Self.hostAndPort(peer.id)?.host ?? peer.name) }
        if peer.sinkID.raw == "carlife", peer.identity == nil {
            if peer.id == Self.carLifeAutoPeerID { return copy.carLifeAuto }
            if let endpoint = Self.hostAndPort(peer.id) { return copy.carLifeCar(endpoint.host) }
        }
        // 名字是车机从网络上报来的：换行、控制字符不进界面；什么都不剩时按地址叫它
        let name = Self.cleanName(peer.name)
        return name.isEmpty ? copy.probedCar(Self.hostAndPort(peer.id)?.host ?? peer.id) : name
    }

    /// 车机报来的名字：换行、制表这类空白换成空格，别的控制字符去掉，连着的空白并成一个、掐头去尾。
    /// 表情里的连接符这类格式字符留着。
    static func cleanName(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            if scalar.properties.isWhitespace {
                scalars.append(" ")
            } else if scalar.properties.generalCategory != .control {
                scalars.append(scalar)
            }
        }
        return String(scalars).split(separator: " ").joined(separator: " ")
    }

    /// 列表一行的副标题：上次用过的写「上次连接」，扫描找到的写「扫描发现」；什么都不用说时为 nil。
    /// 首页一次只列一种协议，协议名不用再写。车机浏览器与「自动搜索车机」写一句它是什么。
    public func subtitle(of row: ReceiverRow) -> String? {
        if ReceiverStyle.of(row.peer.sinkID).group == .web { return copy.carBrowserSubtitle }
        if row.peer.id == Self.carLifeAutoPeerID { return copy.carLifeAutoSubtitle }
        let parts = [
            row.isLastUsed ? copy.lastUsed : nil, row.peer.origin == .probed ? copy.probedSubtitle : nil,
        ]
        let text = parts.compactMap { $0 }.joined(separator: " · ")
        return text.isEmpty ? nil : text
    }

    /// 写在车机名字旁边的协议名。默认的车机连接方式标签就是「车机」，放在车机的名字旁边不带信息，不写；
    /// 别的（实验性的那种）照写，用来区分。
    private func distinguishingProtocolName(_ sink: SinkID) -> String? {
        switch sink.raw {
        case "easyconn.reverse", "easyconn": return nil
        default: return copy.protocolName(sink)
        }
    }

    /// 两个对端是不是同一台接收端：有身份按身份认（地址会变），没有按标识认。
    public static func isSameReceiver(_ lhs: DiscoveredPeer, _ rhs: DiscoveredPeer) -> Bool {
        guard lhs.sinkID == rhs.sinkID else { return false }
        if let left = lhs.identity, let right = rhs.identity { return left == right }
        return lhs.id == rhs.id
    }

    // MARK: 首页

    public func home(_ snapshot: CastSnapshot) -> HomeLayout {
        home(receivers: snapshot.receivers, sources: snapshot.sources)
    }

    public func home(receivers: ReceiverList, sources: [SourceID]) -> HomeLayout {
        let denied = receivers.issues.values.contains(.localNetworkPermissionDenied)
        let unavailable = receivers.issues.compactMap { sink, issue -> SinkID? in
            if case .unavailable = issue { return sink }
            return nil
        }
        let nearby = receivers.rows.filter { Self.isFoundCar($0.peer) }
        let otherWays = receivers.rows.filter { !Self.isFoundCar($0.peer) }
        return HomeLayout(
            showsSourcePicker: sources.count > 1, localNetworkDenied: denied,
            unavailableProtocols: unavailable.sorted { $0.raw < $1.raw }, nearby: nearby,
            otherWays: otherWays,
            showsSearchHelp: nearby.isEmpty && !denied)
    }

    // MARK: 投屏

    /// 投屏页页头名字下面那一行：「协议 · 源」。默认的车机连接方式不写协议名；车机浏览器的协议名就是页头的名字，只写源。
    public func meta(of session: SessionSnapshot) -> String {
        let sink = session.peer.sinkID
        let protocolName = ReceiverStyle.of(sink).group == .web ? nil : distinguishingProtocolName(sink)
        return [protocolName, copy.sourceName(session.source)].compactMap { $0 }.joined(separator: " · ")
    }

    /// 投屏此刻的说法。
    /// - Parameter viewers: 车机浏览器的当前观众数；内核尚未上报该字段时传 nil。
    ///   发出去不等于有人在看：不知道观众数时，车机浏览器只说「正在发送画面」。
    public func status(of phase: SessionPhase, receiver: DiscoveredPeer, viewers: Int? = nil) -> SessionStatus
    {
        switch phase {
        case .connecting:
            return SessionStatus(
                tone: .busy, short: copy.shortConnecting, title: copy.statusConnecting,
                detail: copy.detailConnecting)
        case .starting(let format):
            return SessionStatus(
                tone: .busy, short: copy.shortStarting, title: copy.statusStarting, detail: formatText(format)
            )
        case .streaming(let format):
            guard ReceiverStyle.of(receiver.sinkID).group == .web else {
                return SessionStatus(
                    tone: .live, short: copy.shortCasting, title: copy.statusCasting,
                    detail: formatText(format))
            }
            guard let viewers else {
                return SessionStatus(
                    tone: .live, short: copy.shortSending, title: copy.statusSending,
                    detail: copy.detailSending)
            }
            if viewers == 0 {
                return SessionStatus(
                    tone: .busy, short: copy.shortWaitingForViewer, title: copy.statusWaitingForViewer,
                    detail: copy.detailSending)
            }
            return SessionStatus(
                tone: .live, short: copy.shortWatching(viewers), title: copy.statusViewers(viewers),
                detail: formatText(format))
        case .reconnecting(let attempt, let cause):
            return SessionStatus(
                tone: .attention, short: copy.shortReconnecting,
                title: copy.statusReconnecting(attempt: attempt),
                detail: copy.detailReconnecting(copy.reasonMessage(cause.reason)))
        case .waitingForLink:
            return SessionStatus(
                tone: .attention, short: copy.shortWaitingForLink, title: copy.statusWaitingForLink,
                detail: copy.detailWaitingForLink)
        }
    }

    /// 投屏此刻的说法（从这次投屏的快照取阶段、接收端与开始方式）。
    /// 车机切到了别的界面（`presence == .away`）时说这件事，不当错误；`.recovering` 照常。
    /// 内容源正在让手机重新连一次 Wi‑Fi 时说这件事，不管在哪个阶段：接收端的连接要是因为这一两秒的断网断了、在重连，
    /// 原因也是它；连过了、车机上还没出过画面时接收端还在重连，说在重新连接车机，不说「连接中断」。出过画面之后手机断开了、
    /// 源正在请它连回来时也说这件事，用警示色；车机切没切到别的界面都一样（手机不回来，切回来也没有画面）。
    public func status(
        of session: SessionSnapshot, viewers: Int? = nil, switchingWiFiName: String? = nil
    ) -> SessionStatus {
        if session.sourceActivity.isRecallingPhone {
            return SessionStatus(
                tone: .attention, short: copy.shortReconnecting, title: copy.statusRecallingPhone,
                detail: copy.detailRecallingPhone)
        }
        if session.presence == .away, case .streaming = session.phase {
            return SessionStatus(
                tone: .yourTurn, short: copy.carAwayShort, title: copy.carAwayTitle,
                detail: copy.carAwayDetail)
        }
        if session.sourceActivity.isSwitchingWiFi {
            let line = copy.statusSwitchingWiFi(switchingWiFiName)
            return SessionStatus(
                tone: .busy, short: line, title: line, detail: copy.detailSwitchingWiFi)
        }
        if session.sourceActivity.isReconnectingWiFi {
            return SessionStatus(
                tone: .busy, short: copy.shortReconnectingWiFi, title: copy.statusReconnectingWiFi,
                detail: copy.detailReconnectingWiFi)
        }
        if Self.isRejoiningCarAfterWiFi(session) {
            return SessionStatus(
                tone: .busy, short: copy.shortReconnecting, title: copy.statusRejoiningCar,
                detail: copy.detailRejoiningCar)
        }
        if case .waitingForLink = session.phase, session.throughput.totalFrames == 0 {
            // 蓝牙一键开投的那一次：这一步是手机正在连车机刚给的热点，不是「没有网络」。
            if session.peer.origin == .bluetooth {
                // 等手机连上车机热点的那一段带着「已等几秒 / 最多几秒」（`SessionSnapshot.joinWait`，每秒跳一下）：
                // 这一段是系统在连，可能要十几秒，数不动的话像卡住了。等到了之后
                // （在车机的网上找它的那几秒）没有这个数，照旧只说那一句。
                guard let wait = session.joinWait else {
                    return SessionStatus(
                        tone: .busy, short: copy.shortConnecting, title: copy.bluetoothJoining,
                        detail: copy.bluetoothJoiningDetail)
                }
                return SessionStatus(
                    tone: .busy, short: copy.shortConnecting,
                    title: copy.bluetoothJoining(waited: wait.elapsedSeconds, of: wait.limitSeconds),
                    detail: copy.bluetoothJoiningDetail(upTo: wait.limitSeconds))
            }
            return SessionStatus(
                tone: .attention, short: copy.shortWaitingForLink, title: copy.statusWaitingForFirstLink,
                detail: copy.detailWaitingForFirstLink)
        }
        // 格式在连接进度第三步里还看得到；这里说在等什么，别让人以为卡住了。
        if session.source.isInCarInterface, case .starting = session.phase {
            return SessionStatus(
                tone: .busy, short: copy.shortStarting, title: copy.statusWaitingForInCar,
                detail: copy.detailWaitingForInCar)
        }
        return status(of: session.phase, receiver: session.peer, viewers: viewers)
    }

    /// 源让手机重新连过一次 Wi‑Fi、车机上还没出过画面（一帧都没送出去），接收端在重连：多半是跟着那一秒断网断的。
    /// 等网络（`.waitingForLink`）不算：Wi‑Fi 早连回来了还在等，是真断了。
    static func isRejoiningCarAfterWiFi(_ session: SessionSnapshot) -> Bool {
        guard session.sourceActivity.hasReconnectedWiFi, session.throughput.totalFrames == 0,
            case .reconnecting = session.phase
        else { return false }
        return true
    }

    /// 协商出的格式；还没协商出来（连接中、重连中、等网络）时为 nil。
    public static func format(of phase: SessionPhase) -> NegotiatedFormat? {
        switch phase {
        case .starting(let format), .streaming(let format): return format
        case .connecting, .reconnecting, .waitingForLink: return nil
        }
    }

    // MARK: 失败

    /// 一次失败在界面上的说法（标题、原因、建议）：首页那一行和详情用。
    /// - Parameters:
    ///   - receiver: 失败的是哪台接收端；不知道时传 nil，标题就不点名。「自动查找 CarLife 车机」不是某一台车，也不点名。
    ///   - identity: MFi 证书此刻的情形（快照里的 `accessoryIdentity`）。安装包里带着证书时，手机没接受配件身份的
    ///     那一种不叫人去「确认证书可用」：那种包里证书看不到、也换不了，说手机上解决不了、请导出诊断。
    ///   - carJustAnswered: 这一次带去的热点是车机刚在蓝牙里给的（`SessionEnding.hotspotCameOverBluetooth`）：连上了
    ///     它的热点、在上面找不到它的那一种，建议换成「在车机上退出并重新打开投屏应用」；在这张网上试连到的那一台
    ///     没连成，不说「那个地址上可能不是车机」。
    public func failure(
        _ failure: CastFailure, receiver: DiscoveredPeer?, identity: AccessoryIdentityStatus? = nil,
        savedWiFiName: String? = nil, carJustAnswered: Bool = false
    ) -> FailureSummary {
        let receiver = receiver.flatMap { $0.id == Self.carLifeAutoPeerID ? nil : $0 }
        // 探测到的那一台（「扫描整个网段」扫到的、连上车机的网之后试连到的）没连成：那个地址上可能不是车机——原因后面
        // 补一句，建议换成看热点或手动连接。只在这么说得通的时候：没成在建连接、握手那两步（过了这两步那一头就是
        // 车机），原因是连它连不上的那几种（`mayNotBeACar`），这张网也不是车机刚在蓝牙里给的（那是车机自己的网，试连到
        // 的就是它）。别的照那一种原因自己的话说：手机这一头的事、对方已经照车机的规矩答过话、出过画面之后断的，
        // 换成这一句就把人指错了方向。
        let probed =
            receiver?.origin == .probed && !carJustAnswered
            && (failure.stage == .link || failure.stage == .handshake)
            && Self.mayNotBeACar.contains(failure.reason)
        // 从蓝牙那一组开的、还没在网络上找到车机就没成的：有两种原因换一句（`CastCopy.reasonMessage(_:overBluetooth:)`）。
        let overBluetooth = receiver?.origin == .bluetooth
        let forBrowser = receiver.map { ReceiverStyle.of($0.sinkID).group == .web } ?? false
        let message =
            copy.reasonMessage(
                failure.reason, overBluetooth: overBluetooth, forBrowser: forBrowser,
                networkName: forBrowser ? savedWiFiName : nil)
            + (probed ? copy.notCastable : "")
        let name = receiver.map { displayName(of: $0) }
        // 内容源没能开始（笼统的那一句，或者它自己说得出原因的那几种）：归在「出画面」这一步，但车机上一直就
        // 没画面，标题不说「已中断」。
        let title =
            failure.reason.meansCastNeverStarted
            ? copy.didNotStartTitle(receiver: name) : copy.failureTitle(failure.stage, receiver: name)
        let suggestion: String
        if probed {
            suggestion = copy.notCastableHow
        } else if failure.reason == .identityRejected, identity == .bundled {
            suggestion = copy.notFixableOnPhone
        } else {
            suggestion = copy.reasonSuggestion(
                failure.reason, overBluetooth: overBluetooth, forBrowser: forBrowser,
                carJustAnswered: carJustAnswered)
        }
        return FailureSummary(title: title, message: message, suggestion: suggestion)
    }

    /// 探测到的那一台没连成时，说得上「那个地址上可能不是车机」的几种原因：连不上、没应答、发来的数据不合协议、
    /// 连接断了。拒绝了邀请的不算——能拒绝，那一头听得懂这套协议。
    static let mayNotBeACar: [CastFailure.Reason] = [
        .receiverUnreachable, .receiverNotResponding, .protocolViolation, .connectionLost,
    ]

    /// 失败之后的「重试」：失败的那台还在列表里就照列表投；手填的地址原样再连；别的（发现到的车机已经不在了、
    /// 车机浏览器）不给重试。
    public static func retryTarget(failedPeer: DiscoveredPeer?, receivers: ReceiverList) -> RetryTarget? {
        guard let peer = failedPeer else { return nil }
        if let row = receivers.rows.first(where: { isSameReceiver($0.peer, peer) }) { return .receiver(row) }
        guard peer.identity == nil, ReceiverStyle.of(peer.sinkID).group == .nearby,
            let endpoint = hostAndPort(peer.id)
        else { return nil }
        return .address(host: endpoint.host, port: endpoint.port, via: peer.sinkID)
    }

    /// 把手填地址的标识（`TransportEndpoint(host:port:)` 拼的，形如 `10.0.0.8:5000` 或 `[fe80::1]:5000`）
    /// 拆回主机与端口；IPv6 的方括号去掉（再连时会加回去）。拆不开返回 nil。
    static func hostAndPort(_ id: String) -> (host: String, port: String)? {
        let host: Substring
        let rest: Substring
        if id.hasPrefix("[") {
            guard let close = id.firstIndex(of: "]") else { return nil }
            host = id[id.index(after: id.startIndex)..<close]
            rest = id[id.index(after: close)...]
        } else {
            guard let colon = id.lastIndex(of: ":") else { return nil }
            host = id[..<colon]
            rest = id[colon...]
        }
        guard !host.isEmpty, rest.hasPrefix(":"), port(from: String(rest.dropFirst())) != nil else {
            return nil
        }
        return (String(host), String(rest.dropFirst()))
    }

    // MARK: 车机浏览器

    /// 车机浏览器要打开的地址：每个局域网地址一条，不猜哪个是车机能访问的。蜂窝、VPN 这些车机连不到，地址也不该
    /// 对外展示，不列。
    /// - Parameter port: 浏览器接收端监听的端口，组合根创建它时定。
    public func browserAddresses(_ addresses: [LocalAddress], port: UInt16) -> [BrowserAddress] {
        addresses.filter { $0.kind == .lan }.map {
            BrowserAddress(url: "http://\($0.address):\(port)/", interfaceName: $0.interfaceName)
        }
    }

    // MARK: 数字的写法

    /// 如 `1904 × 672 · 30 帧/秒 · H.264`。
    public func formatText(_ format: NegotiatedFormat) -> String {
        "\(format.width) × \(format.height) · \(copy.framesPerSecond(String(format.fps))) · "
            + Self.codecName(format.videoCodec)
    }

    public static func codecName(_ codec: VideoCodec) -> String {
        switch codec {
        case .h264: return "H.264"
        case .h265: return "H.265"
        }
    }

    /// 发送帧率：10 以上取整，以下留一位小数（画面静止时只有一两帧）。
    public func framesPerSecondText(_ value: Double) -> String {
        let text = value == 0 || value >= 10 ? String(Int(value.rounded())) : String(format: "%.1f", value)
        return copy.framesPerSecond(text)
    }

    public static func bitrateText(_ bitsPerSecond: Double) -> String {
        if bitsPerSecond >= 1_000_000 { return String(format: "%.1f Mbps", bitsPerSecond / 1_000_000) }
        if bitsPerSecond >= 1_000 { return "\(Int((bitsPerSecond / 1_000).rounded())) kbps" }
        return "\(Int(bitsPerSecond.rounded())) bps"
    }

    /// 千分位：两种语言都用逗号，不随系统区域变。
    public static func grouped(_ value: Int) -> String {
        let digits = String(value.magnitude)
        var groups: [Substring] = []
        var end = digits.endIndex
        while end > digits.startIndex {
            let start = digits.index(end, offsetBy: -3, limitedBy: digits.startIndex) ?? digits.startIndex
            groups.insert(digits[start..<end], at: 0)
            end = start
        }
        return (value < 0 ? "-" : "") + groups.joined(separator: ",")
    }

    /// 出画面期间帧率掉到 0–5 之间：多半是画面静止，页脚补一句「这是正常的」。
    public func showsStaticScreenHint(phase: SessionPhase, framesPerSecond: Double) -> Bool {
        guard case .streaming = phase else { return false }
        return framesPerSecond > 0 && framesPerSecond < 5
    }

    // MARK: 设置与手动连接

    /// 帧率上限的选项（`CastSettings.frameRateOptions`）；存着更高的非常用数时也列出来，低于最低档的按最低档。
    public static func frameRateOptions(current: Int) -> [Int] {
        Array(Set(CastSettings.frameRateOptions + [max(CastSettings.minimumFrameRate, current)])).sorted()
    }

    /// 设置页「关于」里的源代码仓库一行：不随投屏置灰，点了经系统浏览器打开完整地址。
    public var repositoryLink: RepositoryLink {
        RepositoryLink(
            title: copy.sourceCode,
            display: RepositoryLink.displayAddress,
            url: RepositoryLink.url,
            accessibilityHint: copy.opensInBrowserHint)
    }

    /// 手动连接里端口那一格的文字转成整数。只认 ASCII 数字（前后空白去掉）；转不了返回 nil。
    /// 范围由 `CastController.cast(toHost:port:via:)` 检查，这里不重复。
    public static func port(from text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) else {
            return nil
        }
        return Int(trimmed)
    }
}

extension SourceID {
    /// 显示名叫「车载界面」的内容源。
    var isInCarInterface: Bool { raw == "carplay.loopback" || raw == "carplay.same-device" }
}
