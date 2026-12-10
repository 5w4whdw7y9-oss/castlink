import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 每观众独立发送队列（多观众互不拖累的基础件）。
final class BrowserOutboxTests: XCTestCase {
    private func text(_ string: String) -> BrowserMessage { .text(Data(string.utf8)) }
    private func media(_ size: Int, _ marker: UInt8 = 0) -> BrowserMessage {
        .binary(Data(repeating: marker, count: size))
    }

    /// 取下一条，限时：队列意外为空时 `next()` 会一直挂着，这里让测试干净地失败。
    private func take(
        _ outbox: BrowserOutbox, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> BrowserMessage? {
        let done = CompletionFlag()
        let taking = Task { () -> BrowserMessage? in
            let message = await outbox.next()
            done.set()
            return message
        }
        do {
            try await eventually("队列里应当有下一条消息", seconds: 5, file: file, line: line) { done.isSet }
        } catch {
            outbox.close()
            _ = await taking.value
            throw error
        }
        return await taking.value
    }

    func testMessagesComeOutInEnqueueOrder() async throws {
        let outbox = BrowserOutbox()
        for index in 0..<200 { outbox.enqueue(text("m\(index)"), droppable: index % 2 == 0) }
        for index in 0..<200 {
            let next = try await take(outbox)
            XCTAssertEqual(next, text("m\(index)"))
        }
    }

    func testPendingBytesCountQueuedPlusInFlight() async throws {
        let outbox = BrowserOutbox()
        outbox.enqueue(media(10), droppable: true)
        outbox.enqueue(media(5), droppable: true)
        XCTAssertEqual(outbox.pendingBytes, 15)

        _ = try await take(outbox)
        XCTAssertEqual(outbox.pendingBytes, 15, "取走的那一条还在等网络写完，仍算积压")
        XCTAssertEqual(outbox.completedSends, 0)

        _ = try await take(outbox)
        XCTAssertEqual(outbox.pendingBytes, 5, "取下一条 = 上一条发完了")
        XCTAssertEqual(outbox.completedSends, 1)
    }

    func testDropPendingMediaKeepsControlMessagesAndTheirOrder() async throws {
        let outbox = BrowserOutbox()
        outbox.enqueue(text("c1"), droppable: false)
        outbox.enqueue(media(100, 1), droppable: true)
        outbox.enqueue(media(200, 2), droppable: true)
        outbox.enqueue(text("c2"), droppable: false)
        XCTAssertEqual(outbox.queuedControlBytes, 4)

        XCTAssertEqual(outbox.dropPendingMedia(), 300)
        XCTAssertEqual(outbox.pendingBytes, 4)
        let first = try await take(outbox)
        let second = try await take(outbox)
        XCTAssertEqual(first, text("c1"))
        XCTAssertEqual(second, text("c2"))
        XCTAssertEqual(outbox.queuedControlBytes, 0)
    }

    func testDropDoesNotTouchTheMessageBeingSent() async throws {
        let outbox = BrowserOutbox()
        outbox.enqueue(media(100, 1), droppable: true)
        let inFlight = try await take(outbox)
        XCTAssertEqual(inFlight, media(100, 1))

        outbox.enqueue(media(50, 2), droppable: true)
        XCTAssertEqual(outbox.dropPendingMedia(), 50)
        XCTAssertEqual(outbox.pendingBytes, 100, "正在发的那条清不掉，仍计入积压")
    }

    func testCloseWakesParkedConsumerAndDiscardsEverything() async throws {
        let outbox = BrowserOutbox()
        let finished = CompletionFlag()
        let consumer = Task { () -> BrowserMessage? in
            let message = await outbox.next()
            finished.set()
            return message
        }
        try await Task.sleep(nanoseconds: 20_000_000)  // 让消费者先挂起在空队列上
        XCTAssertFalse(finished.isSet)

        outbox.close()
        try await eventually("关闭唤醒挂起的消费者") { finished.isSet }
        let result = await consumer.value
        XCTAssertNil(result)

        outbox.enqueue(media(10), droppable: true)
        XCTAssertEqual(outbox.pendingBytes, 0, "关闭后入队无效")
        let after = await outbox.next()
        XCTAssertNil(after)
    }

    /// 生产者与消费者并发跑：每条都按序取到，一条不丢——「发现队列空」与「挂起」之间没有丢唤醒的窗口。
    func testConcurrentProducerNeverLosesAWakeup() async throws {
        let outbox = BrowserOutbox()
        let count = 20_000
        let finished = CompletionFlag()
        let consumer = Task { () -> Int in
            defer { finished.set() }
            for index in 0..<count {
                guard let message = await outbox.next(), message == .text(Data("\(index)".utf8)) else {
                    return index
                }
            }
            return count
        }
        for index in 0..<count {
            outbox.enqueue(.text(Data("\(index)".utf8)), droppable: false)
            if index % 64 == 0 { await Task.yield() }
        }
        try await eventually("消费者取完全部消息") { finished.isSet }
        let inOrder = await consumer.value
        XCTAssertEqual(inOrder, count, "应按序取到全部 \(count) 条")
    }
}

/// 单个会话上的行为：收不动数据的观众不能拖住别人、断开补抬手、按实际编码告知。
final class BrowserViewerIsolationTests: XCTestCase {
    private typealias Session = BrowserReceiverSession

