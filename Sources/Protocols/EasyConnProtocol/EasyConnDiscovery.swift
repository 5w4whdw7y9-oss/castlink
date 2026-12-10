import CastLinkCore
import Foundation

/// 亿连车机的 mDNS 发现语义：
/// 车机把邀请端口广播成 Bonjour 服务——实例名 "EasyConn"、类型 `_EasyConn._tcp`、
/// 域 `local.`；TXT 键：`ec_name, huid, huname, flavor, channel, packagename, port`。
/// 手机侧浏览该服务即可发现真实车机并拿到邀请端口（默认 10930），
/// 代替写死的 IP/端口。实际的 mDNS 浏览是 I/O 适配器的事，这里只做纯解析。
public enum EasyConnDiscovery {
    public static let serviceName = "EasyConn"
    public static let serviceType = "_EasyConn._tcp"
    public static let domain = "local."
    public static let defaultInvitePort = 10930

    public struct HeadUnit: Equatable, Sendable {
        public let name: String?
        public let huid: String?
        public let huname: String?
        public let flavor: String?
        public let channel: String?
        public let packageName: String?
        /// 邀请端口：优先 TXT 的 `port`，否则服务端口，否则默认 10930。
        public let invitePort: Int
        /// TXT 的 `ip`：车机自己报的 IPv4 地址（真机实抓有这一项）。不是点分十进制的 IPv4 就当没有。
        /// 只作兜底：系统解析出来的地址是「这条链路上够得着的」，优先用那个。
        public let ip: String?
    }

    /// 解析 RFC 6763 TXT 线格式：`[len][key=value]` 序列。
    /// 键小写化；仅有键无 `=` 的条目值为空串；空条目跳过；越界抛错。
    public static func parseTXT(_ data: Data) throws -> [String: String] {
        var result: [String: String] = [:]
        var offset = data.startIndex
        while offset < data.endIndex {
            let length = Int(data[offset])
            offset += 1
            guard data.endIndex - offset >= length else {
                throw ProtocolError.malformed("TXT 条目越界")
            }
            let entry = data.subdata(in: offset..<(offset + length))
            offset += length
            guard !entry.isEmpty else { continue }
            guard let text = String(data: entry, encoding: .utf8) else {
                throw ProtocolError.malformed("TXT 条目非 UTF-8")
            }
            if let equals = text.firstIndex(of: "=") {
                let key = String(text[text.startIndex..<equals]).lowercased()
                guard !key.isEmpty else { continue }
                // RFC 6763：同键首见生效。
                if result[key] == nil {
                    result[key] = String(text[text.index(after: equals)...])
                }
            } else if result[text.lowercased()] == nil {
                result[text.lowercased()] = ""
            }
        }
        return result
    }

    /// 从 TXT 字典提取车机信息；`servicePort` 为 mDNS 解析出的服务端口。
    public static func headUnit(txt: [String: String], servicePort: Int?) -> HeadUnit {
        let txtPort = txt["port"].flatMap(Int.init)
        let port: Int
        if let txtPort, (1...65535).contains(txtPort) {
            port = txtPort
        } else if let servicePort, (1...65535).contains(servicePort) {
            port = servicePort
        } else {
            port = defaultInvitePort
        }
        func value(_ key: String) -> String? {
            guard let text = txt[key], !text.isEmpty else { return nil }
            return text
        }
        return HeadUnit(
            name: value("ec_name"), huid: value("huid"), huname: value("huname"),
            flavor: value("flavor"), channel: value("channel"),
            packageName: value("packagename"), invitePort: port,
            ip: value("ip").flatMap { isIPv4Literal($0) ? $0 : nil })
    }

    /// 是否点分十进制的 IPv4 字面量（四段、每段 0–255、只有数字）。
    static func isIPv4Literal(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy { $0.isASCII && $0.isNumber }
                && (Int(part) ?? 256) <= 255
        }
    }
}
