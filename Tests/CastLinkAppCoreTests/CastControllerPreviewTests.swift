import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 手机上的预览，控制器这一层（`CastController.previewEvents()`）：订上就是看得见。正在投的时候订上，向内容源
/// 要一次关键帧、从它起看；接连订上不重复要；投屏停了清屏；没人订的时候不为预览去动内容源。
final class CastControllerPreviewTests: XCTestCase {
    /// 像界面那样一直取着的一位。
    private final class Watcher: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [PreviewEvent] = []
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<PreviewEvent>) {
            task = Task { [weak self] in
                for await event in stream { self?.lock.withLock { self?.seen.append(event) } }
            }
        }

        var events: [PreviewEvent] { lock.withLock { seen } }
        /// 看到的写成 `K0`（关键帧，后面是合成编码器写在帧里的序号）、`d1`（增量帧）、`cleared`。
        var trace: [String] {
            events.map { event in
                guard case .frame(let frame) = event else { return "cleared" }
                let index = SyntheticVideoEncoder.tag(of: frame).map { "\($0.frameIndex)" } ?? "?"
                return (frame.keyframe ? "K" : "d") + index
            }
        }
        /// 看到的每一帧的时间戳（`LingeringSource` 拿它当记号）；清屏写成 nil。
        var stamps: [Int64?] {
            events.map { event in
                guard case .frame(let frame) = event else { return nil }
                return frame.ptsNanos
            }
        }
        func cancel() { task?.cancel() }
    }

    private struct Rig: Sendable {
        let world = World()
        let sink = HeldSink()
        let controller: CastController

        /// - Parameters:
        ///   - deaf: 给了它，内容源在它开着的时候不理「要关键帧」（真手机有时就是不出）。
        ///   - stuck: 给了它，「要关键帧」送到内容源那头就卡在那儿不返回，直到它被放开。
        init(deafToKeyframeRequests deaf: Switch? = nil, keyframeRequestsStuckUntil stuck: Latch? = nil) {
            var sources = world.sources
            if let deaf {
                let captures = world.captures
                sources = [
                    SourceOption(id: TestScreenSource.sourceID) {
                        DeafToKeyframeRequests(inner: captures.makeSource(), deaf: deaf)
                    }
                ]
            }
            if let stuck {
                let captures = world.captures
                sources = [
                    SourceOption(id: TestScreenSource.sourceID) {
                        StuckOnKeyframeRequests(inner: captures.makeSource(), until: stuck)
                    }
                ]
            }
            controller = CastController(
                CastEnvironment(runtime: world.runtime, sinks: [sink], sources: sources, store: world.store))
        }

        /// 投过去，等内容源起来，出第一帧（序号 0，关键帧）。
        func castUntilPicture() async throws {
            await controller.startDiscovery()
            let controller = self.controller
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            let world = self.world
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await emit(0)
            try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        }

        /// 出一帧，并等它送到了接收端。到了接收端，它就已经经过了预览的取帧口（取帧口在送出去之前）。
        ///
        /// `world.emitFrame` 只等到编码循环拿到这一帧。紧接着要订预览、让预览开始取、数闹钟的地方得用这个：
        /// 不然那一帧可能还在半路上——订上时取帧口以为「码流还没出过画面」而不去要关键帧，或者预览边取边来、
        /// 根本没被丢，用例等的那个数永远不来（这个类偶发过的超时就是这么来的）。
        func emit(_ index: Int) async throws {
            try await world.emitFrame(index)
            let (world, sink) = (self.world, self.sink)
            // 这一帧在这个内容源里是第几帧（合成编码器写在帧里的序号，从 0 数；和 `index` 不是一回事）。
            let sequence = try XCTUnwrap(world.captures.latestSource).stats.capturedFrames - 1
            // 它到的是接收端现在连着的那一条会话：每连成一次是一条——每投一次一条，投着的时候断了重连又是一条。
            let session = sink.connects
            try await waitUntil("第 \(sequence) 帧送到了接收端（第 \(session) 条会话）") {
                sink.videoFrames(inSession: session).contains {
                    SyntheticVideoEncoder.tag(of: $0)?.frameIndex == sequence
                }
            }
        }

        /// 投着的时候接收端掉了，过一个退避（头一次 0.25 秒，按这只钟走）连回来了，又出着画面：还是同一次投屏。
        /// 出一帧（序号 `index`）让新会话有画面。返回时钟比掉之前正好多走了一个退避。
        ///
        /// 每一步都等到了再走下一步：
        /// - 等退避的闹钟挂上了再拨——拨早了它从拨过的时刻算起，拨的那一下就白拨了；
        /// - 等编排器替新会话要的那个关键帧出来了、排在它后面的那一帧到了接收端（到了接收端就经过了预览的
        ///   取帧口）——那个关键帧还在路上的话，紧接着出现的预览会白捡到它，就不是「半路出现、要等关键帧」了；
        /// - 等控制器也知道又出着画面了——它知道得比接收端晚一步，这当中出现的、停住的预览它还当成「接收端
        ///   没连着」，不替它们要关键帧。
        func receiverDropsAndComesBack(emitting index: Int) async throws {
            let (controller, sink, clock) = (self.controller, self.sink, world.clock)
            let sessions = sink.connects
            let forced = keyframesForced
            let backoff = ReconnectPolicy().backoff
            let mark = clock.scheduledCount
            sink.dropSession()
            try await waitUntil("会话掉了，在重连") {
                guard case .reconnecting? = await controller.snapshot.session?.phase else { return false }
                return true
            }
            let armed = await clock.newTimer(since: mark, lasting: backoff)
            XCTAssertTrue(armed, "重连前的退避挂上了")
            clock.advance(by: backoff)
            try await waitUntil("重新连上了，编排器替新会话要的那个关键帧出来了") {
                sink.connects == sessions + 1 && self.keyframesForced == forced + 1
            }
            try await emit(index)
            try await waitUntil("控制器也知道又出着画面了") { isStreaming(await controller.snapshot) }
        }

        /// 「去看一眼停住的预览」该看的都看完了：拨钟让那只闹钟响的那一下，那一声是当场送进控制器的队里的，
        /// 等队里看完再往下。接下来要断言「没去要」的地方用它，不靠让出去多少步、读一次快照来猜。
        func looksSettled() async throws {
            let controller = self.controller
            try await waitUntil("停住的预览该看的都看完了") { controller.previewStallLooksAreSettled }
        }

        /// 内容源被要过几次关键帧（合成编码器记着带「强制关键帧」的那几次）。
        var keyframesForced: Int { world.encoders.encoders.last?.forcedKeyframes.count ?? 0 }
        /// 为预览要关键帧，记了几笔（两种都算）。
        var previewKeyframeNotes: Int { world.notes.notes(about: "cast.preview.keyframe").count }
        /// 每一笔是为什么要的：`appeared`（预览出现）、`stalled`（预览跟不上停住了）。
        var previewKeyframeReasons: [String?] {
            world.notes.notes(about: "cast.preview.keyframe").map { $0["why"] }
        }

        /// 刚为停住的预览要过一次关键帧、它接上了之后，让它再停一回：它不取，再出 31 帧，又被丢了；然后取起来、
        /// 把排着的取完、干等。返回它在这之前一共看到过几个（之后多了 `backlog` 个）。
        ///
        /// 每一步都等控制器办完再走下一步——被丢的那一下它撤掉上一回留下的「30 秒后再看」的闹钟，取完干等的
        /// 那一下它照这一回的时刻重挂一个。不等的话紧接着拨钟会和它「读了时刻、还没挂上」撞在一起，闹钟挂到
        /// 后面去。
        func stallAgainAndRunDry(_ preview: GatedWatcher, next: inout Int) async throws -> Int {
            let clock = world.clock
            let timers = clock.pendingCount
            for _ in 0...PreviewTap.backlog {
                try await emit(next)
                next += 1
            }
            try await waitUntil("又被丢了：上一回留下的闹钟撤掉了") { clock.pendingCount == timers - 1 }
            // 撤闹钟是控制器那一眼的头一句：等这一眼看完再往下。不等的话，紧接着让预览取起来，这一眼的后半截
            // 看到的已经是「取起来了」的账——它自己挂一只闹钟，随后「取完干等」的那一眼撤了再挂一只，下面数的
            // 「新挂了一只」就成了两只（快等、挤着跑 2800 遍抓到 2 遍，两遍的数一模一样）。
            try await looksSettled()
            let seen = preview.events.count
            let scheduled = clock.scheduledCount
            preview.take(PreviewTap.backlog + 1)
            try await waitUntil("第二回排着的也取完了，照这一回的时刻挂上了闹钟") {
                preview.events.count == seen + PreviewTap.backlog && clock.scheduledCount == scheduled + 1
            }
            try await looksSettled()
            return seen
        }

        /// 订上一位先不取的预览，投到出画面，再出帧出到它排满、被丢到下一个关键帧为止（它订得早，没为它要过
        /// 关键帧）。返回它和下一帧该用的序号。
        func castWithAPreviewThatFallsBehind() async throws -> (GatedWatcher, next: Int) {
            let preview = GatedWatcher(controller.previewEvents())
            try await castUntilPicture()
            // 第 0 帧（关键帧）已经排着；再出 `backlog` 帧：前 `backlog - 1` 帧排满，最后一帧排不进。
            for index in 1...PreviewTap.backlog { try await emit(index) }
            return (preview, PreviewTap.backlog + 1)
        }
    }

    /// 正在投、已经出了画面的时候预览出现：向内容源要一次关键帧，预览从这个关键帧起看；之后的帧接着到。
    /// 在那之前——没人订的时候——没有为预览要过关键帧。
    func testAPreviewThatAppearsMidCastAsksForOneKeyframeAndStartsFromIt() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        try await rig.emit(1)
        let before = rig.keyframesForced
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "没人订：不为预览动内容源")

        let watcher = Watcher(rig.controller.previewEvents())
        try await waitUntil("要来的关键帧到了预览") { watcher.events.count == 1 }
        XCTAssertEqual(watcher.trace, ["K1"], "静止的画面：拿最近一帧重编成的关键帧")
        XCTAssertEqual(rig.keyframesForced, before + 1, "只要了一次")
        XCTAssertEqual(rig.previewKeyframeNotes, 1)

        try await rig.emit(2)
        try await waitUntil("之后的帧接着到") { watcher.events.count == 2 }
        XCTAssertEqual(watcher.trace, ["K1", "d2"])
        XCTAssertEqual(rig.keyframesForced, before + 1, "之后不再要")
        watcher.cancel()
        await rig.controller.stopCasting()
    }

    /// 接收端没连着的时候（会话掉了、正在重连）出现的预览不向内容源要关键帧：手机白白重建一次编码器，而接收端
    /// 一连上编排器本来就会要一个——预览跟着那一个接上。
    func testAPreviewThatAppearsWhileTheReceiverIsAwayWaitsForTheKeyframeOfTheReconnect() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        try await rig.emit(1)
        let (controller, sink, clock) = (rig.controller, rig.sink, rig.world.clock)
        sink.failEveryConnect(TransportError.refused)
        let dropped = clock.scheduledCount
        sink.dropSession()
        try await waitUntil("会话掉了，在重连") {
            guard case .reconnecting? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        let before = rig.keyframesForced

        // 等控制器看过这位半路出现的预览再往下：没看过就让接收端连回来的话，它轮到看的时候接收端已经连着、
        // 新会话的关键帧又还没到预览，那就真的会去要一个——用例自己把「没连着时出现」摆成了「连着时出现」。
        let checks = await controller.previewKeyframeChecksSoFar
        let watcher = Watcher(controller.previewEvents())
        try await waitUntil("控制器看过这位半路出现的预览了") {
            await controller.previewKeyframeChecksSoFar == checks + 1
        }
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "接收端没连着：不为预览向手机要关键帧")
        XCTAssertEqual(rig.keyframesForced, before)
        XCTAssertEqual(watcher.events.count, 0)

        // 连回来了：编排器为新会话要的那个关键帧，预览也接得上。预览自己始终没要过。
        // （钟到现在没动过：头一次重连还在退避里，一次都没去连。等那只退避的闹钟挂上，正好拨过它。）
        sink.failEveryConnect(nil)
        await clock.pass(ReconnectPolicy().backoff, armedSince: dropped, "会话掉了，重连前的退避")
        try await waitUntil("重新连上了") { sink.connects == 2 }
        try await waitUntil("新会话的关键帧到了预览") { watcher.events.count >= 1 }
        XCTAssertEqual(watcher.trace.first?.first, "K", "预览从关键帧起看")
        XCTAssertEqual(rig.previewKeyframeNotes, 0)
        watcher.cancel()
        await controller.stopCasting()
    }

    /// 停住的预览也一样：停满 3 秒的那一刻接收端没连着（会话掉了、在重连），不替它向内容源要关键帧。
    func testAStuckPreviewIsNotAskedForWhileTheReceiverIsAway() async throws {
        let rig = Rig()
        let (preview, _) = try await rig.castWithAPreviewThatFallsBehind()
        let timers = rig.world.clock.pendingCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，控制器挂上了到点再看的闹钟") {
            preview.events.count == PreviewTap.backlog && rig.world.clock.pendingCount == timers + 1
        }
        let (controller, sink) = (rig.controller, rig.sink)
        sink.failEveryConnect(TransportError.refused)
        sink.dropSession()
        try await waitUntil("会话掉了，在重连") {
            guard case .reconnecting? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        let before = rig.keyframesForced

        // 停满 3 秒（重连的退避也在这只钟上走，接收端一直连不上）：不要。
        rig.world.clock.advance(by: .seconds(3))
        try await rig.looksSettled()
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "接收端没连着：不替停住的预览要关键帧")
        XCTAssertEqual(rig.keyframesForced, before)
        preview.cancel()
        await controller.stopCasting()
    }

    /// 预览接连出现几下（界面刷新时就是这样）：两秒之内只向内容源要一次关键帧。头一次要来的那个关键帧
    /// 后来的几位没赶上（它们订上时它已经过去了）——到两秒的时限控制器替它们再要一次，它们从那个关键帧起看；
    /// 那之后没有人在等了，不再要。
    ///
    /// 显示层出了故障、把刚要来的关键帧扔了又马上重新订上（真机回到前台时会这样），走的也是这一条：
    /// 最多等到时限，不会一直停在那里。
    func testViewersThatMissedTheRequestedKeyframeGetAnotherOneWhenTheIntervalIsUp() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let before = rig.keyframesForced

        let first = Watcher(rig.controller.previewEvents())
        try await waitUntil("头一次出现：要了一次，关键帧到了") {
            rig.keyframesForced == before + 1 && first.events.count == 1
        }
        first.cancel()
        // 紧接着又出现三位：要来的那个关键帧已经过去了，它们在等；时限没到，控制器先不要，挂一个到时限再看
        // 的闹钟——三位只挂一个。等控制器把三位都看过了再数闹钟、再拨钟（三位各有各的那一眼，读一次快照
        // 等不齐）：只等到头一只闹钟就数的话，后两眼还没看，「只有一个」是白核的。
        let controller = rig.controller
        let checks = await controller.previewKeyframeChecksSoFar
        let timers = rig.world.clock.pendingCount
        let later = (0..<3).map { _ in Watcher(rig.controller.previewEvents()) }
        try await waitUntil("控制器把后来的三位都看过了") {
            await controller.previewKeyframeChecksSoFar == checks + 3
        }
        XCTAssertEqual(rig.world.clock.pendingCount, timers + 1, "三位并成一次：只有一个闹钟")
        XCTAssertEqual(rig.keyframesForced, before + 1, "两秒之内不要第二次")

        // 到时限：还有人在等，再要一次；三位都从这个关键帧起看。
        rig.world.clock.advance(by: CastController.previewKeyframeInterval)
        try await waitUntil("到时限：又要了一次，三位都接上了") {
            rig.keyframesForced == before + 2 && later.allSatisfy { $0.events.count == 1 }
        }
        XCTAssertEqual(later.map(\.trace), [["K0"], ["K0"], ["K0"]])

        // 没有人在等了：再过多久都不要。
        try await rig.emit(1)
        try await waitUntil("下一帧到了") { later.allSatisfy { $0.events.count == 2 } }
        rig.world.clock.advance(by: CastController.previewKeyframeInterval)
        rig.world.clock.advance(by: CastController.previewKeyframeInterval)
        try await rig.emit(2)
        try await waitUntil("再下一帧也到了") { later.allSatisfy { $0.events.count == 3 } }
        _ = await controller.snapshot
        XCTAssertEqual(later[0].trace, ["K0", "d1", "d2"])
        XCTAssertEqual(rig.keyframesForced, before + 2, "四次出现一共只要了两次")
        XCTAssertEqual(rig.previewKeyframeNotes, 2)
        later.forEach { $0.cancel() }
        await rig.controller.stopCasting()
    }

    /// 到时限补要过一次之后，又有人紧跟着出现、没赶上那一个：再到时限再补要一次——每一轮有它自己的闹钟。
    func testEachRoundOfLateViewersGetsItsOwnRetry() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let before = rig.keyframesForced
        let first = Watcher(rig.controller.previewEvents())
        try await waitUntil("头一次出现：要了一次，关键帧到了") {
            rig.keyframesForced == before + 1 && first.events.count == 1
        }
        let timers = rig.world.clock.pendingCount
        let second = Watcher(rig.controller.previewEvents())
        try await waitUntil("为第二位挂上了闹钟") { rig.world.clock.pendingCount == timers + 1 }
        rig.world.clock.advance(by: CastController.previewKeyframeInterval)
        try await waitUntil("到时限：替第二位补要了一次") {
            rig.keyframesForced == before + 2 && second.events.count == 1
        }

        // 第三位在这次补要之后马上出现，又没赶上。
        let timersAgain = rig.world.clock.pendingCount
        let third = Watcher(rig.controller.previewEvents())
        try await waitUntil("为第三位又挂上了闹钟") { rig.world.clock.pendingCount == timersAgain + 1 }
        XCTAssertEqual(rig.keyframesForced, before + 2, "时限没到：先不要")
        rig.world.clock.advance(by: CastController.previewKeyframeInterval)
        // 三位各有各的取帧任务：下面比的是三位的，就等三位都收到，不只等第三位。
        try await waitUntil("再到时限：替第三位又补要了一次，三位都收到了") {
            rig.keyframesForced == before + 3 && first.events.count == 3 && second.events.count == 2
                && third.events.count == 1
        }
        XCTAssertEqual(rig.previewKeyframeNotes, 3)
        XCTAssertEqual([first, second, third].map(\.trace), [["K0", "K0", "K0"], ["K0", "K0"], ["K0"]])
        [first, second, third].forEach { $0.cancel() }
        await rig.controller.stopCasting()
    }

    /// 等着补要的那个闹钟还没到，投屏停了：这一次不用再要了，闹钟撤掉。2 秒的时限每次投屏从头算（见
    /// `castEndedForPreview`）：下一次投屏里半路出现的头一位当场要，不等上一次投屏里那一回的 2 秒满；
    /// 紧跟着又来一位没赶上的，照样有它自己的闹钟、到时限照样补要——上一次留下的不挡着它。
    func testARetryPendingWhenTheCastStopsDoesNotGetInTheWayOfTheNextCast() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let first = Watcher(rig.controller.previewEvents())
        try await waitUntil("头一次出现：要了一次，关键帧到了") {
            rig.previewKeyframeNotes == 1 && first.events.count == 1
        }
        let clock = rig.world.clock
        var mark = clock.scheduledCount
        let second = Watcher(rig.controller.previewEvents())
        var armed = await clock.newTimer(since: mark, lasting: CastController.previewKeyframeInterval)
        XCTAssertTrue(armed, "为第二位挂上了到时限补要的闹钟")
        await rig.controller.stopCasting()
        [first, second].forEach { $0.cancel() }

        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        let world = rig.world
        try await waitUntil("第二个内容源起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        try await rig.emit(0)
        let controller = rig.controller
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        // 钟没动过：离上一次投屏里要的那一回还不到 2 秒。时限每次投屏从头算——这一位是半路来的，当场要。
        let third = Watcher(rig.controller.previewEvents())
        try await waitUntil("新的一次里当场要了一次，它接上了") {
            rig.previewKeyframeNotes == 2 && third.events.count == 1
        }
        XCTAssertEqual(third.trace, ["K0"])
        // 紧跟着又来一位，刚要来的那个它没赶上：这一次投屏里的时限还没到，为它挂闹钟；到时限补要。上一次投屏里
        // 没到点的那只闹钟要是还留着，这里就挂不上。
        mark = world.clock.scheduledCount
        let fourth = Watcher(rig.controller.previewEvents())
        armed = await world.clock.newTimer(since: mark, lasting: CastController.previewKeyframeInterval)
        XCTAssertTrue(armed, "这一次投屏里为它挂上了自己的闹钟")
        XCTAssertEqual(rig.previewKeyframeNotes, 2, "这一次投屏里刚要过：不到 2 秒不再要")
        world.clock.advance(by: CastController.previewKeyframeInterval)
        try await waitUntil("到时限：补要了一次，它接上了") {
            rig.previewKeyframeNotes == 3 && fourth.events.count == 1
        }
        XCTAssertEqual(fourth.trace, ["K0"])
        let notes = world.notes.notes(about: "cast.preview.keyframe")
        XCTAssertEqual(notes.map { $0["n"] }, ["1", "2", "2"], "后两笔记在第二次投屏名下")
        [third, fourth].forEach { $0.cancel() }
        await rig.controller.stopCasting()
    }

    /// 后来的那位在等的时候，关键帧自己来了（接收端那头要了一个）：它接上了；到时限没有人在等，控制器不再要。
    func testAKeyframeThatComesAnywayBeforeTheIntervalIsUpMakesTheRetryUnnecessary() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let before = rig.keyframesForced
        let first = Watcher(rig.controller.previewEvents())
        try await waitUntil("头一次出现：要了一次，关键帧到了") {
            rig.keyframesForced == before + 1 && first.events.count == 1
        }
        // 等控制器看过后来的这一位再往下——读一次快照不算数：它那一眼是另起的任务，轮到它可以比读快照晚。
        // 没看过就往下走，它那一眼会卡在「看到有人在等」和「看钟」中间：这当中用例让关键帧到了、又把钟拨过
        // 2 秒，它读到的就是「有人在等、时限也到了」，当场再要一次（真的钟不会在这两句之间跳 2 秒）。挤着跑
        // 160 遍红过 1 遍；在那两句中间垫 20 毫秒，20 遍红 10 遍，失败信息一字不差。
        let (controller, clock) = (rig.controller, rig.world.clock)
        let checks = await controller.previewKeyframeChecksSoFar
        let mark = clock.scheduledCount
        let second = Watcher(rig.controller.previewEvents())
        try await waitUntil("控制器看过后来的这一位了") {
            await controller.previewKeyframeChecksSoFar == checks + 1
        }
        XCTAssertEqual(rig.previewKeyframeNotes, 1, "时限没到：先不替后来的这位要")
        let armed = await clock.newTimer(since: mark, lasting: CastController.previewKeyframeInterval)
        XCTAssertTrue(armed, "它在等：挂上了到时限再看的闹钟")

        // 接收端那头要了一个关键帧（不是为预览要的）：后来的这位跟着接上。
        let source = try XCTUnwrap(rig.world.captures.latestSource)
        await source.inject(.keyframeRequest)
        try await waitUntil("后来的那位接上了") { second.events.count == 1 }
        XCTAssertEqual(second.trace, ["K0"])

        // 到时限：闹钟响，控制器再看一眼——等它看过了再核「没去要」。
        clock.advance(by: CastController.previewKeyframeInterval)
        try await waitUntil("到时限的那一眼看过了") {
            await controller.previewKeyframeChecksSoFar == checks + 2
        }
        XCTAssertEqual(rig.previewKeyframeNotes, 1, "到时限没有人在等：为预览只要过头一次")
        try await rig.emit(1)
        try await waitUntil("下一帧到了") { second.events.count == 2 }
        XCTAssertEqual(second.trace, ["K0", "d1"])
        XCTAssertEqual(rig.previewKeyframeNotes, 1)
        XCTAssertEqual(rig.keyframesForced, before + 2, "内容源一共出过两个被要来的关键帧：预览一个、接收端一个")
        [first, second].forEach { $0.cancel() }
        await rig.controller.stopCasting()
    }

    /// 还没开始投就订上的：不要关键帧（头一帧本来就是），开始投了从头一帧看起；投屏停了收到清屏；
    /// 再投一次，又从那一次的头一帧起。
    func testAPreviewOpenedBeforeTheCastSeesItFromTheFirstFrameAndIsClearedWhenTheCastStops() async throws {
        let rig = Rig()
        let watcher = Watcher(rig.controller.previewEvents())
        try await rig.castUntilPicture()
        try await waitUntil("头一帧到了预览") { watcher.events.count == 1 }
        XCTAssertEqual(watcher.trace, ["K0"])
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "订上的时候还没在投：不要关键帧")

        await rig.controller.stopCasting()
        try await waitUntil("停了：清屏") { watcher.events.count == 2 }
        XCTAssertEqual(watcher.trace, ["K0", "cleared"])

        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        let world = rig.world
        try await waitUntil("第二个内容源起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        try await rig.emit(0)
        try await waitUntil("新的一次的头一帧到了") { watcher.events.count == 3 }
        XCTAssertEqual(watcher.trace, ["K0", "cleared", "K0"], "已经清过屏：新的一次开始时不再清第二遍")
        watcher.cancel()
        await rig.controller.stopCasting()
    }

    /// 正在投、可还没出过画面的时候预览出现：不要关键帧（头一帧本来就是关键帧），从头一帧看起。
    func testAPreviewThatAppearsBeforeTheFirstPictureDoesNotAskForAKeyframe() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        let controller = rig.controller
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        let world = rig.world
        try await waitUntil("内容源起来了，还没有画面") { world.captures.latestSource?.isStarted == true }

        let watcher = Watcher(controller.previewEvents())
        try await rig.emit(0)
        try await waitUntil("头一帧到了预览") { watcher.events.count == 1 }
        try await rig.emit(1)
        try await waitUntil("第二帧也到了") { watcher.events.count == 2 }
        XCTAssertEqual(watcher.trace, ["K0", "d1"])
        // 要不要关键帧是订上的那一下当场定的（那时码流还没出过画面）：不会因为定得晚、头一帧已经过去了而去要。
        // 再走几帧、让控制器把手上的事办完，确认始终没要过。
        for index in 2...4 { try await rig.emit(index) }
        try await waitUntil("后面的帧也到了") { watcher.events.count == 5 }
        _ = await controller.snapshot
        XCTAssertEqual(watcher.trace, ["K0", "d1", "d2", "d3", "d4"])
        XCTAssertEqual(rig.previewKeyframeNotes, 0)
        XCTAssertEqual(rig.keyframesForced, 0, "内容源没有被要过关键帧")
        watcher.cancel()
        await controller.stopCasting()
    }

    /// 投屏自己结束了（内容源的画面没了）：预览同样收到清屏。
    func testACastThatEndsByItselfClearsThePreviewToo() async throws {
        let rig = Rig()
        let watcher = Watcher(rig.controller.previewEvents())
        try await rig.castUntilPicture()
        try await waitUntil("头一帧到了预览") { watcher.events.count == 1 }
        rig.world.captures.latestCapture?.finish()
        let controller = rig.controller
        try await waitUntil("投屏结束了") { await controller.snapshot.session == nil }
        try await waitUntil("清屏到了") { watcher.events.count == 2 }
        XCTAssertEqual(watcher.trace, ["K0", "cleared"])
        watcher.cancel()
    }

    /// 用户点了停止：预览收到清屏。可内容源收尾要一会儿，这当中它还会吐帧——这里的源被叫停的那一下才交出
    /// 手里那个自己带齐参数集的关键帧。这一帧不许再画回预览上（画回去就停在那儿了，没有第二次清屏）。
    /// 再投一次，预览从新的一次的头一帧起。
    func testAFrameTheSourceHandsOverWhileBeingStoppedDoesNotComeBackAfterTheClear() async throws {
        let world = World()
        let sources = LingeringSources()
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [HeldSink()],
                sources: [SourceOption(id: LingeringSource.sourceID) { sources.make() }], store: world.store))
        let watcher = Watcher(controller.previewEvents())
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)

        await controller.cast(to: row)
        try await waitUntil("头一帧到了预览，源手里捏着下一帧在等") {
            watcher.events.count == 1 && sources.made.first?.isHoldingTheTail == true
        }
        await controller.stopCasting()
        try await waitUntil("清屏到了；源被叫停时把手里那一帧交出来了") {
            watcher.events.count >= 2 && sources.made.first?.tailHandedOver == true
        }

        await controller.cast(to: row)
        try await waitUntil("新的一次的头一帧到了预览") { watcher.stamps.last == 201 }
        XCTAssertEqual(
            watcher.stamps, [101, nil, 201], "清屏（nil）之后到新的一次的头一帧之间，上一个内容源的尾帧（102）没有画回来")
        watcher.cancel()
        await controller.stopCasting()
    }

    // MARK: 预览跟不上停住了

    /// 预览跟不上、被丢到下一个关键帧，然后又取起来了、把排着的取完了在干等：不当场替它要；从被丢的那一刻
    /// 起停满 3 秒还没等到关键帧，才向内容源要一次，它从这个关键帧接上。记的那一笔写明
    /// 是因为停住要的。
    func testAPreviewStuckForThreeSecondsGetsOneKeyframeAndNotSooner() async throws {
        let rig = Rig()
        let (preview, _) = try await rig.castWithAPreviewThatFallsBehind()
        let before = rig.keyframesForced
        let timers = rig.world.clock.pendingCount
        // 它取起来了：排着的 30 帧取完，再取就是干等。
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，控制器挂上了到点再看的闹钟") {
            preview.events.count == PreviewTap.backlog && rig.world.clock.pendingCount == timers + 1
        }
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "不当场要")

        rig.world.clock.advance(by: .milliseconds(2999))
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "没停满 3 秒：还不要")
        XCTAssertEqual(rig.keyframesForced, before)

        rig.world.clock.advance(by: .milliseconds(1))
        try await waitUntil("停满 3 秒：要了一次，它接上了") {
            rig.keyframesForced == before + 1 && preview.events.count == PreviewTap.backlog + 1
        }
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled"])
        XCTAssertEqual(preview.trace.last, "K\(PreviewTap.backlog)", "静止的画面：拿最近一帧重编成的关键帧")
        XCTAssertEqual(preview.trace.first, "K0")
        preview.cancel()
        await rig.controller.stopCasting()
    }

    /// 这种「因为停住而要」的，30 秒之内最多一次：刚要过又停住，停满 3 秒也不要，要等离上一次满 30 秒。
    /// 预览出现时要的那一种不受这个限（照旧按 2 秒）。
    func testAskingForAStuckPreviewHappensAtMostOnceEveryThirtySeconds() async throws {
        let rig = Rig()
        let fallenBehind = try await rig.castWithAPreviewThatFallsBehind()
        let preview = fallenBehind.0
        var next = fallenBehind.next
        let timers = rig.world.clock.pendingCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，到点再看的闹钟挂上了") {
            preview.events.count == PreviewTap.backlog && rig.world.clock.pendingCount == timers + 1
        }
        rig.world.clock.advance(by: CastController.previewStallLimit)
        try await waitUntil("头一回停住：停满 3 秒要了一次，接上了") {
            rig.previewKeyframeReasons == ["stalled"] && preview.events.count == PreviewTap.backlog + 1
        }

        // 它又不取了：再出 31 帧，又被丢了。然后又取起来、取完了干等。
        let seen = try await rig.stallAgainAndRunDry(preview, next: &next)
        rig.world.clock.advance(by: CastController.previewStallLimit)
        try await rig.emit(next)
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled"], "离上一次不到 30 秒：停满 3 秒也不要")

        // 这当中新出现一位预览：那一种照旧要（离上一次要已经过了 2 秒）。
        let newcomer = Watcher(rig.controller.previewEvents())
        try await waitUntil("新出现的那一位要来了关键帧") {
            rig.previewKeyframeReasons == ["stalled", "appeared"] && newcomer.events.count == 1
        }
        // 这个关键帧停着的那一位也接上了：它不再停着，到了 30 秒也不用再为它要。
        try await waitUntil("停着的那一位跟着接上了") {
            preview.events.count == seen + PreviewTap.backlog + 1
        }
        rig.world.clock.advance(by: CastController.previewStallAskInterval)
        try await rig.emit(next + 1)
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled", "appeared"])
        [newcomer].forEach { $0.cancel() }
        preview.cancel()
        await rig.controller.stopCasting()
    }

    /// 刚要过又停住、一直没等到别的关键帧：离上一次满 30 秒的那一刻再要一次。
    func testAPreviewStillStuckThirtySecondsAfterTheLastRequestGetsAnotherOne() async throws {
        let rig = Rig()
        let fallenBehind = try await rig.castWithAPreviewThatFallsBehind()
        let preview = fallenBehind.0
        var next = fallenBehind.next
        let timers = rig.world.clock.pendingCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，到点再看的闹钟挂上了") {
            preview.events.count == PreviewTap.backlog && rig.world.clock.pendingCount == timers + 1
        }
        rig.world.clock.advance(by: CastController.previewStallLimit)
        try await waitUntil("头一回：要了一次，接上了") {
            rig.previewKeyframeReasons == ["stalled"] && preview.events.count == PreviewTap.backlog + 1
        }
        let seen = try await rig.stallAgainAndRunDry(preview, next: &next)

        rig.world.clock.advance(by: .milliseconds(29_999))
        try await rig.emit(next)
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled"], "差 1 毫秒不到 30 秒：不要")
        rig.world.clock.advance(by: .milliseconds(1))
        try await waitUntil("满 30 秒：又要了一次，接上了") {
            rig.previewKeyframeReasons == ["stalled", "stalled"]
                && preview.events.count == seen + PreviewTap.backlog + 1
        }
        preview.cancel()
        await rig.controller.stopCasting()
    }

    /// 停住之后 3 秒之内别处要来了关键帧（接收端那头要的）：它跟着接上了，到点不再替它要。
    func testAStuckPreviewThatCatchesAKeyframeFromElsewhereIsNotAskedFor() async throws {
        let rig = Rig()
        let (preview, next) = try await rig.castWithAPreviewThatFallsBehind()
        let timers = rig.world.clock.pendingCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，闹钟挂上了") {
            preview.events.count == PreviewTap.backlog && rig.world.clock.pendingCount == timers + 1
        }
        let source = try XCTUnwrap(rig.world.captures.latestSource)
        await source.inject(.keyframeRequest)
        try await waitUntil("别处要来的关键帧到了，它接上了") { preview.events.count == PreviewTap.backlog + 1 }

        rig.world.clock.advance(by: CastController.previewStallLimit)
        try await rig.emit(next)
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "已经接上了：不为预览动内容源")
        preview.cancel()
        await rig.controller.stopCasting()
    }

    /// 根本没在取的预览（排着的一直满着）：要来关键帧它也接不住，停多久都不替它要；它取起来、取完了的那一刻
    /// 已经停了不止 3 秒：当场要。
    func testAPreviewThatIsNotReadingAtAllIsOnlyAskedForOnceItReadsAgain() async throws {
        let rig = Rig()
        let (preview, _) = try await rig.castWithAPreviewThatFallsBehind()
        let before = rig.keyframesForced
        rig.world.clock.advance(by: CastController.previewStallLimit)
        rig.world.clock.advance(by: CastController.previewStallAskInterval)
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "它没在取：不替它要")
        XCTAssertEqual(rig.keyframesForced, before)

        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("它取起来、取完了：当场要了一次，接上了") {
            rig.previewKeyframeReasons == ["stalled"] && preview.events.count == PreviewTap.backlog + 1
        }
        preview.cancel()
        await rig.controller.stopCasting()
    }

    /// 替停住的预览「要一个关键帧」送到内容源那头卡住了（它那一头正堵着，这一下一直不返回）：
    /// - 停止不等它，照样当场返回；
    /// - 「去看一眼停住的预览」那条队不被它堵住——再投一次，新的一次里预览又停住、停满 3 秒，照样有人去看、
    ///   照样替它要。那一眼要是等着「要关键帧」返回，队里后面的每一眼（连下一次投屏的）都轮不到了。
    func testAKeyframeRequestStuckInTheSourceHoldsUpNeitherStoppingNorTheNextCast() async throws {
        let stuck = Latch()
        let rig = Rig(keyframeRequestsStuckUntil: stuck)
        defer { stuck.release() }
        let (preview, _) = try await rig.castWithAPreviewThatFallsBehind()
        let (clock, controller, world) = (rig.world.clock, rig.controller, rig.world)
        var mark = clock.scheduledCount
        preview.take(PreviewTap.backlog + 1)
        var armed = await clock.newTimer(since: mark, lasting: CastController.previewStallLimit)
        XCTAssertTrue(armed, "排着的取完了，到点再看的闹钟挂上了")
        clock.advance(by: CastController.previewStallLimit)
        try await waitUntil("停满 3 秒：去要了，那一下卡在内容源那头") {
            rig.previewKeyframeReasons == ["stalled"] && stuck.waiting == 1
        }

        try await withTimeout("停止不等卡住的那一下", seconds: 5) { await controller.stopCasting() }
        try await waitUntil("清屏到了") { preview.trace.last == "cleared" }
        preview.cancel()
        // 「为停住的预览要关键帧」两次之间至少隔 30 秒，这个数跨投屏算：先让它过去，下面那一次只等 3 秒。
        clock.advance(by: CastController.previewStallAskInterval)

        // 再投一次：新订的一位照样先不取、被丢、取完干等、停满 3 秒。
        let again = GatedWatcher(controller.previewEvents())
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("第二个内容源起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        // 等控制器知道新的一次出画面了再往下（和头一次一样）：它还没收到「连上了」的那一小会儿里去看停住的
        // 预览，照规矩是不替它要的（接收端没连着）。
        try await rig.emit(0)
        try await waitUntil("新的一次出画面了") { isStreaming(await controller.snapshot) }
        for index in 1...PreviewTap.backlog { try await rig.emit(index) }
        mark = clock.scheduledCount
        again.take(PreviewTap.backlog + 1)
        armed = await clock.newTimer(since: mark, lasting: CastController.previewStallLimit)
        XCTAssertTrue(armed, "新的一次里排着的也取完了，闹钟挂上了")
        clock.advance(by: CastController.previewStallLimit)
        try await waitUntil("新的一次里停满 3 秒：照样有人去看、去要") {
            rig.previewKeyframeReasons == ["stalled", "stalled"]
        }
        again.cancel()
        try await withTimeout("停止照样不等", seconds: 5) { await controller.stopCasting() }
    }

    /// 停住的预览等着到点的时候投屏停了：到点不去要。再投一次，新的一次里它从头一帧看起，不带着上一次的账。
    func testAStuckPreviewIsForgottenWhenTheCastStops() async throws {
        let rig = Rig()
        let (preview, _) = try await rig.castWithAPreviewThatFallsBehind()
        let timers = rig.world.clock.pendingCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，闹钟挂上了") {
            preview.events.count == PreviewTap.backlog && rig.world.clock.pendingCount == timers + 1
        }
        XCTAssertTrue(
            rig.world.clock.pendingDelays.contains(CastController.previewStallLimit), "挂着的就是那只 3 秒的闹钟")
        await rig.controller.stopCasting()
        try await waitUntil("清屏到了") { preview.trace.last == "cleared" }
        XCTAssertFalse(
            rig.world.clock.pendingDelays.contains(CastController.previewStallLimit),
            "投屏停了：等着到点再看的那只闹钟撤掉了，不留到下一次投屏里去")
        rig.world.clock.advance(by: CastController.previewStallLimit)
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeNotes, 0)

        preview.take(2)
        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        let world = rig.world
        try await waitUntil("第二个内容源起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        try await rig.emit(0)
        try await waitUntil("新的一次的头一帧到了") { preview.trace.last == "K0" }
        rig.world.clock.advance(by: CastController.previewStallLimit)
        try await rig.emit(1)
        try await waitUntil("下一帧也到了") { preview.trace.last == "d1" }
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "新的一次里它没停住：不要")
        preview.cancel()
        await rig.controller.stopCasting()
    }

    /// 30 秒的时限每次投屏从头算：上一次投屏里刚为停住的预览要过，停了再投，新的一次里它
    /// 又停住——停满 3 秒就要，不用干等到上一次那 30 秒满（停了再投是另一条码流，编码器本来就是新起的）。
    /// 「停满 3 秒才要」不变。
    func testTheThirtySecondsStartAfreshWithTheNextCast() async throws {
        let rig = Rig()
        let (preview, _) = try await rig.castWithAPreviewThatFallsBehind()
        let (controller, world, clock) = (rig.controller, rig.world, rig.world.clock)
        let timers = clock.pendingCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，到点再看的闹钟挂上了") {
            preview.events.count == PreviewTap.backlog && clock.pendingCount == timers + 1
        }
        clock.advance(by: CastController.previewStallLimit)
        try await waitUntil("头一次投屏里：停满 3 秒要了一次，它接上了") {
            rig.previewKeyframeReasons == ["stalled"] && preview.events.count == PreviewTap.backlog + 1
        }
        preview.take(1)
        await controller.stopCasting()
        try await waitUntil("清屏到了") { preview.trace.last == "cleared" }
        let seen = preview.events.count

        // 马上再投（钟没动过：离上一回要是 0 秒）。它还是先不取，出到它排满、被丢到下一个关键帧为止。
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("第二个内容源起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        // 等控制器知道新的一次出画面了再往下（和 `testAKeyframeRequestStuckInTheSource…` 里一样）：它比接收端
        // 晚一步知道，这当中去看停住的预览，照规矩是不管的（接收端没连着）——那只 3 秒的闹钟就挂不上。把会话的
        // 回报垫慢 20 毫秒送给控制器，原来的写法这一条必红；挤着跑里还没红过。
        try await rig.emit(0)
        try await waitUntil("新的一次出画面了") { isStreaming(await controller.snapshot) }
        for index in 1...PreviewTap.backlog { try await rig.emit(index) }
        // 它取起来了：排着的取完，再取就是干等。到点再看的闹钟是照「停满 3 秒」挂的，不是照上一次投屏里那一回
        // 加 30 秒。
        let mark = clock.scheduledCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了") { preview.events.count == seen + PreviewTap.backlog }
        let armed = await clock.newTimer(since: mark, lasting: CastController.previewStallLimit)
        XCTAssertTrue(armed, "挂上的是 3 秒那一只闹钟")
        clock.advance(by: .milliseconds(2999))
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled"], "新的一次里也一样：没停满 3 秒不要")
        clock.advance(by: .milliseconds(1))
        try await waitUntil("新的一次里停满 3 秒：要了一次，它接上了") {
            rig.previewKeyframeReasons == ["stalled", "stalled"]
                && preview.events.count == seen + PreviewTap.backlog + 1
        }
        let notes = world.notes.notes(about: "cast.preview.keyframe")
        XCTAssertEqual(notes.map { $0["n"] }, ["1", "2"], "第二笔记在第二次投屏名下")
        preview.cancel()
        await controller.stopCasting()
    }

    /// 投着的时候接收端断了又连回来，还是同一次投屏：30 秒的时限照旧管着——刚为停住的预览要过、连回来之后它
    /// 又停住，停满 3 秒也不要，要等离上一回满 30 秒（不然接收端抖几下就能让手机连着重建编码器）。
    func testAReconnectDuringTheCastDoesNotStartTheThirtySecondsAfresh() async throws {
        let rig = Rig()
        let fallenBehind = try await rig.castWithAPreviewThatFallsBehind()
        let preview = fallenBehind.0
        var next = fallenBehind.next
        let (controller, clock) = (rig.controller, rig.world.clock)
        let timers = clock.pendingCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，到点再看的闹钟挂上了") {
            preview.events.count == PreviewTap.backlog && clock.pendingCount == timers + 1
        }
        clock.advance(by: CastController.previewStallLimit)
        try await waitUntil("停满 3 秒：要了一次，它接上了") {
            rig.previewKeyframeReasons == ["stalled"] && preview.events.count == PreviewTap.backlog + 1
        }
        let askedAt = clock.now()

        // 接收端掉了，过一个退避连回来了。
        try await rig.receiverDropsAndComesBack(emitting: next)
        next += 1
        // 它又不取了：再出 31 帧，排满、被丢了。然后取起来、把排着的取完、干等。
        for _ in 0...PreviewTap.backlog {
            try await rig.emit(next)
            next += 1
        }
        let seen = preview.events.count
        // 到点再看的闹钟要照「离上一回要满 30 秒」挂，不是照「停满 3 秒」。
        let untilThirtySecondsAreUp = TimeSpan(
            nanos: askedAt.adding(CastController.previewStallAskInterval).nanos - clock.now().nanos)
        XCTAssertGreaterThan(untilThirtySecondsAreUp, CastController.previewStallLimit)
        let mark = clock.scheduledCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了") { preview.events.count == seen + PreviewTap.backlog }
        let armed = await clock.newTimer(since: mark, lasting: untilThirtySecondsAreUp)
        XCTAssertTrue(armed, "闹钟挂在离上一回要满 30 秒的那一刻")
        clock.advance(by: CastController.previewStallLimit)
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(
            rig.previewKeyframeReasons, ["stalled"], "连回来不算新的一次投屏：离上一回不到 30 秒，停满 3 秒也不要")
        clock.advance(
            by: TimeSpan(nanos: untilThirtySecondsAreUp.nanos - CastController.previewStallLimit.nanos))
        try await waitUntil("离上一回满 30 秒：又要了一次，它接上了") {
            rig.previewKeyframeReasons == ["stalled", "stalled"]
                && preview.events.count == seen + PreviewTap.backlog + 1
        }
        let notes = rig.world.notes.notes(about: "cast.preview.keyframe")
        XCTAssertEqual(notes.map { $0["n"] }, ["1", "1"], "两笔都记在同一次投屏名下")
        preview.cancel()
        await controller.stopCasting()
    }

    /// 2 秒那一种也一样：投着的时候接收端断了又连回来不从头算——断之前刚为半路出现的预览要过，连回来之后紧跟着
    /// 又出现一位，不当场要，等离上一回满 2 秒。
    func testAReconnectDuringTheCastDoesNotStartTheTwoSecondsAfresh() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let (controller, clock) = (rig.controller, rig.world.clock)
        let first = Watcher(controller.previewEvents())
        try await waitUntil("半路出现：要了一次，关键帧到了") {
            rig.previewKeyframeNotes == 1 && first.events.count == 1
        }
        let askedAt = clock.now()

        // 接收端掉了，过一个退避（0.25 秒）连回来了。
        try await rig.receiverDropsAndComesBack(emitting: 1)
        let untilTwoSecondsAreUp = TimeSpan(
            nanos: askedAt.adding(CastController.previewKeyframeInterval).nanos - clock.now().nanos)
        XCTAssertGreaterThan(untilTwoSecondsAreUp, .milliseconds(0), "连回来的时候离上一回要还不到 2 秒")
        let mark = clock.scheduledCount
        let second = Watcher(controller.previewEvents())
        let armed = await clock.newTimer(since: mark, lasting: untilTwoSecondsAreUp)
        XCTAssertTrue(armed, "连回来不算新的一次投屏：不当场要，闹钟挂在离上一回满 2 秒的那一刻")
        XCTAssertEqual(rig.previewKeyframeNotes, 1)
        clock.advance(by: untilTwoSecondsAreUp)
        try await waitUntil("满 2 秒：补要了一次，它接上了") {
            rig.previewKeyframeNotes == 2 && second.events.count >= 1
        }
        XCTAssertEqual(second.trace.first?.first, "K", "从关键帧起看")
        [first, second].forEach { $0.cancel() }
        await controller.stopCasting()
    }

    /// 为停住的预览要的那个关键帧，这当中出现的预览也接得上，所以「预览出现」那一种的 2 秒时限从这一刻起算：
    /// 紧跟着出现的一位不当场再要一次（每要一次车机那块屏要糊一下）；那一个它没赶上的话，到时限再替它要。
    func testAKeyframeAskedForAStuckPreviewAlsoStartsTheIntervalOfTheAppearingKind() async throws {
        let rig = Rig()
        let (preview, _) = try await rig.castWithAPreviewThatFallsBehind()
        let clock = rig.world.clock
        let timers = clock.pendingCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，到点再看的闹钟挂上了") {
            preview.events.count == PreviewTap.backlog && clock.pendingCount == timers + 1
        }
        clock.advance(by: CastController.previewStallLimit)
        try await waitUntil("停满 3 秒：要了一次，它接上了") {
            rig.previewKeyframeReasons == ["stalled"] && preview.events.count == PreviewTap.backlog + 1
        }

        // 钟没动，紧跟着出现一位：刚才那个关键帧它没赶上，在等；离上一次要不到 2 秒：先不要，挂闹钟。
        let timersNow = clock.pendingCount
        let newcomer = Watcher(rig.controller.previewEvents())
        try await waitUntil("为新出现的那一位挂上了到时限再看的闹钟") { clock.pendingCount == timersNow + 1 }
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled"], "刚要过一个：不当场再要")
        XCTAssertEqual(newcomer.events.count, 0)

        clock.advance(by: CastController.previewKeyframeInterval)
        try await waitUntil("到时限：替它要了一次，它接上了") {
            rig.previewKeyframeReasons == ["stalled", "appeared"] && newcomer.events.count == 1
        }
        newcomer.cancel()
        preview.cancel()
        await rig.controller.stopCasting()
    }

    /// 替停住的预览要了一次，关键帧没来（真手机有时就是不出）：它还停着、还在干等，之后没有别的动静来提醒——
    /// 要过之后留着的「30 秒后再看一次」的闹钟到点，再替它要一次。差 1 毫秒不到 30 秒不要。
    func testAStuckPreviewWhoseKeyframeNeverCameIsAskedForAgainThirtySecondsLater() async throws {
        let deaf = Switch()
        let rig = Rig(deafToKeyframeRequests: deaf)
        let (preview, _) = try await rig.castWithAPreviewThatFallsBehind()
        let clock = rig.world.clock
        let timers = clock.pendingCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，到点再看的闹钟挂上了") {
            preview.events.count == PreviewTap.backlog && clock.pendingCount == timers + 1
        }

        deaf.set(true)
        let scheduled = clock.scheduledCount
        clock.advance(by: CastController.previewStallLimit)
        try await waitUntil("停满 3 秒：要了一次，并留了一只 30 秒后再看的闹钟") {
            rig.previewKeyframeReasons == ["stalled"] && clock.scheduledCount == scheduled + 1
        }
        XCTAssertTrue(clock.pendingDelays.contains(CastController.previewStallAskInterval))
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(preview.events.count, PreviewTap.backlog, "关键帧没来：它还停着")

        clock.advance(by: .milliseconds(29_999))
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled"], "差 1 毫秒不到 30 秒：不要")
        deaf.set(false)
        clock.advance(by: .milliseconds(1))
        try await waitUntil("满 30 秒：没有别的动静，闹钟到点再要一次，这一次来了，它接上了") {
            rig.previewKeyframeReasons == ["stalled", "stalled"]
                && preview.events.count == PreviewTap.backlog + 1
        }
        preview.cancel()
        await rig.controller.stopCasting()
    }

    /// 每一回停住都要等满它自己的 3 秒：上一回要过之后留着一个「30 秒后再看一次」的闹钟，它到点时预览正好
    /// 刚又停住（才 1 毫秒）——不许拿上一回的时刻当这一回的、当场去要。
    func testASecondStallWaitsItsOwnThreeSecondsEvenWhenTheOldCheckComesDue() async throws {
        let rig = Rig()
        let fallenBehind = try await rig.castWithAPreviewThatFallsBehind()
        let preview = fallenBehind.0
        var next = fallenBehind.next
        let timers = rig.world.clock.pendingCount
        preview.take(PreviewTap.backlog + 1)
        try await waitUntil("排着的取完了，到点再看的闹钟挂上了") {
            preview.events.count == PreviewTap.backlog && rig.world.clock.pendingCount == timers + 1
        }
        rig.world.clock.advance(by: CastController.previewStallLimit)
        try await waitUntil("头一回：停满 3 秒要了一次，接上了") {
            rig.previewKeyframeReasons == ["stalled"] && preview.events.count == PreviewTap.backlog + 1
        }

        // 离上一次要差 1 毫秒满 30 秒的时候它又被丢了，随即取完排着的、干等。
        rig.world.clock.advance(by: .milliseconds(29_999))
        let seen = try await rig.stallAgainAndRunDry(preview, next: &next)

        // 满 30 秒：上一回留下的闹钟到点。这一回才停了 1 毫秒，不要。
        rig.world.clock.advance(by: .milliseconds(1))
        try await rig.emit(next)
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled"], "这一回才停了 1 毫秒")
        rig.world.clock.advance(by: .milliseconds(2998))
        try await rig.emit(next + 1)
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled"], "这一回还差 1 毫秒不到 3 秒")
        rig.world.clock.advance(by: .milliseconds(1))
        try await waitUntil("这一回停满 3 秒：要了第二次，接上了") {
            rig.previewKeyframeReasons == ["stalled", "stalled"]
                && preview.events.count == seen + PreviewTap.backlog + 1
        }
        preview.cancel()
        await rig.controller.stopCasting()
    }

    /// 界面在要退订的时候说一声为什么收起：当场记一笔，带着原因和那一刻订着几位——不等投屏、不等人。
    func testTheViewCanSayWhyThePreviewIsHiding() async throws {
        let rig = Rig()
        rig.controller.previewWillHide(.switchedOff)
        let watcher = Watcher(rig.controller.previewEvents())
        try await rig.castUntilPicture()
        try await waitUntil("头一帧到了预览") { watcher.events.count == 1 }
        rig.controller.previewWillHide(.inactive)
        watcher.cancel()
        try await waitUntil("订的人走了那一笔也记了") {
            rig.world.notes.notes(about: "cast.preview").contains { $0["state"] == "hidden" }
        }
        rig.controller.previewWillHide(.background)
        rig.controller.previewWillHide(.offscreen)
        rig.controller.previewWillHide(.paused)
        let said = rig.world.notes.notes(about: "cast.preview.hide").map { [$0["why"], $0["viewers"]] }
        XCTAssertEqual(
            said,
            [
                ["switchedOff", "0"], ["inactive", "1"], ["background", "0"], ["offscreen", "0"],
                ["paused", "0"],
            ])
        XCTAssertEqual(
            PreviewHideReason.allCases.map(\.rawValue),
            ["background", "inactive", "offscreen", "switchedOff", "paused"],
            "记录里的词：固定使用这五个值，改动等于变更记录格式")
        await rig.controller.stopCasting()
    }

    // MARK: 显示那一头自己说丢了帧

    /// 显示层来不及画、自己丢了帧在等关键帧（它一直在取，取帧口看不出来），界面叫一声 `previewFellBehind()`：
    /// 同一套规矩——不当场要，3 秒之内没有关键帧经过才替它要一次；接连叫几声算一回。
    func testADisplayThatSaysItFellBehindGetsAKeyframeAfterThreeSeconds() async throws {
        let rig = Rig()
        let watcher = Watcher(rig.controller.previewEvents())
        try await rig.castUntilPicture()
        try await rig.emit(1)
        try await waitUntil("头两帧到了预览") { watcher.events.count == 2 }
        let before = rig.keyframesForced
        let timers = rig.world.clock.pendingCount

        rig.controller.previewFellBehind()
        rig.controller.previewFellBehind()
        try await waitUntil("挂上了到点再看的闹钟") { rig.world.clock.pendingCount == timers + 1 }
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "不当场要")
        rig.world.clock.advance(by: .milliseconds(2999))
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeNotes, 0, "没满 3 秒")

        rig.world.clock.advance(by: .milliseconds(1))
        try await waitUntil("满 3 秒：要了一次，关键帧到了预览") {
            rig.keyframesForced == before + 1 && watcher.events.count == 3
        }
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled"])
        XCTAssertEqual(watcher.trace, ["K0", "d1", "K1"])

        // 刚要过：再说丢了帧，要等离上一次满 30 秒（和取帧口自己看到的停住共用这个额度）。等控制器照新的时刻
        // 把闹钟重挂好再拨钟：它读了时刻、还没挂上的那一下钟被拨走的话，闹钟就挂到 30 秒之后去了（这
        // 一条因此超时过一次）。
        let scheduled = rig.world.clock.scheduledCount
        rig.controller.previewFellBehind()
        try await waitUntil("照这一回的时刻重挂了闹钟") { rig.world.clock.scheduledCount == scheduled + 1 }
        rig.world.clock.advance(by: .milliseconds(29_999))
        try await rig.emit(2)
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeReasons, ["stalled"], "离上一次不到 30 秒")
        rig.world.clock.advance(by: .milliseconds(1))
        try await waitUntil("满 30 秒：又要了一次") { rig.previewKeyframeReasons == ["stalled", "stalled"] }
        watcher.cancel()
        await rig.controller.stopCasting()
    }

    /// 说了丢帧之后 3 秒之内有关键帧经过（别处要来的）：它拿到了，到点不替它要。
    func testADisplayThatFellBehindAndThenGotAKeyframeIsNotAskedFor() async throws {
        let rig = Rig()
        let watcher = Watcher(rig.controller.previewEvents())
        try await rig.castUntilPicture()
        try await waitUntil("头一帧到了预览") { watcher.events.count == 1 }
        let timers = rig.world.clock.pendingCount
        rig.controller.previewFellBehind()
        try await waitUntil("挂上了到点再看的闹钟") { rig.world.clock.pendingCount == timers + 1 }

        let source = try XCTUnwrap(rig.world.captures.latestSource)
        await source.inject(.keyframeRequest)
        try await waitUntil("别处要来的关键帧到了预览") { watcher.events.count == 2 }
        rig.world.clock.advance(by: CastController.previewStallLimit)
        try await rig.emit(1)
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeNotes, 0)
        watcher.cancel()
        await rig.controller.stopCasting()
    }

    /// 没在投、没有人订着的时候说丢了帧：不算数，到点什么都不要。说完投屏停了：也不要。
    func testSayingItFellBehindCountsOnlyWhileAPreviewIsWatchingACast() async throws {
        let rig = Rig()
        rig.controller.previewFellBehind()  // 没在投
        try await rig.castUntilPicture()
        rig.controller.previewFellBehind()  // 在投，可没有人订着
        rig.world.clock.advance(by: CastController.previewStallLimit)
        try await rig.emit(1)
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeNotes, 0)

        let watcher = Watcher(rig.controller.previewEvents())
        try await waitUntil("出现时要的那个关键帧到了") {
            rig.previewKeyframeReasons == ["appeared"] && watcher.events.count == 1
        }
        let timers = rig.world.clock.pendingCount
        rig.controller.previewFellBehind()
        try await waitUntil("挂上了到点再看的闹钟") { rig.world.clock.pendingCount == timers + 1 }
        await rig.controller.stopCasting()
        rig.world.clock.advance(by: CastController.previewStallLimit)
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeReasons, ["appeared"], "投屏停了：到点不要")
        watcher.cancel()
    }

    /// 预览跟不上（一直不取，排满了被丢）：投屏那一路照常走，接收端每一帧都收到；停多久也不为它要关键帧
    /// （它出现时要的那一次除外）。
    func testAPreviewThatNeverReadsDoesNotHoldUpTheCast() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let stuck = rig.controller.previewEvents()
        let frames = PreviewTap.backlog + 12
        for index in 1...frames { try await rig.emit(index) }
        let sink = rig.sink
        try await waitUntil("接收端每一帧都收到了（外加为预览要来的那个关键帧）") {
            sink.videoFrames(inSession: 1).count >= frames + 1
        }
        rig.world.clock.advance(by: CastController.previewStallLimit)
        rig.world.clock.advance(by: CastController.previewStallAskInterval)
        try await rig.emit(frames + 1)
        let controller = rig.controller
        try await rig.looksSettled()
        _ = await controller.snapshot
        XCTAssertEqual(rig.previewKeyframeReasons, ["appeared"], "只有它出现时要的那一次")
        _ = stuck
        await rig.controller.stopCasting()
    }
}

