import CastLinkAppCore
import CastLinkCore
import Foundation

/// 设置 › 诊断信息 › 投屏记录：一次投屏一行；点进去看车载界面那条路走到了哪一步、停在哪一步。
/// 只读已经落盘、去过敏的记录，不另记。
///
/// 屏幕上只写这里起的中性步骤名和代号；原始主题名和字段只进「复制」出去的文字，和导出的文件一样。
public struct CastHistoryEntry: Sendable, Equatable, Identifiable {
    public let id: Int
    /// 投到哪：车机名、「车机浏览器」。
    public let title: String
    /// 「21:04 · 停在：控制连接」。
    public let subtitle: String
    /// 没走到出画面、或者以失败结束。
    public let failed: Bool
    public let detail: CastHistoryDetail
}

public struct CastHistoryDetail: Sendable, Equatable {
    public struct Step: Sendable, Equatable, Identifiable {
        public enum State: Sendable, Equatable {
            case done
            /// 出了状况但不挡后面（比如广播失败）。
            case warning
            case failed
            case notReached
            /// 后面的步骤做到了，这一步却没有记录（比如那条记录已经滚出了文件）。
            case notRecorded
        }

        public let id: Int
        public let title: String
        public let state: State
        /// 做到时距开始多久、本机地址是哪种网络、过不去时的代号。
        public let value: String?
        /// 过不去、出了状况时的一句人话，如「手机未发起连接」；代号在 `value` 里当次要文字。
        public let explanation: String?
    }

    public struct Row: Sendable, Equatable, Identifiable {
        public var id: String { title }
        public let title: String
        public let value: String
    }

    /// 精简的进度：十几步并成四段——准备连接、手机连接、配对验证、传输画面。细的在「高级」的详细日志里。
    public struct Stage: Sendable, Equatable, Identifiable {
        public enum State: Sendable, Equatable {
            case done
            /// 这一遍还在投、这一段做了一半。
            case inProgress
            case failed
            case notReached
        }

        public let id: Int
        public let title: String
        public let state: State
        /// 做完的写这一段最后一步的时间（准备连接那一段带着这一遍带没带 Wi‑Fi）；过不去的写代号。
        public let value: String?
        /// 过不去时的一句人话，如「手机没有来」。
        public let explanation: String?

        /// 旁白念的一整句：左边的打勾、叉不念，换成「完成」「失败」；过不去时念那句人话，不念代号。
        public func spoken(_ copy: CastCopy) -> String {
            let parts: [String?]
            switch state {
            case .done: parts = [title, copy.stageDone, value.map(copy.spoken)]
            case .failed: parts = [title, copy.stageFailed, explanation ?? value]
            case .inProgress: parts = [title, copy.inProgress]
            case .notReached: parts = [title, copy.notReached]
            }
            return parts.compactMap { $0 }.joined(separator: copy.spokenPause)
        }
    }

    public let title: String
    /// 这一遍开始的时刻（`cast.start` 那一条的时刻）。「导出本次记录」拿它认是哪一遍：记录文件写满往前挪了一格之后
    /// 次序号会变，时刻不变。
    public let started: Date
    /// 结果：「已停止 · 3 分 12 秒」「投屏内容未能开始」。
    public let summary: String
    /// 车载界面这一路停在哪一步；走到出画面、或者不是车载界面的投屏为 nil。
    public let stoppedAt: String?
    /// 车载界面的步骤（照先后）；别的内容源为空。
    public let steps: [Step]
    /// 同一批步骤并成的四段（界面默认只显示这个）；别的内容源为空。
    public let stages: [Stage]
    /// 四段连接过程全绿但本次投屏以失败收场时的说明页脚；其余情形为 nil。
    public let stagesFooter: String?
    /// 车机详情主屏「连接诊断 ›」行尾的一句概要（不含英文代号）：如「4 步正常」「中止于：手机连接」「进行中」。
    public let diagnosticsSummary: String
    /// 概要是否标为异常色（有失败阶段，或本次投屏以失败结束）。
    public let diagnosticsFailed: Bool
    /// 投屏这一层：开始、第一帧画面、第一段声音、结束、帧数。
    public let rows: [Row]
    /// 「复制本次原始记录」：一行一条，`+秒 主题 字段=值`。
    public let rawText: String
    /// 同一批记录拆开给界面排版用（「高级」里的详细日志）：一行一条，带钟点。
    public let logLines: [CastLogLine]
}

extension CastPresentation {
    /// 投屏记录，新的在前，最多 `limit` 次。一次投屏从控制器的 `cast.start` 记到下一次 `cast.start`
    /// （或者 App 下一次启动）为止，这一段里的记录都算它的。
    public func castHistory(
        _ records: [DiagnosticsRecord], now: Date, timeZone: TimeZone = .current, limit: Int = 20
    ) -> [CastHistoryEntry] {
        let casts = CastHistoryParser.casts(in: records)
        return casts.suffix(limit).reversed().map { cast in
            entry(cast, now: now, timeZone: timeZone)
        }
    }

    /// 「导出本次记录」要带的记录：`started` 时刻开始的那一遍，连同它前后那一段（见
    /// `CastHistoryParser.exportRecords`）。按时间排好；记录里已经没有这一遍了（文件写满挪掉了、被清空了）给空的。
    public func castExport(_ records: [DiagnosticsRecord], startedAt started: Date) -> [DiagnosticsRecord] {
        let casts = CastHistoryParser.casts(in: records)
        guard let index = casts.firstIndex(where: { $0.started == started }) else { return [] }
        return CastHistoryParser.exportRecords(of: casts[index], after: index > 0 ? casts[index - 1] : nil)
    }

