import BinaryPlist
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation

/// 一条控制连接的流水账，记进现场诊断：手机发来什么请求、我们怎么答的、要了哪几路流、最后怎么收的场。
///
/// 头一次接真手机，最要紧的是「它走到哪一步、我们在那一步怎么答的」——比如配件认证和配对谁先来、
/// 哪个请求我们答了 501、验证在第几步被拒。这里只记步骤、编号、长度、状态：
/// - 请求的正文（配对、验证、配件认证里的公钥 / 签名 / 证书，SETUP 里的密钥）一个字节也不记。正文里取出来用的
///   只有数（流的类型、格式位、口），和认得的那几个词（不认得的记成 `other`）。
/// - 方法和路径是对面发来的字：只留可见字符、截短；带主机的整段地址只留协议名。
/// - 出错只记是哪一类、和协议内核自己写死的那几句话。错误的描述不记——里面可能带着对面发来的内容
///   （协议内核回调给的 `TraceEvent.error` 就是这样一段描述，这里不用它）。
///
/// 每条请求还记我们这头处理它用了多少毫秒（`ms`）：配对里有几步是大数运算，手机上要算多久没量过——
/// 真机要是停在配对上，看这个数分得清是我们算得慢，还是手机不认。
///
/// 量有上限：每条连接头 `detailed` 条请求逐条记；之后只记没正常答的，最多再 `extra` 条；其余只在收尾时
/// 给总数。稳定之后手机每两秒问一次 `/feedback`，那不是该一笔一笔记的东西。SETUP 最多记 `setups` 次。
///
/// 只在处理这条连接的那一个任务里用（协议内核的回调是同步的，就在那个任务里）。
final class ControlJournal: @unchecked Sendable {
    static let detailed = 48
    static let extra = 48
    static let setups = 32
    /// `/feedback` 逐条记的只有头几条。出了画面之后手机每两秒发一条（参考项目公开问题里 5 份真手机的日志），
    /// 都是正常的 200：逐条记的话一分多钟就把上面那 48 条的名额占满，
    /// 之后手机拆流、再要流、发命令都记不下来。多出来的只数数，收场那一笔里的 `feedback=` 是一共来过几条。
    static let feedbackDetailed = 2

    /// 认得的声音用途名。
    static let audioTypes: Set<String> = [
        "default", "media", "telephony", "speechRecognition", "alert", "compatibility",
    ]
    /// 认得的对表方式名。
    static let timingProtocols: Set<String> = ["NTP", "PTP", "None"]
    /// 一路流的参数里是数、可以原样记的那几项。
    static let streamNumbers = ["audioFormat", "sr", "spf", "ct", "latencyMs", "audioLatencyMs"]
    /// 协议层拒绝一条请求、或者读不下去时说的话里，写死的、不含对面发来内容的那几句：可以原样进诊断。
    /// 前七句是控制内核的，后三句是报文解析的。那边改了说法的话这里认不出来，只是退回去记类别——
    /// 不会因此多记什么（`ControlJournalTests` 里有一条对着那两个源文件核这几句还在不在）。
    static let fixedSayings: Set<String> = [
        "加密通道内收到 pair-setup", "加密通道内收到 pair-verify",
        "验证前收到 SETUP", "配件认证(/auth-setup)前收到 SETUP", "验证前收到 RECORD", "验证前收到 command",
        "控制缓冲",
        "RTSP 头部", "RTSP 正文", "RTSP 头部里有单独的回车或换行",
    ]

    private let notes: (any DiagnosticNotes)?
    private let connection: Int
    /// 量处理时间用的；不给就不记 `ms`。
    private let clock: (any TimeSource)?
    /// 计时的起点：最近一次 `began()`，或者上一条请求处理完的那一刻。
    private var mark: Instant?
    private var requests = 0
    private var notImplemented = 0
    /// 逐条记过多少条（不算头 48 条之外补记的那些）。
    private var detailedNoted = 0
    private var extraNoted = 0
    /// 正常答了的 `/feedback` 一共来过几条。
    private var feedbacks = 0
    private var setupsNoted = 0
    private var notedAlertAudio = false
    /// 最后一条没应答就让会话作废的请求（方法 + 路径）。
    private var refusedAt: String?

