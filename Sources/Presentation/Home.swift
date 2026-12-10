import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation

/// 首页：只有车机列表和一行状态。
///
/// 选定的投屏协议决定画法：要在网络上找车机的（EasyConn、CL）车机一台一组，车机浏览器不用找，只有它一组。
/// 每组是一行状态（名字和下面一句）和单独一行按钮（开始 / 停止 / 重试）：进度和失败都在那一句里说，
/// 开始、停止的时候只换字，行数和行高都不变；细节进「详情」。
public struct CastHome: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        /// 在网络上找车机：车机一台一组。
        case cars
        /// 车机浏览器：不用找，只有它一组。
        case browser
    }

    public let mode: Mode
    /// 配件证书拿不出来（没有、这一刻读不出）：排在最前面说（`CastPresentation.certificateIssue`）。没有证书时下面
    /// 一台车机都不列（`rows`、`fallbacks` 是空的，也不出「正在搜索车机」）：一屏只说一件事。平常为 nil。
    public let certificateIssue: CertificateIssue?
    /// 没有本地网络权限：找不了车机，先说这个。
    public let localNetworkDenied: Bool
    /// 找车机出了别的错（不是权限）：「重新搜索」。
    public let searchFailed: Bool
    /// `.cars`：车机一行一个，正在投的、刚失败的那台不在列表里了（手填的地址、下线了）也补在最前面。
    /// `.browser`：车机浏览器那一行。
    public let rows: [CastHomeRow]
    /// `.cars`：不是某一台车、但就是选定协议的连法（CL 的「自动搜索车机」：广播，谁先回连谁），
    /// 排在车机和「正在搜索车机」后面——车机自己不来查询时，除了手动连接还有这一个能点。
    public let fallbacks: [CastHomeRow]
    /// 一台车机都还没找到：「正在搜索车机」、一句怎么连。
    public let searching: Bool
    /// 此刻在不在找车机——主标题右边转不转圈看它（再加上蓝牙那一头没在办，`CastPresentation.showsSearchingInTitle`）。
    /// 「在找」是 App 在前台、没在投时一直都在的状态，不属于哪一台车机：清单里已经有车机、上次用的那一台那一组在
    /// 说话、上一次没成停下了，都照样在找。不在找的时候：正在连、正在投、正等某一台重新出现、上一次没成 App 正
    /// 自己接着办（那一台自己那一行在转圈）；没有本地网络权限、找车机出了错（找不了，上面那一组在说怎么办）；
    /// 没有证书（一屏只说一件事）；车机浏览器（不用找）。
    public let lookingForCars: Bool
    /// 一台车机都还没找到、选定的协议又能按地址连：给「手动连接」。
    public let offersManualConnection: Bool
    /// 正在投给车机浏览器：列出要打开的地址。
    public let showsBrowserAddresses: Bool
    /// 投屏画面预览，放在正在投的那一行那一组下面；设置里关了、没在投时为 nil。
    public let preview: CastPreview?
    /// 实时状态那三行（`liveStatsLines`）放在哪一行那一组下面：正在投的那一台，预览之后；和预览开不开无关。
    /// 没在投时为 nil。
    public let liveStatsRowID: String?
    /// 正在投的那一台合成一张卡时，卡上那一行状态的说法：不写帧率，下面「画面」那一行
    /// 是实际的帧率，挨着两个数会打架。只在投着（出画面）时有；别的时候卡上照那一行原来的说法。
    public let cardStatus: String?
}

/// 首页正在投的那一台下面的投屏画面：按画面的宽高比整幅放下，只看不点。
/// 不夹在状态和按钮中间，开始、停止时按钮不挪。
public struct CastPreview: Sendable, Equatable {
    /// 放在哪一行下面（`CastHomeRow.id`）。
    public let rowID: String
    /// 画面的宽高（像素），只用来定比例。
    public let width: Int
    public let height: Int
    /// 宽高是不是猜的：这一次的格式还没谈成、这台车机也没有记着的像素时按 16:9 摆——头一回投某台车机，从点开始到
    /// 出画面之前就是这样。首页那一块的框在头一次出现时定住、之后不挪（`CastPreviewView`）；猜的时候先不定，等知道了
    /// 再定：不然头一回投的那一整遍，框都是 16:9，车机的宽画面在里面上下留着黑边。
    public let isGuess: Bool

    public init(rowID: String, width: Int, height: Int, isGuess: Bool = false) {
        self.rowID = rowID
        self.width = width
        self.height = height
        self.isGuess = isGuess
    }
}

/// 首页的一台车机：一行状态（名字，下面一句），点它进详情；下面单独一行按钮。
public struct CastHomeRow: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        /// 没在投。
        case idle
        /// 连接、启动、等画面：转圈。
        case busy
        /// 断了在重连、等网络恢复：提醒色的转圈。
        case recovering
        /// 正在投屏。
        case live
        /// 车机切到了别的界面：不是错误，照常能停。
        case away
        /// 上一次失败了：一句原因。
        case failed
    }

    public enum Action: Sendable, Equatable {
        case start
        case stop
        case retry(RetryTarget)
        /// 「设置车机热点」：车载界面这一路要带上手机所连 Wi‑Fi，还没填时开始、重试都换成它。
        case setWiFi
        /// 「取消」：存好 Wi‑Fi 时那一台不在列表里，正等它重新出现再开投（`castWhenListed`），点了就不等了。
        case stopWaiting
        /// 「导入 MFi 证书」/「更换 MFi 证书」：上一次是因为证书没投成的，重试是白试——先换证书，存好了接着投这一台
        /// （`CastPresentation.certificateFix`）。
        case chooseCertificate(replacing: Bool)
    }

    public let id: String
    /// 要投的那一台；正在投的、失败的那台已经不在列表里时为 nil。
    public let receiver: ReceiverRow?
    public let title: String
    /// 名字下面那一句，总有（行高不跟着变）：没在投时是「未在投屏」「上次连接」之类，投着是现在的状态，失败是原因。
    /// 只占一行，放不下截断，全文在详情里。
    public let subtitle: String
    public let state: State
    /// 下面那一行按钮：没在投是「开始投屏」，投着、连接中是「停止投屏」，失败了能重试的是「重试」；
    /// 要先填 Wi‑Fi 的时候是「设置车机热点」。
    public let action: Action
    /// 那一行按钮点不点得了。「开始投屏」在这几种时候是灰的：要开始的那一台已经不在列表里；正在投别的车机
    /// （先停那一台再开始这一台，免得一下点错就把正在投的换掉）；最前面那一组正经蓝牙向车机要热点
    /// （`CastPresentation.carsAtHome`）。最后一种时候「重试」也是灰的。
    public let canAct: Bool
}

/// 设置里的「投屏协议」：EasyConn / CL / 浏览器下拉选一个。投着的时候不能改。
public struct ProtocolChoice: Sendable, Equatable {
    public struct Option: Sendable, Equatable, Identifiable {
        public let id: SinkID
        public let title: String
    }

    public let options: [Option]
    public let selected: SinkID?
    public let enabled: Bool
    /// 不能改时说为什么。
    public let lockedNote: String?
    /// 三项各是什么。
    public let explanation: String
}

/// 详情说的那一台车机，和它此刻在不在清单里（`CastPresentation.carDetails(forKey:in:)`）。不在清单里的那一台
/// 是照记着的协议、身份、名字拼的：没有地址，投不了，只用来读写它名下的设置。
public struct CarInDetails: Sendable, Equatable {
    public let row: ReceiverRow
    public let isListed: Bool
}

