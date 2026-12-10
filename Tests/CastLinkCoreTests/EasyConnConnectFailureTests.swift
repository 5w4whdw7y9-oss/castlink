import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 亿连宿在连接这一步失败时，要分得清三种情形，并各记一笔：
/// - 本机的端口开不起来（手机上另一个投屏应用占着）；
/// - 连不上车机等邀请的端口，或邀请没谈成；
/// - 车机答应了邀请，却一条连接都没有连回来。
///
/// 握手里的每一处等待（时限、重发间隔、连邀请端口的单次时限）都按运行环境的时钟走，这里是虚拟时钟：
/// 用例等宿停在某一步（看时钟上挂着哪几个定时器、各还有多久到点），再把时间推过去。
final class EasyConnConnectFailureTests: XCTestCase {
    private static let retry = EasyConnReverseSink.defaultInviteRetryInterval ?? .milliseconds(0)
    private static let ports = [10922, 10711, 10710]

    private struct Rig {
        /// 车机和用例自己用的网络。
        let wire = InMemoryFabric()
        /// 宿用的网络：和 `wire` 是同一张，只是连车机邀请端口的那一下可以卡住（见 `StallingFabric`）。
        let fabric: StallingFabric
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let env: RuntimeEnv
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        /// - Parameter stalled: 连车机邀请端口的连接一开始就卡住（像网络断着时那样），直到 `fabric.release()`。
        init(stalled: Bool = false) {
            fabric = StallingFabric(wire, stalled: stalled)
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        }

        /// 照真接收端的规矩处理邀请的虚拟车机（会话还连着时只答应、不反连）。
        func startCar() -> VirtualEasyConnCar {
            let car = VirtualEasyConnCar(
                pullCount: 1, disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire))
            return car
        }

        /// 手写的车机：只答应邀请，从不反连；邀请口上依次来过什么都记下来。
        func startCarThatOnlyAnswers() -> InviteArrivals {
            let arrivals = InviteArrivals()
            wire.serve(TransportEndpoint("car:10930")) { invite in
                Task {
                    guard (try? await ChannelReader(invite).nextBusiness()) != nil else {
                        return await arrivals.note(.closedWithoutAWord)
                    }
                    await arrivals.note(.invited)
                    try? await invite.send(
                        EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
                }
            }
            return arrivals
        }

        /// 判活看门狗关掉：它也挂在这个时钟上，开着的话会多一个与本题无关的定时器。
        func sink(
            handshakeMillis: UInt64 = 30_000,
            retry: TimeSpan? = EasyConnReverseSink.defaultInviteRetryInterval,
            stepTimeout: TimeSpan? = EasyConnReverseSink.defaultInviteStepTimeout,
            listenRetries: [TimeSpan] = EasyConnReverseSink.defaultListenRetryDelays
        ) -> EasyConnReverseSink {
            EasyConnReverseSink(
                handshakeTimeoutNanos: handshakeMillis * 1_000_000, livenessTimeout: nil,
                inviteRetryInterval: retry, inviteStepTimeout: stepTimeout, listenRetryDelays: listenRetries)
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

        /// 被喊停的连接很快结束，并且是以「取消」收场的——不论取消时它正等在哪一步、那一步自己报的是什么。
        func assertCancelled(
            _ connecting: Task<any SinkSession, any Error>, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let result = try await withTimeout("取消后立刻结束", seconds: 10) { await connecting.result }
            switch result {
            case .success: XCTFail("已取消的连接不该成功", file: file, line: line)
            case .failure(let error):
                XCTAssertTrue(error is CancellationError, "应以取消收场，实际：\(error)", file: file, line: line)
            }
        }

        /// 时钟上挂着的定时器各还有多久到点，正好是这些（毫秒，次序不论）：手机这头的和车机自己的（它发现断开
        /// 之后收尾的那 100 毫秒，走的是不计数的那一种）合着核。握手期间有几个短命的定时器一闪而过，光数个数
        /// 分不清宿停在哪一步，所以逐个核对。
        func timers(_ millis: [Int64], _ what: String) async throws {
            let clock = self.clock
            let expected = millis.sorted().map { TimeSpan.milliseconds($0) }
            try await waitUntil(what, timeoutSeconds: 10) {
                (clock.pendingDelays + clock.fixturePendingDelays).sorted() == expected
            }
        }

        /// 宿对车机邀请端口发起过这么多次连接，并且正卡在最近的那一次上（时钟上只有这一次的时限，
        /// 还剩 `millis` 毫秒）。
        func stuckOnConnect(attempt: Int, millis: Int64 = 1000, _ what: String) async throws {
            let (fabric, clock) = (self.fabric, self.clock)
            try await waitUntil(what, timeoutSeconds: 10) {
                fabric.connectAttempts == attempt && clock.pendingDelays == [.milliseconds(millis)]
            }
        }

        /// 三个端口此刻都没有人占着：各听一下再放掉。
        func assertPortsAreFree(_ what: String, file: StaticString = #filePath, line: UInt = #line) async {
            for port in EasyConnConnectFailureTests.ports {
                do {
                    let listener = try wire.listen(on: TransportEndpoint("phone:\(port)"))
                    await listener.close()
                } catch {
                    XCTFail("\(what)：端口 \(port) 还被占着（\(error)）", file: file, line: line)
                }
            }
        }
    }

    // MARK: - 本机端口开不起来

    /// 产品默认的重试间隔（毫秒）：端口已被占用时隔这么久再试，三个端口合起来最多试三次。
    private static let listenRetryMillis: [Int64] = [250, 500, 1000]

    /// 三个端口里无论哪一个一直被占着（另一个投屏应用）：隔 0.25、0.5、1 秒各再试一次，然后报那一个的端口号，
    /// 并写明是「已被占用」。这时还没有向车机发过邀请，先开好的监听也放掉了。
    func testAPortThatStaysBusyIsRetriedThreeTimesThenReportedByNumber() async throws {
        for busy in Self.ports {
            let rig = Rig()
            let car = rig.startCar()
            let squatter = try rig.wire.listen(on: TransportEndpoint("phone:\(busy)"))
            let connecting = rig.startConnecting(rig.sink())

            for (index, millis) in Self.listenRetryMillis.enumerated() {
                try await rig.timers([millis], "端口 \(busy) 被占：等第 \(index + 1) 次重试")
                XCTAssertEqual(rig.fabric.listenAttempts(on: busy), index + 1, "端口 \(busy)")
                rig.clock.advance(by: .milliseconds(millis))
            }
            do {
                _ = try await rig.finish(connecting, "端口 \(busy) 一直被占")
                XCTFail("端口 \(busy) 被占着，不该连上")
            } catch let error as SinkConnectError {
                XCTAssertEqual(error, .localPortUnavailable(port: busy, inUse: true))
            }
            XCTAssertEqual(rig.fabric.listenAttempts(on: busy), 4, "端口 \(busy)：头一次加三次重试，之后不再试")
            let answered = await car.mirror.invitesAnswered
            XCTAssertEqual(answered, 0, "端口 \(busy) 被占：监听都没开全，不该发邀请")
            XCTAssertEqual(rig.fabric.connectAttempts, 0, "端口 \(busy) 被占：连车机的邀请端口都不该去连")
            let failures = rig.notes.notes(about: "easyconn.listen.failed")
            XCTAssertEqual(failures.count, 1, "端口 \(busy) 被占：记一笔")
            XCTAssertEqual(failures.first?["port"], "\(busy)")
            XCTAssertEqual(failures.first?["inUse"], "true")
            XCTAssertEqual(failures.first?["retries"], "3")
            XCTAssertEqual(failures.first?["error"], "TransportError.addressInUse", "错误走去敏的写法，不原样写")
            XCTAssertEqual(rig.notes.topics, ["easyconn.listen.failed"], "别的都不该记")
            XCTAssertEqual(rig.clock.pendingCount, 0)

            await squatter.close()
            await rig.assertPortsAreFree("占着端口 \(busy) 的那一方走了之后")
        }
    }

    /// 被占的端口在等的时候放出来了（停止投屏后马上再开始，上一轮的监听刚好还差一点没放掉，就是这样）：
    /// 下一次就开起来，握手接着走；记一笔这个端口重试了几次。监听开全之前不发邀请。
    func testABusyPortReleasedDuringTheWaitLetsTheConnectGoOn() async throws {
        let rig = Rig()
        let car = rig.startCar()
        let squatter = try rig.wire.listen(on: TransportEndpoint("phone:10711"))
        let connecting = rig.startConnecting(rig.sink())

        try await rig.timers([250], "10711 被占，等第一次重试")
        let before = await car.mirror.invitesAnswered
        XCTAssertEqual(before, 0, "监听没开全之前不发邀请")
        await squatter.close()
        rig.clock.advance(by: .milliseconds(250))

        let session = try await rig.finish(connecting, "端口放出来，握手走通")
        let recovered = rig.notes.notes(about: "easyconn.listen.recovered")
        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered.first?["port"], "10711")
        XCTAssertEqual(recovered.first?["retries"], "1")
        XCTAssertEqual(rig.notes.topics, ["easyconn.listen.recovered", "easyconn.car", "easyconn.connected"])
        let answered = await car.mirror.invitesAnswered
        XCTAssertEqual(answered, 1)
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await session.teardown()
    }

