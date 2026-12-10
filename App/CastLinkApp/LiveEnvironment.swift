import AppleMedia
import AppleNetworking
import BrowserReceiver
import CarLifeSink
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import EasyConnSink
import Foundation
import PosixNetworking
import SystemRuntime

/// 组合根：App 里唯一同时认识真实适配器与协议插件的地方。界面、AppCore 与插件都只认端口。
///
/// 屏幕投影整条已经随「全面转 CarPlay」删掉了；App 里现在的内容源是同机车载界面（可整块裁，
/// 没有运行期开关，总是接；配件身份打包时放进安装包）。接收端协议（亿连 / 浏览器 / CarLife）不变。
///
/// 三种接收端协议都接，顺序就是设置里「投屏协议」那一栏的顺序（EasyConn、CL、浏览器）；用哪一种由那一栏决定，
/// 控制器只查找选定的那一种，没选 CL 时它什么也不做。CL 的设备列表要数据报端口（`datagrams`）：
/// 有它才有「自动查找」和按地址列出的车机。CL 不放进手动连接：它有「自动查找」，按地址找要知道它固定的端口。
enum LiveEnvironment {
    /// 浏览器接收端监听的端口，与 `castlink-preview serve` 的默认一致。
    static let browserReceiverPort: UInt16 = 8080
    /// 手动连接里可选的协议：要在网络上找的那几种。
    static let manualProtocols = [SinkID("easyconn.reverse")]

    /// 蓝牙里听到的车机走哪一种投屏协议：亿连（在蓝牙里交热点名称密码的是车机上的亿连应用）。
    static let bluetoothCarProtocol = SinkID("easyconn.reverse")
    /// 蓝牙一键开投报给车机的手机种类：1。车机把不是 0 的当苹果手机，开自己的热点让手机来连；0 会让车机
    /// 等手机开热点，不用。
    static let bluetoothPhoneType = 1

    /// 用户点了首页「蓝牙听到车机」那一行之后照什么问（`BluetoothCarConnector`）：报身份、请车机准备热点、
    /// 「还在办」就再问（脚本在 `EasyConnBluetoothProbeScript` 里）。报给车机的手机标识用安装时随机生成的
    /// 那一个——和 Wi‑Fi 那一路报的是同一个。
    ///
    /// - answered: 车机对「请建网」有了最后的回答时叫一次；名称密码只经这一条路交出来，不进记录。
    static func bluetoothConnectScript(
        answered: @escaping @Sendable (BluetoothCarNetworkAnswer) -> Void
    ) -> BluetoothProbeScript? {
        guard let store = UserDefaultsKeyValueStore() else { return nil }
        return EasyConnBluetoothProbeScript.make(
            phoneType: bluetoothPhoneType, phoneID: installIdentifier(store: store), requestsBuildNet: true,
            answered: answered)
    }

    #if DEBUG
    /// 预约的那一次蓝牙探测照什么问（`CastLinkApp.probeBluetoothIfBooked`）：问哪几句、怎么读回答、用哪两个特征，
    /// 出处同上。只记录，不往外交名称密码。
    ///
    /// - phoneType: 报给车机的手机种类，预约时给的。
    /// - buildsNetwork: 除了问车机的能力，还要不要请它建网。那一句不是只读的（车机可能自己开热点、换直连），
    ///   预约时点了名才是 true。
    static func bluetoothProbeScript(phoneType: Int, buildsNetwork: Bool) -> BluetoothProbeScript? {
        guard let store = UserDefaultsKeyValueStore() else { return nil }
        return EasyConnBluetoothProbeScript.make(
            phoneType: phoneType, phoneID: installIdentifier(store: store), requestsBuildNet: buildsNetwork)
    }
    #endif

