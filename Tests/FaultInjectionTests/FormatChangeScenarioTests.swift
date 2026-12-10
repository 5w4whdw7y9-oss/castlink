import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 接收端要的画面格式变了：重连后协商出不一样的结果，或者在一条会话的中途改。
///
/// 真接收端上出过的事（测试台）：断开后车机按另一个尺寸来连，编排器只向内容源要了一个关键帧，源照旧按上一次的
/// 尺寸出画面；车机的首帧尺寸检查不过，之后的帧全部丢掉——全程黑屏，而我们这头一切「正常」。
///
/// 这里是编排器这一层的场景（接收端是可以摆布的那一个，内容源由用例一帧一帧给）。要求：
/// - 格式变了，内容源跟着换：新格式的第一帧是关键帧，车机收到的画面按次序一帧不坏；
/// - 内容源换不了而尺寸又变了：这次投屏当场以「协商失败」结束，不留着一条出不了画面的会话，也不重连；
///   只是帧率、带不带声音变了则照常继续；
/// - 换格式和喊停、会话断开撞在一起：喊停限时返回，断开照常重连，两次换格式不会交错着进到内容源里；
/// - 收尾之后没有人还订阅着会话的格式，内容源已经停了。
///
/// 整条亿连路径上的同类场景在 `EasyConnFormatChangeScenarioTests`。
final class FormatChangeScenarioTests: XCTestCase {
    private static let wide = NegotiatedFormat(
        width: 1904, height: 672, fps: 30, videoCodec: .h264, hasAudio: true)
    private static let wider = NegotiatedFormat(
        width: 2336, height: 816, fps: 30, videoCodec: .h264, hasAudio: false)
    private static let narrow = NegotiatedFormat(
        width: 944, height: 672, fps: 30, videoCodec: .h264, hasAudio: true)

    private struct Rig {
        let sink: StagedSink
        let source = ScriptedSource(audio: true)
        let clock = VirtualClock()
        let log = SessionLog()
        let formatCallbacks = Locked<[NegotiatedFormat]>([])
        let run: Outcome<Void>