    private func entry(_ cast: HistoryCast, now: Date, timeZone: TimeZone) -> CastHistoryEntry {
        let title = historyReceiverName(cast)
        let steps = cast.isInCarInterface ? InCarLadder.steps(of: cast) : []
        let stop = InCarLadder.stop(in: steps)
        let ending = cast.note("cast.end")
        let reason = ending?["reason"].flatMap(CastCopy.failureReason(named:))
        let reachedPicture = cast.firstPicture != nil
        // 车载界面这一路有一步过不去：哪怕还没等到收尾的记录，这一次也已经不成了。
        let blocked = !reachedPicture && stop?.code != nil
        // 没收尾就被下一次启动截断的也不算成：投着的时候 App 没了
        let failed = ending?["cause"] == "failed" || blocked || cast.endedByRestart

        let result: String
        if let reason {
            result = trimmedSentence(
                copy.reasonMessage(reason, overBluetooth: cast.endedOnBluetoothStandIn(reason)))
        } else if blocked, let stop {
            result = copy.stoppedAt(copy.historyStepTitle(stop.step))
        } else if let cause = ending?["cause"] {
            result = copy.historyEnding(cause)
        } else {
            result =
                cast.endedByRestart ? copy.historyNotEnded(state: cast.exitState) : copy.historyInProgress
        }
        let duration = cast.duration.map { copy.historyDuration(Int($0.rounded())) }
        let summary = [result, duration].compactMap { $0 }.joined(separator: " · ")

        let stepRows = steps.enumerated().map { index, step in
            CastHistoryDetail.Step(
                id: index, title: copy.historyStepTitle(step.step), state: step.state,
                value: step.value.map { historyStepValue($0) },
                explanation: step.state == .failed || step.state == .warning
                    ? copy.historyStepFailed(step.step) : nil)
        }
        // 屏幕上那一句写人话；代号在那一步的行里
        let stoppedAt = stop.map { stop in
            copy.stoppedAt(
                [copy.historyStepTitle(stop.step), stop.code.map { _ in copy.historyStepFailed(stop.step) }]
                    .compactMap { $0 }.joined(separator: " · "))
        }
        let ongoing = ending == nil && !cast.endedByRestart
        let stageRows = stages(of: stepRows, ongoing: ongoing)
        let allStagesDone = !stageRows.isEmpty && stageRows.allSatisfy { $0.state == .done }
        let stagesFooter = allStagesDone && failed ? copy.historyStagesScopeFooter : nil
        let diagnostics = diagnosticsSummary(
            stages: stageRows, ongoing: ongoing, failed: failed, fallback: result)
        let detail = CastHistoryDetail(
            title: title, started: cast.started, summary: summary,
            stoppedAt: reachedPicture ? nil : stoppedAt,
            steps: stepRows,
            stages: stageRows, stagesFooter: stagesFooter, diagnosticsSummary: diagnostics.text,
            diagnosticsFailed: diagnostics.failed, rows: castRows(cast, ending: ending),
            rawText: CastHistoryParser.rawText(cast),
            logLines: CastHistoryParser.logLines(cast, timeZone: timeZone))
        return CastHistoryEntry(
            id: cast.index, title: title,
            subtitle: [copy.historyTime(cast.started, now: now, timeZone: timeZone), result].joined(
                separator: " · "),
            failed: failed, detail: detail)
    }

    /// 十几步并成四段：准备连接（本机这边一直到请手机连接）、手机连接、配对验证（含事件通道）、传输画面。
    /// 一段里有过不去的就是过不去（带那一步的人话和代号）；最后一步做到了就是做完；做了一半的，还在投就是进行中、
    /// 投完了就算没到。
    private func stages(of steps: [CastHistoryDetail.Step], ongoing: Bool) -> [CastHistoryDetail.Stage] {
        guard steps.count == InCarStep.allCases.count else { return [] }
        let groups: [ClosedRange<Int>] = [
            InCarStep.certificate.rawValue...InCarStep.requested.rawValue,
            InCarStep.control.rawValue...InCarStep.control.rawValue,
            InCarStep.verified.rawValue...InCarStep.eventChannel.rawValue,
            InCarStep.streams.rawValue...InCarStep.firstPicture.rawValue,
        ]
        return groups.enumerated().map { index, range in
            let group = Array(steps[range])
            let title = copy.historyStage(index)
            if let failed = group.first(where: { $0.state == .failed }) {
                return .init(
                    id: index, title: title, state: .failed, value: failed.value,
                    explanation: failed.explanation)
            }
            if let last = group.last, last.state == .done {
                return .init(id: index, title: title, state: .done, value: last.value, explanation: nil)
            }
            // 这一段的最后一步没有记录、而后面的步骤做到了（`notRecorded`）：这一段是走过去了的，算做完，写这一段里
            // 最后做到的那一步的时间（例如手机主动先连入、未发「请求手机连接」的持续投屏会话，避免误报「完成 3/4 步」）。
            if let last = group.last, last.state == .notRecorded {
                let reached = group.last { $0.state == .done }
                return .init(id: index, title: title, state: .done, value: reached?.value, explanation: nil)
            }
            let started = group.contains { $0.state == .done || $0.state == .warning }
            return .init(
                id: index, title: title, state: started && ongoing ? .inProgress : .notReached, value: nil,
                explanation: nil)
        }
    }

