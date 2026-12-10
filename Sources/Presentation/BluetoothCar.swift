import CastLinkAppCore
import CastLinkCore
import CastLinkPorts

/// 首页「蓝牙听到车机」那一组：一行状态（车机名字，下面一句）、
/// 单独一行按钮、下面一段说明。和一台车机那一组一个样子，开始、停止时只换字，行不跳。
///
/// 这一组只管「从用户点了到拿到车机热点」这一段；拿到之后是一次平常的投屏，首页上换成那一次投屏自己的那一组
/// （车机名字还是蓝牙里听到的那个，「正在连接车机热点」那一句见 `CastPresentation.status(of:viewers:)`）。
public struct BluetoothCarCard: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// 「开始投屏」：连车机蓝牙、请它准备热点。
        case start
        /// 「停止投屏」：还没拿到热点，当场断开蓝牙。
        case stop
        /// 「重试」：再经蓝牙走一遍（界面直接叫蓝牙连接器）。这一组说的不是上次用的那一台时用它。
        case retry
        /// 「开始投屏」：上次用的那一台没找到、手机不在它的网络上（`CastPresentation.carsAtHome`）。点了由
        /// 控制器看着办：它名下存着热点就请系统去连，没存着经蓝牙向车机要
        /// （`CastController.castToLastReceiverJoiningItsHotspot`）。
        case joinAndCast
        /// 「重试」，走的是 `joinAndCast` 那条路：这一组说的是上次用的那一台时，没成之后的「重试」都是它——和
        /// 「开始投屏」同一个入口、同一条规矩（蓝牙里听得到就先向车机取一遍热点，取不到用存着的；听不到直接用
        /// 存着的）。直接叫连接器的 `retry` 没取到就停在「没要到」，存着的那一份用不上。
        case retryJoin
    }

    /// 车机广播里的名字；没带名字的是「车机」。
    public let title: String
    /// 名字下面那一句，只占一行。
    public let subtitle: String
    /// 左边画什么：没点是车机的图示，办着转圈，没成叹号。
    public let state: CastHomeRow.State
    public let action: Action
    /// 那一组下面的说明：没点时说点了会发生什么，没成时说接下来可以怎么办；办着的时候没有。
    public let footer: String?
    /// 点状态那一行进哪一行的详情（首页各行的 `CastHomeRow.id`）。平常是 nil：这一组还没有一次投屏，不是能点进去的；
    /// 只有并进来了一次没成的投屏时有（`CastPresentation.homeWithBluetoothCar`），那一次的连接诊断、投屏记录从这里进。
    public let detailRowID: String?
    /// 蓝牙没要到热点、而这一组说的是网络上找到的那台车机（`homeWithBluetoothCar` 并进来的）：多给一个「填写热点
    /// 名称和密码」，填的是这一台（蓝牙要不到才出表单，表单不自己弹）。别的时候为 nil。
    public let fillsHotspotFor: ReceiverRow?
    /// 那一行按钮点不点得了。「开始投屏」不看手机此刻连着哪个网——手机去连车机热点是开始之后的事。只在首页
    /// 那张车机表里有灰的时候：另一台车机正在投、正在办（一次只办一台），或者这一台正在删。
    public let canAct: Bool
    /// 点状态那一行进哪一台车机的详情（它名下那几样设置的键，`CastPresentation.wifiKey(for:)`）。这一组在替上次用的
    /// 那一台说话、又没在办的时候有：它此刻不在清单里，名下的车机热点、屏幕 DPI、帧率上限照样看得见、改得了，
    /// 不用先开始投屏（`CastPresentation.carDetails(forKey:in:)`）。有 `detailRowID` 时为 nil——那一次的详情里
    /// 就有这一台的设置；只是蓝牙里听到、认不出是哪一台的也为 nil——它名下什么都没有。
    public let detailCarKey: String?

    public init(
        title: String, subtitle: String, state: CastHomeRow.State, action: Action, footer: String?,
        detailRowID: String? = nil, fillsHotspotFor: ReceiverRow? = nil, canAct: Bool = true,
        detailCarKey: String? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.state = state
        self.action = action
        self.footer = footer
        self.detailRowID = detailRowID
        self.fillsHotspotFor = fillsHotspotFor
        self.canAct = canAct
        self.detailCarKey = detailCarKey
    }

    /// 状态那一行换一句（给了页脚的连页脚一起换），别的照旧。
    func saying(_ subtitle: String, footer other: String? = nil) -> BluetoothCarCard {
        BluetoothCarCard(
            title: title, subtitle: subtitle, state: state, action: action, footer: other ?? footer,
            detailRowID: detailRowID, fillsHotspotFor: fillsHotspotFor, canAct: canAct,
            detailCarKey: detailCarKey)
    }

    /// 不给「填写热点名称和密码」，别的照旧。
    func withoutTheHotspotForm() -> BluetoothCarCard {
        BluetoothCarCard(
            title: title, subtitle: subtitle, state: state, action: action, footer: footer,
            detailRowID: detailRowID, fillsHotspotFor: nil, canAct: canAct, detailCarKey: detailCarKey)
    }

    /// 换一个名字、多一个「填写热点名称和密码」，别的照旧。
    func named(_ title: String, fillingHotspotFor row: ReceiverRow? = nil) -> BluetoothCarCard {
        BluetoothCarCard(
            title: title, subtitle: subtitle, state: state, action: action, footer: footer,
            detailRowID: detailRowID, fillsHotspotFor: row ?? fillsHotspotFor, canAct: canAct,
            detailCarKey: detailCarKey)
    }

    /// 「填写热点名称和密码」填的换成这一台（nil 是不给这个按钮），别的照旧。
    func fillingHotspot(for row: ReceiverRow?) -> BluetoothCarCard {
        BluetoothCarCard(
            title: title, subtitle: subtitle, state: state, action: action, footer: footer,
            detailRowID: detailRowID, fillsHotspotFor: row, canAct: canAct, detailCarKey: detailCarKey)
    }

    /// 「重试」改走「连接车机热点并投屏」那条路（`Action.retryJoin`）；别的按钮照旧。
    func retryingByJoining() -> BluetoothCarCard {
        guard action == .retry else { return self }
        return BluetoothCarCard(
            title: title, subtitle: subtitle, state: state, action: .retryJoin, footer: footer,
            detailRowID: detailRowID, fillsHotspotFor: fillsHotspotFor, canAct: canAct,
            detailCarKey: detailCarKey)
    }

    /// 状态那一行进这把键那一台车机的详情。已经能进某一次详情的照旧进那一次（那一页里就有这一台的设置）。
    func openingCar(_ key: String) -> BluetoothCarCard {
        guard detailRowID == nil else { return self }
        return BluetoothCarCard(
            title: title, subtitle: subtitle, state: state, action: action, footer: footer,
            fillsHotspotFor: fillsHotspotFor, canAct: canAct, detailCarKey: key)
    }
}