        init(formats: [NegotiatedFormat], maxReconnects: Int = 4) {
            let sink = StagedSink(formats: formats)
            self.sink = sink
            let (source, clock, log, formatCallbacks) = (
                self.source, self.clock, self.log, self.formatCallbacks
            )
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock))
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: sink.peer, env: env, maxReconnects: maxReconnects,
                    backoff: .milliseconds(5), onEvent: { log.record($0) },
                    onFormatChange: { format in formatCallbacks.update { $0.append(format) } })
            }
        }

        /// 第一条会话连上、内容源启动，开始定时出帧（带声音），并且已经在收画面。
        func streaming() async throws {
            let (sink, source) = (self.sink, self.source)
            try await waitUntil("第一条会话连上、内容源已启动") { sink.sessions.count == 1 && source.startCount == 1 }
            source.startTicking(audio: true)
            try await waitUntil("第一条会话在收画面") { sink.sessions[0].frames.count >= 10 }
        }

        /// 当前这条会话断了，等编排器退避完连上下一条。
        func reconnect(after index: Int) async throws {
            let (sink, clock) = (self.sink, self.clock)
            sink.sessions[index].reportClosed()
            try await waitUntil("第 \(index + 1) 条会话断开后进入退避") { clock.pendingCount >= 1 }
            clock.advance(by: .milliseconds(5))
            try await waitUntil("连上第 \(index + 2) 条会话") { sink.sessions.count == index + 2 }
        }

        func stop(file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let run = self.run
            try await waitUntil("喊停后收尾", timeoutSeconds: 5, file: file, line: line) { run.isDone }
            for (index, session) in sink.sessions.enumerated() {
                XCTAssertTrue(session.isTornDown, "第 \(index + 1) 条会话没有拆", file: file, line: line)
                XCTAssertEqual(
                    session.formatWatchers, 0, "收尾后还有人订阅着第 \(index + 1) 条会话的格式", file: file, line: line)
            }
            XCTAssertEqual(source.reformatsInFlight, 0, "收尾后还有换格式的调用没返回", file: file, line: line)
            XCTAssertLessThanOrEqual(
                source.mostConcurrentReformats, 1, "两次换格式交错着进了内容源", file: file, line: line)
        }
    }

    private static func size(_ format: NegotiatedFormat) -> String { "\(format.width)x\(format.height)" }

    /// 一条会话收到的画面：按次序解得出来，关键帧的尺寸先后是 `sizes`（相邻相同的并成一个）。
    ///
    /// - Parameter fromFirstFrame: 第一帧就得是关键帧。内容源换了格式、或者这是第一条会话时成立；重连后格式没变的，
    ///   编排器只是去要一个关键帧，它到之前的几帧增量帧由接收端自己丢（这个可以摆布的接收端不丢），那时给 false。
    private func assertPicture(
        _ session: StagedSession, sizes: [NegotiatedFormat], fromFirstFrame: Bool = true, _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let frames = session.frames
        if fromFirstFrame {
            XCTAssertTrue(
                frames.firstIsKeyframe && frames.isClean, "\(what)：\(frames.summary)", file: file, line: line)
        } else {
            XCTAssertTrue(
                frames.isCleanFromFirstKeyframe, "\(what)：从第一个关键帧起应当一帧不坏；\(frames.summary)", file: file,
                line: line)
        }
        var runs: [String] = []
        for size in session.keyframeSizes where runs.last != size { runs.append(size) }
        XCTAssertEqual(runs, sizes.map(Self.size), "\(what)：关键帧尺寸的先后", file: file, line: line)
    }

    // MARK: 重连后协商出的不一样

    /// 第二条会话要的尺寸不同、也不要声音了：新会话收到的第一帧就是新尺寸的关键帧，旧尺寸的画面一帧都不进新会话；
    /// 内容源没有重新启动，是在原来那条帧流上换的。
    func testAfterAReconnectTheSourceFollowsTheNewSessionsFormat() async throws {
        let rig = Rig(formats: [Self.wide, Self.wider])
        try await rig.streaming()
        let sink = rig.sink
        try await waitUntil("第一条会话也在收声音") { sink.sessions[0].audioCount >= 5 }

        try await rig.reconnect(after: 0)
        try await waitUntil("新会话在收画面") { sink.sessions[1].frames.count >= 10 }
        assertPicture(sink.sessions[0], sizes: [Self.wide], "第一条会话")
        assertPicture(sink.sessions[1], sizes: [Self.wider], "重连后的会话")
        XCTAssertEqual(rig.source.negotiated, Self.wider, "内容源现在用的应当是新会话协商出的格式（尺寸、要不要声音）")
        XCTAssertEqual(rig.source.formatsReformattedTo, [Self.wider])
        XCTAssertEqual(rig.source.startCount, 1, "内容源不重新启动")
        XCTAssertEqual(rig.source.keyframeRequests, 0, "换了格式之后的第一帧本来就是关键帧，不用另要")
        XCTAssertEqual(rig.formatCallbacks.value, [], "重连后协商出的格式不走「中途改格式」的回调")
        try await rig.stop()
    }

    /// 重连后要的格式和内容源正在出的一样：不换，照旧只要一个关键帧。
    func testAfterAReconnectWithTheSameFormatOnlyAKeyframeIsRequested() async throws {
        let rig = Rig(formats: [Self.wide, Self.wide])
        try await rig.streaming()
        try await rig.reconnect(after: 0)
        let (sink, source) = (rig.sink, rig.source)
        try await waitUntil("新会话收到关键帧之后的画面") {
            sink.sessions[1].keyframeSizes.count >= 1 && sink.sessions[1].frames.count >= 20
        }
        assertPicture(sink.sessions[1], sizes: [Self.wide], fromFirstFrame: false, "重连后的会话")
        XCTAssertEqual(source.formatsReformattedTo, [], "格式没变，不该让内容源换")
        XCTAssertEqual(source.keyframeRequests, 1)
        try await rig.stop()
    }

    /// 中途换过一次格式之后会话断了，新会话要的又是最初那个：内容源得换回去。
    func testAReconnectAfterAMidSessionChangeGoesBackToWhatTheNewSessionAsksFor() async throws {
        let rig = Rig(formats: [Self.wide, Self.wide])
        try await rig.streaming()
        let (sink, source) = (rig.sink, rig.source)
        sink.sessions[0].changeFormat(to: Self.narrow)
        try await waitUntil("内容源换到窄的") { source.negotiated == Self.narrow }
        let before = sink.sessions[0].frames.count
        try await waitUntil("换了之后画面接着走") { sink.sessions[0].frames.count >= before + 10 }

        try await rig.reconnect(after: 0)
        try await waitUntil("新会话在收画面") { sink.sessions[1].frames.count >= 10 }
        assertPicture(sink.sessions[0], sizes: [Self.wide, Self.narrow], "第一条会话")
        assertPicture(sink.sessions[1], sizes: [Self.wide], "重连后的会话")
        XCTAssertEqual(source.formatsReformattedTo, [Self.narrow, Self.wide])
        try await rig.stop()
    }

    // MARK: 会话中途改

    /// 会话中途接收端改了尺寸：不重连，内容源在原来的帧流上换，画面按次序一帧不坏，回调里报出新格式。
    func testAMidSessionFormatChangeIsFollowedWithoutReconnecting() async throws {
        let rig = Rig(formats: [Self.wide])
        try await rig.streaming()
        let (sink, source, callbacks) = (rig.sink, rig.source, rig.formatCallbacks)
        let session = sink.sessions[0]
        session.changeFormat(to: Self.narrow)
        try await waitUntil("回调报出新格式") { callbacks.value == [Self.narrow] }
        let before = session.frames.count
        try await waitUntil("换了之后画面接着走") { session.frames.count >= before + 20 }

        assertPicture(session, sizes: [Self.wide, Self.narrow], "中途改尺寸的会话")
        XCTAssertEqual(source.negotiated, Self.narrow)
        XCTAssertEqual(sink.sessions.count, 1, "中途改格式不该重连")
        XCTAssertEqual(rig.log.count("interrupted"), 0)
        XCTAssertEqual(source.startCount, 1)
        try await rig.stop()
    }

    /// 接连改好几次：一次一次换，不交错；最后停在最后要的那个上。
    /// 中间的那几次不要求每一次都交给内容源（格式是状态，少重开一次编码器更好），只要求给到的次序不乱。
    func testRapidFormatChangesAreAppliedOneAtATimeAndEndOnTheLastOne() async throws {
        let rig = Rig(formats: [Self.wide])
        try await rig.streaming()
        let (sink, source) = (rig.sink, rig.source)
        let session = sink.sessions[0]
        let steps = [Self.narrow, Self.wider, Self.wide, Self.narrow, Self.wider]
        for format in steps { session.changeFormat(to: format) }
        try await waitUntil("内容源停在最后要的那个格式上") { source.negotiated == Self.wider }
        let before = session.frames.count
        try await waitUntil("之后画面接着走") { session.frames.count >= before + 20 }

        let applied = source.formatsReformattedTo
        XCTAssertEqual(applied.last, Self.wider, "最后一次换成的是最后要的那个")
        var remaining = steps[...]
        for format in applied {
            guard let index = remaining.firstIndex(of: format) else {
                XCTFail("给到内容源的次序乱了：要的是 \(steps.map(Self.size))，给的是 \(applied.map(Self.size))")
                break
            }
            remaining = remaining[(index + 1)...]
        }
        XCTAssertLessThanOrEqual(source.mostConcurrentReformats, 1, "两次换格式不能交错着进到内容源里")
        let frames = session.frames
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "接连改尺寸的会话：\(frames.summary)")
        XCTAssertEqual(session.keyframeSizes.last, Self.size(Self.wider), "最后的画面是最后要的尺寸")
        XCTAssertEqual(sink.sessions.count, 1)
        try await rig.stop()
    }

    // MARK: 内容源换不了

    /// 内容源中途换不了格式，重连后接收端要的尺寸又变了：这次投屏以「协商失败」结束。
    /// 新会话拆掉、内容源停掉，不再重连——再连多少次，按旧尺寸出的画面接收端也解不了。
    func testASourceThatCannotReformatEndsTheCastWhenTheNewSessionWantsAnotherSize() async throws {
        let rig = Rig(formats: [Self.wide, Self.wider])
        rig.source.refuseReformat()
        try await rig.streaming()
        let (sink, source, run) = (rig.sink, rig.source, rig.run)
        sink.sessions[0].reportClosed()
        let clock = rig.clock
        try await waitUntil("进入退避") { clock.pendingCount >= 1 }
        clock.advance(by: .milliseconds(5))
        try await waitUntil("投屏自己结束", timeoutSeconds: 5) { run.isDone }

        guard case .negotiationFailed(let reason)? = run.error as? ProtocolError else {
            return XCTFail("应当以协商失败结束，实际是 \(String(describing: run.error))")
        }
        XCTAssertTrue(reason.contains("1904x672") && reason.contains("2336x816"), "原因里要写着新旧尺寸：\(reason)")
        XCTAssertEqual(sink.sessions.count, 2)
        XCTAssertTrue(sink.sessions[1].isTornDown, "连上的那条新会话要拆掉")
        XCTAssertEqual(sink.sessions[1].frames.count, 0, "按旧尺寸出的画面一帧都不该进新会话")
        XCTAssertEqual(source.stopCount, 1, "内容源要停掉")
        XCTAssertEqual(sink.connectAttempts, 2, "不再重连")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(sink.connectAttempts, 2)
        XCTAssertEqual(sink.sessions[1].formatWatchers, 0)
    }

    /// 同上，但是在一条会话的中途改的尺寸：这条会话不再往下送，投屏以「协商失败」结束，不重连。
    func testASourceThatCannotReformatEndsTheCastWhenTheSizeChangesMidSession() async throws {
        let rig = Rig(formats: [Self.wide])
        rig.source.refuseReformat()
        try await rig.streaming()
        let (sink, source, run) = (rig.sink, rig.source, rig.run)
        sink.sessions[0].changeFormat(to: Self.narrow)
        try await waitUntil("投屏自己结束", timeoutSeconds: 5) { run.isDone }

        guard case .negotiationFailed? = run.error as? ProtocolError else {
            return XCTFail("应当以协商失败结束，实际是 \(String(describing: run.error))")
        }
        XCTAssertTrue(sink.sessions[0].isTornDown)
        XCTAssertEqual(source.stopCount, 1, "内容源要停掉")
        XCTAssertEqual(sink.connectAttempts, 1, "不重连")
        XCTAssertEqual(rig.formatCallbacks.value, [], "没换成，不该报「格式变了」")
        XCTAssertEqual(sink.sessions[0].formatWatchers, 0)
    }

    /// 内容源换不了格式，但变的只是帧率、带不带声音：画面还是那个尺寸，接收端照样解得了，接着投。
    func testASourceThatCannotReformatCarriesOnWhenOnlyFrameRateOrAudioChanges() async throws {
        let quieter = NegotiatedFormat(width: 1904, height: 672, fps: 25, videoCodec: .h264, hasAudio: false)
        let rig = Rig(formats: [Self.wide, quieter])
        rig.source.refuseReformat()
        try await rig.streaming()
        let (sink, source, callbacks) = (rig.sink, rig.source, rig.formatCallbacks)

        // 重连后只是帧率和声音不一样。
        try await rig.reconnect(after: 0)
        try await waitUntil("新会话收到关键帧之后的画面") {
            sink.sessions[1].keyframeSizes.count >= 1 && sink.sessions[1].frames.count >= 20
        }
        assertPicture(sink.sessions[1], sizes: [Self.wide], fromFirstFrame: false, "重连后的会话")
        XCTAssertEqual(source.keyframeRequests, 1, "源没换格式：新会话照旧要一个关键帧")

        // 会话中途再改一次帧率。
        let slower = NegotiatedFormat(width: 1904, height: 672, fps: 15, videoCodec: .h264, hasAudio: false)
        sink.sessions[1].changeFormat(to: slower)
        try await waitUntil("回调报出新格式") { callbacks.value == [slower] }
        let before = sink.sessions[1].frames.count
        try await waitUntil("画面接着走") { sink.sessions[1].frames.count >= before + 10 }
        XCTAssertFalse(rig.run.isDone, "只是帧率变了，投屏不该结束")
        XCTAssertEqual(sink.sessions.count, 2, "也不该重连")
        try await rig.stop()
    }

    // MARK: 换格式和别的事撞在一起

    /// 内容源正在换格式（换得很慢）的时候喊停：限时返回，换格式的调用也返回了，没有人还订阅着会话的格式。
    func testStopWhileTheSourceIsStillReformattingReturnsPromptly() async throws {
        let rig = Rig(formats: [Self.wide])
        try await rig.streaming()
        let source = rig.source
        source.blockReformat()
        rig.sink.sessions[0].changeFormat(to: Self.narrow)
        try await waitUntil("内容源正卡在换格式里") { source.reformatsInFlight == 1 }

        let begun = Date()
        try await rig.stop()
        XCTAssertLessThan(Date().timeIntervalSince(begun), 2, "喊停不该等那次换不完的格式")
        XCTAssertNil(rig.run.error.flatMap { $0 as? ProtocolError }, "被喊停打断的换格式不算协商失败")
    }

    /// 内容源正在换格式的时候会话断了：那次换格式被打断不算失败，照常重连；新会话要什么格式就换成什么。
    func testASessionDyingWhileTheSourceIsReformattingStillReconnects() async throws {
        let rig = Rig(formats: [Self.wide, Self.wider])
        try await rig.streaming()
        let (sink, source) = (rig.sink, rig.source)
        source.blockReformat()
        sink.sessions[0].changeFormat(to: Self.narrow)
        try await waitUntil("内容源正卡在换格式里") { source.reformatsInFlight == 1 }

        sink.sessions[0].reportClosed()
        try await waitUntil("被打断的那次换格式返回") { source.reformatsInFlight == 0 }
        source.blockReformat(false)
        let clock = rig.clock
        try await waitUntil("进入退避") { clock.pendingCount >= 1 }
        clock.advance(by: .milliseconds(5))
        try await waitUntil("连上新会话并出画面") { sink.sessions.count == 2 && sink.sessions[1].frames.count >= 10 }

        XCTAssertFalse(rig.run.isDone, "被打断的换格式不该让投屏结束")
        assertPicture(sink.sessions[1], sizes: [Self.wider], "重连后的会话")
        XCTAssertEqual(source.formatsReformattedTo, [Self.wider], "窄的那次没换成，后来换成了新会话要的")
        XCTAssertEqual(source.negotiated, Self.wider)
        try await rig.stop()
    }

    /// 改格式、会话断开、喊停轮着撞 60 次：每次都限时收尾，画面按次序解得出来，两次换格式从不交错。
    func testFormatChangesCollidingWithDisconnectsAndStopsManyTimes() async throws {
        let formats = [Self.wide, Self.narrow, Self.wider]
        for round in 0..<60 {
            // 撞在哪一刻由调度决定，重放不了；失败信息里带上这一轮等了多久。
            let delay = UInt64.random(in: 500_000...6_000_000)
            let what = "第 \(round) 轮（喊停前等了 \(delay / 1000) 微秒）"
            let rig = Rig(formats: (0..<6).map { formats[($0 + round) % formats.count] }, maxReconnects: 8)
            try await rig.streaming()
            let (sink, source, clock) = (rig.sink, rig.source, rig.clock)
            // 一边改格式，一边让会话断开，隔几微秒喊停。
            let churn = Task {
                var step = 0
                while !Task.isCancelled {
                    let sessions = sink.sessions
                    if let live = sessions.last, !live.isTornDown {
                        live.changeFormat(to: formats[(step + round) % formats.count])
                        if step % 3 == 2 { live.reportClosed() }
                    }
                    if clock.pendingCount >= 1 { clock.advance(by: .milliseconds(5)) }
                    step += 1
                    try? await Task.sleep(nanoseconds: 200_000)
                }
            }
            try await Task.sleep(nanoseconds: delay)
            churn.cancel()
            await churn.value
            do {
                try await rig.stop()
            } catch {
                XCTFail("\(what)：\(error)")
                return
            }
            for (index, session) in sink.sessions.enumerated() {
                // 重连后格式没变的会话，开头会有几帧等关键帧的增量帧（这个接收端不自己丢）：从第一个关键帧算起。
                let frames = session.frames
                XCTAssertTrue(
                    session.keyframeSizes.isEmpty || frames.isCleanFromFirstKeyframe,
                    "\(what)，第 \(index + 1) 条会话：从第一个关键帧起应当一帧不坏；\(frames.summary)")
            }
            XCTAssertLessThanOrEqual(source.mostConcurrentReformats, 1, what)
        }
    }
}
