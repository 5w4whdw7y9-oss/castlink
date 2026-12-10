import BinaryPlist
import CarPlayCrypto
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback

/// CarPlay 回环内容源在各种故障下的表现。这条路上出事的是「手机」这一头（iPhone 的 CarPlay 连进我们的
/// 接收端）：握手到一半断了、推流中消失又回来、连上来却什么都不说。应当做到：
/// - 一次没打通的连接不耽误下一次：手机重拨，照样出画面，从关键帧开始；
/// - 手机走了，投屏不结束（车机那头还连着），手机回来就接着出画面；
/// - 喊停在哪一步都限时返回，收尾之后什么都不剩；
/// - 手指状态不带到下一次通话里；
/// - 同一通电话里手机只停画面再重新起（锁屏、解锁）不是换通话；第一通没挂又来一通，新的顶上；
/// - 事件通道上手机发来的请求有人答；连接上的事报给上层。
///
/// 接收端经 `CallDesk` 按通话生命周期管理多轮接入与重拨，上述故障与恢复性质均由本组用例验证。
/// 本组用例使用脚本手机（`ScriptedCarPlayPhone`），照参考实现的次序连，仿真各类断连与故障时序，未在真机上逐一复现。
final class CarPlaySourceFaultScenarioTests: XCTestCase {
    /// 脚本手机按可摆布的接收端协商出的尺寸出图。
    private static let width = 1280
    private static let height = 720
    /// 手机连进来的三条连接，在产品这一侧的名字。
    private static let control = "←carplay-receiver:7000"
    private static let event = "←carplay-receiver:7200"
    private static let media = "←carplay-receiver:7100"

    private struct Rig {
        let world: FaultWorld
        let identities = CarPlayIdentities()
        let source: CarPlayLoopbackSource
        let sink = StagedSink()
        let log = SessionLog()
        let phone: ScriptedCarPlayPhone
        let run: Outcome<Void>

        init(seed: UInt64 = 1, prepare: (FaultWorld) -> Void = { _ in }) {
            self.init(seed: seed, authSetup: nil, manners: ScriptedCarPlayPhone.Manners(), preparing: prepare)
        }

        /// - Parameters:
        ///   - authSetup: 接收端的配件认证回调（nil 就是没有这一步的接收端）。
        ///   - manners: 手机的做派。
        ///   - maxReconnects: 车机那头的会话断了之后编排器最多重连几次（默认不重连）。
        init(
            authSetup: (@Sendable (Data) throws -> Data)? = nil, manners: ScriptedCarPlayPhone.Manners,
            maxReconnects: Int = 0
        ) {
            self.init(
                seed: 1, authSetup: authSetup, manners: manners, maxReconnects: maxReconnects,
                preparing: { _ in })
        }

