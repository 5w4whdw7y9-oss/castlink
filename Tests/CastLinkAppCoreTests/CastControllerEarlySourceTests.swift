import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

private let small = HeldSink.standard
private let large = NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)
private let wide = NegotiatedFormat(width: 2336, height: 816, fps: 60, videoCodec: .h264, hasAudio: false)
private let fast = NegotiatedFormat(width: 1280, height: 720, fps: 60, videoCodec: .h264, hasAudio: false)

private func streamingFormat(_ snapshot: CastSnapshot) -> NegotiatedFormat? {
    guard case .streaming(let format)? = snapshot.session?.phase else { return nil }
    return format
}

/// 一套仿真世界，接收端换成连接卡得住的那一种（`HeldSink`）：内容源起没起、接收端连没连上，用例分得开。
private struct Rig: Sendable {
    let world: World
    let sink = HeldSink()
    let controller: CastController

    init(picturesLater: Bool = true, startsSourceEarly: Bool = true) {
        world = World(picturesLater: picturesLater)
        controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store,
                startsSourceEarly: startsSourceEarly))
    }

    func row() async throws -> ReceiverRow {
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        return try unwrap(await controller.snapshot.receivers.rows.first)
    }

    /// 投一次、出画面、停：这台接收端要的画面格式就记下了。
    func castOnceAndStop() async throws {
        await controller.cast(to: try await row())
        let world = self.world
        try await waitUntil("第一次：内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("第一次：出画面了") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
    }

    /// 再投这一台，接收端那一头卡着不让连上。返回时第二个内容源已经先起来了。
    func castAgainWithTheReceiverHeld() async throws {
        sink.holdConnects()
        await controller.cast(to: try await row())
        let (world, sink) = (self.world, self.sink)
        try await waitUntil("第二次：接收端那一头卡着，内容源已经先起来了") {
            sink.connectsBegun == 2 && world.captures.count == 2
                && world.captures.latestSource?.isStarted == true
        }
    }

    func notes(_ topic: String) -> [DiagnosticNote] { world.notes.notes(about: topic) }
}

/// 「启动之后画面才来」的内容源（车载界面）投给一台记着画面格式的接收端：内容源不等接收端连上就先起来
/// （`EarlySource`），接收端连上之后接上去；对不上就停掉、照平常的次序新起一个。
final class CastControllerEarlySourceTests: XCTestCase {
    /// 头一次投这台接收端（没有记着的格式）：照平常的次序，接收端连上之后内容源才起。
    func testTheFirstCastToAReceiverKeepsTheUsualOrder() async throws {
        let rig = Rig()
        rig.sink.holdConnects()
        await rig.controller.cast(to: try await rig.row())
        let sink = rig.sink
        try await waitUntil("接收端那一头卡着") { sink.connectsBegun == 1 }
        XCTAssertEqual(rig.world.captures.latestSource?.isStarted, false, "接收端没连上，内容源不起")
        XCTAssertEqual(rig.notes("cast.source.early").count, 0)

        rig.sink.releaseConnects()
        let world = rig.world
        try await waitUntil("连上之后内容源起来了") { world.captures.latestSource?.isStarted == true }
        XCTAssertEqual(rig.notes("cast.source.attach").count, 0, "没有先起，也就没有「接上」这一笔")
        await rig.controller.stopCasting()
    }

