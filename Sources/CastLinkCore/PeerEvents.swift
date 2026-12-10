import CastLinkPorts
import Foundation

/// 把「服务实例的变化」翻译成「接收端的变化」的纯状态机（无 I/O）。
///
/// 两者不是一一对应：接收端的 `id` 是可连接的端点，实例换了地址，端点就变了——对上层来说是旧的
/// 接收端消失、新的出现；两个实例也可能映射到同一个端点。所以这里不逐事件直译，而是每次比较
/// 「事件前后可见的接收端集合」，把差异报出去。
public struct PeerEventTranslator: Sendable {
    private let transform: @Sendable (ServiceInstance) -> DiscoveredPeer?
    private var peers: [ServiceInstanceID: DiscoveredPeer] = [:]

    /// - Parameter transform: 把一个服务实例映射成接收端；返回 nil 表示这个实例不是可用的接收端。
    public init(_ transform: @escaping @Sendable (ServiceInstance) -> DiscoveredPeer?) {
        self.transform = transform
    }

    /// 吃一个服务事件，返回由它引起的接收端事件（先消失、再出现、最后更新；每一组里按 `id` 排序）。
    public mutating func handle(_ event: ServiceEvent) -> [PeerEvent] {
        let before = visible()
        switch event {
        case .appeared(let instance), .updated(let instance):
            peers[instance.id] = transform(instance)
        case .disappeared(let id):
            peers[id] = nil
        }
        let after = visible()

        var events: [PeerEvent] = []
        for id in before.keys.sorted() where after[id] == nil {
            events.append(.disappeared(id: id))
        }
        for id in after.keys.sorted() where before[id] == nil {
            if let peer = after[id] { events.append(.appeared(peer)) }
        }
        for id in after.keys.sorted() {
            if let old = before[id], let new = after[id], old != new { events.append(.updated(new)) }
        }
        return events
    }

    /// 当前可见的接收端，按 `id` 去重：多个实例映射到同一端点时，取实例名字典序最小的那个。
    private func visible() -> [String: DiscoveredPeer] {
        var result: [String: DiscoveredPeer] = [:]
        for instanceID in peers.keys.sorted(by: { $0.description < $1.description }) {
            guard let peer = peers[instanceID], result[peer.id] == nil else { continue }
            result[peer.id] = peer
        }
        return result
    }
}

/// 组装 `ProjectionSink.peerEvents` 用的两个构件。
public enum PeerEvents {
    /// 对端固定的 Sink：把一次性的发现结果逐个报成 `appeared`，然后结束。
    public static func fixed(_ peers: AsyncStream<DiscoveredPeer>) -> AsyncThrowingStream<
        PeerEvent, any Error
    > {
        AsyncThrowingStream { continuation in
            let task = Task {
                for await peer in peers { continuation.yield(.appeared(peer)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 靠服务发现找对端的 Sink：把服务事件流经 `PeerEventTranslator` 翻译成接收端事件流。
    /// 消费方取消时连带取消上游的浏览；上游以错误结束时原样传出。
    public static func map(
        _ services: AsyncThrowingStream<ServiceEvent, any Error>,
        _ transform: @escaping @Sendable (ServiceInstance) -> DiscoveredPeer?
    ) -> AsyncThrowingStream<PeerEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var translator = PeerEventTranslator(transform)
                do {
                    for try await event in services {
                        for translated in translator.handle(event) { continuation.yield(translated) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