    /// 重试的额度是三个端口共用的：头一个端口用掉一次，后面的端口从第二档间隔接着算，只剩两次。
    func testTheRetryBudgetIsSharedByTheThreePorts() async throws {
        let rig = Rig()
        _ = rig.startCar()
        let first = try rig.wire.listen(on: TransportEndpoint("phone:10922"))
        let last = try rig.wire.listen(on: TransportEndpoint("phone:10710"))
        let connecting = rig.startConnecting(rig.sink())

        try await rig.timers([250], "10922 被占，等第一次重试")
        await first.close()
        rig.clock.advance(by: .milliseconds(250))
        try await rig.timers([500], "10922 开起来了，轮到 10710 被占：接着用第二档间隔")
        rig.clock.advance(by: .milliseconds(500))
        try await rig.timers([1000], "10710 还被占：最后一档")
        rig.clock.advance(by: .seconds(1))

        do {
            _ = try await rig.finish(connecting, "10710 一直被占")
            XCTFail("10710 被占着，不该连上")
        } catch let error as SinkConnectError {
            XCTAssertEqual(error, .localPortUnavailable(port: 10710, inUse: true))
        }
        XCTAssertEqual(rig.fabric.listenAttempts(on: 10922), 2)
        XCTAssertEqual(rig.fabric.listenAttempts(on: 10710), 3, "头一次加剩下的两次重试")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.listen.recovered").first?["port"], "10922")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.listen.recovered").first?["retries"], "1")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.listen.failed").first?["port"], "10710")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.listen.failed").first?["retries"], "2")
        XCTAssertEqual(rig.notes.topics, ["easyconn.listen.recovered", "easyconn.listen.failed"])
        await last.close()
        await rig.assertPortsAreFree("放弃之后，先开好的两个监听也放掉了")
    }

    /// 不是「已被占用」的失败（地址不属于本机、没有权限）再试也没用：当场报，并写明不是被占用——
    /// 这种情形不能提示用户去关别的投屏应用。
    func testAPortThatFailsForAnotherReasonIsNotRetried() async throws {
        let rig = Rig()
        _ = rig.startCar()
        rig.fabric.failListens(on: 10711, with: .refused)
        do {
            _ = try await rig.connect(rig.sink(), "10711 开不起来")
            XCTFail("10711 开不起来，不该连上")
        } catch let error as SinkConnectError {
            XCTAssertEqual(error, .localPortUnavailable(port: 10711, inUse: false))
        }
        XCTAssertEqual(rig.fabric.listenAttempts(on: 10711), 1, "只试了一次")
        let failures = rig.notes.notes(about: "easyconn.listen.failed")
        XCTAssertEqual(failures.first?["inUse"], "false")
        XCTAssertEqual(failures.first?["retries"], "0")
        XCTAssertEqual(rig.notes.topics, ["easyconn.listen.failed"])
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await rig.assertPortsAreFree("放弃之后，先开好的 10922 也放掉了")
    }

    /// 等重试的时候用户喊停：以取消收场，不再去开监听，什么都不记，先开好的监听放掉。
    func testCancellingDuringTheRetryWaitStopsTrying() async throws {
        let rig = Rig()
        _ = rig.startCar()
        let squatter = try rig.wire.listen(on: TransportEndpoint("phone:10711"))
        let connecting = rig.startConnecting(rig.sink())
        try await rig.timers([250], "10711 被占，等第一次重试")

        connecting.cancel()
        try await rig.assertCancelled(connecting)
        XCTAssertEqual(rig.fabric.listenAttempts(on: 10711), 1, "喊停之后没有再试")
        XCTAssertEqual(rig.notes.topics, [], "被取消的连接什么都不记")
        XCTAssertEqual(rig.clock.pendingCount, 0, "重试的等待已撤")
        await squatter.close()
        await rig.assertPortsAreFree("取消之后")
    }

    /// 不配重试间隔：被占当场报，仍写明是「已被占用」。
    func testWithoutRetryDelaysABusyPortIsReportedAtOnce() async throws {
        let rig = Rig()
        let squatter = try rig.wire.listen(on: TransportEndpoint("phone:10922"))
        do {
            _ = try await rig.connect(rig.sink(listenRetries: []), "端口被占")
            XCTFail("端口被占着，不该连上")
        } catch let error as SinkConnectError {
            XCTAssertEqual(error, .localPortUnavailable(port: 10922, inUse: true))
        }
        XCTAssertEqual(rig.fabric.listenAttempts(on: 10922), 1)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.listen.failed").first?["retries"], "0")
        await squatter.close()
    }

    /// 占着端口的应用退出之后，同一个宿再连就能连上；连上时记下握手用了几个邀请。
    func testConnectingWorksOnceThePortIsReleased() async throws {
        let rig = Rig()
        let car = rig.startCar()
        let sink = rig.sink(listenRetries: [])
        let squatter = try rig.wire.listen(on: TransportEndpoint("phone:10922"))
        do {
            _ = try await rig.connect(sink, "端口被占")
            XCTFail("端口被占着，不该连上")
        } catch SinkConnectError.localPortUnavailable {
        }
        await squatter.close()

        let session = try await rig.connect(sink, "端口放出来之后连上")
        let answered = await car.mirror.invitesAnswered
        XCTAssertEqual(answered, 1)
        let connected = rig.notes.notes(about: "easyconn.connected")
        XCTAssertEqual(connected.count, 1)
        XCTAssertEqual(connected.first?["peer"], "car:10930")
        XCTAssertEqual(connected.first?["invites"], "1")
        XCTAssertEqual(connected.first?["connectTimeouts"], "0")
        XCTAssertEqual(rig.clock.pendingCount, 0, "握手走完，握手期间的定时器都撤了")
        await session.teardown()
    }

    // MARK: - 邀请没谈成

    /// 车机不在（邀请端口没人听）：还是「连不上」那种传输错误，不归到上面两种里，也不在宿里重试
    /// （底层立刻就有结论，重试交给上层退避之后做）；记下原因，监听放掉。
    func testACarThatIsNotThereIsStillATransportErrorAndIsNotRetried() async throws {
        let rig = Rig()
        do {
            _ = try await rig.connect(rig.sink(), "车机不在")
            XCTFail("没有车机，不该连上")
        } catch let error as TransportError {
            XCTAssertEqual(error, .refused)
        }
        XCTAssertEqual(rig.fabric.connectAttempts, 1, "被拒绝的连接不在宿里重试")
        let failures = rig.notes.notes(about: "easyconn.invite.failed")
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first?["peer"], "car:10930")
        XCTAssertEqual(failures.first?["reason"], "unreachable")
        XCTAssertEqual(failures.first?["error"], "TransportError.refused", "错误走去敏的写法，不原样写")
        XCTAssertEqual(failures.first?["connectTimeouts"], "0")
        XCTAssertNil(failures.first?["system"], "适配器说不出系统给的原因：不带这一项")
        XCTAssertNil(failures.first?["code"])
        XCTAssertEqual(rig.notes.topics, ["easyconn.invite.failed"])
        XCTAssertEqual(rig.clock.pendingCount, 0, "单次连接的时限已撤")
        await rig.assertPortsAreFree("车机不在")
    }

    /// 邀请连都没连上的时候，记录里带上适配器说的系统原因和错误号：`reason` 那一项把「对面明确拒了」和
    /// 「根本到不了」都写成 unreachable，分不开（实测邀请没成时事后说不清是车机应用没在听
    /// 还是手机已经不在车机的网里）。适配器说不出的——上面那一条用的就是——不带这两项。
    func testAnInviteThatCouldNotConnectSaysWhatTheSystemSaid() async throws {
        for (failure, expected) in [
            (TransportConnectFailure(reason: .unreachable, code: 65), ("unreachable", "65")),
            (TransportConnectFailure(reason: .refused, code: 61), ("refused", "61")),
            (TransportConnectFailure(reason: .noLocalAddress), ("noLocalAddress", "-")),
        ] {
            let rig = Rig()
            rig.fabric.saySystemFailure(failure)
            do {
                _ = try await rig.connect(rig.sink(), "车机不在")
                XCTFail("没有车机，不该连上")
            } catch let error as TransportError {
                XCTAssertEqual(error, .refused, "抛出来的错照旧：上层照旧按它办事")
            }
            let failed = try XCTUnwrap(rig.notes.notes(about: "easyconn.invite.failed").first)
            XCTAssertEqual(failed["reason"], "unreachable")
            XCTAssertEqual(failed["system"], expected.0)
            XCTAssertEqual(failed["code"], expected.1)
            XCTAssertEqual(failed.fields.map(\.name).suffix(2), ["system", "code"], "加在原有各项的后面")
        }
    }

    /// 邀请端口连上了，车机没应答就关掉 / 明确拒绝 / 一直不应答：错误类型照旧，记录里各有各的原因。
    func testEachWayAnInviteCanFailIsNotedWithItsReason() async throws {
        enum Behaviour: CaseIterable {
            case closesWithoutAnswering, rejects, neverAnswers
        }
        for behaviour in Behaviour.allCases {
            let rig = Rig()
            let held = HeldTransports()
            rig.wire.serve(TransportEndpoint("car:10930")) { invite in
                Task {
                    _ = try? await ChannelReader(invite).nextBusiness()
                    switch behaviour {
                    case .closesWithoutAnswering:
                        await invite.close()
                    case .rejects:
                        try? await invite.send(
                            EasyConnFraming.business(0x7000_0011, Data(#"{"status":false}"#.utf8)))
                    case .neverAnswers:
                        await held.hold(invite)
                    }
                }
            }
            let connecting = rig.startConnecting(rig.sink(handshakeMillis: 700))
            if behaviour == .neverAnswers {
                try await waitUntil("邀请已经到了车机", timeoutSeconds: 10) { await held.count == 1 }
                try await rig.timers([700], "宿在等邀请的应答，时限 700ms")
                rig.clock.advance(by: .milliseconds(700))
            }
            let expectedReason: String
            do {
                _ = try await rig.finish(connecting, "\(behaviour)")
                XCTFail("\(behaviour)：不该连上")
                continue
            } catch TransportError.closed where behaviour == .closesWithoutAnswering {
                expectedReason = "closedWithoutAnswer"
            } catch ProtocolError.authenticationFailed where behaviour == .rejects {
                expectedReason = "rejected"
            } catch ProtocolError.timedOut(let what) where behaviour == .neverAnswers {
                XCTAssertTrue(what.contains("邀请应答"), "应说明是在等邀请的应答，实际：\(what)")
                expectedReason = "noAnswer"
            }
            let failures = rig.notes.notes(about: "easyconn.invite.failed")
            XCTAssertEqual(failures.count, 1, "\(behaviour)")
            XCTAssertEqual(failures.first?["reason"], expectedReason, "\(behaviour)")
            XCTAssertEqual(
                failures.first?["answerTimeouts"], behaviour == .neverAnswers ? "1" : "0", "\(behaviour)")
            XCTAssertEqual(rig.notes.topics, ["easyconn.invite.failed"], "\(behaviour)")
            XCTAssertEqual(rig.clock.pendingCount, 0, "\(behaviour)：握手期间的定时器都撤了")
            await rig.assertPortsAreFree("\(behaviour)")
            await held.release()
        }
    }

    /// 用户在等邀请应答的时候喊停：这不是失败，不记。
    func testCancellingWhileWaitingForTheInviteAnswerNotesNothing() async throws {
        let rig = Rig()
        let held = HeldTransports()
        rig.wire.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                _ = try? await ChannelReader(invite).nextBusiness()
                await held.hold(invite)
            }
        }
        let connecting = rig.startConnecting(rig.sink())
        try await waitUntil("邀请已经到了车机", timeoutSeconds: 10) { await held.count == 1 }

        connecting.cancel()
        // 取消让等应答的那一步以「连接被关了」提前返回；报给调用方的仍是取消。
        try await rig.assertCancelled(connecting)
        XCTAssertEqual(rig.notes.topics, [], "被取消的连接什么都不记")
        XCTAssertEqual(rig.clock.pendingCount, 0, "等应答的时限已撤")
        await rig.assertPortsAreFree("取消之后")
        await held.release()
    }

    /// 邀请已被答应、正等车机连回来的时候喊停：同样以取消收场，不记成「答应了却没有反连」。
    func testCancellingWhileWaitingForTheCarToConnectBackNotesNothing() async throws {
        let rig = Rig()
        let car = rig.startCar()
        let stale = try await StalePhone.occupy(rig.wire)
        let connecting = rig.startConnecting(rig.sink())
        try await rig.timers([500, 30_000], "邀请已被答应，宿在等反连")

        connecting.cancel()
        try await rig.assertCancelled(connecting)
        let ignored = await car.mirror.invitesIgnored
        XCTAssertEqual(ignored, 1, "车机确实答应了又丢掉了这个邀请")
        XCTAssertEqual(rig.notes.topics, [], "被取消的连接什么都不记")
        XCTAssertEqual(rig.clock.pendingCount, 0, "握手时限和重发间隔都撤了")
        await rig.assertPortsAreFree("取消之后")
        await stale.hangUp()
    }

    // MARK: - 邀请里的每一步只等一秒，等不到就重来

    /// 网络断着的时候去连邀请端口，既不成功也不失败。等满一秒就放弃这一次再连；这时网络恢复，
    /// 第二次就连上——不必等底层那次早就没有希望的连接自己超时。
    func testAStalledConnectIsAbandonedAfterASecondAndTheNextOneGetsThrough() async throws {
        let rig = Rig(stalled: true)
        let car = rig.startCar()
        let connecting = rig.startConnecting(rig.sink())

        try await rig.stuckOnConnect(attempt: 1, "第一次连邀请端口，卡住")
        rig.clock.advance(by: .milliseconds(999))
        XCTAssertEqual(rig.fabric.connectAttempts, 1, "差 1 毫秒到一秒：还在等第一次")
        rig.clock.advance(by: .milliseconds(1))
        try await rig.stuckOnConnect(attempt: 2, "满一秒：放弃第一次，连第二次")
        XCTAssertEqual(rig.fabric.abandonedConnects, 1, "被放弃的那一次已经收掉，没有留在底层接着等")

        rig.fabric.release()
        let session = try await rig.finish(connecting, "网络恢复，第二次连上，握手走通")
        let answered = await car.mirror.invitesAnswered
        XCTAssertEqual(answered, 1)
        let connected = rig.notes.notes(about: "easyconn.connected")
        XCTAssertEqual(connected.first?["invites"], "1")
        XCTAssertEqual(connected.first?["connectTimeouts"], "1")
        XCTAssertEqual(rig.notes.topics, ["easyconn.car", "easyconn.connected"], "中途放弃的那一次不算失败，不另记")
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await session.teardown()
    }

    /// 一直连不通：每秒放弃一次再连，到握手时限为止，报的是连接超时。
    func testAConnectThatNeverGetsThroughGivesUpAtTheHandshakeLimit() async throws {
        let rig = Rig(stalled: true)
        let connecting = rig.startConnecting(rig.sink(handshakeMillis: 2500))

        // 握手时限 2.5 秒：前两次各等满一秒，第三次只剩半秒。
        for (attempt, millis) in [(1, 1000), (2, 1000), (3, 500)] as [(Int, Int64)] {
            try await rig.stuckOnConnect(attempt: attempt, millis: millis, "第 \(attempt) 次连邀请端口，卡住")
            rig.clock.advance(by: .milliseconds(millis))
        }
        do {
            _ = try await rig.finish(connecting, "到 2.5 秒的握手时限为止")
            XCTFail("一直连不通，不该连上")
        } catch let error as TransportError {
            XCTAssertEqual(error, .timedOut)
        }
        XCTAssertEqual(rig.fabric.connectAttempts, 3, "过了握手时限就不再连")
        XCTAssertEqual(rig.fabric.abandonedConnects, 3)
        let failures = rig.notes.notes(about: "easyconn.invite.failed")
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first?["reason"], "unreachable")
        XCTAssertEqual(failures.first?["connectTimeouts"], "3")
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await rig.assertPortsAreFree("放弃之后")
    }

    /// 卡在连邀请端口上的时候用户喊停：立刻结束，不再连下一次，也不记。
    func testCancellingAStalledConnectEndsAtOnceWithoutAnotherTry() async throws {
        let rig = Rig(stalled: true)
        let connecting = rig.startConnecting(rig.sink())
        try await rig.stuckOnConnect(attempt: 1, "第一次连邀请端口，卡住")

        connecting.cancel()
        try await rig.assertCancelled(connecting)
        XCTAssertEqual(rig.fabric.connectAttempts, 1, "喊停之后没有再连")
        XCTAssertEqual(rig.fabric.abandonedConnects, 1, "卡着的那一次已经收掉")
        XCTAssertEqual(rig.notes.topics, [], "被取消的连接什么都不记")
        XCTAssertEqual(rig.clock.pendingCount, 0, "单次连接的时限已撤")
        await rig.assertPortsAreFree("取消之后")
    }

    /// 同上，但底层放弃那次连接要花点时间：单次时限先随取消醒来，这不是「到点没连通」，
    /// 不能当成放弃了一次再去连下一次。
    func testCancellingAStalledConnectThatIsSlowToGiveUpStillMakesNoSecondAttempt() async throws {
        let rig = Rig(stalled: true)
        rig.fabric.holdAbandonedConnects()
        let connecting = rig.startConnecting(rig.sink())
        try await rig.stuckOnConnect(attempt: 1, "第一次连邀请端口，卡住")

        connecting.cancel()
        let (fabric, clock) = (rig.fabric, rig.clock)
        try await waitUntil("单次时限随取消撤掉，底层那次连接还没收场", timeoutSeconds: 10) {
            clock.pendingCount == 0 && fabric.abandonedConnects == 1
        }
        // 先让提前醒来的时限那一头走完，再放底层那次连接收场。这一等只为保证「把取消当成到点」的写法
        // 一定会在这里露馅；正确的实现不论等不等结果都一样。
        try await Task.sleep(nanoseconds: 100_000_000)
        fabric.letAbandonedConnectsFinish()

        try await rig.assertCancelled(connecting)
        XCTAssertEqual(fabric.connectAttempts, 1, "喊停之后没有再连")
        XCTAssertEqual(rig.notes.topics, [], "被取消的连接什么都不记")
        await rig.assertPortsAreFree("取消之后")
    }

    /// 不设单次时限时，只连一次，等多久由底层决定（时钟上不挂这个时限）。
    func testWithoutAConnectLimitTheSingleAttemptIsLeftToTheTransport() async throws {
        let rig = Rig(stalled: true)
        _ = rig.startCar()
        let connecting = rig.startConnecting(rig.sink(stepTimeout: nil))
        let (fabric, clock) = (rig.fabric, rig.clock)
        try await waitUntil("连邀请端口，卡住", timeoutSeconds: 10) { fabric.connectAttempts == 1 }
        XCTAssertEqual(clock.pendingCount, 0, "没有单次时限")
        clock.advance(by: .seconds(5))
        XCTAssertEqual(fabric.connectAttempts, 1, "过多久都不重连")

        fabric.release()
        let session = try await rig.finish(connecting, "底层那一次终于连上")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.connected").first?["connectTimeouts"], "0")
        await session.teardown()
    }

    /// 放弃的那一刻底层恰好连上了：这条连接要关掉，不能留着——车机会把一条不说话的连接一直挂在邀请口上。
    func testAConnectionThatComesUpJustAsItIsAbandonedIsClosed() async throws {
        let rig = Rig(stalled: true)
        let arrivals = rig.startCarThatOnlyAnswers()
        rig.fabric.completeAbandonedConnects()
        let connecting = rig.startConnecting(rig.sink())

        try await rig.stuckOnConnect(attempt: 1, "第一次连邀请端口，卡住")
        rig.clock.advance(by: .seconds(1))
        try await waitUntil("被放弃的那条连接到了车机，随即被手机关掉", timeoutSeconds: 10) {
            await arrivals.seen == [.closedWithoutAWord]
        }
        try await rig.stuckOnConnect(attempt: 2, "第二次连邀请端口，卡住")

        rig.fabric.release()
        try await waitUntil("第二次连上，邀请发到了车机", timeoutSeconds: 10) {
            await arrivals.seen == [.closedWithoutAWord, .invited]
        }
        connecting.cancel()
        _ = try await withTimeout("放弃这次连接", seconds: 10) { await connecting.result }
    }

    /// 连邀请端口的这一会儿里用户喊停，而那条连接偏偏建成了：邀请不发了（免得车机照着它白连一趟），
    /// 连接关掉。不设单次时限，建成的连接一定交到宿手里，由宿自己决定发不发。
    func testAConnectionThatComesUpAfterCancellationIsClosedWithoutSendingTheInvite() async throws {
        let rig = Rig(stalled: true)
        let arrivals = rig.startCarThatOnlyAnswers()
        rig.fabric.completeAbandonedConnects()
        let connecting = rig.startConnecting(rig.sink(stepTimeout: nil))
        let fabric = rig.fabric
        try await waitUntil("连邀请端口，卡住", timeoutSeconds: 10) { fabric.connectAttempts == 1 }

        connecting.cancel()
        try await rig.assertCancelled(connecting)
        try await waitUntil("那条连接到了车机，一个字没发就被手机关掉", timeoutSeconds: 10) {
            await arrivals.seen == [.closedWithoutAWord]
        }
        XCTAssertEqual(rig.notes.topics, [], "被取消的连接什么都不记")
        await rig.assertPortsAreFree("取消之后")
    }

    /// 邀请端口连上了、邀请也发出去了，车机却不应答（连接刚建好网络就断了时就是这样）。等满一秒就放弃
    /// 这一次，关掉连接，换一条再邀；这一次得到应答，握手接着走。
    func testAnInviteLeftUnansweredIsAbandonedAfterASecondAndSentAgain() async throws {
        let rig = Rig()
        let car = SilentThenAnsweringCar()
        rig.wire.serve(TransportEndpoint("car:10930")) { invite in
            Task { await car.receive(invite) }
        }
        // 握手时限 1.7 秒；不开周期重发，这样后面的邀请只可能来自「没等到应答就重来」。
        let connecting = rig.startConnecting(rig.sink(handshakeMillis: 1700, retry: nil))

        try await waitUntil("第一个邀请到了车机，它不应答", timeoutSeconds: 10) { await car.invites == 1 }
        try await rig.timers([1000], "宿在等应答：这一步只等一秒")
        rig.clock.advance(by: .milliseconds(999))
        let invitesSoFar = await car.invites
        XCTAssertEqual(invitesSoFar, 1, "差 1 毫秒到一秒：还在等第一个邀请的应答")
        rig.clock.advance(by: .milliseconds(1))

        try await rig.timers([1700], "第二个邀请得到了应答，宿在等反连")
        let invites = await car.invites
        XCTAssertEqual(invites, 2)
        try await waitUntil("没得到应答的那条连接被手机关掉了", timeoutSeconds: 10) {
            await car.closedUnanswered == 1
        }
        // 这辆车机不反连：让握手到时限结束，从报的错里读出两个计数。
        rig.clock.advance(by: .milliseconds(1700))
        do {
            _ = try await rig.finish(connecting, "到握手时限结束")
            XCTFail("车机没有反连，不该连上")
        } catch let error as SinkConnectError {
            XCTAssertEqual(error, .invitedButNoCallback(invitesSent: 2, invitesAccepted: 1))
        }
        XCTAssertEqual(rig.clock.pendingCount, 0)
    }

    /// 车机一直不应答：每秒放弃一次再邀，到握手时限为止，报的是等邀请应答超时。
    func testAnInviteThatIsNeverAnsweredGivesUpAtTheHandshakeLimit() async throws {
        let rig = Rig()
        let held = HeldTransports()
        rig.wire.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                _ = try? await ChannelReader(invite).nextBusiness()
                await held.hold(invite)
            }
        }
        let connecting = rig.startConnecting(rig.sink(handshakeMillis: 2500))

        // 握手时限 2.5 秒：前两次各等满一秒，第三次只剩半秒。
        for (invite, millis) in [(1, 1000), (2, 1000), (3, 500)] as [(Int, Int64)] {
            try await waitUntil("第 \(invite) 个邀请到了车机", timeoutSeconds: 10) { await held.count == invite }
            try await rig.timers([millis], "宿在等第 \(invite) 个邀请的应答")
            rig.clock.advance(by: .milliseconds(millis))
        }
        do {
            _ = try await rig.finish(connecting, "到 2.5 秒的握手时限为止")
            XCTFail("车机一直不应答，不该连上")
        } catch ProtocolError.timedOut(let what) {
            XCTAssertTrue(what.contains("邀请应答"), "应说明是在等邀请的应答，实际：\(what)")
        }
        let arrived = await held.count
        XCTAssertEqual(arrived, 3, "过了握手时限就不再邀")
        let failures = rig.notes.notes(about: "easyconn.invite.failed")
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first?["reason"], "noAnswer")
        XCTAssertEqual(failures.first?["answerTimeouts"], "3")
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await rig.assertPortsAreFree("放弃之后")
        await held.release()
    }

    // MARK: - 答应了邀请却不连回来

    /// 车机认为上一次会话还连着：邀请照样答应，但不执行。到握手时限报的是「答应了却没有反连」，
    /// 带着发了几个邀请、几个被答应；握手时限（400ms）比重发间隔（500ms）短，没有重发，各是 1。
    func testACarThatAcceptsButNeverConnectsBackIsReportedWithTheInviteCounts() async throws {
        let rig = Rig()
        let car = rig.startCar()
        let stale = try await StalePhone.occupy(rig.wire)

        let connecting = rig.startConnecting(rig.sink(handshakeMillis: 400))
        try await rig.timers([400, 500], "邀请已被答应，宿在等反连")
        rig.clock.advance(by: .milliseconds(400))
        do {
            _ = try await rig.finish(connecting, "车机一直忙")
            XCTFail("车机没有反连，不该连上")
        } catch let error as SinkConnectError {
            XCTAssertEqual(error, .invitedButNoCallback(invitesSent: 1, invitesAccepted: 1))
        }
        let ignored = await car.mirror.invitesIgnored
        XCTAssertEqual(ignored, 1, "车机确实答应了又丢掉了这个邀请")
        let missing = rig.notes.notes(about: "easyconn.callback.missing")
        XCTAssertEqual(missing.count, 1)
        XCTAssertEqual(missing.first?["peer"], "car:10930")
        XCTAssertEqual(missing.first?["invites"], "1")
        XCTAssertEqual(missing.first?["accepted"], "1")
        XCTAssertEqual(rig.notes.topics, ["easyconn.callback.missing"])
        XCTAssertEqual(rig.clock.pendingCount, 0, "放弃之后重发的定时器也撤了")
        await rig.assertPortsAreFree("放弃之后")
        await stale.hangUp()
    }

    /// 重发的邀请也算在数里：握手时限 700ms，第 500ms 重发一次，再过 200ms 到时限。
    func testResentInvitesAreCounted() async throws {
        let rig = Rig()
        let car = rig.startCar()
        let stale = try await StalePhone.occupy(rig.wire)

        let connecting = rig.startConnecting(rig.sink(handshakeMillis: 700))
        try await rig.timers([500, 700], "第一个邀请已被答应，宿在等反连")
        rig.clock.advance(by: Self.retry)
        try await waitUntil("重发的邀请也被丢掉", timeoutSeconds: 10) { await car.mirror.invitesIgnored == 2 }
        try await rig.timers([200, 500], "重发的邀请也被答应了，宿接着等：时限还剩 200ms")
        rig.clock.advance(by: .milliseconds(200))

        do {
            _ = try await rig.finish(connecting, "到握手时限结束")
            XCTFail("车机没有反连，不该连上")
        } catch let error as SinkConnectError {
            XCTAssertEqual(error, .invitedButNoCallback(invitesSent: 2, invitesAccepted: 2))
        }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.callback.missing").first?["invites"], "2")
        await stale.hangUp()
    }

    /// 重发的邀请没能发出去（连接刚建好就断了）：不算发过。
    func testAnInviteThatCouldNotBeSentIsNotCounted() async throws {
        let rig = Rig()
        let car = rig.startCar()
        let stale = try await StalePhone.occupy(rig.wire)
        rig.fabric.faultSends(.fails, onAttempt: 2)

        let connecting = rig.startConnecting(rig.sink(handshakeMillis: 700))
        try await rig.timers([500, 700], "第一个邀请已被答应，宿在等反连")
        rig.clock.advance(by: Self.retry)
        try await rig.timers([200, 500], "重发的那个没发出去，宿接着等：时限还剩 200ms")
        XCTAssertEqual(rig.fabric.connectAttempts, 2, "重发时确实又连了一次邀请口")
        rig.clock.advance(by: .milliseconds(200))

        do {
            _ = try await rig.finish(connecting, "到握手时限结束")
            XCTFail("车机没有反连，不该连上")
        } catch let error as SinkConnectError {
            XCTAssertEqual(error, .invitedButNoCallback(invitesSent: 1, invitesAccepted: 1))
        }
        let ignored = await car.mirror.invitesIgnored
        XCTAssertEqual(ignored, 1, "车机只收到过一个邀请")
        XCTAssertEqual(rig.notes.topics, ["easyconn.callback.missing"], "重发失败不算数，也不另记")
        await stale.hangUp()
    }

    /// 第一个邀请被车机丢掉、重发的那个才连上：握手成功时记下的是用了 2 个邀请。
    /// 车机收到邀请就动手反连，握手可能赶在手机这边那次「发送」返回之前走完；这里让它一直不返回，
    /// 记下的数里也得有这一个。
    func testTheConnectedNoteSaysHowManyInvitesItTook() async throws {
        let rig = Rig()
        let car = rig.startCar()
        let stale = try await StalePhone.occupy(rig.wire)
        rig.fabric.faultSends(.returnsLate, onAttempt: 2)

        let connecting = rig.startConnecting(rig.sink())
        try await waitUntil("第一个邀请被丢掉", timeoutSeconds: 10) { await car.mirror.invitesIgnored == 1 }
        try await rig.timers([500, 30_000], "手机在数重发间隔")
        await stale.hangUp()
        try await rig.timers([100, 500, 30_000], "车机发现断开，在数它的 100ms")
        rig.clock.advance(by: Self.retry)

        let session = try await rig.finish(connecting, "重发的邀请连上")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.connected").first?["invites"], "2")
        XCTAssertEqual(rig.notes.topics, ["easyconn.car", "easyconn.connected"], "被丢掉的那个邀请不算失败，不另记")
        await session.teardown()
    }

    /// 「发了几个」和「答应了几个」是两个数：第一个邀请被答应，重发的那个没等到应答连接就被关了。
    func testAnInviteThatGotNoAnswerCountsAsSentButNotAccepted() async throws {
        let rig = Rig()
        let invites = Counter()
        rig.wire.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard (try? await ChannelReader(invite).nextBusiness()) != nil else { return }
                if await invites.next() == 1 {
                    try? await invite.send(
                        EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
                }
                await invite.close()
            }
        }

        let connecting = rig.startConnecting(rig.sink(handshakeMillis: 700))
        try await rig.timers([500, 700], "第一个邀请已被答应，宿在等反连")
        rig.clock.advance(by: Self.retry)
        try await waitUntil("重发的邀请到了车机", timeoutSeconds: 10) { await invites.value == 2 }
        try await rig.timers([200, 500], "重发的那个没有应答，宿接着等：时限还剩 200ms")
        rig.clock.advance(by: .milliseconds(200))

        do {
            _ = try await rig.finish(connecting, "到握手时限结束")
            XCTFail("车机没有反连，不该连上")
        } catch let error as SinkConnectError {
            XCTAssertEqual(error, .invitedButNoCallback(invitesSent: 2, invitesAccepted: 1))
        }
        let missing = rig.notes.notes(about: "easyconn.callback.missing")
        XCTAssertEqual(missing.first?["invites"], "2")
        XCTAssertEqual(missing.first?["accepted"], "1")
        XCTAssertEqual(rig.notes.topics, ["easyconn.callback.missing"], "重发失败不算数，也不另记")
    }

    /// 车机的第一条反连到了之后握手卡住：邀请是被执行了的，这不是「答应了却没有反连」，仍报等反连超时。
    func testAHandshakeThatStallsAfterTheFirstCallbackIsStillAPlainTimeout() async throws {
        let rig = Rig()
        let held = HeldTransports()
        let wire = rig.wire
        wire.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard (try? await ChannelReader(invite).nextBusiness()) != nil else { return }
                try? await invite.send(
                    EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
                await invite.close()
                guard let c2p = try? await wire.connect(to: TransportEndpoint("phone:10922")) else { return }
                try? await c2p.send(EasyConnFraming.business(0x10000))
                _ = try? await ChannelReader(c2p).nextBusiness()  // 0x10001
                await held.hold(c2p)  // 握到这里就停住：第二条业务连接不来
            }
        }

        let connecting = rig.startConnecting(rig.sink(handshakeMillis: 400))
        try await waitUntil("车机的第一条反连握完手，然后停住", timeoutSeconds: 10) { await held.count == 1 }
        try await rig.timers([400, 500], "宿在等其余几条反连")
        rig.clock.advance(by: .milliseconds(400))
        do {
            _ = try await rig.finish(connecting, "握手卡在半路")
            XCTFail("握手没有走完，不该连上")
        } catch ProtocolError.timedOut(let what) {
            XCTAssertTrue(what.contains("反连"), "应说明是在等反连，实际：\(what)")
        }
        // 不归「监听开不起来 / 邀请没谈成 / 答应了没反连」那三种；记的是握手走到了哪一步
        // （各步的情形见 `EasyConnHandshakeProgressTests`）。
        XCTAssertEqual(rig.notes.topics, ["easyconn.handshake.timeout"])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.handshake.timeout").first?["waitingFor"], "p2c")
        await rig.assertPortsAreFree("放弃之后")
        await held.release()
    }
}

