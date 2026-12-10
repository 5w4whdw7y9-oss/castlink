import Foundation

/// 连出去没成时，系统给的原因。
///
/// `TransportError` 只分四种，各处都在穷举它，不往里加。这里把系统原始的类别和错误号
/// 另带出来，**只给诊断用**：上层照旧按 `TransportError` 办事，记「没连上」那一笔时顺手带上它，读记录的人才
/// 分得出「对面明确拒了」「根本到不了」「没人应」——实车上有几趟邀请没成，记录里都只写着 refused。
///
/// 拿它办事的只有一处：亿连宿在邀请口被车机「明确拒了」的那一下，把上一条会话留着晚关的连接关掉（拒了说明
/// 包到了车机又回来，网是通的；到不了的不关。见 `EasyConnReverseSink.closeHeldIfTheCarRefused`）。再有第二处
/// 要用的话，先想想是不是该给 `TransportError` 之外另开一个上层认的说法，别一处一处地读这里。
public struct TransportConnectFailure: Sendable, Equatable {
    public enum Reason: String, Sendable, CaseIterable {
        /// 对面明确拒了：那个端口没人听，或者连接被对面复位。
        case refused
        /// 到不了：没有路由、网络不通、主机不可达或已经下线。
        case unreachable
        /// 本机没有合适的地址可以连出去：要求和对端同一个网段而本机在那个网段没有地址，或者系统说地址不可用。
        case noLocalAddress
        /// 一直没有回音，到点了。
        case timedOut
        /// 系统给这条连接配的本地地址和端口正被占着。
        case addressInUse
        /// 别的：端点写法不对、域名解析不出、系统给了上面没列的错误号。
        case other
    }

    public var reason: Reason
    /// 系统的错误号（`errno`）。不是系统用错误号报的（我们自己的时限到点、本机没有那个网段的地址、端点写法
    /// 不对、域名解析不出）时为 nil。数值是这个平台的，Darwin 和 Linux 不一样，要和 `reason` 一起读。
    public var code: Int32?

    public init(reason: Reason, code: Int32? = nil) {
        self.reason = reason
        self.code = code
    }

    /// 按系统的错误号归类。
    public static func system(_ code: Int32) -> TransportConnectFailure {
        let reason: Reason
        switch code {
        case ECONNREFUSED, ECONNRESET: reason = .refused
        case ENETUNREACH, EHOSTUNREACH, ENETDOWN, EHOSTDOWN: reason = .unreachable
        case EADDRNOTAVAIL: reason = .noLocalAddress
        case ETIMEDOUT: reason = .timedOut
        case EADDRINUSE: reason = .addressInUse
        default: reason = .other
        }
        return TransportConnectFailure(reason: reason, code: code)
    }

    /// 这种原因抛哪一种 `TransportError`。适配器照它抛，两边才不会说岔：只有「没回音」和「本地地址被占」
    /// 单分，其余都是 `refused`（「到不了」在 `TransportError` 里一直归在 `refused`）。
    public var error: TransportError {
        switch reason {
        case .timedOut: return .timedOut
        case .addressInUse: return .addressInUse
        case .refused, .unreachable, .noLocalAddress, .other: return .refused
        }
    }
}

/// 适配器用的小账本：每个端点记最近一次没连上的原因，连上了就把那个端点的划掉。
/// 最多记 `capacity` 个端点，满了丢最早记的。
public final class TransportConnectFailureLedger: @unchecked Sendable {
    public static let capacity = 16

    private let lock = NSLock()
    private var entries: [(endpoint: TransportEndpoint, failure: TransportConnectFailure)] = []

    public init() {}

    public func failed(_ endpoint: TransportEndpoint, _ failure: TransportConnectFailure) {
        lock.withLock {
            entries.removeAll { $0.endpoint == endpoint }
            entries.append((endpoint, failure))
            if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        }
    }

    public func connected(_ endpoint: TransportEndpoint) {
        lock.withLock { entries.removeAll { $0.endpoint == endpoint } }
    }

    public func last(_ endpoint: TransportEndpoint) -> TransportConnectFailure? {
        lock.withLock { entries.last { $0.endpoint == endpoint }?.failure }
    }
}