/// 首页「扫描整个网段」那一组此刻是哪一种样子（`ReceiverScanGroup.offer`）。只有这一个按钮：点一下就找整个网段，
/// 没有先找一小圈的那一步。
public enum ReceiverScanOffer: Sendable, Equatable {
    /// 按钮「扫描整个网段」。
    case offer
    /// 正找着：一行带进度，按钮是「停止扫描」。
    case scanningWholeNetwork(tried: Int, total: Int)
    /// 找完了一台没找到：按钮照旧，页脚写「未扫描到车机。」。
    case nothingFound
}

/// 首页「扫描整个网段」那一组照着画的东西：字都在这里定好，视图只管摆。
public struct ReceiverScanGroup: Sendable, Equatable {
    /// 那个按钮点了做什么。
    public enum Tap: Sendable, Equatable {
        /// 找一遍整个网段（`CastController.scanForReceivers()`）。
        case scan
        /// 停下正找着的那一遍（`CastController.stopScanningForReceivers()`）。
        case stop
    }

    public let offer: ReceiverScanOffer
    /// 转圈的那一行写什么；没在找为 nil。
    public let progress: String?
    /// 按钮上的字；没有按钮为 nil（和 `tap` 同有同无）。
    public let button: String?
    public let tap: Tap?
    /// 那一组下面的一句；没有为 nil。
    public let footer: String?

    public init(
        offer: ReceiverScanOffer, progress: String? = nil, button: String? = nil, tap: Tap? = nil,
        footer: String? = nil
    ) {
        self.offer = offer
        self.progress = progress
        self.button = button
        self.tap = tap
        self.footer = footer
    }
}

/// 首页车机那几组下面的「添加车机」那一行：手填一台没用过的车机的热点，带着去连、找到就投
/// （`CastController.castToANewCar`）。
public struct AddCarRow: Sendable, Equatable {
    public let title: String
    /// 点不点得了：有车机在投、蓝牙那一头在办时点不了（一次只办一台）。
    public let canAct: Bool

    public init(title: String, canAct: Bool) {
        self.title = title
        self.canAct = canAct
    }
}

/// 首页上车机那几组合在一起摆什么（`CastPresentation.carsAtHome`；只合「蓝牙听到车机」那一组的是
/// `CastPresentation.homeWithBluetoothCar`）。
public struct BluetoothCarHome: Sendable, Equatable {
    /// 最前面那一组；不摆为 nil。
    public let card: BluetoothCarCard?
    /// 车机一台一组（`CastHome.rows`，可能少了一行，见 `homeWithBluetoothCar`）。
    public let rows: [CastHomeRow]
    /// `CastHome.fallbacks`，同上。
    public let fallbacks: [CastHomeRow]
    /// 画不画「正在搜索车机」那一行：清单空着（`CastHome.searching`）、又真在找（`showsSearchingInTitle`）的时候。
    /// 上次用的那一台没找到、最前面那一组在替它说话的时候不画（`carsAtHome`）——用户看得见自己的车和该做什么。
    /// 在不在找由主标题右边的转圈说，这一行是清单空着时的那一句话和它下面怎么连的提示，自己不转圈。
    public let searching: Bool
    /// 车机那几组下面另说的一句；没有为 nil。两种：正等手机连上车机热点的那一段（最多等多久、连上了自己开投）；
    /// 手机的个人热点开着（`carsAtHome`）。前一种在的时候只说前一种。
    public let notice: String?
    /// 「扫描整个网段」那一组摆成什么样；不摆为 nil（`CastPresentation.scanGroup`）。
    public let scan: ReceiverScanGroup?
    /// 「正在搜索车机」那一行这时写成什么：手机的蓝牙关着 / 没允许时带上原因（「正在搜索车机（蓝牙已关闭）」）；
    /// 平常为 nil，界面写平常那一句。只在 `searching` 时有。
    public let searchingLine: String?
    /// 首页那张车机表（`CastPresentation.carTable`）：有它时界面照它画车机那几组，不再画 `card` 和 `rows`
    /// （`fallbacks`、`notice`、`scan` 照旧）。不摆为 nil。
    public let table: [CarTableGroup]?
    /// 没允许这个 App 用蓝牙时首页上带箭头的那一句摆在哪；不摆为 nil。
    public let bluetoothPermission: HomeBluetoothPermission?
    /// 车机那几组下面的「添加车机」那一行；不摆为 nil。
    public let addCar: AddCarRow?

    public init(
        card: BluetoothCarCard?, rows: [CastHomeRow], fallbacks: [CastHomeRow], searching: Bool = false,
        notice: String? = nil, scan: ReceiverScanGroup? = nil, searchingLine: String? = nil,
        table: [CarTableGroup]? = nil, bluetoothPermission: HomeBluetoothPermission? = nil,
        addCar: AddCarRow? = nil
    ) {
        self.addCar = addCar
        self.card = card
        self.rows = rows
        self.fallbacks = fallbacks
        self.searching = searching
        self.notice = notice
        self.scan = scan
        self.searchingLine = searchingLine
        self.table = table
        self.bluetoothPermission = bluetoothPermission
    }
}

