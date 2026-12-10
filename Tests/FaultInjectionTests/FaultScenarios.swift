import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 仿真里的对端（脚本车机之类）要让故障场景看到、用到的东西。
protocol ScriptedReceiver: AnyObject, Sendable {
    /// 至今建立过几条会话（含已经拆掉的）。
    var sessionCount: Int { get }
    /// 最新那条会话收到的画面。
    var latestFrames: ReceivedFrames? { get }
    /// 最新那条会话：对端断电（它那头的连接全部关掉）。
    func powerOff() async
    /// 对端下线：不再接受新会话，现有的全部拆掉。
    func shutdown() async
}

/// 一条已经在推流的投屏，连同它周围的一切。
struct RunningCast<Receiver: ScriptedReceiver> {
    let world: FaultWorld
    let receiver: Receiver
    let source: ScriptedSource
    let log: SessionLog
    let run: Outcome<Void>
}

/// 各条路径共用的场景步骤。
enum FaultScenarios {
    /// 经编排器把内容源接到宿上，等到开始推流，然后让内容源自己定时出帧。
    ///
    /// - Parameter maxBackoff: 退避的封顶。退避每连续失败一次翻一倍，而一条会话要活过 10 秒才算站稳——
    ///   要让接收端连着断很多次的用例得给它封顶，不然后面几次要等好几秒。
    static func startStreaming<Receiver: ScriptedReceiver>(
        world: FaultWorld, receiver: Receiver, sink: any ProjectionSink, peer: DiscoveredPeer,
        maxReconnects: Int = 4, maxBackoff: TimeSpan? = nil, audio: Bool = false
    ) async throws -> RunningCast<Receiver> {
        let source = ScriptedSource(audio: audio)
        let log = SessionLog()
        let env = world.env
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, maxReconnects: maxReconnects,
                backoff: .milliseconds(5), maxBackoff: maxBackoff, onEvent: { log.record($0) })
        }
        try await waitUntil("开始推流") { log.count("streaming") >= 1 || run.isDone }
        if let error = run.error { throw error }
        source.startTicking(audio: audio)
        return RunningCast(world: world, receiver: receiver, source: source, log: log, run: run)
    }

    /// 用户喊停：与 `CastController.stopCasting` 做的事一样（取消编排任务、停掉内容源、等它收尾）。
    ///
    /// 编排器返回的那一刻，产品挂在时间源上的定时器必须已经全部撤掉——不是「过一会儿自己到点就没了」：
    /// 到点才消失的定时器在这期间一直攥着会话对象，真机上判活、握手的时限是几秒到十秒。
    /// 怎么核的见 `TimerCensusClock.assertNothingIsLeftToExpire`。
    static func stop<Receiver>(
        _ running: RunningCast<Receiver>, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        running.run.cancel()
        await running.source.stop()
        let run = running.run
        try await waitUntil("喊停后编排器收尾", timeoutSeconds: 10, file: file, line: line) { run.isDone }
        await running.world.clock.assertNothingIsLeftToExpire("喊停返回时", file: file, line: line)
    }

    /// 等新会话在对端出画面，并核对它解得出来：第一帧是关键帧，之后的帧一帧接一帧。
    static func assertPictureRecovers<Receiver: ScriptedReceiver>(
        _ receiver: Receiver, afterSessions before: Int, _ what: String, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await waitUntil("\(what)：重连后对端重新出画面", timeoutSeconds: 15, file: file, line: line) {
            receiver.sessionCount > before && (receiver.latestFrames?.count ?? 0) >= 20
        }
        let frames = try XCTUnwrap(receiver.latestFrames, file: file, line: line)
        XCTAssertTrue(
            frames.firstIsKeyframe && frames.isClean, "\(what)：重连后 \(frames.summary)", file: file, line: line)
    }

    /// 握手期间可以下手的位置：先干净地连一次，数出握手期间每条连接各收发了几次。
    static func handshakePoints<Receiver: ScriptedReceiver>(
        expectedLinks: [String], makeSink: () -> any ProjectionSink,
        peerOf: (any ProjectionSink) -> DiscoveredPeer, makeReceiver: (FaultWorld) throws -> Receiver,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> [(link: LinkID, at: LinkFaults.CutPoint)] {
        let baselineWorld = FaultWorld()
        let baselineReceiver = try makeReceiver(baselineWorld)
        let baselineSink = makeSink()
        let handshake: [LinkSummary]
        do {
            let session = try await baselineSink.connect(to: peerOf(baselineSink), env: baselineWorld.env)
            // connect 可能在协商完成的那一刻就返回，这时别的通道也许还在接进来的路上：等齐了再数。
            let faults = baselineWorld.faults
            let expected = Set(expectedLinks)
            try await waitUntil("握手用到的连接都建起来", timeoutSeconds: 5, file: file, line: line) {
                expected.isSubset(of: Set(faults.summary().map(\.id.description)))
            }
            handshake = faults.summary()
            await session.teardown()
        }
        await baselineReceiver.shutdown()
        await baselineWorld.assertNothingLeftBehind("基线连接拆掉之后", file: file, line: line)
        // 不同端口上的连接由各自的监听口接进来，先后不定，所以只比有哪些、不比次序。
        XCTAssertEqual(
            handshake.map(\.id.description).sorted(), expectedLinks.sorted(), "握手建立的连接", file: file,
            line: line)

        var points: [(link: LinkID, at: LinkFaults.CutPoint)] = []
        for link in handshake {
            points.append((link.id, .immediately))
            for index in 0..<link.sends { points.append((link.id, .beforeSend(index))) }
            for index in 0..<link.receives { points.append((link.id, .beforeReceive(index))) }
        }
        return points
    }

    /// 握手每一步各断一次。
    ///
    /// 先干净地连一次，数出握手期间每条连接各收发了几次；然后逐个位置重来，在那个位置把连接断掉。
    /// 每一次都要求：限时内有结论（连不上就抛错，不挂死）；产品这一侧收拾干净；随后不带故障再连，能连上、
    /// 对端收到的第一帧是关键帧、后面的帧都解得出来。返回每个断点的结局（供打印）。
    static func cutEveryHandshakeStep<Receiver: ScriptedReceiver>(
        expectedLinks: [String], styles: [LinkFaults.CutStyle] = [.reset, .peerClosed],
        makeSink: () -> any ProjectionSink, peerOf: (any ProjectionSink) -> DiscoveredPeer,
        makeReceiver: (FaultWorld) throws -> Receiver, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> [String] {
        // 1. 基线：握手期间各条连接的收发次数。
        let points = try await handshakePoints(
            expectedLinks: expectedLinks, makeSink: makeSink, peerOf: peerOf, makeReceiver: makeReceiver,
            file: file, line: line)

        // 2. 逐个位置断。
        var outcomes: [String] = []
        for style in styles {
            for point in points {
                let what = "\(style) @ \(point.link) \(point.at)"
                let world = FaultWorld()
                let receiver = try makeReceiver(world)
                let sink = makeSink()
                let target = peerOf(sink)
                let env = world.env
                world.faults.inject(.cut(style, point.at), on: .exactly(point.link))

                let attempt = Outcome { try await sink.connect(to: target, env: env) }
                try await waitUntil("\(what)：connect 应在限时内有结论", timeoutSeconds: 10, file: file, line: line) {
                    attempt.isDone
                }
                if let session = attempt.take() {
                    // 断点落在握手的最后一步之后：连上了，那就得在推流时发现。
                    let format = session.negotiated
                    let failed = Outcome { () -> Bool in
                        for sequence in 0..<400 {
                            let annexB =
                                sequence == 0
                                ? ScriptedFrames.keyframe(0, width: format.width, height: format.height)
                                : ScriptedFrames.delta(sequence)
                            do {
                                try await session.send(
                                    .video(
                                        VideoFrame(
                                            codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: sequence == 0
                                        )))
                            } catch {
                                return true
                            }
                            try await Task.sleep(nanoseconds: 2_000_000)
                        }
                        return false
                    }
                    try await waitUntil(
                        "\(what)：连上之后应在推流时发现连接已断", timeoutSeconds: 10, file: file, line: line
                    ) { failed.isDone }
                    XCTAssertEqual(failed.value, true, "\(what)：send 一直不报错", file: file, line: line)
                    await session.teardown()
                    outcomes.append("\(what) → 连上后推流时发现")
                } else {
                    outcomes.append("\(what) → connect 抛 \(attempt.error.map { "\($0)" } ?? "?")")
                }
                await world.assertNothingLeftBehind(what, file: file, line: line)

                // 3. 不带故障再连：能连上，画面解得出来。
                world.faults.clearFaults()
                let before = receiver.sessionCount
                let source = ScriptedSource()
                let log = SessionLog()
                let retry = Outcome {
                    try await SessionCoordinator().run(
                        source: source, sink: sink, peer: target, env: env, maxReconnects: 0,
                        onEvent: { log.record($0) })
                }
                try await waitUntil("\(what)：随后重连应成功", timeoutSeconds: 10, file: file, line: line) {
                    log.count("streaming") == 1 || retry.isDone
                }
                XCTAssertNil(
                    retry.error, "\(what)：随后的重连失败；进度 \(log.events)；连接 \(world.faults.summary())",
                    file: file, line: line)
                source.startTicking()
                try await waitUntil("\(what)：重连后对端收到画面", timeoutSeconds: 10, file: file, line: line) {
                    receiver.sessionCount > before && (receiver.latestFrames?.count ?? 0) >= 10
                }
                let frames = try XCTUnwrap(receiver.latestFrames, file: file, line: line)
                XCTAssertTrue(
                    frames.firstIsKeyframe && frames.isClean, "\(what)：重连后 \(frames.summary)", file: file,
                    line: line)
                retry.cancel()
                await source.stop()
                try await waitUntil("\(what)：收尾", timeoutSeconds: 10, file: file, line: line) { retry.isDone }
                await receiver.shutdown()
                await world.assertNothingLeftBehind("\(what)，重连再停之后", file: file, line: line)
            }
        }
        return ["握手断点 \(points.count) 个 × \(styles.count) 种断法"] + outcomes
    }

    /// 握手每一步各卡住一次，卡住之后喊停。
    ///
    /// 「卡住」的做法：那条连接从那个位置起变成黑洞——我们发出去的没人收，也什么都收不到，连接却还开着；
    /// 握手就停在等对端的那一步上。调用方给的宿应当把握手时限设得很长，这样喊停只有真的打断了那一步等待
    /// 才可能在限时内收尾。每一次都要求：喊停后 3 秒真实时间内编排器收尾；产品这一侧收拾干净。
    /// 返回试过的位置数。
    static func stopAtEveryHandshakeStep<Receiver: ScriptedReceiver>(
        expectedLinks: [String], makeSink: () -> any ProjectionSink,
        peerOf: (any ProjectionSink) -> DiscoveredPeer, makeReceiver: (FaultWorld) throws -> Receiver,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> Int {
        let points = try await handshakePoints(
            expectedLinks: expectedLinks, makeSink: makeSink, peerOf: peerOf, makeReceiver: makeReceiver,
            file: file, line: line)
        for point in points {
            let what = "卡在 \(point.link) \(point.at) 时喊停"
            let world = FaultWorld()
            let receiver = try makeReceiver(world)
            let sink = makeSink()
            let target = peerOf(sink)
            let env = world.env
            let faults = world.faults
            faults.inject(.cut(.blackhole, point.at), on: .exactly(point.link))

            let source = ScriptedSource()
            let log = SessionLog()
            let run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: target, env: env, maxReconnects: 0,
                    onEvent: { log.record($0) })
            }
            // 等握手走到那一步并卡住。位置落在握手最后一步之后的话，连接会先建成：那就是推流中喊停。
            try await waitUntil("\(what)：握手走到这一步", timeoutSeconds: 10, file: file, line: line) {
                run.isDone || log.count("streaming") >= 1
                    || faults.summary().contains { $0.id == point.link && $0.fate == .blackholed }
            }
            try await Task.sleep(nanoseconds: 5_000_000)

            let begun = Date()
            run.cancel()
            await source.stop()
            try await waitUntil("\(what)：喊停后应马上收尾", timeoutSeconds: 3, file: file, line: line) {
                run.isDone
            }
            XCTAssertLessThan(Date().timeIntervalSince(begun), 3, what, file: file, line: line)
            await receiver.shutdown()
            await world.assertNothingLeftBehind(what, file: file, line: line)
        }
        return points.count
    }

    /// 画面一帧帧往外送、车机的触控也不停往回送的时候喊停，反复做。
    ///
    /// 停止会在调用线程上同步执行取消回调，同时收发线程在两侧持续流动；若锁同时被取消回调获取又在持锁期内
    /// 恢复续体或写入流，就会发生互锁。单次命中概率较低，因此通过多轮重复施压验证。
    /// 每一轮都要求：喊停后限时收尾；产品这一侧收拾干净。
    static func stopRepeatedlyWhileStreaming<Receiver: ScriptedReceiver>(
        rounds: Int, makeSink: () -> any ProjectionSink, peerOf: (any ProjectionSink) -> DiscoveredPeer,
        makeReceiver: (FaultWorld) throws -> Receiver,
        touch: @escaping @Sendable (Receiver, Int) async -> Void, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for round in 0..<rounds {
            let what = "第 \(round) 轮：画面与触控都在流动时喊停"
            let world = FaultWorld(seed: UInt64(round) + 1)
            let receiver = try makeReceiver(world)
            let sink = makeSink()
            let running = try await startStreaming(
                world: world, receiver: receiver, sink: sink, peer: peerOf(sink))
            let touching = Task {
                var count = 0
                while !Task.isCancelled {
                    await touch(receiver, count)
                    count += 1
                    await Task.yield()
                }
            }
            try await Task.sleep(nanoseconds: UInt64.random(in: 0...3_000_000))

            let run = running.run
            run.cancel()
            await running.source.stop()
            do {
                try await waitUntil("\(what)：应马上收尾", timeoutSeconds: 5, file: file, line: line) { run.isDone }
            } catch {
                // 卡住的线程不会再动；后面的清点去碰它握着的锁只会跟着卡住。
                touching.cancel()
                throw error
            }
            touching.cancel()
            await touching.value
            await receiver.shutdown()
            await world.assertNothingLeftBehind(what, file: file, line: line)
        }
    }
}
