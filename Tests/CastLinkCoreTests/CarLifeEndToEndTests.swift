import CarLifeProtocol
import CarLifeSink
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// CarLife 路径端到端：poke 发现 → 车机反连三通道 → 认证 → 视频协商 → 投帧 → 触控/按键回传。
final class CarLifeEndToEndTests: XCTestCase {
    /// 等车机「开始投屏」：它开始收画面时会向手机要一个关键帧。
    ///
    /// 在那之前发的帧按 CarLife 的协议门控会被**丢弃**（`connect` 返回时只是协商完成，投屏未必已开始）。
    /// 真实管道里内容源会应这个请求补发 IDR；测试里每帧只发一次，所以必须先等到这个信号再发，
    /// 否则帧是否被丢取决于调度时序——这正是这两个用例过去偶发「等待超时」的原因。
    private func waitForStreamingStart(_ session: any SinkSession) async throws {
        try await withTimeout("车机开始投屏（请求关键帧）") {
            for await event in session.inputEvents where event == .keyframeRequest { return }
            throw WaitTimeout(description: "输入流在车机开始投屏前就结束了")
        }
    }

    func testCarLifeFlow() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        let car = VirtualCarLifeCar(screenWidth: 800, screenHeight: 480, fps: 60, frameTarget: 2)
        car.start(env: env)

        let sink = CarLifeSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        XCTAssertEqual(session.negotiated.width, 1920)
        XCTAssertEqual(session.negotiated.fps, 30, "车机要 60，被手机上限钳到 30")
        try await waitForStreamingStart(session)

        // 投 2 帧（关键帧带 SPS/PPS + IDR，再一帧增量）。
        let startCode = Data([0, 0, 0, 1])
        let sps = Data([0x67, 0x42, 0x00, 0x1F])
        let pps = Data([0x68, 0xCE, 0x3C])
        let idr = Data([0x65, 0x88, 0x01])
        let delta = Data([0x41, 0x9A, 0x02])
        try await session.send(
            .video(
                VideoFrame(
                    codec: .h264, annexB: startCode + sps + startCode + pps + startCode + idr,
                    ptsNanos: 0, keyframe: true)))
        try await session.send(
            .video(
                VideoFrame(codec: .h264, annexB: startCode + delta, ptsNanos: 0, keyframe: false))
        )
        try await waitUntil { await car.recorder.videoCount() == 2 }
        let frames = await car.recorder.frames.compactMap { frame -> VideoFrame? in
            if case .video(let video) = frame { return video }
            return nil
        }
        XCTAssertEqual(
            frames[0].annexB, startCode + sps + startCode + pps + startCode + idr,
            "4.x：关键帧带参数集")
        XCTAssertEqual(frames[1].annexB, startCode + delta)

        // 输入回传：开始投屏先要关键帧，然后按下(0.5,0.5) → 原地抬起 → 返回键。
        // 合并后的行为：虚拟车机发 down→up（同点），CarLifeSink 的 TouchSetTracker 推出
        // began→ended（原地抬起不产生多余 moved；ended 落在手指最后所在处，而非 (0,0)）。
        // 用 withTimeout 兜底：超时按失败而非挂死。
        let received = try await withTimeout("车机回传 3 个输入事件") {
            var events: [InputEvent] = []
            for await event in session.inputEvents {
                if event == .keyframeRequest { continue }  // 投屏门控的关键帧请求，单独机制
                events.append(event)
                if events.count == 3 { break }
            }
            return events
        }
        XCTAssertEqual(received.count, 3)
        guard case .touch(let down) = received[0] else { return XCTFail("应先收到按下") }
        XCTAssertEqual(down.phase, .began)
        XCTAssertEqual(down.point, NormalizedPoint(x: 0.5, y: 0.5))
        guard case .touch(let up) = received[1] else { return XCTFail("随后释放") }
        XCTAssertEqual(up.phase, .ended)
        XCTAssertEqual(up.point, NormalizedPoint(x: 0.5, y: 0.5), "抬起位置应是手指最后所在处")
        XCTAssertEqual(received[2], .key(KeyEvent(.back)))

