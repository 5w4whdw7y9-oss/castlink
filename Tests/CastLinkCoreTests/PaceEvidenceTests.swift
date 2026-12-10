import Foundation
import XCTest

@testable import EasyConnSink

/// 画面跟不上时慢在哪一头：把每一幅折成速率（字节数 ÷ 车机隔多久回头来要下一幅），看是不是同一个数。
final class PaceEvidenceTests: XCTestCase {
    /// 记录里那种写法（`字节数:毫秒`，关键帧带 k）读回来。
    private func pictures(_ listed: String) -> [PictureTurnaround] {
        listed.split(separator: " ").enumerated().map { index, word in
            let parts = word.split(separator: ":")
            let keyframe = parts[0].hasSuffix("k")
            return PictureTurnaround(
                at: Int64(index), bytes: Int(parts[0].dropLast(keyframe ? 1 : 0))!, keyframe: keyframe,
                nanos: Int64((Double(parts[1])! * 1_000_000).rounded()))
        }
    }

    /// `count` 幅 `bytes` 字节、每幅隔 `millis` 毫秒的。
    private func run(_ count: Int, bytes: Int, millis: Double) -> [PictureTurnaround] {
        Array(
            repeating: PictureTurnaround(at: 0, bytes: bytes, nanos: Int64(millis * 1_000_000)), count: count)
    }

    // 真车机应用加限速转发打出来的原始数（各 1 遍，一个字没动）。
    // A：不限速，按每秒 60 幅送，车机软件解码跟不上。B / C / D：限速 2 Mbps / 1.5 Mbps / 500 kbps。
    private static let benchA =
        "13247:8.5 14008:7.0 13081:1.9 13641:1.6 12997:1.4 14230:13.2 13565:34.2 12987:19.9 13789:15.5 "
        + "13279:21.2 13114:0.9 12461:29.6 13309:27.1 12676:68.5 12989:8.2 12722:0.2 13323:0.1 12725:0.1 "
        + "12806:8.7 12435:10.6 13299:17.1 12583:18.3 12502:22.0 13304:12.7 12785:12.5 13176:0.4 12738:14.0 "
        + "13392:124.6 12581:14.4 11833:19.4 11557:0.9 13243:136.1 12097:0.4 12633:116.9 12325:6.8 13258:11.2 "
        + "12615:10.6 12343:101.0 13226:1.9 12225:4.0 13181:13.7 12438:1.6 13042:30.5 12248:129.0 12454:3.3 "
        + "12930:22.4 12569:34.4 12572:41.4"
    private static let benchB =
        "61544k:291.5 22478:87.1 23682:89.0 25688:106.1 26471:104.7 26314:104.3 27456:105.6 26153:104.3 "
        + "25805:105.5 27639:104.3 26502:106.1 61283k:255.3 24034:89.1 24678:104.3 25743:105.5"
    private static let benchC =
        "58324k:254.8 23999:131.0 25507:130.3 26704:146.5 28071:151.5 26777:130.9 28917:161.7 27580:151.2 "
        + "27261:145.6 60468k:313.3"
    private static let benchD = "59315k:849.6 22253:360.4 24753:392.7"

    // 同一个测试台，换成真手机录下的画面压成的码流（帧从几千字节到八万多字节，各 1 遍）。
    // 不限速、车机软件解码跟不上的一遍，和限速 2 Mbps（按每秒 30 幅送）的一遍。
    private static let realContentSlowReceiver =
        "18027k:0.3 14270:8.5 16991:2.1 16521:28.4 15894:9.4 16444:3.0 17975:8.4 19594:12.2 18938:139.4 "
        + "18967:210.9 17082:123.7 17292:144.0 13634:8.2 13436:1.1 11659:2.6 11561:5.4 10542:10.4 9172:114.6 "
        + "10187:49.2 12256:35.7 9575:7.8 10211:0.3 88017k:0.2 27282:0.0 3871:0.0 38699:145.7 29946:13.7 "
        + "23584:26.4 36420:22.8 5524:15.7 7180:39.4 11189:8.5 21668:0.2 4479:0.1 16997:3.1 18769:27.6 "
        + "5415:242.9 4823:188.9 9707:7.0 14761:3.8 16395:7.4 4078:0.1 13159:0.0 6304:13.5 17381:226.2"
    private static let realContentNarrowLink =
        "18027k:110.0 14270:56.8 16991:70.6 16521:73.9 15894:55.0 16444:68.2 17975:164.8 19594:6.5 18938:65.5 "
        + "18967:60.0 17082:82.1 17292:52.9 13634:63.4 13436:44.2 11659:44.6 11561:66.3 10542:48.6 9172:19.7 "
        + "10187:43.1 12256:51.3 9575:39.8 10211:25.6 7352:32.6 9853:43.5 6374:37.8 8209:18.7 49415:200.5 "
        + "4798:17.9 2703:17.2 4334:17.6 14147:130.7 88017k:267.6 27282:120.5 3871:15.5 38699:149.4 29946:117.5"

