#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import Foundation
import SwiftUI

/// 「详情」：主屏只留三段——本次投屏的状态与操作（停止 / 重试）、
/// 本车机设置（Wi‑Fi / 屏幕 DPI），以及底部「连接诊断 ›」（一行概要）与「投屏记录 ›」。
/// 详细信息、60 秒吞吐图、四段连接过程与原始日志收进二级「连接诊断」，主屏不跑定时重读。
@MainActor
struct CastDetailView: View {
    @ObservedObject var model: CastViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    /// 从首页哪一台点进来的；那一台不在列表里了（正在投的、刚失败的那台下线了）时照旧说这一次投屏。
    var receiverID: String?
    /// 从首页最前面那一组的名字那一行点进来的那一台车机（它名下那几样设置的键）：它不在清单里也说得了它——
    /// 没在投，下面是它名下的设置；它随后出现在清单里，这一页就换成清单里那一行的详情
    /// （`CastPresentation.carDetails(forKey:in:)`）。
    var carKey: String?
    @State private var entry: CastHistoryEntry?
    /// 浏览器详情页「投屏 Wi‑Fi」密码默认遮掩；仅在当前页点眼睛时短暂显示明文，离页、退后台或凭据变更立即复原。
    @State private var revealsBrowserWiFiPassword = false
    @State private var revealedBrowserWiFiPassword: String?
    @State private var confirmsClearBrowserWiFi = false
    @State private var clearingBrowserWiFiKey: String?
    @State private var confirmsDeleteCar = false
    @State private var deletingCarKey: String?
    @State private var deleteCarFailed = false

