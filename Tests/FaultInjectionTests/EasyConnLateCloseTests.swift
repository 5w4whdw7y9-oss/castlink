import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 会话收尾时连接什么时候关（`HeldConnections`）。
///
/// 建好了的会话，是自己判了失败、或者连通性监听正报着断的时候收尾的，四条连接先不关、也不往上面写；下一次
/// 邀请的连接连上了，关业务口的两条和控制口（车机收到业务口的关闭就放手），新会话建好了再关视频口；一直
/// 没有下一次，到时限全部关掉。别的时候（用户停了、趁网还在先收场、握手途中就散了）当场关。
///
/// 直接用宿（不经控制器），车机按真接收端实测的规矩放手（`VirtualEasyConnCar.PartialDropTimes`）。
/// 时间走虚拟时钟。
final class EasyConnLateCloseTests: XCTestCase {
    override func setUp() {
        super.setUp()
        QuietPoint.shared.install()
    }

    override func tearDown() {
        QuietPoint.shared.remove()
        super.tearDown()
    }

    private final class Rig: @unchecked Sendable {
        let clock = VirtualClock()
        let faults: FaultInjectingFabric
        let link = VirtualConnectivityMonitor()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let sink: EasyConnReverseSink
        let env: RuntimeEnv
        let peer: DiscoveredPeer

