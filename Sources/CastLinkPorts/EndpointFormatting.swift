import Foundation

extension TransportEndpoint {
    /// 由主机与端口拼出端点，形如 `192.168.43.1:10930`；IPv6 字面量加方括号，形如 `[fe80::1%en0]:10930`。
    public init(host: String, port: UInt16) {
        let needsBrackets = host.contains(":") && !host.hasPrefix("[")
        self.init(needsBrackets ? "[\(host)]:\(port)" : "\(host):\(port)")
    }
}
