import CastLinkPorts
import Foundation

/// 连通性监听端口（`ConnectivityMonitor`）的契约。仿真与系统路径监视器的适配器共用。
///
/// 要紧的是「一个监听器给很多人用」这一条：监听器在整个 App 里只有一个，一次次投屏都来订阅，
/// 等热点的时候被喊停就是订阅者被取消。早先两套实现交出去的都是同一条 `AsyncStream`——它只容一个消费者，
/// 消费它的任务一被取消就永久结束，于是「等热点时停过一次，以后再也不等热点、直接去连」。
///
/// 系统的监视器没法由测试来改链路状态：`set` 给不出时，需要它的条款报 `ContractNotApplicable`，
/// 其余条款只靠「订阅后先收到当前状态」就能验。
public enum ConnectivityMonitorContract {
    /// 一个被测的监听器，连同摆布它的手段。
    public struct Subject: Sendable {
        public var monitor: any ConnectivityMonitor
        /// 把链路状态改成给定的值。只有仿真给得出。
        public var set: (@Sendable (LinkConnectivity) -> Void)?
        /// 条款跑完后收尾。
        public var stop: @Sendable () -> Void

        public init(
            monitor: any ConnectivityMonitor, set: (@Sendable (LinkConnectivity) -> Void)? = nil,
            stop: @escaping @Sendable () -> Void = {}
        ) {
            self.monitor = monitor
            self.set = set
            self.stop = stop
        }
    }

    public struct Setup: Sendable {
        /// 新建一个监听器。每条条款各建各的。
        public var make: @Sendable () -> Subject
        /// 等一个应该到的事件，最多等多少秒。
        public var patience: Double

        public init(patience: Double = 5, make: @escaping @Sendable () -> Subject) {
            self.make = make
            self.patience = patience
        }
    }

    public static let clauses: [(name: String, run: @Sendable (Setup) async throws -> Void)] = [
        ("订阅之后先收到当前状态，与 current() 一致", subscriptionStartsWithTheCurrentState),
        ("每读一次 events 是一条独立的订阅，各收各的一份", everySubscriptionGetsItsOwnCopy),
        ("一个订阅者被取消，别的订阅与之后新开的订阅照常", cancellingOneSubscriberLeavesTheRestWorking),
        ("状态变化按先后送到每个订阅者，current() 跟着变", changesReachEverySubscriberInOrder),
        ("订阅之前的变化不补发，只给当前状态", earlierChangesAreNotReplayed),
    ]

    // MARK: 条款

    public static func subscriptionStartsWithTheCurrentState(_ setup: Setup) async throws {
        let subject = setup.make()
        defer { subject.stop() }
        let log = StateLog(subject.monitor.events)
        defer { log.cancel() }
        let states = try await log.wait("订阅后收到一条状态", patience: setup.patience) { !$0.isEmpty }
        let current = subject.monitor.current()
        try require(states.last == current, "订阅后收到的是 \(states)，current() 却是 \(current)")
    }

    public static func everySubscriptionGetsItsOwnCopy(_ setup: Setup) async throws {
        let subject = setup.make()
        defer { subject.stop() }
        let logs = (0..<3).map { _ in StateLog(subject.monitor.events) }
        defer { logs.forEach { $0.cancel() } }
        for (index, log) in logs.enumerated() {
            try await log.wait("第 \(index + 1) 个订阅者收到当前状态", patience: setup.patience) { !$0.isEmpty }
        }
        guard let set = subject.set else { return }
        let next: LinkConnectivity = subject.monitor.current() == .up ? .down : .up
        set(next)
        for (index, log) in logs.enumerated() {
            try await log.wait("第 \(index + 1) 个订阅者收到这次变化", patience: setup.patience) { $0.last == next }
        }
    }