    /// 限速的两遍：每一幅都贴着同一个速率，两个关键帧比增量帧大一倍多、也贴着——是链路；折出来的速率
    /// 就是转发器限的那个数（2000 / 1500，差在 4% 以内）。
    func testOnTheBenchANarrowLinkIsRecognisedAndItsBandwidthReadOff() {
        let two = PaceEvidence(pictures(Self.benchB))
        XCTAssertEqual(
            two, PaceEvidence(pictures: 15, kilobitsPerSecond: 1956, atOneRatePercent: 100, otherSizes: 2))
        XCTAssertEqual(two.verdict, .link)
        let oneAndAHalf = PaceEvidence(pictures(Self.benchC))
        XCTAssertEqual(
            oneAndAHalf,
            PaceEvidence(pictures: 10, kilobitsPerSecond: 1555, atOneRatePercent: 100, otherSizes: 2))
        XCTAssertEqual(oneAndAHalf.verdict, .link)
    }

    /// 真手机的画面过 2 Mbps 的限速：帧有大有小，时刻也有抖动（第 7 幅卡了 165 毫秒，第 8 幅 6 毫秒后就来要），
    /// 两幅一份地折，93% 的时间贴着 1969 kbps，贴着的画面里 12 幅大小不同——是链路。
    func testWithRealContentANarrowLinkIsRecognised() {
        let evidence = PaceEvidence(pictures(Self.realContentNarrowLink))
        XCTAssertEqual(
            evidence,
            PaceEvidence(pictures: 36, kilobitsPerSecond: 1969, atOneRatePercent: 93, otherSizes: 12))
        XCTAssertEqual(evidence.verdict, .link)
    }

    /// 真手机的画面、车机软件解码跟不上：只有 2% 的时间贴着——不是带宽卡着。
    func testWithRealContentAReceiverThatCannotKeepUpIsRecognised() {
        let evidence = PaceEvidence(pictures(Self.realContentSlowReceiver))
        XCTAssertEqual(
            evidence, PaceEvidence(pictures: 45, kilobitsPerSecond: 3109, atOneRatePercent: 2, otherSizes: 1))
        XCTAssertEqual(evidence.verdict, .receiver)
    }

    /// 相邻两幅并成一份来折：车机卡了一下（这一幅 80 毫秒），下一幅这时已经在它手里、卡完马上就来要
    /// （0 毫秒）——单看一幅慢一幅快，并起来还是那个速率。
    func testAStallAndTheCatchUpAfterItCountAsOneShare() {
        var stream = run(10, bytes: 10000, millis: 40)
        stream[2].nanos = 80_000_000
        stream[3].nanos = 0
        XCTAssertEqual(PaceEvidence(stream).atOneRatePercent, 100)
        // 卡的那一下后面没有「紧接着来要」（时间真的丢了）：那一份不贴。
        stream[3].nanos = 40_000_000
        XCTAssertEqual(PaceEvidence(stream).atOneRatePercent, 73)
    }

    /// 车机软件解码跟不上的那一遍：它一口气取几幅再卡一百多毫秒，只有 5% 的时间花在贴着合计速率的那些份上
    /// ——不是带宽卡着。
    func testOnTheBenchAReceiverThatCannotKeepUpIsRecognised() {
        let evidence = PaceEvidence(pictures(Self.benchA))
        XCTAssertEqual(
            evidence, PaceEvidence(pictures: 48, kilobitsPerSecond: 4124, atOneRatePercent: 5, otherSizes: 0)
        )
        XCTAssertEqual(evidence.verdict, .receiver)
    }

    /// 限到 500 kbps 的那一遍：第二次清队时只送到 3 幅。数是整齐的（531 kbps），但 3 幅不下结论。
    func testOnTheBenchThreePicturesAreTooFewToTell() {
        let evidence = PaceEvidence(pictures(Self.benchD))
        XCTAssertEqual(
            evidence, PaceEvidence(pictures: 3, kilobitsPerSecond: 531, atOneRatePercent: 100, otherSizes: 1))
        XCTAssertEqual(evidence.verdict, .unclear)
    }

    /// 解得很稳的慢接收端碰上一般大的画面：折出来整整齐齐，和链路窄分不开——照实说比不出来。
    func testEvenRatesWithPicturesAllTheSameSizeAreUnclear() {
        let evidence = PaceEvidence(run(40, bytes: 13000, millis: 25))
        XCTAssertEqual(evidence.atOneRatePercent, 100)
        XCTAssertEqual(evidence.otherSizes, 0)
        XCTAssertEqual(evidence.verdict, .unclear)
    }