/// 用例拨的开关。
private final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool { lock.withLock { on } }
    func set(_ value: Bool) { lock.withLock { on = value } }
}

/// 包着一个内容源：开关开着的时候不理「要关键帧」，别的原样转。
private final class DeafToKeyframeRequests: ProjectionSource, @unchecked Sendable {
    private let inner: any ProjectionSource
    private let deaf: Switch

    init(inner: any ProjectionSource, deaf: Switch) {
        self.inner = inner
        self.deaf = deaf
    }

    var id: SourceID { inner.id }
    var capabilities: SourceCapabilities { inner.capabilities }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        try await inner.start(prefer: prefer, env: env)
    }

    func inject(_ event: InputEvent) async {
        if case .keyframeRequest = event, deaf.isOn { return }
        await inner.inject(event)
    }

    func reformat(to format: NegotiatedFormat) async -> Bool { await inner.reformat(to: format) }
    func stop() async { await inner.stop() }
}

/// 一道只开一次的门：开之前来等的都停着，开了之后都放行。
private final class Latch: @unchecked Sendable {
    private let opened = OneShotSignal()
    private let lock = NSLock()
    private var arrivals = 0

    /// 到过门口的有几个（门没开的话就是停在门上的）。
    var waiting: Int { lock.withLock { arrivals } }