/// 「详情」：这一次投屏现在的状态、能做的事（停止 / 重试）、画面和声音的读数，
/// 加上从诊断记录里读出来的连接过程（步骤、几行、复制用的原文）。投着的时候界面每秒重读一次记录。
public struct CastDetail: Sendable, Equatable {
    public let title: String
    /// 投着：现在的状态；失败：原因；没有这一次的时候为 nil。
    public let status: String?
    public let state: CastHomeRow.State
    public let action: CastHomeRow.Action?
    /// 状态下面的一句：失败了是建议怎么做；投着时是对这一步的说明（比如车载界面要等几十秒、重连的原因、声音被车机切走）。
    public let explanation: String?
    /// 手机没有来连车载界面：建议里头一件就是填该车机的热点，给一个直接过去的按钮。
    public let offersWiFiSettings: Bool
    /// 那个按钮和「重试」都在的时候谁是主的（不摆两个一样重的
    /// 按钮）。车机热点对不上的那两种（名称不匹配、没连上）改热点是主的，排在前面，「重试」退成次要的「仍然重试」；
    /// 别的（手机没来连）「重试」是主的，改热点排在后面、次要。
    public var prefersWiFiSettings = false
    /// `action` 那个按钮此刻点不点得了。一次只办一台：正投着别的车机、蓝牙正替别的车机要热点时，这一台的
    /// 「开始投屏」摆着、灰着（和首页那一行一样），不藏。
    public var canAct = true
    /// 正在投给车机浏览器：说明里写着「打开以下任一地址」，地址就得列在这一页上（和首页一样）。
    public let showsBrowserAddresses: Bool
    /// 画面和声音的读数（投着时现读）：分辨率、帧率、编码、码率、声音。
    public let numbers: [CastHistoryDetail.Row]
    /// 这一次的记录；还没读到时为 nil。
    public let history: CastHistoryDetail?
}

extension CastPresentation {
    /// 「开始投屏」和「停止投屏」是同一个位置的同一个按钮（开始、停止只换字）。点下开始之后这么久以内点到的
    /// 「停止」多半是连点、或者以为没点上又点了一下（真机上有两遍开始后 0.66、0.80 秒就停了），不当真；
    /// 真要停的再点一下就停。
    public static let stopIgnoredAfterStart: Double = 1

    /// - Parameters:
    ///   - startTappedAt: 上一次点「开始投屏」/「重试」的时刻，单调的秒数（如 `ProcessInfo.systemUptime`）；没点过为 nil。
    public static func ignoresStop(startTappedAt: Double?, now: Double) -> Bool {
        guard let startTappedAt else { return false }
        return now - startTappedAt < stopIgnoredAfterStart
    }

    /// App 在前台且正在投屏时不让手机自动锁定：开车时手机放着不动，自动锁定可能打断投屏。
    public static func keepsScreenAwake(_ snapshot: CastSnapshot, inForeground: Bool) -> Bool {
        inForeground && snapshot.session != nil
    }

    /// 投着时读数多久刷新一次（秒）。前台每秒；退到后台界面不在屏上，只为诊断里每 10 秒一条的发送速率汇总读一次
    /// （锁屏连投一小时，每秒醒一次就是 3600 次）。总帧数照样准，那一段的帧率是读那一刻的。
    public static func refreshInterval(inForeground: Bool) -> Double {
        inForeground ? 1 : ThroughputSummary.window
    }

    /// 详情里「连接过程」多久重读一次记录（秒）。这一次还没出过画面时每秒：连接的每一步实时往下加。出过画面之后（投着、断了
    /// 在等车机回来都算，最多两分钟）十秒一次：记录文件可到 1.5 MB，每秒整份读一遍、解一遍，停在这一页投一路就热一路。
    /// 阶段一变（出画、断了、不投了）详情当场重读，不等这一阵。
    public static func historyRefreshInterval(_ session: SessionSnapshot?) -> Double {
        guard let session else { return 1 }
        if case .streaming = session.phase { return 10 }
        // 断了在等：发出过画面（读数是界面每秒刷的，刚出画的头一秒可能还是 0）就是出过画面之后
        return session.throughput.totalFrames > 0 ? 10 : 1
    }