/// 没允许这个 App 用蓝牙时，首页上说这件事的那一句自己带箭头：点了去系统设置里这个 App 的那一页（系统不会再弹
/// 许可框，只能去那里开），和车机那一页页顶、「设置」页最上面那一行去的是同一处。蓝牙只是关着时没有（系统
/// 开关，App 跳不过去）。
public enum HomeBluetoothPermission: Sendable, Equatable {
    /// 清单空着：「正在搜索车机（未允许使用蓝牙）」那一行整行可点、右端带箭头。
    case onTheSearchingLine
    /// 车机表摆着：表下面单独一行，写这一句，右端带箭头。这时表里上次用的那一台那一行不再带这半句，免得
    /// 一屏说两遍。
    case below(String)
}

/// 「蓝牙：未允许使用 ›」那一行：点了去系统设置里这个 App 的那一页——系统不会再弹许可框，只能去那里开。
public struct BluetoothPermissionRow: Sendable, Equatable {
    public let title: String
    public let value: String

    public init(title: String, value: String) {
        self.title = title
        self.value = value
    }
}

extension CastPresentation {
    /// 同一台车不摆两组。从蓝牙那一组开的投屏没成（手机没连上车机热点、
    /// 连上了没找到车机）之后，首页留着那台暂定的接收端的一行——写着没成的原因、按钮是灰的（它没有地址，重试不了）；
    /// 这时蓝牙又听到了车机，那一组也出来：同一台车，一组说没成、一组叫人开始。收成一组：
    ///
    /// - 蓝牙那一组在的时候，暂定那一台留下的那一行不再单独出现。
    /// - 那一组还只是「听到了」：把刚才那一次没成的那一句写在这一组里，左边是叹号，按钮是「重试」（再走一遍蓝牙），
    ///   点那一行进那一次的详情。页脚说这一次怎么办：手机没连上车机热点的，退回手动怎么连（比那一次自己的建议多说了
    ///   在哪里连、连上之后车机会出现在这里）；说了「未找到车机」的，这时蓝牙已经听到了它，说已经发现了、请重试
    ///   （那一次自己的建议说的是它可能不在附近）；别的原因照那一次失败自己的建议——连上了却没找到车机的那一种，再叫人
    ///   去连热点就指错了方向。用户又点了、正在办或者这一回在蓝牙那一段就没成：那一组说它自己的话。
    /// - 蓝牙那一组不在（没再听到车机、选了别的协议）：那一行照旧，只有它说得出刚才为什么没成。
    /// - 没成的是网络上找到的车机（哪怕它已经不在列表里、留下的那一行也没有地址）：和蓝牙那一组不相干，什么都不动——
    ///   蓝牙里听到的和网络上那一台对不上是不是同一台，不替它认。
    ///
    /// 正在投的时候蓝牙那一组本来就不摆（`bluetoothCar`），这里不另外判断。
    ///
    /// **网络上找到的那台车机，用户点了它、正经蓝牙向它要热点**（新的连接流程：这台车机
    /// 名下没存着热点，试投没等来手机、或者手机不在它的网段上）：蓝牙那一组在办着、或者没要到的时候，说的就是
    /// 这一台——它自己的那一行（没在投的、刚才试投没成的）不再单独出现，那一组用它的名字；没要到的时候那一组多给
    /// 一个「填写热点名称和密码」（`BluetoothCarCard.fillsHotspotFor`）。认哪一台：刚才没成的那一台还在清单里就是
    /// 它；不然清单里这一种协议只有一台时是那一台；有好几台认不出来的不并。蓝牙那一组只是「听到了」的不并
    /// （那时车机在清单里的话那一组本来就不摆）。
    ///
    /// **App 不等人点、自己换到蓝牙去要的那一段**（`AutoRetry.Step.askingCarOverBluetooth`）同样并成一组：要的是
    /// 哪一台快照里写着，不用猜，它此刻不在清单里也认（没成之后车机常从清单里消失一两秒）。蓝牙那一组还没接上话
    /// 的那一下，那一台自己那一行先说着（`CastPresentation.autoRetryLine`）。
    public func homeWithBluetoothCar(
        _ card: BluetoothCarCard?, home: CastHome, snapshot: CastSnapshot
    ) -> BluetoothCarHome {
        if let card, card.action != .start, let own = Self.rowAskedOverBluetooth(home, snapshot) {
            // 没要到的时候名字那一行点进这台车机的详情（它在清单里，那一页有它名下的车机热点）：没成之后总有
            // 地方看、改这台车机的热点。办着的时候不给进。
            let merged = BluetoothCarCard(
                title: own.title, subtitle: card.subtitle, state: card.state, action: card.action,
                footer: card.footer, detailRowID: card.detailRowID ?? (card.state == .failed ? own.id : nil),
                fillsHotspotFor: card.state == .failed ? own.receiver : nil)
            return BluetoothCarHome(
                card: merged, rows: home.rows.filter { $0.id != own.id },
                fallbacks: home.fallbacks.filter { $0.id != own.id }, searching: home.searching)
        }
        guard let card, let failed = snapshot.failedPeer, failed.origin == .bluetooth
        else {
            return BluetoothCarHome(
                card: card, rows: home.rows, fallbacks: home.fallbacks, searching: home.searching)
        }
        let isLeftover = { (row: CastHomeRow) in row.id == failed.id && row.receiver == nil }
        let leftover = (home.rows + home.fallbacks).first(where: isLeftover)
        let rows = home.rows.filter { !isLeftover($0) }
        let fallbacks = home.fallbacks.filter { !isLeftover($0) }
        guard card.action == .start, let leftover, leftover.state == .failed else {
            return BluetoothCarHome(card: card, rows: rows, fallbacks: fallbacks, searching: home.searching)
        }
        // 留下的是「未找到车机」、蓝牙这时听到了车机：那一次自己的建议说的是它可能不在附近或者没开机，和此刻对不上。
        let footer =
            snapshot.lastFailure?.reason == .carNotFound
            ? copy.carHeardAfterNotFound : adviceAfterTheCastFromBluetoothFailed(snapshot)
        let merged = BluetoothCarCard(
            title: card.title, subtitle: leftover.subtitle, state: .failed, action: .retry,
            footer: footer, detailRowID: leftover.id)
        return BluetoothCarHome(card: merged, rows: rows, fallbacks: fallbacks, searching: home.searching)
    }

