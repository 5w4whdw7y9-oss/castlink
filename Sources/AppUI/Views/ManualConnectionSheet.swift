#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import SwiftUI

/// 预先填进手动连接表单的地址。现在没有地方传它，表单总是空着打开。
struct ManualDraft: Identifiable {
    let host: String
    let port: String
    let via: SinkID?
    var id: String { "\(host):\(port)" }
}

/// 手动连接：发现不可用时的退路。地址和端口都填了才能点「连接」；不合法时错误就地写在表单下方。
@MainActor
struct ManualConnectionSheet: View {
    @ObservedObject var model: CastViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var port = ""
    @State private var via: SinkID
    @State private var error: ManualReceiverError?
    @State private var submitting = false

    init(model: CastViewModel, draft: ManualDraft? = nil) {
        self.model = model
        _host = State(initialValue: draft?.host ?? "")
        _port = State(initialValue: draft?.port ?? "")
        let via = draft?.via.flatMap { model.manualProtocols.contains($0) ? $0 : nil }
        _via = State(initialValue: via ?? model.manualProtocols.first ?? SinkID(""))
    }

    var body: some View {
        let copy = model.copy
        NavigationStack {
            Form {
                Section {
                    LabeledContent(copy.host) {
                        TextField(copy.host, text: $host, prompt: Text(copy.hostPlaceholder))
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .addressInput()
                    }
                    LabeledContent(copy.port) {
                        TextField(copy.port, text: $port, prompt: Text(copy.portPlaceholder))
                            .multilineTextAlignment(.trailing)
                            .numberInput()
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let error {
                            Text(copy.manualError(error)).foregroundStyle(.red)
                        }
                        Text(copy.manualFooter)
                    }
                }
                if model.manualProtocols.count > 1 {
                    Section(copy.protocolLabel) {
                        Picker(copy.protocolLabel, selection: $via) {
                            ForEach(model.manualProtocols, id: \.self) { sink in
                                Text(copy.protocolName(sink)).tag(sink)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }
            }
            .navigationTitle(copy.manualTitle)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(copy.cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copy.connect) { submit() }
                        .disabled(!canSubmit)
                }
            }
            .onSubmit { if canSubmit { submit() } }
        }
        .presentationDetents([.medium, .large])
    }

    private var canSubmit: Bool {
        !submitting && !host.trimmingCharacters(in: .whitespaces).isEmpty
            && !port.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func submit() {
        submitting = true
        error = nil
        let (host, port, via) = (self.host, self.port, self.via)
        Task { @MainActor in
            let result = await model.castManually(host: host, port: port, via: via)
            submitting = false
            if let result { error = result } else { dismiss() }
        }
    }
}
#endif
