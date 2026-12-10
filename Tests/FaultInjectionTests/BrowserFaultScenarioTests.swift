import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 浏览器接收端在各种故障下的表现。和车机协议不同：这里手机是服务端，观众（车机浏览器）自己来、自己走；
/// 一个观众出事不算会话中断，别的观众不能受影响，出事的那位重新连上要能从关键帧接着看。
final class BrowserFaultScenarioTests: XCTestCase {
    private func makeSink() -> BrowserReceiverSink {
        var configuration = BrowserHTTPListener.Configuration()
        configuration.additionalHosts = ["phone"]
        configuration.requestHeadTimeout = .milliseconds(300)
        return BrowserReceiverSink.http(
            port: 8080, bind: "phone",
            preferred: NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true),
            configuration: configuration)
    }

    private struct Running {
        let world: FaultWorld
        let viewers: ScriptedBrowserViewers
        let source: ScriptedSource
        let log: SessionLog
        let run: Outcome<Void>
    }

    private func startStreaming(seed: UInt64 = 1, prepare: (FaultWorld) -> Void = { _ in }) async throws
        -> Running
    {
        let world = FaultWorld(seed: seed)
        prepare(world)
        let sink = makeSink()
        let source = ScriptedSource(audio: true)
        let log = SessionLog()
        let env = world.env
        let peer = DiscoveredPeer(id: "browser-receiver", name: "browser", sinkID: sink.id)
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, maxReconnects: 2, backoff: .milliseconds(5),
                onEvent: { log.record($0) })
        }
        try await waitUntil("开始推流") { log.count("streaming") >= 1 || run.isDone }
        if let error = run.error { throw error }
        source.startTicking(audio: true)
        return Running(
            world: world, viewers: ScriptedBrowserViewers(fabric: world.wire), source: source, log: log,
            run: run)
    }

    private func stop(_ running: Running, file: StaticString = #filePath, line: UInt = #line) async throws {
        running.run.cancel()
        await running.source.stop()
        let run = running.run
        try await waitUntil("喊停后编排器收尾", timeoutSeconds: 10, file: file, line: line) { run.isDone }
    }

    /// 等这位观众再收到 `more` 帧，并核对他看到的画面从头到尾解得出来。
    private func assertCleanPicture(
        _ running: Running, viewer: Int, atLeast count: Int, _ what: String, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let viewers = running.viewers
        try await waitUntil("\(what)：观众 \(viewer) 收到 \(count) 帧", timeoutSeconds: 15, file: file, line: line)
        {
            await viewers.frames(viewer).count >= count
        }
        let frames = await viewers.frames(viewer)
        XCTAssertTrue(
            frames.firstIsKeyframe && frames.isClean, "\(what)：观众 \(viewer) 看到的 \(frames.summary)",
            file: file,
            line: line)
    }

    // MARK: 没有故障时

    /// 两路声音穿插着来，采样率、声道数各不一样（音乐一路、提示音一路）：经编排器、接收端一路到观众那里，
    /// 每一包都还带着它是哪一路、各带各的格式——中间没有哪一环把它们当成一路、或者把「哪一路」弄丢。
    /// （观众那一头按路各排一条时间线，见 `BrowserReceiverPageTests` 和真浏览器的 `audio-two-lanes`。）
    func testTwoSoundLanesReachTheViewerEachWithItsOwnNumberAndFormat() async throws {
        let running = try await startStreaming()
        let viewers = running.viewers
        let viewer = try await viewers.join()
        try await assertCleanPicture(running, viewer: viewer, atLeast: 10, "正常收看")
        for mark in UInt8(1)...5 {
            running.source.emitAudio(on: .alternate, sampleRate: 24000, channels: 1, mark: mark)
        }
        running.source.emitAudio(on: .mainHigh, sampleRate: 44100, channels: 2, mark: 9)
        let browser = viewers.browser(viewer)
        try await waitUntil("另外两路的声音都到了") {
            await browser.audioFrames.filter { $0.streamID != 0 }.count == 6
        }
        let packets = await browser.audioFrames
        let alternate = packets.filter { $0.streamID == 1 }
        XCTAssertEqual(alternate.map { $0.pcm16.first }, [1, 2, 3, 4, 5], "另一路：一包不少、次序不乱")
        XCTAssertTrue(alternate.allSatisfy { $0.sampleRate == 24000 && $0.channels == 1 }, "另一路带着自己的格式")
        let high = packets.filter { $0.streamID == 2 }
        XCTAssertEqual(high.map { $0.pcm16.first }, [9])
        XCTAssertTrue(high.allSatisfy { $0.sampleRate == 44100 && $0.channels == 2 })
        let main = packets.filter { $0.streamID == 0 }
        XCTAssertFalse(main.isEmpty, "一直在出的那一路是主声音")
        XCTAssertTrue(main.allSatisfy { $0.sampleRate == 48000 && $0.channels == 2 })

        try await stop(running)
        await viewers.shutdown()
        await running.world.assertNothingLeftBehind("两路声音")
    }

    func testCleanSessionStreamsPictureSoundAndTouchesAndLeavesNothingBehind() async throws {
        let running = try await startStreaming()
        let viewers = running.viewers
        let viewer = try await viewers.join()
        try await assertCleanPicture(running, viewer: viewer, atLeast: 40, "正常收看")
        try await waitUntil("声音也到了") { await viewers.audioPackets(viewer).count >= 20 }
        let sound = await viewers.audioPackets(viewer)
        XCTAssertEqual(Array(sound.prefix(3)).count, 3)

        await viewers.browser(viewer).sendTouch(id: 5, x: 0.25, y: 0.5)
        await viewers.browser(viewer).sendTouchRelease()
        let source = running.source
        try await waitUntil("触控回注到内容源") { source.touchPhases == ["began:0", "ended:0"] }

        try await stop(running)
        XCTAssertEqual(running.log.events, ["connecting(0)", "connected", "streaming"])
        await viewers.shutdown()
        await running.world.assertNothingLeftBehind("正常开停一次")
    }

    // MARK: 观众加入的每一步各断一次

    /// 先让一位观众干净地加入，数出他那条连接上握手期间收发了几次；然后每个位置重来一遍：
    /// 一位正常观众在看，第二位观众加入、在那个位置断掉。核对：正常那位的画面一帧不坏、照常在走；
    /// 之后第三位观众加入，能从关键帧看起；收尾后什么都不剩。
    func testAViewerDroppingAtAnyStepOfJoiningDoesNotDisturbTheOthers() async throws {
        let baseline = try await startStreaming()
        let first = try await baseline.viewers.join()
        try await assertCleanPicture(baseline, viewer: first, atLeast: 5, "基线")
        let joined = try XCTUnwrap(baseline.world.faults.summary().first { $0.id.endpoint == "phone:8080" })
        try await stop(baseline)
        await baseline.viewers.shutdown()
        await baseline.world.assertNothingLeftBehind("基线收尾")
        // 握手本身只有几次收发；之后每一帧都是一次 send。取前 8 次发送覆盖「升级应答、hello、format、头几帧」。
        var points: [LinkFaults.CutPoint] = [.immediately]
        for index in 0..<min(joined.sends, 8) { points.append(.beforeSend(index)) }
        for index in 0..<min(joined.receives, 4) { points.append(.beforeReceive(index)) }
        XCTAssertGreaterThanOrEqual(points.count, 8, "加入过程里至少有这么多个可以断的位置：\(joined)")

        for style in [LinkFaults.CutStyle.reset, .peerClosed] {
            for point in points {
                let what = "\(style) @ 第二位观众 \(point)"
                let running = try await startStreaming { world in
                    world.faults.inject(.cut(style, point), on: .accepted("phone:8080", ordinal: 1))
                }
                let viewers = running.viewers
                let healthy = try await viewers.join()
                try await assertCleanPicture(running, viewer: healthy, atLeast: 10, what)
                let before = await viewers.frames(healthy).count

                // 第二位观众：握手可能直接失败，也可能连上后马上断。
                let victim = Outcome { try await viewers.join() }
                try await waitUntil("\(what)：加入应在限时内有结论", timeoutSeconds: 10) { victim.isDone }

                try await assertCleanPicture(running, viewer: healthy, atLeast: before + 30, "\(what)，正常那位")
                let late = try await viewers.join()
                try await assertCleanPicture(running, viewer: late, atLeast: 10, "\(what)，之后加入的")

                try await stop(running)
                await viewers.shutdown()
                await running.world.assertNothingLeftBehind(what)
            }
        }
    }

    // MARK: 喊停

    /// 两位观众在看、其中一位不停地点屏幕的时候喊停，40 次：每次都要限时收尾、收拾干净。
    /// 取消操作在调用线程同步触发取消回调，若与收发线程共用同一把锁并在锁内恢复/写入流，可能触发互锁；
    /// 单次命中概率较低，通过多轮重复施压验证。
    func testStopWhileFramesAndTouchesFlowManyTimes() async throws {
        for round in 0..<40 {
            let what = "第 \(round) 轮：画面与触控都在流动时喊停"
            let running = try await startStreaming(seed: UInt64(round) + 1)
            let viewers = running.viewers
            let watching = try await viewers.join()
            let tapping = try await viewers.join()
            try await assertCleanPicture(running, viewer: watching, atLeast: 3, what)
            let taps = Task {
                while !Task.isCancelled {
                    await viewers.browser(tapping).sendTouch(id: 1, x: 0.5, y: 0.5)
                    await viewers.browser(tapping).sendTouchRelease()
                    await Task.yield()
                }
            }
            try await Task.sleep(nanoseconds: UInt64.random(in: 0...3_000_000))

            let run = running.run
            run.cancel()
            await running.source.stop()
            do {
                try await waitUntil("\(what)：应马上收尾", timeoutSeconds: 5) { run.isDone }
            } catch {
                taps.cancel()
                throw error
            }
            taps.cancel()
            await taps.value
            await viewers.shutdown()
            await running.world.assertNothingLeftBehind(what)
        }
    }

    /// 一位观众的连接卡在加入的半路上（变成黑洞）时喊停：不等他，限时收尾。
    func testStopWhileAViewerIsStuckHalfwayThroughJoining() async throws {
        for point in [LinkFaults.CutPoint.immediately, .beforeSend(0), .beforeSend(1), .beforeReceive(1)] {
            let what = "观众卡在 \(point) 时喊停"
            let running = try await startStreaming { world in
                world.faults.inject(.cut(.blackhole, point), on: .accepted("phone:8080", ordinal: 1))
            }
            let viewers = running.viewers
            let healthy = try await viewers.join()
            try await assertCleanPicture(running, viewer: healthy, atLeast: 5, what)
            let stuck = Outcome { try await viewers.join() }
            let faults = running.world.faults
            try await waitUntil("\(what)：第二位观众的连接已经卡住") {
                stuck.isDone || faults.summary().contains { $0.id.description == "←phone:8080#1" }
            }
            try await Task.sleep(nanoseconds: 20_000_000)

            let begun = Date()
            let run = running.run
            run.cancel()
            await running.source.stop()
            try await waitUntil("\(what)：应马上收尾", timeoutSeconds: 3) { run.isDone }
            XCTAssertLessThan(Date().timeIntervalSince(begun), 3, what)
            stuck.cancel()
            await viewers.shutdown()
            await running.world.assertNothingLeftBehind(what)
        }
    }

    // MARK: 收看中掉线

    /// 观众直接掉线（不发关闭帧）再回来：新连接从关键帧看起，声音也恢复；另一位观众全程不受影响。
    func testViewerDroppingMidStreamAndComingBackResumesPictureAndSound() async throws {
        let running = try await startStreaming()
        let viewers = running.viewers
        let steady = try await viewers.join()
        let flaky = try await viewers.join()
        try await assertCleanPicture(running, viewer: steady, atLeast: 20, "掉线前")
        try await assertCleanPicture(running, viewer: flaky, atLeast: 20, "掉线前")

        let before = await viewers.frames(steady).count
        await viewers.drop(flaky)
        let back = try await viewers.join()
        try await assertCleanPicture(running, viewer: back, atLeast: 20, "回来之后")
        try await waitUntil("回来之后声音也恢复") { await viewers.audioPackets(back).count >= 10 }
        try await assertCleanPicture(running, viewer: steady, atLeast: before + 40, "另一位观众")
        XCTAssertEqual(running.log.count("interrupted"), 0, "观众来去不算会话中断")

        try await stop(running)
        await viewers.shutdown()
        await running.world.assertNothingLeftBehind("观众掉线又回来")
    }

    /// 观众那条连接变成黑洞（车机熄火、浏览器被杀）：服务端发不动了就把它断开，别的观众照常。
    func testBlackholedViewerIsDroppedWithoutDisturbingTheOthers() async throws {
        var faults = LinkFaults()
        faults.blackholeBufferBytes = 4096
        faults.sendStallLimit = .milliseconds(300)
        let running = try await startStreaming { $0.faults.inject(faults) }
        let viewers = running.viewers
        let steady = try await viewers.join()
        let dead = try await viewers.join()
        try await assertCleanPicture(running, viewer: dead, atLeast: 10, "变黑洞前")
        let before = await viewers.frames(steady).count

        let link = try XCTUnwrap(running.world.faults.links(.accepted("phone:8080", ordinal: 1)).first)
        await link.cut(.blackhole)
        try await waitUntil("服务端放弃那位观众（把他的连接关掉）", timeoutSeconds: 10) { link.summary.closedByOwner }
        try await assertCleanPicture(running, viewer: steady, atLeast: before + 60, "另一位观众")
        await link.releasePeer()

        try await stop(running)
        await viewers.shutdown()
        await running.world.assertNothingLeftBehind("黑洞观众")
    }

    /// 观众收得慢了一阵（服务端的发送被卡住）再恢复：卡住期间别的观众不受拖累；
    /// 恢复之后他看到的画面仍然解得出来（中间丢掉的从关键帧接上）。
    func testSlowViewerRecoversWithADecodablePictureAndDoesNotHoldUpTheOthers() async throws {
        let running = try await startStreaming()
        let viewers = running.viewers
        let steady = try await viewers.join()
        let slow = try await viewers.join()
        try await assertCleanPicture(running, viewer: slow, atLeast: 10, "变慢前")
        let link = try XCTUnwrap(running.world.faults.links(.accepted("phone:8080", ordinal: 1)).first)

        link.stallSends()
        let before = await viewers.frames(steady).count
        try await assertCleanPicture(running, viewer: steady, atLeast: before + 100, "慢的那位卡住期间，另一位")
        link.resumeSends()

        let resumedFrom = await viewers.frames(slow).count
        try await assertCleanPicture(running, viewer: slow, atLeast: resumedFrom + 30, "恢复之后，慢的那位")
        try await stop(running)
        await viewers.shutdown()
        await running.world.assertNothingLeftBehind("慢观众")
    }

    func testSlowJitteryFragmentedLinksStillDeliverCleanPicturesAndOrderedTouches() async throws {
        var faults = LinkFaults()
        faults.latency = .milliseconds(2)
        faults.jitter = .milliseconds(3)
        faults.inboundChunking = .random(1...5)
        faults.outboundChunking = .random(1...31)
        let running = try await startStreaming(seed: 20_240_603) { $0.faults.inject(faults) }
        let viewers = running.viewers
        let one = try await viewers.join()
        let two = try await viewers.join(decoder: "mse")
        try await assertCleanPicture(running, viewer: one, atLeast: 40, "又慢又碎的链路")
        try await waitUntil("走 MSE 的那位也收到了片段", timeoutSeconds: 30) {
            await viewers.browser(two).fmp4FragmentCount() >= 20
        }
        for step in 0..<10 {
            await viewers.browser(one).sendTouch(id: 3, x: 0.1 + Double(step) * 0.05, y: 0.5)
        }
        await viewers.browser(one).sendTouchRelease()
        let source = running.source
        try await waitUntil("11 条触控全部回注", timeoutSeconds: 30) { source.touchPhases.count == 11 }
        XCTAssertEqual(source.touchPhases, ["began:0"] + Array(repeating: "moved:0", count: 9) + ["ended:0"])
        try await stop(running)
        await viewers.shutdown()
        await running.world.assertNothingLeftBehind("又慢又碎的链路")
    }

    // MARK: 触控回传中掉线

    /// 观众按着手指的时候掉线：内容源那头这根手指要被放开，另一位观众随后可以操作。
    func testFingerHeldWhenTheViewerDropsIsReleased() async throws {
        let running = try await startStreaming()
        let viewers = running.viewers
        let touching = try await viewers.join()
        let other = try await viewers.join()
        try await assertCleanPicture(running, viewer: touching, atLeast: 10, "按下之前")
        await viewers.browser(touching).sendTouch(id: 9, x: 0.3, y: 0.3)
        let source = running.source
        try await waitUntil("按下回注到内容源") { source.heldSlots == [0] }
        await viewers.drop(touching)
        try await waitUntil("观众掉线后手指被放开", timeoutSeconds: 8) { source.heldSlots.isEmpty }

        await viewers.browser(other).sendTouch(id: 1, x: 0.6, y: 0.6)
        try await waitUntil("另一位观众可以接着操作") { source.heldSlots == [0] }
        await viewers.browser(other).sendTouchRelease()
        try await waitUntil("抬起") { source.heldSlots.isEmpty }
        try await stop(running)
        await viewers.shutdown()
        await running.world.assertNothingLeftBehind("按着手指时观众掉线")
    }

    // MARK: 起不来

    /// 端口被占着：起服务失败，报的是「本地地址已被占用」，什么都不留下。
    func testListeningPortInUseFailsCleanly() async throws {
        let world = FaultWorld()
        let squatter = try world.wire.listen(on: TransportEndpoint("phone:8080"))
        let sink = makeSink()
        let source = ScriptedSource()
        let env = world.env
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink,
                peer: DiscoveredPeer(id: "browser-receiver", name: "browser", sinkID: sink.id), env: env)
        }
        try await waitUntil("起服务应在限时内失败") { run.isDone }
        XCTAssertEqual(run.error as? TransportError, .addressInUse)
        XCTAssertEqual(source.startCount, 0, "服务没起来，内容源不该被启动")
        await squatter.close()
        await world.assertNothingLeftBehind("端口被占")
    }
}
