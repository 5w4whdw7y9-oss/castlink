#if canImport(ObjectiveC) && canImport(Security) && canImport(AVFAudio)
import CarPlaySameDevice
import CastLinkPorts
import Foundation

/// 真机上的同机车载界面内容源是怎么装起来的：系统的配件通道（`CoreAccessoriesIAP2Transport`）+ 读身份文件的
/// 签名器（`KeychainCarPlayAuthSigner`）+ 系统的声音解码（`AppleCarPlayAudioDecoderFactory`），接到纯 Swift 的
/// 状态机上。App 的组合根只调这里，不自己拼。
public enum AppleCarPlaySameDevice {
    /// 监听口不限本机地址时端点里写的主机：真实的网络层见到它就在所有网卡上听，IPv4、IPv6 都听。
    static let everyInterface = "0.0.0.0"

    /// 真网络上用的配置：四个监听口都不限本机地址（所有网卡、IPv4 和 IPv6 都听），端口号沿用 `base` 里的。
    ///
    /// `CarPlaySameDeviceConfig` 默认的端点（`carplay-receiver:7000` 这些）是给仿真网络认的名字，真实的网络层
    /// 绑不上。
    ///
    /// 为什么不只开在告诉手机的那一个地址上（原来是那样）：参考实现的控制口就是不限地址的，同一个监听器上还
    /// 挂着广播；系统要是按广播解析出来的地址来连（可能是 IPv6，也可能是本机别的地址），只开在一个地址上
    /// 的话由内核直接拒掉，我们连一条记录都没有——头几遍真机「手机没来连」分不出是没来还是来错了地址。
    /// 谁能连进来由 `peerAdmission` 管（只收本机自己），在读任何字节之前按来源判，不收的每一条都留记录。
    /// 告诉手机来连哪个地址是另一回事（`liveIAP2(localAddress:)`），不受这里影响。
    public static func configuration(
        base: CarPlaySameDeviceConfig = CarPlaySameDeviceConfig()
    ) -> CarPlaySameDeviceConfig {
        var config = base
        config.controlEndpoint = endpoint(everyInterface, portOf: base.controlEndpoint, fallback: 7000)
        config.mediaEndpoint = endpoint(everyInterface, portOf: base.mediaEndpoint, fallback: 7100)
        config.eventEndpoint = endpoint(everyInterface, portOf: base.eventEndpoint, fallback: 7200)
        config.audioEndpoint = endpoint(everyInterface, portOf: base.audioEndpoint, fallback: 7300)
        return config
    }

    /// 手机在控制通道上要配件认证（`/auth-setup`）时怎么办。
    public enum AuthSetupAnswer: Sendable, Equatable {
        /// 用配件身份的签名器应答。正常就是这样。
        case signedByIdentity
        /// 不应答（手机收到的是「未实现」）。只在要对照「不接认证时停在哪」的时候用。
        case none
    }

    /// 这一次能装成什么样。
    enum Plan: Equatable {
        /// 没有配件身份：源一开始就报「没有配件身份」，不开任何口。
        case noIdentity
        /// 有身份，但本机没有可用的局域网地址：源一开始就报「触发不可用」，不开任何口。
        case noLocalAddress
        /// 都齐了：开口（不限本机地址），并告诉手机到这个地址来连。
        case live(SameDeviceLocalAddress.Choice)
    }

    /// 走 Wi‑Fi 路径时产品默认回连地址：真机实测 iOS 会直接连回 `127.0.0.1:7000`，
    /// 不依赖手机在 Wi‑Fi 上的 IP，手机尚未连上网时也能发出 `0x4301` 让系统自动加入。
    static let loopbackAddress = "127.0.0.1"

