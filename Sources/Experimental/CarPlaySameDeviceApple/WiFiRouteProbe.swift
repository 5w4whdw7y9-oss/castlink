#if canImport(Network)
import CastLinkPorts
import Foundation
import Network

/// 不发包地问系统一句：走 Wi‑Fi 去那台车机，本机用哪个地址。
///
/// 做法：朝车机的地址和端口建一条 UDP 的 `NWConnection`，限定只走 Wi‑Fi。UDP 的「连上」只是让系统选好路、
/// 定下本机这一头的地址，**一个包都不发**；就绪之后从它的路径上读本机地址，读完就撤掉。
///
/// 现在只拿来**记一笔**——和我们自己按网卡挑的地址（`SameDeviceLocalAddress`）比一比对不对得上；挑地址的办法不换。
/// 用户的记录里出现对不上的，再谈换不换。**地址本身不进记录**（规矩见 `SameDeviceLocalAddress.Choice`）：
/// 记的是对不对得上、哪块网卡、怎么完的、问了多久。
///
/// 结果只回一次。从 `start()` 起到回结果为止它自己留着自己，调用的人不用另外握着；到点（`timeout`）一定有结果。
public final class WiFiRouteProbe: @unchecked Sendable {
    public enum Outcome: Sendable, Equatable {
        /// 系统答了：走 Wi‑Fi 去那台车机，本机用这个地址（点分的四段）、这块网卡。
        case answered(localAddress: String, interface: String?)
        /// 系统说走 Wi‑Fi 到不了那里（没连 Wi‑Fi，或者那个地址不在 Wi‑Fi 这一边）。
        case unsatisfied
        /// 到点了系统还没给说法。
        case timedOut
        /// 系统说这条路建不起来。
        case failed
        /// 给的车机地址不是一个 IPv4 地址，或者端口是 0：没问。
        case notAsked
        /// 被叫停了（投屏先收了场）。
        case cancelled
    }

    public struct Report: Sendable, Equatable {
        public var outcome: Outcome
        /// 从开始问到有这个结果，用了多少毫秒。
        public var milliseconds: Int
    }

    private let host: String
    private let port: UInt16
    private let timeout: TimeSpan
    private let completion: @Sendable (Report) -> Void
    private let queue = DispatchQueue(label: "castlink.wifi-route-probe")
    private let lock = NSLock()
    private var connection: NWConnection?
    private var began: DispatchTime?
    /// 到点那一下排着的活。有了结果就撤掉它。
    private var deadline: DispatchWorkItem?
    private var done = false

    /// - completion: 结果，只叫一次。在这个探针自己的队列上叫，或者（没问、被叫停时）在调 `start` / `cancel` 的线程上叫。
    public init(
        host: String, port: UInt16, timeout: TimeSpan, completion: @escaping @Sendable (Report) -> Void
    ) {
        self.host = host
        self.port = port
        self.timeout = timeout
        self.completion = completion
    }

