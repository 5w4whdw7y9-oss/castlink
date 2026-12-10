#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import SwiftUI

/// 投屏标签的首页：车机一台一组，一行状态、下面单独一行「开始投屏」「停止投屏」或「重试」；
/// 进度和失败就在那一行说一句，开始、停止时只换字，布局不动。选了浏览器时不用找车机，只有它一组。
@MainActor
struct HomeView: View {
    @ObservedObject var model: CastViewModel
    @Binding var showsManualEntry: Bool
    /// 一台车机都还没找到、已经搜了 8 秒：「正在搜索车机」下面说一句怎么连。
    @State private var searchedAWhile = false
    @Environment(\.openURL) private var openURL
    @Environment(\.isCompactHeight) private var isCompactHeight
    @Environment(\.dynamicTypeSize) private var typeSize
    /// 整屏操作那一页开着时，首页照它打开那一刻的排法定住（竖着排还是横着排）：那一页显示的是卡片预览的同一个
    /// 显示层，这时手机真转了方向、首页跟着重排的话，预览那一块换了地方、被重新建一遍，那一页就跟着收起了。
    /// 那一页没开着时为 nil，照手机此刻的方向排。
    @State private var arrangementWhileOperating: Bool?

    /// 列表顶上那一行大字（标题）此刻的情形、它多高、列表从顶上滚过去没有、导航栏的下沿在哪：导航栏里的小标题照
    /// 它们露不露（`HomeTitleLayout.showsSmallTitle`）。
    @State private var largeTitleRow = HomeTitleLayout.LargeTitleRow.notYetSeen
    @State private var largeTitleHeight: CGFloat?
    @State private var hasScrolledPastLargeTitle = false
    @State private var barBottom: CGFloat?

    /// 这一刻照不照横放来排（iPhone 横着：高度紧）。
    private var arrangesWide: Bool { arrangementWhileOperating ?? isCompactHeight }
    /// 横放、没在投时列表最宽这么多，居中，不拉成一长条（卡片限宽 460 点；
    /// 分组列表两边各有 20 点的边）。
    private static let wideListWidth: CGFloat = 500

