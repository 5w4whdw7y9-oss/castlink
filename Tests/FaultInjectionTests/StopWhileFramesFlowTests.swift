import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import Foundation
import XCTest

/// 画面正在一帧帧往外送的时候喊停——真控制器、真的宿与演示世界里的内容源，网络和车机是仿真——反复做。
///
/// 喊停会在调用它的线程上同步跑一串取消回调，而画面这时正从别的线程往下游送。两边要是抢同一把锁、
/// 又各自等着对方手里的东西，`stopCasting()` 就再也不返回（出过一次：内容源的输出队列，机理见
/// `CancellationDeadlockTests` 开头的说明）。这类问题每次撞上的机会很小，所以这里靠次数。
///
/// 轮数：全轮数是每个场景 300 轮；平时 30 轮（`StressRounds`）。当初那一处每轮撞上的机会是百分之几，
/// 30 轮一遍抓到的机会过半，平时门禁每遍都跑；300 轮的全轮数定期运行。
final class StopWhileFramesFlowTests: XCTestCase {
    private static let rounds = StressRounds.count(full: 300, quick: 30)

    private func stopRepeatedly(
        at scene: DemoScene, rounds: Int, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        for round in 0..<rounds {
            let world = try await DemoWorld.freeze(at: scene)
            let feeder = Task {
                while !Task.isCancelled {
                    world.changeScreen()
                    await Task.yield()
                }
            }
            defer { feeder.cancel() }
            try await Task.sleep(nanoseconds: UInt64.random(in: 0...300_000))

            let controller = world.controller
            let stopping = Outcome { await controller.stopCasting() }
            // 超时就把错抛出去，用例当场结束：卡住的线程不会再动，接着跑没有意义。
            try await waitUntil(
                "第 \(round) 轮：stopCasting() 应当马上返回", timeoutSeconds: 5, file: file, line: line
            ) { stopping.isDone }
            let session = await controller.snapshot.session
            XCTAssertNil(session, "第 \(round) 轮", file: file, line: line)
        }
    }

    func testStopCastingToTheCarWhileTheScreenIsMoving() async throws {
        try await stopRepeatedly(at: .casting, rounds: Self.rounds)
    }

    func testStopCastingToTheCarBrowserWhileTheScreenIsMoving() async throws {
        try await stopRepeatedly(at: .castingToBrowser, rounds: Self.rounds)
    }
}
