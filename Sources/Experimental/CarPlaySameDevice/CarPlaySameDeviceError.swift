import CastLinkCore
import Foundation

/// 实验性本机 CarPlay 内容源的强类型错误，供上层按原因精确分类与诊断。
///
/// 遵循 `CastLinkCore.ContentSourceFailure`：`CastFailure.diagnose` 优先采用
/// `endingBeforeFirstPicture` 对应的用户可操作归因，其余归入 `.media` / `.contentDidNotStart`，
/// `AppCore` 无需引用本实验模块即可保持可裁性；细节文案经 `CustomStringConvertible` 仅进诊断，绝不含证书/密钥字节。
public enum CarPlaySameDeviceError: ContentSourceFailure, Sendable, Equatable, CustomStringConvertible {
    /// 未导入用户自备的配件身份文件（触发安全降级）。
    case identityMissing
    /// 配件身份已导入但此刻暂时读不出来（如设备重启后尚未解锁导致钥匙串不可读）。
    case identityUnreadable
    /// 同机触发端口不可用（未注入真机桥接或当前运行环境不支持）。
    case activatorUnavailable(String)
    /// 当前内容源已在运行中，拒绝重复启动。
    case alreadyRunning
    /// 触发本机配件端点或启动接收会话失败。
    case activationFailed(String)
    /// 本机四个接收监听口启动失败（已脱敏分类码；避免原样 `TransportError` 被误判为「车机不可达」）。
    case loopbackStartFailed(String)

    /// 固定脱敏诊断代号（不含自由文本细节）。
    public var diagnosticCode: String {
        switch self {
        case .identityMissing: return "identity_missing"
        case .identityUnreadable: return "identity_unreadable"
        case .activatorUnavailable: return "activator_unavailable"
        case .alreadyRunning: return "already_running"
        case .activationFailed: return "activation_failed"
        case .loopbackStartFailed: return "loopback_start_failed"
        }
    }

    /// 起不来时的用户可操作归因：
    /// - 签名/权限或系统接口变更（`connection_refused` / `endpoint_refused` / `unavailable` / `exception`）
    /// 与本机监听启动失败用户无法靠重启修好，答 `nil` 走笼统的导出诊断；
    /// - 仅在用户有明确下一步动作的情形下返回具体枚举项。
    public var endingBeforeFirstPicture: ContentSourceEnding? {
        switch self {
        case .identityMissing:
            return .identityMissing
        case .identityUnreadable:
            return .identityUnreadable
        case .activatorUnavailable(let reason):
            return reason == "no_local_ipv4" ? .phoneHasNoLocalNetwork : nil
        case .activationFailed(let code):
            return code == "already_started" ? .accessoryLinkNotOpened : nil
        case .alreadyRunning, .loopbackStartFailed:
            return nil
        }
    }

    public var description: String {
        switch self {
        case .identityMissing:
            return "未导入配件身份文件"
        case .identityUnreadable:
            return "暂时无法读取配件身份文件"
        case .activatorUnavailable(let reason):
            return "本机配件触发器不可用：\(reason)"
        case .alreadyRunning:
            return "内容源已在运行中"
        case .activationFailed(let detail):
            return "本机配件激活失败：\(detail)"
        case .loopbackStartFailed(let code):
            return "本机接收监听启动失败：\(code)"
        }
    }
}
