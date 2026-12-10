import CastLinkPorts
import Foundation
import PortContracts
import Simulation
import XCTest

/// 连通性监听的仿真实现过契约；契约本身也要抓得住错。
final class ConnectivityMonitorContractTests: XCTestCase {
    private func simulated(initial: LinkConnectivity = .down) -> ConnectivityMonitorContract.Setup {
        ConnectivityMonitorContract.Setup(patience: 5) {
            let monitor = VirtualConnectivityMonitor(initial: initial)
            return ConnectivityMonitorContract.Subject(
                monitor: monitor, set: { monitor.set($0) }, stop: { monitor.finish() })
        }
    }

    func testVirtualMonitorMeetsEveryClause() async throws {
        XCTAssertEqual(ConnectivityMonitorContract.clauses.count, 5)
        for initial in [LinkConnectivity.up, .down] {
            for clause in ConnectivityMonitorContract.clauses {
                do {
                    try await clause.run(simulated(initial: initial))
                } catch {
                    XCTFail("条款「\(clause.name)」（起始 \(initial)）：\(error)")
                }
            }
        }
    }

    // MARK: 契约抓得住错

    /// 几种做错的监听器。
    private final class Flawed: ConnectivityMonitor, @unchecked Sendable {
        enum Flaw {
            /// 所有人共用一条流，第一次得知的状态攒在流里（早先的实现就是这样）。
            case oneSharedStream
            /// 各有各的流，但订阅时不给当前状态。
            case noCurrentStateOnSubscribe
            /// 各有各的流，但把以前的变化全部补发。
            case replaysHistory
            /// `current()` 不跟着变。
            case staleSnapshot
        }

        private typealias Subscriber = AsyncStream<LinkConnectivity>.Continuation

        private let flaw: Flaw
        private let initial: LinkConnectivity
        private let shared: AsyncStream<LinkConnectivity>
        private let sharedInput: Subscriber
        private let lock = NSLock()
        private var state: LinkConnectivity
        private var history: [LinkConnectivity] = []
        private var subscribers: [Subscriber] = []

        init(_ flaw: Flaw, initial: LinkConnectivity) {
            self.flaw = flaw
            self.initial = initial
            state = initial
            (shared, sharedInput) = AsyncStream<LinkConnectivity>.makeStream()
            sharedInput.yield(initial)
        }

        var events: AsyncStream<LinkConnectivity> {
            if flaw == .oneSharedStream { return shared }
            let (stream, subscriber) = AsyncStream<LinkConnectivity>.makeStream()
            let opening = lock.withLock { () -> [LinkConnectivity] in
                subscribers.append(subscriber)
                switch flaw {
                case .noCurrentStateOnSubscribe: return []
                case .replaysHistory: return [initial] + history
                case .oneSharedStream, .staleSnapshot: return [state]
                }
            }
            opening.forEach { subscriber.yield($0) }
            return stream
        }

        func current() -> LinkConnectivity {
            flaw == .staleSnapshot ? initial : lock.withLock { state }
        }

        func set(_ next: LinkConnectivity) {
            let targets = lock.withLock { () -> [Subscriber] in
                state = next
                history.append(next)
                return subscribers
            }
            sharedInput.yield(next)
            targets.forEach { $0.yield(next) }
        }

        func finish() {
            sharedInput.finish()
            lock.withLock { subscribers }.forEach { $0.finish() }
        }
    }

    private func flawed(_ flaw: Flawed.Flaw) -> ConnectivityMonitorContract.Setup {
        ConnectivityMonitorContract.Setup(patience: 0.3) {
            let monitor = Flawed(flaw, initial: .down)
            return ConnectivityMonitorContract.Subject(
                monitor: monitor, set: { monitor.set($0) }, stop: { monitor.finish() })
        }
    }

