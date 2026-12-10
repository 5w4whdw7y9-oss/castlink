import CastLinkCore
import CastLinkPorts
import Foundation

/// 平台边界端口一：本机 iAP2 原始字节通道（顶住真机 CoreAccessories ObjC 桥接那一跳）。
///
/// 真机侧由苹果平台适配层的最小 ObjC 桥实现本协议；跨平台开发与仿真测试侧注入内存虚拟传输。
public protocol IAP2ByteTransport: Sendable {
    /// 创建并发布本机虚拟配件端点（Wi-Fi 同机场景 `transportType = 2`），返回系统送来的入站字节流。
    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data>
    /// 向本机系统发送一段编码好的 iAP2 链路帧字节。
    func send(_ data: Data) async throws
    /// 撤销端点并关闭入站字节流。必须幂等，可重复调用。
    func stop() async
}

/// 平台传输错误可选遵循本协议，直接提供稳定、脱敏的诊断原因代号（零自由文本）。
public protocol IAP2TransportErrorCoded: Error {
    var diagnosticCode: String { get }
}

/// 平台边界端口二：配件身份证书出示与挑战签名委托（由真机 Keychain + 系统安全框架实现）。
///
/// 红线声明：本纯 Swift 模块绝不自行读取证书文件、绝不解析私钥、绝不实现认证密码学；
/// 收到 `0xAA00` / `0xAA02` 时仅原样透传给本端口。
public protocol CarPlayAuthSigner: Sendable {
    /// 返回供 `0xAA01` 出示的证书链原始字节。
    func certificateChain() throws -> Data
    /// 对 `0xAA02` 下发的挑战字节生成供 `0xAA03` 回复的签名。
    func sign(challenge: Data) throws -> Data
}

/// CarPlay 模块统一的脱敏错误分类器：把任意 `Error` 归一为有限集合的稳定代号，
/// 绝不将自由文本 `"\(error)"` 或 `localizedDescription` 写入诊断。
public enum CarPlayDiagnosticCode {
    /// 与 `CoreAccessoriesIAP2Transport.StartFailureReason` 对齐的白名单前缀代号。
    private static let knownBridgeCodes = [
        "unavailable",
        "connection_refused",
        "endpoint_refused",
        "exception",
        "already_started",
    ]

    public static func classify(_ error: any Error) -> String {
        if let coded = error as? any IAP2TransportErrorCoded {
            return coded.diagnosticCode
        }
        if let sameDevice = error as? CarPlaySameDeviceError {
            return sameDevice.diagnosticCode
        }
        if let proto = error as? ProtocolError {
            switch proto {
            case .malformed: return "protocol.malformed"
            case .authenticationFailed: return "protocol.auth_failed"
            case .limitExceeded: return "protocol.limit_exceeded"
            case .negotiationFailed: return "protocol.negotiation_failed"
            case .closed: return "protocol.closed"
            case .timedOut: return "protocol.timed_out"
            }
        }
        if let transport = error as? TransportError {
            switch transport {
            case .closed: return "transport.closed"
            case .refused: return "transport.refused"
            case .addressInUse: return "transport.address_in_use"
            case .timedOut: return "transport.timed_out"
            }
        }
        if let discovery = error as? ServiceDiscoveryError {
            switch discovery {
            case .permissionDenied: return "discovery.permission_denied"
            case .unavailable: return "discovery.unavailable"
            }
        }
        let desc = String(describing: error)
        for code in knownBridgeCodes where desc == code || desc.hasPrefix(code + "｜") {
            return code
        }
        return "other"
    }
}