    /// 暂定的那一台（蓝牙拿到热点、或者带着存着的热点去连的那一次）没成之后，那一组的页脚说这一次怎么办；
    /// 与详情里的建议保持同一口径（含 `phoneHasNoLocalNetwork`）。
    private func adviceAfterTheCastFromBluetoothFailed(_ snapshot: CastSnapshot) -> String {
        let advice = snapshot.lastFailure.map { failure in
            self.failure(
                failure, receiver: snapshot.failedPeer, identity: snapshot.accessoryIdentity,
                carJustAnswered: snapshot.lastEnding?.hotspotCameOverBluetooth ?? false
            ).suggestion
        }
        return advice ?? copy.bluetoothManualAdvice
    }

    /// 首页车机那几组合起来摆什么——界面只叫这一个。在 `bluetoothCar`、`homeWithBluetoothCar` 之上再办两件
    /// （按蓝牙与 Wi‑Fi 连接状态合并展示）：
    ///
    /// **上次用的那一台没找到，也留着它那一组**（原来首页只剩一个「正在搜索车机」）：用户一打开就看得见自己的车、
    /// 手机在不在它的网络上、该做什么。只在这些都成立时：组合根接了蓝牙这件事（`connection != nil`）、选的投屏
    /// 协议是亿连、上次用的就是这一种、首页此刻是「正在搜索车机」（清单空着、没在投、没在等哪一台、权限和证书
    /// 都没拦着）。它那一组就是最前面那一组（和蓝牙那一组同一个位置、同一个样子），名字用上次那一台的：
    ///
    /// - 手机不在它的网络上（在不在照它上次出画面时的端点算，`CastSnapshot.lastReceiverEndpoint`；没记过端点的
    ///   算不在）：只有名字、「上次连接」和一个「开始投屏」，和网络上发现的那一台一个样子——怎么连到它由 App 去办，
    ///   不写出来，也不叫人自己去连热点。蓝牙这时听到了车机也是这一组：同一个按钮，存着热点的直接请系统去连，
    ///   不用先绕蓝牙。
    /// - 手机在它的网络上、蓝牙没听到车机：「已连接车机热点，未发现车机」+「开始投屏」（点得了：车机常常不报到，
    ///   点了直接去连它），页脚「请在车机上打开投屏应用。」蓝牙听到了车机的照旧是蓝牙那一组，「正在搜索车机」也照旧。
    /// - 蓝牙正办着、没要到：还是蓝牙那一组说它自己的话，名字换成上次那一台的；没要到时多一个「填写热点名称和
    ///   密码」（填的是上次那一台）。
    /// - 刚才那一次（带着存着的热点去连、蓝牙拿到热点之后）没成：蓝牙听到了车机的照 `homeWithBluetoothCar` 并，
    ///   多一个「填写热点名称和密码」；没听到的也并成一组。
    /// - **这一组没成之后的「重试」都走「连接车机热点并投屏」那条路**（`BluetoothCarCard.Action.retryJoin`），蓝牙
    ///   听没听到、是蓝牙那一段没要到还是那一次投屏没成都一样：和「开始投屏」同一条规矩。
    ///
    /// **这一组替它说话、又没在办的时候，名字那一行点进它的详情**（`BluetoothCarCard.detailCarKey`）：它名下的车机
    /// 热点、屏幕 DPI、帧率上限按它的键存取，不靠它此刻在清单里，所以不用先开始投屏、车不在跟前也进得去。
    ///
    /// 这一组替它说话的时候不另画「正在搜索车机」（`BluetoothCarHome.searching`）。两台车的人（上次用的是另一台）
    /// 这一组的名字会是另一台的：蓝牙里听到的和上次那一台对不上是不是同一台，头一下带着存着的热点去连不上，
    /// 「重试」就经蓝牙向眼前这一台要。
    ///
    /// **一次只办一台**：最前面那一组正办着（经蓝牙向车机要热点，还没有哪一次投屏）的时候，别的车机的「开始投屏」
    /// 「重试」灰着，和正在投一台时同一条规矩——先停这一组，再开始那一台。不灰的话点了别的一台，蓝牙那一头还在
    /// 要热点、要到了接着去连，两头同时在办。那一组没在办（听到了、没要到停下了）的时候不拦。点了是弹表单、选文件的
    /// 那几种按钮（设置车机热点、导入证书）不在内。详情页里同一条规矩（`castDetail` 的 `bluetoothIsAsking`）。
    ///
    /// **手机的个人热点开着**：车机记着手机的热点时会转去连它，把正投着的拆掉（实车上见过两回）。车机那几组下面
    /// 说一句（`BluetoothCarHome.notice`）。只开着个人热点、手机没连 Wi‑Fi 而车机在清单里或正投着的不说——那是
    /// 车机连着手机热点的那一档，关了热点反而断。
    ///
    /// **手机的蓝牙关着 / 没允许这个 App 用**（`bluetooth`；没听过广播——还没问过蓝牙许可——为 nil，什么都不说）：
    /// 蓝牙这条找车机的路断着，屏上原来哪里都看不出来。只在三处说：上次用的那一台没找到、没在办的那一组
    /// （「上次连接 · 蓝牙已关闭」）；清单空着、没有上次那一台时「正在搜索车机」那一行（括号里带原因）；没找到
    /// 车机没连成之后那一句（「未找到车机（蓝牙已关闭）」）。没允许的另给「前往设置」。别的时候不说：手机已经
    /// 在车机的网络上（这时找车机靠网络）、正在连或正在投、清单里已经有车机、选的不是蓝牙帮得上的那一种协议。
    /// 第四处是点了之后：经蓝牙向车机要热点、因为手机的蓝牙用不了而没要到的那一组（`.failed(.bluetoothUnavailable)`），
    /// 那一句换成「未获取车机热点（蓝牙已关闭）」、页脚先说把蓝牙弄好再试，按钮照旧——点之前说着的原因，点了
    /// 之后不能没了。
    ///
    /// **「填写热点名称和密码」只在那台车机名下没存着热点时给**（`savedWiFi`，键 `wifiKey(for:)`；不知道——没有
    /// 存取口、还没读到——为 nil，照给）。存着的口径和控制器一样（`CarWiFiSummary.countsAsOnRecord`）：带着密码
    /// 才算，只存了名称的照给。名下存着的那一份多半是对的，没连成多半是车机那一头的事（没开机、不在
    /// 跟前、投屏应用没开）；这时把这个按钮摆在最前面，等于告诉人「热点填错了」。
    ///
    /// **「添加车机」那一行**（`addsCars`：组合根接了带着热点去连的那条路）：见 `AddCarRow`。
    public func carsAtHome(
        _ connection: BluetoothCarConnection?, name: String? = nil, home: CastHome, snapshot: CastSnapshot,
        bluetooth: BluetoothAvailability? = nil, savedWiFi: [String: CarWiFiSummary]? = nil,
        addsCars: Bool = false, order: CarTableOrder = CarTableOrder()
    ) -> BluetoothCarHome {
        let heard = bluetoothCar(connection, name: name, home: home, snapshot: snapshot)
        let merged = homeWithBluetoothCar(heard, home: home, snapshot: snapshot)
        var (card, rows, fallbacks) = (merged.card, merged.rows, merged.fallbacks)
        var searching = merged.searching
        // 最前面那一组是下面两种之一时，蓝牙关着 / 没允许在它那一句上接着说（见上）：上次用的那一台没找到、
        // 手机不在它的网络上、没在办；没连成、原因是没找到车机。
        var (away, notFound) = (false, false)
        // 最前面那一组是不是在替上次用的那一台说话（车机表拿它定那一组算在谁名下）。
        var standsForLastCar = false
        if let last = lastCarNotFound(connection, home: home, snapshot: snapshot) {
            let key = Self.wifiKey(for: last.row.peer)
            standsForLastCar = true
            switch card {
            case nil:
                // 这时首页上要是还有行，只会是暂定的那一台留下的那一行（`lastCarNotFound` 把别的情形都挡掉了）。
                if let leftover = (rows + fallbacks).first {
                    (rows, fallbacks) = ([], [])
                    // 车机这一回哪里都没露面（`carNotFound`）：只有「重试」，不给「填写热点名称和密码」——存着的
                    // 那一份多半是对的，人不在车旁边而已；页脚也不叫人去系统设置里连热点。
                    let carNotFound = snapshot.lastFailure?.reason == .carNotFound
                    card = BluetoothCarCard(
                        title: last.name, subtitle: leftover.subtitle, state: .failed, action: .retryJoin,
                        footer: carNotFound
                            ? copy.carNotFoundAdvice : adviceAfterTheCastFromBluetoothFailed(snapshot),
                        detailRowID: leftover.id, fillsHotspotFor: carNotFound ? nil : last.row)
                    notFound = carNotFound
                } else if last.phoneIsOnItsNetwork {
                    // 按钮照样点得了：点了由控制器去连它（车机常常不报到，直接去连多半连得上），连不上才说
                    // 「未找到车机」。
                    card = BluetoothCarCard(
                        title: last.name, subtitle: copy.onCarHotspotButNoCar, state: .idle,
                        action: .joinAndCast,
                        footer: copy.openCarAppOnCar
                    ).openingCar(key)
                } else {
                    card = awayFromTheCar(last.name).openingCar(key)
                    away = true
                }
                searching = false
            case let heard? where heard.action == .start && heard.detailRowID == nil:
                if !last.phoneIsOnItsNetwork {
                    card = awayFromTheCar(last.name).openingCar(key)
                    away = true
                    searching = false
                } else {
                    standsForLastCar = false
                }
            case let busy? where busy.action == .stop:
                // 办着的时候名字那一行不给进：办完它就在清单里了，那时进的是清单里那一行的详情。
                card = busy.named(last.name)
                searching = false
            case let failed?:
                card = failed.named(last.name, fillingHotspotFor: last.row).openingCar(key)
                    .retryingByJoining()
                searching = false
            }
        }
        if let offered = card?.fillsHotspotFor,
            savedWiFi?[Self.wifiKey(for: offered.peer)]?.countsAsOnRecord == true
        {
            card = card?.withoutTheHotspotForm()
        }
        if card?.action == .stop {
            let waitingItsTurn = { (row: CastHomeRow) -> CastHomeRow in
                switch row.action {
                case .start, .retry:
                    return CastHomeRow(
                        id: row.id, receiver: row.receiver, title: row.title, subtitle: row.subtitle,
                        state: row.state, action: row.action, canAct: false)
                case .stop, .setWiFi, .stopWaiting, .chooseCertificate:
                    return row
                }
            }
            rows = rows.map(waitingItsTurn)
            fallbacks = fallbacks.map(waitingItsTurn)
        }
        let onScreen = card != nil || !rows.isEmpty
        // 正投着的那一台总有它那一行，所以「车机在清单里或正投着」看有没有行就够了。
        let overTheHotspot = !Self.phoneIsOnWiFi(snapshot) && !rows.isEmpty
        let notice =
            home.mode == .cars && onScreen && !overTheHotspot
            && CastController.personalHotspotIsOn(among: snapshot.localAddresses)
        // 正等手机连上车机热点（上次用的那一台的「开始投屏」/ 蓝牙拿到热点之后那一次）：车机那几组下面说这一句——最多
        // 等多久、连上了自己开投、不用动。这一段只说它，个人热点那一句等它过去再说。
        let joining = home.mode == .cars ? snapshot.session?.joinWait : nil
        // 清单空着时的那一句「正在搜索车机」只在真在找的时候说：正经蓝牙向车机要热点（在连）、找车机出了错时，
        // 主标题右边不转圈，这一句也不留着。
        let searches = searching && showsSearchingInTitle(connection, home: home)
        // 蓝牙关着 / 没允许：在那三处说出来（见上）。
        var searchingLine: String?
        let why: String? =
            switch bluetooth {
            case .off?: copy.bluetoothIsOff
            case .notAllowed?: copy.bluetoothNotAllowed
            case .usable?, nil: nil
            }
        if let why {
            if let shown = card, away {
                card = shown.saying(copy.alongside(shown.subtitle, why))
            } else if let shown = card, notFound {
                card = shown.saying(copy.because(shown.subtitle, why))
            } else if let shown = card, connection == .failed(.bluetoothUnavailable) {
                // 经蓝牙向车机要热点、因为手机的蓝牙用不了而没要到的那一组（并没并进哪一台名下都一样）：点之前
                // 说着蓝牙关着，点了之后这一句接着说，页脚先说把蓝牙弄好再试。按钮照旧。
                card = shown.saying(
                    copy.because(copy.bluetoothGotNoHotspot, why),
                    footer: bluetooth == .notAllowed
                        ? copy.bluetoothNotAllowedAdvice : copy.bluetoothOffAdvice)
            } else if searches, snapshot.selectedReceiverProtocol == Self.bluetoothCarProtocol {
                // 蓝牙只帮这一种协议找车机；选的是别的，蓝牙关着碍不着找车机，不说。
                searchingLine = copy.because(copy.cardSearching, why)
            }
        }
        let table = carTable(
            card: card, rows: rows, standsForLastCar: standsForLastCar, home: home, snapshot: snapshot,
            connection: connection, bluetooth: bluetooth, savedWiFi: savedWiFi, order: order)
        // 表里有行的时候各行自己在说话，不另画「正在搜索车机」那一行。
        let tableSpeaks = !(table?.isEmpty ?? true)
        // 没允许这个 App 用蓝牙：首页上那一句自己带箭头，点了去系统设置。清单空着时是「正在搜索车机（未允许使用
        // 蓝牙）」那一行；表摆着时在表下面单独一行——只在蓝牙帮得上的时候说（没在投，记着的车机里有没在网络上
        // 发现的），车机都搜到了、正投着时这件事碍不着什么。
        var permission: HomeBluetoothPermission?
        if bluetooth == .notAllowed, snapshot.selectedReceiverProtocol == Self.bluetoothCarProtocol {
            if tableSpeaks {
                let helps =
                    snapshot.session == nil
                    && snapshot.cars.contains { $0.remembered && !$0.found.contains(.network) }
                permission = helps ? .below(copy.bluetoothNotAllowed) : nil
            } else if searches, searchingLine != nil {
                permission = .onTheSearchingLine
            }
        }
        // 「添加车机」那一行：摆在车机那几组下面，清单空着也摆——头一回用、蓝牙里要不到热点的人正用得上。一次只办
        // 一台：有车机在投、蓝牙那一头在办时点不了，和各行的「开始投屏」同一条规矩；别的时候不看手机此刻连着哪个网。
        // 首页一台车机都不列的时候（没有证书、没有本地网络权限）、选的协议没有这条路时不摆。
        let asking: Bool = { if case .working? = connection { return true } else { return false } }()
        let offersAddingACar =
            addsCars && home.mode == .cars && home.certificateIssue?.hidesReceivers != true
            && !home.localNetworkDenied && snapshot.selectedReceiverProtocol == Self.bluetoothCarProtocol
        let addCar =
            offersAddingACar ? AddCarRow(title: copy.addCar, canAct: snapshot.session == nil && !asking) : nil
        return BluetoothCarHome(
            card: card, rows: rows, fallbacks: fallbacks,
            searching: searches && !tableSpeaks,
            notice: joining.map { copy.bluetoothJoiningDetail(upTo: $0.limitSeconds) }
                ?? (notice ? copy.personalHotspotNotice : nil),
            scan: scanGroup(card: card, home: home, snapshot: snapshot),
            searchingLine: tableSpeaks ? nil : searchingLine, table: table, bluetoothPermission: permission,
            addCar: addCar)
    }