    var body: some View {
        let home = model.presentation.castHome(
            model.snapshot, receiverProtocol: model.snapshot.selectedReceiverProtocol,
            manualProtocols: model.manualProtocols, order: model.homeOrder, savedWiFi: model.savedWiFi,
            wifiSavedAfter: model.wifiSavedAfter, waitedForInCar: model.waitedForInCar,
            showsPreview: model.previewOverride, canImportCertificate: model.certificateImporter != nil,
            importingCertificate: model.certificateImport, readingCertificate: model.certificateReading)
        let wide = arrangesWide
        // 横放。正在投、有预览时：预览挪到右边单独一栏，左边的
        // 列表里那张卡只有车机名、「停止投屏」、实时三行——竖着一列排的话预览把下面的都挤出首屏。没有预览时：
        // 列表限宽、居中，不拉成一长条。
        // 列表在三种排法里是同一个（总在这个横排的头一个位置上），转方向、开投、停投都不重建它，滚到哪、行里记着
        // 什么都还在；换地方的只有预览那一块（重新建的，从占位起，见 `CastPreviewView`）。竖放时这个横排里只有列表
        // 一样，和原来直接放列表一个样。
        let side = wide ? home.preview : nil
        let searching = model.presentation.showsSearchingInTitle(model.bluetoothCarConnection, home: home)
        HStack(spacing: 0) {
            list(
                home,
                title: wide || !HomeTitleStyle.drawsOwnTitle ? nil : (model.copy.homeTitle, searching)
            )
            .frame(maxWidth: wide && side == nil ? Self.wideListWidth : .infinity)
            if let side {
                CastPreviewColumn(model: model, preview: side)
            }
        }
        .frame(maxWidth: .infinity)
        // 列表限宽之后两边空出来的、右边那一栏的底：和列表的底一个颜色。竖放时列表铺满，不画
        .background((wide ? Color.groupedBackdrop : Color.clear).ignoresSafeArea())
        // 导航栏的下沿：这一块内容的上沿（内容让着导航栏排）；它要是伸到导航栏底下，就是上面让出来的那一段
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: HomeBarBottomKey.self,
                    value: proxy.frame(in: .global).minY + proxy.safeAreaInsets.top)
            }
        )
        .onPreferenceChange(HomeBarBottomKey.self) { barBottom = $0 }
        // 那一行没有人报了（滚远了被列表收走）就是不在了，小标题露着；不照上一回报的算
        .onPreferenceChange(HomeLargeTitleReportKey.self) { report in
            largeTitleRow = largeTitleRow.afterReport(isUnderBar: report?.isUnderBar)
            if let report { largeTitleHeight = report.height }
        }
        .onChange(of: wide) { nowWide in
            if nowWide { largeTitleRow = largeTitleRow.afterTurningSideways() }
        }
        .onAppear {
            if wide { largeTitleRow = largeTitleRow.afterTurningSideways() }
        }
        // 推进去的页面的返回按钮、旁白念的页名还是它；那一行大字自己画的时候，屏上看见的标题是自己画的那两处
        .navigationTitle(model.copy.homeTitle)
        .homeTitleBar(
            model.copy.homeTitle, isSearching: searching, spoken: model.copy.cardSearching,
            showsSmallTitle: HomeTitleLayout.showsSmallTitle(
                isCompactHeight: wide, largeTitle: largeTitleRow, hasScrolledPast: hasScrolledPastLargeTitle)
        )
        .onDisappear { model.certificatePageDisappeared() }
        .onChange(of: model.previewOperation.isOpen) { open in
            arrangementWhileOperating = open ? wide : nil
        }
    }

    /// - Parameter title: 列表顶上那一行大字和它右边的标记在不在（手机横放时不画，为 nil）。
    private func list(_ home: CastHome, title: (text: String, isSearching: Bool)?) -> some View {
        let hasLargeTitle = title != nil
        return List {
            if let title {
                Section {
                    HomeLargeTitle(
                        title: title.text, isSearching: title.isSearching, spoken: model.copy.cardSearching
                    )
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: HomeLargeTitleReportKey.self,
                                value: HomeLargeTitleReport(
                                    isUnderBar: HomeTitleLayout.largeTitleIsUnderBar(
                                        largeTitleBottom: Double(proxy.frame(in: .global).maxY),
                                        barBottom: barBottom.map(Double.init)),
                                    height: proxy.size.height))
                        }
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .onAppear { largeTitleRow = largeTitleRow.afterAppearing() }
                    .onDisappear { largeTitleRow = largeTitleRow.afterDisappearing() }
                }
                .closeToNeighbouringSections()
            }
            issueSections(home)
            switch home.mode {
            case .cars: carsSection(home)
            case .browser: browserSection(home)
            }
            if home.showsBrowserAddresses {
                BrowserAddressSection(model: model)
            }
        }
        .insetGroupedList()
        .startsRightBelowTheBar(hasLargeTitle)
        // 大字滚没滚到导航栏底下，头一个照系统给的滚动位置：那一行自己量的位置在滚动的时候不一定跟得上
        .modifier(
            ScrolledPastTop(
                distance: CGFloat(
                    HomeTitleLayout.largeTitleHidesAfterScrolling(
                        rowHeight: largeTitleHeight.map(Double.init))),
                isPast: $hasScrolledPastLargeTitle))
    }

    @ViewBuilder private func issueSections(_ home: CastHome) -> some View {
        let copy = model.copy
        // 配件证书拿不出来，排在最前面说：没有时这一页只有这一组（`CastHome.certificateIssue`），按钮直接去选文件；
        // 这一刻读不出时给「重试」，车机照列
        if let issue = home.certificateIssue {
            Section {
                issueLabel(
                    title: issue.title, message: issue.message, symbol: CertificateSettingsSection.symbol,
                    tint: .orange)
                CertificateImportNotes(
                    reading: issue.reading, progress: issue.progress, problem: issue.problem)
                if let action = issue.action, let title = issue.actionTitle {
                    Button(title) { performCertificateAction(action) }
                        .disabled(!issue.canAct)
                }
            } footer: {
                // 按钮直接打开文件选择：要选什么，先在这里说（和设置里那一组的页脚是同一句）
                if let footer = issue.footer { Text(footer) }
            }
        }
        if home.localNetworkDenied {
            Section {
                issueLabel(
                    title: copy.permissionTitle, message: copy.permissionBody,
                    symbol: "antenna.radiowaves.left.and.right", tint: .orange)
                if let url = SystemSettings.url {
                    Button(copy.openSettings) { openURL(url) }
                }
            }
        }
        if home.searchFailed, let sink = model.snapshot.selectedReceiverProtocol {
            Section {
                issueLabel(
                    title: copy.unavailableTitle(copy.protocolName(sink)), message: copy.unavailableBody,
                    symbol: "antenna.radiowaves.left.and.right", tint: .gray)
                Button(copy.searchAgain) { model.restartDiscovery() }
            }
        }
    }

    /// 首页正在投的那一台合成一张卡时「停止投屏」放哪（原型 `#card=a|b`）：`buttonLast` = A，
    /// 在卡底；`buttonFirst` = B，紧跟车机名；nil 是原来的三块。定成 A：
    /// B 把红色的「停止投屏」夹在车机名和画面之间，割开了，也容易点偏。
    enum CastCardLayout { case buttonLast, buttonFirst }
    static let castCardLayout: CastCardLayout? = .buttonLast

    /// 这一刻卡里怎么排。横放时「停止投屏」紧跟车机名，开始、停止只换字、不挪位置（车里多半横着夹在
    /// 支架上，要一眼找得到、不用滚）；实时三行在它下面，预览在右边那一栏（`CastPreviewColumn`）。
    /// 最大的两档辅助字号（AX4、AX5）也这样排：这两档下车机名那一行、三行实时数每行都有好几行高，按钮放在卡底就到了
    /// 首屏之外（模拟器里看到的）。AX3 那一档和更小的照旧在卡底，不动。
    private var cardLayout: CastCardLayout? {
        guard let layout = Self.castCardLayout else { return nil }
        return arrangesWide || typeSize >= .accessibility4 ? .buttonFirst : layout
    }

    /// 一台一组：正在投的那一台在定了卡片次序之后合成一张卡，别的照旧一行状态、一行按钮，预览和三行各一组。
    @ViewBuilder private func receiverSections(
        _ home: CastHome, _ row: CastHomeRow, footer: String? = nil, mark: CarTableGroup? = nil
    ) -> some View {
        if let layout = cardLayout, home.liveStatsRowID == row.id {
            castCard(home, row, layout: layout, footer: footer, mark: mark)
        } else {
            Section {
                HomeRowView(model: model, row: row, mark: mark)
                HomeActionRow(model: model, row: row)
            } footer: {
                if let footer { Text(footer) }
            }
            castingSections(home, below: row)
        }
    }

    /// 正在投（含正在连）的那一台的一张卡：车机名和状态（不写帧率）、预览、实时三行，「停止投屏」在卡底或紧跟车机名，次序只在
    /// `castCardLayout` 一处定。点开始那一下卡就展开，之后卡里每一项的位置和大小都不再变：预览的框按开投那一刻的比例定住；
    /// 三行下面那段解释挪到详情。
    @ViewBuilder private func castCard(
        _ home: CastHome, _ row: CastHomeRow, layout: CastCardLayout, footer: String?,
        mark: CarTableGroup? = nil
    ) -> some View {
        Section {
            HomeRowView(model: model, row: row, subtitle: home.cardStatus, mark: mark)
            if layout == .buttonFirst { HomeActionRow(model: model, row: row) }
            // 横放时预览不在卡里，在右边那一栏
            if !arrangesWide, let preview = home.preview, preview.rowID == row.id {
                CastPreviewView(
                    model: model, preview: preview, placement: .card(joinsRowAbove: layout == .buttonLast))
            }
            LiveStatsGrid(model: model)
            if layout == .buttonLast { HomeActionRow(model: model, row: row) }
        } footer: {
            if let footer { Text(footer) }
        }
    }

    /// 车机一台一组；一台都还没找到时是「正在搜索车机」和两句怎么连；再往下是不是某一台车的连法（CL 的「自动搜索车机」），
    /// 能按地址连的协议再给「手动连接」。
    @ViewBuilder private func carsSection(_ home: CastHome) -> some View {
        let copy = model.copy
        // 蓝牙听到、网络上还没找到的那一台排在最前面；组合根没接、没听到时一处都不多出来。
        // 同一台车不摆两组：从蓝牙开的那一次没成留下的那一行并进这一组；上次用的那一台没找到
        // 也留着它那一组；个人热点开着另说一句——都在 `carsAtHome` 里
        let cars = model.presentation.carsAtHome(
            model.bluetoothCarConnection, name: model.bluetoothCarName, home: home, snapshot: model.snapshot,
            bluetooth: model.bluetoothAvailability, savedWiFi: model.hotspotsOnRecord,
            addsCars: model.addsCars, order: model.carTableOrder)
        if let table = cars.table {
            // 那张车机表：记着的车机和这一轮搜到的，一台一组，搜到的在上。每一组还是原来那两种样子里的一种，
            // 多了绿点和紧跟在名字后面的小图标。
            ForEach(table) { group in
                switch group.body {
                case .row(let row): receiverSections(home, row, mark: group)
                case .card(let card): BluetoothCarSection(model: model, card: card, group: group)
                }
            }
            // 没允许这个 App 用蓝牙：表下面单独一行，带箭头，点了去系统设置。
            if case .below(let line) = cars.bluetoothPermission {
                Section {
                    BluetoothSettingsLine(text: line)
                }
            }
        } else {
            if let card = cars.card {
                BluetoothCarSection(model: model, card: card)
            }
            ForEach(cars.rows) { row in
                receiverSections(home, row)
            }
        }
        // 一台车机都还没找到：先只一句「正在搜索车机」；搜了 8 秒还是空的，下面只一句怎么连（不列清单）。
        // 蓝牙听了一阵没听到车机的，换成那一句（它说了在车机上做什么，也说了手动连；已经过了十几秒，不用再等 8 秒）。
        // 这一行自己不转圈：在不在找由主标题右边的转圈说，同一件事屏上只转一个圈。
        if cars.searching {
            let notHeard = model.presentation.bluetoothNotHeardAdvice(
                model.bluetoothCarConnection, home: home, snapshot: model.snapshot)
            Section {
                // 没允许这个 App 用蓝牙时这一行自己带箭头，点了去系统设置。
                if cars.bluetoothPermission == .onTheSearchingLine {
                    BluetoothSettingsLine(text: cars.searchingLine ?? copy.cardSearching)
                } else {
                    Text(cars.searchingLine ?? copy.cardSearching).foregroundStyle(.secondary)
                }
            } footer: {
                if let notHeard {
                    Text(notHeard)
                } else if searchedAWhile,
                    let hint = model.presentation.searchHint(
                        bluetooth: model.bluetoothAvailability, snapshot: model.snapshot, inFront: cars.card)
                {
                    Text(hint)
                }
            }
            .task {
                searchedAWhile = false
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                searchedAWhile = !Task.isCancelled
            }
        }
        ForEach(cars.fallbacks) { row in
            receiverSections(home, row)
        }
        // 手机的个人热点开着：车机可能改连手机热点、把投屏拆掉。只一句，挂在车机那几组下面
        if let notice = cars.notice {
            Section {
            } footer: {
                Text(notice)
            }
        }
        // 「添加车机」：手填一台没用过的车机的热点，点开是表单。摆不摆、点不点得了都在 `carsAtHome` 里定好了。
        if let add = cars.addCar {
            Section {
                Button {
                    model.showsAddCar = true
                } label: {
                    Label(add.title, systemImage: "plus")
                }
                .disabled(!add.canAct)
            }
        }
        // 「扫描整个网段」那一组：一台车机都没发现、手机连着 Wi‑Fi 时，用户点一下把整个网段找一遍（带进度、可以停）。
        // 给不给、每一种样子写什么都在 `carsAtHome` 里定好了，这里只管摆。不点不找。「停止扫描」的字在那一行里居中，
        // 和别的停止一样。
        if let scan = cars.scan {
            Section {
                if let progress = scan.progress {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(progress).foregroundStyle(.secondary)
                    }
                }
                if let title = scan.button, let tap = scan.tap {
                    Button {
                        switch tap {
                        case .scan: model.scanForCars()
                        case .stop: model.stopScanningForCars()
                        }
                    } label: {
                        switch tap {
                        case .scan: Label(title, systemImage: "magnifyingglass")
                        case .stop: Text(title).frame(maxWidth: .infinity)
                        }
                    }
                }
            } footer: {
                if let footer = scan.footer {
                    Text(footer)
                }
            }
        }
        if home.offersManualConnection {
            Section {
                Button {
                    showsManualEntry = true
                } label: {
                    Label(copy.manualEntry, systemImage: "keyboard")
                }
            }
        }
    }

    /// 车机浏览器：不用找，和车机一样一行状态、一行按钮；说明一直在页脚，投着的时候地址列在下面。
    @ViewBuilder private func browserSection(_ home: CastHome) -> some View {
        if let row = home.rows.first {
            receiverSections(home, row, footer: model.copy.carBrowserSubtitle)
        }
    }

    /// 投屏画面预览和实时状态：正在投的那一组下面各单独一组，不夹在状态和按钮中间，开始、停止时按钮不挪。
    @ViewBuilder private func castingSections(_ home: CastHome, below row: CastHomeRow) -> some View {
        if !arrangesWide, let preview = home.preview, preview.rowID == row.id {
            Section { CastPreviewView(model: model, preview: preview) }
        }
        if home.liveStatsRowID == row.id {
            LiveStatsSection(model: model)
        }
    }

    private func performCertificateAction(_ action: CertificateSection.Action) {
        switch action {
        case .chooseFiles: model.chooseCertificateFiles()
        case .readAgain: model.rereadCertificate()
        // 首页那一组不给移除：移除只在设置里，先问一句
        case .remove: break
        }
    }

    private func issueLabel(title: String, message: String, symbol: String, tint: Color) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(message).font(.subheadline).foregroundStyle(.secondary)
            }
        } icon: {
            SymbolTile(symbol: symbol, tint: tint)
        }
    }
}