        /// - Parameters:
        ///   - carSilence: 车机在视频口上等不到应答多久就自己认定会话没了；nil 是永远等下去。
        ///   - doorShutWhileBusy: 车机占着会话的时候邀请口不听、连它被拒（实车上较新的车机应用那样）；默认是
        ///     测试台上较旧的那一版那样连得上、只应答不执行。
        ///   - whyNotConnected: 手机这头的网络说不说得出「没连上是因为什么」、说的是哪一种（真的套接字说得出；
        ///     内存网络说不出，是 nil）。
        init(
            sink: EasyConnReverseSink = EasyConnReverseSink(), carSilence: TimeSpan? = nil,
            doorShutWhileBusy: Bool = false, whyNotConnected: TransportConnectFailure.Reason? = nil
        ) {
            self.sink = sink
            let wire = InMemoryFabric(clock: clock)
            let faults = FaultInjectingFabric(wire, clock: clock, seed: 1)
            self.faults = faults
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, videoSilenceTimeout: carSilence,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                partialDropTimes: .measured, refusesInvitesWhileInSession: doorShutWhileBusy)
            // 车机的定时器走不计数的那一种（`FixtureClock`）：读数还是这只钟、照样跟着拨钟到点，但不混进
            // 「手机这头在钟上留了什么」的读数里。原来混着数：手机把连接关掉之后，车机什么时候发现、把它
            // 自己收尾的那 0.1 秒挂上钟，和用例看钟的先后不定——挤着跑 900 遍里 125 遍是它先挂上，
            // 「钟上没有留下定时器」就红了（全量检查里撞到过一次）。
            car.start(
                env: RuntimeEnv(
                    clock: FixtureClock(clock), random: DeterministicRandom(seed: 2), fabric: wire))
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 1),
                fabric: whyNotConnected.map { SaysWhyNotConnected(faults, reason: $0) } ?? faults,
                connectivity: link, notes: notes)
            peer = DiscoveredPeer(id: "car:10930", name: "车机", sinkID: sink.id)
        }

        var nowSeconds: Double { Double(clock.now().nanos) / 1e9 }

        /// 等各方把手上的事做完。数不了任务片段的时候（`QuietPoint` 没装上，比如不在 Linux 上）就等一小会儿。
        func settle() async {
            if await QuietPoint.shared.reached() { return }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }

        /// 第 `session` 次会话里车机连回来的四条连接（手机这头）。
        func links(ofSession session: Int) throws -> (
            c2p: FaultyLink, p2c: FaultyLink, control: FaultyLink, video: FaultyLink
        ) {
            func link(_ port: Int, _ ordinal: Int) throws -> FaultyLink {
                try XCTUnwrap(
                    faults.links(.accepted("phone:\(port)", ordinal: ordinal)).first,
                    "第 \(session) 次会话在 \(port) 上的第 \(ordinal) 条连接")
            }
            return (
                try link(10922, 2 * session), try link(10922, 2 * session + 1), try link(10711, session),
                try link(10710, session)
            )
        }

        /// 钟不动地连上（第一次连接里没有要等钟的地方）。
        func connect() async throws -> any SinkSession {
            try await sink.connect(to: peer, env: env)
        }

        /// 一步 50 毫秒地拨钟，直到连上（再连的时候有冷却、车机收尾、重发邀请，都要等钟）。
        /// - Parameter other: 不用台子里的那只宿、换一只来连（「进程重开了」：冷却、留着的连接都不记得）。
        func connectSteppingTheClock(
            using other: EasyConnReverseSink? = nil, file: StaticString = #filePath, line: UInt = #line
        ) async throws -> any SinkSession {
            let (sink, peer, env) = (other ?? self.sink, self.peer, self.env)
            let done = Flag()
            let connecting = Task { () throws -> any SinkSession in
                defer { done.set() }
                return try await sink.connect(to: peer, env: env)
            }
            var steps = 0
            while !done.isSet, steps < 400 {
                await settle()
                if done.isSet { break }
                clock.advance(by: .milliseconds(50))
                steps += 1
            }
            XCTAssertTrue(done.isSet, "20 秒（虚拟）还没有结论", file: file, line: line)
            return try await connecting.value
        }

        /// 让这条会话自己判失败：手机问、车机答的那条业务口被本机系统废掉（车机不知情）。
        func fail(_ session: any SinkSession, bySilentlyLosing link: FaultyLink) async {
            await link.cut(.lostLocally)
            await session.closed()
        }

        /// 照编排器的样子收尾：在一个已经取消的任务里调。各方把手上的事做完了还没返回，才把钟拨一小步（收尾里
        /// 有等钟的地方：写不动的那几下有 0.1 秒的宽限）。返回一共拨了多少秒。一共最多拨 6 秒（比那条挂着的
        /// 请求的 5 秒时限多一截）：收尾要是去等那条请求挂满，这里返回的就是 5 秒多，核「不到 2 秒」的那一句红。
        func tearDownSteppingTheClock(
            _ session: any SinkSession, file: StaticString = #filePath, line: UInt = #line
        ) async throws -> Double {
            let tearingDown = Task { await session.teardown() }
            tearingDown.cancel()
            let finished = Flag()
            Task {
                await tearingDown.value
                finished.set()
            }
            let startedAt = nowSeconds
            let steps = clock.steps(of: .milliseconds(100), upTo: .seconds(6))
            try await waitUntil("收尾返回了", file: file, line: line) {
                await self.settle()
                if finished.isSet { return true }
                steps.next()
                return false
            }
            return nowSeconds - startedAt
        }

        /// 照编排器的样子一次一次地连：被拒了就把钟拨一小步再连，直到连上。返回连上的会话和被拒了几次。
        func connectRetryingWhileRefused(
            file: StaticString = #filePath, line: UInt = #line
        ) async throws -> (session: any SinkSession, refusals: Int) {
            var refusals = 0
            while true {
                do {
                    return (try await connectSteppingTheClock(file: file, line: line), refusals)
                } catch TransportError.refused {
                    refusals += 1
                    guard refusals < 300 else { throw TransportError.refused }
                    await settle()
                    clock.advance(by: .milliseconds(100))
                }
            }
        }

        func held() -> [[String: String]] {
            notes.notes(about: "easyconn.held").map { ["n": $0["n"] ?? "", "why": $0["why"] ?? ""] }
        }

        func closed() -> [[String: String]] {
            notes.notes(about: "easyconn.held.closed").map { ["n": $0["n"] ?? "", "by": $0["by"] ?? ""] }
        }

        /// 留下的那一刻记的「哪几条口的读循环已经自己到头了」（`easyconn.held` 的 `ended=`），一次留一项。
        func endedWhenHeld() -> [String] {
            notes.notes(about: "easyconn.held").map { $0["ended"] ?? "没有这一项" }
        }

        func finish() async {
            for link in faults.links() { await link.releasePeer() }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// 说得出「上一次没连上是因为什么」的那一层：里层连不上（那个端点没人听）的，照给的原因记下来。真的套接字
    /// 说得出（`refused` 是对面明确拒了，`unreachable` 是到不了……），内存网络说不出，所以用例里垫这一层。
    private final class SaysWhyNotConnected: TransportFabric, @unchecked Sendable {
        private let inner: any TransportFabric
        private let reason: TransportConnectFailure.Reason
        private let ledger = TransportConnectFailureLedger()

        init(_ inner: any TransportFabric, reason: TransportConnectFailure.Reason) {
            self.inner = inner
            self.reason = reason
        }

        func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
            try await connect(to: endpoint, route: .any)
        }

        func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
            do {
                let transport = try await inner.connect(to: endpoint, route: route)
                ledger.connected(endpoint)
                return transport
            } catch TransportError.refused {
                ledger.failed(endpoint, TransportConnectFailure(reason: reason))
                throw TransportError.refused
            }
        }

        func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
            try inner.listen(on: endpoint)
        }

        func lastConnectFailure(to endpoint: TransportEndpoint) -> TransportConnectFailure? {
            ledger.last(endpoint)
        }
    }

    /// 判了失败的会话收尾：四条连接都不关，车机那头会话还在；再连的时候，邀请的连接连上了才关业务口和
    /// 控制口，车机收到车机问手机答的那一条和控制口的关闭、1.3 秒后放手，新会话随后建起来，视频口这时才关。
    func testAFailedSessionKeepsItsConnectionsUntilTheNextInviteConnects() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        await rig.fail(session, bySilentlyLosing: old.p2c)
        await session.teardown()

        let all = [old.c2p, old.p2c, old.control, old.video]
        XCTAssertEqual(all.map(\.summary.closedByOwner), [false, false, false, false], "收尾时一条都不关")
        XCTAssertEqual(rig.held(), [["n": "4", "why": "failed"]])
        XCTAssertEqual(rig.closed(), [])
        let stillConnected = await rig.car.mirror.c2pEnded
        XCTAssertFalse(stillConnected, "车机那头什么都没收到")

        let startedAt = rig.nowSeconds
        let next = try await rig.connectSteppingTheClock()
        let took = rig.nowSeconds - startedAt
        XCTAssertEqual(all.map(\.summary.closedByOwner), [true, true, true, true], "新会话建好之后都关了")
        XCTAssertEqual(rig.closed(), [["n": "3", "by": "invite"], ["n": "1", "by": "connected"]])
        // 冷却 0.2 秒 → 关业务口和控制口 → 车机 1.3 秒后放手 → 下一次重发的邀请（每 0.5 秒）它才执行。
        XCTAssertGreaterThan(took, 1.3, "前提：车机是收到关闭之后才放手的")
        XCTAssertLessThan(took, 3.5, "不该等车机自己的 10 秒")
        let ignored = await rig.car.mirror.invitesIgnored
        XCTAssertGreaterThanOrEqual(ignored, 1, "前提：车机放手之前到的邀请只应答、不执行")

        await next.teardown()
        await rig.finish()
        // 连接对象这条用例自己还拿着（上面要读它们的账），不算在内。
        let faults = rig.faults
        try await waitUntil("收尾后什么都不剩：\(faults.census)；\(faults.leftovers().joined(separator: "；"))") {
            var census = faults.census
            census.retainedLinks = 0
            return census.isQuiet
        }
    }

    // MARK: - 留下的那一刻，哪几条已经没了
    //
    // 「投着时 Wi‑Fi 掉一下」之后要答「挺过来的是哪几条连接」。系统废掉哪几条不一定
    // （真机上有一回四条废了两条），留着的时候又不读不写，事后只有凭留下那一刻的这一项分：`easyconn.held`
    // 的 `ended=` 列的是收尾之前读循环就自己到头的口，没列的那时还开着。

    /// 只废了一条：列的就是让会话判失败的那一条。
    func testTheHeldRecordNamesTheOneConnectionThatEnded() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        await rig.fail(session, bySilentlyLosing: try rig.links(ofSession: 0).p2c)
        await session.teardown()
        XCTAssertEqual(rig.endedWhenHeld(), ["p2c"])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.lastheard").map { $0["ended"] }, ["p2c"])
        await rig.finish()
    }

    /// 视频口先没（会话在等它连回来，还没判失败），再没一条业务口（判了失败），判了失败之后控制口也没了：三条都
    /// 列上，照口的次序、不照先后；还开着的那一条（车机问手机答的业务口）不在里面。
    func testTheHeldRecordNamesEveryConnectionThatEndedBeforeAndAfterTheFailure() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        await old.video.cut(.lostLocally)
        try await waitUntil("视频口的断开处理完了") { !rig.notes.notes(about: "easyconn.mirror.closed").isEmpty }
        await rig.fail(session, bySilentlyLosing: old.p2c)
        await old.control.cut(.lostLocally)
        await rig.settle()
        await session.teardown()
        XCTAssertEqual(rig.endedWhenHeld(), ["p2c+control+video"])
        XCTAssertEqual(rig.held(), [["n": "4", "why": "failed"]], "留还是四条一起留，不分哪条还活着")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.lastheard").map { $0["ended"] }, ["p2c"], "判失败凭的是这一条")
        await rig.finish()
    }

    /// 四条一起没（Wi‑Fi 整个掉了）：四条都列上。
    func testTheHeldRecordNamesAllFourWhenTheyAllEnded() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        for link in [old.c2p, old.p2c, old.control, old.video] { await link.cut(.lostLocally) }
        await session.closed()
        await rig.settle()
        await session.teardown()
        XCTAssertEqual(rig.endedWhenHeld(), ["c2p+p2c+control+video"])
        await rig.finish()
    }

    /// 监听报着断收的尾、哪一条都还没读到头：写 `-`。
    func testTheHeldRecordSaysNoneEndedWhenTheSessionWasTornDownOnALinkReport() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        rig.link.set(.down)
        await session.teardown()
        XCTAssertEqual(rig.endedWhenHeld(), ["-"])
        await rig.finish()
    }

    /// 车机把画面那两条口关了又连回来（它切走一下），之后才掉的线：旧的那两条读到头不算在这一次头上，
    /// 新连上的两条还开着。
    func testConnectionsTheCarReplacedAreNotNamedAsEnded() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        await rig.car.reopenMirror()
        try await waitUntil("画面那两条口连回来了") {
            await rig.settle()
            return !rig.notes.notes(about: "easyconn.mirror.reopened").isEmpty
        }
        await rig.fail(session, bySilentlyLosing: try rig.links(ofSession: 0).p2c)
        await session.teardown()
        XCTAssertEqual(rig.endedWhenHeld(), ["p2c"])
        await rig.finish()
    }

    // MARK: - 车机占着旧会话时邀请口拒连（实车上较新的车机应用）
    //
    // 实测场景：Wi‑Fi 短暂断开恢复后，旧会话已判失败、四条连接尚未关闭；随后重试邀请持续被
    // 车机明确拒连（`system=refused code=61`）。「邀请口连上了才关留着的」等不到，留满 10.1 秒才关，关完 1.3 秒
    // 车机才接新邀请——断线拉长到十余秒。被拒说明包到了车机又回来：网是通的，那一下就可以关。

    func testWhenTheCarRefusesTheInviteWhatIsHeldIsClosedThenAndTheCarIsBackSoon() async throws {
        let rig = Rig(doorShutWhileBusy: true, whyNotConnected: .refused)
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        await rig.fail(session, bySilentlyLosing: old.p2c)
        await session.teardown()
        XCTAssertEqual(rig.held(), [["n": "4", "why": "failed"]])

        let startedAt = rig.nowSeconds
        do {
            let next = try await rig.connectSteppingTheClock()
            await next.teardown()
            XCTFail("前提：车机占着旧会话，邀请口连它被拒")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
        XCTAssertEqual(rig.closed(), [["n": "3", "by": "refused"]], "被拒的那一下就关业务口和控制口")
        XCTAssertEqual(
            [old.c2p, old.p2c, old.control, old.video].map(\.summary.closedByOwner),
            [true, true, true, false],
            "视频口照旧留到新会话建好")

        let (next, refusals) = try await rig.connectRetryingWhileRefused()
        let took = rig.nowSeconds - startedAt
        XCTAssertGreaterThanOrEqual(refusals, 1, "前提：车机放手之前接着连还是被拒")
        XCTAssertGreaterThan(took, 1.3, "前提：车机是收到关闭之后 1.3 秒才放手、才重新听邀请的")
        XCTAssertLessThan(took, 3.5, "不该等满留着的那 10 秒")
        XCTAssertEqual(rig.closed(), [["n": "3", "by": "refused"], ["n": "1", "by": "connected"]])

        await next.teardown()
        await rig.finish()
    }

    /// 到不了车机（没有路由、主机不在）不是「拒了」：网没通，这时候关，结束通知到不了车机。照旧留着。
    func testAnInviteThatCannotReachTheCarClosesNothingThatIsHeld() async throws {
        let rig = Rig(doorShutWhileBusy: true, whyNotConnected: .unreachable)
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        await rig.fail(session, bySilentlyLosing: old.p2c)
        await session.teardown()

        do {
            let next = try await rig.connectSteppingTheClock()
            await next.teardown()
            XCTFail("前提：邀请口连不上")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused, "到不了在传输层的错误里也归在这一种")
        }
        XCTAssertEqual(rig.closed(), [], "一条都不关")
        XCTAssertEqual(
            [old.c2p, old.p2c, old.control, old.video].map(\.summary.closedByOwner),
            [false, false, false, false])

        // 一直连不上：到时限照旧全部关掉。
        rig.clock.advance(by: EasyConnReverseSink.defaultLateCloseLimit)
        try await waitUntil("留着的到时限关了") { !rig.closed().isEmpty }
        XCTAssertEqual(rig.closed(), [["n": "4", "by": "limit"]])
        await rig.finish()
    }

    /// 网络说不出原因的（内存网络；包装层没把原因转上来的）：分不出是拒了还是到不了，照旧留着。
    func testWithoutAReasonFromTheNetworkARefusedInviteClosesNothingThatIsHeld() async throws {
        let rig = Rig(doorShutWhileBusy: true)
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        await rig.fail(session, bySilentlyLosing: old.p2c)
        await session.teardown()

        do {
            let next = try await rig.connectSteppingTheClock()
            await next.teardown()
            XCTFail("前提：邀请口连不上")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
        XCTAssertEqual(rig.closed(), [])
        XCTAssertEqual(
            [old.c2p, old.p2c, old.control, old.video].map(\.summary.closedByOwner),
            [false, false, false, false])
        await rig.finish()
    }

    /// 用户停的（会话没判失败、监听没报断）：照旧当场关四条，什么都不留；声明过的声音先告诉车机停。
    func testAHealthySessionIsClosedAtOnce() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        try await session.send(.audio(Self.sound()))
        try await waitUntil("车机收到了声音的声明") { await rig.car.mirror.audioStarts == 1 }
        await session.teardown()

        XCTAssertEqual(
            [old.c2p, old.p2c, old.control, old.video].map(\.summary.closedByOwner), [true, true, true, true])
        XCTAssertEqual(rig.held(), [])
        try await waitUntil("车机收到了停止") { await rig.car.mirror.audioStops == 1 }
        await rig.finish()
    }

    /// 监听正报着断的时候收尾（编排器看到报断就收）：留着，而且不往业务口上写——断着的时候去写，系统会把
    /// 那条连接废掉。之后一直没有再连：到时限全部关掉。
    func testTearingDownWhileTheLinkIsReportedDownHoldsAndWritesNothing() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        let all = [old.c2p, old.p2c, old.control, old.video]
        try await session.send(.audio(Self.sound()))
        try await waitUntil("车机收到了声音的声明") { await rig.car.mirror.audioStarts == 1 }
        await rig.settle()
        let sentBefore = [old.c2p, old.p2c].map(\.summary.sends)

        rig.link.set(.down)
        await session.teardown()
        await rig.settle()
        XCTAssertEqual(all.map(\.summary.closedByOwner), [false, false, false, false])
        XCTAssertEqual(rig.held(), [["n": "4", "why": "linkDown"]])
        XCTAssertEqual([old.c2p, old.p2c].map(\.summary.sends), sentBefore, "收尾时没往业务口上写")
        let stops = await rig.car.mirror.audioStops
        XCTAssertEqual(stops, 0, "停声音的那一句没发")

        rig.clock.advance(by: .milliseconds(9950))
        await rig.settle()
        XCTAssertEqual(all.map(\.summary.closedByOwner), [false, false, false, false], "还没到时限")
        rig.clock.advance(by: .milliseconds(50))
        // 关和记是先后两步（先关、后记那一笔）：等到「都关了」不等于那一笔已经记上，两样一起等。
        try await waitUntil("到时限全部关掉，并且记了一笔") {
            all.allSatisfy(\.summary.closedByOwner) && !rig.closed().isEmpty
        }
        XCTAssertEqual(rig.closed(), [["n": "4", "by": "limit"]])
        await rig.finish()
    }

    /// 收尾可以重复调：头一遍把连接留下了，再调一遍（这时监听已经说通了）不会把它们关掉，也不往上面写。
    func testTearingDownAgainDoesNotCloseOrWriteToWhatIsHeld() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        let all = [old.c2p, old.p2c, old.control, old.video]
        try await session.send(.audio(Self.sound()))
        try await waitUntil("车机收到了声音的声明") { await rig.car.mirror.audioStarts == 1 }
        await rig.settle()
        let sentBefore = [old.c2p, old.p2c].map(\.summary.sends)

        rig.link.set(.down)
        await session.teardown()
        rig.link.set(.up)
        await session.teardown()
        await rig.settle()
        XCTAssertEqual(all.map(\.summary.closedByOwner), [false, false, false, false], "第二遍收尾没有去关留着的")
        XCTAssertEqual(rig.held(), [["n": "4", "why": "linkDown"]], "只留了一次")
        XCTAssertEqual([old.c2p, old.p2c].map(\.summary.sends), sentBefore, "两遍都没往业务口上写")
        let stops = await rig.car.mirror.audioStops
        XCTAssertEqual(stops, 0)

        rig.clock.advance(by: .seconds(10))
        try await waitUntil("到时限全部关掉") { all.allSatisfy(\.summary.closedByOwner) }
        await rig.finish()
    }

    /// 关掉这个办法（`lateCloseLimit: nil`）：判了失败的会话也当场关，和以前一样。
    func testWithoutALimitAFailedSessionIsClosedAtOnce() async throws {
        let rig = Rig(sink: EasyConnReverseSink(lateCloseLimit: nil))
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        await rig.fail(session, bySilentlyLosing: old.p2c)
        await session.teardown()
        XCTAssertEqual(
            [old.c2p, old.p2c, old.control, old.video].map(\.summary.closedByOwner), [true, true, true, true])
        XCTAssertEqual(rig.held(), [])
        await rig.finish()
    }

    /// 握手途中就散了的会话（车机连回来的控制口一建好就断了）：不算建好，收尾时当场关，不留。
    func testASessionThatFellApartDuringTheHandshakeIsNotHeld() async throws {
        let rig = Rig()
        rig.faults.inject(.cut(.reset, .immediately), on: .accepted("phone:10711", ordinal: 0))
        // 握手里等的是钟：一步步拨，等它自己到时限或者发现断了。
        do {
            let session = try await rig.connectSteppingTheClock()
            await session.teardown()
            XCTFail("前提：握手应当失败")
        } catch {}
        XCTAssertEqual(rig.held(), [], "握手没走完的不留")
        let business = rig.faults.links(.accepted("phone:10922"))
        XCTAssertEqual(business.count, 2, "前提：两条业务口都连回来过")
        let faults = rig.faults
        try await waitUntil("已经连回来的几条当场关掉：\(faults.summary())") {
            faults.links().allSatisfy(\.summary.closedByOwner)
        }
        XCTAssertEqual(rig.clock.pendingDelays, [], "手机这头没有留下定时器（车机自己的不在这个读数里，见 `Rig`）")
        await rig.finish()
    }

    // MARK: - 进程没了的旧会话

    /// 投着的时候 App 被强杀——四条连接没来得及好好关，车机不知情——0.1 秒后又打开、马上再投。车机
    /// 要等旧会话的视频口静默满 10.08 秒才放手（测试台实测），这期间来的邀请只应答、不执行；放手之后下一次
    /// 重发的邀请它才来连，这一次握手要 10 秒多。握手时限原来正好 10 秒：差零点几秒报「车机没连回来」、叫用户
    /// 去车机上重开应用。现在 12 秒（`defaultHandshakeLimit`）：这一次握手自己就等得到。
    func testReopeningRightAfterTheProcessWasKilledOutlastsTheCarsHoldOnTheOldSession() async throws {
        // 旧进程的那只宿不留连接（进程没了，它也没机会留）：收尾只为把监听口让出来，和系统替它做的一样。
        let rig = Rig(
            sink: EasyConnReverseSink(lateCloseLimit: nil),
            carSilence: VirtualEasyConnCar.measuredVideoSilenceTimeout)
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        for link in [old.c2p, old.p2c, old.control, old.video] { await link.cut(.lostLocally) }
        await session.closed()
        await session.teardown()
        let noticed = await rig.car.mirror.c2pEnded
        XCTAssertFalse(noticed, "前提：车机那头什么都没收到，旧会话还占着")

        rig.clock.advance(by: .milliseconds(100))
        let startedAt = rig.nowSeconds
        let next = try await rig.connectSteppingTheClock(using: EasyConnReverseSink())
        let took = rig.nowSeconds - startedAt
        XCTAssertGreaterThan(took, 10.0, "前提：车机 10.08 秒才放手，这一次握手比原来的 10 秒时限长")
        XCTAssertLessThan(took, Double(EasyConnReverseSink.defaultHandshakeLimit.nanos) / 1e9)
        let ignored = await rig.car.mirror.invitesIgnored
        XCTAssertGreaterThanOrEqual(ignored, 1, "前提：车机放手之前到的邀请只应答、不执行")
        await next.teardown()
        await rig.finish()
    }

    // MARK: - 车机的麦克风

    /// 业务口正写不动的时候请车机录音：这个调用照样马上返回——上层（编排器）要等它返回才接着办别的事，
    /// 网断着的时候不能跟着卡住。请求发不出去，流里就一直没有东西；会话收尾时流结束。
    func testStartingTheMicrophoneDoesNotWaitForAConnectionThatCannotBeWritten() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        old.p2c.stallSends()

        let started = try await withTimeout("开录的调用返回了", seconds: 5) {
            await session.startMicrophone(sampleRate: 16_000)
        }
        let stream = try XCTUnwrap(started)
        try await waitUntil("请求卡在写不动的业务口上") { rig.faults.census.parkedSends == 1 }

        // 写不动的那几下过了宽限（0.1 秒）就放手；那条挂着的请求不等到它挂满时限（这里是 5 秒）。
        let took = try await rig.tearDownSteppingTheClock(session)
        XCTAssertLessThan(took, 2, "收尾不等那条写不动的请求")
        let rest = try await withTimeout("流结束", seconds: 5) { () -> Int in
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        XCTAssertEqual(rest, 0)
        await rig.finish()
    }

    /// 开录的请求还没发出去（业务口写不动），监听就报了断、会话收尾把连接留着了：那条请求到此作废，排在它
    /// 后面的也一样；之后业务口又写得动了，它们都不会再被写上去——留着的连接上不写。
    func testMicrophoneRequestsStillWaitingAreDroppedWhenTheConnectionsAreHeld() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        await rig.settle()
        let sentBefore = old.p2c.summary.sends
        old.p2c.stallSends()
        let started = await session.startMicrophone(sampleRate: 16_000)
        XCTAssertNotNil(started)
        try await waitUntil("请求卡在写不动的业务口上") { rig.faults.census.parkedSends == 1 }
        await session.stopMicrophone()
        let again = await session.startMicrophone(sampleRate: 48_000)
        XCTAssertNotNil(again)

        rig.link.set(.down)
        let took = try await rig.tearDownSteppingTheClock(session)
        XCTAssertLessThan(took, 2, "收尾不等那条写不动的请求挂满时限（5 秒）")
        XCTAssertEqual(rig.held(), [["n": "4", "why": "linkDown"]], "前提：连接留着了")

        old.p2c.resumeSends()
        await rig.settle()
        let commands = await rig.car.mirror.microphoneCommands
        XCTAssertEqual(commands, [], "车机没有收到开录，也没有收到停录")
        XCTAssertLessThanOrEqual(old.p2c.summary.sends - sentBefore, 1, "除了卡住又放手的那一下，没有再往上写")
        await rig.finish()
    }

    /// 停录那一句卡在写的半路上（业务口写不动），这时候收尾：直接调的收尾也只等一个宽限（0.1 秒），不等发送
    /// 卡住的时限（5 秒）。发令的任务被叫停、卡着的那一句过了宽限放手，这条连接跟着作废；收尾自己补的那一句
    /// 停录写不上去、当场失败，收尾照常做完。车机没有收到停录——它那头的录音随连接断开结束。
    ///
    /// 真适配器上就是这样（卡着的发送一放手连接就作废，两种都是；假链路以前在这里比真的宽，补的那一句会再卡
    /// 一回，这条用例原来钉的是那条真机上没有的路）。「车机的录音随连接
    /// 断开结束」没有在真车机上验过。链路好着的时候「还在录就收尾 → 车机收到一次停录」另有用例钉着
    /// （`SessionCoordinatorCarMicrophoneTests`）。
    func testAStopStuckHalfwayIsNotWaitedForByTheTeardown() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        let car = rig.car
        let started = await session.startMicrophone(sampleRate: 16_000)
        XCTAssertNotNil(started)
        try await waitUntil("车机开录了") { await car.mirror.microphoneCommands == ["start 16000"] }
        await rig.settle()

        old.p2c.stallSends()
        let sentBefore = old.p2c.summary.sends
        await session.stopMicrophone()
        try await waitUntil("停录卡在写不动的业务口上") { rig.faults.census.parkedSends == 1 }
        let finished = Flag()
        Task {
            await session.teardown()
            finished.set()
        }
        // 钟不走：收尾在等发令的任务放手，没有返回。
        await rig.settle()
        XCTAssertFalse(finished.isSet, "钟没走：卡着的那一句还没到放手的时候")
        XCTAssertEqual(rig.faults.census.parkedSends, 1)

        // 走一个宽限：卡着的那一句放手、连接作废；收尾补的那一句写不上去，收尾接着做完。
        rig.clock.advance(by: .milliseconds(100))
        try await waitUntil("只走了一个宽限，收尾就返回了") {
            await rig.settle()
            return finished.isSet
        }
        XCTAssertEqual(rig.faults.census.parkedSends, 0, "补的那一句没有再卡在这条口上")
        XCTAssertEqual(old.p2c.summary.sends, sentBefore + 2, "这条口上写过两次：发令的任务一次、收尾补的一次，都没写成")
        let commands = await car.mirror.microphoneCommands
        XCTAssertEqual(commands, ["start 16000"], "车机没有收到停录：它靠连接断开知道")
        XCTAssertTrue(old.p2c.summary.closedByOwner, "业务口（手机发的那一条）关了")
        XCTAssertTrue(old.c2p.summary.closedByOwner, "业务口（车机发的那一条）关了")
        await rig.finish()
    }

    /// 会话自己判了失败、还没收尾的那一会儿：排着队还没发的开录 / 停录不再发。连接接下来要留着晚点关，这时候
    /// 再叫车机开录的话，它会对着一条没人收的会话一直录到连接关掉。（已经在写的那一条收不回来。）
    func testMicrophoneRequestsStillQueuedAreNotSentOnceTheSessionHasFailed() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let old = try rig.links(ofSession: 0)
        old.p2c.stallSends()
        let started = await session.startMicrophone(sampleRate: 16_000)
        XCTAssertNotNil(started)
        try await waitUntil("开录卡在写不动的业务口上") { rig.faults.census.parkedSends == 1 }
        await session.stopMicrophone()
        let again = await session.startMicrophone(sampleRate: 48_000)
        XCTAssertNotNil(again)

        // 车机问、手机答的那一条被本机系统废掉：会话判失败，车机不知情，另一条业务口还好好的。
        await rig.fail(session, bySilentlyLosing: old.c2p)
        old.p2c.resumeSends()
        await rig.settle()
        let commands = await rig.car.mirror.microphoneCommands
        XCTAssertEqual(commands, ["start 16000"], "卡着的那一条写出去了，排在后面的停录和开录没有发")

        _ = try await rig.tearDownSteppingTheClock(session)
        XCTAssertEqual(rig.held(), [["n": "4", "why": "failed"]])
        let afterTeardown = await rig.car.mirror.microphoneCommands
        XCTAssertEqual(afterTeardown, ["start 16000"], "留着晚关：收尾也不往上面写停录")
        await rig.finish()
    }

    private static func sound() -> AudioFrame {
        AudioFrame(
            encoding: .pcm, payload: Data(repeating: 1, count: 3840), ptsNanos: 0, sampleRate: 48000,
            channels: 2)
    }

    // MARK: - 留着的那本账

    private final class Wire: Transport, @unchecked Sendable {
        let name: String
        private let log: Log
        init(_ name: String, _ log: Log) {
            self.name = name
            self.log = log
        }
        func send(_ data: Data) async throws {}
        var incoming: AsyncStream<Data> { AsyncStream { $0.finish() } }
        func close() async { log.add(name) }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        var closed: [String] { lock.withLock { entries } }
        func add(_ name: String) { lock.withLock { entries.append(name) } }
    }

    /// 先关的那几条照留下时的次序关，只关它们；其余的等「都关掉」；关过的不再关。
    func testTheFirstGroupIsClosedInOrderAndOnlyOnce() async {
        let (clock, log, held) = (VirtualClock(), Log(), HeldConnections())
        held.hold(
            first: [Wire("p2c", log), Wire("c2p", log), Wire("control", log)], rest: [Wire("video", log)],
            for: "car", why: "failed", clock: clock, limit: .seconds(10), notes: nil)
        XCTAssertEqual(log.closed, [])
        await held.closeFirst("another car", by: "invite")
        XCTAssertEqual(log.closed, [], "别的车机上没有留着的")
        await held.closeFirst("car", by: "invite")
        XCTAssertEqual(log.closed, ["p2c", "c2p", "control"])
        await held.closeFirst("car", by: "invite")
        XCTAssertEqual(log.closed.count, 3, "先关的那几条已经关过了")
        XCTAssertEqual(clock.pendingCount, 1, "其余的还留着，时限的定时器还在")
        await held.closeAll("car", by: "connected")
        XCTAssertEqual(log.closed, ["p2c", "c2p", "control", "video"])
        XCTAssertEqual(clock.pendingCount, 0, "都关了，定时器撤掉")
        await held.closeAll("car", by: "connected")
        XCTAssertEqual(log.closed.count, 4)
    }

    /// 还留着的时候同一台车机上又留下一批（重连上了又失败）：两批一起留，时限从后一批重新算，定时器只有一个。
    func testASecondBatchJoinsTheFirstAndTheLimitStartsOver() async throws {
        let (clock, log, held) = (VirtualClock(), Log(), HeldConnections())
        held.hold(
            first: [Wire("p2c-1", log)], rest: [Wire("video-1", log)], for: "car", why: "failed",
            clock: clock, limit: .seconds(10), notes: nil)
        clock.advance(by: .seconds(6))
        held.hold(
            first: [Wire("p2c-2", log)], rest: [], for: "car", why: "failed", clock: clock,
            limit: .seconds(10), notes: nil)
        XCTAssertEqual(clock.pendingCount, 1)
        clock.advance(by: .seconds(6))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(log.closed, [], "头一批的时限作废了，按后一批的算")
        clock.advance(by: .seconds(4))
        try await waitUntil("到时限两批都关") { log.closed.count == 3 }
        XCTAssertEqual(log.closed, ["p2c-1", "p2c-2", "video-1"])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 旧的一批的定时器到点、已经排上了要关，这时又留下新的一批：旧定时器那一下不能把新的一批关掉
    /// （时限是从新的一批重新算的）。
    func testALimitThatBelongsToAnOlderBatchDoesNotCloseTheNewerOne() async throws {
        let (clock, log, held) = (VirtualClock(), Log(), HeldConnections())
        let older = held.hold(
            first: [Wire("p2c-1", log)], rest: [], for: "car", why: "failed", clock: clock,
            limit: .seconds(10),
            notes: nil)
        let newer = held.hold(
            first: [Wire("p2c-2", log)], rest: [], for: "car", why: "failed", clock: clock,
            limit: .seconds(10),
            notes: nil)
        await held.expire("car", batch: try XCTUnwrap(older))
        XCTAssertEqual(log.closed, [], "旧的一批的时限不算数")
        XCTAssertEqual(clock.pendingCount, 1, "新的一批的定时器还在")
        await held.expire("car", batch: try XCTUnwrap(newer))
        XCTAssertEqual(log.closed, ["p2c-1", "p2c-2"])
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// 没有要留到后面的（只有先关的那几条）：先关的关完，这一批就结束了——定时器撤掉，后面「新会话建好了」
    /// 那一下什么都不做，也不多记一笔。
    func testWithNothingLeftForLaterTheBatchEndsWithTheFirstGroup() async {
        let (clock, log, held, notes) = (VirtualClock(), Log(), HeldConnections(), RecordingNotes())
        held.hold(
            first: [Wire("p2c", log), Wire("c2p", log)], rest: [], for: "car", why: "failed", clock: clock,
            limit: .seconds(10), notes: notes)
        await held.closeFirst("car", by: "invite")
        XCTAssertEqual(log.closed, ["p2c", "c2p"])
        XCTAssertEqual(clock.pendingCount, 0, "没有剩的了，定时器撤掉")
        await held.closeAll("car", by: "connected")
        XCTAssertEqual(
            notes.notes(about: "easyconn.held.closed").map { [$0["n"] ?? "", $0["by"] ?? ""] },
            [["2", "invite"]],
            "只记关业务口的那一笔")
    }

    // MARK: 车机要求停止投屏（`0x106F0`）：先应答、后收场

    /// 车机发来「请手机停止服务」：那一句应答（`0x106F1`）**写完了**，会话才报自己到此为止——报了之后上层就来
    /// 拆连接，应答要是还在路上，车机就等不到它。这里让车机那头先不读（手机在业务口第一条上的写挂在半路）：
    /// 应答卡着的工夫里会话不报；一放行，应答到了车机，会话这才到此为止。卡着的时候「是车机要求停的」已经
    /// 记下了（哪条口先断都还是这一种收场）。把「等应答写完」和「到此为止」对调，这一条就红。
    func testTheAnswerToAStopRequestIsWrittenBeforeTheSessionSaysItIsOver() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let c2p = try rig.links(ofSession: 0).c2p
        c2p.stallSends()
        let car = rig.car
        let asking = Task { await car.requestStop() }
        try await waitUntil("手机的应答写在半路") { rig.faults.census.parkedSends == 1 }
        let over = Flag()
        let watching = Task {
            await session.closed()
            over.set()
        }
        await rig.settle()
        XCTAssertFalse(over.isSet, "应答还没写出去：会话不报自己到此为止")
        XCTAssertTrue(session.terminalFailure is ReceiverAskedToStop, "可「是车机要求停的」已经记下了")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.stop.requested").count, 0)

        c2p.resumeSends()
        let answer = try await withTimeout("车机等到了应答", seconds: 10) { await asking.value }
        XCTAssertEqual(answer, 0x106F1)
        try await withTimeout("会话这才到此为止", seconds: 10) { await watching.value }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.stop.requested").map { $0["answered"] }, ["0x106f1"])
        await session.teardown()
        await rig.finish()
    }

    /// 应答没写出去（卡在半路时那条连接断了）：照样按「车机要求停的」收场，记录里那一笔写 `answered=-`——
    /// 读记录的人看得出车机没等到这一句。
    func testAStopRequestWhoseAnswerCouldNotBeWrittenStillEndsTheSessionAndSaysSo() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let c2p = try rig.links(ofSession: 0).c2p
        c2p.stallSends()
        let car = rig.car
        let asking = Task { await car.requestStop() }
        try await waitUntil("手机的应答写在半路") { rig.faults.census.parkedSends == 1 }
        await c2p.cut(.reset)
        try await withTimeout("会话到此为止", seconds: 10) { await session.closed() }
        XCTAssertTrue(session.terminalFailure is ReceiverAskedToStop)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.stop.requested").map { $0["answered"] }, ["-"])
        _ = try await withTimeout("车机那头不再等", seconds: 10) { await asking.value }
        await session.teardown()
        await rig.finish()
    }

    /// 两样都有的时候——车机刚查过授权（没有授权文件的车机才发的那一句）、又发来「请手机停止服务」，紧接着把
    /// 另一条口关了——`terminalFailure` 说的是「车机的投屏软件没激活」那一种，不是「车机要求停的」：没激活的要
    /// 存下来、重开 App 也按着，而且每连一次车机都弹一次框；说成后一种的话，用户点一下又会去连。
    func testWhenTheCarIsNotActivatedAndAlsoAskedToStopTheSessionSaysNotActivated() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let links = try rig.links(ofSession: 0)
        let car = rig.car
        // 车机查授权（`0x103B0`）：我们回「不支持」。
        try await withTimeout("车机等到授权校验的应答", seconds: 10) { await car.sendC2P(0x103B0) }
        // 接着请手机停止服务：应答卡在半路（这时「车机要求停的」已经记下、会话还没到此为止）。
        links.c2p.stallSends()
        let asking = Task { await car.requestStop() }
        try await waitUntil("手机的应答写在半路") { rig.faults.census.parkedSends == 1 }
        XCTAssertTrue(session.terminalFailure is ReceiverAskedToStop, "前提：这时说的是车机要求停的")
        // 车机把业务口第二条关了：刚查过授权就断，是没激活。
        await links.p2c.cut(.reset)
        try await withTimeout("会话到此为止", seconds: 10) { await session.closed() }
        XCTAssertEqual(session.terminalFailure as? SinkConnectError, .receiverNotActivated)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.car.notActivated").count, 1)
        links.c2p.resumeSends()
        _ = try await withTimeout("车机那头不再等", seconds: 10) { await asking.value }
        await session.teardown()
        await rig.finish()
    }

    /// 宿没了（账本跟着没了）：定时器撤掉，还留着的连接关掉。
    func testLettingGoOfTheBookCancelsItsTimerAndClosesWhatIsLeft() async throws {
        let (clock, log) = (VirtualClock(), Log())
        do {
            let held = HeldConnections()
            held.hold(
                first: [Wire("p2c", log)], rest: [Wire("video", log)], for: "car", why: "failed",
                clock: clock,
                limit: .seconds(10), notes: nil)
            XCTAssertEqual(clock.pendingCount, 1)
        }
        XCTAssertEqual(clock.pendingCount, 0, "定时器撤掉了")
        try await waitUntil("留着的连接关掉") { log.closed.count == 2 }
    }

    /// 什么都没有就不留、不挂定时器。
    func testHoldingNothingDoesNothing() {
        let (clock, held) = (VirtualClock(), HeldConnections())
        held.hold(
            first: [], rest: [], for: "car", why: "failed", clock: clock, limit: .seconds(10), notes: nil
        )
        XCTAssertEqual(clock.pendingCount, 0)
    }
}