    public static func cancellingOneSubscriberLeavesTheRestWorking(_ setup: Setup) async throws {
        let subject = setup.make()
        defer { subject.stop() }
        let leaving = StateLog(subject.monitor.events)
        let staying = StateLog(subject.monitor.events)
        defer { staying.cancel() }
        try await leaving.wait("要走的订阅者先收到当前状态", patience: setup.patience) { !$0.isEmpty }
        try await staying.wait("留下的订阅者先收到当前状态", patience: setup.patience) { !$0.isEmpty }

        // 等热点的时候被喊停，就是这样：消费它的任务被取消。
        leaving.cancel()
        try await leaving.waitUntilFinished("被取消的订阅结束", patience: setup.patience)

        let later = StateLog(subject.monitor.events)
        defer { later.cancel() }
        try await later.wait("之后新开的订阅照样收到当前状态", patience: setup.patience) { !$0.isEmpty }
        try require(!staying.isFinished, "别人被取消，留下的订阅不应结束")

        guard let set = subject.set else { return }
        let next: LinkConnectivity = subject.monitor.current() == .up ? .down : .up
        set(next)
        try await staying.wait("留下的订阅者收到之后的变化", patience: setup.patience) { $0.last == next }
        try await later.wait("新开的订阅者收到之后的变化", patience: setup.patience) { $0.last == next }
        let stale = leaving.states
        try require(stale.last != next, "已被取消的订阅不应再收到东西，实际 \(stale)")
    }

    public static func changesReachEverySubscriberInOrder(_ setup: Setup) async throws {
        let subject = setup.make()
        defer { subject.stop() }
        guard let set = subject.set else { throw ContractNotApplicable("这个监听器的链路状态不能由测试来改") }
        let start = subject.monitor.current()
        let other: LinkConnectivity = start == .up ? .down : .up
        let logs = (0..<2).map { _ in StateLog(subject.monitor.events) }
        defer { logs.forEach { $0.cancel() } }
        for log in logs {
            try await log.wait("先收到当前状态", patience: setup.patience) { $0 == [start] }
        }
        let script = [other, start, other, other, start]
        for state in script {
            set(state)
            try require(subject.monitor.current() == state, "改成 \(state) 之后 current() 应当立刻是它")
        }
        for (index, log) in logs.enumerated() {
            let got = try await log.wait("第 \(index + 1) 个订阅者收齐", patience: setup.patience) {
                $0.count >= script.count + 1
            }
            try require(got == [start] + script, "第 \(index + 1) 个订阅者收到 \(got)，应为 \([start] + script)")
        }
    }

    public static func earlierChangesAreNotReplayed(_ setup: Setup) async throws {
        let subject = setup.make()
        defer { subject.stop() }
        guard let set = subject.set else { throw ContractNotApplicable("这个监听器的链路状态不能由测试来改") }
        let start = subject.monitor.current()
        let other: LinkConnectivity = start == .up ? .down : .up
        // 没有人订阅的时候变了三次：之后才来的人只该看到最后的状态，不该读到过期的「通」。
        set(other)
        set(start)
        set(other)
        let log = StateLog(subject.monitor.events)
        defer { log.cancel() }
        try await log.wait("收到当前状态", patience: setup.patience) { !$0.isEmpty }
        try await Task.sleep(nanoseconds: 20_000_000)
        try require(log.states == [other], "订阅之前的变化不应补发，实际收到 \(log.states)")
    }
}

/// 在后台消费一条连通性事件流，记下每个状态。
final class StateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [LinkConnectivity] = []
    private var finished = false
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<LinkConnectivity>) {
        task = Task { [weak self] in
            for await state in stream {
                guard let self else { return }
                self.lock.withLock { self.recorded.append(state) }
            }
            self?.lock.withLock { self?.finished = true }
        }
    }

    deinit { task?.cancel() }

    var states: [LinkConnectivity] { lock.withLock { recorded } }
    var isFinished: Bool { lock.withLock { finished } }

    /// 停止消费（等同于消费方被取消）。
    func cancel() { task?.cancel() }

    @discardableResult
    func wait(
        _ what: String, patience: Double, until condition: @Sendable ([LinkConnectivity]) -> Bool
    ) async throws -> [LinkConnectivity] {
        let deadline = Date().addingTimeInterval(patience)
        while true {
            let snapshot = states
            if condition(snapshot) { return snapshot }
            if Date() >= deadline {
                throw ContractViolation("等了 \(patience) 秒仍未满足：\(what)。已收到 \(snapshot)")
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func waitUntilFinished(_ what: String, patience: Double) async throws {
        let deadline = Date().addingTimeInterval(patience)
        while !isFinished {
            if Date() >= deadline { throw ContractViolation("等了 \(patience) 秒仍未满足：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}
