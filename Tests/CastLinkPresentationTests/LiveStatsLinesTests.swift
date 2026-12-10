import CastLinkAppCore
import CastLinkCore
import XCTest

@testable import CastLinkPresentation

/// 投着的时候预览下面固定三行实时数。
final class LiveStatsLinesTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)

    private func stats(
        width: Int? = 1904,
        transport: LiveStats.Transport? = LiveStats.Transport(
            framesSent: 1234, framesDropped: 0, queueClears: 2, backlog: .milliseconds(40)),
        audio: LiveStats.Audio = LiveStats.Audio(
            state: .playing,
            lanes: [
                LiveStats.AudioLane(
                    lane: .main, encoding: .pcm, sampleRate: 48000, channels: 2, flowing: true)
            ]),
        viewers: Int? = nil
    ) -> LiveStats {
        LiveStats(
            video: LiveStats.Video(
                bitsPerSecond: 3_240_000, framesPerSecond: 29.6, width: width, height: width.map { _ in 672 }),
            transport: transport, audio: audio, viewers: viewers)
    }

    func testThreeLinesWithWhatIsSentRightNow() {
        let lines = chinese.liveStatsLines(stats())
        XCTAssertEqual(lines.label, "实时状态")
        XCTAssertEqual(lines.lines.map(\.title), ["画面", "传输", "声音"])
        XCTAssertEqual(
            lines.lines.map(\.value), ["3.2 Mbps · 30 帧/秒", "已发送 1,234 帧 · 丢帧 0 · 积压 40 毫秒", "48 kHz · 有声"])
        XCTAssertEqual(
            lines.footer, "每秒更新。「丢帧」为未送达车机的帧数；「积压」为尚未发出的数据：毫秒表示最早一帧已等待的时间，KB 表示数据量。",
            "车机浏览器给的积压是字节，不是等了多久")
        XCTAssertFalse(lines.lines.map(\.value).joined().contains("1904"), "尺寸状态行里已经有")
        XCTAssertFalse(lines.lines.map(\.value).joined().contains("清"), "清队次数不放")
        XCTAssertEqual(lines.lines[0].spoken, "画面，3.2 兆比特每秒，30 帧每秒", "旁白里各项之间用逗号，单位写全")
        XCTAssertEqual(lines.lines[2].spoken, "声音，48 千赫，有声", "只有一路：不念「第一路」")
        let english = CastPresentation(copy: .english).liveStatsLines(stats())
        XCTAssertEqual(
            english.lines[1].spoken, "Sending, 1,234 frames sent, 0 dropped, 40 milliseconds queued")
        XCTAssertEqual(
            chinese.liveStatsLines(nil).lines[0].spoken, "画面，暂无", "拿不到的「—」不念成破折号")
    }

    /// 拿不到的写「—」，不写 0；行数不变。
    func testWhatIsNotKnownIsADashAndTheLinesStay() {
        XCTAssertEqual(chinese.liveStatsLines(nil).lines.map(\.value), ["—", "—", "—"], "刚订上、第一份还没来")
        let connecting = chinese.liveStatsLines(stats(width: nil, transport: nil))
        XCTAssertEqual(connecting.lines.count, 3)
        XCTAssertEqual(connecting.lines[0].value, "—", "还没谈成格式")
        XCTAssertEqual(connecting.lines[1].value, "—", "接收端说不出这些数")
    }

    func testTheBacklogInBytesAndTheBrowserViewers() {
        let browser = stats(
            transport: LiveStats.Transport(
                framesSent: 90, framesDropped: 3, queueClears: 0, backlog: .bytes(12_300)),
            viewers: 2)
        XCTAssertEqual(chinese.liveStatsLines(browser).lines[1].value, "已发送 90 帧 · 丢帧 3 · 积压 13 KB · 浏览器 2")
        let unknown = stats(transport: LiveStats.Transport(framesSent: 5, framesDropped: 0, queueClears: 0))
        XCTAssertEqual(chinese.liveStatsLines(unknown).lines[1].value, "已发送 5 帧 · 丢帧 0", "积压说不准就不写")
    }

    /// 只有一路时不写「第一路」：采样率和有没有声之间用「 · 」；后面照样接麦克风。
    func testASingleAudioLaneIsNotNamed() {
        let silent = LiveStats.AudioLane(
            lane: .main, encoding: .pcm, sampleRate: 48000, channels: 2, flowing: false)
        let one = stats(
            audio: LiveStats.Audio(state: .idle, lanes: [silent], microphone: .on(sampleRate: 16000)))
        XCTAssertEqual(chinese.liveStatsLines(one).lines[2].value, "48 kHz · 无声 · 麦克风 16 kHz")
        // 这一路不是头一种（比如只有提示音那一路出过声）也一样不带名字
        let other = LiveStats.AudioLane(
            lane: .alternate, encoding: .pcm, sampleRate: 44100, channels: 1, flowing: true)
        let alternate = stats(audio: LiveStats.Audio(state: .playing, lanes: [other]))
        XCTAssertEqual(chinese.liveStatsLines(alternate).lines[2].value, "44.1 kHz · 有声")
        XCTAssertFalse(chinese.liveStatsLines(alternate).lines[2].value.contains("路"))
    }

    /// 颜色层次（「有声」两个字是绿的）：只有一路、此刻有声 → 那一段是「好的」；
    /// 丢帧大于 0 → 那一段是「要留意的」；别的都是平常的字。各段拼起来和整句一字不差。
    func testWhichPartsAreToned() {
        typealias Tone = LiveStatsLines.Tone
        let normal = chinese.liveStatsLines(stats())
        XCTAssertEqual(normal.lines[2].parts.map(\.text), ["48 kHz", "有声"])
        XCTAssertEqual(normal.lines[2].parts.map(\.tone), [Tone.plain, .good])
        XCTAssertEqual(normal.lines[1].parts.map(\.tone), [Tone.plain, .plain, .plain], "丢帧 0：不标")
        XCTAssertEqual(normal.lines[0].parts.map(\.tone), [Tone.plain, .plain])

        let dropping = stats(
            transport: LiveStats.Transport(
                framesSent: 90, framesDropped: 3, queueClears: 0, backlog: .milliseconds(900)))
        let transport = chinese.liveStatsLines(dropping).lines[1]
        XCTAssertEqual(transport.parts.map(\.text), ["已发送 90 帧", "丢帧 3", "积压 900 毫秒"])
        XCTAssertEqual(transport.parts.map(\.tone), [Tone.plain, .warning, .plain], "接收端没给清队线：积压不标")

        let silent = LiveStats.AudioLane(
            lane: .main, encoding: .pcm, sampleRate: 48000, channels: 2, flowing: false)
        let quiet = chinese.liveStatsLines(stats(audio: LiveStats.Audio(state: .idle, lanes: [silent])))
        XCTAssertEqual(quiet.lines[2].parts.map(\.tone), [Tone.plain, .plain], "无声是平常的事，不标")

        let two = [
            LiveStats.AudioLane(lane: .main, encoding: .pcm, sampleRate: 44100, channels: 2, flowing: true),
            LiveStats.AudioLane(
                lane: .alternate, encoding: .pcm, sampleRate: 16000, channels: 1, flowing: true),
        ]
        let lanes = chinese.liveStatsLines(stats(audio: LiveStats.Audio(state: .playing, lanes: two)))
        XCTAssertEqual(lanes.lines[2].parts.map(\.tone), [Tone.plain, .plain], "两路以上不标")

        for lines in [normal, chinese.liveStatsLines(dropping), quiet, lanes, chinese.liveStatsLines(nil)] {
            for line in lines.lines {
                XCTAssertEqual(
                    line.parts.map(\.text).joined(separator: LiveStatsLines.partSeparator), line.value)
            }
        }
    }

    /// 积压到了接收端自己那条清队线的一半，那一段标成要留意的（再往上这一头就清队、丢帧了）；不到一半不标。
    /// 线是接收端给的：亿连是队头一帧等满的时限（毫秒），车机浏览器是没发出去的字节。没给线、单位对不上的不标——
    /// 界面里不另编一个数。
    func testTheBacklogIsTonedFromHalfOfTheSinksOwnClearingLine() {
        typealias Tone = LiveStatsLines.Tone
        let tone = { (backlog: SinkBacklog?, line: SinkBacklog?) -> Tone? in
            let transport = LiveStats.Transport(
                framesSent: 90, framesDropped: 0, queueClears: 0, backlog: backlog, backlogClearsAt: line)
            let parts = self.chinese.liveStatsLines(self.stats(transport: transport)).lines[1].parts
            return parts.first { $0.text.hasPrefix("积压") }?.tone
        }
        // 亿连：清队线 500 毫秒
        XCTAssertEqual(tone(.milliseconds(249), .milliseconds(500)), .plain)
        XCTAssertEqual(tone(.milliseconds(250), .milliseconds(500)), .warning, "正好一半：标")
        XCTAssertEqual(tone(.milliseconds(420), .milliseconds(500)), .warning)
        XCTAssertEqual(tone(.milliseconds(0), .milliseconds(500)), .plain)
        // 车机浏览器：高水位 1 MiB
        XCTAssertEqual(tone(.bytes(524_287), .bytes(1 << 20)), .plain)
        XCTAssertEqual(tone(.bytes(524_288), .bytes(1 << 20)), .warning)
        // 没给线、单位对不上、线是 0：不标
        XCTAssertEqual(tone(.milliseconds(5000), nil), .plain)
        XCTAssertEqual(tone(.milliseconds(5000), .bytes(1 << 20)), .plain)
        XCTAssertEqual(tone(.bytes(5 << 20), .milliseconds(500)), .plain)
        XCTAssertEqual(tone(.milliseconds(1), .milliseconds(0)), .plain)
        XCTAssertNil(tone(nil, .milliseconds(500)), "说不出积压：那一段就不在")

        // 标了颜色，字还是原来的字
        let high = LiveStats.Transport(
            framesSent: 90, framesDropped: 0, queueClears: 0, backlog: .milliseconds(420),
            backlogClearsAt: .milliseconds(500))
        XCTAssertEqual(
            chinese.liveStatsLines(stats(transport: high)).lines[1].value, "已发送 90 帧 · 丢帧 0 · 积压 420 毫秒")
    }

    /// 两路以上各带各的名字，先用中性的；不带声音、被车机占着时照详情里的说法；麦克风只在转着时说。
    /// 辅助字号下值放开到三行：断行只许落在两段之间（「·」后面），不落在一段里面。看上去的字不变。
    func testWrappedValuesBreakOnlyBetweenParts() {
        let noBreakSpace: Character = "\u{00A0}"
        let joiner: Character = "\u{2060}"
        let glue: Set<Character> = [noBreakSpace, joiner, " "]
        let shown = { (text: String) in
            String(text.filter { $0 != joiner }.map { $0 == noBreakSpace ? " " : $0 })
        }
        let all = [chinese, CastPresentation(copy: .english)].flatMap {
            $0.liveStatsLines(stats()).lines + $0.liveStatsLines(nil).lines
        }
        for line in all {
            let wrapped = line.parts.map { LiveStatsLines.unbroken($0.text) }
                .joined(separator: LiveStatsLines.wrappingPartSeparator)
            XCTAssertEqual(shown(wrapped), line.value, "给人看的字一个不多、一个不少")
            // 排字的能断行的地方，往宽里算：普通的空格后面，和挨着的两个字之间（中间没有连字符、不断行的空格）
            let characters = Array(wrapped)
            let breaks = characters.indices.dropLast().filter { index in
                characters[index] == " "
                    || (!glue.contains(characters[index]) && !glue.contains(characters[index + 1]))
            }
            XCTAssertEqual(breaks.count, line.parts.count - 1, "\(line.title)：两段之间各一处，段里没有")
            for index in breaks {
                XCTAssertEqual(characters[index], " ")
                XCTAssertEqual(index >= 1 ? characters[index - 1] : nil, "·", "「·」留在上一行的末尾")
                XCTAssertEqual(index >= 2 ? characters[index - 2] : nil, noBreakSpace)
            }
        }
        XCTAssertEqual(shown(LiveStatsLines.wrappingPartSeparator), LiveStatsLines.partSeparator)
        XCTAssertEqual(LiveStatsLines.unbroken(""), "")
        XCTAssertEqual(LiveStatsLines.unbroken("—"), "—")
        XCTAssertEqual(LiveStatsLines.unbroken("丢帧 0"), "丢\u{2060}帧\u{2060}\u{00A0}\u{2060}0")
        // 首页那一行的状态（辅助字号下放开行数时）：只在「·」后面断，「·」留在上一行；看上去的字不变
        let status = LiveStatsLines.wrappingAtParts("正在投屏 · 1904 × 672")
        XCTAssertEqual(
            status,
            LiveStatsLines.unbroken("正在投屏") + LiveStatsLines.wrappingPartSeparator
                + LiveStatsLines.unbroken("1904 × 672"))
        XCTAssertEqual(shown(status), "正在投屏 · 1904 × 672")
        XCTAssertEqual(status.filter { $0 == " " }.count, 1, "能断行的普通空格只有「·」后面那一个")
        // 没有「·」的整句话原样：照平常的规矩折行（夹上连字符的话英文会断在词中间）
        for sentence in ["未在投屏", "已连接车机热点，未发现车机", "On the car’s hotspot, car not found"] {
            XCTAssertEqual(LiveStatsLines.wrappingAtParts(sentence), sentence)
        }
    }

    func testEachAudioLaneAndTheMicrophone() {
        let lanes = [
            LiveStats.AudioLane(lane: .main, encoding: .pcm, sampleRate: 44100, channels: 2, flowing: true),
            LiveStats.AudioLane(
                lane: .alternate, encoding: .pcm, sampleRate: 16000, channels: 1, flowing: false),
        ]
        let two = stats(
            audio: LiveStats.Audio(state: .playing, lanes: lanes, microphone: .on(sampleRate: 16000)))
        XCTAssertEqual(
            chinese.liveStatsLines(two).lines[2].value, "第一路 44.1 kHz 有声 · 第二路 16 kHz 无声 · 麦克风 16 kHz")
        let quiet = stats(audio: LiveStats.Audio(state: .idle, lanes: [], microphone: .off))
        XCTAssertEqual(chinese.liveStatsLines(quiet).lines[2].value, "暂无声音 · 麦克风关闭")
        // 转车机麦克风的那一项开着、车机在握手里明说它没有麦克风：直说，不写成「关闭」。
        let none = stats(audio: LiveStats.Audio(state: .idle, lanes: [], microphone: .receiverHasNone))
        XCTAssertEqual(chinese.liveStatsLines(none).lines[2].value, "暂无声音 · 车机报告无麦克风")
        XCTAssertTrue(
            CastPresentation(copy: .english).liveStatsLines(none).lines[2].value.hasSuffix(
                "car reports no mic"))
        // 「投屏时传输声音」关着开的投：这一行说清这一遍声音没经投屏走（首页这一行中文不
        // 超过 17 个字）。
        let off = stats(audio: LiveStats.Audio(state: .off(.leftToPhone), lanes: []))
        let leftToPhone = chinese.liveStatsLines(off).lines[2].value
        XCTAssertEqual(leftToPhone, "未传输（声音由手机自行播放）")
        XCTAssertLessThanOrEqual(leftToPhone.count, 17)
        XCTAssertEqual(
            CastPresentation(copy: .english).liveStatsLines(off).lines[2].value,
            "Not sent (the phone plays its own audio)")
        // 这一遍本该带声音、手机却一路声音都没开：不写「暂无声音」。
        let withheld = stats(audio: LiveStats.Audio(state: .off(.phoneSendsNone), lanes: []))
        let sendsNone = chinese.liveStatsLines(withheld).lines[2].value
        XCTAssertEqual(sendsNone, "未传输（手机未向投屏提供声音）")
        XCTAssertLessThanOrEqual(sendsNone.count, 17)
        XCTAssertNotEqual(
            sendsNone, chinese.liveStatsLines(quiet).lines[2].value.components(separatedBy: " · ")[0])
        XCTAssertEqual(
            CastPresentation(copy: .english).liveStatsLines(withheld).lines[2].value,
            "Not sent (the phone provided no audio for casting)")
        let displaced = stats(audio: LiveStats.Audio(state: .displaced, lanes: lanes))
        XCTAssertEqual(chinese.liveStatsLines(displaced).lines[2].value, "车机正在播放其他音源")
    }

    /// 走 TCP，看不到网络丢包：不叫丢包、不叫延迟。
    func testNoPacketLossOrLatencyWords() {
        let english = CastPresentation(copy: .english).liveStatsLines(stats())
        XCTAssertEqual(
            english.lines.map(\.value),
            ["3.2 Mbps · 30 fps", "1,234 frames sent · 0 dropped · 40 ms queued", "48 kHz · playing"])
        for lines in [chinese.liveStatsLines(stats()), english] {
            let all = ([lines.footer] + lines.lines.map(\.value)).joined()
            for word in ["丢包", "延迟", "packet", "latency", "delay"] {
                XCTAssertFalse(all.lowercased().contains(word), word)
            }
        }
    }
}