/// 包在内存网络外面的一层，给宿用。监听原样交给里面那张网；对外的连接可以做几样手脚：
/// - 卡住——既不成功也不失败，像网络断着时那样——直到 `release()`，或者发起它的任务被取消
///   （传输端口的约定：取消后连接要尽快放弃）；
/// - 被取消之后不马上收场（`holdAbandonedConnects()`）；
/// - 连上之后在「发送」上出毛病（`faultSends(_:onAttempt:)`）；
/// - 某个端口的监听以「不是被占用」的原因失败（`failListens(on:with:)`），并数每个端口试过几次监听。
private final class StallingFabric: TransportFabric, @unchecked Sendable {
    /// 交出去的连接在发送上出什么毛病。
    enum SendFault {
        /// 发不出去：连接刚建好就断了。
        case fails
        /// 数据照常送到对端，但 `send` 迟迟不返回，直到发起它的任务被取消。
        case returnsLate
    }

    private let inner: InMemoryFabric
    private let released = OneShotSignal()
    private let lock = NSLock()
    private var attempts = 0
    private var abandoned = 0
    private var completesWhenAbandoned = false
    /// 被取消的连接等它放行才收场；平时是放行着的。
    private var abandonedGate = OneShotSignal()
    private var sendFaults: [Int: SendFault] = [:]
    private var listens: [Int: Int] = [:]
    private var listenFaults: [Int: TransportError] = [:]

