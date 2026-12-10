#if canImport(SwiftUI)
import CoreTransferable
import CastLinkPresentation
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// 导出诊断记录：用户点了分享才把各存储里的记录合成一个文件（写进临时目录下自己的子目录交给系统分享；
/// 留到什么时候见 `DiagnosticsExports`）。
/// 两种：全部记录（设置 › 诊断信息）；只带一遍投屏的（那一遍的记录页）。文件格式一样。
public struct DiagnosticsFile: Transferable, Sendable {
    /// 只导出一遍时认是哪一遍用的：它开始的时刻，和把记录切成一遍一遍的展示层。
    struct OneCast: Sendable {
        let started: Date
        let presentation: CastPresentation
    }

    let stores: [any DiagnosticsStore]
    let info: DiagnosticsInfo
    /// nil 是导出全部。
    var cast: OneCast?

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { file in
            let now = Date()
            let (bundle, name) = file.bundle(at: now)
            // 写进临时目录下自己的那个子目录；以前导出的先删掉，只留写下不到一分钟的（见 `DiagnosticsExports`）。
            let url = try DiagnosticsExports.location(
                for: name, in: FileManager.default.temporaryDirectory, now: now)
            try bundle.encoded().write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }

    /// 这一刻导出来的内容和文件名。只导出一遍、而那一遍的记录已经不在了的（文件写满挪掉了）：导出全部，
    /// 不给人一个空文件。
    func bundle(at now: Date) -> (DiagnosticsBundle, String) {
        if let cast {
            let kept = cast.presentation.castExport(stores.flatMap { $0.records() }, startedAt: cast.started)
            if !kept.isEmpty {
                return (
                    DiagnosticsBundle(exportedAt: now, info: info, records: kept),
                    DiagnosticsBundle.fileName(at: now, castStartedAt: cast.started)
                )
            }
        }
        return (
            DiagnosticsBundle(exportedAt: now, info: info, stores: stores),
            DiagnosticsBundle.fileName(at: now)
        )
    }
}

extension CastViewModel {
    /// 要导出的诊断记录；没有诊断记录（预览）时为 nil，界面就不画导出的按钮。
    public var diagnosticsFile: DiagnosticsFile? {
        diagnostics.map { DiagnosticsFile(stores: $0.stores, info: $0.info) }
    }

    /// 只带 `started` 那一刻开始的那一遍投屏的导出文件。
    public func diagnosticsFile(forCastStartedAt started: Date) -> DiagnosticsFile? {
        diagnostics.map {
            DiagnosticsFile(
                stores: $0.stores, info: $0.info, cast: .init(started: started, presentation: presentation))
        }
    }

    /// 这一刻能不能清空诊断记录：有诊断记录，而且没在投屏（投着清的话这一遍开头的记录没了，剩半截读不了）。
    public var canClearDiagnostics: Bool { diagnostics != nil && snapshot.session == nil }

    /// 用户确认了「清空诊断信息」：各存储删空、导出过的文件删掉，随即补一条启动记录和一笔 `diagnostics.cleared`，再把此刻的快照记
    /// 一遍（车机清单、本机地址、设置、内容源）。设置、Wi‑Fi、证书、车机清单都不在这些存储里，不受影响。
    public func clearDiagnostics() {
        guard let diagnostics, canClearDiagnostics else { return }
        for store in diagnostics.stores { store.removeAll() }
        // 导出过的那几份也删掉：用户点「清空」时以为手机上的诊断都没了。
        DiagnosticsExports.removeAll(in: FileManager.default.temporaryDirectory)
        diagnostics.recorder.cleared(diagnostics.info)
        diagnostics.recorder.record(snapshot)
    }
}

/// 「导出全部诊断信息」「导出本次记录」：系统分享。
struct ExportDiagnosticsLink: View {
    let file: DiagnosticsFile
    let title: String
    let copy: CastCopy

    var body: some View {
        ShareLink(item: file, preview: SharePreview(copy.diagnosticsFileTitle)) {
            Label(title, systemImage: "square.and.arrow.up")
        }
    }
}
#endif