    /// - Parameters:
    ///   - connection: 这是第几条到达的连接（接听台给的到达序号）。
    ///   - clock: 量每条请求处理了多久用的时间源；不给就不记。
    init(notes: (any DiagnosticNotes)?, connection: Int, clock: (any TimeSource)? = nil) {
        self.notes = notes
        self.connection = connection
        self.clock = clock
    }

    /// 这条连接上来过多少条请求。
    var requestCount: Int { requests }

    func accepted() {
        notes?.note("carplay.receiver.control", ["event": "accepted", "conn": "\(connection)"])
    }

    /// 刚收到的一段字节这就交给协议内核：下一条请求处理了多久，从这一刻起算。
    ///
    /// 请求要收齐了才处理，所以量出来的是我们这头的时间（解密、算、拼应答），不含等手机、等网络的时间：
    /// 一条请求分几段到的，前几段各自起算、没有下文，算数的是收齐的那一段。
    func began() {
        mark = clock?.now()
    }

    /// 协议内核处理完一条请求。
    func served(_ event: CarPlayReceiverControl.TraceEvent) {
        requests += 1
        // 同一段字节里跟着的下一条，从这一条处理完起算。
        var took: Int64?
        if let clock, let mark {
            let now = clock.now()
            took = max(0, (now.nanos - mark.nanos) / 1_000_000)
            self.mark = now
        }
        let method = Self.printable(event.method, limit: 16)
        let path = Self.tracePath(event.path)
        if event.status == 501 { notImplemented += 1 }
        if event.status == nil { refusedAt = "\(method) \(path)" }
        // 配对、验证走到哪一步：只在这两条路径上记，记的是处理完这条请求之后等着的下一步。
        var stage: String?
        if path == "/pair-setup" { stage = "\(event.pairSetupStage)" }
        if path == "/pair-verify" { stage = "\(event.pairVerifyStage)" }
        let ordinary = event.status == 200 && stage != "failed"
        if ordinary, path == "/feedback" {
            feedbacks += 1
            guard feedbacks <= Self.feedbackDetailed else { return }
        }
        if detailedNoted >= Self.detailed {
            guard !ordinary, extraNoted < Self.extra else { return }
            extraNoted += 1
        } else {
            detailedNoted += 1
        }
        var fields: [DiagnosticNote.Field] = [
            .init("conn", "\(connection)"), .init("n", "\(requests)"), .init("method", method),
            .init("path", path), .init("status", event.status.map { "\($0)" } ?? "refused"),
            .init("in", "\(event.requestBytes)"), .init("out", "\(event.responseBytes)"),
            .init("enc", event.encrypted ? "1" : "0"),
        ]
        if let stage { fields.append(.init("next", stage)) }
        if let took { fields.append(.init("ms", "\(took)")) }
        notes?.record(DiagnosticNote(topic: "carplay.receiver.request", fields: fields))
    }

    /// 一次 SETUP：手机要了什么、我们答了什么。
    func setup(asked: BinaryPlist.Value, answered: BinaryPlist.Value, call: Int?) {
        guard let notes, setupsNoted < Self.setups else { return }
        setupsNoted += 1
        var fields: [DiagnosticNote.Field] = [
            .init("conn", "\(connection)"), .init("call", call.map { "\($0)" } ?? "-"),
        ]
        if case .dict(let request) = asked {
            fields.append(contentsOf: Self.describe(request: request))
        } else {
            fields.append(.init("asks", "notADictionary"))
        }
        if case .dict(let reply) = answered { fields.append(contentsOf: Self.describe(reply: reply)) }
        notes.record(DiagnosticNote(topic: "carplay.receiver.setup", fields: fields))
    }

