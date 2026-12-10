import CarLifeProtocol
import CastLinkCore
import CastLinkPorts
import Foundation

extension VirtualCarLifeCar {
    /// 车机怎么找到手机。两种真车上都有。
    public enum Discovery: Sendable, Equatable {
        /// 听 UDP 7999：收到手机的信标，就反连信标的来源地址。
        case listensForBeacon
        /// 每秒向 `to`（手机地址或广播地址）的 UDP 8999 发一次查询，收到「准备好了」就反连回信的来源地址。
        case sendsQuery(to: String)
    }

    /// 查询报文。真实车机发的确切内容没有抓到过；手机端只认里面有没有 `carlifehost` 这个词。
    public static let queryPayload = Data(#"{"carlifehost":"query"}"#.utf8)

    /// 一次 UDP 发现。车机找到手机后它自己结束；`stop()` 提前结束。
    public final class DiscoveryHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var socket: (any DatagramSocket)?
        private var timer: (any CancelToken)?
        private var stopped = false
        private var sent = 0

        /// 发过的查询数（只对 `.sendsQuery` 有意义）。
        public var queriesSent: Int { lock.withLock { sent } }
        /// 发现用的套接字是不是还开着（没开起来、已找到手机、已停止时为 false）。
        public var isSearching: Bool { lock.withLock { socket != nil && !stopped } }

        fileprivate init(socket: (any DatagramSocket)?) { self.socket = socket }

        public func stop() async {
            let (open, pending) = lock.withLock { () -> ((any DatagramSocket)?, (any CancelToken)?) in
                stopped = true
                defer {
                    socket = nil
                    timer = nil
                }
                return (socket, timer)
            }
            pending?.cancel()
            await open?.close()
        }

        fileprivate func countQuery() { lock.withLock { sent += 1 } }

        /// 记下下一次查询的定时器；已经停了就返回 false。
        fileprivate func keep(_ token: any CancelToken) -> Bool {
            lock.withLock {
                guard !stopped else { return false }
                timer = token
                return true
            }
        }
    }

    /// 以 UDP 发现的方式启动。`env.datagrams` 是车机这台主机上的数据报端口，`env.fabric` 用来反连手机。
    @discardableResult
    public func start(env: RuntimeEnv, discovery: Discovery) -> DiscoveryHandle {
        guard let datagrams = env.datagrams else { return DiscoveryHandle(socket: nil) }
        let fabric = env.fabric
        switch discovery {
        case .listensForBeacon:
            guard
                let socket = try? datagrams.bind(
                    port: CarLifeDiscovery.beaconPort, options: DatagramOptions())
            else { return DiscoveryHandle(socket: nil) }
            let handle = DiscoveryHandle(socket: socket)
            Task {
                for await packet in socket.incoming where packet.data == CarLifeDiscovery.beaconPayload {
                    await handle.stop()
                    await self.run(fabric: fabric, phoneHost: packet.from.host)
                    break
                }
            }
            return handle

        case .sendsQuery(let target):
            guard let socket = try? datagrams.bind(port: 0, options: DatagramOptions(allowBroadcast: true))
            else { return DiscoveryHandle(socket: nil) }
            let handle = DiscoveryHandle(socket: socket)
            let destination = DatagramEndpoint(host: target, port: CarLifeDiscovery.queryPort)
            Self.ask(socket: socket, destination: destination, clock: env.clock, handle: handle)
            Task {
                for await packet in socket.incoming where Self.isReady(packet.data) {
                    await handle.stop()
                    await self.run(fabric: fabric, phoneHost: packet.from.host)
                    break
                }
            }
            return handle
        }
    }

    /// 发一次查询，并排好一秒后的下一次。
    private static func ask(
        socket: any DatagramSocket, destination: DatagramEndpoint, clock: any TimeSource,
        handle: DiscoveryHandle
    ) {
        Task {
            guard handle.isSearching else { return }
            // 先记数再发：手机的回信到达时，这一次查询一定已经记上了。
            handle.countQuery()
            try? await socket.send(queryPayload, to: destination)
            let next = clock.schedule(after: .seconds(1)) {
                ask(socket: socket, destination: destination, clock: clock, handle: handle)
            }
            if !handle.keep(next) { next.cancel() }
        }
    }

    private static func isReady(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return object["carlifehost"] != nil && object["status"] as? String == "ready"
    }
}
