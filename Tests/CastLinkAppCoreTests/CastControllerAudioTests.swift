import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 递增的声音包序号：边送边等自动恢复时用。
private final class PacketCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ start: Int) { value = start }
    func take() -> Int {
        lock.withLock {
            defer { value += 1 }
            return value
        }
    }
}

/// 用例里拨的墙上的钟。
private final class WallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(by seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}

/// 快照里这一次投屏的声音情况。
private func audio(_ controller: CastController) async -> SessionAudio? {
    await controller.snapshot.session?.audio
}

/// 用户在车机上切到收音机（车机别的音源永久拿走声音）。
///
/// 先等车机确实收到了我们至今发的声音：宿报「在出声」是声明发出去的那一刻，车机收到要晚一点。
/// 不等的话，「切走」可能抢在那次声明到达之前——那是另一个场景（声明撞上用户切台），不是这些用例要看的。
private func switchCarToRadio(_ car: VirtualEasyConnCar, afterHearing packets: Int) async throws {
    try await waitUntil("车机收到 \(packets) 包声音") { await car.recorder.audioCount() >= packets }
    await car.changeAudioFocus(.lostPermanently)
}

/// 控制器这一层的声音：快照里的声音情况、「投屏时传输声音」开关对下一次投屏生效、
/// 重连和自动连接时不打断车机正在放的。整条链路是真的：内容源（合成采集）→ 编排器 → 亿连宿 → 虚拟车机。
/// 这里的内容源（合成采集）不认「投屏时传输声音」——开关关着它照样交声音，所以关着的那几条看得到「交来了也不往
/// 车机送」；认开关的车载界面源关着时不向手机要声音，在 `AudioCapabilitySwitchesFullChainTests`。
final class CastControllerAudioTests: XCTestCase {
    private func discoverCar(_ world: World, _ controller: CastController) async throws -> ReceiverRow {
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        return try unwrap(await controller.snapshot.receivers.rows.first)
    }

    /// 投上并出画面，返回控制器。
    private func startCasting(_ world: World) async throws -> CastController {
        let controller = world.controller()
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        return controller
    }