    init(_ inner: InMemoryFabric, stalled: Bool) {
        self.inner = inner
        if !stalled { released.fire() }
        abandonedGate.fire()
    }

    private var systemFailure: TransportConnectFailure?

    /// 之后问「上一次没连上，系统给的原因」时答这个（真适配器在连接失败时自己记下来；仿真的网络说不出）。
    func saySystemFailure(_ failure: TransportConnectFailure) { lock.withLock { systemFailure = failure } }

    func lastConnectFailure(to endpoint: TransportEndpoint) -> TransportConnectFailure? {
        lock.withLock { systemFailure }
    }

    /// 一共发起过几次连接。
    var connectAttempts: Int { lock.withLock { attempts } }
    /// 其中几次是卡着的时候被取消掉的。
    var abandonedConnects: Int { lock.withLock { abandoned } }

    /// 网络恢复：卡着的和之后的连接都照常进行。
    func release() { released.fire() }

    /// 之后被取消的连接不抛错，而是当场连上并交出去：模拟「放弃的那一刻它恰好连上了」。
    func completeAbandonedConnects() { lock.withLock { completesWhenAbandoned = true } }

    /// 之后的连接被取消了也不马上收场，要等 `letAbandonedConnectsFinish()`：模拟底层放弃一次连接要花点时间。
    func holdAbandonedConnects() { lock.withLock { abandonedGate = OneShotSignal() } }
    func letAbandonedConnectsFinish() { lock.withLock { abandonedGate }.fire() }

