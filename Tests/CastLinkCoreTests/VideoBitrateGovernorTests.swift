import CastLinkCore
import CastLinkPorts
import XCTest

/// 码率调节器的规则，逐条核。时间全部是用例自己给的纳秒，没有真实时钟。
final class VideoBitrateGovernorTests: XCTestCase {
    private static let framesPerSecond = 30
    private static let frameNanos: Int64 = 1_000_000_000 / 30
    private static let millisecond: Int64 = 1_000_000

    private func make(ceiling: Int = 4_000_000, start: Int = 1_500_000, floor: Int = 500_000)
        -> VideoBitrateGovernor
    {
        VideoBitrateGovernor(
            .init(
                ceiling: ceiling, framesPerSecond: Self.framesPerSecond, start: start, floor: floor))
    }

    /// 按 30 帧/秒连着送 `seconds` 秒的帧：码率 `bitrate`，每帧在队里等了 `wait(第几帧)` 纳秒。
    /// 返回这段时间里调节器给出的新上限（按先后）；`clock` 往前走到最后一帧之后。
    @discardableResult
    private func feed(
        _ governor: inout VideoBitrateGovernor, clock: inout Int64, seconds: Double, bitrate: Int,
        wait: (Int) -> Int64
    ) -> [Int] {
        var changes: [Int] = []
        let bytesPerFrame = bitrate / 8 / Self.framesPerSecond
        let frames = Int((seconds * Double(Self.framesPerSecond)).rounded())
        for index in 0..<frames {
            if let limit = governor.frameSent(
                bytes: bytesPerFrame, waitedNanos: wait(index), nowNanos: clock)
            {
                changes.append(limit)
            }
            clock += Self.frameNanos
        }
        return changes
    }

    private func feed(
        _ governor: inout VideoBitrateGovernor, clock: inout Int64, seconds: Double, bitrate: Int,
        waitMillis: Int64 = 0
    ) -> [Int] {
        feed(&governor, clock: &clock, seconds: seconds, bitrate: bitrate) { _ in
            waitMillis * Self.millisecond
        }
    }

    /// 一帧一帧送，直到调节器给出新的上限为止；返回用了多少秒和新上限。到 `within` 秒还没变返回 nil。
    ///
    /// 调节器一做决定就开始下一个观察窗口。停在这一帧上，下一段送的帧就整段落在新窗口里——
    /// 按固定时长分段送的话，上一段剩下的几帧会混进下一个窗口，把「排队」和「没排队」的帧搅在一起。
    private func feedUntilChange(
        _ governor: inout VideoBitrateGovernor, clock: inout Int64, bitrate: Int, waitMillis: Int64 = 0,
        within seconds: Double
    ) -> (seconds: Double, limit: Int)? {
        let bytesPerFrame = bitrate / 8 / Self.framesPerSecond
        let begin = clock
        let frames = Int((seconds * Double(Self.framesPerSecond)).rounded())
        for _ in 0..<frames {
            let now = clock
            clock += Self.frameNanos
            if let limit = governor.frameSent(
                bytes: bytesPerFrame, waitedNanos: waitMillis * Self.millisecond, nowNanos: now)
            {
                return (Double(now - begin) / 1e9, limit)
            }
        }
        return nil
    }

    /// 让调节器因排队降一次：链路只带得动 `linkBitrate`，每帧都等了 200ms。返回降完之后的上限。
    private func congest(
        _ governor: inout VideoBitrateGovernor, clock: inout Int64, linkBitrate: Int,
        file: StaticString = #filePath, line: UInt = #line
    ) -> Int {
        let change = feedUntilChange(
            &governor, clock: &clock, bitrate: linkBitrate, waitMillis: 200, within: 1.5)
        XCTAssertNotNil(change, "持续排队应当降一次", file: file, line: line)
        return governor.limit
    }

    // MARK: - 起步

