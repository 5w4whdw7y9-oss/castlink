import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

private let hd60 = NegotiatedFormat(width: 1280, height: 720, fps: 60, videoCodec: .h264, hasAudio: false)
private let hd30 = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
private let fullHD60 = NegotiatedFormat(
    width: 1920, height: 1080, fps: 60, videoCodec: .h264, hasAudio: false)

/// 快照里这一次投屏正在出的画面格式；没在出画面为 nil。
private func streamingFormat(_ snapshot: CastSnapshot) -> NegotiatedFormat? {
    if case .streaming(let format)? = snapshot.session?.phase { return format }
    return nil
}

/// 全局「帧率上限」与画面跟不上的现场记录在控制器这一层：所有接收端都按设置里的那一条（下次投屏生效）；
/// 接收端说跟不上时记一笔 `cast.pace` 留作排查线索，一次投屏（含换格式重来）只记头一回，不自己降帧率。
final class CastControllerFrameRateTests: XCTestCase {
    private struct Rig: Sendable {
        let world: World
        let sink = PacedSink()
        let controller: CastController

        init(world: World = World()) {
            self.world = world
            controller = Self.controller(world, sink)
        }

        static func controller(_ world: World, _ sink: PacedSink) -> CastController {
            CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store))
        }

        func row() async throws -> ReceiverRow {
            await controller.startDiscovery()
            let controller = self.controller
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            return try unwrap(await controller.snapshot.receivers.rows.first)
        }

        /// 投一次，等第 `sources` 个内容源起来，出第一帧，等到出着画面。
        func castUntilPicture(sources: Int = 1) async throws {
            await controller.cast(to: try await row())
            try await pictureFromSource(sources)
        }

        func pictureFromSource(_ sources: Int) async throws {
            let (world, controller) = (self.world, self.controller)
            try await waitUntil("第 \(sources) 个内容源起来了") {
                world.captures.count == sources && world.captures.latestSource?.isStarted == true
            }
            try await world.emitFirstPicture(0)
            try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        }

        /// 记下的 `cast.pace`，每一笔写成「名字=值」连起来。
        var paceNotes: [String] {
            world.notes.notes(about: "cast.pace").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
    }

    // MARK: 全局帧率上限

    /// 所有接收端都跟着设置里全局的那一条帧率上限走（默认 60；设置改成 30 下次就是 30），不记 `cast.framerate`。
    func testEveryReceiverFollowsTheGlobalFrameRateLimit() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(streamingFormat(snapshot)?.fps, 60)
        await rig.controller.stopCasting()

        var settings = snapshot.settings
        settings.maxFrameRate = 30
        await rig.controller.updateSettings(settings)
        try await rig.castUntilPicture(sources: 2)
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(streamingFormat(snapshot)?.fps, 30)
        XCTAssertEqual(rig.world.notes.notes(about: "cast.framerate"), [])
        await rig.controller.stopCasting()
    }

    /// 投着的时候改全局帧率上限：这一次不动（不重来、还是原来的帧率），下一次投屏才生效。
    func testChangingTheGlobalCapWhileCastingAppliesToTheNextCast() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        var settings = await rig.controller.snapshot.settings
        settings.maxFrameRate = 30
        await rig.controller.updateSettings(settings)
        try await rig.world.emitFrame(1)
        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(streamingFormat(snapshot)?.fps, 60)
        XCTAssertEqual(rig.world.captures.count, 1, "没有重新开始")
        XCTAssertEqual(rig.sink.connects, 1)
        await rig.controller.stopCasting()

        try await rig.castUntilPicture(sources: 2)
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(streamingFormat(snapshot)?.fps, 30)
        await rig.controller.stopCasting()
    }

    // MARK: 画面节奏现场记录

    /// 接收端说跟不上了：记一笔 `cast.pace` 留作排查线索；这一次投屏照常送、帧率不动。同一次投屏里再说一遍不重复记。
    func testFallingBehindIsNotedOncePerCastWithoutLoweringTheFrameRate() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        XCTAssertEqual(rig.paceNotes, [])

        rig.sink.report(.fallingBehind(why: .receiver, takenPerSecond: 43))
        try await waitUntil("记下 `cast.pace` 了") { rig.paceNotes.count == 1 }
        XCTAssertEqual(rig.paceNotes, ["n=1 state=behind fps=60 cause=receiver takenPerSecond=43"])

        rig.sink.report(.fallingBehind(why: .link, takenPerSecond: 12))
        try await rig.world.emitFrame(1)
        _ = await rig.controller.snapshot
        XCTAssertEqual(rig.paceNotes.count, 1, "一次投屏只认头一回")
        let snapshot = await rig.controller.snapshot
        XCTAssertEqual(streamingFormat(snapshot)?.fps, 60, "不自己降帧率")
        XCTAssertEqual(rig.sink.connects, 1, "没有重连、没有重来")
        await rig.controller.stopCasting()
    }

    /// 记的是那时出着的画面的帧率，不是上限：接收端自己只要 30（设置里是 60），记 30。
    func testTheFrameRateNotedIsTheOneBeingStreamed() async throws {
        let rig = Rig()
        rig.sink.changeFormat(to: hd30)
        try await rig.castUntilPicture()
        rig.sink.report(.fallingBehind(why: .receiver, takenPerSecond: 20))
        try await waitUntil("记下 `cast.pace` 了") { rig.paceNotes.count == 1 }
        XCTAssertEqual(rig.paceNotes, ["n=1 state=behind fps=30 cause=receiver takenPerSecond=20"])
        await rig.controller.stopCasting()
    }

    /// 报「跟不上」的那一刻这一次投屏还没出画面（说不出「出着的画面每秒多少幅」）：按这一次开始时的全局上限记，
    /// 不按现在的——开始之后用户改过上限的话两个数不一样。
    func testBeforeAnyPictureTheFrameRateNotedIsTheCapThisCastStartedWith() async throws {
        let rig = Rig(world: World(picturesLater: true))
        var settings = await rig.controller.snapshot.settings
        settings.maxFrameRate = 30
        await rig.controller.updateSettings(settings)
        await rig.controller.cast(to: try await rig.row())
        let world = rig.world
        try await waitUntil("内容源起来了，还没有画面") {
            world.captures.count == 1 && world.captures.latestSource?.isStarted == true
        }
        settings.maxFrameRate = 60
        await rig.controller.updateSettings(settings)
        rig.sink.report(.fallingBehind(why: .receiver, takenPerSecond: 9))
        try await waitUntil("记下 `cast.pace` 了") { rig.paceNotes.count == 1 }
        XCTAssertEqual(rig.paceNotes, ["n=1 state=behind fps=30 cause=receiver takenPerSecond=9"])
        await rig.controller.stopCasting()
    }

    /// 替手机上的预览要关键帧的那两个时限也一样（2 秒、30 秒，记的是同一处、只在这一次投屏真的没了时才清，
    /// `castEndedForPreview`）：为换画面格式重新开始的那一趟不从头算——不然接收端换几下格式就能让手机连着
    /// 重建编码器。这里拿 2 秒那一种来核：重来之前刚为半路出现的预览要过，重来之后紧跟着又出现一位，不当场要，
    /// 到时限才补要。
    func testARestartForANewPictureFormatDoesNotStartThePreviewIntervalsAfresh() async throws {
        let rig = Rig(world: World(reformats: false))
        try await rig.castUntilPicture()
        let (world, controller, sink) = (rig.world, rig.controller, rig.sink)
        let asked: @Sendable () -> Int = { world.notes.notes(about: "cast.preview.keyframe").count }
        let watch = { (stream: AsyncStream<PreviewEvent>) -> Task<Void, Never> in
            Task { for await _ in stream {} }
        }
        // 这一趟编出来的画面都到了接收端、没有哪一幅还在路上——到了接收端就经过了预览的取帧口。这之后订上的
        // 预览才是「半路出现、要等关键帧」的。只等控制器说「出画面了」不够：它说的时候头一幅可能还没过取帧口，
        // 这时订上的白捡到头一幅，不用要。
        let thisTripHasSettled: @Sendable () -> Bool = {
            guard let encoder = world.encoders.encoders.last else { return false }
            let delivered = sink.videoFramesInCurrentSession
            return delivered >= 1 && delivered == encoder.encodeCallCount
        }
        try await waitUntil("头一幅到了接收端，没有画面还在路上") { thisTripHasSettled() }
        let first = watch(controller.previewEvents())
        try await waitUntil("为半路出现的预览要了一次") { asked() == 1 }

        rig.sink.changeFormat(to: fullHD60)
        try await waitUntil("重新开始的那一趟的内容源起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(0)
        // 重来的那一趟也一样；另外等控制器也知道在按新格式出画面了。
        try await waitUntil("重来的那一趟的头一幅到了接收端，按新格式出着画面") {
            let format = streamingFormat(await controller.snapshot)
            return thisTripHasSettled() && format == fullHD60
        }
        // 钟没动过：离重来之前要的那一回是 0 秒。又一位半路出现——不当场要，挂上到时限再看的闹钟。
        let mark = world.clock.scheduledCount
        let second = watch(controller.previewEvents())
        let armed = await world.clock.newTimer(since: mark, lasting: CastController.previewKeyframeInterval)
        XCTAssertTrue(armed, "没到时限：为它挂上了 2 秒的闹钟")
        XCTAssertEqual(asked(), 1, "重来的那一趟还是同一次投屏：时限不从头算")
        world.clock.advance(by: CastController.previewKeyframeInterval)
        try await waitUntil("到时限：补要了一次") { asked() == 2 }
        [first, second].forEach { $0.cancel() }
        await controller.stopCasting()
    }

    /// 为换画面格式重新开始的那一趟还是同一次投屏：前半截跟不上过，后半截再报不重复记 `cast.pace`。
    func testARestartForANewPictureFormatIsStillTheSameCast() async throws {
        let rig = Rig(world: World(reformats: false))
        try await rig.castUntilPicture()
        rig.sink.report(.fallingBehind(why: .receiver, takenPerSecond: 43))
        try await waitUntil("记下 `cast.pace` 了") { rig.paceNotes.count == 1 }

        // 接收端中途改了要的画面格式，内容源换不了：控制器对同一台重新开始一次。
        rig.sink.changeFormat(to: fullHD60)
        let (world, controller) = (rig.world, rig.controller)
        try await waitUntil("重新开始的那一趟的内容源起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(0)
        try await waitUntil("按新格式出画面") { streamingFormat(await controller.snapshot) == fullHD60 }
        rig.sink.report(.fallingBehind(why: .receiver, takenPerSecond: 40))
        try await world.emitFrame(1)
        _ = await controller.snapshot
        XCTAssertEqual(rig.paceNotes.count, 1, "重来的那一趟再报：还是同一次投屏，不重复记")
        await rig.controller.stopCasting()
        XCTAssertEqual(rig.paceNotes, ["n=1 state=behind fps=60 cause=receiver takenPerSecond=43"])
    }
}

/// 听用例指挥的接收端：谈成什么格式、中途改不改格式、说不说「跟不上」都由用例定。只有一台，带稳定身份。
private final class PacedSink: ProjectionSink, @unchecked Sendable {
    static let sinkID = SinkID("paced")
    static let peer = DiscoveredPeer(id: "paced-1", name: "听指挥的接收端", sinkID: sinkID, identity: "PACED-0001")

    let id = PacedSink.sinkID
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, wantsAudio: false, sendsInput: false)

    /// 一条会话听指挥的那几样。
    fileprivate final class Live: @unchecked Sendable {
        private let lock = NSLock()
        private var format: NegotiatedFormat
        let formats: StateBroadcast<NegotiatedFormat>
        let pace = StateBroadcast<SinkPace>(initial: .keepingUp)

        private var videoFrames = 0

        init(_ format: NegotiatedFormat) {
            self.format = format
            formats = StateBroadcast(initial: format)
        }

        var current: NegotiatedFormat { lock.withLock { format } }
        /// 这条会话收到过几幅画面。
        var videoFrameCount: Int { lock.withLock { videoFrames } }
        func received(_ frame: MediaFrame) {
            if case .video = frame { lock.withLock { videoFrames += 1 } }
        }

        /// 按约定：新值报出来的时候 `negotiated` 已经是它。
        func change(to next: NegotiatedFormat) {
            lock.withLock { format = next }
            formats.send(next)
        }
    }

    private let lock = NSLock()
    private var wanted = hd60
    private var sessions: [Live] = []

    /// 连成过几次。
    var connects: Int { lock.withLock { sessions.count } }
    /// 现在这条会话收到过几幅画面。
    var videoFramesInCurrentSession: Int { lock.withLock { sessions.last }?.videoFrameCount ?? 0 }

    /// 现在这条会话说它跟不跟得上。
    func report(_ pace: SinkPace) { lock.withLock { sessions.last }?.pace.send(pace) }

    /// 现在这条会话中途改了它要的格式；之后新建的会话要的也是它。
    func changeFormat(to format: NegotiatedFormat) {
        let live = lock.withLock { () -> Live? in
            wanted = format
            return sessions.last
        }
        live?.change(to: format)
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        AsyncThrowingStream { $0.yield(.appeared(PacedSink.peer)) }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let live = lock.withLock { () -> Live in
            let live = Live(wanted)
            sessions.append(live)
            return live
        }
        return Session(live: live)
    }

    private struct Session: SinkSession {
        let live: Live
        var negotiated: NegotiatedFormat { live.current }
        let inputEvents = AsyncStream<InputEvent> { _ in }
        var formatChanges: AsyncStream<NegotiatedFormat> { live.formats.subscribe() }
        var paceChanges: AsyncStream<SinkPace> { live.pace.subscribe() }

        func send(_ frame: MediaFrame) async throws { live.received(frame) }

        func teardown() async {
            live.formats.finish()
            live.pace.finish()
        }
    }
}
