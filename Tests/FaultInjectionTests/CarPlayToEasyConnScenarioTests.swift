import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// CarPlay 投到亿连车机的整条链路：脚本手机 → CarPlay 接收端 → 编排器 → 亿连宿 → 虚拟车机。
/// 产品这一侧全是真的；脚本手机按开流单独发参数集、关键帧不自带、静止时不发帧且被要了才出关键帧的方式出图
/// （真机记录里：开流先单独发一份、头一个关键帧不自带，按个数推后来的关键帧自己也不带、不是直接读到的；记录里没见过手机自己发关键帧，一部手机、32 遍投屏共 10.1 小时；帧很少的段见过、最少约每秒 0.07 帧，整段不发又接着发没见过），虚拟车机开着首帧校验（真车机的播放器每重建一次，
/// 第一帧都必须是参数集打头、尺寸和它要的一样，否则一帧都不显示）。
///
/// 要看住的是这两头的规矩对不对得上：
/// - 手机按接收端报的尺寸出图，那个尺寸就是车机要的；
/// - 车机的播放器重建之后（切到别的界面再回来、会话断了重连），车机还能接着出画面——这时脚本手机给的是
///   一个不带参数集的关键帧。
final class CarPlayToEasyConnScenarioTests: XCTestCase {
    // 数着等「都停下来了」：这几条用例要在「没有东西还在路上」的那一刻取数、让车机切走（见 `Rig.nothingOnTheWay`）。
    override func setUp() {
        super.setUp()
        QuietPoint.shared.install()
    }

    override func tearDown() {
        QuietPoint.shared.remove()
        super.tearDown()
    }

    /// 等「手机被要了关键帧」时钟最多拨多远。开头那个关键帧刚到的一秒里要的先不发、满一秒那一刻补发
    /// （`KeyframeChaser`），所以要拨过一秒；再往前就不拨了——这几条用例里手机这时一帧不发，钟要是一路拨过亿连
    /// 判活的门槛，接收端会把画面的口当坏的重建一遍，用例看到的就成了另一件事（`BoundedSteps` 的说明）。
    private static let untilThePostponedAskIsDue = TimeSpan.milliseconds(1_200)

    private struct Rig {
        let clock = VirtualClock()
        let wire = InMemoryFabric()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let source: CarPlayLoopbackSource
        let phone: ScriptedCarPlayPhone
        let log = SessionLog()
        let run: Outcome<Void>
        /// 再投一次要用的东西（同一台车机、同一个内容源）。
        private let again: @Sendable () -> Outcome<Void>

