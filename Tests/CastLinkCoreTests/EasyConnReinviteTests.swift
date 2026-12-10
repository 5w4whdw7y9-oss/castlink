import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 车机有一段时间对邀请只应答、不执行（会话还连着时，以及发现会话断开后的 100ms 里）。
/// 这里核亿连宿对付它的两个手段：再次邀请同一台车机前的冷却，和邀请没有换来反连时的重发。
///
/// 虚拟车机开着 `disconnectSettleTime`，按真接收端的规矩处理邀请；时间全部走虚拟时钟（握手的时限也是），
/// 每一步等多久由用例决定。用时钟上挂着哪几个定时器、各还有多久到点（`timers`）来确认各方已经走到要等的
/// 那一步：握手期间有几个短命的定时器一闪而过，光数个数分不清。
final class EasyConnReinviteTests: XCTestCase {
    private static let settle = VirtualEasyConnCar.measuredDisconnectSettleTime
    private static let cooldown = EasyConnReverseSink.defaultInviteCooldown ?? .milliseconds(0)
    private static let retry = EasyConnReverseSink.defaultInviteRetryInterval ?? .milliseconds(0)

    private struct Rig {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        init() {
            // pullCount 给 1 而用例从不供帧：车机一直在拉帧，会话就一直「连着」，直到有一方断开。
            car = VirtualEasyConnCar(pullCount: 1, disconnectSettleTime: EasyConnReinviteTests.settle)
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
            car.start(env: env)
        }

        /// 判活看门狗关掉：它也挂在这个时钟上，开着的话 `pendingCount` 里会多一个与本题无关的定时器。
        func sink(
            cooldown: TimeSpan? = EasyConnReverseSink.defaultInviteCooldown,
            retry: TimeSpan? = EasyConnReverseSink.defaultInviteRetryInterval,
            handshakeSeconds: UInt64 = 30
        ) -> EasyConnReverseSink {
            EasyConnReverseSink(
                handshakeTimeoutNanos: handshakeSeconds * 1_000_000_000, livenessTimeout: nil,
                inviteCooldown: cooldown, inviteRetryInterval: retry)
        }

        func connect(_ sink: EasyConnReverseSink, _ what: String) async throws -> any SinkSession {
            let (peer, env) = (self.peer, self.env)
            return try await withTimeout(what, seconds: 10) { try await sink.connect(to: peer, env: env) }
        }

        /// 在后台发起一次连接；结果由 `finish` 取。
        func startConnecting(_ sink: EasyConnReverseSink) -> Task<any SinkSession, any Error> {
            let (peer, env) = (self.peer, self.env)
            return Task { try await sink.connect(to: peer, env: env) }
        }

        func finish(_ connecting: Task<any SinkSession, any Error>, _ what: String) async throws
            -> any SinkSession
        {
            try await withTimeout(what, seconds: 10) { try await connecting.value }
        }

        /// 时钟上一共挂着几个定时器：手机这头的和车机自己的（它发现断开之后收尾的那 100 毫秒，走的是不计数的
        /// 那一种）合着数。只在手机这边没有连接在进行时用（这时个数不会有歧义）。
        func pending(_ count: Int, _ what: String) async throws {
            let clock = self.clock
            try await waitUntil(what, timeoutSeconds: 10) {
                clock.pendingCount + clock.fixturePendingCount == count
            }
        }

        /// 时钟上挂着的定时器各还有多久到点，正好是这些（毫秒，次序不论）；也是两头的合着核。
        func timers(_ millis: [Int64], _ what: String) async throws {
            let clock = self.clock
            let expected = millis.sorted().map { TimeSpan.milliseconds($0) }
            try await waitUntil(what, timeoutSeconds: 10) {
                (clock.pendingDelays + clock.fixturePendingDelays).sorted() == expected
            }
        }

        func answered(_ count: Int, _ what: String) async throws {
            let car = self.car
            try await waitUntil(what, timeoutSeconds: 10) { await car.mirror.invitesAnswered == count }
        }

        func ignored(_ count: Int, _ what: String) async throws {
            let car = self.car
            try await waitUntil(what, timeoutSeconds: 10) { await car.mirror.invitesIgnored == count }
        }

