import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 亿连下行音频发送器：保序、首帧前发 AudioStart、非 PCM 丢弃、积压丢最旧、入队非阻塞。
final class AudioSenderTests: XCTestCase {

    /// 可编排传输：记录每次 send 的字节；可卡住发送直到 release（模拟慢链路）。
    ///
    /// 发出去的按 `send` 到的先后记，和真传输一样（真传输里先到的先上线）：两下写同时卡着、一起放行的时候，
    /// 记下的先后也是到的先后，不看哪一个任务先被叫醒。
    private final class ScriptedTransport: Transport, @unchecked Sendable {
        let incoming: AsyncStream<Data>
        private let lock = NSLock()
        private var arrived: [(data: Data, written: Bool)] = []
        private var stalled: Bool
        private var broken = false
        private var parked: [(index: Int, waiter: CheckedContinuation<Void, Never>)] = []

        init(stalled: Bool = false) {
            self.stalled = stalled
            self.incoming = AsyncStream { _ in }
        }

        func send(_ data: Data) async throws {
            if lock.withLock({ broken }) { throw TransportError.closed }
            var index = 0
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let park = lock.withLock { () -> Bool in
                    arrived.append((data, !stalled))
                    index = arrived.count - 1
                    if stalled { parked.append((index, c)) }
                    return stalled
                }
                if !park { c.resume() }
            }
            // 卡着的时候连接坏了：这一下没写成。
            if !lock.withLock({ arrived[index].written }) { throw TransportError.closed }
        }

