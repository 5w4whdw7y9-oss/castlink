import CastLinkCore
import Crypto
import Foundation

/// CarLife 认证应答：MD5("CARLIFE" + brand + model + sdk + 挑战去掉 "2.0;" 前缀)。
/// （挑战来自消息 98376 的 proto 字段 1；应答放消息 65609 的字段 1。）
public enum CarLifeAuth {
    public static func answer(brand: String, model: String, sdk: String, challenge: String)
        throws -> String
    {
        guard challenge.hasPrefix("2.0;"), challenge.count > 4 else {
            throw ProtocolError.authenticationFailed("不支持的 CarLife 认证挑战")
        }
        let text = "CARLIFE" + brand + model + sdk + challenge.dropFirst(4)
        return Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }
            .joined()
    }
}
