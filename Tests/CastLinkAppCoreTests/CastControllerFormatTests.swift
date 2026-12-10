import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

/// 车机两档屏区（要 1908×672、2348×816）各自谈成的格式：宽向下取到 16 的倍数；帧率是默认的上限 60
/// （车机的视频配置里帧率字段是 0，由宿的上限和设置定）。
private let narrow = NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: false)
private let wide = NegotiatedFormat(width: 2336, height: 816, fps: 60, videoCodec: .h264, hasAudio: false)

/// 快照里这一次投屏正在出的画面格式；没在出画面为 nil。
private func streamingFormat(_ snapshot: CastSnapshot) -> NegotiatedFormat? {
    if case .streaming(let format)? = snapshot.session?.phase { return format }
    return nil
}

/// 车机收到的关键帧里，各是哪一档尺寸（拿车机首帧校验的算法认），按到达的先后。认不出来的记「?」。
private func keyframeSizes(_ car: VirtualEasyConnCar) async -> [String] {
    await car.recorder.frames.compactMap { frame -> String? in
        guard case .video(let video) = frame, video.keyframe else { return nil }
        for (width, height) in [(1904, 672), (2336, 816)]
        where EasyConnFirstFrameCheck.accepts(
            firstFrame: video.annexB, repliedWidth: width, repliedHeight: height)
        {
            return "\(width)x\(height)"
        }
        return "?"
    }
}

/// 车机改了它要的画面尺寸：控制器这一层看到的。整条链路是真的：内容源（合成采集）→ 编排器 →
/// 亿连宿 → 虚拟车机。
final class CastControllerFormatTests: XCTestCase {
    private func startCasting(_ world: World) async throws -> CastController {
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        return controller
    }

    /// 会话中途车机改了屏区尺寸：快照里的格式当场跟着换，投屏不断、不算重连，画面按新尺寸接着到车机。
    func testTheSnapshotFollowsAResizeInTheMiddleOfACast() async throws {
        let world = World()
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        var snapshot = await controller.snapshot
        XCTAssertEqual(streamingFormat(snapshot), narrow)

        let replied = await car.reconfigure(width: 2348, height: 816)
        XCTAssertEqual(replied?.width, 2336)
        try await waitUntil("快照里换成新尺寸") { streamingFormat(await controller.snapshot) == wide }
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.reconnects, 0, "没有断线重连")
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(world.notes.notes(about: "session.interrupted"), [])