        func release() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                stalled = false
                defer { parked = [] }
                for one in parked { arrived[one.index].written = true }
                return parked.map(\.waiter)
            }
            waiting.forEach { $0.resume() }
        }

        /// 只放行卡着的最早那一个，之后的照样卡住。
        func releaseOne() {
            let first = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                guard !parked.isEmpty else { return nil }
                let one = parked.removeFirst()
                arrived[one.index].written = true
                return one.waiter
            }
            first?.resume()
        }

        /// 从现在起卡住发送，直到 `release()`。
        func stall() { lock.withLock { stalled = true } }
        /// 从现在起连接坏了：`send` 抛错，卡着的那几下也抛错（没写成）。
        func breakNow() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                broken = true
                defer { parked = [] }
                return parked.map(\.waiter)
            }
            waiting.forEach { $0.resume() }
        }
        /// 卡着没发出去的有几个。
        var parkedCount: Int { lock.withLock { parked.count } }

        func close() async { release() }
        var sent: [Data] { lock.withLock { arrived.filter(\.written).map(\.data) } }
    }

    /// 发送器对上层说过的声音情况，按先后。
    private final class Outputs: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [SinkAudioOutput] = []
        func add(_ output: SinkAudioOutput) { lock.withLock { said.append(output) } }
        var all: [SinkAudioOutput] { lock.withLock { said } }
    }

    private func pcm(
        _ byte: UInt8, rate: Int = 48000, channels: Int = 2, lane: AudioFrame.Lane = .main
    ) -> AudioFrame {
        AudioFrame(
            encoding: .pcm, payload: Data([byte]), ptsNanos: 0, sampleRate: rate, channels: channels,
            lane: lane)
    }

    /// 把发出去的东西念成一行一件：「开始 音乐 48000/2」「停 音乐」「音乐 7」（数据包，7 是载荷的第一个字节）。
    private func story(_ frames: [Data]) -> [String] {
        func name(_ type: EasyConnAudio.AudioType) -> String {
            switch type {
            case .tts: return "播报"
            case .vr: return "语音"
            case .talkie: return "对讲"
            case .music: return "音乐"
            }
        }
        return packets(frames).map { packet in
            if packet.command == EasyConnAudio.startCommand,
                let config = try? EasyConnAudio.parseStart(packet.body)
            {
                return "开始 \(name(config.type)) \(config.sampleRate)/\(config.channel)"
            }
            if packet.command == EasyConnAudio.stopCommand {
                return "停 \(EasyConnAudio.parseStop(packet.body).map(name) ?? "?")"
            }
            if let type = EasyConnAudio.audioType(forDataCommand: packet.command) {
                return "\(name(type)) \(packet.body.first.map { String($0) } ?? "-")"
            }
            return "0x" + String(packet.command, radix: 16)
        }
    }

    /// 把 transport.sent 解析成 EC 业务包序列。
    private func packets(_ frames: [Data]) -> [EasyConnFraming.Packet] {
        var buffer = Data()
        for frame in frames { buffer.append(frame) }
        var out: [EasyConnFraming.Packet] = []
        while let packet = try? EasyConnFraming.next(&buffer, business: true) {
            out.append(packet)
        }
        return out
    }

    private func eventually(
        timeoutSeconds: Double = 10, _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while await !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }

    /// 首帧前发 AudioStart（带采样率/声道），随后按序发 AudioData。
    func testAudioStartThenOrderedData() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        for i in 0..<20 { await sender.enqueue(pcm(UInt8(i), rate: 44100, channels: 1)) }

        let ok = await eventually { transport.sent.count == 21 }  // 1 start + 20 data
        XCTAssertTrue(ok, "应发出 AudioStart + 20 帧，实际 \(transport.sent.count)")
        let packets = packets(transport.sent)
        XCTAssertEqual(packets.first?.command, EasyConnAudio.startCommand, "首包应为 AudioStart")
        let config = try EasyConnAudio.parseStart(packets[0].body)
        XCTAssertEqual(config.sampleRate, 44100)
        XCTAssertEqual(config.channel, 1)
        XCTAssertEqual(config.type, .music)
        XCTAssertEqual(
            config.format, EasyConnAudio.formatS16LE,
            "format 必须是枚举值 3(S16_LE)，不是位深 16——真车发 16 无声")
        for i in 0..<20 {
            XCTAssertEqual(packets[i + 1].command, EasyConnAudio.dataCommand(for: .music))
            XCTAssertEqual(packets[i + 1].body, Data([UInt8(i)]), "第 \(i) 帧应按序")
        }
        await sender.close()
    }

    /// 重连后重新宣告音频流：第二次 attach（新会话的业务通道）必须重发 AudioStart，
    /// 否则车机在新连接上没建混音队列、后续裸 PCM 会被丢或当噪声。
    func testReAttachResendsAudioStart() async throws {
        let first = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(first)
        await sender.enqueue(pcm(0x11, rate: 48000, channels: 2))
        let firstOK = await eventually { first.sent.count == 2 }  // AudioStart + 1 data
        XCTAssertTrue(firstOK)
        XCTAssertEqual(packets(first.sent).first?.command, EasyConnAudio.startCommand)

        // 重连：换到新传输（新会话的业务通道）。必须重新发 AudioStart。
        let second = ScriptedTransport()
        await sender.attach(second)
        await sender.enqueue(pcm(0x22, rate: 48000, channels: 2))
        let secondOK = await eventually { second.sent.count == 2 }
        XCTAssertTrue(secondOK, "重连后应在新通道上重发 AudioStart + 数据")
        let secondPackets = packets(second.sent)
        XCTAssertEqual(
            secondPackets.first?.command, EasyConnAudio.startCommand, "重连后首包仍是 AudioStart")
        XCTAssertEqual(secondPackets.last?.body, Data([0x22]), "重连后数据接着发")
        await sender.close()
    }

    /// 干净停止：声明过音频后 stop() 应先发 AudioStop（偶数请求号 0x200D0，body JSON {type}），
    /// 告诉车机停对应混音队列。没声明过则不发。
    func testStopSendsAudioStop() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(0x11))
        let started = await eventually { transport.sent.count == 2 }  // AudioStart + 1 data
        XCTAssertTrue(started)
        await sender.stop()
        let packets = packets(transport.sent)
        XCTAssertEqual(packets.last?.command, EasyConnAudio.stopCommand, "stop() 应发 AudioStop(0x200D0)")
        XCTAssertEqual(EasyConnAudio.stopCommand, 0x0002_00D0, "请求号是偶数，不是回包号 0x200D1")
        let stopType = try EasyConnAudio.parseStart(
            Data("{\"type\":4,\"sampleRate\":48000,\"channel\":2,\"format\":3}".utf8))
        XCTAssertEqual(stopType.type, .music)

        // 没声明过音频就 stop()：不发任何东西。
        let t2 = ScriptedTransport()
        let s2 = AudioSender()
        await s2.attach(t2)
        await s2.stop()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(t2.sent.isEmpty, "没发过音频时 stop() 不应发 AudioStop")
    }

    /// 非 PCM 帧被丢弃（亿连该路是裸 PCM，送压缩数据会被当 PCM 播成噪声）。
    func testNonPCMDropped() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(
            AudioFrame(
                encoding: .aac, payload: Data([1, 2, 3]), ptsNanos: 0, sampleRate: 48000,
                channels: 2))
        await sender.enqueue(pcm(0xAA))
        let ok = await eventually { transport.sent.count == 2 }  // start + 1 PCM（AAC 不算）
        XCTAssertTrue(ok)
        let packets = packets(transport.sent)
        XCTAssertEqual(packets.count, 2)
        XCTAssertEqual(packets[1].body, Data([0xAA]), "只应发出 PCM 帧")
        await sender.close()
    }

    /// 链路卡住时积压丢最旧：封住音频延迟，保留最新的 maxBacklog 帧，顺序不乱。
    func testBacklogDropsOldest() async throws {
        let transport = ScriptedTransport(stalled: true)
        let sender = AudioSender()
        await sender.attach(transport)
        // 先塞一帧让写任务卡在 AudioStart 发送上。
        await sender.enqueue(pcm(0))
        let stuck = await eventually { await sender.backlog == 0 }  // 首帧已被写任务取走
        XCTAssertTrue(stuck)

        // 再灌 maxBacklog + 30 帧：应只留最新 maxBacklog（最旧的被丢）。
        let extra = AudioSender.maxBacklog + 30
        for i in 0..<extra { await sender.enqueue(pcm(UInt8(truncatingIfNeeded: i))) }
        let backlog = await sender.backlog
        XCTAssertEqual(backlog, AudioSender.maxBacklog, "积压应被封在上限")

        transport.release()
        // 发完后：AudioStart + 首帧(0) + 保留的最新 maxBacklog 帧。
        let total = 2 + AudioSender.maxBacklog
        let drained = await eventually { transport.sent.count == total }
        XCTAssertTrue(drained, "应发出 \(total)，实际 \(transport.sent.count)")
        let packets = packets(transport.sent)
        // 保留的是最后 maxBacklog 帧，payload 连续递增、顺序不乱。
        let kept = packets.suffix(AudioSender.maxBacklog).map { Int($0.body.first ?? 0) }
        let firstKept = (extra - AudioSender.maxBacklog)
        let expected = (0..<AudioSender.maxBacklog).map {
            Int(UInt8(truncatingIfNeeded: firstKept + $0))
        }
        XCTAssertEqual(kept, expected, "保留的应是最新的、按序的那批")
        await sender.close()
    }

    /// 入队非阻塞：即便传输卡死，大量 enqueue 也能迅速返回（不把发帧循环拖住）。
    func testEnqueueIsNonBlockingUnderStall() async throws {
        let transport = ScriptedTransport(stalled: true)
        let sender = AudioSender()
        await sender.attach(transport)
        let start = Date()
        for i in 0..<5000 { await sender.enqueue(pcm(UInt8(truncatingIfNeeded: i))) }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.0, "5000 次入队应迅速返回，不随传输卡死而阻塞")
        transport.release()
        await sender.close()
    }

    // MARK: - 几路声音

    /// 两路声音穿插着来、格式不一样：各声明各的声音类型和格式，各用各的数据命令号——主声音走音乐，
    /// 另一路走导航播报。都按第一帧的格式当音乐发的话，另一路在车机上照错的采样率放，变调。
    func testEachLaneIsDeclaredAsItsOwnTypeWithItsOwnFormat() async throws {
        let (transport, notes) = (ScriptedTransport(), RecordingNotes())
        let sender = AudioSender(notes: notes)
        await sender.attach(transport)
        await sender.enqueue(pcm(1, rate: 48000, channels: 2, lane: .main))
        await sender.enqueue(pcm(2, rate: 24000, channels: 1, lane: .alternate))
        await sender.enqueue(pcm(3, rate: 48000, channels: 2, lane: .main))
        await sender.enqueue(pcm(4, rate: 24000, channels: 1, lane: .alternate))
        let ok = await eventually { transport.sent.count == 6 }
        XCTAssertTrue(ok, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(
            story(transport.sent),
            ["开始 音乐 48000/2", "音乐 1", "开始 播报 24000/1", "播报 2", "音乐 3", "播报 4"])
        XCTAssertEqual(
            notes.notes(about: "easyconn.audio.declared").map {
                "\($0["type"] ?? "") \($0["lane"] ?? "") \($0["sampleRate"] ?? "")/\($0["channels"] ?? "")"
            }, ["music main 48000/2", "tts alternate 24000/1"])
        await sender.close()
    }

    /// 高质量的那一路和主声音走的是同一种类型（音乐）：格式一样就是接着放，不重新声明。
    func testTheTwoMainLanesShareOneTypeWhenTheirFormatIsTheSame() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1, lane: .main))
        await sender.enqueue(pcm(2, lane: .mainHigh))
        await sender.enqueue(pcm(3, lane: .main))
        let ok = await eventually { transport.sent.count == 4 }
        XCTAssertTrue(ok, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(story(transport.sent), ["开始 音乐 48000/2", "音乐 1", "音乐 2", "音乐 3"])
        await sender.close()
    }

    /// 同一种类型上换了格式：新格式的帧先扣着，连着来够数才换——先停、再按新格式声明，扣着的几帧
    /// 一帧不少、照原来的次序接着发。不够数之前什么都不发。
    func testAFormatChangeOnTheSameTypeWaitsThenStopsAndDeclaresAgain() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1))
        await sender.enqueue(pcm(2))
        let playing = await eventually { transport.sent.count == 3 }
        XCTAssertTrue(playing)

        let needed = AudioSender.framesBeforeSwitching
        for index in 0..<(needed - 1) {
            await sender.enqueue(pcm(UInt8(10 + index), rate: 44100, channels: 2, lane: .mainHigh))
        }
        let held = await eventually { await sender.backlog == 0 }
        XCTAssertTrue(held)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.sent.count, 3, "还不够数：扣着，不停、不重新声明、不发")

        await sender.enqueue(pcm(UInt8(10 + needed - 1), rate: 44100, channels: 2, lane: .mainHigh))
        let switched = await eventually { transport.sent.count == 3 + 2 + needed }
        XCTAssertTrue(switched, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(
            Array(story(transport.sent).dropFirst(3)),
            ["停 音乐", "开始 音乐 44100/2"] + (0..<needed).map { "音乐 \(10 + $0)" })
        await sender.close()
    }

    /// 两路同时用同一种类型（格式不一样的帧夹着来）：留在正在用的格式上，另一路的丢掉，只记一笔。
    func testTwoLanesFightingOverOneTypeStayOnTheFormatInUse() async throws {
        let (transport, notes) = (ScriptedTransport(), RecordingNotes())
        let sender = AudioSender(notes: notes)
        await sender.attach(transport)
        for index in UInt8(0)..<12 {
            await sender.enqueue(pcm(index, rate: 48000, channels: 2, lane: .main))
            await sender.enqueue(pcm(100 + index, rate: 44100, channels: 2, lane: .mainHigh))
        }
        await sender.enqueue(pcm(12, rate: 48000, channels: 2, lane: .main))
        let ok = await eventually { transport.sent.count == 14 }
        XCTAssertTrue(ok, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(story(transport.sent), ["开始 音乐 48000/2"] + (0...12).map { "音乐 \($0)" })
        let skipped = notes.notes(about: "easyconn.audio.skipped")
        XCTAssertEqual(skipped.count, 1)
        XCTAssertEqual(skipped.first?["type"], "music")
        XCTAssertEqual(skipped.first?["lane"], "mainHigh")
        XCTAssertEqual(skipped.first?["sampleRate"], "44100")
        XCTAssertEqual(skipped.first?["playingSampleRate"], "48000")
        await sender.close()
    }

    /// 先不出声（上层要求）：声明过的每种类型各发一个 AudioStop；重新出声之后每种类型都重新声明。
    func testPausingStopsEveryDeclaredTypeAndResumingDeclaresThemAgain() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1, lane: .main))
        await sender.enqueue(pcm(2, rate: 24000, channels: 1, lane: .alternate))
        let playing = await eventually { transport.sent.count == 4 }
        XCTAssertTrue(playing)

        await sender.pause()
        XCTAssertEqual(Array(story(transport.sent).dropFirst(4)), ["停 播报", "停 音乐"])
        await sender.enqueue(pcm(3, lane: .main))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.sent.count, 6, "停着的时候来的帧不发")

        await sender.resume()
        await sender.enqueue(pcm(4, rate: 24000, channels: 1, lane: .alternate))
        await sender.enqueue(pcm(5, lane: .main))
        let again = await eventually { transport.sent.count == 10 }
        XCTAssertTrue(again, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(
            Array(story(transport.sent).dropFirst(6)), ["开始 播报 24000/1", "播报 4", "开始 音乐 48000/2", "音乐 5"])
        await sender.close()
    }

    /// 车机永久失去了声音焦点，之后触发恢复：每种类型都要重新声明（车机的播放器都停了）。
    func testAfterThePermanentLossOfFocusEveryTypeIsDeclaredAgain() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1, lane: .main))
        await sender.enqueue(pcm(2, rate: 24000, channels: 1, lane: .alternate))
        let playing = await eventually { transport.sent.count == 4 }
        XCTAssertTrue(playing)

        await sender.focusChanged(.lostPermanently)
        await sender.resume()
        await sender.enqueue(pcm(3, lane: .main))
        await sender.enqueue(pcm(4, rate: 24000, channels: 1, lane: .alternate))
        let again = await eventually { transport.sent.count == 8 }
        XCTAssertTrue(again, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(
            Array(story(transport.sent).dropFirst(4)), ["开始 音乐 48000/2", "音乐 3", "开始 播报 24000/1", "播报 4"])
        await sender.close()
    }

    /// 车机每报一次声音焦点变化记一笔：车机报的数、处理完之后先不出声的原因；一条会话里记到上限为止。
    func testEveryFocusChangeIsNotedUpToTheLimit() async throws {
        let notes = RecordingNotes()
        let sender = AudioSender(notes: notes)
        await sender.focusChanged(.lostTransiently)
        await sender.focusChanged(.lostPermanently)
        await sender.focusChanged(.gained)
        await sender.pause()
        await sender.focusChanged(.lostPermanently)
        let noted = notes.notes(about: "easyconn.audio.focus").map {
            "\($0["code"] ?? "") \($0["hold"] ?? "")"
        }
        XCTAssertEqual(noted, ["4147 none", "4145 displaced", "4144 none", "4145 paused"])
        for _ in 0..<(AudioSender.focusNoteLimit + 5) { await sender.focusChanged(.ducked) }
        XCTAssertEqual(notes.notes(about: "easyconn.audio.focus").count, AudioSender.focusNoteLimit)
        await sender.close()
    }

    // MARK: - 被车机别的音源占着的时候，播报发不发
    //
    // 车机报的「永久失去」说的是音乐那一种长期的声音焦点。播报是另一回事：车机为它申请的是「短暂、可压低」的
    // 焦点，响的时候把正在放的压低、放完就还。听着车机的收音机、用车载地图导航，播报本该照报——
    // 原来被占着的时候连播报一起不发。现在默认照发；构造时能关。

    /// 关着：被占着的时候音乐和播报都不发，和原来一样。
    func testWithPromptsHeldWhileDisplacedNothingIsSent() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender(promptsWhileDisplaced: false)
        await sender.attach(transport)
        await sender.enqueue(pcm(1, lane: .main))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        await sender.focusChanged(.lostPermanently)
        await sender.enqueue(pcm(2, lane: .main))
        await sender.enqueue(pcm(3, rate: 24000, channels: 1, lane: .alternate))
        // 再恢复、发一包音乐：它到了，说明前面那两包已经被处理过（丢了）。
        await sender.resume()
        await sender.enqueue(pcm(4, lane: .main))
        let resumed = await eventually { transport.sent.count == 4 }
        XCTAssertTrue(resumed, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(story(transport.sent), ["开始 音乐 48000/2", "音乐 1", "开始 音乐 48000/2", "音乐 4"])
        await sender.close()
    }

    /// 默认：被占着的时候播报照发（重新声明——车机那头各种声音的播放器都停了），音乐不发；对上层说的一直是
    /// 「被占」，不因为播报在响就变成「在出声」——音乐没回来。之后恢复，音乐重新声明。
    func testWhileDisplacedOnlyTheMusicIsHeld() async throws {
        let transport = ScriptedTransport()
        let outputs = Outputs()
        let sender = AudioSender(onOutputChange: { outputs.add($0) })
        await sender.attach(transport)
        await sender.enqueue(pcm(1, lane: .main))
        await sender.enqueue(pcm(2, rate: 24000, channels: 1, lane: .alternate))
        let playing = await eventually { transport.sent.count == 4 }
        XCTAssertTrue(playing)

        await sender.focusChanged(.lostPermanently)
        await sender.enqueue(pcm(3, lane: .main))
        await sender.enqueue(pcm(4, rate: 24000, channels: 1, lane: .alternate))
        await sender.enqueue(pcm(5, lane: .mainHigh))
        await sender.enqueue(pcm(6, rate: 24000, channels: 1, lane: .alternate))
        let prompts = await eventually { transport.sent.count == 7 }
        XCTAssertTrue(prompts, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(Array(story(transport.sent).dropFirst(4)), ["开始 播报 24000/1", "播报 4", "播报 6"])
        XCTAssertEqual(outputs.all, [.playing, .displaced], "播报在响，对上层说的还是被占")

        await sender.resume()
        await sender.enqueue(pcm(7, lane: .main))
        let music = await eventually { transport.sent.count == 9 }
        XCTAssertTrue(music, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(Array(story(transport.sent).dropFirst(7)), ["开始 音乐 48000/2", "音乐 7"])
        XCTAssertEqual(outputs.all, [.playing, .displaced, .idle, .playing])
        await sender.close()
    }

    /// 上层要求停着（用户关了「传声音」）：那是不要声音，播报也不发。
    func testAPauseStillHoldsEverything() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.pause()
        await sender.focusChanged(.lostPermanently)
        await sender.enqueue(pcm(1, rate: 24000, channels: 1, lane: .alternate))
        await sender.enqueue(pcm(2, lane: .main))
        await sender.resume()
        await sender.enqueue(pcm(3, rate: 24000, channels: 1, lane: .alternate))
        let resumed = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(resumed, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(story(transport.sent), ["开始 播报 24000/1", "播报 3"])
        await sender.close()
    }

    /// `displace()`（重连或继承被占态）与 `pause()` 的区别：音乐不发，但播报照发，且收到 `.gained` 后恢复出声；
    /// 已在 `pause()` 下时 `displace()` 不覆盖「上层不要声音」。
    func testDisplaceHoldsOnlyMusicAllowsPromptsAndRecoversOnGained() async throws {
        let transport = ScriptedTransport()
        let outputs = Outputs()
        let sender = AudioSender(onOutputChange: { outputs.add($0) })
        await sender.attach(transport)
        await sender.displace()
        await sender.enqueue(pcm(1, lane: .main))
        await sender.enqueue(pcm(2, rate: 24000, channels: 1, lane: .alternate))
        let promptSent = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(promptSent, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(story(transport.sent), ["开始 播报 24000/1", "播报 2"])
        XCTAssertEqual(outputs.all, [.displaced])

        await sender.focusChanged(.gained)
        await sender.enqueue(pcm(3, lane: .main))
        let musicSent = await eventually { transport.sent.count == 4 }
        XCTAssertTrue(musicSent, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(Array(story(transport.sent).dropFirst(2)), ["开始 音乐 48000/2", "音乐 3"])
        XCTAssertEqual(outputs.all, [.displaced, .idle, .playing])

        // 已彻底暂停时再调 displace 不改变暂停态（播报也不发）。
        await sender.pause()
        await sender.displace()
        await sender.enqueue(pcm(4, rate: 24000, channels: 1, lane: .alternate))
        await sender.resume()
        await sender.enqueue(pcm(5, rate: 24000, channels: 1, lane: .alternate))
        let afterResume = await eventually { transport.sent.count == 8 }
        XCTAssertTrue(afterResume, "发出去的是 \(story(transport.sent))")
        XCTAssertFalse(story(transport.sent).contains("播报 4"), "暂停期间播报不得发出")
        await sender.close()
    }

    /// 只有声道数不一样也是换了格式：一样要先停、再按新的声明。
    func testADifferentChannelCountAloneIsAFormatChange() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1, rate: 48000, channels: 2))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        let needed = AudioSender.framesBeforeSwitching
        for index in 0..<needed {
            await sender.enqueue(pcm(UInt8(10 + index), rate: 48000, channels: 1, lane: .mainHigh))
        }
        let switched = await eventually { transport.sent.count == 2 + 2 + needed }
        XCTAssertTrue(switched, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(
            Array(story(transport.sent).dropFirst(2)),
            ["停 音乐", "开始 音乐 48000/1"] + (0..<needed).map { "音乐 \(10 + $0)" })
        await sender.close()
    }

    /// 扣着另一种格式的帧、还不够数的时候，来的又是第三种格式：从它重新数。扣着的那几帧不能算进去——
    /// 算进去的话它们会被当成第三种格式发出去。
    func testAThirdFormatStartsTheCountOver() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1, rate: 48000, channels: 2))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        let needed = AudioSender.framesBeforeSwitching
        for index in 0..<(needed - 1) {
            await sender.enqueue(pcm(UInt8(10 + index), rate: 44100, channels: 2, lane: .mainHigh))
        }
        for index in 0..<(needed - 1) {
            await sender.enqueue(pcm(UInt8(20 + index), rate: 32000, channels: 2, lane: .mainHigh))
        }
        let taken = await eventually { await sender.backlog == 0 }
        XCTAssertTrue(taken)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.sent.count, 2, "两种都还不够数：什么都没换")

        await sender.enqueue(pcm(UInt8(20 + needed - 1), rate: 32000, channels: 2, lane: .mainHigh))
        let switched = await eventually { transport.sent.count == 2 + 2 + needed }
        XCTAssertTrue(switched, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(
            Array(story(transport.sent).dropFirst(2)),
            ["停 音乐", "开始 音乐 32000/2"] + (0..<needed).map { "音乐 \(20 + $0)" },
            "换到第三种格式，发的只有第三种格式的那几帧")
        await sender.close()
    }

    /// 换格式换到一半（AudioStop 卡在慢链路上还没发出去）换了一条业务通道：旧通道上的那个写任务醒来之后
    /// 不再声明，也不碰新通道的账——新通道上这种类型的第一帧之前照样先声明。
    ///
    /// 少了这一步的话：旧任务醒来记一笔「音乐已经按新格式声明过了」，新通道上的帧正好是这个格式，
    /// 直接当数据发——车机在新连接上没有播放器接它。
    func testAFormatSwitchCutShortByANewConnectionDoesNotLeakIntoIt() async throws {
        let first = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(first)
        await sender.enqueue(pcm(1, rate: 48000, channels: 2))
        let playing = await eventually { first.sent.count == 2 }
        XCTAssertTrue(playing)

        first.stall()
        let needed = AudioSender.framesBeforeSwitching
        for index in 0..<needed {
            await sender.enqueue(pcm(UInt8(10 + index), rate: 44100, channels: 2, lane: .mainHigh))
        }
        let stopping = await eventually { first.parkedCount == 1 }
        XCTAssertTrue(stopping, "旧通道上的 AudioStop 卡着")

        let second = ScriptedTransport()
        await sender.attach(second)
        first.release()
        let stopped = await eventually { first.sent.count == 3 }
        XCTAssertTrue(stopped, "卡着的 AudioStop 发出去了")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(story(first.sent).last, "停 音乐", "旧通道上不再声明、不再发数据")

        await sender.enqueue(pcm(20, rate: 44100, channels: 2, lane: .mainHigh))
        let resumed = await eventually { second.sent.count == 2 }
        XCTAssertTrue(resumed, "新通道上发出去的是 \(story(second.sent))")
        XCTAssertEqual(story(second.sent), ["开始 音乐 44100/2", "音乐 20"])
        await sender.close()
    }

    // MARK: - 停的时候手上还有一下没写完

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// 连接要留着晚点关的那种停法（不告诉车机）：写任务手上那一下写完或者放手了才返回——返回之后这条业务
    /// 通道上不再有它写的东西。先返回的话，会话把连接交出去留着的时候，上面还有一下正在写。
    func testStoppingWithoutTellingTheCarReturnsOnlyOnceTheWriteInFlightIsOver() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        transport.stall()
        await sender.enqueue(pcm(2))
        await sender.enqueue(pcm(3))
        let writing = await eventually { transport.parkedCount == 1 }
        XCTAssertTrue(writing, "第 2 包卡在写上")

        let stopped = Flag()
        let stopping = Task {
            await sender.stop(tellingTheCar: false)
            stopped.set()
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(stopped.isSet, "手上那一下还没完：先不返回")
        transport.release()
        await stopping.value
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(story(transport.sent), ["开始 音乐 48000/2", "音乐 1", "音乐 2"], "没有停止，也没有第 3 包")
    }

    /// 平常的停法（告诉车机）：手上那一下写完，再发停止，之后什么都不写。先发停止的话，排在后面的包会
    /// 跟在停止后面到车机。
    func testStoppingTellsTheCarAfterTheWriteInFlightAndWritesNothingMore() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        transport.stall()
        await sender.enqueue(pcm(2))
        await sender.enqueue(pcm(3))
        let writing = await eventually { transport.parkedCount == 1 }
        XCTAssertTrue(writing, "第 2 包卡在写上")

        let stopping = Task { await sender.stop() }
        try await Task.sleep(nanoseconds: 30_000_000)
        transport.releaseOne()
        let written = await eventually { transport.sent.count == 3 }
        XCTAssertTrue(written, "第 2 包写完了")
        try await Task.sleep(nanoseconds: 30_000_000)
        transport.release()
        await stopping.value
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(story(transport.sent), ["开始 音乐 48000/2", "音乐 1", "音乐 2", "停 音乐"])
    }

    /// 两遍停同时在跑（会话的收尾可以重复调）：车机只收到一次停止。
    func testTwoStopsAtOnceTellTheCarOnce() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        transport.stall()
        let first = Task { await sender.stop() }
        let telling = await eventually { transport.parkedCount == 1 }
        XCTAssertTrue(telling, "头一遍的停止卡在写上")
        let second = Task { await sender.stop() }
        try await Task.sleep(nanoseconds: 30_000_000)
        transport.release()
        await first.value
        await second.value
        XCTAssertEqual(story(transport.sent), ["开始 音乐 48000/2", "音乐 1", "停 音乐"])
    }

    /// 一包播报正在写的时候停了：写完之后不再挂「放完了」的定时器（挂了也没有人撤）。
    func testAPromptPacketInFlightWhenTheSenderStopsLeavesNoTimerBehind() async throws {
        let clock = VirtualClock()
        let transport = ScriptedTransport()
        let sender = AudioSender(clock: clock)
        await sender.attach(transport)
        await sender.enqueue(pcm(1, lane: .alternate))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        transport.stall()
        await sender.enqueue(pcm(2, lane: .alternate))
        let writing = await eventually { transport.parkedCount == 1 }
        XCTAssertTrue(writing, "第 2 包卡在写上")

        let stopping = Task { await sender.stop(tellingTheCar: false) }
        try await Task.sleep(nanoseconds: 30_000_000)
        transport.release()
        await stopping.value
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(clock.pendingCount, 0, "钟上没有留下定时器")
    }

    /// 同上，停法换成「先不出声」（`pause`）：那一包写完之后也不挂定时器。
    func testAPromptPacketInFlightWhenPausedLeavesNoTimerBehind() async throws {
        let clock = VirtualClock()
        let transport = ScriptedTransport()
        let sender = AudioSender(clock: clock)
        await sender.attach(transport)
        await sender.enqueue(pcm(1, lane: .alternate))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        transport.stall()
        await sender.enqueue(pcm(2, lane: .alternate))
        let writing = await eventually { transport.parkedCount == 1 }
        XCTAssertTrue(writing, "第 2 包卡在写上")

        let pausing = Task { await sender.pause() }
        try await Task.sleep(nanoseconds: 30_000_000)
        transport.release()
        await pausing.value
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(story(transport.sent).last, "停 播报")
        XCTAssertEqual(clock.pendingCount, 0, "钟上没有留下定时器")
        await sender.close()
    }

    // MARK: - 「先不出声」的停止由写任务发

    /// 一包正在写的时候叫停：停止不和它并着写（并着写的话哪一个先上线传输不保证），等它写完才去写；
    /// 停止发完了 `pause` 才返回。
    func testPausingTellsTheCarOnlyAfterTheWriteInFlight() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        transport.stall()
        await sender.enqueue(pcm(2))
        let writing = await eventually { transport.parkedCount == 1 }
        XCTAssertTrue(writing, "第 2 包卡在写上")

        let paused = Flag()
        let pausing = Task {
            await sender.pause()
            paused.set()
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(transport.parkedCount, 1, "停止没有和正在写的那一包并着写")
        transport.releaseOne()
        let stopping = await eventually { transport.sent.count == 3 && transport.parkedCount == 1 }
        XCTAssertTrue(stopping, "第 2 包写完了，停止才去写")
        XCTAssertFalse(paused.isSet, "停止还没发完：先不返回")
        transport.release()
        await pausing.value
        XCTAssertEqual(story(transport.sent), ["开始 音乐 48000/2", "音乐 1", "音乐 2", "停 音乐"])
        await sender.close()
    }

    /// 叫停之后马上又要出声：停止在前，新的声明和数据在后。
    func testAResumeRightAfterAPauseStillStopsBeforeDeclaringAgain() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        transport.stall()
        await sender.enqueue(pcm(2))
        let writing = await eventually { transport.parkedCount == 1 }
        XCTAssertTrue(writing, "第 2 包卡在写上")

        let pausing = Task { await sender.pause() }
        try await Task.sleep(nanoseconds: 30_000_000)
        await sender.resume()
        await sender.enqueue(pcm(3))
        transport.release()
        await pausing.value
        let again = await eventually { transport.sent.count == 6 }
        XCTAssertTrue(again, "发出去的是 \(story(transport.sent))")
        XCTAssertEqual(
            story(transport.sent),
            ["开始 音乐 48000/2", "音乐 1", "音乐 2", "停 音乐", "开始 音乐 48000/2", "音乐 3"])
        await sender.close()
    }

    /// 业务通道坏了、写任务自己退了：之后叫停不等（没有人会来发那个停止了）。
    func testPausingDoesNotWaitOnceTheChannelIsBroken() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        transport.breakNow()
        await sender.enqueue(pcm(2))
        try await Task.sleep(nanoseconds: 30_000_000)
        try await withTimeout("通道坏了：叫停马上返回", seconds: 5) { await sender.pause() }
        await sender.close()
    }

    /// 叫停正等着写任务（它手上那一下卡着），通道在这时坏了、写任务退了：叫停放行。
    func testAPauseWaitingForTheWriterIsLetGoWhenTheChannelBreaks() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        transport.stall()
        await sender.enqueue(pcm(2))
        let writing = await eventually { transport.parkedCount == 1 }
        XCTAssertTrue(writing, "第 2 包卡在写上")

        let pausing = Task { await sender.pause() }
        try await Task.sleep(nanoseconds: 30_000_000)
        transport.breakNow()
        try await withTimeout("写任务退了：叫停放行", seconds: 5) { await pausing.value }
        XCTAssertEqual(story(transport.sent), ["开始 音乐 48000/2", "音乐 1"], "第 2 包没写成，停止也没有人发")
        await sender.close()
    }

    /// 叫停正等着写任务的时候换了一条业务通道：叫停放行；欠着的那个停止是旧通道上的，新通道上不发。
    func testAPauseWaitingForTheWriterIsLetGoWhenTheChannelIsReplaced() async throws {
        let first = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(first)
        await sender.enqueue(pcm(1))
        let playing = await eventually { first.sent.count == 2 }
        XCTAssertTrue(playing)
        first.stall()
        await sender.enqueue(pcm(2))
        let writing = await eventually { first.parkedCount == 1 }
        XCTAssertTrue(writing, "第 2 包卡在写上")

        let pausing = Task { await sender.pause() }
        try await Task.sleep(nanoseconds: 30_000_000)
        let second = ScriptedTransport()
        await sender.attach(second)
        try await withTimeout("换了业务通道：叫停放行", seconds: 5) { await pausing.value }
        first.release()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(story(first.sent), ["开始 音乐 48000/2", "音乐 1", "音乐 2"], "旧通道上没有再发停止")
        XCTAssertEqual(story(second.sent), [], "新通道上没有那个停止")
        await sender.close()
    }

    /// 叫停正等着写任务的时候收尾了：叫停放行；那个还没发的停止由收尾发，只发一次。
    func testAStopWhileAPauseIsWaitingLetsItGoAndTellsTheCarOnce() async throws {
        let transport = ScriptedTransport()
        let sender = AudioSender()
        await sender.attach(transport)
        await sender.enqueue(pcm(1))
        let playing = await eventually { transport.sent.count == 2 }
        XCTAssertTrue(playing)
        transport.stall()
        await sender.enqueue(pcm(2))
        let writing = await eventually { transport.parkedCount == 1 }
        XCTAssertTrue(writing, "第 2 包卡在写上")

        let pausing = Task { await sender.pause() }
        try await Task.sleep(nanoseconds: 30_000_000)
        let stopping = Task { await sender.stop() }
        try await withTimeout("收尾了：叫停放行", seconds: 5) { await pausing.value }
        transport.release()
        await stopping.value
        XCTAssertEqual(story(transport.sent), ["开始 音乐 48000/2", "音乐 1", "音乐 2", "停 音乐"])
    }
}
