import BinaryPlist
import CarPlayLoopback
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 车机改放它自己的声音（收音机、自带的音乐）时，投屏的声音怎么让、怎么回来——整条链路：脚本手机 →
/// CarPlay 接收端 → 编排器 → 亿连宿 → 虚拟车机，产品这一侧全是真的。
///
/// 实车上的现象：用车机内置的播放器放了一首歌，停了之后投屏的声音就过不去了。车机把声音让给别的
/// 音源之后不会主动还回来，别的音源停了它也不说；我们一重新声明又会把正在放的打断，不能主动抢回。
/// 现在的做法（默认生效，没有开关）：
/// 1. 车机报「永久失去」→ 在车载协议这一头把主声音从手机拿走（`changeModes`），手机自己暂停；
/// 2. 用户在车载界面上按播放 → 手机把主声音要回去（`modesChanged`）→ 这时才向车机重新声明、把声音要回来；
/// 3. 被占着的时候导航播报照发（车机为播报申请的是「短暂、可压低」的焦点）。
///
/// **这里的手机是照协议摆的，不是量的**：真手机认不认我们发的 `changeModes`、认了暂不暂停、按播放会不会发
/// `modesChanged` 来要，一遍没验过。
final class CarTakesTheSoundScenarioTests: XCTestCase {
    // 数着等「都停下来了」：核「这一包没有发出去」之前要等在路上的都落了地（见 `Rig.settled`）。
    override func setUp() {
        super.setUp()
        QuietPoint.shared.install()
    }

    override func tearDown() {
        QuietPoint.shared.remove()
        super.tearDown()
    }