    var body: some View {
        let copy = model.copy
        let car = carKey.flatMap { model.presentation.carDetails(forKey: $0, in: model.snapshot) }
        let receiver =
            receiverID.flatMap { id in model.snapshot.receivers.rows.first { $0.peer.id == id } } ?? car?.row
        let detail = model.presentation.castDetail(
            model.snapshot, history: entry, receiver: receiver, receiverIsListed: car?.isListed ?? true,
            savedWiFi: model.savedWiFi,
            waitedForInCar: model.waitedForInCar, canImportCertificate: model.certificateImporter != nil,
            bluetoothIsAsking: CastPresentation.isAskingCarOverBluetooth(model.bluetoothCarConnection))
        let activeSession = Self.activeSession(in: model.snapshot, for: receiver)
        let peer = receiver?.peer ?? model.snapshot.session?.peer ?? model.snapshot.failedPeer
        let settingsCar = model.presentation.settingsCar(about: receiver, in: model.snapshot)
        let wifiPeer = settingsCar?.peer ?? peer
        let browserWiFi =
            model.carWiFi != nil
            ? peer.flatMap {
                model.presentation.browserWiFiDetail(
                    of: $0, in: model.snapshot, savedWiFi: model.carWiFiSummaries)
            }
            : nil
        let showsDiagnostics =
            detail.history != nil || !detail.numbers.isEmpty
            || (activeSession != nil && !model.history.isEmpty)
        let management = model.presentation.carManagement(about: receiver, in: model.snapshot)
        let bluetooth = model.presentation.bluetoothPermissionRow(
            model.bluetoothAvailability, in: model.snapshot)
        List {
            if let bluetooth { BluetoothPermissionSection(row: bluetooth) }
            Section {
                HStack(spacing: 12) {
                    CastStateMark(state: detail.state)
                    if let status = detail.status {
                        Text(status).foregroundStyle(CastStateMark.tint(detail.state))
                            .accessibilityLabel(copy.spoken(status))
                    }
                }
                if let explanation = detail.explanation {
                    Text(explanation).font(.subheadline).foregroundStyle(.secondary)
                }
                // 说的是哪一台就填哪一台的（每台各记各的）；暂定蓝牙失败归属到上次车机时按真车机键读写。
                let saved = wifiPeer.flatMap { model.carWiFiSummaries[CastPresentation.wifiKey(for: $0)] }
                let forBrowser = wifiPeer.map { ReceiverStyle.of($0.sinkID).group == .web } ?? false
                let wifiTitle =
                    saved == nil
                    ? (forBrowser ? copy.browserSetWiFi : copy.setWiFi)
                    : (forBrowser ? copy.browserChangeWiFi : copy.changeWiFi)
                // 在等它重新出现时再改一次 Wi‑Fi：存好照样重新等（算失败之后改的）
                let failed = detail.state == .failed || detail.action == .stopWaiting
                // 改车机热点和「重试」都在时分主次：主的在前、照平常的样子，次的在后、次要色
                let wifiFirst = detail.offersWiFiSettings && detail.prefersWiFiSettings
                if wifiFirst {
                    RowButton(title: wifiTitle) { model.showWiFiEditor(for: wifiPeer, thenRetry: failed) }
                }
                switch detail.action {
                case .stop?:
                    RowButton(title: copy.stopCasting, role: .destructive) { model.stopCasting() }
                case .retry?:
                    RowButton(title: wifiFirst ? copy.retryAnyway : copy.retry, quiet: wifiFirst) {
                        model.retry()
                    }
                case .start?:
                    if let receiver {
                        RowButton(title: copy.startCasting) { model.cast(to: receiver) }
                            .disabled(!detail.canAct)
                    }
                case .setWiFi?:
                    RowButton(title: wifiTitle) {
                        model.showWiFiEditor(
                            for: wifiPeer, thenRetry: failed, thenCast: failed ? nil : receiver)
                    }
                    .disabled(!detail.canAct)
                case .stopWaiting?:
                    RowButton(title: copy.cancel) { model.stopWaitingForReceiver() }
                case .chooseCertificate(let replacing)?:
                    // 上一次是因为证书没投成的：去换证书，存好了接着投这一台（首页那一行同一个按钮）
                    RowButton(title: replacing ? copy.certificateReplace : copy.certificateImport) {
                        model.chooseCertificateFiles(thenCasting: receiverID ?? model.snapshot.failedPeer?.id)
                    }
                    .disabled(model.certificateReading)
                case nil:
                    EmptyView()
                }
                if detail.offersWiFiSettings, !wifiFirst {
                    RowButton(title: wifiTitle, quiet: detail.action != nil) {
                        model.showWiFiEditor(for: wifiPeer, thenRetry: failed)
                    }
                }
            }
            if detail.showsBrowserAddresses {
                BrowserAddressSection(model: model)
            }
            if let browserWiFi, let peer {
                browserWiFiSection(browserWiFi, peer: peer)
            }
            inCarInterfaceSection(model.presentation.settingsCar(about: receiver, in: model.snapshot))
            if let management {
                Section {
                    Toggle(
                        management.autoConnectTitle,
                        isOn: Binding(
                            get: { management.autoConnect },
                            set: { model.setCarAutoConnect($0, for: management.receiverKey) }
                        ))
                } footer: {
                    Text(management.autoConnectFooter)
                }
            }
            if let browserWiFi, let clearTitle = browserWiFi.clearTitle {
                Section {
                    Button(clearTitle, role: .destructive) { confirmsClearBrowserWiFi = true }
                        .disabled(clearingBrowserWiFiKey != nil)
                        .confirmationDialog(
                            clearTitle, isPresented: $confirmsClearBrowserWiFi, titleVisibility: .hidden
                        ) {
                            Button(clearTitle, role: .destructive) {
                                clearingBrowserWiFiKey = browserWiFi.receiverKey
                            }
                            Button(copy.cancel, role: .cancel) {}
                        } message: {
                            Text(browserWiFi.clearMessage)
                        }
                }
            }
            Section {
                if showsDiagnostics {
                    let summary = detail.history?.diagnosticsSummary
                    let failed = detail.history?.diagnosticsFailed == true
                    NavigationLink {
                        LiveCastDiagnosticsView(model: model, receiverID: receiverID, initialEntry: entry)
                    } label: {
                        LabeledContent {
                            if let summary {
                                Text(summary)
                                    .foregroundStyle(failed ? Color.red : Color.secondary)
                                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            }
                        } label: {
                            Text(copy.connectionDiagnostics)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(copy.connectionDiagnostics)
                        .accessibilityValue(summary.map(copy.spoken) ?? "")
                    }
                }
                NavigationLink(copy.recentCasts) { RecentCastsView(model: model) }
            }
            if let management {
                Section {
                    Button(management.deleteTitle, role: .destructive) {
                        deleteCarFailed = false
                        confirmsDeleteCar = true
                    }
                    .disabled(!management.canDelete || deletingCarKey != nil)
                } footer: {
                    if let note = management.deleteDisabledNote {
                        Text(note)
                    } else if deleteCarFailed {
                        Text(copy.deleteCarFailed).foregroundStyle(.red)
                    }
                }
                .confirmationDialog(
                    management.deleteTitle, isPresented: $confirmsDeleteCar, titleVisibility: .hidden
                ) {
                    Button(management.deleteConfirmTitle, role: .destructive) {
                        deletingCarKey = management.receiverKey
                    }
                    Button(copy.cancel, role: .cancel) {}
                } message: {
                    Text(management.deleteMessage)
                }
            }
        }
        .navigationTitle(detail.title)
        // 这一页也能发起换证书（因为证书没投成的那一次）：离开时选了一半的丢掉，和首页、设置一样；
        // 浏览器投屏 Wi‑Fi 密码明文仅留在此页，离开立即复原遮掩。
        .onDisappear {
            model.certificatePageDisappeared()
            hideBrowserWiFiPassword()
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { hideBrowserWiFiPassword() }
        }
        .onChange(of: model.carWiFiSummaries) { _ in
            hideBrowserWiFiPassword()
        }
        // 表单以 .sheet 弹在根视图上，开关表单不触发本页 onDisappear；只改密码不改网名时摘要也不变，
        // 故表单弹出或关闭时一律立刻复原遮掩、清掉旧明文。
        .onChange(of: model.showsWiFiEditor) { _ in
            hideBrowserWiFiPassword()
        }
        .task {
            if model.carWiFi != nil { await model.reloadCarWiFi() }
        }
        .task(id: revealsBrowserWiFiPassword ? browserWiFi?.receiverKey : nil) {
            guard revealsBrowserWiFiPassword, let key = browserWiFi?.receiverKey else { return }
            let password = await model.savedCarWiFiPassword(for: key)
            guard !Task.isCancelled, revealsBrowserWiFiPassword else { return }
            revealedBrowserWiFiPassword = password
        }
        .task(id: clearingBrowserWiFiKey) {
            guard let key = clearingBrowserWiFiKey else { return }
            _ = await model.clearCarWiFi(for: key)
            hideBrowserWiFiPassword()
            clearingBrowserWiFiKey = nil
        }
        .task(id: deletingCarKey) {
            guard let key = deletingCarKey else { return }
            deleteCarFailed = false
            let deleted = await model.deleteCar(receiverKey: key)
            deletingCarKey = nil
            if deleted { dismiss() } else { deleteCarFailed = true }
        }
        // 主屏只显示一行概要，不跑定时轮询：进页或投屏阶段变化时读一次，刚结束时最多补读一次等收尾落盘。
        .task(id: refreshKey) {
            guard scenePhase == .active else { return }
            entry = await Self.latest(model)
            if model.snapshot.session == nil,
                entry == nil || entry?.detail.stages.contains(where: { $0.state == .inProgress }) == true
            {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                entry = await Self.latest(model)
            }
        }
    }

    private struct RefreshKey: Equatable {
        let active: Bool
        let casting: Bool
        let streaming: Bool
        let lastEnding: SessionEnding?
        let hasFailure: Bool
    }

    private var refreshKey: RefreshKey {
        let session = model.snapshot.session
        var streaming = false
        if let session, case .streaming = session.phase { streaming = true }
        return RefreshKey(
            active: scenePhase == .active, casting: session != nil, streaming: streaming,
            lastEnding: model.snapshot.lastEnding, hasFailure: model.snapshot.lastFailure != nil)
    }

    /// 正在进行的会话是否属于当前这一台车机（未指定 `receiver` 时视为当前会话）。
    static func activeSession(in snapshot: CastSnapshot, for receiver: ReceiverRow?) -> SessionSnapshot? {
        guard let session = snapshot.session else { return nil }
        guard let receiver else { return session }
        return CastPresentation.isSameReceiver(receiver.peer, session.peer) ? session : nil
    }

    /// 最近那一次投屏在记录里的样子。读文件放到后台：记录文件可能有上百 KB。
    static func latest(_ model: CastViewModel) async -> CastHistoryEntry? {
        guard let stores = model.diagnostics?.stores else { return nil }
        let presentation = model.presentation
        let now = Date()
        return await Task.detached(priority: .userInitiated) {
            presentation.castHistory(stores.flatMap { $0.records() }, now: now, limit: 1).first
        }.value
    }

    private func hideBrowserWiFiPassword() {
        revealsBrowserWiFiPassword = false
        revealedBrowserWiFiPassword = nil
    }

    /// 浏览器详情里独立的「投屏 Wi‑Fi」分组：名称点开表单修改；已存密码时密码行默认遮掩，点右侧眼睛原地显隐。
    @ViewBuilder
    private func browserWiFiSection(_ wifi: BrowserWiFiDetail, peer: DiscoveredPeer) -> some View {
        let copy = model.copy
        let titleStyle: HierarchicalShapeStyle = wifi.isEditable ? .primary : .tertiary
        let valueStyle: HierarchicalShapeStyle = wifi.isEditable ? .secondary : .tertiary
        Section {
            Button {
                hideBrowserWiFiPassword()
                model.showWiFiEditor(for: peer)
            } label: {
                LabeledContent {
                    HStack(spacing: 6) {
                        Text(wifi.nameValue).foregroundStyle(valueStyle)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                } label: {
                    Text(wifi.nameLabel)
                }
            }
            .foregroundStyle(titleStyle)
            .disabled(!wifi.isEditable)

            if wifi.passwordState == .saved {
                let shown = CastPresentation.displayedBrowserWiFiPassword(
                    wifi, revealed: revealsBrowserWiFiPassword, loadedPassword: revealedBrowserWiFiPassword)
                let showsPlain =
                    revealsBrowserWiFiPassword && !(revealedBrowserWiFiPassword ?? "").isEmpty
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(shown)
                            .foregroundStyle(valueStyle)
                            .font(showsPlain ? .body.monospaced() : .body)
                            .lineLimit(1)
                        Button {
                            if revealsBrowserWiFiPassword {
                                hideBrowserWiFiPassword()
                            } else {
                                revealsBrowserWiFiPassword = true
                            }
                        } label: {
                            Image(systemName: revealsBrowserWiFiPassword ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tint)
                        .accessibilityLabel(
                            revealsBrowserWiFiPassword ? copy.wifiHidePassword : copy.wifiShowPassword)
                    }
                } label: {
                    Text(wifi.passwordLabel)
                }
            } else {
                Button {
                    model.showWiFiEditor(for: peer)
                } label: {
                    LabeledContent {
                        HStack(spacing: 6) {
                            Text(wifi.maskedPasswordValue).foregroundStyle(valueStyle)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    } label: {
                        Text(wifi.passwordLabel)
                    }
                }
                .foregroundStyle(titleStyle)
                .disabled(!wifi.isEditable)
            }
        } header: {
            Text(wifi.header)
        }
    }

    /// 「车载界面」那一组：这一台的车机热点和「屏幕 DPI」；内容源不是车载界面时没有。帧率上限不在这里——它只有
    /// 设置里全局的那一条。
    ///
    /// 这一台名下什么都不记时（扫描找到的车机，`isEditable == false`）两行都置灰、点不进去：点进去改了
    /// 也存不下，页脚说为什么。
    @ViewBuilder private func inCarInterfaceSection(_ receiver: ReceiverRow?) -> some View {
        let copy = model.copy
        let dpi = model.presentation.screenDPI(about: receiver, in: model.snapshot)
        let peer = receiver?.peer ?? model.snapshot.session?.peer ?? model.snapshot.failedPeer
        // 这台车机的 Wi‑Fi：各记各的，没记过「未设置」；点开就是同一张表单
        let wifi = peer.flatMap {
            model.presentation.receiverWiFi(of: $0, in: model.snapshot, savedWiFi: model.carWiFiSummaries)
        }
        // 车机热点那一行自己定了字的颜色，系统不会替它变灰：点不了的时候自己换成淡的那一级
        let wifiEditable = wifi?.isEditable ?? true
        let wifiTitleStyle: HierarchicalShapeStyle = wifiEditable ? .primary : .tertiary
        let wifiValueStyle: HierarchicalShapeStyle = wifiEditable ? .secondary : .tertiary
        if dpi != nil || wifi != nil {
            Section {
                if let wifi, let peer {
                    Button {
                        model.showWiFiEditor(for: peer)
                    } label: {
                        LabeledContent {
                            HStack(spacing: 6) {
                                Text(wifi.value).foregroundStyle(wifiValueStyle)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                        } label: {
                            Text(wifi.title)
                        }
                    }
                    .foregroundStyle(wifiTitleStyle)
                    .disabled(!wifi.isEditable)
                }
                if let dpi {
                    NavigationLink {
                        ScreenDPIView(setting: dpi, presentation: model.presentation) {
                            model.setScreenDPI($0, for: dpi.receiver)
                        }
                    } label: {
                        LabeledContent(copy.screenDPI, value: dpi.value)
                    }
                    .disabled(!dpi.isEditable)
                }
            } header: {
                Text(copy.inCarInterface)
            } footer: {
                let notes = [
                    dpi?.note, model.presentation.perCarSettingsNote(about: receiver, in: model.snapshot),
                ].compactMap { $0 }
                if !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(notes, id: \.self) { Text($0) }
                    }
                }
            }
        }
    }
}

/// 车机详情的二级「连接诊断」：复用 `CastHistorySections` 展示本次投屏记录的四段连接过程、
/// 投屏汇总、查看日志与复制原始记录；投屏进行中同步展示详细信息与 60 秒实时吞吐图，并按阶段定时重读记录。
@MainActor
private struct LiveCastDiagnosticsView: View {
    @ObservedObject var model: CastViewModel
    @Environment(\.scenePhase) private var scenePhase
    let receiverID: String?
    @State private var entry: CastHistoryEntry?

