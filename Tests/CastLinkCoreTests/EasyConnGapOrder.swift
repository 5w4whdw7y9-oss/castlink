import Foundation
import XCTest

@testable import EasyConnSink

/// 把被测代码在几处空当（`Interleaving.Gap`）上的先后摆成确定的：走到某一处先停住，等另一处被走到了
/// 才往下走。平时这些先后靠调度凑巧才撞得到；这样摆出来，每次跑都是同一种。
///
/// 停住的是被测代码所在的那个线程，所以每一处只停第一次、最多停 `limit` 秒。放行由「另一处被走到」
/// 触发，全在被测代码自己的线程上完成，不靠用例那头的任务（限核跑的时候线程只有两三个，用例那头
/// 不一定轮得到）。进程里同一时刻只装得下一个：用完 `remove()`，把之前装着的（连跑时是按种子随机停的
/// 那个）装回去。
final class GapOrder: @unchecked Sendable {
    typealias Gap = Interleaving.Gap

    private let condition = NSCondition()
    private var visited: [Gap: Int] = [:]
    private var rules: [Gap: (until: Gap?, times: Int)] = [:]
    private var released: Set<Gap> = []
    private var removed = false
    private var previous: Interleaving.Visitor?
    private let limit: TimeInterval

    init(limit: TimeInterval = 10) {
        self.limit = limit
        previous = Interleaving.install { [weak self] gap in self?.arrive(at: gap) }
    }

    /// 第一次走到 `gap` 时停住，直到 `other` 被走到过 `times` 次（从装上这个算起）。
    func hold(_ gap: Gap, until other: Gap, visited times: Int = 1) {
        condition.lock()
        rules[gap] = (other, times)
        condition.unlock()
    }

    /// 第一次走到 `gap` 时停住，直到用例 `letGo(gap)`。用例那头得有线程可跑：停着的时候只做几步就放行。
    func hold(_ gap: Gap) {
        condition.lock()
        rules[gap] = (nil, 0)
        condition.unlock()
    }

    /// 放行停在 `gap` 上的（还没走到的话，走到时不停）。
    func letGo(_ gap: Gap) {
        condition.lock()
        released.insert(gap)
        condition.broadcast()
        condition.unlock()
    }

    /// `gap` 被走到过几次（从装上这个算起）。
    func visits(_ gap: Gap) -> Int {
        condition.lock()
        defer { condition.unlock() }
        return visited[gap] ?? 0
    }

    /// 拆掉：停着的都放行，之前装着的装回去。
    func remove() {
        condition.lock()
        let first = !removed
        removed = true
        condition.broadcast()
        condition.unlock()
        if first { Interleaving.install(previous) }
    }

    private func arrive(at gap: Gap) {
        condition.lock()
        defer { condition.unlock() }
        visited[gap, default: 0] += 1
        condition.broadcast()
        guard let rule = rules.removeValue(forKey: gap) else { return }
        let deadline = Date().addingTimeInterval(limit)
        while !removed, !released.contains(gap) {
            if let other = rule.until, (visited[other] ?? 0) >= rule.times { break }
            if !condition.wait(until: deadline) { break }
        }
    }
}

/// 只数不拦：数各处空当被走到了几次，之前装着的（连跑时按种子随机停的那个）照旧被叫到，一次不少——
/// 用例拿它等「被测代码走过了某一步」，不改撑开空当连跑的停法。用完 `remove()`。
final class GapCount: @unchecked Sendable {
    private let lock = NSLock()
    private var visited: [Interleaving.Gap: Int] = [:]
    private var previous: Interleaving.Visitor?
    private var removed = false

    init() {
        // 握着锁装：装上的那一刻起走到的每一处都要等这里记好「之前装着的是谁」才往下，才不会漏叫它。
        lock.withLock {
            previous = Interleaving.install { [weak self] gap in self?.arrive(at: gap) }
        }
    }

    /// `gap` 被走到过几次（从装上这个算起）。
    func visits(_ gap: Interleaving.Gap) -> Int { lock.withLock { visited[gap] ?? 0 } }

    func remove() {
        let restoring = lock.withLock { () -> (first: Bool, previous: Interleaving.Visitor?) in
            defer { removed = true }
            return (!removed, previous)
        }
        if restoring.first { Interleaving.install(restoring.previous) }
    }