/// 首页的投屏画面：按画面比例整幅放下。默认是灰色无边框的占位、中间一个播放标记，
/// 不订、不解码；点一下在播，再点暂停、停在最后一帧（压暗，盖播放标记），再点接着播。在播而显示层里还没有画面时黑底一句
/// 「正在接收画面」（按视图自己报的 `hasPicture`）。离开前台、切走标签、滚出屏幕时 `LivePreviewView` 把在播置回 false，
/// 回来停在暂停（退过后台的话最后一帧留不住，回到灰色占位）：每次接着播都要手机重发一幅完整画面，
/// 车机上会糊一下，不替用户花。这一块随投屏结束拿掉，所以每次开投从占位起；
/// `-CastLinkPreview on` 时一开始就在播。
///
/// 首页竖放时它在那张卡里，横放时在右边单独一栏（`Placement`）：手机一转，这一块是换了地方重新建的，照上面的
/// 道理也从占位起，不替用户接着播。
///
/// 右上角另有一个「操作」：点开整屏那一页，在那里操作车载界面（`PreviewOperationView`）。这一块
/// 自己照旧不接触摸。整屏那一页显示的是这里的同一个显示层，所以这一块此刻的样子（在不在、播没播、有没有画面）
/// 要报给模型（`CastViewModel.cardPreviewChanged`）。
@MainActor
struct CastPreviewView: View {
    /// 这一块放在哪。
    enum Placement: Equatable {
        /// 自己单独一组（没定卡片次序时的老排法）。
        case ownSection
        /// 首页那张卡里。`joinsRowAbove`：紧挨在车机名那一行下面（「停止投屏」在卡底的排法），和上面那一行之间不画线；
        /// 上面是按钮时线留着。
        case card(joinsRowAbove: Bool)
        /// 首页横放时右边单独一栏。
        case sideColumn
    }

