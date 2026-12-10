import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkCore

/// 一条可以摆布的帧流：记下被要过几次帧。
private final class Frames: @unchecked Sendable {
    let stream: AsyncStream<MediaFrame>
    private let input: AsyncStream<MediaFrame>.Continuation
    private let lock = NSLock()
    private var emitted = 0

    init() {
        var made: AsyncStream<MediaFrame>.Continuation!
        stream = AsyncStream { made = $0 }
        input = made
    }

    /// 送出第 n 帧（时间戳就是序号）。不说的话只有第 0 帧是关键帧。
    func emit(keyframe: Bool? = nil) {
        let index = lock.withLock { () -> Int in
            defer { emitted += 1 }
            return emitted
        }
        input.yield(
            .video(
                VideoFrame(
                    codec: .h264, annexB: Data([0, 0, 0, 1, 0x41]), ptsNanos: Int64(index),
                    keyframe: keyframe ?? (index == 0))))
    }

    /// 送出一包声音，或者一条元数据。
    func send(_ frame: MediaFrame) { input.yield(frame) }

    func finish() { input.finish() }
}

private func sequence(_ step: FrameFeed.Step) -> Int? {
    if case .frame(.video(let video)) = step { return Int(video.ptsNanos) }
    return nil
}

private func describe(_ step: FrameFeed.Step) -> String {
    switch step {
    case .frame: return "frame(\(sequence(step) ?? -1))"
    case .interrupted(.sessionClosed): return "sessionClosed"
    case .interrupted(.linkLost): return "linkLost"
    case .interrupted(.suspended): return "suspended"
    case .finished: return "finished"
    }
}

/// 在后台等一步，供用例限时取结果。
private final class Pending: @unchecked Sendable {
    private let lock = NSLock()
    private var result: String?
    private var task: Task<Void, Never>?

    init(_ feed: FrameFeed, generation: Int) {
        task = Task { [weak self] in
            let step = await feed.next(generation: generation)
            self?.lock.withLock { self?.result = describe(step) }
        }
    }

    var value: String? { lock.withLock { result } }
    func cancel() { task?.cancel() }

    func take(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws -> String {
        try await waitUntil(what, timeoutSeconds: 5, file: file, line: line) { self.value != nil }
        return value ?? ""
    }
}

/// 发帧循环等的那个东西：「源来了一帧」与「这条会话该中断了」合在一起等。
final class FrameFeedTests: XCTestCase {
    func testFramesComeOutInOrder() async {
        let frames = Frames()
        let feed = FrameFeed(frames.stream)
        for _ in 0..<5 { frames.emit() }
        frames.finish()
        var seen: [String] = []
        for _ in 0..<6 { seen.append(describe(await feed.next(generation: 1))) }
        XCTAssertEqual(seen, ["frame(0)", "frame(1)", "frame(2)", "frame(3)", "frame(4)", "finished"])
        let after = describe(await feed.next(generation: 1))
        XCTAssertEqual(after, "finished", "源结束之后一直是结束")
    }

    /// 要一帧才向源取一帧：没人要的时候不从源里往外拿，源自己的背压才有用。
    func testTheSourceIsOnlyPulledWhenAFrameIsWanted() async throws {
        let pulls = Counter()
        let gate = Frames()
        var iterator = gate.stream.makeAsyncIterator()
        let source = AsyncStream<MediaFrame>(unfolding: {
            pulls.increment()
            return await iterator.next()
        })
        let feed = FrameFeed(source)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(pulls.value, 0, "还没人要帧")

        let first = Pending(feed, generation: 1)
        try await waitUntil("要第一帧时才去取") { pulls.value == 1 }
        gate.emit()
        let got = try await first.take("第一帧")
        XCTAssertEqual(got, "frame(0)")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(pulls.value, 1, "拿到之后不预先取下一帧")
    }

