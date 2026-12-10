import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import XCTest

@testable import Simulation

/// 触控的随机输入性质。
///
/// 车机在控制口上随便发一串触控——手指编号 0…12，按下、移动、抬起随便排，连没按下就抬起、按着又按下、
/// 编号超出 0–9 的都有。不管怎么排，上层收到的都要满足：
/// 1. 只有 0–9 号手指；
/// 2. 一根手指的移动、抬起只出现在它按下之后、抬起之前（没有凭空多出来的手指，也没有没有对应按下的抬起）；
/// 3. 同时按着的手指不超过 10 根；
/// 4. 车机把手指全抬起之后，上层那头一根也不剩；
/// 5. 和按规则算出来的一模一样，先后也一样（规则：编号不在 0–9 的整根丢掉；按下照送；移动、抬起只在这根手指
///    按着的时候送）。
///
/// 用带种子的随机数，种子固定（`CASTLINK_FUZZ_SEED=数字` 换一个）；失败时打出那一串触控，照着能重放。
final class EasyConnTouchPropertyTests: XCTestCase {
    private enum Kind: UInt32, CaseIterable {
        case up = 1
        case down = 2
        case move = 3
    }

    private struct Touch: CustomStringConvertible {
        let kind: Kind
        let slot: Int
        let x: Int
        let y: Int

        var description: String { "\(kind)#\(slot)" }
    }

    /// 18 字节触控包（同 `EasyConnMultiTouchTests`）：eventType 1 = 抬起 / 2 = 按下 / 3 = 移动。
    private func packet(_ touch: Touch) -> Data {
        var body = Data()
        body += EasyConnFraming.le(touch.kind.rawValue, 2)
        body += EasyConnFraming.le(UInt32(touch.x), 2)
        body += EasyConnFraming.le(UInt32(touch.y), 2)
        body += EasyConnFraming.le(UInt32(touch.slot), 2)
        body += EasyConnFraming.le(0, 2)
        body += EasyConnFraming.le(0) + EasyConnFraming.le(0)
        return EasyConnFraming.control(EasyConnTouch.controlCommand, body)
    }

    /// 按规则算上层该收到什么。
    private func expected(for gesture: [Touch]) -> [String] {
        var down: Set<Int> = []
        var out: [String] = []
        for touch in gesture where (0...9).contains(touch.slot) {
            switch touch.kind {
            case .down:
                down.insert(touch.slot)
                out.append("began \(touch.slot)")
            case .move:
                if down.contains(touch.slot) { out.append("moved \(touch.slot)") }
            case .up:
                if down.remove(touch.slot) != nil { out.append("ended \(touch.slot)") }
            }
        }
        return out
    }

    /// 手写车机握完手，把这一串触控依次发出去；返回上层收到的头 `count` 个触控。限时，不挂住。
    private func deliver(_ gesture: [Touch], expecting count: Int) async throws -> [String] {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2000, height: 800))
        let packets = gesture.map(packet)
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let channels = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else { return }
                try? await channels.ctrl.send(EasyConnFraming.control(0x10, config))
                for packet in packets { try? await channels.ctrl.send(packet) }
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

    func testAnySequenceOfTouchesLeavesTheUpperLayerConsistent() async throws {
        var generator = SeededGenerator()
        for round in 0..<40 {
            // 随便排的一串；然后车机把 0…12 号全抬起一遍；最后 0 号按下再抬起，当作「到这儿为止」的记号——
            // 前面要是有不该送的送上去了，上层收到的头这么多个里就对不上。
            var gesture = (0..<Int.random(in: 20...90, using: &generator)).map { _ in
                Touch(
                    kind: Kind.allCases.randomElement(using: &generator) ?? .down,
                    slot: Int.random(in: 0...12, using: &generator),
                    x: Int.random(in: 0..<2000, using: &generator),
                    y: Int.random(in: 0..<800, using: &generator))
            }
            gesture += (0...12).map { Touch(kind: .up, slot: $0, x: 10, y: 10) }
            gesture += [Touch(kind: .down, slot: 0, x: 5, y: 5), Touch(kind: .up, slot: 0, x: 5, y: 5)]

            let wanted = expected(for: gesture)
            let got = try await deliver(gesture, expecting: wanted.count)
            let what = "第 \(round) 轮：\(gesture)"
            XCTAssertEqual(got, wanted, what)

            // 不靠上面那份「按规则算的」，直接看收到的这一串自己站不站得住。
            var down: Set<Int> = []
            for item in got {
                let parts = item.split(separator: " ")
                guard parts.count == 2, let slot = Int(parts[1]) else {
                    XCTFail("认不出的一项「\(item)」：\(what)")
                    continue
                }
                XCTAssertTrue((0...9).contains(slot), "收到了 \(slot) 号手指：\(what)")
                switch parts[0] {
                case "began": down.insert(slot)
                case "moved": XCTAssertTrue(down.contains(slot), "\(slot) 号没按着却来了移动：\(what)")
                case "ended", "cancelled":
                    XCTAssertNotNil(down.remove(slot), "\(slot) 号没按着却来了抬起：\(what)")
                default: XCTFail("认不出的一项「\(item)」：\(what)")
                }
                XCTAssertLessThanOrEqual(down.count, 10, "同时按着的超过 10 根：\(what)")
            }
            XCTAssertEqual(down, [], "车机全抬起之后上层还有手指按着：\(what)")
        }
    }

    /// 上面那条用的「按规则算」自己先得对：拿几串手写的核一遍。
    func testTheRuleItself() {
        func touch(_ kind: Kind, _ slot: Int) -> Touch { Touch(kind: kind, slot: slot, x: 1, y: 1) }
        XCTAssertEqual(
            expected(for: [touch(.move, 2), touch(.up, 2), touch(.down, 2), touch(.move, 2), touch(.up, 2)]),
            ["began 2", "moved 2", "ended 2"])
        XCTAssertEqual(
            expected(for: [
                touch(.down, 10), touch(.down, 9), touch(.move, 12), touch(.up, 10), touch(.up, 9),
            ]),
            ["began 9", "ended 9"])
        XCTAssertEqual(
            expected(for: [touch(.down, 1), touch(.down, 1), touch(.up, 1), touch(.up, 1)]),
            ["began 1", "began 1", "ended 1"], "按着的时候又来一次按下：照送；抬起只送一次")
    }
}
