import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 亿连路径在各种故障下的表现：不挂死、能重连、重连后的画面解得出来、资源收得干净。
final class EasyConnFaultScenarioTests: XCTestCase {
    /// 保活空帧 5ms、判活 400ms、再次邀请前的冷却 5ms：故障场景里这几种「等」都很快到头。（冷却默认 200ms，
    /// 这里的时钟是真时间，不压的话每次重连都要真等这么久。）
    /// `livenessTimeout` 给 nil 是整个不判活。
    ///
    /// 握手时限给 3 秒，不压：这里的握手都是该成的，成不成不是这些场景要看的（握手超时自己的用例在
    /// `EasyConnConnectFailureTests`、`EasyConnHandshakeProgressTests`）。原来压到 300ms，时间是真的，机器一挤
    /// 车机的四条连接 300ms 里反连不完，用例就红在「等待车机反连各通道」上——机器挤的时候有四条这样红过，
    /// 「慢、抖、碎的链路」那一条在每条连接再晚 30 毫秒收到时 10 遍红 7 遍。放到 3 秒不拖慢谁：这个类里没有
    /// 哪一条是靠等满握手时限往下走的（「握手每一步各断一次」断的是连接，当场就知道），整个类还是 7 秒上下。
    /// - Parameter lateCloseLimit: 判了失败的会话收尾时，连接留着晚点关的时限；nil 是当场关。
    private func makeSink(
        livenessTimeout: TimeSpan? = .milliseconds(400),
        lateCloseLimit: TimeSpan? = EasyConnReverseSink.defaultLateCloseLimit
    ) -> EasyConnReverseSink {
        EasyConnReverseSink(
            handshakeTimeoutNanos: 3_000_000_000, pullHoldNanos: 5_000_000,
            livenessTimeout: livenessTimeout, inviteCooldown: .milliseconds(5), lateCloseLimit: lateCloseLimit
        )
    }

    private func peer(_ sink: EasyConnReverseSink) -> DiscoveredPeer {
        DiscoveredPeer(id: "car:10930", name: "scripted", sinkID: sink.id)
    }

    private typealias Running = RunningCast<ScriptedEasyConnCar>

    private func startStreaming(
        seed: UInt64 = 1, maxReconnects: Int = 4, livenessTimeout: TimeSpan? = .milliseconds(400),
        prepare: (FaultWorld) -> Void = { _ in }
    ) async throws -> Running {
        let world = FaultWorld(seed: seed)
        prepare(world)
        let car = ScriptedEasyConnCar(fabric: world.wire)
        try car.start()
        let sink = makeSink(livenessTimeout: livenessTimeout)
        return try await FaultScenarios.startStreaming(
            world: world, receiver: car, sink: sink, peer: peer(sink), maxReconnects: maxReconnects)
    }

    private func stop(_ running: Running, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await FaultScenarios.stop(running, file: file, line: line)
    }

    // MARK: 没有故障时