    /// 没允许这个 App 用蓝牙时去系统设置的那个入口：车机那一页的页顶、「设置」页最上面各摆这一行。**首页只说那
    /// 一句、不摆按钮**——那一组的箭头点进去就是车机那一页，入口在那里；没有车机那一组时在「设置」页。
    /// 选的是蓝牙帮得上的那一种协议才给；蓝牙关着的不给（系统开关，App 跳不过去）；还不知道的不给。
    public func bluetoothPermissionRow(
        _ bluetooth: BluetoothAvailability?, in snapshot: CastSnapshot
    ) -> BluetoothPermissionRow? {
        guard bluetooth == .notAllowed, snapshot.selectedReceiverProtocol == Self.bluetoothCarProtocol
        else { return nil }
        return BluetoothPermissionRow(
            title: copy.bluetoothPermissionTitle, value: copy.bluetoothPermissionNotAllowed)
    }

    /// 蓝牙那一头是不是正替一台车机要热点（还没有哪一次投屏）。一次只办一台看它：首页别的车机的按钮灰着，
    /// 详情页不给「开始投屏」「重试」。
    public static func isAskingCarOverBluetooth(_ connection: BluetoothCarConnection?) -> Bool {
        if case .working? = connection { return true }
        return false
    }

    /// 首页主标题右边转不转圈：在找车机就转（`CastHome.lookingForCars`）。正经蓝牙向车机要热点的那一段是在连
    /// （最前面那一组自己在转圈），不转。只转圈、没有字，旁白念「正在搜索车机」。
    public func showsSearchingInTitle(_ connection: BluetoothCarConnection?, home: CastHome) -> Bool {
        if case .working? = connection { return false }
        return home.lookingForCars
    }

