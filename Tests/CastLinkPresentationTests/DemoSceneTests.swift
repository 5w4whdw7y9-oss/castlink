import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPresentation
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 预览用的每个定格场景，真的停在它说的那一刻；界面读出来的话也对。
final class DemoSceneTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)

    private func snapshot(_ world: DemoWorld) async -> CastSnapshot {
        await world.controller.snapshot
    }

    /// 刚打开：按默认的协议（注册的第一种）找车机，一台都还没有；车机浏览器要在设置里选了才出现。
    func testFirstLaunchSearchesTheDefaultProtocol() async throws {
        let world = try await DemoWorld.freeze(at: .firstLaunch)
        let first = await snapshot(world)
        XCTAssertEqual(first.selectedReceiverProtocol, SinkID("easyconn.reverse"))
        let layout = chinese.home(first)
        XCTAssertTrue(layout.nearby.isEmpty)
        XCTAssertTrue(layout.showsSearchHelp)
        XCTAssertEqual(layout.otherWays, [], "车机浏览器不是选定的协议，不列")

        await world.controller.selectReceiverProtocol(SinkID("browser.receiver"))
        try await world.waitUntil("车机浏览器出现") { !$0.receivers.rows.isEmpty }
        let browser = chinese.home(await snapshot(world))
        XCTAssertEqual(browser.otherWays.map { chinese.displayName(of: $0.peer) }, ["车机浏览器"])
    }

    func testCarNearby() async throws {
        let world = try await DemoWorld.freeze(at: .carNearby)
        let layout = chinese.home(await snapshot(world))
        XCTAssertEqual(layout.nearby.map { chinese.displayName(of: $0.peer) }, ["我的车"])
        XCTAssertFalse(layout.showsSearchHelp)
    }

    func testLocalNetworkDenied() async throws {
        let world = try await DemoWorld.freeze(at: .localNetworkDenied)
        let layout = chinese.home(await snapshot(world))
        XCTAssertTrue(layout.localNetworkDenied)
        XCTAssertFalse(layout.showsSearchHelp)
    }

    func testConnectingStaysConnecting() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        try await Task.sleep(nanoseconds: 50_000_000)
        let session = await snapshot(world).session
        let connecting = try XCTUnwrap(session)
        XCTAssertEqual(connecting.phase, .connecting, "车机不应答、时钟不走：停在连接中")
        XCTAssertEqual(chinese.status(of: connecting.phase, receiver: connecting.peer).title, "正在连接")
    }

    func testCasting() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let session = await snapshot(world).session
        let casting = try XCTUnwrap(session)
        let status = chinese.status(of: casting.phase, receiver: casting.peer)
        XCTAssertEqual(status.title, "正在投屏")
        XCTAssertEqual(status.detail, "1904 × 672 · 60 帧/秒 · H.264")
        XCTAssertGreaterThan(casting.throughput.totalFrames, 0)
    }

    func testCastingToBrowser() async throws {
        let world = try await DemoWorld.freeze(at: .castingToBrowser)
        let current = await snapshot(world)
        let session = try XCTUnwrap(current.session)
        XCTAssertEqual(session.peer.sinkID.raw, "browser.receiver")
        XCTAssertEqual(chinese.status(of: session.phase, receiver: session.peer).title, "正在发送画面")
        XCTAssertEqual(
            chinese.browserAddresses(current.localAddresses, port: DemoWorld.browserReceiverPort).map(\.url),
            ["http://172.20.10.1:8080/", "http://192.168.1.23:8080/"])
    }

    func testFailedUnreachable() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let current = await snapshot(world)
        XCTAssertNil(current.session)
        let failure = try XCTUnwrap(current.lastFailure)
        XCTAssertEqual(failure.stage, .link)
        XCTAssertEqual(failure.reason, .receiverUnreachable)
        XCTAssertEqual(chinese.failure(failure, receiver: nil).title, "无法连接车机")
    }

    /// 演示模式里屏幕一直在动：按给定的时钟送画面。这里用虚拟时钟一步步推。
    func testScreenKeepsMovingOnTheGivenClock() async throws {
        let clock = VirtualClock()
        let world = DemoWorld(clock: clock)
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let rows = await world.controller.snapshot.receivers.rows
        await world.controller.cast(
            to: try XCTUnwrap(rows.first { $0.peer.sinkID.raw == "easyconn.reverse" }))
        try await world.waitUntil("出画面") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }

        world.keepScreenMoving()
        var sent = 0
        for _ in 0..<200 where sent == 0 {
            clock.advance(by: .milliseconds(33))
            try await Task.sleep(nanoseconds: 2_000_000)
            await world.controller.refreshThroughput()
            sent = await world.controller.snapshot.session?.throughput.totalFrames ?? 0
        }
        world.stopScreen()
        XCTAssertGreaterThan(sent, 0, "时钟走起来，屏幕就一帧帧送出去")
        await world.controller.stopCasting()
    }

    /// 同一个世界里投了、停了、再投到同一台车：第二次也出画。亿连宿「同一台车刚收尾、再邀请前先等满冷却」
    /// （`EasyConnReverseSink.defaultInviteCooldown`，200 毫秒）这段按注入的钟睡——演示模式用系统钟会自己过去，
    /// 预览 / 测试用的虚拟钟不推就停在「连接中」。推过冷却之后第二次照样出画（预览世界里碰到过）。
    func testStoppingThenCastingAgainToTheSameCarReachesStreamingOnceTheCooldownIsUp() async throws {
        let clock = VirtualClock()
        let world = DemoWorld(clock: clock)
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let rows = await world.controller.snapshot.receivers.rows
        let row = try XCTUnwrap(rows.first { $0.peer.sinkID.raw == "easyconn.reverse" })

        // 第一次：没有冷却（这台车还没收过尾），不推钟就出画。
        await world.controller.cast(to: row)
        try await world.waitUntil("第一次出画") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }
        await world.controller.stopCasting()
        try await world.waitUntil("停了") { $0.session == nil }

        // 第二次：冷却那一段趴在没推的钟上——先确认它真卡在「连接中」，再把钟推过冷却。
        await world.controller.cast(to: row)
        try await world.waitUntil("开始连第二次") { $0.session?.phase == .connecting }
        try await Task.sleep(nanoseconds: 50_000_000)
        let cooldown = try XCTUnwrap(EasyConnReverseSink.defaultInviteCooldown)
        let stillConnecting = await world.controller.snapshot.session?.phase
        XCTAssertEqual(stillConnecting, .connecting, "冷却没过：停在连接中")
        clock.advance(by: cooldown)
        try await world.waitUntil("冷却过了，第二次也出画") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }
        let failure = await world.controller.snapshot.lastFailure
        XCTAssertNil(failure, "没有失败")
        await world.controller.stopCasting()
    }
}
