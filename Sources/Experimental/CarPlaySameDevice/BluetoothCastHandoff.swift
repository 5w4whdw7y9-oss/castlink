import CastLinkPorts
import Foundation

/// 蓝牙发现车机后「拿凭据 → 请系统入网 → 网关/mDNS 定位车机 → 接上先起源开投」默认关闭的纯状态机骨架。
///
/// 当前不接入任何用户流程（`enabled` 默认 `false`），待确认系统允许通过 `0x4301`
/// 自动加入从未连过的新 Wi‑Fi 后，再决定是否与控制器接线。
public struct BluetoothCastHandoffConfig: Sendable, Equatable {
    /// 总开关：默认关闭，未开启前所有入口立即返回 `.disabled`。
    public var enabled: Bool
    /// 发出带车机热点凭据的 `0x4301` 后等待 `en0` 入网的上限（默认 15 秒）。
    public var wifiJoinTimeout: TimeSpan
    /// `en0` 入网后并行尝试网关直连与 mDNS 发现车机的上限（默认 10 秒）。
    public var carLocateTimeout: TimeSpan
    /// 亿连默认邀请/发现端口。
    public var easyConnInvitePort: UInt16

    public init(
        enabled: Bool = false,
        wifiJoinTimeout: TimeSpan = .seconds(15),
        carLocateTimeout: TimeSpan = .seconds(10),
        easyConnInvitePort: UInt16 = 10930
    ) {
        self.enabled = enabled
        self.wifiJoinTimeout = wifiJoinTimeout
        self.carLocateTimeout = carLocateTimeout
        self.easyConnInvitePort = easyConnInvitePort
    }
}

/// 蓝牙一键开投在各阶段退回「手动连 Wi‑Fi / 手填表单」的原因代号（只写稳定短码，绝不带明文名密）。
public enum BluetoothCastFallbackReason: String, Sendable, Equatable {
    case disabled
    case invalidCredentials = "invalid_credentials"
    case wifiJoinTimeout = "wifi_join_timeout"
    case wifiCredentialsRejected = "wifi_credentials_rejected"
    case carNotFound = "car_not_found"
    case cancelled
}

/// 车机定位方式（供结构化诊断区分网关直连快路与常规广播）。
public enum BluetoothCarLocateSource: String, Sendable, Equatable {
    case gateway
    case mdns
}

