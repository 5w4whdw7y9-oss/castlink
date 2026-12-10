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

/// 手机收到的全部触控 HID 报告（12 字节：每槽 `[槽位, 按下, xL, xH, yL, yH]`），按到达顺序。
private func touchReports(_ phone: VirtualCarPlayPhone) async -> [[UInt8]] {
    await phone.commands.received.compactMap { value -> [UInt8]? in
        guard case .dict(let dict) = value, dict["type"] == .string("hidSendReport"),
            case .data(let report)? = dict["hidReport"], report.count == 12
        else { return nil }
        return [UInt8](report)
    }
}

/// 一份报告解读成 `0:down@476,168 1:up`。
private func describe(_ report: [UInt8]) -> String {
    (0..<2).map { slot -> String in
        let base = slot * 6
        guard report[base + 1] != 0 else { return "\(slot):up" }
        return "\(slot):down@\(position(report, slot: slot).x),\(position(report, slot: slot).y)"
    }.joined(separator: " ")
}

/// 报告里某个槽位的坐标字段（不管按没按下）。
private func position(_ report: [UInt8], slot: Int) -> (x: Int, y: Int) {
    let base = slot * 6
    return (
        Int(report[base + 2]) | Int(report[base + 3]) << 8, Int(report[base + 4]) | Int(report[base + 5]) << 8
    )
}

private actor ControlChannelBox {
    private var transport: (any Transport)?
    func set(_ transport: any Transport) { self.transport = transport }
    func get() -> (any Transport)? { transport }
}

/// 录下来的 46 条触控报文，原样回放：先核解析层，再贯通到 CarPlay HID。
final class EasyConnRealTouchReplayTests: XCTestCase {
    // MARK: - 解析层

    func testEveryRealPacketParsesToItsMeasuredFields() throws {
        var checked = 0
        for testCase in EasyConnTouchReplayFixture.cases {
            for packet in testCase.packets {
                let bytes = packet.bytes
                XCTAssertEqual(bytes.count, 26, testCase.name)
                XCTAssertEqual(
                    [UInt8](bytes.prefix(8)), [0x20, 0, 0x12, 0, 0, 0, 0, 0], "8 字节头：命令 0x20、体长 18")
                let parsed = EasyConnTouch.parseControlEvent(
                    EasyConnFraming.Packet(
                        command: EasyConnTouch.controlCommand, body: Data(bytes.dropFirst(8))))
                guard case .touch(let event)? = parsed else {
                    XCTFail("\(testCase.name)：应解析为触控，实际 \(String(describing: parsed))")
                    continue
                }
                let phase: EasyConnTouch.Event.Phase =
                    packet.phase == "down" ? .down : (packet.phase == "move" ? .move : .up)
                XCTAssertEqual(event.phase, phase, testCase.name)
                XCTAssertEqual(event.slot, packet.slot, testCase.name)
                // 解析保留线上原值：视图最左两列是 -2 / -1（接收端多减了一次偏移），加回偏移是映射那一步的事。
                XCTAssertEqual(event.x, packet.x, "\(testCase.name)：x 实测 \(packet.x)")
                XCTAssertEqual(event.y, packet.y, "\(testCase.name)：y 实测 \(packet.y)")
                checked += 1
            }
        }
        XCTAssertEqual(checked, 46, "夹具里的 46 条都要核到")
    }

    /// 旧的 10 字节单指格式同样按有符号读坐标；不加偏移时，负值在映射那一步贴到 0。
    func testLegacyTenByteTouchAlsoTreatsCoordinatesAsSigned() throws {
        var body = Data()
        body += EasyConnFraming.le(0, 2)  // 按下
        body += Data([0xFE, 0xFF])  // x = -2
        body += Data([0xFF, 0xFF])  // y = -1
        body += EasyConnFraming.le(0, 2)
        body += EasyConnFraming.le(0, 2)
        let parsed = EasyConnTouch.parse(EasyConnFraming.Packet(command: EasyConnTouch.command, body: body))
        let event = try XCTUnwrap(parsed)
        XCTAssertEqual(event.x, -2)
        XCTAssertEqual(event.y, -1)
        guard
            case .touch(let touch)? = EasyConnTouch.inputEvent(
                from: event, captureWidth: 100, captureHeight: 100)
        else { return XCTFail("应映射成触控") }
        XCTAssertEqual(touch.point.x, 0)
        XCTAssertEqual(touch.point.y, 0)
    }

