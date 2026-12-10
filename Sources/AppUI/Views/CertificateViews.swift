#if canImport(SwiftUI)
import CastLinkPresentation
import SwiftUI
import UniformTypeIdentifiers

/// 设置里「配件证书」那一组：只在安装包没带
/// 证书时出现。一行状态（标题下面是证书上的日期），下面是「导入 / 更换 / 移除」或者「重试」；一个个选的时候说
/// 还差哪样，没成说一句。
///
/// 界面只显示有没有和日期：不读、不显示证书里的任何内容，也不显示用户选的文件的名字。
@MainActor
struct CertificateSettingsSection: View {
    @ObservedObject var model: CastViewModel
    @State private var confirmsRemove = false

    /// 配件证书在界面上的图标（设置里这一行、首页那一组）。
    static let symbol = "checkmark.seal.fill"

    var body: some View {
        if let section = model.presentation.certificateSection(
            model.snapshot, importing: model.certificateImport, reading: model.certificateReading,
            canImport: model.certificateImporter != nil, now: Date())
        {
            content(section)
        }
    }

    private func content(_ section: CertificateSection) -> some View {
        Section {
            // 状态那一行：名字在左、值在右；证书上的日期在下面一行，占整行宽——放在名字底下、和值挤在同一行里的话，
            // 特大字号下日期的最后一个字会被挤到下一行（原型里量到的）。旁白把这一行当一项念。
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(section.title)
                        Spacer(minLength: 8)
                        Text(section.value).foregroundStyle(section.warns ? Color.orange : Color.secondary)
                    }
                    if let detail = section.detail {
                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } icon: {
                SymbolTile(symbol: Self.symbol, tint: .gray)
            }
            .accessibilityElement(children: .combine)
            CertificateImportNotes(
                reading: section.reading, progress: section.progress, problem: section.problem)
            // 读着文件的时候按钮留在原处、点不了（布局不跳）
            ForEach(section.buttons, id: \.action) { button in
                switch button.action {
                case .chooseFiles:
                    Button(button.title) { model.chooseCertificateFiles() }
                case .readAgain:
                    Button(button.title) { model.rereadCertificate() }
                case .remove:
                    removeButton(button.title, asking: section.removeMessage)
                }
            }
            .disabled(!section.canAct)
        } footer: {
            Text(section.footer)
        }
    }

    /// 「移除配件证书」：先问一句（移除后投不了，要重新导入）。
    private func removeButton(_ title: String, asking message: String) -> some View {
        Button(title, role: .destructive) { confirmsRemove = true }
            .confirmationDialog(title, isPresented: $confirmsRemove, titleVisibility: .hidden) {
                Button(title, role: .destructive) { model.removeCertificate() }
                Button(model.copy.cancel, role: .cancel) {}
            } message: {
                Text(message)
            }
    }
}

/// 读文件时的「正在读取所选文件」（转圈）、一个个选的时候「已选择…；尚缺…」，和没成的那一句（红字）。
/// 设置里那一组、首页那一组共用。
struct CertificateImportNotes: View {
    let reading: String?
    let progress: String?
    let problem: String?

    var body: some View {
        if let reading {
            HStack(spacing: 12) {
                ProgressView()
                Text(reading).font(.subheadline).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
        if let progress {
            Text(progress).font(.subheadline).foregroundStyle(.secondary)
        }
        if let problem {
            Text(problem).font(.subheadline).foregroundStyle(.red)
        }
    }
}

/// 系统的文件选择（`CastViewModel.showsCertificatePicker`）：什么文件都能选——哪个是证书链、哪个是私钥靠内容认，
/// 不靠扩展名——可以多选，也可以只选一个压缩包。文件留在原处，交回来的是带访问范围的地址，原样交给
/// `CastViewModel.certificateFilesPicked`；读它是导入那一头的事。
///
/// 在文件选择里点取消 = 不导了，先前选的那一样也丢掉。系统从 iOS 17 起才把「点了取消」告诉我们；更早的系统上
/// 这一下不知道，选了一半的留到离开那一页、App 退到后台时丢。
@MainActor
struct CertificateFilePicker: ViewModifier {
    @ObservedObject var model: CastViewModel

    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content.fileImporter(
                isPresented: $model.showsCertificatePicker, allowedContentTypes: [.data],
                allowsMultipleSelection: true
            ) { result in
                model.certificateFilesPicked(result)
            } onCancellation: {
                model.discardCertificateDraft()
            }
        } else {
            content.fileImporter(
                isPresented: $model.showsCertificatePicker, allowedContentTypes: [.data],
                allowsMultipleSelection: true
            ) { result in
                model.certificateFilesPicked(result)
            }
        }
    }
}
#endif
