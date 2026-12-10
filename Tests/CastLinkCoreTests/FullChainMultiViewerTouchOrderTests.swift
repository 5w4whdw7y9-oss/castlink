import BinaryPlist
import BrowserReceiver
import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 手机收到的全部触控 HID 报告里槽位 0 的状态，按到达顺序：按下时是 x 坐标，抬起时是 nil。
private func slotZeroTrace(_ phone: VirtualCarPlayPhone) async -> [Int?] {
    await phone.commands.received.compactMap { value -> Int?? in
        guard case .dict(let dict) = value, dict["type"] == .string("hidSendReport"),
            case .data(let report)? = dict["hidReport"], report.count == 12
        else { return nil }
        let bytes = [UInt8](report)
        return bytes[1] != 0 ? Int(bytes[2]) | Int(bytes[3]) << 8 : Int?.none
    }
}

/// 整机全链路（多观众 + 事件通道保序）：两位车机浏览器观众同时在线，一位快速拖动、另一位中途也来按。
/// 手机一侧要看到的是：只有先按下的那一位的手势，次序不乱，最后的位置不丢，抬起在最后。
final class FullChainMultiViewerTouchOrderTests: XCTestCase {
    func testRapidDragFromOneViewerArrivesInOrderWhileTheOtherIsIgnored() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        /// 接收端那个闸口一共收到几次「要关键帧」（发没发、并没并都算，每次当场记一笔）。
        let asks: @Sendable () -> Int = { notes.notes(about: "carplay.receiver.keyframe.asked").count }
        let listener = InMemoryBrowserListener()
        let sink = BrowserReceiverSink(nowMicros: { 1_000 }, makeListener: { _ in listener })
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

        // 两位观众。
        let first = listener.connectViewer()
        let second = listener.connectViewer()
        // 观众就绪以它自己收到的 pong 为准（同一位观众的消息按序处理）。不能数手机收到几次关键帧请求：
        // 两位观众几乎同时就绪时，事件通道会把排着队的重复请求合并成一条。
        for channel in [first, second] {
            let browser = VirtualCarBrowser(channel: channel)
            await browser.start()
            await browser.sendReady(decoder: "webcodecs")
            await browser.sendPing(t0: 1)
            try await waitUntil("观众就绪") { await browser.pongCount == 1 }
        }
        // 两位都是在开头那个关键帧之后才连上的：它还留在接收端手里，各自从它接上，不向手机要关键帧
        // （`BrowserJoinBacklog`）。

        func touches(_ channel: InMemoryBrowserChannel, _ points: String) async throws {
            try await channel.send(.text(Data(#"{"type":"touches","points":[\#(points)]}"#.utf8)))
        }

        // 第一位按下。
        try await touches(first, #"{"id":2,"x":0.25,"y":0.5}"#)
        try await waitUntil("第一位按下到达手机") { await slotZeroTrace(phone) == [480] }

        // 第二位中途按下、移动、抬起：都不该到手机。随后它自己开口要一次关键帧（页面的 `keyframe` 消息）——
        // 同一位观众的事件按序转发，这一次要到了接收端的闸口，就说明它前面那几条触摸已经过了仲裁。
        // 不能数手机收到几条：要了发不发由闸口定（上一次要的还没等来时再要的会并进上一次、不发，
        // `KeyframeChaser`）。闸口每收到一次都记一笔，数那个。
        let settled = asks()
        try await touches(second, #"{"id":2,"x":0.9,"y":0.9}"#)
        try await touches(second, #"{"id":2,"x":0.8,"y":0.9}"#)
        try await touches(second, "")
        try await second.send(.text(Data(#"{"type":"keyframe"}"#.utf8)))
        try await waitUntil("第二位的事件都已过仲裁") { asks() > settled }

        // 第一位一口气拖 40 步（不等手机），然后抬起。
        for step in 1...40 {
            let x = String(format: "%.2f", 0.25 + 0.01 * Double(step))
            try await touches(first, #"{"id":2,"x":\#(x),"y":0.5}"#)
        }
        try await touches(first, "")
        try await waitUntil("第一位抬起到达手机") { await slotZeroTrace(phone).last == .some(nil) }

        let trace = await slotZeroTrace(phone)
        let positions = trace.compactMap { $0 }
        XCTAssertEqual(trace.filter { $0 == nil }.count, 1, "只有最后一次抬起")
        XCTAssertEqual(positions.first, 480)
        XCTAssertEqual(positions.last, 1248, "拖动的最后位置（0.65 × 1920）不能丢——卡顿时可以合并中间的移动，但要留最新的")
        XCTAssertEqual(positions, positions.sorted(), "位置只增不减：事件通道上的次序没有乱")
        XCTAssertFalse(positions.contains(1728), "第二位（x = 0.9 × 1920）的触摸不该出现")
        XCTAssertFalse(positions.contains(1536), "第二位（x = 0.8 × 1920）的移动不该出现")

        // 第一位全部抬起后，第二位可以操作。
        try await touches(second, #"{"id":3,"x":0.9,"y":0.9}"#)
        try await waitUntil("轮到第二位") { await slotZeroTrace(phone).last == .some(1728) }

        await source.stop()
    }
}