    func release() { opened.fire() }

    func pass() async {
        lock.withLock { arrivals += 1 }
        _ = await opened.wait()
    }
}

/// 包着一个内容源：「要关键帧」送到它这儿就卡住不返回（它那一头正堵着），门开了才往下；别的原样转。
private final class StuckOnKeyframeRequests: ProjectionSource, @unchecked Sendable {
    private let inner: any ProjectionSource
    private let latch: Latch

    init(inner: any ProjectionSource, until latch: Latch) {
        self.inner = inner
        self.latch = latch
    }

    var id: SourceID { inner.id }
    var capabilities: SourceCapabilities { inner.capabilities }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        try await inner.start(prefer: prefer, env: env)
    }

    func inject(_ event: InputEvent) async {
        if case .keyframeRequest = event { await latch.pass() }
        await inner.inject(event)
    }

    func reformat(to format: NegotiatedFormat) async -> Bool { await inner.reformat(to: format) }
    func stop() async { await inner.stop() }
}

/// 听指挥取帧的一位预览：订上了先不取，`take(n)` 一次放它取 n 个（取到第 n 个之后又停下；取不到就干等）。
/// 用来摆「界面卡了一下没在取」和「又取起来了」。
private final class GatedWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [PreviewEvent] = []
    private var permits = 0
    private var parked: CheckedContinuation<Bool, Never>?
    private var stopped = false
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<PreviewEvent>) {
        task = Task { [weak self] in
            var iterator = stream.makeAsyncIterator()
            while await self?.permit() == true {
                guard let event = await iterator.next() else { return }
                self?.lock.withLock { self?.seen.append(event) }
            }
        }
    }

    var events: [PreviewEvent] { lock.withLock { seen } }
    /// 看到的写成 `K0`、`d1`、`cleared`（和 `Watcher.trace` 一样）。
    var trace: [String] {
        events.map { event in
            guard case .frame(let frame) = event else { return "cleared" }
            let index = SyntheticVideoEncoder.tag(of: frame).map { "\($0.frameIndex)" } ?? "?"
            return (frame.keyframe ? "K" : "d") + index
        }
    }

    func take(_ count: Int) {
        let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            permits += count
            guard permits > 0, let waiting = parked else { return nil }
            permits -= 1
            parked = nil
            return waiting
        }
        waiting?.resume(returning: true)
    }

    func cancel() {
        let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            stopped = true
            defer { parked = nil }
            return parked
        }
        waiting?.resume(returning: false)
        task?.cancel()
    }

    private func permit() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let answer = lock.withLock { () -> Bool? in
                if stopped { return false }
                if permits > 0 {
                    permits -= 1
                    return true
                }
                parked = continuation
                return nil
            }
            if let answer { continuation.resume(returning: answer) }
        }
    }
}