    private func arrive(at gap: Interleaving.Gap) {
        let next = lock.withLock { () -> Interleaving.Visitor? in
            visited[gap, default: 0] += 1
            return previous
        }
        next?(gap)
    }
}

/// 按种子随机撑开空当（`Interleaving.noise`），同时记下走到过哪些空当。用完 `remove()`。
final class SeededGaps: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: Set<Interleaving.Gap> = []
    private var previous: Interleaving.Visitor?
    private var removed = false

    init(seed: UInt64, mostMicros: UInt64) {
        let noise = Interleaving.noise(seed: seed, mostMicros: mostMicros)
        previous = Interleaving.install { [weak self] gap in
            self?.lock.withLock { _ = self?.seen.insert(gap) }
            noise(gap)
        }
    }

    var visited: Set<Interleaving.Gap> { lock.withLock { seen } }

    func remove() {
        let first = lock.withLock { () -> Bool in
            defer { removed = true }
            return !removed
        }
        if first { Interleaving.install(previous) }
    }
}

/// 默认的整套测试里按种子撑开空当跑的那一小组：哪几个种子、最多停多久，以及两组场景各自至少要走到
/// 哪些空当（哪一处的调用要是被改没了，这里看得出来）。多轮大范围随机种子连跑由 `Tools/ci/stretch-gaps.sh` 负责。
enum SeededGapRuns {
    static let seeds: [UInt64] = [2, 5, 9, 14]
    static let mostMicros: UInt64 = 300

    /// 「只重建画面」那一组场景（`EasyConnMirrorRebuildTests`）。
    static let rebuilding: Set<Interleaving.Gap> = [
        .livenessJudged, .rebuildNoted, .rebuildClosing, .rebuildControlClosed, .channelEndJudged,
        .mirrorWaitBegun, .waitNoticeJudged, .waitExpiryDue, .waitExpiryJudged, .controlSwapped,
        .controlReading,
        .videoSwapped, .videoDetached, .videoAttached,
        .videoReading, .returnJudged, .returnPriming, .returnPrimed, .failureJudged, .videoAllowed,
        .videoAdmitted, .formatJudged, .formatAnswering,
    ]
    /// 「车机切走再回来」那一组场景（`EasyConnBackgroundTests`）。
    static let comingAndGoing: Set<Interleaving.Gap> = [
        .channelEndJudged, .mirrorWaitBegun, .waitNoticeJudged, .backgroundJudged, .foregroundJudged,
        .controlSwapped,
        .controlReading, .videoSwapped, .videoDetached, .videoAttached, .videoReading, .returnJudged,
        .returnPriming, .returnPrimed, .videoAllowed, .videoAdmitted, .formatJudged, .formatAnswering,
    ]
    /// 「请车机录它的麦克风」那一组场景（`EasyConnMicrophoneTests`）。
    static let recording: Set<Interleaving.Gap> = [.microphoneCommandTaken]
}

extension XCTestCase {
    /// 把几条现成的场景在固定的几个种子下各跑一遍（每条场景每个种子重新数「第几次走到」，所以和设
    /// 环境变量单跑那一条停得一样）。哪个种子下哪一条没过，失败信息里写明怎么重放。
    /// 返回这几遍里走到过的空当。
    func runUnderSeededGaps(
        _ scenarios: [(name: String, run: () async throws -> Void)], file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Set<Interleaving.Gap> {
        var visited: Set<Interleaving.Gap> = []
        for seed in SeededGapRuns.seeds {
            for scenario in scenarios {
                let gaps = SeededGaps(seed: seed, mostMicros: SeededGapRuns.mostMicros)
                let failuresBefore = testRun?.totalFailureCount ?? 0
                var thrown: (any Error)?
                do {
                    try await scenario.run()
                } catch {
                    thrown = error
                }
                gaps.remove()
                visited.formUnion(gaps.visited)
                if thrown != nil || (testRun?.totalFailureCount ?? 0) > failuresBefore {
                    let replay = "CASTLINK_INTERLEAVE=\(seed):\(SeededGapRuns.mostMicros)"
                    XCTFail(
                        "种子 \(seed) 下「\(scenario.name)」没过\(thrown.map { "（\($0)）" } ?? "")。重放：设 \(replay) 单跑这一条",
                        file: file, line: line)
                }
            }
        }
        return visited
    }
}