    /// - joinsWiFiFirst: 这一次是要手机**先去连**带着的那个 Wi‑Fi（蓝牙里车机刚给的热点，
    ///   `SourceRequest.joinsWiFiFirst`）。这时手机开着个人热点也不走热点那条路：走热点地址就不带 Wi‑Fi，
    ///   手机不会去连车机的网（真手机上没验过系统肯不肯从开着热点切过去）。
    static func plan(
        hasIdentity: Bool, localAddresses: [LocalAddress],
        hasWiFiCredentials: Bool = false, localAddressOverride: String? = nil,
        joinsWiFiFirst: Bool = false, allowsWiFiSwitch: Bool = false
    ) -> Plan {
        guard hasIdentity else { return .noIdentity }
        if let override = localAddressOverride, !override.isEmpty {
            return .live(
                SameDeviceLocalAddress.Choice(address: override, interfaceName: "override", kind: .other))
        }
        if let choice = SameDeviceLocalAddress.choose(among: localAddresses) {
            if choice.kind == .hotspot {
                guard joinsWiFiFirst || allowsWiFiSwitch, hasWiFiCredentials else { return .live(choice) }
                // 不算热点那一类：算了的话后面就按「用的是热点地址」办，Wi‑Fi 那一组不带出去。
                return .live(
                    SameDeviceLocalAddress.Choice(
                        address: loopbackAddress, interfaceName: choice.interfaceName, kind: .other))
            }
            if hasWiFiCredentials {
                return .live(
                    SameDeviceLocalAddress.Choice(
                        address: loopbackAddress, interfaceName: choice.interfaceName, kind: choice.kind))
            }
            return .live(choice)
        }
        if hasWiFiCredentials {
            return .live(
                SameDeviceLocalAddress.Choice(
                    address: loopbackAddress, interfaceName: "loopback", kind: .other))
        }
        return .noLocalAddress
    }

    /// 传给内容源的配件身份：一份状态加一个可有可无的签名器（包内读文件的与钥匙串导入的共用这一口子）。
    public struct Identity: Sendable {
        public let store: any CarPlayIdentityStore
        public let signer: (any CarPlayAuthSigner)?

        public init(store: any CarPlayIdentityStore, signer: (any CarPlayAuthSigner)?) {
            self.store = store
            self.signer = signer
        }

        public init(_ file: FileCarPlayIdentity) {
            self.store = file
            self.signer = file.signer
        }

        public init(_ imported: ImportedCarPlayIdentity) {
            self.store = imported
            self.signer = imported.signer
        }
    }

    /// 造一个内容源（包内读文件便捷入口，转发给通用 `Identity` 重载）。
    public static func makeSource(
        identity: FileCarPlayIdentity, localAddresses: [LocalAddress], clock: any TimeSource,
        notes: (any DiagnosticNotes)?, wifi: IAP2WiFiParameters? = nil,
        localAddressOverride: String? = nil,
        liveLocalAddresses: (@Sendable () -> [LocalAddress])? = nil,
        lastReportedWiFi: CarPlayLastReportedWiFiStore? = nil,
        autoReassociate: Bool = true,
        dropPhoneAfter: TimeSpan? = nil,
        transportType: UInt8 = IAP2SameDeviceActivator.wifiTransportType,
        connectionType: UInt8? = nil,
        pairing: CarPlayPairingIdentityStore? = nil,
        peerAdmission: (@Sendable (_ peerAddress: String?) -> Bool)? = nil,
        authSetup: AuthSetupAnswer = .signedByIdentity,
        receiverEndpoint: String? = nil,
        joinsWiFiFirst: Bool = false,
        allowsWiFiSwitch: Bool = false,
        base: CarPlaySameDeviceConfig = CarPlaySameDeviceConfig()
    ) -> CarPlaySameDeviceSource {
        makeSource(
            identity: Identity(identity), localAddresses: localAddresses, clock: clock, notes: notes,
            wifi: wifi, localAddressOverride: localAddressOverride, liveLocalAddresses: liveLocalAddresses,
            lastReportedWiFi: lastReportedWiFi, autoReassociate: autoReassociate,
            dropPhoneAfter: dropPhoneAfter, transportType: transportType, connectionType: connectionType,
            pairing: pairing, peerAdmission: peerAdmission, authSetup: authSetup,
            receiverEndpoint: receiverEndpoint, joinsWiFiFirst: joinsWiFiFirst,
            allowsWiFiSwitch: allowsWiFiSwitch, base: base)
    }

