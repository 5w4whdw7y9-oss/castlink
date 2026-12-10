import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 后台保活的规则：什么时候开、什么时候关、被停了怎么办。播静音的那一头用假的。
final class BackgroundKeepAliveTests: XCTestCase {
    /// 假的静音播放：记下每一次调用；`willPlay` 是下一次 `play` 成不成，`playing` 是现在在不在播。
    private final class FakePlayback: SilentPlayback, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        private var playing = false
        private var willPlay = true
        private var yielding = false
        private var duringPlay: (@Sendable () -> Void)?

        func play(rebuild: Bool) -> Bool {
            // 「正播到一半」的当口：用例在这里插一件事进来（比如停掉保活）。
            let interleaved = lock.withLock { () -> (@Sendable () -> Void)? in
                calls.append(rebuild ? "play(rebuild)" : "play")
                defer { duringPlay = nil }
                return duringPlay
            }
            interleaved?()
            return lock.withLock {
                if willPlay { playing = true }
                return willPlay
            }
        }

        func isPlaying() -> Bool { lock.withLock { playing } }

        func shouldYield() -> Bool { lock.withLock { yielding } }

        func stop() {
            lock.withLock {
                calls.append("stop")
                playing = false
            }
        }

        var log: [String] { lock.withLock { calls } }
        /// 系统把它停了（会话被关、被打断……）。
        func silence() { lock.withLock { playing = false } }
        func refuse(_ refusing: Bool) { lock.withLock { willPlay = !refusing } }
        /// 手机在通话（声音从听筒或蓝牙通话出去，或者会话在录音）。
        func inCall(_ calling: Bool) { lock.withLock { yielding = calling } }
        /// 下一次 `play` 进行到一半时做这件事（只管一次）。
        func whilePlaying(_ work: @escaping @Sendable () -> Void) { lock.withLock { duringPlay = work } }
    }

    private final class Switch: @unchecked Sendable {
        private let lock = NSLock()
        private var on: Bool
        init(_ on: Bool) { self.on = on }
        var isOn: Bool { lock.withLock { on } }
        func turn(_ on: Bool) { lock.withLock { self.on = on } }
    }

    private struct Rig {
        let playback = FakePlayback()
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let keepAlive: BackgroundKeepAlive
        /// 设置里的开关：用例里随时拨。
        let allowed = Switch(true)

        init() {
            let allowed = allowed
            keepAlive = BackgroundKeepAlive(
                playback: playback, clock: clock, notes: notes, isAllowed: { allowed.isOn })
        }

        /// 记下的每一条，写成 `status=… reason=… n=…` 的样子。
        var recorded: [String] {
            notes.notes(about: "app.keepalive").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
    }

    // MARK: - 开和关

    func testStartingPlaysOnceAndSaysSo() {
        let world = Rig()

        XCTAssertTrue(world.keepAlive.start())

        XCTAssertTrue(world.keepAlive.isRunning)
        XCTAssertEqual(world.playback.log, ["play"])
        XCTAssertEqual(world.recorded, ["status=started"])
    }

    func testStartingAgainWhileRunningDoesNothing() {
        let world = Rig()
        world.keepAlive.start()

        XCTAssertTrue(world.keepAlive.start())

        XCTAssertEqual(world.playback.log, ["play"])
        XCTAssertEqual(world.recorded, ["status=started"])
    }

    func testAStartThatCannotPlayIsReportedAndCanBeTriedAgain() {
        let world = Rig()
        world.playback.refuse(true)

        XCTAssertFalse(world.keepAlive.start())
        XCTAssertFalse(world.keepAlive.isRunning)
        XCTAssertEqual(world.recorded, ["status=failed"])
        // 没开起来就不该有定时器挂着。
        XCTAssertEqual(world.clock.pendingCount, 0)

        // 进后台时再试一次：这回系统让播了。
        world.playback.refuse(false)
        XCTAssertTrue(world.keepAlive.start())
        XCTAssertEqual(world.recorded, ["status=failed", "status=started"])
    }

    func testStoppingStopsThePlayerAndTheWatch() {
        let world = Rig()
        world.keepAlive.start()

        world.keepAlive.stop()

        XCTAssertFalse(world.keepAlive.isRunning)
        XCTAssertEqual(world.playback.log, ["play", "stop"])
        XCTAssertEqual(world.recorded, ["status=started", "status=stopped revives=0"])
        XCTAssertEqual(world.clock.pendingCount, 0, "停了之后不该再有定时器")
        // 停了之后系统再出什么事都不理。
        world.keepAlive.disturbed(.mediaServicesReset)
        world.clock.advance(by: .seconds(10))
        XCTAssertEqual(world.playback.log, ["play", "stop"])
    }

    func testStoppingWhenNotRunningDoesNothing() {
        let world = Rig()

        world.keepAlive.stop()

        XCTAssertEqual(world.playback.log, [])
        XCTAssertEqual(world.recorded, [])
    }

    // MARK: - 被停了怎么办

    func testAnInterruptionEndingAlwaysReplays() {
        let world = Rig()
        world.keepAlive.start()

        // 系统说不说「可以恢复」都恢复；这里连「还在播」时也照样再播一次。
        world.keepAlive.disturbed(.interruptionEnded)

        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=interruption n=1")
    }

    func testAMediaServicesResetRebuildsThePlayer() {
        let world = Rig()
        world.keepAlive.start()

        world.keepAlive.disturbed(.mediaServicesReset)

        XCTAssertEqual(world.playback.log, ["play", "play(rebuild)"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=media_reset n=1")
    }

    func testARouteChangeReplaysOnlyWhenThePlayerHasStopped() {
        let world = Rig()
        world.keepAlive.start()

        world.keepAlive.disturbed(.routeChanged(.other))
        XCTAssertEqual(world.playback.log, ["play"], "还在播就不动它")

        world.playback.silence()
        world.keepAlive.disturbed(.routeChanged(.other))
        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=route n=1")
    }

    func testTheWatchNoticesASilentPlayerWithinTwoSeconds() {
        let world = Rig()
        world.keepAlive.start()

        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log, ["play"], "在播的时候只是看一眼")

        world.playback.silence()
        world.clock.advance(by: .milliseconds(1999))
        XCTAssertEqual(world.playback.log, ["play"])
        world.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=1")
    }

    func testARevivalThatFailsIsSaidAndTriedAgainAtTheNextLook() {
        let world = Rig()
        world.keepAlive.start()
        world.playback.silence()
        world.playback.refuse(true)

        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.recorded.last, "status=revive_failed reason=watchdog n=1")

        world.playback.refuse(false)
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=2")
        XCTAssertTrue(world.playback.isPlaying())
    }

    func testRevivalsAreRecordedThreeTimesAndThenEveryTenth() {
        let world = Rig()
        world.keepAlive.start()

        for _ in 0..<25 { world.keepAlive.disturbed(.interruptionEnded) }

        XCTAssertEqual(
            world.recorded,
            [
                "status=started",
                "status=revived reason=interruption n=1",
                "status=revived reason=interruption n=2",
                "status=revived reason=interruption n=3",
                "status=revived reason=interruption n=10",
                "status=revived reason=interruption n=20",
            ])
        XCTAssertEqual(world.playback.log.count, 26, "不记的那些次也都重新播了")

        world.keepAlive.stop()
        XCTAssertEqual(world.recorded.last, "status=stopped revives=25")
    }

    // MARK: - 通话的时候让着

    func testWhileInterruptedTheWatchDoesNotReplay() {
        let world = Rig()
        world.keepAlive.start()

        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.clock.advance(by: .seconds(14))

        XCTAssertEqual(world.playback.log, ["play"], "被打断着：兜底那一眼不去重新播")
        XCTAssertTrue(world.keepAlive.isRunning, "让着的时候保活还开着")
        XCTAssertEqual(world.recorded, ["status=started", "status=held reason=interruption"])

        world.keepAlive.disturbed(.interruptionEnded)
        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=interruption n=1")
    }

    func testWhileInterruptedARouteChangeDoesNotReplayEither() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()

        world.keepAlive.disturbed(.routeChanged(.other))
        world.keepAlive.disturbed(.mediaServicesReset)

        XCTAssertEqual(world.playback.log, ["play"])
    }

    // MARK: - 打断的「结束」没等到

    /// 「被打断」开始之后不保证等得到「结束」（App 在后台时系统常常不补发）。等满 15 秒还没等到，就不再只凭
    /// 「被打断着」让着：不在通话的话下一眼重新播，播起来这次打断就算过去了。不这样的话这一次投屏剩下的时间
    /// 保活一直让着，一锁屏 App 就被挂起。
    func testAnInterruptionWhoseEndNeverComesIsGivenUpOnAfterFifteenSeconds() {
        XCTAssertEqual(BackgroundKeepAlive.interruptionPatience, .seconds(15))
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()

        world.clock.advance(by: .milliseconds(14_999))
        world.keepAlive.disturbed(.routeChanged(.other))
        XCTAssertEqual(world.playback.log, ["play"], "差 1 毫秒满 15 秒：还在等「结束」")

        world.clock.advance(by: .milliseconds(1))
        world.keepAlive.disturbed(.routeChanged(.other))
        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(
            world.recorded,
            [
                "status=started", "status=held reason=interruption",
                "status=revived reason=route n=1 interruptedMs=15000",
            ])

        // 这次打断过去了：之后和平常一样，被停了下一眼就重新播，记的那一笔不再带「被打断了多久」。
        world.playback.silence()
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log, ["play", "play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=2")
    }

    /// 没人来叫的时候靠兜底那一眼：每 2 秒看一次，满 15 秒之后的头一眼（第 16 秒）恢复。
    func testTheWatchIsWhatUsuallyGivesUpOnALostEnd() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()

        world.clock.advance(by: .seconds(14))
        XCTAssertEqual(world.playback.log, ["play"])
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=1 interruptedMs=16000")
    }

    /// 自己恢复的那一笔每一次都记：平常的恢复只留前 3 次、之后每 10 次一条，它不受这个管——一次投屏里没几回，
    /// 每一回都要在记录里看得到。
    func testAnOverdueRevivalIsAlwaysRecorded() {
        let world = Rig()
        world.keepAlive.start()
        for _ in 0..<4 {
            world.playback.silence()
            world.clock.advance(by: .seconds(2))
        }
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=3", "第 4 次平常的恢复不记")

        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.clock.advance(by: .seconds(16))
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=5 interruptedMs=16000")
    }

    /// 等过了头也照样让着通话：声音还从听筒 / 蓝牙通话出去的时候不去激活声音会话；通话完了下一眼恢复。
    func testAfterThePatienceACallIsStillYieldedTo() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.inCall(true)
        world.playback.silence()

        world.clock.advance(by: .seconds(60))
        XCTAssertEqual(world.playback.log, ["play"], "打了一分钟电话：一次都没去播")
        XCTAssertEqual(
            world.recorded,
            ["status=started", "status=held reason=interruption", "status=held reason=call"])

        world.playback.inCall(false)
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=1 interruptedMs=62000")
    }

    /// 自己去恢复、系统还不让播（打断其实还没完）：隔 10 秒再试，不是每 2 秒去激活一次声音会话。
    /// 每一次都记下来（不受「只留前 3 次」管）。
    func testAnOverdueRevivalThatFailsIsTriedAgainOnlyEveryTenSeconds() {
        XCTAssertEqual(BackgroundKeepAlive.overdueRetryEvery, .seconds(10))
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.playback.refuse(true)

        world.clock.advance(by: .seconds(16))
        XCTAssertEqual(world.playback.log, ["play", "play"], "第 16 秒试了一次")
        world.clock.advance(by: .milliseconds(9_999))
        world.keepAlive.disturbed(.routeChanged(.other))
        XCTAssertEqual(world.playback.log, ["play", "play"], "之后的 10 秒里不再试（中间那几眼、别人来叫都不试）")

        world.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(world.playback.log, ["play", "play", "play"], "满 10 秒（第 26 秒那一眼）再试一次")
        world.keepAlive.disturbed(.routeChanged(.other))
        XCTAssertEqual(world.playback.log, ["play", "play", "play"], "刚试过：别人来叫也不再试")

        world.playback.refuse(false)
        world.clock.advance(by: .seconds(10))
        XCTAssertEqual(world.playback.log, ["play", "play", "play", "play"])
        XCTAssertEqual(
            world.recorded,
            [
                "status=started", "status=held reason=interruption",
                "status=revive_failed reason=watchdog n=1 interruptedMs=16000",
                "status=revive_failed reason=watchdog n=2 interruptedMs=26000",
                "status=revived reason=watchdog n=3 interruptedMs=36000",
            ])

        // 播起来了：这次打断过去了，之后被停了不用再等 10 秒。
        world.playback.silence()
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log.count, 5)
    }

    /// 声音的去向回到蓝牙放音乐的那一种 = 通话结束了：正被打断着的话当场算这次打断过去了，不等 15 秒。
    func testComingBackToMediaBluetoothEndsAnInterruptionWithoutWaiting() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.clock.advance(by: .seconds(3))

        world.keepAlive.disturbed(.routeChanged(.backToMediaBluetooth))

        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=route n=1")
        // 打断过去了：之后被停了，下一眼就重新播。
        world.playback.silence()
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log, ["play", "play", "play"])
    }

    /// 还在等「结束」的工夫里又来一条「开始」：从头一条算起，等的时间不往后推。
    func testASecondBeginningWhileStillWaitingDoesNotRestartThePatience() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.clock.advance(by: .seconds(10))
        world.keepAlive.disturbed(.interruptionBegan)

        world.clock.advance(by: .seconds(6))
        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=1 interruptedMs=16000")
    }

    /// 自己去恢复的那一下正播到一半，来了新的一次打断：新的那一次不能被「播起来了、打断过去了」一并抹掉——
    /// 从它算起重新等 15 秒。
    func testANewInterruptionDuringTheOverdueRevivalIsNotForgotten() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.clock.advance(by: .seconds(14))
        let (keepAlive, clock) = (world.keepAlive, world.clock)
        world.playback.whilePlaying {
            clock.advance(by: .milliseconds(1))
            keepAlive.disturbed(.interruptionBegan)
        }

        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log, ["play", "play"])
        world.playback.silence()

        world.clock.advance(by: .seconds(14))
        XCTAssertEqual(world.playback.log, ["play", "play"], "新的那一次打断还没满 15 秒：让着")
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log, ["play", "play", "play"])
    }

    /// 进后台的那一下也一样：等过了头就当场恢复、答「保着」；还等得起的时候不试、答「没保着」。
    func testGoingToTheBackgroundAfterALostEndRevivesOnTheSpot() async {
        let world = Rig()
        await world.keepAlive.castWillStart()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()

        world.clock.advance(by: .seconds(5))
        let early = await world.keepAlive.appDidEnterBackgroundWhileCasting()
        XCTAssertFalse(early)
        XCTAssertEqual(world.playback.log, ["play"])

        world.clock.advance(by: .milliseconds(10_500))
        let late = await world.keepAlive.appDidEnterBackgroundWhileCasting()
        XCTAssertTrue(late)
        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=background n=1 interruptedMs=15500")
    }

    func testAMediaResetDuringAnInterruptionIsRememberedAndThePlayerRebuiltAfterwards() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.keepAlive.disturbed(.mediaServicesReset)

        world.keepAlive.disturbed(.interruptionEnded)

        XCTAssertEqual(world.playback.log, ["play", "play(rebuild)"], "旧播放器作废了：恢复时要新建")
        // 新建过一次就够了，之后是平常的重新播。
        world.playback.silence()
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log, ["play", "play(rebuild)", "play"])
    }

    // MARK: - 打断通知里另带的两样：只记不判

    /// 「开始」带着系统说的原因：记在让着的那一笔里（`why=`），避免仅记开始/结束时无法区分打断原因。
    func testAnInterruptionBeginningIsRecordedWithWhyItBegan() {
        let world = Rig()
        world.keepAlive.start()

        world.keepAlive.disturbed(.interruptionBegan, detail: .init(why: "route"))

        XCTAssertEqual(world.recorded, ["status=started", "status=held reason=interruption why=route"])
    }

    /// 让着的当中每 2 秒那一眼接着让：不带原因，不另记一条；又来一条「开始」、原因不一样才另记，一样的不记。
    func testTheReasonIsRecordedOncePerDifferentReason() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan, detail: .init(why: "default"))
        world.playback.silence()

        world.clock.advance(by: .seconds(6))
        XCTAssertEqual(
            world.recorded, ["status=started", "status=held reason=interruption why=default"],
            "每 2 秒那一眼接着让，不另记")

        world.keepAlive.disturbed(.interruptionBegan, detail: .init(why: "default"))
        world.keepAlive.disturbed(.interruptionBegan)
        XCTAssertEqual(world.recorded.count, 2, "同一个原因、或者这一条没带原因：不另记")

        world.keepAlive.disturbed(.interruptionBegan, detail: .init(why: "route"))
        XCTAssertEqual(world.recorded.last, "status=held reason=interruption why=route")
        XCTAssertEqual(world.recorded.count, 3)
        XCTAssertEqual(world.playback.log, ["play"], "记归记：被打断着照旧不去播")
    }

    /// 换成别的原因让着（通话）之后再因为打断让着：那一条不带系统的原因，也不把上一回的原因带出来。
    func testTheReasonDoesNotLeakIntoALaterHold() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan, detail: .init(why: "default"))
        world.playback.inCall(true)
        world.playback.silence()
        world.clock.advance(by: .seconds(16))
        XCTAssertEqual(world.recorded.last, "status=held reason=call")

        // 等过了头之后来的是新的一次打断，这一条通知里系统没说原因。
        world.keepAlive.disturbed(.interruptionBegan)
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.recorded.last, "status=held reason=interruption")

        // 这一回记下的那一条没带原因：再来一条带着原因的（哪怕和最早那一回的一样），要另记。
        world.keepAlive.disturbed(.interruptionBegan, detail: .init(why: "default"))
        XCTAssertEqual(world.recorded.last, "status=held reason=interruption why=default")
    }

    /// 「结束」带着系统说没说「可以恢复」：记在恢复的那一笔里（`resume=1|0`）。说「不该恢复」的照样恢复——
    /// 不出声就等于被挂起。
    func testAnInterruptionEndingIsRecordedWithWhetherTheSystemSaidToResume() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan, detail: .init(why: "default"))
        world.playback.silence()

        world.keepAlive.disturbed(.interruptionEnded, detail: .init(resume: false))
        XCTAssertEqual(world.playback.log, ["play", "play"], "系统说不该恢复：照样重新播")
        XCTAssertEqual(world.recorded.last, "status=revived reason=interruption n=1 resume=0")

        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.keepAlive.disturbed(.interruptionEnded, detail: .init(resume: true))
        XCTAssertEqual(world.recorded.last, "status=revived reason=interruption n=2 resume=1")
    }

    /// 结束时没播起来的那一笔也带着；别的原因恢复的（每 2 秒那一眼）不带。
    func testAFailedRevivalAfterAnEndingCarriesTheAnswerAndOtherRevivalsDoNot() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.playback.refuse(true)

        world.keepAlive.disturbed(.interruptionEnded, detail: .init(resume: true))
        XCTAssertEqual(world.recorded.last, "status=revive_failed reason=interruption n=1 resume=1")

        world.playback.refuse(false)
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=2")
    }

    /// 别的几种事不看这两样：带了也不记。
    func testOtherDisturbancesDoNotRecordTheDetail() {
        let world = Rig()
        world.keepAlive.start()

        world.keepAlive.disturbed(.mediaServicesReset, detail: .init(why: "route", resume: true))
        XCTAssertEqual(world.recorded.last, "status=revived reason=media_reset n=1")

        world.keepAlive.disturbed(
            .routeChanged(.involvesHandsFree), detail: .init(why: "route", resume: true))
        XCTAssertEqual(world.recorded.last, "status=held reason=hfp")
    }

    func testMovingInOrOutOfAHandsFreeRouteQuietsTheWatchForFiveSeconds() {
        let world = Rig()
        world.keepAlive.start()

        world.keepAlive.disturbed(.routeChanged(.involvesHandsFree))
        world.playback.silence()
        world.clock.advance(by: .seconds(4))
        XCTAssertEqual(world.playback.log, ["play"], "冷却的 5 秒里不去重新播")
        XCTAssertEqual(world.recorded.last, "status=held reason=hfp")

        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log, ["play", "play"], "过了 5 秒，下一眼就重新播")
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=1")
    }

    func testComingBackToMediaBluetoothEndsTheCooldownAtOnce() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.routeChanged(.involvesHandsFree))
        world.playback.silence()

        world.keepAlive.disturbed(.routeChanged(.backToMediaBluetooth))

        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=route n=1")
    }

    func testWhileThePhoneIsInACallNothingIsPlayed() {
        let world = Rig()
        world.keepAlive.start()
        world.playback.inCall(true)
        world.playback.silence()

        world.clock.advance(by: .seconds(10))
        world.keepAlive.disturbed(.interruptionEnded)
        world.keepAlive.disturbed(.routeChanged(.other))

        XCTAssertEqual(world.playback.log, ["play"], "声音正从听筒 / 蓝牙通话出去：不去激活声音会话")
        XCTAssertEqual(world.recorded, ["status=started", "status=held reason=call"], "让着只记一条")

        world.playback.inCall(false)
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=1")
    }

    func testStartingDuringACallDoesNotPlayAndCanBeTriedAgain() {
        let world = Rig()
        world.playback.inCall(true)

        XCTAssertFalse(world.keepAlive.start())
        XCTAssertFalse(world.keepAlive.isRunning)
        XCTAssertEqual(world.playback.log, [])
        XCTAssertEqual(world.recorded, ["status=held reason=call"])

        world.playback.inCall(false)
        XCTAssertTrue(world.keepAlive.start())
        XCTAssertEqual(world.recorded.last, "status=started")
    }

    /// 上一次留下的「被打断着」不带到下一次：下一次开的时候从头来。
    func testAnInterruptionThatNeverEndsIsForgottenByTheNextStart() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.disturbed(.interruptionBegan)
        world.keepAlive.stop()

        world.keepAlive.start()
        world.playback.silence()
        world.clock.advance(by: .seconds(2))

        XCTAssertEqual(world.playback.log, ["play", "stop", "play", "play"], "新的一次不带着上一次的「被打断着」")
    }

    func testEachNewReasonForHoldingIsRecordedOnce() {
        let world = Rig()
        world.keepAlive.start()
        world.playback.silence()

        world.keepAlive.disturbed(.interruptionBegan)
        world.clock.advance(by: .seconds(6))
        world.keepAlive.disturbed(.routeChanged(.involvesHandsFree))
        world.keepAlive.disturbed(.interruptionEnded)
        world.clock.advance(by: .seconds(1))
        world.playback.inCall(true)
        world.clock.advance(by: .seconds(10))

        XCTAssertEqual(
            world.recorded,
            [
                "status=started", "status=held reason=interruption", "status=held reason=hfp",
                "status=held reason=call",
            ])
        XCTAssertEqual(world.playback.log, ["play"])
    }

    // MARK: - 重新播的当口正好停了

    func testARevivalThatLosesTheRaceWithStopDoesNotLeaveSilencePlaying() {
        let world = Rig()
        world.keepAlive.start()
        let keepAlive = world.keepAlive
        world.playback.whilePlaying { keepAlive.stop() }

        world.keepAlive.disturbed(.interruptionEnded)

        XCTAssertFalse(world.keepAlive.isRunning)
        XCTAssertFalse(world.playback.isPlaying(), "保活已经停了，晚到的那一下不能把静音留着播")
        XCTAssertEqual(world.playback.log, ["play", "play", "stop", "stop"])
        XCTAssertEqual(world.recorded, ["status=started", "status=stopped revives=1"], "停了之后不再记「恢复了」")
    }

    func testARevivalThatLosesTheRaceWithARestartLeavesTheNewRunAlone() {
        let world = Rig()
        world.keepAlive.start()
        let keepAlive = world.keepAlive
        world.playback.whilePlaying {
            keepAlive.stop()
            keepAlive.start()
        }

        world.keepAlive.disturbed(.interruptionEnded)

        // 新的一次已经开着、在播：晚到的那一下不去停它，也不算在新的一次头上。
        XCTAssertTrue(world.keepAlive.isRunning)
        XCTAssertTrue(world.playback.isPlaying())
        XCTAssertEqual(
            world.recorded, ["status=started", "status=stopped revives=1", "status=started"])
        world.keepAlive.stop()
        XCTAssertEqual(world.recorded.last, "status=stopped revives=0")
    }

    // MARK: - 开到一半正好停了

    /// 开保活的那一下播到一半，被喊了停（喊停的那一头看到的是「还没开着」，什么也没停）：这一次不算开
    /// 起来，刚播的静音停掉，也不挂每 2 秒看一眼——不然投屏结束之后静音一直播着，没人管。
    func testAStartThatLosesTheRaceWithStopDoesNotLeaveSilencePlaying() {
        let world = Rig()
        let keepAlive = world.keepAlive
        world.playback.whilePlaying { keepAlive.stop() }

        XCTAssertFalse(world.keepAlive.start(), "没开起来")

        XCTAssertFalse(world.keepAlive.isRunning)
        XCTAssertFalse(world.playback.isPlaying(), "刚播的那一下停掉了")
        XCTAssertEqual(world.playback.log, ["play", "stop"])
        XCTAssertEqual(world.recorded, [], "没开起来，不记「开了」")
        XCTAssertEqual(world.clock.pendingCount, 0, "没有挂着的定时器")
        world.clock.advance(by: .seconds(10))
        XCTAssertEqual(world.playback.log, ["play", "stop"], "之后没有人再去播")

        // 下一次照常开得起来。
        XCTAssertTrue(world.keepAlive.start())
        XCTAssertTrue(world.keepAlive.isRunning)
        XCTAssertEqual(world.recorded, ["status=started"])
    }

    /// 实际撞上的那条路：进后台时没播起来，补试的那一次（定时器叫的）播到一半，投屏结束了。
    func testABackgroundRetryThatLosesTheRaceWithTheCastEndingLeavesNothingRunning() async {
        let world = Rig()
        world.playback.refuse(true)
        await world.keepAlive.castWillStart()
        _ = await world.keepAlive.appDidEnterBackgroundWhileCasting()
        world.playback.refuse(false)
        let keepAlive = world.keepAlive
        world.playback.whilePlaying { keepAlive.stop() }

        world.clock.advance(by: .milliseconds(500))

        XCTAssertFalse(world.keepAlive.isRunning, "投屏已经结束：补试的那一次不算数")
        XCTAssertFalse(world.playback.isPlaying())
        // 最后两个 stop：投屏结束停的那一下，和补试的那一次发现自己晚了、把刚播起来的停掉的那一下。
        XCTAssertEqual(world.playback.log, ["play", "play", "play", "stop", "stop"])
        XCTAssertEqual(
            world.recorded,
            ["status=failed", "status=revive_failed reason=background n=1", "status=stopped revives=2"])
        world.clock.advance(by: .seconds(10))
        XCTAssertEqual(world.playback.log.count, 5, "后面两次补试也不来了，也没有人每 2 秒看一眼")
        XCTAssertEqual(world.clock.pendingCount, 0)
    }

    /// 开到一半被喊了停，紧接着别人又开了起来：在播的是新的那一次，晚到的这一下不去停它、也不再记一遍。
    func testAStartThatLosesTheRaceWithAStopAndANewStartLeavesTheNewRunAlone() {
        let world = Rig()
        let keepAlive = world.keepAlive
        world.playback.whilePlaying {
            keepAlive.stop()
            keepAlive.start()
        }

        XCTAssertTrue(world.keepAlive.start(), "现在是开着的（新的那一次开的）")

        XCTAssertTrue(world.keepAlive.isRunning)
        XCTAssertTrue(world.playback.isPlaying())
        XCTAssertEqual(world.playback.log, ["play", "play"], "没有去停")
        XCTAssertEqual(world.recorded, ["status=started"], "只记一遍")
        world.keepAlive.stop()
        XCTAssertEqual(world.recorded.last, "status=stopped revives=0")
        XCTAssertEqual(world.clock.pendingCount, 0, "只有新的那一次挂过定时器，停的时候撤了")
    }

    // MARK: - 控制器的三个时刻

    func testACastStartingTurnsItOnAndACastEndingTurnsItOff() async {
        let world = Rig()

        await world.keepAlive.castWillStart()
        XCTAssertTrue(world.keepAlive.isRunning)

        await world.keepAlive.castDidEnd()
        XCTAssertFalse(world.keepAlive.isRunning)
        XCTAssertEqual(world.recorded, ["status=started", "status=stopped revives=0"])
    }

    func testGoingToTheBackgroundWhileItIsRunningSaysAliveWithoutTouchingThePlayer() async {
        let world = Rig()
        await world.keepAlive.castWillStart()

        let alive = await world.keepAlive.appDidEnterBackgroundWhileCasting()

        XCTAssertTrue(alive)
        XCTAssertEqual(world.playback.log, ["play"])
    }

    func testGoingToTheBackgroundTriesOnceMoreWhenTheStartDidNotPlay() async {
        let world = Rig()
        world.playback.refuse(true)
        await world.keepAlive.castWillStart()
        XCTAssertTrue(world.keepAlive.isRunning, "没播起来也算开着")

        // 进后台时系统还是不让播：答「没保着」。
        let stillRefused = await world.keepAlive.appDidEnterBackgroundWhileCasting()
        XCTAssertFalse(stillRefused)

        // 再进一次后台，这回播起来了。
        world.playback.refuse(false)
        let alive = await world.keepAlive.appDidEnterBackgroundWhileCasting()
        XCTAssertTrue(alive)
        XCTAssertEqual(
            world.recorded,
            [
                "status=failed", "status=revive_failed reason=background n=1",
                "status=revived reason=background n=2",
            ])
    }

    func testGoingToTheBackgroundWithASilentPlayerReplaysOnTheSpot() async {
        let world = Rig()
        await world.keepAlive.castWillStart()
        world.playback.silence()

        let alive = await world.keepAlive.appDidEnterBackgroundWhileCasting()

        XCTAssertTrue(alive)
        XCTAssertEqual(world.playback.log, ["play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=background n=1")
    }

    func testGoingToTheBackgroundDuringACallAnswersNotAliveWithoutPlaying() async {
        let world = Rig()
        await world.keepAlive.castWillStart()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()

        let alive = await world.keepAlive.appDidEnterBackgroundWhileCasting()

        XCTAssertFalse(alive, "正让着通话：没有静音在播，照实答")
        XCTAssertEqual(world.playback.log, ["play"])
    }

    /// 进后台时还是没播起来：答「没保着」，随后 0.5、1、1.5 秒各再试一次，就这三次；之后只剩每 2 秒的那一眼。
    func testAStartThatStillFailsInTheBackgroundIsRetriedThreeMoreTimes() async {
        let world = Rig()
        world.playback.refuse(true)
        await world.keepAlive.castWillStart()
        let alive = await world.keepAlive.appDidEnterBackgroundWhileCasting()
        XCTAssertFalse(alive)
        XCTAssertEqual(world.playback.log.count, 2, "开始时一次，进后台时一次")

        world.clock.advance(by: .milliseconds(499))
        XCTAssertEqual(world.playback.log.count, 2)
        world.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(world.playback.log.count, 3, "0.5 秒后")
        world.clock.advance(by: .milliseconds(1000))
        XCTAssertEqual(world.playback.log.count, 4, "再过 1 秒")
        world.clock.advance(by: .milliseconds(500))
        XCTAssertEqual(world.playback.log.count, 5, "第 2 秒：每 2 秒的那一眼（投屏一开始就挂上了）")
        world.clock.advance(by: .milliseconds(1000))
        XCTAssertEqual(world.playback.log.count, 6, "第 3 秒：补试的第三次")
        world.clock.advance(by: .milliseconds(900))
        XCTAssertEqual(world.playback.log.count, 6, "补试就这三次")
        world.clock.advance(by: .seconds(30))
        XCTAssertEqual(world.playback.log.count, 21, "之后只有每 2 秒的那一眼：第 4、6……32 秒")
        XCTAssertEqual(world.recorded.first, "status=failed")
        XCTAssertTrue(world.recorded.dropFirst().allSatisfy { $0.hasPrefix("status=revive_failed") })
    }

    func testABackgroundRetryThatWorksStartsTheWatchAndEndsTheRetries() async {
        let world = Rig()
        world.playback.refuse(true)
        await world.keepAlive.castWillStart()
        _ = await world.keepAlive.appDidEnterBackgroundWhileCasting()

        world.playback.refuse(false)
        world.clock.advance(by: .milliseconds(500))

        XCTAssertTrue(world.keepAlive.isRunning)
        XCTAssertTrue(world.playback.isPlaying())
        XCTAssertEqual(
            world.recorded,
            [
                "status=failed", "status=revive_failed reason=background n=1",
                "status=revived reason=background n=2",
            ])
        // 之后是平常的兜底：没在播就重新播；补试不再来。
        world.playback.silence()
        world.clock.advance(by: .seconds(2))
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=3")
        XCTAssertEqual(world.playback.log.count, 4)
    }

    func testTheCastEndingCallsOffTheBackgroundRetries() async {
        let world = Rig()
        world.playback.refuse(true)
        await world.keepAlive.castWillStart()
        _ = await world.keepAlive.appDidEnterBackgroundWhileCasting()

        await world.keepAlive.castDidEnd()
        world.playback.refuse(false)
        world.clock.advance(by: .seconds(10))

        XCTAssertFalse(world.keepAlive.isRunning, "投屏已经结束：排着的补试不能把保活再开起来")
        XCTAssertEqual(world.playback.log, ["play", "play", "stop"], "结束之后一次都没再去播")
        XCTAssertEqual(world.clock.pendingCount, 0)
    }

    func testTurningTheSwitchOffCallsOffTheBackgroundRetries() async {
        let world = Rig()
        world.playback.refuse(true)
        await world.keepAlive.castWillStart()
        _ = await world.keepAlive.appDidEnterBackgroundWhileCasting()

        world.allowed.turn(false)
        world.playback.refuse(false)
        world.clock.advance(by: .seconds(10))

        // 开着、还一次都没播起来过，用户把开关关了：补试不来了，每 2 秒的那一眼也不去播。
        XCTAssertFalse(world.playback.isPlaying())
        XCTAssertEqual(world.playback.log.count, 2)
    }

    func testASecondTripToTheBackgroundDoesNotDoubleTheRetries() async {
        let world = Rig()
        world.playback.refuse(true)
        await world.keepAlive.castWillStart()
        _ = await world.keepAlive.appDidEnterBackgroundWhileCasting()
        world.clock.advance(by: .milliseconds(200))
        _ = await world.keepAlive.appDidEnterBackgroundWhileCasting()
        XCTAssertEqual(world.playback.log.count, 3)

        // 第二次进后台之后重新排三次（第 0.7、1.7、3.2 秒）；第一次排的那一轮（第 0.5、1.5 秒……）作废。
        // 看到第 1.9 秒为止：每 2 秒的那一眼还没到。
        world.clock.advance(by: .milliseconds(1700))
        XCTAssertEqual(world.playback.log.count, 5)
    }

    func testWithTheSwitchOffNothingIsPlayedAndTheBackgroundAnswerIsNotAlive() async {
        let world = Rig()
        world.allowed.turn(false)

        await world.keepAlive.castWillStart()
        let alive = await world.keepAlive.appDidEnterBackgroundWhileCasting()
        await world.keepAlive.castDidEnd()

        XCTAssertFalse(alive)
        XCTAssertEqual(world.playback.log, [], "用户不让保活：一次都不去播")
        XCTAssertEqual(world.recorded, [])
    }

    func testTurningTheSwitchOnMidCastTakesEffectAtTheNextTripToTheBackground() async {
        let world = Rig()
        world.allowed.turn(false)
        await world.keepAlive.castWillStart()

        world.allowed.turn(true)
        let alive = await world.keepAlive.appDidEnterBackgroundWhileCasting()

        XCTAssertTrue(alive)
        XCTAssertTrue(world.keepAlive.isRunning)
    }

    func testTurningTheSwitchOffMidCastStillStopsAtTheEnd() async {
        let world = Rig()
        await world.keepAlive.castWillStart()
        world.allowed.turn(false)

        await world.keepAlive.castDidEnd()

        XCTAssertFalse(world.keepAlive.isRunning)
        XCTAssertEqual(world.playback.log, ["play", "stop"])
    }

    // MARK: - 投屏开始时没播起来也算开着；回到前台叫一声

    /// 通话中开投 → 挂断后保活起来。原来开始时让着就算「没开起来」：那一眼没挂上，电话挂了也不再起来。
    func testACastStartingDuringACallStandsByAndPlaysOnceTheCallIsOver() async {
        let world = Rig()
        world.playback.inCall(true)

        await world.keepAlive.castWillStart()
        XCTAssertTrue(world.keepAlive.isRunning, "让着也算开着")
        XCTAssertEqual(world.playback.log, [], "通话中不去播")
        XCTAssertEqual(world.recorded, ["status=held reason=call"])

        world.clock.advance(by: .seconds(6))
        XCTAssertEqual(world.playback.log, [], "还在通话：每一眼都让着")
        XCTAssertEqual(world.recorded, ["status=held reason=call"], "同一个原因只记一条")

        world.playback.inCall(false)
        world.clock.advance(by: .seconds(2))
        XCTAssertTrue(world.playback.isPlaying(), "电话挂了：下一眼就播起来")
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=1")
    }

    /// 同上，电话挂断时系统补发了「打断结束」：当场播起来，不等下一眼。
    func testStandingByThroughACallAnInterruptionEndingStartsThePlayerAtOnce() async {
        let world = Rig()
        world.playback.inCall(true)
        await world.keepAlive.castWillStart()

        world.playback.inCall(false)
        world.keepAlive.disturbed(.interruptionEnded)

        XCTAssertTrue(world.playback.isPlaying())
        XCTAssertEqual(world.recorded, ["status=held reason=call", "status=revived reason=interruption n=1"])
    }

    /// 投屏开始时系统一时不让播：也算开着，下一眼能播了就播起来。
    func testACastStartingWhileTheSystemRefusesStandsByAndPlaysAtTheNextLook() async {
        let world = Rig()
        world.playback.refuse(true)

        await world.keepAlive.castWillStart()
        XCTAssertTrue(world.keepAlive.isRunning)
        XCTAssertEqual(world.recorded, ["status=failed"])

        world.playback.refuse(false)
        world.clock.advance(by: .seconds(2))
        XCTAssertTrue(world.playback.isPlaying())
        XCTAssertEqual(world.recorded, ["status=failed", "status=revived reason=watchdog n=1"])
        await world.keepAlive.castDidEnd()
        XCTAssertEqual(world.recorded.last, "status=stopped revives=1")
        XCTAssertEqual(world.clock.pendingCount, 0)
    }

    /// 播起来过之后用户把开关关了：照旧管到这一次投屏结束（被停了还会重新播）。
    func testOnceItHasPlayedTurningTheSwitchOffDoesNotStopTheRevivals() async {
        let world = Rig()
        await world.keepAlive.castWillStart()
        world.allowed.turn(false)
        world.playback.silence()

        world.clock.advance(by: .seconds(2))

        XCTAssertTrue(world.playback.isPlaying())
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=1")
    }

    /// 投着时被打断（切去相机扫码、被语音打断，「打断结束」没补发）→ 回到前台 → 再进后台：保活在。
    /// 原来回到前台没人叫保活：再进后台的那一下还被「正被打断着」挡住，要等满 15 秒。
    func testComingBackToTheForegroundEndsALostInterruptionSoTheNextTripToTheBackgroundIsCovered() async {
        let world = Rig()
        await world.keepAlive.castWillStart()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.clock.advance(by: .seconds(5))
        XCTAssertFalse(world.playback.isPlaying(), "前提——打断的「结束」没来，还让着")

        await world.keepAlive.appWillEnterForegroundWhileCasting()
        XCTAssertTrue(world.playback.isPlaying(), "回到前台：当场播起来")
        XCTAssertEqual(world.recorded.last, "status=revived reason=foreground n=1")

        let alive = await world.keepAlive.appDidEnterBackgroundWhileCasting()
        XCTAssertTrue(alive, "再进后台：保着")
        XCTAssertEqual(world.playback.log, ["play", "play"])
    }

    /// 回到前台时没在播、可也没被打断着（系统把它停了）：一样当场播起来。还在播的不动它。
    func testComingBackToTheForegroundReplaysASilentPlayerAndLeavesAPlayingOneAlone() async {
        let world = Rig()
        await world.keepAlive.castWillStart()
        await world.keepAlive.appWillEnterForegroundWhileCasting()
        XCTAssertEqual(world.playback.log, ["play"], "在播：不动")

        world.playback.silence()
        await world.keepAlive.appWillEnterForegroundWhileCasting()
        XCTAssertEqual(world.playback.log, ["play", "play"])
    }

    /// 回到前台时电话还没挂：照旧让着，不去抢通话的声音。
    func testComingBackToTheForegroundDuringACallStillYields() async {
        let world = Rig()
        await world.keepAlive.castWillStart()
        world.keepAlive.disturbed(.interruptionBegan)
        world.playback.silence()
        world.playback.inCall(true)

        await world.keepAlive.appWillEnterForegroundWhileCasting()

        XCTAssertFalse(world.playback.isPlaying())
        XCTAssertEqual(world.playback.log, ["play"])
        XCTAssertEqual(world.recorded.last, "status=held reason=call")
    }

    /// 开始时用户还没让保活、投着的时候让了：回到前台的那一下也开（原来只有进后台那一下）。
    func testTurningTheSwitchOnMidCastAlsoTakesEffectOnComingBackToTheForeground() async {
        let world = Rig()
        world.allowed.turn(false)
        await world.keepAlive.castWillStart()
        await world.keepAlive.appWillEnterForegroundWhileCasting()
        XCTAssertEqual(world.playback.log, [], "还没让：不开")

        world.allowed.turn(true)
        await world.keepAlive.appWillEnterForegroundWhileCasting()
        XCTAssertTrue(world.keepAlive.isRunning)
        XCTAssertTrue(world.playback.isPlaying())
    }

    // MARK: - 接在真控制器上

    /// 真的规则接在真的控制器上走一遍（内容源 → 编排器 → 亿连宿 → 虚拟车机都是真的，只有播静音的那一头是假的）：
    /// 开始投屏时开播，正投着进后台答「保着」、控制器记下来，停止时停播。
    func testTheRulesDriveThePlayerThroughARealCast() async throws {
        let world = World()
        world.startCar()
        let playback = FakePlayback()
        let keepAlive = BackgroundKeepAlive(playback: playback, clock: world.clock, notes: world.notes)
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store,
                keepAlive: keepAlive))
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }

        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        XCTAssertTrue(keepAlive.isRunning)
        XCTAssertEqual(playback.log, ["play"])

        await controller.applicationDidEnterBackground()
        try await waitUntil("进后台那一笔记下来了") {
            world.notes.notes(about: "cast.keepalive.background").count == 1
        }
        XCTAssertEqual(world.notes.notes(about: "cast.keepalive.background").first?["alive"], "1")
        XCTAssertEqual(playback.log, ["play"], "已经在保着：进后台不再去播一次")

        await controller.stopCasting()
        // 「停了」是分三步做的：先不算在保着、再叫播放器停、最后记一笔。等到最后那一笔再核——只等头一步的话
        // 后两步可能还没做（4 路挤着跑 2000 遍撞到 2–3 遍：记录里还只有 started）。
        try await waitUntil("保活停了，停的那一笔记下来了") {
            !keepAlive.isRunning && world.notes.notes(about: "app.keepalive").count == 2
        }
        XCTAssertEqual(playback.log, ["play", "stop"])
        XCTAssertEqual(
            world.notes.notes(about: "app.keepalive").compactMap { $0["status"] }, ["started", "stopped"])
    }

    // MARK: - 开了又开

    func testAWatchFromAnEarlierRunDoesNotActOnTheNextOne() {
        let world = Rig()
        world.keepAlive.start()
        world.keepAlive.stop()
        world.keepAlive.start()
        XCTAssertEqual(world.clock.pendingCount, 1, "只有这一次开的时候挂的那一个")

        world.playback.silence()
        world.clock.advance(by: .seconds(2))

        // 只重新播了一次：上一次的定时器没有跟着再播一遍。
        XCTAssertEqual(world.playback.log, ["play", "stop", "play", "play"])
        XCTAssertEqual(world.recorded.last, "status=revived reason=watchdog n=1")
    }
}
