import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 留着的那一段画面（`BrowserJoinBacklog`）：从最近一个关键帧起、一帧不缺；过了时限、超了量就整段不留，
/// 等下一个关键帧。
final class BrowserJoinBacklogTests: XCTestCase {
    private func video(_ frame: MediaFrame) -> VideoFrame {
        guard case .video(let video) = frame else { fatalError("要的是画面") }
        return video
    }

    private func key(_ size: Int = 64) -> VideoFrame { video(ReviewFrames.key(size)) }
    private func delta(_ size: Int = 64) -> VideoFrame { video(ReviewFrames.delta(size)) }

    /// 头一个关键帧之前的增量帧接不上，不留。
    func testNothingIsKeptBeforeTheFirstKeyframe() {
        var backlog = BrowserJoinBacklog()
        XCTAssertEqual(backlog.push(delta(), nowMicros: 0), 1)
        XCTAssertEqual(backlog.push(delta(), nowMicros: 10), 2)
        XCTAssertNil(backlog.segment(nowMicros: 20))
    }

    /// 给出来的一段从最近一个关键帧起，之后的每一帧都在、次序不变；又来一个关键帧就从它重新起。
    func testTheSegmentStartsAtTheLatestKeyframeAndMissesNothingAfterIt() throws {
        var backlog = BrowserJoinBacklog()
        _ = backlog.push(delta(), nowMicros: 0)
        _ = backlog.push(key(100), nowMicros: 1_000)
        _ = backlog.push(delta(10), nowMicros: 2_000)
        _ = backlog.push(delta(20), nowMicros: 3_000)

        let first = try XCTUnwrap(backlog.segment(nowMicros: 501_000))
        XCTAssertEqual(first.frames.map(\.annexB), [key(100).annexB, delta(10).annexB, delta(20).annexB])
        XCTAssertEqual(first.frames.map(\.keyframe), [true, false, false])
        XCTAssertEqual(first.through, 4, "最后一帧的序号")
        XCTAssertEqual(first.bytes, key(100).annexB.count + delta(10).annexB.count + delta(20).annexB.count)
        XCTAssertEqual(first.ageMicros, 500_000, "那个关键帧是半秒前到的")

        _ = backlog.push(key(50), nowMicros: 600_000)
        _ = backlog.push(delta(30), nowMicros: 601_000)
        let second = try XCTUnwrap(backlog.segment(nowMicros: 602_000))
        XCTAssertEqual(second.frames.map(\.annexB), [key(50).annexB, delta(30).annexB])
        XCTAssertEqual(second.through, 6)
        XCTAssertEqual(second.ageMicros, 2_000)
    }

    /// 关键帧到了之后正好 2 秒还接得上，多一微秒就不行；过了就整段不留。
    func testTheSegmentIsGoodForTwoSecondsAfterItsKeyframe() {
        var backlog = BrowserJoinBacklog()
        _ = backlog.push(key(), nowMicros: 5_000_000)
        _ = backlog.push(delta(), nowMicros: 5_100_000)
        XCTAssertEqual(backlog.segment(nowMicros: 7_000_000)?.frames.count, 2, "正好 2 秒")
        XCTAssertNil(backlog.segment(nowMicros: 7_000_001), "过了 2 秒")
        XCTAssertNil(backlog.segment(nowMicros: 5_200_000), "过了就不留了：钟往回拨也拿不回来")
    }

    /// 过了时限才来的增量帧不往上接：这一段到此为止，直到下一个关键帧。之后的关键帧照常起一段。
    func testAFrameArrivingAfterTheLimitEndsTheSegmentUntilTheNextKeyframe() {
        var backlog = BrowserJoinBacklog()
        _ = backlog.push(key(), nowMicros: 0)
        _ = backlog.push(delta(), nowMicros: 2_000_000)
        XCTAssertEqual(backlog.segment(nowMicros: 2_000_000)?.frames.count, 2, "正好 2 秒到的那一帧接得上")
        XCTAssertGreaterThan(backlog.keptBytes, 0)
        _ = backlog.push(delta(), nowMicros: 2_000_001)
        XCTAssertEqual(backlog.keptBytes, 0, "过了时限：这一帧到的时候就放手了，不等有人来取")
        XCTAssertNil(backlog.segment(nowMicros: 2_000_001))
        _ = backlog.push(delta(), nowMicros: 2_000_002)
        XCTAssertNil(backlog.segment(nowMicros: 2_000_002), "没有关键帧打头，增量帧不留")
        _ = backlog.push(key(), nowMicros: 3_000_000)
        XCTAssertEqual(backlog.segment(nowMicros: 3_000_000)?.frames.count, 1)
    }

