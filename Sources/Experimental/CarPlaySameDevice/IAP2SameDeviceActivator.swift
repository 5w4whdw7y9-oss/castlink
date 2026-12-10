import CarPlayCrypto
import CastLinkCore
import CastLinkPorts
import Foundation

/// 记住上一次手机实际连入车载界面时所报 Wi‑Fi 网络的 SHA-256 摘要，以及各 Wi‑Fi 网络上次连成时的 IPv4 `/24` 网段
/// （跨进程持久化，绝不存明文 SSID 或密码）。
public struct CarPlayLastReportedWiFiStore: Sendable {
    public static let defaultKey = "carplay.last_reported_wifi_digest"
    public static let defaultSubnetsKey = "carplay.wifi_ssid_subnets"

    private let store: any KeyValueStore
    private let key: String
    private let subnetsKey: String

    public init(
        store: any KeyValueStore,
        key: String = Self.defaultKey,
        subnetsKey: String = Self.defaultSubnetsKey
    ) {
        self.store = store
        self.key = key
        self.subnetsKey = subnetsKey
    }

    public func lastDigest() -> String? {
        guard let data = store.data(forKey: key),
            let text = String(data: data, encoding: .utf8),
            !text.isEmpty
        else { return nil }
        return text
    }

    public func remember(ssid: String) {
        let digest = Self.digest(for: ssid)
        store.set(Data(digest.utf8), forKey: key)
    }

    public func matches(ssid: String) -> Bool {
        lastDigest() == Self.digest(for: ssid)
    }

    /// 该 Wi‑Fi 名上一次连成 CarPlay 时手机所处的 IPv4 `/24` 前缀（如 `"192.168.43"`）；未记过为 `nil`。
    public func rememberedSubnet(for ssid: String) -> String? {
        guard !ssid.isEmpty else { return nil }
        return loadSubnets()[Self.digest(for: ssid)]
    }

    /// 记录或更新该 Wi‑Fi 名连成时手机所处的 IPv4 `/24` 前缀（自动规范化，拒收非 IPv4 / 回环 / 链路本地地址）。
    public func rememberSubnet(_ subnetOrAddress: String, for ssid: String) {
        guard !ssid.isEmpty, let prefix = Self.normalizedSubnetPrefix(subnetOrAddress) else { return }
        var map = loadSubnets()
        let keyDigest = Self.digest(for: ssid)
        guard map[keyDigest] != prefix else { return }
        map[keyDigest] = prefix
        saveSubnets(map)
    }

    /// 用户重新保存热点配置时清掉该 SSID 的旧网段记忆，避免同一热点日后更换网段导致误拦。
    public func forgetSubnet(for ssid: String) {
        guard !ssid.isEmpty else { return }
        var map = loadSubnets()
        let keyDigest = Self.digest(for: ssid)
        guard map.removeValue(forKey: keyDigest) != nil else { return }
        saveSubnets(map)
    }

    /// 从 IPv4 地址（如 `"192.168.43.65"`）提取 `/24` 前缀（`"192.168.43"`）；排除 `127.*`、`0.*` 与 `169.254.*`。
    public static func ipv4SubnetPrefix(of address: String) -> String? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, let value = UInt8(part) else { return nil }
            octets.append(value)
        }
        guard octets[0] != 0, octets[0] != 127, !(octets[0] == 169 && octets[1] == 254) else {
            return nil
        }
        return "\(octets[0]).\(octets[1]).\(octets[2])"
    }

    private static func normalizedSubnetPrefix(_ text: String) -> String? {
        if let full = ipv4SubnetPrefix(of: text) { return full }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        return ipv4SubnetPrefix(of: text + ".1")
    }

    private func loadSubnets() -> [String: String] {
        guard let data = store.data(forKey: subnetsKey),
            let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return decoded
    }

    private func saveSubnets(_ map: [String: String]) {
        if map.isEmpty {
            store.set(nil, forKey: subnetsKey)
        } else if let encoded = try? JSONEncoder().encode(map) {
            store.set(encoded, forKey: subnetsKey)
        }
    }

    public static func digest(for ssid: String) -> String {
        CarPlayCrypto.sha256(Data(ssid.utf8)).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }
}

/// 基于 `IAP2AccessorySession` 的真实协议同机激活器（除 CoreAccessories ObjC 桥之外的全部逻辑）。
///
/// - 全部超时与重试（SYN 0.1 s、`0x4301` 3/6/9 s 重发、启动 20 s、控制回连 45 s）经注入的
/// `TimeSource` 调度，支持瞬时取消与 `VirtualClock` 毫秒级确定性全覆盖；
/// - 全部诊断字段均只写稳定原因代号（零自由文本 `"\(error)"`、零敏感字节）。
public final class IAP2SameDeviceActivator: SameDeviceActivator, Sendable {
    /// `carplay.iap2.session_requested` 里报出去的回连地址类别（不记地址原文，仅记类别）。
    public enum LocalAddressKind: String, Sendable, Equatable {
        case loopback
        case lan
        case hotspot
        case override

        public static func inferred(from address: String) -> LocalAddressKind {
            if address == "127.0.0.1" || address == "::1" { return .loopback }
            if address == "172.20.10.1" { return .hotspot }
            return .lan
        }
    }

    /// 协议稳态时序参数（可集中注入重校）。
    public struct Timings: Sendable, Equatable {
        public var synDelay: TimeSpan
        public var sessionStartTimeout: TimeSpan
        public var controlConnectTimeout: TimeSpan
        /// 发出 `0x4301` 后若控制口仍未连上，按此时刻表重发 `0x4301`（默认 3 / 6 / 9 秒）。
        public var startSessionRetryDelays: [TimeSpan]
        /// 发出带 Wi‑Fi 组的 `0x4301` 后若超过此时长仍无控制连接接入，自动执行一次「占位名断开 → 真名重连」，
        /// 让手机系统重新关联一次 Wi‑Fi、把这个网络重新认成车载网络；`nil` 表示关闭。
        public var reassociateAfter: TimeSpan?
        /// 报给系统的 Wi‑Fi 网络与上一次成功连入时不同（或首次记录为空）时的短等待窗口（默认 1.5 s）：
        /// 不短于 `wifiMismatchWindow`（默认 1.5 s），保证填错名称时系统即便在 600–1500 ms 才踢掉 `en0` 也能先判成
        /// `wifiNameMismatch`，不会抢跑重关联误报密码不对；同时仍省去常规 2.5 s 末尾 1 s 空等；`nil` 退回 `reassociateAfter`。
        public var reassociateAfterOnNetworkChange: TimeSpan?
        /// 先报 `isReconnectingWiFi = true` 后等待此时长再发占位名称，让编排器趁 Wi‑Fi 尚在时正常收场外部
        /// 接收端会话（如亿连车机立即放手旧会话，避免 10 秒超时）；默认 200 ms。
        public var reassociatePreDisassociateDelay: TimeSpan
        /// 自动重关联步 A 发出占位名后，等待 `en0` 断开的最大时长（实测约 0.25 s，默认上限 1.0 s）。
        public var reassociateWaitTimeout: TimeSpan
        /// 轮询 `currentWiFiAddress` 检测断开的步长。
        public var reassociatePollInterval: TimeSpan
        /// 自动重关联步 B 发出后，若仍未收到控制连接，最长保持 `isReconnectingWiFi == true` 的时长（默认 5 秒，
        /// 超过后复位为 false、保留 `hasReconnectedWiFi == true`，让 15 秒手动关开兜底提示正常出现）。
        public var reassociateSettleTimeout: TimeSpan
        /// 发出带 Wi‑Fi 凭据的 `0x4301`（发前原本连着 Wi‑Fi）后、进入自动重关联之前，观察本机 `en0`
        /// 是否突然掉空的窗口（实车上见到过名称填错时约 0.32 s 掉空；默认 1.5 s）；`nil` 关闭早判。
        public var wifiMismatchWindow: TimeSpan?
        /// 在 `wifiMismatchWindow` 内观察到 `en0` 掉空后，保持 `isReconnectingWiFi = true` 复核仍为空且未接控制口的
        /// 宽限时长（默认 8 s：稳超合法 A→B 换网实测 2–5 s，远短于系统约 37–40 s 的回退，且全程压住
        /// `waitingForLink` 不闪「等待网络连接」）。
        public var wifiMismatchConfirmDelay: TimeSpan
        /// 自动重关联步 B 发出后（或起投未连 Wi‑Fi 但带 `wifi` 发 `0x4301` 后），等待系统连回并接入控制口
        /// 的时限（默认 15 s；实车上见到过密码空时 `en0` 一直不回，所以不等 45 s 当场判停）；`nil` 关闭早判。
        public var reassociateRejoinTimeout: TimeSpan?
        /// 控制连接早断后的去抖等待（避免抢手机正常的 `conn=1` 探口后紧跟的 `conn=2`，默认 1 秒）。
        public var controlLostDebounce: TimeSpan
        /// 每通会话控制连接早断或连续出画后断开最多恢复重发的轮数（默认 3 轮，防反复闪断喂爆 `wifid` 限频）。
        public var maxControlLostResumes: Int
        /// 出画后控制连接全断、补发 `0x4301` 等待手机回连的时限（默认 30 秒，超时干净结束源会话）。
        public var controlReconnectTimeout: TimeSpan
        /// 出画后控制口全断重请期间，若本机 `en0` 已在线且稳定保持此时长仍无控制连接接入，允许再走一次
        /// 自动重关联刷新 `IsCarPlay: Y`（默认 4 秒，位于 3 秒首轮重发之后、避开正常秒回；`nil` 关闭）。
        public var reconnectReassociateDelay: TimeSpan?
        /// 两次出画后重请自动重关联之间的最短间隔（默认 60 秒，防频繁闪断触发 `wifid` 限频）。
        public var reconnectReassociateCooldown: TimeSpan
        /// 单次会话内出画后重请阶段最多允许执行的自动重关联次数（默认 3 次）。
        public var maxReconnectReassociates: Int
        /// 开投时手机 `en0` 是否原本就在目标车机热点子网上：
        /// 为 true 时主动断开 Wi‑Fi 重连若等满 `reassociateRejoinTimeout` 仍未回网且密码非空，
        /// 报 `wifi_rejoin_timeout_on_car_wifi`（与密码错分开，不误导用户改密码）。
        public var wasOnReceiversWiFi: Bool
        /// 本次投屏是否由蓝牙一键先连车机热点发起（`joinsWiFiFirst`）：
        /// 为 true 时允许从当前 Wi‑Fi 切到车机热点（豁免网段护栏），且在 `en0 == nil` 期间照常按 3/6/9/14/20 s 重发。
        public var joinsWiFiFirst: Bool
        /// 浏览器模式手动开投：允许配置的 Wi‑Fi 与手机当前网络不一致（或当前无 Wi‑Fi），
        /// 不拦截 `wifi_subnet_mismatch` / `wifi_name_mismatch`，改为让系统切网并最多等 `wifiSwitchTimeout`（30 s）。
        /// 自动连接（`by=auto`）及车机模式为 false，行为不变。
        public var allowsWiFiSwitch: Bool
        /// `allowsWiFiSwitch` 为真时等待系统切至目标 Wi‑Fi 并回连控制口的上限（默认 30 秒）。
        public var wifiSwitchTimeout: TimeSpan

