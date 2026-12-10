import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 一次发送卡在半路时（链路断在一帧中间、车机不收了），喊停、热点掉线、会话判死各要等多久。
///
/// 亿连往外写的地方有三处，卡住的那次写在谁的任务里，三种都摆成确定的：
/// - 画面，源来了一帧而车机给的额度还有：在编排器的发帧任务里写（产品默认领先车机 4 帧，绝大多数帧走这里）；
/// - 画面，车机来了拉帧请求而队里有帧：在读视频通道的任务里写；
/// - 声音：在声音自己的发送任务里写（业务通道）。收尾时还要在同一条连接上补一个「停止声音」。
///
/// 传输的停滞时限给 30 秒，会话的判活时限也给 30 秒（判死那一条除外），
/// 所以「一秒内有反应」只可能是这个反应没有去等那次卡住的发送。
final class StuckSendTests: XCTestCase {
    enum Holder: String, CaseIterable {
        case coordinator = "画面卡在编排器的发帧任务里"
        case reader = "画面卡在读视频通道的任务里"
        case audioWriter = "声音卡在它的发送任务里"
    }

    enum Stall: String, CaseIterable {
        case beforeAnyByte = "车机不收，一个字节都没写出去"
        case halfway = "车机不收，写出去一半"
        case blackhole = "连接全部变成黑洞"
    }

    enum Trigger: String, CaseIterable {
        case stop = "喊停"
        case linkLost = "热点掉线"
        case sessionDead = "会话判活超时"
    }

    private struct Rig {
        let world: FaultWorld
        let car: ScriptedEasyConnCar
        let source: ScriptedSource
        let log: SessionLog
        let run: Outcome<Void>
        /// 视频通道（手机这头）。
        let media: FaultyLink
        /// 手机往车机发的那条业务通道：声音走它。
        let downlink: FaultyLink
        /// 宿连成的会话（见 `SessionCatchingSink`）。
        let sessions: CaughtSessions
    }