    func testAnInterruptionWakesTheWaiterAndTheFrameInFlightGoesToTheNextSession() async throws {
        let frames = Frames()
        let feed = FrameFeed(frames.stream)
        let waiting = Pending(feed, generation: 1)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(waiting.value)

        feed.interrupt(1, .sessionClosed)
        let woke = try await waiting.take("中断叫醒等待者")
        XCTAssertEqual(woke, "sessionClosed")

        // 那次取帧还在途：帧到了没人等，留着；下一条会话一来就拿到它，然后接着取。
        frames.emit()
        frames.emit()
        try await Task.sleep(nanoseconds: 20_000_000)
        // 已经中断的这一代再来要，拿到的还是中断：留着的那一帧不能交给一条已经断了的会话。
        let stillClosed = describe(await feed.next(generation: 1))
        XCTAssertEqual(stillClosed, "sessionClosed")
        let first = describe(await feed.next(generation: 2))
        let second = describe(await feed.next(generation: 2))
        XCTAssertEqual([first, second], ["frame(0)", "frame(1)"], "一帧不丢、不重、不乱")
    }

    /// 会话在发帧的途中断了（那时没人在等下一帧）：回头来要下一帧时立刻得知。
    func testAnInterruptionNotedWhileNobodyWaitsIsReportedOnTheNextCall() async {
        let frames = Frames()
        let feed = FrameFeed(frames.stream)
        frames.emit()
        feed.interrupt(1, .linkLost)
        let step = describe(await feed.next(generation: 1))
        XCTAssertEqual(step, "linkLost", "中断优先于现成的帧：会话没了，帧留给下一条")
        let again = describe(await feed.next(generation: 1))
        XCTAssertEqual(again, "linkLost", "这一代一直是中断")
        let next = describe(await feed.next(generation: 2))
        XCTAssertEqual(next, "frame(0)", "下一代不受影响，帧还在")
    }

    func testTheFirstReasonWinsWithinOneSession() async {
        let feed = FrameFeed(Frames().stream)
        feed.interrupt(3, .linkLost)
        feed.interrupt(3, .sessionClosed)
        let step = describe(await feed.next(generation: 3))
        XCTAssertEqual(step, "linkLost")
    }

    /// 上一条会话迟到的中断不能带走下一条，也不能把下一条已经记下的中断盖掉。
    func testALateInterruptionOfAnOlderSessionIsIgnored() async throws {
        let frames = Frames()
        let feed = FrameFeed(frames.stream)
        let waiting = Pending(feed, generation: 2)
        try await Task.sleep(nanoseconds: 20_000_000)
        feed.interrupt(1, .sessionClosed)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(waiting.value, "等的是第 2 代，第 1 代的中断叫不醒它")
        frames.emit()
        let got = try await waiting.take("照常拿到帧")
        XCTAssertEqual(got, "frame(0)")

        feed.interrupt(2, .linkLost)
        feed.interrupt(1, .sessionClosed)
        let step = describe(await feed.next(generation: 2))
        XCTAssertEqual(step, "linkLost", "第 2 代记下的中断还在")
    }

    func testCancellingTheWaiterEndsTheWaitAndLaterCallsDoNotTouchTheSource() async throws {
        let pulls = Counter()
        let source = AsyncStream<MediaFrame>(unfolding: {
            pulls.increment()
            // 最不配合的源：不出帧，也不响应取消。
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            return nil
        })
        let feed = FrameFeed(source)
        let waiting = Pending(feed, generation: 1)
        try await waitUntil("已经去取帧") { pulls.value == 1 }
        waiting.cancel()
        let ended = try await waiting.take("喊停后等待立刻结束，不管源")
        XCTAssertEqual(ended, "finished")

        // 喊停之后再来要：直接说结束，不再碰源。
        let again = Task { describe(await feed.next(generation: 1)) }
        again.cancel()
        let later = await again.value
        XCTAssertEqual(later, "finished")
        XCTAssertEqual(pulls.value, 1)
    }