        public init(
            synDelay: TimeSpan = .milliseconds(100),
            sessionStartTimeout: TimeSpan = .seconds(20),
            controlConnectTimeout: TimeSpan = .seconds(45),
            startSessionRetryDelays: [TimeSpan] = [.seconds(3), .seconds(6), .seconds(9)],
            reassociateAfter: TimeSpan? = nil,
            reassociateAfterOnNetworkChange: TimeSpan? = .milliseconds(1500),
            reassociatePreDisassociateDelay: TimeSpan = .milliseconds(200),
            reassociateWaitTimeout: TimeSpan = .seconds(1),
            reassociatePollInterval: TimeSpan = .milliseconds(100),
            reassociateSettleTimeout: TimeSpan = .seconds(5),
            joinsWiFiFirst: Bool = false,
            allowsWiFiSwitch: Bool = false,
            wifiSwitchTimeout: TimeSpan = .seconds(30),
            wifiMismatchWindow: TimeSpan? = .milliseconds(1500),
            wifiMismatchConfirmDelay: TimeSpan = .seconds(8),
            reassociateRejoinTimeout: TimeSpan? = .seconds(15),
            controlLostDebounce: TimeSpan = .seconds(1),
            maxControlLostResumes: Int = 3,
            controlReconnectTimeout: TimeSpan = .seconds(30),
            reconnectReassociateDelay: TimeSpan? = .seconds(4),
            reconnectReassociateCooldown: TimeSpan = .seconds(60),
            maxReconnectReassociates: Int = 3,
            wasOnReceiversWiFi: Bool = false
        ) {
            self.synDelay = synDelay
            self.sessionStartTimeout = sessionStartTimeout
            self.controlConnectTimeout = controlConnectTimeout
            self.startSessionRetryDelays = startSessionRetryDelays
            self.reassociateAfter = reassociateAfter
            self.reassociateAfterOnNetworkChange = reassociateAfterOnNetworkChange
            self.reassociatePreDisassociateDelay = reassociatePreDisassociateDelay
            self.reassociateWaitTimeout = reassociateWaitTimeout
            self.reassociatePollInterval = reassociatePollInterval
            self.reassociateSettleTimeout = reassociateSettleTimeout
            self.wifiMismatchWindow = wifiMismatchWindow
            self.wifiMismatchConfirmDelay = wifiMismatchConfirmDelay
            self.reassociateRejoinTimeout = reassociateRejoinTimeout
            self.controlLostDebounce = controlLostDebounce
            self.maxControlLostResumes = maxControlLostResumes
            self.controlReconnectTimeout = controlReconnectTimeout
            self.reconnectReassociateDelay = reconnectReassociateDelay
            self.reconnectReassociateCooldown = reconnectReassociateCooldown
            self.maxReconnectReassociates = maxReconnectReassociates
            self.wasOnReceiversWiFi = wasOnReceiversWiFi
            self.joinsWiFiFirst = joinsWiFiFirst
            self.allowsWiFiSwitch = allowsWiFiSwitch
            self.wifiSwitchTimeout = wifiSwitchTimeout
        }

        /// 真机同机源的默认时序：
        /// - 普通非车机子网（如家网连浏览器）：沿用 1.5 s 换网快重关联 / 2.5 s 常规重关联、8.5 s 错名与 15 s 重连早判；
        /// - 浏览器模式手动开投（`allowsWiFiSwitch == true`）：同网与现在一致；配的 Wi‑Fi 与当前不同或当前无 Wi‑Fi 时，
        /// 不拦截换网、按 3/6/9/14/20 s 重发并最多等 30 s；
        /// - 手机当前 `en0` 已在目标车机子网（`receiverIsOnCurrentWiFi == true`）：
        /// 实测能自连的通常在 0.04–0.11 s 内进来、卡在 `IsCarPlay: N` 的不踢不进来，而踢后车机热点可能要
        /// 37.8 s 才回网。因此关掉 `reassociateAfterOnNetworkChange`（不做开投前 `cast.sink.prehold` 与 1.5 s 抢踢），
        /// 等 2.5 s 仍无控制连接再踢；踢后把 `reassociateRejoinTimeout` 放到 55 s、`controlConnectTimeout` 放到 65 s，
        /// 绝不赶在 Wi‑Fi 回来之前判失败；到点仍未回网且密码非空时归 `wifiRejoinTimedOut`（与密码错分开）；
        /// - 蓝牙一键开投（`joinsWiFiFirst == true`）：关掉 1.5 s 抢踢与两条早判，8 s 后再退回重关联，
        /// `0x4301` 重发点拉长到 3/6/9/14/20 s。
        public static func forSameDevice(
            autoReassociate: Bool, joinsWiFiFirst: Bool, receiverIsOnCurrentWiFi: Bool = false,
            allowsWiFiSwitch: Bool = false
        ) -> Timings {
            let reassociateAfter: TimeSpan? = autoReassociate ? .milliseconds(2500) : nil
            let patientReassociateAfter: TimeSpan? = autoReassociate ? .seconds(8) : nil
            if !joinsWiFiFirst, receiverIsOnCurrentWiFi {
                return Timings(
                    controlConnectTimeout: .seconds(65),
                    reassociateAfter: reassociateAfter,
                    reassociateAfterOnNetworkChange: nil,
                    reassociateRejoinTimeout: .seconds(55),
                    wasOnReceiversWiFi: true)
            }
            if !joinsWiFiFirst, allowsWiFiSwitch {
                return Timings(
                    startSessionRetryDelays: [
                        .seconds(3), .seconds(6), .seconds(9), .seconds(14), .seconds(20),
                    ],
                    reassociateAfter: reassociateAfter,
                    allowsWiFiSwitch: true,
                    wifiSwitchTimeout: .seconds(30))
            }
            guard joinsWiFiFirst else {
                return Timings(reassociateAfter: reassociateAfter)
            }
            return Timings(
                startSessionRetryDelays: [.seconds(3), .seconds(6), .seconds(9), .seconds(14), .seconds(20)],
                reassociateAfter: patientReassociateAfter,
                reassociateAfterOnNetworkChange: nil,
                joinsWiFiFirst: true,
                wifiMismatchWindow: nil,
                reassociateRejoinTimeout: nil)
        }
    }

    /// Wi-Fi 配件传输类型（同机无线 CarPlay = 2）。
    public static let wifiTransportType: UInt8 = 2

    private let transport: any IAP2ByteTransport
    private let transportType: UInt8
    private let signer: any CarPlayAuthSigner
    private let localAddress: String
    private let localAddressKind: LocalAddressKind
    private let wifi: IAP2WiFiParameters?
    private let clock: any TimeSource
    private let timings: Timings
    private let currentWiFiAddress: (@Sendable () -> String?)?
    private let currentLocalAddress: (@Sendable () -> String?)?
    private let lastReportedWiFi: CarPlayLastReportedWiFiStore?
    private let notes: (any DiagnosticNotes)?

    public init(
        transport: any IAP2ByteTransport,
        transportType: UInt8 = IAP2SameDeviceActivator.wifiTransportType,
        signer: any CarPlayAuthSigner,
        localAddress: String,
        localAddressKind: LocalAddressKind? = nil,
        wifi: IAP2WiFiParameters? = nil,
        clock: any TimeSource,
        timings: Timings = Timings(),
        currentWiFiAddress: (@Sendable () -> String?)? = nil,
        currentLocalAddress: (@Sendable () -> String?)? = nil,
        lastReportedWiFi: CarPlayLastReportedWiFiStore? = nil,
        notes: (any DiagnosticNotes)? = nil
    ) {
        self.transport = transport
        self.transportType = transportType
        self.signer = signer
        self.localAddress = localAddress
        self.localAddressKind = localAddressKind ?? LocalAddressKind.inferred(from: localAddress)
        self.wifi = wifi
        self.clock = clock
        self.timings = timings
        self.currentWiFiAddress = currentWiFiAddress
        self.currentLocalAddress = currentLocalAddress
        self.lastReportedWiFi = lastReportedWiFi
        self.notes = notes
    }

    /// 检查网段护栏：
    /// 1. 非蓝牙先连网（`!timings.joinsWiFiFirst`）；
    /// 2. 接收端不在手机此刻 `en0` 同一网段（`!timings.wasOnReceiversWiFi`：安卓车机热点换 DHCP 段后，
    /// 手机连着车机热点且车机就在该网段上被发现，不得误拦，连成后由 `notifyControlAccepted` 更新网段；
    /// 浏览器等无网段地址的接收端仍照旧拦截）；
    /// 3. 本次要报的 Wi‑Fi 名此前记过连成时的 IPv4 `/24` 网段；
    /// 4. 手机此刻在 Wi‑Fi 上，且当前 IPv4 `/24` 网段与记着的明确不同。
    /// 任一不成立返回 `nil`（照旧发送 `0x4301`）。
    private func mismatchedWiFiSubnets(for wifi: IAP2WiFiParameters?) -> (
        current: String, remembered: String
    )? {
        guard !timings.joinsWiFiFirst,
            !timings.wasOnReceiversWiFi,
            let wifi,
            let remembered = lastReportedWiFi?.rememberedSubnet(for: wifi.ssid),
            let currentAddress = currentWiFiAddress?(),
            let current = CarPlayLastReportedWiFiStore.ipv4SubnetPrefix(of: currentAddress),
            current != remembered
        else { return nil }
        return (current, remembered)
    }

    public var expectsWiFiReassociateAtStart: Bool {
        guard let wifi, !wifi.ssid.isEmpty,
            mismatchedWiFiSubnets(for: wifi) == nil,
            timings.reassociateAfter != nil,
            timings.reassociateAfterOnNetworkChange != nil,
            let lastReportedWiFi,
            !lastReportedWiFi.matches(ssid: wifi.ssid)
        else { return false }
        if let currentWiFiAddress, currentWiFiAddress() == nil { return false }
        return true
    }

    public func activate(request: SameDeviceActivationRequest) async throws
        -> any SameDeviceActivationHandle
    {
        try await activateIAP2(request: request)
    }

    /// 返回具体 `IAP2ActivationHandle`，方便上层在收到控制 TCP 连接时调用 `notifyControlConnected`。
    public func activateIAP2(request: SameDeviceActivationRequest) async throws -> IAP2ActivationHandle {
        let effectiveWiFi = (request.usesPersonalHotspot && !request.sendsWiFiInHotspot) ? nil : wifi
        let initialWiFiSwitchTrigger: String?
        if let mismatch = mismatchedWiFiSubnets(for: effectiveWiFi) {
            if !timings.allowsWiFiSwitch {
                notes?.note(
                    "carplay.iap2.wifi_subnet_mismatch",
                    [
                        "current": "\(mismatch.current).0/24",
                        "remembered": "\(mismatch.remembered).0/24",
                    ])
                return IAP2ActivationHandle.immediatelyEnded(
                    reason: "wifi_subnet_mismatch", ending: .wifiNameMismatch)
            }
            initialWiFiSwitchTrigger = "subnet_mismatch"
        } else if timings.allowsWiFiSwitch, effectiveWiFi != nil,
            let currentWiFiAddress, currentWiFiAddress() == nil
        {
            initialWiFiSwitchTrigger = "no_wifi"
        } else {
            initialWiFiSwitchTrigger = nil
        }
        let preHoldWiFi =
            initialWiFiSwitchTrigger == nil && effectiveWiFi != nil && expectsWiFiReassociateAtStart
        let params = IAP2AccessorySession.Parameters(
            accessoryName: request.deviceName,
            deviceID: request.deviceID,
            localAddress: localAddress,
            controlPort: request.controlPort,
            wifi: effectiveWiFi)

        let incoming: AsyncStream<Data>
        do {
            incoming = try await transport.start(
                identifier: request.deviceID, transportType: transportType)
            notes?.note(
                "carplay.iap2.endpoint_published",
                ["transportType": "\(transportType)"])
        } catch {
            let code = CarPlayDiagnosticCode.classify(error)
            notes?.note("carplay.iap2.transport_start_failed", ["code": code])
            throw CarPlaySameDeviceError.activationFailed(code)
        }

        let handle = IAP2ActivationHandle(
            parameters: params,
            localAddressKind: localAddressKind,
            usesPersonalHotspot: request.usesPersonalHotspot || localAddressKind == .hotspot,
            preHoldWiFi: preHoldWiFi,
            initialWiFiSwitchTrigger: initialWiFiSwitchTrigger,
            transport: transport,
            signer: signer,
            clock: clock,
            timings: timings,
            currentWiFiAddress: currentWiFiAddress,
            currentLocalAddress: currentLocalAddress,
            lastReportedWiFi: lastReportedWiFi,
            notes: notes)
        await handle.start(incoming: incoming)
        return handle
    }