    /// 详情主屏「连接诊断 ›」行尾的一句概要（不含英文错误代号）：
    /// 有阶段失败说「中止于：<阶段名>」，全部完成说「4 步正常」，进行中说「进行中」，中途未到出画说「完成 n/4 步」；
    /// 非车载界面源（无四段）沿用本次投屏结果短句。
    private func diagnosticsSummary(
        stages: [CastHistoryDetail.Stage], ongoing: Bool, failed: Bool, fallback: String
    ) -> (text: String, failed: Bool) {
        guard !stages.isEmpty else {
            return (fallback, failed)
        }
        if let stopped = stages.first(where: { $0.state == .failed }) {
            return (copy.stoppedAt(stopped.title), true)
        }
        if stages.allSatisfy({ $0.state == .done }) {
            // 四段只管手机侧车载界面启动过程；整次投屏失败收场时绝不写「4 步正常」，改写本次结果短句并标异常色。
            if failed {
                return (fallback, true)
            }
            return (copy.diagnosticsStagesNormal(stages.count), false)
        }
        if ongoing {
            return (copy.inProgress, false)
        }
        let done = stages.filter { $0.state == .done }.count
        return (copy.diagnosticsStagesReached(done, of: stages.count), failed)
    }

    private func historyReceiverName(_ cast: HistoryCast) -> String {
        if let peer = cast.peer {
            return displayName(of: DiscoveredPeer(id: peer.id, name: peer.name, sinkID: SinkID(peer.sink)))
        }
        let sink = cast.note("cast.start")?["sink"] ?? ""
        let id = cast.note("cast.start")?["peer"] ?? ""
        return displayName(of: DiscoveredPeer(id: id, name: id, sinkID: SinkID(sink)))
    }

    private func historyStepValue(_ value: InCarLadder.Value) -> String {
        switch value {
        case .after(let seconds): return copy.historyAfter(seconds)
        case .connectedAfterRejoin(let seconds):
            return "\(copy.historyAfter(seconds)) · \(copy.historyRejoinedWiFi)"
        case .requested(let seconds, let wifi):
            let after = copy.historyAfter(seconds)
            switch wifi {
            case .secured?: return "\(after) · \(copy.historyWiFiSent)"
            case .open?: return "\(after) · \(copy.historyOpenWiFiSent)"
            case .notSent?: return "\(after) · \(copy.historyWiFiNotSent)"
            case nil: return after
            }
        case .network(let kind): return copy.historyNetwork(kind)
        case .code(let code): return code
        }
    }

    private func castRows(_ cast: HistoryCast, ending: HistoryNote?) -> [CastHistoryDetail.Row] {
        var rows: [CastHistoryDetail.Row] = []
        if let source = cast.note("cast.start")?["source"] {
            rows.append(.init(title: copy.historyContent, value: copy.sourceName(SourceID(source))))
        }
        // 「第一帧画面」写接收端那一头出画的时刻（`cast.picture.first`：第一幅交到了接收端）——用户关心的是车上几时
        // 有画。车载界面这一路内容源先起，手机的画面到我们手里（`firstPicture`，「传输画面」那一段
        // 写的是它）比接收端出画早出连车机的那几秒：实车上有一遍是 +1.3 秒对 +5.2 秒。接收端没接上的那一遍
        // （手机的画面在出、车机连不上）没有这一笔，这一行就不写。车载界面自己没出过图像的也不写：它交出的头一个
        // 画面单元是参数集，老版本拿它记了这一笔。
        if cast.firstPicture != nil, let picture = cast.note("cast.picture.first") {
            rows.append(.init(title: copy.historyFirstPicture, value: copy.historyAfter(picture.offset)))
        }
        if let sound = cast.note("cast.sound.first") {
            rows.append(.init(title: copy.historyFirstSound, value: copy.historyAfter(sound.offset)))
        }
        // 掉网先被发送报错发现的，会话已经拆了、监听再报断时没有 `link.lost`，但之后一样要停下来等网络：数 `link.waiting`。
        // 网络断开多半是车载界面断开的起因：排在前面。
        let linkDrops =
            cast.firstPicture.map { picture in
                cast.notes("link.waiting").filter { $0.offset > picture.offset }.count
            } ?? 0
        if linkDrops > 0 {
            rows.append(.init(title: copy.historyNetworkDropped, value: copy.times(linkDrops)))
        }
        let drops = cast.notes("carplay.iap2.reconnect_started").count
        if drops > 0 { rows.append(.init(title: copy.historyInCarDropped, value: copy.times(drops))) }
        // 车机取画面跟不上、亿连待发队列整队清空的次数：每清一次就要向手机要一次关键帧，车机上的画面
        // 从粗到细要一两秒。逐次那一笔只记每段会话的头 20 次，每段会话收场的总账（`easyconn.pulls`）里有全数：取大的。
        let clearedNotes = cast.notes("easyconn.video.cleared").count
        let clearedInTotals = cast.notes("easyconn.pulls").compactMap { $0["clears"].flatMap { Int($0) } }
            .reduce(0, +)
        let behind = max(clearedNotes, clearedInTotals)
        if behind > 0 { rows.append(.init(title: copy.historyPictureBehind, value: copy.times(behind))) }
        if let ending {
            let value =
                ending["reason"].flatMap(CastCopy.failureReason(named:)).map {
                    trimmedSentence(
                        copy.reasonMessage($0, overBluetooth: cast.endedOnBluetoothStandIn($0)))
                } ?? copy.historyEnding(ending["cause"] ?? "")
            rows.append(.init(title: copy.historyEnded, value: value))
            if let frames = ending["frames"] { rows.append(.init(title: copy.historyFrames, value: frames)) }
        }
        return rows
    }

