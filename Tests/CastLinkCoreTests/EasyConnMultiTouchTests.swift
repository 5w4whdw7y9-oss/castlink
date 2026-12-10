import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import XCTest

@testable import Simulation

/// 亿连侧多指触控：车机在控制通道为每根手指各发一个 0x20 包（slot 区分手指），
/// 会话必须把 slot 原样带成 `pointerID`，第二根手指不能被丢。
final class EasyConnMultiTouchTests: XCTestCase {

    private func captureConfig(width: Int, height: Int) -> Data {
        let config = EasyConnCapture.encode(
            EasyConnCapture.Config(width: width, height: height))
        return config
    }

    /// 18 字节触控包：eventType 1=UP / 2=DOWN / 3=MOVE。
    private func touchPacket(type: UInt32, x: Int, y: Int, slot: Int) -> Data {
        var body = Data()
        body += EasyConnFraming.le(type, 2)
        body += EasyConnFraming.le(UInt32(x), 2)
        body += EasyConnFraming.le(UInt32(y), 2)
        body += EasyConnFraming.le(UInt32(slot), 2)
        body += EasyConnFraming.le(0xBEEF, 2)  // keyCode：触控包里是未初始化内容，须被忽略
        body += EasyConnFraming.le(0) + EasyConnFraming.le(0)
        return EasyConnFraming.control(EasyConnTouch.controlCommand, body)
    }

    /// 手写车机握完手，在控制口上把 `gesture` 依次发出去；返回上层收到的头 `count` 个触控。
    /// 限时：少了就按条数不足失败，不挂在 `for await` 上。
    private func deliver(_ gesture: [Data], expecting count: Int) async throws -> [String] {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = captureConfig(width: 2000, height: 800)
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                for packet in gesture { try? await ch.ctrl.send(packet) }
            }
        }
        let sink = EasyConnReverseSink()
        let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: sink.id)
        let session = try await withTimeout("连上手写车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        let events = session.inputEvents
        let touches = try await withTimeout("上层收到 \(count) 个触控", seconds: 10) { () -> [String] in
            var seen: [String] = []
            for await event in events {
                if case .touch(let touch) = event { seen.append("\(touch.phase) \(touch.pointerID)") }
                if seen.count == count { break }
            }
            return seen
        }
        await session.teardown()
        return touches
    }

    /// 手指编号只收 0–9：编号 10 和更大的整根丢掉（按下、移动、抬起都不送），别的手指不受影响。
    func testFingersNumberedBeyondNineAreDropped() async throws {
        let gesture = [
            touchPacket(type: 2, x: 100, y: 400, slot: 10),
            touchPacket(type: 3, x: 110, y: 400, slot: 10),
            touchPacket(type: 2, x: 500, y: 400, slot: 9),
            touchPacket(type: 2, x: 300, y: 400, slot: 0xFFFF),
            touchPacket(type: 1, x: 110, y: 400, slot: 10),
            touchPacket(type: 1, x: 300, y: 400, slot: 0xFFFF),
            touchPacket(type: 1, x: 500, y: 400, slot: 9),
        ]
        // 被丢的那些都排在「9 号抬起」前面：要是有哪个送上去了，头两个就不是这样。
        let touches = try await deliver(gesture, expecting: 2)
        XCTAssertEqual(touches, ["began 9", "ended 9"])
    }

    /// 一根手指的事件只在它「按下」到「抬起」之间往上送：没按下过就来的移动和抬起、抬起之后又来的
    /// 移动和抬起，都丢掉——上层不会凭空多出一根手指，也不会收到没有对应按下的抬起。
    func testOnlyEventsBetweenAFingersDownAndUpGoThrough() async throws {
        let gesture = [
            touchPacket(type: 3, x: 100, y: 400, slot: 2),
            touchPacket(type: 1, x: 100, y: 400, slot: 2),
            touchPacket(type: 2, x: 500, y: 400, slot: 2),
            touchPacket(type: 3, x: 600, y: 400, slot: 2),
            touchPacket(type: 1, x: 600, y: 400, slot: 2),
            touchPacket(type: 3, x: 700, y: 400, slot: 2),
            touchPacket(type: 1, x: 700, y: 400, slot: 2),
            touchPacket(type: 2, x: 800, y: 400, slot: 3),
        ]
        let touches = try await deliver(gesture, expecting: 4)
        XCTAssertEqual(touches, ["began 2", "moved 2", "ended 2", "began 3"])
    }

    func testTwoFingerSequenceKeepsPointerIdentity() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = captureConfig(width: 2000, height: 800)
        let gesture = [
            touchPacket(type: 2, x: 500, y: 400, slot: 0),
            touchPacket(type: 2, x: 1500, y: 400, slot: 1),
            touchPacket(type: 3, x: 600, y: 400, slot: 0),
            touchPacket(type: 3, x: 1400, y: 400, slot: 1),
            touchPacket(type: 1, x: 1400, y: 400, slot: 1),
            touchPacket(type: 1, x: 600, y: 400, slot: 0),
        ]

        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else {
                    return
                }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                for packet in gesture { try? await ch.ctrl.send(packet) }
            }
        }

        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        // 限时收集：缺了哪根手指就按条数不足失败，而不是永久挂在 for await 上。
        let collector = Task { () -> [TouchEvent] in
            var touches: [TouchEvent] = []
            for await event in session.inputEvents {
                if case .touch(let touch) = event { touches.append(touch) }
                if touches.count == gesture.count { break }
            }
            return touches
        }
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            collector.cancel()
        }
        let touches = await collector.value
        timeout.cancel()
        XCTAssertEqual(
            touches.count, gesture.count,
            "应收到 \(gesture.count) 个触控事件，实际 \(touches.count)（第二根手指被丢？）")
        guard touches.count == gesture.count else { return await session.teardown() }

        func expect(
            _ index: Int, _ phase: TouchEvent.Phase, x: Double, finger: Int,
            line: UInt = #line
        ) {
            XCTAssertEqual(touches[index].phase, phase, line: line)
            XCTAssertEqual(touches[index].pointerID, finger, "第 \(index) 个事件的手指编号", line: line)
            XCTAssertEqual(touches[index].point.x, x, accuracy: 1e-9, line: line)
            XCTAssertEqual(touches[index].point.y, 0.5, accuracy: 1e-9, line: line)
        }
        XCTAssertEqual(touches.count, 6)
        expect(0, .began, x: 0.25, finger: 0)
        expect(1, .began, x: 0.75, finger: 1)
        expect(2, .moved, x: 0.30, finger: 0)
        expect(3, .moved, x: 0.70, finger: 1)
        expect(4, .ended, x: 0.70, finger: 1)
        expect(5, .ended, x: 0.30, finger: 0)
        await session.teardown()
    }
}
