import CastLinkCore
import Foundation

/// RTSP/1.0 报文编解码（纯函数式，无 I/O）。CarPlay/AirPlay 媒体控制用。
/// 文本协议，CRLF 行尾，头部大小写不敏感，正文长度由 `Content-Length` 决定。
/// 解析是**增量式**：缓冲不足返回 nil（需更多字节），格式非法抛 `ProtocolError`。
///
/// 起始行里的协议名 `RTSP/1.0` 和 `HTTP/1.1` 都收，两种报文的样子一样。真手机在控制通道上用哪一种没有
/// 实测过；只收一种的话，遇到另一种整条控制连接就废了，所以先都收。
/// 协议名记在报文上，应答照请求的协议名回（`Response.replying(to:)`）。
///
/// 报错的文字里不带对端发来的原文（会进诊断记录）：只说是哪一类、有几段、多长。

/// 大小写不敏感的头部集合，保留插入顺序。
public struct RTSPHeaders: Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        public let name: String
        public let value: String
        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public private(set) var fields: [Field]

    public init(_ fields: [Field] = []) { self.fields = fields }

    public init(_ pairs: [(String, String)]) {
        self.fields = pairs.map { Field(name: $0.0, value: $0.1) }
    }

    public subscript(_ name: String) -> String? {
        fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public mutating func set(_ name: String, _ value: String) {
        fields.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        fields.append(Field(name: name, value: value))
    }

    /// 追加一条头部（允许同名，保留顺序）。
    public mutating func add(_ name: String, _ value: String) {
        fields.append(Field(name: name, value: value))
    }

    /// 已经有这一条时在原来的位置上换成新值（多出来的同名条去掉），没有才追加。
    /// 编码时写长度头用它：调用方排好的头部次序不被打乱。
    mutating func setKeepingPosition(_ name: String, _ value: String) {
        guard
            let index = fields.firstIndex(where: {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            })
        else {
            fields.append(Field(name: name, value: value))
            return
        }
        let kept = fields[index].name
        var seen = false
        fields = fields.compactMap { field -> Field? in
            guard field.name.caseInsensitiveCompare(name) == .orderedSame else { return field }
            if seen { return nil }
            seen = true
            return Field(name: kept, value: value)
        }
    }

    public var contentLength: Int? { self["Content-Length"].flatMap { Int($0) } }
    public var cseq: Int? { self["CSeq"].flatMap { Int($0) } }
}

public enum RTSPMessage {
    /// 自己发起的报文默认用的协议名。
    public static let defaultVersion = "RTSP/1.0"
    /// 起始行里认的协议名。
    public static let acceptedVersions: Set<String> = ["RTSP/1.0", "HTTP/1.1"]
    static let crlf = "\r\n"
    static let maxHeader = 64 * 1024
    static let maxBody = 16 * 1024 * 1024

    public struct Request: Equatable, Sendable {
        public let method: String
        public let uri: String
        public var headers: RTSPHeaders
        public let body: Data
        /// 起始行里的协议名（`RTSP/1.0` 或 `HTTP/1.1`）。
        public let version: String
        public init(
            method: String, uri: String, headers: RTSPHeaders = RTSPHeaders(), body: Data = Data(),
            version: String = RTSPMessage.defaultVersion
        ) {
            self.method = method
            self.uri = uri
            self.headers = headers
            self.body = body
            self.version = version
        }
    }

    public struct Response: Equatable, Sendable {
        public let statusCode: Int
        public let reason: String
        public var headers: RTSPHeaders
        public let body: Data
        /// 起始行里的协议名。回请求时用请求的那一个（`replying(to:)`）。
        public var version: String
        public init(
            statusCode: Int, reason: String, headers: RTSPHeaders = RTSPHeaders(), body: Data = Data(),
            version: String = RTSPMessage.defaultVersion
        ) {
            self.statusCode = statusCode
            self.reason = reason
            self.headers = headers
            self.body = body
            self.version = version
        }

        /// 同一条应答，起始行换成这条请求用的协议名。
        public func replying(to request: Request) -> Response {
            var copy = self
            copy.version = request.version
            return copy
        }
    }

    // MARK: - 编码

    public static func encode(_ request: Request) -> Data {
        encode(
            startLine: "\(request.method) \(request.uri) \(request.version)", headers: request.headers,
            body: request.body, alwaysLength: false)
    }

    /// 应答总带 `Content-Length`，空体写 0：对端不用猜这条应答有没有正文。
    public static func encode(_ response: Response) -> Data {
        encode(
            startLine: "\(response.version) \(response.statusCode) \(response.reason)",
            headers: response.headers, body: response.body, alwaysLength: true)
    }