    /// 喊停时正在途的那次取帧也一并取消：源的流随之收到「消费方走了」，不用等源自己结束才松手。
    func testCancellingTheWaiterAlsoCancelsThePullInFlight() async throws {
        let terminated = Counter()
        let source = AsyncStream<MediaFrame> { continuation in
            continuation.onTermination = { reason in
                if case .cancelled = reason { terminated.increment() }
            }
        }
        let feed = FrameFeed(source)
        let waiting = Pending(feed, generation: 1)
        try await Task.sleep(nanoseconds: 20_000_000)
        waiting.cancel()
        let ended = try await waiting.take("喊停后等待结束")
        XCTAssertEqual(ended, "finished")
        try await waitUntil("源的流得知消费方被取消", timeoutSeconds: 5) { terminated.value == 1 }
    }

    /// 编排器不是被喊停、而是自己退出（重连额度用尽）时：那时没有人在等下一帧，但上一次取帧可能还在途，
    /// 同样要取消掉——不能指望内容源的 `stop()` 一定会把流结束。
    func testClosingTheFeedCancelsAPullLeftInFlight() async throws {
        let terminated = Counter()
        let source = AsyncStream<MediaFrame> { continuation in
            continuation.onTermination = { reason in
                if case .cancelled = reason { terminated.increment() }
            }
        }
        let feed = FrameFeed(source)
        let waiting = Pending(feed, generation: 1)
        try await Task.sleep(nanoseconds: 20_000_000)
        feed.interrupt(1, .sessionClosed)
        let woke = try await waiting.take("会话断了，等待结束")
        XCTAssertEqual(woke, "sessionClosed")
        XCTAssertEqual(terminated.value, 0, "会话断了不取消取帧：源的流还要给下一条会话用")

        feed.close()
        try await waitUntil("源的流得知消费方走了", timeoutSeconds: 5) { terminated.value == 1 }
        let after = describe(await feed.next(generation: 2))
        XCTAssertEqual(after, "finished", "关了之后再来要的一律是结束")
    }

    /// 喊停发生在两次要帧之间（比如正卡在发送里）：回头要下一帧时直接结束，不去取帧。
    func testACallMadeAfterCancellationFinishesWithoutPulling() async throws {
        let pulls = Counter()
        let source = AsyncStream<MediaFrame>(unfolding: {
            pulls.increment()
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            return nil
        })
        let feed = FrameFeed(source)
        let task = Task { () -> String in
            // 等到自己被取消了再去要帧。
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
            return describe(await feed.next(generation: 1))
        }
        task.cancel()
        let finished = Outcome { await task.value }
        try await waitUntil("已被取消的任务来要帧：立刻结束", timeoutSeconds: 5) { finished.value != nil }
        XCTAssertEqual(finished.value, "finished")
        XCTAssertEqual(pulls.value, 0, "不去取帧")
    }

    // MARK: - 两条会话之间

    /// 一条数得出被取了几帧的流：`discardUntilNextSession()` 之后帧是在后台被取走的，用例靠它知道取到哪了。
    private func counted(_ frames: Frames) -> (AsyncStream<MediaFrame>, Counter) {
        let (source, taken, _) = countedWithAsks(frames)
        return (source, taken)
    }

    /// 同上，另数「来要过几次」。「第 n 帧交出去了」不等于「第 n 帧已经处理完了」：帧交到取帧的那一头手里，
    /// 它还要拿锁、看这会儿是丢还是留；它**回来要下一帧**的时候，上一帧才算处理完。丢着的时候要等「n 帧都
    /// 丢完了」，等的是「来要过 n + 1 次」。
    private func countedWithAsks(
        _ frames: Frames
    ) -> (AsyncStream<MediaFrame>, taken: Counter, asked: Counter) {
        let (taken, asked) = (Counter(), Counter())
        var iterator = frames.stream.makeAsyncIterator()
        let source = AsyncStream<MediaFrame>(unfolding: {
            asked.increment()
            let frame = await iterator.next()
            if frame != nil { taken.increment() }
            return frame
        })
        return (source, taken, asked)
    }

    private static let sound = MediaFrame.audio(
        AudioFrame(encoding: .pcm, payload: Data([1, 2]), ptsNanos: 0, sampleRate: 48000, channels: 2))