    private func trimmedSentence(_ text: String) -> String {
        var text = text
        while let last = text.last, last == "。" || last == "." { text.removeLast() }
        return text
    }
}

// MARK: 把记录分成一次一次的投屏

/// 一条「记一笔」，时刻换成距这次投屏开始多少秒。
struct HistoryNote: Equatable {
    let offset: TimeInterval
    let topic: String
    let fields: [DiagnosticsRecord.Note.Field]

    subscript(name: String) -> String? { fields.first { $0.name == name }?.value }
}

struct HistoryCast {
    let index: Int
    let started: Date
    /// 这次投屏这一段里的全部记录（原样，复制用）。
    var records: [DiagnosticsRecord]
    /// 这一段里的「记一笔」。
    var notes: [HistoryNote]
    /// 开始之前、这次启动以来的「记一笔」（配件证书在启动时读一次，记在投屏之前）。
    var launchNotes: [HistoryNote]
    /// 这一次启动到它的头一遍投屏之前的全部记录（启动那一条、设置、车机清单、启动时各记一次的那几笔……），原样。
    var launchRecords: [DiagnosticsRecord] = []
    /// 第几次启动（记录里从 0 数；记录开头没有启动那一条的那一段算 0）。
    var launch = 0
    var peer: DiagnosticsRecord.Peer?
    /// 这一段是被 App 重新启动截断的（没等到收尾）。
    var endedByRestart = false
    /// 下一次启动认出它没收尾（`app.previous_exit`）时，最后一条记录那会儿 App 在前台还是后台。
    var exitState: String?

    func note(_ topic: String) -> HistoryNote? { notes.first { $0.topic == topic } }
    func notes(_ topic: String) -> [HistoryNote] { notes.filter { $0.topic == topic } }

    var isInCarInterface: Bool { note("cast.start")?["source"] == "carplay.same-device" }

    /// 这一次是从「蓝牙听到车机」那一组开的（`cast.start peer=bluetooth`：控制器给暂定的那一台接收端的标识，
    /// `CastController.castToCarHeardOverBluetooth`），以 `reason` 没成时接收端还是暂定的那一台——首页和详情那时按
    /// `DiscoveredPeer.origin == .bluetooth` 换一句（`CastCopy.reasonMessage(_:overBluetooth:)`），这里从记录认同一件事，
    /// 两处说的是同一句。认法：没连上网的那一种不用再看别的；
    /// 「连不上车机」有两种来历，要有「连上了网、没在上面找到车机」的那一笔（`ble.cast.stage stage=fallback`）才算——
    /// 找到了（`stage=car_located`）之后连它连不上的，接收端已经换成真的那一台，照平常的说。
    func endedOnBluetoothStandIn(_ reason: CastFailure.Reason) -> Bool {
        guard note("cast.start")?["peer"] == "bluetooth" else { return false }
        switch reason {
        case .phoneHasNoLocalNetwork: return true
        case .receiverUnreachable: return notes("ble.cast.stage").contains { $0["stage"] == "fallback" }
        default: return false
        }
    }

    /// 出了第一帧画面的那条记录。车载界面认它自己记的 `firstPicture`：`cast.picture.first` 记的是内容源交出的第一个画面单元，
    /// 车载界面交出的第一个是参数集，里面没有图像。
    var firstPicture: HistoryNote? {
        guard isInCarInterface else { return note("cast.picture.first") }
        return notes("carplay.receiver.video").first { $0["event"] == "firstPicture" }
    }

    var duration: TimeInterval? {
        if let after = note("cast.end")?["afterMs"].flatMap(Double.init) { return after / 1000 }
        return note("cast.end")?.offset
    }
}

enum CastHistoryParser {
    /// 这一条是不是「记在 `cast.start` 前面、却算这一遍的」。开投时控制器先认网卡、再造内容源（内容源造出来时读
    /// Wi‑Fi、取证书、挑本机地址，各记一笔），最后才记 `cast.start`；紧挨在 `cast.start` 前面、连着的这几种都归
    /// 新的这一遍，中间隔了别的就归正在的这一遍（真记录上对过的）：
    /// - 本机地址的两条、带的 Wi‑Fi 那一条；
    /// - `link.scope` 认网卡的那一笔（`via=any` 是上一遍的放开，不算）；
    /// - `link.local state=down afterMs=0`：只认新连上的网络的那一遍（蓝牙那一行点开的）开投时当场算断着的那一笔；
    /// - `carplay.identity … source=imported`：不带证书的包每次开投现取一次；
    /// - `debug.display`、`carplay.same_device.voice_fallback`：夹在这一串当中的；
    /// - `ble.cast.stage stage=joining_wifi`：蓝牙那一行点开的那一遍，控制器开投的头一笔（归这一遍：
    ///   详细日志从它起）。
    static func isRecordedBeforeStart(_ record: DiagnosticsRecord) -> Bool {
        guard let note = record.note else { return false }
        func field(_ name: String) -> String? { note.fields.first { $0.name == name }?.value }
        switch note.topic {
        case "carplay.same_device.local_address", "carplay.same_device.no_local_address",
            "carplay.wifi_credentials", "debug.display", "carplay.same_device.voice_fallback":
            return true
        case "link.scope": return field("via") != "any"
        case "link.local": return field("state") == "down" && field("afterMs") == "0"
        case "carplay.identity": return field("source") == "imported"
        case "ble.cast.stage": return field("stage") == "joining_wifi"
        default: return false
        }
    }