    init(model: CastViewModel, receiverID: String?, initialEntry: CastHistoryEntry?) {
        self.model = model
        self.receiverID = receiverID
        _entry = State(initialValue: initialEntry)
    }

    var body: some View {
        let copy = model.copy
        let receiver = receiverID.flatMap { id in model.snapshot.receivers.rows.first { $0.peer.id == id } }
        let detail = model.presentation.castDetail(
            model.snapshot, history: entry, receiver: receiver, savedWiFi: model.savedWiFi,
            waitedForInCar: model.waitedForInCar)
        let activeSession = CastDetailView.activeSession(in: model.snapshot, for: receiver)
        List {
            if !detail.numbers.isEmpty {
                Section {
                    ForEach(detail.numbers) { row in
                        SpokenLabeledContent(title: row.title, value: row.value, copy: copy)
                    }
                } header: {
                    Text(copy.sessionDetails)
                } footer: {
                    // 首页合成一张卡时，三行实时数下面那段解释挪到这里
                    if HomeView.castCardLayout != nil { Text(copy.liveStatsFooter) }
                }
            }
            if let session = activeSession, !model.history.isEmpty {
                sendingSection(session)
            }
            if let history = detail.history {
                if detail.numbers.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(history.summary)
                            if let stoppedAt = history.stoppedAt {
                                Text(stoppedAt).font(.subheadline).foregroundStyle(.red)
                            }
                        }
                    }
                }
                CastHistorySections(
                    detail: history, copy: copy,
                    export: model.diagnosticsFile(forCastStartedAt: history.started))
            }
        }
        .navigationTitle(copy.connectionDiagnostics)
        .inlineNavigationTitle()
        // 退到后台、锁屏时不读：界面不在屏上，回来接着读。出画、断了、不投了当场重读
        .task(id: followKey) {
            guard scenePhase == .active else { return }
            await follow()
        }
    }

    private struct FollowKey: Hashable {
        let active: Bool
        let casting: Bool
        let streaming: Bool
        let every: Double
    }

    private var followKey: FollowKey {
        let session = model.snapshot.session
        var streaming = false
        if let session, case .streaming = session.phase { streaming = true }
        return FollowKey(
            active: scenePhase == .active, casting: session != nil, streaming: streaming,
            every: CastPresentation.historyRefreshInterval(session))
    }

    /// 读这一次的记录：投着的时候隔一阵重读（`CastPresentation.historyRefreshInterval`），连接过程往下加；不投了再读一回
    /// （收尾的记录稍后才落盘）就停。
    private func follow() async {
        var lastRound = false
        while !Task.isCancelled {
            entry = await CastDetailView.latest(model)
            if lastRound { return }
            if model.snapshot.session == nil { lastRound = true }
            let every = CastPresentation.historyRefreshInterval(model.snapshot.session)
            try? await Task.sleep(nanoseconds: UInt64(every * 1_000_000_000))
        }
    }

    private func sendingSection(_ session: SessionSnapshot) -> some View {
        let copy = model.copy
        let presentation = model.presentation
        let history = model.history
        let throughput = session.throughput
        let frameRateScale = history.framesPerSecondScale(
            negotiated: CastPresentation.format(of: session.phase)?.fps)
        let bitrateScale = history.bitsPerSecondScale()
        return Section {
            #if canImport(Charts)
            ThroughputChart(
                label: copy.sentFrameRate,
                value: presentation.framesPerSecondText(throughput.framesPerSecond),
                points: history.samples.map(\.framesPerSecond), scale: frameRateScale,
                scaleText: String(Int(frameRateScale)), tint: .blue, copy: copy)
            ThroughputChart(
                label: copy.sentBitrate, value: CastPresentation.bitrateText(throughput.bitsPerSecond),
                points: history.samples.map(\.bitsPerSecond), scale: bitrateScale,
                scaleText: CastPresentation.bitrateText(bitrateScale), tint: .green, copy: copy)
            #else
            LabeledContent(
                copy.sentFrameRate, value: presentation.framesPerSecondText(throughput.framesPerSecond))
            LabeledContent(copy.sentBitrate, value: CastPresentation.bitrateText(throughput.bitsPerSecond))
            #endif
            LabeledContent(
                copy.framesSent, value: copy.frames(CastPresentation.grouped(throughput.totalFrames)))
            LabeledContent(copy.keyframes, value: String(throughput.totalKeyframes))
            LabeledContent(copy.reconnections, value: copy.times(session.reconnects))
        } header: {
            Text(copy.sending)
        } footer: {
            if presentation.showsStaticScreenHint(
                phase: session.phase, framesPerSecond: throughput.framesPerSecond)
            {
                Text(copy.staticScreenHint)
            }
        }
    }
}
#endif