    /// 核对「线上坐标 = 视图内坐标 − 留边偏移」这个推算：这八次点击在屏幕上注入的位置是已知的，
    /// 视图左缘在屏幕 x = 2，所以手指在视图内的列号是
    /// 「屏幕 x − 2」。按请求 1908×672、应答 1904×672 算出偏移，加回去之后必须正好是这个列号。
    func testMeasuredTapsMapBackToWhereTheFingerWas() throws {
        let requested = (
            width: EasyConnTouchReplayFixture.requestedWidth,
            height: EasyConnTouchReplayFixture.requestedHeight
        )
        let stream = (
            width: EasyConnTouchReplayFixture.streamWidth, height: EasyConnTouchReplayFixture.streamHeight
        )
        let view = EasyConnCapture.viewSize(
            requestedWidth: requested.width, requestedHeight: requested.height,
            streamWidth: stream.width, streamHeight: stream.height)
        let offset = EasyConnCapture.viewOffset(
            requestedWidth: requested.width, requestedHeight: requested.height,
            streamWidth: stream.width, streamHeight: stream.height)
        XCTAssertEqual(view.width, 1904)
        XCTAssertEqual(view.height, 672)
        XCTAssertEqual(offset.x, 2, "横向留边偏移 offsetX")
        XCTAssertEqual(offset.y, 0)

        // (夹具名, 屏幕上注入的 x, y)
        let taps: [(name: String, screenX: Int, screenY: Int)] = [
            ("surface_left_edge_0", 2, 0), ("surface_left_edge_1", 3, 0), ("top_left_origin", 4, 0),
            ("quarter_476_168", 480, 168), ("center_952_336", 956, 336), ("top_right_edge", 1905, 0),
            ("bottom_left_corner", 4, 671), ("bottom_right_corner", 1905, 671),
        ]
        for tap in taps {
            let down = EasyConnTouchReplayFixture.named(tap.name).packets[0]
            let parsed = EasyConnTouch.parseControl(
                EasyConnFraming.Packet(
                    command: EasyConnTouch.controlCommand, body: Data(down.bytes.dropFirst(8))))
            let event = try XCTUnwrap(parsed, tap.name)
            guard
                case .touch(let touch)? = EasyConnTouch.inputEvent(
                    from: event, captureWidth: view.width, captureHeight: view.height,
                    offsetX: offset.x, offsetY: offset.y)
            else {
                XCTFail("\(tap.name)：应映射成触控")
                continue
            }
            XCTAssertEqual(
                touch.point.x * Double(view.width), Double(tap.screenX - 2), accuracy: 1e-9,
                "\(tap.name)：屏幕 x=\(tap.screenX) 是视图第 \(tap.screenX - 2) 列")
            XCTAssertEqual(
                touch.point.y * Double(view.height), Double(tap.screenY), accuracy: 1e-9, tap.name)
        }
    }

    // MARK: - 贯通到 CarPlay HID