    /// 字节数卡在上限：正好到上限留得住，多一个字节整段不留（少一帧这一段就接不上，没有「留一部分」）。
    func testTooManyBytesEndTheSegment() {
        let limit = BrowserJoinBacklog.maximumBytes
        let head = key()
        var backlog = BrowserJoinBacklog()
        _ = backlog.push(head, nowMicros: 0)
        // 一帧增量帧正好把这一段填到上限。
        let filler = delta(limit - head.annexB.count - delta(0).annexB.count)
        XCTAssertEqual(head.annexB.count + filler.annexB.count, limit)
        _ = backlog.push(filler, nowMicros: 1)
        XCTAssertEqual(backlog.segment(nowMicros: 2)?.bytes, limit)
        _ = backlog.push(delta(0), nowMicros: 3)
        XCTAssertNil(backlog.segment(nowMicros: 4), "超了：整段不留")
    }

    /// 一个关键帧自己就比上限大：不留。
    func testAKeyframeBiggerThanTheLimitIsNotKept() {
        var backlog = BrowserJoinBacklog()
        _ = backlog.push(key(BrowserJoinBacklog.maximumBytes), nowMicros: 0)
        XCTAssertNil(backlog.segment(nowMicros: 1))
        _ = backlog.push(delta(), nowMicros: 2)
        XCTAssertNil(backlog.segment(nowMicros: 3))
    }

    /// 帧数的保险：到了上限留得住，再多一帧整段不留。
    func testTooManyFramesEndTheSegment() {
        var backlog = BrowserJoinBacklog()
        _ = backlog.push(key(), nowMicros: 0)
        for _ in 1..<BrowserJoinBacklog.maximumFrames { _ = backlog.push(delta(1), nowMicros: 1) }
        XCTAssertEqual(backlog.segment(nowMicros: 2)?.frames.count, BrowserJoinBacklog.maximumFrames)
        _ = backlog.push(delta(1), nowMicros: 3)
        XCTAssertNil(backlog.segment(nowMicros: 4))
    }

    /// 每一帧画面都领下一个号，这一段留没留着都照数——观众凭它认出哪些帧已经随这一段给过了。
    func testEveryPictureGetsTheNextNumberWhetherItIsKeptOrNot() {
        var backlog = BrowserJoinBacklog()
        XCTAssertEqual(backlog.push(delta(), nowMicros: 0), 1)
        XCTAssertEqual(backlog.push(key(), nowMicros: 1), 2)
        XCTAssertEqual(backlog.push(delta(), nowMicros: 3_000_000), 3, "过了时限、不留的这一帧也领号")
        XCTAssertEqual(backlog.push(delta(), nowMicros: 3_000_001), 4)
        XCTAssertEqual(backlog.push(key(), nowMicros: 3_000_002), 5)
        XCTAssertEqual(backlog.segment(nowMicros: 3_000_003)?.through, 5)
        XCTAssertEqual(backlog.sequence, 5)
    }

    /// 钟往回走了（关键帧到的时刻比现在还晚）：这一段照给，「多久以前到的」写 0，不写负数。
    func testAClockThatWentBackwardsStillGivesTheSegmentWithAgeZero() throws {
        var backlog = BrowserJoinBacklog()
        _ = backlog.push(key(), nowMicros: 5_000_000)
        let segment = try XCTUnwrap(backlog.segment(nowMicros: 4_000_000))
        XCTAssertEqual(segment.ageMicros, 0)
        XCTAssertEqual(segment.frames.count, 1)
    }

    /// 这几个数是和别处连着的：这一段是一口气放进新观众的发送队列的，要在「收不动」那道门以下、还得给紧跟着来的
    /// 现场帧留出四分之一；一口气交给页面的帧数要远在页面「解码积压」那道门（300）以下。改一头要看另一头。
    func testTheLimitsStayWellUnderTheCongestionGateAndThePagesDecodeBacklog() {
        XCTAssertEqual(BrowserJoinBacklog.maximumAgeMicros, 2_000_000)
        XCTAssertEqual(BrowserJoinBacklog.maximumBytes, 768 << 10)
        XCTAssertGreaterThanOrEqual(
            ViewerCongestionGate.highWater - BrowserJoinBacklog.maximumBytes, 256 << 10,
            "给紧跟着来的现场帧和 MSE 的包头留的余量")
        XCTAssertLessThanOrEqual(BrowserJoinBacklog.maximumFrames * 2, 300)
        XCTAssertTrue(BrowserReceiverPage.html.contains("dec.decodeQueueSize>300"), "页面那道门还是 300")
    }
}