    func testStartsLowAndIsClampedBetweenFloorAndCeiling() {
        XCTAssertEqual(make().limit, 1_500_000)
        XCTAssertEqual(make(ceiling: 1_000_000).limit, 1_000_000, "上限比起步值低：从上限起步")
        XCTAssertEqual(make(start: 100_000).limit, 500_000, "起步值比下限低：从下限起步")
        let tiny = make(ceiling: 300_000)
        XCTAssertEqual(tiny.limit, 300_000)
        XCTAssertEqual(tiny.configuration.floor, 300_000, "上限比下限还低时下限跟着降")
    }

    // MARK: - 爬升

    /// 没排队、而且实际送出的码率贴着上限：每个窗口乘 1.5，到上限为止。
    func testClimbsByHalfEachHealthyWindowUntilTheCeiling() {
        var governor = make()
        var clock: Int64 = 0
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 0.6, bitrate: 1_500_000), [2_250_000])
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 0.6, bitrate: 2_250_000), [3_375_000])
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 0.6, bitrate: 3_375_000), [4_000_000])
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 3, bitrate: 4_000_000), [], "到了上限不再动")
        XCTAssertEqual(governor.limit, 4_000_000)
    }

    /// 没排队，但源出的码率远低于上限（画面没怎么变）：没有「链路带得动」的证据，不往上走。
    func testDoesNotClimbWithoutEvidenceThatTheLinkCarriedIt() {
        var governor = make()
        var clock: Int64 = 0
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 5, bitrate: 300_000), [])
        XCTAssertEqual(governor.limit, 1_500_000)
    }

    /// 证据的门槛是当前上限的七成：1.5 Mbps 的上限下，1.0 Mbps 不够，1.1 Mbps 够。
    func testEvidenceThresholdIsSeventyPercentOfTheLimit() {
        var below = make()
        var clock: Int64 = 0
        XCTAssertEqual(feed(&below, clock: &clock, seconds: 2, bitrate: 1_000_000), [])

        var above = make()
        clock = 0
        XCTAssertEqual(feed(&above, clock: &clock, seconds: 0.6, bitrate: 1_100_000), [2_250_000])
    }

    /// 窗口是 500ms：不满一个窗口不下结论。
    func testNothingHappensBeforeAFullWindow() {
        var governor = make()
        var clock: Int64 = 0
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 0.4, bitrate: 1_500_000), [])
    }

    /// 第一帧只定起点，它的字节不算进速率。恒定 1.05 Mbps（上限的七成）时速率不该被多读成够格。
    func testTheFirstFrameOnlyMarksTheStartOfTheWindow() {
        var governor = make()
        var clock: Int64 = 0
        // 1.04 Mbps < 1.05 Mbps：多算一帧的话第一个窗口会读成约 1.1 Mbps 而往上走。
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 0.6, bitrate: 1_040_000), [])
    }

    // MARK: - 降

    /// 一个窗口里连等待最短的帧也排了两个帧间隔以上：降到这段时间实际送出速率的 0.85 倍。
    func testAStandingQueueLowersTheLimitToEightyFivePercentOfWhatGotThrough() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        let changes = feed(&governor, clock: &clock, seconds: 0.6, bitrate: 2_000_000, waitMillis: 200)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(Double(changes[0]), 1_700_000, accuracy: 1_700_000 * 0.01)
    }

    /// 排队的门槛是两个帧间隔（30 帧/秒下 66.7ms）：都等 60ms 不算，都等 70ms 算。
    func testTheQueueingThresholdIsTwoFrameIntervals() {
        var notQuite = make(start: 4_000_000)
        var clock: Int64 = 0
        XCTAssertEqual(feed(&notQuite, clock: &clock, seconds: 2, bitrate: 2_000_000, waitMillis: 60), [])

        var queued = make(start: 4_000_000)
        clock = 0
        XCTAssertEqual(
            feed(&queued, clock: &clock, seconds: 0.6, bitrate: 2_000_000, waitMillis: 70).count, 1)
    }

    /// 抖动：有的帧等了 300ms，有的没等。等待最短的那一帧是 0，队列排空过，不降；也不算健康，不升。
    func testJitterNeitherLowersNorRaisesTheLimit() {
        var governor = make(start: 2_000_000)
        var clock: Int64 = 0
        let changes = feed(&governor, clock: &clock, seconds: 3, bitrate: 2_000_000) { index in
            index % 5 == 0 ? 300 * Self.millisecond : 0
        }
        XCTAssertEqual(changes, [])
        XCTAssertEqual(governor.limit, 2_000_000)
    }

    /// 每一帧都等了一个多帧间隔、不到两个（50ms）：既不算排队，也不算健康。不降，有证据也不升。
    func testWaitsBetweenOneAndTwoIntervalsNeitherLowerNorRaise() {
        var governor = make()
        var clock: Int64 = 0
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 3, bitrate: 1_500_000, waitMillis: 50), [])
        XCTAssertEqual(governor.limit, 1_500_000)
    }

    /// 降过之后队列还在排空旧的积压：送出的速率的 0.85 倍并不低于当前上限，就不再往下降。
    func testDoesNotKeepLoweringWhileTheOldBacklogDrains() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        let lowered = congest(&governor, clock: &clock, linkBitrate: 2_000_000)
        // 仍在排队，链路照旧每秒带走 2 Mbps：0.85 × 2 Mbps 就是现在的上限，不动。
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 2, bitrate: 2_000_000, waitMillis: 200), [])
        XCTAssertEqual(governor.limit, lowered)
    }

    /// 链路更差了（带走的更少）：接着降。
    func testLowersAgainWhenTheLinkCarriesEvenLess() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        _ = congest(&governor, clock: &clock, linkBitrate: 2_000_000)
        let again = feedUntilChange(
            &governor, clock: &clock, bitrate: 1_000_000, waitMillis: 200, within: 1.5)
        XCTAssertEqual(Double(again?.limit ?? 0), 850_000, accuracy: 850_000 * 0.01)
    }

    /// 再差也不低于下限；已经在下限就不再通知。
    func testNeverGoesBelowTheFloor() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        XCTAssertEqual(
            feed(&governor, clock: &clock, seconds: 0.6, bitrate: 200_000, waitMillis: 200), [500_000])
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 3, bitrate: 200_000, waitMillis: 200), [])
        XCTAssertEqual(governor.limit, 500_000)
    }

    // MARK: - 清队

    /// 队列被清掉是最强的拥塞信号：立刻降到清队前这段时间送出速率的 0.85 倍，不等窗口结束。
    func testAClearedBacklogLowersTheLimitAtOnce() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 0.3, bitrate: 2_000_000), [])
        // 清队发生在最后一帧上线的那一刻（`clock` 已经走到下一帧的时刻了）。
        let lowered = governor.backlogCleared(nowNanos: clock - Self.frameNanos)
        XCTAssertEqual(Double(lowered ?? 0), 1_700_000, accuracy: 1_700_000 * 0.02)
    }

    /// 窗口才刚开始、还没有可信的速率就清队了：按当前上限的七成降。
    func testAClearedBacklogWithoutARateLowersByAFixedShare() {
        var governor = make(start: 4_000_000)
        XCTAssertEqual(governor.backlogCleared(nowNanos: 0), 2_800_000)

        var justStarted = make(start: 4_000_000)
        var clock: Int64 = 0
        _ = feed(&justStarted, clock: &clock, seconds: 0.1, bitrate: 2_000_000)
        XCTAssertEqual(justStarted.backlogCleared(nowNanos: clock), 2_800_000, "窗口还不到四分之一")
    }

    /// 清队恰好落在一个窗口刚走完之后：新窗口还没有可信的速率，用刚走完的那个窗口的。
    /// 那个窗口里链路带走的是 2 Mbps，上限已经是它的 0.85 倍，所以这次清队不再降——
    /// 而不是把上限再砍掉三成。
    func testAClearedBacklogJustAfterAWindowUsesThatWindowsRate() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        let lowered = congest(&governor, clock: &clock, linkBitrate: 2_000_000)
        XCTAssertNil(governor.backlogCleared(nowNanos: clock), "上限已经是链路速率的 0.85 倍")
        XCTAssertEqual(governor.limit, lowered)
    }

    /// 源不听上限（比如 CarPlay）：它一直按老码率出帧，队列一直排着、隔一阵就被清一次，清队的时刻
    /// 与窗口无关。上限应该停在链路速率的 0.85 倍上不再动，而不是每清一次就往下砍、一路砍到下限。
    func testALimitTheSourceIgnoresSettlesAtTheLinkRateInsteadOfWalkingToTheFloor() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        var changes: [Int] = []
        let bytesPerFrame = 2_000_000 / 8 / Self.framesPerSecond  // 链路每秒带走 2 Mbps
        for frame in 0..<(60 * Self.framesPerSecond) {
            if let limit = governor.frameSent(
                bytes: bytesPerFrame, waitedNanos: 300 * Self.millisecond, nowNanos: clock)
            {
                changes.append(limit)
            }
            // 每 17 帧（约 0.57 秒）清一次队：和 16 帧一个的窗口错开，各种相对位置都会遇到。
            if frame % 17 == 16, let limit = governor.backlogCleared(nowNanos: clock) {
                changes.append(limit)
            }
            clock += Self.frameNanos
        }
        XCTAssertEqual(changes.count, 1, "只在一开始降一次：\(changes)")
        XCTAssertEqual(Double(governor.limit), 1_700_000, accuracy: 1_700_000 * 0.02)
    }

    /// 清队之后改成小步试探，不再乘 1.5 地爬。
    func testAfterAClearedBacklogItNoLongerClimbsInBigSteps() {
        var governor = make()
        var clock: Int64 = 0
        _ = governor.backlogCleared(nowNanos: clock)
        let limit = governor.limit
        XCTAssertEqual(limit, 1_050_000)
        // 一个健康且有证据的窗口：没遇到过拥塞的话会乘 1.5；现在不动（要等满两秒才试探）。
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 0.6, bitrate: limit), [])
    }

    // MARK: - 试探

    /// 降过之后，连续两秒不排队且有证据：加上限的一成。之后每稳两秒再加一成。
    /// 决定是在窗口结束时做的，所以「两秒」实际落在 2.0–2.6 秒之间。
    func testProbesUpByATenthOfTheCeilingAfterTwoHealthySeconds() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        let lowered = congest(&governor, clock: &clock, linkBitrate: 2_000_000)
        for step in 1...3 {
            let before = governor.limit
            let probe = feedUntilChange(&governor, clock: &clock, bitrate: before, within: 5)
            XCTAssertEqual(probe?.limit, lowered + 400_000 * step, "第 \(step) 次试探")
            XCTAssertEqual(probe?.seconds ?? 0, 2.3, accuracy: 0.3, "第 \(step) 次试探前稳了多久")
        }
    }

    /// 试探后两秒之内又排队：试探失败。降回去，下一次试探前要等四秒；再失败等八秒。
    func testAFailedProbeDoublesTheWaitBeforeTheNextOne() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        let lowered = congest(&governor, clock: &clock, linkBitrate: 2_000_000)
        for wait in [2.0, 4, 8] {
            let before = governor.limit
            let probe = feedUntilChange(&governor, clock: &clock, bitrate: before, within: wait + 2)
            XCTAssertEqual(probe?.limit, before + 400_000, "等 \(wait) 秒后试探")
            XCTAssertEqual(probe?.seconds ?? 0, wait + 0.3, accuracy: 0.3, "这次试探前等了多久")
            // 链路还是只带得动 2 Mbps：马上又排队，降回 0.85 × 2 Mbps。
            let back = feedUntilChange(
                &governor, clock: &clock, bitrate: 2_000_000, waitMillis: 200, within: 1.5)
            XCTAssertEqual(Double(back?.limit ?? 0), Double(lowered), accuracy: Double(lowered) * 0.01)
        }
    }

    /// 等待最多翻到一分钟：连续失败时依次等 2、4、8、16、32、60、60 秒。
    func testTheProbeWaitIsCappedAtAMinute() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        _ = congest(&governor, clock: &clock, linkBitrate: 2_000_000)
        for wait in [2.0, 4, 8, 16, 32, 60, 60] {
            let before = governor.limit
            let probe = feedUntilChange(&governor, clock: &clock, bitrate: before, within: wait + 2)
            XCTAssertEqual(probe?.limit, before + 400_000, "等 \(wait) 秒后试探")
            XCTAssertEqual(probe?.seconds ?? 0, wait + 0.3, accuracy: 0.3, "这次试探前等了多久")
            _ = feedUntilChange(
                &governor, clock: &clock, bitrate: 2_000_000, waitMillis: 200, within: 1.5)
        }
    }

    /// 试探站住了（之后稳了一个等待期）：等待恢复成两秒，接着每两秒加一成。
    func testAProbeThatHoldsResetsTheWait() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        _ = congest(&governor, clock: &clock, linkBitrate: 1_000_000)
        // 试探一次并失败，等待翻到四秒。
        _ = feedUntilChange(&governor, clock: &clock, bitrate: governor.limit, within: 4)
        _ = feedUntilChange(&governor, clock: &clock, bitrate: 1_000_000, waitMillis: 200, within: 1.5)
        // 链路变好了，此后一直不排队。
        let afterFourSeconds = feedUntilChange(&governor, clock: &clock, bitrate: governor.limit, within: 6)
        XCTAssertEqual(afterFourSeconds?.seconds ?? 0, 4.3, accuracy: 0.3, "上次失败过，这次要等四秒")
        // 这次试探要再稳四秒才算站住；一站住，等待恢复成两秒，并且随即再试探。
        let onceItHeld = feedUntilChange(&governor, clock: &clock, bitrate: governor.limit, within: 6)
        XCTAssertEqual(onceItHeld?.seconds ?? 0, 4.3, accuracy: 0.3)
        for _ in 0..<3 {
            let next = feedUntilChange(&governor, clock: &clock, bitrate: governor.limit, within: 4)
            XCTAssertEqual(next?.seconds ?? 0, 2.3, accuracy: 0.3, "站住之后每两秒试探一次")
        }
    }

    /// 「连续两秒不排队」中间夹了一个抖动的窗口：重新数两秒。
    func testAJitteryWindowRestartsTheHealthyCount() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        let lowered = congest(&governor, clock: &clock, linkBitrate: 2_000_000)
        // 稳了 1.6 秒（还差一点就试探）……
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 1.6, bitrate: lowered), [])
        // ……然后抖了 0.8 秒：有的帧等了 300ms，有的没等。
        let jitter = feed(&governor, clock: &clock, seconds: 0.8, bitrate: lowered) { index in
            index % 3 == 0 ? 300 * Self.millisecond : 0
        }
        XCTAssertEqual(jitter, [], "抖动期间不试探也不降")
        // 抖动过后要重新稳两秒才试探，而不是接着之前的 1.6 秒数。
        let probe = feedUntilChange(&governor, clock: &clock, bitrate: lowered, within: 5)
        XCTAssertEqual(probe?.limit, lowered + 400_000)
        XCTAssertGreaterThanOrEqual(probe?.seconds ?? 0, 2.0, "抖动之后重新数满两秒")
    }

    /// 「两秒没排队」这段时间里不必一直有证据：画面静了 1.8 秒（码率很低），随后一动起来、
    /// 第一个有证据的窗口就试探，不用从头再数两秒。画面是一阵一阵动的，要求连续两秒都贴着上限出帧的话，
    /// 降过一次之后几乎升不回去。
    func testAQuietStretchWithoutEvidenceStillCountsTowardsTheWait() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        let lowered = congest(&governor, clock: &clock, linkBitrate: 2_000_000)
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 1.8, bitrate: 200_000), [], "没证据，不动")
        let probe = feedUntilChange(&governor, clock: &clock, bitrate: lowered, within: 3)
        XCTAssertEqual(probe?.limit, lowered + 400_000)
        XCTAssertLessThan(probe?.seconds ?? 9, 1.5, "静的那 1.8 秒算数，动起来后一两个窗口内就试探")
    }

    /// 试探也要有证据：降过之后画面静止（源出的码率很低），上限留在原地。
    func testDoesNotProbeWithoutEvidence() {
        var governor = make(start: 4_000_000)
        var clock: Int64 = 0
        let lowered = congest(&governor, clock: &clock, linkBitrate: 2_000_000)
        XCTAssertEqual(feed(&governor, clock: &clock, seconds: 10, bitrate: 200_000), [])
        XCTAssertEqual(governor.limit, lowered)
    }
}
