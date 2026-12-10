import Foundation

/// 「高级」里的一行真实记录：这一遍投屏里记下的一条，原样，不是摘要。
///
/// 拆成三段是给界面排版用的：钟点和相对秒数可以做成次要颜色，原文用等宽字体。三段接起来就是
/// `CastHistoryDetail.rawText` 里的那一行前面加上钟点。
public struct CastLogLine: Sendable, Equatable, Identifiable {
    /// 这一遍里的第几条（从 0 数）。
    public let id: Int
    /// 记下它的钟点，精确到毫秒：`09:00:00.123`（手机当地时间，和系统日志、截图上的时间对得上）。
    public let time: String
    /// 距这一遍投屏开始多少秒：`+1.9`；记在开始之前的是负的。
    public let offset: String
    /// 原文：`主题 字段=值 …`；不是「记一笔」的那几种写成 `[种类] 要紧的几项`。
    public let text: String

    public init(id: Int, time: String, offset: String, text: String) {
        self.id = id
        self.time = time
        self.offset = offset
        self.text = text
    }
}

extension CastHistoryParser {
    /// 这一遍投屏的全部记录，一行一条，先后就是记下的先后。和 `rawText` 是同一批、同一种写法。
    static func logLines(_ cast: HistoryCast, timeZone: TimeZone) -> [CastLogLine] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return cast.records.enumerated().map { index, record in
            // 先四舍五入到毫秒再拆：直接取纳秒那一段的话，10.01 秒会因为浮点误差写成 .009。
            let milliseconds = Int((record.time.timeIntervalSince1970 * 1000).rounded())
            let (seconds, fraction) = milliseconds.quotientAndRemainder(dividingBy: 1000)
            let whole = Date(timeIntervalSince1970: TimeInterval(fraction < 0 ? seconds - 1 : seconds))
            let clock = calendar.dateComponents([.hour, .minute, .second], from: whole)
            let time = String(
                format: "%02d:%02d:%02d.%03d", clock.hour ?? 0, clock.minute ?? 0, clock.second ?? 0,
                fraction < 0 ? fraction + 1000 : fraction)
            return CastLogLine(
                id: index, time: time, offset: offsetText(record, in: cast), text: lineText(record))
        }
    }

    /// 距这一遍开始多少秒：`+12.3`。
    static func offsetText(_ record: DiagnosticsRecord, in cast: HistoryCast) -> String {
        String(format: "%+.1f", record.time.timeIntervalSince(cast.started))
    }

    /// 一条记录的原文：`主题 字段=值 …`；不是「记一笔」的写种类和要紧的几项。
    static func lineText(_ record: DiagnosticsRecord) -> String {
        if let note = record.note {
            return ([note.topic] + note.fields.map { "\($0.name)=\($0.value)" }).joined(separator: " ")
        }
        var parts = ["[\(record.kind.rawValue)]"]
        if let session = record.session {
            parts += ["sink=\(session.peer.sink)", "source=\(session.source)"]
        }
        if let phase = record.phase {
            parts += ["phase=\(phase.name)", "reconnects=\(phase.reconnects)"]
            if let presence = phase.presence { parts.append("presence=\(presence)") }
            if let activity = phase.activity { parts.append("activity=\(activity)") }
        }
        if let ending = record.ending {
            parts.append("cause=\(ending.cause)")
            if let failure = ending.failure {
                parts += ["stage=\(failure.stage)", "reason=\(failure.reason)"]
            }
        }
        return parts.joined(separator: " ")
    }
}