        private init(
            seed: UInt64, authSetup: (@Sendable (Data) throws -> Data)?,
            manners: ScriptedCarPlayPhone.Manners, maxReconnects: Int = 0,
            preparing prepare: (FaultWorld) -> Void
        ) {
            let world = FaultWorld(seed: seed)
            prepare(world)
            let identities = self.identities
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: [identities.controllerID: identities.controllerLTPK], authSetup: authSetup)
            let (sink, log, env) = (self.sink, self.log, world.env)
            let peer = sink.peer
            self.world = world
            self.source = source
            phone = ScriptedCarPlayPhone(fabric: world.wire, identities: identities, manners: manners)
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: maxReconnects,
                    onEvent: { log.record($0) })
            }
        }

        /// 等到内容源起来（接收端的几个口都在听了）。
        func ready() async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("内容源启动、接收端开始监听") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        }

        var session: StagedSession { sink.sessions[0] }

        /// - Parameter stepNanos: 这一次握手每一步等应答等多久；不给就用手机的默认值（给得宽）。
        func call(stepNanos: UInt64? = nil) async throws -> ScriptedCarPlayPhone.Call {
            try await phone.call(
                width: CarPlaySourceFaultScenarioTests.width, height: CarPlaySourceFaultScenarioTests.height,
                stepNanos: stepNanos)
        }

        func stop(file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            // 喊停返回的那一刻（不是「过一会儿」）：监听口都关了，每条连接都关过了。
            let census = world.faults.census
            XCTAssertEqual(census.listeners, 0, "喊停返回时还有监听口开着", file: file, line: line)
            XCTAssertEqual(
                census.unclosedLinks, 0, "喊停返回时还有连接没关：\(world.faults.leftovers())", file: file, line: line)
            let (run, sink, log, notes) = (self.run, self.sink, self.log, world.notes)
            try await waitForWindDown(run, file: file, line: line) {
                // 编排器收尾的次序是：发帧任务停 → 拆会话 → 等几个旁听的任务 → 再停一次内容源 → 返回。
                let reported = notes.notes(about: "carplay.receiver").suffix(6).map {
                    "\($0["event"] ?? "?")#\($0["call"] ?? "?")"
                }
                return "会话拆了没有 \(sink.sessions.map(\.isTornDown))；进度 \(log.events.suffix(6))；"
                    + "接收端最后报的 \(reported)"
            }
        }

        func finish(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            try await stop(file: file, line: line)
            await phone.shutdown()
            await world.assertNothingLeftBehind(what, file: file, line: line)
        }
    }

    /// 等接收端再收到 `more` 帧画面，并核对至今的画面都解得出来。
    private func assertPicture(
        _ rig: Rig, atLeast count: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let session = rig.session
        do {
            try await waitUntil("\(what)：收到 \(count) 帧画面", file: file, line: line) {
                session.frames.count >= count
            }
        } catch {
            // 是慢还是卡住：把到手的帧数和接收端报过的事一起打出来（报了「画面起来」而帧数不动，就是卡住）。
            let reported = rig.world.notes.notes(about: "carplay.receiver").map {
                "\($0["event"] ?? "?")#\($0["call"] ?? "?")"
            }
            XCTFail(
                "\(what)：等 \(count) 帧，到手 \(session.frames.count) 帧；接收端报过：\(reported.suffix(12))",
                file: file, line: line)
            throw error
        }
        let frames = session.frames
        XCTAssertTrue(
            frames.firstIsKeyframe && frames.isClean, "\(what)：\(frames.summary)", file: file, line: line)
    }

    // MARK: 没有故障时

    func testCleanCallStreamsPictureAndTouchesAndLeavesNothingBehind() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        call.startStreaming()
        try await assertPicture(rig, atLeast: 40, "正常通话")
        XCTAssertEqual(rig.session.parameterSetOnlyUnits, 0, "开流时的参数集记录不单独成帧：记着，补在关键帧前面")

        rig.session.touchDown(slot: 0)
        try await waitUntil("触控经事件口到达手机") { call.touchReports.count == 1 }
        XCTAssertEqual(call.touchReports[0].count, 12, "一份报告带全两指状态")
        XCTAssertEqual(call.touchReports[0][1], 1, "第一指按下")

        try await rig.finish("正常通话后喊停")
        XCTAssertEqual(rig.log.events, ["connecting(0)", "connected", "streaming"])
    }

    /// 第一段 SETUP 的应答里说这一通用上的功能：分屏区；谈成 H.265 时多一项 `hevc`——没有它手机不按 H.265
    /// 出画面（读参考实现得出；H.265 路径真机上没验过）。
    /// 报给手机的这块屏，像素之外的那几样由构造时给的那一份定：物理上多宽（高按像素的宽高比算）、带不带
    /// 安全区、第一段 SETUP 里答应启用哪些功能。手机按物理尺寸定界面画多大、拉不拉伸（真机系统日志里读到的），
    /// 所以这几样要报得出去、记得下来。不给就是原来的样子：宽 200 毫米、带安全区、只答应分屏区。
    func testTheDeclaredScreenIsTheOneTheSourceWasBuiltWith() async throws {
        struct Expected {
            let display: CarPlayDisplayDeclaration?
            let width: BinaryPlist.Value
            let height: BinaryPlist.Value
            let safeArea: Bool
            let features: [String]
            /// 那一笔记录里毫米数那一段。
            let noted: String
            /// 屏幕那一项顶层有没有角上遮罩的开关。
            var cornerMasks = false
        }
        let custom = CarPlayDisplayDeclaration(
            widthPhysicalMM: 362, declaresSafeArea: false, enabledFeatures: ["viewAreas", "cornerMasks"])
        let cases = [
            Expected(
                display: nil, width: .integer(200), height: .integer(113), safeArea: true,
                features: ["viewAreas"], noted: "widthMM=200 heightMM=113 safeArea=1"),
            Expected(
                display: custom, width: .integer(362), height: .integer(204), safeArea: false,
                features: ["viewAreas", "cornerMasks"], noted: "widthMM=362 heightMM=204 safeArea=0"),
            // 带小数的毫米数：手机只认整数（带小数的它直接丢掉小数），所以四舍五入了报，另记给的是多少。
            Expected(
                display: CarPlayDisplayDeclaration(widthPhysicalMM: 361.6), width: .integer(362),
                height: .integer(204), safeArea: true, features: ["viewAreas"],
                noted: "widthMM=362 heightMM=204 safeArea=1 askedMM=361.6"),
            // 报不出去的毫米数（超过 500）：不夹，按默认的 200 报，并记下没照办的那个数。
            Expected(
                display: CarPlayDisplayDeclaration(widthPhysicalMM: 1000), width: .integer(200),
                height: .integer(113), safeArea: true, features: ["viewAreas"],
                noted: "widthMM=200 heightMM=113 safeArea=1 refusedMM=1000"),
            // 高另外给：按给的报，不从宽算（318 × 1080 ÷ 1920 是 179）；带小数的四舍五入、另记给的是多少；
            // 报不出去的高当没给、记下来。
            Expected(
                display: CarPlayDisplayDeclaration(widthPhysicalMM: 318, heightPhysicalMM: 120),
                width: .integer(318), height: .integer(120), safeArea: true, features: ["viewAreas"],
                noted: "widthMM=318 heightMM=120 safeArea=1"),
            Expected(
                display: CarPlayDisplayDeclaration(widthPhysicalMM: 241.2, heightPhysicalMM: 135.4),
                width: .integer(241), height: .integer(135), safeArea: true, features: ["viewAreas"],
                noted: "widthMM=241 heightMM=135 safeArea=1 askedMM=241.2 askedHeightMM=135.4"),
            Expected(
                display: CarPlayDisplayDeclaration(widthPhysicalMM: 241, heightPhysicalMM: 0),
                width: .integer(241), height: .integer(136), safeArea: true, features: ["viewAreas"],
                noted: "widthMM=241 heightMM=136 safeArea=1 refusedHeightMM=0"),
            // 角上遮罩：屏幕那一项顶层带开关，安全区不报（给的是带也不报）；想答应的功能里手机没提的那一项
            // 不答（脚本手机照真手机提 14 项，里面有 cornerMasks、没有 notOffered）。
            Expected(
                display: CarPlayDisplayDeclaration(
                    enabledFeatures: ["viewAreas", "notOffered", "cornerMasks"], cornerMasks: true),
                width: .integer(200), height: .integer(113), safeArea: false,
                features: ["viewAreas", "cornerMasks"],
                noted: "widthMM=200 heightMM=113 safeArea=0 cornerMasks=1", cornerMasks: true),
        ]
        for expected in cases {
            let (display, safeArea, features) = (expected.display, expected.safeArea, expected.features)
            let wire = InMemoryFabric()
            let identities = CarPlayIdentities()
            let notes = RecordingNotes()
            let source =
                display.map {
                    CarPlayLoopbackSource(
                        accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                        accessoryLTPK: identities.accessoryLTPK,
                        knownControllers: [identities.controllerID: identities.controllerLTPK], display: $0)
                }
                ?? CarPlayLoopbackSource(
                    accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                    accessoryLTPK: identities.accessoryLTPK,
                    knownControllers: [identities.controllerID: identities.controllerLTPK])
            let env = RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: wire, notes: notes)
            _ = try await source.start(
                prefer: NegotiatedFormat(
                    width: 1920, height: 1080, fps: 60, videoCodec: .h264, hasAudio: false),
                env: env)
            let phone = ScriptedCarPlayPhone(fabric: wire, identities: identities)
            let call = try await phone.callAtTheAnnouncedSize()
            let what = "毫米 \(expected.noted)"
            XCTAssertEqual([call.width, call.height], [1920, 1080], what)
            let screen = try XCTUnwrap(call.announcedDisplay, what)
            XCTAssertEqual(screen["widthPhysical"], expected.width, what)
            XCTAssertEqual(screen["heightPhysical"], expected.height, "\(what)：高按像素的宽高比算")
            guard case .array(let areas)? = screen["viewAreas"], case .dict(let area)? = areas.first else {
                return XCTFail("\(what)：显示区域应有一块：\(screen)")
            }
            XCTAssertEqual(area["safeArea"] != nil, safeArea, "\(what)：带不带安全区")
            XCTAssertEqual(screen["cornerMasks"], expected.cornerMasks ? .bool(true) : nil, "\(what)：角上遮罩的开关")
            XCTAssertNil(area["cornerMasks"], "\(what)：开关在屏幕那一项的顶层，不在显示区域里")
            XCTAssertEqual(area["widthPixels"], .integer(1920), what)
            XCTAssertEqual(call.enabledFeatures, features, what)
            let noted = notes.notes(about: "carplay.receiver.display").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
            XCTAssertEqual(noted, ["call=1 pixels=1920x1080 fps=60 \(expected.noted)"], what)
            await phone.shutdown()
            await source.stop()
        }
    }

    /// 手机在第一段 SETUP 里没列它提议的功能（早先的先后、别的实现）：想答应的照答，不去求交集。
    func testWantedFeaturesAreAnsweredAsIsWhenThePhoneOffersNoList() async throws {
        let wire = InMemoryFabric()
        let identities = CarPlayIdentities()
        let source = CarPlayLoopbackSource(
            accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
            accessoryLTPK: identities.accessoryLTPK,
            knownControllers: [identities.controllerID: identities.controllerLTPK],
            display: CarPlayDisplayDeclaration(enabledFeatures: ["viewAreas", "notOffered"]))
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: wire)
        _ = try await source.start(
            prefer: NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false),
            env: env)
        var manners = ScriptedCarPlayPhone.Manners()
        manners.order = .streamsBeforeRecord
        let phone = ScriptedCarPlayPhone(fabric: wire, identities: identities, manners: manners)
        let call = try await phone.call(width: 1280, height: 720)
        XCTAssertEqual(call.enabledFeatures, ["viewAreas", "notOffered"])
        await phone.shutdown()
        await source.stop()
    }

    func testTheFirstSetupReplyNamesTheFeaturesInUse() async throws {
        for (codec, expected) in [(VideoCodec.h264, ["viewAreas"]), (.h265, ["hevc", "viewAreas"])] {
            let wire = InMemoryFabric()
            let identities = CarPlayIdentities()
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: [identities.controllerID: identities.controllerLTPK])
            let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: wire)
            _ = try await source.start(
                prefer: NegotiatedFormat(
                    width: 1280, height: 720, fps: 30, videoCodec: codec, hasAudio: false),
                env: env)
            let phone = ScriptedCarPlayPhone(fabric: wire, identities: identities)
            let call = try await phone.call(width: 1280, height: 720)
            XCTAssertEqual(call.enabledFeatures, expected, "谈成 \(codec) 时")
            await phone.shutdown()
            await source.stop()
        }
    }

    // MARK: 握手每一步各断一次

    /// 先干净地打通一次，数出三条连接在握手期间各收发了几次；然后每个位置重来：在那个位置把连接断掉
    /// （复位、对端关闭两种断法）。每一次都要求：这次通话限时内有结论；手机重拨能打通，出的画面从关键帧开始、
    /// 一帧不坏；收尾之后什么都不剩。
    func testACallCutAtAnyStepDoesNotStopTheNextOneFromWorking() async throws {
        let baseline = Rig()
        try await baseline.ready()
        let first = try await baseline.call()
        try await first.sendFrame()
        try await assertPicture(baseline, atLeast: 1, "基线")
        let handshake = baseline.world.faults.summary()
        try await baseline.finish("基线")
        XCTAssertEqual(
            handshake.map(\.id.description).sorted(),
            [Self.control, Self.media, Self.event].map { "\($0)#0" }.sorted(), "一次通话用到的连接")

        var points: [(link: LinkID, at: LinkFaults.CutPoint)] = []
        for link in handshake {
            points.append((link.id, .immediately))
            for index in 0..<link.sends { points.append((link.id, .beforeSend(index))) }
            for index in 0..<link.receives { points.append((link.id, .beforeReceive(index))) }
        }
        XCTAssertGreaterThanOrEqual(points.count, 12, "握手里至少有这么多个可以断的位置：\(handshake)")

        for style in [LinkFaults.CutStyle.reset, .peerClosed] {
            for point in points {
                let what = "\(style) @ \(point.link) \(point.at)"
                let rig = Rig { world in
                    world.faults.inject(.cut(style, point.at), on: .exactly(point.link))
                }
                try await rig.ready()
                // 被断的这一次，等不到应答就是结论：每一步只等 0.3 秒。重拨那一次照常等（机器忙的时候一步可能不止 0.3 秒）。
                let attempt = Outcome { () -> ScriptedCarPlayPhone.Call in
                    let call = try await rig.call(stepNanos: 300_000_000)
                    // 断点落在握手之后的话，这里接着发几帧，让断点有机会生效。
                    for _ in 0..<5 { try await call.sendFrame() }
                    return call
                }
                try await waitUntil("\(what)：这次通话应在限时内有结论") { attempt.isDone }
                if let call = attempt.take() { await call.hangUp() }
                XCTAssertFalse(rig.run.isDone, "\(what)：一次没打通的通话不该让投屏结束")

                // 手机重拨，这次不带故障。
                rig.world.faults.clearFaults()
                let before = rig.session.frames.count
                let retry = Outcome { try await rig.call() }
                try await waitUntil("\(what)：重拨应在限时内有结论", timeoutSeconds: 60) { retry.isDone }
                guard let call = retry.take() else {
                    XCTFail("\(what)：重拨没打通：\(retry.error.map { "\($0)" } ?? "?")")
                    try await rig.finish(what)
                    continue
                }
                call.startStreaming()
                try await assertPicture(rig, atLeast: before + 20, "\(what)，重拨之后")
                try await rig.finish("\(what)，重拨再停之后")
            }
        }
    }

    // MARK: 推流中手机消失

    /// 手机走了（三条连接都断）再回来：投屏不结束，车机那头的会话还是原来那条；手机回来后接着出画面，
    /// 从关键帧开始。
    func testThePhoneLeavingMidStreamAndComingBackResumesFromAKeyframe() async throws {
        let rig = Rig()
        try await rig.ready()
        let first = try await rig.call()
        first.startStreaming()
        try await assertPicture(rig, atLeast: 20, "手机走之前")

        await first.hangUp()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(rig.run.isDone, "手机走了，投屏不该结束")
        XCTAssertFalse(rig.session.isTornDown, "车机那头的会话不该被拆")
        let before = rig.session.frames.count

        let second = try await rig.call()
        second.startStreaming()
        try await assertPicture(rig, atLeast: before + 20, "手机回来之后")
        XCTAssertEqual(rig.sink.sessions.count, 1, "车机那头始终是同一条会话")
        try await rig.finish("手机走了又回来")
    }

    /// 个数是记录里读到的（74 条流里 72 条不带画面的单元数为 `2 × 关键帧数 − 1`：开流一份，之后每多一个关键帧多两份）；
    /// 先后怎么排没有记录能证；这里脚本手机按「参数集 → 两帧增量帧 → 参数集 → 关键帧」排是我们自己定的一种排法，用来测这种排法下不出错。
    /// 单独来的参数集不是画面：不往下交，更不能标成关键帧——下游等关键帧的地方（重连之后、换尺寸之后、丢过帧
    /// 之后）会被它放行，接着收到的是没处接的增量帧。交下去的每一帧都有画面，「关键帧」只标在真关键帧上，
    /// 每个关键帧前面带着参数集。
    func testParameterSetsArrivingAloneMidStreamAreRememberedAndNeverHandedOnAsKeyframes() async throws {
        var manners = ScriptedCarPlayPhone.Manners()
        manners.bareKeyframes = true
        manners.resendsParameterSetsAroundKeyframes = true
        let rig = Rig(manners: manners)
        try await rig.ready()
        let call = try await rig.call()
        let session = rig.session
        // 关键帧 0、增量帧 1、2。
        for _ in 0..<3 { try await call.sendFrame() }
        try await waitUntil("开头三帧到了车机那头") { session.frames.count == 3 }
        session.requestKeyframe()
        try await waitUntil("要关键帧的话到了手机") { call.keyframeRequests == 1 }
        // 参数集、增量帧 3；增量帧 4；参数集、关键帧 5；增量帧 6。
        for _ in 0..<4 { try await call.sendFrame() }
        try await waitUntil("后四帧到了车机那头") { session.frames.count == 7 }

        let frames = session.frames
        XCTAssertEqual(frames.sequences, Array(0...6), "七帧画面一帧不少、次序不变")
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "每个关键帧都带着参数集、增量帧都接得上：\(frames.summary)")
        XCTAssertEqual(session.parameterSetOnlyUnits, 0, "单独来的参数集没有往下交")
        XCTAssertEqual(
            session.keyframeFlags, [true, false, false, false, false, true, false],
            "「关键帧」只标在真带关键帧画面的那两帧上")

        await call.hangUp()
        let notes = rig.world.notes
        try await waitUntil("画面连接收场记了一笔") {
            notes.notes(about: "carplay.receiver.video").contains { $0["event"] == "ended" }
        }
        let ended = try XCTUnwrap(
            notes.notes(about: "carplay.receiver.video").last { $0["event"] == "ended" })
        // 记的是手机发来了什么：三条参数集记录（开流一条、中途两条）照数。
        XCTAssertEqual(
            [ended["units"], ended["pictures"], ended["keyframes"], ended["nalTypes"]],
            ["10", "7", "2", "1:5,5:2,7:3,8:3"])
        try await rig.finish("参数集中途单独来")
    }

    /// 车机那头的会话断了重连，脚本手机按我们自己定的那种排法来（`resendsParameterSetsAroundKeyframes`；
    /// 记录里个数读得到，先后读不到）：新会话要的那个关键帧到之前，先来的是一份参数集和两帧增量帧。
    /// 新会话收到的第一帧必须是那个真关键帧——被那份参数集放行的话，车机先收到的是没处接的增量帧
    /// （真解码器会花屏；亿连车机的首帧校验直接不认）。
    func testAfterAReconnectTheFirstPictureIsARealKeyframeEvenWhenParameterSetsComeFirst() async throws {
        var manners = ScriptedCarPlayPhone.Manners()
        manners.bareKeyframes = true
        manners.resendsParameterSetsAroundKeyframes = true
        let rig = Rig(manners: manners, maxReconnects: 2)
        try await rig.ready()
        let call = try await rig.call()
        call.startStreaming()
        try await assertPicture(rig, atLeast: 10, "重连之前")

        let sink = rig.sink
        rig.session.reportClosed()
        try await waitUntil("重连出了第二条会话") { sink.sessions.count == 2 }
        let second = sink.sessions[1]
        try await waitUntil("新会话上来了画面") { second.frames.count >= 10 }
        let frames = second.frames
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "新会话的第一帧得是真关键帧：\(frames.summary)")
        XCTAssertEqual(second.keyframeFlags.first, true)
        XCTAssertEqual(second.parameterSetOnlyUnits, 0, "单独来的参数集没有往下交")
        XCTAssertGreaterThanOrEqual(call.keyframeRequests, 1, "新会话向手机要过关键帧")
        try await rig.finish("按自己定的排法重连")
    }

    /// 手指按着的时候手机走了：下一次通话从「没有手指按着」开始，不把上一次的按下带进来。
    func testAFingerHeldWhenThePhoneLeavesIsNotCarriedIntoTheNextCall() async throws {
        let rig = Rig()
        try await rig.ready()
        let first = try await rig.call()
        try await first.sendFrame()
        rig.session.touchDown(slot: 0)
        try await waitUntil("按下到达手机") { first.touchReports.count == 1 }
        await first.hangUp()

        let second = try await rig.call()
        try await second.sendFrame()
        rig.session.touchDown(slot: 1)
        try await waitUntil("新通话里的按下到达手机") { !second.touchReports.isEmpty }
        let report = try XCTUnwrap(second.touchReports.last)
        XCTAssertEqual(report[7], 1, "第二指按下")
        XCTAssertEqual(report[1], 0, "第一指是上一次通话里按下的，这一次不该还算按着")
        try await rig.finish("按着手指时手机走了")
    }

    /// 手机一次没打通就放弃、重拨了；先前那条控制连接上它发过的验证消息被网络压了一会儿，等到了接收端，
    /// 新的一通已经在出画面。迟到的那条连接验证得过，但它是手机不要了的：不能把正在通的这一通顶掉——
    /// 画面照出，不报换通话，那条连接被关掉。
    ///
    /// （在机器很忙的时候撞到过：接收端处理先前那条连接比手机重拨还慢，结果新的一通刚接通就被拆了，
    /// 手机那头还以为通着，画面一帧都到不了。）
    func testAnAbandonedCallWhoseVerificationArrivesLateDoesNotTakeOverTheLiveOne() async throws {
        typealias Event = CarPlayLoopbackSource.ReceiverEvent
        // 手机第一次打到「发出验证的最后一步」之前停一下，等用例把那条连接的网络断掉。
        let (atLastStep, goOn, armed) = (OneShotSignal(), OneShotSignal(), Locked(true))
        var manners = ScriptedCarPlayPhone.Manners()
        manners.beforeStep = { step in
            guard step == "pair-verify M4" else { return }
            let first = armed.update { armed -> Bool in
                defer { armed = false }
                return armed
            }
            guard first else { return }
            atLastStep.fire()
            _ = await goOn.wait()
        }
        let rig = Rig(manners: manners)
        let seen = Locked<[Event]>([])
        rig.source.observeReceiver { event in seen.update { $0.append(event) } }
        try await rig.ready()

        let abandoned = Outcome { try await rig.call(stepNanos: 300_000_000) }
        _ = await atLastStep.wait()
        let stale = try XCTUnwrap(
            rig.world.faults.links(.accepted("carplay-receiver:7000", ordinal: 0)).first)
        stale.beginOutage()
        goOn.fire()
        try await waitUntil("第一次：手机等不到验证的应答，放弃") { abandoned.isDone }
        XCTAssertNil(abandoned.value)
        XCTAssertEqual(seen.value, [], "验证消息还压在路上：接收端这头还没有通话")

        // 重拨：接通、出画面。
        let live = try await rig.call()
        live.startStreaming()
        try await assertPicture(rig, atLeast: 20, "重拨接通之后")
        try await waitUntil("重拨的这一通报了开始、事件通道、画面") { seen.value.count == 3 }
        XCTAssertEqual(seen.value.first, .callStarted(call: 1))

        // 网络把压着的东西放出来：先前那条连接的验证消息、连同手机关掉它的那一下，这才到接收端。
        let before = rig.session.frames.count
        await stale.endOutage()
        let faults = rig.world.faults
        try await waitUntil("先前那条控制连接被接收端关掉") {
            faults.summary().first { $0.id.description == "\(Self.control)#0" }?.fate != .open
        }
        try await assertPicture(rig, atLeast: before + 40, "迟到的验证之后，正在通的这一通照常出画面")
        XCTAssertEqual(seen.value.count, 3, "没有换通话，也没有哪一样断了：\(seen.value)")
        let notes = rig.world.notes
        try await waitUntil("先前那条连接收场时记的是「来晚了」") {
            notes.notes(about: "carplay.receiver.control").contains {
                $0["event"] == "ended" && $0["why"] == "superseded" && $0["call"] == "-"
            }
        }
        XCTAssertFalse(rig.run.isDone)
        rig.session.touchDown(slot: 0)
        try await waitUntil("触控还是送到正在通的这部手机") { live.touchReports.count == 1 }
        try await rig.finish("迟到的验证之后")
    }

    // MARK: 同一通电话里的事

    /// 同一通电话里手机把画面停掉再重新起（锁屏、解锁）：控制连接没断，这不是换通话。
    /// 停着的时候投屏不结束、触控照样到手机；重新起之后接着出画面，从关键帧开始。
    /// 不先停、直接再 SETUP 一次（换了流号）也一样：新连进来的媒体连接顶掉旧的。
    func testThePhoneStoppingAndRestartingTheVideoOnTheSameCallKeepsStreaming() async throws {
        typealias Event = CarPlayLoopbackSource.ReceiverEvent
        let rig = Rig()
        let seen = Locked<[Event]>([])
        rig.source.observeReceiver { event in seen.update { $0.append(event) } }
        try await rig.ready()
        let call = try await rig.call()
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "停之前")

        try await rig.phone.stopVideo(call)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(rig.run.isDone, "画面停了，投屏不该结束")
        XCTAssertFalse(rig.session.isTornDown)
        rig.session.touchDown(slot: 0)
        try await waitUntil("画面停着的时候触控照样到手机") { call.touchReports.count == 1 }

        var before = rig.session.frames.count
        try await rig.phone.startVideoAgain(call, streamID: 900)
        call.startStreaming()
        try await assertPicture(rig, atLeast: before + 20, "重新起之后")
        XCTAssertEqual(rig.session.parameterSetOnlyUnits, 0, "重新起的时候又来了一份参数集：照样不单独成帧")

        // 不先停，直接换一个流号再起一次。旧的媒体连接被接收端关掉，手机那头的发帧会断一下。
        // 上层看到的是「画面停了」一次、「画面起来」一次：旧连接随后读到头，不再报一遍。
        try await waitUntil("重新起的那一次报了「画面起来」") { seen.value.last == .videoStarted(call: 1) }
        let reportedBefore = seen.value.count
        try await rig.phone.startVideoAgain(call, streamID: 901)
        before = rig.session.frames.count
        call.startStreaming()
        try await assertPicture(rig, atLeast: before + 20, "换流号再起之后")
        XCTAssertEqual(rig.session.parameterSetOnlyUnits, 0)
        try await waitUntil("换流号的那一下报了停、又报了起") { seen.value.count >= reportedBefore + 2 }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(
            Array(seen.value.dropFirst(reportedBefore)), [.videoStopped(call: 1), .videoStarted(call: 1)],
            "换流号顶掉旧画面：停一次、起一次")

        rig.session.touchDown(slot: 1)
        try await waitUntil("事件通道一直是原来那条") { call.touchReports.count == 2 }
        XCTAssertEqual(call.touchReports[1][1], 1, "第一指还按着：同一通电话，手指状态没有清")
        XCTAssertEqual(rig.phone.callCount, 1, "自始至终是同一通电话")
        XCTAssertEqual(rig.sink.sessions.count, 1)
        try await rig.finish("同一通里画面停了再起")
    }

    /// 手机只说「画面这一路停了」（TEARDOWN 点名画面），自己那条媒体连接却没关、还接着发：接收端照它说的办——
    /// 画面那一路停掉（连接由接收端关掉、报「画面停了」），之后那条连接上来的东西不算数；通话还在，
    /// 同一通里重新 SETUP 照样出画面。不点名的 TEARDOWN 也把画面停了。
    func testATeardownStopsTheVideoEvenIfThePhoneKeepsItsConnection() async throws {
        typealias Event = CarPlayLoopbackSource.ReceiverEvent
        let rig = Rig()
        let seen = Locked<[Event]>([])
        rig.source.observeReceiver { event in seen.update { $0.append(event) } }
        try await rig.ready()
        let call = try await rig.call()
        try await call.sendFrame()
        try await call.sendFrame()
        try await assertPicture(rig, atLeast: 2, "停之前")

        try await rig.phone.stopStreams(call, types: [110])
        XCTAssertEqual(seen.value.last, .videoStopped(call: 1), "TEARDOWN 的应答回来时已经报了「画面停了」")
        let faults = rig.world.faults
        XCTAssertEqual(
            faults.summary().first { $0.id.description == "\(Self.media)#0" }?.fate, .closedLocally,
            "媒体连接由接收端关掉")
        for _ in 0..<5 { try? await call.sendFrame() }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.session.frames.count, 2, "说了停之后那条连接上来的画面不算数")
        XCTAssertFalse(seen.value.contains(.callEnded(call: 1)), "通话还在")

        try await rig.phone.startVideoAgain(call, streamID: 501)
        try await call.sendFrame()
        try await call.sendFrame()
        try await assertPicture(rig, atLeast: 4, "同一通里重新起")
        XCTAssertEqual(seen.value.last, .videoStarted(call: 1))

        // 不点名：全部的流都停。
        try await rig.phone.stopStreams(call, types: nil)
        XCTAssertEqual(seen.value.last, .videoStopped(call: 1), "不点名的 TEARDOWN 也停画面")
        XCTAssertEqual(
            faults.summary().first { $0.id.description == "\(Self.media)#1" }?.fate, .closedLocally)
        XCTAssertFalse(rig.run.isDone)
        try await rig.finish("手机不关连接的 TEARDOWN 之后")
    }

    /// 喊停之后帧流结束：拿着这条流在读的人读得到头（不只是靠取消把他叫醒）。
    func testStopEndsTheFrameStream() async throws {
        let world = FaultWorld()
        let identities = CarPlayIdentities()
        let source = CarPlayLoopbackSource(
            accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
            accessoryLTPK: identities.accessoryLTPK,
            knownControllers: [identities.controllerID: identities.controllerLTPK])
        let stream = try await source.start(prefer: StagedSession.defaultFormat, env: world.env)
        let reading = Outcome { () -> Int in
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(reading.isDone, "没喊停之前帧流开着")
        await source.stop()
        try await waitForWindDown(reading, "喊停之后帧流读到头")
        XCTAssertEqual(reading.value, 0)
        await world.assertNothingLeftBehind("直接起停一次")
    }

    /// 事件通道上手机自己发来的请求：接收端马上回 200（带着它的 CSeq）。应答和我们发的命令走同一条保序队列，
    /// 交错着来也不乱——乱了手机就解不开，后面的命令一条都到不了。手机对我们命令的应答读掉，不留着。
    func testTheEventChannelAnswersThePhonesOwnRequests() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        try await call.sendFrame()
        try await assertPicture(rig, atLeast: 1, "先出一帧")

        await call.sendEventRequest("POST", "/notify", cseq: 41)
        await call.sendEventRequest("POST", "/notify", cseq: 42, body: Data("hello".utf8))
        try await waitUntil("两个请求都得到了应答") { call.repliesToEventRequests.count == 2 }
        XCTAssertEqual(call.repliesToEventRequests.map(\.statusCode), [200, 200])
        XCTAssertEqual(call.repliesToEventRequests.map { $0.headers.cseq }, [41, 42])

        for round in 0..<20 {
            await call.sendEventRequest("POST", "/notify", cseq: 100 + round)
            rig.session.touchDown(slot: round % 2)
        }
        do {
            try await waitUntil("交错着的 20 个请求、20 次触控都到了") {
                call.repliesToEventRequests.count == 22 && call.touchReports.count == 20
            }
        } catch {
            let reported = rig.world.notes.notes(about: "carplay.receiver").map {
                "\($0["event"] ?? "?")#\($0["call"] ?? "?")"
            }
            XCTFail(
                "手机收到应答 \(call.repliesToEventRequests.count) / 22（CSeq \(call.repliesToEventRequests.map { $0.headers.cseq ?? -1 })），"
                    + "触控 \(call.touchReports.count) / 20；接收端报过：\(reported.suffix(8))")
            throw error
        }
        XCTAssertEqual(call.repliesToEventRequests.dropFirst(2).map { $0.headers.cseq }, Array(100..<120))
        try await rig.finish("事件通道上有来有往")
    }

    /// 第一通还没挂，手机又打来一通（它那头重启了 CarPlay，旧连接还没来得及断）：新的一通顶上来，
    /// 旧的一通名下的连接被接收端关掉；画面、触控都是新的这一通的。
    func testASecondCallWhileTheFirstIsStillUpTakesOver() async throws {
        let rig = Rig()
        try await rig.ready()
        let first = try await rig.call()
        first.startStreaming()
        try await assertPicture(rig, atLeast: 20, "第一通")

        let second = try await rig.call()
        let faults = rig.world.faults
        try await waitUntil("第一通名下的三条连接都被接收端关掉") {
            [Self.control, Self.event, Self.media].allSatisfy { name in
                faults.summary().first { $0.id.description == "\(name)#0" }?.fate == .closedLocally
            }
        }
        first.stopStreaming()
        let before = rig.session.frames.count
        second.startStreaming()
        try await assertPicture(rig, atLeast: before + 20, "第二通顶上来之后")
        rig.session.touchDown(slot: 0)
        try await waitUntil("触控到的是第二通") { second.touchReports.count == 1 }
        XCTAssertEqual(first.touchReports.count, 0)
        XCTAssertFalse(rig.run.isDone)
        XCTAssertEqual(rig.sink.sessions.count, 1, "车机那头始终是同一条会话")

        // 第一通这时才挂（它的连接早就被关了）：不影响第二通。
        await first.hangUp()
        let later = rig.session.frames.count
        try await assertPicture(rig, atLeast: later + 20, "第一通挂了之后")
        rig.session.touchDown(slot: 1)
        try await waitUntil("触控还是到第二通") { second.touchReports.count == 2 }
        try await rig.finish("两通重叠")
    }

    /// 接收端把连接上的事报给上层、并各记一笔：通话开始、事件通道和画面连上；事件通道单独断了（画面还在出）、
    /// 又连上；画面停了、又起；手机挂断。喊停时不报。上层凭这些知道「画面在，但触控送不过去了」这类情形。
    func testTheReceiverReportsWhatHappensToACall() async throws {
        typealias Event = CarPlayLoopbackSource.ReceiverEvent
        let rig = Rig()
        let seen = Locked<[Event]>([])
        rig.source.observeReceiver { event in seen.update { $0.append(event) } }
        try await rig.ready()
        let call = try await rig.call()
        call.startStreaming()
        try await assertPicture(rig, atLeast: 5, "先出画面")
        try await waitUntil("通话开始、事件通道和画面连上都报了") { seen.value.count == 3 }
        XCTAssertEqual(seen.value.first, .callStarted(call: 1))
        XCTAssertEqual(
            Set(seen.value.dropFirst().map { "\($0)" }),
            Set([Event.eventChannelOpened(call: 1), .videoStarted(call: 1)].map { "\($0)" }))

        // 事件通道单独断了：画面照出，但这时的触控送不到手机。
        await rig.phone.closeEventChannel(call)
        try await waitUntil("报了事件通道断了、画面还在") {
            seen.value.last == .eventChannelClosed(call: 1, videoStillUp: true)
        }
        let before = rig.session.frames.count
        try await assertPicture(rig, atLeast: before + 10, "事件通道断着，画面照出")

        // 手机把事件通道重新连上：之后的触控到得了。
        try await rig.phone.reopenEventChannel(call)
        try await waitUntil("报了事件通道又连上") { seen.value.last == .eventChannelOpened(call: 1) }
        let reportsBefore = call.touchReports.count
        rig.session.touchDown(slot: 0)
        try await waitUntil("重新连上之后触控到手机") { call.touchReports.count > reportsBefore }

        // 画面停了、又起。
        try await rig.phone.stopVideo(call)
        try await waitUntil("报了画面停了") { seen.value.last == .videoStopped(call: 1) }
        try await rig.phone.startVideoAgain(call, streamID: 950)
        try await waitUntil("报了画面又起") { seen.value.last == .videoStarted(call: 1) }
        XCTAssertEqual(
            seen.value.dropFirst(3),
            [
                .eventChannelClosed(call: 1, videoStillUp: true), .eventChannelOpened(call: 1),
                .videoStopped(call: 1), .videoStarted(call: 1),
            ])

        // 手机挂断：最后报的是这一通结束（它先关媒体、事件连接，这两样断了也各报一件）。
        await call.hangUp()
        try await waitUntil("报了这一通结束") { seen.value.last == .callEnded(call: 1) }
        XCTAssertEqual(seen.value.filter { $0 == .callEnded(call: 1) }.count, 1)

        // 每件事都记了一笔，次序和报的一样。
        let noted = rig.world.notes.notes(about: "carplay.receiver").map {
            "\($0["event"] ?? "?")#\($0["call"] ?? "?")"
        }
        XCTAssertEqual(noted.count, seen.value.count)
        XCTAssertEqual(noted.first, "callStarted#1")
        XCTAssertEqual(noted.last, "callEnded#1")
        XCTAssertEqual(
            rig.world.notes.notes(about: "carplay.receiver").first { $0["event"] == "eventChannelClosed" }?[
                "videoStillUp"], "1")

        // 再打一通，然后喊停：喊停不报。
        let second = try await rig.call()
        second.startStreaming()
        try await waitUntil("第二通的三件事都报了") {
            Set(seen.value.suffix(3).map { "\($0)" })
                == Set(
                    [Event.callStarted(call: 2), .eventChannelOpened(call: 2), .videoStarted(call: 2)].map {
                        "\($0)"
                    })
        }
        let countBeforeStop = seen.value.count
        try await rig.finish("报事")
        XCTAssertEqual(seen.value.count, countBeforeStop, "喊停时不报")
        rig.source.observeReceiver(nil)
    }

    // MARK: 连上来却不按规矩来

    /// 事件通道上来的东西凑不成报文——一条声称有 5 兆正文的请求灌了一兆多还没完；或者一个 70 KB 还不结束的头：
    /// 这条事件连接不要了（关掉，报给上层），画面照出；手机把事件通道重新连上之后一切照常。
    func testAnEventChannelThatSendsGarbageIsDroppedAndCanBeReopened() async throws {
        typealias Event = CarPlayLoopbackSource.ReceiverEvent
        let rig = Rig()
        let seen = Locked<[Event]>([])
        rig.source.observeReceiver { event in seen.update { $0.append(event) } }
        try await rig.ready()
        let call = try await rig.call()
        call.startStreaming()
        try await assertPicture(rig, atLeast: 5, "先出画面")

        @Sendable func closures() -> Int {
            seen.value.filter { $0 == .eventChannelClosed(call: 1, videoStillUp: true) }.count
        }
        await call.sendEventBytes(
            Data("POST /flood RTSP/1.0\r\nCSeq: 9\r\nContent-Length: 5000000\r\n\r\n".utf8))
        for _ in 0..<20 { await call.sendEventBytes(Data(repeating: 0x41, count: 60_000)) }
        try await waitUntil("灌了一兆多：事件连接被接收端关掉") { closures() == 1 }

        try await rig.phone.reopenEventChannel(call)
        rig.session.touchDown(slot: 0)
        // 手机收到命令是先记下、后回 200，那个 200 和下面发的东西走同一条连接：等它答完再发。不然它会插在
        // 那两段 40 KB 中间——它末尾的空行把「不结束的头部」结束了，接收端读到的是一条完整的请求（头部 40 KB，
        // 没过上限）、照常答，剩下的 40 KB 成了下一条的开头、也没过上限，连接不关（撞到过：整包八路挤三核，
        // 快等 24 轮里 1 轮等满 30 秒）。
        try await waitUntil("重新连上之后触控到手机、手机答完了") {
            call.touchReports.count == 1 && !call.isAnsweringACommand
        }

        await call.sendEventBytes(Data("POST /endless RTSP/1.0\r\nX-Padding: ".utf8))
        for _ in 0..<2 { await call.sendEventBytes(Data(repeating: 0x42, count: 40_000)) }
        try await waitUntil("头部 70 KB 还不结束：事件连接被接收端关掉") { closures() == 2 }

        let before = rig.session.frames.count
        try await assertPicture(rig, atLeast: before + 10, "事件通道被关掉之后画面照出")
        try await rig.phone.reopenEventChannel(call)
        rig.session.touchDown(slot: 1)
        try await waitUntil("再连上之后触控还是到手机") { call.touchReports.count == 2 }
        try await rig.finish("事件通道上来了垃圾")
        rig.source.observeReceiver(nil)
    }

    /// 有一个口怎么都听不上——配的端口被占着，退到系统分配的端口也开不出来：启动报错，并且已经听上的那几个
    /// 放掉；之后照样起得来。（只是配的端口被占着的话不报错，退到系统分配的端口上，见
    /// `CarPlayDiagnosticsScenarioTests.testPortsTakenBySomeoneElseFallBackToSystemAssignedOnes`。）
    func testAPortThatCannotBeOpenedAtAllDoesNotLeaveTheOtherPortsHalfOpen() async throws {
        let world = FaultWorld()
        let identities = CarPlayIdentities()
        let source = CarPlayLoopbackSource(
            accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
            accessoryLTPK: identities.accessoryLTPK,
            knownControllers: [identities.controllerID: identities.controllerLTPK])
        let stubborn = ListenFailingFabric(
            world.faults,
            failing: ["carplay-receiver:7200": .addressInUse, "carplay-receiver:0": .addressInUse])
        let env = RuntimeEnv(
            clock: world.env.clock, random: world.env.random, fabric: stubborn, notes: world.env.notes)
        do {
            _ = try await source.start(prefer: StagedSession.defaultFormat, env: env)
            XCTFail("事件口被占着、系统分配的端口也开不出来，启动应当报错")
        } catch {
            XCTAssertEqual(error as? TransportError, .addressInUse)
        }
        XCTAssertEqual(
            stubborn.asked,
            [
                "carplay-receiver:7000", "carplay-receiver:7100", "carplay-receiver:7200",
                "carplay-receiver:0",
            ],
            "事件口先试配的端口，再试系统分配的；它不行就不往下开声音口了")
        XCTAssertNil(source.listeningPorts, "没起来：没有在听的口")
        for port in [7000, 7100, 7300] {
            let listener = try world.wire.listen(on: TransportEndpoint("carplay-receiver:\(port)"))
            await listener.close()
        }

        _ = try await source.start(prefer: StagedSession.defaultFormat, env: world.env)
        await source.stop()
        await world.assertNothingLeftBehind("有一个口怎么都听不上启动失败、之后再起再停")
    }

    /// 听不上的原因不是「被占着」（地址不属于本机、没有权限……）：不换端口，原样报错，已经听上的放掉。
    /// 换端口只对「被占着」这一种有用，别的原因换了也一样，还会把真正的原因盖住。
    func testAPortRefusedForAnotherReasonIsNotMovedElsewhere() async throws {
        let world = FaultWorld()
        let identities = CarPlayIdentities()
        let source = CarPlayLoopbackSource(
            accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
            accessoryLTPK: identities.accessoryLTPK,
            knownControllers: [identities.controllerID: identities.controllerLTPK])
        let stubborn = ListenFailingFabric(world.faults, failing: ["carplay-receiver:7100": .refused])
        let env = RuntimeEnv(
            clock: world.env.clock, random: world.env.random, fabric: stubborn, notes: world.env.notes)
        do {
            _ = try await source.start(prefer: StagedSession.defaultFormat, env: env)
            XCTFail("画面口听不上，启动应当报错")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
        XCTAssertEqual(stubborn.asked, ["carplay-receiver:7000", "carplay-receiver:7100"], "没有去试系统分配的端口")
        let control = try world.wire.listen(on: TransportEndpoint("carplay-receiver:7000"))
        await control.close()
        await world.assertNothingLeftBehind("有一个口被拒、启动失败")
    }

    /// 已经起来了再启动一次：报错，头一次的不受影响——四个口还在配的端口上、还是那四个监听口（端口被占能换
    /// 之后，第二次启动要是放行，会在别的端口上再开四个，把头一次登记的盖掉，再也没有人关）。喊停之后什么都
    /// 不剩，再启动照样起得来。
    func testStartingAgainWhileRunningIsRefusedAndLeavesTheFirstRunAlone() async throws {
        let world = FaultWorld()
        let identities = CarPlayIdentities()
        let source = CarPlayLoopbackSource(
            accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
            accessoryLTPK: identities.accessoryLTPK,
            knownControllers: [identities.controllerID: identities.controllerLTPK])
        _ = try await source.start(prefer: StagedSession.defaultFormat, env: world.env)
        do {
            _ = try await source.start(prefer: StagedSession.defaultFormat, env: world.env)
            XCTFail("已经起来了：第二次启动应当报错")
        } catch {
            XCTAssertEqual(error as? ContentSourceError, .unavailable("already_started"))
        }
        let ports = try XCTUnwrap(source.listeningPorts)
        XCTAssertEqual([ports.control, ports.media, ports.event, ports.audio], [7000, 7100, 7200, 7300])
        XCTAssertEqual(ports.movedOffConfigured, [])
        XCTAssertEqual(world.faults.census.listeners, 4, "还是头一次开的那四个口")

        await source.stop()
        await world.assertNothingLeftBehind("第二次启动被拒之后喊停")
        _ = try await source.start(prefer: StagedSession.defaultFormat, env: world.env)
        await source.stop()
        await world.assertNothingLeftBehind("喊停之后再起再停")
    }

    /// 启动走到一半（四个口开了、任务还没登记）时来喊停：喊停等这一次启动走完再收，返回时什么都不剩。
    /// 不等的话它看到的是「什么都没登记」，转身就走——留下四个开着的口、四个接听任务，事件通道却已经被它
    /// 关上了（起来了，但触控发不出去）。在已经取消的任务里喊停（编排器被取消时就是这样）也一样要等。
    func testAStopThatArrivesHalfwayThroughStartingWaitsAndThenLeavesNothingBehind() async throws {
        for cancelledStopper in [false, true] {
            let world = FaultWorld()
            let identities = CarPlayIdentities()
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: [identities.controllerID: identities.controllerLTPK])
            let stopper = Locked<Task<Void, Never>?>(nil)
            // 最后一个口（声音口）开上的那一下来喊停，并且给喊停一点时间：它要是不等启动，这点时间足够它走完。
            let midway = ListenFailingFabric(world.faults, failing: [:]) { endpoint in
                guard endpoint == "carplay-receiver:7300" else { return }
                let returned = DispatchSemaphore(value: 0)
                let task = Task {
                    await source.stop()
                    returned.signal()
                }
                if cancelledStopper { task.cancel() }
                stopper.update { $0 = task }
                _ = returned.wait(timeout: .now() + .milliseconds(150))
            }
            let env = RuntimeEnv(
                clock: world.env.clock, random: world.env.random, fabric: midway, notes: world.env.notes)
            _ = try await source.start(prefer: StagedSession.defaultFormat, env: env)
            let stopping = try XCTUnwrap(stopper.value, "声音口开上的那一下喊了停")
            await stopping.value

            let what = cancelledStopper ? "在已经取消的任务里喊停" : "喊停"
            XCTAssertNil(source.listeningPorts, "\(what)返回之后没有在听的口")
            XCTAssertEqual(world.faults.census.listeners, 0, "\(what)返回之后四个口都关了")
            await world.assertNothingLeftBehind("启动走到一半时\(what)")

            // 没留下半截的状态：照样起得来、停得掉。
            _ = try await source.start(prefer: StagedSession.defaultFormat, env: world.env)
            XCTAssertEqual(world.faults.census.listeners, 4)
            await source.stop()
            await world.assertNothingLeftBehind("之后再起再停")
        }
    }

    /// 上一次喊停还没走完（控制口还没关完）时来启动：等它走完再开口，不抢——抢的话配的端口还被自己占着，
    /// 会被当成「被别人占着」换到别的端口上去。等的工夫所在的任务被取消了的，不往下启动。
    func testStartingWhileAStopIsStillInFlightWaitsForItAndACancelledStarterGivesUp() async throws {
        let world = FaultWorld()
        let identities = CarPlayIdentities()
        let source = CarPlayLoopbackSource(
            accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
            accessoryLTPK: identities.accessoryLTPK,
            knownControllers: [identities.controllerID: identities.controllerLTPK])
        // 控制口关到一半按住，放行之前喊停走不完。
        let (closing, release) = (OneShotSignal(), OneShotSignal())
        let held = ListenFailingFabric(
            world.faults, failing: [:], holdingClose: ["carplay-receiver:7000": (closing, release)])
        let env = RuntimeEnv(
            clock: world.env.clock, random: world.env.random, fabric: held, notes: world.env.notes)
        _ = try await source.start(prefer: StagedSession.defaultFormat, env: env)
        XCTAssertEqual(held.asked.count, 4)
        let stopping = Task { await source.stop() }
        _ = await closing.wait()

        // 在已经取消的任务里来启动：不等了，也不往下启动。
        let cancelled = Task { () -> String in
            do {
                _ = try await source.start(prefer: StagedSession.defaultFormat, env: env)
                return "started"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "\(error)"
            }
        }
        cancelled.cancel()
        let outcome = try await withTimeout("取消了的那一次启动返回", seconds: 10) { await cancelled.value }
        XCTAssertEqual(outcome, "cancelled")

        // 正常来启动：喊停走完之前不开口。
        let restarted = Outcome { try await source.start(prefer: StagedSession.defaultFormat, env: env) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(restarted.isDone, "喊停还没走完：启动等着")
        XCTAssertEqual(held.asked.count, 4, "等着的时候没有去开口")
        XCTAssertNil(source.listeningPorts)

        release.fire()
        await stopping.value
        try await waitUntil("喊停走完之后启动接着走") { restarted.isDone }
        XCTAssertNotNil(restarted.value, "启动成了")
        let ports = try XCTUnwrap(source.listeningPorts)
        XCTAssertEqual(ports.movedOffConfigured, [], "等到上一次的口都关了才开：还在配的端口上")
        XCTAssertEqual(held.asked.count, 8)

        release.fire()
        await source.stop()
        await world.assertNothingLeftBehind("喊停没走完时又启动")
    }

    // MARK: 哪一通的事件通道由谁来摘

    /// 事件连接挂上去的时候说了它归哪一通：更早的一通晚到的「我结束了」、这一通自己晚到的「我顶上来了」都摘
    /// 不走它，触控照样到手机。（两通控制连接并排往前走时，旧的那一通来摘通道这一步可能排在新一通的事件连接
    /// 挂好之后——摘走的话触控、按键、要关键帧从此都发不出去，没有任何报错。）
    func testALateHangUpFromAnOlderCallCannotTakeTheLiveCallsEventChannel() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        rig.session.touchDown(slot: 0)
        try await waitUntil("触控到手机") { call.touchReports.count == 1 }

        await rig.source.events.callEnded(0)
        await rig.source.events.callTookOver(1)
        rig.session.touchDown(slot: 1)
        try await waitUntil("那两声之后触控照样到手机", timeoutSeconds: 10) { call.touchReports.count == 2 }
        try await rig.finish("更早的一通晚到的挂断")
    }

    /// 新的一通顶上来（控制连接验证通过）的那一下，上一通留下的事件通道就摘掉了——不等新一通的事件连接来顶：
    /// 手机拿到验证的应答时，旧通道已经关了。
    func testACallTakingOverTakesDownThePreviousCallsEventChannelBeforeAnsweringThePhone() async throws {
        let stale = WatchedTransport()
        let closedByThen = Locked<Bool?>(nil)
        var manners = ScriptedCarPlayPhone.Manners()
        // 验证的应答到手之后、手机往下走之前（这时它还没去连事件口）：看一眼旧通道关了没有。
        manners.beforeStep = { step in
            guard step == "SETUP 第一段" else { return }
            closedByThen.update { if $0 == nil { $0 = stale.isClosed } }
        }
        let rig = Rig(manners: manners)
        try await rig.ready()
        let key = Data(repeating: 7, count: 32)
        let attached = await rig.source.events.attach(
            transport: stale, cipher: HAPSecureSession(sendKey: key, recvKey: key), call: 0)
        XCTAssertNotNil(attached)

        _ = try await rig.call()
        XCTAssertEqual(closedByThen.value, true, "新的一通顶上来时，上一通的事件通道已经摘掉")
        try await rig.finish("新的一通顶掉上一通留下的事件通道")
    }

    /// 一通电话结束（它的控制连接走到头）：挂在它名下的事件通道摘掉，不留给下一通。
    func testACallEndingTakesDownItsOwnEventChannel() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        rig.session.touchDown(slot: 0)
        try await waitUntil("触控到手机") { call.touchReports.count == 1 }

        // 换一条看得见的连接挂在这一通名下（原来那条被它顶掉）。
        let watched = WatchedTransport()
        let key = Data(repeating: 7, count: 32)
        let attached = await rig.source.events.attach(
            transport: watched, cipher: HAPSecureSession(sendKey: key, recvKey: key), call: 1)
        XCTAssertNotNil(attached)
        XCTAssertFalse(watched.isClosed)

        await call.hangUp()
        try await waitUntil("这一通结束：它名下的事件通道摘掉", timeoutSeconds: 10) { watched.isClosed }
        try await rig.finish("通话结束摘掉自己的事件通道")
    }

    /// 一串没下文的控制连接（连上来什么都不说，或者说了半句）：最多留 4 条，再来就把最早的关掉；
    /// 它们占不住接收端，真手机照样打得通，喊停之后一条不剩。
    func testSilentControlConnectionsAreCappedAndDoNotBlockARealCall() async throws {
        let rig = Rig()
        try await rig.ready()
        var silent: [any Transport] = []
        for index in 0..<7 {
            let stray = try await rig.world.wire.connect(to: TransportEndpoint("carplay-receiver:7000"))
            if index % 2 == 1 { try await stray.send(Data("OPTIONS * RTSP/1.0\r\nCS".utf8)) }
            silent.append(stray)
        }
        let closedEarly = Locked(0)
        for stray in silent.prefix(3) {
            Task {
                for await _ in stray.incoming {}
                closedEarly.update { $0 += 1 }
            }
        }
        try await waitUntil("最早的三条被接收端关掉（只留 4 条）") { closedEarly.value == 3 }
        let kept = rig.world.faults.summary().filter { $0.fate == .open }.map(\.id.description).sorted()
        XCTAssertEqual(kept, (3...6).map { "\(Self.control)#\($0)" }, "留着的是后来的 4 条")

        let call = try await rig.call()
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "一串没下文的连接之后")
        try await rig.stop()
        await rig.phone.shutdown()
        await rig.world.assertNothingLeftBehind("没下文的连接在喊停后都被关掉")
        for stray in silent { await stray.close() }
    }

    /// 有人连了一下控制口就走（探测、扫端口）：不占掉接收端，真手机随后照样打得通。
    func testAStrayConnectionToTheControlPortDoesNotUseUpTheReceiver() async throws {
        let rig = Rig()
        try await rig.ready()
        for _ in 0..<3 {
            let stray = try await rig.world.wire.connect(to: TransportEndpoint("carplay-receiver:7000"))
            try await stray.send(Data("OPTIONS * RTSP/1.0\r\nCSeq: 1\r\n\r\n".utf8))
            await stray.close()
        }
        let call = try await rig.call()
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "探测连接之后")
        try await rig.finish("探测连接之后")
    }

    /// 配对还没做就有人连上媒体口、事件口然后挂在那里：不占资源到天荒地老，真手机照样打得通；
    /// 喊停之后这些连接都被关掉。
    func testConnectionsThatArriveBeforePairingDoNotLeak() async throws {
        let rig = Rig()
        try await rig.ready()
        let early = [
            try await rig.world.wire.connect(to: TransportEndpoint("carplay-receiver:7100")),
            try await rig.world.wire.connect(to: TransportEndpoint("carplay-receiver:7200")),
            try await rig.world.wire.connect(to: TransportEndpoint("carplay-receiver:7300")),
        ]
        try await Task.sleep(nanoseconds: 50_000_000)
        let call = try await rig.call()
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "先有人占着媒体口")
        try await rig.stop()
        await rig.phone.shutdown()
        await rig.world.assertNothingLeftBehind("先来的连接在喊停后都被关掉")
        for connection in early { await connection.close() }
    }

    // MARK: 配件认证这一步

    /// 接收端带着配件认证回调时，测试兼容的验证前鉴权次序（`OPTIONS`、`POST /auth-setup`、配对验证、SETUP……；
    /// 我们自己的真机记录里无 `OPTIONS` 且 `/auth-setup` 排在验证之后，接收端两种先后均支持）：
    /// 手机发来的认证请求原样交到回调手里，回调返回的原样回到手机；之后照常出画面。
    func testAccessoryAuthenticationIsPassedThroughBeforePairing() async throws {
        let asked = Locked<[Data]>([])
        var manners = ScriptedCarPlayPhone.Manners()
        manners.opensWithOptions = true
        manners.authSetup = Data("phone-asks".utf8)
        let rig = Rig(
            authSetup: { request in
                asked.update { $0.append(request) }
                return Data("accessory-answers".utf8)
            }, manners: manners)
        try await rig.ready()
        let call = try await rig.call()
        XCTAssertEqual(call.optionsStatus, 200)
        XCTAssertEqual(call.authSetupReply?.status, 200)
        XCTAssertEqual(call.authSetupReply?.body, Data("accessory-answers".utf8), "回调返回的原样回给手机")
        XCTAssertEqual(asked.value, [Data("phone-asks".utf8)], "手机发来的原样交给回调，只叫一次")
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "认证之后")
        try await rig.finish("带配件认证的通话")
    }

    /// 接收端要配件认证，手机却跳过这一步直接配对、SETUP：这一通在 SETUP 那里被断开，投屏不结束；
    /// 随后按规矩来的手机照样打得通。回调没有被叫过。
    func testAPhoneThatSkipsAccessoryAuthenticationIsCutOffAtSetup() async throws {
        typealias Event = CarPlayLoopbackSource.ReceiverEvent
        let asked = Locked<[Data]>([])
        let seen = Locked<[Event]>([])
        let rig = Rig(
            authSetup: { request in
                asked.update { $0.append(request) }
                return Data("ok".utf8)
            }, manners: ScriptedCarPlayPhone.Manners())
        rig.source.observeReceiver { event in seen.update { $0.append(event) } }
        try await rig.ready()

        let skipped = Outcome { try await rig.call(stepNanos: 2_000_000_000) }
        try await waitUntil("跳过认证的那一通有结论") { skipped.isDone }
        XCTAssertNil(skipped.value, "跳过认证的手机不该打通")
        XCTAssertNotNil(skipped.error)
        XCTAssertEqual(asked.value, [], "没人来认证，回调没被叫过")
        XCTAssertFalse(rig.run.isDone, "一通被拒不该让投屏结束")
        // 它的配对验证是过了的，所以这一通报过开始，随后在 SETUP 被断开、报结束。
        try await waitUntil("被拒的那一通报了结束") { seen.value.last == .callEnded(call: 1) }
        XCTAssertEqual(seen.value, [.callStarted(call: 1), .callEnded(call: 1)])
        XCTAssertEqual(rig.session.frames.count, 0)

        var manners = ScriptedCarPlayPhone.Manners()
        manners.authSetup = Data("phone-asks".utf8)
        let proper = ScriptedCarPlayPhone(
            fabric: rig.world.wire, identities: rig.identities, manners: manners)
        let call = try await proper.call(width: Self.width, height: Self.height)
        XCTAssertEqual(asked.value, [Data("phone-asks".utf8)])
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "按规矩来的手机")
        try await rig.stop()
        await proper.shutdown()
        await rig.phone.shutdown()
        await rig.world.assertNothingLeftBehind("跳过认证的一通之后")
    }

    /// 认证回调不认这部手机（抛错）：这条控制连接断开；下一次认得了，照常打通。
    ///
    /// 真手机把配件认证排在验证之后：被拒的那一条已经验证过、算一通，报过开始、随即报结束。认证排在配对之前的
    /// 那种先后里，被拒的连接还没验证、不是通话、不报事。两种先后各走一遍。
    func testARejectedAccessoryAuthenticationEndsOnlyThatConnection() async throws {
        typealias Event = CarPlayLoopbackSource.ReceiverEvent
        struct NotThisPhone: Error {}
        for order in VirtualCarPlayPhone.Order.allCases {
            let attempts = Locked(0)
            let seen = Locked<[Event]>([])
            var manners = ScriptedCarPlayPhone.Manners()
            manners.authSetup = Data("phone-asks".utf8)
            manners.order = order
            let rig = Rig(
                authSetup: { _ in
                    let attempt = attempts.update { count -> Int in
                        count += 1
                        return count
                    }
                    if attempt == 1 { throw NotThisPhone() }
                    return Data("ok".utf8)
                }, manners: manners)
            rig.source.observeReceiver { event in seen.update { $0.append(event) } }
            try await rig.ready()

            let refused = Outcome { try await rig.call(stepNanos: 2_000_000_000) }
            try await waitUntil("\(order)：被拒的那一通有结论") { refused.isDone }
            XCTAssertNil(refused.value, "\(order)：认证没过的手机不该打通")
            XCTAssertNil(rig.phone.calls.first?.authSetupReply, "\(order)：认证没过，手机没有拿到应答，连接直接断了")
            XCTAssertFalse(rig.run.isDone, "\(order)")
            let proper: Int
            switch order {
            case .observed:
                try await waitUntil("被拒的那一通报了结束") { seen.value.last == .callEnded(call: 1) }
                XCTAssertEqual(
                    seen.value, [.callStarted(call: 1), .callEnded(call: 1)],
                    "认证在验证之后：被拒的那一条验证过、算一通，报了开始又报结束")
                proper = 2
            case .streamsBeforeRecord:
                XCTAssertEqual(seen.value, [], "认证在配对之前：没验证通过的连接不是通话，不报事")
                proper = 1
            }
            let before = seen.value.count

            let call = try await rig.call()
            XCTAssertEqual(call.authSetupReply?.status, 200, "\(order)")
            XCTAssertEqual(attempts.value, 2, "\(order)")
            call.startStreaming()
            try await assertPicture(rig, atLeast: 20, "\(order)：第二次认证过了")
            XCTAssertEqual(
                seen.value.dropFirst(before).first, .callStarted(call: proper),
                "\(order)：打通的这一通是第 \(proper) 通")
            try await rig.finish("\(order)：认证被拒一次之后")
        }
    }

    /// 接收端没有配件认证回调（默认）时，手机发来 `OPTIONS` 和 `POST /auth-setup`：前一个照答，后一个答 501，
    /// 手机接着走配对验证的话照常打通——没有这一步的接收端原来怎样还是怎样。
    func testWithoutAnAuthenticationCallbackTheStepIsAnsweredNotImplemented() async throws {
        var manners = ScriptedCarPlayPhone.Manners()
        manners.opensWithOptions = true
        manners.authSetup = Data("phone-asks".utf8)
        let rig = Rig(manners: manners)
        try await rig.ready()
        let call = try await rig.call()
        XCTAssertEqual(call.optionsStatus, 200)
        XCTAssertEqual(call.authSetupReply?.status, 501)
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "没有认证这一步的接收端")
        try await rig.finish("没有认证回调")
    }

    // MARK: 握手里各步的先后

    /// 这部手机默认照真手机的先后走（`ScriptedCarPlayPhone.Manners.order`）；早先假手机的先后接收端也得认：
    /// 配件认证在配对之前（不加密）、连事件口之前就问 `/info`、两段 SETUP 之后才 RECORD、不发那三条命令。
    /// 两种先后各打一通：都出画面，控制口上记下来的请求正是那一种先后，认证回调各被叫到一次。
    func testACallGetsThroughWhicheverOrderThePhoneTakesItsStepsIn() async throws {
        let expected: [VirtualCarPlayPhone.Order: [String]] = [
            .observed: [
                "POST /pair-verify enc=0", "POST /pair-verify enc=0", "POST /auth-setup enc=1",
                "SETUP rtsp: enc=1",
                "GET /info enc=1", "RECORD rtsp: enc=1", "POST /command enc=1", "POST /command enc=1",
                "POST /command enc=1", "SETUP rtsp: enc=1",
            ],
            .streamsBeforeRecord: [
                "POST /auth-setup enc=0", "POST /pair-verify enc=0", "POST /pair-verify enc=0",
                "GET /info enc=1",
                "SETUP rtsp: enc=1", "SETUP rtsp: enc=1", "RECORD rtsp: enc=1",
            ],
        ]
        for order in VirtualCarPlayPhone.Order.allCases {
            let asked = Locked<[Data]>([])
            var manners = ScriptedCarPlayPhone.Manners()
            manners.authSetup = Data("phone-asks".utf8)
            manners.order = order
            let rig = Rig(
                authSetup: { body in
                    asked.update { $0.append(body) }
                    return Data("ok".utf8)
                }, manners: manners)
            try await rig.ready()
            // 按接收端报的尺寸出图：`/info` 这一步两种先后都走到。
            let call = try await rig.phone.callAtTheAnnouncedSize()
            XCTAssertEqual(call.authSetupReply?.status, 200, "\(order)")
            XCTAssertEqual(asked.value, [Data("phone-asks".utf8)], "\(order)：认证回调被叫到一次")
            XCTAssertGreaterThan(call.width, 0, "\(order)：按接收端报的尺寸出图")
            call.startStreaming()
            try await assertPicture(rig, atLeast: 20, "\(order)")

            let requests = rig.world.notes.notes(about: "carplay.receiver.request")
            XCTAssertEqual(
                requests.map { "\($0["method"] ?? "?") \($0["path"] ?? "?") enc=\($0["enc"] ?? "?")" },
                expected[order], "\(order)")
            XCTAssertTrue(requests.allSatisfy { $0["status"] == "200" }, "\(order)：每一步都答了 200")
            try await rig.finish("\(order)")
        }
    }

    /// 真手机先发 RECORD、再发三条命令、然后才要流。它要是停在要流之前（三条命令发完就不往下走，过一会儿
    /// 挂断）：这一通报过开始、报了结束，画面一帧没有；不让投屏结束，下一通照常打通。诊断里看得出它停在哪——
    /// 最后一条请求是命令，要流的那一段 SETUP 没有来过。
    func testAPhoneThatStopsBetweenRecordAndAskingForStreamsEndsOnlyThatCall() async throws {
        typealias Event = CarPlayLoopbackSource.ReceiverEvent
        let (atStreams, armed) = (OneShotSignal(), Locked(true))
        var manners = ScriptedCarPlayPhone.Manners()
        manners.beforeStep = { step in
            guard step == "SETUP 第二段" else { return }
            let first = armed.update { armed -> Bool in
                defer { armed = false }
                return armed
            }
            guard first else { return }
            atStreams.fire()
            // 停在这里不往下走：等这一通被用例挂断（挂断之后这一步发不出去，`call` 抛错）。
            _ = await OneShotSignal().wait()
        }
        let rig = Rig(manners: manners)
        let seen = Locked<[Event]>([])
        rig.source.observeReceiver { event in seen.update { $0.append(event) } }
        try await rig.ready()

        let stuck = Outcome { try await rig.call() }
        _ = await atStreams.wait()
        XCTAssertEqual(seen.value.first, .callStarted(call: 1), "验证过了：这一通报过开始")
        let requests = rig.world.notes.notes(about: "carplay.receiver.request")
        XCTAssertEqual(
            requests.map { "\($0["method"] ?? "?") \($0["path"] ?? "?")" }.suffix(5),
            ["GET /info", "RECORD rtsp:", "POST /command", "POST /command", "POST /command"],
            "停在要流之前：最后几条是 /info、RECORD、三条命令")
        XCTAssertEqual(
            rig.world.notes.notes(about: "carplay.receiver.setup").map { $0["asks"] }, ["ports"],
            "要流的那一段 SETUP 没有来过")

        // 手机挂断这一通。
        stuck.cancel()
        for call in rig.phone.calls { await call.hangUp() }
        try await waitUntil("停在半路的那一通报了结束") { seen.value.last == .callEnded(call: 1) }
        XCTAssertFalse(rig.run.isDone, "一通停在半路不该让投屏结束")
        XCTAssertEqual(rig.session.frames.count, 0)

        let call = try await rig.call()
        call.startStreaming()
        try await assertPicture(rig, atLeast: 20, "停在半路的一通之后")
        XCTAssertTrue(seen.value.contains(.callStarted(call: 2)), "下一通是第 2 通：\(seen.value)")
        try await rig.finish("手机停在 RECORD 和要流之间")
    }

    // MARK: 喊停

    /// 握手每一步各卡住一次（那条连接变成黑洞），卡住之后喊停：3 秒内收尾，什么都不剩。
    func testStopWhileTheCallIsStuckAtAnyStep() async throws {
        let baseline = Rig()
        try await baseline.ready()
        let first = try await baseline.call()
        try await first.sendFrame()
        try await assertPicture(baseline, atLeast: 1, "基线")
        let handshake = baseline.world.faults.summary()
        try await baseline.finish("基线")

        var points: [(link: LinkID, at: LinkFaults.CutPoint)] = []
        for link in handshake {
            points.append((link.id, .immediately))
            for index in 0..<link.sends { points.append((link.id, .beforeSend(index))) }
            for index in 0..<link.receives { points.append((link.id, .beforeReceive(index))) }
        }
        for point in points {
            let what = "卡在 \(point.link) \(point.at) 时喊停"
            let rig = Rig { world in
                world.faults.inject(.cut(.blackhole, point.at), on: .exactly(point.link))
            }
            try await rig.ready()
            let attempt = Outcome { () -> ScriptedCarPlayPhone.Call in
                let call = try await rig.call()
                for _ in 0..<5 { try await call.sendFrame() }
                return call
            }
            let faults = rig.world.faults
            try await waitUntil("\(what)：通话走到这一步") {
                attempt.isDone || faults.summary().contains { $0.id == point.link && $0.fate == .blackholed }
            }
            try await Task.sleep(nanoseconds: 10_000_000)

            let begun = Date()
            rig.run.cancel()
            await rig.source.stop()
            let run = rig.run
            try await waitUntil("\(what)：应马上收尾", timeoutSeconds: 3) { run.isDone }
            XCTAssertLessThan(Date().timeIntervalSince(begun), 3, what)
            await rig.phone.shutdown()
            attempt.cancel()
            await rig.world.assertNothingLeftBehind(what)
        }
    }

    /// 同一个源对象停了再起（不换对象再投一次）：第二次照样出画面，触控照样经事件通道到手机——
    /// 上一次喊停时关掉的事件通道，下一次启动要重新放行；第一次按着没抬的手指不带进第二次。
    func testTheSameSourceStartedAgainAfterAStopStillStreamsAndDeliversTouches() async throws {
        let rig = Rig()
        try await rig.ready()
        let first = try await rig.call()
        first.startStreaming()
        try await assertPicture(rig, atLeast: 10, "第一次")
        rig.session.touchDown(slot: 0)
        try await waitUntil("第一次：触控到达手机") { first.touchReports.count == 1 }
        try await rig.stop()
        await rig.phone.shutdown()
        await rig.world.assertNothingLeftBehind("第一次停了之后")
        // 停着的时候来的触控不算数：不留到下一次回放，也不记成「按着」。
        await rig.source.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5))))

        let (sink, log) = (StagedSink(), SessionLog())
        let (source, env, peer) = (rig.source, rig.world.env, sink.peer)
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, maxReconnects: 0,
                onEvent: { log.record($0) })
        }
        try await waitUntil("同一个源第二次启动") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        let second = try await rig.call()
        second.startStreaming()
        let session = sink.sessions[0]
        try await waitUntil("第二次：收到画面") { session.frames.count >= 10 }
        XCTAssertTrue(
            session.frames.firstIsKeyframe && session.frames.isClean, "第二次：\(session.frames.summary)")
        session.touchDown(slot: 1)
        try await waitUntil("第二次：这一次的第二指按下到达手机") { second.touchReports.contains { $0[7] == 1 } }
        // 第二通收到的头一份不一定就是这一下按下：上一次会话收尾时，编排器替还按着的第一指补了一个「取消」，
        // 它排在回注队列里、编排器不等它送完（`InputInjector`）；机器一忙，源重新启动之后它才到——这时它是
        // 「没见过按下就抬起」的手指，照规矩报一份各槽此刻的状态，也就是全松开。原来这里认定头一份就是按下，
        // 快等模式下撞到过红（单独连跑 180 遍红 6 遍，6 遍第二通收到的都是「全松开、第二指按下」两份）。
        // 该钉的是下面三样：没有哪一份还把第一指算成按着；第二指的按下到了；它前面只有全松开。
        let reports = second.touchReports
        let shown = reports.map { $0.map { String(format: "%02x", $0) }.joined() }
        XCTAssertTrue(
            reports.allSatisfy { $0[1] == 0 },
            "第一指是上一次、以及停着的时候按下的，这一次不该还算按着，也没有回放停着时来的那一下：\(shown)")
        let pressed = try XCTUnwrap(reports.firstIndex { $0[7] == 1 })
        XCTAssertTrue(
            reports[..<pressed].allSatisfy { $0[1] == 0 && $0[7] == 0 }, "这一下按下之前只可能有「全松开」：\(shown)")
        XCTAssertLessThanOrEqual(pressed, 1, "「全松开」最多一份（上一次补的那一个取消）：\(shown)")

        run.cancel()
        await source.stop()
        try await waitForWindDown(run, "第二次喊停后收尾")
        await rig.phone.shutdown()
        await rig.world.assertNothingLeftBehind("停了再起、再停之后")
    }

    /// 画面在进、触控在出的时候喊停，40 次：每次都限时收尾，什么都不剩。
    func testStopWhileFramesAndTouchesFlowManyTimes() async throws {
        for round in 0..<40 {
            let delay = UInt64.random(in: 0...3_000_000)
            let what = "第 \(round) 轮（喊停前等了 \(delay / 1000) 微秒）：画面与触控都在流动时喊停"
            let rig = Rig(seed: UInt64(round) + 1)
            try await rig.ready()
            let call = try await rig.call()
            call.startStreaming(everyNanos: 200_000)
            let session = rig.session
            let touching = Task {
                var slot = 0
                while !Task.isCancelled {
                    session.touchDown(slot: slot % 2)
                    slot += 1
                    await Task.yield()
                }
            }
            try await Task.sleep(nanoseconds: delay)
            do {
                try await rig.stop()
            } catch {
                touching.cancel()
                throw error
            }
            touching.cancel()
            await touching.value
            await rig.phone.shutdown()
            await rig.world.assertNothingLeftBehind(what)
        }
    }
}

