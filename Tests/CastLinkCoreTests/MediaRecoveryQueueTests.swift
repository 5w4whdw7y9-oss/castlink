import CastLinkPorts
import XCTest

@testable import CastLinkCore

/// `MediaRecoveryQueue` 纯内核：拉帧式背压 + 等关键帧恢复 + 可选时间超龄丢帧。
/// 规格：拉帧队列的深度维度，叠加 maximumFrameAge 的时间维度。
final class MediaRecoveryQueueTests: XCTestCase {
    private let key = Data([0x65])
    private let delta = Data([0x41])

    // MARK: - 深度维度（移植 PullQueue 既有规格）

    func testFIFOOrderAndEmpty() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 8)
        _ = q.enqueue(Data([1]), keyframe: true)
        _ = q.enqueue(Data([2]), keyframe: false)
        XCTAssertEqual(q.dequeue(), Data([1]))
        XCTAssertEqual(q.dequeue(), Data([2]))
        XCTAssertNil(q.dequeue(), "空队列返回 nil")
    }

    func testDepthOverflowWithDeltaClearsAndWaits() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 3)
        _ = q.enqueue(key, keyframe: true)
        _ = q.enqueue(delta, keyframe: false)
        _ = q.enqueue(delta, keyframe: false)
        // 第 4 帧触发溢出；它是增量帧 → 清空积压、进入等关键帧、提示请求关键帧。
        XCTAssertTrue(q.enqueue(delta, keyframe: false), "溢出进入等关键帧时应提示请求")
        XCTAssertEqual(q.depth, 0, "溢出应清空积压")
        XCTAssertTrue(q.isWaitingForKeyframe)
        // 等待期间增量帧被丢弃且不重复提示。
        XCTAssertFalse(q.enqueue(delta, keyframe: false), "等待中不重复提示")
        XCTAssertEqual(q.depth, 0)
        XCTAssertEqual(
            q.stats.skippedAwaitingKeyframe, 2, "触发清队的那一帧、等的时候又来的一帧：另记，不混在清队丢的里")
        XCTAssertEqual(q.stats.droppedByDepth, 3)
        // 关键帧恢复供帧。
        _ = q.enqueue(key, keyframe: true)
        XCTAssertFalse(q.isWaitingForKeyframe)
        XCTAssertEqual(q.depth, 1)
        XCTAssertEqual(q.dequeue(), key)
        XCTAssertGreaterThan(q.stats.keyframeRequests, 0)
        XCTAssertGreaterThan(q.stats.droppedByDepth, 0)
    }

    func testDepthOverflowWithKeyframeKeepsIt() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 2)
        _ = q.enqueue(delta, keyframe: false)
        _ = q.enqueue(delta, keyframe: false)
        // 溢出帧本身是关键帧 → 清空后直接以它重新开始，不进入等待。
        XCTAssertFalse(q.enqueue(key, keyframe: true))
        XCTAssertFalse(q.isWaitingForKeyframe)
        XCTAssertEqual(q.depth, 1)
        XCTAssertEqual(q.dequeue(), key)
    }

    // MARK: - 时间维度（maximumFrameAge，新增能力）

    func testAgeDisabledByDefaultNeverDrops() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 8)  // maximumFrameAge 默认 nil
        _ = q.enqueue(delta, keyframe: false, nowNanos: 0)
        // 即使时间推进很久，age 关闭时也不丢。
        XCTAssertEqual(q.dequeue(nowNanos: 10_000_000_000), delta)
        XCTAssertEqual(q.stats.droppedByAge, 0)
    }

    func testStaleDeltaAtHeadDroppedThenWaitForKeyframe() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 8, maximumFrameAge: .milliseconds(100))
        _ = q.enqueue(delta, keyframe: false, nowNanos: 0)  // 将在 t=200ms 时超龄
        _ = q.enqueue(delta, keyframe: false, nowNanos: 10_000_000)
        // t=200ms 出队：队头已超龄且为增量帧 → 丢弃积压、进入等关键帧、请求关键帧、本轮不供帧。
        XCTAssertNil(q.dequeue(nowNanos: 200_000_000))
        XCTAssertTrue(q.isWaitingForKeyframe)
        XCTAssertGreaterThan(q.stats.droppedByAge, 0)
        XCTAssertGreaterThan(q.stats.keyframeRequests, 0)
        // 关键帧到来后恢复。
        _ = q.enqueue(key, keyframe: true, nowNanos: 210_000_000)
        XCTAssertFalse(q.isWaitingForKeyframe)
        XCTAssertEqual(q.dequeue(nowNanos: 210_000_000), key)
    }

    func testKeyframeNotDroppedByAge() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 8, maximumFrameAge: .milliseconds(100))
        _ = q.enqueue(key, keyframe: true, nowNanos: 0)
        // 关键帧即便超龄也不丢——它是解码恢复点。
        XCTAssertEqual(q.dequeue(nowNanos: 5_000_000_000), key)
        XCTAssertEqual(q.stats.droppedByAge, 0)
        XCTAssertFalse(q.isWaitingForKeyframe)
    }

    func testFreshDeltaServedWhenWithinAge() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 8, maximumFrameAge: .milliseconds(100))
        _ = q.enqueue(delta, keyframe: false, nowNanos: 0)
        // 仍在时限内 → 正常供帧，不丢不等。
        XCTAssertEqual(q.dequeue(nowNanos: 50_000_000), delta)
        XCTAssertEqual(q.stats.droppedByAge, 0)
        XCTAssertFalse(q.isWaitingForKeyframe)
    }

    func testStaleDeltaBeforeFreshKeyframeServesKeyframe() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 8, maximumFrameAge: .milliseconds(100))
        _ = q.enqueue(delta, keyframe: false, nowNanos: 0)  // 超龄
        _ = q.enqueue(key, keyframe: true, nowNanos: 190_000_000)  // 新鲜关键帧
        // 出队时跳过超龄增量帧，直接供关键帧（无需等待）。
        XCTAssertEqual(q.dequeue(nowNanos: 200_000_000), key)
        XCTAssertGreaterThan(q.stats.droppedByAge, 0)
        XCTAssertFalse(q.isWaitingForKeyframe)
    }

    // MARK: - 从队里更新的关键帧接上（不必整队清、不必向源要关键帧）

    private func frame(_ tag: UInt8) -> Data { Data([tag]) }

    func testOverflowResumesFromTheNewestQueuedKeyframe() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 5)
        _ = q.enqueue(frame(1), keyframe: false)
        _ = q.enqueue(frame(2), keyframe: false)
        _ = q.enqueue(frame(3), keyframe: true)
        _ = q.enqueue(frame(4), keyframe: false)
        _ = q.enqueue(frame(5), keyframe: false)
        // 第 6 帧放不下：队里第 3 帧是关键帧，从它接上，只丢它前面的两帧。
        XCTAssertFalse(q.enqueue(frame(6), keyframe: false), "接得上就不用向源要关键帧")
        XCTAssertFalse(q.isWaitingForKeyframe)
        XCTAssertEqual(q.stats.droppedByDepth, 2)
        XCTAssertEqual(q.stats.resumedFromQueuedKeyframe, 1)
        XCTAssertEqual(q.stats.keyframeRequests, 0)
        XCTAssertEqual((0..<4).map { _ in q.dequeue() }, [frame(3), frame(4), frame(5), frame(6)])
        XCTAssertNil(q.dequeue())
    }

    func testOverflowPicksTheNewestOfSeveralKeyframes() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 5)
        for (tag, key) in [(1, true), (2, false), (3, true), (4, false), (5, true)] {
            _ = q.enqueue(frame(UInt8(tag)), keyframe: key)
        }
        XCTAssertFalse(q.enqueue(frame(6), keyframe: false))
        XCTAssertEqual(q.depth, 2, "从最新的关键帧（第 5 帧）接上，而不是第 3 帧")
        XCTAssertEqual(q.dequeue(), frame(5))
        XCTAssertEqual(q.dequeue(), frame(6))
    }

    func testStaleHeadSkipsToTheNewestKeyframeEvenPastAnOlderKeyframe() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 8, maximumFrameAge: .milliseconds(100))
        _ = q.enqueue(frame(0), keyframe: true, nowNanos: 0)  // 关键帧，但已经很旧
        _ = q.enqueue(frame(1), keyframe: false, nowNanos: 1_000_000)
        _ = q.enqueue(frame(2), keyframe: true, nowNanos: 190_000_000)  // 更新的关键帧
        _ = q.enqueue(frame(3), keyframe: false, nowNanos: 195_000_000)
        // 队头超龄：不发那个旧关键帧（它只会占着链路送一幅过时的画面），直接从更新的关键帧接上。
        XCTAssertEqual(q.dequeue(nowNanos: 200_000_000), frame(2))
        XCTAssertEqual(q.dequeue(nowNanos: 200_000_000), frame(3))
        XCTAssertEqual(q.stats.droppedByAge, 2)
        XCTAssertEqual(q.stats.resumedFromQueuedKeyframe, 1)
        XCTAssertEqual(q.stats.keyframeRequests, 0)
        XCTAssertFalse(q.isWaitingForKeyframe)
    }

    /// 旧关键帧是队里唯一的关键帧时照发；它后面超龄的增量帧在下一轮按老规矩清掉。
    func testStaleKeyframeIsServedWhenItIsTheOnlyOneThenStaleDeltasAreCleared() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 8, maximumFrameAge: .milliseconds(100))
        _ = q.enqueue(frame(0), keyframe: true, nowNanos: 0)
        _ = q.enqueue(frame(1), keyframe: false, nowNanos: 0)
        _ = q.enqueue(frame(2), keyframe: false, nowNanos: 0)
        XCTAssertEqual(q.dequeue(nowNanos: 500_000_000), frame(0), "唯一能解的起点，再旧也发")
        XCTAssertEqual(q.stats.resumedFromQueuedKeyframe, 0, "队头自己就是那个关键帧，谈不上接上")
        XCTAssertNil(q.dequeue(nowNanos: 500_000_000), "后面的增量帧超龄、又没有关键帧可接：清掉")
        XCTAssertTrue(q.isWaitingForKeyframe)
        XCTAssertEqual(q.stats.droppedByAge, 2)
        XCTAssertEqual(q.stats.keyframeRequests, 1)
    }

    // MARK: - 字节上限

    func testByteCapClearsWhenThereIsNoKeyframeToResumeFrom() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 100, maxBytes: 1000)
        XCTAssertFalse(q.enqueue(frame(1), keyframe: true, bytes: 400))
        XCTAssertFalse(q.enqueue(frame(2), keyframe: false, bytes: 300))
        XCTAssertFalse(q.enqueue(frame(3), keyframe: false, bytes: 300))
        XCTAssertEqual(q.queuedBytes, 1000, "正好到上限不算超")
        XCTAssertTrue(q.enqueue(frame(4), keyframe: false, bytes: 1), "超了，队里唯一的关键帧在队头：整队清、要关键帧")
        XCTAssertEqual(q.depth, 0)
        XCTAssertEqual(q.queuedBytes, 0)
        XCTAssertTrue(q.isWaitingForKeyframe)
        XCTAssertEqual(q.stats.droppedByBytes, 3)
        XCTAssertEqual(q.stats.droppedByDepth, 0)
        XCTAssertEqual(q.stats.keyframeRequests, 1)
        XCTAssertEqual(q.stats.resumedFromQueuedKeyframe, 0, "什么都没接上，不能记成接上了")
    }

    func testByteCapResumesFromAQueuedKeyframe() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 100, maxBytes: 1000)
        _ = q.enqueue(frame(1), keyframe: false, bytes: 400)
        _ = q.enqueue(frame(2), keyframe: true, bytes: 300)
        _ = q.enqueue(frame(3), keyframe: false, bytes: 200)
        XCTAssertFalse(q.enqueue(frame(4), keyframe: false, bytes: 200), "丢掉关键帧前面的 400 字节就放得下")
        XCTAssertEqual(q.queuedBytes, 700)
        XCTAssertEqual(q.stats.droppedByBytes, 1)
        XCTAssertEqual((0..<3).map { _ in q.dequeue() }, [frame(2), frame(3), frame(4)])
        XCTAssertEqual(q.queuedBytes, 0)
    }

    func testByteCapStillClearsWhenResumingDoesNotMakeRoom() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 100, maxBytes: 1000)
        _ = q.enqueue(frame(1), keyframe: false, bytes: 100)
        _ = q.enqueue(frame(2), keyframe: true, bytes: 800)
        _ = q.enqueue(frame(3), keyframe: false, bytes: 50)
        XCTAssertTrue(q.enqueue(frame(4), keyframe: false, bytes: 200), "从关键帧接上之后还是放不下：整队清")
        XCTAssertEqual(q.depth, 0)
        XCTAssertEqual(q.queuedBytes, 0)
        XCTAssertEqual(q.stats.droppedByBytes, 3)
        XCTAssertTrue(q.isWaitingForKeyframe)
    }

    func testByteCapKeyframeOverflowStartsOverFromIt() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 100, maxBytes: 1000)
        _ = q.enqueue(frame(1), keyframe: true, bytes: 600)
        _ = q.enqueue(frame(2), keyframe: false, bytes: 300)
        XCTAssertFalse(q.enqueue(frame(3), keyframe: true, bytes: 500))
        XCTAssertEqual(q.depth, 1)
        XCTAssertEqual(q.queuedBytes, 500)
        XCTAssertEqual(q.dequeue(), frame(3))
    }

    /// 比上限还大的一帧，队列空着的时候照收——否则它永远发不出去。
    func testASingleFrameLargerThanTheCapIsAcceptedIntoAnEmptyQueue() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 100, maxBytes: 100)
        XCTAssertFalse(q.enqueue(frame(1), keyframe: true, bytes: 5000))
        XCTAssertEqual(q.depth, 1)
        XCTAssertEqual(q.dequeue(), frame(1))
        XCTAssertEqual(q.queuedBytes, 0)
        // 增量帧也一样：队列空着就收，不能因为它自己超过上限就清队要关键帧。
        XCTAssertFalse(q.enqueue(frame(2), keyframe: false, bytes: 5000))
        XCTAssertFalse(q.isWaitingForKeyframe)
        XCTAssertEqual(q.stats.keyframeRequests, 0)
        XCTAssertEqual(q.dequeue(), frame(2))
    }

    func testFramesWithoutASizeNeverHitTheByteCap() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 50, maxBytes: 10)
        _ = q.enqueue(frame(0), keyframe: true)
        for tag in 1..<40 { XCTAssertFalse(q.enqueue(frame(UInt8(tag)), keyframe: false)) }
        XCTAssertEqual(q.depth, 40)
        XCTAssertEqual(q.stats.droppedByBytes, 0)
    }

    // MARK: - 等待时长

    func testDequeueTimedReportsHowLongTheFrameWaited() {
        var q = MediaRecoveryQueue<Data>(maxDepth: 8)
        _ = q.enqueue(frame(1), keyframe: true, bytes: 10, nowNanos: 10_000_000)
        _ = q.enqueue(frame(2), keyframe: false, bytes: 20, nowNanos: 30_000_000)
        let first = q.dequeueTimed(nowNanos: 35_000_000)
        XCTAssertEqual(first?.element, frame(1))
        XCTAssertEqual(first?.waitedNanos, 25_000_000)
        XCTAssertEqual(q.queuedBytes, 20)
        let second = q.dequeueTimed(nowNanos: 35_000_000)
        XCTAssertEqual(second?.waitedNanos, 5_000_000)
        XCTAssertNil(q.dequeueTimed(nowNanos: 40_000_000))
    }

    // MARK: - 无论怎么丢，出来的序列都解得出来

    /// 随机地入队（关键帧 / 增量帧、各种大小、时间往前走）与出队，三种上限随机组合。
    /// 出队的序列必须始终解得出来：增量帧只能紧跟在它的前一帧之后；跳过了帧，下一帧就必须是关键帧。
    /// 同时核对队列自己的账：帧数不超上限、字节数等于队里各帧之和、不超字节上限（只有一帧时除外）；
    /// 给过它的每一帧都有着落——出去了、还排着、清队丢了、等关键帧时扔了，四样加起来一帧不差。
    func testWhateverGetsDroppedTheOutputIsAlwaysDecodable() {
        struct Tagged: Equatable {
            let sequence: Int
            let keyframe: Bool
        }
        var generator = SeededGenerator()
        for round in 0..<300 {
            let maxDepth = Int.random(in: 1...12, using: &generator)
            let maxBytes: Int? =
                Bool.random(using: &generator) ? Int.random(in: 200...3000, using: &generator) : nil
            let maxAge: TimeSpan? =
                Bool.random(using: &generator)
                ? .milliseconds(Int64.random(in: 20...300, using: &generator)) : nil
            var q = MediaRecoveryQueue<Tagged>(
                maxDepth: maxDepth, maxBytes: maxBytes, maximumFrameAge: maxAge)
            var now: Int64 = 0
            var sequence = 0
            var sizes: [Int: Int] = [:]
            var lastOut: Int?
            var delivered = 0
            var requests = 0
            var owedKeyframe = true  // 第一帧出关键帧
            let what =
                "第 \(round) 轮（深度 \(maxDepth)，字节 \(maxBytes.map(String.init) ?? "不限")，时限 \(maxAge.map { "\($0.nanos / 1_000_000)ms" } ?? "不限")）"
            for _ in 0..<400 {
                now += Int64.random(in: 0...40_000_000, using: &generator)
                if Int.random(in: 0..<10, using: &generator) < 6 {
                    // 源：被要过关键帧就出关键帧，否则偶尔自己出一个。
                    let key = owedKeyframe || Int.random(in: 0..<12, using: &generator) == 0
                    owedKeyframe = false
                    let bytes =
                        key
                        ? Int.random(in: 200...900, using: &generator)
                        : Int.random(in: 10...200, using: &generator)
                    sizes[sequence] = bytes
                    if q.enqueue(
                        Tagged(sequence: sequence, keyframe: key), keyframe: key, bytes: bytes, nowNanos: now)
                    {
                        requests += 1
                        owedKeyframe = true
                    }
                    sequence += 1
                } else {
                    let before = q.stats.keyframeRequests
                    if let out = q.dequeueTimed(nowNanos: now) {
                        delivered += 1
                        XCTAssertGreaterThanOrEqual(out.waitedNanos, 0, what)
                        if !out.element.keyframe {
                            XCTAssertEqual(
                                lastOut, out.element.sequence - 1,
                                "\(what)：增量帧 \(out.element.sequence) 接不上前一帧")
                        }
                        if let lastOut { XCTAssertGreaterThan(out.element.sequence, lastOut, what) }
                        lastOut = out.element.sequence
                    } else if q.stats.keyframeRequests > before {
                        owedKeyframe = true  // 出队时因超龄清了队：也算向源要了关键帧
                    }
                }
                XCTAssertLessThanOrEqual(q.depth, maxDepth, what)
                if let maxBytes, q.depth > 1 { XCTAssertLessThanOrEqual(q.queuedBytes, maxBytes, what) }
                XCTAssertGreaterThanOrEqual(q.queuedBytes, 0, what)
                if q.depth == 0 { XCTAssertEqual(q.queuedBytes, 0, what) }
                let lost =
                    q.stats.droppedByDepth + q.stats.droppedByBytes + q.stats.droppedByAge
                    + q.stats.skippedAwaitingKeyframe
                XCTAssertEqual(sequence, delivered + q.depth + lost, "\(what)：有帧没有着落")
            }
            // 把剩下的全取出来：同样要解得出来，取完字节数归零。
            while let out = q.dequeueTimed(nowNanos: now) {
                if !out.element.keyframe { XCTAssertEqual(lastOut, out.element.sequence - 1, what) }
                lastOut = out.element.sequence
            }
            XCTAssertEqual(q.queuedBytes, 0, "\(what)：取空之后字节数应为 0")
            XCTAssertEqual(q.depth, 0, what)
            _ = (requests, sizes)
        }
    }
}
