// [裁:CarPlay同机 开始]
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation

#if CASTLINK_EXPERIMENTAL_CARPLAY
import CarPlaySameDevice
import CarPlaySameDeviceApple
#endif

/// 同机车载界面内容源在组合根里的唯一注册入口。
///
/// 只有打开 `CASTLINK_EXPERIMENTAL_CARPLAY` 的构建才有（整块可裁；工程里的 CastLink 目标是打开的）。
/// 没有运行期开关，也不看配件身份在不在：总是注册。配件身份是打包时放进安装包的
/// （`Tools/xcode/embed-identity.sh`，没带齐、带的不是一套就打不出包），所以装得上的 App 按说一定读得到；
/// 万一读不到，点投屏时内容源自己报「没能开始」，原因在诊断的 `carplay.identity` 里。
enum ExperimentalCarPlayRegistration {
    #if CASTLINK_EXPERIMENTAL_CARPLAY
    /// 配件身份的三个文件所在的目录：安装包里的 `AccessoryIdentity/`，打包时从仓库之外的目录放进来的。
    static let identityDirectory: URL = (Bundle.main.resourceURL ?? Bundle.main.bundleURL)
        .appendingPathComponent("AccessoryIdentity", isDirectory: true)

    /// 安装包是否带着 `AccessoryIdentity/` 目录：带证书构建为 true（定死用包内，绝不退到钥匙串）；
    /// 不带证书构建（`CASTLINK_EMBED_IDENTITY=NO`）为 false，转走用户导入的钥匙串项。
    static let bundleCarriesIdentity: Bool = FileManager.default.fileExists(atPath: identityDirectory.path)

    /// 第一次用到时读一次，之后不变。
    static let identity = FileCarPlayIdentity(directory: identityDirectory)

    /// 不带证书构建的用户导入配件证书钥匙串存储（仅在 `!bundleCarriesIdentity` 时访问）。
    static let importedIdentityStore = KeychainAccessoryIdentityStore()
    #endif

    /// 安装未捕获 Objective-C 异常记录器，写盘后原样交还系统默认处理函数。
    static func installExceptionRecorder(
        notes: any DiagnosticNotes, flush: @escaping @Sendable () -> Void
    ) {
        #if CASTLINK_EXPERIMENTAL_CARPLAY && canImport(ObjectiveC)
        UncaughtExceptionRecorder.install(notes: notes, flush: flush)
        #else
        _ = (notes, flush)
        #endif
    }

    /// 本机钥匙串 Wi‑Fi 凭证库（仅本机、不同步，与设置界面共用同一个实例）。每台接收端各记各的。
    static func makeCarWiFiVault(notes: (any DiagnosticNotes)?) -> CarWiFiVault? {
        #if CASTLINK_EXPERIMENTAL_CARPLAY && canImport(Security)
        let keychain = KeychainCarPlayPairingIdentityStorage(service: "com.castlink.carplay.wifi")
        return CarWiFiVault(
            storage: CarWiFiSecretStorage(
                read: { try keychain.read() },
                write: { try keychain.write($0) },
                delete: { try keychain.delete() }),
            notes: notes)
        #else
        _ = notes
        return nil
        #endif
    }

    /// 控制器查询「配件证书此刻是什么情形」的同步口子：
    /// - 带证书的包恒答 `.bundled`，不碰钥匙串；
    /// - 包里目录坏了答 `.missing`，不退到钥匙串；
    /// - 不带证书的包只查钥匙串属性，私钥不进内存。
    static func makeAccessoryIdentityStatusProvider() -> (@Sendable () -> AccessoryIdentityStatus)? {
        #if CASTLINK_EXPERIMENTAL_CARPLAY
        return {
            AccessoryIdentityOrigin.status(
                bundled: Self.identity, bundleCarriesIdentity: Self.bundleCarriesIdentity,
                imported: Self.importedIdentityStore)
        }
        #else
        return nil
        #endif
    }

    /// 界面导入 / 更换 / 移除配件证书的口子（仅不带证书的包提供；带证书的包返回 nil，界面不出现导入入口）。
    static func makeCertificateImporter(notes: (any DiagnosticNotes)?) -> (any AccessoryIdentityImporting)? {
        #if CASTLINK_EXPERIMENTAL_CARPLAY
        guard !Self.bundleCarriesIdentity else { return nil }
        return AccessoryIdentityImporter(store: Self.importedIdentityStore, notes: notes)
        #else
        _ = notes
        return nil
        #endif
    }