    /// 再投同一台：接收端还没连上，内容源已经按记着的格式起来了；接收端连上之后接上去——不新起内容源，
    /// 之前出的帧不发，接收端收到的第一帧是关键帧，不用等内容源出新画面。
    func testTheSecondCastStartsTheSourceBeforeTheReceiverConnectsAndJoinsIt() async throws {
        let rig = Rig()
        try await rig.castOnceAndStop()
        try await rig.castAgainWithTheReceiverHeld()

        let early = try XCTUnwrap(rig.notes("cast.source.early").first)
        XCTAssertEqual(
            [early["n"], early["width"], early["height"], early["codec"]], ["2", "1280", "720", "h264"])
        XCTAssertEqual(rig.world.captures.latestSource?.startedFormat, small)
        let topics = rig.world.notes.topics
        let secondStart = try XCTUnwrap(topics.lastIndex(of: "cast.start"))
        let earlyNote = try XCTUnwrap(topics.firstIndex(of: "cast.source.early"))
        XCTAssertLessThan(secondStart, earlyNote, "这一遍的第一笔还是 cast.start")
        guard case .connecting? = await rig.controller.snapshot.session?.phase else {
            return XCTFail("接收端还没连上，界面上还是「正在连接」")
        }

        // 接收端连上之前内容源出的画面：不攒、不发。
        for index in 0..<3 { try await rig.world.emitFrame(index) }
        XCTAssertEqual(rig.sink.connects, 1, "第二条会话还没建")

        rig.sink.releaseConnects()
        let sink = rig.sink
        try await waitUntil("接上了，接收端收到了画面") { !sink.videoFrames(inSession: 2).isEmpty }
        XCTAssertEqual(sink.videoFrames(inSession: 2).first?.keyframe, true, "接上之后的第一帧是关键帧")
        try await waitUntil("出画面了") { isStreaming(await rig.controller.snapshot) }
        XCTAssertEqual(rig.world.captures.count, 2, "接上的就是先起的那一个，没有再起")
        let attach = try XCTUnwrap(rig.notes("cast.source.attach").first)
        XCTAssertEqual([attach["n"], attach["outcome"]], ["2", "joined"])
        try await waitUntil("带画面的关键帧放行了，记了一笔") { rig.notes("cast.source.keyframe").count == 1 }
        // 先丢的加上接上之后、关键帧之前没发的，正好是之前出的那三帧里没到接收端的。
        let dropped = Int(attach["dropped"] ?? "") ?? -1
        let skipped = Int(rig.notes("cast.source.keyframe").first?["skipped"] ?? "") ?? -1
        XCTAssertGreaterThanOrEqual(dropped, 0)
        XCTAssertGreaterThanOrEqual(skipped, 0)
        XCTAssertLessThanOrEqual(dropped + skipped, 3)

        // 之后照常：内容源出一帧，接收端收一帧。
        let before = sink.videoFrames(inSession: 2).count
        try await rig.world.emitFrame(3)
        try await waitUntil("新的一帧到了接收端") { sink.videoFrames(inSession: 2).count > before }
        await rig.controller.stopCasting()
        XCTAssertEqual(rig.world.captures.latestSource?.isStopped, true)
    }

    /// 接收端这一次要的尺寸和记着的不一样（自己定尺寸的接收端换了设置、车机换了布局）：先起的那一个
    /// 停掉，按新尺寸新起一个；这一次投屏不结束、不重连接收端。记着的换成新的。
    func testAReceiverThatNowWantsAnotherSizeGetsAFreshSource() async throws {
        let rig = Rig()
        try await rig.castOnceAndStop()
        rig.sink.setFormat(large)
        try await rig.castAgainWithTheReceiverHeld()
        XCTAssertEqual(rig.world.captures.source(2)?.startedFormat, small, "先起用的是记着的")

        rig.sink.releaseConnects()
        let world = rig.world
        try await waitUntil("新起了第三个内容源") {
            world.captures.count == 3 && world.captures.latestSource?.isStarted == true
        }
        XCTAssertEqual(world.captures.source(2)?.isStopped, true, "先起的那一个停了")
        XCTAssertEqual(world.captures.source(3)?.startedFormat, large, "新起的按接收端现在要的来")
        let attach = try XCTUnwrap(rig.notes("cast.source.attach").first)
        XCTAssertEqual(
            [attach["outcome"], attach["reason"], attach["from"], attach["to"]],
            ["restarted", "format", "1280x720@30 h264", "1920x1080@30 h264"])

        try await world.emitFrame(0)
        try await waitUntil("按新尺寸出画面了") { streamingFormat(await rig.controller.snapshot) == large }
        XCTAssertEqual(rig.sink.connects, 2, "接收端只连了这一次，没有因此重连")
        XCTAssertEqual(rig.notes("cast.start").count, 2, "还是这一遍，没有另开一遍")
        let row = try await rig.row()
        try await waitUntil("记着的换成了新的") {
            ReceiverMemory(store: world.store).lastFormat(of: row.peer) == large
        }
        await rig.controller.stopCasting()
    }