    public func start() {
        let alreadyBegan: Bool = lock.withLock {
            if began != nil || done { return true }
            began = DispatchTime.now()
            return false
        }
        guard !alreadyBegan else { return }
        // 地址自己核：系统的那个构造函数连「192.168.43」这种缺一段的简写也收（当成 192.168.0.43）。
        guard let octets = Self.octets(host), let address = IPv4Address(Data(octets)), port != 0,
            let port = NWEndpoint.Port(rawValue: port)
        else {
            return finish(.notAsked)
        }
        let parameters = NWParameters.udp
        parameters.requiredInterfaceType = .wifi
        let connection = NWConnection(host: .ipv4(address), port: port, using: parameters)
        // 这里故意强握着 self：没问完之前它得活着；`finish` 里把这个回调摘掉，环就断了。
        connection.stateUpdateHandler = { state in self.changed(to: state) }
        // 到点那一下排着的活只弱握着 self：没问完之前，上面那个回调和连接互相握着，探针活得到到点；
        // 早有了结果的，`finish` 把那一环断开、把这个活撤掉，探针当场就能放，不用拖到时限到点
        // （撤掉的活要到点才被队列扔掉，所以不能让它强握着探针）。
        let deadline = DispatchWorkItem { [weak self] in self?.finish(.timedOut) }
        let late: Bool = lock.withLock {
            if done { return true }
            self.connection = connection
            self.deadline = deadline
            return false
        }
        guard !late else { return }
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(max(0, timeout.nanos))), execute: deadline)
        connection.start(queue: queue)
    }

    private func changed(to state: NWConnection.State) {
        switch state {
        case .ready: finish(Self.read(lock.withLock { connection }?.currentPath))
        case .waiting: finish(.unsatisfied)
        case .failed: finish(.failed)
        case .setup, .preparing, .cancelled: break
        @unknown default: break
        }
    }

    /// 叫停。还没结果的话，结果是 `.cancelled`；已经有结果了就什么都不做。
    public func cancel() {
        finish(.cancelled)
    }

    /// 问一次，等结果。等着的任务被取消时这边跟着叫停，结果是 `.cancelled`。
    public static func ask(host: String, port: UInt16, timeout: TimeSpan) async -> Report {
        let holder = Holder()
        return await withTaskCancellationHandler {
            // 裸续体（照 Tools/ci/continuations-baseline.txt 开头那两句看过）：① 恢复它的只有探针的结果，而结果在每一条路上都只回一次——没问、就绪、不通、
            // 建不起来、到点、被叫停（所在任务被取消时 `onCancel` 叫停；取消抢在探针建好之前的，`hold` 当场叫停）。
            // ② 有时限：`timeout` 到点一定回 `.timedOut`。
            await withCheckedContinuation { (continuation: CheckedContinuation<Report, Never>) in
                let probe = WiFiRouteProbe(host: host, port: port, timeout: timeout) {
                    continuation.resume(returning: $0)
                }
                holder.hold(probe)
                probe.start()
            }
        } onCancel: {
            holder.cancel()
        }
    }

    /// 就绪之后从路径上读本机这一头的地址。读不出一个像样的 IPv4（回环、组播那一段不算）就当系统没给出路。
    private static func read(_ path: NWPath?) -> Outcome {
        guard let path, path.status == .satisfied, path.usesInterfaceType(.wifi),
            case .hostPort(let host, _)? = path.localEndpoint, case .ipv4(let address) = host,
            let dotted = dotted([UInt8](address.rawValue))
        else { return .unsatisfied }
        return .answered(
            localAddress: dotted, interface: path.availableInterfaces.first { $0.type == .wifi }?.name)
    }

    /// 点分的四段读成四个字节。只认规规矩矩的写法：正好四段，每段是 1 到 3 个数字、不超过 255、不带多余的 0。
    static func octets(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard (1...3).contains(part.utf8.count), part.utf8.allSatisfy({ (48...57).contains($0) }),
                part == "0" || !part.hasPrefix("0"), let value = UInt8(part)
            else { return nil }
            bytes.append(value)
        }
        return bytes
    }

    /// 四个字节写成点分的四段；回环（127 开头）和组播及以上（224 起）的不要。
    static func dotted(_ bytes: [UInt8]) -> String? {
        guard bytes.count == 4, bytes[0] != 127, bytes[0] != 0, bytes[0] < 224 else { return nil }
        return bytes.map { String($0) }.joined(separator: ".")
    }

    private func finish(_ outcome: Outcome) {
        let state: (connection: NWConnection?, began: DispatchTime?, deadline: DispatchWorkItem?)? =
            lock.withLock {
                if done { return nil }
                done = true
                defer {
                    connection = nil
                    deadline = nil
                }
                return (connection, began, deadline)
            }
        guard let state else { return }
        state.deadline?.cancel()
        state.connection?.stateUpdateHandler = nil
        state.connection?.cancel()
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = state.began.map { now >= $0.uptimeNanoseconds ? now - $0.uptimeNanoseconds : 0 } ?? 0
        completion(Report(outcome: outcome, milliseconds: Int(elapsed / 1_000_000)))
    }

    /// `ask` 里握着探针的那个盒子：取消可能抢在探针建好之前到。
    private final class Holder: @unchecked Sendable {
        private let lock = NSLock()
        private var probe: WiFiRouteProbe?
        private var cancelled = false

        func hold(_ probe: WiFiRouteProbe) {
            let already: Bool = lock.withLock {
                self.probe = probe
                return cancelled
            }
            if already { probe.cancel() }
        }

        func cancel() {
            let probe: WiFiRouteProbe? = lock.withLock {
                cancelled = true
                return self.probe
            }
            probe?.cancel()
        }
    }
}
#endif