    /// - Parameters:
    ///   - notes: 插件与编排器「记一笔」记到哪里：App 的现场诊断记录。
    ///   - carWiFi: 本机钥匙串 Wi‑Fi 凭证库，与设置界面共用同一个实例。
    ///   - wifiOverride: 调试启动参数给的 Wi‑Fi：这一个进程里投哪一台都带它，不看存着的（见
    ///     `CastLinkApp.seedCarWiFiIfAsked`）。平常为 nil。
    ///   - testPicture: 调试用：内容源换成一幅会动的测试画面（`TestPictureSource`，经手机上的真编码器），
    ///     不接车载界面。车载界面要手机的系统先来连才有画面；这一步通之前，拿它看下游——编码器、三种
    ///     接收端、真车机——在真机上通不通。
    static func make(
        sources: [SourceOption] = [], notes: (any DiagnosticNotes)? = nil, carWiFi: CarWiFiVault? = nil,
        wifiOverride: CarWiFiCredentials? = nil, testPicture: Bool = false, startsSourceEarly: Bool = true
    ) -> CastEnvironment {
        let addresses = SystemLocalAddresses()
        let clock = SystemClock()
        let random = SystemRandom()
        let runtime = RuntimeEnv(
            clock: clock, random: random, fabric: transportFabric(notes: notes),
            connectivity: connectivityMonitor(addresses: addresses, clock: clock, notes: notes),
            serviceBrowser: DNSSDServiceBrowser(notes: notes),
            serviceAdvertiser: DNSSDServiceAdvertiser(), videoEncoders: VTVideoEncoderFactory(),
            datagrams: PosixDatagramFabric(), localAddresses: addresses, notes: notes)
        // 设置与「上次的车机」放在 App 自己的存储里。
        guard let store = UserDefaultsKeyValueStore() else {
            preconditionFailure("UserDefaults.standard 不可用")
        }
        // 设置里「实验功能」那一组此刻拨成了什么：控制器读出存档、每次改动时往里放（最下面接的
        // `experimentsChanged`），下面的接收端和内容源用的时候现读——所以拨了不用重开 App。
        let experiments = CurrentExperiments()
        // 车机反连手机的监听口开在所有网卡上：车机可能在热点网段，也可能在同一个 Wi‑Fi 里。
        // 邀请先钉在和车机同网段的那块网卡上，连不通再放开；反连只认被邀请的那个地址。
        let easyConn = easyConnOptions(notes: notes)
        var sinks: [any ProjectionSink] = [
            EasyConnReverseSink(
                phoneHost: "0.0.0.0",
                // 这一项和下面的 `ignoresActivation` 是「实验功能」里的两项：接收端每次开投现算这一句，所以读的是那
                // 一刻的开关。调试启动参数开了的一直算开着。
                // 「投屏时传输声音」关着开的投要请车机切到蓝牙音乐（`0x20210`）：不在这里接——控制器在开投那一刻
                // 拿这个宿造一份知道这件事的去连（`AudioLeftToPhoneAware`，`CastPipeline.limited`）。
                quietAfterSilence: experiments.isOn(Experiments.quietWhenSilent) || easyConn.quietsWhenSilent
                    ? EasyConnReverseSink.quietAfterSilenceWhenOn : nil,
                pinsInviteToPeerSubnet: true,
                callbackAdmission: EasyConnReverseSink.admitsOnlyTheInvitedAddress,
                // 连成功过的车机地址跨启动记着（最近 3 个），用户点「扫描整个网段」找一遍时排在前头试（不自己找，
                // 没有开关）。
                endpointMemory: EasyConnEndpointMemory(store: store),
                phoneInfo: phoneInfo(store: store), goodbyeBeforeLinkLoss: easyConn.goodbyeBeforeLinkLoss,
                lateCloseLimit: easyConn.lateCloseLimit, nudgesMirror: easyConn.nudgesMirror,
                recordsUnhandledCommandBodies: easyConn.recordsCommandBodies,
                ignoresActivation: experiments.isOn(Experiments.ignoreActivation)
                    || easyConn.ignoresActivation,
                asksForMicrophoneEvenIfTheCarSaysNone: experiments.isOn(Experiments.siriCarMic)),
            CarLifeSink(phoneHost: "0.0.0.0"),
        ]
        // 浏览器接收端的画面现在是固定尺寸，窗口多大由接收页自己摆（一比一、放不下才等比缩小）。
        // 跟屏出流（按该听的那位观众窗口屏幕像素出流）已实现、尚未设为默认：调试时带 `-CastLinkBrowserFollowScreen`
        // 才开——最先连上的那位观众的窗口是多少屏幕像素，就请手机出多少像素（各边不超过下面的尺寸）。车载界面的
        // 源中途换不了尺寸，换一次是控制器重新开始一趟（接收页说「正在按这块屏调整画面」），认下的像素记在这台
        // 接收端名下，下一次投屏直接从它起步。地址带 `follow=0` 的观众（只是来看的）不算。
        // 观众只收和手机在同一个局域网网段上的（Wi‑Fi 或热点那一侧）：蜂窝、VPN 那一侧的网卡不算——运营商的
        // 内网里「同一个网段」的地址是别人的设备。同一个 Wi‑Fi 里的旁人这道门挡不住，那要靠逐个放行（还没做）。
        // 观众 20 秒没有任何动静就关掉（设备关了机、走出了网络的不会自己说再见）：「几位在看」才数得对。
        let sameLocalNetwork = PeerAdmissions.sameSubnet(as: addresses) { $0.kind == .lan }
        let browserPreferred = Self.browserPreferredFormat(notes: notes)
        sinks.append(
            BrowserReceiverSink.http(
                port: browserReceiverPort, preferred: browserPreferred,
                sizing: Self.browserSizing(notes: notes),
                configuration: BrowserHTTPListener.Configuration(
                    viewerAdmission: sameLocalNetwork, viewerSilence: .standard)))
        var sources = sources
        if testPicture {
            // 只接测试画面这一种：控制器投的是选定的那一种内容源，两种都接的话设置里记着的还是车载界面。
            sources.append(
                SourceOption(id: TestPictureSource.sourceID) {
                    TestPictureSource(painter: TestPicture.frame)
                })
        } else {
            // [裁:CarPlay同机 开始]
            // 同机车载界面：编译开关打开的构建里总是追加（没有运行期开关，也不看身份在不在）。
            let carPlay = ExperimentalCarPlayRegistration.makeSourceOption(
                notes: notes, clock: clock, localAddresses: addresses, store: store, carWiFi: carWiFi,
                wifiOverride: wifiOverride, experiments: experiments)
            if let carPlay { sources.append(carPlay) }
            // [裁:CarPlay同机 结束]
        }
        var keepAlive: (any CastKeepAlive)?
        // [裁:CarPlay同机 开始]
        // 车载界面跑在 App 自己的进程里：投屏期间循环播静音，不让系统在锁屏、离开 App 之后把 App 挂起。
        keepAlive = LiveKeepAlive(clock: clock, notes: notes)
        // [裁:CarPlay同机 结束]
        var environment = CastEnvironment(
            runtime: runtime, sinks: sinks, sources: sources, store: store, localAddresses: addresses,
            keepAlive: keepAlive, startsSourceEarly: startsSourceEarly)
        // [裁:CarPlay同机 开始]
        environment.accessoryIdentity =
            ExperimentalCarPlayRegistration.makeAccessoryIdentityStatusProvider()
        environment.onCarWiFiSaved = { _, networkName in
            ExperimentalCarPlayRegistration.forgetRememberedWiFiSubnet(networkName, in: store)
        }
        // 蓝牙里车机给的那一组热点，控制器在网络上找到车机的那一下记到它名下（`CastController.saveBluetoothWiFi`）：
        // 要拿得到库才存得了。和界面、内容源、`hotspotFlow` 用的是同一个。
        environment.carWiFi = carWiFi
        // [裁:CarPlay同机 结束]
        // 首页「蓝牙听到车机」那一行拿到热点之后从这个入口开投（`CastLinkApp` 里接的 `BluetoothCarConnector`）。
        environment.allowsBluetoothCast = true
        // 首页那张车机清单只列这一种协议的车机：用过的记进「用过的车机」，网络上发现的并进来。
        environment.carListProtocols = [bluetoothCarProtocol]
        environment.experimentsChanged = { experiments.replace(with: $0) }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-CastLinkCarMicUplink") {
            environment.relaysMicrophone = true
            notes?.note("debug.microphone", ["param": "carMicUplink", "status": "applied", "value": "1"])
        }
        #endif
        return environment
    }

    /// 连接用哪一套实现：系统网络框架的（`NWTransportFabric`）。
    ///
    /// 调试用的启动参数 `-CastLinkPosixSockets`：换成系统套接字那一套（`PosixTransportFabric`），真机上拿两种
    /// 对照 Wi‑Fi 闪一下时连接撑不撑得过去（框架那一套在网卡掉了的时候会把正在往外写的连接当场废掉，真机上
    /// 见过）。只在调试构建里认、记一笔。套接字那一套不认「钉在哪块网卡上」，邀请按系统的路由表走。
    private static func transportFabric(notes: (any DiagnosticNotes)?) -> any TransportFabric {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-CastLinkPosixSockets") {
            notes?.note("debug.network", ["fabric": "posix"])
            return PosixTransportFabric()
        }
        #endif
        return NWTransportFabric(notes: notes)
    }

    /// 亿连的宿三样可以在真机上拿来对照的做法。调试用的启动参数（只在调试构建里认，各记一笔 `debug.network`）：
    /// - `-CastLinkNoGoodbyeBeforeLinkLoss`：手机要重新连一次 Wi‑Fi 之前，不先让亿连会话正常收场——会话硬抗
    ///   那一秒，等于人为造一次「投着的时候 Wi‑Fi 闪了一下」。
    /// - `-CastLinkNoLateClose`：判了失败的会话收尾时当场关连接，不留着等网通了再关（改之前的做法）。
    /// - `-CastLinkNoMirrorNudge`：视频口单独断了、车机像是不知道的时候，不去关控制口叫它重建画面，只是等
    ///   （改之前的做法）。
    /// - `-CastLinkQuietWhenSilent`：一路声音连着 2 秒全是零就不再往车机发全零的包、告诉车机这一路放完了，再有声
    ///   时重新声明、垫起步的那一段（`quietAfterSilence`）。默认不开：
    ///   手机什么都不放时现在照旧按 1.4 Mbps 发全零；车机停收之后再响会不会吃掉头一个音、真手机交来的静音是不是
    ///   逐字节全零，都还没量。
    /// - `-CastLinkIgnoreActivation`：没有授权文件的车机发的那句校验（`0x103B0`）不再回「不支持」，改回一句空的
    ///   「收到」，让车机挂着、投屏照常往下走（`ignoresActivation`）。对应的实验开关 `ignoreActivation` 现默认开
    ///   （用户可手动关闭）；带此调试参数时与开关取或，即便手动关闭仍强制开启。
    ///   实验性的：实车上没验——成不成要上车、
    ///   用未激活的状态开着它试。只改我们自己回什么，不联服务器、不替车机激活；车机那句的内容不读、不记。
    ///
    /// 不是启动参数的一项：调试构建里，没专门处理的命令的内容也记进记录（`recordsUnhandledCommandBodies`，
    /// `easyconn.command.body`）——用户在车上是点图标启动的，带不了参数。**不进发布构建**：那些内容里可能有
    /// 车机自己的信息，平时的规矩是不记；读懂之后这一项该关掉。
    ///
    /// 宿本身在上面那个数组里当场建（三种接收端协议各注册一次、次序固定、不带条件，有用例看着）。
    private static func easyConnOptions(
        notes: (any DiagnosticNotes)?
    ) -> (
        goodbyeBeforeLinkLoss: Bool, lateCloseLimit: TimeSpan?, nudgesMirror: Bool,
        recordsCommandBodies: Bool, quietsWhenSilent: Bool, ignoresActivation: Bool
    ) {
        var goodbyeBeforeLinkLoss = true
        var lateCloseLimit: TimeSpan? = EasyConnReverseSink.defaultLateCloseLimit
        var nudgesMirror = true
        var quietsWhenSilent = false
        var ignoresActivation = false
        #if DEBUG
        let recordsCommandBodies = true
        #else
        let recordsCommandBodies = false
        #endif
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-CastLinkNoGoodbyeBeforeLinkLoss") {
            goodbyeBeforeLinkLoss = false
            notes?.note("debug.network", ["goodbyeBeforeLinkLoss": "off"])
        }
        if arguments.contains("-CastLinkNoLateClose") {
            lateCloseLimit = nil
            notes?.note("debug.network", ["lateClose": "off"])
        }
        if arguments.contains("-CastLinkNoMirrorNudge") {
            nudgesMirror = false
            notes?.note("debug.network", ["mirrorNudge": "off"])
        }
        if arguments.contains("-CastLinkQuietWhenSilent") {
            quietsWhenSilent = true
            notes?.note("debug.network", ["quietWhenSilent": "on"])
        }
        if arguments.contains("-CastLinkIgnoreActivation") {
            ignoresActivation = true
            notes?.note("debug.network", ["ignoreActivation": "on"])
        }
        #endif
        return (
            goodbyeBeforeLinkLoss, lateCloseLimit, nudgesMirror, recordsCommandBodies, quietsWhenSilent,
            ignoresActivation
        )
    }

    /// 链路通不通：看本机有没有连着本地网络（`NWLocalLinkMonitor`），不看系统的默认路径——蜂窝在线时
    /// 后者看不见 Wi‑Fi 掉线（真机上见过）。
    ///
    /// 调试用的启动参数 `-CastLinkLegacyLinkMonitor`：换回按系统默认路径判的那一个，真机上拿两种对照；
    /// 只在调试构建里认、记一笔。
    private static func connectivityMonitor(
        addresses: any LocalAddressProvider, clock: any TimeSource, notes: (any DiagnosticNotes)?
    ) -> any ConnectivityMonitor {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-CastLinkLegacyLinkMonitor") {
            notes?.note("debug.link", ["monitor": "legacy"])
            return NWConnectivityMonitor()
        }
        #endif
        return NWLocalLinkMonitor(addresses: addresses, clock: clock, notes: notes)
    }

    /// 浏览器接收端的画面多大听谁的：现在是固定的。调试时带 `-CastLinkBrowserFollowScreen` 才跟着看的那块屏出流
    /// ——真手机上「换尺寸重新请手机」还一遍没跑过，跑过、黑多久有了数再定要不要改成默认。
    /// 同时给了 `-CastLinkBrowserSize` 的话，那个尺寸是上限和起步的尺寸。
    private static func browserSizing(notes: (any DiagnosticNotes)?) -> BrowserSizing {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-CastLinkBrowserFollowScreen") {
            notes?.note("debug.display", ["param": "browserFollowScreen", "status": "on"])
            return .followsLeadViewer()
        }
        #endif
        return .fixed
    }

    private static func browserPreferredFormat(notes: (any DiagnosticNotes)?) -> NegotiatedFormat {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let base = BrowserReceiverSink.defaultFormat
        var width = base.width
        var height = base.height
        var codec = base.videoCodec

        if let index = arguments.firstIndex(of: "-CastLinkBrowserSize") {
            let raw = index + 1 < arguments.count ? arguments[index + 1] : ""
            let parts = raw.lowercased().split(separator: "x", omittingEmptySubsequences: false)
            if parts.count != 2 {
                notes?.note(
                    "debug.display",
                    ["param": "browserSize", "status": "rejected", "reason": "invalid"])
            } else if let parsedW = Int(parts[0]), let parsedH = Int(parts[1]) {
                if parsedW % 2 != 0 || parsedH % 2 != 0 {
                    notes?.note(
                        "debug.display",
                        ["param": "browserSize", "status": "rejected", "reason": "odd"])
                } else if !(320...3840).contains(parsedW) || !(320...2160).contains(parsedH)
                    || parsedW * parsedH > 3840 * 2160
                {
                    notes?.note(
                        "debug.display",
                        ["param": "browserSize", "status": "rejected", "reason": "out_of_range"])
                } else {
                    width = parsedW
                    height = parsedH
                    notes?.note(
                        "debug.display",
                        ["param": "browserSize", "status": "applied", "value": "\(width)x\(height)"])
                }
            } else {
                notes?.note(
                    "debug.display",
                    ["param": "browserSize", "status": "rejected", "reason": "invalid"])
            }
        }

        if arguments.contains("-CastLinkBrowserHEVC") {
            codec = .h265
            notes?.note(
                "debug.display",
                ["param": "browserCodec", "status": "applied", "value": "h265"])
        }

        return NegotiatedFormat(
            width: width, height: height, fps: base.fps, videoCodec: codec, hasAudio: base.hasAudio)
        #else
        _ = notes
        return BrowserReceiverSink.defaultFormat
        #endif
    }

    /// 蓝牙广播里的厂商数据进记录之前怎么取摘要：加一份只在这台手机上的盐（`BluetoothMarkDigest`：盐怎么来、
    /// 摘要怎么算都在那里）。存不了的时候不取。
    static func bluetoothMarks() -> (@Sendable (Data) -> String)? {
        guard let store = UserDefaultsKeyValueStore() else { return nil }
        return BluetoothMarkDigest.digester(in: store)
    }

    /// 握手里向车机报的本机情况：车机拿它记日志、在它的授权登记页上显示，不据此改变投屏。
    /// 标识是第一次用到时随机生成、存下来的一个编号，不是硬件编号。
    /// 这一次安装的随机标识：头一次用到时生成，存在本机。报给车机当「手机的编号」用，不是设备的硬件编号。
    private static func installIdentifier(store: any KeyValueStore) -> String {
        let key = "castlink.install.identifier"
        if let saved = store.data(forKey: key).flatMap({ String(data: $0, encoding: .utf8) }), !saved.isEmpty
        {
            return saved
        }
        let identifier = UUID().uuidString
        store.set(Data(identifier.utf8), forKey: key)
        return identifier
    }

    private static func phoneInfo(store: any KeyValueStore) -> EasyConnReverseSink.PhoneInfo {
        let identifier = installIdentifier(store: store)
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return EasyConnReverseSink.PhoneInfo(
            identifier: identifier,
            systemVersion: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)",
            package: Bundle.main.bundleIdentifier, versionCode: build.flatMap { Int($0) } ?? 0)
    }
}
