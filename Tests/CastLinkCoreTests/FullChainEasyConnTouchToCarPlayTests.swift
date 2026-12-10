import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 手机最近一次收到的触控 HID 报告，解读成「槽位:状态」：如 `0:down@476,168 1:up`。
/// 触控报告每槽 6 字节 `[槽位, 按下, xL, xH, yL, yH]`，两槽共 12 字节。
private func lastTouchState(_ phone: VirtualCarPlayPhone) async -> String? {
    let reports = await phone.commands.received.compactMap { value -> Data? in
        guard case .dict(let dict) = value, dict["type"] == .string("hidSendReport"),
            case .data(let report)? = dict["hidReport"], report.count == 12
        else { return nil }
        return report
    }
    guard let report = reports.last else { return nil }
    let bytes = [UInt8](report)
    return (0..<2).map { slot -> String in
        let base = slot * 6
        guard bytes[base + 1] != 0 else { return "\(slot):up" }
        let x = Int(bytes[base + 2]) | Int(bytes[base + 3]) << 8
        let y = Int(bytes[base + 4]) | Int(bytes[base + 5]) << 8
        return "\(slot):down@\(x),\(y)"
    }.joined(separator: " ")
}

/// 车机的控制通道，连上之后交给测试，由测试按步骤发触控包。
private actor ControlChannelBox {
    private var transport: (any Transport)?
    func set(_ transport: any Transport) { self.transport = transport }
    func get() -> (any Transport)? { transport }
}

/// 整机全链路（触控）：亿连车机的触控包（控制通道 0x20）→ `EasyConnReverseSink` → `SessionCoordinator` →
/// `CarPlayLoopbackSource` → 加密事件通道 → 虚拟 iPhone 收到的 HID 触控报告。
///
/// 车机这一侧是手写的最小车机（只做邀请应答、三通道回连、发 0x10 配置和触控包），不用仓库里的虚拟
/// 车机——它只会发一个写死的触控。用真车的屏参：请求 1908×672，手机应答的码流是 1904×672，
/// 视图居中，左右各留 2 像素。真车在线上发的坐标是「视图里的像素 − 留边偏移」（它多减了一次偏移，
/// 见 `EasyConnCapture.viewOffset`），发送端要把偏移加回去。
final class FullChainEasyConnTouchToCarPlayTests: XCTestCase {
    /// 这组屏参下视图的留边偏移：横向 (1908 − 1904) / 2，纵向没有。
    private static let viewOffsetX = 2

    /// 18 字节触控包：eventType 1 = 抬起 / 2 = 按下 / 3 = 移动。`x` / `y` 是手指在镜像视图内的像素；
    /// 像真车那样，写到线上的是减去留边偏移之后的值。
    private func touchPacket(type: UInt32, x: Int, y: Int, slot: Int) -> Data {
        var body = Data()
        body += EasyConnFraming.le(type, 2)
        body += EasyConnFraming.le(UInt32(x - Self.viewOffsetX), 2)
        body += EasyConnFraming.le(UInt32(y), 2)
        body += EasyConnFraming.le(UInt32(slot), 2)
        body += EasyConnFraming.le(0xBEEF, 2)  // keyCode：触控包里是未初始化的内容，接收端须忽略
        body += EasyConnFraming.le(0) + EasyConnFraming.le(0)
        return EasyConnFraming.control(EasyConnTouch.controlCommand, body)
    }

    func testCarTouchesReachThePhoneAsHIDReportsWithBothFingersAndPhases() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        // 最小车机：应答邀请 → 回连三条通道 → 发视频配置（真车的屏参）。
        let control = ControlChannelBox()
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 1908, height: 672))
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                // 真线端口/时序：业务 10922 两条（C2P/P2C）+ 控制 10711 + 视频 10710。
                guard let ch = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else {
                    return
                }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                await control.set(ch.ctrl)
            }
        }
        let sink = EasyConnReverseSink()

        // CarPlay 侧：回环内容源 + 虚拟 iPhone。
        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKeys = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKeys.publicKey])

        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        let peer = try XCTUnwrap(peers.first)
        let coordinator = SessionCoordinator()
        let pipeline = Task {
            try await coordinator.run(source: source, sink: sink, peer: peer, env: env)
        }
        defer { pipeline.cancel() }

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKeys.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 9)
        let startCode = Data([0, 0, 0, 1])
        var projected = false
        for _ in 0..<800 where !projected {
            do {
                try await phone.project(
                    env: env, host: "carplay-receiver", sps: Data([0x67, 0x42, 0x00, 0x1F, 0xAB]),
                    pps: Data([0x68, 0xCE, 0x3C, 0x80]),
                    frames: [startCode + Data([0x65, 0x88, 0x01])], closeMedia: false)
                projected = true
            } catch is TransportError {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        XCTAssertTrue(projected, "虚拟 iPhone 应能连上回环接收端")
        try await waitUntil("车机的控制通道已连上") { await control.get() != nil }
        let connected = await control.get()
        let ctrl = try XCTUnwrap(connected)

        /// 车机发一个触控包；随后等手机收到的最新触控报告变成预期的样子。
        func touch(
            _ type: UInt32, x: Int, y: Int, slot: Int, expect state: String, _ what: String,
            line: UInt = #line
        ) async throws {
            try await ctrl.send(touchPacket(type: type, x: x, y: y, slot: slot))
            try await waitUntil("\(what) → 手机收到 \(state)", line: line) {
                await lastTouchState(phone) == state
            }
        }

        // 码流视图 1904×672：手指在视图内的像素位置原样落到手机的 1904×672 画面上（逐像素对应）。
        try await touch(2, x: 476, y: 168, slot: 0, expect: "0:down@476,168 1:up", "第一指按下")
        try await touch(3, x: 952, y: 336, slot: 0, expect: "0:down@952,336 1:up", "第一指移动")
        try await touch(
            2, x: 1428, y: 504, slot: 1, expect: "0:down@952,336 1:down@1428,504", "第二指按下，第一指仍按着")
        try await touch(
            3, x: 1500, y: 504, slot: 1, expect: "0:down@952,336 1:down@1500,504", "第二指移动")
        try await touch(1, x: 952, y: 336, slot: 0, expect: "0:up 1:down@1500,504", "先抬第一指")
        try await touch(1, x: 1500, y: 504, slot: 1, expect: "0:up 1:up", "全部抬起")

        await source.stop()
    }
}