    /// 新进程在「启动」那一条之前就记下的几种（主题的开头）：温控、电量、本地网络、调试参数、配件证书、解码器
    /// ……组合根先把这些建好、各记一笔，界面那一头拿着建好的控制器才写「启动」那一条。真记录 136 份里配件证书
    /// 那一笔都比「启动」早 12–273 毫秒。
    static let startupTopics = [
        "device.thermal", "device.battery", "link.local", "link.path", "debug.", "carplay.identity",
        "carplay.audio.decoders", "carplay.pairing_identity", "app.previous_exit",
        "app.uncaught_exception", "cast.identity",
    ]
    /// 比「启动」那一条早这么多秒以内的才算。
    static let startupLead: TimeInterval = 5

    /// `record` 是不是紧挨在 `launched`（时刻 `launchedAt`）前面、属于那一次启动的。
    private static func isStartupNote(_ record: DiagnosticsRecord, before launchedAt: Date) -> Bool {
        guard let topic = record.note?.topic else { return false }
        let lead = launchedAt.timeIntervalSince(record.time)
        return lead >= 0 && lead <= startupLead && startupTopics.contains { topic.hasPrefix($0) }
    }

    static func casts(in records: [DiagnosticsRecord]) -> [HistoryCast] {
        // 同一时刻的保持原来的先后（`sorted` 不保证）。
        let ordered = records.enumerated().sorted {
            ($0.element.time, $0.offset) < ($1.element.time, $1.offset)
        }.map(\.element)
        // 每一次启动、每一遍投屏各从哪一条算起：往前倒着收紧挨着的那几条。
        var launchBegins: Set<Int> = []
        var castBegins: [Int: Date] = [:]
        for (index, record) in ordered.enumerated() {
            if record.kind == .launched {
                var first = index
                while first > 0, isStartupNote(ordered[first - 1], before: record.time) { first -= 1 }
                launchBegins.insert(first)
            } else if record.note?.topic == "cast.start" {
                var first = index
                while first > 0, isRecordedBeforeStart(ordered[first - 1]) { first -= 1 }
                castBegins[first] = record.time
            }
        }

        var casts: [HistoryCast] = []
        var launchNotes: [(Date, DiagnosticsRecord.Note)] = []
        var launchRecords: [DiagnosticsRecord] = []
        var launch = 0
        var current: HistoryCast?

        // 下一次启动记的 `app.previous_exit` 说的是刚被截断的那一次：编号对得上才算
        func noteUnfinished(_ note: DiagnosticsRecord.Note) {
            guard note.topic == UnfinishedCast.topic, let last = casts.indices.last,
                casts[last].endedByRestart
            else { return }
            let field = { (name: String) in note.fields.first { $0.name == name }?.value }
            guard let number = field("n"), casts[last].note("cast.start")?["n"] == number else { return }
            casts[last].exitState = field("state")
        }
        func append(_ record: DiagnosticsRecord) {
            guard current != nil else {
                launchRecords.append(record)
                if let note = record.note {
                    launchNotes.append((record.time, note))
                    noteUnfinished(note)
                }
                return
            }
            current?.records.append(record)
            if let note = record.note, let start = current?.started {
                current?.notes.append(HistoryNote(time: record.time, note: note, since: start))
            }
            if current?.peer == nil, let session = record.session { current?.peer = session.peer }
        }
        func close(byRestart: Bool) {
            guard var cast = current else { return }
            cast.endedByRestart = byRestart && cast.note("cast.end") == nil
            casts.append(cast)
            current = nil
        }

        for (index, record) in ordered.enumerated() {
            if launchBegins.contains(index) {
                close(byRestart: true)
                launchNotes = []
                launchRecords = []
                launch += 1
            }
            if let start = castBegins[index] {
                close(byRestart: false)
                current = HistoryCast(
                    index: casts.count, started: start, records: [], notes: [],
                    launchNotes: launchNotes.map { HistoryNote(time: $0.0, note: $0.1, since: start) },
                    launchRecords: launchRecords, launch: launch, peer: nil)
            }
            // 「启动」那一条不是哪一遍的事：只留在这一次启动开头那一段里（导出要带着版本、机型）。
            if record.kind == .launched {
                launchRecords.append(record)
                continue
            }
            append(record)
        }
        close(byRestart: false)
        return casts
    }

    /// 「导出本次记录」带的前后各多长：开投前这么多秒以内的记录都带上（蓝牙点连接、找车机、网络怎么变的都在这一段），
    /// 收场之后也带这么多秒（内容源收尾的那几笔、自动连接按没按住）。
    static let exportMargin: TimeInterval = 120
    /// 这一次启动开头这么多秒以内的记录总是带上：版本、机型、设置、启动时各记一次的那几笔（配件证书、解码器）。
    static let exportStartup: TimeInterval = 10