    /// 首次见到提醒类声音（`audioType == "alert"`）时记一笔，供真机确认其归到提示音轨。
    func noteAlertAudioIfFirst(streamType: Int, lane: AudioFrame.Lane) {
        guard !notedAlertAudio else { return }
        notedAlertAudio = true
        notes?.note(
            "carplay.receiver.audio_alert",
            ["stream": "\(streamType)", "lane": "\(lane)"])
    }

    /// 这条连接收场。
    ///
    /// - Parameters:
    ///   - call: 它成了第几通电话；没验证通过是 nil。
    ///   - why: 怎么收的场（`disconnected` / `superseded` / `sendFailed` / `Self.refusal(_:)` 给的那一句）。
    func ended(call: Int?, why: String) {
        notes?.note(
            "carplay.receiver.control",
            [
                "event": "ended", "conn": "\(connection)", "call": call.map { "\($0)" } ?? "-",
                "requests": "\(requests)", "feedback": "\(feedbacks)",
                "notImplemented": "\(notImplemented)", "why": why,
            ])
    }

    /// 协议内核抛了错、这条连接要挂断：给诊断的一句原因。
    ///
    /// 落在某条请求上的（内核回调里报过「没应答」）：`refused <方法> <路径>: <原因>`；
    /// 不在哪条请求上的（解密不了、读不出一条完整的请求、攒得太多）：`unreadable: <原因>`。
    func refusal(_ error: any Error) -> String {
        if let refusedAt { return "refused \(refusedAt): \(Self.reason(for: error))" }
        return "unreadable: \(Self.reason(for: error))"
    }

    // MARK: - 进诊断之前

    /// 对面发来的一小段字（方法、路径）：只留可见的 ASCII，别的换成 `?`，超长截断。
    static func printable(_ text: String, limit: Int) -> String {
        String(
            text.unicodeScalars.prefix(limit).map { scalar -> Character in
                (0x21...0x7E).contains(scalar.value) ? Character(scalar) : "?"
            })
    }

    /// 给诊断用的路径：`/info` 这种留路径本身（查询串去掉，最多 48 个字符）；带主机的整段地址
    /// （`rtsp://主机/会话号`）只留协议名加冒号；`*` 原样；别的记成 `?`。
    static func tracePath(_ uri: String) -> String {
        let path = uri.components(separatedBy: "?")[0]
        if path.hasPrefix("/") || path == "*" { return printable(path, limit: 48) }
        if let colon = path.firstIndex(of: ":") { return printable(String(path[..<colon]), limit: 15) + ":" }
        return "?"
    }

    /// 错误的类别：本仓库协议层的错误给是哪一种（不带它后面那句话）；别的错误给「错误域#错误码」
    /// （Swift 自己的错误类型，域是类型名、码是第几种）。
    static func kind(of error: any Error) -> String {
        guard let known = error as? ProtocolError else {
            let bridged = error as NSError
            return "\(printable(bridged.domain, limit: 60))#\(bridged.code)"
        }
        switch known {
        case .malformed: return "malformed"
        case .limitExceeded: return "limitExceeded"
        case .negotiationFailed: return "negotiationFailed"
        case .authenticationFailed: return "authenticationFailed"
        case .closed: return "closed"
        case .timedOut: return "timedOut"
        }
    }

    /// 给诊断的原因：类别；错误带的话是协议层写死的那几句之一（`fixedSayings`）的话，把那一句也带上。
    static func reason(for error: any Error) -> String {
        let kind = kind(of: error)
        guard let known = error as? ProtocolError else { return kind }
        switch known {
        case .malformed(let said), .limitExceeded(let said), .negotiationFailed(let said),
            .authenticationFailed(let said), .timedOut(let said):
            return fixedSayings.contains(said) ? "\(kind)（\(said)）" : kind
        case .closed: return kind
        }
    }

    // MARK: - SETUP 里能记的