    @ObservedObject var model: CastViewModel
    let preview: CastPreview
    @State private var hasPicture = false
    /// 本次播放里已收到新画面（暂停/离屏即复位，区别于卡片留着的静态暂停帧 `hasPicture`）。
    @State private var hasLivePicture = false
    @State private var playing: Bool
    /// 这一块自己的号：报给模型时带着，模型认得出是哪一块说的（见 `CastViewModel.cardPreviewChanged`）。
    @State private var block = UUID()

    private let placement: Placement
    /// 右边那一栏里这一块最高多高（那一栏给的）：竖的画面照宽度放会比那一栏还高，封到这里。别的放法不给。
    private let heightLimit: CGFloat?
    /// 首页上的（卡里、右边那一栏）：框的比例在头一次出现时定住，之后谈成的格式不一样也不改（画面按自己的比例放在框里、
    /// 留黑边），不挪；占位上写一句点它做什么；紧跟着「开始投屏」点到的那一下不当真。
    private var keepsShape: Bool { placement != .ownSection }
    @State private var frozenShape: CGFloat?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    /// 卡里、辅助字号下预览的框压矮：字放大之后卡里每一行都变高，预览再照画面比例占着，
    /// 小屏上「停止投屏」就被挤出首屏。这时框通栏、定高，画面照自己的比例放在框里（两边留黑边）；要看大的点「操作」。
    /// 横放时右边那一栏不压：那一栏整个是它的。
    private var isCompact: Bool {
        if case .card = placement { return typeSize.isAccessibilitySize }
        return false
    }
    private static let compactHeight: CGFloat = 84
    /// 框不跟着辅助字号长大的两种（卡里压矮的、右边那一栏的）放不下跟着放大的字：占位那一句和「操作」封顶在平常字号的
    /// 最大一档（旁白照念，「操作」长按有放大的样子）。
    private var typeCap: DynamicTypeSize {
        isCompact || placement == .sideColumn ? .xxxLarge : .accessibility5
    }

    init(
        model: CastViewModel, preview: CastPreview, placement: Placement = .ownSection,
        heightLimit: CGFloat? = nil
    ) {
        self.model = model
        self.preview = preview
        self.placement = placement
        self.heightLimit = heightLimit
        _playing = State(initialValue: model.previewOverride == true)
    }

