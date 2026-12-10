import CastLinkPorts
import Foundation
import XCTest

@testable import EasyConnSink

/// 四条通道各判各的、互相对照的那套规则（`ChannelWatch`），脱开会话单独核。时刻都写成毫秒。
///
/// 背景（测试台抓包）：断网几秒又通了，各条连接不是一起活过来的——各自要等自己的下一次重传。
/// 控制口先活过来、每秒的心跳照常收发，画面口却还冻着；以前判活是「任何一条通道有数据就算活着」，
/// 于是以为一切正常，画面干等到车机 10 秒超时。
final class EasyConnChannelWatchTests: XCTestCase {
    private typealias Channel = ChannelWatch.Channel

    private func ms(_ value: Int64) -> Int64 { value * 1_000_000 }

    /// 这些用例摆的是规则本身，用的这组数：绝对 6 秒；别的通道 1.5 秒内有数据算网络通着；视频口、控制口 3.3 秒、
    /// 业务口第一条 4.5 秒、第二条 3.3 秒算卡住；嫌疑要站住 0.25 秒。产品现在取的是视频口 5 秒、控制口 4.4 秒、
    /// 业务口第一条 5.4 秒、第二条 4.7 秒（见 `EasyConnLiveness` 里各自的说明），这里照原来的数摆——各条时刻
    /// 都是照它们排的，规则不因为这几个数变。产品默认的那一组由 `testTheStandardTuning…` 那几条钉着。
    private static let tuning = EasyConnLiveness(
        videoStallAfter: .milliseconds(3300), controlStallAfter: .milliseconds(3300),
        c2pStallAfter: .milliseconds(4500), p2cStallAfter: .milliseconds(3300))

    private func watch(armedAt: Int64 = 0) -> ChannelWatch {
        ChannelWatch(tuning: Self.tuning, armedAt: ms(armedAt))
    }

    // MARK: - 产品默认的那一组数

    /// 产品默认：视频口 5 秒、控制口 4.4 秒、业务口第一条 5.4 秒、第二条 4.7 秒（都是测试台真车机应用上量出来
    /// 定的，见 `EasyConnLiveness` 里各自的说明），绝对 6 秒，复查 0.25 秒。
    func testTheStandardTuningWaitsFiveSecondsOnTheVideoPort() {
        let standard = EasyConnLiveness.standard
        XCTAssertEqual(standard.videoStallAfter, .seconds(5))
        // 控制口：车机每秒一个心跳，丢的头一个是静默 1 秒时发的，它 3.15 秒那一次重传在静默 4.15 秒到。
        XCTAssertEqual(standard.controlStallAfter, .milliseconds(4400))
        XCTAssertLessThan(
            standard.controlStallAfter.nanos + standard.stallConfirmation.nanos, standard.silenceLimit.nanos)
        // 业务口第二条：测试台量到的应答最晚 4.44 秒回来。
        XCTAssertEqual(standard.p2cStallAfter, .milliseconds(4700))
        XCTAssertLessThan(
            standard.p2cStallAfter.nanos + standard.stallConfirmation.nanos, standard.silenceLimit.nanos)
        // 业务口第一条：车机每 3 秒一个心跳，测试台量到的「安静一阵自己回来」最晚 5.15 秒。
        XCTAssertEqual(standard.c2pStallAfter, .milliseconds(5400))
        XCTAssertLessThan(
            standard.c2pStallAfter.nanos + standard.stallConfirmation.nanos, standard.silenceLimit.nanos)
        XCTAssertEqual(standard.silenceLimit, .seconds(6))
        XCTAssertEqual(standard.stallConfirmation, .milliseconds(250))
        // 5 秒加一次复查要排在绝对时限前面，不然「卡住」那一档永远轮不到。
        XCTAssertLessThan(
            standard.videoStallAfter.nanos + standard.stallConfirmation.nanos, standard.silenceLimit.nanos)
    }