    /// 内容源先起来了，接收端却没连上：这一次投屏照常以「连不上」结束，先起的内容源跟着停（没人接它）。
    func testWhenTheReceiverNeverConnectsTheEarlySourceIsStopped() async throws {
        let rig = Rig()
        try await rig.castOnceAndStop()
        rig.sink.failNextConnect(TransportError.closed)
        try await rig.castAgainWithTheReceiverHeld()

        rig.sink.releaseConnects()
        try await waitUntil("这一次投屏结束了") {
            let snapshot = await rig.controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let failure = await rig.controller.snapshot.lastFailure
        XCTAssertNotNil(failure, "是失败，原因在接收端那一头")
        XCTAssertEqual(rig.world.captures.latestSource?.isStopped, true, "先起的内容源停了")
        XCTAssertEqual(rig.world.captures.count, 2)
        XCTAssertEqual(rig.notes("cast.source.attach").count, 0, "没接上过")
    }

    /// 接收端还没连上用户就点了停止：先起的内容源停掉，`stopCasting` 返回时什么都不剩；再投照常。
    func testStoppingWhileTheReceiverIsStillConnectingStopsTheEarlySource() async throws {
        let rig = Rig()
        try await rig.castOnceAndStop()
        try await rig.castAgainWithTheReceiverHeld()

        await rig.controller.stopCasting()
        XCTAssertEqual(rig.world.captures.source(2)?.isStopped, true)
        let session = await rig.controller.snapshot.session
        XCTAssertNil(session)
        XCTAssertEqual(rig.notes("cast.source.attach").count, 0)

        rig.sink.releaseConnects()
        await rig.controller.cast(to: try await rig.row())
        let (world, sink) = (rig.world, rig.sink)
        try await waitUntil("第三次：先起的接上了") {
            world.captures.count == 3 && rig.notes("cast.source.attach").count == 1
        }
        try await world.emitFrame(0)
        try await waitUntil("第三次：出画面了") { isStreaming(await rig.controller.snapshot) }
        XCTAssertEqual(sink.connects, 2)
        await rig.controller.stopCasting()
    }

    /// 不是「启动之后画面才来」的内容源：记着格式也不先起，次序和原来一样。
    func testASourceWhosePictureIsReadyAtOnceIsNotStartedEarly() async throws {
        let rig = Rig(picturesLater: false)
        try await rig.castOnceAndStop()
        rig.sink.holdConnects()
        await rig.controller.cast(to: try await rig.row())
        let sink = rig.sink
        try await waitUntil("第二次：接收端那一头卡着") { sink.connectsBegun == 2 }
        XCTAssertEqual(rig.world.captures.latestSource?.isStarted, false)
        XCTAssertEqual(rig.notes("cast.source.early").count, 0)
        rig.sink.releaseConnects()
        await rig.controller.stopCasting()
    }

    /// 组合根把「先起」关掉（调试时拿来对照）：记着格式也不先起，次序和原来一样。
    func testWithEarlyStartSwitchedOffTheUsualOrderIsKept() async throws {
        let rig = Rig(startsSourceEarly: false)
        try await rig.castOnceAndStop()
        rig.sink.holdConnects()
        await rig.controller.cast(to: try await rig.row())
        let sink = rig.sink
        try await waitUntil("第二次：接收端那一头卡着") { sink.connectsBegun == 2 }
        XCTAssertEqual(rig.world.captures.latestSource?.isStarted, false)
        XCTAssertEqual(rig.notes("cast.source.early").count, 0)
        rig.sink.releaseConnects()
        await rig.controller.stopCasting()
    }

    /// 「分辨率上限」改了之后记着的格式不作数：下一次不先起（不然会按旧尺寸白起一通）。
    func testChangingTheResolutionLimitForgetsTheRememberedFormats() async throws {
        let rig = Rig()
        try await rig.castOnceAndStop()
        var settings = await rig.controller.snapshot.settings
        settings.maxFrameRate = 30
        await rig.controller.updateSettings(settings)
        let row = try await rig.row()
        XCTAssertEqual(
            ReceiverMemory(store: rig.world.store).lastFormat(of: row.peer), small, "改别的设置不动它")

        settings.resolution = .hd720
        await rig.controller.updateSettings(settings)
        XCTAssertNil(ReceiverMemory(store: rig.world.store).lastFormat(of: row.peer))

        rig.sink.holdConnects()
        await rig.controller.cast(to: row)
        let sink = rig.sink
        try await waitUntil("第二次：接收端那一头卡着") { sink.connectsBegun == 2 }
        XCTAssertEqual(rig.world.captures.latestSource?.isStarted, false, "没有记着的格式，不先起")
        rig.sink.releaseConnects()
        await rig.controller.stopCasting()
    }

    /// 「帧率上限」调低之后的头一次：记着的是 60 帧，先起的那一个按现在的上限 30 帧起，接收端连上之后
    /// 接得上——新上限当场作数，也不用重来（以前按记着的 60 帧起、照样接上，
    /// 这一次内容源一直出 60 帧）。
    func testAfterLoweringTheFrameRateLimitTheEarlySourceStartsAtTheNewLimitAndJoins() async throws {
        let rig = Rig()
        rig.sink.setFormat(fast)
        try await rig.castOnceAndStop()
        let row = try await rig.row()
        XCTAssertEqual(ReceiverMemory(store: rig.world.store).lastFormat(of: row.peer), fast)

        var settings = await rig.controller.snapshot.settings
        settings.maxFrameRate = 30
        await rig.controller.updateSettings(settings)
        try await rig.castAgainWithTheReceiverHeld()
        XCTAssertEqual(rig.notes("cast.source.early").first?["fps"], "30")
        XCTAssertEqual(rig.world.captures.source(2)?.startedFormat, small, "先起就按现在的上限")

        rig.sink.releaseConnects()
        try await waitUntil("接上了") { rig.notes("cast.source.attach").count == 1 }
        XCTAssertEqual(rig.notes("cast.source.attach").first?["outcome"], "joined")
        try await rig.world.emitFrame(0)
        try await waitUntil("按 30 帧出画面了") { streamingFormat(await rig.controller.snapshot) == small }
        XCTAssertEqual(rig.world.captures.count, 2, "没有再起")
        await rig.controller.stopCasting()
    }

    /// 「帧率上限」调高之后的头一次：记着的是当时压到的 30 帧，接收端这一次谈成 60 帧。先起的那一个不接
    /// （接上去就是一直出 30 帧），停掉、按 60 帧新起一个；记着的换成 60 帧，再下一次就接得上了。
    func testAfterRaisingTheFrameRateLimitTheEarlySourceIsReplacedByOneAtTheNewRate() async throws {
        let rig = Rig()
        rig.sink.setFormat(fast)
        var settings = await rig.controller.snapshot.settings
        settings.maxFrameRate = 30
        await rig.controller.updateSettings(settings)
        try await rig.castOnceAndStop()
        let row = try await rig.row()
        XCTAssertEqual(
            ReceiverMemory(store: rig.world.store).lastFormat(of: row.peer), small, "记的是压过帧率的")

        settings.maxFrameRate = 60
        await rig.controller.updateSettings(settings)
        try await rig.castAgainWithTheReceiverHeld()
        XCTAssertEqual(rig.world.captures.source(2)?.startedFormat, small, "先起用的是记着的 30 帧")

        rig.sink.releaseConnects()
        let world = rig.world
        try await waitUntil("新起了第三个内容源") {
            world.captures.count == 3 && world.captures.latestSource?.isStarted == true
        }
        XCTAssertEqual(world.captures.source(2)?.isStopped, true, "先起的那一个停了")
        XCTAssertEqual(world.captures.source(3)?.startedFormat, fast, "新起的按 60 帧来")
        let attach = try XCTUnwrap(rig.notes("cast.source.attach").first)
        XCTAssertEqual(
            [attach["outcome"], attach["reason"], attach["from"], attach["to"]],
            ["restarted", "format", "1280x720@30 h264", "1280x720@60 h264"])
        try await world.emitFrame(0)
        try await waitUntil("按 60 帧出画面了") { streamingFormat(await rig.controller.snapshot) == fast }
        try await waitUntil("记着的换成了 60 帧") {
            ReceiverMemory(store: world.store).lastFormat(of: row.peer) == fast
        }
        XCTAssertEqual(rig.sink.connects, 2, "接收端没有因此重连")
        await rig.controller.stopCasting()
    }

    /// 先起的内容源一起来，记着的昼夜就送进去了，不等接收端连上（车载界面一出来就是对的样子）。
    func testDayNightReachesTheEarlySourceBeforeTheReceiverConnects() async throws {
        let rig = Rig()
        await rig.controller.phoneAppearanceChanged(isDark: true)
        try await rig.castOnceAndStop()
        try await rig.castAgainWithTheReceiverHeld()
        try await waitUntil("第二遍的昼夜已经交给内容源了") {
            rig.notes("cast.daynight").contains { $0["n"] == "2" && $0["night"] == "1" }
        }
        XCTAssertEqual(rig.sink.connects, 1, "这时接收端还没连上")
        rig.sink.releaseConnects()
        await rig.controller.stopCasting()
    }

    /// 出着画面时车机换了布局、内容源跟不上，控制器重新开始的那一次不先起：照平常的次序，车机重新连上、
    /// 谈成新尺寸之后内容源才起，只起一个（记着的还是旧尺寸，按它先起会白起一通）。整条链路是真的
    /// （亿连宿 + 虚拟车机）。下一次再投这台车机，先起用的就是新尺寸。
    func testTheRestartAfterALayoutChangeKeepsTheUsualOrder() async throws {
        let world = World(reformats: false, picturesLater: true)
        let car = world.startCar()
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        await controller.cast(to: row)
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }

        // 车机换了尺寸、内容源跟不上：控制器停了重来，再去连同一台车机要等满冷却。
        let resized = world.clock.scheduledCount
        await car.reconfigure(width: 2348, height: 816)
        await world.passTheInviteCooldown(since: resized)
        try await waitUntil("重新开始的那一次：内容源按新尺寸起来了") {
            world.captures.count == 2 && world.captures.latestSource?.startedFormat == wide
        }
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format"])
        XCTAssertEqual(world.notes.notes(about: "cast.source.early").count, 0, "两次都没有先起")
        try await world.emitFrame(0)
        try await waitUntil("按新尺寸出画面了") { streamingFormat(await controller.snapshot) == wide }
        try await waitUntil("新尺寸的画面到了车机") { await car.recorder.videoCount() >= 2 }
        await controller.stopCasting()

        // 再投：先起用的是刚记下的新尺寸，车机连上之后接得上，只起这一个。
        let again = world.clock.scheduledCount
        await controller.cast(to: row)
        await world.passTheInviteCooldown(since: again)
        try await waitUntil("第三次：先起的接上了") {
            world.notes.notes(about: "cast.source.attach").count == 1
        }
        let early = try XCTUnwrap(world.notes.notes(about: "cast.source.early").first)
        XCTAssertEqual([early["n"], early["width"], early["height"]], ["3", "2336", "816"])
        XCTAssertEqual(world.notes.notes(about: "cast.source.attach").first?["outcome"], "joined")
        XCTAssertEqual(world.captures.count, 3)
        let shown = await car.recorder.videoCount()
        try await world.emitFrame(0)
        try await waitUntil("第三次的画面到了车机") { await car.recorder.videoCount() > shown }
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "车机每一次收到的第一帧都是它要的尺寸的关键帧")
        let failure = await controller.snapshot.lastFailure
        XCTAssertNil(failure)
        await controller.stopCasting()
    }
}