    func testCleanSessionStreamsTouchesAndLeavesNothingBehind() async throws {
        let running = try await startStreaming()
        let car = running.receiver
        try await waitUntil("车机收到 40 帧") { (car.latest?.frames.count ?? 0) >= 40 }
        await car.sendTouch(type: 2, x: 476, y: 168)
        await car.sendTouch(type: 3, x: 500, y: 200)
        await car.sendTouch(type: 1, x: 500, y: 200)
        let source = running.source
        try await waitUntil("触控回注到内容源") { source.touchPhases == ["began:0", "moved:0", "ended:0"] }

        try await stop(running)
        let frames = try XCTUnwrap(car.latest?.frames)
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "车机收到的画面：\(frames.summary)")
        XCTAssertEqual(car.latest?.rejectedFirstFrames, 0)
        XCTAssertEqual(running.log.events, ["connecting(0)", "connected", "streaming"])
        XCTAssertEqual(source.heldSlots, [])
        await car.shutdown()
        await running.world.assertNothingLeftBehind("正常开停一次")
    }

    /// 投一遍停掉，再投一遍、这一遍内容源一帧不出：车机上不该冒出上一遍的最后一幅画面。
    ///
    /// 实测中曾见过：手机的车载界面没起来，车机屏上却每次开投都先出上一遍投屏留下
    /// 的画面、然后不动。垫上一个关键帧只管同一次投屏里的重连（编排器每一次投屏开头叫一次 `castBegins`）。
    func testASecondCastDoesNotStartWithThePictureOfTheFirst() async throws {
        let world = FaultWorld(seed: 1)
        let car = ScriptedEasyConnCar(fabric: world.wire)
        try car.start()
        let sink = makeSink()
        let target = peer(sink)
        let first = try await FaultScenarios.startStreaming(
            world: world, receiver: car, sink: sink, peer: target)
        try await waitUntil("第一遍：车机收到 20 帧") { (car.latest?.frames.count ?? 0) >= 20 }
        try await stop(first)
        let sessions = car.sessionCount

        // 第二遍：内容源起来了，但一帧都不交。
        let (source, log, env) = (ScriptedSource(audio: false), SessionLog(), world.env)
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: target, env: env, maxReconnects: 0,
                backoff: .milliseconds(5),
                onEvent: { log.record($0) })
        }
        try await waitUntil("第二遍：车机在来要画面了") {
            (car.sessionCount > sessions && car.latest?.stage == 5) || run.isDone
        }
        XCTAssertFalse(run.isDone, "第二遍应当连着")
        // 让车机要上几轮（没有画面时宿压 5 毫秒回一个空帧）。
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(car.latest?.frames.count, 0, "车机在第二遍里收到了画面：是上一遍留下的那一幅")
        XCTAssertEqual(world.notes.notes(about: "easyconn.video.primed").count, 0)

        run.cancel()
        await source.stop()
        try await waitUntil("喊停后编排器收尾", timeoutSeconds: 10) { run.isDone }
        // 第二遍的总账：车机来要过，答的全是空帧。
        let pulls = try XCTUnwrap(world.notes.notes(about: "easyconn.pulls").last)
        XCTAssertEqual(pulls["pulls"], pulls["empty"])
        XCTAssertNotEqual(pulls["pulls"], "0")
        await car.shutdown()
        await world.assertNothingLeftBehind("投一遍停掉再投一遍")
    }

    // MARK: 推流中掉线

    /// 等新会话在车机上出画面并核对解得出来；亿连车机另外不能因首帧尺寸检查丢帧。
    private func assertPictureRecovers(
        _ running: Running, afterSessions before: Int, _ what: String, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await FaultScenarios.assertPictureRecovers(
            running.receiver, afterSessions: before, what, file: file, line: line)
        XCTAssertEqual(
            running.receiver.latest?.rejectedFirstFrames, 0, "\(what)：重连后的首帧被车机的尺寸检查丢掉了", file: file,
            line: line)
    }

    /// 车机断电（它那头的连接全部关掉）：编排器报中断、退避、重连，新会话从关键帧起。
    func testCarPowerOffMidStreamReconnectsFromAKeyframe() async throws {
        let running = try await startStreaming()
        let car = running.receiver
        try await waitUntil("车机收到 30 帧") { (car.latest?.frames.count ?? 0) >= 30 }
        await car.powerOff()
        try await assertPictureRecovers(running, afterSessions: 1, "车机断电")
        XCTAssertEqual(
            Array(running.log.events.prefix(7)),
            [
                "connecting(0)", "connected", "streaming", "interrupted", "connecting(1)", "connected",
                "streaming",
            ])
        XCTAssertGreaterThanOrEqual(running.source.keyframeRequests, 1, "重连后要向内容源要一个关键帧")
        XCTAssertEqual(running.source.startCount, 1, "内容源跨重连续用，不重启")
        try await stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("车机断电后重连再停")
    }

    /// 推流中单独把某一条连接复位（四条各试一次）：真车机会拆掉整条会话，手机这头要整会话重连。
    func testResetOfAnySingleChannelMidStreamReconnects() async throws {
        for endpoint in ["phone:10922#0", "phone:10922#1", "phone:10711#0", "phone:10710#0"] {
            let running = try await startStreaming()
            let car = running.receiver
            try await waitUntil("车机收到 20 帧") { (car.latest?.frames.count ?? 0) >= 20 }
            let link = try XCTUnwrap(
                running.world.faults.links().first { $0.id.description == "←\(endpoint)" }, "找不到 \(endpoint)")
            await link.cut(.reset)
            try await assertPictureRecovers(running, afterSessions: 1, "复位 \(endpoint)")
            XCTAssertEqual(running.log.count("interrupted"), 1, "复位 \(endpoint)：应当只中断一次")
            try await stop(running)
            await car.shutdown()
            await running.world.assertNothingLeftBehind("复位 \(endpoint) 后重连再停")
        }
    }

    /// 黑洞（热点掉了、车机断电却没人通知）：所有连接同时变成有去无回。手机这头必须自己发现，
    /// 不能一直显示「正在投屏」。
    func testBlackholeMidStreamIsNoticedAndReconnects() async throws {
        let running = try await startStreaming()
        let car = running.receiver
        try await waitUntil("车机收到 20 帧") { (car.latest?.frames.count ?? 0) >= 20 }
        await running.world.faults.cutAll(.blackhole)
        let log = running.log
        let cutAt = Date()
        try await waitUntil("黑洞之后手机应当自己发现连接已死", timeoutSeconds: 8) { log.count("interrupted") >= 1 }
        let noticedAfter = Date().timeIntervalSince(cutAt)
        XCTAssertGreaterThan(noticedAfter, 0.3, "判活时限是 400ms，不该更早就判死")
        // 对端自己判活超时后也拆了它那一头；之后的邀请照常接。
        await car.powerOff()
        for link in running.world.faults.links() { await link.releasePeer() }
        try await assertPictureRecovers(running, afterSessions: 1, "黑洞")
        try await stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("黑洞后重连再停")
    }

    /// 车机整台僵住（连接都在，但不拉帧、不发心跳）：从手机这头看与黑洞无异，同样要判死重连。
    /// 只是一小会儿不拉帧、心跳还在的车机（界面卡了一下）不算死——那条在下面「卡住不拉帧」的用例里。
    func testFrozenCarIsDeclaredDeadAndReconnected() async throws {
        let running = try await startStreaming()
        let car = running.receiver
        try await waitUntil("车机收到 20 帧") { (car.latest?.frames.count ?? 0) >= 20 }
        car.freeze(true)
        let log = running.log
        try await waitUntil("僵住的车机被判死", timeoutSeconds: 8) { log.count("interrupted") >= 1 }
        car.freeze(false)
        await car.powerOff()
        try await assertPictureRecovers(running, afterSessions: 1, "车机僵住")
        try await stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("车机僵住后重连再停")
    }

    /// 车机卡住不拉帧一阵子再恢复：手机这头不能挂死，恢复后的画面必须解得出来
    /// （积压的增量帧丢掉、从新的关键帧接上）。
    ///
    /// 这条用例里不判活。卡住多久是按「源又出了 150 帧」算的，平时不到半秒；机器忙的时候这 150 帧能拖过
    /// 视频口「卡住」的门槛（当时 3.3 秒，现在 5 秒）——画面口本该一直有拉帧请求，别的通道还有心跳而它静默这么久，判活就认定这条通道卡住了
    /// （那是对的，判活自己的用例在看），会话数就不是 1。以前只把总的静默时限放到 5 秒，各条通道
    /// 「卡住」的时限没跟着放，限核全量里撞到过（把卡住的那一段放长到 3.4 秒必现，原话一样）。
    func testCarThatStopsPullingRecoversWithADecodablePicture() async throws {
        let running = try await startStreaming(livenessTimeout: nil)
        let car = running.receiver
        try await waitUntil("车机收到 20 帧") { (car.latest?.frames.count ?? 0) >= 20 }
        let before = car.latest?.frames.count ?? 0
        let emittedBefore = running.source.emittedFrames
        car.holdPulls(true)
        let source = running.source
        try await waitUntil("卡住期间内容源继续出了 150 帧（发帧循环没被拖住）") {
            source.emittedFrames >= emittedBefore + 150
        }
        car.holdPulls(false)
        try await waitUntil("恢复后车机又收到 40 帧") { (car.latest?.frames.count ?? 0) >= before + 40 }
        let frames = try XCTUnwrap(car.latest?.frames)
        XCTAssertTrue(frames.isClean, "卡住再恢复之后：\(frames.summary)")
        XCTAssertEqual(car.sessions.count, 1, "只是卡住，不该重连")
        XCTAssertGreaterThanOrEqual(source.keyframeRequests, 1, "清掉积压后要向内容源要关键帧")
        try await stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("卡住再恢复之后")
    }

    /// 慢、抖、碎的链路（全部连接都带时延、抖动、随机分块）：画面照样解得出来，触控次序不乱。
    func testSlowJitteryFragmentedLinkStillDeliversACleanPicture() async throws {
        var faults = LinkFaults()
        faults.latency = .milliseconds(3)
        faults.jitter = .milliseconds(4)
        faults.inboundChunking = .random(1...7)
        faults.outboundChunking = .random(1...19)
        let running = try await startStreaming(seed: 20_240_601) { $0.faults.inject(faults) }
        let car = running.receiver
        try await waitUntil("车机收到 60 帧", timeoutSeconds: 60) { (car.latest?.frames.count ?? 0) >= 60 }
        for step in 0..<10 { await car.sendTouch(type: step == 0 ? 2 : 3, x: 100 + step * 10, y: 300) }
        await car.sendTouch(type: 1, x: 190, y: 300)
        let source = running.source
        try await waitUntil("11 条触控全部回注", timeoutSeconds: 60) { source.touchPhases.count == 11 }
        XCTAssertEqual(source.touchPhases, ["began:0"] + Array(repeating: "moved:0", count: 9) + ["ended:0"])
        let positions = source.inputs.compactMap { event -> Double? in
            guard case .touch(let touch) = event else { return nil }
            return touch.point.x
        }
        XCTAssertEqual(positions, positions.sorted(), "触控位置应当按发出的次序到达")
        let frames = try XCTUnwrap(car.latest?.frames)
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "慢而碎的链路上：\(frames.summary)")
        XCTAssertEqual(car.sessions.count, 1)
        try await stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("慢而碎的链路")
    }

    // MARK: 触控回传中掉线

    /// 手指按着的时候会话断了：内容源必须收到抬起（或取消），否则手机那头这根手指一直按着。
    func testFingerHeldWhenTheSessionDiesIsReleased() async throws {
        let running = try await startStreaming()
        let car = running.receiver
        try await waitUntil("车机收到 20 帧") { (car.latest?.frames.count ?? 0) >= 20 }
        await car.sendTouch(type: 2, x: 476, y: 168, slot: 0)
        await car.sendTouch(type: 2, x: 900, y: 300, slot: 1)
        let source = running.source
        try await waitUntil("两根手指的按下回注到内容源") { source.heldSlots == [0, 1] }
        await car.powerOff()
        try await waitUntil("会话断开后两根手指都应被放开", timeoutSeconds: 8) { source.heldSlots.isEmpty }
        try await assertPictureRecovers(running, afterSessions: 1, "按着手指时断线")
        try await stop(running)
        await car.shutdown()
        await running.world.assertNothingLeftBehind("按着手指时断线")
    }

    /// 手指按着的时候用户喊停：同样不能留下按着的手指。
    func testFingerHeldWhenTheUserStopsIsReleased() async throws {
        let running = try await startStreaming()
        let car = running.receiver
        try await waitUntil("车机收到 20 帧") { (car.latest?.frames.count ?? 0) >= 20 }
        await car.sendTouch(type: 2, x: 476, y: 168, slot: 0)
        let source = running.source
        try await waitUntil("按下回注到内容源") { source.heldSlots == [0] }
        try await stop(running)
        try await waitUntil("喊停之后内容源那头的手指被放开") { source.heldSlots.isEmpty }
        await car.shutdown()
        await running.world.assertNothingLeftBehind("按着手指时喊停")
    }

    // MARK: 喊停

    private static let handshakeLinks = [
        "→car:10930#0", "←phone:10922#0", "←phone:10922#1", "←phone:10711#0", "←phone:10710#0",
    ]

    private func startCar(_ world: FaultWorld) throws -> ScriptedEasyConnCar {
        let car = ScriptedEasyConnCar(fabric: world.wire)
        try car.start()
        return car
    }

    /// 握手每一步各卡住一次（连接变黑洞），卡住之后喊停。握手时限给 30 秒：喊停要在 3 秒内收尾，
    /// 只能靠真的打断那一步等待。做法见 `FaultScenarios.stopAtEveryHandshakeStep`。
    func testStopAtEveryHandshakeStepReturnsPromptly() async throws {
        let points = try await FaultScenarios.stopAtEveryHandshakeStep(
            expectedLinks: Self.handshakeLinks,
            makeSink: {
                EasyConnReverseSink(
                    handshakeTimeoutNanos: 30_000_000_000, pullHoldNanos: 5_000_000,
                    livenessTimeout: .milliseconds(400))
            },
            peerOf: { DiscoveredPeer(id: "car:10930", name: "scripted", sinkID: $0.id) },
            makeReceiver: { try self.startCar($0) })
        XCTAssertGreaterThanOrEqual(points, 15, "握手里至少有 15 个可以卡住的位置")
    }

    /// 邀请连接还在拨号时喊停（车机那头不应答，连接请求石沉大海）：首连、重连各一次。
    ///
    /// 连接时限、握手时限都给 30 秒，所以 1 秒内收尾只可能是取消打断了拨号。亿连是先开三个监听口
    /// 再去连邀请口的，拨号挂着的这段时间三个口一直占着：喊停之后必须当场放掉，马上再投才连得上。
    func testStopWhileTheInviteIsStillDialingFreesThePortsAtOnce() async throws {
        for reconnecting in [false, true] {
            let what = reconnecting ? "重连时邀请拨不通" : "首连时邀请拨不通"
            let world = FaultWorld()
            world.faults.connectTimeout = .seconds(30)
            let car = try startCar(world)
            let sink = EasyConnReverseSink(
                handshakeTimeoutNanos: 30_000_000_000, pullHoldNanos: 5_000_000,
                livenessTimeout: .milliseconds(400), inviteCooldown: .milliseconds(5))
            let source = ScriptedSource()
            let log = SessionLog()
            let env = world.env
            let target = peer(sink)
            if !reconnecting { world.faults.swallowConnects(to: "car:10930", times: 1) }
            let run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: target, env: env, maxReconnects: 4,
                    backoff: .milliseconds(5), onEvent: { log.record($0) })
            }
            if reconnecting {
                try await waitUntil("\(what)：先连上、出画面") { log.count("streaming") >= 1 }
                source.startTicking()
                try await waitUntil("\(what)：车机收到 5 帧") { (car.latestFrames?.count ?? 0) >= 5 }
                world.faults.swallowConnects(to: "car:10930", times: 1)
                await car.powerOff()
            }
            let faults = world.faults
            try await waitUntil("\(what)：拨号挂着") { faults.census.pendingConnects == 1 }
            XCTAssertEqual(faults.census.listeners, 3, "\(what)：拨号期间三个监听口占着")

            let begun = Date()
            run.cancel()
            await source.stop()
            try await waitUntil("\(what)：喊停后收尾", timeoutSeconds: 5) { run.isDone }
            XCTAssertLessThan(Date().timeIntervalSince(begun), 1, "\(what)：喊停不该等连接时限")
            XCTAssertTrue(run.error is CancellationError, "\(what)：实际是 \(String(describing: run.error))")
            XCTAssertEqual(faults.census.listeners, 0, "\(what)：三个监听口当场放掉")
            XCTAssertEqual(faults.census.pendingConnects, 0)

            // 端口放掉了：同一个接收端对象马上再投，连得上、出画面。
            let before = car.sessionCount
            let again = try await FaultScenarios.startStreaming(
                world: world, receiver: car, sink: sink, peer: target)
            try await FaultScenarios.assertPictureRecovers(car, afterSessions: before, "\(what)，喊停后再投")
            try await stop(again)
            await car.shutdown()
            await world.assertNothingLeftBehind(what)
        }
    }

    /// 画面在送、车机的触控在回的时候喊停，60 次。做法见 `FaultScenarios.stopRepeatedlyWhileStreaming`。
    func testStopWhileFramesAndTouchesFlowManyTimes() async throws {
        try await FaultScenarios.stopRepeatedlyWhileStreaming(
            rounds: 60, makeSink: { self.makeSink() },
            peerOf: { DiscoveredPeer(id: "car:10930", name: "scripted", sinkID: $0.id) },
            makeReceiver: { try self.startCar($0) },
            touch: { car, count in await car.sendTouch(type: count % 2 == 0 ? 2 : 1, x: 400, y: 200) })
    }

    // MARK: 握手每一步各断一次

    /// 握手期间 5 条连接上每一个收发位置各断一次（复位、对端关闭两种断法），做法见
    /// `FaultScenarios.cutEveryHandshakeStep`。
    ///
    /// 断点落在握手最后一步之后的那几格，会话是建好了才判的失败；那一套做法在收尾之后当场数「什么都不剩」，
    /// 所以这里让宿收尾时当场关连接（留着晚点关的那一套在 `EasyConnLateCloseTests`）。
    func testConnectSurvivesACutAtEveryHandshakeStep() async throws {
        let outcomes = try await FaultScenarios.cutEveryHandshakeStep(
            expectedLinks: [
                "→car:10930#0", "←phone:10922#0", "←phone:10922#1", "←phone:10711#0", "←phone:10710#0",
            ],
            makeSink: { self.makeSink(lateCloseLimit: nil) },
            peerOf: { DiscoveredPeer(id: "car:10930", name: "scripted", sinkID: $0.id) },
            makeReceiver: { world in
                let car = ScriptedEasyConnCar(fabric: world.wire)
                try car.start()
                return car
            })
        XCTAssertGreaterThanOrEqual(outcomes.count, 31, "握手里至少有 15 个可以断的位置、各两种断法")
        print(outcomes.joined(separator: "\n  "))
    }
}
