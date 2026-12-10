import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 亿连的声音发送器在每种声音起播之前先垫一小段静音（`AudioSender` 的 `cushion`）。
///
/// 车机的播放器收到就放、按实时放、缓冲很小。真手机的媒体声音 0.4 秒一批、一批 17 包一起到：上一批刚好
/// 放完下一批才到，晚到几毫秒就断几毫秒（真接收端上三遍真机投屏断音 2.7%–4.8%）。垫的那一段一直压在
/// 车机的队列里，下一批晚到这么久以内都不断。
final class EasyConnAudioCushionTests: XCTestCase {
    /// 记下发出去的每一块。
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
        func close() async {}

        /// 链路卡住：之后的写都停在半路，直到 `release()`。
        func stall() { lock.withLock { stalled = true } }
        /// 停在半路的写有几个。
        var waiting: Int { lock.withLock { parked.count } }
        func release() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                stalled = false
                defer { parked = [] }
                return parked
            }
            waiting.forEach { $0.resume() }
        }

        /// 发出去的业务包，按先后。
        var packets: [EasyConnFraming.Packet] {
            var buffer = lock.withLock { frames.reduce(into: Data()) { $0.append($1) } }
            var out: [EasyConnFraming.Packet] = []
            while let packet = try? EasyConnFraming.next(&buffer, business: true) { out.append(packet) }
            return out
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var nanos: Int64 = 0
        var now: Int64 { lock.withLock { nanos } }
        func set(millis: Int64) { lock.withLock { nanos = millis * 1_000_000 } }
    }

    private struct Rig {
        let wire = Wire()
        let clock = Clock()
        let notes = RecordingNotes()
        let sender: AudioSender

        /// - Parameter cushion: 不给就是音乐 250 毫秒、播报 80 毫秒、起播不另外多垫——看「垫不垫、垫几次」的那些
        ///   用例用它，数好算；产品的默认值起播那一次垫得更多，见最后一组。
        /// - Parameter quietAfterSilence: 一路声音连着这么久全是零就不再发（产品默认不开）；不给就是照发。
        init(
            cushion: EasyConnAudioCushion = EasyConnAudioCushion(
                music: .milliseconds(250), prompts: .milliseconds(80)),
            quietAfterSilence: TimeSpan? = nil
        ) async {
            let clock = self.clock
            sender = AudioSender(
                notes: notes, cushion: cushion, quietAfterSilence: quietAfterSilence, now: { clock.now })
            await sender.attach(wire)
        }

        /// 发出去过几句某个命令（声明、停止）。
        func sentCommands(_ command: UInt32) -> Int { wire.packets.filter { $0.command == command }.count }

        /// 真手机媒体声音的一包：44.1 kHz 立体声 1024 帧，4096 字节，内容全是 `mark`。
        func mediaPacket(_ mark: UInt8) -> AudioFrame {
            AudioFrame(
                encoding: .pcm, payload: Data(repeating: mark, count: 4096), ptsNanos: 0, sampleRate: 44100,
                channels: 2)
        }

        /// 一批 17 包（0.395 秒的声音）一起到。
        func batch(_ mark: UInt8) async {
            for _ in 0..<17 { await sender.enqueue(mediaPacket(mark)) }
        }

        /// 等发出去这么多个数据包（声明、停止不算）。
        func sent(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
            let wire = self.wire
            try await waitUntil("发出 \(count) 个数据包", timeoutSeconds: 10, file: file, line: line) {
                Self.data(wire.packets).count >= count
            }
        }

        static func data(_ packets: [EasyConnFraming.Packet]) -> [EasyConnFraming.Packet] {
            packets.filter { EasyConnAudio.audioType(forDataCommand: $0.command) != nil }
        }

        /// 发出去的数据包念成一串：静音的记「静 字节数」，别的记「声 第一个字节」，按先后；连着的同一种合并计数。
        var story: [String] {
            var out: [(String, Int)] = []
            for packet in Self.data(wire.packets) {
                let kind =
                    EasyConnAudio.audioType(forDataCommand: packet.command) == .tts ? "播报" : "音乐"
                let silent = packet.body.allSatisfy { $0 == 0 }
                let what = silent ? "\(kind)静音" : "\(kind)\(packet.body.first ?? 0)"
                if let last = out.last, last.0 == what, !silent {
                    out[out.count - 1].1 += 1
                } else if let last = out.last, last.0 == what, silent {
                    out[out.count - 1].1 += packet.body.count
                } else {
                    out.append((what, silent ? packet.body.count : 1))
                }
            }
            return out.map { "\($0.0)×\($0.1)" }
        }

        var cushionNotes: [[String: String]] {
            notes.notes(about: "easyconn.audio.cushion").map { note in
                Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
            }
        }
    }

    /// 一种声音的头一包之前先发 250 毫秒静音：格式照这一包的（44.1 kHz 立体声是 44100 字节），切成不比
    /// 这一包大的几块，排在声明之后、这一包之前。
    func testBeforeTheFirstPacketOfAKindACushionOfSilenceIsSent() async throws {
        let rig = await Rig()
        await rig.sender.enqueue(rig.mediaPacket(7))
        try await rig.sent(12)

        let packets = rig.wire.packets
        XCTAssertEqual(packets.first?.command, EasyConnAudio.startCommand, "先声明")
        let data = Rig.data(packets)
        XCTAssertEqual(data.map(\.body.count), Array(repeating: 4096, count: 10) + [3140, 4096])
        XCTAssertEqual(rig.story, ["音乐静音×44100", "音乐7×1"])
        XCTAssertEqual(rig.cushionNotes, [["type": "music", "ms": "250", "n": "1", "ranDryMs": "-"]])
        await rig.sender.close()
    }

    /// 成批来的声音，下一批晚到得比垫的那一段短：不再垫。一批是 0.395 秒的声音，这里下一批隔 0.6 秒才到
    /// （晚了 205 毫秒），再下一批又按时到。
    func testBatchesThatComeLateByLessThanTheCushionGetNoMoreSilence() async throws {
        let rig = await Rig()
        await rig.batch(1)
        try await rig.sent(11 + 17)
        rig.clock.set(millis: 600)
        await rig.batch(2)
        try await rig.sent(11 + 34)
        rig.clock.set(millis: 995)
        await rig.batch(3)
        try await rig.sent(11 + 51)

        XCTAssertEqual(rig.story, ["音乐静音×44100", "音乐1×17", "音乐2×17", "音乐3×17"])
        XCTAssertEqual(rig.cushionNotes.count, 1)
        await rig.sender.close()
    }

    /// 下一批晚到得比垫的那一段还久（这里晚 300 毫秒）：车机那头断了 50 毫秒。断完它接着放，进度从此整体晚了
    /// 300 毫秒——再下一批只要不比这一批更晚就赶得上。所以不再垫（垫了只是把这一下断音拉长），记一笔。
    /// 过了好一阵（两秒开外）又有一批晚得更多一点：同样只记不垫。
    func testABatchLaterThanTheCushionIsNotedAndNotPaddedAgain() async throws {
        let rig = await Rig()
        await rig.batch(1)
        try await rig.sent(11 + 17)
        // 到 0.645 秒正好放完（0.25 秒静音 + 0.395 秒声音，按整帧算差不到一毫秒）；0.695 秒才来下一批。
        rig.clock.set(millis: 695)
        await rig.batch(2)
        try await rig.sent(11 + 34)
        // 之后五批都按原来的节拍来（比车机放完上一批的时刻早）：接得上。
        for (index, millis) in [800, 1100, 1500, 1900, 2300].enumerated() {
            rig.clock.set(millis: Int64(millis))
            await rig.batch(UInt8(3 + index))
            try await rig.sent(11 + 17 * (3 + index))
        }
        // 车机这时要到 3.063 秒才放完；下一批 3.072 秒才到：又断 8 毫秒多。离上一次断已经两秒多，同样只记不垫。
        rig.clock.set(millis: 3072)
        await rig.batch(8)
        try await rig.sent(11 + 17 * 8)

        XCTAssertEqual(rig.story, ["音乐静音×44100"] + (1...8).map { "音乐\($0)×17" })
        XCTAssertEqual(rig.cushionNotes.count, 1, "只在起播时垫过一次")
        let gaps = rig.notes.notes(about: "easyconn.audio.gap").map { note in
            Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
        }
        XCTAssertEqual(
            gaps, [["type": "music", "ms": "50", "n": "1"], ["type": "music", "ms": "8", "n": "2"]])
        await rig.sender.close()
    }

    /// 断过一次之后没多久又断：余量并没有自己回来——上一次不是「同一个节拍上来晚了」，是这一路停了一下重新
    /// 起的（切歌、很短的暂停），节拍从头算，车机里一点余量都没有。第二次断的时候垫；之后的几批晚几十毫秒
    /// 都不再断。
    func testASecondBreakSoonAfterTheFirstMeansTheCushionIsGoneAndItIsLaidAgain() async throws {
        let rig = await Rig()
        await rig.batch(1)
        try await rig.sent(11 + 17)
        // 停了一下：0.645 秒放完，0.845 秒才来下一批（空了 200 毫秒，比垫的 250 短）——只记不垫。
        rig.clock.set(millis: 845)
        await rig.batch(2)
        try await rig.sent(11 + 34)
        // 新的节拍从 0.845 秒算：下一批该在 1.240 秒到，1.250 秒才到。又断了 10 毫秒：垫。
        rig.clock.set(millis: 1250)
        await rig.batch(3)
        try await rig.sent(22 + 51)
        // 再往后两批各晚 30、40 毫秒：垫着 250 毫秒，接得上。
        rig.clock.set(millis: 1250 + 395 + 30)
        await rig.batch(4)
        try await rig.sent(22 + 68)
        rig.clock.set(millis: 1250 + 790 + 40)
        await rig.batch(5)
        try await rig.sent(22 + 85)
        // 垫过之后，前面那次「断了没垫」就翻篇了：这时再有一批晚得比余量还久（车机 2.684 秒放完，2.704 秒才到），
        // 又是「来晚了」的头一次，只记不垫——哪怕离最早那次断还不到两秒。
        rig.clock.set(millis: 2704)
        await rig.batch(6)
        try await rig.sent(22 + 102)

        XCTAssertEqual(
            rig.story,
            [
                "音乐静音×44100", "音乐1×17", "音乐2×17", "音乐静音×44100", "音乐3×17", "音乐4×17", "音乐5×17",
                "音乐6×17",
            ])
        XCTAssertEqual(rig.cushionNotes.map { $0["n"] }, ["1", "2"])
        XCTAssertEqual(rig.cushionNotes.last?["ranDryMs"], "10")
        let gaps = rig.notes.notes(about: "easyconn.audio.gap").map { note in
            Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
        }
        XCTAssertEqual(
            gaps, [["type": "music", "ms": "200", "n": "1"], ["type": "music", "ms": "19", "n": "2"]])
        await rig.sender.close()
    }

    /// 放空得不短于垫的那一段（这里正好 250 毫秒）：当成重新起播，垫。
    func testRunningDryForAsLongAsTheCushionCountsAsStartingAgain() async throws {
        let rig = await Rig()
        await rig.batch(1)
        try await rig.sent(11 + 17)
        rig.clock.set(millis: 645 + 250)
        await rig.batch(2)
        try await rig.sent(22 + 34)
        XCTAssertEqual(rig.story, ["音乐静音×44100", "音乐1×17", "音乐静音×44100", "音乐2×17"])
        XCTAssertEqual(rig.cushionNotes.map { $0["n"] }, ["1", "2"])
        XCTAssertEqual(rig.cushionNotes.last?["ranDryMs"], "250")
        await rig.sender.close()
    }

    /// 停了很久再响（暂停之后继续放）也是放空了：重新垫。垫的次数记进诊断只记头 5 笔。
    func testEveryTimeTheSoundComesBackAfterALongSilenceItIsCushionedAndOnlyTheFirstFewAreNoted()
        async throws
    {
        let rig = await Rig()
        for round in 0..<7 {
            rig.clock.set(millis: Int64(round) * 10_000)
            await rig.sender.enqueue(rig.mediaPacket(UInt8(round + 1)))
            try await rig.sent((round + 1) * 12)
        }
        XCTAssertEqual(
            rig.story,
            (1...7).flatMap { ["音乐静音×44100", "音乐\($0)×1"] })
        XCTAssertEqual(rig.cushionNotes.map { $0["n"] }, ["1", "2", "3", "4", "5"])
        await rig.sender.close()
    }

    /// 每种声音各有各的播放器，各垫各的，格式照各自的、长短也照各自的：播报那一种垫 80 毫秒（手机给这一路
    /// 定的缓冲就是 80 毫秒），24 kHz 单声道是 3840 字节。
    func testEachKindOfSoundGetsItsOwnCushionInItsOwnFormat() async throws {
        let rig = await Rig()
        await rig.sender.enqueue(rig.mediaPacket(1))
        try await rig.sent(12)
        let prompt = AudioFrame(
            encoding: .pcm, payload: Data(repeating: 9, count: 960), ptsNanos: 0, sampleRate: 24000,
            channels: 1, lane: .alternate)
        await rig.sender.enqueue(prompt)
        // 播报的静音一块是 20 毫秒的量（960 字节），3840 字节是 4 块。
        try await rig.sent(12 + 4 + 1)
        await rig.sender.enqueue(rig.mediaPacket(2))
        try await rig.sent(12 + 4 + 2)

        XCTAssertEqual(rig.story, ["音乐静音×44100", "音乐1×1", "播报静音×3840", "播报9×1", "音乐2×1"])
        XCTAssertEqual(
            rig.cushionNotes.map { "\($0["type"] ?? "") \($0["ms"] ?? "")" }, ["music 250", "tts 80"])
        await rig.sender.close()
    }

    /// 播放器重新建过（上层叫停又恢复，车机那头的播放器停了再开）：里面是空的，重新垫。
    func testAPlayerThatWasStoppedAndDeclaredAgainStartsWithAFreshCushion() async throws {
        let rig = await Rig()
        await rig.sender.enqueue(rig.mediaPacket(1))
        try await rig.sent(12)
        await rig.sender.pause()
        await rig.sender.resume()
        await rig.sender.enqueue(rig.mediaPacket(2))
        try await rig.sent(24)

        XCTAssertEqual(rig.story, ["音乐静音×44100", "音乐1×1", "音乐静音×44100", "音乐2×1"])
        let starts = rig.wire.packets.filter { $0.command == EasyConnAudio.startCommand }.count
        XCTAssertEqual(starts, 2)
        await rig.sender.close()
    }

    /// 很大的一包（这里 20000 字节）：静音不照它的大小发，一块不超过 8 KB。
    func testAHugePacketDoesNotMakeTheSilencePiecesHuge() async throws {
        let rig = await Rig()
        let huge = AudioFrame(
            encoding: .pcm, payload: Data(repeating: 5, count: 20000), ptsNanos: 0, sampleRate: 48000,
            channels: 2)
        await rig.sender.enqueue(huge)
        // 48 kHz 立体声 250 毫秒是 48000 字节：5 块 8192 字节加 1 块 7040 字节。
        try await rig.sent(7)
        XCTAssertEqual(
            Rig.data(rig.wire.packets).map(\.body.count), Array(repeating: 8192, count: 5) + [7040, 20000])
        await rig.sender.close()
    }

    /// 测试里常见的很小的包（几个字节）：静音不按它的大小切成几千块，一块是 20 毫秒的量。
    func testTinyPacketsDoNotChopTheSilenceIntoThousandsOfPieces() async throws {
        let rig = await Rig()
        let tiny = AudioFrame(
            encoding: .pcm, payload: Data([5, 5, 5, 5]), ptsNanos: 0, sampleRate: 48000, channels: 2)
        await rig.sender.enqueue(tiny)
        // 48 kHz 立体声 250 毫秒是 48000 字节，一块 3840 字节：12 块半。
        try await rig.sent(14)
        XCTAssertEqual(
            Rig.data(rig.wire.packets).map(\.body.count), Array(repeating: 3840, count: 12) + [1920, 4])
        await rig.sender.close()
    }

    // MARK: - 起播那一次多垫（产品的默认值）

    /// 音乐从没有声音到开始有：垫的是起播那一档（625 毫秒，44.1 kHz 立体声 110248 字节）。播报没有这一档，照旧
    /// 80 毫秒。
    func testWhenTheMusicStartsTheLargerStartCushionIsSent() async throws {
        let rig = await Rig(cushion: .standard)
        await rig.sender.enqueue(rig.mediaPacket(1))
        try await rig.sent(28)
        let prompt = AudioFrame(
            encoding: .pcm, payload: Data(repeating: 9, count: 960), ptsNanos: 0, sampleRate: 24000,
            channels: 1, lane: .alternate)
        await rig.sender.enqueue(prompt)
        try await rig.sent(33)
        XCTAssertEqual(rig.story, ["音乐静音×110248", "音乐1×1", "播报静音×3840", "播报9×1"])
        XCTAssertEqual(
            rig.cushionNotes.map { "\($0["type"] ?? "") \($0["ms"] ?? "")" }, ["music 625", "tts 80"])
        await rig.sender.close()
    }

    /// 音乐一直在来、只是我们这头叫停又恢复：手机那头的节拍没断，不是起播——照平常的 250 毫秒垫。
    func testRedeclaringWhileTheMusicKeepsComingUsesTheOrdinaryCushion() async throws {
        let rig = await Rig(cushion: .standard)
        await rig.batch(1)
        try await rig.sent(27 + 17)
        await rig.sender.pause()
        // 停着的时候音乐照来（0.4 秒一批），都不发。
        rig.clock.set(millis: 395)
        await rig.batch(2)
        rig.clock.set(millis: 790)
        await rig.batch(3)
        await rig.sender.resume()
        rig.clock.set(millis: 1185)
        await rig.batch(4)
        try await rig.sent(27 + 17 + 11 + 17)
        XCTAssertEqual(rig.story, ["音乐静音×110248", "音乐1×17", "音乐静音×44100", "音乐4×17"])
        await rig.sender.close()
    }

    /// 音乐停了一秒以上又响（切歌、暂停之后继续）：又是起播，垫起播那一档。
    func testMusicThatComesBackAfterASecondOfNothingStartsOverWithTheStartCushion() async throws {
        let rig = await Rig(cushion: .standard)
        await rig.batch(1)
        try await rig.sent(27 + 17)
        rig.clock.set(millis: 5000)
        await rig.batch(2)
        try await rig.sent(2 * (27 + 17))
        XCTAssertEqual(rig.story, ["音乐静音×110248", "音乐1×17", "音乐静音×110248", "音乐2×17"])
        XCTAssertEqual(rig.cushionNotes.map { $0["ms"] }, ["625", "625"])
        await rig.sender.close()
    }

    /// 中间卡了一下（估着放空了不短于 250 毫秒，可离上一批到不满一秒）：照平常的 250 毫秒再垫，不按起播算。
    func testAStallShorterThanASecondIsCushionedTheOrdinaryWay() async throws {
        let rig = await Rig(cushion: .standard)
        // 照真手机起播的样子：头一批之后第二批 770 毫秒才到——垫的 625 毫秒这时还剩 250 毫秒。
        await rig.batch(1)
        try await rig.sent(27 + 17)
        rig.clock.set(millis: 770)
        await rig.batch(2)
        try await rig.sent(27 + 17 + 17)
        // 到这里一共发了 1415 毫秒的声音。下一批隔了 950 毫秒（第 1720 毫秒）才到：车机 305 毫秒前就放空了，
        // 不短于 250 毫秒——重新垫；离上一批不满一秒，手机那头的节拍没停，垫平常的那一档。
        rig.clock.set(millis: 1720)
        await rig.batch(3)
        try await rig.sent(27 + 17 + 17 + 11 + 17)
        XCTAssertEqual(rig.story, ["音乐静音×110248", "音乐1×17", "音乐2×17", "音乐静音×44100", "音乐3×17"])
        XCTAssertEqual(rig.cushionNotes.map { $0["ms"] }, ["625", "250"])
        XCTAssertEqual(rig.cushionNotes.last?["ranDryMs"], "305")
        await rig.sender.close()
    }

    // MARK: - 链路卡住、队排满了

    /// 链路卡住两秒，这期间声音照常一批批到：队里最多排 50 包，更早的丢掉。接上之后——
    /// - 丢了几包当场记一笔（`easyconn.audio.dropped`），收场的总账里也有（`dropped=`）；原来丢了不留痕迹。
    /// - 车机这时早放空了，可排着的那一整队（一秒多的声音）紧跟着就发，它本身就是余量：不再垫静音。
    ///   原来照「放空了不短于垫的那一段」再垫 250 毫秒，声音就比画面再晚 250 毫秒。断的这一下照记。
    func testAfterTheLinkStallsAndTheQueueOverflowsTheBacklogIsSentWithoutAnotherCushion() async throws {
        let rig = await Rig()
        await rig.batch(1)
        try await rig.sent(11 + 17)

        // 第 400 毫秒链路卡住：第二批的头一包停在写上，后面的排着。
        rig.wire.stall()
        rig.clock.set(millis: 400)
        await rig.batch(2)
        let wire = rig.wire
        try await waitUntil("第二批的头一包停在写上", timeoutSeconds: 10) { wire.waiting == 1 }
        // 之后四批照常到（每批 17 包）：排着的超过 50 包，丢最旧的 34 包（第二批剩的 16、第三批的 17、第四批的 1）。
        for (index, mark) in [UInt8(3), 4, 5, 6].enumerated() {
            rig.clock.set(millis: 800 + Int64(index) * 400)
            await rig.batch(mark)
        }
        let backlog = await rig.sender.backlog
        XCTAssertEqual(backlog, AudioSender.maxBacklog)

        // 第 2400 毫秒链路通了。
        rig.clock.set(millis: 2400)
        rig.wire.release()
        try await rig.sent(11 + 17 + 1 + 50)
        XCTAssertEqual(
            rig.story, ["音乐静音×44100", "音乐1×17", "音乐2×1", "音乐4×16", "音乐5×17", "音乐6×17"],
            "接上之后排着的 50 包紧跟着发，中间没有再垫静音")
        XCTAssertEqual(rig.cushionNotes.count, 1, "垫的只有起播那一次")
        func noted(_ topic: String) -> [String] {
            rig.notes.notes(about: topic).map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        XCTAssertEqual(noted("easyconn.audio.dropped"), ["type=music packets=34 n=1"])
        // 到卡住为止一共发了 250 + 418 毫秒的声音（垫的，加上第一批和第二批头一包共 18 包、每包 23.22 毫秒），
        // 车机到第 2400 毫秒已经放空了 1732 毫秒。
        XCTAssertEqual(noted("easyconn.audio.gap"), ["type=music ms=1732 n=1"])

        // 之后照常：下一批按时到，不垫、不断。
        rig.clock.set(millis: 2800)
        await rig.batch(7)
        try await rig.sent(11 + 17 + 1 + 50 + 17)
        XCTAssertEqual(rig.story.last, "音乐7×17")
        XCTAssertEqual(noted("easyconn.audio.gap").count, 1)

        await rig.sender.stop()
        // 到过 119 包（七批），没有一包是静的。
        XCTAssertEqual(
            noted("easyconn.audio.totals"),
            ["type=music cushions=1 gaps=1 ended=0 dropped=34 packets=119 zeros=0 faint=0"])
    }

    /// 队满丢过包、链路还没接上，车机把声音焦点永久拿走了（换了一条业务通道、上层叫停也一样）：之前的声明都
    /// 不作数了，排着的也清掉。焦点回来、下一段声音起播的时候不补记「丢了 34 包」——那说的是上一段声音，
    /// 记在这一刻就对不上时刻。收场的总账里照有。
    func testDropsFromBeforeTheDeclarationsWereForgottenAreNotNotedAtTheNextStart() async throws {
        let rig = await Rig()
        await rig.batch(1)
        try await rig.sent(11 + 17)
        rig.wire.stall()
        rig.clock.set(millis: 400)
        await rig.batch(2)
        let wire = rig.wire
        try await waitUntil("第二批的头一包停在写上", timeoutSeconds: 10) { wire.waiting == 1 }
        for (index, mark) in [UInt8(3), 4, 5, 6].enumerated() {
            rig.clock.set(millis: 800 + Int64(index) * 400)
            await rig.batch(mark)
        }
        let backlog = await rig.sender.backlog
        XCTAssertEqual(backlog, AudioSender.maxBacklog, "前提：队排满了，丢了 34 包")

        await rig.sender.focusChanged(.lostPermanently)
        rig.clock.set(millis: 2400)
        rig.wire.release()
        try await rig.sent(11 + 17 + 1)
        await rig.sender.focusChanged(.gained)
        // 第 5 秒下一段声音起播：重新声明、重新垫，发出去 17 包。
        rig.clock.set(millis: 5000)
        await rig.batch(7)
        try await rig.sent(11 + 17 + 1 + 11 + 17)
        XCTAssertEqual(rig.story.suffix(2), ["音乐静音×44100", "音乐7×17"])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.audio.dropped").count, 0, "上一段丢的不记在这一段起播的时刻")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.audio.gap").count, 0)

        await rig.sender.stop()
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.audio.totals").map { $0["dropped"] ?? "" }, ["34"], "总账里照有")
    }

    /// 队满丢过包，可车机还没放空（卡住之前它里面存得多）：只记丢了几包，不算断、也不垫。
    func testDropsWhileTheCarStillHasSoundLeftAreOnlyCounted() async throws {
        // 垫 3 秒：车机里一直有存货。
        let rig = await Rig(
            cushion: EasyConnAudioCushion(music: .milliseconds(3000), prompts: .milliseconds(80)))
        await rig.batch(1)
        let wire = rig.wire
        try await waitUntil("起播的那一批发完", timeoutSeconds: 10) {
            Rig.data(wire.packets).filter { !$0.body.allSatisfy { $0 == 0 } }.count == 17
        }
        rig.wire.stall()
        rig.clock.set(millis: 400)
        await rig.batch(2)
        try await waitUntil("第二批的头一包停在写上", timeoutSeconds: 10) { wire.waiting == 1 }
        for (index, mark) in [UInt8(3), 4, 5, 6].enumerated() {
            rig.clock.set(millis: 800 + Int64(index) * 400)
            await rig.batch(mark)
        }
        rig.clock.set(millis: 2400)
        rig.wire.release()
        try await waitUntil("排着的发完", timeoutSeconds: 10) {
            Rig.data(wire.packets).filter { !$0.body.allSatisfy { $0 == 0 } }.count == 17 + 1 + 50
        }
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.audio.dropped").map { $0["packets"] ?? "" }, ["34"])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.audio.gap").count, 0, "车机没放空：不算断")
        XCTAssertEqual(rig.cushionNotes.count, 1)
        await rig.sender.stop()
    }

    // MARK: - 没声音时不发全零（默认不开）

    /// 开了「没声音时不发全零」：一路声音连着 2 秒全是零，从这时起到的全零包不发，车机那一种的播放器停掉
    /// （AudioStop）；之后第一个不是零的包到了，重新声明、垫起步的那一段再发。省下没发的包数和停过几次
    /// 在收场的总账里。头 2 秒的全零照发——歌和歌之间的空当不为它停播放器。
    func testWithQuietWhenSilentASilentStreamStopsBeingSentAndStartsAgainWithACushion() async throws {
        let rig = await Rig(quietAfterSilence: .seconds(2))
        await rig.batch(1)
        try await rig.sent(11 + 17)
        // 第 0.4 秒起到的都是全零：第 0.4、0.8、1.2、1.6、2.0 秒的五批照发（全零还不满 2 秒）。
        // （每一批发完了再拨钟：垫不垫是发的那一刻按钟估的。）
        for index in 0..<5 {
            rig.clock.set(millis: 400 + Int64(index) * 400)
            await rig.batch(0)
            try await rig.sent(11 + 17 + (index + 1) * 17)
        }
        XCTAssertEqual(rig.sentCommands(EasyConnAudio.stopCommand), 0)
        // 第 2.4 秒那一批到的时候全零满 2 秒了：不发，告诉车机这一种放完了。之后两批也不发。
        for index in 0..<3 {
            rig.clock.set(millis: 2400 + Int64(index) * 400)
            await rig.batch(0)
        }
        let rigForWait = rig
        try await waitUntil("车机被告知这一种停了", timeoutSeconds: 10) {
            rigForWait.sentCommands(EasyConnAudio.stopCommand) == 1
        }
        XCTAssertEqual(Rig.data(rig.wire.packets).count, 11 + 17 + 5 * 17, "全零满 2 秒之后到的 51 包一包没发")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.audio.quiet").map { "\($0["type"] ?? "") \($0["n"] ?? "")" },
            ["music 1"])

        // 第 5 秒又有声音了：重新声明，垫起步的那一段（250 毫秒，11 包），再发这一批。
        rig.clock.set(millis: 5000)
        await rig.batch(7)
        try await rig.sent(11 + 17 + 5 * 17 + 11 + 17)
        XCTAssertEqual(rig.sentCommands(EasyConnAudio.startCommand), 2)
        // 连着的全零数据包在这里并成一段：照发的五批 348160 字节，加重新起播垫的 44100 字节。
        XCTAssertEqual(rig.story.suffix(2), ["音乐静音×392260", "音乐7×17"])
        XCTAssertEqual(rig.cushionNotes.count, 2)
        XCTAssertEqual(rig.cushionNotes.last?["ranDryMs"], "-", "车机那一种的播放器是停了重新起的，不是「放空了多久」")

        await rig.sender.stop()
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.audio.totals").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            },
            [
                "type=music cushions=2 gaps=0 ended=0 dropped=0 packets=170 zeros=136 faint=0 quiets=1 unsent=51"
            ])
    }

    /// 全零还没满 2 秒就来了一个不是零的包：从头算，不停。默认（不开）时全零的包多久都照发、不停，
    /// 总账也没有那两项。
    func testSilenceShorterThanTheLimitOrWithTheSwitchOffIsSentAsBefore() async throws {
        let rig = await Rig(quietAfterSilence: .seconds(2))
        await rig.batch(1)
        try await rig.sent(11 + 17)
        // 全零 1.6 秒（第 0.4–2.0 秒的五批），第 2.4 秒一批有声音，又全零 1.6 秒（第 2.8–4.4 秒）。
        for index in 0..<11 {
            rig.clock.set(millis: 400 + Int64(index) * 400)
            await rig.batch(index == 5 ? 2 : 0)
            try await rig.sent(11 + (index + 2) * 17)
        }
        XCTAssertEqual(rig.sentCommands(EasyConnAudio.stopCommand), 0, "哪一段全零都没满 2 秒")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.audio.quiet").count, 0)
        await rig.sender.close()

        let plain = await Rig()
        await plain.batch(1)
        try await plain.sent(11 + 17)
        for index in 0..<8 {
            plain.clock.set(millis: 400 + Int64(index) * 400)
            await plain.batch(0)
            try await plain.sent(11 + (index + 2) * 17)
        }
        XCTAssertEqual(plain.sentCommands(EasyConnAudio.stopCommand), 0, "不开：全零 3 秒多照发")
        await plain.sender.stop()
        XCTAssertEqual(
            plain.notes.notes(about: "easyconn.audio.totals").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }, ["type=music cushions=1 gaps=0 ended=0 dropped=0 packets=153 zeros=136 faint=0"])
    }

    // MARK: - 静的时候交来的是什么（一直记）

    /// 一包声音有多响只分三档：逐字节全是零；不全是零、可最响的样本也不超过 8 个最小刻度（带底噪的静音）；
    /// 有声音。样本是 16 位小端、有正有负；末尾落单的一个字节照它自己算。
    func testAPacketIsAllZeroFaintOrAudible() {
        func packet(_ samples: [Int16], extra: [UInt8] = []) -> Data {
            var data = Data()
            for sample in samples {
                let bits = UInt16(bitPattern: sample)
                data.append(UInt8(bits & 0xFF))
                data.append(UInt8(bits >> 8))
            }
            return data + Data(extra)
        }
        XCTAssertEqual(AudioSender.faintPeak, 8)
        XCTAssertEqual(AudioSender.loudness(of: Data()), .zero)
        XCTAssertEqual(AudioSender.loudness(of: packet([0, 0, 0, 0])), .zero)
        XCTAssertEqual(AudioSender.loudness(of: packet([0, 1, 0, 0])), .faint)
        XCTAssertEqual(AudioSender.loudness(of: packet([0, -1, 0, 0])), .faint, "负的小样本高字节是 0xFF，不能当成很响")
        XCTAssertEqual(AudioSender.loudness(of: packet([8, -8, 3, 0])), .faint)
        XCTAssertEqual(AudioSender.loudness(of: packet([0, 0, 9, 0])), .audible)
        XCTAssertEqual(AudioSender.loudness(of: packet([0, 0, -9, 0])), .audible)
        XCTAssertEqual(AudioSender.loudness(of: packet([0, 256])), .audible, "只有高字节不是零的也是响的")
        XCTAssertEqual(AudioSender.loudness(of: packet([0, 0], extra: [0])), .zero)
        XCTAssertEqual(AudioSender.loudness(of: packet([0, 0], extra: [5])), .faint)
        XCTAssertEqual(AudioSender.loudness(of: packet([0, 0], extra: [200])), .audible)
        // 切包切在半个样本上（奇数个字节）也不越界。
        XCTAssertEqual(AudioSender.loudness(of: Data([0])), .zero)
    }

    /// 收场的总账里一直带着三个数（和「没声音时不发全零」开没开无关）：这种声音到过几包，其中逐字节全是零的
    /// 几包、几乎是零的几包。真手机什么都不放时交来的是哪一种没量过；随便投一遍，这一笔就说得出。
    /// 先不出声的时候到的包也数。
    func testTheTotalsSayHowManyPacketsWereSilentOrNearlySilent() async throws {
        let rig = await Rig()
        func faint() -> AudioFrame {
            // 每个样本 ±3：底噪。
            var payload = Data()
            for index in 0..<2048 { payload.append(contentsOf: index % 2 == 0 ? [3, 0] : [0xFD, 0xFF]) }
            return AudioFrame(encoding: .pcm, payload: payload, ptsNanos: 0, sampleRate: 44100, channels: 2)
        }
        await rig.batch(1)
        try await rig.sent(11 + 17)
        rig.clock.set(millis: 400)
        await rig.batch(0)
        try await rig.sent(11 + 2 * 17)
        rig.clock.set(millis: 800)
        for _ in 0..<5 { await rig.sender.enqueue(faint()) }
        try await rig.sent(11 + 2 * 17 + 5)
        // 上层叫停之后到的两包（一包全零、一包底噪）不发，照数。
        await rig.sender.pause()
        await rig.sender.enqueue(rig.mediaPacket(0))
        await rig.sender.enqueue(faint())
        // 换了一条业务通道：上一条的总账到此为止，新的一条从头数。
        await rig.sender.attach(Wire())
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.audio.totals").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }, ["type=music cushions=1 gaps=0 ended=0 dropped=0 packets=41 zeros=18 faint=6"])
        for _ in 0..<3 { await rig.sender.enqueue(rig.mediaPacket(9)) }
        await rig.sender.stop()
        let second = try XCTUnwrap(rig.notes.notes(about: "easyconn.audio.totals").last)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.audio.totals").count, 2)
        XCTAssertEqual(
            [second["packets"], second["zeros"], second["faint"]], ["3", "0", "0"], "新的一条业务通道从头数")
    }
}