        try await waitUntil("静止的屏幕按新尺寸重编的关键帧到了车机") {
            await keyframeSizes(car) == ["1904x672", "2336x816"]
        }
        try await world.emitFrame(1)
        try await waitUntil("之后的画面照常到车机") { await car.recorder.videoCount() == 3 }
        await controller.stopCasting()
    }

    /// 车机换了一档布局再连：重连上之后快照里是新尺寸，车机在新会话里收到的第一帧就是新尺寸的关键帧。
    func testTheSnapshotShowsTheNewSizeAfterReconnectingAtADifferentSize() async throws {
        let world = World()
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }

        car.setRequestedSize(width: 2348, height: 816)
        await world.dropTheSessionAndPassTheBackoff()
        try await waitUntil("退避到期后接上") {
            let snapshot = await controller.snapshot
            return isStreaming(snapshot) && snapshot.session?.reconnects == 1
        }
        let snapshot = await controller.snapshot
        XCTAssertEqual(streamingFormat(snapshot), wide)
        try await waitUntil("新会话里车机拿到新尺寸的关键帧") {
            await keyframeSizes(car) == ["1904x672", "2336x816"]
        }
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "新会话的首帧校验没有拒掉任何一帧")
        await controller.stopCasting()
    }

    // MARK: 内容源不能在投屏中途换尺寸（车载界面的源就是这样）

    /// 等控制器重新开始的那一次出画面：新建了第 `sources` 个内容源，谈成的是 `format`。控制器停了重来、再去
    /// 邀请同一台车机之前，亿连宿要等满对它的冷却：等那只闹钟挂上（`mark` 之后挂的），正好拨过它。
    /// - Parameter mark: 让它重新开始的那一步之前钟上的记号（车机换尺寸之前；是断了重连才谈成新尺寸的，
    ///   就是退避那只闹钟拨过去之前——`VirtualClock.pass` 的返回值）。
    private func waitUntilRestarted(
        _ world: World, _ controller: CastController, since mark: Int, sources: Int,
        at format: NegotiatedFormat, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        await world.passTheInviteCooldown(since: mark, file: file, line: line)
        try await waitUntil("重新开始的这一次按 \(format.width)×\(format.height) 出画面", file: file, line: line) {
            let now = streamingFormat(await controller.snapshot)
            return world.captures.count == sources && now == format
        }
    }

    /// 车机换了一档布局再连，而内容源不能在投屏中途换尺寸：不进失败页，控制器自己重新开始一次——
    /// 新建一个内容源，按车机现在要的尺寸谈。车机在新的一次里收到的第一帧就是新尺寸的关键帧。
    func testASourceThatCannotResizeIsRestartedAtTheSizeTheCarNowWants() async throws {
        let world = World(reformats: false)
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }

        car.setRequestedSize(width: 2348, height: 816)
        // 断了 → 退避 → 连回来谈成的是新尺寸，内容源跟不上 → 控制器停了重来。
        let dropped = world.dropTheSession()
        let reconnecting = await world.clock.pass(
            ReconnectPolicy().backoff, armedSince: dropped, "会话断了，重连前的退避")
        try await waitUntilRestarted(world, controller, since: reconnecting, sources: 2, at: wide)
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure, "不是失败")
        XCTAssertNil(snapshot.lastEnding, "这一次投屏没有结束，只是从头再来")
        XCTAssertEqual(snapshot.session?.source, TestScreenSource.sourceID, "还是原来那种内容")

        try await world.emitFrame(0)
        try await waitUntil("新尺寸的关键帧到了车机") { await keyframeSizes(car) == ["1904x672", "2336x816"] }
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "新的一次里首帧校验没有拒掉任何一帧")

        // 现场记录里看得出是怎么回事：上一次因为格式变了结束，下一次是为这个开始的。
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format"])
        let ended = world.notes.notes(about: "cast.end")
        XCTAssertEqual(ended.map { $0["cause"] }, ["formatChanged"])
        XCTAssertEqual([ended.first?["from"], ended.first?["to"]], ["1904x672@60 h264", "2336x816@60 h264"])
        XCTAssertEqual(ended.first?["frames"], "2", "上一次出过画面")
        await controller.stopCasting()
        XCTAssertEqual(world.notes.notes(about: "cast.end").last?["cause"], "stoppedInApp")
    }

    /// 会话中途车机改了屏区尺寸（同一条连接上又发了一次视频配置），内容源换不了：同样重新开始一次。
    func testAResizeInTheMiddleOfACastRestartsASourceThatCannotResize() async throws {
        let world = World(reformats: false)
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }

        let resized = world.clock.scheduledCount
        await car.reconfigure(width: 2348, height: 816)
        try await waitUntilRestarted(world, controller, since: resized, sources: 2, at: wide)
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure)
        try await world.emitFrame(0)
        try await waitUntil("新尺寸的关键帧到了车机") { await keyframeSizes(car).last == "2336x816" }
        await controller.stopCasting()
    }

    /// 每次重新开始之后都出过画面：下一次格式再变照样重来，次数从头数（车机来回换布局不会把次数用光）。
    func testEveryRestartThatShowedPictureStartsTheCountAgain() async throws {
        let world = World(reformats: false)
        let car = world.startCar()
        let controller = try await startCasting(world)
        var shown = 0
        let sizes = [(2348, 816, wide), (1908, 672, narrow), (2348, 816, wide), (1908, 672, narrow)]
        for (round, size) in sizes.enumerated() {
            try await world.emitFrame(0)
            shown += 1
            let expected = shown
            try await waitUntil("第 \(round + 1) 次的画面到了车机") { await car.recorder.videoCount() == expected }
            let resized = world.clock.scheduledCount
            await car.reconfigure(width: size.0, height: size.1)
            try await waitUntilRestarted(world, controller, since: resized, sources: round + 2, at: size.2)
        }
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastFailure, "重来了 4 次（多于上限 3 次），因为每次之间都出过画面")
        XCTAssertEqual(world.captures.count, 5)
        await controller.stopCasting()
    }

    /// 连着重新开始三次、中间一帧画面都没出过：不再试，这次投屏照常以失败结束（不然会没完没了）。
    func testRestartingForANewSizeGivesUpAfterThreeTimesWithoutAnyPicture() async throws {
        let world = World(reformats: false)
        let car = world.startCar()
        let controller = try await startCasting(world)
        let sizes = [(2348, 816, wide), (1908, 672, narrow), (2348, 816, wide)]
        for (round, size) in sizes.enumerated() {
            let resized = world.clock.scheduledCount
            await car.reconfigure(width: size.0, height: size.1)
            try await waitUntilRestarted(world, controller, since: resized, sources: round + 2, at: size.2)
        }
        await car.reconfigure(width: 1908, height: 672)
        try await waitUntil("第四次不再重来，这次投屏结束") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let failure = try unwrap(await controller.snapshot.lastFailure)
        XCTAssertEqual(failure.stage, .negotiation)
        XCTAssertEqual(failure.reason, .formatNotSupported)
        XCTAssertEqual(world.captures.count, 4, "一共建过 4 个内容源：最初那个，加重来的 3 次")
        XCTAssertEqual(
            world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format", "format", "format"])
        XCTAssertEqual(
            world.notes.notes(about: "cast.end").map { $0["cause"] },
            ["formatChanged", "formatChanged", "formatChanged", "failed"])
    }
}