    /// 上一条会话没了、下一条还没建好的这一段，源交出来的画面和声音取出来就丢——不攒到下一条会话。
    /// 丢过画面帧的话，新会话从下一个关键帧接上：它前面的增量帧少了中间的，解不出来。
    func testBetweenSessionsPicturesAndSoundAreThrownAwayAsTheyCome() async throws {
        let frames = Frames()
        let (source, _, asked) = countedWithAsks(frames)
        let feed = FrameFeed(source)
        frames.emit()
        let first = describe(await feed.next(generation: 1))
        XCTAssertEqual(first, "frame(0)")
        feed.interrupt(1, .sessionClosed)

        feed.discardUntilNextSession()
        for _ in 0..<3 { frames.emit() }  // 1、2、3 号
        frames.send(Self.sound)
        // 0 号加这四件一共交出去 5 件；来要第 6 件的时候，这 5 件都处理完了（后四件丢了）。
        try await waitUntil("断着的时候出的都丢完了", timeoutSeconds: 5) { asked.value == 6 }

        feed.nextSessionIsReady()
        frames.emit()  // 4 号：增量帧，接不上
        frames.emit(keyframe: true)  // 5 号
        frames.emit()  // 6 号
        var seen: [String] = []
        for _ in 0..<3 {
            let step = await feed.next(generation: 2)
            guard case .frame(let frame) = step else { return XCTFail("要到的不是帧：\(describe(step))") }
            seen.append("\(describe(step)) \(feed.admits(frame) ? "发" : "不发")")
        }
        XCTAssertEqual(seen, ["frame(4) 不发", "frame(5) 发", "frame(6) 发"])
    }

    /// 断着的时候只来过声音、没来过画面：新会话的画面不用等关键帧，接着上一帧就能解。
    func testOnlySoundThrownAwayDoesNotMakeTheNextSessionWaitForAKeyframe() async throws {
        let frames = Frames()
        let (source, _, asked) = countedWithAsks(frames)
        let feed = FrameFeed(source)
        feed.discardUntilNextSession()
        for _ in 0..<4 { frames.send(Self.sound) }
        try await waitUntil("四包声音都丢完了", timeoutSeconds: 5) { asked.value == 5 }
        feed.nextSessionIsReady()

        frames.emit(keyframe: false)
        let step = await feed.next(generation: 1)
        guard case .frame(let frame) = step else { return XCTFail("要到的不是帧：\(describe(step))") }
        XCTAssertEqual(describe(step), "frame(0)")
        XCTAssertTrue(feed.admits(frame), "画面一帧没丢过，增量帧照发")
    }

    /// 上一条会话中断时已经取到手、还没领走的那一帧也不留：它和断着时出的那些一样是过时的。
    func testTheFrameTakenBeforeTheInterruptionIsNotKeptForTheNextSession() async throws {
        let frames = Frames()
        let (source, taken) = counted(frames)
        let feed = FrameFeed(source)
        let waiting = Pending(feed, generation: 1)
        try await Task.sleep(nanoseconds: 20_000_000)
        feed.interrupt(1, .sessionClosed)
        _ = try await waiting.take("中断叫醒等待者")
        frames.emit()  // 0 号：那次在途的取帧取到它，没人等，留在手里
        // 等到它确实落在手里：只等「源把帧交出去了」的话，下面两句有机会抢在它落下之前跑完，0 号就成了
        // 「新会话建好之后才到的一帧」，照规矩是要送的（负载高时这样红过一次）。
        try await waitUntil("在途的那次取帧取到了、帧留在手里", timeoutSeconds: 5) {
            taken.value == 1 && feed.holdsAFrame
        }

        feed.discardUntilNextSession()
        feed.nextSessionIsReady()
        frames.emit(keyframe: true)  // 1 号
        let next = describe(await feed.next(generation: 2))
        XCTAssertEqual(next, "frame(1)", "留在手里的 0 号不交给下一条会话")
    }