    var body: some View {
        let copy = model.copy
        // 「操作」和预览是并排的两个按钮，不是一个套一个：套着的话点「操作」连带着把预览暂停了
        ZStack(alignment: .topTrailing) {
            Button {
                // 卡里：紧跟着「开始投屏」点到的那一下不当真（卡展开之后这里是按钮原来的位置）
                guard !(keepsShape && model.ignoresPreviewTap()) else { return }
                playing.toggle()
            } label: {
                ZStack {
                    playing || hasPicture ? Color.black : Color.gray.opacity(0.16)
                    LivePreviewView(
                        model: model, hasPicture: $hasPicture, hasLivePicture: $hasLivePicture,
                        isPlaying: $playing)
                    if playing, !hasPicture {
                        Text(copy.previewWaiting)
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    if !playing {
                        if hasPicture { Color.black.opacity(0.3) }
                        VStack(spacing: 6) {
                            PreviewPlayMarker(overPicture: hasPicture)
                            // 卡里的占位写一句点它做什么；和旁白念的是同一句
                            if keepsShape, !hasPicture {
                                Text(copy.previewTapToShow).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).minimumScaleFactor(0.8)
                                    .dynamicTypeSize(...typeCap)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
                .modifier(
                    PreviewBox(
                        shape: frozenShape ?? CGFloat(preview.width) / CGFloat(preview.height),
                        fixedHeight: isCompact ? Self.compactHeight : nil, heightLimit: heightLimit)
                )
                // 框的比例在头一次知道画面多大时定住。头一回投某台车机，从点开始到出画面之前宽高是猜的（16:9，
                // `CastPreview.isGuess`）：这时先不定，等格式谈成了再定——不然那一整遍框都是 16:9，车机的宽画面在里面
                // 上下留着黑边。只多挪这一次，在出画面的那一下。新的比例从 `onChange` 给的值里取，不在闭包里读
                // `preview`：这个写法的闭包里读到的是变之前的那一份
                .onAppear { freeze(knownShape) }
                .onChange(of: knownShape) { shape in freeze(shape) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                playing
                    ? (hasPicture
                        ? copy.previewLabel : copy.previewLabel + copy.spokenPause + copy.previewWaiting)
                    : hasPicture ? copy.previewPaused : copy.previewTapToShow
            )
            .accessibilityHint(playing ? copy.previewTapToPause : hasPicture ? copy.previewTapToResume : "")
            operateButton
        }
        .modifier(PreviewInset(placement: placement))
        // 整屏操作那一页显示的是这里的显示层：这一块此刻的样子报给模型，这一块停了、没了，那一页跟着收起
        .onAppear {
            model.cardPreviewChanged(preview, playing: playing, hasPicture: hasLivePicture, from: block)
        }
        .onChange(of: CardState(preview: preview, playing: playing, hasPicture: hasLivePicture)) { state in
            model.cardPreviewChanged(
                state.preview, playing: state.playing, hasPicture: state.hasPicture, from: block)
        }
        .onDisappear { model.cardPreviewChanged(nil, playing: false, hasPicture: false, from: block) }
    }

    /// 画面的宽高比；还是猜的时候为 nil。
    private var knownShape: CGFloat? {
        preview.isGuess ? nil : CGFloat(preview.width) / CGFloat(preview.height)
    }

    private func freeze(_ shape: CGFloat?) {
        guard keepsShape, frozenShape == nil, let shape else { return }
        frozenShape = shape
    }

    /// 右上角的「操作」：点开整屏那一页，在那里操作车载界面。卡片里不直接收触摸——画面上的按钮
    /// 在这里只有十几点大，又和首页的滚动抢手势。不出画面时点不了（连接中、断了在重连）：它留在原处，布局不跳。
    private var operateButton: some View {
        let enabled = model.canOperatePreview
        // 底下是画面（或者在播、黑底）时深色半透明底白字；还是灰色占位时跟着深浅色
        let overPicture = playing || hasPicture
        let lightChip = !overPicture && colorScheme != .dark
        return Button {
            guard model.openPreviewOperation(on: preview) else { return }
            // 整屏那一页显示的是这里的显示层：没在播先播起来
            if !playing { playing = true }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "hand.tap.fill").font(.system(size: 13, weight: .semibold))
                Text(model.copy.previewOperate).font(.footnote.weight(.semibold)).lineLimit(1)
            }
            .dynamicTypeSize(...typeCap)
            .foregroundStyle(lightChip ? Color.black : Color.white)
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .frame(minHeight: 28)
            .background(
                Capsule().fill(
                    overPicture
                        ? Color(red: 0.11, green: 0.11, blue: 0.118).opacity(0.72)
                        : lightChip
                            ? Color.white.opacity(0.92)
                            : Color(red: 0.39, green: 0.39, blue: 0.4).opacity(0.9))
            )
            .opacity(enabled ? 1 : 0.45)
            .padding([.top, .trailing], 8)
            // 点按区不小于 44 点
            .frame(minWidth: 44, minHeight: 44, alignment: .topTrailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(model.copy.previewOperateLabel)
        .accessibilityShowsLargeContentViewer {
            Label(model.copy.previewOperate, systemImage: "hand.tap.fill")
        }
    }

    private struct CardState: Equatable {
        let preview: CastPreview
        let playing: Bool
        let hasPicture: Bool
    }
}

/// 横放、正在投时右边那一栏：预览单独占一栏，照画面的比例
/// 尽量放大。左边的列表里这时不放预览。
///
/// 这一栏自己也是一个分组列表（只有一组一行）：卡片的圆角、颜色、离顶上多远都由系统照左边那个列表的样子画，
/// 两张卡齐头、一个模样。头一版是自己画的一块圆角底、在这一栏里居中——模拟器截图（iOS 26）上它的圆角比左边的卡小，
/// 顶也比左边的卡高出一截。
@MainActor
private struct CastPreviewColumn: View {
    @ObservedObject var model: CastViewModel
    let preview: CastPreview

    /// 这一栏的高里不归画面的那一截：列表在头一组上面留的空 35 点（模拟器截图上量的：iPhone 17e、iOS 26，卡的顶在
    /// 安全区顶下面 35 点）、这一行上下各 12 点的边、卡片下面留 13 点。画面照宽度放会比这一栏高的时候才用得上
    /// （竖的、4:3 的画面；小屏上 16:9 的也贴着这条线）。是估的：估大了画面被封矮、左右空出来（头一版估的 84，
    /// 截图上 16:9 的画面左右各空了 22 点）；估小了卡的底会伸到标签栏后面，所以这个列表不锁住，真伸出去了还能
    /// 拖上来看。
    private static let chrome: CGFloat = 72
    private static let leastHeight: CGFloat = 84

    var body: some View {
        GeometryReader { proxy in
            List {
                Section {
                    CastPreviewView(
                        model: model, preview: preview, placement: .sideColumn,
                        heightLimit: max(Self.leastHeight, proxy.size.height - Self.chrome))
                }
            }
            .insetGroupedList()
            .bouncesOnlyWhenTaller()
        }
    }
}

/// 预览那一块的框：平常照画面的比例整幅放下；`fixedHeight` 给了就通栏、定高（卡里辅助字号下压矮的那一种），画面由
/// 显示层自己照比例放在框里。`heightLimit` 给了（右边那一栏）：照比例放、可是不比它高——列表的一行只定了宽，
/// 竖的画面照宽度算会很高，所以封的是宽（宽 ≤ 高的上限 × 比例）。
private struct PreviewBox: ViewModifier {
    let shape: CGFloat
    let fixedHeight: CGFloat?
    var heightLimit: CGFloat?

    func body(content: Content) -> some View {
        if let fixedHeight {
            content.frame(maxWidth: .infinity).frame(height: fixedHeight)
        } else if let heightLimit {
            content.aspectRatio(shape, contentMode: .fit).frame(maxWidth: heightLimit * shape)
        } else {
            content.aspectRatio(shape, contentMode: .fit)
        }
    }
}

/// 预览在首页那张卡里的摆法：嵌在卡里，左右留边、圆角，和上面车机名
/// 那一行之间不画线——它是那一行的画面，不是另一项。右边单独一栏的只要圆角；单独一组（原来的三块）时照旧通栏。
private struct PreviewInset: ViewModifier {
    let placement: CastPreviewView.Placement

    func body(content: Content) -> some View {
        switch placement {
        case .card(let joinsRowAbove):
            content
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .listRowInsets(EdgeInsets(top: joinsRowAbove ? 2 : 10, leading: 14, bottom: 10, trailing: 14))
                .listRowSeparator(joinsRowAbove ? .hidden : .automatic, edges: .top)
                // 下面那条线从这一块的左边画起。不给的话系统拿这一行里头一段字（占位那一句）的左边当线头，
                // 只画出右半截（模拟器里看到的）
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        case .sideColumn:
            // 竖的画面比这一行窄：在行里居中。圆角剪在画面上，不剪在整行上
            content
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
        case .ownSection:
            content.listRowInsets(EdgeInsets())
        }
    }
}

/// 预览那一块中间的播放标记：占位上是浅灰的，盖在最后一帧上是半透明黑底白三角。
private struct PreviewPlayMarker: View {
    let overPicture: Bool

    var body: some View {
        Image(systemName: "play.fill")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(overPicture ? Color.white : Color.secondary)
            .frame(width: 44, height: 44)
            .background(Circle().fill(overPicture ? Color.black.opacity(0.35) : Color.gray.opacity(0.28)))
            .accessibilityHidden(true)
    }
}

/// 投着的时候预览下面固定三行实时数：画面、传输、声音，数字等宽，不折行；放不下时缩字，
/// 不截断——车机浏览器那一行后面接着在看的浏览器数，帧数到六位数时原字号放不下，截掉的正是它。
/// 最小缩到七成：照字宽估，「传输」那一行要到九位数的帧数才用得完这七成，实际到不了
/// （最大的几档辅助字号下最多折成三行）。
/// 只在这一组在屏上、App 在前台时订 `CastController.liveStats()`（订上才每秒算一份）；切走、滚出屏幕、退到后台就退订，
/// 回来时先留着上一份。这一组随投屏结束拿掉，下一次从「—」起。
@MainActor
struct LiveStatsSection: View {
    @ObservedObject var model: CastViewModel

    var body: some View {
        Section {
            LiveStatsGrid(model: model)
        } footer: {
            Text(model.copy.liveStatsFooter)
        }
    }
}

/// 实时三行本身（首页那张卡里直接放它，解释在详情里）。
@MainActor
struct LiveStatsGrid: View {
    @ObservedObject var model: CastViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var stats: LiveStats?

    var body: some View {
        let lines = model.presentation.liveStatsLines(stats)
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(lines.lines, id: \.title) { line in
                GridRow {
                    Text(line.title).foregroundStyle(.secondary)
                    // 最大的几档辅助字号下放开到三行：只给一行的话值只剩几个字。放不下（平常字号下一行、辅助字号下三行）就缩字，
                    // 行高由左边那一列撑着，不跟着变。放开到三行时断行只落在两段之间（「积压 50 毫秒」不拆成两半）
                    // 一段自己占一行时要几行就给几行（车机浏览器那一行有四段），不然最后一段被截掉
                    Text(Self.toned(line, wraps: typeSize.isAccessibilitySize))
                        .lineLimit(typeSize.isAccessibilitySize ? max(3, line.parts.count) : 1)
                        .minimumScaleFactor(0.7)
                        .truncationMode(.tail)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(line.spoken)
            }
        }
        .font(.footnote.monospacedDigit())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(lines.label)
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            for await next in model.liveStats() {
                stats = next
            }
        }
    }

    /// 一行的值，各段照展示层给的层次上色：好的绿（「有声」），要留意的橙（丢帧大于 0），
    /// 这两种略加粗；平常的段和分隔符不动。拼出来的字和 `line.value` 一样。
    /// - Parameter wraps: 值放开到几行：每一段写成不许在段里断行的样子（`LiveStatsLines.unbroken`），看上去的字不变。
    private static func toned(_ line: LiveStatsLines.Line, wraps: Bool) -> AttributedString {
        var whole = AttributedString()
        for (index, part) in line.parts.enumerated() {
            if index > 0 {
                whole += AttributedString(
                    wraps ? LiveStatsLines.wrappingPartSeparator : LiveStatsLines.partSeparator)
            }
            var piece = AttributedString(wraps ? LiveStatsLines.unbroken(part.text) : part.text)
            switch part.tone {
            case .plain:
                break
            case .good:
                piece.foregroundColor = .green
                piece.font = .footnote.monospacedDigit().weight(.semibold)
            case .warning:
                piece.foregroundColor = .orange
                piece.font = .footnote.monospacedDigit().weight(.semibold)
            }
            whole += piece
        }
        return whole
    }
}

/// 首页一行状态的样子：左边是状态的图示（车机、转圈、打勾、暂停、叹号），名字和下面一句。平常名字和那一句各占一行、
/// 放不下截断，所以状态怎么变行高都不变。
///
/// 辅助字号下换一个摆法：图示和名字一行，那一句在下面占满整行、不截断，断行只落在「·」后面。图示旁边那一栏在最大的
/// 几档字号下一行只放得下两三个字，「正在投屏 · 1904 × 672」断成「正在 / 投屏 · / 1904…」还被截掉（模拟器里
/// 看到的）；这几档下行高本来就跟着字走，不再守「总是两行」。
struct CastStatusLabel: View {
    let state: CastHomeRow.State
    var sink: SinkID?
    let title: String
    let subtitle: String
    /// 首页那张车机表里的一组（`CarTableGroup`）：图示画不画绿点、灰不灰，名字后面画哪几个小图标。不在那张表里
    /// 为 nil，照原来的画。
    var mark: CarTableGroup?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    CastStateMark(state: state, sink: sink, found: mark?.found)
                    Text(title).foregroundStyle(.primary)
                    links
                }
                Text(LiveStatsLines.wrappingAtParts(subtitle)).font(.subheadline)
                    .foregroundStyle(CastStateMark.tint(state))
            }
        } else {
            HStack(spacing: 12) {
                CastStateMark(state: state, sink: sink, found: mark?.found)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title).foregroundStyle(.primary).lineLimit(1)
                        links
                    }
                    Text(subtitle).font(.subheadline)
                        .foregroundStyle(CastStateMark.tint(state))
                        .lineLimit(1)
                }
            }
        }
    }

    /// 紧跟在名字后面：怎么搜到的、正在用哪一路。名字太长时截的是名字，图标不被挤掉；那一行最右边只有箭头。
    @ViewBuilder private var links: some View {
        if let mark, !mark.links.isEmpty {
            CarLinkIcons(links: mark.links, inUse: mark.inUse).fixedSize()
        }
    }
}

