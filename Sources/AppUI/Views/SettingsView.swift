#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import Foundation
import SwiftUI

/// 设置：只放现在就有地方生效的项。
@MainActor
struct SettingsView: View {
    @ObservedObject var model: CastViewModel
    @Environment(\.openURL) private var openURL
    @State private var confirmsClearingDiagnostics = false

    // 分成几组各自成一个属性：整页写成一个结果构造器表达式，类型检查会超时。
    var body: some View {
        let copy = model.copy
        // 调试启动参数 `-CastLinkSettings diagnostics`：「诊断信息」那一组和它下面「实验功能」那一行提到最前面画
        // （画法一样，只是位置），好在模拟器里截图——那里滚不了屏。平常它们在页尾、「关于」上面。
        let diagnosticsFirst = model.settingsStart == .diagnostics
        // `-CastLinkSettings certificate`：同样的办法把「MFi 证书」那一组和「关于」提到最前面画——自带证书的包里
        // 这两处都没有证书（那一组不出现、「关于」里没有那一行），不带证书的包里都有，截图要看得到
        let certificateFirst = model.settingsStart == .certificate
        let bluetooth = model.presentation.bluetoothPermissionRow(
            model.bluetoothAvailability, in: model.snapshot)
        Form {
            if let bluetooth { BluetoothPermissionSection(row: bluetooth) }
            if diagnosticsFirst {
                diagnosticsSection
                experimentsEntrySection
            }
            if certificateFirst {
                CertificateSettingsSection(model: model)
                aboutSection
            }
            protocolSection
            videoSection
            previewSection
            audioSection
            shortcutsSection
            trailingSections(diagnosticsFirst: diagnosticsFirst, certificateFirst: certificateFirst)
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(copy.settingsTitle)
        .onDisappear { model.certificatePageDisappeared() }
        // 和「移除 MFi 证书」那个确认框一个样子：不要标题，一句正文说清后果，红色按钮，取消。
        .confirmationDialog(
            copy.clearDiagnostics, isPresented: $confirmsClearingDiagnostics, titleVisibility: .hidden
        ) {
            Button(copy.clearDiagnosticsConfirm, role: .destructive) { model.clearDiagnostics() }
            Button(copy.cancel, role: .cancel) {}
        } message: {
            Text(copy.clearDiagnosticsMessage(mentionsCertificate: model.certificateImporter != nil))
        }
    }

    /// 页尾那几组，照平常的次序：MFi 证书、诊断信息和实验功能、关于。被调试启动参数提到最前面画的不在这里再画一遍。
    /// 单拿出来是为了上面那一页的结果构造器里直接摆的项不超过十个。
    @ViewBuilder
    private func trailingSections(diagnosticsFirst: Bool, certificateFirst: Bool) -> some View {
        if !certificateFirst { CertificateSettingsSection(model: model) }
        if !diagnosticsFirst {
            diagnosticsSection
            experimentsEntrySection
        }
        if !certificateFirst { aboutSection }
    }

    private var videoSection: some View {
        let copy = model.copy
        return Section {
            Picker(selection: frameRate) {
                ForEach(
                    CastPresentation.frameRateOptions(current: model.snapshot.settings.maxFrameRate),
                    id: \.self
                ) {
                    value in
                    Text(copy.framesPerSecond(String(value))).tag(value)
                }
            } label: {
                Label {
                    Text(copy.maxFrameRate)
                } icon: {
                    SymbolTile(symbol: "speedometer", tint: .indigo)
                }
            }
            // 只有几档：点一下就地弹出来选，不另进一页
            .pickerStyle(.menu)
            Picker(selection: resolution) {
                ForEach(CastSettings.Resolution.allCases, id: \.self) { value in
                    Text(copy.resolutionName(value)).tag(value)
                }
            } label: {
                Label {
                    Text(copy.resolutionLimit)
                } icon: {
                    SymbolTile(symbol: "aspectratio", tint: .indigo)
                }
            }
            // 和上面那一行一个样：就地弹出来选
            .pickerStyle(.menu)
        } header: {
            Text(copy.video)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(copy.frameRateFooter)
                Text(copy.resolutionFooter)
            }
        }
    }