        /// 用例自己往车机发一个邀请并等到应答，然后报告车机到此一共应答过几个邀请（含这一个）。
        /// 车机按到达的先后逐个处理邀请、先记数再应答，所以这个数里一定包含了此前发出的每一个邀请——
        /// 用它来核「宿没有再发邀请」，不必靠等一会儿看有没有。
        func invitesAnsweredAfterProbe() async throws -> Int {
            let invite = try await fabric.connect(to: TransportEndpoint("car:10930"))
            try await invite.send(
                EasyConnFraming.business(0x7000_0010, Data(#"{"phoneType":"iOS"}"#.utf8)))
            let reader = ChannelReader(invite)
            _ = try await withTimeout("车机应答探路的邀请", seconds: 10) { try await reader.nextBusiness() }
            await invite.close()
            return await car.mirror.invitesAnswered
        }
    }

    // MARK: - 冷却

    /// 停止后马上再投：冷却没满之前一个邀请都不发；满了才发，这时车机早已回到空闲，一次就连上。
    func testCastingAgainRightAfterStoppingWaitsOutTheCooldownThenConnectsOnTheFirstInvite() async throws {
        let rig = Rig()
        let sink = rig.sink()
        let first = try await rig.connect(sink, "第一次投屏")
        await first.teardown()

        let connecting = rig.startConnecting(sink)
        try await rig.timers([100, 200, 30_000], "车机在数它的 100ms，手机在数冷却（另挂着握手的时限）")
        rig.clock.advance(by: .milliseconds(Self.cooldown.nanos / 1_000_000 - 1))
        XCTAssertEqual(
            rig.clock.pendingDelays, [.milliseconds(1), .milliseconds(29_801)],
            "差 1 毫秒到冷却：手机还在等（车机的 100ms 已经过了）")
        let answeredSoFar = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(answeredSoFar, 1, "冷却期间没有发邀请")

        rig.clock.advance(by: .milliseconds(1))
        let second = try await rig.finish(connecting, "冷却满了之后连上")
        let answered = await rig.car.mirror.invitesAnswered
        let ignored = await rig.car.mirror.invitesIgnored
        XCTAssertEqual(answered, 2, "第二次投屏只发了一个邀请")
        XCTAssertEqual(ignored, 0, "没有邀请落进车机不执行的那段时间")
        await second.teardown()
    }

    /// 冷却从上一次会话收尾算起：收尾之后时间已经过够了，再投就不用等。
    func testNoWaitWhenEnoughTimeHasPassedSinceTheLastSession() async throws {
        let rig = Rig()
        let sink = rig.sink()
        let first = try await rig.connect(sink, "第一次投屏")
        await first.teardown()
        try await rig.pending(1, "车机在数它的 100ms")
        rig.clock.advance(by: Self.cooldown)

        let second = try await rig.connect(sink, "冷却早就过了，不用推时钟就该连上")
        await second.teardown()
    }

    /// 冷却是按车机记的：刚停掉这一台，马上去投另一台不用等。
    func testCooldownAppliesOnlyToTheCarThatWasJustStopped() async throws {
        let rig = Rig()
        let other = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint("car2:10930"), pullCount: 1,
            disconnectSettleTime: Self.settle)
        other.start(env: rig.env)
        let sink = rig.sink()
        let first = try await rig.connect(sink, "投第一台")
        await first.teardown()

        let (env, id) = (rig.env, sink.id)
        let second = try await withTimeout("投另一台不用等冷却", seconds: 10) {
            try await sink.connect(
                to: DiscoveredPeer(id: "car2:10930", name: "另一台", sinkID: id), env: env)
        }
        await second.teardown()
    }

    /// 冷却等待期间用户又喊停：连接立刻以「已取消」结束，冷却的定时器撤掉。
    func testCancellingDuringTheCooldownEndsTheAttemptAtOnce() async throws {
        let rig = Rig()
        let sink = rig.sink()
        let first = try await rig.connect(sink, "第一次投屏")
        await first.teardown()
        let connecting = rig.startConnecting(sink)
        try await rig.timers([100, 200, 30_000], "车机在数它的 100ms，手机在数冷却（另挂着握手的时限）")

        connecting.cancel()
        do {
            _ = try await rig.finish(connecting, "取消后立刻结束")
            XCTFail("已取消的连接不该成功")
        } catch is CancellationError {
        }
        try await rig.pending(1, "手机的冷却和时限两个定时器都已撤，只剩车机那一个")
        let answered = try await rig.invitesAnsweredAfterProbe()
        XCTAssertEqual(answered, 2, "车机只见过第一次投屏的邀请和用例探路的这一个：取消之后宿没有再发")
    }

    /// 冷却也受握手时限约束：冷却配得比时限还长时，到时限就结束，报出是在等冷却。
    /// （冷却和时限走同一个时钟；以前时限按真实时间走，这条核的是「时钟不走也不会挂死」。）
    func testACooldownLongerThanTheHandshakeLimitEndsWithATimeoutNamingTheCooldown() async throws {
        let rig = Rig()
        let sink = rig.sink(cooldown: .seconds(5), handshakeSeconds: 1)
        let first = try await rig.connect(sink, "第一次投屏")
        await first.teardown()

        let connecting = rig.startConnecting(sink)
        try await rig.timers([100, 1000, 5000], "车机在数它的 100ms，手机在数冷却，时限 1 秒")
        rig.clock.advance(by: .seconds(1))
        do {
            _ = try await rig.finish(connecting, "到握手时限应当报超时")
            XCTFail("冷却没等完，不该连上")
        } catch ProtocolError.timedOut(let what) {
            XCTAssertTrue(what.contains("冷却"), "超时原因应说明是在等冷却，实际：\(what)")
        }
        try await rig.pending(0, "手机的冷却定时器已撤（车机那一个在推时间的时候到点了）")
    }

    // MARK: - 邀请没有换来反连时重发

    /// 不留冷却、停止后立刻再邀：邀请落进车机的 100ms 里，被应答却没有反连。差 1 毫秒到重发间隔时
    /// 还在等；满了就重发，这次车机执行了，握手走通。连上之后不再重发。
    func testAnInviteTheCarAnsweredButDidNotActOnIsSentAgain() async throws {
        let rig = Rig()
        let sink = rig.sink(cooldown: nil)
        let first = try await rig.connect(sink, "第一次投屏")
        await first.teardown()
        try await rig.pending(1, "车机发现断开，在数它的 100ms")

        let connecting = rig.startConnecting(sink)
        try await rig.ignored(1, "立刻发出的邀请被车机应答，但没有执行")
        try await rig.timers([100, 500, 30_000], "车机在数它的 100ms，手机在数重发间隔（另挂着握手的时限）")
        rig.clock.advance(by: .milliseconds(Self.retry.nanos / 1_000_000 - 1))
        XCTAssertEqual(
            rig.clock.pendingDelays, [.milliseconds(1), .milliseconds(29_501)],
            "差 1 毫秒到重发间隔：手机还在等（车机已回到空闲）")
        let answeredSoFar = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(answeredSoFar, 2, "还没有重发")

        rig.clock.advance(by: .milliseconds(1))
        let second = try await rig.finish(connecting, "重发的邀请被执行，握手走通")
        try await rig.pending(0, "连上之后重发的定时器已撤")
        rig.clock.advance(by: .seconds(60))
        let answered = await rig.car.mirror.invitesAnswered
        let ignored = await rig.car.mirror.invitesIgnored
        XCTAssertEqual(answered, 3, "一共三个邀请：第一次投屏、被丢掉的、重发的")
        XCTAssertEqual(ignored, 1)
        await second.teardown()
    }

    /// 车机还以为上一次会话连着（它没收到断开的通知）：这期间的邀请全被丢掉，手机每隔一个间隔重发一次；
    /// 车机一发现断开并回到空闲，下一次重发就连上——不用等满握手时限再从头来。
    func testResendingContinuesForAsLongAsTheCarStaysBusy() async throws {
        let rig = Rig()
        // 占着车机的「上一次会话」由另一个手写的手机端扮演：它不挂断，车机就一直认为会话连着。
        let stale = try await StalePhone.occupy(rig.fabric)
        let sink = rig.sink()

        let connecting = rig.startConnecting(sink)
        for round in 1...3 {
            try await rig.ignored(round, "第 \(round) 个邀请被丢掉")
            // 握手的时限从第一个邀请被答应算起，已经过去了 (round - 1) 个重发间隔。
            try await rig.timers([500, 30_000 - 500 * Int64(round - 1)], "手机在数重发间隔")
            rig.clock.advance(by: Self.retry)
        }
        try await rig.ignored(4, "第 4 个邀请被丢掉")
        try await rig.timers([500, 28_500], "手机在数重发间隔")

        await stale.hangUp()
        try await rig.timers([100, 500, 28_500], "车机终于发现断开，在数它的 100ms")
        rig.clock.advance(by: Self.retry)
        let session = try await rig.finish(connecting, "车机回到空闲后的下一次重发连上")
        let ignored = await rig.car.mirror.invitesIgnored
        XCTAssertEqual(ignored, 4)
        await session.teardown()
    }

    /// 正常连上的会话不重发：车机第一条反连一到，重发就不再需要，定时器在握手结束时撤掉。
    func testNoResendWhenTheCarConnectsRightAway() async throws {
        let rig = Rig()
        let session = try await rig.connect(rig.sink(), "正常连上")
        try await rig.pending(0, "握手结束，重发的定时器已撤")
        rig.clock.advance(by: .seconds(60))
        let answered = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(answered, 1)
        await session.teardown()
    }

    /// 车机的第一条反连到了之后握手卡住（第二条业务连接迟迟不来）：邀请已经被车机执行，再等多久都不重发。
    /// 车机正在连的时候再塞给它一个邀请会怎样没有实测过，不冒这个险。
    func testNoResendOnceTheCarHasStartedConnectingEvenIfTheHandshakeStalls() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let car = StalledCar()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard (try? await ChannelReader(invite).nextBusiness()) != nil else { return }
                let seen = await car.countInvite()
                try? await invite.send(
                    EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
                await invite.close()
                guard seen == 1,
                    let c2p = try? await fabric.connect(to: TransportEndpoint("phone:10922"))
                else { return }
                try? await c2p.send(EasyConnFraming.business(0x10000))
                _ = try? await ChannelReader(c2p).nextBusiness()  // 0x10001
                await car.hold(c2p)  // 握到这里就停住：连接留着，第二条业务连接不来
            }
        }
        let sink = EasyConnReverseSink(livenessTimeout: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "卡住的车机", sinkID: sink.id)
        let connecting = Task { try await sink.connect(to: peer, env: env) }
        try await waitUntil("车机的第一条反连握完手，然后停住", timeoutSeconds: 10) { await car.holding == 1 }
        // 宿的握手时限（默认值）和重发间隔一起挂在时钟上。
        try await waitUntil("手机在数重发间隔", timeoutSeconds: 10) {
            clock.pendingDelays == [.milliseconds(500), EasyConnReverseSink.defaultHandshakeLimit]
        }

