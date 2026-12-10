import CastLinkPorts
import Foundation
import PortContracts
import Simulation
import XCTest

/// 跨进程信号的仿真实现过契约；契约本身也要抓得住错。
final class CrossProcessSignalContractTests: XCTestCase {
    private func simulated() -> CrossProcessSignalContract.Setup {
        let center = InMemorySignalCenter()
        return CrossProcessSignalContract.Setup(sender: center, receiver: center, quiet: 0.02)
    }

    func testInMemorySignalCenterMeetsEveryClause() async throws {
        XCTAssertEqual(CrossProcessSignalContract.clauses.count, 6)
        for clause in CrossProcessSignalContract.clauses {
            do {
                try await clause.run(simulated())
            } catch {
                XCTFail("条款「\(clause.name)」：\(error)")
            }
        }
    }

    func testPostReachesSubscriber() async throws {
        try await CrossProcessSignalContract.postReachesSubscriber(simulated())
    }

    func testPostWithoutSubscribersIsHarmless() async throws {
        try await CrossProcessSignalContract.postWithoutSubscribersIsHarmless(simulated())
    }

    func testEverySubscriberIsNotified() async throws {
        try await CrossProcessSignalContract.everySubscriberIsNotified(simulated())
    }

    func testNamesAreIndependent() async throws {
        try await CrossProcessSignalContract.namesAreIndependent(simulated())
    }

    func testBurstsAreDeliveredAtLeastOnce() async throws {
        try await CrossProcessSignalContract.burstsAreDeliveredAtLeastOnce(simulated())
    }

    func testUnsubscribingLeavesOthersAlone() async throws {
        try await CrossProcessSignalContract.unsubscribingLeavesOthersAlone(simulated())
    }

    // MARK: 仿真自己的行为

    func testSubscriptionsAreCountedAndReleased() async throws {
        let center = InMemorySignalCenter()
        XCTAssertEqual(center.subscriberCount(named: "a"), 0)
        var first: AsyncStream<Void>? = center.signals(named: "a")
        let second = center.signals(named: "a")
        XCTAssertEqual(center.subscriberCount(named: "a"), 2)
        XCTAssertEqual(center.subscriberCount(named: "b"), 0)

        center.post("a")
        center.post("a")
        XCTAssertEqual(center.postCount(named: "a"), 2)
        XCTAssertEqual(center.postCount(named: "b"), 0)

        _ = first
        first = nil
        try await waitUntil("丢弃流就是退订") { center.subscriberCount(named: "a") == 1 }
        let consumer = Task { for await _ in second {} }
        consumer.cancel()
        _ = await consumer.value
        try await waitUntil("取消消费的任务也是退订") { center.subscriberCount(named: "a") == 0 }
    }