    /// 「导出本次记录」带哪些记录，按时间先后：
    /// 1. 这一次启动开头的那一段（`exportStartup` 秒以内）——读「启动时的记录」要它；
    /// 2. 开投前 `exportMargin` 秒以内的：同一次启动里前一遍收场之后的那一段，或者启动之后、头一遍之前的那一段；
    /// 3. 这一遍自己（连同记在 `cast.start` 前面的那一串），收场之后最多再带 `exportMargin` 秒。
    /// 前一遍的收场、它自己的记录不带：那是另一遍的事。文件格式和「导出全部」一样。
    static func exportRecords(of cast: HistoryCast, after previous: HistoryCast?) -> [DiagnosticsRecord] {
        let from = cast.started.addingTimeInterval(-exportMargin)
        var kept: [DiagnosticsRecord] = []
        let opened = cast.launchRecords.first { $0.kind == .launched }?.time ?? cast.launchRecords.first?.time
        for record in cast.launchRecords {
            let startup = opened.map { record.time.timeIntervalSince($0) <= exportStartup } ?? false
            // 这一次启动里前面还有别的投屏的话，开投前那一段在前一遍的尾巴上（下面收），不在这里。
            let leadIn = previous?.launch != cast.launch && record.time >= from
            if startup || leadIn { kept.append(record) }
        }
        if let previous, previous.launch == cast.launch,
            let ended = previous.records.lastIndex(where: { $0.note?.topic == "cast.end" })
        {
            kept += previous.records[(ended + 1)...].filter { $0.time >= from && $0.kind != .sessionEnded }
        }
        let until = cast.records.first { $0.note?.topic == "cast.end" }?.time.addingTimeInterval(exportMargin)
        kept += cast.records.filter { record in until.map { record.time <= $0 } ?? true }
        return kept
    }

    /// 一行一条：`+12.3 主题 字段=值 …`；不是「记一笔」的写种类和要紧的几项。记在开始之前的是负的。
    /// 每一行的写法在 `CastLogLines.swift`（界面上「高级」里的详细日志用的是同一份）。
    static func rawText(_ cast: HistoryCast) -> String {
        cast.records.map { "\(offsetText($0, in: cast)) \(lineText($0))" }.joined(separator: "\n")
    }
}

extension HistoryNote {
    init(time: Date, note: DiagnosticsRecord.Note, since start: Date) {
        self.init(offset: time.timeIntervalSince(start), topic: note.topic, fields: note.fields)
    }
}

// MARK: 车载界面这一路走到哪一步

enum InCarStep: Int, CaseIterable, Sendable {
    case certificate, address, listening, advertised, accessoryService, link, authentication,
        identification, ready, requested, control, verified, eventChannel, streams, video, firstPicture
}

enum InCarLadder {
    enum Value: Equatable {
        case after(TimeInterval)
        /// 「请求手机连接」：多久之后发的，带没带保存的车机热点名称和密码（`wifi=` / `secured=`；
        /// 更早的记录没有这两项，就只写时间）。连不上的时候头一件要知道的就是这一遍带没带。
        case requested(TimeInterval, wifi: RequestedWiFi?)
        /// 手机来连了，在那之前 App 让它重新连过一次 Wi‑Fi（自动重新关联）。
        case connectedAfterRejoin(TimeInterval)
        case network(String)
        case code(String)
    }

    enum RequestedWiFi: Equatable {
        case notSent, open, secured
    }

    struct Result: Equatable {
        let step: InCarStep
        let state: CastHistoryDetail.Step.State
        let value: Value?
    }

    struct Stop: Equatable {
        let step: InCarStep
        let code: String?
    }

    /// 停在哪一步：有过不去的，就是第一个过不去的（带代号）；没有的话，是最后一个做到的步骤之后、第一个没做到的。
    /// 只出了状况、不挡后面的不算。一步都没做到、也没有过不去的，说不出来（nil）。
    static func stop(in steps: [Result]) -> Stop? {
        if let failed = steps.first(where: { $0.state == .failed }) {
            guard case .code(let code) = failed.value else { return Stop(step: failed.step, code: nil) }
            return Stop(step: failed.step, code: code)
        }
        guard let lastDone = steps.lastIndex(where: { $0.state == .done }) else { return nil }
        return steps[(lastDone + 1)...].first { $0.state == .notReached }.map {
            Stop(step: $0.step, code: nil)
        }
    }

    static func steps(of cast: HistoryCast) -> [Result] {
        var results = InCarStep.allCases.map { evaluate($0, cast) }
        guard let lastDone = results.lastIndex(where: { $0.state == .done }) else { return results }
        // 手机验证过了之后，最后一条控制连接是我们断的（请求被拒、读不出来）：
        // 停下的那一步写上那一句的代号，不然这一遍只看得出停在哪儿、看不出为什么。没到验证通过的那几种
        // 在「配对与验证」那一步里已经判了，这里不重复。
        if !results.contains(where: { $0.state == .failed }),
            let next = results[(lastDone + 1)...].firstIndex(where: { $0.state == .notReached }),
            let code = lastControlConnection(cast).ended?["why"].flatMap(refusalCode)
        {
            results[next] = failed(results[next].step, code)
        }
        return results.enumerated().map { index, result in
            guard index < lastDone, result.state == .notReached else { return result }
            // 事件通道不挡出画面：后面做到了它却没有，是出了状况——触控、按键、要关键帧都发不出去。
            guard result.step != .eventChannel else {
                return Result(step: .eventChannel, state: .warning, value: .code("not_opened"))
            }
            return Result(step: result.step, state: .notRecorded, value: nil)
        }
    }

    private static func done(_ step: InCarStep, _ note: HistoryNote?) -> Result? {
        guard let note else { return nil }
        return Result(step: step, state: .done, value: .after(max(0, note.offset)))
    }

    private static func failed(_ step: InCarStep, _ code: String) -> Result {
        Result(step: step, state: .failed, value: .code(code))
    }

    private static func failed(_ step: InCarStep, ifAny code: String?) -> Result? {
        code.map { failed(step, $0) }
    }

    private static func notReached(_ step: InCarStep) -> Result {
        Result(step: step, state: .notReached, value: nil)
    }

    /// iAP2 那几步的里程碑记录。
    private static func iap2Milestone(_ step: InCarStep) -> String? {
        switch step {
        case .link: return "carplay.iap2.linked"
        case .authentication: return "carplay.iap2.authenticated"
        case .identification: return "carplay.iap2.identified"
        case .ready: return "carplay.iap2.carplay_available"
        default: return nil
        }
    }

