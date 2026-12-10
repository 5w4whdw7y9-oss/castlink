import CastLinkCore
import Foundation
import XCTest

#if DEBUG
/// 有名字的空当公用的那一半（`GapStretcher`）：停多久只看「种子、哪一处、第几次」，读环境变量，装上 / 换下。
final class GapStretcherTests: XCTestCase {
    private enum Gap: String, CaseIterable, Sendable {
        case decided, closing, perFrame
    }

    private func stretcher(_ environment: [String: String] = [:]) -> GapStretcher<Gap> {
        GapStretcher(gaps: Gap.allCases, perItem: [.perFrame], environment: environment)
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var gaps: [Gap] = []

        func add(_ gap: Gap) { lock.withLock { gaps.append(gap) } }
        var all: [Gap] { lock.withLock { gaps } }
    }

    /// 没装东西：走到空当什么都不发生。
    func testWithNothingInstalledAVisitDoesNothing() {
        let gaps = stretcher()
        let started = Date()
        for _ in 0..<1000 { gaps.visit(.decided) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "没装东西时不该停")
        XCTAssertNil(gaps.install(nil), "本来就没装着东西")
    }

    /// 装上的那个在每一处都被叫到；换一个，返回的是之前装着的；装回去之后又是原来那个。
    func testInstallReplacesAndGivesBackWhatWasThere() {
        let gaps = stretcher()
        let (first, second) = (Seen(), Seen())
        XCTAssertNil(gaps.install { first.add($0) })
        gaps.visit(.decided)
        let replaced = gaps.install { second.add($0) }
        gaps.visit(.closing)
        XCTAssertEqual(first.all, [.decided])
        XCTAssertEqual(second.all, [.closing])

        gaps.install(replaced)
        gaps.visit(.perFrame)
        XCTAssertEqual(first.all, [.decided, .perFrame], "装回去的是原来那一个")
        gaps.install(nil)
        gaps.visit(.decided)
        XCTAssertEqual(first.all, [.decided, .perFrame], "摘掉之后不再叫")
    }

    /// 停多久只看「种子、哪一处、第几次走到」：同样的三样，结果一样；换一样就（多半）不一样。
    func testAPauseDependsOnlyOnTheSeedTheGapAndTheVisit() {
        let (one, other) = (stretcher(), stretcher())
        for seed in [UInt64(1), 7, 1234] {
            for gap in Gap.allCases {
                let pauses = (1...64).map {
                    one.pauseMicros(seed: seed, gap: gap, visit: $0, mostMicros: 5000)
                }
                let again = (1...64).map {
                    other.pauseMicros(seed: seed, gap: gap, visit: $0, mostMicros: 5000)
                }
                XCTAssertEqual(pauses, again, "种子 \(seed)、\(gap)：两个各自建的，结果一样")
            }
        }
        let a = (1...64).map { one.pauseMicros(seed: 1, gap: .decided, visit: $0, mostMicros: 5000) }
        let b = (1...64).map { one.pauseMicros(seed: 2, gap: .decided, visit: $0, mostMicros: 5000) }
        let c = (1...64).map { one.pauseMicros(seed: 1, gap: .closing, visit: $0, mostMicros: 5000) }
        XCTAssertNotEqual(a, b, "换种子")
        XCTAssertNotEqual(a, c, "换一处")
    }

    /// 一半上下的时候不停；停的那些不超过上限，而且真的用到了上限以内的各种长短。
    func testAboutHalfTheVisitsDoNotPauseAndTheRestStayWithinTheLimit() {
        let gaps = stretcher()
        let pauses = (1...4000).map { gaps.pauseMicros(seed: 42, gap: .decided, visit: $0, mostMicros: 300) }
        let zeros = pauses.filter { $0 == 0 }.count
        XCTAssertTrue((1600...2400).contains(zeros), "4000 次里不停的有 \(zeros) 次")
        XCTAssertLessThanOrEqual(pauses.max() ?? 0, 300)
        XCTAssertGreaterThan(pauses.max() ?? 0, 250, "上限附近的也出现过")
        XCTAssertGreaterThan(Set(pauses).count, 150, "长短是散开的")
    }

    /// 每来一份数据都要过的那几处最多只停 300 微秒，上限给得再大也一样；别处照给的上限停。
    func testPerItemGapsPauseNoLongerThanTheirOwnCap() {
        let gaps = stretcher()
        let perFrame = (1...2000).map {
            gaps.pauseMicros(seed: 9, gap: .perFrame, visit: $0, mostMicros: 5000)
        }
        let elsewhere = (1...2000).map {
            gaps.pauseMicros(seed: 9, gap: .decided, visit: $0, mostMicros: 5000)
        }
        XCTAssertLessThanOrEqual(perFrame.max() ?? 0, GapStretching.perItemMostMicros)
        XCTAssertGreaterThan(elsewhere.max() ?? 0, 4000)
    }

    /// 环境变量 `CASTLINK_INTERLEAVE=种子[:最多停几微秒]`：读得出就装上按种子停的那一个；读不出就什么都不装。
    func testTheEnvironmentVariableTurnsThePausesOn() {
        func setting(_ text: String?) -> [UInt64]? {
            let environment = text.map { ["CASTLINK_INTERLEAVE": $0] } ?? [:]
            return GapStretching.setting(from: environment).map { [$0.seed, $0.mostMicros] }
        }
        XCTAssertNil(setting(nil))
        XCTAssertEqual(setting("7"), [7, 300], "只写种子：上限用默认的")
        XCTAssertEqual(setting("7:5000"), [7, 5000])
        XCTAssertEqual(setting("7:abc"), [7, 300], "上限不是数：用默认的")
        XCTAssertNil(setting("abc"), "种子不是数：不开")
        XCTAssertNil(setting(""))

        XCTAssertNil(stretcher().install(nil), "没设环境变量：什么都没装")
        XCTAssertNotNil(stretcher(["CASTLINK_INTERLEAVE": "3:50"]).install(nil), "设了：一建好就装着")
        XCTAssertNil(stretcher(["CASTLINK_INTERLEAVE": "abc"]).install(nil))
    }

    /// 按种子停的那一个真的会停：把上限给大，走若干处，总共花的时间和算出来的对得上（至少那么久）。
    func testTheNoiseVisitorReallyPauses() {
        let gaps = stretcher()
        let noise = gaps.noise(seed: 5, mostMicros: 2000)
        let expected = (1...40).reduce(UInt64(0)) {
            $0 + gaps.pauseMicros(seed: 5, gap: .closing, visit: UInt64($1), mostMicros: 2000)
        }
        XCTAssertGreaterThan(expected, 5000, "这个种子下 40 次该停的总数")
        let started = Date()
        for _ in 0..<40 { noise(.closing) }
        let spentMicros = Date().timeIntervalSince(started) * 1_000_000
        XCTAssertGreaterThanOrEqual(spentMicros, Double(expected) * 0.9, "停得比算出来的短")
    }
}
#endif