        await session.teardown()
    }

    /// 双指捏合：车机每次上报全部触点，会话应推导出每根手指各自的相位与编号
    /// （以前只取第一个触点，第二根手指被丢，地图无法双指缩放）。
    func testCarLifeTwoFingerPinch() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        /// raw 触控载荷：4 字节大端 action + 每触点 [id, xHi, xLo, yHi, yLo]。
        func payload(action: Int, _ contacts: [(id: Int, x: Int, y: Int)]) -> Data {
            var data = Data([
                UInt8((action >> 24) & 0xFF), UInt8((action >> 16) & 0xFF),
                UInt8((action >> 8) & 0xFF), UInt8(action & 0xFF),
            ])
            for contact in contacts {
                data += Data([
                    UInt8(contact.id), UInt8(contact.x >> 8), UInt8(contact.x & 0xFF),
                    UInt8(contact.y >> 8), UInt8(contact.y & 0xFF),
                ])
            }
            return data
        }
        // 坐标系 = 协商出的 1920x1080。action：0 按下 / 2 移动 / 1 抬起 /
        // 5 追加按下 / 6 追加抬起（高 8 位 = 触点下标）。
        let script = [
            payload(action: 0, [(0, 480, 540)]),
            payload(action: 5 | (1 << 8), [(0, 480, 540), (1, 1440, 540)]),
            payload(action: 2, [(0, 576, 540), (1, 1344, 540)]),
            payload(action: 6 | (1 << 8), [(0, 576, 540), (1, 1344, 540)]),
            payload(action: 1, [(0, 576, 540)]),
        ]
        let car = VirtualCarLifeCar(frameTarget: 1, touchScript: script)
        car.start(env: env)

        let sink = CarLifeSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        let startCode = Data([0, 0, 0, 1])
        let keyframe = VideoFrame(
            codec: .h264,
            annexB: startCode + Data([0x67, 0x42, 0x00, 0x1F]) + startCode
                + Data([0x68, 0xCE, 0x3C]) + startCode + Data([0x65, 0x88, 0x01]),
            ptsNanos: 0, keyframe: true)
        // 车机要拉到 1 帧后才回传触控；投屏开始(98313)与我们的 connect 返回之间有竞态，
        // 首帧可能早于「开始投屏」而被门控丢弃。持续补发关键帧直到车机确实收到 1 帧，
        // 这样才确定性地把车机推进到触控回传阶段（而不是偶发 0 事件）。
        try await session.send(.video(keyframe))
        let frameDeadline = Date().addingTimeInterval(10)
        var framesAtCar = await car.recorder.videoCount()
        while framesAtCar == 0, Date() < frameDeadline {
            try await session.send(.video(keyframe))
            try await Task.sleep(nanoseconds: 10_000_000)
            framesAtCar = await car.recorder.videoCount()
        }
        XCTAssertGreaterThan(framesAtCar, 0, "车机应先收到画面帧才会回传触控")

        let collector = Task { () -> [TouchEvent] in
            var touches: [TouchEvent] = []
            for await event in session.inputEvents {
                if case .touch(let touch) = event { touches.append(touch) }
                if touches.count == 6 { break }
            }
            return touches
        }
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            collector.cancel()
        }
        let touches = await collector.value
        timeout.cancel()
        XCTAssertEqual(touches.count, 6, "应收到 6 个触控事件，实际 \(touches.count)")
        guard touches.count == 6 else { return await session.teardown() }
        func expect(
            _ index: Int, _ phase: TouchEvent.Phase, x: Double, finger: Int, line: UInt = #line
        ) {
            XCTAssertEqual(touches[index].phase, phase, line: line)
            XCTAssertEqual(touches[index].pointerID, finger, "第 \(index) 个事件的手指编号", line: line)
            XCTAssertEqual(touches[index].point.x, x, accuracy: 1e-9, line: line)
            XCTAssertEqual(touches[index].point.y, 0.5, accuracy: 1e-9, line: line)
        }
        expect(0, .began, x: 0.25, finger: 0)
        expect(1, .began, x: 0.75, finger: 1)
        expect(2, .moved, x: 0.30, finger: 0)
        expect(3, .moved, x: 0.70, finger: 1)
        expect(4, .ended, x: 0.70, finger: 1)
        expect(5, .ended, x: 0.30, finger: 0)
        await session.teardown()
    }

    /// 车机掉线：CarLife 会话应让 send 抛 closed（而不是把帧默默丢给死链路），
    /// 让上层 SessionCoordinator 去重连——与亿连侧同一机制。
    func testCarLifeSendThrowsAfterCarDisconnects() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualCarLifeCar(frameTarget: 1, disconnectAfterNegotiation: true)
        car.start(env: env)
        let sink = CarLifeSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        let startCode = Data([0, 0, 0, 1])
        let frame = VideoFrame(
            codec: .h264, annexB: startCode + Data([0x65, 0x88, 0x01]), ptsNanos: 0, keyframe: true)
        var threw = false
        for _ in 0..<2000 {
            do {
                try await session.send(.video(frame))
            } catch {
                threw = true
                break
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(threw, "车机掉线后 send 应抛错以触发重连")
        await session.teardown()
    }

    /// 虚拟车机按序读回包时跳过心跳（131074）：手机超过 1 秒没东西可发就会发一条，随时可能夹在两步握手之间。
    func testVirtualCarReaderSkipsHeartbeats() async throws {
        let fabric = InMemoryFabric()
        let listener = try fabric.listen(on: TransportEndpoint("phone:8240"))
        let carSide = try await fabric.connect(to: TransportEndpoint("phone:8240"))
        var accepted: (any Transport)?
        for await transport in listener.connections {
            accepted = transport
            break
        }
        let phoneSide = try XCTUnwrap(accepted)
        let reader = CarLifeChannelReader(transport: carSide, channel: 2)

        let heartbeat = try CarLifeFraming.encode(CarLifeMessage(channel: 2, id: 131_074))
        let reply = try CarLifeFraming.encode(CarLifeMessage(channel: 2, id: 65_544, payload: Data([8, 1])))
        try await phoneSide.send(heartbeat + heartbeat + reply + heartbeat)
        let first = try await withTimeout("心跳后面的那条回包", seconds: 10) { await reader.next() }
        XCTAssertEqual(first?.id, 65_544, "两条心跳被跳过，拿到的是回包")
        XCTAssertEqual(reader.heartbeats, 2)

        await phoneSide.close()
        let end = try await withTimeout("对面关了之后读到头", seconds: 10) { await reader.next() }
        XCTAssertNil(end, "连接结束")
        XCTAssertEqual(reader.heartbeats, 3, "回包后面的那条心跳也数到了")
        await listener.close()
    }

    /// 长稳 soak：100 帧（每 20 帧一个关键帧）按序到达车机，验证门控/分帧长会话正确。
    func testCarLifeSoak() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let total = 100
        let car = VirtualCarLifeCar(frameTarget: total)
        car.start(env: env)
        let sink = CarLifeSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        try await waitForStreamingStart(session)

        let startCode = Data([0, 0, 0, 1])
        let sps = Data([0x67, 0x42, 0x00, 0x1F])
        let pps = Data([0x68, 0xCE, 0x3C])
        var expected: [Data] = []
        for i in 0..<total {
            let keyframe = i % 20 == 0
            let nal = Data([keyframe ? 0x65 : 0x41, UInt8(i & 0xFF), UInt8(i >> 8)])
            let annexB =
                keyframe
                ? startCode + sps + startCode + pps + startCode + nal
                : startCode + nal
            expected.append(annexB)
            try await session.send(
                .video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: keyframe)))
            if i % 8 == 7 { await Task.yield() }
        }
        try await waitUntil("车机收齐 \(total) 帧") { await car.recorder.videoCount() == total }
        let frames = await car.recorder.frames.compactMap { frame -> VideoFrame? in
            if case .video(let video) = frame { return video }
            return nil
        }
        for (index, frame) in frames.enumerated() {
            XCTAssertEqual(frame.annexB, expected[index], "第 \(index) 帧应按序且字节一致")
        }
        await session.teardown()
    }
}