    /// 解得很稳的慢接收端碰上有大有小的画面：每幅一样久，折出来的速率跟着大小散开——不是带宽卡着。
    func testTheSameTimeWhateverTheSizeIsNotTheLink() {
        let sizes = [60000, 6000, 9000, 14000, 8000, 20000, 7000, 11000, 5000, 30000]
        let evidence = PaceEvidence(sizes.map { PictureTurnaround(at: 0, bytes: $0, nanos: 23_000_000) })
        // 两幅一份：66000、23000、28000、18000、35000 字节，各 46 毫秒；合计每份 34000，贴着的只有 28000 和
        // 35000 那两份。
        XCTAssertEqual(evidence.atOneRatePercent, 40)
        XCTAssertEqual(evidence.verdict, .receiver)
    }

    /// 有大有小的画面都按同一个速率过（每千字节 4 毫秒，2 Mbps）：是链路。
    func testPicturesOfDifferentSizesAtOneRateAreTheLink() {
        let sizes = [60000, 6000, 9000, 14000, 8000, 20000, 7000, 11000, 5000, 30000]
        let evidence = PaceEvidence(
            sizes.map { PictureTurnaround(at: 0, bytes: $0, nanos: Int64($0) * 4000) })
        XCTAssertEqual(evidence.kilobitsPerSecond, 2000)
        XCTAssertEqual(evidence.atOneRatePercent, 100)
        // 中间那一幅 11000：大一倍半以上的 20000、30000、60000，小到三分之二以下的 5000、6000、7000。
        XCTAssertEqual(evidence.otherSizes, 6)
        XCTAssertEqual(evidence.verdict, .link)
    }

    /// 链路窄、中间车机卡了一下：卡的那一幅不贴，别的照样贴——八成以上的时间贴着就还是链路；不到八成
    /// 就不敢说了。这里贴着的画面每毫秒 100 字节，卡住的那一幅慢一半。
    func testAtLeastFourFifthsOfTheTimeAtOneRateForTheLink() {
        func evidence(together: Double, stalled: Double) -> PaceEvidence {
            let one = together / 10
            return PaceEvidence(
                run(7, bytes: Int(one * 100), millis: one) + run(1, bytes: Int(one * 200), millis: one * 2)
                    + run(2, bytes: Int(one * 50), millis: one / 2)
                    + run(1, bytes: Int(stalled * 50), millis: stalled))
        }
        let enough = evidence(together: 800, stalled: 200)
        XCTAssertEqual(enough.atOneRatePercent, 80)
        XCTAssertEqual(enough.verdict, .link)
        let notEnough = evidence(together: 790, stalled: 210)
        XCTAssertEqual(notEnough.atOneRatePercent, 79)
        XCTAssertEqual(notEnough.verdict, .unclear)
    }

    /// 不超过一半的时间贴着合计速率：不是带宽卡着；多一点就不敢说。这里贴着的每毫秒 100 字节，
    /// 别的一半快一倍、一半慢一半（合计速率不变）。
    func testAtMostHalfTheTimeAtOneRateForTheReceiver() {
        func evidence(together: Double, slow: Double) -> PaceEvidence {
            PaceEvidence(
                run(6, bytes: Int(together * 100 / 6), millis: together / 6)
                    + run(2, bytes: Int(slow * 25), millis: slow / 2)
                    + run(2, bytes: Int(slow * 50), millis: slow / 4))
        }
        let half = evidence(together: 600, slow: 400)
        XCTAssertEqual(half.atOneRatePercent, 50)
        XCTAssertEqual(half.verdict, .receiver)
        let more = evidence(together: 612, slow: 392)
        XCTAssertEqual(more.atOneRatePercent, 51)
        XCTAssertEqual(more.verdict, .unclear)
    }

    /// 一份的速率在合计速率的 1.25 倍之内才算贴着：八幅每毫秒 100 字节，再来单独的一幅，快 25% 的算贴着
    /// （合计 102.8，它是 1.22 倍），快 30% 的不算（合计 103.3，它是 1.26 倍）。往慢里也一样。
    func testAShareIsAtTheSameRateWithinAQuarter() {
        XCTAssertEqual(
            PaceEvidence(run(8, bytes: 1000, millis: 10) + run(1, bytes: 1250, millis: 10)).atOneRatePercent,
            100)
        XCTAssertEqual(
            PaceEvidence(run(8, bytes: 1000, millis: 10) + run(1, bytes: 1300, millis: 10)).atOneRatePercent,
            89)
        // 慢的那一幅：1000 字节花 12 毫秒（合计 97.8，它是 83.3，差 1.17 倍）算；花 13 毫秒（差 1.26 倍）不算。
        XCTAssertEqual(
            PaceEvidence(run(8, bytes: 1000, millis: 10) + run(1, bytes: 1000, millis: 12)).atOneRatePercent,
            100)
        XCTAssertEqual(
            PaceEvidence(run(8, bytes: 1000, millis: 10) + run(1, bytes: 1000, millis: 13)).atOneRatePercent,
            86)
    }

