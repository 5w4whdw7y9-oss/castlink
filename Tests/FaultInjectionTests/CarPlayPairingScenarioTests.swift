import CarPlayLoopback
import CastLinkCore
import Foundation
import XCTest

@testable import Simulation

/// 头一次来的手机：先配对、再验证、再投屏。
///
/// 别的 CarPlay 场景里，手机和接收端的公钥在搭台时就互相给了，手机一上来只做验证。真手机头一次来不是这样：
/// 它先用 PIN 配对（`pair-setup`），接收端在配对的最后一步才拿到它的长期公钥；紧接着的验证（`pair-verify`）
/// 要用这把公钥验签。接收端原先验证时查的是构造时给的那张不变的表，配对时学到的公钥进不去——头一次来的手机
/// 配对成功、验证必被拒，永远连不上。这里把这条路每一段都走一遍。
///
/// 本用例两头的配对与验证都是本仓库自己的实现，验证「接收端把配对和验证接上了」，
/// 并不替代与真机原始报文的逐字节比对。
final class CarPlayPairingScenarioTests: XCTestCase {
    private static let width = 1280
    private static let height = 720
    /// 接收端默认的配对 PIN。
    private static let pin = "3939"
    /// 握手每一步等应答的时限。配对里有几步是大数运算，调试构建下一步就要一秒上下，机器忙时更久；
    /// 这里要量的不是快慢，给得很宽。
    private static let stepNanos: UInt64 = 30_000_000_000

    private final class SavedPairings: @unchecked Sendable {
        private let lock = NSLock()
        private var table: [Data: Data] = [:]
        private var times = 0

        func save(_ controller: Data, _ key: Data) {
            lock.withLock {
                table[controller] = key
                times += 1
            }
        }

        var all: [Data: Data] { lock.withLock { table } }
        var count: Int { lock.withLock { times } }
    }

    /// 一台接收端（内容源 + 可摆布的车机那一头）。手机由用例自己造，好让同一部手机先后面对两台接收端。
    private struct Rig {
        let world: FaultWorld
        let identities: CarPlayIdentities
        let source: CarPlayLoopbackSource
        let sink = StagedSink()
        let log = SessionLog()
        let saved = SavedPairings()
        let run: Outcome<Void>

        /// - Parameter known: 接收端构造时就认得的手机；默认一部也不认得。
        init(
            world: FaultWorld = FaultWorld(seed: 1), identities: CarPlayIdentities = CarPlayIdentities(),
            known: [Data: Data] = [:]
        ) {
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK, knownControllers: known)
            let saved = self.saved
            source.observePairing { saved.save($0, $1) }
            let (sink, log, env) = (self.sink, self.log, world.env)
            let peer = sink.peer
            self.world = world
            self.identities = identities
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

        /// - Parameter pin: 手机配对用的 PIN；nil 是不配对、上来就验证的手机。
        func phone(pin: String? = CarPlayPairingScenarioTests.pin) -> ScriptedCarPlayPhone {
            var manners = ScriptedCarPlayPhone.Manners()
            manners.pairsWithPIN = pin
            return ScriptedCarPlayPhone(
                fabric: world.wire, identities: identities, stepNanos: CarPlayPairingScenarioTests.stepNanos,
                manners: manners)
        }

        func call(_ phone: ScriptedCarPlayPhone) async throws -> ScriptedCarPlayPhone.Call {
            try await phone.call(
                width: CarPlayPairingScenarioTests.width, height: CarPlayPairingScenarioTests.height)
        }

        /// 配对这件事接收端在诊断里记过什么：每条写成「名字=值」的一串。
        var pairingNotes: [[String]] {
            world.notes.notes(about: "carplay.receiver.pairing").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }
            }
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

    /// 这通电话出画面：发几帧，等车机那头收到，核对从关键帧开始、一帧不坏。
    private func assertCasts(
        _ rig: Rig, _ call: ScriptedCarPlayPhone.Call, _ what: String, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let session = rig.session
        let before = session.frames.count
        for _ in 0..<5 { try await call.sendFrame() }
        try await waitUntil("\(what)：画面到车机那头", file: file, line: line) {
            session.frames.count >= before + 5
        }
        let frames = session.frames
        XCTAssertTrue(
            frames.firstIsKeyframe && frames.isClean, "\(what)：\(frames.summary)", file: file, line: line)
    }

    // MARK: 头一次来

