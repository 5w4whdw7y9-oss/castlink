import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 接收端按来源地址收连接（`peerAdmission`）。
///
/// 接收端的四个口开着的时候，同一个网络里谁都连得进来。光连进来拿不到画面（要先过配对验证），但能捣乱：
/// - 画面口、事件口上「后来的顶掉先来的」——别人连一下，手机那条就被关了，画面停、触控送不到；
/// - 没验证的控制连接只留几条，再来就关最早的——别人多连几条，正在握手的手机被挤出去；
/// - 配对码是公开的默认值——认得它的人能配上对，接着顶掉正在通的这一通。
///
/// 所以组合根可以给一个判断（同机那条路：只收本机自己来的）。这里验：不收的连接在哪个口上都当场被关，
/// 上面三样一样都做不成；手机自己不受影响；被拒的记一笔、量有上限；喊停照样干净。
/// 每一样都有一条「不给判断时确实做得成」的对照，免得用例只是恰好没撞上。
///
/// 地址是仿真网络里的（`InMemoryFabric.host`）；真套接字报的对端地址由传输契约的用例管，这里不验。
final class CarPlayPeerAdmissionScenarioTests: XCTestCase {
    private typealias Event = CarPlayLoopbackSource.ReceiverEvent

    private static let width = 1280
    private static let height = 720
    /// 手机的地址（同机那条路上就是本机自己的地址），和同一个网络里的另一台。
    private static let phoneAddress = "172.20.10.1"
    private static let strangerAddress = "172.20.10.7"
    private static let ports = [("control", 7000), ("media", 7100), ("event", 7200), ("audio", 7300)]
    /// 握手每一步等应答的时限。配对里有几步是大数运算，机器忙时一步要好几秒；这里量的不是快慢。
    private static let stepNanos: UInt64 = 30_000_000_000

    private struct Rig {
        let world: FaultWorld
        let identities = CarPlayIdentities()
        let source: CarPlayLoopbackSource
        let sink = StagedSink()
        let log = SessionLog()
        let seen = Locked<[Event]>([])
        /// 接收端说过几次「有控制连接连进来了」。
        let arrivals = Locked(0)
        let run: Outcome<Void>

