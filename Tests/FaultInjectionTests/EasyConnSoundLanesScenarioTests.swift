import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 几路声音（`AudioFrame.Lane`）经编排器和亿连宿到车机，中途出事：每一路在车机上始终照它自己的格式放。
///
/// 亿连车机每种声音类型一个播放器，照手机声明的格式放。声明错了、或者播放器开着没先停就换格式，放出来
/// 就是变调（真接收端上实测过）。发送器自己的规矩——各路各声明、换格式先停再声明、两路抢同一种类型
/// 时留在先响的那一路——在 `EasyConnAudioLanesTests`。这里看的是整条路上出事的时候：车机把会话整个断掉又
/// 连上、断着的时候某一路换了格式、车机切到别的界面又回来。产品这一侧（编排器、亿连宿）都是真的，车机是
/// 虚拟的：它放出来的每一包带着那个播放器声明的格式，所以看到的是车机那头的结果。
final class EasyConnSoundLanesScenarioTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let wire = InMemoryFabric()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let source = ScriptedSource(audio: true)
        let log = SessionLog()
        let run: Outcome<Void>

        /// 车机要宽屏车机的半屏，一直拉帧，开着首帧校验，断了能再连。
        init() {
            let car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                reconnectable: true)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire, notes: notes)
            car.start(env: env)
            // 再次邀请同一台车机前的冷却不是这里要看的，时钟又不走：关掉。起播前垫的那段静音也关掉——这里
            // 按包数核车机放出来的声音。
            let sink = EasyConnReverseSink(audioCushion: nil, inviteCooldown: nil)
            let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: sink.id)
            let (source, log) = (self.source, self.log)
            self.car = car
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 4,
                    backoff: .milliseconds(0), onEvent: { log.record($0) })
            }
        }

        /// 等到和车机握完手、内容源起来，并且车机显示出第一帧画面。
        func ready() async throws {
            let (log, run, car, source) = (self.log, self.run, self.car, self.source)
            try await waitUntil("和车机握完手、内容源起来") { log.count("streaming") >= 1 || run.isDone }
            if let error = run.error { throw error }
            source.emitVideo()
            try await waitUntil("车机显示出第一帧") { await car.recorder.videoCount() >= 1 }
        }

        /// 出一包主声音（48k 双声道）。
        func music() { source.emitAudio() }

        /// 出一包某一路的声音，格式自己定。
        func sound(_ lane: AudioFrame.Lane, rate: Int, channels: Int, mark: UInt8) {
            source.emitAudio(on: lane, sampleRate: rate, channels: channels, mark: mark)
        }

        /// 出一包另一路的声音（导航播报那一类：24k 单声道）。
        func prompt(_ mark: UInt8) { sound(.alternate, rate: 24000, channels: 1, mark: mark) }

        /// 等车机一共放出这么多包声音。
        func played(_ count: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let car = self.car
            do {
                try await waitUntil("\(what)：车机放出 \(count) 包声音", file: file, line: line) {
                    await car.recorder.audioCount() >= count
                }
            } catch {
                let (heard, declared, refused, discarded) = await (
                    self.heard(), self.declared(), car.mirror.audioStartsRefused,
                    car.mirror.audioPacketsDiscarded
                )
                XCTFail(
                    "\(what)：车机放出来的是 \(heard)；声明过 \(declared)，没认的声明 \(refused) 个，丢掉的包 \(discarded) 个",
                    file: file, line: line)
                throw error
            }
        }

        /// 车机放出来的每一包：哪一种播放器放的、照什么格式放的，按先后。音乐那种记成 `main`，播报那种记成
        /// `alternate`。
        func heard() async -> [String] {
            await car.recorder.frames.compactMap { frame in
                guard case .audio(let audio) = frame else { return nil }
                return "\(audio.lane) \(audio.sampleRate)/\(audio.channels)"
            }
        }

        /// 车机收到的每一个 AudioStart 声明的是什么，按先后。
        func declared() async -> [String] {
            await car.mirror.audioStartLog.map { "\(Self.name($0.type)) \($0.sampleRate)/\($0.channel)" }
        }

        static func name(_ type: EasyConnAudio.AudioType) -> String {
            switch type {
            case .tts: return "播报"
            case .vr: return "语音"
            case .talkie: return "对讲"
            case .music: return "音乐"
            }
        }

        /// 发送器已经为刚发的这一包播报挂上了「放完了」的那只钟（一秒，`AudioSender.promptEndsAfter`）：拨钟之前
        /// 等它。
        ///
        /// 那只钟是发送器每写完一包之后才挂的，「车机放出了这一包」比「钟挂上了」早一步。等到车机放出来就拨钟
        /// 的话，钟被拨走之后它才挂上、从拨过的时刻算起，之后拨满一秒也等不到「停止」（快等模式下挤着跑撞到过：
        /// 一次验收的 30 轮里 1 轮；在写完和挂钟之间垫 30 毫秒就每次都这样）。真的钟不会一下跳半秒，
        /// 这种事只有虚拟钟有。认的是 `mark`（发这一包之前读的 `clock.scheduledCount`）之后新挂的一只一秒的，
        /// 所以播报要一包一包地出、一包一包地等：前一包挂的那只和它长得一样。
        func promptWatched(
            since mark: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line
        )
            async
        {
            let armed = await clock.newTimer(since: mark, lasting: .seconds(1))
            XCTAssertTrue(
                armed, "\(what)：「放完了」的钟没挂上；挂过 \(clock.scheduledCount - mark) 只，钟上 \(clock.pendingDelays)",
                file: file, line: line)
        }

        /// 车机把会话整个断掉；等手机重连上去（这是第 `sessions` 条会话），新会话里车机又显示出画面。
        func dropAndReconnect(sessions: Int, file: StaticString = #filePath, line: UInt = #line) async throws
        {
            let shownBefore = await car.recorder.videoCount()
            let (log, clock, car) = (self.log, self.clock, self.car)
            let dropped = clock.scheduledCount
            await car.dropSession()
            try await clock.firingZeroBackoffs(since: dropped, "重连上了", file: file, line: line) {
                log.count("streaming") >= sessions
            }
            try await waitUntil("重连之后车机又显示出画面", file: file, line: line) {
                await car.recorder.videoCount() > shownBefore
            }
        }

        /// 声音这一路没出过岔子：车机没有不认的声明，没有到了却没放出来的包。
        func assertNothingWentAstray(_ what: String, file: StaticString = #filePath, line: UInt = #line) async
        {
            let (refused, discarded) = await (car.mirror.audioStartsRefused, car.mirror.audioPacketsDiscarded)
            XCTAssertEqual(refused, 0, "\(what)：车机没认的声明（没先停就换格式）", file: file, line: line)
            XCTAssertEqual(discarded, 0, "\(what)：到了车机却没放出来的包（没声明就来了数据）", file: file, line: line)
        }

        func finish(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let run = self.run
            try await waitForWindDown(run, "\(what)：喊停后收尾", file: file, line: line)
        }
    }

    private static let musicAndPrompt = ["main 48000/2", "alternate 24000/1"]

    /// 音乐（48k 双声道）和导航播报（24k 单声道）穿插着响，车机把会话整个断掉（接收端进程被杀、车机重启投屏
    /// 应用），手机重连上去：新会话里车机的播放器都是新建的，两路要各自重新声明过才发数据，放出来还是各照
    /// 各的格式——不能沿用上一条会话「已经声明过」的记性（那样新播放器根本没开，数据到了也放不出来）。
    func testTwoLanesAreDeclaredAfreshAndPlayInTheirOwnFormatsAfterTheCarReconnects() async throws {
        let rig = Rig()
        try await rig.ready()
        for round in 0..<3 {
            rig.music()
            rig.prompt(UInt8(0xA0 + round))
        }
        try await rig.played(6, "断之前")
        var heard = await rig.heard()
        XCTAssertEqual(heard, Array(repeating: Self.musicAndPrompt, count: 3).flatMap { $0 }, "断之前各照各的格式")
        var declared = await rig.declared()
        XCTAssertEqual(declared, ["音乐 48000/2", "播报 24000/1"], "每一路声明一次")

        try await rig.dropAndReconnect(sessions: 2)

        for round in 0..<3 {
            rig.prompt(UInt8(0xB0 + round))
            rig.music()
        }
        try await rig.played(12, "重连之后")
        heard = await rig.heard()
        XCTAssertEqual(
            Array(heard.suffix(6)), Array(repeating: Self.musicAndPrompt.reversed(), count: 3).flatMap { $0 },
            "重连之后还是各照各的格式")
        declared = await rig.declared()
        XCTAssertEqual(
            declared, ["音乐 48000/2", "播报 24000/1", "播报 24000/1", "音乐 48000/2"],
            "新会话里两路各自重新声明（先响的先声明）")
        await rig.assertNothingWentAstray("车机断了重连")
        try await rig.finish("两路声音，车机断了重连")
    }

    /// 导航报完一句路（播报那一路一秒没有新的包）：车机收到这一种的停止——它据此把声音焦点还回去，自己的
    /// 收音机、音乐回到原来的音量（真接收端实测）。音乐那一路不受影响；下一句播报重新声明。
    func testWhenAPromptIsOverTheCarIsToldSoAndTheNextOneIsDeclaredAfresh() async throws {
        let rig = Rig()
        try await rig.ready()
        rig.music()
        var timers = rig.clock.scheduledCount
        rig.prompt(0xA1)
        try await rig.played(2, "音乐一包、播报一包")
        await rig.promptWatched(since: timers, "头一包播报")
        timers = rig.clock.scheduledCount
        rig.prompt(0xA2)
        try await rig.played(3, "音乐一包、播报两包")
        await rig.promptWatched(since: timers, "第二包播报")
        let stopsBefore = await rig.car.mirror.audioStops
        XCTAssertEqual(stopsBefore, 0)

        // 播报停了一秒；这一秒里音乐照常在放。
        rig.clock.advance(by: .milliseconds(500))
        rig.music()
        try await rig.played(4, "播报停着的时候音乐照常")
        rig.clock.advance(by: .milliseconds(500))
        let car = rig.car
        try await waitUntil("车机收到播报的停止") { await car.mirror.audioStops == 1 }

        // 音乐一直没停过；下一句播报重新声明。
        rig.music()
        rig.prompt(0xA3)
        try await rig.played(6, "下一句播报和音乐")
        let stops = await car.mirror.audioStops
        XCTAssertEqual(stops, 1, "只有播报那一次")
        let declared = await rig.declared()
        XCTAssertEqual(declared, ["音乐 48000/2", "播报 24000/1", "播报 24000/1"], "播报重新声明了一次，音乐没有")
        let heard = await rig.heard()
        XCTAssertEqual(
            heard,
            [
                "main 48000/2", "alternate 24000/1", "alternate 24000/1", "main 48000/2", "main 48000/2",
                "alternate 24000/1",
            ])
        await rig.assertNothingWentAstray("一句播报放完再来一句")
        try await rig.finish("一句播报放完再来一句")
    }

    /// 断着的时候主声音换了格式（48k 的那一档停了，回来时响的是 44.1k 的）：新会话里头一个声明就是新格式，
    /// 一来就放、照新格式放——不用像同一条会话里那样扣着几帧等「连着来够数」再换，也不会先照旧格式声明一遍。
    func testALaneThatChangedItsFormatWhileTheCarWasAwayStartsInTheNewFormatAtOnce() async throws {
        let rig = Rig()
        try await rig.ready()
        for _ in 0..<3 { rig.music() }
        try await rig.played(3, "断之前")

        try await rig.dropAndReconnect(sessions: 2)

        // 只来一包：要是发送器还按「换格式要连着来够数」扣着，这一包放不出来。
        rig.sound(.main, rate: 44100, channels: 2, mark: 0x44)
        try await rig.played(4, "重连之后的头一包")
        for _ in 0..<2 { rig.sound(.main, rate: 44100, channels: 2, mark: 0x45) }
        try await rig.played(6, "重连之后")
        let heard = await rig.heard()
        XCTAssertEqual(
            heard, Array(repeating: "main 48000/2", count: 3) + Array(repeating: "main 44100/2", count: 3))
        let declared = await rig.declared()
        XCTAssertEqual(declared, ["音乐 48000/2", "音乐 44100/2"], "新会话里只照新格式声明了一次")
        await rig.assertNothingWentAstray("断着的时候换了格式")
        try await rig.finish("断着的时候主声音换了格式")
    }

    /// 司机在车机上切到别的界面（画面那两条口关了，业务口还在）：声音照常到，两路各照各的格式；切回来之后
    /// 也一样。播放器一直是原来那两个，没有哪一路被重新声明成别的格式。导航播报正是这种时候最要紧的声音。
    func testBothLanesKeepPlayingInTheirOwnFormatsWhileTheCarIsOnAnotherScreenAndAfterItReturns() async throws
    {
        let rig = Rig()
        try await rig.ready()
        rig.music()
        rig.prompt(0xA0)
        try await rig.played(2, "切走之前")

        await rig.car.goToBackground(announceAfter: .milliseconds(0))
        for round in 0..<3 {
            rig.music()
            rig.prompt(UInt8(0xB0 + round))
        }
        try await rig.played(8, "车机在别的界面")

        let shownBefore = await rig.car.recorder.videoCount()
        await rig.car.returnToForeground()
        let car = rig.car
        try await waitUntil("切回来之后车机又显示出画面") { await car.recorder.videoCount() > shownBefore }
        for round in 0..<3 {
            rig.prompt(UInt8(0xC0 + round))
            rig.music()
        }
        try await rig.played(14, "切回来之后")

        let heard = await rig.heard()
        XCTAssertEqual(heard.filter { $0 == "main 48000/2" }.count, 7, "音乐 7 包都照 48k 双声道放：\(heard)")
        XCTAssertEqual(heard.filter { $0 == "alternate 24000/1" }.count, 7, "播报 7 包都照 24k 单声道放：\(heard)")
        let declared = await rig.declared()
        XCTAssertEqual(Set(declared), ["音乐 48000/2", "播报 24000/1"], "没有哪一路被声明成别的格式：\(declared)")
        await rig.assertNothingWentAstray("车机切走再回来")
        XCTAssertEqual(rig.log.count("connecting(1)"), 0, "切到别的界面再回来不是重连")
        try await rig.finish("两路声音，车机切走再回来")
    }
}
