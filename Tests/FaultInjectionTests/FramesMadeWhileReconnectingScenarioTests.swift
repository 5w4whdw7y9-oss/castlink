import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 接收端断了、手机在重连的那几秒里，内容源照样在出画面和声音——车载界面不会因为车机掉线就停下来。
/// 这几秒里出的东西不能留到接上之后再发给车机。
///
/// 真手机投到测试台上的真车机应用时见过：亿连会话断了 10 秒才重新接上，这期间
/// 车载界面出的 260 多帧画面、7 秒多声音一帧没少，接上的那一刻一口气灌给了新会话。画面那一半车机自己
/// 收拾掉了（打头的正好是几秒前的一个关键帧，放行之后排满清空）；声音那一半有 2.7 秒发了出去——车机照单
/// 全放的话，这条会话之后的声音一直比画面慢 2.7 秒。
///
/// 产品这一侧（编排器、亿连宿）都是真的，车机是虚拟的：它放出来的每一包声音、显示的每一帧画面都记着。
final class FramesMadeWhileReconnectingScenarioTests: XCTestCase {
    private struct Rig {
        /// 重连前等多久（虚拟时钟）：时钟不拨它就一直等着，断着的那一段有多长由用例定。
        static let backoff = TimeSpan.seconds(2)

        let clock = VirtualClock()
        let wire = InMemoryFabric()
        let car: VirtualEasyConnCar
        let source = ScriptedSource(audio: true)
        let log = SessionLog()
        let coordinator = SessionCoordinator()
        let run: Outcome<Void>

