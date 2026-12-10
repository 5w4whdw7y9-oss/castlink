import BinaryPlist
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback

#if DEBUG

/// 让接收端走到某一处空当的第 `visit` 次时停住，等用例放行；别的空当、别的次数照常走过，只数着。
/// 用完 `remove()`：放行（要是还停着），把之前装着的装回去。
private final class GapHold: @unchecked Sendable {
    typealias Gap = ReceiverInterleaving.Gap

    private let gap: Gap
    private let visit: Int
    private let lock = NSLock()
    private var counts: [Gap: Int] = [:]
    private var held = false
    private var released = false
    private let gate = DispatchSemaphore(value: 0)
    private var previous: GapStretcher<Gap>.Visitor?

    init(at gap: Gap, visit: Int = 1, file: StaticString = #filePath, line: UInt = #line) {
        // actor 里面的那几处不能拿来停住：停在那里把整个 actor 拖住，用例再碰它就一起卡到超时。
        if Gap.insideAnActor.contains(gap) {
            XCTFail("\(gap.rawValue) 在 actor 里面，不能拿来停住", file: file, line: line)
        }
        self.gap = gap
        self.visit = visit
        previous = ReceiverInterleaving.install { [weak self] gap in self?.arrived(at: gap) }
    }

    private func arrived(at gap: Gap) {
        let stop = lock.withLock { () -> Bool in
            counts[gap, default: 0] += 1
            guard gap == self.gap, counts[gap] == visit, !released, !Gap.insideAnActor.contains(gap) else {
                return false
            }
            held = true
            return true
        }
        // 停在被测代码自己的线程上，等用例放行。
        if stop { gate.wait() }
    }

    /// 被测代码已经走到那一处、停住了。
    var isHeld: Bool { lock.withLock { held } }

    /// 某一处到现在走到过几次。
    func visits(of gap: Gap) -> Int { lock.withLock { counts[gap] ?? 0 } }

    func release() {
        let wasHeld = lock.withLock { () -> Bool in
            guard !released else { return false }
            released = true
            return held
        }
        if wasHeld { gate.signal() }
    }

    func remove() {
        release()
        ReceiverInterleaving.install(previous)
    }
}

/// 接收端里几处「晚到一步」的先后，用有名字的空当摆成确定的（`ReceiverInterleaving`）：让某一条连接的任务停在
/// 「定下来了、还没去办」的那一步，等别的事都发生完了再放它走——它晚到的那一下不能碰到后来的人。
///
/// 这几种先后平时靠调度凑巧才撞得到；代码里各有一道防，注释里写着为什么，这里把它们钉住：把那道防去掉，
/// 对应的用例必败（不是偶尔败）。
final class CarPlayGapOrderTests: XCTestCase {
    private static let width = 1280
    private static let height = 720

    private struct Rig {
        let world = FaultWorld(seed: 1)
        let identities = CarPlayIdentities()
        let source: CarPlayLoopbackSource
        let sink = StagedSink()
        let log = SessionLog()
        let phone: ScriptedCarPlayPhone
        let run: Outcome<Void>

        /// - Parameter manners: 脚本手机的出法；默认 `.faithful`（开着 `bareKeyframes` 和 `sendsAKeyframeWhenAsked`）：
        ///   关键帧不自带参数集，被要了关键帧就自己出一个。「参数集 → 两帧增量帧 → 参数集 → 关键帧」那种排法是
        ///   `resendsParameterSetsAroundKeyframes` 管的，`.faithful` 没开它。
        init(manners: ScriptedCarPlayPhone.Manners = .faithful) {
            let identities = self.identities
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: [identities.controllerID: identities.controllerLTPK])
            let (sink, log, env) = (self.sink, self.log, world.env)
            let peer = sink.peer
            self.source = source
            phone = ScriptedCarPlayPhone(fabric: world.wire, identities: identities, manners: manners)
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

        func call() async throws -> ScriptedCarPlayPhone.Call {
            try await phone.call(width: CarPlayGapOrderTests.width, height: CarPlayGapOrderTests.height)
        }

        /// 车机那头点一下（按下或抬起），等手机的这一通在事件通道上收到。
        func touch(_ phase: TouchEvent.Phase, reaches call: ScriptedCarPlayPhone.Call, _ what: String)
            async throws
        {
            let before = call.touchReports.count
            await source.inject(.touch(TouchEvent(phase: phase, point: NormalizedPoint(x: 0.5, y: 0.5))))
            try await waitUntil("\(what)：触控到了手机") { call.touchReports.count == before + 1 }
        }