    /// 送到的画面不到 8 幅不下结论。
    func testFewerThanEightPicturesAreTooFew() {
        func evidence(_ count: Int) -> PaceEvidence {
            PaceEvidence(
                run(count - 2, bytes: 10000, millis: 40) + run(1, bytes: 20000, millis: 80)
                    + run(1, bytes: 5000, millis: 20))
        }
        XCTAssertEqual(evidence(7).verdict, .unclear)
        XCTAssertEqual(evidence(7).atOneRatePercent, 100)
        XCTAssertEqual(evidence(8).verdict, .link)
        // 散开的也一样：7 幅不说是接收端。
        let scattered = [1, 1, 100, 100, 1, 1, 100].map {
            PictureTurnaround(at: 0, bytes: 10000, nanos: $0 * 1_000_000)
        }
        XCTAssertEqual(PaceEvidence(scattered).verdict, .unclear)
        XCTAssertEqual(
            PaceEvidence(scattered + [PictureTurnaround(at: 0, bytes: 10000, nanos: 100_000_000)]).verdict,
            .receiver)
    }

    /// 贴着的画面里要有至少两幅和别的差着大小（差到 1.5 倍，往大往小都算）：一幅碰巧贴上不算。
    func testTwoPicturesOfAnotherSizeAreNeededForTheLink() {
        func evidence(_ others: [Int]) -> PaceEvidence {
            PaceEvidence(
                run(8, bytes: 10000, millis: 40)
                    + others.map { PictureTurnaround(at: 0, bytes: $0, nanos: Int64($0) * 4000) })
        }
        XCTAssertEqual(evidence([20000]).otherSizes, 1)
        XCTAssertEqual(evidence([20000]).verdict, .unclear)
        XCTAssertEqual(evidence([20000, 5000]).otherSizes, 2)
        XCTAssertEqual(evidence([20000, 5000]).verdict, .link)
        // 正好 1.5 倍的算，差一点的不算；小的那头是不超过三分之二。
        XCTAssertEqual(evidence([15000, 14999]).otherSizes, 1)
        XCTAssertEqual(evidence([6666, 6667]).otherSizes, 1)
        // 不贴着的不算数：这一幅大一倍，却只花了一样久。
        XCTAssertEqual(
            PaceEvidence(run(8, bytes: 10000, millis: 40) + run(2, bytes: 20000, millis: 40)).otherSizes, 0)
    }

    /// 两次请求挤在一起到（间隔是 0，甚至钟倒着走了一点）：照 0.1 毫秒算。
    func testIntervalsOfZeroAreTakenAsATenthOfAMillisecond() {
        let evidence = PaceEvidence(
            [0, -5, 0, 0].map { PictureTurnaround(at: 0, bytes: 1000, nanos: $0) })
        XCTAssertEqual(evidence.kilobitsPerSecond, 80000)
        XCTAssertEqual(evidence.atOneRatePercent, 100)
    }

    /// 空帧（0 字节）不是画面，不参加；一幅都没有时什么数都没有。
    func testEmptyUnitsTakeNoPart() {
        let empties = run(3, bytes: 0, millis: 30)
        XCTAssertEqual(PaceEvidence(pictures(Self.benchB) + empties), PaceEvidence(pictures(Self.benchB)))
        XCTAssertEqual(PaceEvidence(empties), PaceEvidence(pictures: 0))
        XCTAssertEqual(PaceEvidence([]).verdict, .unclear)
    }

    /// 记录里的原始数：`字节数:毫秒`，关键帧带 k，按先后；太长时只留最近的（整串不超过 1800 个字符——
    /// 再长落盘时会被截断，截断了的读不了）。
    func testTheRawNumbersAreListedNewestKeptWhenTooLong() {
        XCTAssertEqual(PaceEvidence.listed(pictures(Self.benchD)), Self.benchD)
        XCTAssertEqual(PaceEvidence.listed([]), "")
        // 每幅 "100000k:1234.5" 14 个字符加一个空格：1800 个字符放得下 120 幅。
        let long = (0..<128).map {
            PictureTurnaround(at: 0, bytes: 100_000 + $0, keyframe: true, nanos: 1_234_500_000)
        }
        let listed = PaceEvidence.listed(long)
        XCTAssertLessThanOrEqual(listed.count, PaceEvidence.listedCharacters)
        let words = listed.split(separator: " ")
        XCTAssertEqual(words.count, 120)
        XCTAssertEqual(words.first, "100008k:1234.5")
        XCTAssertEqual(words.last, "100127k:1234.5")
    }
}