    /// 把通道堵住（对端一个字节都不收），再灌 2.4 MiB 画面。返回灌的过程中积压的最大值。
    /// 灌的动作放在独立任务里限时：`send` 若等网络，这里干净地失败而不是挂住。
    private func floodUntilCongested(
        _ fixture: ViewerFixture, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> Int {
        fixture.channel.block()
        let done = CompletionFlag()
        let sending = Task { () -> Int in
            var peak = 0
            await fixture.send(ReviewFrames.key(20_000))
            // 等首帧确实交给了网络（卡在堵住的通道上）再灌其余的，之后的断言才不取决于调度。
            while fixture.channel.parkedSends == 0, !Task.isCancelled { await Task.yield() }
            for _ in 0..<120 {
                await fixture.send(ReviewFrames.delta(20_000))
                peak = max(peak, fixture.session.pendingOutboundBytes)
            }
            done.set()
            return peak
        }
        do {
            try await eventually("对端不收数据时 send 也要立刻返回", seconds: 10, file: file, line: line) {
                done.isSet
            }
        } catch {
            sending.cancel()
            fixture.channel.unblock()
            _ = await sending.value
            throw error
        }
        let episodes = await fixture.session.congestionEpisodes
        XCTAssertEqual(episodes, 1, "应判一次拥塞", file: file, line: line)
        return await sending.value
    }

    // MARK: - 收不动数据的观众不能拖住别人

    func testSendNeverWaitsForAViewerThatStoppedReading() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        let peak = try await floodUntilCongested(fixture)

        XCTAssertLessThanOrEqual(peak, Session.congestionHighWater + 20_100, "积压有上限：约 1 MiB 加一帧")
        // 清掉了没发出的旧画面，只剩已经交给网络的那一帧。
        XCTAssertLessThan(fixture.session.pendingOutboundBytes, Session.congestionLowWater)
        XCTAssertGreaterThan(fixture.session.pendingOutboundBytes, 20_000)
        XCTAssertEqual(fixture.channel.deliveredVideoKinds, [], "对端一个字节都没收")

        fixture.channel.unblock()
        try await fixture.settle()
        XCTAssertEqual(fixture.channel.deliveredVideoKinds, ["key"], "只有在途的那一帧发了出去，旧画面不补发")
    }

    func testCongestedViewerResumesFromAKeyframeOnceItDrains() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        _ = try await floodUntilCongested(fixture)
        let requestsBefore = fixture.inputs.keyframeRequests

        // 对端还没收：继续丢，也不向内容源要关键帧（要来了也发不出去）。
        await fixture.send(ReviewFrames.key(100))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(fixture.inputs.keyframeRequests, requestsBefore)

        fixture.channel.unblock()
        try await fixture.settle()

        // 消化完了：先要关键帧；关键帧到来之前的差分帧不发（中间丢过帧，接不上）。
        await fixture.send(ReviewFrames.delta(100))
        try await eventually("恢复时向内容源要关键帧") { fixture.inputs.keyframeRequests == requestsBefore + 1 }
        await fixture.send(ReviewFrames.delta(100))
        await fixture.send(ReviewFrames.key(100))
        await fixture.send(ReviewFrames.delta(100))
        try await fixture.settle()

        XCTAssertEqual(fixture.channel.deliveredVideoKinds, ["key", "key", "delta"])
        XCTAssertEqual(fixture.inputs.keyframeRequests, requestsBefore + 1, "只要一次")
        let episodes = await fixture.session.congestionEpisodes
        XCTAssertEqual(episodes, 1)
    }

    func testControlMessagesAreNotDroppedWithStaleMedia() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        _ = try await floodUntilCongested(fixture)

        fixture.channel.push(#"{"type":"ping","t0":1}"#)
        try await eventually("ping 已处理") { await fixture.session.pongsSent == 1 }
        fixture.channel.unblock()
        try await fixture.settle()

        XCTAssertEqual(Array(fixture.channel.deliveredKinds.suffix(2)), ["key", "text:pong"])
    }

    func testMseInitSegmentSurvivesCongestionDrop() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready(decoder: "mse")
        _ = try await floodUntilCongested(fixture)  // format 在途；init 段与各片段在排队

        fixture.channel.unblock()
        try await fixture.settle()
        XCTAssertEqual(
            Array(fixture.channel.deliveredKinds.dropFirst()), ["text:format", "init"],
            "没发出的片段清掉了；format 与 init 段不可丢——没有它们，后面的片段浏览器解不了")