        /// - Parameters:
        ///   - admission: 接收端的判断；默认只收手机那个地址。nil 是不给判断（都收）。
        ///   - knowsThePhone: 接收端一开始认不认得这部手机；不认得的话手机要先配对。
        init(
            admission: PeerAdmission? = PeerAdmissions.only([
                CarPlayPeerAdmissionScenarioTests.phoneAddress
            ]), knowsThePhone: Bool = true
        ) {
            let world = FaultWorld(seed: 1)
            let identities = self.identities
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: knowsThePhone ? [identities.controllerID: identities.controllerLTPK] : [:],
                peerAdmission: admission)
            let (seen, arrivals) = (self.seen, self.arrivals)
            source.observeReceiver { event in seen.update { $0.append(event) } }
            source.observeControlConnections { arrivals.update { $0 += 1 } }
            let (sink, log, env) = (self.sink, self.log, world.env)
            let peer = sink.peer
            self.world = world
            self.source = source
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 0,
                    onEvent: { log.record($0) })
            }
        }

        func ready() async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("内容源启动、接收端开始监听") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        }

        var session: StagedSession { sink.sessions[0] }

        /// 仿真网络上地址为 `address` 的一台；nil 是底层报不出地址的那种连接。
        private func fabric(at address: String?) -> any TransportFabric {
            address.map { world.wire.host($0) } ?? world.wire
        }

        /// 从 `address` 来的一部手机。
        func phone(
            from address: String? = CarPlayPeerAdmissionScenarioTests.phoneAddress,
            manners: ScriptedCarPlayPhone.Manners = ScriptedCarPlayPhone.Manners()
        ) -> ScriptedCarPlayPhone {
            ScriptedCarPlayPhone(
                fabric: fabric(at: address), identities: identities,
                stepNanos: CarPlayPeerAdmissionScenarioTests.stepNanos, manners: manners)
        }

        func call(_ phone: ScriptedCarPlayPhone) async throws -> ScriptedCarPlayPhone.Call {
            try await phone.call(
                width: CarPlayPeerAdmissionScenarioTests.width,
                height: CarPlayPeerAdmissionScenarioTests.height)
        }

        /// 从 `address` 连一下 `port` 这个口，连上了什么都不发、也不走。
        func knock(
            _ port: Int, from address: String? = CarPlayPeerAdmissionScenarioTests.strangerAddress
        ) async throws -> any Transport {
            try await fabric(at: address).connect(to: TransportEndpoint("carplay-receiver:\(port)"))
        }

        /// 接收端记过的「没收」：每条写成「名字=值」的一串。
        var rejections: [[String]] {
            world.notes.notes(about: "carplay.receiver.rejected").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }
            }
        }

        /// 接进来的第 `ordinal` 条 `port` 口连接此刻是不是还开着（产品这一侧看）。
        func isOpen(_ port: Int, _ ordinal: Int) -> Bool {
            world.faults.summary().first { $0.id.description == "←carplay-receiver:\(port)#\(ordinal)" }?.fate
                == .open
        }

        func stop(file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let census = world.faults.census
            XCTAssertEqual(census.listeners, 0, "喊停返回时还有监听口开着", file: file, line: line)
            XCTAssertEqual(
                census.unclosedLinks, 0, "喊停返回时还有连接没关：\(world.faults.leftovers())", file: file, line: line)
            let run = self.run
            try await waitForWindDown(run, file: file, line: line)
        }
    }

    /// 等接收端收到至少 `count` 帧画面，并核对至今的画面从关键帧开始、一帧不坏。
    private func assertPicture(
        _ rig: Rig, atLeast count: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let session = rig.session
        try await waitUntil("\(what)：收到 \(count) 帧画面", file: file, line: line) {
            session.frames.count >= count
        }
        let frames = session.frames
        XCTAssertTrue(
            frames.firstIsKeyframe && frames.isClean, "\(what)：\(frames.summary)", file: file, line: line)
    }

    /// 等这条连接被对面关掉（它的入站流结束）。
    private func assertClosedByTheReceiver(
        _ transport: any Transport, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let drained = Outcome { for await _ in transport.incoming {} }
        try await waitUntil("\(what)：被接收端关掉", file: file, line: line) { drained.isDone }
    }

    /// 一通电话接通之后该报的三件事（后两件谁先谁后不一定）。
    private func assertOneCallUp(
        _ rig: Rig, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let seen = rig.seen
        try await waitUntil("\(what)：通话、事件通道、画面都报了", file: file, line: line) { seen.value.count >= 3 }
        let events = seen.value
        XCTAssertEqual(events.count, 3, "\(what)：\(events)", file: file, line: line)
        XCTAssertEqual(events.first, .callStarted(call: 1), file: file, line: line)
        XCTAssertTrue(
            events.contains(.eventChannelOpened(call: 1)), "\(what)：\(events)", file: file, line: line)
        XCTAssertTrue(events.contains(.videoStarted(call: 1)), "\(what)：\(events)", file: file, line: line)
    }

    // MARK: 不收的连接，哪个口上都当场关掉

    /// 陌生地址连四个口：每条都被关掉，各记一笔；不算「有手机来了」，不报任何事。之后手机自己来，照常接通。
    func testAStrangerIsTurnedAwayOnEveryPortAndThePhoneIsServedAsUsual() async throws {
        let rig = Rig()
        try await rig.ready()
        let listening = try XCTUnwrap(rig.world.notes.notes(about: "carplay.receiver.listening").first)
        XCTAssertEqual(listening["peerAdmission"], "1", "起来的时候记了「挑来源」")

        for (name, port) in Self.ports {
            let knock = try await rig.knock(port)
            try await assertClosedByTheReceiver(knock, "陌生人连 \(name) 口")
        }
        XCTAssertEqual(
            rig.rejections,
            Self.ports.map { ["port=\($0.0)", "from=\(Self.strangerAddress)", "n=1"] },
            "每个口各记一笔：哪个口、从哪儿来、第几条")
        XCTAssertEqual(rig.arrivals.value, 0, "被拒的控制连接不算「手机来了」")
        XCTAssertEqual(rig.seen.value, [], "没有通话")
        XCTAssertTrue(
            rig.world.notes.notes(about: "carplay.receiver.control").isEmpty, "被拒的连接没进到控制面那一层")

        let call = try await rig.call(rig.phone())
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "手机自己来")
        try await assertOneCallUp(rig, "手机自己来")
        XCTAssertEqual(rig.arrivals.value, 1)
        XCTAssertEqual(rig.rejections.count, 4, "手机的连接一条都没被拒")

        try await rig.stop()
        await call.hangUp()
        await rig.world.assertNothingLeftBehind("陌生人被挡在门外、手机照常投屏之后")
    }

    /// 报不出地址的连接也不收（现成那几道判断的规矩：认不出来的宁可不要）。
    func testAConnectionWhoseAddressCannotBeToldIsTurnedAway() async throws {
        let rig = Rig()
        try await rig.ready()

        let nameless = rig.phone(from: nil)
        do {
            _ = try await rig.call(nameless)
            XCTFail("报不出地址的手机不该打得通")
        } catch {}
        XCTAssertEqual(rig.rejections, [["port=control", "from=unknown", "n=1"]])
        XCTAssertEqual(rig.seen.value, [])

        try await rig.stop()
        await nameless.shutdown()
        await rig.world.assertNothingLeftBehind("报不出地址的连接被拒之后")
    }

    // MARK: 顶不掉正在通的这一通

    /// 通话中，陌生人去连画面口、事件口、声音口、控制口，一轮又一轮：手机那几条连接一条没动，
    /// 画面照出、触控照送，接收端没报任何一样断了。
    func testAStrangerCannotUnseatTheLiveCallsPictureOrEventChannel() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call(rig.phone())
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "接通之后")
        try await assertOneCallUp(rig, "接通之后")

        for round in 1...3 {
            for (name, port) in Self.ports {
                let knock = try await rig.knock(port)
                try await assertClosedByTheReceiver(knock, "第 \(round) 轮，陌生人连 \(name) 口")
            }
        }
        try await assertPicture(rig, atLeast: rig.session.frames.count + 40, "陌生人来过之后")
        XCTAssertEqual(rig.seen.value.count, 3, "没有哪一样断了、换了：\(rig.seen.value)")
        for port in [7000, 7100, 7200] {
            XCTAssertTrue(rig.isOpen(port, 0), "手机在 \(port) 口上的那条连接还开着")
        }
        rig.session.touchDown(slot: 0)
        try await waitUntil("触控还是送到手机") { call.touchReports.count == 1 }
        XCTAssertEqual(rig.rejections.count, 12)
        XCTAssertEqual(rig.arrivals.value, 1, "只有手机那一条算「手机来了」")
        XCTAssertFalse(rig.run.isDone)

        try await rig.stop()
        await call.hangUp()
        await rig.world.assertNothingLeftBehind("陌生人反复来连、通话不受影响之后")
    }

    /// 对照：不给判断的时候，陌生人连一下画面口，手机那条画面连接就被顶掉、关了——接收端还当是画面重新起来了。
    /// 这是「后来的顶掉先来的」本来的样子（手机自己重新起画面靠它），也是要有上面那道判断的原因。
    func testWithoutAnAdmissionAStrangerOnThePicturePortUnseatsThePhone() async throws {
        let rig = Rig(admission: nil)
        try await rig.ready()
        let listening = try XCTUnwrap(rig.world.notes.notes(about: "carplay.receiver.listening").first)
        XCTAssertEqual(listening["peerAdmission"], "0")
        let call = try await rig.call(rig.phone())
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "接通之后")
        try await assertOneCallUp(rig, "接通之后")

        let knock = try await rig.knock(7100)
        let seen = rig.seen
        try await waitUntil("接收端把陌生人那条当成了新的画面连接") {
            seen.value.filter { $0 == .videoStarted(call: 1) }.count == 2
        }
        try await waitUntil("手机那条画面连接被接收端关了") { !rig.isOpen(7100, 0) }
        XCTAssertTrue(rig.isOpen(7100, 1), "陌生人那条占着位置")
        XCTAssertEqual(rig.rejections, [], "没有判断，也就没有「没收」")

        await knock.close()
        try await rig.stop()
        await call.hangUp()
        await rig.world.assertNothingLeftBehind("对照：陌生人顶掉了手机的画面连接之后")
    }

    // MARK: 挤不掉正在握手的手机

    /// 手机握手握到一半（还没验证完）。陌生人连控制口，连得比接收端留给「没验证的连接」的位置（4 个）还多，
    /// 连上了也不走：都被关掉，手机接着握完、出画面。
    func testStrangersCannotCrowdOutAPhoneThatIsStillShakingHands() async throws {
        let (atLastStep, goOn) = (OneShotSignal(), OneShotSignal())
        var manners = ScriptedCarPlayPhone.Manners()
        manners.beforeStep = { step in
            guard step == "pair-verify M4" else { return }
            atLastStep.fire()
            _ = await goOn.wait()
        }
        let rig = Rig()
        try await rig.ready()
        let phone = rig.phone(manners: manners)
        let placing = Outcome { try await rig.call(phone) }
        _ = await atLastStep.wait()

        var knocks: [any Transport] = []
        for _ in 0..<8 { knocks.append(try await rig.knock(7000)) }
        for (index, knock) in knocks.enumerated() {
            try await assertClosedByTheReceiver(knock, "第 \(index + 1) 个陌生人连控制口")
        }
        XCTAssertTrue(rig.isOpen(7000, 0), "手机那条握到一半的控制连接还在")

        goOn.fire()
        try await waitUntil("手机接着把握手走完") { placing.isDone }
        let call = try XCTUnwrap(placing.value, "手机没打通：\(String(describing: placing.error))")
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "握手被陌生人打扰之后")
        try await assertOneCallUp(rig, "握手被陌生人打扰之后")
        XCTAssertEqual(rig.rejections.count, 8)

        try await rig.stop()
        await call.hangUp()
        await rig.world.assertNothingLeftBehind("陌生人想挤掉握手中的手机之后")
    }

    /// 对照：不给判断的时候，陌生人连上 4 条不走，握到一半的手机就被挤出去了（最早来的那条被关）。
    func testWithoutAnAdmissionStrangersCrowdOutAPhoneThatIsStillShakingHands() async throws {
        let (atLastStep, goOn) = (OneShotSignal(), OneShotSignal())
        var manners = ScriptedCarPlayPhone.Manners()
        manners.beforeStep = { step in
            guard step == "pair-verify M4" else { return }
            atLastStep.fire()
            _ = await goOn.wait()
        }
        let rig = Rig(admission: nil)
        try await rig.ready()
        let phone = rig.phone(manners: manners)
        let placing = Outcome { try await rig.call(phone) }
        _ = await atLastStep.wait()

        var knocks: [any Transport] = []
        for _ in 0..<4 { knocks.append(try await rig.knock(7000)) }
        try await waitUntil("手机那条握到一半的控制连接被接收端关了") { !rig.isOpen(7000, 0) }
        goOn.fire()
        try await waitUntil("手机这一次打不通") { placing.isDone }
        XCTAssertNil(placing.value)
        XCTAssertEqual(rig.seen.value, [], "没有通话")

        for knock in knocks { await knock.close() }
        try await rig.stop()
        await phone.shutdown()
        await rig.world.assertNothingLeftBehind("对照：陌生人挤掉了握手中的手机之后")
    }

    // MARK: 配不上对

    /// 接收端一部手机也不认得，配对码是公开的默认值。陌生人拿着它来配对：连接当场被关，一步都没走成，
    /// 接收端谁也没记下。手机自己来，照常配对、验证、投屏。
    func testAStrangerWhoKnowsThePINCannotPair() async throws {
        let rig = Rig(knowsThePhone: false)
        try await rig.ready()
        var manners = ScriptedCarPlayPhone.Manners()
        manners.pairsWithPIN = "3939"

        let stranger = rig.phone(from: Self.strangerAddress, manners: manners)
        do {
            _ = try await rig.call(stranger)
            XCTFail("陌生人不该打得通")
        } catch {}
        XCTAssertEqual(stranger.pairings, 0, "配对一步都没走成")
        XCTAssertTrue(rig.source.pairedControllers.isEmpty, "接收端谁也没记下")
        XCTAssertTrue(rig.world.notes.notes(about: "carplay.receiver.pairing").isEmpty)
        XCTAssertTrue(rig.world.notes.notes(about: "carplay.receiver.request").isEmpty, "一个请求都没答过")
        XCTAssertEqual(rig.arrivals.value, 0)
        XCTAssertEqual(rig.rejections, [["port=control", "from=\(Self.strangerAddress)", "n=1"]])

        let phone = rig.phone(manners: manners)
        let call = try await rig.call(phone)
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "手机自己配对之后")
        XCTAssertEqual(phone.pairings, 1)
        XCTAssertEqual(
            rig.source.pairedControllers, [rig.identities.controllerID: rig.identities.controllerLTPK])

        try await rig.stop()
        await stranger.shutdown()
        await call.hangUp()
        await rig.world.assertNothingLeftBehind("陌生人拿着配对码来、被挡在门外之后")
    }

    // MARK: 来得再多

    /// 通话中，陌生人连控制口 300 次，别的口各十几次：一条不落都被关掉；数是全的，记的只有头 8 条和
    /// 每满 100 条的那一条；通话不受影响；喊停之后什么都不剩。
    func testAFloodOfStrangersIsNotedSparinglyAndTheCallGoesOn() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call(rig.phone())
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "接通之后")
        try await assertOneCallUp(rig, "接通之后")

        let closed = Locked(0)
        let flood = Outcome<Void> {
            await withTaskGroup(of: Void.self) { group in
                for (_, port) in Self.ports {
                    let times = port == 7000 ? 300 : 12
                    group.addTask {
                        for _ in 0..<times {
                            guard let knock = try? await rig.knock(port) else { continue }
                            for await _ in knock.incoming {}
                            closed.update { $0 += 1 }
                        }
                    }
                }
            }
        }
        // 限时等：陌生人的连接要是没人关，那几个任务会一直等下去——得在这里报出来，不能跟着挂住。
        do {
            try await waitUntil("陌生人的连接都被接收端关掉", timeoutSeconds: 60) { flood.isDone }
        } catch {
            XCTFail("336 条里只有 \(closed.value) 条被关掉")
            flood.cancel()
            throw error
        }
        XCTAssertEqual(closed.value, 336, "每一条都被接收端关掉了")

        let noted = rig.rejections
        XCTAssertEqual(
            noted.filter { $0[0] == "port=control" }.map { $0[2] },
            (1...8).map { "n=\($0)" } + ["n=100", "n=200", "n=300"])
        for name in ["media", "event", "audio"] {
            XCTAssertEqual(
                noted.filter { $0[0] == "port=\(name)" }.map { $0[2] }, (1...8).map { "n=\($0)" },
                "\(name) 口来了 12 条，记头 8 条")
        }
        try await assertPicture(rig, atLeast: rig.session.frames.count + 40, "这一阵过去之后")
        XCTAssertEqual(rig.seen.value.count, 3, "通话没受影响：\(rig.seen.value)")
        XCTAssertEqual(rig.arrivals.value, 1)

        try await rig.stop()
        await call.hangUp()
        await rig.world.assertNothingLeftBehind("陌生人连了三百多次之后")
    }

    /// 陌生人一条接一条地连着，这时喊停：限时返回，监听口都关了，每条连接都关过了，什么都不剩。
    func testStoppingWhileStrangersKeepKnockingLeavesNothingBehind() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call(rig.phone())
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "接通之后")
        // 通话、事件通道、画面三件事各自在自己的任务里报：画面已经在走不等于三件都报完了。等它们报完再喊停，
        // 最后才数得出「喊停没让接收端多报什么」。
        let seen = rig.seen
        try await waitUntil("通话、事件通道、画面都报了") { seen.value.count == 3 }

        let knocked = Locked(0)
        let knocking = (0..<3).map { worker in
            Outcome<Void> {
                // 监听口关了之后连不上（抛错），这一个就收工。
                while let knock = try? await rig.knock(Self.ports[worker % 3].1) {
                    knocked.update { $0 += 1 }
                    for await _ in knock.incoming {}
                }
            }
        }
        try await waitUntil("陌生人已经连了好一阵") { knocked.value >= 60 }

        try await rig.stop()
        try await waitUntil("监听口关了，陌生人连不上了") { knocking.allSatisfy(\.isDone) }
        await call.hangUp()
        await rig.world.assertNothingLeftBehind("陌生人连着的时候喊停之后")
        XCTAssertEqual(rig.seen.value.count, 3, "喊停不报事，陌生人也没让接收端报过什么：\(rig.seen.value)")
    }

    // MARK: 只收本机

    /// 「只收本机」每来一条连接现问一次本机地址：热点没开的时候手机那个地址不算本机，连不进；开了就连得进；
    /// 通话中地址没了（热点关了），已经接进来的连接不动，新来的不收。回环地址什么时候都收。
    func testOnlyThisDeviceFollowsTheAddressesTheDeviceHasRightNow() async throws {
        let addresses = VirtualLocalAddresses([])
        let rig = Rig(admission: PeerAdmissions.thisDevice(addresses))
        try await rig.ready()

        let early = try await rig.knock(7000, from: Self.phoneAddress)
        try await assertClosedByTheReceiver(early, "热点还没开，手机那个地址来的连接")
        XCTAssertEqual(rig.rejections, [["port=control", "from=\(Self.phoneAddress)", "n=1"]])

        addresses.set([LocalAddress(interfaceName: "bridge100", address: Self.phoneAddress, prefixLength: 28)]
        )
        let call = try await rig.call(rig.phone())
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "热点开了之后")
        try await assertOneCallUp(rig, "热点开了之后")
        let neighbour = try await rig.knock(7100)
        try await assertClosedByTheReceiver(neighbour, "连在热点上的另一台")

        addresses.set([])
        try await assertPicture(rig, atLeast: rig.session.frames.count + 40, "地址没了之后，已经接进来的照常")
        XCTAssertEqual(rig.seen.value.count, 3, "通话没动：\(rig.seen.value)")
        let late = try await rig.knock(7100, from: Self.phoneAddress)
        try await assertClosedByTheReceiver(late, "地址没了之后，那个地址新来的连接")
        XCTAssertTrue(rig.isOpen(7100, 0), "原来那条画面连接还开着")

        // 回环地址来的总是收：这一通顶掉上一通。
        let local = try await rig.call(rig.phone(from: "127.0.0.1"))
        let seen = rig.seen
        try await waitUntil("回环地址来的手机接通") { seen.value.contains(.callStarted(call: 2)) }
        XCTAssertEqual(rig.rejections.count, 3)

        try await rig.stop()
        await call.hangUp()
        await local.hangUp()
        await rig.world.assertNothingLeftBehind("本机地址变来变去之后")
    }
}
