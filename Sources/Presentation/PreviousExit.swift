import Foundation

/// 上一次运行有没有在投屏进行中没了下文。
///
/// App 闪退、被系统收掉、被用户划掉，诊断记录都是戛然而止：有 `cast.start`，没有同一次投屏的 `cast.end`。
/// 下一次启动时认出来，在这一次的开头记一笔 `app.previous_exit`，导出的诊断自己就说得清「上一次投着的时候
/// App 没了，最后记到哪一步」。不分原因——字样里不写「崩溃」。
///
/// 分得出来的只有一样：进程结束前系统有没有通知过「要结束了」（`app.terminating`，见 `noteTerminating`）。
/// 用户从多任务里划掉、系统正常地收掉一个还在跑的 App 时有这一声；闪退、界面卡死被杀、因内存被杀都没有。
/// 为的是：投着屏进程没了、系统里又没有崩溃报告时，记录自己分得出它是不是被正常地结束的。
///
/// 只记结构化的几项：投屏的编号、最后一条记录的主题和时刻、投了多久、那时在前台还是后台、系统通知过没有。
/// 上一次记录里别的字段值一概不带过来。
public struct UnfinishedCast: Equatable, Sendable {
    /// 没有收尾的那一次投屏的编号（`cast.start` / `cast.end` 里的 `n`）。
    public let number: Int
    /// 上一次运行最后一条记录的主题；不是「记一笔」的写记录的种类（`phase`、`receivers`……）。
    public let lastTopic: String
    /// 那条记录的时刻。
    public let lastAt: Date
    /// 从这次投屏的 `cast.start` 到最后一条记录过了多少毫秒。
    public let castMilliseconds: Int
    /// 最后一条记录时 App 在前台还是后台：`foreground`、`background`；没记过就是 `unknown`。
    /// 在后台没了的多半是被系统收掉，在前台没了的多半是闪退或者被划掉。
    public let state: String
    /// 那一次运行里记没记过 `app.terminating`：进程结束前系统通知过「要结束了」。那一次要是还不记这一笔的
    /// 旧版，这里也是 `false`。
    public let wasToldToTerminate: Bool

    public static let topic = "app.previous_exit"
    /// 系统通知「要结束这个进程了」的那一下记的一笔（`noteTerminating`）。没有字段。
    public static let terminatingTopic = "app.terminating"

    /// 系统通知「要结束这个进程了」的那一下叫（苹果那一侧听 `UIApplication.willTerminateNotification`）：记一笔
    /// `app.terminating`，**等它写到盘上再回来**——系统只给约 5 秒，之后进程就没了。只做这一件事。
    public static func noteTerminating(in store: any DiagnosticsStore, at time: Date = Date()) {
        var record = DiagnosticsRecord(time: time, process: .app, kind: .note)
        record.note = DiagnosticsRecord.Note(topic: terminatingTopic, fields: [])
        store.append(record)
        store.flush()
    }

    /// 在上一次运行的记录里找。记录按写的先后排；里面有好几次运行的话只看最后一次。
    public static func find(in records: [DiagnosticsRecord]) -> UnfinishedCast? {
        var started: [Int: Date] = [:]
        var state = "unknown"
        var told = false
        for record in records {
            switch record.kind {
            case .launched:
                started.removeAll()
                state = "unknown"
                told = false
            case .foreground:
                state = "foreground"
            case .background:
                state = "background"
            case .note:
                guard let note = record.note else { continue }
                if note.topic == terminatingTopic { told = true }
                guard let number = castNumber(of: note) else { continue }
                if note.topic == "cast.start" { started[number] = record.time }
                if note.topic == "cast.end" { started[number] = nil }
            default:
                continue
            }
        }
        guard let last = records.last, let number = started.keys.max(), let startedAt = started[number] else {
            return nil
        }
        let elapsed = max(0, last.time.timeIntervalSince(startedAt))
        return UnfinishedCast(
            number: number, lastTopic: safeName(last.note?.topic ?? last.kind.rawValue), lastAt: last.time,
            castMilliseconds: Int((elapsed * 1000).rounded()), state: state, wasToldToTerminate: told)
    }

    /// `app.previous_exit` 那一笔。
    public var note: DiagnosticsRecord.Note {
        DiagnosticsRecord.Note(
            topic: Self.topic,
            fields: [
                .init(name: "unclean", value: "1"), .init(name: "during", value: "cast"),
                .init(name: "n", value: "\(number)"), .init(name: "last", value: lastTopic),
                .init(name: "lastAt", value: DiagnosticsCoding.timeText(lastAt)),
                .init(name: "castMs", value: "\(castMilliseconds)"), .init(name: "state", value: state),
                .init(name: "willTerminate", value: wasToldToTerminate ? "1" : "0"),
            ])
    }

    private static func castNumber(of note: DiagnosticsRecord.Note) -> Int? {
        guard note.topic == "cast.start" || note.topic == "cast.end" else { return nil }
        return note.fields.first { $0.name == "n" }.flatMap { Int($0.value) }
    }

    /// 主题名是我们自己起的（字母、数字、点、下划线）。带过来之前仍然只留这几种字符、最多 64 个：
    /// 文件是上一次运行留下的，这里不指望它的内容。
    private static func safeName(_ raw: String) -> String {
        let kept = raw.unicodeScalars.filter { scalar in
            scalar.isASCII
                && (CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "_")
        }
        let name = String(String.UnicodeScalarView(kept.prefix(64)))
        return name.isEmpty ? "unknown" : name
    }
}
