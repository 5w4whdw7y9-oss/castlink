import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 拉帧式视频通道 MediaChannel：信用流控 + 预取 + 超龄/溢出要关键帧 + 无帧保活。
final class MediaChannelTests: XCTestCase {
    private let key = Data([0x65])
    private let delta = Data([0x41])

    /// 记录每次 send 的传输；可卡住发送（模拟慢链路/满 socket）。
    private final class RecordingTransport: Transport, @unchecked Sendable {
        let incoming: AsyncStream<Data>
        private let lock = NSLock()
        private var frames: [Data] = []
        private var stalled: Bool
        private var parked: [CheckedContinuation<Void, Never>] = []
        private var active = 0
        private var peak = 0

        init(stalled: Bool = false) {
            self.stalled = stalled
            self.incoming = AsyncStream { _ in }
        }
        func send(_ data: Data) async throws {
            lock.withLock {
                active += 1
                peak = max(peak, active)
            }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let park = lock.withLock { () -> Bool in
                    if stalled { parked.append(c) }
                    return stalled
                }
                if !park { c.resume() }
            }
            lock.withLock {
                frames.append(data)
                active -= 1
            }
        }
        /// 此刻还没返回的 `send` 个数。
        var inFlight: Int { lock.withLock { active } }
        /// 同时在途的 `send` 个数的历史峰值。保序的前提是它恒为 1。
        var peakInFlight: Int { lock.withLock { peak } }
        func release() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                stalled = false
                defer { parked = [] }
                return parked
            }
            waiting.forEach { $0.resume() }
        }
        /// 从现在起卡住发送，直到 `release()`。
        func stall() { lock.withLock { stalled = true } }
        func close() async { release() }
        var sent: [Data] { lock.withLock { frames } }
    }

    /// 记下「跟不上」报了什么。
    private final class BehindBox: @unchecked Sendable {
        private let lock = NSLock()
        private var reports: [MediaChannel.FallingBehind] = []
        var sink: @Sendable (MediaChannel.FallingBehind) -> Void {
            { report in self.lock.withLock { self.reports.append(report) } }
        }
        var all: [MediaChannel.FallingBehind] { lock.withLock { reports } }
    }

    /// 「跟不上」报的那几项数（比出来的线索另有用例）。
    private struct Brief: Equatable {
        var cause: PaceEvidence.Verdict
        var takenPerSecond: Int
        var withinMillis: Int64
        var busyPercent: Int
    }

    private func brief(_ reports: [MediaChannel.FallingBehind]) -> [Brief] {
        reports.map {
            Brief(
                cause: $0.cause, takenPerSecond: $0.takenPerSecond, withinMillis: $0.withinMillis,
                busyPercent: $0.busyPercent)
        }
    }

    private final class KeyframeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var sink: @Sendable () -> Void { { self.lock.withLock { self.n += 1 } } }
        var count: Int { lock.withLock { n } }
    }

    /// 可编程单调钟（超龄逻辑用）。
    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        func set(_ nanos: Int64) { lock.withLock { value = nanos } }
        var now: @Sendable () -> Int64 { { self.lock.withLock { self.value } } }
    }

    private func eventually(
        timeoutSeconds: Double = 5, _ condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }

    /// 信用流控：发帧不超过「已收 0x72 数 + prefetch」。prefetch=0 时严格一拉一帧、按序。
    func testCreditGatesSendsInOrder() async throws {
        let transport = RecordingTransport()
        let key = key
        let delta = delta
        let framedKey = EasyConnFraming.pullFrame(key)
        let framedDelta = EasyConnFraming.pullFrame(delta)
        let channel = MediaChannel(prefetch: 0, holdNanos: 0)
        await channel.attach(transport, keyframeSink: {})
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.sent, [], "prefetch=0 且无 0x72：不应发")
        await channel.grantCredit()
        let first = await eventually { transport.sent == [framedKey] }
        XCTAssertTrue(first)
        await channel.grantCredit()
        let second = await eventually { transport.sent == [framedKey, framedDelta] }
        XCTAssertTrue(second, "按序")
        await channel.close()
    }

    /// 预取=1：帧可在 0x72 到达前就发（领先车机一帧），这正是省掉拉帧往返延迟的关键。
    func testPrefetchSendsOneFrameAhead() async throws {
        let transport = RecordingTransport()
        let key = key
        let delta = delta
        let framedKey = EasyConnFraming.pullFrame(key)
        let framedDelta = EasyConnFraming.pullFrame(delta)
        let channel = MediaChannel(prefetch: 1, holdNanos: 0)
        await channel.attach(transport, keyframeSink: {})
        await channel.enqueue(key, keyframe: true)
        let ahead = await eventually { transport.sent == [framedKey] }
        XCTAssertTrue(ahead, "prefetch 应领先发一帧")
        await channel.enqueue(delta, keyframe: false)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.sent, [framedKey], "超出 prefetch 的帧要等 0x72")
        await channel.grantCredit()
        let both = await eventually { transport.sent == [framedKey, framedDelta] }
        XCTAssertTrue(both)
        await channel.close()
    }

    /// 提前发出去的帧对应的拉帧请求不算「等过」：请求到的时候应答已经在路上了。
    /// 先到的请求等到帧来，等了多久照记。
    func testPullsAnsweredAheadOfTimeCountAsNotHavingWaited() async throws {
        let transport = RecordingTransport()
        let counters = PullCounters()
        let clock = FakeClock()
        let channel = MediaChannel(maxDepth: 8, prefetch: 1, holdNanos: 0, counters: counters)
        await channel.attach(transport, keyframeSink: {}, stamp: clock.now)
        // 没有请求在等：一帧提前发出去（预取 1），第二帧留在队里。
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        XCTAssertEqual(transport.sent.count, 1)
        XCTAssertEqual(counters.snapshot, SinkPullStats(), "还没有请求来过")
        // 第一个请求到了：它要的那一帧早发过了，没等；同时第二帧也提前发出去。
        clock.set(5_000_000)
        await channel.grantCredit()
        XCTAssertEqual(transport.sent.count, 2)
        XCTAssertEqual(counters.snapshot, SinkPullStats(pulls: 1, emptyPulls: 0, waitNanos: 0))
        // 第二个请求同理。第三个请求到的时候没有帧：等到 30 毫秒之后帧来了才答。
        await channel.grantCredit()
        clock.set(10_000_000)
        await channel.grantCredit()
        XCTAssertEqual(counters.snapshot, SinkPullStats(pulls: 2, emptyPulls: 0, waitNanos: 0))
        clock.set(40_000_000)
        await channel.enqueue(delta, keyframe: false)
        XCTAssertEqual(transport.sent.count, 3)
        XCTAssertEqual(counters.snapshot, SinkPullStats(pulls: 3, emptyPulls: 0, waitNanos: 30_000_000))
        // 这条连接没了：还在等的请求作废。换上新的一条之后，它不会被算成「等了很久才答」。
        await channel.grantCredit()
        await channel.detach()
        XCTAssertEqual(counters.snapshot.pulls, 3)
        clock.set(100_000_000)
        await channel.attach(RecordingTransport(), link: 1, keyframeSink: {}, stamp: clock.now)
        await channel.enqueue(key, keyframe: true)
        await channel.grantCredit()
        XCTAssertEqual(counters.snapshot, SinkPullStats(pulls: 4, emptyPulls: 0, waitNanos: 30_000_000))
        await channel.close()
    }

    /// 没送到车机的帧分开记：跳到队里更新的关键帧（画面没停）是一种，整队清空向源要关键帧（画面停了）
    /// 是另一种，等关键帧时扔掉的又是一笔。真车上要靠这几个数分清「车机一时慢了一下」和「车机长期跟不上」。
    func testFramesThatNeverReachTheCarAreCountedByHowTheyWereLost() async throws {
        let transport = RecordingTransport()
        let (counters, clock, asked) = (PullCounters(), FakeClock(), KeyframeBox())
        let channel = MediaChannel(
            maxDepth: 64, maximumFrameAge: .milliseconds(500), prefetch: 0, holdNanos: 0, now: clock.now,
            counters: counters)
        await channel.attach(transport, keyframeSink: asked.sink, stamp: clock.now)

        // 车机没来取：攒了一个关键帧、三个增量帧；0.3 秒时源自己又给了一个关键帧。
        await channel.enqueue(key, keyframe: true)
        for _ in 0..<3 { await channel.enqueue(delta, keyframe: false) }
        clock.set(300_000_000)
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        XCTAssertEqual(counters.lossesSnapshot, QueueLosses(), "只是排着，还没有丢")
        // 0.6 秒车机来取：队头滞留过了半秒，队里有更新的关键帧——从它接上，前面四帧不要了。
        clock.set(600_000_000)
        await channel.grantCredit()
        XCTAssertEqual(transport.sent, [EasyConnFraming.pullFrame(key)])
        XCTAssertEqual(counters.lossesSnapshot, QueueLosses(dropped: 4, jumps: 1, clears: 0, skipped: 0))
        XCTAssertEqual(asked.count, 0, "接上了队里的关键帧，不用向源要")

        // 又攒了两个增量帧，车机 1.2 秒才再来：队头又过了半秒，这回队里没有关键帧——整队清空，向源要。
        await channel.enqueue(delta, keyframe: false)
        clock.set(1_200_000_000)
        await channel.grantCredit()
        XCTAssertEqual(transport.sent.count, 1, "清空了，这一次没有帧可给")
        XCTAssertEqual(counters.lossesSnapshot, QueueLosses(dropped: 6, jumps: 1, clears: 1, skipped: 0))
        XCTAssertEqual(asked.count, 1)
        // 关键帧来之前到的两帧用不上：当场扔掉，另记一笔。这时没有在应答拉帧，数也要是最新的
        // （收场的总账读的就是它）。
        await channel.enqueue(delta, keyframe: false)
        await channel.enqueue(delta, keyframe: false)
        XCTAssertEqual(counters.lossesSnapshot, QueueLosses(dropped: 6, jumps: 1, clears: 1, skipped: 2))
        // 关键帧到了：照常送，几个数不再动。
        await channel.enqueue(key, keyframe: true)
        XCTAssertEqual(transport.sent.count, 2)
        XCTAssertEqual(counters.lossesSnapshot, QueueLosses(dropped: 6, jumps: 1, clears: 1, skipped: 2))
        await channel.close()
    }

    /// 车机完全不来取的时候丢的也要记得上：这时没有哪一次应答能把数带出去，收场的总账读的就是这里报的。
    func testLossesWhileTheCarIsNotPullingAtAllAreStillReported() async throws {
        let (counters, asked) = (PullCounters(), KeyframeBox())
        let channel = MediaChannel(maxDepth: 3, prefetch: 0, holdNanos: 0, counters: counters)
        await channel.attach(RecordingTransport(), keyframeSink: asked.sink)
        await channel.enqueue(key, keyframe: true)
        for _ in 0..<2 { await channel.enqueue(delta, keyframe: false) }
        XCTAssertEqual(counters.lossesSnapshot, QueueLosses())
        // 排满了又来一帧增量：整队三帧清掉，向源要关键帧；这一帧和随后一帧都用不上。
        for _ in 0..<2 { await channel.enqueue(delta, keyframe: false) }
        XCTAssertEqual(counters.lossesSnapshot, QueueLosses(dropped: 3, jumps: 0, clears: 1, skipped: 2))
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(counters.snapshot, SinkPullStats(), "车机一次都没来取过")
        await channel.close()
    }

    /// 溢出清队 → 回调要关键帧。
    func testOverflowRequestsKeyframe() async throws {
        let transport = RecordingTransport(stalled: true)
        let kf = KeyframeBox()
        let channel = MediaChannel(maxDepth: 3, prefetch: 0, holdNanos: 0)
        await channel.attach(transport, keyframeSink: kf.sink)
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        await channel.enqueue(delta, keyframe: false)
        await channel.enqueue(delta, keyframe: false)
        let requested = await eventually { kf.count >= 1 }
        XCTAssertTrue(requested, "溢出清队应回调要关键帧")
        transport.release()
        await channel.close()
    }

    /// 超龄丢弃 → 要关键帧：队头增量滞留超阈值，出队时跳到新关键帧。
    func testStaleDeltaRequestsKeyframe() async throws {
        let clock = FakeClock()
        let transport = RecordingTransport()
        let kf = KeyframeBox()
        let key = key
        let framedKey = EasyConnFraming.pullFrame(key)
        let channel = MediaChannel(
            maxDepth: 16, maximumFrameAge: .milliseconds(500), prefetch: 0, holdNanos: 0,
            now: clock.now)
        await channel.attach(transport, keyframeSink: kf.sink)
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        await channel.grantCredit()
        let sentKey = await eventually { transport.sent == [framedKey] }
        XCTAssertTrue(sentKey)
        clock.set(600_000_000)
        await channel.grantCredit()
        let requested = await eventually { kf.count >= 1 }
        XCTAssertTrue(requested, "超龄应要关键帧")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.sent, [framedKey], "超龄的增量不应被发出")
        await channel.close()
    }

    /// 上一关键帧缓存：只在协商尺寸一致时返回，尺寸变了必须丢（旧 SPS 过不了车机首帧校验）。
    func testKeyframeCacheMatchesOnlySameSize() {
        let cache = KeyframeCache()
        XCTAssertNil(cache.matching(width: 1904, height: 672), "空缓存返回 nil")
        let frame = Data([1, 2, 3])
        cache.store(frame, width: 1904, height: 672, at: 7_000_000_000)
        XCTAssertEqual(cache.matching(width: 1904, height: 672)?.frame, frame)
        XCTAssertEqual(cache.matching(width: 1904, height: 672)?.storedAt, 7_000_000_000, "连同是哪一刻记下的")
        XCTAssertNil(cache.matching(width: 2016, height: 752), "宽高都不符")
        XCTAssertNil(cache.matching(width: 1904, height: 756), "高不符")
    }

    /// 一次投屏开始时全部忘掉：上一次投屏留下的画面和参数集都不带进新的一次。
    func testKeyframeCacheForgetsEverythingWhenANewCastBegins() {
        let cache = KeyframeCache()
        cache.store(Data([1, 2, 3]), width: 1904, height: 672, at: 7_000_000_000)
        cache.parameterSets = EasyConnMirrorVideo.ParameterSets(
            sequence: [Data([0x67, 1])], picture: [Data([0x68, 2])])
        cache.forget()
        XCTAssertNil(cache.matching(width: 1904, height: 672))
        XCTAssertNil(cache.parameterSets)
        // 忘掉之后照常再记。
        cache.store(Data([4]), width: 1904, height: 672, at: 9_000_000_000)
        XCTAssertEqual(cache.matching(width: 1904, height: 672)?.frame, Data([4]))
    }

    /// 重连补帧：prime 把上一个关键帧立刻推给车机，随后进入等关键帧态——
    /// 增量被丢（引用了缺失参考帧），直到新关键帧才恢复。
    func testPrimeReplaysKeyframeThenGatesDeltasUntilNextKeyframe() async throws {
        let transport = RecordingTransport()
        let key = key
        let delta = delta
        let kf2 = Data([0x66])
        let framedKey = EasyConnFraming.pullFrame(key)
        let framedKf2 = EasyConnFraming.pullFrame(kf2)
        let channel = MediaChannel(prefetch: 0, holdNanos: 0)
        await channel.attach(transport, keyframeSink: {})

        await channel.prime(key)
        await channel.grantCredit()
        let primed = await eventually { transport.sent == [framedKey] }
        XCTAssertTrue(primed, "补发的关键帧应被推给车机")

        // 补帧后进入等关键帧态：增量被丢。
        await channel.enqueue(delta, keyframe: false)
        await channel.grantCredit()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.sent, [framedKey], "补帧后的增量应被丢（引用缺失参考帧）")

        // 新关键帧清除等待态、被发出。
        await channel.enqueue(kf2, keyframe: true)
        await channel.grantCredit()
        let got = await eventually { transport.sent == [framedKey, framedKf2] }
        XCTAssertTrue(got, "新关键帧应清除等待态并发出")
        await channel.close()
    }

    /// 接收端换了画面尺寸：队里按旧尺寸放行的帧全丢，一帧都不再上线；此后只收按新尺寸放行的，
    /// 并且从关键帧接上。
    func testDiscardQueuedDropsEverythingWaitingAndResumesFromAKeyframeOfTheNewFormat() async throws {
        let transport = RecordingTransport()
        let (key, delta) = (key, delta)
        let newKey = Data([0x66])
        let newDelta = Data([0x42])
        let channel = MediaChannel(prefetch: 0, holdNanos: 0)
        await channel.attach(transport, keyframeSink: {})
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        await channel.enqueue(delta, keyframe: false)

        await channel.discardQueued(startingFormatEpoch: 1)
        let depth = await channel.depth
        XCTAssertEqual(depth, 0)
        // 放行在换尺寸之前、入队在之后的那几帧（旧尺寸的增量帧、旧尺寸的关键帧）：不收。
        await channel.enqueue(delta, keyframe: false, formatEpoch: 0)
        await channel.enqueue(key, keyframe: true, formatEpoch: 0)
        // 新尺寸的增量帧先到：前面没有关键帧，解不了，不收。
        await channel.enqueue(newDelta, keyframe: false, formatEpoch: 1)
        await channel.enqueue(newKey, keyframe: true, formatEpoch: 1)
        await channel.enqueue(newDelta, keyframe: false, formatEpoch: 1)
        for _ in 0..<4 { await channel.grantCredit() }
        let framed = [EasyConnFraming.pullFrame(newKey), EasyConnFraming.pullFrame(newDelta)]
        let got = await eventually { transport.sent == framed }
        XCTAssertTrue(got, "上线的只有新尺寸的关键帧和它后面的帧，实际 \(transport.sent.map { Array($0) })")
        await channel.close()
    }

    /// 补帧也认尺寸：关键帧是按旧尺寸取出来的、交到这里时接收端已经换了尺寸——不补（车机拿新尺寸校验
    /// 首帧，旧尺寸的进去就一直黑着）。按现在的尺寸取出来的照补。
    func testPrimeIgnoresAKeyframeTakenBeforeTheFormatChanged() async throws {
        let transport = RecordingTransport()
        let key = key
        let newKey = Data([0x66])
        let channel = MediaChannel(prefetch: 0, holdNanos: 0)
        await channel.attach(transport, keyframeSink: {})
        await channel.discardQueued(startingFormatEpoch: 1)

        await channel.prime(key, formatEpoch: 0, onlyWhileWaiting: true)
        await channel.prime(key, formatEpoch: 0)
        let depth = await channel.depth
        XCTAssertEqual(depth, 0, "旧尺寸的关键帧没有进队")
        await channel.prime(newKey, formatEpoch: 1, onlyWhileWaiting: true)
        await channel.grantCredit()
        await channel.grantCredit()
        let got = await eventually { transport.sent == [EasyConnFraming.pullFrame(newKey)] }
        XCTAssertTrue(got, "上线的只有新尺寸的那个，实际 \(transport.sent.map { Array($0) })")
        await channel.close()
    }

    /// `onlyWhileWaiting`：通道在等关键帧时照补；已经有关键帧排进来了（不在等了）就不补，排着的那个照发、
    /// 后面的增量帧也照发。
    func testPrimeOnlyWhileWaitingSkipsOnceALiveKeyframeIsQueued() async throws {
        let transport = RecordingTransport()
        let (key, delta) = (key, delta)
        let live = Data([0x66])
        let channel = MediaChannel(prefetch: 0, holdNanos: 0)
        await channel.attach(transport, keyframeSink: {})
        // 换上新连接时的样子：放下旧的，通道在等关键帧。
        await channel.detach()
        await channel.attach(transport, link: 1, keyframeSink: {})
        await channel.enqueue(live, keyframe: true)
        await channel.prime(key, onlyWhileWaiting: true)
        await channel.enqueue(delta, keyframe: false)
        for _ in 0..<3 { await channel.grantCredit() }
        let framed = [EasyConnFraming.pullFrame(live), EasyConnFraming.pullFrame(delta)]
        let got = await eventually { transport.sent == framed }
        XCTAssertTrue(got, "补的那个没有排在新关键帧后面，实际 \(transport.sent.map { Array($0) })")

        // 还在等的时候照补。
        await channel.detach()
        await channel.attach(transport, link: 2, keyframeSink: {})
        await channel.prime(key, onlyWhileWaiting: true)
        await channel.grantCredit()
        let primed = await eventually { transport.sent == framed + [EasyConnFraming.pullFrame(key)] }
        XCTAssertTrue(primed, "通道在等关键帧时照补，实际 \(transport.sent.map { Array($0) })")
        await channel.close()
    }

    /// 正写到一半的那一帧收不回来，照旧写完；排在它后面的旧帧不再上线。
    func testDiscardQueuedLeavesTheFrameAlreadyOnTheWireAlone() async throws {
        let transport = RecordingTransport(stalled: true)
        let (key, delta) = (key, delta)
        let newKey = Data([0x66])
        let channel = MediaChannel(prefetch: 0, holdNanos: 0)
        await channel.attach(transport, keyframeSink: {})
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        // 推送会卡在第一帧的 send 上，放到别的任务里去。
        let granting = Task {
            await channel.grantCredit()
            await channel.grantCredit()
        }
        let writing = await eventually { transport.inFlight == 1 }
        XCTAssertTrue(writing, "第一帧正在写")

        await channel.discardQueued(startingFormatEpoch: 1)
        await channel.enqueue(newKey, keyframe: true, formatEpoch: 1)
        transport.release()
        await granting.value
        await channel.grantCredit()
        let framed = [EasyConnFraming.pullFrame(key), EasyConnFraming.pullFrame(newKey)]
        let got = await eventually { transport.sent == framed }
        XCTAssertTrue(got, "旧的增量帧没有上线，实际 \(transport.sent.map { Array($0) })")
        XCTAssertEqual(transport.peakInFlight, 1)
        await channel.close()
    }

    // 「前一帧的 send 没返回前不得发下一帧」由 MediaChannelOrderingTests 覆盖（独立写的那一条），这里不重复。

    /// 被取消的保活定时器不得发空帧。
    ///
    /// 车机在等帧时保活定时器是挂着的；帧一到就取消它。取消只是让定时器的 sleep 提前返回——
    /// 若醒来后不看是否被取消就照发空帧，车机会在保活远未到点时多收一个空帧并白白等待 30ms。
    /// 这里让信用在发完那一帧后仍有富余（拉了两次），空帧若被误发就一定会上线。
    func testCancelledLivenessTimerSendsNothing() async throws {
        let transport = RecordingTransport(stalled: true)
        let key = key
        let framedKey = EasyConnFraming.pullFrame(key)
        let channel = MediaChannel(prefetch: 0, holdNanos: 10_000_000_000)
        await channel.attach(transport, keyframeSink: {})

        await channel.grantCredit()  // 车机在等、无帧：起 10 秒保活定时器
        await channel.grantCredit()
        let sender = Task { await channel.enqueue(key, keyframe: true) }  // 帧到：取消定时器
        let parked = await eventually { transport.inFlight >= 1 }
        XCTAssertTrue(parked)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.peakInFlight, 1, "被取消的保活定时器不得另发一个空帧")

        transport.release()
        await sender.value
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.sent, [framedKey], "10 秒保活远未到点：只应有那一帧")
        await channel.close()
    }

    /// 保活空帧与真帧走同一条串行发送路径：真帧的 `send` 在途时保活到点，空帧排在它后面，不并发。
    func testLivenessEmptyFrameWaitsForTheSendInFlight() async throws {
        let transport = RecordingTransport(stalled: true)
        let key = key
        let framedKey = EasyConnFraming.pullFrame(key)
        let empty = EasyConnFraming.le(0)
        let channel = MediaChannel(prefetch: 0, holdNanos: 20_000_000)
        await channel.attach(transport, keyframeSink: {})

        // 画面先到（还没人要，在队里等着），车机再来要：交出去的这一下卡在 `send` 里。反过来——先来要、
        // 画面后到——保活那只真时间的钟从来要那一刻就走，画面晚到 20 毫秒，先上线的就成了空帧。
        await channel.enqueue(key, keyframe: true)
        let sender = Task { await channel.grantCredit() }
        let parked = await eventually { transport.inFlight >= 1 }
        XCTAssertTrue(parked)
        await channel.grantCredit()  // 车机又拉了一次：无帧可给，起 20ms 保活
        try? await Task.sleep(nanoseconds: 120_000_000)  // 保活到点，此时真帧的 send 仍在途
        XCTAssertEqual(transport.peakInFlight, 1, "空帧不得与在途的真帧并发发送")

        transport.release()
        await sender.value
        let ordered = await eventually { transport.sent == [framedKey, empty] }
        XCTAssertTrue(ordered, "真帧先、空帧后（各应答一次拉取），实际：\(transport.sent)")
        await channel.close()
    }

    /// 重连补帧的门控不留空档：补发的关键帧还卡在 `send` 里时到的增量帧同样要被丢
    /// （它引用的参考帧车机没有）。即「入队补帧」与「进入等关键帧态」之间不能隔着一次挂起。
    func testPrimeGatesDeltasThatArriveWhileItsKeyframeIsInFlight() async throws {
        let transport = RecordingTransport(stalled: true)
        let key = key
        let delta = delta
        let framedKey = EasyConnFraming.pullFrame(key)
        let channel = MediaChannel(prefetch: 1, holdNanos: 0)
        await channel.attach(transport, keyframeSink: {})

        let priming = Task { await channel.prime(key) }
        let parked = await eventually { transport.inFlight == 1 }
        XCTAssertTrue(parked, "补发的关键帧应被预取发出并卡在 send 里")
        let followers = Task {
            await channel.enqueue(delta, keyframe: false)
            await channel.grantCredit()
            await channel.grantCredit()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)

        transport.release()
        await priming.value
        await followers.value
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.sent, [framedKey], "补帧在途时到的增量不得跟在它后面发出去")
        await channel.close()
    }

    /// 视频口没了（车机应用退到后台）：放下这条连接，队里的帧和已经收到的拉帧请求都作废；
    /// 换上新的一条之后从关键帧接上——在那之前到的增量帧不发。
    func testDetachDropsTheQueueAndTheNextLinkStartsFromAKeyframe() async throws {
        let (old, fresh) = (RecordingTransport(), RecordingTransport())
        let key = key
        let delta = delta
        let framedKey = EasyConnFraming.pullFrame(key)
        let channel = MediaChannel(prefetch: 0, holdNanos: 0)
        await channel.attach(old, keyframeSink: {})
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        await channel.detach()
        let depth = await channel.depth
        XCTAssertEqual(depth, 0, "队里的帧不要了")
        // 放下之后到的帧不往旧连接上写；换上新的一条，先到的增量帧不发，关键帧才发。
        await channel.attach(fresh, link: 1, keyframeSink: {})
        await channel.grantCredit()
        await channel.grantCredit()
        await channel.enqueue(delta, keyframe: false)
        await channel.enqueue(key, keyframe: true)
        let sent = await eventually { fresh.sent == [framedKey] }
        XCTAssertTrue(sent, "新连接上先出去的是关键帧，实际 \(fresh.sent.count) 个包")
        XCTAssertEqual(old.sent, [], "旧连接上一个字节都没有再写")
        await channel.close()
    }

    /// 旧连接的读循环收尾得晚（车机切走又马上切回来）：那时已经换上新的一条了，「第 1 条没了」不能把
    /// 第 2 条放下。同一条、或者没说是第几条的，照常放下。
    func testALateDetachOfAnOlderLinkLeavesTheNewOneAttached() async throws {
        let (old, fresh) = (RecordingTransport(), RecordingTransport())
        let key = key
        let framedKey = EasyConnFraming.pullFrame(key)
        let channel = MediaChannel(prefetch: 0, holdNanos: 0)
        await channel.attach(old, link: 1, keyframeSink: {})
        await channel.attach(fresh, link: 2, keyframeSink: {})
        await channel.grantCredit()
        // 第 1 条的收尾这时才到。
        await channel.detach(link: 1)
        await channel.enqueue(key, keyframe: true)
        let sent = await eventually { fresh.sent == [framedKey] }
        XCTAssertTrue(sent, "新接上的那条照常发")

        // 第 2 条自己没了：放下，之后来的帧不再往它上面写。
        await channel.detach(link: 2)
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(fresh.sent, [framedKey], "放下之后没有再写")
        await channel.close()
    }

    /// 无帧保活：车机给了信用但持续无帧，挂满 holdNanos 后回一个空帧（4 字节 0），不把车机挂死。
    func testLivenessEmptyFrameOnStall() async throws {
        let transport = RecordingTransport()
        let empty = EasyConnFraming.le(0)
        let channel = MediaChannel(prefetch: 0, holdNanos: 20_000_000)
        await channel.attach(transport, keyframeSink: {})
        await channel.grantCredit()
        let got = await eventually { transport.sent == [empty] }
        XCTAssertTrue(got, "持续无帧应在挂满后回空帧")
        await channel.close()
    }

    // MARK: - 接连清队：跟不上

    /// 接收端接着取画面：关键帧接上之后一要一给，各隔 10 毫秒，一共来要 `times` 次。返回最后的时刻。
    private func keepTaking(
        _ times: Int, _ channel: MediaChannel, _ clock: FakeClock, from start: Int64
    ) async -> Int64 {
        var at = start
        await channel.enqueue(key, keyframe: true)
        for _ in 0..<times {
            at += 10_000_000
            clock.set(at)
            await channel.grantCredit()
            await channel.enqueue(delta, keyframe: false)
        }
        return at
    }

    /// 10 秒之内整队清空两次、之后接收端又接着取够了 60 幅，就报一次「跟不上」，带上两次之间车机每秒取走
    /// 几幅。之后再清不再报。这里的几幅一样大、写又没花时间：慢在哪一头比不出来，就照实说比不出来。
    func testTwoClearsCloseTogetherAreReportedOnce() async throws {
        let transport = RecordingTransport()
        let (clock, asked, behind) = (FakeClock(), KeyframeBox(), BehindBox())
        let channel = MediaChannel(
            maxDepth: 64, maximumFrameAge: .milliseconds(500), prefetch: 0, holdNanos: 0, now: clock.now,
            onFallingBehind: behind.sink)
        await channel.attach(transport, keyframeSink: asked.sink, stamp: clock.now)

        // 车机取走了关键帧，后面三幅排着；它 0.6 秒才再来取：队头等过了半秒，整队清空（第 1 次）。
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true)
        for _ in 0..<3 { await channel.enqueue(delta, keyframe: false) }
        clock.set(600_000_000)
        await channel.grantCredit()
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(behind.all, [], "清一次不算")

        // 关键帧到了、照发；之后三幅里车机取走两幅，剩下一幅排着。
        clock.set(700_000_000)
        await channel.enqueue(key, keyframe: true)
        for _ in 0..<3 { await channel.enqueue(delta, keyframe: false) }
        await channel.grantCredit()
        await channel.grantCredit()
        XCTAssertEqual(transport.sent.count, 4, "开头那一幅，加这一轮的关键帧和两幅")
        // 1.5 秒它才再来：排着的那一幅等了 0.8 秒，又清（第 2 次）——离上一次 0.9 秒。
        clock.set(1_500_000_000)
        await channel.grantCredit()
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(behind.all, [], "先不报：等它接着取够数")
        // 清完队它照样接着取：取够 60 幅，报。
        let later = await keepTaking(64, channel, clock, from: 1_500_000_000)
        XCTAssertEqual(
            brief(behind.all),
            [Brief(cause: .unclear, takenPerSecond: 3, withinMillis: 900, busyPercent: 0)],
            "两次之间取走 3 幅、隔 0.9 秒：每秒 3 幅；写没花时间")

        // 再来两轮：还是清，但这条会话里不再报。
        for round in 1...2 {
            clock.set(later + Int64(round) * 1_000_000_000)
            for _ in 0..<3 { await channel.enqueue(delta, keyframe: false) }
            clock.set(later + Int64(round) * 1_000_000_000 + 800_000_000)
            await channel.grantCredit()
            await channel.enqueue(key, keyframe: true)
        }
        XCTAssertEqual(asked.count, 4, "前提：又清了两次")
        _ = await keepTaking(64, channel, clock, from: later + 3_000_000_000)
        XCTAssertEqual(behind.all.count, 1)
        await channel.close()
    }

    /// 两次清队之后要等接收端接着取走 60 幅才报：第 59 幅还不报，第 60 幅报。
    func testFallingBehindIsReportedOnlyOnceTheReceiverHasKeptTaking() async throws {
        let transport = RecordingTransport()
        let (clock, asked, behind) = (FakeClock(), KeyframeBox(), BehindBox())
        let channel = MediaChannel(
            maxDepth: 64, maximumFrameAge: .milliseconds(500), prefetch: 0, holdNanos: 0, now: clock.now,
            onFallingBehind: behind.sink)
        await channel.attach(transport, keyframeSink: asked.sink, stamp: clock.now)
        // 两轮：关键帧发走、被取走，排着的一幅等过半秒被清。
        await channel.grantCredit()
        for round in 0..<2 {
            let base = Int64(round) * 1_000_000_000
            clock.set(base)
            await channel.enqueue(key, keyframe: true)
            clock.set(base + 100_000_000)
            await channel.grantCredit()
            await channel.enqueue(delta, keyframe: false)
            await channel.enqueue(delta, keyframe: false)
            clock.set(base + 800_000_000)
            await channel.grantCredit()
        }
        XCTAssertEqual(asked.count, 2, "前提：清了两次，相隔 1 秒")
        XCTAssertEqual(behind.all, [])

        // 关键帧接上（答的是它刚才来要的那一下）。之后它每来要一次，就是取走了一幅。
        var at: Int64 = 1_800_000_000
        await channel.enqueue(key, keyframe: true)
        for taken in 1...60 {
            at += 10_000_000
            clock.set(at)
            await channel.grantCredit()
            await channel.enqueue(delta, keyframe: false)
            XCTAssertEqual(
                behind.all.count, taken == 60 ? 1 : 0, "取走第 \(taken) 幅")
        }
        await channel.close()
    }

    /// 连接没了（人走远了、车机关了）：排着的画面接连被清，可是两次清队之间接收端一幅都没取——这不是
    /// 「跟不上现在的帧率」，不报；之后就算又连上、取了很多幅，也不拿这两次去报。
    ///
    /// 一次实车记录里正是这样收场的（Wi‑Fi 没了、4 秒里车机一幅没取、清队两次），早先的版本
    /// 把它报成了「跟不上」。
    func testALinkThatDiedIsNotFallingBehind() async throws {
        let transport = RecordingTransport()
        let (clock, asked, behind) = (FakeClock(), KeyframeBox(), BehindBox())
        let channel = MediaChannel(
            maxDepth: 3, maximumFrameAge: .milliseconds(500), prefetch: 0, holdNanos: 0, now: clock.now,
            onFallingBehind: behind.sink)
        await channel.attach(transport, keyframeSink: asked.sink, stamp: clock.now)
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true)
        // 车机不来取了。排满 3 幅又来一幅，清（第 1 次）；4 秒后关键帧来了又排满，再清（第 2 次）。
        clock.set(100_000_000)
        for _ in 0..<4 { await channel.enqueue(delta, keyframe: false) }
        clock.set(4_100_000_000)
        await channel.enqueue(key, keyframe: true)
        for _ in 0..<3 { await channel.enqueue(delta, keyframe: false) }
        XCTAssertEqual(asked.count, 2, "前提：清了两次，相隔 4 秒，其间一幅没取")
        // 它又活了，接着取了很多幅：不报。
        _ = await keepTaking(100, channel, clock, from: 5_000_000_000)
        XCTAssertEqual(behind.all, [])
        await channel.close()
    }

    /// 写真的卡住了（系统的发送缓冲都满了，两次清队之间一半以上的时间花在写上）：不用再比，就是链路带不走。
    func testTwoClearsCloseTogetherWithSlowWritesReportASlowLink() async throws {
        let transport = RecordingTransport(stalled: true)
        let (clock, asked, behind) = (FakeClock(), KeyframeBox(), BehindBox())
        let channel = MediaChannel(
            maxDepth: 64, maximumFrameAge: .milliseconds(500), prefetch: 0, holdNanos: 0, now: clock.now,
            onFallingBehind: behind.sink)
        await channel.attach(transport, keyframeSink: asked.sink, stamp: clock.now)

        // 第一幅写了 0.7 秒才写完，这期间后面两幅排着。（起这一轮推送的那次入队要等它写完才返回，另起任务。）
        await channel.grantCredit()
        let (key, delta) = (key, delta)
        let first = Task { await channel.enqueue(key, keyframe: true) }
        let writing = await eventually { transport.inFlight == 1 }
        XCTAssertTrue(writing)
        clock.set(50_000_000)
        for _ in 0..<2 { await channel.enqueue(delta, keyframe: false) }
        clock.set(700_000_000)
        transport.release()
        await first.value
        XCTAssertEqual(transport.sent.count, 1)
        transport.stall()
        // 车机来取：排着的等了 0.65 秒，整队清空（第 1 次）。
        await channel.grantCredit()
        XCTAssertEqual(asked.count, 1)

        // 关键帧到了，又写了 0.8 秒；这期间后面一幅排着。
        let second = Task { await channel.enqueue(key, keyframe: true) }
        let writingAgain = await eventually { transport.inFlight == 1 }
        XCTAssertTrue(writingAgain)
        clock.set(750_000_000)
        await channel.enqueue(delta, keyframe: false)
        clock.set(1_500_000_000)
        transport.release()
        await second.value
        XCTAssertEqual(transport.sent.count, 2)
        await channel.grantCredit()
        XCTAssertEqual(asked.count, 2)
        _ = await keepTaking(64, channel, clock, from: 1_500_000_000)
        XCTAssertEqual(
            brief(behind.all),
            [Brief(cause: .link, takenPerSecond: 1, withinMillis: 800, busyPercent: 100)],
            "两次之间 0.8 秒全花在写那一幅上")
        await channel.close()
    }

    /// 清队发生在一下写正卡着的时候（队排满了被清）：卡着的这一下也算「时间花在写上」——等它写完才算的话，
    /// 这两次清队之间写只占了四分之一，认不出是链路带不走。
    func testAWriteStillInFlightCountsAsTimeSpentWriting() async throws {
        let transport = RecordingTransport(stalled: true)
        let (clock, asked, behind) = (FakeClock(), KeyframeBox(), BehindBox())
        let channel = MediaChannel(
            maxDepth: 3, prefetch: 0, holdNanos: 0, now: clock.now, onFallingBehind: behind.sink)
        await channel.attach(transport, keyframeSink: asked.sink, stamp: clock.now)

        // 第一幅从第 0 秒起写不出去。
        await channel.grantCredit()
        let (key, delta) = (key, delta)
        let first = Task { await channel.enqueue(key, keyframe: true) }
        let parked = await eventually { transport.inFlight == 1 }
        XCTAssertTrue(parked)
        // 0.1 秒：后面排满三幅又来一幅，整队清空（第 1 次）。
        clock.set(100_000_000)
        for _ in 0..<4 { await channel.enqueue(delta, keyframe: false) }
        XCTAssertEqual(asked.count, 1)
        // 0.2 秒：第一幅总算写出去了，车机取走它、来要下一幅。
        clock.set(200_000_000)
        transport.release()
        await first.value
        transport.stall()
        await channel.grantCredit()
        // 0.25 秒：关键帧来了，又写不出去；0.5 秒：后面又排满，再清（第 2 次）。这一下写还卡着。
        clock.set(250_000_000)
        let second = Task { await channel.enqueue(key, keyframe: true) }
        let parkedAgain = await eventually { transport.inFlight == 1 }
        XCTAssertTrue(parkedAgain)
        clock.set(500_000_000)
        for _ in 0..<4 { await channel.enqueue(delta, keyframe: false) }
        XCTAssertEqual(asked.count, 2)
        transport.release()
        await second.value

        _ = await keepTaking(64, channel, clock, from: 500_000_000)
        // 两次清队隔 0.4 秒：第一幅写完的那 0.1 秒，加上第二幅卡着的 0.25 秒，写占了 87%。
        XCTAssertEqual(
            brief(behind.all), [Brief(cause: .link, takenPerSecond: 3, withinMillis: 400, busyPercent: 87)])
        await channel.close()
    }

    /// 两次清队隔得比 10 秒久：各是各的卡了一下，不算跟不上。
    func testTwoClearsFarApartAreNotFallingBehind() async throws {
        let transport = RecordingTransport()
        let (clock, asked, behind) = (FakeClock(), KeyframeBox(), BehindBox())
        let channel = MediaChannel(
            maxDepth: 64, maximumFrameAge: .milliseconds(500), prefetch: 0, holdNanos: 0, now: clock.now,
            onFallingBehind: behind.sink)
        await channel.attach(transport, keyframeSink: asked.sink, stamp: clock.now)
        // 第 1 次：车机取走关键帧，后面一幅排到 0.6 秒它才来取。
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        clock.set(600_000_000)
        await channel.grantCredit()
        // 第 2 次：10.7 秒时关键帧接上（答的是它上一次来取的那一下），后面一幅又排到 11.3 秒。
        clock.set(10_700_000_000)
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        clock.set(11_300_000_000)
        await channel.grantCredit()
        XCTAssertEqual(asked.count, 2, "前提：清了两次（第 0.6 秒、第 11.3 秒）")
        XCTAssertEqual(behind.all, [])
        await channel.close()
    }

    // MARK: - 给界面看的实时数

    /// 这条会话累计发了几幅、没送到几幅、整队清空过几次，和队里最旧的一帧已经等了多久：读的人不进视频
    /// 通道（它可能正挂在一下写上），数是通道每动一下队列就报到计数那边去的。
    func testTheLiveNumbersFollowTheQueue() async throws {
        let transport = RecordingTransport()
        let (clock, counters) = (FakeClock(), PullCounters())
        let channel = MediaChannel(
            maxDepth: 64, maximumFrameAge: .milliseconds(500), prefetch: 0, holdNanos: 0, now: clock.now,
            counters: counters)
        await channel.attach(transport, keyframeSink: {}, stamp: clock.now)
        XCTAssertEqual(counters.live(at: 0), PullCounters.Live())

        // 车机要了一幅，关键帧来了当场发走：队里是空的，没有积压。
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true)
        XCTAssertEqual(counters.live(at: 50_000_000), PullCounters.Live(picturesSent: 1))

        // 第 0.1 秒排上两幅；到第 0.35 秒，最旧的那一幅等了 250 毫秒。
        clock.set(100_000_000)
        await channel.enqueue(delta, keyframe: false)
        clock.set(200_000_000)
        await channel.enqueue(delta, keyframe: false)
        XCTAssertEqual(
            counters.live(at: 350_000_000), PullCounters.Live(picturesSent: 1, backlogMillis: 250))

        // 第 0.4 秒车机取走一幅：队头换成第 0.2 秒排上的那一幅。
        clock.set(400_000_000)
        await channel.grantCredit()
        XCTAssertEqual(
            counters.live(at: 450_000_000), PullCounters.Live(picturesSent: 2, backlogMillis: 250))

        // 第 0.8 秒它才再来：排着的那一幅等过了半秒，整队清空——没送到的 1 幅、清了 1 次，队空了。
        clock.set(800_000_000)
        await channel.grantCredit()
        XCTAssertEqual(
            counters.live(at: 900_000_000), PullCounters.Live(picturesSent: 2, notDelivered: 1, clears: 1))
        // 等关键帧的时候到了一幅增量帧，用不上、当场扔了：也算没送到。
        await channel.enqueue(delta, keyframe: false)
        XCTAssertEqual(
            counters.live(at: 900_000_000), PullCounters.Live(picturesSent: 2, notDelivered: 2, clears: 1))

        // 关键帧接上（答的是它刚才来要的那一下），又排上一幅；视频口没了，排着的不算积压了。
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        XCTAssertEqual(counters.live(at: 1_000_000_000).backlogMillis, 200)
        XCTAssertEqual(counters.live(at: 1_000_000_000).picturesSent, 3)
        await channel.detach()
        XCTAssertEqual(counters.live(at: 1_000_000_000).backlogMillis, 0)
        // 钟比入队的时刻还早（不该有，防一手）：积压算 0，不出负数。
        counters.queueHead(2_000_000_000)
        XCTAssertEqual(counters.live(at: 1_000_000_000).backlogMillis, 0)
        await channel.close()
    }

    // MARK: - 会话收尾之后

    /// 会话收尾（`close`）之后这条通道什么都不再往线上写：再接上一条连接不作数，入队、补帧、拉帧请求都不
    /// 作数。收尾和「车机新连上一条视频口」前后脚时，那条新连接已经交出去留着晚点关（留着的不许写），
    /// 晚到的 `attach` 要是还认，下一帧就写到它上面去了。
    func testNothingIsWrittenOnceTheChannelIsClosedEvenIfAConnectionIsAttachedLater() async throws {
        let (before, after) = (RecordingTransport(), RecordingTransport())
        let channel = MediaChannel(prefetch: 1, holdNanos: 0)
        await channel.attach(before, keyframeSink: {})
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true)
        XCTAssertEqual(before.sent.count, 1, "前提：收尾之前照常发")

        await channel.close()
        let asked = KeyframeBox()
        await channel.attach(after, link: 1, keyframeSink: asked.sink)
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true)
        await channel.enqueue(delta, keyframe: false)
        let primed = await channel.prime(key)
        XCTAssertFalse(primed, "补帧不作数")
        await channel.grantCredit()
        XCTAssertEqual(after.sent, [], "收尾之后接上的连接上一个字节都没写")
        XCTAssertEqual(before.sent.count, 1, "之前那条上也没有再写")
        XCTAssertEqual(asked.count, 0, "也不向源要关键帧")
    }

    // MARK: - 卡了几下、卡在哪一头

    /// 车机取一幅花了多久，是从它能动手（这一幅交到它手上、它也要过了）到它回头来要下一幅；这边没有画面
    /// 让它干等的那一段不算它的。内容源相邻两幅隔了多久，按交到这条通道的时刻算。
    func testTheChannelTellsSlowTakesFromPausesInTheSource() async throws {
        let transport = RecordingTransport()
        let (clock, counters) = (FakeClock(), PullCounters())
        let channel = MediaChannel(
            maxDepth: 64, prefetch: 0, holdNanos: 0, now: clock.now, counters: counters)
        await channel.attach(transport, keyframeSink: {}, stamp: clock.now)

        // 车机第 0 秒来要，这边第 0.3 秒才有画面：等的这 0.3 秒是内容源的，不算车机慢。
        await channel.grantCredit()
        clock.set(300_000_000)
        await channel.enqueue(key, keyframe: true)
        // 它 20 毫秒后回头来要：不算卡。
        clock.set(320_000_000)
        await channel.grantCredit()
        XCTAssertEqual(counters.hitchesSnapshot, PullCounters.Hitches(), "头一幅之前没有上一幅，不算顿")

        // 内容源隔了 40 毫秒交来下一幅（正常节拍）；车机这一幅花了 0.26 秒才回头：卡了一下。
        clock.set(340_000_000)
        await channel.enqueue(delta, keyframe: false)
        clock.set(600_000_000)
        await channel.grantCredit()
        XCTAssertEqual(counters.hitchesSnapshot, PullCounters.Hitches(slow: 1, slowestNanos: 260_000_000))

        // 内容源隔了 0.5 秒才交来下一幅：顿了一下。车机 10 毫秒取走，不算卡。
        clock.set(840_000_000)
        await channel.enqueue(delta, keyframe: false)
        clock.set(850_000_000)
        await channel.grantCredit()
        XCTAssertEqual(
            counters.hitchesSnapshot,
            PullCounters.Hitches(
                slow: 1, slowestNanos: 260_000_000, pauses: 1, longestPauseNanos: 500_000_000))

        // 画面停了 3 秒再动：不算顿。
        clock.set(3_840_000_000)
        await channel.enqueue(delta, keyframe: false)
        XCTAssertEqual(counters.hitchesSnapshot.pauses, 1)
        await channel.close()
    }

    /// 视频口没了半秒又接上（车机不声不响地把画面的口重建一遍，或者司机切走一下就回来）：这半秒里画面
    /// 不往通道里交，接上之后的头一幅离上一幅隔了半秒——不是内容源顿了，不算。之后内容源真隔了 0.3 秒的照算。
    /// 这是在「一次投屏投很久」的场景里查出来的：每重建一次画面的口，记录里就多一次「手机出画面顿了」。
    func testTheGapAcrossALostVideoConnectionIsNotAPauseInTheSource() async throws {
        let (clock, counters) = (FakeClock(), PullCounters())
        let channel = MediaChannel(
            maxDepth: 64, prefetch: 1, holdNanos: 0, now: clock.now, counters: counters)
        await channel.attach(RecordingTransport(), keyframeSink: {}, stamp: clock.now)
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true)
        clock.set(50_000_000)
        await channel.enqueue(delta, keyframe: false)

        await channel.detach()
        clock.set(600_000_000)
        await channel.attach(RecordingTransport(), link: 1, keyframeSink: {}, stamp: clock.now)
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true)
        XCTAssertEqual(counters.hitchesSnapshot, PullCounters.Hitches(), "接上之后的头一幅不算顿")

        clock.set(900_000_000)
        await channel.enqueue(delta, keyframe: false)
        XCTAssertEqual(
            counters.hitchesSnapshot, PullCounters.Hitches(pauses: 1, longestPauseNanos: 300_000_000))
        await channel.close()
    }

    private func stalls(_ notes: RecordingNotes) -> [String] {
        notes.notes(about: "easyconn.video.stall").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// 画面交到车机手上，它隔了 1.2 秒才回头来要下一幅：这一段画面是停着的，它回头的那一刻记一笔停了多久。
    /// 再交一幅，它一直没回头、2 秒后视频口没了：也记一笔，标明没等到它恢复。之后会话收尾不重记。
    func testTheChannelNotesHowLongThePictureStoodStillWhetherOrNotTheCarCameBack() async throws {
        let (clock, counters, notes) = (FakeClock(), PullCounters(), RecordingNotes())
        counters.reportProgress(now: clock.now, to: notes)
        let channel = MediaChannel(
            maxDepth: 64, prefetch: 0, holdNanos: 0, now: clock.now, counters: counters)
        await channel.attach(RecordingTransport(), keyframeSink: {}, stamp: clock.now)

        // 第 0 秒车机来要、关键帧交出去；它 20 毫秒取走，回头来要：不记。
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true)
        clock.set(20_000_000)
        await channel.grantCredit()
        // 第 0.1 秒交出去下一幅；它第 1.3 秒才回头：停了 1.2 秒。
        clock.set(100_000_000)
        await channel.enqueue(delta, keyframe: false)
        clock.set(1_300_000_000)
        await channel.grantCredit()
        XCTAssertEqual(stalls(notes), ["n=1 ms=1200 recovered=true"])

        // 第 1.4 秒又交出去一幅；它没再回头，第 3.4 秒视频口没了。
        clock.set(1_400_000_000)
        await channel.enqueue(delta, keyframe: false)
        clock.set(3_400_000_000)
        await channel.detach()
        XCTAssertEqual(stalls(notes), ["n=1 ms=1200 recovered=true", "n=2 ms=2000 recovered=false"])

        clock.set(9_000_000_000)
        await channel.detach()
        await channel.close()
        XCTAssertEqual(stalls(notes).count, 2, "同一段不重记")
    }

    /// 会话收尾的那一刻交出去的一幅已经等了 1.5 秒没有回音（链路卡着的时候用户点了停止）：记一笔，收尾调两遍
    /// 也只记一笔。提前发出去、这条连接上车机一次都没来要过的，从交出去的那一刻算。
    func testAPictureStillWaitingWhenTheSessionEndsIsNotedOnce() async throws {
        let (clock, counters, notes) = (FakeClock(), PullCounters(), RecordingNotes())
        counters.reportProgress(now: clock.now, to: notes)
        let channel = MediaChannel(
            maxDepth: 64, prefetch: 1, holdNanos: 0, now: clock.now, counters: counters)
        await channel.attach(RecordingTransport(), keyframeSink: {}, stamp: clock.now)
        clock.set(500_000_000)
        await channel.enqueue(key, keyframe: true)
        clock.set(2_000_000_000)
        await channel.close()
        await channel.close()
        XCTAssertEqual(stalls(notes), ["n=1 ms=1500 recovered=false"])
    }

    /// 这几条用例开场都是「车机头一次来要，拿到的是画面」。写成先来要、再交画面的话，「挂满回空帧」那只
    /// 真时间的钟（这里 2 毫秒）从来要那一刻就走：用例的下一步晚到 2 毫秒，头一次拿到的就成了空帧，画面
    /// 变成提前发的，后面整段是另一个场面（挤着跑时红过：多出一笔「卡住 5 秒」——那个场面里画面真的在途
    /// 5 秒）。所以先交画面（提前发出去），再让车机来要：这中间没有哪只钟在走。
    private static let answeredWithThePicture = "前提：车机头一次来要，拿到的是画面，不是空帧"

    /// 画面停着（一来一回的是空帧）的时候视频口没了、车机取得快的时候视频口没了（它切到别的界面）：都不是
    /// 画面卡住，不记。
    func testALostVideoConnectionWithNothingOverdueIsNotAStall() async throws {
        let transport = RecordingTransport()
        let (clock, counters, notes) = (FakeClock(), PullCounters(), RecordingNotes())
        counters.reportProgress(now: clock.now, to: notes)
        let empty = EasyConnFraming.le(0)
        let channel = MediaChannel(
            maxDepth: 64, prefetch: 1, holdNanos: 2_000_000, now: clock.now, counters: counters)
        await channel.attach(transport, keyframeSink: {}, stamp: clock.now)
        // 画面先交、车机后来要（见 `answeredWithThePicture`）。
        await channel.enqueue(key, keyframe: true)
        await channel.grantCredit()
        XCTAssertEqual(transport.sent, [EasyConnFraming.pullFrame(key)], Self.answeredWithThePicture)
        clock.set(16_000_000)
        await channel.grantCredit()
        let held = await eventually { transport.sent.filter { $0 == empty }.count == 1 }
        XCTAssertTrue(held, "画面停住之后回了空帧")
        // 空帧交出去 5 秒没有回音，视频口没了：在途的是空帧，不是画面。
        clock.set(5_016_000_000)
        await channel.detach()

        // 接上新的一条；画面交出去 0.9 秒、它还没回头，视频口又没了：不到 1 秒。
        let second = RecordingTransport()
        await channel.attach(second, link: 1, keyframeSink: {}, stamp: clock.now)
        await channel.enqueue(key, keyframe: true)
        await channel.grantCredit()
        XCTAssertEqual(second.sent, [EasyConnFraming.pullFrame(key)], Self.answeredWithThePicture)
        clock.set(5_916_000_000)
        await channel.detach()
        XCTAssertEqual(stalls(notes), [])
        await channel.close()
    }

    /// 画面停着的时候（车机来要、这边没有新画面，挂满之后回一个空帧，它歇一下再来要，如此往复）两样数都
    /// 不涨：空帧不是画面，它隔多久才回头不算车机卡；画面停了 1 秒以上再动不算内容源顿。用户看着一幅不动的
    /// 画面时，这一笔记录不该说有人卡了。
    func testAStillPictureIsNeitherASlowTakeNorAPause() async throws {
        let transport = RecordingTransport()
        let (clock, counters) = (FakeClock(), PullCounters())
        let empty = EasyConnFraming.le(0)
        let channel = MediaChannel(
            maxDepth: 64, prefetch: 1, holdNanos: 2_000_000, now: clock.now, counters: counters)
        await channel.attach(transport, keyframeSink: {}, stamp: clock.now)

        // 关键帧发了，车机 16 毫秒取走、回头来要；之后画面停住：挂满之后回了一个空帧。
        // 画面先交、车机后来要（见 `answeredWithThePicture`）。
        await channel.enqueue(key, keyframe: true)
        await channel.grantCredit()
        XCTAssertEqual(transport.sent, [EasyConnFraming.pullFrame(key)], Self.answeredWithThePicture)
        clock.set(16_000_000)
        await channel.grantCredit()
        let first = await eventually { transport.sent.filter { $0 == empty }.count == 1 }
        XCTAssertTrue(first, "画面停住之后回了空帧")
        // 它隔了很久才又来要（中间的往复略去）：上一个是空帧，不算它卡。又回一个空帧。
        clock.set(2_000_000_000)
        await channel.grantCredit()
        let second = await eventually { transport.sent.filter { $0 == empty }.count == 2 }
        XCTAssertTrue(second)

        // 画面停了 3 秒再动：不算顿。新的这一幅它 16 毫秒取走。
        clock.set(3_000_000_000)
        await channel.enqueue(delta, keyframe: false)
        clock.set(3_010_000_000)
        await channel.grantCredit()
        clock.set(3_026_000_000)
        await channel.grantCredit()

        XCTAssertEqual(counters.hitchesSnapshot, PullCounters.Hitches())
        let took = await channel.recentTurnarounds.map(\.nanos)
        XCTAssertEqual(took, [16_000_000, 16_000_000], "两幅画面各 16 毫秒；空帧不在里面")
        await channel.close()
    }

    // MARK: - 车机隔多久回头来要下一幅

    private func frame(_ bytes: Int, key: Bool = false) -> Data {
        var data = Data(count: bytes)
        data[0] = key ? 0x65 : 0x41
        return data
    }

    private func turnaround(
        atMillis: Int64, bytes: Int, key: Bool = false, millis: Int64
    ) -> PictureTurnaround {
        PictureTurnaround(at: atMillis * 1_000_000, bytes: bytes, keyframe: key, nanos: millis * 1_000_000)
    }

    /// 我们提前发出去的画面（车机还没来要就在路上了）：车机用它花的时间从它上一次来要算起——那一刻它才
    /// 用完前一幅。一条连接上头一次来要不对应哪一幅。
    func testAPictureSentAheadIsTimedFromTheCarsPreviousRequest() async throws {
        let transport = RecordingTransport()
        let clock = FakeClock()
        let channel = MediaChannel(maxDepth: 64, prefetch: 4, holdNanos: 0, now: clock.now)
        await channel.attach(transport, keyframeSink: {}, stamp: clock.now)
        await channel.enqueue(frame(3000, key: true), keyframe: true)
        await channel.enqueue(frame(700), keyframe: false)
        await channel.enqueue(frame(900), keyframe: false)
        XCTAssertEqual(transport.sent.count, 3, "前提：三幅都提前发出去了")

        clock.set(10_000_000)
        await channel.grantCredit()
        var recent = await channel.recentTurnarounds
        XCTAssertEqual(recent, [], "头一次来要：它还什么都没用完")
        clock.set(40_000_000)
        await channel.grantCredit()
        clock.set(100_000_000)
        await channel.grantCredit()
        recent = await channel.recentTurnarounds
        XCTAssertEqual(
            recent,
            [
                turnaround(atMillis: 40, bytes: 3000, key: true, millis: 30),
                turnaround(atMillis: 100, bytes: 700, millis: 60),
            ])
        await channel.close()
    }

    /// 车机空等着我们的那一幅（它来要的时候我们没有）：从我们把这一幅交出去算起，不把我们让它等的那一段
    /// 算成它慢。
    func testAPictureTheCarWasWaitingForIsTimedFromWhenWeHandedItOver() async throws {
        let transport = RecordingTransport()
        let clock = FakeClock()
        let channel = MediaChannel(maxDepth: 64, prefetch: 4, holdNanos: 0, now: clock.now)
        await channel.attach(transport, keyframeSink: {}, stamp: clock.now)
        await channel.grantCredit()
        clock.set(50_000_000)
        await channel.enqueue(frame(3000, key: true), keyframe: true)
        clock.set(80_000_000)
        await channel.grantCredit()
        let recent = await channel.recentTurnarounds
        XCTAssertEqual(recent, [turnaround(atMillis: 80, bytes: 3000, key: true, millis: 30)])
        await channel.close()
    }

    /// 空帧不是画面，不记；但它在路上占一个位置：车机下一次来要，用完的是它，不是排在它后面的那幅画面。
    func testAnEmptyFrameIsNotCountedButTakesItsPlaceInLine() async throws {
        let transport = RecordingTransport()
        let clock = FakeClock()
        let channel = MediaChannel(maxDepth: 64, prefetch: 4, holdNanos: 1_000_000, now: clock.now)
        await channel.attach(transport, keyframeSink: {}, stamp: clock.now)
        await channel.grantCredit()
        let held = await eventually { transport.sent.count == 1 }
        XCTAssertTrue(held, "前提：没有画面，回了一个空帧")
        // 空帧还在路上，画面来了，提前发出去。
        clock.set(10_000_000)
        await channel.enqueue(frame(3000, key: true), keyframe: true)
        XCTAssertEqual(transport.sent.count, 2, "前提：这一幅提前发出去了")
        clock.set(30_000_000)
        await channel.grantCredit()
        var recent = await channel.recentTurnarounds
        XCTAssertEqual(recent, [], "它这一次用完的是空帧")
        clock.set(70_000_000)
        await channel.grantCredit()
        recent = await channel.recentTurnarounds
        XCTAssertEqual(recent, [turnaround(atMillis: 70, bytes: 3000, key: true, millis: 40)])
        await channel.close()
    }

    /// 换了一条视频连接：上一条上交出去没回音的那一幅不会再有回音，新连接上头一次来要也不对应哪一幅
    /// （哪怕新连接上已经提前发了一幅）。
    func testPicturesLeftOnAnOldConnectionAreForgotten() async throws {
        let transport = RecordingTransport()
        let clock = FakeClock()
        let channel = MediaChannel(maxDepth: 64, prefetch: 4, holdNanos: 0, now: clock.now)
        await channel.attach(transport, keyframeSink: {}, stamp: clock.now)
        clock.set(30_000_000)
        await channel.grantCredit()
        clock.set(40_000_000)
        await channel.enqueue(frame(3000, key: true), keyframe: true)
        XCTAssertEqual(transport.sent.count, 1, "前提：这一幅在旧连接上发出去了")

        await channel.detach()
        let next = RecordingTransport()
        await channel.attach(next, link: 1, keyframeSink: {}, stamp: clock.now)
        clock.set(50_000_000)
        await channel.enqueue(frame(5000, key: true), keyframe: true)
        XCTAssertEqual(next.sent.count, 1, "前提：新连接上提前发了一幅")
        clock.set(100_000_000)
        await channel.grantCredit()
        var recent = await channel.recentTurnarounds
        XCTAssertEqual(recent, [], "新连接上头一次来要：它还什么都没用完")
        clock.set(130_000_000)
        await channel.grantCredit()
        recent = await channel.recentTurnarounds
        XCTAssertEqual(
            recent, [turnaround(atMillis: 130, bytes: 5000, key: true, millis: 30)],
            "用完的是新连接上那一幅，从它头一次来要算起")
        await channel.close()
    }

    /// 留着比的只有最近 128 幅，更早的挤掉。
    func testOnlyTheMostRecentPicturesAreKept() async throws {
        let transport = RecordingTransport()
        let clock = FakeClock()
        let channel = MediaChannel(maxDepth: 64, prefetch: 0, holdNanos: 0, now: clock.now)
        await channel.attach(transport, keyframeSink: {}, stamp: clock.now)
        await channel.grantCredit()
        for index in 1...140 {
            await channel.enqueue(frame(1000 + index, key: index == 1), keyframe: index == 1)
            clock.set(Int64(index) * 10_000_000)
            await channel.grantCredit()
        }
        let recent = await channel.recentTurnarounds
        XCTAssertEqual(recent.count, PaceEvidence.kept)
        XCTAssertEqual(recent.first, turnaround(atMillis: 130, bytes: 1013, millis: 10))
        XCTAssertEqual(recent.last, turnaround(atMillis: 1400, bytes: 1140, millis: 10))
        await channel.close()
    }

    /// 照模型走一遍，返回报上来的「跟不上」：内容源每秒出 60 幅（被要了关键帧，下一幅就是 60 KB 的关键帧；
    /// 增量帧 5–20 KB 有大有小），**写立刻返回**（真 TCP 上系统的发送缓冲把写都吸走了），车机一个一个地用，
    /// 用完一个来要下一个。`cost` 是车机从能动手到用完一幅花多久——链路窄时是这一幅的字节过那条窄路的时间，
    /// 车机慢时是它解一幅的时间。
    private func play(seconds: Int64, cost: (_ bytes: Int) -> Int64) async -> [MediaChannel.FallingBehind] {
        let transport = RecordingTransport()
        let (clock, asked, behind) = (FakeClock(), KeyframeBox(), BehindBox())
        let channel = MediaChannel(
            maxDepth: 64, maximumFrameAge: .milliseconds(500), prefetch: 4, holdNanos: 0, now: clock.now,
            onFallingBehind: behind.sink)
        await channel.attach(transport, keyframeSink: asked.sink, stamp: clock.now)
        let deltas = [6000, 9000, 14000, 8000, 20000, 7000, 11000, 5000]
        var (nextPictureAt, produced, keyframesServed, wantsKeyframe) = (Int64(0), 0, 0, true)
        var (nextRequestAt, carFreeAt, used, handedAt) = (Int64?(0), Int64(0), 0, [Int64]())
        while true {
            let at = min(nextPictureAt, nextRequestAt ?? .max)
            if at > seconds * 1_000_000_000 { break }
            clock.set(at)
            if let request = nextRequestAt, request <= nextPictureAt {
                (nextRequestAt, carFreeAt) = (nil, request)
                await channel.grantCredit()
            } else {
                if asked.count > keyframesServed { (keyframesServed, wantsKeyframe) = (asked.count, true) }
                if wantsKeyframe {
                    await channel.enqueue(frame(60000, key: true), keyframe: true)
                } else {
                    await channel.enqueue(frame(deltas[produced % deltas.count]), keyframe: false)
                }
                (wantsKeyframe, produced, nextPictureAt) = (false, produced + 1, nextPictureAt + 16_666_667)
            }
            let sent = transport.sent
            while handedAt.count < sent.count { handedAt.append(at) }
            if nextRequestAt == nil, used < sent.count {
                nextRequestAt = max(carFreeAt, handedAt[used]) + cost(sent[used].count - 4)
                used += 1
            }
        }
        await channel.close()
        return behind.all
    }

    /// 链路窄（2 Mbps）、写却一点不花时间——真 TCP 上就是这样，头一版因此把它判成了接收端慢（在真车机
    /// 应用上测出来的）。有大有小的画面都贴着同一个速率：认得出是链路，折出来的就是带宽。
    func testANarrowLinkIsRecognisedEvenThoughWritesReturnAtOnce() async throws {
        let reports = await play(seconds: 12) { bytes in Int64(bytes) * 8 * 1_000_000_000 / 2_000_000 }
        XCTAssertEqual(reports.count, 1)
        let report = try XCTUnwrap(reports.first)
        XCTAssertEqual(report.cause, .link)
        XCTAssertEqual(report.busyPercent, 0, "前提：写没花时间")
        XCTAssertEqual(report.evidence.kilobitsPerSecond, 2000)
        XCTAssertEqual(report.evidence.atOneRatePercent, 100)
        XCTAssertGreaterThanOrEqual(report.evidence.otherSizes, PaceEvidence.minimumOtherSizes)
        XCTAssertEqual(report.evidence.pictures, report.recent.count)
        XCTAssertEqual(report.evidence, PaceEvidence(report.recent), "线索就是拿报上来的这些画面折的")
    }

    /// 车机慢（每幅都要 23 毫秒，一秒 43 幅，不管这一幅多大）：各幅折出来的速率跟着大小散开，不是带宽卡着。
    func testASlowReceiverTakesTheSameTimeWhateverTheSize() async throws {
        let reports = await play(seconds: 12) { _ in 23_000_000 }
        XCTAssertEqual(reports.count, 1)
        let report = try XCTUnwrap(reports.first)
        XCTAssertEqual(report.cause, .receiver)
        XCTAssertLessThanOrEqual(
            try XCTUnwrap(report.evidence.atOneRatePercent), PaceEvidence.receiverAtMostPercent)
        XCTAssertEqual(report.takenPerSecond, 43)
    }

    /// 软件解码的车机：解大的一幅也久一些（这里每幅 22 毫秒，再按大小每 10 KB 加 1 毫秒），但远不到
    /// 「大一倍就久一倍」：仍然不是带宽卡着。
    func testASoftwareDecoderThatTakesALittleLongerOnBigPicturesIsStillTheReceiver() async throws {
        let reports = await play(seconds: 12) { bytes in 22_000_000 + Int64(bytes) * 100 }
        let report = try XCTUnwrap(reports.first)
        XCTAssertEqual(report.cause, .receiver)
    }

    /// 报上来的只看最近 10 秒送到的画面：更早的那些是另一种情形下的，不拿来比。
    func testOnlyPicturesFromTheLastTenSecondsAreCompared() async throws {
        let transport = RecordingTransport()
        let (clock, asked, behind) = (FakeClock(), KeyframeBox(), BehindBox())
        let channel = MediaChannel(
            maxDepth: 64, maximumFrameAge: .milliseconds(500), prefetch: 0, holdNanos: 0, now: clock.now,
            onFallingBehind: behind.sink)
        await channel.attach(transport, keyframeSink: asked.sink, stamp: clock.now)
        // 很早的时候送到过两幅（第 0.1、0.2 秒车机来要下一幅）。
        await channel.grantCredit()
        await channel.enqueue(frame(3000, key: true), keyframe: true)
        clock.set(100_000_000)
        await channel.grantCredit()
        await channel.enqueue(frame(700), keyframe: false)
        clock.set(200_000_000)
        await channel.grantCredit()
        // 第 20 秒起接连清两次：第 20.0 秒排上一幅、20.6 秒车机来取时它超龄（第 1 次）；20.7 秒关键帧接上、
        // 后一幅又排到 21.3 秒（第 2 次）。
        clock.set(20_000_000_000)
        await channel.enqueue(frame(800), keyframe: false)
        await channel.enqueue(frame(800), keyframe: false)
        clock.set(20_600_000_000)
        await channel.grantCredit()
        clock.set(20_700_000_000)
        await channel.enqueue(frame(3000, key: true), keyframe: true)
        await channel.enqueue(frame(800), keyframe: false)
        clock.set(21_300_000_000)
        await channel.grantCredit()
        XCTAssertEqual(asked.count, 2, "前提：清了两次")
        _ = await keepTaking(64, channel, clock, from: 21_300_000_000)
        let report = try XCTUnwrap(behind.all.first)
        XCTAssertEqual(
            report.recent,
            [
                turnaround(atMillis: 20_600, bytes: 800, millis: 600),
                turnaround(atMillis: 21_300, bytes: 3000, key: true, millis: 600),
            ], "第 0.1、0.2 秒那两幅不在里面")
        await channel.close()
    }
}