/// 停的时候还吐一帧的内容源：头一帧（自己带齐参数集的关键帧，时间戳 `第几个 × 100 + 1`）照常给；再来取的那
/// 一下一直等着，`stop()` 被叫到时才交出又一个带齐参数集的关键帧（`… + 2`），然后结束。真的内容源收尾时
/// 就是这样：叫停和它手里正交着的那一帧是两头的事。
private final class LingeringSource: ProjectionSource, @unchecked Sendable {
    static let sourceID = SourceID("lingering")
    let id = LingeringSource.sourceID
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)

    private let ordinal: Int
    private let lock = NSLock()
    private var step = 0
    private var stopped = false
    private var parked: CheckedContinuation<Void, Never>?
    private var holding = false
    private var handedOver = false

    init(ordinal: Int) { self.ordinal = ordinal }

    /// 头一帧交出去了，下一次取帧正等着 `stop()`。
    var isHoldingTheTail: Bool { lock.withLock { holding } }
    /// 被叫停之后那一帧交出去了。
    var tailHandedOver: Bool { lock.withLock { handedOver } }

    private func keyframe(_ mark: Int) -> MediaFrame {
        let bytes: [UInt8] =
            [0, 0, 0, 1, 0x67, 0x64, 0x00, 0x2A] + [0, 0, 0, 1, 0x68, 0xEE, 0x3C]
            + [0, 0, 0, 1, 0x65, 0x88, UInt8(mark)]
        return .video(
            VideoFrame(
                codec: .h264, annexB: Data(bytes), ptsNanos: Int64(ordinal * 100 + mark), keyframe: true))
    }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream(unfolding: { [self] in
            let step = lock.withLock { () -> Int in
                defer { self.step += 1 }
                return self.step
            }
            switch step {
            case 0:
                return keyframe(1)
            case 1:
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let go = lock.withLock { () -> Bool in
                        if stopped { return true }
                        parked = continuation
                        holding = true
                        return false
                    }
                    if go { continuation.resume() }
                }
                lock.withLock { handedOver = true }
                return keyframe(2)
            default:
                return nil
            }
        })
    }

    func inject(_ event: InputEvent) async {}

    func stop() async {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            stopped = true
            defer { parked = nil }
            return parked
        }
        waiting?.resume()
    }
}

/// 每投一次造一个 `LingeringSource`，按先后记着。
private final class LingeringSources: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [LingeringSource] = []

    func make() -> LingeringSource {
        lock.withLock {
            let source = LingeringSource(ordinal: list.count + 1)
            list.append(source)
            return source
        }
    }

    var made: [LingeringSource] { lock.withLock { list } }
}