    func testRealGesturesReplayedThroughTheWholeChain() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        // 最小车机：应答邀请 → 按真线的端口与次序回连各通道 → 发视频配置（与实测相同：请求 1908×672）。
        let control = ControlChannelBox()
        let config = EasyConnCapture.encode(
            EasyConnCapture.Config(
                width: EasyConnTouchReplayFixture.requestedWidth,
                height: EasyConnTouchReplayFixture.requestedHeight))
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let channels = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else { return }
                try? await channels.ctrl.send(EasyConnFraming.control(0x10, config))
                await control.set(channels.ctrl)
            }
        }
        let sink = EasyConnReverseSink()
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

        /// 原样发一条真实报文，等手机收到的最新触控报告变成预期的样子。
        func replay(
            _ packet: EasyConnTouchReplayFixture.Packet, expect state: String, _ what: String,
            line: UInt = #line
        ) async throws {
            try await ctrl.send(packet.bytes)
            do {
                try await waitUntil("\(what) → 手机收到 \(state)", line: line) {
                    await touchReports(phone).last.map(describe) == state
                }
            } catch {
                let actual = await touchReports(phone).last.map(describe) ?? "还没有任何触控报告"
                XCTFail("\(what)：手机实际停在 \(actual)", line: line)
                throw error
            }
        }

        // 下面期望的坐标都是手指在视图内的真实位置 = 线上的 x + 2（接收端多减了一次留边偏移 2，发送端加回去）。
        // 夹具名里的数字是线上的值。

        // ---- 点在视图最左两列：接收端发的是 x = -2 / -1，还原成第 0 / 1 列，不能瞬移到右缘 ----
        for (name, state) in [
            ("surface_left_edge_0", "0:down@0,0 1:up"), ("surface_left_edge_1", "0:down@1,0 1:up"),
        ] {
            let tap = EasyConnTouchReplayFixture.named(name).packets
            try await replay(tap[0], expect: state, "\(name) 按下")
            try await replay(tap[1], expect: "0:up 1:up", "\(name) 抬起")
        }

        // ---- 四角与中心：码流视图内 1:1 ----
        for (name, state) in [
            ("top_left_origin", "0:down@2,0 1:up"), ("quarter_476_168", "0:down@478,168 1:up"),
            ("center_952_336", "0:down@954,336 1:up"), ("top_right_edge", "0:down@1903,0 1:up"),
            ("bottom_left_corner", "0:down@2,671 1:up"), ("bottom_right_corner", "0:down@1903,671 1:up"),
        ] {
            let tap = EasyConnTouchReplayFixture.named(name).packets
            try await replay(tap[0], expect: state, "\(name) 按下")
            try await replay(tap[1], expect: "0:up 1:up", "\(name) 抬起")
        }

        // ---- 单指滑动：16 条一口气发完，次序不乱，抬起在最后 ----
        let before = await touchReports(phone).count
        let swipe = EasyConnTouchReplayFixture.named("single_finger_swipe").packets
        for packet in swipe { try await ctrl.send(packet.bytes) }
        try await waitUntil("滑动的按下到达") { await touchReports(phone).count > before }
        try await waitUntil("滑动结束后抬起") {
            let reports = await touchReports(phone)
            return reports.count > before + 1 && reports.last.map(describe) == "0:up 1:up"
        }
        let swipeReports = Array(await touchReports(phone).dropFirst(before))
        let xs = swipeReports.filter { $0[1] != 0 }.map { position($0, slot: 0).x }
        XCTAssertEqual(xs.first, 202)
        XCTAssertEqual(xs, xs.sorted(), "滑动途中的位置只增不减")
        XCTAssertEqual(swipeReports.filter { $0[1] == 0 }.count, 1, "抬起只有一次")
        let swipeLift = position(try XCTUnwrap(swipeReports.last), slot: 0)
        XCTAssertEqual(swipeLift.x, 602, "抬起带的新位置（线上 600,400）要传到手机，不能停在最后一次移动的位置")
        XCTAssertEqual(swipeLift.y, 400)

        // ---- 双指，含实测到的怪癖：第一指抬起后，第二指再拖动接收端不发移动，最后的抬起带新坐标 ----
        let quirk = EasyConnTouchReplayFixture.named("two_finger_gesture_and_lift_quirk").packets
        try await replay(quirk[0], expect: "0:down@478,167 1:up", "第一指按下")
        try await replay(quirk[1], expect: "0:down@478,167 1:down@1002,400", "第二指按下")
        try await replay(quirk[2], expect: "0:down@478,167 1:down@1102,450", "第二指移动")
        try await replay(quirk[3], expect: "0:down@518,199 1:down@1102,450", "第一指移动")
        try await replay(quirk[4], expect: "0:down@518,199 1:down@1201,500", "第二指移动")
        try await replay(quirk[5], expect: "0:up 1:down@1201,500", "第一指抬起，第二指仍按着")
        try await replay(quirk[6], expect: "0:up 1:up", "第二指抬起：不卡键")
        let afterQuirk = await touchReports(phone)
        let quirkLift = position(try XCTUnwrap(afterQuirk.last), slot: 1)
        XCTAssertEqual(quirkLift.x, 1302, "中间没有移动报文，抬起带的新位置（线上 1300,520）不能丢")
        XCTAssertEqual(quirkLift.y, 520)

        // ---- 三指：CarPlay 的触控只有两个槽位，第三指不进报告，但不能影响前两指 ----
        let three = EasyConnTouchReplayFixture.named("three_finger_slots").packets
        try await replay(three[0], expect: "0:down@301,199 1:up", "第一指按下")
        try await replay(three[1], expect: "0:down@301,199 1:down@802,300", "第二指按下")
        let beforeThird = await touchReports(phone).count
        for packet in three[2...4] { try await ctrl.send(packet.bytes) }  // 第三指按下、移动、抬起
        try await replay(three[5], expect: "0:down@301,199 1:up", "第二指抬起")
        let duringThird = Array(await touchReports(phone).dropFirst(beforeThird).dropLast())
        XCTAssertTrue(
            duringThird.allSatisfy { describe($0) == "0:down@301,199 1:down@802,300" },
            "第三指的事件不该改变前两指的状态，实际 \(duringThird.map(describe))")
        try await replay(three[6], expect: "0:up 1:up", "第一指抬起")

        await source.stop()
    }
}