    /// 产品默认下视频口没了动静、控制口每秒的心跳照常：3.3 秒、4.999 秒都不动（原来的门槛早过了）；满 5 秒
    /// 记嫌疑；0.25 秒后控制口还没有新包就等；它的下一个心跳到了（视频口静默 5.8 秒）判卡住。
    func testWithTheStandardTuningAVideoPortQuietForFiveSecondsIsCaught() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        XCTAssertFalse(watch.worthEvaluating(at: ms(3600)), "原来的 3.3 秒：现在不动")
        assertAlive(watch.evaluate(at: ms(3600)), nextCheck: 5300)
        for time in [Int64(4100), 5100] { watch.received(.control, at: ms(time), periodic: true) }
        XCTAssertFalse(watch.worthEvaluating(at: ms(5299)))
        assertAlive(watch.evaluate(at: ms(5299)), nextCheck: 5300, "差 1 毫秒到 5 秒")
        XCTAssertTrue(watch.worthEvaluating(at: ms(5300)))
        assertAlive(watch.evaluate(at: ms(5300)), nextCheck: 5550)
        assertAlive(watch.evaluate(at: ms(5550)))
        watch.received(.control, at: ms(6100), periodic: true)
        XCTAssertEqual(
            watch.evaluate(at: ms(6100)), .dead(.channelStalled(.video, nanos: ms(5800), witness: .control)))
    }

    /// 产品默认下，嫌疑之后别的通道一直没有新包：视频口自己静默满 6 秒那一档接着管（这两档只差不到 1 秒）。
    func testWithTheStandardTuningTheWholeLimitStillCatchesAVideoPortNobodyVouchesFor() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100, 3100, 4100, 5100])
        assertAlive(watch.evaluate(at: ms(5300)), nextCheck: 5550)
        assertAlive(watch.evaluate(at: ms(6299)))
        XCTAssertEqual(watch.evaluate(at: ms(6300)), .dead(.channelSilent(.video, nanos: ms(6000))))
    }

    /// 让一条通道「表现出周期性」：在给定的几个时刻各收到一个周期性的包，并从第一个时刻起该有数据。
    private func learn(_ watch: inout ChannelWatch, _ channel: Channel, at times: [Int64]) {
        watch.expect(channel, since: ms(times[0]))
        for time in times { watch.received(channel, at: ms(time), periodic: true) }
    }

    private func assertAlive(
        _ verdict: ChannelWatch.Verdict, nextCheck: Int64? = nil, _ message: String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case .alive(let next) = verdict else {
            return XCTFail("应当还活着，实际 \(verdict)。\(message)", file: file, line: line)
        }
        if let nextCheck {
            XCTAssertEqual(next, ms(nextCheck), "下一次该评的时刻。\(message)", file: file, line: line)
        }
    }

    // MARK: - 四条加起来

    /// 握完手之后哪条通道都没动静：差 1 毫秒到 6 秒不判，满 6 秒判；下一次该评的时刻就是满 6 秒那一刻。
    func testEverythingSilentForTheWholeLimitIsDead() {
        var watch = watch()
        assertAlive(watch.evaluate(at: ms(5999)), nextCheck: 6000)
        XCTAssertEqual(watch.evaluate(at: ms(6000)), .dead(.silent(nanos: ms(6000))))
    }

    /// 时限从最后一个包算起，哪条通道的都算。
    func testAnyPacketOnAnyChannelRestartsTheOverallLimit() {
        for channel in Channel.allCases {
            var watch = watch()
            watch.received(channel, at: ms(4300))
            assertAlive(watch.evaluate(at: ms(10_299)), nextCheck: 10_300, "\(channel)")
            XCTAssertEqual(watch.evaluate(at: ms(10_300)), .dead(.silent(nanos: ms(6000))), "\(channel)")
        }
    }

    // MARK: - 没表现出周期性的通道不单独判

    /// 这台车机不在控制口上发心跳（握手里那一个之后就没有了）：控制口一直安静不算事，
    /// 只要别的通道有动静，会话就活着。
    func testAChannelThatNeverShowedACadenceIsNotJudgedOnItsOwn() {
        var watch = watch()
        watch.expect(.control, since: 0)
        watch.received(.control, at: ms(10), periodic: true)  // 握手里的那一个心跳
        watch.expect(.c2p, since: 0)
        XCTAssertFalse(watch.isLearned(.control))
        for second in 1...60 {
            // 业务口每 3 秒一个心跳，视频口一直在拉帧。
            if second % 3 == 0 { watch.received(.c2p, at: ms(Int64(second) * 1000), periodic: true) }
            watch.received(.video, at: ms(Int64(second) * 1000), periodic: true)
            assertAlive(watch.evaluate(at: ms(Int64(second) * 1000 + 500)), "第 \(second) 秒")
        }
    }

    /// 控制口：握手里的一个加上之后的两个，才算「这台车机在控制口上发心跳」。
    func testHowManyPeriodicPacketsItTakesToCount() {
        XCTAssertEqual(ChannelWatch.periodicNeeded(.control), 3)
        XCTAssertEqual(ChannelWatch.periodicNeeded(.c2p), 2)
        XCTAssertEqual(ChannelWatch.periodicNeeded(.video), 2)
        XCTAssertEqual(ChannelWatch.periodicNeeded(.p2c), 1)
        var watch = watch()
        watch.expect(.control, since: 0)
        watch.received(.control, at: ms(10), periodic: true)
        watch.received(.control, at: ms(20))  // 触控之类不是周期性的，不算
        watch.received(.control, at: ms(1010), periodic: true)
        XCTAssertFalse(watch.isLearned(.control))
        watch.received(.control, at: ms(2010), periodic: true)
        XCTAssertTrue(watch.isLearned(.control))
    }

    // MARK: - 一条通道自己静默满时限

    /// 控制口每秒一个心跳，然后没了；别的通道在那之后也只来过一个包（不够当「网络通着」的证据）。
    /// 控制口自己静默满 6 秒就判，不等四条加起来满 6 秒。
    func testAChannelThatShouldHaveDataAndIsSilentForTheLimitIsDead() {
        var watch = watch()
        learn(&watch, .control, at: [100, 1100, 2100])
        watch.received(.video, at: ms(3000))
        // 第 5.4 秒控制口静默 3.3 秒，但视频口那个包已经是 2.4 秒前的了：没有证据说网络通着。
        assertAlive(watch.evaluate(at: ms(5400)), nextCheck: 8100)
        assertAlive(watch.evaluate(at: ms(8099)), nextCheck: 8100)
        XCTAssertEqual(watch.evaluate(at: ms(8100)), .dead(.channelSilent(.control, nanos: ms(6000))))
    }

    /// 此刻不该有数据的通道（画面那一路没在显示；视频口上该我们动）不判，多久都不判。
    func testAChannelThatIsNotExpectedToHaveDataIsNotJudged() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100])
        watch.expect(.video, since: nil)
        for second in 3...40 {
            watch.received(.control, at: ms(Int64(second) * 1000 + 100), periodic: true)
            assertAlive(watch.evaluate(at: ms(Int64(second) * 1000 + 600)), "第 \(second) 秒")
        }
        // 又该有数据了：从这一刻重新算，不是从上一次收到算。
        watch.expect(.video, since: ms(41_000))
        watch.received(.control, at: ms(44_250), periodic: true)
        assertAlive(watch.evaluate(at: ms(44_299)), "差 1 毫秒到 3.3 秒")
    }

    // MARK: - 别的通道通着，这一条卡住了

    /// 测试台抓到的那种局面：控制口活着、每秒的心跳照常，视频口却没了动静。
    /// 视频口静默满 3.3 秒、控制口刚收到过数据 → 记嫌疑；0.25 秒后它还没动静、控制口又来了新的包 → 判卡住。
    func testVideoStuckWhileControlIsAliveIsCaughtAfterTheStallThreshold() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        // 第 3.599 秒：视频口差 1 毫秒到 3.3 秒，不动。
        XCTAssertFalse(watch.worthEvaluating(at: ms(3599)))
        assertAlive(watch.evaluate(at: ms(3599)), nextCheck: 3600)
        // 第 3.6 秒到门槛：控制口 0.5 秒前收到过，网络通着——记下嫌疑，0.25 秒后复查。
        XCTAssertTrue(watch.worthEvaluating(at: ms(3600)))
        assertAlive(watch.evaluate(at: ms(3600)), nextCheck: 3850)
        // 复查时控制口还没有新的包：再等。
        assertAlive(watch.evaluate(at: ms(3850)))
        // 控制口的下一个心跳到了（嫌疑之后的新数据）：判。
        watch.received(.control, at: ms(4100), periodic: true)
        XCTAssertTrue(watch.worthEvaluating(at: ms(4100)))
        XCTAssertEqual(
            watch.evaluate(at: ms(4100)), .dead(.channelStalled(.video, nanos: ms(3800), witness: .control)))
    }

    /// 反过来：视频口在拉帧（很密），控制口卡住。门槛一到就有嫌疑，0.25 秒后视频口早有新包，当场判。
    func testControlStuckWhileVideoIsAliveIsCaughtAQuarterSecondAfterTheThreshold() {
        var watch = watch()
        learn(&watch, .control, at: [100, 1100, 2100])
        watch.expect(.video, since: ms(100))
        for time in stride(from: Int64(100), through: 5400, by: 100) {
            watch.received(.video, at: ms(time), periodic: true)
        }
        assertAlive(watch.evaluate(at: ms(5399)), "差 1 毫秒到 3.3 秒")
        assertAlive(watch.evaluate(at: ms(5400)), nextCheck: 5650)
        watch.received(.video, at: ms(5500), periodic: true)
        assertAlive(watch.evaluate(at: ms(5649)), nextCheck: 5650, "嫌疑还没站住 0.25 秒")
        watch.received(.video, at: ms(5600), periodic: true)
        XCTAssertEqual(
            watch.evaluate(at: ms(5650)), .dead(.channelStalled(.control, nanos: ms(3550), witness: .video)))
    }

    /// 业务口第一条正常的间隔就有 3 秒，门槛比别的口长（这组数里是 4.5 秒）。
    func testTheBusinessChannelGetsALongerThreshold() {
        var watch = watch()
        learn(&watch, .c2p, at: [3000, 6000])
        watch.expect(.video, since: ms(100))
        for time in stride(from: Int64(100), through: 10_400, by: 100) {
            watch.received(.video, at: ms(time), periodic: true)
        }
        assertAlive(watch.evaluate(at: ms(10_499)), "距上一个心跳 4.499 秒")
        watch.received(.video, at: ms(10_500), periodic: true)
        assertAlive(watch.evaluate(at: ms(10_500)), nextCheck: 10_750)
        watch.received(.video, at: ms(10_600), periodic: true)
        watch.received(.video, at: ms(10_700), periodic: true)
        XCTAssertEqual(
            watch.evaluate(at: ms(10_750)), .dead(.channelStalled(.c2p, nanos: ms(4750), witness: .video)))
    }

    /// 心跳发出去了、应答一直不来，而别的通道通着：业务口第二条卡住了。
    func testAnUnansweredHeartbeatWhileOthersAreAliveMeansTheSecondBusinessChannelIsStuck() {
        var watch = watch()
        watch.received(.p2c, at: ms(2010), periodic: true)  // 第一个心跳被应答过：这台车机会答
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        watch.expect(.p2c, since: ms(4000))  // 第 4 秒发的心跳还没应答
        for time in stride(from: Int64(4100), through: 7100, by: 1000) {
            watch.received(.control, at: ms(time), periodic: true)
        }
        assertAlive(watch.evaluate(at: ms(7299)), "心跳发出 3.299 秒")
        // 第 7.3 秒到门槛（控制口 0.2 秒前有包）；第 8.1 秒控制口的新包到了，判。
        assertAlive(watch.evaluate(at: ms(7300)), nextCheck: 7550)
        watch.received(.control, at: ms(8100), periodic: true)
        XCTAssertEqual(
            watch.evaluate(at: ms(8100)), .dead(.channelStalled(.p2c, nanos: ms(4100), witness: .control)))
    }

    /// 嫌疑期间它自己又有了动静：嫌疑作废，从头算。
    func testASuspectThatRevivesIsCleared() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        assertAlive(watch.evaluate(at: ms(3600)), nextCheck: 3850)
        watch.received(.video, at: ms(3700), periodic: true)  // 3.15 秒之后那一次重传过来了
        watch.received(.control, at: ms(4100), periodic: true)
        assertAlive(watch.evaluate(at: ms(4100)))
        XCTAssertFalse(watch.worthEvaluating(at: ms(4100)))
    }

    /// 嫌疑期间它自己又有了动静，之后又安静下去：重新满门槛、重新站住 0.25 秒才算，不沿用上一次的嫌疑
    /// （两次之间没有评过也一样）。
    func testARevivedSuspectStartsOverWhenItGoesQuietAgain() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        assertAlive(watch.evaluate(at: ms(3600)), nextCheck: 3850)
        watch.received(.video, at: ms(3900), periodic: true)
        for time in [Int64(4100), 5100, 6100, 7100] { watch.received(.control, at: ms(time), periodic: true) }
        // 视频口从第 3.9 秒起又静默满 3.3 秒，控制口 0.1 秒前有包：是新起的嫌疑，0.25 秒后复查。
        assertAlive(watch.evaluate(at: ms(7200)), nextCheck: 7450)
    }

    /// 别的通道最后一次收到已经是 1.5 秒以前：不算「网络通着」，不起嫌疑；已有的嫌疑也作废。
    func testAWitnessOlderThanTheWindowIsNoEvidence() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100])
        // 第 3.6 秒：控制口最后一个包在 1.5 秒整之前——还算。
        var atTheEdge = watch
        assertAlive(atTheEdge.evaluate(at: ms(3600)), nextCheck: 3850)
        // 第 3.601 秒才评：超出 1 毫秒，不算。下一次该评的是控制口自己到 3.3 秒的那一刻（第 5.4 秒）；
        // 那时也没有证据，于是只剩「视频口自己静默满 6 秒」。
        assertAlive(watch.evaluate(at: ms(3601)), nextCheck: 5400)
        assertAlive(watch.evaluate(at: ms(5400)), nextCheck: 6300)
        XCTAssertEqual(watch.evaluate(at: ms(6300)), .dead(.channelSilent(.video, nanos: ms(6000))))
    }

    /// 起了嫌疑之后，别的通道也安静了下去（整条链路断了）：没有证据了，嫌疑作废。链路接上后头一个包到了，
    /// 只是新起的嫌疑——还在等重传的那一条也许紧跟着就到，不凭断之前那一次嫌疑当场判。
    func testASuspicionIsDroppedOnceNobodyVouchesAndStartsOverWhenTheLinkReturns() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        assertAlive(watch.evaluate(at: ms(3600)), nextCheck: 3850)
        // 第 4.7 秒：控制口最后一个包已经是 1.6 秒以前。
        assertAlive(watch.evaluate(at: ms(4700)))
        watch.received(.control, at: ms(5500), periodic: true)
        XCTAssertTrue(watch.worthEvaluating(at: ms(5500)))
        assertAlive(watch.evaluate(at: ms(5500)), nextCheck: 5750, "新起的嫌疑，0.25 秒后复查")
    }

    /// 起嫌疑用的那个包自己不算「之后又收到的新数据」：复查时别的通道没有更新的包，接着等；下一个到了才判。
    /// （定时器没赶上、是别的通道来的包带起的那一次评，起嫌疑的时刻就是那个包到的时刻。）
    func testThePacketThatRaisedTheSuspicionDoesNotConfirmIt() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        watch.received(.control, at: ms(4100), periodic: true)
        assertAlive(watch.evaluate(at: ms(4100)), nextCheck: 4350)
        assertAlive(watch.evaluate(at: ms(4350)), "那之后控制口没有新包")
        watch.received(.control, at: ms(5100), periodic: true)
        XCTAssertEqual(
            watch.evaluate(at: ms(5100)), .dead(.channelStalled(.video, nanos: ms(4800), witness: .control)))
    }

    /// 有嫌疑的那条通道此刻不该有数据了，之后又该有：从头算，不沿用上一次的嫌疑——两次之间一次都没评过也一样。
    func testASuspectNoLongerExpectedStartsOverWhenItIsExpectedAgain() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        assertAlive(watch.evaluate(at: ms(3600)), nextCheck: 3850)
        watch.expect(.video, since: nil)
        watch.expect(.video, since: ms(3700))
        for time in [Int64(4100), 5100, 6100] { watch.received(.control, at: ms(time), periodic: true) }
        // 视频口从第 3.7 秒起满 3.3 秒，控制口 0.9 秒前有包（比上一次嫌疑新）：是新起的嫌疑。
        assertAlive(watch.evaluate(at: ms(7000)), nextCheck: 7250)
    }

    /// 有嫌疑的那条通道「从什么时候起该有数据」往后挪了（它自己没收到过包）：评到它还没满门槛，嫌疑作废；
    /// 之后重新满门槛是新起的嫌疑。
    func testASuspectWhoseExpectationMovedLaterStartsOver() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        assertAlive(watch.evaluate(at: ms(3600)), nextCheck: 3850)
        watch.expect(.video, since: ms(3700))
        watch.received(.control, at: ms(4100), periodic: true)
        assertAlive(watch.evaluate(at: ms(4100)), nextCheck: 7000, "下一次是视频口自己又满 3.3 秒的那一刻")
        for time in [Int64(5100), 6100] { watch.received(.control, at: ms(time), periodic: true) }
        assertAlive(watch.evaluate(at: ms(7000)), nextCheck: 7250)
    }

    /// 判活的定时器最晚隔「最短的那个门槛」醒一次：哪一条的门槛最短都算数，视频口的、绝对时限也算。
    func testTheShortestThresholdCountsEveryChannelAndTheWholeLimit() {
        XCTAssertEqual(EasyConnLiveness.standard.shortestStallAfter, .milliseconds(4400), "现在最短的是控制口")
        XCTAssertEqual(EasyConnLiveness(videoStallAfter: .seconds(2)).shortestStallAfter, .seconds(2))
        XCTAssertEqual(EasyConnLiveness(controlStallAfter: .seconds(2)).shortestStallAfter, .seconds(2))
        XCTAssertEqual(EasyConnLiveness(c2pStallAfter: .seconds(1)).shortestStallAfter, .seconds(1))
        XCTAssertEqual(EasyConnLiveness(p2cStallAfter: .seconds(1)).shortestStallAfter, .seconds(1))
        XCTAssertEqual(EasyConnLiveness(silenceLimit: .seconds(3)).shortestStallAfter, .seconds(3))
    }

    // MARK: - 时钟一步跳过几秒

    /// 时钟一下跳了 5 秒（仿真里拨钟；设备从休眠里醒来）：各条通道都「静默了 5 秒」，哪条的包先到是赛跑。
    /// 先到的那一条不能当场把别的判成卡住；别的通道的包随后也到了，嫌疑作废。
    func testAfterAClockJumpTheFirstChannelToHearSomethingDoesNotCondemnTheOthers() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300, 1000])
        learn(&watch, .control, at: [100, 500, 1000])
        learn(&watch, .c2p, at: [400, 1000])
        // 跳到第 6 秒：没有哪条通道 1.5 秒内收到过数据，没有嫌疑。
        assertAlive(watch.evaluate(at: ms(6000)))
        // 视频口的包先到。
        watch.received(.video, at: ms(6000), periodic: true)
        XCTAssertTrue(watch.worthEvaluating(at: ms(6000)))
        assertAlive(watch.evaluate(at: ms(6000)), nextCheck: 6250, "只是嫌疑")
        // 同一时刻（钟没走）控制口、业务口的包也到了。
        watch.received(.control, at: ms(6000), periodic: true)
        watch.received(.c2p, at: ms(6000), periodic: true)
        assertAlive(watch.evaluate(at: ms(6250)))
        XCTAssertFalse(watch.worthEvaluating(at: ms(6250)))
    }

    /// 对照：跳过去之后只有一条通道一直有新数据，别的始终没有——那就是真卡住了。
    func testAfterAClockJumpChannelsThatStaySilentAreStillCaught() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300, 1000])
        learn(&watch, .control, at: [100, 500, 1000])
        watch.received(.video, at: ms(6000), periodic: true)
        assertAlive(watch.evaluate(at: ms(6000)), nextCheck: 6250)
        watch.received(.video, at: ms(6100), periodic: true)
        XCTAssertEqual(
            watch.evaluate(at: ms(6250)), .dead(.channelStalled(.control, nanos: ms(5250), witness: .video)))
    }

    // MARK: - 睡过头：判活的闹钟晚了一秒以上才轮到

    /// 三条口都学过周期，最后一次动静在第 3.1 秒；会话把闹钟排在第 5.1 秒。
    private func aboutToBeFrozen() -> ChannelWatch {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        learn(&watch, .c2p, at: [100, 3100])
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        learn(&watch, .video, at: [100, 200, 3100])
        watch.timerArmed(dueAt: ms(5100))
        return watch
    }

    /// App 被系统冻住 8 秒，第 11.2 秒醒来，闹钟先跑到：读到的是「四条口 8.1 秒没动静」，可车机这段时间发来
    /// 的包都压着没读。这一下不判，一秒之后再评；放过去的这一次留着给会话记一笔（闹钟晚了 6.1 秒、本来按
    /// 「都没动静」判）。压着的包随后读到，满一秒照常评：活着。
    /// 改之前：当场 `silent`，整条重连。
    func testAfterOversleepingTheTimerDoesNotJudgeForASecond() throws {
        var watch = aboutToBeFrozen()
        assertAlive(watch.evaluate(at: ms(11200)), nextCheck: 12200, "晚了 6.1 秒才轮到：不判，一秒后再评")
        let spared = try XCTUnwrap(watch.takeSpared())
        XCTAssertEqual(spared.lateNanos, ms(6100))
        XCTAssertEqual(spared.reason, .silent(nanos: ms(8100)))
        XCTAssertNil(watch.takeSpared(), "取走就清")

        for channel in [Channel.control, .c2p, .video] {
            watch.received(channel, at: ms(11205), periodic: true)
            XCTAssertFalse(watch.worthEvaluating(at: ms(11205)), "这一秒里收到包也不当场评")
        }
        assertAlive(watch.evaluate(at: ms(11700)), nextCheck: 12200, "还在这一秒里")
        watch.timerArmed(dueAt: ms(12200))
        assertAlive(watch.evaluate(at: ms(12200)), "满一秒照常评：各条口都读到过包")
        XCTAssertNil(watch.takeSpared())
    }

    /// 同样冻 8 秒，这回是控制口压着的包先读到、闹钟还没轮到：别的口还没读，本来是「业务口 8.1 秒没动静」当场
    /// 判。认法一样——排着的闹钟已经晚了一秒以上——这一下不值得评、也不判。
    /// 改之前：当场 `channelSilent(c2p)`。
    func testAfterOversleepingAPacketThatArrivesBeforeTheTimerDoesNotCondemnTheOthers() throws {
        var watch = aboutToBeFrozen()
        watch.received(.control, at: ms(11200), periodic: true)
        XCTAssertFalse(watch.worthEvaluating(at: ms(11200)))
        let spared = try XCTUnwrap(watch.takeSpared())
        XCTAssertEqual(spared.lateNanos, ms(6100))
        XCTAssertEqual(spared.reason, .channelSilent(.c2p, nanos: ms(8100)))
        // 闹钟随后轮到：照样等到那一秒满。
        assertAlive(watch.evaluate(at: ms(11201)), nextCheck: 12200)
        XCTAssertNil(watch.takeSpared(), "同一次睡过头只记一笔")
        watch.received(.c2p, at: ms(11210), periodic: true)
        watch.received(.video, at: ms(11215), periodic: true)
        watch.timerArmed(dueAt: ms(12200))
        assertAlive(watch.evaluate(at: ms(12200)))
    }

    /// 对照：醒来之后车机其实已经不在了，一个包都没有。这一秒放过去，满一秒当场判，报的是实打实的时长
    /// （9.1 秒）——时刻一个都没改写，不是从醒来重新数 6 秒。
    func testAfterOversleepingACarThatSaysNothingIsCaughtASecondLater() {
        var watch = aboutToBeFrozen()
        assertAlive(watch.evaluate(at: ms(11200)), nextCheck: 12200)
        watch.timerArmed(dueAt: ms(12200))
        assertAlive(watch.evaluate(at: ms(12199)), nextCheck: 12200, "差 1 毫秒")
        XCTAssertEqual(watch.evaluate(at: ms(12200)), .dead(.silent(nanos: ms(9100))))
    }

    /// 对照：醒来之后只有控制口和视频口读到了包，业务口一直没有：满一秒，按「这条口这么久没动静」判。
    func testAfterOversleepingAChannelThatStaysSilentIsCaughtASecondLater() {
        var watch = aboutToBeFrozen()
        assertAlive(watch.evaluate(at: ms(11200)), nextCheck: 12200)
        watch.received(.control, at: ms(11205), periodic: true)
        watch.received(.video, at: ms(11206), periodic: true)
        watch.timerArmed(dueAt: ms(12200))
        XCTAssertEqual(watch.evaluate(at: ms(12200)), .dead(.channelSilent(.c2p, nanos: ms(9100))))
    }

    /// 晚了不到一秒不算睡过头（平常调度上的迟到）：照常判。门槛就是 `Overslept.slack`。
    func testATimerLessThanASecondLateJudgesAsUsual() {
        var watch = aboutToBeFrozen()
        watch.timerArmed(dueAt: ms(9100))
        XCTAssertEqual(
            watch.evaluate(at: ms(9100) + Overslept.slack.nanos - 1), .dead(.silent(nanos: ms(7000) - 1)))
        XCTAssertNil(watch.takeSpared())

        var onTheDot = aboutToBeFrozen()
        onTheDot.timerArmed(dueAt: ms(9100))
        assertAlive(
            onTheDot.evaluate(at: ms(9100) + Overslept.slack.nanos), nextCheck: 11100, "正好晚一秒：算")
        XCTAssertEqual(onTheDot.takeSpared()?.reason, .silent(nanos: ms(7000)))
    }

    /// 冻了 5.8 秒（醒来时离「6 秒没动静」还差 0.1 秒）：这一刻本来也不判，没有要记的；可照原来的排法 0.1 秒
    /// 之后就评、压着的包那时未必读完。认出睡过头了，同样等满一秒。
    func testOversleepingJustShortOfTheLimitStillWaitsTheFullSecond() {
        var watch = aboutToBeFrozen()
        assertAlive(watch.evaluate(at: ms(9000)), nextCheck: 10000, "不是 0.1 秒之后的第 9.1 秒")
        XCTAssertNil(watch.takeSpared(), "这一刻本来也不到判的时候：不记")
    }

    /// 没人告诉它闹钟排在哪一刻（会话没在排闹钟的用法、别的用例）：和以前一样，照此刻的时刻判。
    func testWithoutAnArmedTimerNothingChanges() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        XCTAssertEqual(watch.evaluate(at: ms(11200)), .dead(.silent(nanos: ms(8100))))
    }

    // MARK: - 总账：对面的节拍、最长一次静默；安静了好一阵自己又回来的记一笔

    /// 控制口每秒一个心跳，断了一下网：最后一个心跳之后 4.15 秒才又来（对面那次重传到了）。这一次留给会话
    /// 记一笔（哪条口、安静了多久），总账里的最长静默也是它。平常一秒一个的不记。
    func testAChannelThatComesBackAfterALongQuietIsOfferedForANote() throws {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        XCTAssertNil(watch.takeRevival(), "一秒一个：不记")
        watch.received(.control, at: ms(7250), periodic: true)
        let revival = try XCTUnwrap(watch.takeRevival())
        XCTAssertEqual(revival.channel, .control)
        XCTAssertEqual(revival.quietNanos, ms(4150))
        XCTAssertNil(watch.takeRevival(), "取走就清")
        XCTAssertEqual(watch.heard(.control).longestQuiet, ms(4150))
        watch.received(.control, at: ms(8250), periodic: true)
        XCTAssertNil(watch.takeRevival())
        XCTAssertEqual(watch.heard(.control).longestQuiet, ms(4150), "最长的那一次留着")
    }

    /// 门槛比各条口平常的节拍多 1 秒：业务口第一条平常 3 秒才一个心跳，3 秒多的不记，4 秒才记；别的 2 秒。
    func testWhatCountsAsALongQuietFollowsEachChannelsOwnBeat() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        learn(&watch, .c2p, at: [100, 3100, 6100])
        watch.received(.c2p, at: ms(10099), periodic: true)
        XCTAssertNil(watch.takeRevival(), "3.999 秒：还算平常")
        watch.received(.c2p, at: ms(14099), periodic: true)
        XCTAssertEqual(watch.takeRevival()?.quietNanos, ms(4000))

        learn(&watch, .video, at: [100, 200, 300])
        watch.received(.video, at: ms(2299), periodic: true)
        XCTAssertNil(watch.takeRevival(), "1.999 秒")
        watch.received(.video, at: ms(4299), periodic: true)
        XCTAssertEqual(watch.takeRevival()?.channel, .video)
    }

    /// 不该有数据的时候（视频口轮到我们发、车机在别的界面）安静多久都不算。
    func testQuietWhileNothingIsExpectedIsNotCounted() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        learn(&watch, .video, at: [100, 200, 300])
        watch.expect(.video, since: nil)
        watch.received(.video, at: ms(20000), periodic: true)
        XCTAssertNil(watch.takeRevival())
        XCTAssertEqual(watch.heard(.video).longestQuiet, ms(100), "该有数据的时候最长只安静过 0.1 秒")
    }

    /// 业务口第二条：我们的心跳等了多久才有应答，由会话来报（应答一到这条口就不再「该有应答」）。
    func testHowLongAHeartbeatWaitedForItsAnswerIsReportedByTheSession() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        watch.answered(.p2c, after: ms(12), at: ms(2012))
        XCTAssertNil(watch.takeRevival(), "几毫秒就答了")
        watch.answered(.p2c, after: ms(3761), at: ms(7761))
        let revival = watch.takeRevival()
        XCTAssertEqual(revival?.channel, .p2c)
        XCTAssertEqual(revival?.quietNanos, ms(3761))
        XCTAssertEqual(watch.heard(.p2c).longestQuiet, ms(3761))
    }

    /// 断网盖住了两个心跳（第 2 秒、第 4 秒发的），头一个的应答第 6.15 秒到：等了 4.15 秒，记这一个数。这时
    /// 第二个还没被应答，这条口「该有应答」挪到了第 4 秒；跟着记这个包到了的时候不再按它另量一个 2.15 秒——
    /// 原来会把刚报的 4.15 秒盖成 2.15 秒，还多占一次名额。
    func testAnAnswerThatLeavesALaterHeartbeatStillWaitingIsCountedOnceAtItsOwnWait() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        watch.received(.p2c, at: ms(100), periodic: true)
        watch.expect(.p2c, since: ms(2000))
        watch.answered(.p2c, after: ms(4150), at: ms(6150))
        watch.expect(.p2c, since: ms(4000))
        watch.received(.p2c, at: ms(6150), periodic: true)
        let revival = watch.takeRevival()
        XCTAssertEqual(revival?.channel, .p2c)
        XCTAssertEqual(revival?.quietNanos, ms(4150))
        XCTAssertNil(watch.takeRevival())
        XCTAssertEqual(watch.heard(.p2c).longestQuiet, ms(4150))
        // 第二个心跳的应答紧跟着也到了（压着的几个是一起到的）：这条口的安静在头一个到的时候就结束了，不再算
        // 「又等了 2.15 秒」。
        watch.answered(.p2c, after: ms(2150), at: ms(6150))
        watch.expect(.p2c, since: nil)
        watch.received(.p2c, at: ms(6150), periodic: true)
        XCTAssertNil(watch.takeRevival())
        XCTAssertEqual(watch.heard(.p2c).longestQuiet, ms(4150))
    }

    /// 对面的节拍：相邻两个周期性的包最常见隔多久。夹在中间的别的包（触控）不算节拍，照样数进包数；断一下网
    /// 之后晚到的那一个和后面准点的那一个隔得短，不把节拍带偏；换了连接接着数，但不拿两条连接各一个心跳去量。
    func testTheMostCommonGapBetweenPeriodicPacketsIsThePeersBeat() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        watch.expect(.control, since: 0)
        XCTAssertNil(watch.heard(.control).beat)
        watch.received(.control, at: ms(100), periodic: true)
        watch.received(.control, at: ms(600))
        for time in [Int64(1104), 2108, 3112] { watch.received(.control, at: ms(time), periodic: true) }
        // 晚到 250 毫秒的一个，后面那个准点：这一对只隔 754 毫秒。
        watch.received(.control, at: ms(4366), periodic: true)
        watch.received(.control, at: ms(5120), periodic: true)
        XCTAssertEqual(watch.heard(.control).beat, ms(1004))
        XCTAssertEqual(watch.heard(.control).packets, 7)

        watch.reset(.control)
        watch.received(.control, at: ms(5300), periodic: true)
        XCTAssertEqual(watch.heard(.control).beat, ms(1004), "新连接的头一个心跳不和旧连接的最后一个比")
        XCTAssertEqual(watch.heard(.control).packets, 8, "总账接着数")
    }

    /// 测试台上的一条会话（断了四次网，业务口第二条 22 个应答）量出来的「节拍」是 0：我们每 2 秒问
    /// 一次，应答前后隔 2000 毫秒上下几毫秒，正好被 50 毫秒一档的交界劈成两半；每次断网压着的三个应答一起到，
    /// 那几对「隔 0 毫秒」反倒成了最多的一档。压着一起到的不是节拍，交界两边的要合着数。
    func testABeatOnTheEdgeOfTwoBinsIsFoundAndAnswersThatArriveTogetherAreNotABeat() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        var at: Int64 = 2000
        watch.received(.p2c, at: ms(at), periodic: true)
        for _ in 1...4 {
            for gap in [Int64(1996), 2004] {
                at += gap
                watch.received(.p2c, at: ms(at), periodic: true)
            }
            // 断了一下网：三个心跳的应答压着，4.4 秒之后一起到；再下一个离得近。
            at += 4400
            for _ in 1...3 { watch.received(.p2c, at: ms(at), periodic: true) }
            at += 1600
            watch.received(.p2c, at: ms(at), periodic: true)
        }
        XCTAssertEqual(watch.heard(.p2c).packets, 25)
        XCTAssertEqual(watch.heard(.p2c).beat, ms(2000), "8 对隔 1996 / 2004 毫秒的合着数")
        XCTAssertEqual(watch.heard(.p2c).beatPairs, 8, "节拍是拿这 8 对算的；压着的、断网里隔出来的都不在里面")
    }

    /// 一两对说不上「最常见」：测试台上一条只收到 13 个包的会话，业务口第一条的「节拍」报成了 6179 毫秒
    /// （断网里隔出来的那一对）。同一处不到 3 对的不报。
    func testOneOrTwoPairsAreNotABeat() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        for time in [Int64(100), 3170, 9349] { watch.received(.c2p, at: ms(time), periodic: true) }
        XCTAssertNil(watch.heard(.c2p).beat, "一对 3070、一对 6179")
        XCTAssertEqual(watch.heard(.c2p).beatPairs, 1, "节拍不报，落在同一处的有几对照报")
        watch.received(.c2p, at: ms(12419), periodic: true)
        XCTAssertNil(watch.heard(.c2p).beat, "3070 的才两对")
        XCTAssertEqual(watch.heard(.c2p).beatPairs, 2)
        watch.received(.c2p, at: ms(15489), periodic: true)
        XCTAssertEqual(watch.heard(.c2p).beat, ms(3070), "三对了")
        XCTAssertEqual(watch.heard(.c2p).beatPairs, 3)
        XCTAssertEqual(ChannelWatch(tuning: .standard, armedAt: 0).heard(.c2p).beatPairs, 0, "一对都没有")
    }

    /// 视频口上来要画面的请求本来就只隔十几、几十毫秒：照量，不当成「压着一起到的」。
    func testTheVideoChannelsBeatMayBeAFewMilliseconds() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        for time in [Int64(100), 133, 166, 199, 232] { watch.received(.video, at: ms(time), periodic: true) }
        XCTAssertEqual(watch.heard(.video).beat, ms(33))
        // 心跳这一类的口上，隔这么短的不量。
        for time in [Int64(100), 133, 166, 199, 232] {
            watch.received(.control, at: ms(time), periodic: true)
        }
        XCTAssertNil(watch.heard(.control).beat)
        XCTAssertEqual(watch.heard(.control).packets, 5, "包照数")
    }

    /// 一条会话只留头 20 次给会话记；之后的不再给，最长静默照样更新。
    func testOnlyTheFirstTwentyComebacksAreOffered() {
        var watch = ChannelWatch(tuning: .standard, armedAt: 0)
        learn(&watch, .control, at: [100, 1100, 2100])
        var at: Int64 = 2100
        for round in 1...ChannelWatch.notedRevivals {
            at += 2500
            watch.received(.control, at: ms(at), periodic: true)
            XCTAssertNotNil(watch.takeRevival(), "第 \(round) 次")
        }
        at += 5000
        watch.received(.control, at: ms(at), periodic: true)
        XCTAssertNil(watch.takeRevival(), "第 21 次不再给")
        XCTAssertEqual(watch.heard(.control).longestQuiet, ms(5000))
    }

    /// 进程被冻了 8 秒再醒来（见「睡过头」）：压着的包读到时各条口「安静了 8 秒」，那是我们自己没在读，不是
    /// 链路上的——不记、不算进最长静默。
    func testQuietWhileTheProcessWasFrozenIsNotCounted() {
        var watch = aboutToBeFrozen()
        _ = watch.takeRevival()  // 摆台子时视频口那一下（0.2 秒到 3.1 秒）不是这里要看的
        assertAlive(watch.evaluate(at: ms(11200)), nextCheck: 12200)
        watch.received(.control, at: ms(11205), periodic: true)
        watch.answered(.p2c, after: ms(8100), at: ms(11206))
        XCTAssertNil(watch.takeRevival())
        XCTAssertEqual(watch.heard(.control).longestQuiet, ms(1000))
        XCTAssertEqual(watch.heard(.p2c).longestQuiet, 0)

        // 包先到、闹钟还没轮到的那种先后也一样。
        var other = aboutToBeFrozen()
        _ = other.takeRevival()
        other.received(.control, at: ms(11200), periodic: true)
        XCTAssertNil(other.takeRevival())
        XCTAssertEqual(other.heard(.control).longestQuiet, ms(1000))

        // 醒来头一个读到的就是心跳的应答（会话先报「等了多久」，再记这个包到了）：也一样。
        var answerFirst = aboutToBeFrozen()
        _ = answerFirst.takeRevival()
        answerFirst.answered(.p2c, after: ms(8100), at: ms(11200))
        XCTAssertNil(answerFirst.takeRevival())
        XCTAssertEqual(answerFirst.heard(.p2c).longestQuiet, 0)
    }

    // MARK: - 宽限：车机不在投屏页面

    /// 车机在别的界面，手机能收到的只有业务口上每 3 秒一个的心跳。断网 2 秒，断网里发的那个心跳错过了
    /// 1.47 秒那次重传、要到第 12.15 秒才到：第 12 秒时距上一个心跳满 6 秒。正常的时限会在这里判死
    /// （重连的邀请把车机的投屏应用拉回前台）；宽限里不判，心跳到了接着走。
    func testWhileRelaxedAHeartbeatThatMissedARetransmissionDoesNotKillTheSession() {
        var strict = watch()
        learn(&strict, .c2p, at: [3000, 6000])
        var relaxed = strict
        relaxed.setRelaxed(true, at: ms(6500))

        XCTAssertEqual(strict.evaluate(at: ms(12_000)), .dead(.silent(nanos: ms(6000))), "对照：正常的时限")
        assertAlive(relaxed.evaluate(at: ms(12_000)), nextCheck: 18_000)
        relaxed.received(.c2p, at: ms(12_150), periodic: true)
        assertAlive(relaxed.evaluate(at: ms(12_150)), nextCheck: 24_150)
    }

    /// 宽限里的时限是 12 秒，照样准点：四条加起来、单独一条都是。
    func testWhileRelaxedTheLimitIsTwelveSeconds() {
        var silent = watch()
        learn(&silent, .c2p, at: [3000, 6000])
        silent.setRelaxed(true, at: ms(6500))
        assertAlive(silent.evaluate(at: ms(17_999)), nextCheck: 18_000)
        XCTAssertEqual(silent.evaluate(at: ms(18_000)), .dead(.silent(nanos: ms(12_000))))

        // 业务口第一条照常，第二条上第 8 秒发的心跳一直没有应答。
        var deaf = watch()
        learn(&deaf, .c2p, at: [3000, 6000])
        deaf.received(.p2c, at: ms(6010), periodic: true)
        deaf.setRelaxed(true, at: ms(6500))
        deaf.expect(.p2c, since: ms(8000))
        for time in stride(from: Int64(9000), through: 18_000, by: 3000) {
            deaf.received(.c2p, at: ms(time), periodic: true)
        }
        assertAlive(deaf.evaluate(at: ms(19_999)), nextCheck: 20_000)
        XCTAssertEqual(deaf.evaluate(at: ms(20_000)), .dead(.channelSilent(.p2c, nanos: ms(12_000))))
    }

    /// 宽限里不做「别的通道通着、这条卡住了」那一档：断网之后各条连接各等各的重传，先接上的那条
    /// 不能把还在等重传的那条判成卡住。收到包也不用当场评。
    func testWhileRelaxedALiveChannelDoesNotCondemnASilentOne() {
        var watch = watch()
        learn(&watch, .c2p, at: [3000, 6000])
        watch.received(.p2c, at: ms(6010), periodic: true)
        watch.setRelaxed(true, at: ms(6500))
        watch.expect(.p2c, since: ms(8000))
        // 第 8 秒发的心跳一直没有应答；业务口第一条上的包很密。下一次该评的始终是第二条自己满 12 秒那一刻。
        for time in stride(from: Int64(8100), through: 19_900, by: 100) {
            watch.received(.c2p, at: ms(time), periodic: true)
            XCTAssertFalse(watch.worthEvaluating(at: ms(time)), "第 \(time) 毫秒")
            assertAlive(watch.evaluate(at: ms(time)), nextCheck: 20_000, "第 \(time) 毫秒")
        }
    }

    /// 进宽限时已有的嫌疑作废。
    func testEnteringTheRelaxedRegimeDropsASuspicion() {
        var watch = watch()
        learn(&watch, .video, at: [100, 200, 300])
        learn(&watch, .control, at: [100, 1100, 2100, 3100])
        assertAlive(watch.evaluate(at: ms(3600)), nextCheck: 3850)
        watch.setRelaxed(true, at: ms(3700))
        watch.received(.control, at: ms(4100), periodic: true)
        assertAlive(watch.evaluate(at: ms(4100)), nextCheck: 12_300, "视频口自己满 12 秒的那一刻")
    }

    /// 回到正常：宽限里攒下的静默不拿 6 秒去量，各条从回来的那一刻重新算——四条加起来的那一档也是。
    func testLeavingTheRelaxedRegimeStartsTheShortLimitsFromThatMoment() {
        var watch = watch()
        learn(&watch, .c2p, at: [3000, 6000])
        watch.received(.p2c, at: ms(6010), periodic: true)
        watch.setRelaxed(true, at: ms(6500))
        watch.expect(.p2c, since: ms(8000))
        // 第 15 秒回来：业务口两条都已经静默 7 秒以上（宽限里不算事）。
        watch.setRelaxed(false, at: ms(15_000))
        XCTAssertFalse(watch.relaxed)
        assertAlive(watch.evaluate(at: ms(15_000)), "回来的那一刻不判")
        // 之后发的心跳照旧把「该有应答」记在最早那个没应答的心跳上：也不从那么早算。
        watch.expect(.p2c, since: ms(8000))
        assertAlive(watch.evaluate(at: ms(20_999)), nextCheck: 21_000, "回来之后差 1 毫秒到 6 秒")
        XCTAssertEqual(watch.evaluate(at: ms(21_000)), .dead(.silent(nanos: ms(6000))))

        // 回来之后别的通道通着：对照那一档也从回来的那一刻算（业务口第二条 3.3 秒）。
        var witnessed = self.watch()
        learn(&witnessed, .c2p, at: [3000, 6000])
        witnessed.received(.p2c, at: ms(6010), periodic: true)
        witnessed.setRelaxed(true, at: ms(6500))
        witnessed.expect(.p2c, since: ms(8000))
        witnessed.setRelaxed(false, at: ms(15_000))
        for time in stride(from: Int64(15_100), through: 18_200, by: 100) {
            witnessed.received(.video, at: ms(time))
        }
        assertAlive(witnessed.evaluate(at: ms(18_299)), "回来之后差 1 毫秒到 3.3 秒")
        assertAlive(witnessed.evaluate(at: ms(18_300)), nextCheck: 18_550)
        witnessed.received(.video, at: ms(18_400))
        XCTAssertEqual(
            witnessed.evaluate(at: ms(18_550)), .dead(.channelStalled(.p2c, nanos: ms(3550), witness: .video))
        )
    }

    /// 进宽限之前起的嫌疑不带到回来之后：回来之后要重新站住 0.25 秒才算数。
    func testASuspicionFromBeforeTheRelaxedRegimeDoesNotCarryOver() {
        var watch = watch()
        learn(&watch, .c2p, at: [3000, 6000])
        watch.received(.p2c, at: ms(6010), periodic: true)
        watch.expect(.p2c, since: ms(6100))
        watch.received(.video, at: ms(9300))
        assertAlive(watch.evaluate(at: ms(9400)), nextCheck: 9650, "业务口第二条 3.3 秒没应答，视频口通着：起了嫌疑")
        watch.setRelaxed(true, at: ms(9500))
        watch.setRelaxed(false, at: ms(15_000))
        for time in stride(from: Int64(15_100), through: 18_200, by: 100) {
            watch.received(.video, at: ms(time))
        }
        // 回来之后 3.3 秒：是新起的嫌疑（0.25 秒后复查），不是凭 9.4 秒那一次当场判。
        assertAlive(watch.evaluate(at: ms(18_300)), nextCheck: 18_550)
    }

    /// 宽限的时限配得比正常的还短：按正常的算，不会「切走了反而判得更快」。
    func testTheRelaxedLimitIsNeverShorterThanTheNormalOne() {
        var tuning = EasyConnLiveness.standard
        tuning.awaySilenceLimit = .seconds(2)
        var watch = ChannelWatch(tuning: tuning, armedAt: 0)
        watch.setRelaxed(true, at: 0)
        assertAlive(watch.evaluate(at: ms(5999)), nextCheck: 6000)
        XCTAssertEqual(watch.evaluate(at: ms(6000)), .dead(.silent(nanos: ms(6000))))
    }

    // MARK: - 换了连接

    /// 画面那一路换了新连接（车机从后台回来）：之前在旧连接上见过的不作数，重新见到周期性才又开始判。
    func testANewConnectionStartsOverUnlearned() {
        var watch = watch()
        learn(&watch, .control, at: [100, 1100, 2100])
        XCTAssertTrue(watch.isLearned(.control))
        watch.reset(.control)
        XCTAssertFalse(watch.isLearned(.control))
        watch.expect(.control, since: ms(10_000))
        watch.received(.control, at: ms(10_010), periodic: true)  // 新连接握手里的那一个
        for time in stride(from: Int64(10_100), through: 30_000, by: 100) {
            watch.received(.video, at: ms(time), periodic: true)
        }
        assertAlive(watch.evaluate(at: ms(30_000)), "新连接上只见过握手里的一个心跳：不单独判它")
    }

    // MARK: - 有没有别的口做见证（只重建画面还是整条重连）

    /// `hasWitness`：画面那一路的口静默满时限、要判「只重建画面还是整条重连」时问它——除了那条口之外，别的口
    /// 在最近「时限的五分之三」之内收到过东西（这组数里时限 6 秒，窗口 3.6 秒），就算网络还通着。
    ///
    /// 摆的是「两条画面的口都卡住、只剩业务口第一条还活着」：车机 3 秒一个心跳，最近那一个离现在随时可能
    /// 接近 3 秒。窗口比这长，才认得出它活着。
    func testABusinessPortBeatingEveryThreeSecondsCountsAsAWitness() {
        var watch = watch()
        learn(&watch, .c2p, at: [0, 3000, 6000])
        learn(&watch, .control, at: [0, 1000, 2000, 3000])
        // 控制口第 3 秒之后不再有，到第 9 秒静满 6 秒。业务口第一条最近一个在第 6 秒，离现在整 3 秒。
        XCTAssertTrue(watch.hasWitness(besides: .control, at: ms(9000)), "3 秒前的心跳在 3.6 秒的窗口里")
        // 窗口的边：离现在差 1 毫秒到 3.6 秒还算，满 3.6 秒不算。
        XCTAssertTrue(watch.hasWitness(besides: .control, at: ms(9599)))
        XCTAssertFalse(watch.hasWitness(besides: .control, at: ms(9600)))
    }

    /// 真黑洞里各条口是一起没的：别的口最后一个包只比这条口的晚一点，到这条口静满时限时它们也静了一大半
    /// 时限以上——不算见证，该整条重连。头一版拿各口自己的 `stallAfter` 当窗口，这两种都被当成了见证。
    func testChannelsThatWentQuietTogetherWithTheStalledOneAreNotWitnesses() {
        // 控制口最后一个心跳在第 5 秒；别的口一直收到第 6 秒（晚一个心跳间隔），然后全黑。
        var watch = watch()
        learn(&watch, .control, at: [3000, 4000, 5000])
        learn(&watch, .c2p, at: [0, 3000, 6000])
        learn(&watch, .video, at: [5000, 5500, 6000])
        // 第 11 秒控制口静满 6 秒，别的口静了 5 秒。
        XCTAssertFalse(watch.hasWitness(besides: .control, at: ms(11_000)), "别的口也静了 5 秒：一起没的")

        // 控制口先安静了时限的两成（1.2 秒），然后全黑。
        var early = self.watch()
        learn(&early, .control, at: [2800, 3800, 4800])
        learn(&early, .c2p, at: [0, 3000, 6000])
        learn(&early, .video, at: [5000, 5500, 6000])
        // 第 10.8 秒控制口静满 6 秒，别的口静了 4.8 秒（八成）。
        XCTAssertFalse(early.hasWitness(besides: .control, at: ms(10_800)), "别的口静了八成时限：不是见证")
    }

    /// 窗口跟着时限走，不是定死的秒数：时限压到 1 秒，窗口就是 0.6 秒。
    func testTheWitnessWindowScalesWithTheLimitInForce() {
        var tuning = Self.tuning
        tuning.silenceLimit = .seconds(1)
        var watch = ChannelWatch(tuning: tuning, armedAt: 0)
        learn(&watch, .c2p, at: [0, 500])
        XCTAssertTrue(watch.hasWitness(besides: .control, at: ms(1099)), "0.599 秒前收到过")
        XCTAssertFalse(watch.hasWitness(besides: .control, at: ms(1100)), "满 0.6 秒")
    }

    /// 那条口自己不算自己的见证；没收到过东西的口不算。
    func testTheStalledChannelAndNeverHeardChannelsAreNotWitnesses() {
        var watch = watch()
        learn(&watch, .video, at: [0, 2000, 4000])
        // 只有视频口收到过。问「除了视频口还有没有见证」：没有（别的口一个包都没来过）。
        XCTAssertFalse(watch.hasWitness(besides: .video, at: ms(4100)), "别的口没收到过东西，不是见证")
        // 问「除了控制口」：视频口 0.1 秒前刚收到过，它是见证。
        XCTAssertTrue(watch.hasWitness(besides: .control, at: ms(4100)), "视频口刚收到过")
    }
}