    /// 第 `attempt` 次连接连上之后，发送出 `fault` 这种毛病。
    func faultSends(_ fault: SendFault, onAttempt attempt: Int) {
        lock.withLock { sendFaults[attempt] = fault }
    }

    /// 在这个端口上一共试过几次监听（成不成都算）。
    func listenAttempts(on port: Int) -> Int { lock.withLock { listens[port, default: 0] } }

    /// 之后在这个端口上的监听一律以 `error` 失败：模拟「不是被占用」的开不起来。
    func failListens(on port: Int, with error: TransportError) {
        lock.withLock { listenFaults[port] = error }
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        let port = Int(endpoint.id.split(separator: ":").last ?? "") ?? 0
        let fault = lock.withLock { () -> TransportError? in
            listens[port, default: 0] += 1
            return listenFaults[port]
        }
        if let fault { throw fault }
        return try inner.listen(on: endpoint)
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        let (attempt, gate) = lock.withLock { () -> (Int, OneShotSignal) in
            attempts += 1
            return (attempts, abandonedGate)
        }
        if !(await released.wait()) {
            let complete = lock.withLock { () -> Bool in
                abandoned += 1
                return completesWhenAbandoned
            }
            // 另起的任务不随调用方取消，等它的结果也不会被取消打断。
            _ = await Task { await gate.wait() }.value
            if !complete { throw CancellationError() }
        }
        let transport = try await inner.connect(to: endpoint)
        guard let fault = lock.withLock({ sendFaults[attempt] }) else { return transport }
        return FaultySendTransport(base: transport, fault: fault)
    }
}