/// 一台车机的状态那一行（`CastStatusLabel`）。点它进详情。
@MainActor
struct HomeRowView: View {
    @ObservedObject var model: CastViewModel
    let row: CastHomeRow
    /// 盖过那一行原来的说法（首页那张卡上不写帧率）；nil 照原来的。
    var subtitle: String? = nil
    /// 首页那张车机表里的一组；不在那张表里为 nil。
    var mark: CarTableGroup? = nil

    var body: some View {
        NavigationLink(value: CastRoute.receiverDetails(row.id)) {
            CastStatusLabel(
                state: row.state, sink: row.receiver?.peer.sinkID, title: row.title,
                subtitle: subtitle ?? row.subtitle, mark: mark)
        }
        .accessibilityLabel(spokenLabel)
        .accessibilityHint(model.copy.cardDetails)
    }

    /// 名字里只换「 · 」（同名时带的地址）；那一句照 `CastCopy.spoken(_:)`。那张车机表里的一行，中间多半句
    /// 「怎么搜到的」（`CastPresentation.spokenHowFound`）。
    private var spokenLabel: String {
        let copy = model.copy
        let how = mark.flatMap { model.presentation.spokenHowFound($0) }.map { $0 + copy.spokenPause } ?? ""
        return row.title.replacingOccurrences(of: " · ", with: copy.spokenPause) + copy.spokenPause + how
            + copy.spoken(subtitle ?? row.subtitle)
    }
}

