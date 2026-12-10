import CastLinkPorts
import Foundation

/// 跨进程信号端口（`CrossProcessSignal`）的契约。仿真与 Darwin 通知的适配器共用。
///
/// 这里的「另一端」在仿真里是同一个实例，在真实适配器上可以是同一进程里的另一个实例——
/// 真正跨两个进程能不能收到，要两个进程，由平台侧另测。
public enum CrossProcessSignalContract {
    public struct Setup: Sendable {
        /// 发信号的一端与收信号的一端。
        public var sender: any CrossProcessSignal
        public var receiver: any CrossProcessSignal
        /// 等一个应该到的信号，最多等多少秒。
        public var patience: Double
        /// 断言「不应该收到」时，观察多少秒。
        public var quiet: Double

        public init(
            sender: any CrossProcessSignal, receiver: any CrossProcessSignal, patience: Double = 5,
            quiet: Double = 0.05
        ) {
            self.sender = sender
            self.receiver = receiver
            self.patience = patience
            self.quiet = quiet
        }
    }

    public static let clauses: [(name: String, run: @Sendable (Setup) async throws -> Void)] = [
        ("发出的信号送到订阅者", postReachesSubscriber),
        ("没有人订阅时发信号无害，之后才订阅的收不到之前的", postWithoutSubscribersIsHarmless),
        ("同一个名字的每个订阅者都收到", everySubscriberIsNotified),
        ("名字不同互不相干", namesAreIndependent),
        ("来不及取时连发多次，之后至少收到一次", burstsAreDeliveredAtLeastOnce),
        ("一个订阅者退订，其余订阅者不受影响", unsubscribingLeavesOthersAlone),
    ]

    // MARK: 条款

    public static func postReachesSubscriber(_ setup: Setup) async throws {
        let name = uniqueName()
        let counter = SignalCounter(setup.receiver.signals(named: name))
        try await counter.waitUntilListening(setup)
        setup.sender.post(name)
        try await counter.wait(atLeast: 1, "发出的信号送到订阅者", patience: setup.patience)
        counter.stop()
    }

    public static func postWithoutSubscribersIsHarmless(_ setup: Setup) async throws {
        let name = uniqueName()
        setup.sender.post(name)
        setup.sender.post(name)
        let counter = SignalCounter(setup.receiver.signals(named: name))
        try await Task.sleep(nanoseconds: UInt64(setup.quiet * 1_000_000_000))
        try require(counter.count == 0, "订阅之前发的信号不应补送，实际收到 \(counter.count) 个")
        setup.sender.post(name)
        try await counter.wait(atLeast: 1, "订阅之后发的照常送达", patience: setup.patience)
        counter.stop()
    }

    public static func everySubscriberIsNotified(_ setup: Setup) async throws {
        let name = uniqueName()
        let first = SignalCounter(setup.receiver.signals(named: name))
        let second = SignalCounter(setup.receiver.signals(named: name))
        try await first.waitUntilListening(setup)
        try await second.waitUntilListening(setup)
        setup.sender.post(name)
        try await first.wait(atLeast: 1, "第一个订阅者收到", patience: setup.patience)
        try await second.wait(atLeast: 1, "第二个订阅者收到", patience: setup.patience)
        first.stop()
        second.stop()
    }

    public static func namesAreIndependent(_ setup: Setup) async throws {
        let (wanted, other) = (uniqueName(), uniqueName())
        let onWanted = SignalCounter(setup.receiver.signals(named: wanted))
        let onOther = SignalCounter(setup.receiver.signals(named: other))
        try await onWanted.waitUntilListening(setup)
        try await onOther.waitUntilListening(setup)
        setup.sender.post(wanted)
        try await onWanted.wait(atLeast: 1, "订阅这个名字的收到", patience: setup.patience)
        try await Task.sleep(nanoseconds: UInt64(setup.quiet * 1_000_000_000))
        try require(onOther.count == 0, "订阅别的名字的不应收到，实际 \(onOther.count) 个")
        onWanted.stop()
        onOther.stop()
    }

    public static func burstsAreDeliveredAtLeastOnce(_ setup: Setup) async throws {
        let name = uniqueName()
        // 先订阅、但不去取：这期间连发 50 次。
        let stream = setup.receiver.signals(named: name)
        try await Task.sleep(nanoseconds: UInt64(setup.quiet * 1_000_000_000))
        for _ in 0..<50 { setup.sender.post(name) }
        let counter = SignalCounter(stream)
        try await counter.wait(atLeast: 1, "积压的信号至少送到一次", patience: setup.patience)
        try await Task.sleep(nanoseconds: UInt64(setup.quiet * 1_000_000_000))
        try require(counter.count <= 50, "收到的次数不应多于发出的次数，实际 \(counter.count)")
        // 之后再发的照常能收到（没有因为积压而卡死）。
        let before = counter.count
        setup.sender.post(name)
        try await counter.wait(atLeast: before + 1, "积压之后再发的照常送达", patience: setup.patience)
        counter.stop()
    }

    public static func unsubscribingLeavesOthersAlone(_ setup: Setup) async throws {
        let name = uniqueName()
        let leaving = SignalCounter(setup.receiver.signals(named: name))
        let staying = SignalCounter(setup.receiver.signals(named: name))
        try await leaving.waitUntilListening(setup)
        try await staying.waitUntilListening(setup)
        setup.sender.post(name)
        try await leaving.wait(atLeast: 1, "退订之前收得到", patience: setup.patience)
        try await staying.wait(atLeast: 1, "另一个订阅者收到", patience: setup.patience)

        leaving.stop()
        try await Task.sleep(nanoseconds: UInt64(setup.quiet * 1_000_000_000))
        let before = staying.count
        setup.sender.post(name)
        try await staying.wait(atLeast: before + 1, "留下的订阅者照常收到", patience: setup.patience)
        staying.stop()
    }

    private static func uniqueName() -> String { "castlink.contract.\(UUID().uuidString)" }
}

/// 在后台数一条信号流收到了几次。
final class SignalCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var received = 0
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<Void>) {
        task = Task { [weak self] in
            for await _ in stream {
                guard let self else { return }
                self.lock.withLock { self.received += 1 }
            }
        }
    }

    deinit { task?.cancel() }

    var count: Int { lock.withLock { received } }

    func stop() { task?.cancel() }

    /// 订阅是在流建立时登记的；真实适配器的登记可能要一点时间，等一小会儿再发。
    func waitUntilListening(_ setup: CrossProcessSignalContract.Setup) async throws {
        try await Task.sleep(nanoseconds: UInt64(setup.quiet * 1_000_000_000))
    }

    func wait(atLeast count: Int, _ what: String, patience: Double) async throws {
        let deadline = Date().addingTimeInterval(patience)
        while self.count < count {
            if Date() >= deadline {
                throw ContractViolation("等了 \(patience) 秒仍未满足：\(what)。已收到 \(self.count) 个")
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}