    /// `carplay.iap2.session_requested` 的 `network=` 字段值：
    /// 调试版与发布版统一写 8 位 SHA-256 短摘要（`sha256:<8位小写十六进制>`），可判同网/换网且绝不落明文 SSID。
    public static func diagnosticNetworkValue(for ssid: String) -> String {
        networkDigest(ssid)
    }

    public static func networkDigest(_ ssid: String) -> String {
        let hash = CarPlayCrypto.sha256(Data(ssid.utf8))
        let hex = hash.prefix(4).map { byte in
            let text = String(byte, radix: 16)
            return text.count == 1 ? "0" + text : text
        }.joined()
        return "sha256:" + hex
    }
}

/// 一次运行中的同机 iAP2 激活句柄。
public final class IAP2ActivationHandle: SameDeviceActivationHandle, Sendable {
    public let events: AsyncStream<SameDeviceActivatorEvent>
    private let runner: Runner?
    private let endingBox = EndingBox()

    init(
        parameters: IAP2AccessorySession.Parameters,
        localAddressKind: IAP2SameDeviceActivator.LocalAddressKind = .lan,
        usesPersonalHotspot: Bool = false,
        preHoldWiFi: Bool = false,
        initialWiFiSwitchTrigger: String? = nil,
        transport: any IAP2ByteTransport,
        signer: any CarPlayAuthSigner,
        clock: any TimeSource,
        timings: IAP2SameDeviceActivator.Timings,
        currentWiFiAddress: (@Sendable () -> String?)? = nil,
        currentLocalAddress: (@Sendable () -> String?)? = nil,
        lastReportedWiFi: CarPlayLastReportedWiFiStore? = nil,
        notes: (any DiagnosticNotes)?
    ) {
        let (stream, continuation) = AsyncStream<SameDeviceActivatorEvent>.makeStream()
        self.events = stream
        self.runner = Runner(
            parameters: parameters,
            localAddressKind: localAddressKind,
            usesPersonalHotspot: usesPersonalHotspot,
            preHoldWiFi: preHoldWiFi,
            initialWiFiSwitchTrigger: initialWiFiSwitchTrigger,
            transport: transport,
            signer: signer,
            clock: clock,
            timings: timings,
            currentWiFiAddress: currentWiFiAddress,
            currentLocalAddress: currentLocalAddress,
            lastReportedWiFi: lastReportedWiFi,
            notes: notes,
            continuation: continuation,
            endingBox: endingBox)
    }

    private init(immediateReason: String, ending: ContentSourceEnding?) {
        let (stream, continuation) = AsyncStream<SameDeviceActivatorEvent>.makeStream()
        self.events = stream
        self.runner = nil
        endingBox.set(ending)
        continuation.yield(.ended(reason: immediateReason))
        continuation.finish()
    }

    static func immediatelyEnded(reason: String, ending: ContentSourceEnding?) -> IAP2ActivationHandle {
        IAP2ActivationHandle(immediateReason: reason, ending: ending)
    }

    /// 供内容源在没出画面就结束时同步读取已归类的原因，不阻塞、不挂起。
    public var endingBeforeFirstPicture: ContentSourceEnding? {
        endingBox.value
    }

    /// 订阅激活器状态变化（`SourceActivity`），同步推送当前非空闲态及后续每次变化。
    /// - Parameter deliverIdle: 为 true 时即便当前为 `.idle` 也同步回调一次，供外层将预置的 `isReconnectingWiFi=true` 与句柄真实初值对齐。
    public func observeActivity(
        deliverIdle: Bool = false, _ onChange: (@Sendable (SourceActivity) -> Void)?
    ) async {
        if let runner {
            await runner.observeActivity(deliverIdle: deliverIdle, onChange)
        } else if deliverIdle {
            onChange?(.idle)
        }
    }

    func start(incoming: AsyncStream<Data>) async {
        await runner?.start(incoming: incoming)
    }

    /// 当本机 AirPlay RTSP 控制口已接入 TCP 连接（尚未完成配对/验证）时通知句柄：
    /// 立即停止 `0x4301` 3/6/9 秒重发，但保留 45 秒控制连接超时直至 `notifyControlConnected`。
    public func notifyControlAccepted() async {
        await runner?.notifyControlAccepted()
    }

    /// 接入过的控制连接在出画前断开且控制口已无活跃连接时通知句柄：
    /// 经 1 秒去抖后复核 `stillGone`，若仍无控制连接且未超恢复轮次上限，则立刻补发 `0x4301` 并恢复 3/6/9 s 重发。
    /// 45 秒总超时与「曾经来连过」的归因保持不变。
    public func notifyControlLost(stillGone: @escaping @Sendable () -> Bool = { true }) async {
        await runner?.notifyControlLost(stillGone: stillGone)
    }

    /// 当本机 AirPlay RTSP 控制口已完成鉴权/起流时通知句柄，取消 45 秒控制连接超时与 `0x4301` 重发。
    public func notifyControlConnected() async {
        await runner?.notifyControlConnected()
    }

    public func deactivate() async {
        await runner?.deactivate()
    }

    /// 供测试和诊断查询当前状态机阶段。
    public var currentPhase: IAP2AccessorySession.Phase {
        get async { await runner?.phase() ?? .idle }
    }
}

extension IAP2ActivationHandle {
    private final class EndingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: ContentSourceEnding?

