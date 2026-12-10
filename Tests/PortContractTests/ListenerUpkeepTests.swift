import CastLinkPorts
import XCTest

/// 监听口就绪之后又出状况时怎么办。
final class ListenerUpkeepTests: XCTestCase {
    func testTroubleBeforeItWasEverReadyIsAStartupFailure() {
        var waiting = ListenerUpkeep()
        XCTAssertEqual(waiting.handle(.waiting), [.startupFailed, .stop(nil)])
        var failed = ListenerUpkeep()
        XCTAssertEqual(failed.handle(.failed), [.startupFailed, .stop(nil)])
    }

    func testTheFirstReadyStartsItAndLaterOnesSayNothing() {
        var upkeep = ListenerUpkeep()
        XCTAssertEqual(upkeep.handle(.ready), [.started])
        XCTAssertEqual(upkeep.handle(.ready), [])
    }

    /// 就绪之后在等网络：不当场关，给一段宽限；回来了接着用，那只闹钟到点时不再动它。
    func testWaitingAfterReadyIsGivenAGraceAndRecovers() {
        var upkeep = ListenerUpkeep()
        _ = upkeep.handle(.ready)
        XCTAssertEqual(
            upkeep.handle(.waiting), [.note("waiting"), .armGrace(ticket: 1, after: .seconds(10))])
        XCTAssertEqual(upkeep.handle(.waiting), [], "还在等：不重复记、不再挂闹钟")
        XCTAssertEqual(upkeep.handle(.ready), [.note("recovered")])
        XCTAssertEqual(
            upkeep.handle(.graceOver(ticket: 1, overslept: false)), [], "已经回来了，闹钟到点不关")
    }

    /// 宽限到点还没回来：关掉，让拿着它的人知道。
    func testWaitingThatOutlastsTheGraceStopsTheListener() {
        var upkeep = ListenerUpkeep()
        _ = upkeep.handle(.ready)
        _ = upkeep.handle(.waiting)
        XCTAssertEqual(
            upkeep.handle(.graceOver(ticket: 1, overslept: false)),
            [.note("gaveUp"), .stop(.gaveUpWaiting)])
        XCTAssertEqual(upkeep.handle(.graceOver(ticket: 1, overslept: false)), [], "只关一次")
    }

    /// 等过一次、回来、又等：上一次的闹钟到点不算这一次的。
    func testAnOldGraceDoesNotCutShortALaterWait() {
        var upkeep = ListenerUpkeep()
        _ = upkeep.handle(.ready)
        _ = upkeep.handle(.waiting)
        _ = upkeep.handle(.ready)
        XCTAssertEqual(
            upkeep.handle(.waiting), [.note("waiting"), .armGrace(ticket: 2, after: .seconds(10))])
        XCTAssertEqual(upkeep.handle(.graceOver(ticket: 1, overslept: false)), [])
        XCTAssertEqual(
            upkeep.handle(.graceOver(ticket: 2, overslept: false)),
            [.note("gaveUp"), .stop(.gaveUpWaiting)])
    }

    /// 进程被冻过：在等网络时被冻了十几秒，网在这期间回来了。醒来时宽限的闹钟先到、
    /// 系统那句「就绪了」还没送到。闹钟认出自己睡过头了：这一下不作废，再给一秒清醒的时间（同一张票）。
    /// 这一秒里那一句到了，接着用；之后那只闹钟到点不再动它。
    func testAGraceThatOversleptWaitsOneMoreSecondAwakeAndTheListenerRecovers() {
        var upkeep = ListenerUpkeep()
        _ = upkeep.handle(.ready)
        _ = upkeep.handle(.waiting)
        XCTAssertEqual(
            upkeep.handle(.graceOver(ticket: 1, overslept: true)),
            [.note("overslept"), .armGrace(ticket: 1, after: .seconds(1))])
        XCTAssertEqual(upkeep.handle(.ready), [.note("recovered")])
        XCTAssertEqual(upkeep.handle(.graceOver(ticket: 1, overslept: false)), [])
    }

    /// 睡过头、多给的那一秒里网还是没回来：那一只准时到点，关。
    func testAfterTheExtraSecondAListenerStillWaitingIsStopped() {
        var upkeep = ListenerUpkeep()
        _ = upkeep.handle(.ready)
        _ = upkeep.handle(.waiting)
        _ = upkeep.handle(.graceOver(ticket: 1, overslept: true))
        XCTAssertEqual(
            upkeep.handle(.graceOver(ticket: 1, overslept: false)), [.note("gaveUp"), .stop(.gaveUpWaiting)])
        XCTAssertEqual(upkeep.handle(.graceOver(ticket: 1, overslept: false)), [], "只关一次")
    }

    /// 又被冻了一次：多给的那一只也睡过头了，照样再给一秒，不因为「已经给过一回」就作废。
    func testEachLateGraceIsJudgedOnItsOwnLateness() {
        var upkeep = ListenerUpkeep()
        _ = upkeep.handle(.ready)
        _ = upkeep.handle(.waiting)
        let again: [ListenerUpkeep.Action] = [
            .note("overslept"), .armGrace(ticket: 1, after: Overslept.slack),
        ]
        XCTAssertEqual(upkeep.handle(.graceOver(ticket: 1, overslept: true)), again)
        XCTAssertEqual(upkeep.handle(.graceOver(ticket: 1, overslept: true)), again)
        XCTAssertEqual(
            upkeep.handle(.graceOver(ticket: 1, overslept: false)), [.note("gaveUp"), .stop(.gaveUpWaiting)])
    }

    /// 上一次等待的闹钟睡过头了才到：那一次早结了，不给这一次多挂什么。
    func testAnOldGraceThatOversleptDoesNothingToALaterWait() {
        var upkeep = ListenerUpkeep()
        _ = upkeep.handle(.ready)
        _ = upkeep.handle(.waiting)
        _ = upkeep.handle(.ready)
        _ = upkeep.handle(.waiting)
        XCTAssertEqual(upkeep.handle(.graceOver(ticket: 1, overslept: true)), [])
    }

    /// 就绪之后坏了：系统不会自己好，关掉、记一笔。正等着网络的时候坏了也一样，之后那只闹钟不再动。
    func testFailingAfterReadyStopsAtOnce() {
        var upkeep = ListenerUpkeep()
        _ = upkeep.handle(.ready)
        XCTAssertEqual(upkeep.handle(.failed), [.note("failed"), .stop(.failed)])

        var waiting = ListenerUpkeep()
        _ = waiting.handle(.ready)
        _ = waiting.handle(.waiting)
        XCTAssertEqual(waiting.handle(.failed), [.note("failed"), .stop(.failed)])
        XCTAssertEqual(waiting.handle(.graceOver(ticket: 1, overslept: false)), [])
    }

    func testTheGraceIsTenSeconds() {
        XCTAssertEqual(ListenerUpkeep.grace, .seconds(10))
    }
}