    /// App 启动时调一次。
    ///
    /// - Parameters:
    ///   - notes: 现场诊断记录。身份有没有、配对身份的来历、配件通道每一步走到哪，都记在这里（只记步骤和类别，
    ///     不记内容）。
    ///   - localAddresses: 本机现在有哪些地址；每次投屏开始时现取，四个监听口收连接时也现问。
    ///   - carWiFi: 本机钥匙串 Wi‑Fi 凭证库；每次投屏按这一次的接收端现读一次（这一台没记过就不带，不拿别的
    ///     接收端的去试），仅在连着 Wi‑Fi 且非热点时带进 0x4301。
    ///   - wifiOverride: 调试启动参数给的 Wi‑Fi（不落盘）：给了它，这个进程里投哪一台都带它，不读存着的。
    ///   - experiments: 设置里「实验功能」那一组此刻拨成了什么（`Experiments`）：每次投屏现读，下一次投屏就算数，
    ///     正式签名的包里也认。对应的调试启动参数开了的照旧开着（参数盖得过开关）。
    static func makeSourceOption(
        notes: (any DiagnosticNotes)?, clock: any TimeSource, localAddresses: any LocalAddressProvider,
        store: (any KeyValueStore)? = nil,
        carWiFi: CarWiFiVault? = nil, wifiOverride: CarWiFiCredentials? = nil,
        experiments: CurrentExperiments? = nil
    ) -> SourceOption? {
        #if CASTLINK_EXPERIMENTAL_CARPLAY
        let identity = Self.identity
        let bundleCarriesIdentity = Self.bundleCarriesIdentity
        if bundleCarriesIdentity {
            identity.note(to: notes)
        }
        // 压缩声音的解码器各试建一次，记一笔 `carplay.audio.decoders`（只记不挡）：这部手机的系统上建不建得出，
        // 启动时就知道，不用等手机连进来、要到那一路声音的时候。
        CarPlayAudioDecoderProbe.note(AppleCarPlayAudioDecoderFactory(), to: notes)
        // 配对身份（设备地址、配对标识、配件长期密钥、认得的手机）存在钥匙串里，一次运行建一个、每次投屏共用：
        // 手机配过一次对之后，下次来认得出是同一台配件。读不到、存不进时它自己退到「只在内存里」，并记进诊断。
        let pairing = CarPlayPairingIdentityStore(
            storage: KeychainCarPlayPairingIdentityStorage(), notes: notes)
        // 四个监听口只收本机来的连接：同机投屏，来连的只该是这部手机自己。接了配件认证之后尤其要有这道门，
        // 不然同一个网络里谁连上来都能让它拿证书签名。
        let onlyThisPhone = PeerAdmissions.thisDevice(localAddresses)
        let lastReportedWiFi = store.map { CarPlayLastReportedWiFiStore(store: $0) }
        return SourceOption(id: SourceID("carplay.same-device")) { (request: SourceRequest) in
            #if DEBUG
            let debugChannel: UInt8 = {
                guard let parsed = Self.debugUInt8Argument("-CastLinkWiFiChannel"),
                    (0...196).contains(parsed)
                else { return 36 }
                return parsed
            }()
            let debugSecurityType = Self.debugUInt8Argument("-CastLinkWiFiSecurityType")
            let debugLocalAddress = Self.debugStringArgument("-CastLinkIAP2LocalAddress")
            let debugTransportType =
                Self.debugUInt8Argument("-CastLinkIAP2TransportType")
                ?? IAP2SameDeviceActivator.wifiTransportType
            let debugConnectionType = Self.debugUInt8Argument("-CastLinkIAP2ConnectionType")
            let debugAutoReassociate = !ProcessInfo.processInfo.arguments.contains(
                "-CastLinkNoAutoReassociate")
            let debugDropPhoneAfter = Self.debugPositiveSecondsArgument("-CastLinkDropPhoneAfter")
            var debugConfig = Self.debugDisplayConfig(notes: notes)
            #else
            let debugChannel: UInt8 = 36
            let debugSecurityType: UInt8? = nil
            let debugLocalAddress: String? = nil
            let debugTransportType = IAP2SameDeviceActivator.wifiTransportType
            let debugConnectionType: UInt8? = nil
            let debugAutoReassociate = true
            let debugDropPhoneAfter: TimeSpan? = nil
            var debugConfig = CarPlaySameDeviceConfig()
            #endif
            // 「实验功能」那一组里归这个内容源的几项：只往「开」的方向配，上面调试启动参数开了的不会被它关掉。
            // 这一遍开着哪几项，控制器记在 `experiments.on at=cast` 里。
            if let experiments {
                if experiments.isOn(Experiments.audioFeedbackV2) {
                    debugConfig.usesStandardAudioFeedback = true
                }
                if experiments.isOn(Experiments.videoBackpressure) {
                    debugConfig.enablesVideoBackpressure = true
                }
                if experiments.isOn(Experiments.siriCarMic) {
                    debugConfig.enablesSiriMicrophoneUplink = true
                    debugConfig.forwardsSiriAudio = true
                }
            }
            // 这一遍的声音经不经投屏走（`request.carriesAudio`——设置里「投屏时传输声音」在开投那一刻的值，
            // 控制器带过来的；关着的不向手机报投屏音频）。配成了什么记在 `carplay.same_device.started` 里。
            debugConfig.applyAudioSwitches(leavesAudioToThePhone: !request.carriesAudio)
            debugConfig.initialNightMode = request.startsInNightMode
            // 每次投屏按这一次的接收端现读一次凭证，内存不长期留密码；每次记一笔固定的状态词（存着 / 没存过 /
            // 调试参数盖过的 / 读不出来），绝不记错误文本或凭证。
            // 蓝牙一键开投的那一次带着车机刚给的那一组（`wifiForThisCast`）：用它，手机这才会去连车机的网。
            // 「不带凭据、只请手机来连」的那一次试投（`probesWithoutCredentials`）：带试投那一组（系统会整个忽略），
            // 不查存着的；下面不自动重关联、不给上次报过的 Wi‑Fi 那份记录（护栏不拦它，试投的名称不进网段表）。
            let probing = CarWiFiForCast.probes(request, override: wifiOverride, notes: notes)
            let wifi =
                probing
                ? IAP2WiFiParameters.probe(channel: debugChannel)
                : CarWiFiForCast.credentials(
                    for: request.receiverKey, in: carWiFi, forThisCast: request.wifiForThisCast,
                    override: wifiOverride, notes: notes
                ).flatMap {
                    try? IAP2WiFiParameters(
                        ssid: $0.networkName, password: $0.password, channel: debugChannel,
                        securityType: debugSecurityType)
                }
            // 每次投屏造一个新的：配件通道只能用一次，本机地址也可能变了；不带证书的包每次现从钥匙串取。
            let chosen = AccessoryIdentityOrigin.resolveForCast(
                bundled: identity, bundleCarriesIdentity: bundleCarriesIdentity,
                imported: { ImportedCarPlayIdentity.resolve(from: Self.importedIdentityStore) },
                notes: notes)
            return AppleCarPlaySameDevice.makeSource(
                identity: AppleCarPlaySameDevice.Identity(store: chosen.store, signer: chosen.signer),
                localAddresses: localAddresses.currentAddresses(), clock: clock,
                notes: notes, wifi: wifi, localAddressOverride: debugLocalAddress,
                liveLocalAddresses: { localAddresses.currentAddresses() },
                lastReportedWiFi: probing ? nil : lastReportedWiFi,
                autoReassociate: debugAutoReassociate && !probing,
                dropPhoneAfter: debugDropPhoneAfter,
                transportType: debugTransportType, connectionType: debugConnectionType,
                pairing: pairing, peerAdmission: onlyThisPhone,
                receiverEndpoint: request.receiverEndpoint, joinsWiFiFirst: request.joinsWiFiFirst,
                allowsWiFiSwitch: request.allowsWiFiSwitch && !probing,
                base: debugConfig)
        }
        #else
        _ = (notes, clock, localAddresses, store, carWiFi, wifiOverride)
        return nil
        #endif
    }