    /// 首页。
    /// - Parameters:
    ///   - receiverProtocol: 选定的投屏协议（`CastSnapshot.selectedReceiverProtocol`）；nil 时按找车机画。
    ///   - manualProtocols: 能按地址手动连的协议。
    ///   - order: 屏幕上现在的先后（`homeOrder(_:for:)`）；空的时候照控制器列表的先后。
    ///   - savedWiFi: 每台接收端记着的 Wi‑Fi（键 `wifiKey(for:)`）；不知道（没有存取口、还没读到）时为 nil，不拦。
    ///   - wifiSavedAfter: 失败之后给那一台存过 Wi‑Fi 时的那一次结局（`CastViewModel` 记）。还是这一次结局、那一台又在列表里时，
    ///     那一行给「重试」，不再先要改 Wi‑Fi：改过了，重试不再是白试。
    ///   - waitedForInCar: 车载界面在「等手机准备好」这一步已经等了好几秒（`CastViewModel` 计时）：那一行换成关开 Wi‑Fi 的提示；
    ///     内容源正在重新连 Wi‑Fi 的那几秒不换。
    ///   - showsPreview: 盖过设置里的「首页显示投屏画面」（调试启动参数 `-CastLinkPreview`，只管这一个进程）；nil 照设置。
    ///   - canImportCertificate: 组合根给没给导入配件证书的口子（`CastViewModel.certificateImporter`）。
    ///   - importingCertificate: 用户最近一次选证书文件之后的情形；没在选时为 nil。
    ///   - readingCertificate: 选好的证书文件正在读（`CertificateImportFlow.isReading`）。
    ///   - now: 此刻：只拿来看导入的证书过没过期（`certificateFix`）。
    public func castHome(
        _ snapshot: CastSnapshot, receiverProtocol: SinkID?, manualProtocols: [SinkID] = [],
        viewers: Int? = nil, order: [String] = [], savedWiFi: [String: CarWiFiSummary]? = nil,
        wifiSavedAfter: SessionEnding? = nil, waitedForInCar: Bool = false, showsPreview: Bool? = nil,
        canImportCertificate: Bool = false, importingCertificate: AccessoryIdentityImportOutcome? = nil,
        readingCertificate: Bool = false, now: Date = Date()
    ) -> CastHome {
        let layout = home(snapshot)
        let browser = receiverProtocol.map { ReceiverStyle.of($0).group == .web } ?? false
        let certificateIssue = certificateIssue(
            snapshot, importing: importingCertificate, reading: readingCertificate,
            canImport: canImportCertificate)
        if let certificateIssue, certificateIssue.hidesReceivers {
            return CastHome(
                mode: browser ? .browser : .cars, certificateIssue: certificateIssue,
                localNetworkDenied: false,
                searchFailed: false, rows: [], fallbacks: [], searching: false, lookingForCars: false,
                offersManualConnection: false,
                showsBrowserAddresses: false, preview: nil, liveStatsRowID: nil, cardStatus: nil)
        }
        let selected = { (row: ReceiverRow) in receiverProtocol.map { row.peer.sinkID == $0 } ?? true }
        let listed = (browser ? layout.otherWays : layout.nearby).filter(selected)
        let fallbacks = layout.otherWays.filter { row in
            !browser && selected(row) && ReceiverStyle.of(row.peer.sinkID).group != .web
        }
        var rows = listed.map { homeRow($0, snapshot: snapshot, viewers: viewers, savedWiFi: savedWiFi) }
        if let extra = unlistedRow(
            snapshot, listed: listed + fallbacks, viewers: viewers, savedWiFi: savedWiFi)
        {
            rows.insert(extra, at: 0)
        }
        if !order.isEmpty { rows = Self.keepingOrder(rows, order) }
        var fallbackRows = fallbacks.map {
            homeRow($0, snapshot: snapshot, viewers: viewers, savedWiFi: savedWiFi)
        }
        // 每台各记各的：只有这一台没记过 Wi‑Fi 时才拦，不拿别的接收端的去试
        let wifiFirst = { (row: CastHomeRow) -> CastHomeRow in
            let peer =
                row.receiver?.peer
                ?? [snapshot.session?.peer, snapshot.failedPeer].compactMap { $0 }.first {
                    $0.id == row.id
                }
            // 蓝牙听到的那一台暂定的接收端（那一次投屏没成之后留下的那一行）：它没有地址、名下什么都不记，
            // Wi‑Fi 是车机在蓝牙里给的——叫人给它填 Wi‑Fi 说不通，那一行照旧说没成的原因。
            guard peer?.origin != .bluetooth else { return row }
            let forBrowser = peer.map { ReceiverStyle.of($0.sinkID).group == .web } ?? false
            return Self.needsWiFi(peer, savedWiFi: savedWiFi, snapshot)
                ? self.requiringWiFi(row, forBrowser: forBrowser) : row
        }
        rows = rows.map(wifiFirst)
        fallbackRows = fallbackRows.map(wifiFirst)
        // Wi‑Fi 对不上而失败：不改 Wi‑Fi 重试还是一样，那一行的「重试」换成改 Wi‑Fi，存好自动重试。
        // 浏览器模式下自动连接报 wifiNameMismatch 不锁成改 Wi‑Fi：用户可以直接点「重试」手动换网。
        // 车机跟着手机掉下 Wi‑Fi、不在列表里了也给：那一行原来是灰的「开始投屏」
        if snapshot.session == nil, let reason = snapshot.lastFailure?.reason,
            Self.wifiFailures.contains(reason)
        {
            let fixedSince = wifiSavedAfter != nil && wifiSavedAfter == snapshot.lastEnding
            let failedIsBrowser =
                snapshot.failedPeer.map { ReceiverStyle.of($0.sinkID).group == .web } ?? false
            let fixingWiFi = { (row: CastHomeRow) -> CastHomeRow in
                guard row.state == .failed else { return row }
                if let failed = snapshot.failedPeer, failed.origin == .bluetooth, failed.id == row.id {
                    return row
                }
                // 名下存不下热点的那一台（扫描找到的车机）：改了也存不下，那一行照旧是「重试」
                if let failed = snapshot.failedPeer, !Self.keepsSettings(of: failed) { return row }
                if failedIsBrowser, reason == .wifiNameMismatch { return row }
                if case .retry = row.action, fixedSince { return row }
                return CastHomeRow(
                    id: row.id, receiver: row.receiver, title: row.title, subtitle: row.subtitle,
                    state: row.state,
                    action: .setWiFi, canAct: true)
            }
            rows = rows.map(fixingWiFi)
            fallbackRows = fallbackRows.map(fixingWiFi)
        }
        // 因为证书没投成的：重试、改 Wi‑Fi 都是白试，那一行的按钮换成去换证书，存好了接着投这一台（`certificateFix`）。
        // 排在上面两步之后：证书拿不出来的话，Wi‑Fi 填得再对也投不了。
        if let fix = certificateFix(snapshot, canImport: canImportCertificate, now: now) {
            let fixingCertificate = { (row: CastHomeRow) -> CastHomeRow in
                guard row.state == .failed else { return row }
                return CastHomeRow(
                    id: row.id, receiver: row.receiver, title: row.title, subtitle: row.subtitle,
                    state: row.state,
                    action: .chooseCertificate(replacing: fix.replacing), canAct: true)
            }
            rows = rows.map(fixingCertificate)
            fallbackRows = fallbackRows.map(fixingCertificate)
        }
        if Self.offersInCarWaitHint(snapshot, waited: waitedForInCar) {
            let hinted = { (row: CastHomeRow) -> CastHomeRow in
                guard row.action == .stop, row.state == .busy else { return row }
                return CastHomeRow(
                    id: row.id, receiver: row.receiver, title: row.title, subtitle: self.copy.inCarWaitHint,
                    state: row.state, action: row.action, canAct: row.canAct)
            }
            rows = rows.map(hinted)
            fallbackRows = fallbackRows.map(hinted)
        }
        rows = Self.tellingApartSameNames(rows)
        // 投着（连接中、出画、断了在等车机回来）或者正等车机重新出现时，车机离开列表是常态（实车连上 2–3 秒就撤广播）：
        // 不出「正在搜索车机」、8 秒后那一句和「手动连接」。上一次没成、App 正自己接着办的那一段也算：那一台自己
        // 那一行在说话。
        let castInProgress =
            snapshot.session != nil || snapshot.awaitedReceiver?.state == .waiting
            || snapshot.autoRetry != nil
        let searching = !browser && listed.isEmpty && !layout.localNetworkDenied && !castInProgress
        let searchFailed = !browser && !layout.unavailableProtocols.isEmpty
        let lookingForCars = !browser && !layout.localNetworkDenied && !searchFailed && !castInProgress
        let previewShown = showsPreview ?? snapshot.settings.showsPreview
        let preview = Self.preview(below: rows + fallbackRows, snapshot)
        return CastHome(
            mode: browser ? .browser : .cars, certificateIssue: certificateIssue,
            localNetworkDenied: !browser && layout.localNetworkDenied,
            searchFailed: searchFailed, rows: rows,
            fallbacks: fallbackRows,
            searching: searching, lookingForCars: lookingForCars,
            offersManualConnection: searching
                && receiverProtocol.map { manualProtocols.contains($0) } ?? false,
            showsBrowserAddresses: snapshot.session.map { ReceiverStyle.of($0.peer.sinkID).group == .web }
                ?? false,
            preview: previewShown ? preview : nil, liveStatsRowID: preview?.rowID,
            cardStatus: snapshot.session.flatMap { session in
                guard case .streaming = session.phase else { return nil }
                return sessionLine(session, viewers: viewers, frameRate: false).text
            })
    }

    /// 投着就放，连接中、断了、在重连都留着（停在最后一帧）。为换画面尺寸重新开始的那一趟是一次新的会话、从连接中起步，
    /// 这时收起的话视图会退订、丢掉最后一帧（取帧口那一趟特意不清屏）。
    /// 比例按这一次谈成的格式；还没谈成、在重连时用这台记着的像素（出画面时记的，换尺寸重来前先记上新的），都没有按 16:9。
    static func preview(below rows: [CastHomeRow], _ snapshot: CastSnapshot) -> CastPreview? {
        guard let session = snapshot.session else { return nil }
        let below = rows.first { row in
            row.receiver.map { isSameReceiver($0.peer, session.peer) } ?? (row.id == session.peer.id)
        }
        guard let below else { return nil }
        let saved = snapshot.interfaceSizes[ReceiverInterfaceSize.key(for: session.peer)]
        let remembered = saved.flatMap { saved in
            saved.pixelWidth.flatMap { width in saved.pixelHeight.map { (width: width, height: $0) } }
        }
        let known = format(of: session.phase).map { (width: $0.width, height: $0.height) } ?? remembered
        let size = known ?? (width: 16, height: 9)
        return CastPreview(rowID: below.id, width: size.width, height: size.height, isGuess: known == nil)
    }

    /// 首页各台车机的先后：已经在屏幕上的保持原位，新出现的排在后面，不在了的拿掉。
    ///
    /// 控制器的列表按「上次用过的在前，其余按名字」排：投出第一帧，那一台就成了上次用过的、排到最前；新冒出来的车机
    /// 按名字也可能排到前面。照它画的话，正在操作的那一组会被挤走。所以界面记着自己的先后，收到快照时用这里更新，
    /// 画首页时交给 `castHome(_:receiverProtocol:manualProtocols:viewers:order:)`。正在投的、刚失败的那一台
    /// 不在列表里了也照样占着位置。
    public static func homeOrder(_ order: [String], for snapshot: CastSnapshot) -> [String] {
        var ids = snapshot.receivers.rows.map(\.peer.id)
        for peer in [snapshot.session?.peer, snapshot.failedPeer].compactMap({ $0 })
        where !ids.contains(peer.id) {
            ids.append(peer.id)
        }
        let present = Set(ids)
        let kept = order.filter { present.contains($0) }
        let known = Set(kept)
        return kept + ids.filter { !known.contains($0) }
    }