/// 发送上出毛病的连接（见 `StallingFabric.SendFault`）；收和关照常。
private struct FaultySendTransport: Transport {
    let base: any Transport
    let fault: StallingFabric.SendFault
    private let neverFires = OneShotSignal()

    init(base: any Transport, fault: StallingFabric.SendFault) {
        self.base = base
        self.fault = fault
    }

    var incoming: AsyncStream<Data> { base.incoming }

    func send(_ data: Data) async throws {
        switch fault {
        case .fails:
            throw TransportError.closed
        case .returnsLate:
            try await base.send(data)
            _ = await neverFires.wait()
        }
    }

    func close() async { await base.close() }
}

/// 手写的车机：第一个邀请收下不应答，等手机把那条连接关掉；之后的邀请都应答「接受」。从不反连。
private actor SilentThenAnsweringCar {
    private(set) var invites = 0
    /// 没应答的连接里，被手机关掉了几条。
    private(set) var closedUnanswered = 0

    func receive(_ invite: any Transport) async {
        let reader = ChannelReader(invite)
        guard (try? await reader.nextBusiness()) != nil else { return }
        invites += 1
        if invites == 1 {
            while (try? await reader.nextBusiness()) != nil {}
            closedUnanswered += 1
        } else {
            try? await invite.send(EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
        }
    }
}

/// 把连接留着不关，直到 `release`。
private actor HeldTransports {
    private var held: [any Transport] = []
    var count: Int { held.count }

    func hold(_ transport: any Transport) { held.append(transport) }

    func release() async {
        for transport in held { await transport.close() }
        held = []
    }
}

private actor Counter {
    private(set) var value = 0

    func next() -> Int {
        value += 1
        return value
    }
}

/// 车机的邀请口上依次来过什么。
private actor InviteArrivals {
    enum Arrival: Equatable {
        /// 连上来，一个字节没发就被对方关了。
        case closedWithoutAWord
        /// 连上来并发了邀请。
        case invited
    }

    private(set) var seen: [Arrival] = []

    func note(_ arrival: Arrival) { seen.append(arrival) }
}