        var value: ContentSourceEnding? { lock.withLock { stored } }
        func set(_ newValue: ContentSourceEnding?) { lock.withLock { stored = newValue } }
    }

    private actor Runner {
        private var session: IAP2AccessorySession
        private let localAddressKind: IAP2SameDeviceActivator.LocalAddressKind
        private let usesPersonalHotspot: Bool
        private let wifi: IAP2WiFiParameters?
        private let transport: any IAP2ByteTransport
        private let signer: any CarPlayAuthSigner
        private let clock: any TimeSource
        private let timings: IAP2SameDeviceActivator.Timings
        private let currentWiFiAddress: (@Sendable () -> String?)?
        private let currentLocalAddress: (@Sendable () -> String?)?
        private let lastReportedWiFi: CarPlayLastReportedWiFiStore?
        private let notes: (any DiagnosticNotes)?
        private let continuation: AsyncStream<SameDeviceActivatorEvent>.Continuation
        private let endingBox: EndingBox

        private var stopped = false
        private var controlAccepted = false
        /// 这一遍投屏是否曾经有过控制口接入（管 45 秒超时归因，早断恢复重发时保持 true）。
        private var everControlAccepted = false
        /// 这一遍投屏是否曾经完成起流（区分为出画前早断恢复 vs 出画后断连重请）。
        private var everControlConnected = false
        private var controlLostResumes = 0
        private var controlLostExhaustedNoted = false
        private var reconnectRounds = 0
        private var reconnectExhaustedNoted = false
        private var reassociateAttempted = false
        private var reassociatePendingRejoin = false
        private var reconnectReassociates = 0
        private var lastReconnectReassociateAt: Instant?
        private var initialWiFiAddress: String?
        private var connectedWiFiAddress: String?
        private var recordedInitialWiFiAddress = false
        private var activity: SourceActivity = .idle
        private var activityObserver: (@Sendable (SourceActivity) -> Void)?
        private var readTask: Task<Void, Never>?
        private var reassociateTask: Task<Void, Never>?
        private var reassociateTaskID: UInt64 = 0
        private var synTimer: (any CancelToken)?
        private var startTimeoutTimer: (any CancelToken)?
        private var controlTimeoutTimer: (any CancelToken)?
        private var reconnectTimeoutTask: Task<Void, Never>?
        private var reassociateTimer: (any CancelToken)?
        private var reassociateSettleTimer: (any CancelToken)?
        private var rejoinTimeoutTimer: (any CancelToken)?
        private var wifiMismatchTimer: (any CancelToken)?
        private var controlLostTimer: (any CancelToken)?
        private var startSessionRetryChain: StartSessionRetryChain?
        private var startSessionRetryGeneration: UInt64 = 0
        private var lastResendSkipReason: String?
        private let initialWiFiSwitchTrigger: String?
        private var switchingWiFi = false
        private var rejoinTimeoutIsWiFiSwitch = false

        init(
            parameters: IAP2AccessorySession.Parameters,
            localAddressKind: IAP2SameDeviceActivator.LocalAddressKind,
            usesPersonalHotspot: Bool,
            preHoldWiFi: Bool,
            initialWiFiSwitchTrigger: String?,
            transport: any IAP2ByteTransport,
            signer: any CarPlayAuthSigner,
            clock: any TimeSource,
            timings: IAP2SameDeviceActivator.Timings,
            currentWiFiAddress: (@Sendable () -> String?)?,
            currentLocalAddress: (@Sendable () -> String?)?,
            lastReportedWiFi: CarPlayLastReportedWiFiStore?,
            notes: (any DiagnosticNotes)?,
            continuation: AsyncStream<SameDeviceActivatorEvent>.Continuation,
            endingBox: EndingBox
        ) {
            self.session = IAP2AccessorySession(parameters: parameters)
            self.localAddressKind = localAddressKind
            self.usesPersonalHotspot = usesPersonalHotspot
            self.initialWiFiSwitchTrigger = initialWiFiSwitchTrigger
            self.switchingWiFi = initialWiFiSwitchTrigger != nil
            self.wifi = parameters.wifi
            self.transport = transport
            self.signer = signer
            self.clock = clock
            self.timings = timings
            self.currentWiFiAddress = currentWiFiAddress
            self.currentLocalAddress = currentLocalAddress
            self.lastReportedWiFi = lastReportedWiFi
            self.notes = notes
            self.continuation = continuation
            self.endingBox = endingBox
            if initialWiFiSwitchTrigger != nil {
                self.activity = SourceActivity(isSwitchingWiFi: true)
            } else {
                self.activity = preHoldWiFi ? SourceActivity(isReconnectingWiFi: true) : .idle
            }
        }

        func observeActivity(
            deliverIdle: Bool = false, _ onChange: (@Sendable (SourceActivity) -> Void)?
        ) {
            activityObserver = onChange
            if deliverIdle || activity != .idle {
                onChange?(activity)
            }
        }

        private func updateActivity(_ mutate: (inout SourceActivity) -> Void) {
            var next = activity
            mutate(&next)
            guard next != activity else { return }
            activity = next
            activityObserver?(next)
        }

        func phase() -> IAP2AccessorySession.Phase {
            session.phase
        }

        func start(incoming: AsyncStream<Data>) async {
            let beginOut = session.begin()
            notes?.note("carplay.iap2.started", [:])
            guard await sendAll(beginOut.outboundFrames) else { return }

            synTimer = clock.schedule(after: timings.synDelay) { [weak self] in
                guard let self else { return }
                Task { await self.sendDelayedSYN() }
            }
            startTimeoutTimer = clock.schedule(after: timings.sessionStartTimeout) { [weak self] in
                guard let self else { return }
                Task { await self.handleStartTimeout() }
            }
            controlTimeoutTimer = clock.schedule(after: timings.controlConnectTimeout) { [weak self] in
                guard let self else { return }
                Task { await self.handleControlTimeout() }
            }

            readTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.readLoop(incoming)
            }
        }

        func notifyControlAccepted() {
            guard !stopped else { return }
            controlLostTimer?.cancel()
            controlLostTimer = nil
            reassociateSettleTimer?.cancel()
            reassociateSettleTimer = nil
            rejoinTimeoutTimer?.cancel()
            rejoinTimeoutTimer = nil
            wifiMismatchTimer?.cancel()
            wifiMismatchTimer = nil
            switchingWiFi = false
            updateActivity {
                $0.isReconnectingWiFi = false
                $0.isSwitchingWiFi = false
            }
            guard !controlAccepted else { return }
            controlAccepted = true
            everControlAccepted = true
            if let wifi, let lastReportedWiFi {
                lastReportedWiFi.remember(ssid: wifi.ssid)
                if let addr = currentWiFiAddress?(),
                    let subnet = CarPlayLastReportedWiFiStore.ipv4SubnetPrefix(of: addr)
                {
                    lastReportedWiFi.rememberSubnet(subnet, for: wifi.ssid)
                }
            }
            session.markControlAccepted()
            cancelStartSessionRetries()
            cancelReassociate()
            notes?.note("carplay.iap2.retries_stopped", [:])
        }

        func notifyControlLost(stillGone: @escaping @Sendable () -> Bool) {
            guard !stopped, controlAccepted else { return }
            if session.isControlConnected || everControlConnected {
                // 出画后控制口全断：经 1 秒去抖后复核并重请 + 启动重连时限。
                controlLostTimer?.cancel()
                controlLostTimer = clock.schedule(after: timings.controlLostDebounce) { [weak self] in
                    guard let self else { return }
                    Task { await self.resumeAfterPostConnectLost(stillGone: stillGone) }
                }
                return
            }
            guard controlLostResumes < timings.maxControlLostResumes else {
                if !controlLostExhaustedNoted {
                    controlLostExhaustedNoted = true
                    notes?.note("carplay.iap2.retries_exhausted", ["rounds": "\(controlLostResumes)"])
                }
                return
            }
            controlLostTimer?.cancel()
            controlLostTimer = clock.schedule(after: timings.controlLostDebounce) { [weak self] in
                guard let self else { return }
                Task { await self.resumeAfterControlLost(stillGone: stillGone) }
            }
        }

        private func resumeAfterPostConnectLost(stillGone: @Sendable () -> Bool) async {
            controlLostTimer = nil
            guard !stopped, controlAccepted, stillGone() else { return }
            controlAccepted = false
            session.markControlDisconnectedForReconnect()
            startReconnectTimeoutIfNeeded()
            guard reconnectRounds < timings.maxControlLostResumes else {
                if !reconnectExhaustedNoted {
                    reconnectExhaustedNoted = true
                    notes?.note("carplay.iap2.reconnect_exhausted", ["rounds": "\(reconnectRounds)"])
                }
                // 连续 3 轮未恢复起流即干净收场，不再白等 30 秒停在最后一帧。
                cancelReconnectTimeout()
                await finishWithReason("control_reconnect_timeout")
                return
            }
            reconnectRounds += 1
            let round = reconnectRounds
            updateActivity { $0.isRecallingPhone = true }
            notes?.note("carplay.iap2.reconnect_started", ["round": "\(round)"])

            // 手机已经在别的网络上时，我们不替用户换网：
            // 仅在仍处于投屏同网段（或未曾读到地址）时补发 0x4301 与排重连重关联；
            // 已切到家里/公司等其他网段时安静等 30 秒时限收场，不踢下用户新网。
            if let latest = currentWiFiAddress?(), !isSameNetworkAsCasting(latest) {
                notes?.note(
                    "carplay.iap2.reassociate",
                    [
                        "step": "skipped",
                        "reason": "reconnect_network_changed",
                        "count": "\(round)",
                    ])
                return
            }

            let output = session.makeResendStartSession(localAddress: currentLocalAddress?())
            if !output.outboundFrames.isEmpty {
                guard await sendAll(output.outboundFrames) else { return }
                for event in output.events {
                    if case .messageSent(let id, let bytes) = event {
                        notes?.note(
                            "carplay.iap2.msg",
                            [
                                "dir": "out", "id": Self.hexID(id), "bytes": "\(bytes)",
                                "reconnect": "\(round)",
                            ])
                    }
                }
            } else {
                noteStartSessionSkipped(at: "reconnect")
            }
            guard !stopped, !controlAccepted, !session.isControlConnected else { return }
            scheduleStartSessionRetries()
            scheduleReconnectReassociateIfNeeded()
        }

        /// 判定候选 Wi‑Fi 地址是否仍处于投屏连接时的同一 IPv4 `/24` 网段（未曾记到投屏地址时放行）。
        /// 手机已经在别的网络上时，我们不替用户换网。
        private func isSameNetworkAsCasting(_ candidate: String) -> Bool {
            guard let reference = connectedWiFiAddress ?? initialWiFiAddress else { return true }
            return Self.sameIPv4Subnet24(reference, candidate)
        }

        private static func sameIPv4Subnet24(_ a: String, _ b: String) -> Bool {
            let pa = a.split(separator: ".", omittingEmptySubsequences: false)
            let pb = b.split(separator: ".", omittingEmptySubsequences: false)
            guard pa.count == 4, pb.count == 4,
                pa.allSatisfy({ UInt8($0) != nil }),
                pb.allSatisfy({ UInt8($0) != nil })
            else { return a == b }
            return pa[0] == pb[0] && pa[1] == pb[1] && pa[2] == pb[2]
        }

        /// 启动出画后重连时限：统一按 1 秒步进累计活跃时长，避免个人热点模式下进程挂起醒来时
        /// 因单次 30 秒闹钟立刻到期而秒杀重连；注入 `currentWiFiAddress` 时同时
        /// 暂停累计本机 Wi‑Fi 断开的时间，网回来后补发一次 `0x4301` 再继续计时。
        private func startReconnectTimeoutIfNeeded() {
            guard reconnectTimeoutTask == nil else { return }
            let limitNanos = max(timings.controlReconnectTimeout.nanos, 0)
            let wifiAddress = currentWiFiAddress
            reconnectTimeoutTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.watchReconnectTimeout(
                    limitNanos: limitNanos, currentWiFiAddress: wifiAddress)
            }
        }

        private func cancelReconnectTimeout() {
            reconnectTimeoutTask?.cancel()
            reconnectTimeoutTask = nil
        }

        private func watchReconnectTimeout(
            limitNanos: Int64, currentWiFiAddress: (@Sendable () -> String?)?
        ) async {
            let stepNanos = min(max(limitNanos, 10_000_000), 1_000_000_000)
            var onlineElapsedNanos: Int64 = 0
            var wasOnline = currentWiFiAddress.map { $0() != nil } ?? true
            while onlineElapsedNanos < limitNanos {
                if stopped || session.isControlConnected || Task.isCancelled { return }
                let step = min(stepNanos, limitNanos - onlineElapsedNanos)
                await clock.sleep(for: TimeSpan(nanos: step))
                if stopped || session.isControlConnected || Task.isCancelled { return }
                if let currentWiFiAddress {
                    if let latest = currentWiFiAddress() {
                        if !wasOnline {
                            wasOnline = true
                            // 手机已经在别的网络上时，我们不替用户换网：
                            // 仅当回到投屏同网段时补发 0x4301；回到家/公司网则不发，照常走完 30 秒安静收场。
                            if isSameNetworkAsCasting(latest), !controlAccepted, !reassociatePendingRejoin,
                                !activity.isReconnectingWiFi
                            {
                                await resendStartSessionOnWiFiReturn()
                            }
                        } else {
                            onlineElapsedNanos += step
                        }
                    } else {
                        wasOnline = false
                    }
                } else {
                    onlineElapsedNanos += step
                }
            }
            guard !stopped, !session.isControlConnected, !Task.isCancelled else { return }
            reconnectTimeoutTask = nil
            await handleReconnectTimeout()
        }

        private func resendStartSessionOnWiFiReturn() async {
            let output = session.makeResendStartSession(localAddress: currentLocalAddress?())
            if !output.outboundFrames.isEmpty {
                guard await sendAll(output.outboundFrames) else { return }
                for event in output.events {
                    if case .messageSent(let id, let bytes) = event {
                        notes?.note(
                            "carplay.iap2.msg",
                            [
                                "dir": "out", "id": Self.hexID(id), "bytes": "\(bytes)",
                                "reconnect": "\(reconnectRounds)",
                            ])
                    }
                }
            } else {
                noteStartSessionSkipped(at: "wifi_return")
            }
            guard !stopped, !controlAccepted, !session.isControlConnected else { return }
            scheduleStartSessionRetries()
        }

        private func handleReconnectTimeout() async {
            reconnectTimeoutTask = nil
            guard !stopped, !session.isControlConnected else { return }
            notes?.note(
                "carplay.iap2.control_reconnect_timeout",
                [
                    "rounds": "\(reconnectRounds)",
                    "accepted": controlAccepted ? "1" : "0",
                ])
            await finishWithReason("control_reconnect_timeout")
        }

        private func resumeAfterControlLost(stillGone: @Sendable () -> Bool) async {
            controlLostTimer = nil
            guard !stopped, controlAccepted, !session.isControlConnected,
                controlLostResumes < timings.maxControlLostResumes, stillGone()
            else { return }
            controlAccepted = false
            session.markControlLost()
            controlLostResumes += 1
            let round = controlLostResumes
            notes?.note("carplay.iap2.retries_resumed", ["round": "\(round)"])

            let output = session.makeResendStartSession(localAddress: currentLocalAddress?())
            if !output.outboundFrames.isEmpty {
                guard await sendAll(output.outboundFrames) else { return }
                for event in output.events {
                    if case .messageSent(let id, let bytes) = event {
                        notes?.note(
                            "carplay.iap2.msg",
                            [
                                "dir": "out", "id": Self.hexID(id), "bytes": "\(bytes)",
                                "resume": "\(round)",
                            ])
                    }
                }
            } else {
                noteStartSessionSkipped(at: "control_lost")
            }
            guard !stopped, !controlAccepted, !session.isControlConnected else { return }
            scheduleStartSessionRetries()
        }

        func notifyControlConnected() {
            guard !stopped else { return }
            controlAccepted = true
            everControlAccepted = true
            everControlConnected = true
            if let current = currentWiFiAddress?() {
                connectedWiFiAddress = current
                if let wifi, let lastReportedWiFi,
                    let subnet = CarPlayLastReportedWiFiStore.ipv4SubnetPrefix(of: current)
                {
                    lastReportedWiFi.rememberSubnet(subnet, for: wifi.ssid)
                }
            }
            // 画面成功恢复即清零连续重连轮数，长途驾驶多次偶发闪断各自独立计。
            reconnectRounds = 0
            reconnectExhaustedNoted = false
            session.markControlConnected()
            startTimeoutTimer?.cancel()
            startTimeoutTimer = nil
            controlTimeoutTimer?.cancel()
            controlTimeoutTimer = nil
            cancelReconnectTimeout()
            reassociateSettleTimer?.cancel()
            reassociateSettleTimer = nil
            rejoinTimeoutTimer?.cancel()
            rejoinTimeoutTimer = nil
            wifiMismatchTimer?.cancel()
            wifiMismatchTimer = nil
            controlLostTimer?.cancel()
            controlLostTimer = nil
            cancelStartSessionRetries()
            cancelReassociate()
            switchingWiFi = false
            updateActivity {
                $0.isReconnectingWiFi = false
                $0.isSwitchingWiFi = false
                $0.isRecallingPhone = false
            }
            notes?.note("carplay.iap2.control_connected", [:])
            continuation.yield(.controlConnected)
        }

        func deactivate() async {
            await deactivateInternal(preserveRecallingPhone: false, preserveReconnectingWiFi: false)
        }

        private func deactivateInternal(
            preserveRecallingPhone: Bool, preserveReconnectingWiFi: Bool = false
        ) async {
            guard !stopped else { return }
            stopped = true
            synTimer?.cancel()
            synTimer = nil
            startTimeoutTimer?.cancel()
            startTimeoutTimer = nil
            controlTimeoutTimer?.cancel()
            controlTimeoutTimer = nil
            cancelReconnectTimeout()
            reassociateSettleTimer?.cancel()
            reassociateSettleTimer = nil
            rejoinTimeoutTimer?.cancel()
            rejoinTimeoutTimer = nil
            wifiMismatchTimer?.cancel()
            wifiMismatchTimer = nil
            controlLostTimer?.cancel()
            controlLostTimer = nil
            cancelStartSessionRetries()
            cancelReassociate(forceCancelTask: true)
            updateActivity {
                if !preserveReconnectingWiFi {
                    $0.isReconnectingWiFi = false
                    $0.isSwitchingWiFi = false
                }
                if !preserveRecallingPhone {
                    $0.isRecallingPhone = false
                }
            }
            readTask?.cancel()
            readTask = nil
            // 若在步 A（占位名）与步 B（真名）之间被取消/停止，尽力立即补发真名 0x4301 清掉占位网。
            if reassociatePendingRejoin, let realWiFi = wifi {
                reassociatePendingRejoin = false
                let out = session.makeCustomStartSession(
                    wifi: realWiFi, localAddress: currentLocalAddress?(), allowAfterConnect: true)
                for frame in out.outboundFrames {
                    try? await transport.send(frame)
                }
                notes?.note("carplay.iap2.reassociate", ["step": "rejoin_on_stop"])
            }
            await transport.stop()
            continuation.finish()
        }

        private func cancelReassociate(forceCancelTask: Bool = false) {
            reassociateTimer?.cancel()
            reassociateTimer = nil
            // 步 A 已发出但步 B 未完成时，不得取消正在补发步 B 的任务；仅 deactivate 强停并接手补发。
            if forceCancelTask || !reassociatePendingRejoin {
                reassociateTask?.cancel()
                reassociateTask = nil
            }
        }

        private func cancelStartSessionRetries() {
            startSessionRetryGeneration &+= 1
            startSessionRetryChain?.cancel()
            startSessionRetryChain = nil
        }

        private func scheduleStartSessionRetries() {
            cancelStartSessionRetries()
            lastResendSkipReason = nil
            guard !controlAccepted else { return }
            let generation = startSessionRetryGeneration
            let chain = StartSessionRetryChain(
                clock: clock,
                delays: timings.startSessionRetryDelays
            ) { [weak self] attempt in
                guard let self else { return }
                Task { await self.resendStartSession(attempt: attempt, generation: generation) }
            }
            startSessionRetryChain = chain
            chain.start()
        }

        private func scheduleAutoReassociateIfNeeded() {
            guard !stopped, !controlAccepted, !reassociateAttempted, reassociateTask == nil,
                wifi != nil
            else { return }
            let wantsReassociate = timings.reassociateAfter != nil
            let wantsMismatchWatch = currentWiFiAddress != nil && timings.wifiMismatchWindow != nil
            let wantsRejoinTimeout = currentWiFiAddress != nil && timings.reassociateRejoinTimeout != nil
            let wantsWiFiSwitch = initialWiFiSwitchTrigger != nil || timings.allowsWiFiSwitch
            guard wantsReassociate || wantsMismatchWatch || wantsRejoinTimeout || wantsWiFiSwitch else {
                return
            }
            if !recordedInitialWiFiAddress {
                recordedInitialWiFiAddress = true
                initialWiFiAddress = currentWiFiAddress?()
            }
            reassociateTaskID &+= 1
            let taskID = reassociateTaskID
            reassociateTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.watchWiFiAndReassociate(taskID: taskID)
            }
        }

        private func watchWiFiAndReassociate(taskID: UInt64) async {
            defer {
                if reassociateTaskID == taskID, !reassociatePendingRejoin {
                    reassociateTask = nil
                }
            }
            if let trigger = initialWiFiSwitchTrigger {
                await runWiFiSwitch(trigger: trigger, droppedAfterMs: nil, alreadyElapsedNanos: 0)
                return
            }
            // 起投发首帧那一刻本机不在 Wi‑Fi 上（离线起投）：
            // - 允许换网（浏览器模式手动开投）：进 30 秒换网等待并持续重发 0x4301；
            // - 其余模式：不踢自动重关联，沿用 15 秒连入时限。
            if currentWiFiAddress != nil, initialWiFiAddress == nil {
                if timings.allowsWiFiSwitch {
                    await runWiFiSwitch(trigger: "no_wifi", droppedAfterMs: nil, alreadyElapsedNanos: 0)
                    return
                }
                reassociateAttempted = true
                updateActivity { $0.isReconnectingWiFi = false }
                if timings.reassociateAfter != nil {
                    notes?.note(
                        "carplay.iap2.reassociate",
                        ["step": "skipped", "reason": "not_on_wifi_initially"])
                }
                if let realWiFi = wifi {
                    armRejoinTimeout(secured: !realWiFi.password.isEmpty)
                }
                return
            }

            let mismatchWindowNanos =
                (currentWiFiAddress != nil && initialWiFiAddress != nil)
                ? timings.wifiMismatchWindow.map { max($0.nanos, 0) }
                : nil
            let reassociateDelayNanos: Int64?
            if let normalDelay = timings.reassociateAfter {
                if let lastReportedWiFi, let realWiFi = wifi,
                    let fastDelay = timings.reassociateAfterOnNetworkChange,
                    !lastReportedWiFi.matches(ssid: realWiFi.ssid)
                {
                    let hadPrevious = lastReportedWiFi.lastDigest() != nil
                    let normalNanos = max(normalDelay.nanos, 0)
                    var chosenNanos = max(min(fastDelay.nanos, normalNanos), 0)
                    // 同时开启错名观察窗时，换网快重关联不得短于观察窗，
                    // 防止系统 600–1500 ms 才踢掉 en0 时抢跑重关联把名称填错误判为密码不对。
                    if let mismatchWindowNanos, chosenNanos < mismatchWindowNanos {
                        chosenNanos = min(mismatchWindowNanos, normalNanos)
                    }
                    reassociateDelayNanos = chosenNanos
                    notes?.note(
                        "carplay.iap2.reassociate",
                        [
                            "step": "scheduled",
                            "mode": "fast",
                            "reason": hadPrevious ? "network_changed" : "first_network",
                            "delayMs": "\(chosenNanos / 1_000_000)",
                        ])
                } else {
                    reassociateDelayNanos = max(normalDelay.nanos, 0)
                }
            } else {
                reassociateDelayNanos = nil
            }
            guard let watchDurationNanos = reassociateDelayNanos ?? mismatchWindowNanos else { return }

            // 复核步长复用 reassociatePollInterval（默认 100 ms），避免漏掉最短 ~0.32 s 的断开。
            let watchStepNanos = max(timings.reassociatePollInterval.nanos, 10_000_000)
            var elapsedNanos: Int64 = 0
            while elapsedNanos < watchDurationNanos {
                if stopped || controlAccepted || session.isControlConnected || Task.isCancelled { return }
                let step = min(watchStepNanos, watchDurationNanos - elapsedNanos)
                await clock.sleep(for: TimeSpan(nanos: step))
                elapsedNanos += step
                if stopped || controlAccepted || session.isControlConnected || Task.isCancelled { return }
                if let currentWiFiAddress {
                    let latest = currentWiFiAddress()
                    if latest != initialWiFiAddress {
                        if latest == nil, let mismatchWindowNanos, elapsedNanos <= mismatchWindowNanos {
                            if timings.allowsWiFiSwitch {
                                await runWiFiSwitch(
                                    trigger: "dropped",
                                    droppedAfterMs: elapsedNanos / 1_000_000,
                                    alreadyElapsedNanos: elapsedNanos)
                                return
                            }
                            await confirmWiFiNameMismatch(droppedAfterMs: elapsedNanos / 1_000_000)
                            return
                        }
                        if reassociateDelayNanos != nil {
                            reassociateAttempted = true
                            notes?.note(
                                "carplay.iap2.reassociate",
                                ["step": "skipped", "reason": "network_changing"])
                        }
                        updateActivity { $0.isReconnectingWiFi = false }
                        return
                    }
                }
            }
            if reassociateDelayNanos != nil {
                await runAutoReassociate()
            }
        }

        private func confirmWiFiNameMismatch(droppedAfterMs: Int64) async {
            // 系统正在按 0x4301 尝试切网（也可能是合法 Wi‑Fi A → 可达 Wi‑Fi B 切换，耗时 ~2–5 s）：
            // 先置 isReconnectingWiFi = true 压住编排器 waitingForLink（不闪「等待网络连接」），
            // 给足宽限窗确认 en0 是否真连不上，避免误杀合法换网。
            updateActivity { $0.isReconnectingWiFi = true }
            let confirmDelay = timings.wifiMismatchConfirmDelay
            if confirmDelay.nanos <= 0 {
                await handleWiFiNameMismatchTimeout(droppedAfterMs: droppedAfterMs)
                return
            }
            wifiMismatchTimer?.cancel()
            wifiMismatchTimer = clock.schedule(after: confirmDelay) { [weak self] in
                guard let self else { return }
                Task { await self.handleWiFiNameMismatchTimeout(droppedAfterMs: droppedAfterMs) }
            }
            let stepNanos = max(timings.reassociatePollInterval.nanos, 10_000_000)
            var waitedNanos: Int64 = 0
            while waitedNanos < confirmDelay.nanos {
                if stopped || controlAccepted || session.isControlConnected || Task.isCancelled {
                    wifiMismatchTimer?.cancel()
                    wifiMismatchTimer = nil
                    if !stopped { updateActivity { $0.isReconnectingWiFi = false } }
                    return
                }
                let step = min(stepNanos, confirmDelay.nanos - waitedNanos)
                await clock.sleep(for: TimeSpan(nanos: step))
                waitedNanos += step
                if stopped || controlAccepted || session.isControlConnected || Task.isCancelled {
                    wifiMismatchTimer?.cancel()
                    wifiMismatchTimer = nil
                    if !stopped { updateActivity { $0.isReconnectingWiFi = false } }
                    return
                }
                if let currentWiFiAddress, currentWiFiAddress() != nil {
                    // en0 已恢复（短暂抖动或合法切到了目标 Wi‑Fi），放开接收端会话并按正常切换继续。
                    wifiMismatchTimer?.cancel()
                    wifiMismatchTimer = nil
                    updateActivity { $0.isReconnectingWiFi = false }
                    if timings.reassociateAfter != nil {
                        reassociateAttempted = true
                        notes?.note(
                            "carplay.iap2.reassociate",
                            ["step": "skipped", "reason": "network_changing"])
                    }
                    if let realWiFi = wifi {
                        armRejoinTimeout(secured: !realWiFi.password.isEmpty)
                    }
                    return
                }
            }
        }

        private func handleWiFiNameMismatchTimeout(droppedAfterMs: Int64) async {
            wifiMismatchTimer = nil
            guard !stopped, !controlAccepted, !session.isControlConnected else { return }
            if let currentWiFiAddress, currentWiFiAddress() != nil {
                updateActivity { $0.isReconnectingWiFi = false }
                if timings.reassociateAfter != nil {
                    reassociateAttempted = true
                    notes?.note(
                        "carplay.iap2.reassociate",
                        ["step": "skipped", "reason": "network_changing"])
                }
                if let realWiFi = wifi {
                    armRejoinTimeout(secured: !realWiFi.password.isEmpty)
                }
                return
            }
            reassociateAttempted = true
            notes?.note(
                "carplay.iap2.wifi_name_mismatch",
                ["droppedAfterMs": "\(droppedAfterMs)"])
            await finishWithReason("wifi_name_mismatch")
        }

        /// 浏览器模式手动开投换网等待：配的 Wi‑Fi 与当前不同或当前无 Wi‑Fi 时，
        /// 置 `isSwitchingWiFi = true` 让界面明说「正在连接 <网络名>」，最长等 `wifiSwitchTimeout`（30 s），
        /// 期间继续重发 `0x4301` 并在入新网时当场补发一包；超时归 `wifi_switch_timeout`（`.wifiCredentialsFailed`）。
        private func runWiFiSwitch(
            trigger: String, droppedAfterMs: Int64?, alreadyElapsedNanos: Int64
        ) async {
            switchingWiFi = true
            reassociateAttempted = true
            updateActivity {
                $0.isReconnectingWiFi = false
                $0.isSwitchingWiFi = true
            }
            var fields = [DiagnosticNote.Field("trigger", trigger)]
            if let droppedAfterMs {
                fields.append(DiagnosticNote.Field("droppedAfterMs", "\(droppedAfterMs)"))
            }
            notes?.record(DiagnosticNote(topic: "carplay.iap2.wifi_switch", fields: fields))
            let remainingNanos = max(timings.wifiSwitchTimeout.nanos - alreadyElapsedNanos, 0)
            armRejoinTimeout(
                secured: !(wifi?.password.isEmpty ?? true),
                overrideTimeout: TimeSpan(nanos: remainingNanos),
                forWiFiSwitch: true)
            guard let currentWiFiAddress, remainingNanos > 0 else {
                notes?.note(
                    "carplay.iap2.wifi_switch_poll_skipped",
                    ["reason": currentWiFiAddress == nil ? "no_wifi_probe" : "no_time_left"])
                return
            }
            let pollNanos = max(timings.reassociatePollInterval.nanos, 10_000_000)
            var elapsedNanos: Int64 = 0
            var sawOffline = currentWiFiAddress() == nil
            var offlineNanos: Int64 = 0
            while elapsedNanos < remainingNanos {
                if stopped || controlAccepted || session.isControlConnected || Task.isCancelled { return }
                let step = min(pollNanos, remainingNanos - elapsedNanos)
                await clock.sleep(for: TimeSpan(nanos: step))
                elapsedNanos += step
                if stopped || controlAccepted || session.isControlConnected || Task.isCancelled { return }
                if let returnedAddress = currentWiFiAddress() {
                    let switchedToNewAddress =
                        initialWiFiAddress != nil && returnedAddress != initialWiFiAddress
                    if sawOffline, offlineNanos >= 3_000_000_000 || switchedToNewAddress {
                        var returnedFields: [DiagnosticNote.Field] = [
                            DiagnosticNote.Field("step", "returned"),
                            DiagnosticNote.Field("afterMs", "\(offlineNanos / 1_000_000)"),
                        ]
                        if let initial = initialWiFiAddress {
                            returnedFields.append(
                                DiagnosticNote.Field(
                                    "sameSubnet",
                                    Self.sameIPv4Subnet24(initial, returnedAddress) ? "1" : "0"))
                        }
                        notes?.record(
                            DiagnosticNote(topic: "carplay.iap2.reassociate", fields: returnedFields))
                        let returned = session.makeResendStartSession(localAddress: currentLocalAddress?())
                        if returned.outboundFrames.isEmpty {
                            noteStartSessionSkipped(at: "wifi_switch_return")
                        } else if await sendAll(returned.outboundFrames) {
                            for event in returned.events {
                                if case .messageSent(let id, let bytes) = event {
                                    notes?.note(
                                        "carplay.iap2.msg",
                                        [
                                            "dir": "out", "id": Self.hexID(id), "bytes": "\(bytes)",
                                            "reassoc": "returned",
                                        ])
                                }
                            }
                        }
                        if !stopped, !controlAccepted, !session.isControlConnected {
                            scheduleStartSessionRetries()
                        }
                        return
                    }
                } else {
                    sawOffline = true
                    offlineNanos += step
                }
            }
        }

        private func armRejoinTimeout(
            secured: Bool, overrideTimeout: TimeSpan? = nil, forWiFiSwitch: Bool = false
        ) {
            rejoinTimeoutTimer?.cancel()
            rejoinTimeoutTimer = nil
            rejoinTimeoutIsWiFiSwitch = forWiFiSwitch
            guard let timeout = overrideTimeout ?? timings.reassociateRejoinTimeout else { return }
            rejoinTimeoutTimer = clock.schedule(after: timeout) { [weak self] in
                guard let self else { return }
                Task { await self.handleRejoinTimeout(secured: secured) }
            }
        }

        private func handleRejoinTimeout(secured: Bool) async {
            rejoinTimeoutTimer = nil
            let forWiFiSwitch = rejoinTimeoutIsWiFiSwitch
            rejoinTimeoutIsWiFiSwitch = false
            guard !stopped, !controlAccepted, !session.isControlConnected else { return }
            let latestAddress = currentWiFiAddress?()
            let wifiBack = currentWiFiAddress == nil ? true : (latestAddress != nil)
            if forWiFiSwitch {
                var switchFields: [DiagnosticNote.Field] = [
                    DiagnosticNote.Field("wifiBack", wifiBack ? "1" : "0"),
                    DiagnosticNote.Field("secured", secured ? "1" : "0"),
                ]
                if let latestAddress, let initial = initialWiFiAddress {
                    switchFields.append(
                        DiagnosticNote.Field(
                            "sameSubnet", Self.sameIPv4Subnet24(initial, latestAddress) ? "1" : "0"))
                }
                notes?.record(
                    DiagnosticNote(topic: "carplay.iap2.wifi_switch_timeout", fields: switchFields))
                await finishWithReason("wifi_switch_timeout")
                return
            }
            var timeoutFields: [DiagnosticNote.Field] = [
                DiagnosticNote.Field("wifiBack", wifiBack ? "1" : "0"),
                DiagnosticNote.Field("secured", secured ? "1" : "0"),
                DiagnosticNote.Field("carWiFi", timings.wasOnReceiversWiFi ? "1" : "0"),
            ]
            if let latestAddress, let initial = initialWiFiAddress {
                timeoutFields.append(
                    DiagnosticNote.Field(
                        "sameSubnet", Self.sameIPv4Subnet24(initial, latestAddress) ? "1" : "0"))
            }
            notes?.record(DiagnosticNote(topic: "carplay.iap2.wifi_rejoin_timeout", fields: timeoutFields))
            // 原本在车机热点上主动踢断且带了密码：
            // - 满 55 s 仍未回网：归 `wifi_rejoin_timeout_on_car_wifi`（`wifiRejoinTimedOut`）；
            // - 已回到同一 `/24` 车机网段却未连回投屏：归 `wifi_rejoin_timeout_on_same_car_wifi`
            // （`wifiRejoinedWithoutConnection`，不再支用户去系统设置重连热点）。
            let returnedToSameCarWiFi =
                wifiBack
                && latestAddress.flatMap { addr in
                    initialWiFiAddress.map { Self.sameIPv4Subnet24($0, addr) }
                } == true
            let reason: String
            if timings.wasOnReceiversWiFi && secured && !wifiBack {
                reason = "wifi_rejoin_timeout_on_car_wifi"
            } else if timings.wasOnReceiversWiFi && secured && returnedToSameCarWiFi {
                reason = "wifi_rejoin_timeout_on_same_car_wifi"
            } else {
                reason = "wifi_rejoin_timeout"
            }
            await finishWithReason(reason)
        }

        private func scheduleReconnectReassociateIfNeeded() {
            guard !stopped, !controlAccepted, !session.isControlConnected,
                reassociateTask == nil, !reassociatePendingRejoin,
                wifi != nil,
                timings.reassociateAfter != nil,
                let delay = timings.reconnectReassociateDelay,
                timings.maxReconnectReassociates > 0
            else { return }
            guard reconnectReassociates < timings.maxReconnectReassociates else {
                notes?.note(
                    "carplay.iap2.reassociate",
                    [
                        "step": "skipped",
                        "reason": "reconnect_limit_reached",
                        "count": "\(reconnectReassociates)",
                    ])
                return
            }
            if let lastAt = lastReconnectReassociateAt {
                let elapsedNanos = clock.now().nanos &- lastAt.nanos
                if elapsedNanos < timings.reconnectReassociateCooldown.nanos {
                    notes?.note(
                        "carplay.iap2.reassociate",
                        ["step": "skipped", "reason": "reconnect_cooldown"])
                    return
                }
            }
            reassociateTaskID &+= 1
            let taskID = reassociateTaskID
            reassociateTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.watchAndRunReconnectReassociate(delay: delay, taskID: taskID)
            }
        }

        private func watchAndRunReconnectReassociate(delay: TimeSpan, taskID: UInt64) async {
            defer {
                if reassociateTaskID == taskID, !reassociatePendingRejoin {
                    reassociateTask = nil
                }
            }
            let targetNanos = max(delay.nanos, 0)
            let stepNanos = max(timings.reassociatePollInterval.nanos, 10_000_000)
            var stableAddress: String? = currentWiFiAddress?()
            var stableNanos: Int64 = 0
            while stableNanos < targetNanos {
                if stopped || controlAccepted || session.isControlConnected || Task.isCancelled { return }
                let step = min(stepNanos, targetNanos - stableNanos)
                await clock.sleep(for: TimeSpan(nanos: step))
                if stopped || controlAccepted || session.isControlConnected || Task.isCancelled { return }
                if let currentWiFiAddress {
                    let latest = currentWiFiAddress()
                    if let latest {
                        if !isSameNetworkAsCasting(latest) {
                            // 手机已经在别的网络上时，我们不替用户换网。
                            stableAddress = nil
                            stableNanos = 0
                        } else if latest == stableAddress {
                            stableNanos += step
                        } else {
                            stableAddress = latest
                            stableNanos = 0
                        }
                    } else {
                        stableAddress = nil
                        stableNanos = 0
                    }
                } else {
                    stableNanos += step
                }
            }
            guard !stopped, !controlAccepted, !session.isControlConnected, !Task.isCancelled else { return }
            if currentWiFiAddress != nil {
                guard let stableAddress else {
                    notes?.note(
                        "carplay.iap2.reassociate",
                        ["step": "skipped", "reason": "reconnect_offline"])
                    return
                }
                guard isSameNetworkAsCasting(stableAddress) else {
                    notes?.note(
                        "carplay.iap2.reassociate",
                        ["step": "skipped", "reason": "reconnect_network_changed"])
                    return
                }
            }
            await runAutoReassociate(forReconnect: true, expectedWiFiAddress: stableAddress)
        }

        private func runAutoReassociate(
            forReconnect: Bool = false, expectedWiFiAddress: String? = nil
        ) async {
            guard !stopped, !controlAccepted, !session.isControlConnected, let realWiFi = wifi else {
                return
            }
            if forReconnect {
                guard reconnectReassociates < timings.maxReconnectReassociates else {
                    notes?.note(
                        "carplay.iap2.reassociate",
                        [
                            "step": "skipped",
                            "reason": "reconnect_limit_reached",
                            "count": "\(reconnectReassociates)",
                        ])
                    return
                }
                if let lastAt = lastReconnectReassociateAt {
                    let elapsedNanos = clock.now().nanos &- lastAt.nanos
                    if elapsedNanos < timings.reconnectReassociateCooldown.nanos {
                        notes?.note(
                            "carplay.iap2.reassociate",
                            [
                                "step": "skipped",
                                "reason": "cooldown",
                                "elapsedMs": "\(max(0, elapsedNanos) / 1_000_000)",
                            ])
                        return
                    }
                }
            } else {
                guard !reassociateAttempted else { return }
                reassociateAttempted = true
            }

            let referenceAddress = forReconnect ? expectedWiFiAddress : initialWiFiAddress
            if let currentWiFiAddress {
                guard let initial = referenceAddress else {
                    updateActivity { $0.isReconnectingWiFi = false }
                    notes?.note(
                        "carplay.iap2.reassociate",
                        ["step": "skipped", "reason": "not_on_wifi_initially"])
                    return
                }
                if currentWiFiAddress() != initial {
                    updateActivity { $0.isReconnectingWiFi = false }
                    notes?.note(
                        "carplay.iap2.reassociate",
                        ["step": "skipped", "reason": "network_changing"])
                    return
                }
            }

            // 步 A：占位 SSID 与占位密码均当场随机生成（防撞真实热点或被恶意热点冒充）。
            let placeholderSSID = "CastLink-\(Self.randomHex(bytes: 4))"
            let placeholderPassword = Self.randomHex(bytes: 8)
            guard
                let placeholder = try? IAP2WiFiParameters(
                    ssid: placeholderSSID, password: placeholderPassword, channel: realWiFi.channel,
                    securityType: 2)
            else { return }

            // 先报 isReconnectingWiFi=true 再等待短暂窗口（默认 200 ms），让编排器趁 Wi‑Fi 仍在时
            // 正常收场外部接收端会话（如亿连车机立即放手旧会话，避免 10 秒超时）。
            updateActivity { $0.isReconnectingWiFi = true }
            let preDelayNanos = max(timings.reassociatePreDisassociateDelay.nanos, 0)
            if preDelayNanos > 0 {
                await clock.sleep(for: TimeSpan(nanos: preDelayNanos))
                if stopped || controlAccepted || session.isControlConnected || Task.isCancelled {
                    if !stopped { updateActivity { $0.isReconnectingWiFi = false } }
                    return
                }
                if let currentWiFiAddress, currentWiFiAddress() != referenceAddress {
                    if !stopped { updateActivity { $0.isReconnectingWiFi = false } }
                    notes?.note(
                        "carplay.iap2.reassociate",
                        ["step": "skipped", "reason": "network_changing"])
                    return
                }
            }

            cancelStartSessionRetries()

            let disassocOut = session.makeCustomStartSession(wifi: placeholder)
            guard !disassocOut.outboundFrames.isEmpty else {
                notes?.note(
                    "carplay.iap2.reassociate",
                    ["step": "aborted_empty_frame", "reason": "step_a"])
                updateActivity { $0.isReconnectingWiFi = false }
                return
            }
            if forReconnect {
                reconnectReassociates += 1
                lastReconnectReassociateAt = clock.now()
            }
            reassociatePendingRejoin = true
            guard await sendAll(disassocOut.outboundFrames) else {
                reassociatePendingRejoin = false
                if !stopped { updateActivity { $0.isReconnectingWiFi = false } }
                return
            }
            // sendAll 挂起期间若控制口已连入（notifyControlAccepted 已清 isReconnectingWiFi=false 放行 SinkGate），
            // 此处不得无条件再置回 true，否则会二次误拆刚连上的亿连。
            updateActivity {
                if !stopped && !controlAccepted && !session.isControlConnected {
                    $0.isReconnectingWiFi = true
                }
                $0.hasReconnectedWiFi = true
            }
            for event in disassocOut.events {
                if case .messageSent(let id, let bytes) = event {
                    notes?.note(
                        "carplay.iap2.msg",
                        [
                            "dir": "out", "id": Self.hexID(id), "bytes": "\(bytes)",
                            "reassoc": "disassociate",
                        ])
                }
            }
            if forReconnect {
                notes?.note(
                    "carplay.iap2.reassociate",
                    [
                        "step": "disassociate",
                        "reason": "reconnect",
                        "count": "\(reconnectReassociates)",
                    ])
            } else {
                notes?.note("carplay.iap2.reassociate", ["step": "disassociate"])
            }

            // 步 A 一旦发成功，无论控制连接是否中途到达都必须发步 B 清掉占位网；
            // 仅 stopped 时退出由 deactivate 补发。
            let pollNanos = max(timings.reassociatePollInterval.nanos, 10_000_000)
            let maxWaitNanos = max(timings.reassociateWaitTimeout.nanos, 0)
            var waitedNanos: Int64 = 0
            var sawDisconnect = false
            while waitedNanos < maxWaitNanos {
                if stopped { return }
                if controlAccepted || session.isControlConnected || Task.isCancelled { break }
                let step = min(pollNanos, maxWaitNanos - waitedNanos)
                await clock.sleep(for: TimeSpan(nanos: step))
                waitedNanos += step
                if stopped { return }
                if controlAccepted || session.isControlConnected || Task.isCancelled { break }
                if let currentWiFiAddress, currentWiFiAddress() == nil {
                    sawDisconnect = true
                    break
                }
            }
            let waitedMs = waitedNanos / 1_000_000
            notes?.note(
                "carplay.iap2.reassociate",
                ["step": sawDisconnect ? "disconnected" : "wait_timeout", "afterMs": "\(waitedMs)"])

            // 步 B：只要未 stopped 就必须发回真实名称 + 密码的 0x4301，把占位网清除并触发 AUTO-JOIN。
            guard !stopped else { return }
            let rejoinOut = session.makeCustomStartSession(
                wifi: realWiFi, localAddress: currentLocalAddress?(), allowAfterConnect: true)
            guard !rejoinOut.outboundFrames.isEmpty else {
                notes?.note(
                    "carplay.iap2.reassociate",
                    ["step": "aborted_empty_frame", "reason": "step_b"])
                reassociatePendingRejoin = false
                updateActivity { $0.isReconnectingWiFi = false }
                return
            }
            guard await sendAll(rejoinOut.outboundFrames) else {
                reassociatePendingRejoin = false
                if !stopped { updateActivity { $0.isReconnectingWiFi = false } }
                return
            }
            reassociatePendingRejoin = false
            for event in rejoinOut.events {
                if case .messageSent(let id, let bytes) = event {
                    notes?.note(
                        "carplay.iap2.msg",
                        [
                            "dir": "out", "id": Self.hexID(id), "bytes": "\(bytes)",
                            "reassoc": "rejoin",
                        ])
                }
            }
            notes?.note("carplay.iap2.reassociate", ["step": "rejoin"])
            if !controlAccepted && !session.isControlConnected {
                scheduleStartSessionRetries()
                await watchAfterRejoin(
                    realWiFi: realWiFi, forReconnect: forReconnect, sawDisconnect: sawDisconnect)
            } else {
                updateActivity { $0.isReconnectingWiFi = false }
            }
        }

        private func watchAfterRejoin(
            realWiFi: IAP2WiFiParameters, forReconnect: Bool = false, sawDisconnect: Bool = true
        ) async {
            if !forReconnect {
                armRejoinTimeout(secured: !realWiFi.password.isEmpty)
            }
            let pollNanos = max(timings.reassociatePollInterval.nanos, 10_000_000)
            var lateDropElapsedNanos: Int64 = 0
            // 踢断后若 en0 晚于 1 秒（wait_timeout）才掉，步 B 发完瞬间 en0 还在：仍正常挂 5 秒收口定时器，
            // 同时在收口窗内轮询观察；一旦看到 en0 掉空就立即撤掉收口定时器并转入下方「等回网并补发」分支，
            // 若 5 秒内未掉则由收口定时器正常放开 isReconnectingWiFi。
            if !sawDisconnect, let currentWiFiAddress, currentWiFiAddress() != nil {
                scheduleReassociateSettleTimer()
                let settleNanos = max(timings.reassociateSettleTimeout.nanos, 0)
                while lateDropElapsedNanos < settleNanos {
                    if stopped || controlAccepted || session.isControlConnected || Task.isCancelled
                        || reassociateSettleTimer == nil
                    {
                        return
                    }
                    let step = min(pollNanos, settleNanos - lateDropElapsedNanos)
                    await clock.sleep(for: TimeSpan(nanos: step))
                    lateDropElapsedNanos += step
                    if stopped || controlAccepted || session.isControlConnected || Task.isCancelled
                        || reassociateSettleTimer == nil
                    {
                        return
                    }
                    if currentWiFiAddress() == nil {
                        reassociateSettleTimer?.cancel()
                        reassociateSettleTimer = nil
                        break
                    }
                }
                if currentWiFiAddress() != nil {
                    return
                }
            }
            // 步 B 发完时若 en0 仍断开（含上面收口窗内晚掉的情形），保持 isReconnectingWiFi=true
            // 直到 en0 真正回来再开始 5 秒收口；避免 5 秒一到就放开编排器切去「等待网络连接」。
            if let currentWiFiAddress, currentWiFiAddress() == nil {
                let bound =
                    forReconnect
                    ? timings.controlReconnectTimeout
                    : (timings.reassociateRejoinTimeout ?? timings.controlConnectTimeout)
                let maxWatchNanos = max(bound.nanos - lateDropElapsedNanos, 0)
                var waitedNanos: Int64 = 0
                // 出画后重踢（forReconnect）那一路：30 秒重连时限本身不计离线时间（watchReconnectTimeout 离线暂停），
                // 等回网循环不设 30 秒上限——否则离线超 30 秒才回网时会提前退出、一直挂着 isReconnectingWiFi=true
                // 且回网后一包 0x4301 都不再发。
                // 最终收场靠：控制器的 120 秒 receiverReturnLimit 或用户点停止（均调 deactivate 取消本任务），
                // 或回网后放开 isReconnectingWiFi、由 watchReconnectTimeout 的 30 秒在线倒计时收场。
                while forReconnect || waitedNanos < maxWatchNanos {
                    if stopped || controlAccepted || session.isControlConnected || Task.isCancelled { return }
                    let step = forReconnect ? pollNanos : min(pollNanos, maxWatchNanos - waitedNanos)
                    await clock.sleep(for: TimeSpan(nanos: step))
                    waitedNanos += step
                    if stopped || controlAccepted || session.isControlConnected || Task.isCancelled { return }
                    if currentWiFiAddress() != nil {
                        break
                    }
                }
                guard !stopped, !controlAccepted, !session.isControlConnected, !Task.isCancelled else {
                    return
                }
                guard let returnedAddress = currentWiFiAddress() else { return }
                // 若系统等了至少一轮重发间隔（如较长等待（约 38 s））才连回 Wi‑Fi，期间 en0 == nil 跳过空发：
                // 记明等了多久以及回来的是否仍为断开前同一 `/24` 网段（区分回到车机热点 vs 退回别网），
                // 回网当场补发一包 0x4301 并重排重发，促 airplayd 立即连入。
                // 出画后重踢（forReconnect）同样适用，但须仍处于投屏同网段（不替用户换网）。
                if waitedNanos >= 3_000_000_000, !forReconnect || isSameNetworkAsCasting(returnedAddress) {
                    var returnedFields: [DiagnosticNote.Field] = [
                        DiagnosticNote.Field("step", "returned"),
                        DiagnosticNote.Field("afterMs", "\(waitedNanos / 1_000_000)"),
                    ]
                    let reference =
                        forReconnect ? (connectedWiFiAddress ?? initialWiFiAddress) : initialWiFiAddress
                    if let reference {
                        returnedFields.append(
                            DiagnosticNote.Field(
                                "sameSubnet", Self.sameIPv4Subnet24(reference, returnedAddress) ? "1" : "0"))
                    }
                    notes?.record(DiagnosticNote(topic: "carplay.iap2.reassociate", fields: returnedFields))
                    let returned = session.makeResendStartSession(localAddress: currentLocalAddress?())
                    if returned.outboundFrames.isEmpty {
                        noteStartSessionSkipped(at: "reassoc_return")
                    } else if await sendAll(returned.outboundFrames) {
                        for event in returned.events {
                            if case .messageSent(let id, let bytes) = event {
                                notes?.note(
                                    "carplay.iap2.msg",
                                    [
                                        "dir": "out", "id": Self.hexID(id), "bytes": "\(bytes)",
                                        "reassoc": "returned",
                                    ])
                            }
                        }
                    }
                    if !stopped, !controlAccepted, !session.isControlConnected {
                        scheduleStartSessionRetries()
                    }
                }
            }
            scheduleReassociateSettleTimer()
        }

        private func scheduleReassociateSettleTimer() {
            reassociateSettleTimer?.cancel()
            reassociateSettleTimer = clock.schedule(after: timings.reassociateSettleTimeout) {
                [weak self] in
                guard let self else { return }
                Task { await self.finishReassociateActivity() }
            }
        }

        private func finishReassociateActivity() {
            reassociateSettleTimer = nil
            updateActivity { $0.isReconnectingWiFi = false }
        }

        private static func randomHex(bytes: Int) -> String {
            var out = ""
            out.reserveCapacity(bytes * 2)
            for _ in 0..<bytes {
                let b = UInt8.random(in: 0...UInt8.max)
                let hex = String(b, radix: 16, uppercase: true)
                out += hex.count == 1 ? "0\(hex)" : hex
            }
            return out
        }

        private func noteStartSessionSkipped(at site: String) {
            notes?.note(
                "carplay.iap2.send_skipped",
                [
                    "site": site,
                    "reason": session.startSessionSkipReason(),
                    "phase": session.phaseDiagnosticName,
                ])
        }

        private func resendStartSession(attempt: Int, generation: UInt64) async {
            guard generation == startSessionRetryGeneration else { return }
            guard !stopped, !controlAccepted, !session.isControlConnected else { return }
            if everControlConnected, let latest = currentWiFiAddress?(),
                !isSameNetworkAsCasting(latest)
            {
                if lastResendSkipReason != "network_changed" {
                    lastResendSkipReason = "network_changed"
                    notes?.note(
                        "carplay.iap2.resend_skipped",
                        ["reason": "network_changed", "attempt": "\(attempt)"])
                }
                return
            }
            // Wi‑Fi 离线等回网期间（非蓝牙先连网、非浏览器换网），系统正在 30 s 优先找网（它这时认为连车载网络这件事已经在办），
            // 空发 0x4301 不会提前结束等待，回网瞬间由 watchAfterRejoin 补发 reassoc=returned。
            if !timings.joinsWiFiFirst, !switchingWiFi, wifi != nil,
                let currentWiFiAddress, currentWiFiAddress() == nil
            {
                if lastResendSkipReason != "offline" {
                    lastResendSkipReason = "offline"
                    notes?.note(
                        "carplay.iap2.resend_skipped",
                        ["reason": "offline", "attempt": "\(attempt)"])
                }
                return
            }
            let output = session.makeResendStartSession(localAddress: currentLocalAddress?())
            guard !output.outboundFrames.isEmpty else {
                noteStartSessionSkipped(at: "retry")
                return
            }
            lastResendSkipReason = nil
            guard await sendAll(output.outboundFrames) else { return }
            for event in output.events {
                if case .messageSent(let id, let bytes) = event {
                    notes?.note(
                        "carplay.iap2.msg",
                        [
                            "dir": "out", "id": Self.hexID(id), "bytes": "\(bytes)",
                            "retry": "\(attempt)",
                        ])
                }
            }
        }

        private func sendDelayedSYN() async {
            synTimer = nil
            guard !stopped else { return }
            do {
                let syn = try session.makeInitialSYN()
                if await sendAll([syn]) {
                    notes?.note("carplay.iap2.syn_sent", [:])
                }
            } catch {
                await finishWithReason("syn_encode_failed")
            }
        }

        private func handleStartTimeout() async {
            startTimeoutTimer = nil
            guard !stopped, !session.hasRequestedSession, !session.isControlConnected else { return }
            notes?.note(
                "carplay.iap2.session_start_timeout",
                [
                    "linked": session.isLinked ? "1" : "0",
                    "auth": session.isAuthenticated ? "1" : "0",
                    "identified": session.isIdentified ? "1" : "0",
                ])
            await finishWithReason("session_start_timeout")
        }

        private func handleControlTimeout() async {
            controlTimeoutTimer = nil
            guard !stopped, !session.isControlConnected else { return }
            notes?.note(
                "carplay.iap2.control_connect_timeout",
                [
                    "linked": session.isLinked ? "1" : "0",
                    "auth": session.isAuthenticated ? "1" : "0",
                    "identified": session.isIdentified ? "1" : "0",
                    "requested": session.hasRequestedSession ? "1" : "0",
                    "accepted": everControlAccepted ? "1" : "0",
                ])
            await finishWithReason("control_connect_timeout")
        }

        private func readLoop(_ incoming: AsyncStream<Data>) async {
            for await chunk in incoming {
                if stopped || Task.isCancelled { return }
                let output = session.receive(
                    chunk, signer: signer, localAddress: currentLocalAddress?())
                if !output.outboundFrames.isEmpty {
                    guard await sendAll(output.outboundFrames) else { return }
                }
                for event in output.events {
                    switch event {
                    case .presenceReceived:
                        notes?.note("carplay.iap2.presence", [:])
                    case .linkEstablished(let sid):
                        notes?.note("carplay.iap2.linked", ["session": "\(sid)"])
                    case .messageReceived(let id, let bytes):
                        notes?.note(
                            "carplay.iap2.msg",
                            ["dir": "in", "id": Self.hexID(id), "bytes": "\(bytes)"])
                    case .messageSent(let id, let bytes):
                        notes?.note(
                            "carplay.iap2.msg",
                            ["dir": "out", "id": Self.hexID(id), "bytes": "\(bytes)"])
                    case .authenticated:
                        notes?.note("carplay.iap2.authenticated", [:])
                    case .identified:
                        notes?.note("carplay.iap2.identified", [:])
                    case .carPlayAvailable(let statuses):
                        var fields = [DiagnosticNote.Field("transports", "\(statuses.count)")]
                        if !statuses.isEmpty {
                            let summary = statuses.map { status in
                                "\(status.groupID)=\(status.state.map(String.init) ?? "none")"
                            }.joined(separator: ",")
                            fields.append(DiagnosticNote.Field("states", summary))
                            let shapes = statuses.compactMap { status -> String? in
                                guard !status.paramShapes.isEmpty else { return nil }
                                return "\(status.groupID)[\(status.paramShapes)]"
                            }.joined(separator: ";")
                            if !shapes.isEmpty {
                                fields.append(DiagnosticNote.Field("shapes", shapes))
                            }
                        }
                        notes?.record(
                            DiagnosticNote(topic: "carplay.iap2.carplay_available", fields: fields))
                    case .sessionRequested:
                        startTimeoutTimer?.cancel()
                        startTimeoutTimer = nil
                        scheduleStartSessionRetries()
                        scheduleAutoReassociateIfNeeded()
                        // 请手机来连的那一句发出去了：上头给「不带凭据的试投」掐表是从这一下起算的。排在那一笔记录
                        // 之前：读取记录的一方看到那一笔时，这一下已经报出去了——手机
                        // 连进来的那一下（`phoneHasConnected`）不会抢在它前头。
                        updateActivity { $0.hasAskedPhone = true }
                        if let wifi {
                            notes?.note(
                                "carplay.iap2.session_requested",
                                [
                                    "wifi": "1",
                                    "secured": wifi.password.isEmpty ? "0" : "1",
                                    "channel": "\(wifi.channel)",
                                    "address": localAddressKind.rawValue,
                                    "network": IAP2SameDeviceActivator.diagnosticNetworkValue(
                                        for: wifi.ssid),
                                ])
                        } else {
                            notes?.note(
                                "carplay.iap2.session_requested",
                                ["wifi": "0", "address": localAddressKind.rawValue])
                        }
                    case .failed(let reason):
                        let code = reason.reasonCode
                        var fields = [DiagnosticNote.Field("reason", code)]
                        if case .identificationRejected(let paramIDs) = reason, !paramIDs.isEmpty {
                            let formatted = paramIDs.map(Self.hexParamID).joined(separator: ",")
                            fields.append(DiagnosticNote.Field("params", formatted))
                        }
                        notes?.record(DiagnosticNote(topic: "carplay.iap2.failed", fields: fields))
                        await finishWithReason(code)
                        return
                    }
                }
            }
            if !stopped {
                notes?.note("carplay.iap2.transport_closed", [:])
                await finishWithReason("transport_closed")
            }
        }

        private static func hexID(_ id: UInt16) -> String {
            "0x" + hexParamID(id)
        }

        private static func hexParamID(_ id: UInt16) -> String {
            let raw = String(id, radix: 16, uppercase: true)
            return raw.count < 4 ? String(repeating: "0", count: 4 - raw.count) + raw : raw
        }

        private func sendAll(_ frames: [Data]) async -> Bool {
            for frame in frames {
                guard !stopped else { return false }
                do {
                    try await transport.send(frame)
                } catch {
                    let code = CarPlayDiagnosticCode.classify(error)
                    notes?.note("carplay.iap2.send_failed", ["code": code])
                    await finishWithReason("transport_send_failed")
                    return false
                }
            }
            return true
        }

        private func finishWithReason(_ reason: String) async {
            guard !stopped else { return }
            endingBox.set(
                CarPlaySameDeviceSource.classifyEnding(
                    reason: reason,
                    linked: session.isLinked,
                    authenticated: session.isAuthenticated,
                    identified: session.isIdentified,
                    controlAccepted: everControlAccepted,
                    hasWiFiCredentials: wifi != nil,
                    usesPersonalHotspot: usesPersonalHotspot))
            continuation.yield(.ended(reason: reason))
            // 重请超时、名称不匹配或步 B 等重连超时即将结束会话：保留对应 activity，避免在到点与 cast.end 之间的几十毫秒里
            // 闪回「正在投屏」或放开编排器闪出「等待网络连接」。
            await deactivateInternal(
                preserveRecallingPhone: reason == "control_reconnect_timeout",
                preserveReconnectingWiFi: reason == "wifi_rejoin_timeout"
                    || reason == "wifi_rejoin_timeout_on_car_wifi"
                    || reason == "wifi_rejoin_timeout_on_same_car_wifi"
                    || reason == "wifi_switch_timeout"
                    || reason == "wifi_name_mismatch")
        }
    }
}