    static func keepingOrder(_ rows: [CastHomeRow], _ order: [String]) -> [CastHomeRow] {
        let position = Dictionary(
            order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return rows.enumerated().sorted { lhs, rhs in
            switch (position[lhs.element.id], position[rhs.element.id]) {
            case (let left?, let right?): return left < right
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    /// 设置里的「投屏协议」。
    public func protocolChoice(_ protocols: [SinkID], selected: SinkID?, casting: Bool) -> ProtocolChoice {
        ProtocolChoice(
            options: protocols.map { ProtocolChoice.Option(id: $0, title: copy.protocolShortName($0)) },
            selected: selected, enabled: !casting,
            lockedNote: casting ? copy.protocolLockedWhileCasting : nil,
            explanation: copy.protocolExplanation)
    }

    /// 「详情」。`history` 是这一次在诊断记录里的样子（`castHistory` 的第一条）；没有记录时传 nil。
    /// `receiver` 是在首页点的那一台：它不是正在投的、也不是刚失败的那一台时，详情就说这一台（没在投，能开始的话给
    /// 「开始投屏」），不去说别的车机的那一次。不给时照旧：投着的、刚失败的，或者最近那一次。
    /// `savedWiFi` 同 `castHome`：说的那一台要先填 Wi‑Fi 的时候，开始、重试换成「设置车机热点」。
    /// `waitedForInCar` 同 `castHome`：说明换成关开 Wi‑Fi 的做法。
    /// `canImportCertificate`、`now` 同 `castHome`：因为证书没投成的那一次，按钮换成去换证书、建议跟着换。
    /// `receiverIsListed`：点的那一台此刻在不在清单里（`carDetails(forKey:in:)`）。不在的那一台没有可投的：只说没在投、
    /// 不给按钮——开始投屏在首页那一组，怎么连到它由那一组的按钮去办；它名下的设置照样在这一页的「车载界面」那一组里改。
    /// `bluetoothIsAsking`：蓝牙那一头正替一台车机要热点（`isAskingCarOverBluetooth`，还没有哪一次投屏）。一次只办
    /// 一台：这时这一页的「开始投屏」灰着（`CastDetail.canAct`）、不给「重试」，和正在投别的车机时一样——正办着
    /// 的那一组进不了详情，开着的这一页说的一定是别的车机（或者上一次没成的那一次）。
    public func castDetail(
        _ snapshot: CastSnapshot, history: CastHistoryEntry?, viewers: Int? = nil,
        receiver: ReceiverRow? = nil, receiverIsListed: Bool = true,
        savedWiFi: [String: CarWiFiSummary]? = nil,
        waitedForInCar: Bool = false,
        canImportCertificate: Bool = false, now: Date = Date(), bluetoothIsAsking: Bool = false
    ) -> CastDetail {
        if let receiver, !receiverIsListed, !Self.isAbout(receiver.peer, snapshot) {
            let name = displayName(of: receiver.peer)
            return CastDetail(
                title: name, status: copy.notCasting, state: .idle, action: nil, explanation: nil,
                offersWiFiSettings: false, showsBrowserAddresses: false, numbers: [],
                history: history.flatMap { $0.title == name ? $0.detail : nil })
        }
        if let receiver, !Self.isAbout(receiver.peer, snapshot) {
            let forBrowser = ReceiverStyle.of(receiver.peer.sinkID).group == .web
            let needsWiFi = Self.needsWiFi(receiver.peer, savedWiFi: savedWiFi, snapshot)
            let held = needsWiFi ? nil : Self.heldReason(of: receiver.peer, snapshot)
            // 上一次是这一台自己要求停的：那一句和首页一样，下面说明不会自己连回去。
            let stopped = !needsWiFi && Self.stoppedByReceiver(receiver.peer, snapshot)
            let name = displayName(of: receiver.peer)
            let status =
                needsWiFi
                ? (forBrowser ? copy.browserWiFiNeeded : copy.wifiNeeded)
                : stopped
                    ? copy.receiverAskedToStop
                    : held.map { copy.autoConnectHeld($0, forBrowser: forBrowser) }
                        ?? idleSubtitle(of: receiver)
            let setsWiFi = needsWiFi || (!stopped && !forBrowser && held == .wifiNameMismatch)
            // 最近那一次投的就是这一台的话（比如 App 重开过、失败已经不在快照里了），连接过程照样列出来
            return CastDetail(
                title: name, status: status, state: .idle,
                action: setsWiFi ? .setWiFi : .start,
                explanation: stopped
                    ? copy.receiverAskedToStopHow
                    : held.map {
                        copy.reasonSuggestion(Self.failureReason(of: $0), forBrowser: forBrowser)
                    },
                offersWiFiSettings: false, canAct: snapshot.session == nil && !bluetoothIsAsking,
                showsBrowserAddresses: false, numbers: [],
                history: history.flatMap { $0.title == name ? $0.detail : nil })
        }
        if let session = snapshot.session {
            let switchingName = savedWiFi?[Self.wifiKey(for: session.peer)]?.networkName
            let line = sessionLine(session, viewers: viewers, savedWiFi: savedWiFi)
            let detail = status(of: session, viewers: viewers, switchingWiFiName: switchingName).detail
            // 说明是格式的话不再说一遍：格式在「详细信息」里
            let isFormat = Self.format(of: session.phase).map { formatText($0) == detail } ?? false
            let hint = Self.offersInCarWaitHint(snapshot, waited: waitedForInCar)
            let explanation: String? =
                hint
                ? copy.inCarWaitHintDetail
                : line.state == .live && session.audio == .displaced
                    ? copy.audioDisplacedHow
                    : isFormat || line.text.contains(detail) ? nil : detail
            // 还在暂定的那一台上（带着热点去连、没在网络上认出车机）：名字照替它起的那一台，和首页那一行一样。
            let shown = carBehind(nil, in: snapshot)?.peer ?? session.peer
            return CastDetail(
                title: displayName(of: shown), status: line.text, state: line.state, action: .stop,
                explanation: explanation,
                offersWiFiSettings: false,
                showsBrowserAddresses: ReceiverStyle.of(session.peer.sinkID).group == .web,
                numbers: numbers(of: session), history: history?.detail)
        }
        // 上一次没成、App 正自己接着办：顶上和首页那一行同一句、同一个按钮；说明只说刚才为什么没成——下一步
        // App 自己在办，用不着叫人做什么。刚才没成的是经蓝牙向车机要热点那一步的，说那一步的原因
        // （`AutoRetry.bluetoothFailure`），不拿更早那一次投屏的。
        if let retrying = snapshot.autoRetry {
            let forBrowser = ReceiverStyle.of(retrying.peer.sinkID).group == .web
            return CastDetail(
                title: displayName(of: retrying.peer), status: autoRetryLine(retrying.step), state: .busy,
                action: .stop,
                explanation: retrying.bluetoothFailure.map { copy.asSentence(bluetoothFailureLine($0)) }
                    ?? snapshot.lastFailure.map {
                        copy.reasonMessage(
                            $0.reason, overBluetooth: retrying.peer.origin == .bluetooth,
                            forBrowser: forBrowser)
                    },
                offersWiFiSettings: false, showsBrowserAddresses: false, numbers: [],
                history: history?.detail)
        }
        if let failure = snapshot.lastFailure {
            let resolvedCar = settingsCar(about: receiver, in: snapshot)
            let wifiTarget = resolvedCar?.peer ?? snapshot.failedPeer
            let savedName = wifiTarget.flatMap { savedWiFi?[Self.wifiKey(for: $0)]?.networkName }
            let summary = self.failure(
                failure, receiver: snapshot.failedPeer, identity: snapshot.accessoryIdentity,
                savedWiFiName: savedName,
                carJustAnswered: snapshot.lastEnding?.hotspotCameOverBluetooth ?? false)
            let retry = Self.retryTarget(failedPeer: snapshot.failedPeer, receivers: snapshot.receivers)
            // 名下存不下热点的那一台（扫描找到的车机，或尚未归属到任何车机的暂定蓝牙 peer）不给「设置 / 修改车机热点」：
            // 填了也存不下或只会落到无身份孤立键，只留「重试」。
            let canSaveWiFi: Bool = {
                if let resolved = resolvedCar?.peer { return Self.keepsSettings(of: resolved) }
                guard let failedPeer = snapshot.failedPeer else { return true }
                if failedPeer.origin == .bluetooth, failedPeer.identity == nil { return false }
                return Self.keepsSettings(of: failedPeer)
            }()
            let needsWiFi = canSaveWiFi && Self.needsWiFi(wifiTarget, savedWiFi: savedWiFi, snapshot)
            // 那台车机已经不在列表里、重试不了：说怎么让它回来，别留一个点不了的按钮不说为什么
            // 从蓝牙那一组开的、暂定的那一台不算：它从来没在列表里，「已不在列表中」「重新出现」都说不上；这一次怎么办
            // 建议里已经说了（再试是回首页那一组点「重试」，详情里没有按钮）。
            let nearby = snapshot.failedPeer.map { ReceiverStyle.of($0.sinkID).group == .nearby } ?? false
            let gone = retry == nil && nearby && snapshot.failedPeer?.origin != .bluetooth
            let awaited = snapshot.failedPeer.flatMap { Self.awaitedState(of: $0, snapshot) }
            if awaited == .waiting {
                return CastDetail(
                    title: snapshot.failedPeer.map { displayName(of: $0) } ?? summary.title,
                    status: copy.awaitingReceiver, state: .busy, action: .stopWaiting,
                    explanation: (failure.reason == .wifiCredentialsFailed
                        || failure.reason == .wifiRejoinTimedOut)
                        ? copy.awaitingReceiverHow + "\n" + copy.rejoinCarHotspot : copy.awaitingReceiverHow,
                    offersWiFiSettings: Self.wifiFixable.contains(failure.reason),
                    showsBrowserAddresses: false,
                    numbers: [], history: history?.detail)
            }
            // Wi‑Fi 对不上时车机是跟着手机掉下 Wi‑Fi 才不见的，不是投屏应用退了；等了一分钟没等到时说怎么办
            // 密码不对与重连超时这两种建议里已经说了去设置里重新连、连上回来，不再补一句
            let goneLine: String? =
                awaited == .timedOut
                ? copy.awaitTimedOutHow
                : (failure.reason == .wifiCredentialsFailed || failure.reason == .wifiRejoinTimedOut)
                    ? nil
                    : Self.wifiFailures.contains(failure.reason)
                        ? copy.failedCarGoneAfterWiFi : copy.failedCarGone
            // 因为证书没投成的：按钮换成去换证书，建议说证书此刻的情形（`certificateFix`）。这几种原因不在改车机热点
            // 管用的那几种里（`wifiFixable`），所以这时不会另给改车机热点。
            let fix = certificateFix(snapshot, canImport: canImportCertificate, now: now)
            // 这一次之前 App 自己再试过：先说试过几次，再说下一步可以做什么。
            let retried = (snapshot.lastEnding?.automaticRetries).flatMap {
                $0 > 0 ? copy.autoRetried(times: $0) : nil
            }
            let advice = [retried, fix?.advice ?? summary.suggestion].compactMap { $0 }.joined(
                separator: "\n")
            let usual: CastHomeRow.Action? =
                needsWiFi ? .setWiFi : bluetoothIsAsking ? nil : retry.map { .retry($0) }
            let failedIsBrowser =
                snapshot.failedPeer.map { ReceiverStyle.of($0.sinkID).group == .web } ?? false
            return CastDetail(
                title: snapshot.failedPeer.map { displayName(of: $0) } ?? summary.title,
                status: awaited == .timedOut
                    ? copy.awaitTimedOut
                    : reasonLine(failure, peer: snapshot.failedPeer, savedWiFiName: savedName),
                state: .failed,
                action: fix.map { .chooseCertificate(replacing: $0.replacing) } ?? usual,
                explanation: gone ? [advice, goneLine].compactMap { $0 }.joined(separator: "\n") : advice,
                offersWiFiSettings: Self.wifiFixable.contains(failure.reason) && !needsWiFi && canSaveWiFi,
                prefersWiFiSettings: Self.wifiFailures.contains(failure.reason)
                    && !(failedIsBrowser && failure.reason == .wifiNameMismatch),
                showsBrowserAddresses: false,
                numbers: [],
                history: history?.detail)
        }
        return CastDetail(
            title: history?.title ?? copy.recentCasts, status: history.map { $0.detail.summary },
            state: .idle,
            action: nil, explanation: nil, offersWiFiSettings: false,
            showsBrowserAddresses: false,
            numbers: [], history: history?.detail)
    }

    /// 首页最前面那一组的名字那一行点进来的那一台车机（`BluetoothCarCard.detailCarKey`，它名下那几样设置的键）此刻是谁：
    /// 在清单里就是清单里的那一行；不在而键对得上上次用的那一台，拼一个只带协议、身份、名字的——它名下的车机热点、
    /// 屏幕 DPI 都按这把键存取，读写不靠它在清单里。都对不上为 nil：那一台已经不是上次用的了。
    public func carDetails(forKey key: String, in snapshot: CastSnapshot) -> CarInDetails? {
        if let listed = snapshot.receivers.rows.first(where: { Self.wifiKey(for: $0.peer) == key }) {
            return CarInDetails(row: listed, isListed: true)
        }
        // 清单里记着的任何一台（不只上次用的那一台）：键就是「协议|身份」，照它拼一台只带协议、身份、名字的。
        if let car = snapshot.cars.first(where: { $0.remembered && $0.settingsKey == key }),
            let row = receiverRow(for: car)
        {
            return CarInDetails(row: row, isListed: false)
        }
        guard let last = snapshot.lastReceiver else { return nil }
        let peer = DiscoveredPeer(
            id: last.identity, name: last.name, sinkID: SinkID(last.sinkID), identity: last.identity)
        guard Self.wifiKey(for: peer) == key else { return nil }
        return CarInDetails(row: ReceiverRow(peer: peer, isLastUsed: true), isListed: false)
    }

    /// 详情那一页「车载界面」那一组（车机热点、屏幕 DPI）说的是哪一台。从清单里的一行、从车机那一页点进来的
    /// 就是那一台。**说的是没成的那一次、而没成的那一台算在上次用的那一台名下时**
    /// （`CarDataRegistry.peer(_:belongsTo:lastReceiver:)`：就是它，或者是蓝牙那一组暂定的那一台——带着热点去连、
    /// 认出车机之前没成的都是暂定的那一台，它没有身份、名下什么都不记），是上次用的那一台：没连成之后要有地方
    /// 看、改它名下存着的热点，改完首页那一组的「重试」用新的。算不到它名下的为 nil（那一页照旧说那一次自己的）。
    ///
    /// **控制器认得出是哪一台车机、而界面手里这一行认不出的**，照控制器认出的那一台（`carBehind(_:in:)`）：
    /// 车机热点、屏幕 DPI 读写的是它名下的那一份，不是「扫描到的车机」那把什么都不存的键。
    public func settingsCar(about receiver: ReceiverRow?, in snapshot: CastSnapshot) -> ReceiverRow? {
        if let known = carBehind(receiver, in: snapshot) { return known }
        if let receiver { return receiver }
        guard snapshot.session == nil, let failed = snapshot.failedPeer, let last = snapshot.lastReceiver,
            CarDataRegistry.peer(
                failed, belongsTo: ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity),
                lastReceiver: last)
        else { return nil }
        let peer = DiscoveredPeer(
            id: last.identity, name: last.name, sinkID: SinkID(last.sinkID), identity: last.identity)
        return ReceiverRow(peer: peer, isLastUsed: true)
    }

    /// 详情那一页说的这一台，控制器认出了是哪一台车机、界面手里的这一行却不带着它的身份时，交回照控制器认出
    /// 的那一台拼的一行；这一行自己就带着（或者控制器也认不出）为 nil。
    ///
    /// 连上车机的网之后对它多半在的地址试连找到的那一台，清单里那一行没有身份、来历是「试连 / 扫描」——照那
    /// 一行算，它名下什么都不存，那一页上车机热点是灰的「未设置」、没有「自动连接」，而热点其实存在那台车机
    /// 名下。控制器在握手里拿到了它的编号，知道它是谁：
    ///
    /// - 这一行就是正在投的那一台的端点：照投着的那一台（带着握手里报的身份）。
    /// - 没在投它了、清单里一台记着的车机挂着这一行（`CarEntry.receiver`：刚收场的那一次是在这个端点上、替它
    ///   投的）：照那一台。
    /// - 没有哪一行（这一次投屏还在暂定的那一台上：带着热点去连、还没在网络上找到车机），这一次是替清单里一台
    ///   记着的车机起的（那一项正挂着这一次投屏）：照那一台。
    ///
    /// 扫描整个网段找到、握手里也没报编号的那一种，控制器同样认不出：为 nil，照旧什么都不拿给它。
    func carBehind(_ receiver: ReceiverRow?, in snapshot: CastSnapshot) -> ReceiverRow? {
        let remembered = snapshot.cars.filter { $0.remembered && !$0.isBeingDeleted }
        guard let receiver else {
            guard let session = snapshot.session else { return nil }
            let car = remembered.first { car in
                switch car.activity {
                case .joiningHotspot, .locating, .session: return true
                case .none, .bluetooth, .retrying, .awaited, .ended: return false
                }
            }
            guard let car, let key = car.settingsKey, key != Self.wifiKey(for: session.peer) else {
                return nil
            }
            return receiverRow(for: car)
        }
        let shown = Self.wifiKey(for: receiver.peer)
        if let session = snapshot.session, session.peer.id == receiver.peer.id,
            session.peer.sinkID == receiver.peer.sinkID, session.peer.identity != nil,
            Self.keepsSettings(of: session.peer), Self.wifiKey(for: session.peer) != shown
        {
            return ReceiverRow(
                peer: session.peer, isLastUsed: snapshot.lastReceiver?.matches(session.peer) ?? false)
        }
        let car = remembered.first {
            $0.sinkID == receiver.peer.sinkID && $0.receiver?.peer.id == receiver.peer.id
        }
        guard let car, let key = car.settingsKey, key != shown else { return nil }
        return receiverRow(for: car)
    }

    /// 正在投车载界面、还在「等手机准备好」这一步（`.starting`，还没出第一帧）。
    public static func isWaitingForInCar(_ snapshot: CastSnapshot) -> Bool {
        guard let session = snapshot.session, session.source.isInCarInterface else { return false }
        if case .starting = session.phase { return true }
        return false
    }

    /// 换成关开 Wi‑Fi 的提示：等了好几秒还在等手机，源这会儿又没在重新连 Wi‑Fi（没连过，或者连过了手机还是没来）。
    /// 正在连的那几秒手机本来就断着网，这时候让用户去动控制中心反而会打断它。
    /// 只在手机连着 Wi‑Fi 时给：只开着个人热点的那一档手机根本没连 Wi‑Fi，关开它不相干——照那条路试过
    /// 那一遍，屏上等到的就是这一句。
    private static func offersInCarWaitHint(_ snapshot: CastSnapshot, waited: Bool) -> Bool {
        waited && isWaitingForInCar(snapshot) && phoneIsOnWiFi(snapshot)
            && snapshot.session?.sourceActivity.isReconnectingWiFi == false
            && snapshot.session?.sourceActivity.isSwitchingWiFi == false
    }

    /// 手机连着 Wi‑Fi（`en0` 上有局域网地址）。只开着个人热点、什么本地网络都没有，都不算。
    static func phoneIsOnWiFi(_ snapshot: CastSnapshot) -> Bool {
        snapshot.localAddresses.contains { $0.kind == .lan && $0.interfaceName == "en0" }
    }

    /// 这一次投屏会不会带上手机所连 Wi‑Fi 的名称和密码：内容源是车载界面，手机连着 Wi‑Fi（`en0`）。
    /// 和车载界面那一路挑地址的规矩一样（`SameDeviceLocalAddress.choose`：连着 Wi‑Fi 就走 Wi‑Fi、带名称和密码，
    /// 个人热点同时开着也一样；只有没连 Wi‑Fi 时才走热点、不带），有用例对着它核。
    /// 这一台记着的 Wi‑Fi 的键：`CarWiFiStore` 按它存，和画面尺寸、帧率是同一个。
    public static func wifiKey(for peer: DiscoveredPeer) -> String { ReceiverInterfaceSize.key(for: peer) }

    /// 投这一台要先填 Wi‑Fi：内容源要带 Wi‑Fi，这一台又没记过（不拿别的接收端的去试）。
    /// 不知道记没记（没有存取口、还没读到）时不拦。
    /// 名下存不下的那一台（`keepsSettings(of:)` 为假，扫描找到的车机）也不拦：填了存不下，下回还是没记过，
    /// 叫它先填只会每次都弹同一张白填的表单——照旧直接投，不带热点。
    static func needsWiFi(
        _ peer: DiscoveredPeer?, savedWiFi: [String: CarWiFiSummary]?, _ snapshot: CastSnapshot
    ) -> Bool {
        guard let peer, let savedWiFi, castsOverWiFi(snapshot), keepsSettings(of: peer) else { return false }
        return savedWiFi[wifiKey(for: peer)] == nil
    }

    /// 点「开始投屏」那一下怎么走。
    public enum StartStep: Sendable, Equatable {
        /// 直接开始。
        case cast
        /// 这一台要先填 Wi‑Fi：弹表单，存好再开始。
        case setWiFiFirst
        /// 冷启动那一瞬间各台的 Wi‑Fi 还没读出来：读完再判断，不当成有、也不当成没有。
        case readWiFiFirst
    }

    /// - Parameter wifiPending: 有存 Wi‑Fi 的地方、但还没读出来过（`CastViewModel` 刚启动、还没读到那一下）。
    public static func startStep(
        for peer: DiscoveredPeer, savedWiFi: [String: CarWiFiSummary]?, wifiPending: Bool,
        _ snapshot: CastSnapshot
    ) -> StartStep {
        guard castsOverWiFi(snapshot) else { return .cast }
        if wifiPending { return .readWiFiFirst }
        return needsWiFi(peer, savedWiFi: savedWiFi, snapshot) ? .setWiFiFirst : .cast
    }

    /// Wi‑Fi 对不上的两种失败：首页那一行先给改 Wi‑Fi，不给「重试」。
    static let wifiFailures: [CastFailure.Reason] = [.wifiNameMismatch, .wifiCredentialsFailed]
    /// 详情里在「重试」前面给一个改 Wi‑Fi 的按钮的失败：建议里头一件就是去改 Wi‑Fi（重连超时与回热点未连回也在详情里保留改密码备选）。
    static let wifiFixable: [CastFailure.Reason] =
        [
            .phoneDidNotConnect, .phoneDidNotConnectOnHotspot, .wifiRejoinTimedOut,
            .wifiRejoinedWithoutConnection,
        ] + wifiFailures

    public static func castsOverWiFi(_ snapshot: CastSnapshot) -> Bool {
        guard snapshot.selectedSource == SourceID("carplay.same-device") else { return false }
        return phoneIsOnWiFi(snapshot)
    }

    /// 要先填 Wi‑Fi：不带的话手机不会来连，点了也是白等 45 秒。所以开始、重试都换成「设置车机热点」，
    /// 没在投的那一句说为什么；投着的照旧能停。
    private func requiringWiFi(_ row: CastHomeRow, forBrowser: Bool = false) -> CastHomeRow {
        let needed = forBrowser ? copy.browserWiFiNeeded : copy.wifiNeeded
        switch row.action {
        case .start:
            return CastHomeRow(
                id: row.id, receiver: row.receiver, title: row.title, subtitle: needed,
                state: row.state,
                action: .setWiFi, canAct: true)
        case .retry:
            return CastHomeRow(
                id: row.id, receiver: row.receiver, title: row.title, subtitle: row.subtitle,
                state: row.state,
                action: .setWiFi, canAct: true)
        // 没在投、按钮已经是改 Wi‑Fi 的只有一种：名称对不上被按住的那一台。存着的 Wi‑Fi 又没了（忽略过、钥匙串读不出），
        // 就和详情一样先说要填——那一句「上次 Wi‑Fi 名称不一致」对着一台没存 Wi‑Fi 的车机说不通
        case .setWiFi where row.state == .idle:
            return CastHomeRow(
                id: row.id, receiver: row.receiver, title: row.title, subtitle: needed,
                state: row.state,
                action: .setWiFi, canAct: true)
        case .stop, .setWiFi, .stopWaiting, .chooseCertificate:
            return row
        }
    }

    /// 两台同名时光看名字分不出来：没在投、点了就开始的那几行，在那一句后面带上地址。
    static func tellingApartSameNames(_ rows: [CastHomeRow]) -> [CastHomeRow] {
        let counts = Dictionary(rows.map { ($0.title, 1) }, uniquingKeysWith: +)
        return rows.map { row in
            guard counts[row.title, default: 0] > 1, row.state == .idle, row.action == .start,
                let peer = row.receiver?.peer, let host = hostAndPort(peer.id)?.host
            else { return row }
            return CastHomeRow(
                id: row.id, receiver: row.receiver, title: row.title, subtitle: "\(row.subtitle) · \(host)",
                state: row.state, action: row.action, canAct: row.canAct)
        }
    }

    /// 存好 Wi‑Fi 后在等的是不是这一台（`CastSnapshot.awaitedReceiver`）；不是这一台、没在等时为 nil。
    static func awaitedState(of peer: DiscoveredPeer, _ snapshot: CastSnapshot) -> AwaitedReceiver.State? {
        guard let awaited = snapshot.awaitedReceiver, isSameReceiver(awaited.peer, peer) else { return nil }
        return awaited.state
    }

    /// 详情说的是不是这一台：正在投的，或者没在投时刚失败的那一台。
    private static func isAbout(_ peer: DiscoveredPeer, _ snapshot: CastSnapshot) -> Bool {
        if let session = snapshot.session { return isSameReceiver(session.peer, peer) }
        guard snapshot.lastFailure != nil, let failed = snapshot.failedPeer else { return false }
        return isSameReceiver(failed, peer)
    }

    // MARK: 一行

    private func homeRow(
        _ row: ReceiverRow, snapshot: CastSnapshot, viewers: Int?,
        savedWiFi: [String: CarWiFiSummary]? = nil
    ) -> CastHomeRow {
        if let session = snapshot.session, Self.isSameReceiver(session.peer, row.peer) {
            let line = sessionLine(session, viewers: viewers, savedWiFi: savedWiFi)
            return CastHomeRow(
                id: row.peer.id, receiver: row, title: displayName(of: row.peer), subtitle: line.text,
                state: line.state, action: .stop, canAct: true)
        }
        if snapshot.session == nil, let retrying = snapshot.autoRetry,
            Self.isSameReceiver(retrying.peer, row.peer)
        {
            return autoRetryRow(retrying, listed: row)
        }
        if snapshot.session == nil, let failure = snapshot.lastFailure, let failed = snapshot.failedPeer,
            Self.isSameReceiver(failed, row.peer)
        {
            return failedRow(failure, peer: row.peer, receiver: row, snapshot: snapshot, savedWiFi: savedWiFi)
        }
        // 上一次是车机那边自己停的：直说。它还在列表里、却没有自动连回去，要看得出为什么。
        if Self.stoppedByReceiver(row.peer, snapshot) {
            return CastHomeRow(
                id: row.peer.id, receiver: row, title: displayName(of: row.peer),
                subtitle: copy.receiverAskedToStop, state: .idle, action: .start, canAct: true)
        }
        // 没存 Wi‑Fi 的「需要先设置…」排在这一句前面（随后的 `wifiFirst` 换掉 `.start` 那一种）
        if let held = Self.heldReason(of: row.peer, snapshot) {
            let forBrowser = ReceiverStyle.of(row.peer.sinkID).group == .web
            let fixesWiFi = held == .wifiNameMismatch && !forBrowser
            return CastHomeRow(
                id: row.peer.id, receiver: row, title: displayName(of: row.peer),
                subtitle: copy.autoConnectHeld(held, forBrowser: forBrowser),
                state: .idle, action: fixesWiFi ? .setWiFi : .start,
                canAct: fixesWiFi || snapshot.session == nil)
        }
        return CastHomeRow(
            id: row.peer.id, receiver: row, title: displayName(of: row.peer), subtitle: idleSubtitle(of: row),
            state: .idle, action: .start, canAct: snapshot.session == nil)
    }

    /// 没在投，而上一次投的就是这一台、是它自己要求停的（`SessionEnding.Cause.receiverAskedToStop`），那之后的
    /// 十分钟还按着（`CastSnapshot.autoConnectPausedByHand`）。开始新的一次投屏时 `lastEnding` 清掉，这一句也就
    /// 没了；十分钟放开了（满了、App 从后台回到前台）也不再说——这时它一出现就会自动连。
    static func stoppedByReceiver(_ peer: DiscoveredPeer, _ snapshot: CastSnapshot) -> Bool {
        guard snapshot.session == nil, snapshot.autoConnectPausedByHand, let ending = snapshot.lastEnding,
            ending.cause == .receiverAskedToStop
        else { return false }
        return isSameReceiver(ending.peer, peer)
    }

    /// 这一台为什么被按住、再出现也不自动连（只管一直留在前台的那一段）；没被按住为 nil。
    static func heldReason(of peer: DiscoveredPeer, _ snapshot: CastSnapshot) -> AutoConnectHoldOffs.Why? {
        snapshot.autoConnectHolds[ReceiverInterfaceSize.key(for: peer)]
    }

    /// 详情里那一句建议照失败卡里同一种原因的说（按住的就是那两种失败）。
    static func failureReason(of why: AutoConnectHoldOffs.Why) -> CastFailure.Reason {
        switch why {
        case .wifiNameMismatch: return .wifiNameMismatch
        case .receiverNotActivated: return .receiverNotActivated
        }
    }

    /// 没在投时那一句：车机有可说的（上次连接、按地址找到的）就说，没有就「未在投屏」。
    /// 浏览器的说明放在那一组的页脚，这里只说状态。
    private func idleSubtitle(of row: ReceiverRow) -> String {
        guard ReceiverStyle.of(row.peer.sinkID).group != .web else { return copy.notCasting }
        return subtitle(of: row) ?? copy.notCasting
    }

    /// 正在投的、刚失败的那台不在列表里了（手填的地址、下线了）：补一行，进度和失败照样有地方说。
    private func unlistedRow(
        _ snapshot: CastSnapshot, listed: [ReceiverRow], viewers: Int?,
        savedWiFi: [String: CarWiFiSummary]? = nil
    ) -> CastHomeRow? {
        let isListed = { (peer: DiscoveredPeer) in listed.contains { Self.isSameReceiver($0.peer, peer) } }
        if let session = snapshot.session {
            guard !isListed(session.peer) else { return nil }
            let line = sessionLine(session, viewers: viewers, savedWiFi: savedWiFi)
            return CastHomeRow(
                id: session.peer.id, receiver: nil, title: displayName(of: session.peer), subtitle: line.text,
                state: line.state, action: .stop, canAct: true)
        }
        if let retrying = snapshot.autoRetry {
            return isListed(retrying.peer) ? nil : autoRetryRow(retrying, listed: nil)
        }
        guard let failure = snapshot.lastFailure, let failed = snapshot.failedPeer, !isListed(failed) else {
            return nil
        }
        return failedRow(failure, peer: failed, receiver: nil, snapshot: snapshot, savedWiFi: savedWiFi)
    }

    /// 上一次没成、App 不等人点自己接着办的那一段（`CastSnapshot.autoRetry`）里那一台的那一行：不说「失败 + 重试」，
    /// 说此刻在干什么，转圈，按钮是「停止投屏」——点了这一段就到此为止（`CastController.stopCasting()`）。
    /// 开始、再试、停下都只换字，行不跳。它此刻在清单里就是清单里那一行（`listed`），不在就补一行。
    private func autoRetryRow(_ retrying: AutoRetry, listed: ReceiverRow?) -> CastHomeRow {
        let peer = listed?.peer ?? retrying.peer
        return CastHomeRow(
            id: peer.id, receiver: listed, title: displayName(of: peer),
            subtitle: autoRetryLine(retrying.step), state: .busy, action: .stop, canAct: true)
    }

    /// 那一段此刻在干什么的那一句。正经蓝牙向车机要的那一段，走到哪一步平常由最前面那一组照蓝牙连接器报的说
    /// （`homeWithBluetoothCar`）；这里的一句是那一组还没接上话的那一下、和详情顶上说的。
    func autoRetryLine(_ step: AutoRetry.Step) -> String {
        switch step {
        case .waiting(let seconds): return copy.autoRetryIn(seconds: seconds)
        case .searchingForCar: return copy.autoRetrySearching
        case .askingCarOverBluetooth: return copy.bluetoothSearching
        }
    }

    private func failedRow(
        _ failure: CastFailure, peer: DiscoveredPeer, receiver: ReceiverRow?, snapshot: CastSnapshot,
        savedWiFi: [String: CarWiFiSummary]? = nil
    ) -> CastHomeRow {
        let retry = Self.retryTarget(failedPeer: snapshot.failedPeer, receivers: snapshot.receivers)
        // 存好 Wi‑Fi 时它不在列表里：转圈等它重新出现，按钮「取消」；一分钟没等到，那一句换掉
        let awaited = Self.awaitedState(of: peer, snapshot)
        if awaited == .waiting {
            return CastHomeRow(
                id: peer.id, receiver: receiver, title: displayName(of: peer),
                subtitle: copy.awaitingReceiver,
                state: .busy, action: .stopWaiting, canAct: true)
        }
        let savedName = savedWiFi?[Self.wifiKey(for: peer)]?.networkName
        return CastHomeRow(
            id: peer.id, receiver: receiver, title: displayName(of: peer),
            subtitle: awaited == .timedOut
                ? copy.awaitTimedOut
                : reasonLine(failure, peer: snapshot.failedPeer, savedWiFiName: savedName),
            state: .failed, action: retry.map { .retry($0) } ?? .start,
            canAct: retry != nil || receiver != nil)
    }

    /// 投着的那一行下面那一句，和它的状态。
    /// - Parameter frameRate: 投着时写不写帧率（首页那张卡上不写）。
    private func sessionLine(
        _ session: SessionSnapshot, viewers: Int?, frameRate: Bool = true,
        savedWiFi: [String: CarWiFiSummary]? = nil
    ) -> (
        text: String, state: CastHomeRow.State
    ) {
        let switchingName = savedWiFi?[Self.wifiKey(for: session.peer)]?.networkName
        let status = status(of: session, viewers: viewers, switchingWiFiName: switchingName)
        if session.sourceActivity.isRecallingPhone { return (status.title, .recovering) }
        if session.sourceActivity.isSwitchingWiFi || session.sourceActivity.isReconnectingWiFi
            || Self.isRejoiningCarAfterWiFi(session)
        {
            return (status.title, .busy)
        }
        switch session.phase {
        case .connecting, .starting:
            return (status.title, .busy)
        // 蓝牙一键开投头一次等网络：手机正在连车机热点，是进度，不是断了在等。
        case .waitingForLink where session.peer.origin == .bluetooth && session.throughput.totalFrames == 0:
            return (status.title, .busy)
        case .reconnecting, .waitingForLink:
            return (status.title, .recovering)
        case .streaming where session.presence == .away:
            return (status.title, .away)
        case .streaming(let format):
            // 这一句是单行、放不下就截尾。车机把声音切走了：只说这件事，不带尺寸——三段拼在一起放不下，被截掉的
            // 正是末尾这一段。尺寸在详情的连接诊断里。
            if session.audio == .displaced {
                return ([status.title, copy.audioState(.displaced)].joined(separator: " · "), .live)
            }
            // 一行放得下：分辨率和帧率，编码格式在详情里
            var parts = [status.title]
            if ReceiverStyle.of(session.peer.sinkID).group != .web {
                let size = "\(format.width) × \(format.height)"
                parts.append(frameRate ? "\(size) · \(copy.framesPerSecond(String(format.fps)))" : size)
            }
            return (parts.joined(separator: " · "), .live)
        }
    }

    /// 失败的那一句：原因，不带句号。`peer` 是失败的那一台：从蓝牙那一组开的、或浏览器模式下有几项换一句。
    private func reasonLine(
        _ failure: CastFailure, peer: DiscoveredPeer?, savedWiFiName: String? = nil
    ) -> String {
        let forBrowser = peer.map { ReceiverStyle.of($0.sinkID).group == .web } ?? false
        var text = copy.reasonMessage(
            failure.reason, overBluetooth: peer?.origin == .bluetooth, forBrowser: forBrowser,
            networkName: forBrowser ? savedWiFiName : nil)
        while let last = text.last, last == "。" || last == "." { text.removeLast() }
        return text
    }

    /// 画面和声音的读数。
    private func numbers(of session: SessionSnapshot) -> [CastHistoryDetail.Row] {
        guard let format = Self.format(of: session.phase) else { return [] }
        var rows = [
            CastHistoryDetail.Row(title: copy.resolution, value: "\(format.width) × \(format.height)"),
            CastHistoryDetail.Row(title: copy.frameRate, value: copy.framesPerSecond(String(format.fps))),
            CastHistoryDetail.Row(title: copy.codec, value: Self.codecName(format.videoCodec)),
            CastHistoryDetail.Row(
                title: copy.sentBitrate, value: Self.bitrateText(session.throughput.bitsPerSecond)),
        ]
        if case .streaming = session.phase {
            rows.append(
                CastHistoryDetail.Row(title: copy.audioSection, value: copy.audioState(session.audio)))
        }
        return rows
    }
}
