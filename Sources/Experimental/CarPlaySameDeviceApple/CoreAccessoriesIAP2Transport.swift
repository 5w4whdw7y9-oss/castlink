#if canImport(ObjectiveC) && canImport(Security)
import CarPlaySameDevice
import CoreAccessoriesBridge
import Foundation

/// `IAP2ByteTransport` 的真机实现：把 CoreAccessories 的 ObjC 桥（`CLKCoreAccessoriesTransport`）接成
/// 纯 Swift 状态机要的「开一条字节通道、收发字节」。协议本身不懂，只搬字节。
///
/// 入站字节经桥的回调送来（任意线程），这里转成一条 `AsyncStream<Data>`。`stop()` 幂等。
/// 系统交来、桥没有往上交的（不是数据对象、太长、往上交时抛了异常）在这里计数并记进诊断。
public final class CoreAccessoriesIAP2Transport: IAP2ByteTransport, @unchecked Sendable {
    /// `start` 为什么没成。真机上「系统肯不肯让这个 App 连私有传输」是最大的未知，这三种要分得开：
    /// 接口不在（换了系统版本）、接口在但系统不给连接（多半是这个签名的 App 没权限）、连接有了但系统不给端点。
    /// 原始值是写进诊断的稳定代号，不要改。
    public enum StartFailureReason: String, Sendable, CaseIterable {
        case unavailable
        case connectionRefused = "connection_refused"
        case endpointRefused = "endpoint_refused"
        /// 调系统接口时它抛了异常。
        case exception
        case alreadyStarted = "already_started"
    }

    public enum Failure: Error, CustomStringConvertible {
        case start(StartFailureReason, detail: String)
        case notStarted
        case sendFailed(String)

        /// `start` 失败时的原因代号；别的失败为 nil。
        public var startReason: StartFailureReason? {
            if case .start(let reason, _) = self { return reason }
            return nil
        }

        /// 上层把这句原样记进诊断（`carplay.iap2.transport_start_failed`），所以 `start` 的失败以代号开头。
        public var description: String {
            switch self {
            case .start(let reason, let detail): return "\(reason.rawValue)｜\(detail)"
            case .notStarted: return "还没 start 或已 stop"
            case .sendFailed(let detail): return detail
            }
        }
    }

    /// 记一笔给诊断用：主题 + 字段。只有步骤、类型号和字节数，不带任何收发的内容。
    /// 字段是字典（没有次序）；接到诊断记录上时按名字排好再写，见 `AppleCarPlaySameDevice`。
    public typealias Trace = @Sendable (_ topic: String, _ fields: [String: String]) -> Void

    /// 这套系统接口在当前系统上还在不在。
    public static var isAvailable: Bool { CLKCoreAccessoriesTransport.isAvailable() }

    private let bridge = CLKCoreAccessoriesTransport()
    private let preferredConnectionType: UInt8?
    private let trace: Trace?
    private let lock = NSLock()
    private var continuation: AsyncStream<Data>.Continuation?
    private var started = false
    private var inbound = (chunks: 0, bytes: 0)
    private var outbound = (chunks: 0, bytes: 0)
    /// 桥没有往上交的段数，按原因代号分。
    private var dropped: [String: Int] = [:]

    public init(preferredConnectionType: UInt8? = nil, trace: Trace? = nil) {
        self.preferredConnectionType = preferredConnectionType
        self.trace = trace
    }

