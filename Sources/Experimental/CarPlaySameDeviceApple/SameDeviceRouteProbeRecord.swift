import CastLinkPorts
import Foundation

/// 同机 Wi‑Fi 路由探针的端点解析与诊断落账（纯 Swift，跨平台可测）。
///
/// 职责：把苹果侧 `WiFiRouteProbe` 返回的结果与 `SameDeviceLocalAddress.choose(among:)`（`getifaddrs`）比对，
/// 转成固定词表字段写入 `carplay.same_device.route_probe`。**绝不将任何 IPv4 原文或端口写入诊断**。
public enum SameDeviceRouteProbeRecord {
    public static let topic = "carplay.same_device.route_probe"
    /// 探针等待系统给出路由答复的时限；到点记 `timed_out`，不拖住投屏也不留悬垂连接。
    public static let defaultTimeout: TimeSpan = .seconds(2)

    /// 与 `WiFiRouteProbe.Outcome` 一一对应的跨平台结果枚举。
    public enum Outcome: Sendable, Equatable {
        case answered(localAddress: String, interface: String?)
        case unsatisfied
        case timedOut
        case failed
        case notAsked
        case cancelled
    }

    /// 严格解析 `"<IPv4>:<非零端口>"`；非 IPv4 端点（如 `"browser-receiver"`、`"bluetooth"`、IPv6、三段简写或前导零）返回 nil。
    public static func parseEndpoint(_ endpoint: String?) -> (host: String, port: UInt16)? {
        guard let endpoint, !endpoint.isEmpty else { return nil }
        guard let colon = endpoint.lastIndex(of: ":") else { return nil }
        let host = String(endpoint[..<colon])
        let portPart = endpoint[endpoint.index(after: colon)...]
        guard isStrictIPv4(host), let port = UInt16(portPart), port != 0 else { return nil }
        return (host, port)
    }

    static func isStrictIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard (1...3).contains(part.utf8.count),
                part.utf8.allSatisfy({ (48...57).contains($0) }),
                part == "0" || !part.hasPrefix("0"),
                UInt8(part) != nil
            else { return false }
        }
        return true
    }

    /// 生成 `carplay.same_device.route_probe` 诊断字段（只含固定词、网卡名与耗时毫秒，绝不含 IPv4 原文）。
    public static func fields(
        outcome: Outcome, milliseconds: Int, localAddresses: [LocalAddress]
    ) -> [DiagnosticNote.Field] {
        let picked = SameDeviceLocalAddress.choose(among: localAddresses)
        var out: [DiagnosticNote.Field] = []
        switch outcome {
        case .answered(let localAddress, let interface):
            let lanAddresses = Set(localAddresses.filter { $0.kind == .lan }.map(\.address))
            let match: String
            if let picked {
                if localAddress == picked.address {
                    match = "same"
                } else if lanAddresses.contains(localAddress) {
                    match = "other_lan"
                } else {
                    match = "different"
                }
            } else {
                match = "no_ifaddrs"
            }
            out.append(.init("outcome", "answered"))
            out.append(.init("match", match))
            out.append(.init("interface", sanitizeInterface(interface)))
        case .unsatisfied:
            out.append(.init("outcome", "unsatisfied"))
        case .timedOut:
            out.append(.init("outcome", "timed_out"))
        case .failed:
            out.append(.init("outcome", "failed"))
        case .notAsked:
            out.append(.init("outcome", "not_asked"))
        case .cancelled:
            out.append(.init("outcome", "cancelled"))
        }
        out.append(.init("pickedKind", picked?.kind.rawValue ?? "none"))
        if let picked {
            out.append(.init("pickedInterface", sanitizeInterface(picked.interfaceName)))
        }
        out.append(.init("afterMs", "\(max(0, milliseconds))"))
        return out
    }

    public static func record(
        outcome: Outcome, milliseconds: Int, localAddresses: [LocalAddress],
        to notes: (any DiagnosticNotes)?
    ) {
        notes?.record(
            DiagnosticNote(
                topic: topic,
                fields: fields(
                    outcome: outcome, milliseconds: milliseconds, localAddresses: localAddresses)))
    }

    private static func sanitizeInterface(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "unknown" }
        var out = ""
        out.reserveCapacity(min(raw.count, 16))
        for scalar in raw.unicodeScalars {
            guard out.count < 16 else { break }
            let v = scalar.value
            let ok =
                (v >= 0x61 && v <= 0x7A) || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x30 && v <= 0x39) || v == 0x5F || v == 0x2D
            if ok { out.unicodeScalars.append(scalar) }
        }
        return out.isEmpty ? "unknown" : out
    }
}