    /// 造一个内容源。每次投屏造一个新的：配件通道只能用一次，本机地址也可能变了。
    ///
    /// - 没有可用的本机地址时另记一笔 `carplay.same_device.no_local_address`（源自己只会报「触发不可用」）。
    /// - 都齐了时记一笔 `carplay.same_device.local_address`：这次用的是哪一类地址（热点 / Wi‑Fi / 别的）和
    ///   网卡名，不记地址本身。读诊断时靠它知道这一次走的是哪条路。
    /// - `wifi`：手机当前所在 Wi‑Fi 的名称、密码、信道，带进发起会话的报文；用的是热点地址时不带。
    ///   不给就不带。密码只在内存里经手，这里不记、不存。
    /// - `pairing`：配对身份的保管（设备地址、配对标识、配件长期密钥、认得的手机）。给了就用它那一份身份，
    ///   手机配上对时由它记下来；不给就用 `base` 里的（每次一把新密钥，手机下次来认不出我们）。
    /// - `peerAdmission`：四个监听口按来源地址收连接的判断（就是内核里的 `PeerAdmission`，这里写成它的原样，
    ///   免得这个模块为一个类型名多依赖一层）。同机投屏只该收本机来的。不给就谁都收。
    /// - `authSetup`：手机要配件认证时怎么办，见 `AuthSetupAnswer`。
    /// - `joinsWiFiFirst`：这一次要手机先去连 `wifi` 那个网络（蓝牙一键开投），见 `plan`。
    public static func makeSource(
        identity: Identity, localAddresses: [LocalAddress], clock: any TimeSource,
        notes: (any DiagnosticNotes)?, wifi: IAP2WiFiParameters? = nil,
        localAddressOverride: String? = nil,
        liveLocalAddresses: (@Sendable () -> [LocalAddress])? = nil,
        lastReportedWiFi: CarPlayLastReportedWiFiStore? = nil,
        autoReassociate: Bool = true,
        dropPhoneAfter: TimeSpan? = nil,
        transportType: UInt8 = IAP2SameDeviceActivator.wifiTransportType,
        connectionType: UInt8? = nil,
        pairing: CarPlayPairingIdentityStore? = nil,
        peerAdmission: (@Sendable (_ peerAddress: String?) -> Bool)? = nil,
        authSetup: AuthSetupAnswer = .signedByIdentity,
        receiverEndpoint: String? = nil,
        joinsWiFiFirst: Bool = false,
        allowsWiFiSwitch: Bool = false,
        base: CarPlaySameDeviceConfig = CarPlaySameDeviceConfig()
    ) -> CarPlaySameDeviceSource {
        // 配对身份先填进配置：后面不管走哪条路，源拿到的都是同一份。
        let base = pairing?.configuration(from: base) ?? base
        switch plan(
            hasIdentity: identity.signer != nil, localAddresses: localAddresses,
            hasWiFiCredentials: wifi != nil, localAddressOverride: localAddressOverride,
            joinsWiFiFirst: joinsWiFiFirst, allowsWiFiSwitch: allowsWiFiSwitch)
        {
        case .noIdentity:
            return CarPlaySameDeviceSource(identityStore: identity.store, config: base)
        case .noLocalAddress:
            notes?.note("carplay.same_device.no_local_address", ["candidates": "\(localAddresses.count)"])
            return CarPlaySameDeviceSource(
                identityStore: identity.store, activator: UnavailableActivator(reason: "no_local_ipv4"),
                config: base)
        case .live(let choice):
            guard let signer = identity.signer else {
                return CarPlaySameDeviceSource(identityStore: identity.store, config: base)
            }
            notes?.note(
                "carplay.same_device.local_address",
                ["kind": choice.kind.rawValue, "interface": choice.interfaceName])
            var config = configuration(base: base)
            config.usesPersonalHotspot = choice.kind == .hotspot
            let answer: (@Sendable (Data) throws -> Data)? =
                authSetup == .signedByIdentity ? CarPlayAuthSetupResponder(signer: signer).handler : nil
            let currentWiFiAddress: (@Sendable () -> String?)?
            let currentLocalAddress: (@Sendable () -> String?)?
            if let fetch = liveLocalAddresses {
                currentWiFiAddress = {
                    guard let picked = SameDeviceLocalAddress.choose(among: fetch()),
                        picked.kind == .wifi
                    else { return nil }
                    return picked.address
                }
                if localAddressOverride == nil, choice.address != loopbackAddress {
                    currentLocalAddress = { SameDeviceLocalAddress.choose(among: fetch())?.address }
                } else {
                    currentLocalAddress = nil
                }
            } else {
                currentWiFiAddress = nil
                currentLocalAddress = nil
            }
            let addressKind: IAP2SameDeviceActivator.LocalAddressKind
            if let override = localAddressOverride, !override.isEmpty {
                addressKind = .override
            } else if choice.kind == .hotspot {
                addressKind = .hotspot
            } else if choice.address == loopbackAddress {
                addressKind = .loopback
            } else {
                addressKind = .lan
            }
            let onReceiversWiFi = SameDeviceLocalAddress.receiverIsOnCurrentWiFi(
                endpoint: receiverEndpoint, among: localAddresses)
            let timings = IAP2SameDeviceActivator.Timings.forSameDevice(
                autoReassociate: autoReassociate, joinsWiFiFirst: joinsWiFiFirst,
                receiverIsOnCurrentWiFi: onReceiversWiFi, allowsWiFiSwitch: allowsWiFiSwitch)
            let routeProbe = makeRouteProbe(
                receiverEndpoint: receiverEndpoint,
                fetchLocalAddresses: liveLocalAddresses ?? { localAddresses })
            return CarPlaySameDeviceSource.liveIAP2(
                identityStore: identity.store,
                transport: CoreAccessoriesIAP2Transport(
                    preferredConnectionType: connectionType, trace: trace(to: notes)),
                transportType: transportType,
                signer: signer, localAddress: choice.address, localAddressKind: addressKind,
                wifi: wifi, clock: clock,
                timings: timings, currentWiFiAddress: currentWiFiAddress,
                currentLocalAddress: currentLocalAddress, lastReportedWiFi: lastReportedWiFi,
                config: config,
                authSetup: answer, onPairing: pairing?.onPairing, peerAdmission: peerAdmission,
                audioDecoderFactory: AppleCarPlayAudioDecoderFactory(),
                audioEncoderFactory: AppleCarPlayAudioEncoderFactory(),
                dropPhoneAfter: dropPhoneAfter, routeProbe: routeProbe, notes: notes)
        }
    }

