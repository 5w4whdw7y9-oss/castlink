import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 亿连投着的时候隔一阵记的那一笔进度（`easyconn.progress`）。
///
/// 收场的总账（`easyconn.pulls`）只有会话正常收尾才写；进程中途没了就什么数都没有。若进程中途异常退出，
/// 记录就会停在开头几秒，之后发了多少帧读不到。
final class EasyConnProgressNoteTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var nanos: Int64 = 0
        var now: Int64 { lock.withLock { nanos } }
        func set(seconds: Double) { lock.withLock { nanos = Int64(seconds * 1e9) } }
    }

    private func progress(_ notes: RecordingNotes) -> [[String: String]] {
        notes.notes(about: "easyconn.progress").map { note in
            Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
        }
    }

    /// 什么时候记：第 5、15、30、60 秒，之后到第 10 分钟每分钟一笔，再往后每 5 分钟一笔。
    func testTheMarksAreEarlyAndOftenAtFirstThenSparse() {
        let seconds = (0..<17).map { PullCounters.progressMark(after: $0) / 1_000_000_000 }
        XCTAssertEqual(
            seconds, [5, 15, 30, 60, 120, 180, 240, 300, 360, 420, 480, 540, 600, 900, 1200, 1500, 1800])
        // 三小时的一趟一共多少笔：不能把一遍投屏的记录额度占满。
        let threeHours = (0..<1000).prefix {
            PullCounters.progressMark(after: $0) <= 3 * 3600 * 1_000_000_000
        }
        XCTAssertEqual(threeHours.count, 47)
    }

    /// 从第一次应答拉帧算起，过了一档之后的头一次应答顺手记一笔：到那一刻一共应答了几次、其中几次是空的、
    /// 平均让车机等了多久、待发队列那头最近报来的没送到的帧数（怎么丢的分开记）。
    func testANoteIsWrittenOnTheFirstAnswerPastEachMark() {
        let (clock, notes, counters) = (Clock(), RecordingNotes(), PullCounters())
        counters.reportProgress(now: { clock.now }, to: notes)

        counters.answered(waitedNanos: 2_000_000, empty: false)
        clock.set(seconds: 4.9)
        counters.answered(waitedNanos: 4_000_000, empty: true)
        XCTAssertEqual(progress(notes), [], "还没到第一档")

        clock.set(seconds: 5.2)
        counters.report(QueueLosses(dropped: 3, jumps: 1, clears: 0, skipped: 0))
        counters.answered(waitedNanos: 0, empty: false)
        XCTAssertEqual(
            progress(notes),
            [
                [
                    "afterMs": "5200", "pulls": "3", "empty": "1", "avgWaitMillis": "2.0", "dropped": "3",
                    "jumps": "1", "clears": "0", "skipped": "0",
                ]
            ])

        clock.set(seconds: 14)
        counters.answered(waitedNanos: 0, empty: false)
        XCTAssertEqual(progress(notes).count, 1, "下一档是第 15 秒")
        clock.set(seconds: 15)
        counters.report(QueueLosses(dropped: 9, jumps: 1, clears: 1, skipped: 4))
        counters.answered(waitedNanos: 0, empty: false)
        XCTAssertEqual(progress(notes).count, 2)
        XCTAssertEqual(progress(notes).last?["pulls"], "5")
        let last = progress(notes).last
        XCTAssertEqual(
            [last?["dropped"], last?["jumps"], last?["clears"], last?["skipped"]], ["9", "1", "1", "4"])
    }

    /// 整队清空、从队里的关键帧接上，每发生一次当场记一笔（第几次、这一次清掉几帧）：进度那一笔一分钟才一次，
    /// 对不上时刻。只是「等关键帧时扔掉的」在涨不记。各记头 20 次。
    func testEveryClearAndJumpLeavesItsOwnNoteForTheFirstFew() {
        let (clock, notes, counters) = (Clock(), RecordingNotes(), PullCounters())
        counters.reportProgress(now: { clock.now }, to: notes)
        func events(_ topic: String) -> [[String: String]] {
            notes.notes(about: topic).map { note in
                Dictionary(uniqueKeysWithValues: note.fields.map { ($0.name, $0.value) })
            }
        }

        counters.report(QueueLosses(dropped: 4, jumps: 1, clears: 0, skipped: 0))
        counters.report(QueueLosses(dropped: 6, jumps: 1, clears: 1, skipped: 0))
        counters.report(QueueLosses(dropped: 6, jumps: 1, clears: 1, skipped: 2))
        XCTAssertEqual(events("easyconn.video.jumped"), [["n": "1", "dropped": "4"]])
        XCTAssertEqual(events("easyconn.video.cleared"), [["n": "1", "dropped": "2"]])

        for count in 2...25 {
            counters.report(QueueLosses(dropped: 6 + 3 * (count - 1), jumps: 1, clears: count, skipped: 2))
        }
        XCTAssertEqual(events("easyconn.video.cleared").count, PullCounters.notedLossEvents)
        XCTAssertEqual(events("easyconn.video.cleared").last, ["n": "20", "dropped": "3"])
        XCTAssertEqual(events("easyconn.video.jumped").count, 1)
        XCTAssertEqual(counters.lossesSnapshot.clears, 25, "累计数照旧")
    }

    /// 整队清空的那一笔带着当时慢在哪一头的线索（给了的话）：判的是什么、折出来的速率、百分之几的时间
    /// 贴着这个速率、贴着的画面里几幅大小不同、比了多少幅；头 8 次还列出折线索用的原始数。同一次报里要是
    /// 还跳过一次，那一笔照记、不带线索。
    func testAClearCarriesTheEvidenceOfThatMoment() throws {
        let (clock, notes, counters) = (Clock(), RecordingNotes(), PullCounters())
        counters.reportProgress(now: { clock.now }, to: notes)
        func events(_ topic: String) -> [String] {
            notes.notes(about: topic).map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        let recent = [
            PictureTurnaround(at: 0, bytes: 200, keyframe: true, nanos: 3_000_000),
            PictureTurnaround(at: 0, bytes: 100, nanos: 1_500_000),
        ]
        let evidence = PaceEvidence(
            pictures: 15, kilobitsPerSecond: 1956, atOneRatePercent: 100, otherSizes: 2)

        counters.report(
            QueueLosses(dropped: 5, jumps: 1, clears: 1, skipped: 0), evidence: evidence, recent: recent)
        counters.report(
            QueueLosses(dropped: 7, jumps: 1, clears: 2, skipped: 0), evidence: PaceEvidence(pictures: 0))
        XCTAssertEqual(
            events("easyconn.video.cleared"),
            [
                "n=1 dropped=5 cause=link kbps=1956 atOneRatePercent=100 otherSizes=2 pictures=15 "
                    + "recent=200k:3.0 100:1.5",
                "n=2 dropped=2 cause=unclear kbps=- atOneRatePercent=- otherSizes=0 pictures=0 recent=",
            ])
        XCTAssertEqual(events("easyconn.video.jumped"), ["n=1 dropped=5"])

        // 第 8 次还列原始数，第 9 次起不列（一条会话别多记太多）。
        for count in 3...9 {
            counters.report(
                QueueLosses(dropped: 7, jumps: 1, clears: count, skipped: 0), evidence: evidence,
                recent: recent)
        }
        let cleared = events("easyconn.video.cleared")
        XCTAssertEqual(cleared.count, 9)
        XCTAssertTrue(cleared[7].hasSuffix("pictures=15 recent=200k:3.0 100:1.5"), cleared[7])
        XCTAssertTrue(cleared[8].hasSuffix("pictures=15 recent=-"), cleared[8])
    }

    // MARK: - 卡了几下、卡在哪一头

    private func hitches(_ notes: RecordingNotes) -> [String] {
        notes.notes(about: "easyconn.video.hitches").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// 接收端取一幅花了 0.1 秒以上算卡一下；内容源相邻两幅隔了 0.1 秒到不满 1 秒算顿一下（再久是画面本来
    /// 没动）。两样分开数，各留最久的一次。
    func testWhatCountsAsAHitchAtEachEnd() {
        let counters = PullCounters()
        counters.took(99_999_999)
        XCTAssertEqual(counters.hitchesSnapshot, PullCounters.Hitches())
        counters.took(100_000_000)
        counters.took(400_000_000)
        counters.took(250_000_000)
        XCTAssertEqual(counters.hitchesSnapshot, PullCounters.Hitches(slow: 3, slowestNanos: 400_000_000))

        counters.sourceGap(99_999_999)
        counters.sourceGap(800_000_000)
        counters.sourceGap(30_000_000_000)
        // 真手机上画面静着时系统补一幅的间隔（三遍冒烟里量到的四个数）：不算顿。
        for millis in [Int64(918), 950, 952, 954] { counters.sourceGap(millis * 1_000_000) }
        XCTAssertEqual(counters.hitchesSnapshot.pauses, 0, "不到 0.1 秒是正常节拍，0.8 秒及以上是画面没动")
        counters.sourceGap(100_000_000)
        counters.sourceGap(799_999_999)
        counters.sourceGap(300_000_000)
        XCTAssertEqual(
            counters.hitchesSnapshot,
            PullCounters.Hitches(
                slow: 3, slowestNanos: 400_000_000, pauses: 3, longestPauseNanos: 799_999_999))
    }

    /// 进度那一笔之后紧跟着记一笔这一段里卡过、顿过几下（次数是累计的，最久的一次只看这一段）；这一段里
    /// 没有新的就不记。
    func testHitchesAreNotedRightAfterTheProgressNoteOnlyWhenThereWereNewOnes() {
        let (clock, notes, counters) = (Clock(), RecordingNotes(), PullCounters())
        counters.reportProgress(now: { clock.now }, to: notes)
        counters.answered(waitedNanos: 0, empty: false)
        counters.took(120_000_000)
        counters.took(400_000_000)
        counters.sourceGap(300_000_000)
        XCTAssertEqual(hitches(notes), [], "不当场记：一卡一笔会把记录占满")

        clock.set(seconds: 5)
        counters.answered(waitedNanos: 0, empty: false)
        XCTAssertEqual(hitches(notes), ["slow=2 slowestMs=400 pauses=1 longestPauseMs=300"])
        XCTAssertEqual(notes.topics.suffix(2), ["easyconn.progress", "easyconn.video.hitches"])

        clock.set(seconds: 15)
        counters.answered(waitedNanos: 0, empty: false)
        XCTAssertEqual(progress(notes).count, 2)
        XCTAssertEqual(hitches(notes).count, 1, "这一段没卡过")

        counters.sourceGap(150_000_000)
        clock.set(seconds: 30)
        counters.answered(waitedNanos: 0, empty: false)
        XCTAssertEqual(hitches(notes).last, "slow=2 slowestMs=0 pauses=2 longestPauseMs=150")

        counters.took(130_000_000)
        clock.set(seconds: 60)
        counters.answered(waitedNanos: 0, empty: false)
        XCTAssertEqual(hitches(notes).last, "slow=3 slowestMs=130 pauses=2 longestPauseMs=0")
        XCTAssertEqual(hitches(notes).count, 3)
    }

    private func stalls(_ notes: RecordingNotes) -> [String] {
        notes.notes(about: "easyconn.video.stall").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// 接收端取一幅花了 1 秒以上，算画面停了一段：它回头来要的那一刻当场记一笔，带着停了多久。没等到它回头
    /// 视频口就没了的也记，标明没恢复。不到 1 秒的不记（那是「卡了一下」，一段进度一笔）。
    func testAPictureThatStoodStillForASecondIsNotedOnTheSpotWithHowLong() {
        let (notes, counters) = (RecordingNotes(), PullCounters())
        counters.reportProgress(now: { 0 }, to: notes)
        counters.took(999_999_999)
        counters.neverTook(999_999_999)
        XCTAssertEqual(stalls(notes), [])

        counters.took(1_000_000_000)
        counters.took(3_555_000_000)
        counters.neverTook(2_040_000_000)
        counters.took(200_000_000)
        XCTAssertEqual(
            stalls(notes),
            ["n=1 ms=1000 recovered=true", "n=2 ms=3555 recovered=true", "n=3 ms=2040 recovered=false"])
        // 没等到它回头的不算「取得慢」（它没取完）：卡了几下里只有取完的那四次。
        XCTAssertEqual(counters.hitchesSnapshot, PullCounters.Hitches(slow: 4, slowestNanos: 3_555_000_000))

        // 没给记录去处：不记，也不出事。
        let silent = PullCounters()
        silent.took(5_000_000_000)
        silent.neverTook(5_000_000_000)
    }

    /// 当场记的有额度：停了不到 3 秒的头 80 段、3 秒以上的头 80 段，各算各的——链路很差时一两秒的停顿成百上千，
    /// 不能把记录占满，也不能把更要紧的那几段长的挤掉。多出来的不记，后面那几笔的序号把它们数在内。
    func testShortAndLongStallsEachHaveTheirOwnAllowance() {
        let (notes, counters) = (RecordingNotes(), PullCounters())
        counters.reportProgress(now: { 0 }, to: notes)
        for _ in 0..<(PullCounters.notedStalls + 5) { counters.took(1_500_000_000) }
        XCTAssertEqual(stalls(notes).count, PullCounters.notedStalls)
        XCTAssertEqual(stalls(notes).last, "n=80 ms=1500 recovered=true")

        counters.took(2_999_999_999)
        XCTAssertEqual(stalls(notes).count, PullCounters.notedStalls, "差一点不到 3 秒：算短的，额度用完了")
        counters.took(3_000_000_000)
        XCTAssertEqual(stalls(notes).last, "n=87 ms=3000 recovered=true", "长的另有额度；序号把没记的也数在内")
        for _ in 0..<PullCounters.notedStalls { counters.neverTook(4_000_000_000) }
        XCTAssertEqual(stalls(notes).count, 2 * PullCounters.notedStalls)
        XCTAssertEqual(stalls(notes).last, "n=166 ms=4000 recovered=false")
    }

    /// 收场时，上一笔进度之后又卡过、顿过的补记一笔（一分钟一笔的进度，最后不满一分钟的那一段不能丢）；
    /// 没有新的不记，记过了不重记。
    func testHitchesSinceTheLastProgressNoteAreNotedAtClose() {
        let (clock, notes, counters) = (Clock(), RecordingNotes(), PullCounters())
        counters.reportProgress(now: { clock.now }, to: notes)
        counters.noteHitchesAtClose()
        XCTAssertEqual(hitches(notes), [])

        counters.took(2_500_000_000)
        counters.noteHitchesAtClose()
        counters.noteHitchesAtClose()
        XCTAssertEqual(hitches(notes), ["slow=1 slowestMs=2500 pauses=0 longestPauseMs=0"])

        // 没给记录去处：数照记，不记这一笔。
        let silent = PullCounters()
        silent.took(200_000_000)
        silent.noteHitchesAtClose()
        XCTAssertEqual(silent.hitchesSnapshot.slow, 1)
    }

    /// 没给记录去处的（只留收场那一笔的用法）：数照记，不记这些笔。
    func testWithoutSomewhereToWriteLossEventsAreOnlyCounted() {
        let counters = PullCounters()
        counters.report(QueueLosses(dropped: 2, jumps: 0, clears: 1, skipped: 0))
        XCTAssertEqual(counters.lossesSnapshot, QueueLosses(dropped: 2, jumps: 0, clears: 1, skipped: 0))
    }

    /// 车机很久没来拉（它在别的界面），再来的时候中间落下的几档只补一笔，下一笔按下一档来。
    func testAfterALongSilenceTheMissedMarksCostOneNote() {
        let (clock, notes, counters) = (Clock(), RecordingNotes(), PullCounters())
        counters.reportProgress(now: { clock.now }, to: notes)
        counters.answered(waitedNanos: 0, empty: false)
        clock.set(seconds: 200)
        counters.answered(waitedNanos: 0, empty: false)
        XCTAssertEqual(progress(notes).map { $0["afterMs"] }, ["200000"])
        clock.set(seconds: 239)
        counters.answered(waitedNanos: 0, empty: false)
        XCTAssertEqual(progress(notes).count, 1, "第 240 秒才是下一档")
        clock.set(seconds: 240)
        counters.answered(waitedNanos: 0, empty: false)
        XCTAssertEqual(progress(notes).count, 2)
    }

    /// 没给钟和记录的地方（直接拿这个计数器用的）什么都不记，累计数照常。
    func testWithoutAClockNothingIsWrittenAndTheTotalsStillCount() {
        let counters = PullCounters()
        for _ in 0..<10 { counters.answered(waitedNanos: 1_000_000, empty: false) }
        XCTAssertEqual(counters.snapshot, SinkPullStats(pulls: 10, emptyPulls: 0, waitNanos: 10_000_000))
    }
}
