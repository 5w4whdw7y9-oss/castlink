import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 一位收不动的观众，十秒里最多为它向内容源要一次关键帧（`BrowserReceiverSession.congestedKeyframeMinGapMicros`）。
///
/// 链路比码流慢一点的观众是一轮一轮转的：积到上限 → 清队 → 马上缓过来 → 要关键帧 → 几秒后再来一轮。内容源是
/// 车载界面时每要一次手机就把编码器拆了重建，别的观众的画面都跟着糊一下——没有这个间隔，一位慢观众让所有人
/// 每几秒糊一次。
final class BrowserCongestedKeyframeSpacingTests: XCTestCase {
    private typealias Session = BrowserReceiverSession

    /// 把通道堵住、灌到判拥塞，再放开、等它把在途的那一条收完：下一帧媒体到的时候它就「缓过来了」。
    /// 打头的是一个关键帧：上一轮之后还在等关键帧的，从这一个接上。
    private func congestThenDrain(
        _ fixture: ViewerFixture, episode: Int, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        fixture.channel.block()
        let done = CompletionFlag()
        let sending = Task {
            await fixture.send(ReviewFrames.key(20_000))
            // 等头一帧确实交给了网络（卡在堵住的通道上）再灌其余的，之后的断言才不取决于调度。
            while fixture.channel.parkedSends == 0, !Task.isCancelled { await Task.yield() }
            for _ in 0..<120 { await fixture.send(ReviewFrames.delta(20_000)) }
            done.set()
        }
        do {
            try await eventually("对端不收数据时 send 也要立刻返回", seconds: 10, file: file, line: line) {
                done.isSet
            }
        } catch {
            sending.cancel()
            fixture.channel.unblock()
            await sending.value
            throw error
        }
        let episodes = await fixture.session.congestionEpisodes
        XCTAssertEqual(episodes, episode, "到这里应判过 \(episode) 次拥塞", file: file, line: line)
        fixture.channel.unblock()
        try await fixture.settle(file: file, line: line)
    }

