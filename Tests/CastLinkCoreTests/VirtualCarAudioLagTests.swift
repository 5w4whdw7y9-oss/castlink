import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 虚拟车机记的「声音滞后量」（`car.audioPlayout()`）：真的亿连宿把声音发过去，车机照真车的排队规则算
/// 已经收下、还没放出来的声音有多长。时间走虚拟时钟；一包 20 毫秒（48 千赫立体声 16 位，3840 字节）。
final class VirtualCarAudioLagTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let car: VirtualEasyConnCar
        // 这里只看声音：判活关掉（车机不发心跳，钟一走就是好几秒）。起播前垫的那段静音也关掉——这几条量的是
        // 车机自己的排队规则，手机发多少它就得收到多少。
        let sink = EasyConnReverseSink(audioCushion: nil, livenessTimeout: nil)

        init(audioQueueLimit: Int = CarAudioPlayout.defaultQueueLimit) {
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, audioQueueLimit: audioQueueLimit)
            car.start(
                env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric.host("car")))
        }

        func connect() async throws -> any SinkSession {
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
            let (sink, peer) = (sink, DiscoveredPeer(id: "car:10930", name: "车机", sinkID: sink.id))
            return try await withTimeout("连上虚拟车机", seconds: 10) { try await sink.connect(to: peer, env: env) }
        }

        /// 等车机把到目前为止发过去的包都处理了（收下的加上丢掉的），收下的也都进了播放器（`recorder`）。
        ///
        /// 车机每收下一包是先记账（`audioPlayout()` 读的那份）、再把它交给播放器——播放器是另一个 actor，隔着
        /// 一跳。只看账的话，最后收下的那一包可能还没进播放器：紧接着去数播放器里有几包，会少一包（内核包整包
        /// 挤着跑时撞到过 199 对 200；把车机「交给播放器」那一步拖慢 40 毫秒，每一遍都是 199）。
        func processed(_ count: Int) async throws {
            let car = self.car
            try await waitUntil("车机处理了 \(count) 包声音", timeoutSeconds: 10) {
                let report = car.audioPlayout()
                guard report.acceptedPackets + report.droppedByFullQueue == count else { return false }
                return await car.recorder.audioCount() == report.acceptedPackets
            }
        }
    }

    /// 20 毫秒的一包声音。44.1 千赫时是 3528 字节。
    private func sound(_ index: Int, sampleRate: Int = 48000) -> MediaFrame {
        var payload = Data(repeating: UInt8(truncatingIfNeeded: index), count: sampleRate / 50 * 4)
        payload[0] = UInt8(truncatingIfNeeded: index >> 8)
        return .audio(
            AudioFrame(
                encoding: .pcm, payload: payload, ptsNanos: Int64(index) * 20_000_000, sampleRate: sampleRate,
                channels: 2))
    }

    /// 按实时节奏发：滞后量在一个包长以内。发送卡了 1 秒之后把攒着的 50 包一口气补发：车机不跳过，
    /// 滞后量从此停在 1 秒——之后再按实时发也回不去。
    func testABacklogSentAfterAStallShowsUpAsLagThatNeverGoesAway() async throws {
        let rig = Rig()
        XCTAssertEqual(rig.car.audioPlayout().lag, .milliseconds(0), "还没有会话")
        let session = try await rig.connect()
        var sent = 0
        for _ in 0..<50 {
            rig.clock.advance(by: .milliseconds(20))
            try await session.send(sound(sent))
            sent += 1
            try await rig.processed(sent)
        }
        var report = rig.car.audioPlayout()
        XCTAssertEqual(report.lag, .milliseconds(20))
        XCTAssertEqual(report.peakLag, .milliseconds(20))
        XCTAssertEqual(report.underruns, 0)
        XCTAssertEqual(report.droppedByFullQueue, 0)

        rig.clock.advance(by: .seconds(1))
        for _ in 0..<50 {
            try await session.send(sound(sent))
            sent += 1
        }
        try await rig.processed(sent)
        report = rig.car.audioPlayout()
        XCTAssertEqual(report.lag, .seconds(1), "补发了 1 秒的旧声音")
        XCTAssertEqual(report.underruns, 1, "卡住的那一秒断了一次音")
        XCTAssertEqual(report.silence, .milliseconds(980), "卡住之前的最后一包放完（20 毫秒）之后空着")

        rig.car.resetAudioLagPeak()
        for _ in 0..<100 {
            rig.clock.advance(by: .milliseconds(20))
            try await session.send(sound(sent))
            sent += 1
            try await rig.processed(sent)
        }
        report = rig.car.audioPlayout()
        XCTAssertEqual(report.lag, .milliseconds(1000), "又按实时发了 2 秒：还是晚 1 秒")
        XCTAssertEqual(report.peakLag, .milliseconds(1000))
        XCTAssertEqual(report.underruns, 1)
        let recorded = await rig.car.recorder.audioCount()
        XCTAssertEqual(recorded, 200, "一包没丢")
        await session.teardown()
    }

    /// 队列满了之后到的包车机直接丢掉：它们不进播放器（`recorder` 里没有），记在 `droppedByFullQueue`。
    /// 一包多长按 AudioStart 里说的格式算（这里是 44.1 千赫）。会话断了，播放器清空。
    func testPacketsBeyondTheQueueLimitNeverReachThePlayer() async throws {
        let rig = Rig(audioQueueLimit: 20)
        let session = try await rig.connect()
        for index in 0..<30 { try await session.send(sound(index, sampleRate: 44100)) }
        try await rig.processed(30)
        var report = rig.car.audioPlayout()
        XCTAssertEqual(report.acceptedPackets, 20)
        XCTAssertEqual(report.droppedByFullQueue, 10)
        XCTAssertEqual(report.lag, .milliseconds(400))
        let recorded = await rig.car.recorder.frames.compactMap { frame -> UInt8? in
            guard case .audio(let audio) = frame else { return nil }
            return audio.payload.last
        }
        XCTAssertEqual(recorded, (0..<20).map { UInt8($0) }, "收下的是先到的 20 包")

        rig.clock.advance(by: .milliseconds(100))
        XCTAssertEqual(rig.car.audioPlayout().lag, .milliseconds(300))
        await session.teardown()
        let car = rig.car
        try await waitUntil("会话断了，播放器清空") { car.audioPlayout().lag == .milliseconds(0) }
        report = rig.car.audioPlayout()
        XCTAssertEqual(report.played, .milliseconds(100), "清掉的没有放出来")
    }
}
