import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 播报这一类声音放完了，亿连的声音发送器替手机告诉车机（AudioStop）。
///
/// 车机为播报申请的是「短暂、可压低」的声音焦点：它一响，车机自己的收音机、音乐被压低；只有收到 AudioStop
/// 车机才放掉焦点、把音量还回去（测试台实测收到后约 54 毫秒还回去）。手机放完一句播报是把
/// 那一路整个拆掉的，到发送器这里只是不再来包——不替它发的话，导航报一句路，收音机就再也回不到原来的音量。
final class EasyConnPromptEndTests: XCTestCase {
    /// 记下发出去的每一块；可以卡住发送。
    private final class Wire: Transport, @unchecked Sendable {
        let incoming = AsyncStream<Data> { _ in }
        private let lock = NSLock()
        private var frames: [Data] = []
        private var stalled = false
        private var parked: [CheckedContinuation<Void, Never>] = []

        func send(_ data: Data) async throws {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let park = lock.withLock { () -> Bool in
                    if stalled { parked.append(continuation) }
                    return stalled
                }
                if !park { continuation.resume() }
            }
            lock.withLock { frames.append(data) }
        }
        func close() async { release() }

        func stall() { lock.withLock { stalled = true } }
        var parkedCount: Int { lock.withLock { parked.count } }
        func release() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                stalled = false
                defer { parked = [] }
                return parked
            }
            waiting.forEach { $0.resume() }
        }

        /// 发出去的东西念成一行一件：「开始 播报」「停 播报」「播报 7」（数据包，7 是载荷的第一个字节；
        /// 全是 0 的记「播报 静音」）。
        var story: [String] {
            var buffer = lock.withLock { frames.reduce(into: Data()) { $0.append($1) } }
            var out: [String] = []
            func name(_ type: EasyConnAudio.AudioType) -> String { type == .music ? "音乐" : "播报" }
            while let packet = try? EasyConnFraming.next(&buffer, business: true) {
                if packet.command == EasyConnAudio.startCommand,
                    let config = try? EasyConnAudio.parseStart(packet.body)
                {
                    out.append("开始 \(name(config.type))")
                } else if packet.command == EasyConnAudio.stopCommand {
                    out.append("停 \(EasyConnAudio.parseStop(packet.body).map(name) ?? "?")")
                } else if let type = EasyConnAudio.audioType(forDataCommand: packet.command) {
                    let silent = packet.body.allSatisfy { $0 == 0 }
                    out.append("\(name(type)) \(silent ? "静音" : "\(packet.body.first ?? 0)")")
                }
            }
            return out
        }
    }

    private struct Rig {
        let wire = Wire()
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let sender: AudioSender

        init(cushion: EasyConnAudioCushion? = nil, quietAfterSilence: TimeSpan? = nil) async {
            let clock = self.clock
            sender = AudioSender(
                notes: notes, cushion: cushion, quietAfterSilence: quietAfterSilence,
                now: { clock.now().nanos }, clock: clock)
            await sender.attach(wire)
        }

        /// 播报的一包：48 kHz 单声道 20 毫秒（真手机这一路就是这样的小包），内容全是 `mark`。
        func prompt(_ mark: UInt8) -> AudioFrame {
            AudioFrame(
                encoding: .pcm, payload: Data(repeating: mark, count: 1920), ptsNanos: 0, sampleRate: 48000,
                channels: 1, lane: .alternate)
        }

        func music(_ mark: UInt8) -> AudioFrame {
            AudioFrame(
                encoding: .pcm, payload: Data(repeating: mark, count: 4096), ptsNanos: 0, sampleRate: 44100,
                channels: 2)
        }

        func said(_ expected: [String], _ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let wire = self.wire
            do {
                try await waitUntil(what, timeoutSeconds: 5, file: file, line: line) {
                    wire.story == expected
                }
            } catch {
                XCTFail("\(what)：发出去的是 \(wire.story)", file: file, line: line)
                throw error
            }
        }

        /// 「放完了」的那只钟已经为最后一包挂上了：拨钟之前等它。
        ///
        /// 钟是每发出一包之后挂的（撤掉上一只、重挂一只），「包到了线上」比「钟挂上了」早一步。等到包就拨钟
        /// 的话，钟被拨走之后它才挂上，晚了拨走的那一段——之后等「满一秒：停」就等不到（快等模式下挤着跑撞到
        /// 过）。认的是从 `mark`（发这几包之前读的 `clock.scheduledCount`）起的第 `packets` 只，不是「钟上
        /// 有一只一秒的」：前一包挂的那只和它长得一样。
        func watching(
            since mark: Int, packets: Int = 1, _ what: String, file: StaticString = #filePath,
            line: UInt = #line
        ) async {
            let armed = await clock.newTimer(since: mark + packets - 1, lasting: AudioSender.promptEndsAfter)
            XCTAssertTrue(
                armed, "\(what)：「放完了」的钟没挂上；挂过 \(clock.scheduledCount - mark) 只，钟上 \(clock.pendingDelays)",
                file: file, line: line)
        }

        /// 等某个主题记够 `count` 笔。停止是先写到线上、后记那一笔的：等到「线上有了停止」就去核记录，会赶在
        /// 它记上之前（快等模式下挤着跑撞到过）。
        func noted(
            _ topic: String, _ count: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let notes = self.notes
            try await waitUntil("\(what)：\(topic) 记了 \(count) 笔", timeoutSeconds: 5, file: file, line: line) {
                notes.notes(about: topic).count >= count
            }
        }

        var endedNotes: [[String: String]] {
            notes.notes(about: "easyconn.audio.ended").map { note in
                Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
            }
        }
    }

    /// 一句播报的包来完了，之后一秒没有新的包：告诉车机这一种放完了。差一毫秒不到一秒时不发。
    func testAPromptThatHasBeenQuietForASecondIsReportedAsEnded() async throws {
        let rig = await Rig()
        let timers = rig.clock.scheduledCount
        for mark in 1...3 { await rig.sender.enqueue(rig.prompt(UInt8(mark))) }
        try await rig.said(["开始 播报", "播报 1", "播报 2", "播报 3"], "三包播报发出去了")
        await rig.watching(since: timers, packets: 3, "三包播报发出去了")

        rig.clock.advance(by: .milliseconds(999))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(rig.wire.story.last, "播报 3", "还不到一秒")
        rig.clock.advance(by: .milliseconds(1))
        try await rig.said(["开始 播报", "播报 1", "播报 2", "播报 3", "停 播报"], "满一秒：告诉车机放完了")
        try await rig.noted("easyconn.audio.ended", 1, "满一秒")
        XCTAssertEqual(rig.endedNotes, [["type": "tts", "n": "1"]])
        await rig.sender.close()
    }

    /// 包一直在来（每半秒一包，一句没放完）：不停。来完之后才停，只停一次。
    func testAPromptThatKeepsComingIsNotCutShort() async throws {
        let rig = await Rig()
        var expected = ["开始 播报"]
        for mark in 1...5 {
            let timers = rig.clock.scheduledCount
            await rig.sender.enqueue(rig.prompt(UInt8(mark)))
            expected.append("播报 \(mark)")
            try await rig.said(expected, "第 \(mark) 包发出去了")
            await rig.watching(since: timers, "第 \(mark) 包发出去了")
            rig.clock.advance(by: .milliseconds(500))
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(rig.wire.story, expected, "一直有包在来：没有停")
        rig.clock.advance(by: .milliseconds(500))
        try await rig.said(expected + ["停 播报"], "来完之后一秒：停")
        rig.clock.advance(by: .seconds(10))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(rig.wire.story, expected + ["停 播报"], "只停一次")
        await rig.sender.close()
    }

    /// 音乐不这样办：停多久都不替它发停止（车机对音乐的停止不放焦点，停了再声明只是白折腾播放器）。
    func testMusicIsNeverReportedAsEndedForBeingQuiet() async throws {
        let rig = await Rig()
        await rig.sender.enqueue(rig.music(1))
        try await rig.said(["开始 音乐", "音乐 1"], "一包音乐发出去了")
        rig.clock.advance(by: .seconds(60))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(rig.wire.story, ["开始 音乐", "音乐 1"])
        XCTAssertEqual(rig.clock.pendingCount, 0, "没有为音乐挂定时器")
        await rig.sender.close()
    }

    /// 放完之后下一句播报：播放器是重新声明的，照样先垫再放（垫 80 毫秒：48 kHz 单声道是 4 块 20 毫秒的静音）。
    func testTheNextPromptAfterAnEndIsDeclaredAgainAndCushionedAgain() async throws {
        let rig = await Rig(cushion: .standard)
        let padded = ["开始 播报"] + Array(repeating: "播报 静音", count: 4)
        var timers = rig.clock.scheduledCount
        await rig.sender.enqueue(rig.prompt(1))
        try await rig.said(padded + ["播报 1"], "第一句")
        await rig.watching(since: timers, "第一句")
        rig.clock.advance(by: .seconds(1))
        try await rig.said(padded + ["播报 1", "停 播报"], "第一句放完")

        rig.clock.advance(by: .seconds(30))
        timers = rig.clock.scheduledCount
        await rig.sender.enqueue(rig.prompt(2))
        try await rig.said(padded + ["播报 1", "停 播报"] + padded + ["播报 2"], "第二句重新声明、重新垫")
        await rig.watching(since: timers, "第二句")
        rig.clock.advance(by: .seconds(1))
        try await rig.said(
            padded + ["播报 1", "停 播报"] + padded + ["播报 2", "停 播报"], "第二句放完")
        try await rig.noted("easyconn.audio.ended", 2, "第二句放完")
        XCTAssertEqual(rig.endedNotes.map { $0["n"] }, ["1", "2"])
        // 收场时记一笔总数：垫过、估着断过、报过「放完了」各几次（那三样各自只记头几笔）。
        await rig.sender.stop()
        let totals = rig.notes.notes(about: "easyconn.audio.totals").map { note in
            Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
        }
        XCTAssertEqual(
            totals,
            [
                [
                    "type": "tts", "cushions": "2", "gaps": "0", "ended": "2", "dropped": "0", "packets": "2",
                    "zeros": "0", "faint": "0",
                ]
            ])
    }

    /// 「没声音时不发全零」开着（默认不开）、播报这一路说完之后接着来全是零的包（没有断包，所以「一秒没有
    /// 新的包」那条路轮不到）：全零满 2 秒就停发，告诉车机这一种放完了——只说一句；那只「一秒没有新的包」的
    /// 钟随之撤掉，之后不会再补一句。下一句播报来了照常重新声明。两条收播报的路不打架。
    func testWithQuietWhenSilentAPromptLaneThatGoesOnAsZerosIsStoppedOnce() async throws {
        let rig = await Rig(quietAfterSilence: .seconds(2))
        var timers = rig.clock.scheduledCount
        await rig.sender.enqueue(rig.prompt(1))
        var story = ["开始 播报", "播报 1"]
        try await rig.said(story, "一包播报发出去了")
        await rig.watching(since: timers, "一包播报发出去了")
        // 第 0.5、1.0、1.5、2.0 秒各来一包全零：全零还不满 2 秒，照发。
        for _ in 0..<4 {
            rig.clock.advance(by: .milliseconds(500))
            timers = rig.clock.scheduledCount
            await rig.sender.enqueue(rig.prompt(0))
            story.append("播报 静音")
            try await rig.said(story, "全零不满 2 秒的照发")
            await rig.watching(since: timers, "全零不满 2 秒的照发")
        }
        // 第 2.5 秒那一包到的时候全零满 2 秒：不发，停。
        rig.clock.advance(by: .milliseconds(500))
        await rig.sender.enqueue(rig.prompt(0))
        story.append("停 播报")
        try await rig.said(story, "全零满 2 秒：停发，告诉车机这一种放完了")
        try await rig.noted("easyconn.audio.quiet", 1, "全零满 2 秒")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.audio.quiet").map { $0["type"] }, ["tts"])
        XCTAssertEqual(rig.endedNotes, [], "不是「一秒没有新的包」那条路收的")
        XCTAssertEqual(rig.clock.pendingCount, 0, "那只钟撤掉了")
        rig.clock.advance(by: .seconds(5))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(rig.wire.story, story, "不会再补一句停")

        await rig.sender.enqueue(rig.prompt(7))
        try await rig.said(story + ["开始 播报", "播报 7"], "下一句播报照常重新声明")
        await rig.sender.close()
    }

    /// 到点的那一刻正好又来了一包（它还卡在发送里，「一秒没有新的包」的钟已经响了）：这一句没放完，
    /// 不能紧跟在这一包后面发停止。等这一包之后再静一秒才停。
    func testAPacketBeingSentWhenTheSecondRunsOutKeepsThePromptAlive() async throws {
        let rig = await Rig()
        var timers = rig.clock.scheduledCount
        await rig.sender.enqueue(rig.prompt(1))
        try await rig.said(["开始 播报", "播报 1"], "第一包发出去了")
        await rig.watching(since: timers, "第一包发出去了")
        rig.wire.stall()
        await rig.sender.enqueue(rig.prompt(2))
        let wire = rig.wire
        try await waitUntil("第二包卡在发送里", timeoutSeconds: 5) { wire.parkedCount == 1 }
        rig.clock.advance(by: .seconds(1))
        try await Task.sleep(nanoseconds: 20_000_000)
        timers = rig.clock.scheduledCount
        rig.wire.release()
        try await rig.said(["开始 播报", "播报 1", "播报 2"], "第二包发出去了")
        await rig.watching(since: timers, "第二包发出去了")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(rig.wire.story, ["开始 播报", "播报 1", "播报 2"], "没有紧跟着发停止")

        rig.clock.advance(by: .seconds(1))
        try await rig.said(["开始 播报", "播报 1", "播报 2", "停 播报"], "第二包之后静了一秒才停")
        await rig.sender.close()
    }

    /// 真的钟上，取消一个定时器和它到点可能擦肩而过：已经被新的一包取消掉的那个定时器照样响了。它不算数——
    /// 这之后又发过包，这一句没放完。
    func testATimerThatFiresAfterItWasCancelledByANewerPacketDoesNotEndThePrompt() async throws {
        let rig = await Rig()
        var timers = rig.clock.scheduledCount
        await rig.sender.enqueue(rig.prompt(1))
        try await rig.said(["开始 播报", "播报 1"], "第一包发出去了")
        await rig.watching(since: timers, "第一包发出去了")
        rig.clock.advance(by: .milliseconds(900))
        timers = rig.clock.scheduledCount
        await rig.sender.enqueue(rig.prompt(2))
        try await rig.said(["开始 播报", "播报 1", "播报 2"], "第二包发出去了")
        await rig.watching(since: timers, "第二包发出去了")
        // 第一包挂的那个定时器（已经取消了）照样响了。
        await rig.sender.wentQuiet(.tts, after: 1)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(rig.wire.story, ["开始 播报", "播报 1", "播报 2"], "没有停")
        rig.clock.advance(by: .seconds(1))
        try await rig.said(["开始 播报", "播报 1", "播报 2", "停 播报"], "第二包之后静了一秒才停")
        await rig.sender.close()
    }

    /// 上层叫停、换了业务通道、收尾之后，没有哪一种还等着「放完了」：钟再走也不会多发一个停止。
    func testNothingIsLeftWaitingAfterAPauseOrANewChannel() async throws {
        let rig = await Rig()
        let timers = rig.clock.scheduledCount
        await rig.sender.enqueue(rig.prompt(1))
        try await rig.said(["开始 播报", "播报 1"], "一包播报发出去了")
        await rig.watching(since: timers, "一包播报发出去了")
        await rig.sender.pause()
        try await rig.said(["开始 播报", "播报 1", "停 播报"], "叫停时发的那一个停止")
        XCTAssertEqual(rig.clock.pendingCount, 0, "叫停之后不再等")
        rig.clock.advance(by: .seconds(5))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(rig.wire.story, ["开始 播报", "播报 1", "停 播报"])

        await rig.sender.resume()
        await rig.sender.enqueue(rig.prompt(2))
        try await rig.said(["开始 播报", "播报 1", "停 播报", "开始 播报", "播报 2"], "恢复之后的一包")
        let fresh = Wire()
        await rig.sender.attach(fresh)
        XCTAssertEqual(rig.clock.pendingCount, 0, "换了业务通道，旧通道上的不再等")
        await rig.sender.close()
    }
}