    /// 「扫描整个网段」那一组给不给、摆成什么样。车机那几种协议、选定的协议找得了（`CastSnapshot.scansForReceivers`）、
    /// 没在投也没在排队时才有：
    /// - 正找着的那一遍一直摆着（找到一台、列表里有了行，也还摆着进度和「停止扫描」）。
    /// - 没在找的时候，要接收端列表里一台都没有、**手机连着 Wi‑Fi**（`phoneIsOnWiFi`；只开着个人热点、只有蜂窝
    ///   网络的不给——这个按钮是给手机连上了车机所在的 Wi‑Fi、却没发现车机的时候用的）、没有哪一台正在办
    ///   （蓝牙正连着车机问热点、上一次没成 App 正自己接着办时不添乱）。上次用的那一台没找到、最前面那一组在
    ///   替它说话的时候照样给——手机已在它的网络上却没发现它，正是用得上的时候。
    ///
    /// 只有一个按钮「扫描整个网段」，点一下直接找整个网段（带进度、可以停）；找完一台没找到，页脚写一句，按钮照旧。
    func scanGroup(card: BluetoothCarCard?, home: CastHome, snapshot: CastSnapshot) -> ReceiverScanGroup? {
        guard home.mode == .cars, snapshot.scansForReceivers, snapshot.session == nil else { return nil }
        if case .scanning(_, let tried, let total)? = snapshot.receiverScan {
            return ReceiverScanGroup(
                offer: .scanningWholeNetwork(tried: tried, total: total),
                progress: copy.scanningWholeNetwork(tried: tried, of: total), button: copy.stopScanning,
                tap: .stop)
        }
        guard snapshot.receivers.rows.isEmpty, card?.action != .stop, snapshot.autoRetry == nil,
            Self.phoneIsOnWiFi(snapshot)
        else { return nil }
        if case .finished(_, _, found: 0)? = snapshot.receiverScan {
            return ReceiverScanGroup(
                offer: .nothingFound, button: copy.scanWholeNetwork, tap: .scan, footer: copy.scanFoundNothing
            )
        }
        return ReceiverScanGroup(offer: .offer, button: copy.scanWholeNetwork, tap: .scan)
    }