    /// 接收端一部手机也不认得；手机用 PIN 配对，紧接着在同一条连接上验证，然后投屏。
    func testAPhoneThatHasNeverBeenHerePairsThenVerifiesAndCasts() async throws {
        let rig = Rig()
        try await rig.ready()
        XCTAssertTrue(rig.source.pairedControllers.isEmpty, "开始时一部手机也不认得")
        let phone = rig.phone()

        let call = try await rig.call(phone)
        try await assertCasts(rig, call, "头一次来的手机")
        XCTAssertEqual(phone.pairings, 1)
        XCTAssertEqual(
            rig.source.pairedControllers, [rig.identities.controllerID: rig.identities.controllerLTPK],
            "接收端记下了这部手机的公钥")
        XCTAssertEqual(rig.saved.all, rig.source.pairedControllers, "也叫上层去存了")
        XCTAssertEqual(rig.saved.count, 1)

        // 诊断里只记「配上了」这一步，不带谁、不带公钥。
        XCTAssertEqual(rig.pairingNotes, [["step=paired"]])

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("头一次来的手机配对、验证、投屏之后")
        XCTAssertEqual(rig.log.events, ["connecting(0)", "connected", "streaming"])
    }

    /// 认得了也从头配对：真手机的日志里，同一部手机 22 秒之后第二次来，又从头配了一遍，而不是直接验证。
    /// 每一通都让它配，配完照常验证、投屏；公钥没变，所以认得的
    /// 手机表不变、不再叫上层去存，诊断里「配上了」也只有头一回那一笔。
    func testAKnownPhoneThatPairsFromScratchOnEveryCallStillCasts() async throws {
        let rig = Rig()
        try await rig.ready()
        var manners = ScriptedCarPlayPhone.Manners()
        manners.pairsWithPIN = Self.pin
        manners.pairsEveryTime = true
        let phone = ScriptedCarPlayPhone(
            fabric: rig.world.wire, identities: rig.identities, stepNanos: Self.stepNanos, manners: manners)

        for round in 1...3 {
            let call = try await rig.call(phone)
            try await assertCasts(rig, call, "第 \(round) 通")
            await call.hangUp()
        }
        XCTAssertEqual(phone.pairings, 3, "每一通都从头配了一遍")
        XCTAssertEqual(
            rig.source.pairedControllers, [rig.identities.controllerID: rig.identities.controllerLTPK],
            "还是这一部、这一把公钥")
        XCTAssertEqual(rig.saved.count, 1, "公钥没变：只叫上层存过头一回")
        XCTAssertEqual(rig.pairingNotes, [["step=paired"]], "「配上了」只记头一回")
        // 控制口的流水账里，每一条连接都是配对三步、验证两步打头。
        let opening = rig.world.notes.notes(about: "carplay.receiver.request").reduce(
            into: [String: [String]]()
        ) {
            byConnection, note in
            byConnection[note["conn"] ?? "?", default: []].append(note["path"] ?? "?")
        }
        XCTAssertEqual(opening.count, 3, "三通，三条控制连接")
        for (connection, paths) in opening {
            XCTAssertEqual(
                Array(paths.prefix(5)),
                ["/pair-setup", "/pair-setup", "/pair-setup", "/pair-verify", "/pair-verify"],
                "连接 \(connection)")
        }

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("认得了又每次从头配对的手机")
    }

    /// 配过一次之后，手机再来只做验证：接收端还认得它，不用再配，也不再叫上层去存。
    func testAPairedPhoneComesBackAndOnlyVerifies() async throws {
        let rig = Rig()
        try await rig.ready()
        let phone = rig.phone()

        let first = try await rig.call(phone)
        try await assertCasts(rig, first, "头一通")
        await first.hangUp()

        for round in 2...4 {
            let again = try await rig.call(phone)
            try await assertCasts(rig, again, "第 \(round) 通")
            await again.hangUp()
        }
        XCTAssertEqual(phone.pairings, 1, "只配过一次")
        XCTAssertEqual(rig.saved.count, 1, "只叫上层存过一次")
        XCTAssertEqual(rig.pairingNotes.count, 1)

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("配过对的手机来回几次之后")
    }