        clock.advance(by: Self.retry)
        // 间隔到了。正确的做法是就此不再重发，时钟上只剩握手的时限；改坏了的话会重发，然后接着数下一个
        // 间隔（时钟上又挂上一个定时器）。「不再发生」没有可以等的事件，只能看一小段时间：这一步在机器很忙时
        // 可能放过坏代码，但不会冤枉好代码。
        let rearmed = await becomesTrue(withinSeconds: 0.3) { clock.pendingCount == 2 }
        XCTAssertFalse(rearmed, "反连已经来过：不该重发，也不该再数下一个间隔")
        let invites = await car.invites
        XCTAssertEqual(invites, 1, "车机只收到过一个邀请")

        connecting.cancel()
        _ = try await withTimeout("放弃这次连接", seconds: 10) { await connecting.result }
        await car.release()
    }

    /// 一直等不到反连：到握手时限结束，报的是「答应了邀请却没有反连」，重发随之停止。
    /// 重发间隔配得比握手时限长，这次尝试里就只有一个邀请，数起来不含糊。
    func testGivingUpStopsResending() async throws {
        let rig = Rig()
        let stale = try await StalePhone.occupy(rig.fabric)
        let sink = rig.sink(retry: .seconds(5), handshakeSeconds: 1)

        let connecting = rig.startConnecting(sink)
        try await rig.ignored(1, "邀请被车机应答，但没有执行")
        try await rig.timers([1000, 5000], "手机在等反连：握手的时限 1 秒，重发要等 5 秒")
        rig.clock.advance(by: .seconds(1))
        do {
            _ = try await rig.finish(connecting, "车机一直忙：到握手时限应当结束")
            XCTFail("车机没有反连，不该连上")
        } catch SinkConnectError.invitedButNoCallback {
        }
        try await rig.pending(0, "放弃之后重发的定时器已撤")
        rig.clock.advance(by: .seconds(60))
        let answered = try await rig.invitesAnsweredAfterProbe()
        XCTAssertEqual(answered, 3, "占车机的那一个、这次尝试唯一的一个、用例探路的一个；放弃之后没有再发")
        await stale.hangUp()
    }