    private static func describe(request: [String: BinaryPlist.Value]) -> [DiagnosticNote.Field] {
        var fields: [DiagnosticNote.Field] = [.init("keys", "\(request.count)")]
        guard case .array(let streams)? = request["streams"] else {
            // 不带流的那一段：要事件口，报它自己的对表口。
            fields.append(.init("asks", "ports"))
            if case .integer(let port)? = request["timingPort"] {
                fields.append(.init("peerTimingPort", "\(port)"))
            }
            if case .string(let name)? = request["timingProtocol"] {
                fields.append(.init("timingProtocol", timingProtocols.contains(name) ? name : "other"))
            }
            return fields
        }
        var types: [String] = []
        var details: [DiagnosticNote.Field] = []
        for stream in streams.prefix(8) {
            guard case .dict(let item) = stream, case .integer(let type)? = item["type"] else {
                types.append("?")
                continue
            }
            types.append("\(type)")
            var parts = ["keys=\(item.count)"]
            if case .string(let name)? = item["audioType"] {
                parts.append("audioType=\(audioTypes.contains(name) ? name : "other")")
            }
            for name in streamNumbers {
                if case .integer(let number)? = item[name] { parts.append("\(name)=\(number)") }
            }
            // 流号本身不记；只记它是怎么写上线的——最高位是 1 的那一半有两种写法，真手机用哪一种要靠这一项看。
            switch item["streamConnectionID"] {
            case .unsigned?: parts.append("id=wide")
            case .integer(let number)?: parts.append(number < 0 ? "id=negative" : "id=plain")
            case nil: break
            default: parts.append("id=other")
            }
            // 流 100（通话 / Siri）另记请求里有没有带 input 与大于 0 的 dataPort（只记有无，不记端口号）。
            if type == 100 {
                let hasInput: Bool
                switch item["input"] {
                case .bool(let flag)?: hasInput = flag
                case .integer(let number)?: hasInput = number != 0
                case .unsigned(let number)?: hasInput = number != 0
                default: hasInput = false
                }
                let hasDataPort: Bool
                switch item["dataPort"] {
                case .integer(let port)?: hasDataPort = port > 0
                case .unsigned(let port)?: hasDataPort = port > 0
                default: hasDataPort = false
                }
                parts.append("input=\(hasInput ? 1 : 0)")
                parts.append("dataPort=\(hasDataPort ? 1 : 0)")
            }
            details.append(.init("stream\(type)", parts.joined(separator: " ")))
        }
        if streams.count > 8 { types.append("…共\(streams.count)") }
        fields.append(.init("asks", types.isEmpty ? "none" : types.joined(separator: ",")))
        return fields + details
    }

    private static func describe(reply: [String: BinaryPlist.Value]) -> [DiagnosticNote.Field] {
        var fields: [DiagnosticNote.Field] = []
        if case .integer(let port)? = reply["eventPort"] { fields.append(.init("eventPort", "\(port)")) }
        if case .integer(let port)? = reply["timingPort"] { fields.append(.init("timingPort", "\(port)")) }
        if case .array(let features)? = reply["enabledFeatures"] {
            // 这是我们自己答的那几个词，不是对面发来的。
            let names = features.compactMap { feature -> String? in
                guard case .string(let name) = feature else { return nil }
                return name
            }
            fields.append(.init("features", names.isEmpty ? "none" : names.joined(separator: ",")))
        }
        if case .array(let granted)? = reply["streams"] {
            let listed = granted.compactMap { stream -> String? in
                guard case .dict(let item) = stream, case .integer(let type)? = item["type"] else {
                    return nil
                }
                var text = "\(type)"
                if case .integer(let port)? = item["dataPort"] { text += ":\(port)" }
                if case .integer(let port)? = item["controlPort"], port != 0 { text += "+\(port)" }
                return text
            }
            fields.append(.init("granted", listed.isEmpty ? "none" : listed.joined(separator: ",")))
        }
        return fields
    }
}