    /// 配对刚走完连接就断了（还没来得及验证）；手机再来时它那头已经记着配过对，上来就验证——
    /// 接收端也得记着：配对和验证不在同一条连接上。
    func testPairingOnOneConnectionAndVerifyingOnTheNext() async throws {
        let rig = Rig()
        try await rig.ready()
        let reached = OneShotSignal()
        let goOn = OneShotSignal()
        let paused = Locked(false)
        var manners = ScriptedCarPlayPhone.Manners()
        manners.pairsWithPIN = Self.pin
        manners.beforeStep = { step in
            // 头一通停在「配对走完、验证还没发」这一下。
            guard step == "pair-verify M2" else { return }
            let first = paused.update { was -> Bool in
                defer { was = true }
                return !was
            }
            guard first else { return }
            reached.fire()
            _ = await goOn.wait()
        }
        let phone = ScriptedCarPlayPhone(
            fabric: rig.world.wire, identities: rig.identities, stepNanos: Self.stepNanos, manners: manners)

        let first = Outcome { try await rig.call(phone) }
        _ = await reached.wait()
        XCTAssertEqual(phone.pairings, 1, "配对走完了")
        XCTAssertEqual(rig.source.pairedControllers.count, 1, "接收端这时已经记下它")
        // 连接在这一下断掉。
        await phone.calls[0].hangUp()
        goOn.fire()
        try await waitUntil("断了的那一通有结论", timeoutSeconds: 60) { first.isDone }
        XCTAssertNotNil(first.error, "连接断了，这一通打不通")

        let second = try await rig.call(phone)
        try await assertCasts(rig, second, "换了一条连接来验证")
        XCTAssertEqual(phone.pairings, 1, "没有再配一次")
        XCTAssertEqual(rig.saved.count, 1)

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("配对和验证不在同一条连接上")
    }

    /// 配对的最后一步，接收端已经记下手机、应答却没送到（连接断了）：手机那头没配成，重新来配一次。
    /// 接收端认得的还是这一部，不重复叫上层去存。
    func testPairingAgainAfterTheLastReplyWasLostIsAccepted() async throws {
        let rig = Rig()
        try await rig.ready()
        let phone = rig.phone()
        // 接收端在控制连接上的第三次发送就是配对最后一步的应答：发之前把连接断掉。
        rig.world.faults.inject(
            .cut(.reset, .beforeSend(2)), on: .accepted("carplay-receiver:7000", ordinal: 0))

        let lost = Outcome { try await rig.call(phone) }
        try await waitUntil("最后一步应答丢了的那一通有结论", timeoutSeconds: 90) { lost.isDone }
        XCTAssertNotNil(lost.error)
        XCTAssertEqual(phone.pairings, 0, "手机那头没配成")
        XCTAssertEqual(rig.source.pairedControllers.count, 1, "接收端这头已经记下了")
        XCTAssertEqual(rig.saved.count, 1)

        rig.world.faults.clearFaults()
        let again = try await rig.call(phone)
        try await assertCasts(rig, again, "重新配一次")
        XCTAssertEqual(phone.pairings, 1)
        XCTAssertEqual(rig.source.pairedControllers.count, 1)
        XCTAssertEqual(rig.saved.count, 1, "同一部手机、同一把公钥，不重复叫上层存")
        XCTAssertEqual(rig.pairingNotes.count, 1)

        await phone.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("配对最后一步应答丢了再来")
    }

    // MARK: 不该放进来的

    /// PIN 不对：配对被拒，接收端什么都没记下；投屏不因此结束，PIN 对的手机照样配得上。
    func testAWrongPINIsRefusedAndNothingIsRemembered() async throws {
        let rig = Rig()
        try await rig.ready()
        let wrong = rig.phone(pin: "0000")

        do {
            _ = try await rig.call(wrong)
            XCTFail("PIN 不对的手机不该打得通")
        } catch let error as ProtocolError {
            guard case .authenticationFailed(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("pair-setup M4"), "应在配对的第二步被拒：\(why)")
        }
        XCTAssertEqual(wrong.pairings, 0)
        XCTAssertTrue(rig.source.pairedControllers.isEmpty, "被拒的手机不该被记下")
        XCTAssertEqual(rig.saved.count, 0)
        XCTAssertTrue(rig.pairingNotes.isEmpty)
        XCTAssertFalse(rig.run.isDone, "一部被拒的手机不该让投屏结束")
        // 诊断里看得出配对停在哪一步：第二步没过。
        XCTAssertEqual(
            rig.world.notes.notes(about: "carplay.receiver.request").map {
                "\($0["path"] ?? "?") \($0["status"] ?? "?") \($0["next"] ?? "-")"
            }, ["/pair-setup 200 expectM3", "/pair-setup 200 failed"])
        await wrong.shutdown()

        let right = rig.phone()
        let call = try await rig.call(right)
        try await assertCasts(rig, call, "PIN 对的手机")

        await right.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("PIN 不对的手机被拒之后")
    }

    /// 没配过对、上来就验证的手机：验证被拒（接收端不认得它）。它退回去配对之后就认得了。
    func testAStrangerThatSkipsPairingIsRefusedUntilItPairs() async throws {
        let rig = Rig()
        try await rig.ready()
        let stranger = rig.phone(pin: nil)

        do {
            _ = try await rig.call(stranger)
            XCTFail("没配过对的手机不该验证得过")
        } catch let error as ProtocolError {
            guard case .authenticationFailed(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("pair-verify"), "应在验证时被拒：\(why)")
        }
        XCTAssertTrue(rig.source.pairedControllers.isEmpty)
        XCTAssertEqual(rig.session.frames.count, 0, "没验证过的连接一帧也送不进来")
        XCTAssertFalse(rig.run.isDone)
        await stranger.shutdown()

        let paired = rig.phone()
        let call = try await rig.call(paired)
        try await assertCasts(rig, call, "配对之后")

        await paired.shutdown()
        try await rig.stop()
        await rig.world.assertNothingLeftBehind("陌生手机被拒、配对后再来")
    }

