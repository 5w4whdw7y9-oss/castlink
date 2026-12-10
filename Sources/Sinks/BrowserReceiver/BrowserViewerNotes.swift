import CastLinkPorts
import Foundation

/// 一条会话里观众的总账，收场时记一笔（`browser.receiver.summary`）。
struct ViewerTally {
    /// 一共来过几个观众。
    private(set) var arrivals = 0
    /// 最多同时几个。
    private(set) var peak = 0
    /// 被我们断开的有几个（收不动的）。
    var kicked = 0
    /// 发下去的画面帧数（只有参数集的不算）。每个观众各自排上了多少，见它走时的那一笔。
    var pictures = 0
    /// 页面自报记了几笔。
    var reportsNoted = 0

    mutating func arrived(nowOnline: Int) {
        arrivals += 1
        peak = max(peak, nowOnline)
    }
}

/// 页面自报的播放情况里要记的那几项，取成固定的词和夹过范围的数。
///
/// 页面是对端：它报什么、报多大的数都由它说了算。原样记的话，一个不怀好意的页面可以往诊断里塞任意文字、
/// 天文数字。所以词只认得几个固定的（别的写 `other`），数夹到说得通的范围里；它报来的出错文字、状态栏
/// 那行字、它给自己起的编号一概不取。
struct ViewerReportState: Equatable {
    /// 走哪条解码路径：`webcodecs` / `mse`；没报是 `none`，别的词是 `other`。
    var decoder: String
    var secure: Bool
    var visible: Bool
    /// 在解哪种编码：`h264` / `h265`；还没出画面是 `none`，认不出是 `other`。
    var codec: String
    var width: Int
    var height: Int
    var received: Int
    var shown: Int
    /// 按帧到的间隔算屏上最多画得下几帧（见 `BrowserWire.ViewerReport.framesFit`）；老页面不报是 nil。
    /// 不会比收到的多。
    var fit: Int?
    /// 声音：`running` / `suspended`（等用户点一下）/ `none`；别的词是 `other`。
    var audio: String
    var errors: Int

    init(_ report: BrowserWire.ViewerReport) {
        decoder = Self.word(report.decoder, among: ["webcodecs", "mse"])
        secure = report.secureContext
        visible = report.visible
        codec = Self.codecFamily(report.codec)
        width = Self.clamp(report.width, upTo: 16_384)
        height = Self.clamp(report.height, upTo: 16_384)
        received = Self.clamp(report.framesReceived, upTo: 1_000_000_000)
        shown = Self.clamp(report.framesShown, upTo: 1_000_000_000)
        if let reported = report.framesFit { fit = Self.clamp(reported, upTo: received) }
        audio = Self.word(report.audio, among: ["running", "suspended", "none"])
        errors = Self.clamp(report.errorCount, upTo: 1_000_000)
    }

    /// 变了才值得再记一笔的那几项。帧数、出错次数接着涨不算变；从无到有算——「收到第一帧」「放出第一帧」
    /// 「出了第一个错」正是要看的那几下。
    struct Signature: Equatable {
        var decoder: String
        var secure: Bool
        var visible: Bool
        var codec: String
        var audio: String
        var receiving: Bool
        var showing: Bool
        var failing: Bool
    }

    var signature: Signature {
        Signature(
            decoder: decoder, secure: secure, visible: visible, codec: codec, audio: audio,
            receiving: received > 0, showing: shown > 0, failing: errors > 0)
    }

    /// - Parameter viewer: 这个观众在这条会话里的序号（第几个来的）。
    func note(viewer: Int) -> DiagnosticNote {
        var note = DiagnosticNote(
            "browser.viewer.report",
            [
                "viewer": "\(viewer)", "decoder": decoder, "secure": secure ? "1" : "0",
                "visible": visible ? "1" : "0", "codec": codec, "size": "\(width)x\(height)",
                "received": "\(received)", "shown": "\(shown)", "audio": audio, "errors": "\(errors)",
            ])
        if let fit { note.fields.append(.init("fit", "\(fit)")) }
        return note
    }

    private static func word(_ raw: String, among known: Set<String>) -> String {
        if raw.isEmpty { return "none" }
        return known.contains(raw) ? raw : "other"
    }

    /// 页面报的是 `avc1.64002A`、`hvc1.1.6.L93.B0` 这样的串；只取是哪一种编码。
    private static func codecFamily(_ raw: String) -> String {
        if raw.isEmpty { return "none" }
        if raw.hasPrefix("avc1") || raw.hasPrefix("avc3") { return "h264" }
        if raw.hasPrefix("hvc1") || raw.hasPrefix("hev1") { return "h265" }
        return "other"
    }

    private static func clamp(_ value: Int, upTo limit: Int) -> Int {
        min(max(value, 0), limit)
    }
}

/// 一个观众的自报记到哪儿了：和上一笔比要紧的几项没变就不记，一共最多记 `limit` 笔。
struct ViewerReportTrace {
    /// 一个观众最多记这么多笔。正常的一位：连上、收到第一帧、放出第一帧，再加几次切前后台，用不到一半。
    static let limit = 12

    private var last: ViewerReportState.Signature?
    private(set) var noted = 0
    /// 它最近一份自报里收到、放出的帧数（记没记那一份都留着）：它走的时候带进那一笔，「最后到底放出来
    /// 没有」就不靠那有限的几笔了。一份都没报过是 nil。连同那一份里走的哪条解码路径、按到达间隔最多画得下几帧
    /// （老页面不报是 nil）：走的那一笔里有了这两样，「放出来的比收到的少」才分得出是画不下还是没画。
    private(set) var latest: Latest?

    struct Latest: Equatable {
        var received: Int
        var shown: Int
        var fit: Int?
        var decoder: String
    }

    /// 这一份要不要记。要记的话算进已记的笔数里。
    mutating func shouldNote(_ state: ViewerReportState) -> Bool {
        latest = Latest(received: state.received, shown: state.shown, fit: state.fit, decoder: state.decoder)
        let signature = state.signature
        guard signature != last, noted < Self.limit else { return false }
        last = signature
        noted += 1
        return true
    }
}
