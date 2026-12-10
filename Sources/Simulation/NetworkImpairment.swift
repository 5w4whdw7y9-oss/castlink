import CastLinkPorts
import Foundation

/// 网络损伤配置（确定性，便于可复现测试）。
public struct NetworkImpairment: Sendable, Equatable {
    /// 每 N 个出站包丢 1 个（0 = 不丢）。确定性：丢第 N、2N、3N… 个。
    public var dropEvery: Int
    /// 固定单程延迟（由注入的 `TimeSource` 驱动；虚拟时钟下需 `advance` 才投递）。
    public var latency: TimeSpan
    /// 每 N 个出站包重复发 1 次（0 = 不重复）。确定性：重复第 N、2N… 个。
    public var duplicateEvery: Int
    /// 每 N 个出站包乱序 1 次（0 = 不乱序）：把第 N 个推迟到下一个之后再发。
    public var reorderEvery: Int
    public init(
        dropEvery: Int = 0, latency: TimeSpan = TimeSpan(nanos: 0), duplicateEvery: Int = 0,
        reorderEvery: Int = 0
    ) {
        self.dropEvery = dropEvery
        self.latency = latency
        self.duplicateEvery = duplicateEvery
        self.reorderEvery = reorderEvery
    }
    public static let perfect = NetworkImpairment()
    public var isActive: Bool {
        dropEvery > 0 || latency.nanos > 0 || duplicateEvery > 0 || reorderEvery > 0
    }
}

/// 线程安全计数器（同步方法，可在 async 中安全调用）。
final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

/// 传输装饰器：按损伤配置丢包 / 延迟出站包，模拟弱网。
public final class ImpairedTransport: Transport, @unchecked Sendable {
    private let base: any Transport
    private let impairment: NetworkImpairment
    private let clock: any TimeSource
    private let counter = AtomicCounter()
    private let holdBox = HoldBox()

    public init(_ base: any Transport, impairment: NetworkImpairment, clock: any TimeSource) {
        self.base = base
        self.impairment = impairment
        self.clock = clock
    }

    public var incoming: AsyncStream<Data> { base.incoming }
    public var peerAddress: String? { base.peerAddress }
    public var establishedOrder: UInt64? { base.establishedOrder }

    public func send(_ data: Data) async throws {
        let n = counter.next()
        if impairment.dropEvery > 0, n % impairment.dropEvery == 0 {
            return  // 丢包（优先级最高）
        }
        // 乱序：第 N 个暂存，等下一个发完再补发。
        if impairment.reorderEvery > 0, n % impairment.reorderEvery == 0 {
            holdBox.set(data)
            return
        }
        try await deliver(data)
        if impairment.duplicateEvery > 0, n % impairment.duplicateEvery == 0 {
            try await deliver(data)  // 重复
        }
        if let held = holdBox.take() { try await deliver(held) }  // 补发被乱序的那个
    }

    private func deliver(_ data: Data) async throws {
        if impairment.latency.nanos > 0 {
            let base = self.base
            _ = clock.schedule(after: impairment.latency) {
                Task { try? await base.send(data) }
            }
            return
        }
        try await base.send(data)
    }

    public func close() async {
        if let held = holdBox.take() { try? await deliver(held) }  // 关闭前补发残留
        await base.close()
    }
}

/// 乱序暂存槽（同步存取，不跨 await 持锁）。
final class HoldBox: @unchecked Sendable {
    private let lock = NSLock()
    private var held: Data?
    func set(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        held = data
    }
    func take() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let value = held
        held = nil
        return value
    }
}