    private static func makeRouteProbe(
        receiverEndpoint: String?,
        fetchLocalAddresses: @escaping @Sendable () -> [LocalAddress]
    ) -> CarPlaySameDeviceSource.RouteProbeStarter? {
        #if canImport(Network)
        guard let target = SameDeviceRouteProbeRecord.parseEndpoint(receiverEndpoint) else { return nil }
        return { notes in
            let probe = WiFiRouteProbe(
                host: target.host, port: target.port, timeout: SameDeviceRouteProbeRecord.defaultTimeout
            ) { report in
                SameDeviceRouteProbeRecord.record(
                    outcome: routeProbeOutcome(report.outcome),
                    milliseconds: report.milliseconds,
                    localAddresses: fetchLocalAddresses(),
                    to: notes)
            }
            probe.start()
            return { probe.cancel() }
        }
        #else
        _ = (receiverEndpoint, fetchLocalAddresses)
        return nil
        #endif
    }

    #if canImport(Network)
    private static func routeProbeOutcome(_ outcome: WiFiRouteProbe.Outcome)
        -> SameDeviceRouteProbeRecord.Outcome
    {
        switch outcome {
        case .answered(let localAddress, let interface):
            return .answered(localAddress: localAddress, interface: interface)
        case .unsatisfied:
            return .unsatisfied
        case .timedOut:
            return .timedOut
        case .failed:
            return .failed
        case .notAsked:
            return .notAsked
        case .cancelled:
            return .cancelled
        }
    }
    #endif

    /// 配件通道那一层的记录接到诊断上。字段按名字排好再写，同样的事每次写出来一个样。
    static func trace(to notes: (any DiagnosticNotes)?) -> CoreAccessoriesIAP2Transport.Trace? {
        guard let notes else { return nil }
        return { topic, fields in
            let ordered = fields.sorted { $0.key < $1.key }.map { DiagnosticNote.Field($0.key, $0.value) }
            notes.record(DiagnosticNote(topic: topic, fields: ordered))
        }
    }

    private static func endpoint(
        _ address: String, portOf original: TransportEndpoint, fallback: UInt16
    ) -> TransportEndpoint {
        let port = original.id.components(separatedBy: ":").last.flatMap(UInt16.init) ?? fallback
        return TransportEndpoint("\(address):\(port)")
    }
}
#endif
