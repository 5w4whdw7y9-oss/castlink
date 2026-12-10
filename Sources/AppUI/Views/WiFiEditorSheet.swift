#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkPresentation
import SwiftUI

/// 填 Wi‑Fi 名称和密码的表单：首页和详情的「设置车机热点」、详情的「车机热点」及浏览器「投屏 Wi‑Fi」行都弹它。
/// 手机连着的那个 Wi‑Fi 的名称和密码，车载界面请手机来连时带上。打开时密码栏带着存着的那个
/// 密码：遮着，点眼睛能看、能直接改（原来是
/// 存着的密码不显示、只说「已保存」）。存着的那一份这一刻读不出来时照原来的：密码栏空着、
/// 说「已保存」。存好、清除后收起；没成功时留着填的内容，页脚说一句。
@MainActor
struct WiFiEditorSheet: View {
    @ObservedObject var model: CastViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var form = WiFiForm()
    @State private var saveFailed = false
    @State private var confirmsClear = false
    @State private var busy = false
    /// 正在填的密码显示出来；每次打开表单都是藏着的。
    @State private var revealsPassword = false
    @FocusState private var focus: Field?
    @Environment(\.dynamicTypeSize) private var typeSize
    /// 存好之后会不会接着投（右上角写「保存并投屏」还是「保存」）：表单弹出时定下来——存的那一下模型里的记号就清了，
    /// 按钮上的字不跟着跳。
    @State private var castsAfterSaving: Bool
    /// 打开时读出来、放进了密码栏的那个存着的密码（没读出来、没存过是 nil）：拿它判「改没改」。
    @State private var savedPassword: String?

    private enum Field { case name, password }

    init(model: CastViewModel) {
        self.model = model
        _castsAfterSaving = State(initialValue: model.wifiEditorCastsAfterSaving)
    }

