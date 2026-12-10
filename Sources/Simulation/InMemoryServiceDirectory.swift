import CastLinkPorts
import Foundation

/// 内存里的服务目录：同时充当服务浏览与服务广播两个端口的仿真实现。
///
/// 测试用 `publish` / `withdraw` 脚本化「车机上线、改 TXT、换地址、下线」；`advertise` 登记进同一张表，
/// 所以「本机广播、本机浏览」在进程内闭环。真实对应物是 Bonjour 适配器。
public final class InMemoryServiceDirectory: ServiceBrowser, ServiceAdvertiser, @unchecked Sendable {
    private typealias Continuation = AsyncThrowingStream<ServiceEvent, any Error>.Continuation
    /// 一次变化要通知谁、通知什么。在状态锁里定下来，放开之后再发。
    private typealias Announcement = (event: ServiceEvent, targets: [Continuation])

    /// 状态锁。浏览流的退订回调（消费方被取消时，在取消它的那个线程上跑）也要拿它，所以**持着它的时候
    /// 不往任何流里送东西**：送东西会去叫醒消费方，叫醒要拿消费方任务的状态锁，而那把锁可能正被
    /// 「取消」握着、等着拿这把锁——两头互相等死。
    private let lock = NSLock()
    /// 次序锁：一次变化「改状态 + 通知」做完，下一次才开始，订阅者收到的先后与变化的先后一致。
    /// 退订回调不拿它。
    private let delivery = NSLock()
    private var instances: [ServiceInstanceID: ServiceInstance] = [:]
    private var subscribers: [Int: (type: ServiceType, continuation: Continuation)] = [:]
    private var nextSubscriber = 0
    private var permissionDenied = false
    private let localAddresses: [String]

    /// - Parameter localAddresses: 本机地址；`advertise` 登记的实例以它们为地址。
    public init(localAddresses: [String] = ["192.168.43.1"]) {
        self.localAddresses = localAddresses
    }

    /// 当前有多少条浏览流开着。测试据此确认消费方取消后资源已释放。
    public var activeBrowseCount: Int { lock.withLock { subscribers.count } }

    /// 让一个实例出现在网络上；已存在则按新值更新，值没变则什么都不发生。
    public func publish(_ instance: ServiceInstance) {
        delivery.withLock { announce(lock.withLock { store(instance) }) }
    }

    /// 调用方须持状态锁。返回这次变化要发的通知，由调用方放开状态锁之后发。
    private func store(_ instance: ServiceInstance) -> Announcement? {
        let previous = instances[instance.id]
        guard previous != instance else { return nil }
        instances[instance.id] = instance
        let event: ServiceEvent = previous == nil ? .appeared(instance) : .updated(instance)
        return (event, subscribers(of: instance.id.type))
    }

    /// 调用方须持状态锁。
    private func subscribers(of type: ServiceType) -> [Continuation] {
        subscribers.values.filter { $0.type == type }.map(\.continuation)
    }

    /// 调用方须持次序锁、不持状态锁。
    private func announce(_ announcement: Announcement?) {
        guard let announcement else { return }
        for target in announcement.targets { target.yield(announcement.event) }
    }

    /// 让一个实例从网络上消失。
    public func withdraw(_ id: ServiceInstanceID) {
        delivery.withLock {
            announce(
                lock.withLock { () -> Announcement? in
                    guard instances.removeValue(forKey: id) != nil else { return nil }
                    return (.disappeared(id), subscribers(of: id.type))
                })
        }
    }

    /// 收回本地网络权限：正在进行的浏览以 `permissionDenied` 结束，之后的浏览与广播直接失败。
    public func denyPermission() {
        let ended: [Continuation] = lock.withLock {
            permissionDenied = true
            let all = subscribers.values.map(\.continuation)
            subscribers.removeAll()
            return all
        }
        for continuation in ended {
            continuation.finish(throwing: ServiceDiscoveryError.permissionDenied)
        }
    }

    /// 恢复本地网络权限。已经结束的浏览不会复活，要重新 `browse`。
    public func grantPermission() {
        lock.withLock { permissionDenied = false }
    }

    public func browse(_ type: ServiceType) -> AsyncThrowingStream<ServiceEvent, any Error> {
        AsyncThrowingStream { continuation in
            // 登记和补发「此刻在线的」在次序锁里一起做：之后的变化一定排在这批后面。
            let token: Int? = delivery.withLock {
                let registered = lock.withLock { () -> (token: Int, online: [ServiceInstance])? in
                    guard !permissionDenied else { return nil }
                    let token = nextSubscriber
                    nextSubscriber += 1
                    subscribers[token] = (type, continuation)
                    return (token, instances.values.filter { $0.id.type == type })
                }
                guard let registered else { return nil }
                for instance in registered.online.sorted(by: { $0.id.name < $1.id.name }) {
                    continuation.yield(.appeared(instance))
                }
                return registered.token
            }
            guard let token else {
                continuation.finish(throwing: ServiceDiscoveryError.permissionDenied)
                return
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { _ = self.subscribers.removeValue(forKey: token) }
            }
        }
    }

    public func advertise(_ service: ServiceAdvertisement) async throws -> any ServiceRegistration {
        let id = ServiceInstanceID(name: service.name, type: service.type)
        let instance = ServiceInstance(
            id: id, addresses: localAddresses, port: service.port, txt: service.txt)
        let refusal: ServiceDiscoveryError? = delivery.withLock {
            let (refusal, announcement) = lock.withLock { () -> (ServiceDiscoveryError?, Announcement?) in
                if permissionDenied { return (.permissionDenied, nil) }
                if instances[id] != nil { return (.unavailable("实例名已被占用：\(id)"), nil) }
                return (nil, store(instance))
            }
            announce(announcement)
            return refusal
        }
        if let refusal { throw refusal }
        return Registration(directory: self, id: id, port: service.port)
    }

    private final class Registration: ServiceRegistration, @unchecked Sendable {
        private let directory: InMemoryServiceDirectory
        private let id: ServiceInstanceID
        private let port: UInt16
        private let lock = NSLock()
        private var cancelled = false

        init(directory: InMemoryServiceDirectory, id: ServiceInstanceID, port: UInt16) {
            self.directory = directory
            self.id = id
            self.port = port
        }

        func update(txt: [String: String]) async throws {
            let isCancelled = lock.withLock { cancelled }
            guard !isCancelled else { throw ServiceDiscoveryError.unavailable("广播已撤回：\(id)") }
            directory.publish(
                ServiceInstance(id: id, addresses: directory.localAddresses, port: port, txt: txt))
        }

        func cancel() async {
            let first = lock.withLock {
                defer { cancelled = true }
                return !cancelled
            }
            if first { directory.withdraw(id) }
        }
    }
}