    private func awayFromTheCar(_ name: String) -> BluetoothCarCard {
        BluetoothCarCard(
            title: name, subtitle: copy.lastUsed, state: .idle, action: .joinAndCast, footer: nil)
    }

    /// 上次用的那一台此刻要不要自己占一组（见 `carsAtHome`）；不要为 nil。
    private func lastCarNotFound(
        _ connection: BluetoothCarConnection?, home: CastHome, snapshot: CastSnapshot
    ) -> (name: String, row: ReceiverRow, phoneIsOnItsNetwork: Bool)? {
        guard connection != nil, home.mode == .cars, home.searching, let last = snapshot.lastReceiver,
            last.sinkID == Self.bluetoothCarProtocol.raw,
            snapshot.selectedReceiverProtocol == Self.bluetoothCarProtocol
        else { return nil }
        // 首页上还留着别的行（网络上找到的那台车机刚才没成、已经不在清单里的那一行——多半就是上次用的这一台）：
        // 那一行在说它为什么没成、该怎么办，不再另摆一组说同一台车。暂定的那一台留下的不算，它并进这一组。
        let failed = snapshot.failedPeer
        let others = (home.rows + home.fallbacks).contains { row in
            !(row.receiver == nil && row.id == failed?.id && failed?.origin == .bluetooth)
        }
        guard !others else { return nil }
        let peer = DiscoveredPeer(
            id: snapshot.lastReceiverEndpoint ?? "", name: last.name, sinkID: Self.bluetoothCarProtocol,
            identity: last.identity)
        let onItsNetwork = snapshot.lastReceiverEndpoint.map {
            CastController.phoneIsOnNetwork(ofEndpoint: $0, among: snapshot.localAddresses)
        }
        return (displayName(of: peer), ReceiverRow(peer: peer, isLastUsed: true), onItsNetwork ?? false)
    }

    /// 正经蓝牙向它要热点的是清单里的哪一行（见 `homeWithBluetoothCar`）；认不出来为 nil。
    static func rowAskedOverBluetooth(_ home: CastHome, _ snapshot: CastSnapshot) -> CastHomeRow? {
        // App 自己去要的那一段：是哪一台快照里写着。蓝牙里暂定的那一台不在这里并（它留下的那一行照下面收掉）。
        if let retrying = snapshot.autoRetry, retrying.step == .askingCarOverBluetooth,
            retrying.peer.origin != .bluetooth
        {
            return (home.rows + home.fallbacks).first { row in
                row.receiver.map { isSameReceiver($0.peer, retrying.peer) } ?? (row.id == retrying.peer.id)
            }
        }
        let cars = (home.rows + home.fallbacks).filter { row in
            guard let receiver = row.receiver, receiver.peer.sinkID == bluetoothCarProtocol,
                receiver.peer.origin != .bluetooth
            else { return false }
            return row.state == .idle || row.state == .failed
        }
        if let failed = snapshot.failedPeer, let row = cars.first(where: { $0.id == failed.id }) {
            return row
        }
        return cars.count == 1 ? cars[0] : nil
    }

    /// 蓝牙里听到的车机走哪一种投屏协议：亿连（在蓝牙里交热点的是车机上的亿连应用）。用户选的不是这一种时
    /// 那一组不出现——点了也开不了投。
    public static let bluetoothCarProtocol = SinkID("easyconn.reverse")

