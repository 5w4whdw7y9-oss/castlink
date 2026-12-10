import CastLinkCore
import Foundation

/// 触发本机 CarPlay 会话所需的最小启动参数。
public struct SameDeviceActivationRequest: Sendable, Equatable {
    public let deviceName: String
    public let deviceID: String
    /// 请手机来连的控制口。监听口起来之后才定得下来：配的端口被别人占着时，接收端退到系统分配的端口上，
    /// 这里要写实际的那个（所以是 `var`）。
    public var controlPort: UInt16
    public let prefer: NegotiatedFormat
    /// 个人热点模式（为 true 时协议层默认不携带 Wi-Fi 凭证）。
    public let usesPersonalHotspot: Bool
    /// 调试开关：为 true 时即便在个人热点模式下也在 `0x4301` 里带上 Wi‑Fi 凭证（默认 false）。
    public let sendsWiFiInHotspot: Bool

    public init(
        deviceName: String,
        deviceID: String,
        controlPort: UInt16,
        prefer: NegotiatedFormat,
        usesPersonalHotspot: Bool = false,
        sendsWiFiInHotspot: Bool = false
    ) {
        self.deviceName = deviceName
        self.deviceID = deviceID
        self.controlPort = controlPort
        self.prefer = prefer
        self.usesPersonalHotspot = usesPersonalHotspot
        self.sendsWiFiInHotspot = sendsWiFiInHotspot
    }
}

/// 本机配件触发层上报的生命周期事件。
public enum SameDeviceActivatorEvent: Sendable, Equatable {
    /// 本机控制通道已收到回连。
    case controlConnected
    /// 本机配件通道或事件通道已结束，需要上层收尾。
    case ended(reason: String)
}

/// 一次已激活的本机配件会话句柄。
public protocol SameDeviceActivationHandle: Sendable {
    var events: AsyncStream<SameDeviceActivatorEvent> { get }
    /// 撤销本机虚拟配件端点。必须幂等，可重复调用。
    func deactivate() async
}

/// 同机 CarPlay 触发端口（顶住真机 iAP2 `0x4300` 与私有框架桥接点）。
///
/// 跨平台构建与测试环境下使用默认 `UnavailableActivator` 或仿真桩；
/// 真实 iOS 实现属于独立可裁适配器，不进入本纯 Swift 目标。
public protocol SameDeviceActivator: Sendable {
    /// 快速可用性探测（默认 true；`UnavailableActivator` 返回 false，用于未接真机桥前免开监听）。
    var isAvailable: Bool { get }
    /// 本次激活是否已明知会先触发换网快速重关联（默认 false）。
    var expectsWiFiReassociateAtStart: Bool { get }
    func activate(request: SameDeviceActivationRequest) async throws -> any SameDeviceActivationHandle
}

extension SameDeviceActivator {
    public var isAvailable: Bool { true }
    public var expectsWiFiReassociateAtStart: Bool { false }
}

/// 默认不可用实现：在未接真机触发桥或非真机环境时干净拒绝，不触碰任何私有框架。
public struct UnavailableActivator: SameDeviceActivator, Equatable {
    public let reason: String
    public var isAvailable: Bool { false }

    public init(reason: String = "同机触发适配器未配置或当前平台不可用") {
        self.reason = reason
    }

    public func activate(request: SameDeviceActivationRequest) async throws
        -> any SameDeviceActivationHandle
    {
        throw CarPlaySameDeviceError.activatorUnavailable(reason)
    }
}