    /// 「首页显示投屏画面」：当场生效。
    private var previewSection: some View {
        let copy = model.copy
        return Section {
            Toggle(isOn: showsPreview) {
                Label {
                    Text(copy.previewToggle)
                } icon: {
                    SymbolTile(symbol: "display", tint: .indigo)
                }
            }
        } footer: {
            Text(copy.previewFooter)
        }
    }

    private var showsPreview: Binding<Bool> {
        Binding(
            get: { model.snapshot.settings.showsPreview },
            set: { model.setShowsPreview($0) })
    }

    /// 「投屏时传输声音」：对下一次投屏生效。传整份快照：正投着的时候拨了，
    /// 页脚说这一遍照开投时的走（`CastPresentation.audioSetting`）。
    private var audioSection: some View {
        let row = model.presentation.audioSetting(model.snapshot)
        return Section {
            Toggle(isOn: sendsAudio(row)) {
                Label {
                    Text(row.title)
                } icon: {
                    SymbolTile(symbol: "speaker.wave.2.fill", tint: .pink)
                }
            }
        } header: {
            Text(row.header)
        } footer: {
            Text(row.footer)
        }
    }

    private func sendsAudio(_ row: AudioSettingRow) -> Binding<Bool> {
        Binding(
            get: { row.isOn },
            set: { model.setSendsAudio($0) })
    }

    /// 「快捷指令」：两条 `castlink://` 链接摆在那儿，长按能拷（脚注说明放进「快捷指令」App 怎么用）。
    /// 链接怎么认、认了之后办什么在 `CastShortcutLink` 与 `CastViewModel.handleShortcutURL`。
    private var shortcutsSection: some View {
        let copy = model.copy
        return Section {
            ShortcutLinkRow(
                title: copy.shortcutStart, link: CastShortcutLink.start,
                symbol: "play.circle.fill", tint: .green, copyTitle: copy.shortcutCopy)
            ShortcutLinkRow(
                title: copy.shortcutStop, link: CastShortcutLink.stop,
                symbol: "stop.circle.fill", tint: .red, copyTitle: copy.shortcutCopy)
        } header: {
            Text(copy.shortcuts)
        } footer: {
            Text(copy.shortcutsFooter)
        }
    }