    private func assertViolates(
        _ flaw: Flawed.Flaw, _ clause: @Sendable (ConnectivityMonitorContract.Setup) async throws -> Void,
        _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await clause(flawed(flaw))
            XCTFail("\(what)：契约没有判违约", file: file, line: line)
        } catch is ContractViolation {
        } catch {
            XCTFail("\(what)：抛的不是违约而是 \(error)", file: file, line: line)
        }
    }

    func testOneSharedStreamIsCaught() async {
        await assertViolates(
            .oneSharedStream, ConnectivityMonitorContract.everySubscriptionGetsItsOwnCopy,
            "共用一条流：一个事件只有一个人收到")
        await assertViolates(
            .oneSharedStream, ConnectivityMonitorContract.cancellingOneSubscriberLeavesTheRestWorking,
            "共用一条流：一个人被取消，流就永久结束")
        await assertViolates(
            .oneSharedStream, ConnectivityMonitorContract.earlierChangesAreNotReplayed,
            "共用一条流：没人订阅时的变化攒在流里")
    }

    func testMissingCurrentStateIsCaught() async {
        await assertViolates(
            .noCurrentStateOnSubscribe, ConnectivityMonitorContract.subscriptionStartsWithTheCurrentState,
            "订阅时不给当前状态")
    }

    func testReplayingHistoryIsCaught() async {
        await assertViolates(
            .replaysHistory, ConnectivityMonitorContract.earlierChangesAreNotReplayed, "补发以前的变化")
    }

    func testStaleSnapshotIsCaught() async {
        await assertViolates(
            .staleSnapshot, ConnectivityMonitorContract.changesReachEverySubscriberInOrder,
            "current() 不跟着变")
    }

    // MARK: 广播部件自己的行为

    func testSubscriptionsAreReleasedWhenDroppedOrCancelled() async throws {
        let broadcast = ConnectivityBroadcast(initial: .up)
        XCTAssertEqual(broadcast.subscriberCount, 0)
        var dropped: AsyncStream<LinkConnectivity>? = broadcast.subscribe()
        let consumed = broadcast.subscribe()
        XCTAssertEqual(broadcast.subscriberCount, 2)

        let consumer = Task {
            for await _ in consumed {}
        }
        _ = dropped
        dropped = nil
        try await waitUntil("丢掉的那条流退订") { broadcast.subscriberCount == 1 }
        consumer.cancel()
        await consumer.value
        XCTAssertEqual(broadcast.subscriberCount, 0, "取消消费方即退订")
    }

    func testUnknownStateMeansNoFirstElementUntilTheFirstReport() async throws {
        let broadcast = ConnectivityBroadcast()
        XCTAssertNil(broadcast.current)
        let stream = broadcast.subscribe()
        let first = Task { () -> LinkConnectivity? in
            for await state in stream { return state }
            return nil
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        broadcast.send(.down)
        let got = await first.value
        XCTAssertEqual(got, .down, "还不知道状态时不补发；第一次报出来的就是第一条")
        XCTAssertEqual(broadcast.current, .down)
    }

    func testFinishEndsEverySubscriptionAndLaterOnesEndAfterTheLastState() async throws {
        let broadcast = ConnectivityBroadcast(initial: .up)
        let early = broadcast.subscribe()
        broadcast.send(.down)
        broadcast.finish()
        broadcast.send(.up)

        var seen: [LinkConnectivity] = []
        for await state in early { seen.append(state) }
        XCTAssertEqual(seen, [.up, .down], "结束之前的都收到，结束之后的不再送")
        XCTAssertEqual(broadcast.current, .down, "结束之后不再接受新的状态")

        var late: [LinkConnectivity] = []
        for await state in broadcast.subscribe() { late.append(state) }
        XCTAssertEqual(late, [.down], "结束之后才来订阅：拿到最后的状态，然后流就结束")
        XCTAssertEqual(broadcast.subscriberCount, 0)
    }

    func testVirtualMonitorKeepsReportingRepeatedStates() async throws {
        let monitor = VirtualConnectivityMonitor(initial: .up)
        let stream = monitor.events
        monitor.set(.up)
        monitor.set(.up)
        monitor.finish()
        var seen: [LinkConnectivity] = []
        for await state in stream { seen.append(state) }
        XCTAssertEqual(seen, [.up, .up, .up], "相同的状态也如实上报（当前状态一条 + 两次上报）")
    }
}
