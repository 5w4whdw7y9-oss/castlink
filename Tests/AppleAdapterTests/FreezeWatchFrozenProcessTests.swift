#if os(macOS)
import CastLinkPorts
import Foundation
import SystemRuntime
import XCTest

/// `FreezeWatch` 对着真的钟：App 里用的那一只（`SystemClock`）加真的墙钟，把进程真冻 3 秒（`ProcessFreezing`），
/// 看 `process.frozen` 记得对不对。手拨的钟上的规矩在 `FreezeWatchTests`；这里看的是它靠着的那句话在真的系统上
/// 成不成立——「进程冻着时这只钟照走，醒来那只每秒一次的闹钟晚到一次、只到一次」。
///
/// 整机睡着的那一种（钟停、墙钟走，记 `kind=asleep`）在测试里摆不出来。
final class FreezeWatchFrozenProcessTests: XCTestCase {
    private final class Notes: DiagnosticNotes, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [[String: String]] = []
        func record(_ note: DiagnosticNote) {
            guard note.topic == FreezeWatch.topic else { return }
            let fields = Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
            lock.withLock { kept.append(fields) }
        }
        var all: [[String: String]] { lock.withLock { kept } }
    }

    func testAThreeSecondFreezeIsNotedOnceAsSuspendedAndNeverAsAsleep() async throws {
        let notes = Notes()
        let watch = FreezeWatch(clock: SystemClock(), wallClock: { Date() }, notes: notes)
        watch.start()
        defer { watch.stop() }

        // 先正常走两秒：每秒到点一次，一笔都不该记（这台机器再挤，闹钟也不该晚上一秒）。
        try await Task.sleep(nanoseconds: 2_200_000_000)
        XCTAssertEqual(notes.all.count, 0, "没被冻的时候不该有记录：\(notes.all)")

        let frozen = try await ProcessFreezing.freeze(seconds: 3)
        XCTAssertGreaterThan(frozen, 2.5, "进程应该真的停过（量到最长停了 \(frozen) 秒）")
        // 醒来之后再走两秒多：晚到的那一只已经到点，后面的照常每秒一次。
        try await Task.sleep(nanoseconds: 2_200_000_000)

        let noted = notes.all
        print("FreezeWatchFrozenProcessTests: frozen=\(frozen) noted=\(noted)")
        XCTAssertEqual(noted.count, 1, "冻一次记一笔：\(noted)")
        XCTAssertEqual(noted.first?["kind"], "suspended", "进程被冻、整机没睡：\(noted)")
        // 那只闹钟本来还要等不到 1 秒才响，所以记下的比真冻的少，最多少 1 秒；不会多。
        let millis = Int(noted.first?["ms"] ?? "") ?? -1
        XCTAssertGreaterThanOrEqual(millis, Int(frozen * 1000) - 1100, "记少了：\(noted)，真冻了 \(frozen) 秒")
        XCTAssertLessThanOrEqual(millis, Int(frozen * 1000) + 100, "记多了：\(noted)，真冻了 \(frozen) 秒")
    }
}
#endif