    /// 编排器往上报的声音情况，按先后。
    private final class AudioLog: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [SinkAudioOutput] = []
        func add(_ output: SinkAudioOutput) { lock.withLock { said.append(output) } }
        var all: [SinkAudioOutput] { lock.withLock { said } }
    }

    private struct Rig {
        let clock = VirtualClock()
        let wire = InMemoryFabric()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let source: CarPlayLoopbackSource
        let phone: ScriptedCarPlayPhone
        let log = SessionLog()
        let audio = AudioLog()
        let run: Outcome<Void>

        /// - Parameter on: 这一套做法开没开，两头各一半：内容源（让手机暂停、等它来要）和亿连宿（被占着时
        ///   播报照发）。产品里两头默认都开着；`false` 是构造时把两头都关掉，对照原来的做法。
        init(on: Bool = true, audioDisplaced: Bool = false) {
            let car = VirtualEasyConnCar(width: 1908, height: 672, pullCount: 1_000_000, reconnectable: true)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire, notes: notes)
            car.start(env: env)
            let identities = CarPlayIdentities()
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: [identities.controllerID: identities.controllerLTPK], yieldsMainAudio: on)
            // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
            let sink = EasyConnReverseSink(
                audioCushion: nil, inviteCooldown: nil, playsPromptsWhileDisplaced: on)
            let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: sink.id)
            let (log, audio) = (self.log, self.audio)
            self.car = car
            self.source = source
            phone = ScriptedCarPlayPhone(fabric: wire, identities: identities, manners: .faithful)
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 4,
                    backoff: .milliseconds(0), onEvent: { log.record($0) },
                    audioDisplaced: audioDisplaced, onAudioOutput: { audio.add($0) })
            }
        }

        /// 和车机握完手、内容源起来、手机打通、车机上有画面。
        func casting() async throws -> ScriptedCarPlayPhone.Call {
            let (log, run, car) = (self.log, self.run, self.car)
            try await waitUntil("和车机握完手、内容源起来") { log.count("streaming") >= 1 || run.isDone }
            if let error = run.error { throw error }
            let call = try await phone.callAtTheAnnouncedSize()
            try await call.sendFrame()
            try await waitUntil("车机上有画面") { await car.recorder.videoCount() >= 1 }
            return call
        }

        /// 手机开一路声音（`type`：102 是音乐那一路，101 是播报那一路，100 是主声音——电话、语音助手也走它，
        /// 这时手机在 `audioType` 里写明），返回往上发包的那条连接。接收端自己收声音的这条路上一通只坐得下
        /// 一条声音连接：再开一路，前一条就被顶掉了——所以这里的手机一次只放一路。
        func audioLine(
            _ call: ScriptedCarPlayPhone.Call, type: Int, streamID: UInt64, audioType: String? = nil
        ) async throws -> ScriptedCarPlayPhone.AudioLine {
            let ports = try await phone.startAudio(
                call, type: type, audioType: audioType ?? (type == 101 ? "alert" : "media"),
                streamID: streamID,
                formatBits: 32768)
            return try await phone.openAudioLine(
                call, port: try XCTUnwrap(ports).dataPort, streamID: streamID)
        }

        /// 一包 48 kHz 双声道的声音，第一个字节是它的记号。
        static func sound(_ mark: UInt8) -> Data {
            var pcm = Data(repeating: 0x11, count: 1920)
            pcm[0] = mark
            return pcm
        }

        /// 车机真正播出来的那些声音包的记号，按先后。
        func played() async -> [UInt8] {
            await car.recorder.frames.compactMap { frame in
                if case .audio(let audio) = frame { return audio.payload.first }
                return nil
            }
        }

        func playedBecomes(_ expected: [UInt8], _ what: String) async throws {
            let car = self.car
            do {
                try await waitUntil("\(what)：车机播出来的该是 \(expected)") {
                    let marks = await car.recorder.frames.compactMap { frame -> UInt8? in
                        if case .audio(let audio) = frame { return audio.payload.first }
                        return nil
                    }
                    return marks == expected
                }
            } catch {
                // 等不到的时候说出实际播了什么：少了哪一包、多了哪一包，不用再跑一遍去看。
                let actual = await played()
                XCTFail("\(what)：车机实际播出来的是 \(actual)，该是 \(expected)")
                throw error
            }
        }

        /// 手机在控制连接上说主声音归谁（真手机的 `modesChanged`）。
        func phoneSays(
            _ call: ScriptedCarPlayPhone.Call, mainAudio entity: CarPlayModes.Entity,
            permanently: CarPlayModes.Entity? = nil
        ) async throws {
            let status = try await phone.ask(
                call, "POST", uri: "/command",
                body: CarPlayModes.modesChanged(mainAudio: entity, permanently: permanently))
            XCTAssertEqual(status, 200)
        }

        /// 记录里「主声音」那个主题的每一笔，只留 `event`。
        func modes() -> [String] {
            notes.notes(about: "carplay.receiver.modes").map { $0["event"] ?? "" }
        }

        /// 在路上的都落了地：手机发出去的声音、画面，到车机的到了车机、该丢的丢了。装不上「数着等」的地方
        /// （Mac）再发一帧画面、等车机显示它来垫一下。
        func settled(_ call: ScriptedCarPlayPhone.Call, _ what: String) async throws {
            _ = await QuietPoint.shared.reached()
            let car = self.car
            let shown = await car.recorder.videoCount()
            try await call.sendFrame()
            try await waitUntil("\(what)：之后的画面到了车机") { await car.recorder.videoCount() > shown }
            _ = await QuietPoint.shared.reached()
        }

        func finish(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let run = self.run
            try await waitForWindDown(run, "\(what)：喊停后收尾", file: file, line: line)
            await phone.shutdown()
        }
    }

    /// 车机报永久失去 → 手机收到「把主声音拿走」；手机说照办了；之后它说主声音归它自己（用户按了
    /// 播放）→ 编排器恢复出声，手机接着放的那一包车机播了——重新声明了音乐，把车机别的音源顶掉（那是用户按
    /// 播放要的）。手机说照办之前那句「归我」、语音助手借走的那一句，都不算要回去。
    func testTheCarTakingTheSoundPausesThePhoneAndPressingPlayBringsItBack() async throws {
        let rig = Rig()
        let call = try await rig.casting()
        let music = try await rig.audioLine(call, type: 102, streamID: 0x61)
        try await music.send(Rig.sound(1))
        try await rig.playedBecomes([1], "被占之前")
        XCTAssertEqual(call.modeChanges, [], "声音好好的时候不发改模式的命令")

        await rig.car.changeAudioFocus(.lostPermanently)
        try await waitUntil("手机收到「把主声音拿走」") { call.modeChanges == [CarPlayModes.takeMainAudio()] }
        try await waitUntil("上层得知声音被占") { rig.audio.all.last == .displaced }
        // 手机还没说照办：这时它为别的事发来一句、里面主声音还写着归它——不能当成要回去了。
        try await rig.phoneSays(call, mainAudio: .controller)
        try await rig.phoneSays(call, mainAudio: .accessory)
        // 语音助手把主声音借走：此刻在手机手上，长期还是配件的——也不算。
        try await rig.phoneSays(call, mainAudio: .controller, permanently: .accessory)
        XCTAssertEqual(rig.modes(), ["take", "said", "said", "said"])
        XCTAssertEqual(rig.audio.all.last, .displaced, "到这里声音还是被占着")
        XCTAssertEqual(rig.notes.notes(about: "session.audio.returned").count, 0)

        try await rig.phoneSays(call, mainAudio: .controller)
        try await waitUntil("恢复了") { rig.notes.notes(about: "session.audio.returned").count == 1 }
        XCTAssertEqual(rig.notes.notes(about: "session.audio.returned").map { $0["by"] }, ["source"])
        XCTAssertEqual(rig.modes(), ["take", "said", "said", "said", "reclaimed"])
        // 记下「恢复了」到亿连那一头真的放行之间还隔着几步：等它们走完再出声（真手机紧跟着来的头几毫秒
        // 声音赶在放行之前到的话会被丢掉，这里只发一包，丢了就没有了）。
        try await rig.settled(call, "恢复之后")
        try await music.send(Rig.sound(2))
        try await rig.playedBecomes([1, 2], "按了播放之后")
        let (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        XCTAssertEqual(starts, 2, "重新声明了音乐")
        XCTAssertEqual(steals, 1, "用户按了播放：把声音从车机别的音源那里拿了回来")
        XCTAssertEqual(
            call.modeChanges, [CarPlayModes.takeMainAudio()], "手机自己要回去的，不用再发「放回去」")
        try await rig.finish("车机拿走声音、按播放回来")
    }

    /// 被占着的时候手机的音乐不发（它本该暂停了；没暂停也不发），播报照发；播报在响，对上层说的还是
    /// 「被占」，也不因此把音乐带回来。
    func testWhileTheCarHoldsTheSoundPromptsStillPlayAndTheMusicDoesNot() async throws {
        let rig = Rig()
        let call = try await rig.casting()
        let music = try await rig.audioLine(call, type: 102, streamID: 0x61)
        try await music.send(Rig.sound(1))
        try await rig.playedBecomes([1], "被占之前")
        await rig.car.changeAudioFocus(.lostPermanently)
        try await waitUntil("上层得知声音被占") { rig.audio.all.last == .displaced }

        try await music.send(Rig.sound(2))
        try await rig.settled(call, "被占着时的那一包音乐")
        let prompts = try await rig.audioLine(call, type: 101, streamID: 0x62)
        try await prompts.send(Rig.sound(3))
        try await prompts.send(Rig.sound(5))
        try await rig.playedBecomes([1, 3, 5], "被占着的时候只有播报")
        XCTAssertEqual(rig.audio.all.last, .displaced, "播报在响，对上层说的还是被占")
        XCTAssertEqual(rig.notes.notes(about: "session.audio.returned").count, 0)
        let (steals, ducks) = await (rig.car.mirror.audioFocusSteals, rig.car.mirror.audioDucksOfOtherSource)
        XCTAssertEqual(steals, 0, "播报没有把车机别的音源顶掉")
        XCTAssertEqual(ducks, 1, "只是把它压低了一下（播报声明了一次）")
        try await rig.finish("被占着时播报照发")
    }

    /// 被占着的时候来了电话、喊了一句语音助手：那是主声音那一路（流 100）上手机标明了 telephony /
    /// speechRecognition 的声音，照播报办——照发，车机只把它正在放的压低一下。之前静了多久都不算「音乐又
    /// 响了」；手机为此把主声音借走（长期还是配件的）也不算要回去。所以挂了电话，车机原来放的接着放，
    /// 音乐没有被永久要回来。
    func testACallOrTheVoiceAssistantWhileTheCarHoldsTheSoundIsHeardWithoutTakingTheSoundBack() async throws {
        let rig = Rig()
        let call = try await rig.casting()
        let music = try await rig.audioLine(call, type: 102, streamID: 0x61)
        try await music.send(Rig.sound(1))
        try await rig.playedBecomes([1], "被占之前")
        await rig.car.changeAudioFocus(.lostPermanently)
        try await waitUntil("手机收到「把主声音拿走」") { call.modeChanges == [CarPlayModes.takeMainAudio()] }
        try await waitUntil("上层得知声音被占") { rig.audio.all.last == .displaced }
        try await rig.phoneSays(call, mainAudio: .accessory)

        // 过了一阵来电话：手机把主声音借走，电话的声音在流 100 上。
        rig.clock.advance(by: .milliseconds(1500))
        try await rig.phoneSays(call, mainAudio: .controller, permanently: .accessory)
        let phoneCall = try await rig.audioLine(call, type: 100, streamID: 0x63, audioType: "telephony")
        try await phoneCall.send(Rig.sound(7))
        try await rig.playedBecomes([1, 7], "电话的声音出来了")
        // 挂了；又过了一阵喊了一句语音助手。
        try await rig.phoneSays(call, mainAudio: .accessory)
        rig.clock.advance(by: .milliseconds(1500))
        try await rig.phoneSays(call, mainAudio: .controller, permanently: .accessory)
        let assistant = try await rig.audioLine(
            call, type: 100, streamID: 0x64, audioType: "speechRecognition")
        try await assistant.send(Rig.sound(9))
        try await rig.playedBecomes([1, 7, 9], "语音助手的回答出来了")
        try await rig.settled(call, "两句都放完")

        XCTAssertEqual(rig.notes.notes(about: "session.audio.returned").count, 0, "音乐没有被要回来")
        XCTAssertEqual(rig.audio.all.last, .displaced, "对上层说的还是被占")
        XCTAssertEqual(call.modeChanges, [CarPlayModes.takeMainAudio()], "主声音还拿着，没有放回去")
        let (starts, steals, ducks) = await (
            rig.car.mirror.audioStartLog.filter { $0.type == .music }.count,
            rig.car.mirror.audioFocusSteals, rig.car.mirror.audioDucksOfOtherSource
        )
        XCTAssertEqual(starts, 1, "没有重新声明音乐")
        XCTAssertEqual(steals, 0, "车机正在放的没有被顶掉")
        XCTAssertGreaterThanOrEqual(ducks, 1, "只是把它压低了一下")
        try await rig.finish("被占着时来电话、喊语音助手")
    }

    /// 被占着的时候上层把 `setReceiverHoldsAudio(false)` 交回内容源（手机没有自己要回去，我们把主声音放回去）。
    func testResumingFromThePhoneGivesTheMainAudioBack() async throws {
        let rig = Rig()
        let call = try await rig.casting()
        await rig.car.changeAudioFocus(.lostPermanently)
        try await waitUntil("手机收到「把主声音拿走」") { call.modeChanges == [CarPlayModes.takeMainAudio()] }
        try await rig.phoneSays(call, mainAudio: .accessory)
        await rig.source.setReceiverHoldsAudio(false)
        try await waitUntil("手机收到「放回去」") {
            call.modeChanges == [CarPlayModes.takeMainAudio(), CarPlayModes.untakeMainAudio()]
        }
        XCTAssertEqual(rig.modes(), ["take", "said", "untake"])
        try await rig.finish("上层显式放回主声音")
    }

    /// 拿着主声音的时候手机挂了重新打进来。新的一通里它那头的模式是从头来的：新的事件通道上再说一遍
    /// 「拿走」，而且要它在这一通里再说一次照办才算数——新一通开头那句「主声音归我」不能当成它要回去了。
    func testAPhoneThatCallsAgainIsToldAgainAndMustAgreeAgain() async throws {
        let rig = Rig()
        let first = try await rig.casting()
        await rig.car.changeAudioFocus(.lostPermanently)
        try await waitUntil("手机收到「把主声音拿走」") { first.modeChanges == [CarPlayModes.takeMainAudio()] }
        try await rig.phoneSays(first, mainAudio: .accessory)
        await first.hangUp()

        let second = try await rig.phone.callAtTheAnnouncedSize()
        try await waitUntil("新的一通也收到「把主声音拿走」") {
            second.modeChanges == [CarPlayModes.takeMainAudio()]
        }
        try await rig.phoneSays(second, mainAudio: .controller)
        XCTAssertEqual(rig.notes.notes(about: "session.audio.returned").count, 0, "这一通里它还没说照办")
        XCTAssertEqual(rig.audio.all.last, .displaced)
        try await rig.phoneSays(second, mainAudio: .accessory)
        try await rig.phoneSays(second, mainAudio: .controller)
        try await waitUntil("恢复了") { rig.notes.notes(about: "session.audio.returned").count == 1 }
        XCTAssertEqual(rig.modes(), ["take", "said", "said", "said", "reclaimed"])
        try await rig.finish("手机重新打进来")
    }

    /// 手机把 `modesChanged` 发在事件口上（真手机至今都发在控制口上；参考实现两条通道都看）——一样认。
    func testModesSaidOnTheEventChannelCountTheSame() async throws {
        let rig = Rig()
        let call = try await rig.casting()
        await rig.car.changeAudioFocus(.lostPermanently)
        try await waitUntil("手机收到「把主声音拿走」") { call.modeChanges == [CarPlayModes.takeMainAudio()] }
        await call.sendEventRequest(
            "POST", "/command", cseq: 21,
            body: try BinaryPlist.serialize(CarPlayModes.modesChanged(mainAudio: .accessory)))
        await call.sendEventRequest(
            "POST", "/command", cseq: 22,
            body: try BinaryPlist.serialize(CarPlayModes.modesChanged(mainAudio: .controller)))
        try await waitUntil("恢复了") { rig.notes.notes(about: "session.audio.returned").count == 1 }
        XCTAssertEqual(rig.modes(), ["take", "said", "reclaimed"])
        // 应答是排进事件通道由写的那一头发的，和「恢复了」那一笔谁先谁后不一定：等它到。
        try await waitUntil("两条都照旧回了 200") { call.repliesToEventRequests.map(\.statusCode) == [200, 200] }
        try await rig.finish("事件口上说的")
    }

    /// 手机不认「把主声音拿走」（收了不照办，歌照放着）：这一条不靠它。被占的那一刻音乐正响着、接着响的
    /// 不发；停了一秒多又响（暂停之后再播、切歌）就重新声明，响的那一包车机播了。
    func testWithAPhoneThatIgnoresTheTakeMusicThatRestartsStillBringsTheSoundBack() async throws {
        let rig = Rig()
        let call = try await rig.casting()
        let music = try await rig.audioLine(call, type: 102, streamID: 0x61)
        try await music.send(Rig.sound(1))
        try await rig.playedBecomes([1], "被占之前")
        await rig.car.changeAudioFocus(.lostPermanently)
        try await waitUntil("手机收到「把主声音拿走」") { call.modeChanges == [CarPlayModes.takeMainAudio()] }
        try await waitUntil("上层得知声音被占") { rig.audio.all.last == .displaced }
        // 它不照办：不说主声音归谁，歌接着放。
        rig.clock.advance(by: .milliseconds(400))
        try await music.send(Rig.sound(2))
        try await rig.settled(call, "接着放的那一包")
        XCTAssertEqual(rig.notes.notes(about: "session.audio.returned").count, 0, "一直在响的不算重新开始")
        rig.clock.advance(by: .milliseconds(1200))
        try await music.send(Rig.sound(3))
        try await rig.playedBecomes([1, 3], "停了一秒多又响")
        XCTAssertEqual(
            rig.notes.notes(about: "session.audio.returned").map {
                "\($0["by"] ?? "") \($0["quietMs"] ?? "")"
            },
            ["restart 1200"])
        let (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        XCTAssertEqual(starts, 2, "重新声明了音乐")
        XCTAssertEqual(steals, 1)
        try await waitUntil("我们没等它来要：把主声音放回去") {
            call.modeChanges == [CarPlayModes.takeMainAudio(), CarPlayModes.untakeMainAudio()]
        }
        try await rig.finish("手机不认拿走")
    }

    /// 构造时把两头都关掉：和原来一样——车机报永久失去，不向手机发改模式的命令；手机说什么都不恢复；被占着
    /// 的时候音乐和播报都不发。手机发来的 `modesChanged` 照旧只回 200，但说了主声音归谁的那几句记下来了。
    func testTurnedOffItBehavesAsBefore() async throws {
        let rig = Rig(on: false)
        let call = try await rig.casting()
        let music = try await rig.audioLine(call, type: 102, streamID: 0x61)
        try await music.send(Rig.sound(1))
        try await rig.playedBecomes([1], "被占之前")
        await rig.car.changeAudioFocus(.lostPermanently)
        try await waitUntil("上层得知声音被占") { rig.audio.all.last == .displaced }
        try await rig.phoneSays(call, mainAudio: .accessory)
        try await rig.phoneSays(call, mainAudio: .controller)
        try await music.send(Rig.sound(2))
        try await rig.settled(call, "被占着时的那一包音乐")
        let prompts = try await rig.audioLine(call, type: 101, streamID: 0x62)
        try await prompts.send(Rig.sound(3))
        try await rig.settled(call, "被占着时的那一包播报")
        let played = await rig.played()
        XCTAssertEqual(played, [1], "被占着的时候什么声音都不发")
        XCTAssertEqual(call.modeChanges, [], "关着：不向手机发改模式的命令")
        XCTAssertEqual(rig.audio.all.last, .displaced)
        XCTAssertEqual(rig.notes.notes(about: "session.audio.returned").count, 0)
        XCTAssertEqual(rig.modes(), ["said", "said"], "手机说的那两句记下来了，别的没有")
        try await rig.finish("关着")
    }

    /// 车机占着声音时发生一次断线重连：新会话仍不抢音乐，但导航播报（流 101）和语音助手回复（流 100
    /// `speechRecognition`）照常发并压低车机音源，不会因为重连后误落进 `pauseAudio` 而彻底静音。
    func testPromptsAndVoiceAssistantStillPlayAfterReconnectWhileTheCarHoldsTheSound() async throws {
        let rig = Rig()
        let call = try await rig.casting()
        let music = try await rig.audioLine(call, type: 102, streamID: 0x61)
        try await music.send(Rig.sound(1))
        try await rig.playedBecomes([1], "被占之前")
        await rig.car.changeAudioFocus(.lostPermanently)
        try await waitUntil("上层得知声音被占") { rig.audio.all.last == .displaced }

        // 模拟链路闪断重连：新会话建立后仍处于被占态。
        let sentBefore = call.framesSent
        let beforeDrop = rig.clock.scheduledCount
        await rig.car.dropSession()
        try await rig.clock.firingZeroBackoffs(since: beforeDrop, "重连建起第二条会话") {
            rig.log.count("streaming") >= 2
        }
        // 重连后等手机收到关键帧请求并发出新关键帧；其间每步送一包持续播放中的音乐（间隔 < 1 秒），
        // 不触发「静默后再起播」自动恢复，并同时验证音乐持续被挡住。
        let steps = rig.clock.steps(of: .milliseconds(400), upTo: .seconds(5))
        try await waitUntil("重连后手机收到关键帧请求并发出新关键帧") {
            steps.next()
            try? await music.send(Rig.sound(2))
            return call.framesSent > sentBefore
        }
        try await waitUntil("重连后画面恢复") { await rig.car.recorder.videoCount() >= 2 }

        // 音乐仍然被挡住（不抢车机自己的收音机/音乐）。
        try await music.send(Rig.sound(2))
        try await rig.settled(call, "重连后被占着时的那一包音乐")
        // 导航播报和语音助手回复必须照常出声（内置声音路一次坐一条连接，逐路验证）。
        let prompts = try await rig.audioLine(call, type: 101, streamID: 0x62)
        try await prompts.send(Rig.sound(3))
        try await rig.playedBecomes([1, 3], "重连后被占期间导航播报照发")
        let assistant = try await rig.audioLine(
            call, type: 100, streamID: 0x64, audioType: "speechRecognition")
        try await assistant.send(Rig.sound(5))
        try await rig.playedBecomes([1, 3, 5], "重连后被占期间语音助手回复照发")
        XCTAssertEqual(rig.audio.all.last, .displaced, "播报在响，对上层说的还是被占")
        let steals = await rig.car.mirror.audioFocusSteals
        XCTAssertEqual(steals, 0, "没有抢回车机正在放的音源")
        try await rig.finish("被占着时重连后播报照发")
    }

    /// 继承被占态起投（`audioDisplaced: true`，自动重连或换格式重来走这条路）：
    /// 音乐先不出，导航播报照发；车机若主动还回焦点（`.gained`），音乐随即恢复。
    func testStartingWithInheritedDisplacementStillPlaysPromptsAndRecoversOnCarFocusGained() async throws {
        let rig = Rig(audioDisplaced: true)
        let call = try await rig.casting()
        try await waitUntil("起投即报被占") { rig.audio.all.last == .displaced }

        let music = try await rig.audioLine(call, type: 102, streamID: 0x61)
        try await music.send(Rig.sound(1))
        try await rig.settled(call, "继承被占态下的音乐")
        let prompts = try await rig.audioLine(call, type: 101, streamID: 0x62)
        try await prompts.send(Rig.sound(3))
        try await rig.playedBecomes([3], "继承被占态下导航播报照发，音乐不发")

        // 车机主动还回焦点：恢复音乐出声（若误落进 `.paused`，`.gained` 会被忽略）。
        await rig.car.changeAudioFocus(.gained)
        try await waitUntil("车机还回焦点，回到正常态") {
            rig.notes.notes(about: "session.audio.returned").last?["by"] == "receiver"
        }
        let musicAgain = try await rig.audioLine(call, type: 102, streamID: 0x65)
        try await musicAgain.send(Rig.sound(7))
        try await rig.playedBecomes([3, 7], "焦点回来后音乐恢复出声")
        try await rig.finish("继承被占态起投")
    }
}
