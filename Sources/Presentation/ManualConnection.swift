import CastLinkAppCore
import CastLinkCore
import Foundation

/// 手动连接表单的提交。
public enum ManualConnection {
    /// 把表单里的文字交给控制器。端口文字转不了整数时按 0 交过去，这样错误的先后（协议 → 地址 → 端口）
    /// 与 `CastController.cast(toHost:port:via:)` 一致。成功返回 nil；不合法时控制器什么都不改。
    public static func submit(
        _ controller: CastController, host: String, port: String, via sink: SinkID
    ) async -> ManualReceiverError? {
        do {
            try await controller.cast(toHost: host, port: CastPresentation.port(from: port) ?? 0, via: sink)
            return nil
        } catch {
            return (error as? ManualReceiverError) ?? .invalidHost
        }
    }
}
