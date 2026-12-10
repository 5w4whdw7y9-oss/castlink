#if canImport(SwiftUI)
import CastLinkPresentation
import SwiftUI

/// 某一台接收端的「屏幕 DPI」：自动（带出算出来的数）、常用值、其他（直接填整数）。
/// 选了、用了就回到上一页；填的数用不了时「使用」按不了，下面说能填的范围。
@MainActor
struct ScreenDPIView: View {
    let setting: ScreenDPISetting
    let presentation: CastPresentation
    let select: (Int?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var entry = ""

    var body: some View {
        let copy = presentation.copy
        let checked = presentation.screenDPIEntry(entry, in: setting)
        List {
            Section {
                ForEach(setting.choices) { choice in
                    Button {
                        select(choice.dotsPerInch)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Text(choice.title).foregroundStyle(.primary)
                            Spacer(minLength: 0)
                            if let detail = choice.detail {
                                Text(detail).foregroundStyle(.secondary).monospacedDigit()
                            }
                            if choice.isSelected {
                                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(choice.isSelected ? .isSelected : [])
                }
            } footer: {
                Text(setting.footer)
            }
            Section {
                LabeledContent(copy.dpiOther) {
                    TextField(copy.dpiPlaceholder, text: $entry)
                        .multilineTextAlignment(.trailing)
                        .numberInput()
                        .monospacedDigit()
                }
                Button(copy.dpiUse) {
                    guard let value = checked.dotsPerInch else { return }
                    select(value)
                    dismiss()
                }
                .disabled(checked.dotsPerInch == nil)
                .frame(maxWidth: .infinity)
            } footer: {
                if let problem = checked.problem {
                    Text(problem).foregroundStyle(.red)
                }
            }
        }
        .insetGroupedList()
        .navigationTitle(copy.screenDPI)
        .inlineNavigationTitle()
    }
}
#endif
