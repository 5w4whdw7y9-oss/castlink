import BinaryPlist
import BrowserReceiver
import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 手机最近一次收到的触控 HID 报告，解读成「槽位:状态」：如 `0:down@480,540 1:up`。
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

/// 两条线的交汇处：车机浏览器里的触摸 → `BrowserReceiverSink` → `SessionCoordinator` →
/// `CarPlayLoopbackSource` → 加密事件通道 → 虚拟 iPhone 收到的 HID 触控报告。
///
/// 浏览器给的触点 id 不是「第几根手指」：实测 Chrome 鼠标恒为 1，触摸从 2 起每按一次递增。CarPlay 的
/// 触控 HID 只有 0、1 两个槽位。合并之前，一侧把浏览器 id 原样当槽位用，另一侧只认 0/1——整条链上
/// 触摸屏的每一次触摸都会被静默丢掉，而两侧各自的单测都是绿的。所以这条用例必须贯通两侧来写。
final class FullChainBrowserTouchToCarPlayTests: XCTestCase {
    func testChromeStyleTouchesDriveCarPlayHIDSlots() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        // 浏览器侧：内存里的观众接入口 + 浏览器 Sink（协商 1920x1080）。
        let listener = InMemoryBrowserListener()
        let sink = BrowserReceiverSink(nowMicros: { 1_000 }, makeListener: { _ in listener })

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
                    frames: [startCode + Data([0x65, 0x88, 0x01]), startCode + Data([0x41, 0x9A, 0x02])],
                    closeMedia: false)
                projected = true
            } catch is TransportError {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        XCTAssertTrue(projected, "虚拟 iPhone 应能连上回环接收端")

        // 一位观众（车机浏览器）接入。
        let channel = listener.connectViewer()
        let browser = VirtualCarBrowser(channel: channel)
        await browser.start()
        await browser.sendReady(decoder: "webcodecs")

        /// 浏览器上报当前全部触点；随后等手机收到的最新触控报告变成预期的样子。
        func touch(_ points: String, expect state: String, _ what: String, line: UInt = #line) async throws {
            try await channel.send(.text(Data(#"{"type":"touches","points":[\#(points)]}"#.utf8)))
            try await waitUntil("\(what) → 手机收到 \(state)", line: line) {
                await lastTouchState(phone) == state
            }
        }

        // 单指（Chrome 的第一次触摸 id 是 2）：必须落在槽位 0。
        try await touch(#"{"id":2,"x":0.25,"y":0.5}"#, expect: "0:down@480,540 1:up", "第一次触摸按下")
        try await touch(#"{"id":2,"x":0.5,"y":0.5}"#, expect: "0:down@960,540 1:up", "拖动")
        try await touch("", expect: "0:up 1:up", "抬起")

        // 再按一次：Chrome 的 id 递增成 3，仍然必须是槽位 0。
        try await touch(#"{"id":3,"x":0.75,"y":0.25}"#, expect: "0:down@1440,270 1:up", "第二次触摸按下")

        // 第二根手指（id 4）同时按下：槽位 1；报告里第一根手指仍然按着。
        try await touch(
            #"{"id":3,"x":0.75,"y":0.25},{"id":4,"x":0.125,"y":0.75}"#,
            expect: "0:down@1440,270 1:down@240,810", "第二根手指按下")
        try await touch(
            #"{"id":3,"x":0.75,"y":0.25},{"id":4,"x":0.25,"y":0.75}"#,
            expect: "0:down@1440,270 1:down@480,810", "第二根手指移动，第一根不能被报成抬起")

        // 先抬第一根：槽位 0 抬起，第二根仍在槽位 1。
        try await touch(#"{"id":4,"x":0.25,"y":0.75}"#, expect: "0:up 1:down@480,810", "抬起第一根")
        try await touch("", expect: "0:up 1:up", "全部抬起")

        await source.stop()
    }
}
