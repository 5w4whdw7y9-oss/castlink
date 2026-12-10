import CastLinkCore
import XCTest

/// 触控裁决（纯状态机）：同一时刻只让一头操作。
final class TouchArbiterTests: XCTestCase {
    private enum Side: Hashable, Sendable { case car, preview }

    private func finger(
        _ phase: TouchEvent.Phase, _ slot: Int = 0, x: Double = 0.5, y: Double = 0.5
    ) -> TouchEvent {
        TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: y), pointerID: slot)
    }

    private func touch(
        _ phase: TouchEvent.Phase, _ slot: Int = 0, x: Double = 0.5, y: Double = 0.5
    ) -> InputEvent {
        .touch(finger(phase, slot, x: x, y: y))
    }

    func testTheSideThatTouchesFirstHoldsControlUntilAllItsFingersLift() {
        var arbiter = TouchArbiter<Side>()
        XCTAssertNil(arbiter.owner)
        XCTAssertTrue(arbiter.isIdle)

        XCTAssertTrue(arbiter.admit(touch(.began), from: .car))
        XCTAssertEqual(arbiter.owner, .car)
        XCTAssertFalse(arbiter.isIdle)
        XCTAssertFalse(arbiter.admit(touch(.began), from: .preview), "别人正按着：不转发")
        XCTAssertFalse(arbiter.admit(touch(.moved), from: .preview))
        XCTAssertTrue(arbiter.admit(touch(.moved), from: .car))
        XCTAssertFalse(arbiter.admit(touch(.ended), from: .preview), "被挡住的那次触摸，抬起也不转发")
        XCTAssertTrue(arbiter.admit(touch(.ended), from: .car))
        XCTAssertNil(arbiter.owner, "手指全抬起：操作权让出来")

        XCTAssertTrue(arbiter.admit(touch(.began), from: .preview), "前一头全部抬起后，轮到下一头")
        XCTAssertEqual(arbiter.owner, .preview)
        XCTAssertFalse(arbiter.admit(touch(.began), from: .car))
        XCTAssertTrue(arbiter.admit(touch(.ended), from: .preview))
    }

    func testControlIsHeldWhileAnyFingerOfTheOwnerIsStillDown() {
        var arbiter = TouchArbiter<Side>()

        XCTAssertTrue(arbiter.admit(touch(.began, 0), from: .car))
        XCTAssertTrue(arbiter.admit(touch(.began, 1), from: .car))
        XCTAssertTrue(arbiter.admit(touch(.ended, 0), from: .car))
        XCTAssertFalse(arbiter.admit(touch(.began, 0), from: .preview), "第二根手指还按着")
        XCTAssertTrue(arbiter.admit(touch(.cancelled, 1), from: .car))
        XCTAssertTrue(arbiter.admit(touch(.began, 0), from: .preview))
    }

    func testABlockedGestureStaysBlockedAfterControlIsReleased() {
        var arbiter = TouchArbiter<Side>()

        XCTAssertTrue(arbiter.admit(touch(.began), from: .car))
        XCTAssertFalse(arbiter.admit(touch(.began), from: .preview))
        XCTAssertTrue(arbiter.admit(touch(.ended), from: .car))
        // 预览的手指是在被挡住期间按下的：内容源从没见过它的按下，后续的移动 / 抬起不能凭空冒出来。
        XCTAssertFalse(arbiter.admit(touch(.moved), from: .preview))
        XCTAssertFalse(arbiter.admit(touch(.ended), from: .preview))
        XCTAssertNil(arbiter.owner)
    }

    /// 被挡住的那一段手势整段作废：这一头被挡住的手指全抬起之前，它新按下的也不算——哪怕握着操作权的那一头
    /// 已经放手。不然两指捏合时头一指被挡、第二指放行，内容源看到的是单指拖动。
    func testASideWithABlockedFingerStillDownCannotStartATouchEvenAfterTheOwnerLetsGo() {
        var arbiter = TouchArbiter<Side>()

        XCTAssertTrue(arbiter.admit(touch(.began, 0), from: .car))
        XCTAssertFalse(arbiter.admit(touch(.began, 0), from: .preview), "车机屏上按着：挡")
        XCTAssertTrue(arbiter.admit(touch(.ended, 0), from: .car))
        XCTAssertNil(arbiter.owner)
        XCTAssertFalse(arbiter.isIdle, "没人握着操作权了，可预览还有一根被挡着没抬起")

        XCTAssertFalse(arbiter.admit(touch(.began, 1), from: .preview), "被挡的那一根还按着：新按下的也不算")
        XCTAssertNil(arbiter.owner, "预览没拿到操作权")
        XCTAssertFalse(arbiter.admit(touch(.moved, 1), from: .preview))

        XCTAssertTrue(arbiter.admit(touch(.began, 0), from: .car), "这期间别的头照常拿得到操作权")
        XCTAssertTrue(arbiter.admit(touch(.ended, 0), from: .car))

        XCTAssertFalse(arbiter.admit(touch(.ended, 0), from: .preview), "被挡的头一根抬起：不转发")
        XCTAssertFalse(arbiter.admit(touch(.began, 2), from: .preview), "第二根还按着：还是不算")
        XCTAssertFalse(arbiter.admit(touch(.cancelled, 1), from: .preview))
        XCTAssertFalse(arbiter.isIdle, "还有一根被挡着的没抬起")
        XCTAssertFalse(arbiter.admit(touch(.ended, 2), from: .preview))
        XCTAssertTrue(arbiter.isIdle, "全抬起了：账都销了")

        XCTAssertTrue(arbiter.admit(touch(.began, 0), from: .preview), "全抬起之后重新按：算")
        XCTAssertEqual(arbiter.owner, .preview)
    }

    /// 被挡着的那根手指又报了一次按下（上一次的抬起没传到）：算它抬起过再按的。别的被挡的手指还按着就还是不算。
    func testABlockedFingerPressedAgainCountsAsLiftedInBetween() {
        var arbiter = TouchArbiter<Side>()
        XCTAssertTrue(arbiter.admit(touch(.began), from: .car))
        XCTAssertFalse(arbiter.admit(touch(.began, 0), from: .preview))
        XCTAssertFalse(arbiter.admit(touch(.began, 1), from: .preview))
        XCTAssertTrue(arbiter.admit(touch(.ended), from: .car))

        XCTAssertFalse(arbiter.admit(touch(.began, 0), from: .preview), "另一根被挡的还按着：不算")
        XCTAssertFalse(arbiter.admit(touch(.ended, 1), from: .preview))
        XCTAssertTrue(arbiter.admit(touch(.began, 0), from: .preview), "只剩它自己，又按了一次：算")
        XCTAssertEqual(arbiter.owner, .preview)
    }

    /// 被挡着的那一头不声不响地没了（预览收起）：它那几根手指的抬起不会再来，放开时一并销账——下次来不被挡。
    func testReleasingASideForgetsItsBlockedFingers() {
        var arbiter = TouchArbiter<Side>()

        XCTAssertTrue(arbiter.admit(touch(.began), from: .car))
        XCTAssertFalse(arbiter.admit(touch(.began, 0), from: .preview))
        XCTAssertFalse(arbiter.admit(touch(.began, 1), from: .preview))
        XCTAssertTrue(arbiter.admit(touch(.ended), from: .car))
        XCTAssertFalse(arbiter.admit(touch(.began, 2), from: .preview), "前提：没放开的话它还被挡着")

        XCTAssertEqual(arbiter.releaseAll(from: .preview), [], "内容源没见过它的手指，没有可取消的")
        XCTAssertTrue(arbiter.isIdle)
        XCTAssertTrue(arbiter.admit(touch(.began, 0), from: .preview), "销了账：重新来就算")
        XCTAssertEqual(arbiter.owner, .preview)
    }

    func testTheOwnersOwnStrayEventsAreNotForwarded() {
        var arbiter = TouchArbiter<Side>()

        XCTAssertTrue(arbiter.admit(touch(.began, 0), from: .car))
        XCTAssertFalse(arbiter.admit(touch(.moved, 1), from: .car), "没按下过的手指：移动不转发")
        XCTAssertFalse(arbiter.admit(touch(.ended, 1), from: .car), "没按下过的手指：抬起不转发")
        XCTAssertEqual(arbiter.owner, .car, "按着的那一根还在")
        XCTAssertTrue(arbiter.admit(touch(.ended, 0), from: .car))
        XCTAssertFalse(arbiter.admit(touch(.ended, 0), from: .car), "已经抬起过了")
    }

    func testNonTouchEventsAlwaysPass() {
        var arbiter = TouchArbiter<Side>()
        XCTAssertTrue(arbiter.admit(touch(.began), from: .car))
        XCTAssertTrue(arbiter.admit(.keyframeRequest, from: .preview))
        XCTAssertTrue(arbiter.admit(.key(KeyEvent(.home)), from: .preview))
        XCTAssertTrue(arbiter.admit(.nightMode(true), from: .preview))
        XCTAssertEqual(arbiter.owner, .car, "不是触摸的事件不动操作权")
    }

    /// 握着操作权的那一头不声不响地没了（预览收起、连接断开）：它按着的手指各补一个「取消」，位置是各自
    /// 最后一次报的，槽位从小到大；操作权让出来。
    func testReleasingTheOwnerCancelsTheFingersItStillHoldsAtTheirLastPositions() {
        var arbiter = TouchArbiter<Side>()
        XCTAssertTrue(arbiter.admit(touch(.began, 1, x: 0.8, y: 0.2), from: .preview))
        XCTAssertTrue(arbiter.admit(touch(.began, 0, x: 0.1, y: 0.1), from: .preview))
        XCTAssertTrue(arbiter.admit(touch(.moved, 0, x: 0.3, y: 0.4), from: .preview))

        XCTAssertTrue(arbiter.isHolding)
        XCTAssertEqual(
            arbiter.releaseAll(from: .preview),
            [finger(.cancelled, 0, x: 0.3, y: 0.4), finger(.cancelled, 1, x: 0.8, y: 0.2)])
        XCTAssertNil(arbiter.owner)
        XCTAssertFalse(arbiter.isHolding)
        XCTAssertEqual(arbiter.releaseAll(from: .preview), [], "放开过了：不再补第二遍")

        XCTAssertTrue(arbiter.admit(touch(.began), from: .car), "操作权让出来了")
        XCTAssertFalse(arbiter.admit(touch(.moved, 0), from: .preview), "放开之后迟到的移动不转发")
        XCTAssertFalse(arbiter.admit(touch(.ended, 0), from: .preview), "放开之后迟到的抬起不转发")
    }

    func testReleasingOnlyCancelsFingersThatAreStillDown() {
        var arbiter = TouchArbiter<Side>()
        XCTAssertTrue(arbiter.admit(touch(.began, 0), from: .preview))
        XCTAssertTrue(arbiter.admit(touch(.began, 1, x: 0.9, y: 0.9), from: .preview))
        XCTAssertTrue(arbiter.admit(touch(.ended, 0), from: .preview))

        XCTAssertEqual(arbiter.releaseAll(from: .preview), [finger(.cancelled, 1, x: 0.9, y: 0.9)])
    }

    /// 没握着操作权的那一头走了：什么都不补，握着的那一头不受影响。
    func testReleasingASideThatDoesNotHoldControlLeavesTheOwnerAlone() {
        var arbiter = TouchArbiter<Side>()
        XCTAssertEqual(arbiter.releaseAll(from: .preview), [], "谁都没按着")

        XCTAssertTrue(arbiter.admit(touch(.began), from: .car))
        XCTAssertFalse(arbiter.admit(touch(.began), from: .preview))
        XCTAssertEqual(
            arbiter.releaseAll(from: .preview), [], "被挡住的那一头：内容源没见过它的手指，没有可取消的")
        XCTAssertEqual(arbiter.owner, .car)
        XCTAssertTrue(arbiter.admit(touch(.moved), from: .car))
        XCTAssertTrue(arbiter.admit(touch(.ended), from: .car))
    }

    /// 两头随便怎么交错（各自的次序也是乱的），每一条放不放行都和照规矩直写的那份账一样；于是转出去的事件在
    /// 内容源看来：没按下过的手指不会移动、不会抬起；同一时刻按着的手指都属于同一头；`owner` 说的就是这一头。
    func testWhateverTheInterleavingEveryAnswerMatchesTheRulesWrittenOutPlainly() {
        var generator = SplitMix(seed: 0x70AC_4A7B)
        var admitted = 0
        var refusedBecauseOfABlockedFinger = 0
        for round in 0..<300 {
            var arbiter = TouchArbiter<Side>()
            // 照规矩直写的账：放行了、还按着的手指是哪一头的；各头被挡着还没抬起的手指。
            var down: [Int: Side] = [:]
            var blocked: [Side: Set<Int>] = [.car: [], .preview: []]
            for step in 0..<160 {
                let side: Side = generator.next() % 2 == 0 ? .car : .preview
                let place = "第 \(round) 轮第 \(step) 步"
                if generator.next() % 29 == 0 {
                    let cancels = arbiter.releaseAll(from: side)
                    let expected = down.filter { $0.value == side }.keys.sorted()
                    XCTAssertEqual(cancels.map(\.pointerID), expected, place)
                    XCTAssertTrue(cancels.allSatisfy { $0.phase == .cancelled }, place)
                    for slot in expected { down[slot] = nil }
                    blocked[side] = []
                } else {
                    let slot = Int(generator.next() % 3)
                    let phases: [TouchEvent.Phase] = [.began, .began, .moved, .moved, .ended, .cancelled]
                    let phase = phases[Int(generator.next() % UInt64(phases.count))]
                    let holder = down.values.first
                    var expected = false
                    switch phase {
                    case .began:
                        blocked[side]?.remove(slot)
                        let mayTake = holder == nil && (blocked[side] ?? []).isEmpty
                        if holder == side || mayTake {
                            expected = true
                            down[slot] = side
                        } else {
                            if holder == nil { refusedBecauseOfABlockedFinger += 1 }
                            blocked[side, default: []].insert(slot)
                        }
                    case .moved:
                        expected = down[slot] == side
                    case .ended, .cancelled:
                        if down[slot] == side {
                            expected = true
                            down[slot] = nil
                        } else {
                            blocked[side]?.remove(slot)
                        }
                    }
                    XCTAssertEqual(arbiter.admit(touch(phase, slot), from: side), expected, place)
                    if expected { admitted += 1 }
                }
                XCTAssertTrue(Set(down.values).count <= 1, "\(place)：两头的手指同时按着")
                XCTAssertEqual(arbiter.owner, down.values.first, place)
                XCTAssertEqual(arbiter.isHolding, !down.isEmpty, place)
                XCTAssertEqual(
                    arbiter.isIdle, down.isEmpty && blocked.values.allSatisfy(\.isEmpty), place)
            }
        }
        // 这一条要是哪天全走在「不放行」上，上面比的就都是 false 对 false。
        XCTAssertGreaterThan(admitted, 5000, "放行的太少：随机的走法没走到正路上")
        XCTAssertGreaterThan(refusedBecauseOfABlockedFinger, 200, "「被挡的手指还按着、新按下的不算」没怎么走到")
    }
}

/// 定了种子的随机数：同一份用例每次走同一条路。
private struct SplitMix {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