    /// 头一回缓过来：当场为它要（之前没为它要过）。之后它从要来的关键帧接上。
    private func firstEpisodeAsked(
        _ fixture: ViewerFixture, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> Int {
        try await fixture.ready(file: file, line: line)
        try await congestThenDrain(fixture, episode: 1, file: file, line: line)
        let before = fixture.inputs.keyframeRequests
        await fixture.send(ReviewFrames.delta(100))
        try await eventually("头一回缓过来，当场要关键帧", file: file, line: line) {
            fixture.inputs.keyframeRequests == before + 1
        }
        return before + 1
    }

    /// 等会话把已经给它的东西都处理完，再看「没有要」：`send` 是等会话处理完才返回的，输入事件走到记录那里
    /// 还要一步，留一点工夫。
    private func assertNoNewRequest(
        _ fixture: ViewerFixture, _ expected: Int, _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(fixture.inputs.keyframeRequests, expected, what, file: file, line: line)
    }

    /// 十秒里第二回缓过来：不要，停着等；满十秒之后来的那一帧把这一次带出去。
    func testASecondRecoveryWithinTenSecondsWaitsUntilTheTenSecondsAreUp() async throws {
        let fixture = ViewerFixture()
        let asked = try await firstEpisodeAsked(fixture)

        fixture.clock.advance(seconds: 3)
        try await congestThenDrain(fixture, episode: 2)
        let shown = fixture.channel.deliveredVideoKinds

        await fixture.send(ReviewFrames.delta(100))
        try await assertNoNewRequest(fixture, asked, "离上一次为它要才 3 秒：先不要")
        let held = await fixture.session.congestedKeyframesHeld
        XCTAssertEqual(held, 1, "先没要的记一回")

        fixture.clock.advance(seconds: 6)
        await fixture.send(ReviewFrames.delta(100))
        try await assertNoNewRequest(fixture, asked, "9 秒：还没到点")
        XCTAssertEqual(fixture.channel.deliveredVideoKinds, shown, "等关键帧的这一段，差分帧不给它")

        fixture.clock.advance(seconds: 1)
        await fixture.send(ReviewFrames.delta(100))
        try await eventually("满十秒，来的这一帧把欠着的那一次带出去") {
            fixture.inputs.keyframeRequests == asked + 1
        }
        await fixture.send(ReviewFrames.delta(100))
        try await assertNoNewRequest(fixture, asked + 1, "带出去之后不再要第二遍")
        // 要过了就不再欠着：关键帧迟迟不来，也不是这里每十秒再要一遍（追着要是内容源那头的事）。
        fixture.clock.advance(seconds: 10)
        await fixture.send(ReviewFrames.delta(100))
        try await assertNoNewRequest(fixture, asked + 1, "又过十秒也不再要")

        await fixture.send(ReviewFrames.key(100))
        await fixture.send(ReviewFrames.delta(100))
        try await fixture.settle()
        XCTAssertEqual(fixture.channel.deliveredVideoKinds, shown + ["key", "delta"], "从要来的关键帧接上")
        let heldAfter = await fixture.session.congestedKeyframesHeld
        XCTAssertEqual(heldAfter, 1, "停着等的那一回只算一回，不是等一帧算一回")
    }

    /// 停着等的时候别处来了关键帧（别的观众要来的、定时的）：它照样从这一个接上，欠着的那一次也就不用要了。
    func testAKeyframeThatComesByWhileWaitingIsTakenAndNothingIsAskedLater() async throws {
        let fixture = ViewerFixture()
        let asked = try await firstEpisodeAsked(fixture)

        fixture.clock.advance(seconds: 3)
        try await congestThenDrain(fixture, episode: 2)
        let shown = fixture.channel.deliveredVideoKinds
        await fixture.send(ReviewFrames.delta(100))
        try await assertNoNewRequest(fixture, asked, "先不要")

        await fixture.send(ReviewFrames.key(100))
        fixture.clock.advance(seconds: 30)
        await fixture.send(ReviewFrames.delta(100))
        try await fixture.settle()
        XCTAssertEqual(fixture.channel.deliveredVideoKinds, shown + ["key", "delta"])
        try await assertNoNewRequest(fixture, asked, "已经接上了：到点也不再为它要")
    }

    /// 画面静着、一帧都不来的时候，欠着的那一次靠页面自己说话（每两秒一份自报、对表）带出去：不然它的画面
    /// 一直停在收不动之前的样子，直到屏幕上再有东西动。
    func testTheOwedRequestGoesOutWhenThePageSpeaksEvenIfNoPictureComes() async throws {
        let fixture = ViewerFixture()
        let asked = try await firstEpisodeAsked(fixture)

        fixture.clock.advance(seconds: 3)
        try await congestThenDrain(fixture, episode: 2)
        await fixture.send(ReviewFrames.delta(100))
        try await assertNoNewRequest(fixture, asked, "先不要")

        fixture.channel.push(#"{"type":"ping","t0":1}"#)
        try await eventually("页面的这一句处理了") { await fixture.session.pongsSent == 1 }
        try await assertNoNewRequest(fixture, asked, "没到点：页面说话也不带出去")

        fixture.clock.advance(seconds: 7)
        fixture.channel.push(#"{"type":"ping","t0":2}"#)
        try await eventually("到点之后页面一说话，欠着的那一次就带出去") {
            fixture.inputs.keyframeRequests == asked + 1
        }
    }

    /// 缓过来的那一刻手上这一帧就是关键帧：直接从它接上，不向内容源要（要了也是白要，手机还得为它重建一遍）。
    func testRecoveringRightOnAKeyframeAsksForNothing() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        try await congestThenDrain(fixture, episode: 1)
        let before = fixture.inputs.keyframeRequests
        let shown = fixture.channel.deliveredVideoKinds

        await fixture.send(ReviewFrames.key(100))
        await fixture.send(ReviewFrames.delta(100))
        try await fixture.settle()
        XCTAssertEqual(fixture.channel.deliveredVideoKinds, shown + ["key", "delta"])
        try await assertNoNewRequest(fixture, before, "手上就是关键帧，不要")

        // 这一回没为它要过，所以不占「十秒一次」：下一回缓过来还是当场要。
        fixture.clock.advance(seconds: 1)
        try await congestThenDrain(fixture, episode: 2)
        await fixture.send(ReviewFrames.delta(100))
        try await eventually("下一回缓过来当场要") { fixture.inputs.keyframeRequests == before + 1 }
    }

    /// 是声音那一帧让它缓过来的：照样当场为它要画面的关键帧（画面静着的时候可能只有声音在来）。
    func testRecoveringOnASoundFrameStillAsksAtOnce() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        try await congestThenDrain(fixture, episode: 1)
        let before = fixture.inputs.keyframeRequests

        let sound = AudioFrame(
            encoding: .pcm, payload: Data(repeating: 0, count: 64), ptsNanos: 0, sampleRate: 48_000,
            channels: 2)
        await fixture.send(.audio(sound))
        try await eventually("声音帧让它缓过来，也要") { fixture.inputs.keyframeRequests == before + 1 }
    }

    /// 停着等关键帧的那一段里没给它的画面，算进「因为它收不动而没给的」：给人看的实时数里这一段不能是 0。
    func testPicturesSkippedWhileWaitingCountAsNotGiven() async throws {
        let fixture = ViewerFixture()
        _ = try await firstEpisodeAsked(fixture)
        await fixture.send(ReviewFrames.key(100))

        fixture.clock.advance(seconds: 3)
        try await congestThenDrain(fixture, episode: 2)
        let heldBefore = await fixture.session.mediaHeldBack
        let droppedBefore = fixture.session.flow.picturesDropped

        for _ in 0..<5 { await fixture.send(ReviewFrames.delta(100)) }
        let held = await fixture.session.mediaHeldBack
        XCTAssertEqual(held - heldBefore, 5)
        XCTAssertEqual(fixture.session.flow.picturesDropped - droppedBefore, 5)

        // 接上之后照常给，不再算。
        await fixture.send(ReviewFrames.key(100))
        await fixture.send(ReviewFrames.delta(100))
        let after = await fixture.session.mediaHeldBack
        XCTAssertEqual(after - heldBefore, 5)
    }

    /// 新来的观众等头一个关键帧的那一段（它还一帧都没看过）不算「因为它收不动而没给的」。
    func testPicturesBeforeAJoiningViewersFirstKeyframeAreNotCounted() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        for _ in 0..<5 { await fixture.send(ReviewFrames.delta(100)) }
        let held = await fixture.session.mediaHeldBack
        XCTAssertEqual(held, 0)
        XCTAssertEqual(fixture.session.flow.picturesDropped, 0)
    }

    /// 它重新说「准备好了」（页面换了解码器）：之前欠着的那一次不带过来，按新来的接。
    func testANewReadyForgetsTheOwedRequest() async throws {
        let fixture = ViewerFixture()
        let asked = try await firstEpisodeAsked(fixture)

        fixture.clock.advance(seconds: 3)
        try await congestThenDrain(fixture, episode: 2)
        await fixture.send(ReviewFrames.delta(100))
        try await assertNoNewRequest(fixture, asked, "先不要")

        try await fixture.ready()  // 新来的：要一次（why=join）
        XCTAssertEqual(fixture.inputs.keyframeRequests, asked + 1)
        let heldBefore = await fixture.session.mediaHeldBack
        fixture.clock.advance(seconds: 30)
        await fixture.send(ReviewFrames.delta(100))
        try await assertNoNewRequest(fixture, asked + 1, "欠着的那一次已经作废，到点也不要")
        let held = await fixture.session.mediaHeldBack
        XCTAssertEqual(held, heldBefore, "它现在是新来的、在等头一个关键帧：这一段不算「因为它收不动而没给的」")
    }
}