    /// iAP2 这一侧收场时没说清楚是哪一步的原因，归到最后做到的里程碑的下一步。
    private static let unplacedEndings: Set<String> = [
        "transport_closed", "transport_send_failed", "syn_encode_failed",
    ]

    /// iAP2 这一侧的失败归在哪一步。信里程碑、不信超时里的 `linked` / `auth` / `identified`：认得的原因按原因归
    /// （归到的那一步已经做到了，就算下一步的）；别的原因、20 秒没走完、iAP2 那边收场，归到最后做到的里程碑的下一步。
    /// 链路那一步超时时，系统一个字节都没回（没有 `first_inbound`）和回了没建起来分开写。
    private static func iap2Failure(_ cast: HistoryCast, _ step: InCarStep) -> String? {
        let steps: [InCarStep] = [.link, .authentication, .identification, .ready]
        func reached(_ step: InCarStep) -> Bool { iap2Milestone(step).flatMap { cast.note($0) } != nil }
        let next = steps.first { !reached($0) } ?? .ready
        let owner: InCarStep
        var code: String
        if let failure = cast.note("carplay.iap2.failed"), let reason = failure["reason"] {
            code = reason
            switch reason {
            case "link_reset", "malformed.link_decode", "malformed.syn_too_short": owner = .link
            case "auth_rejected", "malformed.missing_challenge": owner = .authentication
            case "id_rejected":
                owner = .identification
                if let params = failure["params"] { code += " params=\(params)" }
            case "carplay_before_ready": owner = .ready
            default: owner = reason.hasPrefix("signer.") ? .authentication : next
            }
        } else if cast.note("carplay.iap2.session_start_timeout") != nil {
            code = "session_start_timeout"
            owner = next
        } else if let reason = cast.note("carplay.same_device.activator_ended")?["reason"],
            unplacedEndings.contains(reason)
        {
            code = reason
            owner = next
        } else {
            return nil
        }
        let attributed = reached(owner) ? next : owner
        if attributed == .link, code == "session_start_timeout",
            cast.note("carplay.bridge.first_inbound") == nil
        {
            code += " first_inbound=0"
        }
        return attributed == step ? code : nil
    }

    private static func evaluate(_ step: InCarStep, _ cast: HistoryCast) -> Result {
        switch step {
        case .certificate:
            let identity = (cast.launchNotes + cast.notes).last { $0.topic == "carplay.identity" }
            // 投屏开始时那条没有字段，原因在启动时读身份那一条里。
            if cast.note("carplay.same_device.identity_unreadable") != nil {
                return failed(step, identity?["problem"] ?? "identity_unreadable")
            }
            if cast.note("carplay.same_device.identity_missing") != nil {
                return failed(step, identity?["problem"] ?? "identity_missing")
            }
            guard let identity else { return notReached(step) }
            if identity["status"] == "imported" { return Result(step: step, state: .done, value: nil) }
            return failed(step, identity["problem"] ?? identity["status"] ?? "missing")
        case .address:
            if let address = cast.note("carplay.same_device.local_address") {
                return Result(step: step, state: .done, value: .network(address["kind"] ?? "other"))
            }
            let missing = cast.note("carplay.same_device.no_local_address")
            return failed(step, ifAny: missing.map { _ in "no_local_address" }) ?? notReached(step)
        case .listening:
            if let listening = done(step, cast.note("carplay.receiver.listening")) { return listening }
            let failure = cast.note("carplay.same_device.loopback_start_failed")
            return failed(step, ifAny: failure.map { $0["code"] ?? "failed" }) ?? notReached(step)
        case .advertised:
            if let failure = cast.note("carplay.same_device.advertise_failed") {
                return Result(step: step, state: .warning, value: .code(failure["code"] ?? "failed"))
            }
            return done(step, cast.note("carplay.same_device.advertised")) ?? notReached(step)
        case .accessoryService:
            if let started = done(step, cast.note("carplay.bridge.started")) { return started }
            if let failure = cast.note("carplay.bridge.start_failed") {
                return failed(step, failure["reason"] ?? "start_failed")
            }
            if let failure = cast.note("carplay.iap2.transport_start_failed") {
                return failed(step, failure["code"] ?? "transport_start_failed")
            }
            let unavailable = cast.note("carplay.same_device.activator_unavailable")
            return failed(step, ifAny: unavailable.map { _ in "unavailable" }) ?? notReached(step)
        case .link, .authentication, .identification, .ready:
            let milestone = iap2Milestone(step).flatMap { cast.note($0) }
            return done(step, milestone) ?? failed(step, ifAny: iap2Failure(cast, step)) ?? notReached(step)
        case .requested:
            guard let note = cast.note("carplay.iap2.session_requested") else { return notReached(step) }
            let wifi: RequestedWiFi? =
                switch note["wifi"] {
                case "1": note["secured"] == "1" ? .secured : .open
                case "0": .notSent
                default: nil
                }
            return Result(step: step, state: .done, value: .requested(max(0, note.offset), wifi: wifi))
        case .control:
            let accepted = cast.notes("carplay.receiver.control").first { $0["event"] == "accepted" }
            let rejoin = cast.notes("carplay.iap2.reassociate").first { $0["step"] == "rejoin" }
            if let accepted, let rejoin, rejoin.offset <= accepted.offset {
                return Result(step: step, state: .done, value: .connectedAfterRejoin(max(0, accepted.offset)))
            }
            if let connected = done(step, accepted) { return connected }
            let timeout = cast.note("carplay.iap2.control_connect_timeout")
            // 那条超时自己带着手机来没来过：来过就算这一步做到了，停在下一步。
            if timeout?["accepted"] == "1" { return Result(step: step, state: .done, value: nil) }
            return failed(step, ifAny: timeout.map { _ in "control_connect_timeout" }) ?? notReached(step)
        case .verified:
            let started = cast.notes("carplay.receiver").first { $0["event"] == "callStarted" }
            return done(step, started) ?? failed(step, ifAny: verificationFailure(cast)) ?? notReached(step)
        case .eventChannel:
            let opened = cast.notes("carplay.receiver").first { $0["event"] == "eventChannelOpened" }
            return done(step, opened) ?? notReached(step)
        case .streams:
            // 「请求画面和声音」是流的那一段 SETUP，不是 RECORD：真手机先发 RECORD、再发几条命令，然后才要流
            // （参考项目公开问题里 5 份真手机的日志里见过）。拿 RECORD 认的话，
            // 停在两者之间的那一遍会被写成「请求了画面和声音、画面连接没建立」，其实手机还没要。
            // `asks` 是手机要的那几路的编号（`110,100`）才算；`ports`（第一段）、`none`（一路都没要）、
            // `notADictionary`（正文读不出来）都不算手机要了流。
            let asked = cast.notes("carplay.receiver.setup").first { $0["asks"]?.first?.isNumber == true }
            return done(step, asked) ?? notReached(step)
        case .video:
            return done(step, cast.notes("carplay.receiver").first { $0["event"] == "videoStarted" })
                ?? notReached(step)
        case .firstPicture:
            if let shown = done(step, cast.firstPicture) { return shown }
            // 画面的第一条记录就解不开，或要了几次关键帧都没来。
            let undecodable = cast.notes("carplay.receiver.video").first {
                $0["event"] == "ended" && ($0["why"] ?? "").hasPrefix("undecodable")
            }
            if let why = undecodable?["why"] { return failed(step, String(why.prefix(40))) }
            let unanswered = cast.notes("carplay.receiver.keyframe").contains {
                $0["outcome"] == "unanswered"
            }
            return unanswered ? failed(step, "keyframe unanswered") : notReached(step)
        }
    }