/// 「蓝牙听到车机」那一组（`CastPresentation.bluetoothCar`）：和一台车机那一组一个样子——一行状态、一行按钮，
/// 开始、停止时只换字。状态那一行点得进去的两种时候：并进来了一次没成的投屏（`BluetoothCarCard.detailRowID`），
/// 进那一次的详情；这一组在替上次用的那一台说话、又没在办（`BluetoothCarCard.detailCarKey`），进那一台车机的详情——
/// 不用先开始投屏就改得了它名下的设置。只是蓝牙里听到、认不出是哪一台的，名下什么都没有，不是能点进去的。说明在页脚。
@MainActor
struct BluetoothCarSection: View {
    @ObservedObject var model: CastViewModel
    let card: BluetoothCarCard
    /// 首页那张车机表里的一组：带着绿点和小图标，按钮交给控制器的是哪一台（`CarTableGroup.carID`）。不在那张表里
    /// 为 nil，照原来的画、照原来的办。
    var group: CarTableGroup? = nil

    var body: some View {
        let copy = model.copy
        let how = group.flatMap { model.presentation.spokenHowFound($0) }.map { $0 + copy.spokenPause } ?? ""
        let spoken = card.title + copy.spokenPause + how + copy.spoken(card.subtitle)
        Section {
            if let id = card.detailRowID {
                NavigationLink(value: CastRoute.receiverDetails(id)) { status }
                    .accessibilityLabel(spoken)
                    .accessibilityHint(copy.cardDetails)
            } else if let key = card.detailCarKey {
                NavigationLink(value: CastRoute.carDetails(key)) { status }
                    .accessibilityLabel(spoken)
                    .accessibilityHint(copy.cardDetails)
            } else {
                status
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(spoken)
            }
            // 蓝牙没要到热点、说的是清单里的那台车机：先给「填写热点名称和密码」（存好接着投它），「重试」在它下面。
            if let receiver = card.fillsHotspotFor {
                button(copy.fillInHotspot) {
                    // 那张车机表里的一组：存好照表里的入口投这一台（带着刚存的热点去连）。
                    if let car = group?.carID {
                        model.showWiFiEditor(for: receiver.peer, thenCastCar: car)
                    } else {
                        model.showWiFiEditor(for: receiver.peer, thenCast: receiver)
                    }
                }
            }
            switch card.action {
            case .start:
                button(copy.startCasting) { model.connectBluetoothCar() }
                    .disabled(!card.canAct)
            case .stop:
                button(copy.stopCasting, role: .destructive) { model.stopBluetoothCar() }
            case .retry:
                button(copy.retry) { model.connectBluetoothCar() }
            case .joinAndCast:
                button(copy.startCasting) { joinAndCast() }
                    .disabled(!card.canAct)
            case .retryJoin:
                button(copy.retry) { joinAndCast() }
                    .disabled(!card.canAct)
            }
        } footer: {
            if let footer = card.footer { Text(footer) }
        }
    }

