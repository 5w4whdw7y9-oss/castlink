import Foundation
import XCTest

@testable import BrowserReceiver

/// 拥塞判定的纯状态机。
final class ViewerCongestionGateTests: XCTestCase {
    private typealias Gate = ViewerCongestionGate
    private let high = ViewerCongestionGate.highWater
    private let low = ViewerCongestionGate.lowWater
    private let timeout = ViewerCongestionGate.stalledTimeoutMicros

    func testAdmitsWhileBacklogIsWithinTheHighWaterMark() {
        var gate = Gate()
        XCTAssertEqual(gate.onMedia(pendingBytes: 0, completedSends: 0, nowMicros: 0), .admit)
        XCTAssertEqual(gate.onMedia(pendingBytes: high, completedSends: 5, nowMicros: 1), .admit)
        XCTAssertFalse(gate.congested)
        XCTAssertEqual(gate.episodes, 0)
    }

    func testOverflowsOnceThenDropsWhileThePeerIsNotReading() {
        var gate = Gate()
        XCTAssertEqual(gate.onMedia(pendingBytes: high + 1, completedSends: 3, nowMicros: 0), .overflow)
        XCTAssertTrue(gate.congested)
        // 调用方清掉了排队的旧画面，只剩在途的那一条；对端没收完它之前一直丢。
        for second in 1...5 {
            let now = Double(second) * 1_000_000
            XCTAssertEqual(gate.onMedia(pendingBytes: 20_000, completedSends: 3, nowMicros: now), .drop)
        }
        XCTAssertEqual(gate.episodes, 1)
    }

    func testResumesWhenPeerHasConsumedAndBacklogIsLow() {
        var gate = Gate()
        _ = gate.onMedia(pendingBytes: high + 1, completedSends: 3, nowMicros: 0)
        // 发完了一条，但积压还没降下来：继续等。
        XCTAssertEqual(gate.onMedia(pendingBytes: low + 1, completedSends: 4, nowMicros: 1), .drop)
        XCTAssertEqual(gate.onMedia(pendingBytes: low, completedSends: 4, nowMicros: 2), .resume)
        XCTAssertFalse(gate.congested)
        XCTAssertEqual(gate.onMedia(pendingBytes: low, completedSends: 4, nowMicros: 3), .admit)
    }

    func testLowBacklogAloneIsNotEnoughToResume() {
        var gate = Gate()
        _ = gate.onMedia(pendingBytes: high + 1, completedSends: 3, nowMicros: 0)
        // 清掉旧画面后积压本来就小；对端一条都没收完就恢复的话，一个不收数据的观众会反复
        //「恢复 → 要关键帧 → 再堵」。
        XCTAssertEqual(gate.onMedia(pendingBytes: 1, completedSends: 3, nowMicros: 1), .drop)
    }

    /// 回归：判拥塞的那一刻发送任务还没来得及取走任何消息（一批大帧瞬间涌到）。清掉排队的画面后积压
    /// 是 0——已经没有任何东西等对端收了。只认「又发完一条才恢复」的话，无物可发就永远等不来，
    /// 画面一直丢到超时，把一个好端端的观众踢掉。
    func testResumesWhenNothingIsLeftToSendEvenWithoutProgress() {
        var gate = Gate()
        XCTAssertEqual(gate.onMedia(pendingBytes: high + 1, completedSends: 7, nowMicros: 0), .overflow)
        XCTAssertEqual(gate.onMedia(pendingBytes: 0, completedSends: 7, nowMicros: 1), .resume)
        XCTAssertFalse(gate.congested)

        // 下一帧隔了很久才来，也不是「对端卡死」。
        var late = Gate()
        _ = late.onMedia(pendingBytes: high + 1, completedSends: 7, nowMicros: 0)
        XCTAssertEqual(late.onMedia(pendingBytes: 0, completedSends: 7, nowMicros: 60_000_000), .resume)
    }

    func testAbortsWhenPeerConsumesNothingForTooLong() {
        var gate = Gate()
        _ = gate.onMedia(pendingBytes: high + 1, completedSends: 3, nowMicros: 1_000_000)
        XCTAssertEqual(
            gate.onMedia(pendingBytes: 20_000, completedSends: 3, nowMicros: 1_000_000 + timeout), .drop,
            "刚好到时限还不算超")
        XCTAssertEqual(
            gate.onMedia(pendingBytes: 20_000, completedSends: 3, nowMicros: 1_000_001 + timeout), .abort)
    }

    func testDoesNotAbortAPeerThatIsSlowButStillConsuming() {
        var gate = Gate()
        _ = gate.onMedia(pendingBytes: high + 1, completedSends: 0, nowMicros: 0)
        // 每 8 秒才收完一条、积压一直高：总时长远超时限，但它一直在收——只丢帧等它，不踢。
        for step in 1...10 {
            let now = Double(step) * 8_000_000
            XCTAssertEqual(gate.onMedia(pendingBytes: low + 1, completedSends: step, nowMicros: now), .drop)
        }
    }

    func testAbortsWhenPeerStopsConsumingAfterSomeProgress() {
        var gate = Gate()
        _ = gate.onMedia(pendingBytes: high + 1, completedSends: 0, nowMicros: 0)
        XCTAssertEqual(gate.onMedia(pendingBytes: low + 1, completedSends: 1, nowMicros: 1_000_000), .drop)
        // 收完一条之后就再没动静：从最后一次有进展算起超时。
        XCTAssertEqual(
            gate.onMedia(pendingBytes: low + 1, completedSends: 1, nowMicros: 1_000_000 + timeout), .drop)
        XCTAssertEqual(
            gate.onMedia(pendingBytes: low + 1, completedSends: 1, nowMicros: 1_000_001 + timeout), .abort)
    }

    func testEachOverflowCountsAsOneEpisode() {
        var gate = Gate()
        for round in 1...3 {
            XCTAssertEqual(
                gate.onMedia(pendingBytes: high + 1, completedSends: round, nowMicros: 0), .overflow)
            XCTAssertEqual(gate.onMedia(pendingBytes: 0, completedSends: round, nowMicros: 1), .resume)
            XCTAssertEqual(gate.episodes, round)
        }
    }
}
