import BinaryPlist
import CarLifeSink
import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 整机全链路（第四路径）：虚拟 iPhone 投 CarPlay → 回环源 → 协调器 → CarLifeSink →
/// 虚拟 CarLife 车机；反向触控经统一 InputEvent 回到 iPhone（HID 上报）。
final class FullChainCarPlayToCarLifeTests: XCTestCase {
    func testCarPlayFramesReachCarLifeCar() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        let car = VirtualCarLifeCar(screenWidth: 800, screenHeight: 480, fps: 30, frameTarget: 1)
        car.start(env: env)
        let sink = CarLifeSink()

        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKeys = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKeys.publicKey])

        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        let coordinator = SessionCoordinator()
        let pipeline = Task {
            try await coordinator.run(source: source, sink: sink, peer: peer, env: env)
        }

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKeys.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 21)
        let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let startCode = Data([0, 0, 0, 1])
        let idr = startCode + Data([0x65, 0x88, 0x01])
        // 先只握手（验证、SETUP、事件通道也连上），画面等车机要了再发。
        var ticket: VirtualCarPlayPhone.MediaTicket?
        for _ in 0..<800 where ticket == nil {
            do {
                ticket = try await phone.call(env: env, host: "carplay-receiver")
            } catch is TransportError {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        let call = try XCTUnwrap(ticket, "手机应当打得通")
        let media = try await fabric.connect(to: call.endpoint)

        // 车机说「开始投屏」之前到宿的画面，宿照规矩不发（`CarLifeSession.video`）；它说了之后宿向源要一个
        // 关键帧，源经事件通道转给手机（以前这一句发在事件通道建好之前，被悄悄丢了）。这部假手机不会自己再出
        // 第二个关键帧，所以那一个 IDR 等这一句到了再发：握完手当场发的话，它和
        // 车机的「开始投屏」谁先到宿是赛跑——车机那几条连接上的包晚到 30 毫秒就输，这一帧再也不来。
        try await waitUntil("车机开始投屏时要的关键帧到了手机") {
            await commandTypes(phone).contains("forceKeyFrame")
        }
        try await media.send(VirtualCarPlayPhone.configRecord(sps: sps, pps: pps))
        try await media.send(try VirtualCarPlayPhone.sealedRecord(idr, counter: 0, key: call.key))

        // 回环源先出一个只有参数集的帧，再出 IDR。CarLife 接收端把参数集记下、不单独发，
        // 随 IDR 一起发：车机收到的是一帧「参数集 + IDR」。
        try await waitUntil("IDR 到达 CarLife 车机") { await car.recorder.videoCount() >= 1 }
        let received = await car.recorder.frames.first
        guard case .video(let picture) = received else { return XCTFail("车机收到的不是视频帧") }
        XCTAssertEqual(picture.annexB, startCode + sps + startCode + pps + idr, "参数集在前，IDR 在后，同一帧里")

        // 车机触控 → 统一输入 → CarPlay 事件通道 HID 上报到手机。
        try await waitUntil("触控的 HID 上报到达手机") { await firstHIDReport(phone) != nil }
        let report = await firstHIDReport(phone)
        // 合并后 HID uuid 统一取 CarPlayReceiverInfo 单一真相（= CarPlayHID.touchUUID），不再是旧的 "castlink-touch"。
        XCTAssertEqual(report?["uuid"], .string(CarPlayHID.touchUUID))

        pipeline.cancel()
        await media.close()
        await phone.hangUp()
    }
}

/// 手机收到的各条命令的 `type`，按到的先后。
private func commandTypes(_ phone: VirtualCarPlayPhone) async -> [String] {
    await phone.commands.received.map { value -> String in
        if case .dict(let dict) = value, case .string(let type)? = dict["type"] { return type }
        return "?"
    }
}

/// 手机收到的命令里第一条 `hidSendReport`。不能按下标取「第一条命令」：车机开始投屏时要的关键帧
/// （`forceKeyFrame`）也走事件通道，可能排在触控上报之前。
private func firstHIDReport(_ phone: VirtualCarPlayPhone) async -> [String: BinaryPlist.Value]? {
    for value in await phone.commands.received {
        if case .dict(let dict) = value, dict["type"] == .string("hidSendReport") { return dict }
    }
    return nil
}