    /// 用户在热点表单重新保存了该 SSID：清掉上次连成时记下的旧网段，防止热点更换网段后误拦。
    static func forgetRememberedWiFiSubnet(_ networkName: String, in store: (any KeyValueStore)?) {
        #if CASTLINK_EXPERIMENTAL_CARPLAY
        guard let store else { return }
        CarPlayLastReportedWiFiStore(store: store).forgetSubnet(for: networkName)
        #else
        _ = (networkName, store)
        #endif
    }

    #if CASTLINK_EXPERIMENTAL_CARPLAY && DEBUG
    private static func debugDisplayConfig(notes: (any DiagnosticNotes)?) -> CarPlaySameDeviceConfig {
        var config = CarPlaySameDeviceConfig()
        let arguments = ProcessInfo.processInfo.arguments

        if let index = arguments.firstIndex(of: "-CastLinkPhysicalWidthMM") {
            let raw = index + 1 < arguments.count ? arguments[index + 1] : ""
            if let value = Double(raw), value.isFinite {
                if !CarPlaySameDeviceConfig.acceptsPhysicalWidthMM(value) {
                    notes?.note(
                        "debug.display",
                        ["param": "physicalMM", "status": "rejected", "reason": "out_of_range"])
                } else {
                    config.widthPhysicalMM = value
                    notes?.note(
                        "debug.display",
                        [
                            "param": "physicalMM", "status": "applied",
                            "value": CarPlaySameDeviceConfig.physicalMMText(value),
                        ])
                }
            } else {
                notes?.note(
                    "debug.display",
                    ["param": "physicalMM", "status": "rejected", "reason": "invalid"])
            }
        }

        if let index = arguments.firstIndex(of: "-CastLinkPhysicalHeightMM") {
            let raw = index + 1 < arguments.count ? arguments[index + 1] : ""
            if let value = Double(raw), value.isFinite {
                if !CarPlaySameDeviceConfig.acceptsPhysicalWidthMM(value) {
                    notes?.note(
                        "debug.display",
                        ["param": "physicalHeightMM", "status": "rejected", "reason": "out_of_range"])
                } else {
                    config.heightPhysicalMM = value
                    notes?.note(
                        "debug.display",
                        [
                            "param": "physicalHeightMM", "status": "applied",
                            "value": CarPlaySameDeviceConfig.physicalMMText(value),
                        ])
                }
            } else {
                notes?.note(
                    "debug.display",
                    ["param": "physicalHeightMM", "status": "rejected", "reason": "invalid"])
            }
        }

        if arguments.contains("-CastLinkNoSafeArea") {
            config.declaresSafeArea = false
            notes?.note("debug.display", ["param": "safeArea", "status": "applied", "value": "0"])
        }

        if arguments.contains("-CastLinkCornerMasks") {
            config.cornerMasks = true
            config.declaresSafeArea = false
            notes?.note("debug.display", ["param": "cornerMasks", "status": "applied", "value": "1"])
        }

        if arguments.contains("-CastLinkNoPhysicalSize") {
            config.declaresPhysicalSize = false
            notes?.note("debug.display", ["param": "physicalSize", "status": "applied", "value": "0"])
        }

        if arguments.contains("-CastLinkForwardVoiceAudio") {
            config.forwardsVoiceAudio = true
            notes?.note("debug.display", ["param": "voiceAudio", "status": "applied", "value": "1"])
        }

        if arguments.contains("-CastLinkCarMicUplink") {
            config.enablesMicrophoneUplink = true
            notes?.note("debug.display", ["param": "carMicUplink", "status": "applied", "value": "1"])
        }

        if arguments.contains("-CastLinkHotspotWithWiFi") {
            config.sendsWiFiInHotspot = true
            notes?.note("debug.display", ["param": "hotspotWithWiFi", "status": "applied", "value": "1"])
        }

        if arguments.contains("-CastLinkAudioFeedbackV2") {
            config.usesStandardAudioFeedback = true
            notes?.note(
                "debug.display", ["param": "audioFeedbackV2", "status": "applied", "value": "1"])
        }

        if arguments.contains("-CastLinkVideoBackpressure") {
            config.enablesVideoBackpressure = true
            notes?.note(
                "debug.display", ["param": "videoBackpressure", "status": "applied", "value": "1"])
        }

        if let index = arguments.firstIndex(of: "-CastLinkCarPlayFeatures") {
            let raw = index + 1 < arguments.count ? arguments[index + 1] : ""
            let items =
                raw
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if items.isEmpty {
                notes?.note(
                    "debug.display",
                    ["param": "features", "status": "rejected", "reason": "empty"])
            } else {
                config.enabledCarPlayFeatures = items
                notes?.note(
                    "debug.display",
                    [
                        "param": "features", "status": "applied",
                        "value": items.joined(separator: ","),
                    ])
            }
        }

        return config
    }

    private static func debugStringArgument(_ flag: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        let value = arguments[index + 1]
        return value.isEmpty ? nil : value
    }

    private static func debugUInt8Argument(_ flag: String) -> UInt8? {
        debugStringArgument(flag).flatMap(UInt8.init)
    }

    private static func debugPositiveSecondsArgument(_ flag: String) -> TimeSpan? {
        guard let raw = debugStringArgument(flag),
            let seconds = Double(raw),
            seconds.isFinite, seconds > 0, seconds <= 3600
        else { return nil }
        return TimeSpan(nanos: Int64((seconds * 1_000_000_000).rounded()))
    }
    #endif
}
// [裁:CarPlay同机 结束]
