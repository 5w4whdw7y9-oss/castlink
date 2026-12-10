import CarPlayLoopback
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 车载界面投到亿连车机，从 App 的控制器走：`CastController` → 设置的收紧层 → 编排器 → CarPlay 接收端
/// （`CarPlayLoopbackSource`）与亿连宿 → 虚拟车机（开着首帧校验）。`CarPlayToEasyConnScenarioTests` 看的是
/// 编排器以下那一段的字节规矩；这里看用户这一层：谈成什么格式、界面上是什么状态、出了状况界面怎么说。
///
/// 本用例采用脚本手机与虚拟车机仿真完整控制器链路，各分支状态切换未在真机上逐一复现。
final class CarPlayToCarThroughControllerTests: XCTestCase {
    private static let sourceID = SourceID("carplay.loopback")

    private struct Rig {
        let clock = VirtualClock()
        let wire = InMemoryFabric()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let controller: CastController
        let phone: ScriptedCarPlayPhone

        /// 车机要宽屏车机的半屏 1908×672（应答 1904×672），一直拉帧，开着首帧校验。
        init() {
            let car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                reconnectable: true)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire, notes: notes)
            car.start(env: env)
            let identities = CarPlayIdentities()
            let source = SourceOption(id: CarPlayToCarThroughControllerTests.sourceID) {
                CarPlayLoopbackSource(
                    accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                    accessoryLTPK: identities.accessoryLTPK,
                    knownControllers: [identities.controllerID: identities.controllerLTPK])
            }
            // 再次邀请同一台车机前的冷却不是这里要看的，时钟又不走：关掉。
            controller = CastController(
                CastEnvironment(
                    runtime: env, sinks: [EasyConnReverseSink(inviteCooldown: nil)], sources: [source],
                    store: InMemoryKeyValueStore(),
                    reconnect: ReconnectPolicy(maxReconnects: 4, backoff: .milliseconds(0))))
            self.car = car
            phone = ScriptedCarPlayPhone(fabric: wire, identities: identities, manners: .faithful)
        }

        /// 手填车机的地址投过去，等车机连上、车载界面的接收端听上。返回谈成的格式。
        /// 这时界面上还是「等第一帧」：手机的车载界面还没接上来，一帧画面都没有。
        func cast() async throws -> NegotiatedFormat {
            try await controller.cast(toHost: "car", port: 10930, via: SinkID("easyconn.reverse"))
            return try await waitUntilWaitingForThePhone()
        }

        /// 等到「车机连上了、内容源起来了（这一次投屏的接收端听上了）、还没有画面」。返回谈成的格式。
        func waitUntilWaitingForThePhone(file: StaticString = #filePath, line: UInt = #line) async throws
            -> NegotiatedFormat
        {
            let (controller, notes, clock) = (self.controller, self.notes, self.clock)
            let drift = clock.slowDrift()
            try await waitUntil("车机连上、接收端听上，等手机的车载界面", file: file, line: line) {
                drift.next()
                let snapshot = await controller.snapshot
                if snapshot.lastFailure != nil { return true }
                guard case .starting? = snapshot.session?.phase else { return false }
                return notes.notes(about: "carplay.receiver.listening").count
                    == notes.notes(about: "cast.start").count
            }
            let snapshot = await controller.snapshot
            guard case .starting(let format)? = snapshot.session?.phase else {
                throw WaitTimeout(
                    description: "没投起来：\(String(describing: snapshot.lastFailure))，"
                        + "阶段 \(String(describing: snapshot.session?.phase))")
            }
            return format
        }

        /// 手机的画面到了：界面上这才是在投。
        func waitUntilStreaming(file: StaticString = #filePath, line: UInt = #line) async throws
            -> NegotiatedFormat
        {
            let controller = self.controller
            try await waitUntil("第一帧画面到手，界面显示在投", file: file, line: line) {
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

        func finish() async {
            await controller.stopCasting()
            await phone.shutdown()
        }
    }

    /// 谈成的是车机应答的 1904×672、设置的 60 帧、带声音；手机按这个尺寸出图，车机的首帧校验一帧不拒；
    /// 界面上是在投，发送情况里数得到帧。
    func testTheInCarInterfaceReachesTheCarAtTheSizeTheCarAskedFor() async throws {
        let rig = Rig()
        let format = try await rig.cast()
        XCTAssertEqual(
            format, NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true))
        let session = await rig.controller.snapshot.session
        XCTAssertEqual(session?.source, Self.sourceID)
        XCTAssertEqual(session?.peer.id, "car:10930")

        let call = try await rig.phone.callAtTheAnnouncedSize()
        XCTAssertEqual([call.width, call.height], [1904, 672], "接收端报给手机的就是谈成的尺寸")
        // 手机的画面口连上了，先到的是参数集那条记录：里面没有图像，接收端记下它、不往下交，界面仍然是等第一帧。
        let (controller, notes) = (rig.controller, rig.notes)
        try await waitUntil("参数集那条记录接收端记下了") {
            notes.notes(about: "carplay.receiver.video").contains { $0["event"] == "parameterSets" }
        }
        await controller.refreshThroughput()
        let waiting = await controller.snapshot
        XCTAssertEqual(waiting.session?.throughput.totalFrames ?? 0, 0, "参数集不是一帧画面：发送情况里一帧都还没有")
        XCTAssertEqual(waiting.session?.phase, .starting(format), "只有参数集，还不是在投")
        XCTAssertTrue(rig.notes.notes(about: "cast.picture.first").isEmpty, "只有参数集，不算第一帧画面")
        try await call.sendFrame()
        try await call.sendFrame()
        try await call.sendFrame()
        // 车机显示的：一个关键帧（前面带着开流时那份参数集）、两个增量帧。那份单独的参数集宿不发。
        try await rig.shown(atLeast: 3, "开头三帧")
        let streaming = try await rig.waitUntilStreaming()
        XCTAssertEqual(streaming, format, "画面到了才是在投，格式还是谈成的那个")
        let firstPicture = try XCTUnwrap(rig.notes.notes(about: "cast.picture.first").first)
        XCTAssertEqual(firstPicture["keyframe"], "true", "记的第一帧画面是那个关键帧，不是参数集")
        XCTAssertEqual(rig.notes.notes(about: "cast.picture.first").count, 1)
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "尺寸对得上，首帧校验一帧不拒")

        await rig.controller.refreshThroughput()
        let snapshot = await rig.controller.snapshot
        XCTAssertGreaterThanOrEqual(snapshot.session?.throughput.totalFrames ?? 0, 3)
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(snapshot.session?.reconnects, 0)
        await rig.finish()
    }

    /// 车机换成另一档布局、把会话断掉重来：车载界面的源不能在投屏中途换尺寸，控制器自己重新开始一次。
    /// 界面上不是失败页；手机的车载界面重新接上来，问到的是车机现在要的尺寸，车机照常出画面。
    func testTheCarSwitchingLayoutRestartsTheCastAtTheNewSize() async throws {
        let rig = Rig()
        _ = try await rig.cast()
        let call = try await rig.phone.callAtTheAnnouncedSize()
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.shown(atLeast: 2, "换布局之前")
        let (rejectedBefore, shownBefore) = await (
            rig.car.mirror.rejectedFrames, rig.car.recorder.videoCount()
        )

        rig.car.setRequestedSize(width: 1280, height: 720)
        let (controller, clock, notes) = (rig.controller, rig.clock, rig.notes)
        let dropped = clock.scheduledCount
        await rig.car.dropSession()
        try await clock.firingZeroBackoffs(since: dropped, "控制器重新开始了一次") {
            notes.notes(about: "cast.start").count == 2
        }
        let renegotiated = try await rig.waitUntilWaitingForThePhone()
        let wanted = NegotiatedFormat(width: 1280, height: 720, fps: 60, videoCodec: .h264, hasAudio: true)
        XCTAssertEqual(renegotiated, wanted, "按车机现在要的尺寸重新开始")
        let restarted = await controller.snapshot
        XCTAssertNil(restarted.lastFailure, "不是失败")
        XCTAssertEqual(restarted.session?.phase, .starting(wanted), "新的这一次还没有画面：等第一帧")
        XCTAssertEqual(notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format"])
        await call.hangUp()

        // 手机的车载界面重新接上来：接收端报给它的是车机现在要的尺寸。
        let again = try await rig.phone.callAtTheAnnouncedSize()
        XCTAssertEqual([again.width, again.height], [1280, 720])
        try await again.sendFrame()
        try await again.sendFrame()
        try await rig.shown(atLeast: shownBefore + 2, "重新开始之后")
        let streaming = try await rig.waitUntilStreaming()
        XCTAssertEqual(streaming, wanted)
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, rejectedBefore, "新尺寸的画面车机认")
        let timeline = await rig.car.mirror.videoTimeline
        XCTAssertTrue(timeline.contains("关键帧 1280×720"), "车机读到的编码尺寸是新的：\(timeline.suffix(6))")
        await rig.finish()
    }
}
