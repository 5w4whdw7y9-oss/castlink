import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 内容源同时出几路声音（`AudioFrame.Lane`），采样率、声道数各不相同：亿连宿各放各的。
///
/// 车机那头每种声音类型有自己的播放器，照声明的格式放。虚拟车机照这个记：
/// 放出来的每一包带着它那个播放器声明的采样率和声道数，所以这里看的是车机那头的结果——每一路的声音是不是
/// 照它自己的格式放出来的。照错的格式放就是变调。
final class EasyConnAudioLanesTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        let notes = RecordingNotes()
        // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
        let sink = EasyConnReverseSink(audioCushion: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        init() {
            // 视频帧从不供给：车机一直在拉帧，会话一直活着。
            car = VirtualEasyConnCar(pullCount: 1, reconnectable: true)
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes)
            car.start(env: env)
        }

        func connect() async throws -> any SinkSession {
            let (sink, peer, env) = (self.sink, self.peer, self.env)
            return try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
        }

        /// 送一包声音（载荷的第一个字节就是它的编号）。
        func play(
            _ index: UInt8, _ lane: AudioFrame.Lane, rate: Int, channels: Int, on session: any SinkSession
        ) async throws {
            let frame = AudioFrame(
                encoding: .pcm, payload: Data([index, 0, 0, 0]), ptsNanos: 0, sampleRate: rate,
                channels: channels, lane: lane)
            try await session.send(.audio(frame))
        }

        func played(_ count: Int, _ what: String) async throws {
            let car = self.car
            do {
                try await waitUntil(what, timeoutSeconds: 10) { await car.recorder.audioCount() == count }
            } catch {
                XCTFail("\(what)：等 \(count) 包，车机放出来的是 \(await heard())")
                throw error
            }
        }

        /// 车机放出来的每一包：编号、照什么格式放的，按先后。
        func heard() async -> [String] {
            await car.recorder.frames.compactMap { frame in
                guard case .audio(let audio) = frame else { return nil }
                return "\(audio.payload.first ?? 0)@\(audio.sampleRate)/\(audio.channels)"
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
    }

    /// 音乐（48k 双声道）和另一路（24k 单声道）穿插着来：车机上各照各的格式放。
    ///
    /// 改之前：两路都当「音乐」发，格式只按第一帧声明一次——另一路的包被车机照 48k 双声道放，快了四倍，
    /// 变调。
    func testTwoLanesWithDifferentFormatsEachPlayInTheirOwn() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        for index in UInt8(0)..<4 {
            try await rig.play(index, .main, rate: 48000, channels: 2, on: session)
            try await rig.play(100 + index, .alternate, rate: 24000, channels: 1, on: session)
        }
        try await rig.played(8, "两路的包都放出来了")
        let heard = await rig.heard()
        XCTAssertEqual(
            heard.filter { $0.hasSuffix("@48000/2") }, ["0@48000/2", "1@48000/2", "2@48000/2", "3@48000/2"],
            "主声音照 48k 双声道放，一包不少、次序不乱")
        XCTAssertEqual(
            heard.filter { $0.hasSuffix("@24000/1") },
            ["100@24000/1", "101@24000/1", "102@24000/1", "103@24000/1"],
            "另一路照它自己的 24k 单声道放")
        let declared = await rig.declared()
        XCTAssertEqual(declared, ["音乐 48000/2", "播报 24000/1"], "各声明各的声音类型和格式，各一次")
        let mirror = rig.car.mirror
        let (refused, discarded) = await (mirror.audioStartsRefused, mirror.audioPacketsDiscarded)
        XCTAssertEqual(refused, 0)
        XCTAssertEqual(discarded, 0)
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.audio.declared").map {
                "\($0["type"] ?? "") \($0["lane"] ?? "") \($0["sampleRate"] ?? "")/\($0["channels"] ?? "")"
            }, ["music main 48000/2", "tts alternate 24000/1"])
        await session.teardown()
    }

    /// 主声音换了格式（48k 的那一路停了，44.1k 的另一档开始响）：车机上新的照新格式放。
    ///
    /// 手机这头先停掉这种类型、再按新格式声明：真接收端上不先停的话，再来的声明它不认，播放器不换，
    /// 新的声音照旧格式放（实测；虚拟车机照这个做，记在 `audioStartsRefused`）。新格式的帧连着来够数才换，
    /// 扣着的几帧一帧不少。
    func testTheMainSoundChangingItsFormatPlaysInTheNewOne() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        for index in UInt8(0)..<3 {
            try await rig.play(index, .main, rate: 48000, channels: 2, on: session)
        }
        try await rig.played(3, "48k 的三包放出来了")
        for index in UInt8(10)..<17 {
            try await rig.play(index, .mainHigh, rate: 44100, channels: 2, on: session)
        }
        try await rig.played(10, "44.1k 的七包也放出来了")
        let heard = await rig.heard()
        XCTAssertEqual(
            heard,
            [
                "0@48000/2", "1@48000/2", "2@48000/2", "10@44100/2", "11@44100/2", "12@44100/2", "13@44100/2",
                "14@44100/2", "15@44100/2", "16@44100/2",
            ])
        let declared = await rig.declared()
        XCTAssertEqual(declared, ["音乐 48000/2", "音乐 44100/2"])
        let mirror = rig.car.mirror
        let (refused, stops, discarded) = await (
            mirror.audioStartsRefused, mirror.audioStops, mirror.audioPacketsDiscarded
        )
        XCTAssertEqual(refused, 0, "先停再声明：车机认")
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(discarded, 0)
        await session.teardown()
    }

    /// 主声音的两档同时在响（格式不一样的包夹着来）：留在先响的那一档上，另一档的丢掉，记一笔。
    /// 来回重新声明的话，车机上两档都没法听。
    func testTwoMainLanesAtOnceStayOnTheOneInUseAndSaySo() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        for index in UInt8(0)..<8 {
            try await rig.play(index, .main, rate: 48000, channels: 2, on: session)
            try await rig.play(100 + index, .mainHigh, rate: 44100, channels: 2, on: session)
        }
        // 最后再来一包先响的那一档：它放出来的时候，前面夹着的那一包已经被处理过了。
        try await rig.play(8, .main, rate: 48000, channels: 2, on: session)
        try await rig.played(9, "先响的那一档九包都放出来了")
        let heard = await rig.heard()
        XCTAssertEqual(heard, (0...8).map { "\($0)@48000/2" })
        let declared = await rig.declared()
        XCTAssertEqual(declared, ["音乐 48000/2"], "没有来回重新声明")
        let skipped = rig.notes.notes(about: "easyconn.audio.skipped")
        XCTAssertEqual(skipped.count, 1, "记一笔，不是每丢一包记一笔")
        XCTAssertEqual(skipped.first?["lane"], "mainHigh")
        XCTAssertEqual(skipped.first?["sampleRate"], "44100")
        XCTAssertEqual(skipped.first?["playingSampleRate"], "48000")
        await session.teardown()
    }

    /// 会话收尾：声明过的每种类型各停一次。
    func testEndingTheSessionStopsEveryDeclaredType() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        try await rig.play(0, .main, rate: 48000, channels: 2, on: session)
        try await rig.play(1, .alternate, rate: 24000, channels: 1, on: session)
        try await rig.played(2, "两路各放出一包")
        await session.teardown()
        let mirror = rig.car.mirror
        try await waitUntil("车机收到两个 AudioStop", timeoutSeconds: 10) { await mirror.audioStops == 2 }
    }
}
