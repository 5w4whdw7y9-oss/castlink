import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

private func isStreaming(_ controller: CastController) async -> Bool {
    if case .streaming? = await controller.snapshot.session?.phase { return true }
    return false
}

/// 同一时刻至多一次投屏，而且下一次要等上一次拆完才开始。
///
/// 上一次会话拆得慢的时候（对端不收，要等传输放弃）最容易出事：控制器在「等它拆完」的这段时间里
/// 还会接到别的调用。这里用可摆布的接收端把「拆得慢」做成确定的。
final class OneCastAtATimeTests: XCTestCase {
    private func makeController(_ sink: StagedSink, clock: VirtualClock = VirtualClock()) -> CastController {
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock))
        return CastController(
            CastEnvironment(
                runtime: runtime, sinks: [sink],
                sources: [SourceOption(id: SourceID("scripted")) { ScriptedSource() }],
                store: InMemoryKeyValueStore()))
    }

    /// 两处同时发起投屏（连点两下车机那一行）。
    ///
    /// 出过的事：先发起的那次停在「等上一次拆完」；后发起的那次看到已经没有会话，直接起了一条；
    /// 先发起的那次等完也起一条，把前一条从控制器里盖掉——那条会话还活着、还连着车机，却再也没人能停它。
    func testTwoCastsAtOnceLeaveExactlyOneLiveSession() async throws {
        let sink = StagedSink()
        let controller = makeController(sink)
        try await controller.cast(toHost: "car", port: 1, via: sink.id)
        try await waitUntil("第一次投屏出画面") { await isStreaming(controller) }
        sink.sessions[0].holdTeardown()

        let first = Outcome { try await controller.cast(toHost: "car", port: 1, via: sink.id) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(first.isDone, "前提：先发起的那次还在等上一次拆完")
        let second = Outcome { try await controller.cast(toHost: "car", port: 1, via: sink.id) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(sink.sessions.count, 1, "上一次还没拆完，谁都不该起新会话")

        sink.sessions[0].releaseTeardown()
        try await waitUntil("两次投屏的调用都返回", timeoutSeconds: 5) { first.isDone && second.isDone }
        try await waitUntil("最后留下的那一次出画面") { await isStreaming(controller) }
        let live = sink.sessions.filter { !$0.isTornDown }
        XCTAssertEqual(live.count, 1, "同一时刻只有一条活着的会话；一共建过 \(sink.sessions.count) 条")

        await controller.stopCasting()
        XCTAssertTrue(sink.sessions.allSatisfy(\.isTornDown), "停止返回时每一条会话都拆完了")
    }

    /// 在列表里连点两下同一台车机（界面上最容易发生的那种）。
    func testTwoTapsOnTheSameReceiverRowLeaveExactlyOneLiveSession() async throws {
        let sink = StagedSink(scriptedDiscovery: true)
        let controller = makeController(sink)
        await controller.startDiscovery()
        sink.announce(.appeared(sink.peer))
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = await controller.snapshot.receivers.rows[0]
        await controller.cast(to: row)
        try await waitUntil("第一次投屏出画面") { await isStreaming(controller) }
        sink.sessions[0].holdTeardown()

        let first = Outcome { await controller.cast(to: row) }
        try await Task.sleep(nanoseconds: 50_000_000)
        let second = Outcome { await controller.cast(to: row) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(sink.sessions.count, 1, "上一次还没拆完，谁都不该起新会话")

        sink.sessions[0].releaseTeardown()
        try await waitUntil("两次点按的调用都返回", timeoutSeconds: 5) { first.isDone && second.isDone }
        try await waitUntil("最后留下的那一次出画面") { await isStreaming(controller) }
        XCTAssertEqual(sink.sessions.filter { !$0.isTornDown }.count, 1, "一共建过 \(sink.sessions.count) 条")

        await controller.stopCasting()
        XCTAssertTrue(sink.sessions.allSatisfy(\.isTornDown), "停止返回时每一条会话都拆完了")
    }

    /// 上一次停止还在拆，这时又调一次停止：两次调用都要等到真的拆完才返回。
    func testASecondStopAlsoWaitsForTheTeardownToFinish() async throws {
        let sink = StagedSink()
        let controller = makeController(sink)
        try await controller.cast(toHost: "car", port: 1, via: sink.id)
        try await waitUntil("出画面") { await isStreaming(controller) }
        sink.sessions[0].holdTeardown()

        let first = Outcome { await controller.stopCasting() }
        try await Task.sleep(nanoseconds: 30_000_000)
        let second = Outcome { await controller.stopCasting() }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(first.isDone || second.isDone, "还没拆完，两次停止都不该返回")

        sink.sessions[0].releaseTeardown()
        try await waitUntil("拆完之后两次停止都返回", timeoutSeconds: 5) { first.isDone && second.isDone }
        XCTAssertTrue(sink.sessions[0].isTornDown)
    }

    /// 上一次还在拆的时候，上次用的那台车又出现了：不自动连（会撞上还占着的端口），拆完之后它再出现才连。
    /// 上一次是用户点停止收的——点过停止要满十分钟它再出现才自动连，所以这里是拆了十分钟还没拆完的一次。
    func testAutoConnectWaitsUntilThePreviousSessionIsTornDown() async throws {
        let sink = StagedSink(scriptedDiscovery: true)
        let clock = VirtualClock()
        let controller = makeController(sink, clock: clock)
        await controller.startDiscovery()
        sink.announce(.appeared(sink.peer))
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = await controller.snapshot.receivers.rows[0]
        await controller.cast(to: row)
        try await waitUntil("出画面、记住这台车") {
            let snapshot = await controller.snapshot
            guard case .streaming? = snapshot.session?.phase else { return false }
            return snapshot.lastReceiver != nil
        }

        sink.sessions[0].holdTeardown()
        let stopping = Outcome { await controller.stopCasting() }
        try await Task.sleep(nanoseconds: 30_000_000)
        // 满了十分钟，车机的广播闪了一下：下线又上线。
        clock.advance(by: CastController.idleLongEnoughToRearm)
        sink.announce(.disappeared(id: sink.peer.id))
        sink.announce(.appeared(sink.peer))
        try await waitUntil("车机回到列表里") { await controller.snapshot.receivers.rows.count == 1 }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(sink.sessions.count, 1, "上一次还在拆，不该自动连")

        sink.sessions[0].releaseTeardown()
        try await waitUntil("拆完，停止返回", timeoutSeconds: 5) { stopping.isDone }
        // 拆完了：它再出现就自动连上。
        sink.announce(.disappeared(id: sink.peer.id))
        sink.announce(.appeared(sink.peer))
        try await waitUntil("拆完之后自动连上") { sink.sessions.count == 2 }
        await controller.stopCasting()
        XCTAssertTrue(sink.sessions.allSatisfy(\.isTornDown))
    }
}