        func finish(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let census = world.faults.census
            XCTAssertEqual(census.listeners, 0, "\(what)：喊停返回时还有监听口开着", file: file, line: line)
            XCTAssertEqual(
                census.unclosedLinks, 0, "\(what)：喊停返回时还有连接没关：\(world.faults.leftovers())", file: file,
                line: line)
            try await waitForWindDown(run, "\(what)：喊停后收尾", file: file, line: line)
            await phone.shutdown()
            await world.assertNothingLeftBehind(what)
        }
    }

    /// 接收端说的「要不要麦克风」，按先后写成 `-`、`16000`。
    private final class MicrophoneTrace: @unchecked Sendable {
        private let lock = NSLock()
        private var heard: [String] = []
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<MicrophoneRequest?>) {
            let task = Task { [weak self] in
                for await request in stream { self?.note(request.map { "\($0.sampleRate)" } ?? "-") }
            }
            lock.withLock { self.task = task }
        }

        private func note(_ value: String) { lock.withLock { heard.append(value) } }
        var all: [String] { lock.withLock { heard } }
        func stop() { lock.withLock { task }?.cancel() }
    }

    /// 手机停掉要麦克风的那一路（TEARDOWN），接收端把那条声音连接关了；那条连接自己的任务读到头之后慢了一步，
    /// 还没来得及说「我走了」。这一步的工夫里手机又要了一次：新记上的这一路不能把那条已经关掉的连接当成送得
    /// 出去——不然听的人先听到一声「要」，等那个任务赶到又听到「不要」，新的连接坐下再听到「要」，上层白开
    /// 一次车机的麦克风（撑开空当跑的时候撞到过）。只在接收端自己收声音的那条路上有这回事。晚到的那一下
    /// 「我走了」也不能动后来坐下的那条连接。
    func testAMicrophoneAskRightAfterATeardownDoesNotCountTheConnectionJustClosed() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let trace = MicrophoneTrace(rig.source.microphoneRequests())
        try await waitUntil("先听到不要") { trace.all == ["-"] }
        let asking: [String: BinaryPlist.Value] = ["input": .bool(true), "dataPort": .integer(6002)]

        let ports = try await rig.phone.startAudio(
            call, type: 100, audioType: "speechRecognition", streamID: 0x51, formatBits: 16, extra: asking)
        let audioPort = try XCTUnwrap(ports).dataPort
        let first = try await rig.phone.openAudioLine(call, port: audioPort, streamID: 0x51)
        try await waitUntil("手机要了") { trace.all == ["-", "16000"] }

        let hold = GapHold(at: .audioReadEnded)
        defer { hold.remove() }
        try await rig.phone.stopStreams(call, types: [100])
        try await waitUntil("那条声音连接的任务停在「还没说我走了」") { hold.isHeld }
        try await waitUntil("手机不要了") { trace.all == ["-", "16000", "-"] }

        // 手机又要一次：SETUP 到了，新的声音连接还没来——这一路记上了，还不算数。
        let again = try await rig.phone.startAudio(
            call, type: 100, audioType: "speechRecognition", streamID: 0x52, formatBits: 16, extra: asking)
        let census = await rig.source.microphoneCensus
        XCTAssertEqual(census.lines, 1)
        let tally = await rig.source.microphoneTally
        XCTAssertNil(tally.map { $0.sent }, "刚被关掉的那条连接不算数：这一路还送不出去")
        XCTAssertEqual(trace.all, ["-", "16000", "-"], "没有先说一声「要」")

        let second = try await rig.phone.openAudioLine(
            call, port: try XCTUnwrap(again).dataPort, streamID: 0x52)
        try await waitUntil("新的连接坐下：要") { trace.all == ["-", "16000", "-", "16000"] }

        // 早先那条连接的任务这才赶到：它说「我走了」，坐着的已经是新的那条，不动。
        hold.release()
        try await waitUntil("早先那条连接的任务说完了") { hold.visits(of: .audioLeftNoted) >= 1 }
        var pcm = Data(count: 640)
        pcm[0] = 0x2A
        rig.source.deliverMicrophoneAudio(MicrophoneAudio(sampleRate: 16000, pcm: pcm))
        try await waitUntil("交来的声音经新的连接到了手机") { second.packets.count == 1 }
        XCTAssertEqual(trace.all, ["-", "16000", "-", "16000"], "晚到的那一下没有让它再说一遍")
        // 手机这头读到「对面关了」是它自己那条读的任务记的，晚一拍：当场去核会核到还没记上（长压的快等那一路
        // 红过）。
        try await waitUntil("早先那条声音连接，手机这头读到对面关了") { first.isClosedByPeer }

        trace.stop()
        try await rig.finish("停掉又马上再要麦克风")
    }

    /// 上一通结束了，它的控制连接的任务在接听台里记完「这一通结束」之后慢了一步，还没来得及摘它的事件通道；
    /// 这一步的工夫里下一通已经打进来、事件通道也挂上了。晚到的那一下「摘事件通道」认得出挂着的是更新的一通
    /// 的，不动它——不然触控、按键、要关键帧从此都发不出去，而且没有任何报错，直到下一次重连。
    func testAnEndedCallDetachingItsEventChannelLateLeavesTheNextCallsChannelAlone() async throws {
        let rig = Rig()
        try await rig.ready()
        let first = try await rig.call()
        try await first.sendFrame()
        try await rig.touch(.began, reaches: first, "第一通")
        try await rig.touch(.ended, reaches: first, "第一通")

        let hold = GapHold(at: .callEndedAtDesk)
        defer { hold.remove() }
        await first.hangUp()
        try await waitUntil("第一通的控制任务停在「还没摘事件通道」") { hold.isHeld }

        let second = try await rig.call()
        try await second.sendFrame()
        try await rig.touch(.began, reaches: second, "第二通，上一通的任务还停着")

        hold.release()
        try await waitUntil("第一通的控制任务走过了「摘事件通道」") { hold.visits(of: .callEventsDropped) >= 1 }
        try await rig.touch(.ended, reaches: second, "第一通晚到的那一下之后")
        XCTAssertEqual(second.nightModes, [false], "第二通的事件通道没有被换过：只有开场那一条昼夜")
        try await rig.finish("上一通晚到的摘通道")
    }

    /// 一条事件连接落了座，还没挂到事件通道上就慢了一步；这一步的工夫里它那一通被新的一通顶掉了，新一通的事件
    /// 通道也挂上了。晚到的这条不挂上去（它那一通已经不在了）——挂上去会把新一通的事件通道顶下来。
    func testAnEventConnectionSlowToAttachDoesNotDisplaceTheNextCallsChannel() async throws {
        let rig = Rig()
        try await rig.ready()
        let first = try await rig.call()
        try await first.sendFrame()

        // 第一通名下又来一条事件连接（手机重连事件口那样；这里只连上、不说话）：落座，停在「还没挂上」。
        let hold = GapHold(at: .eventSeated)
        defer { hold.remove() }
        let late = try await rig.world.wire.connect(to: TransportEndpoint("carplay-receiver:7200"))
        try await waitUntil("新来的事件连接落座了、停在挂上之前") { hold.isHeld }

        // 第二通打进来（顶掉第一通），它的事件通道挂好、触控到得了。
        let second = try await rig.call()
        try await second.sendFrame()
        try await rig.touch(.began, reaches: second, "第二通，那条慢的连接还停着")

        hold.release()
        // 那条慢的连接被接收端关掉（读到头）：它的任务走完了。
        try await withTimeout("那条慢的事件连接被关掉", seconds: 10) {
            for await _ in late.incoming {}
        }
        try await rig.touch(.ended, reaches: second, "那条慢的连接走完之后")
        XCTAssertEqual(second.nightModes, [false], "第二通的事件通道没有被换过：只有开场那一条昼夜")
        await late.close()
        try await rig.finish("慢了一步的事件连接")
    }

    /// 一条新连接的任务刚起来、还没登记进「每条连接的任务」那张表，喊停就来了：喊停取消任务的那一下看不到它。
    /// 喊停照样要等它走完才返回，返回时什么都不剩——它手里的连接由接听台交出来关掉，它自己随之走到头。
    func testStoppingWhileANewConnectionsTaskIsStillBeingListedLeavesNothingBehind() async throws {
        let rig = Rig()
        try await rig.ready()

        let hold = GapHold(at: .handlerSpawned)
        defer { hold.remove() }
        let stray = try await rig.world.wire.connect(to: TransportEndpoint("carplay-receiver:7000"))
        try await waitUntil("新连接的任务起来了、停在登记之前") { hold.isHeld }

        let source = rig.source
        let stopping = Outcome { await source.stop() }
        try await waitUntil("喊停走到了等任务走完那一步") { hold.visits(of: .stopEventsClosed) >= 1 }
        // 给它一点工夫：不等接听循环的话，这会儿早就返回了。
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(stopping.isDone, "那条连接的任务还没登记、接听循环还停着：喊停不能先返回")

        hold.release()
        try await waitUntil("喊停返回了") { stopping.isDone }
        let census = rig.world.faults.census
        XCTAssertEqual(census.listeners, 0, "喊停返回时还有监听口开着")
        XCTAssertEqual(census.unclosedLinks, 0, "喊停返回时还有连接没关：\(rig.world.faults.leftovers())")
        await stray.close()
        try await rig.finish("喊停撞上新连接的任务登记")
    }

    /// 喊停的时候有一条连接的任务收尾走到一半（接听台里记完了「这一通结束」，还没摘事件通道、没关连接）：
    /// 喊停要等它走完才返回。先返回的话上层可能马上重新启动——通话号每次启动从头编，那条任务晚到的
    /// 「摘第 1 通的事件通道」就会落到新一次启动的第 1 通头上。
    func testStoppingWaitsForAConnectionsTaskThatIsStillWindingDown() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        try await call.sendFrame()

        let hold = GapHold(at: .callEndedAtDesk)
        defer { hold.remove() }
        let source = rig.source
        let stopping = Outcome { await source.stop() }
        try await waitUntil("控制连接的任务停在收尾的半路") { hold.isHeld }
        try await waitUntil("喊停走到了等任务走完那一步") { hold.visits(of: .stopEventsClosed) >= 1 }
        // 给它一点工夫：不等那条任务的话，这会儿早就返回了。
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(stopping.isDone, "有一条连接的任务还没走完：喊停不能先返回")

        hold.release()
        try await waitUntil("喊停返回了") { stopping.isDone }
        let census = rig.world.faults.census
        XCTAssertEqual(census.listeners, 0, "喊停返回时还有监听口开着")
        XCTAssertEqual(census.unclosedLinks, 0, "喊停返回时还有连接没关：\(rig.world.faults.leftovers())")
        try await rig.finish("喊停撞上一条连接的任务收尾")
    }

    /// 手机应了一次关键帧请求，那个关键帧交给了下游；读画面的那个任务慢了一步（停在「交出去了」那一处）。这一步
    /// 的工夫里又有人要关键帧——它是这个关键帧发下去之后才连上的，手里没有它。盯关键帧的那一位这时必须已经
    /// 知道这个关键帧到了：这一次要算「关键帧刚到又有人要」（先不发、满一秒补发），不算「上一次要的还没等来」
    /// （并进去）。并进去的话，上一次要的正是这个已经到了的关键帧，这一次要就没了下文，要的人一直黑着——所以
    /// 接收端是先告诉那一位、再把帧交出去的（撑开空当跑的时候撞到过反过来的次序）。
    func testARequestRightAfterAKeyframeWentDownstreamIsNotMergedIntoTheOneItAnswered() async throws {
        // 这里的手机什么开关都不开（`Manners()`）：关键帧自带参数集；被要了关键帧不自己出，用例送下一帧时
        // 出的就是关键帧。
        let rig = Rig(manners: ScriptedCarPlayPhone.Manners())
        try await rig.ready()
        let call = try await rig.call()
        // 还一帧没来的时候有人要：当场发。
        await rig.source.requestKeyFrame()
        try await waitUntil("手机收到头一次请求") { call.keyframeRequests == 1 }

        let hold = GapHold(at: .unitHandedOn)
        defer { hold.remove() }
        try await call.sendFrame()
        try await waitUntil("关键帧交给了下游，读画面的任务停在这一步") { hold.isHeld }
        let session = rig.sink.sessions[0]
        try await waitUntil("下游拿到了这个关键帧") { session.frames.count == 1 }

        await rig.source.requestKeyFrame()
        // 头一次的标签不看：那一刻接收端有没有把「画面坐上了」告诉盯关键帧的那一位没有保证（两件事在两个任务里），
        // 告诉了是 sent、还没告诉是 early，两种都对。
        let asked = rig.world.notes.notes(about: "carplay.receiver.keyframe.asked").compactMap { $0["how"] }
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(asked.last, "postponed", "关键帧已经到了：这一次是先不发、满一秒补发，不是并进上一次")
        hold.release()
        // 这里的钟是真的：满一秒那一刻补发。
        try await waitUntil("补发的那一次到了手机") { call.keyframeRequests == 2 }
        try await rig.finish("关键帧交出去之后马上又有人要")
    }
}
#endif
