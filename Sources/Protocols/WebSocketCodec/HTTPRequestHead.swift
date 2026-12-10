import Foundation

/// HTTP 请求头解析错误。
public enum HTTPParseError: Error, Equatable, Sendable {
    /// 请求行/头部语法非法 → 400。
    case malformed(String)
    /// 头部超过上限仍未结束 → 431。
    case tooLarge
}

/// HTTP/1.x 请求头（请求行 + 头部字段），RFC 9112 的一个够用子集。纯解析，无 I/O。
///
/// 只服务两件事：发接收页（`GET /`）与 WebSocket 升级（`GET /stream`），所以不解析请求体。
public struct HTTPRequestHead: Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        public let name: String
        public let value: String
    }

    public let method: String
    /// 原始 request-target，如 `/stream?x=1`。
    public let target: String
    /// 如 `HTTP/1.1`。
    public let version: String
    public let fields: [Field]

    /// request-target 去掉查询串的路径部分。
    public var path: String {
        target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
            ?? target
    }

    /// 取头部字段（名字大小写不敏感）；同名多值按 RFC 9110 §5.3 用逗号合并。
    public func header(_ name: String) -> String? {
        let wanted = name.lowercased()
        let values = fields.filter { $0.name.lowercased() == wanted }.map(\.value)
        return values.isEmpty ? nil : values.joined(separator: ", ")
    }

    /// 某个逗号分隔的头部里是否含指定记号（大小写不敏感），如 `Connection: keep-alive, Upgrade`。
    public func headerContainsToken(_ name: String, _ token: String) -> Bool {
        guard let value = header(name) else { return false }
        let wanted = token.lowercased()
        return value.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == wanted
        }
    }

    static let maxFields = 100

    /// 从缓冲区开头解析请求头（直到空行）。还没收全返回 nil；语法非法或超限抛 `HTTPParseError`。
    /// 返回的 `consumed` 是请求头占用的字节数，其后的字节属于后续数据（如已随握手到达的 WebSocket 帧）。
    public static func parse(_ buffer: Data, maxBytes: Int = 16 * 1024) throws -> (
        head: HTTPRequestHead, consumed: Int
    )? {
        let bytes = [UInt8](buffer.prefix(maxBytes + 4))
        guard let headEnd = endOfHead(bytes) else {
            if buffer.count > maxBytes { throw HTTPParseError.tooLarge }
            return nil
        }

        // 在字节层面按 LF 切行并去掉行尾 CR（不经 String，避免 "\r\n" 被当成一个字符簇）；
        // 每行按 ISO-8859-1 逐字节取字符（RFC 9110 §5.5），非法 UTF-8 也不影响解析。
        var lines: [String] = []
        var lineStart = 0
        for index in 0...headEnd.textEnd where index == headEnd.textEnd || bytes[index] == 0x0A {
            var lineEnd = index
            if lineEnd > lineStart, bytes[lineEnd - 1] == 0x0D { lineEnd -= 1 }
            lines.append(
                String(String.UnicodeScalarView(bytes[lineStart..<lineEnd].map { Unicode.Scalar($0) })))
            lineStart = index + 1
        }
        let requestLine = lines.removeFirst()
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw HTTPParseError.malformed("请求行应为「方法 目标 版本」") }
        let method = String(parts[0])
        let target = String(parts[1])
        let version = String(parts[2])
        guard !method.isEmpty, method.allSatisfy({ $0.isASCII && $0.isLetter && $0.isUppercase }) else {
            throw HTTPParseError.malformed("方法非法")
        }
        guard target.hasPrefix("/") || target == "*" else { throw HTTPParseError.malformed("请求目标非法") }
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            throw HTTPParseError.malformed("不支持的 HTTP 版本")
        }

        guard lines.count <= maxFields else { throw HTTPParseError.tooLarge }
        var fields: [Field] = []
        for line in lines where !line.isEmpty {
            // 行首空白是已废弃的折行（obs-fold，RFC 9112 §5.2），直接拒绝。
            guard let first = line.first, first != " ", first != "\t" else {
                throw HTTPParseError.malformed("头部折行不被支持")
            }
            guard let colon = line.firstIndex(of: ":") else {
                throw HTTPParseError.malformed("头部缺少冒号")
            }
            let name = String(line[..<colon])
            guard !name.isEmpty, !name.contains(where: { $0 == " " || $0 == "\t" }) else {
                throw HTTPParseError.malformed("头部名非法")
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            fields.append(Field(name: name, value: value))
        }
        return (
            HTTPRequestHead(method: method, target: target, version: version, fields: fields),
            headEnd.consumed
        )
    }

    /// 找请求头结尾的空行：`\r\n\r\n`，也接受裸 `\n\n`（RFC 9112 §2.2 允许接收方宽容）。
    private static func endOfHead(_ bytes: [UInt8]) -> (textEnd: Int, consumed: Int)? {
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x0A {
                if index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    return (index, index + 2)
                }
                if index + 2 < bytes.count, bytes[index + 1] == 0x0D, bytes[index + 2] == 0x0A {
                    return (index, index + 3)
                }
            }
            index += 1
        }
        return nil
    }
}

/// HTTP/1.1 响应字节的拼装。
public enum HTTPResponse {
    /// - Parameter includeBody: `HEAD` 请求时为 false——只发头部，但 `Content-Length` 仍按正文长度给。
    public static func build(
        status: Int, reason: String, headers: [(String, String)] = [], body: Data = Data(),
        includeBody: Bool = true
    ) -> Data {
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(text.utf8)
        if includeBody { out.append(body) }
        return out
    }
}