    /// 一条在推流的亿连会话，出帧由用例一帧一帧给。
    private func startCast(seed: UInt64, liveness: TimeSpan) async throws -> Rig {
        var faults = LinkFaults()
        faults.sendStallLimit = .seconds(30)
        faults.blackholeBufferBytes = 10
        let world = FaultWorld(seed: seed)
        world.faults.inject(faults)
        let env = world.env
        let car = ScriptedEasyConnCar(fabric: world.wire)
        try car.start()
        // 只领先车机一帧，好把「谁在写」摆成确定的；保活空帧 30 秒才发，不让它掺进来抢着写；
        // 队里的帧不按年龄清；起播前垫的那段静音关掉（这里按包数核车机收到的声音）；判了失败的会话收尾时
        // 连接当场关，不留着晚点关（这里收尾之后要数「什么都不剩」，留着的那一套在 `EasyConnLateCloseTests`）。
        let sink = EasyConnReverseSink(
            handshakeTimeoutNanos: 2_000_000_000, maximumFrameAge: nil, prefetch: 1,
            pullHoldNanos: 30_000_000_000, audioCushion: nil, livenessTimeout: liveness,
            inviteCooldown: .milliseconds(5), lateCloseLimit: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "scripted", sinkID: sink.id)
        let source = ScriptedSource(audio: true)
        let log = SessionLog()
        let catching = SessionCatchingSink(sink)
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: catching, peer: peer, env: env, maxReconnects: 4,
                backoff: .milliseconds(5), onEvent: { log.record($0) })
        }
        try await waitUntil("开始推流") { log.count("streaming") >= 1 || run.isDone }
        if let error = run.error { throw error }
        let media = try XCTUnwrap(world.faults.links(.accepted("phone:10710", ordinal: 0)).first)
        let downlink = try XCTUnwrap(world.faults.links(.accepted("phone:10922", ordinal: 1)).first)
        return Rig(
            world: world, car: car, source: source, log: log, run: run, media: media, downlink: downlink,
            sessions: catching.caught)
    }

    private func emitAndWaitForArrival(_ rig: Rig, count: Int, _ what: String) async throws {
        rig.source.emitVideo()
        let car = rig.car
        try await waitUntil("\(what)：车机收到第 \(count) 帧") { (car.latestFrames?.count ?? 0) >= count }
    }

    /// 把一次发送卡在指定的任务里。返回时那次发送已经挂住。
    private func jam(_ rig: Rig, holder: Holder, stall: Stall, _ what: String) async throws {
        for count in 1...3 { try await emitAndWaitForArrival(rig, count: count, what) }
        let media = rig.media
        let faults = rig.world.faults
        let car = rig.car

        switch holder {
        case .coordinator:
            // 此刻没有哪一轮在写，车机给的额度还有：下一帧一到，就在编排器的发帧任务里写。
            // 「额度还有」要等出来：车机收到第 3 帧不等于它跟着发的那次拉帧请求手机已经处理了——第 3 帧要是
            // 预先发出去的，请求没处理到之前手机一幅都不能再发；这时把链路弄坏，请求就再也到不了，下一帧留在
            // 队里、没有哪一次发送会卡住（快等模式下挤着跑撞到过，等「一次发送卡住」等满 5 秒）。
            try await rig.sessions.waitUntilThePullsAreHandled(what)
            await applyStall(rig, stall, on: media)
            rig.source.emitVideo()
        case .reader:
            // 先让车机拉到第 4 帧为止：手机照规矩领先一帧，再往后的留在队里。
            // （按帧数定，不用 `holdPulls(true)`：那个落在车机「收下第 3 帧、还没要第 4 帧」之间的话，第 4 帧它就不读了。）
            car.holdPulls(afterFrames: 4)
            try await emitAndWaitForArrival(rig, count: 4, what)
            let before = media.summary.bytesSent
            rig.source.emitVideo()
            try await waitUntil("\(what)：领先的那一帧已经写出去") { media.summary.bytesSent > before }
            let ahead = media.summary.bytesSent
            rig.source.emitVideo()
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertEqual(media.summary.bytesSent, ahead, "\(what)：再往后的帧应当留在队里")
            // 链路出故障，然后车机来拉：队里那一帧在读视频通道的任务里写。
            await applyStall(rig, stall, on: media)
            car.holdPulls(false)
        case .audioWriter:
            rig.source.emitAudio()
            try await waitUntil("\(what)：车机收到第一包声音") { car.latest?.audioPackets.count == 1 }
            await applyStall(rig, stall, on: rig.downlink)
            rig.source.emitAudio()
        }
        try await waitUntil("\(what)：一次发送卡住", timeoutSeconds: 5) { faults.census.parkedSends == 1 }
    }

    private func applyStall(_ rig: Rig, _ stall: Stall, on link: FaultyLink) async {
        switch stall {
        case .beforeAnyByte: link.stallSends()
        case .halfway: link.stallSends(afterBytes: 10)
        case .blackhole: await rig.world.faults.cutAll(.blackhole)
        }
    }

    /// 触发一件事，量它到「有反应」用了多久。在时限内没反应返回 nil。
    private func react(_ rig: Rig, to trigger: Trigger, within limit: Double) async -> Double? {
        let begun = Date()
        let reacted: @Sendable () -> Bool
        let log = rig.log
        let run = rig.run
        switch trigger {
        case .stop:
            run.cancel()
            await rig.source.stop()
            reacted = { run.isDone }
        case .linkLost:
            rig.world.link.set(.down)
            reacted = { log.count("waitingForLink") >= 1 }
        case .sessionDead:
            rig.car.freeze(true)
            reacted = { log.count("interrupted") >= 1 }
        }
        while Date().timeIntervalSince(begun) < limit {
            if reacted() { return Date().timeIntervalSince(begun) }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return nil
    }

    private func cleanUp(_ rig: Rig, _ what: String) async throws {
        rig.run.cancel()
        await rig.source.stop()
        let run = rig.run
        try await waitUntil("\(what)：最后收尾", timeoutSeconds: 10) { run.isDone }
        await rig.car.powerOff()
        for link in rig.world.faults.links() { await link.releasePeer() }
        await rig.car.shutdown()
        await rig.world.assertNothingLeftBehind(what)
    }

    /// 一格：摆好、触发、量。返回反应用了多久；时限内没反应返回 nil。
    private func measure(
        _ trigger: Trigger, holder: Holder, stall: Stall, seed: UInt64, limit: Double = 1.5
    ) async throws -> Double? {
        let what = "\(stall.rawValue)，\(holder.rawValue)，\(trigger.rawValue)"
        // 判死这一条：判活时限 300 毫秒（最坏 375 毫秒发现），车机僵住之后才开始算。
        let liveness: TimeSpan = trigger == .sessionDead ? .milliseconds(300) : .seconds(30)
        let rig = try await startCast(seed: seed, liveness: liveness)
        try await jam(rig, holder: holder, stall: stall, what)
        let took = await react(rig, to: trigger, within: limit)
        if trigger == .linkLost, took != nil {
            // 掉线不算失败：报的是「等热点」，不是「中断、退避重连」。
            XCTAssertEqual(rig.log.count("interrupted"), 0, "\(what)：掉线不该算成一次失败")
        }
        try await cleanUp(rig, what)
        return took
    }

    private static func cells() -> [(Holder, Stall)] {
        // 黑洞里车机的拉帧请求到不了手机，读视频通道的那个任务不会去写。
        Holder.allCases.flatMap { holder in
            Stall.allCases.filter { holder != .reader || $0 != .blackhole }.map { (holder, $0) }
        }
    }

    /// 每一格跑几次取最慢的：全轮数 3 次，平时 1 次（`StressRounds`）——每一格的结论是确定的（有没有反应、
    /// 多久反应），多跑两次量的是抖动。
    private func runMatrix(
        _ trigger: Trigger, bound: Double, rounds: Int = StressRounds.count(full: 3, quick: 1)
    ) async throws {
        var lines: [String] = []
        for (holder, stall) in Self.cells() {
            var slowest = 0.0
            for round in 0..<rounds {
                let took = try await measure(trigger, holder: holder, stall: stall, seed: UInt64(round) + 1)
                guard let took else {
                    XCTFail("\(stall.rawValue)，\(holder.rawValue)：\(trigger.rawValue)之后 1.5 秒没有反应（在等那次卡住的发送）")
                    slowest = .infinity
                    break
                }
                XCTAssertLessThan(
                    took, bound, "\(stall.rawValue)，\(holder.rawValue)：\(trigger.rawValue)用了 \(took) 秒")
                slowest = max(slowest, took)
            }
            let shown = slowest.isFinite ? "\(Int(slowest * 1000)) 毫秒" : "没有反应"
            lines.append("\(holder.rawValue)，\(stall.rawValue)：\(shown)")
        }
        print("\(trigger.rawValue)（停滞时限 30 秒，每格 \(rounds) 次取最慢）：\n  " + lines.joined(separator: "\n  "))
    }

    /// 画面卡住的时候，声音过不过得去（量现状，给弱网设计用）。
    ///
    /// 编排器一帧一帧地送。画面那一帧卡在发送里、而这次发送又是在编排器的发帧任务里做的，后面的声音就排在
    /// 它后面，一包也过不去；卡住的那次发送在读视频通道的任务里时，编排器是空着的，声音照走。
    /// 产品默认领先车机 4 帧，绝大多数画面是在编排器的发帧任务里写的，所以弱网下画面写得慢、声音跟着卡。
    ///
    /// 断言的只有现在和改了之后都该成立的部分：链路恢复之后声音一包不少、次序不乱。
    /// 「画面卡住期间过去了几包」只打出来；把视频的发送循环从调用方身上挪走之后，两种情形都应当是 5 / 5，
    /// 那时把它改成断言。
    func testAudioBehindAStuckVideoFrame() async throws {
        var lines: [String] = []
        for holder in [Holder.coordinator, .reader] {
            let what = "\(holder.rawValue)，这时来了 5 包声音"
            let rig = try await startCast(seed: 1, liveness: .seconds(30))
            try await jam(rig, holder: holder, stall: .beforeAnyByte, what)
            let car = rig.car
            XCTAssertEqual(car.latest?.audioPackets.count, 0)
            for _ in 0..<5 { rig.source.emitAudio() }
            try await Task.sleep(nanoseconds: 300_000_000)
            let during = car.latest?.audioPackets.count ?? 0
            lines.append("\(holder.rawValue)：画面卡住的 0.3 秒里，5 包声音过去了 \(during) 包")

            rig.media.resumeSends()
            try await waitUntil("\(what)：画面恢复之后声音都到") { car.latest?.audioPackets.count == 5 }
            XCTAssertEqual(
                car.latest?.audioPackets, (0..<5).map(ScriptedSource.audioPayload), "\(what)：声音一包不少、次序不乱")
            XCTAssertEqual(car.latest?.audioStarts, 1)
            try await cleanUp(rig, what)
        }
        print("画面卡住时的声音：\n  " + lines.joined(separator: "\n  "))
    }

    /// 喊停：取消打断卡住的那次发送，不等停滞时限。
    func testStopDoesNotWaitForAStuckSend() async throws {
        try await runMatrix(.stop, bound: 1)
    }

    /// 热点掉线：编排器马上转去等热点，不等停滞时限，也不算成一次失败。
    func testLinkLossIsReportedWhileASendIsStuck() async throws {
        try await runMatrix(.linkLost, bound: 1)
    }

    /// 车机僵住、会话自己判活超时：编排器在判死之后马上报中断，不等停滞时限。
    func testADeadSessionIsReportedWhileASendIsStuck() async throws {
        try await runMatrix(.sessionDead, bound: 1.2)
    }

    /// 真断了的链路上，各条口不是同一刻安静下来的。这里把先后摆死：控制口的心跳先停、在途的都落地，过 0.4 秒
    /// 视频口上再走一帧（车机接着发的那个拉帧请求是它最后一个包），然后整条链路变成黑洞、下一帧卡在发送里。
    /// 先到判活时限（这里 2 秒）的是控制口；那一刻视频口也已经静了一秒半上下，过了「别的口还活着」的窗口
    /// （时限的五分之三，1.2 秒，`ChannelWatch.hasWitness`），没有哪一条口能作证网络是通的——该整条重连，
    /// 不该当成「只是画面那两条口坏了」、关掉它们等车机连回来（那要多等 `mirrorRebuildLimit`，默认 3 秒，
    /// 黑洞里等不来）。
    ///
    /// 上面那一条的黑洞格子里这件事原来是碰运气的：控制口每 20 毫秒一个心跳，机器快的时候从开投到断网不到三个
    /// 心跳，判活还不认它的节拍、不单独判它；慢一点（车机晚 30 毫秒收到每一帧就够）先到时限的就是它。垫慢
    /// 扫出来的，产品那一头已经修了；判活那条规矩自己的两头在
    /// `EasyConnChannelWatchTests` / `EasyConnMirrorRebuildTests` 里拿虚拟钟钉着，这里看的是整条路：发送卡着时
    /// 编排器多久报中断。
    ///
    /// **这一幕是拿真时间摆的，摆没摆成要量**，摆不成的那一遍不算数、换一遍重摆，三遍都摆不成才红：
    /// - 两条口最后的包隔得太久（超过时限的五分之二，0.8 秒）：控制口到时限时视频口还在窗口里，产品认它
    ///   作见证是对的，不是这里要看的事。只认 0.7 秒以内摆成的。
    /// - 判活那一下来晚了（晚过那 0.4 秒）：到它判的时候四条口都已经静满时限，走的是「全都没动静」那条规矩，
    ///   见证那一步根本没经过——结果也是整条重连，可没看到要看的。
    func testADeadLinkIsADeadSessionEvenWhenTheControlChannelWentQuietFirst() async throws {
        let what = "控制口先安静，然后整条链路变成黑洞"
        let limit = 2.0
        let (lead, room) = (0.4, 0.7)
        for attempt in 1...3 {
            let rig = try await startCast(seed: UInt64(attempt), liveness: .seconds(2))
            let (car, faults, notes) = (rig.car, rig.world.faults, rig.world.notes)
            // 判活见过控制口的三个心跳才单独判它；之后心跳停发、在途的落地，这条口从此安静。
            try await waitUntil("\(what)：手机应答过三个心跳") { car.beatsAnswered >= 3 }
            car.holdBeats(true)
            try await waitUntil("\(what)：在途的心跳都应答了") { car.beatsAreSettled }
            try await Task.sleep(nanoseconds: UInt64(lead * 1_000_000_000))
            // 视频口这时还在往来：只放一帧，等手机把车机接着发来的那个拉帧请求也处理完——那是视频口最后一个包。
            // 等的是「那个请求到了」，不是「预先发的帧都被要过了」：这一帧是应着早先那次请求发的，后一个条件
            // 一上来就成立，请求还在路上就往下断网的话，视频口最后一个包就成了开投时的那一个。
            try await emitAndWaitForArrival(rig, count: 1, what)
            try await rig.sessions.waitUntilTheCarsNextPullArrived(what)
            let lastBeat = try XCTUnwrap(car.lastBeatDecidedAt, "\(what)：车机发过心跳")
            // 手机收到最后一个心跳不早于车机定下要发它的那一刻，处理完最后一个拉帧请求不晚于现在：两个包
            // 在手机那头相隔不超过这么久。
            let apart = Double(DispatchTime.now().uptimeNanoseconds - lastBeat) / 1_000_000_000
            guard apart <= room else {
                print("【重摆】\(what)：第 \(attempt) 遍两条口最后的包隔了 \(apart) 秒（要 \(room) 秒以内），这一遍不算")
                try await cleanUp(rig, what)
                continue
            }
            await faults.cutAll(.blackhole)
            rig.source.emitVideo()
            try await waitUntil("\(what)：一次发送卡住", timeoutSeconds: 5) { faults.census.parkedSends == 1 }

            // 控制口的时限在它最后一个心跳之后 2 秒到，此刻已经过去了半秒上下。只重建画面的那条路要再等 3 秒，
            // 所以给到 5 秒：等得到那条路上的中断，好说清是哪一种错。
            let took = await react(rig, to: .sessionDead, within: limit + 3)
            let verdicts = notes.notes(about: "easyconn.liveness").map { note in
                ["rule", "channel", "action"].map { name in
                    note.fields.first { $0.name == name }?.value ?? "?"
                }
            }
            if verdicts == [["silent", "?", "reconnect"]] {
                print("【重摆】\(what)：第 \(attempt) 遍判活来晚了，走的是「全都没动静」那条规矩，这一遍不算")
                try await cleanUp(rig, what)
                continue
            }
            XCTAssertEqual(
                verdicts, [["channel-silent", "control", "reconnect"]],
                "\(what)：判活动一次手——控制口静满时限、整条重连，不是只重建画面")
            XCTAssertNotNil(took, "\(what)：会话判活超时之后 \(limit + 3) 秒没有报中断")
            // 上限 3.5 秒：正常是一秒半上下，四路挤着跑时这一下晚到过 1.2 秒；只重建画面的那条路过不了这条线。
            if let took { XCTAssertLessThan(took, 3.5, "\(what)：用了 \(took) 秒") }
            try await cleanUp(rig, what)
            return
        }
        XCTFail("\(what)：三遍都没摆成（见上面打出来的【重摆】）——机器忙成这样，这条用例说明不了什么")
    }
}