    private static func encode(startLine: String, headers: RTSPHeaders, body: Data, alwaysLength: Bool)
        -> Data
    {
        var head = startLine + crlf
        var merged = headers
        if alwaysLength || body.count > 0 || merged.contentLength != nil {
            merged.setKeepingPosition("Content-Length", String(body.count))
        }
        for field in merged.fields { head += "\(field.name): \(field.value)\(crlf)" }
        head += crlf
        var out = Data(head.utf8)
        out.append(body)
        return out
    }

    // MARK: - 解码（增量）

    /// 解析一个请求。缓冲不足返回 nil；非法抛错。返回报文与已消费字节数。
    public static func parseRequest(_ data: Data) throws -> (Request, Int)? {
        guard let parsed = try splitHeadAndBody(data) else { return nil }
        let parts = parsed.startLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count >= 3, let version = parts.last.map(String.init),
            acceptedVersions.contains(version)
        else {
            throw ProtocolError.malformed(
                "RTSP 请求行非法（\(parts.count) 段，末段 \(parts.last?.utf8.count ?? 0) 字节）")
        }
        let method = String(parts[0])
        let uri = parts[1...(parts.count - 2)].joined(separator: " ")
        guard !method.isEmpty, !uri.isEmpty else {
            throw ProtocolError.malformed("RTSP 请求行缺字段")
        }
        return (
            Request(
                method: method, uri: uri, headers: parsed.headers, body: parsed.body, version: version),
            parsed.consumed
        )
    }

    /// 解析一个响应。缓冲不足返回 nil；非法抛错。
    public static func parseResponse(_ data: Data) throws -> (Response, Int)? {
        guard let parsed = try splitHeadAndBody(data) else { return nil }
        let parts = parsed.startLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, acceptedVersions.contains(String(parts[0])), let code = Int(parts[1])
        else {
            throw ProtocolError.malformed(
                "RTSP 状态行非法（\(parts.count) 段，首段 \(parts.first?.utf8.count ?? 0) 字节）")
        }
        let reason = parts.count >= 3 ? String(parts[2]) : ""
        return (
            Response(
                statusCode: code, reason: reason, headers: parsed.headers, body: parsed.body,
                version: String(parts[0])),
            parsed.consumed
        )
    }

    // MARK: - 私有

    private struct Parsed {
        let startLine: String
        let headers: RTSPHeaders
        let body: Data
        let consumed: Int
    }

    private static func splitHeadAndBody(_ data: Data) throws -> Parsed? {
        let terminator = Data("\r\n\r\n".utf8)
        guard let range = data.firstRange(of: terminator) else {
            if data.count > maxHeader { throw ProtocolError.limitExceeded("RTSP 头部") }
            return nil  // 头部未完整
        }
        let headEnd = range.lowerBound
        guard headEnd - data.startIndex <= maxHeader else {
            throw ProtocolError.limitExceeded("RTSP 头部")
        }
        guard let headText = String(data: data[data.startIndex..<headEnd], encoding: .utf8) else {
            throw ProtocolError.malformed("RTSP 头部非 UTF-8")
        }
        var lines = headText.components(separatedBy: "\r\n")
        // 行与行之间只认回车换行连着的那一种。一行里面单独出现的回车或者换行不收：头部的值会被原样带回
        // 应答里（`CSeq`），留着它，对面就能往我们的应答里塞进一行自己写的头。
        guard !lines.contains(where: { $0.unicodeScalars.contains { $0 == "\r" || $0 == "\n" } }) else {
            throw ProtocolError.malformed("RTSP 头部里有单独的回车或换行")
        }
        guard let startLine = lines.first, !startLine.isEmpty else {
            throw ProtocolError.malformed("RTSP 缺起始行")
        }
        lines.removeFirst()
        var headers = RTSPHeaders()
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else {
                throw ProtocolError.malformed("RTSP 头部行非法（没有冒号，\(line.utf8.count) 字节）")
            }
            let name = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { throw ProtocolError.malformed("RTSP 头部名为空") }
            headers.add(name, value)
        }
        let bodyStart = range.upperBound
        let bodyLen: Int
        if let rawLength = headers["Content-Length"] {
            guard let parsedLen = Int(rawLength) else {
                throw ProtocolError.malformed("RTSP Content-Length 非法")
            }
            bodyLen = parsedLen
        } else {
            bodyLen = 0
        }
        guard bodyLen >= 0, bodyLen <= maxBody else { throw ProtocolError.limitExceeded("RTSP 正文") }
        let available = data.endIndex - bodyStart
        guard available >= bodyLen else { return nil }  // 正文未收全
        let body = Data(data[bodyStart..<bodyStart + bodyLen])
        return Parsed(
            startLine: startLine, headers: headers, body: body,
            consumed: (bodyStart - data.startIndex) + bodyLen)
    }
}
