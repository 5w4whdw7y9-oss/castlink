import Crypto
import Foundation

/// WebSocket 开场握手（RFC 6455 §4）：校验升级请求、算 `Sec-WebSocket-Accept`、拼请求/响应。纯逻辑。
public enum WebSocketHandshake {
    /// §1.3 规定的固定 GUID。
    static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    public enum Rejection: Error, Equatable, Sendable {
        /// 不是 GET。
        case methodNotAllowed
        /// 不是 HTTP/1.1：升级机制是 HTTP/1.1 才有的（§4.2.1 第 1 条）。
        case httpVersionTooOld
        /// 缺 `Upgrade: websocket` / `Connection: Upgrade`：只是个普通 HTTP 请求。
        case notAnUpgrade
        /// `Sec-WebSocket-Version` 不是 13 → 426，并告知支持的版本。
        case unsupportedVersion
        /// `Sec-WebSocket-Key` 缺失或不是 16 字节的 base64。
        case badKey
    }

    /// `Sec-WebSocket-Accept` = base64( SHA-1( key + GUID ) )（§4.2.2 第 5 步）。
    public static func acceptValue(forKey key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + guid).utf8))).base64EncodedString()
    }

    /// 校验升级请求（§4.2.1），通过则返回客户端的 `Sec-WebSocket-Key`。
    public static func validateUpgrade(_ request: HTTPRequestHead) -> Result<String, Rejection> {
        guard request.method == "GET" else { return .failure(.methodNotAllowed) }
        guard request.version == "HTTP/1.1" else { return .failure(.httpVersionTooOld) }
        guard request.headerContainsToken("Upgrade", "websocket"),
            request.headerContainsToken("Connection", "Upgrade")
        else { return .failure(.notAnUpgrade) }
        guard request.header("Sec-WebSocket-Version")?.trimmingCharacters(in: .whitespaces) == "13" else {
            return .failure(.unsupportedVersion)
        }
        guard let key = request.header("Sec-WebSocket-Key")?.trimmingCharacters(in: .whitespaces),
            let decoded = Data(base64Encoded: key), decoded.count == 16
        else { return .failure(.badKey) }
        return .success(key)
    }

    /// 服务端的 101 响应。不回 `Sec-WebSocket-Extensions`/`-Protocol`，即不协商任何扩展与子协议。
    public static func acceptResponse(forKey key: String) -> Data {
        Data(
            ("HTTP/1.1 101 Switching Protocols\r\n" + "Upgrade: websocket\r\n" + "Connection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(acceptValue(forKey: key))\r\n\r\n").utf8)
    }

    /// 客户端的升级请求（仿真里的「浏览器」与回环测试用）。
    public static func upgradeRequest(host: String, path: String, key: String, origin: String? = nil) -> Data
    {
        var text = "GET \(path) HTTP/1.1\r\nHost: \(host)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        text += "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n"
        if let origin { text += "Origin: \(origin)\r\n" }
        text += "\r\n"
        return Data(text.utf8)
    }

    /// 客户端校验服务端响应：状态 101 且 `Sec-WebSocket-Accept` 与自己的 key 对得上（§4.1）。
    /// 返回响应头占用的字节数；还没收全返回 nil；不合格抛错。
    public static func validateResponse(_ buffer: Data, key: String) throws -> Int? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 16 * 1024 { throw WebSocketError.protocolViolation("握手响应过长") }
            return nil
        }
        // "\r\n" 在 Swift 里是一个字符簇，按 Character 切行最稳。
        let lines = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
            .split(whereSeparator: { $0 == "\r\n" || $0 == "\n" || $0 == "\r" }).map(String.init)
        guard let status = lines.first, status.hasPrefix("HTTP/1.1 101") else {
            // 对面发来的那一行不带进错误里（错误会被记进诊断）：只留状态码。
            let code = lines.first?.split(separator: " ").dropFirst().first.flatMap { token -> String? in
                token.count == 3 && token.allSatisfy { ("0"..."9").contains($0) } ? String(token) : nil
            }
            throw WebSocketError.protocolViolation("握手被拒（状态 \(code ?? "?")）")
        }
        let expected = acceptValue(forKey: key)
        let accepted = lines.dropFirst().contains { line in
            guard let colon = line.firstIndex(of: ":") else { return false }
            return line[..<colon].lowercased() == "sec-websocket-accept"
                && line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) == expected
        }
        guard accepted else { throw WebSocketError.protocolViolation("Sec-WebSocket-Accept 不匹配") }
        return buffer.distance(from: buffer.startIndex, to: end.upperBound)
    }
}