/// 蓝牙一键开投状态机快照（纯值类型，零锁、零 I/O，便于确定性单测）。
public struct BluetoothCastHandoffMachine: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        case joiningWiFi(initialIPv4: String?, sawDisconnect: Bool, startedAt: Instant)
        case locatingCar(localIPv4: String, gatewayIPv4: String?, startedAt: Instant)
        case attaching(peerID: String, via: BluetoothCarLocateSource)
        case completed
        case fallback(BluetoothCastFallbackReason)
    }

    public let config: BluetoothCastHandoffConfig
    public private(set) var phase: Phase = .idle

    public init(config: BluetoothCastHandoffConfig = BluetoothCastHandoffConfig()) {
        self.config = config
    }

    /// 收到 BLE `0x50` 凭据后启动预入网阶段。总开关关闭时直接退回 `.disabled`。
    @discardableResult
    public mutating func begin(
        ssid: String,
        password: String,
        initialWiFiIPv4: String?,
        at now: Instant
    ) -> Phase {
        guard config.enabled else {
            phase = .fallback(.disabled)
            return phase
        }
        guard (try? IAP2WiFiParameters(ssid: ssid, password: password, channel: 36)) != nil else {
            phase = .fallback(.invalidCredentials)
            return phase
        }
        phase = .joiningWiFi(
            initialIPv4: initialWiFiIPv4,
            sawDisconnect: initialWiFiIPv4 == nil,
            startedAt: now)
        return phase
    }

    /// S1 推进：观察 `en0` IPv4 变化与超时。
    ///
    /// 若起步时手机原本连在另一张 Wi‑Fi（`initialIPv4 != nil`）：
    /// - 主判据为「曾经见到 `en0` 掉空再回来（`sawDisconnect == true`）」或「控制口已接入（`controlAccepted`）」；
    /// - 仅当轮询恰巧错过瞬态 `nil` 但推导网关已变化（`derivedGatewayIPv4` 不同）时作兜底放行；
    /// - **绝不以「网段不同」当主判据**——家里路由与车机热点常同为 `192.168.43.0/24` 或 `192.168.1.0/24`，
    /// 同网段必须见过 `en0` 掉空再回才算切到车机网络，防止把旧 Wi‑Fi A 的 `.up` 误放行给 `resolvePeer`。
    @discardableResult
    public mutating func observeWiFi(currentIPv4: String?, controlAccepted: Bool = false, at now: Instant)
        -> Phase
    {
        guard case .joiningWiFi(let initial, var sawDisconnect, let startedAt) = phase else {
            return phase
        }
        if currentIPv4 == nil {
            sawDisconnect = true
        }
        let joinedTarget: Bool
        if let ip = currentIPv4, !ip.isEmpty {
            if controlAccepted || sawDisconnect || initial == nil {
                joinedTarget = true
            } else if let initial,
                let oldGateway = Self.derivedGatewayIPv4(for: initial),
                let newGateway = Self.derivedGatewayIPv4(for: ip),
                oldGateway != newGateway
            {
                joinedTarget = true
            } else {
                joinedTarget = false
            }
        } else {
            joinedTarget = false
        }
        if joinedTarget, let ip = currentIPv4 {
            phase = .locatingCar(
                localIPv4: ip,
                gatewayIPv4: Self.derivedGatewayIPv4(for: ip),
                startedAt: now)
            return phase
        }
        if now.nanos &- startedAt.nanos >= config.wifiJoinTimeout.nanos {
            phase = .fallback(.wifiJoinTimeout)
            return phase
        }
        phase = .joiningWiFi(initialIPv4: initial, sawDisconnect: sawDisconnect, startedAt: startedAt)
        return phase
    }

    /// S1 期间同机内容源明确报出 Wi‑Fi 凭证错误时立刻退回，不再等满 15 秒。
    @discardableResult
    public mutating func failWiFiCredentials() -> Phase {
        guard case .joiningWiFi = phase else { return phase }
        phase = .fallback(.wifiCredentialsRejected)
        return phase
    }

    /// S2 推进：收到网关直连或 mDNS 发现到的车机，或超过定位时限。
    @discardableResult
    public mutating func observeCarLocated(peerID: String, via source: BluetoothCarLocateSource) -> Phase {
        guard case .locatingCar = phase else { return phase }
        phase = .attaching(peerID: peerID, via: source)
        return phase
    }

    @discardableResult
    public mutating func checkCarLocateTimeout(at now: Instant) -> Phase {
        guard case .locatingCar(_, _, let startedAt) = phase else { return phase }
        if now.nanos &- startedAt.nanos >= config.carLocateTimeout.nanos {
            phase = .fallback(.carNotFound)
        }
        return phase
    }

    /// S3 完成：已把先起源交给编排器并出画（此时上层可按真实 `huid` 持久化 Wi‑Fi 凭据）。
    @discardableResult
    public mutating func markCompleted() -> Phase {
        guard case .attaching = phase else { return phase }
        phase = .completed
        return phase
    }

    @discardableResult
    public mutating func cancel() -> Phase {
        switch phase {
        case .completed, .fallback:
            return phase
        case .idle, .joiningWiFi, .locatingCar, .attaching:
            phase = .fallback(.cancelled)
            return phase
        }
    }

    /// 从私网 IPv4 推导常见安卓车机热点的默认网关地址（同 `/24` 网段 `.1`，如 `192.168.43.230` → `192.168.43.1`）。
    /// 非私网、环回或本机本身已是 `.1` 时返回 `nil`。
    public static func derivedGatewayIPv4(for localIPv4: String) -> String? {
        guard let octets = parseIPv4(localIPv4) else { return nil }
        let isPrivate =
            octets[0] == 10
            || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
        guard isPrivate, octets[3] != 1, octets[3] != 0, octets[3] != 255 else { return nil }
        return "\(octets[0]).\(octets[1]).\(octets[2]).1"
    }

    private static func parseIPv4(_ raw: String) -> [UInt8]? {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(4)
        for p in parts {
            guard let byte = UInt8(p) else { return nil }
            out.append(byte)
        }
        return out
    }
}
