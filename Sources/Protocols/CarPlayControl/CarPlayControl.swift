import BinaryPlist
import CastLinkCore
import Foundation
import RTSPMessage

/// CarPlay 控制命令层（组合已验证的 `RTSPMessage` + `BinaryPlist`）。
/// CarPlay 控制走 RTSP：`POST /command RTSP/1.0`，正文是 `application/x-apple-binary-plist`。
/// 这里只做协议组合，不含 I/O。
public enum CarPlayControl {
    public static let binaryPlistType = "application/x-apple-binary-plist"

    public struct Command: Equatable, Sendable {
        public let uri: String
        public let cseq: Int?
        public let body: BinaryPlist.Value
    }

    /// 从一个 RTSP 请求里取出 CarPlay 命令：要求方法 `POST`、内容类型是二进制 plist，正文解析为 plist 值。
    /// 非 POST/非 bplist/正文解析失败 → 抛错。
    public static func command(from request: RTSPMessage.Request) throws -> Command {
        guard request.method == "POST" else {
            throw ProtocolError.malformed("CarPlay 命令方法非 POST")
        }
        guard let contentType = request.headers["Content-Type"],
            contentType.hasPrefix(binaryPlistType)
        else {
            throw ProtocolError.malformed("CarPlay 命令正文非二进制 plist")
        }
        let value = try BinaryPlist.parse(request.body)
        return Command(uri: request.uri, cseq: request.headers.cseq, body: value)
    }

    /// 从一段字节里增量解析一个 CarPlay 命令请求。缓冲不足返回 nil。
    public static func parse(_ data: Data) throws -> (Command, Int)? {
        guard let (request, consumed) = try RTSPMessage.parseRequest(data) else { return nil }
        return (try command(from: request), consumed)
    }

    /// 组装一个 `200 OK` 响应，正文为二进制 plist（由调用方提供已编码字节）。
    public static func okResponse(cseq: Int?, bodyPlist: Data) -> Data {
        var headers = RTSPHeaders()
        if let cseq { headers.set("CSeq", String(cseq)) }
        if !bodyPlist.isEmpty { headers.set("Content-Type", binaryPlistType) }
        return RTSPMessage.encode(
            RTSPMessage.Response(statusCode: 200, reason: "OK", headers: headers, body: bodyPlist))
    }
}