/// 指定的端点上听不上（抛给定的错），别的原样交给里面的 fabric；记下被问过哪些端点，听上之后可以叫一声。
private final class ListenFailingFabric: TransportFabric, @unchecked Sendable {
    private let inner: any TransportFabric
    private let failing: [String: TransportError]
    /// 这些端点上的监听口关到一半按住：开始关的时候发第一个信号，等第二个信号发了才真的去关。
    private let holdingClose: [String: (closing: OneShotSignal, release: OneShotSignal)]
    /// 某个端点听上之后叫一声（在调 `listen` 的那个任务里、同步地叫）。
    private let afterListening: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var askedStorage: [String] = []

    init(
        _ inner: any TransportFabric, failing: [String: TransportError],
        holdingClose: [String: (closing: OneShotSignal, release: OneShotSignal)] = [:],
        afterListening: (@Sendable (String) -> Void)? = nil
    ) {
        self.inner = inner
        self.failing = failing
        self.holdingClose = holdingClose
        self.afterListening = afterListening
    }

    var asked: [String] { lock.withLock { askedStorage } }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        lock.withLock { askedStorage.append(endpoint.id) }
        if let error = failing[endpoint.id] { throw error }
        var listener = try inner.listen(on: endpoint)
        if let gate = holdingClose[endpoint.id] {
            listener = HeldCloseListener(listener, closing: gate.closing, release: gate.release)
        }
        afterListening?(endpoint.id)
        return listener
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await inner.connect(to: endpoint)
    }

    func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
        try await inner.connect(to: endpoint, route: route)
    }
}

/// 不通到哪儿去的连接：只看它被没被关。
private final class WatchedTransport: Transport, @unchecked Sendable {
    let incoming = AsyncStream<Data> { _ in }
    private let lock = NSLock()
    private var closed = false

    func send(_ data: Data) async throws {}
    func close() async { lock.withLock { closed = true } }
    var peerAddress: String? { nil }
    var isClosed: Bool { lock.withLock { closed } }
}

/// 关到一半按住的监听口：开始关时发 `closing`，等 `release` 发了才去关里面那个。
private final class HeldCloseListener: TransportListener, @unchecked Sendable {
    private let inner: any TransportListener
    private let closing: OneShotSignal
    private let release: OneShotSignal

    init(_ inner: any TransportListener, closing: OneShotSignal, release: OneShotSignal) {
        self.inner = inner
        self.closing = closing
        self.release = release
    }

    var connections: AsyncStream<any Transport> { inner.connections }
    var port: UInt16 { inner.port }

    func close() async {
        closing.fire()
        // 喊停可能是在已经取消的任务里做的：不带着取消去等放行。
        let release = self.release
        await Task { _ = await release.wait() }.value
        await inner.close()
    }
}