    /// 手机那头记着配过对，接收端这头却不认得它了（重装过、换了一台）：验证被拒。手机就在这条连接上重新配对、
    /// 再验证一次——不用断开重连，这一通照样接通。
    func testAPhoneWhoseVerificationIsRefusedPairsAgainOnTheSameConnection() async throws {
        let world = FaultWorld(seed: 1)
        let identities = CarPlayIdentities()
        var manners = ScriptedCarPlayPhone.Manners()
        manners.pairsWithPIN = Self.pin
        manners.pairsAgainWhenVerificationIsRefused = true
        let phone = ScriptedCarPlayPhone(
            fabric: world.wire, identities: identities, stepNanos: Self.stepNanos, manners: manners)

        // 先和头一台接收端配上对。
        let first = Rig(world: world, identities: identities)
        try await first.ready()
        let firstCall = try await first.call(phone)
        try await assertCasts(first, firstCall, "头一台接收端")
        XCTAssertEqual(phone.pairings, 1)
        await firstCall.hangUp()
        try await first.stop()

        // 换了一台不认得它的：手机上来先验证，被拒，接着配对，再验证，接通。
        let fresh = Rig(world: world, identities: identities)
        try await fresh.ready()
        let before = world.notes.notes(about: "carplay.receiver.request").count
        let call = try await fresh.call(phone)
        try await assertCasts(fresh, call, "验证被拒之后重新配对")
        XCTAssertEqual(phone.pairings, 2, "重新配了一次")
        XCTAssertEqual(fresh.saved.count, 1, "新的这台记下了它")

        // 都在一条连接上：先验证（被拒），配对三步，再验证两步，然后才是别的。
        let requests = world.notes.notes(about: "carplay.receiver.request").dropFirst(before)
        XCTAssertEqual(Set(requests.map { $0["conn"] }).count, 1, "没有断开重连")
        XCTAssertEqual(
            requests.prefix(7).map { "\($0["path"] ?? "?") \($0["next"] ?? "-")" },
            [
                "/pair-verify expectM3", "/pair-verify failed", "/pair-setup expectM3",
                "/pair-setup expectM5",
                "/pair-setup completed", "/pair-verify expectM3", "/pair-verify completed",
            ])

        await phone.shutdown()
        try await fresh.stop()
        await world.assertNothingLeftBehind("验证被拒之后在同一条连接上重新配对")
    }

    // MARK: 存下来、下次还认得

    /// 配上的手机只记在这一个接收端对象里。上层把它存下来、下次构造时交回去，新的接收端就认得这部手机，
    /// 手机不用再配；不交回去，新的接收端不认得它。
    func testWhatWasPairedIsRecognisedByTheNextReceiverOnlyIfTheAppHandsItBack() async throws {
        let world = FaultWorld(seed: 1)
        let identities = CarPlayIdentities()
        let first = Rig(world: world, identities: identities)
        try await first.ready()
        let phone = first.phone()
        let call = try await first.call(phone)
        try await assertCasts(first, call, "头一台接收端")
        let saved = first.saved.all
        XCTAssertEqual(saved.count, 1)
        await call.hangUp()
        try await first.stop()

        // 应用重启：新的接收端，没人把存下来的交给它——它不认得这部手机（手机那头还记着，上来就验证）。
        let forgetful = Rig(world: world, identities: identities)
        try await forgetful.ready()
        do {
            _ = try await forgetful.call(phone)
            XCTFail("没交回配对表的接收端不该认得这部手机")
        } catch let error as ProtocolError {
            guard case .authenticationFailed = error else { return XCTFail("\(error)") }
        }
        try await forgetful.stop()

        // 交回去的：认得，手机不用再配。
        let restored = Rig(world: world, identities: identities, known: saved)
        try await restored.ready()
        let again = try await restored.call(phone)
        try await assertCasts(restored, again, "重启后的接收端")
        XCTAssertEqual(phone.pairings, 1, "手机始终只配过一次")
        XCTAssertEqual(restored.saved.count, 0, "认得的手机来验证，不算新配上的")

        await phone.shutdown()
        try await restored.stop()
        await world.assertNothingLeftBehind("重启后拿存下来的配对表认手机")
    }
}