    private var status: some View {
        CastStatusLabel(
            state: card.state, sink: CastPresentation.bluetoothCarProtocol, title: card.title,
            subtitle: card.subtitle, mark: group)
    }

    /// 那张车机表里的一组：点的是哪一台就投哪一台；不在那张表里的照旧是上次用的那一台。
    private func joinAndCast() {
        if let car = group?.carID { model.cast(toCar: car) } else { model.joinCarHotspotAndCast() }
    }

    private func button(_ title: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        RowButton(title: title, role: role, action: action)
            .accessibilityLabel(model.copy.action(title, on: card.title))
    }
}

/// 一台车机下面单独的那一行按钮：「开始投屏」「停止投屏」（红色）或「重试」。只换字，不换位置。
@MainActor
struct HomeActionRow: View {
    @ObservedObject var model: CastViewModel
    let row: CastHomeRow

    var body: some View {
        let copy = model.copy
        switch row.action {
        case .start:
            button(copy.startCasting) {
                if let receiver = row.receiver { model.cast(to: receiver) }
            }
            .disabled(!row.canAct)
        case .stop:
            button(copy.stopCasting, role: .destructive) { model.stopCasting() }
        case .retry:
            button(copy.retry) { model.retry() }
                .disabled(!row.canAct)
        case .stopWaiting:
            button(copy.cancel) { model.stopWaitingForReceiver() }
        case .setWiFi:
            // 每台各记各的：说的是这一行那一台记没记过；从「开始投屏」换来的存好就开始投它，从失败换来的存好就重试
            let peer = row.receiver?.peer ?? model.snapshot.failedPeer
            let saved = peer.flatMap { model.carWiFiSummaries[CastPresentation.wifiKey(for: $0)] }
            let failed = row.state == .failed
            let forBrowser = peer.map { ReceiverStyle.of($0.sinkID).group == .web } ?? false
            let wifiTitle =
                saved == nil
                ? (forBrowser ? copy.browserSetWiFi : copy.setWiFi)
                : (forBrowser ? copy.browserChangeWiFi : copy.changeWiFi)
            button(wifiTitle) {
                model.showWiFiEditor(for: peer, thenRetry: failed, thenCast: failed ? nil : row.receiver)
            }
        case .chooseCertificate(let replacing):
            // 上一次是因为证书没投成的：去换证书，存好了接着投这一行那一台
            button(replacing ? copy.certificateReplace : copy.certificateImport) {
                model.chooseCertificateFiles(thenCasting: row.id)
            }
            .disabled(model.certificateReading)
        }
    }

    private func button(_ title: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        RowButton(title: title, role: role, action: action)
            .accessibilityLabel(model.copy.action(title, on: row.title))
    }
}

/// 一次投屏此刻的样子，画在名字左边：没在投是车机的图示，连接中转圈，在投打勾，车机在别的界面暂停，失败叹号。
struct CastStateMark: View {
    let state: CastHomeRow.State
    /// 没在投时按接收端的种类画图示；不知道时画车。
    var sink: SinkID?
    /// 这一格的边长，跟着字号放大：里面的图示（`SymbolTile`）是跟着字号放大的，格子写死 30 点的话，辅助字号下图示
    /// 撑出格子，左边顶到卡片边、右边贴着字（模拟器截图上看到的）。
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 30
    /// 首页那张车机表里：这一趟搜到了画绿点，没搜到图示是灰的。不在那张表里为 nil，照原来的画。
    var found: Bool?

    init(state: CastHomeRow.State, sink: SinkID? = nil, found: Bool? = nil) {
        self.state = state
        self.sink = sink
        self.found = found
    }

    var body: some View {
        let style = sink.map { ReceiverStyle.of($0) }
        Group {
            switch state {
            case .idle:
                SymbolTile(
                    symbol: style?.symbol ?? "car.fill",
                    tint: found == false ? Color.gray : style?.tint.color ?? .blue
                )
                .overlay(alignment: .bottomTrailing) {
                    if found == true {
                        Circle().fill(Color.green)
                            .frame(width: side * 0.34, height: side * 0.34)
                            .overlay(Circle().stroke(Color.groupedCell, lineWidth: 2))
                            .offset(x: side * 0.1, y: side * 0.1)
                    }
                }
            case .busy:
                ProgressView()
            case .recovering:
                ProgressView().tint(.orange)
            case .live:
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
            case .away:
                Image(systemName: "pause.circle.fill").font(.title2).foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "exclamationmark.circle.fill").font(.title2).foregroundStyle(.red)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }

    /// 名字下面那一句的颜色：失败红，在重连橙，别的次要色。
    static func tint(_ state: CastHomeRow.State) -> Color {
        switch state {
        case .failed: return .red
        case .recovering: return .orange
        case .idle, .busy, .live, .away: return .secondary
        }
    }
}

/// 车机浏览器要打开的地址：每个网络一行，可以复制。
@MainActor
struct BrowserAddressSection: View {
    @ObservedObject var model: CastViewModel

    var body: some View {
        let copy = model.copy
        let addresses =
            model.browserReceiverPort.map {
                model.presentation.browserAddresses(model.snapshot.localAddresses, port: $0)
            } ?? []
        Section {
            if addresses.isEmpty {
                Label(copy.noAddress, systemImage: "wifi.slash")
            } else {
                ForEach(addresses) { address in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(address.url).font(.body.monospaced()).textSelection(.enabled)
                            Text(copy.viaInterface(address.interfaceName))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        CopyButton(text: address.url, copied: copy.copied) { Text(copy.copy) }
                            .buttonStyle(.pill)
                    }
                }
            }
        } header: {
            Text(copy.openInBrowser)
        } footer: {
            if !addresses.isEmpty { Text(copy.browserFooter) }
        }
        .onAppear { model.showsBrowserAddresses = true }
        .onDisappear { model.showsBrowserAddresses = false }
    }
}
#endif
