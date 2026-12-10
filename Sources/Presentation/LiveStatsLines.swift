import CastLinkAppCore
import CastLinkCore
import Foundation

/// 投着的时候预览下面固定三行实时数：画面、传输、声音。行数和次序不随内容变，
/// 拿不到的写「—」不写 0。「丢帧」是没送到车机的帧数（我们这头扔的），「积压」是还没发出去的（亿连给最旧一幅等了多久，车机浏览器
/// 给字节数）：连接是 TCP，看不到网络丢包，所以不叫丢包率、不叫延迟。这些数只给人看。
public struct LiveStatsLines: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public let title: String
        public let value: String
        /// 旁白念的：标题和值之间用逗号，值照 `CastCopy.spoken(_:)`（各项之间逗号、单位写全、「—」说「暂无」）。
        public let spoken: String
        /// 值里用「 · 」隔开的各段，各带一个颜色层次。拿 `partSeparator` 拼起来就是 `value`。
        public let parts: [Part]
    }

    /// 一行的值里的一段。
    public struct Part: Sendable, Equatable {
        public let text: String
        public let tone: Tone

        public init(_ text: String, tone: Tone = .plain) {
            self.text = text
            self.tone = tone
        }
    }

    /// 一段的颜色层次。只给人看；旁白不念它（字里已经有「有声」「丢帧 3」）。
    public enum Tone: Sendable, Equatable {
        /// 平常的字。
        case plain
        /// 好的：这一路此刻有声。
        case good
        /// 要留意的：有帧没送到车机。
        case warning
    }

    /// 各段之间的分隔。
    public static let partSeparator = " · "

    /// 值放开到几行时（辅助字号）各段之间的分隔：看上去和 `partSeparator` 一样，只是断行只许落在「·」后面——
    /// 前一个空格是不断行的，「·」留在上一行的末尾。
    public static let wrappingPartSeparator = "\u{00A0}· "

    /// 一段字里不许断行的写法（配 `wrappingPartSeparator` 用）：段里的空格换成不断行的空格，相邻两个字之间夹一个
    /// 看不见、不占地方的连字符（U+2060）——汉字和汉字之间本来哪里都能断。值放开到几行时，断行只落在两段之间，
    /// 不把「积压 50 毫秒」拆成两半（传输那一行在「积压」前断行）。给人看的字一个不多、
    /// 一个不少；一段自己就比一行宽时，排字的照旧在段里断，不会截掉。
    public static func unbroken(_ text: String) -> String {
        let joiner = "\u{2060}"
        return text.map { $0 == " " ? "\u{00A0}" : String($0) }.joined(separator: joiner)
    }

    /// 一句由「 · 」隔开的话（首页那一行的状态，如「正在投屏 · 1904 × 672」）放开到几行时的写法：断行只落在两段之间。
    /// 每一段照 `unbroken`，中间换成 `wrappingPartSeparator`。最大的几档辅助字号下那一行一行只放得下几个字，
    /// 不这样写会断成「正在 / 投屏 · / 1904…」。
    ///
    /// 没有「 · 」的整句话（「已连接车机热点，未发现车机」、失败的那一句）原样给回去，照平常的规矩折行：整句夹上连字符的话
    /// 哪里都不是该断的地方，排字的只好排满就断——英文断在词中间，中文把标点甩到行首。
    public static func wrappingAtParts(_ text: String) -> String {
        let parts = text.components(separatedBy: partSeparator)
        guard parts.count > 1 else { return text }
        return parts.map(unbroken).joined(separator: wrappingPartSeparator)
    }

    /// 整组朗读的名字。
    public let label: String
    /// 总是三行：画面、传输、声音。
    public let lines: [Line]
    public let footer: String
}

extension CastPresentation {
    /// 拿不到的那一项。是符号不是文案。
    public static let missingValue = "—"

    /// - Parameter stats: 刚订上、第一份还没来时为 nil：三行都是「—」。
    public func liveStatsLines(_ stats: LiveStats?) -> LiveStatsLines {
        let missing = [LiveStatsLines.Part(Self.missingValue)]
        let line = { (title: String, parts: [LiveStatsLines.Part]) in
            let value = parts.map(\.text).joined(separator: LiveStatsLines.partSeparator)
            return LiveStatsLines.Line(
                title: title, value: value,
                spoken: title + copy.spokenPause + copy.spoken(value), parts: parts)
        }
        return LiveStatsLines(
            label: copy.liveStats,
            lines: [
                line(copy.liveVideo, stats.map(videoLine) ?? missing),
                line(copy.liveTransport, stats.map(transportLine) ?? missing),
                line(copy.liveAudio, stats.map { audioLine($0.audio) } ?? missing),
            ],
            footer: copy.liveStatsFooter)
    }