    /// 首页要不要摆「蓝牙听到车机」那一组、摆什么。不摆的时候：组合根没接这件事（`connection == nil`）；没听到；
    /// 选的投屏协议不是亿连；没有 MFi 证书（那时首页一台车机都不列，一屏只说一件事）；正在投、正等某一台车机
    /// 重新出现、上一次没成 App 正等着再试（那一次投屏自己的那一组在说话）。
    ///
    /// - Parameter name: 最近一次听到时车机广播里的名字（办着、没成的时候情形里不带名字，界面记着的那一个）：
    ///   点了之后名字不换。
    public func bluetoothCar(
        _ connection: BluetoothCarConnection?, name: String? = nil, home: CastHome, snapshot: CastSnapshot
    ) -> BluetoothCarCard? {
        guard let connection, home.mode == .cars, home.certificateIssue?.hidesReceivers != true,
            snapshot.selectedReceiverProtocol == Self.bluetoothCarProtocol,
            snapshot.session == nil, snapshot.awaitedReceiver?.state != .waiting
        else { return nil }
        // 上一次没成、App 正自己接着办的那一段（`CastSnapshot.autoRetry`）：等着再试、等那一台出现时，那一台自己
        // 那一行在说话，蓝牙里听到了车机也不另摆一组叫人「开始投屏」。正经蓝牙向车机要的那一段照旧摆——走到
        // 哪一步、没要到，是这一组在说；它还没报出在办的那一下不摆「听到了」。
        if let retrying = snapshot.autoRetry {
            guard retrying.step == .askingCarOverBluetooth else { return nil }
            switch connection {
            case .working, .failed: break
            case .none, .notHeard, .heard: return nil
            }
        }
        // 名字是车机在蓝牙里广播的：和网络上报来的一样，换行、控制字符不进界面。
        let title = { (heard: String?) -> String in
            [heard, name].compactMap { $0.map(Self.cleanName) }.first { !$0.isEmpty }
                ?? self.copy.bluetoothCarUnnamed
        }
        switch connection {
        case .none, .notHeard:
            // 没听到的时候没有这一组；那一句话在「正在搜索车机」下面（`bluetoothNotHeardAdvice`）。
            return nil
        case .heard(let heard):
            return BluetoothCarCard(
                title: title(heard), subtitle: copy.bluetoothHeard, state: .idle, action: .start,
                footer: copy.bluetoothFooter)
        case .working(let step):
            let line: String
            switch step {
            case .resting: line = copy.bluetoothResting
            case .searching: line = copy.bluetoothSearching
            case .reaching: line = copy.bluetoothReaching
            case .pairing: line = copy.bluetoothPairing
            case .asking: line = copy.bluetoothAsking
            case .waiting: line = copy.bluetoothWaitingForHotspot
            case .handing: line = copy.bluetoothJoining
            }
            return BluetoothCarCard(
                title: title(nil), subtitle: line, state: .busy, action: .stop, footer: nil)
        case .failed(let failure):
            let advice: String
            switch failure {
            case .pairingNotCompleted:
                advice = copy.bluetoothPairAgainAdvice
            case .carNotHeard:
                advice = copy.bluetoothCarNotHeardAdvice
            case .bluetoothUnavailable, .carNotReached, .carDoesNotSupport, .carRefused,
                .carWantsPhoneHotspot,
                .noNetworkGiven, .timedOut, .interrupted:
                advice = copy.bluetoothManualAdvice
            }
            return BluetoothCarCard(
                title: title(nil), subtitle: bluetoothFailureLine(failure), state: .failed, action: .retry,
                footer: advice)
        }
    }

    /// 经蓝牙向车机要热点没要到，那一句怎么说。
    func bluetoothFailureLine(_ failure: BluetoothCarConnection.Failure) -> String {
        switch failure {
        case .pairingNotCompleted:
            return copy.bluetoothPairingFailed
        // 从头到尾没听到车机（车机不在跟前）：不说「没要到热点」，说没发现。
        case .carNotHeard:
            return copy.bluetoothCarNotHeard
        case .bluetoothUnavailable, .carNotReached, .carDoesNotSupport, .carRefused,
            .carWantsPhoneHotspot,
            .noNetworkGiven, .timedOut, .interrupted:
            return copy.bluetoothFailed
        }
    }

    /// 蓝牙听了至少一整段、没听到车机，首页又一台车机都没找到（「正在搜索车机」）：在那一行下面说一句该怎么办
    /// （实车上见过：蓝牙一直没听到车机，首页什么都不说，只能一遍遍点）。部分车机的
    /// 投屏应用不在前台时可能停止蓝牙广播（实车未验证），所以叫人在车机上打开它、停在它的界面上；
    /// 另一条路是照平常那样手动连车机热点。
    ///
    /// 不说的时候：没接蓝牙这件事、还没听满一段、听到了；选的投屏协议不是亿连（蓝牙帮不上）；首页不是「正在搜索
    /// 车机」——清单里已经有车机、正在投、正等某一台重新出现、没有证书、没有本地网络权限、选的是车机浏览器，
    /// 那时首页在说别的事，用不着蓝牙这一句（这几样都在 `CastHome.searching` 里，这里不再各判一遍）。
    public func bluetoothNotHeardAdvice(
        _ connection: BluetoothCarConnection?, home: CastHome, snapshot: CastSnapshot
    ) -> String? {
        guard case .notHeard = connection, home.searching,
            snapshot.selectedReceiverProtocol == Self.bluetoothCarProtocol
        else { return nil }
        return copy.bluetoothNotHeardAdvice
    }

    /// 清单空着、搜了一阵之后「正在搜索车机」下面那一句怎么连（听满一段没听到的另有一句，上面那个；有它时界面写它）。
    /// 蓝牙这条路用得上——手机的蓝牙能用、选的投屏协议是蓝牙帮得上的那一种——时不叫人先去连热点：App 自己在蓝牙里
    /// 找车机，找到了点一下就由它去取热点、连上。用不上（蓝牙关着、没允许），还不知道能不能用（没听过广播），或者选的
    /// 协议用不着蓝牙时，手动连车机热点就是正路，照原来那一句。
    ///
    /// **最前面有一组在说话时不说**（`card`：蓝牙听到了车机、那一回没成留着的那一组）：下一步那一组自己说了。这一行
    /// 下面再来一句，听到了的读着像「车机还没找到」（上面明明写着「蓝牙已发现」、给着「开始投屏」），没成的是一屏
    /// 两句建议。那一行「正在搜索车机」照样在——网络上确实还没找到它。
    public func searchHint(
        bluetooth: BluetoothAvailability?, snapshot: CastSnapshot, inFront card: BluetoothCarCard? = nil
    ) -> String? {
        guard card == nil else { return nil }
        return bluetooth == .usable && snapshot.selectedReceiverProtocol == Self.bluetoothCarProtocol
            ? copy.searchHintOverBluetooth : copy.searchHint
    }
}
