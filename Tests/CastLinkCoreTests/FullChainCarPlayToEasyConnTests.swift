import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 整机全链路：虚拟 iPhone 投 CarPlay（AirPlay 配对+加密投屏流）→ CarPlayLoopbackSource →
/// SessionCoordinator → EasyConnReverseSink（真实 Fubs264 容器）→ 虚拟亿连车机。
/// 这是 CastLink 的核心命题：手机 CarPlay 画面最终出现在亿连车机上。
final class FullChainCarPlayToEasyConnTests: XCTestCase {
    func testCarPlayFramesReachEasyConnCar() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        // 亿连侧：虚拟车机 + 反向 Sink。
        // 车机收满两帧（关键帧、增量帧）就把触控回传发出来。
        let car = VirtualEasyConnCar(width: 2016, height: 756, fps: 30, pullCount: 2)
        car.start(env: env)
        // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
        let sink = EasyConnReverseSink(audioCushion: nil)

        // CarPlay 侧：回环内容源 + 虚拟 iPhone。
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKeys = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKeys.publicKey])

        // 编排整条链（阻塞到源流结束），放后台任务。
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        let coordinator = SessionCoordinator()
        let pipeline = Task {
            try await coordinator.run(source: source, sink: sink, peer: peer, env: env)
        }

        // 回环接收端由协调器启动，监听注册前连接会被拒 → 重试整个投屏会话
        // （不能用探测连接：runControl 会把第一个连接当成手机）。
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKeys.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 9)

        let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let startCode = Data([0, 0, 0, 1])
        let idr = startCode + Data([0x65, 0x88, 0x01])
        let delta = startCode + Data([0x41, 0x9A, 0x02])
        let pcm = Data((0..<24).map { UInt8($0) })
        var projected = false
        for _ in 0..<800 where !projected {
            do {
                // 媒体通道保持打开：持续投屏中，便于验证输入上行不被源流结束打断。
                try await phone.project(
                    env: env, host: "carplay-receiver", sps: sps, pps: pps,
                    frames: [idr, delta], closeMedia: false, audioPackets: [pcm])
                projected = true
            } catch is TransportError {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        XCTAssertTrue(projected, "虚拟 iPhone 应能连上回环接收端")

        // 车机应拉到 2 帧（IDR + 增量）。手机开流时单独发的那份参数集宿不发给车机：记下，补在关键帧前面。
        try await waitUntil { await car.recorder.videoCount() == 2 }
        var frames: [VideoFrame] = []
        for frame in await car.recorder.frames {
            if case .video(let video) = frame { frames.append(video) }
        }
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(
            frames[0].annexB, startCode + sps + startCode + pps + idr, "关键帧到车机时带着参数集（手机发的那个不带）")
        XCTAssertTrue(frames[0].keyframe)
        XCTAssertEqual(frames[1].annexB, delta)
        XCTAssertFalse(frames[1].keyframe)

        // 输入上行整链：车机触控(控制包 0x20) → EasyConn 会话 → 协调器 →
        // CarPlayLoopbackSource → 加密事件通道 → 手机收到 HID 上报。
        // HID uuid 统一取 CarPlayReceiverInfo 的单一真相（触控 = "2a2a2a2a"）。
        try await waitUntil("触控的 HID 上报到达手机") { await hidReport(phone, from: CarPlayHID.touchUUID) != nil }
        let report = await hidReport(phone, from: CarPlayHID.touchUUID)
        XCTAssertEqual(report?["type"], .string("hidSendReport"))
        XCTAssertNotNil(report?["hidReport"])

        // 音频整链：CarPlay 加密 RTP → 回环源解密 → 协调器 → EasyConn 业务通道 → 车机。
        try await waitUntil { await car.recorder.audioCount() == 1 }
        let audio = await car.recorder.frames.compactMap { frame -> AudioFrame? in
            if case .audio(let value) = frame { return value }
            return nil
        }
        XCTAssertEqual(audio.first?.payload, pcm, "PCM 载荷应原样到达车机")
        XCTAssertEqual(audio.first?.sampleRate, 48000)

        // 元信息整链：源 updateNowPlaying / updateNavHud → 协调器 → EasyConn sink →
        // 车机按真线格式解出（musicInfo 0x202B0 / appHud 0x20110）。对齐 CarPlay 的正在播放/导航能力。
        source.updateNowPlaying(
            NowPlayingInfo(status: 1, title: "歌名", artist: "歌手", lengthMillis: 1000))
        source.updateNavHud(NavHudInfo(naviIcon: 3, currentRoad: "人民路", nextRoad: "中山路"))
        try await waitUntil { await car.nowPlaying.count() >= 1 }
        try await waitUntil { await car.navHud.count() >= 1 }
        let np = await car.nowPlaying.infos.first
        XCTAssertEqual(np?.title, "歌名")
        XCTAssertEqual(np?.artist, "歌手")
        let nh = await car.navHud.infos.first
        XCTAssertEqual(nh?.currentRoad, "人民路")
        XCTAssertEqual(nh?.naviIcon, 3)

        // 输入上行（媒体键）整链：车机 play 键（btnEvent code 4160）→ EasyConn sink → 协调器 →
        // CarPlayLoopbackSource → iPhone 收到多媒体消费 HID（castlink-media）。对齐 CarPlay 切歌键能力。
        try await waitUntil {
            let cmds = await phone.commands.received
            return cmds.contains {
                if case .dict(let d) = $0 { return d["uuid"] == .string(CarPlayHID.mediaUUID) }
                return false
            }
        }

        pipeline.cancel()
    }
}

/// 手机收到的命令里，`uuid` 这个 HID 设备的第一条 `hidSendReport`。
///
/// 不能取「第一条命令」，也不能取「第一条 HID 上报」：车机开始投屏时要的关键帧（`forceKeyFrame`）也走事件
/// 通道；车机的触控走亿连的控制口、多媒体键走业务口，是两条连接，谁先到手机不一定——机器忙的时候
/// 多媒体键的上报排在触控前面过（120 遍里 1 次），那不是错。所以按设备找。
private func hidReport(
    _ phone: VirtualCarPlayPhone, from uuid: String
) async -> [String: BinaryPlist.Value]? {
    for value in await phone.commands.received {
        if case .dict(let dict) = value, dict["type"] == .string("hidSendReport"),
            dict["uuid"] == .string(uuid)
        {
            return dict
        }
    }
    return nil
}