    /// 最后一条控制连接：它上面的请求、它收尾的那一条（还没收尾是 nil）。手机可能先连一下就走、再正式来，
    /// 所以按 `conn` 分开。
    private static func lastControlConnection(
        _ cast: HistoryCast
    ) -> (requests: [HistoryNote], ended: HistoryNote?) {
        let controls = cast.notes("carplay.receiver.control")
        let lastConnection = controls.compactMap { $0["conn"].flatMap(Int.init) }.max()
        func onLastConnection(_ note: HistoryNote) -> Bool {
            guard let lastConnection, let connection = note["conn"].flatMap(Int.init) else { return true }
            return connection == lastConnection
        }
        return (
            cast.notes("carplay.receiver.request").filter(onLastConnection),
            controls.last { $0["event"] == "ended" && onLastConnection($0) }
        )
    }

    /// 控制连接是我们断的（请求被拒、读不出来）时的代号：收尾那一句的前 40 个字符；手机自己走的不算（nil）。
    /// 配件认证没答上的那一种（`refused POST /auth-setup: <错误域>#<码>`）错误域很长，
    /// 前 40 个字符截不到码，单写成短的、带着码——码说的是哪一种错（取不到证书、签不出名……）。
    static func refusalCode(_ why: String) -> String? {
        guard why.hasPrefix("refused") || why.hasPrefix("unreadable") else { return nil }
        if why.hasPrefix("refused POST /auth-setup: "), let mark = why.lastIndex(of: "#") {
            let code = why[why.index(after: mark)...]
            if (1...3).contains(code.count), code.allSatisfy(\.isNumber) {
                return "/auth-setup refused #\(code)"
            }
        }
        return String(why.prefix(40))
    }

    /// 连上控制口之后没到验证通过时的代号。手机可能先连一下就走、再正式来，
    /// 所以按 `conn` 分开，用最后一条控制连接来判，依次看：最后一条带 `next` 的请求是被拒（验证被拒之后手机会重新配对，
    /// 配到一半停下的不算验证被拒）；连接因为请求被拒或读不出来而作废；
    /// 最后一条请求是没接的 `/auth-setup`、随后连接结束；一条请求都没发；别的结束原因。连接还没结束、45 秒先到了，
    /// 写那条超时。
    private static func verificationFailure(_ cast: HistoryCast) -> String? {
        let controls = cast.notes("carplay.receiver.control")
        let (requests, ended) = lastControlConnection(cast)
        let why = ended.map { String(($0["why"] ?? "ended").prefix(40)) }

        if let last = requests.last(where: { $0["next"] != nil }), last["next"] == "failed",
            let path = last["path"]
        {
            return "\(path) failed"
        }
        if let refused = ended?["why"].flatMap(refusalCode) { return refused }
        if ended != nil, let last = requests.last, last["path"] == "/auth-setup", last["status"] == "501" {
            return "/auth-setup 501"
        }
        if ended != nil, requests.isEmpty { return "requests=0" }
        if let why { return why }
        let accepted = controls.contains { $0["event"] == "accepted" }
        guard let timeout = cast.note("carplay.iap2.control_connect_timeout"),
            accepted || timeout["accepted"] == "1"
        else { return nil }
        return "control_connect_timeout"
    }
}