    /// 「投屏协议」：EasyConn / CL / 浏览器下拉选一个，首页只搜这一种。投着的时候是灰的。
    private var protocolSection: some View {
        let copy = model.copy
        let choice = model.presentation.protocolChoice(
            model.snapshot.receiverProtocols, selected: model.snapshot.selectedReceiverProtocol,
            casting: model.snapshot.session != nil)
        return Section {
            Picker(selection: receiverProtocol) {
                ForEach(choice.options) { option in
                    Text(option.title).tag(Optional(option.id))
                }
            } label: {
                Label {
                    Text(copy.castProtocol)
                } icon: {
                    SymbolTile(symbol: "dot.radiowaves.left.and.right", tint: .blue)
                }
            }
            .pickerStyle(.menu)
            .disabled(!choice.enabled)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let lockedNote = choice.lockedNote { Text(lockedNote) }
                Text(choice.explanation)
            }
        }
    }

    private var receiverProtocol: Binding<SinkID?> {
        Binding(
            get: { model.snapshot.selectedReceiverProtocol },
            set: { id in
                if let id { model.selectReceiverProtocol(id) }
            })
    }

    @ViewBuilder private var diagnosticsSection: some View {
        let copy = model.copy
        if let file = model.diagnosticsFile {
            Section {
                ExportDiagnosticsLink(file: file, title: copy.exportAllDiagnostics, copy: copy)
                // 正投着不让清：这一遍开头的记录没了，剩下半截读不了。带图标：和上面两行的字从同一条线起
                // （原来只有字、顶着左边，模拟器截图上和上面两行对不齐）
                Button(role: .destructive) {
                    confirmsClearingDiagnostics = true
                } label: {
                    Label(copy.clearDiagnostics, systemImage: "trash")
                }
                .disabled(!model.canClearDiagnostics)
            } header: {
                Text(copy.diagnostics)
            } footer: {
                if model.canClearDiagnostics {
                    Text(copy.diagnosticsExportFooter)
                } else {
                    Text(
                        [copy.diagnosticsExportFooter, copy.clearDiagnosticsWhileCasting].joined(
                            separator: "\n"))
                }
            }
        }
    }

    /// 「关于」：版本、许可；组合根接了配件证书这件事时多一行，说装的是哪一种包（内置的 / 要导入的）、证书现在怎样。
    /// 「实验功能」那一行（放在二级页面）：设置页上只有这一行，行尾写开了几项
    /// （一项都没开不写），点进去是各项（`ExperimentsPage`）。正式包里也有；没有在试的功能时这一行不出现。
    @ViewBuilder private var experimentsEntrySection: some View {
        if let entry = model.presentation.experimentsEntry(model.snapshot.settings.experiments) {
            Section {
                NavigationLink(value: SettingsRoute.experiments) {
                    LabeledContent {
                        if let value = entry.value { Text(value) }
                    } label: {
                        Label(entry.title, systemImage: "testtube.2")
                    }
                }
            }
        }
    }

    private var aboutSection: some View {
        let copy = model.copy
        return Section(copy.about) {
            // 长按能拷：报问题时把提交号发给我们。
            LabeledContent(copy.version) { Text(Self.appVersion).textSelection(.enabled) }
            if let certificate = model.presentation.certificateAbout(
                model.snapshot, canImport: model.certificateImporter != nil, now: Date())
            {
                LabeledContent(certificate.title, value: certificate.value)
            }
            LabeledContent(copy.license, value: "AGPL-3.0")
            RepositoryLinkRow(link: model.presentation.repositoryLink) { openURL($0) }
        }
    }

    private var frameRate: Binding<Int> {
        Binding(
            get: { model.snapshot.settings.maxFrameRate },
            set: { value in
                var settings = model.snapshot.settings
                settings.maxFrameRate = value
                model.update(settings)
            })
    }

    private var resolution: Binding<CastSettings.Resolution> {
        Binding(
            get: { model.snapshot.settings.resolution },
            set: { value in
                var settings = model.snapshot.settings
                settings.resolution = value
                model.update(settings)
            })
    }

    /// 提交号 + 编译时间（`AppBuildStamp`，这一行用不带年份的短写法）；构建时没给的话退回版本号。
    private static var appVersion: String {
        AppBuildStamp(info: Bundle.main.infoDictionary ?? [:]).shortDisplay
    }
}

/// 设置页「关于」里的源代码仓库一行：点了由系统浏览器打开完整地址，不随投屏置灰。
@MainActor
struct RepositoryLinkRow: View {
    let link: RepositoryLink
    let open: (URL) -> Void

    func tap() {
        open(link.url)
    }

    var body: some View {
        Button(action: tap) {
            LabeledContent {
                HStack(spacing: 6) {
                    Text(link.display)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "arrow.up.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            } label: {
                Text(link.title)
                    .foregroundStyle(Color.primary)
            }
        }
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isLink)
        .accessibilityHint(link.accessibilityHint)
    }
}

/// 「实验功能」那一页（设置页上那一行点进去）：做完了、真机还没验过的功能，一项一个开关（或者几档里选一档），
/// 照 `Experiments.all` 画，一项都没开也是这几行。每一行的字和「拨了之后什么时候算数」那一句是展示层拼好的
/// （`CastPresentation.experimentRows`）；页脚说这些还在测试、更改过默认设置的会记入诊断。
@MainActor
struct ExperimentsPage: View {
    @ObservedObject var model: CastViewModel