    var body: some View {
        let section = model.presentation.wifiSection(
            form, saved: model.carWiFiSummary, savedPassword: savedPassword, saveFailed: saveFailed,
            receiver: model.wifiEditorName, thenCasts: castsAfterSaving,
            forBrowser: model.wifiEditorIsBrowser)
        NavigationStack {
            Form {
                Section {
                    FormRow(label: section.nameLabel) {
                        TextField(
                            section.nameLabel, text: $form.networkName, prompt: Text(section.namePlaceholder)
                        )
                        .multilineTextAlignment(fieldAlignment)
                        .credentialInput()
                        .focused($focus, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                    }
                    FormRow(label: section.passwordLabel) {
                        HStack(spacing: 8) {
                            Group {
                                if revealsPassword {
                                    TextField(
                                        section.passwordLabel, text: $form.password,
                                        prompt: Text(section.passwordPlaceholder))
                                } else {
                                    SecureField(
                                        section.passwordLabel, text: $form.password,
                                        prompt: Text(section.passwordPlaceholder))
                                }
                            }
                            .multilineTextAlignment(fieldAlignment)
                            .credentialInput()
                            .focused($focus, equals: .password)
                            .submitLabel(.done)
                            .onSubmit { save(section) }
                            Button {
                                // 换成另一种输入框时焦点会丢：正在填密码的话换完再放回去，键盘不收
                                let wasTyping = focus == .password
                                revealsPassword.toggle()
                                if wasTyping { Task { @MainActor in focus = .password } }
                            } label: {
                                Image(systemName: revealsPassword ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(
                                revealsPassword ? model.copy.wifiHidePassword : model.copy.wifiShowPassword)
                        }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let problem = section.problem { Text(problem).foregroundStyle(.red) }
                        Text(section.footer)
                    }
                }
                if let clearTitle = section.clearTitle {
                    Section {
                        Button(clearTitle, role: .destructive) { confirmsClear = true }
                            .disabled(busy)
                            .confirmationDialog(
                                clearTitle, isPresented: $confirmsClear, titleVisibility: .hidden
                            ) {
                                Button(clearTitle, role: .destructive) {
                                    run { await model.clearCarWiFi() }
                                }
                                Button(model.copy.cancel, role: .cancel) {}
                            } message: {
                                Text(section.clearMessage)
                            }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(section.title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.copy.cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(section.saveTitle) { save(section) }
                        .disabled(section.save == nil || busy)
                }
            }
        }
        .task {
            await model.reloadCarWiFi()
            // 存着的密码放进密码栏：遮着，点眼睛能看、能改
            let password = await model.savedCarWiFiPassword()
            savedPassword = model.carWiFiSummary == nil ? nil : password
            form = WiFiForm(model.carWiFiSummary, password: password)
        }
        .onChange(of: form) { _ in saveFailed = false }
    }

    private var fieldAlignment: TextAlignment { typeSize.isAccessibilitySize ? .leading : .trailing }

    /// 密码栏按「完成」也走这里：能存就存，存不了只收起键盘（页脚已经说了哪里不对）。
    private func save(_ section: WiFiSection) {
        guard let save = section.save, !busy else {
            focus = nil
            return
        }
        run { await model.saveCarWiFi(save) }
    }

    private func run(_ action: @escaping () async -> Bool) {
        busy = true
        Task {
            let succeeded = await action()
            busy = false
            if succeeded { dismiss() } else { saveFailed = true }
        }
    }
}

/// 「添加车机」的表单：手填一台没用过的车机的热点名称和密码，点「开始投屏」收起、由控制器带着去连。两栏的样子
/// 照上面那张表单（密码遮着，点眼睛能看）；这里什么都不存。打开时带着上回点了「开始投屏」时填的那一组
/// （`CastViewModel.addCarDraft`，只在这一次运行里记着）。
@MainActor
struct AddCarSheet: View {
    @ObservedObject var model: CastViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var form: WiFiForm
    /// 正在填的密码显示出来；每次打开表单都是藏着的。
    @State private var revealsPassword = false
    @FocusState private var focus: Field?
    @Environment(\.dynamicTypeSize) private var typeSize

    private enum Field { case name, password }

    init(model: CastViewModel) {
        self.model = model
        _form = State(initialValue: model.addCarDraft)
    }

    var body: some View {
        let section = model.presentation.addCarSection(form)
        NavigationStack {
            Form {
                Section {
                    FormRow(label: section.nameLabel) {
                        TextField(
                            section.nameLabel, text: $form.networkName, prompt: Text(section.namePlaceholder)
                        )
                        .multilineTextAlignment(fieldAlignment)
                        .credentialInput()
                        .focused($focus, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                    }
                    FormRow(label: section.passwordLabel) {
                        HStack(spacing: 8) {
                            Group {
                                if revealsPassword {
                                    TextField(
                                        section.passwordLabel, text: $form.password,
                                        prompt: Text(section.passwordPlaceholder))
                                } else {
                                    SecureField(
                                        section.passwordLabel, text: $form.password,
                                        prompt: Text(section.passwordPlaceholder))
                                }
                            }
                            .multilineTextAlignment(fieldAlignment)
                            .credentialInput()
                            .focused($focus, equals: .password)
                            .submitLabel(.done)
                            .onSubmit { submit(section) }
                            Button {
                                // 换成另一种输入框时焦点会丢：正在填密码的话换完再放回去，键盘不收
                                let wasTyping = focus == .password
                                revealsPassword.toggle()
                                if wasTyping { Task { @MainActor in focus = .password } }
                            } label: {
                                Image(systemName: revealsPassword ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(
                                revealsPassword ? model.copy.wifiHidePassword : model.copy.wifiShowPassword)
                        }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let problem = section.problem { Text(problem).foregroundStyle(.red) }
                        Text(section.footer)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(section.title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.copy.cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(section.submitTitle) { submit(section) }
                        .disabled(section.submit == nil)
                }
            }
        }
    }

    private var fieldAlignment: TextAlignment { typeSize.isAccessibilitySize ? .leading : .trailing }

    /// 密码栏按「完成」也走这里：两样填齐了就开始，没填齐只收起键盘。
    private func submit(_ section: AddCarSection) {
        guard let filled = section.submit else {
            focus = nil
            return
        }
        model.addCar(filled)
        dismiss()
    }
}

/// 表单的一行：标题在左、输入框在右；最大的几档辅助字号下上下摆，同一行里输入框只剩几个字宽。
private struct FormRow<Field: View>: View {
    let label: String
    @ViewBuilder let field: () -> Field
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // 输入框自己带着同一个名字，旁白不再单念一遍标题
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                Text(label).accessibilityHidden(true)
                field()
            }
        } else {
            LabeledContent {
                field()
            } label: {
                Text(label).accessibilityHidden(true)
            }
        }
    }
}
#endif