    public func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        // 系统接口在不在交给桥去查：它分得出是没有那个类、取不到客户端还是方法不在（错误码 2 / 3 / 4）。
        // 在这里先查一遍的话只能笼统地报「不可用」，真机上少一条线索。
        if lock.withLock({ started }) {
            let refusal = Failure.start(.alreadyStarted, detail: "已经 start 过了")
            noteStartFailure(refusal, bridgeCode: nil)
            throw refusal
        }
        let stream = AsyncStream<Data>(bufferingPolicy: .unbounded) { continuation in
            lock.withLock { self.continuation = continuation }
        }
        do {
            try bridge.start(
                withIdentifier: identifier, transportType: transportType,
                preferredConnectionType: preferredConnectionType.map(Int.init) ?? -1,
                onData: { [weak self] data in self?.received(data) },
                onDropped: { [weak self] reason, detail in self?.droppedInbound(reason, detail: detail) })
        } catch {
            let pending = lock.withLock { () -> AsyncStream<Data>.Continuation? in
                defer { continuation = nil }
                return continuation
            }
            pending?.finish()
            let code = (error as NSError).code
            let failure = Failure.start(
                Self.startFailureReason(bridgeCode: code), detail: (error as NSError).localizedDescription)
            noteStartFailure(failure, bridgeCode: code)
            throw failure
        }
        lock.withLock { started = true }
        trace?(
            "carplay.bridge.started",
            ["requestedType": "\(transportType)", "connectionType": "\(bridge.connectionTransportType)"])
        return stream
    }

    public func send(_ data: Data) async throws {
        try lock.withLock {
            guard started else { throw Failure.notStarted }
        }
        do {
            try bridge.send(data)
        } catch {
            throw Failure.sendFailed((error as NSError).localizedDescription)
        }
        lock.withLock {
            outbound.chunks += 1
            outbound.bytes += data.count
        }
    }

    public func stop() async {
        let ending = lock.withLock { () -> (AsyncStream<Data>.Continuation?, [String: String])? in
            guard started else { return nil }
            started = false
            let saved = self.continuation
            self.continuation = nil
            let totals = [
                "inChunks": "\(inbound.chunks)", "inBytes": "\(inbound.bytes)",
                "outChunks": "\(outbound.chunks)", "outBytes": "\(outbound.bytes)",
                "dropped": "\(dropped.values.reduce(0, +))",
            ]
            return (saved, totals)
        }
        guard let ending else { return }
        bridge.stop()
        ending.0?.finish()
        trace?("carplay.bridge.stopped", ending.1)
    }

    /// 桥的错误码 → 原因代号。不认识的码当成异常（桥以后加了码而这里没跟上时，至少不会报成「接口不在」）。
    static func startFailureReason(bridgeCode: Int) -> StartFailureReason {
        guard let code = CLKCoreAccessoriesErrorCode(rawValue: bridgeCode) else { return .exception }
        switch code {
        case .alreadyStarted: return .alreadyStarted
        case .classMissing, .clientMissing, .selectorsMissing: return .unavailable
        case .connectionRefused: return .connectionRefused
        case .endpointRefused: return .endpointRefused
        default: return .exception
        }
    }

    /// 桥报的「没往上交」的原因 → 写进诊断的代号。不认识的写成 `other`。
    static func dropCode(_ reason: CLKCoreAccessoriesDropReason) -> String {
        switch reason {
        case .notData: return "not_data"
        case .oversize: return "oversize"
        case .exception: return "exception"
        @unknown default: return "other"
        }
    }

    private func noteStartFailure(_ failure: Failure, bridgeCode: Int?) {
        guard let trace, let reason = failure.startReason else { return }
        var fields = ["reason": reason.rawValue]
        if let bridgeCode { fields["bridgeCode"] = "\(bridgeCode)" }
        trace("carplay.bridge.start_failed", fields)
    }

    private func received(_ data: Data) {
        let (continuation, isFirst) = lock.withLock { () -> (AsyncStream<Data>.Continuation?, Bool) in
            inbound.chunks += 1
            inbound.bytes += data.count
            return (self.continuation, inbound.chunks == 1)
        }
        // 系统到底有没有开口说话，是真机上要先看清的事；之后的每一段由上层按 iAP2 消息号记。
        if isFirst { trace?("carplay.bridge.first_inbound", ["bytes": "\(data.count)"]) }
        continuation?.yield(data)
    }

    /// 桥报的「实际给了什么」在诊断里叫什么：不是数据时是三个参数的类名，太长时是字节数，异常时是异常名。
    static func dropDetailField(_ reason: CLKCoreAccessoriesDropReason) -> String {
        switch reason {
        case .notData: return "args"
        case .oversize: return "bytes"
        case .exception: return "exception"
        @unknown default: return "detail"
        }
    }

    /// 每种原因只在头一次时记一笔（之后的只计数，总数写在 `carplay.bridge.stopped` 的 `dropped` 里）：
    /// 出这种事多半是系统换了交数据的方式，那样每一段都会中，逐段记会把诊断刷满。
    /// 记的是原因和「实际给了什么」（类名 / 字节数 / 异常名），没有任何内容。
    func droppedInbound(_ reason: CLKCoreAccessoriesDropReason, detail: String) {
        let code = Self.dropCode(reason)
        let isFirst = lock.withLock { () -> Bool in
            dropped[code, default: 0] += 1
            return dropped[code] == 1
        }
        guard isFirst else { return }
        trace?("carplay.bridge.inbound_dropped", ["reason": code, Self.dropDetailField(reason): detail])
    }
}

extension CoreAccessoriesIAP2Transport.Failure: IAP2TransportErrorCoded {
    /// 上层往诊断里写这个错误时用的代号（`CarPlayDiagnosticCode.classify`）：`start` 的失败就是原因代号，
    /// 和 `carplay.bridge.start_failed` 里的 `reason` 是同一个词。
    public var diagnosticCode: String {
        switch self {
        case .start(let reason, _): return reason.rawValue
        case .notStarted: return "not_started"
        case .sendFailed: return "send_failed"
        }
    }
}
#endif