    /// 一条反连都没来过的尝试不算一次会话：车机那边没有东西要收尾，下一次连接不用等冷却。
    func testAnAttemptTheCarNeverConnectedBackOnLeavesNoCooldown() async throws {
        let rig = Rig()
        let stale = try await StalePhone.occupy(rig.fabric)
        let sink = rig.sink(retry: .seconds(5), handshakeSeconds: 1)
        let connecting = rig.startConnecting(sink)
        try await rig.ignored(1, "邀请被车机应答，但没有执行")
        try await rig.timers([1000, 5000], "手机在等反连：握手的时限 1 秒，重发要等 5 秒")
        rig.clock.advance(by: .seconds(1))
        do {
            _ = try await rig.finish(connecting, "车机一直忙：到握手时限应当结束")
            XCTFail("车机没有反连，不该连上")
        } catch SinkConnectError.invitedButNoCallback {
        }

        await stale.hangUp()
        try await rig.pending(1, "车机发现断开，在数它的 100ms")
        // 只推到车机回到空闲：离上一次尝试结束才 100ms，要是它留下了冷却，这里会一直等到握手时限。
        rig.clock.advance(by: Self.settle)
        let session = try await rig.connect(sink, "上一次尝试没连上过，这次不用等冷却")
        await session.teardown()
    }
}