    /// 码率和这一秒实际的帧数；尺寸那一行状态里已经有，不重复。还没谈成格式时「—」。
    private func videoLine(_ stats: LiveStats) -> [LiveStatsLines.Part] {
        guard stats.video.width != nil else { return [LiveStatsLines.Part(Self.missingValue)] }
        let fps = String(Int(stats.video.framesPerSecond.rounded()))
        return [
            LiveStatsLines.Part(Self.bitrateText(stats.video.bitsPerSecond)),
            LiveStatsLines.Part(copy.framesPerSecond(fps)),
        ]
    }

    /// 清队次数不放：投屏记录里已经是「画面滞后 · n 次」。
    ///
    /// 颜色：有帧没送到车机（丢帧大于 0）那一段标成要留意的；积压到了接收端清队线的一半也标（`backlogIsHigh`）。
    private func transportLine(_ stats: LiveStats) -> [LiveStatsLines.Part] {
        guard let transport = stats.transport else { return [LiveStatsLines.Part(Self.missingValue)] }
        var parts = [
            LiveStatsLines.Part(copy.liveSent(Self.grouped(transport.framesSent))),
            LiveStatsLines.Part(
                copy.liveDropped(Self.grouped(transport.framesDropped)),
                tone: transport.framesDropped > 0 ? .warning : .plain),
        ]
        let tone: LiveStatsLines.Tone = Self.backlogIsHigh(transport) ? .warning : .plain
        switch transport.backlog {
        case .milliseconds(let value)?:
            parts.append(LiveStatsLines.Part(copy.liveBacklogMilliseconds(value), tone: tone))
        case .bytes(let value)?:
            parts.append(
                LiveStatsLines.Part(
                    copy.liveBacklogKilobytes(Int((Double(value) / 1024).rounded(.up))), tone: tone))
        case nil: break
        }
        if let viewers = stats.viewers { parts.append(LiveStatsLines.Part(copy.liveViewers(viewers))) }
        return parts
    }

    /// 积压算不算高（标成要留意的）：到了接收端自己那条清队线的一半（`LiveStats.Transport.backlogClearsAt`：亿连是
    /// 队头一帧等满 500 毫秒，车机浏览器是没发出去的到 1 MiB）。线是各接收端的，有来历；「一半」是经验值，
    /// 没有量出来的依据——再往上就要清队、丢帧了，这时提醒一声。
    /// 接收端没给这条线、单位对不上的不标。
    static func backlogIsHigh(_ transport: LiveStats.Transport) -> Bool {
        switch (transport.backlog, transport.backlogClearsAt) {
        case (.milliseconds(let now)?, .milliseconds(let line)?), (.bytes(let now)?, .bytes(let line)?):
            return line > 0 && now * 2 >= line
        default:
            return false
        }
    }

    /// 在送、没在送时列出过声的每一路；不带声音、被车机别的音源占着时照详情里的说法。
    /// 只有一路时不写「第一路」（只有一路的时候这个叫法对看的人没有用），写成「48 kHz · 有声」；
    /// 两路以上各带各的名字，路和路之间用「 · 」隔开，所以一路之内用空格。
    ///
    /// 颜色：只有一路、这一秒有声时，「有声」那一段标成好的（画成绿的）。无声是平常的事，不标；两路以上时
    /// 一段里是「名字 采样率 有没有声」连着的，整段上色太重，不标。
    private func audioLine(_ audio: LiveStats.Audio) -> [LiveStatsLines.Part] {
        var parts = [LiveStatsLines.Part(copy.audioState(audio.state))]
        switch audio.state {
        case .playing, .idle:
            if let only = audio.lanes.first, audio.lanes.count == 1 {
                parts = [
                    LiveStatsLines.Part(copy.kilohertz(Self.kilohertz(only.sampleRate))),
                    only.flowing
                        ? LiveStatsLines.Part(copy.liveFlowing, tone: .good)
                        : LiveStatsLines.Part(copy.liveSilent),
                ]
            } else if !audio.lanes.isEmpty {
                parts = audio.lanes.map { lane in
                    let index = AudioFrame.Lane.allCases.firstIndex(of: lane.lane) ?? 0
                    let sound = lane.flowing ? copy.liveFlowing : copy.liveSilent
                    return LiveStatsLines.Part(
                        "\(copy.liveLane(index)) \(copy.kilohertz(Self.kilohertz(lane.sampleRate))) \(sound)")
                }
            }
        case .off, .displaced:
            break
        }
        switch audio.microphone {
        case .off?: parts.append(LiveStatsLines.Part(copy.liveMicrophoneOff))
        case .receiverHasNone?: parts.append(LiveStatsLines.Part(copy.liveMicrophoneNone))
        case .on(let sampleRate)?:
            parts.append(LiveStatsLines.Part(copy.liveMicrophone(Self.kilohertz(sampleRate))))
        case nil: break
        }
        return parts
    }

    /// 48000 → 48，44100 → 44.1。
    static func kilohertz(_ sampleRate: Int) -> String {
        sampleRate % 1000 == 0
            ? String(sampleRate / 1000) : String(format: "%.1f", Double(sampleRate) / 1000)
    }
}
