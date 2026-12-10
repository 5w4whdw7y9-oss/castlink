import CarPlayLoopback
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 把接收端的「连接」卡住的一层：放行之前车机那一头连不上，别的都原样转给里面的亿连宿。
/// 卡着的时候所在任务被取消，当场以取消收手（真连接也认取消）——不然哪条用例在放行之前被取消了这次连接，
/// 等它的人（编排器等连接有结果、控制器等编排器收场）就永远等下去，整个测试进程挂住。
private final class GatedConnectSink: ProjectionSink, @unchecked Sendable {
    private let inner: EasyConnReverseSink
    private let lock = NSLock()
    private var holding = false
    private var parked: [Int: CheckedContinuation<Void, Never>] = [:]
    private var cancelledBeforeParking: Set<Int> = []
    private var begun = 0

    init(_ inner: EasyConnReverseSink) { self.inner = inner }

    var id: SinkID { inner.id }
    var capabilities: SinkCapabilities { inner.capabilities }
    /// 开始过几次连接（卡着的也算）。
    var connectsBegun: Int { lock.withLock { begun } }

    func hold() { lock.withLock { holding = true } }

    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding = false
            defer { parked = [:] }
            return Array(parked.values)
        }
        waiting.forEach { $0.resume() }
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        inner.peerEvents(env: env)
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let ticket = lock.withLock { () -> Int in
            begun += 1
            return begun
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let proceed = lock.withLock { () -> Bool in
                    if !holding || cancelledBeforeParking.remove(ticket) != nil { return true }
                    parked[ticket] = continuation
                    return false
                }
                if proceed { continuation.resume() }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                if let waiter = parked.removeValue(forKey: ticket) { return waiter }
                cancelledBeforeParking.insert(ticket)
                return nil
            }
            waiter?.resume()
        }
        try Task.checkCancellation()
        return try await inner.connect(to: peer, env: env)
    }
}