    var body: some View {
        let copy = model.copy
        // 照整份设置画（支持按其他设置联动置灰的实验项）。
        let rows = model.presentation.experimentRows(model.snapshot.settings)
        Form {
            Section {
                ForEach(rows) { row in
                    ExperimentRowView(model: model, row: row)
                }
            } footer: {
                Text(copy.experimentsFooter)
            }
        }
        .navigationTitle(copy.experimentsSection)
        .inlineNavigationTitle()
    }
}

/// 「实验功能」那一页的一行。开关那一种：标题，下面一句说明（脚注字号、次要色、可折行），右边开关；
/// 几选一那一种：标题、右边当前那一档，下面同样一句说明，点进去选。几选一的也要带说明：它夹在一排开关中间，
/// 只有标题和当前那一档时看着像一行现状，不像要点进去选的（实车上这一行一次没被点进去过）。
@MainActor
private struct ExperimentRowView: View {
    @ObservedObject var model: CastViewModel
    let row: ExperimentRow

    var body: some View {
        switch row.control {
        case .toggle(let isOn):
            Toggle(isOn: Binding(get: { isOn }, set: { model.setExperiment(row.id, on: $0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                    Text(row.note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // 置灰的那一行：开关照存着的值画、拨不动；说明那一句已经换成了原因。
            .disabled(!row.isEnabled)
        case .choice(let options, let selected):
            NavigationLink(value: SettingsRoute.experimentChoice(row.id)) {
                VStack(alignment: .leading, spacing: 2) {
                    // 标题放不下时折行的是它，当前那一档整个留在右边
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.title)
                        Spacer(minLength: 8)
                        Text(options.first { $0.id == selected }?.label ?? selected)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    Text(row.note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// 「实验功能」里几选一的那一项点进去的那一页：各档一行、当前那一档打勾；页脚是那一句说明和「拨了之后什么时候
/// 算数」。当前选的从视图模型现读，选了当场跟着变。
@MainActor
struct ExperimentChoicePage: View {
    @ObservedObject var model: CastViewModel
    let id: String

    var body: some View {
        let row = model.presentation.experimentRows(model.snapshot.settings.experiments).first { $0.id == id }
        Form {
            if let row, case .choice(let options, let selected) = row.control {
                Section {
                    ForEach(options) { option in
                        Button {
                            model.chooseExperiment(id, option.id)
                        } label: {
                            HStack {
                                // 各档的字是正文的颜色、只有勾是强调色（系统「设置」里的选项就是这样）。写成
                                // `.foregroundStyle(.primary)` 不行：按钮里的「主要」一级就是强调色，模拟器截图上字是蓝的
                                Text(option.label).foregroundStyle(Color.primary)
                                Spacer()
                                if option.id == selected {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                } footer: {
                    Text(row.note)
                }
            }
        }
        .navigationTitle(row?.title ?? "")
        // 推进来的页面用小标题，和别的二级页一样。漏了这一句时这一页跟着设置页用大标题：模拟器截图上（一起来就
        // 停在这一页、又刚从横屏转回来）大标题没收好，压在头一档那一行上，字看不见
        .inlineNavigationTitle()
    }
}

/// 设置 ›「快捷指令」里的一行：左边图标加名字，右边等宽字体写着链接本身（`castlink://start`）。
/// 链接可选中；长按弹「拷贝链接」——「快捷指令」App 的「打开 URL」里要粘的就是它。
@MainActor
struct ShortcutLinkRow: View {
    let title: String
    let link: String
    let symbol: String
    let tint: Color
    let copyTitle: String

    var body: some View {
        LabeledContent {
            Text(link)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .textSelection(.enabled)
        } label: {
            Label {
                Text(title)
            } icon: {
                SymbolTile(symbol: symbol, tint: tint)
            }
        }
        .contextMenu {
            Button {
                Pasteboard.copy(link)
            } label: {
                Label(copyTitle, systemImage: "doc.on.doc")
            }
        }
    }
}
#endif