/// 在给定的时间里条件有没有成立过。用来核「某件事不再发生」：这种事没有可以等的信号。
private func becomesTrue(withinSeconds seconds: Double, _ condition: @Sendable () async -> Bool) async -> Bool
{
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

/// 手写的车机：应答邀请、建第一条业务连接并握完手，然后停住。记下收到过几个邀请。
private actor StalledCar {
    private(set) var invites = 0
    private var held: [any Transport] = []
    var holding: Int { held.count }

    func countInvite() -> Int {
        invites += 1
        return invites
    }

    func hold(_ transport: any Transport) { held.append(transport) }

    func release() async {
        for transport in held { await transport.close() }
        held = []
    }
}

/// 占住虚拟车机的一次「旧会话」：手写的手机端，握完手后什么都不做，直到 `hangUp`。
/// 车机因此一直认为会话连着，之后来的邀请它只答应、不反连。`EasyConnConnectFailureTests` 也用它。
struct StalePhone {
    let transports: [any Transport]

    static func occupy(
        _ fabric: InMemoryFabric, car: TransportEndpoint = TransportEndpoint("car:10930")
    ) async throws -> StalePhone {
        try await withTimeout("旧会话与虚拟车机握手", seconds: 10) {
            let bizListener = try fabric.listen(on: TransportEndpoint("phone:10922"))
            let ctrlListener = try fabric.listen(on: TransportEndpoint("phone:10711"))
            let mediaListener = try fabric.listen(on: TransportEndpoint("phone:10710"))

            let invite = try await fabric.connect(to: car)
            try await invite.send(
                EasyConnFraming.business(0x7000_0010, Data(#"{"phoneType":"iOS"}"#.utf8)))
            _ = try await ChannelReader(invite).nextBusiness()
            await invite.close()

            var bizConnections = bizListener.connections.makeAsyncIterator()
            let c2p = try unwrap(await bizConnections.next())
            let c2pReader = ChannelReader(c2p)
            _ = try await c2pReader.nextBusiness()  // 0x10000
            try await c2p.send(EasyConnFraming.business(0x10001))
            _ = try await c2pReader.nextBusiness()  // 0x10010
            try await c2p.send(EasyConnFraming.business(0x10011))

            let p2c = try unwrap(await bizConnections.next())
            _ = try await ChannelReader(p2c).nextBusiness()  // 0x20000
            try await p2c.send(EasyConnFraming.business(0x20001))

            var ctrlConnections = ctrlListener.connections.makeAsyncIterator()
            let ctrl = try unwrap(await ctrlConnections.next())
            let ctrlReader = ChannelReader(ctrl)
            _ = try await ctrlReader.nextControl()  // 0x10
            let size = EasyConnFraming.le(0) + EasyConnFraming.le(1904, 2) + EasyConnFraming.le(672, 2)
            try await ctrl.send(EasyConnFraming.control(0x11, size))
            _ = try await ctrlReader.nextControl()  // 0x40
            try await ctrl.send(EasyConnFraming.control(0x41))
            _ = try await ctrlReader.nextControl()  // 0x70
            try await ctrl.send(EasyConnFraming.control(0x71))

            var mediaConnections = mediaListener.connections.makeAsyncIterator()
            let media = try unwrap(await mediaConnections.next())
            for listener in [bizListener, ctrlListener, mediaListener] { await listener.close() }
            return StalePhone(transports: [c2p, p2c, ctrl, media])
        }
    }

    func hangUp() async {
        for transport in transports { await transport.close() }
    }

    private static func unwrap(_ transport: (any Transport)?) throws -> any Transport {
        guard let transport else { throw TransportError.closed }
        return transport
    }
}