        init() {
            let car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                reconnectable: true)
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: wire, notes: RecordingNotes())
            car.start(env: env)
            // 再次邀请同一台车机前的冷却不是这里要看的：关掉。起播前垫的那段静音也关掉——这里按包号核
            // 车机放出来的每一包。
            let sink = EasyConnReverseSink(audioCushion: nil, inviteCooldown: nil)
            let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: sink.id)
            let (source, log, coordinator) = (self.source, self.log, self.coordinator)
            self.car = car
            run = Outcome {
                try await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 4,
                    backoff: Self.backoff, onEvent: { log.record($0) })
            }
        }

        /// 握完手、内容源起来，车机显示出第一帧（0 号，关键帧），放出头三包声音（0、1、2 号）。
        func ready() async throws {
            let (log, run, car, source) = (self.log, self.run, self.car, self.source)
            try await waitUntil("和车机握完手、内容源起来") { log.count("streaming") >= 1 || run.isDone }
            if let error = run.error { throw error }
            source.emitVideo()
            try await waitUntil("车机显示出第一帧") { await car.recorder.videoCount() >= 1 }
            for _ in 0..<3 { source.emitAudio() }
            try await waitUntil("车机放出头三包声音") { await car.recorder.audioCount() >= 3 }
        }

        /// 车机把会话整个断掉；等编排器发现（它接着在重连前的等待里，时钟不拨就不往下走）。
        /// - Returns: 断之前钟上的记号：之后要它重连时（`reconnect(passingTheBackoffArmedSince:)`）拿它等那只
        ///   退避的闹钟。
        func dropTheCar() async throws -> Int {
            let log = self.log
            let mark = clock.scheduledCount
            await car.dropSession()
            try await waitUntil("编排器发现会话断了") { log.count("interrupted") >= 1 }
            return mark
        }

        /// 上层叫接收端先歇着（手机自己要离开网络一下的那一种）：这条会话正常收场，编排器等放行。
        func rest() async throws {
            let log = self.log
            coordinator.suspendSink()
            try await waitUntil("编排器把这条会话收了，在等放行") { log.count("waitingForLink") >= 1 }
        }

        /// 内容源在没有会话的这一段里出的帧都被编排器取走了（取走就丢）。真的内容源是按实时一帧一帧出的，
        /// 编排器跟得上；用例是一口气出几十帧，所以出完要等它取完，才算「这些是断着的时候出的」——不等的话，
        /// 新会话建好的那一刻还没来得及取的那几帧，和刚出的新帧没有分别，会被照常送过去。
        ///
        /// 「取完」要等到编排器又回来等下一帧：最后一帧刚到它手里、还没来得及丢的那一小段，排着的也是 0 帧，
        /// 这时候新会话建好，这一帧就照常送过去了（编排器保证的是「不攒」，见 `discardUntilNextSession()` 的
        /// 说明）。原来只看「排着 0 帧」，靠后面「等的条件里拨 20 拍钟」耽搁的那点真时间盖着；改成等退避挂上、
        /// 正好拨过它之后没有这点耽搁，4 路挤着 160 遍里 1 遍把 42 号声音放出来了。
        func drained(file: StaticString = #filePath, line: UInt = #line) async throws {
            let source = self.source
            try await waitUntil("断着的时候出的帧都被取走、处置完了", file: file, line: line) {
                source.framesTakenAndAwaited
            }
        }

        /// 让重连往下走，等到第二条会话建好、编排器向内容源要过关键帧。两种走法：`trigger` 是放行的那一下
        /// （上层叫接收端歇着的那一种，放行之后重连是立刻的）；掉线的那一种给 `dropped`（`dropTheCar()` 回的
        /// 记号），等重连前的那只退避（`Rig.backoff`）挂上、正好拨过它。「要过几次」在这两样之前记：晚一步记就
        /// 可能把这一次也记进去，然后永远等不到「又多了一次」。
        func reconnect(
            passingTheBackoffArmedSince dropped: Int? = nil, _ trigger: () -> Void = {},
            file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let (log, source) = (self.log, self.source)
            let asked = source.keyframeRequests
            trigger()
            if let dropped {
                let backoff = await clock.advance(past: Self.backoff, armedSince: dropped)
                XCTAssertTrue(backoff.armed, "会话断了，重连前的退避挂上了", file: file, line: line)
            }
            try await waitUntil("重连上了", file: file, line: line) { log.count("streaming") >= 2 }
            try await waitUntil("新会话向内容源要了关键帧", file: file, line: line) {
                source.keyframeRequests > asked
            }
        }

        /// 车机放出来的声音各是内容源的第几包，按先后。认不出来的记 -1。
        func heard(outOf emitted: Int) async -> [Int] {
            let known = Dictionary(
                uniqueKeysWithValues: (0..<emitted).map { (ScriptedSource.audioPayload($0), $0) })
            return await car.recorder.frames.compactMap { frame in
                guard case .audio(let audio) = frame else { return nil }
                return known[audio.payload] ?? -1
            }
        }

        /// 车机显示过的画面各是内容源的第几帧，按先后。内容被破坏的记 -1。
        func shown() async -> [Int] {
            await car.recorder.frames.compactMap { frame in
                guard case .video(let video) = frame else { return nil }
                return ScriptedFrames.read(video.annexB)?.sequence ?? -1
            }
        }

        func finish(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let run = self.run
            try await waitForWindDown(run, "\(what)：喊停后收尾", file: file, line: line)
        }
    }

    /// 断着的时候出的声音，接上之后一包都不放：放了，这条会话之后的声音就一直比画面慢那么多。
    func testSoundMadeWhileTheCarWasAwayIsNotPlayedAfterItIsBack() async throws {
        let rig = Rig()
        try await rig.ready()
        let dropped = try await rig.dropTheCar()

        // 断着的这一段内容源照常出：40 包声音（3…42 号）。
        for _ in 0..<40 { rig.source.emitAudio() }
        try await rig.drained()
        try await rig.reconnect(passingTheBackoffArmedSince: dropped)
        // 接上之后新出的三包（43、44、45 号）。
        for _ in 0..<3 { rig.source.emitAudio() }
        let (car, last) = (rig.car, ScriptedSource.audioPayload(45))
        try await waitUntil("接上之后新出的声音放出来了") {
            await car.recorder.frames.contains {
                if case .audio(let audio) = $0 { return audio.payload == last }
                return false
            }
        }

        let heard = await rig.heard(outOf: 46)
        XCTAssertEqual(heard, [0, 1, 2, 43, 44, 45], "断着的时候出的声音不该在接上之后放出来")
        try await rig.finish("断着的时候内容源照常出声音")
    }

    /// 接收端是按计划歇着的（内容源要让手机重新连一次 Wi‑Fi，上层先叫这条会话收场、连回来再放行）：这一两秒
    /// 也是「两条会话之间」，这期间出的声音同样不留。
    func testSoundMadeWhileTheSinkWasRestingIsNotPlayedAfterItIsBack() async throws {
        let rig = Rig()
        try await rig.ready()
        try await rig.rest()

        for _ in 0..<40 { rig.source.emitAudio() }
        try await rig.drained()
        try await rig.reconnect { rig.coordinator.resumeSink() }
        for _ in 0..<3 { rig.source.emitAudio() }
        let (car, last) = (rig.car, ScriptedSource.audioPayload(45))
        try await waitUntil("放行之后新出的声音放出来了") {
            await car.recorder.frames.contains {
                if case .audio(let audio) = $0 { return audio.payload == last }
                return false
            }
        }

        let heard = await rig.heard(outOf: 46)
        XCTAssertEqual(heard, [0, 1, 2, 43, 44, 45], "歇着的时候出的声音不该在放行之后放出来")
        try await rig.finish("歇着的时候内容源照常出声音")
    }

    /// 断着的时候出的画面，接上之后一帧都不显示——哪怕其中有关键帧（真手机上那一遍，内容源就是在断着的
    /// 时候才开始出画面的，打头的是关键帧）。接上之后显示的第一帧新画面是新要来的关键帧。
    func testPicturesMadeWhileTheCarWasAwayAreNotShownAfterItIsBack() async throws {
        let rig = Rig()
        try await rig.ready()
        let dropped = try await rig.dropTheCar()

        // 断着的这一段：先来一个关键帧（1 号），后面跟 39 帧增量（2…40 号）。
        await rig.source.inject(.keyframeRequest)
        for _ in 0..<40 { rig.source.emitVideo() }
        try await rig.drained()
        try await rig.reconnect(passingTheBackoffArmedSince: dropped)
        // 接上之后新出的：41 号是新会话要来的关键帧，42 号是它后面的增量帧。
        rig.source.emitVideo()
        rig.source.emitVideo()
        let car = rig.car
        try await waitUntil("接上之后新出的画面显示出来了") {
            await car.recorder.frames.contains {
                if case .video(let video) = $0 { return ScriptedFrames.read(video.annexB)?.sequence == 42 }
                return false
            }
        }

        let shown = await rig.shown()
        XCTAssertEqual(shown.filter { (1...40).contains($0) }, [], "断着的时候出的画面不该在接上之后显示")
        XCTAssertFalse(shown.contains(-1), "显示出来的画面内容都是完整的")
        XCTAssertEqual(Array(shown.suffix(2)), [41, 42], "接上之后从新要来的关键帧接着放")
        try await rig.finish("断着的时候内容源照常出画面")
    }
}