    /// 没来得及取时连发多次，合成一次：这是「只表示有变化」的信号，不能拿来数数。
    func testPendingSignalsCoalesceIntoOne() async throws {
        let center = InMemorySignalCenter()
        let stream = center.signals(named: "a")
        for _ in 0..<10 { center.post("a") }
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        let counter = Task { () -> Int in
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        counter.cancel()
        let extra = await counter.value
        XCTAssertEqual(extra, 0, "十次并成了一次")
    }

    // MARK: 契约的牙齿

    /// 一个自己管订阅表的实现，可以逐个犯真实适配器可能犯的错。
    private final class Defective: CrossProcessSignal, @unchecked Sendable {
        enum Defect {
            case none
            /// 发了，谁也收不到。
            case dropsEverything
            /// 订阅之前发过的，订阅时补送一次。
            case replaysOldPosts
            /// 同一个名字只通知第一个订阅者。
            case onlyFirstSubscriber
            /// 不看名字，谁都通知。
            case ignoresNames
            /// 连发 20 次之后卡住，再发都收不到。
            case jamsAfterBurst
            /// 一个订阅者退订，同名的其余订阅者也跟着断了。
            case unsubscribeKillsSiblings
        }

        private let defect: Defect
        private let lock = NSLock()
        private var subscribers: [(name: String, id: Int, continuation: AsyncStream<Void>.Continuation)] = []
        private var posted: [String: Int] = [:]
        private var nextID = 0

        init(_ defect: Defect) { self.defect = defect }

        func post(_ name: String) {
            let targets = lock.withLock { () -> [AsyncStream<Void>.Continuation] in
                posted[name, default: 0] += 1
                if defect == .dropsEverything { return [] }
                if defect == .jamsAfterBurst, (posted[name] ?? 0) > 20 { return [] }
                var matching = subscribers.filter { defect == .ignoresNames || $0.name == name }
                if defect == .onlyFirstSubscriber { matching = Array(matching.prefix(1)) }
                return matching.map(\.continuation)
            }
            for target in targets { target.yield() }
        }

        func signals(named name: String) -> AsyncStream<Void> {
            AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
                let (id, replay) = lock.withLock { () -> (Int, Bool) in
                    nextID += 1
                    subscribers.append((name, nextID, continuation))
                    return (nextID, defect == .replaysOldPosts && (posted[name] ?? 0) > 0)
                }
                if replay { continuation.yield() }
                continuation.onTermination = { [weak self] _ in
                    guard let self else { return }
                    let orphans = self.lock.withLock { () -> [AsyncStream<Void>.Continuation] in
                        self.subscribers.removeAll { $0.id == id }
                        guard self.defect == .unsubscribeKillsSiblings else { return [] }
                        let siblings = self.subscribers.filter { $0.name == name }
                        self.subscribers.removeAll { $0.name == name }
                        return siblings.map(\.continuation)
                    }
                    for orphan in orphans { orphan.finish() }
                }
            }
        }
    }

    private func setup(_ defect: Defective.Defect) -> CrossProcessSignalContract.Setup {
        let signal = Defective(defect)
        return CrossProcessSignalContract.Setup(sender: signal, receiver: signal, patience: 0.3, quiet: 0.02)
    }

    private func assertViolates(
        _ clause: (CrossProcessSignalContract.Setup) async throws -> Void, _ defect: Defective.Defect,
        _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await clause(setup(defect))
            XCTFail("契约没抓住：\(what)", file: file, line: line)
        } catch is ContractViolation {
        } catch {
            XCTFail("\(what)：应判违约，实际抛出 \(error)", file: file, line: line)
        }
    }

    /// 这个手写的实现不带缺陷时全部条款照过：之后每条「抓得住」才有意义。
    func testHandWrittenImplementationWithoutDefectsPassesEveryClause() async {
        for clause in CrossProcessSignalContract.clauses {
            do {
                try await clause.run(setup(.none))
            } catch {
                XCTFail("条款「\(clause.name)」：\(error)")
            }
        }
    }

    func testCatchesSignalsThatNeverArrive() async {
        await assertViolates(CrossProcessSignalContract.postReachesSubscriber, .dropsEverything, "信号发了收不到")
    }

    func testCatchesOldPostsReplayedToNewSubscribers() async {
        await assertViolates(
            CrossProcessSignalContract.postWithoutSubscribersIsHarmless, .replaysOldPosts, "订阅之前发的被补送")
    }

    func testCatchesOnlyOneSubscriberBeingNotified() async {
        await assertViolates(
            CrossProcessSignalContract.everySubscriberIsNotified, .onlyFirstSubscriber, "只有第一个订阅者收到")
    }

    func testCatchesNamesLeakingIntoEachOther() async {
        await assertViolates(CrossProcessSignalContract.namesAreIndependent, .ignoresNames, "不看名字，谁都收到")
    }

    func testCatchesDeliveryJammingAfterABurst() async {
        await assertViolates(
            CrossProcessSignalContract.burstsAreDeliveredAtLeastOnce, .jamsAfterBurst, "连发之后卡住，再发收不到")
    }

    func testCatchesUnsubscribingOneKillingTheOthers() async {
        await assertViolates(
            CrossProcessSignalContract.unsubscribingLeavesOthersAlone, .unsubscribeKillsSiblings,
            "一个退订，其余的也收不到了")
    }
}