        /// 车机要宽屏车机的半屏 1908×672（应答 1904×672），一直拉帧，开着首帧校验。
        init() {
            let car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                reconnectable: true)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire, notes: notes)
            car.start(env: env)
            let identities = CarPlayIdentities()
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: [identities.controllerID: identities.controllerLTPK])
            // 再次邀请同一台车机前的冷却不是这里要看的，时钟又不走：关掉。
            let sink = EasyConnReverseSink(inviteCooldown: nil)
            let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: sink.id)
            let log = self.log
            self.car = car
            self.source = source
            phone = ScriptedCarPlayPhone(fabric: wire, identities: identities, manners: .faithful)
            let start: @Sendable () -> Outcome<Void> = {
                Outcome {
                    try await SessionCoordinator().run(
                        source: source, sink: sink, peer: peer, env: env, maxReconnects: 4,
                        backoff: .milliseconds(0), onEvent: { log.record($0) })
                }
            }
            again = start
            run = start()
        }

        /// 上一次投屏结束之后再投一次（用户重新点了开始）。
        func castAgain() -> Outcome<Void> { again() }

        /// 等车机那头的会话建好、CarPlay 接收端开始监听。
        func ready() async throws {
            let (log, run) = (self.log, self.run)
            try await waitUntil("和车机握完手、内容源起来") { log.count("streaming") >= 1 || run.isDone }
            if let error = run.error { throw error }
        }

        /// 车机到现在按先后记下的画面那一路的事。
        func timeline() async -> [String] { await car.mirror.videoTimeline }

        /// 等车机显示出来的画面至少这么多帧。
        func shown(atLeast count: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let car = self.car
            do {
                try await waitUntil("\(what)：车机显示出 \(count) 帧", file: file, line: line) {
                    await car.recorder.videoCount() >= count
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

        /// 没有东西还在路上：各方手上的事都做完了，手机没有正在发的帧，它发出去的帧车机都显示了。
        /// **取「之前发了几帧」、让车机切走或者重连之前先等这一刻。**
        ///
        /// 接收端可能在用例动手之前就向手机要过关键帧（会话在开头重连过一次的话，新会话一上来就要一个）。
        /// 手机是另起一个任务去发那一帧的：`framesSent` 先加上，帧后到。用例不等它的话，取到的帧数已经把这一帧
        /// 算了进去，而它在车机切回来之后才到接收端——接收端这才知道「刚到过一个关键帧」，于是车机切回来要的
        /// 那一次要么并进了前一次（前一次要的就是这一帧，已经数过了），要么从这一帧到的时刻起再等一秒才补发，
        /// 排到了下面封顶的钟拨不到的地方。结果都一样：手机的帧数再也不涨，那句「手机又被要了关键帧、发出去了」
        /// 等满 30 秒。产品没有错——车机拿得到关键帧——是用例数错了帧。
        /// 整包八路挤三核、快等，24 轮里撞到 4 轮（封顶拨钟之前钟会一直拨下去，把它盖住了）。
        func nothingOnTheWay(
            _ call: ScriptedCarPlayPhone.Call, _ what: String, file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            // 装着「数着等」的时候（Linux）：先等各方都停下来——在路上的命令、在路上的帧都落了地。
            _ = await QuietPoint.shared.reached(file: file, line: line)
            // 装不上的地方（Mac）、或者手机那一帧发得慢：照能看见的两样再等一遍。
            let car = self.car
            try await waitUntil("\(what)：手机没有正在发的帧，发出去的车机都显示了", file: file, line: line) {
                let shown = await car.recorder.videoCount()
                return !call.isAnsweringAnAsk && shown >= call.framesSent
            }
        }

        func finish(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let run = self.run
            try await waitForWindDown(run, "\(what)：喊停后收尾", file: file, line: line)
            await phone.shutdown()
        }
    }

    /// 手机按接收端报的尺寸出图，那个尺寸就是车机应答里的 1904×672：车机的首帧校验过得去，画面一帧不拒。
    func testThePhoneRendersAtTheSizeTheCarAskedForAndTheCarShowsIt() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.phone.callAtTheAnnouncedSize()
        XCTAssertEqual(call.width, 1904, "接收端报给手机的宽，是车机应答里的宽")
        XCTAssertEqual(call.height, 672)

        try await call.sendFrame()
        try await call.sendFrame()
        try await call.sendFrame()
        // 车机显示的：一个关键帧（前面带着开流时那份参数集）、两个增量帧。那份单独的参数集宿不发。
        try await rig.shown(atLeast: 3, "开头三帧")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "尺寸对得上，首帧校验一帧不拒")
        let timeline = await rig.timeline()
        XCTAssertEqual(timeline.first, "应答 1904×672")
        XCTAssertTrue(timeline.contains("关键帧 1904×672"), "车机读到的编码尺寸就是它要的：\(timeline)")
        try await rig.finish("按车机的尺寸出图")
    }

    /// 司机在车机上切到别的界面、再切回来：车机把画面那两条口重新连上，播放器是新建的，第一帧重新校验。
    /// 本用例中脚本手机在画面静止时不发帧，接收端向它要关键帧时，脚本手机给的关键帧不带参数集。
    /// 车机要能接着出画面。
    func testTheCarComingBackFromAnotherScreenShowsThePictureAgain() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.phone.callAtTheAnnouncedSize()
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.shown(atLeast: 2, "切走之前")
        try await rig.nothingOnTheWay(call, "切走之前")

        await rig.car.goToBackground(announceAfter: .milliseconds(0))
        let shownBefore = await rig.car.recorder.videoCount()
        let rejectedBefore = await rig.car.mirror.rejectedFrames
        let sentBefore = call.framesSent
        await rig.car.returnToForeground()

        // 手机这头：被要了关键帧就出一个（不带参数集）；之后画面动了两下。
        // 车机多显示出来的那一帧可能是宿补发的旧关键帧，那时手机还没被要到：等手机确实把要的那个关键帧发出去了，
        // 再让画面动。不然两帧增量帧排到新关键帧前面，宿照规矩丢掉，车机永远等不到下面那个帧数。
        // 开头那个关键帧刚到的一秒里要的先不发、满一秒那一刻补发（`KeyframeChaser`）；这里的钟不自己走，边等边拨，
        // 拨过那一秒就停。
        let steps = rig.clock.steps(of: .milliseconds(100), upTo: Self.untilThePostponedAskIsDue)
        try await waitUntil("切回来之后手机被要了关键帧、发出去了") {
            steps.next()
            return call.framesSent > sentBefore
        }
        try await rig.shown(atLeast: shownBefore + 1, "切回来之后")
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.shown(atLeast: shownBefore + 3, "切回来之后画面动了")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, rejectedBefore, "播放器重建之后的第一帧过得了首帧校验")
        XCTAssertEqual(rig.log.count("connecting(1)"), 0, "切到别的界面再回来不是重连")
        try await rig.finish("车机切走再回来")
    }

    /// 车机不声不响地把画面那两条口重新连一遍（画面的口卡住之后只重建画面时就是这样，来电时车机把投屏
    /// 挪到另一块屏也是）：业务口没断、不算重连，但播放器是新建的。同样要能接着出画面。
    func testTheCarReopeningThePictureConnectionsShowsThePictureAgain() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.phone.callAtTheAnnouncedSize()
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.shown(atLeast: 2, "重连画面的口之前")
        try await rig.nothingOnTheWay(call, "重连画面的口之前")

        let shownBefore = await rig.car.recorder.videoCount()
        let rejectedBefore = await rig.car.mirror.rejectedFrames
        let sentBefore = call.framesSent
        await rig.car.reopenMirror()
        // 和「切走再回来」那一条一样：车机多显示出来的那一帧可能是宿补发的旧关键帧，那时手机还没被要到。等手机
        // 确实把要的那个关键帧发出去了，再让画面动——不然增量帧排到新关键帧前面，宿照规矩丢掉，车机等不到下面
        // 那个帧数（把接收端里的空当撑开连跑时撞到的就是这个先后）。
        let steps = rig.clock.steps(of: .milliseconds(100), upTo: Self.untilThePostponedAskIsDue)
        try await waitUntil("画面的口重新连上之后手机被要了关键帧、发出去了") {
            steps.next()
            return call.framesSent > sentBefore
        }
        try await rig.shown(atLeast: shownBefore + 1, "画面的口重新连上之后")
        try await call.sendFrame()
        try await rig.shown(atLeast: shownBefore + 2, "之后画面动了")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, rejectedBefore, "播放器重建之后的第一帧过得了首帧校验")
        XCTAssertEqual(rig.log.count("connecting(1)"), 0, "只重建画面不是重连")
        try await rig.finish("车机重新连画面的口")
    }

    /// 车机换了一档布局（司机拉了分屏：之后它按另一个尺寸要画面），会话重连时协商出来的尺寸和原来不一样。
    /// CarPlay 的画面尺寸是手机在这一通开头从接收端问来的，中途改不了：这次投屏以
    /// 「协商失败」结束，不留着一条尺寸对不上、车机一帧都不显示的会话。重新开始投屏，接收端报给手机的就是
    /// 新尺寸，车机照常出画面。
    ///
    /// 这条用例把编排器这一层的行为钉住。「自动按新尺寸重来」做在上面一层：控制器看到这样结束，会对同一台
    /// 接收端重新开始一次（新建内容源，手机重新连），见 `CarPlayToCarThroughControllerTests`。
    func testTheCarSwitchingToAnotherPictureSizeEndsTheCastAndTheNextOneUsesTheNewSize() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.phone.callAtTheAnnouncedSize()
        XCTAssertEqual([call.width, call.height], [1904, 672])
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.shown(atLeast: 2, "换布局之前")

        // 车机换成另一档布局，然后把会话断掉重来（真车机只在连接开头说一次它要多大）。
        rig.car.setRequestedSize(width: 1280, height: 720)
        let (run, clock) = (rig.run, rig.clock)
        let dropped = clock.scheduledCount
        await rig.car.dropSession()
        try await clock.firingZeroBackoffs(since: dropped, "这次投屏结束") { run.isDone }
        guard case .negotiationFailed(let why)? = run.error as? ProtocolError else {
            return XCTFail("应当以协商失败结束，实际是 \(String(describing: run.error))")
        }
        XCTAssertTrue(why.contains("1904x672") && why.contains("1280x720"), "说清了从多大变成多大：\(why)")
        await rig.source.stop()
        await call.hangUp()

        // 重新开始投屏：手机问到的是新尺寸。
        let rejectedBefore = await rig.car.mirror.rejectedFrames
        let shownBefore = await rig.car.recorder.videoCount()
        let second = rig.castAgain()
        let log = rig.log
        let drift = clock.slowDrift()
        try await waitUntil("第二次投屏和车机握完手") {
            drift.next()
            return log.count("streaming") >= 2 || second.isDone
        }
        XCTAssertNil(second.error)
        let again = try await rig.phone.callAtTheAnnouncedSize()
        XCTAssertEqual([again.width, again.height], [1280, 720], "接收端报给手机的是车机现在要的尺寸")
        try await again.sendFrame()
        try await again.sendFrame()
        try await rig.shown(atLeast: shownBefore + 2, "第二次投屏")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, rejectedBefore, "新尺寸的画面车机认")
        let timeline = await rig.timeline()
        XCTAssertTrue(timeline.contains("关键帧 1280×720"), "车机读到的编码尺寸是新的：\(timeline.suffix(6))")

        second.cancel()
        await rig.source.stop()
        try await waitForWindDown(second, "第二次喊停后收尾")
        await rig.phone.shutdown()
    }

    /// 车机那头把会话整个断掉（接收端进程被杀、车机重启投屏应用），手机重连上去：新会话里车机的播放器
    /// 也是新建的。同样要能接着出画面。
    func testTheCarDroppingTheSessionAndReconnectingShowsThePictureAgain() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.phone.callAtTheAnnouncedSize()
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.shown(atLeast: 2, "断之前")
        try await rig.nothingOnTheWay(call, "断之前")

        let shownBefore = await rig.car.recorder.videoCount()
        let rejectedBefore = await rig.car.mirror.rejectedFrames
        let sentBefore = call.framesSent
        let (log, clock) = (rig.log, rig.clock)
        let dropped = clock.scheduledCount
        await rig.car.dropSession()
        try await clock.firingZeroBackoffs(since: dropped, "重连上了") { log.count("streaming") >= 2 }

        // 新会话向手机要了关键帧、手机发出去了，再让画面动（理由同上面两条：先到车机的那一帧可能是宿补发的
        // 旧关键帧；增量帧抢在新关键帧前面会被宿照规矩丢掉）。
        let steps = clock.steps(of: .milliseconds(100), upTo: Self.untilThePostponedAskIsDue)
        try await waitUntil("重连之后手机被要了关键帧、发出去了") {
            steps.next()
            return call.framesSent > sentBefore
        }
        try await rig.shown(atLeast: shownBefore + 1, "重连之后")
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.shown(atLeast: shownBefore + 3, "重连之后画面动了")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, rejectedBefore, "新会话的第一帧过得了首帧校验")
        XCTAssertEqual(rig.phone.callCount, 1, "手机这头的通话一直是同一通")
        try await rig.finish("车机断了重连")
    }
}
