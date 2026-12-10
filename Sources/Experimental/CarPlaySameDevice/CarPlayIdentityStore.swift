import Foundation

/// 实验性同机 CarPlay 内容源的配件身份状态。
///
/// 同机 CarPlay 持久化身份约束：
/// 本模块只暴露「是否已导入」的脱敏状态与挂载配置，绝不读取、解析、打印或外发任何证书/私钥字节。
public enum CarPlayIdentityStatus: Sendable, Equatable {
    /// 尚未导入用户自备的配件身份文件。
    case missing
    /// 用户已导入过配件身份，但此刻暂时无法读取（如设备重启后尚未解锁导致钥匙串返回 `-25308`）。
    case unreadable
    /// 用户已完成导入（仅记录导入时间，不含任何凭据内容）。
    case imported(Date)
}

/// 配件身份外部挂载配置（只声明路径与约束，不执行证书内容读取）。
public struct CarPlayIdentityMountConfig: Sendable, Equatable {
    /// 约定所需的 3 个用户自备文件名（单文件体积受 `maxFileBytes` 限制）。
    public static let defaultRequiredFileNames = [
        "certificate.p7b",
        "leaf.cer",
        "private.x963",
    ]

    /// 单文件默认体积上限（64 KiB，防止误选超大文件）。
    public static let defaultMaxFileBytes = 64 * 1024

    /// 本地开发/导入收件箱目录；真机正式包由 Keychain 存储实现管理，可为 nil。
    public var directoryURL: URL?
    public var requiredFileNames: [String]
    public var maxFileBytes: Int

    public init(
        directoryURL: URL? = nil,
        requiredFileNames: [String] = CarPlayIdentityMountConfig.defaultRequiredFileNames,
        maxFileBytes: Int = CarPlayIdentityMountConfig.defaultMaxFileBytes
    ) {
        self.directoryURL = directoryURL
        self.requiredFileNames = requiredFileNames
        self.maxFileBytes = maxFileBytes
    }
}

/// 配件身份存储端口：真机侧由 Keychain 适配器实现，默认/跨平台测试使用 `MissingIdentityStore` 或仿真桩。
public protocol CarPlayIdentityStore: Sendable {
    var status: CarPlayIdentityStatus { get }
    var mountConfig: CarPlayIdentityMountConfig { get }
}

/// 默认未挂载实现：恒返回 `.missing`，触发安全降级（不开监听、不发 Bonjour、不激活本机配件端点）。
public struct MissingIdentityStore: CarPlayIdentityStore, Equatable {
    public let mountConfig: CarPlayIdentityMountConfig

    public var status: CarPlayIdentityStatus { .missing }

    public init(mountConfig: CarPlayIdentityMountConfig = CarPlayIdentityMountConfig()) {
        self.mountConfig = mountConfig
    }
}