/// 单链重试调度器：把绝对偏移时刻表（如 3 / 6 / 9 s）拆成相邻差值（3 / 3 / 3 s），
/// 每次只挂一只定时器；当前一只到点后再挂下一只。无挂起时触发时刻与原表一字不差；iOS 进程挂起
/// 超过 10 秒再醒来时，同毫秒最多触发 1 次，后续仍按步进差值延后，不并发连发多条 `0x4301`。
private final class StartSessionRetryChain: @unchecked Sendable {
    private let clock: any TimeSource
    private let deltas: [TimeSpan]
    private let onFire: @Sendable (Int) -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var activeToken: (any CancelToken)?

    init(
        clock: any TimeSource,
        delays: [TimeSpan],
        onFire: @escaping @Sendable (Int) -> Void
    ) {
        self.clock = clock
        self.onFire = onFire
        let sorted = delays.sorted()
        var steps: [TimeSpan] = []
        steps.reserveCapacity(sorted.count)
        var previousNanos: Int64 = 0
        for delay in sorted {
            let target = max(delay.nanos, previousNanos)
            steps.append(TimeSpan(nanos: target - previousNanos))
            previousNanos = target
        }
        self.deltas = steps
    }

    deinit {
        activeToken?.cancel()
    }

    func start() {
        guard !deltas.isEmpty else { return }
        arm(index: 0)
    }

    func cancel() {
        let token: (any CancelToken)? = lock.withLock {
            cancelled = true
            let current = activeToken
            activeToken = nil
            return current
        }
        token?.cancel()
    }

    private func arm(index: Int) {
        let alreadyCancelled = lock.withLock { cancelled }
        guard !alreadyCancelled else { return }
        let token = clock.schedule(after: deltas[index]) { [weak self] in
            self?.fire(index: index)
        }
        let shouldCancel = lock.withLock { () -> Bool in
            if cancelled { return true }
            activeToken = token
            return false
        }
        if shouldCancel {
            token.cancel()
        }
    }

    private func fire(index: Int) {
        let proceed = lock.withLock { () -> Bool in
            guard !cancelled else { return false }
            activeToken = nil
            return true
        }
        guard proceed else { return }
        if index + 1 < deltas.count {
            arm(index: index + 1)
        }
        onFire(index + 1)
    }
}
