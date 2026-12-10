import CarLifeSink
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 上一次停止还没拆完就再投同一台车机。
///
/// 做法：CarLife 推流中让视频那条连接发不动（车机不收），一帧于是卡在发送里；这时点停止。
/// 喊停会取消那次发送，但传输还要给它一个宽限期才放手（真套接字 0.1 秒；这里放宽到 0.4 秒，
/// 好让「停止还没收完尾」这个前提不靠掐时间），拆会话就慢这么久。停止发出 50 毫秒后再投。
///
/// 改之前：`cast(toHost:)` 里的 `await stopCasting()` 发现 `active` 已经是 nil 就立刻返回，
/// 不等上一次停止收完尾；新的一次去监听 CarLife 的七个端口，旧会话还占着，`listen` 被拒，
/// 0.15 秒内界面报「连不上接收端」。现在：新的一次等上一次收完尾再开始，最终出画面。
final class RecastWhileStoppingTests: XCTestCase {
    func testCastingAgainWhileThePreviousStopIsStillTearingDownEventuallyStreams() async throws {
        var slow = LinkFaults()
        slow.sendStallLimit = .seconds(30)
        slow.cancelGrace = .milliseconds(400)
        let world = FaultWorld()
        world.faults.inject(slow)
        let car = ScriptedCarLifeCar(fabric: world.wire)
        try car.start()
        let sink = CarLifeSink(
            handshakeTimeoutNanos: 2_000_000_000, random: { Data(repeating: 7, count: $0) })
        let sources = Locked<[ScriptedSource]>([])
        let controller = CastController(
            CastEnvironment(
                runtime: world.env, sinks: [sink],
                sources: [
                    SourceOption(id: SourceID("scripted")) {
                        let source = ScriptedSource()
                        sources.update { $0.append(source) }
                        return source
                    }
                ],
                store: InMemoryKeyValueStore()))
        try await controller.cast(toHost: "carlife-car", port: 7999, via: sink.id)
        try await waitUntil("第一次：出画面") {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }
        sources.value[0].startTicking()
        try await waitUntil("车机收到 10 帧") { (car.latestFrames?.count ?? 0) >= 10 }

        let video = try XCTUnwrap(world.faults.links(.accepted("phone:8240", ordinal: 0)).first)
        video.stallSends()
        try await Task.sleep(nanoseconds: 100_000_000)

        let stopping = Outcome { await controller.stopCasting() }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(stopping.isDone, "前提：上一次停止这时还没收完尾")

        try await controller.cast(toHost: "carlife-car", port: 7999, via: sink.id)
        try await waitUntil("第二次：最终出画面", timeoutSeconds: 10) {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }
        let failure = await controller.snapshot.lastFailure
        XCTAssertNil(failure, "第二次不该报失败")
        await controller.stopCasting()
        await car.shutdown()
    }
}
