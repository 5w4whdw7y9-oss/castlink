#if canImport(SwiftUI)
import CastLinkPresentation
import Foundation
import SwiftUI

/// 设置 › 诊断信息 › 投屏记录：读已经落盘的记录，一次投屏一行；点进去看车载界面那一路走到了哪一步。
struct RecentCastsView: View {
    @ObservedObject var model: CastViewModel
    @State private var entries: [CastHistoryEntry]?

    var body: some View {
        let copy = model.copy
        List {
            if let entries {
                if entries.isEmpty {
                    Text(copy.noRecentCasts).foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(entries) { entry in
                            NavigationLink {
                                CastHistoryDetailView(
                                    detail: entry.detail, copy: copy,
                                    export: model.diagnosticsFile(forCastStartedAt: entry.detail.started))
                            } label: {
                                row(entry)
                            }
                        }
                    } footer: {
                        Text(copy.recentCastsFooter)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(copy.recentCasts)
        .task { await load() }
        .refreshable { await load() }
    }

    private func row(_ entry: CastHistoryEntry) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                Text(entry.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(entry.failed ? Color.red : Color.secondary)
            }
        } icon: {
            SymbolTile(
                symbol: entry.failed ? "exclamationmark.triangle.fill" : "checkmark",
                tint: entry.failed ? .red : .green)
        }
    }

    /// 读文件放到后台：记录文件可能有上百 KB。
    private func load() async {
        guard let stores = model.diagnostics?.stores else {
            entries = []
            return
        }
        let presentation = model.presentation
        let now = Date()
        entries = await Task.detached(priority: .userInitiated) {
            presentation.castHistory(stores.flatMap { $0.records() }, now: now)
        }.value
    }
}

/// 一次投屏：结果、车载界面的步骤、投屏这一层的几行、复制原始记录。
struct CastHistoryDetailView: View {
    let detail: CastHistoryDetail
    let copy: CastCopy
    /// 只带这一遍的导出文件；没有诊断记录（预览）时为 nil。
    var export: DiagnosticsFile?

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(detail.summary)
                    if let stoppedAt = detail.stoppedAt {
                        Text(stoppedAt).font(.subheadline).foregroundStyle(.red)
                    }
                }
            }
            CastHistorySections(detail: detail, copy: copy, export: export)
        }
        .navigationTitle(detail.title)
    }
}

/// 一次投屏记录里的几组：精简的连接过程（四段）、投屏这一层的几行、「查看日志」和复制原始记录。
/// 「详情」和「投屏记录」共用。十几步的细分只留在日志里。
struct CastHistorySections: View {
    let detail: CastHistoryDetail
    let copy: CastCopy
    /// 「导出本次记录」要的文件；nil 就不画那个按钮。
    var export: DiagnosticsFile?

    var body: some View {
        if !detail.stages.isEmpty {
            Section {
                ForEach(detail.stages) { stage in
                    LabeledContent {
                        // 过不去的那一段：前面一句人话，代号放后面当次要文字
                        Text(value(of: stage)).monospacedDigit()
                            .font(stage.explanation == nil ? .body : .caption)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(stage.title)
                                if let explanation = stage.explanation {
                                    Text(explanation).font(.subheadline).foregroundStyle(tint(stage.state))
                                }
                            }
                        } icon: {
                            mark(stage.state)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(stage.spoken(copy))
                }
            } header: {
                Text(copy.historyStages)
            } footer: {
                if let footer = detail.stagesFooter { Text(footer) }
            }
        }
        if !detail.rows.isEmpty {
            Section(copy.historyCasting) {
                ForEach(detail.rows) { row in
                    SpokenLabeledContent(title: row.title, value: row.value, copy: copy)
                }
            }
        }
        Section {
            if !detail.logLines.isEmpty {
                // 点进去是单独一页，不在这一页就地长出一大段
                NavigationLink(copy.viewLog) {
                    CastLogView(lines: detail.logLines, copy: copy)
                }
            }
            CopyButton(text: detail.rawText, copied: copy.copied) {
                Label(copy.copyRawRecords, systemImage: "doc.on.doc")
            }
            if let export {
                ExportDiagnosticsLink(file: export, title: copy.exportThisCast, copy: copy)
            }
        } footer: {
            Text(copy.rawRecordsFooter)
        }
    }

    private func value(of stage: CastHistoryDetail.Stage) -> String {
        switch stage.state {
        case .notReached: return copy.notReached
        case .inProgress: return copy.inProgress
        case .done, .failed: return stage.value ?? ""
        }
    }

    @ViewBuilder private func mark(_ state: CastHistoryDetail.Stage.State) -> some View {
        switch state {
        case .inProgress: ProgressView()
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .notReached: Image(systemName: "circle").foregroundStyle(.secondary)
        }
    }

    private func tint(_ state: CastHistoryDetail.Stage.State) -> Color {
        switch state {
        case .done: return .green
        case .failed: return .red
        case .inProgress, .notReached: return .secondary
        }
    }
}

/// 一次投屏的日志：这一遍的每一条记录原样，带钟点和相对秒数，能选中拷贝。
struct CastLogView: View {
    let lines: [CastLogLine]
    let copy: CastCopy

    var body: some View {
        List(lines) { line in
            VStack(alignment: .leading, spacing: 2) {
                Text("\(line.time)  \(line.offset)").font(.caption).monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(line.text).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .navigationTitle(copy.logTitle)
        .inlineNavigationTitle()
    }
}
#endif
