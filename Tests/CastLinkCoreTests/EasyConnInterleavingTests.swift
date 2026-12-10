import Foundation
import XCTest

@testable import EasyConnSink

/// 会话里那些有名字的空当（`Interleaving`）自己的规矩。拿它撑开空当跑场景的用例在
/// `EasyConnMirrorRebuildTests`、`EasyConnBackgroundTests` 里。
final class EasyConnInterleavingTests: XCTestCase {
    private typealias Gap = Interleaving.Gap

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var gaps: [Gap] = []
        func add(_ gap: Gap) { lock.withLock { gaps.append(gap) } }
        var all: [Gap] { lock.withLock { gaps } }
    }

    /// 装上的才被叫到，叫的时候带着是哪一处；换下来之后不再叫；`install` 返回之前装着的那个。
    func testOnlyTheInstalledVisitorIsCalled() {
        let (first, second) = (Seen(), Seen())
        let original = Interleaving.install { first.add($0) }
        defer { Interleaving.install(original) }
        Interleaving.at(.rebuildNoted)
        let replaced = Interleaving.install { second.add($0) }
        Interleaving.at(.videoAttached)
        XCTAssertEqual(first.all, [.rebuildNoted])
        XCTAssertEqual(second.all, [.videoAttached])
        // 换下来的那个装回去，还是它。
        Interleaving.install(replaced)
        Interleaving.at(.returnJudged)
        XCTAssertEqual(first.all, [.rebuildNoted, .returnJudged])
        Interleaving.install(nil)
        Interleaving.at(.returnPrimed)
        XCTAssertEqual(first.all, [.rebuildNoted, .returnJudged])
        XCTAssertEqual(second.all, [.videoAttached])
    }

    /// 停多久只看「种子、哪一处、第几次走到」：同样的三样，结果一样；换一样，整张表就不一样。
    func testThePauseDependsOnlyOnSeedGapAndVisit() {
        func table(seed: UInt64, gap: Gap) -> [UInt64] {
            (1...64).map { Interleaving.pauseMicros(seed: seed, gap: gap, visit: $0, mostMicros: 300) }
        }
        XCTAssertEqual(table(seed: 7, gap: .videoAttached), table(seed: 7, gap: .videoAttached))
        XCTAssertNotEqual(table(seed: 7, gap: .videoAttached), table(seed: 8, gap: .videoAttached))
        XCTAssertNotEqual(table(seed: 7, gap: .videoAttached), table(seed: 7, gap: .videoReading))
        // 同一处，第几次走到不一样，停得也不一样（不是每次都停同样久）。
        XCTAssertGreaterThan(Set(table(seed: 7, gap: .videoAttached)).count, 8)
    }

    /// 不超过上限；大约一半的时候不停；上限是 0 就都不停。
    func testPausesStayWithinTheLimitAndAboutHalfAreZero() {
        var zeros = 0
        var most: UInt64 = 0
        var total = 0
        for seed in 1...20 as ClosedRange<UInt64> {
            for gap in Gap.allCases {
                for visit in 1...50 as ClosedRange<UInt64> {
                    let micros = Interleaving.pauseMicros(seed: seed, gap: gap, visit: visit, mostMicros: 300)
                    XCTAssertLessThanOrEqual(micros, 300)
                    if micros == 0 { zeros += 1 }
                    most = max(most, micros)
                    total += 1
                    XCTAssertEqual(
                        Interleaving.pauseMicros(seed: seed, gap: gap, visit: visit, mostMicros: 0), 0)
                }
            }
        }
        XCTAssertGreaterThan(most, 280, "停得久的那一头也到得了")
        XCTAssertGreaterThan(Double(zeros) / Double(total), 0.45)
        XCTAssertLessThan(Double(zeros) / Double(total), 0.55)
    }

    /// 停法钉住：换成各模块公用的那一份（`GapStretcher`）之前，从这里原来自己的实现上抄下来的数。以前按某个
    /// 种子连跑的记录、文档里写的种子，要重放就得停得和当时一样——散列的常数、空当的次序、每帧那几处的封顶，
    /// 动了哪一样这里都红。新的空当加在枚举的末尾：这里只算当时那 25 处，加在末尾不碰它们；插在中间，后面
    /// 每一处的次序都变，停法跟着变，这里会红。
    func testThePausesAreExactlyWhatTheyWereBeforeMovingToTheSharedStretcher() {
        let gaps = Array(Gap.allCases.prefix(25))
        XCTAssertEqual(gaps.last, .formatAnswering)
        func summary(_ most: UInt64) -> (sum: UInt64, mixed: UInt64) {
            var (sum, mixed) = (UInt64(0), UInt64(0))
            for seed in 1...20 as ClosedRange<UInt64> {
                for (index, gap) in gaps.enumerated() {
                    for visit in 1...50 as ClosedRange<UInt64> {
                        let micros = Interleaving.pauseMicros(
                            seed: seed, gap: gap, visit: visit, mostMicros: most)
                        sum += micros
                        mixed = (mixed &* 1_000_003) &+ micros &+ UInt64(index)
                    }
                }
            }
            return (sum, mixed)
        }
        XCTAssertEqual(summary(300).sum, 1_846_413)
        XCTAssertEqual(summary(300).mixed, 14_649_070_914_174_879_577)
        XCTAssertEqual(summary(5000).sum, 28_704_592)
        XCTAssertEqual(summary(5000).mixed, 13_330_613_391_718_203_258)
        let few: [(seed: UInt64, gap: Gap, visit: UInt64, most: UInt64, micros: UInt64)] = [
            (1, .livenessJudged, 1, 300, 0), (1, .livenessJudged, 2, 300, 39), (7, .returnJudged, 3, 300, 0),
            (7, .videoAdmitted, 5, 5000, 74), (20_261_206, .formatAnswering, 64, 5000, 0),
            (3, .controlSwapped, 9, 1500, 0), (11, .videoAllowed, 2, 5000, 151),
            (42, .failureJudged, 17, 5000, 4566),
        ]
        for one in few {
            XCTAssertEqual(
                Interleaving.pauseMicros(
                    seed: one.seed, gap: one.gap, visit: one.visit, mostMicros: one.most),
                one.micros, "种子 \(one.seed)、\(one.gap.rawValue) 第 \(one.visit) 次、上限 \(one.most)")
        }
    }

    /// 每帧画面都要过的那几处最多只停 300 微秒，上限给得再大也一样（不然整条画面跟着慢下来）；别处照上限停。
    func testPerFrameGapsPauseBrieflyHoweverLargeTheLimit() {
        var mostPerFrame: UInt64 = 0
        var mostElsewhere: UInt64 = 0
        for seed in 1...20 as ClosedRange<UInt64> {
            for gap in Gap.allCases {
                for visit in 1...50 as ClosedRange<UInt64> {
                    let micros = Interleaving.pauseMicros(
                        seed: seed, gap: gap, visit: visit, mostMicros: 5000)
                    if Gap.perFrame.contains(gap) {
                        mostPerFrame = max(mostPerFrame, micros)
                    } else {
                        mostElsewhere = max(mostElsewhere, micros)
                    }
                }
            }
        }
        XCTAssertEqual(Gap.perFrame, [.videoAllowed, .videoAdmitted])
        XCTAssertLessThanOrEqual(mostPerFrame, 300)
        XCTAssertGreaterThan(mostPerFrame, 280)
        XCTAssertGreaterThan(mostElsewhere, 4900)
    }

    /// 默认那一小组场景合起来走得到每一处空当：新加的空当要是没有哪条场景走得到，这里会败。
    func testTheSeededScenariosTogetherReachEveryGap() {
        let reached = SeededGapRuns.rebuilding.union(SeededGapRuns.comingAndGoing).union(
            SeededGapRuns.recording)
        XCTAssertEqual(Set(Gap.allCases).subtracting(reached), [])
    }
}
