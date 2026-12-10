import CastLinkPorts
import XCTest

/// `SendStallWatch`：发送看门狗的规矩。时刻由用例给，所以「闹钟先到」「处理完了的回调先到」两种先后直接按
/// 次序喂进去就摆出来了。
final class SendStallWatchTests: XCTestCase {
    private var watch = SendStallWatch(stall: .seconds(5))

    private func at(_ millis: Int64) -> Instant { Instant(nanos: 100_000_000_000 + millis * 1_000_000) }

    // MARK: 平常（进程一直在跑）

    func testTheWatchIsArmedByTheFirstChunkAndOnlyOnce() {
        XCTAssertEqual(watch.enqueued(3, at: at(0)), .seconds(5))
        XCTAssertNil(watch.enqueued(2, at: at(10)), "排着的时候再交块不重排")
        XCTAssertEqual(watch.inFlight, 5)
    }

    func testWithChunksStillGoingThroughItLooksAgainWhenTheLastProgressTurnsStale() {
        _ = watch.enqueued(2, at: at(0))
        watch.processed(at: at(1500))
        XCTAssertEqual(watch.fired(at: at(5000)), .lookAgain(after: .milliseconds(1500)))
        XCTAssertEqual(watch.fired(at: at(6500)), .dead(quiet: .seconds(5)))
    }

    func testWhenEverythingWentThroughItGoesIdleAndTheNextChunkArmsItAgain() {
        _ = watch.enqueued(1, at: at(0))
        watch.processed(at: at(40))
        XCTAssertEqual(watch.fired(at: at(5000)), .idle)
        XCTAssertEqual(watch.enqueued(1, at: at(9000)), .seconds(5))
    }

    func testAPeerThatTakesNothingForTheWholeLimitIsDead() {
        _ = watch.enqueued(4, at: at(0))
        XCTAssertEqual(watch.fired(at: at(5000)), .dead(quiet: .seconds(5)))
    }

    func testChunksQueuedBeforeTheConnectionIsUpKeepTheWatchWaiting() {
        _ = watch.enqueued(1, at: at(0))
        XCTAssertEqual(watch.stillConnecting(at: at(5000)), .seconds(5))
        // 连上之后才开始算「没进展」是不对的：从交块那一刻起就没进展。照旧。
        XCTAssertEqual(watch.fired(at: at(10000)), .dead(quiet: .seconds(10)))
    }

    func testAClosedConnectionStopsTheWatchAndAFreshChunkWouldArmIt() {
        _ = watch.enqueued(1, at: at(0))
        watch.closed()
        XCTAssertEqual(watch.enqueued(1, at: at(100)), .seconds(5))
    }

    // MARK: 进程被冻过（闹钟睡过头）

    /// 投着的时候进程被冻了 8 秒，冻住那一刻有两块在途。醒来闹钟先跑到：按钟算 13 秒没进展。可那两块早发走了，
    /// 「处理完了」的回调就排在这只闹钟后面——这一下不能判。一秒后再看：回调跑过了，照常。
    func testAWatchThatOversleptDoesNotCondemnAConnectionWhoseCallbacksAreStillQueued() {
        _ = watch.enqueued(2, at: at(0))
        XCTAssertEqual(
            watch.fired(at: at(5000 + 8000)),
            .overslept(late: .seconds(8), quiet: .seconds(13), after: .seconds(1)))
        // 排着的回调跑了，又交了新的一块。
        watch.processed(at: at(13_002))
        watch.processed(at: at(13_003))
        _ = watch.enqueued(1, at: at(13_050))
        XCTAssertEqual(watch.fired(at: at(14_000)), .lookAgain(after: .milliseconds(4050)))
    }

    /// 同样被冻了 8 秒，可对端是真的不收了：醒来不判，一秒后还是一块都没处理完，判。
    func testAfterOversleepingAPeerThatStillTakesNothingIsDeadASecondLater() {
        _ = watch.enqueued(2, at: at(0))
        XCTAssertEqual(
            watch.fired(at: at(13_000)),
            .overslept(late: .seconds(8), quiet: .seconds(13), after: .seconds(1)))
        XCTAssertEqual(watch.fired(at: at(14_000)), .dead(quiet: .seconds(14)))
    }

    /// 另一种先后：醒来时回调先跑到、闹钟后到。闹钟虽然晚了，可没进展的时间是新的——本来就不判，也不算「放过」。
    func testWhenTheCallbacksRunFirstTheLateWatchJustLooksAgain() {
        _ = watch.enqueued(2, at: at(0))
        watch.processed(at: at(13_000))
        XCTAssertEqual(watch.fired(at: at(13_001)), .lookAgain(after: .milliseconds(4999)))
        watch.processed(at: at(13_010))
        XCTAssertEqual(watch.fired(at: at(18_000)), .idle)
    }

    /// 晚不到一秒不算睡过头：调度上迟到一点，照常判。正好一秒算。
    func testASlightlyLateWatchJudgesAsUsualAndExactlyASecondLateCountsAsOverslept() {
        _ = watch.enqueued(1, at: at(0))
        XCTAssertEqual(watch.fired(at: at(5999)), .dead(quiet: .milliseconds(5999)))
        var other = SendStallWatch(stall: .seconds(5))
        _ = other.enqueued(1, at: at(0))
        XCTAssertEqual(
            other.fired(at: at(6000)), .overslept(late: .seconds(1), quiet: .seconds(6), after: .seconds(1)))
    }

    /// 睡过头只放过一次：再看的那一只又晚了（又被冻了一次）也一样——每一只都看自己晚没晚。
    func testEachLateWatchIsJudgedOnItsOwnLateness() {
        _ = watch.enqueued(1, at: at(0))
        XCTAssertEqual(
            watch.fired(at: at(13_000)),
            .overslept(late: .seconds(8), quiet: .seconds(13), after: .seconds(1)))
        // 再看的那一只该在 14 秒响，又被冻到 20 秒才响。
        XCTAssertEqual(
            watch.fired(at: at(20_000)),
            .overslept(late: .seconds(6), quiet: .seconds(20), after: .seconds(1)))
        XCTAssertEqual(watch.fired(at: at(21_000)), .dead(quiet: .seconds(21)))
    }

    /// 等着连上的那一只睡过头了：照常接着等（它本来就不判）；连上之后那一只按自己的时刻算。
    func testOversleepingWhileStillConnectingChangesNothing() {
        _ = watch.enqueued(1, at: at(0))
        XCTAssertEqual(watch.stillConnecting(at: at(13_000)), .seconds(5))
        watch.processed(at: at(13_500))
        XCTAssertEqual(watch.fired(at: at(18_000)), .idle)
    }
}
