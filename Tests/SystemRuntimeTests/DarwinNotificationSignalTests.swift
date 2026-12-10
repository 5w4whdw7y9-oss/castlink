#if canImport(notify)
import CastLinkPorts
import Foundation
import PortContracts
import SystemRuntime
import XCTest

/// Darwin 通知的适配器对着真的系统通知服务过跨进程信号契约，外加它自己的行为（名字前缀、注册的时机）。
///
/// 发与收各用一个实例，就像两个进程各建各的；但这里它们在同一个进程里（跨进程场景需在独立进程间验证）。
/// 每个用例用一个随机前缀，不会和别的进程或别的用例撞名字。
final class DarwinNotificationSignalTests: XCTestCase {
    private func pair() -> (sender: DarwinNotificationSignal, receiver: DarwinNotificationSignal) {
        let prefix = "castlink.tests.\(UUID().uuidString)."
        return (DarwinNotificationSignal(prefix: prefix), DarwinNotificationSignal(prefix: prefix))
    }

    private func setup() -> CrossProcessSignalContract.Setup {
        let pair = pair()
        return CrossProcessSignalContract.Setup(sender: pair.sender, receiver: pair.receiver, quiet: 0.1)
    }

    func testPostReachesSubscriber() async throws {
        try await CrossProcessSignalContract.postReachesSubscriber(setup())
    }

    func testPostWithoutSubscribersIsHarmless() async throws {
        try await CrossProcessSignalContract.postWithoutSubscribersIsHarmless(setup())
    }

    func testEverySubscriberIsNotified() async throws {
        try await CrossProcessSignalContract.everySubscriberIsNotified(setup())
    }

    func testNamesAreIndependent() async throws {
        try await CrossProcessSignalContract.namesAreIndependent(setup())
    }

    func testBurstsAreDeliveredAtLeastOnce() async throws {
        try await CrossProcessSignalContract.burstsAreDeliveredAtLeastOnce(setup())
    }

    func testUnsubscribingLeavesOthersAlone() async throws {
        try await CrossProcessSignalContract.unsubscribingLeavesOthersAlone(setup())
    }

    func testEveryClauseHasATest() {
        XCTAssertEqual(CrossProcessSignalContract.clauses.count, 6, "契约加了条款，这里要补对应的用例")
    }