/// 车载界面第二次投给同一台亿连车机：内容源（真的 `CarPlayLoopbackSource`）按记着的尺寸先起来，手机的
/// 车载界面在车机连上之前就接上来、出了画面；车机连上之后接上去，拿到的第一帧是带参数集的关键帧。
/// 从 App 的控制器走到虚拟车机（开着首帧校验）；手机是脚本手机，在用例中按关键帧不自带参数集、收到请求后才出关键帧来仿真。
///
/// 本用例采用脚本手机与虚拟车机仿真先起内容源的时序，该特定顺序未在真机实车上单独复现。
final class CarPlayEarlyStartThroughControllerTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let wire = InMemoryFabric()
        let directory = InMemoryServiceDirectory()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let sink: GatedConnectSink
        let controller: CastController
        let phone: ScriptedCarPlayPhone

        init() {
            let car = VirtualEasyConnCar(
                inviteEndpoint: TransportEndpoint(host: "192.168.43.77", port: 10930), width: 1908,
                height: 672,
                pullCount: 1_000_000, enforceFirstFrameCheck: true, reconnectable: true)
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: wire, serviceBrowser: directory,
                notes: notes)
            car.start(env: env)
            let identities = CarPlayIdentities()
            let source = SourceOption(id: SourceID("carplay.loopback")) {
                CarPlayLoopbackSource(
                    accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                    accessoryLTPK: identities.accessoryLTPK,
                    knownControllers: [identities.controllerID: identities.controllerLTPK])
            }
            let sink = GatedConnectSink(EasyConnReverseSink(inviteCooldown: nil))
            controller = CastController(
                CastEnvironment(
                    runtime: env, sinks: [sink], sources: [source], store: InMemoryKeyValueStore(),
                    reconnect: ReconnectPolicy(maxReconnects: 4, backoff: .milliseconds(0))))
            self.car = car
            self.sink = sink
            phone = ScriptedCarPlayPhone(fabric: wire, identities: identities, manners: .faithful)
        }

        /// 车机在网络上宣告自己（带着稳定的编号），等它出现在列表里。
        func discoverTheCar() async throws -> ReceiverRow {
            await controller.startDiscovery()
            let type = ServiceType("_EasyConn._tcp")
            directory.publish(
                ServiceInstance(
                    id: ServiceInstanceID(name: "EasyConn", type: type), addresses: ["192.168.43.77"],
                    port: 49850, txt: ["ec_name": "演示车机", "port": "10930", "huid": "HU-0001"]))
            let controller = self.controller
            try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            let rows = await controller.snapshot.receivers.rows
            return try XCTUnwrap(rows.first)
        }

        func listening() -> Int { notes.notes(about: "carplay.receiver.listening").count }

        func waitUntilStreaming(file: StaticString = #filePath, line: UInt = #line) async throws
            -> NegotiatedFormat
        {
            let (controller, clock) = (self.controller, self.clock)
            let drift = clock.slowDrift()
            try await waitUntil("第一帧画面到手，界面显示在投", file: file, line: line) {
                drift.next()
                if case .streaming? = await controller.snapshot.session?.phase { return true }
                return false
            }
            guard case .streaming(let format)? = await controller.snapshot.session?.phase else {
                throw WaitTimeout(description: "没有在投")
            }
            return format
        }

        func shown(atLeast count: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let (car, clock) = (self.car, self.clock)
            do {
                let drift = clock.slowDrift()
                try await waitUntil("\(what)：车机显示出 \(count) 帧", file: file, line: line) {
                    drift.next()
                    return await car.recorder.videoCount() >= count
                }
            } catch {
                let (timeline, rejected, shown) = await (
                    car.mirror.videoTimeline, car.mirror.rejectedFrames, car.recorder.videoCount()
                )
                XCTFail(
                    "\(what)：车机显示了 \(shown) 帧、首帧校验拒了 \(rejected) 帧；它那头依次是 \(timeline.suffix(12))",
                    file: file, line: line)
                throw error
            }
        }
    }

    /// 车机那一头的连接正卡着（没放行）时点停止：这次连接被取消、当场收手，停止返回——不等放行。
    /// （卡连接的那一层原来不理会取消：哪条用例在放行之前收场，「停止」就永远不返回，整个测试进程挂住。）
    func testStoppingWhileTheConnectIsHeldReturnsWithoutWaitingForTheRelease() async throws {
        let rig = Rig()
        let (controller, sink) = (rig.controller, rig.sink)
        let row = try await rig.discoverTheCar()
        sink.hold()
        await controller.cast(to: row)
        try await waitUntil("车机那一头的连接卡着") { sink.connectsBegun == 1 }

        try await withTimeout("停止返回了", seconds: 10) { await controller.stopCasting() }
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(sink.connectsBegun, 1)
        sink.release()
    }

    func testTheSecondCastStartsTheInCarInterfaceBeforeTheCarConnectsAndJoinsIt() async throws {
        let rig = Rig()
        let (controller, notes, sink, clock) = (rig.controller, rig.notes, rig.sink, rig.clock)
        let wanted = NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true)
        let row = try await rig.discoverTheCar()

        // 第一次：没有记着的尺寸，照平常的次序——车机连上之后车载界面的接收端才听上。
        await controller.cast(to: row)
        let drift = clock.slowDrift()
        try await waitUntil("第一次：车机连上、接收端听上") {
            drift.next()
            guard case .starting? = await controller.snapshot.session?.phase else { return false }
            return rig.listening() == 1
        }
        XCTAssertEqual(notes.notes(about: "cast.source.early").count, 0)
        let first = try await rig.phone.callAtTheAnnouncedSize()
        try await first.sendFrame()
        try await first.sendFrame()
        try await rig.shown(atLeast: 2, "第一次")
        let streaming = try await rig.waitUntilStreaming()
        XCTAssertEqual(streaming, wanted)
        await controller.stopCasting()
        await first.hangUp()
        let (shownBefore, rejectedBefore) = await (
            rig.car.recorder.videoCount(), rig.car.mirror.rejectedFrames
        )

        // 第二次：车机那一头卡着连不上。车载界面的接收端已经按记着的尺寸听上了。
        sink.hold()
        await controller.cast(to: row)
        try await waitUntil("第二次：车机还没连上，车载界面的接收端先听上了") {
            sink.connectsBegun == 2 && rig.listening() == 2
        }
        let early = try XCTUnwrap(notes.notes(about: "cast.source.early").first)
        XCTAssertEqual([early["n"], early["width"], early["height"]], ["2", "1904", "672"])
        guard case .connecting? = await controller.snapshot.session?.phase else {
            return XCTFail("车机还没连上，界面上是「正在连接」")
        }

        // 手机的车载界面这时就接上来：问到的是记着的尺寸；它出的画面没有车机可给，丢掉。
        let again = try await rig.phone.callAtTheAnnouncedSize()
        XCTAssertEqual([again.width, again.height], [1904, 672])
        try await again.sendFrame()
        try await again.sendFrame()
        let shownWhileHeld = await rig.car.recorder.videoCount()
        XCTAssertEqual(shownWhileHeld, shownBefore, "车机没连上，一帧都到不了它")

        // 车机连上：先起的那一个接上去，向手机要一个关键帧；车机拿到的第一帧带着参数集，首帧校验认。
        //
        // 向手机要关键帧要过「关键帧那道闸口」（`KeyframeChaser`）：手机上一个关键帧到了还不满 1 秒，这一次先
        // 不发，挂一只闹钟、满 1 秒那一刻补发——钟要拨过那 1 秒手机才收得到。手机接上来发的头一帧就是关键帧，
        // 从那以后钟没走过，所以补发的那只闹钟整 1 秒。接收端记下「关键帧到了」和控制器接上去来要，谁先谁后
        // 没有保证：先记下的（多数）是补发的那一种，后记下的当场就发了、不用拨钟。所以看它这一次怎么处置的
        // （它自己记的那一笔），是补发的就等那只闹钟挂上、整 1 秒拨过去。
        //
        // 不能一放开车机就按「新挂了一只 1 秒的」去等：放开之后几乎当场就有一只 1 秒的挂上（亿连连接的每一步
        // 也有 1 秒的时限），那时接收端还没来要关键帧，钟就拨早了——头一版这么写的，6 遍里 1 遍后面还是磨了 5 秒。
        //
        // 原来没有这一步，靠下面两句等待「边等边每看一眼拨 1 毫秒」把这 1 秒磨过去：要看一千多眼，这一条用例
        // 一遍 5 秒多。
        let askedBefore = notes.notes(about: "carplay.receiver.keyframe.asked").count
        let released = clock.scheduledCount
        sink.release()
        try await waitUntil("车机连上，先起的那一个接上去，向手机要了关键帧") {
            notes.notes(about: "carplay.receiver.keyframe.asked").count > askedBefore
        }
        let asked = notes.notes(about: "carplay.receiver.keyframe.asked").dropFirst(askedBefore)
        if asked.contains(where: { $0["how"] == "postponed" }) {
            let postponedAsk = await clock.advance(past: .seconds(1), armedSince: released)
            XCTAssertTrue(postponedAsk.armed, "先没发的那一次挂了「满 1 秒补发」的闹钟")
        }
        try await rig.shown(atLeast: shownBefore + 1, "车机连上之后")
        let joined = try await rig.waitUntilStreaming()
        XCTAssertEqual(joined, wanted)
        let attach = try XCTUnwrap(notes.notes(about: "cast.source.attach").first)
        XCTAssertEqual([attach["n"], attach["outcome"]], ["2", "joined"])
        // 上面看「怎么处置的」和它之后又来一次要的之间还有空当（后来的那一次也可能是补发的那一种）；车机
        // 显示的那一帧要是手机早先发的、晚到一步的那个关键帧（不是要来的那个），钟就停在 1 秒之前，那条命令
        // 还没发。原来在这里当场核「要了没有」，挤着跑 80 遍红 1 遍；只改成等它、不拨钟，400 遍里 3 遍等满
        // 30 秒。所以边等边拨钟——拨过那 1 秒就停（`BoundedSteps`：不封顶的话钟走多远看机器忙不忙）。
        let untilThePostponedAskIsDue = clock.steps(of: .milliseconds(10), upTo: .milliseconds(1_200))
        try await waitUntil("接上之后向手机要了关键帧（上一个关键帧不满 1 秒，满 1 秒那一刻补发）") {
            if again.keyframeRequests >= 1 { return true }
            untilThePostponedAskIsDue.next()
            return false
        }
        XCTAssertEqual(rig.listening(), 2, "两次投屏各起了一个内容源，没有白起一通")
        XCTAssertEqual(rig.phone.callCount, 2, "手机这一次只来连了一回")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, rejectedBefore, "车机收到的第一帧起得了解：首帧校验没有多拒")
        let timeline = await rig.car.mirror.videoTimeline
        XCTAssertTrue(
            timeline.suffix(3).contains("关键帧 1904×672"), "车机这一次读到的第一帧是关键帧：\(timeline.suffix(6))")

        // 之后照常：手机出一帧，车机显示一帧。
        let shownAfterJoin = await rig.car.recorder.videoCount()
        try await again.sendFrame()
        try await rig.shown(atLeast: shownAfterJoin + 1, "接上之后的下一帧")
        let ending = await controller.snapshot.lastFailure
        XCTAssertNil(ending)
        await controller.stopCasting()
        await rig.phone.shutdown()
    }
    /// 先起的那一个用不上、要重起的那条路，用真的车载界面接收端走一遍：设置里把「帧率上限」从 30 调到 60 之后
    /// 的头一次。内容源按记着的 30 帧先起来，手机的车载界面接上来了；车机连上、这一次谈成 60 帧——先起的
    /// 那一个停掉（手机那一通跟着断），按 60 帧新起一个，手机再来连，车机照常出画面。
    ///
    /// 真 iPhone 上这条路没出现过：手机被挂断之后肯不肯马上再来连，这里的脚本手机说明不了。
    func testAnEarlyInCarInterfaceAtTheWrongFrameRateIsReplacedAndTheCarStillGetsThePicture() async throws {
        let rig = Rig()
        let (controller, notes, sink, clock) = (rig.controller, rig.notes, rig.sink, rig.clock)
        let row = try await rig.discoverTheCar()
        var settings = await controller.snapshot.settings
        settings.maxFrameRate = 30
        await controller.updateSettings(settings)

        // 第一次：帧率上限 30，记下的是 1904×672、30 帧。
        await controller.cast(to: row)
        let drift = clock.slowDrift()
        try await waitUntil("第一次：车机连上、接收端听上") {
            drift.next()
            guard case .starting? = await controller.snapshot.session?.phase else { return false }
            return rig.listening() == 1
        }
        let first = try await rig.phone.callAtTheAnnouncedSize()
        XCTAssertEqual(first.announcedDisplay?["maxFPS"], .integer(30))
        try await first.sendFrame()
        try await rig.shown(atLeast: 1, "第一次")
        let slow = try await rig.waitUntilStreaming()
        XCTAssertEqual(slow.fps, 30)
        await controller.stopCasting()
        await first.hangUp()
        let (shownBefore, rejectedBefore) = await (
            rig.car.recorder.videoCount(), rig.car.mirror.rejectedFrames
        )

        // 上限调到 60。第二次：车机那一头卡着，车载界面的接收端按记着的 30 帧先听上，手机接上来。
        settings.maxFrameRate = 60
        await controller.updateSettings(settings)
        sink.hold()
        await controller.cast(to: row)
        try await waitUntil("第二次：车机还没连上，车载界面的接收端先听上了") {
            sink.connectsBegun == 2 && rig.listening() == 2
        }
        XCTAssertEqual(notes.notes(about: "cast.source.early").first?["fps"], "30")
        let early = try await rig.phone.callAtTheAnnouncedSize()
        XCTAssertEqual(early.announcedDisplay?["maxFPS"], .integer(30), "先起的那一个报给手机的是记着的 30 帧")
        try await early.sendFrame()

        // 车机连上，这一次谈成 60 帧：先起的那一个停掉，按 60 帧新起一个。
        sink.release()
        let secondDrift = clock.slowDrift()
        try await waitUntil("先起的停了，新的接收端听上了") {
            secondDrift.next()
            return rig.listening() == 3
        }
        let attach = try XCTUnwrap(notes.notes(about: "cast.source.attach").first)
        XCTAssertEqual(
            [attach["n"], attach["outcome"], attach["reason"], attach["from"], attach["to"]],
            ["2", "restarted", "format", "1904x672@30 h264", "1904x672@60 h264"])
        guard case .starting? = await controller.snapshot.session?.phase else {
            return XCTFail("还是这一次投屏，在等手机再来")
        }
        await early.hangUp()

        // 手机再来连：问到的是 60 帧。它出的画面车机照常显示，第一帧起得了解。
        let again = try await rig.phone.callAtTheAnnouncedSize()
        XCTAssertEqual([again.width, again.height], [1904, 672])
        XCTAssertEqual(again.announcedDisplay?["maxFPS"], .integer(60), "新起的那一个报给手机的是现在谈成的 60 帧")
        try await again.sendFrame()
        try await again.sendFrame()
        try await rig.shown(atLeast: shownBefore + 2, "新起的内容源出的画面")
        let fast = try await rig.waitUntilStreaming()
        XCTAssertEqual(fast.fps, 60, "界面上写的和内容源实际出的是同一个帧率")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, rejectedBefore, "车机收到的第一帧起得了解：首帧校验没有多拒")
        XCTAssertEqual(notes.notes(about: "cast.start").count, 2, "没有另开一遍")
        XCTAssertEqual(sink.connectsBegun, 2, "车机也没有因此重连")
        let ending = await controller.snapshot.lastFailure
        XCTAssertNil(ending)
        await controller.stopCasting()
        await rig.phone.shutdown()
    }
}