    /// 投上并出画面；这一个控制器的墙上的钟归用例拨，好摆「过了十分钟」。
    private func startCasting(_ world: World, wall: WallClock) async throws -> CastController {
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: [world.sink, SelfSizedSink()], sources: world.sources,
            store: world.store)
        environment.wallClock = { wall.now }
        let controller = CastController(environment)
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        return controller
    }

    /// 用户点了停止之后要再自动连上，只有一条路：满了十分钟，回到前台重新找（见
    /// `CastControllerAutoConnectAfterStopTests`）。车机一直在广播。
    private func comeBackTenMinutesLaterAndGetAutoConnected(
        _ world: World, _ controller: CastController, _ wall: WallClock
    ) async throws {
        let mark = world.clock.scheduledCount
        await controller.applicationDidEnterBackground()
        wall.advance(by: 11 * 60)
        await controller.applicationWillEnterForeground()
        await world.passTheInviteCooldown(since: mark)
        try await waitUntil("自动连上并出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(world.notes.notes(about: "cast.start").last?["by"], "auto")
    }

    /// 送一包声音（882 帧，正好 20 毫秒）。
    private func emitPacket(_ world: World, _ index: Int) async throws {
        try await world.emitAudio(frames: 882, ptsNanos: Int64(index) * 20_000_000)
    }

    /// 让当前会话断一次并等它重连上。
    private func reconnect(_ world: World, _ controller: CastController, frame: Int) async throws {
        let before = try unwrap(await controller.snapshot.session?.reconnects)
        await world.dropTheSessionAndPassTheBackoff(framePtsNanos: Int64(frame) * 33_333_333)
        try await waitUntil("退避到期后接上") {
            let snapshot = await controller.snapshot
            return isStreaming(snapshot) && snapshot.session?.reconnects == before + 1
        }
    }

    // MARK: 快照里的声音情况

    func testTheSnapshotFollowsTheSoundAtTheCar() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let controller = try await startCasting(world)
        let quiet = await audio(controller)
        XCTAssertEqual(quiet, .idle, "带声音，但手机还没放东西")

        try await world.emitFrame(0)
        try await emitPacket(world, 0)
        try await waitUntil("在出声") { await audio(controller) == .playing }

        // 用户在车机上切到了收音机。
        try await switchCarToRadio(car, afterHearing: 1)
        try await waitUntil("车机在放别的") { await audio(controller) == .displaced }
        await controller.stopCasting()
    }

    /// 控制器整条链走完「被占 → 手机侧要回 → 声音自动回来、快照离开 .displaced 翻篇」：
    /// 覆盖同一次投屏内自动恢复，以及带着上一次「被占」自动连上后由控制器把 `inheritedDisplacement` 翻篇。
    func testSoundReturnsAutomaticallyThroughControllerWhenPhoneReclaimsAfterDisplacement() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let controller = try await startCasting(world)
        let firstSource = try XCTUnwrap(world.captures.latestSource)

        try await world.emitFrame(0)
        try await emitPacket(world, 0)
        try await waitUntil("在出声") { await audio(controller) == .playing }

        // 1. 同一次投屏内被车机拿走 → 手机侧要回 → 编排器重新声明，控制器快照翻回 .playing。
        try await switchCarToRadio(car, afterHearing: 1)
        try await waitUntil("车机在放别的") { await audio(controller) == .displaced }
        try await waitUntil("编排器已通知内容源声音被占") { firstSource.receiverHoldsAudio.last == true }

        firstSource.reclaimAudio()
        try await waitUntil("记录了手机侧要回声音") {
            world.notes.notes(about: "session.audio.returned").map { $0["by"] } == ["source"]
        }
        let heardBeforeFirstReturn = await car.recorder.audioCount()
        let packetNumber = PacketCounter(1)
        try await waitUntil("声音自动回来，快照离开 .displaced") {
            _ = try? await world.emitAudio(frames: 882, ptsNanos: Int64(packetNumber.take()) * 20_000_000)
            return await audio(controller) == .playing
        }
        try await waitUntil("车机收到第二次声明并收到新声音包") {
            let starts = await car.mirror.audioStarts
            let heard = await car.recorder.audioCount()
            return starts == 2 && heard > heardBeforeFirstReturn
        }

        // 2. 再次被占后非用户停收场，两分钟内自动连上带着 inheritedDisplacement：
        // 手机侧要回后，控制器必须把 inheritedDisplacement 翻篇，快照回到 .playing。
        let heardBeforeSecondSwitch = await car.recorder.audioCount()
        try await switchCarToRadio(car, afterHearing: heardBeforeSecondSwitch)
        try await waitUntil("再次被车机占着") { await audio(controller) == .displaced }

        world.captures.latestCapture?.finish()
        try await waitUntil("采集自然结束") { await controller.snapshot.session == nil }

        world.directory.withdraw(carServiceID)
        try await waitUntil("车机下线") { await controller.snapshot.receivers.rows.isEmpty }
        let reappears = world.clock.scheduledCount
        world.announceCar()
        await world.passTheInviteCooldown(since: reappears)
        try await waitUntil("两分钟内自动连上并出画面") { isStreaming(await controller.snapshot) }
        let inheritedState = await audio(controller)
        XCTAssertEqual(inheritedState, .displaced, "带着上一次的被占开始，快照先报 .displaced")

        let secondSource = try XCTUnwrap(world.captures.latestSource)
        try await waitUntil("新内容源也被告知声音正被占着") { secondSource.receiverHoldsAudio.last == true }
        secondSource.reclaimAudio()
        try await waitUntil("第二次手机侧要回已记") {
            world.notes.notes(about: "session.audio.returned").map { $0["by"] } == ["source", "source"]
        }
        try await waitUntil("带着被占开始的这一遍也能自动翻篇回到 .playing") {
            _ = try? await world.emitAudio(frames: 882, ptsNanos: Int64(packetNumber.take()) * 20_000_000)
            return await audio(controller) == .playing
        }
        try await waitUntil("车机收到第三次声明") { await car.mirror.audioStarts == 3 }
        await controller.stopCasting()
    }

    func testWhyThereIsNoSoundIsInTheSnapshot() async throws {
        // 源不出声音（没有声音采集）。
        let silentSource = World()
        silentSource.startCar()
        let first = try await startCasting(silentSource)
        let noSource = await audio(first)
        XCTAssertEqual(noSource, .off(.sourceHasNone))
        await first.stopCasting()

        // 接收端不收声音。
        let deafReceiver = World(withAudio: true)
        let second = deafReceiver.controller()
        await second.selectReceiverProtocol(SelfSizedSink.sinkID)
        try await second.cast(toHost: "10.0.0.9", port: 80, via: SelfSizedSink.sinkID)
        try await waitUntil("开始出画面") { isStreaming(await second.snapshot) }
        let noReceiver = await audio(second)
        XCTAssertEqual(noReceiver, .off(.receiverTakesNone))
        await second.stopCasting()

        // 开关关着开的投：声音留给手机自己走。
        let leftToPhone = World(withAudio: true)
        SettingsStore(store: leftToPhone.store).save(CastSettings(sendsAudio: false))
        leftToPhone.startCar()
        let third = try await startCasting(leftToPhone)
        let off = await audio(third)
        XCTAssertEqual(off, .off(.leftToPhone))
        await third.stopCasting()

        // 开关关着、源也没有声音：还是报「留给手机」——是用户自己定的，手机的声音去哪儿也只看它。
        let both = World()
        SettingsStore(store: both.store).save(CastSettings(sendsAudio: false))
        both.startCar()
        let fourth = try await startCasting(both)
        let reason = await audio(fourth)
        XCTAssertEqual(reason, .off(.leftToPhone))
        await fourth.stopCasting()
    }

    /// 内容源说「手机这一通里画面起来了、声音一路都没开」（`SourceActivity.phoneWithholdsAudio`；实车上见过：
    /// 开着「投屏时传输声音」，首页一直「暂无声音」，声音其实没进投屏）：快照里的声音是
    /// 「手机没交来」，不是「暂无声音」；内容源说手机开了声音流，就回到「暂无声音」。
    func testWhenTheSourceSaysThePhoneHandsOverNoSoundTheSnapshotSaysSoAndFollowsItBack() async throws {
        let world = World(withAudio: true)
        world.startCar()
        let controller = try await startCasting(world)
        let before = await audio(controller)
        XCTAssertEqual(before, .idle)
        let source = try XCTUnwrap(world.captures.latestSource)

        source.report(SourceActivity(phoneWithholdsAudio: true))
        try await waitUntil("快照说手机没把声音交来") { await audio(controller) == .off(.phoneSendsNone) }
        source.report(SourceActivity(phoneWithholdsAudio: false))
        try await waitUntil("手机开了声音流：回到暂无声音") { await audio(controller) == .idle }
        await controller.stopCasting()
    }

    // MARK: 开关

    /// 「投屏时传输声音」对下一次投屏生效。开着开的投，中途关掉：这一遍
    /// 照旧——快照还是在出声，声音照到车机，车机没收到停止，也没被请去切蓝牙音乐；设置当场存下。停了再投：这一遍
    /// 的声音留给手机，车机一包都收不到、没有声明，连成之后被请去切蓝牙音乐（`0x20210`）。
    func testTurningTheSwitchOffMidCastChangesNothingUntilTheNextCast() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await emitPacket(world, 0)
        try await waitUntil("在出声") { await audio(controller) == .playing }
        try await waitUntil("车机收到第 1 包声音") { await car.recorder.audioCount() == 1 }

        var settings = await controller.snapshot.settings
        settings.sendsAudio = false
        await controller.updateSettings(settings)
        let stillPlaying = await audio(controller)
        XCTAssertEqual(stillPlaying, .playing, "这一遍开投时开着：拨了不变")
        XCTAssertFalse(SettingsStore(store: world.store).load().sendsAudio, "开关的现状当场存下来了")
        for index in 1...3 { try await emitPacket(world, index) }
        try await waitUntil("声音照到车机") { await car.recorder.audioCount() == 4 }
        let stops = await car.mirror.audioStops
        XCTAssertEqual(stops, 0, "车机没收到停止声音")
        let acquiresMidCast = await car.mirror.bluetoothAudioAcquires
        XCTAssertEqual(acquiresMidCast, [], "这一遍没请车机切蓝牙音乐")

        await controller.stopCasting()
        try await waitUntil("车机认定上一次会话结束了") { await car.mirror.c2pEnded }
        let again = world.clock.scheduledCount
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        await world.passTheInviteCooldown(since: again)
        try await waitUntil("再次出画面") { isStreaming(await controller.snapshot) }
        let leftToPhone = await audio(controller)
        XCTAssertEqual(leftToPhone, .off(.leftToPhone), "下一次投屏：声音留给手机")
        try await waitUntil("车机被请去切蓝牙音乐") { await car.mirror.bluetoothAudioAcquires == [false] }
        // 这里的内容源不认开关、照样交声音：一包都不往车机送。拿一帧画面当界线。
        let videoBefore = await car.recorder.videoCount()
        for index in 4...6 { try await emitPacket(world, index) }
        try await world.emitFrame(1)
        try await waitUntil("画面照常上屏") { await car.recorder.videoCount() > videoBefore }
        let heard = await car.recorder.audioCount()
        XCTAssertEqual(heard, 4, "这一遍没有声音数据到车机")
        let starts = await car.mirror.audioStarts
        XCTAssertEqual(starts, 1, "这一遍没有声明声音（那 1 次是上一遍的）")
        await controller.stopCasting()
    }

    /// 反过来：关着开的投，中途打开——这一遍照旧不带声音（快照还是「留给手机」、声音到不了车机）；下一次投屏才带，
    /// 而且那一次不再请车机切蓝牙音乐。
    func testTurningTheSwitchOnMidCastChangesNothingUntilTheNextCast() async throws {
        let world = World(withAudio: true)
        SettingsStore(store: world.store).save(CastSettings(sendsAudio: false))
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await waitUntil("车机被请去切蓝牙音乐") { await car.mirror.bluetoothAudioAcquires == [false] }

        var settings = await controller.snapshot.settings
        settings.sendsAudio = true
        await controller.updateSettings(settings)
        let still = await audio(controller)
        XCTAssertEqual(still, .off(.leftToPhone), "这一遍开投时关着：拨了不变")
        XCTAssertTrue(SettingsStore(store: world.store).load().sendsAudio, "开关的现状当场存下来了")
        for index in 0...2 { try await emitPacket(world, index) }
        try await world.emitFrame(0)
        try await waitUntil("画面照常上屏") { await car.recorder.videoCount() >= 1 }
        let heard = await car.recorder.audioCount()
        XCTAssertEqual(heard, 0, "这一遍还是没有声音数据到车机")
        let starts = await car.mirror.audioStarts
        XCTAssertEqual(starts, 0)

        await controller.stopCasting()
        try await waitUntil("车机认定上一次会话结束了") { await car.mirror.c2pEnded }
        let again = world.clock.scheduledCount
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        await world.passTheInviteCooldown(since: again)
        try await waitUntil("再次出画面") { isStreaming(await controller.snapshot) }
        let fresh = await audio(controller)
        XCTAssertEqual(fresh, .idle, "下一次投屏：带声音")
        try await emitPacket(world, 3)
        try await waitUntil("在出声") { await audio(controller) == .playing }
        try await waitUntil("声音到车机") { await car.recorder.audioCount() == 1 }
        let acquires = await car.mirror.bluetoothAudioAcquires
        XCTAssertEqual(acquires, [false], "带声音的这一遍不请车机切蓝牙音乐（那 1 次是上一遍的）")
        await controller.stopCasting()
    }

    /// 开关关着的时候投屏，中途掉线自动重连：哪一条会话都不声明声音；整条会话重建后再请车机切一次蓝牙音乐。
    func testWithTheSwitchOffNoSessionDeclaresSoundEvenAfterAReconnect() async throws {
        let world = World(withAudio: true)
        SettingsStore(store: world.store).save(CastSettings(sendsAudio: false))
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await emitPacket(world, 0)

        try await reconnect(world, controller, frame: 1)
        for index in 1...3 { try await emitPacket(world, index) }
        try await world.emitFrame(2)
        try await waitUntil("新会话上画面照常") {
            await car.recorder.frames.contains { frame in
                guard case .video(let video) = frame else { return false }
                return SyntheticVideoEncoder.tag(of: video)?.frameIndex == 2
            }
        }
        let starts = await car.mirror.audioStarts
        XCTAssertEqual(starts, 0, "关着：首连和重连都不声明声音")
        let heard = await car.recorder.audioCount()
        XCTAssertEqual(heard, 0)
        let state = await audio(controller)
        XCTAssertEqual(state, .off(.leftToPhone))
        try await waitUntil("两条会话各请车机切了一次蓝牙音乐") {
            await car.mirror.bluetoothAudioAcquires == [false, false]
        }
        await controller.stopCasting()
    }

    // MARK: 重连与自动连接不打断车机正在放的

    /// 声音被车机切走之后掉线重连：新会话不声明声音，车机正在放的不被打断；快照里仍是「车机在放别的」。
    func testAfterTheCarTookTheSoundAReconnectDoesNotTakeItBack() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await emitPacket(world, 0)
        try await waitUntil("在出声") { await audio(controller) == .playing }
        try await switchCarToRadio(car, afterHearing: 1)
        try await waitUntil("车机在放别的") { await audio(controller) == .displaced }

        try await reconnect(world, controller, frame: 1)
        let afterReconnect = await audio(controller)
        XCTAssertEqual(afterReconnect, .displaced, "重连回来，那一行还在")
        for index in 1...3 { try await emitPacket(world, index) }
        try await world.emitFrame(2)
        try await waitUntil("新会话上画面照常") {
            await car.recorder.frames.contains { frame in
                guard case .video(let video) = frame else { return false }
                return SyntheticVideoEncoder.tag(of: video)?.frameIndex == 2
            }
        }
        let starts = await car.mirror.audioStarts
        XCTAssertEqual(starts, 1, "新会话没有声明声音")
        let steals = await car.mirror.audioFocusSteals
        XCTAssertEqual(steals, 0, "车机正在放的没有被打断")
        await controller.stopCasting()
    }

    /// 上一次投屏不是用户停的、结束时声音正被车机别的音源占着；之后上次的车机再出现、自动连上：
    /// 这不是用户的动作，这一次也先不出声，快照里仍是「车机在放别的」，不主动抢回声音。
    func testAnAutomaticConnectionAfterADisplacedCastStartsQuiet() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await world.emitFrame(0)
        try await emitPacket(world, 0)
        try await waitUntil("在出声") { await audio(controller) == .playing }
        try await switchCarToRadio(car, afterHearing: 1)
        try await waitUntil("车机在放别的") { await audio(controller) == .displaced }

        // 这一次自己结束了（采集结束），不是用户停的。
        world.captures.latestCapture?.finish()
        try await waitUntil("投屏结束") { await controller.snapshot.session == nil }

        // 车机下线再上线：自动连上。
        world.directory.withdraw(carServiceID)
        try await waitUntil("车下线") { await controller.snapshot.receivers.rows.isEmpty }
        let reappears = world.clock.scheduledCount
        world.announceCar()
        await world.passTheInviteCooldown(since: reappears)
        try await waitUntil("自动连上并出画面") { isStreaming(await controller.snapshot) }
        let quiet = await audio(controller)
        XCTAssertEqual(quiet, .displaced)
        for index in 1...3 { try await emitPacket(world, index) }
        try await world.emitFrame(0)
        try await waitUntil("画面照常") { await car.recorder.videoCount() >= 2 }
        let starts = await car.mirror.audioStarts
        XCTAssertEqual(starts, 1, "自动连上的这一次没有声明声音")
        let steals = await car.mirror.audioFocusSteals
        XCTAssertEqual(steals, 0)
        await controller.stopCasting()
    }

    /// 「接着上一次的静音」只管刚才的事：切到车机收音机之后熄火，过了两分钟以上——第二天
    /// 上车——车机再出现自动连上，从有声开始。两只钟都算：程序的钟过了两分钟，或者墙上的钟过了（手机睡着时
    /// 程序的钟不走）。
    func testAnAutomaticConnectionLongAfterADisplacedCastPlaysNormally() async throws {
        XCTAssertEqual(CastController.displacedAudioMemory, .seconds(120))
        for way in ["程序的钟过了两分钟", "墙上的钟过了三小时"] {
            let world = World(withAudio: true)
            let car = world.startCar()
            let wall = WallClock()
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store)
            environment.wallClock = { wall.now }
            let controller = CastController(environment)
            await controller.cast(to: try await discoverCar(world, controller))
            try await waitUntil("\(way)：开始出画面") { isStreaming(await controller.snapshot) }
            try await world.emitFrame(0)
            try await emitPacket(world, 0)
            try await waitUntil("\(way)：在出声") { await audio(controller) == .playing }
            try await switchCarToRadio(car, afterHearing: 1)
            try await waitUntil("\(way)：车机在放别的") { await audio(controller) == .displaced }
            world.captures.latestCapture?.finish()
            try await waitUntil("\(way)：投屏结束") { await controller.snapshot.session == nil }
            world.directory.withdraw(carServiceID)
            try await waitUntil("\(way)：车下线") { await controller.snapshot.receivers.rows.isEmpty }

            if way.hasPrefix("程序") {
                world.clock.advance(by: .seconds(121))
            } else {
                wall.advance(by: 3 * 3600)
            }
            let reappears = world.clock.scheduledCount
            world.announceCar()
            // 程序的钟走过的那一种，亿连宿对同一台车机的冷却早过了；只拨了墙上的钟的那一种还得等它。
            if !way.hasPrefix("程序") { await world.passTheInviteCooldown(since: reappears) }
            try await waitUntil("\(way)：自动连上并出画面") { isStreaming(await controller.snapshot) }
            let sound = await audio(controller)
            XCTAssertNotEqual(sound, .displaced, "\(way)：隔了这么久，不接着上一次的静音")
            try await emitPacket(world, 1)
            try await waitUntil("\(way)：照常出声") { await audio(controller) == .playing }
            await controller.stopCasting()
        }
    }

    /// 对照：同样的结束之后，用户自己点投屏——这是他的动作，照常出声。
    func testCastingAgainByHandAfterADisplacedCastPlaysNormally() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let controller = try await startCasting(world)
        try await emitPacket(world, 0)
        try await waitUntil("在出声") { await audio(controller) == .playing }
        try await switchCarToRadio(car, afterHearing: 1)
        try await waitUntil("车机在放别的") { await audio(controller) == .displaced }
        world.captures.latestCapture?.finish()
        try await waitUntil("投屏结束") { await controller.snapshot.session == nil }

        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let again = world.clock.scheduledCount
        await controller.cast(to: row)
        await world.passTheInviteCooldown(since: again)
        try await waitUntil("再次出画面") { isStreaming(await controller.snapshot) }
        let fresh = await audio(controller)
        XCTAssertEqual(fresh, .idle, "新的一次，不带着上一次的「被占用」")
        try await emitPacket(world, 1)
        try await waitUntil("照常出声") { await audio(controller) == .playing }
        try await waitUntil("车机收到新一次投屏的声明") { await car.mirror.audioStarts == 2 }
        await controller.stopCasting()
    }

    /// 那样结束之后，用户自己投了一次、又自己停了；之后（满了十分钟）又自动连上：照常出声。
    /// （「被占用」的记忆只管紧接着的那一次自动连接，用户自己投过就清了。）
    func testACastByHandInBetweenForgetsTheDisplacement() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let wall = WallClock()
        let controller = try await startCasting(world, wall: wall)
        try await emitPacket(world, 0)
        try await waitUntil("在出声") { await audio(controller) == .playing }
        try await switchCarToRadio(car, afterHearing: 1)
        try await waitUntil("车机在放别的") { await audio(controller) == .displaced }
        world.captures.latestCapture?.finish()
        try await waitUntil("投屏结束") { await controller.snapshot.session == nil }

        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let again = world.clock.scheduledCount
        await controller.cast(to: row)
        await world.passTheInviteCooldown(since: again)
        try await waitUntil("用户自己投的这一次出画面") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()

        try await comeBackTenMinutesLaterAndGetAutoConnected(world, controller, wall)
        let fresh = await audio(controller)
        XCTAssertEqual(fresh, .idle, "不带着更早那一次的「被占用」")
        await controller.stopCasting()
    }

    /// 用户自己停的那一次不算数：停止之后（满了十分钟）又自动连上，照常出声。
    func testAUserStopForgetsTheDisplacement() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let wall = WallClock()
        let controller = try await startCasting(world, wall: wall)
        try await emitPacket(world, 0)
        try await waitUntil("在出声") { await audio(controller) == .playing }
        try await switchCarToRadio(car, afterHearing: 1)
        try await waitUntil("车机在放别的") { await audio(controller) == .displaced }
        await controller.stopCasting()

        try await comeBackTenMinutesLaterAndGetAutoConnected(world, controller, wall)
        let fresh = await audio(controller)
        XCTAssertEqual(fresh, .idle)
        await controller.stopCasting()
    }

    /// 包装层（`CastPipeline.limited` / `TailoredSession`）必须把 `displaceAudio()` 原样转给里层会话，
    /// 不能回落到 `pauseAudio()`：否则重连或自动续投继承被占态时播报也会被拦掉。
    func testLimitedSinkForwardsDisplaceAudioSoPromptsStillPlay() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let limited = CastPipeline.limited(world.sink, by: CastSettings(), sourceProvidesAudio: true)
        let peer = DiscoveredPeer(id: "192.168.43.77:10930", name: "车机", sinkID: limited.id)
        let session = try await limited.connect(to: peer, env: world.runtime)
        await session.displaceAudio()

        var musicPCM = Data(repeating: 0x11, count: 1920)
        musicPCM[0] = 0x41
        var promptPCM = Data(repeating: 0x22, count: 960)
        promptPCM[0] = 0x52
        try await session.send(
            .audio(
                AudioFrame(
                    encoding: .pcm, payload: musicPCM, ptsNanos: 0, sampleRate: 48_000, channels: 2,
                    lane: .main)))
        try await session.send(
            .audio(
                AudioFrame(
                    encoding: .pcm, payload: promptPCM, ptsNanos: 20_000_000, sampleRate: 24_000,
                    channels: 1, lane: .alternate)))
        try await waitUntil("包装层转给里层后，播报照发而音乐不发") {
            await car.recorder.frames.contains { frame in
                if case .audio(let audio) = frame { return audio.payload.first == 0x52 }
                return false
            }
        }
        let marks = await car.recorder.frames.compactMap { frame -> UInt8? in
            if case .audio(let audio) = frame { return audio.payload.first }
            return nil
        }
        XCTAssertTrue(marks.contains(0x52), "播报必须发出")
        XCTAssertFalse(marks.contains(0x41), "音乐不得抢焦点发出")
        let steals = await car.mirror.audioFocusSteals
        XCTAssertEqual(steals, 0)
        await session.teardown()
    }
}