        await fixture.send(ReviewFrames.delta(100))  // 触发恢复：要关键帧，这一帧不发
        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()
        XCTAssertEqual(
            Array(fixture.channel.deliveredKinds.dropFirst()), ["text:format", "init", "fkey"],
            "参数集没变：不重发 init，直接从关键帧片段接上")
    }

    func testViewerThatStaysStuckIsDisconnected() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        _ = try await floodUntilCongested(fixture)

        fixture.clock.advance(seconds: 9)
        await fixture.send(ReviewFrames.delta(100))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(fixture.channel.closeCount, 0, "还没到 10 秒")

        fixture.clock.advance(seconds: 2)
        await fixture.send(ReviewFrames.delta(100))
        try await eventually("卡了 10 秒以上的观众被断开") { fixture.channel.closeCount >= 1 }
        try await eventually("会话随之结束") { fixture.inputs.finished }

        await fixture.send(ReviewFrames.key(100))
        XCTAssertEqual(fixture.session.pendingOutboundBytes, 0, "断开后不再积压")
    }

    func testViewerThatRecoversIsNotDisconnectedHoweverLongItTook() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        _ = try await floodUntilCongested(fixture)
        let requestsBefore = fixture.inputs.keyframeRequests

        fixture.clock.advance(seconds: 60)
        fixture.channel.unblock()  // 对端又开始收了
        try await fixture.settle()
        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()

        XCTAssertEqual(fixture.channel.closeCount, 0, "已经恢复的观众不该被踢")
        XCTAssertEqual(fixture.channel.deliveredVideoKinds, ["key", "key"])
        // 缓过来的那一刻手上这一帧就是关键帧：直接从它接上，不向内容源要。
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(fixture.inputs.keyframeRequests, requestsBefore)
    }

    func testViewerThatFloodsRequestsWithoutReadingRepliesIsDisconnected() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        fixture.channel.block()
        // 只发请求、不收回应：每个 ping 都要回一个不可丢的 pong，排队的回应不能无限涨。
        for index in 0..<12_000 { fixture.channel.push(#"{"type":"ping","t0":\#(index)}"#) }

        try await eventually("回应积压超限的观众被断开") { fixture.channel.closeCount >= 1 }
        XCTAssertEqual(fixture.session.pendingOutboundBytes, 0)
    }

    // MARK: - 断开补抬手

    func testHeldFingersAreReleasedWhenViewerDisconnects() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        fixture.channel.push(
            #"{"type":"touches","points":[{"id":7,"x":0.25,"y":0.5},{"id":9,"x":0.75,"y":0.5}]}"#)
        try await eventually("两指按下") { fixture.inputs.touches == ["began:0@0.25", "began:1@0.75"] }

        fixture.channel.hangUp()
        try await eventually("会话结束") { fixture.inputs.finished }
        XCTAssertEqual(
            fixture.inputs.touches, ["began:0@0.25", "began:1@0.75", "ended:0@0.25", "ended:1@0.75"],
            "连接没了，还按着的手指要替它抬起来，否则内容源那边一直按着")
    }

    // MARK: - 按实际编码告知

    func testWebCodecsViewerIsToldTheActualCodecOfTheStream() async throws {
        let fixture = ViewerFixture(negotiatedCodec: "h264")
        try await fixture.ready(h265: true)
        await fixture.send(ReviewFrames.h265(key: true))
        await fixture.send(ReviewFrames.h265(key: false))
        try await fixture.settle()

        var codecs = fixture.channel.deliveredTexts(ofType: "format").map { $0["codec"] as? String }
        XCTAssertEqual(codecs, ["h264", "hvc1"], "ready 时告知的是协商值；码流其实是 H.265，补发一条纠正")
        XCTAssertEqual(
            Array(fixture.channel.deliveredKinds.suffix(3)), ["text:format", "key", "delta"],
            "纠正必须排在那个关键帧之前")

        await fixture.send(ReviewFrames.key(100))  // 码流换回 H.264
        try await fixture.settle()
        codecs = fixture.channel.deliveredTexts(ofType: "format").map { $0["codec"] as? String }
        XCTAssertEqual(codecs, ["h264", "hvc1", "h264"])
    }

    func testViewerThatCannotDecodeH265GetsANoticeInsteadOfVideo() async throws {
        let fixture = ViewerFixture(negotiatedCodec: "h264")
        try await fixture.ready(h265: false)
        for index in 0..<30 { await fixture.send(ReviewFrames.h265(key: index % 10 == 0)) }
        try await fixture.settle()

        XCTAssertEqual(fixture.channel.deliveredVideoKinds, [], "解不了的编码不硬发")
        let notices = fixture.channel.deliveredTexts(ofType: "notice").map { $0["code"] as? String }
        XCTAssertEqual(notices, ["h265-unsupported"], "只提示一次")

        // 码流换成它能解的：重新告知格式，从关键帧起发。
        await fixture.send(ReviewFrames.delta(100))
        await fixture.send(ReviewFrames.key(100))
        await fixture.send(ReviewFrames.delta(100))
        try await fixture.settle()
        XCTAssertEqual(Array(fixture.channel.deliveredKinds.suffix(3)), ["text:format", "key", "delta"])
    }
}