    /// 等一条流上的下一个信号，最多等 `seconds` 秒；等到返回 true。
    private func next(_ stream: AsyncStream<Void>, within seconds: Double) async -> Bool {
        let arrived = Flag()
        let task = Task {
            for await _ in stream {
                arrived.set()
                return
            }
        }
        let deadline = Date().addingTimeInterval(seconds)
        while !arrived.isSet, Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        task.cancel()
        return arrived.isSet
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// 注册在 `signals(named:)` 返回之前就完成了：拿到流、不等，立刻发，也收得到。
    func testRegistrationIsInPlaceWhenTheStreamIsReturned() async {
        let pair = pair()
        for round in 0..<20 {
            let stream = pair.receiver.signals(named: "now")
            pair.sender.post("now")
            let arrived = await next(stream, within: 5)
            XCTAssertTrue(arrived, "第 \(round) 轮：拿到流之后立刻发的信号没有收到")
        }
    }

    /// 前缀不同的两端互相听不到；前缀相同才听得到。
    func testPrefixSeparatesNames() async {
        let mine = DarwinNotificationSignal(prefix: "castlink.tests.\(UUID().uuidString).")
        let other = DarwinNotificationSignal(prefix: "castlink.tests.\(UUID().uuidString).")
        let stream = mine.signals(named: "changed")
        other.post("changed")
        let leaked = await next(stream, within: 0.3)
        XCTAssertFalse(leaked, "别的前缀发的信号不该收到")

        let again = mine.signals(named: "changed")
        mine.post("changed")
        let arrived = await next(again, within: 5)
        XCTAssertTrue(arrived)
    }

    /// 自己发的自己也收得到（同一个实例既发又收）。
    func testThePosterAlsoHearsItsOwnSignal() async {
        let signal = DarwinNotificationSignal(prefix: "castlink.tests.\(UUID().uuidString).")
        let stream = signal.signals(named: "self")
        signal.post("self")
        let arrived = await next(stream, within: 5)
        XCTAssertTrue(arrived)
    }

    /// 等到这个进程里留着的注册数回到 `baseline`（别的用例可能同时在跑，所以只看「不比它多」）。
    private func registrationsSettle(to baseline: Int, within seconds: Double = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while DarwinNotificationSignal.activeRegistrations > baseline, Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return DarwinNotificationSignal.activeRegistrations <= baseline
    }

    /// 退订的两种方式都把系统里的注册撤掉：取消消费流的任务；把流丢掉、一次都没取过。
    func testBothWaysOfUnsubscribingReleaseTheRegistration() async {
        let pair = pair()
        let baseline = DarwinNotificationSignal.activeRegistrations

        var stream: AsyncStream<Void>? = pair.receiver.signals(named: "leave")
        XCTAssertEqual(DarwinNotificationSignal.activeRegistrations, baseline + 1, "订阅之后多一个注册")
        let task = Task { [stream] in
            guard let stream else { return }
            for await _ in stream {}
        }
        stream = nil
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(DarwinNotificationSignal.activeRegistrations, baseline + 1, "还在消费，注册应当还在")
        task.cancel()
        _ = await task.value
        let afterCancel = await registrationsSettle(to: baseline)
        XCTAssertTrue(afterCancel, "取消消费的任务之后注册没有撤掉")

        var dropped: AsyncStream<Void>? = pair.receiver.signals(named: "leave")
        XCTAssertEqual(DarwinNotificationSignal.activeRegistrations, baseline + 1)
        XCTAssertNotNil(dropped)
        dropped = nil
        let afterDrop = await registrationsSettle(to: baseline)
        XCTAssertTrue(afterDrop, "把流丢掉之后注册没有撤掉")
    }

    /// 反复订阅再退订 2000 次，注册数回到原样；之后再订阅一次，照常收得到。
    func testSubscribingAndCancellingRepeatedlyLeavesNothingBehind() async {
        let pair = pair()
        let baseline = DarwinNotificationSignal.activeRegistrations
        for round in 0..<2000 {
            let stream = pair.receiver.signals(named: "churn")
            if round % 2 == 0 {
                let task = Task { for await _ in stream {} }
                task.cancel()
                _ = await task.value
            }
        }
        let settled = await registrationsSettle(to: baseline)
        XCTAssertTrue(
            settled, "2000 次订阅退订之后还留着 \(DarwinNotificationSignal.activeRegistrations - baseline) 个注册")
        let stream = pair.receiver.signals(named: "churn")
        pair.sender.post("churn")
        let arrived = await next(stream, within: 5)
        XCTAssertTrue(arrived, "反复订阅退订之后，新的订阅收不到信号")
    }

    /// 信号持续到达的同时取消消费任务：验证取消回调与投递线程不会因锁顺序冲突发生互锁。
    /// 300 轮，整个用例限 30 秒；卡住就是失败。之后注册数回到原样。
    func testCancellingWhileSignalsArriveDoesNotDeadlock() async {
        let pair = pair()
        let baseline = DarwinNotificationSignal.activeRegistrations
        let finishedRounds = Flagged()
        let work = Task {
            for _ in 0..<300 {
                let stream = pair.receiver.signals(named: "storm")
                let consumer = Task { for await _ in stream {} }
                let poster = Task {
                    for _ in 0..<50 { pair.sender.post("storm") }
                }
                await Task.yield()
                consumer.cancel()
                _ = await consumer.value
                _ = await poster.value
                finishedRounds.increment()
            }
        }
        let deadline = Date().addingTimeInterval(30)
        while finishedRounds.value < 300, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(finishedRounds.value, 300, "只做完 \(finishedRounds.value) 轮就不动了")
        work.cancel()
        let settled = await registrationsSettle(to: baseline)
        XCTAssertTrue(settled, "还留着 \(DarwinNotificationSignal.activeRegistrations - baseline) 个注册")
    }

    /// 连发很多次、对方一直没取：取的时候只有一次，不是一次一个地排着。
    func testUnreadSignalsCollapseIntoOne() async {
        let pair = pair()
        let stream = pair.receiver.signals(named: "burst")
        for _ in 0..<200 { pair.sender.post("burst") }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let counted = Flagged()
        let task = Task {
            for await _ in stream { counted.increment() }
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        XCTAssertEqual(counted.value, 1, "积压的 200 次应当合成 1 次")
    }

    private final class Flagged: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }
}
#endif