    /// 元数据不是过时就没用的东西：断着的时候来的，每一种留最新的一份，下一条会话先领到它们，再领新的帧。
    func testMetadataThatCameBetweenSessionsIsKeptTheLatestOfEachSort() async throws {
        let frames = Frames()
        let (source, taken) = counted(frames)
        let feed = FrameFeed(source)
        feed.discardUntilNextSession()
        frames.send(.meta(StreamMeta(.orientation(.portrait))))
        frames.send(.meta(StreamMeta(.formatChanged(width: 1280, height: 720, fps: 30))))
        frames.send(Self.sound)
        frames.send(.meta(StreamMeta(.orientation(.landscapeLeft))))
        try await waitUntil("都被取走了", timeoutSeconds: 5) { taken.value == 4 }
        feed.nextSessionIsReady()
        frames.emit(keyframe: true)

        var got: [MediaFrame] = []
        for _ in 0..<3 {
            if case .frame(let frame) = await feed.next(generation: 1) { got.append(frame) }
        }
        XCTAssertEqual(
            Array(got.prefix(2)),
            [
                .meta(StreamMeta(.formatChanged(width: 1280, height: 720, fps: 30))),
                .meta(StreamMeta(.orientation(.landscapeLeft))),
            ], "每一种只留最新的一份，按最后一次来的先后")
        if case .video? = got.last {} else { XCTFail("元数据之后是新的画面帧，实际 \(got)") }
    }

    /// 丢着的时候喊停：在途的取帧取消掉，之后来要的是结束；源在丢着的时候自己结束了，下一条会话得知的也是结束。
    func testStoppingOrTheSourceEndingWhileThrowingAwayEndsCleanly() async throws {
        let terminated = Counter()
        let endless = AsyncStream<MediaFrame> { continuation in
            continuation.onTermination = { reason in
                if case .cancelled = reason { terminated.increment() }
            }
        }
        let stopped = FrameFeed(endless)
        stopped.discardUntilNextSession()
        try await Task.sleep(nanoseconds: 20_000_000)
        stopped.close()
        try await waitUntil("源的流得知消费方走了", timeoutSeconds: 5) { terminated.value == 1 }
        let afterStop = describe(await stopped.next(generation: 1))
        XCTAssertEqual(afterStop, "finished")

        let frames = Frames()
        let ended = FrameFeed(frames.stream)
        ended.discardUntilNextSession()
        frames.emit()
        frames.finish()
        try await Task.sleep(nanoseconds: 20_000_000)
        ended.nextSessionIsReady()
        let afterEnd = describe(await ended.next(generation: 1))
        XCTAssertEqual(afterEnd, "finished")
    }

    /// 帧、中断、换代随机交错：每一帧恰好交给某一代一次，先后不乱。
    func testNoFrameIsLostOrRepeatedAcrossRandomInterruptions() async throws {
        for round in 0..<40 {
            let frames = Frames()
            let feed = FrameFeed(frames.stream)
            let total = 60
            let producer = Task {
                for index in 0..<total {
                    frames.emit()
                    if index % 5 == 0 { await Task.yield() }
                }
                frames.finish()
            }
            var received: [Int] = []
            var generation = 1
            let interrupter = Counter()
            // 什么时候来一次中断、是哪一种，按定种子的随机源来（中断和取帧撞在哪一刻仍由调度决定）。
            var generator = SeededGenerator()
            while true {
                // 不时地从旁边给当前这一代来一次中断。
                if Int.random(in: 0..<4, using: &generator) == 0 {
                    let target = generation
                    let reason: FrameFeed.Interruption =
                        Bool.random(using: &generator) ? .sessionClosed : .linkLost
                    Task.detached {
                        interrupter.increment()
                        feed.interrupt(target, reason)
                    }
                }
                let step = await feed.next(generation: generation)
                if let index = sequence(step) {
                    received.append(index)
                } else if case .interrupted = step {
                    generation += 1
                } else {
                    break
                }
            }
            await producer.value
            XCTAssertEqual(received, Array(0..<total), "第 \(round) 轮：换了 \(generation - 1) 代")
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// 在后台跑一段异步操作，供用例限时取结果。
private final class Outcome<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Value?

    init(_ body: @escaping @Sendable () async -> Value) {
        Task { [weak self] in
            let value = await body()
            self?.lock.withLock { self?.result = value }
        }
    }

    var value: Value? { lock.withLock { result } }
}
