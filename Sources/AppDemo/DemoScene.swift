import CastLinkAppCore
import CastLinkCore
import Foundation
import Simulation

/// SwiftUI 预览与截图用的定格场景。每个都从一台刚装好 App 的手机出发，按真实顺序把仿真世界推到那一刻，
/// 用的是不推就不走的 `VirtualClock`，所以状态会停在那里。
public enum DemoScene: String, CaseIterable, Sendable {
    /// 刚打开，还没找到车机。
    case firstLaunch
    /// 找到了一台车机。
    case carNearby
    /// 没有本地网络权限。
    case localNetworkDenied
    /// 正在连接：车机在听但不应答。
    case connecting
    /// 正在投屏，已经送出一些画面。
    case casting
    /// 投到车机浏览器，有一个车机浏览器打开了接收页。
    case castingToBrowser
    /// 广播里有车机，但它的邀请口没人听：连不上。停在说原因、给「重试」的那一刻（App 等着自己再试的时候点了停止）。
    case failedUnreachable
}

extension DemoWorld {
    /// 搭一个定格在 `scene` 那一刻的仿真世界。
    public static func freeze(at scene: DemoScene) async throws -> DemoWorld {
        let world = DemoWorld(
            clock: VirtualClock(), handshakeTimeout: scene == .connecting ? .seconds(3600) : .seconds(10))
        let controller = world.controller
        switch scene {
        case .firstLaunch:
            await controller.startDiscovery()
        case .carNearby:
            world.startCar()
            _ = try await world.discoverCar()
        case .localNetworkDenied:
            world.denyLocalNetwork()
            await controller.startDiscovery()
            try await world.waitUntil("报出没有本地网络权限") { !$0.receivers.issues.isEmpty }
        case .connecting:
            try world.startSilentCar()
            await controller.cast(to: try await world.discoverCar())
        case .casting:
            world.startCar()
            await controller.cast(to: try await world.discoverCar())
            try await world.waitUntil("出画面") { snapshot in
                if case .streaming? = snapshot.session?.phase { return true }
                return false
            }
            for _ in 0..<30 { world.changeScreen() }
            try await world.waitForFramesSent()
        case .castingToBrowser:
            // 投屏协议选车机浏览器：只找它，列表里就它那一行。
            await controller.selectReceiverProtocol(SinkID("browser.receiver"))
            await controller.startDiscovery()
            try await world.waitUntil("车机浏览器在列表里") { snapshot in
                snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "browser.receiver" }
            }
            let rows = await controller.snapshot.receivers.rows
            guard let browser = rows.first(where: { $0.peer.sinkID.raw == "browser.receiver" }) else {
                throw TimedOut(description: "没有车机浏览器那一行")
            }
            await controller.cast(to: browser)
            try await world.waitUntil("开始发送") { snapshot in
                if case .streaming? = snapshot.session?.phase { return true }
                return false
            }
            world.openBrowserViewer()
        case .failedUnreachable:
            await controller.cast(to: try await world.discoverCar())
            try await world.waitUntil("连接失败") { $0.lastFailure != nil }
            // 连不上是过一会儿可能就好的那一种，App 会隔几秒自己再试；钟不走，就一直停在「等着再试」。这一幕要的
            // 是停下之后的样子：在等的时候点了停止。
            await controller.stopCasting()
            try await world.waitUntil("不再自己接着办") { $0.autoRetry == nil }
        }
        await controller.refreshThroughput()
        return world
    }

    /// 发送速率只在 `refreshThroughput()` 时进快照：边刷边等，直到读数里有送出去的帧。
    private func waitForFramesSent(seconds: Double = 10) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            await controller.refreshThroughput()
            if let session = await controller.snapshot.session, session.throughput.totalFrames > 0 { return }
            guard Date() < deadline else { throw TimedOut(description: "等不到：车机收到画面") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// 开始发现、广播车机，等它出现在列表里，返回那一行。
    private func discoverCar() async throws -> ReceiverRow {
        await controller.startDiscovery()
        announceCar()
        try await waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let rows = await controller.snapshot.receivers.rows
        guard let row = rows.first(where: { $0.peer.sinkID.raw == "easyconn.reverse" }) else {
            throw TimedOut(description: "车机那一行不见了")
        }
        return row
    }
}
